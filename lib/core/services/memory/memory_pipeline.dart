import 'package:uuid/uuid.dart';
import '../../models/usage_event.dart';
import 'dart:async';
import 'dart:collection';

import 'package:flutter/foundation.dart';

import '../../../utils/utf16_safe_cut.dart';
import '../../database/chat_database_repository.dart';
import '../../models/assistant.dart';
import '../../models/auto_retry_options.dart';
import '../../models/reasoning_request.dart';
import '../../models/chat_message.dart';
import '../../models/memory_entry.dart';
import '../../providers/assistant_provider.dart';
import '../../providers/memory_provider_v2.dart';
import '../../providers/settings_provider.dart';
import '../api/chat_api_service.dart';
import '../chat/chat_service.dart';
import 'isolated_memory_writer.dart';
import 'legacy_memory_progress.dart';
import 'memory_dispatch.dart';
import 'memory_engine.dart';
import 'memory_engine_models.dart';
import 'memory_block_builder.dart';
import 'memory_writer_worker.dart';
import 'memory_extractor.dart';
import 'memory_gatekeeper.dart';
import 'memory_profile_distiller.dart';
import 'memory_legacy_prompt_registry.dart';
import 'memory_prompts.dart';
import 'memory_repository.dart';
import 'memory_smart_add.dart';
import 'memory_trace.dart';

/// Bounded output budget for structured writer/claim JSON calls.
const int memoryWriterOutputTokenBudget = 2048;

class _MemoryPromptTail {
  _MemoryPromptTail(this.lang);

  static const maxMessageChars = 2000;
  final MemoryPromptLang lang;
  final List<String> _lines = [];
  int _length = 0;

  // Newest first. Once the suffix is longer than the prompt budget, earlier
  // messages cannot change either the text or its leading truncation marker.
  bool addText(String role, String text) {
    final prefix = switch (role) {
      'user' => lang == MemoryPromptLang.zh ? '用户：' : 'User: ',
      'assistant' => lang == MemoryPromptLang.zh ? '助手：' : 'Assistant: ',
      _ => null,
    };
    if (prefix == null || text.isEmpty) return true;
    final line = text.length > maxMessageChars
        ? '$prefix${text.substring(0, utf16SafeHeadEnd(text, maxMessageChars))}…'
        : '$prefix$text';
    _length += (_lines.isEmpty ? 0 : 2) + line.length;
    _lines.add(line);
    return _length <= 12000;
  }

  String build() {
    final joined = _lines.reversed.join('\n\n');
    return joined.length > 12000
        ? '…${joined.substring(utf16SafeTailStart(joined, joined.length - 12000))}'
        : joined;
  }
}

/// Result of a background organize run (§12 / §13.6).
class MemoryOrganizeResult {
  const MemoryOrganizeResult({
    required this.advanced,
    required this.gate,
    this.extractedCount = 0,
    this.error,
    this.forcedAdvance = false,
    this.windowSize = 0,
  });

  final bool advanced;
  final MemoryGateParseResult? gate;
  final int extractedCount;
  final String? error;
  final bool forcedAdvance;

  /// Messages in the processed window; 0 when the run stopped before building
  /// one.
  final int windowSize;
}

class MemoryOrganizeStatus {
  const MemoryOrganizeStatus({this.lastAt, this.lastResult});

  final DateTime? lastAt;
  final MemoryOrganizeResult? lastResult;
}

class _PipelineJob {
  _PipelineJob({
    required this.conversationId,
    required this.assistantId,
    required this.force,
    this.completer,
    this.onError,
  });

  final String conversationId;
  final String assistantId;
  final bool force;
  final Completer<MemoryOrganizeResult>? completer;
  final void Function(String error)? onError;
}

/// Background memory pipeline: Gatekeeper → Extract → Smart Add → Distiller.
///
/// Process-wide single-concurrency queue (max 8; drop oldest when full) (§12.8).
class MemoryPipelineService {
  MemoryPipelineService({
    required this.chatService,
    required this.repository,
    required this.chatRepository,
    required this._settings,
    required this._assistants,
    required this._memoryV2,
    MemoryTraceRecorder? traceRecorder,
    bool useIsolatedWriter = false,
    Future<String> Function({
      required ProviderConfig config,
      required String modelId,
      required String prompt,
      String? conversationId,
      String? requestId,
      ReasoningRequest reasoning,
    })?
    generateText,
    Future<String> Function({
      required ProviderConfig config,
      required String modelId,
      required String prompt,
      String? conversationId,
      String? requestId,
    })?
    generateWriterText,
    Future<MemoryGeneratedText> Function({
      required ProviderConfig config,
      required String modelId,
      required String prompt,
      String? conversationId,
      String? requestId,
    })?
    generateWriterTextDetailed,
  }) : traceRecorder = traceRecorder ?? MemoryTraceRecorder.instance,
       _generateText = generateText ?? _defaultGenerateText,
       _writerGenerateText = generateWriterText ?? _defaultWriterGenerateText,
       smartAdd = MemorySmartAdd(
         repository: repository,
         chatRepository: chatRepository,
       ),
       distiller = MemoryProfileDistiller(
         repository: repository,
         chatRepository: chatRepository,
       ) {
    if (useIsolatedWriter) {
      final detailed =
          generateWriterTextDetailed ??
          ({
            required ProviderConfig config,
            required String modelId,
            required String prompt,
            String? conversationId,
            String? requestId,
          }) async {
            if (generateWriterText != null) {
              return MemoryGeneratedText(
                await generateWriterText(
                  config: config,
                  modelId: modelId,
                  prompt: prompt,
                  conversationId: conversationId,
                  requestId: requestId,
                ),
              );
            }
            return _defaultWriterGenerateTextDetailed(
              config: config,
              modelId: modelId,
              prompt: prompt,
              conversationId: conversationId,
              requestId: requestId,
            );
          };
      _writer = IsolatedMemoryWriter(
        chat: chatService,
        repository: chatRepository,
        memories: repository,
        settings: _settings(),
        assistants: _assistants(),
        generate: (task, config, model, prompt) => _writerGenerateText(
          config: config,
          modelId: model,
          prompt: prompt,
          conversationId: task.stream,
          requestId: task.run,
        ),
        generatePrompt:
            ({
              required config,
              required modelId,
              required prompt,
              conversationId,
              requestId,
            }) => _writerGenerateText(
              config: config,
              modelId: modelId,
              prompt: prompt,
              conversationId: conversationId,
              requestId: requestId,
            ),
        generatePromptDetailed: detailed,
      );
    }
  }

  IsolatedMemoryWriter? _writer;
  bool get usesIsolatedWriter => _writer != null;
  MemoryEngine? get memoryEngine => _writer?.engine;

  void observeWriterCompletion(ChatMessage message, String assistantId) =>
      _writer?.observeCompleted(message, assistantId);

  void wakeWriter() => _writer?.wake();

  /// Stacks at most one isolated memory block onto the host's real request
  /// (§10.3), or returns null when no block is added. The host keeps every
  /// message, media part, attachment, world-book entry, tool definition and
  /// tool round; when the isolated writer is not active nothing is added.
  Future<List<Map<String, dynamic>>?> stackIsolatedMemoryOntoHostRequest({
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
  }) =>
      _writer?.stackOntoHostRequest(
        stream: stream,
        assistant: assistant,
        hostMessages: hostMessages,
        hostTools: hostTools,
        estimateInputTokens: estimateInputTokens,
        contextWindow: contextWindow,
        maxTokens: maxTokens,
        maxOutput: maxOutput,
        memoryBudgetTokens: memoryBudgetTokens,
        recordSelection: recordSelection,
      ) ??
      Future.value(null);

  /// User-invoked incremental consolidation over saved isolated memory.
  /// Returns denied when the isolated engine is not active.
  Future<MemoryConsolidationOutcome> organizeIsolatedNow({
    required String assistantId,
  }) =>
      _writer?.consolidateNow(assistantId) ??
      Future.value(MemoryConsolidationOutcome.denied);

  Future<MemoryWriterProgress> isolatedWriterProgress({
    required String assistantId,
  }) =>
      _writer?.writerProgress(assistantId) ??
      Future.value(MemoryWriterProgress.empty);

  /// EXPLICIT USER ACTION ONLY — never called automatically. See
  /// [IsolatedMemoryWriter.confirmLegacyFutureOnly]: records a future-only
  /// start for a §12 legacy-frozen assistant after the user confirmed the
  /// consequences; old history is never imported or relearned.
  Future<bool> confirmIsolatedLegacyFutureOnly({required String assistantId}) =>
      _writer?.confirmLegacyFutureOnly(assistantId) ?? Future.value(false);

  /// Read-only §12 legacy migration gate for the assistant. A malformed
  /// marker reports frozen (fail closed); this never mutates state.
  Future<LegacyMemoryGate> isolatedLegacyMemoryGate({
    required String assistantId,
  }) =>
      _writer?.legacyMemoryGate(assistantId) ??
      Future.value(const LegacyMemoryGate.clear());

  Future<int> retryIsolatedWriterTasks({required String assistantId}) =>
      _writer?.retryBlockedWriterTasks(assistantId) ?? Future.value(0);

  Future<int> skipIsolatedWriterTasks({required String assistantId}) =>
      _writer?.skipBlockedWriterTasks(assistantId) ?? Future.value(0);

  Future<int> revokeIsolatedWriterTasks({required String assistantId}) =>
      _writer?.revokeWriterTasks(assistantId) ?? Future.value(0);

  Future<ClaimRebuildProgress> isolatedClaimRebuildProgress({
    required String assistantId,
  }) =>
      _writer?.claimRebuildProgress(assistantId) ??
      Future.value(ClaimRebuildProgress.empty);

  Future<MemorySelectionMeta?> isolatedLastSelectionMeta({
    required String assistantId,
  }) => _writer?.lastSelectionMeta(assistantId) ?? Future.value(null);

  /// Content-free diagnosis of the latest consolidation run.
  Future<MemoryConsolidationDiagnostic?> isolatedConsolidationDiagnostic({
    required String assistantId,
  }) => _writer?.consolidationDiagnostic(assistantId) ?? Future.value(null);

  /// User-invoked full rebuild of inferred claims over saved isolated memory.
  Future<MemoryConsolidationOutcome> rebuildIsolatedClaims({
    required String assistantId,
    bool Function()? isCancelled,
    void Function(int completed, int total)? onProgress,
  }) =>
      _writer?.rebuildClaims(
        assistantId,
        isCancelled: isCancelled,
        onProgress: onProgress,
      ) ??
      Future.value(MemoryConsolidationOutcome.denied);

  void dispose() => _writer?.dispose();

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

  static Future<String> _defaultWriterGenerateText({
    required ProviderConfig config,
    required String modelId,
    required String prompt,
    String? conversationId,
    String? requestId,
  }) async {
    final result = await ChatApiService.generateMessage(
      attribution: UsageAttribution(
        UsagePurpose.memory,
        conversationId: conversationId,
      ),
      conversationId: conversationId,
      requestId: requestId,
      config: config,
      modelId: modelId,
      messages: [
        {'role': 'user', 'content': prompt},
      ],
      reasoning: ReasoningRequest.off,
      textOnly: true,
      maxTokens: memoryWriterOutputTokenBudget,
      builtInToolMode: BuiltInToolMode.none,
      retryOverride: const AutoRetryOptions.defaults().copyWith(
        enabled: false,
        maxRetries: 0,
      ),
      requestTimeout: const Duration(seconds: 120),
    );
    return result.text;
  }

  /// Same bounded writer request as [_defaultWriterGenerateText], preserving
  /// the provider's finish reason so an empty or truncated reply is never
  /// mistaken for a legal empty memory result.
  static Future<MemoryGeneratedText> _defaultWriterGenerateTextDetailed({
    required ProviderConfig config,
    required String modelId,
    required String prompt,
    String? conversationId,
    String? requestId,
  }) async {
    final result = await ChatApiService.generateMessage(
      attribution: UsageAttribution(
        UsagePurpose.memory,
        conversationId: conversationId,
      ),
      conversationId: conversationId,
      requestId: requestId,
      config: config,
      modelId: modelId,
      messages: [
        {'role': 'user', 'content': prompt},
      ],
      reasoning: ReasoningRequest.off,
      textOnly: true,
      maxTokens: memoryWriterOutputTokenBudget,
      builtInToolMode: BuiltInToolMode.none,
      retryOverride: const AutoRetryOptions.defaults().copyWith(
        enabled: false,
        maxRetries: 0,
      ),
      requestTimeout: const Duration(seconds: 120),
    );
    return MemoryGeneratedText(result.text, finishReason: result.finishReason);
  }

  final ChatService chatService;
  final MemoryRepository repository;
  final ChatDatabaseRepository chatRepository;
  final MemorySmartAdd smartAdd;
  final MemoryProfileDistiller distiller;

  /// Collects step-by-step traces of every background run (§debug viewer).
  final MemoryTraceRecorder traceRecorder;

  final SettingsProvider Function() _settings;
  final AssistantProvider Function() _assistants;
  final MemoryProviderV2 Function() _memoryV2;
  final Future<String> Function({
    required ProviderConfig config,
    required String modelId,
    required String prompt,
    String? conversationId,
    String? requestId,
    ReasoningRequest reasoning,
  })
  _generateText;
  final Future<String> Function({
    required ProviderConfig config,
    required String modelId,
    required String prompt,
    String? conversationId,
    String? requestId,
  })
  _writerGenerateText;

  static const int queueLimit = 8;
  static const int firstWindowCap = 20;
  static const int maxWindowFailures = 3;

  final Queue<_PipelineJob> _queue = Queue<_PipelineJob>();
  bool _running = false;

  /// Failures keyed by `(conversationId, watermark, windowEndOrder)`.
  final Map<String, int> _windowFailures = {};

  MemoryOrganizeStatus _lastStatus = const MemoryOrganizeStatus();
  MemoryOrganizeStatus get lastStatus => _lastStatus;

  /// Build `buildConversationText(window)` (§12.3).
  static String buildConversationText(
    List<ChatMessage> window,
    MemoryPromptLang lang,
  ) {
    final tail = _MemoryPromptTail(lang);
    for (final m in window.reversed) {
      if (!tail.addText(m.role, m.content.trim())) break;
    }
    return tail.build();
  }

  /// Whether conversation summary generation is allowed (§12.10 / D-27).
  static bool shouldGenerateConversationSummary({
    required bool allowPastConversationRecall,
    required bool generateConversationSummary,
  }) {
    return allowPastConversationRecall && generateConversationSummary;
  }

  /// Schedule after an assistant finalize. Never awaits; never throws to chat.
  void scheduleIfNeeded({
    required String conversationId,
    required String assistantId,
    void Function(String error)? onError,
  }) {
    if (usesIsolatedWriter) return;
    if (!_settings().memoryInjectionAllowedByGuard) return;
    try {
      _enqueue(
        _PipelineJob(
          conversationId: conversationId,
          assistantId: assistantId,
          force: false,
          onError: onError,
        ),
      );
    } catch (e, st) {
      debugPrint('MemoryPipeline.scheduleIfNeeded: $e\n$st');
      onError?.call(e.toString());
    }
  }

  /// Manual "整理记忆" — bypasses autoOrganize + N-turns; still needs model.
  Future<MemoryOrganizeResult> runNow({
    required String conversationId,
    required String assistantId,
  }) {
    if (usesIsolatedWriter) {
      return Future.value(
        const MemoryOrganizeResult(
          advanced: false,
          gate: null,
          error: 'isolated_writer_only',
        ),
      );
    }
    if (!_settings().memoryInjectionAllowedByGuard) {
      return Future.value(
        const MemoryOrganizeResult(
          advanced: false,
          gate: null,
          error: 'memory_legacy_guard_blocked',
        ),
      );
    }
    final completer = Completer<MemoryOrganizeResult>();
    _enqueue(
      _PipelineJob(
        conversationId: conversationId,
        assistantId: assistantId,
        force: true,
        completer: completer,
      ),
    );
    return completer.future;
  }

  void _enqueue(_PipelineJob job) {
    // A temporary conversation is discarded when the user leaves it and never
    // reaches the database. Distilling it into long-term memory would outlive
    // the conversation the user asked to be throwaway.
    if (chatService.isTemporaryConversation(job.conversationId)) {
      job.completer?.complete(
        const MemoryOrganizeResult(
          advanced: false,
          gate: null,
          error: 'temporary_conversation',
        ),
      );
      return;
    }

    // Coalesce pending (not running) jobs for the same conversation.
    _queue.removeWhere(
      (j) =>
          j.conversationId == job.conversationId &&
          j.completer == null &&
          job.completer == null,
    );
    _queue.addLast(job);
    while (_queue.length > queueLimit) {
      final dropped = _queue.removeFirst();
      dropped.onError?.call('queue_overflow');
      dropped.completer?.complete(
        const MemoryOrganizeResult(
          advanced: false,
          gate: null,
          error: 'queue_overflow',
        ),
      );
    }
    unawaited(_drain());
  }

  Future<void> _drain() async {
    if (_running) return;
    _running = true;
    try {
      while (_queue.isNotEmpty) {
        final job = _queue.removeFirst();
        MemoryOrganizeResult result;
        try {
          result = await _runJob(job);
        } catch (e, st) {
          debugPrint('MemoryPipeline job failed: $e\n$st');
          result = MemoryOrganizeResult(
            advanced: false,
            gate: null,
            error: e.toString(),
          );
        }
        _lastStatus = MemoryOrganizeStatus(
          lastAt: DateTime.now(),
          lastResult: result,
        );
        if (result.error != null && _isTaskFailure(result.error!)) {
          job.onError?.call(result.error!);
        }
        job.completer?.complete(result);
      }
    } finally {
      _running = false;
    }
  }

  /// Outcome codes that skip organize without counting as a task failure.
  static const Set<String> skipReasonCodes = {
    'temporary_conversation',
    'memory_disabled',
    'auto_organize_off',
    'streaming',
    'below_threshold',
    'empty_window',
  };

  static bool _isTaskFailure(String error) => !skipReasonCodes.contains(error);

  /// Open a trace for [job]. Returns null when recording is off or fails.
  MemoryTraceHandle? _beginJobTrace(_PipelineJob job) {
    // Temporary chats are discarded on exit; keep their traces out of the UI.
    if (chatService.isTemporaryConversation(job.conversationId)) {
      return null;
    }
    try {
      final assistant = _assistants().getById(job.assistantId);
      final convo = chatService.getConversation(job.conversationId);
      return traceRecorder.begin(
        trigger: job.force
            ? MemoryTraceTrigger.manual
            : MemoryTraceTrigger.autoTurns,
        scope: assistant == null
            ? MemoryTraceScope.global
            : memoryTraceScopeOf(assistant.memoryWriteScope),
        conversationId: job.conversationId,
        conversationTitle: convo?.title,
        assistantId: assistant?.id ?? job.assistantId,
        assistantName: assistant?.name,
      );
    } catch (_) {
      return null;
    }
  }

  Future<MemoryOrganizeResult> _runJob(_PipelineJob job) async {
    final handle = _beginJobTrace(job);
    MemoryOrganizeResult result;
    try {
      result = await _runJobBody(job, handle);
    } catch (e) {
      handle?.commit(error: e.toString());
      rethrow;
    }
    handle?.commit(
      advanced: result.advanced,
      forcedAdvance: result.forcedAdvance,
      error: result.error,
    );
    return result;
  }

  Future<MemoryOrganizeResult> _runJobBody(
    _PipelineJob job,
    MemoryTraceHandle? handle,
  ) async {
    // §12: with the isolated writer active the old Gatekeeper/Extractor route
    // must never run, consume a window or advance `lastMemoryExtractedOrder`
    // (which would mark old progress complete). `scheduleIfNeeded`/`runNow`
    // already refuse new jobs; this covers a job that was queued earlier.
    if (usesIsolatedWriter) {
      return const MemoryOrganizeResult(
        advanced: false,
        gate: null,
        error: 'isolated_writer_only',
      );
    }
    final settings = _settings();
    final assistants = _assistants();
    final assistant = assistants.getById(job.assistantId);
    if (assistant == null) {
      return const MemoryOrganizeResult(
        advanced: false,
        gate: null,
        error: 'assistant_missing',
      );
    }
    if (!assistant.enableMemory) {
      return const MemoryOrganizeResult(
        advanced: false,
        gate: null,
        error: 'memory_disabled',
      );
    }
    if (!job.force && !assistant.autoOrganizeMemory) {
      return const MemoryOrganizeResult(
        advanced: false,
        gate: null,
        error: 'auto_organize_off',
      );
    }

    final provKey = settings.memoryModelProvider;
    final mdlId = settings.memoryModelId;
    if (provKey == null || mdlId == null) {
      return const MemoryOrganizeResult(
        advanced: false,
        gate: null,
        error: 'memory_model_unset',
      );
    }
    // Provider/model must still exist (D-20).
    final cfg = settings.getProviderConfig(provKey);
    if (cfg.disabledModels.contains(mdlId) ||
        (cfg.models.isNotEmpty &&
            !cfg.models.contains(mdlId) &&
            cfg.modelOverrides[mdlId] == null)) {
      return const MemoryOrganizeResult(
        advanced: false,
        gate: null,
        error: 'memory_model_missing',
      );
    }

    final convo = chatService.getConversation(job.conversationId);
    if (convo == null) {
      return const MemoryOrganizeResult(
        advanced: false,
        gate: null,
        error: 'conversation_missing',
      );
    }

    final watermark = convo.lastMemoryExtractedOrder;
    final tail = _MemoryPromptTail(settings.resolvedMemoryPromptLang);
    final window = await chatRepository.readMemoryOrganizeWindow(
      job.conversationId,
      watermark: watermark,
      minAssistantTurns: job.force
          ? 0
          : assistant.memoryOrganizeEveryNTurns.clamp(1, 20),
      firstWindowLimit: firstWindowCap,
      // The extra unit distinguishes an exact fit from a truncated message.
      textPrefixLength: _MemoryPromptTail.maxMessageChars + 1,
      addText: tail.addText,
    );
    if (window == null) {
      return const MemoryOrganizeResult(
        advanced: false,
        gate: null,
        error: 'streaming',
      );
    }

    if (window.length == 0) {
      return MemoryOrganizeResult(
        advanced: false,
        gate: null,
        error: job.force ? 'empty_window' : 'below_threshold',
      );
    }
    final reasoning = settings.memoryModelThinkingEnabled
        ? (assistant.reasoning ?? ReasoningRequest.auto)
        : ReasoningRequest.off;

    bool canUseUserProfile() =>
        assistant.canUseUserProfile &&
        (assistants.getById(assistant.id)?.canUseUserProfile ?? false);
    Future<String> callModel(String prompt, {String? requestId}) =>
        MemoryModelPermit.shared.run(() {
          if (!(assistants.getById(job.assistantId)?.enableMemory ?? false)) {
            throw StateError('memory_disabled');
          }
          if (requestId != null && !canUseUserProfile()) {
            throw const UserProfileAccessRevoked();
          }
          return _generateText(
            conversationId: job.conversationId,
            requestId: requestId,
            config: cfg,
            modelId: mdlId,
            prompt: prompt,
            reasoning: reasoning,
          );
        });
    Future<String> callProfileModel(String prompt) async {
      final requestId = const Uuid().v4();
      void cancelIfRevoked() {
        if (!canUseUserProfile()) ChatApiService.cancelRequest(requestId);
      }

      if (!canUseUserProfile()) throw const UserProfileAccessRevoked();
      assistants.addListener(cancelIfRevoked);
      try {
        return await callModel(prompt, requestId: requestId);
      } finally {
        assistants.removeListener(cancelIfRevoked);
      }
    }

    return _processWindowBody(
      conversationId: job.conversationId,
      assistant: assistant,
      settings: settings,
      watermark: watermark,
      window: window,
      conversationText: tail.build(),
      canUseUserProfile: canUseUserProfile,
      handle: handle,
      llmCall: callModel,
      profileLlmCall: callProfileModel,
    );
  }

  /// Gatekeeper → Extract → Smart Add → Distiller for a prepared window.
  ///
  /// Exposed for tests (§18.1 / watermark / short-circuit).
  ///
  /// When [trace] is null a trace is opened and committed here, so direct
  /// callers are recorded too.
  @visibleForTesting
  Future<MemoryOrganizeResult> processWindow({
    required String conversationId,
    required Assistant assistant,
    required SettingsProvider settings,
    required int watermark,
    required List<({ChatMessage message, int order})> window,
    required Future<String> Function(String prompt) llmCall,
    MemoryTraceHandle? trace,
  }) async {
    final ownsTrace = trace == null;
    MemoryTraceHandle? handle = trace;
    if (ownsTrace) {
      if (chatService.isTemporaryConversation(conversationId)) {
        handle = null;
      } else {
        try {
          handle = traceRecorder.begin(
            trigger: MemoryTraceTrigger.manual,
            scope: memoryTraceScopeOf(assistant.memoryWriteScope),
            conversationId: conversationId,
            conversationTitle: chatService
                .getConversation(conversationId)
                ?.title,
            assistantId: assistant.id,
            assistantName: assistant.name,
          );
        } catch (_) {
          handle = null;
        }
      }
    }
    MemoryOrganizeResult result;
    try {
      result = await _processWindowBody(
        conversationId: conversationId,
        assistant: assistant,
        settings: settings,
        watermark: watermark,
        window: (
          startOrder: window.isEmpty ? -1 : window.first.order,
          endOrder: window.isEmpty ? -1 : window.last.order,
          length: window.length,
        ),
        conversationText: buildConversationText([
          for (final row in window) row.message,
        ], settings.resolvedMemoryPromptLang),
        canUseUserProfile: () => assistant.canUseUserProfile,
        profileLlmCall: llmCall,
        llmCall: llmCall,
        handle: handle,
      );
    } catch (e) {
      if (ownsTrace) handle?.commit(error: e.toString());
      rethrow;
    }
    if (ownsTrace) {
      handle?.commit(
        advanced: result.advanced,
        forcedAdvance: result.forcedAdvance,
        error: result.error,
      );
    }
    return result;
  }

  Future<MemoryOrganizeResult> _processWindowBody({
    required String conversationId,
    required Assistant assistant,
    required SettingsProvider settings,
    required int watermark,
    required ({int startOrder, int endOrder, int length}) window,
    required String conversationText,
    required bool Function() canUseUserProfile,
    required Future<String> Function(String prompt) profileLlmCall,
    required Future<String> Function(String prompt) llmCall,
    required MemoryTraceHandle? handle,
  }) async {
    if (window.length == 0) {
      return const MemoryOrganizeResult(
        advanced: false,
        gate: null,
        error: 'empty_window',
      );
    }
    final windowEnd = window.endOrder;
    final failureKey = '$conversationId|$watermark|$windowEnd';
    final lang = settings.resolvedMemoryPromptLang;
    // §12.3: classify stored templates once per window and keep that exact
    // version for the whole old executor chain. Custom text is passed
    // verbatim only to this isolated legacy route; the v2 writer/claim prompts
    // never read these settings.
    final gateZh = MemoryLegacyPromptRegistry.customOverride(
      MemoryLegacyPromptRegistry.gateZhKey,
      settings.memoryGatePromptZh,
    );
    final gateEn = MemoryLegacyPromptRegistry.customOverride(
      MemoryLegacyPromptRegistry.gateEnKey,
      settings.memoryGatePromptEn,
    );
    final extractZh = MemoryLegacyPromptRegistry.customOverride(
      MemoryLegacyPromptRegistry.extractZhKey,
      settings.memoryExtractPromptZh,
    );
    final extractEn = MemoryLegacyPromptRegistry.customOverride(
      MemoryLegacyPromptRegistry.extractEnKey,
      settings.memoryExtractPromptEn,
    );
    final smartAddZh = MemoryLegacyPromptRegistry.customOverride(
      MemoryLegacyPromptRegistry.smartAddZhKey,
      settings.memorySmartAddPromptZh,
    );
    final smartAddEn = MemoryLegacyPromptRegistry.customOverride(
      MemoryLegacyPromptRegistry.smartAddEnKey,
      settings.memorySmartAddPromptEn,
    );
    final smartAddBatchZh = MemoryLegacyPromptRegistry.customOverride(
      MemoryLegacyPromptRegistry.smartAddBatchZhKey,
      settings.memorySmartAddBatchPromptZh,
    );
    final smartAddBatchEn = MemoryLegacyPromptRegistry.customOverride(
      MemoryLegacyPromptRegistry.smartAddBatchEnKey,
      settings.memorySmartAddBatchPromptEn,
    );
    final distillZh = MemoryLegacyPromptRegistry.customOverride(
      MemoryLegacyPromptRegistry.profileDistillZhKey,
      settings.memoryProfileDistillPromptZh,
    );
    final distillEn = MemoryLegacyPromptRegistry.customOverride(
      MemoryLegacyPromptRegistry.profileDistillEnKey,
      settings.memoryProfileDistillPromptEn,
    );
    handle?.setWindow(
      watermark: watermark,
      startOrder: window.startOrder,
      endOrder: windowEnd,
      size: window.length,
    );

    // ── Gatekeeper ────────────────────────────────────────────────────────
    final gateStep = handle?.beginStep(MemoryTraceStepKind.gatekeeper);
    final gatePrompt = MemoryGatekeeper.buildPrompt(
      lang: lang,
      conversation: conversationText,
      overrideZh: gateZh,
      overrideEn: gateEn,
    );
    gateStep?.appendPrompt(gatePrompt);
    final String gateRaw;
    try {
      gateRaw = await llmCall(gatePrompt);
    } catch (e) {
      gateStep?.finish(
        MemoryTraceStepStatus.failed,
        error: 'gate_request_failed:$e',
      );
      _skipRemainingSteps(handle, from: MemoryTraceStepKind.extract);
      return _failWindow(
        failureKey: failureKey,
        conversationId: conversationId,
        windowEnd: windowEnd,
        assistantId: assistant.id,
        windowSize: window.length,
        gate: null,
        error: 'gate_request_failed:$e',
      );
    }
    gateStep?.appendResponse(gateRaw);
    final gate = MemoryGatekeeper.parse(gateRaw);
    gateStep?.parsedResult = gate.name;
    if (gate == MemoryGateParseResult.malformed) {
      gateStep?.finish(
        MemoryTraceStepStatus.failed,
        error: 'gate_parse_failed',
      );
      _skipRemainingSteps(handle, from: MemoryTraceStepKind.extract);
      return _failWindow(
        failureKey: failureKey,
        conversationId: conversationId,
        windowEnd: windowEnd,
        assistantId: assistant.id,
        windowSize: window.length,
        gate: gate,
        error: 'gate_parse_failed',
      );
    }
    gateStep?.finish(MemoryTraceStepStatus.success);
    if (gate == MemoryGateParseResult.skip) {
      _skipRemainingSteps(handle, from: MemoryTraceStepKind.extract);
      await _advance(conversationId, windowEnd);
      _windowFailures.remove(failureKey);
      return MemoryOrganizeResult(
        advanced: true,
        gate: gate,
        extractedCount: 0,
        windowSize: window.length,
      );
    }

    // ── Extract ───────────────────────────────────────────────────────────
    final extractStep = handle?.beginStep(MemoryTraceStepKind.extract);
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
    final extractPrompt = MemoryExtractor.buildPrompt(
      lang: lang,
      conversation: conversationText,
      existingMemory: existingMemory,
      writeScope: assistant.memoryWriteScope,
      overrideZh: extractZh,
      overrideEn: extractEn,
    );
    extractStep?.appendPrompt(extractPrompt);
    final String extractRaw;
    try {
      extractRaw = await llmCall(extractPrompt);
    } catch (e) {
      extractStep?.finish(
        MemoryTraceStepStatus.failed,
        error: 'extract_request_failed:$e',
      );
      _skipRemainingSteps(handle, from: MemoryTraceStepKind.smartAdd);
      return _failWindow(
        failureKey: failureKey,
        conversationId: conversationId,
        windowEnd: windowEnd,
        assistantId: assistant.id,
        windowSize: window.length,
        gate: gate,
        error: 'extract_request_failed:$e',
      );
    }
    extractStep?.appendResponse(extractRaw);
    final extracted = MemoryExtractor.parse(extractRaw);
    if (!extracted.ok) {
      extractStep?.finish(
        MemoryTraceStepStatus.failed,
        error: 'extract_parse_failed',
      );
      _skipRemainingSteps(handle, from: MemoryTraceStepKind.smartAdd);
      return _failWindow(
        failureKey: failureKey,
        conversationId: conversationId,
        windowEnd: windowEnd,
        assistantId: assistant.id,
        windowSize: window.length,
        gate: gate,
        error: 'extract_parse_failed',
      );
    }
    extractStep?.setParsedJson({
      'items': [
        for (final item in extracted.items)
          {
            'type': MemoryEntry.typeToString(item.type),
            if (item.scopeAttr != null) 'scope': item.scopeAttr,
            'content': item.content,
          },
      ],
    });
    extractStep?.finish(MemoryTraceStepStatus.success);
    if (extracted.items.isEmpty) {
      _skipRemainingSteps(handle, from: MemoryTraceStepKind.smartAdd);
      await _advance(conversationId, windowEnd);
      _windowFailures.remove(failureKey);
      return MemoryOrganizeResult(
        advanced: true,
        gate: gate,
        extractedCount: 0,
        windowSize: window.length,
      );
    }

    // ── Smart Add ─────────────────────────────────────────────────────────
    final smartItems = <SmartAddItem>[
      for (final item in extracted.items)
        () {
          final scope = MemorySmartAdd.resolveScopeForExtracted(
            policy: assistant.memoryWriteScope,
            scopeAttr: item.scopeAttr,
          );
          return SmartAddItem(
            type: item.type,
            content: item.content,
            scope: scope,
            assistantId: scope == MemoryScope.assistant ? assistant.id : null,
          );
        }(),
    ];

    final smartStep = handle?.beginStep(MemoryTraceStepKind.smartAdd);
    final smart = await smartAdd.addMany(
      items: smartItems,
      visibilityAssistantId: assistant.id,
      source: MemorySource.extracted,
      lang: lang,
      mode: assistant.memorySmartAddMode,
      llmCall: llmCall,
      perItemOverrideZh: smartAddZh,
      perItemOverrideEn: smartAddEn,
      batchOverrideZh: smartAddBatchZh,
      batchOverrideEn: smartAddBatchEn,
      traceStep: smartStep,
    );
    smartStep?.setParsedJson({
      'identityChanged': smart.identityChanged,
      'results': [for (final r in smart.results) r.toToolJson()],
    });
    smartStep?.finish(MemoryTraceStepStatus.success);

    // ── Profile Distiller (identity changes only) ─────────────────────────
    if (smart.identityChanged && canUseUserProfile()) {
      final distillStep = handle?.beginStep(
        MemoryTraceStepKind.profileDistiller,
      );
      try {
        final status = await distiller.run(
          lang: lang,
          assistantId: assistant.id,
          canUseUserProfile: canUseUserProfile,
          llmCall: profileLlmCall,
          overrideZh: distillZh,
          overrideEn: distillEn,
          traceStep: distillStep,
        );
        distillStep?.finish(
          status,
          error: status == MemoryTraceStepStatus.failed
              ? 'distill_failed'
              : null,
        );
      } catch (e) {
        debugPrint('MemoryPipeline distiller failed: $e');
        distillStep?.finish(MemoryTraceStepStatus.failed, error: e.toString());
      }
    } else {
      _skipStep(handle, MemoryTraceStepKind.profileDistiller);
    }

    // Smart Add (including degraded) and Distiller failure both advance (§12.8).
    await _advance(conversationId, windowEnd);
    _windowFailures.remove(failureKey);
    return MemoryOrganizeResult(
      advanced: true,
      gate: gate,
      extractedCount: extracted.items.length,
      windowSize: window.length,
    );
  }

  /// Record a stage the run never reached, so the viewer shows the full chain.
  void _skipStep(MemoryTraceHandle? handle, MemoryTraceStepKind kind) {
    handle?.beginStep(kind)?.finish(MemoryTraceStepStatus.skipped);
  }

  static const List<MemoryTraceStepKind> _organizeStages = [
    MemoryTraceStepKind.gatekeeper,
    MemoryTraceStepKind.extract,
    MemoryTraceStepKind.smartAdd,
    MemoryTraceStepKind.profileDistiller,
  ];

  void _skipRemainingSteps(
    MemoryTraceHandle? handle, {
    required MemoryTraceStepKind from,
  }) {
    if (handle == null) return;
    final start = _organizeStages.indexOf(from);
    if (start < 0) return;
    for (var i = start; i < _organizeStages.length; i++) {
      _skipStep(handle, _organizeStages[i]);
    }
  }

  Future<MemoryOrganizeResult> _failWindow({
    required String failureKey,
    required String conversationId,
    required int windowEnd,
    required String assistantId,
    required int windowSize,
    required MemoryGateParseResult? gate,
    required String error,
  }) async {
    final count = (_windowFailures[failureKey] ?? 0) + 1;
    _windowFailures[failureKey] = count;
    if (count >= maxWindowFailures) {
      await _advance(conversationId, windowEnd);
      _windowFailures.remove(failureKey);
      return MemoryOrganizeResult(
        advanced: true,
        gate: gate,
        error: error,
        forcedAdvance: true,
        windowSize: windowSize,
      );
    }
    return MemoryOrganizeResult(
      advanced: false,
      gate: gate,
      error: error,
      windowSize: windowSize,
    );
  }

  Future<void> _advance(String conversationId, int order) async {
    await chatRepository.setConversationLastMemoryExtractedOrder(
      conversationId,
      order,
    );
    // Keep in-memory Conversation in sync when present.
    final convo = chatService.getConversation(conversationId);
    if (convo != null) {
      convo.lastMemoryExtractedOrder = order;
    }
    try {
      await _memoryV2().reloadCurrentScope();
    } catch (_) {}
  }
}
