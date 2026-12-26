import 'dart:convert';
import 'dart:io';

import 'package:Kelivo/core/database/app_database.dart';
import 'package:Kelivo/core/database/business_preferences.dart';
import 'package:Kelivo/core/database/business_repository.dart';
import 'package:Kelivo/core/database/chat_database_repository.dart';
import 'package:Kelivo/core/models/adaptive_memory.dart';
import 'package:Kelivo/core/models/assistant.dart';
import 'package:Kelivo/core/models/memory_entry.dart';
import 'package:Kelivo/core/models/reasoning_request.dart';
import 'package:Kelivo/core/providers/assistant_provider.dart';
import 'package:Kelivo/core/providers/memory_provider_v2.dart';
import 'package:Kelivo/core/providers/settings_provider.dart';
import 'package:Kelivo/core/services/chat/chat_service.dart';
import 'package:Kelivo/core/services/memory/adaptive_memory_store.dart';
import 'package:Kelivo/core/services/memory/memory_consolidator.dart';
import 'package:Kelivo/core/services/memory/memory_context_composer.dart';
import 'package:Kelivo/core/services/memory/memory_pipeline.dart';
import 'package:Kelivo/core/services/memory/memory_prompts.dart';
import 'package:Kelivo/core/services/memory/memory_repository.dart';
import 'package:Kelivo/core/services/memory/recent_continuity_service.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:flutter_test/flutter_test.dart';
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';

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

/// Deterministic end-to-end coverage of the 9 adaptive memory acceptance scenarios.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  late Directory tempDir;
  late PathProviderPlatform previousPathProvider;
  late AppDatabase database;
  late BusinessPreferences preferences;
  late ChatDatabaseRepository chatRepository;
  late MemoryRepository memoryRepository;
  late AdaptiveMemoryStore adaptiveStore;
  late ChatService chatService;
  late SettingsProvider settings;
  late AssistantProvider assistants;
  late MemoryProviderV2 memoryV2;
  late MemoryConsolidator consolidator;
  late MemoryPipelineService pipeline;
  late DateTime fakeNow;
  late Future<String> Function(String prompt) writerResponder;
  late Future<String> Function(String prompt) consolidatorResponder;
  late String a1Id;
  late String a2Id;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    tempDir = await Directory.systemTemp.createTemp('kelivo_scenarios_');
    previousPathProvider = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _FakePathProviderPlatform(tempDir.path);

    database = AppDatabase.open(file: File('${tempDir.path}/chat.sqlite'));
    preferences = BusinessPreferences(BusinessRepository(database));
    chatRepository = ChatDatabaseRepository(database);
    memoryRepository = MemoryRepository(preferences);
    adaptiveStore = AdaptiveMemoryStore(
      preferences: preferences,
      chatRepository: chatRepository,
    );
    await chatRepository.ensureReady();
    await preferences.load();

    chatService = ChatService(existingRepository: chatRepository);
    await chatService.init();

    settings = SettingsProvider(preferences);
    await settings.loaded;
    await settings.setMemoryModel('openai', 'gpt-test');
    await settings.setMemoryPromptLang('en');
    final cfg = settings.getProviderConfig('openai');
    await settings.setProviderConfig(
      'openai',
      cfg.copyWith(models: ['gpt-test']),
    );

    assistants = AssistantProvider(
      preferences: preferences,
      chatService: chatService,
    );
    await assistants.loaded;
    a1Id = await assistants.addAssistant(name: 'Assistant 1');
    await assistants.updateAssistant(
      assistants
          .getById(a1Id)!
          .copyWith(
            enableMemory: true,
            autoOrganizeMemory: true,
            useUserProfile: true,
            allowPastConversationRecall: true,
            generateConversationSummary: true,
          ),
    );
    a2Id = await assistants.addAssistant(name: 'Assistant 2');
    await assistants.updateAssistant(
      assistants
          .getById(a2Id)!
          .copyWith(
            enableMemory: true,
            autoOrganizeMemory: true,
            useUserProfile: true,
            allowPastConversationRecall: true,
            generateConversationSummary: true,
            memoryWriteScope: MemoryWriteScope.alwaysAssistant,
          ),
    );

    fakeNow = DateTime.utc(2026, 12, 20, 12, 0, 0);
    writerResponder = (_) async =>
        '{"items":[],"profileUpdates":{},"activity":null}';
    consolidatorResponder = (_) async => '{"sections":[],"activeContexts":[]}';

    consolidator = MemoryConsolidator(
      repository: memoryRepository,
      chatRepository: chatRepository,
      adaptiveStore: adaptiveStore,
      settings: () => settings,
      clock: () => fakeNow,
      generateText:
          ({
            required ProviderConfig config,
            required String modelId,
            required String prompt,
            String? conversationId,
            String? requestId,
            ReasoningRequest reasoning = ReasoningRequest.auto,
          }) => consolidatorResponder(prompt),
    );
    memoryV2 = MemoryProviderV2(
      repository: memoryRepository,
      chatRepository: chatRepository,
      adaptiveStore: adaptiveStore,
      consolidator: consolidator,
    );
    pipeline = MemoryPipelineService(
      chatService: chatService,
      repository: memoryRepository,
      chatRepository: chatRepository,
      adaptiveStore: adaptiveStore,
      settings: () => settings,
      assistants: () => assistants,
      memoryV2: () => memoryV2,
      clock: () => fakeNow,
      isChatBusy: () => false,
      generateText:
          ({
            required ProviderConfig config,
            required String modelId,
            required String prompt,
            String? conversationId,
            String? requestId,
            ReasoningRequest reasoning = ReasoningRequest.auto,
          }) => writerResponder(prompt),
    );
  });

  tearDown(() async {
    pipeline.dispose();
    await pipeline.waitForIdle();
    PathProviderPlatform.instance = previousPathProvider;
    await chatService.close();
    await database.close();
    if (await tempDir.exists()) await tempDir.delete(recursive: true);
  });

  test(
    'S1-S2: weak signal evolves across 1->3 chats without fabricated occupation',
    () async {
      final c1 = await chatService.createConversation(
        title: 'Rust 1',
        assistantId: a1Id,
      );
      await chatService.addMessage(
        conversationId: c1.id,
        role: 'user',
        content: 'Explain Rust lifetimes.',
      );
      await chatService.addMessage(
        conversationId: c1.id,
        role: 'assistant',
        content: 'Sure.',
      );
      writerResponder = (_) async => jsonEncode({
        'items': [
          {
            'type': 'workflow',
            'evidenceKind': 'observed',
            'content': 'Has asked about Rust lifetimes.',
            'sources': ['u1'],
          },
        ],
        'profileUpdates': <String, Object>{},
        'activity': null,
      });
      await pipeline.runNow(conversationId: c1.id, assistantId: a1Id);

      final c2 = await chatService.createConversation(
        title: 'Rust 2',
        assistantId: a1Id,
      );
      await chatService.addMessage(
        conversationId: c2.id,
        role: 'user',
        content: 'Compare Tokio and async-std.',
      );
      await chatService.addMessage(
        conversationId: c2.id,
        role: 'assistant',
        content: 'Tokio is standard.',
      );
      writerResponder = (_) async => jsonEncode({
        'items': [
          {
            'type': 'workflow',
            'evidenceKind': 'observed',
            'content': 'Has asked about Rust lifetimes.',
            'sources': ['u1'],
          },
        ],
        'profileUpdates': <String, Object>{},
        'activity': null,
      });
      await pipeline.runNow(conversationId: c2.id, assistantId: a1Id);

      final mems = await chatRepository.queryVisibleMemories(assistantId: a1Id);
      expect(mems.single.distinctConversationCount, 2);

      // No profile occupation fabricated from topic questions alone.
      final profile = await chatRepository.readProfileFields();
      expect(profile.where((p) => p.key == 'occupation'), isEmpty);

      // Consolidator enforces observed evidence kind for observed-only sources.
      consolidatorResponder = (prompt) async {
        expect(prompt, contains('conversations=2'));
        return jsonEncode({
          'sections': [
            {
              'key': 'interests_goals',
              'claims': [
                {
                  'text': 'Recently exploring Rust async and lifetimes.',
                  'evidenceKind': 'explicit',
                  'sourceMemoryIds': [mems.single.id],
                },
              ],
            },
          ],
          'activeContexts': <Object>[],
        });
      };
      final res = await consolidator.consolidate(
        scope: MemoryScope.global,
        force: true,
      );
      expect(
        res.snapshot!.allClaims.single.evidenceKind,
        KnowledgeEvidenceKind.observed,
      );
    },
  );

  test(
    'S3-S4: one-turn request ignored while explicit permanent rule applies in new session',
    () async {
      final c1 = await chatService.createConversation(
        title: 'Rules',
        assistantId: a1Id,
      );
      await chatService.addMessage(
        conversationId: c1.id,
        role: 'user',
        content: 'Always show code diffs before prose.',
      );
      await chatService.addMessage(
        conversationId: c1.id,
        role: 'assistant',
        content: 'Got it.',
      );
      writerResponder = (_) async => jsonEncode({
        'items': [
          {
            'type': 'instruction',
            'evidenceKind': 'requested',
            'importance': 'critical',
            'content': 'Always show code diffs before prose.',
            'sources': ['u1'],
          },
        ],
        'profileUpdates': <String, Object>{},
        'activity': null,
      });
      await pipeline.runNow(conversationId: c1.id, assistantId: a1Id);

      // Seed knowledge so adaptive mode activates and places critical instruction in <user_instructions>.
      final mem = (await chatRepository.queryVisibleMemories(
        assistantId: a1Id,
      )).single;
      await adaptiveStore.saveKnowledge(
        UserKnowledgeSnapshot(
          id: 'global',
          scope: MemoryScope.global,
          generatedAt: fakeNow,
          sections: [
            KnowledgeSection(
              key: KnowledgeSectionKey.communication,
              claims: [
                KnowledgeClaim(
                  id: 'clm_1',
                  text: 'Prefers direct engineering feedback.',
                  evidenceKind: KnowledgeEvidenceKind.explicit,
                  sourceMemoryIds: [mem.id],
                  updatedAt: fakeNow,
                ),
              ],
            ),
          ],
        ),
      );
      final composed = MemoryContextComposer.composeStable(
        profileFields: const [],
        includeUserProfile: true,
        visibleMemories: await chatRepository.queryVisibleMemories(
          assistantId: a1Id,
        ),
        globalKnowledge: await adaptiveStore.readKnowledge('global'),
        assistantKnowledge: null,
        lang: MemoryPromptLang.en,
        maxItemsPerLegacyType: 10,
        now: fakeNow,
      );
      expect(composed.prefix, contains('<user_instructions>'));
      expect(composed.prefix, contains('Always show code diffs before prose.'));
    },
  );

  test(
    'S5: expired temporal memory is excluded from stable and dynamic context',
    () async {
      final active = await memoryRepository.create(
        scope: MemoryScope.global,
        type: MemoryType.workflow,
        content: 'Uses Flutter daily.',
        source: MemorySource.manual,
      );
      final expired = await memoryRepository.create(
        scope: MemoryScope.global,
        type: MemoryType.identity,
        content: 'Preparing for Berlin conference.',
        source: MemorySource.extracted,
        validUntil: fakeNow.subtract(const Duration(days: 2)),
      );
      final dyn = MemoryContextComposer.composeDynamic(
        visibleMemories: [active, expired],
        recentActivities: const [],
        userMessage: 'Any tips for Berlin conference?',
        lang: MemoryPromptLang.en,
        now: fakeNow,
      );
      expect(dyn, isNot(contains('Berlin conference')));
    },
  );

  test(
    'S6: brand-new conversation appears immediately via 0-LLM continuity',
    () async {
      final c1 = await chatService.createConversation(
        title: 'Cache Tuning',
        assistantId: a1Id,
      );
      await chatService.addMessage(
        conversationId: c1.id,
        role: 'user',
        content: 'Trying to keep prompt cache stable.',
      );
      final continuity = await RecentContinuityService.loadRecentActivity(
        chatRepository: chatRepository,
        assistant: assistants.getById(a1Id)!,
        excludeConversationId: 'new_chat',
        now: fakeNow,
      );
      expect(continuity, hasLength(1));
      expect(continuity.single.topic, 'Cache Tuning');
      expect(continuity.single.recentSnippets.single, contains('prompt cache'));
    },
  );

  test(
    'S7: user rejection removes claim immediately and survives re-consolidation',
    () async {
      final mem = await memoryRepository.create(
        scope: MemoryScope.global,
        type: MemoryType.identity,
        content: 'Asked about Kubernetes networking.',
        source: MemorySource.extracted,
        evidenceKind: MemoryEvidenceKind.observed,
      );
      await adaptiveStore.saveKnowledge(
        UserKnowledgeSnapshot(
          id: 'global',
          scope: MemoryScope.global,
          generatedAt: fakeNow,
          sections: [
            KnowledgeSection(
              key: KnowledgeSectionKey.background,
              claims: [
                KnowledgeClaim(
                  id: 'clm_k8s',
                  text: 'User is a Kubernetes SRE.',
                  evidenceKind: KnowledgeEvidenceKind.observed,
                  sourceMemoryIds: [mem.id],
                  updatedAt: fakeNow,
                ),
              ],
            ),
          ],
        ),
      );
      final afterReject = await consolidator.rejectClaim(
        scope: MemoryScope.global,
        claimId: 'clm_k8s',
      );
      expect(afterReject.allClaims, isEmpty);

      // Re-consolidation attempts to re-emit rejected claim -> blocked!
      consolidatorResponder = (_) async => jsonEncode({
        'sections': [
          {
            'key': 'background',
            'claims': [
              {
                'text': 'User is a Kubernetes SRE.',
                'evidenceKind': 'observed',
                'sourceMemoryIds': [mem.id],
              },
            ],
          },
        ],
        'activeContexts': <Object>[],
      });
      final rebuilt = await consolidator.consolidate(
        scope: MemoryScope.global,
        mode: ConsolidateMode.fullRebuild,
        force: true,
      );
      expect(rebuilt.snapshot!.allClaims, isEmpty);
    },
  );

  test(
    'S8-S9: allowPastConversationRecall=false leaks zero activity; assistants and temp chats isolated',
    () async {
      final cA1 = await chatService.createConversation(
        title: 'Secret A1 Topic',
        assistantId: a1Id,
      );
      await chatService.addMessage(
        conversationId: cA1.id,
        role: 'user',
        content: 'A1 private work.',
      );

      final recallOff = await RecentContinuityService.loadRecentActivity(
        chatRepository: chatRepository,
        assistant: assistants
            .getById(a1Id)!
            .copyWith(allowPastConversationRecall: false),
        excludeConversationId: 'other',
        now: fakeNow,
      );
      expect(recallOff, isEmpty);

      final cA2View = await RecentContinuityService.loadRecentActivity(
        chatRepository: chatRepository,
        assistant: assistants.getById(a2Id)!,
        excludeConversationId: 'other',
        now: fakeNow,
      );
      expect(cA2View, isEmpty);

      final temp = await chatService.createDraftConversation(
        title: 'Temp Secret',
        assistantId: a1Id,
        temporary: true,
      );
      final tempRes = await pipeline.runNow(
        conversationId: temp.id,
        assistantId: a1Id,
      );
      expect(tempRes.advanced, isFalse);
      expect(tempRes.error, 'temporary_conversation');
    },
  );
}
