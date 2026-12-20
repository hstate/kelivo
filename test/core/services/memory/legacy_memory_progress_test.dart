import 'dart:convert';
import 'dart:io';

import 'package:Kelivo/core/database/app_database.dart';
import 'package:Kelivo/core/database/memory_writer_sqlite_store.dart';
import 'package:Kelivo/core/database/message_timeline_index.dart';
import 'package:Kelivo/core/services/memory/legacy_memory_progress.dart';
import 'package:Kelivo/core/services/memory/memory_engine_policy.dart';
import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

String _b64(String value) => base64Url.encode(utf8.encode(value));

String _taskKey(String stream) => 'memory.writer.v1.task.${_b64(stream)}';

String _generationKey(String assistant) =>
    'memory.engine.v1.generation.${_b64(assistant)}';

String _sourceStamp({
  required String id,
  required int rev,
  required int partRev,
  required int partId,
  required String body,
}) => sha256
    .convert(utf8.encode(jsonEncode([id, rev, partRev, partId, body])))
    .toString();

Future<void> _insertConversation(
  AppDatabase db,
  String stream, {
  String owner = 'A',
  int progress = -1,
}) => db.customStatement(
  'INSERT INTO conversation_rows(id,title,created_at,updated_at,assistant_id,last_memory_extracted_order) '
  'VALUES(?,?,?,?,?,?)',
  [stream, 'synthetic', 1, 1, owner, progress],
);

Future<void> _setProgress(AppDatabase db, String stream, int order) =>
    db.customStatement(
      'UPDATE conversation_rows SET last_memory_extracted_order=? WHERE id=?',
      [order, stream],
    );

Future<int> _progress(AppDatabase db, String stream) async {
  final row = await db
      .customSelect(
        'SELECT last_memory_extracted_order AS progress FROM conversation_rows WHERE id=?',
        variables: [Variable<String>(stream)],
      )
      .getSingle();
  return row.read<int>('progress');
}

Future<void> _addTurn(
  AppDatabase db,
  String stream,
  int order,
  String userText,
) async {
  final user = '$stream-u$order';
  final answer = '$stream-a$order';
  await db.customStatement(
    'INSERT INTO message_rows(id,conversation_id,role,timestamp,message_order,is_streaming) VALUES(?,?,?,?,?,?)',
    [user, stream, 'user', 1, order, 0],
  );
  await db.customStatement(
    'INSERT INTO message_rows(id,conversation_id,role,timestamp,message_order,is_streaming) VALUES(?,?,?,?,?,?)',
    [answer, stream, 'assistant', 1, order + 2, 0],
  );
  await db.customStatement(
    "INSERT INTO message_part_rows(conversation_id,revision_id,ordinal,kind,payload,created_at,updated_at) "
    "VALUES(?,?,0,'text',?,1,1)",
    [stream, user, userText],
  );
  await db.customStatement(
    "INSERT INTO message_part_rows(conversation_id,revision_id,ordinal,kind,payload,created_at,updated_at) "
    "VALUES(?,?,0,'text',?,1,1)",
    [stream, answer, 'Synthetic reply to $order'],
  );
}

Future<void> _insertMemoryEntry(
  AppDatabase db, {
  required String id,
  required String scope,
  String? assistantId,
  required String payload,
}) => db.customStatement(
  'INSERT INTO memory_entry_rows(id,sort_order,scope,assistant_id,type,status,content,'
  'content_normalized,entry_created_at,entry_updated_at,payload,updated_at) '
  'VALUES(?,?,?,?,?,?,?,?,?,?,?,?)',
  [
    id,
    0,
    scope,
    assistantId,
    'identity',
    'active',
    'legacy memory',
    'legacy memory',
    1,
    1,
    payload,
    1,
  ],
);

Future<int> _taskRowCount(AppDatabase db) async {
  final row = await db
      .customSelect(
        "SELECT count(*) AS n FROM chat_storage_meta_rows "
        "WHERE key GLOB 'memory.writer.v1.task.*'",
      )
      .getSingle();
  return row.read<int>('n');
}

Future<Map<String, dynamic>?> _taskRow(AppDatabase db, String stream) async {
  final rows = await db
      .customSelect(
        'SELECT value FROM chat_storage_meta_rows WHERE key=?',
        variables: [Variable<String>(_taskKey(stream))],
      )
      .get();
  if (rows.isEmpty) return null;
  return (jsonDecode(rows.single.read<String>('value')) as Map)
      .cast<String, dynamic>();
}

Future<AppDatabase> _open(File file) async => AppDatabase(
  NativeDatabase(file, setup: AppDatabase.installSearchFunctions),
);

void main() {
  group('pure legacy gate decision matrix', () {
    test('no legacy evidence stays clear', () {
      const none = LegacyMemoryEvidence(
        conversationsWithMessages: 0,
        legacyProgressConversations: 0,
        assistantAutoMemories: 0,
        globalAutoMemories: 0,
      );
      expect(decideLegacyMemoryGate(none).isFrozen, isFalse);
      const historyWithoutLegacy = LegacyMemoryEvidence(
        conversationsWithMessages: 5,
        legacyProgressConversations: 0,
        assistantAutoMemories: 0,
        globalAutoMemories: 0,
      );
      expect(decideLegacyMemoryGate(historyWithoutLegacy).isFrozen, isFalse);
    });

    test('old progress always freezes', () {
      for (final evidence in const [
        LegacyMemoryEvidence(
          conversationsWithMessages: 0,
          legacyProgressConversations: 1,
          assistantAutoMemories: 0,
          globalAutoMemories: 0,
        ),
        LegacyMemoryEvidence(
          conversationsWithMessages: 3,
          legacyProgressConversations: 2,
          assistantAutoMemories: 0,
          globalAutoMemories: 0,
        ),
      ]) {
        final gate = decideLegacyMemoryGate(evidence);
        expect(gate.isFrozen, isTrue);
        expect(gate.reason, 'legacy_progress');
      }
    });

    test(
      'assistant-scoped old automatic memory freezes even without history',
      () {
        const evidence = LegacyMemoryEvidence(
          conversationsWithMessages: 0,
          legacyProgressConversations: 0,
          assistantAutoMemories: 1,
          globalAutoMemories: 0,
        );
        final gate = decideLegacyMemoryGate(evidence);
        expect(gate.isFrozen, isTrue);
        expect(gate.reason, 'legacy_auto_memory');
      },
    );

    test(
      'global old automatic memory only freezes an assistant with history',
      () {
        const withHistory = LegacyMemoryEvidence(
          conversationsWithMessages: 1,
          legacyProgressConversations: 0,
          assistantAutoMemories: 0,
          globalAutoMemories: 2,
        );
        expect(decideLegacyMemoryGate(withHistory).isFrozen, isTrue);
        const historyFree = LegacyMemoryEvidence(
          conversationsWithMessages: 0,
          legacyProgressConversations: 0,
          assistantAutoMemories: 0,
          globalAutoMemories: 2,
        );
        expect(decideLegacyMemoryGate(historyFree).isFrozen, isFalse);
      },
    );

    test('unreadable legacy state fails closed', () {
      const evidence = LegacyMemoryEvidence(
        conversationsWithMessages: 0,
        legacyProgressConversations: 0,
        assistantAutoMemories: 0,
        globalAutoMemories: 0,
        unreadable: true,
      );
      final gate = decideLegacyMemoryGate(evidence);
      expect(gate.isFrozen, isTrue);
      expect(gate.reason, 'legacy_state_unreadable');
    });
  });

  group('pure legacy gate codec', () {
    test('null marker is clear; valid markers round-trip', () {
      expect(decodeLegacyMemoryGate(null).state, LegacyMemoryGateState.clear);
      final frozen = decodeLegacyMemoryGate(
        encodeFrozenLegacyGate(
          reasonCode: 'legacy_progress',
          atMs: 123,
          evidence: const LegacyMemoryEvidence(
            conversationsWithMessages: 1,
            legacyProgressConversations: 1,
            assistantAutoMemories: 0,
            globalAutoMemories: 0,
          ),
        ),
      );
      expect(frozen.isFrozen, isTrue);
      expect(frozen.reason, 'legacy_progress');
      expect(frozen.frozenAtMs, 123);
      final confirmed = decodeLegacyMemoryGate(
        encodeFutureOnlyLegacyGate(
          atMs: 456,
          boundaryRowId: 9,
          boundaryMaxTimestamp: 7000,
          frozenAtMs: 123,
        ),
      );
      expect(confirmed.state, LegacyMemoryGateState.futureOnly);
      expect(confirmed.boundaryRowId, 9);
      expect(confirmed.boundaryMaxTimestamp, 7000);
      expect(confirmed.frozenAtMs, 123);
      expect(confirmed.confirmedAtMs, 456);
    });

    test('malformed markers fail closed', () {
      for (final raw in <Object?>[
        'garbage',
        42,
        <String, Object?>{},
        <String, Object?>{'state': 'unknown'},
        <String, Object?>{'state': 'future_only'},
        <String, Object?>{'state': 'future_only', 'boundaryRowId': -1},
        <String, Object?>{'state': 'future_only', 'boundaryRowId': '9'},
        <String, Object?>{
          'state': 'future_only',
          'boundaryRowId': 9,
          'boundaryMaxTimestamp': 'later',
        },
        <String, Object?>{
          'state': 'future_only',
          'boundaryRowId': 9,
          'boundaryMaxTimestamp': -5,
        },
      ]) {
        final gate = decodeLegacyMemoryGate(raw);
        expect(gate.isFrozen, isTrue, reason: '$raw');
        expect(gate.reason, 'invalid_legacy_marker', reason: '$raw');
      }
      final frozenWithoutReason = decodeLegacyMemoryGate(<String, Object?>{
        'state': 'frozen',
      });
      expect(frozenWithoutReason.isFrozen, isTrue);
      expect(frozenWithoutReason.reason, 'invalid_legacy_marker');
    });
  });

  group('future-only boundary', () {
    const confirmed = LegacyMemoryGate.futureOnly(boundaryRowId: 10);

    test('clear allows and frozen denies every turn', () {
      expect(
        legacyTurnAfterBoundary(
          const LegacyMemoryGate.clear(),
          userRowId: 1,
          assistantRowId: 2,
        ),
        isTrue,
      );
      expect(
        legacyTurnAfterBoundary(
          const LegacyMemoryGate.frozen(reasonCode: 'legacy_progress'),
          userRowId: 99,
          assistantRowId: 100,
        ),
        isFalse,
      );
    });

    test('both user and assistant messages must be strictly newer', () {
      expect(
        legacyTurnAfterBoundary(confirmed, userRowId: 11, assistantRowId: 12),
        isTrue,
      );
      expect(
        legacyTurnAfterBoundary(confirmed, userRowId: 10, assistantRowId: 12),
        isFalse,
      );
      expect(
        legacyTurnAfterBoundary(confirmed, userRowId: 11, assistantRowId: 10),
        isFalse,
      );
      expect(
        legacyTurnAfterBoundary(confirmed, userRowId: null, assistantRowId: 12),
        isFalse,
      );
      expect(
        legacyTurnAfterBoundary(
          const LegacyMemoryGate.futureOnly(boundaryRowId: -1),
          userRowId: 1,
          assistantRowId: 2,
        ),
        isFalse,
      );
    });

    test('timestamp fallback admits a new turn after rowids are reused', () {
      const gate = LegacyMemoryGate.futureOnly(
        boundaryRowId: 10,
        boundaryMaxTimestamp: 5000,
      );
      // Old reused rowids but timestamps not newer than the boundary: reject.
      expect(
        legacyTurnAfterBoundary(
          gate,
          userRowId: 1,
          assistantRowId: 2,
          userTimestamp: 4999,
          assistantTimestamp: 5000,
        ),
        isFalse,
      );
      // Deleted history let SQLite reuse old rowids; newer timestamps show the
      // turn is genuinely new.
      expect(
        legacyTurnAfterBoundary(
          gate,
          userRowId: 1,
          assistantRowId: 2,
          userTimestamp: 6000,
          assistantTimestamp: 6001,
        ),
        isTrue,
      );
    });
  });

  group('SQLite legacy migration gate', () {
    late Directory directory;
    late File file;
    late AppDatabase db;
    var now = DateTime.utc(2026, 12, 19, 22);

    setUp(() async {
      directory = await Directory.systemTemp.createTemp('kelivo-legacy-gate-');
      file = File('${directory.path}/gate.sqlite');
      db = await _open(file);
      now = DateTime.utc(2026, 12, 19, 22);
    });

    tearDown(() async {
      await db.close();
      await directory.delete(recursive: true);
    });

    test(
      'legacy progress + history freezes across restarts without learning',
      () async {
        await _insertConversation(db, 'old', owner: 'A');
        await _addTurn(db, 'old', 0, 'old user text');
        await _setProgress(db, 'old', 0);
        var store = MemoryWriterSqliteStore(db);

        final gate = await store.ensureLegacyMemoryFreeze(
          assistantId: 'A',
          now: now,
        );
        expect(gate.isFrozen, isTrue);
        expect(gate.reason, 'legacy_progress');

        // Re-observing an old completion never creates a task.
        await store.observeCompleted(
          stream: 'old',
          assistant: 'A',
          assistantMessage: 'old-a0',
          stillAllowed: () => true,
          now: now,
        );
        expect(await _taskRowCount(db), 0);
        expect(await store.claim(now.add(const Duration(minutes: 1))), isNull);
        // Old legacy progress is neither advanced nor reset.
        expect(await _progress(db, 'old'), 0);

        final progress = await store.readWriterProgress(assistantId: 'A');
        expect(progress.legacyFrozen, isTrue);
        expect(progress.legacyFreezeReason, 'legacy_progress');
        expect(progress.queued, 0);

        // Restart: the durable marker keeps the assistant frozen.
        await db.close();
        db = await _open(file);
        store = MemoryWriterSqliteStore(db);
        expect((await store.readLegacyMemoryGate('A')).isFrozen, isTrue);
        expect(
          (await store.readWriterProgress(assistantId: 'A')).legacyFrozen,
          isTrue,
        );
        expect(await store.claim(now.add(const Duration(hours: 2))), isNull);
        expect(await _taskRowCount(db), 0);
      },
    );

    test(
      'pending experimental task is revoked instead of claimed when frozen',
      () async {
        await _insertConversation(db, 'exp', owner: 'A');
        await _addTurn(db, 'exp', 0, 'experimental user text');
        final store = MemoryWriterSqliteStore(db);

        // Experimental v2 install before any legacy progress existed.
        expect(
          (await store.ensureLegacyMemoryFreeze(
            assistantId: 'A',
            now: now,
          )).isFrozen,
          isFalse,
        );
        await store.observeCompleted(
          stream: 'exp',
          assistant: 'A',
          assistantMessage: 'exp-a0',
          stillAllowed: () => true,
          now: now,
        );
        expect((await _taskRow(db, 'exp'))?['state'], 'pending');

        // A legacy version then writes its old watermark on the same device.
        await _setProgress(db, 'exp', 0);
        expect(await store.claim(now.add(const Duration(seconds: 1))), isNull);
        final task = await _taskRow(db, 'exp');
        expect(task?['state'], 'revoked');
        expect(task?['reason'], 'legacy_frozen');
        expect(task?['run'], isNull);
        expect(
          (await store.readWriterProgress(assistantId: 'A')).legacyFrozen,
          isTrue,
        );
      },
    );

    test('history-free and never-learned assistants stay clear', () async {
      final store = MemoryWriterSqliteStore(db);
      expect(
        (await store.ensureLegacyMemoryFreeze(
          assistantId: 'B',
          now: now,
        )).isFrozen,
        isFalse,
      );
      expect(
        (await store.readWriterProgress(assistantId: 'B')).legacyFrozen,
        isFalse,
      );

      await _insertConversation(db, 'fresh', owner: 'C');
      await _addTurn(db, 'fresh', 0, 'fresh history');
      final c = await store.ensureLegacyMemoryFreeze(
        assistantId: 'C',
        now: now,
      );
      expect(c.state, LegacyMemoryGateState.clear);
      expect(
        (await store.readWriterProgress(assistantId: 'C')).legacyFrozen,
        isFalse,
      );
    });

    test(
      'explicit future-only confirmation never imports old messages',
      () async {
        await _insertConversation(db, 'legacy', owner: 'A');
        await _addTurn(db, 'legacy', 0, 'old turn user text');
        final store = MemoryWriterSqliteStore(db);

        // Experimental task created while the gate was still clear.
        await store.observeCompleted(
          stream: 'legacy',
          assistant: 'A',
          assistantMessage: 'legacy-a0',
          stillAllowed: () => true,
          now: now,
        );
        expect((await _taskRow(db, 'legacy'))?['state'], 'pending');

        await _setProgress(db, 'legacy', 0);
        final frozen = await store.ensureLegacyMemoryFreeze(
          assistantId: 'A',
          now: now,
        );
        expect(frozen.isFrozen, isTrue);
        expect((await _taskRow(db, 'legacy'))?['state'], 'revoked');

        final confirmed = await store.confirmLegacyFutureOnly(
          assistantId: 'A',
          now: now.add(const Duration(seconds: 5)),
        );
        expect(confirmed.state, LegacyMemoryGateState.futureOnly);
        expect(confirmed.boundaryRowId, isNotNull);
        expect((await _taskRow(db, 'legacy'))?['state'], 'revoked');

        // Replaying the old completion after confirmation creates no task.
        await store.observeCompleted(
          stream: 'legacy',
          assistant: 'A',
          assistantMessage: 'legacy-a0',
          stillAllowed: () => true,
          now: now.add(const Duration(seconds: 6)),
        );
        expect((await _taskRow(db, 'legacy'))?['state'], 'revoked');

        // Only a genuinely newer turn (both messages inserted after the
        // confirmation) may create a task.
        await _addTurn(db, 'legacy', 10, 'future user text');
        await store.observeCompleted(
          stream: 'legacy',
          assistant: 'A',
          assistantMessage: 'legacy-a10',
          stillAllowed: () => true,
          now: now.add(const Duration(seconds: 7)),
        );
        final futureTask = await _taskRow(db, 'legacy');
        expect(futureTask?['state'], 'pending');
        expect(futureTask?['endId'], 'legacy-a10');
        expect(futureTask?['start'], 1); // position before the new user message
        expect(await _progress(db, 'legacy'), 0);
        expect(
          await store.claim(now.add(const Duration(seconds: 8))),
          isNotNull,
        );
      },
    );

    test('malformed legacy fields fail closed', () async {
      await _insertConversation(db, 'bad', owner: 'A');
      await _addTurn(db, 'bad', 0, 'history');
      await _insertMemoryEntry(
        db,
        id: 'bad-memory',
        scope: 'assistant',
        assistantId: 'A',
        payload: '{not json',
      );
      final store = MemoryWriterSqliteStore(db);
      final gate = await store.ensureLegacyMemoryFreeze(
        assistantId: 'A',
        now: now,
      );
      expect(gate.isFrozen, isTrue);
      expect(gate.reason, 'legacy_auto_memory');

      // A corrupted learning-state row is frozen, not trusted or crashed on.
      await db.customStatement(
        'INSERT OR REPLACE INTO chat_storage_meta_rows(key,value) VALUES(?,?)',
        [_generationKey('B'), '{broken'],
      );
      final corrupt = await store.readLegacyMemoryGate('B');
      expect(corrupt.isFrozen, isTrue);
      expect(corrupt.reason, 'legacy_state_unreadable');
      expect(await store.claim(now), isNull);

      // A syntactically valid but unusable marker fails closed as well.
      await db.customStatement(
        'INSERT OR REPLACE INTO chat_storage_meta_rows(key,value) VALUES(?,?)',
        [
          _generationKey('C'),
          jsonEncode({
            'v': 1,
            'assistant': 'C',
            'generation': 0,
            'legacyFreeze': {'state': 'future_only'},
          }),
        ],
      );
      final invalid = await store.readLegacyMemoryGate('C');
      expect(invalid.isFrozen, isTrue);
      expect(invalid.reason, 'invalid_legacy_marker');
    });

    test('active fact matching a durable correction marker is not usable', () async {
      const text = 'User prefers dark mode';
      await _insertConversation(db, 's', owner: 'A');
      await _addTurn(db, 's', 0, 'I always want dark mode');
      await MessageTimelineIndex(db).ensureConversation('s');
      final part = await db
          .customSelect(
            'SELECT p.part_id AS pid, p.updated_at AS prev, COALESCE(m.updated_at,m.timestamp) AS rev '
            'FROM message_part_rows p JOIN message_rows m ON m.id=p.revision_id '
            'WHERE p.revision_id=? AND p.ordinal=0',
            variables: [Variable<String>('s-u0')],
          )
          .getSingle();
      final stamp = _sourceStamp(
        id: 's-u0',
        rev: part.read<int>('rev'),
        partRev: part.read<int>('prev'),
        partId: part.read<int>('pid'),
        body: 'I always want dark mode',
      );
      final ownerKey = _b64('A');
      final factKey =
          'memory.writer.v1.fact.$ownerKey.'
          '${sha256.convert(utf8.encode(jsonEncode(['instruction', text, null])))}';
      await db.customStatement(
        'INSERT OR REPLACE INTO chat_storage_meta_rows(key,value) VALUES(?,?)',
        [
          factKey,
          jsonEncode({
            'v': 1,
            'kind': 'instruction',
            'text': text,
            'refs': [
              ['s', 's-u0', stamp],
            ],
            'until': null,
            'assistant': 'A',
            'status': 'active',
            'revision': 1,
          }),
        ],
      );
      final store = MemoryWriterSqliteStore(db);
      const permissions = MemoryEnginePermissions(
        assistantId: 'A',
        memoryEnabled: true,
        autoLearnEnabled: true,
        profileEnabled: true,
        historyEnabled: true,
        summaryEnabled: true,
        globalReadEnabled: true,
        globalWriteEnabled: true,
      );
      Future<List<String>> usableTexts() async {
        final read = await store.readEngineFacts(
          assistantId: 'A',
          now: now,
          permissions: permissions,
          purpose: MemoryEnginePurpose.preview,
        );
        return read.usable.map((fact) => fact.text).toList(growable: false);
      }

      expect(await usableTexts(), contains(text));

      final normalized = text
          .trim()
          .replaceAll(RegExp(r'\s+'), ' ')
          .toLowerCase();
      final markerKey =
          'memory.engine.v1.corrected.$ownerKey.'
          '${sha256.convert(utf8.encode(jsonEncode(['instruction', normalized])))}';
      await db.customStatement(
        'INSERT OR REPLACE INTO chat_storage_meta_rows(key,value) VALUES(?,?)',
        [
          markerKey,
          jsonEncode({
            'v': 1,
            'assistant': 'A',
            'kind': 'instruction',
            'at': 1,
          }),
        ],
      );
      expect(await usableTexts(), isNot(contains(text)));
    });
  });
}
