import 'dart:convert';

import 'package:Kelivo/core/services/memory/memory_writer_response.dart';
import 'package:flutter_test/flutter_test.dart';

const _instruction =
    '{"v":1,"items":[{"kind":"instruction","text":"Default to English '
    'unless I request another language.","sources":["u1"],"until":null}],'
    '"activity":null}';
const _empty = '{"v":1,"items":[],"activity":null}';

MemoryWriterResponse _parse(
  String raw, {
  bool summaryEnabled = false,
  bool Function(String)? permitsText,
}) => parseMemoryWriterResponse(
  raw,
  allowedUserAliases: const {'u1', 'u2'},
  summaryEnabled: summaryEnabled,
  permitsText: permitsText ?? ((_) => true),
);

void main() {
  test('keeps the explicit instruction, its exception and its user source', () {
    final result = _parse('```json\n$_instruction\n```');
    expect(result.status, MemoryWriterResponseStatus.valid);
    final item = result.items.single;
    expect(item.kind, MemoryWriterCandidateKind.instruction);
    expect(item.text, 'Default to English unless I request another language.');
    expect(item.sources, ['u1']);
    expect(item.until, isNull);
    expect(result.activity, isNull);
  });

  test('only the complete empty envelope is an explicit empty response', () {
    expect(
      _parse(' { "activity": null, "items": [], "v": 1 } ').status,
      MemoryWriterResponseStatus.empty,
    );
    for (final raw in [
      '',
      '{}',
      '{"error":"no material"}',
      '{"v":1,"items":[]}',
    ]) {
      expect(_parse(raw).status, MemoryWriterResponseStatus.invalid);
    }
  });

  test('refuses duplicate decoded keys and multiple or nested envelopes', () {
    final nestedDuplicate = _instruction.replaceFirst(
      '"kind":"instruction"',
      r'"kind":"fact","\u006bind":"instruction"',
    );
    for (final raw in [
      _empty.replaceFirst('"v":1', r'"v":0,"\u0076":1'),
      nestedDuplicate,
      '$_empty$_empty',
      '$_empty\nexplanation',
      '```json\n```json\n$_empty\n```\n```',
      '```json\n$_empty',
      _empty.replaceFirst('1', '1.0'),
      _empty.replaceFirst('1', '2'),
      _empty.replaceFirst(
        'null',
        '[${List.filled(40, '[').join()}0${List.filled(40, ']').join()}]',
      ),
    ]) {
      expect(_parse(raw).status, MemoryWriterResponseStatus.invalid);
    }
  });

  test(
    'a bad candidate rejects the whole window without returning good items',
    () {
      final bad = _instruction.replaceFirst('[{', '[{"text":"bad"},{');
      final tooMany = _instruction.replaceFirst(
        RegExp(r'\[\{"kind":.*?\}\],"activity"'),
        '[${List.filled(13, '{"kind":"fact","text":"synthetic","sources":["u1"],"until":null}').join(',')}],"activity"',
      );
      for (final raw in [
        bad,
        tooMany,
        _instruction.replaceFirst('["u1"]', '["assistant1"]'),
        _instruction.replaceFirst('["u1"]', '["u1","u1"]'),
        _instruction.replaceFirst('["u1"]', '[]'),
        _instruction.replaceFirst('"kind":"instruction",', ''),
        _instruction.replaceFirst(
          '"until":null',
          '"scope":"global","until":null',
        ),
        _instruction.replaceFirst('instruction', 'manual'),
      ]) {
        final result = _parse(raw);
        expect(result.status, MemoryWriterResponseStatus.invalid);
        expect(result.items, isEmpty);
        expect(result.activity, isNull);
      }
    },
  );

  test('correction requires an explicit prior-statement target', () {
    const correction =
        '{"v":1,"items":[{"kind":"correction","text":"默认改成英文",'
        '"sources":["u1"],"until":null,"replaces":"默认中文"}],'
        '"activity":null}';
    final parsed = _parse(correction);
    expect(parsed.status, MemoryWriterResponseStatus.valid);
    expect(parsed.items.single.kind, MemoryWriterCandidateKind.correction);
    expect(parsed.items.single.text, '默认改成英文');
    expect(parsed.items.single.replaces, '默认中文');
    for (final raw in [
      correction.replaceFirst(',"replaces":"默认中文"', ''),
      correction.replaceFirst('"replaces":"默认中文"', '"replaces":""'),
      correction.replaceFirst(
        '"replaces":"默认中文"',
        '"replaces":${jsonEncode('x' * 401)}',
      ),
      _instruction.replaceFirst(
        '"until":null',
        '"until":null,"replaces":"默认中文"',
      ),
    ]) {
      expect(_parse(raw).status, MemoryWriterResponseStatus.invalid);
    }
  });

  test(
    'keeps structural characters inside text and bounds candidate length',
    () {
      const text = r'{"v":1,"v":2} is text, not an object; backslash: \';
      final raw = _instruction.replaceFirst(
        jsonEncode('Default to English unless I request another language.'),
        jsonEncode(text),
      );
      expect(_parse(raw).items.single.text, text);
      final tooLong = raw.replaceFirst(jsonEncode(text), jsonEncode('x' * 401));
      expect(_parse(tooLong).status, MemoryWriterResponseStatus.invalid);
    },
  );

  test('oversized replies fail before policy evaluation', () {
    var policyCalls = 0;
    final result = _parse(
      '$_instruction${' ' * 16384}',
      permitsText: (_) {
        policyCalls++;
        return true;
      },
    );
    expect(result.status, MemoryWriterResponseStatus.invalid);
    expect(policyCalls, 0);
  });

  test('expiry requires a real calendar date and a declared offset', () {
    MemoryWriterResponse withExpiry(String value) =>
        _parse(_instruction.replaceFirst('"until":null', '"until":"$value"'));
    for (final date in [
      '2026-02-29T12:00:00Z',
      '2026-04-31T12:00:00Z',
      '2026-12-18T24:00:00Z',
      '2026-12-18T12:00:00+08:60',
      '2026-12-18T12:00:00',
    ]) {
      expect(withExpiry(date).status, MemoryWriterResponseStatus.invalid);
    }
    expect(
      withExpiry('2028-02-29T12:05:00+08:00').items.single.until,
      DateTime.utc(2028, 2, 29, 4, 5),
    );
  });

  test('activity needs permission, at least one field and allowed sources', () {
    final raw = _empty.replaceFirst(
      'null',
      '{"topic":"synthetic task","decision":"","open":"","sources":["u2"]}',
    );
    expect(_parse(raw).status, MemoryWriterResponseStatus.invalid);
    final result = _parse(raw, summaryEnabled: true);
    expect(result.status, MemoryWriterResponseStatus.valid);
    expect(result.activity?.sources, ['u2']);
    expect(
      _parse(
        raw.replaceFirst('synthetic task', ' '),
        summaryEnabled: true,
      ).status,
      MemoryWriterResponseStatus.invalid,
    );
  });

  test(
    'a policy refusal is distinct from empty, with no candidate leakage',
    () {
      final result = _parse(_instruction, permitsText: (_) => false);
      expect(result.status, MemoryWriterResponseStatus.blocked);
      expect(result.items, isEmpty);
      expect(result.activity, isNull);
      expect(
        _parse(
          _instruction,
          permitsText: (_) => throw StateError('policy'),
        ).status,
        MemoryWriterResponseStatus.blocked,
      );
    },
  );
}
