import 'package:flutter_test/flutter_test.dart';
import 'package:Kelivo/core/models/adaptive_memory.dart';
import 'package:Kelivo/core/models/memory_entry.dart';
import 'package:Kelivo/core/services/memory/memory_context_composer.dart';

void main() {
  final now = DateTime.utc(2026, 12, 12);
  RecentActivity activity(
    String id,
    String topic, {
    DateTime? updatedAt,
    bool excluded = false,
  }) => RecentActivity(
    conversationId: id,
    assistantId: 'a',
    scopeKey: 'global',
    topic: topic,
    updatedAt: updatedAt ?? now,
    sourceRevision: 1,
    excluded: excluded,
  );
  MemoryContextResult compose(
    String query,
    List<RecentActivity> activities, {
    String profile = '',
    int budget = 2000,
    String conversation = 'current',
    Map<String, List<String>> clues = const {},
  }) => MemoryContextComposer.compose(
    profileBlock: profile,
    knowledge: const [],
    memories: const [],
    activities: activities,
    userClues: clues,
    userMessage: query,
    conversationId: conversation,
    now: now,
    availableInputBudget: budget,
  );

  test(
    'local topic relevance does not force the most recent unrelated activity',
    () {
      final result = compose('Flutter ListView performance', [
        activity('travel', 'A travel plan'),
        activity('code', 'Flutter ListView optimization'),
      ]);
      expect(result.includedConversationIds, ['code']);
      expect(result.dynamicBlock, isNot(contains('travel plan')));
      expect(
        compose('Why is the sky blue?', [
          activity('code', 'Flutter ListView'),
        ]).dynamicBlock,
        isEmpty,
      );
    },
  );

  test(
    'continuation can select recent context but never current excluded or expired',
    () {
      final result = compose('continue', [
        activity('current', 'Current'),
        activity('excluded', 'Excluded', excluded: true),
        activity(
          'expired',
          'Old',
          updatedAt: now.subtract(const Duration(days: 8)),
        ),
        activity('recent', 'Recent task'),
      ]);
      expect(result.includedConversationIds, ['recent']);
    },
  );

  test('dynamic hash changes independently of stable hash', () {
    final first = compose('continue', [
      activity('a', 'Task A'),
    ], profile: '<profile>synthetic</profile>');
    final second = compose('continue', [
      activity('b', 'Task B'),
    ], profile: '<profile>synthetic</profile>');
    expect(first.stableHash, second.stableHash);
    expect(first.dynamicHash, isNot(second.dynamicHash));
    expect(first.stableBlock, second.stableBlock);
  });

  test(
    'credentials code and sensitive clues are excluded; snippets are bounded',
    () {
      expect(
        MemoryContextComposer.safeSnippet('api_key = synthetic-not-real'),
        isNull,
      );
      expect(MemoryContextComposer.safeSnippet('```log\nsynthetic'), isNull);
      expect(MemoryContextComposer.safeSnippet('我的病历是测试资料'), isNull);
      expect(MemoryContextComposer.safeSnippet('x' * 500)!.length, 280);
      final result = compose(
        'continue',
        [activity('safe', 'Synthetic task')],
        clues: {
          'safe': ['password: mock-only', 'ordinary synthetic clue'],
        },
      );
      expect(result.dynamicBlock, isNot(contains('mock-only')));
      expect(result.dynamicBlock, contains('ordinary synthetic clue'));
    },
  );

  test(
    'dense knowledge leaves room for query facts without changing stable hash',
    () {
      final fact = MemoryEntry(
        id: 'relevant-fact',
        scope: MemoryScope.global,
        type: MemoryType.workflow,
        source: MemorySource.extracted,
        content: 'Flutter database migration needs a transactional checkpoint.',
        createdAt: now,
        updatedAt: now,
        metadata: const MemoryMetadata(
          evidenceKind: MemoryEvidenceKind.explicit,
        ),
      );
      MemoryContextResult render(String query) => MemoryContextComposer.compose(
        profileBlock: '<profile>Synthetic profile</profile>',
        knowledge: [
          for (var i = 0; i < 20; i++)
            KnowledgeClaim(
              id: 'claim-$i',
              section: 'preferences',
              text: 'Synthetic stable preference number $i with extra detail.',
              evidenceKind: MemoryEvidenceKind.explicit,
              sourceRevisions: {'source-$i': 1},
            ),
        ],
        memories: [fact],
        activities: [activity('other', 'Flutter database discussion')],
        userClues: const {},
        userMessage: query,
        conversationId: 'current',
        now: now,
        availableInputBudget: 300,
      );
      final relevant = render('Flutter database migration');
      final unrelated = render('Why is the sky blue?');
      expect(relevant.includedMemoryIds, contains(fact.id));
      expect(relevant.dynamicBlock, contains(fact.content));
      expect(relevant.dynamicBlock, startsWith('<relevant_memory>'));
      expect(unrelated.dynamicBlock, isEmpty);
      expect(relevant.stableHash, unrelated.stableHash);
      expect(relevant.stableBlock, unrelated.stableBlock);
      expect(relevant.estimatedTokens, lessThanOrEqualTo(300));
    },
  );

  test('active projects are request-local and retain source provenance', () {
    final active = KnowledgeClaim(
      id: 'project',
      section: KnowledgeClaim.activeContextSection,
      text: 'Synthetic Flutter migration project',
      evidenceKind: MemoryEvidenceKind.explicit,
      sourceRevisions: const {'source-project': 2},
    );
    MemoryContextResult render(String query) => MemoryContextComposer.compose(
      profileBlock: '',
      knowledge: [active],
      memories: const [],
      activities: const [],
      userClues: const {},
      userMessage: query,
      conversationId: 'current',
      now: now,
    );
    final relevant = render('Flutter migration');
    final unrelated = render('Explain the weather');
    expect(relevant.stableBlock, isEmpty);
    expect(relevant.stableHash, unrelated.stableHash);
    expect(relevant.dynamicBlock, contains('<active_context>'));
    expect(relevant.includedMemoryIds, ['source-project']);
    expect(unrelated.dynamicBlock, isEmpty);
    expect(render('continue').dynamicBlock, contains(active.text));
    expect(
      KnowledgeClaim.fromJson(active.toJson()).section,
      KnowledgeClaim.activeContextSection,
    );
  });

  test('profile and full-injection facts cannot bypass a small budget', () {
    final result = MemoryContextComposer.compose(
      profileBlock: '<user_profile>${'x' * 4000}</user_profile>',
      knowledge: const [],
      memories: [
        for (var i = 0; i < 30; i++)
          MemoryEntry(
            id: 'f$i',
            scope: MemoryScope.global,
            type: MemoryType.identity,
            content: 'Synthetic fact $i ${'x' * 200}',
            createdAt: now,
            updatedAt: now,
          ),
      ],
      activities: const [],
      userClues: const {},
      userMessage: '',
      conversationId: 'current',
      now: now,
      availableInputBudget: 120,
      maxItems: 1,
      fullInjectionTypes: const {MemoryType.identity},
    );
    expect(result.estimatedTokens, lessThanOrEqualTo(120));
    expect(result.stableBlock, isNot(contains('<user_profile>')));
    expect(result.includedMemoryIds.length, lessThan(30));
    expect(
      result.stableBlock.split('<user_memory ').length - 1,
      result.stableBlock.split('</user_memory>').length - 1,
    );
  });

  test('bounded whole blocks and no more than three recent conversations', () {
    final result = compose('continue', [
      for (var i = 0; i < 9; i++) activity('c$i', 'Task $i'),
    ]);
    expect(result.includedConversationIds.length, lessThanOrEqualTo(3));
    final tiny = compose('continue', [activity('a', 'A task')], budget: 1);
    expect(tiny.dynamicBlock, isEmpty);
    expect(tiny.estimatedTokens, lessThanOrEqualTo(1));
    expect(MemoryContextComposer.budgetFor(8192, 10000), 800);
    expect(MemoryContextComposer.budgetFor(16384, 10000), 1300);
  });
}
