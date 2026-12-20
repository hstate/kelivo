import 'dart:async';
import 'dart:convert';
import 'dart:developer' show log;

import 'package:crypto/crypto.dart';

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
import 'memory_tool_replay.dart';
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
    List<String> scopedAutomaticInstructions = const [],
    List<MemoryEngineClaim> claims = const [],
    required this.denied,
    required this.unknown,
    required this.truncated,
    this.claimsTruncated = false,
  }) : manualInstructions = List.unmodifiable(manualInstructions),
       automaticInstructions = List.unmodifiable(automaticInstructions),
       scopedAutomaticInstructions = List.unmodifiable(
         scopedAutomaticInstructions,
       ),
       facts = List.unmodifiable(facts),
       profileFields = List.unmodifiable(profileFields),
       memories = List.unmodifiable(memories),
       claims = List.unmodifiable(claims);

  final MemoryRecallStatus status;
  final List<String> manualInstructions;

  /// Durable automatic instructions safe as general defaults.
  final List<String> automaticInstructions;

  /// Task/project-scoped instructions kept for query-matched recall only.
  final List<String> scopedAutomaticInstructions;
  final List<MemoryEngineFact> facts;
  final List<UserProfileField> profileFields;
  final List<MemoryEntry> memories;
  final List<MemoryEngineClaim> claims;
  final int denied;
  final int unknown;
  final bool truncated;
  final bool claimsTruncated;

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

/// Optional durable-manual operations used by cross-store corrections.
///
/// The production manual store and the isolated fact store live in different
/// caches although they share SQLite. This port makes the manual side
/// idempotent by operation id so a crash-recovery pass can find or create the
/// exact replacement without duplicating a user's manual items, and roll back
/// only the entry this operation created.
abstract interface class MemoryManualOperationPort {
  Future<MemoryOperationManualEntry> ensureOperationManual({
    required String operationId,
    required MemoryScope scope,
    String? assistantId,
    required MemoryType type,
    required String content,
    required MemorySource source,
  });

  Future<MemoryEntry?> findOperationManual(String operationId);

  Future<bool> removeOperationManual({
    required String operationId,
    required MemoryEntry entry,
  });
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
    required this._store,
    required this.manual,
    required this.permissionsFor,
    this.searchHistory,
    DateTime Function()? now,
    this.policy = const MemoryEnginePolicy(),
    this._allowMemoryWrites,
  }) : _now = now ?? DateTime.now;

  final MemoryWriterSqliteStore _store;
  final MemoryManualPort manual;
  final MemoryEnginePermissions Function(String assistantId, String? stream)
  permissionsFor;
  final MemoryHistorySearch? searchHistory;
  final DateTime Function() _now;
  final MemoryEnginePolicy policy;
  final bool Function()? _allowMemoryWrites;
  final Map<String, _SelectionCacheEntry> _selectionCache = {};
  int selectionCacheHits = 0;
  int selectionCacheMisses = 0;

  /// Model-facing writes are only executed when the host declares them. A
  /// null callback keeps the non-isolated default; the isolated route passes
  /// an explicit `false` so an undeclared write tool cannot persist anything.
  bool _toolWritesAllowed() => _allowMemoryWrites?.call() ?? true;

  static const Set<String> _toolWriteNames = {
    'memory_update',
    'memory_edit',
    'memory_delete',
    'update_user_profile',
  };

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
      final scopedAutomaticInstructions = <String>[];
      if (purpose == MemoryEnginePurpose.recall ||
          purpose == MemoryEnginePurpose.preview) {
        for (final fact in facts.usable) {
          if (fact.kind != 'instruction') continue;
          final text = fact.text.trim();
          if (text.isEmpty || !seenInstructions.add(text)) continue;
          if (isDurableInstructionText(text)) {
            automaticInstructions.add(text);
          } else {
            scopedAutomaticInstructions.add(text);
          }
        }
      }
      final claimsRead = await _store.readEngineClaims(
        assistantId: assistantId,
        now: _now(),
        permissions: permissions,
        purpose: purpose,
        policy: policy,
        limit: autoLimit,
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
        scopedAutomaticInstructions: List.unmodifiable(
          scopedAutomaticInstructions,
        ),
        facts: facts.usable,
        profileFields: List.unmodifiable(profileFields),
        memories: List.unmodifiable(authorizedMemories),
        claims: claimsRead.usable,
        denied: facts.denied + claimsRead.denied + manualDenied,
        unknown: facts.unknown + claimsRead.unknown,
        truncated: facts.truncated,
        claimsTruncated: claimsRead.truncated,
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

  /// Records content-free zero-selection metadata when the actual outbound
  /// path had no block (denied, temporary, unavailable or zero budget).
  Future<void> recordEmptySelection({
    required String assistantId,
    required String outcome,
    bool permissionExcluded = false,
    bool budgetExcluded = false,
  }) async {
    try {
      await _store.recordSelectionMeta(
        assistantId: assistantId,
        meta: MemorySelectionMeta(
          at: _now(),
          outcome: outcome,
          permissionExcluded: permissionExcluded,
          budgetExcluded: budgetExcluded,
        ),
      );
    } catch (_) {
      // Diagnostic metadata must never alter the host request.
    }
  }

  /// Most recent actual outbound selection metadata (content-free). Null when
  /// no actual dispatch has been recorded or permission is not maintenance.
  Future<MemorySelectionMeta?> lastSelectionMeta({
    required String assistantId,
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
    if (!access.usable) return null;
    return _store.readSelectionMeta(assistantId);
  }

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
    bool recordSelection = false,
  }) async {
    final result = await recall(
      assistantId: assistantId,
      stream: stream,
      purpose: purpose,
      autoLimit: 64,
      includeProfile: true,
    );
    if (result.status != MemoryRecallStatus.available &&
        result.status != MemoryRecallStatus.empty) {
      if (recordSelection) {
        await recordEmptySelection(
          assistantId: assistantId,
          outcome: result.status == MemoryRecallStatus.denied
              ? 'denied'
              : 'unavailable',
          permissionExcluded: result.status == MemoryRecallStatus.denied,
        );
      }
      return const [];
    }
    final at = _now();
    if (query == null || query.trim().isEmpty) {
      if (recordSelection) {
        final instructionCount = result.instructions.length;
        try {
          await _store.recordSelectionMeta(
            assistantId: assistantId,
            meta: MemorySelectionMeta(
              at: at,
              outcome: instructionCount > 0 ? 'selected' : 'empty',
              instructionCount: instructionCount,
              itemCount: instructionCount,
              estimatedTokens: memoryEstimateTokens(
                result.instructions.join(' '),
              ),
              permissionExcluded: result.denied > 0 || result.unknown > 0,
              truncated: result.truncated || result.claimsTruncated,
            ),
          );
        } catch (_) {}
      }
      return result.instructions;
    }
    final permissions = permissionsFor(assistantId, stream);
    final now = _now();
    final scopedAutomatic = <String>[
      for (final text in result.scopedAutomaticInstructions)
        if (memoryCandidateScore(query, text) > 0) text,
    ];
    final selectedInstructions = <String>[
      ...result.manualInstructions,
      ...result.automaticInstructions,
      ...scopedAutomatic,
    ];
    final sortedTemp = temporaryStreams.toList()..sort();
    final instructionDigest = _queryDigest(selectedInstructions.join('\u0000'));
    final claimsDigest = _queryDigest(
      result.claims
          .map((claim) => '${claim.id}:${claim.revision}:${claim.until}')
          .join('\u0000'),
    );
    final profileDigest = _queryDigest(
      result.profileFields
          .map(
            (field) =>
                '${field.key}:${field.value}:'
                '${field.updatedAt.microsecondsSinceEpoch}',
          )
          .join('\u0000'),
    );
    final cacheKey = jsonEncode([
      assistantId,
      purpose.name,
      stream ?? '',
      _queryDigest(query),
      budgetTokens,
      memoryIsCoreference(query) ? now.millisecondsSinceEpoch ~/ 60000 : 0,
      selectedInstructions.length,
      instructionDigest,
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
      claimsDigest,
      profileDigest,
    ]);
    final continuityFingerprint = permissions.historyEnabled
        ? await _store.recentContinuityFingerprint(
            assistantId: assistantId,
            currentStream: stream,
            now: now,
            temporaryStreams: temporaryStreams,
          )
        : '';
    final cached = _selectionCache[cacheKey];
    if (cached != null &&
        cached.epoch == _store.mutationEpoch &&
        cached.continuityFingerprint == continuityFingerprint &&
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
      if (recordSelection && cached.selectionMeta != null) {
        try {
          await _store.recordSelectionMeta(
            assistantId: assistantId,
            meta: cached.selectionMeta!.withAt(at),
          );
        } catch (_) {}
      }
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
      instructions: selectedInstructions,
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
            refs: claim.refs,
          ),
      ],
      continuity: continuity,
      budgetTokens: budgetTokens,
      now: now,
      coreProfileLines: [
        for (final field in result.profileFields)
          '${field.key}: ${field.value}',
      ],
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
    final itemKeys = selection.items.toSet();
    final selectedInstructionCount = selectedInstructions
        .where(itemKeys.contains)
        .length;
    final meta = MemorySelectionMeta(
      at: at,
      outcome: selection.clarifyHint != null && selection.items.isEmpty
          ? 'clarified'
          : selection.items.isEmpty
          ? 'empty'
          : 'selected',
      instructionCount: selectedInstructionCount,
      factCount: selection.factIds.length,
      claimCount: selection.claimIds.length,
      coreContextCount: selection.coreContextCount,
      itemCount: selection.items.length,
      estimatedTokens: selection.items.fold<int>(
        0,
        (sum, item) => sum + memoryEstimateTokens(item),
      ),
      usedRecentContinuity: selection.continuityStreams.isNotEmpty,
      usedCoreContext: selection.coreContextCount > 0,
      clarified: selection.clarifyHint != null,
      permissionExcluded: result.denied > 0 || result.unknown > 0,
      budgetExcluded: selection.budgetDropped > 0,
      truncated: result.truncated || result.claimsTruncated,
    );
    if (recordSelection) {
      try {
        await _store.recordSelectionMeta(assistantId: assistantId, meta: meta);
      } catch (_) {}
    }
    if (items.isNotEmpty) {
      _selectionCache[cacheKey] = _SelectionCacheEntry(
        items: List.unmodifiable(items),
        factRevisions: factRevisions,
        claimRevisions: claimRevisions,
        continuityUpdatedAt: continuityUpdatedAt,
        continuityFingerprint: continuityFingerprint,
        earliestExpiry: earliest,
        epoch: _store.mutationEpoch,
        selectionMeta: meta,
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
    final factKind = await _store.activeFactKind(
      assistantId: assistantId,
      factId: factId,
    );
    if (factKind == null) {
      return const MemoryEngineControlResult(
        MemoryEngineControlStatus.notFound,
      );
    }
    if (text.isNotEmpty && manual is MemoryManualOperationPort) {
      final operationPort = manual as MemoryManualOperationPort;
      final begun = await _store.beginFactCorrectionOperation(
        assistantId: assistantId,
        key: factId,
        expectedRevision: expectedRevision,
        replacement: text,
        replacementScope: replacementScope,
        replacementAssistantId: replacementAssistant,
        now: _now(),
      );
      final operationId = begun.operationId;
      if (begun.status != MemoryEngineControlStatus.applied ||
          operationId == null) {
        return MemoryEngineControlResult(begun.status);
      }
      MemoryOperationManualEntry? ensured;
      try {
        ensured = await operationPort.ensureOperationManual(
          operationId: operationId,
          scope: replacementScope,
          assistantId: replacementAssistant,
          type: factKind == 'instruction'
              ? MemoryType.instruction
              : MemoryType.workflow,
          content: text,
          source: MemorySource.manual,
        );
        final result = await _completeCorrectionOperation(
          operationId: operationId,
          targetKey: factId,
        );
        if (result.status != MemoryEngineControlStatus.applied ||
            result.affected != 1) {
          if (ensured.owned) {
            try {
              await operationPort.removeOperationManual(
                operationId: operationId,
                entry: ensured.entry,
              );
            } catch (_) {
              // Journal still protects the pending target; recovery reconciles.
            }
          }
          try {
            await _store.abortFactCorrectionOperation(operationId: operationId);
          } catch (_) {
            // Leave the fail-closed journal for the next foreground recovery.
          }
        }
        return result;
      } catch (_) {
        if (ensured != null && ensured.owned) {
          try {
            await operationPort.removeOperationManual(
              operationId: operationId,
              entry: ensured.entry,
            );
          } catch (_) {
            // Recovery uses migrationIds to reconcile without duplicating.
          }
        }
        try {
          await _store.abortFactCorrectionOperation(operationId: operationId);
        } catch (_) {
          // The pending fact stays hidden until recovery retries safely.
        }
        rethrow;
      }
    }
    MemoryEntry? created;
    if (text.isNotEmpty) {
      created = await manual.createManual(
        scope: replacementScope,
        assistantId: replacementAssistant,
        type: factKind == 'instruction'
            ? MemoryType.instruction
            : MemoryType.workflow,
        content: text,
        source: MemorySource.manual,
      );
    }
    MemoryEngineControlResult result;
    try {
      result = await _store.correctFact(
        key: factId,
        assistantId: assistantId,
        expectedRevision: expectedRevision,
        now: _now(),
      );
    } catch (_) {
      if (created != null) {
        try {
          await manual.removeManual(
            id: created.id,
            expectedRevision: created.updatedAt.microsecondsSinceEpoch,
          );
        } catch (_) {
          // The replacement may remain as a manual entry the user can remove.
        }
      }
      rethrow;
    }
    if ((result.status != MemoryEngineControlStatus.applied ||
            result.affected != 1) &&
        created != null) {
      try {
        await manual.removeManual(
          id: created.id,
          expectedRevision: created.updatedAt.microsecondsSinceEpoch,
        );
      } catch (_) {
        // Best-effort rollback; the fact itself was not changed.
      }
    }
    return result;
  }

  /// Complete a durable correction and treat a concurrent completion as
  /// success. Once the first caller commits, the journal row is gone; the
  /// target's `lastCorrectionOperation` marker proves this operation already
  /// won, so a second recovery/adoption must not remove the manual result.
  Future<MemoryEngineControlResult> _completeCorrectionOperation({
    required String operationId,
    required String targetKey,
  }) async {
    final result = await _store.completeFactCorrectionOperation(
      operationId: operationId,
      now: _now(),
    );
    if (result.status != MemoryEngineControlStatus.notFound) return result;
    final revision = await _store.completedCorrectionRevision(
      key: targetKey,
      operationId: operationId,
    );
    if (revision == null) return result;
    return MemoryEngineControlResult(
      MemoryEngineControlStatus.applied,
      revision: revision,
      affected: 1,
    );
  }

  /// Clean up operation-owned manual entries whose parked correction was
  /// cancelled by source exclusion. Receipts contain only a content digest;
  /// a user-edited entry has a different digest and is deliberately kept.
  Future<void> _recoverCancelledCorrectionManuals(
    MemoryManualOperationPort port,
  ) async {
    final receipts = await _store.listCancelledCorrectionOperations();
    for (final receipt in receipts) {
      try {
        final operationId = receipt['operationId'] as String;
        final assistantId = receipt['assistant'] as String;
        final digest = receipt['replacementDigest'] as String;
        final scope = receipt['replacementScope'] == 'global'
            ? MemoryScope.global
            : MemoryScope.assistant;
        final replacementAssistant = receipt['replacementAssistantId'];
        final permissions = permissionsFor(assistantId, null);
        final access = policy.evaluate(
          _access(
            permissions: permissions,
            purpose: MemoryEnginePurpose.toolWrite,
            scope: MemoryEngineScope.assistant,
            targetAssistantId: assistantId,
          ),
        );
        final replacementAccess = policy.evaluate(
          _access(
            permissions: permissions,
            purpose: MemoryEnginePurpose.toolWrite,
            scope: scope == MemoryScope.global
                ? MemoryEngineScope.global
                : MemoryEngineScope.assistant,
            targetAssistantId: replacementAssistant is String
                ? replacementAssistant
                : null,
          ),
        );
        if (!access.usable || !replacementAccess.usable) continue;
        final entry = await port.findOperationManual(operationId);
        if (entry != null) {
          final entryDigest = sha256
              .convert(utf8.encode(entry.content))
              .toString();
          if (entryDigest == digest) {
            await port.removeOperationManual(
              operationId: operationId,
              entry: entry,
            );
          }
        }
        await _store.deleteCorrectionCancellation(operationId);
      } catch (_) {
        // Keep the receipt for the next foreground opportunity.
      }
    }
  }

  /// Foreground crash recovery for durable cross-store corrections. The
  /// target fact stayed `pending` (hidden from recall/claims) until both the
  /// idempotent manual replacement and corrected fact commit. Revoked
  /// permissions or write errors keep the journal and the fact hidden.
  Future<int> recoverPendingFactCorrections() async {
    final MemoryManualOperationPort? port = manual is MemoryManualOperationPort
        ? manual as MemoryManualOperationPort
        : null;
    if (port == null) return 0;
    await _recoverCancelledCorrectionManuals(port);
    final pending = await _store.listPendingFactCorrections();
    var recovered = 0;
    for (final op in pending) {
      try {
        final permissions = permissionsFor(op.assistantId, null);
        final access = policy.evaluate(
          _access(
            permissions: permissions,
            purpose: MemoryEnginePurpose.toolWrite,
            scope: MemoryEngineScope.assistant,
            targetAssistantId: op.assistantId,
          ),
        );
        if (!access.usable) continue;
        final replacementAccess = policy.evaluate(
          _access(
            permissions: permissions,
            purpose: MemoryEnginePurpose.toolWrite,
            scope: op.replacementScope == MemoryScope.global
                ? MemoryEngineScope.global
                : MemoryEngineScope.assistant,
            targetAssistantId: op.replacementAssistantId,
          ),
        );
        if (!replacementAccess.usable) continue;
        final ensured = await port.ensureOperationManual(
          operationId: op.operationId,
          scope: op.replacementScope,
          assistantId: op.replacementAssistantId,
          type: op.isInstruction ? MemoryType.instruction : MemoryType.workflow,
          content: op.replacement,
          source: MemorySource.manual,
        );
        final result = await _completeCorrectionOperation(
          operationId: op.operationId,
          targetKey: op.factId,
        );
        if (result.status == MemoryEngineControlStatus.applied) {
          recovered++;
          continue;
        }
        if (ensured.owned) {
          try {
            await port.removeOperationManual(
              operationId: op.operationId,
              entry: ensured.entry,
            );
          } catch (_) {
            // Leave owned manual and journal for a later reconciliation.
          }
        }
        try {
          await _store.abortFactCorrectionOperation(
            operationId: op.operationId,
          );
        } catch (_) {
          // Journal remains fail-closed.
        }
      } catch (_) {
        // Keep the journal for the next foreground opportunity.
      }
    }
    return recovered;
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
    if (permissions.temporary) {
      return _deniedControl();
    }
    // Clearing saved memories still needs the memory feature's authority, but
    // clearing the user's own shared profile fields is a data-subject action
    // that must remain possible after they turn the profile/memory feature off.
    if (memoryIds != null && !permissions.memoryEnabled) {
      return _deniedControl();
    }
    var affected = 0;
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
    if ((memoryIds != null || profileKeys != null) && affected == 0) {
      return const MemoryEngineControlResult(
        MemoryEngineControlStatus.notFound,
      );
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
        purpose: MemoryEnginePurpose.toolWrite,
        scope: MemoryEngineScope.assistant,
        targetAssistantId: assistantId,
      ),
    );
    if (!access.usable) return _deniedControl();
    final removed = await _store.clearAutomatic(
      assistantId: assistantId,
      now: _now(),
    );
    // Profile fields are shared, unowned records. Clearing one assistant's
    // automatic layer must not guess ownership or delete those shared values;
    // clearing manual profile fields is a separate explicit user action.
    final port = manual is MemoryManualOperationPort
        ? manual as MemoryManualOperationPort
        : null;
    if (port != null) {
      await _recoverCancelledCorrectionManuals(port);
    }
    return MemoryEngineControlResult(
      MemoryEngineControlStatus.applied,
      affected: removed,
    );
  }

  /// Content-free progress of a full claim rebuild, revalidated against the
  /// current maintenance permission before reading any metadata.
  Future<ClaimRebuildProgress> claimRebuildProgress({
    required String assistantId,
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
    if (!access.usable) return ClaimRebuildProgress.empty;
    return _store.readClaimRebuildProgress(assistantId);
  }

  /// Content-free diagnostic metadata for the latest consolidation run.
  /// Revalidates maintenance permission before reading local metadata.
  Future<MemoryConsolidationDiagnostic?> claimRebuildDiagnostic({
    required String assistantId,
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
    if (!access.usable) return null;
    return _store.readConsolidationDiagnostic(assistantId);
  }

  /// R4: synthesizes or rebuilds limited claims. The model is called at most
  /// once per incremental pass and once per rebuild batch, always under the
  /// process-wide single model permit. Claims never re-trigger consolidation.
  Future<MemoryConsolidationOutcome> consolidateClaims({
    required String assistantId,
    required Future<String> Function(String prompt) generate,
    Future<MemoryGeneratedText> Function(String prompt)? generateDetailed,
    bool rebuild = false,
    bool force = false,
    bool Function()? isCancelled,
    FutureOr<bool> Function()? permitReady,
    void Function(int completed, int total)? onProgress,
  }) async {
    final watch = Stopwatch()..start();
    var batchTotal = 0;
    var batchIndex = 0;
    var candidateCount = 0;
    var acceptedCount = 0;
    var rejectedCount = 0;
    var rejectReasons = const <String, int>{};
    String? finishReason;
    var emptyContent = false;
    var truncated = false;

    Future<MemoryConsolidationOutcome> finish(
      MemoryConsolidationOutcome outcome, {
      required MemoryConsolidationStage stage,
      required String errorCode,
      bool oldClaimsPreserved = true,
      int? completedBatches,
      int? totalBatches,
    }) async {
      truncated = truncated || _isTruncatedFinishReason(finishReason);
      try {
        await _store.recordConsolidationDiagnostic(
          assistantId: assistantId,
          diagnostic: MemoryConsolidationDiagnostic(
            rebuild: rebuild,
            stage: stage,
            errorCode: errorCode,
            at: _now(),
            batchIndex: batchIndex,
            batchTotal: batchTotal,
            candidateCount: candidateCount,
            acceptedCount: acceptedCount,
            rejectedCount: rejectedCount,
            rejectReasons: rejectReasons,
            finishReason: _safeFinishReason(finishReason),
            emptyContent: emptyContent,
            truncated: truncated,
            elapsedMs: watch.elapsedMilliseconds,
            oldClaimsPreserved: oldClaimsPreserved,
            completedBatches: completedBatches,
            totalBatches: totalBatches,
          ),
        );
      } catch (_) {
        // Diagnostics are optional and must never change chat or memory.
      }
      return outcome;
    }

    final permissions = permissionsFor(assistantId, null);
    final access = policy.evaluate(
      _access(
        permissions: permissions,
        purpose: MemoryEnginePurpose.maintenance,
        scope: MemoryEngineScope.assistant,
        targetAssistantId: assistantId,
      ),
    );
    if (!access.usable) {
      return finish(
        MemoryConsolidationOutcome.denied,
        stage: MemoryConsolidationStage.input,
        errorCode: 'permission_denied',
      );
    }
    bool stillAllowed() {
      final current = permissionsFor(assistantId, null);
      return policy
          .evaluate(
            _access(
              permissions: current,
              purpose: MemoryEnginePurpose.maintenance,
              scope: MemoryEngineScope.assistant,
              targetAssistantId: assistantId,
            ),
          )
          .usable;
    }

    Future<({String? raw, String? reason, MemoryConsolidationOutcome? aborted})>
    generateUnderPermit({
      required String prompt,
      required String snapshot,
      required List<MemoryConsolidationFact> facts,
    }) =>
        MemoryModelPermit.shared.run<
          ({String? raw, String? reason, MemoryConsolidationOutcome? aborted})
        >(() async {
          // The model call is queued behind a process-wide permit. Permission,
          // cancellation, model configuration and source dependencies can all
          // change while it waits, so every one is rechecked after the permit is
          // acquired and before the model is called.
          if (isCancelled?.call() ?? false) {
            return (
              raw: null,
              reason: null,
              aborted: MemoryConsolidationOutcome.cancelled,
            );
          }
          if (!stillAllowed()) {
            return (
              raw: null,
              reason: null,
              aborted: MemoryConsolidationOutcome.denied,
            );
          }
          if (permitReady != null && !await permitReady()) {
            return (
              raw: null,
              reason: null,
              aborted: MemoryConsolidationOutcome.denied,
            );
          }
          final unchanged = await _store.consolidationDependenciesUnchanged(
            assistantId: assistantId,
            now: _now(),
            permissions: permissionsFor(assistantId, null),
            policy: policy,
            facts: facts,
            snapshot: snapshot,
          );
          if (!unchanged) {
            return (
              raw: null,
              reason: null,
              aborted: MemoryConsolidationOutcome.stale,
            );
          }
          if (isCancelled?.call() ?? false) {
            return (
              raw: null,
              reason: null,
              aborted: MemoryConsolidationOutcome.cancelled,
            );
          }
          if (!stillAllowed()) {
            return (
              raw: null,
              reason: null,
              aborted: MemoryConsolidationOutcome.denied,
            );
          }
          if (generateDetailed != null) {
            final generated = await generateDetailed(prompt);
            return (
              raw: generated.text,
              reason: generated.finishReason,
              aborted: null,
            );
          }
          return (raw: await generate(prompt), reason: null, aborted: null);
        });

    Future<MemoryConsolidationOutcome?> noteGenerated(
      String? raw,
      String? reason, {
      required int completedBatches,
      required int totalBatches,
    }) async {
      finishReason = reason ?? finishReason;
      emptyContent = (raw ?? '').trim().isEmpty;
      truncated = truncated || _isTruncatedFinishReason(reason);
      if (_isRefusalFinishReason(reason)) {
        return finish(
          MemoryConsolidationOutcome.failed,
          stage: MemoryConsolidationStage.modelCall,
          errorCode: 'model_refused',
          completedBatches: completedBatches,
          totalBatches: totalBatches,
        );
      }
      if (truncated) {
        return finish(
          MemoryConsolidationOutcome.failed,
          stage: MemoryConsolidationStage.parse,
          errorCode: 'truncated_output',
          completedBatches: completedBatches,
          totalBatches: totalBatches,
        );
      }
      if (emptyContent) {
        return finish(
          MemoryConsolidationOutcome.failed,
          stage: MemoryConsolidationStage.parse,
          errorCode: 'empty_content',
          completedBatches: completedBatches,
          totalBatches: totalBatches,
        );
      }
      return null;
    }

    MemoryConsolidationOutcome abortOutcome(
      MemoryConsolidationOutcome aborted,
    ) => aborted;

    Future<
      ({
        String? raw,
        String? reason,
        MemoryConsolidationOutcome? aborted,
        String? errorCode,
      })
    >
    guardedModelCall({
      required String prompt,
      required String snapshot,
      required List<MemoryConsolidationFact> facts,
    }) async {
      try {
        final result = await generateUnderPermit(
          prompt: prompt,
          snapshot: snapshot,
          facts: facts,
        );
        return (
          raw: result.raw,
          reason: result.reason,
          aborted: result.aborted,
          errorCode: null,
        );
      } on TimeoutException {
        return (
          raw: null,
          reason: null,
          aborted: null,
          errorCode: 'model_timeout',
        );
      } catch (_) {
        return (
          raw: null,
          reason: null,
          aborted: null,
          errorCode: 'model_call_failed',
        );
      }
    }

    MemoryConsolidationInput input;
    try {
      input = await _store.readConsolidationInput(
        assistantId: assistantId,
        now: _now(),
        permissions: permissions,
        policy: policy,
      );
    } catch (_) {
      return finish(
        MemoryConsolidationOutcome.failed,
        stage: MemoryConsolidationStage.input,
        errorCode: 'input_read_failed',
      );
    }
    if (!rebuild && !input.dirty) {
      return finish(
        MemoryConsolidationOutcome.unchanged,
        stage: MemoryConsolidationStage.input,
        errorCode: 'no_new_changes',
      );
    }
    if (rebuild && !force && !input.dirty) {
      return finish(
        MemoryConsolidationOutcome.unchanged,
        stage: MemoryConsolidationStage.input,
        errorCode: 'no_new_changes',
      );
    }
    if (input.facts.isEmpty) {
      return finish(
        MemoryConsolidationOutcome.noMaterial,
        stage: MemoryConsolidationStage.input,
        errorCode: 'no_material',
      );
    }
    if (rebuild && input.truncated) {
      return finish(
        MemoryConsolidationOutcome.failed,
        stage: MemoryConsolidationStage.input,
        errorCode: 'input_truncated',
      );
    }
    if (!stillAllowed()) {
      return finish(
        MemoryConsolidationOutcome.denied,
        stage: MemoryConsolidationStage.input,
        errorCode: 'permission_denied',
      );
    }
    final factAliasById = <String, String>{};
    for (var i = 0; i < input.facts.length; i++) {
      factAliasById[input.facts[i].fact.id] = 'f${i + 1}';
    }
    if (!rebuild) {
      final referenced = <String>{
        for (final claim in input.claims)
          for (final ref in claim.refs) ref,
      };
      final ordered = [...input.facts];
      ordered.sort((a, b) {
        final aNew = referenced.contains(a.fact.id) ? 1 : 0;
        final bNew = referenced.contains(b.fact.id) ? 1 : 0;
        if (aNew != bNew) return aNew.compareTo(bNew);
        final aAt = a.fact.updatedAt?.microsecondsSinceEpoch ?? 0;
        final bAt = b.fact.updatedAt?.microsecondsSinceEpoch ?? 0;
        if (aAt != bAt) return bAt.compareTo(aAt);
        return a.fact.id.compareTo(b.fact.id);
      });
      // Bounded material window: all facts for a small store, otherwise new
      // unreferenced evidence first and recent supporting facts up to 24.
      final selected = input.facts.length <= 24
          ? input.facts
          : ordered.take(24).toList(growable: false);
      final aliases = <String, String>{
        for (final item in selected) factAliasById[item.fact.id]!: item.fact.id,
      };
      final existingPromptClaims = <MemoryClaimPromptClaim>[];
      for (final claim in input.claims.take(40)) {
        existingPromptClaims.add(
          MemoryClaimPromptClaim(
            type: memoryClaimTypeName(claim.type),
            statement: claim.statement,
            when: claim.when,
            exceptions: claim.exceptions,
            refs: [
              for (final ref in claim.refs)
                if (aliases.containsKey(factAliasById[ref]))
                  factAliasById[ref]!,
            ],
          ),
        );
      }
      final newAliases = <String>{
        for (final item in selected)
          if (!referenced.contains(item.fact.id)) factAliasById[item.fact.id]!,
      };
      final prompt = buildMemoryClaimPrompt(
        facts: [
          for (final item in selected)
            MemoryClaimPromptFact(
              alias: factAliasById[item.fact.id]!,
              kind: item.fact.kind,
              text: item.fact.text,
              roots: item.roots,
            ),
        ],
        existingClaims: existingPromptClaims,
        focusRefs: newAliases.isEmpty ? aliases.keys.toSet() : newAliases,
        now: _now(),
      );
      final generated = await guardedModelCall(
        prompt: prompt,
        snapshot: input.snapshot,
        facts: selected,
      );
      if (generated.errorCode != null) {
        return finish(
          MemoryConsolidationOutcome.failed,
          stage: MemoryConsolidationStage.modelCall,
          errorCode: generated.errorCode!,
        );
      }
      if (generated.aborted != null) {
        return finish(
          abortOutcome(generated.aborted!),
          stage: MemoryConsolidationStage.modelCall,
          errorCode: generated.aborted == MemoryConsolidationOutcome.cancelled
              ? 'cancelled'
              : generated.aborted == MemoryConsolidationOutcome.stale
              ? 'stale_dependencies'
              : 'permission_denied',
        );
      }
      final raw = generated.raw!;
      final noted = await noteGenerated(
        raw,
        generated.reason,
        completedBatches: 0,
        totalBatches: 0,
      );
      if (noted != null) return noted;
      if (!stillAllowed()) {
        return finish(
          MemoryConsolidationOutcome.denied,
          stage: MemoryConsolidationStage.parse,
          errorCode: 'permission_denied',
        );
      }
      final parsed = parseMemoryClaimResponse(
        raw,
        allowedFactAliases: aliases.keys.toSet(),
        permitsText: isR2WriterSafeText,
      );
      candidateCount = parsed.claims.length + parsed.rejectedCount;
      rejectedCount = parsed.rejectedCount;
      rejectReasons = _snakeReasonCounts(parsed.rejectionReasons);
      if (parsed.status == MemoryClaimResponseStatus.invalid) {
        return finish(
          MemoryConsolidationOutcome.failed,
          stage: MemoryConsolidationStage.parse,
          errorCode: parsed.failure == MemoryClaimParseFailure.emptyContent
              ? 'empty_content'
              : parsed.failure == MemoryClaimParseFailure.tooLong
              ? 'response_too_long'
              : parsed.failure == MemoryClaimParseFailure.invalidEnvelope
              ? 'invalid_response_envelope'
              : parsed.failure == MemoryClaimParseFailure.allCandidatesRejected
              ? 'candidates_rejected'
              : parsed.failure == MemoryClaimParseFailure.forbiddenText
              ? 'forbidden_text'
              : 'invalid_response_json',
        );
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
      final checked = await _store.checkClaimDrafts(
        assistantId: assistantId,
        drafts: drafts,
        now: _now(),
      );
      final accepted = [
        for (final index in checked.acceptedIndexes) drafts[index],
      ];
      acceptedCount = accepted.length;
      final allRejectReasons = <String, int>{
        ...rejectReasons,
        ..._snakeReasonCounts(checked.rejectedReasons),
      };
      rejectedCount += checked.rejectedCount;
      rejectReasons = Map.unmodifiable(allRejectReasons);
      final allBusinessRejected = drafts.isNotEmpty && accepted.isEmpty;
      final onlyCorrectedNoop =
          allBusinessRejected &&
          parsed.rejectedCount == 0 &&
          checked.rejectedReasons.length == 1 &&
          checked.rejectedReasons.containsKey('corrected');
      final outcome = await _store.applyIncrementalClaims(
        assistantId: assistantId,
        now: _now(),
        drafts: accepted,
        expectedSnapshot: input.snapshot,
        stillAllowed: stillAllowed,
      );
      if (allBusinessRejected &&
          (outcome == MemoryConsolidationOutcome.applied ||
              outcome == MemoryConsolidationOutcome.unchanged)) {
        return finish(
          onlyCorrectedNoop ? MemoryConsolidationOutcome.unchanged : outcome,
          stage: MemoryConsolidationStage.validate,
          errorCode: onlyCorrectedNoop
              ? 'corrected_noop'
              : 'candidates_rejected',
          oldClaimsPreserved: true,
        );
      }
      final partial =
          rejectedCount > 0 &&
          (outcome == MemoryConsolidationOutcome.applied ||
              outcome == MemoryConsolidationOutcome.unchanged);
      final code = switch (outcome) {
        MemoryConsolidationOutcome.applied => 'applied',
        MemoryConsolidationOutcome.unchanged => 'no_new_claims',
        MemoryConsolidationOutcome.stale => 'stale_dependencies',
        MemoryConsolidationOutcome.denied => 'permission_denied',
        MemoryConsolidationOutcome.partial => 'partial',
        _ => 'save_failed',
      };
      return finish(
        partial ? MemoryConsolidationOutcome.partial : outcome,
        stage: MemoryConsolidationStage.commit,
        errorCode: partial ? 'partial_candidates_rejected' : code,
        oldClaimsPreserved: outcome != MemoryConsolidationOutcome.applied,
      );
    }
    const batchSize = 6;
    batchTotal = (input.facts.length + batchSize - 1) ~/ batchSize;
    if (isCancelled?.call() ?? false) {
      return finish(
        MemoryConsolidationOutcome.cancelled,
        stage: MemoryConsolidationStage.input,
        errorCode: 'cancelled',
      );
    }
    if (!stillAllowed()) {
      return finish(
        MemoryConsolidationOutcome.denied,
        stage: MemoryConsolidationStage.input,
        errorCode: 'permission_denied',
      );
    }
    await _store.startClaimRebuild(
      assistantId: assistantId,
      snapshot: input.snapshot,
      totalBatches: batchTotal,
    );
    var state = await _store.readClaimRebuildState(assistantId);
    int completedCount() => state.completed
        .where((batch) => batch >= 0 && batch < batchTotal)
        .toSet()
        .length;
    onProgress?.call(completedCount(), batchTotal);
    var partialCandidates = false;
    for (var batch = 0; batch < batchTotal; batch++) {
      batchIndex = batch;
      if (isCancelled?.call() ?? false) {
        return finish(
          MemoryConsolidationOutcome.cancelled,
          stage: MemoryConsolidationStage.write,
          errorCode: 'cancelled',
          completedBatches: completedCount(),
          totalBatches: batchTotal,
        );
      }
      if (!stillAllowed()) {
        return finish(
          MemoryConsolidationOutcome.denied,
          stage: MemoryConsolidationStage.write,
          errorCode: 'permission_denied',
          completedBatches: completedCount(),
          totalBatches: batchTotal,
        );
      }
      if (state.completed.contains(batch)) continue;
      final start = batch * batchSize;
      final end = start + batchSize > input.facts.length
          ? input.facts.length
          : start + batchSize;
      final slice = input.facts.sublist(start, end);
      // Up to four batches see the same verified material window so a claim
      // may cite evidence from a sibling batch; larger sets stay bounded and
      // use only the current batch. Aliases always map to global fact ids.
      final contextFacts = input.facts.length <= 24 ? input.facts : slice;
      final contextAliases = <String, String>{
        for (final item in contextFacts)
          factAliasById[item.fact.id]!: item.fact.id,
      };
      final focusRefs = <String>{
        for (final item in slice) factAliasById[item.fact.id]!,
      };
      final prompt = buildMemoryClaimPrompt(
        facts: [
          for (final item in contextFacts)
            MemoryClaimPromptFact(
              alias: factAliasById[item.fact.id]!,
              kind: item.fact.kind,
              text: item.fact.text,
              roots: item.roots,
            ),
        ],
        existingClaims: const [],
        focusRefs: focusRefs,
        rebuild: true,
        batchIndex: batch + 1,
        batchCount: batchTotal,
        now: _now(),
      );
      final generated = await guardedModelCall(
        prompt: prompt,
        snapshot: input.snapshot,
        facts: contextFacts,
      );
      if (generated.errorCode != null) {
        return finish(
          MemoryConsolidationOutcome.failed,
          stage: MemoryConsolidationStage.modelCall,
          errorCode: generated.errorCode!,
          completedBatches: completedCount(),
          totalBatches: batchTotal,
        );
      }
      if (generated.aborted != null) {
        return finish(
          abortOutcome(generated.aborted!),
          stage: MemoryConsolidationStage.modelCall,
          errorCode: generated.aborted == MemoryConsolidationOutcome.cancelled
              ? 'cancelled'
              : generated.aborted == MemoryConsolidationOutcome.stale
              ? 'stale_dependencies'
              : 'permission_denied',
          completedBatches: completedCount(),
          totalBatches: batchTotal,
        );
      }
      final raw = generated.raw!;
      final noted = await noteGenerated(
        raw,
        generated.reason,
        completedBatches: completedCount(),
        totalBatches: batchTotal,
      );
      if (noted != null) return noted;
      if (!stillAllowed()) {
        return finish(
          MemoryConsolidationOutcome.denied,
          stage: MemoryConsolidationStage.parse,
          errorCode: 'permission_denied',
          completedBatches: completedCount(),
          totalBatches: batchTotal,
        );
      }
      final parsed = parseMemoryClaimResponse(
        raw,
        allowedFactAliases: contextAliases.keys.toSet(),
        permitsText: isR2WriterSafeText,
      );
      candidateCount += parsed.claims.length + parsed.rejectedCount;
      acceptedCount += parsed.claims.length;
      rejectedCount += parsed.rejectedCount;
      rejectReasons = _mergeReasonCounts(
        rejectReasons,
        _snakeReasonCounts(parsed.rejectionReasons),
      );
      if (parsed.status == MemoryClaimResponseStatus.invalid) {
        return finish(
          MemoryConsolidationOutcome.failed,
          stage: MemoryConsolidationStage.parse,
          errorCode: parsed.failure == MemoryClaimParseFailure.emptyContent
              ? 'empty_content'
              : parsed.failure == MemoryClaimParseFailure.tooLong
              ? 'response_too_long'
              : parsed.failure == MemoryClaimParseFailure.invalidEnvelope
              ? 'invalid_response_envelope'
              : parsed.failure == MemoryClaimParseFailure.allCandidatesRejected
              ? 'candidates_rejected'
              : parsed.failure == MemoryClaimParseFailure.forbiddenText
              ? 'forbidden_text'
              : 'invalid_response_json',
          completedBatches: completedCount(),
          totalBatches: batchTotal,
        );
      }
      final drafts = [
        for (final draft in parsed.claims)
          MemoryClaimDraft(
            type: draft.type,
            statement: draft.statement,
            when: draft.when,
            exceptions: draft.exceptions,
            refs: [for (final alias in draft.refs) contextAliases[alias]!],
            until: draft.until,
          ),
      ];
      final checked = await _store.checkClaimDrafts(
        assistantId: assistantId,
        drafts: drafts,
        now: _now(),
      );
      final accepted = [
        for (final index in checked.acceptedIndexes) drafts[index],
      ];
      acceptedCount -= drafts.length - accepted.length;
      rejectedCount += checked.rejectedCount;
      rejectReasons = _mergeReasonCounts(
        rejectReasons,
        _snakeReasonCounts(checked.rejectedReasons),
      );
      if (accepted.isEmpty && drafts.isNotEmpty) {
        return finish(
          MemoryConsolidationOutcome.failed,
          stage: MemoryConsolidationStage.validate,
          errorCode: 'candidates_rejected',
          completedBatches: completedCount(),
          totalBatches: batchTotal,
        );
      }
      if (rejectedCount > 0) partialCandidates = true;
      final written = await _store.writeClaimRebuildBatch(
        assistantId: assistantId,
        snapshot: input.snapshot,
        batch: batch,
        drafts: accepted,
        stillAllowed: stillAllowed,
      );
      if (!written) {
        final allowed = stillAllowed();
        return finish(
          allowed
              ? MemoryConsolidationOutcome.stale
              : MemoryConsolidationOutcome.denied,
          stage: MemoryConsolidationStage.write,
          errorCode: allowed ? 'stale_dependencies' : 'permission_denied',
          completedBatches: completedCount(),
          totalBatches: batchTotal,
        );
      }
      state = await _store.readClaimRebuildState(assistantId);
      onProgress?.call(completedCount(), batchTotal);
      await finish(
        MemoryConsolidationOutcome.applied,
        stage: MemoryConsolidationStage.write,
        errorCode: 'batch_saved',
        oldClaimsPreserved: true,
        completedBatches: completedCount(),
        totalBatches: batchTotal,
      );
    }
    if (isCancelled?.call() ?? false) {
      return finish(
        MemoryConsolidationOutcome.cancelled,
        stage: MemoryConsolidationStage.commit,
        errorCode: 'cancelled',
        completedBatches: completedCount(),
        totalBatches: batchTotal,
      );
    }
    if (!stillAllowed()) {
      return finish(
        MemoryConsolidationOutcome.denied,
        stage: MemoryConsolidationStage.commit,
        errorCode: 'permission_denied',
        completedBatches: completedCount(),
        totalBatches: batchTotal,
      );
    }
    final outcome = await _store.commitClaimRebuild(
      assistantId: assistantId,
      now: _now(),
      snapshot: input.snapshot,
      stillAllowed: stillAllowed,
    );
    final code = switch (outcome) {
      MemoryConsolidationOutcome.applied => 'applied',
      MemoryConsolidationOutcome.stale => 'stale_dependencies',
      MemoryConsolidationOutcome.denied => 'permission_denied',
      _ => 'commit_failed',
    };
    return finish(
      partialCandidates && outcome == MemoryConsolidationOutcome.applied
          ? MemoryConsolidationOutcome.partial
          : outcome,
      stage: MemoryConsolidationStage.commit,
      errorCode:
          partialCandidates && outcome == MemoryConsolidationOutcome.applied
          ? 'partial_candidates_rejected'
          : code,
      oldClaimsPreserved: outcome != MemoryConsolidationOutcome.applied,
      completedBatches: completedCount(),
      totalBatches: batchTotal,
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

  /// Inert candidates awaiting an explicit user decision. They are never
  /// returned by recall, injected into prompts or treated as evidence.
  Future<List<MemoryReviewItem>> pendingReviews({
    required String assistantId,
  }) async {
    final permissions = permissionsFor(assistantId, null);
    final access = policy.evaluate(
      _access(
        permissions: permissions,
        purpose: MemoryEnginePurpose.toolRead,
        scope: MemoryEngineScope.assistant,
        targetAssistantId: assistantId,
      ),
    );
    if (!access.usable) return const [];
    return _store.readReviewItems(assistantId: assistantId);
  }

  /// Bounded, keyset-paginated view of the assistant's usable automatic
  /// claims for management screens. It uses the same tool-read policy as the
  /// model-facing tools, returns only claims that still validate, and never
  /// falls back to an unbounded scan. Pass the previous page's `nextCursor`
  /// to continue; `null` means there are no more claim rows.
  Future<MemoryEngineClaimPage> claimsPage({
    required String assistantId,
    String? cursor,
    int limit = MemoryWriterSqliteStore.claimPageDefaultLimit,
  }) async {
    final permissions = permissionsFor(assistantId, null);
    final access = policy.evaluate(
      _access(
        permissions: permissions,
        purpose: MemoryEnginePurpose.toolRead,
        scope: MemoryEngineScope.assistant,
        targetAssistantId: assistantId,
      ),
    );
    if (!access.usable) return MemoryEngineClaimPage.empty;
    return _store.readEngineClaimsPage(
      assistantId: assistantId,
      now: _now(),
      permissions: permissions,
      purpose: MemoryEnginePurpose.toolRead,
      policy: policy,
      limit: limit,
      cursor: cursor,
    );
  }

  Future<MemoryEngineControlResult> dismissReview({
    required String assistantId,
    required String reviewId,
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
    final removed = await _store.dismissReviewItem(
      assistantId: assistantId,
      reviewId: reviewId,
    );
    return removed
        ? const MemoryEngineControlResult(
            MemoryEngineControlStatus.applied,
            affected: 1,
          )
        : const MemoryEngineControlResult(MemoryEngineControlStatus.notFound);
  }

  /// Explicitly adopts an inert review suggestion as a manual memory. The
  /// user-edited text is validated and saved before the review is resolved;
  /// a conflict review also retires its named automatic fact with
  /// compare-and-set in SQLite. Any non-applied or failed resolution removes
  /// the just-created manual entry so two contradictory truths are not left
  /// behind. `forget_request` and protected-target suggestions are never
  /// auto-adopted here.
  Future<MemoryEngineControlResult> adoptReview({
    required String assistantId,
    required String reviewId,
    required String content,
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
    final text = content.trim();
    if (text.isEmpty || text.length > 400 || !isR2WriterSafeText(text)) {
      return _deniedControl();
    }
    final item = await _store.readReviewItem(
      assistantId: assistantId,
      reviewId: reviewId,
    );
    if (item == null) {
      return const MemoryEngineControlResult(
        MemoryEngineControlStatus.notFound,
      );
    }
    if (item.kind == 'forget_request' || item.reason == 'protected_target') {
      return _deniedControl();
    }
    final operationPort = manual is MemoryManualOperationPort
        ? manual as MemoryManualOperationPort
        : null;
    final targetsFact =
        item.targetFactId != null && item.targetRevision != null;
    final targetsClaim =
        item.targetClaimId != null && item.targetClaimRevision != null;
    if ((item.reason == 'conflict' && targetsFact == targetsClaim) ||
        ((targetsFact || targetsClaim) && item.reason != 'conflict')) {
      return _deniedControl();
    }
    if (operationPort != null &&
        item.reason == 'conflict' &&
        targetsFact != targetsClaim) {
      final begun = targetsFact
          ? await _store.beginFactCorrectionOperation(
              assistantId: assistantId,
              key: item.targetFactId!,
              expectedRevision: item.targetRevision!,
              replacement: text,
              replacementScope: MemoryScope.assistant,
              replacementAssistantId: assistantId,
              reviewId: reviewId,
              now: _now(),
            )
          : await _store.beginClaimArchiveOperation(
              assistantId: assistantId,
              claimKey: item.targetClaimId!,
              expectedRevision: item.targetClaimRevision!,
              replacement: text,
              replacementScope: MemoryScope.assistant,
              replacementAssistantId: assistantId,
              reviewId: reviewId,
              now: _now(),
            );
      if (begun.status != MemoryEngineControlStatus.applied ||
          begun.operationId == null) {
        return MemoryEngineControlResult(begun.status);
      }
      final operationId = begun.operationId!;
      MemoryOperationManualEntry? ensured;
      try {
        ensured = await operationPort.ensureOperationManual(
          operationId: operationId,
          scope: MemoryScope.assistant,
          assistantId: assistantId,
          type: item.kind == 'instruction'
              ? MemoryType.instruction
              : MemoryType.workflow,
          content: text,
          source: MemorySource.manual,
        );
        final result = await _completeCorrectionOperation(
          operationId: operationId,
          targetKey: targetsFact ? item.targetFactId! : item.targetClaimId!,
        );
        if (result.status != MemoryEngineControlStatus.applied ||
            result.affected != 1) {
          if (ensured.owned) {
            try {
              await operationPort.removeOperationManual(
                operationId: operationId,
                entry: ensured.entry,
              );
            } catch (_) {
              // Recovery reconciles by operation id.
            }
          }
          try {
            await _store.abortFactCorrectionOperation(operationId: operationId);
          } catch (_) {
            // Pending target stays hidden until recovery.
          }
        }
        return result;
      } catch (_) {
        if (ensured != null && ensured.owned) {
          try {
            await operationPort.removeOperationManual(
              operationId: operationId,
              entry: ensured.entry,
            );
          } catch (_) {
            // Recovery reconciles by operation id.
          }
        }
        try {
          await _store.abortFactCorrectionOperation(operationId: operationId);
        } catch (_) {
          // Pending target stays hidden until recovery.
        }
        rethrow;
      }
    }
    final manualType = item.kind == 'instruction'
        ? MemoryType.instruction
        : MemoryType.workflow;
    MemoryOperationManualEntry? ensured;
    MemoryEntry? created;
    String? reviewOperationId;
    if (operationPort != null) {
      reviewOperationId =
          'review-adopt:'
          '${sha256.convert(utf8.encode('$reviewId\u0000$text'))}';
      ensured = await operationPort.ensureOperationManual(
        operationId: reviewOperationId,
        scope: MemoryScope.assistant,
        assistantId: assistantId,
        type: manualType,
        content: text,
        source: MemorySource.manual,
      );
    } else {
      created = await manual.createManual(
        scope: MemoryScope.assistant,
        assistantId: assistantId,
        type: manualType,
        content: text,
        source: MemorySource.manual,
      );
    }
    Future<void> rollbackManual() async {
      try {
        if (ensured != null && reviewOperationId != null) {
          if (ensured.owned) {
            await operationPort!.removeOperationManual(
              operationId: reviewOperationId,
              entry: ensured.entry,
            );
          }
        } else if (created != null) {
          await manual.removeManual(
            id: created.id,
            expectedRevision: created.updatedAt.microsecondsSinceEpoch,
          );
        }
      } catch (_) {
        // The entry remains visible as a manual memory the user can remove.
      }
    }

    MemoryEngineControlResult result;
    try {
      result = await _store.resolveReview(
        assistantId: assistantId,
        reviewId: reviewId,
        now: _now(),
        operationId: reviewOperationId,
      );
    } catch (_) {
      await rollbackManual();
      rethrow;
    }
    if (result.status != MemoryEngineControlStatus.applied ||
        result.affected != 1) {
      await rollbackManual();
    }
    return result;
  }

  /// Read-only view of the recent discussions that may be used for
  /// continuity. Each item is revalidated by the store when loaded.
  Future<List<MemoryContinuityCandidate>> recentDiscussions({
    required String assistantId,
  }) async {
    final permissions = permissionsFor(assistantId, null);
    if (permissions.temporary || !permissions.historyEnabled) return const [];
    return _store.readRecentContinuity(
      assistantId: assistantId,
      currentStream: null,
      now: _now(),
      permissions: permissions,
      policy: policy,
    );
  }

  /// Fresh source excerpts for a fact. Only still-accessible sources are
  /// returned; deleted, edited or excluded sources are omitted, not cached.
  Future<List<MemoryEngineSourceSnippet>> factSources({
    required String assistantId,
    required String factId,
  }) async {
    final permissions = permissionsFor(assistantId, null);
    if (permissions.temporary || !permissions.historyEnabled) {
      return const [];
    }
    return _store.readFactSources(
      assistantId: assistantId,
      factId: factId,
      now: _now(),
      permissions: permissions,
      purpose: MemoryEnginePurpose.toolRead,
      policy: policy,
    );
  }

  /// Fresh source excerpts behind a derived claim, revalidating its facts,
  /// source revisions and evidence gate before returning anything.
  Future<List<MemoryEngineSourceSnippet>> claimSources({
    required String assistantId,
    required String claimId,
  }) async {
    final permissions = permissionsFor(assistantId, null);
    if (permissions.temporary || !permissions.historyEnabled) {
      return const [];
    }
    return _store.readClaimSources(
      assistantId: assistantId,
      claimId: claimId,
      now: _now(),
      permissions: permissions,
      purpose: MemoryEnginePurpose.toolRead,
      policy: policy,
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
    if (isMemoryReplayToolName(name)) {
      return jsonEncode({
        'error': 'tool_disabled',
        'tool': name,
        'message': 'Memory tools are unavailable in this preview build.',
      });
    }
    final permissions = permissionsFor(assistantId, conversationId);
    if (permissions.temporary) {
      return _toolError('temporary_conversation', name);
    }
    // Undeclared write tools fail closed: the isolated route does not
    // advertise write tools, so a model that still calls one (including
    // update_user_profile) must not persist anything.
    if (_toolWriteNames.contains(name) && !_toolWritesAllowed()) {
      return _toolError('memory_write_denied', name);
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
        bool profileWriteAllowed() {
          if (!_toolWritesAllowed()) return false;
          final current = permissionsFor(assistantId, conversationId);
          return !current.temporary &&
              current.assistantId == assistantId &&
              current.memoryEnabled &&
              current.profileEnabled;
        }
        final access = policy.evaluate(
          _access(
            permissions: permissions,
            purpose: MemoryEnginePurpose.toolWrite,
            scope: MemoryEngineScope.assistant,
            targetAssistantId: assistantId,
            evidenceKnown: isR2WriterSafeText(value),
            profileDerived: true,
          ),
        );
        if (!access.usable || !profileWriteAllowed()) {
          return _toolError('profile_write_denied', name);
        }
        await manual.writeProfileField(
          key: key,
          value: value,
          source: MemorySource.tool,
          canWrite: profileWriteAllowed,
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
    required this.continuityFingerprint,
    required this.earliestExpiry,
    required this.epoch,
    this.selectionMeta,
  });

  final List<String> items;
  final Map<String, int> factRevisions;
  final Map<String, int> claimRevisions;
  final Map<String, int> continuityUpdatedAt;
  final String continuityFingerprint;
  final DateTime? earliestExpiry;
  final int epoch;
  final MemorySelectionMeta? selectionMeta;
}

Map<String, int> _snakeReasonCounts(Map<String, int> raw) {
  final result = <String, int>{};
  for (final entry in raw.entries) {
    final name = entry.key.replaceAllMapped(
      RegExp(r'(?<!^)[A-Z]'),
      (match) => '_${match.group(0)!.toLowerCase()}',
    );
    result[name] = (result[name] ?? 0) + entry.value;
  }
  return Map.unmodifiable(result);
}

Map<String, int> _mergeReasonCounts(
  Map<String, int> first,
  Map<String, int> second,
) {
  final result = <String, int>{...first};
  for (final entry in second.entries) {
    result[entry.key] = (result[entry.key] ?? 0) + entry.value;
  }
  return Map.unmodifiable(result);
}

String? _safeFinishReason(String? reason) {
  if (reason == null) return null;
  final normalized = reason.trim().toLowerCase().replaceAll(
    RegExp(r'[^a-z0-9_:-]+'),
    '_',
  );
  if (normalized.isEmpty) return null;
  return normalized.length <= 32 ? normalized : normalized.substring(0, 32);
}

bool _isTruncatedFinishReason(String? reason) {
  final normalized = _safeFinishReason(reason);
  return normalized != null &&
      (normalized.contains('length') ||
          normalized.contains('max_token') ||
          normalized.contains('max_output') ||
          normalized.contains('truncated'));
}

bool _isRefusalFinishReason(String? reason) {
  final normalized = _safeFinishReason(reason);
  return normalized != null &&
      (normalized.contains('content_filter') ||
          normalized.contains('safety') ||
          normalized.contains('refusal') ||
          normalized.contains('policy_block'));
}
