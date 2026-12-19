import 'dart:convert';

import 'package:Kelivo/core/database/app_database.dart';
import 'package:Kelivo/core/database/memory_writer_sqlite_store.dart';
import 'package:Kelivo/core/models/memory_entry.dart';
import 'package:Kelivo/core/models/user_profile_field.dart';
import 'package:Kelivo/core/services/memory/memory_defaults_format.dart';
import 'package:Kelivo/core/services/memory/memory_engine.dart';
import 'package:Kelivo/core/services/memory/memory_engine_models.dart';
import 'package:Kelivo/core/services/memory/memory_engine_policy.dart';
import 'package:Kelivo/core/services/memory/memory_writer_worker.dart';

const _rule = '以后默认用中文，除非我要求其他语言';

void verify(bool condition, String name) {
  if (!condition) throw StateError('failed: $name');
}

final class FakeManualPort implements MemoryManualPort {
  final List<MemoryEntry> entries = [];
  final List<UserProfileField> profile = [];
  DateTime clock = DateTime.utc(2026, 12, 19);
  int _next = 0;

  @override
  Future<List<MemoryEntry>> readMemories() async => List.of(entries);

  @override
  Future<MemoryEntry> createManual({
    required MemoryScope scope,
    String? assistantId,
    required MemoryType type,
    required String content,
    required MemorySource source,
  }) async {
    clock = clock.add(const Duration(microseconds: 1));
    final entry = MemoryEntry(
      id: 'manual-${_next++}',
      scope: scope,
      assistantId: assistantId,
      type: type,
      content: content,
      source: source,
      createdAt: clock,
      updatedAt: clock,
    );
    entries.add(entry);
    return entry;
  }

  @override
  Future<ManualReplaceResult> replaceManual({
    required String id,
    required String content,
    required int expectedRevision,
  }) async {
    final index = entries.indexWhere((entry) => entry.id == id);
    if (index < 0) {
      return const ManualReplaceResult(ManualReplaceStatus.notFound);
    }
    if (entries[index].updatedAt.microsecondsSinceEpoch != expectedRevision) {
      return const ManualReplaceResult(ManualReplaceStatus.conflict);
    }
    clock = clock.add(const Duration(microseconds: 1));
    final updated = entries[index].copyWith(content: content, updatedAt: clock);
    entries[index] = updated;
    return ManualReplaceResult(
      ManualReplaceStatus.applied,
      entry: updated,
      revision: clock.microsecondsSinceEpoch,
    );
  }

  @override
  Future<bool> removeManual({
    required String id,
    required int expectedRevision,
  }) async {
    final index = entries.indexWhere((entry) => entry.id == id);
    if (index < 0 ||
        entries[index].updatedAt.microsecondsSinceEpoch != expectedRevision) {
      return false;
    }
    entries.removeAt(index);
    return true;
  }

  @override
  Future<List<UserProfileField>> readProfileFields() async => List.of(profile);

  @override
  Future<void> writeProfileField({
    required String key,
    required String value,
    required MemorySource source,
    required bool Function() canWrite,
  }) async {
    if (!canWrite()) throw StateError('revoked');
    final next = UserProfileField(
      key: key,
      value: value,
      source: source,
      updatedAt: clock.add(const Duration(microseconds: 1)),
    );
    if (!canWrite()) throw StateError('revoked');
    profile.removeWhere((field) => field.key == key);
    profile.add(next);
  }

  @override
  Future<bool> removeProfileField(String key) async {
    final before = profile.length;
    profile.removeWhere((field) => field.key == key);
    return profile.length != before;
  }
}

MemoryEnginePermissions _permissions({
  bool memory = true,
  bool auto = true,
  bool profile = true,
  bool history = true,
  bool summary = true,
  bool global = true,
  bool globalWrite = true,
  bool temporary = false,
}) => MemoryEnginePermissions(
  assistantId: 'A',
  memoryEnabled: memory,
  autoLearnEnabled: auto,
  profileEnabled: profile,
  historyEnabled: history,
  summaryEnabled: summary,
  globalReadEnabled: global,
  globalWriteEnabled: globalWrite,
  temporary: temporary,
);

Future<void> addConversation(
  AppDatabase db,
  String stream, {
  String owner = 'A',
}) => db.customStatement(
  'INSERT INTO conversation_rows(id,title,created_at,updated_at,assistant_id) VALUES(?,?,?,?,?)',
  [stream, 'synthetic', 1, 1, owner],
);

Future<void> addTurn(
  AppDatabase db,
  String stream,
  int position,
  String text, {
  String owner = 'A',
  String? userExtras,
  String? answerId,
}) async {
  final user = '$stream-u$position';
  final answer = answerId ?? '$stream-a$position';
  await db.customStatement(
    'INSERT INTO message_rows(id,conversation_id,role,timestamp,message_order,is_streaming,extras_json) VALUES(?,?,?,?,?,?,?)',
    [user, stream, 'user', 1, position, 0, userExtras ?? '{}'],
  );
  await db.customStatement(
    'INSERT INTO message_rows(id,conversation_id,role,timestamp,message_order,is_streaming) VALUES(?,?,?,?,?,?)',
    [answer, stream, 'assistant', 1, position + 2, 0],
  );
  await db.customStatement(
    "INSERT INTO message_part_rows(conversation_id,revision_id,ordinal,kind,payload,created_at,updated_at) VALUES(?,?,0,'text',?,1,1)",
    [stream, user, text],
  );
  await db.customStatement(
    "INSERT INTO message_part_rows(conversation_id,revision_id,ordinal,kind,payload,created_at,updated_at) VALUES(?,?,0,'text',?,1,1)",
    [stream, answer, 'Synthetic reply'],
  );
}

Future<void> addCopyMessage(
  AppDatabase db,
  String stream,
  String id,
  String text, {
  required String rootStream,
  required String rootMessage,
}) async {
  await db.customStatement(
    'INSERT INTO message_rows(id,conversation_id,role,timestamp,message_order,is_streaming,extras_json) VALUES(?,?,?,?,?,?,?)',
    [
      id,
      stream,
      'user',
      1,
      0,
      0,
      jsonEncode({
        'memoryOrigin': {
          'messageId': rootMessage,
          'conversationId': rootStream,
        },
      }),
    ],
  );
  await db.customStatement(
    "INSERT INTO message_part_rows(conversation_id,revision_id,ordinal,kind,payload,created_at,updated_at) VALUES(?,?,0,'text',?,1,1)",
    [stream, id, text],
  );
}

Future<WriterTaskOutcome?> extract(
  MemoryWriterSqliteStore store,
  DateTime clock,
  String stream,
  String answerId,
  String text, {
  String owner = 'A',
  String kind = 'instruction',
  int generation = 0,
  bool emit = true,
}) async {
  await store.observeCompleted(
    stream: stream,
    assistant: owner,
    assistantMessage: answerId,
    generation: generation,
    stillAllowed: () => true,
  );
  var calls = 0;
  final worker = MemoryWriterWorker(
    tasks: store,
    permission: (_) => (modelKey: 'fake', generation: generation),
    canStart: () async => true,
    generate: (_, __, ___) async {
      calls++;
      return jsonEncode({
        'v': 1,
        'items': emit
            ? [
                {
                  'kind': kind,
                  'text': text,
                  'sources': ['u1'],
                  'until': null,
                },
              ]
            : [],
        'activity': null,
      });
    },
    permitsText: isR2WriterSafeText,
    now: () => clock,
  );
  final outcome = await worker.step();
  if (emit) verify(calls == 1, 'writer called once for $stream');
  return outcome;
}

Future<List<String>> rawMetaValues(AppDatabase db) async {
  final rows = await db
      .customSelect('SELECT value FROM chat_storage_meta_rows ORDER BY key')
      .get();
  return [for (final row in rows) row.read<String>('value')];
}

Future<void> removeTaskForTest(AppDatabase db, String stream) async {
  final rows = await db
      .customSelect(
        "SELECT key,value FROM chat_storage_meta_rows WHERE key GLOB 'memory.writer.v1.task.*'",
      )
      .get();
  for (final row in rows) {
    final value = jsonDecode(row.read<String>('value'));
    if (value is Map && value['stream'] == stream) {
      await db.customStatement(
        'DELETE FROM chat_storage_meta_rows WHERE key=?',
        [row.read<String>('key')],
      );
    }
  }
}

Future<String?> taskState(AppDatabase db, String stream) async {
  final rows = await db
      .customSelect(
        "SELECT value FROM chat_storage_meta_rows WHERE key GLOB 'memory.writer.v1.task.*'",
      )
      .get();
  for (final row in rows) {
    final value = jsonDecode(row.read<String>('value'));
    if (value is Map && value['stream'] == stream) {
      return value['state'] as String?;
    }
  }
  return null;
}

Future<void> memoryEngineR3Scenarios(
  Future<AppDatabase> Function() open,
) async {
  var db = await open();
  var store = MemoryWriterSqliteStore(db);
  var clock = DateTime.utc(2026, 12, 19, 0, 5);
  final manual = FakeManualPort();
  var historyCalls = 0;
  var permissions = _permissions();
  MemoryEngine engine() => MemoryEngine(
    store: store,
    manual: manual,
    now: () => clock,
    permissionsFor: (assistantId, stream) {
      if (assistantId != 'A') {
        return const MemoryEnginePermissions(assistantId: 'B');
      }
      return stream == 'temp' ? _permissions(temporary: true) : permissions;
    },
    searchHistory:
        ({
          required query,
          required limit,
          conversationId,
          String? currentConversationId,
          required assistantId,
        }) async {
          historyCalls++;
          return jsonEncode({
            'query': query,
            'results': [
              {'conversationId': 'a', 'role': 'user', 'snippet': 'allowed'},
            ],
          });
        },
  );

  try {
    // Pure budget and unknown-source parsing checks.
    final hugeRule = '长规则' * 1200;
    final bounded = MemoryEngine.formatDefaultsSuffixWithinTokenBudget([
      hugeRule,
      '短规则',
    ], 300);
    verify(
      bounded.contains('短规则') && !bounded.contains(hugeRule),
      'isolated defaults stay within whole-rule token budget',
    );
    verify(
      isolatedMemoryTokenBudget(
            contextWindow: 8192,
            maxTokens: 1024,
            maxOutput: null,
            inputTokens: 3000,
            mediaTokens: 500,
          ) ==
          3412,
      'isolated budget reserves window, input, media and output',
    );
    verify(
      isolatedMemoryTokenBudget(
            contextWindow: null,
            maxTokens: null,
            maxOutput: null,
            inputTokens: 9000,
            mediaTokens: 0,
          ) ==
          0,
      'unknown window falls back to 8192 and fits nothing when full',
    );
    final unknownSource = MemoryEntry.fromPayload({
      'id': 'legacy-without-source',
      'scope': 'assistant',
      'assistantId': 'A',
      'type': 'instruction',
      'status': 'active',
      'content': '缺失来源的旧规则',
      'relatedIds': const <String>[],
      'createdAt': 1,
      'updatedAt': 1,
    });
    verify(
      !unknownSource.sourceKnown &&
          !unknownSource.toPayload().containsKey('source'),
      'missing source stays unknown and is not rewritten as manual',
    );
    manual.entries.add(unknownSource);
    verify(
      !(await engine().recall(
        assistantId: 'A',
        stream: 'a',
        purpose: MemoryEnginePurpose.preview,
      )).instructions.contains('缺失来源的旧规则'),
      'unknown source is not trusted as manual evidence',
    );
    manual.entries.remove(unknownSource);

    // R3 positive auto+manual recall path and policy switches.
    await addConversation(db, 'a');
    await addTurn(db, 'a', 0, _rule);
    verify(
      await extract(store, clock, 'a', 'a-a0', _rule) == WriterTaskOutcome.done,
      'R2 fact committed',
    );
    final manualRule = await manual.createManual(
      scope: MemoryScope.assistant,
      assistantId: 'A',
      type: MemoryType.instruction,
      content: '手动保存的规则：回答先给结论',
      source: MemorySource.manual,
    );
    final recalled = await engine().recall(
      assistantId: 'A',
      stream: 'a',
      purpose: MemoryEnginePurpose.preview,
    );
    verify(
      recalled.instructions.contains(_rule),
      'auto instruction read through engine',
    );
    verify(
      recalled.instructions.contains(manualRule.content),
      'manual instruction read through engine',
    );
    final suffix = MemoryEngine.formatDefaultsSuffix(recalled.instructions);
    verify(
      suffix == MemoryEngine.formatDefaultsSuffix([...recalled.instructions]),
      'deterministic preview/send suffix',
    );
    permissions = _permissions(memory: false);
    verify(
      (await engine().recall(
        assistantId: 'A',
        stream: 'a',
        purpose: MemoryEnginePurpose.preview,
      )).instructions.isEmpty,
      'memory disabled hides both manual and auto',
    );
    permissions = _permissions();
    await addConversation(db, 'temp');
    verify(
      (await engine().recall(
        assistantId: 'A',
        stream: 'temp',
        purpose: MemoryEnginePurpose.preview,
      )).instructions.isEmpty,
      'temporary has no persistent recall',
    );
    verify(
      (await engine().handleTool(
        name: 'memory_read',
        args: const {},
        assistantId: 'A',
        conversationId: 'temp',
      ))!.contains('temporary_conversation'),
      'temporary tool read denied',
    );
    permissions = _permissions(history: false);
    verify(
      (await engine().handleTool(
            name: 'chat_search',
            args: {'query': 'synthetic'},
            assistantId: 'A',
            conversationId: 'a',
          ))!.contains('history_search_denied') &&
          historyCalls == 0,
      'history disabled denies before reading',
    );
    permissions = _permissions(profile: false);
    verify(
      (await engine().handleTool(
        name: 'memory_search_profile',
        args: const {},
        assistantId: 'A',
        conversationId: 'a',
      ))!.contains('profile_disabled'),
      'profile read disabled',
    );
    verify(
      (await engine().handleTool(
            name: 'update_user_profile',
            args: {'key': 'location', 'value': 'Synthetic City'},
            assistantId: 'A',
            conversationId: 'a',
          ))!.contains('profile_write_denied') &&
          manual.profile.isEmpty,
      'profile write disabled',
    );
    permissions = _permissions();
    verify(
      (await engine().handleTool(
            name: 'chat_search',
            args: {'query': 'synthetic'},
            assistantId: 'A',
            conversationId: 'a',
          ))!.contains('allowed') &&
          historyCalls == 1,
      'history enabled searches via policy',
    );
    await engine().handleTool(
      name: 'update_user_profile',
      args: {'key': 'preferred_language', 'value': 'Chinese'},
      assistantId: 'A',
      conversationId: 'a',
    );
    verify(
      manual.profile.single.source == MemorySource.tool &&
          (await engine().recall(
                assistantId: 'A',
                stream: 'a',
                purpose: MemoryEnginePurpose.toolRead,
                includeProfile: true,
              )).profileFields.single.value ==
              'Chinese',
      'profile write remains tool source and policy gated',
    );
    final beforeDelete = await engine().recall(
      assistantId: 'A',
      stream: 'a',
      purpose: MemoryEnginePurpose.toolRead,
    );
    final target = beforeDelete.facts.firstWhere((fact) => fact.text == _rule);
    verify(
      (await engine().handleTool(
        name: 'memory_delete',
        args: {'id': target.id},
        assistantId: 'A',
        conversationId: 'a',
      ))!.contains('confirmation_required'),
      'model cannot confirm its own destructive tool',
    );
    verify(
      (await engine().recall(
        assistantId: 'A',
        stream: 'a',
        purpose: MemoryEnginePurpose.toolRead,
      )).facts.any((fact) => fact.id == target.id),
      'confirmation-required tool has no side effect',
    );

    // Correction replaces the claim and blocks reproduction from later turns.
    final corrected = await engine().correctAutomatic(
      assistantId: 'A',
      factId: target.id,
      expectedRevision: target.revision,
      replacement: '默认中文；用户明确指定其他语言时例外',
    );
    verify(
      corrected.status == MemoryEngineControlStatus.applied,
      'correction applied',
    );
    final afterCorrect = await engine().recall(
      assistantId: 'A',
      stream: 'a',
      purpose: MemoryEnginePurpose.preview,
    );
    verify(
      !afterCorrect.facts.any((fact) => fact.id == target.id) &&
          afterCorrect.instructions.contains('默认中文；用户明确指定其他语言时例外'),
      'old auto fact retired and replacement manual rule visible',
    );
    await addTurn(db, 'a', 10, '请按旧默认处理');
    verify(
      await extract(store, clock, 'a', 'a-a10', _rule) ==
          WriterTaskOutcome.done,
      'new window completes even when corrected candidate is suppressed',
    );
    verify(
      !(await engine().recall(
        assistantId: 'A',
        stream: 'a',
        purpose: MemoryEnginePurpose.toolRead,
      )).facts.any((fact) => fact.kind == 'instruction' && fact.text == _rule),
      'corrected claim never resurrects from a later extraction',
    );

    // Delete one automatic fact scrubs text and rejects stale revision.
    await addConversation(db, 'deletefact');
    await addTurn(db, 'deletefact', 0, '这是一个临时事实');
    await extract(
      store,
      clock,
      'deletefact',
      'deletefact-a0',
      '临时事实正文',
      kind: 'fact',
    );
    final delFact = (await engine().recall(
      assistantId: 'A',
      stream: 'deletefact',
      purpose: MemoryEnginePurpose.toolRead,
    )).facts.firstWhere((fact) => fact.text == '临时事实正文');
    verify(
      (await engine().deleteAutomatic(
            assistantId: 'A',
            factId: delFact.id,
            expectedRevision: delFact.revision - 1,
          )).status ==
          MemoryEngineControlStatus.conflict,
      'delete needs current revision',
    );
    verify(
      (await engine().deleteAutomatic(
            assistantId: 'A',
            factId: delFact.id,
            expectedRevision: delFact.revision,
          )).status ==
          MemoryEngineControlStatus.applied,
      'delete applied',
    );
    verify(
      !(await rawMetaValues(db)).any((value) => value.contains('临时事实正文')),
      'deleted fact text scrubbed from storage',
    );
    // Fresh independent evidence may recreate the claim, but must not inherit
    // the tombstone's old source references.
    await addConversation(db, 'revive');
    await addTurn(db, 'revive', 0, '新的独立来源');
    verify(
      await extract(
            store,
            clock,
            'revive',
            'revive-a0',
            '临时事实正文',
            kind: 'fact',
          ) ==
          WriterTaskOutcome.done,
      'fresh evidence can re-learn a deleted claim',
    );
    final revived = (await engine().recall(
      assistantId: 'A',
      stream: 'revive',
      purpose: MemoryEnginePurpose.toolRead,
    )).facts.firstWhere((fact) => fact.text == '临时事实正文');
    verify(
      revived.refs.every((ref) => ref.stream == 'revive'),
      'revived fact keeps only new evidence refs',
    );
    final oldSourceImpact = await engine().previewForgetImpact(
      assistantId: 'A',
      targets: const [
        MemoryEngineExclusionTarget(
          stream: 'deletefact',
          messageId: 'deletefact-u0',
        ),
      ],
    );
    verify(
      !oldSourceImpact.factIds.contains(revived.id),
      'old tombstone ref no longer controls revived fact',
    );

    // Manual correction/deletion with optimistic revision and clearing.
    final manualFact = await manual.createManual(
      scope: MemoryScope.assistant,
      assistantId: 'A',
      type: MemoryType.identity,
      content: '旧的手动资料',
      source: MemorySource.manual,
    );
    final rev = manualFact.updatedAt.microsecondsSinceEpoch;
    verify(
      (await engine().correctManual(
            assistantId: 'A',
            memoryId: manualFact.id,
            replacement: '新的手动资料',
            expectedRevision: rev + 1,
          )).status ==
          ManualReplaceStatus.conflict,
      'manual correction conflict',
    );
    final manualUpdated = await engine().correctManual(
      assistantId: 'A',
      memoryId: manualFact.id,
      replacement: '新的手动资料',
      expectedRevision: rev,
    );
    verify(
      manualUpdated.status == ManualReplaceStatus.applied,
      'manual correction applied',
    );
    verify(
      (await engine().deleteManual(
            assistantId: 'A',
            memoryId: manualFact.id,
            expectedRevision: rev,
          )).status ==
          MemoryEngineControlStatus.conflict,
      'manual delete conflict',
    );
    final manualDel = await engine().deleteManual(
      assistantId: 'A',
      memoryId: manualFact.id,
      expectedRevision: manualUpdated.revision!,
    );
    verify(
      manualDel.status == MemoryEngineControlStatus.applied,
      'manual delete applied',
    );
    final clearManualEntry = await manual.createManual(
      scope: MemoryScope.assistant,
      assistantId: 'A',
      type: MemoryType.workflow,
      content: '待清理手动记忆',
      source: MemorySource.manual,
    );
    verify(
      (await engine().clearManual(
                assistantId: 'A',
                memoryIds: {clearManualEntry.id},
                profileKeys: {'preferred_language'},
              )).affected ==
              2 &&
          manual.profile.isEmpty,
      'clear selected manual entries and profile only',
    );

    // Global scope writes require explicit write authorization; other
    // assistants are never writable from the current owner.
    await addConversation(db, 'globalwrite');
    await addTurn(db, 'globalwrite', 0, '全局写权限测试');
    await extract(
      store,
      clock,
      'globalwrite',
      'globalwrite-a0',
      '全局写测试事实',
      kind: 'fact',
    );
    final globalFact = (await engine().recall(
      assistantId: 'A',
      stream: 'globalwrite',
      purpose: MemoryEnginePurpose.toolRead,
    )).facts.firstWhere((fact) => fact.text == '全局写测试事实');
    final globalManual = await manual.createManual(
      scope: MemoryScope.global,
      assistantId: null,
      type: MemoryType.identity,
      content: '全局手动资料',
      source: MemorySource.manual,
    );
    permissions = _permissions(globalWrite: false);
    verify(
      (await engine().correctAutomatic(
            assistantId: 'A',
            factId: globalFact.id,
            expectedRevision: globalFact.revision,
            replacement: '不得写入全局',
            replacementScope: MemoryScope.global,
          )).status ==
          MemoryEngineControlStatus.denied,
      'automatic correction cannot write global without write permission',
    );
    verify(
      (await engine().correctAutomatic(
            assistantId: 'A',
            factId: globalFact.id,
            expectedRevision: globalFact.revision,
            replacement: '不得写入他人',
            replacementScope: MemoryScope.assistant,
            replacementAssistantId: 'B',
          )).status ==
          MemoryEngineControlStatus.denied,
      'automatic correction cannot write another assistant',
    );
    verify(
      (await engine().correctManual(
                assistantId: 'A',
                memoryId: globalManual.id,
                replacement: '不允许改全局',
                expectedRevision: globalManual.updatedAt.microsecondsSinceEpoch,
              )).status ==
              ManualReplaceStatus.denied &&
          (await engine().deleteManual(
                assistantId: 'A',
                memoryId: globalManual.id,
                expectedRevision: globalManual.updatedAt.microsecondsSinceEpoch,
              )).status ==
              MemoryEngineControlStatus.denied &&
          (await engine().clearManual(
                assistantId: 'A',
                memoryIds: {globalManual.id},
              )).status ==
              MemoryEngineControlStatus.denied,
      'global manual edit/delete/clear require global write permission',
    );
    verify(
      manual.entries.any((entry) => entry.id == globalManual.id) &&
          (await engine().recall(
            assistantId: 'A',
            stream: 'globalwrite',
            purpose: MemoryEnginePurpose.toolRead,
          )).facts.any((fact) => fact.id == globalFact.id),
      'denied global writes leave data untouched',
    );
    permissions = _permissions();

    // Branch copy root: forgotten source removes fact and blocks pending copy.
    await addConversation(db, 'origin');
    await addTurn(db, 'origin', 0, '秘密偏好：使用紫色主题');
    await extract(store, clock, 'origin', 'origin-a0', '秘密偏好：使用紫色主题');
    await addConversation(db, 'copy1');
    await addCopyMessage(
      db,
      'copy1',
      'copy1-u0',
      '秘密偏好：使用紫色主题',
      rootStream: 'origin',
      rootMessage: 'origin-u0',
    );
    await addConversation(db, 'copy2');
    await addCopyMessage(
      db,
      'copy2',
      'copy2-u0',
      '秘密偏好：使用紫色主题',
      rootStream: 'origin',
      rootMessage: 'origin-u0',
    );
    await db.customStatement(
      "INSERT INTO message_rows(id,conversation_id,role,timestamp,message_order,is_streaming) VALUES(?,?,?,?,?,0)",
      ['copy2-a0', 'copy2', 'assistant', 1, 2],
    );
    await store.observeCompleted(
      stream: 'copy2',
      assistant: 'A',
      assistantMessage: 'copy2-a0',
      generation: 0,
      stillAllowed: () => true,
    );
    final impact = await engine().previewForgetImpact(
      assistantId: 'A',
      targets: const [
        MemoryEngineExclusionTarget(stream: 'copy2', messageId: 'copy2-u0'),
      ],
    );
    verify(impact.factCount >= 1, 'preview locates copy root fact');
    final controlEngine = engine();
    final ticket = await controlEngine.previewForget(
      assistantId: 'A',
      targets: const [
        MemoryEngineExclusionTarget(stream: 'copy1', messageId: 'copy1-u0'),
      ],
    );
    final confirmed = await controlEngine.confirmForget(ticket);
    verify(
      confirmed != null && confirmed.factCount >= 1,
      'confirm forget removes root/copy fact',
    );
    verify(
      await controlEngine.confirmForget(ticket) == null,
      'ticket is single use',
    );
    verify(
      !(await rawMetaValues(db)).any((value) => value.contains('秘密偏好')),
      'forgotten body is not retained in any metadata value',
    );
    verify(
      (await engine().recall(
        assistantId: 'A',
        stream: 'origin',
        purpose: MemoryEnginePurpose.toolRead,
      )).facts.every((fact) => !fact.text.contains('秘密偏好')),
      'forgotten fact never recalled',
    );
    verify(
      await store.isSourceExcluded('copy2', 'copy2-u0'),
      'copy exclusion resolves root',
    );
    var pendingCalls = 0;
    final pendingWorker = MemoryWriterWorker(
      tasks: store,
      permission: (_) => (modelKey: 'fake', generation: 0),
      canStart: () async => true,
      generate: (_, __, ___) async {
        pendingCalls++;
        return '{"v":1,"items":[],"activity":null}';
      },
      permitsText: isR2WriterSafeText,
      now: () => clock,
    );
    verify(
      await pendingWorker.step() == null && pendingCalls == 0,
      'excluded queued window never calls model',
    );

    // Revocation is limited to the affected conversation lineage and owner.
    await addConversation(db, 'scoperoot');
    await addTurn(db, 'scoperoot', 0, '范围撤销测试来源');
    await extract(store, clock, 'scoperoot', 'scoperoot-a0', '范围撤销测试事实');
    await addConversation(db, 'scopecopy');
    await addCopyMessage(
      db,
      'scopecopy',
      'scopecopy-u0',
      '范围撤销测试来源',
      rootStream: 'scoperoot',
      rootMessage: 'scoperoot-u0',
    );
    await db.customStatement(
      "INSERT INTO message_rows(id,conversation_id,role,timestamp,message_order,is_streaming) VALUES(?,?,?,?,?,0)",
      ['scopecopy-a0', 'scopecopy', 'assistant', 1, 2],
    );
    await store.observeCompleted(
      stream: 'scopecopy',
      assistant: 'A',
      assistantMessage: 'scopecopy-a0',
      generation: 0,
      stillAllowed: () => true,
    );
    await addConversation(db, 'scopeA', owner: 'A');
    await addTurn(db, 'scopeA', 0, '无关会话 A');
    await store.observeCompleted(
      stream: 'scopeA',
      assistant: 'A',
      assistantMessage: 'scopeA-a0',
      generation: 0,
      stillAllowed: () => true,
    );
    await addConversation(db, 'scopeB', owner: 'B');
    await addTurn(db, 'scopeB', 0, '无关会话 B');
    await store.observeCompleted(
      stream: 'scopeB',
      assistant: 'B',
      assistantMessage: 'scopeB-a0',
      generation: 0,
      stillAllowed: () => true,
    );
    final scopeEngine = engine();
    final scopeTicket = await scopeEngine.previewForget(
      assistantId: 'A',
      targets: const [
        MemoryEngineExclusionTarget(
          stream: 'scoperoot',
          messageId: 'scoperoot-u0',
        ),
      ],
    );
    verify(
      await scopeEngine.confirmForget(scopeTicket) != null,
      'scoped exclusion applied',
    );
    verify(
      await taskState(db, 'scopecopy') == 'revoked' &&
          await taskState(db, 'scopeA') == 'pending' &&
          await taskState(db, 'scopeB') == 'pending',
      'exclusion revokes only affected lineage and owner task',
    );
    await removeTaskForTest(db, 'scopeA');
    await removeTaskForTest(db, 'scopeB');

    // Confirmation revalidates current permissions, ownership and preview
    // impact, and consumes the ticket on every attempt.
    await addConversation(db, 'forgetcheck');
    await addTurn(db, 'forgetcheck', 0, '确认前重新校验来源');
    await extract(
      store,
      clock,
      'forgetcheck',
      'forgetcheck-a0',
      '确认前重新校验事实',
      kind: 'fact',
    );
    final checkEngine = engine();
    final tempTicket = await checkEngine.previewForget(
      assistantId: 'A',
      conversationId: 'temp',
      targets: const [
        MemoryEngineExclusionTarget(
          stream: 'forgetcheck',
          messageId: 'forgetcheck-u0',
        ),
      ],
    );
    verify(
      await checkEngine.confirmForget(tempTicket) == null &&
          !await store.isSourceExcluded('forgetcheck', 'forgetcheck-u0'),
      'temporary conversation cannot confirm a forget ticket',
    );
    final disabledTicket = await checkEngine.previewForget(
      assistantId: 'A',
      targets: const [
        MemoryEngineExclusionTarget(
          stream: 'forgetcheck',
          messageId: 'forgetcheck-u0',
        ),
      ],
    );
    permissions = _permissions(memory: false);
    verify(
      await checkEngine.confirmForget(disabledTicket) == null &&
          !await store.isSourceExcluded('forgetcheck', 'forgetcheck-u0'),
      'disabling memory revokes pending forget confirmation',
    );
    permissions = _permissions();
    final changedTicket = await checkEngine.previewForget(
      assistantId: 'A',
      targets: const [
        MemoryEngineExclusionTarget(
          stream: 'forgetcheck',
          messageId: 'forgetcheck-u0',
        ),
      ],
    );
    final beforeChange = await checkEngine.previewForgetImpact(
      assistantId: 'A',
      targets: const [
        MemoryEngineExclusionTarget(
          stream: 'forgetcheck',
          messageId: 'forgetcheck-u0',
        ),
      ],
    );
    await db.customStatement(
      "DELETE FROM chat_storage_meta_rows WHERE key GLOB 'memory.writer.v1.fact.*' AND value LIKE ?",
      ['%确认前重新校验事实%'],
    );
    verify(
      await checkEngine.confirmForget(changedTicket) == null &&
          !await store.isSourceExcluded('forgetcheck', 'forgetcheck-u0'),
      'changed preview impact invalidates forget ticket',
    );
    final finalTicket = await checkEngine.previewForget(
      assistantId: 'A',
      targets: const [
        MemoryEngineExclusionTarget(
          stream: 'forgetcheck',
          messageId: 'forgetcheck-u0',
        ),
      ],
    );
    final finalImpact = await checkEngine.confirmForget(finalTicket);
    verify(
      finalImpact != null &&
          beforeChange.factCount >= 1 &&
          await store.isSourceExcluded('forgetcheck', 'forgetcheck-u0'),
      'fresh preview confirms recomputed impact',
    );
    await addConversation(db, 'foreign', owner: 'B');
    await addTurn(db, 'foreign', 0, '其他助手的来源', owner: 'B');
    final foreignTicket = await checkEngine.previewForget(
      assistantId: 'A',
      targets: const [
        MemoryEngineExclusionTarget(stream: 'foreign', messageId: 'foreign-u0'),
      ],
    );
    verify(
      await checkEngine.confirmForget(foreignTicket) == null &&
          !await store.isSourceExcluded('foreign', 'foreign-u0'),
      'another assistant source cannot be excluded',
    );

    await engine().removeActivity(assistantId: 'A', conversationId: 'origin');

    // Clear automatic keeps manual and exclusion; in-flight tasks are revoked.
    await addConversation(db, 'clear');
    await addTurn(db, 'clear', 0, '将被清空的自动事实');
    await extract(store, clock, 'clear', 'clear-a0', '自动事实待清空', kind: 'fact');
    final beforeClear = await engine().recall(
      assistantId: 'A',
      stream: 'clear',
      purpose: MemoryEnginePurpose.toolRead,
    );
    verify(
      beforeClear.facts.any((fact) => fact.text == '自动事实待清空'),
      'fact exists before clear',
    );
    final retainedManual = manual.entries.length;
    final cleared = await engine().clearAutomatic('A');
    verify(
      cleared.status == MemoryEngineControlStatus.applied &&
          cleared.affected! >= 1,
      'automatic clear applied',
    );
    final afterClear = await engine().recall(
      assistantId: 'A',
      stream: 'clear',
      purpose: MemoryEnginePurpose.toolRead,
    );
    verify(afterClear.facts.isEmpty, 'all automatic facts cleared');
    verify(
      manual.entries.length == retainedManual,
      'manual entries retained by auto clear',
    );
    verify(
      await store.isSourceExcluded('origin', 'origin-u0'),
      'exclusion retained by auto clear',
    );

    // Editing the authoritative message changes its revision; stale facts
    // disappear immediately without waiting for a background cleanup event.
    await addConversation(db, 'edited');
    await addTurn(db, 'edited', 0, '编辑前规则');
    await extract(store, clock, 'edited', 'edited-a0', '编辑前规则');
    verify(
      (await engine().recall(
        assistantId: 'A',
        stream: 'edited',
        purpose: MemoryEnginePurpose.preview,
      )).instructions.contains('编辑前规则'),
      'edited source fact initially visible',
    );
    await db.customStatement(
      "UPDATE message_part_rows SET payload='编辑后规则', updated_at=9 WHERE revision_id='edited-u0'",
    );
    verify(
      (await engine().recall(
        assistantId: 'A',
        stream: 'edited',
        purpose: MemoryEnginePurpose.preview,
      )).instructions.every((text) => text != '编辑前规则'),
      'edited source immediately retires fact',
    );

    // Delete a source conversation, then reopen DB: live revalidation still
    // denies dependent facts; barrier/exclusion state survives restart.
    await addConversation(db, 'deleted');
    await addTurn(db, 'deleted', 0, '删除来源前保存的规则');
    await extract(store, clock, 'deleted', 'deleted-a0', '删除来源前保存的规则');
    await db.customStatement(
      "DELETE FROM message_part_rows WHERE conversation_id='deleted'",
    );
    await db.customStatement(
      "DELETE FROM message_rows WHERE conversation_id='deleted'",
    );
    await db.customStatement(
      "DELETE FROM conversation_rows WHERE id='deleted'",
    );
    await db.close();
    db = await open();
    store = MemoryWriterSqliteStore(db);
    verify(
      (await engine().recall(
        assistantId: 'A',
        stream: 'deleted',
        purpose: MemoryEnginePurpose.toolRead,
      )).facts.every((fact) => fact.text != '删除来源前保存的规则'),
      'deleted source denied after restart',
    );
    verify(
      await store.isSourceExcluded('copy2', 'copy2-u0'),
      'exclusion persists reopen',
    );
    verify(
      await store.isActivityRemoved('origin'),
      'activity removal barrier persists reopen',
    );

    // Expired fact is denied even with no write and across time.
    await addConversation(db, 'expiry');
    await addTurn(db, 'expiry', 0, '到期规则');
    await store.observeCompleted(
      stream: 'expiry',
      assistant: 'A',
      assistantMessage: 'expiry-a0',
      generation: 0,
      stillAllowed: () => true,
    );
    final expiryWorker = MemoryWriterWorker(
      tasks: store,
      permission: (_) => (modelKey: 'fake', generation: 0),
      canStart: () async => true,
      generate: (_, __, ___) async => jsonEncode({
        'v': 1,
        'items': [
          {
            'kind': 'instruction',
            'text': '到期规则',
            'sources': ['u1'],
            'until': '2026-12-19T00:10:00Z',
          },
        ],
        'activity': null,
      }),
      permitsText: isR2WriterSafeText,
      now: () => clock,
    );
    verify(
      await expiryWorker.step() == WriterTaskOutcome.done,
      'expiring fact committed',
    );
    clock = DateTime.utc(2026, 12, 19, 0, 10);
    verify(
      (await engine().recall(
        assistantId: 'A',
        stream: 'expiry',
        purpose: MemoryEnginePurpose.toolRead,
      )).facts.every((fact) => fact.text != '到期规则'),
      'exact expiry excludes without a write',
    );
  } finally {
    await db.close();
  }
}
