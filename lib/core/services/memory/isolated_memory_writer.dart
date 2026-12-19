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
import 'manual_memory_recall.dart';
import 'memory_defaults_format.dart';
import 'memory_dispatch.dart';
import 'memory_engine.dart';
import 'memory_engine_models.dart';
import 'memory_engine_policy.dart';
import 'memory_repository.dart';
import 'memory_writer_worker.dart';
import 'repository_memory_manual_port.dart';

/// Resolves the messages for the active isolated turn immediately before dispatch.
typedef PreparedIsolatedTurn = Future<List<Map<String, dynamic>>> Function();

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
    bool Function()? foreground,
    DateTime Function()? now,
  }) : _foreground = foreground ?? _isForeground,
       _now = now ?? DateTime.now {
    store = repository.isolatedMemoryWriterStore();
    _legacyMemoryMode = settings.legacyMemoryMode;
    _permissionSignature = _assistantPermissionSignature();
    engine = MemoryEngine(
      store: store,
      manual: RepositoryMemoryManualPort(
        memories: memories,
        chatRepository: repository,
      ),
      permissionsFor: _enginePermissions,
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
  String _permissionSignature = '';
  int _accessEpoch = 0;

  static bool _isForeground() =>
      WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;

  String _assistantPermissionSignature() {
    final entries = [
      for (final assistant in assistants.assistants)
        if (assistant.enableMemory || assistant.autoOrganizeMemory)
          [
            assistant.id,
            assistant.enableMemory,
            assistant.autoOrganizeMemory,
            assistant.memoryWriteScope.name,
          ],
    ]..sort((a, b) => a[0].toString().compareTo(b[0].toString()));
    return jsonEncode(entries);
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
      generation: _accessEpoch,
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
            owner.allowPastConversationRecall,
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
      summaryEnabled: memory && owner.allowPastConversationRecall,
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
      final conversation = chat.getConversation(match.conversationId);
      final lower = content.toLowerCase();
      final first = lower.indexOf(tokens.first);
      final start = first < 0
          ? 0
          : (first - 80).clamp(0, content.length).toInt();
      final end = (start + 240).clamp(0, content.length).toInt();
      results.add({
        'conversationId': match.conversationId,
        'title': conversation?.title ?? '',
        if (conversation?.summary != null &&
            conversation!.summary!.trim().isNotEmpty)
          'summary': conversation.summary!.trim(),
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
    if (task.generation != _accessEpoch ||
        !_allowed(task.stream, task.assistant)) {
      return null;
    }
    final model = _model();
    return (
      modelKey: model == null ? '' : jsonEncode([model.provider, model.id]),
      generation: _accessEpoch,
    );
  }

  void _settingsChanged() {
    if (_legacyMemoryMode != settings.legacyMemoryMode) {
      _legacyMemoryMode = settings.legacyMemoryMode;
      _accessEpoch++;
    }
    wake();
  }

  void _assistantsChanged() {
    final next = _assistantPermissionSignature();
    if (next != _permissionSignature) {
      _permissionSignature = next;
      _accessEpoch++;
    }
    wake();
  }

  /// Called only after the chat controller durably finishes the reply generated
  /// by [assistant], not by re-resolving its current conversation owner.
  void observeCompleted(ChatMessage message, String assistant) {
    final stream = message.conversationId;
    final generation = _accessEpoch;
    bool allowed() => _accessEpoch == generation && _allowed(stream, assistant);
    if (message.isStreaming || message.role != 'assistant' || !allowed()) {
      return;
    }
    unawaited(_enqueue(stream, assistant, message.id, generation, allowed));
  }

  Future<void> _enqueue(
    String stream,
    String assistant,
    String end,
    int generation,
    bool Function() allowed,
  ) async {
    try {
      await store.observeCompleted(
        stream: stream,
        assistant: assistant,
        assistantMessage: end,
        generation: generation,
        stillAllowed: allowed,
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
        await store.recoverInterrupted();
        _recovered = true;
      }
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
      final outcome = await engine.consolidateClaims(
        assistantId: assistant,
        generate: (prompt) => generate(
          config: settings.getProviderConfig(model.provider),
          modelId: model.id,
          prompt: prompt,
          conversationId: 'memory-claims-$assistant',
        ),
      );
      if (outcome == MemoryConsolidationOutcome.denied ||
          outcome == MemoryConsolidationOutcome.failed) {
        return;
      }
    }
  }

  /// Explicit user-invoked full rebuild over existing legal memory only.
  Future<MemoryConsolidationOutcome> rebuildClaims(String assistantId) async {
    final generate = generatePrompt;
    if (generate == null || _disposed) {
      return MemoryConsolidationOutcome.denied;
    }
    final model = _model();
    if (model == null) return MemoryConsolidationOutcome.noMaterial;
    return engine.consolidateClaims(
      assistantId: assistantId,
      rebuild: true,
      force: true,
      generate: (prompt) => generate(
        config: settings.getProviderConfig(model.provider),
        modelId: model.id,
        prompt: prompt,
        conversationId: 'memory-claims-$assistantId',
      ),
    );
  }

  Future<PreparedIsolatedTurn> prepareTurn({
    required String stream,
    required String assistant,
    required String activeReply,
    int? contextWindow,
    int? maxTokens,
    int? maxOutput,
    int? memoryBudgetTokens,
    int Function(List<Map<String, dynamic>> messages)? estimateInputTokens,
  }) async {
    if (chat.isTemporaryConversation(stream) ||
        _manualAccess(stream, assistant) == null) {
      throw StateError('isolated_writer_requires_durable_assistant_chat');
    }
    final revision = chat.contextRevision(stream);
    Future<List<Map<String, dynamic>>> resolve() async {
      if (_disposed || chat.contextRevision(stream) != revision) {
        throw StateError('isolated_writer_input_changed');
      }
      // Only selected authoritative parts; unsupported attachments/tools never
      // fall back to unselected cache contents. A minimal current user body is
      // used if history cannot be proved plain and safe.
      final selected = await store.readSelectedTranscript(
        stream: stream,
        assistant: assistant,
        activeReply: activeReply,
      );
      final List<Map<String, dynamic>> clean;
      if (selected != null) {
        clean = [
          for (final message in selected) Map<String, dynamic>.of(message),
        ];
      } else {
        final latest = await store.readLatestUserTurn(
          stream: stream,
          assistant: assistant,
          activeReply: activeReply,
        );
        if (latest == null) {
          throw StateError('isolated_writer_unverified_history');
        }
        clean = [
          {'role': 'user', 'content': latest},
        ];
      }
      // Budget is computed against the actual clean request without memory.
      // Both this dispatch and the preview share the same whole-item selection.
      final systemPrompt = assistants.getById(assistant)?.systemPrompt;
      final cleanRequest = buildIsolatedWriterRequest(
        systemPrompt: systemPrompt,
        cleanMessages: clean,
      );
      final inputTokens =
          estimateInputTokens?.call(cleanRequest) ??
          estimateDefaultsTokens(jsonEncode(cleanRequest));
      final budget = isolatedMemoryTokenBudget(
        contextWindow: contextWindow,
        maxTokens: maxTokens,
        maxOutput: maxOutput,
        inputTokens: inputTokens,
        memoryBudgetTokens: memoryBudgetTokens,
      );
      final suffix = await selectMemoryDispatchSuffix(
        engine: engine,
        assistantId: assistant,
        stream: stream,
        query: memoryDispatchQuery(clean),
        budgetTokens: budget,
        temporaryStreams: chat.temporaryConversationIds,
      );
      if (_disposed || chat.contextRevision(stream) != revision) {
        throw StateError('isolated_writer_input_changed');
      }
      return buildIsolatedWriterRequest(
        systemPrompt: systemPrompt,
        cleanMessages: clean,
        defaultsSuffix: suffix,
      );
    }

    return resolve;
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
