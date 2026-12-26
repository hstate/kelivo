import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:provider/provider.dart';

import '../../../core/models/adaptive_memory.dart';
import '../../../core/models/memory_entry.dart';
import '../../../core/providers/memory_provider_v2.dart';
import '../../../core/providers/settings_provider.dart';
import '../../../core/services/memory/memory_consolidator.dart';
import '../../../core/services/memory/memory_pipeline.dart';
import '../../../desktop/setting/memory_dialogs.dart';
import '../../../icons/lucide_adapter.dart';
import '../../../l10n/app_localizations.dart';
import '../../../shared/widgets/ios_tactile.dart';
import '../../../shared/widgets/ios_tile_button.dart';
import '../../../shared/widgets/section_card.dart';
import '../../../shared/widgets/snackbar.dart';
import '../../../theme/app_font_weights.dart';
import '../../../utils/platform_utils.dart';
import 'memory_ui.dart';
import 'user_knowledge_cards.dart';

final DateFormat _knowledgeTimeFormat = DateFormat('MM-dd HH:mm');

T? _maybeWatch<T>(BuildContext context) {
  try {
    return Provider.of<T>(context);
  } on ProviderNotFoundException {
    return null;
  }
}

T? _maybeRead<T>(BuildContext context) {
  try {
    return Provider.of<T>(context, listen: false);
  } on ProviderNotFoundException {
    return null;
  }
}

/// Mobile full-screen page displaying synthesized user knowledge for a scope.
class UserKnowledgePage extends StatelessWidget {
  const UserKnowledgePage({
    super.key,
    this.scope = MemoryScope.global,
    this.assistantId,
    this.title,
  });

  final MemoryScope scope;
  final String? assistantId;
  final String? title;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final l10n = AppLocalizations.of(context)!;
    final resolvedTitle =
        title ??
        (scope == MemoryScope.global
            ? l10n.memoryKnowledgeTitle
            : l10n.memoryKnowledgeAssistantTitle);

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
        title: Text(resolvedTitle),
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 28),
        children: [
          UserKnowledgeSection(
            scope: scope,
            assistantId: assistantId,
            embedded: false,
          ),
        ],
      ),
    );
  }
}

/// Living user-knowledge section showing synthesized claims, active context,
/// evidence inspection, and instant reject/correct/delete controls.
class UserKnowledgeSection extends StatefulWidget {
  const UserKnowledgeSection({
    super.key,
    this.scope = MemoryScope.global,
    this.assistantId,
    this.embedded = true,
  });

  final MemoryScope scope;
  final String? assistantId;
  final bool embedded;

  @override
  State<UserKnowledgeSection> createState() => _UserKnowledgeSectionState();
}

class _UserKnowledgeSectionState extends State<UserKnowledgeSection> {
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _maybeRead<MemoryProviderV2>(context)?.initialize(
        assistantId: widget.assistantId,
        loadAll: widget.scope == MemoryScope.global,
      );
    });
  }

  UserKnowledgeSnapshot? _snapshot(MemoryProviderV2 mp) {
    if (widget.scope == MemoryScope.global) return mp.globalKnowledge;
    final id = widget.assistantId ?? '';
    return id.isEmpty ? null : mp.assistantKnowledge(id);
  }

  String _sectionTitle(
    AppLocalizations l10n,
    KnowledgeSectionKey key,
  ) => switch (key) {
    KnowledgeSectionKey.background => l10n.memoryKnowledgeSectionBackground,
    KnowledgeSectionKey.expertise => l10n.memoryKnowledgeSectionExpertise,
    KnowledgeSectionKey.workingStyle => l10n.memoryKnowledgeSectionWorkingStyle,
    KnowledgeSectionKey.communication =>
      l10n.memoryKnowledgeSectionCommunication,
    KnowledgeSectionKey.preferences => l10n.memoryKnowledgeSectionPreferences,
    KnowledgeSectionKey.interestsGoals =>
      l10n.memoryKnowledgeSectionInterestsGoals,
  };

  Future<void> _runConsolidate(ConsolidateMode mode) async {
    if (_busy) return;
    final l10n = AppLocalizations.of(context)!;
    final mp = _maybeRead<MemoryProviderV2>(context);
    if (mp == null) return;
    if (mode == ConsolidateMode.fullRebuild &&
        !(await _confirmRebuild(context))) {
      return;
    }
    if (!mounted) return;
    setState(() => _busy = true);
    try {
      final result = await mp.consolidateKnowledge(
        scope: widget.scope,
        assistantId: widget.assistantId,
        mode: mode,
        force: true,
      );
      if (!mounted || result == null) return;
      switch (result.outcome) {
        case ConsolidateOutcome.updated:
          showAppSnackBar(
            context,
            message: l10n.memoryKnowledgeUpdatedToast,
            type: NotificationType.success,
          );
        case ConsolidateOutcome.noMaterial:
          showAppSnackBar(
            context,
            message: l10n.memoryKnowledgeNoMaterialToast,
            type: NotificationType.warning,
          );
        case ConsolidateOutcome.modelUnset:
          showAppSnackBar(
            context,
            message: l10n.memoryKnowledgeStatusModelUnset,
            type: NotificationType.warning,
          );
        case ConsolidateOutcome.failed:
          final reason = memoryOutcomeLabel(
            l10n,
            result.error ?? 'consolidator_request_failed',
          );
          showAppSnackBar(
            context,
            message: l10n.memoryKnowledgeStatusError(reason),
            type: NotificationType.error,
          );
        case ConsolidateOutcome.skippedCooldown:
        case ConsolidateOutcome.skippedThreshold:
          break;
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<bool> _confirmRebuild(BuildContext context) async {
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    if (PlatformUtils.isDesktopTarget) {
      return showDesktopMemoryConfirmDialog(
        context,
        title: l10n.memoryKnowledgeRebuildConfirmTitle,
        message: l10n.memoryKnowledgeRebuildConfirmMessage,
        confirmLabel: l10n.memoryKnowledgeRebuildConfirmButton,
        confirmColor: cs.primary,
        confirmIcon: Lucide.RotateCcw,
      );
    }
    final res = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(l10n.memoryKnowledgeRebuildConfirmTitle),
        content: Text(l10n.memoryKnowledgeRebuildConfirmMessage),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: Text(l10n.homePageCancel),
          ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text(l10n.memoryKnowledgeRebuildConfirmButton),
          ),
        ],
      ),
    );
    return res == true;
  }

  Future<void> _showEvidence(KnowledgeClaim claim) async {
    final mp = _maybeRead<MemoryProviderV2>(context);
    if (mp == null) return;
    await showKnowledgeEvidenceInspector(context, claim: claim, memoryV2: mp);
  }

  Future<void> _correctClaim(KnowledgeClaim claim) async {
    final l10n = AppLocalizations.of(context)!;
    final mp = _maybeRead<MemoryProviderV2>(context);
    if (mp == null) return;
    final text = await showKnowledgeCorrectionInput(
      context,
      initialValue: claim.text,
    );
    final trimmed = text?.trim() ?? '';
    if (trimmed.isEmpty || !mounted) return;
    await mp.rejectKnowledgeClaim(
      scope: widget.scope,
      assistantId: widget.assistantId,
      claimId: claim.id,
      correctionText: trimmed,
    );
    if (!mounted) return;
    showAppSnackBar(
      context,
      message: l10n.memoryKnowledgeCorrectedToast,
      type: NotificationType.success,
    );
  }

  Future<void> _rejectClaim(KnowledgeClaim claim) async {
    final mp = _maybeRead<MemoryProviderV2>(context);
    if (mp == null) return;
    final l10n = AppLocalizations.of(context)!;
    await mp.rejectKnowledgeClaim(
      scope: widget.scope,
      assistantId: widget.assistantId,
      claimId: claim.id,
    );
    if (!mounted) return;
    showAppSnackBar(
      context,
      message: l10n.memoryKnowledgeRejectedToast,
      type: NotificationType.success,
    );
  }

  Future<void> _deleteClaim(KnowledgeClaim claim) async {
    final mp = _maybeRead<MemoryProviderV2>(context);
    if (mp == null) return;
    final l10n = AppLocalizations.of(context)!;
    await mp.deleteKnowledgeClaim(
      scope: widget.scope,
      assistantId: widget.assistantId,
      claimId: claim.id,
    );
    if (!mounted) return;
    showAppSnackBar(
      context,
      message: l10n.memoryKnowledgeDeletedToast,
      type: NotificationType.success,
    );
  }

  Widget _buildStatus(
    BuildContext context,
    UserKnowledgeSnapshot? snapshot,
    MemoryPipelineService? pipeline,
    SettingsProvider? settings,
  ) {
    final modelUnset =
        settings != null &&
        (settings.memoryModelProvider == null ||
            settings.memoryModelId == null);

    Widget render(MemoryOrganizeStatus status) {
      final l10n = AppLocalizations.of(context)!;
      final cs = Theme.of(context).colorScheme;
      final errorCode = status.pausedError ?? snapshot?.lastError;
      if (_busy || status.isRunning) {
        return KnowledgeStatusPill(
          label: l10n.memoryKnowledgeStatusRunning,
          color: cs.primary,
          icon: Lucide.RefreshCw,
        );
      }
      if (errorCode != null && errorCode.isNotEmpty) {
        final reason = memoryOutcomeLabel(l10n, errorCode);
        return Wrap(
          spacing: 8,
          runSpacing: 6,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            KnowledgeStatusPill(
              label: l10n.memoryKnowledgeStatusError(reason),
              color: cs.error,
              icon: Lucide.CircleAlert,
            ),
            if (pipeline != null)
              IosTileButton(
                label: l10n.memoryKnowledgeActionRetry,
                icon: Lucide.RotateCw,
                fontSize: 12,
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 6,
                ),
                onTap: () => pipeline.retryPendingJobs(),
              ),
          ],
        );
      }
      if (status.pendingCount > 0) {
        return KnowledgeStatusPill(
          label: l10n.memoryKnowledgeStatusPending(status.pendingCount),
          color: cs.tertiary,
          icon: Lucide.FileClock,
        );
      }
      if (modelUnset) {
        return KnowledgeStatusPill(
          label: l10n.memoryKnowledgeStatusModelUnset,
          color: cs.onSurface.withValues(alpha: 0.6),
          icon: Lucide.BadgeInfo,
        );
      }
      if (snapshot != null && snapshot.generatedAt.millisecondsSinceEpoch > 0) {
        final formatted = _knowledgeTimeFormat.format(
          snapshot.generatedAt.toLocal(),
        );
        return KnowledgeStatusPill(
          label: l10n.memoryKnowledgeStatusUpdated(formatted),
          color: cs.onSurface.withValues(alpha: 0.6),
          icon: Lucide.CheckCircle,
        );
      }
      return const SizedBox.shrink();
    }

    if (pipeline == null) return render(const MemoryOrganizeStatus());
    return ValueListenableBuilder<MemoryOrganizeStatus>(
      valueListenable: pipeline.statusNotifier,
      builder: (_, status, _) => render(status),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    final mp = _maybeWatch<MemoryProviderV2>(context);
    if (mp == null) return const SizedBox.shrink();
    final pipeline = _maybeRead<MemoryPipelineService>(context);
    final settings = _maybeWatch<SettingsProvider>(context);
    final snapshot = _snapshot(mp);
    final hasSections = snapshot != null && snapshot.sections.isNotEmpty;
    final hasActive = snapshot != null && snapshot.activeContexts.isNotEmpty;
    final title = widget.scope == MemoryScope.global
        ? l10n.memoryKnowledgeTitle
        : l10n.memoryKnowledgeAssistantTitle;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (widget.embedded)
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 0, 12, 6),
            child: Text(
              title,
              style: TextStyle(
                fontSize: 13,
                fontWeight: AppFontWeights.semibold,
                color: cs.onSurface.withValues(alpha: 0.8),
              ),
            ),
          ),
        SectionCard(
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _buildStatus(context, snapshot, pipeline, settings),
              const SizedBox(height: 8),
              Text(
                l10n.memoryKnowledgeDisclaimer,
                style: TextStyle(
                  fontSize: 12,
                  height: 1.35,
                  color: cs.onSurface.withValues(alpha: 0.58),
                ),
              ),
              const SizedBox(height: 12),
              if (!hasSections && !hasActive)
                EmptyKnowledgeCard(
                  title: l10n.memoryKnowledgeEmptyTitle,
                  subtitle: l10n.memoryKnowledgeEmptySubtitle,
                )
              else ...[
                for (final section in snapshot.sections)
                  if (section.claims.isNotEmpty) ...[
                    Text(
                      _sectionTitle(l10n, section.key),
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: AppFontWeights.semibold,
                        color: cs.onSurface.withValues(alpha: 0.78),
                      ),
                    ),
                    const SizedBox(height: 6),
                    for (final claim in section.claims) ...[
                      KnowledgeClaimTile(
                        claim: claim,
                        onInspect: () => _showEvidence(claim),
                        onCorrect: () => _correctClaim(claim),
                        onReject: () => _rejectClaim(claim),
                        onDelete: () => _deleteClaim(claim),
                      ),
                      const SizedBox(height: 8),
                    ],
                  ],
                if (hasActive) ...[
                  const SizedBox(height: 4),
                  Text(
                    l10n.memoryKnowledgeActiveContextTitle,
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: AppFontWeights.semibold,
                      color: cs.onSurface.withValues(alpha: 0.78),
                    ),
                  ),
                  const SizedBox(height: 6),
                  for (final item in snapshot.activeContexts) ...[
                    ActiveContextTile(item: item),
                    const SizedBox(height: 8),
                  ],
                ],
              ],
              if (mp.consolidator != null) ...[
                const SizedBox(height: 10),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    IosTileButton(
                      label: l10n.memoryKnowledgeActionIncremental,
                      icon: Lucide.RefreshCw,
                      fontSize: 12.5,
                      enabled: !_busy,
                      backgroundColor: cs.primary,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 8,
                      ),
                      onTap: () => _runConsolidate(ConsolidateMode.incremental),
                    ),
                    IosTileButton(
                      label: l10n.memoryKnowledgeActionRebuild,
                      icon: Lucide.RotateCcw,
                      fontSize: 12.5,
                      enabled: !_busy,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 8,
                      ),
                      onTap: () => _runConsolidate(ConsolidateMode.fullRebuild),
                    ),
                  ],
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }
}
