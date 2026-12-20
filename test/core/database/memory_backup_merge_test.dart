import 'dart:convert';
import 'dart:io';

import 'package:Kelivo/core/database/app_database.dart';
import 'package:Kelivo/core/database/business_repository.dart';
import 'package:Kelivo/core/database/chat_database_repository.dart';
import 'package:Kelivo/core/database/memory_backup_merge.dart';
import 'package:Kelivo/core/models/chat_message.dart';
import 'package:Kelivo/core/services/backup/data_sync.dart';
import 'package:Kelivo/core/services/chat/chat_service.dart';
import 'package:Kelivo/core/services/memory/memory_cognition.dart';
import 'package:Kelivo/core/models/conversation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite;

String _b64(String value) => base64Url.encode(utf8.encode(value));

void main() {
  group('v2 memory backup merge (§12.5 / T16)', () {
    late Directory directory;
    late ChatDatabaseRepository live;
    late ChatDatabaseRepository source;
    late File sourceFile;

    setUp(() async {
      directory = await Directory.systemTemp.createTemp('kelivo_memory_merge_');
      live = ChatDatabaseRepository.open(
        file: File('${directory.path}/live.sqlite'),
      );
      sourceFile = File('${directory.path}/source.sqlite');
      source = ChatDatabaseRepository.open(file: sourceFile);
      await live.ensureReady();
      await source.ensureReady();
    });

    tearDown(() async {
      await live.close();
      try {
        await source.close();
      } catch (_) {
        // already closed by the test before injecting raw memory rows
      }
      if (await directory.exists()) {
        await directory.delete(recursive: true);
      }
    });

    Future<void> putConversation(
      ChatDatabaseRepository repository, {
      required String conversationId,
      required List<(String id, String role, String content)> messages,
    }) {
      final anchor = DateTime.utc(2026, 8, 7, 12);
      return repository.putMigrationBatch(
        conversations: [
          Conversation(
            id: conversationId,
            title: 'Conversation $conversationId',
            createdAt: anchor,
            updatedAt: anchor,
            messageIds: [for (final m in messages) m.$1],
            versionSelections: {for (final m in messages) m.$1: 0},
          ),
        ],
        messages: [
          for (final (index, m) in messages.indexed)
            (
              message: ChatMessage(
                id: m.$1,
                role: m.$2,
                content: m.$3,
                conversationId: conversationId,
                timestamp: anchor.add(Duration(minutes: index)),
              ),
              messageOrder: index,
            ),
        ],
        toolEventsByMessageId: const {},
        geminiSignaturesByMessageId: const {},
      );
    }

    void execute(File file, String sql, [List<Object?> parameters = const []]) {
      final db = sqlite.sqlite3.open(file.path);
      try {
        db.execute(sql, parameters);
      } finally {
        db.close();
      }
    }

    void putMeta(File file, Map<String, String> rows) {
      final db = sqlite.sqlite3.open(file.path);
      try {
        final stmt = db.prepare(
          'INSERT OR REPLACE INTO chat_storage_meta_rows(key,value) VALUES(?,?)',
        );
        try {
          rows.forEach((key, value) => stmt.execute([key, value]));
        } finally {
          stmt.close();
        }
      } finally {
        db.close();
      }
    }

    Map<String, String> readMeta(File file) {
      final db = sqlite.sqlite3.open(file.path);
      try {
        return {
          for (final row in db.select(
            'SELECT key, value FROM chat_storage_meta_rows',
          ))
            row['key'] as String: row['value'] as String,
        };
      } finally {
        db.close();
      }
    }

    /// Same stamp as `MemoryWriterSqliteStore._source`, read from raw rows.
    String stampOf(File file, String conversationId, String messageId) {
      final db = sqlite.sqlite3.open(file.path);
      try {
        final row = db.select(
          '''
SELECT m.id, COALESCE(m.updated_at,m.timestamp) AS rev,
 p.updated_at AS part_rev, p.part_id,
 CASE WHEN length(p.payload)<=6000 AND length(CAST(p.payload AS BLOB))<=24000
      THEN p.payload END AS body
FROM message_rows m JOIN message_part_rows p ON p.revision_id=m.id AND p.ordinal=0
WHERE m.id=? AND m.conversation_id=? AND m.role='user' AND m.is_streaming=0
  AND m.sender_id IS NULL AND m.extras_json='{}' AND p.kind='text'
  AND NOT EXISTS(SELECT 1 FROM message_part_rows x
                 WHERE x.revision_id=m.id AND x.ordinal<>0)
''',
          [messageId, conversationId],
        );
        expect(row, hasLength(1), reason: 'source message must be evidence');
        final r = row.single;
        return MemoryBackupMerge.sourceStamp(
          messageId: messageId,
          revision: r['rev'] as int,
          partRevision: r['part_rev'] as int,
          partId: r['part_id'] as int,
          body: r['body'] as String?,
        );
      } finally {
        db.close();
      }
    }

    Object? originOf(File file, String messageId) {
      final db = sqlite.sqlite3.open(file.path);
      try {
        final row = db.select(
          'SELECT extras_json FROM message_rows WHERE id=?',
          [messageId],
        );
        final extras = jsonDecode(row.single['extras_json'] as String) as Map;
        return extras['memoryOrigin'];
      } finally {
        db.close();
      }
    }

    List<List<String>> refsOf(String raw) => [
      for (final item in (jsonDecode(raw) as Map)['refs'] as List)
        [for (final part in item as List) part as String],
    ];

    test(
      'remaps fact refs and stamps, imports claims, exclusions, activity, '
      'boundary and message origins through the conversation mapping',
      () async {
        await putConversation(
          live,
          conversationId: 'c1',
          messages: const [('l1', 'user', 'local only')],
        );
        await putConversation(
          source,
          conversationId: 'c1',
          messages: const [
            ('u1', 'user', 'Always answer in English please.'),
            ('a1', 'assistant', 'Sure.'),
            ('u2', 'user', 'My favourite colour is blue.'),
            ('a2', 'assistant', 'Noted.'),
          ],
        );
        // a2 is a copy of u1 in the source: its marker must be remapped, not
        // left pointing at the pre-merge source ids.
        execute(
          sourceFile,
          "UPDATE message_rows SET extras_json=? WHERE id='a2'",
          [
            jsonEncode({
              'memoryOrigin': {'conversationId': 'c1', 'messageId': 'u1'},
            }),
          ],
        );
        await source.close();

        const assistant = 'assistant-1';
        final instructionKey = MemoryBackupMerge.factKey(
          assistantId: assistant,
          kind: 'instruction',
          text: 'Always answer in English',
        );
        final factKey = MemoryBackupMerge.factKey(
          assistantId: assistant,
          kind: 'fact',
          text: 'Favourite colour blue',
        );
        final claimKey = MemoryBackupMerge.claimKey(
          assistantId: assistant,
          type: MemoryClaimType.rule,
          statement: 'The user wants English answers',
          when: 'always',
        );
        final u1Stamp = stampOf(File(sourceFile.path), 'c1', 'u1');
        final u2Stamp = stampOf(File(sourceFile.path), 'c1', 'u2');
        putMeta(sourceFile, {
          instructionKey: jsonEncode({
            'v': 1,
            'assistant': assistant,
            'kind': 'instruction',
            'text': 'Always answer in English',
            'refs': [
              ['c1', 'u1', u1Stamp],
            ],
            'status': 'active',
            'revision': 1,
          }),
          factKey: jsonEncode({
            'v': 1,
            'assistant': assistant,
            'kind': 'fact',
            'text': 'Favourite colour blue',
            'refs': [
              ['c1', 'u2', u2Stamp],
            ],
            'status': 'active',
            'revision': 2,
          }),
          claimKey: jsonEncode({
            'v': 1,
            'assistant': assistant,
            'type': 'rule',
            'statement': 'The user wants English answers',
            'when': 'always',
            'exceptions': const <String>[],
            'refs': [instructionKey],
            'refRevisions': {instructionKey: 1},
            'status': 'active',
            'revision': 1,
            'userCorrected': false,
            'createdAt': 1,
            'updatedAt': 1,
          }),
          MemoryBackupMerge.exclusionKey('c1', 'u2'): jsonEncode({
            'v': 1,
            'stream': 'c1',
            'messageId': 'u2',
            'at': 5,
          }),
          MemoryBackupMerge.activityKey('c1'): jsonEncode({
            'v': 1,
            'stream': 'c1',
            'assistant': assistant,
            'at': 5,
          }),
          MemoryBackupMerge.boundaryKey('c1'): jsonEncode({
            'v': 1,
            'stream': 'c1',
            'assistant': assistant,
            'position': 2,
            'at': 5,
          }),
        });

        final report = await live.mergeBackupSnapshot(sourceFile);
        final target = report.remappedConversationIds['c1']!;
        expect(target, isNot('c1'));
        final targetIds = await live.getMessageIds(target);
        expect(targetIds, hasLength(4));
        final targetU1 = targetIds[0];
        final targetU2 = targetIds[2];

        final meta = readMeta(File('${directory.path}/live.sqlite'));
        final instruction = jsonDecode(meta[instructionKey]!) as Map;
        final instructionRefs = refsOf(meta[instructionKey]!);
        expect(instructionRefs, hasLength(1));
        expect(instructionRefs.single[0], target);
        expect(instructionRefs.single[1], targetU1);
        expect(
          instructionRefs.single[2],
          stampOf(File('${directory.path}/live.sqlite'), target, targetU1),
        );
        expect(instruction['revision'], 1);

        final factRefs = refsOf(meta[factKey]!);
        expect(factRefs.single[0], target);
        expect(factRefs.single[1], targetU2);
        expect((jsonDecode(meta[factKey]!) as Map)['revision'], 2);

        // The claim travels with refRevisions recomputed from the live fact.
        final claim = jsonDecode(meta[claimKey]!) as Map;
        expect(claim['status'], 'active');
        expect(claim['refs'], [instructionKey]);
        expect(claim['refRevisions'], {instructionKey: 1});

        // Exclusion, removed activity and boundary follow the new stream.
        expect(
          meta[MemoryBackupMerge.exclusionKey(target, targetU2)],
          isNotNull,
        );
        expect(meta[MemoryBackupMerge.exclusionKey('c1', 'u2')], isNull);
        expect(
          (jsonDecode(meta[MemoryBackupMerge.activityKey(target)]!)
              as Map)['stream'],
          target,
        );
        final boundary =
            jsonDecode(meta[MemoryBackupMerge.boundaryKey(target)]!) as Map;
        expect(boundary['position'], 2);
        expect(boundary['stream'], target);

        // The copied message's origin points at the mapped copy, not at the
        // stale source row.
        expect(originOf(File('${directory.path}/live.sqlite'), targetIds[3]), {
          'conversationId': target,
          'messageId': targetU1,
        });
      },
    );

    test('does not resurrect a locally deleted or corrected fact', () async {
      await putConversation(
        live,
        conversationId: 'c1',
        messages: const [('l1', 'user', 'local only')],
      );
      await putConversation(
        source,
        conversationId: 'c1',
        messages: const [
          ('u1', 'user', 'I live in Paris.'),
          ('a1', 'assistant', 'Okay.'),
        ],
      );
      await source.close();
      const assistant = 'assistant-1';
      final key = MemoryBackupMerge.factKey(
        assistantId: assistant,
        kind: 'fact',
        text: 'Lives in Paris',
      );
      final stamp = stampOf(sourceFile, 'c1', 'u1');
      putMeta(sourceFile, {
        key: jsonEncode({
          'v': 1,
          'assistant': assistant,
          'kind': 'fact',
          'text': 'Lives in Paris',
          'refs': [
            ['c1', 'u1', stamp],
          ],
          'status': 'active',
          'revision': 3,
        }),
      });
      putMeta(File('${directory.path}/live.sqlite'), {
        key: jsonEncode({
          'v': 1,
          'assistant': assistant,
          'kind': 'fact',
          'refs': [
            ['local', 'gone', 'stamp'],
          ],
          'status': 'deleted',
          'revision': 4,
          'deletedAt': 99,
        }),
      });

      await live.mergeBackupSnapshot(sourceFile);
      final meta = readMeta(File('${directory.path}/live.sqlite'));
      final local = jsonDecode(meta[key]!) as Map;
      expect(local['status'], 'deleted');
      expect(local['revision'], 4);
      expect(local['deletedAt'], 99);
      expect(refsOf(meta[key]!).single[0], 'local');
    });

    test('re-merging the same snapshot is idempotent', () async {
      await putConversation(
        live,
        conversationId: 'c1',
        messages: const [('l1', 'user', 'local only')],
      );
      await putConversation(
        source,
        conversationId: 'c1',
        messages: const [
          ('u1', 'user', 'Always answer in English please.'),
          ('a1', 'assistant', 'Sure.'),
        ],
      );
      await source.close();
      const assistant = 'assistant-1';
      final key = MemoryBackupMerge.factKey(
        assistantId: assistant,
        kind: 'instruction',
        text: 'Always answer in English',
      );
      final exclusionKey = MemoryBackupMerge.exclusionKey('c1', 'u1');
      putMeta(sourceFile, {
        key: jsonEncode({
          'v': 1,
          'assistant': assistant,
          'kind': 'instruction',
          'text': 'Always answer in English',
          'refs': [
            ['c1', 'u1', stampOf(sourceFile, 'c1', 'u1')],
          ],
          'status': 'active',
          'revision': 1,
        }),
        exclusionKey: jsonEncode({
          'v': 1,
          'stream': 'c1',
          'messageId': 'u1',
          'at': 5,
        }),
        MemoryBackupMerge.boundaryKey('c1'): jsonEncode({
          'v': 1,
          'stream': 'c1',
          'assistant': assistant,
          'position': 0,
          'at': 5,
        }),
      });

      final first = await live.mergeBackupSnapshot(sourceFile);
      final firstMeta = readMeta(File('${directory.path}/live.sqlite'));
      final second = await live.mergeBackupSnapshot(sourceFile);
      final secondMeta = readMeta(File('${directory.path}/live.sqlite'));
      expect(first.importedConversations, 1);
      expect(second.importedConversations, 0);
      expect(second.remappedConversationIds, first.remappedConversationIds);
      expect(
        {
          for (final entry in secondMeta.entries)
            if (entry.key.startsWith('memory.')) entry.key: entry.value,
        },
        {
          for (final entry in firstMeta.entries)
            if (entry.key.startsWith('memory.')) entry.key: entry.value,
        },
      );
      final fact = jsonDecode(secondMeta[key]!) as Map;
      expect(refsOf(secondMeta[key]!), hasLength(1));
      expect(fact['revision'], 1);
    });

    test('quarantines unknown versions instead of importing them and never '
        'imports volatile rows', () async {
      await putConversation(
        source,
        conversationId: 'c1',
        messages: const [
          ('u1', 'user', 'Always answer in English please.'),
          ('a1', 'assistant', 'Sure.'),
        ],
      );
      await source.close();
      const assistant = 'assistant-1';
      final factKey = MemoryBackupMerge.factKey(
        assistantId: assistant,
        kind: 'instruction',
        text: 'Always answer in English',
      );
      final unknownKey = 'memory.engine.v2.exclude.${_b64('c1')}';
      final volatileKey = 'memory.engine.v1.claimdirty.${_b64(assistant)}';
      putMeta(sourceFile, {
        factKey: jsonEncode({
          'v': 1,
          'assistant': assistant,
          'kind': 'instruction',
          'text': 'Always answer in English',
          'refs': [
            ['c1', 'u1', stampOf(sourceFile, 'c1', 'u1')],
          ],
          'status': 'active',
          'revision': 1,
        }),
        unknownKey: jsonEncode({'v': 2, 'future': true}),
        volatileKey: jsonEncode({
          'v': 1,
          'assistant': assistant,
          'reasons': const ['facts_changed'],
        }),
      });

      await live.mergeBackupSnapshot(sourceFile);
      final meta = readMeta(File('${directory.path}/live.sqlite'));
      // The chat itself is merged, the unreadable future record is not
      // imported and the volatile scheduling row is not carried over.
      expect(meta[unknownKey], isNull);
      expect(meta[volatileKey], isNull);
      expect(
        meta.keys.where((k) => k.startsWith('memory.engine.v2.')),
        isEmpty,
      );
      // An unreadable durable record could have been a suppression, so no
      // active fact is imported from this snapshot.
      expect(meta[factKey], isNull);
    });

    test(
      'a malformed durable row is quarantined and local rows are kept',
      () async {
        await putConversation(
          source,
          conversationId: 'c1',
          messages: const [('u1', 'user', 'hello'), ('a1', 'assistant', 'hi')],
        );
        await source.close();
        final brokenFact = MemoryBackupMerge.factKey(
          assistantId: 'a',
          kind: 'fact',
          text: 'x',
        );
        putMeta(sourceFile, {brokenFact: '{not json'});
        final localRows = {
          MemoryBackupMerge.exclusionKey('local', 'm1'): jsonEncode({
            'v': 1,
            'stream': 'local',
            'messageId': 'm1',
            'at': 1,
          }),
        };
        putMeta(File('${directory.path}/live.sqlite'), localRows);

        await live.mergeBackupSnapshot(sourceFile);
        final meta = readMeta(File('${directory.path}/live.sqlite'));
        expect(meta[brokenFact], isNull);
        localRows.forEach((key, value) => expect(meta[key], value));
      },
    );
    test(
      'does not import a source parked correction fact as an orphan',
      () async {
        await putConversation(
          source,
          conversationId: 'c1',
          messages: const [
            ('u1', 'user', 'Always answer briefly please.'),
            ('a1', 'assistant', 'Okay.'),
          ],
        );
        await source.close();
        const assistant = 'assistant-1';
        final pendingKey = MemoryBackupMerge.factKey(
          assistantId: assistant,
          kind: 'instruction',
          text: 'Always answer briefly',
        );
        final activeKey = MemoryBackupMerge.factKey(
          assistantId: assistant,
          kind: 'instruction',
          text: 'Always answer clearly',
        );
        putMeta(sourceFile, {
          pendingKey: jsonEncode({
            'v': 1,
            'assistant': assistant,
            'kind': 'instruction',
            'text': 'Always answer briefly',
            'refs': [
              ['c1', 'u1', stampOf(sourceFile, 'c1', 'u1')],
            ],
            'status': 'pending',
            'pendingOperation': 'parked-op',
            'revision': 2,
          }),
          activeKey: jsonEncode({
            'v': 1,
            'assistant': assistant,
            'kind': 'instruction',
            'text': 'Always answer clearly',
            'refs': [
              ['c1', 'u1', stampOf(sourceFile, 'c1', 'u1')],
            ],
            'status': 'active',
            'revision': 1,
          }),
        });

        await live.mergeBackupSnapshot(sourceFile);
        final meta = readMeta(File('${directory.path}/live.sqlite'));
        expect(meta[pendingKey], isNull);
        expect(meta[activeKey], isNotNull);
      },
    );

    test(
      'imported correction markers archive conflicting local active facts and block active resurrection',
      () async {
        await putConversation(
          live,
          conversationId: 'l1',
          messages: const [('lm', 'user', 'local only')],
        );
        await putConversation(
          source,
          conversationId: 'c1',
          messages: const [
            ('u1', 'user', 'I live in Paris.'),
            ('a1', 'assistant', 'Okay.'),
          ],
        );
        await source.close();
        const assistant = 'assistant-1';
        final localKey = MemoryBackupMerge.factKey(
          assistantId: assistant,
          kind: 'fact',
          text: 'Lives in Paris',
        );
        final localFile = File('${directory.path}/live.sqlite');
        putMeta(localFile, {
          localKey: jsonEncode({
            'v': 1,
            'assistant': assistant,
            'kind': 'fact',
            'text': 'Lives in Paris',
            'refs': [
              ['l1', 'lm', 'local-stamp'],
            ],
            'status': 'active',
            'revision': 2,
          }),
        });
        final sourceKey = MemoryBackupMerge.factKey(
          assistantId: assistant,
          kind: 'fact',
          text: 'lives in   paris',
        );
        final markerKey = MemoryBackupMerge.correctionKey(
          assistantId: assistant,
          kind: 'fact',
          text: 'Lives in Paris',
        );
        putMeta(sourceFile, {
          markerKey: jsonEncode({
            'v': 1,
            'assistant': assistant,
            'kind': 'fact',
            'at': 5,
          }),
          sourceKey: jsonEncode({
            'v': 1,
            'assistant': assistant,
            'kind': 'fact',
            'text': 'lives in   paris',
            'refs': [
              ['c1', 'u1', stampOf(sourceFile, 'c1', 'u1')],
            ],
            'status': 'active',
            'revision': 1,
          }),
        });

        final merge = await live.mergeBackupSnapshot(sourceFile);
        // The memory report travels on the chat merge result itself, so the
        // production path never needs `MemoryBackupMerge.lastReport`.
        final report = merge.memoryMerge!;
        final meta = readMeta(localFile);
        final local = jsonDecode(meta[localKey]!) as Map;
        expect(local['status'], 'corrected');
        expect(local, isNot(contains('text')));
        expect(local['revision'], 3);
        final imported = jsonDecode(meta[sourceKey]!) as Map;
        expect(imported['status'], 'corrected');
        expect(report.factsCorrected, 2);
        expect(report.skippedReasons['corrected_marker'], 1);
      },
    );

    test(
      'merges valid durable cancellation receipts and skips stale ones',
      () async {
        await putConversation(
          source,
          conversationId: 'c1',
          messages: const [('u1', 'user', 'hello'), ('a1', 'assistant', 'hi')],
        );
        await source.close();
        const assistant = 'assistant-1';
        final factKey = MemoryBackupMerge.factKey(
          assistantId: assistant,
          kind: 'fact',
          text: 'Lives in Paris',
        );
        const digest =
            '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef';
        const opId = 'op-cancel-1';
        final receiptKey = MemoryBackupMerge.cancelReceiptKey(opId);
        const staleOp = 'op-stale-1';
        final staleKey = MemoryBackupMerge.cancelReceiptKey(staleOp);
        final localFile = File('${directory.path}/live.sqlite');
        putMeta(localFile, {
          'memory_correction_done_v1.$staleOp': jsonEncode({
            'v': 1,
            'operationId': staleOp,
            'assistant': assistant,
            'revision': 2,
            'at': 3,
          }),
        });
        putMeta(sourceFile, {
          receiptKey: jsonEncode({
            'v': 1,
            'operationId': opId,
            'assistant': assistant,
            'factKey': factKey,
            'targetKind': 'fact',
            'replacementDigest': digest,
            'replacementScope': 'assistant',
            'replacementAssistantId': assistant,
            'at': 10,
          }),
          staleKey: jsonEncode({
            'v': 1,
            'operationId': staleOp,
            'assistant': assistant,
            'factKey': factKey,
            'targetKind': 'fact',
            'replacementDigest': digest,
            'replacementScope': 'assistant',
            'replacementAssistantId': assistant,
            'at': 10,
          }),
        });

        final merge = await live.mergeBackupSnapshot(sourceFile);
        // The memory report travels on the chat merge result itself, so the
        // production path never needs `MemoryBackupMerge.lastReport`.
        final report = merge.memoryMerge!;
        final meta = readMeta(localFile);
        final merged = jsonDecode(meta[receiptKey]!) as Map;
        expect(merged['operationId'], opId);
        expect(merged['assistant'], assistant);
        expect(merged['replacementDigest'], digest);
        expect(merged['replacementScope'], 'assistant');
        expect(merged['factKey'], factKey);
        expect(merged['targetKind'], 'fact');
        expect(meta[staleKey], isNull);
        expect(report.cancelReceiptsMerged, 1);
        expect(report.cancelReceiptsSkipped, 1);
        expect(report.skippedReasons['cancel_receipt_local_operation'], 1);
      },
    );

    test(
      'preserves local parked facts with pendingOperation ownership and skips expired source facts',
      () async {
        await putConversation(
          source,
          conversationId: 'c1',
          messages: const [
            ('u1', 'user', 'I live in Paris.'),
            ('a1', 'assistant', 'Okay.'),
          ],
        );
        await source.close();
        const assistant = 'assistant-1';
        final localFile = File('${directory.path}/live.sqlite');
        final parkedKey = MemoryBackupMerge.factKey(
          assistantId: assistant,
          kind: 'fact',
          text: 'Lives in Paris',
        );
        putMeta(localFile, {
          parkedKey: jsonEncode({
            'v': 1,
            'assistant': assistant,
            'kind': 'fact',
            'text': 'Lives in Paris',
            'refs': [
              ['c1', 'u1', 'local-stamp'],
            ],
            'status': 'pending',
            'pendingOperation': 'local-op',
            'revision': 2,
          }),
          'memory_correction_op_v1.local-op': jsonEncode({'v': 1}),
        });
        final expiredKey = MemoryBackupMerge.factKey(
          assistantId: assistant,
          kind: 'fact',
          text: 'Old temporary fact',
          untilIso: '2020-01-01T00:00:00.000Z',
        );
        putMeta(sourceFile, {
          parkedKey: jsonEncode({
            'v': 1,
            'assistant': assistant,
            'kind': 'fact',
            'text': 'Lives in Paris',
            'refs': [
              ['c1', 'u1', stampOf(sourceFile, 'c1', 'u1')],
            ],
            'status': 'active',
            'revision': 1,
          }),
          expiredKey: jsonEncode({
            'v': 1,
            'assistant': assistant,
            'kind': 'fact',
            'text': 'Old temporary fact',
            'refs': [
              ['c1', 'u1', stampOf(sourceFile, 'c1', 'u1')],
            ],
            'until': '2020-01-01T00:00:00.000Z',
            'status': 'active',
            'revision': 1,
          }),
        });

        final merge = await live.mergeBackupSnapshot(sourceFile);
        // The memory report travels on the chat merge result itself, so the
        // production path never needs `MemoryBackupMerge.lastReport`.
        final report = merge.memoryMerge!;
        final meta = readMeta(localFile);
        final parked = jsonDecode(meta[parkedKey]!) as Map;
        expect(parked['status'], 'pending');
        expect(parked['pendingOperation'], 'local-op');
        expect(parked['revision'], 2);
        expect(meta['memory_correction_op_v1.local-op'], isNotNull);
        expect(meta[expiredKey], isNull);
        expect(report.skippedReasons['expired_fact'], 1);
      },
    );

    test(
      'quarantines malformed cancellation receipts, fails closed for active facts, and exposes report reasons',
      () async {
        await putConversation(
          source,
          conversationId: 'c1',
          messages: const [
            ('u1', 'user', 'Always answer in English please.'),
            ('a1', 'assistant', 'Sure.'),
          ],
        );
        await source.close();
        const assistant = 'assistant-1';
        final factKey = MemoryBackupMerge.factKey(
          assistantId: assistant,
          kind: 'instruction',
          text: 'Always answer in English',
        );
        final badReceipt = MemoryBackupMerge.cancelReceiptKey('op-bad');
        putMeta(sourceFile, {
          factKey: jsonEncode({
            'v': 1,
            'assistant': assistant,
            'kind': 'instruction',
            'text': 'Always answer in English',
            'refs': [
              ['c1', 'u1', stampOf(sourceFile, 'c1', 'u1')],
            ],
            'status': 'active',
            'revision': 1,
          }),
          badReceipt: jsonEncode({
            'v': 2,
            'operationId': 'op-bad',
            'assistant': assistant,
            'replacementDigest':
                '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef',
            'replacementScope': 'assistant',
          }),
        });

        final merge = await live.mergeBackupSnapshot(sourceFile);
        final report = merge.memoryMerge!;
        final meta = readMeta(File('${directory.path}/live.sqlite'));
        expect(meta[badReceipt], isNull);
        expect(meta[factKey], isNull);
        expect(report.activeImportsBlocked, isTrue);
        expect(
          report.quarantineReasons[badReceipt],
          'malformed_cancel_receipt',
        );
        expect(report.hasFailures, isTrue);
        expect(report.toString(), contains('skippedReasons'));
      },
    );

    test('keeps local parked correction targets and journals while never '
        'importing a source parked claim', () async {
      await putConversation(
        source,
        conversationId: 'c1',
        messages: const [
          ('u1', 'user', 'Always answer briefly please.'),
          ('a1', 'assistant', 'Okay.'),
        ],
      );
      await source.close();
      const assistant = 'assistant-1';
      final sourceParkedClaim = MemoryBackupMerge.claimKey(
        assistantId: assistant,
        type: MemoryClaimType.rule,
        statement: 'The user wants brief answers',
        when: 'always',
      );
      const sourceJournal = 'memory_correction_op_v1.source-op';
      putMeta(sourceFile, {
        sourceParkedClaim: jsonEncode({
          'v': 1,
          'assistant': assistant,
          'type': 'rule',
          'statement': 'The user wants brief answers',
          'when': 'always',
          'exceptions': const <String>[],
          'refs': const <String>[],
          'status': 'archived',
          'archiveReason': 'pending_manual',
          'pendingOperation': 'source-op',
          'revision': 2,
        }),
        sourceJournal: jsonEncode({
          'v': 1,
          'operationId': 'source-op',
          'targetKind': 'claim',
          'factKey': sourceParkedClaim,
        }),
      });

      final localFile = File('${directory.path}/live.sqlite');
      final parkedFactKey = MemoryBackupMerge.factKey(
        assistantId: assistant,
        kind: 'fact',
        text: 'Lives in Paris',
      );
      final parkedClaimKey = MemoryBackupMerge.claimKey(
        assistantId: assistant,
        type: MemoryClaimType.rule,
        statement: 'Answers briefly',
        when: 'always',
      );
      final localRows = <String, String>{
        parkedFactKey: jsonEncode({
          'v': 1,
          'assistant': assistant,
          'kind': 'fact',
          'text': 'Lives in Paris',
          'refs': const <Object?>[],
          'status': 'pending',
          'pendingOperation': 'local-op',
          'revision': 3,
        }),
        parkedClaimKey: jsonEncode({
          'v': 1,
          'assistant': assistant,
          'type': 'rule',
          'statement': 'Answers briefly',
          'when': 'always',
          'exceptions': const <String>[],
          'refs': const <String>[],
          'status': 'archived',
          'archiveReason': 'pending_manual',
          'pendingOperation': 'local-op',
          'revision': 2,
        }),
        'memory_correction_op_v1.local-op': jsonEncode({
          'v': 1,
          'operationId': 'local-op',
          'targetKind': 'fact',
          'assistant': assistant,
          'factKey': parkedFactKey,
          'expectedRevision': 2,
          'replacement': 'Lives in Lyon',
          'replacementScope': 'assistant',
          'previousFact': const {'status': 'active'},
          'at': 1,
        }),
        'memory_correction_done_v1.local-done': jsonEncode({'v': 1}),
        'memory_review_resolve_v1.local-review': jsonEncode({'v': 1}),
      };
      putMeta(localFile, localRows);

      final merge = await live.mergeBackupSnapshot(sourceFile);
      final report = merge.memoryMerge!;
      final meta = readMeta(localFile);
      // Local pending operation state survives byte for byte: the merge
      // never rewrites or retires this device's parked targets, journals or
      // receipts, so its own recovery keeps working after the restore.
      localRows.forEach((key, value) => expect(meta[key], value));
      // The source's parked claim and its device-local journal never travel.
      expect(meta[sourceParkedClaim], isNull);
      expect(meta[sourceJournal], isNull);
      expect(report.claimsSkipped, 1);
      expect(report.skippedReasons['pending_claim'], 1);
      expect(report.volatileSkipped, 1);
      expect(report.hasFailures, isFalse);
    });

    test('attaches the memory report to the merge result and DataSync never '
        'reads the isolate-global slot', () async {
      await putConversation(
        source,
        conversationId: 'c1',
        messages: const [('u1', 'user', 'hello'), ('a1', 'assistant', 'hi')],
      );
      await source.close();

      final merge = await live.mergeBackupSnapshot(sourceFile);
      final report = merge.memoryMerge;
      expect(report, isNotNull);
      expect(identical(MemoryBackupMerge.lastReport, report), isTrue);

      // A DataSync that never merged anything exposes no memory report even
      // though the static slot is filled, proving the production path reads
      // only `BackupMergeReport.memoryMerge`.
      TestWidgetsFlutterBinding.ensureInitialized();
      final other = AppDatabase.open(
        file: File('${directory.path}/other.sqlite'),
      );
      try {
        final sync = DataSync(
          chatService: ChatService(),
          businessRepository: BusinessRepository(other),
        );
        expect(sync.lastMemoryMergeReport, isNull);
      } finally {
        await other.close();
      }
    });
  });
}
