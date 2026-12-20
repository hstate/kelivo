import 'memory_cognition.dart';

/// R5 pure relevance rules: intent extraction, topic admission, coreference
/// handling, recent-continuity selection and budgeted whole-item assembly.
/// No storage, Flutter or clock access lives here.

final class MemoryContinuityCandidate {
  const MemoryContinuityCandidate({
    required this.stream,
    required this.title,
    required this.snippets,
    required this.updatedAtMicros,
    this.lastUserAtMicros,
    this.summary,
  });

  final String stream;
  final String title;
  final List<String> snippets;
  final String? summary;
  final int updatedAtMicros;

  /// Timestamp of the latest selected user message carrying these snippets.
  /// Falls back to the conversation update time for older callers.
  final int? lastUserAtMicros;

  int get decisionAtMicros => lastUserAtMicros ?? updatedAtMicros;
}

final class MemoryRelevantFact {
  const MemoryRelevantFact({
    required this.id,
    required this.kind,
    required this.text,
  });

  final String id;
  final String kind;
  final String text;
}

final class MemoryRelevantClaim {
  const MemoryRelevantClaim({
    required this.id,
    required this.type,
    required this.statement,
    required this.when,
    required this.exceptions,
    this.refs = const [],
  });

  final String id;
  final MemoryClaimType type;
  final String statement;
  final String when;
  final List<String> exceptions;

  /// Verified fact ids this claim cites. Used only for one-hop bounded recall
  /// after the claim itself has passed permission and evidence checks.
  final List<String> refs;
}

final class MemorySelection {
  const MemorySelection({
    required this.items,
    required this.factIds,
    required this.claimIds,
    required this.continuityStreams,
    this.clarifyHint,
    this.coreference = false,
    this.topicChange = false,
    this.coreContextCount = 0,
    this.budgetDropped = 0,
  });

  final List<String> items;
  final List<String> factIds;
  final List<String> claimIds;
  final List<String> continuityStreams;
  final String? clarifyHint;
  final bool coreference;
  final bool topicChange;

  /// Number of individual Core User Context parts inside its one item.
  final int coreContextCount;

  /// Whole items omitted because they did not fit the token budget.
  final int budgetDropped;
}

const String _coreContextPrefix =
    'Core User Context (stable background from saved memory; current '
    'request and higher-priority instructions always override): ';

const String clarifyContinuationHint =
    'Ask the user briefly which earlier discussion they mean.';

final Set<String> _enStop = {
  'the',
  'a',
  'an',
  'and',
  'or',
  'of',
  'to',
  'in',
  'on',
  'for',
  'with',
  'is',
  'are',
  'was',
  'were',
  'be',
  'been',
  'being',
  'it',
  'its',
  'this',
  'that',
  'these',
  'those',
  'we',
  'you',
  'i',
  'he',
  'she',
  'they',
  'them',
  'us',
  'me',
  'my',
  'your',
  'our',
  'their',
  'what',
  'which',
  'who',
  'how',
  'why',
  'when',
  'where',
  'do',
  'does',
  'did',
  'can',
  'could',
  'should',
  'would',
  'will',
  'shall',
  'may',
  'might',
  'about',
  'from',
  'as',
  'at',
  'by',
  'not',
  'no',
  'yes',
  'ok',
  'okay',
  'please',
  'just',
  'now',
  'then',
  'so',
  'but',
  'if',
  'also',
  'very',
  'more',
  'most',
  'some',
  'any',
  'there',
  'here',
  'have',
  'has',
  'had',
  'let',
  'lets',
  'again',
  'still',
  'one',
  'up',
  'out',
  'over',
};

final Set<String> _zhStop = {
  '这个',
  '那个',
  '这些',
  '那些',
  '什么',
  '怎么',
  '怎样',
  '一下',
  '我们',
  '你们',
  '他们',
  '她们',
  '可以',
  '然后',
  '就是',
  '不是',
  '一个',
  '继续',
  '上次',
  '之前',
  '现在',
  '问题',
  '帮我',
  '请问',
  '是否',
  '没有',
  '还是',
  '或者',
  '因为',
  '所以',
  '如果',
  '但是',
  '已经',
  '需要',
  '应该',
  '知道',
  '告诉',
  '记得',
  '刚才',
  '刚刚',
  '决定',
  '方案',
  '那个决定',
  '上一次',
  '前面',
  '关于',
  '这个决定',
  '东西',
  '事情',
  '时候',
  '地方',
  '一些',
  '有关',
  '相关',
  '一样',
  '还有',
  '其他',
};

final RegExp _fence = RegExp(r'```[\s\S]*?```');
final RegExp _inlineCode = RegExp(r'`[^`\n]*`');
final RegExp _url = RegExp(r'https?://\S+');
final RegExp _quoteLine = RegExp(r'^\s*>.*$', multiLine: true);
final RegExp _latin = RegExp(r'[A-Za-z][A-Za-z0-9]*(?:[._+#-][A-Za-z0-9]+)*');
final RegExp _version = RegExp(r'[0-9]+(?:\.[0-9]+)+');
final RegExp _han = RegExp(r'[\u4e00-\u9fff]+');

final RegExp _strongCoreferenceZh = RegExp(
  r'(刚才|刚刚|上一轮|上一条消息?|刚才那个|刚刚那个|刚刚说|刚才说|'
  r'接着刚才|继续刚才|就刚才|刚才的决定|刚才的决定)',
);
final RegExp _coreferenceZh = RegExp(
  r'(刚才|刚刚|上一条|上一轮|上次|之前那个|前面那个|前面说的|上面说的|接着|'
  r'继续刚才|继续上次|继续那个|那个决定|那个方案|那个项目|同样的决定|还是那个)',
);
final RegExp _strongCoreferenceEn = RegExp(
  r'\b(?:what we just (?:decided|discussed|said|chose)|just (?:now )?'
  r'(?:decided|said|discussed)|last (?:turn|message|reply)|the decision (?:we )?'
  r'just made)\b',
  caseSensitive: false,
);
final RegExp _coreferenceEn = RegExp(
  r'\b(what we (just )?(decided|discussed|said|chose)|just (decided|said|'
  r'discussed)|earlier (decision|plan|discussion|solution)|previous '
  r'(decision|plan|discussion|solution)|that (decision|plan|solution)|'
  r'continue (where|from|the last|the previous)|same (decision|plan|'
  r'solution)|last time)\b',
  caseSensitive: false,
);

final RegExp _topicChangeZh = RegExp(
  r'(换个话题|换一个话题|换个问题|另一件事|别的不相关|不相关的问题|不提这个|'
  r'忘记刚才|先不说这个|无关的问题|不用管刚才|不说之前)',
);
final RegExp _topicChangeEn = RegExp(
  r'\b(change (the )?topic|different (topic|question)|unrelated|'
  r'forget (that|this|the previous)|never mind (that|this)|new topic|'
  r'drop (that|this))\b',
  caseSensitive: false,
);

final RegExp _decisionMarker = RegExp(
  r'(决定|方案|选择|采用|同意|定为|结论|计划|任务|项目|确定|'
  r'decided|decision|plan|chose|chosen|solution|agreed|approach|conclusion)',
  caseSensitive: false,
);

/// Removes quoted, code and URL material so it cannot manufacture a topic hit.
String memoryIntentText(String raw) => raw
    .replaceAll(_fence, ' ')
    .replaceAll(_inlineCode, ' ')
    .replaceAll(_url, ' ')
    .replaceAll(_quoteLine, ' ')
    .trim();

bool memoryHasTopicChange(String raw) {
  final text = memoryIntentText(raw);
  return _topicChangeZh.hasMatch(text) || _topicChangeEn.hasMatch(text);
}

bool memoryIsCoreference(String raw) {
  final text = memoryIntentText(raw);
  return _coreferenceZh.hasMatch(text) || _coreferenceEn.hasMatch(text);
}

/// Strong recent reference ("刚才", "上一轮") is distinct from an ordinary
/// historical reference ("之前", "上次"): only the former may use bounded
/// recency to disambiguate between otherwise similar decisions.
bool memoryHasStrongRecentCoreference(String raw) {
  final text = memoryIntentText(raw);
  return _strongCoreferenceZh.hasMatch(text) ||
      _strongCoreferenceEn.hasMatch(text);
}

/// Strips coreference phrases so only explicit topic words remain.
String _stripCoreference(String text) =>
    text.replaceAll(_coreferenceZh, ' ').replaceAll(_coreferenceEn, ' ');

List<String> _splitCamel(String token) {
  final parts = <String>[];
  var start = 0;
  for (var i = 1; i < token.length; i++) {
    final prev = token.codeUnitAt(i - 1);
    final cur = token.codeUnitAt(i);
    final lowerToUpper =
        prev >= 0x61 && prev <= 0x7a && cur >= 0x41 && cur <= 0x5a;
    if (lowerToUpper) {
      parts.add(token.substring(start, i));
      start = i;
    }
  }
  parts.add(token.substring(start));
  return parts;
}

/// Meaningful query/unit tokens with word boundaries. English identifiers and
/// versions survive; CJK runs contribute 2- and 3-grams minus stop phrases.
Set<String> memoryTokens(String raw) {
  final text = memoryIntentText(raw);
  final tokens = <String>{};
  for (final match in _latin.allMatches(text)) {
    final original = match.group(0)!;
    final whole = original.toLowerCase();
    if (whole.length >= 2 && !_enStop.contains(whole)) tokens.add(whole);
    for (final part in _splitCamel(original)) {
      final lower = part.toLowerCase();
      if (lower.length >= 2 && !_enStop.contains(lower)) tokens.add(lower);
    }
  }
  for (final match in _version.allMatches(text)) {
    tokens.add(match.group(0)!);
  }
  for (final match in _han.allMatches(text)) {
    final run = match.group(0)!;
    if (run.length < 2) continue;
    for (var i = 0; i + 2 <= run.length; i++) {
      final bigram = run.substring(i, i + 2);
      if (!_zhStop.contains(bigram)) tokens.add(bigram);
    }
    for (var i = 0; i + 3 <= run.length; i++) {
      final trigram = run.substring(i, i + 3);
      if (!_zhStop.contains(trigram)) tokens.add(trigram);
    }
  }
  return tokens;
}

/// A token strong enough to admit a topic on its own: a Latin identifier or a
/// non-stop CJK phrase, never a single common character or stopword.
Set<String> memoryEntityTokens(String raw) {
  final text = memoryIntentText(raw);
  final entities = <String>{};
  for (final match in _latin.allMatches(text)) {
    final whole = match.group(0)!.toLowerCase();
    if (whole.length >= 2 && !_enStop.contains(whole)) entities.add(whole);
  }
  for (final match in _version.allMatches(text)) {
    entities.add(match.group(0)!);
  }
  for (final match in _han.allMatches(text)) {
    final run = match.group(0)!;
    for (var i = 0; i + 2 <= run.length; i++) {
      final bigram = run.substring(i, i + 2);
      if (!_zhStop.contains(bigram)) entities.add(bigram);
    }
  }
  return entities;
}

int _sharedCount(Set<String> a, Set<String> b) => a.intersection(b).length;

const Map<String, List<String>> _memoryConceptTerms = {
  'software': [
    '软件',
    '代码',
    '程序',
    '组件',
    '依赖',
    '函数',
    '接口',
    '开发',
    '编程',
    '动画',
    '导出',
    '读取',
    '配置',
    '脚本',
    '复用',
    '标准库',
    '框架',
    'software',
    'code',
    'program',
    'component',
    'dependency',
    'function',
    'api',
    'animation',
    'csv',
    'config',
    'script',
    'library',
    'framework',
  ],
  'beverage': [
    '饮品',
    '饮料',
    '喝的',
    '咖啡',
    '茶',
    '果汁',
    'drink',
    'beverage',
    'coffee',
    'tea',
    'juice',
  ],
  'shop': [
    '咖啡馆',
    '咖啡店',
    '门店',
    '店铺',
    '店里',
    '店面',
    '小店',
    '开店',
    'cafe',
    'coffee shop',
    'shop',
    'storefront',
  ],
  'product': [
    '招牌',
    '产品',
    '出品',
    '商品',
    '研发',
    '自研',
    '自制',
    'signature',
    'product',
    'in-house',
  ],
  'opening': ['开业', '开张', '开馆', 'opening', 'grand opening'],
  'event': [
    '活动',
    '举办',
    '来信',
    '邀请函',
    '邮寄',
    '保管',
    'event',
    'campaign',
    'invitation',
  ],
  'style': [
    '装修',
    '风格',
    '审美',
    '设计',
    '布置',
    '安静',
    '温暖',
    '网红',
    'interior',
    'decor',
    'style',
    'aesthetic',
    'design',
  ],
  'budget': ['预算', '经费', '成本', '费用', 'budget', 'cost', 'expense'],
  'pet': ['宠物', '猫', '猫咪', '橘猫', '狗', 'cat', 'dog', 'pet'],
};

final RegExp _asciiWordBoundary = RegExp(r'[a-z0-9]');

bool _containsConceptTerm(String lower, String term) {
  if (term.isEmpty) return false;
  final isAscii = term.codeUnits.every((unit) => unit < 0x80);
  if (!isAscii) return lower.contains(term);
  var from = 0;
  while (true) {
    final index = lower.indexOf(term, from);
    if (index < 0) return false;
    final before = index == 0 ? '' : lower[index - 1];
    final after = index + term.length >= lower.length
        ? ''
        : lower[index + term.length];
    if ((before.isEmpty || !_asciiWordBoundary.hasMatch(before)) &&
        (after.isEmpty || !_asciiWordBoundary.hasMatch(after))) {
      return true;
    }
    from = index + 1;
  }
}

/// Small, fixed, language-level concept anchors used only for local recall.
/// They are not an external semantic engine and never replace exact evidence.
Set<String> memoryConceptTokens(String raw) {
  final text = memoryIntentText(raw).toLowerCase();
  final concepts = <String>{};
  for (final entry in _memoryConceptTerms.entries) {
    if (entry.value.any((term) => _containsConceptTerm(text, term))) {
      concepts.add(entry.key);
    }
  }
  return concepts;
}

double memoryCandidateScore(String query, String candidate) {
  final qTokens = memoryTokens(query);
  final qEntities = memoryEntityTokens(query);
  if (candidate.trim().isEmpty) return 0;
  if (qTokens.isEmpty && memoryConceptTokens(query).isEmpty) return 0;
  final cTokens = memoryTokens(candidate);
  final cEntities = memoryEntityTokens(candidate);
  final sharedTokens = _sharedCount(qTokens, cTokens);
  final sharedEntities = _sharedCount(qEntities, cEntities);
  final sharedConcepts = _sharedCount(
    memoryConceptTokens(query),
    memoryConceptTokens(candidate),
  );
  // Topic admission requires a shared strong entity, two meaningful tokens,
  // or two complementary generic concept anchors. One broad word alone is
  // never enough.
  if (sharedEntities == 0 && sharedTokens < 2 && sharedConcepts < 2) {
    return 0;
  }
  return sharedEntities * 3.0 + sharedTokens.toDouble() + sharedConcepts * 2.5;
}

/// Conservative token estimate (CJK characters weigh one, other text a
/// quarter). Used only for whole-item budget decisions in pure selection.
int memoryEstimateTokens(String text) {
  var cjk = 0;
  var other = 0;
  for (final rune in text.runes) {
    if (rune >= 0x4e00 && rune <= 0x9fff) {
      cjk++;
    } else {
      other++;
    }
  }
  return cjk + (other + 3) ~/ 4;
}

String _dedupeKey(String text) =>
    text.trim().replaceAll(RegExp(r'\s+'), ' ').toLowerCase();

/// Extracts at most one safe continuity snippet: no code blocks, log lines,
/// credentials or stack traces; cut at a sentence boundary within [limit].
String safeContinuitySnippet(String raw, {int limit = 300}) {
  var text = raw.replaceAll(_fence, ' ').replaceAll(_inlineCode, ' ');
  final lines = <String>[];
  for (final line in text.split(RegExp(r'\r?\n'))) {
    final trimmed = line.trim();
    if (trimmed.isEmpty) continue;
    if (RegExp(
      r'(^[{}\[\]();]+$|^(def|class|function|import|SELECT|INSERT|UPDATE|'
      r'DELETE|curl|npm|flutter|git)\b|^\d{4}-\d{2}-\d{2}[ T]\d{2}:\d{2}|'
      r'^(ERROR|WARN|INFO|DEBUG|Traceback|Exception)\b|\b(password|passwd|'
      r'密码|验证码|token|api[_-]?key|secret|bearer|sk-[A-Za-z0-9]{8,})\b)',
      caseSensitive: false,
    ).hasMatch(trimmed)) {
      continue;
    }
    if (trimmed.length > 20 &&
        (trimmed.contains('{') || trimmed.contains(';')) &&
        trimmed.replaceAll(RegExp(r'[A-Za-z0-9_\s]'), '').length > 8) {
      continue;
    }
    lines.add(trimmed);
  }
  text = lines.join(' ').trim();
  if (text.isEmpty) return '';
  final runes = text.runes.toList();
  if (runes.length <= limit) return text;
  // A long user message often carries its final decision near the end. Keep
  // a bounded decision-bearing suffix instead of only the opening sentences.
  int? decisionIndex;
  for (final match in _decisionMarker.allMatches(text)) {
    decisionIndex = match.start;
  }
  if (decisionIndex != null && decisionIndex > limit ~/ 2) {
    final windowStart = decisionIndex - limit ~/ 3;
    var from = windowStart < 0 ? 0 : windowStart;
    while (from < decisionIndex && text[from].trim().isNotEmpty) {
      // Move to a nearby sentence boundary when available.
      if (from > 0 && '。！？.!?\n'.contains(text[from - 1])) break;
      from--;
    }
    var end = from + limit;
    if (end > text.length) end = text.length;
    var to = end;
    while (to > decisionIndex && to < text.length) {
      if ('。！？.!?\n'.contains(text[to - 1])) break;
      to--;
    }
    if (to - decisionIndex < limit ~/ 2) to = end;
    final suffix = text.substring(from, to).trim();
    if (suffix.isNotEmpty) {
      return from > 0 ? '…$suffix' : suffix;
    }
  }
  final head = String.fromCharCodes(runes.sublist(0, limit));
  var boundary = -1;
  for (var i = head.length - 1; i >= 0; i--) {
    final ch = head[i];
    if ('。！？.!?\n'.contains(ch)) {
      boundary = i + 1;
      break;
    }
  }
  if (boundary < limit ~/ 2) {
    for (var i = head.length - 1; i >= 0; i--) {
      if (head[i].trim().isEmpty) {
        boundary = i;
        break;
      }
    }
  }
  if (boundary <= 0) boundary = limit;
  return head.substring(0, boundary).trim();
}

final class _ContinuityPick {
  const _ContinuityPick(this.items, this.streams, this.clarify);
  final List<String> items;
  final List<String> streams;
  final String? clarify;
}

final RegExp _strongDecisionZh = RegExp(
  r'(?:^|[，,；;])\s*(?:我们|我|大家|团队|这边|双方)?\s*'
  r'(?:最后|最终|已经|已)?\s*(?:决定|敲定|选定|定下|确定(?:采用|使用|选择|不|做|把|将|要)|'
  r'采用(?:了)?|同意(?:了)?|定为)',
);
final RegExp _strongDecisionEn = RegExp(
  r'(?:^|[.;])\s*(?:we|i|the team|both of us)\s+'
  r'(?:finally\s+|have\s+|already\s+)?'
  r'(?:decided|agreed|chose|settled\s+on|went\s+with|will\s+go\s+with)\b',
  caseSensitive: false,
);
final RegExp _sentenceBreak = RegExp(r'(?<=[。！？!?])|(?<=[.])\s+|\n+');
final RegExp _questionCue = RegExp(
  r'[?？]\s*$|吗\s*$|呢\s*$|推荐|帮我|建议|分析|怎么|如何|哪些|什么|哪一?个|是否|能不能|可不可以|'
  r'\b(?:what|which|how|why|should|could|would|recommend|suggest|analyze)\b',
  caseSensitive: false,
);

double _decisionStrength(String body) {
  var best = 0.0;
  for (final rawSentence in body.split(_sentenceBreak)) {
    final sentence = rawSentence.trim();
    if (sentence.isEmpty) continue;
    final isQuestion = _questionCue.hasMatch(sentence);
    if (!isQuestion &&
        (_strongDecisionZh.hasMatch(sentence) ||
            _strongDecisionEn.hasMatch(sentence))) {
      if (sentence.length >= 8 && 3.0 > best) best = 3.0;
    } else if (_decisionMarker.hasMatch(sentence)) {
      if (0.5 > best) best = 0.5;
    }
  }
  return best;
}

double _recencyScore(int atMicros, int nowMicros) {
  final minutes = (nowMicros - atMicros) / Duration.microsecondsPerMinute;
  final clamped = minutes < 0 ? 0.0 : minutes;
  return 4.0 / (1.0 + clamped / 15.0);
}

_ContinuityPick _selectContinuity({
  required String query,
  required List<MemoryContinuityCandidate> candidates,
  required bool topicChange,
  required bool coreference,
  int? nowMicros,
}) {
  if (candidates.isEmpty || topicChange) {
    return const _ContinuityPick([], [], null);
  }
  final strongRecent = memoryHasStrongRecentCoreference(query);
  final explicitQuery = _stripCoreference(memoryIntentText(query)).trim();
  final hasExplicitTopic =
      explicitQuery.isNotEmpty &&
      (memoryEntityTokens(explicitQuery).isNotEmpty ||
          memoryTokens(explicitQuery).length >= 2);
  final now =
      nowMicros ??
      candidates
          .map((candidate) => candidate.decisionAtMicros)
          .reduce((a, b) => a > b ? a : b);
  final scored =
      <
        ({
          MemoryContinuityCandidate candidate,
          double score,
          double decision,
          double topic,
        })
      >[];
  for (final candidate in candidates) {
    if (candidate.snippets.isEmpty &&
        (candidate.summary ?? '').trim().isEmpty) {
      continue;
    }
    final body = [
      candidate.title,
      ...candidate.snippets,
      candidate.summary ?? '',
    ].join(' ');
    final decision = _decisionStrength(
      [...candidate.snippets, candidate.summary ?? ''].join(' '),
    );
    final topicScore = hasExplicitTopic
        ? memoryCandidateScore(explicitQuery, body)
        : 0.0;
    var score = 0.0;
    if (coreference) {
      if (strongRecent) {
        score = decision + topicScore;
        final recency = _recencyScore(candidate.decisionAtMicros, now);
        // Recency may separate plausible decisions, but cannot turn a bare
        // topic word into a recent decision on its own.
        score += decision >= 3.0 ? recency : recency * 0.1;
      } else {
        // Ordinary historical coreference needs an explicit topic/anchor.
        if (topicScore <= 0) continue;
        score = topicScore + (decision >= 3.0 ? 1.0 : 0.25);
      }
    } else {
      score = memoryCandidateScore(query, body);
    }
    scored.add((
      candidate: candidate,
      score: score,
      decision: decision,
      topic: topicScore,
    ));
  }
  if (scored.isEmpty) {
    return coreference
        ? const _ContinuityPick([], [], clarifyContinuationHint)
        : const _ContinuityPick([], [], null);
  }
  scored.sort((a, b) {
    final byScore = b.score.compareTo(a.score);
    if (byScore != 0) return byScore;
    final byTime = b.candidate.decisionAtMicros.compareTo(
      a.candidate.decisionAtMicros,
    );
    if (byTime != 0) return byTime;
    return a.candidate.stream.compareTo(b.candidate.stream);
  });
  final top = scored.first;
  if (!coreference) {
    if (top.score <= 0) return const _ContinuityPick([], [], null);
    if (scored.length > 1 &&
        scored[1].score == top.score &&
        scored[1].candidate.decisionAtMicros ==
            top.candidate.decisionAtMicros) {
      return const _ContinuityPick([], [], clarifyContinuationHint);
    }
    if (scored.length > 1 &&
        scored[1].score == top.score &&
        scored[1].decision == top.decision) {
      return const _ContinuityPick([], [], clarifyContinuationHint);
    }
    return _pickForCandidate(top.candidate, query);
  }
  if (strongRecent) {
    if (top.score < 4.0 || top.decision < 3.0) {
      return const _ContinuityPick([], [], clarifyContinuationHint);
    }
    final second = scored.length > 1 ? scored[1] : null;
    if (second != null && second.decision >= 3.0 && top.topic <= second.topic) {
      // Two independently explicit decisions are not ordered by recency
      // unless the current question names a distinguishing topic.
      return const _ContinuityPick([], [], clarifyContinuationHint);
    }
    if (second != null && top.score - second.score < 0.8) {
      return const _ContinuityPick([], [], clarifyContinuationHint);
    }
    return _pickForCandidate(top.candidate, query);
  }
  // Historical reference with a topic anchor: still clarify when two matches
  // are effectively indistinguishable.
  if (scored.length > 1 && top.score - scored[1].score < 0.8) {
    return const _ContinuityPick([], [], clarifyContinuationHint);
  }
  return _pickForCandidate(top.candidate, query);
}

_ContinuityPick _pickForCandidate(
  MemoryContinuityCandidate candidate,
  String query,
) {
  final explicitQuery = _stripCoreference(memoryIntentText(query)).trim();
  final fragments = <({String text, double score, int order})>[];
  var order = 0;
  for (
    var snippetIndex = 0;
    snippetIndex < candidate.snippets.length;
    snippetIndex++
  ) {
    final snippet = candidate.snippets[snippetIndex].trim();
    if (snippet.isEmpty) continue;
    final sentences = snippet
        .split(_sentenceBreak)
        .map((item) => item.trim())
        .where((item) => item.isNotEmpty)
        .toList(growable: false);
    for (final sentence in sentences) {
      if (sentence.length < 4) continue;
      final decision = _decisionStrength(sentence);
      final topic = explicitQuery.isEmpty
          ? 0.0
          : memoryCandidateScore(explicitQuery, sentence);
      final score = decision * 10.0 + topic + (snippetIndex == 0 ? 0.5 : 0.0);
      fragments.add((text: sentence, score: score, order: order++));
    }
  }
  final picked = <String>[];
  fragments.sort((a, b) {
    final byScore = b.score.compareTo(a.score);
    return byScore != 0 ? byScore : a.order.compareTo(b.order);
  });
  for (final fragment in fragments) {
    if (picked.length >= 2) break;
    if (fragment.score < 0 && picked.isNotEmpty) continue;
    if (picked.any(
      (existing) => _dedupeKey(existing) == _dedupeKey(fragment.text),
    )) {
      continue;
    }
    picked.add(fragment.text);
  }
  if (picked.isEmpty) {
    for (final snippet in candidate.snippets.take(1)) {
      final trimmed = snippet.trim();
      if (trimmed.isNotEmpty) picked.add(trimmed);
    }
  }
  // Keep source order where possible so a decision plus its immediately
  // following condition reads naturally.
  if (picked.length > 1) {
    final originalOrder = <String, int>{};
    var index = 0;
    for (final sentence in candidate.snippets.join(' ').split(_sentenceBreak)) {
      final trimmed = sentence.trim();
      if (trimmed.isNotEmpty) originalOrder.putIfAbsent(trimmed, () => index++);
    }
    picked.sort(
      (a, b) => (originalOrder[a] ?? 0).compareTo(originalOrder[b] ?? 0),
    );
  }
  final items = picked.take(2).toList(growable: false);
  final summary = candidate.summary?.trim() ?? '';
  if (summary.isNotEmpty && items.length < 3) items.add(summary);
  return _ContinuityPick(items.take(3).toList(growable: false), [
    candidate.stream,
  ], null);
}

final RegExp _coreContextQuery = RegExp(
  r'(按照你对我的?|根据我(?:的|的情况|平时|的习惯)?|以你对我的了解|'
  r'你(?:对我)?的了解|了解我(?:的情况|的习惯|吗|哪些)?|我的情况|我的习惯|'
  r'我平时|介绍一下我|关于我的(?:情况|习惯|背景)|'
  r'\b(?:based on what you know about me|according to what you know|'
  r'what do you know about me|about me|my (?:usual )?(?:habits|preferences)|'
  r'personalize (?:this |it )?(?:for me|to me))\b)',
  caseSensitive: false,
);

/// Explicit personalization intent. Ordinary unrelated questions never trigger
/// Core User Context merely to display personalization.
bool memoryAsksCoreContext(String raw) =>
    _coreContextQuery.hasMatch(memoryIntentText(raw));

/// Three-state local applicability: explicit counterexample or domain
/// conflict excludes; an explicit condition match adds; unknown conditions do
/// not get a literal-keyword hard gate.
double _claimQueryScore(
  String query,
  MemoryRelevantClaim claim,
  Set<String> queryTokens,
  Set<String> queryEntities,
  Set<String> queryConcepts,
) {
  for (final exception in claim.exceptions) {
    if (exception.trim().isEmpty) continue;
    final match = memoryCandidateScore(query, exception);
    if (match >= 3.0) return -1;
  }
  final statementScore = memoryCandidateScore(query, claim.statement);
  final when = claim.when.trim();
  if (when.isEmpty) return statementScore;
  final whenTokens = memoryTokens(when);
  final whenEntities = memoryEntityTokens(when);
  final whenConcepts = memoryConceptTokens(when);
  final explicitWhen =
      _sharedCount(whenTokens, queryTokens) > 0 ||
      _sharedCount(whenEntities, queryEntities) > 0 ||
      _sharedCount(whenConcepts, queryConcepts) > 0;
  if (whenConcepts.isNotEmpty &&
      queryConcepts.isNotEmpty &&
      _sharedCount(whenConcepts, queryConcepts) == 0) {
    // A clear domain mismatch (e.g. a software maintenance tendency for a
    // cafe invitation) is not rescued by broad surface words.
    return -1;
  }
  if (explicitWhen) {
    return statementScore + 2.0;
  }
  // Unknown applicability: keep only a genuinely relevant statement match;
  // never admit solely because a broad condition word happened to overlap.
  if (statementScore <= 0) return -1;
  return statementScore * 0.7;
}

/// Builds the ordered, deduplicated and budget-bounded defaults list.
/// Instructions (explicit user constraints) lead; an explicit continuation
/// reserves one whole matched recent decision right after them; directly
/// relevant facts/claims and bounded one-hop linked facts follow.
MemorySelection memorySelectDefaults({
  required String query,
  required List<String> instructions,
  required List<MemoryRelevantFact> facts,
  required List<MemoryRelevantClaim> claims,
  required List<MemoryContinuityCandidate> continuity,
  int budgetTokens = 0,
  DateTime? now,
  List<String> coreProfileLines = const [],
}) {
  final coreference = memoryIsCoreference(query);
  final topicChange = memoryHasTopicChange(query);
  final continuityPick = _selectContinuity(
    query: query,
    candidates: continuity,
    topicChange: topicChange,
    coreference: coreference,
    nowMicros: now?.microsecondsSinceEpoch,
  );
  final seen = <String>{};
  final items = <String>[];
  final factIds = <String>[];
  final claimIds = <String>[];
  void add(String text) {
    final trimmed = text.trim();
    if (trimmed.isEmpty) return;
    if (!seen.add(_dedupeKey(trimmed))) return;
    items.add(trimmed);
  }

  for (final instruction in instructions) {
    add(instruction);
  }
  final preferContinuity =
      coreference && !topicChange && continuityPick.items.isNotEmpty;
  final continuityKeys = <String>{
    if (preferContinuity)
      for (final item in continuityPick.items) _dedupeKey(item),
  };
  if (preferContinuity) {
    for (final item in continuityPick.items) {
      add(item);
    }
  }
  final queryText = memoryIntentText(query);
  final queryTokens = memoryTokens(queryText);
  final queryEntities = memoryEntityTokens(queryText);
  final queryConcepts = memoryConceptTokens(queryText);
  final factScores = <({MemoryRelevantFact fact, double score})>[];
  for (final fact in facts) {
    if (fact.kind == 'instruction') continue;
    final score = memoryCandidateScore(query, fact.text);
    if (score > 0) factScores.add((fact: fact, score: score));
  }
  factScores.sort((a, b) {
    final byScore = b.score.compareTo(a.score);
    if (byScore != 0) return byScore;
    return a.fact.id.compareTo(b.fact.id);
  });
  for (final entry in factScores.take(6)) {
    add(entry.fact.text);
    factIds.add(entry.fact.id);
  }
  final claimScores = <({MemoryRelevantClaim claim, double score})>[];
  for (final claim in claims) {
    final score = _claimQueryScore(
      query,
      claim,
      queryTokens,
      queryEntities,
      queryConcepts,
    );
    if (score > 0) claimScores.add((claim: claim, score: score));
  }
  claimScores.sort((a, b) {
    final byScore = b.score.compareTo(a.score);
    if (byScore != 0) return byScore;
    return a.claim.id.compareTo(b.claim.id);
  });
  final chosenClaims = claimScores.take(4).map((entry) => entry.claim).toList();

  // One-hop bounded expansion: direct fact -> verified project/background
  // claim -> its other cited facts, or selected claim -> cited facts. Never
  // traverse beyond one hop and never use an unselected/denied claim.
  final factById = {for (final fact in facts) fact.id: fact};
  final selectedFactIds = factIds.toSet();
  final linkedIds = <String>[];
  void considerLinked(String id) {
    if (linkedIds.length >= 3 ||
        selectedFactIds.contains(id) ||
        linkedIds.contains(id)) {
      return;
    }
    final fact = factById[id];
    if (fact == null || fact.kind == 'instruction') return;
    linkedIds.add(id);
  }

  for (final claim in chosenClaims) {
    if (claim.type != MemoryClaimType.project &&
        claim.type != MemoryClaimType.background) {
      continue;
    }
    for (final ref in claim.refs) {
      considerLinked(ref);
    }
  }
  for (final claim in claims) {
    if (claim.type != MemoryClaimType.project &&
        claim.type != MemoryClaimType.background) {
      continue;
    }
    if (!claim.refs.any(selectedFactIds.contains)) continue;
    for (final ref in claim.refs) {
      considerLinked(ref);
    }
  }
  for (final id in linkedIds) {
    final fact = factById[id];
    if (fact == null) continue;
    add(fact.text);
    factIds.add(id);
  }
  for (final claim in chosenClaims) {
    add(
      formatMemoryClaimLine(
        type: claim.type,
        statement: claim.statement,
        when: claim.when,
        exceptions: claim.exceptions,
      ),
    );
    claimIds.add(claim.id);
  }
  // Optional, bounded Core User Context section inside the same memory block.
  // It is selected dynamically for explicit personalization intent only and
  // never persisted as a separate profile or used for ordinary questions.
  var selectedCoreParts = 0;
  if (budgetTokens > 0 && memoryAsksCoreContext(query)) {
    final coreCap = budgetTokens ~/ 4 < 300 ? budgetTokens ~/ 4 : 300;
    final parts = <String>[];
    final partKeys = <String>{};
    final existingKeys = seen;
    void addPart(String raw, {bool include = true}) {
      if (!include) return;
      final text = raw.trim();
      if (text.isEmpty) return;
      final key = _dedupeKey(text);
      if (existingKeys.contains(key) || !partKeys.add(key)) return;
      parts.add(text);
    }

    for (final line in coreProfileLines) {
      final lower = line.toLowerCase();
      final safeProfile =
          lower.startsWith('preferred_language:') ||
          lower.startsWith('preferred_name:') ||
          lower.startsWith('pronouns:') ||
          lower.startsWith('custom.');
      addPart(line, include: safeProfile && line.length <= 160);
    }
    final typeOrder = <MemoryClaimType, int>{
      MemoryClaimType.preference: 0,
      MemoryClaimType.project: 1,
      MemoryClaimType.background: 2,
    };
    final orderedClaims = [...claims]
      ..removeWhere((claim) => !typeOrder.containsKey(claim.type))
      ..sort((a, b) {
        final byType = typeOrder[a.type]!.compareTo(typeOrder[b.type]!);
        if (byType != 0) return byType;
        return a.id.compareTo(b.id);
      });
    for (final claim in orderedClaims) {
      if (parts.length >= 4) break;
      addPart(
        formatMemoryClaimLine(
          type: claim.type,
          statement: claim.statement,
          when: claim.when,
          exceptions: claim.exceptions,
        ),
      );
    }
    if (parts.isNotEmpty) {
      var coreText = _coreContextPrefix;
      final kept = <String>[];
      for (final part in parts) {
        final candidate = kept.isEmpty
            ? '$_coreContextPrefix$part'
            : '$coreText; $part';
        if (memoryEstimateTokens(candidate) + 2 > coreCap) continue;
        kept.add(part);
        coreText = candidate;
      }
      if (kept.isNotEmpty) {
        add(coreText);
        selectedCoreParts = kept.length;
      }
    }
  }
  // Ordinary continuity is the lowest-priority optional background and must
  // not take budget away from relevant constraints, facts or claims.
  if (!preferContinuity && continuityPick.items.isNotEmpty) {
    for (final item in continuityPick.items) {
      add(item);
    }
  }
  if (budgetTokens > 0) {
    final bounded = <String>[];
    var remaining = budgetTokens;
    var reservedContinuity = 0;
    if (preferContinuity) {
      final reservedKeys = <String>{};
      for (final item in continuityPick.items) {
        final key = _dedupeKey(item);
        if (seen.contains(key) && reservedKeys.add(key)) {
          reservedContinuity += memoryEstimateTokens(item) + 2;
        }
      }
    }
    final acceptedKeys = <String>{};
    for (final item in items) {
      final key = _dedupeKey(item);
      final cost = memoryEstimateTokens(item) + 2;
      if (cost > remaining) continue;
      final isContinuity = continuityKeys.contains(key);
      if (!isContinuity &&
          reservedContinuity > 0 &&
          cost > remaining - reservedContinuity) {
        continue;
      }
      bounded.add(item);
      acceptedKeys.add(key);
      remaining -= cost;
      if (isContinuity) {
        reservedContinuity -= cost;
        if (reservedContinuity < 0) reservedContinuity = 0;
      }
    }
    return MemorySelection(
      items: List.unmodifiable(bounded),
      factIds: List.unmodifiable([
        for (final id in factIds)
          if (acceptedKeys.contains(_dedupeKey(_factTextFor(facts, id)))) id,
      ]),
      claimIds: List.unmodifiable([
        for (final id in claimIds)
          if (acceptedKeys.contains(_dedupeKey(_claimLineFor(claims, id)))) id,
      ]),
      continuityStreams: List.unmodifiable([
        if (continuityPick.streams.isNotEmpty &&
            continuityPick.items.any(
              (item) => acceptedKeys.contains(_dedupeKey(item)),
            ))
          ...continuityPick.streams,
      ]),
      clarifyHint: continuityPick.clarify,
      coreference: coreference,
      topicChange: topicChange,
      coreContextCount:
          acceptedKeys.any((key) => key.startsWith('core user context'))
          ? selectedCoreParts
          : 0,
      budgetDropped: items.length - bounded.length,
    );
  }
  return MemorySelection(
    items: List.unmodifiable(items),
    factIds: List.unmodifiable(factIds),
    claimIds: List.unmodifiable(claimIds),
    continuityStreams: List.unmodifiable(
      continuityPick.items.isEmpty ? const [] : continuityPick.streams,
    ),
    clarifyHint: continuityPick.clarify,
    coreference: coreference,
    topicChange: topicChange,
    coreContextCount: selectedCoreParts,
  );
}

String _factTextFor(List<MemoryRelevantFact> facts, String id) {
  for (final fact in facts) {
    if (fact.id == id) return fact.text;
  }
  return '';
}

String _claimLineFor(List<MemoryRelevantClaim> claims, String id) {
  for (final claim in claims) {
    if (claim.id == id) {
      return formatMemoryClaimLine(
        type: claim.type,
        statement: claim.statement,
        when: claim.when,
        exceptions: claim.exceptions,
      );
    }
  }
  return '';
}

/// Convenience for callers: fetch the newest safe snippets of a conversation
/// from raw user messages without persisting any copy.
List<String> memoryContinuitySnippets(
  Iterable<String> userMessages, {
  int maxSnippets = 2,
  int limit = 300,
}) {
  final result = <String>[];
  final seen = <String>{};
  for (final raw in userMessages) {
    final snippet = safeContinuitySnippet(raw, limit: limit);
    if (snippet.isEmpty) continue;
    if (seen.add(_dedupeKey(snippet))) result.add(snippet);
    if (result.length >= maxSnippets) break;
  }
  return result;
}
