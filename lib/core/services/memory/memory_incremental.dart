part of 'memory_consolidator.dart';

/// Selects bounded, relevant old evidence without treating an omitted fact as
/// invalid. Unaffected valid claims are carried forward deterministically.
class _MemoryIncremental {
  _MemoryIncremental(
    this.sources,
    this.previous,
    this.preserved,
    this.invalidated,
  );
  final List<MemoryEntry> sources;
  final UserKnowledgeSnapshot? previous;
  final List<KnowledgeClaim> preserved;
  final List<String> invalidated;

  static _MemoryIncremental select(
    List<MemoryEntry> memories,
    UserKnowledgeSnapshot? previous,
    String scopeKey,
    DateTime now,
  ) {
    final byId = {for (final memory in memories) memory.id: memory};
    final baseline = previous?.processedRevisions ?? const <String, int>{};
    final changed = memories
        .where((memory) => baseline[memory.id] != memory.revision)
        .toList();
    final selected = {for (final memory in changed) memory.id: memory};
    final valid = previous == null
        ? <KnowledgeClaim>[]
        : AdaptiveMemoryRepository.validClaims(previous, memories, now);
    final invalidated = [
      for (final id in baseline.keys)
        if (!byId.containsKey(id)) id,
    ];
    UserKnowledgeSnapshot? profile(Set<String> ids) => previous == null
        ? null
        : UserKnowledgeSnapshot(
            scopeKey: scopeKey,
            revision: previous.revision,
            sourceRevision: previous.sourceRevision,
            generatedAt: previous.generatedAt,
            claims: valid
                .where(
                  (claim) => claim.sourceRevisions.keys.every(ids.contains),
                )
                .toList(),
          );
    bool fits(Map<String, MemoryEntry> candidate) {
      try {
        MemoryConsolidator.buildPrompt(
          scopeKey: scopeKey,
          memories: candidate.values.toList(),
          previous: profile(candidate.keys.toSet()),
          now: now,
          invalidatedSources: invalidated,
        );
        return true;
      } on FormatException {
        return false;
      }
    }

    // All changed facts must be consumed, or none are acknowledged. A large
    // backlog is left for explicit rebuild approval, never silently truncated.
    if (!fits(selected)) {
      throw const FormatException('incremental_rebuild_required');
    }
    final tokens = changed
        .expand((memory) => MemoryTokenizer.tokenize(memory.content))
        .toSet();
    final ranked = <({MemoryEntry memory, int score})>[];
    for (final memory in memories) {
      if (selected.containsKey(memory.id)) continue;
      final score = MemoryTokenizer.tokenize(
        memory.content,
      ).where(tokens.contains).length;
      if (score >= 2) ranked.add((memory: memory, score: score));
    }
    ranked.sort((a, b) {
      final score = b.score.compareTo(a.score);
      return score != 0 ? score : a.memory.id.compareTo(b.memory.id);
    });
    // Optional related evidence is bounded; changed facts above are never
    // truncated. Avoid encoding a near-full prompt for every row in a large DB.
    for (final item in ranked.take(40)) {
      final candidate = {...selected, item.memory.id: item.memory};
      if (fits(candidate)) selected[item.memory.id] = item.memory;
    }
    // Keep all supporting facts together when an existing claim is affected.
    // If dependencies cannot fit, request an explicit rebuild instead of
    // dropping a still-valid claim or citing unavailable sources.
    var expanded = true;
    while (expanded) {
      expanded = false;
      for (final claim in valid) {
        if (!claim.sourceRevisions.keys.any(selected.containsKey) ||
            claim.sourceRevisions.keys.every(selected.containsKey)) {
          continue;
        }
        final candidate = {
          ...selected,
          for (final id in claim.sourceRevisions.keys) id: byId[id]!,
        };
        if (!fits(candidate)) {
          throw const FormatException('incremental_rebuild_required');
        }
        selected.addAll(candidate);
        expanded = true;
      }
    }
    final untouched = valid
        .where((claim) => !claim.sourceRevisions.keys.any(selected.containsKey))
        .toList();
    return _MemoryIncremental(
      selected.values.toList(),
      profile(selected.keys.toSet()),
      untouched,
      invalidated,
    );
  }

  UserKnowledgeSnapshot combine(
    UserKnowledgeSnapshot next,
    List<MemoryEntry> all,
  ) {
    final seen = <String>{};
    final claims = [
      for (final claim in [...next.claims, ...preserved])
        if (seen.add(MemoryEntry.normalizeContent(claim.text))) claim,
    ];
    // Do not silently evict unrelated older conclusions to satisfy a budget.
    if (jsonEncode([for (final claim in claims) claim.toJson()]).length >
        24000) {
      throw const FormatException('incremental_rebuild_required');
    }
    return UserKnowledgeSnapshot(
      scopeKey: next.scopeKey,
      revision: next.revision,
      sourceRevision: next.sourceRevision,
      generatedAt: next.generatedAt,
      claims: claims,
      processedRevisions: {
        for (final memory in all) memory.id: memory.revision,
      },
    );
  }
}
