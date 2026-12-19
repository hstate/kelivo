import 'dart:convert';
import 'dart:developer' show log;

import '../../database/memory_writer_sqlite_store.dart';
import '../../models/memory_entry.dart';
import '../../models/user_profile_field.dart';
import 'memory_claim_prompt.dart';
import 'memory_claim_response.dart';
import 'memory_cognition.dart';
import 'memory_defaults_format.dart' as defaults_format;
import 'memory_engine_models.dart';
import 'memory_engine_policy.dart';
import 'memory_relevance.dart';
import 'memory_writer_worker.dart';

enum MemoryRecallStatus { available, empty, denied, unavailable }

final class MemoryEngineRecall {
  MemoryEngineRecall({
    required this.status,
    required List<String> manualInstructions,
    required List<String> automaticInstructions,
    required List<MemoryEngineFact> facts,
    required List<UserProfileField> profileFields,
    required List<MemoryEntry> memories,
    List<MemoryEngineClaim> claims = const [],
    required this.denied,
    required this.unknown,
    required this.truncated,
  }) : manualInstructions = List.unmodifiable(manualInstructions),
       automaticInstructions = List.unmodifiable(automaticInstructions),
       facts = List.unmodifiable(facts),
       profileFields = List.unmodifiable(profileFields),
       memories = List.unmodifiable(memories),
       claims = List.unmodifiable(claims);

  final MemoryRecallStatus status;
  final List<String> manualInstructions;
  final List<String> automaticInstructions;
  final List<MemoryEngineFact> facts;
  final List<UserProfileField> profileFields;
  final List<MemoryEntry> memories;
  final List<MemoryEngineClaim> claims;
  final int denied;
  final int unknown;
  final bool truncated;

  List<String> get instructions =>
      List.unmodifiable({...manualInstructions, ...automaticInstructions});

  static final deniedResult = MemoryEngineRecall(
    status: MemoryRecallStatus.denied,
    manualInstructions: [],
    automaticInstructions: [],
    facts: [],
    profileFields: [],
    memories: [],
    claims: [],
    denied: 0,
    unknown: 0,
    truncated: false,
  );
}

enum ManualReplaceStatus { applied, conflict, notFound, denied }

final class ManualReplaceResult {
  const ManualReplaceResult(this.status, {this.entry, this.revision});

  final ManualReplaceStatus status;
  final MemoryEntry? entry;
  final int? revision;
}

/// Host adapter port for authoritative manual/profile storage. It never
/// bypasses MemoryEngine for model reads; only management adapters call it.
abstract interface class MemoryManualPort {
  Future<List<MemoryEntry>> readMemories();
  Future<MemoryEntry> createManual({
    required MemoryScope scope,
    String? assistantId,
    required MemoryType type,
    required String content,
    required MemorySource source,
  });
  Future<ManualReplaceResult> replaceManual({
    required String id,
    required String content,
    required int expectedRevision,
  });
  Future<bool> removeManual({
    required String id,
    required int expectedRevision,
  });
  Future<List<UserProfileField>> readProfileFields();
  Future<void> writeProfileField({
    required String key,
    required String value,
    required MemorySource source,
    required bool Function() canWrite,
  });
  Future<bool> removeProfileField(String key);
}

typedef MemoryHistorySearch =
    Future<String> Function({
      required String query,
      required int limit,
      String? conversationId,
      String? currentConversationId,
      required String assistantId,
    });

/// A ticket can only be created by [MemoryEngine.previewForget]. Model tool
/// inputs never carry this type; confirmation remains a user action.
final class MemoryForgetTicket {
  MemoryForgetTicket._(
    this._owner, {
    required this.assistantId,
    required this.targets,
    required this.previewImpact,
    required this.allowed,
    this.conversationId,
  });

  final Object _owner;
  final String assistantId;
  final String? conversationId;
  final List<MemoryEngineExclusionTarget> targets;
  final MemoryEngineExclusionImpact previewImpact;
  final bool allowed;
  bool _used = false;
}

/// R3 facade: the only read path for automatic facts and policy-gated manual
/// reads used by the isolated route. Source validity is rechecked on every
/// call; the stored facts and task rows are not authorization.
String _queryDigest(String value) {
  var h1 = 0x811c9dc5;
  var h2 = 0x9e3779b9;
  for (final unit in value.codeUnits) {
    h1 = ((h1 ^ unit) * 0x01000193) & 0xffffffff;
    h2 = ((h2 ^ (unit + 0x9e37)) * 0x85ebca6b) & 0xffffffff;
  }
  return '${value.length}:$h1:$h2';
}

final class MemoryEngine {
  MemoryEngine({
    required MemoryWriterSqliteStore store,
    required this.manual,
    required this.permissionsFor,
    this.searchHistory,
    DateTime Function()? now,
    this.policy = const MemoryEnginePolicy(),
  }) : _store = store,
       _now = now ?? DateTime.now;

  final MemoryWriterSqliteStore _store;
  final MemoryManualPort manual;
  final MemoryEnginePermissions Function(String assistantId, String? stream)
  permissionsFor;
  final MemoryHistorySearch? searchHistory;
  final DateTime Function() _now;
  final MemoryEnginePolicy policy;
  final Map<String, _SelectionCacheEntry> _selectionCache = {};
  int selectionCacheHits = 0;
  int selectionCacheMisses = 0;

  MemoryAccessRequest _access({
    required MemoryEnginePermissions permissions,
    required MemoryEnginePurpose purpose,
    MemoryEngineScope scope = MemoryEngineScope.assistant,
    String? targetAssistantId,
    MemoryEngineStatus status = MemoryEngineStatus.active,
    MemoryEngineSourceState sourceState = MemoryEngineSourceState.valid,
    DateTime? validUntil,
    bool evidenceKnown = true,
    bool profileDerived = false,
  }) => MemoryAccessRequest(
    permissions: permissions,
    purpose: purpose,
    scope: scope,
    targetAssistantId: targetAssistantId,
    status: status,
    sourceState: sourceState,
    now: _now(),
    validUntil: validUntil,
    evidenceKnown: evidenceKnown,
    profileDerived: profileDerived,
  );

  Future<MemoryEngineRecall> recall({
    required String assistantId,
    String? stream,
    required MemoryEnginePurpose purpose,
    int autoLimit = 64,
    int instructionBudget = 6000,
    bool includeProfile = false,
  }) async {
    try {
      final permissions = permissionsFor(assistantId, stream);
      if (permissions.temporary) {
        return MemoryEngineRecall.deniedResult;
      }
      final memories = await manual.readMemories();
      final authorizedMemories = <MemoryEntry>[];
      final manualInstructions = <String>[];
      final seenInstructions = <String>{};
      var manualBudget = instructionBudget;
      final manualDenied = _manualVisible(
        memories,
        permissions,
        purpose,
        authorizedMemories,
      );
      if (purpose == MemoryEnginePurpose.recall ||
          purpose == MemoryEnginePurpose.preview ||
          purpose == MemoryEnginePurpose.toolRead) {
        final instructions =
            authorizedMemories
                .where(
                  (entry) =>
                      entry.type == MemoryType.instruction &&
                      entry.content.trim().length <= 8192,
                )
                .toList()
              ..sort((a, b) {
                final byTime = b.updatedAt.compareTo(a.updatedAt);
                return byTime != 0 ? byTime : a.id.compareTo(b.id);
              });
        var count = 0;
        for (final entry in instructions) {
          if (count >= 16) break;
          final text = entry.content.trim();
          if (text.isEmpty ||
              text.length > manualBudget ||
              !seenInstructions.add(text)) {
            continue;
          }
          manualInstructions.add(text);
          manualBudget -= text.length;
          count++;
        }
      }
      final facts = await _store.readEngineFacts(
        assistantId: assistantId,
        now: _now(),
        permissions: permissions,
        purpose: purpose,
        policy: policy,
        limit: autoLimit,
      );
      final automaticInstructions = <String>[];
      if (purpose == MemoryEnginePurpose.recall ||
          purpose == MemoryEnginePurpose.preview) {
        for (final fact in facts.usable) {
          if (fact.kind != 'instruction') continue;
          final text = fact.text.trim();
          if (text.isNotEmpty && seenInstructions.add(text)) {
            automaticInstructions.add(text);
          }
        }
      }
      final claimsRead = await _store.readEngineClaims(
        assistantId: assistantId,
        now: _now(),
        permissions: permissions,
        purpose: purpose,
        policy: policy,
      );
      final profileFields = <UserProfileField>[];
      if (includeProfile) {
        final profileDecision = policy.evaluate(
          _access(
            permissions: permissions,
            purpose: purpose,
            scope: MemoryEngineScope.assistant,
            targetAssistantId: assistantId,
            profileDerived: true,
          ),
        );
        if (profileDecision.usable) {
          profileFields.addAll(await manual.readProfileFields());
        }
      }
      final any =
          authorizedMemories.isNotEmpty ||
          facts.usable.isNotEmpty ||
          claimsRead.usable.isNotEmpty ||
          profileFields.isNotEmpty;
      return MemoryEngineRecall(
        status: any ? MemoryRecallStatus.available : MemoryRecallStatus.empty,
        manualInstructions: List.unmodifiable(manualInstructions),
        automaticInstructions: List.unmodifiable(automaticInstructions),
        facts: facts.usable,
        profileFields: List.unmodifiable(profileFields),
        memories: List.unmodifiable(authorizedMemories),
        claims: claimsRead.usable,
        denied: facts.denied + claimsRead.denied + manualDenied,
        unknown: facts.unknown + claimsRead.unknown,
        truncated: facts.truncated,
      );
    } catch (error) {
      log(
        'memory_engine recall failed',
        name: 'memory',
        error: error.runtimeType,
      );
      _selectionCache.clear();
      return MemoryEngineRecall.deniedResult;
    }
  }

  /// Drops cached relevance selections (for example when the writer is
  /// disposed or permissions are revoked).
  void clearSelectionCache() => _selectionCache.clear();

  int _manualVisible(
    List<MemoryEntry> source,
    MemoryEnginePermissions permissions,
    MemoryEnginePurpose purpose,
    List<MemoryEntry> output,
  ) {
    var denied = 0;
    for (final entry in source) {
      if (entry.status != MemoryStatus.active) {
        denied++;
        continue;
      }
      final scope = entry.scope == MemoryScope.global
          ? MemoryEngineScope.global
          : MemoryEngineScope.assistant;
      final decision = policy.evaluate(
        _access(
          permissions: permissions,
          purpose: purpose,
          scope: scope,
          targetAssistantId: scope == MemoryEngineScope.global
              ? null
              : entry.assistantId,
          evidenceKnown:
              entry.content.trim().isNotEmpty &&
              entry.sourceKnown &&
              (entry.source == MemorySource.manual ||
                  entry.source == MemorySource.tool),
        ),
      );
      if (!decision.usable) {
        denied++;
        continue;
      }
      output.add(entry);
    }
    return denied;
  }

  static String formatDefaultsSuffix(List<String> defaults) =>
      defaults_format.formatDefaultsSuffix(defaults);

  static String formatDefaultsSuffixWithinTokenBudget(
    List<String> defaults,
    int maxTokens,
  ) => defaults_format.formatDefaultsSuffixWithinTokenBudget(
    defaults,
    maxTokens,
  );

  /// Fresh per-dispatch defaults for request assembly. Without a current
  /// user query this is the R2/R3 explicit-instruction list; with one it adds
  /// relevant confirmed facts, supported claims and, on continuation, recent
  /// allowed conversation snippets under the whole-item budget.
  Future<List<String>> recallInstructionDefaults(
    String assistantId,
    MemoryEnginePurpose purpose, {
    String? stream,
    String? query,
    int budgetTokens = 0,
    Set<String> temporaryStreams = const {},
  }) async {
    final result = await recall(
      assistantId: assistantId,
      stream: stream,
      purpose: purpose,
      autoLimit: 64,
    );
    if (result.status != MemoryRecallStatus.available &&
        result.status != MemoryRecallStatus.empty) {
      return const [];
    }
    if (query == null || query.trim().isEmpty) {
      return result.instructions;
    }
    final permissions = permissionsFor(assistantId, stream);
    final now = _now();
    final sortedTemp = temporaryStreams.toList()..sort();
    final cacheKey = jsonEncode([
      assistantId,
      purpose.name,
      stream ?? '',
      _queryDigest(query),
      budgetTokens,
      permissions.assistantId,
      permissions.memoryEnabled,
      permissions.autoLearnEnabled,
      permissions.profileEnabled,
      permissions.historyEnabled,
      permissions.summaryEnabled,
      permissions.globalReadEnabled,
      permissions.globalWriteEnabled,
      permissions.temporary,
      sortedTemp,
    ]);
    final cached = _selectionCache[cacheKey];
    if (cached != null &&
        cached.epoch == _store.mutationEpoch &&
        (cached.earliestExpiry == null ||
            now.isBefore(cached.earliestExpiry!)) &&
        await _store.revalidateSelectionDeps(
          assistantId: assistantId,
          factRevisions: cached.factRevisions,
          claimRevisions: cached.claimRevisions,
          continuityUpdatedAt: cached.continuityUpdatedAt,
          now: now,
          temporaryStreams: temporaryStreams,
        )) {
      selectionCacheHits++;
      return cached.items;
    }
    selectionCacheMisses++;
    _selectionCache.remove(cacheKey);
    final continuity = permissions.historyEnabled
        ? await _store.readRecentContinuity(
            assistantId: assistantId,
            currentStream: stream,
            now: now,
            permissions: permissions,
            policy: policy,
            temporaryStreams: temporaryStreams,
          )
        : const <MemoryContinuityCandidate>[];
    final selection = memorySelectDefaults(
      query: query,
      instructions: result.instructions,
      facts: [
        for (final fact in result.facts)
          if (fact.kind != 'instruction')
            MemoryRelevantFact(id: fact.id, kind: fact.kind, text: fact.text),
      ],
      claims: [
        for (final claim in result.claims)
          MemoryRelevantClaim(
            id: claim.id,
            type: claim.type,
            statement: claim.statement,
            when: claim.when,
            exceptions: claim.exceptions,
          ),
      ],
      continuity: continuity,
      budgetTokens: budgetTokens,
    );
    final items = <String>[
      ...selection.items,
      if (selection.clarifyHint != null) selection.clarifyHint!,
    ];
    final factById = {for (final fact in result.facts) fact.id: fact};
    final claimById = {for (final claim in result.claims) claim.id: claim};
    DateTime? earliest;
    void consider(DateTime? until) {
      if (until == null) return;
      if (earliest == null || until.isBefore(earliest!)) earliest = until;
    }

    final factRevisions = <String, int>{};
    for (final id in selection.factIds) {
      final fact = factById[id];
      if (fact == null) continue;
      factRevisions[id] = fact.revision;
      consider(fact.validUntil);
    }
    final claimRevisions = <String, int>{};
    for (final id in selection.claimIds) {
      final claim = claimById[id];
      if (claim == null) continue;
      claimRevisions[id] = claim.revision;
      consider(claim.until);
    }
    final continuityUpdatedAt = <String, int>{
      for (final candidate in continuity)
        if (selection.continuityStreams.contains(candidate.stream))
          candidate.stream: candidate.updatedAtMicros,
    };
    if (items.isNotEmpty) {
      _selectionCache[cacheKey] = _SelectionCacheEntry(
        items: List.unmodifiable(items),
        factRevisions: factRevisions,
        claimRevisions: claimRevisions,
        continuityUpdatedAt: continuityUpdatedAt,
        earliestExpiry: earliest,
        epoch: _store.mutationEpoch,
      );
      if (_selectionCache.length > 8) {
        _selectionCache.remove(_selectionCache.keys.first);
      }
    }
    return items;
  }

  MemoryEngineControlResult _deniedControl() =>
      const MemoryEngineControlResult(MemoryEngineControlStatus.denied);

  Future<MemoryEngineControlResult> correctAutomatic({
    required String assistantId,
    required String factId,
    required int expectedRevision,
    String? replacement,
    MemoryScope replacementScope = MemoryScope.assistant,
    String? replacementAssistantId,
  }) async {
    final permissions = permissionsFor(assistantId, null);
    final access = policy.evaluate(
      _access(
        permissions: permissions,
        purpose: MemoryEnginePurpose.toolWrite,
        scope: MemoryEngineScope.assistant,
        targetAssistantId: assistantId,
      ),
    );
    if (!access.usable) return _deniedControl();
    final text = replacement?.trim() ?? '';
    final replacementAssistant = replacementScope == MemoryScope.assistant
        ? (replacementAssistantId ?? assistantId)
        : null;
    if (text.isNotEmpty) {
      final replacementAccess = policy.evaluate(
        _access(
          permissions: permissions,
          purpose: MemoryEnginePurpose.toolWrite,
          scope: replacementScope == MemoryScope.global
              ? MemoryEngineScope.global
              : MemoryEngineScope.assistant,
          targetAssistantId: replacementAssistant,
        ),
      );
      if (!replacementAccess.usable) return _deniedControl();
    }
    final result = await _store.correctFact(
      key: factId,
      assistantId: assistantId,
      expectedRevision: expectedRevision,
      now: _now(),
    );
    if (result.status != MemoryEngineControlStatus.applied ||
        result.affected != 1) {
      return result;
    }
    if (text.isNotEmpty) {
      await manual.createManual(
        scope: replacementScope,
        assistantId: replacementAssistant,
        type: MemoryType.instruction,
        content: text,
        source: MemorySource.manual,
      );
    }
    return result;
  }

  Future<MemoryEngineControlResult> deleteAutomatic({
    required String assistantId,
    required String factId,
    required int expectedRevision,
  }) async {
    final permissions = permissionsFor(assistantId, null);
    final access = policy.evaluate(
      _access(
        permissions: permissions,
        purpose: MemoryEnginePurpose.toolWrite,
        scope: MemoryEngineScope.assistant,
        targetAssistantId: assistantId,
      ),
    );
    if (!access.usable) return _deniedControl();
    return _store.deleteFact(
      key: factId,
      assistantId: assistantId,
      expectedRevision: expectedRevision,
      now: _now(),
    );
  }

  Future<ManualReplaceResult> correctManual({
    required String assistantId,
    required String memoryId,
    required String replacement,
    required int expectedRevision,
  }) async {
    final permissions = permissionsFor(assistantId, null);
    if (permissions.temporary || !permissions.memoryEnabled) {
      return const ManualReplaceResult(ManualReplaceStatus.denied);
    }
    final memories = await manual.readMemories();
    final matches = memories.where((entry) => entry.id == memoryId);
    if (matches.isEmpty) {
      return const ManualReplaceResult(ManualReplaceStatus.notFound);
    }
    final entry = matches.first;
    final access = _manualWriteAccess(permissions, entry);
    if (!access || !entry.sourceKnown || entry.source != MemorySource.manual) {
      return const ManualReplaceResult(ManualReplaceStatus.denied);
    }
    if (replacement.trim().isEmpty) {
      return const ManualReplaceResult(ManualReplaceStatus.denied);
    }
    return manual.replaceManual(
      id: memoryId,
      content: replacement.trim(),
      expectedRevision: expectedRevision,
    );
  }

  Future<MemoryEngineControlResult> deleteManual({
    required String assistantId,
    required String memoryId,
    required int expectedRevision,
  }) async {
    final permissions = permissionsFor(assistantId, null);
    if (permissions.temporary || !permissions.memoryEnabled) {
      return _deniedControl();
    }
    final memories = await manual.readMemories();
    final matches = memories.where((entry) => entry.id == memoryId);
    if (matches.isEmpty) {
      return const MemoryEngineControlResult(
        MemoryEngineControlStatus.notFound,
      );
    }
    final entry = matches.first;
    final access = _manualWriteAccess(permissions, entry);
    if (!access || !entry.sourceKnown || entry.source != MemorySource.manual) {
      return _deniedControl();
    }
    if (entry.updatedAt.microsecondsSinceEpoch != expectedRevision) {
      return const MemoryEngineControlResult(
        MemoryEngineControlStatus.conflict,
      );
    }
    final removed = await manual.removeManual(
      id: memoryId,
      expectedRevision: expectedRevision,
    );
    return MemoryEngineControlResult(
      removed
          ? MemoryEngineControlStatus.applied
          : MemoryEngineControlStatus.conflict,
      affected: removed ? 1 : 0,
    );
  }

  Future<MemoryEngineControlResult> clearManual({
    required String assistantId,
    Set<String>? memoryIds,
    Set<String>? profileKeys,
  }) async {
    final permissions = permissionsFor(assistantId, null);
    if (permissions.temporary || !permissions.memoryEnabled) {
      return _deniedControl();
    }
    var affected = 0;
    final profileAccess = profileKeys == null
        ? null
        : policy.evaluate(
            _access(
              permissions: permissions,
              purpose: MemoryEnginePurpose.toolWrite,
              scope: MemoryEngineScope.assistant,
              targetAssistantId: assistantId,
              profileDerived: true,
            ),
          );
    if (profileAccess != null && !profileAccess.usable) {
      return _deniedControl();
    }
    if (memoryIds != null) {
      final memories = await manual.readMemories();
      final selected = <MemoryEntry>[];
      for (final entry in memories) {
        if (!memoryIds.contains(entry.id)) continue;
        if (!entry.sourceKnown || entry.source != MemorySource.manual) {
          continue;
        }
        if (!_manualWriteAccess(permissions, entry)) return _deniedControl();
        selected.add(entry);
      }
      for (final entry in selected) {
        if (await manual.removeManual(
          id: entry.id,
          expectedRevision: entry.updatedAt.microsecondsSinceEpoch,
        )) {
          affected++;
        }
      }
    }
    if (profileKeys != null) {
      for (final key in profileKeys) {
        if (await manual.removeProfileField(key)) affected++;
      }
    }
    return MemoryEngineControlResult(
      MemoryEngineControlStatus.applied,
      affected: affected,
    );
  }

  Future<MemoryEngineControlResult> clearAutomatic(String assistantId) async {
    final permissions = permissionsFor(assistantId, null);
    final access = policy.evaluate(
      _access(
        permissions: permissions,
        purpose: MemoryEnginePurpose.maintenance,
        scope: MemoryEngineScope.assistant,
        targetAssistantId: assistantId,
      ),
    );
    if (!access.usable) return _deniedControl();
    final removed = await _store.clearAutomatic(
      assistantId: assistantId,
      now: _now(),
    );
    return MemoryEngineControlResult(
      MemoryEngineControlStatus.applied,
      affected: removed,
    );
  }

  /// R4: synthesizes or rebuilds limited claims. The model is called at most
  /// once per incremental pass and once per rebuild batch, always under the
  /// process-wide single model permit. Claims never re-trigger consolidation.
  Future<MemoryConsolidationOutcome> consolidateClaims({
    required String assistantId,
    required Future<String> Function(String prompt) generate,
    bool rebuild = false,
    bool force = false,
  }) async {
    final permissions = permissionsFor(assistantId, null);
    final access = policy.evaluate(
      _access(
        permissions: permissions,
        purpose: MemoryEnginePurpose.maintenance,
        scope: MemoryEngineScope.assistant,
        targetAssistantId: assistantId,
      ),
    );
    if (!access.usable) return MemoryConsolidationOutcome.denied;
    final input = await _store.readConsolidationInput(
      assistantId: assistantId,
      now: _now(),
      permissions: permissions,
      policy: policy,
    );
    if (!rebuild && !input.dirty) return MemoryConsolidationOutcome.unchanged;
    if (rebuild && !force && !input.dirty) {
      return MemoryConsolidationOutcome.unchanged;
    }
    if (input.facts.isEmpty) return MemoryConsolidationOutcome.noMaterial;
    final existingPromptClaims = <MemoryClaimPromptClaim>[];
    final factAliasById = <String, String>{};
    for (var i = 0; i < input.facts.length; i++) {
      factAliasById[input.facts[i].fact.id] = 'f${i + 1}';
    }
    for (final claim in input.claims.take(40)) {
      existingPromptClaims.add(
        MemoryClaimPromptClaim(
          type: memoryClaimTypeName(claim.type),
          statement: claim.statement,
          when: claim.when,
          exceptions: claim.exceptions,
          refs: [
            for (final ref in claim.refs)
              if (factAliasById[ref] != null) factAliasById[ref]!,
          ],
        ),
      );
    }
    if (!rebuild) {
      final aliases = <String, String>{
        for (final entry in factAliasById.entries) entry.value: entry.key,
      };
      final prompt = buildMemoryClaimPrompt(
        facts: [
          for (var i = 0; i < input.facts.length; i++)
            MemoryClaimPromptFact(
              alias: 'f${i + 1}',
              kind: input.facts[i].fact.kind,
              text: input.facts[i].fact.text,
              roots: input.facts[i].roots,
            ),
        ],
        existingClaims: existingPromptClaims,
        focusRefs: aliases.keys.toSet(),
        now: _now(),
      );
      final String raw;
      try {
        raw = await MemoryModelPermit.shared.run(() => generate(prompt));
      } catch (_) {
        return MemoryConsolidationOutcome.failed;
      }
      final parsed = parseMemoryClaimResponse(
        raw,
        allowedFactAliases: aliases.keys.toSet(),
        permitsText: isR2WriterSafeText,
      );
      if (parsed.status == MemoryClaimResponseStatus.invalid) {
        return MemoryConsolidationOutcome.failed;
      }
      final drafts = [
        for (final draft in parsed.claims)
          MemoryClaimDraft(
            type: draft.type,
            statement: draft.statement,
            when: draft.when,
            exceptions: draft.exceptions,
            refs: [for (final alias in draft.refs) aliases[alias]!],
            until: draft.until,
          ),
      ];
      final outcome = await _store.applyIncrementalClaims(
        assistantId: assistantId,
        now: _now(),
        drafts: drafts,
        expectedSnapshot: input.snapshot,
      );
      return outcome == MemoryConsolidationOutcome.applied &&
              parsed.status == MemoryClaimResponseStatus.empty
          ? MemoryConsolidationOutcome.applied
          : outcome;
    }
    const batchSize = 6;
    final totalBatches = (input.facts.length + batchSize - 1) ~/ batchSize;
    await _store.startClaimRebuild(
      assistantId: assistantId,
      snapshot: input.snapshot,
      totalBatches: totalBatches,
    );
    var state = await _store.readClaimRebuildState(assistantId);
    for (var batch = 0; batch < totalBatches; batch++) {
      if (state.completed.contains(batch)) continue;
      final start = batch * batchSize;
      final end = start + batchSize > input.facts.length
          ? input.facts.length
          : start + batchSize;
      final slice = input.facts.sublist(start, end);
      final aliases = <String, String>{
        for (var i = 0; i < slice.length; i++) 'f${i + 1}': slice[i].fact.id,
      };
      final prompt = buildMemoryClaimPrompt(
        facts: [
          for (var i = 0; i < slice.length; i++)
            MemoryClaimPromptFact(
              alias: 'f${i + 1}',
              kind: slice[i].fact.kind,
              text: slice[i].fact.text,
              roots: slice[i].roots,
            ),
        ],
        existingClaims: const [],
        focusRefs: aliases.keys.toSet(),
        rebuild: true,
        batchIndex: batch + 1,
        batchCount: totalBatches,
        now: _now(),
      );
      final String raw;
      try {
        raw = await MemoryModelPermit.shared.run(() => generate(prompt));
      } catch (_) {
        return MemoryConsolidationOutcome.failed;
      }
      final parsed = parseMemoryClaimResponse(
        raw,
        allowedFactAliases: aliases.keys.toSet(),
        permitsText: isR2WriterSafeText,
      );
      if (parsed.status == MemoryClaimResponseStatus.invalid) {
        return MemoryConsolidationOutcome.failed;
      }
      final drafts = [
        for (final draft in parsed.claims)
          MemoryClaimDraft(
            type: draft.type,
            statement: draft.statement,
            when: draft.when,
            exceptions: draft.exceptions,
            refs: [for (final alias in draft.refs) aliases[alias]!],
            until: draft.until,
          ),
      ];
      final written = await _store.writeClaimRebuildBatch(
        assistantId: assistantId,
        snapshot: input.snapshot,
        batch: batch,
        drafts: drafts,
      );
      if (!written) return MemoryConsolidationOutcome.stale;
      state = await _store.readClaimRebuildState(assistantId);
    }
    return _store.commitClaimRebuild(
      assistantId: assistantId,
      now: _now(),
      snapshot: input.snapshot,
    );
  }

  Future<MemoryEngineControlResult> correctClaim({
    required String assistantId,
    required String claimId,
    required int expectedRevision,
    String? statement,
    String? when,
    List<String>? exceptions,
  }) async {
    final permissions = permissionsFor(assistantId, null);
    final access = policy.evaluate(
      _access(
        permissions: permissions,
        purpose: MemoryEnginePurpose.toolWrite,
        scope: MemoryEngineScope.assistant,
        targetAssistantId: assistantId,
      ),
    );
    if (!access.usable) return _deniedControl();
    return _store.correctClaim(
      assistantId: assistantId,
      claimKey: claimId,
      expectedRevision: expectedRevision,
      now: _now(),
      statement: statement,
      when: when,
      exceptions: exceptions,
    );
  }

  Future<MemoryEngineControlResult> deleteClaim({
    required String assistantId,
    required String claimId,
    required int expectedRevision,
  }) async {
    final permissions = permissionsFor(assistantId, null);
    final access = policy.evaluate(
      _access(
        permissions: permissions,
        purpose: MemoryEnginePurpose.toolWrite,
        scope: MemoryEngineScope.assistant,
        targetAssistantId: assistantId,
      ),
    );
    if (!access.usable) return _deniedControl();
    return _store.deleteClaim(
      assistantId: assistantId,
      claimKey: claimId,
      expectedRevision: expectedRevision,
      now: _now(),
    );
  }

  bool _manualWriteAccess(
    MemoryEnginePermissions permissions,
    MemoryEntry entry,
  ) {
    final scope = entry.scope == MemoryScope.global
        ? MemoryEngineScope.global
        : MemoryEngineScope.assistant;
    return policy
        .evaluate(
          _access(
            permissions: permissions,
            purpose: MemoryEnginePurpose.toolWrite,
            scope: scope,
            targetAssistantId: scope == MemoryEngineScope.global
                ? null
                : entry.assistantId,
          ),
        )
        .usable;
  }

  static const MemoryEngineExclusionImpact _emptyExclusionImpact =
      MemoryEngineExclusionImpact(
        factIds: [],
        unresolvedTargets: [],
        removesRuleCount: 0,
      );

  bool _forgetAccess(MemoryEnginePermissions permissions, String assistantId) {
    if (assistantId.isEmpty) return false;
    return policy
        .evaluate(
          _access(
            permissions: permissions,
            purpose: MemoryEnginePurpose.toolWrite,
            scope: MemoryEngineScope.assistant,
            targetAssistantId: assistantId,
          ),
        )
        .usable;
  }

  Future<List<MemoryEngineExclusionTarget>> _ownedForgetTargets(
    String assistantId,
    List<MemoryEngineExclusionTarget> targets,
  ) async {
    final owned = <MemoryEngineExclusionTarget>[];
    for (final target in targets) {
      if (await _store.isTargetOwnedBy(target, assistantId)) {
        owned.add(target);
      }
    }
    return owned;
  }

  static bool _sameExclusionImpact(
    MemoryEngineExclusionImpact a,
    MemoryEngineExclusionImpact b,
  ) {
    if (a.removesRuleCount != b.removesRuleCount ||
        a.factIds.length != b.factIds.length ||
        a.unresolvedTargets.length != b.unresolvedTargets.length) {
      return false;
    }
    final aFacts = a.factIds.toSet();
    if (!aFacts.containsAll(b.factIds)) return false;
    final aUnresolved = {
      for (final target in a.unresolvedTargets)
        '${target.stream}\u0000${target.messageId}',
    };
    for (final target in b.unresolvedTargets) {
      if (!aUnresolved.contains('${target.stream}\u0000${target.messageId}')) {
        return false;
      }
    }
    return true;
  }

  Future<MemoryForgetTicket> previewForget({
    required String assistantId,
    required List<MemoryEngineExclusionTarget> targets,
    String? conversationId,
  }) async {
    final permissions = permissionsFor(assistantId, conversationId);
    if (!_forgetAccess(permissions, assistantId)) {
      return MemoryForgetTicket._(
        this,
        assistantId: assistantId,
        conversationId: conversationId,
        targets: const [],
        previewImpact: _emptyExclusionImpact,
        allowed: false,
      );
    }
    final owned = await _ownedForgetTargets(assistantId, targets);
    if (targets.isNotEmpty && owned.isEmpty) {
      return MemoryForgetTicket._(
        this,
        assistantId: assistantId,
        conversationId: conversationId,
        targets: const [],
        previewImpact: _emptyExclusionImpact,
        allowed: false,
      );
    }
    final impact = await _store.previewSourceExclusion(owned);
    return MemoryForgetTicket._(
      this,
      assistantId: assistantId,
      conversationId: conversationId,
      targets: List.unmodifiable(owned),
      previewImpact: impact,
      allowed: true,
    );
  }

  Future<MemoryEngineExclusionImpact> previewForgetImpact({
    required String assistantId,
    required List<MemoryEngineExclusionTarget> targets,
    String? conversationId,
  }) async {
    final permissions = permissionsFor(assistantId, conversationId);
    if (!_forgetAccess(permissions, assistantId)) {
      return _emptyExclusionImpact;
    }
    final owned = await _ownedForgetTargets(assistantId, targets);
    return _store.previewSourceExclusion(owned);
  }

  Future<MemoryEngineExclusionImpact?> confirmForget(
    MemoryForgetTicket ticket,
  ) async {
    if (!identical(ticket._owner, this) || ticket._used) return null;
    ticket._used = true;
    if (!ticket.allowed) return null;
    final permissions = permissionsFor(
      ticket.assistantId,
      ticket.conversationId,
    );
    if (!_forgetAccess(permissions, ticket.assistantId)) return null;
    final owned = await _ownedForgetTargets(ticket.assistantId, ticket.targets);
    if (owned.length != ticket.targets.length) return null;
    final current = await _store.previewSourceExclusion(ticket.targets);
    if (!_sameExclusionImpact(ticket.previewImpact, current)) return null;
    return _store.excludeSources(
      targets: ticket.targets,
      now: _now(),
      assistantId: ticket.assistantId,
    );
  }

  Future<int> removeActivity({
    required String assistantId,
    required String conversationId,
  }) async {
    if (permissionsFor(assistantId, null).temporary) return 0;
    return _store.removeActivity(
      stream: conversationId,
      assistantId: assistantId,
      now: _now(),
    );
  }

  /// Policy-gated model tools. Destructive/ambiguous changes are never made
  /// by a model tool; it receives a structured confirmation-required reply.
  Future<String?> handleTool({
    required String name,
    required Map<String, dynamic> args,
    required String assistantId,
    String? conversationId,
  }) async {
    final permissions = permissionsFor(assistantId, conversationId);
    if (permissions.temporary) {
      return _toolError('temporary_conversation', name);
    }
    switch (name) {
      case 'memory_read':
        if (!permissions.memoryEnabled) {
          return _toolError('memory_denied', name);
        }
        final result = await recall(
          assistantId: assistantId,
          stream: conversationId,
          purpose: MemoryEnginePurpose.toolRead,
          includeProfile: false,
        );
        if (result.status == MemoryRecallStatus.denied) {
          return _toolError('memory_denied', name);
        }
        return jsonEncode({
          'memories': [
            for (final entry in result.memories)
              {
                'source': 'manual',
                'type': MemoryEntry.typeToString(entry.type),
                'scope': MemoryEntry.scopeToString(entry.scope),
                'content': entry.content,
              },
            for (final fact in result.facts)
              {
                'source': 'automatic',
                'type': fact.kind,
                'scope': 'assistant',
                'content': fact.text,
              },
          ],
        });
      case 'memory_search_profile':
        if (!permissions.profileEnabled) {
          return _toolError('profile_disabled', name);
        }
        final profile = await recall(
          assistantId: assistantId,
          stream: conversationId,
          purpose: MemoryEnginePurpose.toolRead,
          includeProfile: true,
        );
        final query = (args['query'] ?? '').toString().trim().toLowerCase();
        return jsonEncode({
          'profile': [
            for (final field in profile.profileFields)
              if (query.isEmpty ||
                  field.key.toLowerCase().contains(query) ||
                  field.value.toLowerCase().contains(query))
                {'key': field.key, 'value': field.value},
          ],
        });
      case 'update_user_profile':
        final key = (args['key'] ?? '').toString();
        final value = (args['value'] ?? '').toString().trim();
        if (!UserProfileField.isValidKey(key) || value.isEmpty) {
          return _toolError('invalid_profile_field', name);
        }
        final access = policy.evaluate(
          _access(
            permissions: permissions,
            purpose: MemoryEnginePurpose.toolWrite,
            scope: MemoryEngineScope.assistant,
            targetAssistantId: assistantId,
            profileDerived: true,
          ),
        );
        if (!access.usable) return _toolError('profile_write_denied', name);
        await manual.writeProfileField(
          key: key,
          value: value,
          source: MemorySource.tool,
          canWrite: () =>
              !permissionsFor(assistantId, conversationId).temporary &&
              permissionsFor(assistantId, conversationId).profileEnabled,
        );
        return jsonEncode({'updated': key});
      case 'chat_search':
        final access = policy.evaluate(
          _access(
            permissions: permissions,
            purpose: MemoryEnginePurpose.historySearch,
            scope: MemoryEngineScope.assistant,
            targetAssistantId: assistantId,
          ),
        );
        if (!access.usable || searchHistory == null) {
          return _toolError('history_search_denied', name);
        }
        final query = (args['query'] ?? '').toString().trim();
        if (query.isEmpty) return _toolError('invalid_query', name);
        final rawLimit = args['limit'];
        final limit = rawLimit is int
            ? rawLimit.clamp(1, 20)
            : int.tryParse('$rawLimit')?.clamp(1, 20) ?? 10;
        return searchHistory!(
          query: query,
          limit: limit,
          conversationId: args['conversation_id']?.toString(),
          currentConversationId: conversationId,
          assistantId: assistantId,
        );
      default:
        return jsonEncode({
          'error': 'confirmation_required',
          'tool': name,
          'message':
              'Changes require an explicit user confirmation in the memory UI.',
        });
    }
  }

  static String _toolError(String code, String name) => jsonEncode({
    'error': code,
    'tool': name,
    'message': 'The memory operation was not allowed.',
  });
}

final class _SelectionCacheEntry {
  const _SelectionCacheEntry({
    required this.items,
    required this.factRevisions,
    required this.claimRevisions,
    required this.continuityUpdatedAt,
    required this.earliestExpiry,
    required this.epoch,
  });

  final List<String> items;
  final Map<String, int> factRevisions;
  final Map<String, int> claimRevisions;
  final Map<String, int> continuityUpdatedAt;
  final DateTime? earliestExpiry;
  final int epoch;
}
