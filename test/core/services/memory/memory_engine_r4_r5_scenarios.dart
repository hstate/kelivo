import 'dart:async';
import 'dart:convert';

import 'package:Kelivo/core/database/app_database.dart';
import 'package:Kelivo/core/database/memory_writer_sqlite_store.dart';
import 'package:Kelivo/core/database/message_timeline_index.dart';
import 'package:Kelivo/core/models/memory_entry.dart';
import 'package:Kelivo/core/models/user_profile_field.dart';
import 'package:Kelivo/core/services/memory/memory_claim_prompt.dart';
import 'package:Kelivo/core/services/memory/memory_claim_response.dart';
import 'package:Kelivo/core/services/memory/memory_cognition.dart';
import 'package:Kelivo/core/services/memory/memory_defaults_format.dart';
import 'package:Kelivo/core/services/memory/memory_dispatch.dart';
import 'package:Kelivo/core/services/memory/memory_engine.dart';
import 'package:Kelivo/core/services/memory/memory_engine_models.dart';
import 'package:Kelivo/core/services/memory/memory_engine_policy.dart';
import 'package:Kelivo/core/services/memory/memory_relevance.dart';
import 'package:Kelivo/core/services/memory/isolated_writer_request.dart';
import 'package:Kelivo/core/services/memory/memory_writer_worker.dart';
import 'package:drift/drift.dart';
import 'package:crypto/crypto.dart';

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
  }) async => const ManualReplaceResult(ManualReplaceStatus.notFound);

  @override
  Future<bool> removeManual({
    required String id,
    required int expectedRevision,
  }) async => false;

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
    profile.removeWhere((field) => field.key == key);
    profile.add(
      UserProfileField(
        key: key,
        value: value,
        source: source,
        updatedAt: clock,
      ),
    );
  }

  @override
  Future<bool> removeProfileField(String key) async => false;
}

MemoryEnginePermissions _permissions({
  String assistant = 'A',
  bool memory = true,
  bool auto = true,
  bool profile = true,
  bool history = true,
  bool summary = true,
  bool global = true,
  bool globalWrite = true,
  bool temporary = false,
}) => MemoryEnginePermissions(
  assistantId: assistant,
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
  int updatedAt = 1,
  String title = 'synthetic',
  String? summary,
  int summarizedCount = 0,
}) => db.customStatement(
  'INSERT INTO conversation_rows(id,title,created_at,updated_at,assistant_id,summary,last_summarized_message_count) '
  'VALUES(?,?,?,?,?,?,?)',
  [stream, title, updatedAt, updatedAt, owner, summary, summarizedCount],
);

Future<void> addTurn(
  AppDatabase db,
  String stream,
  int position,
  String text, {
  String owner = 'A',
  String? answerId,
}) async {
  final user = '$stream-u$position';
  final answer = answerId ?? '$stream-a$position';
  await db.customStatement(
    'INSERT INTO message_rows(id,conversation_id,role,timestamp,message_order,is_streaming,extras_json) VALUES(?,?,?,?,?,?,?)',
    [user, stream, 'user', 1, position, 0, '{}'],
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
  await MessageTimelineIndex(db).ensureConversation(stream);
}

Future<void> addActivityTurn(
  AppDatabase db,
  String stream,
  int position,
  String text,
  String answer,
  int timestamp,
) async {
  final user = '$stream-u$position';
  final reply = '$stream-a$position';
  await db.customStatement(
    'INSERT INTO message_rows(id,conversation_id,role,timestamp,message_order,is_streaming,extras_json) VALUES(?,?,?,?,?,?,?)',
    [user, stream, 'user', timestamp, position, 0, '{}'],
  );
  await db.customStatement(
    'INSERT INTO message_rows(id,conversation_id,role,timestamp,message_order,is_streaming) VALUES(?,?,?,?,?,?)',
    [reply, stream, 'assistant', timestamp + 1, position + 2, 0],
  );
  await db.customStatement(
    "INSERT INTO message_part_rows(conversation_id,revision_id,ordinal,kind,payload,created_at,updated_at) VALUES(?,?,0,'text',?,?,?)",
    [stream, user, text, timestamp, timestamp],
  );
  await db.customStatement(
    "INSERT INTO message_part_rows(conversation_id,revision_id,ordinal,kind,payload,created_at,updated_at) VALUES(?,?,0,'text',?,?,?)",
    [stream, reply, answer, timestamp, timestamp],
  );
  await MessageTimelineIndex(db).ensureConversation(stream);
}

Future<void> addCopyMessage(
  AppDatabase db,
  String stream,
  String id,
  String text, {
  required String rootStream,
  required String rootMessage,
  String? answerId,
}) async {
  final answer = answerId ?? '$stream-reply';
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
    'INSERT INTO message_rows(id,conversation_id,role,timestamp,message_order,is_streaming) VALUES(?,?,?,?,?,?)',
    [answer, stream, 'assistant', 1, 2, 0],
  );
  await db.customStatement(
    "INSERT INTO message_part_rows(conversation_id,revision_id,ordinal,kind,payload,created_at,updated_at) VALUES(?,?,0,'text',?,1,1)",
    [stream, id, text],
  );
  await db.customStatement(
    "INSERT INTO message_part_rows(conversation_id,revision_id,ordinal,kind,payload,created_at,updated_at) VALUES(?,?,0,'text',?,1,1)",
    [stream, answer, 'Synthetic reply'],
  );
}

Future<WriterTaskOutcome?> extract(
  MemoryWriterSqliteStore store,
  DateTime clock,
  String stream,
  String answerId,
  String text, {
  String owner = 'A',
  String kind = 'observation',
  String? replaces,
  int generation = 0,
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
        'items': [
          {
            'kind': kind,
            'text': text,
            'sources': ['u1'],
            'until': null,
            if (replaces != null) 'replaces': replaces,
          },
        ],
        'activity': null,
      });
    },
    permitsText: isR2WriterSafeText,
    now: () => clock,
  );
  final outcome = await worker.step();
  verify(calls == 1, 'writer called once for $stream');
  return outcome;
}

String factKeyFor(String assistant, String kind, String text, String? until) {
  final key = base64Url.encode(utf8.encode(assistant));
  final digest = sha256
      .convert(utf8.encode(jsonEncode([kind, text, until])))
      .toString();
  return 'memory.writer.v1.fact.$key.$digest';
}

Future<void> putFactRow(
  AppDatabase db, {
  required String assistant,
  required String kind,
  required String text,
  required String stream,
  required String messageId,
  required String stamp,
  String? until,
  int revision = 1,
}) async {
  final key = factKeyFor(assistant, kind, text, until);
  await db.customStatement(
    'INSERT OR REPLACE INTO chat_storage_meta_rows(key,value) VALUES(?,?)',
    [
      key,
      jsonEncode({
        'v': 1,
        'kind': kind,
        'text': text,
        'refs': [
          [stream, messageId, stamp],
        ],
        'until': until,
        'assistant': assistant,
        'status': 'active',
        'revision': revision,
      }),
    ],
  );
}

String sourceStamp({
  required String id,
  required int rev,
  required int partRev,
  required int partId,
  required String body,
}) => sha256
    .convert(utf8.encode(jsonEncode([id, rev, partRev, partId, body])))
    .toString();

/// Pure parser and validation checks: no database required.
void verifyR4PureRules() {
  const aliases = {'f1', 'f2', 'f3'};
  bool permits(String text) => isR2WriterSafeText(text);
  final validRaw = jsonEncode({
    'claims': [
      {
        'type': 'preference',
        'statement': '小改动优先利用现有能力',
        'when': '修改现有项目',
        'exceptions': <String>[],
        'refs': ['f1', 'f2', 'f3'],
        'until': null,
      },
    ],
  });
  final valid = parseMemoryClaimResponse(
    validRaw,
    allowedFactAliases: aliases,
    permitsText: permits,
  );
  verify(
    valid.status == MemoryClaimResponseStatus.valid && valid.claims.length == 1,
    'valid claim response parses',
  );
  final duplicateKey =
      '{"claims":[{"type":"preference","type":"rule",'
      '"statement":"x","when":"","exceptions":[],"refs":["f1"],"until":null}]}';
  verify(
    parseMemoryClaimResponse(
          duplicateKey,
          allowedFactAliases: aliases,
          permitsText: permits,
        ).status ==
        MemoryClaimResponseStatus.invalid,
    'duplicate keys reject whole claim response',
  );
  final extraKey = jsonEncode({
    'claims': [
      {
        'type': 'preference',
        'statement': 'x',
        'when': '',
        'exceptions': <String>[],
        'refs': ['f1'],
        'until': null,
        'extra': true,
      },
    ],
  });
  verify(
    parseMemoryClaimResponse(
          extraKey,
          allowedFactAliases: aliases,
          permitsText: permits,
        ).status ==
        MemoryClaimResponseStatus.invalid,
    'extra keys reject claim response',
  );
  final outsideAlias = jsonEncode({
    'claims': [
      {
        'type': 'preference',
        'statement': 'x',
        'when': '',
        'exceptions': <String>[],
        'refs': ['f9'],
        'until': null,
      },
    ],
  });
  verify(
    parseMemoryClaimResponse(
          outsideAlias,
          allowedFactAliases: aliases,
          permitsText: permits,
        ).status ==
        MemoryClaimResponseStatus.invalid,
    'unknown alias rejects claim response',
  );
  final badType = jsonEncode({
    'claims': [
      {
        'type': 'occupation',
        'statement': 'x',
        'when': '',
        'exceptions': <String>[],
        'refs': ['f1'],
        'until': null,
      },
    ],
  });
  verify(
    parseMemoryClaimResponse(
          badType,
          allowedFactAliases: aliases,
          permitsText: permits,
        ).status ==
        MemoryClaimResponseStatus.invalid,
    'unsupported claim type rejected',
  );
  verify(
    parseMemoryClaimResponse(
          '{"claims":[]}',
          allowedFactAliases: aliases,
          permitsText: permits,
        ).status ==
        MemoryClaimResponseStatus.empty,
    'legal empty claim response is empty, not invalid',
  );

  final now = DateTime.utc(2026, 12, 19);
  MemoryClaimEvidence evidence(
    String key,
    String kind,
    String text,
    List<MemoryClaimRoot> roots,
  ) => MemoryClaimEvidence(factKey: key, kind: kind, text: text, roots: roots);
  final twoRoots = {
    'f1': evidence('f1', 'observation', '小改动优先已有能力', const [
      MemoryClaimRoot(rootStream: 's1', normalizedSource: 'task one'),
    ]),
    'f2': evidence('f2', 'observation', '小改动优先已有能力', const [
      MemoryClaimRoot(rootStream: 's2', normalizedSource: 'task two'),
    ]),
  };
  final twoRootDraft = MemoryClaimDraft(
    type: MemoryClaimType.preference,
    statement: '小改动优先已有能力',
    when: '现有项目',
    exceptions: const [],
    refs: const ['f1', 'f2'],
    until: null,
  );
  verify(
    validateMemoryClaimDraft(twoRootDraft, twoRoots, now) ==
        MemoryClaimReject.observationGate,
    'two independent roots are insufficient',
  );
  final threeSameEvent = {
    'f1': evidence('f1', 'observation', 'x', const [
      MemoryClaimRoot(rootStream: 's1', normalizedSource: 'same paste'),
    ]),
    'f2': evidence('f2', 'observation', 'x', const [
      MemoryClaimRoot(rootStream: 's2', normalizedSource: 'same paste'),
    ]),
    'f3': evidence('f3', 'observation', 'x', const [
      MemoryClaimRoot(rootStream: 's3', normalizedSource: 'same paste'),
    ]),
  };
  verify(
    validateMemoryClaimDraft(
          MemoryClaimDraft(
            type: MemoryClaimType.preference,
            statement: '小改动优先已有能力',
            when: '',
            exceptions: const [],
            refs: const ['f1', 'f2', 'f3'],
            until: null,
          ),
          threeSameEvent,
          now,
        ) ==
        MemoryClaimReject.observationGate,
    'three chats repeating one event do not cross the gate',
  );
  final threeCopies = {
    'f1': evidence('f1', 'observation', 'x', const [
      MemoryClaimRoot(rootStream: 'root', normalizedSource: 'one task'),
    ]),
    'f2': evidence('f2', 'observation', 'x', const [
      MemoryClaimRoot(rootStream: 'root', normalizedSource: 'copy two'),
    ]),
    'f3': evidence('f3', 'observation', 'x', const [
      MemoryClaimRoot(rootStream: 'root', normalizedSource: 'copy three'),
    ]),
  };
  verify(
    validateMemoryClaimDraft(
          MemoryClaimDraft(
            type: MemoryClaimType.preference,
            statement: '小改动优先已有能力',
            when: '',
            exceptions: const [],
            refs: const ['f1', 'f2', 'f3'],
            until: null,
          ),
          threeCopies,
          now,
        ) ==
        MemoryClaimReject.observationGate,
    'three copies of one root count as one',
  );
  final threeEvents = {
    'f1': evidence('f1', 'observation', 'x', const [
      MemoryClaimRoot(rootStream: 's1', normalizedSource: 'fix settings ui'),
    ]),
    'f2': evidence('f2', 'observation', 'x', const [
      MemoryClaimRoot(rootStream: 's2', normalizedSource: 'export markdown'),
    ]),
    'f3': evidence('f3', 'observation', 'x', const [
      MemoryClaimRoot(rootStream: 's3', normalizedSource: 'offline parse csv'),
    ]),
  };
  final goodDraft = MemoryClaimDraft(
    type: MemoryClaimType.preference,
    statement: '小改动优先已有能力',
    when: '现有项目',
    exceptions: const [],
    refs: const ['f1', 'f2', 'f3'],
    until: null,
  );
  verify(
    validateMemoryClaimDraft(goodDraft, threeEvents, now) ==
        MemoryClaimReject.none,
    'three independent roots and events cross the gate',
  );
  verify(
    validateMemoryClaimDraft(
          MemoryClaimDraft(
            type: MemoryClaimType.background,
            statement: '用户是一名护士',
            when: '',
            exceptions: const [],
            refs: const ['f1', 'f2', 'f3'],
            until: null,
          ),
          threeEvents,
          now,
        ) ==
        MemoryClaimReject.sensitive,
    'observation cannot promote to occupation or identity',
  );
  final ruleEvidence = {
    'f1': evidence('f1', 'instruction', '以后都先给结论', const [
      MemoryClaimRoot(rootStream: 's1', normalizedSource: 'always conclusion'),
    ]),
  };
  verify(
    validateMemoryClaimDraft(
          MemoryClaimDraft(
            type: MemoryClaimType.rule,
            statement: '回答先给结论',
            when: '',
            exceptions: const [],
            refs: const ['f1'],
            until: null,
          ),
          ruleEvidence,
          now,
        ) ==
        MemoryClaimReject.none,
    'explicit user rule needs no three-root wait',
  );
  verify(
    validateMemoryClaimDraft(
          MemoryClaimDraft(
            type: MemoryClaimType.rule,
            statement: '回答先给结论',
            when: '',
            exceptions: const [],
            refs: const ['f1'],
            until: null,
          ),
          threeEvents,
          now,
        ) ==
        MemoryClaimReject.missingRuleEvidence,
    'rule without instruction evidence is rejected',
  );
  verify(
    validateMemoryClaimDraft(
          MemoryClaimDraft(
            type: MemoryClaimType.preference,
            statement: '小改动优先已有能力',
            when: '现有项目',
            exceptions: const [],
            refs: const ['f1', 'f2', 'f3'],
            until: now.subtract(const Duration(seconds: 1)),
          ),
          threeEvents,
          now,
        ) ==
        MemoryClaimReject.expired,
    'expired claim draft rejected',
  );
  verify(
    validateMemoryClaimDraft(
          goodDraft,
          threeEvents,
          now,
          correctedStatements: {normalizeClaimText(goodDraft.statement)},
        ) ==
        MemoryClaimReject.corrected,
    'user-corrected statement is not regenerated',
  );
  final line = formatMemoryClaimLine(
    type: MemoryClaimType.preference,
    statement: '小改动优先已有能力',
    when: '现有项目',
    exceptions: const ['复杂解析时优先用库'],
  );
  verify(
    line.contains('when: 现有项目') && line.contains('except: 复杂解析时优先用库'),
    'claim line preserves condition and exception',
  );
  final prompt = buildMemoryClaimPrompt(
    facts: const [
      MemoryClaimPromptFact(
        alias: 'f1',
        kind: 'observation',
        text: '小改动优先已有能力',
        roots: 3,
      ),
    ],
    existingClaims: const [],
    focusRefs: const {'f1'},
  );
  verify(
    prompt.contains('Synthesize only supported claims') &&
        prompt.contains('[f1]') &&
        prompt.contains('Never infer occupation'),
    'claim prompt carries the required core instruction',
  );
}

final class ScriptedModel {
  final List<String> prompts = [];
  final List<String> responses = [];
  final Set<int> failCalls = {};
  int calls = 0;

  Future<String> call(String prompt) async {
    prompts.add(prompt);
    final index = calls++;
    if (failCalls.contains(index)) {
      throw StateError('scripted failure');
    }
    if (index >= responses.length) throw StateError('unexpected model call');
    return responses[index];
  }
}

String claimJson(
  String statement, {
  String type = 'preference',
  String when = '现有项目',
  List<String> exceptions = const [],
  List<String> refs = const ['f1'],
  String? until = 'until-null',
}) => jsonEncode({
  'claims': [
    {
      'type': type,
      'statement': statement,
      'when': when,
      'exceptions': exceptions,
      'refs': refs,
      'until': until == 'until-null' ? null : until,
    },
  ],
});

/// Pure R5 relevance, coreference, continuity and budget checks.
void verifyR5PureRules() {
  verify(
    memoryCandidateScore('what is this', 'ListView discussion') == 0,
    'stopword is does not match ListView or discussion',
  );
  verify(
    memoryCandidateScore('看看 is 情况', 'ListView discussion') == 0,
    'short English function words never admit a topic',
  );
  verify(
    memoryCandidateScore(
          '```dart\nfinal kelivo = 1;\n```\n海洋里怎么游泳',
          'Kelivo 整理器使用本地存储',
        ) ==
        0,
    'code block identifier does not manufacture a topic hit',
  );
  verify(
    memoryCandidateScore('> 引用 Kelivo 的话\n海洋里怎么游泳', 'Kelivo 整理器使用本地存储') == 0,
    'quoted text does not manufacture a topic hit',
  );
  verify(
    memoryCandidateScore('海洋里怎么游泳', '小改动优先利用已有能力') == 0,
    'unrelated question admits zero memory',
  );
  verify(
    memoryCandidateScore('Kelivo 整理器怎么工作', 'Kelivo 整理器使用本地存储') > 0,
    'shared identifier and Chinese phrase admits a related fact',
  );
  verify(
    memoryCandidateScore('怎么部署', '如何部署这个项目') > 0,
    'shared meaningful Chinese phrase admits a topic',
  );
  verify(
    memoryIsCoreference('刚才那个决定是什么') &&
        memoryIsCoreference('what we just decided'),
    'explicit continuation phrases detected in both languages',
  );
  verify(
    memoryHasTopicChange('换个话题，刚才那个决定不重要') &&
        memoryIsCoreference('换个话题，刚才那个决定不重要'),
    'topic change phrase detected alongside weak reference',
  );
  final longSnippet = safeContinuitySnippet('我们决定先用本地缓存方案。${'很长的后续说明' * 80}');
  verify(
    longSnippet.startsWith('我们决定先用本地缓存方案。') && longSnippet.length <= 300,
    'continuity snippet keeps safe sentence boundary within limit',
  );
  verify(
    safeContinuitySnippet(
          '```bash\ncurl https://x\n```\npassword: hunter2\nERROR something failed',
        ) ==
        '',
    'code, credentials and log lines are excluded from continuity',
  );
  final candidates = [
    MemoryContinuityCandidate(
      stream: 'r1',
      title: '日历同步',
      snippets: const ['我们决定日历同步先用本地缓存方案。', '下一步做冲突合并。'],
      updatedAtMicros: DateTime.utc(2026, 12, 19, 0).microsecondsSinceEpoch,
    ),
    MemoryContinuityCandidate(
      stream: 'r2',
      title: '导出格式',
      snippets: const ['决定：导出格式采用 Markdown。'],
      updatedAtMicros:
          DateTime.utc(2026, 12, 19, 0).microsecondsSinceEpoch -
          const Duration(minutes: 30).inMicroseconds,
    ),
  ];
  final ambiguous = memorySelectDefaults(
    query: '刚才那个决定是什么',
    instructions: const [],
    facts: const [],
    claims: const [],
    continuity: candidates,
  );
  verify(
    ambiguous.items.isEmpty &&
        ambiguous.clarifyHint == clarifyContinuationHint &&
        ambiguous.continuityStreams.isEmpty,
    'two similarly close candidates ask for clarification without leaking text',
  );
  final explicit = memorySelectDefaults(
    query: '刚才那个关于导出格式的决定是什么',
    instructions: const [],
    facts: const [],
    claims: const [],
    continuity: candidates,
  );
  verify(
    explicit.items.length == 1 &&
        explicit.items.first.contains('Markdown') &&
        explicit.continuityStreams.length == 1 &&
        explicit.continuityStreams.first == 'r2',
    'explicit topic selects only the matching recent conversation',
  );
  final single = memorySelectDefaults(
    query: '刚才那个决定是什么',
    instructions: const [],
    facts: const [],
    claims: const [],
    continuity: [candidates.first],
  );
  verify(
    single.items.length == 2 && single.continuityStreams.first == 'r1',
    'generic reference with one candidate picks that one conversation',
  );
  final topicChanged = memorySelectDefaults(
    query: '换个话题，刚才那个决定不重要',
    instructions: const [],
    facts: const [],
    claims: const [],
    continuity: [candidates.first],
  );
  verify(
    topicChanged.items.isEmpty && topicChanged.clarifyHint == null,
    'explicit topic change overrides weak continuation',
  );
  final budgeted = memorySelectDefaults(
    query: '刚才那个关于导出格式的决定是什么',
    instructions: const ['始终用中文'],
    facts: const [],
    claims: const [],
    continuity: candidates,
    budgetTokens: 20,
  );
  verify(
    budgeted.items.first == '始终用中文' &&
        budgeted.items.every((item) => item.length < 200),
    'budget drops whole optional items and never splits text',
  );
  final claimSelect = memorySelectDefaults(
    query: '帮我在现有项目里改个小按钮',
    instructions: const ['始终用中文'],
    facts: const [],
    claims: const [
      MemoryRelevantClaim(
        id: 'c1',
        type: MemoryClaimType.preference,
        statement: '小改动优先利用现有能力',
        when: '修改现有项目',
        exceptions: ['复杂解析时优先成熟库'],
      ),
      MemoryRelevantClaim(
        id: 'c2',
        type: MemoryClaimType.project,
        statement: '导出格式采用 Markdown',
        when: '导出对话',
        exceptions: [],
      ),
    ],
    continuity: const [],
  );
  verify(
    claimSelect.claimIds.length == 1 &&
        claimSelect.claimIds.first == 'c1' &&
        claimSelect.items.any(
          (item) =>
              item.contains('小改动优先利用现有能力') &&
              item.contains('except: 复杂解析时优先成熟库'),
        ) &&
        !claimSelect.items.any((item) => item.contains('Markdown')),
    'only the condition-matching claim is selected, with its exception',
  );
}

/// R4: thresholds, correction, dependency cascade, rebuild drafts and swap.
Future<void> memoryEngineR4Scenarios(
  Future<AppDatabase> Function() open,
) async {
  var db = await open();
  var store = MemoryWriterSqliteStore(db);
  var clock = DateTime.utc(2026, 12, 19, 2);
  final manual = FakeManualPort();
  var permissions = _permissions();
  MemoryEngine engine() => MemoryEngine(
    store: store,
    manual: manual,
    now: () => clock,
    permissionsFor: (assistantId, stream) {
      if (assistantId == 'B') {
        return const MemoryEnginePermissions(assistantId: 'B');
      }
      return stream == 'temp'
          ? _forAssistant(_permissions(temporary: true), assistantId)
          : _forAssistant(permissions, assistantId);
    },
  );

  // Three independent tasks accumulate one observation fact.
  for (final entry in [
    ('a1', '修一下设置页按钮的对齐样式'),
    ('a2', '把对话导出成 Markdown 文件'),
    ('a3', '离线解析 CSV 日志为 JSON'),
  ]) {
    await addConversation(db, entry.$1);
    await addTurn(db, entry.$1, 0, entry.$2);
  }
  final observation = '小改动优先利用已有能力';
  final model = ScriptedModel();
  verify(
    await extract(store, clock, 'a1', 'a1-a0', observation) ==
        WriterTaskOutcome.done,
    'R4 first observation fact',
  );
  model.responses.add(claimJson(observation));
  verify(
    await engine().consolidateClaims(assistantId: 'A', generate: model.call) ==
        MemoryConsolidationOutcome.applied,
    'one root claim draft is consumed but rejected',
  );
  verify(
    (await engine().recall(
      assistantId: 'A',
      stream: 'a1',
      purpose: MemoryEnginePurpose.preview,
    )).claims.isEmpty,
    'one supporting root never forms a claim',
  );
  verify(
    await extract(store, clock, 'a2', 'a2-a0', observation) ==
        WriterTaskOutcome.done,
    'R4 second observation fact',
  );
  model.responses.add(claimJson(observation));
  verify(
    await engine().consolidateClaims(assistantId: 'A', generate: model.call) ==
        MemoryConsolidationOutcome.applied,
    'two-root claim draft is rejected',
  );
  verify(
    (await engine().recall(
      assistantId: 'A',
      stream: 'a1',
      purpose: MemoryEnginePurpose.preview,
    )).claims.isEmpty,
    'two supporting roots never form a claim',
  );
  verify(
    await extract(store, clock, 'a3', 'a3-a0', observation) ==
        WriterTaskOutcome.done,
    'R4 third observation fact',
  );
  verify(await store.claimsDirty('A'), 'fact commit marks claims dirty');
  model.responses.add(claimJson(observation));
  verify(
    await engine().consolidateClaims(assistantId: 'A', generate: model.call) ==
        MemoryConsolidationOutcome.applied,
    'third independent root crosses the threshold',
  );
  var recalled = await engine().recall(
    assistantId: 'A',
    stream: 'a1',
    purpose: MemoryEnginePurpose.preview,
  );
  verify(
    recalled.claims.length == 1 &&
        recalled.claims.first.statement == observation &&
        recalled.claims.first.refs.length == 1 &&
        recalled.facts.single.refs.length == 3,
    'claim becomes readable after consolidation',
  );
  verify(
    !await store.claimsDirty('A'),
    'applying claims clears dirty state without retriggering',
  );
  final callsAfterApply = model.calls;
  verify(
    await engine().consolidateClaims(assistantId: 'A', generate: model.call) ==
            MemoryConsolidationOutcome.unchanged &&
        model.calls == callsAfterApply,
    'zero changes do not call the model',
  );
  final plainDefaults = await engine().recallInstructionDefaults(
    'A',
    MemoryEnginePurpose.preview,
    stream: 'a1',
  );
  verify(
    !plainDefaults.any((item) => item.contains(observation)),
    'claims are not injected into explicit-only defaults',
  );
  final relevantDefaults = await engine().recallInstructionDefaults(
    'A',
    MemoryEnginePurpose.preview,
    stream: 'a1',
    query: '帮我在现有项目里改个小按钮',
  );
  verify(
    relevantDefaults.any((item) => item.contains(observation)),
    'relevant claim is injected for a matching request',
  );
  final unrelatedDefaults = await engine().recallInstructionDefaults(
    'A',
    MemoryEnginePurpose.preview,
    stream: 'a1',
    query: '海洋里怎么游泳',
  );
  verify(
    !unrelatedDefaults.any((item) => item.contains(observation)),
    'non-essential background is not injected for unrelated questions',
  );
  final sharedSuffix = await selectMemoryDispatchSuffix(
    engine: engine(),
    assistantId: 'A',
    stream: 'a1',
    query: '帮我在现有项目里改个小按钮',
    budgetTokens: 400,
    temporaryStreams: const {},
  );
  verify(
    sharedSuffix.contains(observation) &&
        estimateDefaultsTokens(sharedSuffix) <= 400,
    'shared dispatch selector returns the relevant claim within budget',
  );
  verify(
    await selectMemoryDispatchSuffix(
          engine: engine(),
          assistantId: 'A',
          stream: 'a1',
          query: '帮我在现有项目里改个小按钮',
          budgetTokens: 0,
          temporaryStreams: const {},
        ) ==
        '',
    'zero dispatch budget omits optional memory',
  );
  final sharedRequest = buildIsolatedWriterRequest(
    systemPrompt: 'assistant instructions',
    cleanMessages: [
      {'role': 'user', 'content': '帮我在现有项目里改个小按钮'},
    ],
    defaultsSuffix: sharedSuffix,
  );
  verify(
    sharedRequest.first['role'] == 'system' &&
        (sharedRequest.first['content'] as String).contains(sharedSuffix) &&
        (sharedRequest.last['content'] as String).contains('改个小按钮'),
    'final isolated request carries the same selected memory block',
  );
  verify(
    memoryDispatchQuery([
          {'role': 'assistant', 'content': 'older answer'},
          {'role': 'user', 'content': 'older user'},
          {
            'role': 'user',
            'content': [
              {'type': 'text', 'text': '当前'},
              {'type': 'image_url', 'image_url': 'ignored'},
              {'type': 'text', 'text': '问题'},
            ],
          },
        ]) ==
        '当前问题',
    'dispatch query uses only the latest user text parts',
  );

  // User correction and exception survive later synthesis attempts.
  final activeClaim = recalled.claims.first;
  final corrected = await engine().correctClaim(
    assistantId: 'A',
    claimId: activeClaim.id,
    expectedRevision: activeClaim.revision,
    exceptions: const ['复杂解析且成本值得时优先成熟库'],
  );
  verify(
    corrected.status == MemoryEngineControlStatus.applied,
    'user correction with exception applies',
  );
  recalled = await engine().recall(
    assistantId: 'A',
    stream: 'a1',
    purpose: MemoryEnginePurpose.preview,
  );
  verify(
    recalled.claims.length == 1 &&
        recalled.claims.first.userCorrected &&
        recalled.claims.first.exceptions.single.contains('成熟库'),
    'user-corrected claim keeps its exception',
  );
  model.responses.add(claimJson(observation));
  verify(
    await engine().consolidateClaims(assistantId: 'A', generate: model.call) ==
        MemoryConsolidationOutcome.applied,
    'model re-proposal after correction is consumed',
  );
  recalled = await engine().recall(
    assistantId: 'A',
    stream: 'a1',
    purpose: MemoryEnginePurpose.preview,
  );
  verify(
    recalled.claims.length == 1 &&
        recalled.claims.first.userCorrected &&
        recalled.claims.first.exceptions.single.contains('成熟库'),
    'correction boundary blocks recreating the old unqualified claim',
  );

  // Excluding one supporting source hides the claim immediately and cascades.
  final forgetEngine = engine();
  final preview = await forgetEngine.previewForget(
    assistantId: 'A',
    targets: const [
      MemoryEngineExclusionTarget(stream: 'a3', messageId: 'a3-u0'),
    ],
  );
  verify(
    preview.allowed &&
        preview.previewImpact.removesRuleCount == 1 &&
        preview.previewImpact.factCount == 1,
    'exclusion preview counts dependent claims',
  );
  verify(
    (await forgetEngine.confirmForget(preview)) != null,
    'forget confirmation applies',
  );
  recalled = await engine().recall(
    assistantId: 'A',
    stream: 'a1',
    purpose: MemoryEnginePurpose.preview,
  );
  verify(
    recalled.claims.isEmpty && recalled.facts.isEmpty,
    'excluded source hides fact and dependent claim immediately',
  );

  // Deleting one supporting source also hides the claim before regeneration.
  await db.close();
  db = await open();
  store = MemoryWriterSqliteStore(db);
  for (final entry in [
    ('b1', '整理一下项目目录结构'),
    ('b2', '写一个导出脚本'),
    ('b3', '做离线解析工具'),
  ]) {
    await addConversation(db, entry.$1, owner: 'D');
    await addTurn(db, entry.$1, 0, entry.$2);
    verify(
      await extract(
            store,
            clock,
            entry.$1,
            '${entry.$1}-a0',
            '偏好现有项目小改动',
            owner: 'D',
          ) ==
          WriterTaskOutcome.done,
      'R4 deletion cycle fact ${entry.$1}',
    );
  }
  final model2 = ScriptedModel()
    ..responses.add(claimJson('偏好现有项目小改动', refs: ['f1']));
  verify(
    await engine().consolidateClaims(assistantId: 'D', generate: model2.call) ==
        MemoryConsolidationOutcome.applied,
    'deletion cycle claim applied',
  );
  verify(
    (await engine().recall(
          assistantId: 'D',
          stream: 'b1',
          purpose: MemoryEnginePurpose.preview,
        )).claims.length ==
        1,
    'deletion cycle claim active',
  );
  await db.customStatement(
    'DELETE FROM message_part_rows WHERE revision_id=?',
    ['b3-u0'],
  );
  verify(
    (await engine().recall(
      assistantId: 'D',
      stream: 'b1',
      purpose: MemoryEnginePurpose.preview,
    )).claims.isEmpty,
    'deleting one source hides the claim without waiting for synthesis',
  );

  // Repeating one event in three independent chats never crosses the gate.
  await db.close();
  db = await open();
  store = MemoryWriterSqliteStore(db);
  for (final copy in ['cp1', 'cp2', 'cp3']) {
    await addConversation(db, copy, owner: 'C');
    await addTurn(db, copy, 0, '修复同一个崩溃问题');
    verify(
      await extract(
            store,
            clock,
            copy,
            '$copy-a0',
            '修这个故障优先查已有日志',
            owner: 'C',
          ) ==
          WriterTaskOutcome.done,
      'R4 repeat fact $copy',
    );
  }
  final copyModel = ScriptedModel()
    ..responses.add(claimJson('修这个故障优先查已有日志', refs: ['f1']));
  verify(
    await engine().consolidateClaims(
          assistantId: 'C',
          generate: copyModel.call,
        ) ==
        MemoryConsolidationOutcome.applied,
    'repeat claim draft consumed and rejected',
  );
  verify(
    (await engine().recall(
      assistantId: 'C',
      stream: 'cp1',
      purpose: MemoryEnginePurpose.preview,
    )).claims.isEmpty,
    'three chats repeating one pasted task stay below the independent gate',
  );
  final copyFact = (await engine().recall(
    assistantId: 'C',
    stream: 'cp1',
    purpose: MemoryEnginePurpose.preview,
  )).facts;
  verify(
    copyFact.length == 1 && copyFact.first.refs.length == 3,
    'repeated facts merged with three roots but one event text',
  );

  // Rebuild: batches, isolated drafts, failure keeps old, resume, stale swap.
  await db.close();
  db = await open();
  store = MemoryWriterSqliteStore(db);
  for (var i = 1; i <= 8; i++) {
    final stream = 'r$i';
    await addConversation(db, stream, owner: 'E');
    await addTurn(db, stream, 0, '独立要求编号 $i 的规则');
    verify(
      await extract(
            store,
            clock,
            stream,
            '$stream-a0',
            '规则$i：回答先给要点',
            owner: 'E',
            kind: 'instruction',
          ) ==
          WriterTaskOutcome.done,
      'R4 rebuild fact $i',
    );
  }
  final rebuildModel = ScriptedModel()
    ..responses.add(claimJson('规则一优先', type: 'rule', when: '', refs: ['f1']))
    ..responses.add(claimJson('规则七优先', type: 'rule', when: '', refs: ['f1']));
  verify(
    await engine().consolidateClaims(
              assistantId: 'E',
              generate: rebuildModel.call,
              rebuild: true,
              force: true,
            ) ==
            MemoryConsolidationOutcome.applied &&
        rebuildModel.calls == 2,
    'full rebuild runs two batches and swaps atomically',
  );
  recalled = await engine().recall(
    assistantId: 'E',
    stream: 'r1',
    purpose: MemoryEnginePurpose.preview,
  );
  verify(
    recalled.claims.map((claim) => claim.statement).toSet().containsAll({
      '规则一优先',
      '规则七优先',
    }),
    'rebuilt claims become visible only after commit',
  );
  verify(
    (await store.readClaimRebuildState('E')).completed.isEmpty,
    'committed rebuild clears draft state',
  );
  await addConversation(db, 'r9', owner: 'E');
  await addTurn(db, 'r9', 0, '独立要求编号 9 的规则');
  verify(
    await extract(
          store,
          clock,
          'r9',
          'r9-a0',
          '规则九：回答先给要点',
          owner: 'E',
          kind: 'instruction',
        ) ==
        WriterTaskOutcome.done,
    'R4 rebuild ninth fact',
  );
  final failingModel = ScriptedModel()
    ..responses.add(claimJson('新结论一', type: 'rule', when: '', refs: ['f1']))
    ..responses.add(claimJson('新结论九', type: 'rule', when: '', refs: ['f1']));
  failingModel.failCalls.add(1);
  verify(
    await engine().consolidateClaims(
          assistantId: 'E',
          generate: failingModel.call,
          rebuild: true,
          force: true,
        ) ==
        MemoryConsolidationOutcome.failed,
    'rebuild failure is reported',
  );
  recalled = await engine().recall(
    assistantId: 'E',
    stream: 'r1',
    purpose: MemoryEnginePurpose.preview,
  );
  verify(
    recalled.claims.map((claim) => claim.statement).toSet().containsAll({
          '规则一优先',
          '规则七优先',
        }) &&
        !recalled.claims.any((claim) => claim.statement == '新结论一'),
    'failed rebuild keeps old valid claims and hides drafts',
  );
  final halfState = await store.readClaimRebuildState('E');
  verify(
    halfState.completed.length == 1 && halfState.drafts.length == 1,
    'interrupted rebuild resumes from isolated draft',
  );
  final resumeModel = ScriptedModel()
    ..responses.add(claimJson('新结论九', type: 'rule', when: '', refs: ['f1']));
  verify(
    await engine().consolidateClaims(
              assistantId: 'E',
              generate: resumeModel.call,
              rebuild: true,
              force: true,
            ) ==
            MemoryConsolidationOutcome.applied &&
        resumeModel.calls == 1,
    'resume only calls the missing batch',
  );
  recalled = await engine().recall(
    assistantId: 'E',
    stream: 'r1',
    purpose: MemoryEnginePurpose.preview,
  );
  verify(
    recalled.claims.map((claim) => claim.statement).toSet().containsAll({
      '新结论一',
      '新结论九',
    }),
    'resumed rebuild swaps the complete draft set',
  );
  // Snapshot change invalidates a pending rebuild.
  final input = await store.readConsolidationInput(
    assistantId: 'E',
    now: clock,
    permissions: _permissions(assistant: 'E'),
  );
  await store.startClaimRebuild(
    assistantId: 'E',
    snapshot: input.snapshot,
    totalBatches: 1,
  );
  await store.writeClaimRebuildBatch(
    assistantId: 'E',
    snapshot: input.snapshot,
    batch: 0,
    drafts: [
      MemoryClaimDraft(
        type: MemoryClaimType.rule,
        statement: '将被丢弃的草稿',
        when: '',
        exceptions: const [],
        refs: [input.facts.first.fact.id],
        until: null,
      ),
    ],
  );
  await addConversation(db, 'r10', owner: 'E');
  await addTurn(db, 'r10', 0, '独立要求编号 10 的规则');
  verify(
    await extract(
          store,
          clock,
          'r10',
          'r10-a0',
          '规则十：回答先给要点',
          owner: 'E',
          kind: 'instruction',
        ) ==
        WriterTaskOutcome.done,
    'snapshot change fact',
  );
  verify(
    await store.commitClaimRebuild(
          assistantId: 'E',
          now: clock,
          snapshot: input.snapshot,
        ) ==
        MemoryConsolidationOutcome.stale,
    'changed snapshot rejects stale rebuild swap',
  );
  recalled = await engine().recall(
    assistantId: 'E',
    stream: 'r1',
    purpose: MemoryEnginePurpose.preview,
  );
  verify(
    recalled.claims.any((claim) => claim.statement == '新结论一') &&
        !recalled.claims.any((claim) => claim.statement == '将被丢弃的草稿'),
    'stale drafts never replace current claims',
  );

  // Denied permission and clear-automatic behavior.
  permissions = _permissions(auto: false);
  final deniedCalls = model2.calls;
  verify(
    await engine().consolidateClaims(assistantId: 'E', generate: model2.call) ==
            MemoryConsolidationOutcome.denied &&
        model2.calls == deniedCalls,
    'auto-learning disabled denies consolidation without a model call',
  );
  permissions = _permissions();
  verify(
    (await engine().clearAutomatic('E')).status ==
        MemoryEngineControlStatus.applied,
    'clear automatic applies',
  );
  recalled = await engine().recall(
    assistantId: 'E',
    stream: 'r1',
    purpose: MemoryEnginePurpose.preview,
  );
  verify(
    recalled.claims.isEmpty && recalled.facts.isEmpty,
    'clear automatic removes facts and claims',
  );

  // Review fixes: corrupt task rows are revoked instead of stalling the queue.
  await db.customStatement(
    'INSERT INTO chat_storage_meta_rows(key,value) VALUES(?,?)',
    [
      'memory.writer.v1.task.corrupt',
      jsonEncode({'v': 1, 'state': 'pending', 'due': -100, 'stream': 5}),
    ],
  );
  verify(
    await store.claim(clock) == null,
    'corrupt task row does not stall claim',
  );
  final corruptRow = await db
      .customSelect(
        'SELECT value FROM chat_storage_meta_rows WHERE key=?',
        variables: [Variable<String>('memory.writer.v1.task.corrupt')],
      )
      .getSingleOrNull();
  final corruptValue = corruptRow == null
      ? null
      : jsonDecode(corruptRow.read<String>('value')) as Map;
  verify(
    corruptValue != null &&
        corruptValue['state'] == 'revoked' &&
        corruptValue['reason'] == 'invalid_task',
    'corrupt task row is revoked with a reason',
  );

  // Review fixes: clearing pins the conversation end as a new learning
  // boundary so replies to older turns cannot re-extract cleared messages.
  await addConversation(db, 'cbtest');
  await addTurn(db, 'cbtest', 0, '清空前的一条用户消息', answerId: 'cbtest-a0');
  await store.observeCompleted(
    stream: 'cbtest',
    assistant: 'A',
    assistantMessage: 'cbtest-a0',
    generation: 0,
    stillAllowed: () => true,
  );
  await store.clearAutomatic(assistantId: 'A', now: clock);
  await store.observeCompleted(
    stream: 'cbtest',
    assistant: 'A',
    assistantMessage: 'cbtest-a0',
    generation: 0,
    stillAllowed: () => true,
  );
  final boundaryKey =
      'memory.engine.v1.boundary.'
      '${base64Url.encode(utf8.encode('cbtest'))}';
  final boundary = await db
      .customSelect(
        'SELECT value FROM chat_storage_meta_rows WHERE key=?',
        variables: [Variable<String>(boundaryKey)],
      )
      .getSingleOrNull();
  verify(
    boundary != null &&
        (jsonDecode(boundary.read<String>('value')) as Map)['position'] == 1,
    'clear automatic records the conversation end boundary',
  );
  final clearedTask = await db
      .customSelect(
        'SELECT value FROM chat_storage_meta_rows WHERE key=?',
        variables: [
          Variable<String>(
            'memory.writer.v1.task.${base64Url.encode(utf8.encode('cbtest'))}',
          ),
        ],
      )
      .getSingleOrNull();
  verify(
    clearedTask != null &&
        (jsonDecode(clearedTask.read<String>('value')) as Map)['start'] == 1,
    'new tasks start at or after the clear boundary',
  );
  // Leave no pending task behind for the shared in-process bridge database.
  await store.clearAutomatic(assistantId: 'A', now: clock);

  // Review fixes: an explicit unknown-origin marker never counts as an
  // independent local source.
  await addConversation(db, 'unkorigin');
  await db.customStatement(
    'INSERT INTO message_rows(id,conversation_id,role,timestamp,message_order,is_streaming,extras_json) VALUES(?,?,?,?,?,?,?)',
    [
      'unkorigin-u0',
      'unkorigin',
      'user',
      1,
      0,
      0,
      jsonEncode({
        'memoryOrigin': {'unknown': 1},
      }),
    ],
  );
  await db.customStatement(
    "INSERT INTO message_part_rows(conversation_id,revision_id,ordinal,kind,payload,created_at,updated_at) VALUES(?,?,0,'text',?,1,1)",
    ['unkorigin', 'unkorigin-u0', '未知来源的消息正文'],
  );
  await MessageTimelineIndex(db).ensureConversation('unkorigin');
  await putFactRow(
    db,
    assistant: 'A',
    kind: 'observation',
    text: '未知来源的证据不应被信任',
    stream: 'unkorigin',
    messageId: 'unkorigin-u0',
    stamp: sourceStamp(
      id: 'unkorigin-u0',
      rev: 1,
      partRev: 1,
      partId: 1,
      body: '未知来源的消息正文',
    ),
  );
  final unknownFacts = await store.readEngineFacts(
    assistantId: 'A',
    now: clock,
    permissions: _permissions(),
    purpose: MemoryEnginePurpose.preview,
  );
  verify(
    unknownFacts.usable.every((fact) => fact.text != '未知来源的证据不应被信任'),
    'unknown-origin copied message is not accepted as evidence',
  );

  // Review fixes: an explicit writer correction atomically retires the
  // targeted active fact and dependent automatic claims, and blocks
  // re-extraction of the old statement.
  await addConversation(db, 'corr', owner: 'C');
  await addTurn(db, 'corr', 0, '默认使用旧规则', owner: 'C');
  verify(
    await extract(
          store,
          clock,
          'corr',
          'corr-a0',
          '旧规则C',
          owner: 'C',
          kind: 'instruction',
        ) ==
        WriterTaskOutcome.done,
    'correction baseline fact committed',
  );
  verify(
    await engine().consolidateClaims(
          assistantId: 'C',
          generate: (_) async => jsonEncode({
            'claims': [
              {
                'type': 'rule',
                'statement': '旧规则C',
                'when': '',
                'exceptions': [],
                'refs': ['f1'],
                'until': null,
              },
            ],
          }),
        ) ==
        MemoryConsolidationOutcome.applied,
    'correction baseline claim consolidated',
  );
  final beforeCorrection = await engine().recall(
    assistantId: 'C',
    stream: 'corr',
    purpose: MemoryEnginePurpose.toolRead,
  );
  verify(
    beforeCorrection.facts.any((fact) => fact.text == '旧规则C') &&
        beforeCorrection.claims.any((claim) => claim.statement == '旧规则C'),
    'correction baseline is visible before correction',
  );
  await addTurn(db, 'corr', 10, '更正：以后使用新规则D', owner: 'C');
  verify(
    await extract(
          store,
          clock,
          'corr',
          'corr-a10',
          '新规则D',
          owner: 'C',
          kind: 'correction',
          replaces: '旧规则C',
        ) ==
        WriterTaskOutcome.done,
    'writer correction commits atomically',
  );
  final afterCorrection = await engine().recall(
    assistantId: 'C',
    stream: 'corr',
    purpose: MemoryEnginePurpose.toolRead,
  );
  verify(
    afterCorrection.facts.any(
          (fact) => fact.text == '新规则D' && fact.kind == 'instruction',
        ) &&
        afterCorrection.facts.every((fact) => fact.text != '旧规则C') &&
        afterCorrection.claims.every((claim) => claim.statement != '旧规则C'),
    'writer correction retires target fact and dependent claim',
  );
  final correctedFactRows = await db
      .customSelect(
        'SELECT value FROM chat_storage_meta_rows WHERE key GLOB ?',
        variables: [Variable<String>('memory.writer.v1.fact.*')],
      )
      .get();
  verify(
    correctedFactRows.every(
      (row) => !row.read<String>('value').contains('旧规则C'),
    ),
    'superseded fact text scrubbed from fact storage',
  );
  await addTurn(db, 'corr', 20, '再按旧规则处理', owner: 'C');
  verify(
    await extract(
          store,
          clock,
          'corr',
          'corr-a20',
          '旧规则C',
          owner: 'C',
          kind: 'instruction',
        ) ==
        WriterTaskOutcome.done,
    'corrected old statement stays suppressed',
  );
  final afterReplay = await engine().recall(
    assistantId: 'C',
    stream: 'corr',
    purpose: MemoryEnginePurpose.toolRead,
  );
  verify(
    afterReplay.facts.every((fact) => fact.text != '旧规则C') &&
        afterReplay.claims.every((claim) => claim.statement != '旧规则C'),
    'old statement does not resurrect after correction',
  );

  // Review fixes: synthesis prompt carries current time and offset.
  verify(
    buildMemoryClaimPrompt(
      facts: const [],
      existingClaims: const [],
      focusRefs: const {},
      now: clock,
    ).contains('Current time: 2026-12-19T02:00:00.000Z'),
    'claim prompt includes current time context',
  );
}

MemoryEnginePermissions _forAssistant(
  MemoryEnginePermissions p,
  String assistantId,
) => MemoryEnginePermissions(
  assistantId: assistantId,
  memoryEnabled: p.memoryEnabled,
  autoLearnEnabled: p.autoLearnEnabled,
  profileEnabled: p.profileEnabled,
  historyEnabled: p.historyEnabled,
  summaryEnabled: p.summaryEnabled,
  globalReadEnabled: p.globalReadEnabled,
  globalWriteEnabled: p.globalWriteEnabled,
  temporary: p.temporary,
);

/// R5: recent continuity sources, coreference selection, cache expiry and the
/// bounded-read performance matrix.
Future<void> memoryEngineR5Scenarios(
  Future<AppDatabase> Function() open,
) async {
  final db = await open();
  final store = MemoryWriterSqliteStore(db);
  final clock = DateTime.utc(2026, 12, 19, 3);
  var permissions = _permissions();
  MemoryEngine engine() => MemoryEngine(
    store: store,
    manual: FakeManualPort(),
    now: () => clock,
    permissionsFor: (assistantId, stream) {
      if (assistantId != 'A') {
        return MemoryEnginePermissions(assistantId: assistantId);
      }
      return stream == 'temp' ? _permissions(temporary: true) : permissions;
    },
  );
  final nowMicros = clock.microsecondsSinceEpoch;
  await addConversation(db, 'wcur', updatedAt: nowMicros);
  await addTurn(db, 'wcur', 0, '当前问题', answerId: 'cur-a0');
  await addConversation(
    db,
    'wr1',
    updatedAt: nowMicros - const Duration(hours: 1).inMicroseconds,
    title: '日历同步',
    summary: '日历同步先用本地缓存',
    summarizedCount: 2,
  );
  await addActivityTurn(
    db,
    'wr1',
    0,
    '我们决定日历同步先用本地缓存方案。第二步再做冲突合并。',
    '好的',
    nowMicros,
  );
  // Excluded sources: older than 7 days, temporary, other assistant, removed
  // activity and a code-only conversation.
  await addConversation(
    db,
    'wold',
    updatedAt: nowMicros - const Duration(days: 8).inMicroseconds,
  );
  await addActivityTurn(db, 'wold', 0, '很久以前决定的事', 'ok', nowMicros);
  await addConversation(
    db,
    'wtemp',
    updatedAt: nowMicros - const Duration(minutes: 5).inMicroseconds,
  );
  await addActivityTurn(db, 'wtemp', 0, '临时会话里决定的事', 'ok', nowMicros);
  await addConversation(
    db,
    'wother',
    owner: 'B',
    updatedAt: nowMicros - const Duration(minutes: 6).inMicroseconds,
  );
  await addActivityTurn(db, 'wother', 0, '另一个助手的决定', 'ok', nowMicros);
  await addConversation(
    db,
    'wgone',
    updatedAt: nowMicros - const Duration(minutes: 7).inMicroseconds,
  );
  await addActivityTurn(db, 'wgone', 0, '已经被移除的活动决定', 'ok', nowMicros);
  await store.removeActivity(stream: 'wgone', assistantId: 'A', now: clock);
  await addConversation(
    db,
    'wcode',
    updatedAt: nowMicros - const Duration(minutes: 8).inMicroseconds,
  );
  await addActivityTurn(
    db,
    'wcode',
    0,
    '```bash\ncurl https://example\n```\npassword: hunter2\nERROR failed',
    'ok',
    nowMicros,
  );
  final candidates = await store.readRecentContinuity(
    assistantId: 'A',
    currentStream: 'wcur',
    now: clock,
    permissions: permissions,
    temporaryStreams: {'wtemp'},
  );
  verify(
    candidates.map((item) => item.stream).toSet().containsAll({'wr1'}) &&
        candidates.length == 1,
    'continuity source excludes old, temporary, other owner, removed and code-only chats',
  );
  final generic = await engine().recallInstructionDefaults(
    'A',
    MemoryEnginePurpose.preview,
    stream: 'wcur',
    query: '刚才那个决定是什么',
    temporaryStreams: {'wtemp'},
  );
  verify(
    generic.any((item) => item.contains('日历同步先用本地缓存方案')) &&
        generic.every((item) => !item.contains('很久以前')) &&
        generic.every((item) => !item.contains('临时会话里')),
    'generic continuation picks the single allowed recent decision',
  );
  final summaryAllowed = await engine().recallInstructionDefaults(
    'A',
    MemoryEnginePurpose.preview,
    stream: 'wcur',
    query: '日历同步用什么方案',
    temporaryStreams: {'wtemp'},
  );
  verify(
    summaryAllowed.any((item) => item.contains('日历同步先用本地缓存')),
    'allowed processed summary joins the selected continuity',
  );
  permissions = _permissions(summary: false);
  final summaryDenied = await store.readRecentContinuity(
    assistantId: 'A',
    currentStream: 'wcur',
    now: clock,
    permissions: permissions,
  );
  verify(
    summaryDenied.every((item) => item.summary == null),
    'summary switch off removes summary from continuity',
  );
  permissions = _permissions();

  // A second similarly recent conversation creates ambiguity.
  await addConversation(
    db,
    'wr2',
    updatedAt: nowMicros - const Duration(minutes: 30).inMicroseconds,
    title: '导出格式',
  );
  await addActivityTurn(db, 'wr2', 0, '决定：导出格式采用 Markdown。', '好的', nowMicros);
  final ambiguous = await engine().recallInstructionDefaults(
    'A',
    MemoryEnginePurpose.preview,
    stream: 'wcur',
    query: '刚才那个决定是什么',
    temporaryStreams: {'wtemp'},
  );
  verify(
    ambiguous.any((item) => item.contains('Ask the user briefly')) &&
        ambiguous.every((item) => !item.contains('日历同步先用本地缓存方案')) &&
        ambiguous.every((item) => !item.contains('Markdown')),
    'ambiguous continuation asks for clarification without leaking either chat',
  );
  final explicit = await engine().recallInstructionDefaults(
    'A',
    MemoryEnginePurpose.preview,
    stream: 'wcur',
    query: '刚才那个关于导出格式的决定是什么',
    temporaryStreams: {'wtemp'},
  );
  verify(
    explicit.any((item) => item.contains('Markdown')) &&
        explicit.every((item) => !item.contains('日历同步先用本地缓存方案')),
    'explicit topic returns only the relevant recent conversation',
  );
  final switched = await engine().recallInstructionDefaults(
    'A',
    MemoryEnginePurpose.preview,
    stream: 'wcur',
    query: '换个话题，刚才那个决定不重要，讲讲海洋',
    temporaryStreams: {'wtemp'},
  );
  verify(
    switched.every(
      (item) => !item.contains('Markdown') && !item.contains('日历同步先用本地缓存方案'),
    ),
    'explicit topic change overrides weak continuation',
  );
  final unrelated = await engine().recallInstructionDefaults(
    'A',
    MemoryEnginePurpose.preview,
    stream: 'wcur',
    query: '海洋里怎么游泳',
    temporaryStreams: {'wtemp'},
  );
  verify(unrelated.isEmpty, 'unrelated question receives zero memory items');

  // Cache expiry: time, permission, source edit and mutation epoch.
  await db.close();
  final cacheDb = await open();
  final cacheStore = MemoryWriterSqliteStore(cacheDb);
  var cacheClock = DateTime.utc(2026, 12, 19, 3);
  var cachePermissions = _permissions();
  MemoryEngine cacheEngine() => MemoryEngine(
    store: cacheStore,
    manual: FakeManualPort(),
    now: () => cacheClock,
    permissionsFor: (assistantId, stream) {
      if (assistantId != 'F') {
        return MemoryEnginePermissions(assistantId: assistantId);
      }
      return _forAssistant(cachePermissions, 'F');
    },
  );
  await addConversation(cacheDb, 'f1', owner: 'F');
  await addTurn(cacheDb, 'f1', 0, '部署脚本统一使用 Makefile 管理');
  verify(
    await extract(
          cacheStore,
          cacheClock,
          'f1',
          'f1-a0',
          '部署脚本统一使用 Makefile',
          owner: 'F',
          kind: 'observation',
        ) ==
        WriterTaskOutcome.done,
    'cache scenario fact committed',
  );
  // Add an expiring fact with an explicit until timestamp.
  await addConversation(cacheDb, 'f2', owner: 'F');
  await addTurn(cacheDb, 'f2', 0, '这次发布临时冻结到四点');
  verify(
    await extractUntil(
          cacheStore,
          cacheClock,
          'f2',
          'f2-a0',
          '发布冻结持续到四点结束',
          owner: 'F',
          until: '2026-12-19T04:00:00Z',
        ) ==
        WriterTaskOutcome.done,
    'expiring fact committed',
  );
  final ce = cacheEngine();
  final query = '部署脚本和发布冻结怎么安排';
  final first = await ce.recallInstructionDefaults(
    'F',
    MemoryEnginePurpose.preview,
    stream: 'wcur',
    query: query,
    budgetTokens: 200,
  );
  verify(
    first.any((item) => item.contains('Makefile')) &&
        first.any((item) => item.contains('四点结束')),
    'cache scenario returns relevant facts',
  );
  verify(
    ce.selectionCacheHits == 0 && ce.selectionCacheMisses == 1,
    'first selection is a cache miss',
  );
  final second = await ce.recallInstructionDefaults(
    'F',
    MemoryEnginePurpose.preview,
    stream: 'wcur',
    query: query,
    budgetTokens: 200,
  );
  verify(
    second.length == first.length &&
        ce.selectionCacheHits == 1 &&
        ce.selectionCacheMisses == 1,
    'same request and unchanged dependencies hit the selection cache',
  );
  cacheClock = DateTime.utc(2026, 12, 19, 4);
  final expired = await ce.recallInstructionDefaults(
    'F',
    MemoryEnginePurpose.preview,
    stream: 'wcur',
    query: query,
    budgetTokens: 200,
  );
  verify(
    expired.every((item) => !item.contains('四点结束')) &&
        expired.any((item) => item.contains('Makefile')) &&
        ce.selectionCacheMisses == 2,
    'earliest expiry invalidates cached selection at the exact boundary',
  );
  cachePermissions = _permissions(history: false);
  await ce.recallInstructionDefaults(
    'F',
    MemoryEnginePurpose.preview,
    stream: 'wcur',
    query: query,
    budgetTokens: 200,
  );
  verify(
    ce.selectionCacheMisses == 3,
    'permission change misses the selection cache',
  );
  cachePermissions = _permissions();
  await cacheDb.customStatement(
    "UPDATE message_part_rows SET payload=?, updated_at=2 WHERE revision_id=?",
    ['部署脚本改用 Bazel 管理', 'f1-u0'],
  );
  final edited = await ce.recallInstructionDefaults(
    'F',
    MemoryEnginePurpose.preview,
    stream: 'wcur',
    query: query,
    budgetTokens: 200,
  );
  verify(
    edited.every((item) => !item.contains('Makefile')),
    'source edit invalidates cached selection and hides stale fact',
  );

  // Bounded-read performance matrix across fact table sizes.
  for (final count in [0, 100, 1000, 10000]) {
    final perfDb = await open();
    final perfStore = MemoryWriterSqliteStore(perfDb);
    final owner = 'P$count';
    final stream = 'perf$count';
    final userId = '$stream-u';
    final body = 'perf source body';
    await addConversation(
      perfDb,
      stream,
      owner: owner,
      updatedAt: DateTime.utc(2026, 12, 19).microsecondsSinceEpoch,
    );
    await perfDb.customStatement(
      'INSERT INTO message_rows(id,conversation_id,role,timestamp,message_order,is_streaming,extras_json) VALUES(?,?,?,?,?,?,?)',
      [userId, stream, 'user', 1, 0, 0, '{}'],
    );
    await perfDb.customStatement(
      "INSERT INTO message_part_rows(conversation_id,revision_id,ordinal,kind,payload,created_at,updated_at) VALUES(?,?,0,'text',?,1,1)",
      [stream, userId, body],
    );
    await MessageTimelineIndex(perfDb).ensureConversation(stream);
    final part = await perfDb
        .customSelect(
          'SELECT p.part_id AS pid, p.updated_at AS prev, COALESCE(m.updated_at,m.timestamp) AS rev '
          'FROM message_part_rows p JOIN message_rows m ON m.id=p.revision_id '
          'WHERE p.revision_id=? AND p.ordinal=0',
          variables: [Variable<String>(userId)],
        )
        .getSingleOrNull();
    verify(part != null, 'perf source part exists');
    final stamp = sourceStamp(
      id: userId,
      rev: part!.read<int>('rev'),
      partRev: part.read<int>('prev'),
      partId: part.read<int>('pid'),
      body: body,
    );
    final b64Owner = base64Url.encode(utf8.encode(owner));
    final insertWatch = Stopwatch()..start();
    for (var start = 0; start < count; start += 200) {
      final end = start + 200 > count ? count : start + 200;
      final sql = StringBuffer(
        'INSERT OR REPLACE INTO chat_storage_meta_rows(key,value) VALUES ',
      );
      final args = <Object?>[];
      for (var i = start; i < end; i++) {
        if (i > start) sql.write(',');
        sql.write('(?,?)');
        final text = 'perf fact number $i for bounded scan';
        final digest = sha256
            .convert(utf8.encode(jsonEncode(['observation', text, null])))
            .toString();
        args.add('memory.writer.v1.fact.$b64Owner.$digest');
        args.add(
          jsonEncode({
            'v': 1,
            'kind': 'observation',
            'text': text,
            'refs': [
              [stream, userId, stamp],
            ],
            'until': null,
            'assistant': owner,
            'status': 'active',
            'revision': 1,
          }),
        );
      }
      await perfDb.customStatement(sql.toString(), args);
    }
    insertWatch.stop();
    final watch = Stopwatch()..start();
    final read = await perfStore.readEngineFacts(
      assistantId: owner,
      now: DateTime.utc(2026, 12, 19, 3),
      permissions: _permissions(assistant: owner),
      purpose: MemoryEnginePurpose.recall,
      limit: 64,
    );
    watch.stop();
    // Keep benchmark timings visible to the standalone scenario runner.
    // ignore: avoid_print
    print(
      'PERF facts=$count rows=${read.rowsRead} pages=${read.pages} '
      'usable=${read.usable.length} truncated=${read.truncated} '
      'insertMs=${insertWatch.elapsedMilliseconds} '
      'localMs=${watch.elapsedMilliseconds}',
    );
    verify(
      read.usable.length == (count < 64 ? count : 64),
      'perf usable count for $count',
    );
    verify(
      read.rowsRead <= 512 && read.pages <= 4,
      'perf read stays bounded for $count facts',
    );
    if (count == 0) {
      verify(
        read.rowsRead == 0 && read.pages == 0,
        'empty fact scan reads zero',
      );
    } else {
      verify(
        read.rowsRead <= 128 && read.pages == 1,
        'active facts stop at the requested limit for $count',
      );
    }
    await perfDb.close();
  }
}

/// Helper mirroring the writer extraction with an explicit expiry date.
Future<WriterTaskOutcome?> extractUntil(
  MemoryWriterSqliteStore store,
  DateTime clock,
  String stream,
  String answerId,
  String text, {
  String owner = 'A',
  required String until,
  int generation = 0,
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
        'items': [
          {
            'kind': 'observation',
            'text': text,
            'sources': ['u1'],
            'until': until,
          },
        ],
        'activity': null,
      });
    },
    permitsText: isR2WriterSafeText,
    now: () => clock,
  );
  final outcome = await worker.step();
  verify(calls == 1, 'writer called once for $stream');
  return outcome;
}
