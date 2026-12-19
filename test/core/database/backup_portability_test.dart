import 'package:Kelivo/core/database/chat_database_repository.dart'
    show ChatStorageMetaKeys;
import 'dart:convert';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:Kelivo/core/database/app_database.dart';
import 'package:Kelivo/core/database/backup_portability.dart';
import 'package:Kelivo/core/database/business_preferences.dart';
import 'package:Kelivo/core/database/business_repository.dart';
import 'package:Kelivo/core/database/business_restore_service.dart';
import 'package:Kelivo/core/database/business_settings_router.dart';
import 'package:Kelivo/core/database/extension_entity_store.dart';
import 'package:Kelivo/core/services/backup/data_sync.dart';

Map<String, Object> _workspace(String id, {bool linked = false}) => {
  'id': id,
  'name': id,
  'kind': linked ? 'linked' : 'managed',
  'hostPath': '/source/$id',
  'lastUsedAt': '2026-09-11T00:00:00Z',
};

void main() {
  late AppDatabase database;
  late BusinessRepository repository;
  late ExtensionEntityStore store;

  setUp(() async {
    database = AppDatabase(NativeDatabase.memory());
    repository = BusinessRepository(database);
    store = ExtensionEntityStore(database);
    final prefs = BusinessPreferences(repository);
    for (final key in BackupPortability.devicePreferenceKeys) {
      await prefs.setString(key, 'local-$key');
    }
    await prefs.setString('environment_mirrors_v1', '{}');
    await store.upsert('workspace', 'managed', _workspace('managed'));
    await store.upsert(
      'workspace',
      'linked',
      _workspace('linked', linked: true),
    );
    await store.upsert('externalMounts', 'global', {
      'mounts': [
        {'bookmark': 'local-bookmark', 'sourcePath': '/local/folder'},
      ],
    });
  });

  tearDown(() => database.close());

  test(
    'settings export excludes device data and keeps row identities aligned',
    () async {
      final before = await repository.readSnapshot();
      final exported = await DataSync.exportBusinessSettingsFrom(repository);
      final settings =
          jsonDecode(exported.settingsJson) as Map<String, dynamic>;
      for (final key in BackupPortability.devicePreferenceKeys) {
        expect(settings, isNot(contains(key)));
      }
      expect(settings['environment_mirrors_v1'], '{}');
      final workspaces =
          jsonDecode(settings['workspaces_v1'] as String) as List;
      expect(workspaces.single['id'], 'managed');
      expect(workspaces.single, isNot(contains('hostPath')));
      expect(workspaces.single, isNot(contains('lastUsedAt')));
      expect(exported.entityRowIds['workspaces_v1'], ['managed']);
      BusinessSettingsRouter.normalizeAndRoute(
        settings,
        entityRowIds: exported.entityRowIds,
      );
      expect((await repository.readSnapshot()).preferences, before.preferences);
      expect(await store.get('workspace', 'linked'), isNotNull);
    },
  );

  for (final merge in [false, true]) {
    test(
      '${merge ? 'merge' : 'overwrite'} ignores old device state and preserves local state',
      () async {
        final service = BusinessRestoreService(repository);
        final incoming = <String, Object?>{
          for (final key in BackupPortability.devicePreferenceKeys)
            key: {'old': 'invalid-device-value'},
          'workspaces_v1': jsonEncode([
            _workspace('foreign-linked', linked: true),
            _workspace('foreign-managed'),
          ]),
          'assistants_v1': jsonEncode([
            {'id': 'assistant', 'defaultWorkspaceId': 'foreign-linked'},
          ]),
        };
        if (merge) {
          await service.merge(incoming);
        } else {
          await service.overwrite(incoming);
        }
        final snapshot = await repository.readSnapshot();
        for (final key in BackupPortability.devicePreferenceKeys) {
          expect(snapshot.preferences[key], 'local-$key');
        }
        expect(await store.get('workspace', 'linked'), isNotNull);
        expect(await store.get('workspace', 'foreign-linked'), isNull);
        expect(await store.get('workspace', 'foreign-managed'), isNotNull);
        expect(await store.get('externalMounts', 'global'), isNotNull);
        final settings = await service.exportSettings();
        expect(
          (jsonDecode(settings['assistants_v1'] as String) as List).single,
          isNot(contains('defaultWorkspaceId')),
        );
      },
    );
  }

  test(
    'raw SQLite sanitization removes device state but keeps durable memory rules',
    () async {
      for (final id in ['managed', 'linked']) {
        await database.customStatement(
          'INSERT INTO conversation_rows (id, title, created_at, updated_at, extras_json) VALUES (?, ?, 0, 0, ?)',
          [
            id,
            id,
            jsonEncode({
              'workspace.id': id,
              'workspace.cwd': 'src',
              'workspace.tools_used': true,
              'workspace.allowAll': true,
              'tools.permission_mode': 'fullAccess',
              'other.feature': 'keep',
            }),
          ],
        );
      }
      // Device-local v2 runtime state: run tokens, pending windows, drafts,
      // retry/dirty/generation scheduling, unconfirmed review candidates and
      // terminal operation receipts. A pending operation journal
      // (`memory_correction_op_v1.*`) is deliberately absent: it makes the
      // snapshot nonterminal and `sanitizeDatabase` refuses it (see the
      // fail-closed tests below).
      final receipts = [
        ChatStorageMetaKeys.pendingImageRemoval,
        ChatStorageMetaKeys.pendingImageCopies,
        'memory.writer.v1.task.c3R1',
        'memory.engine.v1.claimdirty.c3R1',
        'memory.engine.v1.claimdraft.c3R1.abc',
        'memory.engine.v1.claimrebuild.c3R1',
        'memory.engine.v1.claimretry.c3R1',
        'memory.engine.v1.generation.c3R1',
        'memory.engine.v1.review.c3R1.abc',
        'memory_correction_done_v1.c3R1',
        'memory_review_resolve_v1.c3R1',
      ];
      // Durable v2 truth the user manages: facts, claims and every exclusion,
      // correction, removed activity and cleared-learning boundary.
      final durableMemoryKeys = [
        'memory.writer.v1.fact.c3R1.abc',
        'memory.engine.v1.exclude.c3R1.dXNlcg',
        'memory.engine.v1.corrected.c3R1.abc',
        'memory.engine.v1.claim.c3R1.abc',
        'memory.engine.v1.claimcorrected.c3R1.abc',
        'memory.engine.v1.boundary.c3R1',
        'memory.engine.v1.activity.c3R1',
        'memory_correction_cancel_v1.c3R1',
      ];
      for (final key in [...receipts, ...durableMemoryKeys]) {
        await database.customStatement(
          'INSERT INTO chat_storage_meta_rows(key,value) VALUES (?,?)',
          [key, 'synthetic'],
        );
      }
      // A *terminal* corrected target from a completed cross-store correction:
      // its durable status tombstone and `lastCorrectionOperation` marker must
      // travel with the backup even though the done receipt does not.
      const terminalFact = 'memory.writer.v1.fact.c3R1.terminal';
      final terminalFactValue = jsonEncode({
        'v': 1,
        'assistant': 'c3R1',
        'kind': 'fact',
        'refs': const <Object?>[],
        'status': 'corrected',
        'revision': 4,
        'correctedAt': 9,
        'lastCorrectionOperation': 'c3R1',
      });
      await database.customStatement(
        'INSERT INTO chat_storage_meta_rows(key,value) VALUES (?,?)',
        [terminalFact, terminalFactValue],
      );
      await BackupPortability.sanitizeDatabase(database);
      final remainingMetaKeys =
          (await database.select(database.chatStorageMetaRows).get())
              .map((row) => row.key)
              .toSet();
      expect(remainingMetaKeys, isNot(anyElement(isIn(receipts))));
      expect(remainingMetaKeys, containsAll(durableMemoryKeys));
      expect(remainingMetaKeys, contains(terminalFact));
      final remainingTerminalFact =
          (await database.select(database.chatStorageMetaRows).get())
              .firstWhere((row) => row.key == terminalFact)
              .value;
      expect(remainingTerminalFact, terminalFactValue);

      expect(await store.get('workspace', 'linked'), isNull);
      expect(await store.get('externalMounts', 'global'), isNull);
      expect(
        (await repository.readSnapshot()).preferences.keys,
        isNot(anyElement(isIn(BackupPortability.devicePreferenceKeys))),
      );
      final rows = await database
          .customSelect('SELECT id, extras_json FROM conversation_rows')
          .get();
      for (final row in rows) {
        final extras = jsonDecode(row.read<String>('extras_json')) as Map;
        expect(extras['other.feature'], 'keep');
        expect(extras, isNot(contains('workspace.allowAll')));
        expect(extras, isNot(contains('tools.permission_mode')));
        if (row.read<String>('id') == 'managed') {
          expect(extras['workspace.id'], 'managed');
          expect(extras['workspace.cwd'], 'src');
        } else {
          expect(extras.keys, ['other.feature']);
        }
      }
    },
  );

  // A backup taken while a cross-store manual correction is parked or
  // in-flight has no coherent terminal target to strip down to: the recovery
  // journal is device-local and never travels, so the authoritative target
  // would be lost for good. Sanitization therefore fails closed, before
  // deleting anything, with a typed and content-free error.
  group('backup mid-correction fails closed', () {
    Future<void> insertMeta(
      String key,
      String value,
    ) => database.customStatement(
      'INSERT OR REPLACE INTO chat_storage_meta_rows(key,value) VALUES (?,?)',
      [key, value],
    );

    Future<Set<String>> metaKeys() async =>
        (await database.select(database.chatStorageMetaRows).get())
            .map((row) => row.key)
            .toSet();

    test('refuses a pending operation journal and deletes nothing', () async {
      const journal = 'memory_correction_op_v1.b64-operation-id';
      const scheduled = 'memory.engine.v1.claimdirty.c3R1';
      const pendingImages = ChatStorageMetaKeys.pendingImageRemoval;
      await insertMeta(
        journal,
        jsonEncode({
          'v': 1,
          'operationId': 'b64-operation-id',
          'targetKind': 'fact',
          'assistant': 'assistant-1',
          'factKey': 'memory.writer.v1.fact.YXNzaXN0YW50LTE.dGVybWluYWw',
          'expectedRevision': 1,
          'replacement': 'private replacement text',
          'replacementScope': 'assistant',
          'previousFact': {'status': 'pending', 'text': 'private fact text'},
        }),
      );
      await insertMeta(scheduled, jsonEncode({'v': 1}));
      await insertMeta(pendingImages, jsonEncode({'v': 1}));

      final error = await BackupPortability.sanitizeDatabase(
        database,
      ).then<Object?>((_) => null, onError: (Object error) => error);
      expect(error, isA<BackupCorrectionStateException>());
      final failure = error! as BackupCorrectionStateException;
      expect(failure.pendingOperations, 1);
      expect(failure.parkedFacts, 0);
      expect(failure.parkedClaims, 0);
      expect(failure.isNonterminal, isTrue);
      // Content-free: no journal body, operation id or key travels in it.
      expect(
        failure.toString(),
        'BackupCorrectionStateException('
        '${BackupCorrectionStateException.reasonCode}, pendingOperations: 1, '
        'parkedFacts: 0, parkedClaims: 0)',
      );
      expect(failure.toString(), isNot(contains('private')));
      expect(failure.toString(), isNot(contains('b64-operation-id')));
      // The refusal happens before any cleanup: nothing was stripped from the
      // disposable copy, so no caller can observe a half-sanitized snapshot.
      expect(
        await metaKeys(),
        containsAll([journal, scheduled, pendingImages]),
      );
    });

    test('refuses a parked fact target', () async {
      const parkedFact = 'memory.writer.v1.fact.YXNzaXN0YW50LTE.dGVybWluYWw';
      await insertMeta(
        parkedFact,
        jsonEncode({
          'v': 1,
          'assistant': 'assistant-1',
          'kind': 'fact',
          'text': 'private fact text',
          'refs': const <Object?>[],
          'status': 'pending',
          'pendingOperation': 'b64-operation-id',
          'revision': 2,
        }),
      );
      await expectLater(
        BackupPortability.sanitizeDatabase(database),
        throwsA(
          isA<BackupCorrectionStateException>()
              .having((error) => error.parkedFacts, 'parkedFacts', 1)
              .having(
                (error) => error.pendingOperations,
                'pendingOperations',
                0,
              ),
        ),
      );
      // The user's authoritative target is still there afterwards.
      expect(await metaKeys(), contains(parkedFact));
    });

    test('refuses a parked claim target', () async {
      const parkedClaim = 'memory.engine.v1.claim.YXNzaXN0YW50LTE.dGVybWluYWw';
      await insertMeta(
        parkedClaim,
        jsonEncode({
          'v': 1,
          'assistant': 'assistant-1',
          'type': 'rule',
          'statement': 'private claim text',
          'when': 'always',
          'status': 'archived',
          'archiveReason': 'pending_manual',
          'pendingOperation': 'b64-operation-id',
          'revision': 2,
        }),
      );
      await expectLater(
        BackupPortability.sanitizeDatabase(database),
        throwsA(
          isA<BackupCorrectionStateException>().having(
            (error) => error.parkedClaims,
            'parkedClaims',
            1,
          ),
        ),
      );
      expect(await metaKeys(), contains(parkedClaim));
    });

    test('refuses a fact left in the parked pending status', () async {
      const pendingFact = 'memory.writer.v1.fact.YXNzaXN0YW50LTE.cGVuZGluZw';
      await insertMeta(
        pendingFact,
        jsonEncode({
          'v': 1,
          'assistant': 'assistant-1',
          'kind': 'fact',
          'text': 'private fact text',
          'refs': const <Object?>[],
          'status': 'pending',
          'revision': 1,
        }),
      );
      await expectLater(
        BackupPortability.sanitizeDatabase(database),
        throwsA(
          isA<BackupCorrectionStateException>().having(
            (error) => error.parkedFacts,
            'parkedFacts',
            1,
          ),
        ),
      );
      expect(await metaKeys(), contains(pendingFact));
    });

    test(
      'accepts a terminal snapshot: durable targets, tombstones and correction '
      'markers all survive while only volatile state is stripped',
      () async {
        final terminal = {
          'memory.writer.v1.fact.YXNzaXN0YW50LTE.dGVybWluYWw': jsonEncode({
            'v': 1,
            'assistant': 'assistant-1',
            'kind': 'fact',
            'refs': const <Object?>[],
            'status': 'corrected',
            'revision': 3,
            'correctedAt': 7,
            'lastCorrectionOperation': 'b64-operation-id',
          }),
          'memory.engine.v1.claim.YXNzaXN0YW50LTE.dGVybWluYWw': jsonEncode({
            'v': 1,
            'assistant': 'assistant-1',
            'type': 'rule',
            'statement': 'kept claim',
            'when': 'always',
            'status': 'active',
            'revision': 1,
          }),
          'memory.engine.v1.corrected.YXNzaXN0YW50LTE.dGVybWluYWw': jsonEncode({
            'v': 1,
            'assistant': 'assistant-1',
            'kind': 'fact',
            'at': 3,
          }),
          'memory.engine.v1.claimcorrected.YXNzaXN0YW50LTE.dGVybWluYWw':
              jsonEncode({
                'v': 1,
                'assistant': 'assistant-1',
                'normalized': 'kept claim',
                'at': 3,
              }),
          'memory_correction_cancel_v1.b64-operation-id': jsonEncode({
            'v': 1,
            'operationId': 'b64-operation-id',
            'assistant': 'assistant-1',
            'factKey': 'memory.writer.v1.fact.YXNzaXN0YW50LTE.dGVybWluYWw',
            'targetKind': 'fact',
            'replacementDigest':
                '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef',
            'replacementScope': 'assistant',
            'replacementAssistantId': 'assistant-1',
            'at': 11,
          }),
          'memory_correction_done_v1.b64-operation-id': jsonEncode({'v': 1}),
          'memory_review_resolve_v1.b64-operation-id': jsonEncode({'v': 1}),
          'memory.writer.v1.task.YXNzaXN0YW50LTE': jsonEncode({'v': 1}),
        };
        for (final entry in terminal.entries) {
          await insertMeta(entry.key, entry.value);
        }
        await insertMeta(
          'memory.engine.v1.claimdirty.YXNzaXN0YW50LTE',
          jsonEncode({'v': 1}),
        );

        await BackupPortability.sanitizeDatabase(database);
        final keys = await metaKeys();
        expect(keys, containsAll(terminal.keys.take(5)));
        expect(
          keys,
          isNot(contains('memory_correction_done_v1.b64-operation-id')),
        );
        expect(
          keys,
          isNot(contains('memory_review_resolve_v1.b64-operation-id')),
        );
        expect(keys, isNot(contains('memory.writer.v1.task.YXNzaXN0YW50LTE')));
        expect(
          keys,
          isNot(contains('memory.engine.v1.claimdirty.YXNzaXN0YW50LTE')),
        );
        const terminalFactKey =
            'memory.writer.v1.fact.YXNzaXN0YW50LTE.dGVybWluYWw';
        final fact = (await database.select(database.chatStorageMetaRows).get())
            .firstWhere((row) => row.key == terminalFactKey);
        // The corrected tombstone keeps its durable correction marker.
        expect(fact.value, terminal[terminalFactKey]);
        expect(fact.value, contains('lastCorrectionOperation'));
      },
    );
  });

  // Volatile v2 runtime records are device-local scheduling state: task rows
  // carry run tokens and pending windows, dirty/retry/generation markers can
  // start a paid background pass, and review rows are unconfirmed drafts.
  const volatileMemoryKeys = [
    'memory.writer.v1.task.c3R1',
    'memory.engine.v1.claimdirty.c3R1',
    'memory.engine.v1.claimdraft.c3R1.abc',
    'memory.engine.v1.claimrebuild.c3R1',
    'memory.engine.v1.claimretry.c3R1',
    'memory.engine.v1.generation.c3R1',
    'memory.engine.v1.review.c3R1.abc',
  ];

  // Durable v2 truth the user manages through the new engine. None of it may
  // be filtered out by export, import, merge or a restore.
  const durableMemoryKeys = [
    'memory.writer.v1.fact.c3R1.abc',
    'memory.engine.v1.exclude.c3R1.dXNlcg',
    'memory.engine.v1.corrected.c3R1.abc',
    'memory.engine.v1.claim.c3R1.abc',
    'memory.engine.v1.claimcorrected.c3R1.abc',
    'memory.engine.v1.boundary.c3R1',
    'memory.engine.v1.activity.c3R1',
  ];

  Future<void> putMemoryMetaKey(String key) => database.customStatement(
    'INSERT OR REPLACE INTO chat_storage_meta_rows(key,value) VALUES (?,?)',
    [key, '{"v":1}'],
  );

  for (final merge in [false, true]) {
    test(
      '${merge ? 'merge' : 'overwrite'} drops v2 runtime state and keeps v2 user semantics',
      () async {
        for (final key in [...volatileMemoryKeys, ...durableMemoryKeys]) {
          await putMemoryMetaKey(key);
        }
        final service = BusinessRestoreService(repository);
        // A foreign backup can still present runtime keys as setting keys.
        final incoming = <String, Object?>{
          for (final key in volatileMemoryKeys) key: '{"v":1}',
          'memory_engine_unknown_extra_v1': 'kept',
        };
        // Settings-only restore must not touch local memory runtime rows;
        // only an explicit full memory-state replacement cleans scheduling
        // hints (and even then pending operation state is preserved).
        if (merge) {
          await service.merge(incoming);
        } else {
          await service.overwrite(incoming);
        }
        final settingsOnlyMetaKeys =
            (await database.select(database.chatStorageMetaRows).get())
                .map((row) => row.key)
                .toSet();
        expect(settingsOnlyMetaKeys, containsAll(volatileMemoryKeys));
        expect(settingsOnlyMetaKeys, containsAll(durableMemoryKeys));
        if (merge) {
          await service.merge(incoming, memoryStateReplaced: true);
        } else {
          await service.overwrite(incoming, memoryStateReplaced: true);
        }
        final metaKeys =
            (await database.select(database.chatStorageMetaRows).get())
                .map((row) => row.key)
                .toSet();
        expect(metaKeys, isNot(anyElement(isIn(volatileMemoryKeys))));
        expect(metaKeys, containsAll(durableMemoryKeys));
        final preferences = (await repository.readSnapshot()).preferences;
        for (final key in volatileMemoryKeys) {
          expect(preferences, isNot(contains(key)));
        }
        // Keys outside the v2 runtime namespaces are not over-filtered.
        expect(preferences['memory_engine_unknown_extra_v1'], 'kept');
      },
    );
  }

  test(
    'export drops stale v2 runtime keys from the settings payload',
    () async {
      const staleKey = 'memory.engine.v1.claimdirty.c3R1';
      const durableKey = 'memory.engine.v1.exclude.c3R1.dXNlcg';
      for (final key in [staleKey, durableKey]) {
        await database.customStatement(
          'INSERT OR REPLACE INTO preference_rows (key, value, updated_at) '
          'VALUES (?, ?, 0)',
          [key, jsonEncode('{"v":1}')],
        );
      }
      final exported = await DataSync.exportBusinessSettingsFrom(repository);
      final settings =
          jsonDecode(exported.settingsJson) as Map<String, dynamic>;
      expect(settings, isNot(contains(staleKey)));
      expect(settings, contains(durableKey));
    },
  );

  for (final merge in [false, true]) {
    test(
      '${merge ? 'merge' : 'overwrite'} preserves parked corrections and pending operation receipts on settings-only restore',
      () async {
        const parkedFact = 'memory.writer.v1.fact.c3R1.parked';
        const parkedClaim = 'memory.engine.v1.claim.c3R1.parked';
        const journal = 'memory_correction_op_v1.op-c3R1';
        const done = 'memory_correction_done_v1.op-c3R1';
        const cancel = 'memory_correction_cancel_v1.op-c3R1';
        const dirty = 'memory.engine.v1.claimdirty.c3R1';
        const task = 'memory.writer.v1.task.c3R1';
        await database.customStatement(
          'INSERT INTO chat_storage_meta_rows(key,value) VALUES (?,?)',
          [
            parkedFact,
            jsonEncode({
              'v': 1,
              'status': 'pending',
              'pendingOperation': 'op-c3R1',
              'text': 'parked fact',
            }),
          ],
        );
        await database.customStatement(
          'INSERT INTO chat_storage_meta_rows(key,value) VALUES (?,?)',
          [
            parkedClaim,
            jsonEncode({
              'v': 1,
              'status': 'archived',
              'pendingOperation': 'op-c3R1',
              'archiveReason': 'pending_manual',
            }),
          ],
        );
        for (final key in [journal, done, cancel, dirty, task]) {
          await database.customStatement(
            'INSERT INTO chat_storage_meta_rows(key,value) VALUES (?,?)',
            [
              key,
              jsonEncode({'v': 1}),
            ],
          );
        }
        final service = BusinessRestoreService(repository);
        if (merge) {
          await service.merge({'theme_mode_v1': 'dark'});
        } else {
          await service.overwrite({'theme_mode_v1': 'dark'});
        }
        final keys = (await database.select(database.chatStorageMetaRows).get())
            .map((row) => row.key)
            .toSet();
        expect(
          keys,
          containsAll([
            parkedFact,
            parkedClaim,
            journal,
            done,
            cancel,
            dirty,
            task,
          ]),
        );
      },
    );
  }

  test(
    'full memory-state cleanup drops scheduling hints but keeps parked targets and pending operation receipts',
    () async {
      const parkedFact = 'memory.writer.v1.fact.c3R1.parked';
      const parkedClaim = 'memory.engine.v1.claim.c3R1.parked';
      const journal = 'memory_correction_op_v1.op-c3R1';
      const done = 'memory_correction_done_v1.op-c3R1';
      const cancel = 'memory_correction_cancel_v1.op-c3R1';
      const reviewResolve = 'memory_review_resolve_v1.op-c3R1';
      const dirty = 'memory.engine.v1.claimdirty.c3R1';
      const task = 'memory.writer.v1.task.c3R1';
      await database.customStatement(
        'INSERT INTO chat_storage_meta_rows(key,value) VALUES (?,?)',
        [
          parkedFact,
          jsonEncode({
            'v': 1,
            'status': 'pending',
            'pendingOperation': 'op-c3R1',
          }),
        ],
      );
      await database.customStatement(
        'INSERT INTO chat_storage_meta_rows(key,value) VALUES (?,?)',
        [
          parkedClaim,
          jsonEncode({
            'v': 1,
            'status': 'archived',
            'pendingOperation': 'op-c3R1',
          }),
        ],
      );
      for (final key in [journal, done, cancel, reviewResolve, dirty, task]) {
        await database.customStatement(
          'INSERT INTO chat_storage_meta_rows(key,value) VALUES (?,?)',
          [
            key,
            jsonEncode({'v': 1}),
          ],
        );
      }
      await BusinessRestoreService(
        repository,
      ).overwrite({'theme_mode_v1': 'dark'}, memoryStateReplaced: true);
      final keys = (await database.select(database.chatStorageMetaRows).get())
          .map((row) => row.key)
          .toSet();
      expect(keys, isNot(contains(dirty)));
      expect(keys, isNot(contains(task)));
      expect(
        keys,
        containsAll([
          parkedFact,
          parkedClaim,
          journal,
          done,
          cancel,
          reviewResolve,
        ]),
      );
    },
  );

  test(
    'backup reminder lastBackupAt is device-local while schedule preferences remain portable',
    () async {
      const lastBackupKey = 'backup_reminder_last_backup_at_v1';
      const portableKeys = {
        'backup_reminder_enabled_v1': true,
        'backup_reminder_interval_days_v1': 7,
        'backup_reminder_minutes_of_day_v1': 1200,
        'backup_reminder_enabled_at_v1': '2026-07-18T09:00:00.000Z',
      };

      expect(
        BusinessKeyRegistry.classify(lastBackupKey),
        BusinessKeyDisposition.preference,
      );
      expect(BackupPortability.devicePreferenceKeys, contains(lastBackupKey));
      for (final key in portableKeys.keys) {
        expect(BackupPortability.devicePreferenceKeys, isNot(contains(key)));
      }

      final prefs = BusinessPreferences(repository);
      await prefs.setBool('backup_reminder_enabled_v1', true);
      await prefs.setInt('backup_reminder_interval_days_v1', 7);
      await prefs.setInt('backup_reminder_minutes_of_day_v1', 1200);
      await prefs.setString(
        'backup_reminder_enabled_at_v1',
        '2026-07-18T09:00:00.000Z',
      );
      await prefs.setString(lastBackupKey, '2026-07-19T23:30:00.000Z');

      final portableSnapshot = BackupPortability.portable(
        await repository.readSnapshot(),
      );
      expect(portableSnapshot.preferences, isNot(contains(lastBackupKey)));
      for (final entry in portableKeys.entries) {
        expect(portableSnapshot.preferences[entry.key], entry.value);
      }

      final exported = await DataSync.exportBusinessSettingsFrom(repository);
      final exportedSettings =
          jsonDecode(exported.settingsJson) as Map<String, dynamic>;
      expect(exportedSettings, isNot(contains(lastBackupKey)));
      for (final entry in portableKeys.entries) {
        expect(exportedSettings[entry.key], entry.value);
      }

      await BackupPortability.sanitizeDatabase(database);
      final sanitized = await repository.readSnapshot();
      expect(sanitized.preferences, isNot(contains(lastBackupKey)));
      for (final entry in portableKeys.entries) {
        expect(sanitized.preferences[entry.key], entry.value);
      }
    },
  );

  for (final merge in [false, true]) {
    test(
      '${merge ? 'merge' : 'overwrite'} keeps local backup reminder timestamp and ignores stale incoming timestamp',
      () async {
        const lastBackupKey = 'backup_reminder_last_backup_at_v1';
        final prefs = BusinessPreferences(repository);
        await prefs.setString(lastBackupKey, '2026-07-19T23:30:00.000Z');

        final service = BusinessRestoreService(repository);
        final foreignBackup = <String, Object?>{
          'backup_reminder_enabled_v1': true,
          'backup_reminder_interval_days_v1': 3,
          'backup_reminder_minutes_of_day_v1': 540,
          'backup_reminder_enabled_at_v1': '2026-07-17T08:00:00.000Z',
          lastBackupKey: '2026-07-17T21:41:00.000Z',
        };
        if (merge) {
          await service.merge(foreignBackup);
        } else {
          await service.overwrite(foreignBackup);
        }

        final afterExisting = await repository.readSnapshot();
        expect(
          afterExisting.preferences[lastBackupKey],
          '2026-07-19T23:30:00.000Z',
        );
        expect(afterExisting.preferences['backup_reminder_enabled_v1'], isTrue);
        expect(
          afterExisting.preferences['backup_reminder_interval_days_v1'],
          3,
        );
        expect(
          afterExisting.preferences['backup_reminder_minutes_of_day_v1'],
          540,
        );
        expect(
          afterExisting.preferences['backup_reminder_enabled_at_v1'],
          '2026-07-17T08:00:00.000Z',
        );

        final freshDb = AppDatabase(NativeDatabase.memory());
        try {
          final freshRepo = BusinessRepository(freshDb);
          final freshService = BusinessRestoreService(freshRepo);
          if (merge) {
            await freshService.merge(foreignBackup);
          } else {
            await freshService.overwrite(foreignBackup);
          }
          final afterFresh = await freshRepo.readSnapshot();
          expect(afterFresh.preferences, isNot(contains(lastBackupKey)));
          expect(afterFresh.preferences['backup_reminder_enabled_v1'], isTrue);
          expect(afterFresh.preferences['backup_reminder_interval_days_v1'], 3);
          expect(
            afterFresh.preferences['backup_reminder_minutes_of_day_v1'],
            540,
          );
          expect(
            afterFresh.preferences['backup_reminder_enabled_at_v1'],
            '2026-07-17T08:00:00.000Z',
          );
        } finally {
          await freshDb.close();
        }
      },
    );
  }
}
