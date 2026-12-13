import 'package:flutter_test/flutter_test.dart';
import 'package:Kelivo/core/models/memory_entry.dart';
import 'package:Kelivo/core/services/memory/memory_repository.dart';
import 'package:Kelivo/core/services/memory/memory_writer.dart';

import '../../../support/business_test_harness.dart';

void main() {
  final now = DateTime.utc(2026, 12, 13);

  MemoryEvidence source(String messageId, {String scopeKey = 'global'}) =>
      MemoryEvidence(
        conversationId: 'c1',
        messageId: messageId,
        scopeKey: scopeKey,
        sourceRevision: 1,
        observedAt: now,
      );

  Future<MemoryEntry> seedTarget(MemoryRepository repository) =>
      repository.create(
        scope: MemoryScope.global,
        type: MemoryType.workflow,
        content: 'Synthetic fact to forget',
        source: MemorySource.extracted,
        metadata: MemoryMetadata(
          evidenceKind: MemoryEvidenceKind.explicit,
          evidence: [source('u0')],
        ),
      );

  MemoryWriterResult resultWith(
    String targetId, {
    String scopeKey = 'global',
  }) => MemoryWriterResult(
    memories: [
      MemoryWriterCandidate(
        content: 'Synthetic new fact',
        type: MemoryType.workflow,
        evidenceKind: MemoryEvidenceKind.explicit,
        evidence: [source('u1', scopeKey: scopeKey)],
      ),
    ],
    observations: const [],
    corrections: const [],
    activity: null,
    forgetRequests: [
      MemoryForgetCandidate(
        content: 'Synthetic forget request',
        targetMemoryIds: [targetId],
        evidence: [source('u1', scopeKey: scopeKey)],
      ),
    ],
  );

  Future<bool> apply(
    MemoryRepository repository,
    MemoryWriterResult result, {
    String scopeKey = 'global',
  }) async => repository.applyWriterResult(
    result: result,
    scopeKey: scopeKey,
    conversationId: 'c1',
    assistantId: 'a1',
    sourceRevision: 3,
    expectedMemories: await repository.readAll(),
    canCommit: () => true,
    validateEvidence: (_) async => true,
    acknowledge: () async {},
  );

  test(
    'a forget request is stored as a candidate and deletes nothing',
    () async {
      final harness = await createBusinessTestHarness();
      final repository = MemoryRepository(harness.preferences);
      final target = await seedTarget(repository);

      expect(await apply(repository, resultWith(target.id)), isTrue);

      expect(
        (await repository.readAll()).map((memory) => memory.content),
        containsAll(<String>['Synthetic fact to forget', 'Synthetic new fact']),
      );
      final intents = await repository.adaptive.readForgetIntents();
      expect(intents, hasLength(1));
      expect(intents.single.targetMemoryIds, [target.id]);
      expect(intents.single.conversationId, 'c1');
      expect(await repository.adaptive.readForgetPolicies(), isEmpty);

      // The same window proposed again must not pile up duplicate requests.
      expect(await apply(repository, resultWith(target.id)), isTrue);
      expect(await repository.adaptive.readForgetIntents(), hasLength(1));
    },
  );

  test('confirming deletes the named fact and excludes its sources', () async {
    final harness = await createBusinessTestHarness();
    final repository = MemoryRepository(harness.preferences);
    final target = await seedTarget(repository);
    await apply(repository, resultWith(target.id));
    final intent = (await repository.adaptive.readForgetIntents()).single;

    expect(
      await repository.resolveForgetIntent(intent.id, confirm: true),
      isTrue,
    );

    final memories = await repository.readAll();
    expect(memories.map((memory) => memory.id), isNot(contains(target.id)));
    expect(
      memories.map((memory) => memory.content),
      contains('Synthetic new fact'),
    );
    expect(await repository.adaptive.readForgetIntents(), isEmpty);
    final policies = await repository.adaptive.readForgetPolicies();
    expect(policies, hasLength(1));
    expect(policies.single.messageIds, ['u0']);
    // A resolved request cannot be resolved twice.
    expect(
      await repository.resolveForgetIntent(intent.id, confirm: true),
      isFalse,
    );
  });

  test('dismissing only removes the request', () async {
    final harness = await createBusinessTestHarness();
    final repository = MemoryRepository(harness.preferences);
    final target = await seedTarget(repository);
    await apply(repository, resultWith(target.id));
    final intent = (await repository.adaptive.readForgetIntents()).single;

    expect(
      await repository.resolveForgetIntent(intent.id, confirm: false),
      isTrue,
    );

    expect(
      (await repository.readAll()).map((memory) => memory.id),
      contains(target.id),
    );
    expect(await repository.adaptive.readForgetIntents(), isEmpty);
    expect(await repository.adaptive.readForgetPolicies(), isEmpty);
  });

  test('a request cannot reach a fact outside its own scope', () async {
    final harness = await createBusinessTestHarness();
    final repository = MemoryRepository(harness.preferences);
    final target = await seedTarget(repository);
    expect(
      await apply(
        repository,
        resultWith(target.id, scopeKey: 'assistant:a1'),
        scopeKey: 'assistant:a1',
      ),
      isTrue,
    );
    final intent = (await repository.adaptive.readForgetIntents()).single;
    expect(intent.scopeKey, 'assistant:a1');

    expect(
      await repository.resolveForgetIntent(intent.id, confirm: true),
      isTrue,
    );

    expect(
      (await repository.readAll()).map((memory) => memory.id),
      contains(target.id),
    );
    expect(await repository.adaptive.readForgetPolicies(), isEmpty);
  });

  test('a request whose facts are gone leaves with the next write', () async {
    final harness = await createBusinessTestHarness();
    final repository = MemoryRepository(harness.preferences);
    final target = await seedTarget(repository);
    await apply(repository, resultWith(target.id));
    expect(await repository.adaptive.readForgetIntents(), hasLength(1));

    await repository.hardDeleteMany([target.id]);

    expect(await repository.adaptive.readForgetIntents(), isEmpty);
  });

  test('clearing memory also clears pending requests', () async {
    final harness = await createBusinessTestHarness();
    final repository = MemoryRepository(harness.preferences);
    final target = await seedTarget(repository);
    await apply(repository, resultWith(target.id));
    expect(await repository.adaptive.readForgetIntents(), hasLength(1));

    await repository.clearAdaptiveMemory();

    expect(await repository.adaptive.readForgetIntents(), isEmpty);
  });
}
