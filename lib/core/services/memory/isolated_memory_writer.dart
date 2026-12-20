import 'dart:async';
import 'dart:convert';
import 'dart:developer' show log;

import 'package:flutter/widgets.dart';

import '../../database/chat_database_repository.dart';
import '../../database/memory_writer_sqlite_store.dart';
import '../../models/assistant.dart';
import '../../models/chat_message.dart';
import '../../providers/assistant_provider.dart';
import '../../providers/settings_provider.dart';
import '../api/chat_api_service.dart';
import '../chat/chat_service.dart';
import '../subagent/delegation.dart';
import 'isolated_writer_request.dart';
import 'legacy_memory_progress.dart';
import 'manual_memory_recall.dart';
import 'memory_dispatch.dart';
import 'memory_engine.dart';
import 'memory_engine_models.dart';
import 'memory_engine_policy.dart';
import 'memory_repository.dart';
import 'memory_writer_worker.dart';
import 'repository_memory_manual_port.dart';

typedef IsolatedWriterGenerate =
    Future<String> Function(
      WriterTask task,
      ProviderConfig config,
      String model,
      String prompt,
    );

typedef IsolatedWriterPromptGenerate =
    Future<String> Function({
      required ProviderConfig config,
      required String modelId,
      required String prompt,
      String? conversationId,
      String? requestId,
    });

final class IsolatedWriterPromptResult {
  const IsolatedWriterPromptResult(this.text, {this.finishReason});

  final String text;
  final String? finishReason;
}

typedef IsolatedWriterPromptGenerateDetailed =
    Future<IsolatedWriterPromptResult> Function({
      required ProviderConfig config,
      required String modelId,
      required String prompt,
      String? conversationId,
      String? requestId,
    });

/// Host adapter for explicitly isolated R2 installations. Not enabled by the
/// normal application provider; no old or alternate automatic route is started.
final class IsolatedMemoryWriter {
  IsolatedMemoryWriter({
    required this.chat,
    required this.repository,
    required this.memories,
    required this.settings,
    required this.assistants,
    required IsolatedWriterGenerate generate,
    this.generatePrompt,
    this.generatePromptDetailed,
    bool Function()? foreground,
    DateTime Function()? now,
  }) : _foreground = foreground ?? _isForeground,
       _now = now ?? DateTime.now {
    store = repository.isolatedMemoryWriterStore();
    _legacyMemoryMode = settings.legacyMemoryMode;
    _permissionSignatures = _assistantPermissionSignatures();
    engine = MemoryEngine(
      store: store,
      manual: RepositoryMemoryManualPort(
        memories: memories,
        chatRepository: repository,
      ),
      permissionsFor: _enginePermissions,
      // The isolated route never advertises write tools, so undeclared model
      // writes (including update_user_profile) fail closed.
      allowMemoryWrites: () => false,
      searchHistory:
          ({
            required String query,
            required int limit,
            String? conversationId,
            String? currentConversationId,
            required String assistantId,
          }) => _searchHistory(
            query: query,
            limit: limit,
            conversationId: conversationId,
            currentConversationId: currentConversationId,
            assistantId: assistantId,
          ),
      now: _now,
    );
    worker = MemoryWriterWorker(
      tasks: store,
      permission: _permission,
      canStart: () async {
        if (_disposed ||
            !_foreground() ||
            chat.hasTemporaryGeneration ||
            await repository.hasActiveGenerations()) {
          return false;
        }
        return !_disposed && _foreground() && !chat.hasTemporaryGeneration;
      },
      language: settings.resolvedMemoryPromptLang.name,
      generate: (task, ticket, prompt) {
        final model = _model();
        if (model == null || _permission(task) != ticket) {
          throw StateError('writer_model_changed');
        }
        return generate(
          task,
          settings.getProviderConfig(model.provider),
          model.id,
          prompt,
        );
      },
      permitsText: isR2WriterSafeText,
      existingStatements: (task) async {
        if (_permission(task) == null) return const <String>[];
        // Writer prompt context uses the same access rules as normal recall:
        // expired, invalidated, excluded or otherwise denied conclusions are
        // never sent back to the memory model.
        return store.activeStatementsForWriterPrompt(
          assistantId: task.assistant,
          now: _now(),
          permissions: _enginePermissions(task.assistant, null),
        );
      },
      now: _now,
      onCancel: (requestId) => ChatApiService.cancelRequest(requestId),
    );
    settings.addListener(_settingsChanged);
    assistants.addListener(_assistantsChanged);
    _timer = Timer.periodic(const Duration(seconds: 30), (_) => wake());
    wake();
  }

  final ChatService chat;
  final ChatDatabaseRepository repository;
  final MemoryRepository memories;
  final SettingsProvider settings;
  final AssistantProvider assistants;
  final IsolatedWriterPromptGenerate? generatePrompt;
  final IsolatedWriterPromptGenerateDetailed? generatePromptDetailed;
  final bool Function() _foreground;
  late final MemoryWriterSqliteStore store;
  late final MemoryWriterWorker worker;
  late final MemoryEngine engine;
  final DateTime Function() _now;
  late final Timer _timer;
  bool _disposed = false;
  bool _recovered = false;
  bool _draining = false;
  bool _signalled = false;
  bool _legacyMemoryMode = false;
  Map<String, String> _permissionSignatures = const <String, String>{};

  /// Process-local permission generation per assistant. Scope authorization
  /// is durable and per assistant (`scopeauth.<assistant>`), so one shared
  /// global generation would either reject a valid assistant's pending task
  /// after a restart or let a toggle of assistant A invalidate assistant B.
  /// Every key is advanced together with its durable counterpart and only
  /// ever raised, never lowered.
  final Map<String, int> _accessEpochs = <String, int>{};
  bool _epochSynced = false;
  Future<void>? _epochSync;

  int _accessEpoch(String assistantId) => _accessEpochs[assistantId] ?? 0;

  int _advanceEpoch(String assistantId) {
    if (assistantId.isEmpty) return 0;
    final next = _accessEpoch(assistantId) + 1;
    _accessEpochs[assistantId] = next;
    return next;
  }

  /// Every assistant this process knows about. A global (legacy mode) switch
  /// is not scoped to one assistant, so all of them keep their process-local
  /// guard and their durable authorization aligned.
  Set<String> _allAssistantIds() => <String>{
    for (final assistant in assistants.assistants)
      if (assistant.id.isNotEmpty) assistant.id,
  };

  /// Aligns the in-memory permission generation of every known assistant with
  /// that assistant's durable scope authorization version before claiming
  /// tasks after a process restart. Tasks created in an earlier process used
  /// that durable version as their generation; without this alignment a valid
  /// pending task (generation > 0) would be rejected forever after restart.
  /// Never lowers a local value, so a settings change racing startup keeps
  /// its process-local guard. A failed read propagates and aborts the drain
  /// instead of claiming tasks this process cannot authorize.
  Future<void> _ensureEpochSynced() {
    if (_epochSynced) return Future<void>.value();
    return _epochSync ??= () async {
      try {
        for (final id in _allAssistantIds()) {
          final durable = await store.scopeAuthorizationVersion(id);
          if (durable > _accessEpoch(id)) _accessEpochs[id] = durable;
        }
        _epochSynced = true;
      } finally {
        _epochSync = null;
      }
    }();
  }

  /// Best-effort alignment used after an explicit action already persisted a
  /// durable bump. Never lowers the process-local guard; a failure is logged
  /// as a type only and fails closed through the task's recorded version.
  Future<void> _alignEpoch(String assistantId) async {
    if (assistantId.isEmpty) return;
    try {
      final durable = await store.scopeAuthorizationVersion(assistantId);
      if (durable > _accessEpoch(assistantId)) {
        _accessEpochs[assistantId] = durable;
      }
    } catch (error) {
      log(
        'isolated_memory_writer scope sync failed',
        name: 'memory',
        error: error.runtimeType,
      );
    }
  }

  /// Persists the durable per-assistant scope authorization bump and aligns
  /// the process-local generation with it, so a valid task created by this
  /// process records the same version as its generation and stays claimable
  /// after the next restart.
  Future<void> _persistBump(String assistantId, String reason) async {
    if (assistantId.isEmpty) return;
    try {
      final durable = await store.bumpScopeAuthorizationVersion(
        assistantId: assistantId,
        reason: reason,
      );
      if (durable > _accessEpoch(assistantId)) {
        _accessEpochs[assistantId] = durable;
      }
    } catch (error) {
      // No payload reaches logs. The local guard is already advanced and the
      // task's recorded durable version mismatches at claim time, so the work
      // fails closed instead of reviving.
      log(
        'isolated_memory_writer scope bump failed',
        name: 'memory',
        error: error.runtimeType,
      );
    }
  }

  static bool _isForeground() =>
      WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;

  /// Per-assistant permission fingerprint keyed by assistant id so a change
  /// identifies exactly which assistants must advance their authorization.
  Map<String, String> _assistantPermissionSignatures() {
    return <String, String>{
      for (final assistant in assistants.assistants)
        if (assistant.id.isNotEmpty &&
            (assistant.enableMemory || assistant.autoOrganizeMemory))
          assistant.id: jsonEncode([
            assistant.enableMemory,
            assistant.autoOrganizeMemory,
            assistant.memoryWriteScope.name,
          ]),
    };
  }

  ManualRecallAccess? _manualAccess(String stream, String assistant) {
    if (_disposed ||
        settings.legacyMemoryMode ||
        chat.isTemporaryConversation(stream)) {
      return null;
    }
    final conversation = chat.getConversation(stream);
    final owner = assistants.getById(assistant);
    final assigned = assistants.resolveConversationAssistant(
      conversation?.assistantId,
    );
    if (conversation == null ||
        assigned?.id != assistant ||
        conversation.subagent != null ||
        owner == null ||
        !owner.enableMemory) {
      return null;
    }
    return (
      assistantId: assistant,
      enabled: true,
      temporary: false,
      generation: _accessEpoch(assistant),
    );
  }

  bool _allowed(String stream, String assistant) {
    if (_manualAccess(stream, assistant) == null) return false;
    final owner = assistants.getById(assistant);
    return owner != null &&
        owner.autoOrganizeMemory &&
        owner.memoryWriteScope == MemoryWriteScope.alwaysAssistant;
  }

  MemoryEnginePermissions _enginePermissions(
    String assistantId,
    String? stream,
  ) {
    final owner = assistants.getById(assistantId);
    if (owner == null) {
      return MemoryEnginePermissions(assistantId: assistantId);
    }
    final disabled = _disposed || settings.legacyMemoryMode;
    if (stream == null) {
      return MemoryEnginePermissions(
        assistantId: assistantId,
        memoryEnabled: !disabled && owner.enableMemory,
        autoLearnEnabled:
            !disabled &&
            owner.enableMemory &&
            owner.autoOrganizeMemory &&
            owner.memoryWriteScope == MemoryWriteScope.alwaysAssistant,
        profileEnabled: !disabled && owner.canUseUserProfile,
        historyEnabled:
            !disabled &&
            owner.enableMemory &&
            owner.allowPastConversationRecall,
        summaryEnabled:
            !disabled &&
            owner.enableMemory &&
            owner.allowPastConversationRecall &&
            owner.generateConversationSummary,
        globalReadEnabled: !disabled && owner.enableMemory,
        globalWriteEnabled:
            !disabled &&
            owner.enableMemory &&
            owner.memoryWriteScope == MemoryWriteScope.alwaysGlobal,
      );
    }
    final conversation = chat.getConversation(stream);
    final assigned = assistants.resolveConversationAssistant(
      conversation?.assistantId,
    );
    final temporary = chat.isTemporaryConversation(stream);
    final allowedOwner =
        !disabled &&
        conversation != null &&
        assigned?.id == assistantId &&
        conversation.subagent == null;
    final memory = allowedOwner && owner.enableMemory;
    return MemoryEnginePermissions(
      assistantId: assistantId,
      memoryEnabled: memory,
      autoLearnEnabled: memory && _allowed(stream, assistantId),
      profileEnabled: memory && owner.canUseUserProfile,
      historyEnabled: memory && owner.allowPastConversationRecall,
      summaryEnabled:
          memory &&
          owner.allowPastConversationRecall &&
          owner.generateConversationSummary,
      globalReadEnabled: memory,
      globalWriteEnabled:
          memory && owner.memoryWriteScope == MemoryWriteScope.alwaysGlobal,
      temporary: temporary,
    );
  }

  Future<String> _searchHistory({
    required String query,
    required int limit,
    String? conversationId,
    String? currentConversationId,
    required String assistantId,
  }) async {
    final tokens = query
        .trim()
        .toLowerCase()
        .split(RegExp(r'\s+'))
        .where((token) => token.isNotEmpty)
        .toList(growable: false);
    if (tokens.isEmpty) {
      return jsonEncode({'query': query, 'results': <Map<String, dynamic>>[]});
    }
    final filter = conversationId?.trim();
    final scoped = filter != null && filter.isNotEmpty;
    final current = currentConversationId?.trim();
    final parentId = current != null && current.isNotEmpty
        ? (chat.getConversation(current)?.subagent?['parent'] as String?)
        : null;
    if (scoped && parentId != null && filter == parentId) {
      return jsonEncode({'query': query, 'results': <Map<String, dynamic>>[]});
    }
    final excludeCurrent = scoped || current == null || current.isEmpty
        ? null
        : current;
    final matches = await chat.searchConversationMatches(
      tokens: tokens,
      limit: limit * 8,
      conversationId: scoped ? filter : null,
      excludeConversationId: parentId ?? excludeCurrent,
      assistantId: assistantId,
    );
    final results = <Map<String, dynamic>>[];
    for (final match in matches) {
      final role = match.messageRole;
      if (role != 'user' && role != 'assistant') continue;
      final content = (match.searchableText ?? '').trim();
      if (content.isEmpty) continue;
      final messageId = match.messageId;
      if (messageId == null || messageId.isEmpty) continue;
      if (await store.isSourceExcluded(match.conversationId, messageId)) {
        continue;
      }
      final conversation = chat.getConversation(match.conversationId);
      // Explicit and implicit searches both apply owner and subagent
      // exclusion. A conversation with no owner (`assistant_id IS NULL`) is
      // never accepted as this assistant's history.
      if (conversation == null ||
          conversation.assistantId != assistantId ||
          conversation.subagent != null) {
        continue;
      }
      // A search hit without verifiable origin cannot be proven free of
      // exclusions/version drift. Never return legacy stored summaries:
      // their provenance and version cannot be tied to this hit.
      if (await store.sourceRoot(match.conversationId, messageId) == null) {
        continue;
      }
      final lower = content.toLowerCase();
      final first = lower.indexOf(tokens.first);
      final start = first < 0
          ? 0
          : (first - 80).clamp(0, content.length).toInt();
      final end = (start + 240).clamp(0, content.length).toInt();
      results.add({
        'conversationId': match.conversationId,
        'title': conversation.title,
        'role': role,
        'date': match.updatedAt.toIso8601String(),
        'snippet': content.substring(start, end),
      });
      if (results.length >= limit) break;
    }
    return jsonEncode({'query': query, 'results': results});
  }

  ({String provider, String id})? _model() {
    final provider = settings.memoryModelProvider;
    final id = settings.memoryModelId;
    if (provider == null ||
        id == null ||
        !settings.providersOrder.contains(provider)) {
      return null;
    }
    final config = settings.getProviderConfig(provider);
    if (config.disabledModels.contains(id) ||
        (!config.models.contains(id) && config.modelOverrides[id] == null)) {
      return null;
    }
    return (provider: provider, id: id);
  }

  WriterPermission? _permission(WriterTask task) {
    final epoch = _accessEpoch(task.assistant);
    if (task.generation != epoch || !_allowed(task.stream, task.assistant)) {
      return null;
    }
    final model = _model();
    return (
      modelKey: model == null ? '' : jsonEncode([model.provider, model.id]),
      generation: epoch,
    );
  }

  void _settingsChanged() {
    if (_legacyMemoryMode != settings.legacyMemoryMode) {
      _legacyMemoryMode = settings.legacyMemoryMode;
      // The in-memory epochs only live in this process: persist a durable
      // scope authorization version so pre-toggle permits can never revive
      // after an app restart. Legacy mode is a global setting rather than one
      // assistant's scope, so every known assistant is advanced; a per
      // assistant clear/revoke keeps its own scoped effect in the store.
      for (final id in _allAssistantIds()) {
        _advanceEpoch(id);
        unawaited(_persistBump(id, 'settings_changed'));
      }
    }
    wake();
  }

  void _assistantsChanged() {
    final next = _assistantPermissionSignatures();
    final changed = <String>{
      for (final entry in _permissionSignatures.entries)
        if (next[entry.key] != entry.value) entry.key,
      for (final id in next.keys)
        if (!_permissionSignatures.containsKey(id)) id,
    };
    if (changed.isNotEmpty) {
      _permissionSignatures = next;
      // Only the assistants whose memory permission actually changed advance;
      // a toggle for assistant A never invalidates assistant B's queue.
      for (final id in changed) {
        _advanceEpoch(id);
        unawaited(_persistBump(id, 'assistant_permission'));
      }
    }
    wake();
  }

  /// Called only after the chat controller durably finishes the reply generated
  /// by [assistant], not by re-resolving its current conversation owner.
  void observeCompleted(ChatMessage message, String assistant) {
    final stream = message.conversationId;
    final generation = _accessEpoch(assistant);
    bool allowed() =>
        _accessEpoch(assistant) == generation && _allowed(stream, assistant);
    if (message.isStreaming || message.role != 'assistant' || !allowed()) {
      return;
    }
    unawaited(_enqueue(stream, assistant, message.id));
  }

  Future<void> _enqueue(String stream, String assistant, String end) async {
    try {
      await _ensureEpochSynced();
      final generation = _accessEpoch(assistant);
      bool allowed() =>
          _accessEpoch(assistant) == generation && _allowed(stream, assistant);
      if (!allowed()) return;
      await store.observeCompleted(
        stream: stream,
        assistant: assistant,
        assistantMessage: end,
        generation: generation,
        stillAllowed: allowed,
        now: _now(),
      );
      wake();
    } catch (error) {
      // No payload, text or model response reaches chat errors/logs.
      log(
        'isolated_memory_writer enqueue failed',
        name: 'memory',
        error: error.runtimeType,
      );
    }
  }

  void wake() {
    if (_disposed || !_foreground()) return;
    if (_draining) {
      _signalled = true;
      return;
    }
    _draining = true;
    unawaited(_drain());
  }

  Future<void> _drain() async {
    try {
      if (!_recovered) {
        // Align generation with the durable scope version before recovering
        // or claiming tasks created by an earlier process.
        await _ensureEpochSynced();
        // §12 legacy migration gate: before any task can be recovered or
        // claimed, persist the frozen state for assistants whose durable
        // legacy progress has no safe v2 cursor mapping and revoke their
        // experimental tasks. Failure is logged (typed only) and the claim
        // path re-evaluates the same gate, so nothing is learned meanwhile.
        try {
          await store.reconcileLegacyMemoryFreezes(now: _now());
        } catch (error) {
          log(
            'isolated_memory_writer legacy gate failed',
            name: 'memory',
            error: error.runtimeType,
          );
        }
        await store.recoverInterrupted();
        _recovered = true;
      }
      // Complete any cross-store correction interrupted after its manual
      // replacement or target parking, before new windows or consolidation.
      await engine.recoverPendingFactCorrections();
      // Yield between windows so manual/legacy queued model calls can proceed.
      for (var i = 0; i < 8 && !_disposed && _foreground(); i++) {
        if (await worker.step() == null) break;
      }
      await _consolidateDirty();
    } catch (error) {
      // The durable task is retained; no automatic chat failure or tight retry.
      log(
        'isolated_memory_writer drain failed',
        name: 'memory',
        error: error.runtimeType,
      );
    } finally {
      _draining = false;
      if (_signalled) {
        _signalled = false;
        wake();
      }
    }
  }

  /// Runs at most one incremental synthesis per dirty assistant after writer
  /// work. Applying claims never marks dirty again, so it cannot loop; a
  /// failed synthesis keeps the dirty marker for a later wake without
  /// blocking facts or chat.
  Future<void> _consolidateDirty() async {
    final generate = generatePrompt;
    if (generate == null || _disposed || !_foreground()) return;
    final model = _model();
    if (model == null) return;
    final owners = await store.dirtyClaimAssistants();
    for (final assistant in owners) {
      if (_disposed || !_foreground()) return;
      final owner = assistants.getById(assistant);
      if (owner == null ||
          !owner.enableMemory ||
          !owner.autoOrganizeMemory ||
          owner.memoryWriteScope != MemoryWriteScope.alwaysAssistant) {
        continue;
      }
      // §12: no automatic background work while the legacy gate is frozen.
      if ((await store.ensureLegacyMemoryFreeze(
        assistantId: assistant,
        now: _now(),
      )).isFrozen) {
        continue;
      }
      if (chat.hasTemporaryGeneration ||
          await repository.hasActiveGenerations()) {
        return;
      }
      if (!await store.claimConsolidationDue(assistant, _now())) continue;
      bool modelReady() {
        if (_disposed || !_foreground() || chat.hasTemporaryGeneration) {
          return false;
        }
        final current = _model();
        return current != null &&
            current.provider == model.provider &&
            current.id == model.id;
      }

      final outcome = await engine.consolidateClaims(
        assistantId: assistant,
        isCancelled: () =>
            _disposed || !_foreground() || chat.hasTemporaryGeneration,
        permitReady: modelReady,
        generate: (prompt) => generate(
          config: settings.getProviderConfig(model.provider),
          modelId: model.id,
          prompt: prompt,
          conversationId: 'memory-claims-$assistant',
        ),
      );
      switch (outcome) {
        case MemoryConsolidationOutcome.applied:
        case MemoryConsolidationOutcome.partial:
        case MemoryConsolidationOutcome.unchanged:
        case MemoryConsolidationOutcome.noMaterial:
          await store.clearClaimConsolidationBackoff(assistant);
        case MemoryConsolidationOutcome.denied:
        case MemoryConsolidationOutcome.cancelled:
          break;
        case MemoryConsolidationOutcome.failed:
        case MemoryConsolidationOutcome.stale:
          await store.recordClaimConsolidationFailure(
            assistantId: assistant,
            now: _now(),
            reason: outcome.name,
          );
      }
    }
  }

  /// Content-free progress over this assistant's durable learning tasks.
  Future<MemoryWriterProgress> writerProgress(String assistantId) =>
      store.readWriterProgress(assistantId: assistantId);

  /// EXPLICIT USER ACTION ONLY — never called by the writer, pipeline or
  /// status path. Records the user's choice to start learning from genuinely
  /// future turns only for a §12 legacy-frozen assistant. Old messages are
  /// not imported or relearned and old progress columns are left untouched.
  /// UI code must present an explicit confirmation with the consequences
  /// before invoking this. Returns whether the assistant is now in the
  /// future-only state.
  Future<bool> confirmLegacyFutureOnly(String assistantId) async {
    if (_disposed || assistantId.isEmpty) return false;
    final gate = await store.confirmLegacyFutureOnly(
      assistantId: assistantId,
      now: _now(),
    );
    if (!gate.isFutureOnly) return false;
    wake();
    return true;
  }

  /// Read-only §12 legacy migration gate for status/diagnostics. A malformed
  /// marker reports frozen (fail closed); this never mutates anything.
  Future<LegacyMemoryGate> legacyMemoryGate(String assistantId) =>
      store.readLegacyMemoryGate(assistantId);

  Future<int> retryBlockedWriterTasks(String assistantId) =>
      store.resolveBlockedWriterTasks(
        assistantId: assistantId,
        now: _now(),
        skip: false,
      );

  Future<int> skipBlockedWriterTasks(String assistantId) =>
      store.resolveBlockedWriterTasks(
        assistantId: assistantId,
        now: _now(),
        skip: true,
      );

  /// Called before an explicit assistant memory scope change. All progress
  /// rows become revoked, so no queued work from the old permission state can
  /// resume in this process or after a restart.
  Future<int> revokeWriterTasks(String assistantId) async {
    final revoked = await store.revokeWriterTasksForAssistant(assistantId);
    if (assistantId.isNotEmpty) {
      // The store advanced only this assistant's durable authorization; mirror
      // it in the process-local generation so an immediate in-process check
      // cannot accept a pre-revoke task, while every other assistant keeps
      // its own generation and pending work.
      _advanceEpoch(assistantId);
      await _alignEpoch(assistantId);
    }
    return revoked;
  }

  /// Explicit user-invoked consolidation over already saved legal memory.
  /// It never scans chat history; the writer's ordinary completion path is
  /// what adds new windows.
  Future<MemoryConsolidationOutcome> consolidateNow(String assistantId) async {
    final generate = generatePrompt;
    if (_disposed || !_foreground() || generate == null) {
      return MemoryConsolidationOutcome.denied;
    }
    final model = _model();
    if (model == null) return MemoryConsolidationOutcome.denied;
    bool modelReady() {
      if (_disposed || !_foreground()) return false;
      final current = _model();
      return current != null &&
          current.provider == model.provider &&
          current.id == model.id;
    }

    final detailed = generatePromptDetailed;
    return engine.consolidateClaims(
      assistantId: assistantId,
      permitReady: modelReady,
      generate: (prompt) => generate(
        config: settings.getProviderConfig(model.provider),
        modelId: model.id,
        prompt: prompt,
        conversationId: 'memory-claims-$assistantId',
      ),
      generateDetailed: detailed == null
          ? null
          : (prompt) async {
              final result = await detailed(
                config: settings.getProviderConfig(model.provider),
                modelId: model.id,
                prompt: prompt,
                conversationId: 'memory-claims-$assistantId',
              );
              return MemoryGeneratedText(
                result.text,
                finishReason: result.finishReason,
              );
            },
    );
  }

  /// Content-free progress of a full claim rebuild for one assistant.
  Future<ClaimRebuildProgress> claimRebuildProgress(String assistantId) =>
      engine.claimRebuildProgress(assistantId: assistantId);

  /// Content-free diagnostic metadata for the latest consolidation run.
  Future<MemorySelectionMeta?> lastSelectionMeta(String assistantId) async {
    try {
      return await engine.lastSelectionMeta(assistantId: assistantId);
    } catch (_) {
      return null;
    }
  }

  Future<MemoryConsolidationDiagnostic?> consolidationDiagnostic(
    String assistantId,
  ) async {
    try {
      return await engine.claimRebuildDiagnostic(assistantId: assistantId);
    } catch (_) {
      return null;
    }
  }

  /// Explicit user-invoked full rebuild over existing legal memory only.
  /// Batch completion is durable; cancelling or failing keeps finished batches
  /// so the next explicit rebuild resumes without calling the model again for
  /// those batches.
  Future<MemoryConsolidationOutcome> rebuildClaims(
    String assistantId, {
    bool Function()? isCancelled,
    void Function(int completed, int total)? onProgress,
  }) async {
    final generate = generatePrompt;
    if (generate == null || _disposed || !_foreground()) {
      return MemoryConsolidationOutcome.denied;
    }
    final model = _model();
    if (model == null) return MemoryConsolidationOutcome.denied;
    bool modelReady() {
      if (_disposed || !_foreground()) return false;
      final current = _model();
      return current != null &&
          current.provider == model.provider &&
          current.id == model.id;
    }

    final detailed = generatePromptDetailed;
    return engine.consolidateClaims(
      assistantId: assistantId,
      rebuild: true,
      force: true,
      isCancelled: isCancelled,
      permitReady: modelReady,
      onProgress: onProgress,
      generate: (prompt) => generate(
        config: settings.getProviderConfig(model.provider),
        modelId: model.id,
        prompt: prompt,
        conversationId: 'memory-claims-$assistantId',
      ),
      generateDetailed: detailed == null
          ? null
          : (prompt) async {
              final result = await detailed(
                config: settings.getProviderConfig(model.provider),
                modelId: model.id,
                prompt: prompt,
                conversationId: 'memory-claims-$assistantId',
              );
              return MemoryGeneratedText(
                result.text,
                finishReason: result.finishReason,
              );
            },
    );
  }

  /// Stacks at most one memory block onto the host's real request (§10.3).
  ///
  /// The host keeps its own system prompt, world book, workspace and skills
  /// text, full history, media parts, attachments, tool definitions and tool
  /// rounds. Only one app-owned block is added to its system context, and an
  /// empty selection returns null so the host sends exactly what it built: a
  /// temporary chat, an unowned conversation, a revoked permission, an
  /// exhausted budget or a store failure never degrades chat.
  Future<List<Map<String, dynamic>>?> stackOntoHostRequest({
    required String stream,
    required String assistant,
    required List<Map<String, dynamic>> hostMessages,
    required List<Map<String, dynamic>> hostTools,
    required MemoryHostInputTokens estimateInputTokens,
    int? contextWindow,
    int? maxTokens,
    int? maxOutput,
    int? memoryBudgetTokens,
    bool recordSelection = false,
  }) async {
    // Optional memory never decides whether chat works.
    if (_disposed ||
        chat.isTemporaryConversation(stream) ||
        _manualAccess(stream, assistant) == null) {
      if (recordSelection) {
        await engine.recordEmptySelection(
          assistantId: assistant,
          outcome: 'unavailable',
          permissionExcluded: true,
        );
      }
      return null;
    }
    final selection = await selectMemoryBlockForHostRequest(
      engine: engine,
      assistantId: assistant,
      stream: stream,
      hostMessages: hostMessages,
      hostTools: hostTools,
      estimateInputTokens: estimateInputTokens,
      contextWindow: contextWindow,
      maxTokens: maxTokens,
      maxOutput: maxOutput,
      memoryBudgetTokens: memoryBudgetTokens,
      temporaryStreams: chat.temporaryConversationIds,
      recordSelection: recordSelection,
    );
    if (selection.outcome == MemoryBlockOutcome.unavailable) {
      // Content-free reason code only; the host request is still complete.
      log('isolated memory block unavailable', name: 'memory');
    }
    if (selection.block.isEmpty) return null;
    return stackIsolatedMemoryBlock(hostMessages, memoryBlock: selection.block);
  }

  void cancelCurrent() => worker.cancelInFlight();

  void dispose() {
    _disposed = true;
    engine.clearSelectionCache();
    worker.cancelInFlight();
    _timer.cancel();
    settings.removeListener(_settingsChanged);
    assistants.removeListener(_assistantsChanged);
  }
}
