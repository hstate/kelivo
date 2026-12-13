import 'package:flutter_test/flutter_test.dart';
import 'package:Kelivo/core/models/adaptive_memory.dart';
import 'package:Kelivo/core/models/memory_entry.dart';
import 'package:Kelivo/core/services/memory/memory_repository.dart';
import 'package:Kelivo/core/services/memory/memory_writer.dart';

import '../../../support/business_test_harness.dart';

void main() {
  final observedAt = DateTime.utc(2026, 12, 13);
  final clock = DateTime.now().toUtc();

  MemoryEvidence source(String messageId, {String conversationId = 'c1'}) =>
      MemoryEvidence(
        conversationId: conversationId,
        messageId: messageId,
        scopeKey: 'global',
        sourceRevision: 1,
        observedAt: observedAt,
      );

  MemoryWriterCandidate candidate(
    String content, {
    String messageId = 'u1',
    MemoryType type = MemoryType.identity,
  }) => MemoryWriterCandidate(
    content: content,
    type: type,
    evidenceKind: MemoryEvidenceKind.explicit,
    evidence: [source(messageId)],
  );

  MemoryWriterResult result({
    List<MemoryWriterCandidate> memories = const [],
    List<MemorySupersedeCandidate> supersedes = const [],
  }) => MemoryWriterResult(
    memories: memories,
    observations: const [],
    corrections: const [],
    activity: null,
    forgetRequests: const [],
    supersedes: supersedes,
  );

  MemoryPendingFact pendingFact({
    required String id,
    required String content,
    String messageId = 'u1',
    String conversationId = 'c1',
    int attempts = 1,
    String reason = 'judge_failed',
    DateTime? validUntil,
  }) => MemoryPendingFact(
    id: id,
    scopeKey: 'global',
    assistantId: 'a1',
    conversationId: conversationId,
    content: content,
    type: MemoryType.identity,
    evidenceKind: MemoryEvidenceKind.explicit,
    evidence: [source(messageId, conversationId: conversationId)],
    sourceRevision: 3,
    attempts: attempts,
    reason: reason,
    createdAt: clock,
    lastAttemptAt: clock,
    validUntil: validUntil,
  );

  Future<MemoryEntry> seed(
    MemoryRepository repository, {
    required String content,
    MemorySource origin = MemorySource.extracted,
    MemoryType type = MemoryType.identity,
  }) => repository.create(
    scope: MemoryScope.global,
    type: type,
    content: content,
    source: origin,
    metadata: MemoryMetadata(
      evidenceKind: origin == MemorySource.manual
          ? MemoryEvidenceKind.manual
          : MemoryEvidenceKind.explicit,
      evidence: [source('u0')],
    ),
  );

  Future<bool> apply(
    MemoryRepository repository,
    MemoryWriterResult batch, {
    MemoryPendingUpdate? pending,
  }) async => repository.applyWriterResult(
    result: batch,
    scopeKey: 'global',
    conversationId: 'c1',
    assistantId: 'a1',
    sourceRevision: 3,
    expectedMemories: await repository.readAll(),
    canCommit: () => true,
    validateEvidence: (_) async => true,
    acknowledge: () async {},
    pending: pending,
  );

  test(
    'supersede keeps the old fact as history and adds the new one',
    () async {
      final harness = await createBusinessTestHarness();
      final repository = MemoryRepository(harness.preferences);
      final old = await seed(repository, content: 'User lives in Beijing');

      expect(
        await apply(
          repository,
          result(
            supersedes: [
              MemorySupersedeCandidate(
                candidate: candidate('User lives in Shanghai'),
                targetMemoryId: old.id,
              ),
            ],
          ),
        ),
        isTrue,
      );

      final all = await repository.readAll();
      expect(all, hasLength(2));
      final previous = all.firstWhere((entry) => entry.id == old.id);
      final current = all.firstWhere((entry) => entry.id != old.id);
      expect(previous.status, MemoryStatus.archived);
      expect(previous.metadata.validity, MemoryValidity.superseded);
      expect(previous.metadata.supersededBy, current.id);
      expect(previous.metadata.revision, old.revision + 1);
      expect(current.status, MemoryStatus.active);
      expect(current.content, 'User lives in Shanghai');
      expect(current.metadata.evidence.single.messageId, 'u1');
    },
  );

  test('a protected fact is never superseded and nothing is written', () async {
    final harness = await createBusinessTestHarness();
    final repository = MemoryRepository(harness.preferences);
    final old = await seed(
      repository,
      content: 'User lives in Beijing',
      origin: MemorySource.manual,
    );

    expect(
      await apply(
        repository,
        result(
          supersedes: [
            MemorySupersedeCandidate(
              candidate: candidate('User lives in Shanghai'),
              targetMemoryId: old.id,
            ),
          ],
        ),
      ),
      isFalse,
    );

    final all = await repository.readAll();
    expect(all, hasLength(1));
    expect(all.single.id, old.id);
    expect(all.single.status, MemoryStatus.active);
    expect(all.single.content, 'User lives in Beijing');
    expect(all.single.revision, old.revision);
  });

  test(
    'pending candidates are stored, replaced and removed in one write',
    () async {
      final harness = await createBusinessTestHarness();
      final repository = MemoryRepository(harness.preferences);
      final stale = pendingFact(
        id: 'pending:c0:1:1',
        content: 'Synthetic stale fact',
        messageId: 'u9',
        conversationId: 'c0',
      );
      final first = pendingFact(
        id: 'pending:c1:3:1',
        content: 'Synthetic undecided fact',
      );
      final second = pendingFact(
        id: 'pending:c1:3:2',
        content: 'Synthetic second undecided fact',
        messageId: 'u2',
        attempts: 2,
        reason: 'uncertain',
      );

      expect(
        await apply(
          repository,
          result(),
          pending: MemoryPendingUpdate(upserts: [stale]),
        ),
        isTrue,
      );
      expect(
        await apply(
          repository,
          result(),
          pending: MemoryPendingUpdate(
            upserts: [first, second],
            removeIds: {'pending:c0:1:1'},
          ),
        ),
        isTrue,
      );

      final facts = await repository.adaptive.readPendingFacts();
      expect(
        facts.map((fact) => fact.id),
        unorderedEquals(<String>['pending:c1:3:1', 'pending:c1:3:2']),
      );
      expect(
        facts.firstWhere((fact) => fact.id == 'pending:c1:3:2').attempts,
        2,
      );
      expect(await repository.readAll(), isEmpty);
    },
  );

  test('a pending candidate leaves once the same fact is active', () async {
    final harness = await createBusinessTestHarness();
    final repository = MemoryRepository(harness.preferences);

    expect(
      await apply(
        repository,
        result(),
        pending: MemoryPendingUpdate(
          upserts: [
            pendingFact(
              id: 'pending:c1:3:1',
              content: 'Synthetic decided fact',
            ),
          ],
        ),
      ),
      isTrue,
    );
    expect(
      await apply(
        repository,
        result(memories: [candidate('Synthetic decided fact')]),
      ),
      isTrue,
    );

    expect(await repository.readAll(), hasLength(1));
    expect(await repository.adaptive.readPendingFacts(), isEmpty);
  });

  test('an upsert that matches an active fact is not stored', () async {
    final harness = await createBusinessTestHarness();
    final repository = MemoryRepository(harness.preferences);
    await seed(repository, content: 'Synthetic existing fact');

    expect(
      await apply(
        repository,
        result(),
        pending: MemoryPendingUpdate(
          upserts: [
            pendingFact(
              id: 'pending:c1:3:1',
              content: 'Synthetic existing fact',
            ),
          ],
        ),
      ),
      isTrue,
    );

    expect(await repository.adaptive.readPendingFacts(), isEmpty);
  });

  test('pending lifetime survives storage and explicit retry', () {
    final deadline = DateTime.utc(2026, 12, 20);
    final fact = pendingFact(
      id: 'deadline',
      content: 'Synthetic deadline',
      attempts: 3,
      validUntil: deadline,
    );
    final decoded = MemoryPendingFact.fromJson(fact.toJson());
    expect(decoded.parked, isTrue);
    expect(decoded.validUntil, deadline);
    final resumed = decoded.retry(DateTime.utc(2026, 12, 19));
    expect(resumed.attempts, 0);
    expect(resumed.parked, isFalse);
    expect(
      resumed.attempted(DateTime.utc(2026, 12, 19), 'uncertain').validUntil,
      deadline,
    );
    expect(
      decoded.expiredAt(deadline.subtract(const Duration(seconds: 1))),
      isFalse,
    );
    expect(decoded.expiredAt(deadline), isTrue);
  });

  test(
    'only an unchanged persisted candidate may carry foreign evidence',
    () async {
      final harness = await createBusinessTestHarness();
      final repository = MemoryRepository(harness.preferences);
      final fact = pendingFact(
        id: 'foreign',
        content: 'Synthetic earlier fact',
        conversationId: 'c0',
        validUntil: clock.add(const Duration(days: 1)),
      );
      await apply(
        repository,
        result(),
        pending: MemoryPendingUpdate(upserts: [fact]),
      );
      MemoryWriterCandidate resolved(String content) => MemoryWriterCandidate(
        content: content,
        type: fact.type,
        evidenceKind: fact.evidenceKind,
        evidence: fact.evidence,
        validUntil: fact.validUntil,
      );
      await expectLater(
        apply(
          repository,
          result(memories: [resolved('Synthetic different fact')]),
          pending: MemoryPendingUpdate(removeIds: {fact.id}),
        ),
        throwsFormatException,
      );
      await expectLater(
        apply(repository, result(memories: [resolved(fact.content)])),
        throwsFormatException,
      );
      expect(await repository.readAll(), isEmpty);
      expect(await repository.adaptive.readPendingFacts(), hasLength(1));
      expect(
        await apply(
          repository,
          result(memories: [resolved(fact.content)]),
          pending: MemoryPendingUpdate(removeIds: {fact.id}),
        ),
        isTrue,
      );
      final stored = (await repository.readAll()).single;
      expect(stored.metadata.evidence.single.conversationId, 'c0');
      expect(stored.metadata.validUntil, fact.validUntil);
      expect(await repository.adaptive.readPendingFacts(), isEmpty);
    },
  );

  test('expired pending candidates cannot be upserted again', () async {
    final harness = await createBusinessTestHarness();
    final repository = MemoryRepository(harness.preferences);
    final expired = pendingFact(
      id: 'expired',
      content: 'Synthetic past plan',
      validUntil: DateTime.utc(2000),
    );
    expect(
      await apply(
        repository,
        result(),
        pending: MemoryPendingUpdate(upserts: [expired]),
      ),
      isTrue,
    );
    expect(await repository.adaptive.readPendingFacts(), isEmpty);
    expect(await repository.readAll(), isEmpty);
  });

  test('clearing memory also clears pending candidates', () async {
    final harness = await createBusinessTestHarness();
    final repository = MemoryRepository(harness.preferences);
    await apply(
      repository,
      result(),
      pending: MemoryPendingUpdate(
        upserts: [
          pendingFact(
            id: 'pending:c1:3:1',
            content: 'Synthetic undecided fact',
          ),
        ],
      ),
    );

    await repository.clearAdaptiveMemory();

    expect(await repository.adaptive.readPendingFacts(), isEmpty);
  });

  test('deleting a conversation drops its pending candidates', () async {
    final harness = await createBusinessTestHarness();
    final repository = MemoryRepository(harness.preferences);
    await apply(
      repository,
      result(),
      pending: MemoryPendingUpdate(
        upserts: [
          pendingFact(id: 'pending:c1:3:1', content: 'Synthetic kept fact'),
          pendingFact(
            id: 'pending:c0:1:1',
            content: 'Synthetic dropped fact',
            messageId: 'u9',
            conversationId: 'c0',
          ),
        ],
      ),
    );

    await repository.removeConversationSources({'c0'});

    final facts = await repository.adaptive.readPendingFacts();
    expect(facts.map((fact) => fact.id), ['pending:c1:3:1']);
  });
}
