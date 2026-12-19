import 'dart:convert';

import 'package:http/http.dart' as http;

import '../logging/context_log_models.dart';
import 'memory_defaults_format.dart';

/// Plain-text scenario builder (R2/R4 contract).
///
/// The caller supplies clean authoritative messages and gets a standalone
/// request: `[system(systemPrompt+defaults), ...cleanMessages]`. This is the
/// shape the durable writer scenarios assert against; it is **not** the send
/// path. A real turn keeps its own request and only stacks one block onto it
/// with [stackIsolatedMemoryBlock].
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

/// Stacking mode (§10.3 last mile): keep the host's real request and add one
/// app-owned memory block to its system context.
///
/// The block is placed where the application already keeps every other owned
/// instruction segment, so the host keeps its system prompt, world book,
/// workspace/skills text, full history, media parts, attachments, tool
/// definitions and tool rounds exactly as built. No user text is rewritten and
/// no message is dropped, so a request with images, attachments, tool calls or
/// a long history no longer degrades to the last user message.
///
/// Only a fresh copy is returned: the host list and its message maps are never
/// mutated, so a retry, an overflow recovery or a second attempt selects and
/// stacks again from the same untouched host request, and the block appears at
/// most once per attempt. An empty [memoryBlock] returns the host request
/// unchanged, which is the fail-open path when memory is denied or unavailable.
/// Internal marker that makes an injected memory block reversible at the
/// last-mile dispatch check. It is stripped before provider serialization.
const String isolatedMemoryMarkerKey = '_kelivo_isolated_memory_block';

List<Map<String, dynamic>> stackIsolatedMemoryBlock(
  List<Map<String, dynamic>> hostMessages, {
  required String memoryBlock,
}) {
  final stacked = [
    for (final message in hostMessages) Map<String, dynamic>.of(message),
  ];
  final block = memoryBlock.trim();
  if (block.isEmpty) return stacked;
  final head = stacked.isEmpty ? null : stacked.first;
  if (head != null && head['role'] == 'system') {
    final content = head['content'];
    if (content is String) {
      head['content'] = '$content\n\n$block';
      head[isolatedMemoryMarkerKey] = {'block': block, 'merged': true};
      ContextSegmentTags.append(
        head,
        source: ContextSource.memorySnapshot,
        length: 2 + block.length,
      );
      return stacked;
    }
    // A structured system context keeps its own shape; the block follows it as
    // its own system segment instead of rewriting anything the host built.
    stacked.insert(1, _memorySystemSegment(block));
    return stacked;
  }
  stacked.insert(0, _memorySystemSegment(block));
  return stacked;
}

/// Removes one previously stacked app-owned block (and its marker), returning
/// fresh message maps. Used by dispatch-time revalidation before selecting a
/// fresh block for the current permissions and dependencies.
List<Map<String, dynamic>> stripIsolatedMemoryBlock(
  List<Map<String, dynamic>> messages,
) {
  final out = <Map<String, dynamic>>[];
  for (final message in messages) {
    final copy = Map<String, dynamic>.of(message);
    final marker = copy.remove(isolatedMemoryMarkerKey);
    if (marker is Map) {
      final block = marker['block'];
      if (block is String && block.isNotEmpty) {
        if (marker['merged'] == true) {
          final content = copy['content'];
          final suffix = '\n\n$block';
          if (content is String && content.endsWith(suffix)) {
            copy['content'] = content.substring(
              0,
              content.length - suffix.length,
            );
          }
        } else if (copy['role'] == 'system' && copy['content'] == block) {
          continue;
        }
      }
    }
    out.add(copy);
  }
  return out;
}

/// Drops only the internal marker, keeping the stacked block text. Preview
/// surfaces use this so no internal dispatch key appears in assembled output.
void clearIsolatedMemoryMarkers(List<Map<String, dynamic>> messages) {
  for (final message in messages) {
    message.remove(isolatedMemoryMarkerKey);
  }
}

/// Pure, non-mutating variant used at the last dispatch boundary: the model
/// must receive the stacked memory block, but never the internal marker key.
List<Map<String, dynamic>> withoutIsolatedMemoryMarkers(
  List<Map<String, dynamic>> messages,
) => [
  for (final message in messages)
    Map<String, dynamic>.of(message)..remove(isolatedMemoryMarkerKey),
];

Map<String, dynamic> _memorySystemSegment(String block) {
  final message = <String, dynamic>{
    'role': 'system',
    'content': block,
    isolatedMemoryMarkerKey: {'block': block, 'merged': false},
  };
  ContextSegmentTags.append(
    message,
    source: ContextSource.memorySnapshot,
    length: block.length,
  );
  return message;
}

/// The app-owned memory blocks carried by one resolved request.
///
/// Captured before [withoutIsolatedMemoryMarkers] removes the marker for the
/// provider payload. The blocks are the only text a continuation may strip;
/// host content, tools and media never match them.
List<String> isolatedMemoryBlocks(List<Map<String, dynamic>> messages) {
  final blocks = <String>[];
  for (final message in messages) {
    final marker = message[isolatedMemoryMarkerKey];
    if (marker is! Map) continue;
    final block = marker['block'];
    if (block is String && block.trim().isNotEmpty) blocks.add(block);
  }
  return blocks;
}

/// Removes previously stacked app-owned memory text from one system string.
///
/// A merged block was appended as `\n\n$block`; a standalone segment is the
/// whole string. Any other occurrence of the exact block is removed as well so
/// a continuation cannot resend stale memory through another shape.
String stripIsolatedMemoryText(String text, List<String> blocks) {
  var out = text;
  for (final block in blocks) {
    if (block.isEmpty || !out.contains(block)) continue;
    final merged = '\n\n$block';
    if (out == block || out == merged) {
      out = '';
      continue;
    }
    if (out.startsWith('$block\n\n')) {
      out = out.substring(block.length + 2);
      continue;
    }
    if (out.startsWith('$block\n')) {
      out = out.substring(block.length + 1);
      continue;
    }
    if (out.endsWith(merged)) {
      out = out.substring(0, out.length - merged.length);
      continue;
    }
    if (out.endsWith(block)) {
      out = out.substring(0, out.length - block.length);
      continue;
    }
    out = out.replaceAll(merged, '').replaceAll(block, '');
  }
  return out;
}

({Map<String, dynamic>? part, bool changed}) _stripTextPart(
  Map<String, dynamic> input,
  List<String> blocks,
) {
  final out = Map<String, dynamic>.of(input);
  var changed = false;
  for (final key in const ['text', 'content']) {
    final value = out[key];
    if (value is String) {
      final cleaned = stripIsolatedMemoryText(value, blocks);
      if (cleaned != value) {
        changed = true;
        out[key] = cleaned;
      }
    }
  }
  if (!changed) return (part: out, changed: false);
  final text = out['text'] is String
      ? out['text'] as String
      : out['content'] is String
      ? out['content'] as String
      : '';
  if (text.trim().isEmpty) return (part: null, changed: true);
  return (part: out, changed: true);
}

({List<dynamic> parts, bool changed}) _stripTextParts(
  List<dynamic> raw,
  List<String> blocks,
) {
  var changed = false;
  final out = <dynamic>[];
  for (final item in raw) {
    if (item is String) {
      final cleaned = stripIsolatedMemoryText(item, blocks);
      if (cleaned != item) {
        changed = true;
        if (cleaned.trim().isEmpty) continue;
        out.add(cleaned);
      } else {
        out.add(item);
      }
      continue;
    }
    if (item is Map) {
      final result = _stripTextPart(Map<String, dynamic>.from(item), blocks);
      if (result.changed) {
        changed = true;
        final part = result.part;
        if (part != null) out.add(part);
      } else {
        out.add(item);
      }
      continue;
    }
    out.add(item);
  }
  return (parts: out, changed: changed);
}

({Map<String, dynamic>? message, bool changed}) _stripSystemMessage(
  Map<String, dynamic> input,
  List<String> blocks,
) {
  final out = Map<String, dynamic>.of(input);
  final content = out['content'];
  if (content is String) {
    final cleaned = stripIsolatedMemoryText(content, blocks);
    if (cleaned == content) return (message: out, changed: false);
    if (cleaned.trim().isEmpty) return (message: null, changed: true);
    out['content'] = cleaned;
    return (message: out, changed: true);
  }
  if (content is List) {
    final result = _stripTextParts(content, blocks);
    if (!result.changed) return (message: out, changed: false);
    if (result.parts.isEmpty) return (message: null, changed: true);
    out['content'] = result.parts;
    return (message: out, changed: true);
  }
  if (content is Map) {
    final result = _stripTextPart(Map<String, dynamic>.from(content), blocks);
    if (!result.changed) return (message: out, changed: false);
    final part = result.part;
    if (part == null) return (message: null, changed: true);
    out['content'] = part;
    return (message: out, changed: true);
  }
  return (message: out, changed: false);
}

List<dynamic> _stripMessageList(List<dynamic> raw, List<String> blocks) {
  var changed = false;
  final out = <dynamic>[];
  for (final item in raw) {
    if (item is Map) {
      final map = Map<String, dynamic>.from(item);
      final role = map['role']?.toString();
      if (role == 'system' || role == 'developer') {
        final result = _stripSystemMessage(map, blocks);
        if (result.changed) {
          changed = true;
          final message = result.message;
          if (message != null) out.add(message);
          continue;
        }
        out.add(item);
        continue;
      }
    }
    out.add(item);
  }
  return changed ? out : raw;
}

void _stripTopLevelSystemText(
  Map<String, dynamic> body,
  String key,
  List<String> blocks,
) {
  if (!body.containsKey(key)) return;
  final raw = body[key];
  if (raw is String) {
    final cleaned = stripIsolatedMemoryText(raw, blocks);
    if (cleaned == raw) return;
    if (cleaned.trim().isEmpty) {
      body.remove(key);
    } else {
      body[key] = cleaned;
    }
    return;
  }
  if (raw is List) {
    final result = _stripTextParts(raw, blocks);
    if (!result.changed) return;
    if (result.parts.isEmpty) {
      body.remove(key);
    } else {
      body[key] = result.parts;
    }
    return;
  }
  if (raw is Map) {
    final result = _stripTextPart(Map<String, dynamic>.from(raw), blocks);
    if (!result.changed) return;
    final part = result.part;
    if (part == null) {
      body.remove(key);
    } else {
      body[key] = part;
    }
  }
}

void _stripSystemInstructionField(
  Map<String, dynamic> body,
  String key,
  List<String> blocks,
) {
  if (!body.containsKey(key)) return;
  final raw = body[key];
  if (raw is String) {
    final cleaned = stripIsolatedMemoryText(raw, blocks);
    if (cleaned == raw) return;
    if (cleaned.trim().isEmpty) {
      body.remove(key);
    } else {
      body[key] = cleaned;
    }
    return;
  }
  if (raw is List) {
    final result = _stripTextParts(raw, blocks);
    if (!result.changed) return;
    if (result.parts.isEmpty) {
      body.remove(key);
    } else {
      body[key] = result.parts;
    }
    return;
  }
  if (raw is Map) {
    final map = Map<String, dynamic>.from(raw);
    var changed = false;
    final parts = map['parts'];
    if (parts is List) {
      final result = _stripTextParts(parts, blocks);
      if (result.changed) {
        changed = true;
        if (result.parts.isEmpty) {
          body.remove(key);
          return;
        }
        map['parts'] = result.parts;
      }
    }
    final text = map['text'];
    if (text is String) {
      final cleaned = stripIsolatedMemoryText(text, blocks);
      if (cleaned != text) {
        changed = true;
        if (cleaned.trim().isEmpty) {
          body.remove(key);
          return;
        }
        map['text'] = cleaned;
      }
    }
    if (changed) body[key] = map;
  }
}

/// Removes the app-owned memory block from a serialized request body when a
/// continuation can no longer re-run the resolver for the current permissions.
///
/// Only system/instruction fields are touched: chat-completions `messages`,
/// Responses `instructions`/`input`, Claude `system`, and Gemini
/// `systemInstruction`. Host conversation history, tools and media are kept
/// byte-for-byte.
Map<String, dynamic> stripIsolatedMemoryFromRequestBody(
  Map<String, dynamic> body,
  List<String> blocks,
) {
  final wanted = [
    for (final block in blocks)
      if (block.isNotEmpty) block,
  ];
  if (wanted.isEmpty) return body;
  _stripTopLevelSystemText(body, 'instructions', wanted);
  _stripTopLevelSystemText(body, 'system', wanted);
  _stripSystemInstructionField(body, 'systemInstruction', wanted);
  _stripSystemInstructionField(body, 'system_instruction', wanted);
  for (final key in const ['messages', 'input', 'contents']) {
    final raw = body[key];
    if (raw is List) {
      body[key] = _stripMessageList(raw, wanted);
    }
  }
  return body;
}

/// Appends one freshly resolved app-owned memory block to the system slot of
/// a serialized provider request body.
///
/// Only system/instruction fields are touched. The append mirrors where the
/// memory block lived on the initial request so host messages, tools, media
/// and the provider envelope remain unchanged.
Map<String, dynamic> appendIsolatedMemoryBlockToRequestBody(
  Map<String, dynamic> body,
  String block,
) {
  final trimmed = block.trim();
  if (trimmed.isEmpty) return body;
  void appendString(String key) {
    final current = body[key];
    if (current is String) {
      body[key] = current.trim().isEmpty ? trimmed : '$current\n\n$trimmed';
    } else if (current == null) {
      body[key] = trimmed;
    } else if (current is List) {
      body[key] = [
        ...current,
        {'type': 'text', 'text': trimmed},
      ];
    }
  }

  void appendGemini(String key) {
    final current = body[key];
    if (current is String) {
      body[key] = current.trim().isEmpty ? trimmed : '$current\n\n$trimmed';
      return;
    }
    if (current is Map) {
      final map = Map<String, dynamic>.from(current);
      final parts = map['parts'];
      if (parts is List) {
        map['parts'] = [
          ...parts,
          {'text': trimmed},
        ];
      } else {
        map['parts'] = [
          {'text': trimmed},
        ];
      }
      body[key] = map;
      return;
    }
    body[key] = {
      'parts': [
        {'text': trimmed},
      ],
    };
  }

  if (body.containsKey('instructions')) {
    appendString('instructions');
    return body;
  }
  if (body.containsKey('system')) {
    appendString('system');
    return body;
  }
  if (body.containsKey('systemInstruction')) {
    appendGemini('systemInstruction');
    return body;
  }
  if (body.containsKey('system_instruction')) {
    appendGemini('system_instruction');
    return body;
  }
  final messages = body['messages'];
  if (messages is List) {
    for (final item in messages) {
      if (item is! Map) continue;
      final role = item['role'];
      if (role != 'system' && role != 'developer') continue;
      final content = item['content'];
      if (content is String) {
        item['content'] = content.trim().isEmpty
            ? trimmed
            : '$content\n\n$trimmed';
      } else if (content is List) {
        content.add({'type': 'text', 'text': trimmed});
      } else {
        item['content'] = trimmed;
      }
      return body;
    }
    messages.insert(0, {'role': 'system', 'content': trimmed});
    return body;
  }
  final input = body['input'];
  if (input is List) {
    for (final item in input) {
      if (item is! Map) continue;
      final role = item['role'];
      if (role != 'system' && role != 'developer') continue;
      final content = item['content'];
      if (content is String) {
        item['content'] = content.trim().isEmpty
            ? trimmed
            : '$content\n\n$trimmed';
      } else if (content is List) {
        content.add({'type': 'text', 'text': trimmed});
      } else {
        item['content'] = trimmed;
      }
      return body;
    }
    input.insert(0, {'role': 'system', 'content': trimmed});
    return body;
  }
  if (input is String) {
    body['instructions'] = trimmed;
  }
  return body;
}

/// Guards tool follow-up requests on the same HTTP client as the initial call.
///
/// [resolveDispatchMessages] runs once per attempt, right before the provider
/// starts its first request. Provider tool rounds then rebuild a fresh request
/// while permissions, data and budget may have changed. The callback returns
/// the latest verified block for this actual follow-up, or empty to fail
/// closed (removing the stale block). A provider that dropped the block from
/// its own message base simply gets the fresh block appended to its system
/// slot here.
class IsolatedMemoryContinuationClient extends http.BaseClient {
  IsolatedMemoryContinuationClient(
    this._inner, {
    required List<String> memoryBlocks,
    List<String>? seenBlocks,
    Future<String> Function(int extraInputTokens)? resolveFollowUpBlock,
  }) : _blocks = [
         for (final block in memoryBlocks)
           if (block.trim().isNotEmpty) block,
       ],
       _resolveFollowUpBlock = resolveFollowUpBlock,
       _seenBlocks = seenBlocks ?? <String>[] {
    _seenBlocks.addAll(_blocks);
  }

  final http.Client _inner;
  final List<String> _blocks;
  final Future<String> Function(int extraInputTokens)? _resolveFollowUpBlock;
  final List<String> _seenBlocks;
  bool _initialMemoryRequestSeen = false;
  int _initialBodyLength = 0;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (_blocks.isEmpty || request is! http.Request) {
      return _inner.send(request);
    }
    final contentType = _headerValue(request, 'content-type').toLowerCase();
    if (!contentType.contains('json')) return _inner.send(request);
    final bytes = request.bodyBytes;
    if (bytes.isEmpty) return _inner.send(request);
    final text = utf8.decode(bytes, allowMalformed: true);
    if (!_initialMemoryRequestSeen) {
      if (!_containsBlock(text)) return _inner.send(request);
      _initialMemoryRequestSeen = true;
      _initialBodyLength = bytes.length;
      _seenBlocks.addAll(_blocks);
      return _inner.send(request);
    }
    dynamic decoded;
    try {
      decoded = jsonDecode(text);
    } catch (_) {
      return _inner.send(request);
    }
    if (decoded is! Map) return _inner.send(request);
    final body = Map<String, dynamic>.from(decoded);
    // Ignore auxiliary JSON calls on this client that are not model requests.
    if (!_isModelRequestBody(body)) return _inner.send(request);
    stripIsolatedMemoryFromRequestBody(body, _seenBlocks);
    String fresh = '';
    if (_resolveFollowUpBlock != null) {
      final delta = bytes.length - _initialBodyLength;
      try {
        fresh = await _resolveFollowUpBlock(delta > 0 ? delta ~/ 3 + 32 : 32);
      } catch (_) {
        fresh = '';
      }
    }
    final trimmedFresh = fresh.trim();
    if (trimmedFresh.isNotEmpty) {
      appendIsolatedMemoryBlockToRequestBody(body, trimmedFresh);
      _seenBlocks.add(trimmedFresh);
    }
    final clone = http.Request(request.method, request.url)
      ..headers.addAll(request.headers)
      ..followRedirects = request.followRedirects
      ..maxRedirects = request.maxRedirects
      ..persistentConnection = request.persistentConnection
      ..bodyBytes = utf8.encode(jsonEncode(body));
    clone.headers.removeWhere(
      (key, _) => key.toLowerCase() == 'content-length',
    );
    return _inner.send(clone);
  }

  bool _isModelRequestBody(Map<String, dynamic> body) {
    if (body['instructions'] is String) return true;
    if (body['system'] != null) return true;
    if (body['systemInstruction'] != null) return true;
    if (body['system_instruction'] != null) return true;
    if (body['messages'] is List) return true;
    if (body['input'] != null) return true;
    if (body['contents'] is List) return true;
    return false;
  }

  bool _containsBlock(String text) {
    for (final block in _blocks) {
      if (text.contains(block)) return true;
      final encoded = jsonEncode(block);
      if (encoded.length > 1 &&
          text.contains(encoded.substring(1, encoded.length - 1))) {
        return true;
      }
    }
    return false;
  }

  String _headerValue(http.BaseRequest request, String name) {
    final target = name.toLowerCase();
    for (final entry in request.headers.entries) {
      if (entry.key.toLowerCase() == target) return entry.value;
    }
    return '';
  }

  @override
  void close() => _inner.close();
}
