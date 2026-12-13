import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:Kelivo/core/models/adaptive_memory.dart';
import 'package:Kelivo/core/models/memory_entry.dart';
import 'package:Kelivo/core/services/memory/memory_consolidator.dart';
import 'package:Kelivo/core/services/memory/memory_repository.dart';

import '../../../support/business_test_harness.dart';

void main() {
  final now = DateTime.utc(2026, 12, 12);
  MemoryEntry fact(
    String id, {
    String? conversation,
    int revision = 1,
    MemoryEvidenceKind kind = MemoryEvidenceKind.explicit,
    MemoryScope scope = MemoryScope.global,
    String? assistantId,
  }) => MemoryEntry(
    id: id,
    scope: scope,
    assistantId: assistantId,
    type: MemoryType.workflow,
    content: 'Synthetic preference $id',
    createdAt: now,
    updatedAt: now,
    metadata: MemoryMetadata(
      evidenceKind: kind,
      revision: revision,
      evidence: [
        if (conversation != null)
          MemoryEvidence(
            conversationId: conversation,
            messageId: 'u-$id',
            scopeKey: scope == MemoryScope.global
                ? 'global'
                : 'assistant:$assistantId',
            sourceRevision: 1,
            observedAt: now,
          ),
      ],
    ),
  );
  String response(List<String> ids, {String kind = 'explicit'}) => jsonEncode({
    'knowledge': {
      for (final section in KnowledgeClaim.sections)
        section: section == 'preferences'
            ? [
                {
                  'text': 'Synthetic concise preference',
                  'evidenceKind': kind,
                  'sourceIds': ids,
                },
              ]
            : [],
    },
    'activeContexts': [],
    'suggestedMemoryChanges': [],
    'uncertainClaims': [],
  });

  test('activeContexts are persisted with the same evidence contract', () {
    final decoded = (jsonDecode(response(['f'])) as Map)
        .cast<String, dynamic>();
    decoded['activeContexts'] = [
      {
        'text': 'Synthetic active migration',
        'evidenceKind': 'explicit',
        'sourceIds': ['f'],
      },
    ];
    final snapshot = MemoryConsolidator.parse(
      jsonEncode(decoded),
      scopeKey: 'global',
      memories: [fact('f')],
      previous: null,
      now: now,
    );
    final active = snapshot.claims.singleWhere(
      (claim) => claim.section == KnowledgeClaim.activeContextSection,
    );
    expect(active.sourceRevisions, {'f': 1});
    expect(
      UserKnowledgeSnapshot.fromJson(
        snapshot.toJson(),
      ).claims.any((claim) => claim.id == active.id),
      isTrue,
    );
    (decoded['activeContexts'] as List).single['sourceIds'] = ['unknown'];
    expect(
      () => MemoryConsolidator.parse(
        jsonEncode(decoded),
        scopeKey: 'global',
        memories: [fact('f')],
        previous: null,
        now: now,
      ),
      throwsFormatException,
    );
  });

  test(
    'active contexts cannot upgrade observed evidence into explicit claims',
    () {
      final decoded = (jsonDecode(response(['f'], kind: 'observed')) as Map)
          .cast<String, dynamic>();
      decoded['activeContexts'] = [
        {
          'text': 'Synthetic project',
          'evidenceKind': 'explicit',
          'sourceIds': ['f'],
        },
      ];
      expect(
        () => MemoryConsolidator.parse(
          jsonEncode(decoded),
          scopeKey: 'global',
          memories: [fact('f', kind: MemoryEvidenceKind.observed)],
          previous: null,
          now: now,
        ),
        throwsFormatException,
      );
    },
  );

  test(
    'manual incremental organization bypasses thresholds without full rebuild',
    () async {
      final harness = await createBusinessTestHarness();
      final repository = MemoryRepository(harness.preferences);
      await repository.writeAll([fact('one')]);
      var calls = 0;
      Future<String> generate(String prompt) async {
        calls++;
        expect(prompt, contains('"mode":"incremental"'));
        return response(['one']);
      }

      final consolidator = MemoryConsolidator(repository);
      expect(
        await consolidator.run(
          scopeKey: 'global',
          canCommit: () => true,
          validateEvidence: (_) async => true,
          clock: () => now,
          generate: generate,
        ),
        isFalse,
      );
      expect(calls, 0);
      expect(
        await consolidator.run(
          scopeKey: 'global',
          userInitiated: true,
          canCommit: () => true,
          validateEvidence: (_) async => true,
          clock: () => now,
          generate: generate,
        ),
        isTrue,
      );
      expect(calls, 1);
    },
  );

  test(
    'one unusable source is excluded instead of blocking the whole scope',
    () async {
      final harness = await createBusinessTestHarness();
      final repository = MemoryRepository(harness.preferences);
      await repository.writeAll([
        fact('usable', conversation: 'c1'),
        fact('gone', conversation: 'c2'),
      ]);
      final consolidator = MemoryConsolidator(repository);
      final saved = await consolidator.run(
        scopeKey: 'global',
        userInitiated: true,
        canCommit: () => true,
        validateEvidence: (evidence) async =>
            evidence.every((source) => source.messageId != 'u-gone'),
        clock: () => now,
        generate: (prompt) async {
          expect(prompt, contains('"id":"usable"'));
          expect(prompt, isNot(contains('"id":"gone"')));
          return response(['usable']);
        },
      );
      expect(saved, isTrue);
      final snapshot = (await repository.adaptive.readKnowledge()).single;
      expect(snapshot.claims.single.sourceRevisions.keys, ['usable']);
      // The unusable fact is acknowledged as seen, so it cannot keep the
      // scope permanently due.
      expect(
        snapshot.processedRevisions.keys,
        containsAll(<String>['usable', 'gone']),
      );
    },
  );

  test('thresholds coalesce changes and never run without changes', () {
    final memories = [for (var i = 0; i < 8; i++) fact('f$i')];
    expect(
      MemoryConsolidator.isDue(memories: memories, previous: null, now: now),
      isTrue,
    );
    final previous = UserKnowledgeSnapshot(
      scopeKey: 'global',
      revision: 1,
      sourceRevision: 1,
      generatedAt: now,
      claims: [],
      processedRevisions: {
        for (final memory in memories) memory.id: memory.revision,
      },
    );
    expect(
      MemoryConsolidator.isDue(
        memories: memories,
        previous: previous,
        now: now.add(const Duration(days: 2)),
      ),
      isFalse,
    );
    final changed = [...memories, fact('new')];
    expect(
      MemoryConsolidator.isDue(memories: changed, previous: previous, now: now),
      isFalse,
    );
    expect(
      MemoryConsolidator.isDue(
        memories: changed,
        previous: previous,
        now: now.add(const Duration(days: 1)),
      ),
      isTrue,
    );
    expect(
      MemoryConsolidator.isDue(
        memories: changed,
        previous: previous,
        now: now,
        correction: true,
      ),
      isTrue,
    );
  });

  test('four distinct conversations trigger; one repeated source does not', () {
    expect(
      MemoryConsolidator.isDue(
        memories: [
          for (var i = 0; i < 4; i++) fact('f$i', conversation: 'c$i'),
        ],
        previous: null,
        now: now,
      ),
      isTrue,
    );
    expect(
      MemoryConsolidator.isDue(
        memories: [
          for (var i = 0; i < 4; i++) fact('f$i', conversation: 'same'),
        ],
        previous: null,
        now: now,
      ),
      isFalse,
    );
  });

  test('three independent observations can support one stable preference', () {
    final memories = [
      for (var i = 0; i < 3; i++)
        fact('f$i', conversation: 'c$i', kind: MemoryEvidenceKind.observed),
    ];
    final snapshot = MemoryConsolidator.parse(
      response(['f0', 'f1', 'f2'], kind: 'observed'),
      scopeKey: 'global',
      memories: memories,
      previous: null,
      now: now,
    );
    expect(snapshot.claims, hasLength(1));
    expect(snapshot.processedRevisions, {'f0': 1, 'f1': 1, 'f2': 1});
    expect(
      () => MemoryConsolidator.parse(
        response(['f0', 'f1'], kind: 'observed'),
        scopeKey: 'global',
        memories: memories,
        previous: null,
        now: now,
      ),
      throwsFormatException,
    );
    expect(
      () => MemoryConsolidator.parse(
        response(['f0', 'f1', 'f2']),
        scopeKey: 'global',
        memories: memories,
        previous: null,
        now: now,
      ),
      throwsFormatException,
    );
  });

  test('reject unknown sources and cross-scope facts', () {
    expect(
      () => MemoryConsolidator.parse(
        response(['unknown']),
        scopeKey: 'global',
        memories: [fact('known')],
        previous: null,
        now: now,
      ),
      throwsFormatException,
    );
    expect(
      () => MemoryConsolidator.parse(
        response(['private']),
        scopeKey: 'global',
        memories: [
          fact('private', scope: MemoryScope.assistant, assistantId: 'a'),
        ],
        previous: null,
        now: now,
      ),
      throwsFormatException,
    );
  });

  test(
    'full mode uses original facts instead of recursively summarizing profile',
    () {
      final previous = UserKnowledgeSnapshot(
        scopeKey: 'global',
        revision: 1,
        sourceRevision: 1,
        generatedAt: now,
        claims: [],
      );
      final prompt = MemoryConsolidator.buildPrompt(
        scopeKey: 'global',
        memories: [fact('f')],
        previous: previous,
        now: now,
        full: true,
      );
      expect(prompt, contains('"previousKnowledge":null'));
      expect(prompt, contains('Synthetic preference f'));
    },
  );

  test(
    'oversized input is deferred instead of silently discarding old facts',
    () {
      expect(
        () => MemoryConsolidator.buildPrompt(
          scopeKey: 'global',
          memories: [fact('f').copyWith(content: 'x' * 50000)],
          previous: null,
          now: now,
        ),
        throwsFormatException,
      );
    },
  );

  test(
    'SQLite publication rejects concurrent correction and permission revocation',
    () async {
      final harness = await createBusinessTestHarness();
      final repository = MemoryRepository(harness.preferences);
      await repository.writeAll([fact('f')]);
      final consolidator = MemoryConsolidator(repository);
      final saved = await consolidator.run(
        scopeKey: 'global',
        force: true,
        canCommit: () => true,
        validateEvidence: (_) async => true,
        generate: (_) async => response(['f']),
        clock: () => now,
      );
      expect(saved, isTrue);
      expect(
        (await repository.adaptive.readKnowledge()).single.claims,
        hasLength(1),
      );
      final changed = await consolidator.run(
        scopeKey: 'global',
        force: true,
        canCommit: () => true,
        validateEvidence: (_) async => true,
        generate: (_) async {
          await repository.runExclusive(
            () => repository.writeAll([
              fact('f').copyWith(content: 'Synthetic correction'),
            ]),
          );
          return response(['f']);
        },
        clock: () => now,
      );
      expect(changed, isFalse);
      expect(
        (await repository.adaptive.readKnowledge()).single.claims,
        isEmpty,
      );
      var allowed = true;
      expect(
        await consolidator.run(
          scopeKey: 'global',
          force: true,
          canCommit: () => allowed,
          validateEvidence: (_) async => true,
          generate: (_) async {
            allowed = false;
            return response(['f']);
          },
          clock: () => now,
        ),
        isFalse,
      );
    },
  );

  test(
    'scope job claim is atomic and interrupted work survives recovery',
    () async {
      final harness = await createBusinessTestHarness();
      final adaptive = MemoryRepository(harness.preferences).adaptive;
      final task = MemoryJob(
        id: 'consolidate:global',
        type: MemoryJobType.consolidate,
        scopeKey: 'global',
        sourceRevision: 1,
        createdAt: now,
        updatedAt: now,
        state: MemoryJobState.running,
        userInitiated: true,
      );
      final claimed = await Future.wait([
        adaptive.claimJob(task),
        adaptive.claimJob(task),
      ]);
      expect(claimed.where((value) => value), hasLength(1));
      await adaptive.recoverInterruptedJobs(
        now.add(const Duration(minutes: 1)),
      );
      final restored = (await adaptive.readJobs()).single;
      expect(restored.state, MemoryJobState.pending);
      expect(restored.userInitiated, isTrue);
      final failed = restored.failed(now, 'synthetic_failure');
      expect(failed.retryCount, 1);
      expect(failed.nextAttemptAt, now.add(const Duration(seconds: 30)));
    },
  );

  test(
    'incremental merge reads changed facts and preserves unrelated claims',
    () async {
      final harness = await createBusinessTestHarness();
      final repository = MemoryRepository(harness.preferences);
      final old = [
        for (var i = 0; i < 40; i++)
          fact('old$i').copyWith(content: 'Hiking mountains ' * 120),
      ];
      await repository.writeAll(old);
      const claim = KnowledgeClaim(
        id: 'keep-hiking',
        section: 'interests_goals',
        text: 'Enjoys alpine hiking',
        evidenceKind: MemoryEvidenceKind.explicit,
        sourceRevisions: {'old0': 1},
      );
      expect(
        await repository.adaptive.saveKnowledge(
          UserKnowledgeSnapshot(
            scopeKey: 'global',
            revision: 1,
            sourceRevision: 1,
            generatedAt: now,
            claims: [claim],
            processedRevisions: {for (final memory in old) memory.id: 1},
          ),
          readMemories: repository.readAll,
          canCommit: () => true,
          now: now,
        ),
        isTrue,
      );
      await repository.writeAll([
        ...old,
        fact('new-rust').copyWith(content: 'Rust compiler diagnostics'),
      ]);
      var calls = 0;
      expect(
        await MemoryConsolidator(repository).run(
          scopeKey: 'global',
          correction: true,
          canCommit: () => true,
          validateEvidence: (_) async => true,
          clock: () => now,
          generate: (prompt) async {
            calls++;
            expect(prompt, isNot(contains('Hiking mountains')));
            expect(prompt, isNot(contains('"id":"old')));
            return response(['new-rust']);
          },
        ),
        isTrue,
      );
      expect(calls, 1);
      final saved = (await repository.adaptive.readKnowledge()).single;
      expect(
        saved.claims.any(
          (value) => value.id == claim.id && value.text == claim.text,
        ),
        isTrue,
      );
      expect(saved.processedRevisions, hasLength(41));
    },
  );

  test(
    'rebuild refuses checkpoint claims with unknown evidence before calling model',
    () async {
      final harness = await createBusinessTestHarness();
      final repository = MemoryRepository(harness.preferences);
      final facts = [
        for (var i = 0; i < 3; i++)
          fact('large$i').copyWith(content: 'Synthetic fact ' * 1500),
      ];
      await repository.writeAll(facts);
      var calls = 0;
      final checkpoint = {
        'version': 1,
        'scopeKey': 'global',
        'inputRevisions': {
          for (final memory in facts) memory.id: memory.revision,
        },
        'phase': 'extract',
        'cursor': 0,
        'round': 0,
        'nextCandidates': [],
        'candidates': [
          const KnowledgeClaim(
            id: 'invalid',
            section: 'preferences',
            text: 'Synthetic invalid checkpoint',
            evidenceKind: MemoryEvidenceKind.explicit,
            sourceRevisions: {'missing-source': 1},
          ).toJson(),
        ],
      };
      await expectLater(
        MemoryConsolidator(repository).run(
          scopeKey: 'global',
          force: true,
          allowLargeRebuild: true,
          checkpoint: checkpoint,
          saveCheckpoint: (_) async {},
          canCommit: () => true,
          validateEvidence: (_) async => true,
          clock: () => now,
          generate: (_) async {
            calls++;
            return response(['large0']);
          },
        ),
        throwsFormatException,
      );
      expect(calls, 0);
      expect(await repository.adaptive.readKnowledge(), isEmpty);
    },
  );

  test(
    'rebuild merge cannot upgrade an observed candidate to explicit',
    () async {
      final harness = await createBusinessTestHarness();
      final repository = MemoryRepository(harness.preferences);
      await repository.writeAll([
        for (var i = 0; i < 3; i++)
          fact('large$i').copyWith(content: 'Synthetic fact ' * 1500),
      ]);
      await expectLater(
        MemoryConsolidator(repository).run(
          scopeKey: 'global',
          force: true,
          allowLargeRebuild: true,
          saveCheckpoint: (_) async {},
          canCommit: () => true,
          validateEvidence: (_) async => true,
          clock: () => now,
          generate: (prompt) async => response([
            for (var i = 0; i < 3; i++)
              if (prompt.contains('large$i')) 'large$i',
          ], kind: prompt.contains('这是最终合并') ? 'explicit' : 'observed'),
        ),
        throwsFormatException,
      );
      expect(await repository.adaptive.readKnowledge(), isEmpty);
    },
  );

  test(
    'user correction leaves truthful facts intact and survives a full rebuild',
    () async {
      final harness = await createBusinessTestHarness();
      final repository = MemoryRepository(harness.preferences);
      final source = fact(
        'original',
      ).copyWith(content: 'Uses Flutter occasionally');
      await repository.writeAll([source]);
      final initial = MemoryConsolidator.parse(
        response(['original']),
        scopeKey: 'global',
        memories: [source],
        previous: null,
        now: now,
      );
      expect(
        await repository.adaptive.saveKnowledge(
          initial,
          readMemories: repository.readAll,
          canCommit: () => true,
          now: now,
        ),
        isTrue,
      );
      final claim = initial.claims.single;
      expect(
        await repository.correctKnowledgeClaim(
          scopeKey: 'global',
          expected: claim,
          content: 'I use Flutter occasionally, not professionally',
        ),
        isTrue,
      );
      final facts = await repository.readAll();
      expect(
        facts.singleWhere((entry) => entry.id == 'original').content,
        source.content,
      );
      final correction = facts.singleWhere((entry) => entry.id != 'original');
      expect(correction.metadata.userConfirmed, isTrue);
      expect(correction.metadata.userPinned, isTrue);
      expect(correction.relatedIds, ['original']);
      expect(
        await repository.correctKnowledgeClaim(
          scopeKey: 'global',
          expected: claim,
          content: 'Stale correction',
        ),
        isFalse,
      );
      expect(
        await MemoryConsolidator(repository).run(
          scopeKey: 'global',
          force: true,
          canCommit: () => true,
          validateEvidence: (_) async => true,
          clock: () => now,
          generate: (_) async => jsonEncode({
            'knowledge': {
              for (final section in KnowledgeClaim.sections) section: [],
            },
          }),
        ),
        isTrue,
      );
      final saved = (await repository.adaptive.readKnowledge()).single;
      expect(saved.claims.single.text, correction.content);
      expect(saved.claims.single.sourceRevisions, {
        correction.id: correction.revision,
      });
    },
  );

  test('large full rebuild requires approval before any model call', () async {
    final harness = await createBusinessTestHarness();
    final repository = MemoryRepository(harness.preferences);
    await repository.writeAll([
      for (var i = 0; i < 3; i++)
        fact('large$i').copyWith(content: 'Synthetic fact ' * 1500),
    ]);
    var calls = 0;
    await expectLater(
      MemoryConsolidator(repository).run(
        scopeKey: 'global',
        force: true,
        canCommit: () => true,
        validateEvidence: (_) async => true,
        generate: (_) async {
          calls++;
          return response(['large0']);
        },
        clock: () => now,
      ),
      throwsFormatException,
    );
    expect(calls, 0);
  });

  test(
    'large rebuild resumes completed batches and records complete input coverage',
    () async {
      final harness = await createBusinessTestHarness();
      final repository = MemoryRepository(harness.preferences);
      await repository.writeAll([
        for (var i = 0; i < 3; i++)
          fact('large$i').copyWith(content: 'Synthetic fact ' * 1500),
      ]);
      final consolidator = MemoryConsolidator(repository);
      Map<String, dynamic>? checkpoint;
      var calls = 0;
      Future<void> save(Map<String, dynamic> progress) async {
        checkpoint = (jsonDecode(jsonEncode(progress)) as Map)
            .cast<String, dynamic>();
      }

      Future<String> model(String prompt) async {
        calls++;
        if (calls == 2) throw StateError('synthetic_network_failure');
        final ids = [
          for (var i = 0; i < 3; i++)
            if (prompt.contains('large$i')) 'large$i',
        ];
        return response(ids);
      }

      await expectLater(
        consolidator.run(
          scopeKey: 'global',
          force: true,
          allowLargeRebuild: true,
          canCommit: () => true,
          validateEvidence: (_) async => true,
          generate: model,
          saveCheckpoint: save,
          clock: () => now,
        ),
        throwsStateError,
      );
      expect(checkpoint?['cursor'], 1);
      final saved = await consolidator.run(
        scopeKey: 'global',
        force: true,
        allowLargeRebuild: true,
        checkpoint: checkpoint,
        saveCheckpoint: save,
        canCommit: () => true,
        validateEvidence: (_) async => true,
        generate: model,
        clock: () => now,
      );
      expect(saved, isTrue);
      expect(
        calls,
        4,
      ); // First batch, failed second batch, resumed batch, final merge.
      final snapshot = (await repository.adaptive.readKnowledge()).single;
      expect(snapshot.processedRevisions.keys.toSet(), {
        'large0',
        'large1',
        'large2',
      });
      expect(snapshot.claims.single.sourceRevisions.keys.toSet(), {
        'large0',
        'large1',
        'large2',
      });
    },
  );
}
