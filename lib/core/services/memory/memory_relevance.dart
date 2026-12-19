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
    this.summary,
  });

  final String stream;
  final String title;
  final List<String> snippets;
  final String? summary;
  final int updatedAtMicros;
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
  });

  final String id;
  final MemoryClaimType type;
  final String statement;
  final String when;
  final List<String> exceptions;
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
  });

  final List<String> items;
  final List<String> factIds;
  final List<String> claimIds;
  final List<String> continuityStreams;
  final String? clarifyHint;
  final bool coreference;
  final bool topicChange;
}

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

final RegExp _coreferenceZh = RegExp(
  r'(刚才|刚刚|上一条|上一轮|上次|之前那个|前面那个|前面说的|上面说的|接着|'
  r'继续刚才|继续上次|继续那个|那个决定|那个方案|那个项目|同样的决定|还是那个)',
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

double memoryCandidateScore(String query, String candidate) {
  final qTokens = memoryTokens(query);
  final qEntities = memoryEntityTokens(query);
  if (qTokens.isEmpty || candidate.trim().isEmpty) return 0;
  final cTokens = memoryTokens(candidate);
  final cEntities = memoryEntityTokens(candidate);
  final sharedTokens = _sharedCount(qTokens, cTokens);
  final sharedEntities = _sharedCount(qEntities, cEntities);
  if (sharedTokens == 0) return 0;
  // Topic admission requires a shared strong entity or at least two
  // meaningful tokens; a shared stopword, same language or recency is not
  // enough.
  if (sharedEntities == 0 && sharedTokens < 2) return 0;
  return sharedEntities * 3.0 + sharedTokens.toDouble();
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

_ContinuityPick _selectContinuity({
  required String query,
  required List<MemoryContinuityCandidate> candidates,
  required bool topicChange,
  required bool coreference,
}) {
  if (candidates.isEmpty || topicChange) {
    return const _ContinuityPick([], [], null);
  }
  final explicitQuery = _stripCoreference(memoryIntentText(query));
  final scored =
      <({MemoryContinuityCandidate candidate, double score, bool marker})>[];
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
    final marker = _decisionMarker.hasMatch(body);
    var score = memoryCandidateScore(query, body);
    if (explicitQuery.trim().isNotEmpty) {
      final explicit = memoryCandidateScore(explicitQuery, body);
      if (explicit > 0) score += explicit;
    }
    if (coreference && marker) score += 0.5;
    scored.add((candidate: candidate, score: score, marker: marker));
  }
  if (scored.isEmpty) return const _ContinuityPick([], [], null);
  scored.sort((a, b) {
    final byScore = b.score.compareTo(a.score);
    if (byScore != 0) return byScore;
    final byTime = b.candidate.updatedAtMicros.compareTo(
      a.candidate.updatedAtMicros,
    );
    if (byTime != 0) return byTime;
    return a.candidate.stream.compareTo(b.candidate.stream);
  });
  final top = scored.first;
  if (!coreference) {
    if (top.score <= 0) return const _ContinuityPick([], [], null);
    if (scored.length > 1 &&
        scored[1].score == top.score &&
        scored[1].candidate.updatedAtMicros == top.candidate.updatedAtMicros) {
      return const _ContinuityPick([], [], clarifyContinuationHint);
    }
    if (scored.length > 1 &&
        scored[1].score == top.score &&
        scored[1].marker == top.marker) {
      return const _ContinuityPick([], [], clarifyContinuationHint);
    }
    return _pickForCandidate(top.candidate, query);
  }
  if (scored.length == 1) {
    if (top.score <= 0 && !top.marker) {
      return const _ContinuityPick([], [], null);
    }
    return _pickForCandidate(top.candidate, query);
  }
  final second = scored[1];
  final strictlyBetter = top.score > second.score;
  if (strictlyBetter && top.score > 0) {
    return _pickForCandidate(top.candidate, query);
  }
  if (top.score == second.score && top.marker != second.marker) {
    return _pickForCandidate(top.candidate, query);
  }
  // Two similarly close recent conversations without a distinguishing topic:
  // never pick randomly and never expose both.
  if (top.candidate.updatedAtMicros - second.candidate.updatedAtMicros >
      const Duration(hours: 24).inMicroseconds) {
    if (top.marker || top.score > 0) {
      return _pickForCandidate(top.candidate, query);
    }
  }
  return const _ContinuityPick([], [], clarifyContinuationHint);
}

_ContinuityPick _pickForCandidate(
  MemoryContinuityCandidate candidate,
  String query,
) {
  final items = <String>[];
  final snippets = [...candidate.snippets];
  if (memoryIsCoreference(query)) {
    snippets.sort((a, b) {
      final aMarker = _decisionMarker.hasMatch(a) ? 0 : 1;
      final bMarker = _decisionMarker.hasMatch(b) ? 0 : 1;
      return aMarker.compareTo(bMarker);
    });
  }
  for (final snippet in snippets.take(2)) {
    if (snippet.trim().isNotEmpty) items.add(snippet.trim());
  }
  final summary = candidate.summary?.trim() ?? '';
  if (summary.isNotEmpty && items.length < 3) items.add(summary);
  return _ContinuityPick(items.take(3).toList(growable: false), [
    candidate.stream,
  ], null);
}

/// Builds the ordered, deduplicated and budget-bounded defaults list.
/// Instructions (explicit user constraints) always lead; an explicit
/// continuation reserves space for the matched recent decision right after
/// them; relevant facts, supported claims and other recent context follow.
MemorySelection memorySelectDefaults({
  required String query,
  required List<String> instructions,
  required List<MemoryRelevantFact> facts,
  required List<MemoryRelevantClaim> claims,
  required List<MemoryContinuityCandidate> continuity,
  int budgetTokens = 0,
}) {
  final coreference = memoryIsCoreference(query);
  final topicChange = memoryHasTopicChange(query);
  final continuityPick = _selectContinuity(
    query: query,
    candidates: continuity,
    topicChange: topicChange,
    coreference: coreference,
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
  // An explicit continuation reserves space for the matched recent decision
  // right after constraints; ordinary continuity stays lowest priority.
  final preferContinuity =
      coreference && !topicChange && continuityPick.items.isNotEmpty;
  if (preferContinuity) {
    for (final item in continuityPick.items) {
      add(item);
    }
  }
  final queryText = memoryIntentText(query);
  final queryTokens = memoryTokens(queryText);
  final queryEntities = memoryEntityTokens(queryText);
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
    final body =
        '${claim.statement} ${claim.when} ${claim.exceptions.join(' ')}';
    var score = memoryCandidateScore(query, body);
    if (score > 0 && claim.when.trim().isNotEmpty) {
      final whenTokens = memoryTokens(claim.when);
      final whenEntities = memoryEntityTokens(claim.when);
      if (_sharedCount(whenTokens, queryTokens) > 0 ||
          _sharedCount(whenEntities, queryEntities) > 0) {
        score += 1.0;
      }
    }
    if (score > 0) claimScores.add((claim: claim, score: score));
  }
  claimScores.sort((a, b) {
    final byScore = b.score.compareTo(a.score);
    if (byScore != 0) return byScore;
    return a.claim.id.compareTo(b.claim.id);
  });
  for (final entry in claimScores.take(4)) {
    add(
      formatMemoryClaimLine(
        type: entry.claim.type,
        statement: entry.claim.statement,
        when: entry.claim.when,
        exceptions: entry.claim.exceptions,
      ),
    );
    claimIds.add(entry.claim.id);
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
    for (final item in items) {
      final cost = memoryEstimateTokens(item) + 2;
      if (cost > remaining) continue;
      bounded.add(item);
      remaining -= cost;
    }
    // Recompute ids that survived the whole-item drop.
    final keptKeys = bounded.map(_dedupeKey).toSet();
    return MemorySelection(
      items: List.unmodifiable(bounded),
      factIds: List.unmodifiable([
        for (final id in factIds)
          if (keptKeys.contains(_dedupeKey(_factTextFor(facts, id)))) id,
      ]),
      claimIds: List.unmodifiable([
        for (final id in claimIds)
          if (keptKeys.contains(_dedupeKey(_claimLineFor(claims, id)))) id,
      ]),
      continuityStreams: List.unmodifiable([
        if (continuityPick.streams.isNotEmpty &&
            continuityPick.items.any(
              (item) => keptKeys.contains(_dedupeKey(item)),
            ))
          ...continuityPick.streams,
      ]),
      clarifyHint: continuityPick.clarify,
      coreference: coreference,
      topicChange: topicChange,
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
List<String> memoryContinuitySnippets(Iterable<String> userMessages) {
  final result = <String>[];
  final seen = <String>{};
  for (final raw in userMessages) {
    final snippet = safeContinuitySnippet(raw, limit: 300);
    if (snippet.isEmpty) continue;
    if (seen.add(_dedupeKey(snippet))) result.add(snippet);
    if (result.length >= 2) break;
  }
  return result;
}
