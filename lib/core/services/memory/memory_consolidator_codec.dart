import 'dart:convert';

import 'package:uuid/uuid.dart';

import '../../models/adaptive_memory.dart';
import '../../models/memory_entry.dart';
import 'memory_consolidator.dart' show ConsolidateMode;
import 'memory_prompts.dart';
import 'memory_tokenizer.dart';

/// Pure prompt builder, tolerant JSON parser, and rejected-claim matcher for
/// [MemoryConsolidator]. No database or network I/O.
abstract final class MemoryConsolidatorCodec {
  MemoryConsolidatorCodec._();

  static const int maxActiveContexts = 3;
  static const Uuid _uuid = Uuid();
  static final RegExp _jsonFence = RegExp(
    r'```(?:json)?\s*([\s\S]*?)```',
    caseSensitive: false,
  );

  static String buildPrompt({
    required MemoryPromptLang lang,
    required MemoryScope scope,
    required ConsolidateMode mode,
    required List<MemoryEntry> memories,
    required UserKnowledgeSnapshot previous,
    UserKnowledgeSnapshot? globalReadOnly,
    List<RecentActivity> recentActivities = const <RecentActivity>[],
    required DateTime now,
    String? overrideZh,
    String? overrideEn,
  }) {
    final zh = lang == MemoryPromptLang.zh;
    final candidate = (zh ? overrideZh : overrideEn)?.trim();
    final template = (candidate != null && candidate.isNotEmpty)
        ? candidate
        : MemoryPrompts.consolidateFor(lang);
    final utc = now.toUtc();
    final currentDate =
        '${utc.year.toString().padLeft(4, '0')}-'
        '${utc.month.toString().padLeft(2, '0')}-'
        '${utc.day.toString().padLeft(2, '0')}';

    final globalBlock =
        scope == MemoryScope.assistant &&
            globalReadOnly != null &&
            globalReadOnly.hasClaims
        ? (zh
              ? '\n## 全局认知（只读参考，请勿重复，仅输出当前助手独有增量）\n${_summarizeSnapshot(globalReadOnly)}'
              : '\n## Global knowledge (read-only; do NOT repeat, output assistant-specific deltas only)\n${_summarizeSnapshot(globalReadOnly)}')
        : '';

    final rejectedText = previous.rejectedClaims.isEmpty
        ? (zh ? '（无）' : '(none)')
        : previous.rejectedClaims.map((r) => '- ${r.text}').join('\n');

    final currentText = mode == ConsolidateMode.fullRebuild || previous.isEmpty
        ? (zh ? '（无 — 完整重建）' : '(none — full rebuild)')
        : jsonEncode({
            'sections': previous.sections
                .map((s) => s.toPayload())
                .toList(growable: false),
            'activeContexts': previous.activeContexts
                .map((c) => c.toPayload())
                .toList(growable: false),
          });

    final memoriesText = [
      for (final e in memories)
        '[${e.id} | ${zh ? '对话数' : 'conversations'}=${e.distinctConversationCount} | '
            '${MemoryEntry.typeToString(e.type)} | ${e.evidenceKind.name}] ${e.content}',
    ].join('\n');

    final activitiesText = recentActivities.isEmpty
        ? (zh ? '（无）' : '(none)')
        : [
            for (final a in recentActivities)
              '- ${a.topic}${a.currentTask != null ? ' (${a.currentTask})' : ''}',
          ].join('\n');

    return template
        .replaceAll('{{currentDate}}', currentDate)
        .replaceAll(
          '{{mode}}',
          mode == ConsolidateMode.fullRebuild ? 'full_rebuild' : 'incremental',
        )
        .replaceAll('{{scope}}', MemoryEntry.scopeToString(scope))
        .replaceAll('{{globalReadOnlyContext}}', globalBlock)
        .replaceAll('{{rejectedClaims}}', rejectedText)
        .replaceAll('{{currentKnowledge}}', currentText)
        .replaceAll('{{memories}}', memoriesText)
        .replaceAll('{{recentActivities}}', activitiesText);
  }

  static String _summarizeSnapshot(UserKnowledgeSnapshot snap) => [
    for (final s in snap.sections)
      for (final c in s.claims) '- [${s.key.wireName}] ${c.text}',
  ].join('\n');

  /// Tolerant pure parser validating every claim individually against
  /// [validMemories] and [rejectedClaims].
  static ({
    List<KnowledgeSection> sections,
    List<ActiveContextItem> activeContexts,
    int droppedClaims,
  })?
  parseResponse({
    required String raw,
    required MemoryScope scope,
    String? assistantId,
    required List<MemoryEntry> validMemories,
    required List<RejectedKnowledgeClaim> rejectedClaims,
    UserKnowledgeSnapshot? previousSnapshot,
    required DateTime now,
  }) {
    final jsonText = _extractSingleJsonObject(raw.trim());
    if (jsonText == null) return null;
    final Object? decoded;
    try {
      decoded = jsonDecode(jsonText);
    } on FormatException {
      return null;
    }
    if (decoded is! Map) return null;

    final map = decoded.map((k, v) => MapEntry(k.toString(), v));
    final byId = {for (final m in validMemories) m.id: m};
    final priorIdByText = <String, String>{
      if (previousSnapshot != null)
        for (final c in previousSnapshot.allClaims)
          MemoryEntry.normalizeContent(c.text): c.id,
    };

    var dropped = 0;
    final sections = <KnowledgeSection>[];
    final seenSectionKeys = <KnowledgeSectionKey>{};
    if (map['sections'] is List) {
      for (final rawSection in map['sections'] as List) {
        if (rawSection is! Map) continue;
        final secMap = rawSection.map((k, v) => MapEntry(k.toString(), v));
        final key = KnowledgeSectionKey.tryFromWireName(
          (secMap['key'] ?? '').toString().trim(),
        );
        if (key == null || !seenSectionKeys.add(key)) continue;
        final rawClaims = secMap['claims'];
        if (rawClaims is! List) continue;
        final claims = <KnowledgeClaim>[];
        for (final rawClaim in rawClaims) {
          if (rawClaim is! Map) {
            dropped++;
            continue;
          }
          final cMap = rawClaim.map((k, v) => MapEntry(k.toString(), v));
          final text = (cMap['text'] ?? '').toString().trim();
          if (text.isEmpty) {
            dropped++;
            continue;
          }
          final rawIds = cMap['sourceMemoryIds'];
          final validIds = <String>[
            if (rawIds is List)
              for (final id in rawIds)
                if (id is String && byId.containsKey(id.trim())) id.trim(),
          ];
          if (validIds.isEmpty || _matchesRejected(text, rejectedClaims)) {
            dropped++;
            continue;
          }
          final allObserved = validIds.every(
            (id) => byId[id]!.evidenceKind == MemoryEvidenceKind.observed,
          );
          final parsedKind = KnowledgeEvidenceKind.fromString(
            cMap['evidenceKind'] as String?,
          );
          final evidenceKind = allObserved
              ? KnowledgeEvidenceKind.observed
              : parsedKind;
          final norm = MemoryEntry.normalizeContent(text);
          final id =
              priorIdByText[norm] ??
              'clm_${_uuid.v4().replaceAll('-', '').substring(0, 8)}';
          final when = (cMap['when'] as String?)?.trim();
          final exceptions = <String>[
            if (cMap['exceptions'] is List)
              for (final ex in cMap['exceptions'] as List)
                if (ex is String && ex.trim().isNotEmpty) ex.trim(),
          ];
          claims.add(
            KnowledgeClaim(
              id: id,
              text: text,
              evidenceKind: evidenceKind,
              sourceMemoryIds: validIds.toSet().toList(growable: false),
              when: when == null || when.isEmpty ? null : when,
              exceptions: exceptions,
              updatedAt: now,
            ),
          );
        }
        if (claims.isNotEmpty) {
          sections.add(KnowledgeSection(key: key, claims: claims));
        }
      }
    }

    final activeContexts = <ActiveContextItem>[];
    if (map['activeContexts'] is List) {
      for (final rawCtx in (map['activeContexts'] as List).take(
        maxActiveContexts,
      )) {
        if (rawCtx is! Map) continue;
        final ctxMap = rawCtx.map((k, v) => MapEntry(k.toString(), v));
        final topic = (ctxMap['topic'] ?? '').toString().trim();
        final description = (ctxMap['description'] ?? '').toString().trim();
        if (topic.isEmpty || description.isEmpty) continue;
        final rawIds = ctxMap['sourceMemoryIds'];
        final validIds = <String>[
          if (rawIds is List)
            for (final id in rawIds)
              if (id is String && byId.containsKey(id.trim())) id.trim(),
        ];
        final convoIds = <String>{
          for (final id in validIds)
            for (final ref in byId[id]!.sources)
              if (ref.conversationId?.trim() case final cid?
                  when cid.isNotEmpty)
                cid,
        };
        activeContexts.add(
          ActiveContextItem(
            id: 'ctx_${_uuid.v4().replaceAll('-', '').substring(0, 8)}',
            topic: topic,
            description: description,
            currentState: (ctxMap['currentState'] as String?)?.trim(),
            decisions: [
              if (ctxMap['decisions'] is List)
                for (final d in ctxMap['decisions'] as List)
                  if (d is String && d.trim().isNotEmpty) d.trim(),
            ],
            openQuestions: [
              if (ctxMap['openQuestions'] is List)
                for (final q in ctxMap['openQuestions'] as List)
                  if (q is String && q.trim().isNotEmpty) q.trim(),
            ],
            sourceMemoryIds: validIds.toSet().toList(growable: false),
            sourceConversationIds: convoIds.toList(growable: false),
            lastActiveAt: now,
            status: ActiveContextStatus.fromString(ctxMap['status'] as String?),
          ),
        );
      }
    }

    return (
      sections: List<KnowledgeSection>.unmodifiable(sections),
      activeContexts: List<ActiveContextItem>.unmodifiable(activeContexts),
      droppedClaims: dropped,
    );
  }

  static bool _matchesRejected(
    String candidate,
    List<RejectedKnowledgeClaim> rejected,
  ) {
    if (rejected.isEmpty) return false;
    final norm = MemoryEntry.normalizeContent(candidate);
    final candTokens = MemoryTokenizer.tokenize(candidate).toSet();
    for (final rej in rejected) {
      final rejNorm = MemoryEntry.normalizeContent(rej.text);
      if (norm == rejNorm) return true;
      if (candTokens.isEmpty) continue;
      final rejTokens = MemoryTokenizer.tokenize(rej.text).toSet();
      if (rejTokens.isEmpty) continue;
      final overlap = candTokens.intersection(rejTokens).length;
      final union = candTokens.union(rejTokens).length;
      final minLen = candTokens.length < rejTokens.length
          ? candTokens.length
          : rejTokens.length;
      if (union > 0 && overlap / union >= 0.75) return true;
      if (minLen > 0 && overlap / minLen >= 0.75) return true;
    }
    return false;
  }

  static String? _extractSingleJsonObject(String text) {
    if (text.isEmpty) return null;
    final fence = _jsonFence.firstMatch(text);
    final candidate = fence != null ? fence.group(1)!.trim() : text;
    final start = candidate.indexOf('{');
    final end = candidate.lastIndexOf('}');
    if (start < 0 || end <= start) return null;
    return candidate.substring(start, end + 1);
  }
}
