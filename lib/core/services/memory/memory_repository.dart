import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart' show ValueNotifier;

import '../../database/business_data.dart';
import '../../models/memory_entry.dart';
import '../../models/adaptive_memory.dart';
import 'adaptive_memory_repository.dart';
import 'memory_writer.dart';
import 'memory_trace.dart';
import '../../models/user_profile_field.dart';
import '../json_blob_store.dart';

class MemoryCreateDraft {
  const MemoryCreateDraft({
    required this.scope,
    this.assistantId,
    required this.type,
    required this.content,
    required this.source,
    this.relatedIds = const <String>[],
    this.migrationId,
  });

  final MemoryScope scope;
  final String? assistantId;
  final MemoryType type;
  final String content;
  final MemorySource source;
  final List<String> relatedIds;
  final String? migrationId;
}

class UserProfileAccessRevoked implements Exception {
  const UserProfileAccessRevoked();
}

/// A memory write was prepared from sources that are no longer authorized.
/// Throwing inside the mutation lock prevents a stale model result from being
/// committed after a permission, source or privacy revision change.
class MemoryCommitRevoked implements Exception {
  const MemoryCommitRevoked();
}

class MemoryCreateManyResult {
  const MemoryCreateManyResult({required this.created, required this.skipped});

  final int created;
  final int skipped;
}

/// Undecided candidates carried into the same atomic write as a Writer batch.
/// Upserts replace or add pending facts; removed ids leave in that write too.
class MemoryPendingUpdate {
  const MemoryPendingUpdate({
    this.upserts = const <MemoryPendingFact>[],
    this.removeIds = const <String>{},
  });

  final List<MemoryPendingFact> upserts;
  final Set<String> removeIds;
}

/// Write-path entry point for memory system V1 (§13.4).
///
/// Every mutation is a full-table read-modify-write through
/// [BusinessPreferences] → [BusinessRepository.synchronizeEntities], so
/// payload and derived typed columns stay in the same transaction.
class MemoryRepository extends JsonBlobStore<MemoryEntry> {
  MemoryRepository(super.preferences);

  // Share the copy transaction's lock, including across repository instances.
  @override
  Future<R> runExclusive<R>(Future<R> Function() operation) =>
      preferences.runExclusiveMutation(operation);

  static final String _memoriesKey = BusinessEntityKind.memoryEntry.sourceKey;
  static final String _profileKey =
      BusinessEntityKind.userProfileField.sourceKey;
  static final String _assistantsKey = BusinessEntityKind.assistant.sourceKey;

  /// How long an undecided candidate is kept before it is dropped.
  static const Duration _pendingFactRetention = Duration(days: 180);

  @override
  String get storageKey => _memoriesKey;

  @override
  MemoryEntry decodeItem(Map<String, dynamic> json) =>
      MemoryEntry.fromPayload(json);

  @override
  Map<String, dynamic> encodeItem(MemoryEntry item) => item.toPayload();

  late final adaptive = AdaptiveMemoryRepository(preferences);
  static final _privacyRevisions = Expando<ValueNotifier<int>>();
  late final ValueNotifier<int> privacyRevision =
      _privacyRevisions[preferences] ??= ValueNotifier(0);

  void _invalidatePrivateRequests() {
    privacyRevision.value++;
    MemoryTraceRecorder.instance.clear();
  }

  Future<void> excludeRecentActivities(Iterable<String> conversationIds) async {
    final ids = conversationIds.toSet();
    if (ids.isEmpty) return;
    // Revoke in-flight continuity results before awaiting storage.
    _invalidatePrivateRequests();
    await adaptive.excludeActivities(ids);
  }

  /// Revision changes and dependent-claim removal are committed together with
  /// authoritative facts. A deleted fact cannot survive in a derived snapshot.
  @override
  Future<void> writeAll(List<MemoryEntry> items) async {
    await preferences.setMany(await _memoryUpdates(items));
  }

  Future<void> _writeWithCommitGuard(
    List<MemoryEntry> items,
    FutureOr<bool> Function()? canCommit,
  ) async {
    final updates = await _memoryUpdates(items);
    await preferences.setMany(
      updates,
      beforeCommit: () async {
        if (await canCommit?.call() == false) {
          throw const MemoryCommitRevoked();
        }
      },
    );
  }

  Future<Map<String, Object>> _memoryUpdates(List<MemoryEntry> items) async {
    final before = {for (final entry in await readAll()) entry.id: entry};
    final next = <MemoryEntry>[];
    for (final item in items) {
      final old = before[item.id];
      final changed =
          old != null &&
          (old.content != item.content ||
              old.type != item.type ||
              old.scope != item.scope ||
              old.assistantId != item.assistantId ||
              old.status != item.status ||
              jsonEncode(old.metadata.toJson()) !=
                  jsonEncode(item.metadata.toJson()));
      next.add(
        changed && item.revision <= old.revision
            ? item.copyWith(
                metadata: item.metadata.copyWith(revision: old.revision + 1),
              )
            : item,
      );
    }
    final now = DateTime.now().toUtc();
    final knowledge = await adaptive.readKnowledge();
    final retained = <UserKnowledgeSnapshot>[];
    for (final snapshot in knowledge) {
      final claims = AdaptiveMemoryRepository.validClaims(snapshot, next, now);
      retained.add(
        UserKnowledgeSnapshot(
          scopeKey: snapshot.scopeKey,
          revision: snapshot.revision,
          sourceRevision: snapshot.sourceRevision,
          generatedAt: snapshot.generatedAt,
          claims: claims,
          isStale: snapshot.isStale || claims.length != snapshot.claims.length,
          processedRevisions: snapshot.processedRevisions,
        ),
      );
    }
    final nextById = {for (final memory in next) memory.id: memory};
    final jobs = <MemoryJob>[];
    for (final job in await adaptive.readJobs()) {
      final inputs = job.checkpoint?['inputRevisions'];
      final invalid =
          inputs is Map &&
          inputs.entries.any((entry) {
            final memory = nextById[entry.key];
            return memory == null ||
                memory.revision != entry.value ||
                memory.status != MemoryStatus.active ||
                !memory.metadata.usableAt(now) ||
                (job.scopeKey == 'global' &&
                    memory.scope != MemoryScope.global) ||
                (memory.scope == MemoryScope.assistant &&
                    job.scopeKey != 'assistant:${memory.assistantId}');
          });
      jobs.add(
        invalid
            ? job.transition(
                MemoryJobState.pending,
                now,
                errorCode: 'sources_changed',
                discardProgress: true,
              )
            : job,
      );
    }
    final updates = <String, Object>{
      storageKey: jsonEncode([for (final item in next) item.toPayload()]),
      BusinessEntityKind.memoryJob.sourceKey: jsonEncode([
        for (final job in jobs) job.toJson(),
      ]),
      BusinessEntityKind.memoryKnowledge.sourceKey: jsonEncode([
        for (final snapshot in retained) snapshot.toJson(),
      ]),
    };
    // A pending forget request whose facts are all gone has nothing left for
    // the user to confirm; it leaves in the same write.
    final intents = await adaptive.readForgetIntents();
    if (intents.isNotEmpty) {
      final alive = {for (final entry in next) entry.id};
      final kept = [
        for (final intent in intents)
          if (intent.targetMemoryIds.any(alive.contains)) intent,
      ];
      if (kept.length != intents.length) {
        updates[BusinessEntityKind.memoryForgetIntent.sourceKey] = jsonEncode([
          for (final intent in kept) intent.toJson(),
        ]);
      }
    }
    // An undecided candidate leaves once it is a fact, once its sources are
    // forgotten, or once it is old enough that no later window should keep
    // spending on it.
    final pendingFacts = await adaptive.readPendingFacts();
    if (pendingFacts.isNotEmpty) {
      final policies = await adaptive.readForgetPolicies();
      final active = {
        for (final entry in next)
          if (entry.status == MemoryStatus.active)
            '${entry.scope == MemoryScope.global ? 'global' : 'assistant:${entry.assistantId}'}'
                '|${entry.type.name}|${MemoryEntry.normalizeContent(entry.content)}',
      };
      final kept = [
        for (final fact in pendingFacts)
          if (!active.contains(
                '${fact.scopeKey}|${fact.type.name}|'
                '${MemoryEntry.normalizeContent(fact.content)}',
              ) &&
              !fact.evidence.any(
                (source) => policies.any((policy) => policy.excludes(source)),
              ) &&
              !fact.expiredAt(now) &&
              now.difference(fact.createdAt) < _pendingFactRetention)
            fact,
      ];
      if (kept.length != pendingFacts.length) {
        updates[BusinessEntityKind.memoryPendingFact.sourceKey] = jsonEncode([
          for (final fact in kept) fact.toJson(),
        ]);
      }
    }
    return updates;
  }

  /// Build and commit a Writer batch under the caller's SQLite transaction.
  /// The source/permission checks run after the network request, not before it.
  /// [expectedMemories] is the exact pre-request revision set: deletion or a
  /// concurrent manual correction invalidates the stale response entirely.
  Future<bool> applyWriterResult({
    required MemoryWriterResult result,
    required String scopeKey,
    required String conversationId,
    required String assistantId,
    required int sourceRevision,
    required List<MemoryEntry> expectedMemories,
    required bool Function() canCommit,
    required Future<bool> Function(List<MemoryEvidence>) validateEvidence,
    required Future<void> Function() acknowledge,
    bool allowActivitySummary = false,
    MemoryPendingUpdate? pending,
  }) => runExclusive(() async {
    if (!canCommit() ||
        !isMemoryScopeKey(scopeKey) ||
        (scopeKey != 'global' && scopeKey != 'assistant:$assistantId')) {
      return false;
    }
    final all = await readAll();
    // Compare the complete fact set, not just correction targets: a deleted
    // memory must not be recreated by an already-running extraction.
    final expected = {
      for (final memory in expectedMemories) memory.id: memory.revision,
    };
    if (all.length != expected.length ||
        all.any((memory) => expected[memory.id] != memory.revision)) {
      return false;
    }
    final sources = <String, MemoryEvidence>{};
    final resolvedPending = [
      for (final fact in await adaptive.readPendingFacts())
        if (pending?.removeIds.contains(fact.id) == true &&
            fact.scopeKey == scopeKey &&
            fact.assistantId == assistantId &&
            !fact.expiredAt(DateTime.now().toUtc()))
          fact,
    ];
    bool isPersistedCandidate(MemoryWriterCandidate candidate) =>
        resolvedPending.any(
          (fact) =>
              fact.content == candidate.content &&
              fact.type == candidate.type &&
              fact.evidenceKind == candidate.evidenceKind &&
              fact.validUntil == candidate.validUntil &&
              jsonEncode(fact.evidence.map((item) => item.toJson()).toList()) ==
                  jsonEncode(
                    candidate.evidence.map((item) => item.toJson()).toList(),
                  ),
        );
    void addSources(
      List<MemoryEvidence> evidence, {
      bool fromPersistedCandidate = false,
    }) {
      for (final item in evidence) {
        if (item.scopeKey != scopeKey ||
            (!fromPersistedCandidate &&
                item.conversationId != conversationId)) {
          throw const FormatException('writer_commit_source_scope');
        }
        final previous = sources[item.id];
        if (previous != null &&
            previous.sourceRevision != item.sourceRevision) {
          throw const FormatException('writer_commit_source_revision');
        }
        sources[item.id] = item;
      }
    }

    void addCandidateSources(MemoryWriterCandidate candidate) => addSources(
      candidate.evidence,
      fromPersistedCandidate: isPersistedCandidate(candidate),
    );
    final candidates = [...result.memories, ...result.observations];
    for (final item in [...candidates, ...result.corrections]) {
      addCandidateSources(item);
    }
    for (final item in result.supersedes) {
      addCandidateSources(item.candidate);
    }
    if (result.activity != null) addSources(result.activity!.evidence);
    for (final item in result.forgetRequests) {
      addSources(item.evidence);
    }
    if (pending != null &&
        pending.upserts.any(
          (fact) =>
              fact.scopeKey != scopeKey || fact.assistantId != assistantId,
        )) {
      return false;
    }
    // Undecided candidates keep their own sources: they may come from an
    // earlier window of this scope, not from the current conversation.
    final pendingSources = <MemoryEvidence>[
      for (final fact in pending?.upserts ?? const <MemoryPendingFact>[])
        ...fact.evidence,
    ];
    if (!await validateEvidence([...sources.values, ...pendingSources]) ||
        !canCommit()) {
      return false;
    }
    final now = DateTime.now().toUtc();
    // Forget intents are candidates for the user, never delete authority.
    // They are stored with this batch, so the rest of the window still
    // commits instead of being rejected again on every retry.
    final intents = [
      for (var index = 0; index < result.forgetRequests.length; index++)
        MemoryForgetIntent(
          id: 'forget-intent:$conversationId:$sourceRevision:$index',
          scopeKey: scopeKey,
          assistantId: assistantId,
          conversationId: conversationId,
          content: result.forgetRequests[index].content,
          targetMemoryIds: result.forgetRequests[index].targetMemoryIds,
          evidence: result.forgetRequests[index].evidence,
          createdAt: now,
        ),
    ];
    final scope = scopeKey == 'global'
        ? MemoryScope.global
        : MemoryScope.assistant;
    final owner = scope == MemoryScope.global ? null : assistantId;
    final next = List<MemoryEntry>.of(all);
    final taken = {for (final entry in next) entry.id};
    bool sameScope(MemoryEntry entry) =>
        entry.scope == scope && entry.assistantId == owner;
    for (final item in result.corrections) {
      final index = next.indexWhere((entry) => entry.id == item.targetMemoryId);
      if (index < 0) return false;
      final old = next[index];
      if (!sameScope(old) || old.status != MemoryStatus.active) return false;
      // A fact the user stated, confirmed or pinned outranks the model. Skip
      // the correction instead of failing the whole window, so one protected
      // target cannot block every other valid result.
      if (old.source == MemorySource.manual ||
          old.metadata.evidenceKind == MemoryEvidenceKind.manual ||
          old.metadata.userPinned ||
          old.metadata.userConfirmed) {
        continue;
      }
      next[index] = old.copyWith(
        content: item.content,
        type: item.type,
        updatedAt: now,
        metadata: MemoryMetadata(
          evidenceKind: MemoryEvidenceKind.explicit,
          evidence: item.evidence,
          validFrom: now,
          validUntil: item.validUntil,
          revision: old.revision + 1,
        ),
      );
    }
    // Adds the candidate, or folds it into the active entry that already says
    // the same thing, and returns the id of the entry that now carries it.
    String addCandidate(MemoryWriterCandidate item) {
      // Deterministic dedupe first: the same normalized text and type is the
      // same fact. It only gains independent evidence, never a second entry.
      final normalized = MemoryEntry.normalizeContent(item.content);
      final index = next.indexWhere(
        (entry) =>
            sameScope(entry) &&
            entry.type == item.type &&
            entry.status == MemoryStatus.active &&
            MemoryEntry.normalizeContent(entry.content) == normalized,
      );
      if (index >= 0) {
        final old = next[index];
        // Do not let weak evidence downgrade an explicit/manual fact.
        final evidence = {
          for (final source in old.metadata.evidence) source.id: source,
        };
        final before = evidence.length;
        for (final source in item.evidence) {
          evidence[source.id] = source;
        }
        final kind =
            old.metadata.evidenceKind == MemoryEvidenceKind.observed &&
                item.evidenceKind == MemoryEvidenceKind.explicit
            ? MemoryEvidenceKind.explicit
            : old.metadata.evidenceKind;
        // A repeat that adds nothing must not move ordering times.
        if (evidence.length != before || kind != old.metadata.evidenceKind) {
          next[index] = old.copyWith(
            metadata: old.metadata.copyWith(
              evidenceKind: kind,
              evidence: evidence.values.toList(),
              lastConfirmedAt: now,
            ),
          );
        }
        return old.id;
      }
      final id = _newUniqueId(taken);
      taken.add(id);
      next.add(
        MemoryEntry(
          id: id,
          scope: scope,
          assistantId: owner,
          type: item.type,
          content: item.content,
          source: MemorySource.extracted,
          createdAt: now,
          updatedAt: now,
          metadata: MemoryMetadata(
            evidenceKind: item.evidenceKind,
            evidence: item.evidence,
            validFrom: now,
            validUntil: item.validUntil,
          ),
        ),
      );
      return id;
    }

    for (final item in candidates) {
      addCandidate(item);
    }
    for (final item in result.supersedes) {
      final index = next.indexWhere((entry) => entry.id == item.targetMemoryId);
      if (index < 0) return false;
      final old = next[index];
      // A fact the user stated, confirmed or pinned is never replaced.
      if (!sameScope(old) ||
          old.status != MemoryStatus.active ||
          old.source == MemorySource.manual ||
          old.metadata.evidenceKind == MemoryEvidenceKind.manual ||
          old.metadata.userPinned ||
          old.metadata.userConfirmed) {
        return false;
      }
      final replacement = addCandidate(item.candidate);
      if (replacement == old.id) return false;
      // The old fact stays as history; only its current status changes.
      next[index] = old.copyWith(
        status: MemoryStatus.archived,
        updatedAt: now,
        metadata: old.metadata.copyWith(
          validity: MemoryValidity.superseded,
          supersededBy: replacement,
          revision: old.revision + 1,
        ),
      );
    }
    if (!canCommit()) return false;
    final updates = await _memoryUpdates(next);
    final activity = allowActivitySummary ? result.activity : null;
    if (activity != null) {
      final activities = await adaptive.readActivities();
      final previous = activities
          .where((value) => value.conversationId == conversationId)
          .firstOrNull;
      if (!(previous?.excluded ?? false) &&
          (previous == null || previous.sourceRevision <= sourceRevision)) {
        activities.removeWhere(
          (value) => value.conversationId == conversationId,
        );
        activities.add(
          RecentActivity(
            conversationId: conversationId,
            assistantId: assistantId,
            scopeKey: scopeKey,
            topic: activity.topic,
            currentTask: activity.currentTask,
            decisions: activity.decisions,
            openQuestions: activity.openQuestions,
            latestUserMessageIds: activity.evidence
                .map((e) => e.messageId)
                .toList(),
            updatedAt: now,
            sourceRevision: sourceRevision,
            summarizedRevision: sourceRevision,
            sourceEvidence: activity.evidence,
          ),
        );
        updates[BusinessEntityKind.memoryActivity.sourceKey] = jsonEncode([
          for (final value in activities) value.toJson(),
        ]);
      }
    }
    if (intents.isNotEmpty) {
      final raw = updates[BusinessEntityKind.memoryForgetIntent.sourceKey];
      final pending = raw == null
          ? await adaptive.readForgetIntents()
          : [
              for (final item in jsonDecode(raw as String) as List)
                MemoryForgetIntent.fromJson(
                  (item as Map).cast<String, dynamic>(),
                ),
            ];
      final merged = [...pending];
      for (final intent in intents) {
        final targets = intent.targetMemoryIds.toSet();
        final duplicate = merged.any(
          (value) =>
              value.id == intent.id ||
              (value.scopeKey == intent.scopeKey &&
                  MemoryEntry.normalizeContent(value.content) ==
                      MemoryEntry.normalizeContent(intent.content) &&
                  value.targetMemoryIds.toSet().containsAll(targets) &&
                  targets.containsAll(value.targetMemoryIds)),
        );
        if (!duplicate) merged.add(intent);
      }
      updates[BusinessEntityKind.memoryForgetIntent.sourceKey] = jsonEncode([
        for (final intent in merged) intent.toJson(),
      ]);
    }
    if (pending != null) {
      // Start from the list this write already pruned, so an upsert cannot
      // bring back a candidate that has just become a fact.
      final raw = updates[BusinessEntityKind.memoryPendingFact.sourceKey];
      final current = raw == null
          ? await adaptive.readPendingFacts()
          : [
              for (final item in jsonDecode(raw as String) as List)
                MemoryPendingFact.fromJson(
                  (item as Map).cast<String, dynamic>(),
                ),
            ];
      final byId = {for (final fact in current) fact.id: fact};
      for (final id in pending.removeIds) {
        byId.remove(id);
      }
      final active = {
        for (final entry in next)
          if (entry.status == MemoryStatus.active)
            '${entry.scope == MemoryScope.global ? 'global' : 'assistant:${entry.assistantId}'}'
                '|${entry.type.name}|${MemoryEntry.normalizeContent(entry.content)}',
      };
      for (final fact in pending.upserts) {
        if (fact.expiredAt(now)) continue;
        if (active.contains(
          '${fact.scopeKey}|${fact.type.name}|'
          '${MemoryEntry.normalizeContent(fact.content)}',
        )) {
          continue;
        }
        byId[fact.id] = fact;
      }
      updates[BusinessEntityKind.memoryPendingFact.sourceKey] = jsonEncode([
        for (final fact in byId.values) fact.toJson(),
      ]);
    }
    await preferences.setMany(
      updates,
      beforeCommit: () async {
        if (!canCommit() ||
            !await validateEvidence([...sources.values, ...pendingSources]) ||
            !canCommit()) {
          throw StateError('writer_commit_invalidated');
        }
        await acknowledge();
      },
    );
    return true;
  });

  Future<MemoryEntry> create({
    required MemoryScope scope,
    String? assistantId,
    required MemoryType type,
    required String content,
    required MemorySource source,
    List<String> relatedIds = const [],
    MemoryMetadata? metadata,
    FutureOr<bool> Function()? canCommit,
  }) {
    return runExclusive(() async {
      if (await canCommit?.call() == false) throw const MemoryCommitRevoked();
      _validateScope(scope, assistantId);
      final all = await readAll();
      final taken = {for (final entry in all) entry.id};
      final id = _newUniqueId(taken);
      final now = DateTime.now().toUtc();
      final entry = MemoryEntry(
        id: id,
        scope: scope,
        assistantId: assistantId,
        type: type,
        status: MemoryStatus.active,
        content: content,
        source: source,
        metadata:
            metadata ??
            MemoryMetadata(
              evidenceKind: source == MemorySource.manual
                  ? MemoryEvidenceKind.manual
                  : MemoryEvidenceKind.imported,
              userConfirmed: source == MemorySource.manual,
            ),
        relatedIds: List<String>.of(relatedIds),
        createdAt: now,
        updatedAt: now,
      );
      all.add(entry);
      if (await canCommit?.call() == false) throw const MemoryCommitRevoked();
      await _writeWithCommitGuard(all, canCommit);
      return entry;
    });
  }

  /// Creates a deduplicated batch in one read-modify-write transaction.
  ///
  /// Exact scope/content duplicates are skipped. When a skipped draft carries
  /// a [MemoryCreateDraft.migrationId], the receipt is attached to the existing
  /// entry so future migration attempts can skip model conversion as well.
  Future<MemoryCreateManyResult> createMany(List<MemoryCreateDraft> drafts) {
    if (drafts.isEmpty) {
      return Future.value(const MemoryCreateManyResult(created: 0, skipped: 0));
    }
    return runExclusive(() async {
      for (final draft in drafts) {
        _validateScope(draft.scope, draft.assistantId);
        if (draft.migrationId != null && draft.migrationId!.trim().isEmpty) {
          throw ArgumentError.value(
            draft.migrationId,
            'migrationId',
            'Must not be empty',
          );
        }
      }

      final all = await readAll();
      final takenIds = {for (final entry in all) entry.id};
      final knownMigrationIds = <String>{
        for (final entry in all) ...entry.migrationIds,
      };
      final contentIndexes = <String, int>{};
      for (var i = 0; i < all.length; i++) {
        contentIndexes.putIfAbsent(
          _contentKey(all[i].scope, all[i].assistantId, all[i].content),
          () => i,
        );
      }

      final now = DateTime.now().toUtc();
      var created = 0;
      var skipped = 0;
      var changed = false;
      for (final draft in drafts) {
        final migrationId = draft.migrationId;
        if (migrationId != null && knownMigrationIds.contains(migrationId)) {
          skipped++;
          continue;
        }

        final contentKey = _contentKey(
          draft.scope,
          draft.assistantId,
          draft.content,
        );
        final existingIndex = contentIndexes[contentKey];
        if (existingIndex != null) {
          skipped++;
          if (migrationId != null) {
            final existing = all[existingIndex];
            all[existingIndex] = existing.copyWith(
              migrationIds: [...existing.migrationIds, migrationId],
            );
            knownMigrationIds.add(migrationId);
            changed = true;
          }
          continue;
        }

        final id = _newUniqueId(takenIds);
        takenIds.add(id);
        final entry = MemoryEntry(
          id: id,
          scope: draft.scope,
          assistantId: draft.assistantId,
          type: draft.type,
          status: MemoryStatus.active,
          content: draft.content,
          source: draft.source,
          relatedIds: List<String>.of(draft.relatedIds),
          migrationIds: migrationId == null
              ? const <String>[]
              : <String>[migrationId],
          createdAt: now,
          updatedAt: now,
        );
        all.add(entry);
        contentIndexes[contentKey] = all.length - 1;
        if (migrationId != null) knownMigrationIds.add(migrationId);
        created++;
        changed = true;
      }

      if (changed) await writeAll(all);
      return MemoryCreateManyResult(created: created, skipped: skipped);
    });
  }

  /// Independent evidence is deduplicated by user revision, not by runs or
  /// regenerated assistant messages. Confirmation does not reorder facts.
  Future<bool> attachEvidence(String id, List<MemoryEvidence> evidence) =>
      runExclusive(() async {
        final all = await readAll();
        final index = all.indexWhere((item) => item.id == id);
        if (index < 0) return false;
        final entry = all[index];
        final byId = {
          for (final item in entry.metadata.evidence) item.id: item,
        };
        for (final item in evidence) {
          final expectedScope = entry.scope == MemoryScope.global
              ? 'global'
              : 'assistant:${entry.assistantId}';
          if (item.scopeKey != expectedScope) {
            throw const FormatException('memory_evidence_scope');
          }
          byId[item.id] = item;
        }
        if (jsonEncode([for (final item in byId.values) item.toJson()]) ==
            jsonEncode([
              for (final item in entry.metadata.evidence) item.toJson(),
            ])) {
          return true;
        }
        all[index] = entry.copyWith(
          metadata: entry.metadata.copyWith(
            evidence: byId.values.toList(),
            lastConfirmedAt: DateTime.now().toUtc(),
          ),
        );
        await writeAll(all);
        return true;
      });

  /// Correct a derived claim without rewriting its truthful source facts.
  /// The replacement is an authoritative manual fact with explicit source links.
  Future<bool> correctKnowledgeClaim({
    required String scopeKey,
    required KnowledgeClaim expected,
    required String content,
  }) => runExclusive(() async {
    final text = content.trim();
    if (!isMemoryScopeKey(scopeKey) || text.isEmpty || text.length > 1600) {
      return false;
    }
    final all = await readAll();
    final snapshots = await adaptive.readKnowledge();
    final snapshot = snapshots
        .where((value) => value.scopeKey == scopeKey)
        .firstOrNull;
    if (snapshot == null ||
        !snapshot.claims.any(
          (claim) =>
              jsonEncode(claim.toJson()) == jsonEncode(expected.toJson()),
        )) {
      return false;
    }
    final now = DateTime.now().toUtc();
    if (!AdaptiveMemoryRepository.validClaims(
      snapshot,
      all,
      now,
    ).any((claim) => claim.id == expected.id)) {
      return false;
    }
    final entry = MemoryEntry(
      id: _newUniqueId({for (final item in all) item.id}),
      scope: scopeKey == 'global' ? MemoryScope.global : MemoryScope.assistant,
      assistantId: scopeKey == 'global'
          ? null
          : scopeKey.substring('assistant:'.length),
      type: MemoryType.workflow,
      content: text,
      source: MemorySource.manual,
      createdAt: now,
      updatedAt: now,
      relatedIds: expected.sourceRevisions.keys.toList(),
      metadata: const MemoryMetadata(
        evidenceKind: MemoryEvidenceKind.manual,
        userConfirmed: true,
        userPinned: true,
      ),
    );
    all.add(entry);
    final updates = await _memoryUpdates(all);
    updates[BusinessEntityKind.memoryKnowledge.sourceKey] = jsonEncode([
      for (final value in snapshots)
        (value.scopeKey == scopeKey
                ? UserKnowledgeSnapshot(
                    scopeKey: scopeKey,
                    revision: value.revision + 1,
                    sourceRevision: value.sourceRevision + 1,
                    generatedAt: now,
                    claims: [
                      for (final claim in value.claims)
                        if (claim.id != expected.id) claim,
                      KnowledgeClaim(
                        id: 'confirmed_${entry.id}',
                        section: expected.section,
                        text: text,
                        evidenceKind: MemoryEvidenceKind.explicit,
                        sourceRevisions: {entry.id: entry.revision},
                      ),
                    ],
                    processedRevisions: {
                      ...value.processedRevisions,
                      entry.id: entry.revision,
                    },
                  )
                : value)
            .toJson(),
    ]);
    updates[BusinessEntityKind.memoryJob.sourceKey] = jsonEncode([
      for (final job in await adaptive.readJobs())
        (job.type == MemoryJobType.consolidate ||
                    job.type == MemoryJobType.rebuild
                ? job.transition(
                    MemoryJobState.pending,
                    now,
                    errorCode: 'sources_changed',
                    discardProgress: true,
                  )
                : job)
            .toJson(),
    ]);
    await preferences.setMany(updates);
    _invalidatePrivateRequests();
    return true;
  });

  Future<MemoryEntry?> updateContent(
    String id,
    String content, {
    int? expectedRevision,
    bool manualEdit = true,
    List<MemoryEvidence> additionalEvidence = const [],
    FutureOr<bool> Function()? canCommit,
  }) {
    return runExclusive(() async {
      if (await canCommit?.call() == false) throw const MemoryCommitRevoked();
      final all = await readAll();
      final index = all.indexWhere((entry) => entry.id == id);
      if (index == -1 ||
          (expectedRevision != null &&
              all[index].revision != expectedRevision)) {
        return null;
      }
      final current = all[index];
      if (!manualEdit &&
          (current.source == MemorySource.manual ||
              current.metadata.userConfirmed ||
              current.metadata.userPinned)) {
        return null;
      }
      final updated = current.copyWith(
        content: content,
        source: manualEdit ? MemorySource.manual : current.source,
        updatedAt: DateTime.now().toUtc(),
        metadata: manualEdit
            ? current.metadata.copyWith(
                evidenceKind: MemoryEvidenceKind.manual,
                userConfirmed: true,
                evidence: const [],
                validity: MemoryValidity.active,
              )
            : _withAdditionalEvidence(current.metadata, additionalEvidence),
      );
      all[index] = updated;
      if (await canCommit?.call() == false) throw const MemoryCommitRevoked();
      await _writeWithCommitGuard(all, canCommit);
      if (manualEdit) _invalidatePrivateRequests();
      return updated;
    });
  }

  static MemoryMetadata _withAdditionalEvidence(
    MemoryMetadata metadata,
    List<MemoryEvidence> additional,
  ) {
    if (additional.isEmpty) return metadata;
    final byId = {
      for (final source in metadata.evidence) source.id: source,
      for (final source in additional) source.id: source,
    };
    return metadata.copyWith(evidence: byId.values.toList(growable: false));
  }

  Future<MemoryEntry?> updateType(String id, MemoryType type) {
    return runExclusive(() async {
      final all = await readAll();
      final index = all.indexWhere((entry) => entry.id == id);
      if (index == -1) return null;
      final updated = all[index].copyWith(
        type: type,
        updatedAt: DateTime.now().toUtc(),
      );
      all[index] = updated;
      await writeAll(all);
      return updated;
    });
  }

  /// Move an entry between global and an assistant scope (§14.2 scope badge).
  Future<MemoryEntry?> updateScope(
    String id, {
    required MemoryScope scope,
    String? assistantId,
  }) {
    return runExclusive(() async {
      if (scope == MemoryScope.global && assistantId != null) {
        throw ArgumentError.value(
          assistantId,
          'assistantId',
          'Must be null when scope is global',
        );
      }
      if (scope == MemoryScope.assistant &&
          (assistantId == null || assistantId.isEmpty)) {
        throw ArgumentError.value(
          assistantId,
          'assistantId',
          'Required when scope is assistant',
        );
      }
      final all = await readAll();
      final index = all.indexWhere((entry) => entry.id == id);
      if (index == -1) return null;
      final updated = all[index].copyWith(
        scope: scope,
        assistantId: assistantId,
        clearAssistantId: scope == MemoryScope.global,
        updatedAt: DateTime.now().toUtc(),
      );
      all[index] = updated;
      await writeAll(all);
      return updated;
    });
  }

  /// Soft-delete (model `memory_delete` / CONFLICT). Also strips reverse
  /// `relatedIds` references from every other entry in the same write (D-25).
  Future<bool> archive(
    String id, {
    int? expectedRevision,
    bool manualEdit = true,
    FutureOr<bool> Function()? canCommit,
  }) {
    return runExclusive(() async {
      if (await canCommit?.call() == false) throw const MemoryCommitRevoked();
      final all = await readAll();
      final index = all.indexWhere((entry) => entry.id == id);
      if (index == -1) return false;
      final current = all[index];
      if ((expectedRevision != null && current.revision != expectedRevision) ||
          (!manualEdit &&
              (current.source == MemorySource.manual ||
                  current.metadata.userConfirmed ||
                  current.metadata.userPinned))) {
        return false;
      }
      if (all[index].status == MemoryStatus.archived) {
        _stripReverseRelatedIds(all, id);
        if (await canCommit?.call() == false) throw const MemoryCommitRevoked();
        await _writeWithCommitGuard(all, canCommit);
        return true;
      }
      all[index] = all[index].copyWith(
        status: MemoryStatus.archived,
        updatedAt: DateTime.now().toUtc(),
      );
      _stripReverseRelatedIds(all, id);
      if (await canCommit?.call() == false) throw const MemoryCommitRevoked();
      await _writeWithCommitGuard(all, canCommit);
      if (manualEdit) _invalidatePrivateRequests();
      return true;
    });
  }

  Future<bool> restore(String id) {
    return runExclusive(() async {
      final all = await readAll();
      final index = all.indexWhere((entry) => entry.id == id);
      if (index == -1) return false;
      if (all[index].status == MemoryStatus.active) return true;
      final current = all[index];
      all[index] = current.copyWith(
        status: MemoryStatus.active,
        updatedAt: DateTime.now().toUtc(),
        // A restored fact is current again; it no longer points at the fact
        // that had replaced it.
        metadata: current.metadata.validity == MemoryValidity.superseded
            ? current.metadata.copyWith(
                validity: MemoryValidity.active,
                clearSupersededBy: true,
              )
            : current.metadata,
      );
      await writeAll(all);
      return true;
    });
  }

  /// Hard-delete (UI only). Also strips reverse `relatedIds` in the same
  /// write (D-25).
  /// Clear adaptive memory atomically while retaining the user's manually
  /// maintained profile unless the separate, explicit option is selected.
  /// Source exclusions survive clearing so forgetting is not silently undone.
  Future<void> clearAdaptiveMemory({
    bool includeManualProfile = false,
    Future<void> Function()? establishLearningBoundary,
  }) => runExclusive(() async {
    _invalidatePrivateRequests();
    // Only what the user entered themselves survives a clear. Automatic
    // distillation is derived content and must not be silently retained.
    final fields = includeManualProfile
        ? const <UserProfileField>[]
        : (await _readProfileFields())
              .where((field) => field.source == MemorySource.manual)
              .toList();
    await preferences.setMany(
      {
        storageKey: '[]',
        BusinessEntityKind.memoryKnowledge.sourceKey: '[]',
        BusinessEntityKind.memoryActivity.sourceKey: '[]',
        BusinessEntityKind.memoryJob.sourceKey: '[]',
        BusinessEntityKind.memoryForgetIntent.sourceKey: '[]',
        BusinessEntityKind.memoryPendingFact.sourceKey: '[]',
        _profileKey: jsonEncode([
          for (final field in fields) field.toPayload(),
        ]),
      },
      // The pipeline advances chat watermarks on this same database
      // connection. A failure rolls back both the clear and its boundary;
      // preference caches are not published until the outer commit.
      beforeCommit: establishLearningBoundary,
    );
  });

  Future<bool> hardDelete(String id) {
    return runExclusive(() async {
      final all = await readAll();
      final before = all.length;
      all.removeWhere((entry) => entry.id == id);
      if (all.length == before) return false;
      _stripReverseRelatedIds(all, id);
      await writeAll(all);
      _invalidatePrivateRequests();
      return true;
    });
  }

  /// Re-evaluate only sources from deleted conversations. Independent manual
  /// or confirmed records survive; source-only automatic records do not.
  Future<void> removeConversationSources(
    Set<String> conversationIds,
  ) => runExclusive(() async {
    if (conversationIds.isEmpty) return;
    final all = await readAll();
    final next = <MemoryEntry>[];
    final now = DateTime.now().toUtc();
    for (final memory in all) {
      final evidence = memory.metadata.evidence
          .where((source) => !conversationIds.contains(source.conversationId))
          .toList();
      if (evidence.length == memory.metadata.evidence.length) {
        next.add(memory);
        continue;
      }
      if (evidence.isEmpty &&
          memory.source != MemorySource.manual &&
          !memory.metadata.userConfirmed) {
        continue;
      }
      final unstable =
          memory.metadata.evidenceKind == MemoryEvidenceKind.observed &&
          evidence.map((source) => source.rootConversationId).toSet().length <
              3;
      next.add(
        memory.copyWith(
          updatedAt: now,
          metadata: memory.metadata.copyWith(
            evidence: evidence,
            validity: unstable
                ? MemoryValidity.uncertain
                : memory.metadata.validity,
          ),
        ),
      );
    }
    final updates = await _memoryUpdates(next);
    updates[BusinessEntityKind.memoryActivity.sourceKey] = jsonEncode([
      for (final activity in await adaptive.readActivities())
        if (!conversationIds.contains(activity.conversationId))
          activity.toJson(),
    ]);
    updates[BusinessEntityKind.memoryPendingFact.sourceKey] = jsonEncode([
      for (final fact in await adaptive.readPendingFacts())
        if (!fact.evidence.any(
          (source) => conversationIds.contains(source.conversationId),
        ))
          fact.toJson(),
    ]);
    updates[BusinessEntityKind.memoryJob.sourceKey] = jsonEncode([
      for (final job in await adaptive.readJobs())
        (conversationIds.contains(job.conversationId) ||
                    job.type == MemoryJobType.consolidate ||
                    job.type == MemoryJobType.rebuild
                ? job.transition(
                    MemoryJobState.blocked,
                    now,
                    errorCode: 'source_excluded',
                  )
                : job)
            .toJson(),
    ]);
    await preferences.setMany(updates);
    _invalidatePrivateRequests();
  });

  /// Excludes exact historical user-message sources, without storing their
  /// text. Call only for the explicitly labelled UI action, not plain delete.
  Future<int> deleteAndExcludeSources(List<String> ids) =>
      runExclusive(() => _deleteAndExcludeSourcesLocked(ids));

  /// Deletes the named facts and excludes their historical sources. The
  /// caller must already hold the exclusive write lock.
  Future<int> _deleteAndExcludeSourcesLocked(List<String> ids) async {
    final all = await readAll();
    final targets = all.where((memory) => ids.contains(memory.id)).toList();
    if (targets.isEmpty) return 0;
    final policies = await adaptive.readForgetPolicies();
    final now = DateTime.now().toUtc();
    final conversations = <String>{};
    for (final memory in targets) {
      final scopeKey = memory.scope == MemoryScope.global
          ? 'global'
          : 'assistant:${memory.assistantId}';
      final messages = memory.metadata.evidence
          .map((source) => source.messageId)
          .toSet();
      conversations.addAll(
        memory.metadata.evidence.map((source) => source.conversationId),
      );
      if (messages.isNotEmpty) {
        policies.add(
          MemoryForgetPolicy(
            id: 'forget:${memory.id}:${now.microsecondsSinceEpoch}',
            scopeKey: scopeKey,
            messageIds: messages.toList(),
            effectiveAt: now,
          ),
        );
      }
    }
    final removedIds = all
        .where(
          (memory) =>
              ids.contains(memory.id) ||
              memory.metadata.evidence.any(
                (source) => policies.any(
                  (policy) =>
                      policy.scopeKey == source.scopeKey &&
                      policy.messageIds.contains(source.messageId),
                ),
              ),
        )
        .map((memory) => memory.id)
        .toSet();
    all.removeWhere((memory) => removedIds.contains(memory.id));
    for (final id in removedIds) {
      _stripReverseRelatedIds(all, id);
    }
    final updates = await _memoryUpdates(all);
    updates[BusinessEntityKind.memoryForgetPolicy.sourceKey] = jsonEncode([
      for (final policy in policies) policy.toJson(),
    ]);
    final activities = await adaptive.readActivities();
    updates[BusinessEntityKind.memoryActivity.sourceKey] = jsonEncode([
      for (final activity in activities)
        (conversations.contains(activity.conversationId)
                ? RecentActivity(
                    conversationId: activity.conversationId,
                    assistantId: activity.assistantId,
                    scopeKey: activity.scopeKey,
                    topic: '',
                    updatedAt: activity.updatedAt,
                    sourceRevision: activity.sourceRevision,
                    excluded: true,
                  )
                : activity)
            .toJson(),
    ]);
    final jobs = await adaptive.readJobs();
    updates[BusinessEntityKind.memoryJob.sourceKey] = jsonEncode([
      for (final job in jobs)
        (conversations.contains(job.conversationId) ||
                    job.type == MemoryJobType.consolidate ||
                    job.type == MemoryJobType.rebuild
                ? job.transition(
                    MemoryJobState.blocked,
                    now,
                    errorCode: 'source_excluded',
                  )
                : job)
            .toJson(),
    ]);
    await preferences.setMany(updates);
    _invalidatePrivateRequests();
    return targets.length;
  }

  /// Resolve one pending forget request. Confirming deletes exactly the named
  /// facts in the request's scope and excludes their historical sources;
  /// dismissing only removes the request. Neither path can delete a fact the
  /// request did not name, and nothing is deleted before the user decides.
  Future<bool> resolveForgetIntent(String id, {required bool confirm}) =>
      runExclusive(() async {
        final intents = await adaptive.readForgetIntents();
        final intent = intents.where((value) => value.id == id).firstOrNull;
        if (intent == null) return false;
        if (confirm) {
          final scope = intent.scopeKey == 'global'
              ? MemoryScope.global
              : MemoryScope.assistant;
          final all = await readAll();
          final targets = [
            for (final memory in all)
              if (intent.targetMemoryIds.contains(memory.id) &&
                  memory.scope == scope &&
                  (scope == MemoryScope.global ||
                      memory.assistantId == intent.assistantId))
                memory.id,
          ];
          if (targets.isNotEmpty) {
            await _deleteAndExcludeSourcesLocked(targets);
          }
        }
        // A confirmed request already left with the write that deleted its
        // facts; this write is what removes a dismissed one.
        final remaining = [
          for (final value in await adaptive.readForgetIntents())
            if (value.id != id) value,
        ];
        await preferences.setMany({
          BusinessEntityKind.memoryForgetIntent.sourceKey: jsonEncode([
            for (final value in remaining) value.toJson(),
          ]),
        });
        _invalidatePrivateRequests();
        return true;
      });

  Future<int> hardDeleteMany(List<String> ids) {
    return runExclusive(() async {
      if (ids.isEmpty) return 0;
      final remove = ids.toSet();
      final all = await readAll();
      final before = all.length;
      all.removeWhere((entry) => remove.contains(entry.id));
      final deleted = before - all.length;
      if (deleted == 0) return 0;
      for (final id in remove) {
        _stripReverseRelatedIds(all, id);
      }
      await writeAll(all);
      _invalidatePrivateRequests();
      return deleted;
    });
  }

  /// Idempotent bidirectional `relatedIds` link (D-25).
  ///
  /// Deliberately leaves `updatedAt` alone: `relatedIds` never reaches the
  /// injected block (§7.2), so bumping the entry date here would change the
  /// snapshot hash and force a pointless full re-injection.
  Future<void> linkBidirectional(
    String a,
    String b, {
    FutureOr<bool> Function()? canCommit,
  }) {
    return runExclusive(() async {
      if (await canCommit?.call() == false) throw const MemoryCommitRevoked();
      if (a == b) return;
      final all = await readAll();
      final indexA = all.indexWhere((entry) => entry.id == a);
      final indexB = all.indexWhere((entry) => entry.id == b);
      if (indexA == -1 || indexB == -1) return;

      var changed = false;
      final entryA = all[indexA];
      final entryB = all[indexB];
      if (!entryA.relatedIds.contains(b)) {
        all[indexA] = entryA.copyWith(relatedIds: [...entryA.relatedIds, b]);
        changed = true;
      }
      if (!entryB.relatedIds.contains(a)) {
        all[indexB] = entryB.copyWith(relatedIds: [...entryB.relatedIds, a]);
        changed = true;
      }
      if (changed) {
        if (await canCommit?.call() == false) throw const MemoryCommitRevoked();
        await _writeWithCommitGuard(all, canCommit);
      }
    });
  }

  /// Hard-deletes assistant-scoped entries whose assistant no longer exists,
  /// cleaning reverse `relatedIds` in the same write.
  Future<int> deleteOrphanAssistantMemories() {
    return runExclusive(() async {
      final assistantIds = await _readAssistantIds();
      final all = await readAll();
      final orphanIds = <String>{
        for (final entry in all)
          if (entry.scope == MemoryScope.assistant &&
              (entry.assistantId == null ||
                  !assistantIds.contains(entry.assistantId)))
            entry.id,
      };
      if (orphanIds.isEmpty) return 0;
      all.removeWhere((entry) => orphanIds.contains(entry.id));
      for (final id in orphanIds) {
        _stripReverseRelatedIds(all, id);
      }
      await writeAll(all);
      return orphanIds.length;
    });
  }

  /// Returns false when an existing manual field is left untouched. A manual
  /// field is the user's own statement and outranks tool and distilled
  /// writes; only a manual source replaces it.
  Future<bool> putProfileField(
    String key,
    String value,
    MemorySource source, {
    FutureOr<bool> Function()? canWrite,
  }) {
    return runExclusive(() async {
      await _checkProfileAccess(canWrite);
      if (!UserProfileField.isValidKey(key)) {
        throw ArgumentError.value(key, 'key', 'Invalid profile field key');
      }
      final trimmed = value.trim();
      if (trimmed.isEmpty) {
        throw ArgumentError.value(
          value,
          'value',
          'Empty value clears a field; use removeProfileField',
        );
      }
      final fields = await _readProfileFields();
      final index = fields.indexWhere((field) => field.key == key);
      if (index != -1 &&
          fields[index].source == MemorySource.manual &&
          source != MemorySource.manual) {
        return false;
      }
      final next = UserProfileField(
        key: key,
        value: trimmed,
        source: source,
        updatedAt: DateTime.now().toUtc(),
      );
      if (index == -1) {
        fields.add(next);
      } else {
        fields[index] = next;
      }
      await _checkProfileAccess(canWrite);
      await _writeProfileFields(fields, canWrite: canWrite);
      return true;
    });
  }

  /// [protectManual] keeps a manual field in place; automatic callers use it
  /// so a model cannot delete what the user entered themselves.
  Future<bool> removeProfileField(
    String key, {
    FutureOr<bool> Function()? canWrite,
    bool protectManual = false,
  }) {
    return runExclusive(() async {
      await _checkProfileAccess(canWrite);
      final fields = await _readProfileFields();
      final index = fields.indexWhere((field) => field.key == key);
      if (index == -1) return false;
      if (protectManual && fields[index].source == MemorySource.manual) {
        return false;
      }
      final before = fields.length;
      fields.removeWhere((field) => field.key == key);
      await _checkProfileAccess(canWrite);
      if (fields.length == before) return false;
      await _writeProfileFields(fields, canWrite: canWrite);
      return true;
    });
  }

  static Future<void> _checkProfileAccess(
    FutureOr<bool> Function()? canWrite,
  ) async {
    if (await canWrite?.call() == false) {
      throw const UserProfileAccessRevoked();
    }
  }

  static void _validateScope(MemoryScope scope, String? assistantId) {
    if (scope == MemoryScope.global && assistantId != null) {
      throw ArgumentError.value(
        assistantId,
        'assistantId',
        'Must be null when scope is global',
      );
    }
    if (scope == MemoryScope.assistant &&
        (assistantId == null || assistantId.isEmpty)) {
      throw ArgumentError.value(
        assistantId,
        'assistantId',
        'Required when scope is assistant',
      );
    }
  }

  static String _newUniqueId(Set<String> taken) {
    var id = MemoryEntry.newId();
    // Random ids collide occasionally; retry rather than fail the write.
    for (var attempt = 0; taken.contains(id) && attempt < 16; attempt++) {
      id = MemoryEntry.newId();
    }
    if (taken.contains(id)) throw StateError('memory_id_collision');
    return id;
  }

  static String _contentKey(
    MemoryScope scope,
    String? assistantId,
    String content,
  ) {
    return '${MemoryEntry.scopeToString(scope)}\u0000${assistantId ?? ''}\u0000'
        '${MemoryEntry.normalizeContent(content)}';
  }

  static void _stripReverseRelatedIds(List<MemoryEntry> all, String targetId) {
    for (var i = 0; i < all.length; i++) {
      final entry = all[i];
      if (!entry.relatedIds.contains(targetId)) continue;
      all[i] = entry.copyWith(
        relatedIds: entry.relatedIds
            .where((id) => id != targetId)
            .toList(growable: false),
      );
    }
  }

  Future<Set<String>> _readAssistantIds() async {
    await preferences.load();
    final raw = preferences.getString(_assistantsKey);
    if (raw == null || raw.isEmpty) return const <String>{};
    try {
      final decoded = jsonDecode(raw) as List<dynamic>;
      return {
        for (final item in decoded)
          if (item is Map && item['id'] is String) item['id'] as String,
      };
    } catch (_) {
      throw StateError('json_blob_store_corrupt:$_assistantsKey');
    }
  }

  Future<List<UserProfileField>> _readProfileFields() async {
    await preferences.load();
    final raw = preferences.getString(_profileKey);
    if (raw == null || raw.isEmpty) return <UserProfileField>[];
    try {
      final decoded = jsonDecode(raw) as List<dynamic>;
      return [
        for (final item in decoded)
          UserProfileField.fromPayload((item as Map).cast<String, dynamic>()),
      ];
    } catch (_) {
      throw StateError('json_blob_store_corrupt:$_profileKey');
    }
  }

  Future<void> _writeProfileFields(
    List<UserProfileField> fields, {
    FutureOr<bool> Function()? canWrite,
  }) async {
    await preferences.setMany({
      _profileKey: jsonEncode(
        fields.map((field) => field.toPayload()).toList(),
      ),
    }, beforeCommit: () => _checkProfileAccess(canWrite));
  }
}
