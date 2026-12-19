import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:Kelivo/core/database/app_database.dart';
import 'package:Kelivo/core/database/memory_runtime_keys.dart';
import 'package:Kelivo/core/services/memory/memory_legacy_guard.dart';

void main() {
  tearDown(MemoryLegacyGuard.reset);

  group('key registry', () {
    test('every namespace the store writes is registered once', () {
      final durable = MemoryRuntimeKeys.durablePrefixes.toList()..sort();
      final volatile = MemoryRuntimeKeys.volatilePrefixes.toList()..sort();
      final registered = [...durable, ...volatile]..sort();
      final digest = [...MemoryRuntimeKeys.registryDigestInput]..sort();
      expect(registered, digest);
      // No prefix may be both durable and volatile, and none may be a prefix
      // of another (a GLOB/delete rule would then swallow durable records).
      for (final prefix in registered) {
        expect(MemoryRuntimeKeys.isDurable(prefix), !volatile.contains(prefix));
        expect(
          MemoryRuntimeKeys.isUnknownMemoryRecord('${prefix}x'),
          isFalse,
          reason: prefix,
        );
        for (final other in registered) {
          if (identical(prefix, other)) continue;
          expect(
            other.startsWith(prefix),
            isFalse,
            reason: '$other must not start with $prefix',
          );
        }
      }
    });

    test(
      'future correction namespaces and scheduling cleanup stay classified',
      () {
        for (final key in const [
          'memory_correction_cancel_v2.op',
          'memory_correction_op_v2.op',
          'memory_review_resolve_v2.op',
        ]) {
          expect(MemoryRuntimeKeys.isMemoryRecordKey(key), isTrue);
          expect(MemoryRuntimeKeys.isUnknownMemoryRecord(key), isTrue);
        }
        final statement = MemoryRuntimeKeys.deleteSchedulingVolatileStatement;
        for (final prefix in MemoryRuntimeKeys.schedulingVolatilePrefixes) {
          expect(statement, contains("key GLOB '$prefix*'"));
        }
        for (final key in const [
          'memory_correction_op_v1.',
          'memory_correction_done_v1.',
          'memory_correction_cancel_v1.',
          'memory_review_resolve_v1.',
        ]) {
          expect(statement, isNot(contains(key)));
        }
        final full = MemoryRuntimeKeys.deleteVolatileStatement;
        expect(full, contains("key GLOB 'memory_correction_op_v1.*'"));
        expect(full, contains("key GLOB 'memory_correction_done_v1.*'"));
        expect(full, isNot(contains('memory_correction_cancel_v1.')));
        // Device-local authorization generations must travel neither in a
        // backup nor through merge, but a live full restore keeps its own.
        expect(
          MemoryRuntimeKeys.isUnknownMemoryRecord(
            'memory.engine.v1.scopeauth.v1',
          ),
          isFalse,
        );
        expect(full, contains("key GLOB 'memory.engine.v1.scopeauth.*'"));
        expect(statement, isNot(contains('scopeauth')));
      },
    );

    test('the volatile delete statement covers every volatile namespace', () {
      final statement = MemoryRuntimeKeys.deleteVolatileStatement;
      expect(statement, startsWith('DELETE FROM chat_storage_meta_rows'));
      for (final prefix in MemoryRuntimeKeys.volatilePrefixes) {
        expect(statement, contains("key GLOB '$prefix*'"));
      }
      for (final prefix in MemoryRuntimeKeys.durablePrefixes) {
        expect(statement, isNot(contains(prefix)));
      }
    });

    test('per-assistant scope authorization keys stay device-local', () {
      // Scope authorization is stored once per assistant under the reserved
      // prefix, with the pre-isolation global key sharing that same namespace.
      expect(MemoryRuntimeKeys.scopeAuth, 'memory.engine.v1.scopeauth.');
      expect(
        MemoryRuntimeKeys.registryDigestInput,
        contains(MemoryRuntimeKeys.scopeAuth),
      );
      const keys = [
        'memory.engine.v1.scopeauth.v1',
        'memory.engine.v1.scopeauth.YXNzaXN0YW50',
        'memory.engine.v1.scopeauth.YXNzaXN0YW50Qg',
      ];
      final full = MemoryRuntimeKeys.deleteVolatileStatement;
      final scheduling = MemoryRuntimeKeys.deleteSchedulingVolatileStatement;
      for (final key in keys) {
        expect(MemoryRuntimeKeys.isMemoryRecordKey(key), isTrue);
        expect(MemoryRuntimeKeys.isVolatile(key), isTrue);
        expect(MemoryRuntimeKeys.isDurable(key), isFalse);
        expect(MemoryRuntimeKeys.isUnknownMemoryRecord(key), isFalse);
        expect(MemoryRuntimeKeys.durableNamespace(key), isNull);
        expect(
          MemoryRuntimeKeys.volatileNamespace(key),
          'memory.engine.v1.scopeauth.',
        );
        // Stripped from backup payload copies and merge imports...
        expect(full, contains("key GLOB '${MemoryRuntimeKeys.scopeAuth}*'"));
        // ...while a live restore/merge keeps this device's own generations.
        expect(scheduling, isNot(contains('scopeauth')));
        expect(
          MemoryRuntimeKeys.schedulingVolatilePrefixes,
          isNot(contains(MemoryRuntimeKeys.scopeAuth)),
        );
      }
      // Device-local generations are never treated as durable v2 truth.
      final decision = MemoryLegacyGuard.evaluate(keys);
      expect(decision.blocksLegacyMemory, isFalse);
      expect(decision.legacyMemoryAllowed, isTrue);
      expect(decision.volatileNamespaces.toSet(), {
        MemoryRuntimeKeys.scopeAuth,
      });
    });
  });

  group('pure rules', () {
    test('no v2 record at all leaves the legacy path usable', () {
      final decision = MemoryLegacyGuard.evaluate(const [
        'hive_migration_complete_v1',
        'active_streaming_ids',
        'memory_engine_unrelated_setting_v1',
        'assistant_memories_v1',
      ]);
      expect(decision.blocksLegacyMemory, isFalse);
      expect(decision.legacyMemoryAllowed, isTrue);
      expect(decision.legacyInjectionAllowed, isTrue);
      expect(decision.legacyToolsAllowed, isTrue);
      expect(decision.legacyWritesAllowed, isTrue);
      expect(decision.blockerCodes, isEmpty);
      expect(decision.volatileNamespaces, isEmpty);
    });

    test('every durable v2 namespace blocks the old executor', () {
      const expectations = {
        'memory.writer.v1.fact.YXNzaXN0YW50.abc':
            MemoryLegacyGuardReason.v2Facts,
        'memory.engine.v1.exclude.YXNzaXN0YW50.dXNlcg':
            MemoryLegacyGuardReason.v2Exclusions,
        'memory.engine.v1.corrected.YXNzaXN0YW50.abc':
            MemoryLegacyGuardReason.v2Corrections,
        'memory.engine.v1.claim.YXNzaXN0YW50.abc':
            MemoryLegacyGuardReason.v2Claims,
        'memory.engine.v1.claimcorrected.YXNzaXN0YW50.abc':
            MemoryLegacyGuardReason.v2ClaimCorrections,
        'memory.engine.v1.boundary.YXNzaXN0YW50':
            MemoryLegacyGuardReason.v2ClearBoundary,
        'memory.engine.v1.activity.YXNzaXN0YW50':
            MemoryLegacyGuardReason.v2RemovedActivity,
      };
      for (final entry in expectations.entries) {
        final decision = MemoryLegacyGuard.evaluate([entry.key]);
        expect(
          decision.blockers,
          contains(entry.value),
          reason: '${entry.key} must block the legacy path',
        );
        expect(decision.blocksLegacyMemory, isTrue);
        expect(decision.legacyMemoryAllowed, isFalse);
        // The fallback answer is the same for every write/inject gate.
        expect(decision.legacyInjectionAllowed, isFalse);
        expect(decision.legacyToolsAllowed, isFalse);
        expect(decision.legacyWritesAllowed, isFalse);
        expect(decision.memoryInjectionAllowed, isFalse);
        expect(decision.memoryWritesAllowed, isFalse);
      }
    });

    test('volatile runtime records alone do not block chat', () {
      const volatileKeys = [
        'memory.writer.v1.task.YXNzaXN0YW50',
        'memory.engine.v1.claimdirty.YXNzaXN0YW50',
        'memory.engine.v1.claimdraft.YXNzaXN0YW50.abc',
        'memory.engine.v1.claimrebuild.YXNzaXN0YW50',
        'memory.engine.v1.claimretry.YXNzaXN0YW50',
        'memory.engine.v1.generation.YXNzaXN0YW50',
        'memory.engine.v1.review.YXNzaXN0YW50.abc',
      ];
      final decision = MemoryLegacyGuard.evaluate(volatileKeys);
      expect(decision.blocksLegacyMemory, isFalse);
      expect(decision.legacyMemoryAllowed, isTrue);
      expect(decision.volatileNamespaces.toSet(), {
        MemoryRuntimeKeys.tasks,
        MemoryRuntimeKeys.claimDirty,
        MemoryRuntimeKeys.claimDraft,
        MemoryRuntimeKeys.claimRebuild,
        MemoryRuntimeKeys.claimRetry,
        MemoryRuntimeKeys.generation,
        MemoryRuntimeKeys.review,
      });
    });

    test('an unknown or newer v2 namespace fails closed', () {
      for (final key in const [
        'memory.engine.v2.exclude.YXNzaXN0YW50',
        'memory.writer.v2.task.YXNzaXN0YW50',
        'memory.engine.v1.unknown.YXNzaXN0YW50',
        'memory.engine.v1.',
        'memory.writer.v1.',
      ]) {
        final decision = MemoryLegacyGuard.evaluate([key]);
        expect(decision.blockers, {
          MemoryLegacyGuardReason.unknownMemoryRecord,
        }, reason: key);
        expect(decision.blocksLegacyMemory, isTrue);
      }
    });

    test('durable records outrank volatile ones in the same database', () {
      final decision = MemoryLegacyGuard.evaluate(const [
        'memory.writer.v1.task.YXNzaXN0YW50',
        'memory.engine.v1.exclude.YXNzaXN0YW50.dXNlcg',
      ]);
      expect(decision.blockers, {MemoryLegacyGuardReason.v2Exclusions});
      expect(decision.volatileNamespaces, {MemoryRuntimeKeys.tasks});
      expect(decision.blocksLegacyMemory, isTrue);
    });
  });

  group('storage probe', () {
    late AppDatabase database;

    setUp(() async {
      database = AppDatabase(NativeDatabase.memory());
      await database.customSelect('SELECT 1;').getSingle();
    });

    tearDown(() => database.close());

    Future<void> putKey(String key) => database.customStatement(
      'INSERT OR REPLACE INTO chat_storage_meta_rows(key,value) VALUES (?,?)',
      [key, '{"v":1}'],
    );

    test('reads the live key set instead of trusting a cache', () async {
      await putKey('hive_migration_complete_v1');
      expect(
        (await MemoryLegacyGuard.evaluateDatabase(database)).blocksLegacyMemory,
        isFalse,
      );

      await putKey('memory.engine.v1.exclude.YXNzaXN0YW50.dXNlcg');
      var decision = await MemoryLegacyGuard.evaluateDatabase(database);
      expect(decision.blockers, {MemoryLegacyGuardReason.v2Exclusions});

      // Removing the v2 rows makes the old path usable again: the guard is a
      // read of current state, never a sticky downgrade.
      await database.customStatement(
        'DELETE FROM chat_storage_meta_rows WHERE key LIKE ?',
        ['memory.engine.v1.%'],
      );
      await putKey('memory.writer.v1.fact.YXNzaXN0YW50.abc');
      decision = await MemoryLegacyGuard.evaluateDatabase(database);
      expect(decision.blockers, {MemoryLegacyGuardReason.v2Facts});
    });

    test(
      'corrupted durable state fails closed even for a known namespace',
      () async {
        await putKey('memory.engine.v1.corrected.YXNzaXN0YW50.abc');
        final valid = await MemoryLegacyGuard.evaluateDatabase(database);
        expect(valid.blocksLegacyMemory, isTrue);

        await database.customStatement(
          'UPDATE chat_storage_meta_rows SET value=? WHERE key=?',
          [
            '{"v":2,"corrupted":true}',
            'memory.engine.v1.corrected.YXNzaXN0YW50.abc',
          ],
        );
        final corrupted = await MemoryLegacyGuard.evaluateDatabase(database);
        expect(corrupted.blocksLegacyMemory, isTrue);
        expect(
          corrupted.blockers,
          contains(MemoryLegacyGuardReason.unknownMemoryRecord),
        );
      },
    );

    test('future correction keys block the legacy path', () async {
      for (final key in const [
        'memory_correction_cancel_v2.op',
        'memory_correction_op_v2.op',
      ]) {
        final decision = MemoryLegacyGuard.evaluate([key]);
        expect(
          decision.blockers,
          contains(MemoryLegacyGuardReason.unknownMemoryRecord),
          reason: key,
        );
        expect(decision.blocksLegacyMemory, isTrue);
      }
    });

    test('an unreadable database blocks instead of guessing', () async {
      final decision = await MemoryLegacyGuard.evaluateFrom(
        () async => throw StateError('database unavailable'),
      );
      expect(decision.blockers, {MemoryLegacyGuardReason.storageUnreadable});
      expect(decision.blocksLegacyMemory, isTrue);
    });
  });

  group('process gate', () {
    late AppDatabase database;

    setUp(() async {
      database = AppDatabase(NativeDatabase.memory());
      await database.customSelect('SELECT 1;').getSingle();
    });

    tearDown(() => database.close());

    test('refresh installs the decision and notifies listeners', () async {
      expect(MemoryLegacyGuard.evaluated, isFalse);
      expect(MemoryLegacyGuard.legacyMemoryAllowed, isTrue);
      final seen = <bool>[];
      void listener(MemoryLegacyGuardDecision decision) =>
          seen.add(decision.blocksLegacyMemory);
      MemoryLegacyGuard.addListener(listener);

      await database.customStatement(
        'INSERT INTO chat_storage_meta_rows(key,value) VALUES (?,?)',
        ['memory.engine.v1.boundary.YXNzaXN0YW50', '{"v":1}'],
      );
      final decision = await MemoryLegacyGuard.refreshDatabase(database);
      expect(decision.blockers, {MemoryLegacyGuardReason.v2ClearBoundary});
      expect(MemoryLegacyGuard.evaluated, isTrue);
      expect(MemoryLegacyGuard.blocksLegacyMemory, isTrue);
      expect(MemoryLegacyGuard.legacyMemoryAllowed, isFalse);
      expect(seen, [true]);

      MemoryLegacyGuard.removeListener(listener);
      await MemoryLegacyGuard.refreshDatabase(database);
      expect(seen, [true]);
    });
  });
}
