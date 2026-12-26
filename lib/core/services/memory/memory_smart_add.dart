import 'dart:convert';

import '../../database/chat_database_repository.dart';
import '../../models/assistant.dart';
import '../../models/memory_entry.dart';
import 'memory_prompts.dart';
import 'memory_repository.dart';
import 'memory_tokenizer.dart';
import 'memory_tools.dart';
import 'memory_trace.dart';

/// Smart Add action (§12.6).
enum SmartAddAction { neu, merge, conflict, skip }

/// Parsed / resolved decision for one candidate item.
class SmartAddDecision {
  const SmartAddDecision({
    required this.action,
    this.targetId,
    this.mergedContent,
    this.relatedIds = const <String>[],
    this.degraded = false,
  });

  final SmartAddAction action;
  final String? targetId;
  final String? mergedContent;
  final List<String> relatedIds;
  final bool degraded;
}

/// Result of applying one Smart Add decision.
class SmartAddResult {
  const SmartAddResult({
    required this.action,
    this.id,
    this.content,
    this.reason,
  });

  final SmartAddAction action;
  final String? id;
  final String? content;
  final String? reason;

  Map<String, dynamic> toToolJson() {
    switch (action) {
      case SmartAddAction.skip:
        return {
          'action': 'SKIP',
          if (reason != null) 'reason': reason,
          if (id != null) 'id': id,
        };
      case SmartAddAction.neu:
        return {'action': 'NEW', 'id': id, 'content': content};
      case SmartAddAction.merge:
        return {'action': 'MERGE', 'id': id, 'content': content};
      case SmartAddAction.conflict:
        return {
          'action': 'CONFLICT',
          'id': id,
          'content': content,
          if (reason != null) 'archivedId': reason,
        };
    }
  }
}

/// Input item for Smart Add (from Extract or `memory_update`).
class SmartAddItem {
  const SmartAddItem({
    required this.type,
    required this.content,
    required this.scope,
    this.assistantId,
    this.evidenceKind,
    this.importance = MemoryImportance.normal,
    this.userConfirmed,
    this.userPinned = false,
    this.validUntil,
    this.sources = const <MemorySourceRef>[],
    this.replaces,
  });

  final MemoryType type;
  final String content;
  final MemoryScope scope;
  final String? assistantId;
  final MemoryEvidenceKind? evidenceKind;
  final MemoryImportance importance;
  final bool? userConfirmed;
  final bool userPinned;
  final DateTime? validUntil;
  final List<MemorySourceRef> sources;
  final String? replaces;
}

/// Smart Add: candidate retrieval, LLM judge, NEW/MERGE/CONFLICT/SKIP (§12.6).
class MemorySmartAdd {
  MemorySmartAdd({required this.repository, required this.chatRepository});

  final MemoryRepository repository;
  final ChatDatabaseRepository chatRepository;

  static const int candidateLimit = 5;

  static String resolvePerItemTemplate({
    required MemoryPromptLang lang,
    String? overrideZh,
    String? overrideEn,
  }) {
    if (lang == MemoryPromptLang.zh) {
      final o = overrideZh?.trim();
      if (o != null && o.isNotEmpty) return o;
      return MemoryPrompts.smartAddZh;
    }
    final o = overrideEn?.trim();
    if (o != null && o.isNotEmpty) return o;
    return MemoryPrompts.smartAddEn;
  }

  static String resolveBatchTemplate({
    required MemoryPromptLang lang,
    String? overrideZh,
    String? overrideEn,
  }) {
    if (lang == MemoryPromptLang.zh) {
      final o = overrideZh?.trim();
      if (o != null && o.isNotEmpty) return o;
      return MemoryPrompts.smartAddBatchZh;
    }
    final o = overrideEn?.trim();
    if (o != null && o.isNotEmpty) return o;
    return MemoryPrompts.smartAddBatchEn;
  }

  static String buildPerItemPrompt({
    required MemoryPromptLang lang,
    required MemoryType type,
    required String newInfo,
    required String entriesText,
    String? overrideZh,
    String? overrideEn,
  }) {
    return resolvePerItemTemplate(
          lang: lang,
          overrideZh: overrideZh,
          overrideEn: overrideEn,
        )
        .replaceAll('{{type}}', MemoryEntry.typeToString(type))
        .replaceAll('{{newInfo}}', newInfo)
        .replaceAll('{{entriesText}}', entriesText);
  }

  static String buildBatchPrompt({
    required MemoryPromptLang lang,
    required String itemsText,
    required String entriesText,
    String? overrideZh,
    String? overrideEn,
  }) {
    return resolveBatchTemplate(
          lang: lang,
          overrideZh: overrideZh,
          overrideEn: overrideEn,
        )
        .replaceAll('{{itemsText}}', itemsText)
        .replaceAll('{{entriesText}}', entriesText);
  }

  static String formatEntriesPerItem(List<MemoryEntry> entries) {
    if (entries.isEmpty) return '';
    final buf = StringBuffer();
    for (final e in entries) {
      buf.writeln('${e.id} ${e.content}');
    }
    return buf.toString().trimRight();
  }

  static String formatEntriesBatched(List<MemoryEntry> entries) {
    if (entries.isEmpty) return '';
    final buf = StringBuffer();
    for (final e in entries) {
      buf.writeln('${e.id} (${MemoryEntry.typeToString(e.type)}) ${e.content}');
    }
    return buf.toString().trimRight();
  }

  static String formatItemsText(List<SmartAddItem> items) {
    final buf = StringBuffer();
    for (var i = 0; i < items.length; i++) {
      final item = items[i];
      buf.writeln(
        '[${i + 1}] ${MemoryEntry.typeToString(item.type)} ${item.content}',
      );
    }
    return buf.toString().trimRight();
  }

  /// Candidate retrieval (§12.6): OR + hits, pad to 5 with recent same-type.
  Future<List<MemoryEntry>> candidatesFor({
    required String? assistantId,
    required MemoryType type,
    required String newInfo,
  }) async {
    final tokens = MemoryTokenizer.tokenize(newInfo);
    final escaped = [for (final t in tokens) MemoryTokenizer.escapeLike(t)];

    var base = <MemoryEntry>[];
    if (escaped.isNotEmpty) {
      // Copy: search may return an unmodifiable const empty list.
      base = List<MemoryEntry>.of(
        await chatRepository.searchMemories(
          assistantId: assistantId,
          tokens: escaped,
          type: type,
          matchAll: false,
          limit: candidateLimit,
        ),
      );
    }

    if (base.length >= candidateLimit) return base;

    final recent = List<MemoryEntry>.of(
      await chatRepository.queryVisibleMemories(
        assistantId: assistantId,
        type: type,
      ),
    );
    recent.sort((a, b) {
      final byUpdated = b.updatedAt.compareTo(a.updatedAt);
      if (byUpdated != 0) return byUpdated;
      return a.id.compareTo(b.id);
    });
    final seen = {for (final e in base) e.id};
    for (final e in recent) {
      if (base.length >= candidateLimit) break;
      if (seen.contains(e.id)) continue;
      base.add(e);
      seen.add(e.id);
    }
    return base;
  }

  static Object? extractJson(String response) {
    var text = response.trim();
    final fence = RegExp(
      r'```(?:json)?\s*([\s\S]*?)```',
      caseSensitive: false,
    ).firstMatch(text);
    if (fence != null) {
      text = fence.group(1)!.trim();
    }
    final startObj = text.indexOf('{');
    final startArr = text.indexOf('[');
    int start;
    if (startObj < 0 && startArr < 0) return null;
    if (startObj < 0) {
      start = startArr;
    } else if (startArr < 0) {
      start = startObj;
    } else {
      start = startObj < startArr ? startObj : startArr;
    }
    final endObj = text.lastIndexOf('}');
    final endArr = text.lastIndexOf(']');
    final end = endObj > endArr ? endObj : endArr;
    if (end <= start) return null;
    try {
      return jsonDecode(text.substring(start, end + 1));
    } catch (_) {
      return null;
    }
  }

  static SmartAddAction? _parseAction(dynamic raw) {
    final s = raw?.toString().trim().toUpperCase();
    switch (s) {
      case 'NEW':
        return SmartAddAction.neu;
      case 'MERGE':
        return SmartAddAction.merge;
      case 'CONFLICT':
        return SmartAddAction.conflict;
      case 'SKIP':
        return SmartAddAction.skip;
      default:
        return null;
    }
  }

  /// Validate / degrade one decision against [candidateIds] (§12.6).
  ///
  /// [mergeableIds] defaults to [candidateIds]. MERGE/CONFLICT targets must be
  /// in that set so an assistant-scoped item cannot rewrite a global entry.
  /// [relatedIds] still filter against the full [candidateIds].
  static SmartAddDecision normalizeDecision(
    SmartAddDecision decision,
    Set<String> candidateIds, {
    Set<String>? mergeableIds,
  }) {
    var action = decision.action;
    var targetId = decision.targetId;
    var merged = decision.mergedContent;
    final related = [
      for (final id in decision.relatedIds)
        if (candidateIds.contains(id)) id,
    ];
    final mergeTargets = mergeableIds ?? candidateIds;

    if (action == SmartAddAction.merge || action == SmartAddAction.conflict) {
      if (targetId == null || !mergeTargets.contains(targetId)) {
        action = SmartAddAction.neu;
        targetId = null;
        merged = null;
      }
    }
    if (action == SmartAddAction.merge) {
      final mc = merged?.trim() ?? '';
      if (mc.isEmpty) {
        return const SmartAddDecision(
          action: SmartAddAction.skip,
          degraded: true,
        );
      }
    }
    return SmartAddDecision(
      action: action,
      targetId: targetId,
      mergedContent: merged,
      relatedIds: related,
      degraded: decision.degraded,
    );
  }

  /// Parse a per-item JSON response. Null → caller should degrade.
  static SmartAddDecision? parsePerItem(String response) {
    final decoded = extractJson(response);
    if (decoded is! Map) return null;
    final action = _parseAction(decoded['action']);
    if (action == null) return null;
    final relatedRaw = decoded['relatedIds'];
    final related = <String>[];
    if (relatedRaw is List) {
      for (final r in relatedRaw) {
        final id = r?.toString();
        if (id != null && id.isNotEmpty) related.add(id);
      }
    }
    final target = decoded['targetId']?.toString();
    final merged = decoded['mergedContent']?.toString();
    return SmartAddDecision(
      action: action,
      targetId: (target == null || target.isEmpty || target == 'null')
          ? null
          : target,
      mergedContent: merged,
      relatedIds: related,
    );
  }

  /// Parse batched JSON. Missing indexes are left null for degrade.
  static List<SmartAddDecision?>? parseBatch(String response, int count) {
    final decoded = extractJson(response);
    if (decoded is! Map) return null;
    final results = decoded['results'];
    if (results is! List) return null;

    final byIndex = <int, SmartAddDecision>{};
    for (final item in results) {
      if (item is! Map) continue;
      final map = item.cast<String, dynamic>();
      final index = map['index'];
      final idx = index is int ? index : int.tryParse(index?.toString() ?? '');
      if (idx == null || idx < 1 || idx > count) continue;
      final action = _parseAction(map['action']);
      if (action == null) continue;
      final relatedRaw = map['relatedIds'];
      final related = <String>[];
      if (relatedRaw is List) {
        for (final r in relatedRaw) {
          final id = r?.toString();
          if (id != null && id.isNotEmpty) related.add(id);
        }
      }
      final target = map['targetId']?.toString();
      byIndex[idx] = SmartAddDecision(
        action: action,
        targetId: (target == null || target.isEmpty || target == 'null')
            ? null
            : target,
        mergedContent: map['mergedContent']?.toString(),
        relatedIds: related,
      );
    }

    return [for (var i = 1; i <= count; i++) byIndex[i]];
  }

  /// Exact-duplicate → SKIP; else NEW (degraded path when no LLM / bad JSON).
  Future<SmartAddDecision> degradeDecision({
    required String? visibilityAssistantId,
    required MemoryType type,
    required String content,
  }) async {
    final exact = await chatRepository.findExactMemory(
      assistantId: visibilityAssistantId,
      type: type,
      contentNormalized: MemoryEntry.normalizeContent(content),
    );
    if (exact != null) {
      return SmartAddDecision(
        action: SmartAddAction.skip,
        targetId: exact.id,
        degraded: true,
      );
    }
    return const SmartAddDecision(action: SmartAddAction.neu, degraded: true);
  }

  /// Read an entry's current content, for trace before/after values only.
  Future<String?> _contentBefore(String? id) async {
    if (id == null) return null;
    try {
      final found = await chatRepository.memoriesByIds([id]);
      return found.isEmpty ? null : found.first.content;
    } catch (_) {
      return null;
    }
  }

  Future<SmartAddResult> applyDecision({
    required SmartAddItem item,
    required SmartAddDecision decision,
    required Set<String> candidateIds,
    required MemorySource source,
    MemoryTraceStep? traceStep,
    Set<String>? mergeableIds,
  }) async {
    final normalized = normalizeDecision(
      decision,
      candidateIds,
      mergeableIds: mergeableIds,
    );
    final typeLabel = MemoryEntry.typeToString(item.type);
    switch (normalized.action) {
      case SmartAddAction.skip:
        if (normalized.targetId != null &&
            (item.sources.isNotEmpty || item.validUntil != null)) {
          await repository.addSources(
            normalized.targetId!,
            item.sources,
            validUntil: item.validUntil,
            importance: item.importance,
          );
        }
        return SmartAddResult(
          action: SmartAddAction.skip,
          id: normalized.targetId,
          reason: normalized.degraded ? 'duplicate' : null,
        );
      case SmartAddAction.neu:
        final created = await repository.create(
          scope: item.scope,
          assistantId: item.scope == MemoryScope.assistant
              ? item.assistantId
              : null,
          type: item.type,
          content: item.content,
          source: source,
          evidenceKind: item.evidenceKind,
          importance: item.importance,
          userConfirmed: item.userConfirmed,
          userPinned: item.userPinned,
          validUntil: item.validUntil,
          sources: item.sources,
        );
        for (final rid in normalized.relatedIds) {
          await repository.linkBidirectional(created.id, rid);
        }
        traceStep?.addMutation(
          MemoryTraceMutation(
            kind: MemoryTraceMutationKind.memoryCreated,
            targetId: created.id,
            label: '$typeLabel · ${MemoryEntry.scopeToString(item.scope)}',
            after: created.content,
          ),
        );
        for (final rid in normalized.relatedIds) {
          traceStep?.addMutation(
            MemoryTraceMutation(
              kind: MemoryTraceMutationKind.memoryLinked,
              targetId: created.id,
              label: rid,
            ),
          );
        }
        return SmartAddResult(
          action: SmartAddAction.neu,
          id: created.id,
          content: created.content,
        );
      case SmartAddAction.merge:
        final before = traceStep == null
            ? null
            : await _contentBefore(normalized.targetId);
        final updated = await repository.updateContent(
          normalized.targetId!,
          normalized.mergedContent!.trim(),
        );
        if (updated != null &&
            (item.sources.isNotEmpty || item.validUntil != null)) {
          await repository.addSources(
            updated.id,
            item.sources,
            validUntil: item.validUntil,
            importance: item.importance,
          );
        }
        traceStep?.addMutation(
          MemoryTraceMutation(
            kind: MemoryTraceMutationKind.memoryMerged,
            targetId: updated?.id ?? normalized.targetId,
            label: typeLabel,
            before: before,
            after: updated?.content ?? normalized.mergedContent,
          ),
        );
        return SmartAddResult(
          action: SmartAddAction.merge,
          id: updated?.id ?? normalized.targetId,
          content: updated?.content ?? normalized.mergedContent,
        );
      case SmartAddAction.conflict:
        final oldId = normalized.targetId!;
        final before = traceStep == null ? null : await _contentBefore(oldId);
        final created = await repository.create(
          scope: item.scope,
          assistantId: item.scope == MemoryScope.assistant
              ? item.assistantId
              : null,
          type: item.type,
          content: item.content,
          source: source,
          evidenceKind: item.evidenceKind,
          importance: item.importance,
          userConfirmed: item.userConfirmed,
          userPinned: item.userPinned,
          validUntil: item.validUntil,
          sources: item.sources,
        );
        await repository.markSuperseded(
          oldId,
          created.id,
          allowProtected: true,
        );
        await repository.linkBidirectional(created.id, oldId);
        for (final rid in normalized.relatedIds) {
          if (rid == oldId) continue;
          await repository.linkBidirectional(created.id, rid);
        }
        traceStep?.addMutation(
          MemoryTraceMutation(
            kind: MemoryTraceMutationKind.memoryArchived,
            targetId: oldId,
            label: typeLabel,
            before: before,
          ),
        );
        traceStep?.addMutation(
          MemoryTraceMutation(
            kind: MemoryTraceMutationKind.memoryCreated,
            targetId: created.id,
            label: '$typeLabel · ${MemoryEntry.scopeToString(item.scope)}',
            after: created.content,
          ),
        );
        return SmartAddResult(
          action: SmartAddAction.conflict,
          id: created.id,
          content: created.content,
          reason: oldId,
        );
    }
  }

  Future<SmartAddDecision?> _ruleFirstDecision({
    required SmartAddItem item,
    required String visibilityAssistantId,
    required MemorySource source,
  }) async {
    final normalizedContent = MemoryEntry.normalizeContent(item.content);
    final exact = await chatRepository.findExactMemory(
      assistantId: visibilityAssistantId,
      type: item.type,
      contentNormalized: normalizedContent,
    );
    if (exact != null) {
      return SmartAddDecision(
        action: SmartAddAction.skip,
        targetId: exact.id,
        degraded: true,
      );
    }

    final replaces = item.replaces?.trim();
    if (replaces != null && replaces.isNotEmpty) {
      final target = await chatRepository.findExactMemory(
        assistantId: visibilityAssistantId,
        type: item.type,
        contentNormalized: MemoryEntry.normalizeContent(replaces),
      );
      if (target != null &&
          target.scope == item.scope &&
          target.assistantId == item.assistantId &&
          (!target.isProtected || source != MemorySource.extracted)) {
        return SmartAddDecision(
          action: SmartAddAction.conflict,
          targetId: target.id,
        );
      }
    }
    return null;
  }

  Future<List<MemoryEntry>> _overlappingCandidatesFor({
    required String? assistantId,
    required MemoryType type,
    required String newInfo,
  }) async {
    final tokens = MemoryTokenizer.tokenize(newInfo);
    if (tokens.isEmpty) return const [];
    final escaped = [for (final t in tokens) MemoryTokenizer.escapeLike(t)];
    return List<MemoryEntry>.of(
      await chatRepository.searchMemories(
        assistantId: assistantId,
        tokens: escaped,
        type: type,
        matchAll: false,
        limit: candidateLimit,
      ),
    );
  }

  /// Run Smart Add for a single item (`memory_update` / perItem mode).
  Future<SmartAddResult> addOne({
    required SmartAddItem item,
    required String visibilityAssistantId,
    required MemorySource source,
    required MemoryPromptLang lang,
    Future<String> Function(String prompt)? llmCall,
    String? overrideZh,
    String? overrideEn,
    MemoryTraceStep? traceStep,
  }) async {
    // Rule-first short-circuit: exact duplicate (merges sources) or explicit replaces.
    final ruled = await _ruleFirstDecision(
      item: item,
      visibilityAssistantId: visibilityAssistantId,
      source: source,
    );
    if (ruled != null) {
      return applyDecision(
        item: item,
        decision: ruled,
        candidateIds: {if (ruled.targetId != null) ruled.targetId!},
        mergeableIds: {if (ruled.targetId != null) ruled.targetId!},
        source: source,
        traceStep: traceStep,
      );
    }

    final overlapping = await _overlappingCandidatesFor(
      assistantId: visibilityAssistantId,
      type: item.type,
      newInfo: item.content,
    );
    if (overlapping.isEmpty) {
      return applyDecision(
        item: item,
        decision: const SmartAddDecision(action: SmartAddAction.neu),
        candidateIds: const <String>{},
        mergeableIds: const <String>{},
        source: source,
        traceStep: traceStep,
      );
    }

    final candidates = overlapping;
    final candidateIds = {for (final e in candidates) e.id};
    final mergeableIds = {
      for (final e in candidates)
        if (e.scope == item.scope &&
            e.assistantId == item.assistantId &&
            (source != MemorySource.extracted || !e.isProtected))
          e.id,
    };

    SmartAddDecision decision;
    if (llmCall == null) {
      decision = await degradeDecision(
        visibilityAssistantId: visibilityAssistantId,
        type: item.type,
        content: item.content,
      );
    } else {
      final prompt = buildPerItemPrompt(
        lang: lang,
        type: item.type,
        newInfo: item.content,
        entriesText: formatEntriesPerItem(candidates),
        overrideZh: overrideZh,
        overrideEn: overrideEn,
      );
      traceStep?.appendPrompt(prompt);
      try {
        final raw = await llmCall(prompt);
        traceStep?.appendResponse(raw);
        final parsed = parsePerItem(raw);
        decision =
            parsed ??
            await degradeDecision(
              visibilityAssistantId: visibilityAssistantId,
              type: item.type,
              content: item.content,
            );
      } catch (e) {
        traceStep?.appendResponse('<request failed> $e');
        decision = await degradeDecision(
          visibilityAssistantId: visibilityAssistantId,
          type: item.type,
          content: item.content,
        );
      }
    }

    return applyDecision(
      item: item,
      decision: decision,
      candidateIds: candidateIds,
      mergeableIds: mergeableIds,
      source: source,
      traceStep: traceStep,
    );
  }

  /// Run Smart Add for multiple items (batched or perItem).
  ///
  /// Returns results in the same order as [items], plus whether any identity
  /// NEW/MERGE/CONFLICT occurred.
  Future<({List<SmartAddResult> results, bool identityChanged})> addMany({
    required List<SmartAddItem> items,
    required String visibilityAssistantId,
    required MemorySource source,
    required MemoryPromptLang lang,
    required MemorySmartAddMode mode,
    Future<String> Function(String prompt)? llmCall,
    String? perItemOverrideZh,
    String? perItemOverrideEn,
    String? batchOverrideZh,
    String? batchOverrideEn,
    MemoryTraceStep? traceStep,
  }) async {
    if (items.isEmpty) {
      return (results: <SmartAddResult>[], identityChanged: false);
    }

    if (mode == MemorySmartAddMode.perItem || llmCall == null) {
      final results = <SmartAddResult>[];
      var identityChanged = false;
      for (final item in items) {
        final r = await addOne(
          item: item,
          visibilityAssistantId: visibilityAssistantId,
          source: source,
          lang: lang,
          llmCall: llmCall,
          overrideZh: perItemOverrideZh,
          overrideEn: perItemOverrideEn,
          traceStep: traceStep,
        );
        results.add(r);
        if (item.type == MemoryType.identity &&
            (r.action == SmartAddAction.neu ||
                r.action == SmartAddAction.merge ||
                r.action == SmartAddAction.conflict)) {
          identityChanged = true;
        }
      }
      return (results: results, identityChanged: identityChanged);
    }

    // Rule-first batched path: only send genuine overlapping candidates to LLM.
    final perItemCandidates = <List<MemoryEntry>>[];
    final perItemRuleTargets = <String?>[];
    final union = <String, MemoryEntry>{};
    final decisions = <SmartAddDecision?>[];

    for (final item in items) {
      final ruled = await _ruleFirstDecision(
        item: item,
        visibilityAssistantId: visibilityAssistantId,
        source: source,
      );
      if (ruled != null) {
        perItemCandidates.add(const []);
        perItemRuleTargets.add(ruled.targetId);
        decisions.add(ruled);
        continue;
      }
      final overlapping = await _overlappingCandidatesFor(
        assistantId: visibilityAssistantId,
        type: item.type,
        newInfo: item.content,
      );
      if (overlapping.isEmpty) {
        perItemCandidates.add(const []);
        perItemRuleTargets.add(null);
        decisions.add(const SmartAddDecision(action: SmartAddAction.neu));
        continue;
      }
      perItemCandidates.add(overlapping);
      perItemRuleTargets.add(null);
      for (final e in overlapping) {
        union[e.id] = e;
      }
      decisions.add(null);
    }

    final needLlm = decisions.any((d) => d == null);
    List<SmartAddDecision?>? batchParsed;
    if (needLlm) {
      final pendingItems = <SmartAddItem>[];
      final pendingIndexes = <int>[];
      for (var i = 0; i < items.length; i++) {
        if (decisions[i] != null) continue;
        pendingItems.add(items[i]);
        pendingIndexes.add(i);
      }
      final prompt = buildBatchPrompt(
        lang: lang,
        itemsText: formatItemsText(pendingItems),
        entriesText: formatEntriesBatched(union.values.toList(growable: false)),
        overrideZh: batchOverrideZh,
        overrideEn: batchOverrideEn,
      );
      traceStep?.appendPrompt(prompt);
      try {
        final raw = await llmCall(prompt);
        traceStep?.appendResponse(raw);
        batchParsed = parseBatch(raw, pendingItems.length);
        if (batchParsed == null) {
          for (var j = 0; j < pendingIndexes.length; j++) {
            final idx = pendingIndexes[j];
            decisions[idx] = await degradeDecision(
              visibilityAssistantId: visibilityAssistantId,
              type: items[idx].type,
              content: items[idx].content,
            );
          }
        } else {
          for (var j = 0; j < pendingIndexes.length; j++) {
            final idx = pendingIndexes[j];
            final parsed = batchParsed[j];
            decisions[idx] =
                parsed ??
                await degradeDecision(
                  visibilityAssistantId: visibilityAssistantId,
                  type: items[idx].type,
                  content: items[idx].content,
                );
          }
        }
      } catch (e) {
        traceStep?.appendResponse('<request failed> $e');
        for (final idx in pendingIndexes) {
          decisions[idx] = await degradeDecision(
            visibilityAssistantId: visibilityAssistantId,
            type: items[idx].type,
            content: items[idx].content,
          );
        }
      }
    }

    final results = <SmartAddResult>[];
    var identityChanged = false;
    for (var i = 0; i < items.length; i++) {
      final item = items[i];
      final ruleTarget = perItemRuleTargets[i];
      final candidateIds = ruleTarget != null
          ? <String>{ruleTarget}
          : {for (final e in perItemCandidates[i]) e.id};
      final mergeableIds = ruleTarget != null
          ? <String>{ruleTarget}
          : {
              for (final e in perItemCandidates[i])
                if (e.scope == item.scope &&
                    e.assistantId == item.assistantId &&
                    (source != MemorySource.extracted || !e.isProtected))
                  e.id,
            };
      final decision =
          decisions[i] ??
          await degradeDecision(
            visibilityAssistantId: visibilityAssistantId,
            type: item.type,
            content: item.content,
          );
      final result = await applyDecision(
        item: item,
        decision: decision,
        candidateIds: candidateIds,
        mergeableIds: mergeableIds,
        source: source,
        traceStep: traceStep,
      );
      results.add(result);
      if (item.type == MemoryType.identity &&
          (result.action == SmartAddAction.neu ||
              result.action == SmartAddAction.merge ||
              result.action == SmartAddAction.conflict)) {
        identityChanged = true;
      }
    }
    return (results: results, identityChanged: identityChanged);
  }

  /// Resolve write scope for a Writer item under [policy].
  static MemoryScope resolveScopeForExtracted({
    required MemoryWriteScope policy,
    required String? scopeAttr,
  }) {
    return MemoryTools.resolveWriteScope(policy, scopeAttr);
  }
}
