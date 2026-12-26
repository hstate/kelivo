import 'dart:io';

import 'package:Kelivo/core/database/app_database.dart';
import 'package:Kelivo/core/database/business_preferences.dart';
import 'package:Kelivo/core/database/business_repository.dart';
import 'package:Kelivo/core/database/chat_database_repository.dart';
import 'package:Kelivo/core/models/adaptive_memory.dart';
import 'package:Kelivo/core/models/assistant.dart';
import 'package:Kelivo/core/models/memory_entry.dart';
import 'package:Kelivo/core/models/user_profile_field.dart';
import 'package:Kelivo/core/services/chat/chat_service.dart';
import 'package:Kelivo/core/services/memory/adaptive_memory_store.dart';
import 'package:Kelivo/core/services/memory/memory_block_builder.dart';
import 'package:Kelivo/core/services/memory/memory_context_composer.dart';
import 'package:Kelivo/core/services/memory/memory_prompts.dart';
import 'package:Kelivo/core/services/memory/recent_continuity_service.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:flutter_test/flutter_test.dart';
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

class _FakePathProviderPlatform extends PathProviderPlatform {
  _FakePathProviderPlatform(this.path);
  final String path;
  @override
  Future<String?> getApplicationDocumentsPath() async => path;
  @override
  Future<String?> getApplicationSupportPath() async => path;
  @override
  Future<String?> getApplicationCachePath() async => '$path/cache';
  @override
  Future<String?> getTemporaryPath() async => '$path/tmp';
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  group('MemoryContextComposer budget and composition', () {
    final baseTime = DateTime.utc(2026, 12, 20, 12, 0);

    test(
      'adaptiveTokenBudget scales by contextWindow and clamps to availableInputBudget',
      () {
        expect(MemoryContextComposer.adaptiveTokenBudget(4096), 800);
        expect(MemoryContextComposer.adaptiveTokenBudget(16384), 1300);
        expect(MemoryContextComposer.adaptiveTokenBudget(32768), 2000);
        expect(MemoryContextComposer.adaptiveTokenBudget(65536), 2800);
        expect(MemoryContextComposer.adaptiveTokenBudget(128000), 3500);
        expect(MemoryContextComposer.adaptiveTokenBudget(null), 2000);
        expect(
          MemoryContextComposer.adaptiveTokenBudget(
            128000,
            availableInputBudget: 2000,
          ),
          500,
        );
      },
    );

    test(
      'falls back to legacy v1 block format when no UserKnowledge exists',
      () {
        final entry = MemoryEntry(
          id: 'mem_1',
          scope: MemoryScope.global,
          type: MemoryType.identity,
          status: MemoryStatus.active,
          content: 'Builds Flutter apps.',
          source: MemorySource.manual,
          createdAt: baseTime,
          updatedAt: baseTime,
        );
        final composed = MemoryContextComposer.composeStable(
          profileFields: [
            UserProfileField(
              key: 'preferred_name',
              value: 'Alex',
              updatedAt: baseTime,
            ),
          ],
          includeUserProfile: true,
          visibleMemories: [entry],
          globalKnowledge: null,
          assistantKnowledge: null,
          lang: MemoryPromptLang.en,
          maxItemsPerLegacyType: 10,
          now: baseTime,
        );
        expect(composed.usedAdaptiveLayout, isFalse);
        expect(composed.prefix, contains('<user_profile>'));
        expect(composed.prefix, contains('<user_memory type="identity">'));
        expect(composed.includedMemoryIds, {'mem_1'});
      },
    );

    test(
      'uses adaptive layout with whole-item priority trimming under tight budget',
      () {
        final rule = MemoryEntry(
          id: 'mem_rule',
          scope: MemoryScope.global,
          type: MemoryType.instruction,
          status: MemoryStatus.active,
          content: 'Always provide concise answers first.',
          source: MemorySource.manual,
          importance: MemoryImportance.critical,
          userPinned: true,
          createdAt: baseTime,
          updatedAt: baseTime,
        );
        final longObserved = KnowledgeClaim(
          id: 'clm_obs',
          text: 'Long observation ' * 40,
          evidenceKind: KnowledgeEvidenceKind.observed,
          sourceMemoryIds: const ['mem_obs'],
          updatedAt: baseTime.subtract(const Duration(days: 5)),
        );
        final explicitClaim = KnowledgeClaim(
          id: 'clm_exp',
          text: 'Prefers Dart over JavaScript.',
          evidenceKind: KnowledgeEvidenceKind.explicit,
          sourceMemoryIds: const ['mem_exp'],
          updatedAt: baseTime,
        );
        final activeCtx = ActiveContextItem(
          id: 'ctx_1',
          topic: 'Adaptive Memory Rebuild',
          description: 'Building four-layer architecture ' * 25,
          lastActiveAt: baseTime,
        );
        final composed = MemoryContextComposer.composeStable(
          profileFields: [
            UserProfileField(
              key: 'preferred_name',
              value: 'Lin',
              updatedAt: baseTime,
            ),
          ],
          includeUserProfile: true,
          visibleMemories: [rule],
          globalKnowledge: UserKnowledgeSnapshot(
            id: 'global',
            scope: MemoryScope.global,
            generatedAt: baseTime,
            sections: [
              KnowledgeSection(
                key: KnowledgeSectionKey.preferences,
                claims: [longObserved, explicitClaim],
              ),
            ],
            activeContexts: [activeCtx],
          ),
          assistantKnowledge: null,
          lang: MemoryPromptLang.en,
          maxItemsPerLegacyType: 10,
          contextWindow: 8192,
          availableInputBudget: 800, // 25% -> 200 total, 140 stable budget
          now: baseTime,
        );
        expect(composed.usedAdaptiveLayout, isTrue);
        // P1 profile & instructions always survive; P4 active context & long observed claim trimmed whole.
        expect(composed.prefix, contains('<user_profile>'));
        expect(
          composed.prefix,
          contains('Always provide concise answers first.'),
        );
        expect(composed.prefix, isNot(contains('<active_context>')));
        expect(composed.prefix, isNot(contains('Long observation')));
        expect(composed.prefix, contains('Prefers Dart over JavaScript.'));
      },
    );

    test(
      'composeDynamic includes recent_activity by default and matches relevant_memories',
      () {
        final flutterMem = MemoryEntry(
          id: 'mem_flutter',
          scope: MemoryScope.global,
          type: MemoryType.workflow,
          status: MemoryStatus.active,
          content: 'Uses Riverpod and Drift in Flutter projects.',
          source: MemorySource.extracted,
          createdAt: baseTime,
          updatedAt: baseTime,
        );
        final cookingMem = MemoryEntry(
          id: 'mem_cook',
          scope: MemoryScope.global,
          type: MemoryType.identity,
          status: MemoryStatus.active,
          content: 'Likes Sichuan spicy hotpot on weekends.',
          source: MemorySource.extracted,
          createdAt: baseTime,
          updatedAt: baseTime,
        );
        final dyn = MemoryContextComposer.composeDynamic(
          visibleMemories: [flutterMem, cookingMem],
          recentActivities: [
            ContinuityItem(
              conversationId: 'c_prev',
              title: 'Memory Design',
              updatedAt: baseTime,
              topic: 'Memory Design',
              currentTask: 'Implementing adaptive composer',
            ),
          ],
          userMessage: 'How should I organize Drift queries in Flutter?',
          lang: MemoryPromptLang.en,
          now: baseTime,
        );
        expect(dyn, contains('<recent_activity>'));
        expect(dyn, contains('Implementing adaptive composer'));
        expect(dyn, contains('<relevant_memories>'));
        expect(dyn, contains('Uses Riverpod and Drift in Flutter projects.'));
        expect(dyn, isNot(contains('hotpot')));
      },
    );
  });

  group(
    'MemoryBlockBuilder adaptive prefix splitting and profile redaction',
    () {
      test(
        'splitInjectedPrefix and withoutUserProfile work on adaptive prefixes',
        () {
          final t = DateTime.utc(2026, 12, 20);
          final profile = MemoryBlockBuilder.buildProfileBlock(
            fields: [
              UserProfileField(
                key: 'preferred_name',
                value: 'Morgan',
                updatedAt: t,
              ),
            ],
            lang: MemoryPromptLang.en,
          );
          final knowledge = MemoryBlockBuilder.buildUserKnowledgeBlock(
            global: UserKnowledgeSnapshot(
              id: 'global',
              scope: MemoryScope.global,
              generatedAt: t,
              sections: [
                KnowledgeSection(
                  key: KnowledgeSectionKey.workingStyle,
                  claims: [
                    KnowledgeClaim(
                      id: 'c1',
                      text: 'Prefers concise diffs.',
                      evidenceKind: KnowledgeEvidenceKind.explicit,
                      sourceMemoryIds: const ['m1'],
                      updatedAt: t,
                    ),
                  ],
                ),
              ],
            ),
            lang: MemoryPromptLang.en,
          );
          final instructions = MemoryBlockBuilder.buildUserInstructionsBlock(
            instructions: [
              MemoryEntry(
                id: 'm2',
                scope: MemoryScope.global,
                type: MemoryType.instruction,
                status: MemoryStatus.active,
                content: 'Reply concisely.',
                source: MemorySource.manual,
                createdAt: t,
                updatedAt: t,
              ),
            ],
            lang: MemoryPromptLang.en,
          );
          final prefix =
              '${MemoryPrompts.introFullEn}\n$profile$knowledge$instructions\n';
          final payload = '${prefix}Actual user question';

          final split = MemoryBlockBuilder.splitInjectedPrefix(payload);
          expect(split, isNotNull);
          expect(split!.prefix, prefix);
          expect(split.rest, 'Actual user question');

          final redacted = MemoryBlockBuilder.splitInjectedPrefix(
            payload,
            includeUserProfile: false,
          );
          expect(redacted!.prefix, isNot(contains('Morgan')));
          expect(redacted.prefix, contains('<user_knowledge>'));
          expect(redacted.prefix, contains('Reply concisely.'));
        },
      );
    },
  );

  group('RecentContinuityService', () {
    test(
      'sanitizes code/URLs/secrets, returns 0-LLM fallback, respects dismiss and recall flag',
      () async {
        final sanitized = RecentContinuityService.sanitizeSnippet(
          'Check https://example.com/a key sk-1234567890abcdef and ```dart\nprint(1);\n``` ok',
        );
        expect(sanitized, isNot(contains('https://example.com')));
        expect(sanitized, isNot(contains('sk-1234567890abcdef')));
        expect(sanitized, isNot(contains('print(1)')));
        expect(sanitized, contains('[REDACTED]'));
        expect(sanitized, contains('[link]'));
        expect(sanitized, contains('[code]'));

        final tempDir = await Directory.systemTemp.createTemp('kelivo_cont_');
        final prev = PathProviderPlatform.instance;
        PathProviderPlatform.instance = _FakePathProviderPlatform(tempDir.path);
        final db = AppDatabase.open(file: File('${tempDir.path}/chat.sqlite'));
        final repo = ChatDatabaseRepository(db);
        final prefs = BusinessPreferences(BusinessRepository(db));
        final store = AdaptiveMemoryStore(
          preferences: prefs,
          chatRepository: repo,
        );
        await repo.ensureReady();
        await prefs.load();
        final chat = ChatService(existingRepository: repo);
        await chat.init();

        try {
          final prevConvo = await chat.createConversation(
            title: 'Tokyo Trip',
            assistantId: 'a1',
          );
          await chat.addMessage(
            conversationId: prevConvo.id,
            role: 'user',
            content: 'Help plan Shinjuku ramen stops sk-abcdefghijklmno.',
          );
          final dismissedConvo = await chat.createConversation(
            title: 'Dismissed Chat',
            assistantId: 'a1',
          );
          await chat.addMessage(
            conversationId: dismissedConvo.id,
            role: 'user',
            content: 'Ignore this chat.',
          );
          await store.dismissActivity(dismissedConvo.id);

          final off = await RecentContinuityService.loadRecentActivity(
            chatRepository: repo,
            assistant: const Assistant(
              id: 'a1',
              name: 'A1',
              allowPastConversationRecall: false,
            ),
            excludeConversationId: 'current',
          );
          expect(off, isEmpty);

          final on = await RecentContinuityService.loadRecentActivity(
            chatRepository: repo,
            assistant: const Assistant(
              id: 'a1',
              name: 'A1',
              allowPastConversationRecall: true,
            ),
            excludeConversationId: 'current',
          );
          expect(on.map((i) => i.conversationId), [prevConvo.id]);
          expect(on.single.topic, 'Tokyo Trip');
          expect(
            on.single.recentSnippets.single,
            isNot(contains('sk-abcdefghijklmno')),
          );
        } finally {
          PathProviderPlatform.instance = prev;
          await chat.close();
          await db.close();
          if (await tempDir.exists()) await tempDir.delete(recursive: true);
        }
      },
    );
  });
}
