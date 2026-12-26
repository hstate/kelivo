import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:Kelivo/core/database/chat_database_repository.dart';
import 'package:Kelivo/core/models/adaptive_memory.dart';
import 'package:Kelivo/core/models/assistant.dart';
import 'package:Kelivo/core/providers/assistant_provider.dart';
import 'package:Kelivo/core/providers/memory_provider_v2.dart';
import 'package:Kelivo/core/providers/settings_provider.dart';
import 'package:Kelivo/core/services/memory/adaptive_memory_store.dart';
import 'package:Kelivo/core/services/memory/memory_repository.dart';
import 'package:Kelivo/desktop/setting/memory_dialogs.dart';
import 'package:Kelivo/features/settings/pages/recent_activity_page.dart';
import 'package:Kelivo/l10n/app_localizations.dart';
import 'package:Kelivo/shared/widgets/snackbar.dart';

import '../../../support/business_test_harness.dart';

class _ActivityHarness {
  _ActivityHarness({
    required this.settings,
    required this.assistants,
    required this.memoryV2,
    required this.store,
    required this.database,
  });

  final SettingsProvider settings;
  final AssistantProvider assistants;
  final MemoryProviderV2 memoryV2;
  final AdaptiveMemoryStore store;
  final dynamic database;
}

Future<_ActivityHarness> _createHarness() async {
  SharedPreferences.setMockInitialValues({});
  final harness = await createBusinessTestHarness(
    initial: {
      'assistants_v1': Assistant.encodeList([
        const Assistant(id: 'a1', name: 'Coder', temperature: 0.5),
      ]),
    },
  );
  final chatRepo = ChatDatabaseRepository(harness.database);
  await chatRepo.ensureReady();
  final settings = SettingsProvider(harness.preferences);
  await settings.loaded;
  final assistants = AssistantProvider(preferences: harness.preferences);
  await assistants.loaded;
  final store = AdaptiveMemoryStore(
    preferences: harness.preferences,
    chatRepository: chatRepo,
  );
  final memoryV2 = MemoryProviderV2(
    repository: MemoryRepository(harness.preferences),
    chatRepository: chatRepo,
    adaptiveStore: store,
  );
  return _ActivityHarness(
    settings: settings,
    assistants: assistants,
    memoryV2: memoryV2,
    store: store,
    database: harness.database,
  );
}

Widget _wrap(_ActivityHarness h, Widget child) {
  return MultiProvider(
    providers: [
      ChangeNotifierProvider.value(value: h.settings),
      ChangeNotifierProvider.value(value: h.assistants),
      ChangeNotifierProvider.value(value: h.memoryV2),
    ],
    child: MaterialApp(
      locale: const Locale('en'),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: child,
    ),
  );
}

Future<void> _seedActivities(_ActivityHarness h) async {
  final now = DateTime.utc(2026, 12, 26, 1, 0);
  await h.store.upsertActivity(
    RecentActivity(
      conversationId: 'c1',
      assistantId: 'a1',
      topic: 'Adaptive Memory Phase 3',
      currentTask: 'Building UI cards',
      decisions: const ['Keep existing schema untouched'],
      openQuestions: const ['Confirm iOS workflow run'],
      updatedAt: now,
    ),
  );
  await h.store.upsertActivity(
    RecentActivity(
      conversationId: 'c2',
      assistantId: 'a1',
      topic: 'Localization Check',
      currentTask: 'Syncing 7 locales',
      updatedAt: now.subtract(const Duration(hours: 2)),
    ),
  );
  await h.memoryV2.refreshAll();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  tearDown(() => AppSnackBarManager().dismissAll());

  testWidgets('lists recent activities and dismisses one persistently', (
    tester,
  ) async {
    final h = await _createHarness();
    addTearDown(() => h.database.close());
    await _seedActivities(h);

    await tester.pumpWidget(_wrap(h, const RecentActivityPage()));
    await tester.pumpAndSettle();

    expect(
      find.text(
        'Removing an item here only hides it from cross-session memory context and does not delete the original chat.',
      ),
      findsOneWidget,
    );
    expect(find.text('Adaptive Memory Phase 3'), findsOneWidget);
    expect(find.text('Building UI cards'), findsOneWidget);
    expect(find.text('• Keep existing schema untouched'), findsOneWidget);
    expect(
      find.text('Open questions: Confirm iOS workflow run'),
      findsOneWidget,
    );
    expect(find.text('Localization Check'), findsOneWidget);

    await tester.tap(find.byTooltip('Remove from recent activity').first);
    await tester.pumpAndSettle();

    expect(find.text('Adaptive Memory Phase 3'), findsNothing);
    expect(find.text('Localization Check'), findsOneWidget);
    final stored = await h.store.readAllActivities();
    expect(
      stored.firstWhere((a) => a.conversationId == 'c1').dismissed,
      isTrue,
    );
    AppSnackBarManager().dismissAll();
    await tester.pumpAndSettle();
  });

  testWidgets('clear all confirms and shows empty state', (tester) async {
    final h = await _createHarness();
    addTearDown(() => h.database.close());
    await _seedActivities(h);

    await tester.pumpWidget(_wrap(h, const RecentActivityPage()));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Clear all'));
    await tester.pumpAndSettle();
    expect(find.text('Clear all recent activity?'), findsOneWidget);

    await tester.tap(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.text('Clear all'),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('No recent activity yet'), findsOneWidget);
  });

  testWidgets(
    'desktop dialog opens RecentActivityContent without BottomSheet',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      try {
        tester.view.physicalSize = const Size(1200, 900);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final h = await _createHarness();
        addTearDown(() => h.database.close());
        await _seedActivities(h);

        await tester.pumpWidget(
          _wrap(
            h,
            Scaffold(
              body: Builder(
                builder: (ctx) => TextButton(
                  onPressed: () => showDesktopRecentActivityDialog(ctx),
                  child: const Text('Open'),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.text('Open'));
        await tester.pumpAndSettle();

        expect(find.byType(Dialog), findsOneWidget);
        expect(find.byType(BottomSheet), findsNothing);
        expect(find.text('Adaptive Memory Phase 3'), findsOneWidget);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    },
  );
}
