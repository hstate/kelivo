import 'dart:convert';
import 'dart:io';

import 'package:Kelivo/core/database/app_database.dart';
import 'package:Kelivo/core/database/business_data.dart';
import 'package:Kelivo/core/database/business_preferences.dart';
import 'package:Kelivo/core/database/business_repository.dart';
import 'package:Kelivo/core/database/business_settings_merger.dart';
import 'package:Kelivo/core/database/chat_database_repository.dart';
import 'package:Kelivo/core/models/adaptive_memory.dart';
import 'package:Kelivo/core/models/memory_entry.dart';
import 'package:Kelivo/core/services/memory/adaptive_memory_store.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  late Directory tempDir;
  late AppDatabase database;
  late BusinessRepository businessRepository;
  late BusinessPreferences preferences;
  late ChatDatabaseRepository chatRepository;
  late AdaptiveMemoryStore store;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('kelivo_adaptive_store_');
    database = AppDatabase.open(file: File('${tempDir.path}/chat.sqlite'));
    businessRepository = BusinessRepository(database);
    preferences = BusinessPreferences(businessRepository);
    chatRepository = ChatDatabaseRepository(database);
    await chatRepository.ensureReady();
    await preferences.load();
    store = AdaptiveMemoryStore(
      preferences: preferences,
      chatRepository: chatRepository,
    );
  });

  tearDown(() async {
    await database.close();
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  group('UserKnowledgeSnapshot persistence', () {
    test('save, read, markDirty, and prune references', () async {
      final t = DateTime.utc(2026, 12, 10);
      final snap = UserKnowledgeSnapshot(
        id: 'global',
        scope: MemoryScope.global,
        generatedAt: t,
        sections: [
          KnowledgeSection(
            key: KnowledgeSectionKey.workingStyle,
            claims: [
              KnowledgeClaim(
                id: 'clm_1',
                text: 'Prefers small incremental PRs.',
                evidenceKind: KnowledgeEvidenceKind.explicit,
                sourceMemoryIds: const ['mem_a', 'mem_b'],
                updatedAt: t,
              ),
              KnowledgeClaim(
                id: 'clm_2',
                text: 'Uses keyboard shortcuts heavily.',
                evidenceKind: KnowledgeEvidenceKind.observed,
                sourceMemoryIds: const ['mem_c'],
                updatedAt: t,
              ),
            ],
          ),
        ],
        activeContexts: [
          ActiveContextItem(
            id: 'ctx_1',
            topic: 'Memory v2',
            description: 'Rebuilding adaptive memory.',
            sourceMemoryIds: const ['mem_a'],
            sourceConversationIds: const ['conv_2'],
            lastActiveAt: t,
          ),
        ],
        revision: 2,
        lastRunAt: t,
      );

      await store.saveKnowledge(snap);
      final loaded = await store.readKnowledge('global');
      expect(loaded, isNotNull);
      expect(loaded!.revision, 2);
      expect(loaded.sections.single.claims, hasLength(2));

      await store.markKnowledgeDirty(scope: MemoryScope.global, delta: 3);
      final dirty = await store.readKnowledge('global');
      expect(dirty!.isStale, isTrue);
      expect(dirty.dirtyCount, 3);

      await store.pruneMemoryReferences({'mem_a', 'mem_b'});
      final afterMemPrune = await store.readKnowledge('global');
      expect(afterMemPrune!.sections.single.claims.map((c) => c.id), ['clm_2']);
      // Active context keeps surviving conversation reference.
      expect(afterMemPrune.activeContexts, hasLength(1));
      expect(afterMemPrune.activeContexts.single.sourceMemoryIds, isEmpty);

      await store.pruneConversationReferences('conv_2');
      final afterConvPrune = await store.readKnowledge('global');
      expect(afterConvPrune!.activeContexts, isEmpty);
      expect(afterConvPrune.sections.single.claims.map((c) => c.id), ['clm_2']);
    });
  });

  group('RecentActivity persistence', () {
    test('upsert preserves user dismissal', () async {
      final t1 = DateTime.utc(2026, 12, 10, 10);
      final t2 = DateTime.utc(2026, 12, 10, 11);
      await store.upsertActivity(
        RecentActivity(
          conversationId: 'c1',
          assistantId: 'a1',
          topic: 'Refactor parser',
          updatedAt: t1,
        ),
      );
      expect(await store.readActivitiesForAssistant('a1'), hasLength(1));

      expect(await store.dismissActivity('c1'), isTrue);
      expect(await store.dismissActivity('c1'), isFalse);
      expect(await store.readActivitiesForAssistant('a1'), isEmpty);
      expect(
        await store.readActivitiesForAssistant('a1', includeDismissed: true),
        hasLength(1),
      );

      // Re-upserting from background Writer must not resurrect dismissed item.
      await store.upsertActivity(
        RecentActivity(
          conversationId: 'c1',
          assistantId: 'a1',
          topic: 'Refactor parser v2',
          updatedAt: t2,
        ),
      );
      expect(await store.readActivitiesForAssistant('a1'), isEmpty);
      final all = await store.readActivitiesForAssistant(
        'a1',
        includeDismissed: true,
      );
      expect(all.single.topic, 'Refactor parser v2');
      expect(all.single.dismissed, isTrue);
    });
  });

  group('cleared profile keys', () {
    test('mark and unmark keys persistently', () async {
      expect(await store.readClearedProfileKeys(), isEmpty);
      await store.markProfileKeyCleared('occupation');
      await store.markProfileKeyCleared('location');
      expect(await store.readClearedProfileKeys(), {'location', 'occupation'});
      await store.unmarkProfileKeyCleared('occupation');
      expect(await store.readClearedProfileKeys(), {'location'});
    });
  });

  group('durable MemoryJob queue', () {
    test(
      'enqueue dedupes, prioritizes forced jobs, retries, removes',
      () async {
        final t0 = DateTime.utc(2026, 12, 10, 12);
        final j1 = MemoryJob(
          id: 'write:c1',
          kind: MemoryJobKind.write,
          conversationId: 'c1',
          assistantId: 'a1',
          enqueuedAt: t0,
          nextAttemptAt: t0.add(const Duration(minutes: 5)),
          attempts: 2,
          lastError: 'writer_request_failed',
        );
        final j2 = MemoryJob(
          id: 'write:c2',
          kind: MemoryJobKind.write,
          conversationId: 'c2',
          assistantId: 'a1',
          enqueuedAt: t0.add(const Duration(seconds: 1)),
          nextAttemptAt: t0,
        );
        await store.enqueueJob(j1);
        await store.enqueueJob(j2);
        expect(await store.readJobs(), hasLength(2));

        // Before c1 is due, c2 is ready.
        expect((await store.nextReadyJob(t0))?.id, 'write:c2');

        // Re-enqueuing c1 with force clears attempts/error and prioritizes it.
        await store.enqueueJob(j1.copyWith(force: true, nextAttemptAt: t0));
        expect(await store.readJobs(), hasLength(2));
        final next = await store.nextReadyJob(t0);
        expect(next?.id, 'write:c1');
        expect(next?.force, isTrue);
        expect(next?.attempts, 0);
        expect(next?.lastError, isNull);

        await store.removeJobsForConversation('c1');
        expect((await store.readJobs()).map((j) => j.id), ['write:c2']);

        // Update c2 to delayed/errored then retryAllJobs.
        await store.updateJob(
          j2.copyWith(
            attempts: 3,
            nextAttemptAt: t0.add(const Duration(days: 30)),
            lastError: 'timeout',
          ),
        );
        expect(await store.nextReadyJob(t0), isNull);
        await store.retryAllJobs(now: t0);
        final reset = await store.nextReadyJob(t0);
        expect(reset?.id, 'write:c2');
        expect(reset?.attempts, 0);
        expect(reset?.lastError, isNull);
      },
    );
  });

  group('BusinessSettingsMerger adaptive entities', () {
    BusinessSnapshot emptySnapshot(
      Map<BusinessEntityKind, List<BusinessEntityValue>> overrides,
    ) => BusinessSnapshot(
      entities: {
        for (final kind in BusinessEntityKind.values)
          kind: overrides[kind] ?? const <BusinessEntityValue>[],
      },
      preferences: const <String, Object>{},
    );

    test('merges memoryEntry sources and preserves userPinned', () {
      final t1 = DateTime.utc(2026, 12, 1);
      final t2 = DateTime.utc(2026, 12, 2);
      final local = MemoryEntry(
        id: 'mem_1',
        scope: MemoryScope.global,
        type: MemoryType.workflow,
        status: MemoryStatus.active,
        content: 'Prefers concise diffs.',
        source: MemorySource.extracted,
        userPinned: true,
        sources: [MemorySourceRef(conversationId: 'c1', observedAt: t1)],
        revision: 1,
        createdAt: t1,
        updatedAt: t1,
      );
      final incoming = MemoryEntry(
        id: 'mem_2',
        scope: MemoryScope.global,
        type: MemoryType.workflow,
        status: MemoryStatus.active,
        content: 'Prefers concise diffs.',
        source: MemorySource.extracted,
        sources: [MemorySourceRef(conversationId: 'c2', observedAt: t2)],
        revision: 1,
        createdAt: t2,
        updatedAt: t2,
      );
      final merged = BusinessSettingsMerger.mergeSnapshots(
        emptySnapshot({
          BusinessEntityKind.memoryEntry: [
            BusinessEntityValue(
              id: local.id,
              sortOrder: 0,
              payload: jsonEncode(local.toPayload()),
            ),
          ],
        }),
        emptySnapshot({
          BusinessEntityKind.memoryEntry: [
            BusinessEntityValue(
              id: incoming.id,
              sortOrder: 0,
              payload: jsonEncode(incoming.toPayload()),
            ),
          ],
        }),
        incomingKeys: {BusinessEntityKind.memoryEntry.sourceKey},
      );
      final rows = merged.entities[BusinessEntityKind.memoryEntry]!;
      expect(rows, hasLength(1));
      final result = MemoryEntry.fromPayload(
        (jsonDecode(rows.single.payload) as Map).cast<String, dynamic>(),
      );
      expect(result.userPinned, isTrue);
      expect(result.distinctConversationCount, 2);
      expect(result.revision, 2);
    });

    test(
      'merges userKnowledge (higher revision + union rejected) and recentActivity (dismissed wins)',
      () {
        final t1 = DateTime.utc(2026, 12, 1);
        final t2 = DateTime.utc(2026, 12, 2);
        final kLocal = UserKnowledgeSnapshot(
          id: 'global',
          scope: MemoryScope.global,
          generatedAt: t1,
          revision: 1,
          lastRunAt: t1,
          rejectedClaims: [
            RejectedKnowledgeClaim(
              id: 'r1',
              text: 'Is a lawyer.',
              rejectedAt: t1,
            ),
          ],
        );
        final kIncoming = UserKnowledgeSnapshot(
          id: 'global',
          scope: MemoryScope.global,
          generatedAt: t2,
          revision: 2,
          lastRunAt: t2,
          sections: [
            KnowledgeSection(
              key: KnowledgeSectionKey.preferences,
              claims: [
                KnowledgeClaim(
                  id: 'clm_1',
                  text: 'Prefers direct answers.',
                  evidenceKind: KnowledgeEvidenceKind.explicit,
                  sourceMemoryIds: const ['mem_1'],
                  updatedAt: t2,
                ),
              ],
            ),
          ],
          rejectedClaims: [
            RejectedKnowledgeClaim(
              id: 'r2',
              text: 'Lives in Tokyo.',
              rejectedAt: t2,
            ),
          ],
        );
        final aLocal = RecentActivity(
          conversationId: 'c1',
          assistantId: 'a1',
          topic: 'Local topic',
          dismissed: true,
          updatedAt: t1,
        );
        final aIncoming = RecentActivity(
          conversationId: 'c1',
          assistantId: 'a1',
          topic: 'Newer topic',
          dismissed: false,
          updatedAt: t2,
        );

        final merged = BusinessSettingsMerger.mergeSnapshots(
          emptySnapshot({
            BusinessEntityKind.userKnowledge: [
              BusinessEntityValue(
                id: 'global',
                sortOrder: 0,
                payload: jsonEncode(kLocal.toPayload()),
              ),
            ],
            BusinessEntityKind.recentActivity: [
              BusinessEntityValue(
                id: 'c1',
                sortOrder: 0,
                payload: jsonEncode(aLocal.toPayload()),
              ),
            ],
          }),
          emptySnapshot({
            BusinessEntityKind.userKnowledge: [
              BusinessEntityValue(
                id: 'global',
                sortOrder: 0,
                payload: jsonEncode(kIncoming.toPayload()),
              ),
            ],
            BusinessEntityKind.recentActivity: [
              BusinessEntityValue(
                id: 'c1',
                sortOrder: 0,
                payload: jsonEncode(aIncoming.toPayload()),
              ),
            ],
          }),
          incomingKeys: {
            BusinessEntityKind.userKnowledge.sourceKey,
            BusinessEntityKind.recentActivity.sourceKey,
          },
        );

        final kResult = UserKnowledgeSnapshot.fromPayload(
          (jsonDecode(
                    merged
                        .entities[BusinessEntityKind.userKnowledge]!
                        .single
                        .payload,
                  )
                  as Map)
              .cast<String, dynamic>(),
        );
        expect(kResult.revision, 2);
        expect(kResult.sections, hasLength(1));
        expect(kResult.rejectedClaims.map((r) => r.id).toSet(), {'r1', 'r2'});

        final aResult = RecentActivity.fromPayload(
          (jsonDecode(
                    merged
                        .entities[BusinessEntityKind.recentActivity]!
                        .single
                        .payload,
                  )
                  as Map)
              .cast<String, dynamic>(),
        );
        expect(aResult.dismissed, isTrue);
        expect(aResult.topic, 'Newer topic');
      },
    );
  });
}
