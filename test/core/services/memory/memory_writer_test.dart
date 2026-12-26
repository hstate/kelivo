import 'dart:convert';

import 'package:Kelivo/core/models/assistant.dart';
import 'package:Kelivo/core/models/memory_entry.dart';
import 'package:Kelivo/core/services/memory/memory_prompts.dart';
import 'package:Kelivo/core/services/memory/memory_writer.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('MemoryWriter.formatConversation', () {
    test('assigns sequential aliases only to user messages', () {
      final t = DateTime.utc(2026, 12, 26, 2);
      final formatted = MemoryWriter.formatConversation([
        MemoryWriterMessage(id: 'm1', role: 'user', text: '我叫阿明', timestamp: t),
        MemoryWriterMessage(
          id: 'm2',
          role: 'assistant',
          text: '你好阿明',
          timestamp: t,
        ),
        MemoryWriterMessage(
          id: 'm3',
          role: 'user',
          text: '以后默认用中文',
          timestamp: t,
        ),
      ], MemoryPromptLang.zh);
      expect(formatted.userAliases.keys.toList(), ['u1', 'u2']);
      expect(formatted.userAliases['u1']!.id, 'm1');
      expect(formatted.userAliases['u2']!.id, 'm3');
      expect(formatted.transcript, contains('[u1] 用户: 我叫阿明'));
      expect(formatted.transcript, contains('助手: 你好阿明'));
      expect(formatted.transcript, contains('[u2] 用户: 以后默认用中文'));
    });
  });

  group('MemoryWriter.parse', () {
    test('parses fenced JSON with prose, profileUpdates, and activity', () {
      const raw = '''
Here is the extraction:
```json
{
  "items": [
    {
      "type": "instruction",
      "evidenceKind": "requested",
      "importance": "critical",
      "content": "默认使用中文回复，除非用户另行指定语言。",
      "sources": ["u1"],
      "validUntil": "2027-01-31",
      "replaces": null
    }
  ],
  "profileUpdates": {
    "preferred_name": "阿明",
    "invalid_key": "ignored"
  },
  "activity": {
    "topic": "Kelivo 记忆重构",
    "currentTask": "实现 MemoryWriter",
    "decisions": ["采用单次 JSON 输出"],
    "openQuestions": ["何时触发重建"]
  }
}
```
''';
      final result = MemoryWriter.parse(
        raw,
        includeProfile: true,
        includeActivity: true,
      );
      expect(result.ok, isTrue);
      expect(result.status, MemoryWriterParseStatus.ok);
      expect(result.items.length, 1);
      final item = result.items.single;
      expect(item.type, MemoryType.instruction);
      expect(item.evidenceKind, MemoryEvidenceKind.requested);
      expect(item.importance, MemoryImportance.critical);
      expect(item.sourceAliases, ['u1']);
      expect(item.validUntil, DateTime.utc(2027, 1, 31));
      expect(result.profileUpdates, {'preferred_name': '阿明'});
      expect(result.activity?.topic, 'Kelivo 记忆重构');
      expect(result.activity?.decisions, ['采用单次 JSON 输出']);
    });

    test('drops individual invalid item while preserving valid items', () {
      final raw = jsonEncode({
        'items': [
          {'type': 'unknown_type', 'content': 'bad item'},
          {'type': 'workflow', 'content': '   '},
          {
            'type': 'workflow',
            'evidenceKind': 'observed',
            'content': '用户偏好轻量实现。',
            'sources': ['u2'],
          },
        ],
        'profileUpdates': {},
        'activity': null,
      });
      final result = MemoryWriter.parse(
        raw,
        includeProfile: false,
        includeActivity: false,
      );
      expect(result.ok, isTrue);
      expect(result.items.length, 1);
      expect(result.droppedItems, 2);
      expect(result.items.single.content, '用户偏好轻量实现。');
    });

    test('suppresses profileUpdates and activity when permissions are off', () {
      final raw = jsonEncode({
        'items': <Object>[],
        'profileUpdates': {'preferred_name': '秘密'},
        'activity': {'topic': '私密话题'},
      });
      final result = MemoryWriter.parse(
        raw,
        includeProfile: false,
        includeActivity: false,
      );
      expect(result.ok, isTrue);
      expect(result.status, MemoryWriterParseStatus.empty);
      expect(result.profileUpdates, isEmpty);
      expect(result.activity, isNull);
    });

    test('distinguishes empty valid result from truncated and malformed', () {
      final empty = MemoryWriter.parse(
        '{"items":[],"profileUpdates":{},"activity":null}',
        includeProfile: true,
        includeActivity: true,
      );
      expect(empty.status, MemoryWriterParseStatus.empty);
      expect(empty.ok, isTrue);

      final truncated = MemoryWriter.parse(
        '{"items":[{"type":"identity","content":"用户住在',
        includeProfile: false,
        includeActivity: false,
      );
      expect(truncated.status, MemoryWriterParseStatus.truncated);
      expect(truncated.ok, isFalse);

      final blank = MemoryWriter.parse(
        '   ',
        includeProfile: false,
        includeActivity: false,
      );
      expect(blank.status, MemoryWriterParseStatus.malformed);
      expect(blank.error, 'empty_response');

      final allBad = MemoryWriter.parse(
        '{"items":[{"type":"bad","content":"x"}]}',
        includeProfile: false,
        includeActivity: false,
      );
      expect(allBad.status, MemoryWriterParseStatus.malformed);
      expect(allBad.error, 'all_items_invalid');
    });
  });

  group('MemoryWriter.buildPrompt', () {
    test('includes date, scope hint when toolDefault, and existing memory', () {
      final prompt = MemoryWriter.buildPrompt(
        lang: MemoryPromptLang.zh,
        conversationText: '[u1] 用户: 你好',
        existingMemory: '- 已有条目',
        writeScope: MemoryWriteScope.toolDefaultAssistant,
        includeProfile: true,
        includeActivity: true,
        now: DateTime.utc(2026, 12, 26),
      );
      expect(prompt, contains('2026-12-26'));
      expect(prompt, contains('"scope":"assistant"'));
      expect(prompt, contains('已有条目'));
      expect(prompt, contains('profileUpdates'));
      expect(prompt, contains('"activity"'));
    });
  });
}
