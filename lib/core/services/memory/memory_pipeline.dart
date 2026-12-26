import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:uuid/uuid.dart';

import '../../database/chat_database_repository.dart';
import '../../models/adaptive_memory.dart';
import '../../models/assistant.dart';
import '../../models/memory_entry.dart';
import '../../models/reasoning_request.dart';
import '../../models/usage_event.dart';
import '../../providers/assistant_provider.dart';
import '../../providers/memory_provider_v2.dart';
import '../../providers/settings_provider.dart';
import '../api/chat_api_service.dart';
import '../chat/chat_service.dart';
import 'adaptive_memory_store.dart';
import 'memory_block_builder.dart';
import 'memory_repository.dart';
import 'memory_smart_add.dart';
import 'memory_trace.dart';
import 'memory_writer.dart';

/// Result of one background memory organize window run.
class MemoryOrganizeResult {
  const MemoryOrganizeResult({
    required this.advanced,
    this.extractedCount = 0,
    this.error,
    this.windowSize = 0,
    this.hasMore = false,
    this.droppedItems = 0,
  });

  final bool advanced;
  final int extractedCount;
  final String? error;
  final int windowSize;
  final bool hasMore;
  final int droppedItems;
}

class MemoryOrganizeStatus {
  const MemoryOrganizeStatus({
    this.lastAt,
    this.lastResult,
    this.pendingCount = 0,
    this.isRunning = false,
    this.pausedError,
  });

  final DateTime? lastAt;
  final MemoryOrganizeResult? lastResult;
  final int pendingCount;
  final bool isRunning;
  final String? pausedError;
}

typedef MemoryConsolidateCallback =
    Future<void> Function(MemoryScope scope, String? assistantId, {bool force});

typedef MemoryGenerateTextFn =
    Future<String> Function({
      required ProviderConfig config,
      required String modelId,
      required String prompt,
      String? conversationId,
      String? requestId,
      ReasoningRequest reasoning,
    });

/// Adaptive single-pass background memory pipeline and durable scheduler.
///
/// Replaces the 3-stage `Gatekeeper -> Extractor -> ProfileDistiller` chain
/// with: durable queue (`chat_storage_meta_rows`) -> single-concurrency
/// chat-yielding scheduler -> `MemoryWriter` -> rule-first `MemorySmartAdd` ->
/// `RecentActivity` + cleared-key-aware profile updates -> dirty knowledge flag.
class MemoryPipelineService {
  MemoryPipelineService({
    required this.chatService,
    required this.repository,
    required this.chatRepository,
    required this._settings,
    required this._assistants,
    required this._memoryV2,
    AdaptiveMemoryStore? adaptiveStore,
    MemoryTraceRecorder? traceRecorder,
    MemoryGenerateTextFn? generateText,
    this._isChatBusy,
    DateTime Function()? clock,
    this.onConsolidate,
    this.onStatusChanged,
  }) : adaptiveStore =
           adaptiveStore ??
           AdaptiveMemoryStore(
             preferences: repository.preferences,
             chatRepository: chatRepository,
           ),
       traceRecorder = traceRecorder ?? MemoryTraceRecorder.instance,
       _generateText = generateText ?? _defaultGenerateText,
       _clock = clock ?? DateTime.now,
       smartAdd = MemorySmartAdd(
         repository: repository,
         chatRepository: chatRepository,
       );

  static Future<String> _defaultGenerateText({
    required ProviderConfig config,
    required String modelId,
    required String prompt,
    String? conversationId,
    String? requestId,
    ReasoningRequest reasoning = ReasoningRequest.auto,
  }) {
    return ChatApiService.generateText(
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
  }

  static const int maxWindowMessages = 16;
  static const int maxWindowChars = 8000;
  static const int maxMessageChars = 2400;
  static const int maxRetryAttempts = 3;
  static const Duration idleCompensationDelay = Duration(minutes: 10);
  static const Duration chatBusyDelay = Duration(seconds: 5);
  static const List<Duration> retryBackoffs = [
    Duration(minutes: 1),
    Duration(minutes: 5),
  ];

  /// Outcome codes that skip organize without counting as a task failure.
  static const Set<String> skipReasonCodes = {
    'temporary_conversation',
    'memory_disabled',
    'auto_organize_off',
    'streaming',
    'below_threshold',
    'empty_window',
    'assistant_missing',
    'conversation_missing',
    'memory_model_unset',
    'memory_model_missing',
  };

  static bool _isTaskFailure(String error) => !skipReasonCodes.contains(error);

  static bool shouldGenerateConversationSummary({
    required bool allowPastConversationRecall,
    required bool generateConversationSummary,
  }) => allowPastConversationRecall && generateConversationSummary;

  final ChatService chatService;
  final MemoryRepository repository;
  final ChatDatabaseRepository chatRepository;
  final AdaptiveMemoryStore adaptiveStore;
  final MemorySmartAdd smartAdd;
  final MemoryTraceRecorder traceRecorder;
  final MemoryConsolidateCallback? onConsolidate;
  final VoidCallback? onStatusChanged;

  final SettingsProvider Function() _settings;
  final AssistantProvider Function() _assistants;
  final MemoryProviderV2 Function() _memoryV2;
  final MemoryGenerateTextFn _generateText;
  final bool Function()? _isChatBusy;
  final DateTime Function() _clock;

  final Map<String, Completer<MemoryOrganizeResult>> _waiters = {};
  final Map<String, void Function(String error)> _errorCallbacks = {};
  final Set<String> _idleCompensatedJobs = {};

  bool _disposed = false;
  bool _draining = false;
  bool _rerunRequested = false;
  Future<void>? _drainFuture;
  Timer? _wakeTimer;

  @visibleForTesting
  Future<void> waitForIdle() => _drainFuture ?? Future<void>.value();

  MemoryOrganizeStatus _lastStatus = const MemoryOrganizeStatus();
  MemoryOrganizeStatus get lastStatus => _lastStatus;
  final ValueNotifier<MemoryOrganizeStatus> statusNotifier =
      ValueNotifier<MemoryOrganizeStatus>(const MemoryOrganizeStatus());

  /// Schedule after an assistant finalize. Never awaits; never throws to chat.
  void scheduleIfNeeded({
    required String conversationId,
    required String assistantId,
    void Function(String error)? onError,
  }) {
    if (_disposed) return;
    if (chatService.isTemporaryConversation(conversationId)) return;
    if (onError != null) _errorCallbacks[conversationId] = onError;
    final jobId = 'write:$conversationId';
    _idleCompensatedJobs.remove(jobId);
    final now = _clock().toUtc();
    unawaited(
      adaptiveStore
          .enqueueJob(
            MemoryJob(
              id: jobId,
              kind: MemoryJobKind.write,
              conversationId: conversationId,
              assistantId: assistantId,
              enqueuedAt: now,
              nextAttemptAt: now,
            ),
          )
          .then((_) => _drain())
          .catchError((Object e, StackTrace st) {
            debugPrint('MemoryPipeline.scheduleIfNeeded: $e\n$st');
            onError?.call(e.toString());
          }),
    );
  }

  /// Enqueue a consolidation job for [scope] / [assistantId].
  void scheduleConsolidation({
    required MemoryScope scope,
    String? assistantId,
    bool force = false,
  }) {
    if (_disposed) return;
    final key = UserKnowledgeSnapshot.scopeKeyFor(scope, assistantId);
    final now = _clock().toUtc();
    unawaited(
      adaptiveStore
          .enqueueJob(
            MemoryJob(
              id: 'consolidate:$key',
              kind: MemoryJobKind.consolidate,
              assistantId: assistantId ?? '',
              scope: scope,
              enqueuedAt: now,
              nextAttemptAt: now,
              force: force,
            ),
          )
          .then((_) {
            if (!_disposed) return _drain();
          })
          .catchError((Object e) {
            if (!_disposed) {
              debugPrint('MemoryPipeline.scheduleConsolidation: $e');
            }
          }),
    );
  }

  /// Resume any durable pending jobs left from a previous app session.
  void resumePendingJobs() {
    if (_disposed) return;
    unawaited(_drain());
  }

  /// Reset backoff counters on paused/failed jobs and immediately drain.
  Future<void> retryPendingJobs() async {
    if (_disposed) return;
    await adaptiveStore.retryAllJobs(now: _clock().toUtc());
    await _drain();
  }

  /// Manual "Organize memory" — bypasses autoOrganize and N-turns threshold.
  Future<MemoryOrganizeResult> runNow({
    required String conversationId,
    required String assistantId,
  }) async {
    if (_disposed) {
      return const MemoryOrganizeResult(advanced: false, error: 'disposed');
    }
    if (chatService.isTemporaryConversation(conversationId)) {
      return const MemoryOrganizeResult(
        advanced: false,
        error: 'temporary_conversation',
      );
    }
    final jobId = 'write:$conversationId';
    final previous = _waiters[jobId];
    if (previous != null && !previous.isCompleted) return previous.future;
    final completer = Completer<MemoryOrganizeResult>();
    _waiters[jobId] = completer;
    final now = _clock().toUtc();
    await adaptiveStore.enqueueJob(
      MemoryJob(
        id: jobId,
        kind: MemoryJobKind.write,
        conversationId: conversationId,
        assistantId: assistantId,
        enqueuedAt: now,
        nextAttemptAt: now,
        force: true,
      ),
    );
    unawaited(_drain());
    return completer.future;
  }

  /// Cleans up pending jobs, activity summary, and auto-extracted source links
  /// for a deleted conversation, pruning knowledge snapshots immediately.
  Future<void> notifyConversationDeleted(String conversationId) async {
    await adaptiveStore.removeJobsForConversation(conversationId);
    await adaptiveStore.removeActivity(conversationId);
    await adaptiveStore.pruneConversationReferences(conversationId);
    final archivedIds = await repository.removeConversationSources(
      conversationId,
    );
    if (archivedIds.isNotEmpty) {
      await adaptiveStore.pruneMemoryReferences(archivedIds);
    }
    try {
      await _memoryV2().reloadCurrentScope();
    } catch (_) {}
  }

  void dispose() {
    _disposed = true;
    _wakeTimer?.cancel();
    _wakeTimer = null;
    for (final waiter in _waiters.values) {
      if (!waiter.isCompleted) {
        waiter.complete(
          const MemoryOrganizeResult(advanced: false, error: 'disposed'),
        );
      }
    }
    _waiters.clear();
    statusNotifier.dispose();
  }

  bool _isAnyChatStreaming() {
    if (_isChatBusy != null) return _isChatBusy();
    try {
      for (final convo in chatService.getAllConversations()) {
        if (chatService.getMessages(convo.id).any((m) => m.isStreaming)) {
          return true;
        }
      }
    } catch (_) {}
    return false;
  }

  void _scheduleWake(Duration delay) {
    if (_disposed) return;
    _wakeTimer?.cancel();
    _wakeTimer = Timer(delay, () {
      _wakeTimer = null;
      unawaited(_drain());
    });
  }

  void _emitStatus(MemoryOrganizeStatus next) {
    _lastStatus = next;
    if (!_disposed) {
      statusNotifier.value = next;
    }
    onStatusChanged?.call();
  }

  Future<void> _drain() {
    if (_disposed) return Future<void>.value();
    if (_draining) {
      _rerunRequested = true;
      return _drainFuture ?? Future<void>.value();
    }
    _draining = true;
    Future<void> run() async {
      try {
        do {
          _rerunRequested = false;
          while (!_disposed) {
            final now = _clock().toUtc();
            final job = await adaptiveStore.nextReadyJob(now);
            if (_disposed) break;
            if (job == null) {
              await _refreshPendingStatus(isRunning: false);
              if (_disposed) break;
              await _armNextTimer(now);
              break;
            }
            if (!job.force && _isAnyChatStreaming()) {
              await _refreshPendingStatus(isRunning: false);
              _scheduleWake(chatBusyDelay);
              break;
            }
            await _refreshPendingStatus(isRunning: true);
            if (_disposed) break;
            if (job.kind == MemoryJobKind.consolidate) {
              await _handleConsolidateJob(job);
              continue;
            }
            await _handleWriteJob(job);
          }
        } while (_rerunRequested && !_disposed);
      } catch (e, st) {
        if (!_disposed) {
          debugPrint('MemoryPipeline._drain error: $e\n$st');
        }
      } finally {
        _draining = false;
        _drainFuture = null;
      }
    }

    final future = run();
    _drainFuture = future;
    return future;
  }

  Future<void> _armNextTimer(DateTime now) async {
    final jobs = await adaptiveStore.readJobs();
    DateTime? earliest;
    for (final job in jobs) {
      if (job.attempts >= maxRetryAttempts && !job.force) continue;
      if (earliest == null || job.nextAttemptAt.isBefore(earliest)) {
        earliest = job.nextAttemptAt;
      }
    }
    if (earliest == null) return;
    final wait = earliest.difference(now);
    _scheduleWake(wait.isNegative ? const Duration(seconds: 1) : wait);
  }

  Future<void> _refreshPendingStatus({
    required bool isRunning,
    MemoryOrganizeResult? lastResult,
  }) async {
    final jobs = await adaptiveStore.readJobs();
    String? pausedError;
    for (final job in jobs) {
      if (job.attempts >= maxRetryAttempts && job.lastError != null) {
        pausedError = job.lastError;
        break;
      }
    }
    _emitStatus(
      MemoryOrganizeStatus(
        lastAt: lastResult != null ? _clock() : _lastStatus.lastAt,
        lastResult: lastResult ?? _lastStatus.lastResult,
        pendingCount: jobs.length,
        isRunning: isRunning,
        pausedError: pausedError,
      ),
    );
  }

  Future<void> _handleConsolidateJob(MemoryJob job) async {
    final callback = onConsolidate;
    if (callback == null) {
      await adaptiveStore.removeJob(job.id);
      return;
    }
    try {
      final aid = job.assistantId.isEmpty ? null : job.assistantId;
      await callback(job.scope, aid, force: job.force);
      await adaptiveStore.removeJob(job.id);
    } catch (e) {
      debugPrint('MemoryPipeline consolidate failed: $e');
      await _rescheduleFailure(job, e.toString());
    }
  }

  Future<void> _handleWriteJob(MemoryJob job) async {
    final conversationId = job.conversationId;
    if (conversationId == null || conversationId.isEmpty) {
      await adaptiveStore.removeJob(job.id);
      return;
    }
    final bypassThreshold = job.force || _idleCompensatedJobs.contains(job.id);
    final result = await _runWriteJob(
      job,
      conversationId: conversationId,
      bypassThreshold: bypassThreshold,
    );
    final error = result.error;
    if (error == 'streaming') {
      await adaptiveStore.updateJob(
        job.copyWith(nextAttemptAt: _clock().toUtc().add(chatBusyDelay)),
      );
      _scheduleWake(chatBusyDelay);
    } else if (error == 'below_threshold' && !job.force && !bypassThreshold) {
      // Short-chat idle compensation: revisit after idle delay with threshold=1.
      _idleCompensatedJobs.add(job.id);
      await adaptiveStore.updateJob(
        job.copyWith(
          nextAttemptAt: _clock().toUtc().add(idleCompensationDelay),
          force: false,
        ),
      );
    } else if (error != null && _isTaskFailure(error)) {
      await _rescheduleFailure(job, error);
      _errorCallbacks.remove(conversationId)?.call(error);
    } else if (result.hasMore) {
      // Backlog continuation: immediately re-run next chunk from new watermark.
      await adaptiveStore.updateJob(
        job.copyWith(
          attempts: 0,
          nextAttemptAt: _clock().toUtc(),
          clearLastError: true,
        ),
      );
    } else {
      await adaptiveStore.removeJob(job.id);
      _idleCompensatedJobs.remove(job.id);
      _errorCallbacks.remove(conversationId);
    }

    await _refreshPendingStatus(isRunning: false, lastResult: result);
    final waiter = _waiters.remove(job.id);
    if (waiter != null && !waiter.isCompleted) {
      waiter.complete(result);
    }
  }

  Future<void> _rescheduleFailure(MemoryJob job, String error) async {
    final nextAttempts = job.attempts + 1;
    final delay = nextAttempts >= maxRetryAttempts
        ? const Duration(days: 365) // Paused until user retries or new message.
        : retryBackoffs[(nextAttempts - 1).clamp(0, retryBackoffs.length - 1)];
    await adaptiveStore.updateJob(
      job.copyWith(
        attempts: nextAttempts,
        nextAttemptAt: _clock().toUtc().add(delay),
        lastError: error,
        force: false,
      ),
    );
  }

  MemoryTraceHandle? _beginJobTrace(MemoryJob job, String conversationId) {
    if (chatService.isTemporaryConversation(conversationId)) return null;
    try {
      final assistant = _assistants().getById(job.assistantId);
      final convo = chatService.getConversation(conversationId);
      return traceRecorder.begin(
        trigger: job.force
            ? MemoryTraceTrigger.manual
            : MemoryTraceTrigger.autoTurns,
        scope: assistant == null
            ? MemoryTraceScope.global
            : memoryTraceScopeOf(assistant.memoryWriteScope),
        conversationId: conversationId,
        conversationTitle: convo?.title,
        assistantId: assistant?.id ?? job.assistantId,
        assistantName: assistant?.name,
      );
    } catch (_) {
      return null;
    }
  }

  Future<MemoryOrganizeResult> _runWriteJob(
    MemoryJob job, {
    required String conversationId,
    required bool bypassThreshold,
  }) async {
    final handle = _beginJobTrace(job, conversationId);
    try {
      final result = await _runWriteJobBody(
        job,
        conversationId: conversationId,
        bypassThreshold: bypassThreshold,
        handle: handle,
      );
      handle?.commit(advanced: result.advanced, error: result.error);
      return result;
    } catch (e) {
      handle?.commit(error: e.toString());
      return MemoryOrganizeResult(advanced: false, error: e.toString());
    }
  }

  Future<MemoryOrganizeResult> _runWriteJobBody(
    MemoryJob job, {
    required String conversationId,
    required bool bypassThreshold,
    required MemoryTraceHandle? handle,
  }) async {
    if (chatService.isTemporaryConversation(conversationId)) {
      return const MemoryOrganizeResult(
        advanced: false,
        error: 'temporary_conversation',
      );
    }
    final settings = _settings();
    final assistants = _assistants();
    final assistant = assistants.getById(job.assistantId);
    if (assistant == null) {
      return const MemoryOrganizeResult(
        advanced: false,
        error: 'assistant_missing',
      );
    }
    if (!assistant.enableMemory) {
      return const MemoryOrganizeResult(
        advanced: false,
        error: 'memory_disabled',
      );
    }
    if (!job.force && !assistant.autoOrganizeMemory) {
      return const MemoryOrganizeResult(
        advanced: false,
        error: 'auto_organize_off',
      );
    }

    final provKey = settings.memoryModelProvider;
    final mdlId = settings.memoryModelId;
    if (provKey == null || mdlId == null) {
      return const MemoryOrganizeResult(
        advanced: false,
        error: 'memory_model_unset',
      );
    }
    final cfg = settings.getProviderConfig(provKey);
    if (cfg.disabledModels.contains(mdlId) ||
        (cfg.models.isNotEmpty &&
            !cfg.models.contains(mdlId) &&
            cfg.modelOverrides[mdlId] == null)) {
      return const MemoryOrganizeResult(
        advanced: false,
        error: 'memory_model_missing',
      );
    }

    final convo = chatService.getConversation(conversationId);
    if (convo == null) {
      return const MemoryOrganizeResult(
        advanced: false,
        error: 'conversation_missing',
      );
    }

    final watermark = convo.lastMemoryExtractedOrder;
    final minTurns = job.force
        ? 0
        : bypassThreshold
        ? 1
        : assistant.memoryOrganizeEveryNTurns.clamp(1, 20);
    final window = await chatRepository.readAdaptiveMemoryWindow(
      conversationId,
      watermark: watermark,
      minAssistantTurns: minTurns,
      maxMessages: maxWindowMessages,
      maxChars: maxWindowChars,
      maxMessageChars: maxMessageChars,
    );
    if (window == null) {
      return const MemoryOrganizeResult(advanced: false, error: 'streaming');
    }
    if (window.messages.isEmpty) {
      if (window.endOrder > watermark) {
        await _advance(conversationId, window.endOrder);
        return MemoryOrganizeResult(
          advanced: true,
          windowSize: 0,
          hasMore: window.hasMore,
        );
      }
      return MemoryOrganizeResult(
        advanced: false,
        error: job.force ? 'empty_window' : 'below_threshold',
      );
    }

    final reasoning = settings.memoryModelThinkingEnabled
        ? (assistant.reasoning ?? ReasoningRequest.auto)
        : ReasoningRequest.off;
    bool canUseUserProfile() =>
        assistant.canUseUserProfile &&
        (assistants.getById(assistant.id)?.canUseUserProfile ?? false);
    Future<String> llmCall(String prompt, {String? requestId}) => _generateText(
      conversationId: conversationId,
      requestId: requestId,
      config: cfg,
      modelId: mdlId,
      prompt: prompt,
      reasoning: reasoning,
    );

    return _processWriterWindow(
      conversationId: conversationId,
      assistant: assistant,
      settings: settings,
      watermark: watermark,
      startOrder: window.startOrder,
      endOrder: window.endOrder,
      hasMore: window.hasMore,
      messages: [
        for (final m in window.messages)
          MemoryWriterMessage(
            id: m.id,
            role: m.role,
            text: m.text,
            timestamp: m.timestamp,
          ),
      ],
      canUseUserProfile: canUseUserProfile,
      llmCall: llmCall,
      handle: handle,
    );
  }

  /// Directly processes a prepared window (also exposed for unit tests).
  @visibleForTesting
  Future<MemoryOrganizeResult> processWriterMessages({
    required String conversationId,
    required Assistant assistant,
    required SettingsProvider settings,
    required int watermark,
    required int endOrder,
    required List<MemoryWriterMessage> messages,
    required Future<String> Function(String prompt) llmCall,
    bool hasMore = false,
  }) {
    return _processWriterWindow(
      conversationId: conversationId,
      assistant: assistant,
      settings: settings,
      watermark: watermark,
      startOrder: watermark + 1,
      endOrder: endOrder,
      hasMore: hasMore,
      messages: messages,
      canUseUserProfile: () => assistant.canUseUserProfile,
      llmCall: (prompt, {requestId}) => llmCall(prompt),
      handle: null,
    );
  }

  Future<MemoryOrganizeResult> _processWriterWindow({
    required String conversationId,
    required Assistant assistant,
    required SettingsProvider settings,
    required int watermark,
    required int startOrder,
    required int endOrder,
    required bool hasMore,
    required List<MemoryWriterMessage> messages,
    required bool Function() canUseUserProfile,
    required Future<String> Function(String prompt, {String? requestId})
    llmCall,
    required MemoryTraceHandle? handle,
  }) async {
    final lang = settings.resolvedMemoryPromptLang;
    final formatted = MemoryWriter.formatConversation(messages, lang);
    handle?.setWindow(
      watermark: watermark,
      startOrder: startOrder,
      endOrder: endOrder,
      size: messages.length,
    );

    final visible = await chatRepository.queryVisibleMemories(
      assistantId: assistant.id,
    );
    final totals = await chatRepository.countVisibleMemoriesByType(
      assistantId: assistant.id,
    );
    final existingMemory = MemoryBlockBuilder.buildMemoryBlock(
      visible: visible,
      totalByType: totals,
      lang: lang,
      maxItems: settings.memoryInjectionMaxItems,
    );
    final includeProfile = canUseUserProfile();
    final includeActivity = shouldGenerateConversationSummary(
      allowPastConversationRecall: assistant.allowPastConversationRecall,
      generateConversationSummary: assistant.generateConversationSummary,
    );
    final now = _clock().toUtc();

    // ── Single-pass Memory Writer ─────────────────────────────────────────
    final writerStep = handle?.beginStep(MemoryTraceStepKind.writer);
    final prompt = MemoryWriter.buildPrompt(
      lang: lang,
      conversationText: formatted.transcript,
      existingMemory: existingMemory,
      writeScope: assistant.memoryWriteScope,
      includeProfile: includeProfile,
      includeActivity: includeActivity,
      now: now,
      overrideZh: settings.memoryWriterPromptZh,
      overrideEn: settings.memoryWriterPromptEn,
    );
    writerStep?.appendPrompt(prompt);

    final String raw;
    try {
      raw = await llmCall(prompt, requestId: const Uuid().v4());
    } catch (e) {
      writerStep?.finish(
        MemoryTraceStepStatus.failed,
        error: 'writer_request_failed:$e',
      );
      return MemoryOrganizeResult(
        advanced: false,
        windowSize: messages.length,
        error: 'writer_request_failed:$e',
      );
    }
    writerStep?.appendResponse(raw);
    final parsed = MemoryWriter.parse(
      raw,
      includeProfile: includeProfile,
      includeActivity: includeActivity,
    );
    if (!parsed.ok) {
      final code = parsed.status == MemoryWriterParseStatus.truncated
          ? 'writer_truncated'
          : 'writer_parse_failed';
      writerStep?.finish(
        MemoryTraceStepStatus.failed,
        error: '$code:${parsed.error ?? ''}',
      );
      return MemoryOrganizeResult(
        advanced: false,
        windowSize: messages.length,
        error: code,
        droppedItems: parsed.droppedItems,
      );
    }
    writerStep?.setParsedJson({
      'itemCount': parsed.items.length,
      'droppedItems': parsed.droppedItems,
      'profileKeys': parsed.profileUpdates.keys.toList(),
      'hasActivity': parsed.activity != null,
    });
    writerStep?.finish(MemoryTraceStepStatus.success);

    // ── Rule-first Smart Add ──────────────────────────────────────────────
    final dirtyByScope = <({MemoryScope scope, String? assistantId}), int>{};
    void bumpDirty(MemoryScope scope, String? assistantId) {
      final key = (scope: scope, assistantId: assistantId);
      dirtyByScope.update(key, (v) => v + 1, ifAbsent: () => 1);
    }

    if (parsed.items.isNotEmpty) {
      final smartStep = handle?.beginStep(MemoryTraceStepKind.smartAdd);
      final smartItems = <SmartAddItem>[
        for (final item in parsed.items)
          () {
            final scope = MemorySmartAdd.resolveScopeForExtracted(
              policy: assistant.memoryWriteScope,
              scopeAttr: item.scopeAttr,
            );
            final aid = scope == MemoryScope.assistant ? assistant.id : null;
            return SmartAddItem(
              type: item.type,
              content: item.content,
              scope: scope,
              assistantId: aid,
              evidenceKind: item.evidenceKind,
              importance: item.importance,
              validUntil: item.validUntil,
              sources: MemoryWriter.resolveSources(
                conversationId: conversationId,
                aliases: item.sourceAliases,
                userAliases: formatted.userAliases,
                fallbackTime: now,
              ),
              replaces: item.replaces,
            );
          }(),
      ];
      final smart = await smartAdd.addMany(
        items: smartItems,
        visibilityAssistantId: assistant.id,
        source: MemorySource.extracted,
        lang: lang,
        mode: assistant.memorySmartAddMode,
        llmCall: (p) => llmCall(p),
        perItemOverrideZh: settings.memorySmartAddPromptZh,
        perItemOverrideEn: settings.memorySmartAddPromptEn,
        batchOverrideZh: settings.memorySmartAddBatchPromptZh,
        batchOverrideEn: settings.memorySmartAddBatchPromptEn,
        traceStep: smartStep,
      );
      smartStep?.setParsedJson({
        'results': [for (final r in smart.results) r.toToolJson()],
      });
      smartStep?.finish(MemoryTraceStepStatus.success);

      for (var i = 0; i < smart.results.length; i++) {
        final r = smart.results[i];
        final mergedDuplicateSource =
            r.action == SmartAddAction.skip &&
            r.id != null &&
            smartItems[i].sources.isNotEmpty;
        if (r.action != SmartAddAction.skip || mergedDuplicateSource) {
          bumpDirty(smartItems[i].scope, smartItems[i].assistantId);
        }
      }
    }

    // ── Profile Updates (respecting cleared keys) ─────────────────────────
    if (includeProfile && parsed.profileUpdates.isNotEmpty) {
      final cleared = await adaptiveStore.readClearedProfileKeys();
      final existingProfile = await chatRepository.readProfileFields();
      final existingByKey = {for (final f in existingProfile) f.key: f};
      for (final entry in parsed.profileUpdates.entries) {
        if (!canUseUserProfile()) break;
        if (cleared.contains(entry.key)) continue;
        final current = existingByKey[entry.key];
        // Never overwrite manual user-authored profile fields.
        if (current != null && current.source == MemorySource.manual) continue;
        if (current?.value == entry.value) continue;
        await repository.putProfileField(
          entry.key,
          entry.value,
          MemorySource.extracted,
          canWrite: canUseUserProfile,
        );
        writerStep?.addMutation(
          MemoryTraceMutation(
            kind: MemoryTraceMutationKind.profileFieldWritten,
            targetId: entry.key,
            before: current?.value,
            after: entry.value,
          ),
        );
      }
    }

    // ── Recent Activity Summary ───────────────────────────────────────────
    if (includeActivity && parsed.activity != null) {
      final act = parsed.activity!;
      final activityStep = handle?.beginStep(
        MemoryTraceStepKind.recentActivity,
      );
      final activity = RecentActivity(
        conversationId: conversationId,
        assistantId: assistant.id,
        scope: MemoryScope.assistant,
        topic: act.topic,
        currentTask: act.currentTask,
        decisions: act.decisions,
        openQuestions: act.openQuestions,
        updatedAt: now,
      );
      await adaptiveStore.upsertActivity(activity);
      bumpDirty(MemoryScope.assistant, assistant.id);
      activityStep?.addMutation(
        MemoryTraceMutation(
          kind: MemoryTraceMutationKind.recentActivityWritten,
          targetId: conversationId,
          after: act.topic,
        ),
      );
      activityStep?.finish(MemoryTraceStepStatus.success);
    }

    await _advance(conversationId, endOrder);
    for (final entry in dirtyByScope.entries) {
      await adaptiveStore.markKnowledgeDirty(
        scope: entry.key.scope,
        assistantId: entry.key.assistantId,
        delta: entry.value,
      );
      if (onConsolidate != null) {
        scheduleConsolidation(
          scope: entry.key.scope,
          assistantId: entry.key.assistantId,
        );
      }
    }
    return MemoryOrganizeResult(
      advanced: true,
      extractedCount: parsed.items.length,
      windowSize: messages.length,
      hasMore: hasMore,
      droppedItems: parsed.droppedItems,
    );
  }

  Future<void> _advance(String conversationId, int order) async {
    await chatRepository.setConversationLastMemoryExtractedOrder(
      conversationId,
      order,
    );
    final convo = chatService.getConversation(conversationId);
    if (convo != null) {
      convo.lastMemoryExtractedOrder = order;
    }
    try {
      await _memoryV2().reloadCurrentScope();
    } catch (_) {}
  }
}
