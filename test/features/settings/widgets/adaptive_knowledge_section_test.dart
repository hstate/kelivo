import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:Kelivo/core/database/chat_database_repository.dart';
import 'package:Kelivo/core/models/adaptive_memory.dart';
import 'package:Kelivo/core/models/memory_entry.dart';
import 'package:Kelivo/core/providers/memory_provider_v2.dart';
import 'package:Kelivo/core/services/memory/memory_repository.dart';
import 'package:Kelivo/features/settings/widgets/adaptive_knowledge_section.dart';
import 'package:Kelivo/l10n/app_localizations.dart';

import '../../../support/business_test_harness.dart';

void main() {
  testWidgets('empty knowledge view does not schedule extraction or rebuild', (
    tester,
  ) async {
    final harness = await createBusinessTestHarness();
    final repository = MemoryRepository(harness.preferences);
    final provider = MemoryProviderV2(
      repository: repository,
      chatRepository: ChatDatabaseRepository(harness.database),
    );
    await tester.pumpWidget(
      ChangeNotifierProvider.value(
        value: provider,
        child: const MaterialApp(
          locale: Locale('en'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(body: AdaptiveKnowledgeSection()),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('What I know about you'), findsOneWidget);
    expect(await repository.adaptive.readJobs(), isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
    provider.dispose();
  });

  testWidgets(
    'supporting facts have distinct delete and source-exclusion actions',
    (tester) async {
      final harness = await createBusinessTestHarness();
      final repository = MemoryRepository(harness.preferences);
      final source = await repository.create(
        scope: MemoryScope.global,
        type: MemoryType.workflow,
        content: 'Synthetic UI fact',
        source: MemorySource.manual,
      );
      await repository.adaptive.saveKnowledge(
        UserKnowledgeSnapshot(
          scopeKey: 'global',
          revision: 1,
          sourceRevision: 1,
          generatedAt: DateTime.now().toUtc(),
          claims: [
            KnowledgeClaim(
              id: 'synthetic-claim',
              section: 'preferences',
              text: 'Synthetic UI understanding',
              evidenceKind: MemoryEvidenceKind.explicit,
              sourceRevisions: {source.id: source.revision},
            ),
          ],
        ),
        readMemories: repository.readAll,
        canCommit: () => true,
        now: DateTime.now().toUtc(),
      );
      final provider = MemoryProviderV2(
        repository: repository,
        chatRepository: ChatDatabaseRepository(harness.database),
      );
      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: provider,
          child: const MaterialApp(
            locale: Locale('en'),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(
              body: SingleChildScrollView(child: AdaptiveKnowledgeSection()),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Synthetic UI understanding'));
      await tester.pumpAndSettle();
      expect(find.text('Synthetic UI fact'), findsOneWidget);
      expect(find.text('Delete'), findsOneWidget);
      expect(
        find.text('Delete and exclude historical sources'),
        findsOneWidget,
      );
      expect(await repository.adaptive.readJobs(), isEmpty);
      await provider.hardDelete(source.id);
      await tester.pumpAndSettle();
      expect(find.text('Synthetic UI fact'), findsNothing);
      expect(find.text('Synthetic UI understanding'), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
      provider.dispose();
    },
  );
}
