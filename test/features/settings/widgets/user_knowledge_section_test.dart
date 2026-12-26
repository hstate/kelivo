import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:Kelivo/core/database/chat_database_repository.dart';
import 'package:Kelivo/core/models/adaptive_memory.dart';
import 'package:Kelivo/core/models/memory_entry.dart';
import 'package:Kelivo/core/models/reasoning_request.dart';
import 'package:Kelivo/core/providers/assistant_provider.dart';
import 'package:Kelivo/core/providers/memory_provider_v2.dart';
import 'package:Kelivo/core/providers/settings_provider.dart';
import 'package:Kelivo/core/services/chat/chat_service.dart';
import 'package:Kelivo/core/services/memory/adaptive_memory_store.dart';
import 'package:Kelivo/core/services/memory/memory_consolidator.dart';
import 'package:Kelivo/core/services/memory/memory_pipeline.dart';
import 'package:Kelivo/core/services/memory/memory_repository.dart';
import 'package:Kelivo/features/settings/widgets/memory_ui.dart';
import 'package:Kelivo/features/settings/widgets/user_knowledge_section.dart';
import 'package:Kelivo/l10n/app_localizations.dart';
import 'package:Kelivo/shared/widgets/custom_bottom_sheet.dart';
import 'package:Kelivo/shared/widgets/snackbar.dart';

import '../../../support/business_test_harness.dart';

class _TestHarness {
  _TestHarness({
    required this.settings,
    required this.assistants,
    required this.memoryV2,
    required this.pipeline,
    required this.store,
    required this.calls,
    required this.database,
  });

  final SettingsProvider settings;
  final AssistantProvider assistants;
  final MemoryProviderV2 memoryV2;
  final MemoryPipelineService pipeline;
  final AdaptiveMemoryStore store;
  final List<String> calls;
  final dynamic database;
}

Future<_TestHarness> _createHarness({
  bool withModel = true,
  Future<String> Function(String prompt)? onConsolidate,
}) async {
  SharedPreferences.setMockInitialValues({});
  final harness = await createBusinessTestHarness();
  final chatRepo = ChatDatabaseRepository(harness.database);
  await chatRepo.ensureReady();
  final chatService = ChatService(existingRepository: chatRepo);
  final settings = SettingsProvider(harness.preferences);
  await settings.loaded;
  if (withModel) {
    await settings.setMemoryModel('openai', 'gpt-test');
    final cfg = settings.getProviderConfig('openai');
    await settings.setProviderConfig(
      'openai',
      cfg.copyWith(models: ['gpt-test']),
    );
  }
  final assistants = AssistantProvider(
    preferences: harness.preferences,
    chatService: chatService,
  );
  await assistants.loaded;
  final memoryRepo = MemoryRepository(harness.preferences);
  final store = AdaptiveMemoryStore(
    preferences: harness.preferences,
    chatRepository: chatRepo,
  );
  final calls = <String>[];
  final consolidator = MemoryConsolidator(
    repository: memoryRepo,
    chatRepository: chatRepo,
    adaptiveStore: store,
    settings: () => settings,
    generateText:
        ({
          required config,
          required modelId,
          required prompt,
          String? conversationId,
          String? requestId,
          ReasoningRequest reasoning = ReasoningRequest.auto,
        }) async {
          calls.add(prompt);
          if (onConsolidate != null) return onConsolidate(prompt);
          return jsonEncode({
            'sections': [
              {
                'key': 'preferences',
                'claims': [
                  {
                    'id': 'claim_gen',
                    'text': 'Synthesized concise preference.',
                    'evidenceKind': 'explicit',
                    'sourceMemoryIds': <String>[],
                  },
                ],
              },
            ],
            'activeContexts': <Map<String, dynamic>>[],
          });
        },
  );
  final memoryV2 = MemoryProviderV2(
    repository: memoryRepo,
    chatRepository: chatRepo,
    adaptiveStore: store,
    consolidator: consolidator,
  );
  final pipeline = MemoryPipelineService(
    chatService: chatService,
    repository: memoryRepo,
    chatRepository: chatRepo,
    adaptiveStore: store,
    settings: () => settings,
    assistants: () => assistants,
    memoryV2: () => memoryV2,
  );
  return _TestHarness(
    settings: settings,
    assistants: assistants,
    memoryV2: memoryV2,
    pipeline: pipeline,
    store: store,
    calls: calls,
    database: harness.database,
  );
}

Widget _wrap(_TestHarness h, Widget child) {
  return MultiProvider(
    providers: [
      ChangeNotifierProvider.value(value: h.settings),
      ChangeNotifierProvider.value(value: h.assistants),
      ChangeNotifierProvider.value(value: h.memoryV2),
      Provider.value(value: h.pipeline),
    ],
    child: MaterialApp(
      locale: const Locale('en'),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: Scaffold(body: child),
    ),
  );
}

Future<void> _seedSnapshot(_TestHarness h, {String? lastError}) async {
  final source = await h.memoryV2.create(
    scope: MemoryScope.global,
    type: MemoryType.workflow,
    content: 'Prefers concise Dart examples.',
    source: MemorySource.manual,
    evidenceKind: MemoryEvidenceKind.explicit,
  );
  final now = DateTime.utc(2026, 12, 26, 1, 0);
  await h.store.saveKnowledge(
    UserKnowledgeSnapshot(
      id: 'global',
      scope: MemoryScope.global,
      revision: 1,
      generatedAt: now,
      lastError: lastError,
      sections: [
        KnowledgeSection(
          key: KnowledgeSectionKey.workingStyle,
          claims: [
            KnowledgeClaim(
              id: 'c1',
              text: 'Values minimal, maintainable changes.',
              evidenceKind: KnowledgeEvidenceKind.explicit,
              sourceMemoryIds: [source.id],
              updatedAt: now,
            ),
          ],
        ),
      ],
      activeContexts: [
        ActiveContextItem(
          id: 'ac1',
          topic: 'Adaptive Memory V2',
          description: 'Building Phase 3 UI',
          currentState: 'Reviewing widget tests',
          openQuestions: const ['Check desktop dialogs'],
          lastActiveAt: now,
        ),
      ],
    ),
  );
  await h.memoryV2.refreshAll();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  tearDown(() => AppSnackBarManager().dismissAll());

  testWidgets('shows empty state and AI disclaimer when snapshot is empty', (
    tester,
  ) async {
    final h = await _createHarness();
    addTearDown(() async {
      h.pipeline.dispose();
      await h.pipeline.waitForIdle();
      await h.database.close();
    });
    await h.memoryV2.refreshAll();

    await tester.pumpWidget(
      _wrap(
        h,
        const SingleChildScrollView(
          child: UserKnowledgeSection(scope: MemoryScope.global),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Nothing synthesized yet'), findsOneWidget);
    expect(
      find.text(
        'Synthesized by AI from accessible chats and memories; may be inaccurate.',
      ),
      findsOneWidget,
    );
  });

  for (final desktop in [false, true]) {
    testWidgets(
      'displays sections, active context, and evidence inspector (desktop=$desktop)',
      (tester) async {
        debugDefaultTargetPlatformOverride = desktop
            ? TargetPlatform.macOS
            : TargetPlatform.iOS;
        try {
          tester.view.physicalSize = desktop
              ? const Size(1200, 900)
              : const Size(390, 844);
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.resetPhysicalSize);
          addTearDown(tester.view.resetDevicePixelRatio);

          final h = await _createHarness();
          addTearDown(() async {
            h.pipeline.dispose();
            await h.pipeline.waitForIdle();
            await h.database.close();
          });
          await _seedSnapshot(h);

          await tester.pumpWidget(
            _wrap(
              h,
              const SingleChildScrollView(
                child: UserKnowledgeSection(scope: MemoryScope.global),
              ),
            ),
          );
          await tester.pumpAndSettle();

          expect(find.text('Working style'), findsOneWidget);
          expect(
            find.text('Values minimal, maintainable changes.'),
            findsOneWidget,
          );
          expect(find.text('Currently working on'), findsOneWidget);
          expect(find.text('Adaptive Memory V2'), findsOneWidget);
          expect(find.text('Reviewing widget tests'), findsOneWidget);

          await tester.tap(find.text('Based on 1 memories'));
          await tester.pumpAndSettle();

          expect(find.text('Supporting memories'), findsOneWidget);
          expect(find.text('Prefers concise Dart examples.'), findsOneWidget);
          expect(find.byType(Dialog), desktop ? findsOneWidget : findsNothing);
          expect(
            find.byType(CustomBottomSheet),
            desktop ? findsNothing : findsOneWidget,
          );
        } finally {
          debugDefaultTargetPlatformOverride = null;
        }
      },
    );
  }

  testWidgets('reject, correct, and delete actions update snapshot', (
    tester,
  ) async {
    final h = await _createHarness();
    addTearDown(() async {
      h.pipeline.dispose();
      await h.pipeline.waitForIdle();
      await h.database.close();
    });
    await _seedSnapshot(h);

    await tester.pumpWidget(
      _wrap(
        h,
        const SingleChildScrollView(
          child: UserKnowledgeSection(scope: MemoryScope.global),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Reject claim.
    await tester.tap(find.byTooltip('Reject'));
    await tester.pumpAndSettle();
    expect(h.memoryV2.globalKnowledge?.allClaims, isEmpty);
    expect(h.memoryV2.globalKnowledge?.rejectedClaims, hasLength(1));

    // Re-seed and test Correct claim.
    await _seedSnapshot(h);
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Correct'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byType(TextField),
      'Prefers thorough architecture diagrams.',
    );
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(h.memoryV2.globalKnowledge?.allClaims, isEmpty);
    expect(
      h.memoryV2.entries.any(
        (e) =>
            e.source == MemorySource.manual &&
            e.content == 'Prefers thorough architecture diagrams.',
      ),
      isTrue,
    );

    // Re-seed and test Delete claim (does not add to rejectedClaims).
    await _seedSnapshot(h);
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Delete'));
    await tester.pumpAndSettle();
    expect(h.memoryV2.globalKnowledge?.allClaims, isEmpty);
    expect(h.memoryV2.globalKnowledge?.rejectedClaims, isEmpty);
    AppSnackBarManager().dismissAll();
    await tester.pumpAndSettle();
  });

  testWidgets(
    'incremental update and confirmed full rebuild call consolidator',
    (tester) async {
      final h = await _createHarness();
      addTearDown(() async {
        h.pipeline.dispose();
        await h.pipeline.waitForIdle();
        await h.database.close();
      });
      await _seedSnapshot(h);

      await tester.pumpWidget(
        _wrap(
          h,
          const SingleChildScrollView(
            child: UserKnowledgeSection(scope: MemoryScope.global),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('Incremental update'));
      await tester.pumpAndSettle();
      expect(h.calls, hasLength(1));

      await tester.tap(find.text('Full rebuild'));
      await tester.pumpAndSettle();
      expect(find.text('Rebuild knowledge from scratch?'), findsOneWidget);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(h.calls, hasLength(1));

      await tester.tap(find.text('Full rebuild'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Rebuild'));
      await tester.pumpAndSettle();
      expect(h.calls, hasLength(2));
      AppSnackBarManager().dismissAll();
      await tester.pumpAndSettle();
    },
  );

  testWidgets('shows error status with retry button', (tester) async {
    final h = await _createHarness();
    addTearDown(() async {
      h.pipeline.dispose();
      await h.pipeline.waitForIdle();
      await h.database.close();
    });
    await _seedSnapshot(h, lastError: 'consolidator_request_failed:timeout');

    await tester.pumpWidget(
      _wrap(
        h,
        const SingleChildScrollView(
          child: UserKnowledgeSection(scope: MemoryScope.global),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.textContaining('Update failed:'), findsOneWidget);
    expect(find.text('Retry'), findsOneWidget);
    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();
    await h.pipeline.waitForIdle();
  });

  testWidgets(
    'MemoryEntryCard shows evidenceKind, validUntil, and toggles pin',
    (tester) async {
      final h = await _createHarness();
      addTearDown(() async {
        h.pipeline.dispose();
        await h.pipeline.waitForIdle();
        await h.database.close();
      });
      final entry = await h.memoryV2.create(
        scope: MemoryScope.global,
        type: MemoryType.workflow,
        content: 'Short-term sprint goal',
        source: MemorySource.extracted,
        evidenceKind: MemoryEvidenceKind.observed,
        validUntil: DateTime.now().add(const Duration(days: 7)),
      );
      await h.memoryV2.refreshAll();

      await tester.pumpWidget(
        _wrap(h, MemoryEntryCard(entry: entry, onEdit: () {})),
      );
      await tester.pumpAndSettle();

      expect(find.text('Observed'), findsOneWidget);
      expect(find.textContaining('Valid until '), findsOneWidget);

      await tester.tap(find.byTooltip('Pin'));
      await tester.pumpAndSettle();
      expect(
        h.memoryV2.entries.singleWhere((e) => e.id == entry.id).userPinned,
        isTrue,
      );
    },
  );
}
