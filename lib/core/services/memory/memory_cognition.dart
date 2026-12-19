/// R4 cognition vocabulary and pure rules. Kept free of Flutter, providers and
/// storage details so every threshold can be tested with synthetic facts.
enum MemoryClaimType { preference, rule, background, project }

enum MemoryClaimStatus { active, archived, corrected, forgotten }

MemoryClaimType? memoryClaimTypeFromName(String name) => switch (name) {
  'preference' => MemoryClaimType.preference,
  'rule' => MemoryClaimType.rule,
  'background' => MemoryClaimType.background,
  'project' => MemoryClaimType.project,
  _ => null,
};

String memoryClaimTypeName(MemoryClaimType type) => type.name;

String normalizeClaimText(String input) =>
    input.trim().replaceAll(RegExp(r'\s+'), ' ').toLowerCase();

/// Independent-evidence gate for observation-derived claims.
const int memoryClaimMinIndependentRoots = 3;
const int memoryClaimMinIndependentEvents = 3;

/// Boundaries for one model response and one stored claim.
const int memoryClaimMaxStatementLength = 400;
const int memoryClaimMaxWhenLength = 200;
const int memoryClaimMaxExceptions = 4;
const int memoryClaimMaxExceptionLength = 200;
const int memoryClaimMaxRefs = 12;
const int memoryClaimMaxPerResponse = 12;

/// Observations may never be promoted into these categories. Explicit user
/// rules (`rule`) are not filtered here because the user stated them.
final List<RegExp> _sensitiveClaimPatterns = [
  RegExp(
    r'\b(occupation|profession|works? as|employed as|job title|identity|'
    r'gender|religion|religious|health|disease|illness|diagnos\w*|pregnan\w*|'
    r'mental|politic\w*|party|vote|voter|citizenship|nationality|ethnic\w*|'
    r'salary|income|disorder|medication)\b',
    caseSensitive: false,
  ),
  RegExp(
    r'(职业|任职|担任|工作岗位|身份|性别|宗教|信仰|健康|疾病|病史|诊断|怀孕|'
    r'心理|政治|党派|投票|国籍|民族|收入|薪资|薪水|用药|障碍|'
    r'护士|医生|教师|老师|律师|工程师|程序员|设计师|会计|司机|厨师|军人|警察|'
    r'学生|研究员|经理|总监|老板|创业者)',
  ),
];

bool isSensitiveClaimText(String text) =>
    _sensitiveClaimPatterns.any((pattern) => pattern.hasMatch(text));

final RegExp _writerIdentityAttribute = RegExp(
  r'\b(?:occupation|profession|job\s*title|identity|gender|religion|'
  r'religious|health|disease|illness|diagnos\w*|pregnan\w*|mental|'
  r'politic\w*|party|vote|voter|citizenship|nationality|ethnic\w*|salary|'
  r'income|disorder|medication|lawyer|attorney|doctor|physician|nurse|'
  r'teacher|professor|engineer|programmer|developer|designer|accountant|'
  r'driver|chef|soldier|police\s+officer|student|researcher|manager|'
  r'director|founder|entrepreneur|detective)\b'
  r'|(?:职业|任职|担任|工作岗位|职位|工作|身份|性别|宗教|信仰|健康|疾病|'
  r'病史|诊断|怀孕|心理|政治|党派|投票|国籍|民族|收入|薪资|薪水|用药|'
  r'障碍|律师|医生|教师|老师|护士|工程师|程序员|设计师|会计|司机|厨师|'
  r'军人|警察|学生|研究员|经理|总监|老板|创业者|侦探)',
  caseSensitive: false,
);

final RegExp _writerIdentityAssertion = RegExp(
  r'(?:用户|本人|我|你|他|她|该用户|自己)(?:的)?'
  r'(?:职业|工作|身份|岗位|职位|专业|性别|国籍|民族|宗教|信仰|健康状况|健康|病史|收入|薪资|薪水)?'
  r'(?:是|为|属于|从事|任职于?|担任|做|当|自称)'
  r'|(?:职业|工作|身份|岗位|职位|性别|国籍|宗教|信仰|健康状况|收入|薪资|薪水)(?:是|为)'
  r'|\b(?:the\s+user|user|i|you|he|she)\b\s+'
  r'(?:is|am|are|was|were|works?\s+as|worked\s+as|employed\s+as|serves?\s+as)\b'
  r"|\b(?:the\s+user's|user's|my|your|his|her)\s+"
  r'(?:job|profession|occupation|identity|gender|religion|nationality|'
  r'ethnicity|income|salary|health|condition)\b'
  r'|\b(?:job|profession|occupation|identity)\s+(?:is|as)\b',
  caseSensitive: false,
);

const Set<String> _genericWriterIdentityTerms = {
  '职业',
  '工作',
  '工作岗位',
  '职位',
  '身份',
  'occupation',
  'profession',
  'job title',
  'identity',
};

/// True when an automatic Writer statement asserts that the user has an
/// identity, occupation or sensitive attribute. Mentions such as "the user
/// wants a lawyer's perspective" are not assertions and stay untouched.
bool writerIdentityClaimNeedsEvidence(String text) =>
    _writerIdentityAttribute.hasMatch(text) &&
    _writerIdentityAssertion.hasMatch(text);

List<String> _writerIdentityTerms(String text) {
  final all = <String>{
    for (final match in _writerIdentityAttribute.allMatches(text))
      match.group(0)!.toLowerCase().replaceAll(RegExp(r'\s+'), ' '),
  };
  final specific = all.where(
    (term) => !_genericWriterIdentityTerms.contains(term),
  );
  return (specific.isEmpty ? all : specific).toList(growable: false);
}

/// The user's own committed message must contain the claimed attribute in an
/// affirmative first-person statement. Hypotheticals, third-party statements,
/// translations, role-play, quotes and negated clauses never qualify.
bool writerIdentitySupportedBySources(
  String statement,
  Iterable<String> sourceTexts,
) {
  if (!writerIdentityClaimNeedsEvidence(statement)) return true;
  final terms = _writerIdentityTerms(statement);
  if (terms.isEmpty) return false;
  final sentenceBreaks = RegExp(r'[，,。！？!?；;\n]+');
  for (final source in sourceTexts) {
    final clauses = source.split(sentenceBreaks);
    for (var i = 0; i < clauses.length; i++) {
      final clause = clauses[i].trim();
      if (clause.isEmpty) continue;
      final lower = clause.toLowerCase();
      if (!terms.any(lower.contains)) continue;
      if (!_sourceSelfIdentityStatement.hasMatch(clause)) continue;
      final context = i == 0 ? clause : '${clauses[i - 1].trim()} $clause';
      if (_sourceIdentityContextDisqualifier.hasMatch(context)) continue;
      if (_sourceIdentityDisqualifier.hasMatch(clause)) continue;
      if (_sourceIdentityNegation.hasMatch(clause)) continue;
      return true;
    }
  }
  return false;
}

final RegExp _sourceSelfIdentityStatement = RegExp(
  r'(?:我|本人|自己)(?!朋友|同事|家人|爸|妈|父|母|哥|姐|弟|妹|亲戚|邻居|老板|领导|同学)'
  r'(?:目前|现在|其实|也|一直|本来|确实|真的|已经)?(?:的)?'
  r'(?:职业|工作|身份|岗位|职位|专业|性别|国籍|民族|宗教|信仰|健康状况|健康|病史|收入|薪资|薪水)?'
  r'(?:是|为|从事|任职于?|担任|做|当)'
  r"|\b(?:i\s+am|i'm|i\s+work\s+as|i\s+worked\s+as|i\s+serve\s+as|i\s+have|"
  r'my\s+(?:job|profession|occupation|identity|gender|religion|nationality|'
  r'ethnicity|income|salary|health)\s+is)\b',
  caseSensitive: false,
);

/// Hypothetical, translation, role-play and quoted contexts invalidate the
/// following clause too, because the setting may be in the preceding comma
/// clause such as “在这段小说里，我是侦探”.
final RegExp _sourceIdentityContextDisqualifier = RegExp(
  r'假如|假设|如果|要是|假想|想象|假装|扮演|角色扮演|假扮|小说|故事里|电影里|'
  r'电视剧|剧本|情节|设定|游戏里|虚拟|比如|例如|举例|造句|例句|翻译|译文|'
  r'英文怎么|用英文|用英语|语法|引用|台词|'
  r'\bif\b|\bsuppose\b|\bwhat\s+if\b|\bpretend\b|\bhypothetical\b|'
  r'\btranslate\b|\btranslation\b|\brole-?play\b|\bplay\s+the\s+role\b|'
  r'\b(?:story|novel|movie|film|script|fiction|game)\b|'
  r'[“”「」『』]',
  caseSensitive: false,
);

final RegExp _sourceIdentityDisqualifier = RegExp(
  r'朋友|同事|家人|父亲|母亲|爸爸|妈妈|哥哥|姐姐|弟弟|妹妹|亲戚|邻居|老板|领导|同学|'
  r'别人|有人|据说|他说|她说|'
  r'\bfriend\b|\bcolleague\b|\bfather\b|\bmother\b|\bbrother\b|\bsister\b|'
  r'\bboss\b|\bneighbor\b|\bsomeone\b|\bsomebody\b|'
  r'[“”「」『』]',
  caseSensitive: false,
);

final RegExp _sourceIdentityNegation = RegExp(
  r'不是|并非|不(?:是|从事|担任|做|当)|没(?:有)?(?:从事|担任|做|当)|'
  r'未(?:从事|担任|做|当)|\bnot\b|\bnever\b|\bno\s+longer\b',
  caseSensitive: false,
);

final class MemoryClaimRoot {
  const MemoryClaimRoot({
    required this.rootStream,
    required this.normalizedSource,
  });

  final String rootStream;

  /// Normalized text of the referenced user turn; identical pastes and copies
  /// of one event collapse into one event key.
  final String normalizedSource;
}

final class MemoryClaimEvidence {
  const MemoryClaimEvidence({
    required this.factKey,
    required this.kind,
    required this.text,
    required this.roots,
  });

  final String factKey;
  final String kind;
  final String text;
  final List<MemoryClaimRoot> roots;
}

final class MemoryClaimDraft {
  const MemoryClaimDraft({
    required this.type,
    required this.statement,
    required this.when,
    required this.exceptions,
    required this.refs,
    required this.until,
  });

  final MemoryClaimType type;
  final String statement;
  final String when;
  final List<String> exceptions;
  final List<String> refs;
  final DateTime? until;
}

enum MemoryClaimReject {
  none,
  emptyStatement,
  unsupportedType,
  duplicateRef,
  unknownRef,
  expired,
  corrected,
  missingRuleEvidence,
  sensitive,
  observationGate,
}

/// Validates one model-proposed claim against the facts it cites. Ref aliases
/// must already be resolved to stored fact keys in [draft.refs].
MemoryClaimReject validateMemoryClaimDraft(
  MemoryClaimDraft draft,
  Map<String, MemoryClaimEvidence> evidenceByFactKey,
  DateTime now, {
  Set<String> correctedStatements = const {},
}) {
  final statement = draft.statement.trim();
  if (statement.isEmpty ||
      statement.length > memoryClaimMaxStatementLength ||
      draft.when.length > memoryClaimMaxWhenLength ||
      draft.exceptions.length > memoryClaimMaxExceptions ||
      draft.exceptions.any(
        (item) =>
            item.trim().isEmpty || item.length > memoryClaimMaxExceptionLength,
      )) {
    return MemoryClaimReject.emptyStatement;
  }
  if (correctedStatements.contains(normalizeClaimText(statement))) {
    return MemoryClaimReject.corrected;
  }
  if (draft.until != null && !draft.until!.isAfter(now)) {
    return MemoryClaimReject.expired;
  }
  if (draft.refs.isEmpty || draft.refs.length > memoryClaimMaxRefs) {
    return MemoryClaimReject.unknownRef;
  }
  final seen = <String>{};
  final evidence = <MemoryClaimEvidence>[];
  for (final ref in draft.refs) {
    if (!seen.add(ref)) return MemoryClaimReject.duplicateRef;
    final item = evidenceByFactKey[ref];
    if (item == null) return MemoryClaimReject.unknownRef;
    evidence.add(item);
  }
  if (draft.type == MemoryClaimType.rule) {
    final instructions = evidence.where((item) => item.kind == 'instruction');
    if (instructions.isEmpty) {
      return MemoryClaimReject.missingRuleEvidence;
    }
    // A rule is only as good as the instruction event behind it: every cited
    // instruction must carry a real source identity (root stream + normalized
    // source text). Missing identity is rejected instead of being silently
    // treated as several independent observations.
    var identified = false;
    for (final item in instructions) {
      for (final root in item.roots) {
        if (root.rootStream.isNotEmpty && root.normalizedSource.isNotEmpty) {
          identified = true;
        }
      }
    }
    if (!identified) return MemoryClaimReject.missingRuleEvidence;
    return MemoryClaimReject.none;
  }
  if (isSensitiveClaimText('$statement ${draft.when}')) {
    return MemoryClaimReject.sensitive;
  }
  final roots = <String>{};
  final events = <String>{};
  for (final item in evidence) {
    for (final root in item.roots) {
      if (root.rootStream.isEmpty || root.normalizedSource.isEmpty) {
        // Missing event identity never counts toward the 3-observation gate.
        continue;
      }
      roots.add(root.rootStream);
      // Identical wording across different roots is one repeated event, not
      // several independent observations.
      events.add(root.normalizedSource);
    }
  }
  if (roots.length < memoryClaimMinIndependentRoots ||
      events.length < memoryClaimMinIndependentEvents) {
    return MemoryClaimReject.observationGate;
  }
  return MemoryClaimReject.none;
}

/// Stable claim identity: same assistant, type, statement, condition and
/// expiry describe one claim.
String memoryClaimId({
  required String assistantId,
  required MemoryClaimType type,
  required String statement,
  required String when,
  required DateTime? until,
}) {
  final normalizedStatement = normalizeClaimText(statement);
  final normalizedWhen = normalizeClaimText(when);
  final untilKey = until?.toUtc().toIso8601String() ?? '';
  return [
    assistantId,
    memoryClaimTypeName(type),
    normalizedStatement,
    normalizedWhen,
    untilKey,
  ].join('\u0000');
}

/// Display/selection text for a claim; conditions are kept next to the
/// statement so a qualified tendency is never shown as an absolute identity.
String formatMemoryClaimLine({
  required MemoryClaimType type,
  required String statement,
  required String when,
  required List<String> exceptions,
}) {
  final buffer = StringBuffer(statement.trim());
  if (when.trim().isNotEmpty) {
    buffer.write(' (when: ${when.trim()})');
  }
  if (exceptions.isNotEmpty) {
    buffer.write(
      ' (except: ${exceptions.map((item) => item.trim()).join('; ')})',
    );
  }
  return buffer.toString();
}
