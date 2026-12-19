import 'dart:convert';

import 'app_database.dart';
import '../models/backup_encryption_algorithm.dart';
import '../models/backup_scope.dart';
import 'backup_content_filter.dart';
import 'business_data.dart';
import 'business_repository.dart';
import 'chat_database_repository.dart' show ChatStorageMetaKeys;
import 'media_repository.dart';
import 'memory_runtime_keys.dart';

/// Thrown when a database that is about to become a backup, or that is being
/// staged as a restore payload, still carries **nonterminal** cross-store
/// manual correction state (a pending operation journal, a parked fact/claim
/// target, or a fact parked `pending`).
///
/// A backup taken in that window cannot be sanitized into a coherent backup:
/// the recovery journal is device-local and never travels, so stripping it
/// would leave the authoritative target parked — or, as before this guard,
/// delete it outright — and a later restore would silently forget the very
/// fact the user was correcting. The backup/restore therefore aborts.
///
/// The failure is content-free by construction: only a stable [reasonCode] and
/// row counts, never a key, id, operation id or any user text.
final class BackupCorrectionStateException implements Exception {
  const BackupCorrectionStateException({
    this.pendingOperations = 0,
    this.parkedFacts = 0,
    this.parkedClaims = 0,
  });

  /// Stable, content-free code for logs and diagnostics.
  static const reasonCode = 'backup_memory_correction_nonterminal';

  /// Rows under `memory_correction_op_v1.*` (a parked operation journal).
  final int pendingOperations;

  /// Facts carrying `pendingOperation` or left in the writer's parked
  /// `pending` status.
  final int parkedFacts;

  /// Claims carrying `pendingOperation`.
  final int parkedClaims;

  bool get isNonterminal =>
      pendingOperations > 0 || parkedFacts > 0 || parkedClaims > 0;

  @override
  String toString() =>
      'BackupCorrectionStateException($reasonCode, '
      'pendingOperations: $pendingOperations, parkedFacts: $parkedFacts, '
      'parkedClaims: $parkedClaims)';
}

/// Device state stays in SQLite at runtime, but must not travel in a backup.
final class BackupPortability {
  BackupPortability._();

  static const devicePreferenceKeys = {
    'backup_encryption_enabled_v1',
    BackupEncryptionAlgorithm.preferenceKey,
    'backup_auto_enabled_v1',
    'backup_auto_destination_v1',
    'backup_auto_last_destination_v1',
    'backup_auto_local_dir_v1',
    'backup_auto_local_bookmark_v1',
    'backup_auto_local_retention_v1',
    'backup_password_forget_pending_v1',
    'backup_password_remember_manual_v1',
    'backup_password_verifier_v1',
    'backup_install_id_v1',
    'backup_outstanding_partial_v1',
    'backup_reminder_last_backup_at_v1',
    'desktop_scheduled_tasks_v1',
    'scheduled_task_results_v1',
    'environment_state_v1',
    'environment_disk_usage_v1',
    'environment_rootfs_selection_v1',
    'environment_proot_options_v1',
    'environment_native_shell_path_v1',
  };

  static bool _isLinked(BusinessEntityValue row) =>
      (jsonDecode(row.payload) as Map)['kind'] == 'linked';

  /// V2 memory scheduling, run tokens and unconfirmed drafts never travel.
  ///
  /// The writer keeps them in `chat_storage_meta_rows`, but a foreign payload
  /// (older build, hand-edited export, third-party importer) can still present
  /// them as setting keys; routing would otherwise park them in
  /// `preference_rows` where nothing reads or cleans them.
  static bool isMemoryRuntimeKey(String key) =>
      MemoryRuntimeKeys.isVolatile(key);

  static Map<String, T> withoutMemoryRuntimeKeys<T>(Map<String, T> values) => {
    for (final entry in values.entries)
      if (!isMemoryRuntimeKey(entry.key)) entry.key: entry.value,
  };

  static BusinessSnapshot portable(BusinessSnapshot source) {
    final workspaces = source.entities[BusinessEntityKind.workspace]!;
    final linkedIds = {for (final row in workspaces.where(_isLinked)) row.id};
    final entities = {...source.entities};
    entities[BusinessEntityKind.workspace] = [
      for (final row in workspaces)
        if (!_isLinked(row))
          row.copyWith(
            payload: jsonEncode(
              Map<String, dynamic>.from(jsonDecode(row.payload) as Map)
                ..remove('hostPath')
                ..remove('lastUsedAt'),
            ),
          ),
    ];
    entities[BusinessEntityKind.assistant] = [
      for (final row in source.entities[BusinessEntityKind.assistant]!)
        _withoutLinkedDefault(row, linkedIds),
    ];
    return BusinessSnapshot(
      entities: entities,
      preferences: withoutMemoryRuntimeKeys({...source.preferences})
        ..removeWhere((key, _) => devicePreferenceKeys.contains(key)),
    );
  }

  static BusinessEntityValue _withoutLinkedDefault(
    BusinessEntityValue row,
    Set<String> linkedIds,
  ) {
    final payload = Map<String, dynamic>.from(jsonDecode(row.payload) as Map);
    if (!linkedIds.contains(payload['defaultWorkspaceId'])) return row;
    payload.remove('defaultWorkspaceId');
    return row.copyWith(payload: jsonEncode(payload));
  }

  /// Preserve the target's environment and linked folders during overwrite.
  static BusinessSnapshot preserveDeviceState(
    BusinessSnapshot incoming,
    BusinessSnapshot local,
  ) {
    final linked = local.entities[BusinessEntityKind.workspace]!
        .where(_isLinked)
        .toList();
    final linkedIds = {for (final row in linked) row.id};
    return BusinessSnapshot(
      entities: {
        ...incoming.entities,
        BusinessEntityKind.workspace: [
          ...linked,
          for (final row in incoming.entities[BusinessEntityKind.workspace]!)
            if (!linkedIds.contains(row.id)) row,
        ],
      },
      preferences: {
        ...incoming.preferences,
        for (final key in devicePreferenceKeys)
          if (local.preferences.containsKey(key)) key: local.preferences[key]!,
      },
    );
  }

  /// Drops device-local v2 memory **scheduling** state from a **live**
  /// database after a full memory-state merge/import finished (§12.5: a
  /// restore must not restart a full-history or paid background pass on its
  /// own).
  ///
  /// `claimdirty.*` marks "claims need a consolidation", `claimretry.*` holds a
  /// backoff deadline, and `generation.*` an automatic-learning generation —
  /// all three can start background model calls. They are derived hints: the
  /// next real fact change marks them again, so clearing loses no user data.
  ///
  /// Parked facts/claims, their cross-store correction journals/done receipts
  /// and durable cancellation receipts are pending operation state, not
  /// scheduling hints, and are deliberately preserved here. Backup payload
  /// sanitization strips volatile rows on the disposable copy instead. Never
  /// call this for a settings-only or partial restore.
  static Future<int> clearMemoryRuntimeState(AppDatabase database) => database
      .customUpdate(MemoryRuntimeKeys.deleteSchedulingVolatileStatement);

  /// Parked facts/claims are **not** stripped from a backup copy any more. The
  /// only coherent states a snapshot can be reduced to are:
  ///
  /// * **terminal** — no pending operation journal, no parked target: the
  ///   backup keeps the user's authoritative facts (including corrected /
  ///   deleted / forgotten tombstones and their `lastCorrectionOperation`
  ///   markers), the durable correction markers (`memory.engine.v1.corrected.*`,
  ///   `memory.engine.v1.claimcorrected.*`, `memory_correction_cancel_v1.*`)
  ///   and the exclusion of device-local scheduling state, exactly as
  ///   [MemoryRuntimeKeys.durablePrefixes] describes;
  /// * **in-flight** — a cross-store manual correction is parked, which
  ///   [sanitizeDatabase] refuses through this guard.
  ///
  /// Refuses a database that still carries **nonterminal** cross-store
  /// correction state, i.e. records that only exist while a manual correction
  /// operation is parked/in-flight:
  ///
  /// * a pending operation journal (`memory_correction_op_v1.*`). Its body
  ///   holds the pre-correction target and the pending replacement; it is
  ///   device-local and never travels in a backup, so a target parked under
  ///   it can never be resolved after a restore;
  /// * a parked fact (`memory.writer.v1.fact.*` carrying `pendingOperation`)
  ///   or a fact left in the writer's parked `pending` status — hidden from
  ///   every read, so a restored copy would hold a fact the user can neither
  ///   see nor resolve;
  /// * a parked claim (`memory.engine.v1.claim.*` carrying `pendingOperation`).
  ///
  /// A snapshot with any of these has no coherent terminal form to strip down
  /// to, so the caller fails instead of dropping the authoritative target.
  /// Rows whose value is not valid JSON are left alone (nothing is deleted
  /// for them, so nothing is lost) and are handled by the merge quarantine.
  static Future<void> _rejectNonterminalCorrectionState(
    AppDatabase database,
  ) async {
    final row = await database
        .customSelect(
          "SELECT "
          "(SELECT count(*) FROM chat_storage_meta_rows WHERE "
          "key GLOB '${MemoryRuntimeKeys.correctionOperation}*') "
          'AS pending_operations, '
          "(SELECT count(*) FROM chat_storage_meta_rows WHERE "
          "key GLOB '${MemoryRuntimeKeys.facts}*' AND json_valid(value) AND "
          "(json_extract(value,'\$.pendingOperation') IS NOT NULL OR "
          "json_extract(value,'\$.status') = 'pending')) AS parked_facts, "
          "(SELECT count(*) FROM chat_storage_meta_rows WHERE "
          "key GLOB '${MemoryRuntimeKeys.claims}*' AND json_valid(value) AND "
          "json_extract(value,'\$.pendingOperation') IS NOT NULL) "
          'AS parked_claims',
        )
        .getSingle();
    final pendingOperations = row.read<int>('pending_operations');
    final parkedFacts = row.read<int>('parked_facts');
    final parkedClaims = row.read<int>('parked_claims');
    if (pendingOperations == 0 && parkedFacts == 0 && parkedClaims == 0) {
      return;
    }
    throw BackupCorrectionStateException(
      pendingOperations: pendingOperations,
      parkedFacts: parkedFacts,
      parkedClaims: parkedClaims,
    );
  }

  /// Only call on a temporary database, never the live database. This also
  /// handles old backups whose raw SQLite payload still has device-only rows.
  ///
  /// Throws [BackupCorrectionStateException] when the copy still holds
  /// nonterminal cross-store correction state; callers (backup creation,
  /// restore staging, chat merge) must let that failure surface rather than
  /// continue with a backup that lost an authoritative target.
  static Future<void> sanitizeDatabase(
    AppDatabase database, {
    BackupScope scope = const BackupScope(),
  }) async {
    // Fail closed *before* touching anything. Stripping a backup that was
    // taken while a manual correction was parked would either orphan the
    // target (its recovery journal is device-local and never travels) or,
    // as the earlier implementation did, delete the authoritative target
    // outright, so a later restore silently forgot what the correction was
    // about to change. Nothing is deleted when this throws: the caller sees a
    // typed, content-free failure and aborts instead of publishing a backup
    // or restoring an inconsistent one.
    await _rejectNonterminalCorrectionState(database);
    // Erase removed payloads from SQLite cells as well as its logical rows.
    await database.customStatement('PRAGMA secure_delete = ON;');
    await database.transaction(() async {
      await database.customStatement(
        'DELETE FROM chat_storage_meta_rows WHERE key IN (?,?)',
        [
          ChatStorageMetaKeys.pendingImageRemoval,
          ChatStorageMetaKeys.pendingImageCopies,
        ],
      );
      // v2 memory runtime state must not travel in a backup or be restored:
      // task rows carry run tokens and pending windows; rebuild drafts, review
      // candidates and dirty/retry/generation markers are device-local
      // scheduling state that would also re-arm a paid consolidation after a
      // restore. The device-local `memory_correction_op_v1.*` journal and
      // `memory_correction_done_v1.*` receipts are stripped here too — the
      // guard above already proved no parked target depends on a journal, so
      // this can no longer orphan (or delete) the user's authoritative
      // fact/claim. User facts, claims, tombstones with their
      // `lastCorrectionOperation` markers, exclusions, `corrected.*` /
      // `claimcorrected.*` markers, removed activities, clear boundaries and
      // `memory_correction_cancel_v1.*` receipts are durable user-managed
      // truth and are deliberately kept (MemoryRuntimeKeys.durablePrefixes).
      await database.customStatement(MemoryRuntimeKeys.deleteVolatileStatement);
      if (!scope.includes(BackupCategory.creations)) {
        await MediaRepository(database).clear();
      } else {
        await MediaRepository(database).markInterrupted();
      }
      await BusinessRepository(database).transformSnapshot(
        (snapshot) =>
            portable(BackupContentFilter.selectSnapshot(snapshot, scope)),
      );
      await database.customStatement(
        "DELETE FROM extension_entity_rows WHERE kind IN ('externalMounts', 'composerDraft', 'composerNewEntry', 'composerShareReceipt', 'composerPrivateFile');",
      );
      // Chat history remains readable, but imported chats cannot inherit a
      // directory grant or silently authorize shell execution on this device.
      await database.customStatement('''
        UPDATE conversation_rows SET extras_json = CASE
          WHEN json_extract(extras_json, '\$."workspace.id"') IS NOT NULL
            AND NOT EXISTS (
              SELECT 1 FROM extension_entity_rows
              WHERE kind = 'workspace'
                AND id = json_extract(extras_json, '\$."workspace.id"')
            )
          THEN json_remove(extras_json, '\$."workspace.id"',
            '\$."workspace.cwd"', '\$."workspace.tools_used"',
            '\$."workspace.allowAll"', '\$."tools.permission_mode"')
          ELSE json_remove(extras_json, '\$."workspace.allowAll"', '\$."tools.permission_mode"')
        END
        WHERE json_valid(extras_json)
          AND (json_type(extras_json, '\$."workspace.id"') IS NOT NULL
            OR json_type(extras_json, '\$."workspace.allowAll"') IS NOT NULL
            OR json_type(extras_json, '\$."tools.permission_mode"') IS NOT NULL);
      ''');
    });
  }
}
