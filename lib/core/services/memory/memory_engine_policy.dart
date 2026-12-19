/// R3 policy vocabulary. Kept free of Flutter, providers and storage details.
enum MemoryEnginePurpose {
  recall,
  preview,
  toolRead,
  toolWrite,
  toolSearch,
  historySearch,
  compression,
  maintenance,
  writer,
  cache,
}

enum MemoryEngineScope { global, assistant }

enum MemoryEngineStatus {
  active,
  deleted,
  corrected,
  forgotten,
  pending,
  legacy,
}

enum MemoryEngineSourceState { valid, missing, changed, excluded, unknown }

enum MemoryAccessKind { allow, deny, unknown }

final class MemoryAccessDecision {
  const MemoryAccessDecision._(this.kind, this.reason);

  const MemoryAccessDecision.allow() : this._(MemoryAccessKind.allow, 'ok');

  const MemoryAccessDecision.deny(String reason)
    : this._(MemoryAccessKind.deny, reason);

  const MemoryAccessDecision.unknown(String reason)
    : this._(MemoryAccessKind.unknown, reason);

  final MemoryAccessKind kind;
  final String reason;

  bool get allowed => kind == MemoryAccessKind.allow;

  /// Unknown is never a weaker allow. Only an explicit allow reaches a model.
  bool get usable => allowed;

  @override
  String toString() => '${kind.name}:$reason';
}

final class MemoryEnginePermissions {
  const MemoryEnginePermissions({
    required this.assistantId,
    this.memoryEnabled = false,
    this.autoLearnEnabled = false,
    this.profileEnabled = false,
    this.historyEnabled = false,
    this.summaryEnabled = false,
    this.globalReadEnabled = false,
    this.globalWriteEnabled = false,
    this.temporary = false,
  });

  final String assistantId;
  final bool memoryEnabled;
  final bool autoLearnEnabled;
  final bool profileEnabled;
  final bool historyEnabled;
  final bool summaryEnabled;
  final bool globalReadEnabled;
  final bool globalWriteEnabled;
  final bool temporary;
}

final class MemoryAccessRequest {
  const MemoryAccessRequest({
    required this.permissions,
    required this.purpose,
    required this.scope,
    required this.targetAssistantId,
    required this.status,
    required this.sourceState,
    required this.now,
    this.validUntil,
    this.evidenceKnown = true,
    this.profileDerived = false,
  });

  final MemoryEnginePermissions permissions;
  final MemoryEnginePurpose purpose;
  final MemoryEngineScope scope;
  final String? targetAssistantId;
  final MemoryEngineStatus status;
  final MemoryEngineSourceState sourceState;
  final DateTime now;
  final DateTime? validUntil;
  final bool evidenceKnown;
  final bool profileDerived;
}

/// §5 order: temporary/owner -> purpose -> scope -> state/expiry -> source ->
/// evidence. Relevance and budget are evaluated by the caller after this gate.
final class MemoryEnginePolicy {
  const MemoryEnginePolicy();

  MemoryAccessDecision evaluate(MemoryAccessRequest request) {
    final p = request.permissions;
    if (p.temporary) {
      return const MemoryAccessDecision.deny('temporary');
    }
    if (p.assistantId.isEmpty) {
      return const MemoryAccessDecision.deny('owner_missing');
    }
    if (request.targetAssistantId != null &&
        request.targetAssistantId != p.assistantId) {
      return const MemoryAccessDecision.deny('owner_mismatch');
    }
    // Independent switches: history search, summary and profile are not
    // silently disabled/enabled by the long-term memory flag. Host adapters
    // may still apply their own stricter legacy relationship.
    if (request.purpose == MemoryEnginePurpose.historySearch) {
      if (!p.historyEnabled) {
        return const MemoryAccessDecision.deny('history_disabled');
      }
    } else if (request.purpose == MemoryEnginePurpose.compression) {
      if (!p.summaryEnabled) {
        return const MemoryAccessDecision.deny('summary_disabled');
      }
    } else if (request.profileDerived) {
      if (!p.profileEnabled) {
        return const MemoryAccessDecision.deny('profile_disabled');
      }
    } else {
      if (!p.memoryEnabled) {
        return const MemoryAccessDecision.deny('memory_disabled');
      }
      switch (request.purpose) {
        case MemoryEnginePurpose.writer:
        case MemoryEnginePurpose.maintenance:
          if (!p.autoLearnEnabled) {
            return const MemoryAccessDecision.deny('auto_learning_disabled');
          }
        case MemoryEnginePurpose.recall:
        case MemoryEnginePurpose.preview:
        case MemoryEnginePurpose.toolRead:
        case MemoryEnginePurpose.toolWrite:
        case MemoryEnginePurpose.toolSearch:
        case MemoryEnginePurpose.cache:
          break;
        case MemoryEnginePurpose.historySearch:
        case MemoryEnginePurpose.compression:
          break;
      }
    }
    if (request.scope == MemoryEngineScope.global) {
      if (!p.globalReadEnabled) {
        return const MemoryAccessDecision.deny('global_read_denied');
      }
      if (_isWritePurpose(request.purpose) && !p.globalWriteEnabled) {
        return const MemoryAccessDecision.deny('global_write_denied');
      }
    } else if (request.targetAssistantId == null ||
        request.targetAssistantId != p.assistantId) {
      return const MemoryAccessDecision.deny('assistant_scope_denied');
    }
    switch (request.status) {
      case MemoryEngineStatus.active:
        break;
      case MemoryEngineStatus.deleted:
        return const MemoryAccessDecision.deny('status_deleted');
      case MemoryEngineStatus.corrected:
        return const MemoryAccessDecision.deny('status_corrected');
      case MemoryEngineStatus.forgotten:
        return const MemoryAccessDecision.deny('status_forgotten');
      case MemoryEngineStatus.pending:
        return const MemoryAccessDecision.deny('status_pending');
      case MemoryEngineStatus.legacy:
        return const MemoryAccessDecision.deny('status_legacy');
    }
    final until = request.validUntil;
    if (until != null && !until.isAfter(request.now)) {
      return const MemoryAccessDecision.deny('expired');
    }
    switch (request.sourceState) {
      case MemoryEngineSourceState.valid:
        break;
      case MemoryEngineSourceState.missing:
        return const MemoryAccessDecision.deny('source_missing');
      case MemoryEngineSourceState.changed:
        return const MemoryAccessDecision.deny('source_changed');
      case MemoryEngineSourceState.excluded:
        return const MemoryAccessDecision.deny('source_excluded');
      case MemoryEngineSourceState.unknown:
        return const MemoryAccessDecision.unknown('source_unknown');
    }
    if (!request.evidenceKnown) {
      return const MemoryAccessDecision.unknown('evidence_unknown');
    }
    return const MemoryAccessDecision.allow();
  }

  static bool _isWritePurpose(MemoryEnginePurpose purpose) {
    switch (purpose) {
      case MemoryEnginePurpose.toolWrite:
      case MemoryEnginePurpose.writer:
      case MemoryEnginePurpose.maintenance:
        return true;
      case MemoryEnginePurpose.recall:
      case MemoryEnginePurpose.preview:
      case MemoryEnginePurpose.toolRead:
      case MemoryEnginePurpose.toolSearch:
      case MemoryEnginePurpose.historySearch:
      case MemoryEnginePurpose.compression:
      case MemoryEnginePurpose.cache:
        return false;
    }
  }
}
