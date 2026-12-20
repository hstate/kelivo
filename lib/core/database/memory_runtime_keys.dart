/// Storage-key registry for the adaptive memory engine v2 records kept in
/// `chat_storage_meta_rows`.
///
/// The writer store owns these keys; this file only names them so backup,
/// restore, merge and the legacy fallback guard can agree on one list without
/// importing the store. Keep the constants byte-identical to
/// `MemoryWriterSqliteStore` (`_prefix`, `_enginePrefix` and the namespace
/// suffixes there); [_registryDigestInput] exists so a test can compare both.
///
/// Two kinds of records share the prefix namespace:
///
/// * **durable** — user-managed truth: facts, synthesized claims, user
///   exclusions, fact/claim corrections and cleared-learning boundaries, plus
///   the removed-activity preference. They must travel in a backup and be
///   restorable; losing them would resurrect forgotten text.
/// * **volatile** — device-local scheduling, tokens and unconfirmed drafts:
///   writer task rows (run tokens, pending windows), claim dirty/rebuild
///   drafts, retry backoff, learning generation, per-assistant durable scope
///   authorization versions (the legacy global `scopeauth.v1` key shares that
///   reserved prefix) and writer review candidates.
///   They must never be exported, restored, merged or allowed to trigger a paid
///   background pass after a restore.
abstract final class MemoryRuntimeKeys {
  MemoryRuntimeKeys._();

  static const writerPrefix = 'memory.writer.v1.';
  static const enginePrefix = 'memory.engine.v1.';

  // ── durable, user-managed state ─────────────────────────────────────────

  static const facts = '${writerPrefix}fact.';
  static const exclusions = '${enginePrefix}exclude.';
  static const removedActivity = '${enginePrefix}activity.';
  static const corrections = '${enginePrefix}corrected.';
  static const claims = '${enginePrefix}claim.';
  static const claimCorrections = '${enginePrefix}claimcorrected.';
  static const clearBoundary = '${enginePrefix}boundary.';

  // Cross-store correction coordination. Cancellation receipts contain only
  // a content digest and must survive a backup until the operation-owned
  // manual entry has been cleaned up; all other operation rows are volatile.
  static const correctionCancel = 'memory_correction_cancel_v1.';

  // ── volatile, device-local state ────────────────────────────────────────

  static const tasks = '${writerPrefix}task.';
  static const claimDirty = '${enginePrefix}claimdirty.';
  static const claimDraft = '${enginePrefix}claimdraft.';
  static const claimRebuild = '${enginePrefix}claimrebuild.';
  static const claimRetry = '${enginePrefix}claimretry.';
  static const generation = '${enginePrefix}generation.';
  static const scopeAuth = '${enginePrefix}scopeauth.';
  static const review = '${enginePrefix}review.';
  static const correctionOperation = 'memory_correction_op_v1.';
  static const correctionDone = 'memory_correction_done_v1.';
  static const reviewResolve = 'memory_review_resolve_v1.';

  /// Volatile scheduling hints only: derived markers and drafts that may
  /// start a paid background pass. Unlike [volatilePrefixes] this deliberately
  /// excludes cross-store correction journals/receipts and review-resolution
  /// receipts, which belong to local pending operation state and must survive
  /// a partial restore or merge (see [deleteSchedulingVolatileStatement]).
  static const schedulingVolatilePrefixes = <String>[
    tasks,
    claimDirty,
    claimDraft,
    claimRebuild,
    claimRetry,
    generation,
    review,
  ];

  static const durablePrefixes = <String>[
    facts,
    exclusions,
    removedActivity,
    corrections,
    claims,
    claimCorrections,
    clearBoundary,
    correctionCancel,
  ];

  /// GLOB patterns that match [volatilePrefixes]. Kept as prefixes with a
  /// trailing `*` so `sanitizeDatabase` can delete them in one statement.
  static const volatilePrefixes = <String>[
    tasks,
    claimDirty,
    claimDraft,
    claimRebuild,
    claimRetry,
    generation,
    scopeAuth,
    review,
    correctionOperation,
    correctionDone,
    reviewResolve,
  ];

  static Iterable<String> get volatileGlobs =>
      volatilePrefixes.map((prefix) => '$prefix*');

  /// Root prefixes reserved by the v2 memory runtime. Any key under them that
  /// is not a known durable/volatile namespace (for example a newer version
  /// or a truncated/corrupted key) is unknown and callers must fail closed.
  static const List<String> _reservedRoots = <String>[
    'memory.writer.',
    'memory.engine.',
    'memory_correction_',
    'memory_review_resolve_',
  ];

  /// True for any record under the v2 writer/engine namespace, including
  /// versions and correction/review journals this build does not know about.
  static bool isMemoryRecordKey(String key) =>
      _reservedRoots.any(key.startsWith);

  static bool isDurable(String key) => durablePrefixes.any(key.startsWith);

  static bool isVolatile(String key) => volatilePrefixes.any(key.startsWith);

  /// True for a v2 key whose version or namespace this build cannot interpret.
  /// Callers must fail closed: keep the row untouched and stop using semantics
  /// that would contradict it.
  static bool isUnknownMemoryRecord(String key) {
    if (!isMemoryRecordKey(key)) return false;
    return !isDurable(key) && !isVolatile(key);
  }

  static String? durableNamespace(String key) {
    for (final prefix in durablePrefixes) {
      if (key.startsWith(prefix)) return prefix;
    }
    return null;
  }

  static String? volatileNamespace(String key) {
    for (final prefix in volatilePrefixes) {
      if (key.startsWith(prefix)) return prefix;
    }
    return null;
  }

  static String _volatileWhere(Iterable<String> prefixes) => prefixes
      .map((prefix) => "key GLOB '${prefix.replaceAll("'", "''")}*'")
      .join(' OR ');

  /// Statement that removes every volatile record. Used on backup payloads
  /// (they are disposable copies) and never on the user's live database.
  static String get deleteVolatileStatement =>
      'DELETE FROM chat_storage_meta_rows WHERE '
      '${_volatileWhere(volatilePrefixes)};';

  /// Statement for the live database after a memory-state merge/import.
  /// Keeps parked correction targets, cross-store operation journals/done
  /// receipts and durable cancellation receipts intact: they are pending
  /// user-visible operation state, not disposable scheduling hints.
  static String get deleteSchedulingVolatileStatement =>
      'DELETE FROM chat_storage_meta_rows WHERE '
      '${_volatileWhere(schedulingVolatilePrefixes)};';

  /// Stable description used by tests to compare this registry with the store.
  static const List<String> registryDigestInput = <String>[
    'memory.writer.v1.task.',
    'memory.writer.v1.fact.',
    'memory.engine.v1.exclude.',
    'memory.engine.v1.activity.',
    'memory.engine.v1.corrected.',
    'memory.engine.v1.claim.',
    'memory.engine.v1.claimdirty.',
    'memory.engine.v1.claimcorrected.',
    'memory.engine.v1.claimdraft.',
    'memory.engine.v1.claimrebuild.',
    'memory.engine.v1.claimretry.',
    'memory.engine.v1.review.',
    'memory.engine.v1.boundary.',
    'memory.engine.v1.generation.',
    'memory.engine.v1.scopeauth.',
    'memory_correction_op_v1.',
    'memory_correction_done_v1.',
    'memory_correction_cancel_v1.',
    'memory_review_resolve_v1.',
  ];
}
