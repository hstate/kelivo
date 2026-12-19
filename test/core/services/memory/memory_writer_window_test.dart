import 'package:Kelivo/core/services/memory/memory_writer_response.dart';
import 'package:Kelivo/core/services/memory/memory_writer_window.dart';
import 'package:flutter_test/flutter_test.dart';

MemoryWriterTimelineRow _user(int position, String text, {String rev = 'r1'}) =>
    MemoryWriterTimelineRow.user(
      position: position,
      messageId: 'm$position',
      sourceRevision: rev,
      text: text,
    );

void main() {
  test(
    'uses the oldest contiguous prefix and leaves the overflow row intact',
    () {
      final result = selectMemoryWriterWindow(
        watermark: 6,
        committedEnd: 10,
        characterBudget: 9,
        rows: [
          const MemoryWriterTimelineRow.excluded(position: 7),
          _user(8, 'Keep A'),
          _user(9, 'Not B unless C', rev: 'r2'),
          _user(10, 'End'),
        ],
      );
      expect(result.status, MemoryWriterWindowStatus.ready);
      expect(result.endPosition, 8);
      expect(result.hasTail, isTrue);
      expect(result.sources.single.alias, 'u1');
      expect(result.sources.single.text, 'Keep A');
      expect(result.sources.single.sourceRevision, 'r1');
    },
  );

  test('first oversized item waits for review without silently advancing', () {
    final result = selectMemoryWriterWindow(
      watermark: 8,
      committedEnd: 10,
      characterBudget: 4,
      rows: [_user(9, 'Not B unless C'), _user(10, 'End')],
    );
    expect(result.status, MemoryWriterWindowStatus.oversized);
    expect(result.endPosition, 8);
    expect(result.sources, isEmpty);
  });

  test('gap, duplicate position and truncated query do not confirm input', () {
    for (final rows in [
      [_user(2, 'gap')],
      [_user(1, 'first'), _user(1, 'same position')],
      [_user(1, 'premature end')],
    ]) {
      final result = selectMemoryWriterWindow(
        watermark: 0,
        committedEnd: 2,
        characterBudget: 100,
        rows: rows,
      );
      expect(result.status, MemoryWriterWindowStatus.unavailable);
      expect(result.endPosition, 0);
      expect(result.sources, isEmpty);
    }
  });

  test('empty timeline and a complete excluded prefix are different', () {
    final empty = selectMemoryWriterWindow(
      watermark: 0,
      committedEnd: 0,
      characterBudget: 100,
      rows: const [],
    );
    expect(empty.status, MemoryWriterWindowStatus.empty);
    final excluded = selectMemoryWriterWindow(
      watermark: 0,
      committedEnd: 2,
      characterBudget: 100,
      rows: const [
        MemoryWriterTimelineRow.excluded(position: 1),
        MemoryWriterTimelineRow.excluded(position: 2),
      ],
    );
    expect(excluded.status, MemoryWriterWindowStatus.noEvidence);
    expect(excluded.endPosition, 2);
    expect(excluded.sources, isEmpty);
  });

  test(
    'caps raw visits and distinct aliases even with a large host budget',
    () {
      int reads = 0;
      Iterable<MemoryWriterTimelineRow> excludedRows() sync* {
        for (var i = 0; i < 60; i++) {
          reads++;
          yield MemoryWriterTimelineRow.excluded(position: i);
        }
      }

      final skipped = selectMemoryWriterWindow(
        watermark: -1,
        committedEnd: 59,
        characterBudget: 10000,
        rows: excludedRows(),
      );
      expect(skipped.endPosition, 47);
      expect(skipped.hasTail, isTrue);
      expect(reads, 48);
      final selected = selectMemoryWriterWindow(
        watermark: -1,
        committedEnd: 13,
        characterBudget: 10000,
        rows: List.generate(14, (i) => _user(i, 'text $i')),
      );
      expect(selected.endPosition, 11);
      expect(selected.sources.length, 12);
      expect(selected.sources.last.alias, 'u12');
    },
  );

  test('a read error after valid rows discards the entire planned prefix', () {
    Iterable<MemoryWriterTimelineRow> failingRows() sync* {
      yield _user(1, 'valid');
      throw StateError('synthetic read failure');
    }

    final result = selectMemoryWriterWindow(
      watermark: 0,
      committedEnd: 3,
      characterBudget: 6000,
      rows: failingRows(),
    );
    expect(result.status, MemoryWriterWindowStatus.unavailable);
    expect(result.endPosition, 0);
    expect(result.sources, isEmpty);
  });

  test(
    'a fixed Writer response can cite only aliases in the chosen prefix',
    () {
      final window = selectMemoryWriterWindow(
        watermark: -1,
        committedEnd: 2,
        characterBudget: 6000,
        rows: [
          const MemoryWriterTimelineRow.excluded(position: 0),
          _user(1, 'Keep preferred format.'),
          _user(2, List.filled(6001, 'x').join()),
        ],
      );
      expect(window.hasTail, isTrue);
      const raw =
          '{"v":1,"items":[{"kind":"instruction",'
          '"text":"Keep preferred format.","sources":["u1"],'
          '"until":null}],"activity":null}';
      MemoryWriterResponse parse(String value) => parseMemoryWriterResponse(
        value,
        allowedUserAliases: {for (final source in window.sources) source.alias},
        summaryEnabled: false,
        permitsText: (_) => true,
      );
      expect(parse(raw).status, MemoryWriterResponseStatus.valid);
      expect(
        parse(raw.replaceFirst('u1', 'u2')).status,
        MemoryWriterResponseStatus.invalid,
      );
    },
  );
}
