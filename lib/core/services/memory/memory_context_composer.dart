import 'dart:convert';
import 'dart:math' as math;

import 'package:crypto/crypto.dart';

import '../../models/adaptive_memory.dart';
import '../../models/memory_entry.dart';
import '../../models/user_profile_field.dart';
import 'memory_block_builder.dart';
import 'memory_prompts.dart';
import 'memory_tokenizer.dart';
import 'recent_continuity_service.dart';

/// Result of composing the prompt-cacheable stable memory prefix.
class StableMemoryComposition {
  const StableMemoryComposition({
    required this.prefix,
    required this.hash,
    required this.isEmpty,
    required this.includedMemoryIds,
    required this.estimatedTokens,
    required this.usedAdaptiveLayout,
  });

  final String prefix;
  final String hash;
  final bool isEmpty;
  final Set<String> includedMemoryIds;
  final int estimatedTokens;
  final bool usedAdaptiveLayout;
}

/// Composes the 4-layer ChatGPT-style personal cognition context with
/// adaptive token budgeting, separating:
/// - Stable frozen prefix (`<user_profile>`, `<user_knowledge>`,
///   `<active_context>`, `<user_instructions>`) — prompt-cache safe.
/// - Ephemeral dynamic context (`<recent_activity>`, `<relevant_memories>`) —
///   attached on the outbound current user turn only.
abstract final class MemoryContextComposer {
  MemoryContextComposer._();

  static const int maxActiveContextItems = 3;
  static const int maxRelevantMemories = 8;

  /// Lightweight token estimate accounting for denser CJK tokenization.
  static int estimateTokens(String text) {
    if (text.isEmpty) return 0;
    var cjk = 0;
    var other = 0;
    for (final rune in text.runes) {
      if ((rune >= 0x4E00 && rune <= 0x9FFF) ||
          (rune >= 0x3400 && rune <= 0x4DBF) ||
          (rune >= 0x3000 && rune <= 0x303F) ||
          (rune >= 0x3040 && rune <= 0x30FF) ||
          (rune >= 0xAC00 && rune <= 0xD7AF) ||
          (rune >= 0xFF00 && rune <= 0xFFEF)) {
        cjk++;
      } else {
        other++;
      }
    }
    return (cjk * 0.75 + other / 4.0).ceil();
  }

  /// Adaptive shared token budget scaled to the model's context window and
  /// clamped to at most 25% of [availableInputBudget] when known.
  static int adaptiveTokenBudget(
    int? contextWindow, {
    int? availableInputBudget,
  }) {
    final base = switch (contextWindow) {
      null => 2000,
      <= 8192 => 800,
      <= 16384 => 1300,
      <= 32768 => 2000,
      <= 65536 => 2800,
      _ => 3500,
    };
    if (availableInputBudget == null) return base;
    final cap = (availableInputBudget * 0.25).floor().clamp(0, base);
    return math.min(base, cap);
  }

  static bool isInstructionLike(MemoryEntry e) =>
      e.type == MemoryType.instruction ||
      e.userPinned ||
      e.importance == MemoryImportance.critical ||
      e.evidenceKind == MemoryEvidenceKind.requested;

  /// Composes the stable, frozen-cache-friendly memory prefix.
  static StableMemoryComposition composeStable({
    required List<UserProfileField> profileFields,
    required bool includeUserProfile,
    required List<MemoryEntry> visibleMemories,
    required UserKnowledgeSnapshot? globalKnowledge,
    required UserKnowledgeSnapshot? assistantKnowledge,
    required MemoryPromptLang lang,
    required int maxItemsPerLegacyType,
    Set<MemoryType> fullInjectionTypes = const <MemoryType>{},
    int? contextWindow,
    int? availableInputBudget,
    DateTime? now,
  }) {
    final utcNow = (now ?? DateTime.now()).toUtc();
    final dayFloor = DateTime.utc(utcNow.year, utcNow.month, utcNow.day);

    final activeMemories = visibleMemories
        .where(
          (e) => e.status == MemoryStatus.active && !e.isExpiredAt(dayFloor),
        )
        .toList(growable: false);

    final hasGlobalKnowledge =
        globalKnowledge != null && !globalKnowledge.isEmpty;
    final hasAssistantKnowledge =
        assistantKnowledge != null && !assistantKnowledge.isEmpty;

    final profileBlock = includeUserProfile
        ? MemoryBlockBuilder.buildProfileBlock(
            fields: profileFields,
            lang: lang,
          )
        : '';
    final hasProfileContent = profileFields.any(
      (f) => f.value.trim().isNotEmpty,
    );

    // Cold-start / official Kelivo upgrade fallback: preserve exact v1 block format.
    if (!hasGlobalKnowledge && !hasAssistantKnowledge) {
      final totals = <MemoryType, int>{};
      for (final entry in activeMemories) {
        totals.update(entry.type, (c) => c + 1, ifAbsent: () => 1);
      }
      final memoryBlock = MemoryBlockBuilder.buildMemoryBlock(
        visible: activeMemories,
        totalByType: totals,
        lang: lang,
        maxItems: maxItemsPerLegacyType,
        fullInjectionTypes: fullInjectionTypes,
      );
      final prefix = MemoryBlockBuilder.buildFullSnapshotPrefix(
        profileBlock,
        memoryBlock,
        lang,
      );
      return StableMemoryComposition(
        prefix: prefix,
        hash: MemoryBlockBuilder.hashBlocks(profileBlock, memoryBlock),
        isEmpty: activeMemories.isEmpty && !hasProfileContent,
        includedMemoryIds: {for (final e in activeMemories) e.id},
        estimatedTokens: estimateTokens(prefix),
        usedAdaptiveLayout: false,
      );
    }

    // Adaptive ChatGPT-style mode: profile + knowledge + active context + instructions.
    final totalBudget = adaptiveTokenBudget(
      contextWindow,
      availableInputBudget: availableInputBudget,
    );
    final stableBudget = (totalBudget * 0.70).floor();

    final instructions =
        activeMemories.where(isInstructionLike).toList(growable: false)..sort((
          a,
          b,
        ) {
          final byPin = (b.userPinned ? 1 : 0).compareTo(a.userPinned ? 1 : 0);
          if (byPin != 0) return byPin;
          final byImp = _importanceRank(
            b.importance,
          ).compareTo(_importanceRank(a.importance));
          if (byImp != 0) return byImp;
          final byUpdated = b.updatedAt.compareTo(a.updatedAt);
          if (byUpdated != 0) return byUpdated;
          return a.id.compareTo(b.id);
        });

    var keptGlobal = _stripExpiredSnapshot(globalKnowledge, dayFloor);
    var keptAssistant = _stripExpiredSnapshot(assistantKnowledge, dayFloor);
    var activeContexts = <ActiveContextItem>[
      for (final item in [
        ...?keptGlobal?.activeContexts,
        ...?keptAssistant?.activeContexts,
      ])
        if (item.status != ActiveContextStatus.completed) item,
    ]..sort((a, b) => b.lastActiveAt.compareTo(a.lastActiveAt));
    if (activeContexts.length > maxActiveContextItems) {
      activeContexts = activeContexts.sublist(0, maxActiveContextItems);
    }

    final instructionsBlock = MemoryBlockBuilder.buildUserInstructionsBlock(
      instructions: instructions,
      lang: lang,
    );

    String renderBody() {
      final knowledgeBlock = MemoryBlockBuilder.buildUserKnowledgeBlock(
        global: keptGlobal,
        assistant: keptAssistant,
        lang: lang,
      );
      final contextBlock = MemoryBlockBuilder.buildActiveContextBlock(
        items: activeContexts,
        lang: lang,
      );
      return '$profileBlock$knowledgeBlock$contextBlock$instructionsBlock';
    }

    // Whole-item priority trimming: P4 active context -> P3 knowledge claims.
    // P1 profile & instructions are never trimmed mid-sentence here.
    var body = renderBody();
    while (estimateTokens(body) > stableBudget && activeContexts.isNotEmpty) {
      activeContexts = activeContexts.sublist(0, activeContexts.length - 1);
      body = renderBody();
    }
    while (estimateTokens(body) > stableBudget) {
      final dropped = _dropLowestPriorityClaim(keptGlobal, keptAssistant);
      if (!dropped.changed) break;
      keptGlobal = dropped.global;
      keptAssistant = dropped.assistant;
      body = renderBody();
    }

    final includedIds = <String>{
      for (final e in instructions) e.id,
      if (keptGlobal != null)
        for (final c in keptGlobal.allClaims) ...c.sourceMemoryIds,
      if (keptAssistant != null)
        for (final c in keptAssistant.allClaims) ...c.sourceMemoryIds,
    };
    final isEmpty =
        !hasProfileContent &&
        instructions.isEmpty &&
        (keptGlobal == null || !keptGlobal.hasClaims) &&
        (keptAssistant == null || !keptAssistant.hasClaims) &&
        activeContexts.isEmpty;

    final prefix = isEmpty
        ? ''
        : '${MemoryPrompts.introFullFor(lang)}\n$body\n';
    final hash = sha256.convert(utf8.encode(body)).toString().substring(0, 16);
    return StableMemoryComposition(
      prefix: prefix,
      hash: hash,
      isEmpty: isEmpty,
      includedMemoryIds: includedIds,
      estimatedTokens: estimateTokens(prefix),
      usedAdaptiveLayout: true,
    );
  }

  /// Composes ephemeral dynamic blocks attached to the current outbound turn only:
  /// Layer 3 `<recent_activity>` (by default when recall is enabled) and
  /// Layer 4 `<relevant_memories>` matched against [userMessage].
  static String composeDynamic({
    required List<MemoryEntry> visibleMemories,
    required List<ContinuityItem> recentActivities,
    required String userMessage,
    required MemoryPromptLang lang,
    Set<String> excludeMemoryIds = const <String>{},
    int tokenBudget = 600,
    DateTime? now,
  }) {
    if (tokenBudget <= 0) return '';
    final utcNow = (now ?? DateTime.now()).toUtc();
    final dayFloor = DateTime.utc(utcNow.year, utcNow.month, utcNow.day);

    final parts = <String>[];
    final activityBudget = (tokenBudget * 0.65).floor();
    var keptActivities = List<ContinuityItem>.from(recentActivities);
    var activityBlock = MemoryBlockBuilder.buildRecentActivityBlock(
      items: keptActivities,
      lang: lang,
    );
    while (estimateTokens(activityBlock) > activityBudget &&
        keptActivities.isNotEmpty) {
      keptActivities = keptActivities.sublist(0, keptActivities.length - 1);
      activityBlock = MemoryBlockBuilder.buildRecentActivityBlock(
        items: keptActivities,
        lang: lang,
      );
    }
    if (activityBlock.isNotEmpty) parts.add(activityBlock);

    final remainingBudget = tokenBudget - estimateTokens(activityBlock);
    final queryTokens = MemoryTokenizer.tokenize(userMessage).toSet();
    if (queryTokens.isNotEmpty && remainingBudget > 40) {
      final scored = <({MemoryEntry entry, int hits})>[];
      for (final entry in visibleMemories) {
        if (entry.status != MemoryStatus.active) continue;
        if (entry.isExpiredAt(dayFloor)) continue;
        if (excludeMemoryIds.contains(entry.id)) continue;
        final entryTokens = MemoryTokenizer.tokenize(entry.content).toSet();
        final hits = queryTokens.intersection(entryTokens).length;
        if (hits >= 1) scored.add((entry: entry, hits: hits));
      }
      scored.sort((a, b) {
        final byHits = b.hits.compareTo(a.hits);
        if (byHits != 0) return byHits;
        final byPin = (b.entry.userPinned ? 1 : 0).compareTo(
          a.entry.userPinned ? 1 : 0,
        );
        if (byPin != 0) return byPin;
        final byImp = _importanceRank(
          b.entry.importance,
        ).compareTo(_importanceRank(a.entry.importance));
        if (byImp != 0) return byImp;
        final byUpdated = b.entry.updatedAt.compareTo(a.entry.updatedAt);
        if (byUpdated != 0) return byUpdated;
        return a.entry.id.compareTo(b.entry.id);
      });
      var picked = <MemoryEntry>[];
      for (final item in scored.take(maxRelevantMemories)) {
        final candidate = [...picked, item.entry];
        final block = MemoryBlockBuilder.buildRelevantMemoriesBlock(
          entries: candidate,
          lang: lang,
        );
        if (picked.isNotEmpty && estimateTokens(block) > remainingBudget) break;
        if (estimateTokens(block) <= remainingBudget || picked.isEmpty) {
          picked = candidate;
        }
      }
      final relevantBlock = MemoryBlockBuilder.buildRelevantMemoriesBlock(
        entries: picked,
        lang: lang,
      );
      if (relevantBlock.isNotEmpty) parts.add(relevantBlock);
    }

    if (parts.isEmpty) return '';
    return '${parts.join('')}\n';
  }

  static UserKnowledgeSnapshot? _stripExpiredSnapshot(
    UserKnowledgeSnapshot? snap,
    DateTime dayFloor,
  ) {
    if (snap == null) return null;
    final nextSections = <KnowledgeSection>[];
    for (final s in snap.sections) {
      final claims = s.claims
          .where((c) => !c.isExpiredAt(dayFloor))
          .toList(growable: false);
      if (claims.isNotEmpty) {
        nextSections.add(KnowledgeSection(key: s.key, claims: claims));
      }
    }
    return snap.copyWith(sections: nextSections);
  }

  static ({
    bool changed,
    UserKnowledgeSnapshot? global,
    UserKnowledgeSnapshot? assistant,
  })
  _dropLowestPriorityClaim(
    UserKnowledgeSnapshot? global,
    UserKnowledgeSnapshot? assistant,
  ) {
    ({bool isAssistant, KnowledgeSectionKey key, KnowledgeClaim claim})? victim;
    int rank(KnowledgeClaim c) =>
        c.evidenceKind == KnowledgeEvidenceKind.observed ? 0 : 1;

    void consider(UserKnowledgeSnapshot? snap, bool isAssistant) {
      if (snap == null) return;
      for (final s in snap.sections) {
        for (final c in s.claims) {
          if (victim == null) {
            victim = (isAssistant: isAssistant, key: s.key, claim: c);
            continue;
          }
          final vRank = rank(victim!.claim);
          final cRank = rank(c);
          if (cRank < vRank ||
              (cRank == vRank &&
                  c.updatedAt.isBefore(victim!.claim.updatedAt))) {
            victim = (isAssistant: isAssistant, key: s.key, claim: c);
          }
        }
      }
    }

    consider(global, false);
    consider(assistant, true);
    if (victim == null) {
      return (changed: false, global: global, assistant: assistant);
    }
    UserKnowledgeSnapshot removeFrom(UserKnowledgeSnapshot snap, String id) {
      final next = <KnowledgeSection>[];
      for (final s in snap.sections) {
        final kept = s.claims.where((c) => c.id != id).toList(growable: false);
        if (kept.isNotEmpty) {
          next.add(KnowledgeSection(key: s.key, claims: kept));
        }
      }
      return snap.copyWith(sections: next);
    }

    return victim!.isAssistant
        ? (
            changed: true,
            global: global,
            assistant: removeFrom(assistant!, victim!.claim.id),
          )
        : (
            changed: true,
            global: removeFrom(global!, victim!.claim.id),
            assistant: assistant,
          );
  }

  static int _importanceRank(MemoryImportance imp) => switch (imp) {
    MemoryImportance.critical => 2,
    MemoryImportance.important => 1,
    MemoryImportance.normal => 0,
  };
}
