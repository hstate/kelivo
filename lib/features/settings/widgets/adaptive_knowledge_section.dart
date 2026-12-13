import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../../core/models/adaptive_memory.dart';
import '../../../core/models/memory_entry.dart';
import '../../../core/providers/assistant_provider.dart';
import '../../../core/providers/memory_provider_v2.dart';
import '../../../core/services/chat/chat_service.dart';
import '../../../core/services/memory/adaptive_memory_repository.dart';
import '../../../l10n/app_localizations.dart';
import '../../../shared/widgets/section_card.dart';

/// Shared by the mobile profile page and desktop profile content. This view
/// never starts a model request or a history rebuild merely by being opened.
class AdaptiveKnowledgeSection extends StatefulWidget {
  const AdaptiveKnowledgeSection({super.key});
  @override
  State<AdaptiveKnowledgeSection> createState() =>
      _AdaptiveKnowledgeSectionState();
}

class _KnowledgeRow {
  const _KnowledgeRow(this.scopeKey, this.claim, this.sources);
  final String scopeKey;
  final KnowledgeClaim claim;
  final List<MemoryEntry> sources;
}

class _AdaptiveKnowledgeSectionState extends State<AdaptiveKnowledgeSection> {
  MemoryProviderV2? _provider;
  Future<List<_KnowledgeRow>>? _pending;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final provider = context.read<MemoryProviderV2>();
    if (identical(provider, _provider)) return;
    _provider?.removeListener(_reload);
    _provider?.repository.privacyRevision.removeListener(_reload);
    _provider = provider;
    provider.addListener(_reload);
    provider.repository.privacyRevision.addListener(_reload);
    _pending = _load(provider);
  }

  @override
  void dispose() {
    _provider?.removeListener(_reload);
    _provider?.repository.privacyRevision.removeListener(_reload);
    super.dispose();
  }

  void _reload() {
    if (mounted && _provider != null) {
      setState(() => _pending = _load(_provider!));
    }
  }

  Future<List<_KnowledgeRow>> _load(MemoryProviderV2 provider) async {
    final revision = provider.repository.privacyRevision.value;
    final memories = await provider.repository.readAll();
    final result = <_KnowledgeRow>[];
    for (final snapshot in await provider.repository.adaptive.readKnowledge()) {
      for (final claim in AdaptiveMemoryRepository.validClaims(
        snapshot,
        memories,
        DateTime.now().toUtc(),
      )) {
        final sources = memories
            .where((entry) => claim.sourceRevisions.containsKey(entry.id))
            .toList();
        var valid = true;
        for (final source in sources.expand(
          (entry) => entry.metadata.evidence,
        )) {
          final conversation = await provider.chatRepository.getConversation(
            source.conversationId,
          );
          final owner = conversation?.assistantId;
          if (owner == null ||
              !await provider.chatRepository.validateKnowledgeEvidence(
                evidence: [source],
                assistantId: owner,
              )) {
            valid = false;
            break;
          }
        }
        if (valid) result.add(_KnowledgeRow(snapshot.scopeKey, claim, sources));
      }
    }
    // A future opened before deletion must never republish the old result.
    return provider.repository.privacyRevision.value == revision ? result : [];
  }

  Future<void> _correct(_KnowledgeRow row) async {
    final value = await showDialog<String>(
      context: context,
      builder: (_) => _KnowledgeEditDialog(initialText: row.claim.text),
    );
    if (value == null || !mounted) return;
    await _mutate(() async {
      final saved = await _provider!.correctKnowledgeClaim(
        scopeKey: row.scopeKey,
        expected: row.claim,
        content: value,
      );
      if (!saved) throw StateError('knowledge_source_changed');
      return saved;
    });
  }

  Future<void> _edit(MemoryEntry source) async {
    final value = await showDialog<String>(
      context: context,
      builder: (_) => _KnowledgeEditDialog(initialText: source.content),
    );
    if (value == null || !mounted) return;
    await _mutate(() async {
      final updated = await _provider!.updateContent(
        source.id,
        value,
        expectedRevision: source.revision,
      );
      if (updated == null) throw StateError('knowledge_source_changed');
      return updated;
    });
  }

  Future<void> _delete(MemoryEntry source, {required bool exclude}) async {
    final l10n = AppLocalizations.of(context)!;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(
          exclude
              ? l10n.adaptiveKnowledgeForget
              : l10n.memoryEntryDeleteConfirmTitle,
        ),
        content: Text(
          exclude
              ? l10n.adaptiveKnowledgeForgetNotice
              : l10n.memoryEntryDeleteConfirmContent,
        ),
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
    await _mutate(
      () => exclude
          ? _provider!.deleteAndExcludeSources([source.id])
          : _provider!.hardDelete(source.id),
    );
  }

  Future<void> _mutate(Future<Object?> Function() action) async {
    try {
      await action();
      _reload();
    } catch (_) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(AppLocalizations.of(context)!.adaptiveKnowledgeError),
        ),
      );
    }
  }

  Future<void> _openEvidence(MemoryEvidence evidence) async {
    final provider = _provider!;
    final revision = provider.repository.privacyRevision.value;
    await _mutate(() async {
      final conversation = await provider.chatRepository.getConversation(
        evidence.conversationId,
      );
      final owner = conversation?.assistantId;
      if (owner == null ||
          !await provider.chatRepository.validateKnowledgeEvidence(
            evidence: [evidence],
            assistantId: owner,
          ) ||
          revision != provider.repository.privacyRevision.value) {
        throw StateError('knowledge_source_changed');
      }
      if (!mounted) return null;
      final assistants = context.read<AssistantProvider>();
      if (assistants.getById(owner) == null) {
        throw StateError('knowledge_source_changed');
      }
      final chat = context.read<ChatService>();
      await assistants.setCurrentAssistant(owner);
      if (!mounted || revision != provider.repository.privacyRevision.value) {
        return null;
      }
      chat.setCurrentConversation(evidence.conversationId);
      Navigator.of(context).popUntil((route) => route.isFirst);
      return null;
    });
  }

  Future<void> _sources(_KnowledgeRow row) async {
    final l10n = AppLocalizations.of(context)!;
    final privacy = _provider!.repository.privacyRevision;
    final openedRevision = privacy.value;
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => ValueListenableBuilder<int>(
        valueListenable: privacy,
        builder: (context, revision, _) => AlertDialog(
          title: Text(l10n.adaptiveKnowledgeSources),
          content: revision != openedRevision
              ? Text(l10n.adaptiveKnowledgeError)
              : SizedBox(
                  width: 520,
                  child: SingleChildScrollView(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        for (final source in row.sources) ...[
                          SelectableText(source.content),
                          Text(
                            '${source.metadata.evidenceKind.name} · ${source.updatedAt.toLocal()}',
                            style: Theme.of(context).textTheme.bodySmall,
                          ),
                          for (final evidence in source.metadata.evidence)
                            TextButton.icon(
                              onPressed: () {
                                Navigator.pop(dialogContext);
                                _openEvidence(evidence);
                              },
                              icon: const Icon(Icons.chat_bubble_outline),
                              label: Text(
                                '${l10n.scheduledTasksOpenChat} · ${evidence.observedAt.toLocal()}',
                              ),
                            ),
                          Wrap(
                            spacing: 8,
                            children: [
                              TextButton(
                                onPressed: () {
                                  Navigator.pop(dialogContext);
                                  _edit(source);
                                },
                                child: Text(l10n.memoryEntryActionEdit),
                              ),
                              TextButton(
                                onPressed: () {
                                  Navigator.pop(dialogContext);
                                  _delete(source, exclude: false);
                                },
                                child: Text(l10n.memoryEntryActionDelete),
                              ),
                              TextButton(
                                onPressed: () {
                                  Navigator.pop(dialogContext);
                                  _delete(source, exclude: true);
                                },
                                child: Text(l10n.adaptiveKnowledgeForget),
                              ),
                            ],
                          ),
                          const Divider(),
                        ],
                      ],
                    ),
                  ),
                ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: Text(l10n.memoryTraceCancel),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return SectionCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  l10n.adaptiveKnowledgeTitle,
                  style: Theme.of(context).textTheme.titleMedium,
                ),
              ),
              IconButton(
                onPressed: _reload,
                tooltip: l10n.adaptiveKnowledgeSources,
                icon: const Icon(Icons.refresh),
              ),
            ],
          ),
          Text(l10n.adaptiveKnowledgeNotice),
          FutureBuilder<List<_KnowledgeRow>>(
            future: _pending,
            builder: (context, snapshot) {
              // Do not retain a previous Future's payload while deletion reloads.
              if (snapshot.connectionState != ConnectionState.done) {
                return const Padding(
                  padding: EdgeInsets.all(12),
                  child: Center(child: CircularProgressIndicator()),
                );
              }
              if (snapshot.hasError) return Text(l10n.adaptiveKnowledgeError);
              final rows = snapshot.data ?? [];
              if (rows.isEmpty) return Text(l10n.adaptiveKnowledgeEmpty);
              return Column(
                children: [
                  for (final row in rows)
                    ListTile(
                      contentPadding: EdgeInsets.zero,
                      title: Text(row.claim.text),
                      subtitle: Text(
                        row.scopeKey == 'global'
                            ? l10n.memoryEntryScopeGlobal
                            : row.scopeKey,
                      ),
                      trailing: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          IconButton(
                            onPressed: () => _correct(row),
                            tooltip: l10n.memoryEntryActionEdit,
                            icon: const Icon(Icons.edit_outlined),
                          ),
                          const Icon(Icons.chevron_right),
                        ],
                      ),
                      onTap: () => _sources(row),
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

class _KnowledgeEditDialog extends StatefulWidget {
  const _KnowledgeEditDialog({required this.initialText});
  final String initialText;
  @override
  State<_KnowledgeEditDialog> createState() => _KnowledgeEditDialogState();
}

class _KnowledgeEditDialogState extends State<_KnowledgeEditDialog> {
  late final TextEditingController _controller = TextEditingController(
    text: widget.initialText,
  );
  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return AlertDialog(
      title: Text(l10n.memoryEntryActionEdit),
      content: SizedBox(
        width: 440,
        child: TextField(
          controller: _controller,
          autofocus: true,
          minLines: 3,
          maxLines: 10,
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(l10n.memoryTraceCancel),
        ),
        TextButton(
          onPressed: () {
            final value = _controller.text.trim();
            if (value.isNotEmpty) Navigator.pop(context, value);
          },
          child: Text(l10n.userProfileSave),
        ),
      ],
    );
  }
}
