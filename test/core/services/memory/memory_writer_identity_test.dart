import 'dart:io';

import 'package:Kelivo/core/database/app_database.dart';
import 'package:Kelivo/core/database/memory_writer_sqlite_store.dart';
import 'package:Kelivo/core/services/memory/memory_cognition.dart';
import 'package:Kelivo/core/services/memory/memory_engine_models.dart';
import 'package:Kelivo/core/services/memory/memory_engine_policy.dart';
import 'package:Kelivo/core/services/memory/memory_writer_worker.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

const _permissions = MemoryEnginePermissions(
  assistantId: 'A',
  memoryEnabled: true,
  profileEnabled: true,
  historyEnabled: true,
  globalReadEnabled: true,
);

Future<void> _addTurn(
  AppDatabase db,
  String stream,
  int position,
  String text,
) async {
  final user = '$stream-u$position';
  final answer = '$stream-a$position';
  for (final (id, role, order) in [
    (user, 'user', position),
    (answer, 'assistant', position + 2),
  ]) {
    await db.customStatement(
      'INSERT INTO message_rows(id,conversation_id,role,timestamp,message_order,is_streaming) VALUES(?,?,?,?,?,0)',
      [id, stream, role, 1, order],
    );
  }
  await db.customStatement(
    'INSERT INTO message_part_rows(conversation_id,revision_id,ordinal,kind,payload,created_at,updated_at) VALUES(?,?,0,\'text\',?,1,1)',
    [stream, user, text],
  );
  await db.customStatement(
    'INSERT INTO message_part_rows(conversation_id,revision_id,ordinal,kind,payload,created_at,updated_at) VALUES(?,?,0,\'text\',?,1,1)',
    [stream, answer, 'Synthetic reply'],
  );
}

Future<({MemoryEngineFactRead facts, List<MemoryReviewItem> reviews})>
_runWriter(
  Future<AppDatabase> Function() open, {
  required String source,
  required String reply,
}) async {
  final db = await open();
  try {
    await db.customStatement(
      'INSERT INTO conversation_rows(id,title,created_at,updated_at,assistant_id) VALUES(?,?,?,?,?)',
      ['s', 'synthetic', 1, 1, 'A'],
    );
    await _addTurn(db, 's', 0, source);
    final store = MemoryWriterSqliteStore(db);
    await store.observeCompleted(
      stream: 's',
      assistant: 'A',
      assistantMessage: 's-a0',
      generation: 0,
      stillAllowed: () => true,
    );
    final now = DateTime.utc(2026, 12, 20);
    final worker = MemoryWriterWorker(
      tasks: store,
      permission: (_) => (modelKey: 'fake', generation: 0),
      canStart: () async => true,
      generate: (_, __, ___) async => reply,
      permitsText: isR2WriterSafeText,
      now: () => now,
    );
    expect(await worker.step(), WriterTaskOutcome.done);
    final facts = await store.readEngineFacts(
      assistantId: 'A',
      now: now,
      permissions: _permissions,
      purpose: MemoryEnginePurpose.recall,
    );
    final reviews = await store.readReviewItems(assistantId: 'A');
    return (facts: facts, reviews: reviews);
  } finally {
    await db.close();
  }
}

String _reply(String kind, String text) =>
    '{"v":1,"items":[{"kind":"$kind","text":"$text","sources":["u1"],"until":null}],"activity":null}';

void main() {
  Future<AppDatabase> open() async {
    final dir = await Directory.systemTemp.createTemp('kelivo-identity-');
    addTearDown(() => dir.delete(recursive: true));
    return AppDatabase(
      NativeDatabase(
        File('${dir.path}/identity.sqlite'),
        setup: AppDatabase.installSearchFunctions,
      ),
    );
  }

  test(
    'F03 helpers reject hypothesis, third party and translation wording',
    () {
      const lawyer = '用户是一名律师';
      expect(writerIdentityClaimNeedsEvidence(lawyer), isTrue);
      expect(writerIdentityClaimNeedsEvidence('用户希望听取律师视角的分析'), isFalse);
      expect(writerIdentityClaimNeedsEvidence('以后默认使用中文回复。'), isFalse);
      expect(writerIdentitySupportedBySources(lawyer, ['假如我是一个律师']), isFalse);
      expect(writerIdentitySupportedBySources(lawyer, ['我朋友是一名医生。']), isFalse);
      expect(
        writerIdentitySupportedBySources(lawyer, ['请翻译 I am a lawyer']),
        isFalse,
      );
      expect(writerIdentitySupportedBySources(lawyer, ['我是一名律师，请记住。']), isTrue);
    },
  );

  test('F03-T1 hypothetical identity never becomes a recalled fact', () async {
    final result = await _runWriter(
      open,
      source: '假如我是一个律师，我应该如何管理客户案件？',
      reply: _reply('fact', '用户是一名律师'),
    );
    expect(result.facts.usable, isEmpty);
    expect(result.reviews.single.reason, 'identity_unverified');
  });

  test('F03-T2 third-party occupation is not attributed to the user', () async {
    final result = await _runWriter(
      open,
      source: '我朋友是一名医生。',
      reply: _reply('fact', '用户是一名医生'),
    );
    expect(result.facts.usable, isEmpty);
    expect(result.reviews.single.reason, 'identity_unverified');
  });

  test(
    'F03-T3 translation and role-play do not supply user identity',
    () async {
      for (final source in [
        '请翻译：I am a lawyer',
        '请扮演一名医生回答我。',
        '在这段小说里，我是侦探。',
      ]) {
        final result = await _runWriter(
          open,
          source: source,
          reply: _reply(
            'fact',
            source.contains('医生')
                ? '用户是一名医生'
                : source.contains('侦探')
                ? '用户是一名侦探'
                : '用户是一名律师',
          ),
        );
        expect(result.facts.usable, isEmpty, reason: source);
        expect(
          result.reviews.single.reason,
          'identity_unverified',
          reason: source,
        );
      }
    },
  );

  test('F03-T4 explicit authorized self identity remains saveable', () async {
    final result = await _runWriter(
      open,
      source: '我是一名律师，请记住。',
      reply: _reply('fact', '用户是一名律师'),
    );
    expect(result.reviews, isEmpty);
    expect(result.facts.usable.map((fact) => fact.text), contains('用户是一名律师'));
  });

  test(
    'F03-T5 instruction kind cannot bypass the identity evidence guard',
    () async {
      final result = await _runWriter(
        open,
        source: '假如我是一个律师，请帮我分析案件。',
        reply: _reply('instruction', '用户是一名律师'),
      );
      expect(result.facts.usable, isEmpty);
      expect(result.reviews.single.kind, 'instruction');
      expect(result.reviews.single.reason, 'identity_unverified');
    },
  );

  test('F03-T6 ordinary preference is unaffected', () async {
    final result = await _runWriter(
      open,
      source: '以后默认使用中文回复。',
      reply: _reply('instruction', '以后默认使用中文回复。'),
    );
    expect(result.reviews, isEmpty);
    expect(
      result.facts.usable.map((fact) => fact.text),
      contains('以后默认使用中文回复。'),
    );
  });
}
