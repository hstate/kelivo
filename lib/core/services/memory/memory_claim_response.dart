import 'dart:convert';

import 'memory_cognition.dart';
import 'memory_strict_json.dart';

enum MemoryClaimResponseStatus { valid, empty, invalid }

/// Safe, content-free classification of why a claim response could not be
/// used in full. Stored only as an enum name in diagnostics.
enum MemoryClaimParseFailure {
  none,
  emptyContent,
  tooLong,
  malformedJson,
  invalidEnvelope,
  allCandidatesRejected,
  forbiddenText,
}

final class MemoryClaimResponse {
  const MemoryClaimResponse._(
    this.status, {
    this.claims = const [],
    this.failure = MemoryClaimParseFailure.none,
    this.rejectedCount = 0,
    this.rejectionReasons = const {},
  });

  final MemoryClaimResponseStatus status;
  final List<MemoryClaimDraft> claims;
  final MemoryClaimParseFailure failure;

  /// Candidates rejected individually while at least one other candidate
  /// remained independently valid. Never includes candidate text.
  final int rejectedCount;
  final Map<String, int> rejectionReasons;
}

const _empty = MemoryClaimResponse._(MemoryClaimResponseStatus.empty);
const _maxResponseLength = 16384;

/// Strict envelope parser for the v1 claim synthesis protocol.
///
/// The envelope (`{"claims":[...]}`) is all-or-nothing: malformed JSON,
/// duplicate keys, unknown envelope fields, non-list/oversized claim arrays
/// reject the whole response. Inside a structurally valid envelope each
/// candidate is checked independently so one invalid candidate cannot discard
/// other independently valid candidates. Optional fields may be omitted only
/// when their documented default is unambiguous (`when=""`, `exceptions=[]`,
/// `until=null`); required fields and facts aliases are never guessed.
MemoryClaimResponse parseMemoryClaimResponse(
  String raw, {
  required Set<String> allowedFactAliases,
  required bool Function(String) permitsText,
}) {
  final text = raw.trim();
  if (text.isEmpty) {
    return const MemoryClaimResponse._(
      MemoryClaimResponseStatus.invalid,
      failure: MemoryClaimParseFailure.emptyContent,
    );
  }
  if (raw.length > _maxResponseLength) {
    return const MemoryClaimResponse._(
      MemoryClaimResponseStatus.invalid,
      failure: MemoryClaimParseFailure.tooLong,
    );
  }
  final json = stripStrictJsonFence(text);
  late final List<dynamic> rawClaims;
  try {
    checkUniqueStrictJsonKeys(json);
    final decoded = jsonDecode(json);
    // Envelope key `until` is not a version field; validate exact keys.
    final envelope = requireExactJsonObject(decoded, const {'claims'});
    final list = envelope['claims'];
    if (list is! List || list.length > memoryClaimMaxPerResponse) {
      return const MemoryClaimResponse._(
        MemoryClaimResponseStatus.invalid,
        failure: MemoryClaimParseFailure.invalidEnvelope,
      );
    }
    rawClaims = list;
  } on FormatException {
    return const MemoryClaimResponse._(
      MemoryClaimResponseStatus.invalid,
      failure: MemoryClaimParseFailure.malformedJson,
    );
  } catch (_) {
    return const MemoryClaimResponse._(
      MemoryClaimResponseStatus.invalid,
      failure: MemoryClaimParseFailure.malformedJson,
    );
  }
  if (rawClaims.isEmpty) return _empty;

  final claims = <MemoryClaimDraft>[];
  final reasons = <String, int>{};
  void reject(String reason) => reasons[reason] = (reasons[reason] ?? 0) + 1;
  for (final item in rawClaims) {
    MemoryClaimDraft? draft;
    String? failure;
    try {
      final parsed = _claim(item, allowedFactAliases);
      draft = parsed.draft;
      failure = parsed.failure;
    } on FormatException {
      failure = 'invalid_candidate';
    } catch (_) {
      failure = 'invalid_candidate';
    }
    if (draft == null) {
      reject(failure ?? 'invalid_candidate');
      continue;
    }
    var permitted = true;
    try {
      for (final field in [draft.statement, draft.when, ...draft.exceptions]) {
        if (field.isNotEmpty && !permitsText(field)) {
          permitted = false;
          break;
        }
      }
    } catch (_) {
      permitted = false;
    }
    if (!permitted) {
      reject('forbidden_text');
      continue;
    }
    claims.add(draft);
  }
  final rejected = reasons.values.fold<int>(0, (sum, count) => sum + count);
  if (claims.isEmpty) {
    return MemoryClaimResponse._(
      MemoryClaimResponseStatus.invalid,
      failure:
          reasons.keys.contains('forbidden_text') &&
              rejected == rawClaims.length &&
              reasons.length == 1
          ? MemoryClaimParseFailure.forbiddenText
          : MemoryClaimParseFailure.allCandidatesRejected,
      rejectedCount: rejected,
      rejectionReasons: Map.unmodifiable(reasons),
    );
  }
  return MemoryClaimResponse._(
    MemoryClaimResponseStatus.valid,
    claims: List.unmodifiable(claims),
    rejectedCount: rejected,
    rejectionReasons: Map.unmodifiable(reasons),
  );
}

({MemoryClaimDraft? draft, String? failure}) _claim(
  Object? value,
  Set<String> allowedAliases,
) {
  if (value is! Map<String, dynamic>) {
    return (draft: null, failure: 'invalid_candidate');
  }
  const allowedKeys = {
    'type',
    'statement',
    'when',
    'exceptions',
    'refs',
    'until',
  };
  if (!value.keys.every(allowedKeys.contains) ||
      !value.containsKey('type') ||
      !value.containsKey('statement') ||
      !value.containsKey('refs')) {
    return (draft: null, failure: 'invalid_candidate');
  }
  final item = value;
  final type = item['type'];
  if (type is! String) {
    return (draft: null, failure: 'invalid_candidate');
  }
  final parsedType = memoryClaimTypeFromName(type);
  if (parsedType == null) {
    return (draft: null, failure: 'unsupported_type');
  }
  final rawStatement = item['statement'];
  if (rawStatement is! String) {
    return (draft: null, failure: 'invalid_candidate');
  }
  final statement = rawStatement.trim();
  if (statement.isEmpty || statement.length > memoryClaimMaxStatementLength) {
    return (draft: null, failure: 'invalid_candidate');
  }
  final rawWhen = item['when'];
  if (rawWhen != null && rawWhen is! String) {
    return (draft: null, failure: 'invalid_candidate');
  }
  final when = ((rawWhen as String?) ?? '').trim();
  if (when.length > memoryClaimMaxWhenLength) {
    return (draft: null, failure: 'invalid_candidate');
  }
  final rawExceptions = item['exceptions'];
  final exceptions = <String>[];
  if (rawExceptions != null) {
    if (rawExceptions is! List ||
        rawExceptions.length > memoryClaimMaxExceptions) {
      return (draft: null, failure: 'invalid_candidate');
    }
    for (final entry in rawExceptions) {
      if (entry is! String) {
        return (draft: null, failure: 'invalid_candidate');
      }
      final text = entry.trim();
      if (text.isEmpty || text.length > memoryClaimMaxExceptionLength) {
        return (draft: null, failure: 'invalid_candidate');
      }
      if (!exceptions.contains(text)) exceptions.add(text);
    }
  }
  final rawRefs = item['refs'];
  if (rawRefs is! List ||
      rawRefs.isEmpty ||
      rawRefs.length > memoryClaimMaxRefs) {
    return (draft: null, failure: 'invalid_candidate');
  }
  final refs = <String>[];
  for (final alias in rawRefs) {
    if (alias is! String ||
        !allowedAliases.contains(alias) ||
        refs.contains(alias)) {
      return (draft: null, failure: 'invalid_reference');
    }
    refs.add(alias);
  }
  DateTime? until;
  try {
    until = parseExactZonedDate(item['until']);
  } on FormatException {
    return (draft: null, failure: 'invalid_timestamp');
  }
  return (
    draft: MemoryClaimDraft(
      type: parsedType,
      statement: statement,
      when: when,
      exceptions: List.unmodifiable(exceptions),
      refs: List.unmodifiable(refs),
      until: until,
    ),
    failure: null,
  );
}
