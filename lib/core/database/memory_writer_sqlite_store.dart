import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart';
import 'package:uuid/uuid.dart';

import '../models/memory_entry.dart';
import '../services/memory/legacy_memory_progress.dart';
import '../services/memory/memory_cognition.dart';
import '../services/memory/memory_conflict_detector.dart';
import '../services/memory/memory_engine_models.dart';
import '../services/memory/memory_engine_policy.dart';
import '../services/memory/memory_legacy_guard.dart';
import '../services/memory/memory_relevance.dart';
import '../services/memory/memory_writer_response.dart';
import '../services/memory/memory_writer_window.dart';
import '../services/memory/memory_writer_worker.dart';
import 'app_database.dart';
import 'message_timeline_index.dart';

typedef _SourceRow = ({String id, String stamp, String? text, bool oversized});
typedef _ClaimScanResult = ({
  List<MemoryEngineClaim> items,
  int denied,
  int unknown,
  int scanned,
  int rowsRead,
  int pages,
  bool truncated,
  String? nextCursor,
});
typedef _ClaimFactCheck = ({int revision, MemoryClaimEvidence evidence});

/// R2 isolation: versioned records in the existing local metadata table.
/// No legacy cache, backup-merge path, or production recall reads these keys.
/// Text is held only for candidates, not in task checkpoints or receipts.
final class MemoryWriterSqliteStore implements WriterTasks {
  MemoryWriterSqliteStore(this._db);

  final AppDatabase _db;
  static const _prefix = 'memory.writer.v1.';
  static const _tasks = '${_prefix}task.';
  static const _facts = '${_prefix}fact.';
  static const _enginePrefix = 'memory.engine.v1.';
  static const _excluded = '${_enginePrefix}exclude.';
  static const _removedActivity = '${_enginePrefix}activity.';
  static const _corrections = '${_enginePrefix}corrected.';
  static const _claims = '${_enginePrefix}claim.';
  static const _claimDirty = '${_enginePrefix}claimdirty.';
  static const _claimCorrected = '${_enginePrefix}claimcorrected.';
  static const _claimDraft = '${_enginePrefix}claimdraft.';
  static const _claimRebuild = '${_enginePrefix}claimrebuild.';
  static const _review = '${_enginePrefix}review.';
  static const _clearBoundary = '${_enginePrefix}boundary.';
  static const _learningGeneration = '${_enginePrefix}generation.';
  static const _scopeAuth = '${_enginePrefix}scopeauth.';

  /// Pre-isolation single global scope authorization key. Only ever read as a
  /// conservative floor: this build writes one key per assistant instead, so a
  /// clear/revoke of one assistant can no longer invalidate another's queue.
  static const _scopeAuthLegacy = '${_scopeAuth}v1';

  static const _correctionOperationPrefix = 'memory_correction_op_v1.';
  static const _correctionDonePrefix = 'memory_correction_done_v1.';
  static const _correctionCancelPrefix = 'memory_correction_cancel_v1.';
  static const _reviewResolvePrefix = 'memory_review_resolve_v1.';
  static const _uuid = Uuid();

  /// In-process mutation epoch for the R5 selection cache. Cross-process or
  /// external edits are caught by dependency revalidation instead.
  int _mutationEpoch = 0;
  int get mutationEpoch => _mutationEpoch;

  void _bumpEpoch() => _mutationEpoch++;

  String _key(String id) => base64Url.encode(utf8.encode(id));
  String _taskKey(String stream) => '$_tasks${_key(stream)}';

  /// Per-assistant scope authorization key. [_key] always produces a
  /// base64url body whose length is a multiple of four (padded with `=` when
  /// the input is short), so it can never collide with the two-character
  /// legacy suffix `v1` of [_scopeAuthLegacy].
  String _scopeAuthKey(String assistantId) => '$_scopeAuth${_key(assistantId)}';

  String _digest(Object? input) =>
      sha256.convert(utf8.encode(jsonEncode(input))).toString();

  Future<Map<String, dynamic>?> _get(String key) async {
    final row = await _db
        .customSelect(
          'SELECT value FROM chat_storage_meta_rows WHERE key = ?',
          variables: [Variable<String>(key)],
        )
        .getSingleOrNull();
    return row == null
        ? null
        : jsonDecode(row.read<String>('value')) as Map<String, dynamic>;
  }

  /// Durable, monotonically increasing scope authorization version of ONE
  /// assistant. In-memory permission epochs restart at zero with the process,
  /// so a pending task created before a toggle/revoke could otherwise revive
  /// after an app restart. Every task records its assistant's version when
  /// created and must still match that same assistant's version when claimed,
  /// prepared and committed. Revocation and permission changes advance it in
  /// the same transaction (or before the change is observable) so old permits
  /// fail closed forever.
  ///
  /// The version is stored per assistant (`…scopeauth.<key(assistantId)>`) so
  /// clearing, revoking or re-scoping assistant A never invalidates assistant
  /// B's pending work. A legacy global `…scopeauth.v1` written by an older
  /// build is read as a conservative floor: it predates isolation, so it still
  /// invalidates older permits of every assistant, but it is never written
  /// here and therefore cannot cause cross-assistant invalidation again.
  Future<int> _currentScopeAuthorization(String assistantId) async {
    if (assistantId.isEmpty) return _readLegacyScopeAuthorization();
    final scoped = await _get(_scopeAuthKey(assistantId));
    final scopedVersion = scoped?['version'];
    var version = scopedVersion is int ? scopedVersion : 0;
    final legacy = await _readLegacyScopeAuthorization();
    if (legacy > version) version = legacy;
    return version;
  }

  Future<int> _readLegacyScopeAuthorization() async {
    final value = await _get(_scopeAuthLegacy);
    final version = value?['version'];
    return version is int ? version : 0;
  }

  Future<int> scopeAuthorizationVersion(String assistantId) =>
      _currentScopeAuthorization(assistantId);

  /// Writes the next durable scope authorization version for [assistantId]
  /// inside the caller's transaction. It touches no other assistant's key, so
  /// clearing or revoking one assistant cannot invalidate another's queue.
  Future<int> _bumpScopeAuthorizationTx(
    String assistantId, {
    required String reason,
    required int atMs,
  }) async {
    if (assistantId.isEmpty) return 0;
    final next = (await _currentScopeAuthorization(assistantId)) + 1;
    await _put(_scopeAuthKey(assistantId), {
      'v': 1,
      'assistant': assistantId,
      'version': next,
      'reason': reason,
      'at': atMs,
    });
    _bumpEpoch();
    return next;
  }

  Future<int> bumpScopeAuthorizationVersion({
    required String assistantId,
    String? reason,
  }) => _db.transaction(
    () => _bumpScopeAuthorizationTx(
      assistantId,
      reason: reason ?? 'permission_changed',
      atMs: DateTime.now().toUtc().millisecondsSinceEpoch,
    ),
  );

  Future<int> _currentLearningGeneration(String assistant) async {
    final value = await _get('$_learningGeneration${_key(assistant)}');
    final generation = value?['generation'];
    return generation is int ? generation : 0;
  }

  Future<void> _put(String key, Map<String, Object?> value) async {
    await _db.customStatement(
      'INSERT INTO chat_storage_meta_rows(key,value) VALUES(?,?) '
      'ON CONFLICT(key) DO UPDATE SET value=excluded.value',
      [key, jsonEncode(value)],
    );
    MemoryLegacyGuard.noteDurableRecordKey(key);
  }

  Future<bool> _owned(String stream, [String? assistant]) async {
    final row = await _db
        .customSelect(
          assistant == null
              ? 'SELECT 1 FROM conversation_rows WHERE id=?'
              : 'SELECT 1 FROM conversation_rows WHERE id=? '
                    'AND (assistant_id=? OR assistant_id IS NULL)',
          variables: [
            Variable<String>(stream),
            if (assistant != null) Variable<String>(assistant),
          ],
        )
        .getSingleOrNull();
    return row != null;
  }

  Future<int?> _positionOf(String stream, String id) async {
    final row = await _db
        .customSelect(
          'SELECT (SELECT count(*) FROM message_rows p WHERE p.conversation_id=m.conversation_id '
          'AND p.message_order<m.message_order) AS position FROM message_rows m '
          'WHERE m.conversation_id=? AND m.id=?',
          variables: [Variable<String>(stream), Variable<String>(id)],
        )
        .getSingleOrNull();
    return row?.read<int>('position');
  }

  // ── §12 legacy progress freeze gate ────────────────────────────────────

  static const _maxLegacyReconcileAssistants = 512;

  /// Raw read of the per-assistant learning-state row without throwing on
  /// malformed JSON (unlike [_get]). The §12 freeze marker lives inside this
  /// existing `memory.engine.v1.generation.<assistant>` row: that namespace is
  /// already registered as device-local volatile state, so the marker is
  /// removed by backup/restore/merge like other scheduling state and is
  /// re-derived from the restored legacy tables on the next start.
  Future<({Map<String, dynamic>? value, bool malformed})> _readLearningRow(
    String assistantId,
  ) async {
    final key = '$_learningGeneration${_key(assistantId)}';
    try {
      final row = await _db
          .customSelect(
            'SELECT value FROM chat_storage_meta_rows WHERE key = ?',
            variables: [Variable<String>(key)],
          )
          .getSingleOrNull();
      if (row == null) return (value: null, malformed: false);
      final decoded = jsonDecode(row.read<String>('value'));
      if (decoded is! Map) return (value: null, malformed: true);
      return (value: decoded.cast<String, dynamic>(), malformed: false);
    } catch (_) {
      return (value: null, malformed: true);
    }
  }

  /// Decodes the learning generation and the §12 legacy gate. Unreadable or
  /// unknown-version rows fail closed as frozen.
  Future<({int generation, LegacyMemoryGate gate})> _readLearningState(
    String assistantId,
  ) async {
    final raw = await _readLearningRow(assistantId);
    if (raw.malformed) {
      return (
        generation: 0,
        gate: const LegacyMemoryGate.frozen(
          reasonCode: 'legacy_state_unreadable',
        ),
      );
    }
    final value = raw.value;
    if (value == null) {
      return (generation: 0, gate: const LegacyMemoryGate.clear());
    }
    final version = value['v'];
    if (version != null && version != 1) {
      return (
        generation: 0,
        gate: const LegacyMemoryGate.frozen(
          reasonCode: 'invalid_legacy_marker',
        ),
      );
    }
    final generation = value['generation'];
    return (
      generation: generation is int && generation >= 0 ? generation : 0,
      gate: decodeLegacyMemoryGate(value['legacyFreeze']),
    );
  }

  /// Conservative durable evidence of old automatic learning for one
  /// assistant. Malformed progress values and non-manual/unreadable memory
  /// payloads count as evidence (fail closed). Old progress columns and old
  /// memory entries are never modified or deleted here.
  Future<LegacyMemoryEvidence> _readLegacyEvidence(String assistantId) async {
    final conversationRows = await _db
        .customSelect(
          r'''
SELECT
  COALESCE(SUM(CASE WHEN EXISTS (
    SELECT 1 FROM message_rows m WHERE m.conversation_id = c.id
  ) THEN 1 ELSE 0 END), 0) AS with_messages,
  COALESCE(SUM(CASE WHEN
    typeof(c.last_memory_extracted_order) <> 'integer'
    OR c.last_memory_extracted_order >= 0
    OR c.last_memory_extracted_order < -1
  THEN 1 ELSE 0 END), 0) AS progress
FROM conversation_rows c
WHERE c.assistant_id = ? OR c.assistant_id IS NULL
''',
          variables: [Variable<String>(assistantId)],
        )
        .getSingle();
    final memoryRows = await _db
        .customSelect(
          r'''
SELECT
  COALESCE(SUM(CASE WHEN e.scope = 'assistant' AND e.assistant_id = ? THEN 1 ELSE 0 END), 0) AS own_auto,
  COALESCE(SUM(CASE WHEN e.scope = 'global' THEN 1 ELSE 0 END), 0) AS global_auto
FROM memory_entry_rows e
WHERE ((e.scope = 'assistant' AND e.assistant_id = ?) OR e.scope = 'global')
  AND CASE
    WHEN json_valid(e.payload) = 0 THEN 1
    WHEN COALESCE(json_extract(e.payload, '$.source'), '') = 'manual' THEN 0
    ELSE 1
  END = 1
''',
          variables: [
            Variable<String>(assistantId),
            Variable<String>(assistantId),
          ],
        )
        .getSingle();
    return LegacyMemoryEvidence(
      conversationsWithMessages: conversationRows.read<int>('with_messages'),
      legacyProgressConversations: conversationRows.read<int>('progress'),
      assistantAutoMemories: memoryRows.read<int>('own_auto'),
      globalAutoMemories: memoryRows.read<int>('global_auto'),
    );
  }

  /// Revokes every task of one assistant inside the caller's transaction and
  /// drops its run token, so neither a queued nor an in-memory worker can
  /// claim, prepare or commit it. The task rows are kept as `revoked` rather
  /// than deleted; no chat message or saved memory is touched.
  Future<int> _revokeTasksForAssistantTx(
    String assistantId, {
    required String reason,
    required int nowMs,
  }) async {
    if (assistantId.isEmpty) return 0;
    final rows = await _db
        .customSelect(
          'SELECT key,value FROM chat_storage_meta_rows WHERE key GLOB ? '
          "AND json_valid(value)=1 AND json_extract(value,'\$.assistant')=?",
          variables: [
            Variable<String>('$_tasks*'),
            Variable<String>(assistantId),
          ],
        )
        .get();
    var changed = 0;
    for (final row in rows) {
      try {
        final value = jsonDecode(row.read<String>('value'));
        if (value is! Map) continue;
        if (value['state'] == 'revoked') continue;
        await _put(row.read<String>('key'), {
          ...value.cast<String, dynamic>(),
          'state': 'revoked',
          'run': null,
          'reason': reason,
          'revokedAt': nowMs,
        });
        changed++;
      } catch (_) {
        // Malformed tasks are never claimed and cannot leak a run token.
      }
    }
    if (changed > 0) _bumpEpoch();
    return changed;
  }

  Future<void> _writeLegacyGateTx({
    required String assistantId,
    required LegacyMemoryGate gate,
    required int nowMs,
    required int generation,
    LegacyMemoryEvidence? evidence,
  }) async {
    final key = '$_learningGeneration${_key(assistantId)}';
    final marker = switch (gate.state) {
      LegacyMemoryGateState.clear => null,
      LegacyMemoryGateState.frozen => encodeFrozenLegacyGate(
        reasonCode: gate.reason,
        atMs: gate.frozenAtMs ?? nowMs,
        evidence: evidence,
      ),
      LegacyMemoryGateState.futureOnly => encodeFutureOnlyLegacyGate(
        atMs: gate.confirmedAtMs ?? nowMs,
        boundaryRowId: gate.boundaryRowId ?? -1,
        reason: gate.reason,
        frozenAtMs: gate.frozenAtMs,
      ),
    };
    await _put(key, {
      'v': 1,
      'assistant': assistantId,
      'generation': generation,
      'at': nowMs,
      if (marker != null) 'legacyFreeze': marker,
    });
    _bumpEpoch();
  }

  /// Evaluates the durable legacy evidence once and persists the frozen gate
  /// (and revokes experimental tasks) when no safe cursor mapping exists.
  /// Idempotent; runs inside the caller's transaction.
  Future<LegacyMemoryGate> _ensureLegacyGateTx({
    required String assistantId,
    required int nowMs,
  }) async {
    if (assistantId.isEmpty) return const LegacyMemoryGate.clear();
    final state = await _readLearningState(assistantId);
    final gate = state.gate;
    if (gate.state == LegacyMemoryGateState.frozen) {
      // A previously frozen assistant stays frozen; re-revoke defensively in
      // case an older build wrote a task row in the meantime.
      await _revokeTasksForAssistantTx(
        assistantId,
        reason: 'legacy_frozen',
        nowMs: nowMs,
      );
      return gate;
    }
    if (gate.state == LegacyMemoryGateState.futureOnly) {
      // Explicit confirmation is remembered; legacy tables stay untouched and
      // must not re-freeze the assistant on later starts.
      return gate;
    }
    LegacyMemoryEvidence? evidence;
    LegacyMemoryGate decided;
    try {
      evidence = await _readLegacyEvidence(assistantId);
      decided = decideLegacyMemoryGate(evidence);
    } catch (_) {
      decided = const LegacyMemoryGate.frozen(
        reasonCode: 'legacy_state_unreadable',
      );
    }
    if (decided.state != LegacyMemoryGateState.frozen) return decided;
    await _writeLegacyGateTx(
      assistantId: assistantId,
      gate: decided,
      nowMs: nowMs,
      generation: state.generation,
      evidence: evidence,
    );
    await _revokeTasksForAssistantTx(
      assistantId,
      reason: 'legacy_frozen',
      nowMs: nowMs,
    );
    return decided;
  }

  /// A future-only confirmation admits a task or completion only when both its
  /// user message (the first window source at `start + 1`) and its assistant
  /// completion are strictly newer than the recorded rowid boundary.
  Future<bool> _legacyTurnAllowed({
    required String stream,
    required int start,
    required String? endId,
    required LegacyMemoryGate gate,
  }) async {
    if (gate.state == LegacyMemoryGateState.clear) return true;
    if (gate.state == LegacyMemoryGateState.frozen) return false;
    final boundary = gate.boundaryRowId;
    if (boundary == null || boundary < 0 || endId == null || endId.isEmpty) {
      return false;
    }
    final userId = await _at(stream, start + 1);
    if (userId == null) return false;
    final rows = await _db
        .customSelect(
          'SELECT (SELECT rowid FROM message_rows WHERE conversation_id=? AND id=?) AS user_rowid, '
          '(SELECT timestamp FROM message_rows WHERE conversation_id=? AND id=?) AS user_timestamp, '
          '(SELECT rowid FROM message_rows WHERE conversation_id=? AND id=?) AS end_rowid, '
          '(SELECT timestamp FROM message_rows WHERE conversation_id=? AND id=?) AS end_timestamp',
          variables: [
            Variable<String>(stream),
            Variable<String>(userId),
            Variable<String>(stream),
            Variable<String>(userId),
            Variable<String>(stream),
            Variable<String>(endId),
            Variable<String>(stream),
            Variable<String>(endId),
          ],
        )
        .getSingle();
    return legacyTurnAfterBoundary(
      gate,
      userRowId: rows.readNullable<int>('user_rowid'),
      assistantRowId: rows.readNullable<int>('end_rowid'),
      userTimestamp: rows.readNullable<int>('user_timestamp'),
      assistantTimestamp: rows.readNullable<int>('end_timestamp'),
    );
  }

  /// Reads the persisted §12 gate for one assistant without evaluating legacy
  /// tables or mutating anything. A malformed marker reports frozen.
  Future<LegacyMemoryGate> readLegacyMemoryGate(String assistantId) async {
    if (assistantId.isEmpty) return const LegacyMemoryGate.clear();
    return (await _readLearningState(assistantId)).gate;
  }

  /// Idempotent durable reconciliation of the §12 gate for one assistant.
  ///
  /// Call this on writer start, before claiming/observing, or from the status
  /// path. It NEVER decides that old progress is complete and never writes
  /// `last_memory_extracted_order`, memory entries or chat messages. When
  /// legacy evidence is found it persists a frozen marker and revokes pending
  /// experimental tasks; when the user already confirmed a future-only start
  /// it leaves that confirmation (and its boundary) untouched.
  Future<LegacyMemoryGate> ensureLegacyMemoryFreeze({
    required String assistantId,
    DateTime? now,
  }) => _db.transaction(
    () => _ensureLegacyGateTx(
      assistantId: assistantId,
      nowMs: (now ?? DateTime.now()).toUtc().millisecondsSinceEpoch,
    ),
  );

  /// Startup/restart reconciliation over every assistant that can own legacy
  /// learning state (conversation owners, assistant memory owners and task
  /// owners). Bounded; assistants beyond the bound are still gated lazily by
  /// claim/observe/progress. Returns the number of assistants currently
  /// frozen.
  Future<int> reconcileLegacyMemoryFreezes({DateTime? now}) async {
    final ids = <String>{};
    for (final row
        in await _db
            .customSelect(
              "SELECT DISTINCT assistant_id AS id FROM conversation_rows "
              "WHERE assistant_id IS NOT NULL AND assistant_id <> ''",
            )
            .get()) {
      ids.add(row.read<String>('id'));
    }
    for (final row
        in await _db
            .customSelect(
              "SELECT DISTINCT assistant_id AS id FROM memory_entry_rows "
              "WHERE scope = 'assistant' AND assistant_id IS NOT NULL "
              "AND assistant_id <> ''",
            )
            .get()) {
      ids.add(row.read<String>('id'));
    }
    for (final row
        in await _db
            .customSelect(
              'SELECT value FROM chat_storage_meta_rows WHERE key GLOB ? '
              "AND json_valid(value)=1 AND json_extract(value,'\$.v')=1",
              variables: [Variable<String>('$_tasks*')],
            )
            .get()) {
      try {
        final value = jsonDecode(row.read<String>('value'));
        if (value is Map &&
            value['assistant'] is String &&
            (value['assistant'] as String).isNotEmpty) {
          ids.add(value['assistant'] as String);
        }
      } catch (_) {
        // Malformed rows are revoked by claim, never trusted here.
      }
    }
    final ordered = ids.toList(growable: false)..sort();
    var frozen = 0;
    final limit = ordered.length < _maxLegacyReconcileAssistants
        ? ordered.length
        : _maxLegacyReconcileAssistants;
    for (var i = 0; i < limit; i++) {
      final gate = await ensureLegacyMemoryFreeze(
        assistantId: ordered[i],
        now: now,
      );
      if (gate.isFrozen) frozen++;
    }
    return frozen;
  }

  /// EXPLICIT USER ACTION ONLY — never call this automatically.
  ///
  /// Records that the user accepted a future-only start for [assistantId]:
  /// old history is NOT imported or relearned, and only a turn whose user and
  /// assistant messages are both newer than the captured message-rowid
  /// boundary may be learned. Any pending experimental tasks are revoked in
  /// the same transaction. Legacy progress columns and old memory entries stay
  /// untouched. UI code must present an explicit confirmation first; nothing
  /// in the writer, pipeline or status path invokes this method.
  Future<LegacyMemoryGate> confirmLegacyFutureOnly({
    required String assistantId,
    required DateTime now,
  }) => _db.transaction(() async {
    if (assistantId.isEmpty) return const LegacyMemoryGate.clear();
    final nowMs = now.toUtc().millisecondsSinceEpoch;
    final learning = await _readLearningState(assistantId);
    final rowVersion = (await _readLearningRow(assistantId)).value?['v'];
    if (rowVersion != null && rowVersion != 1) {
      // A newer build owns this learning state; this build neither trusts nor
      // overwrites it.
      return const LegacyMemoryGate.frozen(reasonCode: 'invalid_legacy_marker');
    }
    if (learning.gate.state == LegacyMemoryGateState.futureOnly) {
      // Idempotent: keep the original boundary so repeated taps cannot widen
      // it over messages that arrived after the first confirmation.
      await _revokeTasksForAssistantTx(
        assistantId,
        reason: 'legacy_future_only',
        nowMs: nowMs,
      );
      return learning.gate;
    }
    final boundaryRow = await _db
        .customSelect(
          'SELECT COALESCE(MAX(rowid), 0) AS max_rowid, '
          'COALESCE(MAX(timestamp), 0) AS max_timestamp FROM message_rows',
        )
        .getSingle();
    final boundaryRowId = boundaryRow.read<int>('max_rowid');
    final wasFrozen = learning.gate.state == LegacyMemoryGateState.frozen;
    final gate = LegacyMemoryGate.futureOnly(
      boundaryRowId: boundaryRowId,
      boundaryMaxTimestamp: boundaryRow.read<int>('max_timestamp'),
      reason: wasFrozen && learning.gate.reason.isNotEmpty
          ? learning.gate.reason
          : 'user_confirmed',
      frozenAtMs: wasFrozen ? (learning.gate.frozenAtMs ?? nowMs) : null,
      confirmedAtMs: nowMs,
    );
    await _writeLegacyGateTx(
      assistantId: assistantId,
      gate: gate,
      nowMs: nowMs,
      generation: learning.generation,
    );
    await _revokeTasksForAssistantTx(
      assistantId,
      reason: 'legacy_future_only',
      nowMs: nowMs,
    );
    return gate;
  });

  /// Requires a successful, persisted assistant completion and a real user
  /// predecessor. A new stream or new permission generation starts at this
  /// turn. An existing processed boundary is remapped only by stable ID.
  Future<void> observeCompleted({
    required String stream,
    required String assistant,
    required String assistantMessage,
    required bool Function() stillAllowed,
    int generation = 0,
    DateTime? now,
  }) async {
    if (!stillAllowed()) return;
    await MessageTimelineIndex(_db).ensureConversation(stream);
    await _db.transaction(() async {
      if (!await _owned(stream, assistant)) return;
      // §12 legacy migration gate: before any task can be created or moved,
      // reconcile the durable gate. A frozen assistant never learns from old
      // or new history until the user explicitly confirms a future-only
      // start; nothing here marks old progress complete.
      final nowMs = (now ?? DateTime.now()).toUtc().millisecondsSinceEpoch;
      final legacyGate = await _ensureLegacyGateTx(
        assistantId: assistant,
        nowMs: nowMs,
      );
      if (legacyGate.isFrozen) return;
      final turn = await _db
          .customSelect(
            '''
SELECT a.message_order AS finish_order, u.id AS user_id,
  (SELECT count(*) FROM message_rows p
   WHERE p.conversation_id=a.conversation_id AND p.message_order<a.message_order) AS finish_pos,
  (SELECT count(*) FROM message_rows p
   WHERE p.conversation_id=u.conversation_id AND p.message_order<u.message_order) AS user_pos
FROM message_rows a JOIN message_rows u ON u.id=(
  SELECT p.id FROM message_rows p WHERE p.conversation_id=a.conversation_id
    AND p.message_order<a.message_order ORDER BY p.message_order DESC LIMIT 1
)
WHERE a.conversation_id=? AND a.id=? AND a.role='assistant' AND a.is_streaming=0
  AND u.role='user' AND u.is_streaming=0
''',
            variables: [
              Variable<String>(stream),
              Variable<String>(assistantMessage),
            ],
          )
          .getSingleOrNull();
      if (turn == null || !stillAllowed()) return;
      final key = _taskKey(stream);
      final old = await _get(key);
      if (old != null && old['v'] != 1) return;
      final clearGen = await _currentLearningGeneration(assistant);
      // Only this assistant's own authorization version: another assistant's
      // clear/revoke must never invalidate this queue.
      final scopeVersion = await _currentScopeAuthorization(assistant);
      final keepOld =
          old != null &&
          old['assistant'] == assistant &&
          old['generation'] == generation &&
          (old['clearGen'] ?? 0) == clearGen &&
          (old['scopeVersion'] ?? 0) == scopeVersion &&
          old['state'] != 'revoked';
      if (keepOld && old['endId'] == assistantMessage) return;
      final end = turn.read<int>('finish_pos');
      final currentStart = turn.read<int>('user_pos') - 1;
      if (legacyGate.isFutureOnly) {
        // Only turns whose user message and completion are both newer than
        // the explicit confirmation boundary may start a new task. A replayed
        // old completion (or a turn already in flight at confirmation) is
        // ignored rather than imported.
        final allowed = await _legacyTurnAllowed(
          stream: stream,
          start: currentStart,
          endId: assistantMessage,
          gate: legacyGate,
        );
        if (!allowed) return;
      }
      var start = currentStart;
      String? anchor = await _at(stream, start);
      if (keepOld) {
        final oldStart = old['start'] as int;
        final oldAnchor = old['anchor'] as String?;
        if (oldStart < 0) {
          start = -1;
          anchor = null;
        } else if (oldAnchor != null) {
          final mapped = await _positionOf(stream, oldAnchor);
          if (mapped != null) {
            start = mapped;
            anchor = oldAnchor;
          }
        }
      }
      // A clear establishes the end of history as the new learning boundary:
      // replies to earlier turns must never re-extract cleared messages.
      // The durable boundary also records the raw message order of the last
      // cleared message, so deleting that anchor cannot turn its stale numeric
      // position into permission to relearn any other pre-clear message.
      final boundary = await _get('$_clearBoundary${_key(stream)}');
      if (boundary != null &&
          boundary['assistant'] == assistant &&
          (boundary['position'] is int || boundary['maxOrder'] is int)) {
        var boundaryPosition = boundary['position'] is int
            ? boundary['position'] as int
            : -1;
        String? boundaryAnchor;
        final recordedAnchor = boundary['anchor'];
        final mappedAnchor =
            recordedAnchor is String && recordedAnchor.isNotEmpty
            ? await _positionOf(stream, recordedAnchor)
            : null;
        final maxOrder = boundary['maxOrder'];
        if (mappedAnchor != null) {
          boundaryPosition = mappedAnchor;
          boundaryAnchor = recordedAnchor as String;
        } else if (maxOrder is int) {
          // Exclude every message that existed at clear time, identified by
          // its raw order, not by a position that shifts after deletion.
          final last = await _db
              .customSelect(
                '''SELECT id, (SELECT count(*) FROM message_rows p
                    WHERE p.conversation_id=m.conversation_id
                      AND p.message_order<=m.message_order) - 1 AS position
                   FROM message_rows m
                   WHERE m.conversation_id=? AND m.message_order<=?
                   ORDER BY m.message_order DESC LIMIT 1''',
                variables: [Variable<String>(stream), Variable<int>(maxOrder)],
              )
              .getSingleOrNull();
          if (last == null) {
            boundaryPosition = -1;
            boundaryAnchor = null;
          } else {
            boundaryPosition = last.read<int>('position');
            boundaryAnchor = last.read<String>('id');
          }
        } else if (boundaryPosition > currentStart) {
          // Legacy boundary without an order or a live anchor.
          boundaryPosition = currentStart;
        }
        if (boundaryPosition >= start) {
          start = boundaryPosition;
          anchor = boundaryAnchor ?? await _at(stream, start);
        }
      }
      var state = keepOld ? (old['state'] as String? ?? 'pending') : 'pending';
      if (state == 'done' || state == 'cancelled') state = 'pending';
      String? run = keepOld ? old['run'] as String? : null;
      if (state == 'running' &&
          (!keepOld || old['start'] != start || old['anchor'] != anchor)) {
        state = 'pending';
        run = null;
      }
      if (!stillAllowed()) return;
      final failures = keepOld && old['failures'] is int
          ? old['failures'] as int
          : 0;
      await _put(key, {
        if (keepOld) ...old,
        'v': 1,
        'stream': stream,
        'assistant': assistant,
        'generation': generation,
        'scopeVersion': scopeVersion,
        'clearGen': clearGen,
        'start': start,
        'anchor': anchor,
        'end': end,
        'endId': assistantMessage,
        'state': state,
        'run': run,
        'failures': failures,
        'due': keepOld ? (old['due'] ?? 0) : 0,
        if (!keepOld) 'reason': null,
      });
    });
  }

  /// Permanently invalidates every writer task of one assistant, including
  /// finished progress rows, so a later permission/write-scope grant can only
  /// start from a future completion and never replays history from before the
  /// change. Racing in-memory workers lose their run token in the same
  /// transaction and cannot commit.
  Future<int> revokeWriterTasksForAssistant(String assistantId) =>
      _db.transaction(() async {
        if (assistantId.isEmpty) return 0;
        final rows = await _db
            .customSelect(
              'SELECT key,value FROM chat_storage_meta_rows WHERE key GLOB ? '
              "AND json_extract(value,'\$.assistant')=?",
              variables: [
                Variable<String>('$_tasks*'),
                Variable<String>(assistantId),
              ],
            )
            .get();
        var changed = 0;
        for (final row in rows) {
          try {
            final value = jsonDecode(row.read<String>('value'));
            if (value is! Map) continue;
            if (value['state'] == 'revoked') continue;
            await _put(row.read<String>('key'), {
              ...value.cast<String, dynamic>(),
              'state': 'revoked',
              'run': null,
              'reason': 'write_scope_changed',
            });
            changed++;
          } catch (_) {
            // Malformed task rows are already unusable and left untouched.
          }
        }
        if (changed > 0) _bumpEpoch();
        // Advance only the revoked assistant's durable authorization so queued
        // or racing work of any other assistant stays claimable.
        await _bumpScopeAuthorizationTx(
          assistantId,
          reason: 'write_scope_changed',
          atMs: DateTime.now().toUtc().millisecondsSinceEpoch,
        );
        return changed;
      });

  /// Call once per owning process, never to recover a live worker.
  Future<void> recoverInterrupted() => _db.customStatement(
    r"UPDATE chat_storage_meta_rows SET value=json_set(value,'$.state','pending','$.run',NULL) "
    r"WHERE key GLOB ? AND json_extract(value,'$.v')=1 AND json_extract(value,'$.state')='running'",
    ['$_tasks*'],
  );

  @override
  Future<WriterTask?> claim(DateTime now) => _db.transaction(() async {
    // A malformed durable row must never stall the queue: revoke it and keep
    // looking for the next due task in the same pass.
    for (var attempt = 0; attempt < 32; attempt++) {
      final rows = await _db
          .customSelect(
            '''
SELECT key, value FROM chat_storage_meta_rows WHERE key GLOB ?
 AND json_extract(value,'\$.v')=1 AND json_extract(value,'\$.state')='pending'
 AND json_extract(value,'\$.due')<=?
 ORDER BY json_extract(value,'\$.due'), key LIMIT 1
''',
            variables: [
              Variable<String>('$_tasks*'),
              Variable<int>(now.millisecondsSinceEpoch),
            ],
          )
          .getSingleOrNull();
      if (rows == null) return null;
      final key = rows.read<String>('key');
      final String stream;
      final String assistant;
      final int start;
      final int generation;
      final int failures;
      try {
        final decoded = jsonDecode(rows.read<String>('value'));
        if (decoded is! Map) throw const FormatException('writer_task');
        final data = decoded.cast<String, dynamic>();
        final rawStream = data['stream'];
        final rawAssistant = data['assistant'];
        final rawStart = data['start'];
        final rawGeneration = data['generation'];
        final rawFailures = data['failures'];
        if (rawStream is! String ||
            rawStream.isEmpty ||
            rawAssistant is! String ||
            rawAssistant.isEmpty ||
            rawStart is! int ||
            (rawGeneration != null && rawGeneration is! int) ||
            (rawFailures != null && rawFailures is! int)) {
          throw const FormatException('writer_task');
        }
        stream = rawStream;
        assistant = rawAssistant;
        start = rawStart;
        generation = rawGeneration is int ? rawGeneration : -1;
        failures = rawFailures is int ? rawFailures : 0;
        final rawScope = data['scopeVersion'];
        if (rawScope != null && rawScope is! int) {
          throw const FormatException('writer_scope');
        }
        // §12 gate: a frozen assistant's pending/experimental task is revoked
        // instead of being claimed. A future-only confirmation admits only
        // tasks whose turn is strictly newer than the recorded boundary.
        final legacyGate = await _ensureLegacyGateTx(
          assistantId: assistant,
          nowMs: now.millisecondsSinceEpoch,
        );
        if (legacyGate.isFrozen) {
          await _put(key, {
            ...data,
            'state': 'revoked',
            'run': null,
            'reason': 'legacy_frozen',
            'revokedAt': now.millisecondsSinceEpoch,
          });
          continue;
        }
        if (legacyGate.isFutureOnly) {
          final endId = data['endId'];
          final allowed = await _legacyTurnAllowed(
            stream: stream,
            start: start,
            endId: endId is String ? endId : null,
            gate: legacyGate,
          );
          if (!allowed) {
            await _put(key, {
              ...data,
              'state': 'revoked',
              'run': null,
              'reason': 'legacy_pre_confirmation',
              'revokedAt': now.millisecondsSinceEpoch,
            });
            continue;
          }
        }
        if ((rawScope is int ? rawScope : 0) !=
            await _currentScopeAuthorization(assistant)) {
          // A durable permission change (revoke, toggle, clear) for THIS task's
          // assistant happened after it was queued; it can never resume, even
          // after a restart. Another assistant's version is never consulted.
          await _put(key, {
            ...data,
            'state': 'revoked',
            'run': null,
            'reason': 'scope_changed',
          });
          continue;
        }
        final run = _uuid.v4();
        await _put(key, {...data, 'state': 'running', 'run': run});
        return (
          stream: stream,
          assistant: assistant,
          run: run,
          generation: generation,
          start: start,
          failures: failures,
        );
      } catch (_) {
        await _put(key, {
          'v': 1,
          'state': 'revoked',
          'run': null,
          'reason': 'invalid_task',
        });
      }
    }
    return null;
  });

  Future<Map<String, dynamic>?> _running(WriterTask task) async {
    final state = await _get(_taskKey(task.stream));
    if (state == null ||
        state['v'] != 1 ||
        (state['scopeVersion'] ?? 0) !=
            await _currentScopeAuthorization(task.assistant) ||
        state['run'] != task.run ||
        state['state'] != 'running' ||
        state['start'] != task.start ||
        state['generation'] != task.generation ||
        state['assistant'] != task.assistant) {
      return null;
    }
    final learning = await _readLearningState(task.assistant);
    if ((state['clearGen'] ?? 0) != learning.generation) return null;
    final legacyGate = learning.gate;
    if (legacyGate.isFrozen) return null;
    if (legacyGate.state == LegacyMemoryGateState.clear) {
      // A task claimed while the gate was clear must still fail closed if
      // legacy progress or old automatic memory appeared before this
      // prepare/commit (for example an import while the worker is running).
      // The persisted marker is written by the next claim/observe; no model
      // call or commit may happen in between.
      try {
        final decided = decideLegacyMemoryGate(
          await _readLegacyEvidence(task.assistant),
        );
        if (decided.isFrozen) return null;
      } catch (_) {
        return null;
      }
    }
    if (legacyGate.isFutureOnly) {
      // A task that raced the explicit confirmation, or whose turn predates
      // the boundary, can never prepare or commit.
      final endId = state['endId'];
      final allowed = await _legacyTurnAllowed(
        stream: task.stream,
        start: task.start,
        endId: endId is String ? endId : null,
        gate: legacyGate,
      );
      if (!allowed) return null;
    }
    return state;
  }

  @override
  Future<void> finish(
    WriterTask task,
    WriterTaskOutcome outcome,
    DateTime now, {
    String? reason,
  }) => _db.transaction(() async {
    final state = await _running(task);
    if (state == null) return;
    final failures =
        task.failures +
        (outcome == WriterTaskOutcome.retry ||
                outcome == WriterTaskOutcome.recheck
            ? 1
            : 0);
    final status = switch (outcome) {
      WriterTaskOutcome.revoked => 'revoked',
      WriterTaskOutcome.cancelled => 'cancelled',
      WriterTaskOutcome.blocked => 'blocked',
      WriterTaskOutcome.retry when failures >= 3 => 'blocked',
      WriterTaskOutcome.recheck when failures >= 3 => 'blocked',
      WriterTaskOutcome.retry ||
      WriterTaskOutcome.waiting ||
      WriterTaskOutcome.recheck => 'pending',
      WriterTaskOutcome.done => throw StateError('writer_finish_after_commit'),
    };
    final delay = switch (outcome) {
      WriterTaskOutcome.waiting => const Duration(seconds: 30),
      WriterTaskOutcome.retry || WriterTaskOutcome.recheck when failures == 1 =>
        const Duration(minutes: 1),
      WriterTaskOutcome.retry ||
      WriterTaskOutcome.recheck => const Duration(minutes: 5),
      _ => Duration.zero,
    };
    await _put(_taskKey(task.stream), {
      ...state,
      'state': status,
      'run': null,
      'failures': failures,
      'due': now.add(delay).millisecondsSinceEpoch,
      'reason': reason,
    });
  });

  Future<_SourceRow?> _source(String id, String stream) async {
    final r = await _db
        .customSelect(
          '''
SELECT m.id, COALESCE(m.updated_at,m.timestamp) AS rev,
 p.updated_at AS part_rev, p.part_id,
 CASE WHEN length(p.payload)<=6000 AND length(CAST(p.payload AS BLOB))<=24000
      THEN p.payload END AS body
FROM message_rows m JOIN message_part_rows p ON p.revision_id=m.id AND p.ordinal=0
WHERE m.id=? AND m.conversation_id=? AND m.role='user' AND m.is_streaming=0
  AND m.sender_id IS NULL AND m.extras_json='{}' AND p.kind='text'
  AND NOT EXISTS(SELECT 1 FROM message_part_rows x WHERE x.revision_id=m.id AND x.ordinal<>0)
''',
          variables: [Variable<String>(id), Variable<String>(stream)],
        )
        .getSingleOrNull();
    if (r == null) return null;
    final body = r.readNullable<String>('body');
    return (
      id: id,
      stamp: _digest([
        id,
        r.read<int>('rev'),
        r.read<int>('part_rev'),
        r.read<int>('part_id'),
        body,
      ]),
      text: body,
      oversized: body == null,
    );
  }

  Future<String?> _at(String stream, int position) async {
    if (position < 0) return null;
    final row = await _db
        .customSelect(
          'SELECT id FROM message_rows WHERE conversation_id=? ORDER BY message_order LIMIT 1 OFFSET ?',
          variables: [Variable<String>(stream), Variable<int>(position)],
        )
        .getSingleOrNull();
    return row?.read<String>('id');
  }

  String _excludeKey(String stream, String messageId) =>
      '$_excluded${_key(stream)}.${_key(messageId)}';

  /// Copies carry their original root in message extras. Unmarked local rows
  /// are their own root. An explicit unknown marker, or a malformed marker,
  /// carries no trustworthy identity and yields null instead of a fabricated
  /// independent root.
  Future<Map<String, String>?> _originRoot(
    String stream,
    String messageId,
  ) async {
    final row = await _db
        .customSelect(
          'SELECT extras_json FROM message_rows WHERE conversation_id=? AND id=?',
          variables: [Variable<String>(stream), Variable<String>(messageId)],
        )
        .getSingleOrNull();
    if (row == null) return null;
    return _rootFromExtras(
      stream,
      messageId,
      row.readNullable<String>('extras_json'),
    );
  }

  Map<String, String>? _rootFromExtras(
    String stream,
    String messageId,
    String? raw,
  ) {
    if (raw != null && raw.isNotEmpty && raw != '{}') {
      try {
        final extras = jsonDecode(raw);
        if (extras is Map && extras.containsKey('memoryOrigin')) {
          final origin = extras['memoryOrigin'];
          if (origin is! Map) return null;
          if (origin['unknown'] == 1 || origin['unknown'] == true) return null;
          final rootMessage = origin['messageId'];
          final rootStream = origin['conversationId'];
          if (rootMessage is String &&
              rootMessage.isNotEmpty &&
              rootStream is String &&
              rootStream.isNotEmpty) {
            return {'stream': rootStream, 'messageId': rootMessage};
          }
          return null;
        }
      } catch (_) {
        return null;
      }
    }
    return {'stream': stream, 'messageId': messageId};
  }

  Future<bool> _isSourceExcluded(String stream, String messageId) async {
    final root = await _originRoot(stream, messageId);
    // An untraceable/corrupt origin cannot prove the source is unexcluded.
    // Fail closed instead of treating it as an independent local message.
    if (root == null) return true;
    final row = await _db
        .customSelect(
          'SELECT 1 FROM chat_storage_meta_rows WHERE key=? LIMIT 1',
          variables: [
            Variable<String>(_excludeKey(root['stream']!, root['messageId']!)),
          ],
        )
        .getSingleOrNull();
    return row != null;
  }

  @override
  Future<WriterPrepared?> prepare(WriterTask task) => _db.transaction(() async {
    final state = await _running(task);
    return state == null ? null : _prepare(task, state);
  });

  Future<WriterPrepared?> _prepare(
    WriterTask task,
    Map<String, dynamic> state, {
    int? stopAt,
    String? expectedEndId,
  }) async {
    if (!await _owned(task.stream, task.assistant)) return null;
    final end = state['end'] as int;
    final bound = stopAt ?? end;
    if (bound > end || bound < task.start) return null;
    if (await _at(task.stream, bound) !=
        (stopAt == null ? state['endId'] : expectedEndId)) {
      return null;
    }
    if (state.containsKey('anchor') &&
        await _at(task.stream, task.start) != state['anchor']) {
      return null;
    }
    final rows = await _db
        .customSelect(
          '''
SELECT m.id, m.role, m.is_streaming,
       m.id = ${MessageTimelineIndex.selectedRevision('g')} AS selected,
       COALESCE(m.updated_at,m.timestamp) AS rev
FROM message_rows m LEFT JOIN timeline_group_rows g ON g.conversation_id=m.conversation_id
 AND g.group_id=COALESCE(m.group_id,m.id)
LEFT JOIN timeline_selection_rows s ON s.conversation_id=g.conversation_id AND s.group_id=g.group_id
WHERE m.conversation_id=? ORDER BY m.message_order LIMIT ? OFFSET ?
''',
          variables: [
            Variable<String>(task.stream),
            Variable<int>((bound - task.start).clamp(0, 48)),
            Variable<int>(task.start + 1),
          ],
        )
        .get();
    final choices = <MemoryWriterTimelineRow>[];
    final fingerprints = <Object?>[];
    for (final row in rows) {
      if (row.read<bool>('is_streaming')) return null;
      final id = row.read<String>('id');
      final selected = row.readNullable<bool>('selected');
      if (selected == null) return null;
      final position = task.start + choices.length + 1;
      final source =
          selected &&
              row.read<String>('role') == 'user' &&
              !await _isSourceExcluded(task.stream, id)
          ? await _source(id, task.stream)
          : null;
      final text = source?.text;
      choices.add(switch (source) {
        _ when source?.oversized == true => MemoryWriterTimelineRow.oversized(
          position: position,
        ),
        _ when source != null && text != null && isR2WriterSafeText(text) =>
          MemoryWriterTimelineRow.user(
            position: position,
            messageId: id,
            sourceRevision: source.stamp,
            text: text,
          ),
        _ => MemoryWriterTimelineRow.excluded(position: position),
      });
      fingerprints.add([id, row.read<int>('rev'), selected, source?.stamp]);
    }
    final window = selectMemoryWriterWindow(
      watermark: task.start,
      committedEnd: bound,
      characterBudget: 6000,
      rows: choices,
    );
    return (
      window: window,
      inputStamp: _digest(
        fingerprints.take(window.endPosition - task.start).toList(),
      ),
      endId: await _at(task.stream, window.endPosition),
    );
  }

  @override
  Future<bool> commit(
    WriterTask task,
    WriterPrepared input,
    MemoryWriterResponse? response,
    bool Function() stillAllowed,
  ) async {
    try {
      return await _db.transaction(() async {
        final state = await _running(task);
        if (state == null || !stillAllowed()) {
          throw const _WriterCommitRollback();
        }
        final end = input.window.endPosition;
        final current = await _prepare(
          task,
          state,
          stopAt: end,
          expectedEndId: input.endId,
        );
        if (current == null ||
            current.endId != input.endId ||
            current.inputStamp != input.inputStamp ||
            current.window.status != input.window.status ||
            current.window.endPosition != end ||
            !stillAllowed()) {
          throw const _WriterCommitRollback();
        }
        final sources = {
          for (final item in current.window.sources) item.alias: item,
        };
        final safeStatus = switch (current.window.status) {
          MemoryWriterWindowStatus.ready =>
            response?.status == MemoryWriterResponseStatus.valid ||
                response?.status == MemoryWriterResponseStatus.empty,
          MemoryWriterWindowStatus.noEvidence ||
          MemoryWriterWindowStatus.empty => response == null,
          _ => false,
        };
        if (!safeStatus) throw const _WriterCommitRollback();
        final byText = <String, Map<String, Object?>>{};
        final nowMs = DateTime.now().toUtc().millisecondsSinceEpoch;
        final now = DateTime.fromMillisecondsSinceEpoch(nowMs, isUtc: true);
        String normText(String value) =>
            value.trim().replaceAll(RegExp(r'\s+'), ' ').toLowerCase();
        final conflictCandidates =
            response?.items.any(
                  (item) =>
                      item.kind == MemoryWriterCandidateKind.fact ||
                      item.kind == MemoryWriterCandidateKind.instruction ||
                      item.kind == MemoryWriterCandidateKind.correction,
                ) ==
                true
            ? await activeConflictCandidates(assistantId: task.assistant)
            : const <({String id, String text, int revision})>[];
        final activeFactsForMerge = <String, Map<String, Object?>>{};
        if (response?.items.any(
              (item) => item.kind == MemoryWriterCandidateKind.fact,
            ) ==
            true) {
          for (final entry in await _factRows(task.assistant)) {
            final fact = _parseFact(entry.key, entry.value);
            if (fact == null ||
                fact.status != MemoryEngineStatus.active ||
                fact.kind != 'fact' ||
                entry.value['pendingOperation'] != null) {
              continue;
            }
            activeFactsForMerge[entry.key] = Map<String, Object?>.from(
              entry.value,
            );
          }
        }
        final retiredFactKeys = <String>{};
        for (final item in response?.items ?? const <MemoryWriterCandidate>[]) {
          if (!isR2WriterSafeText(item.text) ||
              !item.sources.every(sources.containsKey)) {
            throw const _WriterCommitRollback();
          }
          final refs = [
            for (final alias in item.sources)
              [
                task.stream,
                sources[alias]!.messageId,
                sources[alias]!.sourceRevision,
              ],
          ];
          final text = item.text.replaceAll(RegExp(r'\s+'), ' ');
          if (item.kind != MemoryWriterCandidateKind.forgetRequest &&
              !writerIdentitySupportedBySources(text, [
                for (final alias in item.sources) sources[alias]!.text,
              ])) {
            await putReviewCandidate(
              assistantId: task.assistant,
              kind: item.kind.name,
              statement: text,
              replaces: item.replaces,
              reason: 'identity_unverified',
              now: DateTime.fromMillisecondsSinceEpoch(nowMs, isUtc: true),
            );
            continue;
          }
          String kind = item.kind.name;
          // A one-off or task-scoped requirement is kept as a scoped fact,
          // never promoted to an always-on assistant instruction.
          if (kind == 'instruction' && writerInstructionIsTaskScoped(text)) {
            kind = 'fact';
          }
          var oldFacts = const <String, Map<String, dynamic>>{};
          var oldClaims = const <String, Map<String, dynamic>>{};
          if (item.kind == MemoryWriterCandidateKind.forgetRequest) {
            // A model-proposed forgetting is never executed or stored as a
            // fact; it remains an inert suggestion for explicit review.
            await putReviewCandidate(
              assistantId: task.assistant,
              kind: 'forget_request',
              statement: text,
              replaces: item.replaces,
              reason: 'forget_request',
              now: DateTime.fromMillisecondsSinceEpoch(nowMs, isUtc: true),
            );
            continue;
          }
          if (item.kind == MemoryWriterCandidateKind.correction) {
            final target = item.replaces;
            if (target == null) {
              await putReviewCandidate(
                assistantId: task.assistant,
                kind: item.kind.name,
                statement: text,
                replaces: null,
                reason: 'missing_target',
                now: DateTime.fromMillisecondsSinceEpoch(nowMs, isUtc: true),
              );
              continue;
            }
            final targetFact = normText(target);
            final targetClaim = normalizeClaimText(target);
            final facts = <String, Map<String, dynamic>>{};
            for (final entry in await _factRows(task.assistant)) {
              final value = entry.value;
              if (_status(value['status']) != MemoryEngineStatus.active) {
                continue;
              }
              final valueText = value['text'];
              if (valueText is! String || normText(valueText) != targetFact) {
                continue;
              }
              facts[entry.key] = value;
            }
            final claims = <String, Map<String, dynamic>>{};
            for (final entry in await _claimEntries(task.assistant)) {
              final claim = _parseClaim(entry.key, entry.value);
              if (claim == null ||
                  claim.assistantId != task.assistant ||
                  claim.status != MemoryClaimStatus.active) {
                continue;
              }
              if (normalizeClaimText(claim.statement) != targetClaim &&
                  !claim.refs.any(facts.containsKey)) {
                continue;
              }
              claims[entry.key] = entry.value;
            }
            if (claims.values.any((value) => value['userCorrected'] == true)) {
              await putReviewCandidate(
                assistantId: task.assistant,
                kind: item.kind.name,
                statement: text,
                replaces: target,
                reason: 'protected_target',
                now: DateTime.fromMillisecondsSinceEpoch(nowMs, isUtc: true),
              );
              continue;
            }
            // A model-picked `replaces` string alone must not archive more
            // than one stored conclusion: only a unique exact target is an
            // explicit correction, anything ambiguous stays inert for review.
            if (facts.length > 1 || (facts.isEmpty && claims.length > 1)) {
              await putReviewCandidate(
                assistantId: task.assistant,
                kind: item.kind.name,
                statement: text,
                replaces: target,
                reason: 'ambiguous_target',
                now: DateTime.fromMillisecondsSinceEpoch(nowMs, isUtc: true),
              );
              continue;
            }
            // An untargeted model correction is never stored as a second
            // truth or injected; keep it inert for explicit user review and
            // let the rest of the window advance.
            if (facts.isEmpty && claims.isEmpty) {
              await putReviewCandidate(
                assistantId: task.assistant,
                kind: item.kind.name,
                statement: text,
                replaces: target,
                reason: 'unresolved_target',
                now: DateTime.fromMillisecondsSinceEpoch(nowMs, isUtc: true),
              );
              continue;
            }
            oldFacts = facts;
            oldClaims = claims;
            final oldKinds = {
              for (final value in facts.values)
                if (value['kind'] is String) value['kind'] as String,
            };
            kind = oldKinds.length == 1 && oldKinds.single == 'instruction'
                ? 'instruction'
                : 'fact';
          }
          if (item.kind == MemoryWriterCandidateKind.fact ||
              item.kind == MemoryWriterCandidateKind.instruction ||
              item.kind == MemoryWriterCandidateKind.correction) {
            ({String id, String text, int revision})? conflictTarget;
            for (final existing in conflictCandidates) {
              if (item.kind == MemoryWriterCandidateKind.correction &&
                  oldFacts.containsKey(existing.id)) {
                continue;
              }
              if (detectMemoryConflict(
                    existing: existing.text,
                    candidate: text,
                  ) ==
                  null) {
                continue;
              }
              conflictTarget = existing;
              break;
            }
            if (conflictTarget == null) {
              for (final pending in byText.entries) {
                if (item.kind == MemoryWriterCandidateKind.correction &&
                    oldFacts.containsKey(pending.key)) {
                  continue;
                }
                final existingText = pending.value['text'];
                if (existingText is! String ||
                    pending.value['status'] != 'active') {
                  continue;
                }
                if (detectMemoryConflict(
                      existing: existingText,
                      candidate: text,
                    ) ==
                    null) {
                  continue;
                }
                conflictTarget = (
                  id: pending.key,
                  text: existingText,
                  revision: pending.value['revision'] is int
                      ? pending.value['revision'] as int
                      : 1,
                );
                break;
              }
            }
            if (conflictTarget != null) {
              // Opposite conclusions are never both published: keep the new
              // suggestion inert and attach the exact saved target so an
              // explicit adoption can retire it with CAS.
              await putReviewCandidate(
                assistantId: task.assistant,
                kind: kind,
                statement: text,
                replaces: conflictTarget.text,
                reason: 'conflict',
                targetFactId: conflictTarget.id,
                targetRevision: conflictTarget.revision,
                now: now,
              );
              continue;
            }
          }
          final futureFactKey =
              '$_facts${_key(task.assistant)}.${_digest([kind, text, item.until?.toIso8601String()])}';
          final itemSourceText = [
            text,
            for (final alias in item.sources) sources[alias]?.text ?? '',
          ].join(' ');
          if (kind == 'fact') {
            final supersededMatches =
                <MapEntry<String, Map<String, Object?>>>[];
            for (final entry in activeFactsForMerge.entries) {
              if (retiredFactKeys.contains(entry.key)) continue;
              final existing = byText[entry.key] ?? entry.value;
              if (existing['status'] != 'active') continue;
              final existingText = existing['text'];
              if (existingText is! String) continue;
              if (memoryFactExplicitlySupersedes(
                candidateText: text,
                sourceText: itemSourceText,
                oldText: existingText,
              )) {
                supersededMatches.add(
                  MapEntry(entry.key, Map<String, Object?>.from(existing)),
                );
              }
            }
            // Only a unique explicit target is archived; ambiguous matches
            // stay untouched for review or later consolidation.
            if (supersededMatches.length == 1) {
              final target = supersededMatches.single;
              retiredFactKeys.add(target.key);
              byText.remove(target.key);
              activeFactsForMerge.remove(target.key);
              await _put(target.key, {
                ...target.value,
                'status': 'corrected',
                'revision':
                    (target.value['revision'] is int
                        ? target.value['revision'] as int
                        : 0) +
                    1,
                'correctedAt': nowMs,
                'supersededBy': futureFactKey,
              });
            }
          }
          final newRefKeysForMerge = {for (final ref in refs) jsonEncode(ref)};
          if (kind == 'fact') {
            String? mergeKey;
            Map<String, Object?>? mergeValue;
            for (final entry in activeFactsForMerge.entries) {
              if (retiredFactKeys.contains(entry.key)) continue;
              final existing = byText[entry.key] ?? entry.value;
              final status = existing['status'];
              final existingText = existing['text'];
              final existingKind = existing['kind'];
              if (status != 'active' ||
                  existingKind != 'fact' ||
                  existingText is! String ||
                  existing['pendingOperation'] != null) {
                continue;
              }
              if (!memoryFactsCanonicallySame(existingText, text)) continue;
              mergeKey = entry.key;
              mergeValue = Map<String, Object?>.from(existing);
              break;
            }
            if (mergeKey == null) {
              for (final entry in byText.entries) {
                if (retiredFactKeys.contains(entry.key) ||
                    activeFactsForMerge.containsKey(entry.key)) {
                  continue;
                }
                final existing = entry.value;
                final existingText = existing['text'];
                final existingKind = existing['kind'];
                if (existing['status'] != 'active' ||
                    existingKind != 'fact' ||
                    existingText is! String) {
                  continue;
                }
                if (!memoryFactsCanonicallySame(existingText, text)) continue;
                mergeKey = entry.key;
                mergeValue = Map<String, Object?>.from(existing);
                break;
              }
            }
            if (mergeKey != null && mergeValue != null) {
              final oldRefs = mergeValue['refs'] is List
                  ? (mergeValue['refs'] as List)
                  : const [];
              final oldRefKeys = {for (final ref in oldRefs) jsonEncode(ref)};
              if (newRefKeysForMerge.every(oldRefKeys.contains)) {
                // Repeated wording with no new evidence is idempotent.
                continue;
              }
              final mergedByKey = <String, Object?>{
                for (final ref in oldRefs) jsonEncode(ref): ref,
                for (final ref in refs) jsonEncode(ref): ref,
              };
              final mergedRefs = mergedByKey.values.toList(growable: false);
              if (mergedRefs.length > 64) {
                throw const _WriterCommitRollback();
              }
              final merged = <String, Object?>{
                ...mergeValue,
                'refs': mergedRefs,
                'revision':
                    (mergeValue['revision'] is int
                        ? mergeValue['revision'] as int
                        : 0) +
                    1,
                'updatedAt': nowMs,
              };
              byText[mergeKey] = merged;
              activeFactsForMerge[mergeKey] = merged;
              continue;
            }
          }
          final key =
              '$_facts${_key(task.assistant)}.${_digest([kind, text, item.until?.toIso8601String()])}';
          final correctedKey =
              '$_corrections${_key(task.assistant)}.'
              '${_digest([kind, text.trim().replaceAll(RegExp(r'\s+'), ' ').toLowerCase()])}';
          if (await _get(correctedKey) != null) continue;
          final previous = byText[key] ?? await _get(key);
          if (previous != null && previous['v'] != 1) {
            throw const _WriterCommitRollback();
          }
          final previousStatus = previous?['status'] as String? ?? 'active';
          // A cross-store correction parks its target as pending until the
          // manual replacement commits. Writer output must never overwrite
          // that parked target; retry after recovery completes.
          if (previousStatus == 'pending' ||
              previous?['pendingOperation'] != null) {
            throw const _WriterCommitRollback();
          }
          final oldRefKeys = {
            for (final ref in (previous?['refs'] as List? ?? const []))
              jsonEncode(ref),
          };
          final newRefKeys = {for (final ref in refs) jsonEncode(ref)};
          if (item.kind == MemoryWriterCandidateKind.correction) {
            if (oldFacts.containsKey(key)) continue;
            for (final entry in oldFacts.entries) {
              // A same-window update queued for the retired target must not
              // flush afterwards and reactivate what this correction retires.
              retiredFactKeys.add(entry.key);
              byText.remove(entry.key);
              final old = entry.value;
              final oldKind = old['kind'] is String
                  ? old['kind'] as String
                  : 'fact';
              final oldText = old['text'] is String
                  ? old['text'] as String
                  : '';
              final oldNormalized = normText(oldText);
              if (oldNormalized.isNotEmpty) {
                await _put(
                  _correctionKey(task.assistant, oldKind, oldNormalized),
                  {
                    'v': 1,
                    'assistant': task.assistant,
                    'kind': oldKind,
                    'at': nowMs,
                  },
                );
              }
              await _put(entry.key, {
                'v': 1,
                'assistant': task.assistant,
                'kind': oldKind,
                'refs': old['refs'] ?? const [],
                'status': 'corrected',
                'revision': (old['revision'] as int? ?? 1) + 1,
                'correctedAt': nowMs,
                'supersededBy': key,
              });
            }
            for (final entry in oldClaims.entries) {
              final old = entry.value;
              await _put(entry.key, {
                ...old,
                'status': 'archived',
                'revision':
                    (old['revision'] is int ? old['revision'] as int : 1) + 1,
                'archivedAt': nowMs,
                'archiveReason': 'superseded',
                'supersededBy': key,
              });
              final statement = old['statement'];
              if (statement is String) {
                await _recordClaimCorrection(task.assistant, statement);
              }
            }
          }
          if (previousStatus != 'active') {
            // A replay of already-deleted evidence cannot resurrect the fact.
            if (newRefKeys.every(oldRefKeys.contains)) continue;
          } else if (newRefKeys.isNotEmpty &&
              newRefKeys.every(oldRefKeys.contains)) {
            // Same content with no new independent evidence is an idempotent
            // replay: do not bump revision, dirty claims or caches.
            continue;
          }
          final refsByKey = <String, Object?>{
            if (previousStatus == 'active')
              for (final ref in (previous?['refs'] as List? ?? const []))
                jsonEncode(ref): ref,
            for (final ref in refs) jsonEncode(ref): ref,
          };
          // Never silently drop new evidence and advance progress.
          if (refsByKey.length > 64) throw const _WriterCommitRollback();
          byText[key] = {
            'v': 1,
            'kind': kind,
            'text': text,
            'refs': refsByKey.values.toList(),
            'until': item.until?.toIso8601String(),
            'assistant': task.assistant,
            'status': 'active',
            'revision': previousStatus == 'active'
                ? (previous?['revision'] as int? ?? 0) + 1
                : 1,
            'updatedAt': nowMs,
          };
        }
        for (final fact in byText.entries) {
          await _put(fact.key, fact.value);
        }
        if (byText.isNotEmpty) {
          await _markClaimsDirty(task.assistant, 'facts_changed');
          _bumpEpoch();
        }
        final observedEnd = state['end'] as int;
        final observedEndId = state['endId'] as String?;
        final retainTail =
            observedEnd >= end &&
            await _at(task.stream, observedEnd) == observedEndId;
        final nextEnd = retainTail ? observedEnd : end;
        await _put(_taskKey(task.stream), {
          ...state,
          'start': end,
          'anchor': await _at(task.stream, end),
          'end': nextEnd,
          'endId': retainTail ? observedEndId : await _at(task.stream, end),
          'failures': 0,
          'run': null,
          'due': 0,
          'reason': null,
          'finishedAt': end < nextEnd ? null : nowMs,
          'state': end < nextEnd ? 'pending' : 'done',
        });
        if (!stillAllowed()) throw const _WriterCommitRevoked();
        return true;
      });
    } on _WriterCommitRevoked {
      return false;
    } on _WriterCommitRollback {
      return false;
    }
  }

  /// Content-free progress summary over bounded task metadata for the status
  /// view. It never reads prompts, responses or message bodies.
  Future<MemoryWriterProgress> readWriterProgress({
    required String assistantId,
  }) async {
    // Reconcile the §12 gate first so the status view reports a frozen
    // assistant even before the writer loop has run its startup pass. The
    // reconciliation is idempotent and never starts learning.
    final legacyGate = await ensureLegacyMemoryFreeze(assistantId: assistantId);
    const pageSize = 128;
    const maxPages = 4;
    var queued = 0;
    var running = 0;
    var blocked = 0;
    int? lastCompletedMs;
    var cursor = '';
    for (var page = 0; page < maxPages; page++) {
      final rows = await _db
          .customSelect(
            'SELECT key,value FROM chat_storage_meta_rows WHERE key GLOB ? '
            'AND key > ? ORDER BY key LIMIT ?',
            variables: [
              Variable<String>('$_tasks*'),
              Variable<String>(cursor),
              Variable<int>(pageSize),
            ],
          )
          .get();
      if (rows.isEmpty) break;
      for (final row in rows) {
        cursor = row.read<String>('key');
        try {
          final value = jsonDecode(row.read<String>('value'));
          if (value is! Map || value['assistant'] != assistantId) continue;
          final state = value['state'];
          if (state == 'pending') {
            queued++;
          } else if (state == 'running') {
            running++;
          } else if (state == 'blocked') {
            blocked++;
          } else if (state == 'done' && value['reason'] != 'user_skipped') {
            final at = value['finishedAt'];
            if (at is num && at > 0) {
              final ms = at.toInt();
              if (lastCompletedMs == null || ms > lastCompletedMs) {
                lastCompletedMs = ms;
              }
            }
          }
        } catch (_) {
          // Unknown or partial metadata never blocks the status view.
        }
      }
      if (rows.length < pageSize) break;
    }
    final activity = running > 0
        ? MemoryWriterActivity.running
        : blocked > 0
        ? MemoryWriterActivity.blocked
        : queued > 0
        ? MemoryWriterActivity.waiting
        : MemoryWriterActivity.idle;
    final diagnostic = await readConsolidationDiagnostic(assistantId);
    return MemoryWriterProgress(
      activity: activity,
      queued: queued,
      running: running,
      blocked: blocked,
      lastCompletedAt: lastCompletedMs == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(lastCompletedMs, isUtc: true),
      lastOrganizedAt: diagnostic?.at,
      lastOrganizedOutcome: diagnostic?.errorCode,
      legacyFrozen: legacyGate.isFrozen,
      legacyFreezeReason: legacyGate.isFrozen ? legacyGate.reason : '',
    );
  }

  /// Retries or explicitly skips blocked writer tasks for one assistant.
  /// Skipping advances only that window to its recorded end and never deletes
  /// chat messages or saved memory.
  Future<int> resolveBlockedWriterTasks({
    required String assistantId,
    required DateTime now,
    required bool skip,
  }) => _db.transaction(() async {
    // §12: a frozen assistant's blocked task must be revoked rather than
    // retried or marked skipped ("done"); _ensureLegacyGateTx revokes it.
    final legacyGate = await _ensureLegacyGateTx(
      assistantId: assistantId,
      nowMs: now.toUtc().millisecondsSinceEpoch,
    );
    if (legacyGate.isFrozen) return 0;
    final rows = await _db
        .customSelect(
          'SELECT key,value FROM chat_storage_meta_rows WHERE key GLOB ? '
          "AND json_valid(value)=1 AND json_extract(value,'\$.v')=1 "
          "AND json_extract(value,'\$.assistant')=? "
          "AND json_extract(value,'\$.state')='blocked'",
          variables: [
            Variable<String>('$_tasks*'),
            Variable<String>(assistantId),
          ],
        )
        .get();
    var changed = 0;
    for (final row in rows) {
      try {
        final value = jsonDecode(row.read<String>('value'));
        if (value is! Map || value['assistant'] != assistantId) continue;
        final map = value.cast<String, dynamic>();
        if (map['state'] != 'blocked') continue;
        final key = row.read<String>('key');
        if (skip) {
          final end = map['end'];
          final endId = map['endId'];
          if (end is! int || endId is! String || endId.isEmpty) continue;
          await _put(key, {
            ...map,
            'state': 'done',
            'start': end,
            'anchor': endId,
            'run': null,
            'failures': 0,
            'due': 0,
            'reason': 'user_skipped',
            'finishedAt': now.toUtc().millisecondsSinceEpoch,
          });
        } else {
          await _put(key, {
            ...map,
            'state': 'pending',
            'run': null,
            'failures': 0,
            'due': 0,
            'reason': null,
          });
        }
        changed++;
      } catch (_) {
        // Malformed rows cannot be resolved here.
      }
    }
    if (changed > 0) _bumpEpoch();
    return changed;
  });

  /// Rebuilds only the selected authoritative plain-text history before the
  /// active reply. Unselected versions are skipped; attachments, tools or
  /// unknown parts reject the whole projection instead of sending a guess.
  Future<List<Map<String, String>>?> readSelectedTranscript({
    required String stream,
    required String assistant,
    required String activeReply,
  }) async {
    await MessageTimelineIndex(_db).ensureConversation(stream);
    return _db.transaction(() async {
      if (!await _owned(stream, assistant)) return null;
      final rows = await _db
          .customSelect(
            '''
SELECT m.id, m.role, m.is_streaming,
       m.id = ${MessageTimelineIndex.selectedRevision('g')} AS selected
FROM message_rows m LEFT JOIN timeline_group_rows g ON g.conversation_id=m.conversation_id
 AND g.group_id=COALESCE(m.group_id,m.id)
LEFT JOIN timeline_selection_rows s ON s.conversation_id=g.conversation_id AND s.group_id=g.group_id
WHERE m.conversation_id=? ORDER BY m.message_order LIMIT 201
''',
            variables: [Variable<String>(stream)],
          )
          .get();
      if (rows.isEmpty || rows.length > 200) return null;
      final messages = <Map<String, String>>[];
      var found = false;
      for (final row in rows) {
        final id = row.read<String>('id');
        final role = row.read<String>('role');
        if (id == activeReply) {
          if (role != 'assistant' || rows.last.read<String>('id') != id) {
            return null;
          }
          found = true;
          break;
        }
        if (row.readNullable<bool>('selected') != true ||
            row.read<bool>('is_streaming')) {
          continue;
        }
        if (role != 'user' && role != 'assistant') return null;
        final parts = await _db
            .customSelect(
              'SELECT kind,payload FROM message_part_rows WHERE revision_id=? ORDER BY ordinal',
              variables: [Variable<String>(id)],
            )
            .get();
        final text = StringBuffer();
        for (final part in parts) {
          final kind = part.read<String>('kind');
          if (kind == 'text') {
            text.write(part.read<String>('payload'));
          } else if (role == 'assistant' && kind == 'reasoning') {
            continue;
          } else {
            return null;
          }
        }
        final content = text.toString();
        if (content.trim().isNotEmpty) {
          messages.add({'role': role, 'content': content});
        }
      }
      if (!found || messages.isEmpty || messages.last['role'] != 'user') {
        return null;
      }
      return messages;
    });
  }

  /// Safe minimal fallback for an unsupported transcript: only the latest
  /// selected user body before this reply, never unselected cached revisions.
  Future<String?> readLatestUserTurn({
    required String stream,
    required String assistant,
    required String activeReply,
  }) async {
    await MessageTimelineIndex(_db).ensureConversation(stream);
    return _db.transaction(() async {
      if (!await _owned(stream, assistant)) return null;
      final active = await _db
          .customSelect(
            'SELECT message_order FROM message_rows WHERE conversation_id=? AND id=? AND role=\'assistant\'',
            variables: [
              Variable<String>(stream),
              Variable<String>(activeReply),
            ],
          )
          .getSingleOrNull();
      if (active == null) return null;
      final activeOrder = active.read<int>('message_order');
      final rows = await _db
          .customSelect(
            '''
SELECT m.id, m.role, m.is_streaming, m.message_order,
       m.id = ${MessageTimelineIndex.selectedRevision('g')} AS selected
FROM message_rows m LEFT JOIN timeline_group_rows g ON g.conversation_id=m.conversation_id
 AND g.group_id=COALESCE(m.group_id,m.id)
LEFT JOIN timeline_selection_rows s ON s.conversation_id=g.conversation_id AND s.group_id=g.group_id
WHERE m.conversation_id=? AND m.message_order<? ORDER BY m.message_order DESC LIMIT 48
''',
            variables: [Variable<String>(stream), Variable<int>(activeOrder)],
          )
          .get();
      for (final row in rows) {
        if (row.readNullable<bool>('selected') != true) continue;
        if (row.read<String>('role') != 'user' ||
            row.read<bool>('is_streaming')) {
          continue;
        }
        final source = await _source(row.read<String>('id'), stream);
        if (source?.text != null && !source!.oversized) {
          return source.text;
        }
      }
      return null;
    });
  }

  /// R2's isolated positive case. Ambiguous instructions and non-instruction
  /// candidates remain stored for review, never injected. R3 owns publication to
  /// the general recall/tools surfaces and invalidation across restore/copies.
  Future<String?> readIsolatedInstruction({
    required String assistant,
    required DateTime now,
    required bool Function() stillAllowed,
  }) => _db.transaction(() async {
    if (!stillAllowed()) return null;
    final rows = await _db
        .customSelect(
          r'''SELECT value FROM chat_storage_meta_rows WHERE key GLOB ?
      AND json_extract(value,'$.v')=1 AND json_extract(value,'$.kind')='instruction'
      AND COALESCE(json_extract(value,'$.status'),'active')='active' LIMIT 2''',
          variables: [Variable<String>('$_facts${_key(assistant)}.*')],
        )
        .get();
    if (rows.length != 1) return null;
    final item =
        jsonDecode(rows.single.read<String>('value')) as Map<String, dynamic>;
    final until = item['until'] as String?;
    if (item['assistant'] != assistant ||
        (until != null && !DateTime.parse(until).isAfter(now))) {
      return null;
    }
    final text = item['text'] as String;
    if (!isR2WriterSafeText(text)) return null;
    final normalized = text
        .trim()
        .replaceAll(RegExp(r'\s+'), ' ')
        .toLowerCase();
    if (await _get(
          _correctionKey(
            assistant,
            (item['kind'] as String? ?? ''),
            normalized,
          ),
        ) !=
        null) {
      return null;
    }
    for (final ref in item['refs'] as List) {
      final tuple = ref as List;
      final stream = tuple[0] as String;
      final id = tuple[1] as String;
      final stamp = tuple[2] as String;
      if (!await _owned(stream, assistant)) return null;
      if (await _isSourceExcluded(stream, id)) return null;
      final source = await _source(id, stream);
      if (source?.stamp != stamp) return null;
      final selected = await _db
          .customSelect(
            '''SELECT 1 FROM message_rows m JOIN timeline_group_rows g
          ON g.conversation_id=m.conversation_id AND g.group_id=COALESCE(m.group_id,m.id)
          LEFT JOIN timeline_selection_rows s ON s.conversation_id=g.conversation_id AND s.group_id=g.group_id
          WHERE m.id=? AND m.id=${MessageTimelineIndex.selectedRevision('g')}''',
            variables: [Variable<String>(id)],
          )
          .getSingleOrNull();
      if (selected == null) return null;
    }
    return stillAllowed() ? text : null;
  });

  MemoryEngineStatus _status(Object? raw) => switch (raw) {
    null || 'active' => MemoryEngineStatus.active,
    'deleted' => MemoryEngineStatus.deleted,
    'corrected' => MemoryEngineStatus.corrected,
    'forgotten' => MemoryEngineStatus.forgotten,
    'pending' => MemoryEngineStatus.pending,
    _ => MemoryEngineStatus.legacy,
  };

  MemoryEngineFact? _parseFact(String key, Map<String, dynamic> json) {
    if (json['v'] != 1) return null;
    final assistant = json['assistant'];
    final kind = json['kind'];
    final text = json['text'];
    final refs = json['refs'];
    final status = _status(json['status']);
    final revision = json['revision'] is int ? json['revision'] as int : 1;
    if (assistant is! String || kind is! String || refs is! List) return null;
    if (status == MemoryEngineStatus.active &&
        (text is! String || text.isEmpty || refs.isEmpty)) {
      return null;
    }
    final parsedRefs = <MemoryEngineSourceRef>[];
    for (final raw in refs) {
      if (raw is! List || raw.length < 3) return null;
      final stream = raw[0];
      final id = raw[1];
      final stamp = raw[2];
      if (stream is! String || id is! String || stamp is! String) return null;
      parsedRefs.add(
        MemoryEngineSourceRef(stream: stream, messageId: id, revision: stamp),
      );
    }
    DateTime? until;
    final rawUntil = json['until'];
    if (rawUntil != null) {
      if (rawUntil is! String) return null;
      try {
        until = DateTime.parse(rawUntil);
      } catch (_) {
        return null;
      }
    }
    final rawUpdated = json['updatedAt'];
    return MemoryEngineFact(
      id: key,
      assistantId: assistant,
      kind: kind,
      text: text is String ? text : '',
      refs: List.unmodifiable(parsedRefs),
      status: status,
      revision: revision,
      validUntil: until,
      updatedAt: rawUpdated is int
          ? DateTime.fromMillisecondsSinceEpoch(rawUpdated, isUtc: true)
          : rawUpdated is num
          ? DateTime.fromMillisecondsSinceEpoch(rawUpdated.toInt(), isUtc: true)
          : null,
    );
  }

  Future<List<MapEntry<String, Map<String, dynamic>>>> _factRows(
    String assistantId,
  ) async {
    final rows = await _db
        .customSelect(
          'SELECT key,value FROM chat_storage_meta_rows WHERE key GLOB ? ORDER BY key',
          variables: [Variable<String>('$_facts${_key(assistantId)}.*')],
        )
        .get();
    final result = <MapEntry<String, Map<String, dynamic>>>[];
    for (final row in rows) {
      try {
        final value = jsonDecode(row.read<String>('value'));
        if (value is Map) {
          result.add(
            MapEntry(row.read<String>('key'), value.cast<String, dynamic>()),
          );
        }
      } catch (_) {
        // Invalid records are counted by the caller as unknown, never read.
      }
    }
    return result;
  }

  Future<MemoryEngineSourceState> _sourceStateFor(MemoryEngineFact fact) async {
    var state = MemoryEngineSourceState.valid;
    for (final ref in fact.refs) {
      if (!await _owned(ref.stream, fact.assistantId)) {
        return MemoryEngineSourceState.missing;
      }
      final root = await _originRoot(ref.stream, ref.messageId);
      if (root == null) return MemoryEngineSourceState.missing;
      final excluded = await _db
          .customSelect(
            'SELECT 1 FROM chat_storage_meta_rows WHERE key=? LIMIT 1',
            variables: [
              Variable<String>(
                _excludeKey(root['stream']!, root['messageId']!),
              ),
            ],
          )
          .getSingleOrNull();
      if (excluded != null) return MemoryEngineSourceState.excluded;
      final source = await _source(ref.messageId, ref.stream);
      if (source == null) return MemoryEngineSourceState.missing;
      if (source.stamp != ref.revision) return MemoryEngineSourceState.changed;
      final selected = await _db
          .customSelect(
            '''SELECT 1 FROM message_rows m JOIN timeline_group_rows g
          ON g.conversation_id=m.conversation_id AND g.group_id=COALESCE(m.group_id,m.id)
          LEFT JOIN timeline_selection_rows s ON s.conversation_id=g.conversation_id AND s.group_id=g.group_id
          WHERE m.id=? AND m.id=${MessageTimelineIndex.selectedRevision('g')}''',
            variables: [Variable<String>(ref.messageId)],
          )
          .getSingleOrNull();
      if (selected == null) state = MemoryEngineSourceState.changed;
    }
    return state;
  }

  /// Every v2 automatic read goes through this method. It revalidates the
  /// authoritative source each time; nothing is authorized from a cache.
  /// Rows are keyset-paged (128 per page, at most 512 scanned per call) so a
  /// hot request reads a bounded prefix instead of decoding every stored fact.
  Future<MemoryEngineFactRead> readEngineFacts({
    required String assistantId,
    required DateTime now,
    required MemoryEnginePermissions permissions,
    required MemoryEnginePurpose purpose,
    MemoryEnginePolicy policy = const MemoryEnginePolicy(),
    int limit = 64,
  }) async {
    if (permissions.assistantId != assistantId) {
      return const MemoryEngineFactRead(
        usable: [],
        denied: 0,
        unknown: 0,
        totalScanned: 0,
        truncated: false,
      );
    }
    const pageSize = 128;
    const maxRows = 512;
    const maxSourceRefs = 256;
    final usable = <MemoryEngineFact>[];
    var denied = 0;
    var unknown = 0;
    var scanned = 0;
    var rowsRead = 0;
    var pages = 0;
    var truncated = false;
    var cursor = '';
    // Each validated reference is checked at most once per read. Validation is
    // batched per page and capped at 256 unique references; a fact whose
    // references cannot be checked within the cap is never reported as usable.
    final sourceCache = <String, MemoryEngineSourceState>{};
    final validatedRefKeys = <String>{};
    while (usable.length < limit && scanned < maxRows) {
      final rows = await _db
          .customSelect(
            'SELECT key,value FROM chat_storage_meta_rows WHERE key GLOB ? '
            'AND key > ? ORDER BY key LIMIT ?',
            variables: [
              Variable<String>('$_facts${_key(assistantId)}.*'),
              Variable<String>(cursor),
              Variable<int>(pageSize),
            ],
          )
          .get();
      if (rows.isEmpty) break;
      pages++;
      rowsRead += rows.length;
      final decoded = <({String key, MemoryEngineFact? fact})>[];
      for (final row in rows) {
        final key = row.read<String>('key');
        Map<String, dynamic>? value;
        try {
          final raw = jsonDecode(row.read<String>('value'));
          if (raw is Map) value = raw.cast<String, dynamic>();
        } catch (_) {
          value = null;
        }
        final fact = value == null ? null : _parseFact(key, value);
        decoded.add((
          key: key,
          fact: fact == null || fact.assistantId != assistantId ? null : fact,
        ));
      }
      // Defense in depth: a durable correction marker is authoritative even
      // if another writer or merge path left the matching fact row active.
      // Compute the exact marker key for each active fact in this page and
      // check them in bounded batches (one query per 100 markers).
      final correctionKeyByFact = <String, String>{};
      for (final item in decoded) {
        final fact = item.fact;
        if (fact == null || fact.status != MemoryEngineStatus.active) continue;
        final normalized = MemoryEntry.normalizeContent(fact.text);
        if (normalized.isEmpty) continue;
        correctionKeyByFact[item.key] = _correctionKey(
          assistantId,
          fact.kind,
          normalized,
        );
      }
      final suppressed = <String>{};
      if (correctionKeyByFact.isNotEmpty) {
        final presentMarkers = <String>{};
        for (final chunk in _chunks(
          correctionKeyByFact.values.toSet().toList(growable: false),
          100,
        )) {
          final placeholders = List.filled(chunk.length, '?').join(',');
          final markerRows = await _db
              .customSelect(
                'SELECT key FROM chat_storage_meta_rows '
                'WHERE key IN ($placeholders)',
                variables: chunk.map(Variable<String>.new).toList(),
              )
              .get();
          for (final row in markerRows) {
            presentMarkers.add(row.read<String>('key'));
          }
        }
        for (final entry in correctionKeyByFact.entries) {
          if (presentMarkers.contains(entry.value)) suppressed.add(entry.key);
        }
      }
      final needed =
          <String, ({String stream, String messageId, String revision})>{};
      for (final item in decoded) {
        final fact = item.fact;
        if (fact == null ||
            fact.status != MemoryEngineStatus.active ||
            suppressed.contains(item.key)) {
          continue;
        }
        final fresh =
            <String, ({String stream, String messageId, String revision})>{};
        var overBudget = false;
        for (final ref in fact.refs) {
          final refKey =
              '${ref.stream}\u0000${ref.messageId}\u0000${ref.revision}';
          if (sourceCache.containsKey(refKey) ||
              needed.containsKey(refKey) ||
              fresh.containsKey(refKey)) {
            continue;
          }
          if (validatedRefKeys.length + needed.length + fresh.length >=
              maxSourceRefs) {
            overBudget = true;
            break;
          }
          fresh[refKey] = (
            stream: ref.stream,
            messageId: ref.messageId,
            revision: ref.revision,
          );
        }
        if (overBudget) break;
        needed.addAll(fresh);
      }
      if (needed.isNotEmpty) {
        final fetched = await _sourceStatesForRefs(assistantId, needed);
        sourceCache.addAll(fetched);
        validatedRefKeys.addAll(needed.keys);
      }
      var stop = false;
      for (final item in decoded) {
        final fact = item.fact;
        if (suppressed.contains(item.key)) {
          // Matches a durable correction marker, so it is never usable and
          // never reported as evidence even though its row says active.
          scanned++;
          cursor = item.key;
          denied++;
          continue;
        }
        var sourceState = MemoryEngineSourceState.valid;
        var missingSource = false;
        if (fact != null && fact.status == MemoryEngineStatus.active) {
          for (final ref in fact.refs) {
            final refKey =
                '${ref.stream}\u0000${ref.messageId}\u0000${ref.revision}';
            final state = sourceCache[refKey];
            if (state == null) {
              missingSource = true;
              break;
            }
            if (state == MemoryEngineSourceState.missing ||
                state == MemoryEngineSourceState.excluded) {
              sourceState = state;
              break;
            }
            if (state == MemoryEngineSourceState.changed) {
              sourceState = MemoryEngineSourceState.changed;
            }
          }
        }
        if (missingSource) {
          // A reference budget boundary must stop conservatively rather than
          // evaluate a policy decision with unverified sources.
          truncated = true;
          stop = true;
          break;
        }
        scanned++;
        cursor = item.key;
        if (fact == null) {
          unknown++;
          continue;
        }
        final access = policy.evaluate(
          MemoryAccessRequest(
            permissions: permissions,
            purpose: purpose,
            scope: MemoryEngineScope.assistant,
            targetAssistantId: fact.assistantId,
            status: fact.status,
            sourceState: sourceState,
            now: now,
            validUntil: fact.validUntil,
            evidenceKnown:
                fact.status != MemoryEngineStatus.active ||
                isR2WriterSafeText(fact.text),
          ),
        );
        if (!access.usable) {
          if (access.kind == MemoryAccessKind.unknown) {
            unknown++;
          } else {
            denied++;
          }
          continue;
        }
        if (usable.length >= limit) {
          truncated = true;
          break;
        }
        usable.add(fact);
      }
      if (stop) break;
      if (usable.length >= limit) {
        if (rows.length == pageSize) truncated = true;
        break;
      }
      if (rows.length < pageSize) break;
    }
    if (scanned >= maxRows && usable.length < limit) truncated = true;
    return MemoryEngineFactRead(
      usable: List.unmodifiable(usable),
      denied: denied,
      unknown: unknown,
      totalScanned: scanned,
      truncated: truncated,
      rowsRead: rowsRead,
      pages: pages,
    );
  }

  /// Validates many fact references with a fixed number of SQL round trips
  /// instead of five queries per reference. Results are scoped to the read
  /// that requested them and never persisted or reused across mutations.
  Future<Map<String, MemoryEngineSourceState>> _sourceStatesForRefs(
    String assistantId,
    Map<String, ({String stream, String messageId, String revision})> refs,
  ) async {
    final result = <String, MemoryEngineSourceState>{};
    if (refs.isEmpty) return result;
    final pairInfo = <String, ({String stream, String messageId})>{};
    final refPair = <String, String>{};
    for (final entry in refs.entries) {
      final pair = '${entry.value.stream}\u0000${entry.value.messageId}';
      refPair[entry.key] = pair;
      pairInfo[pair] = (
        stream: entry.value.stream,
        messageId: entry.value.messageId,
      );
    }
    final sortedPairs = pairInfo.keys.toList(growable: false);

    final streams = pairInfo.values.map((p) => p.stream).toSet().toList();
    final ownedStreams = <String>{};
    for (final chunk in _chunks(streams, 200)) {
      final placeholders = List.filled(chunk.length, '?').join(',');
      final rows = await _db
          .customSelect(
            'SELECT id, assistant_id FROM conversation_rows '
            'WHERE id IN ($placeholders)',
            variables: chunk.map(Variable<String>.new).toList(),
          )
          .get();
      for (final row in rows) {
        final owner = row.readNullable<String>('assistant_id');
        if (owner == null || owner == assistantId) {
          ownedStreams.add(row.read<String>('id'));
        }
      }
    }

    final rawExtras = <String, String?>{};
    for (final chunk in _chunks(sortedPairs, 80)) {
      final where = List.filled(
        chunk.length,
        '(conversation_id=? AND id=?)',
      ).join(' OR ');
      final vars = <Variable<Object>>[];
      for (final pair in chunk) {
        final info = pairInfo[pair]!;
        vars.add(Variable<String>(info.stream));
        vars.add(Variable<String>(info.messageId));
      }
      final rows = await _db
          .customSelect(
            'SELECT conversation_id, id, extras_json FROM message_rows '
            'WHERE $where',
            variables: vars,
          )
          .get();
      for (final row in rows) {
        final stream = row.read<String>('conversation_id');
        final id = row.read<String>('id');
        rawExtras['$stream\u0000$id'] = row.readNullable<String>('extras_json');
      }
    }
    final roots = <String, Map<String, String>?>{};
    final excludeKeyForPair = <String, String>{};
    final exclusionKeys = <String>{};
    for (final pair in sortedPairs) {
      final info = pairInfo[pair]!;
      final root = rawExtras.containsKey(pair)
          ? _rootFromExtras(info.stream, info.messageId, rawExtras[pair])
          : null;
      roots[pair] = root;
      if (root != null) {
        final rootStream = root['stream']!;
        final rootMessage = root['messageId']!;
        final exclusionKey = _excludeKey(rootStream, rootMessage);
        excludeKeyForPair[pair] = exclusionKey;
        exclusionKeys.add(exclusionKey);
      }
    }
    final excludedKeys = <String>{};
    final exclusionList = exclusionKeys.toList(growable: false);
    for (final chunk in _chunks(exclusionList, 200)) {
      final placeholders = List.filled(chunk.length, '?').join(',');
      final rows = await _db
          .customSelect(
            'SELECT key FROM chat_storage_meta_rows WHERE key IN ($placeholders)',
            variables: chunk.map(Variable<String>.new).toList(),
          )
          .get();
      for (final row in rows) {
        excludedKeys.add(row.read<String>('key'));
      }
    }
    final excludedPairs = <String>{};
    for (final pair in sortedPairs) {
      final exclusionKey = excludeKeyForPair[pair];
      if (exclusionKey != null && excludedKeys.contains(exclusionKey)) {
        excludedPairs.add(pair);
      }
    }

    final sourcePairs = sortedPairs
        .where((pair) {
          final info = pairInfo[pair]!;
          return ownedStreams.contains(info.stream) &&
              roots[pair] != null &&
              !excludedPairs.contains(pair);
        })
        .toList(growable: false);
    final sourceStamps = <String, String>{};
    for (final chunk in _chunks(sourcePairs, 40)) {
      final where = List.filled(
        chunk.length,
        '(m.conversation_id=? AND m.id=?)',
      ).join(' OR ');
      final vars = <Variable<Object>>[];
      for (final pair in chunk) {
        final info = pairInfo[pair]!;
        vars.add(Variable<String>(info.stream));
        vars.add(Variable<String>(info.messageId));
      }
      final rows = await _db.customSelect('''
SELECT m.conversation_id AS stream_key, m.id, COALESCE(m.updated_at,m.timestamp) AS rev,
 p.updated_at AS part_rev, p.part_id,
 CASE WHEN length(p.payload)<=6000 AND length(CAST(p.payload AS BLOB))<=24000
      THEN p.payload END AS body
FROM message_rows m JOIN message_part_rows p ON p.revision_id=m.id AND p.ordinal=0
WHERE ($where)
  AND m.role='user' AND m.is_streaming=0
  AND m.sender_id IS NULL AND m.extras_json='{}' AND p.kind='text'
  AND NOT EXISTS(SELECT 1 FROM message_part_rows x WHERE x.revision_id=m.id AND x.ordinal<>0)
''', variables: vars).get();
      for (final row in rows) {
        final stream = row.read<String>('stream_key');
        final id = row.read<String>('id');
        sourceStamps['$stream\u0000$id'] = _digest([
          id,
          row.read<int>('rev'),
          row.read<int>('part_rev'),
          row.read<int>('part_id'),
          row.readNullable<String>('body'),
        ]);
      }
    }

    final selectedPairs = <String>{};
    final foundPairs = sourcePairs
        .where((pair) => sourceStamps.containsKey(pair))
        .toList(growable: false);
    for (final chunk in _chunks(foundPairs, 80)) {
      final where = List.filled(
        chunk.length,
        '(m.conversation_id=? AND m.id=?)',
      ).join(' OR ');
      final vars = <Variable<Object>>[];
      for (final pair in chunk) {
        final info = pairInfo[pair]!;
        vars.add(Variable<String>(info.stream));
        vars.add(Variable<String>(info.messageId));
      }
      final rows = await _db.customSelect(
        '''SELECT m.conversation_id AS stream_key, m.id FROM message_rows m
JOIN timeline_group_rows g
  ON g.conversation_id=m.conversation_id AND g.group_id=COALESCE(m.group_id,m.id)
LEFT JOIN timeline_selection_rows s
  ON s.conversation_id=g.conversation_id AND s.group_id=g.group_id
WHERE ($where) AND m.id=${MessageTimelineIndex.selectedRevision('g')}''',
        variables: vars,
      ).get();
      for (final row in rows) {
        selectedPairs.add(
          '${row.read<String>('stream_key')}\u0000${row.read<String>('id')}',
        );
      }
    }

    for (final entry in refs.entries) {
      final ref = entry.value;
      final pair = refPair[entry.key]!;
      MemoryEngineSourceState state;
      if (!ownedStreams.contains(ref.stream) || roots[pair] == null) {
        state = MemoryEngineSourceState.missing;
      } else if (excludedPairs.contains(pair)) {
        state = MemoryEngineSourceState.excluded;
      } else if (!sourceStamps.containsKey(pair)) {
        state = MemoryEngineSourceState.missing;
      } else {
        state = MemoryEngineSourceState.valid;
        if (sourceStamps[pair] != ref.revision ||
            !selectedPairs.contains(pair)) {
          state = MemoryEngineSourceState.changed;
        }
      }
      result[entry.key] = state;
    }
    return result;
  }

  Iterable<List<T>> _chunks<T>(List<T> items, int size) sync* {
    for (var start = 0; start < items.length; start += size) {
      final end = start + size > items.length ? items.length : start + size;
      yield items.sublist(start, end);
    }
  }

  Future<bool> isSourceExcluded(String stream, String messageId) =>
      _isSourceExcluded(stream, messageId);

  /// Verifiable origin root of one message, or null when the message has no
  /// trustworthy identity (missing row, unknown marker or malformed extras).
  /// Callers must not treat a null root as an independent local source.
  Future<({String stream, String messageId})?> sourceRoot(
    String stream,
    String messageId,
  ) async {
    final root = await _originRoot(stream, messageId);
    if (root == null) return null;
    return (stream: root['stream']!, messageId: root['messageId']!);
  }

  /// Whether any source root of this conversation has been excluded. Used by
  /// search tools to avoid returning a conversation summary derived from a
  /// conversation that contains excluded material.
  Future<bool> hasStreamExclusions(String stream) async {
    final row = await _db
        .customSelect(
          'SELECT 1 FROM chat_storage_meta_rows WHERE key GLOB ? LIMIT 1',
          variables: [Variable<String>('$_excluded${_key(stream)}.*')],
        )
        .getSingleOrNull();
    return row != null;
  }

  /// A forget target is owned only when both its conversation and (if present)
  /// its lineage root belong to the requesting assistant. Missing rows remain
  /// visible to preview as unresolved instead of authorizing another owner.
  Future<bool> isTargetOwnedBy(
    MemoryEngineExclusionTarget target,
    String assistantId,
  ) async {
    if (!await _owned(target.stream, assistantId)) return false;
    final root = await _originRoot(target.stream, target.messageId);
    if (root == null) return true;
    return _owned(root['stream']!, assistantId);
  }

  Future<MemoryEngineControlResult> deleteFact({
    required String key,
    required String assistantId,
    required int expectedRevision,
    required DateTime now,
  }) => _db.transaction(() async {
    final current = await _get(key);
    if (current == null ||
        current['v'] != 1 ||
        current['assistant'] != assistantId) {
      return const MemoryEngineControlResult(
        MemoryEngineControlStatus.notFound,
      );
    }
    final status = _status(current['status']);
    if (status != MemoryEngineStatus.active) {
      final currentRevision = current['revision'] is int
          ? current['revision'] as int
          : 1;
      if (currentRevision != expectedRevision) {
        return const MemoryEngineControlResult(
          MemoryEngineControlStatus.conflict,
        );
      }
      return const MemoryEngineControlResult(
        MemoryEngineControlStatus.notFound,
      );
    }
    if ((current['revision'] as int? ?? 1) != expectedRevision) {
      return const MemoryEngineControlResult(
        MemoryEngineControlStatus.conflict,
      );
    }
    final revision = expectedRevision + 1;
    await _put(key, {
      'v': 1,
      'assistant': assistantId,
      'kind': current['kind'],
      'refs': current['refs'] ?? const [],
      'status': 'deleted',
      'revision': revision,
      'deletedAt': now.toUtc().millisecondsSinceEpoch,
    });
    await _markClaimsDirty(assistantId, 'fact_removed');
    _bumpEpoch();
    return MemoryEngineControlResult(
      MemoryEngineControlStatus.applied,
      revision: revision,
      affected: 1,
    );
  });

  Future<MemoryEngineControlResult> correctFact({
    required String key,
    required String assistantId,
    required int expectedRevision,
    required DateTime now,
  }) => _db.transaction(
    () => _correctFactInTransaction(
      key: key,
      assistantId: assistantId,
      expectedRevision: expectedRevision,
      now: now,
    ),
  );

  Future<MemoryEngineControlResult> _correctFactInTransaction({
    required String key,
    required String assistantId,
    required int expectedRevision,
    required DateTime now,
  }) async {
    final current = await _get(key);
    if (current == null ||
        current['v'] != 1 ||
        current['assistant'] != assistantId) {
      return const MemoryEngineControlResult(
        MemoryEngineControlStatus.notFound,
      );
    }
    if (_status(current['status']) != MemoryEngineStatus.active) {
      final currentRevision = current['revision'] is int
          ? current['revision'] as int
          : 1;
      if (currentRevision != expectedRevision) {
        return const MemoryEngineControlResult(
          MemoryEngineControlStatus.conflict,
        );
      }
      return const MemoryEngineControlResult(
        MemoryEngineControlStatus.notFound,
      );
    }
    if ((current['revision'] as int? ?? 1) != expectedRevision) {
      return const MemoryEngineControlResult(
        MemoryEngineControlStatus.conflict,
      );
    }
    final kind = current['kind'];
    final text = current['text'];
    if (kind is! String || text is! String) {
      return const MemoryEngineControlResult(MemoryEngineControlStatus.denied);
    }
    final revision = expectedRevision + 1;
    final normalized = text
        .trim()
        .replaceAll(RegExp(r'\s+'), ' ')
        .toLowerCase();
    await _put(_correctionKey(assistantId, kind, normalized), {
      'v': 1,
      'assistant': assistantId,
      'kind': kind,
      'at': now.toUtc().millisecondsSinceEpoch,
    });
    await _put(key, {
      'v': 1,
      'assistant': assistantId,
      'kind': kind,
      'refs': current['refs'] ?? const [],
      'status': 'corrected',
      'revision': revision,
      'correctedAt': now.toUtc().millisecondsSinceEpoch,
    });
    await _markClaimsDirty(assistantId, 'fact_removed');
    _bumpEpoch();
    return MemoryEngineControlResult(
      MemoryEngineControlStatus.applied,
      revision: revision,
      affected: 1,
    );
  }

  String _correctionOperationKey(String operationId) =>
      '$_correctionOperationPrefix$operationId';
  String _correctionDoneKey(String operationId) =>
      '$_correctionDonePrefix$operationId';

  /// Parks one active fact as `pending` and writes a durable cross-store
  /// correction journal in the same SQLite transaction. The pending fact is
  /// hidden from every read/claim until [completeFactCorrectionOperation]
  /// atomically retires it after the manual replacement exists. Repeating
  /// the same request returns the existing journal id idempotently.
  Future<({MemoryEngineControlStatus status, String? operationId})>
  beginFactCorrectionOperation({
    required String assistantId,
    required String key,
    required int expectedRevision,
    required String replacement,
    required MemoryScope replacementScope,
    String? replacementAssistantId,
    String? reviewId,
    required DateTime now,
  }) => _db.transaction(() async {
    if (!key.startsWith('$_facts${_key(assistantId)}.') ||
        replacement.trim().isEmpty) {
      return (status: MemoryEngineControlStatus.denied, operationId: null);
    }
    final opId = _digest([
      assistantId,
      key,
      expectedRevision,
      replacement,
      replacementScope.name,
      replacementAssistantId,
    ]);
    final opKey = _correctionOperationKey(opId);
    final existingOp = await _get(opKey);
    if (existingOp != null) {
      if (existingOp['v'] != 1 ||
          existingOp['assistant'] != assistantId ||
          existingOp['factKey'] != key) {
        return (status: MemoryEngineControlStatus.denied, operationId: null);
      }
      return (status: MemoryEngineControlStatus.applied, operationId: opId);
    }
    final current = await _get(key);
    if (current == null ||
        current['v'] != 1 ||
        current['assistant'] != assistantId) {
      return (status: MemoryEngineControlStatus.notFound, operationId: null);
    }
    if (_status(current['status']) != MemoryEngineStatus.active) {
      final currentRevision = current['revision'] is int
          ? current['revision'] as int
          : 1;
      return (
        status: currentRevision != expectedRevision
            ? MemoryEngineControlStatus.conflict
            : MemoryEngineControlStatus.notFound,
        operationId: null,
      );
    }
    if ((current['revision'] as int? ?? 1) != expectedRevision) {
      return (status: MemoryEngineControlStatus.conflict, operationId: null);
    }
    final kind = current['kind'];
    final text = current['text'];
    if (kind is! String || text is! String) {
      return (status: MemoryEngineControlStatus.denied, operationId: null);
    }
    await _put(opKey, {
      'v': 1,
      'operationId': opId,
      'targetKind': 'fact',
      'assistant': assistantId,
      'factKey': key,
      'expectedRevision': expectedRevision,
      'replacement': replacement,
      'replacementScope': replacementScope.name,
      'replacementAssistantId': replacementAssistantId,
      'reviewId': reviewId,
      'at': now.toUtc().millisecondsSinceEpoch,
      'previousFact': current,
    });
    await _put(key, {
      ...current,
      'status': 'pending',
      'pendingOperation': opId,
    });
    _bumpEpoch();
    return (status: MemoryEngineControlStatus.applied, operationId: opId);
  });

  /// Same durable cross-store journal for adopting a conflicting inferred
  /// claim: the claim is parked archived (already non-injectable) and only
  /// atomically corrected/archived after the manual replacement exists.
  Future<({MemoryEngineControlStatus status, String? operationId})>
  beginClaimArchiveOperation({
    required String assistantId,
    required String claimKey,
    required int expectedRevision,
    required String replacement,
    required MemoryScope replacementScope,
    String? replacementAssistantId,
    String? reviewId,
    required DateTime now,
  }) => _db.transaction(() async {
    if (!claimKey.startsWith('$_claims${_key(assistantId)}.') ||
        replacement.trim().isEmpty) {
      return (status: MemoryEngineControlStatus.denied, operationId: null);
    }
    final opId = _digest([
      'claim',
      assistantId,
      claimKey,
      expectedRevision,
      replacement,
      replacementScope.name,
      replacementAssistantId,
    ]);
    final opKey = _correctionOperationKey(opId);
    final existingOp = await _get(opKey);
    if (existingOp != null) {
      if (existingOp['v'] != 1 ||
          existingOp['assistant'] != assistantId ||
          existingOp['factKey'] != claimKey) {
        return (status: MemoryEngineControlStatus.denied, operationId: null);
      }
      return (status: MemoryEngineControlStatus.applied, operationId: opId);
    }
    final current = await _get(claimKey);
    final claim = current == null ? null : _parseClaim(claimKey, current);
    if (claim == null || claim.assistantId != assistantId) {
      return (status: MemoryEngineControlStatus.notFound, operationId: null);
    }
    if (claim.revision != expectedRevision) {
      return (status: MemoryEngineControlStatus.conflict, operationId: null);
    }
    if (claim.status != MemoryClaimStatus.active) {
      return (status: MemoryEngineControlStatus.notFound, operationId: null);
    }
    await _put(opKey, {
      'v': 1,
      'operationId': opId,
      'targetKind': 'claim',
      'assistant': assistantId,
      'factKey': claimKey,
      'expectedRevision': expectedRevision,
      'replacement': replacement,
      'replacementScope': replacementScope.name,
      'replacementAssistantId': replacementAssistantId,
      'reviewId': reviewId,
      'at': now.toUtc().millisecondsSinceEpoch,
      'previousFact': current,
    });
    await _put(claimKey, {
      ...current!,
      'status': 'archived',
      'pendingOperation': opId,
      'archiveReason': 'pending_manual',
    });
    _bumpEpoch();
    return (status: MemoryEngineControlStatus.applied, operationId: opId);
  });

  /// Cancels one parked cross-store correction during source exclusion.
  /// Erases the journal (which contains the old body), its related inert
  /// review, and leaves a content-free receipt so foreground recovery can
  /// remove an operation-owned manual entry that is still unedited. The
  /// forgotten target itself is never restored.
  Future<void> _cancelCorrectionForExclusion({
    required String operationId,
    required String fallbackAssistantId,
    required String fallbackFactKey,
    required int nowMs,
  }) async {
    if (operationId.isEmpty) return;
    final journal = await _get(_correctionOperationKey(operationId));
    final valid = journal != null && journal['v'] == 1;
    final reviewId = valid ? journal['reviewId'] : null;
    final replacement = valid ? journal['replacement'] : null;
    final assistant = valid && journal['assistant'] is String
        ? journal['assistant'] as String
        : fallbackAssistantId;
    final factKey = valid && journal['factKey'] is String
        ? journal['factKey'] as String
        : fallbackFactKey;
    final targetKind = valid && journal['targetKind'] is String
        ? journal['targetKind'] as String
        : 'fact';
    if (valid) {
      if (reviewId is String &&
          reviewId.startsWith('$_review${_key(assistant)}.')) {
        await _db.customStatement(
          'DELETE FROM chat_storage_meta_rows WHERE key=?',
          [reviewId],
        );
      }
      await _db.customStatement(
        'DELETE FROM chat_storage_meta_rows WHERE key=?',
        [_correctionOperationKey(operationId)],
      );
    }
    if (replacement is String) {
      final scope = valid && journal['replacementScope'] is String
          ? journal['replacementScope'] as String
          : 'assistant';
      final replacementAssistant = valid
          ? journal['replacementAssistantId']
          : null;
      await _put('$_correctionCancelPrefix$operationId', {
        'v': 1,
        'operationId': operationId,
        'assistant': assistant,
        'factKey': factKey,
        'targetKind': targetKind,
        'replacementDigest': sha256
            .convert(utf8.encode(replacement))
            .toString(),
        'replacementScope': scope,
        'replacementAssistantId': replacementAssistant is String
            ? replacementAssistant
            : null,
        'at': nowMs,
      });
    }
  }

  /// Bounded list of content-free cancellation receipts. Recovery uses the
  /// digest to remove only an unedited operation-owned manual entry.
  Future<List<Map<String, dynamic>>> listCancelledCorrectionOperations({
    int limit = 16,
  }) async {
    if (limit <= 0) return const [];
    final capped = limit > 32 ? 32 : limit;
    final rows = await _db
        .customSelect(
          'SELECT key FROM chat_storage_meta_rows WHERE key GLOB ? '
          'ORDER BY key LIMIT ?',
          variables: [
            Variable<String>('$_correctionCancelPrefix*'),
            Variable<int>(capped),
          ],
        )
        .get();
    final result = <Map<String, dynamic>>[];
    for (final row in rows) {
      final key = row.read<String>('key');
      final operationId = key.substring(_correctionCancelPrefix.length);
      final value = await _get(key);
      if (value == null ||
          value['v'] != 1 ||
          value['operationId'] != operationId ||
          operationId.isEmpty ||
          value['assistant'] is! String ||
          value['assistant'].toString().isEmpty ||
          value['replacementDigest'] is! String ||
          value['replacementScope'] is! String) {
        continue;
      }
      final scope = value['replacementScope'];
      if (scope != 'assistant' && scope != 'global') continue;
      final replacementAssistant = value['replacementAssistantId'];
      if (replacementAssistant != null && replacementAssistant is! String) {
        continue;
      }
      result.add(Map<String, dynamic>.unmodifiable(value));
    }
    return List.unmodifiable(result);
  }

  Future<void> deleteCorrectionCancellation(String operationId) =>
      _db.customStatement('DELETE FROM chat_storage_meta_rows WHERE key=?', [
        '$_correctionCancelPrefix$operationId',
      ]);

  Future<Map<String, dynamic>?> _correctionOperation(String operationId) async {
    if (operationId.isEmpty) return null;
    final journal = await _get(_correctionOperationKey(operationId));
    if (journal == null ||
        journal['v'] != 1 ||
        journal['operationId'] != operationId ||
        journal['assistant'] is! String ||
        journal['factKey'] is! String ||
        journal['expectedRevision'] is! int ||
        journal['replacement'] is! String ||
        journal['replacementScope'] is! String ||
        journal['previousFact'] is! Map) {
      return null;
    }
    return journal;
  }

  Future<MemoryEngineControlResult> completeFactCorrectionOperation({
    required String operationId,
    required DateTime now,
  }) => _db.transaction(() async {
    final journal = await _correctionOperation(operationId);
    if (journal == null) {
      return const MemoryEngineControlResult(
        MemoryEngineControlStatus.notFound,
      );
    }
    final assistantId = journal['assistant'] as String;
    final key = journal['factKey'] as String;
    final expectedRevision = journal['expectedRevision'] as int;
    final opKey = _correctionOperationKey(operationId);
    final reviewId = journal['reviewId'];
    Future<void> clearReview() async {
      if (reviewId is String && reviewId.isNotEmpty) {
        await _db.customStatement(
          'DELETE FROM chat_storage_meta_rows WHERE key=?',
          [reviewId],
        );
      }
    }

    Future<void> recordDone(int revision) =>
        _put(_correctionDoneKey(operationId), {
          'v': 1,
          'operationId': operationId,
          'assistant': assistantId,
          'revision': revision,
          'at': now.toUtc().millisecondsSinceEpoch,
        });

    if (journal['targetKind'] == 'claim') {
      final current = await _get(key);
      final nowMs = now.toUtc().millisecondsSinceEpoch;
      if (current == null) {
        await recordDone(expectedRevision + 1);
        await clearReview();
        await _db.customStatement(
          'DELETE FROM chat_storage_meta_rows WHERE key=?',
          [opKey],
        );
        _bumpEpoch();
        return MemoryEngineControlResult(
          MemoryEngineControlStatus.applied,
          revision: expectedRevision + 1,
          affected: 1,
        );
      }
      if (current['assistant'] != assistantId) {
        return const MemoryEngineControlResult(
          MemoryEngineControlStatus.conflict,
        );
      }
      final pendingCurrent =
          current['status'] == 'archived' &&
          current['pendingOperation'] == operationId;
      final alreadyCompleted =
          current['status'] == 'archived' &&
          current['archiveReason'] == 'user_corrected' &&
          current['lastCorrectionOperation'] == operationId &&
          current['revision'] is int &&
          (current['revision'] as int) >= expectedRevision + 1;
      if (alreadyCompleted) {
        await recordDone(current['revision'] as int);
        await clearReview();
        await _db.customStatement(
          'DELETE FROM chat_storage_meta_rows WHERE key=?',
          [opKey],
        );
        _bumpEpoch();
        return MemoryEngineControlResult(
          MemoryEngineControlStatus.applied,
          revision: current['revision'] as int,
          affected: 1,
        );
      }
      if (!pendingCurrent ||
          (current['revision'] as int? ?? 1) != expectedRevision) {
        return const MemoryEngineControlResult(
          MemoryEngineControlStatus.conflict,
        );
      }
      final previousClaim = journal['previousFact'] as Map;
      final statement = previousClaim['statement'];
      if (statement is! String) {
        return const MemoryEngineControlResult(
          MemoryEngineControlStatus.denied,
        );
      }
      await _recordClaimCorrection(assistantId, statement);
      final next = Map<String, dynamic>.from(current)
        ..remove('pendingOperation')
        ..addAll({
          'status': 'archived',
          'revision': expectedRevision + 1,
          'archivedAt': nowMs,
          'archiveReason': 'user_corrected',
          'supersededBy': 'review_manual',
          'lastCorrectionOperation': operationId,
        });
      await _put(key, next);
      await recordDone(expectedRevision + 1);
      await clearReview();
      await _db.customStatement(
        'DELETE FROM chat_storage_meta_rows WHERE key=?',
        [opKey],
      );
      _bumpEpoch();
      return MemoryEngineControlResult(
        MemoryEngineControlStatus.applied,
        revision: expectedRevision + 1,
        affected: 1,
      );
    }
    final current = await _get(key);
    if (current == null) {
      // An explicit clear removed the automatic target while preserving the
      // user's manual replacement; finish without recreating anything.
      await recordDone(expectedRevision + 1);
      await clearReview();
      await _db.customStatement(
        'DELETE FROM chat_storage_meta_rows WHERE key=?',
        [opKey],
      );
      _bumpEpoch();
      return MemoryEngineControlResult(
        MemoryEngineControlStatus.applied,
        revision: expectedRevision + 1,
        affected: 1,
      );
    }
    if (current['assistant'] != assistantId) {
      return const MemoryEngineControlResult(
        MemoryEngineControlStatus.conflict,
      );
    }
    if (_status(current['status']) == MemoryEngineStatus.corrected) {
      if (current['lastCorrectionOperation'] != operationId) {
        return const MemoryEngineControlResult(
          MemoryEngineControlStatus.conflict,
        );
      }
      final doneRevision = current['revision'] is int
          ? current['revision'] as int
          : expectedRevision + 1;
      await recordDone(doneRevision);
      await clearReview();
      await _db.customStatement(
        'DELETE FROM chat_storage_meta_rows WHERE key=?',
        [opKey],
      );
      _bumpEpoch();
      return MemoryEngineControlResult(
        MemoryEngineControlStatus.applied,
        revision: doneRevision,
        affected: 1,
      );
    }
    if (_status(current['status']) != MemoryEngineStatus.pending ||
        current['pendingOperation'] != operationId ||
        (current['revision'] as int? ?? 1) != expectedRevision) {
      return const MemoryEngineControlResult(
        MemoryEngineControlStatus.conflict,
      );
    }
    final previousFact = journal['previousFact'] as Map;
    final kind = current['kind'] is String
        ? current['kind'] as String
        : previousFact['kind'] is String
        ? previousFact['kind'] as String
        : null;
    final text = current['text'] is String
        ? current['text'] as String
        : previousFact['text'] is String
        ? previousFact['text'] as String
        : null;
    if (kind == null || text == null) {
      return const MemoryEngineControlResult(MemoryEngineControlStatus.denied);
    }
    final revision = expectedRevision + 1;
    final normalized = text
        .trim()
        .replaceAll(RegExp(r'\s+'), ' ')
        .toLowerCase();
    await _put(_correctionKey(assistantId, kind, normalized), {
      'v': 1,
      'assistant': assistantId,
      'kind': kind,
      'at': now.toUtc().millisecondsSinceEpoch,
    });
    final refs = current['refs'] ?? previousFact['refs'] ?? const [];
    await _put(key, {
      'v': 1,
      'assistant': assistantId,
      'kind': kind,
      'refs': refs,
      'status': 'corrected',
      'revision': revision,
      'correctedAt': now.toUtc().millisecondsSinceEpoch,
      'lastCorrectionOperation': operationId,
    });
    await recordDone(revision);
    await clearReview();
    await _db.customStatement(
      'DELETE FROM chat_storage_meta_rows WHERE key=?',
      [opKey],
    );
    await _markClaimsDirty(assistantId, 'fact_removed');
    _bumpEpoch();
    return MemoryEngineControlResult(
      MemoryEngineControlStatus.applied,
      revision: revision,
      affected: 1,
    );
  });

  /// Returns the target revision when [operationId] already committed its
  /// correction on [key]. Concurrent recovery attempts can therefore recognize
  /// an idempotent completion after the journal row was deleted instead of
  /// mistaking it for a failed/absent operation and rolling back the manual.
  Future<int?> completedCorrectionRevision({
    required String key,
    required String operationId,
  }) async {
    if (operationId.isEmpty) return null;
    final receipt = await _get(_correctionDoneKey(operationId));
    if (receipt != null &&
        receipt['v'] == 1 &&
        receipt['operationId'] == operationId &&
        receipt['revision'] is int &&
        (receipt['revision'] as int) >= 1) {
      return receipt['revision'] as int;
    }
    final current = await _get(key);
    if (current == null ||
        current['v'] != 1 ||
        current['lastCorrectionOperation'] != operationId) {
      return null;
    }
    final revision = current['revision'];
    return revision is int && revision >= 1 ? revision : 1;
  }

  /// Restores the exact previous fact and removes the journal after a failed
  /// manual-replacement write. Completed corrections are left completed.
  Future<bool> abortFactCorrectionOperation({required String operationId}) =>
      _db.transaction(() async {
        final journal = await _correctionOperation(operationId);
        if (journal == null) return false;
        final key = journal['factKey'] as String;
        final current = await _get(key);
        final opKey = _correctionOperationKey(operationId);
        final isClaim = journal['targetKind'] == 'claim';
        if (isClaim) {
          if (current != null &&
              current['status'] == 'archived' &&
              current['pendingOperation'] == operationId) {
            final previous = journal['previousFact'];
            if (previous is Map) {
              await _put(key, Map<String, dynamic>.from(previous));
            }
          } else if (current != null &&
              current['pendingOperation'] != null &&
              current['pendingOperation'] != operationId) {
            return false;
          }
        } else if (current != null &&
            current['status'] == 'pending' &&
            current['pendingOperation'] == operationId) {
          final previous = journal['previousFact'];
          if (previous is Map) {
            await _put(key, Map<String, dynamic>.from(previous));
          }
        } else if (current != null &&
            current['status'] == 'pending' &&
            current['pendingOperation'] != operationId) {
          return false;
        }
        await _db.customStatement(
          'DELETE FROM chat_storage_meta_rows WHERE key=?',
          [opKey],
        );
        _bumpEpoch();
        return true;
      });

  /// Bounded list of unfinished correction journals for foreground recovery.
  Future<List<MemoryPendingFactCorrection>> listPendingFactCorrections({
    int limit = 16,
  }) async {
    if (limit <= 0) return const [];
    final capped = limit > 32 ? 32 : limit;
    final rows = await _db
        .customSelect(
          'SELECT key,value FROM chat_storage_meta_rows WHERE key GLOB ? ORDER BY key LIMIT ?',
          variables: [
            Variable<String>('$_correctionOperationPrefix*'),
            Variable<int>(capped),
          ],
        )
        .get();
    final result = <MemoryPendingFactCorrection>[];
    for (final row in rows) {
      final key = row.read<String>('key');
      final operationId = key.substring(_correctionOperationPrefix.length);
      final journal = await _correctionOperation(operationId);
      if (journal == null) continue;
      final scopeName = journal['replacementScope'] as String;
      final scope = switch (scopeName) {
        'global' => MemoryScope.global,
        'assistant' => MemoryScope.assistant,
        _ => null,
      };
      final at = journal['at'];
      final replacementAssistant = journal['replacementAssistantId'];
      final previousFact = journal['previousFact'] as Map;
      if (scope == null ||
          at is! int ||
          (replacementAssistant != null && replacementAssistant is! String)) {
        continue;
      }
      result.add(
        MemoryPendingFactCorrection(
          operationId: operationId,
          assistantId: journal['assistant'] as String,
          factId: journal['factKey'] as String,
          expectedRevision: journal['expectedRevision'] as int,
          replacement: journal['replacement'] as String,
          replacementScope: scope,
          replacementAssistantId: replacementAssistant is String
              ? replacementAssistant
              : null,
          at: DateTime.fromMillisecondsSinceEpoch(at, isUtc: true),
          isInstruction: previousFact['kind'] == 'instruction',
          reviewId: journal['reviewId'] is String
              ? journal['reviewId'] as String
              : null,
        ),
      );
    }
    return List.unmodifiable(result);
  }

  String _correctionKey(String assistantId, String kind, String normalized) =>
      '$_corrections${_key(assistantId)}.${_digest([kind, normalized])}';

  Future<Map<String, String>> _targetRoot(
    MemoryEngineExclusionTarget target,
  ) async {
    final root = await _originRoot(target.stream, target.messageId);
    return root ?? {'stream': target.stream, 'messageId': target.messageId};
  }

  Future<MemoryEngineExclusionImpact> previewSourceExclusion(
    List<MemoryEngineExclusionTarget> targets,
  ) async {
    if (targets.isEmpty) {
      return const MemoryEngineExclusionImpact(
        factIds: [],
        unresolvedTargets: [],
        removesRuleCount: 0,
      );
    }
    final targetRoots = <String>[];
    final unresolved = <MemoryEngineExclusionTarget>[];
    final candidateMessageIds = <String>{};
    final copyRoots = <String>{};
    for (final target in targets) {
      candidateMessageIds.add(target.messageId);
      final root = await _originRoot(target.stream, target.messageId);
      final rootStream = root?['stream'] ?? target.stream;
      final rootMessage = root?['messageId'] ?? target.messageId;
      candidateMessageIds.add(rootMessage);
      final rootKey = '$rootStream\u0000$rootMessage';
      if (copyRoots.add(rootKey)) {
        // Any copy (or descendant copy) stores the original root identity in
        // message extras; only those copies can carry a matching fact ref.
        final copies = await _db
            .customSelect(
              'SELECT id FROM message_rows WHERE json_valid(extras_json)=1 '
              "AND json_type(extras_json,'\$.memoryOrigin')='object' "
              "AND json_extract(extras_json,'\$.memoryOrigin.unknown') IS NOT 1 "
              "AND json_extract(extras_json,'\$.memoryOrigin.conversationId')=? "
              "AND json_extract(extras_json,'\$.memoryOrigin.messageId')=?",
              variables: [
                Variable<String>(rootStream),
                Variable<String>(rootMessage),
              ],
            )
            .get();
        for (final copy in copies) {
          candidateMessageIds.add(copy.read<String>('id'));
        }
      }
      if (root == null) {
        unresolved.add(target);
        targetRoots.add(_excludeKey(target.stream, target.messageId));
      } else {
        targetRoots.add(_excludeKey(root['stream']!, root['messageId']!));
      }
    }
    final excluded = targetRoots.toSet();
    final affected = <String>{};
    if (excluded.isEmpty || candidateMessageIds.isEmpty) {
      return const MemoryEngineExclusionImpact(
        factIds: [],
        unresolvedTargets: [],
        removesRuleCount: 0,
      );
    }
    const pageSize = 128;
    const rootCacheCap = 512;
    const candidateChunk = 16;
    final rootCache = <String, Map<String, String>?>{};
    final messageIds = candidateMessageIds.toList(growable: false)..sort();
    for (var offset = 0; offset < messageIds.length; offset += candidateChunk) {
      final end = offset + candidateChunk > messageIds.length
          ? messageIds.length
          : offset + candidateChunk;
      final chunk = messageIds.sublist(offset, end);
      // Ref arrays serialize ids with jsonEncode, so JSON-escaped ids match
      // even when the id itself contains quotes/backslashes.
      final encodedChunk = [for (final id in chunk) jsonEncode(id)];
      final matches = List.filled(
        encodedChunk.length,
        'instr(value, ?) > 0',
      ).join(' OR ');
      var cursor = '';
      while (true) {
        final rows = await _db
            .customSelect(
              'SELECT key,value FROM chat_storage_meta_rows '
              'WHERE key GLOB ? AND key > ? AND ($matches) '
              'ORDER BY key LIMIT ?',
              variables: [
                Variable<String>('$_facts*'),
                Variable<String>(cursor),
                for (final encoded in encodedChunk) Variable<String>(encoded),
                Variable<int>(pageSize),
              ],
            )
            .get();
        if (rows.isEmpty) break;
        cursor = rows.last.read<String>('key');
        for (final row in rows) {
          final factKey = row.read<String>('key');
          if (affected.contains(factKey)) continue;
          try {
            final json = jsonDecode(row.read<String>('value'));
            if (json is! Map) continue;
            final refs = json['refs'];
            if (refs is! List) continue;
            for (final raw in refs) {
              if (raw is! List || raw.length < 2) continue;
              final stream = raw[0];
              final id = raw[1];
              if (stream is! String || id is! String) continue;
              final cacheKey = '${stream.length}:$stream:$id';
              Map<String, String>? root;
              if (rootCache.containsKey(cacheKey)) {
                root = rootCache[cacheKey];
              } else {
                root = await _originRoot(stream, id);
                if (rootCache.length >= rootCacheCap) rootCache.clear();
                rootCache[cacheKey] = root;
              }
              final key = root == null
                  ? _excludeKey(stream, id)
                  : _excludeKey(root['stream']!, root['messageId']!);
              if (excluded.contains(key)) {
                affected.add(factKey);
                break;
              }
            }
          } catch (_) {
            // Unreadable facts are not presented as preview content.
          }
        }
        if (rows.length < pageSize) break;
      }
    }
    final affectedClaims = await _claimsAffectedByFacts(affected);
    return MemoryEngineExclusionImpact(
      factIds: List.unmodifiable(affected.toList()..sort()),
      unresolvedTargets: List.unmodifiable(unresolved),
      removesRuleCount: affectedClaims.length,
    );
  }

  Future<MemoryEngineExclusionImpact> excludeSources({
    required List<MemoryEngineExclusionTarget> targets,
    required DateTime now,
    String? assistantId,
  }) async {
    final impact = await _db.transaction(() async {
      final impact = await previewSourceExclusion(targets);
      if (targets.isEmpty) return impact;
      final roots = <String, Map<String, String>>{};
      for (final target in targets) {
        final root = await _targetRoot(target);
        final key = _excludeKey(root['stream']!, root['messageId']!);
        roots[key] = root;
      }
      for (final entry in roots.entries) {
        await _put(entry.key, {
          'v': 1,
          'stream': entry.value['stream'],
          'messageId': entry.value['messageId'],
          'at': now.toUtc().millisecondsSinceEpoch,
        });
      }
      final affected = impact.factIds.toSet();
      for (final key in affected) {
        final current = await _get(key);
        if (current == null || current['v'] != 1) continue;
        final status = _status(current['status']);
        if (status != MemoryEngineStatus.active &&
            status != MemoryEngineStatus.pending) {
          // Only live or cross-store parked records transition; unknown,
          // legacy, corrected, deleted and forgotten rows are preserved.
          continue;
        }
        final pendingOperation = current['pendingOperation'];
        if (status == MemoryEngineStatus.pending &&
            pendingOperation is String &&
            pendingOperation.isNotEmpty) {
          // The journal holds a full copy of the parked fact. Excluding its
          // source must erase that copy too, otherwise the forgotten body
          // would survive in metadata after the fact itself is scrubbed.
          await _cancelCorrectionForExclusion(
            operationId: pendingOperation,
            fallbackAssistantId: current['assistant'] is String
                ? current['assistant'] as String
                : '',
            fallbackFactKey: key,
            nowMs: now.toUtc().millisecondsSinceEpoch,
          );
        }
        await _put(key, {
          'v': 1,
          'assistant': current['assistant'],
          'kind': current['kind'],
          'refs': current['refs'] ?? const [],
          'status': 'forgotten',
          'revision':
              (current['revision'] is int ? current['revision'] as int : 1) + 1,
          'forgottenAt': now.toUtc().millisecondsSinceEpoch,
        });
      }
      final affectedClaims = await _claimsAffectedByFacts(
        affected,
        assistantId: assistantId,
      );
      for (final claim in affectedClaims) {
        final current = await _get(claim.id);
        if (current == null || current['v'] != 1) continue;
        await _put(claim.id, {
          ...current,
          'status': 'forgotten',
          'revision':
              (current['revision'] is int ? current['revision'] as int : 1) + 1,
          'forgottenAt': now.toUtc().millisecondsSinceEpoch,
        });
      }
      // A claim parked for a cross-store correction is archived, not active,
      // so it was not part of the active-claim scan above. Cancel its journal
      // and retire it when any of its facts were excluded.
      final parkedClaims = <Map<String, dynamic>>[];
      final opRows = await _db
          .customSelect(
            'SELECT key,value FROM chat_storage_meta_rows WHERE key GLOB ? '
            'ORDER BY key',
            variables: [Variable<String>('$_correctionOperationPrefix*')],
          )
          .get();
      for (final row in opRows) {
        try {
          final journal = jsonDecode(row.read<String>('value'));
          if (journal is! Map || journal['v'] != 1) continue;
          if (journal['targetKind'] != 'claim') continue;
          final previous = journal['previousFact'];
          final refs = previous is Map ? previous['refs'] : null;
          if (refs is! List || !refs.any(affected.contains)) continue;
          final operationId = journal['operationId'];
          final claimKey = journal['factKey'];
          final assistant = journal['assistant'];
          if (operationId is! String ||
              claimKey is! String ||
              assistant is! String) {
            continue;
          }
          await _cancelCorrectionForExclusion(
            operationId: operationId,
            fallbackAssistantId: assistant,
            fallbackFactKey: claimKey,
            nowMs: now.toUtc().millisecondsSinceEpoch,
          );
          parkedClaims.add({operationId: operationId, claimKey: claimKey});
        } catch (_) {
          // Malformed journals cannot authorize changes; leave them inert.
        }
      }
      for (final parked in parkedClaims) {
        final claimKey = parked['claimKey'] as String;
        final operationId = parked['operationId'] as String;
        final current = await _get(claimKey);
        if (current == null ||
            current['v'] != 1 ||
            current['pendingOperation'] != operationId) {
          continue;
        }
        final next = Map<String, dynamic>.from(current)
          ..remove('pendingOperation')
          ..addAll({
            'status': 'forgotten',
            'revision':
                (current['revision'] is int ? current['revision'] as int : 1) +
                1,
            'forgottenAt': now.toUtc().millisecondsSinceEpoch,
            'archiveReason': 'source_excluded',
          });
        await _put(claimKey, next);
      }
      if (assistantId != null &&
          (affected.isNotEmpty || affectedClaims.isNotEmpty)) {
        await _markClaimsDirty(assistantId, 'source_excluded');
      }
      // Only windows belonging to the affected conversation or a copied
      // lineage of it need re-preparation; unrelated chats and assistants keep
      // their progress boundary.
      final affectedStreams = <String>{
        for (final root in roots.values) root['stream']!,
      };
      // Project only the origin tuple in SQL instead of decoding every row's
      // extras in Dart; malformed or missing markers never widen the scope.
      final copyRows = await _db
          .customSelect(
            'SELECT conversation_id, '
            "json_extract(extras_json,'\$.memoryOrigin.conversationId') AS root_stream, "
            "json_extract(extras_json,'\$.memoryOrigin.messageId') AS root_message "
            'FROM message_rows WHERE extras_json LIKE ? '
            "AND json_valid(extras_json)=1 "
            "AND json_type(extras_json,'\$.memoryOrigin')='object'",
            variables: [Variable<String>('%memoryOrigin%')],
          )
          .get();
      for (final row in copyRows) {
        final rootStream = row.readNullable<String>('root_stream');
        final rootMessage = row.readNullable<String>('root_message');
        if (rootStream == null ||
            rootStream.isEmpty ||
            rootMessage == null ||
            rootMessage.isEmpty) {
          continue;
        }
        if (roots.containsKey(_excludeKey(rootStream, rootMessage))) {
          affectedStreams.add(row.read<String>('conversation_id'));
        }
      }
      final taskRows = await _db
          .customSelect(
            'SELECT key,value FROM chat_storage_meta_rows WHERE key GLOB ?',
            variables: [Variable<String>('$_tasks*')],
          )
          .get();
      for (final row in taskRows) {
        try {
          final task = jsonDecode(row.read<String>('value'));
          if (task is! Map || task['v'] != 1) continue;
          if (task['state'] != 'pending' && task['state'] != 'running') {
            continue;
          }
          final stream = task['stream'];
          final owner = task['assistant'];
          if (stream is! String || !affectedStreams.contains(stream)) {
            continue;
          }
          if (assistantId != null && owner != assistantId) continue;
          if (owner is! String || !await _owned(stream, owner)) continue;
          await _put(row.read<String>('key'), {
            ...task.cast<String, dynamic>(),
            'state': 'revoked',
            'run': null,
            'reason': 'source_excluded',
          });
        } catch (_) {
          // A malformed task cannot authorize a dispatch.
        }
      }
      return impact;
    });
    _bumpEpoch();
    return impact;
  }

  /// Writes the removed-activity marker scoped to the activity that exists up
  /// to [count]/[maxOrder]. A marker that lacks a boundary (legacy rows) keeps
  /// suppressing the whole stream conservatively.
  Future<void> _writeActivityBoundary({
    required String stream,
    required String assistantId,
    required int count,
    required int? maxOrder,
    required DateTime now,
    required String reason,
  }) async {
    await _put('$_removedActivity${_key(stream)}', {
      'v': 1,
      'stream': stream,
      'assistant': assistantId,
      'messageCount': count,
      if (maxOrder != null) 'maxOrder': maxOrder,
      'reason': reason,
      'at': now.toUtc().millisecondsSinceEpoch,
    });
  }

  /// R3 has no generated activity yet. The persistent barrier prevents an old
  /// event from recreating a removed activity in later phases; it is bounded
  /// to the messages that existed at removal time so genuinely new activity
  /// after the boundary can appear again.
  Future<int> removeActivity({
    required String stream,
    required String assistantId,
    required DateTime now,
  }) => _db.transaction(() async {
    final row = await _db
        .customSelect(
          'SELECT assistant_id FROM conversation_rows WHERE id=?',
          variables: [Variable<String>(stream)],
        )
        .getSingleOrNull();
    if (row == null ||
        row.readNullable<String>('assistant_id') != assistantId) {
      return 0;
    }
    if (await isActivityRemoved(stream)) return 0;
    final bounds = await _db
        .customSelect(
          'SELECT COUNT(*) AS total, MAX(message_order) AS max_order '
          'FROM message_rows WHERE conversation_id=?',
          variables: [Variable<String>(stream)],
        )
        .getSingle();
    await _writeActivityBoundary(
      stream: stream,
      assistantId: assistantId,
      count: bounds.read<int>('total'),
      maxOrder: bounds.readNullable<int>('max_order'),
      now: now,
      reason: 'removed',
    );
    _bumpEpoch();
    return 1;
  });

  Future<bool> isActivityRemoved(String stream) async {
    final marker = await _get('$_removedActivity${_key(stream)}');
    if (marker == null) return false;
    final count = marker['messageCount'];
    final maxOrder = marker['maxOrder'];
    if (count is! int && maxOrder is! int) return true;
    final row = await _db
        .customSelect(
          'SELECT COUNT(*) AS total, MAX(message_order) AS max_order '
          'FROM message_rows WHERE conversation_id=?',
          variables: [Variable<String>(stream)],
        )
        .getSingleOrNull();
    if (row == null) return true;
    final currentCount = row.read<int>('total');
    final currentMax = row.readNullable<int>('max_order');
    if (count is int && currentCount > count) return false;
    if (maxOrder is int && (currentMax == null || currentMax > maxOrder)) {
      return false;
    }
    return true;
  }

  /// Clears only automatic facts/tasks for one assistant. Manual memories,
  /// exclusions and correction boundaries are deliberately retained.
  Future<int> clearAutomatic({
    required String assistantId,
    required DateTime now,
  }) => _db.transaction(() async {
    final facts = await _factRows(assistantId);
    for (final fact in facts) {
      await _db.customStatement(
        'DELETE FROM chat_storage_meta_rows WHERE key=?',
        [fact.key],
      );
    }
    // An in-flight cross-store correction contains a full copy of the old
    // automatic fact and can recreate its manual replacement during recovery.
    // Erase its journal, linked review and write a content-free cancellation
    // receipt so the foreground cleanup removes an untouched replacement.
    final operationRows = await _db
        .customSelect(
          'SELECT key,value FROM chat_storage_meta_rows WHERE key GLOB ? '
          'ORDER BY key',
          variables: [Variable<String>('$_correctionOperationPrefix*')],
        )
        .get();
    for (final row in operationRows) {
      final key = row.read<String>('key');
      try {
        final journal = jsonDecode(row.read<String>('value'));
        if (journal is! Map || journal['v'] != 1) {
          await _db.customStatement(
            'DELETE FROM chat_storage_meta_rows WHERE key=?',
            [key],
          );
          continue;
        }
        if (journal['assistant'] != assistantId) continue;
        final operationId = journal['operationId'];
        final factKey = journal['factKey'];
        if (operationId is! String || factKey is! String) {
          await _db.customStatement(
            'DELETE FROM chat_storage_meta_rows WHERE key=?',
            [key],
          );
          continue;
        }
        await _cancelCorrectionForExclusion(
          operationId: operationId,
          fallbackAssistantId: assistantId,
          fallbackFactKey: factKey,
          nowMs: now.toUtc().millisecondsSinceEpoch,
        );
      } catch (_) {
        // A journal this build cannot parse cannot authorize recovery and may
        // hold a stale body; remove the dead row during an explicit clear.
        await _db.customStatement(
          'DELETE FROM chat_storage_meta_rows WHERE key=?',
          [key],
        );
      }
    }
    final taskRows = await _db
        .customSelect(
          'SELECT key,value FROM chat_storage_meta_rows WHERE key GLOB ?',
          variables: [Variable<String>('$_tasks*')],
        )
        .get();
    for (final row in taskRows) {
      try {
        final task = jsonDecode(row.read<String>('value'));
        if (task is! Map ||
            task['v'] != 1 ||
            task['assistant'] != assistantId) {
          continue;
        }
        await _put(row.read<String>('key'), {
          ...task.cast<String, dynamic>(),
          'state': 'revoked',
          'run': null,
          'failures': 0,
          'reason': 'auto_cleared',
        });
      } catch (_) {
        // Malformed tasks are never claimed; clear them defensively below.
      }
    }
    await _clearClaimsFor(assistantId);
    await _db.customStatement(
      'DELETE FROM chat_storage_meta_rows WHERE key GLOB ?',
      ['$_review${_key(assistantId)}.*'],
    );
    await _clearClaimRetry(assistantId);
    // Advance the learning generation so any task created before the clear
    // (even a stale in-memory or raced row) can never prepare or commit.
    final generationKey = '$_learningGeneration${_key(assistantId)}';
    final previousGeneration = await _currentLearningGeneration(assistantId);
    // Clearing automatic memory does not resolve the §12 legacy migration
    // gate: a frozen (or explicitly future-only confirmed) assistant keeps its
    // marker. Only the explicit confirmation method may change that state.
    final previousLearningState = await _get(generationKey);
    final legacyFreeze = previousLearningState?['legacyFreeze'];
    await _put(generationKey, {
      'v': 1,
      'assistant': assistantId,
      'generation': previousGeneration + 1,
      'at': now.toUtc().millisecondsSinceEpoch,
      if (legacyFreeze != null) 'legacyFreeze': legacyFreeze,
    });
    // Same durable scope authorization bump, scoped to the cleared assistant
    // only: any pre-clear task of this assistant, even one racing in memory,
    // loses its permit on claim/prepare/commit while other assistants keep
    // their pending work.
    await _bumpScopeAuthorizationTx(
      assistantId,
      reason: 'auto_cleared',
      atMs: now.toUtc().millisecondsSinceEpoch,
    );
    // Pin every owned conversation at its current end so old history cannot
    // be learned again (tasks above are revoked and their run tokens dead).
    // The raw order of the last message is stored so deleting that anchor
    // later cannot widen the boundary back over pre-clear messages.
    final conversations = await _db
        .customSelect(
          'SELECT c.id AS id, (SELECT count(*) FROM message_rows m '
          'WHERE m.conversation_id=c.id) AS total, '
          '(SELECT MAX(m.message_order) FROM message_rows m '
          'WHERE m.conversation_id=c.id) AS max_order '
          'FROM conversation_rows c '
          'WHERE c.assistant_id=? OR c.assistant_id IS NULL',
          variables: [Variable<String>(assistantId)],
        )
        .get();
    for (final row in conversations) {
      final total = row.read<int>('total');
      if (total <= 0) continue;
      final stream = row.read<String>('id');
      final maxOrder = row.readNullable<int>('max_order');
      final anchor = await _at(stream, total - 1);
      await _put('$_clearBoundary${_key(stream)}', {
        'v': 1,
        'stream': stream,
        'assistant': assistantId,
        'position': total - 1,
        if (maxOrder != null) 'maxOrder': maxOrder,
        if (anchor != null) 'anchor': anchor,
        'at': now.toUtc().millisecondsSinceEpoch,
      });
      // Retire the old recent-activity view up to this boundary. New messages
      // after the clear establish fresh activity and may appear again.
      await _writeActivityBoundary(
        stream: stream,
        assistantId: assistantId,
        count: total,
        maxOrder: maxOrder,
        now: now,
        reason: 'auto_cleared',
      );
    }
    _bumpEpoch();
    return facts.length;
  });

  // ---------------------------------------------------------------------
  // R4: derived cognition (claims), dependency cascade and rebuild drafts.
  // ---------------------------------------------------------------------

  String _claimDirtyKey(String assistant) => '$_claimDirty${_key(assistant)}';

  String _claimStateKey(String assistant) => '$_claimRebuild${_key(assistant)}';

  Future<void> _markClaimsDirty(String assistant, String reason) async {
    final key = _claimDirtyKey(assistant);
    final existing = await _get(key);
    final reasons = <String>{
      if (existing != null && existing['reasons'] is List)
        for (final item in existing['reasons'] as List)
          if (item is String) item,
      reason,
    }.toList();
    await _put(key, {
      'v': 1,
      'assistant': assistant,
      'at': DateTime.now().toUtc().millisecondsSinceEpoch,
      'reasons': reasons.length > 8
          ? reasons.sublist(reasons.length - 8)
          : reasons,
    });
    // New or changed material gets one fresh automatic attempt instead of
    // remaining parked behind an old multi-hour deterministic-failure backoff.
    await _clearClaimRetry(assistant);
  }

  Future<bool> claimsDirty(String assistant) async =>
      await _get(_claimDirtyKey(assistant)) != null;

  Future<void> _clearClaimsDirty(String assistant) => _db.customStatement(
    'DELETE FROM chat_storage_meta_rows WHERE key=?',
    [_claimDirtyKey(assistant)],
  );

  String _claimRetryKey(String assistant) =>
      'memory.engine.v1.claimretry.${_key(assistant)}';

  /// Automatic incremental consolidation backs off after a failed or stale
  /// pass. A deterministic rejection must not re-enter a paid loop on every
  /// timer wake. Manual maintenance actions are not gated by this key.
  Future<bool> claimConsolidationDue(String assistantId, DateTime now) async {
    final entry = await _get(_claimRetryKey(assistantId));
    final due = entry?['due'];
    return due is! int || due <= now.toUtc().millisecondsSinceEpoch;
  }

  Future<void> clearClaimConsolidationBackoff(String assistantId) =>
      _clearClaimRetry(assistantId);

  Future<void> _clearClaimRetry(String assistantId) => _db.customStatement(
    'DELETE FROM chat_storage_meta_rows WHERE key=?',
    [_claimRetryKey(assistantId)],
  );

  Future<void> recordClaimConsolidationFailure({
    required String assistantId,
    required DateTime now,
    required String reason,
  }) async {
    final current = await _get(_claimRetryKey(assistantId));
    final previous = current?['failures'];
    final failures = (previous is int && previous >= 0 ? previous : 0) + 1;
    final delay = failures <= 1
        ? const Duration(minutes: 1)
        : failures == 2
        ? const Duration(minutes: 5)
        : const Duration(hours: 6);
    await _put(_claimRetryKey(assistantId), {
      'v': 1,
      'assistant': assistantId,
      'failures': failures,
      'reason': reason,
      'due': now.add(delay).toUtc().millisecondsSinceEpoch,
    });
  }

  Future<List<MapEntry<String, Map<String, dynamic>>>> _claimEntries(
    String assistant,
  ) async {
    final rows = await _db
        .customSelect(
          'SELECT key,value FROM chat_storage_meta_rows WHERE key GLOB ? ORDER BY key',
          variables: [Variable<String>('$_claims${_key(assistant)}.*')],
        )
        .get();
    final result = <MapEntry<String, Map<String, dynamic>>>[];
    for (final row in rows) {
      try {
        final value = jsonDecode(row.read<String>('value'));
        if (value is Map) {
          result.add(
            MapEntry(row.read<String>('key'), value.cast<String, dynamic>()),
          );
        }
      } catch (_) {
        // ignore malformed
      }
    }
    return result;
  }

  /// Management pagination defaults. Both are explicit and bounded: there is
  /// no unbounded "all claims" read in the engine API.
  static const int claimPageDefaultLimit = 24;
  static const int claimPageMaxLimit = 128;

  /// Fixed read caps for one claim scan. They are deliberately identical to
  /// the fact read caps (128-row keyset pages, 512 rows examined, 256 fact
  /// keys and 256 source references verified per call).
  static const int _claimRowPageSize = 128;
  static const int _claimScanMaxRows = 512;
  static const int _claimMaxFactKeys = 256;
  static const int _claimMaxSourceRefs = 256;
  static const int _claimCandidateBatch = 16;

  /// Keyset page size for the fact-key scoped claim lookup used by exclusions.
  /// Every matching claim is visited; only one page is held in memory.
  static const int _claimsAffectedPageSize = 256;

  String _claimPrefix(String assistant) => '$_claims${_key(assistant)}.';

  String _factPrefix(String assistant) => '$_facts${_key(assistant)}.';

  static final RegExp _claimScopeSegment = RegExp(r'^[A-Za-z0-9_-]+={0,2}$');

  /// Extracts the base64 owner segment from a stored fact key so a caller that
  /// only holds fact keys can still narrow the claim scan to that assistant.
  /// Returns null for anything that is not a well-formed fact key; a malformed
  /// scope is never widened into a global scan.
  String? _factOwnerSegment(String factKey) {
    if (!factKey.startsWith(_facts)) return null;
    final rest = factKey.substring(_facts.length);
    final dot = rest.indexOf('.');
    if (dot <= 0) return null;
    final segment = rest.substring(0, dot);
    return _claimScopeSegment.hasMatch(segment) ? segment : null;
  }

  /// Raw claim rows of one assistant in key order, strictly after [cursor].
  /// One bounded SQL page; no row is decoded here.
  Future<List<({String key, String value})>> _claimRowPage(
    String assistant,
    String cursor,
    int limit,
  ) async {
    final rows = await _db
        .customSelect(
          'SELECT key,value FROM chat_storage_meta_rows WHERE key GLOB ? '
          'AND key > ? ORDER BY key LIMIT ?',
          variables: [
            Variable<String>('${_claimPrefix(assistant)}*'),
            Variable<String>(cursor),
            Variable<int>(limit),
          ],
        )
        .get();
    return [
      for (final row in rows)
        (key: row.read<String>('key'), value: row.read<String>('value')),
    ];
  }

  /// Whether at least one claim row of this assistant sorts after [cursor].
  /// One LIMIT 1 probe, never a count or a scan.
  Future<bool> _claimRowExistsAfter(String assistant, String cursor) async {
    final row = await _db
        .customSelect(
          'SELECT 1 FROM chat_storage_meta_rows WHERE key GLOB ? AND key > ? '
          'LIMIT 1',
          variables: [
            Variable<String>('${_claimPrefix(assistant)}*'),
            Variable<String>(cursor),
          ],
        )
        .getSingleOrNull();
    return row != null;
  }

  /// Loads fact rows for exact keys in fixed-size chunks. Ownership and shape
  /// are validated by the caller; missing or malformed rows are simply absent.
  Future<Map<String, Map<String, dynamic>>> _factRowsByKeys(
    List<String> keys,
  ) async {
    final result = <String, Map<String, dynamic>>{};
    for (final chunk in _chunks(keys, 60)) {
      final placeholders = List.filled(chunk.length, '?').join(',');
      final rows = await _db
          .customSelect(
            'SELECT key,value FROM chat_storage_meta_rows '
            'WHERE key IN ($placeholders)',
            variables: chunk.map(Variable<String>.new).toList(),
          )
          .get();
      for (final row in rows) {
        try {
          final value = jsonDecode(row.read<String>('value'));
          if (value is Map) {
            result[row.read<String>('key')] = value.cast<String, dynamic>();
          }
        } catch (_) {
          // Malformed facts stay unknown; they never become evidence.
        }
      }
    }
    return result;
  }

  /// Batched equivalent of [_evidenceForFact] for claim validation: the same
  /// origin-root and readable-source predicates, resolved with chunked
  /// queries instead of two round trips per source reference. Results are
  /// scoped to one read call and never cached across mutations.
  Future<Map<String, MemoryClaimEvidence?>> _claimEvidenceForFacts(
    List<MemoryEngineFact> facts,
  ) async {
    final result = <String, MemoryClaimEvidence?>{};
    if (facts.isEmpty) return result;
    final pairs = <String, ({String stream, String messageId})>{};
    for (final fact in facts) {
      for (final ref in fact.refs) {
        pairs['${ref.stream}\u0000${ref.messageId}'] = (
          stream: ref.stream,
          messageId: ref.messageId,
        );
      }
    }
    final pairList = pairs.keys.toList(growable: false);
    final rootByPair = <String, Map<String, String>?>{};
    for (final chunk in _chunks(pairList, 80)) {
      final where = List.filled(
        chunk.length,
        '(conversation_id=? AND id=?)',
      ).join(' OR ');
      final vars = <Variable<Object>>[];
      for (final pair in chunk) {
        final info = pairs[pair]!;
        vars.add(Variable<String>(info.stream));
        vars.add(Variable<String>(info.messageId));
      }
      final rows = await _db
          .customSelect(
            'SELECT conversation_id, id, extras_json FROM message_rows '
            'WHERE $where',
            variables: vars,
          )
          .get();
      for (final row in rows) {
        final stream = row.read<String>('conversation_id');
        final id = row.read<String>('id');
        rootByPair['$stream\u0000$id'] = _rootFromExtras(
          stream,
          id,
          row.readNullable<String>('extras_json'),
        );
      }
    }
    final sourceByPair = <String, String?>{};
    for (final chunk in _chunks(pairList, 40)) {
      final where = List.filled(
        chunk.length,
        '(m.conversation_id=? AND m.id=?)',
      ).join(' OR ');
      final vars = <Variable<Object>>[];
      for (final pair in chunk) {
        final info = pairs[pair]!;
        vars.add(Variable<String>(info.stream));
        vars.add(Variable<String>(info.messageId));
      }
      final rows = await _db.customSelect('''
SELECT m.conversation_id AS stream_key, m.id,
 CASE WHEN length(p.payload)<=6000 AND length(CAST(p.payload AS BLOB))<=24000
      THEN p.payload END AS body
FROM message_rows m JOIN message_part_rows p ON p.revision_id=m.id AND p.ordinal=0
WHERE ($where)
  AND m.role='user' AND m.is_streaming=0
  AND m.sender_id IS NULL AND m.extras_json='{}' AND p.kind='text'
  AND NOT EXISTS(SELECT 1 FROM message_part_rows x WHERE x.revision_id=m.id AND x.ordinal<>0)
''', variables: vars).get();
      for (final row in rows) {
        sourceByPair['${row.read<String>('stream_key')}\u0000${row.read<String>('id')}'] =
            row.readNullable<String>('body');
      }
    }
    for (final fact in facts) {
      if (fact.refs.isEmpty) {
        result[fact.id] = null;
        continue;
      }
      final roots = <String, MemoryClaimRoot>{};
      var ok = true;
      for (final ref in fact.refs) {
        final pair = '${ref.stream}\u0000${ref.messageId}';
        final root = rootByPair[pair];
        if (root == null || !sourceByPair.containsKey(pair)) {
          ok = false;
          break;
        }
        final rootStream = root['stream']!;
        final rootMessage = root['messageId']!;
        roots['$rootStream\u0000$rootMessage'] = MemoryClaimRoot(
          rootStream: rootStream,
          normalizedSource: normalizeClaimText(sourceByPair[pair] ?? ''),
        );
      }
      if (!ok || roots.isEmpty) {
        result[fact.id] = null;
        continue;
      }
      result[fact.id] = MemoryClaimEvidence(
        factKey: fact.id,
        kind: fact.kind,
        text: fact.text,
        roots: List.unmodifiable(roots.values),
      );
    }
    return result;
  }

  MemoryClaimStatus? _claimStatus(Object? raw) => switch (raw) {
    'active' || null => MemoryClaimStatus.active,
    'archived' => MemoryClaimStatus.archived,
    'corrected' => MemoryClaimStatus.corrected,
    'forgotten' => MemoryClaimStatus.forgotten,
    _ => null,
  };

  MemoryEngineClaim? _parseClaim(String key, Map<String, dynamic> json) {
    if (json['v'] != 1) return null;
    final assistant = json['assistant'];
    final typeRaw = json['type'];
    final statement = json['statement'];
    final when = json['when'];
    final exceptions = json['exceptions'];
    final refs = json['refs'];
    final status = _claimStatus(json['status']);
    final revision = json['revision'] is int ? json['revision'] as int : 1;
    if (assistant is! String ||
        typeRaw is! String ||
        statement is! String ||
        when is! String ||
        exceptions is! List ||
        refs is! List ||
        status == null) {
      return null;
    }
    final type = memoryClaimTypeFromName(typeRaw);
    if (type == null) return null;
    final parsedRefs = <String>[];
    for (final ref in refs) {
      if (ref is! String || ref.isEmpty) return null;
      parsedRefs.add(ref);
    }
    final parsedExceptions = <String>[];
    for (final item in exceptions) {
      if (item is! String) return null;
      parsedExceptions.add(item);
    }
    DateTime? until;
    final rawUntil = json['until'];
    if (rawUntil != null) {
      if (rawUntil is! String) return null;
      try {
        until = DateTime.parse(rawUntil);
      } catch (_) {
        return null;
      }
    }
    if (status == MemoryClaimStatus.active &&
        (statement.trim().isEmpty ||
            parsedRefs.isEmpty ||
            statement.length > memoryClaimMaxStatementLength)) {
      return null;
    }
    return MemoryEngineClaim(
      id: key,
      assistantId: assistant,
      type: type,
      statement: statement,
      when: when,
      exceptions: List.unmodifiable(parsedExceptions),
      refs: List.unmodifiable(parsedRefs),
      status: status,
      revision: revision,
      userCorrected: json['userCorrected'] == true,
      until: until,
    );
  }

  MemoryClaimDraft _draftOfClaim(MemoryEngineClaim claim) => MemoryClaimDraft(
    type: claim.type,
    statement: claim.statement,
    when: claim.when,
    exceptions: claim.exceptions,
    refs: claim.refs,
    until: claim.until,
  );

  String _claimKeyFor(String assistant, MemoryClaimDraft draft) =>
      '$_claims${_key(assistant)}.${_digest(memoryClaimId(assistantId: assistant, type: draft.type, statement: draft.statement, when: draft.when, until: draft.until))}';

  String _claimCorrectedKey(String assistant, String normalized) =>
      '$_claimCorrected${_key(assistant)}.${_digest([normalized])}';

  /// Captures the exact fact revisions a claim depends on, so a later text or
  /// evidence change cannot leave a stale claim active or cached.
  Future<Map<String, int>?> _factRefRevisionsFor(
    List<String> refs, {
    required DateTime now,
  }) async {
    final revisions = <String, int>{};
    for (final ref in refs) {
      final json = await _get(ref);
      final fact = json == null ? null : _parseFact(ref, json);
      final revision = json?['revision'];
      if (fact == null ||
          fact.status != MemoryEngineStatus.active ||
          (fact.validUntil != null && !fact.validUntil!.isAfter(now)) ||
          revision is! int) {
        return null;
      }
      revisions[ref] = revision;
    }
    return revisions;
  }

  bool _claimRefRevisionsMatch(Object? stored, Map<String, int> current) {
    if (stored is! Map || stored.length != current.length) return false;
    for (final entry in current.entries) {
      if (stored[entry.key] != entry.value) return false;
    }
    return true;
  }

  Future<Set<String>> _correctedClaimStatements(String assistant) async {
    final rows = await _db
        .customSelect(
          'SELECT value FROM chat_storage_meta_rows WHERE key GLOB ?',
          variables: [Variable<String>('$_claimCorrected${_key(assistant)}.*')],
        )
        .get();
    final result = <String>{};
    for (final row in rows) {
      try {
        final value = jsonDecode(row.read<String>('value'));
        if (value is Map && value['normalized'] is String) {
          result.add(value['normalized'] as String);
        }
      } catch (_) {
        // ignore malformed
      }
    }
    return result;
  }

  Future<void> _recordClaimCorrection(
    String assistant,
    String statement,
  ) async {
    final normalized = normalizeClaimText(statement);
    if (normalized.isEmpty) return;
    await _put(_claimCorrectedKey(assistant, normalized), {
      'v': 1,
      'assistant': assistant,
      'normalized': normalized,
      'at': DateTime.now().toUtc().millisecondsSinceEpoch,
    });
  }

  Future<MemoryClaimEvidence?> _evidenceForFact(MemoryEngineFact fact) async {
    final roots = <String, MemoryClaimRoot>{};
    for (final ref in fact.refs) {
      final root = await _originRoot(ref.stream, ref.messageId);
      if (root == null) return null;
      final source = await _source(ref.messageId, ref.stream);
      if (source == null) return null;
      roots['${root['stream']}\u0000${root['messageId']}'] = MemoryClaimRoot(
        rootStream: root['stream']!,
        normalizedSource: normalizeClaimText(source.text ?? ''),
      );
    }
    if (roots.isEmpty) return null;
    return MemoryClaimEvidence(
      factKey: fact.id,
      kind: fact.kind,
      text: fact.text,
      roots: List.unmodifiable(roots.values),
    );
  }

  /// All facts that are active and whose every source is still valid, keyed
  /// by stored fact key. This is the only evidence set claims may cite.
  Future<Map<String, MemoryClaimEvidence>> _usableEvidence(
    String assistantId, {
    required DateTime now,
  }) async {
    final rows = await _factRows(assistantId);
    final result = <String, MemoryClaimEvidence>{};
    for (final row in rows) {
      final fact = _parseFact(row.key, row.value);
      if (fact == null || fact.assistantId != assistantId) continue;
      if (fact.status != MemoryEngineStatus.active || fact.text.isEmpty) {
        continue;
      }
      if (fact.validUntil != null && !fact.validUntil!.isAfter(now)) continue;
      if (await _sourceStateFor(fact) != MemoryEngineSourceState.valid) {
        continue;
      }
      final evidence = await _evidenceForFact(fact);
      if (evidence != null) result[row.key] = evidence;
    }
    return result;
  }

  Future<List<MemoryEngineClaim>> _claimsAffectedByFacts(
    Set<String> factKeys, {
    String? assistantId,
  }) async {
    if (factKeys.isEmpty) return const [];
    // Scope comes from the facts themselves (their base64 owner segment) and
    // from an explicit caller scope when available. Only those claim prefixes
    // are queried; there is no global claim scan.
    final scopes = <String>{};
    for (final key in factKeys) {
      final scope = _factOwnerSegment(key);
      if (scope != null) scopes.add(scope);
    }
    if (assistantId != null) scopes.add(_key(assistantId));
    if (scopes.isEmpty) return const [];
    final keys = factKeys.toList(growable: false)..sort();
    final result = <String, MemoryEngineClaim>{};
    for (final scope in scopes) {
      for (final chunk in _chunks(keys, 24)) {
        // Narrow in SQL by exact substring: stored claim refs hold the fact
        // key verbatim, so only rows that can cite this chunk are decoded.
        // Keyset pages avoid a fixed row cap that would stop archiving while
        // affected claims remain active in the database.
        final matches = List.filled(
          chunk.length,
          'instr(value, ?) > 0',
        ).join(' OR ');
        var cursor = '';
        while (true) {
          final rows = await _db
              .customSelect(
                'SELECT key,value FROM chat_storage_meta_rows WHERE key GLOB ? '
                'AND key > ? AND ($matches) ORDER BY key LIMIT ?',
                variables: [
                  Variable<String>('$_claims$scope.*'),
                  Variable<String>(cursor),
                  for (final key in chunk) Variable<String>(key),
                  Variable<int>(_claimsAffectedPageSize),
                ],
              )
              .get();
          if (rows.isEmpty) break;
          cursor = rows.last.read<String>('key');
          for (final row in rows) {
            final key = row.read<String>('key');
            if (result.containsKey(key)) continue;
            try {
              final value = jsonDecode(row.read<String>('value'));
              if (value is! Map) continue;
              final claim = _parseClaim(key, value.cast<String, dynamic>());
              if (claim == null || claim.status != MemoryClaimStatus.active) {
                continue;
              }
              if (claim.refs.any(factKeys.contains)) result[key] = claim;
            } catch (_) {
              // Unreadable claim rows cannot be affected claims.
            }
          }
          if (rows.length < _claimsAffectedPageSize) break;
        }
      }
    }
    return result.values.toList(growable: false);
  }

  /// Revalidates every claim's dependencies and evidence gate on each read.
  /// A claim whose evidence dropped below the threshold is hidden immediately.
  Future<MemoryEngineClaimRead> readEngineClaims({
    required String assistantId,
    required DateTime now,
    required MemoryEnginePermissions permissions,
    required MemoryEnginePurpose purpose,
    MemoryEnginePolicy policy = const MemoryEnginePolicy(),
    int limit = 24,
  }) async {
    if (permissions.assistantId != assistantId) {
      return const MemoryEngineClaimRead(
        usable: [],
        denied: 0,
        unknown: 0,
        totalScanned: 0,
        truncated: false,
      );
    }
    final scan = await _scanEngineClaims(
      assistantId: assistantId,
      now: now,
      permissions: permissions,
      purpose: purpose,
      policy: policy,
      limit: limit,
      cursor: null,
    );
    return MemoryEngineClaimRead(
      usable: scan.items,
      denied: scan.denied,
      unknown: scan.unknown,
      totalScanned: scan.scanned,
      truncated: scan.truncated,
    );
  }

  /// Management pagination over usable claims. Keyset cursor (last returned
  /// row key) with bounded page size; the same ownership, purpose and policy
  /// gates as recall apply, and an active claim is only listed after its facts,
  /// source revisions and evidence gate validate. A cursor outside this
  /// assistant's claim prefix is rejected with an empty page.
  Future<MemoryEngineClaimPage> readEngineClaimsPage({
    required String assistantId,
    required DateTime now,
    required MemoryEnginePermissions permissions,
    required MemoryEnginePurpose purpose,
    MemoryEnginePolicy policy = const MemoryEnginePolicy(),
    int limit = claimPageDefaultLimit,
    String? cursor,
  }) async {
    final bounded = limit <= 0
        ? 0
        : (limit > claimPageMaxLimit ? claimPageMaxLimit : limit);
    if (permissions.assistantId != assistantId || bounded == 0) {
      return MemoryEngineClaimPage.empty;
    }
    final scan = await _scanEngineClaims(
      assistantId: assistantId,
      now: now,
      permissions: permissions,
      purpose: purpose,
      policy: policy,
      limit: bounded,
      cursor: cursor,
    );
    return MemoryEngineClaimPage(
      items: scan.items,
      nextCursor: scan.nextCursor,
      denied: scan.denied,
      unknown: scan.unknown,
      totalScanned: scan.scanned,
      rowsRead: scan.rowsRead,
      pages: scan.pages,
      truncated: scan.truncated,
    );
  }

  /// One bounded, keyset-paginated claim scan shared by recall and the
  /// management page API.
  ///
  /// Bounds (per call): at most [_claimScanMaxRows] claim rows examined in
  /// [_claimRowPageSize]-row pages, at most [_claimMaxFactKeys] distinct fact
  /// rows parsed once each, and at most [_claimMaxSourceRefs] distinct fact
  /// source references verified once each. Nothing is reused across calls, so
  /// a mutation between calls is always revalidated. A claim that cannot be
  /// verified within the caps is never reported as usable; the scan stops and
  /// reports [truncated] with a cursor the caller can resume from.
  Future<_ClaimScanResult> _scanEngineClaims({
    required String assistantId,
    required DateTime now,
    required MemoryEnginePermissions permissions,
    required MemoryEnginePurpose purpose,
    required MemoryEnginePolicy policy,
    required int limit,
    String? cursor,
  }) async {
    const pageSize = _claimRowPageSize;
    const maxRows = _claimScanMaxRows;
    const maxFactKeys = _claimMaxFactKeys;
    const maxSourceRefs = _claimMaxSourceRefs;
    const candidateBatch = _claimCandidateBatch;
    final empty = <MemoryEngineClaim>[];
    if (permissions.assistantId != assistantId || limit <= 0) {
      return (
        items: empty,
        denied: 0,
        unknown: 0,
        scanned: 0,
        rowsRead: 0,
        pages: 0,
        truncated: false,
        nextCursor: null,
      );
    }
    final claimPrefix = _claimPrefix(assistantId);
    final factPrefix = _factPrefix(assistantId);
    var cursorKey = cursor ?? '';
    if (cursorKey.isNotEmpty && !cursorKey.startsWith(claimPrefix)) {
      return (
        items: empty,
        denied: 0,
        unknown: 0,
        scanned: 0,
        rowsRead: 0,
        pages: 0,
        truncated: false,
        nextCursor: null,
      );
    }
    // Per-call caches only; both are bounded by the caps above.
    final factChecks = <String, _ClaimFactCheck?>{};
    final sourceStates = <String, MemoryEngineSourceState>{};
    Set<String>? corrected;
    final items = <MemoryEngineClaim>[];
    var denied = 0;
    var unknown = 0;
    var scanned = 0;
    var rowsRead = 0;
    var pages = 0;
    var truncated = false;
    String? nextCursor;
    var lastProcessedKey = cursorKey;
    var stopped = false;
    var pendingPageRows = false;

    Future<Set<String>> correctedStatements() async =>
        corrected ??= await _correctedClaimStatements(assistantId);

    Future<_ClaimScanResult> finish() async {
      if (stopped || items.length >= limit) {
        final more =
            pendingPageRows ||
            (lastProcessedKey.isNotEmpty &&
                await _claimRowExistsAfter(assistantId, lastProcessedKey));
        if (more) {
          truncated = true;
          if (lastProcessedKey.isNotEmpty) nextCursor = lastProcessedKey;
        }
      }
      if (truncated && nextCursor == null && lastProcessedKey.isNotEmpty) {
        // An unverifiable oversized claim sets truncated while consuming the
        // last row; expose a resume cursor instead of claiming the page is
        // complete with no way to continue.
        nextCursor = lastProcessedKey;
      }
      return (
        items: List<MemoryEngineClaim>.unmodifiable(items),
        denied: denied,
        unknown: unknown,
        scanned: scanned,
        rowsRead: rowsRead,
        pages: pages,
        truncated: truncated,
        nextCursor: nextCursor,
      );
    }

    while (!stopped && items.length < limit && scanned < maxRows) {
      final rows = await _claimRowPage(assistantId, cursorKey, pageSize);
      if (rows.isEmpty) break;
      pages++;
      rowsRead += rows.length;
      var lastIndex = -1;
      final pending =
          <
            ({
              int index,
              String key,
              MemoryEngineClaim claim,
              Map<String, dynamic> value,
            })
          >[];
      final pendingFactKeys = <String>{};

      Future<void> flush() async {
        if (pending.isEmpty) return;
        final batch = List.of(pending);
        pending.clear();
        pendingFactKeys.clear();
        // 1. Parse each missing fact row at most once for this call.
        final missing = <String>[];
        final seen = <String>{};
        for (final item in batch) {
          for (final ref in item.claim.refs) {
            if (!factChecks.containsKey(ref) && seen.add(ref)) missing.add(ref);
          }
        }
        final loaded = <String, MemoryEngineFact?>{};
        if (missing.isNotEmpty) {
          final rowsByKey = await _factRowsByKeys(missing);
          for (final ref in missing) {
            final raw = rowsByKey[ref];
            final fact = raw == null ? null : _parseFact(ref, raw);
            loaded[ref] =
                fact != null &&
                    fact.assistantId == assistantId &&
                    fact.status == MemoryEngineStatus.active &&
                    ref.startsWith(factPrefix)
                ? fact
                : null;
          }
        }
        // 2. Fit candidates into the source-reference budget. A candidate is
        // only accepted if every new source ref it needs fits; otherwise the
        // scan stops before it and the cursor resumes from the previous row.
        final planned =
            <String, ({String stream, String messageId, String revision})>{};
        final accepted = <int>[];
        final unverifiable = <int>{};
        var budgetCut = false;
        for (var i = 0; i < batch.length; i++) {
          final item = batch[i];
          final newRefs =
              <String, ({String stream, String messageId, String revision})>{};
          for (final ref in item.claim.refs) {
            if (factChecks.containsKey(ref)) continue;
            final fact = loaded[ref];
            if (fact == null) continue;
            for (final source in fact.refs) {
              final refKey = _sourceRefKey(source);
              if (sourceStates.containsKey(refKey) ||
                  planned.containsKey(refKey)) {
                continue;
              }
              newRefs[refKey] = (
                stream: source.stream,
                messageId: source.messageId,
                revision: source.revision,
              );
            }
          }
          if (newRefs.isNotEmpty &&
              sourceStates.length + planned.length + newRefs.length >
                  maxSourceRefs) {
            if (newRefs.length > maxSourceRefs) {
              // One claim alone exceeds any per-call verification budget: it
              // cannot be verified here and is consumed as unknown, never as
              // usable or silently as a policy denial.
              unverifiable.add(i);
              accepted.add(i);
              continue;
            }
            budgetCut = true;
            break;
          }
          planned.addAll(newRefs);
          accepted.add(i);
        }
        if (planned.isNotEmpty) {
          // 3. Verify each new source reference once, in fixed-size chunks.
          sourceStates.addAll(await _sourceStatesForRefs(assistantId, planned));
        }
        if (unverifiable.isNotEmpty) truncated = true;
        // 4. Build evidence once per distinct fact that has valid sources.
        final factsToCheck = <String, MemoryEngineFact>{};
        for (final i in accepted) {
          if (unverifiable.contains(i)) continue;
          for (final ref in batch[i].claim.refs) {
            if (factChecks.containsKey(ref)) continue;
            final fact = loaded[ref];
            if (fact == null || fact.refs.isEmpty) continue;
            if (fact.status != MemoryEngineStatus.active) continue;
            if (fact.validUntil != null && !fact.validUntil!.isAfter(now)) {
              continue;
            }
            if (factsToCheck.containsKey(ref)) continue;
            var stateOk = true;
            for (final source in fact.refs) {
              if (sourceStates[_sourceRefKey(source)] !=
                  MemoryEngineSourceState.valid) {
                stateOk = false;
                break;
              }
            }
            if (stateOk) factsToCheck[ref] = fact;
          }
        }
        final evidenceFor = <String, MemoryClaimEvidence?>{};
        if (factsToCheck.isNotEmpty) {
          evidenceFor.addAll(
            await _claimEvidenceForFacts(
              factsToCheck.values.toList(growable: false),
            ),
          );
        }
        // 5. Decide accepted candidates in key order.
        for (final i in accepted) {
          if (items.length >= limit || scanned >= maxRows) {
            stopped = true;
            break;
          }
          final item = batch[i];
          scanned++;
          lastProcessedKey = item.key;
          lastIndex = item.index;
          if (unverifiable.contains(i)) {
            unknown++;
            continue;
          }
          final evidence = <String, MemoryClaimEvidence>{};
          final refRevisions = <String, int>{};
          var evidenceOk = true;
          for (final ref in item.claim.refs) {
            if (!factChecks.containsKey(ref)) {
              _ClaimFactCheck? check;
              final fact = loaded[ref];
              if (fact != null) {
                var stateOk =
                    fact.refs.isNotEmpty &&
                    fact.status == MemoryEngineStatus.active &&
                    (fact.validUntil == null || fact.validUntil!.isAfter(now));
                if (stateOk) {
                  for (final source in fact.refs) {
                    if (sourceStates[_sourceRefKey(source)] !=
                        MemoryEngineSourceState.valid) {
                      stateOk = false;
                      break;
                    }
                  }
                }
                final evidenceItem = stateOk ? evidenceFor[ref] : null;
                if (evidenceItem != null) {
                  check = (revision: fact.revision, evidence: evidenceItem);
                }
              }
              factChecks[ref] = check;
            }
            final check = factChecks[ref];
            if (check == null) {
              evidenceOk = false;
              break;
            }
            evidence[ref] = check.evidence;
            refRevisions[ref] = check.revision;
          }
          var allowed =
              evidenceOk &&
              _claimRefRevisionsMatch(item.value['refRevisions'], refRevisions);
          if (allowed) {
            final fixed = item.claim.userCorrected
                ? const <String>{}
                : await correctedStatements();
            allowed =
                validateMemoryClaimDraft(
                  _draftOfClaim(item.claim),
                  evidence,
                  now,
                  correctedStatements: fixed,
                ) ==
                MemoryClaimReject.none;
          }
          if (!allowed) {
            denied++;
            continue;
          }
          items.add(item.claim);
          if (items.length >= limit) stopped = true;
        }
        if (budgetCut || accepted.length < batch.length) stopped = true;
        if (scanned >= maxRows || items.length >= limit) stopped = true;
      }

      for (var i = 0; i < rows.length; i++) {
        // Rows are decoded only when examined, never pre-decoded for a page.
        final row = rows[i];
        Map<String, dynamic>? value;
        try {
          final raw = jsonDecode(row.value);
          if (raw is Map) value = raw.cast<String, dynamic>();
        } catch (_) {
          value = null;
        }
        final claim = value == null ? null : _parseClaim(row.key, value);
        var isCandidate = false;
        MemoryAccessDecision? access;
        if (claim != null &&
            claim.assistantId == assistantId &&
            claim.status == MemoryClaimStatus.active &&
            claim.refs.isNotEmpty &&
            claim.refs.length <= memoryClaimMaxRefs) {
          access = policy.evaluate(
            MemoryAccessRequest(
              permissions: permissions,
              purpose: purpose,
              scope: MemoryEngineScope.assistant,
              targetAssistantId: assistantId,
              status: MemoryEngineStatus.active,
              sourceState: MemoryEngineSourceState.valid,
              now: now,
              validUntil: claim.until,
            ),
          );
          isCandidate = access.usable;
        }
        if (!isCandidate) {
          // Consume rows strictly in key order: flush earlier candidates so the
          // cursor never passes a row that has not been evaluated.
          if (pending.isNotEmpty) {
            await flush();
            if (stopped) break;
          }
          scanned++;
          lastProcessedKey = row.key;
          lastIndex = i;
          if (claim == null || claim.assistantId != assistantId) {
            unknown++;
          } else if (claim.status != MemoryClaimStatus.active ||
              claim.refs.isEmpty ||
              claim.refs.length > memoryClaimMaxRefs) {
            denied++;
          } else if (access?.kind == MemoryAccessKind.unknown) {
            unknown++;
          } else {
            denied++;
          }
          if (scanned >= maxRows || items.length >= limit) {
            stopped = true;
            break;
          }
          continue;
        }
        // Batch candidate facts so each fact row is read once per call.
        final newKeys = <String>[];
        for (final ref in claim!.refs) {
          if (!factChecks.containsKey(ref) && !pendingFactKeys.contains(ref)) {
            newKeys.add(ref);
          }
        }
        if (factChecks.length + pendingFactKeys.length + newKeys.length >
            maxFactKeys) {
          if (pending.isNotEmpty) {
            await flush();
            if (stopped) break;
          }
          final remainingKeys = <String>[
            for (final ref in claim.refs)
              if (!factChecks.containsKey(ref)) ref,
          ];
          if (factChecks.length + remainingKeys.length > maxFactKeys) {
            // Fact budget exhausted: stop before this claim so the cursor can
            // resume from the last consumed row.
            stopped = true;
            break;
          }
          pendingFactKeys.addAll(remainingKeys);
        } else {
          pendingFactKeys.addAll(newKeys);
        }
        pending.add((index: i, key: row.key, claim: claim, value: value!));
        if (pending.length >= candidateBatch) {
          await flush();
          if (stopped) break;
        }
      }
      if (stopped) {
        pendingPageRows = lastIndex + 1 < rows.length;
        break;
      }
      if (pending.isNotEmpty) {
        await flush();
        if (stopped) {
          pendingPageRows = lastIndex + 1 < rows.length;
          break;
        }
      }
      if (rows.length < pageSize) break;
      cursorKey = lastProcessedKey;
    }
    return finish();
  }

  String _sourceRefKey(MemoryEngineSourceRef ref) =>
      '${ref.stream}\u0000${ref.messageId}\u0000${ref.revision}';

  Future<Map<String, MemoryEngineSourceState>?> _sourceStatesForFacts(
    String assistantId,
    List<MemoryEngineFact> facts, {
    int maxRefs = 128,
  }) async {
    if (facts.isEmpty) return null;
    final refs =
        <String, ({String stream, String messageId, String revision})>{};
    for (final fact in facts) {
      if (fact.refs.isEmpty) return null;
      for (final ref in fact.refs) {
        refs[_sourceRefKey(ref)] = (
          stream: ref.stream,
          messageId: ref.messageId,
          revision: ref.revision,
        );
        if (refs.length > maxRefs) return null;
      }
    }
    if (refs.isEmpty) return null;
    final states = await _sourceStatesForRefs(assistantId, refs);
    return states.length == refs.length ? states : null;
  }

  /// Returns the kind of one active fact after ownership validation. It is
  /// used only to map a user correction to the closest manual memory type.
  Future<String?> activeFactKind({
    required String assistantId,
    required String factId,
  }) async {
    if (!factId.startsWith('$_facts${_key(assistantId)}.')) return null;
    final json = await _get(factId);
    final fact = json == null ? null : _parseFact(factId, json);
    if (fact == null ||
        fact.assistantId != assistantId ||
        fact.status != MemoryEngineStatus.active) {
      return null;
    }
    return fact.kind;
  }

  /// Reads fresh, still-accessible source excerpts for one active fact. The
  /// caller must present only the returned excerpts; nothing is cached.
  Future<List<MemoryEngineSourceSnippet>> readFactSources({
    required String assistantId,
    required String factId,
    required DateTime now,
    required MemoryEnginePermissions permissions,
    required MemoryEnginePurpose purpose,
    MemoryEnginePolicy policy = const MemoryEnginePolicy(),
    int maxSources = 4,
  }) async {
    if (permissions.assistantId != assistantId || maxSources <= 0) {
      return const [];
    }
    if (!factId.startsWith('$_facts${_key(assistantId)}.')) return const [];
    final json = await _get(factId);
    final fact = json == null ? null : _parseFact(factId, json);
    if (fact == null ||
        fact.assistantId != assistantId ||
        fact.status != MemoryEngineStatus.active ||
        !isR2WriterSafeText(fact.text)) {
      return const [];
    }
    final access = policy.evaluate(
      MemoryAccessRequest(
        permissions: permissions,
        purpose: purpose,
        scope: MemoryEngineScope.assistant,
        targetAssistantId: assistantId,
        status: fact.status,
        sourceState: MemoryEngineSourceState.valid,
        now: now,
        validUntil: fact.validUntil,
      ),
    );
    if (!access.usable) return const [];
    final states = await _sourceStatesForFacts(assistantId, [fact]);
    if (states == null) return const [];
    if (fact.refs.any(
      (ref) => states[_sourceRefKey(ref)] != MemoryEngineSourceState.valid,
    )) {
      return const [];
    }
    return _readSourceSnippets([fact], maxSources);
  }

  /// Reads fresh, still-accessible source excerpts behind a claim. Every
  /// referenced fact, source revision and evidence gate is revalidated first.
  Future<List<MemoryEngineSourceSnippet>> readClaimSources({
    required String assistantId,
    required String claimId,
    required DateTime now,
    required MemoryEnginePermissions permissions,
    required MemoryEnginePurpose purpose,
    MemoryEnginePolicy policy = const MemoryEnginePolicy(),
    int maxSources = 4,
  }) async {
    if (permissions.assistantId != assistantId || maxSources <= 0) {
      return const [];
    }
    if (!claimId.startsWith('$_claims${_key(assistantId)}.')) return const [];
    final json = await _get(claimId);
    final claim = json == null ? null : _parseClaim(claimId, json);
    if (claim == null ||
        claim.assistantId != assistantId ||
        claim.status != MemoryClaimStatus.active ||
        claim.refs.isEmpty ||
        claim.refs.length > 32) {
      return const [];
    }
    final access = policy.evaluate(
      MemoryAccessRequest(
        permissions: permissions,
        purpose: purpose,
        scope: MemoryEngineScope.assistant,
        targetAssistantId: assistantId,
        status: MemoryEngineStatus.active,
        sourceState: MemoryEngineSourceState.valid,
        now: now,
        validUntil: claim.until,
        evidenceKnown: isR2WriterSafeText(claim.statement),
      ),
    );
    if (!access.usable) return const [];
    final facts = <MemoryEngineFact>[];
    final refRevisions = <String, int>{};
    for (final ref in claim.refs) {
      if (!ref.startsWith('$_facts${_key(assistantId)}.')) return const [];
      final factJson = await _get(ref);
      final fact = factJson == null ? null : _parseFact(ref, factJson);
      if (fact == null ||
          fact.assistantId != assistantId ||
          fact.status != MemoryEngineStatus.active ||
          (fact.validUntil != null && !fact.validUntil!.isAfter(now)) ||
          !isR2WriterSafeText(fact.text)) {
        return const [];
      }
      facts.add(fact);
      refRevisions[ref] = fact.revision;
    }
    if (!_claimRefRevisionsMatch(json?['refRevisions'], refRevisions)) {
      return const [];
    }
    final states = await _sourceStatesForFacts(assistantId, facts);
    if (states == null) return const [];
    for (final fact in facts) {
      if (fact.refs.any(
        (ref) => states[_sourceRefKey(ref)] != MemoryEngineSourceState.valid,
      )) {
        return const [];
      }
    }
    final evidence = <String, MemoryClaimEvidence>{};
    for (final fact in facts) {
      final item = await _evidenceForFact(fact);
      if (item == null) return const [];
      evidence[fact.id] = item;
    }
    final fixed = claim.userCorrected
        ? const <String>{}
        : await _correctedClaimStatements(assistantId);
    if (validateMemoryClaimDraft(
          _draftOfClaim(claim),
          evidence,
          now,
          correctedStatements: fixed,
        ) !=
        MemoryClaimReject.none) {
      return const [];
    }
    return _readSourceSnippets(facts, maxSources);
  }

  Future<List<MemoryEngineSourceSnippet>> _readSourceSnippets(
    List<MemoryEngineFact> facts,
    int maxSources,
  ) async {
    final uniqueRefs = <String, ({String stream, String messageId})>{};
    for (final fact in facts) {
      for (final ref in fact.refs) {
        uniqueRefs.putIfAbsent(
          '${ref.stream}\u0000${ref.messageId}',
          () => (stream: ref.stream, messageId: ref.messageId),
        );
      }
    }
    final candidates = uniqueRefs.entries.take(32).toList(growable: false);
    final removedStreams = <String, bool>{};
    final accessible = <({String stream, String messageId})>[];
    for (final entry in candidates) {
      final ref = entry.value;
      final removed =
          removedStreams[ref.stream] ?? await isActivityRemoved(ref.stream);
      removedStreams[ref.stream] = removed;
      if (!removed) accessible.add(ref);
    }
    final snippets = <MemoryEngineSourceSnippet>[];
    for (final chunk in _chunks(accessible, 16)) {
      final where = List.filled(
        chunk.length,
        '(m.conversation_id=? AND m.id=?)',
      ).join(' OR ');
      final vars = <Variable<Object>>[];
      for (final ref in chunk) {
        vars.add(Variable<String>(ref.stream));
        vars.add(Variable<String>(ref.messageId));
      }
      final rows = await _db.customSelect('''
SELECT m.conversation_id AS stream_key, m.id, m.timestamp AS at,
 c.title AS title, p.payload AS body
FROM message_rows m
JOIN conversation_rows c ON c.id=m.conversation_id
JOIN message_part_rows p ON p.revision_id=m.id AND p.kind='text'
  AND p.ordinal=(
    SELECT MIN(x.ordinal) FROM message_part_rows x
    WHERE x.revision_id=m.id AND x.kind='text'
  )
WHERE ($where)
  AND m.role='user' AND m.is_streaming=0
  AND m.sender_id IS NULL
  AND length(p.payload)<=6000
  AND length(CAST(p.payload AS BLOB))<=24000
''', variables: vars).get();
      final byPair = <String, ({String title, String text, int at})>{};
      for (final row in rows) {
        final body = row.readNullable<String>('body');
        if (body == null || body.isEmpty) continue;
        final text = safeContinuitySnippet(body, limit: 300);
        if (text.isEmpty) continue;
        final stream = row.read<String>('stream_key');
        final id = row.read<String>('id');
        byPair['$stream\u0000$id'] = (
          title: (row.readNullable<String>('title') ?? '').trim(),
          text: text,
          at: row.readNullable<int>('at') ?? 0,
        );
      }
      for (final ref in chunk) {
        final item = byPair['${ref.stream}\u0000${ref.messageId}'];
        if (item == null) continue;
        snippets.add(
          MemoryEngineSourceSnippet(
            title: item.title,
            text: item.text,
            at: item.at > 0
                ? DateTime.fromMicrosecondsSinceEpoch(item.at, isUtc: true)
                : null,
          ),
        );
        if (snippets.length >= maxSources) {
          return List.unmodifiable(snippets);
        }
      }
    }
    return List.unmodifiable(snippets);
  }

  /// True when at least one active claim still cites a dependency fact that
  /// has expired (or is no longer active). Such claims are already hidden on
  /// every read; marking claims dirty lets the next consolidation pass retire
  /// them instead of leaving stale rows active forever.
  Future<bool> _hasExpiredDependencyClaim(
    String assistantId,
    DateTime now,
  ) async {
    final rows = await _db
        .customSelect(
          'SELECT key,value FROM chat_storage_meta_rows WHERE key GLOB ? '
          "AND json_valid(value)=1 AND json_extract(value,'\$.status')='active' "
          'LIMIT 64',
          variables: [Variable<String>('${_claimPrefix(assistantId)}*')],
        )
        .get();
    final expiredRefs = <String>{};
    for (final row in rows) {
      try {
        final value = jsonDecode(row.read<String>('value'));
        if (value is! Map) continue;
        final claim = _parseClaim(
          row.read<String>('key'),
          value.cast<String, dynamic>(),
        );
        if (claim == null ||
            claim.assistantId != assistantId ||
            claim.status != MemoryClaimStatus.active) {
          continue;
        }
        for (final ref in claim.refs) {
          if (expiredRefs.contains(ref)) continue;
          final factJson = await _get(ref);
          if (factJson == null) continue;
          final fact = _parseFact(ref, factJson);
          if (fact == null ||
              fact.status != MemoryEngineStatus.active ||
              (fact.validUntil != null && !fact.validUntil!.isAfter(now))) {
            expiredRefs.add(ref);
          }
        }
      } catch (_) {
        // Unreadable claim rows cannot prove an expired dependency.
      }
    }
    return expiredRefs.isNotEmpty;
  }

  /// Content-free snapshot of the stored active dependency state. Both the
  /// producer and consumers use this single definition so expiry, policy
  /// filtering or a read limit can never make two snapshots disagree.
  Future<String> _claimDependencySnapshot(String assistantId) async {
    final facts = <Object?>[];
    for (final row in await _factRows(assistantId)) {
      final fact = _parseFact(row.key, row.value);
      if (fact == null || fact.assistantId != assistantId) continue;
      if (fact.status != MemoryEngineStatus.active) continue;
      facts.add([row.key, row.value['revision']]);
    }
    facts.sort((a, b) {
      final left = (a as List)[0] as String;
      final right = (b as List)[0] as String;
      return left.compareTo(right);
    });
    final claimRows = <Object?>[];
    for (final entry in await _claimEntries(assistantId)) {
      final claim = _parseClaim(entry.key, entry.value);
      if (claim == null || claim.assistantId != assistantId) continue;
      if (claim.status != MemoryClaimStatus.active) continue;
      claimRows.add([claim.id, claim.revision]);
    }
    claimRows.sort((a, b) {
      final left = (a as List)[0] as String;
      final right = (b as List)[0] as String;
      return left.compareTo(right);
    });
    return _digest([facts, claimRows]);
  }

  /// Input for one incremental synthesis pass or one rebuild batch.
  Future<MemoryConsolidationInput> readConsolidationInput({
    required String assistantId,
    required DateTime now,
    required MemoryEnginePermissions permissions,
    MemoryEnginePolicy policy = const MemoryEnginePolicy(),
    int factLimit = 100,
  }) async {
    final factsRead = await readEngineFacts(
      assistantId: assistantId,
      now: now,
      permissions: permissions,
      purpose: MemoryEnginePurpose.maintenance,
      policy: policy,
      limit: factLimit,
    );
    final claimsRead = await readEngineClaims(
      assistantId: assistantId,
      now: now,
      permissions: permissions,
      purpose: MemoryEnginePurpose.maintenance,
      policy: policy,
      limit: 100,
    );
    final evidence = await _usableEvidence(assistantId, now: now);
    final facts = <MemoryConsolidationFact>[];
    for (final fact in factsRead.usable) {
      final item = evidence[fact.id];
      if (item == null) continue;
      facts.add(
        MemoryConsolidationFact(
          fact: fact,
          roots: item.roots.map((root) => root.rootStream).toSet().length,
          evidence: item,
        ),
      );
    }
    final snapshot = await _claimDependencySnapshot(assistantId);
    var dirty = await claimsDirty(assistantId);
    if (!dirty && await _hasExpiredDependencyClaim(assistantId, now)) {
      await _markClaimsDirty(assistantId, 'dependency_expired');
      dirty = true;
    }
    return MemoryConsolidationInput(
      facts: List.unmodifiable(facts),
      claims: claimsRead.usable,
      snapshot: snapshot,
      dirty: dirty,
      truncated: factsRead.truncated || claimsRead.truncated,
    );
  }

  /// Re-validates consolidation source dependencies after the model permit is
  /// acquired and before the model call starts. The queued task may have
  /// waited behind another call while a fact expired, changed or its source
  /// was removed/excluded; any difference aborts cleanly as [stale].
  Future<bool> consolidationDependenciesUnchanged({
    required String assistantId,
    required DateTime now,
    required MemoryEnginePermissions permissions,
    required List<MemoryConsolidationFact> facts,
    required String snapshot,
    MemoryEnginePolicy policy = const MemoryEnginePolicy(),
    int factLimit = 100,
  }) async {
    if (permissions.assistantId != assistantId) return false;
    final currentSnapshot = await _claimDependencySnapshot(assistantId);
    if (currentSnapshot != snapshot) return false;
    final readable = await readEngineFacts(
      assistantId: assistantId,
      now: now,
      permissions: permissions,
      purpose: MemoryEnginePurpose.maintenance,
      policy: policy,
      limit: factLimit,
    );
    final usable = {for (final fact in readable.usable) fact.id: fact};
    for (final item in facts) {
      final current = usable[item.fact.id];
      if (current == null ||
          current.revision != item.fact.revision ||
          current.kind != item.fact.kind ||
          current.text != item.fact.text ||
          current.validUntil != item.fact.validUntil) {
        return false;
      }
    }
    return true;
  }

  Map<String, Object?> _serializeDraft(MemoryClaimDraft draft) => {
    'type': memoryClaimTypeName(draft.type),
    'statement': draft.statement,
    'when': draft.when,
    'exceptions': draft.exceptions,
    'refs': draft.refs,
    'until': draft.until?.toUtc().toIso8601String(),
  };

  MemoryClaimDraft? _parseStoredDraft(Object? raw) {
    if (raw is! Map) return null;
    final type = raw['type'];
    final statement = raw['statement'];
    final when = raw['when'];
    final exceptions = raw['exceptions'];
    final refs = raw['refs'];
    if (type is! String ||
        statement is! String ||
        when is! String ||
        exceptions is! List ||
        refs is! List) {
      return null;
    }
    final parsedType = memoryClaimTypeFromName(type);
    if (parsedType == null) return null;
    final parsedRefs = <String>[];
    for (final ref in refs) {
      if (ref is! String) return null;
      parsedRefs.add(ref);
    }
    final parsedExceptions = <String>[];
    for (final item in exceptions) {
      if (item is! String) return null;
      parsedExceptions.add(item);
    }
    DateTime? until;
    final rawUntil = raw['until'];
    if (rawUntil != null) {
      if (rawUntil is! String) return null;
      try {
        until = DateTime.parse(rawUntil);
      } catch (_) {
        return null;
      }
    }
    return MemoryClaimDraft(
      type: parsedType,
      statement: statement,
      when: when,
      exceptions: List.unmodifiable(parsedExceptions),
      refs: List.unmodifiable(parsedRefs),
      until: until,
    );
  }

  /// Incremental apply: only claims overlapping the newly proposed refs (or
  /// claims whose dependencies are no longer valid) are replaced; every
  /// uncovered existing claim survives a model omission untouched.
  Future<MemoryConsolidationOutcome> applyIncrementalClaims({
    required String assistantId,
    required DateTime now,
    required List<MemoryClaimDraft> drafts,
    required String expectedSnapshot,
    bool Function()? stillAllowed,
  }) async {
    return _db
        .transaction(() async {
          if (stillAllowed != null && !stillAllowed()) {
            return MemoryConsolidationOutcome.denied;
          }
          final evidence = await _usableEvidence(assistantId, now: now);
          final snapshot = await _claimDependencySnapshot(assistantId);
          if (snapshot != expectedSnapshot) {
            return MemoryConsolidationOutcome.stale;
          }
          final active = <MemoryEngineClaim>[];
          final rawById = <String, Map<String, dynamic>>{};
          final pendingIds = <String>{};
          for (final entry in await _claimEntries(assistantId)) {
            final claim = _parseClaim(entry.key, entry.value);
            if (claim == null || claim.assistantId != assistantId) continue;
            if (entry.value['pendingOperation'] is String &&
                (entry.value['pendingOperation'] as String).isNotEmpty) {
              pendingIds.add(claim.id);
              continue;
            }
            if (claim.status == MemoryClaimStatus.active) {
              active.add(claim);
              rawById[claim.id] = entry.value;
            }
          }
          final corrected = await _correctedClaimStatements(assistantId);
          if (stillAllowed != null && !stillAllowed()) {
            return MemoryConsolidationOutcome.denied;
          }
          final nowMs = now.toUtc().millisecondsSinceEpoch;
          final archived = <String>{};
          Future<bool> archive(
            MemoryEngineClaim claim,
            String reason, {
            String? supersededBy,
          }) async {
            if (!archived.add(claim.id)) return false;
            final current = await _get(claim.id);
            if (current == null) return false;
            await _put(claim.id, {
              ...current,
              'status': 'archived',
              'revision': claim.revision + 1,
              'archivedAt': nowMs,
              'archiveReason': reason,
              if (supersededBy != null) 'supersededBy': supersededBy,
            });
            return true;
          }

          var changed = false;
          for (final claim in active) {
            if (claim.userCorrected) continue;
            final refRevisions = await _factRefRevisionsFor(
              claim.refs,
              now: now,
            );
            final revisionsCurrent =
                refRevisions != null &&
                _claimRefRevisionsMatch(
                  rawById[claim.id]?['refRevisions'],
                  refRevisions,
                );
            final valid =
                revisionsCurrent &&
                claim.refs.every(evidence.containsKey) &&
                validateMemoryClaimDraft(
                      _draftOfClaim(claim),
                      evidence,
                      now,
                      correctedStatements: corrected,
                    ) ==
                    MemoryClaimReject.none;
            if (!valid && await archive(claim, 'dependency_invalid')) {
              changed = true;
            }
          }
          final writtenClaims =
              <String, ({String id, String statement, int revision})>{};
          for (final draft in drafts) {
            if (validateMemoryClaimDraft(
                  draft,
                  evidence,
                  now,
                  correctedStatements: corrected,
                ) !=
                MemoryClaimReject.none) {
              continue;
            }
            final key = _claimKeyFor(assistantId, draft);
            if (pendingIds.contains(key)) continue;
            MemoryEngineClaim? existing;
            for (final claim in active) {
              if (claim.id == key) {
                existing = claim;
                break;
              }
            }
            if (existing != null && existing.userCorrected) continue;
            ({String id, String statement, int revision})? conflictTarget;
            for (final claim in active) {
              if (claim.id == key ||
                  archived.contains(claim.id) ||
                  detectMemoryConflict(
                        existing: claim.statement,
                        candidate: draft.statement,
                      ) ==
                      null) {
                continue;
              }
              conflictTarget = (
                id: claim.id,
                statement: claim.statement,
                revision: claim.revision,
              );
              break;
            }
            if (conflictTarget == null) {
              for (final pending in writtenClaims.values) {
                if (detectMemoryConflict(
                      existing: pending.statement,
                      candidate: draft.statement,
                    ) !=
                    null) {
                  conflictTarget = pending;
                  break;
                }
              }
            }
            if (conflictTarget != null) {
              final review = await putReviewCandidate(
                assistantId: assistantId,
                kind: 'claim',
                statement: draft.statement,
                replaces: conflictTarget.statement,
                reason: 'conflict',
                targetClaimId: conflictTarget.id,
                targetClaimRevision: conflictTarget.revision,
                now: now,
              );
              if (review == null) {
                throw StateError('claim_conflict_review_not_stored');
              }
              continue;
            }
            final refRevisions = await _factRefRevisionsFor(
              draft.refs,
              now: now,
            );
            if (refRevisions == null) continue;
            for (final claim in active) {
              if (claim.id == key ||
                  claim.userCorrected ||
                  archived.contains(claim.id)) {
                continue;
              }
              // A shared type or overlapping fact set is not enough to retire
              // an existing conclusion: different conditions/project fields
              // may coexist. Only an identical claim identity above replaces
              // it; explicit corrections retire older targets through their
              // own validated transaction.
            }
            final previous = await _get(key);
            final revision =
                (previous?['revision'] is int
                    ? previous!['revision'] as int
                    : 0) +
                1;
            await _put(key, {
              'v': 1,
              'assistant': assistantId,
              'type': memoryClaimTypeName(draft.type),
              'statement': draft.statement,
              'when': draft.when,
              'exceptions': draft.exceptions,
              'refs': draft.refs,
              'refRevisions': refRevisions,
              'until': draft.until?.toUtc().toIso8601String(),
              'status': 'active',
              'revision': revision,
              'userCorrected': false,
              'createdAt': previous?['createdAt'] ?? nowMs,
              'updatedAt': nowMs,
            });
            writtenClaims[key] = (
              id: key,
              statement: draft.statement,
              revision: revision,
            );
            changed = true;
          }
          await _clearClaimsDirty(assistantId);
          if (changed) _bumpEpoch();
          return changed
              ? MemoryConsolidationOutcome.applied
              : MemoryConsolidationOutcome.unchanged;
        })
        .then(
          (value) => value,
          onError: (_) => MemoryConsolidationOutcome.failed,
        );
  }

  Future<Map<String, dynamic>?> _rebuildState(String assistant) =>
      _get(_claimStateKey(assistant));

  String _claimDiagnosticKey(String assistant) =>
      '$_claimRebuild${_key(assistant)}.diagnostic';

  /// Persists only fixed, content-free diagnostic metadata for the latest
  /// consolidation run. Never called with prompts, responses or memory text.
  Future<void> recordConsolidationDiagnostic({
    required String assistantId,
    required MemoryConsolidationDiagnostic diagnostic,
  }) async {
    await _put(_claimDiagnosticKey(assistantId), diagnostic.toJson());
  }

  Future<MemoryConsolidationDiagnostic?> readConsolidationDiagnostic(
    String assistantId,
  ) async {
    final raw = await _get(_claimDiagnosticKey(assistantId));
    return raw == null ? null : MemoryConsolidationDiagnostic.fromJson(raw);
  }

  String _selectionMetaKey(String assistant) =>
      '$_claimRebuild${_key(assistant)}.selection';

  /// Bounded, content-free metadata for the most recent actual dispatch. The
  /// caller records only fixed counts/flags, never text or source identifiers.
  Future<void> recordSelectionMeta({
    required String assistantId,
    required MemorySelectionMeta meta,
  }) async {
    await _put(_selectionMetaKey(assistantId), meta.toJson());
  }

  Future<MemorySelectionMeta?> readSelectionMeta(String assistantId) async {
    final raw = await _get(_selectionMetaKey(assistantId));
    return raw == null ? null : MemorySelectionMeta.fromJson(raw);
  }

  Future<void> _clearClaimDrafts(String assistant) async {
    await _db.customStatement(
      'DELETE FROM chat_storage_meta_rows WHERE key GLOB ?',
      ['$_claimDraft${_key(assistant)}.*'],
    );
    await _db.customStatement(
      'DELETE FROM chat_storage_meta_rows WHERE key=?',
      [_claimStateKey(assistant)],
    );
  }

  /// Starts or resumes a rebuild. A different snapshot discards stale drafts;
  /// the same snapshot resumes completed batches without re-calling the model.
  Future<bool> startClaimRebuild({
    required String assistantId,
    required String snapshot,
    required int totalBatches,
  }) async {
    final state = await _rebuildState(assistantId);
    if (state != null &&
        state['v'] == 1 &&
        state['snapshot'] == snapshot &&
        state['totalBatches'] == totalBatches) {
      return true;
    }
    await _clearClaimDrafts(assistantId);
    await _put(_claimStateKey(assistantId), {
      'v': 1,
      'assistant': assistantId,
      'snapshot': snapshot,
      'totalBatches': totalBatches,
      'completed': <int>[],
      'at': DateTime.now().toUtc().millisecondsSinceEpoch,
    });
    return true;
  }

  /// Counts only; never returns draft text. Used by the management UI before
  /// a rebuild starts or after it was stopped. Only batches with a present,
  /// structurally intact draft row count as completed.
  Future<ClaimRebuildProgress> readClaimRebuildProgress(
    String assistantId,
  ) async {
    final state = await readClaimRebuildState(assistantId);
    if (state.totalBatches <= 0) return ClaimRebuildProgress.empty;
    return ClaimRebuildProgress(
      completed: state.completed.length,
      total: state.totalBatches,
    );
  }

  Future<ClaimRebuildState> readClaimRebuildState(String assistantId) async {
    final state = await _rebuildState(assistantId);
    if (state == null || state['v'] != 1) {
      return const ClaimRebuildState(
        snapshot: '',
        totalBatches: 0,
        completed: [],
        drafts: [],
      );
    }
    final snapshot = state['snapshot'];
    final total = state['totalBatches'];
    if (snapshot is! String || total is! int || total <= 0) {
      return const ClaimRebuildState(
        snapshot: '',
        totalBatches: 0,
        completed: [],
        drafts: [],
      );
    }
    final draftEntries = await _db
        .customSelect(
          'SELECT value FROM chat_storage_meta_rows WHERE key GLOB ? ORDER BY key',
          variables: [Variable<String>('$_claimDraft${_key(assistantId)}.*')],
        )
        .get();
    final draftsByBatch = <int, List<MemoryClaimDraft>>{};
    final invalidBatches = <int>{};
    for (final row in draftEntries) {
      try {
        final value = jsonDecode(row.read<String>('value'));
        if (value is! Map || value['v'] != 1 || value['snapshot'] != snapshot) {
          continue;
        }
        final batch = value['batch'];
        final rawClaims = value['claims'];
        if (batch is! int ||
            batch < 0 ||
            batch >= total ||
            rawClaims is! List) {
          continue;
        }
        if (invalidBatches.contains(batch) ||
            draftsByBatch.containsKey(batch)) {
          invalidBatches.add(batch);
          draftsByBatch.remove(batch);
          continue;
        }
        final parsed = <MemoryClaimDraft>[];
        var intact = true;
        for (final raw in rawClaims) {
          final draft = _parseStoredDraft(raw);
          if (draft == null) {
            intact = false;
            break;
          }
          parsed.add(draft);
        }
        if (!intact) {
          invalidBatches.add(batch);
          continue;
        }
        draftsByBatch[batch] = parsed;
      } catch (_) {
        // Corrupt draft rows are ignored and their batch stays incomplete.
      }
    }
    final completed = draftsByBatch.keys.toList()..sort();
    final drafts = <MemoryClaimDraft>[];
    for (final batch in completed) {
      drafts.addAll(draftsByBatch[batch]!);
    }
    return ClaimRebuildState(
      snapshot: snapshot,
      totalBatches: total,
      completed: List.unmodifiable(completed),
      drafts: List.unmodifiable(drafts),
    );
  }

  /// Rechecks every proposed draft in one bounded read. Valid siblings remain
  /// independently usable; rejected candidates are counted by safe reason.
  Future<MemoryClaimDraftCheck> checkClaimDrafts({
    required String assistantId,
    required List<MemoryClaimDraft> drafts,
    required DateTime now,
  }) async {
    if (drafts.isEmpty) return MemoryClaimDraftCheck.empty;
    final evidence = await _usableEvidence(assistantId, now: now);
    final corrected = await _correctedClaimStatements(assistantId);
    final accepted = <int>[];
    final reasons = <String, int>{};
    for (var i = 0; i < drafts.length; i++) {
      final draft = drafts[i];
      final reason = validateMemoryClaimDraft(
        draft,
        evidence,
        now,
        correctedStatements: corrected,
      );
      final unsafe = !isR2WriterSafeText(draft.statement);
      if (unsafe || reason != MemoryClaimReject.none) {
        final name = unsafe ? 'unsafe_text' : reason.name;
        reasons[name] = (reasons[name] ?? 0) + 1;
        continue;
      }
      accepted.add(i);
    }
    return MemoryClaimDraftCheck(
      acceptedIndexes: List.unmodifiable(accepted),
      rejectedReasons: Map.unmodifiable(reasons),
    );
  }

  /// Validates every proposed rebuild draft before it can be stored as a
  /// completed batch. Ineligible drafts fail the batch instead of being
  /// silently skipped later during the atomic swap.
  Future<bool> validateClaimRebuildDrafts({
    required String assistantId,
    required List<MemoryClaimDraft> drafts,
    required DateTime now,
  }) async {
    final evidence = await _usableEvidence(assistantId, now: now);
    final corrected = await _correctedClaimStatements(assistantId);
    for (final draft in drafts) {
      if (!isR2WriterSafeText(draft.statement) ||
          validateMemoryClaimDraft(
                draft,
                evidence,
                now,
                correctedStatements: corrected,
              ) !=
              MemoryClaimReject.none) {
        return false;
      }
    }
    return true;
  }

  Future<bool> writeClaimRebuildBatch({
    required String assistantId,
    required String snapshot,
    required int batch,
    required List<MemoryClaimDraft> drafts,
    bool Function()? stillAllowed,
  }) async {
    return _db.transaction(() async {
      if (stillAllowed != null && !stillAllowed()) return false;
      final state = await _rebuildState(assistantId);
      final total = state?['totalBatches'];
      if (state == null ||
          state['v'] != 1 ||
          state['assistant'] != assistantId ||
          state['snapshot'] != snapshot ||
          total is! int ||
          batch < 0 ||
          batch >= total) {
        return false;
      }
      final completed = <int>{
        if (state['completed'] is List)
          for (final item in state['completed'] as List)
            if (item is int && item >= 0 && item < total) item,
        batch,
      }.toList()..sort();
      await _put(
        '$_claimDraft${_key(assistantId)}.${_digest([snapshot, batch])}',
        {
          'v': 1,
          'snapshot': snapshot,
          'batch': batch,
          'claims': [for (final draft in drafts) _serializeDraft(draft)],
        },
      );
      await _put(_claimStateKey(assistantId), {
        ...state,
        'completed': completed,
      });
      return true;
    });
  }

  /// Swaps all rebuilt claims atomically. It re-checks the fact snapshot and
  /// every draft dependency inside the transaction; any change keeps the old
  /// valid version and leaves drafts isolated.
  Future<MemoryConsolidationOutcome> commitClaimRebuild({
    required String assistantId,
    required DateTime now,
    required String snapshot,
    bool Function()? stillAllowed,
  }) async {
    return _db.transaction(() async {
      if (stillAllowed != null && !stillAllowed()) {
        return MemoryConsolidationOutcome.denied;
      }
      final state = await _rebuildState(assistantId);
      if (state == null ||
          state['v'] != 1 ||
          state['assistant'] != assistantId ||
          state['snapshot'] != snapshot ||
          state['totalBatches'] is! int) {
        return MemoryConsolidationOutcome.stale;
      }
      final read = await readClaimRebuildState(assistantId);
      final completed = read.completed.toSet();
      final covered =
          read.totalBatches > 0 &&
          read.totalBatches == state['totalBatches'] &&
          read.snapshot == snapshot &&
          completed.length == read.totalBatches &&
          List<int>.generate(
            read.totalBatches,
            (index) => index,
          ).every(completed.contains);
      if (!covered) return MemoryConsolidationOutcome.stale;
      final currentSnapshot = await _claimDependencySnapshot(assistantId);
      if (currentSnapshot != snapshot) {
        await _clearClaimDrafts(assistantId);
        return MemoryConsolidationOutcome.stale;
      }
      final evidence = await _usableEvidence(assistantId, now: now);
      final corrected = await _correctedClaimStatements(assistantId);
      for (final draft in read.drafts) {
        if (!isR2WriterSafeText(draft.statement) ||
            validateMemoryClaimDraft(
                  draft,
                  evidence,
                  now,
                  correctedStatements: corrected,
                ) !=
                MemoryClaimReject.none) {
          await _clearClaimDrafts(assistantId);
          return MemoryConsolidationOutcome.failed;
        }
      }
      if (stillAllowed != null && !stillAllowed()) {
        return MemoryConsolidationOutcome.denied;
      }
      final nowMs = now.toUtc().millisecondsSinceEpoch;
      final kept = <String, Map<String, dynamic>>{};
      final keptIds = <String>{};
      final keptClaims = <MemoryEngineClaim>[];
      for (final entry in await _claimEntries(assistantId)) {
        final claim = _parseClaim(entry.key, entry.value);
        if (entry.value['pendingOperation'] is String &&
            (entry.value['pendingOperation'] as String).isNotEmpty) {
          // A claim parked for a cross-store correction stays hidden and
          // untouched until that operation completes or is cancelled.
          keptIds.add(entry.key);
          kept[entry.key] = {...entry.value};
          continue;
        }
        if (claim == null ||
            claim.assistantId != assistantId ||
            claim.status != MemoryClaimStatus.active) {
          continue;
        }
        if (claim.userCorrected) {
          keptIds.add(claim.id);
          kept[claim.id] = {...entry.value};
          keptClaims.add(claim);
          continue;
        }
        // Model omission is not evidence that an old conclusion became false.
        // Keep an existing active claim only when its own cited evidence still
        // validates under the current gate; a new draft with the same key
        // below overwrites it, and a corrected/expired dependency removes it.
        final stillValid =
            claim.refs.every(evidence.containsKey) &&
            validateMemoryClaimDraft(
                  _draftOfClaim(claim),
                  evidence,
                  now,
                  correctedStatements: corrected,
                ) ==
                MemoryClaimReject.none;
        if (stillValid) {
          keptIds.add(claim.id);
          kept[claim.id] = {...entry.value};
          keptClaims.add(claim);
        }
      }
      final written = <String, Map<String, Object?>>{};
      final writtenClaims =
          <String, ({String id, String statement, int revision})>{};
      for (final draft in read.drafts) {
        final key = _claimKeyFor(assistantId, draft);
        final keptExisting = keptClaims.where((claim) => claim.id == key);
        if (keptExisting.isNotEmpty && keptExisting.first.userCorrected) {
          continue;
        }
        if (keptIds.contains(key)) {
          // The regenerated draft replaces an old valid claim with the same
          // identity; it is revalidated and written below.
          keptIds.remove(key);
          kept.remove(key);
          keptClaims.removeWhere((claim) => claim.id == key);
        }
        final alreadyWritten = written[key];
        if (alreadyWritten != null) {
          // Duplicate candidate across batches: merge evidence refs in a
          // deterministic union instead of letting the last batch win or
          // bumping the revision twice.
          final oldRefs = (alreadyWritten['refs'] as List)
              .cast<String>()
              .toSet();
          final beforeRefs = oldRefs.length;
          oldRefs.addAll(draft.refs);
          if (oldRefs.length != beforeRefs) {
            final mergedRefs = oldRefs.toList()..sort();
            final refRevisions = await _factRefRevisionsFor(
              mergedRefs,
              now: now,
            );
            if (refRevisions == null) {
              return MemoryConsolidationOutcome.failed;
            }
            alreadyWritten['refs'] = mergedRefs;
            alreadyWritten['refRevisions'] = refRevisions;
          }
          continue;
        }
        ({String id, String statement, int revision})? conflictTarget;
        for (final claim in keptClaims) {
          if (detectMemoryConflict(
                existing: claim.statement,
                candidate: draft.statement,
              ) !=
              null) {
            conflictTarget = (
              id: claim.id,
              statement: claim.statement,
              revision: claim.revision,
            );
            break;
          }
        }
        if (conflictTarget == null) {
          for (final pending in writtenClaims.values) {
            if (detectMemoryConflict(
                  existing: pending.statement,
                  candidate: draft.statement,
                ) !=
                null) {
              conflictTarget = pending;
              break;
            }
          }
        }
        if (conflictTarget != null) {
          final review = await putReviewCandidate(
            assistantId: assistantId,
            kind: 'claim',
            statement: draft.statement,
            replaces: conflictTarget.statement,
            reason: 'conflict',
            targetClaimId: conflictTarget.id,
            targetClaimRevision: conflictTarget.revision,
            now: now,
          );
          if (review == null) {
            throw StateError('claim_conflict_review_not_stored');
          }
          continue;
        }
        final refRevisions = await _factRefRevisionsFor(draft.refs, now: now);
        if (refRevisions == null) {
          return MemoryConsolidationOutcome.failed;
        }
        final previous = written[key];
        final revision =
            (previous?['revision'] is int ? previous!['revision'] as int : 0) +
            1;
        written[key] = {
          'v': 1,
          'assistant': assistantId,
          'type': memoryClaimTypeName(draft.type),
          'statement': draft.statement,
          'when': draft.when,
          'exceptions': draft.exceptions,
          'refs': draft.refs,
          'refRevisions': refRevisions,
          'until': draft.until?.toUtc().toIso8601String(),
          'status': 'active',
          'revision': revision,
          'userCorrected': false,
          'createdAt': previous?['createdAt'] ?? nowMs,
          'updatedAt': nowMs,
        };
        writtenClaims[key] = (
          id: key,
          statement: draft.statement,
          revision: revision,
        );
      }
      await _db.customStatement(
        'DELETE FROM chat_storage_meta_rows WHERE key GLOB ?',
        ['$_claims${_key(assistantId)}.*'],
      );
      for (final entry in kept.entries) {
        await _put(entry.key, entry.value);
      }
      for (final entry in written.entries) {
        await _put(entry.key, entry.value);
      }
      await _clearClaimDrafts(assistantId);
      await _clearClaimsDirty(assistantId);
      _bumpEpoch();
      return MemoryConsolidationOutcome.applied;
    });
  }

  Future<void> abortClaimRebuild(String assistantId) =>
      _clearClaimDrafts(assistantId);

  Future<MemoryEngineControlResult> correctClaim({
    required String assistantId,
    required String claimKey,
    required int expectedRevision,
    required DateTime now,
    String? statement,
    String? when,
    List<String>? exceptions,
  }) => _db.transaction(() async {
    final current = await _get(claimKey);
    final claim = current == null ? null : _parseClaim(claimKey, current);
    if (claim == null || claim.assistantId != assistantId) {
      return const MemoryEngineControlResult(
        MemoryEngineControlStatus.notFound,
      );
    }
    if (claim.status != MemoryClaimStatus.active) {
      return const MemoryEngineControlResult(MemoryEngineControlStatus.denied);
    }
    if (claim.revision != expectedRevision) {
      return const MemoryEngineControlResult(
        MemoryEngineControlStatus.conflict,
      );
    }
    final draft = MemoryClaimDraft(
      type: claim.type,
      statement: (statement ?? claim.statement).trim(),
      when: (when ?? claim.when).trim(),
      exceptions: List.unmodifiable(exceptions ?? claim.exceptions),
      refs: claim.refs,
      until: claim.until,
    );
    final evidence = await _usableEvidence(assistantId, now: now);
    if (validateMemoryClaimDraft(draft, evidence, now) !=
        MemoryClaimReject.none) {
      return const MemoryEngineControlResult(MemoryEngineControlStatus.denied);
    }
    final refRevisions = await _factRefRevisionsFor(draft.refs, now: now);
    if (refRevisions == null) {
      return const MemoryEngineControlResult(MemoryEngineControlStatus.denied);
    }
    final nowMs = now.toUtc().millisecondsSinceEpoch;
    final key = _claimKeyFor(assistantId, draft);
    await _recordClaimCorrection(assistantId, claim.statement);
    await _recordClaimCorrection(assistantId, draft.statement);
    if (key == claimKey) {
      await _put(claimKey, {
        ...current!,
        'statement': draft.statement,
        'when': draft.when,
        'exceptions': draft.exceptions,
        'refRevisions': refRevisions,
        'revision': claim.revision + 1,
        'userCorrected': true,
        'updatedAt': nowMs,
      });
    } else {
      await _put(claimKey, {
        ...current!,
        'status': 'archived',
        'revision': claim.revision + 1,
        'archivedAt': nowMs,
        'archiveReason': 'user_corrected',
        'supersededBy': key,
      });
      final previous = await _get(key);
      await _put(key, {
        'v': 1,
        'assistant': assistantId,
        'type': memoryClaimTypeName(draft.type),
        'statement': draft.statement,
        'when': draft.when,
        'exceptions': draft.exceptions,
        'refs': draft.refs,
        'refRevisions': refRevisions,
        'until': draft.until?.toUtc().toIso8601String(),
        'status': 'active',
        'revision':
            (previous?['revision'] is int ? previous!['revision'] as int : 0) +
            1,
        'userCorrected': true,
        'createdAt': previous?['createdAt'] ?? nowMs,
        'updatedAt': nowMs,
      });
    }
    await _markClaimsDirty(assistantId, 'claim_corrected');
    _bumpEpoch();
    return MemoryEngineControlResult(
      MemoryEngineControlStatus.applied,
      revision: claim.revision + 1,
      affected: 1,
    );
  });

  Future<MemoryEngineControlResult> deleteClaim({
    required String assistantId,
    required String claimKey,
    required int expectedRevision,
    required DateTime now,
  }) => _db.transaction(() async {
    final current = await _get(claimKey);
    final claim = current == null ? null : _parseClaim(claimKey, current);
    if (claim == null || claim.assistantId != assistantId) {
      return const MemoryEngineControlResult(
        MemoryEngineControlStatus.notFound,
      );
    }
    if (claim.status != MemoryClaimStatus.active) {
      return const MemoryEngineControlResult(MemoryEngineControlStatus.denied);
    }
    if (claim.revision != expectedRevision) {
      return const MemoryEngineControlResult(
        MemoryEngineControlStatus.conflict,
      );
    }
    await _recordClaimCorrection(assistantId, claim.statement);
    await _put(claimKey, {
      ...current!,
      'status': 'corrected',
      'revision': claim.revision + 1,
      'correctedAt': now.toUtc().millisecondsSinceEpoch,
    });
    await _markClaimsDirty(assistantId, 'claim_corrected');
    _bumpEpoch();
    return MemoryEngineControlResult(
      MemoryEngineControlStatus.applied,
      revision: claim.revision + 1,
      affected: 1,
    );
  });

  Future<void> _clearClaimsFor(String assistantId) async {
    await _db.customStatement(
      'DELETE FROM chat_storage_meta_rows WHERE key GLOB ?',
      ['$_claims${_key(assistantId)}.*'],
    );
    await _clearClaimDrafts(assistantId);
    await _clearClaimsDirty(assistantId);
    await _db.customStatement(
      'DELETE FROM chat_storage_meta_rows WHERE key=?',
      [_claimDiagnosticKey(assistantId)],
    );
    await _db.customStatement(
      'DELETE FROM chat_storage_meta_rows WHERE key=?',
      [_selectionMetaKey(assistantId)],
    );
  }

  /// R5: reads recent allowed conversations directly from authoritative rows.
  /// Nothing is copied to new storage; removed-activity barriers, temporary
  /// conversations, other assistants and missing history permission exclude a
  /// candidate. Only the newest safe user snippets and an allowed processed
  /// summary are returned.
  Future<List<MemoryContinuityCandidate>> readRecentContinuity({
    required String assistantId,
    required String? currentStream,
    required DateTime now,
    required MemoryEnginePermissions permissions,
    MemoryEnginePolicy policy = const MemoryEnginePolicy(),
    Set<String> temporaryStreams = const {},
    int maxConversations = 5,
  }) async {
    final access = policy.evaluate(
      MemoryAccessRequest(
        permissions: permissions,
        purpose: MemoryEnginePurpose.historySearch,
        scope: MemoryEngineScope.assistant,
        targetAssistantId: assistantId,
        status: MemoryEngineStatus.active,
        sourceState: MemoryEngineSourceState.valid,
        now: now,
      ),
    );
    if (!access.usable) return const [];
    final cutoff = now.subtract(const Duration(days: 7)).microsecondsSinceEpoch;
    final rows = await _db
        .customSelect(
          'SELECT id,title,updated_at FROM conversation_rows WHERE assistant_id=? AND id<>? '
          "AND COALESCE(json_extract(CASE WHEN json_valid(extras_json) "
          "THEN extras_json ELSE '{}' END,'\$.subagent'),'')='' "
          'AND updated_at>=? ORDER BY updated_at DESC, id ASC LIMIT 20',
          variables: [
            Variable<String>(assistantId),
            Variable<String>(currentStream ?? ''),
            Variable<int>(cutoff),
          ],
        )
        .get();
    final candidates = <MemoryContinuityCandidate>[];
    for (final row in rows) {
      if (candidates.length >= maxConversations) break;
      final stream = row.read<String>('id');
      if (temporaryStreams.contains(stream)) continue;
      if (await isActivityRemoved(stream)) continue;
      // An excluded source root makes the whole recent conversation
      // unavailable here, including its summary or snippets.
      final excludedRow = await _db
          .customSelect(
            'SELECT 1 FROM chat_storage_meta_rows WHERE key GLOB ? LIMIT 1',
            variables: [Variable<String>('$_excluded${_key(stream)}.*')],
          )
          .getSingleOrNull();
      if (excludedRow != null) continue;
      // Read-only path: never backfill or mutate the timeline index here
      // (previews must stay side-effect free). Unindexed conversations are
      // simply not offered as continuity candidates.
      final messages = await _db
          .customSelect(
            '''SELECT m.id, m.timestamp AS at FROM message_rows m
JOIN timeline_group_rows g ON g.conversation_id=m.conversation_id
  AND g.group_id=COALESCE(m.group_id,m.id)
LEFT JOIN timeline_selection_rows s ON s.conversation_id=g.conversation_id
  AND s.group_id=g.group_id
WHERE m.conversation_id=? AND m.role='user' AND m.is_streaming=0
  AND m.id=${MessageTimelineIndex.selectedRevision('g')}
ORDER BY m.message_order DESC LIMIT 4''',
            variables: [Variable<String>(stream)],
          )
          .get();
      final rawMessages = <String>[];
      var excludedByRoot = false;
      int? latestUserAt;
      for (final message in messages) {
        final messageId = message.read<String>('id');
        final at = message.read<int>('at');
        if (latestUserAt == null || at > latestUserAt) latestUserAt = at;
        // Copies inherit their origin root; exclusion/forget must apply to
        // the root identity rather than only the candidate's own stream id.
        if (await _isSourceExcluded(stream, messageId)) {
          excludedByRoot = true;
          break;
        }
        final part = await _db
            .customSelect(
              "SELECT payload FROM message_part_rows WHERE revision_id=? "
              "AND kind='text' AND length(payload)<=6000 "
              "AND length(CAST(payload AS BLOB))<=24000 "
              'ORDER BY ordinal LIMIT 1',
              variables: [Variable<String>(messageId)],
            )
            .getSingleOrNull();
        if (part == null) continue;
        final payload = part.readNullable<String>('payload');
        if (payload == null || payload.isEmpty) continue;
        rawMessages.add(payload);
      }
      if (excludedByRoot) continue;
      // Keep up to four bounded safe user snippets (newest first) so a final
      // decision or correction later in a long conversation is not lost.
      final snippets = memoryContinuitySnippets(
        rawMessages,
        maxSnippets: 4,
        limit: 320,
      );
      // §5/§9: this version never uses stored legacy conversation summaries
      // as recent continuity input. Only bounded immediate user snippets are
      // eligible; summary permission gates summary production elsewhere.
      if (snippets.isEmpty) continue;
      candidates.add(
        MemoryContinuityCandidate(
          stream: stream,
          title: row.read<String>('title'),
          snippets: List.unmodifiable(snippets),
          summary: null,
          updatedAtMicros: row.read<int>('updated_at'),
          lastUserAtMicros: latestUserAt,
        ),
      );
    }
    return List.unmodifiable(candidates);
  }

  /// Stable, content-free fingerprint of the bounded recent-conversation
  /// metadata window. Cached selections compare it so a newly appeared or
  /// updated candidate invalidates an empty/clarify result as well as a
  /// previously selected one.
  Future<String> recentContinuityFingerprint({
    required String assistantId,
    String? currentStream,
    required DateTime now,
    Set<String> temporaryStreams = const {},
  }) async {
    final cutoff = now.subtract(const Duration(days: 7)).microsecondsSinceEpoch;
    final rows = await _db
        .customSelect(
          'SELECT id,updated_at,title FROM conversation_rows '
          'WHERE assistant_id=? AND id<>? '
          "AND COALESCE(json_extract(CASE WHEN json_valid(extras_json) "
          "THEN extras_json ELSE '{}' END,'\$.subagent'),'')='' "
          'AND updated_at>=? ORDER BY updated_at DESC, id ASC LIMIT 20',
          variables: [
            Variable<String>(assistantId),
            Variable<String>(currentStream ?? ''),
            Variable<int>(cutoff),
          ],
        )
        .get();
    final entries = <Object?>[];
    for (final row in rows) {
      final stream = row.read<String>('id');
      final streamExcluded =
          await _db
              .customSelect(
                'SELECT 1 FROM chat_storage_meta_rows WHERE key GLOB ? '
                'LIMIT 1',
                variables: [Variable<String>('$_excluded${_key(stream)}.*')],
              )
              .getSingleOrNull() !=
          null;
      final marker = await _get('$_removedActivity${_key(stream)}');
      // The bounded continuity window only depends on the newest selected
      // user messages of each candidate. The fingerprint therefore covers
      // message existence, revisions, content parts, origin roots and root
      // exclusions, not only the conversation updated_at stamp. Stored legacy
      // summaries are never read here because they are never used.
      final messages = await _db
          .customSelect(
            '''SELECT m.id, COALESCE(m.updated_at,m.timestamp) AS rev,
 m.extras_json,
 (SELECT payload FROM message_part_rows p WHERE p.revision_id=m.id
   AND p.kind='text' ORDER BY p.ordinal LIMIT 1) AS body,
 (SELECT COUNT(*) FROM message_part_rows p WHERE p.revision_id=m.id) AS parts
FROM message_rows m JOIN timeline_group_rows g
 ON g.conversation_id=m.conversation_id AND g.group_id=COALESCE(m.group_id,m.id)
LEFT JOIN timeline_selection_rows s
 ON s.conversation_id=g.conversation_id AND s.group_id=g.group_id
WHERE m.conversation_id=? AND m.role='user' AND m.is_streaming=0
 AND m.id=${MessageTimelineIndex.selectedRevision('g')}
ORDER BY m.message_order DESC LIMIT 4''',
            variables: [Variable<String>(stream)],
          )
          .get();
      final messageEntries = <Object?>[];
      for (final message in messages) {
        final id = message.read<String>('id');
        final root = _rootFromExtras(
          stream,
          id,
          message.readNullable<String>('extras_json'),
        );
        String? rootKey;
        var rootExcluded = false;
        if (root == null) {
          rootKey = 'unknown';
        } else {
          rootKey = '${root['stream']}\u0000${root['messageId']}';
          rootExcluded =
              await _db
                  .customSelect(
                    'SELECT 1 FROM chat_storage_meta_rows WHERE key=? LIMIT 1',
                    variables: [
                      Variable<String>(
                        _excludeKey(root['stream']!, root['messageId']!),
                      ),
                    ],
                  )
                  .getSingleOrNull() !=
              null;
        }
        messageEntries.add([
          id,
          message.read<int>('rev'),
          message.readNullable<String>('body'),
          message.read<int>('parts'),
          rootKey,
          rootExcluded,
        ]);
      }
      entries.add([
        stream,
        row.read<int>('updated_at'),
        row.read<String>('title'),
        temporaryStreams.contains(stream),
        streamExcluded,
        marker == null ? 0 : marker['at'] ?? 1,
        marker == null ? 0 : marker['messageCount'] ?? -1,
        messageEntries,
      ]);
    }
    final temporary = temporaryStreams.toList()..sort();
    entries.add(['temporary', temporary]);
    return _digest(entries);
  }

  /// Revalidates the dependencies of one cached R5 selection without
  /// trusting cached authorization. Any source, revision, barrier or expiry
  /// change invalidates the entry.
  Future<bool> revalidateSelectionDeps({
    required String assistantId,
    required Map<String, int> factRevisions,
    required Map<String, int> claimRevisions,
    required Map<String, int> continuityUpdatedAt,
    required DateTime now,
    required Set<String> temporaryStreams,
  }) async {
    for (final entry in factRevisions.entries) {
      final json = await _get(entry.key);
      final fact = json == null ? null : _parseFact(entry.key, json);
      if (fact == null ||
          fact.assistantId != assistantId ||
          fact.status != MemoryEngineStatus.active ||
          fact.revision != entry.value) {
        return false;
      }
      if (fact.validUntil != null && !fact.validUntil!.isAfter(now)) {
        return false;
      }
      if (await _sourceStateFor(fact) != MemoryEngineSourceState.valid) {
        return false;
      }
    }
    for (final entry in claimRevisions.entries) {
      final json = await _get(entry.key);
      final claim = json == null ? null : _parseClaim(entry.key, json);
      if (claim == null ||
          claim.assistantId != assistantId ||
          claim.status != MemoryClaimStatus.active ||
          claim.revision != entry.value) {
        return false;
      }
      if (claim.until != null && !claim.until!.isAfter(now)) return false;
      final refRevisions = await _factRefRevisionsFor(claim.refs, now: now);
      if (refRevisions == null ||
          !_claimRefRevisionsMatch(json?['refRevisions'], refRevisions)) {
        return false;
      }
      for (final ref in claim.refs) {
        final factJson = await _get(ref);
        final fact = factJson == null ? null : _parseFact(ref, factJson);
        if (fact == null ||
            fact.assistantId != assistantId ||
            fact.status != MemoryEngineStatus.active ||
            (fact.validUntil != null && !fact.validUntil!.isAfter(now)) ||
            await _sourceStateFor(fact) != MemoryEngineSourceState.valid) {
          return false;
        }
      }
    }
    for (final entry in continuityUpdatedAt.entries) {
      if (temporaryStreams.contains(entry.key)) return false;
      if (await isActivityRemoved(entry.key)) return false;
      final row = await _db
          .customSelect(
            'SELECT updated_at FROM conversation_rows WHERE id=? '
            'AND assistant_id=?',
            variables: [
              Variable<String>(entry.key),
              Variable<String>(assistantId),
            ],
          )
          .getSingleOrNull();
      if (row == null || row.read<int>('updated_at') != entry.value) {
        return false;
      }
    }
    return true;
  }

  /// Assistants with an unapplied cognition change, for the isolated writer's
  /// single incremental pass after writer work.
  Future<List<String>> dirtyClaimAssistants() async {
    final rows = await _db
        .customSelect(
          'SELECT value FROM chat_storage_meta_rows WHERE key GLOB ? ORDER BY key',
          variables: [Variable<String>('$_claimDirty*')],
        )
        .get();
    final owners = <String>{};
    for (final row in rows) {
      try {
        final value = jsonDecode(row.read<String>('value'));
        if (value is Map && value['assistant'] is String) {
          owners.add(value['assistant'] as String);
        }
      } catch (_) {
        // Ignore malformed markers; they cannot authorize anything.
      }
    }
    // Claims written before dependency revisions were recorded have no safe
    // way to prove their facts stayed unchanged. Treat them as dirty so they
    // are regenerated rather than silently kept or hidden forever.
    final legacyRows = await _db
        .customSelect(
          'SELECT value FROM chat_storage_meta_rows WHERE key GLOB ? '
          "AND json_valid(value)=1 "
          "AND json_extract(value,'\$.status')='active' "
          "AND json_extract(value,'\$.refRevisions') IS NULL LIMIT 256",
          variables: [Variable<String>('$_claims*')],
        )
        .get();
    for (final row in legacyRows) {
      try {
        final value = jsonDecode(row.read<String>('value'));
        if (value is Map && value['assistant'] is String) {
          owners.add(value['assistant'] as String);
        }
      } catch (_) {
        // Ignore unreadable legacy rows here; reads still reject them.
      }
    }
    final sorted = owners.toList()..sort();
    return sorted;
  }

  /// Bounded, recent-first active fact/instruction statements used by the
  /// deterministic conflict check and the writer's existing-conclusion prompt.
  ///
  /// New writes carry `updatedAt`; legacy records without it sort last. A read
  /// cap is not presented as complete semantic coverage: the writer prompt
  /// only asks the model to quote a target that is actually listed, and the
  /// deterministic detector checks only these bounded candidates. A candidate
  /// with no match still goes through normal exact/evidence validation.
  Future<List<({String id, String text, int revision})>>
  activeConflictCandidates({
    required String assistantId,
    int limit = 64,
    DateTime? now,
    MemoryEnginePermissions? permissions,
    MemoryEnginePolicy policy = const MemoryEnginePolicy(),
  }) async {
    if (limit <= 0) return const [];
    final bounded = limit > 128 ? 128 : limit;
    final validate = now != null && permissions != null;
    final rows = await _db
        .customSelect(
          'SELECT key,value FROM chat_storage_meta_rows WHERE key GLOB ? '
          "ORDER BY CASE WHEN json_valid(value) THEN CAST(COALESCE(json_extract(value,'\$.updatedAt'),0) AS INTEGER) ELSE 0 END DESC, "
          'key LIMIT ?',
          variables: [
            Variable<String>('$_facts${_key(assistantId)}.*'),
            Variable<int>(bounded),
          ],
        )
        .get();
    final result = <({String id, String text, int revision})>[];
    for (final row in rows) {
      try {
        final value = jsonDecode(row.read<String>('value'));
        if (value is! Map) continue;
        final key = row.read<String>('key');
        final fact = _parseFact(key, value.cast<String, dynamic>());
        if (fact == null ||
            fact.assistantId != assistantId ||
            fact.status != MemoryEngineStatus.active ||
            (fact.kind != 'fact' && fact.kind != 'instruction') ||
            fact.text.isEmpty ||
            fact.text.length > 400 ||
            !isR2WriterSafeText(fact.text)) {
          continue;
        }
        if (validate) {
          // The writer prompt is model-visible context: it uses exactly the
          // same ownership, expiry, source availability/revision/exclusion and
          // confidence rules as a normal recall read, so an expired,
          // invalidated or excluded conclusion is never sent back.
          final access = policy.evaluate(
            MemoryAccessRequest(
              permissions: permissions,
              purpose: MemoryEnginePurpose.writer,
              scope: MemoryEngineScope.assistant,
              targetAssistantId: assistantId,
              status: fact.status,
              sourceState: await _sourceStateFor(fact),
              now: now,
              validUntil: fact.validUntil,
              evidenceKnown: isR2WriterSafeText(fact.text),
            ),
          );
          if (!access.usable) continue;
        }
        result.add((id: key, text: fact.text, revision: fact.revision));
      } catch (_) {
        // Malformed records cannot participate in conflict detection.
      }
    }
    return List.unmodifiable(result);
  }

  /// Exact active statements from the same bounded conflict-candidate read,
  /// capped for the Writer v1 prompt (at most 24 statements). When [now] and
  /// [permissions] are supplied every candidate is revalidated through the
  /// normal recall access rules before it can reach the memory model.
  Future<List<String>> activeStatementsForWriterPrompt({
    required String assistantId,
    int limit = 24,
    DateTime? now,
    MemoryEnginePermissions? permissions,
    MemoryEnginePolicy policy = const MemoryEnginePolicy(),
  }) async {
    if (limit <= 0) return const [];
    final capped = limit > 24 ? 24 : limit;
    return [
      for (final candidate in await activeConflictCandidates(
        assistantId: assistantId,
        limit: capped,
        now: now,
        permissions: permissions,
        policy: policy,
      ))
        candidate.text,
    ];
  }

  MemoryReviewItem? _parseReview(String key, Map<String, dynamic> value) {
    if (value['v'] != 1) return null;
    final assistant = value['assistant'];
    final kind = value['kind'];
    final statement = value['statement'];
    final reason = value['reason'];
    final replaces = value['replaces'];
    final targetFactId = value['targetFactId'];
    final targetRevision = value['targetRevision'];
    final targetClaimId = value['targetClaimId'];
    final targetClaimRevision = value['targetClaimRevision'];
    final at = value['at'];
    if (assistant is! String ||
        kind is! String ||
        statement is! String ||
        reason is! String ||
        at is! int ||
        !isR2WriterSafeText(statement) ||
        (targetFactId != null &&
            (targetFactId is! String || targetFactId.isEmpty)) ||
        (targetRevision != null &&
            (targetRevision is! int || targetRevision < 1)) ||
        (targetClaimId != null &&
            (targetClaimId is! String || targetClaimId.isEmpty)) ||
        (targetClaimRevision != null &&
            (targetClaimRevision is! int || targetClaimRevision < 1))) {
      return null;
    }
    return MemoryReviewItem(
      id: key,
      assistantId: assistant,
      kind: kind,
      statement: statement,
      replaces: replaces is String && replaces.trim().isNotEmpty
          ? replaces
          : null,
      reason: reason,
      at: DateTime.fromMillisecondsSinceEpoch(at, isUtc: true),
      targetFactId: targetFactId is String ? targetFactId : null,
      targetRevision: targetRevision is int ? targetRevision : null,
      targetClaimId: targetClaimId is String ? targetClaimId : null,
      targetClaimRevision: targetClaimRevision is int
          ? targetClaimRevision
          : null,
    );
  }

  /// Persists an unconfirmed writer candidate for explicit user review.
  /// It is inert: no recall path reads this key. Repeating the same proposal
  /// updates one deterministic entry instead of creating duplicates.
  Future<MemoryReviewItem?> putReviewCandidate({
    required String assistantId,
    required String kind,
    required String statement,
    required String reason,
    String? replaces,
    String? targetFactId,
    int? targetRevision,
    String? targetClaimId,
    int? targetClaimRevision,
    required DateTime now,
  }) async {
    final text = statement.trim();
    if (!isR2WriterSafeText(text)) return null;
    final key =
        '$_review${_key(assistantId)}.${_digest([kind, text.trim().replaceAll(RegExp(r'\s+'), ' ').toLowerCase(), replaces ?? ''])}';
    final existing = await _get(key);
    final value = <String, Object?>{
      'v': 1,
      'assistant': assistantId,
      'kind': kind,
      'statement': text,
      'replaces': replaces,
      'reason': reason,
      'at': now.toUtc().millisecondsSinceEpoch,
      if (targetFactId != null && targetRevision != null) ...{
        'targetFactId': targetFactId,
        'targetRevision': targetRevision,
      },
      if (targetClaimId != null && targetClaimRevision != null) ...{
        'targetClaimId': targetClaimId,
        'targetClaimRevision': targetClaimRevision,
      },
      'revision':
          (existing?['revision'] is int ? existing!['revision'] as int : 0) + 1,
    };
    await _put(key, value);
    _bumpEpoch();
    return _parseReview(key, value.cast<String, dynamic>());
  }

  Future<MemoryReviewItem?> _readReviewItem({
    required String assistantId,
    required String reviewId,
  }) async {
    if (!reviewId.startsWith('$_review${_key(assistantId)}.')) return null;
    final raw = await _get(reviewId);
    if (raw == null) return null;
    final item = _parseReview(reviewId, raw);
    if (item == null || item.assistantId != assistantId) return null;
    return item;
  }

  Future<MemoryReviewItem?> readReviewItem({
    required String assistantId,
    required String reviewId,
  }) => _readReviewItem(assistantId: assistantId, reviewId: reviewId);

  /// Resolves one review row. A conflict review that names the saved fact it
  /// contradicted retires that fact with compare-and-set in this same SQLite
  /// transaction before deleting the review; a revision conflict leaves both
  /// untouched. Callers create the user's replacement manual entry before
  /// calling this and roll it back on any non-applied result.
  Future<MemoryEngineControlResult> resolveReview({
    required String assistantId,
    required String reviewId,
    required DateTime now,
    String? operationId,
  }) => _db.transaction(() async {
    final receiptKey = operationId != null && operationId.isNotEmpty
        ? '$_reviewResolvePrefix$operationId'
        : null;
    Future<bool> completedReceipt() async {
      if (receiptKey == null) return false;
      final receipt = await _get(receiptKey);
      return receipt != null &&
          receipt['v'] == 1 &&
          receipt['operationId'] == operationId &&
          receipt['assistant'] == assistantId &&
          receipt['reviewId'] == reviewId;
    }

    final item = await _readReviewItem(
      assistantId: assistantId,
      reviewId: reviewId,
    );
    if (item == null) {
      if (await completedReceipt()) {
        return const MemoryEngineControlResult(
          MemoryEngineControlStatus.applied,
          affected: 1,
        );
      }
      return const MemoryEngineControlResult(
        MemoryEngineControlStatus.notFound,
      );
    }
    final targetsFact =
        item.targetFactId != null && item.targetRevision != null;
    final targetsClaim =
        item.targetClaimId != null && item.targetClaimRevision != null;
    if (item.kind == 'forget_request' ||
        item.reason == 'protected_target' ||
        (item.reason == 'conflict' && (targetsFact == targetsClaim)) ||
        ((targetsFact || targetsClaim) && item.reason != 'conflict')) {
      // A conflict review must name exactly one persisted target; other
      // review reasons never carry a retirement target.
      return const MemoryEngineControlResult(MemoryEngineControlStatus.denied);
    }
    MemoryEngineControlResult result = const MemoryEngineControlResult(
      MemoryEngineControlStatus.applied,
      affected: 1,
    );
    if (targetsFact) {
      result = await _correctFactInTransaction(
        key: item.targetFactId!,
        assistantId: assistantId,
        expectedRevision: item.targetRevision!,
        now: now,
      );
      if (result.status != MemoryEngineControlStatus.applied) {
        return result;
      }
    } else if (targetsClaim) {
      final current = await _get(item.targetClaimId!);
      final claim = current == null
          ? null
          : _parseClaim(item.targetClaimId!, current);
      if (claim == null || claim.assistantId != assistantId) {
        return const MemoryEngineControlResult(
          MemoryEngineControlStatus.notFound,
        );
      }
      if (claim.revision != item.targetClaimRevision) {
        return const MemoryEngineControlResult(
          MemoryEngineControlStatus.conflict,
        );
      }
      if (claim.status != MemoryClaimStatus.active) {
        return const MemoryEngineControlResult(
          MemoryEngineControlStatus.notFound,
        );
      }
      final nowMs = now.toUtc().millisecondsSinceEpoch;
      await _recordClaimCorrection(assistantId, claim.statement);
      await _put(item.targetClaimId!, {
        ...current!,
        'status': 'archived',
        'revision': claim.revision + 1,
        'archivedAt': nowMs,
        'archiveReason': 'user_corrected',
        'supersededBy': 'review_manual',
      });
      _bumpEpoch();
      result = MemoryEngineControlResult(
        MemoryEngineControlStatus.applied,
        revision: claim.revision + 1,
        affected: 1,
      );
    }
    final deleted = await _db
        .customSelect(
          'DELETE FROM chat_storage_meta_rows WHERE key=? AND key GLOB ? '
          'RETURNING key',
          variables: [
            Variable<String>(reviewId),
            Variable<String>('$_review${_key(assistantId)}.*'),
          ],
        )
        .get();
    if (deleted.isEmpty) {
      throw StateError('review_resolve_conflict');
    }
    if (receiptKey != null) {
      await _put(receiptKey, {
        'v': 1,
        'operationId': operationId,
        'assistant': assistantId,
        'reviewId': reviewId,
        'at': now.toUtc().millisecondsSinceEpoch,
      });
    }
    _bumpEpoch();
    return result;
  });

  Future<List<MemoryReviewItem>> readReviewItems({
    required String assistantId,
    int limit = 50,
  }) async {
    if (limit <= 0) return const [];
    final rows = await _db
        .customSelect(
          'SELECT key,value FROM chat_storage_meta_rows WHERE key GLOB ? ORDER BY key LIMIT ?',
          variables: [
            Variable<String>('$_review${_key(assistantId)}.*'),
            Variable<int>(limit),
          ],
        )
        .get();
    final items = <MemoryReviewItem>[];
    for (final row in rows) {
      try {
        final value = jsonDecode(row.read<String>('value'));
        if (value is Map) {
          final item = _parseReview(
            row.read<String>('key'),
            value.cast<String, dynamic>(),
          );
          if (item != null && item.assistantId == assistantId) items.add(item);
        }
      } catch (_) {
        // Malformed review rows are ignored and cannot authorize memory.
      }
    }
    items.sort((a, b) => b.at.compareTo(a.at));
    return List.unmodifiable(items);
  }

  Future<bool> dismissReviewItem({
    required String assistantId,
    required String reviewId,
  }) async {
    if (await _readReviewItem(assistantId: assistantId, reviewId: reviewId) ==
        null) {
      return false;
    }
    await _db.customStatement(
      'DELETE FROM chat_storage_meta_rows WHERE key=?',
      [reviewId],
    );
    _bumpEpoch();
    return true;
  }

  /// True when a previously corrected automatic statement may not be
  /// recreated from old or similar extraction output.
  Future<bool> isCorrectedClaim({
    required String assistantId,
    required String kind,
    required String text,
  }) async {
    final normalized = text
        .trim()
        .replaceAll(RegExp(r'\s+'), ' ')
        .toLowerCase();
    return await _get(_correctionKey(assistantId, kind, normalized)) != null;
  }
}

final class _WriterCommitRevoked implements Exception {
  const _WriterCommitRevoked();
}

final class _WriterCommitRollback implements Exception {
  const _WriterCommitRollback();
}
