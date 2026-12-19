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
