import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:Kelivo/core/database/business_settings_merger.dart';
import 'package:Kelivo/core/models/adaptive_memory.dart';
import 'package:Kelivo/core/models/memory_entry.dart';

void main() {
  final now = DateTime.utc(2026, 12, 13);
  String encode(Iterable<Map<String, dynamic>> rows) =>
      jsonEncode(rows.toList());
  List<Map<String, dynamic>> rows(Map<String, Object> data, String key) =>
      (jsonDecode(data[key]! as String) as List)
          .map((row) => (row as Map).cast<String, dynamic>())
          .toList();
  MemoryForgetPolicy policy(String message) => MemoryForgetPolicy(
    id: 'same-policy',
    scopeKey: 'global',
    messageIds: [message],
    effectiveAt: now,
  );

  test(
    'merging backup unions exclusions and does not import paid work, conclusions or undecided candidates',
    () {
      final job = MemoryJob(
        id: 'imported-work',
        type: MemoryJobType.rebuild,
        scopeKey: 'global',
        sourceRevision: 1,
        createdAt: now,
        updatedAt: now,
        userInitiated: true,
        state: MemoryJobState.pending,
      );
      final knowledge = UserKnowledgeSnapshot(
        scopeKey: 'global',
        revision: 1,
        sourceRevision: 1,
        generatedAt: now,
        claims: [],
      );
      final undecided = MemoryPendingFact(
        id: 'pending:c1:3:1',
        scopeKey: 'global',
        assistantId: 'a1',
        conversationId: 'c1',
        content: 'Synthetic undecided fact',
        type: MemoryType.identity,
        evidenceKind: MemoryEvidenceKind.explicit,
        evidence: [
          MemoryEvidence(
            conversationId: 'c1',
            messageId: 'u1',
            scopeKey: 'global',
            sourceRevision: 1,
            observedAt: now,
          ),
        ],
        sourceRevision: 3,
        attempts: 1,
        reason: 'uncertain',
        createdAt: now,
        lastAttemptAt: now,
      );
      final merged = BusinessSettingsMerger.merge(
        {
          'memory_forget_policy_v1': encode([policy('u1').toJson()]),
        },
        {
          'memory_forget_policy_v1': encode([policy('u2').toJson()]),
          'memory_jobs_v1': encode([job.toJson()]),
          'memory_knowledge_v1': encode([knowledge.toJson()]),
          'memory_pending_fact_v1': encode([undecided.toJson()]),
        },
      );
      final policies = rows(
        merged,
        'memory_forget_policy_v1',
      ).map(MemoryForgetPolicy.fromJson).toList();
      expect(policies.single.messageIds, ['u1', 'u2']);
      expect(rows(merged, 'memory_jobs_v1'), isEmpty);
      expect(rows(merged, 'memory_knowledge_v1'), isEmpty);
      expect(rows(merged, 'memory_pending_fact_v1'), isEmpty);
    },
  );

  test('colliding imported facts never retarget a local forget request', () {
    MemoryEntry fact(String text) => MemoryEntry(
      id: 'collision',
      scope: MemoryScope.global,
      type: MemoryType.identity,
      source: MemorySource.manual,
      content: text,
      createdAt: now,
      updatedAt: now,
    );
    MemoryForgetIntent intent(String id) => MemoryForgetIntent(
      id: id,
      scopeKey: 'global',
      assistantId: 'a',
      conversationId: 'c',
      content: 'Synthetic forget request',
      targetMemoryIds: ['collision'],
      evidence: [
        MemoryEvidence(
          conversationId: 'c',
          messageId: 'u',
          scopeKey: 'global',
          sourceRevision: 1,
          observedAt: now,
        ),
      ],
      createdAt: now,
    );
    final merged = BusinessSettingsMerger.merge(
      {
        'memory_entries_v1': encode([fact('Synthetic local fact').toPayload()]),
        'memory_forget_intent_v1': encode([intent('local-intent').toJson()]),
      },
      {
        'memory_entries_v1': encode([
          fact('Synthetic imported fact').toPayload(),
        ]),
        'memory_forget_intent_v1': encode([intent('imported-intent').toJson()]),
      },
    );
    final facts = rows(merged, 'memory_entries_v1');
    expect(facts, hasLength(2));
    expect(
      facts.singleWhere((row) => row['id'] == 'collision')['content'],
      'Synthetic local fact',
    );
    final intents = rows(merged, 'memory_forget_intent_v1');
    expect(intents, hasLength(1));
    expect(intents.single['id'], 'local-intent');
    expect(intents.single['targetMemoryIds'], ['collision']);
  });

  test(
    'old backup cannot resurrect excluded fact and its dependent snapshot or checkpoint',
    () {
      final source = MemoryEvidence(
        conversationId: 'c',
        messageId: 'u1',
        scopeKey: 'global',
        sourceRevision: 1,
        observedAt: now,
      );
      final fact = MemoryEntry(
        id: 'old',
        scope: MemoryScope.global,
        type: MemoryType.workflow,
        source: MemorySource.extracted,
        content: 'Synthetic forgotten content',
        createdAt: now,
        updatedAt: now,
        metadata: MemoryMetadata(
          evidenceKind: MemoryEvidenceKind.explicit,
          evidence: [source],
        ),
      );
      final manual = MemoryEntry(
        id: 'manual',
        scope: MemoryScope.global,
        type: MemoryType.workflow,
        source: MemorySource.manual,
        content: 'Synthetic manual profile',
        createdAt: now,
        updatedAt: now,
      );
      final knowledge = UserKnowledgeSnapshot(
        scopeKey: 'global',
        revision: 1,
        sourceRevision: 1,
        generatedAt: now,
        claims: [
          KnowledgeClaim(
            id: 'claim',
            section: 'preferences',
            text: fact.content,
            evidenceKind: MemoryEvidenceKind.explicit,
            sourceRevisions: {'old': 1},
          ),
        ],
      );
      final task = MemoryJob(
        id: 'task',
        type: MemoryJobType.rebuild,
        scopeKey: 'global',
        sourceRevision: 1,
        createdAt: now,
        updatedAt: now,
        runId: 'run',
        state: MemoryJobState.running,
        checkpoint: {
          'candidates': [fact.content],
        },
      );
      final activity = RecentActivity(
        conversationId: 'c',
        assistantId: 'a',
        scopeKey: 'global',
        topic: fact.content,
        sourceRevision: 1,
        updatedAt: now,
        latestUserMessageIds: ['u1'],
      );
      final merged = BusinessSettingsMerger.merge(
        {
          'memory_forget_policy_v1': encode([policy('u1').toJson()]),
          'memory_knowledge_v1': encode([knowledge.toJson()]),
          'memory_jobs_v1': encode([task.toJson()]),
          'memory_activity_v1': encode([activity.toJson()]),
          'memory_entries_v1': encode([manual.toPayload()]),
        },
        {
          'memory_entries_v1': encode([fact.toPayload()]),
        },
      );
      expect(
        rows(merged, 'memory_entries_v1').single['content'],
        manual.content,
      );
      expect(rows(merged, 'memory_knowledge_v1').single['claims'], isEmpty);
      expect(rows(merged, 'memory_jobs_v1').single['checkpoint'], isNull);
      expect(
        rows(merged, 'memory_jobs_v1').single['lastErrorCode'],
        'source_excluded',
      );
      expect(rows(merged, 'memory_activity_v1').single['excluded'], isTrue);
      expect(jsonEncode(merged), isNot(contains(fact.content)));
    },
  );

  test('imported exclusion discards orphaned local rebuild progress', () {
    final task = MemoryJob(
      id: 'orphaned-task',
      type: MemoryJobType.rebuild,
      scopeKey: 'global',
      sourceRevision: 2,
      createdAt: now,
      updatedAt: now,
      runId: 'old-run',
      state: MemoryJobState.retryWait,
      checkpoint: {
        'candidates': ['Synthetic already deleted private source'],
      },
    );
    final cleanTask = MemoryJob(
      id: 'clean-task',
      type: MemoryJobType.extract,
      scopeKey: 'global',
      sourceRevision: 3,
      createdAt: now,
      updatedAt: now,
    );
    final merged = BusinessSettingsMerger.merge(
      {
        'memory_jobs_v1': encode([task.toJson(), cleanTask.toJson()]),
      },
      {
        'memory_forget_policy_v1': encode([policy('deleted-source').toJson()]),
      },
    );
    final jobs = rows(
      merged,
      'memory_jobs_v1',
    ).map(MemoryJob.fromJson).toList();
    final blocked = jobs.singleWhere((job) => job.id == task.id);
    expect(blocked.state, MemoryJobState.blocked);
    expect(blocked.checkpoint, isNull);
    expect(blocked.runId, isNull);
    expect(blocked.lastErrorCode, 'source_excluded');
    expect(
      jobs.singleWhere((job) => job.id == cleanTask.id).state,
      MemoryJobState.pending,
    );
    expect(
      jsonEncode(merged),
      isNot(contains('already deleted private source')),
    );
  });

  test(
    'imported activity exclusion wins but imported generated activity text is not trusted',
    () {
      RecentActivity activity(String id, {bool excluded = false}) =>
          RecentActivity(
            conversationId: id,
            assistantId: 'a',
            scopeKey: 'global',
            topic: 'Synthetic derived $id',
            sourceRevision: 1,
            updatedAt: now,
            excluded: excluded,
          );
      final merged = BusinessSettingsMerger.merge(
        {
          'memory_activity_v1': encode([activity('one').toJson()]),
        },
        {
          'memory_activity_v1': encode([
            activity('one', excluded: true).toJson(),
            activity('two').toJson(),
          ]),
        },
      );
      final activities = rows(
        merged,
        'memory_activity_v1',
      ).map(RecentActivity.fromJson).toList();
      expect(activities, hasLength(1));
      expect(activities.single.excluded, isTrue);
      expect(activities.single.topic, isEmpty);
    },
  );
}
