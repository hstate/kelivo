import 'dart:convert';

final class MemoryClaimPromptFact {
  const MemoryClaimPromptFact({
    required this.alias,
    required this.kind,
    required this.text,
    required this.roots,
  });

  final String alias;
  final String kind;
  final String text;
  final int roots;
}

final class MemoryClaimPromptClaim {
  const MemoryClaimPromptClaim({
    required this.type,
    required this.statement,
    required this.when,
    required this.exceptions,
    required this.refs,
  });

  final String type;
  final String statement;
  final String when;
  final List<String> exceptions;
  final List<String> refs;
}

/// Builds one bounded synthesis prompt. Facts are only ever referenced by the
/// aliases supplied here; claim IDs are never accepted back from the model.
String buildMemoryClaimPrompt({
  required List<MemoryClaimPromptFact> facts,
  required List<MemoryClaimPromptClaim> existingClaims,
  required Set<String> focusRefs,
  bool rebuild = false,
  int batchIndex = 0,
  int batchCount = 1,
  DateTime? now,
}) {
  final clock = now ?? DateTime.now();
  final offsetMinutes = clock.timeZoneOffset.inMinutes;
  final offsetSign = offsetMinutes < 0 ? '-' : '+';
  final offsetAbs = offsetMinutes.abs();
  final offsetLabel =
      '$offsetSign${(offsetAbs ~/ 60).toString().padLeft(2, '0')}:'
      '${(offsetAbs % 60).toString().padLeft(2, '0')}';
  final buffer = StringBuffer()
    ..writeln(
      'Current time: ${clock.toIso8601String()} '
      '(local UTC offset $offsetLabel). Preserve temporal validity relative to '
      'this time.',
    )
    ..writeln(
      'Synthesize only supported claims. Preserve context, counterexamples '
      'and time. Never infer occupation or turn a plan into an outcome. '
      'Cite only supplied fact aliases per claim. Omit unsupported claims.',
    )
    ..writeln(
      rebuild
          ? 'This is a full rebuild batch $batchIndex of $batchCount. Focus on '
                'the facts named in the focus list while using the other listed '
                'facts as context; a claim may cite verified facts from another '
                'batch. Return only conclusions this batch should own.'
          : 'This is an incremental update. Focus on the changed facts '
                '${jsonEncode(focusRefs.toList()..sort())}; other facts are '
                'context.',
    )
    ..writeln(
      'Evidence rules by claim type: '
      'rule = an explicit durable user instruction that applies across tasks, '
      'with its real scope preserved; never promote a one-off task request to '
      'a permanent rule. '
      'preference = a stable tendency inferred from at least three independent '
      'root conversations and three different events; look across separate '
      'tasks for a shared decision tendency instead of rewriting each fact as '
      'its own rule; an explicitly stated long-term preference may cite an '
      'instruction fact. '
      'background or project = a directly stated durable fact (kind fact), not '
      'an observation or guess; one solid direct fact can be enough. '
      'Do not relabel a plan, preparation or hypothetical as a completed '
      'outcome.',
    )
    ..writeln(
      'For project claims, integrate related direct facts about the same '
      'named project, preserve current state, updated values, conditions and '
      'open questions. Keep a small number of linked project claims rather '
      'than one huge biography. A newer value replaces an older value only '
      'when the source clearly says the old value no longer applies. Never '
      'connect two objects merely because the user mentioned both; require an '
      'explicit relationship. Do not infer that a pet belongs to a cafe '
      'without a direct relation.',
    )
    ..writeln(
      'Keep the condition in "when" and concrete counterexamples in '
      '"exceptions". A qualified tendency must never be stated as an absolute '
      'ban. Existing claims are context only; do not duplicate an existing '
      'claim with the same meaning, and do not omit a well-supported new '
      'tendency merely because an unrelated old claim exists. Never turn an '
      'assistant suggestion into a user decision.',
    )
    ..writeln(
      'Only these types are allowed: preference, rule, background, project. '
      'Return only JSON with this exact shape: '
      '{"claims":[{"type":"preference","statement":"...","when":"...",'
      '"exceptions":[],"refs":["f1"],"until":null}]}',
    )
    ..writeln('Facts:');
  for (final fact in facts) {
    buffer.writeln(
      '- [${fact.alias}] kind=${fact.kind} roots=${fact.roots} '
      'text=${jsonEncode(fact.text)}',
    );
  }
  buffer.writeln('Existing claims (context only):');
  for (final claim in existingClaims) {
    buffer.writeln(
      '- (${claim.type}) statement=${jsonEncode(claim.statement)} '
      'when=${jsonEncode(claim.when)} '
      'exceptions=${jsonEncode(claim.exceptions)} '
      'refs=${jsonEncode(claim.refs)}',
    );
  }
  return buffer.toString();
}
