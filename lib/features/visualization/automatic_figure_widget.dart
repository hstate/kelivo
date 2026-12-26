import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:markstream/markstream.dart';

import 'package:Kelivo/core/models/automatic_figure_artifact.dart';
import '../../icons/lucide_adapter.dart';
import '../../l10n/app_localizations.dart';
import 'automatic_figure_protocol.dart';
import 'automatic_figure_service.dart';
import 'automatic_figure_svg.dart';

class AutomaticFigureScope extends InheritedWidget {
  const AutomaticFigureScope({
    super.key,
    required this.revisionId,
    required this.storedPayload,
    required super.child,
  });

  final String revisionId;
  final String? storedPayload;

  static AutomaticFigureScope? of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<AutomaticFigureScope>();

  @override
  bool updateShouldNotify(AutomaticFigureScope oldWidget) =>
      oldWidget.revisionId != revisionId ||
      oldWidget.storedPayload != storedPayload;
}

Widget? buildAutomaticFigureBlock(BuildContext context, CodeBlockNode node) {
  final scope = AutomaticFigureScope.of(context);
  if (scope == null || node.info.trim() != automaticFigureLanguage) return null;
  final brief = AutomaticFigureBrief.parse(node.code);
  final l10n = AppLocalizations.of(context)!;
  if (!node.closed) {
    // An interrupted or truncated fence should not show its protocol payload.
    return _figureFrame(context, Text(l10n.visualizationPending));
  }
  if (brief == null) return null;
  final stored = _restoreSvg(scope.storedPayload, brief.key);
  final pool = AutomaticFigurePool.instance;
  return ListenableBuilder(
    listenable: pool,
    builder: (context, _) {
      final job = pool.get(scope.revisionId, brief);
      if (job == null) {
        return _figureFrame(
          context,
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(brief.title),
              if (stored == null)
                Text(l10n.visualizationUnavailable)
              else
                _readyFigure(context, stored, brief.title),
            ],
          ),
        );
      }
      return _liveFigure(context, scope, job);
    },
  );
}

AutomaticFigureSvg? _restoreSvg(String? payload, String markerKey) {
  final source = lookupAutomaticFigureArtifact(payload, markerKey);
  if (source == null) return null;
  try {
    return validateAutomaticFigureSvg(source);
  } catch (_) {
    // Backup or import content is untrusted even if the DB has a payload.
    return null;
  }
}

Widget _liveFigure(
  BuildContext context,
  AutomaticFigureScope scope,
  AutomaticFigureJob job,
) {
  final pool = AutomaticFigurePool.instance;
  final brief = job.brief;
  final l10n = AppLocalizations.of(context)!;
  return ListenableBuilder(
    listenable: job,
    builder: (context, _) {
      final phase = job.phase;
      final svg = job.svg;
      final waiting =
          phase == AutomaticFigurePhase.generating ||
          phase == AutomaticFigurePhase.queued;
      return _figureFrame(
        context,
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(brief.title, style: Theme.of(context).textTheme.titleSmall),
            const SizedBox(height: 6),
            if (waiting)
              Row(
                children: [
                  const SizedBox.square(
                    dimension: 14,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                  const SizedBox(width: 8),
                  Expanded(child: Text(l10n.visualizationPending)),
                  TextButton(
                    onPressed: () => pool.cancelFigure(scope.revisionId, job),
                    child: Text(
                      MaterialLocalizations.of(context).cancelButtonLabel,
                    ),
                  ),
                ],
              )
            else if (svg != null)
              _readyFigure(context, svg, brief.title)
            else ...[
              Text(
                phase == AutomaticFigurePhase.cancelled
                    ? l10n.visualizationCancelled
                    : l10n.visualizationFailed,
              ),
              TextButton(
                onPressed: () => pool.retry(scope.revisionId, job),
                child: Text(l10n.visualizationRetry),
              ),
            ],
          ],
        ),
      );
    },
  );
}

Widget _readyFigure(
  BuildContext context,
  AutomaticFigureSvg svg,
  String title,
) => LayoutBuilder(
  builder: (context, constraints) {
    final width = constraints.hasBoundedWidth
        ? constraints.maxWidth.clamp(1.0, 720.0).toDouble()
        : 480.0;
    final height = (width / svg.aspectRatio).clamp(1.0, 640.0).toDouble();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          width: width,
          height: height,
          child: _picture(context, svg, title),
        ),
        TextButton.icon(
          onPressed: () => _showFigure(context, svg, title),
          icon: const Icon(Lucide.Maximize, size: 16),
          label: Text(AppLocalizations.of(context)!.visualizationExpand),
        ),
      ],
    );
  },
);

Widget _figureFrame(BuildContext context, Widget child) => Container(
  padding: const EdgeInsets.all(12),
  decoration: BoxDecoration(
    border: Border.all(color: Theme.of(context).colorScheme.outlineVariant),
    borderRadius: BorderRadius.circular(12),
  ),
  child: child,
);

Widget _picture(BuildContext context, AutomaticFigureSvg svg, String title) =>
    SvgPicture.string(
      svg.source,
      fit: BoxFit.contain,
      semanticsLabel: title,
      errorBuilder: (context, _, __) => Center(
        child: Text(AppLocalizations.of(context)!.visualizationFailed),
      ),
    );

void _showFigure(BuildContext context, AutomaticFigureSvg svg, String title) {
  showDialog<void>(
    context: context,
    builder: (context) => Dialog(
      child: SizedBox(
        width: 860,
        height: MediaQuery.sizeOf(context).height * .75,
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.only(left: 16),
              child: Row(
                children: [
                  Expanded(child: Text(title)),
                  IconButton(
                    tooltip: MaterialLocalizations.of(
                      context,
                    ).closeButtonTooltip,
                    onPressed: () => Navigator.of(context).pop(),
                    icon: const Icon(Lucide.X),
                  ),
                ],
              ),
            ),
            Expanded(
              child: InteractiveViewer(
                maxScale: 5,
                child: _picture(context, svg, title),
              ),
            ),
          ],
        ),
      ),
    ),
  );
}
