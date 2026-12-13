import 'package:uuid/uuid.dart';
import '../../models/usage_event.dart';
import 'dart:async';
import 'dart:collection';

import 'package:flutter/widgets.dart';

import '../../../utils/utf16_safe_cut.dart';
import '../../database/chat_database_repository.dart';
import '../../models/assistant.dart';
import '../../models/reasoning_request.dart';
import '../../models/chat_message.dart';
import '../../models/memory_entry.dart';
import '../../providers/assistant_provider.dart';
import '../../providers/memory_provider_v2.dart';
import '../../providers/settings_provider.dart';
import '../api/chat_api_service.dart';
import '../chat/chat_service.dart';
import 'memory_block_builder.dart';
import 'memory_conflict_judge.dart';
import 'memory_extractor.dart';
import 'memory_gatekeeper.dart';
import 'memory_model_scheduler.dart';
import 'memory_profile_distiller.dart';
import 'memory_prompts.dart';
import 'memory_repository.dart';
import 'memory_smart_add.dart';
import 'memory_tokenizer.dart';
import 'memory_trace.dart';
import 'memory_writer.dart';
import 'memory_consolidator.dart';
import '../../models/adaptive_memory.dart';

class _MemoryPromptTail {
  _MemoryPromptTail(
    this.lang, {
    this.newestFirst = true,
    this.maxMessageChars = 2000,
    this.maxTotalChars = 12000,
  });

  final bool newestFirst;
  final int maxMessageChars;
  final int maxTotalChars;
  final MemoryPromptLang lang;
  final List<String> _lines = [];
  int _length = 0;

  /// True once any message or the joined text had to be cut. A caller that
  /// acknowledges the underlying messages must never ignore this.
  bool truncated = false;

  // Newest first. Once the suffix is longer than the prompt budget, earlier
  // messages cannot change either the text or its leading truncation marker.
  bool addText(String role, String text) {
    final prefix = switch (role) {
      'user' => lang == MemoryPromptLang.zh ? '用户：' : 'User: ',
      'assistant' => lang == MemoryPromptLang.zh ? '助手：' : 'Assistant: ',
      _ => null,
    };
    if (prefix == null || text.isEmpty) return true;
    if (text.length > maxMessageChars) truncated = true;
    final line = text.length > maxMessageChars
        ? '$prefix${text.substring(0, utf16SafeHeadEnd(text, maxMessageChars))}…'
        : '$prefix$text';
    _length += (_lines.isEmpty ? 0 : 2) + line.length;
    _lines.add(line);
    return _length <= maxTotalChars;
  }

  String build() {
    final joined = (newestFirst ? _lines.reversed : _lines).join('\n\n');
    if (joined.length > maxTotalChars) {
      truncated = true;
      return '…${joined.substring(utf16SafeTailStart(joined, joined.length - maxTotalChars))}';
    }
    return joined;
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
    this.persisted,
    this.bypassThreshold = false,
  });

  /// Compensation/continuation bypasses only the turn count, never automatic
  /// learning consent. It survives restart as a reference-only checkpoint.
  final bool bypassThreshold;
  bool get ignoresTurnThreshold =>
      force ||
      bypassThreshold ||
      persisted?.checkpoint?['bypassThreshold'] == true;

  final MemoryJob? persisted;

  String? get pendingFactId {
    final id = persisted?.checkpoint?['pendingFactId'];
    return id is String ? id : null;
  }

  final String conversationId;
  final String assistantId;
  final bool force;
  final Completer<MemoryOrganizeResult>? completer;
  final void Function(String error)? onError;
}

/// One candidate on its way into a Writer batch, with the existing facts it
/// may overlap.
class _ConflictInput {
  _ConflictInput({
    required this.ordinal,
    required this.candidate,
    required this.observation,
    required this.candidates,
    this.fact,
  });

  /// 1-based position in the Writer batch; keeps pending ids stable across
  /// retries of the same window. Zero for an earlier pending candidate.
  final int ordinal;
  final MemoryWriterCandidate candidate;
  final bool observation;
  final List<MemoryEntry> candidates;

  /// Set when this is an earlier undecided candidate, not a new one.
  final MemoryPendingFact? fact;
}

class _ConflictResolution {
  const _ConflictResolution({
    required this.result,
    this.pending,
    this.aborted = false,
  });

  final MemoryWriterResult result;
  final MemoryPendingUpdate? pending;

  /// The window must not commit: access changed, or overlap could not be
  /// determined locally.
  final bool aborted;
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
    DateTime Function()? clock,
    Future<String> Function({
      required ProviderConfig config,
      required String modelId,
      required String prompt,
      String? conversationId,
      String? requestId,
      ReasoningRequest reasoning,
    })?
    generateText,
  }) : traceRecorder = traceRecorder ?? MemoryTraceRecorder.instance,
       _generateText = generateText ?? _defaultGenerateText,
       _clock = clock ?? DateTime.now,
       smartAdd = MemorySmartAdd(
         repository: repository,
         chatRepository: chatRepository,
       ),
       distiller = MemoryProfileDistiller(
         repository: repository,
         chatRepository: chatRepository,
       ) {
    chatService.addListener(_onWorkStateChanged);
  }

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

  final ChatService chatService;
  final MemoryRepository repository;
  final ChatDatabaseRepository chatRepository;
  final MemorySmartAdd smartAdd;
  final MemoryProfileDistiller distiller;
  late final MemoryConsolidator consolidator = MemoryConsolidator(repository);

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

  final DateTime Function() _clock;
  static const idleCompensationDelay = Duration(minutes: 15);
  static const continuationDelay = Duration(seconds: 30);

  bool get _isForeground {
    final state = WidgetsBinding.instance.lifecycleState;
    return state == null || state == AppLifecycleState.resumed;
  }

  Future<bool> _canStartMemoryCall() async =>
      !_disposed &&
      _isForeground &&
      !chatService.hasActiveGenerations &&
      !await chatRepository.hasActiveGenerations() &&
      !_disposed &&
      _isForeground &&
      !chatService.hasActiveGenerations;

  void _onWorkStateChanged() {
    MemoryModelScheduler.shared.notifyStateChanged();
    if (!_disposed &&
        _queue.isNotEmpty &&
        _isForeground &&
        !chatService.hasActiveGenerations) {
      unawaited(_drain());
    }
  }

  Future<String> _callMemoryModel({
    required ProviderConfig config,
    required String modelId,
    required String prompt,
    required bool manual,
    required bool Function() canCommit,
    String? conversationId,
    String? requestId,
    ReasoningRequest reasoning = ReasoningRequest.auto,
    Future<bool> Function()? validateEvidence,
  }) => MemoryModelScheduler.shared.run(
    manual: manual,
    isValid: () => !_disposed && canCommit(),
    canStart: _canStartMemoryCall,
    action: () async {
      if (validateEvidence != null && !await validateEvidence()) {
        throw const MemoryModelCallRevoked();
      }
      if (_disposed || !canCommit()) throw const MemoryModelCallRevoked();
      return _generateText(
        config: config,
        modelId: modelId,
        prompt: prompt,
        conversationId: conversationId,
        requestId: requestId,
        reasoning: reasoning,
      );
    },
  );

  /// Reason code for the last manual consolidation that did not run.
  String? lastConsolidateError;

  bool _unavailable(String code) {
    lastConsolidateError = code;
    return false;
  }

  static const int queueLimit = 8;
  static const int firstWindowCap = 20;
  static const int maxWindowFailures = 3;

  final Queue<_PipelineJob> _queue = Queue<_PipelineJob>();
  bool _running = false;
  bool _started = false;
  bool _disposed = false;
  bool _recovering = false;
  Timer? _retryTimer;
  AppLifecycleListener? _lifecycle;

  /// iOS has no always-running worker. Persisted work is replayed on launch
  /// and resume, with a timer only while this application is active.
  void start() {
    if (_started || _disposed) return;
    _started = true;
    chatService.addConversationDeletionListener(_removeDeletedSources);
    _lifecycle = AppLifecycleListener(
      onResume: () {
        _onWorkStateChanged();
        unawaited(recoverPendingWork());
      },
      onPause: () {
        _retryTimer?.cancel();
      },
      onHide: () {
        _retryTimer?.cancel();
      },
    );
    unawaited(recoverPendingWork(interrupted: true));
  }

  Future<void> _removeDeletedSources(Set<String> conversationIds) async {
    try {
      await repository.removeConversationSources(conversationIds);
    } catch (_) {
      // Read-time source validation still excludes deleted conversations.
      // Startup reconciliation retries cleanup without reconstructing text.
    }
  }

  Future<void> _reconcileDeletedSources() async {
    final candidates = <String>{
      for (final memory in await repository.readAll())
        for (final source in memory.metadata.evidence) source.conversationId,
      for (final activity in await repository.adaptive.readActivities())
        activity.conversationId,
    };
    final removed = <String>{};
    for (final id in candidates) {
      if (await chatRepository.getConversation(id) == null) removed.add(id);
    }
    if (removed.isNotEmpty) await repository.removeConversationSources(removed);
  }

  void dispose() {
    _disposed = true;
    chatService.removeConversationDeletionListener(_removeDeletedSources);
    chatService.removeListener(_onWorkStateChanged);
    MemoryModelScheduler.shared.notifyStateChanged();
    while (_queue.isNotEmpty) {
      _queue.removeFirst().completer?.complete(
        const MemoryOrganizeResult(
          advanced: false,
          gate: null,
          error: 'pipeline_disposed',
        ),
      );
    }
    _retryTimer?.cancel();
    _lifecycle?.dispose();
  }

  /// One bounded launch/resume compensation pass; never an iOS background
  /// service. Queued/retrying/blocked rows take precedence over idle discovery.
  Future<void> recoverPendingWork({bool interrupted = false}) async {
    if (_recovering || _disposed) return;
    _recovering = true;
    try {
      final now = _clock().toUtc();
      if (interrupted) {
        // Reset rows a killed process left as running even when the launch
        // happens while the app is not yet foreground.
        await repository.adaptive.recoverInterruptedJobs(now);
        await _reconcileDeletedSources();
      }
      if (!_isForeground) return;
      final jobs = await repository.adaptive.readJobs();
      final prioritized = [
        ...jobs.where((job) => job.userInitiated),
        ...jobs.where((job) => !job.userInitiated),
      ];
      for (final task in prioritized) {
        if (_disposed ||
            task.state == MemoryJobState.completed ||
            task.state == MemoryJobState.blocked ||
            task.state == MemoryJobState.running ||
            (task.nextAttemptAt?.isAfter(now) ?? false)) {
          continue;
        }
        final conversationId = task.conversationId;
        if (conversationId == null) continue;
        final conversation = await chatRepository.getConversation(
          conversationId,
        );
        final assistantId = conversation?.assistantId;
        if (assistantId == null) {
          await repository.adaptive.putJob(
            task.transition(
              MemoryJobState.blocked,
              now,
              errorCode: 'source_missing',
            ),
          );
          continue;
        }
        if (task.type == MemoryJobType.extract) {
          if (_queue.any((job) => job.persisted?.id == task.id)) continue;
          await _enqueue(
            _PipelineJob(
              conversationId: conversationId,
              assistantId: assistantId,
              force: task.userInitiated,
              persisted: task,
            ),
          );
        } else if (task.type == MemoryJobType.consolidate ||
            task.type == MemoryJobType.rebuild) {
          await consolidateScope(
            assistantId: assistantId,
            conversationId: conversationId,
            force: task.type == MemoryJobType.rebuild,
            userInitiated: task.userInitiated,
            resume: true,
          );
        }
      }
      await _scheduleIdleCompensation(now);
      _onWorkStateChanged();
    } catch (_) {
      // Keep the durable rows unchanged when storage is temporarily unavailable.
    } finally {
      _recovering = false;
      _armRetry();
    }
  }

  Future<void> _scheduleIdleCompensation(DateTime now) async {
    if (!await _canStartMemoryCall()) return;
    final settings = _settings();
    final provider = settings.memoryModelProvider;
    final model = settings.memoryModelId;
    if (provider == null || model == null) return;
    final config = settings.getProviderConfig(provider);
    if (config.disabledModels.contains(model) ||
        (config.models.isNotEmpty &&
            !config.models.contains(model) &&
            config.modelOverrides[model] == null)) {
      return;
    }
    final owners = _assistants().assistants
        .where(
          (assistant) => assistant.enableMemory && assistant.autoOrganizeMemory,
        )
        .map((assistant) => assistant.id)
        .toSet();
    final jobs = await repository.adaptive.readJobs();
    final excluded = <String>{
      for (final job in jobs)
        if (job.type == MemoryJobType.extract &&
            job.state != MemoryJobState.completed &&
            job.checkpoint?['pendingFactId'] == null &&
            job.conversationId != null)
          job.conversationId!,
      for (final job in _queue) job.conversationId,
    };
    final candidates = await chatRepository.readIdleMemoryConversations(
      inactiveBefore: now.subtract(idleCompensationDelay),
      assistantIds: owners,
      excludedConversationIds: excluded,
      limit: queueLimit - _queue.length,
    );
    for (final candidate in candidates) {
      if (_disposed || !_isForeground) break;
      await _enqueue(
        _PipelineJob(
          conversationId: candidate.conversationId,
          assistantId: candidate.assistantId,
          force: false,
          bypassThreshold: true,
        ),
      );
    }
  }

  void _armRetry() {
    _retryTimer?.cancel();
    if (!_started || _disposed) return;
    final state = WidgetsBinding.instance.lifecycleState;
    if (state != null && state != AppLifecycleState.resumed) return;
    _retryTimer = Timer(const Duration(seconds: 30), () {
      unawaited(recoverPendingWork());
    });
  }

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

  /// Clear adaptive memory and advance every conversation's learning boundary
  /// in the same SQLite transaction. Cached cursors are published only after
  /// the outer transaction has committed successfully.
  Future<void> clearAdaptiveMemory({bool includeManualProfile = false}) async {
    var advanced = <String, int>{};
    await repository.clearAdaptiveMemory(
      includeManualProfile: includeManualProfile,
      establishLearningBoundary: () async {
        advanced = await chatRepository.advanceAllMemoryWatermarksToEnd();
      },
    );
    for (final entry in advanced.entries) {
      final cached = chatService.getConversation(entry.key);
      if (cached != null) cached.lastMemoryExtractedOrder = entry.value;
    }
  }

  /// Update continuity references independently of automatic extraction and
  /// model availability. No new summary is generated here.
  Future<void> captureRecentActivity({
    required String conversationId,
    required String assistantId,
  }) async {
    final privacyRevision = repository.privacyRevision.value;
    try {
      final assistant = _assistants().getById(assistantId);
      if (assistant == null ||
          !assistant.enableMemory ||
          !assistant.allowPastConversationRecall ||
          chatService.isTemporaryConversation(conversationId)) {
        return;
      }
      final scope = MemorySmartAdd.resolveScopeForExtracted(
        policy: assistant.memoryWriteScope,
        scopeAttr: null,
      );
      final scopeKey = scope == MemoryScope.global
          ? 'global'
          : 'assistant:$assistantId';
      final head = await chatRepository.readRecentActivityHead(
        conversationId,
        assistantId,
      );
      if (head == null || head.messageIds.isEmpty) return;
      final previous = (await repository.adaptive.readActivities())
          .where((activity) => activity.conversationId == conversationId)
          .firstOrNull;
      final keepSummary =
          assistant.generateConversationSummary &&
          previous?.sourceRevision == head.revision &&
          previous?.summarizedRevision == head.revision;
      final title = head.title.substring(
        0,
        utf16SafeHeadEnd(head.title, head.title.length.clamp(0, 240)),
      );
      await repository.adaptive.putActivity(
        RecentActivity(
          conversationId: conversationId,
          assistantId: assistantId,
          scopeKey: scopeKey,
          topic: keepSummary ? previous!.topic : title,
          currentTask: keepSummary ? previous!.currentTask : null,
          decisions: keepSummary ? previous!.decisions : const [],
          openQuestions: keepSummary ? previous!.openQuestions : const [],
          latestUserMessageIds: head.messageIds,
          updatedAt: head.updatedAt.toUtc(),
          sourceRevision: head.revision,
          summarizedRevision: keepSummary ? head.revision : null,
          sourceEvidence: keepSummary ? previous!.sourceEvidence : const [],
        ),
        canCommit: () {
          final current = _assistants().getById(assistantId);
          return !_disposed &&
              repository.privacyRevision.value == privacyRevision &&
              current != null &&
              current.enableMemory &&
              current.allowPastConversationRecall &&
              current.memoryWriteScope == assistant.memoryWriteScope &&
              (!keepSummary || current.generateConversationSummary) &&
              !chatService.isTemporaryConversation(conversationId);
        },
      );
    } catch (_) {
      // Continuity capture cannot fail a successfully completed chat turn.
    }
  }

  /// Schedule after an assistant finalize. Never awaits; never throws to chat.
  void scheduleIfNeeded({
    required String conversationId,
    required String assistantId,
    void Function(String error)? onError,
  }) {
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

  /// Explicit, bounded retry of one undecided fact. It uses the normal queue
  /// and a durable job, but never re-extracts a processed chat or advances its
  /// watermark just to retry a conflict.
  Future<bool> retryPendingFact(MemoryPendingFact fact) async {
    final now = DateTime.now().toUtc();
    final task = MemoryJob(
      id: const Uuid().v4(),
      type: MemoryJobType.extract,
      scopeKey: fact.scopeKey,
      sourceRevision: fact.sourceRevision,
      conversationId: fact.conversationId,
      userInitiated: true,
      createdAt: now,
      updatedAt: now,
      checkpoint: {'pendingFactId': fact.id},
    );
    await repository.adaptive.putJob(task);
    final completer = Completer<MemoryOrganizeResult>();
    await _enqueue(
      _PipelineJob(
        conversationId: fact.conversationId,
        assistantId: fact.assistantId,
        force: true,
        completer: completer,
        persisted: task,
      ),
    );
    final result = await completer.future;
    return result.error == null;
  }

  Future<void> _enqueue(_PipelineJob job) async {
    try {
      await _enqueueBody(job);
    } catch (_) {
      job.onError?.call('job_persistence_failed');
      if (!(job.completer?.isCompleted ?? true)) {
        job.completer!.complete(
          const MemoryOrganizeResult(
            advanced: false,
            gate: null,
            error: 'job_persistence_failed',
          ),
        );
      }
    }
  }

  Future<void> _enqueueBody(_PipelineJob job) async {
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

    if (_disposed) {
      job.completer?.complete(
        const MemoryOrganizeResult(
          advanced: false,
          gate: null,
          error: 'pipeline_disposed',
        ),
      );
      return;
    }
    if (job.persisted == null) {
      try {
        final assistant = _assistants().getById(job.assistantId);
        final scope = assistant == null
            ? MemoryScope.assistant
            : MemorySmartAdd.resolveScopeForExtracted(
                policy: assistant.memoryWriteScope,
                scopeAttr: null,
              );
        final now = _clock().toUtc();
        final task = MemoryJob(
          id: const Uuid().v4(),
          type: MemoryJobType.extract,
          scopeKey: scope == MemoryScope.global
              ? 'global'
              : 'assistant:${job.assistantId}',
          sourceRevision: 0,
          conversationId: job.conversationId,
          userInitiated: job.force,
          checkpoint: job.bypassThreshold ? {'bypassThreshold': true} : null,
          createdAt: now,
          updatedAt: now,
        );
        await repository.adaptive.putJob(task);
        job = _PipelineJob(
          conversationId: job.conversationId,
          assistantId: job.assistantId,
          force: job.force,
          completer: job.completer,
          onError: job.onError,
          persisted: task,
        );
      } catch (_) {
        job.onError?.call('job_persistence_failed');
        job.completer?.complete(
          const MemoryOrganizeResult(
            advanced: false,
            gate: null,
            error: 'job_persistence_failed',
          ),
        );
        return;
      }
    }

    // The replacement covers the same unacknowledged watermark; old pending
    // rows can be completed only after the replacement has been persisted.
    final replaced = _queue
        .where(
          (j) =>
              j.conversationId == job.conversationId &&
              j.completer == null &&
              job.completer == null,
        )
        .toList();
    for (final old in replaced) {
      if (old.persisted != null) {
        await repository.adaptive.putJob(
          old.persisted!.transition(
            MemoryJobState.completed,
            DateTime.now().toUtc(),
          ),
        );
      }
      _queue.remove(old);
    }
    _queue.addLast(job);
    while (_queue.length > queueLimit) {
      final dropped = _queue.firstWhere(
        (candidate) => !candidate.force,
        orElse: () => _queue.first,
      );
      _queue.remove(dropped);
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
      while (_queue.isNotEmpty && !_disposed) {
        // One model call may finish after chat starts; never launch another
        // window until chat is idle again. The row stays durable meanwhile.
        if (!await _canStartMemoryCall()) break;
        final job = _queue.firstWhere(
          (candidate) => candidate.force,
          orElse: () => _queue.first,
        );
        _queue.remove(job);
        MemoryOrganizeResult result;
        MemoryJob? running;
        try {
          final task = job.persisted;
          if (task != null) {
            running = task.transition(
              MemoryJobState.running,
              _clock().toUtc(),
              runId: const Uuid().v4(),
            );
            if (!await repository.adaptive.claimJob(
              running,
              requireExisting: true,
            )) {
              running = null;
              throw StateError('memory_job_already_claimed');
            }
          }
          result = await _runJob(job);
        } catch (_) {
          result = const MemoryOrganizeResult(
            advanced: false,
            gate: null,
            error: 'memory_job_failed',
          );
        }
        if (running != null) {
          final now = _clock().toUtc();
          final error = result.error;
          var hasRemainder = false;
          if (result.advanced && job.pendingFactId == null) {
            try {
              hasRemainder = await chatRepository.hasUnprocessedMemoryMessages(
                job.conversationId,
              );
            } catch (_) {
              // The batch already committed. A metadata read failure must not
              // acknowledge an unknown suffix or turn success into failure.
              hasRemainder = true;
            }
          }
          final finished = hasRemainder
              ? running
                    .withCheckpoint({'bypassThreshold': true}, now)
                    .transition(
                      MemoryJobState.pending,
                      now,
                      retryCount: 0,
                      nextAttemptAt: now.add(continuationDelay),
                    )
              : result.advanced ||
                    error == 'below_threshold' ||
                    error == 'empty_window'
              ? running.transition(MemoryJobState.completed, now)
              : error == 'memory_disabled' ||
                    error == 'auto_organize_off' ||
                    error == 'temporary_conversation' ||
                    error == 'conversation_missing' ||
                    error == 'assistant_missing'
              ? running.transition(
                  MemoryJobState.blocked,
                  now,
                  errorCode: 'access_unavailable',
                )
              : running.failed(now, 'memory_job_deferred');
          try {
            await repository.adaptive.putJob(finished);
          } catch (_) {
            // A crash-safe running row will be recovered at the next launch.
          }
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
      _armRetry();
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

    if (job.pendingFactId != null) {
      return _runPendingConflict(job, handle, assistant, settings, cfg, mdlId);
    }

    // Keep customized legacy gate/extract templates operational until the
    // user's explicit template migration; defaults use the single-call Writer.
    final customLegacyPrompt =
        settings.memoryGatePromptZh != MemoryPrompts.gateZh ||
        settings.memoryGatePromptEn != MemoryPrompts.gateEn ||
        settings.memoryExtractPromptZh != MemoryPrompts.extractZh ||
        settings.memoryExtractPromptEn != MemoryPrompts.extractEn;
    if (!customLegacyPrompt) {
      return _runAdaptiveWriter(job, handle, assistant, settings, cfg, mdlId);
    }

    final watermark = convo.lastMemoryExtractedOrder;
    final initialPrivacyRevision = repository.privacyRevision.value;
    final legacyScope = MemorySmartAdd.resolveScopeForExtracted(
      policy: assistant.memoryWriteScope,
      scopeAttr: null,
    );
    final scopeKey = legacyScope == MemoryScope.global
        ? 'global'
        : 'assistant:${assistant.id}';
    // Use the Writer's privacy-aware reader: excluded user messages and the
    // assistant paraphrase that follows them never reach a legacy prompt.
    final input = await chatRepository.readMemoryWriterWindow(
      conversationId: job.conversationId,
      assistantId: assistant.id,
      scopeKey: scopeKey,
      watermark: watermark,
      now: DateTime.now().toUtc(),
      minAssistantTurns: job.ignoresTurnThreshold
          ? 0
          : assistant.memoryOrganizeEveryNTurns.clamp(1, 20),
    );
    if (input == null) {
      return const MemoryOrganizeResult(
        advanced: false,
        gate: null,
        error: 'streaming',
      );
    }
    if (input.messages.isEmpty) {
      if (input.endOrder <= watermark) {
        return MemoryOrganizeResult(
          advanced: false,
          gate: null,
          error: job.force ? 'empty_window' : 'below_threshold',
        );
      }
      // Only an excluded prefix remains. Acknowledge it under the mutation
      // lock after re-reading, never from the first asynchronous snapshot.
      final advanced = await repository.runExclusive(() async {
        final currentAssistant = assistants.getById(assistant.id);
        final current = await chatRepository.getConversation(
          job.conversationId,
        );
        if (_disposed ||
            repository.privacyRevision.value != initialPrivacyRevision ||
            currentAssistant == null ||
            !currentAssistant.enableMemory ||
            (!job.force && !currentAssistant.autoOrganizeMemory) ||
            currentAssistant.memoryWriteScope != assistant.memoryWriteScope ||
            chatService.isTemporaryConversation(job.conversationId) ||
            current == null ||
            current.assistantId != assistant.id ||
            current.lastMemoryExtractedOrder != watermark) {
          return false;
        }
        final verified = await chatRepository.readMemoryWriterWindow(
          conversationId: job.conversationId,
          assistantId: assistant.id,
          scopeKey: scopeKey,
          watermark: watermark,
          now: DateTime.now().toUtc(),
          minAssistantTurns: 0,
        );
        if (verified == null ||
            verified.messages.isNotEmpty ||
            verified.endOrder != input.endOrder) {
          return false;
        }
        await chatRepository.setConversationLastMemoryExtractedOrder(
          job.conversationId,
          input.endOrder,
        );
        return true;
      });
      if (advanced) {
        final inMemory = chatService.getConversation(job.conversationId);
        if (inMemory != null) {
          inMemory.lastMemoryExtractedOrder = input.endOrder;
        }
        try {
          await _memoryV2().reloadCurrentScope();
        } catch (_) {}
      }
      return MemoryOrganizeResult(
        advanced: advanced,
        gate: null,
        error: advanced ? null : 'legacy_source_changed',
      );
    }
    // The compatibility templates cannot select individual source IDs. Attach
    // only verified user evidence from this exact window; assistant text and
    // excluded/revised messages never authorize an automatic fact.
    // The reader returns whole messages only. These caps sit far above its
    // 12,000-character bound, so a compatibility prompt never sees a truncated
    // message that the watermark would then mark as fully processed.
    final tail = _MemoryPromptTail(
      settings.resolvedMemoryPromptLang,
      newestFirst: false,
      maxMessageChars: 200000,
      maxTotalChars: 200000,
    );
    for (final message in input.messages) {
      if (!tail.addText(message.role, message.text) || tail.truncated) {
        return const MemoryOrganizeResult(
          advanced: false,
          gate: null,
          error: 'legacy_window_too_large',
        );
      }
    }
    final window = (
      startOrder: input.startOrder,
      endOrder: input.endOrder,
      length: input.messages.length,
    );
    final sourceEvidence = [
      for (final message in input.messages)
        if (message.role == 'user' && message.evidence != null)
          message.evidence!,
    ];
    if (sourceEvidence.isEmpty) {
      return const MemoryOrganizeResult(
        advanced: false,
        gate: null,
        error: 'legacy_source_unavailable',
      );
    }
    final reasoning = settings.memoryModelThinkingEnabled
        ? (assistant.reasoning ?? ReasoningRequest.auto)
        : ReasoningRequest.off;

    final activeRequests = <String>{};
    bool canCommit() {
      final current = assistants.getById(assistant.id);
      return !_disposed &&
          repository.privacyRevision.value == initialPrivacyRevision &&
          current != null &&
          current.enableMemory &&
          (job.force || current.autoOrganizeMemory) &&
          current.memoryWriteScope == assistant.memoryWriteScope &&
          settings.memoryModelProvider == provKey &&
          settings.memoryModelId == mdlId &&
          !chatService.isTemporaryConversation(job.conversationId);
    }

    Future<bool> validateCommit() async {
      if (!canCommit()) return false;
      final valid = await chatRepository.validateMemoryEvidence(
        evidence: sourceEvidence,
        assistantId: assistant.id,
      );
      return valid && canCommit();
    }

    void cancelIfRevoked() {
      MemoryModelScheduler.shared.notifyStateChanged();
      if (canCommit()) return;
      for (final requestId in activeRequests) {
        ChatApiService.cancelRequest(requestId);
      }
    }

    bool canUseUserProfile() =>
        canCommit() &&
        assistant.canUseUserProfile &&
        (assistants.getById(assistant.id)?.canUseUserProfile ?? false);
    Future<String> callModel(String prompt, {String? requestId}) async {
      final id = requestId ?? const Uuid().v4();
      activeRequests.add(id);
      try {
        if (!await validateCommit()) throw const MemoryCommitRevoked();
        final response = await _callMemoryModel(
          manual: job.force,
          canCommit: canCommit,
          validateEvidence: validateCommit,
          conversationId: job.conversationId,
          requestId: id,
          config: cfg,
          modelId: mdlId,
          prompt: prompt,
          reasoning: reasoning,
        );
        if (!await validateCommit()) throw const MemoryCommitRevoked();
        return response;
      } finally {
        activeRequests.remove(id);
      }
    }

    Future<String> callProfileModel(String prompt) async {
      if (!canUseUserProfile()) throw const UserProfileAccessRevoked();
      return callModel(prompt);
    }

    assistants.addListener(cancelIfRevoked);
    settings.addListener(cancelIfRevoked);
    repository.privacyRevision.addListener(cancelIfRevoked);
    try {
      return await _processWindowBody(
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
        sourceEvidence: sourceEvidence,
        canCommit: canCommit,
        validateCommit: validateCommit,
      );
    } finally {
      assistants.removeListener(cancelIfRevoked);
      settings.removeListener(cancelIfRevoked);
      repository.privacyRevision.removeListener(cancelIfRevoked);
    }
  }

  Future<MemoryOrganizeResult> _runPendingConflict(
    _PipelineJob job,
    MemoryTraceHandle? handle,
    Assistant assistant,
    SettingsProvider settings,
    ProviderConfig config,
    String modelId,
  ) async {
    final scope = MemorySmartAdd.resolveScopeForExtracted(
      policy: assistant.memoryWriteScope,
      scopeAttr: null,
    );
    final scopeKey = scope == MemoryScope.global
        ? 'global'
        : 'assistant:${assistant.id}';
    final fact = (await repository.adaptive.readPendingFacts())
        .where((value) => value.id == job.pendingFactId)
        .firstOrNull;
    if (fact == null ||
        fact.scopeKey != scopeKey ||
        fact.assistantId != assistant.id ||
        fact.conversationId != job.conversationId) {
      return const MemoryOrganizeResult(
        advanced: false,
        gate: null,
        error: 'pending_fact_unavailable',
      );
    }
    final privacyRevision = repository.privacyRevision.value;
    final providerId = settings.memoryModelProvider;
    bool canCommit() {
      final current = _assistants().getById(assistant.id);
      final latest = _settings();
      return !_disposed &&
          repository.privacyRevision.value == privacyRevision &&
          current != null &&
          current.enableMemory &&
          current.memoryWriteScope == assistant.memoryWriteScope &&
          latest.memoryModelProvider == providerId &&
          latest.memoryModelId == modelId &&
          !chatService.isTemporaryConversation(job.conversationId);
    }

    final expected = await repository.readAll();
    final resolution = await _resolveWriterConflicts(
      job: job,
      handle: handle,
      assistant: assistant,
      config: config,
      modelId: modelId,
      scope: scope,
      scopeKey: scopeKey,
      sourceRevision: fact.sourceRevision,
      result: const MemoryWriterResult(
        memories: [],
        observations: [],
        corrections: [],
        activity: null,
        forgetRequests: [],
      ),
      expected: expected,
      canCommit: canCommit,
      retryPendingId: fact.id,
    );
    if (resolution.aborted || !canCommit()) {
      return const MemoryOrganizeResult(
        advanced: false,
        gate: null,
        error: 'writer_commit_deferred',
      );
    }
    final committed = await repository.applyWriterResult(
      result: resolution.result,
      scopeKey: scopeKey,
      conversationId: fact.conversationId,
      assistantId: assistant.id,
      sourceRevision: fact.sourceRevision,
      expectedMemories: expected,
      pending: resolution.pending,
      canCommit: canCommit,
      validateEvidence: (evidence) => chatRepository.validateMemoryEvidence(
        evidence: evidence,
        assistantId: assistant.id,
      ),
      // This is not an extraction window. Its chat cursor stays unchanged.
      acknowledge: () async {},
    );
    if (committed) {
      try {
        await _memoryV2().reloadCurrentScope();
        final changedFacts =
            resolution.result.memories.isNotEmpty ||
            resolution.result.observations.isNotEmpty ||
            resolution.result.corrections.isNotEmpty ||
            resolution.result.supersedes.isNotEmpty;
        if (changedFacts) {
          await consolidateScope(
            assistantId: assistant.id,
            conversationId: job.conversationId,
            correction:
                resolution.result.corrections.isNotEmpty ||
                resolution.result.supersedes.isNotEmpty,
            userInitiated: true,
          );
        }
      } catch (_) {
        // A reload or consolidation failure cannot undo the committed retry.
      }
    }
    return MemoryOrganizeResult(
      advanced: committed,
      gate: null,
      error: committed ? null : 'writer_commit_deferred',
    );
  }

  Future<MemoryOrganizeResult> _runAdaptiveWriter(
    _PipelineJob job,
    MemoryTraceHandle? handle,
    Assistant assistant,
    SettingsProvider settings,
    ProviderConfig config,
    String modelId,
  ) async {
    final initialPrivacyRevision = repository.privacyRevision.value;
    final scope = MemorySmartAdd.resolveScopeForExtracted(
      policy: assistant.memoryWriteScope,
      scopeAttr: null,
    );
    final providerId = settings.memoryModelProvider;
    final scopeKey = scope == MemoryScope.global
        ? 'global'
        : 'assistant:${assistant.id}';
    final conversation = await chatRepository.getConversation(
      job.conversationId,
    );
    if (conversation == null) {
      return const MemoryOrganizeResult(
        advanced: false,
        gate: null,
        error: 'conversation_missing',
      );
    }
    final watermark = conversation.lastMemoryExtractedOrder;
    final input = await chatRepository.readMemoryWriterWindow(
      conversationId: job.conversationId,
      assistantId: assistant.id,
      scopeKey: scopeKey,
      watermark: watermark,
      now: DateTime.now().toUtc(),
      minAssistantTurns: job.ignoresTurnThreshold
          ? 0
          : assistant.memoryOrganizeEveryNTurns.clamp(1, 20),
    );
    if (input != null && input.messages.isEmpty && input.endOrder > watermark) {
      final advanced = await repository.runExclusive(() async {
        final currentAssistant = _assistants().getById(assistant.id);
        final current = await chatRepository.getConversation(
          job.conversationId,
        );
        if (_disposed ||
            repository.privacyRevision.value != initialPrivacyRevision ||
            currentAssistant == null ||
            !currentAssistant.enableMemory ||
            (!job.force && !currentAssistant.autoOrganizeMemory) ||
            currentAssistant.memoryWriteScope != assistant.memoryWriteScope ||
            chatService.isTemporaryConversation(job.conversationId) ||
            current == null ||
            current.assistantId != assistant.id ||
            current.lastMemoryExtractedOrder != watermark) {
          return false;
        }
        // Re-read under the mutation lock; an exclusion may have changed.
        final verified = await chatRepository.readMemoryWriterWindow(
          conversationId: job.conversationId,
          assistantId: assistant.id,
          scopeKey: scopeKey,
          watermark: watermark,
          minAssistantTurns: 0,
          now: DateTime.now().toUtc(),
        );
        if (verified == null ||
            verified.messages.isNotEmpty ||
            verified.endOrder != input.endOrder) {
          return false;
        }
        await chatRepository.setConversationLastMemoryExtractedOrder(
          job.conversationId,
          input.endOrder,
        );
        return true;
      });
      if (advanced) {
        final cached = chatService.getConversation(job.conversationId);
        if (cached != null) cached.lastMemoryExtractedOrder = input.endOrder;
      }
      return MemoryOrganizeResult(
        advanced: advanced,
        gate: null,
        error: advanced ? null : 'writer_commit_deferred',
      );
    }
    if (input == null || input.messages.isEmpty) {
      return MemoryOrganizeResult(
        advanced: false,
        gate: null,
        error: input == null
            ? 'streaming'
            : job.force
            ? 'empty_window'
            : 'below_threshold',
      );
    }
    final expected = await repository.readAll();
    final visible = expected
        .where(
          (memory) =>
              memory.status == MemoryStatus.active &&
              memory.metadata.usableAt(DateTime.now()) &&
              (memory.scope == MemoryScope.global ||
                  (scopeKey != 'global' && memory.assistantId == assistant.id)),
        )
        .take(30)
        .toList();
    final allowActivitySummary = shouldGenerateConversationSummary(
      allowPastConversationRecall: assistant.allowPastConversationRecall,
      generateConversationSummary: assistant.generateConversationSummary,
    );
    final prompt = MemoryWriter.buildPrompt(
      now: DateTime.now().toUtc(),
      scopeKey: scopeKey,
      messages: input.messages,
      existingMemories: visible,
      allowActivitySummary: allowActivitySummary,
    );
    handle?.setWindow(
      watermark: watermark,
      startOrder: watermark + 1,
      endOrder: input.endOrder,
      size: input.messages.length,
    );
    final step = handle?.beginStep(
      MemoryTraceStepKind.extract,
      label: 'memory_writer',
    );
    step?.appendPrompt(prompt);
    final requestId = const Uuid().v4();
    bool canCommit() {
      final current = _assistants().getById(assistant.id);
      final latestSettings = _settings();
      return !_disposed &&
          repository.privacyRevision.value == initialPrivacyRevision &&
          current != null &&
          current.enableMemory &&
          current.memoryWriteScope == assistant.memoryWriteScope &&
          current.allowPastConversationRecall ==
              assistant.allowPastConversationRecall &&
          current.generateConversationSummary ==
              assistant.generateConversationSummary &&
          (job.force || current.autoOrganizeMemory) &&
          latestSettings.memoryModelProvider == providerId &&
          latestSettings.memoryModelId == modelId &&
          !chatService.isTemporaryConversation(job.conversationId);
    }

    void cancelIfRevoked() {
      MemoryModelScheduler.shared.notifyStateChanged();
      if (!canCommit()) ChatApiService.cancelRequest(requestId);
    }

    final assistants = _assistants();
    assistants.addListener(cancelIfRevoked);
    settings.addListener(cancelIfRevoked);
    repository.privacyRevision.addListener(cancelIfRevoked);
    try {
      if (!canCommit()) {
        return MemoryOrganizeResult(
          advanced: false,
          gate: null,
          error: 'writer_access_revoked',
          windowSize: input.messages.length,
        );
      }
      final raw = await _callMemoryModel(
        manual: job.force,
        canCommit: canCommit,
        validateEvidence: () => chatRepository.validateMemoryEvidence(
          evidence: [
            for (final message in input.messages)
              if (message.evidence != null) message.evidence!,
          ],
          assistantId: assistant.id,
        ),
        conversationId: job.conversationId,
        requestId: requestId,
        config: config,
        modelId: modelId,
        prompt: prompt,
        reasoning: settings.memoryModelThinkingEnabled
            ? (assistant.reasoning ?? ReasoningRequest.auto)
            : ReasoningRequest.off,
      );
      step?.appendResponse(raw);
      final result = MemoryWriter.parse(
        raw,
        scopeKey: scopeKey,
        messages: input.messages,
        existingMemories: visible,
        now: DateTime.now().toUtc(),
      );
      step?.setParsedJson({
        'unresolved_forget_requests': result.unresolvedForgetRequests,
      });
      final resolution = await _resolveWriterConflicts(
        job: job,
        handle: handle,
        assistant: assistant,
        config: config,
        modelId: modelId,
        scope: scope,
        scopeKey: scopeKey,
        sourceRevision: input.endOrder,
        result: result,
        expected: expected,
        canCommit: canCommit,
      );
      if (resolution.aborted) {
        step?.finish(
          MemoryTraceStepStatus.failed,
          error: 'writer_commit_deferred',
        );
        return MemoryOrganizeResult(
          advanced: false,
          gate: null,
          error: 'writer_commit_deferred',
          windowSize: input.messages.length,
        );
      }
      final inputEvidence = [
        for (final message in input.messages)
          if (message.evidence != null) message.evidence!,
      ];
      final committed = await repository.applyWriterResult(
        result: resolution.result,
        scopeKey: scopeKey,
        conversationId: job.conversationId,
        assistantId: assistant.id,
        sourceRevision: input.endOrder,
        expectedMemories: expected,
        allowActivitySummary: allowActivitySummary,
        pending: resolution.pending,
        canCommit: canCommit,
        validateEvidence: (evidence) => chatRepository.validateMemoryEvidence(
          evidence: [...inputEvidence, ...evidence],
          assistantId: assistant.id,
        ),
        acknowledge: () async {
          final current = await chatRepository.getConversation(
            job.conversationId,
          );
          if (current == null ||
              current.assistantId != assistant.id ||
              current.lastMemoryExtractedOrder != watermark ||
              !canCommit()) {
            throw StateError('writer_source_changed');
          }
          await chatRepository.setConversationLastMemoryExtractedOrder(
            job.conversationId,
            input.endOrder,
          );
        },
      );
      if (!committed) {
        step?.finish(
          MemoryTraceStepStatus.failed,
          error: 'writer_commit_deferred',
        );
        return MemoryOrganizeResult(
          advanced: false,
          gate: null,
          error: 'writer_commit_deferred',
          windowSize: input.messages.length,
        );
      }
      // Only publish the in-memory cursor after the full SQLite batch commits.
      final cached = chatService.getConversation(job.conversationId);
      if (cached != null) cached.lastMemoryExtractedOrder = input.endOrder;
      try {
        await _memoryV2().reloadCurrentScope();
      } catch (_) {
        // A UI reload failure cannot turn a committed batch into a failed job.
      }
      step?.finish(MemoryTraceStepStatus.success);
      // Extraction has already committed. A consolidation failure must not
      // report this Writer batch as failed or move its watermark again.
      try {
        await consolidateScope(
          assistantId: assistant.id,
          conversationId: job.conversationId,
          correction:
              resolution.result.corrections.isNotEmpty ||
              resolution.result.supersedes.isNotEmpty,
        );
      } catch (_) {
        // The persisted consolidation job owns retries and its error code.
      }
      return MemoryOrganizeResult(
        advanced: true,
        gate: null,
        extractedCount:
            resolution.result.memories.length +
            resolution.result.observations.length,
        windowSize: input.messages.length,
      );
    } catch (error) {
      // Never record arbitrary model/source payloads inside error strings:
      // only our own short codes are surfaced.
      final detail = error is FormatException ? error.message : null;
      final code = switch (error) {
        MemoryModelCallRevoked() => 'writer_access_revoked',
        MemoryCommitRevoked() => 'writer_commit_revoked',
        _
            when detail != null &&
                RegExp(r'^writer_[a-z0-9_]{1,40}$').hasMatch(detail) =>
          'writer_failed:$detail',
        _ => 'writer_failed',
      };
      step?.finish(MemoryTraceStepStatus.failed, error: code);
      return MemoryOrganizeResult(
        advanced: false,
        gate: null,
        error: code,
        windowSize: input.messages.length,
      );
    } finally {
      assistants.removeListener(cancelIfRevoked);
      settings.removeListener(cancelIfRevoked);
      repository.privacyRevision.removeListener(cancelIfRevoked);
    }
  }

  /// Undecided candidates re-judged per window; the rest wait.
  static const int _maxPendingPerWindow = 5;

  /// Existing facts sent per candidate. Only overlaps, never the whole store.
  static const int _conflictCandidateLimit = 5;

  /// Deterministic dedupe runs first; only candidates that may overlap an
  /// existing fact go to the single judgment call (§9.2 step 3). A failed
  /// judgment never overwrites an old fact and never force-adds a possibly
  /// conflicting one: those candidates stay pending for a later window.
  Future<_ConflictResolution> _resolveWriterConflicts({
    required _PipelineJob job,
    required MemoryTraceHandle? handle,
    required Assistant assistant,
    required ProviderConfig config,
    required String modelId,
    required MemoryScope scope,
    required String scopeKey,
    required int sourceRevision,
    required MemoryWriterResult result,
    required List<MemoryEntry> expected,
    required bool Function() canCommit,
    String? retryPendingId,
  }) async {
    final now = DateTime.now().toUtc();
    final owner = scope == MemoryScope.global ? null : assistant.id;
    bool sameScope(MemoryEntry entry) =>
        entry.scope == scope && entry.assistantId == owner;
    bool isProtected(MemoryEntry entry) =>
        entry.source == MemorySource.manual ||
        entry.metadata.evidenceKind == MemoryEvidenceKind.manual ||
        entry.metadata.userPinned ||
        entry.metadata.userConfirmed;

    final stored = [
      for (final fact in await repository.adaptive.readPendingFacts())
        if (retryPendingId == null || fact.id == retryPendingId)
          retryPendingId == null ? fact : fact.retry(now),
    ];
    final dropped = <String>{};
    final earlier = <MemoryPendingFact>[];
    for (final fact in stored) {
      if (fact.scopeKey != scopeKey || fact.assistantId != assistant.id) {
        continue;
      }
      if (fact.expiredAt(now)) {
        dropped.add(fact.id);
        continue;
      }
      if (fact.parked) continue;
      // A candidate whose sources were deleted or forgotten has no basis
      // left; it leaves with this batch instead of being judged again.
      final usable = await chatRepository.validateMemoryEvidence(
        evidence: fact.evidence,
        assistantId: assistant.id,
      );
      if (usable) {
        earlier.add(fact);
      } else {
        dropped.add(fact.id);
      }
    }
    earlier.sort((a, b) => a.createdAt.compareTo(b.createdAt));

    final inputs = <_ConflictInput>[];
    final direct = <_ConflictInput>[];
    try {
      final seen = <String>{};
      var ordinal = 0;
      for (final candidate in [...result.memories, ...result.observations]) {
        ordinal++;
        final normalized = MemoryEntry.normalizeContent(candidate.content);
        final observation =
            candidate.evidenceKind == MemoryEvidenceKind.observed;
        // An earlier undecided candidate with the same text is subsumed by
        // this one: it is decided, or re-attempted, exactly once.
        final linked = stored
            .where(
              (value) =>
                  value.scopeKey == scopeKey &&
                  value.assistantId == assistant.id &&
                  !dropped.contains(value.id) &&
                  value.type == candidate.type &&
                  MemoryEntry.normalizeContent(value.content) == normalized,
            )
            .firstOrNull;
        // A repeat inside the batch, or a text an active fact already has, is
        // the deterministic dedupe path and never reaches the model.
        final duplicate =
            !seen.add('${candidate.type.name}|$normalized') ||
            expected.any(
              (entry) =>
                  sameScope(entry) &&
                  entry.status == MemoryStatus.active &&
                  entry.type == candidate.type &&
                  MemoryEntry.normalizeContent(entry.content) == normalized,
            );
        if (duplicate) {
          direct.add(
            _ConflictInput(
              ordinal: ordinal,
              candidate: candidate,
              observation: observation,
              candidates: const <MemoryEntry>[],
              fact: linked,
            ),
          );
          continue;
        }
        inputs.add(
          _ConflictInput(
            ordinal: ordinal,
            candidate: candidate,
            observation: observation,
            candidates: await _overlappingMemories(
              content: candidate.content,
              type: candidate.type,
              assistantId: owner,
              expected: expected,
              sameScope: sameScope,
              now: now,
            ),
            fact: linked,
          ),
        );
      }
      for (final fact in earlier.take(_maxPendingPerWindow)) {
        if (seen.contains(
          '${fact.type.name}|${MemoryEntry.normalizeContent(fact.content)}',
        )) {
          continue;
        }
        inputs.add(
          _ConflictInput(
            ordinal: 0,
            candidate: MemoryWriterCandidate(
              content: fact.content,
              type: fact.type,
              evidenceKind: fact.evidenceKind,
              evidence: fact.evidence,
              validUntil: fact.validUntil,
            ),
            observation: fact.evidenceKind == MemoryEvidenceKind.observed,
            candidates: await _overlappingMemories(
              content: fact.content,
              type: fact.type,
              assistantId: owner,
              expected: expected,
              sameScope: sameScope,
              now: now,
            ),
            fact: fact,
          ),
        );
      }
    } catch (_) {
      // Without the local search there is no way to tell an independent fact
      // from a conflicting one. Defer the window instead of guessing.
      return _ConflictResolution(result: result, aborted: true);
    }

    final judged = [
      for (final input in inputs)
        if (input.candidates.isNotEmpty) input,
    ];
    MemoryConflictPlan? plan;
    if (judged.isNotEmpty) {
      final items = [
        for (var index = 0; index < judged.length; index++)
          MemoryConflictItem(
            index: index + 1,
            content: judged[index].candidate.content,
            type: judged[index].candidate.type,
            candidates: judged[index].candidates,
          ),
      ];
      final prompt = MemoryConflictJudge.buildPrompt(
        now: now,
        scopeKey: scopeKey,
        items: items,
      );
      final judgeStep = handle?.beginStep(
        MemoryTraceStepKind.extract,
        label: 'memory_conflict_judge',
      );
      judgeStep?.appendPrompt(prompt);
      if (!canCommit()) {
        return _ConflictResolution(result: result, aborted: true);
      }
      final judgeRequestId = const Uuid().v4();
      void cancelJudge() {
        MemoryModelScheduler.shared.notifyStateChanged();
        if (!canCommit()) ChatApiService.cancelRequest(judgeRequestId);
      }

      final judgeAssistants = _assistants();
      final judgeSettings = _settings();
      judgeAssistants.addListener(cancelJudge);
      judgeSettings.addListener(cancelJudge);
      repository.privacyRevision.addListener(cancelJudge);
      try {
        final judgeRaw = await _callMemoryModel(
          manual: job.force,
          canCommit: canCommit,
          validateEvidence: () => chatRepository.validateMemoryEvidence(
            evidence: [for (final input in judged) ...input.candidate.evidence],
            assistantId: assistant.id,
          ),
          conversationId: job.conversationId,
          requestId: judgeRequestId,
          config: config,
          modelId: modelId,
          prompt: prompt,
          reasoning: judgeSettings.memoryModelThinkingEnabled
              ? (assistant.reasoning ?? ReasoningRequest.auto)
              : ReasoningRequest.off,
        );
        judgeStep?.appendResponse(judgeRaw);
        plan = MemoryConflictJudge.parse(judgeRaw, items: items);
        judgeStep?.finish(MemoryTraceStepStatus.success);
      } catch (_) {
        // Keep every judged candidate pending; never record model payloads.
        judgeStep?.finish(
          MemoryTraceStepStatus.failed,
          error: 'conflict_judge_failed',
        );
      } finally {
        judgeAssistants.removeListener(cancelJudge);
        judgeSettings.removeListener(cancelJudge);
        repository.privacyRevision.removeListener(cancelJudge);
      }
    }

    final memories = <MemoryWriterCandidate>[];
    final observations = <MemoryWriterCandidate>[];
    final corrections = <MemoryWriterCandidate>[...result.corrections];
    final supersedes = <MemorySupersedeCandidate>[];
    final upserts = <MemoryPendingFact>[];
    final removeIds = <String>{...dropped};
    final usedTargets = {
      for (final item in result.corrections) item.targetMemoryId!,
    };
    void keep(_ConflictInput input) =>
        (input.observation ? observations : memories).add(input.candidate);
    void resolve(_ConflictInput input) {
      if (input.fact != null) removeIds.add(input.fact!.id);
    }

    void park(_ConflictInput input, String reason) {
      final fact = input.fact;
      // A parked candidate stays exactly as it is: it is never un-parked by
      // a later repeat of the same text.
      if (fact != null && fact.parked) return;
      if (fact != null && !dropped.contains(fact.id)) {
        upserts.add(fact.attempted(now, reason));
        return;
      }
      // No usable earlier candidate: this window's own sources carry it.
      upserts.add(
        MemoryPendingFact(
          id: 'pending:${job.conversationId}:$sourceRevision:${input.ordinal}',
          scopeKey: scopeKey,
          assistantId: assistant.id,
          conversationId: job.conversationId,
          content: input.candidate.content,
          type: input.candidate.type,
          evidenceKind: input.candidate.evidenceKind,
          evidence: input.candidate.evidence,
          sourceRevision: sourceRevision,
          attempts: 1,
          reason: reason,
          createdAt: now,
          lastAttemptAt: now,
          validUntil: input.candidate.validUntil,
        ),
      );
    }

    for (final input in direct) {
      keep(input);
      resolve(input);
    }
    var position = 0;
    for (final input in inputs) {
      final expiry = input.candidate.validUntil;
      if (expiry != null && !expiry.isAfter(DateTime.now().toUtc())) {
        if (input.candidates.isNotEmpty) position++;
        resolve(input);
        continue;
      }
      if (input.candidates.isEmpty) {
        // Clear, independent and without overlap: a new fact, no model call.
        keep(input);
        resolve(input);
        continue;
      }
      position++;
      if (plan == null) {
        park(input, 'judge_failed');
        continue;
      }
      final decision = plan.forItem(position);
      if (decision == null) {
        park(input, 'uncertain');
        continue;
      }
      final targetId = decision.targetMemoryId;
      final target = targetId == null
          ? null
          : input.candidates.where((entry) => entry.id == targetId).firstOrNull;
      switch (decision.kind) {
        case MemoryConflictDecisionKind.keepNew:
          keep(input);
          resolve(input);
        case MemoryConflictDecisionKind.skip:
          resolve(input);
        case MemoryConflictDecisionKind.uncertain:
          park(input, 'uncertain');
        case MemoryConflictDecisionKind.update:
        case MemoryConflictDecisionKind.supersede:
          // An observation is weak evidence; it never replaces a fact.
          if (target == null ||
              input.observation ||
              isProtected(target) ||
              usedTargets.contains(target.id)) {
            park(
              input,
              target != null && isProtected(target)
                  ? 'protected_target'
                  : 'uncertain',
            );
          } else if (decision.kind == MemoryConflictDecisionKind.update &&
              MemoryConflictJudge.turnsPlanIntoDone(
                target.content,
                input.candidate.content,
              )) {
            park(input, 'guard_rejected');
          } else {
            usedTargets.add(target.id);
            if (decision.kind == MemoryConflictDecisionKind.update) {
              corrections.add(
                MemoryWriterCandidate(
                  content: input.candidate.content,
                  type: input.candidate.type,
                  evidenceKind: MemoryEvidenceKind.explicit,
                  evidence: input.candidate.evidence,
                  validUntil: input.candidate.validUntil,
                  targetMemoryId: target.id,
                ),
              );
            } else {
              supersedes.add(
                MemorySupersedeCandidate(
                  candidate: input.candidate,
                  targetMemoryId: target.id,
                ),
              );
            }
            resolve(input);
          }
      }
    }

    return _ConflictResolution(
      result: MemoryWriterResult(
        memories: List.unmodifiable(memories),
        observations: List.unmodifiable(observations),
        corrections: List.unmodifiable(corrections),
        activity: result.activity,
        forgetRequests: result.forgetRequests,
        unresolvedForgetRequests: result.unresolvedForgetRequests,
        supersedes: List.unmodifiable(supersedes),
      ),
      pending: MemoryPendingUpdate(
        upserts: List.unmodifiable(upserts),
        removeIds: removeIds,
      ),
    );
  }

  /// Local candidate retrieval with the existing tokenizer and database
  /// search. Results are re-read from the pre-request revision set, so a
  /// judgment can only name facts this batch was built against.
  Future<List<MemoryEntry>> _overlappingMemories({
    required String content,
    required MemoryType type,
    required String? assistantId,
    required List<MemoryEntry> expected,
    required bool Function(MemoryEntry) sameScope,
    required DateTime now,
  }) async {
    final tokens = MemoryTokenizer.tokenize(content);
    if (tokens.isEmpty) return const <MemoryEntry>[];
    final found = await chatRepository.searchMemories(
      assistantId: assistantId,
      tokens: [for (final token in tokens) MemoryTokenizer.escapeLike(token)],
      matchAll: false,
      limit: _conflictCandidateLimit,
    );
    final byId = {for (final entry in expected) entry.id: entry};
    final normalized = MemoryEntry.normalizeContent(content);
    final minimumHits = tokens.length >= 4 ? 2 : 1;
    final result = <MemoryEntry>[];
    for (final entry in found) {
      final current = byId[entry.id];
      if (current == null ||
          !sameScope(current) ||
          current.status != MemoryStatus.active ||
          !current.metadata.usableAt(now)) {
        continue;
      }
      final text = MemoryEntry.normalizeContent(current.content);
      if (current.type == type && text == normalized) continue;
      if (tokens.where(text.contains).length < minimumHits) continue;
      result.add(current);
    }
    return result;
  }

  final Map<String, VoidCallback> _consolidationCancels = {};

  /// Cancels only the selected consolidation execution, not other scopes.
  Future<bool> cancelConsolidation(MemoryJob job) async {
    if (job.type != MemoryJobType.consolidate &&
        job.type != MemoryJobType.rebuild) {
      return false;
    }
    _consolidationCancels[job.runId]?.call();
    return repository.adaptive.cancelJob(job, DateTime.now().toUtc());
  }

  Future<bool> retryConsolidation(
    MemoryJob expected, {
    bool allowLargeRebuild = false,
  }) async {
    if (expected.type != MemoryJobType.consolidate &&
        expected.type != MemoryJobType.rebuild) {
      return false;
    }
    final current = (await repository.adaptive.readJobs())
        .where((job) => job.id == expected.id)
        .firstOrNull;
    if (current == null ||
        current.state == MemoryJobState.running ||
        current.state == MemoryJobState.completed ||
        current.runId != expected.runId ||
        current.updatedAt != expected.updatedAt) {
      return false;
    }
    final conversationId = current.conversationId;
    if (conversationId == null) return false;
    final conversation = await chatRepository.getConversation(conversationId);
    final assistantId = conversation?.assistantId;
    if (assistantId == null) return false;
    final assistant = _assistants().getById(assistantId);
    if (assistant == null) return false;
    final scope = MemorySmartAdd.resolveScopeForExtracted(
      policy: assistant.memoryWriteScope,
      scopeAttr: null,
    );
    if (current.scopeKey !=
        (scope == MemoryScope.global ? 'global' : 'assistant:$assistantId')) {
      return false;
    }
    return consolidateScope(
      assistantId: assistantId,
      conversationId: conversationId,
      force: current.type == MemoryJobType.rebuild,
      userInitiated: true,
      allowLargeRebuild: allowLargeRebuild,
    );
  }

  /// Runs one coalesced, persisted consolidation per scope. Full rebuild is
  /// explicitly requested by the caller; ordinary Writer runs use thresholds.
  Future<bool> consolidateScope({
    required String assistantId,
    required String conversationId,
    bool force = false,
    bool correction = false,
    bool allowLargeRebuild = false,
    bool resume = false,
    bool userInitiated = false,
  }) async {
    final manual = force || userInitiated;
    final assistant = _assistants().getById(assistantId);
    final initialPrivacyRevision = repository.privacyRevision.value;
    final settings = _settings();
    if (assistant == null) return _unavailable('assistant_missing');
    if (!assistant.enableMemory) return _unavailable('memory_disabled');
    if (!manual && !assistant.autoOrganizeMemory) {
      return _unavailable('auto_organize_off');
    }
    if (chatService.isTemporaryConversation(conversationId)) {
      return _unavailable('temporary_conversation');
    }
    final providerId = settings.memoryModelProvider;
    final modelId = settings.memoryModelId;
    if (providerId == null || modelId == null) {
      return _unavailable('memory_model_unset');
    }
    final scope = MemorySmartAdd.resolveScopeForExtracted(
      policy: assistant.memoryWriteScope,
      scopeAttr: null,
    );
    final scopeKey = scope == MemoryScope.global
        ? 'global'
        : 'assistant:$assistantId';
    final now = DateTime.now().toUtc();
    final memories = MemoryConsolidator.eligible(
      await repository.readAll(),
      scopeKey,
      now,
    );
    final previous = (await repository.adaptive.readKnowledge())
        .where((snapshot) => snapshot.scopeKey == scopeKey)
        .firstOrNull;
    final due = MemoryConsolidator.isDue(
      memories: memories,
      previous: previous,
      now: now,
      force: manual,
      correction: correction,
    );
    final config = settings.getProviderConfig(providerId);
    if (config.disabledModels.contains(modelId) ||
        (config.models.isNotEmpty &&
            !config.models.contains(modelId) &&
            config.modelOverrides[modelId] == null)) {
      return _unavailable('memory_model_missing');
    }
    final id = 'consolidate:$scopeKey';
    final oldJob = (await repository.adaptive.readJobs())
        .where((job) => job.id == id)
        .firstOrNull;
    if (oldJob?.state == MemoryJobState.running) {
      return _unavailable('job_running');
    }
    if (!due) {
      final baseline = previous?.processedRevisions ?? const <String, int>{};
      final changed =
          memories.any((memory) => baseline[memory.id] != memory.revision) ||
          baseline.keys.any((id) => !memories.any((memory) => memory.id == id));
      if (changed &&
          (oldJob == null || oldJob.state == MemoryJobState.completed)) {
        await repository.adaptive.putJob(
          MemoryJob(
            id: id,
            type: MemoryJobType.consolidate,
            scopeKey: scopeKey,
            sourceRevision: (previous?.sourceRevision ?? 0) + 1,
            conversationId: conversationId,
            createdAt: now,
            updatedAt: now,
          ),
        );
      }
      return _unavailable('not_due');
    }
    if (!manual &&
        !correction &&
        oldJob != null &&
        (oldJob.state == MemoryJobState.blocked ||
            (oldJob.nextAttemptAt?.isAfter(now) ?? false))) {
      return _unavailable('job_backoff');
    }
    lastConsolidateError = null;
    final modelKey = '$providerId::$modelId';
    final oldProgress = oldJob?.checkpoint;
    final approved =
        allowLargeRebuild ||
        (oldProgress?['modelKey'] == modelKey &&
            oldProgress?['largeRebuildApproved'] == true);
    var job = MemoryJob(
      id: id,
      type: force ? MemoryJobType.rebuild : MemoryJobType.consolidate,
      scopeKey: scopeKey,
      sourceRevision: (previous?.sourceRevision ?? 0) + 1,
      conversationId: conversationId,
      createdAt: oldJob?.createdAt ?? now,
      updatedAt: now,
      retryCount:
          (manual && !resume) ||
              correction ||
              oldJob?.state == MemoryJobState.completed
          ? 0
          : oldJob?.retryCount ?? 0,
      state: MemoryJobState.running,
      runId: const Uuid().v4(),
      userInitiated: manual,
      checkpoint: oldProgress?['modelKey'] == modelKey ? oldProgress : null,
    );
    final requestId = const Uuid().v4();
    var cancelled = false;
    bool allowed() {
      final current = _assistants().getById(assistantId);
      return !_disposed &&
          !cancelled &&
          repository.privacyRevision.value == initialPrivacyRevision &&
          current != null &&
          current.enableMemory &&
          (manual || current.autoOrganizeMemory) &&
          current.memoryWriteScope == assistant.memoryWriteScope &&
          _settings().memoryModelProvider == providerId &&
          _settings().memoryModelId == modelId &&
          !chatService.isTemporaryConversation(conversationId);
    }

    // Recheck access while claiming, not only before asynchronous reads.
    if (!await repository.adaptive.claimJob(
      job,
      canCommit: allowed,
      requireExisting: resume,
    )) {
      return false;
    }
    _consolidationCancels[job.runId!] = () {
      cancelled = true;
      MemoryModelScheduler.shared.notifyStateChanged();
      ChatApiService.cancelRequest(requestId);
    };
    void onAccessChanged() {
      MemoryModelScheduler.shared.notifyStateChanged();
      if (!allowed()) ChatApiService.cancelRequest(requestId);
    }

    final assistants = _assistants();
    assistants.addListener(onAccessChanged);
    settings.addListener(onAccessChanged);
    repository.privacyRevision.addListener(onAccessChanged);
    try {
      final saved = await consolidator.run(
        scopeKey: scopeKey,
        canCommit: allowed,
        force: force,
        correction: correction,
        userInitiated: userInitiated,
        allowLargeRebuild: approved,
        checkpoint: job.checkpoint,
        saveCheckpoint: (progress) async {
          if (!allowed()) throw const FormatException('rebuild_source_changed');
          job = job.withCheckpoint({
            ...progress,
            'modelKey': modelKey,
            'largeRebuildApproved': approved,
          }, DateTime.now().toUtc());
          if (!await repository.adaptive.putJob(job, canCommit: allowed)) {
            throw const FormatException('rebuild_source_changed');
          }
        },
        validateEvidence: (evidence) =>
            chatRepository.validateKnowledgeEvidence(
              evidence: evidence,
              assistantId: assistantId,
            ),
        generate: (prompt) => _callMemoryModel(
          manual: manual,
          canCommit: allowed,
          conversationId: conversationId,
          requestId: requestId,
          config: config,
          modelId: modelId,
          prompt: prompt,
          reasoning: settings.memoryModelThinkingEnabled
              ? (assistant.reasoning ?? ReasoningRequest.auto)
              : ReasoningRequest.off,
        ),
      );
      if (!allowed()) job = job.withCheckpoint({}, DateTime.now().toUtc());
      await repository.adaptive.putJob(
        saved
            ? job.transition(MemoryJobState.completed, DateTime.now().toUtc())
            : job.failed(
                DateTime.now().toUtc(),
                allowed()
                    ? 'consolidation_deferred'
                    : 'consolidation_access_revoked',
              ),
      );
      return saved;
    } catch (error) {
      final now = DateTime.now().toUtc();
      final code = error is FormatException ? error.message : null;
      if (!allowed() || code == 'rebuild_source_changed') {
        job = job.withCheckpoint({}, now);
      }
      final terminal =
          code == 'incremental_rebuild_required' ||
          code == 'rebuild_checkpoint' ||
          code == 'rebuild_cursor' ||
          code == 'rebuild_merge_cursor' ||
          code == 'rebuild_candidate_budget' ||
          code == 'rebuild_merge_budget' ||
          code == 'consolidation_batch_required' ||
          code == 'rebuild_confirmation_required' ||
          code == 'rebuild_not_reducing' ||
          code == 'rebuild_round_limit' ||
          code == 'rebuild_source_changed';
      await repository.adaptive.putJob(
        code == 'rebuild_yield'
            ? job.transition(
                MemoryJobState.pending,
                now,
                nextAttemptAt: now.add(const Duration(seconds: 30)),
              )
            : terminal
            ? job.transition(
                MemoryJobState.blocked,
                now,
                errorCode: code as String,
              )
            : job.failed(now, 'consolidation_failed'),
      );
      return false;
    } finally {
      _consolidationCancels.remove(job.runId);
      assistants.removeListener(onAccessChanged);
      settings.removeListener(onAccessChanged);
      repository.privacyRevision.removeListener(onAccessChanged);
    }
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
    List<MemoryEvidence> sourceEvidence = const [],
    bool Function()? canCommit,
    Future<bool> Function()? validateCommit,
  }) async {
    Future<bool> commitAccess() async =>
        (canCommit?.call() ?? true) &&
        (await validateCommit?.call() ?? true) &&
        (canCommit?.call() ?? true);
    void requireCommitAccess() {
      if (canCommit?.call() == false) throw const MemoryCommitRevoked();
    }

    requireCommitAccess();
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
      overrideZh: settings.memoryGatePromptZh,
      overrideEn: settings.memoryGatePromptEn,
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
      if (!await commitAccess()) throw const MemoryCommitRevoked();
      if (!await _advanceIfSourcesValid(
        conversationId,
        windowEnd,
        assistant.id,
        sourceEvidence,
      )) {
        return _failWindow(
          failureKey: failureKey,
          conversationId: conversationId,
          windowEnd: windowEnd,
          assistantId: assistant.id,
          windowSize: window.length,
          gate: gate,
          error: 'legacy_source_changed',
        );
      }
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
      overrideZh: settings.memoryExtractPromptZh,
      overrideEn: settings.memoryExtractPromptEn,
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
      if (!await commitAccess()) throw const MemoryCommitRevoked();
      if (!await _advanceIfSourcesValid(
        conversationId,
        windowEnd,
        assistant.id,
        sourceEvidence,
      )) {
        return _failWindow(
          failureKey: failureKey,
          conversationId: conversationId,
          windowEnd: windowEnd,
          assistantId: assistant.id,
          windowSize: window.length,
          gate: gate,
          error: 'legacy_source_changed',
        );
      }
      _windowFailures.remove(failureKey);
      return MemoryOrganizeResult(
        advanced: true,
        gate: gate,
        extractedCount: 0,
        windowSize: window.length,
      );
    }

    // ── Smart Add ─────────────────────────────────────────────────────────
    final acceptedItems = [
      for (final item in extracted.items)
        if (!MemoryWriter.containsCredential(item.content)) item,
    ];
    if (acceptedItems.isEmpty) {
      _skipRemainingSteps(handle, from: MemoryTraceStepKind.smartAdd);
      if (!await commitAccess()) throw const MemoryCommitRevoked();
      if (!await _advanceIfSourcesValid(
        conversationId,
        windowEnd,
        assistant.id,
        sourceEvidence,
      )) {
        return _failWindow(
          failureKey: failureKey,
          conversationId: conversationId,
          windowEnd: windowEnd,
          assistantId: assistant.id,
          windowSize: window.length,
          gate: gate,
          error: 'legacy_source_changed',
        );
      }
      _windowFailures.remove(failureKey);
      return MemoryOrganizeResult(
        advanced: true,
        gate: gate,
        extractedCount: 0,
        windowSize: window.length,
      );
    }
    final smartItems = <SmartAddItem>[
      for (final item in acceptedItems)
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
            metadata: sourceEvidence.isEmpty
                ? null
                : MemoryMetadata(
                    evidenceKind: MemoryEvidenceKind.explicit,
                    evidence: sourceEvidence,
                  ),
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
      perItemOverrideZh: settings.memorySmartAddPromptZh,
      perItemOverrideEn: settings.memorySmartAddPromptEn,
      batchOverrideZh: settings.memorySmartAddBatchPromptZh,
      batchOverrideEn: settings.memorySmartAddBatchPromptEn,
      traceStep: smartStep,
      canCommit: commitAccess,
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
          canWriteFields: commitAccess,
          overrideZh: settings.memoryProfileDistillPromptZh,
          overrideEn: settings.memoryProfileDistillPromptEn,
          traceStep: distillStep,
        );
        distillStep?.finish(
          status,
          error: status == MemoryTraceStepStatus.failed
              ? 'distill_failed'
              : null,
        );
      } catch (e) {
        // A revoked write must never be converted into a successful window.
        if (e is MemoryCommitRevoked || e is UserProfileAccessRevoked) rethrow;
        debugPrint('MemoryPipeline distiller failed: $e');
        distillStep?.finish(MemoryTraceStepStatus.failed, error: e.toString());
      }
    } else {
      _skipStep(handle, MemoryTraceStepKind.profileDistiller);
    }

    // Smart Add (including degraded) and Distiller failure both advance (§12.8).
    if (!await commitAccess()) throw const MemoryCommitRevoked();
    if (!await _advanceIfSourcesValid(
      conversationId,
      windowEnd,
      assistant.id,
      sourceEvidence,
    )) {
      return _failWindow(
        failureKey: failureKey,
        conversationId: conversationId,
        windowEnd: windowEnd,
        assistantId: assistant.id,
        windowSize: window.length,
        gate: gate,
        error: 'legacy_source_changed',
      );
    }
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
    // A failed request never acknowledges source messages. Keep the counter
    // bounded for diagnostics; reaching the retry limit must not lose history.
    _windowFailures[failureKey] = count.clamp(1, maxWindowFailures);
    return MemoryOrganizeResult(
      advanced: false,
      gate: gate,
      error: error,
      windowSize: windowSize,
    );
  }

  /// Acknowledge the window only when its sources are still unchanged at the
  /// moment of the write; validation and the update share one transaction.
  Future<bool> _advanceIfSourcesValid(
    String conversationId,
    int order,
    String assistantId,
    List<MemoryEvidence> evidence,
  ) async {
    final advanced = await chatRepository.advanceMemoryWatermarkIfSourcesValid(
      conversationId: conversationId,
      assistantId: assistantId,
      evidence: evidence,
      order: order,
    );
    if (!advanced) return false;
    // Keep in-memory Conversation in sync when present.
    final convo = chatService.getConversation(conversationId);
    if (convo != null) {
      convo.lastMemoryExtractedOrder = order;
    }
    try {
      await _memoryV2().reloadCurrentScope();
    } catch (_) {}
    return true;
  }
}
