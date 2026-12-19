import 'memory_defaults_format.dart';

/// R2 test route: the caller supplies clean authoritative messages, never
/// legacy request snapshots. The primary model still receives the current
/// user turn separately and is explicitly told it overrides defaults.
List<Map<String, dynamic>> buildIsolatedWriterRequest({
  required List<Map<String, dynamic>> cleanMessages,
  String? systemPrompt,
  String? instruction,
  List<String> instructions = const [],
  String? defaultsSuffix,
}) {
  final lines = <String>[];
  final base = systemPrompt?.trim() ?? '';
  if (base.isNotEmpty) lines.add(base);
  final defaults = [
    if (instruction != null) instruction,
    ...instructions,
  ].where((text) => text.trim().isNotEmpty).toSet().toList();
  final suffix = defaultsSuffix ?? formatDefaultsSuffix(defaults);
  if (suffix.isNotEmpty) lines.add(suffix);
  return [
    if (lines.isNotEmpty) {'role': 'system', 'content': lines.join('\n\n')},
    for (final message in cleanMessages) Map<String, dynamic>.of(message),
  ];
}
