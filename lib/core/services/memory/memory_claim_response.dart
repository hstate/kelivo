import 'dart:convert';

import 'memory_cognition.dart';
import 'memory_strict_json.dart';

enum MemoryClaimResponseStatus { valid, empty, invalid }

final class MemoryClaimResponse {
  const MemoryClaimResponse._(this.status, {this.claims = const []});

  final MemoryClaimResponseStatus status;
  final List<MemoryClaimDraft> claims;
}

const _invalid = MemoryClaimResponse._(MemoryClaimResponseStatus.invalid);
const _empty = MemoryClaimResponse._(MemoryClaimResponseStatus.empty);
const _maxResponseLength = 16384;

/// Strict parser for the v1 claim synthesis protocol. Unknown keys, duplicate
/// keys, out-of-set aliases and unsupported types reject the whole response.
MemoryClaimResponse parseMemoryClaimResponse(
  String raw, {
  required Set<String> allowedFactAliases,
  required bool Function(String) permitsText,
}) {
  if (raw.length > _maxResponseLength) return _invalid;
  final text = raw.trim();
  final json = stripStrictJsonFence(text);
  late final List<MemoryClaimDraft> claims;
  try {
    checkUniqueStrictJsonKeys(json);
    final envelope = requireExactJsonObject(jsonDecode(json), const {'claims'});
    final rawClaims = envelope['claims'];
    if (rawClaims is! List || rawClaims.length > memoryClaimMaxPerResponse) {
      return _invalid;
    }
    claims = [for (final item in rawClaims) _claim(item, allowedFactAliases)];
  } on FormatException {
    return _invalid;
  }
  if (claims.isEmpty) return _empty;
  try {
    for (final claim in claims) {
      for (final field in [claim.statement, claim.when, ...claim.exceptions]) {
        if (field.isNotEmpty && !permitsText(field)) return _invalid;
      }
    }
  } catch (_) {
    return _invalid;
  }
  return MemoryClaimResponse._(
    MemoryClaimResponseStatus.valid,
    claims: List.unmodifiable(claims),
  );
}

MemoryClaimDraft _claim(Object? value, Set<String> allowedAliases) {
  final item = requireExactJsonObject(value, const {
    'type',
    'statement',
    'when',
    'exceptions',
    'refs',
    'until',
  });
  final type = item['type'];
  if (type is! String) throw const FormatException();
  final parsedType = memoryClaimTypeFromName(type);
  if (parsedType == null) throw const FormatException();
  final statement = _text(
    item['statement'],
    maxLength: memoryClaimMaxStatementLength,
  );
  final when = _text(
    item['when'],
    allowEmpty: true,
    maxLength: memoryClaimMaxWhenLength,
  );
  final rawExceptions = item['exceptions'];
  if (rawExceptions is! List ||
      rawExceptions.length > memoryClaimMaxExceptions) {
    throw const FormatException();
  }
  final exceptions = <String>[];
  for (final entry in rawExceptions) {
    final text = _text(entry, maxLength: memoryClaimMaxExceptionLength);
    if (!exceptions.contains(text)) exceptions.add(text);
  }
  final rawRefs = item['refs'];
  if (rawRefs is! List ||
      rawRefs.isEmpty ||
      rawRefs.length > memoryClaimMaxRefs) {
    throw const FormatException();
  }
  final refs = <String>[];
  for (final alias in rawRefs) {
    if (alias is! String ||
        !allowedAliases.contains(alias) ||
        refs.contains(alias)) {
      throw const FormatException();
    }
    refs.add(alias);
  }
  return MemoryClaimDraft(
    type: parsedType,
    statement: statement,
    when: when,
    exceptions: List.unmodifiable(exceptions),
    refs: List.unmodifiable(refs),
    until: parseExactZonedDate(item['until']),
  );
}

String _text(Object? value, {bool allowEmpty = false, required int maxLength}) {
  if (value is! String) throw const FormatException();
  final text = value.trim();
  if ((!allowEmpty && text.isEmpty) || text.length > maxLength) {
    throw const FormatException();
  }
  return text;
}

/// Rejects duplicate object keys before jsonDecode silently keeps the last.
