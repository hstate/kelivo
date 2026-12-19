import 'dart:convert';

import '../../database/app_database.dart';
import '../../database/chat_database_repository.dart';
import '../../database/memory_runtime_keys.dart';

/// Why the pre-v2 ("legacy") memory executor may not run on this device.
///
/// The legacy path injects `assistant_memories_v1` / `memory_entries_v1` and
/// writes through the old tools. It understands none of the v2 semantics, so
/// once local storage holds v2 facts, claims, exclusions, corrections or a
/// cleared-learning boundary it would resurrect forgotten text or contradict a
/// user correction. §12.6 / T20: do not enable the unsafe old path; chat stays
/// available without memory and no stored data is deleted.
enum MemoryLegacyGuardReason {
  v2Facts,
  v2Claims,
  v2ClaimCorrections,
  v2Exclusions,
  v2Corrections,
  v2ClearBoundary,
  v2RemovedActivity,
  unknownMemoryRecord,
  storageUnreadable,
}

extension MemoryLegacyGuardReasonText on MemoryLegacyGuardReason {
  /// Stable code for logs, tests and diagnostics (never model-facing text).
  String get code => switch (this) {
    MemoryLegacyGuardReason.v2Facts => 'v2_facts',
    MemoryLegacyGuardReason.v2Claims => 'v2_claims',
    MemoryLegacyGuardReason.v2ClaimCorrections => 'v2_claim_corrections',
    MemoryLegacyGuardReason.v2Exclusions => 'v2_exclusions',
    MemoryLegacyGuardReason.v2Corrections => 'v2_corrections',
    MemoryLegacyGuardReason.v2ClearBoundary => 'v2_clear_boundary',
    MemoryLegacyGuardReason.v2RemovedActivity => 'v2_removed_activity',
    MemoryLegacyGuardReason.unknownMemoryRecord => 'unknown_memory_record',
    MemoryLegacyGuardReason.storageUnreadable => 'storage_unreadable',
  };
}

/// Result of reading the local v2 record namespaces once.
///
/// `volatileNamespaces` are device-local scheduling rows (tasks, drafts,
/// retry backoff, dirty/generation markers, review candidates). They never
/// block chat by themselves: a half-finished writer window is not user truth.
/// They are reported so a caller can clean them or explain the state.
final class MemoryLegacyGuardDecision {
  const MemoryLegacyGuardDecision._({
    required this.blockers,
    required this.volatileNamespaces,
  });

  const MemoryLegacyGuardDecision.allowed()
    : blockers = const <MemoryLegacyGuardReason>{},
      volatileNamespaces = const <String>{};

  final Set<MemoryLegacyGuardReason> blockers;
  final Set<String> volatileNamespaces;

  /// The legacy executor must stay off. Chat still works without memory.
  bool get blocksLegacyMemory => blockers.isNotEmpty;

  bool get legacyMemoryAllowed => blockers.isEmpty;

  /// Legacy injection of old memory entries into a request.
  bool get legacyInjectionAllowed => blockers.isEmpty;

  /// Legacy memory tools (`create_memory` / `edit_memory` / `delete_memory`).
  bool get legacyToolsAllowed => blockers.isEmpty;

  /// Old automatic organize / Smart Add writes.
  bool get legacyWritesAllowed => blockers.isEmpty;

  /// Overall memory answer for the send path while the fallback guard holds:
  /// nothing is injected and nothing is written, so the reply is a plain
  /// no-memory chat.
  bool get memoryInjectionAllowed => blockers.isEmpty;
  bool get memoryWritesAllowed => blockers.isEmpty;

  List<String> get blockerCodes =>
      blockers.map((reason) => reason.code).toList(growable: false)..sort();

  @override
  String toString() =>
      'MemoryLegacyGuardDecision(blockers: ${blockerCodes.join(',')}, '
      'volatile: ${volatileNamespaces.length})';
}

/// Pure rules plus one process-wide gate for the v2 → legacy fallback (T20).
///
/// [evaluate] is a pure function over storage keys, so every caller can make
/// the same decision from whatever handle it already has. The gate
/// ([install] / [refresh]) caches one decision for synchronous call sites such
/// as `legacyMemoryMode`; a process that never installs a decision keeps the
/// historical behaviour (allowed).
abstract final class MemoryLegacyGuard {
  MemoryLegacyGuard._();

  static MemoryLegacyGuardDecision _current =
      const MemoryLegacyGuardDecision.allowed();
  static final List<void Function(MemoryLegacyGuardDecision)> _listeners =
      <void Function(MemoryLegacyGuardDecision)>[];

  static MemoryLegacyGuardDecision get current => _current;

  /// True only after [install] or a successful [refresh].
  static bool get evaluated => _evaluated;
  static bool _evaluated = false;

  static bool get legacyMemoryAllowed => _current.legacyMemoryAllowed;
  static bool get blocksLegacyMemory => _current.blocksLegacyMemory;

  /// Pure rule: read every v2 storage key once and decide.
  static MemoryLegacyGuardDecision evaluate(Iterable<String> storageKeys) =>
      _evaluate(storageKeys, corrupted: false);

  static MemoryLegacyGuardDecision _evaluate(
    Iterable<String> storageKeys, {
    required bool corrupted,
  }) {
    final blockers = <MemoryLegacyGuardReason>{};
    final volatile = <String>{};
    for (final key in storageKeys) {
      if (!MemoryRuntimeKeys.isMemoryRecordKey(key)) continue;
      final volatileNamespace = MemoryRuntimeKeys.volatileNamespace(key);
      if (volatileNamespace != null) {
        volatile.add(volatileNamespace);
        continue;
      }
      final durableNamespace = MemoryRuntimeKeys.durableNamespace(key);
      if (durableNamespace == null) {
        // A newer or unknown v2 namespace: fail closed instead of guessing.
        blockers.add(MemoryLegacyGuardReason.unknownMemoryRecord);
        continue;
      }
      final reason = _reasonFor(durableNamespace);
      if (reason != null) blockers.add(reason);
    }
    if (corrupted) {
      // Unparseable or unversioned durable state is not proof that the legacy
      // executor is safe: fail closed like an unknown v2 record.
      blockers.add(MemoryLegacyGuardReason.unknownMemoryRecord);
    }
    if (blockers.isEmpty && volatile.isEmpty) {
      return const MemoryLegacyGuardDecision.allowed();
    }
    return MemoryLegacyGuardDecision._(
      blockers: Set<MemoryLegacyGuardReason>.unmodifiable(blockers),
      volatileNamespaces: Set<String>.unmodifiable(volatile),
    );
  }

  static bool _validDurableValue(Object? raw) {
    if (raw is! String) return false;
    try {
      final decoded = jsonDecode(raw);
      return decoded is Map && decoded['v'] == 1;
    } catch (_) {
      return false;
    }
  }

  static MemoryLegacyGuardReason? _reasonFor(
    String durablePrefix,
  ) => switch (durablePrefix) {
    MemoryRuntimeKeys.facts => MemoryLegacyGuardReason.v2Facts,
    MemoryRuntimeKeys.claims => MemoryLegacyGuardReason.v2Claims,
    MemoryRuntimeKeys.claimCorrections =>
      MemoryLegacyGuardReason.v2ClaimCorrections,
    MemoryRuntimeKeys.exclusions => MemoryLegacyGuardReason.v2Exclusions,
    MemoryRuntimeKeys.corrections => MemoryLegacyGuardReason.v2Corrections,
    MemoryRuntimeKeys.clearBoundary => MemoryLegacyGuardReason.v2ClearBoundary,
    MemoryRuntimeKeys.removedActivity =>
      MemoryLegacyGuardReason.v2RemovedActivity,
    MemoryRuntimeKeys.correctionCancel => MemoryLegacyGuardReason.v2Exclusions,
    _ => null,
  };

  /// Reads the local storage keys through a caller-supplied reader.
  ///
  /// A reader that throws, or a database without `chat_storage_meta_rows`,
  /// blocks the legacy path: memory that cannot be checked must not inject.
  static Future<MemoryLegacyGuardDecision> evaluateFrom(
    Future<Iterable<String>> Function() readKeys,
  ) async {
    try {
      return evaluate(await readKeys());
    } catch (_) {
      return const MemoryLegacyGuardDecision._(
        blockers: <MemoryLegacyGuardReason>{
          MemoryLegacyGuardReason.storageUnreadable,
        },
        volatileNamespaces: <String>{},
      );
    }
  }

  static Future<MemoryLegacyGuardDecision> evaluateDatabase(
    AppDatabase database,
  ) async {
    try {
      final rows = await database
          .customSelect('SELECT key, value FROM chat_storage_meta_rows;')
          .get();
      final keys = <String>[];
      var corruptedDurable = false;
      for (final row in rows) {
        final key = row.read<String>('key');
        keys.add(key);
        if (!MemoryRuntimeKeys.isMemoryRecordKey(key) ||
            MemoryRuntimeKeys.isVolatile(key) ||
            MemoryRuntimeKeys.isUnknownMemoryRecord(key)) {
          continue;
        }
        if (!_validDurableValue(row.data['value'])) {
          corruptedDurable = true;
        }
      }
      return _evaluate(keys, corrupted: corruptedDurable);
    } catch (_) {
      return const MemoryLegacyGuardDecision._(
        blockers: <MemoryLegacyGuardReason>{
          MemoryLegacyGuardReason.storageUnreadable,
        },
        volatileNamespaces: <String>{},
      );
    }
  }

  static Future<MemoryLegacyGuardDecision> evaluateRepository(
    ChatDatabaseRepository repository,
  ) => evaluateFrom(repository.memoryStorageKeys);

  /// Startup hook: call once after the chat database is open.
  static Future<MemoryLegacyGuardDecision> refreshDatabase(
    AppDatabase database,
  ) async {
    final decision = await evaluateDatabase(database);
    install(decision);
    return decision;
  }

  static Future<MemoryLegacyGuardDecision> refreshRepository(
    ChatDatabaseRepository repository,
  ) async {
    final decision = await evaluateRepository(repository);
    install(decision);
    return decision;
  }

  /// Fail-closed in-process notification: as soon as this process writes a
  /// durable v2 record, the old executor is blocked without waiting for a
  /// restart/refresh. Never clears blockers (a later refresh may recompute).
  static void noteDurableRecordKey(String key) {
    if (!MemoryRuntimeKeys.isMemoryRecordKey(key) ||
        MemoryRuntimeKeys.isVolatile(key)) {
      return;
    }
    final added = evaluate([key]).blockers;
    if (added.isEmpty || added.every(_current.blockers.contains)) return;
    install(
      MemoryLegacyGuardDecision._(
        blockers: Set<MemoryLegacyGuardReason>.unmodifiable({
          ..._current.blockers,
          ...added,
        }),
        volatileNamespaces: _current.volatileNamespaces,
      ),
    );
  }

  static void install(MemoryLegacyGuardDecision decision) {
    _evaluated = true;
    _current = decision;
    for (final listener in List.of(_listeners)) {
      listener(decision);
    }
  }

  static void addListener(void Function(MemoryLegacyGuardDecision) listener) {
    if (_listeners.contains(listener)) return;
    _listeners.add(listener);
  }

  static void removeListener(
    void Function(MemoryLegacyGuardDecision) listener,
  ) {
    _listeners.remove(listener);
  }

  /// Test-only reset. Never call from production code.
  static void reset() {
    _current = const MemoryLegacyGuardDecision.allowed();
    _evaluated = false;
    _listeners.clear();
  }
}
