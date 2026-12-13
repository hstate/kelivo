import 'dart:async';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../../../core/models/adaptive_memory.dart';
import '../../../core/providers/assistant_provider.dart';
import '../../../core/providers/memory_provider_v2.dart';
import '../../../core/services/chat/chat_service.dart';
import '../../../core/services/memory/memory_pipeline.dart';
import '../../../l10n/app_localizations.dart';
import '../../../shared/widgets/section_card.dart';

/// Opening this section only reads durable task metadata. Model work always
/// requires an explicit action; a full rebuild additionally requires consent.
class AdaptiveMemoryTasksSection extends StatefulWidget {
  const AdaptiveMemoryTasksSection({super.key});
  @override
  State<AdaptiveMemoryTasksSection> createState() =>
      _AdaptiveMemoryTasksSectionState();
}

class _AdaptiveMemoryTasksSectionState
    extends State<AdaptiveMemoryTasksSection> {
  Future<List<MemoryJob>>? _pending;
  Future<List<MemoryForgetIntent>>? _intents;
  Future<List<MemoryPendingFact>>? _facts;
  Timer? _refresh;
  bool _busy = false;
  bool _clearing = false;
  int _userCancellation = 0;

  @override
  void initState() {
    super.initState();
    // Refresh visible progress only; this timer never schedules model work.
    _refresh = Timer.periodic(const Duration(seconds: 5), (_) => _reload());
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _pending ??= _load();
    _intents ??= _loadIntents();
    _facts ??= _loadFacts();
  }

  @override
  void dispose() {
    _refresh?.cancel();
    super.dispose();
  }

  Future<List<MemoryJob>> _load() async {
    final rows = await context
        .read<MemoryProviderV2>()
        .repository
        .adaptive
        .readJobs();
    rows.sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    return rows;
  }

  /// Model-proposed forget requests. Reading them never deletes anything;
  /// only the explicit confirm action below does.
  Future<List<MemoryForgetIntent>> _loadIntents() async {
    final rows = await context
        .read<MemoryProviderV2>()
        .repository
        .adaptive
        .readForgetIntents();
    rows.sort((a, b) => b.createdAt.compareTo(a.createdAt));
    return rows;
  }

  Future<List<MemoryPendingFact>> _loadFacts() async {
    final rows = await context
        .read<MemoryProviderV2>()
        .repository
        .adaptive
        .readPendingFacts();
    rows.sort((a, b) => a.createdAt.compareTo(b.createdAt));
    return rows;
  }

  void _reload() {
    if (mounted) {
      setState(() {
        _pending = _load();
        _intents = _loadIntents();
        _facts = _loadFacts();
      });
    }
  }

  void _message(String message) {
    if (mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(message)));
    }
  }

  Future<bool> _approveRebuild() async {
    final l10n = AppLocalizations.of(context)!;
    return await showDialog<bool>(
          context: context,
          builder: (dialogContext) => AlertDialog(
            title: Text(l10n.adaptiveRebuild),
            content: Text(l10n.adaptiveRebuildNotice),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dialogContext, false),
                child: Text(l10n.memoryTraceCancel),
              ),
              TextButton(
                onPressed: () => Navigator.pop(dialogContext, true),
                child: Text(l10n.adaptiveRebuild),
              ),
            ],
          ),
        ) ??
        false;
  }

  Future<void> _clear() async {
    if (_clearing) return;
    final l10n = AppLocalizations.of(context)!;
    var includeProfile = false;
    final approved = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, update) => AlertDialog(
          title: Text(l10n.adaptiveClearTitle),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(l10n.adaptiveClearNotice),
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(l10n.adaptiveClearProfile),
                value: includeProfile,
                onChanged: (value) =>
                    update(() => includeProfile = value ?? false),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: Text(l10n.memoryTraceCancel),
            ),
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              child: Text(l10n.storageSpaceClearButton),
            ),
          ],
        ),
      ),
    );
    if (approved != true || !mounted) return;
    _userCancellation++;
    setState(() => _clearing = true);
    try {
      final provider = context.read<MemoryProviderV2>();
      await context.read<MemoryPipelineService>().clearAdaptiveMemory(
        includeManualProfile: includeProfile,
      );
      await provider.reloadCurrentScope();
    } catch (_) {
      _message(l10n.adaptiveKnowledgeError);
    } finally {
      if (mounted) {
        setState(() => _clearing = false);
        _reload();
      }
    }
  }

  Future<void> _act(Future<bool> Function() action) async {
    if (_busy || _clearing) return;
    setState(() => _busy = true);
    final l10n = AppLocalizations.of(context)!;
    final pipeline = context.read<MemoryPipelineService>();
    final cancellation = _userCancellation;
    try {
      if (!await action() && cancellation == _userCancellation) {
        final reason = pipeline.lastConsolidateError;
        _message(
          reason == null
              ? l10n.adaptiveTaskUnavailable
              : '${l10n.adaptiveTaskUnavailable}\n[$reason]',
        );
      }
    } catch (_) {
      _message(l10n.adaptiveKnowledgeError);
    } finally {
      if (mounted) {
        setState(() => _busy = false);
        _reload();
      }
    }
  }

  Future<void> _start({required bool full}) async {
    if (_busy || _clearing) return;
    if (full && !await _approveRebuild()) return;
    if (!mounted) return;
    final assistant = context.read<AssistantProvider>().currentAssistant;
    final memory = context.read<MemoryProviderV2>();
    final pipeline = context.read<MemoryPipelineService>();
    final chat = context.read<ChatService>();
    if (assistant == null) return;
    await _act(() async {
      final conversations = await memory.chatRepository
          .getAllConversationSummaries();
      final eligible = conversations
          .where(
            (conversation) =>
                conversation.assistantId == assistant.id &&
                !chat.isTemporaryConversation(conversation.id),
          )
          .toList();
      eligible.sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
      if (eligible.isEmpty) return false;
      final anchor =
          eligible
              .where(
                (conversation) => conversation.id == chat.currentConversationId,
              )
              .firstOrNull ??
          eligible.first;
      return pipeline.consolidateScope(
        assistantId: assistant.id,
        conversationId: anchor.id,
        force: full,
        userInitiated: true,
        allowLargeRebuild: full,
      );
    });
  }

  Future<void> _retry(MemoryJob job) async {
    if (_busy || _clearing) return;
    final full = job.type == MemoryJobType.rebuild;
    if (full && !await _approveRebuild()) return;
    if (!mounted) return;
    final pipeline = context.read<MemoryPipelineService>();
    await _act(() => pipeline.retryConsolidation(job, allowLargeRebuild: full));
  }

  Future<void> _resolve(
    MemoryForgetIntent intent, {
    required bool confirm,
  }) async {
    if (_busy || _clearing) return;
    final l10n = AppLocalizations.of(context)!;
    if (confirm) {
      final approved = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: Text(l10n.adaptiveKnowledgeForget),
          content: Text(l10n.adaptiveKnowledgeForgetNotice),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: Text(l10n.memoryTraceCancel),
            ),
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              child: Text(l10n.adaptiveKnowledgeForget),
            ),
          ],
        ),
      );
      if (approved != true || !mounted) return;
    }
    final memory = context.read<MemoryProviderV2>();
    await _act(() async {
      final resolved = await memory.repository.resolveForgetIntent(
        intent.id,
        confirm: confirm,
      );
      await memory.reloadCurrentScope();
      return resolved;
    });
  }

  String _state(AppLocalizations l10n, MemoryJob job) => switch (job.state) {
    MemoryJobState.pending => l10n.adaptiveTaskPending,
    MemoryJobState.running => l10n.adaptiveTaskRunning,
    MemoryJobState.retryWait => l10n.adaptiveTaskRetryWait,
    MemoryJobState.completed => l10n.adaptiveTaskCompleted,
    MemoryJobState.blocked =>
      job.lastErrorCode == 'user_cancelled'
          ? l10n.adaptiveTaskCancelled
          : l10n.adaptiveTaskBlocked,
  };

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final assistants = context.watch<AssistantProvider>();
    return SectionCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            l10n.adaptiveTasksTitle,
            style: Theme.of(context).textTheme.titleMedium,
          ),
          if (assistants.currentAssistant != null)
            Text(assistants.currentAssistant!.name),
          Wrap(
            spacing: 8,
            children: [
              TextButton(
                onPressed: _busy || _clearing
                    ? null
                    : () => _start(full: false),
                child: Text(l10n.adaptiveOrganize),
              ),
              TextButton(
                onPressed: _busy || _clearing ? null : () => _start(full: true),
                child: Text(l10n.adaptiveRebuild),
              ),
              IconButton(
                onPressed: _reload,
                tooltip: l10n.adaptiveRefresh,
                icon: const Icon(Icons.refresh),
              ),
            ],
          ),
          TextButton(
            onPressed: _clearing ? null : _clear,
            child: Text(l10n.adaptiveClearTitle),
          ),
          FutureBuilder<List<MemoryJob>>(
            future: _pending,
            builder: (context, snapshot) {
              if (snapshot.hasError) return Text(l10n.adaptiveKnowledgeError);
              final jobs = snapshot.data;
              if (jobs == null) return const LinearProgressIndicator();
              if (jobs.isEmpty) return Text(l10n.adaptiveTasksEmpty);
              return Column(
                children: [
                  for (final job in jobs.take(30))
                    Builder(
                      builder: (context) {
                        final controllable =
                            job.type == MemoryJobType.consolidate ||
                            job.type == MemoryJobType.rebuild;
                        final scopeName = job.scopeKey == 'global'
                            ? l10n.memoryEntryScopeGlobal
                            : assistants
                                      .getById(
                                        job.scopeKey.substring(
                                          'assistant:'.length,
                                        ),
                                      )
                                      ?.name ??
                                  l10n.adaptiveTaskUnavailable;
                        final cursor = job.checkpoint?['cursor'];
                        final phase = job.checkpoint?['phase'];
                        return ListTile(
                          contentPadding: EdgeInsets.zero,
                          title: Text(
                            '${job.type == MemoryJobType.rebuild
                                ? l10n.adaptiveRebuild
                                : job.type == MemoryJobType.extract
                                ? l10n.adaptiveTaskExtract
                                : l10n.adaptiveOrganize} · $scopeName',
                          ),
                          subtitle: Text(
                            [
                              _state(l10n, job),
                              if (cursor is int && phase is String)
                                '${phase == 'merge' ? l10n.adaptiveTaskMerge : l10n.adaptiveTaskExtract}: ${l10n.adaptiveTaskProgress} $cursor',
                              if (job.nextAttemptAt != null)
                                job.nextAttemptAt!.toLocal().toString(),
                              if (job.state == MemoryJobState.blocked &&
                                  job.lastErrorCode != 'user_cancelled')
                                job.lastErrorCode == null
                                    ? l10n.adaptiveTaskUnavailable
                                    : '${l10n.adaptiveTaskUnavailable}\n[${job.lastErrorCode}]',
                            ].join('\n'),
                          ),
                          trailing:
                              !controllable ||
                                  job.state == MemoryJobState.completed
                              ? null
                              : job.state == MemoryJobState.running ||
                                    job.state == MemoryJobState.pending ||
                                    job.state == MemoryJobState.retryWait
                              ? IconButton(
                                  tooltip: l10n.memoryTraceCancel,
                                  icon: const Icon(Icons.stop_circle_outlined),
                                  onPressed: () async {
                                    try {
                                      _userCancellation++;
                                      await context
                                          .read<MemoryPipelineService>()
                                          .cancelConsolidation(job);
                                      _reload();
                                    } catch (_) {
                                      _message(l10n.adaptiveKnowledgeError);
                                    }
                                  },
                                )
                              : IconButton(
                                  tooltip: l10n.assistantCopyRetry,
                                  icon: const Icon(Icons.replay),
                                  onPressed: _busy || _clearing
                                      ? null
                                      : () => _retry(job),
                                ),
                        );
                      },
                    ),
                ],
              );
            },
          ),
          FutureBuilder<List<MemoryPendingFact>>(
            future: _facts,
            builder: (context, snapshot) {
              if (snapshot.hasError) return Text(l10n.adaptiveKnowledgeError);
              final facts = snapshot.data ?? const <MemoryPendingFact>[];
              if (facts.isEmpty) return const SizedBox.shrink();
              return Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    l10n.adaptiveTaskPending,
                    style: Theme.of(context).textTheme.titleSmall,
                  ),
                  for (final fact in facts.take(30))
                    ListTile(
                      contentPadding: EdgeInsets.zero,
                      title: Text(fact.content),
                      subtitle: Text(
                        fact.parked
                            ? '${l10n.adaptiveTaskBlocked}\n${l10n.adaptiveTaskUnavailable}'
                            : l10n.adaptiveTaskPending,
                      ),
                      trailing: IconButton(
                        tooltip: l10n.assistantCopyRetry,
                        icon: const Icon(LucideIcons.rotateCcw),
                        onPressed: _busy || _clearing
                            ? null
                            : () {
                                final pipeline = context
                                    .read<MemoryPipelineService>();
                                _act(() => pipeline.retryPendingFact(fact));
                              },
                      ),
                    ),
                ],
              );
            },
          ),
          FutureBuilder<List<MemoryForgetIntent>>(
            future: _intents,
            builder: (context, snapshot) {
              if (snapshot.hasError) return const SizedBox.shrink();
              final intents = snapshot.data;
              if (intents == null || intents.isEmpty) {
                return const SizedBox.shrink();
              }
              return Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    l10n.adaptiveForgetIntentTitle,
                    style: Theme.of(context).textTheme.titleSmall,
                  ),
                  Text(l10n.adaptiveForgetIntentNotice),
                  for (final intent in intents.take(20))
                    ListTile(
                      contentPadding: EdgeInsets.zero,
                      title: Text(intent.content),
                      trailing: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          IconButton(
                            tooltip: l10n.adaptiveForgetIntentDismiss,
                            icon: const Icon(Icons.close),
                            onPressed: _busy || _clearing
                                ? null
                                : () => _resolve(intent, confirm: false),
                          ),
                          IconButton(
                            tooltip: l10n.adaptiveKnowledgeForget,
                            icon: const Icon(Icons.delete_outline),
                            onPressed: _busy || _clearing
                                ? null
                                : () => _resolve(intent, confirm: true),
                          ),
                        ],
                      ),
                    ),
                ],
              );
            },
          ),
        ],
      ),
    );
  }
}
