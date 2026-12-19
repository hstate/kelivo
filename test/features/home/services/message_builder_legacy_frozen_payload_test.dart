import 'dart:io';

import 'package:Kelivo/core/database/app_database.dart';
import 'package:Kelivo/core/database/business_data.dart';
import 'package:Kelivo/core/database/business_preferences.dart';
import 'package:Kelivo/core/database/business_repository.dart';
import 'package:Kelivo/core/database/chat_database_repository.dart';
import 'package:Kelivo/core/models/assistant.dart';
import 'package:Kelivo/core/models/chat_message.dart';
import 'package:Kelivo/core/models/conversation.dart';
import 'package:Kelivo/core/providers/settings_provider.dart';
import 'package:Kelivo/core/services/chat/chat_service.dart';
import 'package:Kelivo/core/services/memory/memory_block_builder.dart';
import 'package:Kelivo/core/services/memory/memory_legacy_guard.dart';
import 'package:Kelivo/core/services/memory/memory_prompts.dart';
import 'package:Kelivo/features/home/services/manual_memory_frozen_input.dart';
import 'package:Kelivo/features/home/services/message_builder_service.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeBuildContext implements BuildContext {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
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

class _FakeChatService extends ChatService {
  _FakeChatService({this.persistedMessages = const []});

  final List<ChatMessage> persistedMessages;

  @override
  List<ChatMessage> getMessages(String conversationId) {
    return persistedMessages
        .where((message) => message.conversationId == conversationId)
        .toList();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  late AppDatabase database;
  late BusinessPreferences preferences;
  late ChatDatabaseRepository chatRepository;
  late SettingsProvider settings;
  late Directory tempDir;
  late PathProviderPlatform previousPathProvider;

  Future<void> openHarness() async {
    SharedPreferences.setMockInitialValues({});
    tempDir = await Directory.systemTemp.createTemp('kelivo_frozen_payload_');
    previousPathProvider = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _FakePathProviderPlatform(tempDir.path);
    database = AppDatabase(
      NativeDatabase.memory(
        setup: (raw) => raw.execute('PRAGMA foreign_keys = ON;'),
      ),
    );
    final businessRepository = BusinessRepository(database);
    preferences = BusinessPreferences(businessRepository);
    chatRepository = ChatDatabaseRepository(database);
    await chatRepository.ensureReady();
    await preferences.load();
    MemoryLegacyGuard.reset();
    settings = SettingsProvider(preferences);
    await settings.loaded;
    settings.bindMemoryLegacyGuard();
  }

  Future<void> closeHarness() async {
    MemoryLegacyGuard.reset();
    PathProviderPlatform.instance = previousPathProvider;
    await database.close();
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  }

  Future<Conversation> seedConversation(String id) async {
    final conversation = Conversation(id: id, title: id);
    await chatRepository.putConversation(conversation);
    return conversation;
  }

  Future<ChatMessage> seedUserMessage({
    required String id,
    required String conversationId,
    String content = 'hello',
  }) async {
    final message = ChatMessage(
      id: id,
      role: 'user',
      content: content,
      conversationId: conversationId,
    );
    await chatRepository.putMessage(message);
    return message;
  }

  MessageBuilderService buildService(List<ChatMessage> messages) {
    return MessageBuilderService(
      chatService: _FakeChatService(persistedMessages: messages),
      contextProvider: _FakeBuildContext(),
      chatRepository: chatRepository,
    );
  }

  const assistant = Assistant(
    id: 'assistant-1',
    name: 'Test',
    enableMemory: true,
    messageTemplate: '{{ message }}',
  );

  Future<String> resolveFrozen(
    MessageBuilderService service, {
    required ChatMessage message,
    required Conversation conversation,
  }) {
    return service.resolvePromptContent(
      message: message,
      processedUserBody: 'hello',
      assistant: assistant,
      conversation: conversation,
      settings: settings,
      apiMessages: const [],
      readFrozenPrompt: true,
      freezePrompt: false,
    );
  }

  String markedSnapshotPrefix() => MemoryBlockBuilder.buildFullSnapshotPrefix(
    MemoryBlockBuilder.buildProfileBlock(
      fields: const [],
      lang: MemoryPromptLang.zh,
    ),
    MemoryBlockBuilder.buildMemoryBlock(
      visible: const [],
      totalByType: const {},
      lang: MemoryPromptLang.zh,
      maxItems: 10,
    ),
    MemoryPromptLang.zh,
  );

  group('_legacyAwareFrozenPayload', () {
    setUp(openHarness);
    tearDown(closeHarness);

    test('ordinary payload without the marker is returned unchanged', () async {
      await settings.setLegacyMemoryMode(true);
      final conversation = await seedConversation('conv-plain');
      final message = await seedUserMessage(
        id: 'u-plain',
        conversationId: 'conv-plain',
      );
      await chatRepository.putMessagePrompt(
        revisionId: 'u-plain',
        conversationId: 'conv-plain',
        payload: 'ordinary frozen prompt',
        carriesMemorySnapshot: false,
      );
      final service = buildService([message]);

      expect(
        await resolveFrozen(
          service,
          message: message,
          conversation: conversation,
        ),
        'ordinary frozen prompt',
      );
    });

    test(
      'marked payload keeps its text untouched while legacy is off',
      () async {
        final conversation = await seedConversation('conv-keep');
        final message = await seedUserMessage(
          id: 'u-keep',
          conversationId: 'conv-keep',
        );
        final payload = '${markedSnapshotPrefix()}hello';
        await chatRepository.putMessagePrompt(
          revisionId: 'u-keep',
          conversationId: 'conv-keep',
          payload: payload,
          carriesMemorySnapshot: true,
        );
        final service = buildService([message]);

        expect(
          await resolveFrozen(
            service,
            message: message,
            conversation: conversation,
          ),
          payload,
        );
      },
    );

    test(
      'legacy mode strips a verified snapshot and keeps user text',
      () async {
        await settings.setLegacyMemoryMode(true);
        final conversation = await seedConversation('conv-strip');
        final message = await seedUserMessage(
          id: 'u-strip',
          conversationId: 'conv-strip',
        );
        await chatRepository.putMessagePrompt(
          revisionId: 'u-strip',
          conversationId: 'conv-strip',
          payload: '${markedSnapshotPrefix()}hello',
          carriesMemorySnapshot: true,
        );
        final service = buildService([message]);

        expect(
          await resolveFrozen(
            service,
            message: message,
            conversation: conversation,
          ),
          'hello',
        );
      },
    );

    test('malformed marked payload throws instead of replaying', () async {
      await settings.setLegacyMemoryMode(true);
      final conversation = await seedConversation('conv-bad');
      final message = await seedUserMessage(
        id: 'u-bad',
        conversationId: 'conv-bad',
      );
      await chatRepository.putMessagePrompt(
        revisionId: 'u-bad',
        conversationId: 'conv-bad',
        payload: 'unparseable marked snapshot',
        carriesMemorySnapshot: true,
      );
      final service = buildService([message]);

      await expectLater(
        resolveFrozen(service, message: message, conversation: conversation),
        throwsA(isA<UnverifiableMemorySnapshot>()),
      );
    });

    test('isolated route rejects malformed marked snapshots', () async {
      final conversation = await seedConversation('conv-isolated-bad');
      final message = await seedUserMessage(
        id: 'u-isolated-bad',
        conversationId: 'conv-isolated-bad',
      );
      await chatRepository.putMessagePrompt(
        revisionId: 'u-isolated-bad',
        conversationId: 'conv-isolated-bad',
        payload: 'unparseable isolated snapshot',
        carriesMemorySnapshot: true,
      );
      final service = buildService([message]);

      await expectLater(
        service.resolvePromptContent(
          message: message,
          processedUserBody: 'hello',
          assistant: assistant,
          conversation: conversation,
          settings: settings,
          apiMessages: const [],
          readFrozenPrompt: true,
          freezePrompt: false,
          isolatedMemory: true,
        ),
        throwsA(isA<UnverifiableMemorySnapshot>()),
      );
    });

    test(
      'a blocked guard strips verified snapshots and fails closed',
      () async {
        final conversation = await seedConversation('conv-guard');
        final message = await seedUserMessage(
          id: 'u-guard',
          conversationId: 'conv-guard',
        );
        await chatRepository.putMessagePrompt(
          revisionId: 'u-guard',
          conversationId: 'conv-guard',
          payload: '${markedSnapshotPrefix()}hello',
          carriesMemorySnapshot: true,
        );
        final service = buildService([message]);
        MemoryLegacyGuard.install(
          MemoryLegacyGuard.evaluate(const [
            'memory.engine.v1.exclude.YXNzaXN0YW50.dXNlcg',
          ]),
        );
        expect(settings.memoryInjectionAllowedByGuard, isFalse);

        expect(
          await resolveFrozen(
            service,
            message: message,
            conversation: conversation,
          ),
          'hello',
        );

        await chatRepository.putMessagePrompt(
          revisionId: 'u-guard',
          conversationId: 'conv-guard',
          payload: 'truncated marked snapshot',
          carriesMemorySnapshot: true,
        );
        await expectLater(
          resolveFrozen(service, message: message, conversation: conversation),
          throwsA(isA<UnverifiableMemorySnapshot>()),
        );
      },
    );
  });
}
