import 'package:flutter/foundation.dart' show visibleForTesting;

import '../models/backup_scope.dart';
import '../services/memory/memory_legacy_guard.dart';
import 'app_database.dart';
import 'backup_content_filter.dart';
import 'backup_portability.dart';
import 'business_data.dart';
import 'business_repository.dart';
import 'business_settings_merger.dart';
import 'business_settings_router.dart';

/// Clears the derived, device-local v2 memory scheduling hints of a live
/// database after a full memory-state replacement. Injectable so a test can
/// prove that a cleanup failure is reported and rolled back with the business
/// commit instead of leaving a half-success.
typedef MemoryRuntimeStateCleaner = Future<int> Function(AppDatabase database);

final class BusinessRestoreService {
  BusinessRestoreService(
    this._repository, {
    @visibleForTesting MemoryRuntimeStateCleaner? clearMemoryRuntimeState,
  }) : _clearMemoryRuntimeState =
           clearMemoryRuntimeState ?? BackupPortability.clearMemoryRuntimeState;

  final BusinessRepository _repository;
  final MemoryRuntimeStateCleaner _clearMemoryRuntimeState;

  Future<Map<String, Object>> exportSettings() async =>
      BusinessSettingsRouter.exportSnapshot(
        BackupPortability.portable(await _repository.readSnapshot()),
      );

  Future<void> overwrite(
    Map<String, Object?> imported, {
    BackupScope scope = const BackupScope(),
    bool preserveExplicitEmptyInstructionList = false,
    Map<String, Object?>? entityRowIds,
    bool assumePreV3EmbeddingMigrationWhenVersionMissing = false,
    bool memoryStateReplaced = false,
  }) async {
    final replacement = BackupPortability.portable(
      BusinessSettingsRouter.normalizeAndRoute(
        BackupContentFilter.select(_portablePreferences(imported), scope),
        preserveExplicitEmptyInstructionList:
            preserveExplicitEmptyInstructionList,
        entityRowIds: entityRowIds == null
            ? null
            : BackupContentFilter.select(entityRowIds, scope),
        assumePreV3EmbeddingMigrationWhenVersionMissing:
            assumePreV3EmbeddingMigrationWhenVersionMissing,
      ),
    );
    await _applySnapshotChange(
      (current) => BackupPortability.preserveDeviceState(
        BackupContentFilter.preserveUnselected(replacement, current, scope),
        current,
      ),
      memoryStateReplaced: memoryStateReplaced,
    );
  }

  Future<void> merge(
    Map<String, Object?> imported, {
    BackupScope scope = const BackupScope(),
    bool preserveExplicitEmptyInstructionList = false,
    Map<String, Object?>? entityRowIds,
    bool assumePreV3EmbeddingMigrationWhenVersionMissing = false,
    bool memoryStateReplaced = false,
  }) async {
    // Validate and normalize before opening the write transaction. The
    // transaction then merges those immutable imported rows with its current
    // snapshot, preserving both sides' database identities.
    final incoming = BackupPortability.portable(
      BusinessSettingsRouter.normalizeAndRoute(
        BackupContentFilter.select(_portablePreferences(imported), scope),
        preserveExplicitEmptyInstructionList:
            preserveExplicitEmptyInstructionList,
        entityRowIds: entityRowIds == null
            ? null
            : BackupContentFilter.select(entityRowIds, scope),
        assumePreV3EmbeddingMigrationWhenVersionMissing:
            assumePreV3EmbeddingMigrationWhenVersionMissing,
      ),
    );
    await _applySnapshotChange(
      (current) => BusinessSettingsMerger.mergeSnapshots(
        current,
        incoming,
        incomingKeys: BackupContentFilter.select(imported, scope).keys.toSet(),
      ),
      memoryStateReplaced: memoryStateReplaced,
    );
  }

  /// Applies one validated business snapshot change **and** the memory-runtime
  /// settlement it requires as a single durable step.
  ///
  /// The scheduling-hint cleanup of a full memory-state replace used to run
  /// after the business transaction had committed, so a cleanup failure was
  /// reported for a restore that had in fact already replaced the business
  /// data: the caller could only describe a half-success. Running it in the
  /// same transaction (drift nests the repository's transaction as a
  /// savepoint) makes the pair atomic — the restored business state and the
  /// cleared scheduling hints commit together, or neither does, and the
  /// failure surfaces to the caller with the database unchanged.
  ///
  /// A settings-only or partial restore passes [memoryStateReplaced] `false`:
  /// it never asks for the cleanup, and local parked correction targets and
  /// their recovery journals stay authoritative local state.
  ///
  /// Guard re-evaluation is fail-closed (a read error yields a blocked
  /// decision), so it runs after the commit against the post-restore database.
  Future<void> _applySnapshotChange(
    BusinessSnapshot Function(BusinessSnapshot current) transform, {
    required bool memoryStateReplaced,
  }) async {
    final database = _repository.database;
    await database.transaction(() async {
      await _repository.transformSnapshot(transform, writeReceipt: true);
      if (memoryStateReplaced) {
        // Only derived device-local scheduling hints are cleared; parked
        // correction targets, pending operation journals/receipts and durable
        // repair markers are preserved (see
        // `MemoryRuntimeKeys.deleteSchedulingVolatileStatement`).
        await _clearMemoryRuntimeState(database);
      }
    });
    await MemoryLegacyGuard.refreshDatabase(database);
  }

  static Map<String, Object?> _portablePreferences(
    Map<String, Object?> values,
  ) => BackupPortability.withoutMemoryRuntimeKeys({...values})
    ..removeWhere(
      (key, _) => BackupPortability.devicePreferenceKeys.contains(key),
    );
}
