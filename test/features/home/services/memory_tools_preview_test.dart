import 'dart:convert';

import 'package:Kelivo/core/database/chat_database_repository.dart';
import 'package:Kelivo/core/models/assistant.dart';
import 'package:Kelivo/core/models/memory_entry.dart';
import 'package:Kelivo/core/providers/assistant_provider.dart';
import 'package:Kelivo/core/providers/mcp_provider.dart';
import 'package:Kelivo/core/providers/memory_provider_v2.dart';
import 'package:Kelivo/core/providers/settings_provider.dart';
import 'package:Kelivo/core/services/chat/chat_service.dart';
import 'package:Kelivo/core/services/mcp/mcp_tool_service.dart';
import 'package:Kelivo/core/services/memory/memory_pipeline.dart';
import 'package:Kelivo/core/services/memory/memory_repository.dart';
import 'package:Kelivo/core/services/memory/memory_tools.dart';
import 'package:Kelivo/features/home/services/local_tools_service.dart';
import 'package:Kelivo/features/home/services/tool_handler_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import '../../../support/business_test_harness.dart';

class _PreviewPipeline extends MemoryPipelineService {
  _PreviewPipeline({
    required ChatService chatService,
    required MemoryRepository repository,
    required ChatDatabaseRepository chatRepository,
    required SettingsProvider settings,
    required AssistantProvider assistants,
    required MemoryProviderV2 memoryV2,
  }) : super(
         chatService: chatService,
         repository: repository,
         chatRepository: chatRepository,
         settings: () => settings,
         assistants: () => assistants,
         memoryV2: () => memoryV2,
       );

  @override
  bool get usesIsolatedWriter => true;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late BusinessTestHarness harness;
  late ChatDatabaseRepository chatRepository;
  late MemoryRepository memoryRepository;
  late ChatService chatService;
  late SettingsProvider settings;
  late AssistantProvider assistants;
  late MemoryProviderV2 memoryV2;
  late Assistant configured;
  late _PreviewPipeline? pipeline;

  setUp(() async {
    harness = await createBusinessTestHarness();
    chatRepository = ChatDatabaseRepository(harness.database);
    await chatRepository.ensureReady();
    memoryRepository = MemoryRepository(harness.preferences);
    chatService = ChatService(existingRepository: chatRepository);
    settings = SettingsProvider(harness.preferences);
    assistants = AssistantProvider(preferences: harness.preferences);
    await Future.wait([settings.loaded, assistants.loaded]);
    final id = await assistants.addAssistant(name: 'Preview');
    configured = assistants
        .getById(id)!
        .copyWith(
          enableMemory: true,
          allowPastConversationRecall: true,
          searchEnabled: true,
          useUserProfile: true,
          localToolIds: [LocalToolNames.calculate],
        );
    await assistants.updateAssistant(configured);
    memoryV2 = MemoryProviderV2(
      repository: memoryRepository,
      chatRepository: chatRepository,
    );
    pipeline = null;
  });

  tearDown(() async {
    pipeline?.dispose();
    await chatService.close();
  });

  Future<ToolHandlerService> pump(
    WidgetTester tester, {
    required bool isolated,
  }) async {
    if (isolated) {
      pipeline = _PreviewPipeline(
        chatService: chatService,
        repository: memoryRepository,
        chatRepository: chatRepository,
        settings: settings,
        assistants: assistants,
        memoryV2: memoryV2,
      );
    }
    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider.value(value: settings),
          ChangeNotifierProvider.value(value: assistants),
          ChangeNotifierProvider(
            create: (_) => McpProvider(preferences: harness.preferences),
          ),
          ChangeNotifierProvider(create: (_) => McpToolService()),
          ChangeNotifierProvider.value(value: memoryV2),
          if (pipeline != null)
            Provider<MemoryPipelineService>.value(value: pipeline!),
        ],
        child: const MaterialApp(home: Scaffold(body: SizedBox())),
      ),
    );
    final context = tester.element(find.byType(SizedBox));
    return ToolHandlerService(contextProvider: context);
  }

  testWidgets('F02-T1 preview hides memory and history tool declarations', (
    tester,
  ) async {
    final service = await pump(tester, isolated: true);
    final defs = service.buildToolDefinitions(
      settings,
      configured,
      'openai',
      'gpt',
      false,
      isToolModel: (_, __) => true,
    );
    final names = {
      for (final def in defs) (def['function'] as Map)['name'] as String,
    };
    expect(names.intersection(MemoryTools.allToolNames), isEmpty);
    for (final legacy in MemoryTools.legacyToolNames) {
      expect(names, isNot(contains(legacy)));
    }
    expect(names, contains(LocalToolNames.calculate));
  });

  testWidgets('F02-T2 preview rejects direct memory tool calls without data', (
    tester,
  ) async {
    const marker = 'synthetic_secret_memory_marker';
    await tester.runAsync(
      () => memoryRepository.create(
        scope: MemoryScope.assistant,
        assistantId: configured.id,
        type: MemoryType.identity,
        content: marker,
        source: MemorySource.manual,
      ),
    );
    final service = await pump(tester, isolated: true);
    final handler = service.buildToolCallHandler(settings, configured)!;
    await tester.runAsync(() async {
      for (final name in MemoryTools.allToolNames) {
        final raw = await handler(name, {
          if (name == 'chat_search') 'query': marker,
          if (name == 'update_user_profile') ...{
            'key': 'preferred_name',
            'value': marker,
          },
          if (name.startsWith('memory_')) 'id': 'memory-1',
        });
        expect(raw, isA<String>(), reason: name);
        final decoded = jsonDecode(raw as String) as Map<String, dynamic>;
        expect(decoded['error'], 'tool_disabled', reason: name);
        expect(raw, isNot(contains(marker)), reason: name);
      }
    });
  });

  testWidgets('F02-T3 ordinary local tools still execute', (tester) async {
    final service = await pump(tester, isolated: true);
    final handler = service.buildToolCallHandler(settings, configured)!;
    final raw = await tester.runAsync(
      () => handler(LocalToolNames.calculate, const {'expression': '2+2'}),
    );
    expect(raw, isA<String>());
    final decoded = jsonDecode(raw as String) as Map<String, dynamic>;
    expect(decoded['error'], isNull);
    expect(decoded['expression'], '2+2');
  });

  testWidgets('F02-T5 legacy route keeps memory tool declarations', (
    tester,
  ) async {
    final service = await pump(tester, isolated: false);
    final defs = service.buildToolDefinitions(
      settings,
      configured,
      'openai',
      'gpt',
      false,
      isToolModel: (_, __) => true,
    );
    final names = {
      for (final def in defs) (def['function'] as Map)['name'] as String,
    };
    expect(names.containsAll(MemoryTools.enableMemoryToolNames), isTrue);
    expect(names, contains(MemoryTools.chatSearch));
  });
}
