import 'package:uuid/uuid.dart';

import '../../database/chat_database_repository.dart';
import '../../models/adaptive_memory.dart';
import '../../models/memory_entry.dart';
import '../../models/reasoning_request.dart';
import '../../models/usage_event.dart';
import '../../providers/settings_provider.dart';
import '../api/chat_api_service.dart';
import 'adaptive_memory_store.dart';
import 'memory_consolidator_codec.dart';
import 'memory_pipeline.dart';
import 'memory_prompts.dart';
import 'memory_repository.dart';
import 'memory_trace.dart';

enum ConsolidateMode { incremental, fullRebuild }

enum ConsolidateOutcome {
  updated,
  skippedCooldown,
  skippedThreshold,
  noMaterial,
  modelUnset,
  failed,
}

class ConsolidateResult {
  const ConsolidateResult({
    required this.outcome,
    this.snapshot,
    this.droppedClaims = 0,
    this.error,
  });

  final ConsolidateOutcome outcome;
  final UserKnowledgeSnapshot? snapshot;
  final int droppedClaims;
  final String? error;
}

/// Synthesizes atomic [MemoryEntry] ledger records and [RecentActivity] items
/// into a living [UserKnowledgeSnapshot] per scope (`global` or `assistant:<id>`).
class MemoryConsolidator {
  MemoryConsolidator({
    required this.repository,
    required this.chatRepository,
    required this.adaptiveStore,
    required this._settings,
    MemoryTraceRecorder? traceRecorder,
    MemoryGenerateTextFn? generateText,
    DateTime Function()? clock,
  }) : traceRecorder = traceRecorder ?? MemoryTraceRecorder.instance,
       _generateText = generateText ?? _defaultGenerateText,
       _clock = clock ?? DateTime.now;

  static const Duration autoCooldown = Duration(minutes: 15);
  static const int dirtyThreshold = 3;
  static const int maxActiveContexts =
      MemoryConsolidatorCodec.maxActiveContexts;

  static const Uuid _uuid = Uuid();

  final MemoryRepository repository;
  final ChatDatabaseRepository chatRepository;
  final AdaptiveMemoryStore adaptiveStore;
  final MemoryTraceRecorder traceRecorder;
  final SettingsProvider Function() _settings;
  final MemoryGenerateTextFn _generateText;
  final DateTime Function() _clock;

  static Future<String> _defaultGenerateText({
    required ProviderConfig config,
    required String modelId,
    required String prompt,
    String? conversationId,
    String? requestId,
    ReasoningRequest reasoning = ReasoningRequest.auto,
  }) => ChatApiService.generateText(
    attribution: UsageAttribution(
      UsagePurpose.memory,
      conversationId: conversationId,
    ),
    conversationId: conversationId,
    requestId: requestId,
    config: config,
    modelId: modelId,
    prompt: prompt,
    reasoning: reasoning,
  );

  static String buildPrompt({
    required MemoryPromptLang lang,
    required MemoryScope scope,
    required ConsolidateMode mode,
    required List<MemoryEntry> memories,
    required UserKnowledgeSnapshot previous,
    UserKnowledgeSnapshot? globalReadOnly,
    List<RecentActivity> recentActivities = const <RecentActivity>[],
    required DateTime now,
    String? overrideZh,
    String? overrideEn,
  }) => MemoryConsolidatorCodec.buildPrompt(
    lang: lang,
    scope: scope,
    mode: mode,
    memories: memories,
    previous: previous,
    globalReadOnly: globalReadOnly,
    recentActivities: recentActivities,
    now: now,
    overrideZh: overrideZh,
    overrideEn: overrideEn,
  );

  static ({
    List<KnowledgeSection> sections,
    List<ActiveContextItem> activeContexts,
    int droppedClaims,
  })?
  parseResponse({
    required String raw,
    required MemoryScope scope,
    String? assistantId,
    required List<MemoryEntry> validMemories,
    required List<RejectedKnowledgeClaim> rejectedClaims,
    UserKnowledgeSnapshot? previousSnapshot,
    required DateTime now,
  }) => MemoryConsolidatorCodec.parseResponse(
    raw: raw,
    scope: scope,
    assistantId: assistantId,
    validMemories: validMemories,
    rejectedClaims: rejectedClaims,
    previousSnapshot: previousSnapshot,
    now: now,
  );

  /// Synthesizes or rebuilds the [UserKnowledgeSnapshot] for [scope].
  Future<ConsolidateResult> consolidate({
    required MemoryScope scope,
    String? assistantId,
    ConsolidateMode mode = ConsolidateMode.incremental,
    bool force = false,
  }) async {
    final now = _clock().toUtc();
    final scopeKey = UserKnowledgeSnapshot.scopeKeyFor(scope, assistantId);
    final previous =
        await adaptiveStore.readKnowledge(scopeKey) ??
        UserKnowledgeSnapshot.empty(
          scope: scope,
          assistantId: assistantId,
          now: now,
        );

    final scopedMemories = await _loadActiveScopeMemories(
      scope: scope,
      assistantId: assistantId,
      now: now,
    );
    if (scopedMemories.isEmpty) {
      if (mode == ConsolidateMode.fullRebuild && !previous.isEmpty) {
        final cleared = previous.copyWith(
          sections: const <KnowledgeSection>[],
          activeContexts: const <ActiveContextItem>[],
          revision: previous.revision + 1,
          generatedAt: now,
          lastRunAt: now,
          isStale: false,
          dirtyCount: 0,
          clearLastError: true,
        );
        await adaptiveStore.saveKnowledge(cleared);
        return ConsolidateResult(
          outcome: ConsolidateOutcome.noMaterial,
          snapshot: cleared,
        );
      }
      return ConsolidateResult(
        outcome: ConsolidateOutcome.noMaterial,
        snapshot: previous,
      );
    }

    if (!force) {
      final lastRun = previous.lastRunAt;
      if (lastRun != null && now.difference(lastRun) < autoCooldown) {
        return ConsolidateResult(
          outcome: ConsolidateOutcome.skippedCooldown,
          snapshot: previous,
        );
      }
      final newConvoCount = _countConversationsSince(scopedMemories, lastRun);
      final shouldRun =
          previous.isEmpty ||
          previous.dirtyCount >= dirtyThreshold ||
          newConvoCount >= 2;
      if (!shouldRun) {
        return ConsolidateResult(
          outcome: ConsolidateOutcome.skippedThreshold,
          snapshot: previous,
        );
      }
    }

    final settings = _settings();
    final provKey = settings.memoryModelProvider;
    final mdlId = settings.memoryModelId;
    if (provKey == null || mdlId == null) {
      return ConsolidateResult(
        outcome: ConsolidateOutcome.modelUnset,
        snapshot: previous,
        error: 'memory_model_unset',
      );
    }
    final cfg = settings.getProviderConfig(provKey);
    if (cfg.disabledModels.contains(mdlId) ||
        (cfg.models.isNotEmpty &&
            !cfg.models.contains(mdlId) &&
            cfg.modelOverrides[mdlId] == null)) {
      return ConsolidateResult(
        outcome: ConsolidateOutcome.modelUnset,
        snapshot: previous,
        error: 'memory_model_missing',
      );
    }

    final lang = settings.resolvedMemoryPromptLang;
    final globalSnap = scope == MemoryScope.assistant
        ? await adaptiveStore.readKnowledge('global')
        : null;
    final activities = scope == MemoryScope.assistant && assistantId != null
        ? (await adaptiveStore.readActivitiesForAssistant(
            assistantId,
          )).take(5).toList(growable: false)
        : const <RecentActivity>[];

    final prompt = MemoryConsolidatorCodec.buildPrompt(
      lang: lang,
      scope: scope,
      mode: mode,
      memories: scopedMemories,
      previous: previous,
      globalReadOnly: globalSnap,
      recentActivities: activities,
      now: now,
      overrideZh: settings.memoryConsolidatePromptZh,
      overrideEn: settings.memoryConsolidatePromptEn,
    );

    final handle = traceRecorder.begin(
      trigger: force ? MemoryTraceTrigger.manual : MemoryTraceTrigger.autoTurns,
      scope: scope == MemoryScope.global
          ? MemoryTraceScope.global
          : MemoryTraceScope.assistant,
      assistantId: assistantId,
    );
    final step = handle?.beginStep(MemoryTraceStepKind.consolidator);
    step?.appendPrompt(prompt);

    final String raw;
    try {
      raw = await _generateText(
        config: cfg,
        modelId: mdlId,
        prompt: prompt,
        requestId: _uuid.v4(),
        reasoning: settings.memoryModelThinkingEnabled
            ? ReasoningRequest.auto
            : ReasoningRequest.off,
      );
    } catch (e) {
      final err = 'consolidator_request_failed:$e';
      step?.finish(MemoryTraceStepStatus.failed, error: err);
      handle?.commit(error: err);
      final failed = previous.copyWith(lastError: err, lastRunAt: now);
      await adaptiveStore.saveKnowledge(failed);
      return ConsolidateResult(
        outcome: ConsolidateOutcome.failed,
        snapshot: failed,
        error: err,
      );
    }

    step?.appendResponse(raw);
    final parsed = MemoryConsolidatorCodec.parseResponse(
      raw: raw,
      scope: scope,
      assistantId: assistantId,
      validMemories: scopedMemories,
      rejectedClaims: previous.rejectedClaims,
      previousSnapshot: mode == ConsolidateMode.incremental ? previous : null,
      now: now,
    );
    if (parsed == null) {
      const err = 'consolidator_parse_failed';
      step?.finish(MemoryTraceStepStatus.failed, error: err);
      handle?.commit(error: err);
      final failed = previous.copyWith(lastError: err, lastRunAt: now);
      await adaptiveStore.saveKnowledge(failed);
      return ConsolidateResult(
        outcome: ConsolidateOutcome.failed,
        snapshot: failed,
        error: err,
      );
    }

    final next = previous.copyWith(
      revision: previous.revision + 1,
      generatedAt: now,
      lastRunAt: now,
      isStale: false,
      dirtyCount: 0,
      sections: parsed.sections,
      activeContexts: parsed.activeContexts,
      clearLastError: true,
    );
    await adaptiveStore.saveKnowledge(next);

    step?.setParsedJson({
      'sections': next.sections.length,
      'claims': next.allClaims.length,
      'activeContexts': next.activeContexts.length,
      'droppedClaims': parsed.droppedClaims,
    });
    step?.addMutation(
      MemoryTraceMutation(
        kind: MemoryTraceMutationKind.knowledgeUpdated,
        targetId: scopeKey,
        after: '${next.allClaims.length} claims',
      ),
    );
    step?.finish(MemoryTraceStepStatus.success);
    handle?.commit(advanced: true);

    return ConsolidateResult(
      outcome: ConsolidateOutcome.updated,
      snapshot: next,
      droppedClaims: parsed.droppedClaims,
    );
  }

  /// Immediately removes [claimId] and records a permanent rejection constraint
  /// (and optional corrective manual memory) with zero LLM latency.
  Future<UserKnowledgeSnapshot> rejectClaim({
    required MemoryScope scope,
    String? assistantId,
    required String claimId,
    String? correctionText,
  }) async {
    final now = _clock().toUtc();
    final scopeKey = UserKnowledgeSnapshot.scopeKeyFor(scope, assistantId);
    final current =
        await adaptiveStore.readKnowledge(scopeKey) ??
        UserKnowledgeSnapshot.empty(
          scope: scope,
          assistantId: assistantId,
          now: now,
        );

    KnowledgeClaim? removed;
    final nextSections = <KnowledgeSection>[];
    for (final section in current.sections) {
      final kept = <KnowledgeClaim>[];
      for (final claim in section.claims) {
        if (claim.id == claimId) {
          removed = claim;
        } else {
          kept.add(claim);
        }
      }
      if (kept.isNotEmpty) {
        nextSections.add(KnowledgeSection(key: section.key, claims: kept));
      }
    }

    final rejected = List<RejectedKnowledgeClaim>.from(current.rejectedClaims);
    if (removed != null) {
      final norm = MemoryEntry.normalizeContent(removed.text);
      if (!rejected.any((r) => MemoryEntry.normalizeContent(r.text) == norm)) {
        rejected.add(
          RejectedKnowledgeClaim(
            id: 'rej_${_uuid.v4().replaceAll('-', '').substring(0, 8)}',
            text: removed.text,
            reason: correctionText?.trim().isNotEmpty == true
                ? correctionText!.trim()
                : null,
            rejectedAt: now,
          ),
        );
      }
      while (rejected.length > UserKnowledgeSnapshot.maxRejectedClaims) {
        rejected.removeAt(0);
      }
    }

    final trimmedCorrection = correctionText?.trim() ?? '';
    var dirtyCount = current.dirtyCount;
    var isStale = current.isStale;
    if (trimmedCorrection.isNotEmpty) {
      await repository.create(
        scope: scope,
        assistantId: scope == MemoryScope.assistant ? assistantId : null,
        type: MemoryType.instruction,
        content: trimmedCorrection,
        source: MemorySource.manual,
        evidenceKind: MemoryEvidenceKind.requested,
        importance: MemoryImportance.important,
        userConfirmed: true,
      );
      dirtyCount += 1;
      isStale = true;
    }

    final updated = current.copyWith(
      sections: nextSections,
      rejectedClaims: rejected,
      revision: current.revision + 1,
      generatedAt: now,
      dirtyCount: dirtyCount,
      isStale: isStale,
    );
    await adaptiveStore.saveKnowledge(updated);

    if (removed != null) {
      final handle = traceRecorder.begin(
        trigger: MemoryTraceTrigger.manual,
        scope: scope == MemoryScope.global
            ? MemoryTraceScope.global
            : MemoryTraceScope.assistant,
        assistantId: assistantId,
      );
      final step = handle?.beginStep(MemoryTraceStepKind.consolidator);
      step?.addMutation(
        MemoryTraceMutation(
          kind: MemoryTraceMutationKind.knowledgeRejected,
          targetId: claimId,
          before: removed.text,
          after: trimmedCorrection.isEmpty ? null : trimmedCorrection,
        ),
      );
      step?.finish(MemoryTraceStepStatus.success);
      handle?.commit(advanced: true);
    }
    return updated;
  }

  /// Removes [claimId] immediately without recording a rejection constraint.
  Future<UserKnowledgeSnapshot> deleteClaim({
    required MemoryScope scope,
    String? assistantId,
    required String claimId,
  }) async {
    final now = _clock().toUtc();
    final scopeKey = UserKnowledgeSnapshot.scopeKeyFor(scope, assistantId);
    final current =
        await adaptiveStore.readKnowledge(scopeKey) ??
        UserKnowledgeSnapshot.empty(
          scope: scope,
          assistantId: assistantId,
          now: now,
        );
    final nextSections = <KnowledgeSection>[];
    var removed = false;
    for (final section in current.sections) {
      final kept = section.claims.where((c) => c.id != claimId).toList();
      if (kept.length != section.claims.length) removed = true;
      if (kept.isNotEmpty) {
        nextSections.add(KnowledgeSection(key: section.key, claims: kept));
      }
    }
    if (!removed) return current;
    final updated = current.copyWith(
      sections: nextSections,
      revision: current.revision + 1,
      generatedAt: now,
    );
    await adaptiveStore.saveKnowledge(updated);
    return updated;
  }

  Future<List<MemoryEntry>> _loadActiveScopeMemories({
    required MemoryScope scope,
    String? assistantId,
    required DateTime now,
  }) async {
    final visible = await chatRepository.queryVisibleMemories(
      assistantId: scope == MemoryScope.assistant ? assistantId : null,
    );
    return visible
        .where(
          (e) =>
              e.status == MemoryStatus.active &&
              !e.isExpiredAt(now) &&
              e.scope == scope &&
              (scope == MemoryScope.global || e.assistantId == assistantId),
        )
        .toList(growable: false);
  }

  static int _countConversationsSince(
    List<MemoryEntry> memories,
    DateTime? since,
  ) {
    final ids = <String>{};
    for (final entry in memories) {
      for (final ref in entry.sources) {
        final cid = ref.conversationId?.trim();
        if (cid == null || cid.isEmpty) continue;
        if (since == null || ref.observedAt.isAfter(since)) {
          ids.add(cid);
        }
      }
    }
    return ids.length;
  }
}
