import '../../models/memory_entry.dart';
import 'memory_cognition.dart';
import 'memory_engine_policy.dart';

typedef MemoryOperationManualEntry = ({MemoryEntry entry, bool owned});

final class MemoryEngineSourceRef {
  const MemoryEngineSourceRef({
    required this.stream,
    required this.messageId,
    required this.revision,
    this.rootStream,
    this.rootMessageId,
  });

  final String stream;
  final String messageId;
  final String revision;
  final String? rootStream;
  final String? rootMessageId;

  String get rootStreamId => rootStream ?? stream;
  String get rootMessageKey => rootMessageId ?? messageId;

  Map<String, Object?> toJson() => {
    'stream': stream,
    'messageId': messageId,
    'revision': revision,
    if (rootStream != null) 'rootStream': rootStream,
    if (rootMessageId != null) 'rootMessageId': rootMessageId,
  };
}

final class MemoryEngineFact {
  const MemoryEngineFact({
    required this.id,
    required this.assistantId,
    required this.kind,
    required this.text,
    required this.refs,
    required this.status,
    required this.revision,
    this.validUntil,
  });

  final String id;
  final String assistantId;
  final String kind;
  final String text;
  final List<MemoryEngineSourceRef> refs;
  final MemoryEngineStatus status;
  final int revision;
  final DateTime? validUntil;
}

final class MemoryEngineFactDecision {
  const MemoryEngineFactDecision(this.fact, this.sourceState, this.access);

  final MemoryEngineFact fact;
  final MemoryEngineSourceState sourceState;
  final MemoryAccessDecision access;
}

final class MemoryEngineFactRead {
  const MemoryEngineFactRead({
    required this.usable,
    required this.denied,
    required this.unknown,
    required this.totalScanned,
    required this.truncated,
    this.rowsRead = 0,
    this.pages = 0,
  });

  final List<MemoryEngineFact> usable;
  final int denied;
  final int unknown;
  final int totalScanned;
  final bool truncated;

  /// Bounded read telemetry for R5 performance checks, not user content.
  final int rowsRead;
  final int pages;
}

final class MemoryEngineClaim {
  const MemoryEngineClaim({
    required this.id,
    required this.assistantId,
    required this.type,
    required this.statement,
    required this.when,
    required this.exceptions,
    required this.refs,
    required this.status,
    required this.revision,
    required this.userCorrected,
    this.until,
  });

  final String id;
  final String assistantId;
  final MemoryClaimType type;
  final String statement;
  final String when;
  final List<String> exceptions;
  final List<String> refs;
  final MemoryClaimStatus status;
  final int revision;
  final bool userCorrected;
  final DateTime? until;
}

final class MemoryEngineClaimRead {
  const MemoryEngineClaimRead({
    required this.usable,
    required this.denied,
    required this.unknown,
    required this.totalScanned,
    required this.truncated,
  });

  final List<MemoryEngineClaim> usable;
  final int denied;
  final int unknown;
  final int totalScanned;
  final bool truncated;
}

/// Bounded, content-free page of usable automatic claims for management
/// screens. [nextCursor] is the opaque keyset cursor to pass to the next call
/// (`null` when no claim rows remain); items are never cached across calls.
final class MemoryEngineClaimPage {
  const MemoryEngineClaimPage({
    required this.items,
    required this.nextCursor,
    this.denied = 0,
    this.unknown = 0,
    this.totalScanned = 0,
    this.rowsRead = 0,
    this.pages = 0,
    this.truncated = false,
  });

  final List<MemoryEngineClaim> items;
  final String? nextCursor;
  final int denied;
  final int unknown;
  final int totalScanned;

  /// Bounded read telemetry for the claim read caps, not user content.
  final int rowsRead;
  final int pages;

  /// True when this call stopped before covering every remaining row because a
  /// scan/verification cap was reached, or because the usable limit was hit
  /// while more claim rows exist. Unvalidated rows are never returned.
  final bool truncated;

  bool get hasMore => nextCursor != null;

  static const empty = MemoryEngineClaimPage(items: [], nextCursor: null);
}

final class MemoryEngineExclusionTarget {
  const MemoryEngineExclusionTarget({
    required this.stream,
    required this.messageId,
  });

  final String stream;
  final String messageId;
}

final class MemoryEngineExclusionImpact {
  const MemoryEngineExclusionImpact({
    required this.factIds,
    required this.unresolvedTargets,
    required this.removesRuleCount,
  });

  final List<String> factIds;
  final List<MemoryEngineExclusionTarget> unresolvedTargets;

  /// Auto-confirmed correction rules affected by a source exclusion. R3 has
  /// no derived claims yet; the count is still reported explicitly.
  final int removesRuleCount;

  int get factCount => factIds.length;
  bool get isNoop => factIds.isEmpty && removesRuleCount == 0;
}

enum MemoryConsolidationOutcome {
  applied,
  unchanged,
  noMaterial,
  stale,
  failed,
  denied,
  cancelled,
}

/// Content-free progress for a full claim rebuild. Completed batches remain
/// durable so an interrupted rebuild can be resumed without redoing them.
final class ClaimRebuildProgress {
  const ClaimRebuildProgress({required this.completed, required this.total});

  final int completed;
  final int total;

  bool get inProgress => total > 0 && completed < total;

  static const empty = ClaimRebuildProgress(completed: 0, total: 0);
}

final class MemoryConsolidationFact {
  const MemoryConsolidationFact({
    required this.fact,
    required this.roots,
    required this.evidence,
  });

  final MemoryEngineFact fact;
  final int roots;
  final MemoryClaimEvidence evidence;
}

final class MemoryConsolidationInput {
  const MemoryConsolidationInput({
    required this.facts,
    required this.claims,
    required this.snapshot,
    required this.dirty,
    this.truncated = false,
  });

  final List<MemoryConsolidationFact> facts;
  final List<MemoryEngineClaim> claims;
  final String snapshot;
  final bool dirty;

  /// True when the bounded read could not cover every eligible fact or claim.
  /// A full rebuild must not treat a partial view as the complete memory set.
  final bool truncated;
}

final class ClaimRebuildState {
  const ClaimRebuildState({
    required this.snapshot,
    required this.totalBatches,
    required this.completed,
    required this.drafts,
  });

  final String snapshot;
  final int totalBatches;
  final List<int> completed;
  final List<MemoryClaimDraft> drafts;
}

enum MemoryEngineControlStatus { applied, conflict, denied, notFound }

final class MemoryEngineControlResult {
  const MemoryEngineControlResult(
    this.status, {
    this.revision,
    this.affected = 0,
    this.impact,
  });

  final MemoryEngineControlStatus status;
  final int? revision;
  final int affected;
  final MemoryEngineExclusionImpact? impact;
}

enum MemoryWriterActivity { idle, waiting, running, blocked }

/// Bounded, content-free view of the isolated writer's durable tasks for one
/// assistant. Used by the status UI; never includes prompts or responses.
final class MemoryWriterProgress {
  const MemoryWriterProgress({
    required this.activity,
    required this.queued,
    required this.running,
    required this.blocked,
    this.lastCompletedAt,
    this.legacyFrozen = false,
    this.legacyFreezeReason = '',
  });

  final MemoryWriterActivity activity;
  final int queued;
  final int running;
  final int blocked;
  final DateTime? lastCompletedAt;

  /// True while the §12 legacy progress freeze blocks automatic learning for
  /// this assistant. Existing legacy progress has no safe mapping to v2
  /// source cursors, so the UI must ask the user before any future-only
  /// start; nothing in this view changes that state. A malformed freeze
  /// marker also reports true (fail closed).
  final bool legacyFrozen;

  /// Stable reason code when [legacyFrozen] is true (`legacy_progress`,
  /// `legacy_auto_memory`, `legacy_state_unreadable`,
  /// `invalid_legacy_marker`); empty otherwise. Never user-facing text.
  final String legacyFreezeReason;

  static const empty = MemoryWriterProgress(
    activity: MemoryWriterActivity.idle,
    queued: 0,
    running: 0,
    blocked: 0,
    legacyFrozen: false,
    legacyFreezeReason: '',
  );
}

/// Durable journal entry for one cross-store fact correction. The target fact
/// is parked as `pending` (never recalled) until the manual replacement is
/// durably saved and the correction commits; a crash is resumed by idempotent
/// operation id instead of leaving both old and new truths active.
final class MemoryPendingFactCorrection {
  const MemoryPendingFactCorrection({
    required this.operationId,
    required this.assistantId,
    required this.factId,
    required this.expectedRevision,
    required this.replacement,
    required this.replacementScope,
    required this.replacementAssistantId,
    required this.at,
    required this.isInstruction,
    this.reviewId,
  });

  final String operationId;
  final String assistantId;
  final String factId;
  final int expectedRevision;
  final String replacement;
  final MemoryScope replacementScope;
  final String? replacementAssistantId;
  final DateTime at;
  final bool isInstruction;
  final String? reviewId;
}

/// One unverified candidate kept for user review. It is never injected as
/// memory and never counts as evidence until the user resolves it.
final class MemoryReviewItem {
  const MemoryReviewItem({
    required this.id,
    required this.assistantId,
    required this.kind,
    required this.statement,
    required this.reason,
    required this.at,
    this.replaces,
    this.targetFactId,
    this.targetRevision,
    this.targetClaimId,
    this.targetClaimRevision,
  });

  final String id;
  final String assistantId;
  final String kind;
  final String statement;
  final String? replaces;
  final String reason;
  final DateTime at;

  /// When a conflict review was produced from a specific saved fact, this
  /// identifies the exact row and expected revision so adopting the review
  /// can retire it with compare-and-set semantics. Non-conflict reviews leave
  /// both fields null.
  final String? targetFactId;
  final int? targetRevision;

  /// Exact saved (or just-built) automatic claim a conflict review
  /// contradicted, with its expected revision. Adoption archives it instead
  /// of a fact; conflict reviews target either a fact or a claim.
  final String? targetClaimId;
  final int? targetClaimRevision;
}

/// One still-accessible source excerpt for the "View sources" dialog. It is
/// read fresh on demand; titles and excerpts are never served from a cached
/// memory snapshot.
final class MemoryEngineSourceSnippet {
  const MemoryEngineSourceSnippet({
    required this.title,
    required this.text,
    this.at,
  });

  final String title;
  final String text;
  final DateTime? at;
}
