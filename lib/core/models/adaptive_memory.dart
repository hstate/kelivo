import 'memory_entry.dart';
import 'memory_metadata.dart';

bool isMemoryScopeKey(String value) =>
    value == 'global' ||
    (value.startsWith('assistant:') && value.length > 'assistant:'.length);

class KnowledgeClaim {
  const KnowledgeClaim({
    required this.id,
    required this.section,
    required this.text,
    required this.evidenceKind,
    required this.sourceRevisions,
  });

  static const activeContextSection = 'active_contexts';
  static const sections = {
    activeContextSection,
    'background',
    'expertise',
    'preferences',
    'working_style',
    'communication',
    'interests_goals',
  };
  final String id;
  final String section;
  final String text;
  final MemoryEvidenceKind evidenceKind;
  final Map<String, int> sourceRevisions;

  Map<String, dynamic> toJson() => {
    'id': id,
    'section': section,
    'text': text,
    'evidenceKind': evidenceKind.name,
    'sourceRevisions': sourceRevisions,
  };

  factory KnowledgeClaim.fromJson(Map<String, dynamic> json) {
    final kind = MemoryEvidenceKind.values.byName(
      json['evidenceKind'] as String,
    );
    final sources = (json['sourceRevisions'] as Map).cast<String, int>();
    final section = json['section'] as String;
    final text = json['text'] as String;
    if (!sections.contains(section) ||
        text.trim().isEmpty ||
        sources.isEmpty ||
        sources.values.any((value) => value < 1) ||
        (kind != MemoryEvidenceKind.explicit &&
            kind != MemoryEvidenceKind.observed)) {
      throw const FormatException('knowledge_claim');
    }
    return KnowledgeClaim(
      id: json['id'] as String,
      section: section,
      text: text,
      evidenceKind: kind,
      sourceRevisions: sources,
    );
  }
}

class UserKnowledgeSnapshot {
  const UserKnowledgeSnapshot({
    required this.scopeKey,
    required this.revision,
    required this.sourceRevision,
    required this.generatedAt,
    required this.claims,
    this.isStale = false,
    this.processedRevisions = const {},
  });
  static const schemaVersion = 1;
  final String scopeKey;
  final int revision;
  final int sourceRevision;
  final DateTime generatedAt;
  final List<KnowledgeClaim> claims;
  final bool isStale;

  /// All input facts, including those that yielded no claim. This is not
  /// evidence for a claim; it only tracks unprocessed changes.
  final Map<String, int> processedRevisions;

  Map<String, dynamic> toJson() => {
    'id': scopeKey,
    'scopeKey': scopeKey,
    'schemaVersion': schemaVersion,
    'revision': revision,
    'sourceRevision': sourceRevision,
    'generatedAt': generatedAt.microsecondsSinceEpoch,
    'isStale': isStale,
    'processedRevisions': processedRevisions,
    'claims': [for (final claim in claims) claim.toJson()],
  };
  factory UserKnowledgeSnapshot.fromJson(Map<String, dynamic> json) {
    if (json['schemaVersion'] != schemaVersion ||
        !isMemoryScopeKey(json['scopeKey'] as String)) {
      throw const FormatException('knowledge_version_scope');
    }
    return UserKnowledgeSnapshot(
      scopeKey: json['scopeKey'] as String,
      revision: json['revision'] as int,
      sourceRevision: json['sourceRevision'] as int,
      generatedAt: DateTime.fromMicrosecondsSinceEpoch(
        json['generatedAt'] as int,
        isUtc: true,
      ),
      isStale: json['isStale'] as bool? ?? false,
      processedRevisions: (json['processedRevisions'] as Map? ?? const {})
          .cast<String, int>(),
      claims: [
        for (final raw in json['claims'] as List)
          KnowledgeClaim.fromJson((raw as Map).cast<String, dynamic>()),
      ],
    );
  }
}

class RecentActivity {
  const RecentActivity({
    required this.conversationId,
    required this.assistantId,
    required this.scopeKey,
    required this.topic,
    required this.updatedAt,
    required this.sourceRevision,
    this.currentTask,
    this.decisions = const [],
    this.openQuestions = const [],
    this.latestUserMessageIds = const [],
    this.summarizedRevision,
    this.sourceEvidence = const [],
    this.excluded = false,
  });
  final String conversationId;
  final String assistantId;
  final String scopeKey;
  final String topic;
  final String? currentTask;
  final List<String> decisions;
  final List<String> openQuestions;
  final List<String> latestUserMessageIds;
  final DateTime updatedAt;
  final int sourceRevision;
  final int? summarizedRevision;
  final List<MemoryEvidence> sourceEvidence;
  // Exclusion retains only references, never a deleted activity's text.
  final bool excluded;

  Map<String, dynamic> toJson() => {
    'id': conversationId,
    'assistantId': assistantId,
    'scopeKey': scopeKey,
    'topic': excluded ? '' : topic,
    'currentTask': excluded ? null : currentTask,
    'decisions': excluded ? <String>[] : decisions,
    'openQuestions': excluded ? <String>[] : openQuestions,
    'latestUserMessageIds': excluded ? <String>[] : latestUserMessageIds,
    'updatedAt': updatedAt.microsecondsSinceEpoch,
    'sourceRevision': sourceRevision,
    'summarizedRevision': summarizedRevision,
    'sourceEvidence': excluded
        ? <Map<String, dynamic>>[]
        : [for (final evidence in sourceEvidence) evidence.toJson()],
    'excluded': excluded,
  };
  factory RecentActivity.fromJson(Map<String, dynamic> json) {
    if (!isMemoryScopeKey(json['scopeKey'] as String)) {
      throw const FormatException('activity_scope');
    }
    return RecentActivity(
      conversationId: json['id'] as String,
      assistantId: json['assistantId'] as String,
      scopeKey: json['scopeKey'] as String,
      topic: json['topic'] as String,
      currentTask: json['currentTask'] as String?,
      decisions: (json['decisions'] as List).cast<String>(),
      openQuestions: (json['openQuestions'] as List).cast<String>(),
      latestUserMessageIds: (json['latestUserMessageIds'] as List)
          .cast<String>(),
      updatedAt: DateTime.fromMicrosecondsSinceEpoch(
        json['updatedAt'] as int,
        isUtc: true,
      ),
      sourceRevision: json['sourceRevision'] as int,
      summarizedRevision: json['summarizedRevision'] as int?,
      sourceEvidence: [
        for (final raw in json['sourceEvidence'] as List? ?? const [])
          MemoryEvidence.fromJson((raw as Map).cast<String, dynamic>()),
      ],
      excluded: json['excluded'] as bool? ?? false,
    );
  }
}

enum MemoryJobType { extract, consolidate, rebuild, reconcile }

enum MemoryJobState { pending, running, retryWait, completed, blocked }

class MemoryJob {
  const MemoryJob({
    required this.id,
    required this.type,
    required this.scopeKey,
    required this.sourceRevision,
    required this.createdAt,
    required this.updatedAt,
    this.conversationId,
    this.startWatermark,
    this.endWatermark,
    this.state = MemoryJobState.pending,
    this.retryCount = 0,
    this.nextAttemptAt,
    this.lastErrorCode,
    this.userInitiated = false,
    this.checkpoint,
    this.runId,
  });

  static const backoff = [
    Duration(seconds: 30),
    Duration(minutes: 2),
    Duration(minutes: 10),
    Duration(hours: 1),
  ];
  final String id;
  final MemoryJobType type;
  final String scopeKey;
  final String? conversationId;
  final int? startWatermark;
  final int? endWatermark;
  final int sourceRevision;
  final MemoryJobState state;
  final int retryCount;
  final DateTime createdAt;
  final DateTime updatedAt;
  final DateTime? nextAttemptAt;
  // A bounded code only; never store a raw request, response or credential.
  final String? lastErrorCode;
  final bool userInitiated;

  /// Identifies one execution, not the durable logical task.
  final String? runId;

  /// Derived candidates and progress only; never raw model requests/responses.
  final Map<String, dynamic>? checkpoint;

  MemoryJob transition(
    MemoryJobState next,
    DateTime now, {
    int? retryCount,
    DateTime? nextAttemptAt,
    String? errorCode,
    String? runId,
    bool discardProgress = false,
  }) => MemoryJob(
    id: id,
    type: type,
    scopeKey: scopeKey,
    sourceRevision: sourceRevision,
    conversationId: conversationId,
    startWatermark: startWatermark,
    endWatermark: endWatermark,
    state: next,
    retryCount: retryCount ?? this.retryCount,
    createdAt: createdAt,
    updatedAt: now,
    nextAttemptAt: nextAttemptAt,
    lastErrorCode: errorCode,
    userInitiated: userInitiated,
    runId: discardProgress ? null : runId ?? this.runId,
    checkpoint:
        discardProgress ||
            next == MemoryJobState.completed ||
            errorCode == 'source_excluded'
        ? null
        : checkpoint,
  );

  MemoryJob withCheckpoint(Map<String, dynamic> progress, DateTime now) =>
      MemoryJob(
        id: id,
        type: type,
        scopeKey: scopeKey,
        sourceRevision: sourceRevision,
        conversationId: conversationId,
        startWatermark: startWatermark,
        endWatermark: endWatermark,
        state: state,
        retryCount: retryCount,
        createdAt: createdAt,
        updatedAt: now,
        nextAttemptAt: nextAttemptAt,
        lastErrorCode: lastErrorCode,
        userInitiated: userInitiated,
        runId: runId,
        checkpoint: progress,
      );

  MemoryJob failed(DateTime now, String code, {Duration? retryAfter}) {
    if (retryCount >= backoff.length) {
      return transition(MemoryJobState.blocked, now, errorCode: code);
    }
    final delay = retryAfter != null && retryAfter > backoff[retryCount]
        ? retryAfter
        : backoff[retryCount];
    return transition(
      MemoryJobState.retryWait,
      now,
      retryCount: retryCount + 1,
      nextAttemptAt: now.add(delay),
      errorCode: code,
    );
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'jobType': type.name,
    'scopeKey': scopeKey,
    'conversationId': conversationId,
    'startWatermark': startWatermark,
    'endWatermark': endWatermark,
    'sourceRevision': sourceRevision,
    'state': state.name,
    'retryCount': retryCount,
    'createdAt': createdAt.microsecondsSinceEpoch,
    'updatedAt': updatedAt.microsecondsSinceEpoch,
    'nextAttemptAt': nextAttemptAt?.microsecondsSinceEpoch,
    'lastErrorCode': lastErrorCode,
    'userInitiated': userInitiated,
    if (runId != null) 'runId': runId,
    if (checkpoint != null) 'checkpoint': checkpoint,
  };
  factory MemoryJob.fromJson(Map<String, dynamic> json) {
    if (!isMemoryScopeKey(json['scopeKey'] as String)) {
      throw const FormatException('memory_job_scope');
    }
    final retries = json['retryCount'];
    final errorCode = json['lastErrorCode'];
    if (retries is! int ||
        retries < 0 ||
        retries > backoff.length ||
        json['id'] is! String ||
        (json['id'] as String).trim().isEmpty ||
        (errorCode != null &&
            (errorCode is! String ||
                !RegExp(r'^[a-z0-9_]{1,80}$').hasMatch(errorCode)))) {
      throw const FormatException('memory_job_state');
    }
    DateTime date(String key) =>
        DateTime.fromMicrosecondsSinceEpoch(json[key] as int, isUtc: true);
    return MemoryJob(
      id: json['id'] as String,
      type: MemoryJobType.values.byName(json['jobType'] as String),
      scopeKey: json['scopeKey'] as String,
      conversationId: json['conversationId'] as String?,
      startWatermark: json['startWatermark'] as int?,
      endWatermark: json['endWatermark'] as int?,
      sourceRevision: json['sourceRevision'] as int,
      state: MemoryJobState.values.byName(json['state'] as String),
      retryCount: json['retryCount'] as int,
      createdAt: date('createdAt'),
      updatedAt: date('updatedAt'),
      nextAttemptAt: json['nextAttemptAt'] == null
          ? null
          : date('nextAttemptAt'),
      lastErrorCode: json['lastErrorCode'] as String?,
      userInitiated: json['userInitiated'] as bool? ?? false,
      runId: json['runId'] as String?,
      checkpoint: (json['checkpoint'] as Map?)?.cast<String, dynamic>(),
    );
  }
}

/// A source exclusion contains identifiers only, never forgotten source text.
/// It blocks automatic reuse of these exact user-message revisions. It cannot
/// promise semantic erasure from every other still-accessible historical chat.
class MemoryForgetPolicy {
  const MemoryForgetPolicy({
    required this.id,
    required this.scopeKey,
    required this.messageIds,
    required this.effectiveAt,
  });
  final String id;
  final String scopeKey;
  final List<String> messageIds;
  final DateTime effectiveAt;

  /// Excludes by source identity: forgetting the original also forgets every
  /// branch copy of it, because the copy is the same message.
  bool excludes(MemoryEvidence evidence) =>
      evidence.scopeKey == scopeKey &&
      (messageIds.contains(evidence.messageId) ||
          (evidence.originMessageId != null &&
              messageIds.contains(evidence.originMessageId)));

  Map<String, dynamic> toJson() => {
    'id': id,
    'scopeKey': scopeKey,
    'messageIds': messageIds,
    'effectiveAt': effectiveAt.microsecondsSinceEpoch,
  };
  factory MemoryForgetPolicy.fromJson(Map<String, dynamic> json) {
    final scope = json['scopeKey'] as String;
    final ids = (json['messageIds'] as List).cast<String>();
    if (!isMemoryScopeKey(scope) || ids.any((id) => id.isEmpty)) {
      throw const FormatException('memory_forget_scope_source');
    }
    return MemoryForgetPolicy(
      id: json['id'] as String,
      scopeKey: scope,
      messageIds: ids,
      effectiveAt: DateTime.fromMicrosecondsSinceEpoch(
        json['effectiveAt'] as int,
        isUtc: true,
      ),
    );
  }
}

/// A model-proposed forget request awaiting the user's decision. It is only a
/// candidate: nothing is deleted or excluded until the user confirms it, and
/// it can never name a fact the model did not already have in front of it.
class MemoryForgetIntent {
  const MemoryForgetIntent({
    required this.id,
    required this.scopeKey,
    required this.assistantId,
    required this.conversationId,
    required this.content,
    required this.targetMemoryIds,
    required this.evidence,
    required this.createdAt,
  });

  final String id;
  final String scopeKey;
  final String assistantId;
  final String conversationId;

  /// What the user asked to forget, in the model's words. It is removed
  /// together with the request once the user confirms or dismisses it.
  final String content;
  final List<String> targetMemoryIds;
  final List<MemoryEvidence> evidence;
  final DateTime createdAt;

  Map<String, dynamic> toJson() => {
    'id': id,
    'scopeKey': scopeKey,
    'assistantId': assistantId,
    'conversationId': conversationId,
    'content': content,
    'targetMemoryIds': targetMemoryIds,
    'evidence': [for (final source in evidence) source.toJson()],
    'createdAt': createdAt.microsecondsSinceEpoch,
  };

  factory MemoryForgetIntent.fromJson(Map<String, dynamic> json) {
    final id = json['id'];
    final scopeKey = json['scopeKey'];
    final assistantId = json['assistantId'];
    final conversationId = json['conversationId'];
    final content = json['content'];
    final targets = json['targetMemoryIds'];
    final evidence = json['evidence'];
    final createdAt = json['createdAt'];
    if (id is! String ||
        id.isEmpty ||
        scopeKey is! String ||
        !isMemoryScopeKey(scopeKey) ||
        assistantId is! String ||
        assistantId.isEmpty ||
        conversationId is! String ||
        conversationId.isEmpty ||
        content is! String ||
        content.trim().isEmpty ||
        content.length > 500 ||
        targets is! List ||
        targets.isEmpty ||
        targets.length > 20 ||
        targets.any((value) => value is! String || value.isEmpty) ||
        evidence is! List ||
        evidence.isEmpty ||
        evidence.length > 20 ||
        evidence.any((value) => value is! Map) ||
        createdAt is! int) {
      throw const FormatException('memory_forget_intent');
    }
    return MemoryForgetIntent(
      id: id,
      scopeKey: scopeKey,
      assistantId: assistantId,
      conversationId: conversationId,
      content: content,
      targetMemoryIds: List.unmodifiable(targets.cast<String>().toSet()),
      evidence: List.unmodifiable([
        for (final source in evidence)
          MemoryEvidence.fromJson((source as Map).cast<String, dynamic>()),
      ]),
      createdAt: DateTime.fromMicrosecondsSinceEpoch(createdAt, isUtc: true),
    );
  }
}

/// A candidate fact whose relation to existing memory could not be decided.
/// It is not a fact: it is never injected, searched, counted or consolidated.
/// It is only kept so that a later window can decide it again (§9.4).
class MemoryPendingFact {
  const MemoryPendingFact({
    required this.id,
    required this.scopeKey,
    required this.assistantId,
    required this.conversationId,
    required this.content,
    required this.type,
    required this.evidenceKind,
    required this.evidence,
    required this.sourceRevision,
    required this.attempts,
    required this.reason,
    required this.createdAt,
    required this.lastAttemptAt,
    this.validUntil,
  });

  /// After this many undecided attempts the fact is parked: it is kept, but
  /// no longer sent to the model, so one undecidable item cannot cost a call
  /// in every later window.
  static const maxAttempts = 3;

  /// Bounded codes only; never a raw request, response or user text.
  static const reasons = {
    'judge_failed',
    'uncertain',
    'protected_target',
    'guard_rejected',
  };

  final String id;
  final String scopeKey;
  final String assistantId;
  final String conversationId;
  final String content;
  final MemoryType type;
  final MemoryEvidenceKind evidenceKind;
  final List<MemoryEvidence> evidence;
  final int sourceRevision;
  final int attempts;
  final String reason;
  final DateTime createdAt;
  final DateTime lastAttemptAt;
  final DateTime? validUntil;

  bool get parked => attempts >= maxAttempts;
  bool expiredAt(DateTime now) =>
      validUntil != null && !validUntil!.isAfter(now);

  MemoryPendingFact attempted(DateTime now, String nextReason) =>
      _withAttempt(now, attempts + 1, nextReason);

  /// Explicit user action only; reading tasks must not reset the call limit.
  MemoryPendingFact retry(DateTime now) => _withAttempt(now, 0, reason);

  MemoryPendingFact _withAttempt(DateTime now, int count, String nextReason) =>
      MemoryPendingFact(
        id: id,
        scopeKey: scopeKey,
        assistantId: assistantId,
        conversationId: conversationId,
        content: content,
        type: type,
        evidenceKind: evidenceKind,
        evidence: evidence,
        sourceRevision: sourceRevision,
        attempts: count.clamp(0, maxAttempts).toInt(),
        reason: nextReason,
        createdAt: createdAt,
        lastAttemptAt: now,
        validUntil: validUntil,
      );

  Map<String, dynamic> toJson() => {
    'id': id,
    'scopeKey': scopeKey,
    'assistantId': assistantId,
    'conversationId': conversationId,
    'content': content,
    'type': type.name,
    'evidenceKind': evidenceKind.name,
    'evidence': [for (final source in evidence) source.toJson()],
    'sourceRevision': sourceRevision,
    'attempts': attempts,
    'reason': reason,
    'createdAt': createdAt.microsecondsSinceEpoch,
    'lastAttemptAt': lastAttemptAt.microsecondsSinceEpoch,
    'validUntil': validUntil?.microsecondsSinceEpoch,
  };

  factory MemoryPendingFact.fromJson(Map<String, dynamic> json) {
    final id = json['id'];
    final scopeKey = json['scopeKey'];
    final assistantId = json['assistantId'];
    final conversationId = json['conversationId'];
    final content = json['content'];
    final type = json['type'];
    final evidenceKind = json['evidenceKind'];
    final evidence = json['evidence'];
    final sourceRevision = json['sourceRevision'];
    final attempts = json['attempts'];
    final reason = json['reason'];
    final createdAt = json['createdAt'];
    final lastAttemptAt = json['lastAttemptAt'];
    final validUntil = json['validUntil'];
    if (id is! String ||
        id.isEmpty ||
        scopeKey is! String ||
        !isMemoryScopeKey(scopeKey) ||
        assistantId is! String ||
        assistantId.isEmpty ||
        conversationId is! String ||
        conversationId.isEmpty ||
        content is! String ||
        content.trim().isEmpty ||
        content.length > 1000 ||
        MemoryType.values.where((value) => value.name == type).isEmpty ||
        (evidenceKind != MemoryEvidenceKind.explicit.name &&
            evidenceKind != MemoryEvidenceKind.observed.name) ||
        evidence is! List ||
        evidence.isEmpty ||
        evidence.length > 20 ||
        evidence.any((value) => value is! Map) ||
        sourceRevision is! int ||
        sourceRevision < 0 ||
        attempts is! int ||
        attempts < 0 ||
        attempts > maxAttempts ||
        reason is! String ||
        !reasons.contains(reason) ||
        createdAt is! int ||
        lastAttemptAt is! int ||
        (validUntil != null && validUntil is! int)) {
      throw const FormatException('memory_pending_fact');
    }
    final sources = [
      for (final source in evidence)
        MemoryEvidence.fromJson((source as Map).cast<String, dynamic>()),
    ];
    if (sources.any((source) => source.scopeKey != scopeKey)) {
      throw const FormatException('memory_pending_fact');
    }
    return MemoryPendingFact(
      id: id,
      scopeKey: scopeKey,
      assistantId: assistantId,
      conversationId: conversationId,
      content: content,
      type: MemoryType.values.byName(type as String),
      evidenceKind: MemoryEvidenceKind.values.byName(evidenceKind as String),
      evidence: List.unmodifiable(sources),
      sourceRevision: sourceRevision,
      attempts: attempts,
      reason: reason,
      createdAt: DateTime.fromMicrosecondsSinceEpoch(createdAt, isUtc: true),
      lastAttemptAt: DateTime.fromMicrosecondsSinceEpoch(
        lastAttemptAt,
        isUtc: true,
      ),
      validUntil: validUntil == null
          ? null
          : DateTime.fromMicrosecondsSinceEpoch(validUntil as int, isUtc: true),
    );
  }
}
