import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart' show Variable;

import '../services/memory/memory_cognition.dart';
import 'app_database.dart';
import 'memory_runtime_keys.dart';
import 'message_timeline_index.dart';

/// Counters for one merge of the v2 durable memory records that live in
/// `chat_storage_meta_rows` (§12.5 / T16).
///
/// The report never contains user text: only namespace counters and the keys
/// that were quarantined so a caller can log a content-free summary.
final class MemoryBackupMergeReport {
  const MemoryBackupMergeReport({
    this.factsImported = 0,
    this.factsMerged = 0,
    this.factsKeptLocal = 0,
    this.factsTombstones = 0,
    this.factsSkipped = 0,
    this.factsCorrected = 0,
    this.claimsImported = 0,
    this.claimsKeptLocal = 0,
    this.claimsSkipped = 0,
    this.exclusionsMerged = 0,
    this.exclusionsKeptLocal = 0,
    this.correctionsMerged = 0,
    this.claimCorrectionsMerged = 0,
    this.activitiesMerged = 0,
    this.boundariesMerged = 0,
    this.boundariesKeptLocal = 0,
    this.volatileSkipped = 0,
    this.cancelReceiptsMerged = 0,
    this.cancelReceiptsKeptLocal = 0,
    this.cancelReceiptsSkipped = 0,
    this.quarantinedKeys = const <String>[],
    this.skippedReasons = const <String, int>{},
    this.quarantineReasons = const <String, String>{},
    this.failedReasons = const <String>[],
    this.activeImportsBlocked = false,
  });

  final int factsImported;
  final int factsMerged;
  final int factsKeptLocal;
  final int factsTombstones;
  final int factsSkipped;

  /// Active facts rewritten/kept non-active because a merged correction
  /// marker suppresses their normalized `(assistant, kind, text)`.
  final int factsCorrected;
  final int claimsImported;
  final int claimsKeptLocal;
  final int claimsSkipped;
  final int exclusionsMerged;
  final int exclusionsKeptLocal;
  final int correctionsMerged;
  final int claimCorrectionsMerged;
  final int activitiesMerged;
  final int boundariesMerged;
  final int boundariesKeptLocal;

  /// Durable content-free cancellation receipts carried by the snapshot.
  final int cancelReceiptsMerged;
  final int cancelReceiptsKeptLocal;
  final int cancelReceiptsSkipped;

  /// Source rows in a volatile namespace. They are never read as data and
  /// never imported (§12.5: a restore must not re-arm paid background work).
  final int volatileSkipped;

  /// Source keys in a durable namespace that this build could not validate.
  /// They are never imported and they block active facts/claims for the whole
  /// merge so an unreadable suppression cannot resurrect forgotten text.
  final List<String> quarantinedKeys;

  /// Stable content-free reason codes for skipped source rows. Calls never
  /// contain user text (only e.g. `pending_fact`, `missing_evidence`).
  final Map<String, int> skippedReasons;

  /// Quarantined source key -> stable failure reason code.
  final Map<String, String> quarantineReasons;

  /// Stable content-free codes for local/merge failures that are not tied to
  /// one source key (e.g. unreadable local correction marker).
  final List<String> failedReasons;

  final bool activeImportsBlocked;

  bool get hasQuarantine => quarantinedKeys.isNotEmpty;

  bool get hasFailures =>
      quarantinedKeys.isNotEmpty || failedReasons.isNotEmpty;

  /// Content-free summary suitable for logging.
  String get logSummary => toString();

  @override
  String toString() =>
      'MemoryBackupMergeReport(facts: +$factsImported ~$factsMerged '
      'kept:$factsKeptLocal tombstones:$factsTombstones skipped:$factsSkipped '
      'corrected:$factsCorrected, '
      'claims: +$claimsImported kept:$claimsKeptLocal skipped:$claimsSkipped, '
      'exclusions: $exclusionsMerged, corrections: $correctionsMerged, '
      'claimCorrections: $claimCorrectionsMerged, activity: $activitiesMerged, '
      'boundaries: $boundariesMerged, cancelReceipts: +$cancelReceiptsMerged '
      'kept:$cancelReceiptsKeptLocal skipped:$cancelReceiptsSkipped, '
      'volatile: $volatileSkipped, quarantined: ${quarantinedKeys.length}, '
      'skippedReasons: $skippedReasons, '
      'quarantineReasons: ${quarantineReasons.length}, '
      'failedReasons: $failedReasons, '
      'activeBlocked: $activeImportsBlocked)';
}

/// Counter for the message `memoryOrigin` remap pass.
final class MemoryOriginRemapReport {
  const MemoryOriginRemapReport({
    this.remapped = 0,
    this.markedUnknown = 0,
    this.alreadyUnknown = 0,
  });

  final int remapped;
  final int markedUnknown;
  final int alreadyUnknown;
}

/// Merges the durable, user-managed v2 memory state carried by a backup
/// snapshot into the live database, inside the caller's merge transaction.
///
/// Why this exists: `chat_storage_meta_rows` is copied by neither restore nor
/// merge. Restoring a snapshot without these records silently forgets user
/// deletions, corrections, exclusions and cleared-learning boundaries, and a
/// later writer run would resurrect exactly what the user removed. This class
/// carries the §12.5 contract:
///
/// * conversations and messages are mapped **first**; every durable record is
///   remapped through that mapping and validated against `main` before it is
///   written, and anything that cannot be verified is skipped;
/// * local user decisions always win: an active local fact is never turned
///   non-active, a deleted/corrected/forgotten local fact or claim is never
///   resurrected, local exclusions/corrections/boundaries are never dropped;
/// * volatile namespaces (writer tasks, claim dirty/drafts/retry, generation,
///   review candidates) are never imported;
/// * a durable record that cannot be parsed or belongs to an unknown version
///   is quarantined instead of guessed: it is not imported, and because an
///   unreadable suppression could hide a deletion, active facts and claims are
///   not imported for that merge (suppression-only records that do validate
///   are still merged; the local legacy-path guard keeps blocking old routes);
/// * re-running the same merge is a no-op: no duplicated evidence, no revision
///   bump, no duplicate row.
///
/// The schema knowledge here intentionally mirrors `MemoryWriterSqliteStore`
/// (which cannot be imported because its members are private and because this
/// file must stay independent of the writer). Key layouts and the source stamp
/// digest must stay byte-identical to that store; [registryKey] and
/// [_sourceDigestInput] document the contract for tests.
final class MemoryBackupMerge {
  MemoryBackupMerge(this._db);

  final AppDatabase _db;

  /// Compatibility-only slot: the report of the last [mergeDurableState] call
  /// in this isolate.
  ///
  /// **Not a production source of truth.** Every merge result carries its own
  /// report on `BackupMergeReport.memoryMerge`, and backup logging
  /// (`DataSync.lastMemoryMergeReport`) reads only that. This static is an
  /// isolate-wide slot that any other merge could overwrite, so using it as a
  /// fallback could attribute a different merge's counters — or its failures —
  /// to the restore at hand. It is kept for existing callers/tests that cannot
  /// reach the merge result; a new merge clears it before starting, so a
  /// failed merge never exposes a stale report.
  static MemoryBackupMergeReport? _lastReport;
  static MemoryBackupMergeReport? get lastReport => _lastReport;
  static void clearLastReport() {
    _lastReport = null;
  }

  /// Same bound as the writer: a fact never accumulates more refs.
  static const _maxFactRefs = 64;

  static String _key(String id) => base64Url.encode(utf8.encode(id));

  static String _digest(Object? input) =>
      sha256.convert(utf8.encode(jsonEncode(input))).toString();

  static final RegExp _hexDigest = RegExp(r'^[0-9a-f]{64}$');

  /// Storage key for one record, exposed so a test can build a snapshot with
  /// the exact layout the writer produces.
  static String factKey({
    required String assistantId,
    required String kind,
    required String text,
    String? untilIso,
  }) =>
      '${MemoryRuntimeKeys.facts}${_key(assistantId)}.'
      '${_digest([kind, text, untilIso])}';

  static String exclusionKey(String stream, String messageId) =>
      '${MemoryRuntimeKeys.exclusions}${_key(stream)}.${_key(messageId)}';

  static String activityKey(String stream) =>
      '${MemoryRuntimeKeys.removedActivity}${_key(stream)}';

  static String boundaryKey(String stream) =>
      '${MemoryRuntimeKeys.clearBoundary}${_key(stream)}';

  static String claimKey({
    required String assistantId,
    required MemoryClaimType type,
    required String statement,
    required String when,
    DateTime? until,
  }) =>
      '${MemoryRuntimeKeys.claims}${_key(assistantId)}.'
      '${claimDigest(assistantId: assistantId, type: type, statement: statement, when: when, until: until)}';

  static String claimDigest({
    required String assistantId,
    required MemoryClaimType type,
    required String statement,
    required String when,
    DateTime? until,
  }) => _digest(
    memoryClaimId(
      assistantId: assistantId,
      type: type,
      statement: statement,
      when: when,
      until: until,
    ),
  );

  static String claimCorrectionKey(String assistantId, String normalized) =>
      '${MemoryRuntimeKeys.claimCorrections}${_key(assistantId)}.'
      '${_digest([normalized])}';

  /// Storage key of a durable fact correction marker, matching the writer.
  static String correctionKey({
    required String assistantId,
    required String kind,
    required String text,
  }) => _correctionMarkerKey(assistantId, kind, text);

  /// Storage key of a durable correction cancellation receipt.
  static String cancelReceiptKey(String operationId) =>
      '${MemoryRuntimeKeys.correctionCancel}$operationId';

  /// The exact stamp `MemoryWriterSqliteStore._source` computes.
  static String sourceStamp({
    required String messageId,
    required int revision,
    required int partRevision,
    required int partId,
    required String? body,
  }) => _digest([messageId, revision, partRevision, partId, body]);

  // ---------------------------------------------------------------------
  // Message origin markers
  // ---------------------------------------------------------------------

  /// Remaps `extras_json.memoryOrigin` on the copies this merge inserted.
  ///
  /// A marker is the memory "root" of a copied message. Copying it verbatim
  /// would leave it pointing at a source conversation/message id that either
  /// no longer exists locally or now belongs to a different local row, so a
  /// later exclusion or evidence check would resolve through the wrong
  /// identity. Only source rows with a valid marker of an inserted
  /// conversation are read; local rows are never touched.
  Future<MemoryOriginRemapReport> remapMessageOrigins({
    required Map<String, String> conversationTargets,
    required Map<String, String> messageTargets,
    required Map<String, String> insertedConversations,
    required Set<String> skippedConversations,
  }) async {
    if (insertedConversations.isEmpty) return const MemoryOriginRemapReport();
    final resolver = _TargetResolver(
      _db,
      conversationTargets: conversationTargets,
      messageTargets: messageTargets,
      skippedConversations: skippedConversations,
    );
    var remapped = 0;
    var markedUnknown = 0;
    final sourceIds = insertedConversations.keys.toList()..sort();
    for (final sourceId in sourceIds) {
      final targetId = insertedConversations[sourceId]!;
      final rows = await _db
          .customSelect(
            r"""SELECT id,
       json_extract(extras_json,'$.memoryOrigin.conversationId') AS root_stream,
       json_extract(extras_json,'$.memoryOrigin.messageId') AS root_message
FROM merge_source.message_rows
WHERE conversation_id = ? AND json_valid(extras_json) = 1
  AND json_type(extras_json,'$.memoryOrigin') = 'object'
  AND json_type(extras_json,'$.memoryOrigin.conversationId') = 'text'
  AND json_type(extras_json,'$.memoryOrigin.messageId') = 'text'
  AND length(json_extract(extras_json,'$.memoryOrigin.conversationId')) > 0
  AND length(json_extract(extras_json,'$.memoryOrigin.messageId')) > 0
ORDER BY id""",
            variables: [Variable<String>(sourceId)],
          )
          .get();
      for (final row in rows) {
        final sourceMessageId = row.read<String>('id');
        final targetMessageId =
            messageTargets[sourceMessageId] ?? sourceMessageId;
        if (!await _messageBelongsTo(targetMessageId, targetId)) continue;
        final resolved = await resolver.resolve(
          row.read<String>('root_stream'),
          row.read<String>('root_message'),
        );
        if (resolved == null) {
          await _db.customStatement(
            r"UPDATE main.message_rows SET extras_json = "
            r"json_set(extras_json,'$.memoryOrigin',json_object('unknown',1)) "
            'WHERE id = ? AND conversation_id = ? AND json_valid(extras_json) = 1',
            [targetMessageId, targetId],
          );
          markedUnknown++;
          continue;
        }
        await _db.customStatement(
          r"UPDATE main.message_rows SET extras_json = "
          r"json_set(extras_json,'$.memoryOrigin',"
          r"json_object('conversationId',?, 'messageId',?)) "
          'WHERE id = ? AND conversation_id = ? AND json_valid(extras_json) = 1',
          [resolved.$1, resolved.$2, targetMessageId, targetId],
        );
        remapped++;
      }
    }
    return MemoryOriginRemapReport(
      remapped: remapped,
      markedUnknown: markedUnknown,
    );
  }

  // ---------------------------------------------------------------------
  // Durable state
  // ---------------------------------------------------------------------

  /// Merges facts, claims, exclusions, correction markers, removed activity
  /// and cleared-learning boundaries from `merge_source.chat_storage_meta_rows`.
  ///
  /// Must run after the conversation/message copy settled so the mapping is
  /// final, and inside the same transaction as that copy.
  Future<MemoryBackupMergeReport> mergeDurableState({
    required Map<String, String> conversationTargets,
    required Map<String, String> messageTargets,
    required Set<String> skippedConversations,
    required DateTime now,
  }) async {
    _lastReport = null;
    final resolver = _TargetResolver(
      _db,
      conversationTargets: conversationTargets,
      messageTargets: messageTargets,
      skippedConversations: skippedConversations,
    );
    final rows = await _db
        .customSelect(
          "SELECT key, value FROM merge_source.chat_storage_meta_rows "
          "WHERE key GLOB 'memory.writer.*' OR key GLOB 'memory.engine.*' "
          "OR key GLOB 'memory_correction_*' "
          "OR key GLOB 'memory_review_resolve_*' "
          'ORDER BY key',
        )
        .get();

    // Parse everything before writing anything: whether active records may be
    // imported depends on the complete source set, not on row order.
    var volatileSkipped = 0;
    final quarantined = <String>[];
    final quarantineReasons = <String, String>{};
    final failedReasons = <String>[];
    final skippedReasons = <String, int>{};
    void skipReason(String code) {
      skippedReasons[code] = (skippedReasons[code] ?? 0) + 1;
    }

    void quarantine(String key, String code) {
      quarantined.add(key);
      quarantineReasons[key] = code;
    }

    final facts = <_SourceFact>[];
    final claims = <_SourceClaim>[];
    final exclusions = <_SourceExclusion>[];
    final corrections = <_SourceCorrection>[];
    final claimCorrections = <_SourceClaimCorrection>[];
    final cancelReceipts = <_SourceCorrectionCancel>[];
    final activities = <_SourceActivity>[];
    final boundaries = <_SourceBoundary>[];

    for (final row in rows) {
      final key = row.read<String>('key');
      final rawValue = row.data['value'];
      final raw = rawValue is String ? rawValue : null;
      if (MemoryRuntimeKeys.isVolatile(key)) {
        // Correction journals/done receipts/review resolve markers are
        // device-local (backup payloads strip them) and never imported.
        volatileSkipped++;
        continue;
      }
      final namespace = MemoryRuntimeKeys.durableNamespace(key);
      if (namespace == null) {
        quarantine(key, 'unknown_namespace');
        continue;
      }
      Object? decoded;
      try {
        decoded = raw == null ? null : jsonDecode(raw);
      } catch (_) {
        quarantine(key, 'invalid_json');
        continue;
      }
      if (decoded is! Map) {
        quarantine(key, 'not_object');
        continue;
      }
      final json = decoded.cast<String, dynamic>();
      final Object? parsed;
      switch (namespace) {
        case MemoryRuntimeKeys.facts:
          parsed = _parseFactRecord(key, json);
          if (parsed is _SourceFact) facts.add(parsed);
        case MemoryRuntimeKeys.exclusions:
          parsed = _parseExclusionRecord(key, json);
          if (parsed is _SourceExclusion) exclusions.add(parsed);
        case MemoryRuntimeKeys.corrections:
          parsed = _parseCorrectionRecord(key, json);
          if (parsed is _SourceCorrection) corrections.add(parsed);
        case MemoryRuntimeKeys.claimCorrections:
          parsed = _parseClaimCorrectionRecord(key, json);
          if (parsed is _SourceClaimCorrection) claimCorrections.add(parsed);
        case MemoryRuntimeKeys.claims:
          parsed = _parseClaimRecord(key, json);
          if (parsed is _SourceClaim) claims.add(parsed);
        case MemoryRuntimeKeys.removedActivity:
          parsed = _parseActivityRecord(key, json);
          if (parsed is _SourceActivity) activities.add(parsed);
        case MemoryRuntimeKeys.clearBoundary:
          parsed = _parseBoundaryRecord(key, json);
          if (parsed is _SourceBoundary) boundaries.add(parsed);
        case MemoryRuntimeKeys.correctionCancel:
          parsed = _parseCorrectionCancelRecord(key, json);
          if (parsed is _SourceCorrectionCancel) cancelReceipts.add(parsed);
        default:
          parsed = null;
      }
      if (parsed == null) {
        quarantine(key, _quarantineReason(namespace));
      }
    }
    var allowActive = quarantined.isEmpty;
    final nowMs = now.toUtc().millisecondsSinceEpoch;

    var factsImported = 0;
    var factsMerged = 0;
    var factsKeptLocal = 0;
    var factsTombstones = 0;
    var factsSkipped = 0;
    var factsCorrected = 0;
    var claimsImported = 0;
    var claimsKeptLocal = 0;
    var claimsSkipped = 0;
    var exclusionsMerged = 0;
    var exclusionsKeptLocal = 0;
    var correctionsMerged = 0;
    var claimCorrectionsMerged = 0;
    var activitiesMerged = 0;
    var boundariesMerged = 0;
    var boundariesKeptLocal = 0;
    var cancelReceiptsMerged = 0;
    var cancelReceiptsKeptLocal = 0;
    var cancelReceiptsSkipped = 0;

    // Suppression-only records first: exclusions, correction markers, removed
    // activity and boundaries can only reduce what is remembered, so merging
    // them never resurrects anything. Corrections also gate claim imports.
    for (final exclusion in exclusions) {
      final target = await resolver.resolve(
        exclusion.stream,
        exclusion.messageId,
      );
      if (target == null) continue;
      final key = exclusionKey(target.$1, target.$2);
      if (await _exists(key)) {
        exclusionsKeptLocal++;
        continue;
      }
      await _insertIfAbsent(key, {
        'v': 1,
        'stream': target.$1,
        'messageId': target.$2,
        'at': exclusion.at ?? nowMs,
      });
      exclusionsMerged++;
    }
    for (final correction in corrections) {
      if (await _exists(correction.key)) continue;
      await _insertIfAbsent(correction.key, {
        'v': 1,
        'assistant': correction.assistant,
        'kind': correction.kind,
        'at': correction.at ?? nowMs,
      });
      correctionsMerged++;
    }
    for (final correction in claimCorrections) {
      if (await _exists(correction.key)) continue;
      await _insertIfAbsent(correction.key, {
        'v': 1,
        'assistant': correction.assistant,
        'normalized': correction.normalized,
        'at': correction.at ?? nowMs,
      });
      claimCorrectionsMerged++;
    }
    // Durable cancellation receipts travel with the backup so an operation
    // owned manual entry restored from the same snapshot can be cleaned up.
    // Local completion/ownership evidence always wins: never resurrect a
    // receipt for an operation the live database already completed, cancelled
    // or still owns.
    for (final receipt in cancelReceipts) {
      if (await _exists(receipt.key)) {
        cancelReceiptsKeptLocal++;
        continue;
      }
      if (await _cancelReceiptConflictsWithLocal(receipt)) {
        cancelReceiptsSkipped++;
        skipReason('cancel_receipt_local_operation');
        continue;
      }
      await _insertIfAbsent(receipt.key, {
        'v': 1,
        'operationId': receipt.operationId,
        'assistant': receipt.assistant,
        if (receipt.factKey != null) 'factKey': receipt.factKey,
        if (receipt.targetKind != null) 'targetKind': receipt.targetKind,
        'replacementDigest': receipt.replacementDigest,
        'replacementScope': receipt.replacementScope,
        'replacementAssistantId': receipt.replacementAssistantId,
        'at': receipt.at ?? nowMs,
      });
      cancelReceiptsMerged++;
    }

    // Imported correction markers suppress a normalized fact text for the
    // assistant/kind. `readEngineFacts` does not consult the marker table on
    // its own, so local active facts matching any merged marker must be
    // archived here or a restored correction could be resurrected as active.
    final correctionMarkers = <String, _SourceCorrection>{
      for (final correction in corrections) correction.key: correction,
    };
    final localCorrectionRows = await _db
        .customSelect(
          'SELECT key,value FROM main.chat_storage_meta_rows '
          'WHERE key GLOB ? ORDER BY key',
          variables: [Variable<String>('${MemoryRuntimeKeys.corrections}*')],
        )
        .get();
    for (final row in localCorrectionRows) {
      final key = row.read<String>('key');
      final raw = row.data['value'];
      Map<String, dynamic>? value;
      try {
        final decoded = raw is String ? jsonDecode(raw) : null;
        if (decoded is Map) value = decoded.cast<String, dynamic>();
      } catch (_) {
        value = null;
      }
      final parsed = value == null ? null : _parseCorrectionRecord(key, value);
      if (parsed == null) {
        // Unreadable local suppression state cannot be ignored: fail closed
        // for active imports and report it.
        if (!failedReasons.contains('local_correction_unreadable')) {
          failedReasons.add('local_correction_unreadable');
        }
        allowActive = false;
        continue;
      }
      correctionMarkers[parsed.key] = parsed;
    }
    if (correctionMarkers.isNotEmpty) {
      final localFactRows = await _db
          .customSelect(
            'SELECT key,value FROM main.chat_storage_meta_rows '
            'WHERE key GLOB ? ORDER BY key',
            variables: [Variable<String>('${MemoryRuntimeKeys.facts}*')],
          )
          .get();
      for (final row in localFactRows) {
        final key = row.read<String>('key');
        final raw = row.data['value'];
        Map<String, dynamic>? value;
        try {
          final decoded = raw is String ? jsonDecode(raw) : null;
          if (decoded is Map) value = decoded.cast<String, dynamic>();
        } catch (_) {
          value = null;
        }
        if (value == null ||
            value['v'] != 1 ||
            _factStatus(value['status']) != _FactStatus.active ||
            value['pendingOperation'] != null) {
          continue;
        }
        final assistant = value['assistant'];
        final kind = value['kind'];
        final text = value['text'];
        if (assistant is! String ||
            assistant.isEmpty ||
            kind is! String ||
            kind.isEmpty ||
            text is! String ||
            text.isEmpty) {
          continue;
        }
        if (!correctionMarkers.containsKey(
          _correctionMarkerKey(assistant, kind, text),
        )) {
          continue;
        }
        final revision = value['revision'] is int
            ? (value['revision'] as int) + 1
            : 2;
        await _put(key, {
          'v': 1,
          'assistant': assistant,
          'kind': kind,
          'refs': value['refs'] is List ? value['refs'] : const <Object?>[],
          'status': 'corrected',
          'revision': revision,
          'correctedAt': nowMs,
        });
        factsCorrected++;
      }
    }
    for (final activity in activities) {
      final target = await resolver.conversation(activity.stream);
      if (target == null) continue;
      if (!await _conversationOwned(target, activity.assistant)) continue;
      final key = activityKey(target);
      if (await _exists(key)) continue;
      await _insertIfAbsent(key, {
        'v': 1,
        'stream': target,
        'assistant': activity.assistant,
        'at': activity.at ?? nowMs,
      });
      activitiesMerged++;
    }
    for (final boundary in boundaries) {
      final target = await resolver.conversation(boundary.stream);
      if (target == null) continue;
      if (!await _conversationOwned(target, boundary.assistant)) continue;
      final count = await _messageCount(target);
      if (boundary.position < 0 || boundary.position >= count) continue;
      final key = boundaryKey(target);
      final existing = await _local(key);
      if (existing == null) {
        await _insertIfAbsent(key, {
          'v': 1,
          'stream': target,
          'assistant': boundary.assistant,
          'position': boundary.position,
          'at': boundary.at ?? nowMs,
        });
        boundariesMerged++;
        continue;
      }
      final value = existing.value;
      if (value == null ||
          value['v'] != 1 ||
          value['assistant'] != boundary.assistant ||
          value['stream'] != target ||
          value['position'] is! int) {
        // An unreadable local boundary is never overwritten.
        boundariesKeptLocal++;
        continue;
      }
      final localPosition = value['position'] as int;
      final localAt = value['at'] is int ? value['at'] as int : nowMs;
      final sourceAt = boundary.at ?? nowMs;
      // More restrictive wins: a higher position pins more history. Equal
      // positions keep the earliest boundary (a tie keeps the local row).
      final keepLocal =
          localPosition > boundary.position ||
          (localPosition == boundary.position && localAt <= sourceAt);
      if (keepLocal) {
        boundariesKeptLocal++;
        continue;
      }
      await _db.customStatement(
        'INSERT INTO main.chat_storage_meta_rows(key,value) VALUES(?,?) '
        'ON CONFLICT(key) DO UPDATE SET value=excluded.value',
        [
          key,
          jsonEncode({
            'v': 1,
            'stream': target,
            'assistant': boundary.assistant,
            'position': boundary.position,
            'at': boundary.at ?? nowMs,
          }),
        ],
      );
      boundariesMerged++;
    }

    // Facts next: claims are validated against the facts that exist after it.
    final bumpedFactRevisions = <String, Map<String, int>>{};
    for (final fact in facts) {
      if (fact.status == _FactStatus.pending || fact.pendingOperation != null) {
        // A cross-store correction parks a fact only while this device holds
        // its recovery journal. Journals are device-local and never merged,
        // so importing the parked row would create an orphan hidden forever.
        factsSkipped++;
        skipReason('pending_fact');
        continue;
      }
      if (fact.status == _FactStatus.active && !allowActive) {
        factsSkipped++;
        skipReason('quarantined_active_blocked');
        continue;
      }
      final local = await _local(fact.key);
      if (local != null) {
        final value = local.value;
        if (value == null ||
            value['v'] != 1 ||
            value['assistant'] != fact.assistant) {
          // Never rewrite a local row this build cannot read.
          factsKeptLocal++;
          skipReason('local_unreadable');
          continue;
        }
        if (value['pendingOperation'] != null) {
          // A parked local fact is owned by its local recovery journal.
          factsKeptLocal++;
          skipReason('pending_operation_owned');
          continue;
        }
        final localStatus = _factStatus(value['status']);
        if (localStatus != _FactStatus.active ||
            fact.status != _FactStatus.active) {
          // Local deleted/corrected/forgotten/pending wins, and a source
          // tombstone never deletes evidence that still exists only locally.
          factsKeptLocal++;
          continue;
        }
        if (_isExpiredUntil(value['until'], now)) {
          // Expired local evidence stays untouched (never revives by merge).
          factsKeptLocal++;
          skipReason('expired_fact');
          continue;
        }
        final localRefs = _refMap(value['refs']);
        if (localRefs == null ||
            value['kind'] is! String ||
            value['text'] is! String ||
            (value['text'] as String).isEmpty) {
          factsKeptLocal++;
          continue;
        }
        final incoming = await _remapFactRefs(fact, resolver);
        var added = false;
        for (final ref in incoming) {
          final encoded = jsonEncode(ref);
          if (localRefs.containsKey(encoded)) continue;
          if (localRefs.length >= _maxFactRefs) break;
          localRefs[encoded] = ref;
          added = true;
        }
        if (!added) continue;
        final revision = value['revision'] is int
            ? (value['revision'] as int) + 1
            : 2;
        await _put(fact.key, {
          ...value,
          'refs': localRefs.values.toList(growable: false),
          'revision': revision,
        });
        (bumpedFactRevisions[fact.assistant] ??= <String, int>{})[fact.key] =
            revision;
        factsMerged++;
        continue;
      }
      if (fact.status == _FactStatus.active) {
        if (correctionMarkers.containsKey(
          _correctionMarkerKey(fact.assistant, fact.kind, fact.text),
        )) {
          // A merged correction marker suppresses this normalized fact text.
          // Never insert it active; keep a corrected tombstone so a later
          // snapshot cannot recreate the same statement as active either.
          final refs = await _remapTombstoneRefs(fact, resolver);
          await _insertIfAbsent(fact.key, {
            'v': 1,
            'assistant': fact.assistant,
            'kind': fact.kind,
            'refs': refs,
            'status': 'corrected',
            'revision': fact.revision + 1,
            'correctedAt': nowMs,
          });
          factsCorrected++;
          factsSkipped++;
          skipReason('corrected_marker');
          continue;
        }
        if (_isExpiredUntil(fact.untilIso, now)) {
          factsSkipped++;
          skipReason('expired_fact');
          continue;
        }
        final refs = await _remapFactRefs(fact, resolver);
        if (refs.isEmpty) {
          // An active fact without verifiable evidence is not imported.
          factsSkipped++;
          skipReason('missing_evidence');
          continue;
        }
        await _insertIfAbsent(fact.key, {
          'v': 1,
          'assistant': fact.assistant,
          'kind': fact.kind,
          'text': fact.text,
          'refs': refs,
          if (fact.untilIso != null) 'until': fact.untilIso,
          'status': 'active',
          'revision': fact.revision,
          'updatedAt': nowMs,
        });
        factsImported++;
        continue;
      }
      // A source tombstone for a key this database never had: keep it so a
      // later snapshot cannot re-create the exact same statement.
      final refs = await _remapTombstoneRefs(fact, resolver);
      await _insertIfAbsent(fact.key, {
        'v': 1,
        'assistant': fact.assistant,
        'kind': fact.kind,
        if (fact.text.isNotEmpty) 'text': fact.text,
        'refs': refs,
        if (fact.untilIso != null) 'until': fact.untilIso,
        'status': _factStatusName(fact.status),
        'revision': fact.revision,
        if (fact.deletedAt != null) 'deletedAt': fact.deletedAt,
        if (fact.correctedAt != null) 'correctedAt': fact.correctedAt,
        if (fact.forgottenAt != null) 'forgottenAt': fact.forgottenAt,
        if (fact.supersededBy != null) 'supersededBy': fact.supersededBy,
      });
      factsTombstones++;
    }

    final evidenceCache = <String, _UsableEvidence>{};
    for (final claim in claims) {
      if (!allowActive) {
        claimsSkipped++;
        skipReason('quarantined_active_blocked');
        continue;
      }
      if (claim.pendingOperation != null) {
        claimsSkipped++;
        skipReason('pending_claim');
        continue;
      }
      if (claim.status != _ClaimStatus.active) {
        // Archived/corrected/forgotten claims are user decisions, not
        // evidence: only active claims travel, and an absent one can never
        // be reactivated by this merge.
        claimsSkipped++;
        continue;
      }
      if (await _exists(claim.key)) {
        // Local active, archived, corrected or user-corrected: local wins.
        claimsKeptLocal++;
        continue;
      }
      final usable = evidenceCache[claim.assistant] ??= await _usableEvidence(
        claim.assistant,
        now,
      );
      final corrected = await _correctedClaimStatements(claim.assistant);
      final draft = MemoryClaimDraft(
        type: claim.type,
        statement: claim.statement,
        when: claim.when,
        exceptions: claim.exceptions,
        refs: claim.refs,
        until: claim.until,
      );
      if (validateMemoryClaimDraft(
            draft,
            usable.evidence,
            now,
            correctedStatements: claim.userCorrected
                ? const <String>{}
                : corrected,
          ) !=
          MemoryClaimReject.none) {
        claimsSkipped++;
        skipReason('claim_rejected');
        continue;
      }
      final refRevisions = <String, int>{};
      for (final ref in claim.refs) {
        final revision = usable.revisions[ref];
        if (revision == null) break;
        refRevisions[ref] = revision;
      }
      if (refRevisions.length != claim.refs.length) {
        claimsSkipped++;
        skipReason('claim_ref_revision_missing');
        continue;
      }
      await _insertIfAbsent(claim.key, {
        'v': 1,
        'assistant': claim.assistant,
        'type': memoryClaimTypeName(claim.type),
        'statement': claim.statement,
        'when': claim.when,
        'exceptions': claim.exceptions,
        'refs': claim.refs,
        'refRevisions': refRevisions,
        if (claim.untilIso != null) 'until': claim.untilIso,
        'status': 'active',
        'revision': claim.revision,
        'userCorrected': claim.userCorrected,
        if (claim.createdAt != null) 'createdAt': claim.createdAt,
        'updatedAt': nowMs,
      });
      claimsImported++;
    }

    // A local active claim cites exact fact revisions. When merge adds
    // evidence to a local fact its revision advances, so keep those active
    // claims bound to the new revision instead of silently hiding them until
    // a future paid consolidation (restores must not schedule one).
    for (final entry in bumpedFactRevisions.entries) {
      final bumped = entry.value;
      if (bumped.isEmpty) continue;
      final rows = await _db
          .customSelect(
            'SELECT key,value FROM main.chat_storage_meta_rows '
            'WHERE key GLOB ? ORDER BY key',
            variables: [
              Variable<String>(
                '${MemoryRuntimeKeys.claims}${_key(entry.key)}.*',
              ),
            ],
          )
          .get();
      for (final row in rows) {
        final raw = row.data['value'];
        if (raw is! String) continue;
        Map<String, dynamic> claim;
        try {
          final decoded = jsonDecode(raw);
          if (decoded is! Map) continue;
          claim = decoded.cast<String, dynamic>();
        } catch (_) {
          continue;
        }
        if (claim['status'] != 'active' ||
            claim['assistant'] != entry.key ||
            claim['pendingOperation'] != null ||
            claim['refRevisions'] is! Map) {
          continue;
        }
        final revisions = Map<String, dynamic>.from(
          claim['refRevisions'] as Map,
        );
        var changed = false;
        for (final bump in bumped.entries) {
          if (!revisions.containsKey(bump.key)) continue;
          if (revisions[bump.key] != bump.value) {
            revisions[bump.key] = bump.value;
            changed = true;
          }
        }
        if (!changed) continue;
        await _put(row.read<String>('key'), {
          ...claim,
          'refRevisions': revisions,
        });
      }
    }

    final report = MemoryBackupMergeReport(
      factsImported: factsImported,
      factsMerged: factsMerged,
      factsKeptLocal: factsKeptLocal,
      factsTombstones: factsTombstones,
      factsSkipped: factsSkipped,
      claimsImported: claimsImported,
      claimsKeptLocal: claimsKeptLocal,
      claimsSkipped: claimsSkipped,
      exclusionsMerged: exclusionsMerged,
      exclusionsKeptLocal: exclusionsKeptLocal,
      correctionsMerged: correctionsMerged,
      claimCorrectionsMerged: claimCorrectionsMerged,
      activitiesMerged: activitiesMerged,
      boundariesMerged: boundariesMerged,
      boundariesKeptLocal: boundariesKeptLocal,
      factsCorrected: factsCorrected,
      cancelReceiptsMerged: cancelReceiptsMerged,
      cancelReceiptsKeptLocal: cancelReceiptsKeptLocal,
      cancelReceiptsSkipped: cancelReceiptsSkipped,
      volatileSkipped: volatileSkipped,
      quarantinedKeys: List.unmodifiable(quarantined),
      skippedReasons: Map.unmodifiable(skippedReasons),
      quarantineReasons: Map.unmodifiable(quarantineReasons),
      failedReasons: List.unmodifiable(failedReasons),
      activeImportsBlocked: !allowActive,
    );
    _lastReport = report;
    return report;
  }

  static String _quarantineReason(String namespace) => switch (namespace) {
    MemoryRuntimeKeys.facts => 'malformed_fact',
    MemoryRuntimeKeys.exclusions => 'malformed_exclusion',
    MemoryRuntimeKeys.removedActivity => 'malformed_activity',
    MemoryRuntimeKeys.corrections => 'malformed_correction',
    MemoryRuntimeKeys.claims => 'malformed_claim',
    MemoryRuntimeKeys.claimCorrections => 'malformed_claim_correction',
    MemoryRuntimeKeys.clearBoundary => 'malformed_boundary',
    MemoryRuntimeKeys.correctionCancel => 'malformed_cancel_receipt',
    _ => 'malformed_record',
  };

  /// Storage key of the durable correction marker for one normalized fact
  /// text. Mirrors `MemoryWriterSqliteStore._correctionKey`.
  static String _correctionMarkerKey(
    String assistantId,
    String kind,
    String text,
  ) =>
      '${MemoryRuntimeKeys.corrections}${_key(assistantId)}.'
      '${_digest([kind, text.trim().replaceAll(RegExp(r'\s+'), ' ').toLowerCase()])}';

  static bool _isExpiredUntil(Object? raw, DateTime now) {
    if (raw == null) return false;
    if (raw is! String) return true;
    try {
      return !DateTime.parse(raw).isAfter(now);
    } catch (_) {
      return true;
    }
  }

  /// True when local state already owns, completed or cancelled the same
  /// correction operation, so an old cancellation receipt must not be
  /// resurrected over it.
  Future<bool> _cancelReceiptConflictsWithLocal(
    _SourceCorrectionCancel receipt,
  ) async {
    final operationId = receipt.operationId;
    if (await _exists('${MemoryRuntimeKeys.correctionOperation}$operationId')) {
      return true;
    }
    if (await _exists('${MemoryRuntimeKeys.correctionDone}$operationId')) {
      return true;
    }
    final factKey = receipt.factKey;
    if (factKey == null) return false;
    final local = await _local(factKey);
    final value = local?.value;
    if (value == null) return false;
    if (value['pendingOperation'] != null) return true;
    final status = value['status'];
    // A locally active target (for example after an explicit abort restored
    // it) means this cancellation is stale for the live state; importing the
    // receipt could later delete a fresh operation manual with the same
    // deterministic operation id.
    if (status == null || status == 'active') return true;
    return value['lastCorrectionOperation'] == operationId;
  }

  // ---------------------------------------------------------------------
  // Storage helpers
  // ---------------------------------------------------------------------

  Future<void> _put(String key, Map<String, Object?> value) =>
      _db.customStatement(
        'INSERT INTO main.chat_storage_meta_rows(key,value) VALUES(?,?) '
        'ON CONFLICT(key) DO UPDATE SET value=excluded.value',
        [key, jsonEncode(value)],
      );

  Future<void> _insertIfAbsent(String key, Map<String, Object?> value) =>
      _db.customStatement(
        'INSERT OR IGNORE INTO main.chat_storage_meta_rows(key,value) '
        'VALUES(?,?)',
        [key, jsonEncode(value)],
      );

  Future<bool> _exists(String key) async {
    final row = await _db
        .customSelect(
          'SELECT 1 FROM main.chat_storage_meta_rows WHERE key=? LIMIT 1',
          variables: [Variable<String>(key)],
        )
        .getSingleOrNull();
    return row != null;
  }

  Future<_LocalRecord?> _local(String key) async {
    final row = await _db
        .customSelect(
          'SELECT value FROM main.chat_storage_meta_rows WHERE key=?',
          variables: [Variable<String>(key)],
        )
        .getSingleOrNull();
    if (row == null) return null;
    final raw = row.data['value'];
    if (raw is! String) return const _LocalRecord.unreadable();
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return const _LocalRecord.unreadable();
      return _LocalRecord(decoded.cast<String, dynamic>());
    } catch (_) {
      return const _LocalRecord.unreadable();
    }
  }

  Future<bool> _messageBelongsTo(
    String messageId,
    String conversationId,
  ) async {
    final row = await _db
        .customSelect(
          'SELECT 1 FROM main.message_rows WHERE id=? AND conversation_id=? LIMIT 1',
          variables: [
            Variable<String>(messageId),
            Variable<String>(conversationId),
          ],
        )
        .getSingleOrNull();
    return row != null;
  }

  Future<int> _messageCount(String conversationId) async {
    final row = await _db
        .customSelect(
          'SELECT count(*) AS total FROM main.message_rows WHERE conversation_id=?',
          variables: [Variable<String>(conversationId)],
        )
        .getSingle();
    return row.read<int>('total');
  }

  Future<bool> _conversationOwned(String stream, String assistant) async {
    final row = await _db
        .customSelect(
          'SELECT 1 FROM main.conversation_rows WHERE id=? '
          'AND (assistant_id=? OR assistant_id IS NULL) LIMIT 1',
          variables: [Variable<String>(stream), Variable<String>(assistant)],
        )
        .getSingleOrNull();
    return row != null;
  }

  /// One source row's `(stamp, body)` exactly as `MemoryWriterSqliteStore`
  /// would read it. `null` means the message is not usable evidence.
  Future<({String stamp, String? text})?> _sourceInfo(
    String schema,
    String stream,
    String messageId,
  ) async {
    final row = await _db
        .customSelect(
          '''
SELECT m.id, COALESCE(m.updated_at,m.timestamp) AS rev,
 p.updated_at AS part_rev, p.part_id,
 CASE WHEN length(p.payload)<=6000 AND length(CAST(p.payload AS BLOB))<=24000
      THEN p.payload END AS body
FROM $schema.message_rows m JOIN $schema.message_part_rows p
  ON p.revision_id=m.id AND p.ordinal=0
WHERE m.id=? AND m.conversation_id=? AND m.role='user' AND m.is_streaming=0
  AND m.sender_id IS NULL AND m.extras_json='{}' AND p.kind='text'
  AND NOT EXISTS(SELECT 1 FROM $schema.message_part_rows x
                 WHERE x.revision_id=m.id AND x.ordinal<>0)
''',
          variables: [Variable<String>(messageId), Variable<String>(stream)],
        )
        .getSingleOrNull();
    if (row == null) return null;
    final body = row.readNullable<String>('body');
    return (
      stamp: sourceStamp(
        messageId: messageId,
        revision: row.read<int>('rev'),
        partRevision: row.read<int>('part_rev'),
        partId: row.read<int>('part_id'),
        body: body,
      ),
      text: body,
    );
  }

  /// Remaps one fact's refs: the source stamp must still reproduce from the
  /// snapshot (evidence that changed after the fact was written is not
  /// refreshed into validity), and the copy must exist in `main` under the
  /// mapped conversation. The target message's own stamp is used, because the
  /// stamp digest includes the message id and part id of the copy.
  Future<List<List<String>>> _remapFactRefs(
    _SourceFact fact,
    _TargetResolver resolver,
  ) async {
    final refs = <String, List<String>>{};
    for (final ref in fact.refs) {
      final source = await _sourceInfo(
        'merge_source',
        ref.stream,
        ref.messageId,
      );
      if (source == null || source.stamp != ref.stamp) continue;
      final target = await resolver.resolve(ref.stream, ref.messageId);
      if (target == null) continue;
      if (!await _conversationOwned(target.$1, fact.assistant)) continue;
      final local = await _sourceInfo('main', target.$1, target.$2);
      if (local == null) continue;
      final triple = <String>[target.$1, target.$2, local.stamp];
      final encoded = jsonEncode(triple);
      if (refs.containsKey(encoded)) continue;
      if (refs.length >= _maxFactRefs) break;
      refs[encoded] = triple;
    }
    return refs.values.toList(growable: false);
  }

  /// Tombstone refs only need their identity remapped: they are not evidence
  /// and are never used to prove a fact, only to describe what was removed.
  Future<List<List<String>>> _remapTombstoneRefs(
    _SourceFact fact,
    _TargetResolver resolver,
  ) async {
    final refs = <String, List<String>>{};
    for (final ref in fact.refs) {
      final target = await resolver.resolve(ref.stream, ref.messageId);
      if (target == null) continue;
      final triple = <String>[target.$1, target.$2, ref.stamp];
      final encoded = jsonEncode(triple);
      if (refs.containsKey(encoded)) continue;
      if (refs.length >= _maxFactRefs) break;
      refs[encoded] = triple;
    }
    return refs.values.toList(growable: false);
  }

  // ---------------------------------------------------------------------
  // Claim evidence rules (mirror of the writer store's read-time gate)
  // ---------------------------------------------------------------------

  /// Active facts whose every source is still valid in `main`, keyed by fact
  /// key, plus the fact revisions claims must cite.
  Future<_UsableEvidence> _usableEvidence(
    String assistantId,
    DateTime now,
  ) async {
    final rows = await _db
        .customSelect(
          'SELECT key,value FROM main.chat_storage_meta_rows WHERE key GLOB ? '
          'ORDER BY key',
          variables: [
            Variable<String>(
              '${MemoryRuntimeKeys.facts}${_key(assistantId)}.*',
            ),
          ],
        )
        .get();
    final evidence = <String, MemoryClaimEvidence>{};
    final revisions = <String, int>{};
    for (final row in rows) {
      final key = row.read<String>('key');
      final raw = row.data['value'];
      if (raw is! String) continue;
      Map<String, dynamic> json;
      try {
        final decoded = jsonDecode(raw);
        if (decoded is! Map) continue;
        json = decoded.cast<String, dynamic>();
      } catch (_) {
        continue;
      }
      final fact = _parseLocalFact(key, json);
      if (fact == null || fact.assistantId != assistantId) continue;
      if (fact.validUntil != null && !fact.validUntil!.isAfter(now)) continue;
      if (!await _sourceStateValidFor(fact)) continue;
      final roots = <String, MemoryClaimRoot>{};
      var ok = true;
      for (final ref in fact.refs) {
        final root = await _originRoot(ref.stream, ref.messageId);
        if (root == null) {
          ok = false;
          break;
        }
        final source = await _sourceInfo('main', ref.stream, ref.messageId);
        if (source == null) {
          ok = false;
          break;
        }
        roots['${root.$1}\u0000${root.$2}'] = MemoryClaimRoot(
          rootStream: root.$1,
          normalizedSource: normalizeClaimText(source.text ?? ''),
        );
      }
      if (!ok || roots.isEmpty) continue;
      evidence[key] = MemoryClaimEvidence(
        factKey: key,
        kind: fact.kind,
        text: fact.text,
        roots: List.unmodifiable(roots.values),
      );
      revisions[key] = fact.revision;
    }
    return _UsableEvidence(evidence, revisions);
  }

  Future<bool> _sourceStateValidFor(_LocalFact fact) async {
    for (final ref in fact.refs) {
      if (!await _conversationOwned(ref.stream, fact.assistantId)) {
        return false;
      }
      final root = await _originRoot(ref.stream, ref.messageId);
      if (root == null) return false;
      if (await _excluded(root.$1, root.$2)) return false;
      final source = await _sourceInfo('main', ref.stream, ref.messageId);
      if (source == null || source.stamp != ref.stamp) return false;
      final selected = await _db
          .customSelect(
            '''SELECT 1 FROM main.message_rows m JOIN main.timeline_group_rows g
          ON g.conversation_id=m.conversation_id AND g.group_id=COALESCE(m.group_id,m.id)
          LEFT JOIN main.timeline_selection_rows s
            ON s.conversation_id=g.conversation_id AND s.group_id=g.group_id
          WHERE m.id=? AND m.id=${MessageTimelineIndex.selectedRevision('g')}''',
            variables: [Variable<String>(ref.messageId)],
          )
          .getSingleOrNull();
      if (selected == null) return false;
    }
    return true;
  }

  Future<bool> _excluded(String rootStream, String rootMessage) async =>
      _exists(exclusionKey(rootStream, rootMessage));

  Future<(String, String)?> _originRoot(String stream, String messageId) async {
    final row = await _db
        .customSelect(
          'SELECT extras_json FROM main.message_rows WHERE conversation_id=? AND id=?',
          variables: [Variable<String>(stream), Variable<String>(messageId)],
        )
        .getSingleOrNull();
    if (row == null) return null;
    final raw = row.readNullable<String>('extras_json');
    return _rootFromExtras(stream, messageId, raw);
  }

  /// Same rule as the writer: an unmarked row is its own root, an explicit
  /// unknown or malformed marker has no trustworthy identity.
  static (String, String)? _rootFromExtras(
    String stream,
    String messageId,
    String? raw,
  ) {
    if (raw != null && raw.isNotEmpty && raw != '{}') {
      try {
        final extras = jsonDecode(raw);
        if (extras is Map && extras['memoryOrigin'] is Map) {
          final origin = extras['memoryOrigin'] as Map;
          if (origin['unknown'] == 1 || origin['unknown'] == true) return null;
          final rootMessage = origin['messageId'];
          final rootStream = origin['conversationId'];
          if (rootMessage is String &&
              rootMessage.isNotEmpty &&
              rootStream is String &&
              rootStream.isNotEmpty) {
            return (rootStream, rootMessage);
          }
          return null;
        }
      } catch (_) {
        return null;
      }
    }
    return (stream, messageId);
  }

  Future<Set<String>> _correctedClaimStatements(String assistant) async {
    final rows = await _db
        .customSelect(
          'SELECT value FROM main.chat_storage_meta_rows WHERE key GLOB ?',
          variables: [
            Variable<String>(
              '${MemoryRuntimeKeys.claimCorrections}${_key(assistant)}.*',
            ),
          ],
        )
        .get();
    final result = <String>{};
    for (final row in rows) {
      final raw = row.data['value'];
      if (raw is! String) continue;
      try {
        final value = jsonDecode(raw);
        if (value is Map && value['normalized'] is String) {
          result.add(value['normalized'] as String);
        }
      } catch (_) {
        // Malformed markers are ignored exactly like the store does.
      }
    }
    return result;
  }

  // ---------------------------------------------------------------------
  // Record parsing (schema v1 only)
  // ---------------------------------------------------------------------

  static _ParsedKey? _ownerAndDigest(String key, String prefix) {
    if (!key.startsWith(prefix)) return null;
    final rest = key.substring(prefix.length);
    final dot = rest.indexOf('.');
    if (dot <= 0 || dot == rest.length - 1) return null;
    final digest = rest.substring(dot + 1);
    if (digest.contains('.')) return null;
    return _ParsedKey(rest.substring(0, dot), digest);
  }

  static _FactStatus? _factStatus(Object? raw) => switch (raw) {
    null || 'active' => _FactStatus.active,
    'deleted' => _FactStatus.deleted,
    'corrected' => _FactStatus.corrected,
    'forgotten' => _FactStatus.forgotten,
    'pending' => _FactStatus.pending,
    _ => null,
  };

  static String _factStatusName(_FactStatus status) => switch (status) {
    _FactStatus.active => 'active',
    _FactStatus.deleted => 'deleted',
    _FactStatus.corrected => 'corrected',
    _FactStatus.forgotten => 'forgotten',
    _FactStatus.pending => 'pending',
  };

  static _SourceFact? _parseFactRecord(String key, Map<String, dynamic> json) {
    if (json['v'] != 1) return null;
    final assistant = json['assistant'];
    final kind = json['kind'];
    if (assistant is! String || assistant.isEmpty) return null;
    if (kind is! String || kind.isEmpty) return null;
    final parts = _ownerAndDigest(key, MemoryRuntimeKeys.facts);
    if (parts == null || parts.owner != _key(assistant)) return null;
    if (!_hexDigest.hasMatch(parts.digest)) return null;
    final status = _factStatus(json['status']);
    if (status == null) return null;
    final rawRevision = json['revision'];
    if (rawRevision != null && (rawRevision is! int || rawRevision < 1)) {
      return null;
    }
    final revision = rawRevision is int ? rawRevision : 1;
    final rawPending = json['pendingOperation'];
    if (rawPending != null && (rawPending is! String || rawPending.isEmpty)) {
      return null;
    }
    String? untilIso;
    final rawUntil = json['until'];
    if (rawUntil != null) {
      if (rawUntil is! String) return null;
      try {
        DateTime.parse(rawUntil);
      } catch (_) {
        return null;
      }
      untilIso = rawUntil;
    }
    final rawRefs = json['refs'];
    if (rawRefs is! List) return null;
    final refs = <_SourceRef>[];
    for (final raw in rawRefs) {
      final ref = _parseSourceRef(raw);
      if (ref == null) return null;
      refs.add(ref);
    }
    final rawText = json['text'];
    if (rawText != null && rawText is! String) return null;
    final text = rawText is String ? rawText : '';
    if (status == _FactStatus.active) {
      if (text.isEmpty) return null;
      // Only an active record stores its text, so only it can prove that the
      // content-addressed key was written by this build for this content.
      if (parts.digest != _digest([kind, text, untilIso])) return null;
    }
    return _SourceFact(
      key: key,
      assistant: assistant,
      kind: kind,
      text: text,
      refs: List.unmodifiable(refs),
      status: status,
      revision: revision,
      untilIso: untilIso,
      deletedAt: _optionalInt(json['deletedAt']),
      correctedAt: _optionalInt(json['correctedAt']),
      forgottenAt: _optionalInt(json['forgottenAt']),
      supersededBy: _optionalFactKey(json['supersededBy']),
      pendingOperation: rawPending is String ? rawPending : null,
    );
  }

  static _SourceRef? _parseSourceRef(Object? raw) {
    if (raw is! List || raw.length < 3) return null;
    final stream = raw[0];
    final messageId = raw[1];
    final stamp = raw[2];
    if (stream is! String || stream.isEmpty) return null;
    if (messageId is! String || messageId.isEmpty) return null;
    if (stamp is! String || stamp.isEmpty) return null;
    return _SourceRef(stream: stream, messageId: messageId, stamp: stamp);
  }

  static int? _optionalInt(Object? raw) => raw is int ? raw : null;

  static String? _optionalFactKey(Object? raw) {
    if (raw is! String || raw.isEmpty) return null;
    if (!raw.startsWith(MemoryRuntimeKeys.facts)) return null;
    return raw;
  }

  static _SourceExclusion? _parseExclusionRecord(
    String key,
    Map<String, dynamic> json,
  ) {
    if (json['v'] != 1) return null;
    final stream = json['stream'];
    final messageId = json['messageId'];
    if (stream is! String || stream.isEmpty) return null;
    if (messageId is! String || messageId.isEmpty) return null;
    if (key != exclusionKey(stream, messageId)) return null;
    return _SourceExclusion(
      stream: stream,
      messageId: messageId,
      at: _optionalInt(json['at']),
    );
  }

  static _SourceCorrection? _parseCorrectionRecord(
    String key,
    Map<String, dynamic> json,
  ) {
    if (json['v'] != 1) return null;
    final assistant = json['assistant'];
    final kind = json['kind'];
    if (assistant is! String || assistant.isEmpty) return null;
    if (kind is! String || kind.isEmpty) return null;
    final parts = _ownerAndDigest(key, MemoryRuntimeKeys.corrections);
    if (parts == null || parts.owner != _key(assistant)) return null;
    if (!_hexDigest.hasMatch(parts.digest)) return null;
    return _SourceCorrection(
      key: key,
      assistant: assistant,
      kind: kind,
      at: _optionalInt(json['at']),
    );
  }

  static _SourceClaimCorrection? _parseClaimCorrectionRecord(
    String key,
    Map<String, dynamic> json,
  ) {
    if (json['v'] != 1) return null;
    final assistant = json['assistant'];
    final normalized = json['normalized'];
    if (assistant is! String || assistant.isEmpty) return null;
    if (normalized is! String || normalized.isEmpty) return null;
    if (key != claimCorrectionKey(assistant, normalized)) return null;
    return _SourceClaimCorrection(
      key: key,
      assistant: assistant,
      normalized: normalized,
      at: _optionalInt(json['at']),
    );
  }

  static _SourceClaim? _parseClaimRecord(
    String key,
    Map<String, dynamic> json,
  ) {
    if (json['v'] != 1) return null;
    final assistant = json['assistant'];
    final typeRaw = json['type'];
    final statement = json['statement'];
    final when = json['when'];
    final exceptions = json['exceptions'];
    final refs = json['refs'];
    if (assistant is! String || assistant.isEmpty) return null;
    if (typeRaw is! String || statement is! String || when is! String) {
      return null;
    }
    if (exceptions is! List || refs is! List) return null;
    final type = memoryClaimTypeFromName(typeRaw);
    if (type == null) return null;
    final statusRaw = json['status'];
    final _ClaimStatus status;
    switch (statusRaw) {
      case null || 'active':
        status = _ClaimStatus.active;
      case 'archived':
        status = _ClaimStatus.archived;
      case 'corrected':
        status = _ClaimStatus.corrected;
      case 'forgotten':
        status = _ClaimStatus.forgotten;
      default:
        return null;
    }
    final rawRevision = json['revision'];
    if (rawRevision != null && (rawRevision is! int || rawRevision < 1)) {
      return null;
    }
    final rawCorrected = json['userCorrected'];
    if (rawCorrected != null && rawCorrected is! bool) return null;
    final rawPending = json['pendingOperation'];
    if (rawPending != null && (rawPending is! String || rawPending.isEmpty)) {
      return null;
    }
    final parts = _ownerAndDigest(key, MemoryRuntimeKeys.claims);
    if (parts == null || parts.owner != _key(assistant)) return null;
    if (!_hexDigest.hasMatch(parts.digest)) return null;
    final parsedExceptions = <String>[];
    for (final item in exceptions) {
      if (item is! String) return null;
      parsedExceptions.add(item);
    }
    final parsedRefs = <String>[];
    for (final item in refs) {
      if (item is! String || item.isEmpty) return null;
      if (!item.startsWith(MemoryRuntimeKeys.facts)) return null;
      parsedRefs.add(item);
    }
    DateTime? until;
    String? untilIso;
    final rawUntil = json['until'];
    if (rawUntil != null) {
      if (rawUntil is! String) return null;
      try {
        until = DateTime.parse(rawUntil);
      } catch (_) {
        return null;
      }
      untilIso = rawUntil;
    }
    // The claim key is the digest of its normalized identity: an unreadable
    // or forged key is never imported as a claim.
    final expected = claimDigest(
      assistantId: assistant,
      type: type,
      statement: statement,
      when: when,
      until: until,
    );
    if (expected != parts.digest) return null;
    if (status == _ClaimStatus.active &&
        (statement.trim().isEmpty ||
            parsedRefs.isEmpty ||
            statement.length > memoryClaimMaxStatementLength)) {
      return null;
    }
    return _SourceClaim(
      key: key,
      assistant: assistant,
      type: type,
      statement: statement,
      when: when,
      exceptions: List.unmodifiable(parsedExceptions),
      refs: List.unmodifiable(parsedRefs),
      status: status,
      revision: rawRevision is int ? rawRevision : 1,
      userCorrected: rawCorrected == true,
      until: until,
      untilIso: untilIso,
      createdAt: _optionalInt(json['createdAt']),
      pendingOperation: rawPending is String ? rawPending : null,
    );
  }

  static _SourceCorrectionCancel? _parseCorrectionCancelRecord(
    String key,
    Map<String, dynamic> json,
  ) {
    if (json['v'] != 1) return null;
    final operationId = json['operationId'];
    final assistant = json['assistant'];
    final digest = json['replacementDigest'];
    final scope = json['replacementScope'];
    if (operationId is! String || operationId.isEmpty) return null;
    if (key != '${MemoryRuntimeKeys.correctionCancel}$operationId') {
      return null;
    }
    if (assistant is! String || assistant.isEmpty) return null;
    if (digest is! String || digest.isEmpty) return null;
    if (scope != 'assistant' && scope != 'global') return null;
    final factKey = json['factKey'];
    if (factKey != null && (factKey is! String || factKey.isEmpty)) {
      return null;
    }
    final targetKind = json['targetKind'];
    if (targetKind != null && targetKind != 'fact' && targetKind != 'claim') {
      return null;
    }
    final replacementAssistant = json['replacementAssistantId'];
    if (replacementAssistant != null && replacementAssistant is! String) {
      return null;
    }
    final at = json['at'];
    if (at != null && at is! int) return null;
    return _SourceCorrectionCancel(
      key: key,
      operationId: operationId,
      assistant: assistant,
      factKey: factKey is String ? factKey : null,
      targetKind: targetKind is String ? targetKind : null,
      replacementDigest: digest,
      replacementScope: scope as String,
      replacementAssistantId: replacementAssistant is String
          ? replacementAssistant
          : null,
      at: at is int ? at : null,
    );
  }

  static _SourceActivity? _parseActivityRecord(
    String key,
    Map<String, dynamic> json,
  ) {
    if (json['v'] != 1) return null;
    final stream = json['stream'];
    final assistant = json['assistant'];
    if (stream is! String || stream.isEmpty) return null;
    if (assistant is! String || assistant.isEmpty) return null;
    if (key != activityKey(stream)) return null;
    return _SourceActivity(
      stream: stream,
      assistant: assistant,
      at: _optionalInt(json['at']),
    );
  }

  static _SourceBoundary? _parseBoundaryRecord(
    String key,
    Map<String, dynamic> json,
  ) {
    if (json['v'] != 1) return null;
    final stream = json['stream'];
    final assistant = json['assistant'];
    final position = json['position'];
    if (stream is! String || stream.isEmpty) return null;
    if (assistant is! String || assistant.isEmpty) return null;
    if (position is! int || position < 0) return null;
    if (key != boundaryKey(stream)) return null;
    return _SourceBoundary(
      stream: stream,
      assistant: assistant,
      position: position,
      at: _optionalInt(json['at']),
    );
  }

  /// Parses a local (already resident) fact for claim evidence. Mirrors
  /// `MemoryWriterSqliteStore._parseFact` and only returns active records.
  static _LocalFact? _parseLocalFact(String key, Map<String, dynamic> json) {
    if (json['v'] != 1) return null;
    final assistant = json['assistant'];
    final kind = json['kind'];
    final text = json['text'];
    final rawRefs = json['refs'];
    final status = _factStatus(json['status']);
    if (assistant is! String || assistant.isEmpty) return null;
    if (kind is! String || kind.isEmpty) return null;
    if (status != _FactStatus.active) return null;
    if (json['pendingOperation'] != null) return null;
    if (text is! String || text.isEmpty) return null;
    if (rawRefs is! List || rawRefs.isEmpty) return null;
    DateTime? validUntil;
    final rawUntil = json['until'];
    if (rawUntil != null) {
      if (rawUntil is! String) return null;
      try {
        validUntil = DateTime.parse(rawUntil);
      } catch (_) {
        return null;
      }
    }
    final refs = <_LocalRef>[];
    for (final raw in rawRefs) {
      final ref = _parseSourceRef(raw);
      if (ref == null) return null;
      refs.add(_LocalRef(ref.stream, ref.messageId, ref.stamp));
    }
    final revision = json['revision'] is int ? json['revision'] as int : 1;
    return _LocalFact(
      key: key,
      assistantId: assistant,
      kind: kind,
      text: text,
      refs: List.unmodifiable(refs),
      revision: revision,
      validUntil: validUntil,
    );
  }

  /// Local refs as an ordered, de-duplicated map keyed by the stored tuple.
  /// Returns `null` when any local tuple is malformed so the record is left
  /// untouched instead of being rewritten from a partial read.
  static Map<String, List<String>>? _refMap(Object? raw) {
    if (raw is! List) return null;
    final refs = <String, List<String>>{};
    for (final item in raw) {
      if (item is! List || item.length < 3) return null;
      final triple = <String>[
        for (final part in item.take(3)) part is String ? part : '',
      ];
      if (triple.any((part) => part.isEmpty)) return null;
      refs[jsonEncode(triple)] = triple;
    }
    return refs;
  }
}

/// Resolves a source conversation/message to the copy in `main`.
///
/// Only ids produced by this merge are trusted: a marker that points at a
/// conversation which was skipped, or was never part of the snapshot, is not
/// guessed from a same-named local row (T16: same id, different assistant).
final class _TargetResolver {
  _TargetResolver(
    this._db, {
    required this.conversationTargets,
    required this.messageTargets,
    required this.skippedConversations,
  });

  final AppDatabase _db;
  final Map<String, String> conversationTargets;
  final Map<String, String> messageTargets;
  final Set<String> skippedConversations;

  Future<String?> conversation(String source) async {
    if (skippedConversations.contains(source)) return null;
    final target = conversationTargets[source];
    if (target == null) return null;
    final row = await _db
        .customSelect(
          'SELECT 1 FROM main.conversation_rows WHERE id=? LIMIT 1',
          variables: [Variable<String>(target)],
        )
        .getSingleOrNull();
    return row == null ? null : target;
  }

  Future<(String, String)?> resolve(
    String sourceStream,
    String sourceMessage,
  ) async {
    final targetConversation = await conversation(sourceStream);
    if (targetConversation == null) return null;
    final targetMessage = messageTargets[sourceMessage] ?? sourceMessage;
    final row = await _db
        .customSelect(
          'SELECT 1 FROM main.message_rows WHERE id=? AND conversation_id=? LIMIT 1',
          variables: [
            Variable<String>(targetMessage),
            Variable<String>(targetConversation),
          ],
        )
        .getSingleOrNull();
    if (row == null) return null;
    return (targetConversation, targetMessage);
  }
}

final class _ParsedKey {
  const _ParsedKey(this.owner, this.digest);

  final String owner;
  final String digest;
}

final class _LocalRecord {
  const _LocalRecord(this.value);
  const _LocalRecord.unreadable() : value = null;

  final Map<String, dynamic>? value;
}

final class _UsableEvidence {
  const _UsableEvidence(this.evidence, this.revisions);

  final Map<String, MemoryClaimEvidence> evidence;
  final Map<String, int> revisions;
}

enum _FactStatus { active, deleted, corrected, forgotten, pending }

enum _ClaimStatus { active, archived, corrected, forgotten }

final class _SourceRef {
  const _SourceRef({
    required this.stream,
    required this.messageId,
    required this.stamp,
  });

  final String stream;
  final String messageId;
  final String stamp;
}

final class _SourceFact {
  const _SourceFact({
    required this.key,
    required this.assistant,
    required this.kind,
    required this.text,
    required this.refs,
    required this.status,
    required this.revision,
    required this.untilIso,
    required this.deletedAt,
    required this.correctedAt,
    required this.forgottenAt,
    required this.supersededBy,
    required this.pendingOperation,
  });

  final String key;
  final String assistant;
  final String kind;
  final String text;
  final List<_SourceRef> refs;
  final _FactStatus status;
  final int revision;
  final String? untilIso;
  final int? deletedAt;
  final int? correctedAt;
  final int? forgottenAt;
  final String? supersededBy;
  final String? pendingOperation;
}

final class _SourceClaim {
  const _SourceClaim({
    required this.key,
    required this.assistant,
    required this.type,
    required this.statement,
    required this.when,
    required this.exceptions,
    required this.refs,
    required this.status,
    required this.revision,
    required this.userCorrected,
    required this.until,
    required this.untilIso,
    required this.createdAt,
    required this.pendingOperation,
  });

  final String key;
  final String assistant;
  final MemoryClaimType type;
  final String statement;
  final String when;
  final List<String> exceptions;
  final List<String> refs;
  final _ClaimStatus status;
  final int revision;
  final bool userCorrected;
  final DateTime? until;
  final String? untilIso;
  final int? createdAt;
  final String? pendingOperation;
}

final class _SourceExclusion {
  const _SourceExclusion({
    required this.stream,
    required this.messageId,
    required this.at,
  });

  final String stream;
  final String messageId;
  final int? at;
}

/// Durable content-free cancellation receipt carried by a backup for one
/// cancelled cross-store correction operation (manual cleanup only).
final class _SourceCorrectionCancel {
  const _SourceCorrectionCancel({
    required this.key,
    required this.operationId,
    required this.assistant,
    required this.factKey,
    required this.targetKind,
    required this.replacementDigest,
    required this.replacementScope,
    required this.replacementAssistantId,
    required this.at,
  });

  final String key;
  final String operationId;
  final String assistant;
  final String? factKey;
  final String? targetKind;
  final String replacementDigest;
  final String replacementScope;
  final String? replacementAssistantId;
  final int? at;
}

final class _SourceCorrection {
  const _SourceCorrection({
    required this.key,
    required this.assistant,
    required this.kind,
    required this.at,
  });

  final String key;
  final String assistant;
  final String kind;
  final int? at;
}

final class _SourceClaimCorrection {
  const _SourceClaimCorrection({
    required this.key,
    required this.assistant,
    required this.normalized,
    required this.at,
  });

  final String key;
  final String assistant;
  final String normalized;
  final int? at;
}

final class _SourceActivity {
  const _SourceActivity({
    required this.stream,
    required this.assistant,
    required this.at,
  });

  final String stream;
  final String assistant;
  final int? at;
}

final class _SourceBoundary {
  const _SourceBoundary({
    required this.stream,
    required this.assistant,
    required this.position,
    required this.at,
  });

  final String stream;
  final String assistant;
  final int position;
  final int? at;
}

final class _LocalRef {
  const _LocalRef(this.stream, this.messageId, this.stamp);

  final String stream;
  final String messageId;
  final String stamp;
}

final class _LocalFact {
  const _LocalFact({
    required this.key,
    required this.assistantId,
    required this.kind,
    required this.text,
    required this.refs,
    required this.revision,
    required this.validUntil,
  });

  final String key;
  final String assistantId;
  final String kind;
  final String text;
  final List<_LocalRef> refs;
  final int revision;
  final DateTime? validUntil;
}
