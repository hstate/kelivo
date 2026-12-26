import 'dart:convert';

import '../../models/assistant.dart';
import '../../models/memory_entry.dart';
import '../../models/user_profile_field.dart';
import 'memory_prompts.dart';

/// Status of parsing a [MemoryWriter] LLM response.
enum MemoryWriterParseStatus { ok, empty, truncated, malformed }

class MemoryWriterItem {
  const MemoryWriterItem({
    required this.type,
    required this.content,
    required this.evidenceKind,
    this.importance = MemoryImportance.normal,
    this.scopeAttr,
    this.sourceAliases = const <String>[],
    this.validUntil,
    this.replaces,
  });

  final MemoryType type;
  final String content;
  final MemoryEvidenceKind evidenceKind;
  final MemoryImportance importance;
  final String? scopeAttr;
  final List<String> sourceAliases;
  final DateTime? validUntil;
  final String? replaces;
}

class MemoryWriterActivity {
  const MemoryWriterActivity({
    required this.topic,
    this.currentTask,
    this.decisions = const <String>[],
    this.openQuestions = const <String>[],
  });

  final String topic;
  final String? currentTask;
  final List<String> decisions;
  final List<String> openQuestions;
}

class MemoryWriterParseResult {
  const MemoryWriterParseResult({
    required this.status,
    this.items = const <MemoryWriterItem>[],
    this.profileUpdates = const <String, String>{},
    this.activity,
    this.droppedItems = 0,
    this.error,
  });

  final MemoryWriterParseStatus status;
  final List<MemoryWriterItem> items;
  final Map<String, String> profileUpdates;
  final MemoryWriterActivity? activity;
  final int droppedItems;
  final String? error;

  bool get ok =>
      status == MemoryWriterParseStatus.ok ||
      status == MemoryWriterParseStatus.empty;
}

/// Window message passed into [MemoryWriter].
class MemoryWriterMessage {
  const MemoryWriterMessage({
    required this.id,
    required this.role,
    required this.text,
    required this.timestamp,
  });

  final String id;
  final String role;
  final String text;
  final DateTime timestamp;
}

/// Single-pass Memory Writer: replaces Gatekeeper + Extractor + ProfileDistiller.
///
/// Pure prompt builder and tolerant JSON parser — no I/O or database calls.
abstract final class MemoryWriter {
  MemoryWriter._();

  static const int maxItems = 12;
  static const int maxContentChars = 400;

  static final RegExp _jsonFence = RegExp(
    r'```(?:json)?\s*([\s\S]*?)```',
    caseSensitive: false,
  );

  /// Formats [messages] with short user aliases (`u1`, `u2`, ...) and returns
  /// both the prompt transcript and alias -> message mapping.
  static ({String transcript, Map<String, MemoryWriterMessage> userAliases})
  formatConversation(
    List<MemoryWriterMessage> messages,
    MemoryPromptLang lang,
  ) {
    final aliases = <String, MemoryWriterMessage>{};
    final buf = StringBuffer();
    var userIndex = 0;
    for (final msg in messages) {
      final text = msg.text.trim();
      if (text.isEmpty) continue;
      if (buf.isNotEmpty) buf.writeln('\n');
      if (msg.role == 'user') {
        userIndex++;
        final alias = 'u$userIndex';
        aliases[alias] = msg;
        final label = lang == MemoryPromptLang.zh ? '用户' : 'User';
        buf.write('[$alias] $label: $text');
      } else if (msg.role == 'assistant') {
        final label = lang == MemoryPromptLang.zh ? '助手' : 'Assistant';
        buf.write('$label: $text');
      }
    }
    return (transcript: buf.toString(), userAliases: aliases);
  }

  static String resolveTemplate({
    required MemoryPromptLang lang,
    String? overrideZh,
    String? overrideEn,
  }) {
    final candidate = (lang == MemoryPromptLang.zh ? overrideZh : overrideEn)
        ?.trim();
    if (candidate != null && candidate.isNotEmpty) return candidate;
    return lang == MemoryPromptLang.zh
        ? MemoryPrompts.writerZh
        : MemoryPrompts.writerEn;
  }

  static String buildPrompt({
    required MemoryPromptLang lang,
    required String conversationText,
    required String existingMemory,
    required MemoryWriteScope writeScope,
    required bool includeProfile,
    required bool includeActivity,
    required DateTime now,
    String? overrideZh,
    String? overrideEn,
  }) {
    final zh = lang == MemoryPromptLang.zh;
    final scopeRule =
        writeScope == MemoryWriteScope.toolDefaultGlobal ||
            writeScope == MemoryWriteScope.toolDefaultAssistant
        ? (zh
              ? '- 仅对当前助手成立的条目设 "scope":"assistant"，跨助手成立的设 "scope":"global"。'
              : '- Set "scope":"assistant" for assistant-only items, "scope":"global" for cross-assistant items.')
        : '';
    final profileRule = includeProfile
        ? (zh
              ? '- 仅当用户本轮明确说出姓名/称呼、语言、时区、职业、地点等基础资料时，写入 "profileUpdates"（合法键：${UserProfileField.knownKeys.join(', ')}）。'
              : '- Only when the user explicitly states core profile fields, put them in "profileUpdates" (keys: ${UserProfileField.knownKeys.join(', ')}).')
        : (zh
              ? '- "profileUpdates" 必须为 {}。'
              : '- "profileUpdates" must be {}.');
    final activityRule = includeActivity
        ? (zh
              ? '- 可在 "activity" 中给出本段对话的简洁进展：{"topic":"...","currentTask":"...","decisions":[...],"openQuestions":[...]}。无明显主题时为 null。'
              : '- Optionally summarize ongoing progress in "activity": {"topic":"...","currentTask":"...","decisions":[...],"openQuestions":[...]}. Otherwise null.')
        : (zh ? '- "activity" 必须为 null。' : '- "activity" must be null.');
    final extraRules = [
      if (scopeRule.isNotEmpty) scopeRule,
      profileRule,
      activityRule,
    ].join('\n');

    final utc = now.toUtc();
    final currentDate =
        '${utc.year.toString().padLeft(4, '0')}-'
        '${utc.month.toString().padLeft(2, '0')}-'
        '${utc.day.toString().padLeft(2, '0')}';

    return resolveTemplate(
          lang: lang,
          overrideZh: overrideZh,
          overrideEn: overrideEn,
        )
        .replaceAll('{{currentDate}}', currentDate)
        .replaceAll('{{extraRules}}', extraRules)
        .replaceAll(
          '{{existingMemory}}',
          existingMemory.trim().isEmpty
              ? (zh ? '（无）' : '(none)')
              : existingMemory.trim(),
        )
        .replaceAll('{{conversation}}', conversationText);
  }

  /// Extracts a single JSON object safely and validates items individually so
  /// one imperfect candidate does not discard valid items in the batch.
  static MemoryWriterParseResult parse(
    String raw, {
    required bool includeProfile,
    required bool includeActivity,
  }) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) {
      return const MemoryWriterParseResult(
        status: MemoryWriterParseStatus.malformed,
        error: 'empty_response',
      );
    }

    final jsonText = _extractSingleJsonObject(trimmed);
    if (jsonText == null) {
      final looksTruncated = trimmed.contains('{') && !trimmed.contains('}');
      return MemoryWriterParseResult(
        status: looksTruncated
            ? MemoryWriterParseStatus.truncated
            : MemoryWriterParseStatus.malformed,
        error: looksTruncated ? 'truncated_json' : 'no_json_object',
      );
    }

    final Object? decoded;
    try {
      decoded = jsonDecode(jsonText);
    } on FormatException {
      final looksTruncated = !jsonText.trimRight().endsWith('}');
      return MemoryWriterParseResult(
        status: looksTruncated
            ? MemoryWriterParseStatus.truncated
            : MemoryWriterParseStatus.malformed,
        error: looksTruncated ? 'truncated_json' : 'invalid_json',
      );
    }

    if (decoded is! Map) {
      return const MemoryWriterParseResult(
        status: MemoryWriterParseStatus.malformed,
        error: 'json_not_object',
      );
    }

    final map = decoded.map((k, v) => MapEntry(k.toString(), v));
    final rawItems = map['items'];
    final items = <MemoryWriterItem>[];
    var dropped = 0;
    if (rawItems != null) {
      if (rawItems is! List) {
        return const MemoryWriterParseResult(
          status: MemoryWriterParseStatus.malformed,
          error: 'items_not_list',
        );
      }
      for (final rawItem in rawItems.take(maxItems)) {
        final parsed = _parseItem(rawItem);
        if (parsed == null) {
          dropped++;
          continue;
        }
        items.add(parsed);
      }
      if (rawItems.length > maxItems) {
        dropped += rawItems.length - maxItems;
      }
    }

    final profileUpdates = <String, String>{};
    if (includeProfile && map['profileUpdates'] is Map) {
      final rawProfile = map['profileUpdates'] as Map;
      for (final entry in rawProfile.entries) {
        final key = entry.key.toString().trim();
        final value = entry.value?.toString().trim() ?? '';
        if (UserProfileField.isValidKey(key) &&
            value.isNotEmpty &&
            value.length <= 160) {
          profileUpdates[key] = value;
        }
      }
    }

    final activity = includeActivity ? _parseActivity(map['activity']) : null;

    if (items.isEmpty && profileUpdates.isEmpty && activity == null) {
      if (dropped > 0 && rawItems is List && rawItems.isNotEmpty) {
        return MemoryWriterParseResult(
          status: MemoryWriterParseStatus.malformed,
          droppedItems: dropped,
          error: 'all_items_invalid',
        );
      }
      return MemoryWriterParseResult(
        status: MemoryWriterParseStatus.empty,
        droppedItems: dropped,
      );
    }

    return MemoryWriterParseResult(
      status: MemoryWriterParseStatus.ok,
      items: List<MemoryWriterItem>.unmodifiable(items),
      profileUpdates: Map<String, String>.unmodifiable(profileUpdates),
      activity: activity,
      droppedItems: dropped,
    );
  }

  /// Resolves item alias strings to verified [MemorySourceRef]s from this window.
  static List<MemorySourceRef> resolveSources({
    required String conversationId,
    required List<String> aliases,
    required Map<String, MemoryWriterMessage> userAliases,
    required DateTime fallbackTime,
  }) {
    final refs = <MemorySourceRef>[];
    final seen = <String>{};
    for (final alias in aliases) {
      final msg = userAliases[alias.trim().toLowerCase()];
      if (msg == null || !seen.add(msg.id)) continue;
      refs.add(
        MemorySourceRef(
          conversationId: conversationId,
          messageId: msg.id,
          observedAt: msg.timestamp,
        ),
      );
    }
    if (refs.isNotEmpty) return refs;
    if (userAliases.isNotEmpty) {
      final latest = userAliases.values.last;
      return [
        MemorySourceRef(
          conversationId: conversationId,
          messageId: latest.id,
          observedAt: latest.timestamp,
        ),
      ];
    }
    return [
      MemorySourceRef(conversationId: conversationId, observedAt: fallbackTime),
    ];
  }

  static MemoryWriterItem? _parseItem(Object? raw) {
    if (raw is! Map) return null;
    final map = raw.map((k, v) => MapEntry(k.toString(), v));
    final content = (map['content'] ?? map['text'] ?? '').toString().trim();
    if (content.isEmpty || content.length > maxContentChars) return null;

    final typeRaw = (map['type'] ?? '').toString().trim().toLowerCase();
    final type = switch (typeRaw) {
      'identity' || 'fact' => MemoryType.identity,
      'workflow' || 'preference' => MemoryType.workflow,
      'voice' || 'style' => MemoryType.voice,
      'instruction' || 'rule' => MemoryType.instruction,
      _ => null,
    };
    if (type == null) return null;

    final kindRaw = (map['evidenceKind'] ?? map['kind'] ?? '')
        .toString()
        .trim()
        .toLowerCase();
    final evidenceKind = switch (kindRaw) {
      'requested' || 'rule' => MemoryEvidenceKind.requested,
      'observed' || 'observation' => MemoryEvidenceKind.observed,
      'explicit' || 'fact' => MemoryEvidenceKind.explicit,
      _ =>
        type == MemoryType.instruction
            ? MemoryEvidenceKind.requested
            : MemoryEvidenceKind.explicit,
    };

    final importanceRaw = (map['importance'] ?? 'normal')
        .toString()
        .trim()
        .toLowerCase();
    final importance = switch (importanceRaw) {
      'critical' => MemoryImportance.critical,
      'important' || 'high' => MemoryImportance.important,
      _ => MemoryImportance.normal,
    };

    final scopeRaw = map['scope']?.toString().trim().toLowerCase();
    final scopeAttr = (scopeRaw == 'global' || scopeRaw == 'assistant')
        ? scopeRaw
        : null;

    final sourcesRaw = map['sources'];
    final sourceAliases = <String>[
      if (sourcesRaw is List)
        for (final s in sourcesRaw)
          if (s is String && s.trim().isNotEmpty) s.trim().toLowerCase(),
    ];

    DateTime? validUntil;
    final untilRaw = map['validUntil'] ?? map['until'];
    if (untilRaw is String && untilRaw.trim().isNotEmpty) {
      final parsed = DateTime.tryParse(untilRaw.trim());
      if (parsed != null) validUntil = parsed.toUtc();
    }

    final replacesRaw = map['replaces']?.toString().trim();
    final replaces = replacesRaw != null && replacesRaw.isNotEmpty
        ? replacesRaw
        : null;

    return MemoryWriterItem(
      type: type,
      content: content,
      evidenceKind: evidenceKind,
      importance: importance,
      scopeAttr: scopeAttr,
      sourceAliases: List<String>.unmodifiable(sourceAliases),
      validUntil: validUntil,
      replaces: replaces,
    );
  }

  static MemoryWriterActivity? _parseActivity(Object? raw) {
    if (raw is! Map) return null;
    final map = raw.map((k, v) => MapEntry(k.toString(), v));
    final topic = (map['topic'] ?? '').toString().trim();
    final currentTaskRaw = (map['currentTask'] ?? map['task'] ?? '')
        .toString()
        .trim();
    final currentTask = currentTaskRaw.isEmpty ? null : currentTaskRaw;
    List<String> cleanList(Object? v) => v is List
        ? [
            for (final item in v.take(6))
              if (item is String && item.trim().isNotEmpty) item.trim(),
          ]
        : const <String>[];
    final decisions = cleanList(map['decisions']);
    final openQuestions = cleanList(map['openQuestions']);
    if (topic.isEmpty &&
        currentTask == null &&
        decisions.isEmpty &&
        openQuestions.isEmpty) {
      return null;
    }
    return MemoryWriterActivity(
      topic: topic.isEmpty ? (currentTask ?? 'Recent discussion') : topic,
      currentTask: currentTask,
      decisions: decisions,
      openQuestions: openQuestions,
    );
  }

  static String? _extractSingleJsonObject(String input) {
    final fence = _jsonFence.firstMatch(input);
    final candidate = fence != null ? (fence.group(1) ?? '').trim() : input;
    if (candidate.startsWith('{') && candidate.endsWith('}')) {
      return candidate;
    }
    final firstBrace = candidate.indexOf('{');
    final lastBrace = candidate.lastIndexOf('}');
    if (firstBrace < 0 || lastBrace <= firstBrace) return null;
    return candidate.substring(firstBrace, lastBrace + 1).trim();
  }
}
