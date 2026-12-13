import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:Kelivo/core/database/chat_database_repository.dart';
import 'package:Kelivo/core/models/adaptive_memory.dart';
import 'package:Kelivo/core/models/assistant.dart';
import 'package:Kelivo/core/models/chat_message.dart';
import 'package:Kelivo/core/models/memory_entry.dart';
import 'package:Kelivo/core/models/conversation.dart';
import 'package:Kelivo/core/providers/assistant_provider.dart';
import 'package:Kelivo/core/providers/memory_provider_v2.dart';
import 'package:Kelivo/core/services/memory/memory_repository.dart';
import 'package:Kelivo/features/settings/pages/recent_memory_activity_page.dart';
import 'package:Kelivo/features/settings/widgets/adaptive_memory_tasks_section.dart';
import 'package:Kelivo/l10n/app_localizations.dart';

import '../../../support/business_test_harness.dart';

void main() {
  const assistant = Assistant(
    id: 'a',
    name: 'Synthetic assistant',
    enableMemory: true,
    allowPastConversationRecall: true,
  );

  testWidgets(
    'activity removal keeps original chat and does not schedule model work',
    (tester) async {
      final harness = await createBusinessTestHarness(
        initial: {
          'assistants_v1': jsonEncode([assistant.toJson()]),
        },
      );
      final assistants = AssistantProvider(preferences: harness.preferences);
      await assistants.loaded;
      final repository = MemoryRepository(harness.preferences);
      final chat = ChatDatabaseRepository(harness.database);
      final provider = MemoryProviderV2(
        repository: repository,
        chatRepository: chat,
      );
      final now = DateTime.now().toUtc();
      await chat.putConversation(
        Conversation(
          id: 'c',
          assistantId: 'a',
          title: 'Synthetic topic',
          updatedAt: now,
        ),
      );
      await chat.putMessage(
        ChatMessage(
          id: 'u',
          conversationId: 'c',
          role: 'user',
          content: 'Synthetic task',
          timestamp: now,
        ),
        messageOrder: 0,
      );
      await repository.adaptive.putActivity(
        RecentActivity(
          conversationId: 'c',
          assistantId: 'a',
          scopeKey: 'global',
          topic: 'Synthetic topic',
          updatedAt: now,
          sourceRevision: 1,
        ),
      );
      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider.value(value: assistants),
            ChangeNotifierProvider.value(value: provider),
          ],
          child: const MaterialApp(
            locale: Locale('en'),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(body: RecentMemoryActivityContent()),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Synthetic topic'), findsOneWidget);
      expect(await repository.adaptive.readJobs(), isEmpty);
      await tester.tap(find.byTooltip('Remove activity'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Delete'));
      await tester.pumpAndSettle();
      expect(find.text('Synthetic topic'), findsNothing);
      expect(
        (await repository.adaptive.readActivities()).single.excluded,
        isTrue,
      );
      expect(await chat.getConversation('c'), isNotNull);
      expect(await repository.adaptive.readJobs(), isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
      provider.dispose();
      assistants.dispose();
    },
  );

  testWidgets(
    'task section reads metadata and cancelling rebuild consent starts nothing',
    (tester) async {
      final harness = await createBusinessTestHarness(
        initial: {
          'assistants_v1': jsonEncode([assistant.toJson()]),
        },
      );
      final assistants = AssistantProvider(preferences: harness.preferences);
      await assistants.loaded;
      final repository = MemoryRepository(harness.preferences);
      final provider = MemoryProviderV2(
        repository: repository,
        chatRepository: ChatDatabaseRepository(harness.database),
      );
      final now = DateTime.now().toUtc();
      final parked = MemoryPendingFact(
        id: 'parked',
        scopeKey: 'global',
        assistantId: 'a',
        conversationId: 'c',
        content: 'Synthetic undecided candidate',
        type: MemoryType.identity,
        evidenceKind: MemoryEvidenceKind.explicit,
        evidence: [
          MemoryEvidence(
            conversationId: 'c',
            messageId: 'u',
            scopeKey: 'global',
            sourceRevision: 1,
            observedAt: now,
          ),
        ],
        sourceRevision: 1,
        attempts: 3,
        reason: 'judge_failed',
        createdAt: now,
        lastAttemptAt: now,
      );
      await harness.preferences.setString(
        'memory_pending_fact_v1',
        jsonEncode([parked.toJson()]),
      );
      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider.value(value: assistants),
            ChangeNotifierProvider.value(value: provider),
          ],
          child: const MaterialApp(
            locale: Locale('en'),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(
              body: SingleChildScrollView(child: AdaptiveMemoryTasksSection()),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('No memory tasks yet.'), findsOneWidget);
      expect(find.text('Synthetic undecided candidate'), findsOneWidget);
      expect(find.textContaining('Needs attention'), findsOneWidget);
      expect(find.byTooltip('Retry'), findsWidgets);
      expect((await repository.adaptive.readPendingFacts()).single.attempts, 3);
      expect(await repository.adaptive.readJobs(), isEmpty);
      await tester.tap(find.text('Rebuild understanding'));
      await tester.pumpAndSettle();
      expect(find.textContaining('may incur costs'), findsOneWidget);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(await repository.adaptive.readJobs(), isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
      provider.dispose();
      assistants.dispose();
    },
  );
}
