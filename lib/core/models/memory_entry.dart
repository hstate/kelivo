import 'dart:math';

enum MemoryScope { global, assistant }

enum MemoryType { identity, workflow, voice, instruction }

enum MemoryStatus { active, archived }

enum MemorySource { manual, tool, extracted, distilled }

enum MemoryEvidenceKind { manual, explicit, requested, observed, imported }

enum MemoryImportance { normal, important, critical }

class MemorySourceRef {
  const MemorySourceRef({
    this.conversationId,
    this.messageId,
    required this.observedAt,
  });

  final String? conversationId;
  final String? messageId;
  final DateTime observedAt;

  String get dedupeKey => '${conversationId ?? ''}\u0000${messageId ?? ''}';

  Map<String, dynamic> toPayload() => {
    if (conversationId != null && conversationId!.isNotEmpty)
      'conversationId': conversationId,
    if (messageId != null && messageId!.isNotEmpty) 'messageId': messageId,
    'observedAt': observedAt.toUtc().microsecondsSinceEpoch,
  };

  static MemorySourceRef fromPayload(Map<String, dynamic> json) {
    final observedRaw = json['observedAt'];
    final observedAt = observedRaw is num
        ? DateTime.fromMicrosecondsSinceEpoch(observedRaw.toInt(), isUtc: true)
        : DateTime.fromMicrosecondsSinceEpoch(0, isUtc: true);
    return MemorySourceRef(
      conversationId: json['conversationId'] as String?,
      messageId: json['messageId'] as String?,
      observedAt: observedAt,
    );
  }
}

class MemoryEntry {
  static const int maxSources = 32;

  final String id;
  final MemoryScope scope;
  final String? assistantId;
  final MemoryType type;
  final MemoryStatus status;
  final String content;
  final MemorySource source;
  final MemoryEvidenceKind evidenceKind;
  final MemoryImportance importance;
  final bool userConfirmed;
  final bool userPinned;
  final DateTime? validUntil;
  final String? supersededBy;
  final List<MemorySourceRef> sources;
  final int revision;
  final List<String> relatedIds;
  final List<String> migrationIds;
  final DateTime createdAt;
  final DateTime updatedAt;

  const MemoryEntry({
    required this.id,
    required this.scope,
    this.assistantId,
    required this.type,
    this.status = MemoryStatus.active,
    required this.content,
    this.source = MemorySource.manual,
    MemoryEvidenceKind? evidenceKind,
    this.importance = MemoryImportance.normal,
    bool? userConfirmed,
    this.userPinned = false,
    this.validUntil,
    this.supersededBy,
    this.sources = const <MemorySourceRef>[],
    this.revision = 1,
    this.relatedIds = const <String>[],
    this.migrationIds = const <String>[],
    required this.createdAt,
    required this.updatedAt,
  }) : evidenceKind =
           evidenceKind ??
           (source == MemorySource.manual
               ? MemoryEvidenceKind.manual
               : source == MemorySource.tool
               ? MemoryEvidenceKind.explicit
               : MemoryEvidenceKind.imported),
       userConfirmed = userConfirmed ?? (source == MemorySource.manual);

  static MemoryEvidenceKind defaultEvidenceKindFor(MemorySource source) =>
      switch (source) {
        MemorySource.manual => MemoryEvidenceKind.manual,
        MemorySource.tool => MemoryEvidenceKind.explicit,
        MemorySource.extracted ||
        MemorySource.distilled => MemoryEvidenceKind.imported,
      };

  /// Whether this entry is expired at [now].
  bool isExpiredAt(DateTime now) {
    final expiry = validUntil;
    if (expiry == null) return false;
    return !now.toUtc().isBefore(expiry.toUtc());
  }

  /// Whether automated extraction or consolidation must avoid overwriting this entry.
  bool get isProtected =>
      source == MemorySource.manual || userConfirmed || userPinned;

  /// Number of distinct conversations recorded in [sources].
  int get distinctConversationCount {
    final seen = <String>{};
    for (final ref in sources) {
      final cid = ref.conversationId?.trim();
      if (cid != null && cid.isNotEmpty) seen.add(cid);
    }
    return seen.length;
  }

  /// Merge [existing] and [incoming] source references without duplicates.
  static List<MemorySourceRef> mergeSources(
    Iterable<MemorySourceRef> existing,
    Iterable<MemorySourceRef> incoming,
  ) {
    final byKey = <String, MemorySourceRef>{};
    for (final ref in existing) {
      byKey[ref.dedupeKey] = ref;
    }
    for (final ref in incoming) {
      final prev = byKey[ref.dedupeKey];
      if (prev == null || ref.observedAt.isAfter(prev.observedAt)) {
        byKey[ref.dedupeKey] = ref;
      }
    }
    final merged = byKey.values.toList(growable: false);
    if (merged.length <= maxSources) return merged;
    final sorted = List<MemorySourceRef>.of(merged)
      ..sort((a, b) => b.observedAt.compareTo(a.observedAt));
    return List<MemorySourceRef>.unmodifiable(sorted.take(maxSources));
  }

  MemoryEntry copyWith({
    String? id,
    MemoryScope? scope,
    String? assistantId,
    MemoryType? type,
    MemoryStatus? status,
    String? content,
    MemorySource? source,
    MemoryEvidenceKind? evidenceKind,
    MemoryImportance? importance,
    bool? userConfirmed,
    bool? userPinned,
    DateTime? validUntil,
    String? supersededBy,
    List<MemorySourceRef>? sources,
    int? revision,
    List<String>? relatedIds,
    List<String>? migrationIds,
    DateTime? createdAt,
    DateTime? updatedAt,
    bool clearAssistantId = false,
    bool clearValidUntil = false,
    bool clearSupersededBy = false,
  }) => MemoryEntry(
    id: id ?? this.id,
    scope: scope ?? this.scope,
    assistantId: clearAssistantId ? null : (assistantId ?? this.assistantId),
    type: type ?? this.type,
    status: status ?? this.status,
    content: content ?? this.content,
    source: source ?? this.source,
    evidenceKind: evidenceKind ?? this.evidenceKind,
    importance: importance ?? this.importance,
    userConfirmed: userConfirmed ?? this.userConfirmed,
    userPinned: userPinned ?? this.userPinned,
    validUntil: clearValidUntil ? null : (validUntil ?? this.validUntil),
    supersededBy: clearSupersededBy
        ? null
        : (supersededBy ?? this.supersededBy),
    sources: sources ?? this.sources,
    revision: revision ?? this.revision,
    relatedIds: relatedIds ?? this.relatedIds,
    migrationIds: migrationIds ?? this.migrationIds,
    createdAt: createdAt ?? this.createdAt,
    updatedAt: updatedAt ?? this.updatedAt,
  );

  Map<String, dynamic> toPayload() => {
    'id': id,
    'scope': scopeToString(scope),
    'assistantId': assistantId,
    'type': typeToString(type),
    'status': statusToString(status),
    'content': content,
    'source': sourceToString(source),
    if (evidenceKind != defaultEvidenceKindFor(source))
      'evidenceKind': evidenceKindToString(evidenceKind),
    if (importance != MemoryImportance.normal)
      'importance': importanceToString(importance),
    if (userConfirmed != (source == MemorySource.manual))
      'userConfirmed': userConfirmed,
    if (userPinned) 'userPinned': true,
    if (validUntil != null)
      'validUntil': validUntil!.toUtc().microsecondsSinceEpoch,
    if (supersededBy != null && supersededBy!.isNotEmpty)
      'supersededBy': supersededBy,
    if (sources.isNotEmpty)
      'sources': sources.map((ref) => ref.toPayload()).toList(growable: false),
    if (revision != 1) 'revision': revision,
    'relatedIds': relatedIds,
    if (migrationIds.isNotEmpty) 'migrationIds': migrationIds,
    'createdAt': createdAt.microsecondsSinceEpoch,
    'updatedAt': updatedAt.microsecondsSinceEpoch,
  };

  static MemoryEntry fromPayload(Map<String, dynamic> json) {
    final scope = scopeFromString(json['scope'] as String);
    final source = sourceFromString((json['source'] as String?) ?? 'manual');
    final evidenceRaw = json['evidenceKind'] as String?;
    final importanceRaw = json['importance'] as String?;
    final validUntilRaw = json['validUntil'];
    final sourcesRaw = json['sources'];
    final sources = <MemorySourceRef>[
      if (sourcesRaw is List)
        for (final item in sourcesRaw)
          if (item is Map)
            MemorySourceRef.fromPayload(item.cast<String, dynamic>()),
    ];
    final revisionRaw = json['revision'];
    return MemoryEntry(
      id: json['id'] as String,
      scope: scope,
      assistantId: json['assistantId'] as String?,
      type: typeFromString(json['type'] as String),
      status: statusFromString((json['status'] as String?) ?? 'active'),
      content: json['content'] as String,
      source: source,
      evidenceKind: evidenceRaw == null
          ? defaultEvidenceKindFor(source)
          : evidenceKindFromString(evidenceRaw),
      importance: importanceRaw == null
          ? MemoryImportance.normal
          : importanceFromString(importanceRaw),
      userConfirmed: json['userConfirmed'] is bool
          ? json['userConfirmed'] as bool
          : source == MemorySource.manual,
      userPinned: json['userPinned'] == true,
      validUntil: validUntilRaw is num
          ? DateTime.fromMicrosecondsSinceEpoch(
              validUntilRaw.toInt(),
              isUtc: true,
            )
          : null,
      supersededBy: json['supersededBy'] as String?,
      sources: List<MemorySourceRef>.unmodifiable(sources),
      revision: revisionRaw is num ? revisionRaw.toInt().clamp(1, 1 << 30) : 1,
      relatedIds:
          (json['relatedIds'] as List?)?.cast<String>() ?? const <String>[],
      migrationIds:
          (json['migrationIds'] as List?)?.cast<String>() ?? const <String>[],
      createdAt: DateTime.fromMicrosecondsSinceEpoch(
        (json['createdAt'] as num).toInt(),
      ),
      updatedAt: DateTime.fromMicrosecondsSinceEpoch(
        (json['updatedAt'] as num).toInt(),
      ),
    );
  }

  /// Trim, collapse every whitespace run to a single space, then lowercase.
  static String normalizeContent(String content) {
    return content.trim().replaceAll(RegExp(r'\s+'), ' ').toLowerCase();
  }

  /// Alphabet: `0123456789abcdef` (8 hex chars after `mem_`).
  static String newId([Random? random]) {
    final rng = random ?? Random.secure();
    const alphabet = '0123456789abcdef';
    final buf = StringBuffer('mem_');
    for (var i = 0; i < 8; i++) {
      buf.write(alphabet[rng.nextInt(alphabet.length)]);
    }
    return buf.toString();
  }

  static String scopeToString(MemoryScope scope) {
    switch (scope) {
      case MemoryScope.global:
        return 'global';
      case MemoryScope.assistant:
        return 'assistant';
    }
  }

  static MemoryScope scopeFromString(String value) {
    switch (value) {
      case 'global':
        return MemoryScope.global;
      case 'assistant':
        return MemoryScope.assistant;
      default:
        throw FormatException('Unknown MemoryScope: $value');
    }
  }

  static String typeToString(MemoryType type) {
    switch (type) {
      case MemoryType.identity:
        return 'identity';
      case MemoryType.workflow:
        return 'workflow';
      case MemoryType.voice:
        return 'voice';
      case MemoryType.instruction:
        return 'instruction';
    }
  }

  static MemoryType typeFromString(String value) {
    switch (value) {
      case 'identity':
        return MemoryType.identity;
      case 'workflow':
        return MemoryType.workflow;
      case 'voice':
        return MemoryType.voice;
      case 'instruction':
        return MemoryType.instruction;
      default:
        throw FormatException('Unknown MemoryType: $value');
    }
  }

  static String statusToString(MemoryStatus status) {
    switch (status) {
      case MemoryStatus.active:
        return 'active';
      case MemoryStatus.archived:
        return 'archived';
    }
  }

  static MemoryStatus statusFromString(String value) {
    switch (value) {
      case 'active':
        return MemoryStatus.active;
      case 'archived':
        return MemoryStatus.archived;
      default:
        throw FormatException('Unknown MemoryStatus: $value');
    }
  }

  static String sourceToString(MemorySource source) {
    switch (source) {
      case MemorySource.manual:
        return 'manual';
      case MemorySource.tool:
        return 'tool';
      case MemorySource.extracted:
        return 'extracted';
      case MemorySource.distilled:
        return 'distilled';
    }
  }

  static MemorySource sourceFromString(String value) {
    switch (value) {
      case 'manual':
        return MemorySource.manual;
      case 'tool':
        return MemorySource.tool;
      case 'extracted':
        return MemorySource.extracted;
      case 'distilled':
        return MemorySource.distilled;
      default:
        throw FormatException('Unknown MemorySource: $value');
    }
  }

  static String evidenceKindToString(MemoryEvidenceKind kind) => switch (kind) {
    MemoryEvidenceKind.manual => 'manual',
    MemoryEvidenceKind.explicit => 'explicit',
    MemoryEvidenceKind.requested => 'requested',
    MemoryEvidenceKind.observed => 'observed',
    MemoryEvidenceKind.imported => 'imported',
  };

  static MemoryEvidenceKind evidenceKindFromString(String value) =>
      switch (value) {
        'manual' => MemoryEvidenceKind.manual,
        'explicit' => MemoryEvidenceKind.explicit,
        'requested' => MemoryEvidenceKind.requested,
        'observed' => MemoryEvidenceKind.observed,
        'imported' => MemoryEvidenceKind.imported,
        _ => MemoryEvidenceKind.imported,
      };

  static String importanceToString(MemoryImportance importance) =>
      switch (importance) {
        MemoryImportance.normal => 'normal',
        MemoryImportance.important => 'important',
        MemoryImportance.critical => 'critical',
      };

  static MemoryImportance importanceFromString(String value) => switch (value) {
    'normal' => MemoryImportance.normal,
    'important' => MemoryImportance.important,
    'critical' => MemoryImportance.critical,
    _ => MemoryImportance.normal,
  };
}
