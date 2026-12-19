import 'package:flutter/material.dart';

import '../../../core/services/memory/memory_cognition.dart';
import '../../../core/services/memory/memory_engine.dart';
import '../../../core/services/memory/memory_engine_models.dart';
import '../../../core/services/memory/memory_engine_policy.dart';
import '../../../l10n/app_localizations.dart';
import '../../home/services/memory_pipeline_access.dart';

/// Read and correct what the isolated memory engine actually learned for one
/// assistant. Only mounted when the isolated engine is active, so legacy
/// installations keep their existing memory surfaces unchanged.
class IsolatedLearnedMemorySection extends StatefulWidget {
  const IsolatedLearnedMemorySection({super.key, required this.assistantId});

  final String assistantId;

  @override
  State<IsolatedLearnedMemorySection> createState() =>
      _IsolatedLearnedMemorySectionState();
}

class _IsolatedLearnedMemorySectionState
    extends State<IsolatedLearnedMemorySection> {
  MemoryEngineRecall? _recall;
  bool _loading = true;
  bool _working = false;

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
    if (oldWidget.assistantId != widget.assistantId) _reload();
  }

  MemoryEngine? _engine() {
    final pipeline = readMemoryPipelineSafely(context);
    if (pipeline == null || !pipeline.usesIsolatedWriter) return null;
    return pipeline.memoryEngine;
  }

  Future<void> _reload() async {
    final engine = _engine();
    if (engine == null) {
      if (mounted) setState(() => _loading = false);
      return;
    }
    if (mounted) setState(() => _loading = true);
    try {
      final recall = await engine.recall(
        assistantId: widget.assistantId,
        purpose: MemoryEnginePurpose.toolRead,
        autoLimit: 100,
      );
      if (!mounted) return;
      setState(() {
        _recall = recall;
        _loading = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _recall = null;
        _loading = false;
      });
    }
  }

  Future<void> _editFact(MemoryEngineFact fact) async {
    final l10n = AppLocalizations.of(context)!;
    final engine = _engine();
    if (engine == null || _working) return;
    final controller = TextEditingController(text: fact.text);
    final replacement = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(l10n.memoryEntryEditTitle),
        content: TextField(
          controller: controller,
          autofocus: true,
          maxLines: 4,
          minLines: 1,
          maxLength: 400,
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: Text(l10n.scheduledTasksCancel),
          ),
          TextButton(
            onPressed: () =>
                Navigator.of(dialogContext).pop(controller.text.trim()),
            child: Text(l10n.scheduledTasksSave),
          ),
        ],
      ),
    );
    controller.dispose();
    if (replacement == null || replacement.isEmpty || !mounted) return;
    setState(() => _working = true);
    await engine.correctAutomatic(
      assistantId: widget.assistantId,
      factId: fact.id,
      expectedRevision: fact.revision,
      replacement: replacement,
    );
    if (!mounted) return;
    await _reload();
    if (mounted) setState(() => _working = false);
  }

  Future<void> _editClaim(MemoryEngineClaim claim) async {
    final l10n = AppLocalizations.of(context)!;
    final engine = _engine();
    if (engine == null || _working) return;
    final controller = TextEditingController(text: claim.statement);
    final statement = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(l10n.memoryEntryEditTitle),
        content: TextField(
          controller: controller,
          autofocus: true,
          maxLines: 4,
          minLines: 1,
          maxLength: memoryClaimMaxStatementLength,
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: Text(l10n.scheduledTasksCancel),
          ),
          TextButton(
            onPressed: () =>
                Navigator.of(dialogContext).pop(controller.text.trim()),
            child: Text(l10n.scheduledTasksSave),
          ),
        ],
      ),
    );
    controller.dispose();
    if (statement == null || statement.isEmpty || !mounted) return;
    setState(() => _working = true);
    await engine.correctClaim(
      assistantId: widget.assistantId,
      claimId: claim.id,
      expectedRevision: claim.revision,
      statement: statement,
    );
    if (!mounted) return;
    await _reload();
    if (mounted) setState(() => _working = false);
  }

  Future<bool> _confirmDelete() async {
    final l10n = AppLocalizations.of(context)!;
    final result = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(l10n.memoryEntryDeleteConfirmTitle),
        content: Text(l10n.memoryEntryDeleteConfirmContent),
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
    final engine = _engine();
    if (engine == null || _working) return;
    final confirmed = await _confirmDelete();
    if (!confirmed || !mounted) return;
    setState(() => _working = true);
    await engine.deleteAutomatic(
      assistantId: widget.assistantId,
      factId: fact.id,
      expectedRevision: fact.revision,
    );
    if (!mounted) return;
    await _reload();
    if (mounted) setState(() => _working = false);
  }

  Future<void> _deleteClaim(MemoryEngineClaim claim) async {
    final engine = _engine();
    if (engine == null || _working) return;
    final confirmed = await _confirmDelete();
    if (!confirmed || !mounted) return;
    setState(() => _working = true);
    await engine.deleteClaim(
      assistantId: widget.assistantId,
      claimId: claim.id,
      expectedRevision: claim.revision,
    );
    if (!mounted) return;
    await _reload();
    if (mounted) setState(() => _working = false);
  }

  Widget _entry({
    required String text,
    required VoidCallback? onEdit,
    required VoidCallback? onDelete,
  }) {
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 10, 8, 10),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: Text(
              text,
              style: TextStyle(
                fontSize: 14,
                height: 1.4,
                color: cs.onSurface.withValues(alpha: 0.86),
              ),
            ),
          ),
          TextButton(
            onPressed: _working ? null : onEdit,
            child: Text(l10n.memoryEntryActionEdit),
          ),
          TextButton(
            onPressed: _working ? null : onDelete,
            child: Text(
              l10n.memoryEntryActionDelete,
              style: TextStyle(color: cs.error),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    final recall = _recall;
    if (recall == null) return const SizedBox.shrink();
    final facts = recall.facts;
    final claims = recall.claims;
    if (!_loading && facts.isEmpty && claims.isEmpty) {
      return const SizedBox.shrink();
    }
    final children = <Widget>[
      for (final claim in claims)
        _entry(
          text: formatMemoryClaimLine(
            type: claim.type,
            statement: claim.statement,
            when: claim.when,
            exceptions: claim.exceptions,
          ),
          onEdit: () => _editClaim(claim),
          onDelete: () => _deleteClaim(claim),
        ),
      for (final fact in facts)
        _entry(
          text: fact.text,
          onEdit: () => _editFact(fact),
          onDelete: () => _deleteFact(fact),
        ),
    ];
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(left: 4, bottom: 6),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    l10n.memorySettingsEntriesTitle,
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      color: cs.onSurface.withValues(alpha: 0.72),
                    ),
                  ),
                ),
                if (_loading)
                  const SizedBox(
                    width: 14,
                    height: 14,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
              ],
            ),
          ),
          Card(
            margin: EdgeInsets.zero,
            child: Column(
              children: [
                for (var i = 0; i < children.length; i++) ...[
                  if (i > 0)
                    const Divider(height: 1, indent: 16, endIndent: 16),
                  children[i],
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }
}
