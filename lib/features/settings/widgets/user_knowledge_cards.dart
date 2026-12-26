import 'package:flutter/material.dart';

import '../../../core/models/adaptive_memory.dart';
import '../../../core/models/memory_entry.dart';
import '../../../core/providers/memory_provider_v2.dart';
import '../../../desktop/setting/memory_dialogs.dart';
import '../../../icons/lucide_adapter.dart';
import '../../../l10n/app_localizations.dart';
import '../../../shared/widgets/custom_bottom_sheet.dart';
import '../../../shared/widgets/ios_form_text_field.dart';
import '../../../shared/widgets/ios_tactile.dart';
import '../../../shared/widgets/section_card.dart';
import '../../../theme/app_font_weights.dart';
import '../../../utils/platform_utils.dart';
import 'memory_ui.dart';

/// Shows supporting active memories backing [claim] in a dialog (desktop) or
/// bottom sheet (mobile).
Future<void> showKnowledgeEvidenceInspector(
  BuildContext context, {
  required KnowledgeClaim claim,
  required MemoryProviderV2 memoryV2,
}) async {
  final l10n = AppLocalizations.of(context)!;
  final memories = claim.sourceMemoryIds.isEmpty
      ? const <MemoryEntry>[]
      : await memoryV2.chatRepository.memoriesByIds(claim.sourceMemoryIds);
  if (!context.mounted) return;
  final activeMemories = memories
      .where((m) => m.status == MemoryStatus.active)
      .toList(growable: false);
  final missingCount = (claim.sourceMemoryIds.length - activeMemories.length)
      .clamp(0, claim.sourceMemoryIds.length);

  Widget buildList(ScrollController? controller) {
    final cs = Theme.of(context).colorScheme;
    if (activeMemories.isEmpty) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 16, horizontal: 4),
        child: Text(
          l10n.memoryKnowledgeEvidenceEmpty,
          style: TextStyle(
            fontSize: 13.5,
            color: cs.onSurface.withValues(alpha: 0.65),
          ),
        ),
      );
    }
    return ListView(
      controller: controller,
      shrinkWrap: controller == null,
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 20),
      children: [
        for (final entry in activeMemories) ...[
          SectionCard(
            padding: const EdgeInsets.all(12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Wrap(
                  spacing: 6,
                  runSpacing: 4,
                  children: [
                    MemoryBadge(
                      label: memoryEvidenceLabel(l10n, entry.evidenceKind),
                      color: cs.primary,
                    ),
                    MemoryBadge(
                      label: memoryEntryDateFormat.format(
                        entry.updatedAt.toLocal(),
                      ),
                      color: cs.onSurface.withValues(alpha: 0.6),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Text(
                  entry.content,
                  style: const TextStyle(fontSize: 13.5, height: 1.4),
                ),
              ],
            ),
          ),
          const SizedBox(height: 8),
        ],
        if (missingCount > 0)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text(
              l10n.memoryKnowledgeEvidenceMissingCount(missingCount),
              style: TextStyle(
                fontSize: 12,
                color: cs.onSurface.withValues(alpha: 0.58),
              ),
            ),
          ),
      ],
    );
  }

  if (PlatformUtils.isDesktopTarget) {
    await showDesktopMemoryFormDialog<void>(
      context,
      title: l10n.memoryKnowledgeEvidenceSheetTitle,
      body: buildList(null),
    );
    return;
  }
  await showCustomBottomSheet<void>(
    context: context,
    title: l10n.memoryKnowledgeEvidenceSheetTitle,
    partialHeightFactor: 0.55,
    builder: (_, controller) => buildList(controller),
  );
}

/// Prompts for a corrected statement overriding an AI-synthesized claim.
Future<String?> showKnowledgeCorrectionInput(
  BuildContext context, {
  required String initialValue,
}) {
  final l10n = AppLocalizations.of(context)!;
  if (PlatformUtils.isDesktopTarget) {
    return showDesktopMemoryTextInputDialog(
      context,
      title: l10n.memoryKnowledgeCorrectTitle,
      label: l10n.memoryKnowledgeCorrectLabel,
      hintText: l10n.memoryKnowledgeCorrectHint,
      initialValue: initialValue,
      minLines: 3,
      maxLines: 6,
    );
  }
  return showDialog<String>(
    context: context,
    builder: (ctx) => _CorrectionDialog(
      title: l10n.memoryKnowledgeCorrectTitle,
      label: l10n.memoryKnowledgeCorrectLabel,
      hintText: l10n.memoryKnowledgeCorrectHint,
      initialValue: initialValue,
    ),
  );
}

class KnowledgeStatusPill extends StatelessWidget {
  const KnowledgeStatusPill({
    super.key,
    required this.label,
    required this.color,
    required this.icon,
  });

  final String label;
  final Color color;
  final IconData icon;

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, size: 13.5, color: color),
        const SizedBox(width: 5),
        Flexible(
          child: Text(
            label,
            style: TextStyle(
              fontSize: 12,
              fontWeight: AppFontWeights.medium,
              color: color,
            ),
          ),
        ),
      ],
    );
  }
}

class EmptyKnowledgeCard extends StatelessWidget {
  const EmptyKnowledgeCard({
    super.key,
    required this.title,
    required this.subtitle,
  });

  final String title;
  final String subtitle;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 12),
      child: Column(
        children: [
          Icon(
            Lucide.Brain,
            size: 28,
            color: cs.onSurface.withValues(alpha: 0.32),
          ),
          const SizedBox(height: 8),
          Text(
            title,
            style: TextStyle(
              fontSize: 14,
              fontWeight: AppFontWeights.semibold,
              color: cs.onSurface.withValues(alpha: 0.8),
            ),
          ),
          const SizedBox(height: 4),
          Text(
            subtitle,
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 12.5,
              height: 1.4,
              color: cs.onSurface.withValues(alpha: 0.58),
            ),
          ),
        ],
      ),
    );
  }
}

class KnowledgeClaimTile extends StatelessWidget {
  const KnowledgeClaimTile({
    super.key,
    required this.claim,
    required this.onInspect,
    required this.onCorrect,
    required this.onReject,
    required this.onDelete,
  });

  final KnowledgeClaim claim;
  final VoidCallback onInspect;
  final VoidCallback onCorrect;
  final VoidCallback onReject;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    final isExplicit = claim.evidenceKind == KnowledgeEvidenceKind.explicit;
    return Container(
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: cs.surfaceContainerHighest.withValues(alpha: 0.25),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(claim.text, style: const TextStyle(fontSize: 13.5, height: 1.4)),
          const SizedBox(height: 8),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              MemoryBadge(
                label: isExplicit
                    ? l10n.memoryKnowledgeEvidenceExplicit
                    : l10n.memoryKnowledgeEvidenceObserved,
                color: isExplicit ? cs.primary : cs.secondary,
              ),
              MemoryBadge(
                label: l10n.memoryKnowledgeSourceCount(
                  claim.sourceMemoryIds.length,
                ),
                color: cs.onSurface.withValues(alpha: 0.65),
                onTap: onInspect,
              ),
              Tooltip(
                message: l10n.memoryKnowledgeActionCorrect,
                child: IosIconButton(
                  icon: Lucide.Pencil,
                  size: 15,
                  minSize: 28,
                  color: cs.primary,
                  semanticLabel: l10n.memoryKnowledgeActionCorrect,
                  onTap: onCorrect,
                ),
              ),
              Tooltip(
                message: l10n.memoryKnowledgeActionReject,
                child: IosIconButton(
                  icon: Lucide.Ban,
                  size: 15,
                  minSize: 28,
                  color: cs.tertiary,
                  semanticLabel: l10n.memoryKnowledgeActionReject,
                  onTap: onReject,
                ),
              ),
              Tooltip(
                message: l10n.memoryKnowledgeActionDelete,
                child: IosIconButton(
                  icon: Lucide.Trash2,
                  size: 15,
                  minSize: 28,
                  color: cs.error,
                  semanticLabel: l10n.memoryKnowledgeActionDelete,
                  onTap: onDelete,
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class ActiveContextTile extends StatelessWidget {
  const ActiveContextTile({super.key, required this.item});

  final ActiveContextItem item;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: cs.surfaceContainerHighest.withValues(alpha: 0.25),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            item.topic,
            style: TextStyle(
              fontSize: 13.5,
              fontWeight: AppFontWeights.semibold,
              color: cs.onSurface,
            ),
          ),
          if (item.description.isNotEmpty) ...[
            const SizedBox(height: 4),
            Text(
              item.description,
              style: TextStyle(
                fontSize: 12.5,
                height: 1.35,
                color: cs.onSurface.withValues(alpha: 0.78),
              ),
            ),
          ],
          if ((item.currentState ?? '').isNotEmpty) ...[
            const SizedBox(height: 4),
            Text(
              item.currentState!,
              style: TextStyle(
                fontSize: 12,
                color: cs.primary.withValues(alpha: 0.9),
              ),
            ),
          ],
          if (item.openQuestions.isNotEmpty) ...[
            const SizedBox(height: 4),
            Text(
              '${l10n.memoryRecentActivityOpenQuestions}: ${item.openQuestions.join(' · ')}',
              style: TextStyle(
                fontSize: 12,
                color: cs.onSurface.withValues(alpha: 0.62),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _CorrectionDialog extends StatefulWidget {
  const _CorrectionDialog({
    required this.title,
    required this.label,
    required this.hintText,
    required this.initialValue,
  });

  final String title;
  final String label;
  final String hintText;
  final String initialValue;

  @override
  State<_CorrectionDialog> createState() => _CorrectionDialogState();
}

class _CorrectionDialogState extends State<_CorrectionDialog> {
  late final TextEditingController _controller;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(text: widget.initialValue);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return AlertDialog(
      title: Text(widget.title),
      content: IosFormTextField(
        label: widget.label,
        controller: _controller,
        hintText: widget.hintText,
        inlineLabel: false,
        autofocus: true,
        minLines: 3,
        maxLines: 6,
        textAlign: TextAlign.start,
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(l10n.homePageCancel),
        ),
        TextButton(
          onPressed: () => Navigator.of(context).pop(_controller.text.trim()),
          child: Text(l10n.userProfileSave),
        ),
      ],
    );
  }
}
