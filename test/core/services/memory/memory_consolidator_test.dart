import 'dart:convert';
import 'dart:io';

import 'package:Kelivo/core/database/app_database.dart';
import 'package:Kelivo/core/database/business_data.dart';
import 'package:Kelivo/core/database/business_preferences.dart';
import 'package:Kelivo/core/database/business_repository.dart';
import 'package:Kelivo/core/database/chat_database_repository.dart';
import 'package:Kelivo/core/models/adaptive_memory.dart';
import 'package:Kelivo/core/models/memory_entry.dart';
import 'package:Kelivo/core/models/reasoning_request.dart';
import 'package:Kelivo/core/providers/settings_provider.dart';
import 'package:Kelivo/core/services/memory/adaptive_memory_store.dart';
import 'package:Kelivo/core/services/memory/memory_consolidator.dart';
import 'package:Kelivo/core/services/memory/memory_repository.dart';
import 'package:Kelivo/core/services/memory/memory_trace.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  late Directory tempDir;
  late AppDatabase database;
  late BusinessPreferences preferences;
  late ChatDatabaseRepository chatRepository;
  late MemoryRepository memoryRepository;
  late AdaptiveMemoryStore adaptiveStore;
  late SettingsProvider settings;
  late DateTime fakeNow;
  late List<String> seenPrompts;
  late Future<String> Function(String prompt) respond;
  late MemoryConsolidator consolidator;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    tempDir = await Directory.systemTemp.createTemp('kelivo_consolidator_');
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

    settings = SettingsProvider(preferences);
    await settings.loaded;
    await settings.setMemoryModel('openai', 'gpt-test');
    await settings.setMemoryPromptLang('en');
    final cfg = settings.getProviderConfig('openai');
    await settings.setProviderConfig(
      'openai',
      cfg.copyWith(models: ['gpt-test']),
    );

    fakeNow = DateTime.utc(2026, 12, 20, 12, 0, 0);
    seenPrompts = [];
    respond = (_) async => '{"sections":[],"activeContexts":[]}';
    consolidator = MemoryConsolidator(
      repository: memoryRepository,
      chatRepository: chatRepository,
      adaptiveStore: adaptiveStore,
      settings: () => settings,
      traceRecorder: MemoryTraceRecorder(true),
      clock: () => fakeNow,
      generateText:
          ({
            required ProviderConfig config,
            required String modelId,
            required String prompt,
            String? conversationId,
            String? requestId,
            ReasoningRequest reasoning = ReasoningRequest.auto,
          }) {
            seenPrompts.add(prompt);
            return respond(prompt);
          },
    );
  });

  tearDown(() async {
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
      list.add({'id': id, 'name': id});
    }
    await preferences.setString(
      BusinessEntityKind.assistant.sourceKey,
      jsonEncode(list),
    );
  }

  test(
    'drops invalid sourceMemoryIds, enforces observed honesty, and suppresses rejected claims',
    () async {
      final observedMem = await memoryRepository.create(
        scope: MemoryScope.global,
        type: MemoryType.workflow,
        content: 'Frequently compares database migration tradeoffs.',
        source: MemorySource.extracted,
        evidenceKind: MemoryEvidenceKind.observed,
        sources: [MemorySourceRef(conversationId: 'c1', observedAt: fakeNow)],
      );
      await adaptiveStore.saveKnowledge(
        UserKnowledgeSnapshot(
          id: 'global',
          scope: MemoryScope.global,
          generatedAt: fakeNow,
          rejectedClaims: [
            RejectedKnowledgeClaim(
              id: 'rej_1',
              text: 'User is a full-time DBA.',
              rejectedAt: fakeNow,
            ),
          ],
        ),
      );

      respond = (_) async => jsonEncode({
        'sections': [
          {
            'key': 'working_style',
            'claims': [
              {
                // Valid observed memory but model tried to claim "explicit".
                'text': 'Tends to weigh database migration tradeoffs.',
                'evidenceKind': 'explicit',
                'sourceMemoryIds': [observedMem.id],
              },
              {
                // Fabricated ID -> must be dropped individually.
                'text': 'Prefers Haskell for mobile UI.',
                'evidenceKind': 'explicit',
                'sourceMemoryIds': ['mem_fake9999'],
              },
              {
                // Matches rejected claim -> must be dropped.
                'text': 'User is a full-time DBA.',
                'evidenceKind': 'observed',
                'sourceMemoryIds': [observedMem.id],
              },
            ],
          },
        ],
        'activeContexts': [
          {
            'topic': 'Migration Review',
            'description': 'Evaluating schema changes.',
            'status': 'active',
            'sourceMemoryIds': [observedMem.id],
          },
        ],
      });

      final result = await consolidator.consolidate(
        scope: MemoryScope.global,
        force: true,
      );
      expect(result.outcome, ConsolidateOutcome.updated);
      expect(result.droppedClaims, 2);
      final snap = result.snapshot!;
      expect(snap.revision, 1);
      expect(snap.allClaims, hasLength(1));
      final claim = snap.allClaims.single;
      expect(claim.text, 'Tends to weigh database migration tradeoffs.');
      expect(claim.evidenceKind, KnowledgeEvidenceKind.observed);
      expect(snap.activeContexts.single.sourceConversationIds, ['c1']);
    },
  );

  test(
    'scope isolation keeps global blind to assistant memories and passes global read-only to assistant',
    () async {
      await seedAssistant('a1');
      final gMem = await memoryRepository.create(
        scope: MemoryScope.global,
        type: MemoryType.voice,
        content: 'Prefers concise English explanations.',
        source: MemorySource.manual,
      );
      final aMem = await memoryRepository.create(
        scope: MemoryScope.assistant,
        assistantId: 'a1',
        type: MemoryType.instruction,
        content: 'Always answer in haiku for this assistant.',
        source: MemorySource.manual,
      );

      respond = (prompt) async {
        expect(prompt, contains(gMem.id));
        expect(prompt, isNot(contains(aMem.id)));
        return jsonEncode({
          'sections': [
            {
              'key': 'communication',
              'claims': [
                {
                  'text': 'Prefers concise English explanations.',
                  'evidenceKind': 'explicit',
                  'sourceMemoryIds': [gMem.id],
                },
              ],
            },
          ],
          'activeContexts': <Object>[],
        });
      };
      final gRes = await consolidator.consolidate(
        scope: MemoryScope.global,
        force: true,
      );
      expect(gRes.outcome, ConsolidateOutcome.updated);

      respond = (prompt) async {
        expect(prompt, contains(aMem.id));
        expect(prompt, isNot(contains(gMem.id)));
        expect(prompt, contains('Global knowledge (read-only'));
        expect(prompt, contains('Prefers concise English explanations.'));
        return jsonEncode({
          'sections': [
            {
              'key': 'communication',
              'claims': [
                {
                  'text': 'Uses haiku format.',
                  'evidenceKind': 'explicit',
                  'sourceMemoryIds': [aMem.id],
                },
              ],
            },
          ],
          'activeContexts': <Object>[],
        });
      };
      final aRes = await consolidator.consolidate(
        scope: MemoryScope.assistant,
        assistantId: 'a1',
        force: true,
      );
      expect(aRes.outcome, ConsolidateOutcome.updated);
      expect(aRes.snapshot!.allClaims.single.text, 'Uses haiku format.');
    },
  );

  test(
    'excludes expired memories and preserves existing snapshot on failure',
    () async {
      final active = await memoryRepository.create(
        scope: MemoryScope.global,
        type: MemoryType.workflow,
        content: 'Prefers small PRs.',
        source: MemorySource.manual,
      );
      final expired = await memoryRepository.create(
        scope: MemoryScope.global,
        type: MemoryType.identity,
        content: 'Visiting Paris next week.',
        source: MemorySource.extracted,
        validUntil: fakeNow.subtract(const Duration(days: 1)),
      );

      respond = (prompt) async {
        expect(prompt, contains(active.id));
        expect(prompt, isNot(contains(expired.id)));
        return jsonEncode({
          'sections': [
            {
              'key': 'working_style',
              'claims': [
                {
                  'text': 'Prefers small PRs.',
                  'evidenceKind': 'explicit',
                  'sourceMemoryIds': [active.id],
                },
              ],
            },
          ],
          'activeContexts': <Object>[],
        });
      };
      final ok = await consolidator.consolidate(
        scope: MemoryScope.global,
        force: true,
      );
      expect(ok.outcome, ConsolidateOutcome.updated);

      // Now simulate malformed response — existing snapshot must survive untouched!
      respond = (_) async => 'broken response without json';
      final failed = await consolidator.consolidate(
        scope: MemoryScope.global,
        force: true,
      );
      expect(failed.outcome, ConsolidateOutcome.failed);
      final after = await adaptiveStore.readKnowledge('global');
      expect(after!.allClaims.single.text, 'Prefers small PRs.');
      expect(after.lastError, 'consolidator_parse_failed');
    },
  );

  test(
    'cooldown and dirty threshold gate auto runs while force bypasses',
    () async {
      final mem = await memoryRepository.create(
        scope: MemoryScope.global,
        type: MemoryType.voice,
        content: 'Prefers bullet points.',
        source: MemorySource.manual,
      );
      respond = (_) async => jsonEncode({
        'sections': [
          {
            'key': 'communication',
            'claims': [
              {
                'text': 'Prefers bullet points.',
                'evidenceKind': 'explicit',
                'sourceMemoryIds': [mem.id],
              },
            ],
          },
        ],
        'activeContexts': <Object>[],
      });

      final first = await consolidator.consolidate(scope: MemoryScope.global);
      expect(first.outcome, ConsolidateOutcome.updated);

      // Within 15-min cooldown.
      fakeNow = fakeNow.add(const Duration(minutes: 5));
      final cooled = await consolidator.consolidate(scope: MemoryScope.global);
      expect(cooled.outcome, ConsolidateOutcome.skippedCooldown);

      // Past cooldown, but dirtyCount < 3 and no new conversations.
      fakeNow = fakeNow.add(const Duration(minutes: 20));
      final below = await consolidator.consolidate(scope: MemoryScope.global);
      expect(below.outcome, ConsolidateOutcome.skippedThreshold);

      // Force bypasses both.
      final forced = await consolidator.consolidate(
        scope: MemoryScope.global,
        force: true,
      );
      expect(forced.outcome, ConsolidateOutcome.updated);
      expect(forced.snapshot!.revision, 2);
    },
  );

  test(
    'rejectClaim removes claim, stores rejection, and optionally writes manual correction',
    () async {
      await adaptiveStore.saveKnowledge(
        UserKnowledgeSnapshot(
          id: 'global',
          scope: MemoryScope.global,
          generatedAt: fakeNow,
          revision: 1,
          sections: [
            KnowledgeSection(
              key: KnowledgeSectionKey.background,
              claims: [
                KnowledgeClaim(
                  id: 'clm_wrong',
                  text: 'User is a backend Java engineer.',
                  evidenceKind: KnowledgeEvidenceKind.observed,
                  sourceMemoryIds: const ['mem_old'],
                  updatedAt: fakeNow,
                ),
                KnowledgeClaim(
                  id: 'clm_keep',
                  text: 'Prefers concise docs.',
                  evidenceKind: KnowledgeEvidenceKind.explicit,
                  sourceMemoryIds: const ['mem_keep'],
                  updatedAt: fakeNow,
                ),
              ],
            ),
          ],
        ),
      );

      final rejected = await consolidator.rejectClaim(
        scope: MemoryScope.global,
        claimId: 'clm_wrong',
        correctionText: 'User builds Flutter apps, not Java backends.',
      );
      expect(rejected.allClaims.map((c) => c.id), ['clm_keep']);
      expect(
        rejected.rejectedClaims.single.text,
        'User is a backend Java engineer.',
      );
      expect(rejected.isStale, isTrue);

      final allMemories = await chatRepository.queryAllMemories();
      expect(allMemories, hasLength(1));
      expect(allMemories.single.source, MemorySource.manual);
      expect(allMemories.single.evidenceKind, MemoryEvidenceKind.requested);
      expect(allMemories.single.userConfirmed, isTrue);

      final deleted = await consolidator.deleteClaim(
        scope: MemoryScope.global,
        claimId: 'clm_keep',
      );
      expect(deleted.allClaims, isEmpty);
      expect(
        deleted.rejectedClaims,
        hasLength(1),
      ); // delete does not add rejection
    },
  );
}
