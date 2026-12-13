import 'dart:convert';

import '../../../utils/utf16_safe_cut.dart';
import '../../models/adaptive_memory.dart';
import '../../models/memory_entry.dart';
import 'memory_block_builder.dart';
import 'memory_tokenizer.dart';

class MemoryContextResult {
  const MemoryContextResult({
    required this.stableBlock,
    required this.dynamicBlock,
    required this.stableHash,
    required this.dynamicHash,
    required this.estimatedTokens,
    required this.includedMemoryIds,
    required this.includedConversationIds,
    required this.omittedReasons,
  });
  final String stableBlock;
  final String dynamicBlock;
  final String stableHash;
  final String? dynamicHash;
  final int estimatedTokens;
  final List<String> includedMemoryIds;
  final List<String> includedConversationIds;
  final List<String> omittedReasons;
}

/// Pure local selection. Inputs have already passed repository authorization;
/// this class cannot enable history access or fetch any additional evidence.
abstract final class MemoryContextComposer {
  static int tokenEstimate(String text) {
    var units = 0;
    for (final rune in text.runes) {
      units += rune < 128 ? 1 : 4;
    }
    return (units + 3) ~/ 4;
  }

  static int budgetFor(int contextLimit, int available) {
    final ceiling = contextLimit <= 8192
        ? 800
        : contextLimit <= 16384
        ? 1300
        : contextLimit <= 32768
        ? 2000
        : 3000;
    return available.clamp(0, ceiling);
  }

  static bool hasContinuationReference(String text) => RegExp(
    r'刚刚|上次|继续之前|那个方案|之前那个|接着|\b(continue|previous|last time|earlier)\b',
    caseSensitive: false,
  ).hasMatch(text);

  /// Never put raw credentials, large code/logs, or obvious sensitive snippets
  /// into cross-conversation continuity. This is a conservative local filter,
  /// not a claim that arbitrary natural-language secrets can be detected.
  static String? safeSnippet(String text) {
    if (RegExp(
          r'```|-----BEGIN|\b(?:sk-|ghp_|github_pat_|AKIA)[A-Za-z0-9_\-]+|(?:api[_ -]?key|password|token|密码|密钥)\s*[:=：]|\b(?:diagnosis|medical record)\b|病历|诊断|身份证|银行卡',
          caseSensitive: false,
        ).hasMatch(text) ||
        text.split('\n').length > 8) {
      return null;
    }
    final trimmed = text.trim();
    if (trimmed.isEmpty) return null;
    return trimmed.substring(
      0,
      utf16SafeHeadEnd(trimmed, trimmed.length.clamp(0, 280)),
    );
  }

  static MemoryContextResult compose({
    required String profileBlock,
    required List<KnowledgeClaim> knowledge,
    required List<MemoryEntry> memories,
    required List<RecentActivity> activities,
    required Map<String, List<String>> userClues,
    required String userMessage,
    required String conversationId,
    required DateTime now,
    int modelContextLimit = 32768,
    int availableInputBudget = 2000,
    int maxItems = 12,
    Set<MemoryType> fullInjectionTypes = const {},
  }) {
    final budget = budgetFor(modelContextLimit, availableInputBudget);
    final stable = <String>[];
    final dynamic = <String>[];
    final memoryIds = <String>{};
    final conversationIds = <String>[];
    final omitted = <String>[];
    var used = 0;
    bool add(String block, List<String> target, {int? ceiling}) {
      if (block.isEmpty) return false;
      final cost = tokenEstimate(block) + 2;
      if (used + cost > (ceiling ?? budget)) {
        omitted.add('budget');
        return false;
      }
      target.add(block);
      used += cost;
      return true;
    }

    // Whole records only: no cut-off negative constraint or half XML element.
    add(profileBlock, stable);
    final eligible = memories
        .where(
          (memory) =>
              memory.status == MemoryStatus.active &&
              memory.metadata.usableAt(now) &&
              memory.metadata.hasStableObservation,
        )
        .toList();
    final constraints = eligible
        .where(
          (memory) =>
              memory.metadata.userPinned ||
              memory.metadata.importance != MemoryImportance.normal ||
              memory.type == MemoryType.instruction,
        )
        .toList();
    for (final memory in constraints) {
      if (add(
        '<user_preferences>${MemoryBlockBuilder.escape(memory.content)}</user_preferences>',
        stable,
      )) {
        memoryIds.add(memory.id);
      }
    }
    // Reserve room for query-dependent P2 evidence without making the stable
    // prefix depend on the current query or recent activity. P1 records above
    // may consume this room; ordinary knowledge and fallback facts may not.
    final dynamicReserve = (budget * 35 ~/ 100).clamp(0, budget - used);
    final stableCeiling = budget - dynamicReserve;
    for (final claim in knowledge) {
      if (claim.section == KnowledgeClaim.activeContextSection) continue;
      if (add(
        '<user_knowledge section="${claim.section}">${MemoryBlockBuilder.escape(claim.text)}</user_knowledge>',
        stable,
        ceiling: stableCeiling,
      )) {
        memoryIds.addAll(claim.sourceRevisions.keys);
      }
    }
    final activeSources = {
      for (final claim in knowledge)
        if (claim.section == KnowledgeClaim.activeContextSection)
          ...claim.sourceRevisions.keys,
    };
    final unabsorbed =
        eligible
            .where(
              (memory) =>
                  !memoryIds.contains(memory.id) &&
                  !activeSources.contains(memory.id),
            )
            .toList()
          ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    // Sparse/legacy users still get useful factual fallback, but not their
    // entire unbounded historical database on every request.
    final fallbackCounts = <MemoryType, int>{};
    for (final memory in unabsorbed) {
      if (!fullInjectionTypes.contains(memory.type) &&
          (fallbackCounts[memory.type] ?? 0) >= maxItems) {
        continue;
      }
      if (knowledge.any(
            (claim) => claim.section != KnowledgeClaim.activeContextSection,
          ) &&
          !fullInjectionTypes.contains(memory.type) &&
          memory.metadata.importance == MemoryImportance.normal &&
          !memory.metadata.userConfirmed &&
          !memory.metadata.userPinned) {
        continue;
      }
      if (add(
        '<user_memory type="${MemoryEntry.typeToString(memory.type)}">${MemoryBlockBuilder.escape(memory.content)}</user_memory>',
        stable,
        ceiling: stableCeiling,
      )) {
        memoryIds.add(memory.id);
        fallbackCounts.update(
          memory.type,
          (count) => count + 1,
          ifAbsent: () => 1,
        );
      }
    }
    final tokens = MemoryTokenizer.tokenize(userMessage);
    int overlap(String text) =>
        tokens.where(text.toLowerCase().contains).length;
    // Current-question facts precede supplemental activity detail (P2 > P4).
    final relevant =
        eligible
            .where(
              (memory) =>
                  !memoryIds.contains(memory.id) && overlap(memory.content) > 0,
            )
            .toList()
          ..sort((a, b) => overlap(b.content).compareTo(overlap(a.content)));
    for (final memory in relevant.take(5)) {
      if (add(
        '<relevant_memory>${MemoryBlockBuilder.escape(memory.content)}</relevant_memory>',
        dynamic,
      )) {
        memoryIds.add(memory.id);
      }
    }
    final continuation = hasContinuationReference(userMessage);
    for (final claim in knowledge.where(
      (claim) => claim.section == KnowledgeClaim.activeContextSection,
    )) {
      if (!continuation && overlap(claim.text) == 0) continue;
      if (add(
        '<active_context>${MemoryBlockBuilder.escape(claim.text)}</active_context>',
        dynamic,
      )) {
        memoryIds.addAll(claim.sourceRevisions.keys);
      }
    }
    final candidates = activities
        .where(
          (activity) =>
              !activity.excluded &&
              activity.conversationId != conversationId &&
              !activity.updatedAt.isAfter(now) &&
              !activity.updatedAt.isBefore(
                now.subtract(const Duration(days: 7)),
              ),
        )
        .toList();
    String topicText(RecentActivity activity) => [
      activity.topic,
      activity.currentTask ?? '',
      ...activity.decisions,
      ...activity.openQuestions,
      ...?userClues[activity.conversationId],
    ].join(' ');
    candidates.sort((a, b) {
      final relevant = overlap(topicText(b)).compareTo(overlap(topicText(a)));
      return relevant != 0 ? relevant : b.updatedAt.compareTo(a.updatedAt);
    });
    for (final activity in candidates.take(5)) {
      if (conversationIds.length >= 3) break;
      if (!continuation && overlap(topicText(activity)) == 0) continue;
      final clues = (userClues[activity.conversationId] ?? const <String>[])
          .take(2)
          .map(safeSnippet)
          .whereType<String>()
          .toList();
      final topic = safeSnippet(activity.topic);
      if (topic == null && clues.isEmpty) {
        omitted.add('sensitive_activity');
        continue;
      }
      final block =
          '<recent_activity>${MemoryBlockBuilder.escape(jsonEncode({'conversationId': activity.conversationId, 'topic': topic, if (activity.summarizedRevision != null) 'currentTask': safeSnippet(activity.currentTask ?? ''), if (activity.summarizedRevision != null) 'decisions': activity.decisions.map(safeSnippet).whereType<String>().take(5).toList(), if (activity.summarizedRevision != null) 'openQuestions': activity.openQuestions.map(safeSnippet).whereType<String>().take(5).toList(), 'userClues': clues}))}</recent_activity>';
      if (add(block, dynamic)) conversationIds.add(activity.conversationId);
    }
    final stableBlock = stable.join('\n');
    final dynamicBlock = dynamic.join('\n');
    return MemoryContextResult(
      stableBlock: stableBlock,
      dynamicBlock: dynamicBlock,
      stableHash: MemoryBlockBuilder.hashBlocks(stableBlock, ''),
      dynamicHash: dynamicBlock.isEmpty
          ? null
          : MemoryBlockBuilder.hashBlocks('', dynamicBlock),
      estimatedTokens: used,
      includedMemoryIds: memoryIds.toList(),
      includedConversationIds: conversationIds,
      omittedReasons: omitted.toSet().toList(),
    );
  }
}
