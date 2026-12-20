/// Pure, deterministic contradiction detection between persisted memory
/// statements.
///
/// The detector is intentionally conservative. It reports a conflict only when
/// a bounded structural transformation makes the two statements identical and
/// the result cannot be explained by a compatible qualifier, a question, a
/// double negation or an observation. There is no fuzzy similarity, no model
/// call and no I/O.
library;

enum MemoryConflictReason { negation, oppositeValue, languageChoice }

final class MemoryConflictMatch {
  const MemoryConflictMatch({required this.existingText, required this.reason});

  /// The existing statement exactly as supplied by the caller, so a caller can
  /// target the exact stored row without re-normalizing it.
  final String existingText;

  final MemoryConflictReason reason;

  /// Stable identifier suitable for persistence or structured logging.
  String get reasonCode => reason.name;
}

/// Returns a high-confidence contradiction between [existing] and [candidate].
///
/// Returns `null` for exact duplicates (after safe normalization), compatible
/// qualifiers, observations, questions, unrelated topics, different
/// subjects/objects and any uncertain case. Failing open (`null`) is preferred
/// over reporting a false conflict.
MemoryConflictMatch? detectMemoryConflict({
  required String existing,
  required String candidate,
}) {
  final existingText = _normalize(existing);
  final candidateText = _normalize(candidate);
  if (existingText.isEmpty || candidateText.isEmpty) return null;
  if (existingText == candidateText) return null;
  if (_isQuestionLike(existing) || _isQuestionLike(candidate)) return null;
  if (_hasAmbiguousConstruction(existingText) ||
      _hasAmbiguousConstruction(candidateText)) {
    return null;
  }
  if (_isEpisodic(existingText) || _isEpisodic(candidateText)) return null;

  if (_hasNegationConflict(existingText, candidateText)) {
    return MemoryConflictMatch(
      existingText: existing,
      reason: MemoryConflictReason.negation,
    );
  }
  if (_hasOppositePredicateConflict(existingText, candidateText)) {
    return MemoryConflictMatch(
      existingText: existing,
      reason: MemoryConflictReason.oppositeValue,
    );
  }
  if (_hasLanguageChoiceConflict(existingText, candidateText)) {
    return MemoryConflictMatch(
      existingText: existing,
      reason: MemoryConflictReason.languageChoice,
    );
  }
  return null;
}

bool _isAsciiDigit(int rune) => rune >= 0x30 && rune <= 0x39;

bool _isWhitespace(int rune) =>
    rune == 0x20 ||
    rune == 0x09 ||
    rune == 0x0A ||
    rune == 0x0D ||
    rune == 0xA0 ||
    rune == 0x3000;

bool _isCjkRune(int rune) =>
    (rune >= 0x3400 && rune <= 0x4DBF) ||
    (rune >= 0x4E00 && rune <= 0x9FFF) ||
    (rune >= 0xF900 && rune <= 0xFAFF) ||
    (rune >= 0x3040 && rune <= 0x30FF) ||
    (rune >= 0xAC00 && rune <= 0xD7AF) ||
    (rune >= 0x20000 && rune <= 0x2FA1F);

/// Sentence punctuation that does not carry meaning for the structural checks
/// here. Symbols that can belong to code or numbers (`_`, `-`, `/`, `+`, `#`,
/// `%`, `=`, `<`, `>`, `&`, `*`, `$`, `@`, `\`, `|`, `^`, `~`, `` ` ``) are
/// deliberately preserved.
bool _isIgnorablePunctuation(int rune) {
  switch (rune) {
    case 0x2E: // .
    case 0x2C: // ,
    case 0x21: // !
    case 0x3F: // ?
    case 0x3B: // ;
    case 0x3A: // :
    case 0x22: // "
    case 0x28: // (
    case 0x29: // )
    case 0x5B: // [
    case 0x5D: // ]
    case 0x7B: // {
    case 0x7D: // }
    case 0x3001: // 、
    case 0x3002: // 。
    case 0x2026: // …
    case 0x2014: // —
    case 0x2013: // –
    case 0x201C: // “
    case 0x201D: // ”
    case 0x2018: // ‘
    case 0x2019: // ’
    case 0x300A: // 《
    case 0x300B: // 》
    case 0x300C: // 「
    case 0x300D: // 」
    case 0x300E: // 『
    case 0x300F: // 』
    case 0x3010: // 【
    case 0x3011: // 】
    case 0x3014: // 〔
    case 0x3015: // 〕
      return true;
  }
  return false;
}

String _foldFullWidth(String input) {
  final buffer = StringBuffer();
  for (final rune in input.runes) {
    if (rune >= 0xFF01 && rune <= 0xFF5E) {
      buffer.writeCharCode(rune - 0xFEE0);
    } else {
      buffer.writeCharCode(rune);
    }
  }
  return buffer.toString();
}

/// Safe normalization: fold full-width ASCII, lowercase, normalize curly
/// apostrophes, collapse whitespace, drop sentence punctuation and remove
/// whitespace between CJK characters. Digits, decimal separators, code symbols
/// and negation characters are never merged or dropped. Period/comma/colon
/// surrounded by digits are kept so `1.5`, `1,000` and `10:30` never collapse
/// into a different number.
String _normalize(String input) {
  final source = _foldFullWidth(
    input.trim(),
  ).toLowerCase().replaceAll('\u2019', "'").replaceAll('\u2018', "'");
  final runes = source.runes.toList();
  final units = <int>[];
  var pendingSpace = false;
  for (var i = 0; i < runes.length; i++) {
    final rune = runes[i];
    if (_isWhitespace(rune)) {
      pendingSpace = true;
      continue;
    }
    if (_isIgnorablePunctuation(rune)) {
      final previous = i > 0 ? runes[i - 1] : null;
      final next = i + 1 < runes.length ? runes[i + 1] : null;
      final insideNumber =
          (rune == 0x2E || rune == 0x2C || rune == 0x3A) &&
          previous != null &&
          next != null &&
          _isAsciiDigit(previous) &&
          _isAsciiDigit(next);
      if (!insideNumber) {
        pendingSpace = true;
        continue;
      }
    }
    if (pendingSpace && units.isNotEmpty) {
      final previous = units.last;
      if (!(_isCjkRune(previous) && _isCjkRune(rune))) {
        units.add(0x20);
      }
    }
    units.add(rune);
    pendingSpace = false;
  }
  return String.fromCharCodes(units);
}

String _removeSpan(String text, int start, int end) =>
    _removeSpanWith(text, start, end, '');

String _removeSpanWith(String text, int start, int end, String replacement) =>
    _normalize(text.substring(0, start) + replacement + text.substring(end));

bool _isQuestionLike(String text) {
  final trimmed = text.trimRight();
  if (trimmed.endsWith('?') ||
      trimmed.endsWith('？') ||
      trimmed.endsWith('吗') ||
      trimmed.endsWith('呢') ||
      trimmed.endsWith('吧')) {
    return true;
  }
  final normalized = _normalize(text);
  if (!_leadingQuestion.hasMatch(normalized)) return false;
  return !_leadingNegation.hasMatch(normalized);
}

final _leadingQuestion = RegExp(
  r'^(?:do|does|did|can|could|will|would|should|is|are|was|were|am|have|has|what|why|how|when|where|who|which)\b',
);

final _leadingNegation = RegExp(
  r"^(?:(?:do|does|did|can|could|will|would|should|is|are|was|were|have|has)\s+not|"
  r"don't|doesn't|didn't|can't|cannot|won't|isn't|aren't|wasn't|weren't|haven't|hasn't)\b",
);

const _zhAmbiguous = <String>[
  '不仅',
  '不但',
  '不只',
  '不光',
  '不单',
  '不独',
  '非但',
  '不止',
  '不惟',
  '不唯',
  '不一定',
  '不见得',
  '未必',
  '有没有',
  '是不是',
  '能不能',
  '会不会',
  '要不要',
  '用不用',
  '好不好',
  '行不行',
  '可不可以',
  '喜不喜欢',
  '讨不讨厌',
  '愿不愿意',
  '想不想',
  '需不需要',
  '不得不',
  '不能不',
  '不会不',
  '不是不',
  '并非不',
  '不可不',
  '不可能不',
  '没有不',
  '没用',
  '无论',
  '不论',
  '不管',
  '差不多',
  '了不起',
];

final _enAmbiguous = RegExp(
  r"\b(?:not only|not just|not merely|not simply|not necessarily|"
  r"not exclusively|not to mention|not even|never mind|no doubt|"
  r"cannot help but|can't help but|couldn't help but|not a single)\b|"
  r"\b(?:not|never|no)\b(?:\s+[a-z']+){0,2}\s+\b(?:not|never|nothing|nobody|nowhere|none|neither|nor)\b",
);

bool _hasAmbiguousConstruction(String normalized) {
  for (final phrase in _zhAmbiguous) {
    if (normalized.contains(phrase)) return true;
  }
  return _enAmbiguous.hasMatch(normalized);
}

final _durableTimeMarker = RegExp(
  r'以后|今后|从今以后|从今天起|从今天开始|从现在起|从此刻起|往后|之后默认|'
  r'\b(?:from now on|going forward|from today|from now)\b',
);

final _ezhEpisodic = RegExp(
  r'这次|此次|本轮|本次|这一轮|这个回答|这条回复|刚才|刚刚|今天|今晚|昨天|暂时|临时|仅此一次|这一条',
);

final _enEpisodic = RegExp(
  r'\b(?:this time|this turn|this reply|this response|this answer|today|'
  r'tonight|yesterday|just now|right now|at the moment|for now|temporarily|'
  r'this once|just this once|in this chat)\b',
);

bool _isEpisodic(String normalized) {
  if (_durableTimeMarker.hasMatch(normalized)) return false;
  return _ezhEpisodic.hasMatch(normalized) || _enEpisodic.hasMatch(normalized);
}

final class _Span {
  const _Span(this.start, this.end, this.text);

  final int start;
  final int end;
  final String text;
}

/// Negative adverbs whose whole phrase is the negator. Compound modal words
/// such as 不要/不能 keep only 不 as the negator so "我要..." / "我能..." stays
/// the positive frame.
final _zhNegation = RegExp(
  '从来没有|从来没|从来不|从不|从未|绝不|永不|永远不|绝对不|千万不要|千万别|'
  '并没有|并没|再也不|不再|不要|没有|没|勿|不',
);

const _zhBiePrefixes = <String>[
  '你们以后',
  '我们以后',
  '你以后',
  '您以后',
  '以后',
  '之后',
  '千万',
  '我们',
  '咱们',
  '你们',
  '你',
  '您',
  '请',
  '可',
  '都',
  '也',
  '就',
  '还是',
  '再',
  '永远',
];

const _zhBieNextBlocked = <String>[
  '人',
  '的',
  '处',
  '墅',
  '扭',
  '离',
  '名',
  '称',
  '国',
  '区',
  '级',
  '种',
  '类',
  '样',
  '致',
  '个',
  '字',
  '号',
];

List<_Span> _zhBieSpans(String text) {
  final spans = <_Span>[];
  for (var i = 0; i < text.length; i++) {
    if (text.codeUnitAt(i) != 0x522B) continue; // 别
    var prefixOk = i == 0;
    if (!prefixOk) {
      final before = text.substring(0, i);
      for (final prefix in _zhBiePrefixes) {
        if (before.endsWith(prefix)) {
          prefixOk = true;
          break;
        }
      }
    }
    if (!prefixOk) continue;
    if (i + 1 < text.length) {
      final after = text.substring(i + 1);
      var blocked = false;
      for (final next in _zhBieNextBlocked) {
        if (after.startsWith(next)) {
          blocked = true;
          break;
        }
      }
      if (blocked) continue;
    }
    spans.add(_Span(i, i + 1, '别'));
  }
  return spans;
}

List<_Span> _zhPrimaryNegationSpans(String text) => [
  for (final match in _zhNegation.allMatches(text))
    _Span(match.start, match.end, match.group(0)!),
];

List<_Span> _zhMarkerSpans(String text) {
  final spans = _zhPrimaryNegationSpans(text);
  for (final span in _zhBieSpans(text)) {
    if (spans.any(
      (prior) => span.start < prior.end && prior.start < span.end,
    )) {
      continue;
    }
    spans.add(span);
  }
  spans.sort((a, b) => a.start.compareTo(b.start));
  return spans;
}

final _enAuxNegation = RegExp(
  r'\b(?:do|does|did|can|could|will|would|should|must|need|is|are|was|were|have|has|had)\s+not\b',
);

final _enSingleNegation = RegExp(
  r"\b(?:don't|doesn't|didn't|can't|cannot|won't|wouldn't|shouldn't|couldn't|"
  r"mustn't|needn't|isn't|aren't|wasn't|weren't|haven't|hasn't|hadn't|"
  r'dont|doesnt|didnt|cant|wont|isnt|arent|wasnt|werent|shouldnt|wouldnt|'
  r'couldnt|havent|hasnt|hadnt|mustnt|neednt|never|not)\b',
);

final _enPrimaryNegation = RegExp(
  r"\b(?:(?:do|does|did|can|could|will|would|should|must|need|is|are|was|were|have|has|had)\s+not|"
  r"don't|doesn't|didn't|can't|cannot|won't|wouldn't|shouldn't|couldn't|"
  r"mustn't|needn't|isn't|aren't|wasn't|weren't|haven't|hasn't|hadn't|"
  r'dont|doesnt|didnt|cant|wont|isnt|arent|wasnt|werent|shouldnt|wouldnt|'
  r'couldnt|havent|hasnt|hadnt|mustnt|neednt|never|not)\b',
);

int _negationCount(String normalized) =>
    _zhMarkerSpans(normalized).length +
    _enPrimaryNegation.allMatches(normalized).length;

List<String> _zhNegationResiduals(String text) {
  final residuals = <String>{};
  final occupied = <_Span>[];
  for (final span in _zhPrimaryNegationSpans(text)) {
    occupied.add(span);
    residuals.add(_removeSpan(text, span.start, span.end));
    if (span.text.length > 1 && span.text.startsWith('不')) {
      residuals.add(_removeSpan(text, span.start, span.start + 1));
    }
  }
  for (final span in _zhBieSpans(text)) {
    if (occupied.any(
      (prior) => span.start < prior.end && prior.start < span.end,
    )) {
      continue;
    }
    residuals.add(_removeSpan(text, span.start, span.end));
  }
  residuals.remove('');
  return residuals.toList();
}

const _englishPositiveForms = <String, String>{
  "don't": 'do',
  'doesn\'t': 'does',
  "didn't": 'did',
  "can't": 'can',
  'cannot': 'can',
  "won't": 'will',
  "wouldn't": 'would',
  "shouldn't": 'should',
  "couldn't": 'could',
  "mustn't": 'must',
  "needn't": 'need',
  "isn't": 'is',
  "aren't": 'are',
  "wasn't": 'was',
  "weren't": 'were',
  "haven't": 'have',
  "hasn't": 'has',
  "hadn't": 'had',
  'dont': 'do',
  'doesnt': 'does',
  'didnt': 'did',
  'cant': 'can',
  'wont': 'will',
  'isnt': 'is',
  'arent': 'are',
  'wasnt': 'was',
  'werent': 'were',
  'shouldnt': 'should',
  'wouldnt': 'would',
  'couldnt': 'could',
  'havent': 'have',
  'hasnt': 'has',
  'hadnt': 'had',
  'mustnt': 'must',
  'neednt': 'need',
};

List<String> _englishNegationResiduals(String text) {
  final residuals = <String>{};
  for (final match in _enAuxNegation.allMatches(text)) {
    residuals.add(_removeSpan(text, match.start, match.end));
  }
  for (final match in _enSingleNegation.allMatches(text)) {
    residuals.add(_removeSpan(text, match.start, match.end));
    final token = match.group(0)!;
    final positive = _englishPositiveForms[token];
    if (positive != null) {
      residuals.add(_removeSpanWith(text, match.start, match.end, positive));
    }
  }
  residuals.remove('');
  return residuals.toList();
}

bool _hasNegationConflict(String existing, String candidate) {
  final existingCount = _negationCount(existing);
  final candidateCount = _negationCount(candidate);
  if (!((existingCount == 1 && candidateCount == 0) ||
      (existingCount == 0 && candidateCount == 1))) {
    return false;
  }
  final negated = existingCount == 1 ? existing : candidate;
  final positive = existingCount == 1 ? candidate : existing;
  final residuals = <String>{
    ..._zhNegationResiduals(negated),
    ..._englishNegationResiduals(negated),
  };
  for (final residual in residuals) {
    if (residual != positive) continue;
    // A one-character residual is too easy to collide by accident; require a
    // substantial frame once the negator is removed.
    if (residual.runes.length < 2) continue;
    if (_negationCount(residual) != 0) continue;
    return true;
  }
  return false;
}

final class _TermDef {
  const _TermDef(this.term, this.group, this.side);

  final String term;
  final String group;
  final int side;
}

const List<_TermDef> _predicateDefs = <_TermDef>[
  // liking vs disliking
  _TermDef('喜欢', 'like', 0),
  _TermDef('喜爱', 'like', 0),
  _TermDef('热爱', 'like', 0),
  _TermDef('偏好', 'like', 0),
  _TermDef('钟爱', 'like', 0),
  _TermDef('偏爱', 'like', 0),
  _TermDef('like', 'like', 0),
  _TermDef('likes', 'like', 0),
  _TermDef('liked', 'like', 0),
  _TermDef('love', 'like', 0),
  _TermDef('loves', 'like', 0),
  _TermDef('loved', 'like', 0),
  _TermDef('enjoy', 'like', 0),
  _TermDef('enjoys', 'like', 0),
  _TermDef('enjoyed', 'like', 0),
  _TermDef('adore', 'like', 0),
  _TermDef('adores', 'like', 0),
  _TermDef('讨厌', 'like', 1),
  _TermDef('厌恶', 'like', 1),
  _TermDef('反感', 'like', 1),
  _TermDef('憎恨', 'like', 1),
  _TermDef('痛恨', 'like', 1),
  _TermDef('嫌弃', 'like', 1),
  _TermDef('hate', 'like', 1),
  _TermDef('hates', 'like', 1),
  _TermDef('hated', 'like', 1),
  _TermDef('dislike', 'like', 1),
  _TermDef('dislikes', 'like', 1),
  _TermDef('disliked', 'like', 1),
  _TermDef('detest', 'like', 1),
  _TermDef('detests', 'like', 1),
  _TermDef('detested', 'like', 1),
  _TermDef('loathe', 'like', 1),
  _TermDef('loathes', 'like', 1),
  _TermDef('loathed', 'like', 1),
  _TermDef('despise', 'like', 1),
  _TermDef('despises', 'like', 1),
  _TermDef('despised', 'like', 1),
  _TermDef('resent', 'like', 1),
  _TermDef('resents', 'like', 1),
  _TermDef('resented', 'like', 1),
  // preference/priority vs avoidance
  _TermDef('优先', 'prefer', 0),
  _TermDef('首选', 'prefer', 0),
  _TermDef('倾向于', 'prefer', 0),
  _TermDef('prefer', 'prefer', 0),
  _TermDef('prefers', 'prefer', 0),
  _TermDef('preferred', 'prefer', 0),
  _TermDef('preferring', 'prefer', 0),
  _TermDef('preference', 'prefer', 0),
  _TermDef('preferences', 'prefer', 0),
  _TermDef('prioritize', 'prefer', 0),
  _TermDef('prioritizes', 'prefer', 0),
  _TermDef('prioritized', 'prefer', 0),
  _TermDef('prioritise', 'prefer', 0),
  _TermDef('prioritises', 'prefer', 0),
  _TermDef('prioritised', 'prefer', 0),
  _TermDef('favor', 'prefer', 0),
  _TermDef('favors', 'prefer', 0),
  _TermDef('favored', 'prefer', 0),
  _TermDef('favour', 'prefer', 0),
  _TermDef('favours', 'prefer', 0),
  _TermDef('favoured', 'prefer', 0),
  _TermDef('避免', 'prefer', 1),
  _TermDef('避开', 'prefer', 1),
  _TermDef('回避', 'prefer', 1),
  _TermDef('avoid', 'prefer', 1),
  _TermDef('avoids', 'prefer', 1),
  _TermDef('avoided', 'prefer', 1),
  _TermDef('avoiding', 'prefer', 1),
  _TermDef('shun', 'prefer', 1),
  _TermDef('shuns', 'prefer', 1),
  _TermDef('shunned', 'prefer', 1),
  // allow vs forbid
  _TermDef('允许', 'allow', 0),
  _TermDef('准许', 'allow', 0),
  _TermDef('许可', 'allow', 0),
  _TermDef('容许', 'allow', 0),
  _TermDef('allow', 'allow', 0),
  _TermDef('allows', 'allow', 0),
  _TermDef('allowed', 'allow', 0),
  _TermDef('allowing', 'allow', 0),
  _TermDef('permit', 'allow', 0),
  _TermDef('permits', 'allow', 0),
  _TermDef('permitted', 'allow', 0),
  _TermDef('permitting', 'allow', 0),
  _TermDef('authorize', 'allow', 0),
  _TermDef('authorizes', 'allow', 0),
  _TermDef('authorized', 'allow', 0),
  _TermDef('authorise', 'allow', 0),
  _TermDef('authorises', 'allow', 0),
  _TermDef('authorised', 'allow', 0),
  _TermDef('禁止', 'allow', 1),
  _TermDef('不准', 'allow', 1),
  _TermDef('不允许', 'allow', 1),
  _TermDef('严禁', 'allow', 1),
  _TermDef('不容许', 'allow', 1),
  _TermDef('不许可', 'allow', 1),
  _TermDef('forbid', 'allow', 1),
  _TermDef('forbids', 'allow', 1),
  _TermDef('forbade', 'allow', 1),
  _TermDef('forbidden', 'allow', 1),
  _TermDef('forbidding', 'allow', 1),
  _TermDef('prohibit', 'allow', 1),
  _TermDef('prohibits', 'allow', 1),
  _TermDef('prohibited', 'allow', 1),
  _TermDef('prohibiting', 'allow', 1),
  _TermDef('ban', 'allow', 1),
  _TermDef('bans', 'allow', 1),
  _TermDef('banned', 'allow', 1),
  _TermDef('banning', 'allow', 1),
  _TermDef('disallow', 'allow', 1),
  _TermDef('disallows', 'allow', 1),
  _TermDef('disallowed', 'allow', 1),
  _TermDef('disallowing', 'allow', 1),
  // enable vs disable
  _TermDef('开启', 'enable', 0),
  _TermDef('启用', 'enable', 0),
  _TermDef('打开', 'enable', 0),
  _TermDef('激活', 'enable', 0),
  _TermDef('enable', 'enable', 0),
  _TermDef('enables', 'enable', 0),
  _TermDef('enabled', 'enable', 0),
  _TermDef('enabling', 'enable', 0),
  _TermDef('activate', 'enable', 0),
  _TermDef('activates', 'enable', 0),
  _TermDef('activated', 'enable', 0),
  _TermDef('activating', 'enable', 0),
  _TermDef('turn on', 'enable', 0),
  _TermDef('turns on', 'enable', 0),
  _TermDef('turned on', 'enable', 0),
  _TermDef('turning on', 'enable', 0),
  _TermDef('关闭', 'enable', 1),
  _TermDef('停用', 'enable', 1),
  _TermDef('禁用', 'enable', 1),
  _TermDef('关掉', 'enable', 1),
  _TermDef('disable', 'enable', 1),
  _TermDef('disables', 'enable', 1),
  _TermDef('disabled', 'enable', 1),
  _TermDef('disabling', 'enable', 1),
  _TermDef('deactivate', 'enable', 1),
  _TermDef('deactivates', 'enable', 1),
  _TermDef('deactivated', 'enable', 1),
  _TermDef('deactivating', 'enable', 1),
  _TermDef('turn off', 'enable', 1),
  _TermDef('turns off', 'enable', 1),
  _TermDef('turned off', 'enable', 1),
  _TermDef('turning off', 'enable', 1),
  // always vs never
  _TermDef('总是', 'always', 0),
  _TermDef('始终', 'always', 0),
  _TermDef('一直', 'always', 0),
  _TermDef('永远', 'always', 0),
  _TermDef('一向', 'always', 0),
  _TermDef('向来', 'always', 0),
  _TermDef('always', 'always', 0),
  _TermDef('forever', 'always', 0),
  _TermDef('从不', 'always', 1),
  _TermDef('从未', 'always', 1),
  _TermDef('从来不', 'always', 1),
  _TermDef('从来没', 'always', 1),
  _TermDef('从来没有', 'always', 1),
  _TermDef('绝不', 'always', 1),
  _TermDef('永不', 'always', 1),
  _TermDef('never', 'always', 1),
  // agree/support vs oppose/reject
  _TermDef('支持', 'support', 0),
  _TermDef('赞成', 'support', 0),
  _TermDef('赞同', 'support', 0),
  _TermDef('同意', 'support', 0),
  _TermDef('接受', 'support', 0),
  _TermDef('support', 'support', 0),
  _TermDef('supports', 'support', 0),
  _TermDef('supported', 'support', 0),
  _TermDef('supporting', 'support', 0),
  _TermDef('endorse', 'support', 0),
  _TermDef('endorses', 'support', 0),
  _TermDef('endorsed', 'support', 0),
  _TermDef('approve', 'support', 0),
  _TermDef('approves', 'support', 0),
  _TermDef('approved', 'support', 0),
  _TermDef('agree', 'support', 0),
  _TermDef('agrees', 'support', 0),
  _TermDef('agreed', 'support', 0),
  _TermDef('accept', 'support', 0),
  _TermDef('accepts', 'support', 0),
  _TermDef('accepted', 'support', 0),
  _TermDef('反对', 'support', 1),
  _TermDef('抵制', 'support', 1),
  _TermDef('抗拒', 'support', 1),
  _TermDef('拒绝', 'support', 1),
  _TermDef('oppose', 'support', 1),
  _TermDef('opposes', 'support', 1),
  _TermDef('opposed', 'support', 1),
  _TermDef('opposing', 'support', 1),
  _TermDef('reject', 'support', 1),
  _TermDef('rejects', 'support', 1),
  _TermDef('rejected', 'support', 1),
  _TermDef('rejecting', 'support', 1),
  _TermDef('resist', 'support', 1),
  _TermDef('resists', 'support', 1),
  _TermDef('resisted', 'support', 1),
  _TermDef('disagree', 'support', 1),
  _TermDef('disagrees', 'support', 1),
  _TermDef('disagreed', 'support', 1),
];

final class _CompiledTerm {
  _CompiledTerm(this.def)
    : ascii = def.term.codeUnits.every((unit) => unit < 0x80),
      pattern = def.term.codeUnits.every((unit) => unit < 0x80)
          ? RegExp(
              '\\b${def.term.split(' ').map(RegExp.escape).join(r'\s+')}\\b',
            )
          : null;

  final _TermDef def;
  final bool ascii;
  final RegExp? pattern;
}

final List<_CompiledTerm> _compiledTerms = [
  for (final def in _predicateDefs) _CompiledTerm(def),
];

final class _TermHit {
  const _TermHit(this.start, this.end, this.def);

  final int start;
  final int end;
  final _TermDef def;
}

List<_TermHit> _predicateHits(String text) {
  final raw = <_TermHit>[];
  for (final compiled in _compiledTerms) {
    final def = compiled.def;
    final pattern = compiled.pattern;
    if (pattern != null) {
      for (final match in pattern.allMatches(text)) {
        raw.add(_TermHit(match.start, match.end, def));
      }
    } else {
      var from = 0;
      while (true) {
        final index = text.indexOf(def.term, from);
        if (index < 0) break;
        raw.add(_TermHit(index, index + def.term.length, def));
        from = index + 1;
      }
    }
  }
  raw.sort((a, b) {
    final byStart = a.start.compareTo(b.start);
    if (byStart != 0) return byStart;
    final byLength = (b.end - b.start).compareTo(a.end - a.start);
    if (byLength != 0) return byLength;
    final byGroup = a.def.group.compareTo(b.def.group);
    if (byGroup != 0) return byGroup;
    return a.def.side.compareTo(b.def.side);
  });
  final accepted = <_TermHit>[];
  for (final hit in raw) {
    if (accepted.any(
      (prior) => hit.start < prior.end && prior.start < hit.end,
    )) {
      continue;
    }
    accepted.add(hit);
  }
  return accepted;
}

bool _hasOppositePredicateConflict(String existing, String candidate) {
  final existingHits = _predicateHits(existing);
  final candidateHits = _predicateHits(candidate);
  if (existingHits.length != 1 || candidateHits.length != 1) return false;
  final left = existingHits.single;
  final right = candidateHits.single;
  if (left.def.group != right.def.group) return false;
  if (left.def.side == right.def.side) return false;
  final leftResidual = _removeSpan(existing, left.start, left.end);
  final rightResidual = _removeSpan(candidate, right.start, right.end);
  if (leftResidual.isEmpty || rightResidual.isEmpty) return false;
  if (leftResidual != rightResidual) return false;
  if (_negationCount(leftResidual) != 0 || _negationCount(rightResidual) != 0) {
    return false;
  }
  return true;
}

final class _LanguageDef {
  const _LanguageDef(this.alias, this.code);

  final String alias;
  final String code;
}

const List<_LanguageDef> _languageDefs = <_LanguageDef>[
  _LanguageDef('简体中文', 'zh'),
  _LanguageDef('繁体中文', 'zh'),
  _LanguageDef('中文', 'zh'),
  _LanguageDef('汉语', 'zh'),
  _LanguageDef('华语', 'zh'),
  _LanguageDef('国语', 'zh'),
  _LanguageDef('英文', 'en'),
  _LanguageDef('英语', 'en'),
  _LanguageDef('日文', 'ja'),
  _LanguageDef('日语', 'ja'),
  _LanguageDef('韩文', 'ko'),
  _LanguageDef('韩语', 'ko'),
  _LanguageDef('朝鲜语', 'ko'),
  _LanguageDef('法文', 'fr'),
  _LanguageDef('法语', 'fr'),
  _LanguageDef('德文', 'de'),
  _LanguageDef('德语', 'de'),
  _LanguageDef('西班牙语', 'es'),
  _LanguageDef('西班牙文', 'es'),
  _LanguageDef('西语', 'es'),
  _LanguageDef('俄文', 'ru'),
  _LanguageDef('俄语', 'ru'),
  _LanguageDef('葡萄牙语', 'pt'),
  _LanguageDef('葡萄牙文', 'pt'),
  _LanguageDef('意大利语', 'it'),
  _LanguageDef('意大利文', 'it'),
  _LanguageDef('阿拉伯语', 'ar'),
  _LanguageDef('阿拉伯文', 'ar'),
  _LanguageDef('印地语', 'hi'),
  _LanguageDef('印地文', 'hi'),
  _LanguageDef('泰语', 'th'),
  _LanguageDef('泰文', 'th'),
  _LanguageDef('越南语', 'vi'),
  _LanguageDef('越南文', 'vi'),
  _LanguageDef('simplified chinese', 'zh'),
  _LanguageDef('traditional chinese', 'zh'),
  _LanguageDef('chinese', 'zh'),
  _LanguageDef('mandarin', 'zh'),
  _LanguageDef('english', 'en'),
  _LanguageDef('japanese', 'ja'),
  _LanguageDef('korean', 'ko'),
  _LanguageDef('french', 'fr'),
  _LanguageDef('german', 'de'),
  _LanguageDef('spanish', 'es'),
  _LanguageDef('russian', 'ru'),
  _LanguageDef('portuguese', 'pt'),
  _LanguageDef('italian', 'it'),
  _LanguageDef('arabic', 'ar'),
  _LanguageDef('hindi', 'hi'),
  _LanguageDef('thai', 'th'),
  _LanguageDef('vietnamese', 'vi'),
];

final class _CompiledLanguage {
  _CompiledLanguage(this.def)
    : ascii = def.alias.codeUnits.every((unit) => unit < 0x80),
      pattern = def.alias.codeUnits.every((unit) => unit < 0x80)
          ? RegExp(
              '\\b${def.alias.split(' ').map(RegExp.escape).join(r'\s+')}\\b',
            )
          : null;

  final _LanguageDef def;
  final bool ascii;
  final RegExp? pattern;
}

final List<_CompiledLanguage> _compiledLanguages = [
  for (final def in _languageDefs) _CompiledLanguage(def),
];

final class _LanguageHit {
  const _LanguageHit(this.start, this.end, this.code);

  final int start;
  final int end;
  final String code;
}

List<_LanguageHit> _languageHits(String text) {
  final raw = <_LanguageHit>[];
  for (final compiled in _compiledLanguages) {
    final pattern = compiled.pattern;
    if (pattern != null) {
      for (final match in pattern.allMatches(text)) {
        raw.add(_LanguageHit(match.start, match.end, compiled.def.code));
      }
    } else {
      final alias = compiled.def.alias;
      var from = 0;
      while (true) {
        final index = text.indexOf(alias, from);
        if (index < 0) break;
        raw.add(_LanguageHit(index, index + alias.length, compiled.def.code));
        from = index + 1;
      }
    }
  }
  raw.sort((a, b) {
    final byStart = a.start.compareTo(b.start);
    if (byStart != 0) return byStart;
    final byLength = (b.end - b.start).compareTo(a.end - a.start);
    if (byLength != 0) return byLength;
    return a.code.compareTo(b.code);
  });
  final accepted = <_LanguageHit>[];
  for (final hit in raw) {
    if (accepted.any(
      (prior) => hit.start < prior.end && prior.start < hit.end,
    )) {
      continue;
    }
    accepted.add(hit);
  }
  return accepted;
}

final _zhLanguageCue = RegExp(
  '默认|缺省|回答|回复|回覆|输出|交流|对话|沟通|表达|书写|写作|偏好|优先|'
  '一律|统一|尽量|务必|必须|应该|应当|可以|能够|需要|使用|平时|通常|一般|'
  '习惯|主要|常用|倾向于|偏向',
);

final _zhSingleYongCue = RegExp(
  r'(?:^|[我你您请都也就还要会能可再只总老先多少均皆统全])'
  r'用(?!处|法|途|品|力|心|意|户|语|词|餐|药|具|料|工|电|水|车|钱|时|地|人|事|物|完|过|了|着|得|不|没|于|作|在)',
);

final _enLanguageCue = RegExp(
  r'\b(?:default|defaults|defaulting|use|uses|using|reply|replies|replying|'
  r'respond|responds|responding|response|answer|answers|answering|output|'
  r'outputs|outputting|prefer|prefers|preferring|preference|preferences|'
  r'communicate|communicates|communicating|communication|write|writes|writing)\b',
);

bool _hasLanguageCue(String residual) {
  if (_zhLanguageCue.hasMatch(residual)) return true;
  if (_zhSingleYongCue.hasMatch(residual)) return true;
  return _enLanguageCue.hasMatch(residual);
}

bool _hasLanguageChoiceConflict(String existing, String candidate) {
  // "Don't answer in Chinese" and "Don't answer in English" can both be true,
  // so negated frames are never treated as exclusive choices.
  if (_negationCount(existing) != 0 || _negationCount(candidate) != 0) {
    return false;
  }
  final existingHits = _languageHits(existing);
  final candidateHits = _languageHits(candidate);
  if (existingHits.length != 1 || candidateHits.length != 1) return false;
  final left = existingHits.single;
  final right = candidateHits.single;
  if (left.code == right.code) return false;
  final leftResidual = _removeSpan(existing, left.start, left.end);
  final rightResidual = _removeSpan(candidate, right.start, right.end);
  if (leftResidual.isEmpty || rightResidual.isEmpty) return false;
  if (leftResidual != rightResidual) return false;
  return _hasLanguageCue(leftResidual);
}
