import 'dart:convert';

import 'memory_strict_json.dart';

enum MemoryWriterResponseStatus { valid, empty, invalid, blocked }

enum MemoryWriterCandidateKind {
  fact,
  instruction,
  observation,
  correction,
  forgetRequest,
}

typedef MemoryWriterCandidate = ({
  MemoryWriterCandidateKind kind,
  String text,
  List<String> sources,
  DateTime? until,
  String? replaces,
});

typedef MemoryWriterActivityCandidate = ({
  String topic,
  String decision,
  String open,
  List<String> sources,
});

final class MemoryWriterResponse {
  const MemoryWriterResponse._(
    this.status, {
    this.items = const [],
    this.activity,
  });

  final MemoryWriterResponseStatus status;
  final List<MemoryWriterCandidate> items;
  final MemoryWriterActivityCandidate? activity;
}

const _invalid = MemoryWriterResponse._(MemoryWriterResponseStatus.invalid);
const _blocked = MemoryWriterResponse._(MemoryWriterResponseStatus.blocked);
const _empty = MemoryWriterResponse._(MemoryWriterResponseStatus.empty);
const _maxResponseLength = 16384;
const _maxTextLength = 400;
const _kinds = {
  'fact': MemoryWriterCandidateKind.fact,
  'instruction': MemoryWriterCandidateKind.instruction,
  'observation': MemoryWriterCandidateKind.observation,
  'correction': MemoryWriterCandidateKind.correction,
  'forget_request': MemoryWriterCandidateKind.forgetRequest,
};

/// Parses one bounded v1 response. Aliases come from the current authorized
/// user window; this does not confirm the source, semantic claim or any write.
/// A refused or broken text policy never turns a nonempty result into success.
MemoryWriterResponse parseMemoryWriterResponse(
  String raw, {
  required Set<String> allowedUserAliases,
  required bool summaryEnabled,
  required bool Function(String) permitsText,
}) {
  if (raw.length > _maxResponseLength) return _invalid;
  final text = raw.trim();
  final json = stripStrictJsonFence(text);
  late final List<MemoryWriterCandidate> items;
  late final MemoryWriterActivityCandidate? activity;
  try {
    checkUniqueStrictJsonKeys(json);
    final envelope = requireExactJsonObject(jsonDecode(json), const {
      'v',
      'items',
      'activity',
    });
    final version = envelope['v'];
    final rawItems = envelope['items'];
    if (version is! int ||
        version != 1 ||
        rawItems is! List ||
        rawItems.length > 12) {
      return _invalid;
    }
    items = [for (final item in rawItems) _item(item, allowedUserAliases)];
    final rawActivity = envelope['activity'];
    if (rawActivity == null) {
      activity = null;
    } else {
      if (!summaryEnabled) return _invalid;
      activity = _activity(rawActivity, allowedUserAliases);
    }
  } on FormatException {
    return _invalid;
  }
  if (items.isEmpty && activity == null) return _empty;
  try {
    for (final item in items) {
      if (!permitsText(item.text)) return _blocked;
    }
    final summary = activity;
    if (summary != null) {
      for (final field in [summary.topic, summary.decision, summary.open]) {
        if (field.isNotEmpty && !permitsText(field)) return _blocked;
      }
    }
  } catch (_) {
    return _blocked;
  }
  return MemoryWriterResponse._(
    MemoryWriterResponseStatus.valid,
    items: List.unmodifiable(items),
    activity: activity,
  );
}

MemoryWriterCandidate _item(Object? value, Set<String> allowed) {
  if (value is! Map) throw const FormatException();
  final rawKind = value['kind'];
  final kind = rawKind is String ? _kinds[rawKind] : null;
  if (kind == null) throw const FormatException();
  final isCorrection = kind == MemoryWriterCandidateKind.correction;
  final item = requireExactJsonObject(value, {
    'kind',
    'text',
    'sources',
    'until',
    if (isCorrection) 'replaces',
  });
  return (
    kind: kind,
    text: _text(item['text']),
    sources: _sources(item['sources'], allowed),
    until: parseExactZonedDate(item['until']),
    replaces: isCorrection ? _text(item['replaces']) : null,
  );
}

MemoryWriterActivityCandidate _activity(Object? value, Set<String> allowed) {
  final activity = requireExactJsonObject(value, const {
    'topic',
    'decision',
    'open',
    'sources',
  });
  final topic = _text(activity['topic'], allowEmpty: true);
  final decision = _text(activity['decision'], allowEmpty: true);
  final open = _text(activity['open'], allowEmpty: true);
  if (topic.isEmpty && decision.isEmpty && open.isEmpty) {
    throw const FormatException();
  }
  return (
    topic: topic,
    decision: decision,
    open: open,
    sources: _sources(activity['sources'], allowed),
  );
}

String _text(Object? value, {bool allowEmpty = false}) {
  if (value is! String) throw const FormatException();
  final text = value.trim();
  if ((!allowEmpty && text.isEmpty) || text.length > _maxTextLength) {
    throw const FormatException();
  }
  return text;
}

List<String> _sources(Object? value, Set<String> allowed) {
  if (value is! List || value.isEmpty || value.length > 4) {
    throw const FormatException();
  }
  final sources = <String>{};
  for (final alias in value) {
    if (alias is! String || !allowed.contains(alias) || !sources.add(alias)) {
      throw const FormatException();
    }
  }
  return List.unmodifiable(sources);
}

/// Walks structural tokens before materializing a map, where duplicate keys
/// would already be lost. The standard decoder still validates all JSON syntax.
