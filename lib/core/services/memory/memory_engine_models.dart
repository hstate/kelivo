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
    this.updatedAt,
  });

  final String id;
  final String assistantId;
  final String kind;
  final String text;
  final List<MemoryEngineSourceRef> refs;
  final MemoryEngineStatus status;
  final int revision;
  final DateTime? validUntil;

  /// Local write time when available; used only for bounded material ordering,
  /// never as evidence or authorization.
  final DateTime? updatedAt;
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
  partial,
  unchanged,
  noMaterial,
  stale,
  failed,
  denied,
  cancelled,
}

/// Result of one bounded memory-model call before any claim parsing. Keeping
/// finishReason lets the engine distinguish an empty/truncated provider reply
/// from a structurally invalid one without logging response content.
final class MemoryGeneratedText {
  const MemoryGeneratedText(this.text, {this.finishReason});

  final String text;
  final String? finishReason;
}

enum MemoryConsolidationStage {
  input,
  modelCall,
  parse,
  validate,
  write,
  commit,
  done,
}

/// Content-free diagnostic metadata for the latest consolidation run. It is
/// persisted for the management screen and never carries prompts, memory text,
/// raw model output, user messages or credentials.
final class MemoryConsolidationDiagnostic {
  const MemoryConsolidationDiagnostic({
    required this.rebuild,
    required this.stage,
    required this.errorCode,
    required this.at,
    this.batchIndex = 0,
    this.batchTotal = 0,
    this.candidateCount = 0,
    this.acceptedCount = 0,
    this.rejectedCount = 0,
    this.rejectReasons = const {},
    this.finishReason,
    this.emptyContent = false,
    this.truncated = false,
    this.elapsedMs = 0,
    this.oldClaimsPreserved = true,
    this.completedBatches,
    this.totalBatches,
  });

  final bool rebuild;
  final MemoryConsolidationStage stage;
  final String errorCode;
  final DateTime at;
  final int batchIndex;
  final int batchTotal;
  final int candidateCount;
  final int acceptedCount;
  final int rejectedCount;
  final Map<String, int> rejectReasons;
  final String? finishReason;
  final bool emptyContent;
  final bool truncated;
  final int elapsedMs;
  final bool oldClaimsPreserved;
  final int? completedBatches;
  final int? totalBatches;

  static final RegExp _codePattern = RegExp(r'^[a-z0-9_]{1,64}$');
  static final RegExp _reasonPattern = RegExp(r'^[a-z0-9_:-]{1,32}$');
  static final RegExp _reasonKey = RegExp(r'^[a-z0-9_]{1,40}$');

  Map<String, Object?> toJson() => {
    'v': 1,
    'rebuild': rebuild,
    'stage': stage.name,
    'errorCode': _codePattern.hasMatch(errorCode) ? errorCode : 'unknown',
    'at': at.toUtc().millisecondsSinceEpoch,
    'batchIndex': batchIndex < 0 ? 0 : batchIndex,
    'batchTotal': batchTotal < 0 ? 0 : batchTotal,
    'candidateCount': candidateCount < 0 ? 0 : candidateCount,
    'acceptedCount': acceptedCount < 0 ? 0 : acceptedCount,
    'rejectedCount': rejectedCount < 0 ? 0 : rejectedCount,
    'rejectReasons': {
      for (final entry in rejectReasons.entries)
        if (_reasonKey.hasMatch(entry.key) && entry.value > 0)
          entry.key: entry.value,
    },
    if (finishReason != null && _reasonPattern.hasMatch(finishReason!))
      'finishReason': finishReason,
    'emptyContent': emptyContent,
    'truncated': truncated,
    'elapsedMs': elapsedMs < 0 ? 0 : elapsedMs,
    'oldClaimsPreserved': oldClaimsPreserved,
    if (completedBatches != null) 'completedBatches': completedBatches,
    if (totalBatches != null) 'totalBatches': totalBatches,
  };

  static MemoryConsolidationDiagnostic? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final rebuild = raw['rebuild'];
    final stageRaw = raw['stage'];
    final errorCode = raw['errorCode'];
    final at = raw['at'];
    if (rebuild is! bool ||
        stageRaw is! String ||
        errorCode is! String ||
        at is! int) {
      return null;
    }
    MemoryConsolidationStage? stage;
    for (final item in MemoryConsolidationStage.values) {
      if (item.name == stageRaw) stage = item;
    }
    if (stage == null || !_codePattern.hasMatch(errorCode)) return null;
    int intOf(Object? value, [int fallback = 0]) =>
        value is int && value >= 0 ? value : fallback;
    final reasons = <String, int>{};
    final rawReasons = raw['rejectReasons'];
    if (rawReasons is Map) {
      for (final entry in rawReasons.entries) {
        final key = entry.key;
        final value = entry.value;
        if (key is String &&
            _reasonKey.hasMatch(key) &&
            value is int &&
            value > 0 &&
            reasons.length < 16) {
          reasons[key] = value;
        }
      }
    }
    final rawFinish = raw['finishReason'];
    final finish = rawFinish is String && _reasonPattern.hasMatch(rawFinish)
        ? rawFinish
        : null;
    return MemoryConsolidationDiagnostic(
      rebuild: rebuild,
      stage: stage,
      errorCode: errorCode,
      at: DateTime.fromMillisecondsSinceEpoch(at, isUtc: true),
      batchIndex: intOf(raw['batchIndex']),
      batchTotal: intOf(raw['batchTotal']),
      candidateCount: intOf(raw['candidateCount']),
      acceptedCount: intOf(raw['acceptedCount']),
      rejectedCount: intOf(raw['rejectedCount']),
      rejectReasons: Map.unmodifiable(reasons),
      finishReason: finish,
      emptyContent: raw['emptyContent'] == true,
      truncated: raw['truncated'] == true,
      elapsedMs: intOf(raw['elapsedMs']),
      oldClaimsPreserved: raw['oldClaimsPreserved'] != false,
      completedBatches: raw['completedBatches'] is int
          ? raw['completedBatches'] as int
          : null,
      totalBatches: raw['totalBatches'] is int
          ? raw['totalBatches'] as int
          : null,
    );
  }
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

  /// Batches whose draft row is present and structurally intact (including an
  /// explicit empty draft list). A corrupt/missing row never counts here.
  final List<int> completed;
  final List<MemoryClaimDraft> drafts;
}

/// Per-candidate validation outcome for one incremental or rebuild proposal.
/// [acceptedIndexes] index the submitted draft list; rejected candidates are
/// counted by safe reason name and never carry statement text.
final class MemoryClaimDraftCheck {
  const MemoryClaimDraftCheck({
    required this.acceptedIndexes,
    required this.rejectedReasons,
  });

  final List<int> acceptedIndexes;
  final Map<String, int> rejectedReasons;

  int get rejectedCount =>
      rejectedReasons.values.fold<int>(0, (sum, count) => sum + count);
  static const empty = MemoryClaimDraftCheck(
    acceptedIndexes: [],
    rejectedReasons: {},
  );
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
    this.lastOrganizedAt,
    this.lastOrganizedOutcome,
    this.legacyFrozen = false,
    this.legacyFreezeReason = '',
  });

  final MemoryWriterActivity activity;
  final int queued;
  final int running;
  final int blocked;
  final DateTime? lastCompletedAt;

  /// Last durable consolidation attempt/finish time and content-free outcome
  /// name. Null until a consolidation actually ran for this assistant.
  final DateTime? lastOrganizedAt;
  final String? lastOrganizedOutcome;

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

/// Content-free metadata about one actual memory selection. Stored locally for
/// the last-mile diagnostic view; contains no prompts, memory text, raw
/// responses, source ids or credentials.
final class MemorySelectionMeta {
  const MemorySelectionMeta({
    required this.at,
    required this.outcome,
    this.instructionCount = 0,
    this.factCount = 0,
    this.claimCount = 0,
    this.coreContextCount = 0,
    this.itemCount = 0,
    this.estimatedTokens = 0,
    this.usedRecentContinuity = false,
    this.usedCoreContext = false,
    this.clarified = false,
    this.permissionExcluded = false,
    this.budgetExcluded = false,
    this.truncated = false,
  });

  final DateTime at;

  /// selected, clarified, empty, denied, unavailable, zero_budget.
  final String outcome;
  final int instructionCount;
  final int factCount;
  final int claimCount;
  final int coreContextCount;
  final int itemCount;
  final int estimatedTokens;
  final bool usedRecentContinuity;
  final bool usedCoreContext;
  final bool clarified;
  final bool permissionExcluded;
  final bool budgetExcluded;
  final bool truncated;

  MemorySelectionMeta withAt(DateTime value) => MemorySelectionMeta(
    at: value,
    outcome: outcome,
    instructionCount: instructionCount,
    factCount: factCount,
    claimCount: claimCount,
    coreContextCount: coreContextCount,
    itemCount: itemCount,
    estimatedTokens: estimatedTokens,
    usedRecentContinuity: usedRecentContinuity,
    usedCoreContext: usedCoreContext,
    clarified: clarified,
    permissionExcluded: permissionExcluded,
    budgetExcluded: budgetExcluded,
    truncated: truncated,
  );

  Map<String, Object?> toJson() => {
    'v': 1,
    'at': at.toUtc().millisecondsSinceEpoch,
    'outcome': outcome,
    'instructionCount': instructionCount,
    'factCount': factCount,
    'claimCount': claimCount,
    'coreContextCount': coreContextCount,
    'itemCount': itemCount,
    'estimatedTokens': estimatedTokens,
    'usedRecentContinuity': usedRecentContinuity,
    'usedCoreContext': usedCoreContext,
    'clarified': clarified,
    'permissionExcluded': permissionExcluded,
    'budgetExcluded': budgetExcluded,
    'truncated': truncated,
  };

  static MemorySelectionMeta? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final at = raw['at'];
    final outcome = raw['outcome'];
    if (at is! int || outcome is! String) return null;
    int intOf(String key) {
      final value = raw[key];
      return value is int && value >= 0 ? value : 0;
    }

    return MemorySelectionMeta(
      at: DateTime.fromMillisecondsSinceEpoch(at, isUtc: true),
      outcome: outcome.length <= 32 ? outcome : 'unknown',
      instructionCount: intOf('instructionCount'),
      factCount: intOf('factCount'),
      claimCount: intOf('claimCount'),
      coreContextCount: intOf('coreContextCount'),
      itemCount: intOf('itemCount'),
      estimatedTokens: intOf('estimatedTokens'),
      usedRecentContinuity: raw['usedRecentContinuity'] == true,
      usedCoreContext: raw['usedCoreContext'] == true,
      clarified: raw['clarified'] == true,
      permissionExcluded: raw['permissionExcluded'] == true,
      budgetExcluded: raw['budgetExcluded'] == true,
      truncated: raw['truncated'] == true,
    );
  }
}
