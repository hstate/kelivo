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
          ? 'This is a full rebuild batch $batchIndex of $batchCount over the '
                'currently valid stored facts.'
          : 'This is an incremental update. Focus on the changed facts '
                '${jsonEncode(focusRefs.toList()..sort())}; other facts are '
                'context.',
    )
    ..writeln(
      'A claim from ordinary observations needs at least three independent '
      'root conversations and three different events. Branch copies, repeated '
      'pastes and repeated follow-ups in one conversation count as one '
      'event. Explicit user rules may be recorded as type "rule" from an '
      'instruction fact.',
    )
    ..writeln(
      'Only these types are allowed: preference, rule, background, project. '
      'Keep the condition in "when" and counterexamples in "exceptions". '
      'Never turn an assistant suggestion into a user decision.',
    )
    ..writeln(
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
