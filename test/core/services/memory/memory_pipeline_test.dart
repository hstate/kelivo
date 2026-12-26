import 'dart:convert';
import 'dart:io';

import 'package:Kelivo/core/database/app_database.dart';
import 'package:Kelivo/core/database/business_data.dart';
import 'package:Kelivo/core/database/business_preferences.dart';
import 'package:Kelivo/core/database/business_repository.dart';
import 'package:Kelivo/core/database/chat_database_repository.dart';
import 'package:Kelivo/core/models/adaptive_memory.dart';
import 'package:Kelivo/core/models/assistant.dart';
import 'package:Kelivo/core/models/memory_entry.dart';
import 'package:Kelivo/core/models/message_part.dart';
import 'package:Kelivo/core/models/reasoning_request.dart';
import 'package:Kelivo/core/providers/assistant_provider.dart';
import 'package:Kelivo/core/providers/memory_provider_v2.dart';
import 'package:Kelivo/core/providers/settings_provider.dart';
import 'package:Kelivo/core/services/chat/chat_service.dart';
import 'package:Kelivo/core/services/memory/adaptive_memory_store.dart';
import 'package:Kelivo/core/services/memory/memory_pipeline.dart';
import 'package:Kelivo/core/services/memory/memory_repository.dart';
import 'package:Kelivo/core/services/memory/memory_writer.dart';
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  late AppDatabase database;
  late BusinessPreferences preferences;
  late ChatDatabaseRepository chatRepository;
  late MemoryRepository memoryRepository;
  late AdaptiveMemoryStore adaptiveStore;
  late ChatService chatService;
  late SettingsProvider settings;
  late AssistantProvider assistants;
  late MemoryProviderV2 memoryV2;
  late List<String> modelPrompts;
  late Future<String> Function(String prompt, String? requestId) respondToModel;
  late DateTime fakeNow;
  late MemoryPipelineService pipeline;
  late Directory tempDir;
  late PathProviderPlatform previousPathProvider;
  late List<({MemoryScope scope, String? assistantId, bool force})>
  consolidations;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    tempDir = await Directory.systemTemp.createTemp('kelivo_memory_pipeline_');
    previousPathProvider = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _FakePathProviderPlatform(tempDir.path);

    database = AppDatabase.open(file: File('${tempDir.path}/chat.sqlite'));
    final businessRepository = BusinessRepository(database);
    preferences = BusinessPreferences(businessRepository);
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
    await settings.setMemoryPromptLang('zh');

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

    memoryV2 = MemoryProviderV2(
      repository: memoryRepository,
      chatRepository: chatRepository,
    );

    fakeNow = DateTime.utc(2026, 12, 20, 12, 0, 0);
    modelPrompts = [];
    consolidations = [];
    respondToModel = (_, _) async => jsonEncode({
      'items': <Object>[],
      'profileUpdates': <String, Object>{},
      'activity': null,
    });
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
      onConsolidate: (scope, assistantId, {force = false}) async {
        consolidations.add((
          scope: scope,
          assistantId: assistantId,
          force: force,
        ));
      },
      generateText:
          ({
            required ProviderConfig config,
            required String modelId,
            required String prompt,
            String? conversationId,
            String? requestId,
            ReasoningRequest reasoning = ReasoningRequest.auto,
          }) async {
            modelPrompts.add(prompt);
            return respondToModel(prompt, requestId);
          },
    );
  });

  tearDown(() async {
    pipeline.dispose();
    await pipeline.waitForIdle();
    PathProviderPlatform.instance = previousPathProvider;
    await chatService.close();
    await database.close();
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  Future<String> addMemoryAssistant({
    String name = 'Memory',
    bool useUserProfile = true,
    bool allowPastConversationRecall = true,
    bool generateConversationSummary = true,
    MemoryWriteScope writeScope = MemoryWriteScope.alwaysGlobal,
    MemorySmartAddMode smartAddMode = MemorySmartAddMode.batched,
  }) async {
    final id = await assistants.addAssistant(name: name);
    await assistants.updateAssistant(
      assistants
          .getById(id)!
          .copyWith(
            enableMemory: true,
            autoOrganizeMemory: true,
            useUserProfile: useUserProfile,
            allowPastConversationRecall: allowPastConversationRecall,
            generateConversationSummary: generateConversationSummary,
            memoryWriteScope: writeScope,
            memorySmartAddMode: smartAddMode,
          ),
    );
    return id;
  }

  Future<void> seedAssistant(String id) async {
    final raw = preferences.getString(BusinessEntityKind.assistant.sourceKey);
    final list = <Map<String, dynamic>>[
      if (raw != null && raw.isNotEmpty)
        for (final item in jsonDecode(raw) as List)
          (item as Map).cast<String, dynamic>(),
    ];
    if (!list.any((item) => item['id'] == id)) {
      list.add({
        'id': id,
        'name': id,
        'enableMemory': true,
        'autoOrganizeMemory': true,
      });
    }
    await preferences.setString(
      BusinessEntityKind.assistant.sourceKey,
      jsonEncode(list),
    );
  }

  Assistant assistantModel({
    MemorySmartAddMode mode = MemorySmartAddMode.batched,
    MemoryWriteScope scope = MemoryWriteScope.alwaysGlobal,
    bool useUserProfile = true,
    bool allowPastConversationRecall = true,
    bool generateConversationSummary = true,
  }) {
    return Assistant(
      id: 'a1',
      name: 'A1',
      enableMemory: true,
      autoOrganizeMemory: true,
      useUserProfile: useUserProfile,
      allowPastConversationRecall: allowPastConversationRecall,
      generateConversationSummary: generateConversationSummary,
      memorySmartAddMode: mode,
      memoryWriteScope: scope,
    );
  }

  List<MemoryWriterMessage> sampleMessages() {
    return [
      MemoryWriterMessage(
        id: 'm_u1',
        role: 'user',
        text: '我是林澈，长期用 Flutter 做跨平台应用。',
        timestamp: fakeNow,
      ),
      MemoryWriterMessage(
        id: 'm_a1',
        role: 'assistant',
        text: '收到，我会结合 Flutter 场景回答。',
        timestamp: fakeNow,
      ),
    ];
  }

  group('conversation summary double gate', () {
    test('requires both switches', () {
      expect(
        MemoryPipelineService.shouldGenerateConversationSummary(
          allowPastConversationRecall: true,
          generateConversationSummary: true,
        ),
        isTrue,
      );
      expect(
        MemoryPipelineService.shouldGenerateConversationSummary(
          allowPastConversationRecall: true,
          generateConversationSummary: false,
        ),
        isFalse,
      );
      expect(
        MemoryPipelineService.shouldGenerateConversationSummary(
          allowPastConversationRecall: false,
          generateConversationSummary: true,
        ),
        isFalse,
      );
    });
  });

  group('single-pass MemoryWriter pipeline', () {
    test(
      'happy path writes memory, profile, activity, marks dirty, and advances watermark',
      () async {
        await seedAssistant('a1');
        final convo = await chatService.createConversation(
          title: 'Flutter intro',
          assistantId: 'a1',
        );
        final calls = <String>[];
        final result = await pipeline.processWriterMessages(
          conversationId: convo.id,
          assistant: assistantModel(),
          settings: settings,
          watermark: -1,
          endOrder: 3,
          messages: sampleMessages(),
          llmCall: (prompt) async {
            calls.add(prompt);
            return jsonEncode({
              'items': [
                {
                  'type': 'identity',
                  'evidenceKind': 'explicit',
                  'importance': 'important',
                  'content': '用户长期使用 Flutter 开发跨平台应用。',
                  'sources': ['u1'],
                },
              ],
              'profileUpdates': {'preferred_name': '林澈'},
              'activity': {
                'topic': 'Flutter 项目初始化',
                'currentTask': '确认记忆架构方案',
                'decisions': ['采用四层结构'],
                'openQuestions': <String>[],
              },
            });
          },
        );

        expect(result.advanced, isTrue);
        expect(result.extractedCount, 1);
        expect(calls, hasLength(1)); // rule-first SmartAdd skipped LLM
        expect(convo.lastMemoryExtractedOrder, 3);

        final memories = await chatRepository.queryVisibleMemories(
          assistantId: 'a1',
        );
        expect(memories, hasLength(1));
        expect(memories.single.content, '用户长期使用 Flutter 开发跨平台应用。');
        expect(memories.single.evidenceKind, MemoryEvidenceKind.explicit);
        expect(memories.single.importance, MemoryImportance.important);
        expect(memories.single.sources.single.conversationId, convo.id);
        expect(memories.single.sources.single.messageId, 'm_u1');

        final profile = await chatRepository.readProfileFields();
        expect(profile.single.key, 'preferred_name');
        expect(profile.single.value, '林澈');

        final activities = await adaptiveStore.readActivitiesForAssistant('a1');
        expect(activities, hasLength(1));
        expect(activities.single.topic, 'Flutter 项目初始化');

        final globalSnap = await adaptiveStore.readKnowledge('global');
        expect(globalSnap?.isStale, isTrue);
        expect(globalSnap?.dirtyCount, 1);

        final assistantSnap = await adaptiveStore.readKnowledge('assistant:a1');
        expect(assistantSnap?.isStale, isTrue);
        expect(assistantSnap?.dirtyCount, 1);
      },
    );

    test(
      'empty writer response advances watermark with zero SmartAdd calls',
      () async {
        await seedAssistant('a1');
        final convo = await chatService.createConversation(
          title: 'casual',
          assistantId: 'a1',
        );
        var calls = 0;
        final result = await pipeline.processWriterMessages(
          conversationId: convo.id,
          assistant: assistantModel(),
          settings: settings,
          watermark: -1,
          endOrder: 5,
          messages: sampleMessages(),
          llmCall: (_) async {
            calls++;
            return '{"items":[],"profileUpdates":{},"activity":null}';
          },
        );
        expect(result.advanced, isTrue);
        expect(result.extractedCount, 0);
        expect(calls, 1);
        expect(convo.lastMemoryExtractedOrder, 5);
        expect(
          await chatRepository.queryVisibleMemories(assistantId: 'a1'),
          isEmpty,
        );
      },
    );

    test('writer override prompt is respected', () async {
      await seedAssistant('a1');
      await settings.setMemoryWriterPromptZh('CUSTOM-WRITER {{conversation}}');
      final convo = await chatService.createConversation(
        title: 'override',
        assistantId: 'a1',
      );
      String? seen;
      await pipeline.processWriterMessages(
        conversationId: convo.id,
        assistant: assistantModel(),
        settings: settings,
        watermark: -1,
        endOrder: 2,
        messages: sampleMessages(),
        llmCall: (prompt) async {
          seen = prompt;
          return '{"items":[],"profileUpdates":{},"activity":null}';
        },
      );
      expect(seen, startsWith('CUSTOM-WRITER '));
    });

    test(
      'cleared profile key guard and manual profile field protection work',
      () async {
        await seedAssistant('a1');
        await adaptiveStore.markProfileKeyCleared('location');
        await memoryRepository.putProfileField(
          'preferred_name',
          '用户手写昵称',
          MemorySource.manual,
        );
        final convo = await chatService.createConversation(
          title: 'profile guard',
          assistantId: 'a1',
        );
        final result = await pipeline.processWriterMessages(
          conversationId: convo.id,
          assistant: assistantModel(),
          settings: settings,
          watermark: -1,
          endOrder: 2,
          messages: sampleMessages(),
          llmCall: (_) async => jsonEncode({
            'items': <Object>[],
            'profileUpdates': {
              'location': '北京',
              'preferred_name': '自动覆盖值',
              'occupation': '工程师',
            },
            'activity': null,
          }),
        );
        expect(result.advanced, isTrue);
        final fields = {
          for (final f in await chatRepository.readProfileFields())
            f.key: f.value,
        };
        expect(fields.containsKey('location'), isFalse);
        expect(fields['preferred_name'], '用户手写昵称');
        expect(fields['occupation'], '工程师');
      },
    );
  });

  group('durable job queue, retry backoff, and backlog continuation', () {
    test(
      'manual organize advances saved watermark and excludes prior text on next run',
      () async {
        final id = await addMemoryAssistant();
        final convo = await chatService.createConversation(
          title: 'manual',
          assistantId: id,
        );
        await chatService.addMessage(
          conversationId: convo.id,
          role: 'user',
          content: 'first question',
        );
        await chatService.addMessage(
          conversationId: convo.id,
          role: 'assistant',
          parts: const [
            ReasoningPart('hidden payload'),
            TextPart('first answer'),
          ],
        );
        final first = await pipeline.runNow(
          conversationId: convo.id,
          assistantId: id,
        );
        expect(first.advanced, isTrue);
        expect(first.windowSize, 2);
        expect(
          (await chatRepository.getConversation(
            convo.id,
          ))!.lastMemoryExtractedOrder,
          1,
        );
        expect(modelPrompts.single, contains('[u1] 用户: first question'));
        expect(modelPrompts.single, contains('助手: first answer'));
        expect(modelPrompts.single, isNot(contains('hidden payload')));

        await chatService.addMessage(
          conversationId: convo.id,
          role: 'user',
          content: 'new question',
        );
        final next = await pipeline.runNow(
          conversationId: convo.id,
          assistantId: id,
        );
        expect(next.windowSize, 1);
        expect(
          (await chatRepository.getConversation(
            convo.id,
          ))!.lastMemoryExtractedOrder,
          2,
        );
        expect(modelPrompts.last, contains('[u1] 用户: new question'));
        expect(modelPrompts.last, isNot(contains('first question')));
      },
    );

    test(
      'writer failure holds watermark, backs off, pauses at max retries, and retryPendingJobs recovers',
      () async {
        final id = await addMemoryAssistant();
        final convo = await chatService.createConversation(
          title: 'retry',
          assistantId: id,
        );
        await chatService.addMessage(
          conversationId: convo.id,
          role: 'user',
          content: 'hello',
        );
        await chatService.addMessage(
          conversationId: convo.id,
          role: 'assistant',
          content: 'world',
        );

        respondToModel = (_, _) async => 'not valid json';

        // Attempt 1 (manual force).
        final r1 = await pipeline.runNow(
          conversationId: convo.id,
          assistantId: id,
        );
        expect(r1.advanced, isFalse);
        expect(r1.error, 'writer_parse_failed');
        expect(
          (await chatRepository.getConversation(
            convo.id,
          ))!.lastMemoryExtractedOrder,
          -1,
        );
        var jobs = await adaptiveStore.readJobs();
        expect(jobs, hasLength(1));
        expect(jobs.single.attempts, 1);
        expect(
          jobs.single.nextAttemptAt,
          fakeNow.add(const Duration(minutes: 1)),
        );

        // Attempt 2.
        fakeNow = fakeNow.add(const Duration(minutes: 1));
        final r2 = await pipeline.runNow(
          conversationId: convo.id,
          assistantId: id,
        );
        expect(r2.advanced, isFalse);
        jobs = await adaptiveStore.readJobs();
        expect(jobs.single.attempts, 1); // force resets attempt counter

        // Simulate repeated scheduled retries reaching pause threshold.
        await adaptiveStore.updateJob(
          jobs.single.copyWith(
            attempts: MemoryPipelineService.maxRetryAttempts - 1,
            nextAttemptAt: fakeNow,
            force: false,
          ),
        );
        await pipeline.retryPendingJobs();
        // Wait for async drain to finish one attempt with fresh failure.
        await Future<void>.delayed(const Duration(milliseconds: 50));
        jobs = await adaptiveStore.readJobs();
        expect(jobs, hasLength(1));
        expect(jobs.single.attempts, 1);

        // Now force attempts to max and verify retryPendingJobs resets & succeeds.
        await adaptiveStore.updateJob(
          jobs.single.copyWith(
            attempts: MemoryPipelineService.maxRetryAttempts,
            nextAttemptAt: fakeNow.add(const Duration(days: 300)),
            lastError: 'writer_parse_failed',
            force: false,
          ),
        );
        respondToModel = (_, _) async =>
            '{"items":[],"profileUpdates":{},"activity":null}';
        await pipeline.retryPendingJobs();
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(await adaptiveStore.readJobs(), isEmpty);
        expect(
          (await chatRepository.getConversation(
            convo.id,
          ))!.lastMemoryExtractedOrder,
          1,
        );
      },
    );

    test(
      'backlog over 16 messages drains forward in order without skipping',
      () async {
        final id = await addMemoryAssistant();
        final convo = await chatService.createConversation(
          title: 'backlog',
          assistantId: id,
        );
        for (var i = 0; i < 20; i++) {
          await chatService.addMessage(
            conversationId: convo.id,
            role: i.isEven ? 'user' : 'assistant',
            content: 'msg_$i',
          );
        }

        final first = await pipeline.runNow(
          conversationId: convo.id,
          assistantId: id,
        );
        expect(first.advanced, isTrue);
        expect(first.hasMore, isTrue);
        expect(first.windowSize, MemoryPipelineService.maxWindowMessages);

        // Allow drain loop to complete the remaining 4-message chunk.
        for (var i = 0; i < 20; i++) {
          if ((await adaptiveStore.readJobs()).isEmpty) break;
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }

        expect(await adaptiveStore.readJobs(), isEmpty);
        expect(modelPrompts.length, greaterThanOrEqualTo(2));
        expect(modelPrompts[0], contains('msg_0'));
        expect(modelPrompts[0], contains('msg_15'));
        expect(modelPrompts[0], isNot(contains('msg_16')));
        expect(modelPrompts[1], contains('msg_16'));
        expect(modelPrompts[1], contains('msg_19'));
        expect(
          (await chatRepository.getConversation(
            convo.id,
          ))!.lastMemoryExtractedOrder,
          19,
        );
      },
    );
  });

  group('temporary conversations and deletion cleanup', () {
    test('temporary conversations are never organized into memory', () async {
      await seedAssistant('a1');
      final temp = await chatService.createDraftConversation(
        title: 'temp',
        assistantId: 'a1',
        temporary: true,
      );
      expect(chatService.isTemporaryConversation(temp.id), isTrue);

      final result = await pipeline.runNow(
        conversationId: temp.id,
        assistantId: 'a1',
      );
      expect(result.advanced, isFalse);
      expect(result.error, 'temporary_conversation');

      pipeline.scheduleIfNeeded(conversationId: temp.id, assistantId: 'a1');
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(await adaptiveStore.readJobs(), isEmpty);
      expect(
        await chatRepository.queryVisibleMemories(assistantId: 'a1'),
        isEmpty,
      );
    });

    test(
      'notifyConversationDeleted cleans jobs, activity, knowledge refs, and single-source extracted entry',
      () async {
        final id = await addMemoryAssistant();
        final convo = await chatService.createConversation(
          title: 'to delete',
          assistantId: id,
        );
        await adaptiveStore.enqueueJob(
          MemoryJob(
            id: 'write:${convo.id}',
            kind: MemoryJobKind.write,
            conversationId: convo.id,
            assistantId: id,
            enqueuedAt: fakeNow,
            nextAttemptAt: fakeNow.add(const Duration(minutes: 5)),
          ),
        );
        await adaptiveStore.upsertActivity(
          RecentActivity(
            conversationId: convo.id,
            assistantId: id,
            topic: 'Temporary work',
            updatedAt: fakeNow,
          ),
        );
        final singleSource = await memoryRepository.create(
          scope: MemoryScope.global,
          type: MemoryType.workflow,
          content: 'Auto extracted only from deleted chat.',
          source: MemorySource.extracted,
          sources: [
            MemorySourceRef(
              conversationId: convo.id,
              messageId: 'm1',
              observedAt: fakeNow,
            ),
          ],
        );
        await adaptiveStore.saveKnowledge(
          UserKnowledgeSnapshot(
            id: 'global',
            scope: MemoryScope.global,
            generatedAt: fakeNow,
            sections: [
              KnowledgeSection(
                key: KnowledgeSectionKey.workingStyle,
                claims: [
                  KnowledgeClaim(
                    id: 'clm_1',
                    text: 'Claim tied to deleted conversation.',
                    evidenceKind: KnowledgeEvidenceKind.observed,
                    sourceMemoryIds: [singleSource.id],
                    updatedAt: fakeNow,
                  ),
                ],
              ),
            ],
            revision: 1,
          ),
        );

        await pipeline.notifyConversationDeleted(convo.id);

        expect(await adaptiveStore.readJobs(), isEmpty);
        expect(await adaptiveStore.readActivitiesForAssistant(id), isEmpty);
        final snap = await adaptiveStore.readKnowledge('global');
        expect(snap?.isEmpty, isTrue);
        final archived = (await chatRepository.memoriesByIds([
          singleSource.id,
        ])).single;
        expect(archived.status, MemoryStatus.archived);
      },
    );
  });

  group('background refresh does not narrow the UI', () {
    test('reloadCurrentScope keeps a global listing intact', () async {
      await memoryRepository.create(
        scope: MemoryScope.assistant,
        assistantId: 'a1',
        type: MemoryType.identity,
        content: 'Belongs to a1.',
        source: MemorySource.manual,
      );
      await memoryRepository.create(
        scope: MemoryScope.assistant,
        assistantId: 'a2',
        type: MemoryType.identity,
        content: 'Belongs to a2.',
        source: MemorySource.manual,
      );

      await memoryV2.refreshAll();
      expect(memoryV2.entries, hasLength(2));

      await memoryV2.reloadCurrentScope();
      expect(memoryV2.entries, hasLength(2));

      await memoryRepository.create(
        scope: MemoryScope.assistant,
        assistantId: 'a1',
        type: MemoryType.identity,
        content: 'Another a1 fact.',
        source: MemorySource.tool,
      );
      await memoryV2.reloadCurrentScope();
      expect(memoryV2.entries, hasLength(3));
      expect(memoryV2.entries.any((e) => e.assistantId == 'a2'), isTrue);
    });
  });
}
