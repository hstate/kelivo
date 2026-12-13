import 'dart:convert';

import '../../database/business_data.dart';
import '../../database/business_preferences.dart';
import '../../models/adaptive_memory.dart';
import '../../models/memory_entry.dart';

/// Thrown inside the storage transaction when the last-moment authority or
/// source check fails. The batch is rolled back; callers treat it as "not
/// published", never as a storage failure.
class _CommitRevoked implements Exception {
  const _CommitRevoked();
}

/// Persistent derived records share the existing business transaction/backup
/// path. Model requests never execute under this store's exclusive lock.
class AdaptiveMemoryRepository {
  AdaptiveMemoryRepository(this.preferences);
  final BusinessPreferences preferences;

  Future<List<Map<String, dynamic>>> _read(BusinessEntityKind kind) async {
    await preferences.load();
    final raw = preferences.getString(kind.sourceKey);
    if (raw == null) return [];
    return [
      for (final item in jsonDecode(raw) as List)
        (item as Map).cast<String, dynamic>(),
    ];
  }

  Future<List<UserKnowledgeSnapshot>> readKnowledge() async => [
    for (final row in await _read(BusinessEntityKind.memoryKnowledge))
      UserKnowledgeSnapshot.fromJson(row),
  ];
  Future<List<RecentActivity>> readActivities() async => [
    for (final row in await _read(BusinessEntityKind.memoryActivity))
      RecentActivity.fromJson(row),
  ];
  Future<List<MemoryForgetPolicy>> readForgetPolicies() async => [
    for (final row in await _read(BusinessEntityKind.memoryForgetPolicy))
      MemoryForgetPolicy.fromJson(row),
  ];
  Future<List<MemoryForgetIntent>> readForgetIntents() async => [
    for (final row in await _read(BusinessEntityKind.memoryForgetIntent))
      MemoryForgetIntent.fromJson(row),
  ];
  Future<List<MemoryPendingFact>> readPendingFacts() async => [
    for (final row in await _read(BusinessEntityKind.memoryPendingFact))
      MemoryPendingFact.fromJson(row),
  ];

  Future<List<MemoryJob>> readJobs() async => [
    for (final row in await _read(BusinessEntityKind.memoryJob))
      MemoryJob.fromJson(row),
  ];

  /// Validate exact source revisions, validity, scope and the three-session
  /// rule against authoritative facts. Request readers must apply this again
  /// after restore; deserializing a cache alone is never authorization.
  static List<KnowledgeClaim> validClaims(
    UserKnowledgeSnapshot snapshot,
    Iterable<MemoryEntry> memories,
    DateTime now, {
    bool requireStableObservations = true,
  }) {
    final sources = {for (final memory in memories) memory.id: memory};
    return snapshot.claims.where((claim) {
      if (!isMemoryScopeKey(snapshot.scopeKey) ||
          claim.sourceRevisions.isEmpty ||
          !KnowledgeClaim.sections.contains(claim.section) ||
          (claim.evidenceKind != MemoryEvidenceKind.explicit &&
              claim.evidenceKind != MemoryEvidenceKind.observed)) {
        return false;
      }
      final conversations = <String>{};
      for (final entry in claim.sourceRevisions.entries) {
        final memory = sources[entry.key];
        if (memory == null ||
            memory.revision != entry.value ||
            memory.status != MemoryStatus.active ||
            !memory.metadata.usableAt(now) ||
            memory.metadata.evidence.any(
              (source) =>
                  source.scopeKey !=
                  (memory.scope == MemoryScope.global
                      ? 'global'
                      : 'assistant:${memory.assistantId}'),
            ) ||
            (claim.evidenceKind == MemoryEvidenceKind.explicit &&
                !{
                  MemoryEvidenceKind.manual,
                  MemoryEvidenceKind.explicit,
                  MemoryEvidenceKind.requested,
                }.contains(memory.metadata.evidenceKind)) ||
            (snapshot.scopeKey == 'global' &&
                memory.scope != MemoryScope.global) ||
            (memory.scope == MemoryScope.assistant &&
                snapshot.scopeKey != 'assistant:${memory.assistantId}')) {
          return false;
        }
        conversations.addAll(
          memory.metadata.evidence.map((e) => e.rootConversationId),
        );
      }
      return !requireStableObservations ||
          claim.evidenceKind != MemoryEvidenceKind.observed ||
          conversations.length >= 3;
    }).toList();
  }

  Future<bool> saveKnowledge(
    UserKnowledgeSnapshot next, {
    required Future<List<MemoryEntry>> Function() readMemories,
    required bool Function() canCommit,
    required DateTime now,
    Map<String, int>? expectedRevisions,
    Future<bool> Function()? validateEvidence,
  }) => preferences.runExclusiveMutation(() async {
    if (!canCommit()) return false;
    final memories = await readMemories();
    if (expectedRevisions != null &&
        !_sameRevisions(memories, expectedRevisions, next.scopeKey, now)) {
      return false;
    }
    if (validateEvidence != null && !await validateEvidence()) return false;
    if (validClaims(next, memories, now).length != next.claims.length) {
      return false;
    }
    final all = await readKnowledge();
    final previous = all
        .where((value) => value.scopeKey == next.scopeKey)
        .firstOrNull;
    if (next.revision != (previous?.revision ?? 0) + 1) return false;
    // A model returning no usable conclusions is not a user request to clear
    // a previously valid profile. Explicit deletion has its own write path.
    if (next.claims.isEmpty &&
        previous != null &&
        validClaims(previous, memories, now).isNotEmpty) {
      return false;
    }
    if (!canCommit()) return false;
    all.removeWhere((value) => value.scopeKey == next.scopeKey);
    all.add(next);
    try {
      await preferences.setMany(
        {
          BusinessEntityKind.memoryKnowledge.sourceKey: jsonEncode([
            for (final value in all) value.toJson(),
          ]),
        },
        // The guard runs inside the same SQLite transaction as the write, so
        // an authority or source change that arrived while awaiting rolls the
        // batch back instead of publishing a stale conclusion.
        beforeCommit: () async {
          if (!canCommit()) throw const _CommitRevoked();
          if (validateEvidence != null && !await validateEvidence()) {
            throw const _CommitRevoked();
          }
          final latest = await readMemories();
          if (expectedRevisions != null &&
              !_sameRevisions(latest, expectedRevisions, next.scopeKey, now)) {
            throw const _CommitRevoked();
          }
          if (validClaims(next, latest, now).length != next.claims.length) {
            throw const _CommitRevoked();
          }
          if (!canCommit()) throw const _CommitRevoked();
        },
      );
    } on _CommitRevoked {
      return false;
    }
    return true;
  });

  Future<void> putActivity(
    RecentActivity next, {
    bool Function()? canCommit,
  }) => preferences.runExclusiveMutation(() async {
    if (canCommit != null && !canCommit()) return;
    final all = await readActivities();
    final previous = all
        .where((value) => value.conversationId == next.conversationId)
        .firstOrNull;
    if (previous != null &&
        (previous.excluded || previous.sourceRevision > next.sourceRevision)) {
      return;
    }
    all.removeWhere((value) => value.conversationId == next.conversationId);
    all.add(next);
    try {
      await preferences.setMany(
        {
          BusinessEntityKind.memoryActivity.sourceKey: jsonEncode([
            for (final value in all) value.toJson(),
          ]),
        },
        // Access can be revoked while the store awaits, so the last check
        // shares the write transaction instead of only guarding the start.
        beforeCommit: () async {
          if (canCommit != null && !canCommit()) throw const _CommitRevoked();
        },
      );
    } on _CommitRevoked {
      // Nothing is published; a tombstone or cleared list stays intact.
    }
  });

  Future<void> excludeActivity(String conversationId) =>
      excludeActivities([conversationId]);

  /// Keep reference-only tombstones so later capture cannot restore removed
  /// activity text. The caller selects only rows visible in management.
  Future<void> excludeActivities(Iterable<String> conversationIds) =>
      preferences.runExclusiveMutation(() async {
        final ids = conversationIds.toSet();
        final all = await readActivities();
        final next = [
          for (final value in all)
            if (ids.contains(value.conversationId))
              RecentActivity(
                conversationId: value.conversationId,
                assistantId: value.assistantId,
                scopeKey: value.scopeKey,
                topic: '',
                updatedAt: value.updatedAt,
                sourceRevision: value.sourceRevision,
                excluded: true,
              )
            else
              value,
        ];
        await preferences.setString(
          BusinessEntityKind.memoryActivity.sourceKey,
          jsonEncode([for (final value in next) value.toJson()]),
        );
      });

  /// Revoke one execution without allowing its late completion to overwrite
  /// the user's cancellation. No evidence text is kept in a cancelled task.
  Future<bool> cancelJob(MemoryJob expected, DateTime now) =>
      preferences.runExclusiveMutation(() async {
        final all = await readJobs();
        final current = all.where((job) => job.id == expected.id).firstOrNull;
        if (current == null ||
            current.state == MemoryJobState.completed ||
            current.runId != expected.runId ||
            current.sourceRevision != expected.sourceRevision ||
            current.createdAt != expected.createdAt) {
          return false;
        }
        final cancelled = current.transition(
          MemoryJobState.blocked,
          now,
          errorCode: 'user_cancelled',
          discardProgress: true,
        );
        await preferences.setString(
          BusinessEntityKind.memoryJob.sourceKey,
          jsonEncode([
            for (final job in all)
              (job.id == current.id ? cancelled : job).toJson(),
          ]),
        );
        return true;
      });

  Future<bool> claimJob(
    MemoryJob next, {
    bool Function()? canCommit,
    bool requireExisting = false,
  }) => preferences.runExclusiveMutation(() async {
    if (canCommit != null && !canCommit()) return false;
    final all = await readJobs();
    if (requireExisting &&
        !all.any(
          (job) =>
              job.id == next.id &&
              job.state != MemoryJobState.blocked &&
              job.state != MemoryJobState.completed,
        )) {
      return false;
    }
    if (all.any(
      (job) =>
          job.id == next.id &&
          (job.state == MemoryJobState.running ||
              (job.lastErrorCode == 'source_excluded' && !next.userInitiated)),
    )) {
      return false;
    }
    all.removeWhere((job) => job.id == next.id);
    all.add(next);
    await preferences.setString(
      BusinessEntityKind.memoryJob.sourceKey,
      jsonEncode([for (final job in all) job.toJson()]),
    );
    return true;
  });

  Future<bool> putJob(MemoryJob next, {bool Function()? canCommit}) =>
      preferences.runExclusiveMutation(() async {
        if (canCommit != null && !canCommit()) return false;
        final all = await readJobs();
        final current = all.where((job) => job.id == next.id).firstOrNull;
        // A late callback may neither recreate a cleared row nor overwrite a
        // newer execution. Manual restart must go through claimJob instead.
        if (current == null && next.state != MemoryJobState.pending) {
          return false;
        }
        if (next.runId != null && current?.runId != next.runId) return false;
        if (current?.lastErrorCode == 'source_excluded') return false;
        if (current?.state == MemoryJobState.running && next.runId == null) {
          return false;
        }
        all.removeWhere((value) => value.id == next.id);
        all.add(next);
        await preferences.setString(
          BusinessEntityKind.memoryJob.sourceKey,
          jsonEncode([for (final value in all) value.toJson()]),
        );
        return true;
      });

  /// Whether the authoritative facts this scope can still draw from are
  /// exactly the revision set the request was built from.
  static bool _sameRevisions(
    List<MemoryEntry> memories,
    Map<String, int> expected,
    String scopeKey,
    DateTime now,
  ) {
    final relevant = memories
        .where(
          (memory) =>
              memory.status == MemoryStatus.active &&
              memory.metadata.usableAt(now) &&
              (scopeKey == 'global'
                  ? memory.scope == MemoryScope.global
                  : memory.scope == MemoryScope.global ||
                        'assistant:${memory.assistantId}' == scopeKey),
        )
        .toList();
    return relevant.length == expected.length &&
        relevant.every((memory) => expected[memory.id] == memory.revision);
  }

  /// Called on launch/foreground. Running jobs from a dead process retry;
  /// blocked jobs are retained for explicit user action, never silently lost.
  Future<void> recoverInterruptedJobs(DateTime now) =>
      preferences.runExclusiveMutation(() async {
        final all = await readJobs();
        await preferences.setString(
          BusinessEntityKind.memoryJob.sourceKey,
          jsonEncode([
            for (final job in all)
              (job.state == MemoryJobState.running
                      ? job.transition(MemoryJobState.pending, now)
                      : job)
                  .toJson(),
          ]),
        );
      });
}
