import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../../core/models/adaptive_memory.dart';
import '../../../core/providers/memory_provider_v2.dart';
import '../../../desktop/setting/memory_dialogs.dart';
import '../../../icons/lucide_adapter.dart';
import '../../../l10n/app_localizations.dart';
import '../../../shared/widgets/ios_tactile.dart';
import '../../../shared/widgets/ios_tile_button.dart';
import '../../../shared/widgets/section_card.dart';
import '../../../shared/widgets/snackbar.dart';
import '../../../theme/app_font_weights.dart';
import '../../../utils/platform_utils.dart';
import '../widgets/memory_ui.dart';

/// Mobile page showing rolling recent conversation topics used for continuity.
class RecentActivityPage extends StatelessWidget {
  const RecentActivityPage({super.key, this.assistantId});

  final String? assistantId;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final l10n = AppLocalizations.of(context)!;

    return Scaffold(
      backgroundColor: cs.surface,
      appBar: AppBar(
        leading: Tooltip(
          message: l10n.settingsPageBackButton,
          child: IosIconButton(
            icon: Lucide.ArrowLeft,
            color: cs.onSurface,
            size: 22,
            minSize: 44,
            semanticLabel: l10n.settingsPageBackButton,
            onTap: () => Navigator.of(context).maybePop(),
          ),
        ),
        title: Text(l10n.memoryRecentActivityTitle),
      ),
      body: RecentActivityContent(assistantId: assistantId),
    );
  }
}

/// Shared body for [RecentActivityPage] and the desktop dialog.
class RecentActivityContent extends StatefulWidget {
  const RecentActivityContent({super.key, this.assistantId, this.padding});

  final String? assistantId;
  final EdgeInsetsGeometry? padding;

  @override
  State<RecentActivityContent> createState() => _RecentActivityContentState();
}

class _RecentActivityContentState extends State<RecentActivityContent> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      context.read<MemoryProviderV2>().initialize(
        assistantId: widget.assistantId,
        loadAll: widget.assistantId == null,
      );
    });
  }

  Future<void> _dismissOne(RecentActivity item) async {
    final l10n = AppLocalizations.of(context)!;
    final changed = await context
        .read<MemoryProviderV2>()
        .dismissRecentActivity(item.conversationId);
    if (!changed || !mounted) return;
    showAppSnackBar(
      context,
      message: l10n.memoryRecentActivityDismissedToast,
      type: NotificationType.success,
    );
  }

  Future<void> _clearAll() async {
    final l10n = AppLocalizations.of(context)!;
    final bool confirmed;
    if (PlatformUtils.isDesktopTarget) {
      confirmed = await showDesktopMemoryConfirmDialog(
        context,
        title: l10n.memoryRecentActivityClearAllTitle,
        message: l10n.memoryRecentActivityClearAllMessage,
        confirmLabel: l10n.memoryRecentActivityClearAll,
      );
    } else {
      confirmed =
          await showDialog<bool>(
            context: context,
            builder: (ctx) => AlertDialog(
              title: Text(l10n.memoryRecentActivityClearAllTitle),
              content: Text(l10n.memoryRecentActivityClearAllMessage),
              actions: [
                TextButton(
                  onPressed: () => Navigator.of(ctx).pop(false),
                  child: Text(l10n.homePageCancel),
                ),
                TextButton(
                  onPressed: () => Navigator.of(ctx).pop(true),
                  style: TextButton.styleFrom(
                    foregroundColor: Theme.of(ctx).colorScheme.error,
                  ),
                  child: Text(l10n.memoryRecentActivityClearAll),
                ),
              ],
            ),
          ) ==
          true;
    }
    if (!confirmed || !mounted) return;
    await context.read<MemoryProviderV2>().dismissAllRecentActivities(
      assistantId: widget.assistantId,
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    final mp = context.watch<MemoryProviderV2>();
    final items = mp.allRecentActivities
        .where(
          (a) =>
              !a.dismissed &&
              (widget.assistantId == null ||
                  a.assistantId == widget.assistantId),
        )
        .toList(growable: false);

    return ListView(
      padding: widget.padding ?? const EdgeInsets.fromLTRB(16, 12, 16, 24),
      children: [
        MemoryInfoBanner(body: l10n.memoryRecentActivityNotice),
        if (items.isNotEmpty) ...[
          const SizedBox(height: 12),
          Align(
            alignment: Alignment.centerRight,
            child: IosTileButton(
              label: l10n.memoryRecentActivityClearAll,
              icon: Lucide.Trash2,
              fontSize: 12.5,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
              onTap: _clearAll,
            ),
          ),
        ],
        const SizedBox(height: 12),
        if (items.isEmpty)
          SectionCard(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 28),
            child: Column(
              children: [
                Icon(
                  Lucide.History,
                  size: 28,
                  color: cs.onSurface.withValues(alpha: 0.34),
                ),
                const SizedBox(height: 10),
                Text(
                  l10n.memoryRecentActivityEmptyTitle,
                  style: TextStyle(
                    fontSize: 14.5,
                    fontWeight: AppFontWeights.semibold,
                    color: cs.onSurface.withValues(alpha: 0.82),
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  l10n.memoryRecentActivityEmptySubtitle,
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 12.5,
                    height: 1.4,
                    color: cs.onSurface.withValues(alpha: 0.58),
                  ),
                ),
              ],
            ),
          )
        else
          for (final item in items) ...[
            _ActivityCard(
              item: item,
              assistantName: widget.assistantId == null
                  ? resolveAssistantName(context, item.assistantId)
                  : null,
              onDismiss: () => _dismissOne(item),
            ),
            const SizedBox(height: 10),
          ],
      ],
    );
  }
}

class _ActivityCard extends StatelessWidget {
  const _ActivityCard({
    required this.item,
    required this.onDismiss,
    this.assistantName,
  });

  final RecentActivity item;
  final String? assistantName;
  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    final date = memoryEntryDateFormat.format(item.updatedAt.toLocal());

    return SectionCard(
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      item.topic,
                      style: TextStyle(
                        fontSize: 14.5,
                        fontWeight: AppFontWeights.semibold,
                        color: cs.onSurface.withValues(alpha: 0.92),
                      ),
                    ),
                    const SizedBox(height: 4),
                    Wrap(
                      spacing: 6,
                      runSpacing: 4,
                      children: [
                        if (assistantName != null && assistantName!.isNotEmpty)
                          MemoryBadge(label: assistantName!, color: cs.primary),
                        MemoryBadge(
                          label: date,
                          color: cs.onSurface.withValues(alpha: 0.6),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
              Tooltip(
                message: l10n.memoryRecentActivityDismiss,
                child: IosIconButton(
                  icon: Lucide.X,
                  size: 17,
                  minSize: 32,
                  color: cs.onSurface.withValues(alpha: 0.55),
                  semanticLabel: l10n.memoryRecentActivityDismiss,
                  onTap: onDismiss,
                ),
              ),
            ],
          ),
          if ((item.currentTask ?? '').trim().isNotEmpty) ...[
            const SizedBox(height: 8),
            Text(
              item.currentTask!.trim(),
              style: TextStyle(
                fontSize: 13.5,
                height: 1.4,
                color: cs.onSurface.withValues(alpha: 0.84),
              ),
            ),
          ],
          if (item.decisions.isNotEmpty) ...[
            const SizedBox(height: 8),
            for (final decision in item.decisions)
              Padding(
                padding: const EdgeInsets.only(bottom: 2),
                child: Text(
                  '• $decision',
                  style: TextStyle(
                    fontSize: 12.5,
                    height: 1.35,
                    color: cs.onSurface.withValues(alpha: 0.72),
                  ),
                ),
              ),
          ],
          if (item.openQuestions.isNotEmpty) ...[
            const SizedBox(height: 6),
            Text(
              '${l10n.memoryRecentActivityOpenQuestions}: ${item.openQuestions.join(' · ')}',
              style: TextStyle(
                fontSize: 12,
                height: 1.35,
                color: cs.primary.withValues(alpha: 0.88),
              ),
            ),
          ],
        ],
      ),
    );
  }
}
