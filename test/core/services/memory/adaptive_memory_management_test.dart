import 'package:flutter_test/flutter_test.dart';
import 'package:Kelivo/core/database/chat_database_repository.dart';
import 'package:Kelivo/core/models/adaptive_memory.dart';
import 'package:Kelivo/core/models/chat_message.dart';
import 'package:Kelivo/core/models/conversation.dart';
import 'package:Kelivo/core/services/memory/memory_repository.dart';

import '../../../support/business_test_harness.dart';

void main() {
  final now = DateTime.utc(2026, 12, 13);

  test(
    'activity management can read more than five valid rows and exclude only selected references',
    () async {
      final harness = await createBusinessTestHarness();
      final memory = MemoryRepository(harness.preferences);
      final chat = ChatDatabaseRepository(harness.database);
      for (var i = 0; i < 6; i++) {
        await chat.putConversation(
          Conversation(
            id: 'c$i',
            assistantId: 'a',
            title: 'Synthetic topic $i',
            updatedAt: now,
          ),
        );
        await chat.putMessage(
          ChatMessage(
            id: 'u$i',
            conversationId: 'c$i',
            role: 'user',
            content: 'Synthetic task $i',
            timestamp: now,
          ),
          messageOrder: 0,
        );
        await memory.adaptive.putActivity(
          RecentActivity(
            conversationId: 'c$i',
            assistantId: 'a',
            scopeKey: 'global',
            topic: 'Synthetic topic $i',
            updatedAt: now,
            sourceRevision: 1,
          ),
        );
      }
      Future<List<RecentActivity>> read({int? limit = 5}) =>
          chat.readAccessibleActivities(
            assistantId: 'a',
            conversationId: '',
            allowSummaries: false,
            now: now,
            limit: limit,
          );
      expect(await read(), hasLength(5));
      expect(await read(limit: null), hasLength(6));
      final epoch = memory.privacyRevision.value;
      await memory.excludeRecentActivities(['c0', 'c1']);
      expect(memory.privacyRevision.value, greaterThan(epoch));
      expect(await read(limit: null), hasLength(4));
      final removed = (await memory.adaptive.readActivities())
          .where((row) => row.excluded)
          .toList();
      expect(removed, hasLength(2));
      for (final row in removed) {
        expect(row.topic, isEmpty);
        expect(row.currentTask, isNull);
        expect(row.sourceEvidence, isEmpty);
        expect(await chat.getConversation(row.conversationId), isNotNull);
        await memory.adaptive.putActivity(
          RecentActivity(
            conversationId: row.conversationId,
            assistantId: 'a',
            scopeKey: 'global',
            topic: 'Must not return',
            updatedAt: now,
            sourceRevision: 100,
          ),
        );
      }
      expect(await read(limit: null), hasLength(4));
      await memory.excludeRecentActivities(
        (await read(limit: null)).map((row) => row.conversationId),
      );
      expect(await read(limit: null), isEmpty);
      expect(await chat.getAllConversationSummaries(), hasLength(6));
    },
  );

  test(
    'cancelled execution drops checkpoint, rejects late callbacks and leaves another scope running',
    () async {
      final harness = await createBusinessTestHarness();
      final store = MemoryRepository(harness.preferences).adaptive;
      MemoryJob running(String id, String scope) => MemoryJob(
        id: id,
        type: MemoryJobType.rebuild,
        scopeKey: scope,
        sourceRevision: 1,
        createdAt: now,
        updatedAt: now,
        state: MemoryJobState.running,
        runId: 'run-$id',
        checkpoint: {'phase': 'extract', 'cursor': 2},
      );
      final first = running('one', 'global');
      final second = running('two', 'assistant:a');
      expect(await store.claimJob(first), isTrue);
      expect(await store.claimJob(second), isTrue);
      expect(await store.cancelJob(first, now), isTrue);
      expect(
        await store.putJob(first.transition(MemoryJobState.completed, now)),
        isFalse,
      );
      final rows = await store.readJobs();
      final cancelled = rows.singleWhere((row) => row.id == 'one');
      expect(cancelled.state, MemoryJobState.blocked);
      expect(cancelled.lastErrorCode, 'user_cancelled');
      expect(cancelled.checkpoint, isNull);
      expect(
        rows.singleWhere((row) => row.id == 'two').state,
        MemoryJobState.running,
      );
      final next = MemoryJob(
        id: first.id,
        type: first.type,
        scopeKey: first.scopeKey,
        sourceRevision: 2,
        createdAt: now,
        updatedAt: now,
        state: MemoryJobState.running,
        runId: 'new-run',
        userInitiated: true,
      );
      expect(await store.claimJob(next), isTrue);
      expect(await store.cancelJob(first, now), isFalse);
      expect(
        (await store.readJobs()).singleWhere((row) => row.id == first.id).runId,
        'new-run',
      );
    },
  );
}
