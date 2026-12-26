import 'dart:convert';

import 'package:crypto/crypto.dart';

const automaticFigureArtifactKind = 'automatic_visualization_v1';
const _maxStoredLength = 530000;

String _figureKey(String markerKey) =>
    sha256.convert(utf8.encode(markerKey)).toString();

Map<String, String> _readFigures(String? raw) {
  if (raw == null || raw.length > _maxStoredLength) return {};
  try {
    final value = jsonDecode(raw);
    if (value is! Map || value.length > 4) return {};
    return {
      for (final entry in value.entries)
        if (entry.key is String &&
            entry.value is String &&
            (entry.value as String).length <= 64000)
          (entry.key as String): entry.value as String,
    };
  } on FormatException {
    return {};
  }
}

String? lookupAutomaticFigureArtifact(String? raw, String markerKey) =>
    _readFigures(raw)[_figureKey(markerKey)];

String writeAutomaticFigureArtifact(String? raw, String markerKey, String svg) {
  final previous = _readFigures(raw);
  final key = _figureKey(markerKey);
  previous.remove(key);
  while (previous.length >= 4) {
    previous.remove(previous.keys.first);
  }
  previous[key] = svg;
  return jsonEncode(previous);
}
