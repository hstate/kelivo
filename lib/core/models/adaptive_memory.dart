import 'memory_entry.dart';

/// Fixed sections for synthesized [UserKnowledgeSnapshot] cognition.
enum KnowledgeSectionKey {
  background('background'),
  expertise('expertise'),
  workingStyle('working_style'),
  communication('communication'),
  preferences('preferences'),
  interestsGoals('interests_goals');

  const KnowledgeSectionKey(this.wireName);
  final String wireName;

  static KnowledgeSectionKey? tryFromWireName(String raw) {
    for (final key in values) {
      if (key.wireName == raw) return key;
    }
    return null;
  }
}

enum KnowledgeEvidenceKind {
  explicit,
  observed;

  static KnowledgeEvidenceKind fromString(String? raw) =>
      raw == 'explicit' ? explicit : observed;
}

enum ActiveContextStatus {
  active,
  dormant,
  completed;

  static ActiveContextStatus fromString(String? raw) => switch (raw) {
    'dormant' => dormant,
    'completed' => completed,
    _ => active,
  };
}

enum MemoryJobKind {
  write,
  consolidate;

  static MemoryJobKind fromString(String? raw) =>
      raw == 'consolidate' ? consolidate : write;
}

DateTime _dateFromMicros(Object? raw) {
  if (raw is num) {
    return DateTime.fromMicrosecondsSinceEpoch(raw.toInt(), isUtc: true);
  }
  return DateTime.fromMicrosecondsSinceEpoch(0, isUtc: true);
}

List<String> _stringList(Object? raw) {
  if (raw is! List) return const <String>[];
  return List<String>.unmodifiable([
    for (final item in raw)
      if (item is String && item.trim().isNotEmpty) item.trim(),
  ]);
}

/// One traceable synthesized statement about the user.
class KnowledgeClaim {
  const KnowledgeClaim({
    required this.id,
    required this.text,
    required this.evidenceKind,
    this.sourceMemoryIds = const <String>[],
    this.when,
    this.exceptions = const <String>[],
    this.validUntil,
    required this.updatedAt,
  });

  final String id;
  final String text;
  final KnowledgeEvidenceKind evidenceKind;
  final List<String> sourceMemoryIds;
  final String? when;
  final List<String> exceptions;
  final DateTime? validUntil;
  final DateTime updatedAt;

  bool isExpiredAt(DateTime now) {
    final expiry = validUntil;
    return expiry != null && !now.toUtc().isBefore(expiry.toUtc());
  }

  KnowledgeClaim copyWith({
    String? id,
    String? text,
    KnowledgeEvidenceKind? evidenceKind,
    List<String>? sourceMemoryIds,
    String? when,
    List<String>? exceptions,
    DateTime? validUntil,
    DateTime? updatedAt,
  }) => KnowledgeClaim(
    id: id ?? this.id,
    text: text ?? this.text,
    evidenceKind: evidenceKind ?? this.evidenceKind,
    sourceMemoryIds: sourceMemoryIds ?? this.sourceMemoryIds,
    when: when ?? this.when,
    exceptions: exceptions ?? this.exceptions,
    validUntil: validUntil ?? this.validUntil,
    updatedAt: updatedAt ?? this.updatedAt,
  );

  Map<String, dynamic> toPayload() => {
    'id': id,
    'text': text,
    'evidenceKind': evidenceKind.name,
    'sourceMemoryIds': sourceMemoryIds,
    if (when != null && when!.trim().isNotEmpty) 'when': when,
    if (exceptions.isNotEmpty) 'exceptions': exceptions,
    if (validUntil != null)
      'validUntil': validUntil!.toUtc().microsecondsSinceEpoch,
    'updatedAt': updatedAt.toUtc().microsecondsSinceEpoch,
  };

  static KnowledgeClaim fromPayload(Map<String, dynamic> json) =>
      KnowledgeClaim(
        id: (json['id'] ?? '').toString(),
        text: (json['text'] ?? '').toString(),
        evidenceKind: KnowledgeEvidenceKind.fromString(
          json['evidenceKind'] as String?,
        ),
        sourceMemoryIds: _stringList(json['sourceMemoryIds']),
        when: json['when'] as String?,
        exceptions: _stringList(json['exceptions']),
        validUntil: json['validUntil'] is num
            ? _dateFromMicros(json['validUntil'])
            : null,
        updatedAt: _dateFromMicros(json['updatedAt']),
      );
}

class KnowledgeSection {
  const KnowledgeSection({required this.key, required this.claims});

  final KnowledgeSectionKey key;
  final List<KnowledgeClaim> claims;

  Map<String, dynamic> toPayload() => {
    'key': key.wireName,
    'claims': claims.map((c) => c.toPayload()).toList(growable: false),
  };

  static KnowledgeSection? fromPayload(Map<String, dynamic> json) {
    final key = KnowledgeSectionKey.tryFromWireName(
      (json['key'] ?? '').toString(),
    );
    if (key == null) return null;
    final rawClaims = json['claims'];
    final claims = <KnowledgeClaim>[
      if (rawClaims is List)
        for (final item in rawClaims)
          if (item is Map)
            KnowledgeClaim.fromPayload(item.cast<String, dynamic>()),
    ];
    if (claims.isEmpty) return null;
    return KnowledgeSection(
      key: key,
      claims: List<KnowledgeClaim>.unmodifiable(claims),
    );
  }
}

/// An ongoing multi-session project or active topic.
class ActiveContextItem {
  const ActiveContextItem({
    required this.id,
    required this.topic,
    required this.description,
    this.currentState,
    this.decisions = const <String>[],
    this.openQuestions = const <String>[],
    this.sourceConversationIds = const <String>[],
    this.sourceMemoryIds = const <String>[],
    required this.lastActiveAt,
    this.status = ActiveContextStatus.active,
  });

  final String id;
  final String topic;
  final String description;
  final String? currentState;
  final List<String> decisions;
  final List<String> openQuestions;
  final List<String> sourceConversationIds;
  final List<String> sourceMemoryIds;
  final DateTime lastActiveAt;
  final ActiveContextStatus status;

  ActiveContextItem copyWith({
    List<String>? sourceConversationIds,
    List<String>? sourceMemoryIds,
    ActiveContextStatus? status,
  }) => ActiveContextItem(
    id: id,
    topic: topic,
    description: description,
    currentState: currentState,
    decisions: decisions,
    openQuestions: openQuestions,
    sourceConversationIds: sourceConversationIds ?? this.sourceConversationIds,
    sourceMemoryIds: sourceMemoryIds ?? this.sourceMemoryIds,
    lastActiveAt: lastActiveAt,
    status: status ?? this.status,
  );

  Map<String, dynamic> toPayload() => {
    'id': id,
    'topic': topic,
    'description': description,
    if (currentState != null && currentState!.trim().isNotEmpty)
      'currentState': currentState,
    if (decisions.isNotEmpty) 'decisions': decisions,
    if (openQuestions.isNotEmpty) 'openQuestions': openQuestions,
    if (sourceConversationIds.isNotEmpty)
      'sourceConversationIds': sourceConversationIds,
    if (sourceMemoryIds.isNotEmpty) 'sourceMemoryIds': sourceMemoryIds,
    'lastActiveAt': lastActiveAt.toUtc().microsecondsSinceEpoch,
    'status': status.name,
  };

  static ActiveContextItem fromPayload(Map<String, dynamic> json) =>
      ActiveContextItem(
        id: (json['id'] ?? '').toString(),
        topic: (json['topic'] ?? '').toString(),
        description: (json['description'] ?? '').toString(),
        currentState: json['currentState'] as String?,
        decisions: _stringList(json['decisions']),
        openQuestions: _stringList(json['openQuestions']),
        sourceConversationIds: _stringList(json['sourceConversationIds']),
        sourceMemoryIds: _stringList(json['sourceMemoryIds']),
        lastActiveAt: _dateFromMicros(json['lastActiveAt']),
        status: ActiveContextStatus.fromString(json['status'] as String?),
      );
}

/// Negative constraint preserving claims the user explicitly rejected.
class RejectedKnowledgeClaim {
  const RejectedKnowledgeClaim({
    required this.id,
    required this.text,
    this.reason,
    required this.rejectedAt,
  });

  final String id;
  final String text;
  final String? reason;
  final DateTime rejectedAt;

  Map<String, dynamic> toPayload() => {
    'id': id,
    'text': text,
    if (reason != null && reason!.trim().isNotEmpty) 'reason': reason,
    'rejectedAt': rejectedAt.toUtc().microsecondsSinceEpoch,
  };

  static RejectedKnowledgeClaim fromPayload(Map<String, dynamic> json) =>
      RejectedKnowledgeClaim(
        id: (json['id'] ?? '').toString(),
        text: (json['text'] ?? '').toString(),
        reason: json['reason'] as String?,
        rejectedAt: _dateFromMicros(json['rejectedAt']),
      );
}

/// Synthesized long-term understanding stored per scope (`global` or `assistant:<id>`).
class UserKnowledgeSnapshot {
  const UserKnowledgeSnapshot({
    required this.id,
    required this.scope,
    this.assistantId,
    this.revision = 0,
    required this.generatedAt,
    this.isStale = false,
    this.dirtyCount = 0,
    this.sections = const <KnowledgeSection>[],
    this.activeContexts = const <ActiveContextItem>[],
    this.rejectedClaims = const <RejectedKnowledgeClaim>[],
    this.lastError,
    this.lastRunAt,
  });

  static const int maxRejectedClaims = 64;

  static String scopeKeyFor(MemoryScope scope, String? assistantId) =>
      scope == MemoryScope.global ? 'global' : 'assistant:$assistantId';

  static UserKnowledgeSnapshot empty({
    required MemoryScope scope,
    String? assistantId,
    DateTime? now,
  }) => UserKnowledgeSnapshot(
    id: scopeKeyFor(scope, assistantId),
    scope: scope,
    assistantId: scope == MemoryScope.assistant ? assistantId : null,
    generatedAt: (now ?? DateTime.now()).toUtc(),
  );

  final String id;
  final MemoryScope scope;
  final String? assistantId;
  final int revision;
  final DateTime generatedAt;
  final bool isStale;
  final int dirtyCount;
  final List<KnowledgeSection> sections;
  final List<ActiveContextItem> activeContexts;
  final List<RejectedKnowledgeClaim> rejectedClaims;
  final String? lastError;
  final DateTime? lastRunAt;

  bool get hasClaims => sections.any((s) => s.claims.isNotEmpty);

  bool get isEmpty => !hasClaims && activeContexts.isEmpty;

  List<KnowledgeClaim> get allClaims => [
    for (final section in sections) ...section.claims,
  ];

  /// Immediately drops references to deleted/archived memory IDs without
  /// waiting for the next LLM consolidation pass.
  UserKnowledgeSnapshot withoutMemoryReferences(Set<String> removedIds) {
    if (removedIds.isEmpty) return this;
    var changed = false;
    final nextSections = <KnowledgeSection>[];
    for (final section in sections) {
      final keptClaims = <KnowledgeClaim>[];
      for (final claim in section.claims) {
        if (!claim.sourceMemoryIds.any(removedIds.contains)) {
          keptClaims.add(claim);
          continue;
        }
        changed = true;
        final remaining = claim.sourceMemoryIds
            .where((id) => !removedIds.contains(id))
            .toList(growable: false);
        if (remaining.isNotEmpty) {
          keptClaims.add(claim.copyWith(sourceMemoryIds: remaining));
        }
      }
      if (keptClaims.isNotEmpty) {
        nextSections.add(
          KnowledgeSection(key: section.key, claims: keptClaims),
        );
      }
    }

    final nextContexts = <ActiveContextItem>[];
    for (final item in activeContexts) {
      if (!item.sourceMemoryIds.any(removedIds.contains)) {
        nextContexts.add(item);
        continue;
      }
      changed = true;
      final remaining = item.sourceMemoryIds
          .where((id) => !removedIds.contains(id))
          .toList(growable: false);
      if (remaining.isNotEmpty || item.sourceConversationIds.isNotEmpty) {
        nextContexts.add(item.copyWith(sourceMemoryIds: remaining));
      }
    }

    if (!changed) return this;
    return copyWith(
      sections: nextSections,
      activeContexts: nextContexts,
      isStale: true,
      dirtyCount: dirtyCount + 1,
    );
  }

  /// Strips references to a deleted conversation from active contexts.
  UserKnowledgeSnapshot withoutConversationReferences(String conversationId) {
    var changed = false;
    final nextContexts = <ActiveContextItem>[];
    for (final item in activeContexts) {
      if (!item.sourceConversationIds.contains(conversationId)) {
        nextContexts.add(item);
        continue;
      }
      changed = true;
      final remaining = item.sourceConversationIds
          .where((id) => id != conversationId)
          .toList(growable: false);
      if (remaining.isNotEmpty || item.sourceMemoryIds.isNotEmpty) {
        nextContexts.add(item.copyWith(sourceConversationIds: remaining));
      }
    }
    if (!changed) return this;
    return copyWith(activeContexts: nextContexts);
  }

  UserKnowledgeSnapshot copyWith({
    int? revision,
    DateTime? generatedAt,
    bool? isStale,
    int? dirtyCount,
    List<KnowledgeSection>? sections,
    List<ActiveContextItem>? activeContexts,
    List<RejectedKnowledgeClaim>? rejectedClaims,
    String? lastError,
    bool clearLastError = false,
    DateTime? lastRunAt,
  }) => UserKnowledgeSnapshot(
    id: id,
    scope: scope,
    assistantId: assistantId,
    revision: revision ?? this.revision,
    generatedAt: generatedAt ?? this.generatedAt,
    isStale: isStale ?? this.isStale,
    dirtyCount: dirtyCount ?? this.dirtyCount,
    sections: List<KnowledgeSection>.unmodifiable(sections ?? this.sections),
    activeContexts: List<ActiveContextItem>.unmodifiable(
      activeContexts ?? this.activeContexts,
    ),
    rejectedClaims: List<RejectedKnowledgeClaim>.unmodifiable(
      rejectedClaims ?? this.rejectedClaims,
    ),
    lastError: clearLastError ? null : (lastError ?? this.lastError),
    lastRunAt: lastRunAt ?? this.lastRunAt,
  );

  Map<String, dynamic> toPayload() => {
    'id': id,
    'scope': MemoryEntry.scopeToString(scope),
    if (assistantId != null) 'assistantId': assistantId,
    'revision': revision,
    'generatedAt': generatedAt.toUtc().microsecondsSinceEpoch,
    'isStale': isStale,
    'dirtyCount': dirtyCount,
    'sections': sections.map((s) => s.toPayload()).toList(growable: false),
    'activeContexts': activeContexts
        .map((c) => c.toPayload())
        .toList(growable: false),
    if (rejectedClaims.isNotEmpty)
      'rejectedClaims': rejectedClaims
          .map((r) => r.toPayload())
          .toList(growable: false),
    if (lastError != null && lastError!.isNotEmpty) 'lastError': lastError,
    if (lastRunAt != null)
      'lastRunAt': lastRunAt!.toUtc().microsecondsSinceEpoch,
  };

  static UserKnowledgeSnapshot fromPayload(Map<String, dynamic> json) {
    final scope = MemoryEntry.scopeFromString(
      (json['scope'] ?? 'global').toString(),
    );
    final assistantId = json['assistantId'] as String?;
    final sections = <KnowledgeSection>[];
    if (json['sections'] is List) {
      for (final item in json['sections'] as List) {
        if (item is Map) {
          final parsed = KnowledgeSection.fromPayload(
            item.cast<String, dynamic>(),
          );
          if (parsed != null) sections.add(parsed);
        }
      }
    }
    final activeContexts = <ActiveContextItem>[
      if (json['activeContexts'] is List)
        for (final item in json['activeContexts'] as List)
          if (item is Map)
            ActiveContextItem.fromPayload(item.cast<String, dynamic>()),
    ];
    final rejectedClaims = <RejectedKnowledgeClaim>[
      if (json['rejectedClaims'] is List)
        for (final item in json['rejectedClaims'] as List)
          if (item is Map)
            RejectedKnowledgeClaim.fromPayload(item.cast<String, dynamic>()),
    ];
    return UserKnowledgeSnapshot(
      id: (json['id'] ?? scopeKeyFor(scope, assistantId)).toString(),
      scope: scope,
      assistantId: assistantId,
      revision: (json['revision'] as num?)?.toInt() ?? 0,
      generatedAt: _dateFromMicros(json['generatedAt']),
      isStale: json['isStale'] == true,
      dirtyCount: (json['dirtyCount'] as num?)?.toInt() ?? 0,
      sections: List<KnowledgeSection>.unmodifiable(sections),
      activeContexts: List<ActiveContextItem>.unmodifiable(activeContexts),
      rejectedClaims: List<RejectedKnowledgeClaim>.unmodifiable(rejectedClaims),
      lastError: json['lastError'] as String?,
      lastRunAt: json['lastRunAt'] is num
          ? _dateFromMicros(json['lastRunAt'])
          : null,
    );
  }
}

/// Rolling summary of a recent conversation for cross-session continuity.
class RecentActivity {
  const RecentActivity({
    required this.conversationId,
    required this.assistantId,
    this.scope = MemoryScope.assistant,
    required this.topic,
    this.currentTask,
    this.decisions = const <String>[],
    this.openQuestions = const <String>[],
    required this.updatedAt,
    this.dismissed = false,
  });

  final String conversationId;
  final String assistantId;
  final MemoryScope scope;
  final String topic;
  final String? currentTask;
  final List<String> decisions;
  final List<String> openQuestions;
  final DateTime updatedAt;
  final bool dismissed;

  String get id => conversationId;

  RecentActivity copyWith({
    String? topic,
    String? currentTask,
    List<String>? decisions,
    List<String>? openQuestions,
    DateTime? updatedAt,
    bool? dismissed,
  }) => RecentActivity(
    conversationId: conversationId,
    assistantId: assistantId,
    scope: scope,
    topic: topic ?? this.topic,
    currentTask: currentTask ?? this.currentTask,
    decisions: decisions ?? this.decisions,
    openQuestions: openQuestions ?? this.openQuestions,
    updatedAt: updatedAt ?? this.updatedAt,
    dismissed: dismissed ?? this.dismissed,
  );

  Map<String, dynamic> toPayload() => {
    'id': conversationId,
    'conversationId': conversationId,
    'assistantId': assistantId,
    'scope': MemoryEntry.scopeToString(scope),
    'topic': topic,
    if (currentTask != null && currentTask!.trim().isNotEmpty)
      'currentTask': currentTask,
    if (decisions.isNotEmpty) 'decisions': decisions,
    if (openQuestions.isNotEmpty) 'openQuestions': openQuestions,
    'updatedAt': updatedAt.toUtc().microsecondsSinceEpoch,
    if (dismissed) 'dismissed': true,
  };

  static RecentActivity fromPayload(Map<String, dynamic> json) {
    final conversationId = (json['conversationId'] ?? json['id'] ?? '')
        .toString();
    return RecentActivity(
      conversationId: conversationId,
      assistantId: (json['assistantId'] ?? '').toString(),
      scope: MemoryEntry.scopeFromString(
        (json['scope'] ?? 'assistant').toString(),
      ),
      topic: (json['topic'] ?? '').toString(),
      currentTask: json['currentTask'] as String?,
      decisions: _stringList(json['decisions']),
      openQuestions: _stringList(json['openQuestions']),
      updatedAt: _dateFromMicros(json['updatedAt']),
      dismissed: json['dismissed'] == true,
    );
  }
}

/// Durable local-only background job entry (stored in `chat_storage_meta_rows`).
class MemoryJob {
  const MemoryJob({
    required this.id,
    required this.kind,
    this.conversationId,
    required this.assistantId,
    this.scope = MemoryScope.assistant,
    required this.enqueuedAt,
    required this.nextAttemptAt,
    this.attempts = 0,
    this.lastError,
    this.force = false,
  });

  final String id;
  final MemoryJobKind kind;
  final String? conversationId;
  final String assistantId;
  final MemoryScope scope;
  final DateTime enqueuedAt;
  final DateTime nextAttemptAt;
  final int attempts;
  final String? lastError;
  final bool force;

  MemoryJob copyWith({
    DateTime? nextAttemptAt,
    int? attempts,
    String? lastError,
    bool clearLastError = false,
    bool? force,
  }) => MemoryJob(
    id: id,
    kind: kind,
    conversationId: conversationId,
    assistantId: assistantId,
    scope: scope,
    enqueuedAt: enqueuedAt,
    nextAttemptAt: nextAttemptAt ?? this.nextAttemptAt,
    attempts: attempts ?? this.attempts,
    lastError: clearLastError ? null : (lastError ?? this.lastError),
    force: force ?? this.force,
  );

  Map<String, dynamic> toPayload() => {
    'id': id,
    'kind': kind.name,
    if (conversationId != null) 'conversationId': conversationId,
    'assistantId': assistantId,
    'scope': MemoryEntry.scopeToString(scope),
    'enqueuedAt': enqueuedAt.toUtc().microsecondsSinceEpoch,
    'nextAttemptAt': nextAttemptAt.toUtc().microsecondsSinceEpoch,
    'attempts': attempts,
    if (lastError != null && lastError!.isNotEmpty) 'lastError': lastError,
    if (force) 'force': true,
  };

  static MemoryJob fromPayload(Map<String, dynamic> json) => MemoryJob(
    id: (json['id'] ?? '').toString(),
    kind: MemoryJobKind.fromString(json['kind'] as String?),
    conversationId: json['conversationId'] as String?,
    assistantId: (json['assistantId'] ?? '').toString(),
    scope: MemoryEntry.scopeFromString(
      (json['scope'] ?? 'assistant').toString(),
    ),
    enqueuedAt: _dateFromMicros(json['enqueuedAt']),
    nextAttemptAt: _dateFromMicros(json['nextAttemptAt']),
    attempts: (json['attempts'] as num?)?.toInt() ?? 0,
    lastError: json['lastError'] as String?,
    force: json['force'] == true,
  );
}
