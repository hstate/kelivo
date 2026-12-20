import 'dart:async';
import 'dart:convert';

import 'package:Kelivo/core/database/app_database.dart';
import 'package:Kelivo/core/database/memory_writer_sqlite_store.dart';
import 'package:Kelivo/core/database/memory_runtime_keys.dart';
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
import 'package:Kelivo/core/services/memory/memory_legacy_guard.dart';
import 'package:Kelivo/core/services/memory/memory_relevance.dart';
import 'package:Kelivo/core/services/memory/isolated_writer_request.dart';
import 'package:Kelivo/core/services/memory/memory_writer_worker.dart';
import 'package:drift/drift.dart';
import 'package:crypto/crypto.dart';

void verify(bool condition, String name) {
  if (!condition) throw StateError('failed: $name');
}

final class FakeManualPort
    implements MemoryManualPort, MemoryManualOperationPort {
  final List<MemoryEntry> entries = [];
  final List<UserProfileField> profile = [];
  DateTime clock = DateTime.utc(2026, 12, 19);
  int _next = 0;

  @override
  Future<MemoryOperationManualEntry> ensureOperationManual({
    required String operationId,
    required MemoryScope scope,
    String? assistantId,
    required MemoryType type,
    required String content,
    required MemorySource source,
  }) async {
    final normalized = MemoryEntry.normalizeContent(content);
    bool sameIdentity(MemoryEntry entry) =>
        entry.status == MemoryStatus.active &&
        entry.source == source &&
        entry.type == type &&
        entry.scope == scope &&
        entry.assistantId == assistantId &&
        MemoryEntry.normalizeContent(entry.content) == normalized;
    for (final entry in entries) {
      if (entry.migrationIds.contains(operationId) &&
          entry.status == MemoryStatus.active) {
        return (entry: entry, owned: sameIdentity(entry));
      }
    }
    for (final entry in entries) {
      if (entry.status == MemoryStatus.active &&
          entry.source == MemorySource.manual &&
          entry.type == type &&
          entry.scope == scope &&
          entry.assistantId == assistantId &&
          MemoryEntry.normalizeContent(entry.content) == normalized) {
        return (entry: entry, owned: false);
      }
    }
    clock = clock.add(const Duration(microseconds: 1));
    final entry = MemoryEntry(
      id: 'manual-${_next++}',
      scope: scope,
      assistantId: assistantId,
      type: type,
      content: content,
      source: source,
      migrationIds: <String>[operationId],
      createdAt: clock,
      updatedAt: clock,
    );
    entries.add(entry);
    return (entry: entry, owned: true);
  }

  @override
  Future<MemoryEntry?> findOperationManual(String operationId) async {
    for (final entry in entries) {
      if (entry.status == MemoryStatus.active &&
          entry.migrationIds.contains(operationId)) {
        return entry;
      }
    }
    return null;
  }

  @override
  Future<bool> removeOperationManual({
    required String operationId,
    required MemoryEntry entry,
  }) async {
    final index = entries.indexWhere((item) => item.id == entry.id);
    if (index == -1 ||
        !entries[index].migrationIds.contains(operationId) ||
        entries[index].updatedAt.microsecondsSinceEpoch !=
            entry.updatedAt.microsecondsSinceEpoch) {
      return false;
    }
    entries.removeAt(index);
    return true;
  }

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
  }) async {
    final index = entries.indexWhere((entry) => entry.id == id);
    if (index == -1 ||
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
    memoryTokens('SmartAdd').containsAll(['smartadd', 'smart', 'add']) &&
        memoryCandidateScore('Smart Add', 'SmartAdd') > 0,
    'CamelCase identifier keeps the full name and buildable word parts',
  );
  verify(
    memoryTokens(
          'MemoryWriterWorker',
        ).containsAll(['memorywriterworker', 'memory', 'writer', 'worker']) &&
        memoryCandidateScore('MemoryWriterWorker', 'Writer Worker') > 0,
    'compound identifiers split without losing the complete token',
  );
  verify(
    memoryEntityTokens('SmartAdd').contains('smartadd') &&
        !memoryEntityTokens('SmartAdd').contains('smart') &&
        !memoryEntityTokens('SmartAdd').contains('add'),
    'ordinary word segments are not promoted into strong entities',
  );
  verify(
    memoryCandidateScore('ListView', 'ListView discussion') > 0 &&
        memoryCandidateScore('what is ListView', 'ListView discussion') > 0,
    'ListView still matches through its complete identifier, never through is',
  );
  verify(
    memoryCandidateScore(
          'https://Kelivo.example/path and 海洋里怎么游泳',
          'Kelivo 整理器使用本地存储',
        ) ==
        0,
    'URL identifier does not manufacture a topic hit',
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
        MemoryConsolidationOutcome.unchanged,
    'one root claim candidates are rejected',
  );
  final oneRootDiag = await engine().claimRebuildDiagnostic(assistantId: 'A');
  verify(
    oneRootDiag?.errorCode == 'candidates_rejected' &&
        oneRootDiag?.rejectedCount == 1,
    'candidate rejection is diagnosed with safe counts',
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
        MemoryConsolidationOutcome.unchanged,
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
  // Preview and dispatch both call the host-request selector. With the same
  // remaining whole-request budget it must return the very same block, and it
  // reports the outcome instead of failing the request.
  final hostMessages = [
    {'role': 'system', 'content': 'assistant instructions'},
    {'role': 'user', 'content': '帮我在现有项目里改个小按钮'},
  ];
  final hostSelection = await selectMemoryBlockForHostRequest(
    engine: engine(),
    assistantId: 'A',
    stream: 'a1',
    hostMessages: hostMessages,
    hostTools: const [],
    estimateInputTokens: (messages, tools) => 0,
    contextWindow: 400 + fallbackMemoryOutputReserve + memoryBudgetSafetyMargin,
    maxTokens: null,
    maxOutput: null,
    temporaryStreams: const {},
  );
  verify(
    hostSelection.outcome == MemoryBlockOutcome.stacked &&
        hostSelection.block == sharedSuffix,
    'host request selector returns the shared block inside its own budget',
  );
  final noBudgetSelection = await selectMemoryBlockForHostRequest(
    engine: engine(),
    assistantId: 'A',
    stream: 'a1',
    hostMessages: hostMessages,
    hostTools: const [],
    estimateInputTokens: (messages, tools) => 1 << 20,
    contextWindow: 400 + fallbackMemoryOutputReserve + memoryBudgetSafetyMargin,
    maxTokens: null,
    maxOutput: null,
    temporaryStreams: const {},
  );
  verify(
    noBudgetSelection.outcome == MemoryBlockOutcome.empty &&
        noBudgetSelection.block.isEmpty,
    'no remaining budget reports empty instead of trimming the host request',
  );
  final stackedHost = stackIsolatedMemoryBlock(
    hostMessages,
    memoryBlock: hostSelection.block,
  );
  verify(
    stackedHost.length == hostMessages.length &&
        stackedHost.first['content'] ==
            'assistant instructions\n\n${hostSelection.block}' &&
        stackedHost.last['content'] == '帮我在现有项目里改个小按钮' &&
        hostMessages.first['content'] == 'assistant instructions',
    'dispatch stacks one block onto the unchanged host request',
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
        MemoryConsolidationOutcome.unchanged,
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
        MemoryConsolidationOutcome.unchanged,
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
  // Explicit cancellation keeps completed batches durable and resumes without
  // redoing them; progress is exposed as content-free counts.
  final cancelModel = ScriptedModel()
    ..responses.add(claimJson('取消批次一', type: 'rule', when: '', refs: ['f1']))
    ..responses.add(claimJson('取消批次二', type: 'rule', when: '', refs: ['f1']));
  var cancelRequested = false;
  final progressSeen = <int>[];
  final cancelledOutcome = await engine().consolidateClaims(
    assistantId: 'E',
    generate: cancelModel.call,
    rebuild: true,
    force: true,
    isCancelled: () => cancelRequested,
    onProgress: (completed, total) {
      progressSeen.add(completed);
      if (completed >= 1) cancelRequested = true;
    },
  );
  verify(
    cancelledOutcome == MemoryConsolidationOutcome.cancelled &&
        cancelModel.calls == 1 &&
        progressSeen.contains(0) &&
        progressSeen.last == 1,
    'cancelled rebuild stops after the completed batch without extra calls',
  );
  final cancelledProgress = await engine().claimRebuildProgress(
    assistantId: 'E',
  );
  verify(
    cancelledProgress.completed == 1 &&
        cancelledProgress.total == 2 &&
        cancelledProgress.inProgress,
    'cancelled rebuild exposes completed and total batch counts',
  );
  recalled = await engine().recall(
    assistantId: 'E',
    stream: 'r1',
    purpose: MemoryEnginePurpose.preview,
  );
  verify(
    recalled.claims.any((claim) => claim.statement == '新结论一') &&
        !recalled.claims.any((claim) => claim.statement == '取消批次一'),
    'cancelled rebuild keeps old valid claims and hides drafts',
  );
  final cancelResumeModel = ScriptedModel()
    ..responses.add(claimJson('取消批次二', type: 'rule', when: '', refs: ['f1']));
  verify(
    await engine().consolidateClaims(
              assistantId: 'E',
              generate: cancelResumeModel.call,
              rebuild: true,
              force: true,
            ) ==
            MemoryConsolidationOutcome.applied &&
        cancelResumeModel.calls == 1,
    'resuming a cancelled rebuild only calls missing batches',
  );
  final afterCancelResume = await engine().recall(
    assistantId: 'E',
    stream: 'r1',
    purpose: MemoryEnginePurpose.preview,
  );
  verify(
    afterCancelResume.claims
            .map((claim) => claim.statement)
            .toSet()
            .containsAll({'取消批次一', '取消批次二'}) &&
        afterCancelResume.claims.any((claim) => claim.statement == '新结论一'),
    'resumed cancelled rebuild commits all batches and retains still-valid old claims',
  );
  // An ineligible rebuild draft fails the batch instead of silently
  // deleting the current valid claims on commit.
  final invalidRebuild = ScriptedModel()
    ..responses.add(
      claimJson('仅凭要求推断出的背景结论', type: 'background', refs: ['f1']),
    );
  verify(
    await engine().consolidateClaims(
              assistantId: 'E',
              generate: invalidRebuild.call,
              rebuild: true,
              force: true,
            ) ==
            MemoryConsolidationOutcome.failed &&
        invalidRebuild.calls == 1,
    'ineligible rebuild draft fails closed before storing a batch',
  );
  recalled = await engine().recall(
    assistantId: 'E',
    stream: 'r1',
    purpose: MemoryEnginePurpose.preview,
  );
  verify(
    recalled.claims.any((claim) => claim.statement == '取消批次一') &&
        !recalled.claims.any((claim) => claim.statement == '仅凭要求推断出的背景结论'),
    'failed rebuild draft keeps existing claims untouched',
  );
  // Snapshot change invalidates a pending rebuild.
  final input = await store.readConsolidationInput(
    assistantId: 'E',
    now: clock,
    permissions: _permissions(assistant: 'E'),
  );
  final limitedInput = await store.readConsolidationInput(
    assistantId: 'E',
    now: clock,
    permissions: _permissions(assistant: 'E'),
    factLimit: 2,
  );
  verify(
    limitedInput.truncated &&
        limitedInput.facts.length == 2 &&
        limitedInput.snapshot == input.snapshot,
    'consolidation snapshot ignores bounded read truncation',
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
    recalled.claims.any((claim) => claim.statement == '取消批次一') &&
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
  verify(
    (await engine().clearAutomatic('E')).status ==
        MemoryEngineControlStatus.applied,
    'clear automatic remains available after auto-learning is disabled',
  );
  permissions = _permissions();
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
  // Deleting the boundary anchor must not let its stale numeric position skip
  // the next new user message.
  await db.customStatement(
    'DELETE FROM message_part_rows WHERE revision_id=?',
    ['cbtest-a0'],
  );
  await db.customStatement('DELETE FROM message_rows WHERE id=?', [
    'cbtest-a0',
  ]);
  await addTurn(db, 'cbtest', 4, '清空并删除锚点后的新消息', answerId: 'cbtest-a4');
  await store.observeCompleted(
    stream: 'cbtest',
    assistant: 'A',
    assistantMessage: 'cbtest-a4',
    generation: 0,
    stillAllowed: () => true,
  );
  final afterAnchorDeleted = await db
      .customSelect(
        'SELECT value FROM chat_storage_meta_rows WHERE key=?',
        variables: [
          Variable<String>(
            'memory.writer.v1.task.${base64Url.encode(utf8.encode('cbtest'))}',
          ),
        ],
      )
      .getSingleOrNull();
  final afterAnchorValue = afterAnchorDeleted == null
      ? null
      : jsonDecode(afterAnchorDeleted.read<String>('value')) as Map;
  verify(
    afterAnchorValue != null &&
        afterAnchorValue['state'] == 'pending' &&
        afterAnchorValue['start'] == 0 &&
        afterAnchorValue['anchor'] == 'cbtest-u0',
    'deleted clear-boundary anchor keeps the next user turn in the window',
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

  // An expired active fact is still part of the stored dependency snapshot
  // on both the producer and consumer sides.
  await addConversation(db, 'expcheck', owner: 'H');
  await addTurn(db, 'expcheck', 0, '历史里已过期的要求');
  verify(
    await extractUntil(
          store,
          clock,
          'expcheck',
          'expcheck-a0',
          '过期观察仍保留在存储快照里',
          owner: 'H',
          until: '2026-12-18T00:00:00Z',
        ) ==
        WriterTaskOutcome.done,
    'expired active fact stored for snapshot regression',
  );
  await addConversation(db, 'expvalid', owner: 'H');
  await addTurn(db, 'expvalid', 0, '独立要求编号 H 的规则');
  verify(
    await extract(
          store,
          clock,
          'expvalid',
          'expvalid-a0',
          '规则H：回答先给要点',
          owner: 'H',
          kind: 'instruction',
        ) ==
        WriterTaskOutcome.done,
    'valid active fact stored for snapshot regression',
  );
  verify(await store.claimsDirty('H'), 'snapshot regression has dirty claims');
  final emptyClaimsModel = ScriptedModel()
    ..responses.add(jsonEncode({'claims': []}));
  verify(
    await engine().consolidateClaims(
              assistantId: 'H',
              generate: emptyClaimsModel.call,
            ) ==
            MemoryConsolidationOutcome.unchanged &&
        !await store.claimsDirty('H'),
    'expired fact does not make the consolidation snapshot stale',
  );
  final hRecall = await engine().recall(
    assistantId: 'H',
    purpose: MemoryEnginePurpose.preview,
  );
  final hFact = hRecall.facts.singleWhere((fact) => fact.text == '规则H：回答先给要点');
  permissions = _permissions(history: false);
  verify(
    (await engine().factSources(assistantId: 'H', factId: hFact.id)).isEmpty,
    'history switch gates source excerpts behind the memory read switch',
  );
  permissions = _permissions();
  verify(
    (await engine().factSources(assistantId: 'H', factId: hFact.id)).isNotEmpty,
    'enabled history still returns fresh accessible source excerpts',
  );
  verify(
    await store.removeActivity(
              stream: 'expcheck',
              assistantId: 'A',
              now: clock,
            ) ==
            0 &&
        !await store.isActivityRemoved('expcheck'),
    'activity removal refuses a conversation owned by another assistant',
  );
  verify(
    await store.removeActivity(
              stream: 'expcheck',
              assistantId: 'H',
              now: clock,
            ) ==
            1 &&
        await store.isActivityRemoved('expcheck'),
    'activity removal writes once for the owning assistant',
  );
  final hForgetEngine = engine();
  final forgetRef = hFact.refs.first;
  final forgetTicket = await hForgetEngine.previewForget(
    assistantId: 'H',
    targets: [
      MemoryEngineExclusionTarget(
        stream: forgetRef.stream,
        messageId: forgetRef.messageId,
      ),
    ],
  );
  verify(
    forgetTicket.allowed &&
        forgetTicket.previewImpact.factCount >= 1 &&
        (await hForgetEngine.confirmForget(forgetTicket)) != null,
    'previewForget and confirmForget exclude an owned source',
  );
  verify(
    (await engine().recall(
      assistantId: 'H',
      purpose: MemoryEnginePurpose.preview,
    )).facts.every((fact) => fact.text != '规则H：回答先给要点'),
    'excluded source fact is hidden immediately after confirmation',
  );

  // A claim is bound to the exact fact revisions it was synthesized from.
  for (final entry in [
    ('ir1', '整理分支一的小改动'),
    ('ir2', '整理分支二的小改动'),
    ('ir3', '整理分支三的小改动'),
  ]) {
    await addConversation(db, entry.$1, owner: 'I');
    await addTurn(db, entry.$1, 0, entry.$2);
    verify(
      await extract(
            store,
            clock,
            entry.$1,
            '${entry.$1}-a0',
            '小改动优先复用现有能力',
            owner: 'I',
            kind: 'observation',
          ) ==
          WriterTaskOutcome.done,
      'claim revision fact ${entry.$1}',
    );
  }
  final revisionModel = ScriptedModel()
    ..responses.add(claimJson('小改动优先复用现有能力', refs: ['f1']));
  verify(
    await engine().consolidateClaims(
          assistantId: 'I',
          generate: revisionModel.call,
        ) ==
        MemoryConsolidationOutcome.applied,
    'claim revision baseline applied',
  );
  verify(
    (await engine().recall(
          assistantId: 'I',
          purpose: MemoryEnginePurpose.preview,
        )).claims.length ==
        1,
    'claim revision baseline visible',
  );
  await addConversation(db, 'ir4', owner: 'I');
  await addTurn(db, 'ir4', 0, '整理分支四补充同一观察');
  verify(
    await extract(
          store,
          clock,
          'ir4',
          'ir4-a0',
          '小改动优先复用现有能力',
          owner: 'I',
          kind: 'observation',
        ) ==
        WriterTaskOutcome.done,
    'same fact evidence accumulates a new revision',
  );
  verify(
    (await engine().recall(
      assistantId: 'I',
      purpose: MemoryEnginePurpose.preview,
    )).claims.isEmpty,
    'changed fact revision hides dependent claim before consolidation',
  );

  // Unresolved corrections become inert review items, never facts or claims.
  await addConversation(db, 'jconv', owner: 'J');
  await addTurn(db, 'jconv', 0, '以后不要再用旧方案');
  verify(
    await extract(
          store,
          clock,
          'jconv',
          'jconv-a0',
          '改用新的构建方案',
          owner: 'J',
          kind: 'correction',
          replaces: '并不存在的旧规则',
        ) ==
        WriterTaskOutcome.done,
    'unresolved correction advances into review instead of looping',
  );
  verify(
    (await engine().pendingReviews(assistantId: 'J')).length == 1 &&
        (await engine().pendingReviews(assistantId: 'J')).single.reason ==
            'unresolved_target',
    'unresolved correction is stored as inert review item',
  );
  verify(
    (await engine().recall(
      assistantId: 'J',
      purpose: MemoryEnginePurpose.preview,
    )).facts.every((fact) => fact.text != '改用新的构建方案'),
    'review candidate is never injected as a fact',
  );
  final reviewId = (await engine().pendingReviews(assistantId: 'J')).single.id;
  verify(
    (await engine().dismissReview(
              assistantId: 'J',
              reviewId: reviewId,
            )).status ==
            MemoryEngineControlStatus.applied &&
        (await engine().pendingReviews(assistantId: 'J')).isEmpty,
    'review item can be dismissed by the user',
  );
  await addConversation(db, 'kconv', owner: 'K');
  await addTurn(db, 'kconv', 0, '以后不用记住这个旧偏好');
  verify(
    await extract(
          store,
          clock,
          'kconv',
          'kconv-a0',
          '请忘掉这个旧偏好',
          owner: 'K',
          kind: 'forget_request',
        ) ==
        WriterTaskOutcome.done,
    'model forget_request is stored for review without advancing as a fact',
  );
  final kReviews = await engine().pendingReviews(assistantId: 'K');
  verify(
    kReviews.length == 1 &&
        kReviews.single.reason == 'forget_request' &&
        (await engine().recall(
          assistantId: 'K',
          purpose: MemoryEnginePurpose.preview,
        )).facts.isEmpty,
    'forget_request never becomes injectable memory',
  );
  verify(
    (await engine().dismissReview(
              assistantId: 'K',
              reviewId: kReviews.single.id,
            )).status ==
            MemoryEngineControlStatus.applied &&
        (await engine().pendingReviews(assistantId: 'K')).isEmpty,
    'forget_request review can be dismissed',
  );
  final blockedTaskKey =
      'memory.writer.v1.task.${base64Url.encode(utf8.encode('zblocked'))}';
  await db.customStatement(
    'INSERT INTO chat_storage_meta_rows(key,value) VALUES(?,?)',
    [
      blockedTaskKey,
      jsonEncode({
        'v': 1,
        'stream': 'zblocked',
        'assistant': 'Z',
        'generation': 0,
        'clearGen': 0,
        'start': 0,
        'anchor': 'zblocked-u0',
        'end': 1,
        'endId': 'zblocked-a0',
        'state': 'blocked',
        'run': null,
        'failures': 3,
        'due': 0,
        'reason': 'invalid_output',
      }),
    ],
  );
  verify(
    await store.resolveBlockedWriterTasks(
          assistantId: 'Z',
          now: clock,
          skip: false,
        ) ==
        1,
    'blocked learning task can be explicitly retried',
  );
  await db.customStatement(
    r"UPDATE chat_storage_meta_rows SET value=json_set(value,'$.state','blocked') WHERE key=?",
    [blockedTaskKey],
  );
  verify(
    await store.resolveBlockedWriterTasks(
          assistantId: 'Z',
          now: clock,
          skip: true,
        ) ==
        1,
    'blocked learning window can be explicitly skipped',
  );
  final skippedTaskRow = await db
      .customSelect(
        'SELECT value FROM chat_storage_meta_rows WHERE key=?',
        variables: [Variable<String>(blockedTaskKey)],
      )
      .getSingleOrNull();
  final skippedTask = skippedTaskRow == null
      ? null
      : jsonDecode(skippedTaskRow.read<String>('value')) as Map;
  verify(
    skippedTask != null &&
        skippedTask['state'] == 'done' &&
        skippedTask['reason'] == 'user_skipped' &&
        skippedTask['start'] == 1 &&
        skippedTask['anchor'] == 'zblocked-a0',
    'skipped window advances only its recorded end',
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

  // Decision conflicts are never both published; explicit adoption retires
  // the saved target and saves the user's edited replacement as manual.
  await addConversation(db, 'conflict');
  await addTurn(db, 'conflict', 0, '以后默认用中文回答');
  verify(
    await extract(
          store,
          clock,
          'conflict',
          'conflict-a0',
          '以后默认用中文回答',
          kind: 'instruction',
        ) ==
        WriterTaskOutcome.done,
    'conflict baseline instruction saved',
  );
  final baseline = (await engine().recall(
    assistantId: 'A',
    stream: 'conflict',
    purpose: MemoryEnginePurpose.toolRead,
  )).facts.firstWhere((fact) => fact.text == '以后默认用中文回答');
  await addTurn(db, 'conflict', 3, '以后默认用英文回答');
  verify(
    await extract(
          store,
          clock,
          'conflict',
          'conflict-a3',
          '以后默认用英文回答',
          kind: 'instruction',
        ) ==
        WriterTaskOutcome.done,
    'conflicting candidate advances without replacing baseline',
  );
  final afterConflict = await engine().recall(
    assistantId: 'A',
    stream: 'conflict',
    purpose: MemoryEnginePurpose.toolRead,
  );
  verify(
    afterConflict.facts.any((fact) => fact.id == baseline.id) &&
        afterConflict.facts.every((fact) => fact.text != '以后默认用英文回答'),
    'opposite instruction is not published alongside the saved one',
  );
  final conflictReviews = await engine().pendingReviews(assistantId: 'A');
  final conflictReview = conflictReviews
      .where(
        (item) => item.reason == 'conflict' && item.statement == '以后默认用英文回答',
      )
      .single;
  verify(
    conflictReview.targetFactId == baseline.id &&
        conflictReview.targetRevision == baseline.revision &&
        conflictReview.replaces == '以后默认用中文回答',
    'conflict review records exact CAS target for explicit adoption',
  );
  verify(
    (await engine().adoptReview(
          assistantId: 'A',
          reviewId: conflictReview.id,
          content: '以后默认用英文回答',
        )).status ==
        MemoryEngineControlStatus.applied,
    'adopting conflict review applies manual replacement and retires target',
  );
  final afterAdopt = await engine().recall(
    assistantId: 'A',
    stream: 'conflict',
    purpose: MemoryEnginePurpose.toolRead,
  );
  verify(
    afterAdopt.facts.every((fact) => fact.id != baseline.id) &&
        afterAdopt.instructions.contains('以后默认用英文回答') &&
        manual.entries.any(
          (entry) =>
              entry.content == '以后默认用英文回答' &&
              entry.type == MemoryType.instruction &&
              entry.source == MemorySource.manual,
        ) &&
        (await engine().pendingReviews(
          assistantId: 'A',
        )).every((item) => item.id != conflictReview.id),
    'adoption removes old automatic fact and review while keeping manual',
  );

  // Cross-store corrections are idempotent by operation id and recover after
  // being parked: the old fact is hidden while pending, then retired only
  // after the editable manual replacement exists.
  await addConversation(db, 'journal');
  await addTurn(db, 'journal', 0, '日志测试旧规则');
  verify(
    await extract(
          store,
          clock,
          'journal',
          'journal-a0',
          '日志测试旧规则',
          kind: 'instruction',
        ) ==
        WriterTaskOutcome.done,
    'journal baseline instruction saved',
  );
  final journalBase = (await engine().recall(
    assistantId: 'A',
    stream: 'journal',
    purpose: MemoryEnginePurpose.toolRead,
  )).facts.firstWhere((fact) => fact.text == '日志测试旧规则');
  verify(
    (await engine().correctAutomatic(
          assistantId: 'A',
          factId: journalBase.id,
          expectedRevision: journalBase.revision,
          replacement: '日志测试新规则',
        )).status ==
        MemoryEngineControlStatus.applied,
    'durable cross-store correction completes',
  );
  final journalAfter = await engine().recall(
    assistantId: 'A',
    stream: 'journal',
    purpose: MemoryEnginePurpose.toolRead,
  );
  verify(
    journalAfter.facts.every((fact) => fact.id != journalBase.id) &&
        journalAfter.instructions.contains('日志测试新规则') &&
        manual.entries.any(
          (entry) =>
              entry.content == '日志测试新规则' && entry.migrationIds.length == 1,
        ),
    'durable correction swaps fact for operation-owned manual',
  );
  final leftOps = await db
      .customSelect(
        'SELECT key FROM chat_storage_meta_rows WHERE key GLOB ?',
        variables: [Variable<String>('memory_correction_op_v1.*')],
      )
      .get();
  verify(leftOps.isEmpty, 'completed correction removes its journal');

  await addTurn(db, 'journal', 3, '日志第二条旧规则');
  verify(
    await extract(
          store,
          clock,
          'journal',
          'journal-a3',
          '日志第二条旧规则',
          kind: 'instruction',
        ) ==
        WriterTaskOutcome.done,
    'journal recovery baseline saved',
  );
  final recoveryBase = (await engine().recall(
    assistantId: 'A',
    stream: 'journal',
    purpose: MemoryEnginePurpose.toolRead,
  )).facts.firstWhere((fact) => fact.text == '日志第二条旧规则');
  final parked = await store.beginFactCorrectionOperation(
    assistantId: 'A',
    key: recoveryBase.id,
    expectedRevision: recoveryBase.revision,
    replacement: '日志第二条新规则',
    replacementScope: MemoryScope.assistant,
    replacementAssistantId: 'A',
    now: clock,
  );
  verify(
    parked.status == MemoryEngineControlStatus.applied &&
        parked.operationId != null &&
        (await engine().recall(
          assistantId: 'A',
          stream: 'journal',
          purpose: MemoryEnginePurpose.toolRead,
        )).facts.every((fact) => fact.id != recoveryBase.id),
    'parked correction hides target before manual write',
  );
  verify(
    await engine().recoverPendingFactCorrections() == 1,
    'foreground recovery resumes interrupted correction idempotently',
  );
  final recoveredRecall = await engine().recall(
    assistantId: 'A',
    stream: 'journal',
    purpose: MemoryEnginePurpose.toolRead,
  );
  verify(
    recoveredRecall.facts.every((fact) => fact.id != recoveryBase.id) &&
        recoveredRecall.instructions.contains('日志第二条新规则') &&
        (await db
                .customSelect(
                  'SELECT key FROM chat_storage_meta_rows WHERE key GLOB ?',
                  variables: [Variable<String>('memory_correction_op_v1.*')],
                )
                .get())
            .isEmpty,
    'recovery retires target, creates replacement once and clears journal',
  );

  // Opposite synthesized claims in one response never both become active.
  await addTurn(db, 'corr', 30, '规则声明来源', owner: 'C');
  verify(
    await extract(
          store,
          clock,
          'corr',
          'corr-a30',
          '规则声明来源',
          owner: 'C',
          kind: 'instruction',
        ) ==
        WriterTaskOutcome.done,
    'claim conflict source fact saved',
  );
  final claimConflictOutcome = await engine().consolidateClaims(
    assistantId: 'C',
    generate: (_) async => jsonEncode({
      'claims': [
        {
          'type': 'rule',
          'statement': '默认用中文回复',
          'when': '',
          'exceptions': [],
          'refs': ['f1'],
          'until': null,
        },
        {
          'type': 'rule',
          'statement': '默认用英文回复',
          'when': '',
          'exceptions': [],
          'refs': ['f1'],
          'until': null,
        },
      ],
    }),
  );
  verify(
    claimConflictOutcome == MemoryConsolidationOutcome.applied,
    'one of two opposite claim drafts is published and conflict reviewed',
  );
  final claimAfterConflict = await engine().recall(
    assistantId: 'C',
    stream: 'corr',
    purpose: MemoryEnginePurpose.toolRead,
  );
  verify(
    claimAfterConflict.claims.length == 1 &&
        claimAfterConflict.claims.single.statement == '默认用中文回复',
    'opposite claim draft is not active alongside the saved one',
  );
  final savedClaim = claimAfterConflict.claims.single;
  final claimReview = (await engine().pendingReviews(assistantId: 'C'))
      .where(
        (item) =>
            item.kind == 'claim' &&
            item.reason == 'conflict' &&
            item.statement == '默认用英文回复',
      )
      .single;
  verify(
    claimReview.targetClaimId == savedClaim.id &&
        claimReview.targetClaimRevision == savedClaim.revision &&
        claimReview.replaces == '默认用中文回复',
    'claim conflict review records exact target for adoption',
  );
  verify(
    (await engine().adoptReview(
          assistantId: 'C',
          reviewId: claimReview.id,
          content: '默认用英文回复',
        )).status ==
        MemoryEngineControlStatus.applied,
    'adopting claim conflict archives target and saves manual replacement',
  );
  final claimAfterAdopt = await engine().recall(
    assistantId: 'C',
    stream: 'corr',
    purpose: MemoryEnginePurpose.toolRead,
  );
  verify(
    claimAfterAdopt.claims.every((claim) => claim.id != savedClaim.id) &&
        claimAfterAdopt.memories.any((entry) => entry.content == '默认用英文回复') &&
        manual.entries.any(
          (entry) =>
              entry.assistantId == 'C' &&
              entry.content == '默认用英文回复' &&
              entry.type == MemoryType.workflow,
        ),
    'claim adoption retires dependent conclusion and keeps manual replacement',
  );

  // Advisor fixes: excluding a parked correction cancels its journal with a
  // content-free receipt and removes only an unedited operation-owned manual.
  for (final spec in [
    (stream: 'cancel1', oldText: '取消前旧规则', replacement: '取消后的替代'),
    (stream: 'cancel2', oldText: '取消前另一规则', replacement: '保留的替代'),
  ]) {
    await addConversation(db, spec.stream, owner: 'K');
    await addTurn(db, spec.stream, 0, spec.oldText);
    verify(
      await extract(
            store,
            clock,
            spec.stream,
            '${spec.stream}-a0',
            spec.oldText,
            owner: 'K',
            kind: 'instruction',
          ) ==
          WriterTaskOutcome.done,
      'cancel test fact saved ${spec.stream}',
    );
    final target = (await engine().recall(
      assistantId: 'K',
      stream: spec.stream,
      purpose: MemoryEnginePurpose.toolRead,
    )).facts.firstWhere((fact) => fact.text == spec.oldText);
    final parked = await store.beginFactCorrectionOperation(
      assistantId: 'K',
      key: target.id,
      expectedRevision: target.revision,
      replacement: spec.replacement,
      replacementScope: MemoryScope.assistant,
      replacementAssistantId: 'K',
      now: clock,
    );
    verify(
      parked.status == MemoryEngineControlStatus.applied &&
          parked.operationId != null,
      'cancel test correction parked ${spec.stream}',
    );
    final opId = parked.operationId!;
    final ensured = await manual.ensureOperationManual(
      operationId: opId,
      scope: MemoryScope.assistant,
      assistantId: 'K',
      type: MemoryType.instruction,
      content: spec.replacement,
      source: MemorySource.manual,
    );
    verify(ensured.owned, 'cancel test manual owned ${spec.stream}');
    if (spec.stream == 'cancel2') {
      final index = manual.entries.indexWhere(
        (entry) => entry.id == ensured.entry.id,
      );
      final original = manual.entries[index];
      manual.entries[index] = original.copyWith(
        content: '保留的替代用户修改',
        updatedAt: original.updatedAt.add(const Duration(microseconds: 1)),
      );
    }
    await store.excludeSources(
      targets: [
        MemoryEngineExclusionTarget(
          stream: spec.stream,
          messageId: '${spec.stream}-u0',
        ),
      ],
      now: clock,
      assistantId: 'K',
    );
    final receipt = await db
        .customSelect(
          'SELECT key FROM chat_storage_meta_rows WHERE key=?',
          variables: [Variable<String>('memory_correction_cancel_v1.$opId')],
        )
        .get();
    verify(
      receipt.length == 1,
      'exclusion writes cancel receipt ${spec.stream}',
    );
    verify(
      (await db
              .customSelect(
                'SELECT key FROM chat_storage_meta_rows WHERE key=?',
                variables: [Variable<String>('memory_correction_op_v1.$opId')],
              )
              .get())
          .isEmpty,
      'cancel receipt replaces parked journal ${spec.stream}',
    );
  }
  await engine().recoverPendingFactCorrections();
  verify(
    manual.entries.every((entry) => entry.content != '取消后的替代'),
    'recovery removes an unedited cancelled manual replacement',
  );
  verify(
    manual.entries.any((entry) => entry.content == '保留的替代用户修改'),
    'recovery keeps a user-edited cancelled manual replacement',
  );
  verify(
    (await db
            .customSelect(
              'SELECT key FROM chat_storage_meta_rows WHERE key GLOB ?',
              variables: [Variable<String>('memory_correction_cancel_v1.*')],
            )
            .get())
        .isEmpty,
    'processed cancel receipts are cleared',
  );

  // Resolving the same review twice with one operation id is idempotent;
  // another operation id must not claim the deleted review.
  final retryReview = await store.putReviewCandidate(
    assistantId: 'A',
    kind: 'claim',
    statement: '待核实重试规则',
    reason: 'uncertain',
    now: clock,
  );
  verify(retryReview != null, 'retry review seeded');
  verify(
    (await store.resolveReview(
          assistantId: 'A',
          reviewId: retryReview!.id,
          now: clock,
          operationId: 'review-resolve-retry-op',
        )).status ==
        MemoryEngineControlStatus.applied,
    'first review resolve applies',
  );
  verify(
    (await store.resolveReview(
          assistantId: 'A',
          reviewId: retryReview.id,
          now: clock,
          operationId: 'review-resolve-retry-op',
        )).status ==
        MemoryEngineControlStatus.applied,
    'same-operation review resolve is idempotently applied',
  );
  verify(
    (await store.resolveReview(
          assistantId: 'A',
          reviewId: retryReview.id,
          now: clock,
          operationId: 'review-resolve-other-op',
        )).status ==
        MemoryEngineControlStatus.notFound,
    'different operation cannot claim a deleted review',
  );

  // Rebuild keeps a parked archived claim untouched instead of overwriting it
  // with an active draft that reuses its deterministic key.
  await addConversation(db, 'preserve', owner: 'P');
  await addTurn(db, 'preserve', 0, '请记住这条规则来源');
  verify(
    await extract(
          store,
          clock,
          'preserve',
          'preserve-a0',
          '来源规则要求简短',
          owner: 'P',
          kind: 'instruction',
        ) ==
        WriterTaskOutcome.done,
    'parked claim evidence saved',
  );
  final parkedModel = ScriptedModel()
    ..responses.add(claimJson('停放声明保护', type: 'rule', when: '', refs: ['f1']));
  verify(
    await engine().consolidateClaims(
          assistantId: 'P',
          generate: parkedModel.call,
        ) ==
        MemoryConsolidationOutcome.applied,
    'parked claim baseline active',
  );
  final parkedClaimKey = (await engine().recall(
    assistantId: 'P',
    purpose: MemoryEnginePurpose.toolRead,
  )).claims.singleWhere((claim) => claim.statement == '停放声明保护').id;
  final parkedRaw = await db
      .customSelect(
        'SELECT value FROM chat_storage_meta_rows WHERE key=?',
        variables: [Variable<String>(parkedClaimKey)],
      )
      .getSingleOrNull();
  final parkedValue =
      jsonDecode(parkedRaw!.read<String>('value')) as Map<String, dynamic>;
  parkedValue['status'] = 'archived';
  parkedValue['archiveReason'] = 'pending_manual';
  parkedValue['pendingOperation'] = 'parked-claim-op';
  parkedValue['revision'] = (parkedValue['revision'] as int) + 1;
  await db.customStatement(
    'UPDATE chat_storage_meta_rows SET value=? WHERE key=?',
    [jsonEncode(parkedValue), parkedClaimKey],
  );
  final rebuildParkedModel = ScriptedModel()
    ..responses.add(claimJson('重建新增声明', type: 'rule', when: '', refs: ['f1']));
  final rebuilt = await engine().consolidateClaims(
    assistantId: 'P',
    generate: rebuildParkedModel.call,
    rebuild: true,
    force: true,
  );
  verify(
    rebuilt == MemoryConsolidationOutcome.applied,
    'rebuild runs alongside parked claim',
  );
  final afterRebuildRaw = await db
      .customSelect(
        'SELECT value FROM chat_storage_meta_rows WHERE key=?',
        variables: [Variable<String>(parkedClaimKey)],
      )
      .getSingleOrNull();
  final afterRebuild =
      jsonDecode(afterRebuildRaw!.read<String>('value'))
          as Map<String, dynamic>;
  verify(
    afterRebuild['status'] == 'archived' &&
        afterRebuild['archiveReason'] == 'pending_manual' &&
        afterRebuild['pendingOperation'] == 'parked-claim-op',
    'rebuild preserves parked claim state and operation binding',
  );
  final afterRebuildActive = await engine().recall(
    assistantId: 'P',
    stream: 'preserve',
    purpose: MemoryEnginePurpose.toolRead,
  );
  verify(
    afterRebuildActive.claims.any((claim) => claim.statement == '重建新增声明') &&
        !afterRebuildActive.claims.any((claim) => claim.statement == '停放声明保护'),
    'rebuild adds new active claim while parked claim stays hidden',
  );

  // Preview matches JSON-escaped ids and copies whose valid origin carries an
  // explicit unknown:false marker (root parser accepts it).
  final escapedStream = 'escape-stream';
  const escapedMessage = 'q"u\\id';
  final escapedFactKey = 'memory.writer.v1.fact.escaped-preview';
  await db.customStatement(
    'INSERT OR REPLACE INTO chat_storage_meta_rows(key,value) VALUES(?,?)',
    [
      escapedFactKey,
      jsonEncode({
        'v': 1,
        'assistant': 'ESC',
        'kind': 'instruction',
        'text': '转义引用事实',
        'refs': [
          [escapedStream, escapedMessage, 'stamp'],
        ],
        'status': 'active',
        'revision': 1,
        'until': null,
      }),
    ],
  );
  final escapedPreview = await store.previewSourceExclusion([
    MemoryEngineExclusionTarget(
      stream: escapedStream,
      messageId: escapedMessage,
    ),
  ]);
  verify(
    escapedPreview.factIds.contains(escapedFactKey),
    'preview matches JSON-escaped message ids inside fact refs',
  );
  await addConversation(db, 'copyroot', owner: 'CP');
  await addTurn(db, 'copyroot', 0, '复制来源原文');
  await addConversation(db, 'copyfork', owner: 'CP');
  await db.customStatement(
    'INSERT INTO message_rows(id,conversation_id,role,timestamp,message_order,is_streaming,extras_json) '
    'VALUES(?,?,?,?,?,?,?)',
    [
      'copyfork-u0',
      'copyfork',
      'user',
      1,
      0,
      0,
      jsonEncode({
        'memoryOrigin': {
          'messageId': 'copyroot-u0',
          'conversationId': 'copyroot',
          'unknown': false,
        },
      }),
    ],
  );
  final copyFactKey = 'memory.writer.v1.fact.unknown-false-copy';
  await db.customStatement(
    'INSERT OR REPLACE INTO chat_storage_meta_rows(key,value) VALUES(?,?)',
    [
      copyFactKey,
      jsonEncode({
        'v': 1,
        'assistant': 'CP',
        'kind': 'observation',
        'text': '副本引用事实',
        'refs': [
          ['copyfork', 'copyfork-u0', 'stamp'],
        ],
        'status': 'active',
        'revision': 1,
        'until': null,
      }),
    ],
  );
  final copyPreview = await store.previewSourceExclusion([
    const MemoryEngineExclusionTarget(
      stream: 'copyroot',
      messageId: 'copyroot-u0',
    ),
  ]);
  verify(
    copyPreview.factIds.contains(copyFactKey),
    'preview follows copies with explicit unknown:false origin',
  );

  // Changing an assistant write scope revokes every old task, including done
  // progress, so a later grant only starts from a future completion.
  await addConversation(db, 'revoke-scope', owner: 'RV');
  await addTurn(db, 'revoke-scope', 0, '迁移前的旧消息');
  await store.observeCompleted(
    stream: 'revoke-scope',
    assistant: 'RV',
    assistantMessage: 'revoke-scope-a0',
    generation: 0,
    stillAllowed: () => true,
  );
  Future<Map<String, dynamic>?> taskRow() async {
    final row = await db
        .customSelect(
          "SELECT value FROM chat_storage_meta_rows WHERE key GLOB ? "
          "AND json_extract(value,'\$.stream')=? LIMIT 1",
          variables: [
            Variable<String>('memory.writer.v1.task.*'),
            Variable<String>('revoke-scope'),
          ],
        )
        .getSingleOrNull();
    return row == null
        ? null
        : jsonDecode(row.read<String>('value')) as Map<String, dynamic>;
  }

  final beforeRevoke = await taskRow();
  verify(
    beforeRevoke != null &&
        beforeRevoke['state'] == 'pending' &&
        beforeRevoke['start'] == -1,
    'first scope task starts before the first user turn',
  );
  verify(
    await store.revokeWriterTasksForAssistant('RV') == 1,
    'scope change revokes the assistant task',
  );
  final afterRevoke = await taskRow();
  verify(
    afterRevoke != null &&
        afterRevoke['state'] == 'revoked' &&
        afterRevoke['run'] == null &&
        afterRevoke['reason'] == 'write_scope_changed',
    'revoked task cannot resume or keep its run token',
  );
  await addTurn(db, 'revoke-scope', 3, '迁移后的新消息');
  await store.observeCompleted(
    stream: 'revoke-scope',
    assistant: 'RV',
    assistantMessage: 'revoke-scope-a3',
    generation: 0,
    stillAllowed: () => true,
  );
  final afterNewTurn = await taskRow();
  verify(
    afterNewTurn != null &&
        afterNewTurn['state'] == 'pending' &&
        afterNewTurn['start'] == 1 &&
        afterNewTurn['anchor'] == 'revoke-scope-a0',
    'post-migration task starts at the new completion, not old history',
  );

  // Last-mile dispatch keeps the stacked memory block and removes only the
  // internal marker; preview and actual provider request must agree.
  final lastMileMessages = [
    {'role': 'system', 'content': 'host system prompt'},
    {'role': 'user', 'content': 'host user turn'},
  ];
  final stackedMemory = stackIsolatedMemoryBlock(
    lastMileMessages,
    memoryBlock: '证据：最终请求必须包含这段记忆块',
  );
  verify(
    stackedMemory.first['content'].toString().contains('最终请求必须包含这段记忆块') &&
        stackedMemory.first.containsKey(isolatedMemoryMarkerKey),
    'stacking adds the block with an internal dispatch marker',
  );
  final dispatchedMemory = withoutIsolatedMemoryMarkers(stackedMemory);
  verify(
    dispatchedMemory.first['content'].toString().contains('最终请求必须包含这段记忆块') &&
        !dispatchedMemory.first.containsKey(isolatedMemoryMarkerKey) &&
        stackedMemory.first.containsKey(isolatedMemoryMarkerKey) &&
        lastMileMessages.first['content'] == 'host system prompt',
    'last-mile marker removal keeps memory content and does not mutate host input',
  );

  // Runtime key registry and backup volatile cleanup cover correction logs.
  verify(
    MemoryRuntimeKeys.isVolatile('memory_correction_op_v1.op') &&
        MemoryRuntimeKeys.isVolatile('memory_correction_done_v1.op') &&
        MemoryRuntimeKeys.isVolatile('memory_review_resolve_v1.op') &&
        MemoryRuntimeKeys.isDurable('memory_correction_cancel_v1.op') &&
        !MemoryRuntimeKeys.isUnknownMemoryRecord(
          'memory_correction_op_v1.op',
        ) &&
        MemoryRuntimeKeys.deleteVolatileStatement.contains(
          "'memory_correction_op_v1.*'",
        ) &&
        !MemoryRuntimeKeys.deleteVolatileStatement.contains(
          "'memory_correction_cancel_v1.*'",
        ),
    'correction runtime keys are registered with safe cleanup categories',
  );
  verify(
    MemoryLegacyGuard.evaluate(const [
      'memory_correction_cancel_v1.op',
    ]).blockers.contains(MemoryLegacyGuardReason.v2Exclusions),
    'unfinished cancellation cleanup blocks the legacy path',
  );

  // clearAutomatic cancels an in-flight correction journal, erases its old
  // body, and removes the untouched operation-owned manual replacement.
  await addConversation(db, 'clearop', owner: 'CL');
  await addTurn(db, 'clearop', 0, '清空纠正前的旧规则');
  verify(
    await extract(
          store,
          clock,
          'clearop',
          'clearop-a0',
          '清空纠正旧规则',
          owner: 'CL',
          kind: 'instruction',
        ) ==
        WriterTaskOutcome.done,
    'clearop source instruction saved',
  );
  final clearTarget = (await engine().recall(
    assistantId: 'CL',
    stream: 'clearop',
    purpose: MemoryEnginePurpose.toolRead,
  )).facts.firstWhere((fact) => fact.text == '清空纠正旧规则');
  final clearParked = await store.beginFactCorrectionOperation(
    assistantId: 'CL',
    key: clearTarget.id,
    expectedRevision: clearTarget.revision,
    replacement: '清空后不应留下的手动替代',
    replacementScope: MemoryScope.assistant,
    replacementAssistantId: 'CL',
    now: clock,
  );
  verify(
    clearParked.status == MemoryEngineControlStatus.applied &&
        clearParked.operationId != null,
    'clearop correction parked before clear',
  );
  final clearOp = clearParked.operationId!;
  final clearManual = await manual.ensureOperationManual(
    operationId: clearOp,
    scope: MemoryScope.assistant,
    assistantId: 'CL',
    type: MemoryType.instruction,
    content: '清空后不应留下的手动替代',
    source: MemorySource.manual,
  );
  verify(clearManual.owned, 'clearop owned manual replacement created');
  final clearedResult = await engine().clearAutomatic('CL');
  verify(
    clearedResult.status == MemoryEngineControlStatus.applied &&
        clearedResult.affected >= 1,
    'clearAutomatic applies while correction is parked',
  );
  verify(
    manual.entries.every(
      (entry) =>
          entry.content != '清空后不应留下的手动替代' &&
          !entry.migrationIds.contains(clearOp),
    ),
    'clearAutomatic removes the untouched parked operation manual',
  );
  final clearJournalRows = await db
      .customSelect(
        'SELECT key FROM chat_storage_meta_rows WHERE key GLOB ?',
        variables: [Variable<String>('memory_correction_op_v1.*')],
      )
      .get();
  final clearCancelRows = await db
      .customSelect(
        'SELECT key FROM chat_storage_meta_rows WHERE key GLOB ?',
        variables: [Variable<String>('memory_correction_cancel_v1.*')],
      )
      .get();
  verify(
    clearJournalRows.isEmpty && clearCancelRows.isEmpty,
    'clearAutomatic removes parked journals and cleans cancellation receipts',
  );

  // The in-process guard becomes blocking immediately after a durable v2
  // write, without waiting for an app restart or repository refresh.
  MemoryLegacyGuard.reset();
  verify(
    MemoryLegacyGuard.current.memoryInjectionAllowed,
    'guard starts allowed before any durable v2 record',
  );
  MemoryLegacyGuard.noteDurableRecordKey(
    '${MemoryRuntimeKeys.facts}immediate-test',
  );
  verify(
    !MemoryLegacyGuard.current.memoryInjectionAllowed &&
        MemoryLegacyGuard.current.blockers.contains(
          MemoryLegacyGuardReason.v2Facts,
        ),
    'durable v2 write immediately blocks the legacy path in-process',
  );
  MemoryLegacyGuard.reset();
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
    summary: '旧生成摘要不应进入近期输入',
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
    'wsub',
    updatedAt: nowMicros - const Duration(minutes: 9).inMicroseconds,
    title: '子代理内部',
  );
  await addActivityTurn(db, 'wsub', 0, '子代理内部决定不应进入主聊天', 'ok', nowMicros);
  await db.customStatement(
    'UPDATE conversation_rows SET extras_json=? WHERE id=?',
    [
      jsonEncode({
        'subagent': {'id': 'child-1'},
      }),
      'wsub',
    ],
  );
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
        candidates.length == 1 &&
        candidates.every((item) => item.summary == null) &&
        candidates.every((item) => item.stream != 'wsub'),
    'continuity excludes old, temporary, other owner, subagent, removed and code-only chats and never uses stored summaries',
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
    summaryAllowed.any((item) => item.contains('日历同步先用本地缓存')) &&
        summaryAllowed.every((item) => !item.contains('旧生成摘要')),
    'matched continuity uses bounded user snippets, never stored legacy summaries',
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

  // A cached clarification/empty-continuity result must be invalidated when
  // the bounded candidate window changes (wr2 ages out, leaving only wr1).
  final clarifyAgain = await engine().recallInstructionDefaults(
    'A',
    MemoryEnginePurpose.preview,
    stream: 'wcur',
    query: '刚才那个决定是什么',
    temporaryStreams: {'wtemp'},
  );
  verify(
    clarifyAgain.any((item) => item.contains('Ask the user briefly')),
    'ambiguous continuation is clarified before candidate change',
  );
  await db.customStatement(
    'UPDATE conversation_rows SET updated_at=? WHERE id=?',
    [nowMicros - const Duration(days: 8).inMicroseconds, 'wr2'],
  );
  final singleAfterChange = await engine().recallInstructionDefaults(
    'A',
    MemoryEnginePurpose.preview,
    stream: 'wcur',
    query: '刚才那个决定是什么',
    temporaryStreams: {'wtemp'},
  );
  verify(
    singleAfterChange.any((item) => item.contains('日历同步先用本地缓存方案')) &&
        singleAfterChange.every(
          (item) => !item.contains('Ask the user briefly'),
        ),
    'continuity candidate change invalidates a cached clarification',
  );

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
  await memoryEngineClaimPaginationScenarios(open);
  await memoryEngineBoundaryScenarios(open);
  await memoryScopeAuthScenarios(open);
}

String claimRowKeyFor(
  String assistant,
  String statement, {
  String type = 'rule',
}) {
  final owner = base64Url.encode(utf8.encode(assistant));
  final id = [
    assistant,
    type,
    normalizeClaimText(statement),
    normalizeClaimText('always'),
    '',
  ].join('\u0000');
  final digest = sha256.convert(utf8.encode(jsonEncode(id))).toString();
  return 'memory.engine.v1.claim.$owner.$digest';
}

String claimPrefixFor(String assistant) =>
    'memory.engine.v1.claim.${base64Url.encode(utf8.encode(assistant))}.';

Future<String> claimSourceStamp(
  AppDatabase db,
  String stream,
  String userId,
) async {
  final part = await db
      .customSelect(
        'SELECT p.part_id AS pid, p.updated_at AS prev, '
        'COALESCE(m.updated_at,m.timestamp) AS rev, p.payload AS body '
        'FROM message_part_rows p JOIN message_rows m ON m.id=p.revision_id '
        'WHERE p.revision_id=? AND p.ordinal=0',
        variables: [Variable<String>(userId)],
      )
      .getSingleOrNull();
  verify(part != null, 'claim source part exists for $userId');
  return sourceStamp(
    id: userId,
    rev: part!.read<int>('rev'),
    partRev: part.read<int>('prev'),
    partId: part.read<int>('pid'),
    body: part.read<String>('body'),
  );
}

String claimRowValue({
  required String assistant,
  required String statement,
  required List<String> factKeys,
  Map<String, int>? refRevisions,
  String type = 'rule',
  String when = 'always',
  String status = 'active',
  int revision = 1,
}) => jsonEncode({
  'v': 1,
  'assistant': assistant,
  'type': type,
  'statement': statement,
  'when': when,
  'exceptions': const <String>[],
  'refs': factKeys,
  'refRevisions': refRevisions ?? {for (final ref in factKeys) ref: 1},
  'status': status,
  'revision': revision,
  'userCorrected': false,
  'until': null,
});

Future<String> putClaimRow(
  AppDatabase db, {
  required String assistant,
  required String statement,
  required List<String> factKeys,
  Map<String, int>? refRevisions,
  String type = 'rule',
  String when = 'always',
  String status = 'active',
  String? keyOverride,
  int revision = 1,
}) async {
  final key = keyOverride ?? claimRowKeyFor(assistant, statement, type: type);
  await db.customStatement(
    'INSERT OR REPLACE INTO chat_storage_meta_rows(key,value) VALUES(?,?)',
    [
      key,
      claimRowValue(
        assistant: assistant,
        statement: statement,
        factKeys: factKeys,
        refRevisions: refRevisions,
        type: type,
        when: when,
        status: status,
        revision: revision,
      ),
    ],
  );
  return key;
}

/// Bulk insert claims sharing one fact. Keys are deterministic per statement.
Future<List<String>> putClaimRowsBulk(
  AppDatabase db, {
  required String assistant,
  required String factKey,
  required int count,
  String prefix = 'Rule',
  String? keyPrefix,
}) async {
  final keys = <String>[];
  for (var start = 0; start < count; start += 200) {
    final end = start + 200 > count ? count : start + 200;
    final sql = StringBuffer(
      'INSERT OR REPLACE INTO chat_storage_meta_rows(key,value) VALUES ',
    );
    final args = <Object?>[];
    for (var i = start; i < end; i++) {
      if (i > start) sql.write(',');
      sql.write('(?,?)');
      final statement = '$prefix $assistant item $i';
      final key = keyPrefix == null
          ? claimRowKeyFor(assistant, statement)
          : '$keyPrefix${i.toString().padLeft(4, '0')}-$prefix';
      keys.add(key);
      args.add(key);
      args.add(
        claimRowValue(
          assistant: assistant,
          statement: statement,
          factKeys: [factKey],
        ),
      );
    }
    await db.customStatement(sql.toString(), args);
  }
  return keys;
}

final class ClaimSeed {
  ClaimSeed(this.db, this.stream, this.factKey, this.claimKeys);

  final AppDatabase db;
  final String stream;
  final String factKey;
  final List<String> claimKeys;
}

Future<ClaimSeed> seedRuleClaims(
  Future<AppDatabase> Function() open, {
  required String assistant,
  required int count,
  required DateTime now,
}) async {
  final db = await open();
  final stream = 'cs-${assistant.toLowerCase()}';
  await addConversation(
    db,
    stream,
    owner: assistant,
    updatedAt: now.microsecondsSinceEpoch,
  );
  await addTurn(db, stream, 0, 'always keep the answer short for $stream');
  final stamp = await claimSourceStamp(db, stream, '$stream-u0');
  final text = 'Always answer briefly for $assistant';
  final factKey = factKeyFor(assistant, 'instruction', text, null);
  await putFactRow(
    db,
    assistant: assistant,
    kind: 'instruction',
    text: text,
    stream: stream,
    messageId: '$stream-u0',
    stamp: stamp,
  );
  final claimKeys = await putClaimRowsBulk(
    db,
    assistant: assistant,
    factKey: factKey,
    count: count,
  );
  return ClaimSeed(db, stream, factKey, claimKeys);
}

/// R5/R6: bounded claim reading, keyset pagination, per-call validation reuse
/// and assistant-scoped claim lookup. No device performance claim is made.
Future<void> memoryEngineClaimPaginationScenarios(
  Future<AppDatabase> Function() open,
) async {
  final now = DateTime.utc(2026, 12, 19, 3);

  // 1. Counts 0/24/25/64/1000: accurate recall truncation and full paging.
  for (final count in [0, 24, 25, 64, 1000]) {
    final assistant = 'CP$count';
    final seed = await seedRuleClaims(
      open,
      assistant: assistant,
      count: count,
      now: now,
    );
    final store = MemoryWriterSqliteStore(seed.db);
    final perms = _permissions(assistant: assistant);
    final recall = await store.readEngineClaims(
      assistantId: assistant,
      now: now,
      permissions: perms,
      purpose: MemoryEnginePurpose.recall,
      limit: 24,
    );
    final expected = count < 24 ? count : 24;
    verify(
      recall.usable.length == expected,
      'claim recall respects limit $count',
    );
    verify(
      recall.totalScanned == expected,
      'claim recall scan is bounded by the limit $count',
    );
    verify(
      recall.truncated == (count > 24),
      'claim recall truncation is accurate for $count',
    );
    verify(
      recall.denied == 0 && recall.unknown == 0,
      'valid claims are neither denied nor unknown $count',
    );
    final seen = <String>[];
    String? cursor;
    var pageCount = 0;
    var maxRowsPerPage = 0;
    while (true) {
      final page = await store.readEngineClaimsPage(
        assistantId: assistant,
        now: now,
        permissions: perms,
        purpose: MemoryEnginePurpose.toolRead,
        limit: 24,
        cursor: cursor,
      );
      pageCount++;
      if (page.rowsRead > maxRowsPerPage) maxRowsPerPage = page.rowsRead;
      verify(page.items.length <= 24, 'claim page respects limit $count');
      verify(
        page.rowsRead <= 128 && page.pages <= 1,
        'one claim page reads at most one bounded row page $count',
      );
      verify(page.totalScanned <= 512, 'claim page scan stays bounded $count');
      verify(
        page.truncated == (page.nextCursor != null),
        'claim page truncation matches cursor presence $count',
      );
      for (final item in page.items) {
        verify(
          item.assistantId == assistant,
          'claim page items stay assistant scoped $count',
        );
      }
      seen.addAll(page.items.map((item) => item.id));
      if (page.nextCursor == null) break;
      verify(
        cursor == null || page.nextCursor!.compareTo(cursor) > 0,
        'claim page cursor strictly advances $count',
      );
      cursor = page.nextCursor;
      verify(pageCount <= 1000, 'claim paging terminates $count');
    }
    verify(seen.length == count, 'claim pages cover every row $count');
    verify(
      seen.toSet().length == count,
      'claim pages have no duplicates $count',
    );
    verify(
      seen.toSet().containsAll(seed.claimKeys),
      'claim pages cover every seeded claim $count',
    );
    verify(
      pageCount == (count == 0 ? 1 : (count / 24).ceil()),
      'claim page count matches row count $count',
    );
    // ignore: avoid_print
    print(
      'PERF claims=$count recallScanned=${recall.totalScanned} '
      'pages=$pageCount maxRowsPerPage=$maxRowsPerPage '
      'truncated=${recall.truncated}',
    );
    await seed.db.close();
  }

  // 2. Scan cap: 600 claims citing a missing fact stay unusable, the scan
  // stops at 512 rows and paging resumes from the reported cursor.
  {
    const assistant = 'CAP';
    final db = await open();
    final missingFact =
        'memory.writer.v1.fact.'
        '${base64Url.encode(utf8.encode(assistant))}.missing';
    final keys = await putClaimRowsBulk(
      db,
      assistant: assistant,
      factKey: missingFact,
      count: 600,
      prefix: 'Cap',
    );
    final store = MemoryWriterSqliteStore(db);
    final perms = _permissions(assistant: assistant);
    final recall = await store.readEngineClaims(
      assistantId: assistant,
      now: now,
      permissions: perms,
      purpose: MemoryEnginePurpose.recall,
      limit: 24,
    );
    verify(recall.usable.isEmpty, 'missing-fact claims are never usable');
    verify(
      recall.totalScanned == 512,
      'claim scan stops at the 512 row cap without a usable limit',
    );
    verify(
      recall.denied == 512 && recall.unknown == 0,
      'unverifiable claims are denied within the scan cap',
    );
    verify(recall.truncated, 'scan cap reports truncated when rows remain');
    final first = await store.readEngineClaimsPage(
      assistantId: assistant,
      now: now,
      permissions: perms,
      purpose: MemoryEnginePurpose.toolRead,
      limit: 24,
    );
    verify(first.items.isEmpty, 'cap page returns no usable claims');
    verify(
      first.totalScanned == 512 && first.rowsRead == 512 && first.pages == 4,
      'cap page reports bounded read telemetry',
    );
    verify(
      first.truncated && first.nextCursor != null,
      'cap page exposes truncation and a resume cursor',
    );
    verify(keys.contains(first.nextCursor), 'resume cursor is a claim key');
    final second = await store.readEngineClaimsPage(
      assistantId: assistant,
      now: now,
      permissions: perms,
      purpose: MemoryEnginePurpose.toolRead,
      limit: 24,
      cursor: first.nextCursor,
    );
    verify(second.items.isEmpty, 'second cap page has no usable claims');
    verify(
      second.totalScanned == 88,
      'second cap page scans only the remaining rows',
    );
    verify(
      !second.truncated && second.nextCursor == null,
      'second cap page reaches the end without false truncation',
    );
    await db.close();
  }

  // 3. Shared facts: one validation per fact per call and exact rejection.
  {
    const assistant = 'SHR';
    final seed = await seedRuleClaims(
      open,
      assistant: assistant,
      count: 0,
      now: now,
    );
    final db = seed.db;
    final factKey = seed.factKey;
    for (var i = 0; i < 12; i++) {
      await putClaimRow(
        db,
        assistant: assistant,
        statement: 'Shared valid rule $i',
        factKeys: [factKey],
      );
    }
    for (var i = 0; i < 6; i++) {
      await putClaimRow(
        db,
        assistant: assistant,
        statement: 'Shared mismatch rule $i',
        factKeys: [factKey],
        refRevisions: {factKey: 9},
      );
    }
    final store = MemoryWriterSqliteStore(db);
    final perms = _permissions(assistant: assistant);
    final read = await store.readEngineClaims(
      assistantId: assistant,
      now: now,
      permissions: perms,
      purpose: MemoryEnginePurpose.recall,
      limit: 24,
    );
    verify(read.usable.length == 12, 'shared valid fact serves 12 claims');
    verify(
      read.denied == 6 && read.unknown == 0,
      'shared fact revision mismatch is denied per claim',
    );
    verify(read.totalScanned == 18, 'shared fact read scans each claim once');
    final pageRead = await store.readEngineClaimsPage(
      assistantId: assistant,
      now: now,
      permissions: perms,
      purpose: MemoryEnginePurpose.toolRead,
      limit: 24,
    );
    verify(
      pageRead.items.length == 12 && pageRead.denied == 6,
      'page read keeps the same per-claim decisions',
    );
    verify(
      pageRead.rowsRead == 18 && pageRead.pages == 1,
      'shared facts need one bounded row page',
    );
    await db.customStatement(
      'UPDATE message_part_rows SET payload=? WHERE revision_id=?',
      ['edited shared source text', '${seed.stream}-u0'],
    );
    final afterEdit = await store.readEngineClaims(
      assistantId: assistant,
      now: now,
      permissions: perms,
      purpose: MemoryEnginePurpose.recall,
      limit: 24,
    );
    verify(
      afterEdit.usable.isEmpty,
      'editing the shared source rejects every citing claim in a new call',
    );
    verify(
      afterEdit.denied == 18 && afterEdit.totalScanned == 18,
      'source edit rejection is counted for every citing claim',
    );
    await db.close();
  }

  // 4. Keyset paging with mutations between pages.
  {
    const assistant = 'MUT';
    final db = await open();
    final stream = 'cs-mut';
    await addConversation(
      db,
      stream,
      owner: assistant,
      updatedAt: now.microsecondsSinceEpoch,
    );
    await addTurn(db, stream, 0, 'always keep mut answers short');
    await addTurn(db, stream, 4, 'always keep mut answers brief');
    final stampA = await claimSourceStamp(db, stream, '$stream-u0');
    final stampB = await claimSourceStamp(db, stream, '$stream-u4');
    final textA = 'Always answer briefly for mut A';
    final textB = 'Always answer briefly for mut B';
    final factA = factKeyFor(assistant, 'instruction', textA, null);
    final factB = factKeyFor(assistant, 'instruction', textB, null);
    await putFactRow(
      db,
      assistant: assistant,
      kind: 'instruction',
      text: textA,
      stream: stream,
      messageId: '$stream-u0',
      stamp: stampA,
    );
    await putFactRow(
      db,
      assistant: assistant,
      kind: 'instruction',
      text: textB,
      stream: stream,
      messageId: '$stream-u4',
      stamp: stampB,
    );
    final prefix = claimPrefixFor(assistant);
    final keys = <String>[];
    for (var i = 0; i < 15; i++) {
      keys.add(
        await putClaimRow(
          db,
          assistant: assistant,
          statement: 'Mut A rule $i',
          factKeys: [factA],
          keyOverride: '$prefix${i.toString().padLeft(4, '0')}-a',
        ),
      );
    }
    for (var i = 0; i < 15; i++) {
      keys.add(
        await putClaimRow(
          db,
          assistant: assistant,
          statement: 'Mut B rule $i',
          factKeys: [factB],
          keyOverride: '$prefix${(15 + i).toString().padLeft(4, '0')}-b',
        ),
      );
    }
    final store = MemoryWriterSqliteStore(db);
    final perms = _permissions(assistant: assistant);
    final first = await store.readEngineClaimsPage(
      assistantId: assistant,
      now: now,
      permissions: perms,
      purpose: MemoryEnginePurpose.toolRead,
      limit: 10,
    );
    verify(first.items.length == 10, 'mutation test first page has 10 items');
    verify(first.nextCursor != null, 'mutation test first page has a cursor');
    final firstIds = first.items.map((item) => item.id).toSet();
    // Archive claim 15, invalidate the shared source behind claims 16..29 and
    // insert one row on each side of the cursor.
    final archivedKey = keys[15];
    final rawArchived = await db
        .customSelect(
          'SELECT value FROM chat_storage_meta_rows WHERE key=?',
          variables: [Variable<String>(archivedKey)],
        )
        .getSingleOrNull();
    final archivedValue =
        jsonDecode(rawArchived!.read<String>('value')) as Map<String, dynamic>;
    archivedValue['status'] = 'archived';
    archivedValue['revision'] = 2;
    await db.customStatement(
      'UPDATE chat_storage_meta_rows SET value=? WHERE key=?',
      [jsonEncode(archivedValue), archivedKey],
    );
    await db.customStatement(
      'UPDATE message_part_rows SET payload=? WHERE revision_id=?',
      ['edited mut B source', '$stream-u4'],
    );
    final newKey = await putClaimRow(
      db,
      assistant: assistant,
      statement: 'Mut new after cursor',
      factKeys: [factA],
      keyOverride: '${prefix}zzzz-new',
    );
    final oldKey = await putClaimRow(
      db,
      assistant: assistant,
      statement: 'Mut old before cursor',
      factKeys: [factA],
      keyOverride: '${prefix}0000-old',
    );
    final rest = <String>[];
    String? cursor = first.nextCursor;
    var guard = 0;
    while (cursor != null) {
      final page = await store.readEngineClaimsPage(
        assistantId: assistant,
        now: now,
        permissions: perms,
        purpose: MemoryEnginePurpose.toolRead,
        limit: 10,
        cursor: cursor,
      );
      rest.addAll(page.items.map((item) => item.id));
      cursor = page.nextCursor;
      guard++;
      verify(guard < 20, 'mutation paging terminates');
    }
    verify(
      rest.length == 6,
      'only surviving later rows plus the new tail row are returned',
    );
    verify(
      rest.toSet().containsAll(keys.sublist(10, 15)),
      'unchanged later claims survive source mutation of another fact',
    );
    verify(rest.contains(newKey), 'a row inserted after the cursor is seen');
    verify(
      !rest.contains(oldKey),
      'a row inserted before the cursor is not revisited',
    );
    verify(
      rest.toSet().length == rest.length &&
          rest.toSet().intersection(firstIds).isEmpty,
      'mutated paging has no duplicates across pages',
    );
    verify(
      !rest.contains(archivedKey) && !rest.contains(keys[16]),
      'archived claims and claims with edited sources stay hidden',
    );
    await db.close();
  }

  // 5. Cross-assistant isolation and assistant-scoped exclusion lookup.
  {
    final db = await open();
    final store = MemoryWriterSqliteStore(db);
    Future<({String factKey, String claimKey, String stream})> seedOne(
      String owner,
    ) async {
      final stream = 'iso-${owner.toLowerCase()}';
      await addConversation(
        db,
        stream,
        owner: owner,
        updatedAt: now.microsecondsSinceEpoch,
      );
      await addTurn(db, stream, 0, 'always answer $owner briefly');
      final stamp = await claimSourceStamp(db, stream, '$stream-u0');
      final text = 'Always answer briefly for $owner';
      final factKey = factKeyFor(owner, 'instruction', text, null);
      await putFactRow(
        db,
        assistant: owner,
        kind: 'instruction',
        text: text,
        stream: stream,
        messageId: '$stream-u0',
        stamp: stamp,
      );
      final claimKey = await putClaimRow(
        db,
        assistant: owner,
        statement: 'Isolation rule $owner',
        factKeys: [factKey],
      );
      return (factKey: factKey, claimKey: claimKey, stream: stream);
    }

    final a = await seedOne('A');
    final b = await seedOne('B');
    final readA = await store.readEngineClaims(
      assistantId: 'A',
      now: now,
      permissions: _permissions(assistant: 'A'),
      purpose: MemoryEnginePurpose.recall,
      limit: 24,
    );
    verify(
      readA.usable.length == 1 && readA.usable.single.id == a.claimKey,
      'assistant A only sees its own claim',
    );
    final pageA = await store.readEngineClaimsPage(
      assistantId: 'A',
      now: now,
      permissions: _permissions(assistant: 'A'),
      purpose: MemoryEnginePurpose.toolRead,
      limit: 24,
    );
    verify(
      pageA.items.length == 1 && pageA.totalScanned == 1,
      'claim page only scans the requesting assistant prefix',
    );
    final crossOwner = await store.readEngineClaimsPage(
      assistantId: 'A',
      now: now,
      permissions: _permissions(assistant: 'B'),
      purpose: MemoryEnginePurpose.toolRead,
      limit: 24,
    );
    verify(crossOwner.items.isEmpty, 'owner mismatch returns no claims');
    final foreignCursor = await store.readEngineClaimsPage(
      assistantId: 'A',
      now: now,
      permissions: _permissions(assistant: 'A'),
      purpose: MemoryEnginePurpose.toolRead,
      limit: 24,
      cursor: b.claimKey,
    );
    verify(
      foreignCursor.items.isEmpty && foreignCursor.nextCursor == null,
      'a cursor outside the assistant claim prefix is rejected',
    );
    final impact = await store.previewSourceExclusion([
      MemoryEngineExclusionTarget(
        stream: a.stream,
        messageId: '${a.stream}-u0',
      ),
    ]);
    verify(
      impact.factIds.length == 1 && impact.factIds.single == a.factKey,
      'exclusion preview finds only the excluded assistant fact',
    );
    verify(
      impact.removesRuleCount == 1,
      'affected claim lookup is scoped to the fact owner prefix',
    );
    final excluded = await store.excludeSources(
      targets: [
        MemoryEngineExclusionTarget(
          stream: a.stream,
          messageId: '${a.stream}-u0',
        ),
      ],
      now: now,
      assistantId: 'A',
    );
    verify(
      excluded.removesRuleCount == 1,
      'exclusion applies only to the scoped assistant claim',
    );
    final afterA = await store.readEngineClaims(
      assistantId: 'A',
      now: now,
      permissions: _permissions(assistant: 'A'),
      purpose: MemoryEnginePurpose.recall,
      limit: 24,
    );
    verify(afterA.usable.isEmpty, 'excluded source hides the A claim');
    final readB = await store.readEngineClaims(
      assistantId: 'B',
      now: now,
      permissions: _permissions(assistant: 'B'),
      purpose: MemoryEnginePurpose.recall,
      limit: 24,
    );
    verify(
      readB.usable.length == 1 && readB.usable.single.id == b.claimKey,
      'assistant B claim survives the A exclusion',
    );
    await db.close();
  }

  // 6. Engine management page API, policy gating and recall claimsTruncated.
  {
    final seed = await seedRuleClaims(
      open,
      assistant: 'ENG',
      count: 130,
      now: now,
    );
    final db = seed.db;
    final store = MemoryWriterSqliteStore(db);
    final permissions = _permissions(assistant: 'ENG');
    MemoryEngine engine() => MemoryEngine(
      store: store,
      manual: FakeManualPort(),
      now: () => now,
      permissionsFor: (assistantId, stream) {
        if (assistantId == 'OTHER') {
          return const MemoryEnginePermissions(assistantId: 'OTHER');
        }
        if (assistantId == 'TEMP') {
          return _permissions(assistant: 'TEMP', temporary: true);
        }
        if (assistantId == 'NOMEM') {
          return _permissions(assistant: 'NOMEM', memory: false);
        }
        return permissions;
      },
    );
    final capped = await engine().claimsPage(assistantId: 'ENG', limit: 1000);
    verify(
      capped.items.length == 128,
      'claimsPage clamps the requested limit to the maximum page size',
    );
    verify(
      capped.nextCursor != null && capped.hasMore,
      'clamped page has a cursor',
    );
    final tail = await engine().claimsPage(
      assistantId: 'ENG',
      cursor: capped.nextCursor,
      limit: 1000,
    );
    verify(tail.items.length == 2, 'second clamped page returns the tail');
    verify(tail.nextCursor == null && !tail.hasMore, 'tail page has no cursor');
    verify(
      {
            ...capped.items.map((item) => item.id),
            ...tail.items.map((item) => item.id),
          }.length ==
          130,
      'engine claimsPage covers all claims without duplicates',
    );
    final defaultPage = await engine().claimsPage(assistantId: 'ENG');
    verify(
      defaultPage.items.length == 24,
      'claimsPage default limit is bounded at 24',
    );
    final invalidCursor = await engine().claimsPage(
      assistantId: 'ENG',
      cursor: 'not-a-claim-cursor',
    );
    verify(
      invalidCursor.items.isEmpty && invalidCursor.nextCursor == null,
      'claimsPage rejects a cursor outside the claim prefix',
    );
    final denied = await engine().claimsPage(assistantId: 'NOMEM');
    verify(
      denied.items.isEmpty && !denied.hasMore,
      'claimsPage is denied when long-term memory is off',
    );
    final temporary = await engine().claimsPage(assistantId: 'TEMP');
    verify(
      temporary.items.isEmpty && !temporary.hasMore,
      'claimsPage is denied in temporary sessions',
    );
    final wrongOwner = await engine().claimsPage(assistantId: 'OTHER');
    verify(
      wrongOwner.items.isEmpty && !wrongOwner.hasMore,
      'claimsPage is scoped to the requesting assistant',
    );
    final recallTruncated = await engine().recall(
      assistantId: 'ENG',
      purpose: MemoryEnginePurpose.recall,
      autoLimit: 24,
    );
    verify(
      recallTruncated.claims.length == 24 && recallTruncated.claimsTruncated,
      'recall exposes claimsTruncated when more claims exist',
    );
    final recallExact = await engine().recall(
      assistantId: 'ENG',
      purpose: MemoryEnginePurpose.recall,
      autoLimit: 130,
    );
    verify(
      recallExact.claims.length == 130 && !recallExact.claimsTruncated,
      'recall with every claim in range reports no truncation',
    );
    await db.close();
  }

  // 7. Source exclusion archives every affected claim, beyond 512 rows.
  {
    final seed = await seedRuleClaims(
      open,
      assistant: 'EXC',
      count: 600,
      now: now,
    );
    final db = seed.db;
    final store = MemoryWriterSqliteStore(db);
    final targets = [
      MemoryEngineExclusionTarget(
        stream: seed.stream,
        messageId: '${seed.stream}-u0',
      ),
    ];
    final preview = await store.previewSourceExclusion(targets);
    verify(
      preview.factIds.length == 1 && preview.factIds.single == seed.factKey,
      'large exclusion preview finds the shared fact',
    );
    verify(
      preview.removesRuleCount == 600,
      'large exclusion preview counts every affected claim',
    );
    final excluded = await store.excludeSources(
      targets: targets,
      now: now,
      assistantId: 'EXC',
    );
    verify(
      excluded.removesRuleCount == 600,
      'large exclusion reports every affected claim',
    );
    final rows = await db
        .customSelect(
          'SELECT value FROM chat_storage_meta_rows WHERE key GLOB ?',
          variables: [
            Variable<String>(
              'memory.engine.v1.claim.'
              '${base64Url.encode(utf8.encode('EXC'))}.*',
            ),
          ],
        )
        .get();
    verify(
      rows.length == 600 &&
          rows.every((row) {
            final value = jsonDecode(row.read<String>('value')) as Map;
            return value['status'] == 'forgotten';
          }),
      'every claim affected by a large exclusion is archived',
    );
    final after = await store.readEngineClaims(
      assistantId: 'EXC',
      now: now,
      permissions: _permissions(assistant: 'EXC'),
      purpose: MemoryEnginePurpose.recall,
      limit: 24,
    );
    verify(after.usable.isEmpty, 'large exclusion hides all affected claims');
    await db.close();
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

/// R6 boundary regressions: stale writer prompt context, claims depending on
/// expired facts, durable scope authorization across restarts, the deleted
/// clear-boundary anchor, continuity cache fingerprint coverage, bounded
/// activity removal, and isolated write-tool fail-closed behavior.
Future<void> memoryEngineBoundaryScenarios(
  Future<AppDatabase> Function() open,
) async {
  final db = await open();
  final store = MemoryWriterSqliteStore(db);
  final now = DateTime.utc(2026, 12, 19, 3);
  try {
    // Cognition: a rule backed by an instruction without a source event
    // identity is rejected instead of being treated as established evidence.
    final unidentifiedRule = MemoryClaimDraft(
      type: MemoryClaimType.rule,
      statement: '始终先给结论',
      when: '',
      exceptions: const [],
      refs: const ['i1'],
      until: null,
    );
    verify(
      validateMemoryClaimDraft(unidentifiedRule, {
            'i1': MemoryClaimEvidence(
              factKey: 'i1',
              kind: 'instruction',
              text: '始终先给结论',
              roots: const [
                MemoryClaimRoot(rootStream: 's1', normalizedSource: ''),
              ],
            ),
          }, now) ==
          MemoryClaimReject.missingRuleEvidence,
      'rule without source event identity is rejected',
    );
    // A. Writer prompt context revalidates expiry, source state and exclusion.
    await addConversation(
      db,
      'st',
      owner: 'S',
      updatedAt: now.microsecondsSinceEpoch,
    );
    await addTurn(db, 'st', 0, '旧结论的来源消息');
    final stamp = await claimSourceStamp(db, 'st', 'st-u0');
    await putFactRow(
      db,
      assistant: 'S',
      kind: 'instruction',
      text: '过期旧结论',
      stream: 'st',
      messageId: 'st-u0',
      stamp: stamp,
      until: '2026-12-18T00:00:00.000Z',
    );
    await putFactRow(
      db,
      assistant: 'S',
      kind: 'instruction',
      text: '有效旧结论',
      stream: 'st',
      messageId: 'st-u0',
      stamp: stamp,
    );
    await putFactRow(
      db,
      assistant: 'S',
      kind: 'instruction',
      text: '删除源的旧结论',
      stream: 'st',
      messageId: 'st-gone',
      stamp: 'missing-stamp',
    );
    await addTurn(db, 'st', 4, '被排除的单独来源消息');
    final excludedStamp = await claimSourceStamp(db, 'st', 'st-u4');
    await putFactRow(
      db,
      assistant: 'S',
      kind: 'instruction',
      text: '被排除源的旧结论',
      stream: 'st',
      messageId: 'st-u4',
      stamp: excludedStamp,
      until: null,
    );
    final excludedKey =
        'memory.engine.v1.exclude.'
        '${base64Url.encode(utf8.encode('st'))}.'
        '${base64Url.encode(utf8.encode('st-u4'))}';
    await db.customStatement(
      'INSERT OR REPLACE INTO chat_storage_meta_rows(key,value) VALUES(?,?)',
      [excludedKey, '{}'],
    );
    final statements = await store.activeStatementsForWriterPrompt(
      assistantId: 'S',
      now: now,
      permissions: _permissions(assistant: 'S'),
    );
    verify(
      statements.contains('有效旧结论') &&
          !statements.contains('过期旧结论') &&
          !statements.contains('删除源的旧结论') &&
          !statements.contains('被排除源的旧结论'),
      'writer prompt excludes expired, deleted-source and excluded facts',
    );
    // The exclusion above covers st-u0; keep the claim test on its own source.
    await addConversation(
      db,
      'st2',
      owner: 'S',
      updatedAt: now.microsecondsSinceEpoch,
    );
    await addTurn(db, 'st2', 0, '独立规则来源');
    final stamp2 = await claimSourceStamp(db, 'st2', 'st2-u0');
    await putFactRow(
      db,
      assistant: 'S',
      kind: 'instruction',
      text: '依赖事实本身未过期',
      stream: 'st2',
      messageId: 'st2-u0',
      stamp: stamp2,
    );
    await putFactRow(
      db,
      assistant: 'S',
      kind: 'instruction',
      text: '依赖事实已过期',
      stream: 'st2',
      messageId: 'st2-u0',
      stamp: stamp2,
      until: '2026-12-18T00:00:00.000Z',
    );
    final validFactKey = factKeyFor('S', 'instruction', '依赖事实本身未过期', null);
    final expiredFactKey = factKeyFor(
      'S',
      'instruction',
      '依赖事实已过期',
      '2026-12-18T00:00:00.000Z',
    );
    await putClaimRow(
      db,
      assistant: 'S',
      statement: '依赖过期事实的规则',
      factKeys: [expiredFactKey],
      refRevisions: {expiredFactKey: 1},
    );
    final claimRead = await store.readEngineClaims(
      assistantId: 'S',
      now: now,
      permissions: _permissions(assistant: 'S'),
      purpose: MemoryEnginePurpose.preview,
      limit: 24,
    );
    verify(
      claimRead.usable.every((claim) => claim.statement != '依赖过期事实的规则'),
      'claim depending on an expired fact is hidden',
    );
    final consolidation = await store.readConsolidationInput(
      assistantId: 'S',
      now: now,
      permissions: _permissions(assistant: 'S'),
    );
    verify(
      consolidation.dirty &&
          consolidation.claims.every((claim) => claim.statement != '依赖过期事实的规则'),
      'expired claim dependency hides the claim and marks claims dirty',
    );
    verify(validFactKey.isNotEmpty, 'valid fact key derived');

    // C2. Durable scope authorization: an old generation=0 task cannot revive
    // after a toggle/revoke and a simulated restart.
    // Earlier boundary cases may share the queue; drain them first so this
    // assertion observes SA's scope bump alone (other assistants must survive).
    for (var i = 0; i < 64; i++) {
      final leftover = await store.claim(now);
      if (leftover == null) break;
      await store.finish(
        leftover,
        WriterTaskOutcome.cancelled,
        now,
        reason: 'c2_scope_drain',
      );
    }
    await addConversation(
      db,
      'sc',
      owner: 'SA',
      updatedAt: now.microsecondsSinceEpoch,
    );
    await addTurn(db, 'sc', 0, '切换权限前的旧消息');
    await store.observeCompleted(
      stream: 'sc',
      assistant: 'SA',
      assistantMessage: 'sc-a0',
      generation: 0,
      stillAllowed: () => true,
    );
    final bumped = await store.bumpScopeAuthorizationVersion(
      assistantId: 'SA',
      reason: 'permission_toggle',
    );
    verify(bumped >= 1, 'scope authorization version is durable');
    verify(
      await store.claim(now) == null,
      'pre-toggle generation=0 task cannot be claimed after a scope bump',
    );
    final revokedRow = await db
        .customSelect(
          "SELECT value FROM chat_storage_meta_rows WHERE key GLOB ? "
          "AND json_extract(value,'\$.stream')=? LIMIT 1",
          variables: [
            Variable<String>('memory.writer.v1.task.*'),
            Variable<String>('sc'),
          ],
        )
        .getSingleOrNull();
    final revokedValue = revokedRow == null
        ? null
        : jsonDecode(revokedRow.read<String>('value')) as Map;
    verify(
      revokedValue != null &&
          revokedValue['state'] == 'revoked' &&
          revokedValue['reason'] == 'scope_changed',
      'stale scope task is durably revoked instead of reviving',
    );
    await addTurn(db, 'sc', 4, '切换权限后的新消息');
    await store.observeCompleted(
      stream: 'sc',
      assistant: 'SA',
      assistantMessage: 'sc-a4',
      generation: 0,
      stillAllowed: () => true,
    );
    final freshTask = await store.claim(now);
    verify(
      freshTask != null && freshTask.stream == 'sc',
      'a new completion after the scope bump is claimable',
    );
    await store.finish(freshTask!, WriterTaskOutcome.cancelled, now);
    final revokedCount = await store.revokeWriterTasksForAssistant('SA');
    verify(revokedCount >= 1, 'revoke revokes the assistant task');
    verify(
      (await store.scopeAuthorizationVersion('SA')) > bumped,
      'revoke advances the durable scope authorization version',
    );

    // M2. Clear after reply A, delete A, then insert a new reply after the
    // prior user message U; U must not enter the writer window.
    await addConversation(
      db,
      'm2',
      owner: 'M',
      updatedAt: now.microsecondsSinceEpoch,
    );
    await addTurn(db, 'm2', 0, '清空前的旧用户消息', answerId: 'm2-a0');
    await store.observeCompleted(
      stream: 'm2',
      assistant: 'M',
      assistantMessage: 'm2-a0',
      generation: 0,
      stillAllowed: () => true,
    );
    await store.clearAutomatic(assistantId: 'M', now: now);
    await db.customStatement(
      'DELETE FROM message_part_rows WHERE revision_id=?',
      ['m2-a0'],
    );
    await db.customStatement('DELETE FROM message_rows WHERE id=?', ['m2-a0']);
    await db.customStatement(
      'INSERT INTO message_rows(id,conversation_id,role,timestamp,message_order,is_streaming,extras_json) VALUES(?,?,?,?,?,?,?)',
      ['m2-a2', 'm2', 'assistant', 1, 3, 0, '{}'],
    );
    await db.customStatement(
      "INSERT INTO message_part_rows(conversation_id,revision_id,ordinal,kind,payload,created_at,updated_at) VALUES(?,?,0,'text',?,1,1)",
      ['m2', 'm2-a2', '重新生成的回复'],
    );
    await MessageTimelineIndex(db).ensureConversation('m2');
    await store.observeCompleted(
      stream: 'm2',
      assistant: 'M',
      assistantMessage: 'm2-a2',
      generation: 0,
      stillAllowed: () => true,
    );
    final m2TaskRow = await db
        .customSelect(
          "SELECT value FROM chat_storage_meta_rows WHERE key GLOB ? "
          "AND json_extract(value,'\$.stream')=? LIMIT 1",
          variables: [
            Variable<String>('memory.writer.v1.task.*'),
            Variable<String>('m2'),
          ],
        )
        .getSingleOrNull();
    final m2Task = m2TaskRow == null
        ? null
        : jsonDecode(m2TaskRow.read<String>('value')) as Map;
    verify(
      m2Task != null && m2Task['start'] is int && (m2Task['start'] as int) >= 0,
      'deleted clear anchor still excludes the pre-clear user message',
    );
    verify(
      m2Task!['anchor'] == 'm2-u0',
      'clear boundary re-anchors on the last pre-clear message by raw order',
    );

    // M3. Continuity cache fingerprint covers content part edits even when
    // conversation and message updated_at stamps are unchanged.
    await addConversation(
      db,
      'fp',
      owner: 'K',
      updatedAt: now.microsecondsSinceEpoch,
    );
    await addActivityTurn(
      db,
      'fp',
      0,
      '我们决定缓存方案先用本地缓存。',
      '好的',
      now.microsecondsSinceEpoch,
    );
    final beforeEdit = await store.recentContinuityFingerprint(
      assistantId: 'K',
      currentStream: 'other',
      now: now,
    );
    await db.customStatement(
      'UPDATE message_part_rows SET payload=? WHERE revision_id=?',
      ['我们决定缓存方案改用远端缓存。', 'fp-u0'],
    );
    final afterEdit = await store.recentContinuityFingerprint(
      assistantId: 'K',
      currentStream: 'other',
      now: now,
    );
    verify(
      beforeEdit != afterEdit,
      'continuity fingerprint changes on part edit without updated_at change',
    );

    // D. removeActivity is bounded to the activity that existed at removal.
    await addConversation(
      db,
      'act',
      owner: 'R',
      updatedAt: now.microsecondsSinceEpoch,
    );
    await addActivityTurn(
      db,
      'act',
      0,
      '旧活动内容',
      '好的',
      now.microsecondsSinceEpoch,
    );
    verify(
      await store.removeActivity(stream: 'act', assistantId: 'R', now: now) ==
              1 &&
          await store.isActivityRemoved('act'),
      'activity removal applies to current activity',
    );
    await addTurn(db, 'act', 4, '移除后的全新活动');
    verify(
      !await store.isActivityRemoved('act'),
      'new activity after the removal boundary is not permanently suppressed',
    );
    verify(
      await store.removeActivity(stream: 'act', assistantId: 'R', now: now) ==
          1,
      'activity can be removed again after genuinely new activity',
    );

    // G. RC1 hides every model-invoked memory tool without leaking data.
    final manual = FakeManualPort();
    final closedEngine = MemoryEngine(
      store: store,
      manual: manual,
      now: () => now,
      permissionsFor: (assistantId, stream) =>
          _permissions(assistant: assistantId),
      allowMemoryWrites: () => false,
    );
    for (final name in [
      'memory_read',
      'memory_update',
      'memory_search_profile',
      'memory_edit',
      'memory_delete',
      'update_user_profile',
      'chat_search',
    ]) {
      final denied = await closedEngine.handleTool(
        name: name,
        args: {
          if (name == 'update_user_profile') ...{
            'key': 'preferred_language',
            'value': 'Chinese',
          },
          if (name == 'chat_search') 'query': 'synthetic',
        },
        assistantId: 'S',
        conversationId: 'st',
      );
      verify(
        denied != null &&
            denied.contains('tool_disabled') &&
            !denied.contains('"memories"') &&
            !denied.contains('"profile"') &&
            !denied.contains('"profileFields"') &&
            manual.profile.isEmpty,
        'RC1 rejects $name without returning private memory data',
      );
    }
  } finally {
    await db.close();
  }
}

/// Durable scope authorization isolation: per-assistant scope versions, a
/// restart that keeps valid pending work of assistants with different
/// versions, registry classification of the per-assistant keys and the
/// conservative handling of the legacy global key.
Future<void> memoryScopeAuthScenarios(
  Future<AppDatabase> Function() open,
) async {
  var db = await open();
  var store = MemoryWriterSqliteStore(db);
  final now = DateTime.utc(2026, 12, 20, 4);

  String scopeKeyFor(String assistantId) =>
      'memory.engine.v1.scopeauth.${base64Url.encode(utf8.encode(assistantId))}';

  Future<Map<String, dynamic>?> rawRow(String key) async {
    final row = await db
        .customSelect(
          'SELECT value FROM chat_storage_meta_rows WHERE key = ?',
          variables: [Variable<String>(key)],
        )
        .getSingleOrNull();
    return row == null
        ? null
        : jsonDecode(row.read<String>('value')) as Map<String, dynamic>;
  }

  Future<void> putRaw(String key, Map<String, Object?> value) =>
      db.customStatement(
        'INSERT INTO chat_storage_meta_rows(key,value) VALUES(?,?) '
        'ON CONFLICT(key) DO UPDATE SET value=excluded.value',
        [key, jsonEncode(value)],
      );

  Future<Map<String, dynamic>?> taskRow(String stream) async {
    final row = await db
        .customSelect(
          "SELECT value FROM chat_storage_meta_rows WHERE key GLOB ? "
          "AND json_extract(value,'\$.stream')=? LIMIT 1",
          variables: [
            Variable<String>('memory.writer.v1.task.*'),
            Variable<String>(stream),
          ],
        )
        .getSingleOrNull();
    return row == null
        ? null
        : jsonDecode(row.read<String>('value')) as Map<String, dynamic>;
  }

  /// Claims every currently claimable task and parks it as cancelled, so the
  /// caller observes exactly which queued work this process still authorizes.
  Future<List<WriterTask>> claimable() async {
    final tasks = <WriterTask>[];
    for (var i = 0; i < 64; i++) {
      final task = await store.claim(now);
      if (task == null) break;
      tasks.add(task);
      await store.finish(
        task,
        WriterTaskOutcome.cancelled,
        now,
        reason: 'scope_scenario',
      );
    }
    return tasks;
  }

  try {
    // Start from an empty queue: earlier scenarios share this database.
    await claimable();

    // A. A clear for assistant PA never invalidates assistant PB.
    await addConversation(
      db,
      'pa',
      owner: 'PA',
      updatedAt: now.microsecondsSinceEpoch,
    );
    await addTurn(db, 'pa', 0, '清空前的旧用户消息');
    await addConversation(
      db,
      'pb',
      owner: 'PB',
      updatedAt: now.microsecondsSinceEpoch,
    );
    await addTurn(db, 'pb', 0, '另一个助手的待处理消息');
    await store.observeCompleted(
      stream: 'pa',
      assistant: 'PA',
      assistantMessage: 'pa-a0',
      generation: 0,
      stillAllowed: () => true,
    );
    await store.observeCompleted(
      stream: 'pb',
      assistant: 'PB',
      assistantMessage: 'pb-a0',
      generation: 0,
      stillAllowed: () => true,
    );
    verify(
      await store.scopeAuthorizationVersion('PA') == 0 &&
          await store.scopeAuthorizationVersion('PB') == 0,
      'fresh assistants start without a scope authorization version',
    );
    verify(
      (await taskRow('pa'))?['state'] == 'pending' &&
          (await taskRow('pb'))?['state'] == 'pending',
      'both assistants queue a pending task',
    );
    await store.clearAutomatic(assistantId: 'PA', now: now);
    verify(
      await store.scopeAuthorizationVersion('PA') == 1,
      'clear advances only the cleared assistant scope version',
    );
    verify(
      await store.scopeAuthorizationVersion('PB') == 0,
      'clear leaves another assistant scope version untouched',
    );
    verify(
      (await taskRow('pa'))?['state'] == 'revoked',
      'the cleared assistant task is revoked',
    );
    verify(
      (await taskRow('pb'))?['state'] == 'pending',
      'another assistant task is not revoked by a clear',
    );
    final afterClear = await claimable();
    verify(
      afterClear.any((task) => task.stream == 'pb') &&
          afterClear.every((task) => task.stream != 'pa'),
      'only the other assistant task stays claimable after a clear',
    );

    // B. A revoke for PA revokes only PA's queue.
    await addTurn(db, 'pa', 4, '清空后的新用户消息');
    await store.observeCompleted(
      stream: 'pa',
      assistant: 'PA',
      assistantMessage: 'pa-a4',
      generation: 0,
      stillAllowed: () => true,
    );
    await addTurn(db, 'pb', 4, '另一助手的新待处理消息');
    await store.observeCompleted(
      stream: 'pb',
      assistant: 'PB',
      assistantMessage: 'pb-a4',
      generation: 0,
      stillAllowed: () => true,
    );
    verify(
      (await taskRow('pa'))?['scopeVersion'] == 1,
      'a task records the current scope version of its own assistant',
    );
    final revokedCount = await store.revokeWriterTasksForAssistant('PA');
    verify(revokedCount >= 1, 'revoke revokes the assistant task');
    verify(
      await store.scopeAuthorizationVersion('PA') == 2,
      'revoke advances only that assistant scope version',
    );
    verify(
      await store.scopeAuthorizationVersion('PB') == 0,
      'revoke leaves another assistant scope version untouched',
    );
    verify(
      (await taskRow('pa'))?['reason'] == 'write_scope_changed',
      'the revoked task records the write scope reason',
    );
    final afterRevoke = await claimable();
    verify(
      afterRevoke.length == 1 && afterRevoke.single.stream == 'pb',
      'another assistant pending task is still claimable after a revoke',
    );

    // A task row that raced the revoke still carrying the older recorded
    // version can never revive, and never affects the other assistant.
    await addTurn(db, 'pa', 8, '撤销后的新用户消息');
    await store.observeCompleted(
      stream: 'pa',
      assistant: 'PA',
      assistantMessage: 'pa-a8',
      generation: 0,
      stillAllowed: () => true,
    );
    await addTurn(db, 'pb', 8, '另一助手的第三条消息');
    await store.observeCompleted(
      stream: 'pb',
      assistant: 'PB',
      assistantMessage: 'pb-a8',
      generation: 0,
      stillAllowed: () => true,
    );
    await db.customStatement(
      "UPDATE chat_storage_meta_rows SET value=json_set(value,'\$.scopeVersion',1) "
      "WHERE key GLOB ? AND json_extract(value,'\$.stream')=?",
      ['memory.writer.v1.task.*', 'pa'],
    );
    final afterRace = await claimable();
    verify(
      afterRace.any((task) => task.stream == 'pb') &&
          afterRace.every((task) => task.stream != 'pa'),
      'a stale pre-revoke task never revives while the other assistant stays claimable',
    );
    verify(
      (await taskRow('pa'))?['reason'] == 'scope_changed',
      'a task older than its own assistant scope version is durably revoked',
    );

    // C. Restart: valid pending tasks survive for assistants whose scope
    // versions differ, and the store keeps comparing each task only with its
    // own assistant.
    await addConversation(
      db,
      'rc',
      owner: 'PC',
      updatedAt: now.microsecondsSinceEpoch,
    );
    await addTurn(db, 'rc', 0, '版本三助手的旧消息');
    await addConversation(
      db,
      'rd',
      owner: 'PD',
      updatedAt: now.microsecondsSinceEpoch,
    );
    await addTurn(db, 'rd', 0, '版本零助手的旧消息');
    for (var i = 0; i < 3; i++) {
      await store.bumpScopeAuthorizationVersion(
        assistantId: 'PC',
        reason: 'scope_scenario_restart',
      );
    }
    verify(
      await store.scopeAuthorizationVersion('PC') == 3 &&
          await store.scopeAuthorizationVersion('PD') == 0,
      'assistants carry different durable scope versions',
    );
    await store.observeCompleted(
      stream: 'rc',
      assistant: 'PC',
      assistantMessage: 'rc-a0',
      generation: 3,
      stillAllowed: () => true,
    );
    await store.observeCompleted(
      stream: 'rd',
      assistant: 'PD',
      assistantMessage: 'rd-a0',
      generation: 0,
      stillAllowed: () => true,
    );
    verify(
      (await taskRow('rc'))?['scopeVersion'] == 3 &&
          (await taskRow('rd'))?['scopeVersion'] == 0,
      'each task records its own assistant scope version',
    );
    await db.close();
    db = await open();
    store = MemoryWriterSqliteStore(db);
    final restarted = await claimable();
    verify(
      restarted.any(
            (task) =>
                task.stream == 'rc' &&
                task.assistant == 'PC' &&
                task.generation == 3,
          ) &&
          restarted.any(
            (task) =>
                task.stream == 'rd' &&
                task.assistant == 'PD' &&
                task.generation == 0,
          ),
      'a restart keeps valid pending tasks of differently versioned assistants claimable',
    );
    verify(
      (await taskRow('rc'))?['scopeVersion'] == 3,
      'a restart preserves the recorded per-assistant scope version',
    );

    // D. A legacy global scope authorization key is a conservative baseline:
    // it still invalidates older permits, keeps queued work recorded at that
    // version claimable after the upgrade, and is never written again.
    await putRaw('memory.engine.v1.scopeauth.v1', {
      'v': 1,
      'version': 4,
      'reason': 'legacy_permission_toggle',
      'at': 1,
    });
    verify(
      await store.scopeAuthorizationVersion('PD') == 4 &&
          await store.scopeAuthorizationVersion('PC') == 4,
      'the legacy global version is a conservative baseline for every assistant',
    );
    await addConversation(
      db,
      'le',
      owner: 'PE',
      updatedAt: now.microsecondsSinceEpoch,
    );
    await addTurn(db, 'le', 0, '旧版本基线内的任务消息');
    await addConversation(
      db,
      'lf',
      owner: 'PF',
      updatedAt: now.microsecondsSinceEpoch,
    );
    await addTurn(db, 'lf', 0, '旧版本基线下已失效的消息');
    await store.observeCompleted(
      stream: 'le',
      assistant: 'PE',
      assistantMessage: 'le-a0',
      generation: 4,
      stillAllowed: () => true,
    );
    await store.observeCompleted(
      stream: 'lf',
      assistant: 'PF',
      assistantMessage: 'lf-a0',
      generation: 0,
      stillAllowed: () => true,
    );
    verify(
      (await taskRow('le'))?['scopeVersion'] == 4,
      'a task queued after the upgrade records the legacy baseline',
    );
    await db.customStatement(
      "UPDATE chat_storage_meta_rows SET value=json_set(value,'\$.scopeVersion',3) "
      "WHERE key GLOB ? AND json_extract(value,'\$.stream')=?",
      ['memory.writer.v1.task.*', 'lf'],
    );
    final afterLegacy = await claimable();
    verify(
      afterLegacy.any((task) => task.stream == 'le') &&
          afterLegacy.every((task) => task.stream != 'lf'),
      'the legacy baseline keeps matching work and revokes older permits',
    );
    verify(
      (await taskRow('lf'))?['reason'] == 'scope_changed',
      'a permit older than the legacy baseline is revoked',
    );
    final aboveLegacy = await store.bumpScopeAuthorizationVersion(
      assistantId: 'PE',
      reason: 'scope_scenario_after_legacy',
    );
    verify(
      aboveLegacy == 5,
      'a per-assistant bump continues above the legacy baseline',
    );
    verify(
      (await rawRow('memory.engine.v1.scopeauth.v1'))?['version'] == 4,
      'the legacy global key is never written by this build',
    );
    verify(
      (await rawRow(scopeKeyFor('PE')))?['version'] == 5 &&
          (await rawRow(scopeKeyFor('PE')))?['assistant'] == 'PE' &&
          await store.scopeAuthorizationVersion('PF') == 4,
      'a per-assistant bump writes one scoped key and leaves other assistants at the legacy baseline',
    );

    // E. The device-local scope authorization rows belong to the volatile
    // registry: live scheduling cleanup keeps this device's own generations,
    // while a backup payload copy strips them.
    final scheduling = await db.customUpdate(
      MemoryRuntimeKeys.deleteSchedulingVolatileStatement,
    );
    verify(scheduling > 0, 'live scheduling cleanup removes scheduling rows');
    verify(
      (await rawRow(scopeKeyFor('PE'))) != null &&
          (await rawRow('memory.engine.v1.scopeauth.v1')) != null,
      'live scheduling cleanup preserves every scope authorization row',
    );
    verify(
      (await taskRow('le')) == null,
      'live scheduling cleanup still removes writer task rows',
    );
    await db.customStatement(MemoryRuntimeKeys.deleteVolatileStatement);
    verify(
      (await rawRow(scopeKeyFor('PE'))) == null &&
          (await rawRow('memory.engine.v1.scopeauth.v1')) == null,
      'backup payload cleanup strips both legacy and per-assistant scope rows',
    );
  } finally {
    await db.close();
  }
}

/// RC2 pure rules: parsing compatibility, cognition gates, continuity,
/// limited association, instruction scope and Core User Context.
void verifyRc2PureRules() {
  final partial = parseMemoryClaimResponse(
    '```json\n{"claims":[{"type":"project","statement":"用户在筹备迟雨咖啡馆","refs":["f1"]},'
    '{"type":"unknown","statement":"x","refs":["f1"]}]}\n```',
    allowedFactAliases: const {'f1'},
    permitsText: (_) => true,
  );
  verify(
    partial.status == MemoryClaimResponseStatus.valid &&
        partial.claims.length == 1 &&
        partial.rejectedCount == 1 &&
        partial.claims.single.when.isEmpty &&
        partial.claims.single.until == null,
    'RC2 parser accepts omitted optional fields and isolates invalid siblings',
  );
  final allRejected = parseMemoryClaimResponse(
    '{"claims":[{"type":"unknown","statement":"x","refs":["f1"]}]}',
    allowedFactAliases: const {'f1'},
    permitsText: (_) => true,
  );
  verify(
    allRejected.status == MemoryClaimResponseStatus.invalid &&
        allRejected.rejectedCount == 1 &&
        allRejected.failure == MemoryClaimParseFailure.allCandidatesRejected,
    'RC2 all rejected candidates are not treated as legal empty',
  );
  final now = DateTime.utc(2026, 12, 20);
  MemoryClaimEvidence ev(
    String key,
    String kind,
    String text,
    List<(String, String)> roots,
  ) => MemoryClaimEvidence(
    factKey: key,
    kind: kind,
    text: text,
    roots: [
      for (final root in roots)
        MemoryClaimRoot(rootStream: root.$1, normalizedSource: root.$2),
    ],
  );
  final direct = {
    'fact1': ev('fact1', 'fact', '用户和妹妹在杭州筹备迟雨咖啡馆', [('p1', '我在杭州筹备迟雨咖啡馆')]),
    'obs1': ev('obs1', 'observation', '小动画复用内置组件', [
      ('a1', 'a'),
      ('a2', 'a'),
      ('a3', 'a'),
    ]),
    'obs2': ev('obs2', 'observation', 'CSV 导出复用标准库', [
      ('a1', 'a'),
      ('a4', 'd'),
      ('a5', 'e'),
    ]),
    'instr': ev('instr', 'instruction', '以后简短回答', [('a6', '以后简短')]),
  };
  verify(
    validateMemoryClaimDraft(
          MemoryClaimDraft(
            type: MemoryClaimType.project,
            statement: '用户正在筹备迟雨咖啡馆',
            when: '当前项目',
            exceptions: const [],
            refs: const ['fact1'],
            until: null,
          ),
          direct,
          now,
        ) ==
        MemoryClaimReject.none,
    'RC2 project/background accepts one verified direct fact',
  );
  verify(
    validateMemoryClaimDraft(
          MemoryClaimDraft(
            type: MemoryClaimType.background,
            statement: '用户已经开业',
            when: '',
            exceptions: const [],
            refs: const ['fact1'],
            until: null,
          ),
          direct,
          now,
        ) ==
        MemoryClaimReject.planAsOutcome,
    'RC2 plan cannot become a completed outcome',
  );
  verify(
    validateMemoryClaimDraft(
          MemoryClaimDraft(
            type: MemoryClaimType.background,
            statement: '用户有什么背景',
            when: '',
            exceptions: const [],
            refs: const ['obs1'],
            until: null,
          ),
          direct,
          now,
        ) ==
        MemoryClaimReject.missingBackgroundEvidence,
    'RC2 background cannot be built from observation alone',
  );
  verify(
    validateMemoryClaimDraft(
          MemoryClaimDraft(
            type: MemoryClaimType.preference,
            statement: '倾向复用已有能力',
            when: '',
            exceptions: const [],
            refs: const ['obs1', 'obs2'],
            until: null,
          ),
          direct,
          now,
        ) ==
        MemoryClaimReject.none,
    'RC2 preference with three roots and three events passes',
  );
  verify(
    validateMemoryClaimDraft(
          MemoryClaimDraft(
            type: MemoryClaimType.preference,
            statement: '回答简短',
            when: '',
            exceptions: const [],
            refs: const ['instr'],
            until: null,
          ),
          direct,
          now,
        ) ==
        MemoryClaimReject.none,
    'RC2 explicit long-term preference via instruction passes',
  );
  verify(
    writerInstructionIsTaskScoped('这次回答短一些') &&
        !writerInstructionIsTaskScoped('以后回答短一些') &&
        isDurableInstructionText('默认使用中文'),
    'RC2 single-task requirement is not a durable instruction',
  );
  verify(
    memoryFactsCanonicallySame('我养了一只叫年糕的橘猫', '我养了一只橘猫，叫年糕') &&
        !memoryFactsCanonicallySame('年糕是一只橘猫', '年糕喜欢晒太阳'),
    'RC2 canonical same-fact matching is conservative',
  );
  verify(
    memoryFactExplicitlySupersedes(
          candidateText: '咖啡馆预算18万元',
          sourceText: '预算增加为18万元，旧的12万元不再适用',
          oldText: '咖啡馆预算12万元',
        ) &&
        !memoryFactExplicitlySupersedes(
          candidateText: '咖啡馆预算18万元',
          sourceText: '预算是18万元',
          oldText: '咖啡馆预算12万元',
        ),
    'RC2 explicit numeric update supersedes but a newer number alone does not',
  );
  final t0 = DateTime.utc(2026, 12, 20, 4);
  final recent = [
    MemoryContinuityCandidate(
      stream: 'cafe',
      title: '咖啡馆',
      snippets: const ['我们准备在杭州开咖啡馆，讨论买一送一。'],
      updatedAtMicros: t0
          .subtract(const Duration(minutes: 80))
          .microsecondsSinceEpoch,
      lastUserAtMicros: t0
          .subtract(const Duration(minutes: 80))
          .microsecondsSinceEpoch,
    ),
    MemoryContinuityCandidate(
      stream: 'decor',
      title: '装修',
      snippets: const ['我喜欢安静温暖的装修，不喜欢网红店。'],
      updatedAtMicros: t0
          .subtract(const Duration(minutes: 40))
          .microsecondsSinceEpoch,
      lastUserAtMicros: t0
          .subtract(const Duration(minutes: 40))
          .microsecondsSinceEpoch,
    ),
    MemoryContinuityCandidate(
      stream: 'decision',
      title: '开业活动',
      snippets: const ['我们最后决定不做买一送一，也不请网红探店。', '开业第一周举办雨天来信活动，客人给一年后的自己写信。'],
      updatedAtMicros: t0
          .subtract(const Duration(minutes: 4))
          .microsecondsSinceEpoch,
      lastUserAtMicros: t0
          .subtract(const Duration(minutes: 4))
          .microsecondsSinceEpoch,
    ),
  ];
  final decisionSelection = memorySelectDefaults(
    query: '刚才那个决定，如果真的实施起来，最容易被我们忽略的三个问题是什么？',
    instructions: const [],
    facts: const [],
    claims: const [],
    continuity: recent,
    budgetTokens: 600,
    now: t0,
  );
  verify(
    decisionSelection.continuityStreams.contains('decision') &&
        decisionSelection.items.any((item) => item.contains('雨天来信')) &&
        decisionSelection.clarifyHint == null,
    'RC2 recent decision survives into selected context',
  );
  final ambiguousRecent = memorySelectDefaults(
    query: '刚才那个决定是什么？',
    instructions: const [],
    facts: const [],
    claims: const [],
    continuity: [
      MemoryContinuityCandidate(
        stream: 'd1',
        title: 'a',
        snippets: const ['我们最后决定采用方案甲。'],
        updatedAtMicros: t0
            .subtract(const Duration(minutes: 3))
            .microsecondsSinceEpoch,
      ),
      MemoryContinuityCandidate(
        stream: 'd2',
        title: 'b',
        snippets: const ['我们最终决定采用方案乙。'],
        updatedAtMicros: t0
            .subtract(const Duration(minutes: 4))
            .microsecondsSinceEpoch,
      ),
    ],
    budgetTokens: 600,
    now: t0,
  );
  verify(
    ambiguousRecent.items.isEmpty &&
        ambiguousRecent.clarifyHint == clarifyContinuationHint,
    'RC2 two close independent decisions still require clarification',
  );
  final facts = const [
    MemoryRelevantFact(
      id: 'f1',
      kind: 'fact',
      text: '迟雨咖啡馆有一款内部研发的招牌饮品，叫雾岛七号，主要原料是桂花、柚子和冷萃咖啡。',
    ),
    MemoryRelevantFact(id: 'f2', kind: 'fact', text: '迟雨咖啡馆的开业活动是雨天来信。'),
    MemoryRelevantFact(id: 'f3', kind: 'fact', text: '迟雨咖啡馆预算为18万元。'),
  ];
  final claims = const [
    MemoryRelevantClaim(
      id: 'p1',
      type: MemoryClaimType.project,
      statement: '用户在筹备迟雨咖啡馆',
      when: '当前项目',
      exceptions: [],
      refs: ['f1', 'f2', 'f3'],
    ),
    MemoryRelevantClaim(
      id: 'pref',
      type: MemoryClaimType.preference,
      statement: '开发小型软件功能时倾向复用已有依赖',
      when: '开发小型软件功能',
      exceptions: [],
    ),
  ];
  final indirect = memorySelectDefaults(
    query: '我们店里那个自己想出来的饮料叫什么名字？',
    instructions: const [],
    facts: facts,
    claims: claims,
    continuity: const [],
    budgetTokens: 800,
    now: t0,
  );
  verify(
    indirect.items.any((item) => item.contains('雾岛七号')),
    'RC2 generic concept anchors recover an indirect description',
  );
  final linked = memorySelectDefaults(
    query: '帮我给咖啡馆写开业邀请函文案',
    instructions: const [],
    facts: facts,
    claims: claims,
    continuity: const [],
    budgetTokens: 800,
    now: t0,
  );
  verify(
    linked.items.any((item) => item.contains('雨天来信')) &&
        linked.items.any((item) => item.contains('18万元')) &&
        !linked.items.any((item) => item.contains('开发小型软件功能')),
    'RC2 one-hop linked project facts expand while domain-mismatched claims stay out',
  );
  final core = memorySelectDefaults(
    query: '按照你对我的了解，帮我写一段开场白',
    instructions: const [],
    facts: facts,
    claims: claims,
    continuity: const [],
    budgetTokens: 800,
    now: t0,
    coreProfileLines: const ['preferred_language: zh-CN', 'gender: female'],
  );
  verify(
    core.items.any((item) => item.startsWith('Core User Context')) &&
        core.coreContextCount > 0 &&
        !core.items.any((item) => item.contains('gender')),
    'RC2 core context is bounded and excludes private profile keys',
  );
  final unrelated = memorySelectDefaults(
    query: '海洋是什么？',
    instructions: const [],
    facts: facts,
    claims: claims,
    continuity: const [],
    budgetTokens: 800,
    now: t0,
    coreProfileLines: const ['preferred_language: zh-CN'],
  );
  verify(
    unrelated.items.isEmpty,
    'RC2 ordinary unrelated question does not receive personal core context',
  );
  final meta = MemorySelectionMeta.fromJson(
    MemorySelectionMeta(
      at: t0,
      outcome: 'selected',
      instructionCount: 1,
      factCount: 2,
      claimCount: 1,
      coreContextCount: 1,
      itemCount: 4,
      estimatedTokens: 80,
      usedRecentContinuity: true,
      usedCoreContext: true,
      clarified: false,
      permissionExcluded: false,
      budgetExcluded: true,
      truncated: false,
    ).toJson(),
  );
  verify(
    meta != null &&
        meta.outcome == 'selected' &&
        meta.factCount == 2 &&
        meta.coreContextCount == 1 &&
        meta.usedRecentContinuity &&
        meta.budgetExcluded,
    'RC2 selection metadata round-trips content-free counters',
  );
}

/// RC2 database scenarios: diagnosis/recovery, fact consolidation, project
/// update, cross-task preference, recent decision selection and core context.
Future<void> memoryEngineRc2Scenarios(
  Future<AppDatabase> Function() open,
) async {
  final db = await open();
  try {
    final clock = DateTime.utc(2026, 12, 20, 4);
    final store = MemoryWriterSqliteStore(db);

    // C03 + F01/F03: a one-direct-fact project claim is valid; two-batch
    // rebuild diagnostics and resume preserve old conclusions on failure.
    final manualG = FakeManualPort();
    final engineG = MemoryEngine(
      store: store,
      manual: manualG,
      now: () => clock,
      permissionsFor: (assistantId, stream) =>
          _forAssistant(_permissions(), assistantId),
    );
    await addConversation(db, 'g1', owner: 'G');
    await addTurn(db, 'g1', 0, '我和妹妹在杭州筹备一家叫迟雨的咖啡馆。');
    verify(
      await extract(
            store,
            clock,
            'g1',
            'g1-a0',
            '用户和妹妹在杭州筹备迟雨咖啡馆',
            owner: 'G',
            kind: 'fact',
          ) ==
          WriterTaskOutcome.done,
      'RC2 project direct fact stored',
    );
    final projectModel = ScriptedModel()
      ..responses.add(
        claimJson('用户在杭州筹备迟雨咖啡馆', type: 'project', when: '当前项目', refs: ['f1']),
      );
    verify(
      await engineG.consolidateClaims(
            assistantId: 'G',
            generate: projectModel.call,
          ) ==
          MemoryConsolidationOutcome.applied,
      'RC2 project claim accepted from one direct fact',
    );
    verify(
      (await engineG.recall(
        assistantId: 'G',
        stream: 'g1',
        purpose: MemoryEnginePurpose.preview,
      )).claims.any((claim) => claim.type == MemoryClaimType.project),
      'RC2 project claim becomes visible',
    );
    final diagG = await engineG.claimRebuildDiagnostic(assistantId: 'G');
    verify(
      diagG?.errorCode == 'applied' &&
          diagG?.stage == MemoryConsolidationStage.commit,
      'RC2 successful consolidation records safe diagnostic',
    );

    // Rebuild with two batches: first call fails, progress remains 0/2 and old
    // valid claims survive; resume calls only the missing batches.
    for (var i = 1; i <= 7; i++) {
      final stream = 'gr$i';
      await addConversation(db, stream, owner: 'G');
      await addTurn(db, stream, 0, '项目事实材料编号 $i');
      verify(
        await extract(
              store,
              clock,
              stream,
              '$stream-a0',
              '迟雨项目材料编号 $i',
              owner: 'G',
              kind: 'fact',
            ) ==
            WriterTaskOutcome.done,
        'RC2 rebuild material $i',
      );
    }
    final failingRebuild = ScriptedModel()..failCalls.add(0);
    verify(
      await engineG.consolidateClaims(
            assistantId: 'G',
            generate: failingRebuild.call,
            rebuild: true,
            force: true,
          ) ==
          MemoryConsolidationOutcome.failed,
      'RC2 rebuild first batch failure reported',
    );
    final failedDiag = await engineG.claimRebuildDiagnostic(assistantId: 'G');
    verify(
      failedDiag?.errorCode == 'model_call_failed' &&
          failedDiag?.batchTotal == 2 &&
          failedDiag?.batchIndex == 0 &&
          failedDiag?.oldClaimsPreserved == true,
      'RC2 rebuild failure diagnostic names stage and batch',
    );
    final failedProgress = await engineG.claimRebuildProgress(assistantId: 'G');
    verify(
      failedProgress.completed == 0 && failedProgress.total == 2,
      'RC2 failed first batch leaves 0/2 progress',
    );
    verify(
      (await engineG.recall(
        assistantId: 'G',
        stream: 'g1',
        purpose: MemoryEnginePurpose.preview,
      )).claims.any((claim) => claim.statement == '用户在杭州筹备迟雨咖啡馆'),
      'RC2 failed rebuild keeps old valid claim',
    );
    final resumeRebuild = ScriptedModel()
      ..responses.add(
        claimJson('迟雨项目背景综合一', type: 'project', when: '当前项目', refs: ['f1']),
      )
      ..responses.add(
        claimJson('迟雨项目背景综合二', type: 'project', when: '当前项目', refs: ['f2']),
      );
    verify(
      await engineG.consolidateClaims(
                assistantId: 'G',
                generate: resumeRebuild.call,
                rebuild: true,
                force: true,
              ) ==
              MemoryConsolidationOutcome.applied &&
          resumeRebuild.calls == 2,
      'RC2 resumed rebuild covers both batches and commits',
    );
    final resumedDiag = await engineG.claimRebuildDiagnostic(assistantId: 'G');
    verify(
      resumedDiag?.errorCode == 'applied' &&
          resumedDiag?.completedBatches == 2 &&
          resumedDiag?.totalBatches == 2 &&
          !resumedDiag!.oldClaimsPreserved,
      'RC2 successful rebuild records completed/total and published state',
    );
    verify(
      (await engineG.claimRebuildProgress(assistantId: 'G')).total == 0,
      'RC2 committed rebuild clears durable progress',
    );

    // Corrupt draft rows never count as completed batches.
    final inputG = await store.readConsolidationInput(
      assistantId: 'G',
      now: clock,
      permissions: _forAssistant(_permissions(), 'G'),
    );
    await store.startClaimRebuild(
      assistantId: 'G',
      snapshot: inputG.snapshot,
      totalBatches: 2,
    );
    await store.writeClaimRebuildBatch(
      assistantId: 'G',
      snapshot: inputG.snapshot,
      batch: 0,
      drafts: const [],
    );
    verify(
      (await store.readClaimRebuildState('G')).completed.length == 1,
      'RC2 explicit empty batch is intact progress',
    );
    await db.customStatement(
      "UPDATE chat_storage_meta_rows SET value='{bad' "
      "WHERE key GLOB 'memory.engine.v1.claimdraft.*'",
    );
    final corruptState = await store.readClaimRebuildState('G');
    verify(
      corruptState.completed.isEmpty &&
          (await store.readClaimRebuildProgress('G')).completed == 0,
      'RC2 corrupt draft row is not counted as completed',
    );
    await store.abortClaimRebuild('G');

    // C02: canonical duplicate facts merge evidence, new predicates stay apart.
    final manualN = FakeManualPort();
    final engineN = MemoryEngine(
      store: store,
      manual: manualN,
      now: () => clock,
      permissionsFor: (assistantId, stream) =>
          _forAssistant(_permissions(), assistantId),
    );
    await addConversation(db, 'n1', owner: 'N');
    await addTurn(db, 'n1', 0, '我养了一只叫年糕的橘猫。');
    await addConversation(db, 'n2', owner: 'N');
    await addTurn(db, 'n2', 0, '我养了一只橘猫，叫年糕。');
    await addConversation(db, 'n3', owner: 'N');
    await addTurn(db, 'n3', 0, '我家那只叫年糕的橘猫其实很胆小。');
    for (final item in [('n1', '用户养了一只叫年糕的橘猫'), ('n2', '用户养了一只橘猫，叫年糕')]) {
      verify(
        await extract(
              store,
              clock,
              item.$1,
              '${item.$1}-a0',
              item.$2,
              owner: 'N',
              kind: 'fact',
            ) ==
            WriterTaskOutcome.done,
        'RC2 duplicate fact extracted ${item.$1}',
      );
    }
    final mergedFacts = (await engineN.recall(
      assistantId: 'N',
      stream: 'n1',
      purpose: MemoryEnginePurpose.preview,
    )).facts;
    verify(
      mergedFacts.length == 1 && mergedFacts.single.refs.length == 2,
      'RC2 canonically identical fact merges independent source refs',
    );
    verify(
      await extract(
            store,
            clock,
            'n3',
            'n3-a0',
            '年糕是一只胆小的橘猫',
            owner: 'N',
            kind: 'fact',
          ) ==
          WriterTaskOutcome.done,
      'RC2 distinct cat attribute extracted',
    );
    verify(
      (await engineN.recall(
            assistantId: 'N',
            stream: 'n1',
            purpose: MemoryEnginePurpose.preview,
          )).facts.length ==
          2,
      'RC2 distinct predicates are not over-merged',
    );

    // C04: three independent tasks enter one synthesis prompt and form a
    // preference; revoking one cited source removes the claim.
    final manualPreference = FakeManualPort();
    final enginePreference = MemoryEngine(
      store: store,
      manual: manualPreference,
      now: () => clock,
      permissionsFor: (assistantId, stream) =>
          _forAssistant(_permissions(), assistantId),
    );
    final tasks = [
      ('t1', '做小型 Flutter 动画时优先复用内置组件。', '小型动画优先复用内置组件'),
      ('t2', '导出一个简单 CSV 时优先复用标准库。', '简单 CSV 导出优先复用标准库'),
      ('t3', '读取简单配置时不要引入完整管理框架。', '简单配置读取不引入完整管理框架'),
    ];
    for (final task in tasks) {
      await addConversation(db, task.$1, owner: 'T');
      await addTurn(db, task.$1, 0, task.$2);
      verify(
        await extract(
              store,
              clock,
              task.$1,
              '${task.$1}-a0',
              task.$3,
              owner: 'T',
              kind: 'observation',
            ) ==
            WriterTaskOutcome.done,
        'RC2 cross-task evidence ${task.$1}',
      );
    }
    final prefModel = ScriptedModel()
      ..responses.add(
        claimJson(
          '处理小型软件功能时，通常优先复用已有能力和标准库，重视减少额外依赖与维护成本',
          type: 'preference',
          when: '处理小型软件功能时',
          exceptions: ['需要专用高性能能力时'],
          refs: ['f1', 'f2', 'f3'],
        ),
      );
    verify(
      await enginePreference.consolidateClaims(
            assistantId: 'T',
            generate: prefModel.call,
          ) ==
          MemoryConsolidationOutcome.applied,
      'RC2 three-task preference claim applies',
    );
    verify(
      prefModel.prompts.single.contains('小型动画优先复用内置组件') &&
          prefModel.prompts.single.contains('简单 CSV 导出优先复用标准库') &&
          prefModel.prompts.single.contains('简单配置读取不引入完整管理框架'),
      'RC2 actual synthesis prompt contains all three independent task facts',
    );
    var prefRecall = await enginePreference.recall(
      assistantId: 'T',
      stream: 't1',
      purpose: MemoryEnginePurpose.preview,
    );
    verify(
      prefRecall.claims.any(
        (claim) =>
            claim.type == MemoryClaimType.preference &&
            claim.exceptions.isNotEmpty,
      ),
      'RC2 preference with conditions and exception is visible',
    );
    final forgetTicket = await enginePreference.previewForget(
      assistantId: 'T',
      targets: const [
        MemoryEngineExclusionTarget(stream: 't3', messageId: 't3-u0'),
      ],
    );
    verify(
      await enginePreference.confirmForget(forgetTicket) != null,
      'RC2 forget one preference supporting source',
    );
    prefRecall = await enginePreference.recall(
      assistantId: 'T',
      stream: 't1',
      purpose: MemoryEnginePurpose.preview,
    );
    verify(
      prefRecall.claims.every(
        (claim) => !claim.statement.contains('处理小型软件功能时，通常优先复用已有能力'),
      ),
      'RC2 preference hides immediately after support drops below three events',
    );

    // C05: project facts synthesize, explicit budget update retires the old
    // value and old dependent claim.
    final manualP = FakeManualPort();
    final engineP = MemoryEngine(
      store: store,
      manual: manualP,
      now: () => clock,
      permissionsFor: (assistantId, stream) =>
          _forAssistant(_permissions(), assistantId),
    );
    final projectFacts = [
      ('p1', '我和妹妹在杭州筹备一家叫迟雨的咖啡馆。', '用户和妹妹在杭州筹备迟雨咖啡馆'),
      ('p2', '咖啡馆的预算一开始是12万元。', '迟雨咖啡馆预算12万元'),
      ('p3', '我希望装修安静温暖，不喜欢网红风格。', '迟雨咖啡馆偏好安静温暖的装修风格'),
    ];
    for (final item in projectFacts) {
      await addConversation(db, item.$1, owner: 'P');
      await addTurn(db, item.$1, 0, item.$2);
      verify(
        await extract(
              store,
              clock,
              item.$1,
              '${item.$1}-a0',
              item.$3,
              owner: 'P',
              kind: 'fact',
            ) ==
            WriterTaskOutcome.done,
        'RC2 project fact ${item.$1}',
      );
    }
    final projectSynthesis = ScriptedModel()
      ..responses.add(
        claimJson(
          '用户和妹妹在杭州筹备迟雨咖啡馆，初始预算12万元，偏好安静温暖的装修',
          type: 'project',
          when: '当前项目',
          refs: ['f1', 'f2', 'f3'],
        ),
      );
    verify(
      await engineP.consolidateClaims(
            assistantId: 'P',
            generate: projectSynthesis.call,
          ) ==
          MemoryConsolidationOutcome.applied,
      'RC2 project synthesis claim applies',
    );
    verify(
      projectSynthesis.prompts.single.contains('迟雨咖啡馆预算12万元') &&
          projectSynthesis.prompts.single.contains('安静温暖的装修'),
      'RC2 project synthesis prompt receives linked facts',
    );
    await addConversation(db, 'p4', owner: 'P');
    await addTurn(db, 'p4', 0, '预算增加为18万元，旧的12万元不再适用。');
    verify(
      await extract(
            store,
            clock,
            'p4',
            'p4-a0',
            '迟雨咖啡馆预算18万元',
            owner: 'P',
            kind: 'fact',
          ) ==
          WriterTaskOutcome.done,
      'RC2 updated project budget fact saved',
    );
    final afterUpdate = await engineP.recall(
      assistantId: 'P',
      stream: 'p1',
      purpose: MemoryEnginePurpose.preview,
    );
    verify(
      afterUpdate.facts.any((fact) => fact.text.contains('18万元')) &&
          afterUpdate.facts.every((fact) => !fact.text.contains('12万元')) &&
          afterUpdate.claims.every(
            (claim) => !claim.statement.contains('初始预算12万元'),
          ),
      'RC2 explicit budget update retires old value and dependent claim',
    );

    // R01/R04/R05/K/U04 through the actual last-mile selection entry.
    final manualU = FakeManualPort()
      ..profile.add(
        UserProfileField(
          key: 'preferred_language',
          value: 'zh-CN',
          source: MemorySource.manual,
          updatedAt: clock,
        ),
      );
    final engineU = MemoryEngine(
      store: store,
      manual: manualU,
      now: () => clock,
      permissionsFor: (assistantId, stream) {
        if (stream == 'temp') {
          return _forAssistant(_permissions(temporary: true), assistantId);
        }
        return _forAssistant(_permissions(), assistantId);
      },
    );
    await addConversation(
      db,
      'ucur',
      owner: 'U',
      updatedAt: clock
          .subtract(const Duration(minutes: 1))
          .microsecondsSinceEpoch,
    );
    await addConversation(
      db,
      'ucafe',
      owner: 'U',
      title: '咖啡馆',
      updatedAt: clock
          .subtract(const Duration(minutes: 80))
          .microsecondsSinceEpoch,
    );
    await addActivityTurn(
      db,
      'ucafe',
      0,
      '我们准备在杭州开咖啡馆，讨论买一送一。',
      '好的',
      clock.subtract(const Duration(minutes: 80)).microsecondsSinceEpoch,
    );
    await addConversation(
      db,
      'udecor',
      owner: 'U',
      title: '装修',
      updatedAt: clock
          .subtract(const Duration(minutes: 40))
          .microsecondsSinceEpoch,
    );
    await addActivityTurn(
      db,
      'udecor',
      0,
      '我喜欢安静温暖的装修，不喜欢网红店。',
      '好的',
      clock.subtract(const Duration(minutes: 40)).microsecondsSinceEpoch,
    );
    await addConversation(
      db,
      'udecision',
      owner: 'U',
      title: '开业活动',
      updatedAt: clock
          .subtract(const Duration(minutes: 4))
          .microsecondsSinceEpoch,
    );
    await addActivityTurn(
      db,
      'udecision',
      0,
      '我们最后决定不做买一送一，也不请网红探店。开业第一周举办雨天来信活动，客人给一年后的自己写信。',
      '好的',
      clock.subtract(const Duration(minutes: 4)).microsecondsSinceEpoch,
    );
    final recentSelection = await selectMemoryBlockForHostRequest(
      engine: engineU,
      assistantId: 'U',
      stream: 'ucur',
      hostMessages: const [
        {'role': 'user', 'content': '刚才那个决定，如果真的实施起来，最容易被我们忽略的三个问题是什么？'},
      ],
      hostTools: const [],
      estimateInputTokens: (_, _) => 80,
      contextWindow: 8192,
      maxTokens: null,
      maxOutput: null,
      memoryBudgetTokens: 800,
      temporaryStreams: const {},
      recordSelection: true,
    );
    verify(
      recentSelection.block.contains('雨天来信') &&
          recentSelection.block.contains('不做买一送一'),
      'RC2 actual selection block contains the latest decision and detail',
    );
    var selectionMeta = await engineU.lastSelectionMeta(assistantId: 'U');
    verify(
      selectionMeta?.outcome == 'selected' &&
          selectionMeta?.usedRecentContinuity == true &&
          selectionMeta!.factCount == 0,
      'RC2 actual selection records metadata instead of content',
    );
    final previewSelection = await selectMemoryBlockForHostRequest(
      engine: engineU,
      assistantId: 'U',
      stream: 'ucur',
      hostMessages: const [
        {'role': 'user', 'content': '换个话题，海洋是什么？'},
      ],
      hostTools: const [],
      estimateInputTokens: (_, _) => 80,
      contextWindow: 8192,
      maxTokens: null,
      maxOutput: null,
      memoryBudgetTokens: 800,
      temporaryStreams: const {},
      recordSelection: false,
    );
    verify(
      previewSelection.block.isEmpty,
      'RC2 unrelated preview injects no memory',
    );
    selectionMeta = await engineU.lastSelectionMeta(assistantId: 'U');
    verify(
      selectionMeta?.outcome == 'selected' &&
          selectionMeta?.usedRecentContinuity == true,
      'RC2 preview does not overwrite actual outbound selection metadata',
    );
    final tempSelection = await selectMemoryBlockForHostRequest(
      engine: engineU,
      assistantId: 'U',
      stream: 'temp',
      hostMessages: const [
        {'role': 'user', 'content': '刚才那个决定是什么？'},
      ],
      hostTools: const [],
      estimateInputTokens: (_, _) => 80,
      contextWindow: 8192,
      maxTokens: null,
      maxOutput: null,
      memoryBudgetTokens: 800,
      temporaryStreams: const {},
      recordSelection: true,
    );
    verify(
      tempSelection.block.isEmpty,
      'RC2 temporary stream gets no memory block',
    );
    selectionMeta = await engineU.lastSelectionMeta(assistantId: 'U');
    verify(
      selectionMeta?.outcome == 'denied' &&
          selectionMeta?.permissionExcluded == true &&
          selectionMeta!.itemCount == 0,
      'RC2 temporary/denied actual dispatch records zero metadata',
    );

    // Core User Context on an explicit personalization request, using a
    // verified project claim and safe profile line; ordinary questions get none.
    await addConversation(db, 'u1', owner: 'U');
    await addTurn(db, 'u1', 0, '我在筹备一家叫迟雨的咖啡馆。');
    verify(
      await extract(
            store,
            clock,
            'u1',
            'u1-a0',
            '用户在筹备迟雨咖啡馆',
            owner: 'U',
            kind: 'fact',
          ) ==
          WriterTaskOutcome.done,
      'RC2 core context project fact',
    );
    final coreModel = ScriptedModel()
      ..responses.add(
        claimJson('用户在筹备迟雨咖啡馆', type: 'project', when: '当前项目', refs: ['f1']),
      );
    verify(
      await engineU.consolidateClaims(
            assistantId: 'U',
            generate: coreModel.call,
          ) ==
          MemoryConsolidationOutcome.applied,
      'RC2 core context project claim',
    );
    final coreSelection = await selectMemoryBlockForHostRequest(
      engine: engineU,
      assistantId: 'U',
      stream: 'ucur',
      hostMessages: const [
        {'role': 'user', 'content': '按照你对我的了解，帮我写一段开场白'},
      ],
      hostTools: const [],
      estimateInputTokens: (_, _) => 80,
      contextWindow: 8192,
      maxTokens: null,
      maxOutput: null,
      memoryBudgetTokens: 800,
      temporaryStreams: const {},
      recordSelection: true,
    );
    verify(
      coreSelection.block.contains('Core User Context') &&
          coreSelection.block.contains('preferred_language') &&
          coreSelection.block.contains('迟雨咖啡馆'),
      'RC2 personalization request receives bounded Core User Context',
    );
    final coreMeta = await engineU.lastSelectionMeta(assistantId: 'U');
    verify(
      coreMeta?.usedCoreContext == true && coreMeta!.coreContextCount > 0,
      'RC2 Core User Context usage is counted in selection metadata',
    );
    final unrelatedAfterCore = await selectMemoryBlockForHostRequest(
      engine: engineU,
      assistantId: 'U',
      stream: 'ucur',
      hostMessages: const [
        {'role': 'user', 'content': '海洋是什么？'},
      ],
      hostTools: const [],
      estimateInputTokens: (_, _) => 80,
      contextWindow: 8192,
      maxTokens: null,
      maxOutput: null,
      memoryBudgetTokens: 800,
      temporaryStreams: const {},
      recordSelection: true,
    );
    verify(
      unrelatedAfterCore.block.isEmpty,
      'RC2 unrelated question never leaks core/profile context',
    );

    // R05: single-task instructions stay out of general defaults even for old
    // rows; new material clears an old deterministic-failure backoff.
    final manualI = FakeManualPort();
    final engineI = MemoryEngine(
      store: store,
      manual: manualI,
      now: () => clock,
      permissionsFor: (assistantId, stream) =>
          _forAssistant(_permissions(), assistantId),
    );
    await addConversation(db, 'i1', owner: 'I');
    await addTurn(db, 'i1', 0, '这个任务里回答短一点。');
    await putFactRow(
      db,
      assistant: 'I',
      kind: 'instruction',
      text: '这次回答短一点',
      stream: 'i1',
      messageId: 'i1-u0',
      stamp: await claimSourceStamp(db, 'i1', 'i1-u0'),
    );
    final general = await engineI.recall(
      assistantId: 'I',
      stream: 'i1',
      purpose: MemoryEnginePurpose.preview,
    );
    verify(
      general.instructions.every((text) => text != '这次回答短一点'),
      'RC2 old single-task instruction is not a global default',
    );
    final scopedQuery = await engineI.recallInstructionDefaults(
      'I',
      MemoryEnginePurpose.preview,
      stream: 'i1',
      query: '这次回答短一点可以吗，回答短一点',
      budgetTokens: 300,
    );
    verify(
      scopedQuery.any((item) => item.contains('这次回答短一点')),
      'RC2 scoped instruction can match a relevant query',
    );
    await store.recordClaimConsolidationFailure(
      assistantId: 'G',
      now: clock,
      reason: 'failed',
    );
    verify(
      !await store.claimConsolidationDue(
        'G',
        clock.add(const Duration(seconds: 30)),
      ),
      'RC2 deterministic failure backs off automatically',
    );
    await addConversation(db, 'gnew', owner: 'G');
    await addTurn(db, 'gnew', 0, '新的项目事实材料');
    verify(
      await extract(
            store,
            clock,
            'gnew',
            'gnew-a0',
            '迟雨项目新的证据',
            owner: 'G',
            kind: 'fact',
          ) ==
          WriterTaskOutcome.done,
      'RC2 new material fact saved',
    );
    verify(
      await store.claimConsolidationDue(
        'G',
        clock.add(const Duration(seconds: 30)),
      ),
      'RC2 new material clears old consolidation backoff for one fresh attempt',
    );
  } finally {
    await db.close();
  }
}
