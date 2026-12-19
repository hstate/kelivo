/// §12 legacy progress freeze gate for the isolated v2 Writer.
///
/// The old automatic memory route only kept one integer watermark per
/// conversation (`conversation_rows.last_memory_extracted_order`) plus
/// unversioned memory entries (`memory_entry_rows.payload.source`). The v2
/// writer instead advances per-source-revision cursors and stores facts under
/// `memory.writer.v1.fact.*`. There is no faithful mapping from an old
/// watermark to v2 source cursors: the old Gatekeeper/Extractor saw other
/// windows, prompts and revisions, so treating an old watermark as "done" (or
/// as "nothing learned yet, start at message 0") would either silently learn
/// history the old engine already processed or mark old progress complete.
///
/// The store therefore refuses automatic learning for an assistant whose
/// durable SQLite still carries legacy learning evidence, persists that
/// decision inside the assistant's learning-state row
/// (`memory.engine.v1.generation.<assistant>`), revokes pending experimental
/// tasks and waits for an explicit user confirmation. Only an explicit
/// confirmation records a message-rowid high-water mark after which genuinely
/// new turns may be learned. This library is pure Dart (no Flutter or drift
/// imports) so the decision matrix is unit-testable on its own.
library;

/// Why automatic learning is frozen for one assistant.
enum LegacyMemoryFreezeReason {
  /// Old `last_memory_extracted_order` (or a malformed progress value) exists.
  legacyProgress,

  /// Old memory entries whose source is not explicitly manual exist.
  legacyAutoMemory,

  /// Legacy state could not be read; fail closed.
  legacyStateUnreadable,

  /// A persisted gate marker is malformed or its boundary is unusable.
  invalidMarker,
}

extension LegacyMemoryFreezeReasonCode on LegacyMemoryFreezeReason {
  /// Stable code stored in the marker and reported to the status view.
  String get code => switch (this) {
    LegacyMemoryFreezeReason.legacyProgress => 'legacy_progress',
    LegacyMemoryFreezeReason.legacyAutoMemory => 'legacy_auto_memory',
    LegacyMemoryFreezeReason.legacyStateUnreadable => 'legacy_state_unreadable',
    LegacyMemoryFreezeReason.invalidMarker => 'invalid_legacy_marker',
  };
}

/// Durable migration state of one assistant's isolated learning.
enum LegacyMemoryGateState {
  /// No legacy learning evidence was found (new install or never-learned
  /// history). Automatic learning may start normally.
  clear,

  /// Legacy evidence exists and no safe cursor mapping exists. No automatic
  /// task may be created, claimed, prepared or committed; the user has to
  /// confirm a future-only start explicitly.
  frozen,

  /// The user explicitly confirmed a future-only start. Only completed turns
  /// whose user and assistant messages are newer than the recorded rowid
  /// boundary may be learned; older messages are never imported.
  futureOnly,
}

/// Durable legacy evidence read from one SQLite database for one assistant.
///
/// All counts are conservative: malformed values are counted as evidence (fail
/// closed) instead of being ignored. `assistantAutoMemories` only includes
/// non-manual or unreadable entries scoped to this assistant; global entries
/// (`globalAutoMemories`) are only treated as evidence for an assistant that
/// also has conversations with messages, so a history-free assistant on a
/// shared device stays clear.
final class LegacyMemoryEvidence {
  const LegacyMemoryEvidence({
    required this.conversationsWithMessages,
    required this.legacyProgressConversations,
    required this.assistantAutoMemories,
    required this.globalAutoMemories,
    this.unreadable = false,
  });

  /// Conversations owned by (or unowned default-owned by) the assistant that
  /// still contain at least one message.
  final int conversationsWithMessages;

  /// Conversations whose `last_memory_extracted_order` is >= 0, < -1, NULL or
  /// not an integer.
  final int legacyProgressConversations;

  /// Assistant-scoped memory entries whose payload has no explicit `manual`
  /// source (extracted, distilled, tool, missing, unknown or malformed JSON).
  final int assistantAutoMemories;

  /// Global-scoped memory entries with the same non-manual criterion.
  final int globalAutoMemories;

  /// A legacy query failed; the caller must fail closed.
  final bool unreadable;

  bool get hasLegacyEvidence =>
      unreadable ||
      legacyProgressConversations > 0 ||
      assistantAutoMemories > 0 ||
      (conversationsWithMessages > 0 && globalAutoMemories > 0);

  Map<String, Object?> toJson() => {
    'conversations': conversationsWithMessages,
    'progress': legacyProgressConversations,
    'autoMemories': assistantAutoMemories,
    'globalAutoMemories': globalAutoMemories,
    if (unreadable) 'unreadable': true,
  };
}

/// Pure decision matrix over [LegacyMemoryEvidence]:
///
/// 1. unreadable legacy state -> frozen (`legacy_state_unreadable`);
/// 2. any old progress watermark -> frozen (`legacy_progress`);
/// 3. any assistant-scoped old automatic memory -> frozen
///    (`legacy_auto_memory`);
/// 4. global old automatic memory plus own history -> frozen
///    (`legacy_auto_memory`);
/// 5. otherwise clear (a new install, a history-free assistant, or history
///    that never had automatic learning: normal future-only observation is
///    already enforced by `observeCompleted`, which starts before the newest
///    user message of the new turn and never at message 0).
LegacyMemoryGate decideLegacyMemoryGate(LegacyMemoryEvidence evidence) {
  if (evidence.unreadable) {
    return const LegacyMemoryGate.frozen(reasonCode: 'legacy_state_unreadable');
  }
  if (evidence.legacyProgressConversations > 0) {
    return LegacyMemoryGate.frozen(
      reasonCode: LegacyMemoryFreezeReason.legacyProgress.code,
    );
  }
  if (evidence.assistantAutoMemories > 0) {
    return LegacyMemoryGate.frozen(
      reasonCode: LegacyMemoryFreezeReason.legacyAutoMemory.code,
    );
  }
  if (evidence.conversationsWithMessages > 0 &&
      evidence.globalAutoMemories > 0) {
    return LegacyMemoryGate.frozen(
      reasonCode: LegacyMemoryFreezeReason.legacyAutoMemory.code,
    );
  }
  return const LegacyMemoryGate.clear();
}

/// Immutable decoded gate. `reason` is a stable code (never UI text).
final class LegacyMemoryGate {
  const LegacyMemoryGate.clear()
    : state = LegacyMemoryGateState.clear,
      reason = '',
      boundaryRowId = null,
      boundaryMaxTimestamp = null,
      frozenAtMs = null,
      confirmedAtMs = null;

  const LegacyMemoryGate.frozen({
    String reasonCode = 'legacy_state_unreadable',
    this.frozenAtMs,
  }) : state = LegacyMemoryGateState.frozen,
       reason = reasonCode,
       boundaryRowId = null,
       boundaryMaxTimestamp = null,
       confirmedAtMs = null;

  const LegacyMemoryGate.futureOnly({
    required this.boundaryRowId,
    this.boundaryMaxTimestamp,
    this.reason = 'user_confirmed',
    this.frozenAtMs,
    this.confirmedAtMs,
  }) : state = LegacyMemoryGateState.futureOnly;

  final LegacyMemoryGateState state;
  final String reason;

  /// Highest `message_rows.rowid` that existed when the user confirmed.
  final int? boundaryRowId;

  /// Highest `message_rows.timestamp` (microseconds) that existed when the
  /// user confirmed. SQLite may reuse rowids after the newest rows are
  /// deleted (implicit rowid, no AUTOINCREMENT); the timestamp fallback keeps
  /// a genuinely new message learnable after the user clears old history.
  final int? boundaryMaxTimestamp;
  final int? frozenAtMs;
  final int? confirmedAtMs;

  bool get isFrozen => state == LegacyMemoryGateState.frozen;
  bool get isFutureOnly => state == LegacyMemoryGateState.futureOnly;

  @override
  bool operator ==(Object other) =>
      other is LegacyMemoryGate &&
      other.state == state &&
      other.reason == reason &&
      other.boundaryRowId == boundaryRowId &&
      other.boundaryMaxTimestamp == boundaryMaxTimestamp &&
      other.frozenAtMs == frozenAtMs &&
      other.confirmedAtMs == confirmedAtMs;

  @override
  int get hashCode => Object.hash(
    state,
    reason,
    boundaryRowId,
    boundaryMaxTimestamp,
    frozenAtMs,
    confirmedAtMs,
  );

  @override
  String toString() =>
      'LegacyMemoryGate(${state.name}, $reason, boundary=$boundaryRowId)';
}

/// Decodes the `legacyFreeze` member of the assistant learning-state row.
///
/// Anything this build cannot interpret fails closed as frozen
/// (`invalid_legacy_marker`): an unknown or corrupted state must never grant
/// automatic learning. A `future_only` marker without a non-negative integer
/// rowid boundary is equally unusable, because the boundary is what prevents
/// importing old messages.
LegacyMemoryGate decodeLegacyMemoryGate(Object? raw) {
  if (raw == null) return const LegacyMemoryGate.clear();
  if (raw is! Map) {
    return const LegacyMemoryGate.frozen(reasonCode: 'invalid_legacy_marker');
  }
  final state = raw['state'];
  final reason = raw['reason'];
  final at = raw['at'];
  final frozenAt = raw['frozenAt'];
  final frozenAtMs = frozenAt is int && frozenAt >= 0 ? frozenAt : null;
  if (state == 'frozen') {
    return LegacyMemoryGate.frozen(
      reasonCode: reason is String && reason.isNotEmpty
          ? reason
          : LegacyMemoryFreezeReason.invalidMarker.code,
      frozenAtMs: at is int && at >= 0 ? at : null,
    );
  }
  if (state == 'future_only') {
    final boundary = raw['boundaryRowId'];
    if (boundary is! int || boundary < 0) {
      return const LegacyMemoryGate.frozen(reasonCode: 'invalid_legacy_marker');
    }
    final rawMaxTimestamp = raw['boundaryMaxTimestamp'];
    if (rawMaxTimestamp != null &&
        (rawMaxTimestamp is! int || rawMaxTimestamp < 0)) {
      return const LegacyMemoryGate.frozen(reasonCode: 'invalid_legacy_marker');
    }
    return LegacyMemoryGate.futureOnly(
      boundaryRowId: boundary,
      boundaryMaxTimestamp: rawMaxTimestamp as int?,
      reason: reason is String && reason.isNotEmpty ? reason : 'user_confirmed',
      frozenAtMs: frozenAtMs,
      confirmedAtMs: at is int && at >= 0 ? at : null,
    );
  }
  return const LegacyMemoryGate.frozen(reasonCode: 'invalid_legacy_marker');
}

/// Serializes a frozen gate into the durable marker JSON.
Map<String, Object?> encodeFrozenLegacyGate({
  required String reasonCode,
  required int atMs,
  LegacyMemoryEvidence? evidence,
}) => {
  'state': 'frozen',
  'reason': reasonCode.isEmpty
      ? LegacyMemoryFreezeReason.invalidMarker.code
      : reasonCode,
  'at': atMs,
  if (evidence != null) 'evidence': evidence.toJson(),
};

/// Serializes an explicitly confirmed future-only gate.
Map<String, Object?> encodeFutureOnlyLegacyGate({
  required int atMs,
  required int boundaryRowId,
  int? boundaryMaxTimestamp,
  String reason = 'user_confirmed',
  int? frozenAtMs,
}) => {
  'state': 'future_only',
  'reason': reason,
  'at': atMs,
  'boundaryRowId': boundaryRowId,
  if (boundaryMaxTimestamp != null)
    'boundaryMaxTimestamp': boundaryMaxTimestamp,
  if (frozenAtMs != null) 'frozenAt': frozenAtMs,
};

/// True when one message is strictly newer than an explicit confirmation.
///
/// `clear` (no legacy evidence) admits every message; `frozen` admits none.
/// A `future_only` gate compares the durable `message_rows.rowid` against the
/// rowid boundary first, then falls back to the message timestamp: SQLite may
/// reuse an implicit rowid after the newest rows are deleted, so a genuinely
/// new message after the user cleared old history would otherwise be rejected
/// forever. Old messages have both an old rowid and a timestamp not newer than
/// the highest timestamp captured at confirmation, so they are never admitted.
bool legacyMessageAfterBoundary(
  LegacyMemoryGate gate, {
  required int? rowId,
  required int? timestampUs,
}) {
  switch (gate.state) {
    case LegacyMemoryGateState.clear:
      return true;
    case LegacyMemoryGateState.frozen:
      return false;
    case LegacyMemoryGateState.futureOnly:
      final boundary = gate.boundaryRowId;
      if (boundary == null || boundary < 0) return false;
      if (rowId != null && rowId > boundary) return true;
      final maxTimestamp = gate.boundaryMaxTimestamp;
      return maxTimestamp != null &&
          maxTimestamp >= 0 &&
          timestampUs != null &&
          timestampUs > maxTimestamp;
  }
}

/// True when a completion may be learned under [gate].
///
/// * `clear` (no legacy evidence): true.
/// * `frozen`: false, automatic learning is blocked.
/// * `future_only`: both the turn's user message and its assistant completion
///   must be strictly newer than the confirmation boundary (see
///   [legacyMessageAfterBoundary]). A completion replayed for old history, a
///   turn in flight across the confirmation (its user message predates the
///   boundary) or a missing row never qualifies, so confirming can never
///   import or relearn old messages.
bool legacyTurnAfterBoundary(
  LegacyMemoryGate gate, {
  required int? userRowId,
  required int? assistantRowId,
  int? userTimestamp,
  int? assistantTimestamp,
}) =>
    legacyMessageAfterBoundary(
      gate,
      rowId: userRowId,
      timestampUs: userTimestamp,
    ) &&
    legacyMessageAfterBoundary(
      gate,
      rowId: assistantRowId,
      timestampUs: assistantTimestamp,
    );
