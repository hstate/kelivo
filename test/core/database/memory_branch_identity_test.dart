import 'dart:io';

import 'package:Kelivo/core/database/app_database.dart';
import 'package:Kelivo/core/database/business_preferences.dart';
import 'package:Kelivo/core/database/business_repository.dart';
import 'package:Kelivo/core/database/chat_database_repository.dart';
import 'package:Kelivo/core/models/adaptive_memory.dart';
import 'package:Kelivo/core/models/chat_message.dart';
import 'package:Kelivo/core/models/conversation.dart';
import 'package:Kelivo/core/models/memory_entry.dart';
import 'package:Kelivo/core/models/memory_metadata.dart';
import 'package:Kelivo/core/services/memory/memory_repository.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('memory branch source identity', () {
    late Directory directory;
    late AppDatabase database;
    late ChatDatabaseRepository repository;
    late MemoryRepository memory;
    final now = DateTime.utc(2026, 12, 13);

    setUp(() async {
      directory = await Directory.systemTemp.createTemp(
        'kelivo_memory_branch_identity_',
      );
      database = AppDatabase.open(file: File('${directory.path}/chat.sqlite'));
      repository = ChatDatabaseRepository(database);
      await repository.ensureReady();
      final preferences = BusinessPreferences(BusinessRepository(database));
      await preferences.load();
      memory = MemoryRepository(preferences);
    });

    tearDown(() async {
      await database.close();
      if (await directory.exists()) {
        await directory.delete(recursive: true);
      }
    });

    Future<void> conversation(String id) => repository.putConversation(
      Conversation(id: id, title: 'Synthetic', assistantId: 'assistant'),
    );

    Future<void> message(
      String conversationId,
      String id,
      String role,
      int order,
    ) => repository.putMessage(
      ChatMessage(
        id: id,
        role: role,
        content: 'Synthetic message $id',
        conversationId: conversationId,
        timestamp: now,
      ),
      messageOrder: order,
    );

    Future<List<MemoryEvidence>> evidence(String conversationId, String id) =>
        repository.readMemoryEvidence(
          conversationId: conversationId,
          assistantId: 'assistant',
          scopeKey: 'global',
          messageIds: [id],
          observedAt: now,
        );

    /// Excludes one exact message through the real forget-policy path.
    Future<void> forget(String conversationId, String messageId) async {
      final source = (await evidence(conversationId, messageId)).single;
      await memory.writeAll([
        MemoryEntry(
          id: 'fact-$messageId',
          scope: MemoryScope.global,
          type: MemoryType.workflow,
          content: 'Synthetic fact',
          createdAt: now,
          updatedAt: now,
          metadata: MemoryMetadata(
            evidenceKind: MemoryEvidenceKind.explicit,
            evidence: [source],
          ),
        ),
      ]);
      await memory.deleteAndExcludeSources(['fact-$messageId']);
    }

    Future<String> seedSource() async {
      await conversation('source');
      await message('source', 'u1', 'user', 0);
      await message('source', 'a1', 'assistant', 1);
      return 'u1';
    }

    test('a duplicate copy records the identity of its source', () async {
      await seedSource();
      final duplicate = (await repository.duplicateConversation('source'))!;
      final copyId = duplicate.messageIds.first;

      final copy = (await evidence(duplicate.id, copyId)).single;
      expect(copy.messageId, copyId);
      expect(copy.originMessageId, 'u1');
      expect(copy.originConversationId, 'source');
      expect(copy.rootConversationId, 'source');

      final original = (await evidence('source', 'u1')).single;
      expect(original.originMessageId, isNull);
      expect(original.originConversationId, isNull);
      expect(original.rootConversationId, 'source');

      // Forgetting is by identity: naming the original covers its copies.
      final policy = MemoryForgetPolicy(
        id: 'policy',
        scopeKey: 'global',
        messageIds: const ['u1'],
        effectiveAt: now,
      );
      expect(policy.excludes(original), isTrue);
      expect(policy.excludes(copy), isTrue);
    });

    test('forgetting the original also forgets every branch copy', () async {
      await seedSource();
      final duplicate = (await repository.duplicateConversation('source'))!;
      final copyId = duplicate.messageIds.first;
      expect(await evidence(duplicate.id, copyId), hasLength(1));

      await forget('source', 'u1');

      expect(await evidence('source', 'u1'), isEmpty);
      expect(await evidence(duplicate.id, copyId), isEmpty);
      final window = await repository.readMemoryWriterWindow(
        conversationId: duplicate.id,
        assistantId: 'assistant',
        scopeKey: 'global',
        watermark: -1,
        minAssistantTurns: 0,
        now: now,
      );
      expect(window, isNotNull);
      expect(window!.messages, isEmpty);
    });

    test('forgetting a branch copy also forgets the original', () async {
      await seedSource();
      final duplicate = (await repository.duplicateConversation('source'))!;
      final copyId = duplicate.messageIds.first;

      await forget(duplicate.id, copyId);

      expect(await evidence(duplicate.id, copyId), isEmpty);
      expect(await evidence('source', 'u1'), isEmpty);
    });

    test(
      'copies of one message are not several independent sessions',
      () async {
        await seedSource();
        final first = (await repository.duplicateConversation('source'))!;
        final second = (await repository.duplicateConversation('source'))!;
        final copies = [
          (await evidence('source', 'u1')).single,
          (await evidence(first.id, first.messageIds.first)).single,
          (await evidence(second.id, second.messageIds.first)).single,
        ];
        expect(
          MemoryMetadata(
            evidenceKind: MemoryEvidenceKind.observed,
            evidence: copies,
          ).hasStableObservation,
          isFalse,
        );

        await conversation('other');
        await message('other', 'u2', 'user', 0);
        await conversation('another');
        await message('another', 'u3', 'user', 0);
        expect(
          MemoryMetadata(
            evidenceKind: MemoryEvidenceKind.observed,
            evidence: [
              ...copies,
              (await evidence('other', 'u2')).single,
              (await evidence('another', 'u3')).single,
            ],
          ).hasStableObservation,
          isTrue,
        );
      },
    );

    test('cloned messages keep the first root identity', () async {
      await seedSource();
      await conversation('clone');
      await message('clone', 'c1', 'user', 0);
      await repository.stampMemoryOrigins(
        targetConversationId: 'clone',
        messageIdMap: const {'u1': 'c1'},
      );
      final stamped = (await evidence('clone', 'c1')).single;
      expect(stamped.originMessageId, 'u1');
      expect(stamped.originConversationId, 'source');

      // A copy of a copy still resolves to the first source, not to the copy.
      await conversation('clone2');
      await message('clone2', 'c2', 'user', 0);
      await repository.stampMemoryOrigins(
        targetConversationId: 'clone2',
        messageIdMap: const {'c1': 'c2'},
      );
      final chained = (await evidence('clone2', 'c2')).single;
      expect(chained.originMessageId, 'u1');
      expect(chained.originConversationId, 'source');

      await forget('source', 'u1');
      expect(await evidence('clone', 'c1'), isEmpty);
      expect(await evidence('clone2', 'c2'), isEmpty);
    });
  });
}
