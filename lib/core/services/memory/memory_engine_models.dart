import 'memory_cognition.dart';
import 'memory_engine_policy.dart';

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
  });

  final List<MemoryConsolidationFact> facts;
  final List<MemoryEngineClaim> claims;
  final String snapshot;
  final bool dirty;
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
