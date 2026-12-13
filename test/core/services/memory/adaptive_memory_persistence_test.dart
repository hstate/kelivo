import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:Kelivo/core/database/business_data.dart';
import 'package:Kelivo/core/database/chat_database_repository.dart';
import 'package:Kelivo/core/models/chat_message.dart';
import 'package:Kelivo/core/models/conversation.dart';
import 'package:Kelivo/core/database/business_settings_router.dart';
import 'package:Kelivo/core/models/adaptive_memory.dart';
import 'package:Kelivo/core/models/memory_entry.dart';
import 'package:Kelivo/core/services/memory/adaptive_memory_repository.dart';
import 'package:Kelivo/core/services/memory/memory_repository.dart';
import 'package:Kelivo/core/services/memory/memory_writer.dart';

import '../../../support/business_test_harness.dart';

void main() {
  final now = DateTime.utc(2026, 12, 12);
  MemoryEvidence evidence(
    String conversation,
    String message, {
    String scope = 'global',
  }) => MemoryEvidence(
    conversationId: conversation,
    messageId: message,
    scopeKey: scope,
    sourceRevision: 1,
    observedAt: now,
  );

  test(
    'source tokens reject assistant text, wrong scope, edits and deletion',
    () async {
      final harness = await createBusinessTestHarness();
      final chat = ChatDatabaseRepository(harness.database);
      await chat.putConversation(
        Conversation(id: 'source', title: 'Synthetic', assistantId: 'a'),
      );
      final user = ChatMessage(
        id: 'u',
        role: 'user',
        content: 'Synthetic user fact',
        conversationId: 'source',
        timestamp: now,
      );
      await chat.putMessage(user, messageOrder: 0);
      await chat.putMessage(
        ChatMessage(
          id: 'answer',
          role: 'assistant',
          content: 'Not a user fact',
          conversationId: 'source',
          timestamp: now,
        ),
        messageOrder: 1,
      );
      Future<List<MemoryEvidence>> read(
        List<String> ids, {
        String assistant = 'a',
      }) => chat.readMemoryEvidence(
        conversationId: 'source',
        assistantId: assistant,
        scopeKey: 'global',
        messageIds: ids,
        observedAt: now,
      );
      final evidence = await read(['u']);
      expect(evidence, hasLength(1));
      expect(await read(['answer']), isEmpty);
      expect(await read(['u'], assistant: 'b'), isEmpty);
      expect(await read(['does-not-exist']), isEmpty);
      expect(
        await chat.validateMemoryEvidence(evidence: evidence, assistantId: 'a'),
        isTrue,
      );
      await chat.updateMessageFields(
        'u',
        parts: ChatMessage.partsWithReplacedText(
          user.parts,
          'Corrected synthetic fact',
        ),
      );
      expect(
        await chat.validateMemoryEvidence(evidence: evidence, assistantId: 'a'),
        isFalse,
      );
      await chat.deleteConversation('source');
      expect(await read(['u']), isEmpty);
    },
  );

  test('Writer commits facts, activity and watermark as one batch', () async {
    final harness = await createBusinessTestHarness();
    final chat = ChatDatabaseRepository(harness.database);
    final repo = MemoryRepository(harness.preferences);
    await chat.putConversation(
      Conversation(id: 'writer', title: 'Synthetic', assistantId: 'a'),
    );
    await chat.putMessage(
      ChatMessage(
        id: 'writer-u',
        conversationId: 'writer',
        role: 'user',
        content: 'Synthetic fact',
        timestamp: now,
      ),
      messageOrder: 0,
    );
    final sources = await chat.readMemoryEvidence(
      conversationId: 'writer',
      assistantId: 'a',
      scopeKey: 'global',
      messageIds: ['writer-u'],
      observedAt: now,
    );
    final result = MemoryWriterResult(
      memories: [
        MemoryWriterCandidate(
          content: 'Synthetic fact',
          type: MemoryType.workflow,
          evidenceKind: MemoryEvidenceKind.explicit,
          evidence: sources,
        ),
      ],
      observations: const [],
      corrections: const [],
      forgetRequests: const [],
      activity: MemoryWriterActivity(
        topic: 'Synthetic task',
        currentTask: 'Synthetic work',
        decisions: const [],
        openQuestions: const [],
        evidence: sources,
      ),
    );
    Future<bool> commit({bool invalidate = false}) {
      var validations = 0;
      return repo.applyWriterResult(
        result: result,
        scopeKey: 'global',
        conversationId: 'writer',
        assistantId: 'a',
        sourceRevision: 0,
        expectedMemories: const [],
        allowActivitySummary: true,
        canCommit: () => true,
        validateEvidence: (evidence) async {
          validations++;
          if (invalidate && validations > 1) return false;
          return chat.validateMemoryEvidence(
            evidence: evidence,
            assistantId: 'a',
          );
        },
        acknowledge: () =>
            chat.setConversationLastMemoryExtractedOrder('writer', 0),
      );
    }

    // Failure after SQL mutations must roll back both disk and runtime cache.
    await expectLater(commit(invalidate: true), throwsStateError);
    expect(await repo.readAll(), isEmpty);
    expect(await repo.adaptive.readActivities(), isEmpty);
    expect(
      (await chat.getConversation('writer'))!.lastMemoryExtractedOrder,
      -1,
    );
    expect(
      (await harness.repository.readSnapshot()).entityCount(
        BusinessEntityKind.memoryEntry,
      ),
      0,
    );
    expect(await commit(), isTrue);
    expect((await repo.readAll()).single.content, 'Synthetic fact');
    expect(
      (await repo.adaptive.readActivities()).single.topic,
      'Synthetic task',
    );
    expect((await chat.getConversation('writer'))!.lastMemoryExtractedOrder, 0);
    // Replaying a response against an obsolete fact revision set is rejected.
    expect(await commit(), isFalse);
  });

  test('old extracted payload stays imported, not explicitly confirmed', () {
    final entry = MemoryEntry.fromPayload({
      'id': 'old',
      'scope': 'global',
      'type': 'workflow',
      'source': 'extracted',
      'content': 'Synthetic fact',
      'createdAt': 0,
      'updatedAt': 0,
    });
    expect(entry.metadata.evidenceKind, MemoryEvidenceKind.imported);
    expect(entry.metadata.userConfirmed, isFalse);
    expect(entry.revision, 1);
  });

  test('metadata lifetime and independent conversation threshold', () {
    final metadata = MemoryMetadata(
      evidenceKind: MemoryEvidenceKind.observed,
      validUntil: now.add(const Duration(days: 1)),
      evidence: [evidence('a', '1'), evidence('a', '2'), evidence('b', '3')],
    );
    expect(metadata.hasStableObservation, isFalse);
    expect(
      metadata
          .copyWith(evidence: [...metadata.evidence, evidence('c', '4')])
          .hasStableObservation,
      isTrue,
    );
    expect(metadata.usableAt(now), isTrue);
    expect(metadata.usableAt(now.add(const Duration(days: 1))), isFalse);
    expect(
      metadata.copyWith(validity: MemoryValidity.uncertain).usableAt(now),
      isFalse,
    );
  });

  test(
    'new entities round trip through actual SQLite business backup',
    () async {
      final harness = await createBusinessTestHarness();
      final store = AdaptiveMemoryRepository(harness.preferences);
      await store.putActivity(
        RecentActivity(
          conversationId: 'c',
          assistantId: 'a',
          scopeKey: 'assistant:a',
          topic: 'Synthetic project',
          updatedAt: now,
          sourceRevision: 1,
        ),
      );
      await store.putJob(
        MemoryJob(
          id: 'extract:c',
          type: MemoryJobType.extract,
          scopeKey: 'assistant:a',
          conversationId: 'c',
          sourceRevision: 1,
          createdAt: now,
          updatedAt: now,
        ),
      );
      final backup = BusinessSettingsRouter.exportSnapshot(
        await harness.repository.readSnapshot(),
      );
      final routed = BusinessSettingsRouter.normalizeAndRoute(backup);
      expect(routed.entityCount(BusinessEntityKind.memoryActivity), 1);
      expect(routed.entityCount(BusinessEntityKind.memoryJob), 1);
      await harness.repository.replaceSnapshot(routed);
      final snapshot = await harness.repository.readSnapshot();
      expect(snapshot.entityCount(BusinessEntityKind.memoryActivity), 1);
      expect(
        jsonDecode(
          snapshot.entities[BusinessEntityKind.memoryJob]!.single.payload,
        )['id'],
        'extract:c',
      );
    },
  );

  test('memory edit and claim invalidation commit together', () async {
    final harness = await createBusinessTestHarness();
    final repo = MemoryRepository(harness.preferences);
    final fact = await repo.create(
      scope: MemoryScope.global,
      type: MemoryType.workflow,
      content: 'Synthetic fact',
      source: MemorySource.manual,
    );
    final saved = await repo.adaptive.saveKnowledge(
      UserKnowledgeSnapshot(
        scopeKey: 'global',
        revision: 1,
        sourceRevision: 1,
        generatedAt: now,
        claims: [
          KnowledgeClaim(
            id: 'claim',
            section: 'working_style',
            text: 'Synthetic claim',
            evidenceKind: MemoryEvidenceKind.explicit,
            sourceRevisions: {fact.id: fact.revision},
          ),
        ],
      ),
      readMemories: repo.readAll,
      canCommit: () => true,
      now: now,
    );
    expect(saved, isTrue);
    await repo.updateContent(fact.id, 'Corrected synthetic fact');
    expect((await repo.readAll()).single.revision, 2);
    expect((await repo.adaptive.readKnowledge()).single.claims, isEmpty);
    expect((await repo.adaptive.readKnowledge()).single.isStale, isTrue);
  });

  test('deleting a source cannot survive as a derived claim', () async {
    final harness = await createBusinessTestHarness();
    final repo = MemoryRepository(harness.preferences);
    final fact = await repo.create(
      scope: MemoryScope.global,
      type: MemoryType.identity,
      content: 'Synthetic location',
      source: MemorySource.manual,
    );
    await repo.adaptive.saveKnowledge(
      UserKnowledgeSnapshot(
        scopeKey: 'global',
        revision: 1,
        sourceRevision: 1,
        generatedAt: now,
        claims: [
          KnowledgeClaim(
            id: 'claim',
            section: 'background',
            text: 'Synthetic background',
            evidenceKind: MemoryEvidenceKind.explicit,
            sourceRevisions: {fact.id: 1},
          ),
        ],
      ),
      readMemories: repo.readAll,
      canCommit: () => true,
      now: now,
    );
    await repo.hardDelete(fact.id);
    expect((await repo.adaptive.readKnowledge()).single.claims, isEmpty);
    final persisted = await harness.repository.readSnapshot();
    expect(persisted.entityCount(BusinessEntityKind.memoryEntry), 0);
    final raw =
        persisted.entities[BusinessEntityKind.memoryKnowledge]!.single.payload;
    expect(raw, isNot(contains('Synthetic background')));
  });

  test(
    'same user evidence is idempotent and does not change ordering time',
    () async {
      final harness = await createBusinessTestHarness();
      final repo = MemoryRepository(harness.preferences);
      final fact = await repo.create(
        scope: MemoryScope.global,
        type: MemoryType.workflow,
        content: 'Synthetic preference',
        source: MemorySource.extracted,
      );
      await repo.attachEvidence(fact.id, [evidence('c', 'u')]);
      final revision = (await repo.readAll()).single.revision;
      await repo.attachEvidence(fact.id, [evidence('c', 'u')]);
      final read = (await repo.readAll()).single;
      expect(read.metadata.evidence, hasLength(1));
      expect(read.revision, revision);
      expect(read.updatedAt, fact.updatedAt);
      await expectLater(
        repo.attachEvidence(fact.id, [
          evidence('d', 'v', scope: 'assistant:a'),
        ]),
        throwsFormatException,
      );
    },
  );

  test(
    'knowledge revoked or invalidated while the write is open is not published',
    () async {
      final harness = await createBusinessTestHarness();
      final repo = MemoryRepository(harness.preferences);
      final fact = await repo.create(
        scope: MemoryScope.global,
        type: MemoryType.workflow,
        content: 'Synthetic fact',
        source: MemorySource.manual,
      );
      UserKnowledgeSnapshot snapshot() => UserKnowledgeSnapshot(
        scopeKey: 'global',
        revision: 1,
        sourceRevision: 1,
        generatedAt: now,
        claims: [
          KnowledgeClaim(
            id: 'claim',
            section: 'working_style',
            text: 'Synthetic claim',
            evidenceKind: MemoryEvidenceKind.explicit,
            sourceRevisions: {fact.id: fact.revision},
          ),
        ],
      );

      // Access revoked after the pre-write check, inside the write transaction.
      var reads = 0;
      var allowed = true;
      expect(
        await repo.adaptive.saveKnowledge(
          snapshot(),
          readMemories: () async {
            reads++;
            if (reads > 1) allowed = false;
            return repo.readAll();
          },
          canCommit: () => allowed,
          now: now,
        ),
        isFalse,
      );
      expect(reads, 2);
      expect(await repo.adaptive.readKnowledge(), isEmpty);

      // Source evidence invalidated at the last moment.
      var validations = 0;
      expect(
        await repo.adaptive.saveKnowledge(
          snapshot(),
          readMemories: repo.readAll,
          canCommit: () => true,
          now: now,
          validateEvidence: () async => ++validations < 2,
        ),
        isFalse,
      );
      expect(validations, 2);
      expect(await repo.adaptive.readKnowledge(), isEmpty);

      // The authoritative source disappeared while the transaction was open.
      var sourceReads = 0;
      expect(
        await repo.adaptive.saveKnowledge(
          snapshot(),
          readMemories: () async {
            sourceReads++;
            if (sourceReads < 2) return repo.readAll();
            return const <MemoryEntry>[];
          },
          canCommit: () => true,
          now: now,
          expectedRevisions: {fact.id: fact.revision},
        ),
        isFalse,
      );
      expect(sourceReads, 2);
      expect(await repo.adaptive.readKnowledge(), isEmpty);
      final persisted = await harness.repository.readSnapshot();
      expect(persisted.entityCount(BusinessEntityKind.memoryKnowledge), 0);
    },
  );

  test('activity revoked while the write is open is not published', () async {
    final harness = await createBusinessTestHarness();
    final store = AdaptiveMemoryRepository(harness.preferences);
    RecentActivity activity(String topic, int revision) => RecentActivity(
      conversationId: 'c',
      assistantId: 'a',
      scopeKey: 'assistant:a',
      topic: topic,
      updatedAt: now,
      sourceRevision: revision,
    );

    var checks = 0;
    await store.putActivity(
      activity('Synthetic project', 1),
      canCommit: () => ++checks == 1,
    );
    expect(checks, 2);
    expect(await store.readActivities(), isEmpty);
    expect(
      (await harness.repository.readSnapshot()).entityCount(
        BusinessEntityKind.memoryActivity,
      ),
      0,
    );

    // A removal tombstone survives a late, already revoked capture.
    await store.putActivity(activity('Synthetic project', 1));
    await store.excludeActivities(['c']);
    await store.putActivity(
      activity('Restored text', 2),
      canCommit: () => false,
    );
    final stored = (await store.readActivities()).single;
    expect(stored.excluded, isTrue);
    expect(stored.topic, isEmpty);
    expect(stored.sourceRevision, 1);
    final persisted = await harness.repository.readSnapshot();
    expect(
      persisted.entities[BusinessEntityKind.memoryActivity]!.single.payload,
      isNot(contains('Restored text')),
    );
  });

  test(
    'a memory clear starts a new learning boundary at the current end',
    () async {
      final harness = await createBusinessTestHarness();
      final chat = ChatDatabaseRepository(harness.database);
      await chat.putConversation(
        Conversation(id: 'boundary', title: 'Synthetic', assistantId: 'a'),
      );
      for (var order = 0; order < 3; order++) {
        await chat.putMessage(
          ChatMessage(
            id: 'm$order',
            role: order.isEven ? 'user' : 'assistant',
            content: 'Synthetic message $order',
            conversationId: 'boundary',
            timestamp: now,
          ),
          messageOrder: order,
        );
      }
      window(int watermark) => chat.readMemoryWriterWindow(
        conversationId: 'boundary',
        assistantId: 'a',
        scopeKey: 'global',
        watermark: watermark,
        minAssistantTurns: 0,
        now: now,
      );
      expect((await window(-1))!.messages, hasLength(3));
      expect(await chat.advanceAllMemoryWatermarksToEnd(), {'boundary': 2});
      expect(
        (await chat.getConversation('boundary'))!.lastMemoryExtractedOrder,
        2,
      );
      expect((await window(2))!.messages, isEmpty);
      // A boundary never moves backwards.
      expect(await chat.advanceAllMemoryWatermarksToEnd(), isEmpty);

      // Only content created after the boundary can be learned again.
      await chat.putMessage(
        ChatMessage(
          id: 'later',
          role: 'user',
          content: 'Synthetic later message',
          conversationId: 'boundary',
          timestamp: now,
        ),
        messageOrder: 3,
      );
      expect((await window(2))!.messages.map((message) => message.id), [
        'later',
      ]);
    },
  );

  test('profile writes recheck access inside the final transaction', () async {
    final harness = await createBusinessTestHarness();
    final repo = MemoryRepository(harness.preferences);
    var checks = 0;
    await expectLater(
      repo.putProfileField(
        'preferred_name',
        'Synthetic name',
        MemorySource.distilled,
        canWrite: () async => ++checks < 3,
      ),
      throwsA(isA<UserProfileAccessRevoked>()),
    );
    expect(checks, 3);
    expect(
      await ChatDatabaseRepository(harness.database).readProfileFields(),
      isEmpty,
    );
    expect(
      (await harness.repository.readSnapshot()).entityCount(
        BusinessEntityKind.userProfileField,
      ),
      0,
    );

    await repo.putProfileField(
      'preferred_name',
      'Synthetic retained',
      MemorySource.manual,
    );
    checks = 0;
    await expectLater(
      repo.removeProfileField(
        'preferred_name',
        canWrite: () async => ++checks < 3,
      ),
      throwsA(isA<UserProfileAccessRevoked>()),
    );
    expect(checks, 3);
    expect(
      (await ChatDatabaseRepository(
        harness.database,
      ).readProfileFields()).single.value,
      'Synthetic retained',
    );
    expect(
      (await harness.repository.readSnapshot()).entityCount(
        BusinessEntityKind.userProfileField,
      ),
      1,
    );
  });

  test('clear and learning boundary roll back together on failure', () async {
    final harness = await createBusinessTestHarness();
    final chat = ChatDatabaseRepository(harness.database);
    final repo = MemoryRepository(harness.preferences);
    await chat.putConversation(
      Conversation(id: 'atomic-clear', title: 'Synthetic', assistantId: 'a'),
    );
    await chat.putMessage(
      ChatMessage(
        id: 'before-clear',
        role: 'user',
        content: 'Synthetic source',
        conversationId: 'atomic-clear',
        timestamp: now,
      ),
      messageOrder: 0,
    );
    await repo.create(
      scope: MemoryScope.global,
      type: MemoryType.identity,
      content: 'Synthetic fact',
      source: MemorySource.manual,
    );
    await expectLater(
      repo.clearAdaptiveMemory(
        establishLearningBoundary: () async {
          await chat.advanceAllMemoryWatermarksToEnd();
          throw StateError('synthetic interruption before outer commit');
        },
      ),
      throwsStateError,
    );
    expect(await repo.readAll(), hasLength(1));
    expect(
      (await harness.repository.readSnapshot()).entityCount(
        BusinessEntityKind.memoryEntry,
      ),
      1,
    );
    expect(
      (await chat.getConversation('atomic-clear'))!.lastMemoryExtractedOrder,
      -1,
    );

    await repo.clearAdaptiveMemory(
      establishLearningBoundary: () async {
        await chat.advanceAllMemoryWatermarksToEnd();
      },
    );
    expect(await repo.readAll(), isEmpty);
    expect(
      (await harness.repository.readSnapshot()).entityCount(
        BusinessEntityKind.memoryEntry,
      ),
      0,
    );
    expect(
      (await chat.getConversation('atomic-clear'))!.lastMemoryExtractedOrder,
      0,
    );
  });

  test('interrupted jobs recover without losing blocked work', () async {
    final harness = await createBusinessTestHarness();
    final store = AdaptiveMemoryRepository(harness.preferences);
    var job = MemoryJob(
      id: 'extract:c',
      type: MemoryJobType.extract,
      scopeKey: 'global',
      sourceRevision: 1,
      createdAt: now,
      updatedAt: now,
    );
    job = job.transition(MemoryJobState.running, now, runId: 'synthetic-run');
    expect(await store.claimJob(job), isTrue);
    await store.recoverInterruptedJobs(now);
    expect((await store.readJobs()).single.state, MemoryJobState.pending);
    for (var i = 0; i < 5; i++) {
      job = job.failed(now, 'network');
    }
    expect(job.state, MemoryJobState.blocked);
    await store.putJob(job);
    await store.recoverInterruptedJobs(now);
    expect((await store.readJobs()).single.state, MemoryJobState.blocked);
    expect((await store.readJobs()).single.retryCount, 4);
  });
}
