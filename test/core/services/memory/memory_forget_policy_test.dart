import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:Kelivo/core/models/adaptive_memory.dart';
import 'package:Kelivo/core/models/chat_message.dart';
import 'package:Kelivo/core/models/conversation.dart';
import 'package:Kelivo/core/models/memory_entry.dart';
import 'package:Kelivo/core/database/business_data.dart';
import 'package:Kelivo/core/database/chat_database_repository.dart';
import 'package:Kelivo/core/services/memory/memory_repository.dart';
import 'package:Kelivo/core/services/memory/memory_trace.dart';

import '../../../support/business_test_harness.dart';

void main() {
  final now = DateTime.utc(2026, 12, 12);
  test(
    'source exclusion persists identifiers only and blocks old evidence',
    () async {
      final harness = await createBusinessTestHarness();
      final chat = ChatDatabaseRepository(harness.database);
      final repository = MemoryRepository(harness.preferences);
      await chat.putConversation(
        Conversation(id: 'c', title: 'Synthetic', assistantId: 'a'),
      );
      await chat.putMessage(
        ChatMessage(
          id: 'u',
          conversationId: 'c',
          role: 'user',
          content: 'Synthetic private preference',
          timestamp: now,
        ),
        messageOrder: 0,
      );
      final evidence = await chat.readMemoryEvidence(
        conversationId: 'c',
        assistantId: 'a',
        scopeKey: 'global',
        messageIds: ['u'],
        observedAt: now,
      );
      await repository.writeAll([
        for (final id in ['m', 'same-source'])
          MemoryEntry(
            id: id,
            scope: MemoryScope.global,
            type: MemoryType.workflow,
            content: 'Synthetic private preference',
            source: MemorySource.extracted,
            createdAt: now,
            updatedAt: now,
            metadata: MemoryMetadata(
              evidenceKind: MemoryEvidenceKind.explicit,
              evidence: evidence,
            ),
          ),
      ]);
      await repository.adaptive.claimJob(
        MemoryJob(
          id: 'cross-chat-rebuild',
          type: MemoryJobType.rebuild,
          scopeKey: 'global',
          sourceRevision: 1,
          conversationId: 'another-conversation',
          createdAt: now,
          updatedAt: now,
          state: MemoryJobState.running,
          runId: 'cross-chat-run',
          checkpoint: {
            'candidates': ['Synthetic private preference'],
          },
        ),
      );
      final revision = repository.privacyRevision.value;
      expect(await repository.deleteAndExcludeSources(['m']), 1);
      expect(await repository.readAll(), isEmpty);
      final cancelled = (await repository.adaptive.readJobs()).single;
      expect(cancelled.state, MemoryJobState.blocked);
      expect(cancelled.checkpoint, isNull);
      expect(repository.privacyRevision.value, greaterThan(revision));
      expect(
        MemoryRepository(harness.preferences).privacyRevision,
        same(repository.privacyRevision),
      );
      final raw = harness.preferences.getString(
        BusinessEntityKind.memoryForgetPolicy.sourceKey,
      )!;
      expect(raw, contains('"u"'));
      expect(raw, isNot(contains('Synthetic private preference')));
      expect((jsonDecode(raw) as List), hasLength(1));
      expect(await chat.getConversation('c'), isNotNull);
      expect(
        await chat.validateMemoryEvidence(evidence: evidence, assistantId: 'a'),
        isFalse,
      );
      await chat.putMessage(
        ChatMessage(
          id: 'a-forgotten',
          conversationId: 'c',
          role: 'assistant',
          content: 'Synthetic private preference echoed',
          timestamp: now,
        ),
        messageOrder: 1,
      );
      final skipped = await chat.readMemoryWriterWindow(
        conversationId: 'c',
        assistantId: 'a',
        scopeKey: 'global',
        watermark: -1,
        minAssistantTurns: 0,
        now: now,
      );
      expect(skipped, isNotNull);
      expect(skipped!.messages, isEmpty);
      expect(skipped.endOrder, 1);
      await chat.putMessage(
        ChatMessage(
          id: 'new-explicit',
          conversationId: 'c',
          role: 'user',
          content: 'A new explicit synthetic statement',
          timestamp: now,
        ),
        messageOrder: 2,
      );
      final nextWindow = await chat.readMemoryWriterWindow(
        conversationId: 'c',
        assistantId: 'a',
        scopeKey: 'global',
        watermark: skipped.endOrder,
        minAssistantTurns: 0,
        now: now,
      );
      expect(nextWindow!.messages.map((message) => message.id), [
        'new-explicit',
      ]);
      expect(nextWindow.endOrder, 2);
      expect(
        await chat.readMemoryEvidence(
          conversationId: 'c',
          assistantId: 'a',
          scopeKey: 'global',
          messageIds: ['new-explicit'],
          observedAt: now,
        ),
        hasLength(1),
      );
    },
  );

  test('plain delete does not implicitly exclude historical sources', () async {
    final harness = await createBusinessTestHarness();
    final repository = MemoryRepository(harness.preferences);
    await repository.writeAll([
      MemoryEntry(
        id: 'm',
        scope: MemoryScope.global,
        type: MemoryType.workflow,
        content: 'Synthetic',
        createdAt: now,
        updatedAt: now,
      ),
    ]);
    final oldRun = MemoryJob(
      id: 'plain-delete-rebuild',
      type: MemoryJobType.rebuild,
      scopeKey: 'global',
      sourceRevision: 1,
      createdAt: now,
      updatedAt: now,
      state: MemoryJobState.running,
      runId: 'plain-delete-old',
      checkpoint: {
        'inputRevisions': {'m': 1},
        'candidates': ['Synthetic'],
      },
    );
    await repository.adaptive.claimJob(oldRun);
    expect(await repository.hardDelete('m'), isTrue);
    expect(await repository.adaptive.readForgetPolicies(), isEmpty);
    final invalidated = (await repository.adaptive.readJobs()).single;
    expect(invalidated.checkpoint, isNull);
    expect(invalidated.runId, isNull);
    expect(invalidated.state, MemoryJobState.pending);
    expect(await repository.adaptive.putJob(oldRun), isFalse);
  });

  test(
    'late manual rebuild cannot restore excluded or cleared checkpoints',
    () async {
      final harness = await createBusinessTestHarness();
      final repository = MemoryRepository(harness.preferences);
      final tasks = repository.adaptive;
      final old = MemoryJob(
        id: 'consolidate:global',
        type: MemoryJobType.rebuild,
        scopeKey: 'global',
        sourceRevision: 1,
        createdAt: now,
        updatedAt: now,
        state: MemoryJobState.running,
        userInitiated: true,
        runId: 'old-run',
        checkpoint: {
          'candidates': ['Synthetic excluded candidate'],
        },
      );
      expect(await tasks.claimJob(old), isTrue);
      expect(
        await tasks.putJob(
          old.transition(
            MemoryJobState.blocked,
            now,
            errorCode: 'source_excluded',
          ),
        ),
        isTrue,
      );
      expect(await tasks.putJob(old), isFalse);
      expect((await tasks.readJobs()).single.checkpoint, isNull);
      final newer = old
          .withCheckpoint({}, now)
          .transition(
            MemoryJobState.running,
            now.add(const Duration(seconds: 1)),
            runId: 'new-run',
          );
      expect(await tasks.claimJob(newer), isTrue);
      expect(await tasks.putJob(old.failed(now, 'late_failure')), isFalse);
      expect((await tasks.readJobs()).single.runId, 'new-run');
      expect(await tasks.putJob(newer, canCommit: () => false), isFalse);
      await harness.preferences.setString(
        BusinessEntityKind.memoryJob.sourceKey,
        '[]',
      );
      expect(await tasks.putJob(newer), isFalse);
      expect(await tasks.readJobs(), isEmpty);
      expect(await tasks.claimJob(newer, canCommit: () => false), isFalse);
      expect(await tasks.readJobs(), isEmpty);
    },
  );

  test(
    'clearing adaptive memory keeps manual profile and source exclusions',
    () async {
      final harness = await createBusinessTestHarness();
      final repository = MemoryRepository(harness.preferences);
      await repository.putProfileField(
        'preferred_name',
        'Synthetic name',
        MemorySource.manual,
      );
      await repository.putProfileField(
        'occupation',
        'Synthetic occupation',
        MemorySource.distilled,
      );
      final policies = jsonEncode([
        MemoryForgetPolicy(
          id: 'exclude',
          scopeKey: 'global',
          messageIds: ['synthetic-message'],
          effectiveAt: now,
        ).toJson(),
      ]);
      await harness.preferences.setString(
        BusinessEntityKind.memoryForgetPolicy.sourceKey,
        policies,
      );
      final pending = MemoryJob(
        id: 'pending',
        type: MemoryJobType.extract,
        scopeKey: 'global',
        sourceRevision: 0,
        createdAt: now,
        updatedAt: now,
      );
      await repository.adaptive.putJob(pending);
      await repository.create(
        scope: MemoryScope.global,
        type: MemoryType.workflow,
        content: 'Synthetic fact',
        source: MemorySource.manual,
      );
      final revision = repository.privacyRevision.value;
      await repository.clearAdaptiveMemory();
      expect(await repository.readAll(), isEmpty);
      expect(await repository.adaptive.readKnowledge(), isEmpty);
      expect(await repository.adaptive.readActivities(), isEmpty);
      expect(await repository.adaptive.readJobs(), isEmpty);
      expect(repository.privacyRevision.value, greaterThan(revision));
      expect(await repository.adaptive.readForgetPolicies(), hasLength(1));
      expect(
        await repository.adaptive.claimJob(
          pending.transition(MemoryJobState.running, now, runId: 'late'),
          requireExisting: true,
        ),
        isFalse,
      );
      final retained = await ChatDatabaseRepository(
        harness.database,
      ).readProfileFields();
      expect(retained, hasLength(1));
      expect(retained.single.key, 'preferred_name');
      expect(
        jsonEncode([for (final field in retained) field.toPayload()]),
        isNot(contains('Synthetic occupation')),
      );
      await repository.clearAdaptiveMemory(includeManualProfile: true);
      expect(
        await ChatDatabaseRepository(harness.database).readProfileFields(),
        isEmpty,
      );
    },
  );

  test(
    'manual correction becomes confirmed and no longer depends on old chat evidence',
    () async {
      final harness = await createBusinessTestHarness();
      final repository = MemoryRepository(harness.preferences);
      await repository.writeAll([
        MemoryEntry(
          id: 'correct-me',
          scope: MemoryScope.global,
          type: MemoryType.workflow,
          content: 'Synthetic old',
          source: MemorySource.extracted,
          createdAt: now,
          updatedAt: now,
          metadata: MemoryMetadata(
            evidenceKind: MemoryEvidenceKind.observed,
            evidence: [
              MemoryEvidence(
                conversationId: 'old-chat',
                messageId: 'old-message',
                scopeKey: 'global',
                sourceRevision: 1,
                observedAt: now,
              ),
            ],
          ),
        ),
      ]);
      final revision = repository.privacyRevision.value;
      final corrected = await repository.updateContent(
        'correct-me',
        'Synthetic correction',
      );
      expect(corrected!.source, MemorySource.manual);
      expect(corrected.metadata.userConfirmed, isTrue);
      expect(corrected.metadata.evidenceKind, MemoryEvidenceKind.manual);
      expect(corrected.metadata.evidence, isEmpty);
      expect(repository.privacyRevision.value, greaterThan(revision));
      await repository.removeConversationSources({'old-chat'});
      expect(
        (await repository.readAll()).single.content,
        'Synthetic correction',
      );
    },
  );

  test(
    'clearing trace invalidates an in-flight handle even with an empty buffer',
    () {
      final recorder = MemoryTraceRecorder(true);
      final handle = recorder.begin(
        trigger: MemoryTraceTrigger.manual,
        scope: MemoryTraceScope.global,
      )!;
      recorder.clear();
      handle.commit(advanced: true);
      expect(recorder.length, 0);
      recorder.dispose();
    },
  );
}
