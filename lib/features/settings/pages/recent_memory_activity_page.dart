import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../../core/models/adaptive_memory.dart';
import '../../../core/providers/assistant_provider.dart';
import '../../../core/providers/memory_provider_v2.dart';
import '../../../core/services/chat/chat_service.dart';
import '../../../l10n/app_localizations.dart';

/// Read-only opening: activity capture and model work are never triggered here.
class RecentMemoryActivityPage extends StatelessWidget {
  const RecentMemoryActivityPage({super.key});

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: Text(AppLocalizations.of(context)!.adaptiveActivityTitle),
    ),
    body: const RecentMemoryActivityContent(),
  );
}

class RecentMemoryActivityContent extends StatefulWidget {
  const RecentMemoryActivityContent({super.key});
  @override
  State<RecentMemoryActivityContent> createState() =>
      _RecentMemoryActivityContentState();
}

class _RecentMemoryActivityContentState
    extends State<RecentMemoryActivityContent> {
  MemoryProviderV2? _memory;
  AssistantProvider? _assistants;
  Future<List<RecentActivity>>? _pending;
  bool _busy = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final memory = context.read<MemoryProviderV2>();
    final assistants = context.read<AssistantProvider>();
    if (identical(memory, _memory) && identical(assistants, _assistants)) {
      return;
    }
    _unlisten();
    _memory = memory;
    _assistants = assistants;
    memory.addListener(_reload);
    memory.repository.privacyRevision.addListener(_reload);
    assistants.addListener(_reload);
    _pending = _load();
  }

  void _unlisten() {
    _memory?.removeListener(_reload);
    _memory?.repository.privacyRevision.removeListener(_reload);
    _assistants?.removeListener(_reload);
  }

  @override
  void dispose() {
    _unlisten();
    super.dispose();
  }

  void _reload() {
    if (mounted) setState(() => _pending = _load());
  }

  Future<List<RecentActivity>> _load() async {
    final memory = _memory!;
    final assistant = _assistants!.currentAssistant;
    if (assistant == null ||
        !assistant.enableMemory ||
        !assistant.allowPastConversationRecall) {
      return [];
    }
    final revision = memory.repository.privacyRevision.value;
    final rows = await memory.chatRepository.readAccessibleActivities(
      assistantId: assistant.id,
      conversationId: '',
      allowSummaries: assistant.generateConversationSummary,
      now: DateTime.now().toUtc(),
      limit: null,
    );
    return revision == memory.repository.privacyRevision.value &&
            identical(assistant, _assistants!.currentAssistant)
        ? rows
        : [];
  }

  void _error() {
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(AppLocalizations.of(context)!.adaptiveKnowledgeError),
        ),
      );
    }
  }

  Future<void> _remove(List<RecentActivity> rows) async {
    if (_busy || rows.isEmpty) return;
    final l10n = AppLocalizations.of(context)!;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(l10n.adaptiveActivityRemove),
        content: Text(l10n.adaptiveActivityRemoveNotice),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: Text(l10n.memoryTraceCancel),
          ),
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: Text(l10n.memoryEntryActionDelete),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() => _busy = true);
    try {
      await _memory!.excludeRecentActivities(
        rows.map((row) => row.conversationId),
      );
    } catch (_) {
      _error();
    } finally {
      if (mounted) {
        setState(() => _busy = false);
        _reload();
      }
    }
  }

  Future<void> _open(RecentActivity row) async {
    try {
      final assistant = _assistants!.currentAssistant;
      if (assistant == null ||
          !assistant.enableMemory ||
          !assistant.allowPastConversationRecall) {
        return;
      }
      final revision = _memory!.repository.privacyRevision.value;
      // Revalidate source availability at the moment of navigation.
      final head = await _memory!.chatRepository.readRecentActivityHead(
        row.conversationId,
        row.assistantId,
      );
      if (head == null ||
          revision != _memory!.repository.privacyRevision.value ||
          !identical(assistant, _assistants!.currentAssistant) ||
          head.messageIds.isEmpty ||
          _assistants!.getById(row.assistantId) == null) {
        _reload();
        return;
      }
      if (!mounted) return;
      final chat = context.read<ChatService>();
      await _assistants!.setCurrentAssistant(row.assistantId);
      if (!mounted) return;
      chat.setCurrentConversation(row.conversationId);
      Navigator.of(context).popUntil((route) => route.isFirst);
    } catch (_) {
      _error();
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final assistant = _assistants?.currentAssistant;
    return FutureBuilder<List<RecentActivity>>(
      future: _pending,
      builder: (context, snapshot) {
        final rows = snapshot.connectionState == ConnectionState.done
            ? snapshot.data ?? <RecentActivity>[]
            : <RecentActivity>[];
        return ListView(
          padding: const EdgeInsets.all(16),
          children: [
            Text(l10n.adaptiveActivityNotice),
            if (assistant != null)
              SwitchListTile(
                title: Text(l10n.adaptiveActivityRecall),
                subtitle: Text(assistant.name),
                value: assistant.allowPastConversationRecall,
                onChanged: _busy
                    ? null
                    : (value) async {
                        try {
                          final current = _assistants!.getById(assistant.id);
                          if (current != null) {
                            await _assistants!.updateAssistant(
                              current.copyWith(
                                allowPastConversationRecall: value,
                              ),
                            );
                          }
                        } catch (_) {
                          _error();
                        }
                      },
              ),
            Row(
              children: [
                IconButton(
                  onPressed: _busy ? null : _reload,
                  tooltip: l10n.adaptiveRefresh,
                  icon: const Icon(Icons.refresh),
                ),
                TextButton(
                  onPressed: _busy || rows.isEmpty ? null : () => _remove(rows),
                  child: Text(l10n.storageSpaceClearButton),
                ),
              ],
            ),
            if (snapshot.connectionState != ConnectionState.done)
              const Center(child: CircularProgressIndicator())
            else if (snapshot.hasError)
              Text(l10n.adaptiveKnowledgeError)
            else if (rows.isEmpty)
              Text(l10n.adaptiveActivityEmpty)
            else
              for (final row in rows)
                ListTile(
                  title: Text(row.topic),
                  subtitle: Text(
                    [
                      if (row.currentTask?.isNotEmpty ?? false)
                        row.currentTask!,
                      ...row.openQuestions,
                      row.updatedAt.toLocal().toString(),
                    ].join('\n'),
                  ),
                  onTap: _busy ? null : () => _open(row),
                  trailing: IconButton(
                    tooltip: l10n.adaptiveActivityRemove,
                    onPressed: _busy ? null : () => _remove([row]),
                    icon: const Icon(Icons.remove_circle_outline),
                  ),
                ),
          ],
        );
      },
    );
  }
}
