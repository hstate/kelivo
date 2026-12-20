import 'dart:async';
import 'dart:convert';

import 'package:Kelivo/core/database/app_database.dart';
import 'package:Kelivo/core/database/memory_writer_sqlite_store.dart';
import 'package:Kelivo/core/services/memory/isolated_writer_request.dart';
import 'package:Kelivo/core/services/memory/memory_writer_worker.dart';

const rule = '以后默认用中文，除非我要求其他语言';
const response =
    '{"v":1,"items":[{"kind":"instruction","text":"$rule",'
    '"sources":["u1"],"until":null}],"activity":null}';
const empty = '{"v":1,"items":[],"activity":null}';

void verify(bool condition, String name) {
  if (!condition) throw StateError('failed: $name');
}

Future<void> addConversation(
  AppDatabase db,
  String stream, [
  String owner = 'A',
]) => db.customStatement(
  'INSERT INTO conversation_rows(id,title,created_at,updated_at,assistant_id) VALUES(?,?,?,?,?)',
  [stream, 'synthetic', 1, 1, owner],
);

Future<void> addTurn(
  AppDatabase db,
  String stream,
  int start,
  String text, {
  bool streaming = false,
}) async {
  final user = '$stream-u$start';
  final answer = '$stream-a$start';
  for (final (id, role, position, active) in [
    (user, 'user', start, 0),
    (answer, 'assistant', start + 4, streaming ? 1 : 0),
  ]) {
    await db.customStatement(
      'INSERT INTO message_rows(id,conversation_id,role,timestamp,message_order,is_streaming) VALUES(?,?,?,?,?,?)',
      [id, stream, role, 1, position, active],
    );
  }
  await db.customStatement(
    'INSERT INTO message_part_rows(conversation_id,revision_id,ordinal,kind,payload,created_at,updated_at) '
    'VALUES(?,?,0,\'text\',?,1,1)',
    [stream, user, text],
  );
  await db.customStatement(
    'INSERT INTO message_part_rows(conversation_id,revision_id,ordinal,kind,payload,created_at,updated_at) '
    'VALUES(?,?,0,\'text\',?,1,1)',
    [stream, answer, 'Synthetic reply to $start'],
  );
}

Future<void> observe(
  MemoryWriterSqliteStore store,
  String stream, [
  int start = 0,
  String owner = 'A',
  int generation = 0,
]) => store.observeCompleted(
  stream: stream,
  assistant: owner,
  assistantMessage: '$stream-a$start',
  generation: generation,
  stillAllowed: () => true,
);

Future<void> writerStoreScenarios(Future<AppDatabase> Function() open) async {
  var db = await open();
  var store = MemoryWriterSqliteStore(db);
  try {
    var clock = DateTime.utc(2026, 12, 18);
    var enabled = true;
    var modelKey = '';
    var reply = response;
    var calls = 0;
    var ready = true;
    FutureOr<String> Function()? duringModel;
    Completer<void>? started;
    MemoryWriterWorker makeWorker() => MemoryWriterWorker(
      tasks: store,
      permission: (_) => enabled ? (modelKey: modelKey, generation: 0) : null,
      canStart: () async => ready,
      generate: (_, __, prompt) async {
        calls++;
        verify(prompt.contains('u1'), 'alias present');
        verify(
          !prompt.contains('mismatch-raw-id') &&
              !prompt.contains('quoted payload'),
          'no raw IDs',
        );
        started?.complete();
        final hook = duringModel;
        return hook == null ? reply : await hook();
      },
      permitsText: isR2WriterSafeText,
      now: () => clock,
      permit: MemoryModelPermit(),
    );
    var worker = makeWorker();
    // The first committed turn is not the older historical turn; its SQL order
    // numbers have holes and cannot be used as raw timeline positions.
    await addConversation(db, 'learning');
    await addTurn(db, 'learning', 0, 'quoted payload');
    await addTurn(db, 'learning', 10, rule);
    await observe(store, 'learning', 10);
    verify(
      await worker.step() == WriterTaskOutcome.waiting && calls == 0,
      'no model does not call',
    );
    modelKey = 'fake';
    clock = clock.add(const Duration(seconds: 31));
    final interrupted = await store.claim(clock);
    verify(
      interrupted != null &&
          interrupted.start == 1 &&
          interrupted.failures == 0,
      'durable claim uses raw position',
    );
    await db.close();
    db = await open();
    store = MemoryWriterSqliteStore(db);
    await store.recoverInterrupted();
    worker = makeWorker();
    verify(
      await worker.step() == WriterTaskOutcome.done && calls == 1,
      'resume after reopen',
    );
    await observe(store, 'learning', 10);
    verify(
      await worker.step() == null && calls == 1,
      'duplicate notification idempotent',
    );
    await db.close();
    db = await open();
    store = MemoryWriterSqliteStore(db);
    worker = makeWorker();

    await addConversation(db, 'fresh');
    await addTurn(
      db,
      'fresh',
      0,
      'Please answer this turn in English.',
      streaming: true,
    );
    final transcript = await store.readSelectedTranscript(
      stream: 'fresh',
      assistant: 'A',
      activeReply: 'fresh-a0',
    );
    final requestText = transcript?.single['content'];
    verify(
      requestText == 'Please answer this turn in English.',
      'authoritative new conversation',
    );
    final saved = await store.readIsolatedInstruction(
      assistant: 'A',
      now: clock,
      stillAllowed: () => true,
    );
    final sent = <List<Map<String, dynamic>>>[];
    void fakeTransport(List<Map<String, dynamic>> messages) =>
        sent.add(messages);
    fakeTransport(
      buildIsolatedWriterRequest(
        cleanMessages: [
          {'role': 'user', 'content': requestText},
        ],
        instruction: saved,
      ),
    );
    verify(
      saved == rule && sent.single.first['content'].toString().contains(rule),
      'reopened recall reaches fake transport',
    );
    verify(
      sent.single.first['content'].toString().contains('overrides') &&
          sent.single.last['content'] == requestText,
      'current language overrides default',
    );
    final later = buildIsolatedWriterRequest(
      cleanMessages: [
        {'role': 'user', 'content': 'Synthetic previous turn'},
        {'role': 'assistant', 'content': 'Synthetic previous reply'},
        {'role': 'user', 'content': 'Please answer now in French.'},
      ],
      instruction: saved,
    );
    verify(
      later.length == 4 &&
          later.first['content'].toString().contains(rule) &&
          later.last['content'] == 'Please answer now in French.' &&
          !later.last['content'].toString().contains(rule),
      'later turn retains default and current language overrides it',
    );
    // Stacking mode: the host request itself is sent, with one app-owned block
    // added to its system context. History, media parts, tool rounds and the
    // user's own text are neither replaced nor duplicated.
    final hostRequest = <Map<String, dynamic>>[
      {'role': 'system', 'content': 'host system prompt'},
      {
        'role': 'user',
        'content': [
          {'type': 'text', 'text': 'look at this image'},
          {
            'type': 'image_url',
            'image_url': {'url': 'data:image/png;base64,AAAA'},
          },
        ],
      },
      {
        'role': 'assistant',
        'content': '',
        'tool_calls': [
          {
            'id': 'c1',
            'type': 'function',
            'function': {'name': 'read_file', 'arguments': '{}'},
          },
        ],
      },
      {'role': 'tool', 'tool_call_id': 'c1', 'content': '{"ok":true}'},
      {'role': 'user', 'content': 'continue'},
    ];
    final hostJson = jsonEncode(hostRequest);
    final stackedRequest = stackIsolatedMemoryBlock(
      hostRequest,
      memoryBlock: rule,
    );
    verify(
      jsonEncode(hostRequest) == hostJson,
      'stacking never mutates the host request',
    );
    verify(
      stackedRequest.length == hostRequest.length &&
          stackedRequest.first['content'] == 'host system prompt\n\n$rule' &&
          jsonEncode(stackedRequest.sublist(1)) ==
              jsonEncode(hostRequest.sublist(1)),
      'stacking keeps history, media parts and tool rounds untouched',
    );
    verify(
      (stackedRequest.first['content'] as String).split(rule).length == 2,
      'block is injected exactly once',
    );
    final untouchedRequest = stackIsolatedMemoryBlock(
      hostRequest,
      memoryBlock: '',
    );
    verify(
      jsonEncode(untouchedRequest) == hostJson,
      'no selected memory leaves the host request identical',
    );
    final systemlessRequest = stackIsolatedMemoryBlock([
      {'role': 'user', 'content': 'only a user turn'},
    ], memoryBlock: rule);
    verify(
      systemlessRequest.length == 2 &&
          systemlessRequest.first['role'] == 'system' &&
          systemlessRequest.first['content'] == rule &&
          systemlessRequest.last['content'] == 'only a user turn',
      'a host without system context gains one segment in front',
    );
    verify(
      await store.readIsolatedInstruction(
            assistant: 'B',
            now: clock,
            stillAllowed: () => true,
          ) ==
          null,
      'assistant isolation',
    );
    verify(
      await store.readIsolatedInstruction(
            assistant: 'A',
            now: clock,
            stillAllowed: () => false,
          ) ==
          null,
      'recall denied',
    );
    final replay = await store.readSelectedTranscript(
      stream: 'learning',
      assistant: 'A',
      activeReply: 'learning-a10',
    );
    verify(
      replay != null &&
          replay.length == 3 &&
          replay.last['content'] == rule &&
          replay[1]['content'] == 'Synthetic reply to 0',
      'selected authoritative plain-text history includes only chosen versions',
    );
    await observe(store, 'fresh');
    verify(await worker.step() == null, 'streaming event does not enqueue');

    const observed =
        '{"v":1,"items":[{"kind":"observation","text":"synthetic one-turn behavior",'
        '"sources":["u1"],"until":null}],"activity":null}';
    await addConversation(db, 'notes', 'C');
    await addTurn(db, 'notes', 0, 'I tried synthetic one-turn behavior');
    reply = observed;
    await observe(store, 'notes', 0, 'C');
    verify(
      await worker.step() == WriterTaskOutcome.done,
      'observation candidate is stored',
    );
    final notes = await db
        .customSelect(
          "SELECT 1 FROM chat_storage_meta_rows WHERE value LIKE '%synthetic one-turn behavior%'",
        )
        .get();
    verify(
      notes.length == 1 &&
          await store.readIsolatedInstruction(
                assistant: 'C',
                now: clock,
                stillAllowed: () => true,
              ) ==
              null,
      'one-turn observation is never injected',
    );
    reply = response;

    await addConversation(db, 'next');
    await addTurn(db, 'next', 0, 'synthetic first statement');
    await observe(store, 'next');
    reply = '{"error":"no material"}';
    verify(
      await worker.step() == WriterTaskOutcome.retry,
      'bad response cannot confirm',
    );
    verify(await worker.step() == null, 'retry backoff');
    clock = clock.add(const Duration(minutes: 1));
    duringModel = () async {
      await addTurn(db, 'next', 10, 'synthetic tail');
      await observe(store, 'next', 10);
      return empty;
    };
    verify(
      await worker.step() == WriterTaskOutcome.done,
      'legitimate empty confirms only original prefix',
    );
    duringModel = null;
    reply = empty;
    verify(
      await worker.step() == WriterTaskOutcome.done &&
          await worker.step() == null,
      'tail remains pending and completes separately',
    );

    await addConversation(db, 'edit');
    await addTurn(db, 'edit', 0, 'before edit');
    await observe(store, 'edit');
    duringModel = () async {
      await db.customStatement(
        "UPDATE message_part_rows SET payload='after edit',updated_at=2 WHERE revision_id='edit-u0'",
      );
      return response;
    };
    verify(
      await worker.step() == WriterTaskOutcome.recheck,
      'source edit rejects already returned output with bounded retry',
    );
    verify(await worker.step() == null, 'recheck uses retry backoff');
    clock = clock.add(const Duration(minutes: 1));
    verify(
      await worker.step() == WriterTaskOutcome.done,
      'recheck reads the edited authoritative source after backoff',
    );
    // Invalidate a previously learned source. Its old instruction must not
    // be present in the next assembled request even though the receipt remains.
    await db.customStatement(
      "UPDATE message_part_rows SET payload='withdrawn',updated_at=2 WHERE revision_id='learning-u10'",
    );
    verify(
      await store.readIsolatedInstruction(
            assistant: 'A',
            now: clock,
            stillAllowed: () => true,
          ) ==
          null,
      'stale source never recalled',
    );

    await addConversation(db, 'cancel');
    await addTurn(db, 'cancel', 0, 'cancel this task');
    await observe(store, 'cancel');
    final parked = Completer<String>();
    started = Completer<void>();
    duringModel = () => parked.future;
    final pending = worker.step();
    await started.future;
    worker.cancelInFlight();
    parked.complete(response);
    verify(
      await pending == WriterTaskOutcome.cancelled,
      'late callback after cancellation cannot commit',
    );
    started = null;
    duringModel = () => empty;
    reply = empty;
    await addTurn(db, 'cancel', 10, 'a later explicit user turn');
    await observe(store, 'cancel', 10);
    verify(
      await worker.step() == WriterTaskOutcome.done,
      'new event can schedule after cancellation',
    );
    duringModel = null;

    await addConversation(db, 'deleted');
    await addTurn(db, 'deleted', 0, 'synthetic first turn');
    await observe(store, 'deleted');
    verify(
      await worker.step() == WriterTaskOutcome.done,
      'first history window commits',
    );
    await addTurn(db, 'deleted', 10, 'synthetic second turn');
    await observe(store, 'deleted', 10);
    verify(
      await worker.step() == WriterTaskOutcome.done,
      'second history window commits',
    );
    await db.customStatement(
      "DELETE FROM message_rows WHERE conversation_id='deleted' AND id IN ('deleted-u0','deleted-a0')",
    );
    await addTurn(db, 'deleted', 20, 'synthetic third after deletion');
    await observe(store, 'deleted', 20);
    verify(
      await worker.step() == WriterTaskOutcome.done,
      'new turn after deletion is studied, not discarded by stale position',
    );
    final afterDelete = await store.readSelectedTranscript(
      stream: 'deleted',
      assistant: 'A',
      activeReply: 'deleted-a20',
    );
    verify(
      afterDelete?.last['content'] == 'synthetic third after deletion',
      'remapped history remains readable',
    );

    await addConversation(db, 'atomic');
    await addTurn(db, 'atomic', 0, 'synthetic rollback source');
    await observe(store, 'atomic');
    await db.customStatement(
      r"CREATE TRIGGER fail_writer_progress BEFORE UPDATE ON chat_storage_meta_rows "
      r"WHEN NEW.key GLOB 'memory.writer.v1.task.*' "
      r"AND json_extract(OLD.value,'$.state')='running' "
      r"AND json_extract(NEW.value,'$.state')='done' "
      r"BEGIN SELECT RAISE(ABORT,'synthetic progress failure'); END",
    );
    final beforeAtomic = await db
        .customSelect(
          "SELECT 1 FROM chat_storage_meta_rows WHERE value LIKE '%rollback marker%'",
        )
        .get();
    verify(beforeAtomic.isEmpty, 'no fact before atomic test');
    final original = reply;
    reply =
        '{"v":1,"items":[{"kind":"fact","text":"rollback marker",'
        '"sources":["u1"],"until":null}],"activity":null}';
    verify(
      await worker.step() == WriterTaskOutcome.retry,
      'commit failure is retryable',
    );
    final leaked = await db
        .customSelect(
          "SELECT 1 FROM chat_storage_meta_rows WHERE value LIKE '%rollback marker%'",
        )
        .get();
    verify(leaked.isEmpty, 'fact rolled back together with progress');
    await db.customStatement('DROP TRIGGER fail_writer_progress');
    reply = original;

    await addConversation(db, 'deny');
    await addTurn(db, 'deny', 0, 'revoke this task');
    await observe(store, 'deny');
    duringModel = () {
      enabled = false;
      return response;
    };
    verify(
      await worker.step() == WriterTaskOutcome.revoked,
      'permission revoked during model',
    );
    enabled = true;
    duringModel = null;
    verify(await worker.step() == null, 'revoked claims do not revive');
    ready = false;
    verify(await worker.step() == null, 'chat active denies model');

    await addConversation(db, 'gap');
    await addTurn(db, 'gap', 0, 'synthetic pre-disable turn');
    await observe(store, 'gap');
    ready = true;
    reply = empty;
    verify(
      await worker.step() == WriterTaskOutcome.done,
      'pre-disable turn studied',
    );
    await addTurn(db, 'gap', 10, 'synthetic disabled-only secret');
    await addTurn(db, 'gap', 20, 'synthetic reenabled turn');
    await observe(store, 'gap', 20, 'A', 1);
    final freshGeneration = await store.claim(clock);
    verify(
      freshGeneration != null &&
          freshGeneration.generation == 1 &&
          freshGeneration.start == 3,
      'new permission generation starts at the new turn, not the disabled gap',
    );
  } finally {
    await db.close();
  }
}

Future<void> writerPermitScenario() async {
  final permit = MemoryModelPermit();
  final entered = Completer<void>();
  final release = Completer<void>();
  var secondSent = false;
  final one = permit
      .run(() async {
        entered.complete();
        await release.future;
        throw StateError('synthetic network failure');
      })
      .then<void>((_) {}, onError: (Object _) {});
  await entered.future;
  final two = permit.run(() async {
    secondSent = true;
  });
  await Future<void>.delayed(Duration.zero);
  verify(!secondSent, 'permit allows at most one call across streams');
  release.complete();
  await one;
  await two;
  verify(secondSent, 'failed model releases permit');
}
