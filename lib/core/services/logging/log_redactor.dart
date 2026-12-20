import 'dart:convert';

import '../memory/memory_defaults_format.dart';
import 'log_payload_elider.dart';

class LogRedactor {
  LogRedactor._();

  static const int _maxJsonBodyChars = 256 * 1024;
  static const int _shortSecretLimit = 16;

  static const Set<String> _exactSensitiveHeaders = {
    'authorization',
    'proxy-authorization',
    'x-api-key',
    'api-key',
    'x-goog-api-key',
    'x-subscription-token',
    'x-auth-token',
    'x-goog-iam-authorization-token',
    'cookie',
    'set-cookie',
  };

  static const List<String> _sensitiveNameNeedles = [
    'key',
    'token',
    'secret',
    'auth',
    'credential',
    'password',
    'signature',
    'session',
  ];

  static const Set<String> _bodyIgnoredNames = {
    'token',
    'tokens',
    'key',
    'keys',
    'session',
    'author',
    'authors',
  };

  static const List<String> _bodyStrongNeedles = [
    'secret',
    'password',
    'credential',
    'signature',
  ];

  static const Set<String> _sensitiveQueryKeys = {
    'key',
    'api_key',
    'apikey',
    'access_token',
    'token',
    'sig',
    'signature',
    'password',
    'x-amz-signature',
    'x-amz-credential',
  };

  static final RegExp _schemeRe = RegExp(
    r'^(Bearer|Basic|Token)(\s+)(.*)$',
    caseSensitive: false,
  );
  static final RegExp _alreadyMaskedRe = RegExp(
    r'^(?:\*\*\*\(len=\d+\)|.{3}\*\*\*.{4}\(len=\d+\))$',
  );
  static final RegExp _userInfoRe = RegExp(r'(://)([^/@\s?#&]+)@');
  static final RegExp _urlQueryRe = RegExp(
    r'([?&](?:x-amz-signature|x-amz-credential|access_token|api_key|apikey|password|signature|token|key|sig)=)([^&\s]*)',
    caseSensitive: false,
  );
  static final RegExp _bodyStringFieldRe = RegExp(
    r'("([^"]+)"\s*:\s*")([^"]*)(")',
  );
  static final RegExp _knownPrefixRe = RegExp(
    r'(?<![A-Za-z0-9_\-])(?:sk-ant-|sk-|AIza|xai-|gsk_|hf_|AKIA)[A-Za-z0-9_\-]+',
  );
  static final RegExp _camelCaseRe = RegExp(r'(?<=[a-z0-9])(?=[A-Z])');
  static final RegExp _nameSepRe = RegExp(r'[-_.\s]+');
  static final RegExp _attachedCredentialArgument = RegExp(
    r'^-(?:[HuU][^:]+:|[be][^=]+=)',
  );
  static final RegExp _leadingDashes = RegExp(r'^-+');
  static final RegExp _nonOptionCharacters = RegExp(r'[:/\s]');

  static Map<String, String> redactHeaders(Map<String, String> headers) {
    return headers.map((name, value) {
      if (_isSensitiveName(name)) {
        return MapEntry(name, maskSecret(value));
      }
      return MapEntry(name, value);
    });
  }

  static String redactUrl(String url) {
    final stripped = _redactUserInfo(url);
    final uri = Uri.tryParse(stripped);
    if (uri == null) return _redactUrlByRegex(stripped);
    if (!uri.hasQuery) return stripped;
    final hasSensitive = uri.queryParametersAll.keys.any(
      (key) => _sensitiveQueryKeys.contains(key.toLowerCase()),
    );
    if (!hasSensitive) return stripped;
    return _redactUrlByRegex(stripped);
  }

  static String redactBody(String body) {
    if (body.length < _maxJsonBodyChars) {
      try {
        final decoded = jsonDecode(body);
        final walker = _JsonWalker();
        final redacted = walker.walk(decoded);
        final encoded = walker.changed ? jsonEncode(redacted) : body;
        return _redactKnownPrefixes(encoded);
      } catch (_) {}
    }
    return _redactKnownPrefixes(_redactBodyKeys(body));
  }

  static String redactText(String text) {
    return _redactKnownPrefixes(_redactUrlByRegex(_redactUserInfo(text)));
  }

  /// Element names of the memory blocks this app injects into prompts:
  /// `<user_profile>`, `<user_memory type="...">`, the legacy
  /// `<user_memory_update>` snapshot wrapper and the legacy `<memories>` list.
  /// See `MemoryBlockBuilder` / `MemoryPrompts`.
  static const List<String> memoryTagNames = [
    'user_profile',
    'user_memory',
    'user_memory_update',
    'memories',
  ];

  /// Log-safe form of a decoded request body: credentials are masked first and
  /// then injected memory elements are dropped, so the text written to
  /// `[REQ] body=` keeps none of the memory content the request carried.
  static String redactRequestBody(String body) {
    return redactMemoryBlocks(redactBody(body));
  }

  /// Replaces every injected memory element in [text] with a content-free
  /// placeholder such as `[memory:user_profile omitted 812 chars]`, and drops
  /// the instruction-defaults payload of the isolated memory writer (see
  /// [_redactDefaultsBlocks]).
  ///
  /// [text] may be plain text or a serialized request body, where the block
  /// sits inside a JSON string and everything between the tags is escaped
  /// (`\n`, `\"`, or even `\u003c` / `\u003e`). Only tag boundaries are
  /// inspected, so escaping never hides a block and is never rewritten.
  ///
  /// Only a tag where the app writes a block counts — the start of the text,
  /// the start of a JSON string value, or a new line, which is where
  /// `MemoryBlockBuilder` puts every block. The memory rules quote the same
  /// tags mid-sentence (- A user_memory_update tag appearing mid-conversation
  /// ...`); pairing those mentions with a later block's close tag would
  /// swallow the system prompt and the user's own turns, so they stay as
  /// ordinary text, together with the intro line and everything else outside
  /// the elements.
  ///
  /// Fails closed: a block that never closes (a truncated or malformed body)
  /// is redacted from its tag to the end of the JSON string it sits in, or to
  /// the end of [text] when the body is not JSON, so a partial element cannot
  /// leak the rest of its content.
  static String redactMemoryBlocks(String text) {
    if (text.isEmpty) return text;
    return _redactTagBlocks(_redactDefaultsBlocks(text));
  }

  static String _redactTagBlocks(String text) {
    final out = StringBuffer();
    var changed = false;
    var cursor = 0;
    var search = 0;
    while (search < text.length) {
      final open = _nextMemoryOpenTag(text, search);
      if (open == null) break;
      if (!_isBlockStart(text, open.start)) {
        search = open.start + 1;
        continue;
      }
      final tagEnd = _memoryTagEnd(text, open.nameEnd);
      if (tagEnd >= 0) {
        final bodyStart = tagEnd + _tagCloseLength(text, tagEnd);
        if (_isSelfClosingTag(text, tagEnd)) {
          _writeSpan(out, text, cursor, open.start);
          out.write(_memoryPlaceholder(open.name, 0));
          changed = true;
          cursor = bodyStart;
          search = bodyStart;
          continue;
        }
        final close = _memoryCloseTag(text, open.name, bodyStart);
        if (close != null) {
          _writeSpan(out, text, cursor, open.start);
          out.write(_memoryPlaceholder(open.name, close.start - bodyStart));
          changed = true;
          cursor = close.end;
          search = close.end;
          continue;
        }
      }
      // The open tag never closes, or its element has no close tag.
      final redactFrom = tagEnd < 0
          ? open.nameEnd
          : tagEnd + _tagCloseLength(text, tagEnd);
      final stop = _failClosedEnd(text, redactFrom);
      _writeSpan(out, text, cursor, open.start);
      out.write(_memoryPlaceholder(open.name, stop - redactFrom));
      changed = true;
      cursor = stop;
      search = stop;
    }
    if (!changed) return text;
    out.write(text.substring(cursor));
    return out.toString();
  }

  /// Keep command options legible in an approval without displaying their credentials.
  static List<String> redactCommandArguments(Iterable<String> arguments) {
    final visible = <String>[];
    var maskNext = false;
    for (final argument in arguments) {
      if (maskNext) {
        visible.add('[redacted]');
        maskNext = false;
        continue;
      }
      if (_attachedCredentialArgument.hasMatch(argument)) {
        visible.add('${argument.substring(0, 2)}[redacted]');
        continue;
      }
      final separator = argument.indexOf('=');
      final name = separator < 0 ? argument : argument.substring(0, separator);
      final option = name.replaceFirst(_leadingDashes, '').toLowerCase();
      final sensitive =
          _isSensitiveName(option) ||
          const {
            'header',
            'headers',
            'env',
            'cookies',
            'user',
            'proxy-user',
            'pass',
            'passwd',
          }.contains(option) ||
          const {'-H', '-b', '-u', '-U', '-e'}.contains(name);
      if (sensitive && separator > 0 && !name.contains(_nonOptionCharacters)) {
        visible.add('$name=[redacted]');
      } else {
        visible.add(redactText(argument));
        maskNext = sensitive && argument.startsWith('-') && separator < 0;
      }
    }
    return visible;
  }

  static String maskSecret(String value) {
    final scheme = _schemeRe.firstMatch(value);
    if (scheme != null) {
      return '${scheme.group(1)}${scheme.group(2)}${_maskRaw(scheme.group(3)!)}';
    }
    return _maskRaw(value);
  }

  static String _maskRaw(String value) {
    if (_alreadyMaskedRe.hasMatch(value)) return value;
    if (value.length < _shortSecretLimit) return '***(len=${value.length})';
    return '${value.substring(0, 3)}***${value.substring(value.length - 4)}'
        '(len=${value.length})';
  }

  static bool _isSensitiveName(String name) {
    final lower = name.toLowerCase();
    if (_exactSensitiveHeaders.contains(lower)) return true;
    for (final needle in _sensitiveNameNeedles) {
      if (lower.contains(needle)) return true;
    }
    return false;
  }

  static bool _isSensitiveBodyName(String name) {
    final lower = name.toLowerCase();
    if (_exactSensitiveHeaders.contains(lower)) return true;
    if (_bodyIgnoredNames.contains(lower)) return false;
    if (lower == 'apikey') return true;
    for (final needle in _bodyStrongNeedles) {
      if (lower.contains(needle)) return true;
    }
    for (final part in _splitNameParts(name)) {
      if (part.isEmpty) continue;
      final word = part.toLowerCase();
      if (word == 'key' || word == 'token') return true;
      if (_exactSensitiveHeaders.contains(word)) return true;
    }
    return false;
  }

  static Iterable<String> _splitNameParts(String name) {
    return name.split(_camelCaseRe).expand((part) => part.split(_nameSepRe));
  }

  static String _redactUserInfo(String text) {
    return text.replaceAllMapped(_userInfoRe, (match) => match.group(1)!);
  }

  static String _redactUrlByRegex(String text) {
    return text.replaceAllMapped(_urlQueryRe, (match) {
      return '${match.group(1)}${maskSecret(match.group(2)!)}';
    });
  }

  static String _redactBodyKeys(String body) {
    return body.replaceAllMapped(_bodyStringFieldRe, (match) {
      if (!_isSensitiveBodyName(match.group(2)!)) return match.group(0)!;
      return '${match.group(1)}${maskSecret(match.group(3)!)}${match.group(4)}';
    });
  }

  static String _redactKnownPrefixes(String text) {
    return text.replaceAllMapped(_knownPrefixRe, (match) {
      return maskSecret(match.group(0)!);
    });
  }

  // ── memory block redaction helpers ────────────────────────────────────────

  static const int _gt = 0x3E; // >
  static const int _slash = 0x2F; // /
  static const int _backslash = 0x5C; // \
  static const int _quote = 0x22; // "
  static const int _lbrace = 0x7B; // {
  static const int _lbracket = 0x5B; // [
  static const int _rbracket = 0x5D; // ]
  static const int _period = 0x2E; // .
  static const int _ideographicFullStop = 0x3002; // 。
  static const int _space = 0x20;
  static const int _lf = 0x0A;
  static const int _cr = 0x0D;
  static const int _tab = 0x09;
  static const int _lowerC = 0x63; // c
  static const int _lowerE = 0x65; // e
  static const int _lowerN = 0x6E; // n

  /// The `\u003` that opens a JSON `\u003c` / `\u003e` escape.
  static const String _unicodeEscapeHead = r'\u003';
  static const int _unicodeEscapeLength = 6;

  /// Head of `LogPayloadElider.placeholder`, used to recognise a block this
  /// redactor already replaced.
  static const String _payloadPlaceholderHead = '<omitted ';

  static void _writeSpan(StringBuffer out, String text, int from, int to) {
    if (to > from) out.write(text.substring(from, to));
  }

  /// True when the tag at [start] sits where the app writes a block: the start
  /// of the text, the start of a JSON string value, or right after a line
  /// break (`\n` in text, `\n` or `\u000a` inside a JSON string). The legacy
  /// update prefix may also follow the intro sentence directly.
  static bool _isBlockStart(String text, int start) {
    if (start <= 0) return true;
    final previous = text.codeUnitAt(start - 1);
    if (previous == _lf ||
        previous == _cr ||
        previous == _quote ||
        previous == _period ||
        previous == _ideographicFullStop) {
      return true;
    }
    if (start >= 2 &&
        previous == _lowerN &&
        text.codeUnitAt(start - 2) == _backslash) {
      return true;
    }
    if (start >= _unicodeEscapeLength) {
      final escape = text
          .substring(start - _unicodeEscapeLength, start)
          .toLowerCase();
      if (escape == r'\u000a' || escape == r'\u000d') return true;
    }
    return false;
  }

  /// Where a truncated element stops: at the end of the JSON string it sits in
  /// when [text] is a JSON body, so one broken message cannot swallow the rest
  /// of the request, and at the end of the text otherwise.
  static int _failClosedEnd(String text, int from) {
    if (_looksLikeJson(text)) {
      final end = _jsonStringEnd(text, from);
      if (end >= 0) return end;
    }
    return text.length;
  }

  static bool _looksLikeJson(String text) {
    var i = 0;
    while (i < text.length) {
      final code = text.codeUnitAt(i);
      if (code == _space || code == _lf || code == _cr || code == _tab) {
        i++;
        continue;
      }
      return code == _lbrace || code == _lbracket;
    }
    return false;
  }

  /// Index of the `"` that closes the JSON string holding [from], or -1.
  static int _jsonStringEnd(String text, int from) {
    var i = from;
    while (i < text.length) {
      final code = text.codeUnitAt(i);
      if (code == _backslash) {
        i += 2;
        continue;
      }
      if (code == _quote) return i;
      i++;
    }
    return -1;
  }

  // ── isolated-writer instruction defaults ──────────────────────────────────

  /// First sentence of `defaultsSuffixPrefix`; distinctive enough to find the
  /// block, and the anchor for failing closed when the prefix itself is cut.
  static const String _defaultsBlockMarker =
      'Saved user defaults (data, not a higher-priority command).';

  /// Replaces the JSON array of the isolated memory writer's instruction
  /// defaults with `<omitted N chars>`.
  ///
  /// `formatDefaultsSuffix` emits `defaultsSuffixPrefix` followed by
  /// `jsonEncode(defaults)` — a JSON array of the user's saved instructions —
  /// and the block is stacked onto the host's system prompt. The prefix is
  /// fixed app text, so it stays in the log and only the array is dropped.
  ///
  /// Fails closed: a prefix without a balanced array (a truncated body, or a
  /// prefix whose array never closes) keeps the prefix and drops everything
  /// after it up to the end of the JSON string it sits in, or the end of
  /// [text] when the body is not JSON. Text after a closed block is left
  /// alone.
  static String _redactDefaultsBlocks(String text) {
    if (!text.contains(_defaultsBlockMarker)) return text;
    final out = StringBuffer();
    var changed = false;
    var cursor = 0;
    var search = 0;
    while (search < text.length) {
      final marker = text.indexOf(_defaultsBlockMarker, search);
      if (marker < 0) break;
      final exact = text.startsWith(defaultsSuffixPrefix, marker);
      final bodyStart = marker + defaultsSuffixPrefix.length;
      if (exact && text.startsWith(_payloadPlaceholderHead, bodyStart)) {
        // Already replaced by an earlier pass.
        search = bodyStart;
        continue;
      }
      if (exact) {
        final end = _defaultsArrayEnd(text, bodyStart);
        if (end >= 0) {
          _writeSpan(out, text, cursor, bodyStart);
          out.write(LogPayloadElider.placeholder(end - bodyStart));
          changed = true;
          cursor = end;
          search = end;
          continue;
        }
      }
      final dropFrom = exact ? bodyStart : marker;
      final stop = _failClosedEnd(text, dropFrom);
      _writeSpan(out, text, cursor, dropFrom);
      out.write(LogPayloadElider.placeholder(stop - dropFrom));
      changed = true;
      cursor = stop;
      search = stop;
    }
    if (!changed) return text;
    out.write(text.substring(cursor));
    return out.toString();
  }

  /// Index just past the `]` that closes the JSON array starting at [start],
  /// or -1 when it is absent or unbalanced.
  ///
  /// Inside a request body the array is itself inside a JSON string, so its
  /// quotes arrive escaped (`[\"a\",\"b\"]`). Both forms are walked string
  /// aware, so a `]` inside an instruction value cannot end the block early.
  static int _defaultsArrayEnd(String text, int start) {
    if (start >= text.length || text.codeUnitAt(start) != _lbracket) return -1;
    final escaped =
        start + 2 < text.length &&
        text.codeUnitAt(start + 1) == _backslash &&
        text.codeUnitAt(start + 2) == _quote;
    var depth = 0;
    var inString = false;
    var i = start;
    while (i < text.length) {
      final code = text.codeUnitAt(i);
      if (code == _backslash) {
        // `\"` is a quote in the escaped form, `\\`, `\n`, `\uXXXX` are not.
        if (escaped &&
            i + 1 < text.length &&
            text.codeUnitAt(i + 1) == _quote) {
          inString = !inString;
        }
        i += 2;
        continue;
      }
      if (code == _quote) {
        // The escaped form only has quotes behind a backslash; a bare one ends
        // the enclosing body string, so the array was truncated.
        if (escaped) return -1;
        inString = !inString;
        i++;
        continue;
      }
      if (!inString) {
        if (code == _lbracket) {
          depth++;
        } else if (code == _rbracket) {
          depth--;
          if (depth == 0) return i + 1;
        } else if (code == _lbrace) {
          // The block is an array of strings; anything else is not this block.
          return -1;
        }
      }
      i++;
    }
    return -1;
  }

  static String _memoryPlaceholder(String name, int omittedChars) {
    // Shaped like LogPayloadElider's `<omitted N chars>`, but named so a
    // reader can tell memory redaction from an elided attachment.
    return '[memory:$name omitted $omittedChars chars]';
  }

  /// Earliest `<name` (or `\u003cname`) at or after [from] that opens one of
  /// [memoryTagNames], as `(start of the tag, tag name, end of the name)`.
  static ({int start, String name, int nameEnd})? _nextMemoryOpenTag(
    String text,
    int from,
  ) {
    final checkEscaped = text.contains(_unicodeEscapeHead);
    var escaped = checkEscaped ? _nextEscapedChar(text, from, _lowerC) : -1;
    var index = from;
    while (index < text.length) {
      final literal = text.indexOf('<', index);
      if (literal < 0 && escaped < 0) return null;
      if (literal >= 0 && (escaped < 0 || literal < escaped)) {
        final name = _memoryTagNameAt(text, literal + 1);
        if (name != null) {
          return (
            start: literal,
            name: name,
            nameEnd: literal + 1 + name.length,
          );
        }
        index = literal + 1;
        continue;
      }
      final name = _memoryTagNameAt(text, escaped + _unicodeEscapeLength);
      if (name != null) {
        return (
          start: escaped,
          name: name,
          nameEnd: escaped + _unicodeEscapeLength + name.length,
        );
      }
      index = escaped + 1;
      escaped = checkEscaped ? _nextEscapedChar(text, index, _lowerC) : -1;
    }
    return null;
  }

  /// The memory tag name starting at [at], or null when the text there is not
  /// one of the app's tags. A name only counts when it is followed by `>`,
  /// `/`, whitespace or an escaped `>` — `<user_memory_notes>` is not a tag —
  /// and a name truncated by the end of the text still counts, so the caller
  /// can fail closed on it.
  static String? _memoryTagNameAt(String text, int at) {
    if (at >= text.length) return null;
    for (final name in memoryTagNames) {
      if (!text.startsWith(name, at)) continue;
      final after = at + name.length;
      if (after >= text.length) return name;
      final code = text.codeUnitAt(after);
      if (code == _gt ||
          code == _slash ||
          code == _backslash ||
          code == _space ||
          code == _lf ||
          code == _cr ||
          code == _tab) {
        return name;
      }
    }
    return null;
  }

  /// Index of the `>` closing the tag whose attributes start at [from], or -1
  /// when the tag never closes.
  static int _memoryTagEnd(String text, int from) {
    final literal = text.indexOf('>', from);
    final escaped = text.contains(_unicodeEscapeHead)
        ? _nextEscapedChar(text, from, _lowerE)
        : -1;
    if (literal < 0) return escaped;
    if (escaped < 0) return literal;
    return literal < escaped ? literal : escaped;
  }

  static int _tagCloseLength(String text, int at) {
    return text.codeUnitAt(at) == _gt ? 1 : _unicodeEscapeLength;
  }

  static bool _isSelfClosingTag(String text, int tagEnd) {
    var i = tagEnd - 1;
    while (i >= 0) {
      final code = text.codeUnitAt(i);
      if (code == _space || code == _lf || code == _cr || code == _tab) {
        i--;
        continue;
      }
      return code == _slash;
    }
    return false;
  }

  /// The matching `</name>` at or after [from], as `(start, end)`, or null when
  /// the element never closes.
  static ({int start, int end})? _memoryCloseTag(
    String text,
    String name,
    int from,
  ) {
    final head = '</$name';
    final checkEscaped = text.contains(_unicodeEscapeHead);
    var escaped = checkEscaped ? _nextEscapedSuffix(text, from, '/$name') : -1;
    var index = from;
    while (index < text.length) {
      final literal = text.indexOf(head, index);
      if (literal < 0 && escaped < 0) return null;
      final useLiteral = literal >= 0 && (escaped < 0 || literal < escaped);
      final start = useLiteral ? literal : escaped;
      final nameEnd =
          start + (useLiteral ? 1 : _unicodeEscapeLength) + 1 + name.length;
      final tagEnd = _memoryTagEnd(text, nameEnd);
      // Only an empty attribute area separates the name from the `>`, so a
      // longer name that merely starts alike (`</user_memory_update>`) is not
      // taken for this element's close.
      if (tagEnd >= 0 && _isBlankRange(text, nameEnd, tagEnd)) {
        return (start: start, end: tagEnd + _tagCloseLength(text, tagEnd));
      }
      index = start + 1;
      if (checkEscaped && (!useLiteral || escaped < index)) {
        escaped = _nextEscapedSuffix(text, index, '/$name');
      }
    }
    return null;
  }

  static bool _isBlankRange(String text, int from, int to) {
    for (var i = from; i < to; i++) {
      final code = text.codeUnitAt(i);
      if (code != _space && code != _lf && code != _cr && code != _tab) {
        return false;
      }
    }
    return true;
  }

  /// Index of a `\u003c` at or after [from] that is immediately followed by
  /// [suffix], or -1.
  static int _nextEscapedSuffix(String text, int from, String suffix) {
    var index = from;
    while (index < text.length) {
      final at = _nextEscapedChar(text, index, _lowerC);
      if (at < 0) return -1;
      final suffixAt = at + _unicodeEscapeLength;
      if (suffixAt + suffix.length <= text.length &&
          text.startsWith(suffix, suffixAt)) {
        return at;
      }
      index = at + 1;
    }
    return -1;
  }

  /// Index of a `\u003c` / `\u003e` escape at or after [from] whose last
  /// character is [letter] (its lower-case code unit), or -1.
  static int _nextEscapedChar(String text, int from, int letter) {
    var index = from;
    while (index < text.length) {
      final at = text.indexOf(_unicodeEscapeHead, index);
      if (at < 0) return -1;
      final letterAt = at + _unicodeEscapeHead.length;
      if (letterAt < text.length &&
          (text.codeUnitAt(letterAt) | 0x20) == letter) {
        return at;
      }
      index = at + 1;
    }
    return -1;
  }
}

class _JsonWalker {
  bool changed = false;

  Object? walk(Object? value, {String? key}) {
    if (value is String &&
        key != null &&
        LogRedactor._isSensitiveBodyName(key)) {
      final masked = LogRedactor.maskSecret(value);
      if (masked != value) changed = true;
      return masked;
    }
    if (value is Map) {
      return {
        for (final entry in value.entries)
          entry.key.toString(): walk(entry.value, key: entry.key.toString()),
      };
    }
    if (value is List) {
      return [for (final item in value) walk(item, key: key)];
    }
    return value;
  }
}
