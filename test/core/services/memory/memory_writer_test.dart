import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:Kelivo/core/models/memory_entry.dart';
import 'package:Kelivo/core/services/memory/memory_writer.dart';

void main() {
  final now = DateTime.utc(2026, 12, 12);
  final messages = [
    MemoryWriterMessage(
      id: 'user-1',
      role: 'user',
      text: '我平时使用 Flutter 开发应用。',
      evidence: MemoryEvidence(
        conversationId: 'chat-1',
        messageId: 'user-1',
        scopeKey: 'global',
        sourceRevision: 1,
        observedAt: now,
      ),
    ),
    const MemoryWriterMessage(
      id: 'assistant-1',
      role: 'assistant',
      text: '你可能也是设计师。',
    ),
  ];
  Map<String, dynamic> empty() => {
    'memories': <dynamic>[],
    'observations': <dynamic>[],
    'corrections': <dynamic>[],
    'activity': null,
    'forgetRequests': <dynamic>[],
  };
  Map<String, dynamic> fact({String source = 'user-1'}) => {
    'content': '用户平时使用 Flutter 开发应用。',
    'kind': 'explicit',
    'type': 'identity',
    'sourceMessageIds': [source],
    'validUntil': null,
  };
  MemoryWriterResult parse(Map<String, dynamic> value) => MemoryWriter.parse(
    jsonEncode(value),
    scopeKey: 'global',
    messages: messages,
    existingMemories: const [],
    now: now,
  );

  test('explicit fact retains authoritative evidence', () {
    final result = parse(empty()..['memories'] = [fact()]);
    expect(result.memories.single.evidence.single.messageId, 'user-1');
    expect(result.memories.single.evidenceKind, MemoryEvidenceKind.explicit);
  });

  test('items citing assistant or invented references are dropped', () {
    for (final id in ['assistant-1', 'not-in-window']) {
      final result = parse(empty()..['memories'] = [fact(source: id)]);
      expect(result.memories, isEmpty);
    }
  });

  test('empty facts do not discard current activity', () {
    final result = parse(
      empty()
        ..['activity'] = {
          'topic': '开发应用',
          'currentTask': '实现记忆系统',
          'decisions': ['保留原有存储'],
          'openQuestions': [],
          'sourceMessageIds': ['user-1'],
        },
    );
    expect(result.memories, isEmpty);
    expect(result.activity!.topic, '开发应用');
  });

  test('single observation stays weak rather than confirmed', () {
    final result = parse(
      empty()
        ..['observations'] = [
          {
            'content': '此次任务选择 Flutter。',
            'sourceMessageIds': ['user-1'],
          },
        ],
    );
    expect(
      result.observations.single.evidenceKind,
      MemoryEvidenceKind.observed,
    );
    expect(
      MemoryMetadata(
        evidenceKind: MemoryEvidenceKind.observed,
        evidence: result.observations.single.evidence,
      ).hasStableObservation,
      isFalse,
    );
  });

  test('candidate counts are capped and credentials are dropped', () {
    final capped = parse(
      empty()..['memories'] = List.generate(9, (_) => fact()),
    );
    expect(capped.memories, hasLength(8));
    final redacted = parse(
      empty()
        ..['memories'] = [
          fact()..['content'] = 'password=synthetic-example-only',
        ],
    );
    expect(redacted.memories, isEmpty);
  });

  test('unknown correction and forgetting targets are dropped', () {
    final correction = parse(
      empty()..['corrections'] = [fact()..['targetMemoryId'] = 'unknown'],
    );
    expect(correction.corrections, isEmpty);
    final forget = parse(
      empty()
        ..['forgetRequests'] = [
          {
            'content': '忘记旧资料',
            'targetMemoryIds': ['unknown'],
            'sourceMessageIds': ['user-1'],
          },
        ],
    );
    expect(forget.forgetRequests, isEmpty);
    expect(forget.unresolvedForgetRequests, 1);
  });

  test('an unresolved forget request does not discard valid facts', () {
    final result = parse(
      empty()
        ..['memories'] = [fact()]
        ..['forgetRequests'] = [
          {
            'content': '忘记一件没有找到对应条目的事情',
            'targetMemoryIds': <String>[],
            'sourceMessageIds': ['user-1'],
          },
        ],
    );
    expect(result.memories, hasLength(1));
    expect(result.forgetRequests, isEmpty);
    expect(result.unresolvedForgetRequests, 1);
  });

  test('unresolved forgetting with invented evidence is dropped', () {
    final result = parse(
      empty()
        ..['forgetRequests'] = [
          {
            'content': 'Synthetic unresolved request',
            'targetMemoryIds': <String>[],
            'sourceMessageIds': ['invented'],
          },
        ],
    );
    expect(result.forgetRequests, isEmpty);
  });

  test('missing sections, extra keys and prose wrappers still parse', () {
    final result = MemoryWriter.parse(
      '这是结果：\n```json\n'
      '{"memories":[{"content":"用户使用 Flutter 开发","type":"identity",'
      '"sourceMessageIds":["user-1"]}],"version":2}\n```',
      scopeKey: 'global',
      messages: messages,
      existingMemories: const [],
      now: now,
    );
    expect(result.memories, hasLength(1));
    expect(result.memories.single.evidenceKind, MemoryEvidenceKind.explicit);
  });

  test('activity without a topic and without detail is ignored', () {
    final result = parse(
      empty()
        ..['activity'] = {
          'topic': ' ',
          'currentTask': '',
          'decisions': <dynamic>[],
          'openQuestions': <dynamic>[],
          'sourceMessageIds': ['user-1'],
        },
    );
    expect(result.activity, isNull);
  });

  test('activity falls back to the current task as topic', () {
    final result = parse(
      empty()
        ..['activity'] = {
          'currentTask': '实现记忆系统',
          'decisions': <dynamic>[],
          'openQuestions': <dynamic>[],
          'sourceMessageIds': ['user-1'],
        },
    );
    expect(result.activity!.topic, '实现记忆系统');
  });

  test('wrong scope cannot furnish Writer evidence', () {
    expect(
      () => MemoryWriter.parse(
        jsonEncode(empty()),
        scopeKey: 'assistant:other',
        messages: messages,
        existingMemories: const [],
        now: now,
      ),
      throwsFormatException,
    );
  });
}
