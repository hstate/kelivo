import 'dart:convert';

/// Shared strict parsing helpers for model-facing v1 JSON responses.
const int memoryStrictMaxResponseLength = 16384;

final _fence = RegExp(
  r'^```(?:json)?[ \t]*\r?\n([\s\S]*?)\r?\n```$',
  caseSensitive: false,
);
final _zonedDate = RegExp(
  r'^([0-9]{4})-([0-9]{2})-([0-9]{2})T([0-9]{2}):([0-9]{2}):([0-9]{2})'
  r'(?:\.[0-9]{1,6})?(?:Z|[+-]([0-9]{2}):([0-9]{2}))$',
);

String stripStrictJsonFence(String text) =>
    _fence.firstMatch(text)?.group(1)?.trim() ?? text;

Map<String, dynamic> requireExactJsonObject(Object? value, Set<String> keys) {
  if (value is! Map<String, dynamic> ||
      value.length != keys.length ||
      !keys.every(value.containsKey)) {
    throw const FormatException();
  }
  return value;
}

/// Accepts only an exact ISO-8601 timestamp with seconds and an explicit
/// offset; rejects rolled-over calendar dates and out-of-range fields.
DateTime? parseExactZonedDate(Object? value) {
  if (value == null) return null;
  if (value is! String) throw const FormatException();
  final match = _zonedDate.firstMatch(value);
  if (match == null || match.end != value.length) throw const FormatException();
  int field(int i) => int.parse(match.group(i) ?? '0');
  final date = DateTime.utc(field(1), field(2), field(3));
  if (date.year != field(1) ||
      date.month != field(2) ||
      date.day != field(3) ||
      field(4) > 23 ||
      field(5) > 59 ||
      field(6) > 59 ||
      field(7) > 23 ||
      field(8) > 59) {
    throw const FormatException();
  }
  final parsed = DateTime.tryParse(value);
  if (parsed == null) throw const FormatException();
  return parsed.toUtc();
}

/// Rejects duplicate object keys (including escaped-equivalent keys) before
/// `jsonDecode` can silently drop earlier values. Optionally requires the
/// top-level `v` value to be the exact integer token `1`.
void checkUniqueStrictJsonKeys(
  String text, {
  bool requireExactVersionOne = true,
  int maxDepth = 24,
}) {
  final scanner = _KeyScanner(text, requireExactVersionOne, maxDepth);
  scanner.check();
}

final class _KeyScanner {
  _KeyScanner(this.text, this.requireExactVersionOne, this.maxDepth);

  final String text;
  final bool requireExactVersionOne;
  final int maxDepth;
  int _index = 0;

  void check() {
    _value(0);
    _skipWhitespace();
    if (_index != text.length) throw const FormatException();
  }

  void _value(int depth) {
    if (depth > maxDepth) throw const FormatException();
    _skipWhitespace();
    if (_take('{')) {
      final keys = <String>{};
      if (_take('}')) return;
      do {
        _skipWhitespace();
        final start = _index;
        _string();
        final key = jsonDecode(text.substring(start, _index)) as String;
        if (!keys.add(key) || !_take(':')) throw const FormatException();
        _skipWhitespace();
        final valueStart = _index;
        _value(depth + 1);
        // Require an integer version token even on targets where 1.0 is int.
        if (depth == 0 &&
            requireExactVersionOne &&
            key == 'v' &&
            text.substring(valueStart, _index) != '1') {
          throw const FormatException();
        }
      } while (_take(','));
      if (!_take('}')) throw const FormatException();
      return;
    }
    if (_take('[')) {
      if (_take(']')) return;
      do {
        _value(depth + 1);
      } while (_take(','));
      if (!_take(']')) throw const FormatException();
      return;
    }
    if (_index < text.length && text[_index] == '"') {
      _string();
      return;
    }
    final start = _index;
    while (_index < text.length &&
        !',]}'.contains(text[_index]) &&
        !_whitespace(text.codeUnitAt(_index))) {
      _index++;
    }
    if (_index == start) throw const FormatException();
  }

  void _string() {
    if (!_take('"')) throw const FormatException();
    while (_index < text.length) {
      final char = text[_index++];
      if (char == '"') return;
      if (char == '\\') _index++;
    }
    throw const FormatException();
  }

  bool _take(String token) {
    _skipWhitespace();
    if (_index >= text.length || text[_index] != token) return false;
    _index++;
    return true;
  }

  void _skipWhitespace() {
    while (_index < text.length && _whitespace(text.codeUnitAt(_index))) {
      _index++;
    }
  }

  bool _whitespace(int code) =>
      code == 0x20 || code == 0x09 || code == 0x0a || code == 0x0d;
}
