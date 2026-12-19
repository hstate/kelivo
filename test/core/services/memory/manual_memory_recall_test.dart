import 'dart:async';
import 'dart:io';

import 'package:Kelivo/core/database/app_database.dart';
import 'package:Kelivo/core/database/business_data.dart';
import 'package:Kelivo/core/database/business_preferences.dart';
import 'package:Kelivo/core/database/business_repository.dart';
import 'package:Kelivo/core/database/chat_database_repository.dart';
import 'package:Kelivo/core/models/memory_entry.dart';
import 'package:Kelivo/core/services/memory/manual_memory_recall.dart';
import 'package:Kelivo/core/services/memory/memory_repository.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'reopens the real store, reads edits and removes deleted instructions',
    () async {
      final directory = await Directory.systemTemp.createTemp('kelivo-r1-');
      addTearDown(() => directory.delete(recursive: true));
      final file = File('${directory.path}/chat.sqlite');
      final first = await _open(file);
      late final String id;
      try {
        await first.preferences.setString(
          BusinessEntityKind.assistant.sourceKey,
          '[{"id":"a","name":"A"},{"id":"b","name":"B"}]',
        );
        id = (await _save(first.memories, 'synthetic-original')).id;
        await _save(
          first.memories,
          'synthetic-other-assistant',
          assistant: 'b',
        );
        await _save(
          first.memories,
          'synthetic-automatic',
          source: MemorySource.extracted,
        );
        await first.memories.create(
          scope: MemoryScope.global,
          type: MemoryType.instruction,
          content: 'synthetic-global',
          source: MemorySource.manual,
        );
        await first.memories.create(
          scope: MemoryScope.assistant,
          assistantId: 'a',
          type: MemoryType.identity,
          content: 'synthetic-identity',
          source: MemorySource.manual,
        );
      } finally {
        await first.db.close();
      }

      final reopened = await _open(file);
      addTearDown(reopened.db.close);
      final engine = ManualMemoryRecall(reopened.chat.readManualInstructions);
      Future<ManualRecallResult> recall() => engine.recall(
        assistantId: 'a',
        access: () => _access(),
        characterBudget: 300,
      );
      expect((await recall()).instructions, ['synthetic-original']);
      await reopened.memories.updateContent(id, 'synthetic-edited');
      expect((await recall()).instructions, ['synthetic-edited']);
      expect(await reopened.memories.hardDelete(id), isTrue);
      expect((await recall()).status, ManualRecallStatus.empty);
      final other = await engine.recall(
        assistantId: 'b',
        access: () => _access(assistant: 'b'),
        characterBudget: 300,
      );
      expect(other.instructions, ['synthetic-other-assistant']);
    },
  );

  test('denied access never queries storage', () async {
    var reads = 0;
    final engine = ManualMemoryRecall((_) async {
      reads++;
      return [];
    });
    for (final access in [
      _access(enabled: false),
      _access(temporary: true),
      _access(assistant: 'b'),
    ]) {
      final result = await engine.recall(
        assistantId: 'a',
        access: () => access,
        characterBudget: 300,
      );
      expect(result.status, ManualRecallStatus.denied);
      expect(result.instructions, isEmpty);
    }
    expect(reads, 0);
  });

  test(
    'a changed permission generation rejects an already-started read',
    () async {
      final read = Completer<List<MemoryEntry>>();
      var generation = 0;
      final engine = ManualMemoryRecall((_) => read.future);
      final pending = engine.recall(
        assistantId: 'a',
        access: () => _access(generation: generation),
        characterBudget: 300,
      );
      generation++;
      read.complete([_entry('synthetic-stale')]);
      final result = await pending;
      expect(result.status, ManualRecallStatus.denied);
      expect(result.instructions, isEmpty);
    },
  );

  test(
    'groups no partial instruction into a budget and leaks no errors',
    () async {
      final engine = ManualMemoryRecall(
        (_) async => [
          _entry('synthetic-long-instruction'),
          _entry('short'),
          _entry('too long'),
        ],
      );
      final result = await engine.recall(
        assistantId: 'a',
        access: () => _access(),
        characterBudget: 5,
      );
      expect(result.instructions, ['short']);
      final failed = await ManualMemoryRecall(
        (_) async {
          throw StateError('synthetic-storage-error-do-not-return');
        },
      ).recall(assistantId: 'a', access: () => _access(), characterBudget: 300);
      expect(failed.status, ManualRecallStatus.unavailable);
      expect(failed.instructions, isEmpty);
    },
  );
}

ManualRecallAccess _access({
  String assistant = 'a',
  bool enabled = true,
  bool temporary = false,
  int generation = 0,
}) => (
  assistantId: assistant,
  enabled: enabled,
  temporary: temporary,
  generation: generation,
);

MemoryEntry _entry(String text) => MemoryEntry(
  id: text,
  scope: MemoryScope.assistant,
  assistantId: 'a',
  type: MemoryType.instruction,
  content: text,
  createdAt: DateTime.utc(2026),
  updatedAt: DateTime.utc(2026),
);

Future<MemoryEntry> _save(
  MemoryRepository repository,
  String text, {
  String assistant = 'a',
  MemorySource source = MemorySource.manual,
}) => repository.create(
  scope: MemoryScope.assistant,
  assistantId: assistant,
  type: MemoryType.instruction,
  content: text,
  source: source,
);

Future<
  ({
    AppDatabase db,
    BusinessPreferences preferences,
    ChatDatabaseRepository chat,
    MemoryRepository memories,
  })
>
_open(File file) async {
  final db = AppDatabase(
    NativeDatabase(file, setup: AppDatabase.installSearchFunctions),
  );
  try {
    final preferences = BusinessPreferences(BusinessRepository(db));
    final chat = ChatDatabaseRepository(db);
    await chat.ensureReady();
    await preferences.load();
    return (
      db: db,
      preferences: preferences,
      chat: chat,
      memories: MemoryRepository(preferences),
    );
  } catch (_) {
    await db.close();
    rethrow;
  }
}
