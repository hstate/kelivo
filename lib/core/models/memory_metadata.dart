/// Source and lifetime metadata. Missing metadata in old payloads is not proof
/// that the user explicitly confirmed a fact.
enum MemoryEvidenceKind {
  manual,
  explicit,
  requested,
  observed,
  inferred,
  imported,
}

enum MemoryValidity { active, uncertain, superseded, expired, archived }

enum MemoryImportance { normal, important, critical }

class MemoryEvidence {
  const MemoryEvidence({
    required this.conversationId,
    required this.messageId,
    required this.scopeKey,
    required this.sourceRevision,
    required this.observedAt,
    this.originMessageId,
    this.originConversationId,
  });

  final String conversationId;
  final String messageId;
  final String scopeKey;
  final int sourceRevision;
  final DateTime observedAt;

  /// Set only when this source is a branch copy of an earlier message. Both
  /// values name the message the copy was made from, so one message that
  /// exists in several branches keeps one source identity.
  final String? originMessageId;
  final String? originConversationId;

  /// The conversation this source originally came from. Copies of the same
  /// message across branches never count as several independent sessions.
  String get rootConversationId => originConversationId ?? conversationId;

  // Message revisions are globally identified; regenerating an assistant reply
  // must not count the same user revision as another independent observation.
  String get id => '$scopeKey/$messageId';

  Map<String, dynamic> toJson() => {
    'conversationId': conversationId,
    'messageId': messageId,
    'scopeKey': scopeKey,
    'sourceRevision': sourceRevision,
    'sourceRole': 'user',
    'observedAt': observedAt.microsecondsSinceEpoch,
    if (originMessageId != null) 'originMessageId': originMessageId,
    if (originConversationId != null)
      'originConversationId': originConversationId,
  };

  factory MemoryEvidence.fromJson(Map<String, dynamic> json) {
    if (json['sourceRole'] != 'user') {
      throw const FormatException('memory_evidence_role');
    }
    final conversationId = json['conversationId'] as String;
    final messageId = json['messageId'] as String;
    final scopeKey = json['scopeKey'] as String;
    final revision = json['sourceRevision'] as int;
    final originMessageId = json['originMessageId'] as String?;
    final originConversationId = json['originConversationId'] as String?;
    if (conversationId.isEmpty ||
        messageId.isEmpty ||
        revision < 0 ||
        (scopeKey != 'global' && !scopeKey.startsWith('assistant:')) ||
        (originMessageId == null) != (originConversationId == null) ||
        originMessageId?.isEmpty == true ||
        originConversationId?.isEmpty == true) {
      throw const FormatException('memory_evidence_source');
    }
    return MemoryEvidence(
      conversationId: conversationId,
      messageId: messageId,
      scopeKey: scopeKey,
      sourceRevision: revision,
      observedAt: DateTime.fromMicrosecondsSinceEpoch(
        json['observedAt'] as int,
        isUtc: true,
      ),
      originMessageId: originMessageId,
      originConversationId: originConversationId,
    );
  }
}

class MemoryMetadata {
  const MemoryMetadata({
    this.evidenceKind = MemoryEvidenceKind.imported,
    this.validity = MemoryValidity.active,
    this.importance = MemoryImportance.normal,
    this.userConfirmed = false,
    this.userPinned = false,
    this.validFrom,
    this.validUntil,
    this.lastConfirmedAt,
    this.revision = 1,
    this.evidence = const [],
    this.supersededBy,
  });

  final MemoryEvidenceKind evidenceKind;
  final MemoryValidity validity;
  final MemoryImportance importance;
  final bool userConfirmed;
  final bool userPinned;
  final DateTime? validFrom;
  final DateTime? validUntil;
  final DateTime? lastConfirmedAt;
  final int revision;
  final List<MemoryEvidence> evidence;

  /// Id of the fact that replaced this one. Only meaningful together with
  /// [MemoryValidity.superseded]: the old fact stays as history.
  final String? supersededBy;

  bool usableAt(DateTime now) =>
      validity == MemoryValidity.active &&
      evidenceKind != MemoryEvidenceKind.inferred &&
      (validFrom == null || !now.isBefore(validFrom!)) &&
      (validUntil == null || now.isBefore(validUntil!));

  bool get hasStableObservation =>
      evidenceKind != MemoryEvidenceKind.observed ||
      evidence.map((e) => e.rootConversationId).toSet().length >= 3;

  MemoryMetadata copyWith({
    MemoryEvidenceKind? evidenceKind,
    MemoryValidity? validity,
    MemoryImportance? importance,
    bool? userConfirmed,
    bool? userPinned,
    DateTime? validFrom,
    DateTime? validUntil,
    DateTime? lastConfirmedAt,
    int? revision,
    List<MemoryEvidence>? evidence,
    String? supersededBy,
    bool clearSupersededBy = false,
  }) => MemoryMetadata(
    evidenceKind: evidenceKind ?? this.evidenceKind,
    validity: validity ?? this.validity,
    importance: importance ?? this.importance,
    userConfirmed: userConfirmed ?? this.userConfirmed,
    userPinned: userPinned ?? this.userPinned,
    validFrom: validFrom ?? this.validFrom,
    validUntil: validUntil ?? this.validUntil,
    lastConfirmedAt: lastConfirmedAt ?? this.lastConfirmedAt,
    revision: revision ?? this.revision,
    evidence: evidence ?? this.evidence,
    supersededBy: clearSupersededBy
        ? null
        : (supersededBy ?? this.supersededBy),
  );

  Map<String, dynamic> toJson() => {
    'evidenceKind': evidenceKind.name,
    'validity': validity.name,
    'importance': importance.name,
    'userConfirmed': userConfirmed,
    'userPinned': userPinned,
    'revision': revision,
    if (validFrom != null) 'validFrom': validFrom!.microsecondsSinceEpoch,
    if (validUntil != null) 'validUntil': validUntil!.microsecondsSinceEpoch,
    if (lastConfirmedAt != null)
      'lastConfirmedAt': lastConfirmedAt!.microsecondsSinceEpoch,
    'evidence': [for (final item in evidence) item.toJson()],
    if (supersededBy != null) 'supersededBy': supersededBy,
  };

  factory MemoryMetadata.fromJson(Map<String, dynamic> json) {
    DateTime? date(String key) => json[key] == null
        ? null
        : DateTime.fromMicrosecondsSinceEpoch(json[key] as int, isUtc: true);
    final revision = (json['revision'] as int?) ?? 1;
    if (revision < 1) throw const FormatException('memory_revision');
    final supersededBy = json['supersededBy'];
    if (supersededBy != null &&
        (supersededBy is! String || supersededBy.isEmpty)) {
      throw const FormatException('memory_superseded_by');
    }
    return MemoryMetadata(
      evidenceKind: MemoryEvidenceKind.values.byName(
        (json['evidenceKind'] as String?) ?? 'imported',
      ),
      validity: MemoryValidity.values.byName(
        (json['validity'] as String?) ?? 'active',
      ),
      importance: MemoryImportance.values.byName(
        (json['importance'] as String?) ?? 'normal',
      ),
      userConfirmed: (json['userConfirmed'] as bool?) ?? false,
      userPinned: (json['userPinned'] as bool?) ?? false,
      validFrom: date('validFrom'),
      validUntil: date('validUntil'),
      lastConfirmedAt: date('lastConfirmedAt'),
      revision: revision,
      evidence: [
        for (final raw in (json['evidence'] as List? ?? const []))
          MemoryEvidence.fromJson((raw as Map).cast<String, dynamic>()),
      ],
      supersededBy: supersededBy as String?,
    );
  }
}
