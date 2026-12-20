import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../../icons/lucide_adapter.dart';

import '../../../core/providers/memory_provider_v2.dart';
import '../../../core/services/memory/legacy_memory_progress.dart';
import '../../../core/services/memory/memory_cognition.dart';
import '../../../core/services/memory/memory_engine.dart';
import '../../../core/services/memory/memory_engine_models.dart';
import '../../../core/services/memory/memory_engine_policy.dart';
import '../../../core/services/memory/memory_relevance.dart';
import '../../../l10n/app_localizations.dart';
import '../../../shared/widgets/snackbar.dart';
import '../../../theme/app_font_weights.dart';
import '../../home/services/memory_pipeline_access.dart';
import '../../settings/widgets/memory_ui.dart';

/// What the isolated engine learned for this assistant, with its origin and
/// available corrections. It stays visible in isolated mode so an empty or
/// unavailable state is distinguishable from a feature that is not mounted.
class IsolatedLearnedMemorySection extends StatefulWidget {
  const IsolatedLearnedMemorySection({
    super.key,
    required this.assistantId,
    required this.memoryModelId,
    required this.memoryEnabled,
    required this.autoLearningEnabled,
    required this.historyEnabled,
  });

  final String assistantId;
  final String? memoryModelId;
  final bool memoryEnabled;
  final bool autoLearningEnabled;
  final bool historyEnabled;

  @override
  State<IsolatedLearnedMemorySection> createState() =>
      _IsolatedLearnedMemorySectionState();
}

class _IsolatedLearnedMemorySectionState
    extends State<IsolatedLearnedMemorySection> {
  MemoryEngineRecall? _recall;
  MemoryWriterProgress? _progress;
  List<MemoryContinuityCandidate> _recent = const [];
  List<MemoryReviewItem> _reviews = const [];
  List<MemoryEngineClaim> _claims = const [];
  String? _claimsCursor;
  bool _loadingMoreClaims = false;
  bool _loading = true;
  bool _unavailable = false;
  bool _working = false;
  bool _rebuilding = false;
  bool _cancelRebuildRequested = false;
  ClaimRebuildProgress? _rebuildProgress;
  MemoryConsolidationDiagnostic? _diagnostic;
  MemorySelectionMeta? _selectionMeta;
  String? _loadingSourcesId;
  int _sourcesSerial = 0;
  int _reloadSerial = 0;

  /// Identifies the rebuild run currently allowed to report progress. Bumping
  /// it (config/assistant change, dispose) cancels the in-flight run without
  /// touching the state it would write.
  int _rebuildSerial = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _reload();
    });
  }

  @override
  void didUpdateWidget(covariant IsolatedLearnedMemorySection oldWidget) {
    super.didUpdateWidget(oldWidget);
    final assistantChanged = oldWidget.assistantId != widget.assistantId;
    final configChanged =
        oldWidget.memoryEnabled != widget.memoryEnabled ||
        oldWidget.autoLearningEnabled != widget.autoLearningEnabled ||
        oldWidget.historyEnabled != widget.historyEnabled ||
        oldWidget.memoryModelId != widget.memoryModelId;
    if (!assistantChanged && !configChanged) return;
    if (assistantChanged) {
      _sourcesSerial++;
      _loadingSourcesId = null;
      _recall = null;
      _progress = null;
      _recent = const [];
      _reviews = const [];
      _claims = const [];
      _claimsCursor = null;
      _loadingMoreClaims = false;
      _diagnostic = null;
      _selectionMeta = null;
      _unavailable = false;
    }
    // Cancel any rebuild started for the previous inputs. Bumping the serial is
    // what the in-flight run observes through `isCancelled` (a flag written and
    // immediately reset here would never be seen), and it also makes that run
    // drop its outcome instead of reporting it on the new assistant/config.
    _rebuildSerial++;
    _rebuilding = false;
    _cancelRebuildRequested = false;
    _working = false;
    _rebuildProgress = null;
    _diagnostic = null;
    _selectionMeta = null;
    _reload();
  }

  @override
  void dispose() {
    _cancelRebuildRequested = true;
    _rebuildSerial++;
    super.dispose();
  }

  MemoryEngine? _engine() {
    final pipeline = readMemoryPipelineSafely(context);
    if (pipeline == null || !pipeline.usesIsolatedWriter) return null;
    return pipeline.memoryEngine;
  }

  /// Refreshes the writer status after the §12 freeze notice stored a
  /// confirmed future-only start: the writer revokes queued work for the
  /// assistant, so the status card must not keep the pre-confirmation counts.
  void _refreshAfterLegacyFreeze() {
    if (!mounted) return;
    _reload();
  }

  Future<void> _reload() async {
    final pipeline = readMemoryPipelineSafely(context);
    final engine = pipeline != null && pipeline.usesIsolatedWriter
        ? pipeline.memoryEngine
        : null;
    final assistantId = widget.assistantId;
    final serial = ++_reloadSerial;
    _loadingMoreClaims = false;
    if (pipeline == null || engine == null) {
      if (mounted) {
        setState(() {
          _recall = null;
          _progress = null;
          _recent = const [];
          _reviews = const [];
          _claims = const [];
          _claimsCursor = null;
          _rebuildProgress = null;
          _diagnostic = null;
          _selectionMeta = null;
          _unavailable = false;
          _loading = false;
        });
      }
      return;
    }
    if (mounted) setState(() => _loading = true);
    try {
      final recall = await engine.recall(
        assistantId: assistantId,
        purpose: MemoryEnginePurpose.toolRead,
        autoLimit: 100,
      );
      MemoryWriterProgress? progress;
      try {
        progress = await pipeline.isolatedWriterProgress(
          assistantId: assistantId,
        );
      } catch (_) {
        progress = null;
      }
      List<MemoryContinuityCandidate> recent;
      try {
        recent = await engine.recentDiscussions(assistantId: assistantId);
      } catch (_) {
        recent = const [];
      }
      List<MemoryReviewItem> reviews;
      try {
        reviews = await engine.pendingReviews(assistantId: assistantId);
      } catch (_) {
        reviews = const [];
      }
      MemoryEngineClaimPage? claimsPage;
      try {
        claimsPage = await engine.claimsPage(assistantId: assistantId);
      } catch (_) {
        claimsPage = null;
      }
      ClaimRebuildProgress? rebuildProgress;
      try {
        rebuildProgress = await pipeline.isolatedClaimRebuildProgress(
          assistantId: assistantId,
        );
      } catch (_) {
        rebuildProgress = null;
      }
      MemoryConsolidationDiagnostic? diagnostic;
      try {
        diagnostic = await pipeline.isolatedConsolidationDiagnostic(
          assistantId: assistantId,
        );
      } catch (_) {
        diagnostic = null;
      }
      MemorySelectionMeta? selectionMeta;
      try {
        selectionMeta = await pipeline.isolatedLastSelectionMeta(
          assistantId: assistantId,
        );
      } catch (_) {
        selectionMeta = null;
      }
      if (!mounted ||
          serial != _reloadSerial ||
          widget.assistantId != assistantId) {
        return;
      }
      final unavailable =
          recall.status == MemoryRecallStatus.denied ||
          recall.status == MemoryRecallStatus.unavailable;
      setState(() {
        _recall = recall;
        _progress = progress;
        _recent = recent;
        _reviews = reviews;
        _claims = claimsPage?.items ?? recall.claims;
        _claimsCursor =
            claimsPage?.nextCursor ??
            (recall.claimsTruncated && recall.claims.isNotEmpty
                ? recall.claims.last.id
                : null);
        _rebuildProgress = rebuildProgress;
        _diagnostic = diagnostic;
        _selectionMeta = selectionMeta;
        _unavailable = unavailable;
        _loading = false;
      });
    } catch (_) {
      if (!mounted ||
          serial != _reloadSerial ||
          widget.assistantId != assistantId) {
        return;
      }
      setState(() {
        _recall = null;
        _progress = null;
        _recent = const [];
        _reviews = const [];
        _claims = const [];
        _claimsCursor = null;
        _loadingMoreClaims = false;
        _rebuildProgress = null;
        _diagnostic = null;
        _selectionMeta = null;
        _unavailable = true;
        _loading = false;
      });
    }
  }

  Future<void> _showSources({
    required String sourceId,
    required bool claim,
    required String memoryText,
  }) async {
    final engine = _engine();
    final l10n = AppLocalizations.of(context)!;
    if (engine == null) {
      _showOutcome(l10n.memoryInsightsUnavailable, type: NotificationType.info);
      return;
    }
    final assistantId = widget.assistantId;
    final serial = ++_sourcesSerial;
    setState(() => _loadingSourcesId = sourceId);
    List<MemoryEngineSourceSnippet> snippets;
    try {
      snippets = claim
          ? await engine.claimSources(
              assistantId: assistantId,
              claimId: sourceId,
            )
          : await engine.factSources(
              assistantId: assistantId,
              factId: sourceId,
            );
    } catch (_) {
      if (!mounted ||
          serial != _sourcesSerial ||
          widget.assistantId != assistantId) {
        return;
      }
      setState(() => _loadingSourcesId = null);
      _showOutcome(
        l10n.memoryInsightsWriteFailed,
        type: NotificationType.error,
      );
      return;
    }
    if (!mounted ||
        serial != _sourcesSerial ||
        widget.assistantId != assistantId) {
      return;
    }
    setState(() => _loadingSourcesId = null);
    await showDialog<void>(
      context: context,
      builder: (_) => _MemorySourcesDialog(
        memoryText: memoryText,
        snippets: snippets,
        formatWhen: _formatWhen,
      ),
    );
  }

  Future<void> _clearAutomatic() async {
    final l10n = AppLocalizations.of(context)!;
    final engine = _engine();
    if (engine == null || _working) return;
    final assistantId = widget.assistantId;
    final result = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(l10n.memoryInsightsClearAutomaticTitle),
        content: Text(l10n.memoryInsightsClearAutomaticConfirm),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(l10n.scheduledTasksCancel),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(
              l10n.memoryInsightsClearAutomatic,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          ),
        ],
      ),
    );
    if (result != true || !mounted || widget.assistantId != assistantId) {
      return;
    }
    setState(() => _working = true);
    try {
      final outcome = await engine.clearAutomatic(assistantId);
      if (!mounted || widget.assistantId != assistantId) return;
      if (outcome.status == MemoryEngineControlStatus.applied) {
        _showOutcome(
          l10n.memoryInsightsClearAutomaticDone(outcome.affected),
          type: NotificationType.success,
        );
        await _finishReload();
      } else if (outcome.status == MemoryEngineControlStatus.denied) {
        _showOutcome(
          l10n.memoryInsightsWriteDenied,
          type: NotificationType.warning,
        );
        setState(() => _working = false);
      } else {
        _showOutcome(
          l10n.memoryInsightsWriteFailed,
          type: NotificationType.error,
        );
        setState(() => _working = false);
      }
    } catch (_) {
      if (!mounted || widget.assistantId != assistantId) return;
      _showOutcome(
        l10n.memoryInsightsWriteFailed,
        type: NotificationType.error,
      );
      if (mounted) setState(() => _working = false);
    }
  }

  Future<void> _rebuildClaims() async {
    final l10n = AppLocalizations.of(context)!;
    final pipeline = readMemoryPipelineSafely(context);
    if (pipeline == null ||
        !pipeline.usesIsolatedWriter ||
        _working ||
        _rebuilding) {
      return;
    }
    if (!widget.memoryEnabled ||
        !widget.autoLearningEnabled ||
        (widget.memoryModelId?.trim() ?? '').isEmpty) {
      _showOutcome(
        l10n.memoryInsightsWriteDenied,
        type: NotificationType.warning,
      );
      return;
    }
    final assistantId = widget.assistantId;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(l10n.memoryInsightsRebuildTitle),
        content: Text(l10n.memoryInsightsRebuildConfirm),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(l10n.scheduledTasksCancel),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(l10n.memoryInsightsRebuildStart),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted || widget.assistantId != assistantId) {
      return;
    }
    final rebuildSerial = ++_rebuildSerial;
    bool isStillCurrent() =>
        mounted &&
        widget.assistantId == assistantId &&
        rebuildSerial == _rebuildSerial;
    setState(() {
      _working = true;
      _rebuilding = true;
      _cancelRebuildRequested = false;
    });
    MemoryConsolidationOutcome outcome;
    try {
      outcome = await pipeline.rebuildIsolatedClaims(
        assistantId: assistantId,
        isCancelled: () => _cancelRebuildRequested || !isStillCurrent(),
        onProgress: (completed, total) {
          if (!isStillCurrent()) return;
          setState(() {
            _rebuildProgress = ClaimRebuildProgress(
              completed: completed,
              total: total,
            );
          });
        },
      );
    } catch (_) {
      outcome = MemoryConsolidationOutcome.failed;
    }
    if (!isStillCurrent()) return;
    MemoryConsolidationDiagnostic? diag;
    try {
      diag = await pipeline.isolatedConsolidationDiagnostic(
        assistantId: assistantId,
      );
    } catch (_) {
      diag = null;
    }
    final message = switch (outcome) {
      MemoryConsolidationOutcome.applied =>
        diag?.errorCode == 'no_new_claims'
            ? l10n.memoryInsightsNoNewClaims
            : l10n.memoryInsightsRebuildDone,
      MemoryConsolidationOutcome.partial => l10n.memoryInsightsPartialDone,
      MemoryConsolidationOutcome.unchanged =>
        diag?.errorCode == 'no_new_changes'
            ? l10n.memoryInsightsConsolidateUnchanged
            : l10n.memoryInsightsNoNewClaims,
      MemoryConsolidationOutcome.noMaterial =>
        l10n.memoryInsightsConsolidateNoMaterial,
      MemoryConsolidationOutcome.stale => l10n.memoryInsightsConsolidateStale,
      MemoryConsolidationOutcome.failed =>
        _diagnosticMessage(l10n, diag) ?? l10n.memoryInsightsRebuildFailed,
      MemoryConsolidationOutcome.denied => l10n.memoryInsightsConsolidateDenied,
      MemoryConsolidationOutcome.cancelled =>
        l10n.memoryInsightsRebuildCancelled,
    };
    final type = switch (outcome) {
      MemoryConsolidationOutcome.applied => NotificationType.success,
      MemoryConsolidationOutcome.partial => NotificationType.info,
      MemoryConsolidationOutcome.failed => NotificationType.error,
      MemoryConsolidationOutcome.stale ||
      MemoryConsolidationOutcome.cancelled => NotificationType.warning,
      _ => NotificationType.info,
    };
    _showOutcome(message, type: type);
    setState(() {
      _rebuilding = false;
      _cancelRebuildRequested = false;
      _working = false;
    });
    await _reload();
  }

  void _requestCancelRebuild() {
    if (!_rebuilding || _cancelRebuildRequested) return;
    setState(() => _cancelRebuildRequested = true);
  }

  String? _diagnosticMessage(
    AppLocalizations l10n,
    MemoryConsolidationDiagnostic? diagnostic,
  ) {
    if (diagnostic == null) return null;
    final code = diagnostic.errorCode;
    return switch (code) {
      'model_call_failed' ||
      'model_timeout' ||
      'model_refused' => l10n.memoryInsightsDiagModel,
      'empty_content' => l10n.memoryInsightsDiagEmpty,
      'truncated_output' => l10n.memoryInsightsDiagTruncated,
      'invalid_response_json' ||
      'invalid_response_envelope' ||
      'response_too_long' => l10n.memoryInsightsDiagFormat,
      'candidates_rejected' => l10n.memoryInsightsDiagEvidence,
      'partial_candidates_rejected' => l10n.memoryInsightsPartialDone,
      'forbidden_text' => l10n.memoryInsightsDiagForbidden,
      'stale_dependencies' => l10n.memoryInsightsConsolidateStale,
      'save_failed' ||
      'commit_failed' ||
      'input_read_failed' => l10n.memoryInsightsDiagSave,
      'permission_denied' => l10n.memoryInsightsConsolidateDenied,
      'no_material' => l10n.memoryInsightsConsolidateNoMaterial,
      'no_new_changes' => l10n.memoryInsightsConsolidateUnchanged,
      'no_new_claims' => l10n.memoryInsightsNoNewClaims,
      'cancelled' => l10n.memoryInsightsRebuildCancelled,
      'applied' || 'batch_saved' => null,
      _ => null,
    };
  }

  Future<void> _organizeNow() async {
    final l10n = AppLocalizations.of(context)!;
    final pipeline = readMemoryPipelineSafely(context);
    if (pipeline == null ||
        !pipeline.usesIsolatedWriter ||
        _working ||
        _rebuilding) {
      return;
    }
    if (!widget.memoryEnabled ||
        !widget.autoLearningEnabled ||
        (widget.memoryModelId?.trim() ?? '').isEmpty) {
      _showOutcome(
        l10n.memoryInsightsConsolidateDenied,
        type: NotificationType.warning,
      );
      return;
    }
    final assistantId = widget.assistantId;
    setState(() => _working = true);
    MemoryConsolidationOutcome outcome;
    try {
      outcome = await pipeline.organizeIsolatedNow(assistantId: assistantId);
    } catch (_) {
      outcome = MemoryConsolidationOutcome.failed;
    }
    if (!mounted || widget.assistantId != assistantId) return;
    MemoryConsolidationDiagnostic? diag;
    try {
      diag = await pipeline.isolatedConsolidationDiagnostic(
        assistantId: assistantId,
      );
    } catch (_) {
      diag = null;
    }
    if (!mounted || widget.assistantId != assistantId) return;
    final message = switch (outcome) {
      MemoryConsolidationOutcome.applied => l10n.memoryInsightsConsolidateDone,
      MemoryConsolidationOutcome.partial => l10n.memoryInsightsPartialDone,
      MemoryConsolidationOutcome.unchanged =>
        diag?.errorCode == 'no_new_changes'
            ? l10n.memoryInsightsConsolidateUnchanged
            : l10n.memoryInsightsNoNewClaims,
      MemoryConsolidationOutcome.noMaterial =>
        l10n.memoryInsightsConsolidateNoMaterial,
      MemoryConsolidationOutcome.stale => l10n.memoryInsightsConsolidateStale,
      MemoryConsolidationOutcome.failed =>
        _diagnosticMessage(l10n, diag) ?? l10n.memoryInsightsConsolidateFailed,
      MemoryConsolidationOutcome.denied => l10n.memoryInsightsConsolidateDenied,
      MemoryConsolidationOutcome.cancelled =>
        l10n.memoryInsightsRebuildCancelled,
    };
    final type = switch (outcome) {
      MemoryConsolidationOutcome.applied => NotificationType.success,
      MemoryConsolidationOutcome.partial => NotificationType.info,
      MemoryConsolidationOutcome.failed => NotificationType.error,
      _ => NotificationType.info,
    };
    _showOutcome(message, type: type);
    setState(() => _working = false);
    await _reload();
  }

  Future<void> _removeRecentDiscussion(MemoryContinuityCandidate item) async {
    final l10n = AppLocalizations.of(context)!;
    final engine = _engine();
    if (engine == null || _working) return;
    final assistantId = widget.assistantId;
    final title = item.title.trim().isEmpty
        ? l10n.memoryInsightsRecentUntitled
        : item.title.trim();
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(l10n.memoryInsightsRecentRemoveTitle),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(title, style: TextStyle(fontWeight: AppFontWeights.semibold)),
            const SizedBox(height: 8),
            Text(l10n.memoryInsightsRecentRemoveConfirm),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(l10n.scheduledTasksCancel),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(l10n.memoryInsightsRecentRemove),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted || widget.assistantId != assistantId) {
      return;
    }
    setState(() => _working = true);
    try {
      final removed = await engine.removeActivity(
        assistantId: assistantId,
        conversationId: item.stream,
      );
      if (!mounted || widget.assistantId != assistantId) return;
      if (removed > 0) {
        _showOutcome(
          l10n.memoryInsightsRecentRemoved,
          type: NotificationType.success,
        );
      } else {
        // Nothing was written: the discussion may already be gone, so say so
        // instead of reporting a removal that never happened.
        _showOutcome(
          l10n.memoryInsightsWriteNotFound,
          type: NotificationType.warning,
        );
      }
      await _finishReload(refreshManual: false);
    } catch (_) {
      if (!mounted || widget.assistantId != assistantId) return;
      _showOutcome(
        l10n.memoryInsightsWriteFailed,
        type: NotificationType.error,
      );
      if (mounted) setState(() => _working = false);
    }
  }

  String _writeResultMessage(
    AppLocalizations l10n,
    MemoryEngineControlResult result, {
    required bool deleting,
  }) {
    switch (result.status) {
      case MemoryEngineControlStatus.applied:
        return deleting ? l10n.memoryInsightsDeleted : l10n.memoryInsightsSaved;
      case MemoryEngineControlStatus.conflict:
        return l10n.memoryInsightsWriteConflict;
      case MemoryEngineControlStatus.denied:
        return l10n.memoryInsightsWriteDenied;
      case MemoryEngineControlStatus.notFound:
        return l10n.memoryInsightsWriteNotFound;
    }
  }

  void _showOutcome(String message, {required NotificationType type}) {
    if (!mounted) return;
    showAppSnackBar(context, message: message, type: type);
  }

  NotificationType _outcomeType(MemoryEngineControlStatus status) {
    switch (status) {
      case MemoryEngineControlStatus.applied:
        return NotificationType.success;
      case MemoryEngineControlStatus.conflict:
      case MemoryEngineControlStatus.notFound:
        return NotificationType.warning;
      case MemoryEngineControlStatus.denied:
        return NotificationType.error;
    }
  }

  Future<void> _loadMoreClaims() async {
    final engine = _engine();
    final cursor = _claimsCursor;
    final assistantId = widget.assistantId;
    if (engine == null || cursor == null || _working || _loadingMoreClaims) {
      return;
    }
    final serial = _reloadSerial;
    setState(() => _loadingMoreClaims = true);
    try {
      final page = await engine.claimsPage(
        assistantId: assistantId,
        cursor: cursor,
      );
      if (!mounted ||
          widget.assistantId != assistantId ||
          serial != _reloadSerial) {
        return;
      }
      final seen = {for (final claim in _claims) claim.id};
      setState(() {
        _claims = [
          ..._claims,
          ...page.items.where((claim) => seen.add(claim.id)),
        ];
        _claimsCursor = page.nextCursor;
        _loadingMoreClaims = false;
      });
    } catch (_) {
      if (mounted &&
          widget.assistantId == assistantId &&
          serial == _reloadSerial) {
        setState(() => _loadingMoreClaims = false);
      }
    }
  }

  Future<void> _finishReload({bool refreshManual = false}) async {
    if (!mounted) return;
    final assistantId = widget.assistantId;
    await _reload();
    if (!mounted || widget.assistantId != assistantId) return;
    if (refreshManual) {
      try {
        await context.read<MemoryProviderV2>().refresh(
          assistantId: assistantId,
        );
      } catch (_) {
        // The list may not have a provider in a focused test harness.
      }
    }
    if (!mounted || widget.assistantId != assistantId) return;
    setState(() => _working = false);
  }

  Future<void> _editFact(MemoryEngineFact fact) async {
    final l10n = AppLocalizations.of(context)!;
    final engine = _engine();
    if (engine == null || _working) return;
    final assistantId = widget.assistantId;
    final replacement = await showDialog<String>(
      context: context,
      builder: (_) => _MemoryTextEditDialog(
        title: l10n.memoryEntryEditTitle,
        initialText: fact.text,
        maxLength: 400,
        impactText: l10n.memoryInsightsEditImpact,
        cancelLabel: l10n.scheduledTasksCancel,
        saveLabel: l10n.scheduledTasksSave,
      ),
    );
    if (replacement == null || replacement.isEmpty) return;
    if (!mounted || widget.assistantId != assistantId) return;
    setState(() => _working = true);
    try {
      final result = await engine.correctAutomatic(
        assistantId: assistantId,
        factId: fact.id,
        expectedRevision: fact.revision,
        replacement: replacement,
      );
      if (!mounted || widget.assistantId != assistantId) return;
      _showOutcome(
        _writeResultMessage(l10n, result, deleting: false),
        type: _outcomeType(result.status),
      );
      if (result.status == MemoryEngineControlStatus.applied ||
          result.status == MemoryEngineControlStatus.conflict ||
          result.status == MemoryEngineControlStatus.notFound) {
        await _finishReload(
          refreshManual: result.status == MemoryEngineControlStatus.applied,
        );
      } else if (mounted) {
        setState(() => _working = false);
      }
    } catch (_) {
      if (!mounted || widget.assistantId != assistantId) return;
      _showOutcome(
        l10n.memoryInsightsWriteFailed,
        type: NotificationType.error,
      );
      if (mounted) setState(() => _working = false);
    }
  }

  Future<void> _editClaim(MemoryEngineClaim claim) async {
    final l10n = AppLocalizations.of(context)!;
    final engine = _engine();
    if (engine == null || _working) return;
    final assistantId = widget.assistantId;
    final statement = await showDialog<String>(
      context: context,
      builder: (_) => _MemoryTextEditDialog(
        title: l10n.memoryEntryEditTitle,
        initialText: claim.statement,
        maxLength: memoryClaimMaxStatementLength,
        impactText: l10n.memoryInsightsEditImpact,
        cancelLabel: l10n.scheduledTasksCancel,
        saveLabel: l10n.scheduledTasksSave,
      ),
    );
    if (statement == null || statement.isEmpty) return;
    if (!mounted || widget.assistantId != assistantId) return;
    setState(() => _working = true);
    try {
      final result = await engine.correctClaim(
        assistantId: assistantId,
        claimId: claim.id,
        expectedRevision: claim.revision,
        statement: statement,
      );
      if (!mounted || widget.assistantId != assistantId) return;
      _showOutcome(
        _writeResultMessage(l10n, result, deleting: false),
        type: _outcomeType(result.status),
      );
      if (result.status == MemoryEngineControlStatus.applied ||
          result.status == MemoryEngineControlStatus.conflict ||
          result.status == MemoryEngineControlStatus.notFound) {
        await _finishReload();
      } else if (mounted) {
        setState(() => _working = false);
      }
    } catch (_) {
      if (!mounted || widget.assistantId != assistantId) return;
      _showOutcome(
        l10n.memoryInsightsWriteFailed,
        type: NotificationType.error,
      );
      if (mounted) setState(() => _working = false);
    }
  }

  Future<bool> _confirmDelete(AppLocalizations l10n) async {
    final result = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(l10n.memoryEntryDeleteConfirmTitle),
        content: Text(l10n.memoryInsightsDeleteImpact),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(l10n.scheduledTasksCancel),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(l10n.memoryEntryActionDelete),
          ),
        ],
      ),
    );
    return result == true;
  }

  Future<void> _deleteFact(MemoryEngineFact fact) async {
    final l10n = AppLocalizations.of(context)!;
    final engine = _engine();
    if (engine == null || _working) return;
    final assistantId = widget.assistantId;
    final confirmed = await _confirmDelete(l10n);
    if (!confirmed || !mounted || widget.assistantId != assistantId) return;
    setState(() => _working = true);
    try {
      final result = await engine.deleteAutomatic(
        assistantId: assistantId,
        factId: fact.id,
        expectedRevision: fact.revision,
      );
      if (!mounted || widget.assistantId != assistantId) return;
      _showOutcome(
        _writeResultMessage(l10n, result, deleting: true),
        type: _outcomeType(result.status),
      );
      if (result.status == MemoryEngineControlStatus.applied ||
          result.status == MemoryEngineControlStatus.conflict ||
          result.status == MemoryEngineControlStatus.notFound) {
        await _finishReload();
      } else if (mounted) {
        setState(() => _working = false);
      }
    } catch (_) {
      if (!mounted || widget.assistantId != assistantId) return;
      _showOutcome(
        l10n.memoryInsightsWriteFailed,
        type: NotificationType.error,
      );
      if (mounted) setState(() => _working = false);
    }
  }

  Future<void> _forgetFactSources(MemoryEngineFact fact) async {
    final l10n = AppLocalizations.of(context)!;
    final engine = _engine();
    if (engine == null || _working || fact.refs.isEmpty) return;
    final assistantId = widget.assistantId;
    final seen = <String>{};
    final targets = <MemoryEngineExclusionTarget>[];
    for (final ref in fact.refs) {
      if (seen.add('${ref.stream}\u0000${ref.messageId}')) {
        targets.add(
          MemoryEngineExclusionTarget(
            stream: ref.stream,
            messageId: ref.messageId,
          ),
        );
      }
    }
    final ticket = await engine.previewForget(
      assistantId: assistantId,
      targets: targets,
    );
    if (!mounted || widget.assistantId != assistantId) return;
    if (!ticket.allowed) {
      _showOutcome(
        l10n.memoryInsightsForgetUnavailable,
        type: NotificationType.warning,
      );
      return;
    }
    final impact = ticket.previewImpact;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        scrollable: true,
        title: Text(l10n.memoryInsightsForgetTitle),
        content: Text(
          l10n.memoryInsightsForgetConfirm(
            impact.factCount,
            impact.removesRuleCount,
            impact.unresolvedTargets.length,
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(l10n.scheduledTasksCancel),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(
              l10n.memoryInsightsForgetButton,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted || widget.assistantId != assistantId) {
      return;
    }
    setState(() => _working = true);
    try {
      final result = await engine.confirmForget(ticket);
      if (!mounted || widget.assistantId != assistantId) return;
      _showOutcome(
        result == null
            ? l10n.memoryInsightsForgetUnavailable
            : l10n.memoryInsightsForgetDone,
        type: result == null
            ? NotificationType.warning
            : NotificationType.success,
      );
      if (result != null) {
        await _finishReload(refreshManual: false);
      } else if (mounted) {
        setState(() => _working = false);
      }
    } catch (_) {
      if (!mounted || widget.assistantId != assistantId) return;
      _showOutcome(
        l10n.memoryInsightsWriteFailed,
        type: NotificationType.error,
      );
      if (mounted) setState(() => _working = false);
    }
  }

  Future<void> _deleteClaim(MemoryEngineClaim claim) async {
    final l10n = AppLocalizations.of(context)!;
    final engine = _engine();
    if (engine == null || _working) return;
    final assistantId = widget.assistantId;
    final confirmed = await _confirmDelete(l10n);
    if (!confirmed || !mounted || widget.assistantId != assistantId) return;
    setState(() => _working = true);
    try {
      final result = await engine.deleteClaim(
        assistantId: assistantId,
        claimId: claim.id,
        expectedRevision: claim.revision,
      );
      if (!mounted || widget.assistantId != assistantId) return;
      _showOutcome(
        _writeResultMessage(l10n, result, deleting: true),
        type: _outcomeType(result.status),
      );
      if (result.status == MemoryEngineControlStatus.applied ||
          result.status == MemoryEngineControlStatus.conflict ||
          result.status == MemoryEngineControlStatus.notFound) {
        await _finishReload();
      } else if (mounted) {
        setState(() => _working = false);
      }
    } catch (_) {
      if (!mounted || widget.assistantId != assistantId) return;
      _showOutcome(
        l10n.memoryInsightsWriteFailed,
        type: NotificationType.error,
      );
      if (mounted) setState(() => _working = false);
    }
  }

  String _factBadge(AppLocalizations l10n, String kind) {
    switch (kind) {
      case 'instruction':
        return l10n.memoryInsightsExplicitSection;
      case 'observation':
        return l10n.memoryInsightsObserveBadge;
      case 'correction':
        return l10n.memoryInsightsCorrectionBadge;
      default:
        return l10n.memoryInsightsFactBadge;
    }
  }

  String _claimTypeLabel(AppLocalizations l10n, MemoryClaimType type) {
    switch (type) {
      case MemoryClaimType.preference:
        return l10n.memoryInsightsClaimPreference;
      case MemoryClaimType.rule:
        return l10n.memoryInsightsClaimRule;
      case MemoryClaimType.background:
        return l10n.memoryInsightsClaimBackground;
      case MemoryClaimType.project:
        return l10n.memoryInsightsClaimProject;
    }
  }

  Widget _factEntry(BuildContext context, MemoryEngineFact fact) {
    final l10n = AppLocalizations.of(context)!;
    final refs = fact.refs;
    final roots = {for (final ref in refs) ref.rootStreamId}.length;
    final details = <String>[
      if (refs.isNotEmpty) l10n.memoryInsightsSourceCount(refs.length),
      if (roots > 0) l10n.memoryInsightsRootCount(roots),
    ];
    return _entry(
      context,
      badge: _factBadge(l10n, fact.kind),
      badgeColor: Theme.of(context).colorScheme.primary,
      text: fact.text.trim(),
      details: details,
      onEdit: () => _editFact(fact),
      onDelete: () => _deleteFact(fact),
      onForget: refs.isEmpty ? null : () => _forgetFactSources(fact),
      onSources: refs.isEmpty
          ? null
          : () => _showSources(
              sourceId: fact.id,
              claim: false,
              memoryText: fact.text.trim(),
            ),
      sourcesLoading: _loadingSourcesId == fact.id,
    );
  }

  Widget _claimEntry(BuildContext context, MemoryEngineClaim claim) {
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    final details = <String>[
      if (claim.when.trim().isNotEmpty)
        l10n.memoryInsightsWhen(claim.when.trim()),
      if (claim.exceptions.isNotEmpty)
        l10n.memoryInsightsExcept(
          claim.exceptions.map((item) => item.trim()).join('; '),
        ),
      if (claim.refs.isNotEmpty) l10n.memoryInsightsRefCount(claim.refs.length),
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _entry(
          context,
          badge: l10n.memoryInsightsClaimBadge,
          badgeColor: cs.tertiary,
          extraBadges: [
            (label: _claimTypeLabel(l10n, claim.type), color: cs.tertiary),
            if (claim.userCorrected)
              (label: l10n.memoryInsightsEditedBadge, color: cs.primary),
          ],
          text: claim.statement.trim(),
          details: details,
          onEdit: () => _editClaim(claim),
          onDelete: () => _deleteClaim(claim),
          onSources: claim.refs.isEmpty
              ? null
              : () => _showSources(
                  sourceId: claim.id,
                  claim: true,
                  memoryText: claim.statement.trim(),
                ),
          sourcesLoading: _loadingSourcesId == claim.id,
        ),
      ],
    );
  }

  Widget _entry(
    BuildContext context, {
    required String badge,
    required Color badgeColor,
    required String text,
    required List<String> details,
    required VoidCallback? onEdit,
    required VoidCallback? onDelete,
    VoidCallback? onForget,
    VoidCallback? onSources,
    bool sourcesLoading = false,
    List<({String label, Color color})> extraBadges = const [],
  }) {
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 10, 8, 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Wrap(
            spacing: 6,
            runSpacing: 4,
            children: [
              MemoryBadge(label: badge, color: badgeColor),
              for (final extra in extraBadges)
                MemoryBadge(label: extra.label, color: extra.color),
            ],
          ),
          const SizedBox(height: 6),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    _ExpandableEntryText(text: text),
                    if (details.isNotEmpty) ...[
                      const SizedBox(height: 4),
                      for (final detail in details)
                        Padding(
                          padding: const EdgeInsets.only(top: 1),
                          child: Text(
                            detail,
                            style: TextStyle(
                              fontSize: 11.5,
                              height: 1.3,
                              color: cs.onSurface.withValues(alpha: 0.58),
                            ),
                          ),
                        ),
                    ],
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 2),
          Align(
            alignment: Alignment.centerRight,
            child: PopupMenuButton<_EntryAction>(
              tooltip: l10n.messageMoreSheetTitle,
              enabled: !_working && !sourcesLoading,
              onSelected: (action) {
                switch (action) {
                  case _EntryAction.sources:
                    onSources?.call();
                  case _EntryAction.edit:
                    onEdit?.call();
                  case _EntryAction.forget:
                    onForget?.call();
                  case _EntryAction.delete:
                    onDelete?.call();
                }
              },
              itemBuilder: (_) => [
                if (onSources != null && widget.historyEnabled)
                  PopupMenuItem(
                    value: _EntryAction.sources,
                    child: Text(l10n.memoryInsightsSourcesButton),
                  ),
                PopupMenuItem(
                  value: _EntryAction.edit,
                  child: Text(l10n.memoryEntryActionEdit),
                ),
                if (onForget != null)
                  PopupMenuItem(
                    value: _EntryAction.forget,
                    child: Text(l10n.memoryInsightsForgetButton),
                  ),
                PopupMenuItem(
                  value: _EntryAction.delete,
                  child: Text(
                    l10n.memoryEntryActionDelete,
                    style: TextStyle(color: cs.error),
                  ),
                ),
              ],
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (sourcesLoading)
                      const SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    else
                      Icon(
                        Lucide.Ellipsis,
                        size: 16,
                        color: cs.onSurface.withValues(alpha: 0.66),
                      ),
                    const SizedBox(width: 3),
                    Text(
                      l10n.memoryEntryActionMore,
                      style: TextStyle(
                        fontSize: 12,
                        color: cs.onSurface.withValues(alpha: 0.68),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _messageCard(BuildContext context, String message) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 6, 12, 8),
      child: Text(
        message,
        style: TextStyle(
          fontSize: 12.5,
          height: 1.45,
          color: cs.onSurface.withValues(alpha: 0.64),
        ),
      ),
    );
  }

  Widget _group(
    BuildContext context,
    String label,
    List<Widget> entries, {
    String? emptyText,
    bool hasMore = false,
    bool initiallyExpanded = true,
  }) {
    if (entries.isEmpty && emptyText == null) return const SizedBox.shrink();
    return _MemoryGroup(
      key: ValueKey(label),
      label: label,
      entries: entries,
      emptyText: emptyText,
      hasMore: hasMore,
      initiallyExpanded: initiallyExpanded,
    );
  }

  Future<void> _dismissReview(MemoryReviewItem item) async {
    final l10n = AppLocalizations.of(context)!;
    final engine = _engine();
    final assistantId = widget.assistantId;
    if (engine == null || _working) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(l10n.memoryInsightsReviewDismissTitle),
        content: Text(l10n.memoryInsightsReviewDismissConfirm),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(l10n.scheduledTasksCancel),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(l10n.memoryInsightsReviewDismiss),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted || widget.assistantId != assistantId) {
      return;
    }
    setState(() => _working = true);
    try {
      final result = await engine.dismissReview(
        assistantId: assistantId,
        reviewId: item.id,
      );
      if (!mounted || widget.assistantId != assistantId) return;
      _showOutcome(
        result.status == MemoryEngineControlStatus.applied
            ? l10n.memoryInsightsReviewDismissed
            : _writeResultMessage(l10n, result, deleting: true),
        type: _outcomeType(result.status),
      );
      if (result.status == MemoryEngineControlStatus.applied ||
          result.status == MemoryEngineControlStatus.notFound) {
        await _finishReload(refreshManual: false);
      } else if (mounted) {
        setState(() => _working = false);
      }
    } catch (_) {
      if (!mounted || widget.assistantId != assistantId) return;
      _showOutcome(
        l10n.memoryInsightsWriteFailed,
        type: NotificationType.error,
      );
      if (mounted) setState(() => _working = false);
    }
  }

  Future<void> _adoptReview(MemoryReviewItem item) async {
    final l10n = AppLocalizations.of(context)!;
    final engine = _engine();
    final assistantId = widget.assistantId;
    if (engine == null || _working || item.kind == 'forget_request') return;
    final edited = await showDialog<String>(
      context: context,
      builder: (_) => _MemoryTextEditDialog(
        title: l10n.memoryEntryCreateTitle,
        initialText: item.statement,
        maxLength: 400,
        impactText: l10n.memoryInsightsReviewAdoptImpact,
        cancelLabel: l10n.scheduledTasksCancel,
        saveLabel: l10n.scheduledTasksSave,
      ),
    );
    if (edited == null || edited.isEmpty) return;
    if (!mounted || widget.assistantId != assistantId) return;
    setState(() => _working = true);
    try {
      final result = await engine.adoptReview(
        assistantId: assistantId,
        reviewId: item.id,
        content: edited,
      );
      if (!mounted || widget.assistantId != assistantId) return;
      _showOutcome(
        _writeResultMessage(l10n, result, deleting: false),
        type: _outcomeType(result.status),
      );
      if (result.status == MemoryEngineControlStatus.applied ||
          result.status == MemoryEngineControlStatus.conflict ||
          result.status == MemoryEngineControlStatus.notFound) {
        await _finishReload(
          refreshManual: result.status == MemoryEngineControlStatus.applied,
        );
      } else if (mounted) {
        setState(() => _working = false);
      }
    } catch (_) {
      if (!mounted || widget.assistantId != assistantId) return;
      _showOutcome(
        l10n.memoryInsightsWriteFailed,
        type: NotificationType.error,
      );
      if (mounted) setState(() => _working = false);
    }
  }

  Future<void> _retryBlockedWriter() async {
    final l10n = AppLocalizations.of(context)!;
    final pipeline = readMemoryPipelineSafely(context);
    if (pipeline == null || !pipeline.usesIsolatedWriter || _working) return;
    final assistantId = widget.assistantId;
    setState(() => _working = true);
    try {
      final count = await pipeline.retryIsolatedWriterTasks(
        assistantId: assistantId,
      );
      if (!mounted || widget.assistantId != assistantId) return;
      _showOutcome(
        count > 0
            ? l10n.memoryInsightsStatusWaiting
            : l10n.memoryInsightsStatusIdle,
        type: count > 0 ? NotificationType.info : NotificationType.warning,
      );
      await _finishReload(refreshManual: false);
    } catch (_) {
      if (!mounted || widget.assistantId != assistantId) return;
      _showOutcome(
        l10n.memoryInsightsWriteFailed,
        type: NotificationType.error,
      );
      if (mounted) setState(() => _working = false);
    }
  }

  Future<void> _skipBlockedWriter() async {
    final l10n = AppLocalizations.of(context)!;
    final pipeline = readMemoryPipelineSafely(context);
    if (pipeline == null || !pipeline.usesIsolatedWriter || _working) return;
    final assistantId = widget.assistantId;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        scrollable: true,
        title: Text(l10n.memoryInsightsStatusBlocked),
        content: Text(l10n.memoryInsightsSkipTaskConfirm),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(l10n.scheduledTasksCancel),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(l10n.scheduledTasksSkip),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted || widget.assistantId != assistantId) {
      return;
    }
    setState(() => _working = true);
    try {
      final count = await pipeline.skipIsolatedWriterTasks(
        assistantId: assistantId,
      );
      if (!mounted || widget.assistantId != assistantId) return;
      _showOutcome(
        count > 0 ? l10n.scheduledTasksSkipped : l10n.memoryInsightsStatusIdle,
        type: count > 0 ? NotificationType.info : NotificationType.warning,
      );
      await _finishReload(refreshManual: false);
    } catch (_) {
      if (!mounted || widget.assistantId != assistantId) return;
      _showOutcome(
        l10n.memoryInsightsWriteFailed,
        type: NotificationType.error,
      );
      if (mounted) setState(() => _working = false);
    }
  }

  String _reviewReason(AppLocalizations l10n, String reason) {
    return switch (reason) {
      'unresolved_target' => l10n.memoryInsightsReviewUnresolved,
      'protected_target' => l10n.memoryInsightsReviewProtected,
      'missing_target' => l10n.memoryInsightsReviewMissing,
      'conflict' => l10n.memoryInsightsReviewConflict,
      _ => l10n.memoryInsightsReviewOther,
    };
  }

  Widget _reviewSection(BuildContext context, AppLocalizations l10n) {
    if (_reviews.isEmpty) return const SizedBox.shrink();
    final cs = Theme.of(context).colorScheme;
    final children = <Widget>[
      Padding(
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 6),
        child: Text(
          l10n.memoryInsightsReviewNotice,
          style: TextStyle(
            fontSize: 11.5,
            height: 1.35,
            color: cs.onSurface.withValues(alpha: 0.62),
          ),
        ),
      ),
    ];
    for (final item in _reviews) {
      children.add(const Divider(height: 1, indent: 12, endIndent: 12));
      children.add(
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 8, 6),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                _reviewReason(l10n, item.reason),
                style: TextStyle(
                  fontSize: 11.5,
                  color: cs.onSurface.withValues(alpha: 0.62),
                ),
              ),
              const SizedBox(height: 3),
              Text(
                item.statement,
                style: TextStyle(
                  fontSize: 13,
                  height: 1.4,
                  color: cs.onSurface.withValues(alpha: 0.86),
                ),
              ),
              Align(
                alignment: Alignment.centerRight,
                child: Wrap(
                  alignment: WrapAlignment.end,
                  spacing: 4,
                  runSpacing: 2,
                  children: [
                    if (item.kind != 'forget_request' &&
                        item.reason != 'protected_target')
                      TextButton(
                        onPressed: _working ? null : () => _adoptReview(item),
                        child: Text(l10n.memoryInsightsReviewAdopt),
                      ),
                    TextButton(
                      onPressed: _working ? null : () => _dismissReview(item),
                      child: Text(l10n.memoryInsightsReviewDismiss),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      );
    }
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(left: 4, bottom: 6),
            child: Text(
              l10n.memoryInsightsReviewTitle,
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: AppFontWeights.semibold,
                color: cs.onSurface.withValues(alpha: 0.68),
              ),
            ),
          ),
          MemorySectionCard(
            padding: const EdgeInsets.symmetric(vertical: 4),
            children: children,
          ),
        ],
      ),
    );
  }

  Widget _recentSection(BuildContext context, AppLocalizations l10n) {
    final cs = Theme.of(context).colorScheme;
    Widget message(String text) => Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      child: Text(
        text,
        style: TextStyle(
          fontSize: 12.5,
          height: 1.4,
          color: cs.onSurface.withValues(alpha: 0.62),
        ),
      ),
    );
    final children = <Widget>[];
    if (!widget.historyEnabled) {
      children.add(message(l10n.memoryInsightsRecentDisabled));
    } else if (_recent.isEmpty) {
      children.add(message(l10n.memoryInsightsRecentEmpty));
    } else {
      for (var i = 0; i < _recent.length; i++) {
        final item = _recent[i];
        final title = item.title.trim().isEmpty
            ? l10n.memoryInsightsRecentUntitled
            : item.title.trim();
        final preview = item.snippets.isNotEmpty
            ? item.snippets.first.trim()
            : (item.summary?.trim() ?? '');
        final at = item.updatedAtMicros > 0
            ? DateTime.fromMicrosecondsSinceEpoch(
                item.updatedAtMicros,
                isUtc: true,
              )
            : null;
        if (i > 0) {
          children.add(const Divider(height: 1, indent: 12, endIndent: 12));
        }
        children.add(
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 8, 4),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: AppFontWeights.semibold,
                          color: cs.onSurface.withValues(alpha: 0.84),
                        ),
                      ),
                    ),
                    if (at != null)
                      Padding(
                        padding: const EdgeInsets.only(left: 8),
                        child: Text(
                          _formatWhen(context, at),
                          style: TextStyle(
                            fontSize: 11,
                            color: cs.onSurface.withValues(alpha: 0.54),
                          ),
                        ),
                      ),
                  ],
                ),
                if (preview.isNotEmpty) ...[
                  const SizedBox(height: 3),
                  Text(
                    preview,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12,
                      height: 1.4,
                      color: cs.onSurface.withValues(alpha: 0.64),
                    ),
                  ),
                ],
                Align(
                  alignment: Alignment.centerRight,
                  child: TextButton(
                    onPressed: _working
                        ? null
                        : () => _removeRecentDiscussion(item),
                    child: Text(l10n.memoryInsightsRecentRemove),
                  ),
                ),
              ],
            ),
          ),
        );
      }
    }
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(left: 4, bottom: 6),
            child: Text(
              l10n.memoryInsightsRecentTitle,
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: AppFontWeights.semibold,
                color: cs.onSurface.withValues(alpha: 0.68),
              ),
            ),
          ),
          MemorySectionCard(
            padding: const EdgeInsets.symmetric(vertical: 4),
            children: children,
          ),
        ],
      ),
    );
  }

  String _statusText(AppLocalizations l10n) {
    if (!widget.memoryEnabled) {
      return l10n.memoryInsightsStatusDisabled;
    }
    if (!widget.autoLearningEnabled) {
      return l10n.memoryInsightsStatusAutoOff;
    }
    final model = widget.memoryModelId?.trim() ?? '';
    if (model.isEmpty) {
      return l10n.memoryOrganizeNeedsModel;
    }
    if (_unavailable) {
      return l10n.memoryInsightsUnavailable;
    }
    final progress = _progress;
    if (progress == null) {
      return _loading
          ? l10n.memoryInsightsStatusLoading
          : l10n.memoryInsightsStatusReadFailed;
    }
    switch (progress.activity) {
      case MemoryWriterActivity.running:
        return l10n.memoryInsightsStatusRunning;
      case MemoryWriterActivity.waiting:
        return l10n.memoryInsightsStatusWaiting;
      case MemoryWriterActivity.blocked:
        return l10n.memoryInsightsStatusBlocked;
      case MemoryWriterActivity.idle:
        return progress.lastCompletedAt == null
            ? l10n.memoryInsightsStatusNotStarted
            : l10n.memoryInsightsStatusIdleDone;
    }
  }

  String _organizedStatusText(AppLocalizations l10n) {
    final diagnostic = _diagnostic;
    if (diagnostic == null) return l10n.memoryInsightsOrganizedNever;
    final code = diagnostic.errorCode;
    if (code == 'applied' || code == 'batch_saved') {
      return l10n.memoryInsightsOrganizedDone;
    }
    if (code == 'no_new_changes' || code == 'no_new_claims') {
      return l10n.memoryInsightsOrganizedNoNew;
    }
    if (code == 'cancelled') {
      return l10n.memoryInsightsRebuildCancelled;
    }
    if (code == 'partial_candidates_rejected') {
      return l10n.memoryInsightsPartialDone;
    }
    if (code == 'no_material') return l10n.memoryInsightsConsolidateNoMaterial;
    if (code == 'permission_denied') {
      return l10n.memoryInsightsConsolidateDenied;
    }
    return l10n.memoryInsightsOrganizedFailed;
  }

  String _formatWhen(BuildContext context, DateTime value) {
    final local = value.toLocal();
    final now = DateTime.now();
    final material = MaterialLocalizations.of(context);
    final time = material.formatTimeOfDay(
      TimeOfDay.fromDateTime(local),
      alwaysUse24HourFormat: MediaQuery.alwaysUse24HourFormatOf(context),
    );
    final sameDay =
        local.year == now.year &&
        local.month == now.month &&
        local.day == now.day;
    return sameDay ? time : '${material.formatShortDate(local)} $time';
  }

  Widget _statusRow(
    BuildContext context, {
    required String label,
    required String value,
    bool emphasize = false,
  }) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 6, 12, 6),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 92,
            child: Text(
              label,
              style: TextStyle(
                fontSize: 12.5,
                color: cs.onSurface.withValues(alpha: 0.62),
              ),
            ),
          ),
          Expanded(
            child: Text(
              value,
              textAlign: TextAlign.end,
              style: TextStyle(
                fontSize: 13,
                height: 1.35,
                fontWeight: emphasize
                    ? AppFontWeights.semibold
                    : AppFontWeights.regular,
                color: cs.onSurface.withValues(alpha: 0.84),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _statusCard(BuildContext context, AppLocalizations l10n) {
    final model = widget.memoryModelId?.trim() ?? '';
    final modelLabel = model.isEmpty ? l10n.memorySettingsModelUnset : model;
    final status = _statusText(l10n);
    final last = _progress?.lastCompletedAt;
    final organizedAt = _progress?.lastOrganizedAt ?? _diagnostic?.at;
    final diagnostic = _diagnostic;
    final diagText = _diagnosticMessage(l10n, diagnostic);
    final batchInfo =
        diagnostic != null &&
            diagnostic.batchTotal > 0 &&
            diagnostic.errorCode != 'applied' &&
            diagnostic.errorCode != 'batch_saved'
        ? l10n.memoryInsightsDiagBatch(
            diagnostic.batchIndex + 1 > diagnostic.batchTotal
                ? diagnostic.batchTotal
                : diagnostic.batchIndex + 1,
            diagnostic.batchTotal,
          )
        : null;
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 2, 12, 8),
      child: MemorySectionCard(
        padding: const EdgeInsets.symmetric(vertical: 4),
        children: [
          _statusRow(
            context,
            label: l10n.memoryInsightsModelLabel,
            value: modelLabel,
            emphasize: model.isNotEmpty,
          ),
          const Divider(height: 1, indent: 12, endIndent: 12),
          _statusRow(
            context,
            label: l10n.memoryInsightsStatusLabel,
            value: status,
          ),
          if (last != null) ...[
            const Divider(height: 1, indent: 12, endIndent: 12),
            _statusRow(
              context,
              label: l10n.memoryInsightsLastCompletedLabel,
              value: _formatWhen(context, last),
            ),
          ],
          const Divider(height: 1, indent: 12, endIndent: 12),
          _statusRow(
            context,
            label: l10n.memoryInsightsOrganizedLabel,
            value: _organizedStatusText(l10n),
          ),
          if (organizedAt != null) ...[
            const Divider(height: 1, indent: 12, endIndent: 12),
            _statusRow(
              context,
              label: l10n.memoryInsightsLastOrganizedLabel,
              value: _formatWhen(context, organizedAt),
            ),
          ],
          if (diagText != null || batchInfo != null) ...[
            const Divider(height: 1, indent: 12, endIndent: 12),
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (diagText != null)
                    Text(
                      diagText,
                      style: TextStyle(
                        fontSize: 12,
                        height: 1.4,
                        color: Theme.of(
                          context,
                        ).colorScheme.error.withValues(alpha: 0.86),
                      ),
                    ),
                  if (batchInfo != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 2),
                      child: Text(
                        batchInfo,
                        style: TextStyle(
                          fontSize: 11.5,
                          color: Theme.of(
                            context,
                          ).colorScheme.onSurface.withValues(alpha: 0.58),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ],
          const Divider(height: 1, indent: 12, endIndent: 12),
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 6),
            child: _selectionSummary(context, l10n),
          ),
        ],
      ),
    );
  }

  Widget _selectionSummary(BuildContext context, AppLocalizations l10n) {
    final cs = Theme.of(context).colorScheme;
    final meta = _selectionMeta;
    final style = TextStyle(
      fontSize: 12,
      height: 1.4,
      color: cs.onSurface.withValues(alpha: 0.7),
    );
    if (meta == null) {
      return Text(l10n.memoryInsightsSelectionNone, style: style);
    }
    final hasBlock =
        meta.itemCount > 0 &&
        (meta.outcome == 'selected' || meta.outcome == 'clarified');
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          l10n.memoryInsightsSelectionTitle,
          style: TextStyle(
            fontSize: 12,
            fontWeight: AppFontWeights.semibold,
            color: cs.onSurface.withValues(alpha: 0.68),
          ),
        ),
        const SizedBox(height: 3),
        Text(
          hasBlock
              ? l10n.memoryInsightsSelectionSummary(
                  meta.instructionCount,
                  meta.factCount,
                  meta.claimCount,
                  meta.usedRecentContinuity ? 1 : 0,
                  meta.coreContextCount,
                )
              : l10n.memoryInsightsSelectionEmpty,
          style: style,
        ),
        if (meta.clarified)
          Text(l10n.memoryInsightsSelectionClarify, style: style),
        if (meta.permissionExcluded || meta.budgetExcluded)
          Text(l10n.memoryInsightsSelectionExcluded, style: style),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    final recall = _recall;
    final facts = recall?.facts ?? const <MemoryEngineFact>[];
    final claims = _claims;
    final explicit = facts
        .where((fact) => fact.kind == 'instruction')
        .map((fact) => _factEntry(context, fact))
        .toList();
    final learned = facts
        .where((fact) => fact.kind != 'instruction')
        .map((fact) => _factEntry(context, fact))
        .toList();
    final claimEntries = claims
        .map((claim) => _claimEntry(context, claim))
        .toList();
    final hasEntries =
        explicit.isNotEmpty || learned.isNotEmpty || claimEntries.isNotEmpty;
    final canMaintain =
        widget.memoryEnabled &&
        widget.autoLearningEnabled &&
        (widget.memoryModelId?.trim() ?? '').isNotEmpty &&
        !_unavailable;
    final Widget body;
    if (_unavailable) {
      body = _messageCard(context, l10n.memoryInsightsUnavailable);
    } else if (_loading && recall == null) {
      body = const Padding(
        padding: EdgeInsets.symmetric(horizontal: 16, vertical: 14),
        child: Center(
          child: SizedBox(
            width: 18,
            height: 18,
            child: CircularProgressIndicator(strokeWidth: 2),
          ),
        ),
      );
    } else {
      body = Padding(
        padding: const EdgeInsets.only(top: 4),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // Synthesized cognition is first and always visible, including its
            // explicit empty/failed state; raw facts no longer bury it.
            _group(
              context,
              l10n.memoryInsightsClaimsSection,
              claimEntries,
              emptyText: l10n.memoryInsightsClaimsEmpty,
              hasMore: _claimsCursor != null,
              initiallyExpanded: true,
            ),
            if (_claimsCursor != null)
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton(
                  onPressed: _working || _loadingMoreClaims
                      ? null
                      : _loadMoreClaims,
                  child: Text(l10n.contextOperationsLoadMore),
                ),
              ),
            _group(
              context,
              l10n.memoryInsightsExplicitSection,
              explicit,
              initiallyExpanded: false,
            ),
            _group(
              context,
              l10n.memoryInsightsLearnedSection,
              learned,
              initiallyExpanded: false,
            ),
            if (!hasEntries) _messageCard(context, l10n.memoryInsightsEmpty),
          ],
        ),
      );
    }
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 6, 16, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.only(top: 1),
                  child: Icon(Lucide.Sparkles, size: 16, color: cs.primary),
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        l10n.memoryInsightsTitle,
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: AppFontWeights.semibold,
                          color: cs.onSurface.withValues(alpha: 0.88),
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        l10n.memoryInsightsSubtitle,
                        style: TextStyle(
                          fontSize: 12,
                          height: 1.35,
                          color: cs.onSurface.withValues(alpha: 0.58),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 4),
                IconButton(
                  tooltip: l10n.contextUsageRefresh,
                  onPressed: (_loading || _working) ? null : _reload,
                  visualDensity: VisualDensity.compact,
                  icon: _loading
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : Icon(
                          Lucide.RefreshCw,
                          size: 16,
                          color: cs.onSurface.withValues(alpha: 0.68),
                        ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 4),
          if (_working && !_rebuilding)
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 4, 12, 4),
              child: LinearProgressIndicator(minHeight: 2),
            ),
          if (_rebuilding)
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 6, 12, 2),
              child: Text(
                _cancelRebuildRequested
                    ? l10n.memoryInsightsRebuildCancelling
                    : (_rebuildProgress != null && _rebuildProgress!.total > 0)
                    ? l10n.memoryInsightsRebuildProgress(
                        _rebuildProgress!.completed,
                        _rebuildProgress!.total,
                      )
                    : l10n.memoryInsightsRebuildPreparing,
                style: TextStyle(
                  fontSize: 11.5,
                  height: 1.35,
                  color: cs.onSurface.withValues(alpha: 0.62),
                ),
              ),
            )
          else if (!_loading &&
              _rebuildProgress != null &&
              _rebuildProgress!.inProgress)
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 6, 12, 0),
              child: Text(
                l10n.memoryInsightsRebuildResume(
                  _rebuildProgress!.completed,
                  _rebuildProgress!.total,
                ),
                style: TextStyle(
                  fontSize: 11.5,
                  height: 1.35,
                  color: cs.onSurface.withValues(alpha: 0.62),
                ),
              ),
            ),
          const SizedBox(height: 4),
          body,
          const SizedBox(height: 4),
          if (!_loading) _recentSection(context, l10n),
          if (!_loading) _reviewSection(context, l10n),
          if (!_loading) _statusCard(context, l10n),
          IsolatedLegacyFreezeNotice(
            assistantId: widget.assistantId,
            reloadToken: _reloadSerial,
            onChanged: _refreshAfterLegacyFreeze,
          ),
          if (!_loading && !_rebuilding && (_progress?.blocked ?? 0) > 0)
            Padding(
              padding: const EdgeInsets.fromLTRB(4, 2, 4, 2),
              child: Align(
                alignment: Alignment.centerRight,
                child: Wrap(
                  alignment: WrapAlignment.end,
                  spacing: 4,
                  runSpacing: 2,
                  children: [
                    TextButton.icon(
                      onPressed: _working ? null : _retryBlockedWriter,
                      icon: const Icon(Lucide.RefreshCw, size: 15),
                      label: Text(l10n.retry),
                    ),
                    TextButton.icon(
                      onPressed: _working ? null : _skipBlockedWriter,
                      icon: const Icon(Lucide.CircleStop, size: 15),
                      label: Text(l10n.scheduledTasksSkip),
                    ),
                  ],
                ),
              ),
            ),
          if (_rebuilding)
            Padding(
              padding: const EdgeInsets.fromLTRB(4, 2, 4, 4),
              child: Align(
                alignment: Alignment.centerRight,
                child: TextButton.icon(
                  onPressed: _cancelRebuildRequested
                      ? null
                      : _requestCancelRebuild,
                  icon: const Icon(Lucide.CircleStop, size: 15),
                  label: Text(
                    _cancelRebuildRequested
                        ? l10n.memoryInsightsRebuildCancelling
                        : l10n.memoryInsightsRebuildCancel,
                  ),
                ),
              ),
            )
          else if (canMaintain)
            Padding(
              padding: const EdgeInsets.fromLTRB(4, 2, 4, 4),
              child: Align(
                alignment: Alignment.centerRight,
                child: Wrap(
                  alignment: WrapAlignment.end,
                  spacing: 4,
                  runSpacing: 2,
                  children: [
                    TextButton.icon(
                      onPressed: _working ? null : _organizeNow,
                      icon: const Icon(Lucide.Sparkles, size: 15),
                      label: Text(l10n.memoryInsightsOrganizeNow),
                    ),
                    TextButton.icon(
                      onPressed: _working ? null : _rebuildClaims,
                      icon: const Icon(Lucide.RotateCcw, size: 15),
                      label: Text(l10n.memoryInsightsRebuildButton),
                    ),
                  ],
                ),
              ),
            ),
          if (!_loading && hasEntries && !_unavailable) ...[
            const SizedBox(height: 4),
            MemorySectionCard(
              padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
              children: [
                Text(
                  l10n.memoryInsightsAdvanced,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: AppFontWeights.semibold,
                    color: cs.onSurface.withValues(alpha: 0.62),
                  ),
                ),
                const SizedBox(height: 4),
                Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton.icon(
                    onPressed: _working ? null : _clearAutomatic,
                    icon: const Icon(Lucide.Trash2, size: 15),
                    label: Text(l10n.memoryInsightsClearAutomatic),
                    style: TextButton.styleFrom(foregroundColor: cs.error),
                  ),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

/// Durable §12 legacy-freeze notice for one assistant.
///
/// While the isolated writer reports [MemoryWriterProgress.legacyFrozen], the
/// assistant's earlier memory progress has no safe mapping to the v2 source
/// cursors, so no automatic task may be created, prepared or committed. This
/// notice states what is paused and what stays untouched, and it offers the
/// only action that can clear the freeze: a confirmed future-only start. It
/// never confirms by itself, it is invisible when the isolated writer is not
/// active or the assistant is missing, and it disappears as soon as the writer
/// stops reporting a frozen progress or the durable gate already records the
/// confirmed future-only boundary.
class IsolatedLegacyFreezeNotice extends StatefulWidget {
  const IsolatedLegacyFreezeNotice({
    super.key,
    required this.assistantId,
    this.reloadToken = 0,
    this.onChanged,
  });

  final String assistantId;

  /// Bumped by the owner whenever it refreshes the writer status, so the
  /// notice reloads the durable progress and gate together with it.
  final int reloadToken;

  /// Called after the writer accepted a future-only confirmation, so the owner
  /// can refresh its own status view.
  final VoidCallback? onChanged;

  @override
  State<IsolatedLegacyFreezeNotice> createState() =>
      _IsolatedLegacyFreezeNoticeState();
}

class _IsolatedLegacyFreezeNoticeState
    extends State<IsolatedLegacyFreezeNotice> {
  MemoryWriterProgress? _progress;
  LegacyMemoryGate? _gate;
  bool _working = false;
  int _loadSerial = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _load();
    });
  }

  @override
  void didUpdateWidget(covariant IsolatedLegacyFreezeNotice oldWidget) {
    super.didUpdateWidget(oldWidget);
    final assistantChanged = oldWidget.assistantId != widget.assistantId;
    if (!assistantChanged && oldWidget.reloadToken == widget.reloadToken) {
      return;
    }
    if (assistantChanged) {
      // Drop the previous assistant's view and any answer still in flight: its
      // gate describes another assistant, and a confirmation still being
      // awaited must not keep the new one's action disabled or report for it.
      _loadSerial++;
      _progress = null;
      _gate = null;
      _working = false;
    }
    _load();
  }

  /// Reads the durable writer progress, plus the read-only gate when the
  /// writer is frozen. A failed read leaves the notice hidden instead of
  /// claiming a state the writer never reported.
  Future<void> _load() async {
    final pipeline = readMemoryPipelineSafely(context);
    final assistantId = widget.assistantId;
    final serial = ++_loadSerial;
    if (pipeline == null ||
        !pipeline.usesIsolatedWriter ||
        assistantId.trim().isEmpty) {
      if (!mounted || serial != _loadSerial) return;
      if (_progress == null && _gate == null) return;
      setState(() {
        _progress = null;
        _gate = null;
      });
      return;
    }
    MemoryWriterProgress? progress;
    try {
      progress = await pipeline.isolatedWriterProgress(
        assistantId: assistantId,
      );
    } catch (_) {
      progress = null;
    }
    LegacyMemoryGate? gate;
    if (progress != null && progress.legacyFrozen) {
      try {
        gate = await pipeline.isolatedLegacyMemoryGate(
          assistantId: assistantId,
        );
      } catch (_) {
        gate = null;
      }
    }
    if (!mounted ||
        serial != _loadSerial ||
        widget.assistantId != assistantId) {
      return;
    }
    setState(() {
      _progress = progress;
      _gate = gate;
    });
  }

  /// The freeze notice is shown only for a writer-reported freeze of a real
  /// assistant that has not already confirmed a future-only start.
  bool get _frozen {
    if (widget.assistantId.trim().isEmpty) return false;
    final progress = _progress;
    if (progress == null || !progress.legacyFrozen) return false;
    // A durable future-only gate hides the notice even if a stale progress
    // snapshot still reports frozen: the user already made this choice.
    return !(_gate?.isFutureOnly ?? false);
  }

  void _showOutcome(String message, {required NotificationType type}) {
    if (!mounted) return;
    showAppSnackBar(context, message: message, type: type);
  }

  /// EXPLICIT USER ACTION ONLY: records a future-only start for a §12
  /// legacy-frozen assistant. The dialog states the consequences first and the
  /// writer is asked only after the user confirmed; nothing here confirms
  /// from a load, a refresh, a timer or any other automatic path.
  Future<void> _confirmFutureOnly() async {
    final l10n = AppLocalizations.of(context)!;
    final pipeline = readMemoryPipelineSafely(context);
    if (pipeline == null || !pipeline.usesIsolatedWriter || _working) return;
    final assistantId = widget.assistantId;
    if (assistantId.trim().isEmpty) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        scrollable: true,
        title: Text(l10n.memoryInsightsLegacyFreezeTitle),
        content: Text(l10n.memoryInsightsLegacyFreezeConfirm),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(l10n.scheduledTasksCancel),
          ),
          TextButton(
            key: const ValueKey('memory-insights-legacy-freeze-confirm'),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(l10n.memoryInsightsLegacyFreezeAction),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted || widget.assistantId != assistantId) {
      return;
    }
    setState(() => _working = true);
    bool accepted;
    try {
      accepted = await pipeline.confirmIsolatedLegacyFutureOnly(
        assistantId: assistantId,
      );
    } catch (_) {
      accepted = false;
    }
    if (!mounted || widget.assistantId != assistantId) return;
    _showOutcome(
      accepted ? l10n.memoryInsightsSaved : l10n.memoryInsightsWriteFailed,
      type: accepted ? NotificationType.success : NotificationType.error,
    );
    // Re-read the durable state either way: an accepted confirmation makes the
    // gate future-only (which hides this notice), a refusal keeps the freeze.
    // Nothing is assumed from the returned flag alone.
    await _load();
    if (!mounted || widget.assistantId != assistantId) return;
    setState(() => _working = false);
    if (accepted) widget.onChanged?.call();
  }

  @override
  Widget build(BuildContext context) {
    if (!_frozen) return const SizedBox.shrink();
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 2, 12, 8),
      child: Container(
        key: const ValueKey('memory-insights-legacy-freeze'),
        decoration: BoxDecoration(
          color: cs.errorContainer.withValues(alpha: 0.30),
          borderRadius: BorderRadius.circular(12),
        ),
        padding: const EdgeInsets.fromLTRB(12, 10, 12, 4),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.only(top: 1),
                  child: Icon(Lucide.TriangleAlert, size: 16, color: cs.error),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    l10n.memoryInsightsLegacyFreezeTitle,
                    style: TextStyle(
                      fontSize: 13,
                      height: 1.35,
                      fontWeight: AppFontWeights.semibold,
                      color: cs.onSurface.withValues(alpha: 0.88),
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              l10n.memoryInsightsLegacyFreezeBody,
              style: TextStyle(
                fontSize: 12.5,
                height: 1.4,
                color: cs.onSurface.withValues(alpha: 0.74),
              ),
            ),
            Align(
              alignment: Alignment.centerRight,
              child: TextButton(
                key: const ValueKey('memory-insights-legacy-freeze-action'),
                onPressed: _working ? null : _confirmFutureOnly,
                child: Text(l10n.memoryInsightsLegacyFreezeAction),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Text editor used to correct a fact or a claim.
///
/// The controller is owned by this widget's [State] so it outlives the
/// dialog's exit transition instead of being disposed while the route is still
/// animating out.
class _MemoryTextEditDialog extends StatefulWidget {
  const _MemoryTextEditDialog({
    required this.title,
    required this.initialText,
    required this.maxLength,
    required this.impactText,
    required this.cancelLabel,
    required this.saveLabel,
  });

  final String title;
  final String initialText;
  final int maxLength;
  final String impactText;
  final String cancelLabel;
  final String saveLabel;

  @override
  State<_MemoryTextEditDialog> createState() => _MemoryTextEditDialogState();
}

class _MemoryTextEditDialogState extends State<_MemoryTextEditDialog> {
  late final TextEditingController _controller;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(text: widget.initialText);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return AlertDialog(
      scrollable: true,
      title: Text(widget.title),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          TextField(
            controller: _controller,
            autofocus: true,
            maxLines: 4,
            minLines: 1,
            maxLength: widget.maxLength,
          ),
          const SizedBox(height: 8),
          Text(
            widget.impactText,
            style: TextStyle(
              fontSize: 12,
              height: 1.35,
              color: cs.onSurface.withValues(alpha: 0.68),
            ),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(widget.cancelLabel),
        ),
        TextButton(
          onPressed: () => Navigator.of(context).pop(_controller.text.trim()),
          child: Text(widget.saveLabel),
        ),
      ],
    );
  }
}

class _MemorySourcesDialog extends StatelessWidget {
  const _MemorySourcesDialog({
    required this.memoryText,
    required this.snippets,
    required this.formatWhen,
  });

  final String memoryText;
  final List<MemoryEngineSourceSnippet> snippets;
  final String Function(BuildContext, DateTime) formatWhen;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    return AlertDialog(
      scrollable: true,
      titlePadding: const EdgeInsets.fromLTRB(20, 18, 20, 8),
      contentPadding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
      title: Row(
        children: [
          Icon(Lucide.MessageSquare, size: 18, color: cs.primary),
          const SizedBox(width: 8),
          Expanded(child: Text(l10n.memoryInsightsSourcesTitle)),
        ],
      ),
      content: SizedBox(
        width: double.maxFinite,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              decoration: BoxDecoration(
                color: cs.primary.withValues(alpha: 0.06),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Text(
                memoryText,
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 13,
                  height: 1.4,
                  color: cs.onSurface.withValues(alpha: 0.86),
                ),
              ),
            ),
            const SizedBox(height: 10),
            Text(
              l10n.memoryInsightsSourcesPrivacy,
              style: TextStyle(
                fontSize: 11.5,
                height: 1.4,
                color: cs.onSurface.withValues(alpha: 0.6),
              ),
            ),
            const SizedBox(height: 10),
            if (snippets.isEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 14),
                child: Text(
                  l10n.memoryInsightsSourcesEmpty,
                  style: TextStyle(
                    fontSize: 13,
                    color: cs.onSurface.withValues(alpha: 0.62),
                  ),
                ),
              )
            else
              ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 320),
                child: ListView.separated(
                  shrinkWrap: true,
                  itemCount: snippets.length,
                  separatorBuilder: (_, _) => const SizedBox(height: 8),
                  itemBuilder: (context, index) {
                    final snippet = snippets[index];
                    final title = snippet.title.trim();
                    final at = snippet.at;
                    return Container(
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: cs.surfaceContainerHighest.withValues(
                          alpha: 0.45,
                        ),
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          if (title.isNotEmpty || at != null) ...[
                            Row(
                              children: [
                                if (title.isNotEmpty)
                                  Expanded(
                                    child: Text(
                                      title,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 12,
                                        fontWeight: AppFontWeights.semibold,
                                        color: cs.onSurface.withValues(
                                          alpha: 0.74,
                                        ),
                                      ),
                                    ),
                                  ),
                                if (at != null)
                                  Padding(
                                    padding: EdgeInsets.only(
                                      left: title.isNotEmpty ? 8 : 0,
                                    ),
                                    child: Text(
                                      formatWhen(context, at),
                                      style: TextStyle(
                                        fontSize: 11,
                                        color: cs.onSurface.withValues(
                                          alpha: 0.54,
                                        ),
                                      ),
                                    ),
                                  ),
                              ],
                            ),
                            const SizedBox(height: 4),
                          ],
                          Text(
                            snippet.text,
                            style: TextStyle(
                              fontSize: 13,
                              height: 1.45,
                              color: cs.onSurface.withValues(alpha: 0.86),
                            ),
                          ),
                        ],
                      ),
                    );
                  },
                ),
              ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(l10n.commonClose),
        ),
      ],
    );
  }
}

enum _EntryAction { sources, edit, forget, delete }

class _ExpandableEntryText extends StatefulWidget {
  const _ExpandableEntryText({required this.text});

  final String text;

  @override
  State<_ExpandableEntryText> createState() => _ExpandableEntryTextState();
}

class _ExpandableEntryTextState extends State<_ExpandableEntryText> {
  bool _expanded = false;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final l10n = AppLocalizations.of(context)!;
    final long = widget.text.length > 90;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          widget.text,
          maxLines: long && !_expanded ? 2 : null,
          overflow: long && !_expanded ? TextOverflow.ellipsis : null,
          style: TextStyle(
            fontSize: 14,
            height: 1.4,
            color: cs.onSurface.withValues(alpha: 0.9),
          ),
        ),
        if (long)
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton(
              onPressed: () => setState(() => _expanded = !_expanded),
              style: TextButton.styleFrom(
                padding: const EdgeInsets.symmetric(vertical: 2),
                minimumSize: const Size(0, 26),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              child: Text(
                _expanded
                    ? l10n.codeBlockCollapseButton
                    : l10n.codeBlockExpandButton,
                style: const TextStyle(fontSize: 12),
              ),
            ),
          ),
      ],
    );
  }
}

class _MemoryGroup extends StatefulWidget {
  const _MemoryGroup({
    super.key,
    required this.label,
    required this.entries,
    this.emptyText,
    this.hasMore = false,
    this.initiallyExpanded = true,
  });

  final String label;
  final List<Widget> entries;
  final String? emptyText;
  final bool hasMore;
  final bool initiallyExpanded;

  @override
  State<_MemoryGroup> createState() => _MemoryGroupState();
}

class _MemoryGroupState extends State<_MemoryGroup> {
  static const int _previewCount = 2;
  late bool _expanded = widget.initiallyExpanded;
  bool _showAll = false;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final l10n = AppLocalizations.of(context)!;
    final entries = widget.entries;
    final countLabel =
        '${widget.label} (${entries.length}${widget.hasMore ? '+' : ''})';
    final visible = !_expanded
        ? const <Widget>[]
        : _showAll || entries.length <= _previewCount
        ? entries
        : entries.take(_previewCount).toList(growable: false);
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          InkWell(
            borderRadius: BorderRadius.circular(8),
            onTap: () => setState(() => _expanded = !_expanded),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(4, 6, 4, 6),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      countLabel,
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: AppFontWeights.semibold,
                        color: cs.onSurface.withValues(alpha: 0.68),
                      ),
                    ),
                  ),
                  Icon(
                    _expanded ? Lucide.ChevronDown : Lucide.ChevronRight,
                    size: 15,
                    color: cs.onSurface.withValues(alpha: 0.5),
                  ),
                ],
              ),
            ),
          ),
          if (_expanded) ...[
            if (entries.isEmpty)
              MemorySectionCard(
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
                    child: Text(
                      widget.emptyText ?? '',
                      style: TextStyle(
                        fontSize: 12.5,
                        height: 1.45,
                        color: cs.onSurface.withValues(alpha: 0.66),
                      ),
                    ),
                  ),
                ],
              )
            else
              MemorySectionCard(
                children: [
                  for (var i = 0; i < visible.length; i++) ...[
                    if (i > 0)
                      const Divider(height: 1, indent: 12, endIndent: 12),
                    visible[i],
                  ],
                ],
              ),
            if (entries.length > _previewCount)
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton(
                  onPressed: () => setState(() => _showAll = !_showAll),
                  child: Text(
                    _showAll ? l10n.statsPageShowLess : l10n.logViewerShowMore,
                  ),
                ),
              ),
          ],
        ],
      ),
    );
  }
}
