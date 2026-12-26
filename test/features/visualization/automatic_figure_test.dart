import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:Kelivo/core/models/automatic_figure_artifact.dart';
import 'package:Kelivo/features/visualization/automatic_figure_protocol.dart';
import 'package:Kelivo/features/visualization/automatic_figure_service.dart';
import 'package:Kelivo/features/visualization/automatic_figure_svg.dart';

const _svg =
    '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 720 440">'
    '<rect width="720" height="440" fill="#fff"/>'
    '<path d="M80 120 L640 120" stroke="#123456"/>'
    '<text x="360" y="180" font-size="28" text-anchor="middle">Example</text>'
    '</svg>';

String _figure(String title) =>
    '```kelivo-figure\n[[图：$title｜Draw the mechanism]]\n```';
Future<void> _settle() => Future<void>.delayed(Duration.zero);

void main() {
  test('a standalone completed fence enqueues before the answer ends', () {
    final text = 'Before\n\n${_figure('A')}';
    expect(scanAutomaticFigures(text, complete: false), isEmpty);
    expect(scanAutomaticFigures(text, complete: true).single.title, 'A');
    expect(
      scanAutomaticFigures('$text\n\nPart 2', complete: false).single.title,
      'A',
    );
    expect(scanAutomaticFigures('$text trailing', complete: true), isEmpty);
  });

  test('code examples and quotes do not enqueue; duplicates count once', () {
    final value = _figure('A');
    final quote = value.split('\n').map((line) => '> $line').join('\n');
    expect(
      scanAutomaticFigures('````md\n$value\n````', complete: true),
      isEmpty,
    );
    expect(scanAutomaticFigures(quote, complete: true), isEmpty);
    final five = ['A', 'A', 'B', 'C', 'D', 'E'].map(_figure).join('\n\n');
    expect(scanAutomaticFigures(five, complete: true).map((b) => b.title), [
      'A',
      'B',
      'C',
      'D',
    ]);
  });

  test('native SVG accepts simple geometry and rejects active resources', () {
    final checked = validateAutomaticFigureSvg('```svg\n$_svg\n```');
    expect(checked.aspectRatio, closeTo(720 / 440, .001));
    for (final extra in [
      '<script>alert(1)</script>',
      '<image href="https://example.invalid/img"/>',
      '<foreignObject/>',
      '<g style="fill:red"/>',
      '<rect fill="url(https://example.invalid/a.svg)"/>',
      '<circle onload="alert(1)"/>',
      '<use xmlns:xlink="http://www.w3.org/1999/xlink" xlink:href="#a"/>',
      '<rect x="9e999"/>',
    ]) {
      final hostile = _svg.replaceFirst('</svg>', '$extra</svg>');
      expect(() => validateAutomaticFigureSvg(hostile), throwsFormatException);
    }
  });

  test('stored figures are independent of marker text and revision', () {
    final first = writeAutomaticFigureArtifact(null, 'A\nBrief', _svg);
    final merged = writeAutomaticFigureArtifact(first, 'B\nBrief', _svg);
    expect(lookupAutomaticFigureArtifact(merged, 'A\nBrief'), _svg);
    expect(lookupAutomaticFigureArtifact(merged, 'B\nBrief'), _svg);
    expect(lookupAutomaticFigureArtifact(merged, 'A\nEdited brief'), isNull);
    expect(lookupAutomaticFigureArtifact('broken data', 'A\nBrief'), isNull);
    expect(merged, isNot(contains('Brief')));
  });

  test(
    'two active jobs, cancellation and replacement cannot publish late output',
    () async {
      final cancellations = <String>[];
      final pool = AutomaticFigurePool(cancelRequest: cancellations.add);
      final result = AutomaticFigureSvg(_svg, 1.6);
      final inFlight = <Completer<AutomaticFigureSvg>>[];
      final requestIds = <String>[];
      Future<AutomaticFigureSvg> draw(AutomaticFigureBrief brief, String id) {
        requestIds.add(id);
        final pending = Completer<AutomaticFigureSvg>();
        inFlight.add(pending);
        return pending.future;
      }

      const a = AutomaticFigureBrief('A', 'first');
      const b = AutomaticFigureBrief('B', 'second');
      pool.enqueue('old', a, draw);
      pool.enqueue('old', b, draw);
      pool.enqueue('new', a, draw);
      pool.enqueue('new', a, draw);
      expect(inFlight, hasLength(2));
      expect(pool.get('new', a)!.phase, AutomaticFigurePhase.queued);
      pool.cancel('old');
      expect(cancellations, requestIds);
      inFlight[0].complete(result);
      inFlight[1].complete(result);
      await _settle();
      expect(pool.get('old', a)!.svg, isNull);
      expect(pool.get('new', a)!.phase, AutomaticFigurePhase.generating);
      expect(inFlight, hasLength(3));
      inFlight[2].complete(result);
      await _settle();
      expect(pool.get('new', a)!.svg, same(result));
      pool.dispose();
    },
  );

  test('two completions for one revision serialize artifact writes', () async {
    final pool = AutomaticFigurePool(cancelRequest: (_) {});
    final releaseFirstWrite = Completer<void>();
    final started = <String>[];
    final result = AutomaticFigureSvg(_svg, 1.6);
    Future<void> save(
      AutomaticFigureBrief brief,
      AutomaticFigureSvg svg,
    ) async {
      started.add(brief.title);
      if (brief.title == 'A') await releaseFirstWrite.future;
    }

    pool.enqueue(
      'owner',
      const AutomaticFigureBrief('A', 'a'),
      (_, __) async => result,
      save: save,
    );
    pool.enqueue(
      'owner',
      const AutomaticFigureBrief('B', 'b'),
      (_, __) async => result,
      save: save,
    );
    await _settle();
    expect(started, ['A']);
    releaseFirstWrite.complete();
    await _settle();
    expect(started, ['A', 'B']);
    pool.dispose();
  });
}
