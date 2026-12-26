import 'dart:convert';
import 'dart:io';

import 'package:Kelivo/core/database/app_database.dart';
import 'package:Kelivo/core/database/business_preferences.dart';
import 'package:Kelivo/core/database/business_repository.dart';
import 'package:Kelivo/core/database/chat_database_repository.dart';
import 'package:Kelivo/core/models/assistant.dart';
import 'package:Kelivo/core/models/reasoning_request.dart';
import 'package:Kelivo/core/providers/assistant_provider.dart';
import 'package:Kelivo/core/providers/memory_provider_v2.dart';
import 'package:Kelivo/core/providers/settings_provider.dart';
import 'package:Kelivo/core/services/chat/chat_service.dart';
import 'package:Kelivo/core/services/memory/adaptive_memory_store.dart';
import 'package:Kelivo/core/services/memory/memory_pipeline.dart';
import 'package:Kelivo/core/services/memory/memory_repository.dart';
import 'package:Kelivo/core/services/memory/memory_trace.dart';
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

/// Recorder whose every hook throws, to prove the pipeline is unaffected.
class _ThrowingRecorder extends MemoryTraceRecorder {
  int beginCalls = 0;

  @override
  MemoryTraceHandle? begin({
    required MemoryTraceTrigger trigger,
    required MemoryTraceScope scope,
    String? conversationId,
    String? conversationTitle,
    String? assistantId,
    String? assistantName,
  }) {
    beginCalls++;
    throw StateError('recorder exploded');
  }

  @override
  void publish(MemoryTrace trace) => throw StateError('publish exploded');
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
  late Directory tempDir;
  late PathProviderPlatform previousPathProvider;
  late String assistantId;
  MemoryPipelineService? activePipeline;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    tempDir = await Directory.systemTemp.createTemp('kelivo_memory_trace_');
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
    assistantId = await assistants.addAssistant(name: 'A1');
    await assistants.updateAssistant(
      assistants
          .getById(assistantId)!
          .copyWith(
            enableMemory: true,
            autoOrganizeMemory: true,
            useUserProfile: true,
            allowPastConversationRecall: true,
            generateConversationSummary: true,
            memorySmartAddMode: MemorySmartAddMode.perItem,
            memoryWriteScope: MemoryWriteScope.alwaysGlobal,
          ),
    );

    memoryV2 = MemoryProviderV2(
      repository: memoryRepository,
      chatRepository: chatRepository,
    );
    activePipeline = null;
  });

  tearDown(() async {
    if (activePipeline != null) {
      activePipeline!.dispose();
      await activePipeline!.waitForIdle();
      activePipeline = null;
    }
    PathProviderPlatform.instance = previousPathProvider;
    await chatService.close();
    await database.close();
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  MemoryPipelineService buildPipeline(
    MemoryTraceRecorder recorder, {
    required Future<String> Function(String prompt) respond,
  }) {
    final created = MemoryPipelineService(
      chatService: chatService,
      repository: memoryRepository,
      chatRepository: chatRepository,
      adaptiveStore: adaptiveStore,
      settings: () => settings,
      assistants: () => assistants,
      memoryV2: () => memoryV2,
      traceRecorder: recorder,
      isChatBusy: () => false,
      generateText:
          ({
            required ProviderConfig config,
            required String modelId,
            required String prompt,
            String? conversationId,
            String? requestId,
            ReasoningRequest reasoning = ReasoningRequest.auto,
          }) => respond(prompt),
    );
    activePipeline = created;
    return created;
  }

  Future<String> seedConversation({
    String title = '记忆测试',
    String userText = '我是大学生，希望叫我小明。',
  }) async {
    final convo = await chatService.createConversation(
      title: title,
      assistantId: assistantId,
    );
    await chatService.addMessage(
      conversationId: convo.id,
      role: 'user',
      content: userText,
    );
    await chatService.addMessage(
      conversationId: convo.id,
      role: 'assistant',
      content: '了解了。',
    );
    return convo.id;
  }

  String fullWriterJson() => jsonEncode({
    'items': [
      {
        'type': 'identity',
        'evidenceKind': 'explicit',
        'content': '用户希望被称为小明。',
        'sources': ['u1'],
      },
    ],
    'profileUpdates': {'preferred_name': '小明'},
    'activity': {'topic': '认识用户', 'currentTask': '自我介绍'},
  });

  group('trace recording', () {
    test(
      'captures writer, smartAdd, and recentActivity with mutations',
      () async {
        final recorder = MemoryTraceRecorder();
        final pipeline = buildPipeline(
          recorder,
          respond: (_) async => fullWriterJson(),
        );
        final convoId = await seedConversation();

        final result = await pipeline.runNow(
          conversationId: convoId,
          assistantId: assistantId,
        );
        expect(result.advanced, isTrue, reason: 'error=${result.error}');

        expect(recorder.traces, hasLength(1));
        final trace = recorder.traces.first;
        expect(trace.conversationId, convoId);
        expect(trace.conversationTitle, '记忆测试');
        expect(trace.assistantId, assistantId);
        expect(trace.assistantName, 'A1');
        expect(trace.scope, MemoryTraceScope.global);
        expect(trace.windowSize, 2);
        expect(trace.windowStartOrder, 0);
        expect(trace.windowEndOrder, 1);
        expect(trace.watermark, -1);
        expect(trace.advanced, isTrue);
        expect(trace.error, isNull);

        expect(trace.steps.map((s) => s.kind).toList(), [
          MemoryTraceStepKind.writer,
          MemoryTraceStepKind.smartAdd,
          MemoryTraceStepKind.recentActivity,
        ]);
        for (final step in trace.steps) {
          expect(step.status, MemoryTraceStepStatus.success);
          expect(step.duration, isNotNull);
        }

        final writer = trace.steps[0];
        expect(writer.prompt, contains('[u1] 用户: 我是大学生，希望叫我小明。'));
        expect(writer.rawResponse, contains('用户希望被称为小明'));
        expect(
          writer.mutations.single.kind,
          MemoryTraceMutationKind.profileFieldWritten,
        );
        expect(writer.mutations.single.targetId, 'preferred_name');
        expect(writer.mutations.single.after, '小明');

        final smartAdd = trace.steps[1];
        expect(smartAdd.mutations, hasLength(1));
        expect(
          smartAdd.mutations.first.kind,
          MemoryTraceMutationKind.memoryCreated,
        );
        expect(smartAdd.mutations.first.after, '用户希望被称为小明。');

        final activity = trace.steps[2];
        expect(
          activity.mutations.single.kind,
          MemoryTraceMutationKind.recentActivityWritten,
        );
        expect(activity.mutations.single.after, '认识用户');
      },
    );

    test('empty writer response runs only writer step and advances', () async {
      final recorder = MemoryTraceRecorder();
      final pipeline = buildPipeline(
        recorder,
        respond: (_) async =>
            '{"items":[],"profileUpdates":{},"activity":null}',
      );
      final convoId = await seedConversation();

      await pipeline.runNow(conversationId: convoId, assistantId: assistantId);
      final trace = recorder.traces.single;
      expect(trace.steps.map((s) => s.kind).toList(), [
        MemoryTraceStepKind.writer,
      ], reason: 'traceError=${trace.error}');
      expect(trace.steps.single.status, MemoryTraceStepStatus.success);
      expect(trace.advanced, isTrue);
    });

    test('parse failure records error and holds watermark', () async {
      final recorder = MemoryTraceRecorder();
      final pipeline = buildPipeline(
        recorder,
        respond: (_) async => 'unparseable',
      );
      final convoId = await seedConversation();

      await pipeline.runNow(conversationId: convoId, assistantId: assistantId);
      final trace = recorder.traces.single;
      expect(trace.steps.single.status, MemoryTraceStepStatus.failed);
      expect(trace.steps.single.error, startsWith('writer_parse_failed'));
      expect(trace.error, 'writer_parse_failed');
      expect(trace.advanced, isFalse);
    });

    test('redacts API keys and bearer tokens in prompts and responses', () {
      final step = MemoryTraceStep(
        kind: MemoryTraceStepKind.writer,
        startedAt: DateTime.utc(2026, 12, 20),
      );
      step.appendPrompt(
        'key sk-1234567890abcdef and auth Bearer eyJhbGciOiJIUzI1NiIsInR5cCI6',
      );
      step.appendResponse(
        'token ghp_1234567890abcdefghij1234 and AIzaSyA1234567890abcdefghij123',
      );
      expect(step.prompt, isNot(contains('sk-1234567890abcdef')));
      expect(step.prompt, isNot(contains('eyJhbGciOiJIUzI1NiIsInR5cCI6')));
      expect(step.prompt, contains('[REDACTED]'));
      expect(step.rawResponse, isNot(contains('ghp_1234567890abcdefghij1234')));
      expect(
        step.rawResponse,
        isNot(contains('AIzaSyA1234567890abcdefghij123')),
      );
      expect(step.rawResponse, contains('[REDACTED]'));
    });
  });

  group('toggle', () {
    test('disabled recorder records nothing', () async {
      final recorder = MemoryTraceRecorder(false);
      final pipeline = buildPipeline(
        recorder,
        respond: (_) async => fullWriterJson(),
      );
      final convoId = await seedConversation();

      final result = await pipeline.runNow(
        conversationId: convoId,
        assistantId: assistantId,
      );

      expect(result.advanced, isTrue);
      expect(recorder.traces, isEmpty);
    });

    test('turning the toggle off releases retained traces', () async {
      final recorder = MemoryTraceRecorder();
      final pipeline = buildPipeline(
        recorder,
        respond: (_) async => fullWriterJson(),
      );
      final convoId = await seedConversation();
      await pipeline.runNow(conversationId: convoId, assistantId: assistantId);
      expect(recorder.traces, isNotEmpty);

      recorder.setEnabled(false);
      expect(recorder.traces, isEmpty);
    });

    test('the preference drives the shared recorder', () async {
      expect(settings.memoryTraceEnabled, isTrue);
      expect(MemoryTraceRecorder.instance.enabled, isTrue);

      await settings.setMemoryTraceEnabled(false);
      expect(settings.memoryTraceEnabled, isFalse);
      expect(MemoryTraceRecorder.instance.enabled, isFalse);

      await settings.setMemoryTraceEnabled(true);
      expect(settings.memoryTraceEnabled, isTrue);
    });
  });

  group('ring buffer', () {
    test('keeps at most maxTraces, newest first', () {
      final recorder = MemoryTraceRecorder();
      for (var i = 0; i < MemoryTraceRecorder.maxTraces + 7; i++) {
        final handle = recorder.begin(
          trigger: MemoryTraceTrigger.manual,
          scope: MemoryTraceScope.global,
          conversationId: 'c$i',
        )!;
        handle.beginStep(MemoryTraceStepKind.writer);
        handle.commit(advanced: true);
      }

      expect(recorder.length, MemoryTraceRecorder.maxTraces);
      final traces = recorder.traces;
      expect(
        traces.first.conversationId,
        'c${MemoryTraceRecorder.maxTraces + 6}',
      );
      expect(traces.last.conversationId, 'c7');
    });

    test('repeated no-op triggers coalesce instead of evicting runs', () {
      final recorder = MemoryTraceRecorder();
      for (var i = 0; i < 5; i++) {
        recorder
            .begin(
              trigger: MemoryTraceTrigger.autoTurns,
              scope: MemoryTraceScope.global,
              conversationId: 'c1',
            )!
            .commit(error: 'below_threshold');
      }

      expect(recorder.length, 1);
      expect(recorder.traces.single.repeatCount, 5);
    });
  });

  group('failure isolation', () {
    test('a throwing recorder does not break the pipeline', () async {
      final recorder = _ThrowingRecorder();
      final pipeline = buildPipeline(
        recorder,
        respond: (_) async => fullWriterJson(),
      );
      final convoId = await seedConversation();

      final result = await pipeline.runNow(
        conversationId: convoId,
        assistantId: assistantId,
      );

      expect(recorder.beginCalls, greaterThan(0));
      expect(result.advanced, isTrue);
      expect(result.extractedCount, 1);
      final fresh = await chatRepository.getConversation(convoId);
      expect(fresh?.lastMemoryExtractedOrder, 1);
    });
  });
}
