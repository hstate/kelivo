import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:Kelivo/core/database/app_database.dart';
import 'package:Kelivo/core/database/business_data.dart';
import 'package:Kelivo/core/database/business_preferences.dart';
import 'package:Kelivo/core/database/business_repository.dart';
import 'package:Kelivo/core/database/chat_database_repository.dart';
import 'package:Kelivo/core/models/assistant.dart';
import 'package:Kelivo/core/models/reasoning_request.dart';
import 'package:Kelivo/core/models/chat_message.dart';
import 'package:Kelivo/core/models/message_part.dart';
import 'package:Kelivo/core/models/memory_entry.dart';
import 'package:Kelivo/core/models/adaptive_memory.dart';
import 'package:Kelivo/core/services/memory/memory_writer.dart';
import 'package:Kelivo/core/providers/assistant_provider.dart';
import 'package:Kelivo/core/providers/memory_provider_v2.dart';
import 'package:Kelivo/core/providers/settings_provider.dart';
import 'package:Kelivo/core/services/chat/chat_service.dart';
import 'package:Kelivo/core/services/api/chat_api_service.dart';
import 'package:Kelivo/core/services/api/retry_policy.dart';
import 'package:Kelivo/core/services/memory/memory_gatekeeper.dart';
import 'package:Kelivo/core/services/memory/memory_pipeline.dart';
import 'package:Kelivo/core/services/memory/memory_prompts.dart';
import 'package:Kelivo/core/services/memory/memory_repository.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:flutter_test/flutter_test.dart';
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _LoopbackHttpOverrides extends HttpOverrides {}

class _CountingTextRepository extends ChatDatabaseRepository {
  _CountingTextRepository(super.db);

  final textReads = <int>[];

  @override
  Future<List<ChatMessageText>> getMessageTexts(
    List<String> ids, {
    int? trimmedPrefixLength,
  }) {
    textReads.add(ids.length);
    return super.getMessageTexts(ids, trimmedPrefixLength: trimmedPrefixLength);
  }
}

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
  late MemoryProviderV2 memoryV2;
  late DateTime schedulerNow;
  late ChatService chatService;
  late SettingsProvider settings;
  late AssistantProvider assistants;
  late List<String> modelPrompts;
  late Future<String> Function(String prompt, String? requestId) respondToModel;
  late MemoryPipelineService pipeline;
  late Directory tempDir;
  late PathProviderPlatform previousPathProvider;

  MemoryPipelineService createPipeline() => MemoryPipelineService(
    chatService: chatService,
    repository: memoryRepository,
    chatRepository: chatRepository,
    settings: () => settings,
    assistants: () => assistants,
    memoryV2: () => memoryV2,
    clock: () => schedulerNow,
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

  setUp(() async {
    schedulerNow = DateTime.now().toUtc();
    SharedPreferences.setMockInitialValues({});
    tempDir = await Directory.systemTemp.createTemp('kelivo_memory_pipeline_');
    previousPathProvider = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _FakePathProviderPlatform(tempDir.path);

    database = AppDatabase.open(file: File('${tempDir.path}/chat.sqlite'));
    final businessRepository = BusinessRepository(database);
    preferences = BusinessPreferences(businessRepository);
    chatRepository = ChatDatabaseRepository(database);
    memoryRepository = MemoryRepository(preferences);
    await chatRepository.ensureReady();
    await preferences.load();

    chatService = ChatService(existingRepository: chatRepository);
    await chatService.init();

    settings = SettingsProvider(preferences);
    await settings.loaded;
    await settings.setMemoryModel('openai', 'gpt-test');
    await settings.setMemoryPromptLang('zh');

    // Seed a listed model so existence check passes.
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

    modelPrompts = [];
    respondToModel = (_, _) async => jsonEncode({
      'memories': [],
      'observations': [],
      'corrections': [],
      'activity': null,
      'forgetRequests': [],
    });
    pipeline = createPipeline();
  });

  tearDown(() async {
    pipeline.dispose();
    memoryV2.dispose();
    PathProviderPlatform.instance = previousPathProvider;
    await chatService.close();
    await database.close();
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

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

  Assistant assistant({
    MemorySmartAddMode mode = MemorySmartAddMode.batched,
    MemoryWriteScope scope = MemoryWriteScope.alwaysGlobal,
  }) {
    return Assistant(
      id: 'a1',
      name: 'A1',
      enableMemory: true,
      autoOrganizeMemory: true,
      memorySmartAddMode: mode,
      memoryWriteScope: scope,
    );
  }

  List<({ChatMessage message, int order})> sampleWindow({
    required String conversationId,
    int endOrder = 3,
  }) {
    return [
      (
        message: ChatMessage(
          role: 'user',
          content: '我是大学生，学软件工程。',
          conversationId: conversationId,
        ),
        order: endOrder - 1,
      ),
      (
        message: ChatMessage(
          role: 'assistant',
          content: '了解了。',
          conversationId: conversationId,
        ),
        order: endOrder,
      ),
    ];
  }

  Future<({String conversationId, String assistantId})> scheduledConversation({
    int turns = 1,
    bool automatic = true,
    int threshold = 8,
  }) async {
    final owner = await assistants.addAssistant(name: 'Synthetic scheduler');
    await assistants.updateAssistant(
      assistants
          .getById(owner)!
          .copyWith(
            enableMemory: true,
            autoOrganizeMemory: automatic,
            memoryOrganizeEveryNTurns: threshold,
          ),
    );
    final conversation = await chatService.createConversation(
      title: 'Synthetic compensation',
      assistantId: owner,
    );
    for (var i = 0; i < turns; i++) {
      await chatService.addMessage(
        conversationId: conversation.id,
        role: 'user',
        content: 'Synthetic scheduling source $i',
      );
      await chatService.addMessage(
        conversationId: conversation.id,
        role: 'assistant',
        content: 'Synthetic reply $i',
      );
    }
    return (conversationId: conversation.id, assistantId: owner);
  }

  Future<MemoryJob> waitForJob(
    String conversationId,
    bool Function(MemoryJob) predicate,
  ) async {
    final elapsed = Stopwatch()..start();
    while (elapsed.elapsed < const Duration(seconds: 15)) {
      for (final job in await memoryRepository.adaptive.readJobs()) {
        if (job.conversationId == conversationId && predicate(job)) return job;
      }
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    throw StateError('Synthetic scheduler job did not reach expected state');
  }

  group('foreground compensation and durable backlog', () {
    test(
      'idle short chats bypass only turn count and store references',
      () async {
        final chat = await scheduledConversation();
        await pipeline.recoverPendingWork();
        expect(modelPrompts, isEmpty);
        schedulerNow = schedulerNow.add(const Duration(minutes: 16));
        await pipeline.recoverPendingWork();
        final job = await waitForJob(
          chat.conversationId,
          (job) =>
              job.type == MemoryJobType.extract &&
              job.state == MemoryJobState.completed,
        );
        expect(modelPrompts, hasLength(1));
        expect(job.userInitiated, isFalse);
        expect(
          jsonEncode(job.toJson()),
          isNot(contains('Synthetic scheduling source')),
        );
        expect(
          (await chatRepository.getConversation(
            chat.conversationId,
          ))!.lastMemoryExtractedOrder,
          1,
        );
      },
    );

    test('idle discovery cannot bypass disabled automatic learning', () async {
      await scheduledConversation(automatic: false);
      schedulerNow = schedulerNow.add(const Duration(minutes: 16));
      await pipeline.recoverPendingWork();
      expect(modelPrompts, isEmpty);
      expect(await memoryRepository.adaptive.readJobs(), isEmpty);
    });

    test(
      'automatic backlog survives service restart and drains below threshold',
      () async {
        final chat = await scheduledConversation(turns: 12);
        pipeline.scheduleIfNeeded(
          conversationId: chat.conversationId,
          assistantId: chat.assistantId,
        );
        final pending = await waitForJob(
          chat.conversationId,
          (job) =>
              job.type == MemoryJobType.extract &&
              job.state == MemoryJobState.pending &&
              job.checkpoint?['bypassThreshold'] == true,
        );
        expect(pending.userInitiated, isFalse);
        expect(modelPrompts, hasLength(1));
        expect(
          (await chatRepository.getConversation(
            chat.conversationId,
          ))!.lastMemoryExtractedOrder,
          19,
        );
        pipeline.dispose();
        pipeline = createPipeline();
        schedulerNow = schedulerNow.add(const Duration(seconds: 29));
        await pipeline.recoverPendingWork(interrupted: true);
        expect(modelPrompts, hasLength(1));
        schedulerNow = schedulerNow.add(const Duration(seconds: 2));
        await pipeline.recoverPendingWork();
        final done = await waitForJob(
          chat.conversationId,
          (job) =>
              job.id == pending.id && job.state == MemoryJobState.completed,
        );
        expect(done.retryCount, 0);
        expect(modelPrompts, hasLength(2));
        expect(
          (await chatRepository.getConversation(
            chat.conversationId,
          ))!.lastMemoryExtractedOrder,
          23,
        );
      },
    );

    test(
      'queued continuation is blocked when automatic learning is revoked',
      () async {
        final chat = await scheduledConversation(turns: 12);
        pipeline.scheduleIfNeeded(
          conversationId: chat.conversationId,
          assistantId: chat.assistantId,
        );
        final pending = await waitForJob(
          chat.conversationId,
          (job) =>
              job.state == MemoryJobState.pending &&
              job.checkpoint?['bypassThreshold'] == true,
        );
        await assistants.updateAssistant(
          assistants
              .getById(chat.assistantId)!
              .copyWith(autoOrganizeMemory: false),
        );
        schedulerNow = schedulerNow.add(const Duration(minutes: 1));
        await pipeline.recoverPendingWork();
        await waitForJob(
          chat.conversationId,
          (job) => job.id == pending.id && job.state == MemoryJobState.blocked,
        );
        expect(modelPrompts, hasLength(1));
        expect(
          (await chatRepository.getConversation(
            chat.conversationId,
          ))!.lastMemoryExtractedOrder,
          19,
        );
      },
    );
  });

  group('chat priority and global model arbitration', () {
    for (final temporary in [false, true]) {
      test('another chat delays memory; temporary=$temporary', () async {
        final chat = await scheduledConversation();
        final other = temporary
            ? await chatService.createDraftConversation(temporary: true)
            : await chatService.createConversation(title: 'Synthetic priority');
        final reply = await chatService.addMessage(
          conversationId: other.id,
          role: 'assistant',
          isStreaming: true,
          content: 'Synthetic streaming',
        );
        final result = pipeline.runNow(
          conversationId: chat.conversationId,
          assistantId: chat.assistantId,
        );
        await waitForJob(
          chat.conversationId,
          (job) => job.state == MemoryJobState.pending,
        );
        expect(modelPrompts, isEmpty);
        expect(chatService.hasActiveGenerations, isTrue);
        await chatService.updateMessage(reply.id, isStreaming: false);
        expect((await result).advanced, isTrue);
        expect(modelPrompts, hasLength(1));
      });
    }

    test(
      'Writer and independently requested consolidation never overlap',
      () async {
        final chat = await scheduledConversation();
        await memoryRepository.create(
          scope: MemoryScope.global,
          type: MemoryType.workflow,
          content: 'Synthetic authoritative source',
          source: MemorySource.manual,
        );
        final entered = Completer<void>();
        final release = Completer<void>();
        var active = 0;
        var peak = 0;
        respondToModel = (prompt, _) async {
          active++;
          if (active > peak) peak = active;
          try {
            if (prompt.contains('记忆写入器')) {
              entered.complete();
              await release.future;
              return jsonEncode({
                'memories': [],
                'observations': [],
                'corrections': [],
                'activity': null,
                'forgetRequests': [],
              });
            }
            return jsonEncode({
              'knowledge': {},
              'activeContexts': [],
              'suggestedMemoryChanges': [],
              'uncertainClaims': [],
            });
          } finally {
            active--;
          }
        };
        final writer = pipeline.runNow(
          conversationId: chat.conversationId,
          assistantId: chat.assistantId,
        );
        await entered.future;
        final consolidation = pipeline.consolidateScope(
          assistantId: chat.assistantId,
          conversationId: chat.conversationId,
          userInitiated: true,
        );
        await waitForJob(
          chat.conversationId,
          (job) =>
              job.type == MemoryJobType.consolidate &&
              job.state == MemoryJobState.running,
        );
        expect(modelPrompts, hasLength(1));
        release.complete();
        expect((await writer).advanced, isTrue);
        expect(await consolidation, isTrue);
        expect(peak, 1);
        expect(modelPrompts, hasLength(2));
      },
    );

    test(
      'failed windows back off and success resets retries for the next window',
      () async {
        final chat = await scheduledConversation(turns: 12);
        respondToModel = (_, _) async => 'synthetic malformed output';
        pipeline.scheduleIfNeeded(
          conversationId: chat.conversationId,
          assistantId: chat.assistantId,
        );
        final failed = await waitForJob(
          chat.conversationId,
          (job) => job.state == MemoryJobState.retryWait,
        );
        expect(
          (await chatRepository.getConversation(
            chat.conversationId,
          ))!.lastMemoryExtractedOrder,
          -1,
        );
        schedulerNow = schedulerNow.add(const Duration(seconds: 29));
        await pipeline.recoverPendingWork();
        expect(modelPrompts, hasLength(1));
        respondToModel = (_, _) async => jsonEncode({
          'memories': [],
          'observations': [],
          'corrections': [],
          'activity': null,
          'forgetRequests': [],
        });
        schedulerNow = schedulerNow.add(const Duration(seconds: 2));
        await pipeline.recoverPendingWork();
        final continued = await waitForJob(
          chat.conversationId,
          (job) => job.id == failed.id && job.state == MemoryJobState.pending,
        );
        expect(continued.retryCount, 0);
        expect(modelPrompts, hasLength(2));
        expect(
          (await chatRepository.getConversation(
            chat.conversationId,
          ))!.lastMemoryExtractedOrder,
          19,
        );
        schedulerNow = schedulerNow.add(const Duration(seconds: 31));
        await pipeline.recoverPendingWork();
        await waitForJob(
          chat.conversationId,
          (job) => job.id == failed.id && job.state == MemoryJobState.completed,
        );
        expect(modelPrompts, hasLength(3));
        expect(
          (await chatRepository.getConversation(
            chat.conversationId,
          ))!.lastMemoryExtractedOrder,
          23,
        );
      },
    );
  });

  group('§12.10 conversation summary double gate', () {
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

  group('buildConversationText', () {
    test('retains the same suffix after applying both text limits', () {
      final messages = List.generate(
        30,
        (i) => ChatMessage(
          role: 'user',
          conversationId: 'c',
          content: '$i-${'x' * 2100}',
        ),
      );
      final full = messages
          .map((m) => 'User: ${m.content.substring(0, 2000)}…')
          .join('\n\n');
      expect(
        MemoryPipelineService.buildConversationText(
          messages,
          MemoryPromptLang.en,
        ),
        '…${full.substring(full.length - 12000)}',
      );
    });
    test('uses zh/en prefixes and TextPart text only', () {
      final msgs = [
        ChatMessage(
          role: 'user',
          conversationId: 'c',
          parts: const [
            TextPart('hello  world'),
            ImagePart(uri: '/tmp/a.png'),
          ],
        ),
        ChatMessage(role: 'assistant', content: 'hi', conversationId: 'c'),
        ChatMessage(role: 'tool', content: 'ignored', conversationId: 'c'),
      ];
      final zh = MemoryPipelineService.buildConversationText(
        msgs,
        MemoryPromptLang.zh,
      );
      expect(zh, contains('用户：'));
      expect(zh, contains('助手：'));
      expect(zh, contains('hello  world'));
      expect(zh, isNot(contains('/tmp/a.png')));
      expect(zh, isNot(contains('[image:')));
      expect(zh, isNot(contains('ignored')));

      final en = MemoryPipelineService.buildConversationText(
        msgs,
        MemoryPromptLang.en,
      );
      expect(en, contains('User: '));
      expect(en, contains('Assistant: '));
    });
  });

  group('memory organize window', () {
    test(
      'worker bounds trimmed text and keeps Unicode intact at the prompt limit',
      () async {
        final convo = await chatService.createConversation(title: 'long text');
        final prefix = 'a' * 1999;
        final message = await chatService.addMessage(
          conversationId: convo.id,
          role: 'user',
          parts: [
            TextPart('\u2003$prefix'),
            const ReasoningPart('private'),
            TextPart('😀 \u0000${'b' * 100000}  '),
          ],
        );
        final rows = await chatRepository.getMessageTexts([
          message.id,
        ], trimmedPrefixLength: 2000);
        expect(rows.single.text, '$prefix😀');
        final prompt = MemoryPipelineService.buildConversationText([
          message,
        ], MemoryPromptLang.en);
        expect(prompt, 'User: $prefix…');
        expect(
          await chatService.generateSummarySource(convo.id, start: 0, end: 1),
          prefix,
        );
      },
    );

    test(
      'manual organize advances the saved watermark and excludes prior text on the next run',
      () async {
        final id = await assistants.addAssistant(name: 'Memory');
        await assistants.updateAssistant(
          assistants.getById(id)!.copyWith(enableMemory: true),
        );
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
        expect(
          modelPrompts.single,
          contains('"role":"user","text":"first question"'),
        );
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
        expect(
          modelPrompts.last,
          contains('"role":"user","text":"new question"'),
        );
        expect(modelPrompts.last, isNot(contains('first question')));
      },
    );

    test(
      '8,000 revisions visit oldest pending text and acknowledge only visited bounds',
      () async {
        final convo = await chatService.createConversation(
          title: 'long history',
        );
        await database.customStatement(
          '''
WITH RECURSIVE history(n) AS (
 SELECT 0 UNION ALL SELECT n + 1 FROM history WHERE n < 7999
)
INSERT INTO message_rows (id, conversation_id, role, timestamp, message_order)
SELECT 'm' || n, ?, CASE n % 2 WHEN 0 THEN 'user' ELSE 'assistant' END, n, n FROM history
''',
          [convo.id],
        );
        await database.customStatement(
          '''
INSERT INTO message_part_rows (conversation_id, revision_id, ordinal, kind, payload, created_at, updated_at)
SELECT conversation_id, id, 0, 'text', id, 0, 0 FROM message_rows WHERE conversation_id = ?
''',
          [convo.id],
        );
        final reader = _CountingTextRepository(database);
        final visited = <String>[];
        Future<({int startOrder, int endOrder, int length})?> read(
          int watermark,
          int turns, {
          int limit = 20,
        }) {
          visited.clear();
          return reader.readMemoryOrganizeWindow(
            convo.id,
            watermark: watermark,
            minAssistantTurns: turns,
            firstWindowLimit: 20,
            textPrefixLength: 2001,
            addText: (role, text) {
              visited.add(text);
              return visited.length < limit;
            },
          );
        }

        expect((await read(7998, 2))!.length, 0);
        expect(visited, isEmpty);
        expect(reader.textReads, isEmpty);
        expect(await read(7998, 1), (
          startOrder: 7999,
          endOrder: 7999,
          length: 1,
        ));
        expect(visited, ['m7999']);
        expect(reader.textReads, [1]);
        expect(await read(-1, 20), (startOrder: 0, endOrder: 19, length: 20));
        expect(visited, List.generate(20, (i) => 'm$i'));
        expect(await read(9, 20, limit: 3), (
          startOrder: 10,
          endOrder: 12,
          length: 3,
        ));
        expect(visited, ['m10', 'm11', 'm12']);
        expect(reader.textReads, [1, 20, 20]);
      },
    );

    test(
      'uses raw positions across gaps and only counts the selected revisions',
      () async {
        final convo = await chatService.createConversation(title: 'versions');
        Future<void> put(
          String id,
          String role,
          int order, {
          String? group,
          int version = 0,
          bool live = false,
          List<MessagePart>? parts,
        }) => chatRepository.putMessage(
          ChatMessage(
            id: id,
            conversationId: convo.id,
            role: role,
            content: id,
            parts: parts,
            groupId: group,
            version: version,
            isStreaming: live,
          ),
          messageOrder: order,
        );
        Future<List<String>?> window(
          int watermark,
          int minTurns, {
          int cap = 20,
        }) async {
          final contents = <String>[];
          final bounds = await chatRepository.readMemoryOrganizeWindow(
            convo.id,
            watermark: watermark,
            minAssistantTurns: minTurns,
            firstWindowLimit: cap,
            textPrefixLength: 2001,
            addText: (role, text) {
              contents.add(text);
              return true;
            },
          );
          return bounds == null ? null : contents;
        }

        await put('u', 'user', 10);
        await put('a', 'assistant', 20);
        await put('b', 'assistant', 35);
        await put(
          'a1',
          'assistant',
          90,
          group: 'a',
          version: 1,
          parts: const [
            TextPart('a'),
            ReasoningPart('private reasoning'),
            ImagePart(uri: 'photo.png'),
            TextPart('1'),
          ],
        );
        await put('u2', 'user', 100);
        expect(await window(-1, 3), isEmpty);
        expect(await window(-1, 2, cap: 1), ['u']);
        expect(await window(2, 1), ['a1', 'u2']);
        await chatService.setSelectedVersion(convo.id, 'a', 0);
        expect(await window(2, 1), isEmpty);
        expect(await window(0, 2), ['a', 'b', 'u2']);
        expect(await window(2, 0), ['u2']);
        await put('pending', 'assistant', 200, live: true);
        expect(await window(0, 0), isNull);
      },
    );
  });

  group('temporary conversations', () {
    test('are never organized into long-term memory', () async {
      // A temporary chat is discarded when the user leaves it, so distilling
      // it would outlive the conversation they asked to be throwaway.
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

      // The auto path must be just as silent.
      pipeline.scheduleIfNeeded(conversationId: temp.id, assistantId: 'a1');
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(
        await chatRepository.queryVisibleMemories(assistantId: 'a1'),
        isEmpty,
      );
    });
  });

  group('background refresh does not narrow the UI', () {
    test('reloadCurrentScope keeps a global listing intact', () async {
      // The global memory page loads every assistant. A background run knows
      // only the assistant it ran for, and passing that id would drop every
      // other assistant's entries from the open list.
      final memoryV2 = MemoryProviderV2(
        repository: memoryRepository,
        chatRepository: chatRepository,
      );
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
      expect(
        memoryV2.entries,
        hasLength(2),
        reason: 'a background reload must not change the visible scope',
      );

      // Same contract as ToolHandlerService.onMutated: a write for one
      // assistant must not collapse an open global listing.
      await memoryRepository.create(
        scope: MemoryScope.assistant,
        assistantId: 'a1',
        type: MemoryType.identity,
        content: 'Another a1 fact.',
        source: MemorySource.tool,
      );
      await memoryV2.reloadCurrentScope();
      expect(memoryV2.entries, hasLength(3));
      expect(
        memoryV2.entries.any((e) => e.assistantId == 'a2'),
        isTrue,
        reason: 'a1 tool writes must leave a2 entries visible',
      );
    });
  });

  group('adaptive Writer default path', () {
    for (final invalidate in ['none', 'edit', 'revoke']) {
      test('single model call; invalidation=$invalidate', () async {
        final id = await assistants.addAssistant(name: 'Writer');
        await assistants.updateAssistant(
          assistants.getById(id)!.copyWith(enableMemory: true),
        );
        final conversation = await chatService.createConversation(
          title: 'Synthetic Writer',
          assistantId: id,
        );
        final user = await chatService.addMessage(
          conversationId: conversation.id,
          role: 'user',
          content: 'Synthetic explicit fact',
        );
        respondToModel = (prompt, requestId) async {
          expect(prompt, contains(user.id));
          expect(requestId, isNotNull);
          if (invalidate == 'edit') {
            await chatRepository.updateMessageFields(
              user.id,
              parts: ChatMessage.partsWithReplacedText(
                user.parts,
                'Changed fact',
              ),
            );
          } else if (invalidate == 'revoke') {
            await assistants.updateAssistant(
              assistants.getById(id)!.copyWith(enableMemory: false),
            );
          }
          return jsonEncode({
            'memories': [
              {
                'content': 'Synthetic explicit fact',
                'kind': 'explicit',
                'type': 'workflow',
                'sourceMessageIds': [user.id],
                'validUntil': null,
              },
            ],
            'observations': [],
            'corrections': [],
            'activity': {
              'topic': 'Synthetic task',
              'currentTask': '',
              'decisions': [],
              'openQuestions': [],
              'sourceMessageIds': [user.id],
            },
            'forgetRequests': [],
          });
        };
        final result = await pipeline.runNow(
          conversationId: conversation.id,
          assistantId: id,
        );
        expect(modelPrompts, hasLength(1));
        expect(result.advanced, invalidate == 'none');
        final memories = await memoryRepository.readAll();
        expect(memories.length, invalidate == 'none' ? 1 : 0);
        if (memories.isNotEmpty) {
          expect(memories.single.metadata.evidence.single.messageId, user.id);
          expect(
            memories.single.metadata.evidenceKind,
            MemoryEvidenceKind.explicit,
          );
        }
        // Summary generation defaults off, even if the model ignores it.
        expect(await memoryRepository.adaptive.readActivities(), isEmpty);
        expect(
          (await chatRepository.getConversation(
            conversation.id,
          ))!.lastMemoryExtractedOrder,
          invalidate == 'none' ? 0 : -1,
        );
      });
    }

    test(
      'normalized exact text only adds evidence, never a second entry',
      () async {
        final id = await assistants.addAssistant(name: 'Writer');
        await assistants.updateAssistant(
          assistants.getById(id)!.copyWith(enableMemory: true),
        );
        final existing = await memoryRepository.create(
          scope: MemoryScope.global,
          type: MemoryType.workflow,
          content: 'User  likes   Flutter',
          source: MemorySource.extracted,
          metadata: MemoryMetadata(
            evidenceKind: MemoryEvidenceKind.observed,
            evidence: [
              MemoryEvidence(
                conversationId: 'earlier',
                messageId: 'earlier-user',
                scopeKey: 'global',
                sourceRevision: 7,
                observedAt: DateTime.utc(2026, 1, 1),
              ),
            ],
          ),
        );
        final orderedAt = existing.updatedAt;
        final conversation = await chatService.createConversation(
          title: 'Synthetic dedupe',
          assistantId: id,
        );
        final user = await chatService.addMessage(
          conversationId: conversation.id,
          role: 'user',
          content: 'Synthetic explicit fact',
        );
        respondToModel = (_, _) async => jsonEncode({
          'memories': [
            {
              'content': 'user likes flutter',
              'kind': 'explicit',
              'type': 'workflow',
              'sourceMessageIds': [user.id],
              'validUntil': null,
            },
          ],
          'observations': [],
          'corrections': [],
          'activity': null,
          'forgetRequests': [],
        });

        final result = await pipeline.runNow(
          conversationId: conversation.id,
          assistantId: id,
        );

        expect(result.advanced, isTrue);
        final memories = await memoryRepository.readAll();
        expect(memories, hasLength(1));
        final merged = memories.single;
        expect(merged.id, existing.id);
        expect(merged.updatedAt, orderedAt);
        expect(merged.metadata.evidenceKind, MemoryEvidenceKind.explicit);
        expect(
          merged.metadata.evidence.map((source) => source.messageId),
          containsAll(<String>['earlier-user', user.id]),
        );
        expect(merged.metadata.lastConfirmedAt, isNotNull);
      },
    );

    int writerAndJudgeCalls() => modelPrompts
        .where(
          (prompt) => prompt.contains('记忆写入器') || prompt.contains('记忆冲突判断器'),
        )
        .length;

    Future<MemoryEntry> seedFact(
      String content, {
      MemorySource origin = MemorySource.extracted,
    }) => memoryRepository.create(
      scope: MemoryScope.global,
      type: MemoryType.identity,
      content: content,
      source: origin,
      metadata: MemoryMetadata(
        evidenceKind: origin == MemorySource.manual
            ? MemoryEvidenceKind.manual
            : MemoryEvidenceKind.explicit,
        evidence: [
          MemoryEvidence(
            conversationId: 'earlier',
            messageId: 'earlier-user',
            scopeKey: 'global',
            sourceRevision: 7,
            observedAt: DateTime.utc(2026, 1, 1),
          ),
        ],
      ),
    );

    Map<String, dynamic> writerOutput(String messageId, String content) => {
      'memories': [
        {
          'content': content,
          'kind': 'explicit',
          'type': 'identity',
          'sourceMessageIds': [messageId],
          'validUntil': null,
        },
      ],
      'observations': <Object>[],
      'corrections': <Object>[],
      'activity': null,
      'forgetRequests': <Object>[],
    };

    test(
      'an overlapping candidate gets one judgment call and supersedes the old fact',
      () async {
        final id = await assistants.addAssistant(name: 'Writer');
        await assistants.updateAssistant(
          assistants.getById(id)!.copyWith(enableMemory: true),
        );
        final old = await seedFact('用户目前居住在北京');
        final conversation = await chatService.createConversation(
          title: 'Synthetic conflict',
          assistantId: id,
        );
        final user = await chatService.addMessage(
          conversationId: conversation.id,
          role: 'user',
          content: '我现在住在上海',
        );
        respondToModel = (prompt, _) async {
          if (prompt.contains('记忆冲突判断器')) {
            return jsonEncode({
              'decisions': [
                {'index': 1, 'decision': 'supersede', 'targetMemoryId': old.id},
              ],
            });
          }
          return jsonEncode(writerOutput(user.id, '用户目前居住在上海'));
        };

        final result = await pipeline.runNow(
          conversationId: conversation.id,
          assistantId: id,
        );

        expect(result.advanced, isTrue);
        expect(writerAndJudgeCalls(), 2);
        expect(
          modelPrompts.firstWhere((prompt) => prompt.contains('记忆冲突判断器')),
          contains(old.id),
        );
        final memories = await memoryRepository.readAll();
        expect(memories, hasLength(2));
        final previous = memories.firstWhere((entry) => entry.id == old.id);
        final current = memories.firstWhere((entry) => entry.id != old.id);
        expect(previous.status, MemoryStatus.archived);
        expect(previous.metadata.validity, MemoryValidity.superseded);
        expect(previous.metadata.supersededBy, current.id);
        expect(current.content, '用户目前居住在上海');
        expect(await memoryRepository.adaptive.readPendingFacts(), isEmpty);
      },
    );

    test('an independent candidate is added without a judgment call', () async {
      final id = await assistants.addAssistant(name: 'Writer');
      await assistants.updateAssistant(
        assistants.getById(id)!.copyWith(enableMemory: true),
      );
      await seedFact('用户喜欢喝咖啡');
      final conversation = await chatService.createConversation(
        title: 'Synthetic independent',
        assistantId: id,
      );
      final user = await chatService.addMessage(
        conversationId: conversation.id,
        role: 'user',
        content: '我养了一只猫',
      );
      respondToModel = (_, _) async =>
          jsonEncode(writerOutput(user.id, '用户养了一只猫'));

      final result = await pipeline.runNow(
        conversationId: conversation.id,
        assistantId: id,
      );

      expect(result.advanced, isTrue);
      expect(writerAndJudgeCalls(), 1);
      final memories = await memoryRepository.readAll();
      expect(memories, hasLength(2));
      expect(memories.map((entry) => entry.content), contains('用户养了一只猫'));
      expect(await memoryRepository.adaptive.readPendingFacts(), isEmpty);
    });

    test(
      'a failed judgment keeps the candidate pending and still commits the window',
      () async {
        final id = await assistants.addAssistant(name: 'Writer');
        await assistants.updateAssistant(
          assistants.getById(id)!.copyWith(enableMemory: true),
        );
        final old = await seedFact('用户目前居住在北京');
        final conversation = await chatService.createConversation(
          title: 'Synthetic judge failure',
          assistantId: id,
        );
        final user = await chatService.addMessage(
          conversationId: conversation.id,
          role: 'user',
          content: '我现在住在上海',
        );
        respondToModel = (prompt, _) async {
          if (prompt.contains('记忆冲突判断器')) {
            throw StateError('judge unavailable');
          }
          return jsonEncode(writerOutput(user.id, '用户目前居住在上海'));
        };

        final result = await pipeline.runNow(
          conversationId: conversation.id,
          assistantId: id,
        );

        expect(result.advanced, isTrue);
        expect(writerAndJudgeCalls(), 2);
        final memories = await memoryRepository.readAll();
        expect(memories, hasLength(1));
        expect(memories.single.id, old.id);
        expect(memories.single.status, MemoryStatus.active);
        final pending = await memoryRepository.adaptive.readPendingFacts();
        expect(pending, hasLength(1));
        expect(pending.single.content, '用户目前居住在上海');
        expect(pending.single.reason, 'judge_failed');
        expect(pending.single.attempts, 1);
        expect(pending.single.evidence.single.messageId, user.id);

        // The old fact is still active. A later conversation must judge the
        // persisted candidate again and commit its original source evidence.
        final laterConversation = await chatService.createConversation(
          title: 'Synthetic later conflict',
          assistantId: id,
        );
        await chatService.addMessage(
          conversationId: laterConversation.id,
          role: 'user',
          content: '今天天气不错',
        );
        respondToModel = (prompt, _) async {
          if (prompt.contains('记忆冲突判断器')) {
            return jsonEncode({
              'decisions': [
                {'index': 1, 'decision': 'supersede', 'targetMemoryId': old.id},
              ],
            });
          }
          return jsonEncode({
            'memories': <Object>[],
            'observations': <Object>[],
            'corrections': <Object>[],
            'activity': null,
            'forgetRequests': <Object>[],
          });
        };
        final next = await pipeline.runNow(
          conversationId: laterConversation.id,
          assistantId: id,
        );

        expect(next.advanced, isTrue);
        expect(writerAndJudgeCalls(), 4);
        expect(await memoryRepository.adaptive.readPendingFacts(), isEmpty);
        final resolved = await memoryRepository.readAll();
        expect(resolved, hasLength(2));
        final current = resolved.firstWhere((entry) => entry.id != old.id);
        expect(current.content, '用户目前居住在上海');
        expect(
          current.metadata.evidence.single.conversationId,
          conversation.id,
        );
        expect(current.metadata.evidence.single.messageId, user.id);
        expect(
          resolved.firstWhere((entry) => entry.id == old.id).status,
          MemoryStatus.archived,
        );
        expect(
          (await chatRepository.getConversation(
            laterConversation.id,
          ))!.lastMemoryExtractedOrder,
          greaterThan(-1),
        );
      },
    );

    test(
      'manual retry resolves a parked fact without extracting old messages',
      () async {
        final id = await assistants.addAssistant(name: 'Writer');
        await assistants.updateAssistant(
          assistants
              .getById(id)!
              .copyWith(enableMemory: true, autoOrganizeMemory: false),
        );
        final old = await seedFact('用户目前居住在北京');
        final conversation = await chatService.createConversation(
          title: 'Synthetic parked conflict',
          assistantId: id,
        );
        final user = await chatService.addMessage(
          conversationId: conversation.id,
          role: 'user',
          content: '我现在住在上海',
        );
        final evidence = await chatRepository.readMemoryEvidence(
          conversationId: conversation.id,
          assistantId: id,
          scopeKey: 'global',
          messageIds: [user.id],
          observedAt: DateTime.now().toUtc(),
        );
        final now = DateTime.now().toUtc();
        final fact = MemoryPendingFact(
          id: 'manual-pending',
          scopeKey: 'global',
          assistantId: id,
          conversationId: conversation.id,
          content: '用户目前居住在上海',
          type: MemoryType.identity,
          evidenceKind: MemoryEvidenceKind.explicit,
          evidence: evidence,
          sourceRevision: 0,
          attempts: 3,
          reason: 'judge_failed',
          createdAt: now,
          lastAttemptAt: now,
          validUntil: now.add(const Duration(days: 10)),
        );
        await memoryRepository.applyWriterResult(
          result: const MemoryWriterResult(
            memories: [],
            observations: [],
            corrections: [],
            activity: null,
            forgetRequests: [],
          ),
          scopeKey: 'global',
          conversationId: conversation.id,
          assistantId: id,
          sourceRevision: 0,
          expectedMemories: await memoryRepository.readAll(),
          canCommit: () => true,
          validateEvidence: (sources) => chatRepository.validateMemoryEvidence(
            evidence: sources,
            assistantId: id,
          ),
          acknowledge: () => chatRepository
              .setConversationLastMemoryExtractedOrder(conversation.id, 0),
          pending: MemoryPendingUpdate(upserts: [fact]),
        );
        respondToModel = (prompt, _) async {
          if (prompt.contains('记忆冲突判断器')) {
            return jsonEncode({
              'decisions': [
                {'index': 1, 'decision': 'supersede', 'targetMemoryId': old.id},
              ],
            });
          }
          return jsonEncode({'claims': <Object>[]});
        };
        expect(await pipeline.retryPendingFact(fact), isTrue);
        expect(writerAndJudgeCalls(), 1);
        expect(modelPrompts.any((prompt) => prompt.contains('记忆写入器')), isFalse);
        expect(await memoryRepository.adaptive.readPendingFacts(), isEmpty);
        final current = (await memoryRepository.readAll()).firstWhere(
          (entry) => entry.id != old.id,
        );
        expect(current.metadata.validUntil, fact.validUntil);
        expect(current.metadata.evidence.single.messageId, user.id);
        expect(
          (await chatRepository.getConversation(
            conversation.id,
          ))!.lastMemoryExtractedOrder,
          0,
        );
      },
    );

    test('an expired parked fact is removed without a model call', () async {
      final id = await assistants.addAssistant(name: 'Writer');
      await assistants.updateAssistant(
        assistants.getById(id)!.copyWith(enableMemory: true),
      );
      final conversation = await chatService.createConversation(
        title: 'Synthetic expired candidate',
        assistantId: id,
      );
      final now = DateTime.now().toUtc();
      final fact = MemoryPendingFact(
        id: 'expired-parked',
        scopeKey: 'global',
        assistantId: id,
        conversationId: conversation.id,
        content: 'Synthetic past plan',
        type: MemoryType.identity,
        evidenceKind: MemoryEvidenceKind.explicit,
        evidence: [
          MemoryEvidence(
            conversationId: conversation.id,
            messageId: 'no-longer-needed',
            scopeKey: 'global',
            sourceRevision: 1,
            observedAt: now,
          ),
        ],
        sourceRevision: 0,
        attempts: 3,
        reason: 'judge_failed',
        createdAt: now,
        lastAttemptAt: now,
        validUntil: DateTime.utc(2000),
      );
      await preferences.setString(
        'memory_pending_fact_v1',
        jsonEncode([fact.toJson()]),
      );
      respondToModel = (_, _) async => throw StateError('must not call model');
      expect(await pipeline.retryPendingFact(fact), isTrue);
      expect(modelPrompts, isEmpty);
      expect(await memoryRepository.adaptive.readPendingFacts(), isEmpty);
      expect(await memoryRepository.readAll(), isEmpty);
      expect(
        (await chatRepository.getConversation(
          conversation.id,
        ))!.lastMemoryExtractedOrder,
        -1,
      );
    });

    test(
      'an unresolved forget request still commits the writer window',
      () async {
        final id = await assistants.addAssistant(name: 'Writer');
        await assistants.updateAssistant(
          assistants.getById(id)!.copyWith(enableMemory: true),
        );
        final conversation = await chatService.createConversation(
          title: 'Synthetic unresolved forgetting',
          assistantId: id,
        );
        final user = await chatService.addMessage(
          conversationId: conversation.id,
          role: 'user',
          content: '我养了一只猫，请忘记之前那件事',
        );
        respondToModel = (_, _) async => jsonEncode(
          writerOutput(user.id, '用户养了一只猫')
            ..['forgetRequests'] = [
              {
                'content': '忘记之前那件事',
                'targetMemoryIds': <String>[],
                'sourceMessageIds': [user.id],
              },
            ],
        );
        final result = await pipeline.runNow(
          conversationId: conversation.id,
          assistantId: id,
        );
        expect(result.advanced, isTrue);
        expect((await memoryRepository.readAll()).single.content, '用户养了一只猫');
        expect(await memoryRepository.adaptive.readForgetIntents(), isEmpty);
        expect(
          (await chatRepository.getConversation(
            conversation.id,
          ))!.lastMemoryExtractedOrder,
          0,
        );
      },
    );

    test(
      'a protected fact is never replaced; the candidate stays pending',
      () async {
        final id = await assistants.addAssistant(name: 'Writer');
        await assistants.updateAssistant(
          assistants.getById(id)!.copyWith(enableMemory: true),
        );
        final old = await seedFact('用户目前居住在北京', origin: MemorySource.manual);
        final conversation = await chatService.createConversation(
          title: 'Synthetic protected',
          assistantId: id,
        );
        final user = await chatService.addMessage(
          conversationId: conversation.id,
          role: 'user',
          content: '我现在住在上海',
        );
        respondToModel = (prompt, _) async {
          if (prompt.contains('记忆冲突判断器')) {
            return jsonEncode({
              'decisions': [
                {'index': 1, 'decision': 'update', 'targetMemoryId': old.id},
              ],
            });
          }
          return jsonEncode(writerOutput(user.id, '用户目前居住在上海'));
        };

        final result = await pipeline.runNow(
          conversationId: conversation.id,
          assistantId: id,
        );

        expect(result.advanced, isTrue);
        expect(writerAndJudgeCalls(), 2);
        final memories = await memoryRepository.readAll();
        expect(memories, hasLength(1));
        expect(memories.single.id, old.id);
        expect(memories.single.status, MemoryStatus.active);
        expect(memories.single.content, '用户目前居住在北京');
        expect(memories.single.revision, old.revision);
        final pending = await memoryRepository.adaptive.readPendingFacts();
        expect(pending, hasLength(1));
        expect(pending.single.reason, 'protected_target');
      },
    );
  });

  group('processWindow watermark + short-circuit', () {
    test('Gatekeeper false advances watermark and skips Extract', () async {
      await seedAssistant('a1');
      final convo = await chatService.createConversation(
        title: 't',
        assistantId: 'a1',
      );
      expect(convo.lastMemoryExtractedOrder, -1);

      var calls = 0;
      final result = await pipeline.processWindow(
        conversationId: convo.id,
        assistant: assistant(),
        settings: settings,
        watermark: -1,
        window: sampleWindow(conversationId: convo.id, endOrder: 5),
        llmCall: (prompt) async {
          calls++;
          expect(prompt, contains('分析以下对话'));
          return '<gate><user_memory>false</user_memory></gate>';
        },
      );
      expect(result.advanced, isTrue);
      expect(result.gate, MemoryGateParseResult.skip);
      expect(calls, 1); // no Extract
      expect(convo.lastMemoryExtractedOrder, 5);
    });

    test('Gatekeeper malformed does not advance', () async {
      await seedAssistant('a1');
      final convo = await chatService.createConversation(
        title: 't',
        assistantId: 'a1',
      );
      final result = await pipeline.processWindow(
        conversationId: convo.id,
        assistant: assistant(),
        settings: settings,
        watermark: -1,
        window: sampleWindow(conversationId: convo.id, endOrder: 2),
        llmCall: (_) async => '???',
      );
      expect(result.advanced, isFalse);
      expect(result.gate, MemoryGateParseResult.malformed);
      expect(convo.lastMemoryExtractedOrder, -1);
    });

    test(
      'repeated request failures never acknowledge unread messages',
      () async {
        await seedAssistant('a1');
        final convo = await chatService.createConversation(
          title: 'retry',
          assistantId: 'a1',
        );
        for (var attempt = 0; attempt < 5; attempt++) {
          final result = await pipeline.processWindow(
            conversationId: convo.id,
            assistant: assistant(),
            settings: settings,
            watermark: -1,
            window: sampleWindow(conversationId: convo.id, endOrder: 4),
            llmCall: (_) async => throw StateError('offline'),
          );
          expect(result.advanced, isFalse);
          expect(result.forcedAdvance, isFalse);
          expect(convo.lastMemoryExtractedOrder, -1);
          expect(
            (await chatRepository.getConversation(
              convo.id,
            ))!.lastMemoryExtractedOrder,
            -1,
          );
        }
      },
    );

    test('Extract malformed does not advance', () async {
      await seedAssistant('a1');
      final convo = await chatService.createConversation(
        title: 't',
        assistantId: 'a1',
      );
      var step = 0;
      final result = await pipeline.processWindow(
        conversationId: convo.id,
        assistant: assistant(),
        settings: settings,
        watermark: -1,
        window: sampleWindow(conversationId: convo.id, endOrder: 4),
        llmCall: (_) async {
          step++;
          if (step == 1) {
            return '<gate><user_memory>true</user_memory></gate>';
          }
          return 'no extracted tag';
        },
      );
      expect(result.advanced, isFalse);
      expect(result.error, 'extract_parse_failed');
      expect(convo.lastMemoryExtractedOrder, -1);
    });

    test('successful extract + smart add advances watermark', () async {
      await seedAssistant('a1');
      final convo = await chatService.createConversation(
        title: 't',
        assistantId: 'a1',
      );
      var step = 0;
      final result = await pipeline.processWindow(
        conversationId: convo.id,
        assistant: assistant(mode: MemorySmartAddMode.perItem),
        settings: settings,
        watermark: -1,
        window: sampleWindow(conversationId: convo.id, endOrder: 7),
        llmCall: (prompt) async {
          step++;
          if (step == 1) {
            return '<gate><user_memory>true</user_memory></gate>';
          }
          if (step == 2) {
            return '''
<extracted>
<item type="identity">用户是大学生，学习软件工程。</item>
</extracted>
''';
          }
          // Smart Add per-item
          return jsonEncode({
            'action': 'NEW',
            'targetId': null,
            'mergedContent': null,
            'relatedIds': <String>[],
          });
        },
      );
      expect(result.advanced, isTrue);
      expect(result.extractedCount, 1);
      expect(convo.lastMemoryExtractedOrder, 7);
      final entries = await chatRepository.queryVisibleMemories(
        assistantId: 'a1',
        type: MemoryType.identity,
      );
      expect(entries, isNotEmpty);
      expect(entries.first.source, MemorySource.extracted);
    });

    test('user prompt override is used for Gatekeeper', () async {
      await seedAssistant('a1');
      await settings.setMemoryGatePromptZh('OVERRIDE-GATE {{conversation}}');
      final convo = await chatService.createConversation(
        title: 't',
        assistantId: 'a1',
      );
      String? seen;
      await pipeline.processWindow(
        conversationId: convo.id,
        assistant: assistant(),
        settings: settings,
        watermark: -1,
        window: sampleWindow(conversationId: convo.id),
        llmCall: (prompt) async {
          seen = prompt;
          return '<gate><user_memory>false</user_memory></gate>';
        },
      );
      expect(seen, startsWith('OVERRIDE-GATE '));
      expect(seen, isNot(contains(MemoryPrompts.gateZh.substring(0, 8))));
    });
  });

  group('profile access during memory organization', () {
    for (final (enabled, revokeDuring) in [
      (false, null),
      (true, 'extract'),
      (true, 'distill'),
      (true, 'retry'),
      (true, null),
    ]) {
      test('profile enabled=$enabled, revoked during $revokeDuring', () async {
        final id = await assistants.addAssistant(name: 'Memory');
        Future<void> setAccess(bool value) => assistants.updateAssistant(
          assistants
              .getById(id)!
              .copyWith(
                enableMemory: true,
                useUserProfile: value,
                memorySmartAddMode: MemorySmartAddMode.perItem,
              ),
        );
        await setAccess(enabled);
        final chat = await chatService.createConversation(
          title: 'Profile test',
          assistantId: id,
        );
        await chatService.addMessage(
          conversationId: chat.id,
          role: 'user',
          content: 'I build apps.',
        );
        await memoryRepository.putProfileField(
          'preferred_name',
          'ProfileBefore',
          MemorySource.manual,
        );
        await settings.setMemoryGatePromptZh('gate {{conversation}}');
        await settings.setMemoryExtractPromptZh('extract {{conversation}}');
        await settings.setMemoryProfileDistillPromptZh(
          'distill {{profileBlock}}',
        );
        var profileAttempts = 0;
        respondToModel = (prompt, requestId) async {
          if (prompt.startsWith('gate ')) {
            return '<gate><user_memory>true</user_memory></gate>';
          }
          if (prompt.startsWith('extract ')) {
            if (revokeDuring == 'extract') await setAccess(false);
            return '<extracted><item type="identity">Builds apps.</item></extracted>';
          }
          if (prompt.startsWith('distill ')) {
            if (revokeDuring == 'distill') await setAccess(false);
            if (revokeDuring == 'retry') {
              final server = await HttpServer.bind(
                InternetAddress.loopbackIPv4,
                0,
              );
              final previous = AutoRetryConfig.current;
              AutoRetryConfig.current = previous.copyWith(
                enabled: true,
                maxRetries: 1,
                initialDelayMs: 500,
                jitter: false,
              );
              final revoked = Completer<void>();
              server.listen((request) async {
                await request.drain<void>();
                profileAttempts++;
                request.response.statusCode = HttpStatus.tooManyRequests;
                await request.response.close();
                if (!revoked.isCompleted) {
                  await setAccess(false);
                  revoked.complete();
                }
              });
              try {
                return await HttpOverrides.runWithHttpOverrides(
                  () => ChatApiService.generateText(
                    config: ProviderConfig(
                      id: 'profile-test',
                      name: 'Profile test',
                      enabled: true,
                      apiKey: 'test',
                      baseUrl: 'http://127.0.0.1:${server.port}/v1',
                      providerType: ProviderKind.openai,
                    ),
                    modelId: 'test',
                    prompt: prompt,
                    requestId: requestId,
                  ),
                  _LoopbackHttpOverrides(),
                );
              } finally {
                try {
                  await revoked.future.timeout(const Duration(seconds: 5));
                } finally {
                  AutoRetryConfig.current = previous;
                  await server.close(force: true);
                }
              }
            }
            return '{"fields":[{"key":"preferred_name","value":"ProfileAfter"}]}';
          }
          return '{"action":"NEW"}';
        };

        expect(
          (await pipeline.runNow(
            conversationId: chat.id,
            assistantId: id,
          )).advanced,
          isTrue,
        );
        expect(
          (await chatRepository.queryVisibleMemories(
            assistantId: id,
          )).single.content,
          'Builds apps.',
        );
        expect(
          modelPrompts.any((prompt) => prompt.contains('ProfileBefore')),
          enabled && revokeDuring != 'extract',
        );
        expect(
          (await chatRepository.readProfileFields()).single.value,
          enabled && revokeDuring == null ? 'ProfileAfter' : 'ProfileBefore',
        );
        if (revokeDuring == 'retry') expect(profileAttempts, 1);
      });
    }
  });

  group('Distiller parse malformed fails cleanly', () {
    test('bad distiller JSON does not throw and still advances', () async {
      await seedAssistant('a1');
      final convo = await chatService.createConversation(
        title: 't',
        assistantId: 'a1',
      );
      var step = 0;
      final result = await pipeline.processWindow(
        conversationId: convo.id,
        assistant: assistant(mode: MemorySmartAddMode.perItem),
        settings: settings,
        watermark: -1,
        window: sampleWindow(conversationId: convo.id, endOrder: 9),
        llmCall: (_) async {
          step++;
          if (step == 1) {
            return '<gate><user_memory>true</user_memory></gate>';
          }
          if (step == 2) {
            return '<extracted><item type="identity">用户希望被称为小明。</item></extracted>';
          }
          if (step == 3) {
            return jsonEncode({'action': 'NEW', 'relatedIds': <String>[]});
          }
          // Distiller
          return 'not-json';
        },
      );
      expect(result.advanced, isTrue);
      expect(convo.lastMemoryExtractedOrder, 9);
    });
  });

  group('clearAdaptiveMemory new learning boundary', () {
    test(
      'clears derived memory and never re-learns earlier messages',
      () async {
        await seedAssistant('a1');
        final convo = await chatService.createConversation(
          title: 'boundary',
          assistantId: 'a1',
        );
        await chatRepository.putMessage(
          ChatMessage(
            id: 'before-user',
            conversationId: convo.id,
            role: 'user',
            content: 'Synthetic earlier message',
          ),
          messageOrder: 0,
        );
        await chatRepository.putMessage(
          ChatMessage(
            id: 'before-assistant',
            conversationId: convo.id,
            role: 'assistant',
            content: 'Synthetic earlier reply',
          ),
          messageOrder: 1,
        );
        await memoryRepository.create(
          scope: MemoryScope.global,
          type: MemoryType.workflow,
          content: 'Synthetic fact',
          source: MemorySource.manual,
        );
        await memoryRepository.putProfileField(
          'occupation',
          'Synthetic occupation',
          MemorySource.distilled,
        );

        await pipeline.clearAdaptiveMemory();

        expect(await memoryRepository.readAll(), isEmpty);
        expect(await chatRepository.readProfileFields(), isEmpty);
        expect(convo.lastMemoryExtractedOrder, 1);
        expect(
          (await chatRepository.getConversation(
            convo.id,
          ))!.lastMemoryExtractedOrder,
          1,
        );

        await chatRepository.putMessage(
          ChatMessage(
            id: 'after-user',
            conversationId: convo.id,
            role: 'user',
            content: 'Synthetic later message',
          ),
          messageOrder: 2,
        );
        final window = await chatRepository.readMemoryWriterWindow(
          conversationId: convo.id,
          assistantId: 'a1',
          scopeKey: 'global',
          watermark: convo.lastMemoryExtractedOrder,
          minAssistantTurns: 0,
          now: DateTime.now().toUtc(),
        );
        expect(window, isNotNull);
        expect(window!.messages.map((message) => message.id), ['after-user']);
      },
    );
  });
}
