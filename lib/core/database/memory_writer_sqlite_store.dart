import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart';
import 'package:uuid/uuid.dart';

import '../services/memory/memory_cognition.dart';
import '../services/memory/memory_engine_models.dart';
import '../services/memory/memory_engine_policy.dart';
import '../services/memory/memory_relevance.dart';
import '../services/memory/memory_writer_response.dart';
import '../services/memory/memory_writer_window.dart';
import '../services/memory/memory_writer_worker.dart';
import 'app_database.dart';
import 'message_timeline_index.dart';

typedef _SourceRow = ({String id, String stamp, String? text, bool oversized});

/// R2 isolation: versioned records in the existing local metadata table.
/// No legacy cache, backup-merge path, or production recall reads these keys.
/// Text is held only for candidates, not in task checkpoints or receipts.
final class MemoryWriterSqliteStore implements WriterTasks {
  MemoryWriterSqliteStore(this._db);

  final AppDatabase _db;
  static const _prefix = 'memory.writer.v1.';
  static const _tasks = '${_prefix}task.';
  static const _facts = '${_prefix}fact.';
  static const _enginePrefix = 'memory.engine.v1.';
  static const _excluded = '${_enginePrefix}exclude.';
  static const _removedActivity = '${_enginePrefix}activity.';
  static const _corrections = '${_enginePrefix}corrected.';
  static const _claims = '${_enginePrefix}claim.';
  static const _claimDirty = '${_enginePrefix}claimdirty.';
  static const _claimCorrected = '${_enginePrefix}claimcorrected.';
  static const _claimDraft = '${_enginePrefix}claimdraft.';
  static const _claimRebuild = '${_enginePrefix}claimrebuild.';
  static const _clearBoundary = '${_enginePrefix}boundary.';
  static const _learningGeneration = '${_enginePrefix}generation.';
  static const _uuid = Uuid();

  /// In-process mutation epoch for the R5 selection cache. Cross-process or
  /// external edits are caught by dependency revalidation instead.
  int _mutationEpoch = 0;
  int get mutationEpoch => _mutationEpoch;

  void _bumpEpoch() => _mutationEpoch++;

  String _key(String id) => base64Url.encode(utf8.encode(id));
  String _taskKey(String stream) => '$_tasks${_key(stream)}';
  String _digest(Object? input) =>
      sha256.convert(utf8.encode(jsonEncode(input))).toString();

  Future<Map<String, dynamic>?> _get(String key) async {
    final row = await _db
        .customSelect(
          'SELECT value FROM chat_storage_meta_rows WHERE key = ?',
          variables: [Variable<String>(key)],
        )
        .getSingleOrNull();
    return row == null
        ? null
        : jsonDecode(row.read<String>('value')) as Map<String, dynamic>;
  }

  Future<int> _currentLearningGeneration(String assistant) async {
    final value = await _get('$_learningGeneration${_key(assistant)}');
    final generation = value?['generation'];
    return generation is int ? generation : 0;
  }

  Future<void> _put(String key, Map<String, Object?> value) =>
      _db.customStatement(
        'INSERT INTO chat_storage_meta_rows(key,value) VALUES(?,?) '
        'ON CONFLICT(key) DO UPDATE SET value=excluded.value',
        [key, jsonEncode(value)],
      );

  Future<bool> _owned(String stream, [String? assistant]) async {
    final row = await _db
        .customSelect(
          assistant == null
              ? 'SELECT 1 FROM conversation_rows WHERE id=?'
              : 'SELECT 1 FROM conversation_rows WHERE id=? '
                    'AND (assistant_id=? OR assistant_id IS NULL)',
          variables: [
            Variable<String>(stream),
            if (assistant != null) Variable<String>(assistant),
          ],
        )
        .getSingleOrNull();
    return row != null;
  }

  Future<int?> _positionOf(String stream, String id) async {
    final row = await _db
        .customSelect(
          'SELECT (SELECT count(*) FROM message_rows p WHERE p.conversation_id=m.conversation_id '
          'AND p.message_order<m.message_order) AS position FROM message_rows m '
          'WHERE m.conversation_id=? AND m.id=?',
          variables: [Variable<String>(stream), Variable<String>(id)],
        )
        .getSingleOrNull();
    return row?.read<int>('position');
  }

  /// Requires a successful, persisted assistant completion and a real user
  /// predecessor. A new stream or new permission generation starts at this
  /// turn. An existing processed boundary is remapped only by stable ID.
  Future<void> observeCompleted({
    required String stream,
    required String assistant,
    required String assistantMessage,
    required bool Function() stillAllowed,
    int generation = 0,
  }) async {
    if (!stillAllowed()) return;
    await MessageTimelineIndex(_db).ensureConversation(stream);
    await _db.transaction(() async {
      if (!await _owned(stream, assistant)) return;
      final turn = await _db
          .customSelect(
            '''
SELECT a.message_order AS finish_order, u.id AS user_id,
  (SELECT count(*) FROM message_rows p
   WHERE p.conversation_id=a.conversation_id AND p.message_order<a.message_order) AS finish_pos,
  (SELECT count(*) FROM message_rows p
   WHERE p.conversation_id=u.conversation_id AND p.message_order<u.message_order) AS user_pos
FROM message_rows a JOIN message_rows u ON u.id=(
  SELECT p.id FROM message_rows p WHERE p.conversation_id=a.conversation_id
    AND p.message_order<a.message_order ORDER BY p.message_order DESC LIMIT 1
)
WHERE a.conversation_id=? AND a.id=? AND a.role='assistant' AND a.is_streaming=0
  AND u.role='user' AND u.is_streaming=0
''',
            variables: [
              Variable<String>(stream),
              Variable<String>(assistantMessage),
            ],
          )
          .getSingleOrNull();
      if (turn == null || !stillAllowed()) return;
      final key = _taskKey(stream);
      final old = await _get(key);
      if (old != null && old['v'] != 1) return;
      final clearGen = await _currentLearningGeneration(assistant);
      final keepOld =
          old != null &&
          old['assistant'] == assistant &&
          old['generation'] == generation &&
          (old['clearGen'] ?? 0) == clearGen &&
          old['state'] != 'revoked';
      if (keepOld && old!['endId'] == assistantMessage) return;
      final end = turn.read<int>('finish_pos');
      final currentStart = turn.read<int>('user_pos') - 1;
      var start = currentStart;
      String? anchor = await _at(stream, start);
      if (keepOld) {
        final oldStart = old!['start'] as int;
        final oldAnchor = old!['anchor'] as String?;
        if (oldStart < 0) {
          start = -1;
          anchor = null;
        } else if (oldAnchor != null) {
          final mapped = await _positionOf(stream, oldAnchor);
          if (mapped != null) {
            start = mapped;
            anchor = oldAnchor;
          }
        }
      }
      // A clear establishes the end of history as the new learning boundary:
      // replies to earlier turns must never re-extract cleared messages.
      final boundary = await _get('$_clearBoundary${_key(stream)}');
      if (boundary != null &&
          boundary['assistant'] == assistant &&
          boundary['position'] is int &&
          (boundary['position'] as int) > start) {
        start = boundary['position'] as int;
        anchor = await _at(stream, start);
      }
      var state = keepOld ? (old['state'] as String? ?? 'pending') : 'pending';
      if (state == 'done' || state == 'cancelled') state = 'pending';
      String? run = keepOld ? old['run'] as String? : null;
      if (state == 'running' &&
          (!keepOld || old!['start'] != start || old!['anchor'] != anchor)) {
        state = 'pending';
        run = null;
      }
      if (!stillAllowed()) return;
      final failures = keepOld && old!['failures'] is int
          ? old!['failures'] as int
          : 0;
      await _put(key, {
        if (keepOld) ...old!,
        'v': 1,
        'stream': stream,
        'assistant': assistant,
        'generation': generation,
        'clearGen': clearGen,
        'start': start,
        'anchor': anchor,
        'end': end,
        'endId': assistantMessage,
        'state': state,
        'run': run,
        'failures': failures,
        'due': keepOld ? (old!['due'] ?? 0) : 0,
        if (!keepOld) 'reason': null,
      });
    });
  }

  /// Call once per owning process, never to recover a live worker.
  Future<void> recoverInterrupted() => _db.customStatement(
    r"UPDATE chat_storage_meta_rows SET value=json_set(value,'$.state','pending','$.run',NULL) "
    r"WHERE key GLOB ? AND json_extract(value,'$.v')=1 AND json_extract(value,'$.state')='running'",
    ['$_tasks*'],
  );

  @override
  Future<WriterTask?> claim(DateTime now) => _db.transaction(() async {
    // A malformed durable row must never stall the queue: revoke it and keep
    // looking for the next due task in the same pass.
    for (var attempt = 0; attempt < 32; attempt++) {
      final rows = await _db
          .customSelect(
            '''
SELECT key, value FROM chat_storage_meta_rows WHERE key GLOB ?
 AND json_extract(value,'\$.v')=1 AND json_extract(value,'\$.state')='pending'
 AND json_extract(value,'\$.due')<=?
 ORDER BY json_extract(value,'\$.due'), key LIMIT 1
''',
            variables: [
              Variable<String>('$_tasks*'),
              Variable<int>(now.millisecondsSinceEpoch),
            ],
          )
          .getSingleOrNull();
      if (rows == null) return null;
      final key = rows.read<String>('key');
      final String stream;
      final String assistant;
      final int start;
      final int generation;
      final int failures;
      try {
        final decoded = jsonDecode(rows.read<String>('value'));
        if (decoded is! Map) throw const FormatException('writer_task');
        final data = decoded.cast<String, dynamic>();
        final rawStream = data['stream'];
        final rawAssistant = data['assistant'];
        final rawStart = data['start'];
        final rawGeneration = data['generation'];
        final rawFailures = data['failures'];
        if (rawStream is! String ||
            rawStream.isEmpty ||
            rawAssistant is! String ||
            rawAssistant.isEmpty ||
            rawStart is! int ||
            (rawGeneration != null && rawGeneration is! int) ||
            (rawFailures != null && rawFailures is! int)) {
          throw const FormatException('writer_task');
        }
        stream = rawStream;
        assistant = rawAssistant;
        start = rawStart;
        generation = rawGeneration is int ? rawGeneration : -1;
        failures = rawFailures is int ? rawFailures : 0;
        final run = _uuid.v4();
        await _put(key, {...data, 'state': 'running', 'run': run});
        return (
          stream: stream,
          assistant: assistant,
          run: run,
          generation: generation,
          start: start,
          failures: failures,
        );
      } catch (_) {
        await _put(key, {
          'v': 1,
          'state': 'revoked',
          'run': null,
          'reason': 'invalid_task',
        });
      }
    }
    return null;
  });

  Future<Map<String, dynamic>?> _running(WriterTask task) async {
    final state = await _get(_taskKey(task.stream));
    return state != null &&
            state['v'] == 1 &&
            (state['clearGen'] ?? 0) ==
                await _currentLearningGeneration(task.assistant) &&
            state['run'] == task.run &&
            state['state'] == 'running' &&
            state['start'] == task.start &&
            state['generation'] == task.generation &&
            state['assistant'] == task.assistant
        ? state
        : null;
  }

  @override
  Future<void> finish(
    WriterTask task,
    WriterTaskOutcome outcome,
    DateTime now, {
    String? reason,
  }) => _db.transaction(() async {
    final state = await _running(task);
    if (state == null) return;
    final failures =
        task.failures + (outcome == WriterTaskOutcome.retry ? 1 : 0);
    final status = switch (outcome) {
      WriterTaskOutcome.revoked => 'revoked',
      WriterTaskOutcome.cancelled => 'cancelled',
      WriterTaskOutcome.blocked => 'blocked',
      WriterTaskOutcome.retry when failures >= 3 => 'blocked',
      WriterTaskOutcome.retry ||
      WriterTaskOutcome.waiting ||
      WriterTaskOutcome.recheck => 'pending',
      WriterTaskOutcome.done => throw StateError('writer_finish_after_commit'),
    };
    final delay = switch (outcome) {
      WriterTaskOutcome.waiting => const Duration(seconds: 30),
      WriterTaskOutcome.retry when failures == 1 => const Duration(minutes: 1),
      WriterTaskOutcome.retry => const Duration(minutes: 5),
      _ => Duration.zero,
    };
    await _put(_taskKey(task.stream), {
      ...state,
      'state': status,
      'run': null,
      'failures': failures,
      'due': now.add(delay).millisecondsSinceEpoch,
      'reason': reason,
    });
  });

  Future<_SourceRow?> _source(String id, String stream) async {
    final r = await _db
        .customSelect(
          '''
SELECT m.id, COALESCE(m.updated_at,m.timestamp) AS rev,
 p.updated_at AS part_rev, p.part_id,
 CASE WHEN length(p.payload)<=6000 AND length(CAST(p.payload AS BLOB))<=24000
      THEN p.payload END AS body
FROM message_rows m JOIN message_part_rows p ON p.revision_id=m.id AND p.ordinal=0
WHERE m.id=? AND m.conversation_id=? AND m.role='user' AND m.is_streaming=0
  AND m.sender_id IS NULL AND m.extras_json='{}' AND p.kind='text'
  AND NOT EXISTS(SELECT 1 FROM message_part_rows x WHERE x.revision_id=m.id AND x.ordinal<>0)
''',
          variables: [Variable<String>(id), Variable<String>(stream)],
        )
        .getSingleOrNull();
    if (r == null) return null;
    final body = r.readNullable<String>('body');
    return (
      id: id,
      stamp: _digest([
        id,
        r.read<int>('rev'),
        r.read<int>('part_rev'),
        r.read<int>('part_id'),
        body,
      ]),
      text: body,
      oversized: body == null,
    );
  }

  Future<String?> _at(String stream, int position) async {
    if (position < 0) return null;
    final row = await _db
        .customSelect(
          'SELECT id FROM message_rows WHERE conversation_id=? ORDER BY message_order LIMIT 1 OFFSET ?',
          variables: [Variable<String>(stream), Variable<int>(position)],
        )
        .getSingleOrNull();
    return row?.read<String>('id');
  }

  String _excludeKey(String stream, String messageId) =>
      '$_excluded${_key(stream)}.${_key(messageId)}';

  /// Copies carry their original root in message extras. Unmarked local rows
  /// are their own root. An explicit unknown marker, or a malformed marker,
  /// carries no trustworthy identity and yields null instead of a fabricated
  /// independent root.
  Future<Map<String, String>?> _originRoot(
    String stream,
    String messageId,
  ) async {
    final row = await _db
        .customSelect(
          'SELECT extras_json FROM message_rows WHERE conversation_id=? AND id=?',
          variables: [Variable<String>(stream), Variable<String>(messageId)],
        )
        .getSingleOrNull();
    if (row == null) return null;
    return _rootFromExtras(
      stream,
      messageId,
      row.readNullable<String>('extras_json'),
    );
  }

  Map<String, String>? _rootFromExtras(
    String stream,
    String messageId,
    String? raw,
  ) {
    if (raw != null && raw.isNotEmpty && raw != '{}') {
      try {
        final extras = jsonDecode(raw);
        if (extras is Map && extras['memoryOrigin'] is Map) {
          final origin = extras['memoryOrigin'] as Map;
          if (origin['unknown'] == 1 || origin['unknown'] == true) return null;
          final rootMessage = origin['messageId'];
          final rootStream = origin['conversationId'];
          if (rootMessage is String &&
              rootMessage.isNotEmpty &&
              rootStream is String &&
              rootStream.isNotEmpty) {
            return {'stream': rootStream, 'messageId': rootMessage};
          }
          return null;
        }
      } catch (_) {
        return null;
      }
    }
    return {'stream': stream, 'messageId': messageId};
  }

  Future<bool> _isSourceExcluded(String stream, String messageId) async {
    final root = await _originRoot(stream, messageId);
    if (root == null) return false;
    final row = await _db
        .customSelect(
          'SELECT 1 FROM chat_storage_meta_rows WHERE key=? LIMIT 1',
          variables: [
            Variable<String>(_excludeKey(root['stream']!, root['messageId']!)),
          ],
        )
        .getSingleOrNull();
    return row != null;
  }

  @override
  Future<WriterPrepared?> prepare(WriterTask task) => _db.transaction(() async {
    final state = await _running(task);
    return state == null ? null : _prepare(task, state);
  });

  Future<WriterPrepared?> _prepare(
    WriterTask task,
    Map<String, dynamic> state, {
    int? stopAt,
    String? expectedEndId,
  }) async {
    if (!await _owned(task.stream, task.assistant)) return null;
    final end = state['end'] as int;
    final bound = stopAt ?? end;
    if (bound > end || bound < task.start) return null;
    if (await _at(task.stream, bound) !=
        (stopAt == null ? state['endId'] : expectedEndId)) {
      return null;
    }
    if (state.containsKey('anchor') &&
        await _at(task.stream, task.start) != state['anchor']) {
      return null;
    }
    final rows = await _db
        .customSelect(
          '''
SELECT m.id, m.role, m.is_streaming,
       m.id = ${MessageTimelineIndex.selectedRevision('g')} AS selected,
       COALESCE(m.updated_at,m.timestamp) AS rev
FROM message_rows m LEFT JOIN timeline_group_rows g ON g.conversation_id=m.conversation_id
 AND g.group_id=COALESCE(m.group_id,m.id)
LEFT JOIN timeline_selection_rows s ON s.conversation_id=g.conversation_id AND s.group_id=g.group_id
WHERE m.conversation_id=? ORDER BY m.message_order LIMIT ? OFFSET ?
''',
          variables: [
            Variable<String>(task.stream),
            Variable<int>((bound - task.start).clamp(0, 48)),
            Variable<int>(task.start + 1),
          ],
        )
        .get();
    final choices = <MemoryWriterTimelineRow>[];
    final fingerprints = <Object?>[];
    for (final row in rows) {
      if (row.read<bool>('is_streaming')) return null;
      final id = row.read<String>('id');
      final selected = row.readNullable<bool>('selected');
      if (selected == null) return null;
      final position = task.start + choices.length + 1;
      final source =
          selected &&
              row.read<String>('role') == 'user' &&
              !await _isSourceExcluded(task.stream, id)
          ? await _source(id, task.stream)
          : null;
      final text = source?.text;
      choices.add(switch (source) {
        _ when source?.oversized == true => MemoryWriterTimelineRow.oversized(
          position: position,
        ),
        _ when source != null && text != null && isR2WriterSafeText(text) =>
          MemoryWriterTimelineRow.user(
            position: position,
            messageId: id,
            sourceRevision: source.stamp,
            text: text,
          ),
        _ => MemoryWriterTimelineRow.excluded(position: position),
      });
      fingerprints.add([id, row.read<int>('rev'), selected, source?.stamp]);
    }
    final window = selectMemoryWriterWindow(
      watermark: task.start,
      committedEnd: bound,
      characterBudget: 6000,
      rows: choices,
    );
    return (
      window: window,
      inputStamp: _digest(
        fingerprints.take(window.endPosition - task.start).toList(),
      ),
      endId: await _at(task.stream, window.endPosition),
    );
  }

  @override
  Future<bool> commit(
    WriterTask task,
    WriterPrepared input,
    MemoryWriterResponse? response,
    bool Function() stillAllowed,
  ) async {
    try {
      return await _db.transaction(() async {
        final state = await _running(task);
        if (state == null || !stillAllowed()) return false;
        final end = input.window.endPosition;
        final current = await _prepare(
          task,
          state,
          stopAt: end,
          expectedEndId: input.endId,
        );
        if (current == null ||
            current.endId != input.endId ||
            current.inputStamp != input.inputStamp ||
            current.window.status != input.window.status ||
            current.window.endPosition != end ||
            !stillAllowed()) {
          return false;
        }
        final sources = {
          for (final item in current.window.sources) item.alias: item,
        };
        final safeStatus = switch (current.window.status) {
          MemoryWriterWindowStatus.ready =>
            response?.status == MemoryWriterResponseStatus.valid ||
                response?.status == MemoryWriterResponseStatus.empty,
          MemoryWriterWindowStatus.noEvidence ||
          MemoryWriterWindowStatus.empty => response == null,
          _ => false,
        };
        if (!safeStatus) return false;
        final byText = <String, Map<String, Object?>>{};
        final nowMs = DateTime.now().toUtc().millisecondsSinceEpoch;
        String normText(String value) =>
            value.trim().replaceAll(RegExp(r'\s+'), ' ').toLowerCase();
        for (final item in response?.items ?? const <MemoryWriterCandidate>[]) {
          if (!isR2WriterSafeText(item.text) ||
              !item.sources.every(sources.containsKey))
            return false;
          final refs = [
            for (final alias in item.sources)
              [
                task.stream,
                sources[alias]!.messageId,
                sources[alias]!.sourceRevision,
              ],
          ];
          final text = item.text.replaceAll(RegExp(r'\s+'), ' ');
          String kind = item.kind.name;
          var oldFacts = const <String, Map<String, dynamic>>{};
          var oldClaims = const <String, Map<String, dynamic>>{};
          if (item.kind == MemoryWriterCandidateKind.correction) {
            final target = item.replaces;
            if (target == null) return false;
            final targetFact = normText(target);
            final targetClaim = normalizeClaimText(target);
            final facts = <String, Map<String, dynamic>>{};
            for (final entry in await _factRows(task.assistant)) {
              final value = entry.value;
              if (_status(value['status']) != MemoryEngineStatus.active) {
                continue;
              }
              final valueText = value['text'];
              if (valueText is! String || normText(valueText) != targetFact) {
                continue;
              }
              facts[entry.key] = value;
            }
            final claims = <String, Map<String, dynamic>>{};
            for (final entry in await _claimEntries(task.assistant)) {
              final claim = _parseClaim(entry.key, entry.value);
              if (claim == null ||
                  claim.assistantId != task.assistant ||
                  claim.status != MemoryClaimStatus.active) {
                continue;
              }
              if (normalizeClaimText(claim.statement) != targetClaim &&
                  !claim.refs.any(facts.containsKey)) {
                continue;
              }
              claims[entry.key] = entry.value;
            }
            if (claims.values.any((value) => value['userCorrected'] == true)) {
              return false;
            }
            // An untargeted model correction must not be stored as a second
            // truth beside the old conclusion; fail closed for this window.
            if (facts.isEmpty && claims.isEmpty) return false;
            oldFacts = facts;
            oldClaims = claims;
            final oldKinds = {
              for (final value in facts.values)
                if (value['kind'] is String) value['kind'] as String,
            };
            kind = oldKinds.length == 1 && oldKinds.single == 'instruction'
                ? 'instruction'
                : 'fact';
          }
          final key =
              '$_facts${_key(task.assistant)}.${_digest([kind, text, item.until?.toIso8601String()])}';
          final correctedKey =
              '$_corrections${_key(task.assistant)}.'
              '${_digest([kind, text.trim().replaceAll(RegExp(r'\s+'), ' ').toLowerCase()])}';
          if (await _get(correctedKey) != null) continue;
          final previous = byText[key] ?? await _get(key);
          if (previous != null && previous['v'] != 1) return false;
          final oldRefKeys = {
            for (final ref in (previous?['refs'] as List? ?? const []))
              jsonEncode(ref),
          };
          final newRefKeys = {for (final ref in refs) jsonEncode(ref)};
          final previousStatus = previous?['status'] as String? ?? 'active';
          if (item.kind == MemoryWriterCandidateKind.correction) {
            if (oldFacts.containsKey(key)) continue;
            for (final entry in oldFacts.entries) {
              final old = entry.value;
              final oldKind = old['kind'] is String
                  ? old['kind'] as String
                  : 'fact';
              final oldText = old['text'] is String
                  ? old['text'] as String
                  : '';
              final oldNormalized = normText(oldText);
              if (oldNormalized.isNotEmpty) {
                await _put(
                  _correctionKey(task.assistant, oldKind, oldNormalized),
                  {
                    'v': 1,
                    'assistant': task.assistant,
                    'kind': oldKind,
                    'at': nowMs,
                  },
                );
              }
              await _put(entry.key, {
                'v': 1,
                'assistant': task.assistant,
                'kind': oldKind,
                'refs': old['refs'] ?? const [],
                'status': 'corrected',
                'revision': (old['revision'] as int? ?? 1) + 1,
                'correctedAt': nowMs,
                'supersededBy': key,
              });
            }
            for (final entry in oldClaims.entries) {
              final old = entry.value;
              await _put(entry.key, {
                ...old,
                'status': 'archived',
                'revision':
                    (old['revision'] is int ? old['revision'] as int : 1) + 1,
                'archivedAt': nowMs,
                'archiveReason': 'superseded',
                'supersededBy': key,
              });
              final statement = old['statement'];
              if (statement is String) {
                await _recordClaimCorrection(task.assistant, statement);
              }
            }
          }
          if (previousStatus != 'active') {
            // A replay of already-deleted evidence cannot resurrect the fact.
            if (newRefKeys.every(oldRefKeys.contains)) continue;
          }
          final refsByKey = <String, Object?>{
            if (previousStatus == 'active')
              for (final ref in (previous?['refs'] as List? ?? const []))
                jsonEncode(ref): ref,
            for (final ref in refs) jsonEncode(ref): ref,
          };
          // Never silently drop new evidence and advance progress.
          if (refsByKey.length > 64) return false;
          byText[key] = {
            'v': 1,
            'kind': kind,
            'text': text,
            'refs': refsByKey.values.toList(),
            'until': item.until?.toIso8601String(),
            'assistant': task.assistant,
            'status': 'active',
            'revision': previousStatus == 'active'
                ? (previous?['revision'] as int? ?? 0) + 1
                : 1,
          };
        }
        for (final fact in byText.entries) {
          await _put(fact.key, fact.value);
        }
        if (byText.isNotEmpty) {
          await _markClaimsDirty(task.assistant, 'facts_changed');
          _bumpEpoch();
        }
        final observedEnd = state['end'] as int;
        final observedEndId = state['endId'] as String?;
        final retainTail =
            observedEnd >= end &&
            await _at(task.stream, observedEnd) == observedEndId;
        final nextEnd = retainTail ? observedEnd : end;
        await _put(_taskKey(task.stream), {
          ...state,
          'start': end,
          'anchor': await _at(task.stream, end),
          'end': nextEnd,
          'endId': retainTail ? observedEndId : await _at(task.stream, end),
          'failures': 0,
          'run': null,
          'due': 0,
          'reason': null,
          'state': end < nextEnd ? 'pending' : 'done',
        });
        if (!stillAllowed()) throw const _WriterCommitRevoked();
        return true;
      });
    } on _WriterCommitRevoked {
      return false;
    }
  }

  /// Rebuilds only the selected authoritative plain-text history before the
  /// active reply. Unselected versions are skipped; attachments, tools or
  /// unknown parts reject the whole projection instead of sending a guess.
  Future<List<Map<String, String>>?> readSelectedTranscript({
    required String stream,
    required String assistant,
    required String activeReply,
  }) async {
    await MessageTimelineIndex(_db).ensureConversation(stream);
    return _db.transaction(() async {
      if (!await _owned(stream, assistant)) return null;
      final rows = await _db
          .customSelect(
            '''
SELECT m.id, m.role, m.is_streaming,
       m.id = ${MessageTimelineIndex.selectedRevision('g')} AS selected
FROM message_rows m LEFT JOIN timeline_group_rows g ON g.conversation_id=m.conversation_id
 AND g.group_id=COALESCE(m.group_id,m.id)
LEFT JOIN timeline_selection_rows s ON s.conversation_id=g.conversation_id AND s.group_id=g.group_id
WHERE m.conversation_id=? ORDER BY m.message_order LIMIT 201
''',
            variables: [Variable<String>(stream)],
          )
          .get();
      if (rows.isEmpty || rows.length > 200) return null;
      final messages = <Map<String, String>>[];
      var found = false;
      for (final row in rows) {
        final id = row.read<String>('id');
        final role = row.read<String>('role');
        if (id == activeReply) {
          if (role != 'assistant' || rows.last.read<String>('id') != id) {
            return null;
          }
          found = true;
          break;
        }
        if (row.readNullable<bool>('selected') != true ||
            row.read<bool>('is_streaming')) {
          continue;
        }
        if (role != 'user' && role != 'assistant') return null;
        final parts = await _db
            .customSelect(
              'SELECT kind,payload FROM message_part_rows WHERE revision_id=? ORDER BY ordinal',
              variables: [Variable<String>(id)],
            )
            .get();
        final text = StringBuffer();
        for (final part in parts) {
          final kind = part.read<String>('kind');
          if (kind == 'text') {
            text.write(part.read<String>('payload'));
          } else if (role == 'assistant' && kind == 'reasoning') {
            continue;
          } else {
            return null;
          }
        }
        final content = text.toString();
        if (content.trim().isNotEmpty) {
          messages.add({'role': role, 'content': content});
        }
      }
      if (!found || messages.isEmpty || messages.last['role'] != 'user') {
        return null;
      }
      return messages;
    });
  }

  /// Safe minimal fallback for an unsupported transcript: only the latest
  /// selected user body before this reply, never unselected cached revisions.
  Future<String?> readLatestUserTurn({
    required String stream,
    required String assistant,
    required String activeReply,
  }) async {
    await MessageTimelineIndex(_db).ensureConversation(stream);
    return _db.transaction(() async {
      if (!await _owned(stream, assistant)) return null;
      final active = await _db
          .customSelect(
            'SELECT message_order FROM message_rows WHERE conversation_id=? AND id=? AND role=\'assistant\'',
            variables: [
              Variable<String>(stream),
              Variable<String>(activeReply),
            ],
          )
          .getSingleOrNull();
      if (active == null) return null;
      final activeOrder = active.read<int>('message_order');
      final rows = await _db
          .customSelect(
            '''
SELECT m.id, m.role, m.is_streaming, m.message_order,
       m.id = ${MessageTimelineIndex.selectedRevision('g')} AS selected
FROM message_rows m LEFT JOIN timeline_group_rows g ON g.conversation_id=m.conversation_id
 AND g.group_id=COALESCE(m.group_id,m.id)
LEFT JOIN timeline_selection_rows s ON s.conversation_id=g.conversation_id AND s.group_id=g.group_id
WHERE m.conversation_id=? AND m.message_order<? ORDER BY m.message_order DESC LIMIT 48
''',
            variables: [Variable<String>(stream), Variable<int>(activeOrder)],
          )
          .get();
      for (final row in rows) {
        if (row.readNullable<bool>('selected') != true) continue;
        if (row.read<String>('role') != 'user' ||
            row.read<bool>('is_streaming'))
          continue;
        final source = await _source(row.read<String>('id'), stream);
        if (source?.text != null && !source!.oversized) {
          return source.text;
        }
      }
      return null;
    });
  }

  /// R2's isolated positive case. Ambiguous instructions and non-instruction
  /// candidates remain stored for review, never injected. R3 owns publication to
  /// the general recall/tools surfaces and invalidation across restore/copies.
  Future<String?> readIsolatedInstruction({
    required String assistant,
    required DateTime now,
    required bool Function() stillAllowed,
  }) => _db.transaction(() async {
    if (!stillAllowed()) return null;
    final rows = await _db
        .customSelect(
          r'''SELECT value FROM chat_storage_meta_rows WHERE key GLOB ?
      AND json_extract(value,'$.v')=1 AND json_extract(value,'$.kind')='instruction'
      AND COALESCE(json_extract(value,'$.status'),'active')='active' LIMIT 2''',
          variables: [Variable<String>('$_facts${_key(assistant)}.*')],
        )
        .get();
    if (rows.length != 1) return null;
    final item =
        jsonDecode(rows.single.read<String>('value')) as Map<String, dynamic>;
    final until = item['until'] as String?;
    if (item['assistant'] != assistant ||
        (until != null && !DateTime.parse(until).isAfter(now)))
      return null;
    final text = item['text'] as String;
    if (!isR2WriterSafeText(text)) return null;
    final normalized = text
        .trim()
        .replaceAll(RegExp(r'\s+'), ' ')
        .toLowerCase();
    if (await _get(
          _correctionKey(
            assistant,
            (item['kind'] as String? ?? ''),
            normalized,
          ),
        ) !=
        null) {
      return null;
    }
    for (final ref in item['refs'] as List) {
      final tuple = ref as List;
      final stream = tuple[0] as String;
      final id = tuple[1] as String;
      final stamp = tuple[2] as String;
      if (!await _owned(stream, assistant)) return null;
      if (await _isSourceExcluded(stream, id)) return null;
      final source = await _source(id, stream);
      if (source?.stamp != stamp) return null;
      final selected = await _db
          .customSelect(
            '''SELECT 1 FROM message_rows m JOIN timeline_group_rows g
          ON g.conversation_id=m.conversation_id AND g.group_id=COALESCE(m.group_id,m.id)
          LEFT JOIN timeline_selection_rows s ON s.conversation_id=g.conversation_id AND s.group_id=g.group_id
          WHERE m.id=? AND m.id=${MessageTimelineIndex.selectedRevision('g')}''',
            variables: [Variable<String>(id)],
          )
          .getSingleOrNull();
      if (selected == null) return null;
    }
    return stillAllowed() ? text : null;
  });

  MemoryEngineStatus _status(Object? raw) => switch (raw) {
    null || 'active' => MemoryEngineStatus.active,
    'deleted' => MemoryEngineStatus.deleted,
    'corrected' => MemoryEngineStatus.corrected,
    'forgotten' => MemoryEngineStatus.forgotten,
    'pending' => MemoryEngineStatus.pending,
    _ => MemoryEngineStatus.legacy,
  };

  MemoryEngineFact? _parseFact(String key, Map<String, dynamic> json) {
    if (json['v'] != 1) return null;
    final assistant = json['assistant'];
    final kind = json['kind'];
    final text = json['text'];
    final refs = json['refs'];
    final status = _status(json['status']);
    final revision = json['revision'] is int ? json['revision'] as int : 1;
    if (assistant is! String || kind is! String || refs is! List) return null;
    if (status == MemoryEngineStatus.active &&
        (text is! String || text.isEmpty || refs.isEmpty)) {
      return null;
    }
    final parsedRefs = <MemoryEngineSourceRef>[];
    for (final raw in refs) {
      if (raw is! List || raw.length < 3) return null;
      final stream = raw[0];
      final id = raw[1];
      final stamp = raw[2];
      if (stream is! String || id is! String || stamp is! String) return null;
      parsedRefs.add(
        MemoryEngineSourceRef(stream: stream, messageId: id, revision: stamp),
      );
    }
    DateTime? until;
    final rawUntil = json['until'];
    if (rawUntil != null) {
      if (rawUntil is! String) return null;
      try {
        until = DateTime.parse(rawUntil);
      } catch (_) {
        return null;
      }
    }
    return MemoryEngineFact(
      id: key,
      assistantId: assistant,
      kind: kind,
      text: text is String ? text : '',
      refs: List.unmodifiable(parsedRefs),
      status: status,
      revision: revision,
      validUntil: until,
    );
  }

  Future<List<MapEntry<String, Map<String, dynamic>>>> _factRows(
    String assistantId,
  ) async {
    final rows = await _db
        .customSelect(
          'SELECT key,value FROM chat_storage_meta_rows WHERE key GLOB ? ORDER BY key',
          variables: [Variable<String>('$_facts${_key(assistantId)}.*')],
        )
        .get();
    final result = <MapEntry<String, Map<String, dynamic>>>[];
    for (final row in rows) {
      try {
        final value = jsonDecode(row.read<String>('value'));
        if (value is Map) {
          result.add(
            MapEntry(row.read<String>('key'), value.cast<String, dynamic>()),
          );
        }
      } catch (_) {
        // Invalid records are counted by the caller as unknown, never read.
      }
    }
    return result;
  }

  Future<MemoryEngineSourceState> _sourceStateFor(MemoryEngineFact fact) async {
    var state = MemoryEngineSourceState.valid;
    for (final ref in fact.refs) {
      if (!await _owned(ref.stream, fact.assistantId)) {
        return MemoryEngineSourceState.missing;
      }
      final root = await _originRoot(ref.stream, ref.messageId);
      if (root == null) return MemoryEngineSourceState.missing;
      final excluded = await _db
          .customSelect(
            'SELECT 1 FROM chat_storage_meta_rows WHERE key=? LIMIT 1',
            variables: [
              Variable<String>(
                _excludeKey(root['stream']!, root['messageId']!),
              ),
            ],
          )
          .getSingleOrNull();
      if (excluded != null) return MemoryEngineSourceState.excluded;
      final source = await _source(ref.messageId, ref.stream);
      if (source == null) return MemoryEngineSourceState.missing;
      if (source.stamp != ref.revision) return MemoryEngineSourceState.changed;
      final selected = await _db
          .customSelect(
            '''SELECT 1 FROM message_rows m JOIN timeline_group_rows g
          ON g.conversation_id=m.conversation_id AND g.group_id=COALESCE(m.group_id,m.id)
          LEFT JOIN timeline_selection_rows s ON s.conversation_id=g.conversation_id AND s.group_id=g.group_id
          WHERE m.id=? AND m.id=${MessageTimelineIndex.selectedRevision('g')}''',
            variables: [Variable<String>(ref.messageId)],
          )
          .getSingleOrNull();
      if (selected == null) state = MemoryEngineSourceState.changed;
    }
    return state;
  }

  /// Every v2 automatic read goes through this method. It revalidates the
  /// authoritative source each time; nothing is authorized from a cache.
  /// Rows are keyset-paged (128 per page, at most 512 scanned per call) so a
  /// hot request reads a bounded prefix instead of decoding every stored fact.
  Future<MemoryEngineFactRead> readEngineFacts({
    required String assistantId,
    required DateTime now,
    required MemoryEnginePermissions permissions,
    required MemoryEnginePurpose purpose,
    MemoryEnginePolicy policy = const MemoryEnginePolicy(),
    int limit = 64,
  }) async {
    if (permissions.assistantId != assistantId) {
      return const MemoryEngineFactRead(
        usable: [],
        denied: 0,
        unknown: 0,
        totalScanned: 0,
        truncated: false,
      );
    }
    const pageSize = 128;
    const maxRows = 512;
    const maxSourceRefs = 256;
    final usable = <MemoryEngineFact>[];
    var denied = 0;
    var unknown = 0;
    var scanned = 0;
    var rowsRead = 0;
    var pages = 0;
    var truncated = false;
    var cursor = '';
    // Each validated reference is checked at most once per read. Validation is
    // batched per page and capped at 256 unique references; a fact whose
    // references cannot be checked within the cap is never reported as usable.
    final sourceCache = <String, MemoryEngineSourceState>{};
    final validatedRefKeys = <String>{};
    while (usable.length < limit && scanned < maxRows) {
      final rows = await _db
          .customSelect(
            'SELECT key,value FROM chat_storage_meta_rows WHERE key GLOB ? '
            'AND key > ? ORDER BY key LIMIT ?',
            variables: [
              Variable<String>('$_facts${_key(assistantId)}.*'),
              Variable<String>(cursor),
              Variable<int>(pageSize),
            ],
          )
          .get();
      if (rows.isEmpty) break;
      pages++;
      rowsRead += rows.length;
      final decoded = <({String key, MemoryEngineFact? fact})>[];
      for (final row in rows) {
        final key = row.read<String>('key');
        Map<String, dynamic>? value;
        try {
          final raw = jsonDecode(row.read<String>('value'));
          if (raw is Map) value = raw.cast<String, dynamic>();
        } catch (_) {
          value = null;
        }
        final fact = value == null ? null : _parseFact(key, value);
        decoded.add((
          key: key,
          fact: fact == null || fact.assistantId != assistantId ? null : fact,
        ));
      }
      final needed =
          <String, ({String stream, String messageId, String revision})>{};
      for (final item in decoded) {
        final fact = item.fact;
        if (fact == null || fact.status != MemoryEngineStatus.active) continue;
        final fresh =
            <String, ({String stream, String messageId, String revision})>{};
        var overBudget = false;
        for (final ref in fact.refs) {
          final refKey =
              '${ref.stream}\u0000${ref.messageId}\u0000${ref.revision}';
          if (sourceCache.containsKey(refKey) ||
              needed.containsKey(refKey) ||
              fresh.containsKey(refKey)) {
            continue;
          }
          if (validatedRefKeys.length + needed.length + fresh.length >=
              maxSourceRefs) {
            overBudget = true;
            break;
          }
          fresh[refKey] = (
            stream: ref.stream,
            messageId: ref.messageId,
            revision: ref.revision,
          );
        }
        if (overBudget) break;
        needed.addAll(fresh);
      }
      if (needed.isNotEmpty) {
        final fetched = await _sourceStatesForRefs(assistantId, needed);
        sourceCache.addAll(fetched);
        validatedRefKeys.addAll(needed.keys);
      }
      var stop = false;
      for (final item in decoded) {
        final fact = item.fact;
        var sourceState = MemoryEngineSourceState.valid;
        var missingSource = false;
        if (fact != null && fact.status == MemoryEngineStatus.active) {
          for (final ref in fact.refs) {
            final refKey =
                '${ref.stream}\u0000${ref.messageId}\u0000${ref.revision}';
            final state = sourceCache[refKey];
            if (state == null) {
              missingSource = true;
              break;
            }
            if (state == MemoryEngineSourceState.missing ||
                state == MemoryEngineSourceState.excluded) {
              sourceState = state;
              break;
            }
            if (state == MemoryEngineSourceState.changed) {
              sourceState = MemoryEngineSourceState.changed;
            }
          }
        }
        if (missingSource) {
          // A reference budget boundary must stop conservatively rather than
          // evaluate a policy decision with unverified sources.
          truncated = true;
          stop = true;
          break;
        }
        scanned++;
        cursor = item.key;
        if (fact == null) {
          unknown++;
          continue;
        }
        final access = policy.evaluate(
          MemoryAccessRequest(
            permissions: permissions,
            purpose: purpose,
            scope: MemoryEngineScope.assistant,
            targetAssistantId: fact.assistantId,
            status: fact.status,
            sourceState: sourceState,
            now: now,
            validUntil: fact.validUntil,
            evidenceKnown:
                fact.status != MemoryEngineStatus.active ||
                isR2WriterSafeText(fact.text),
          ),
        );
        if (!access.usable) {
          if (access.kind == MemoryAccessKind.unknown) {
            unknown++;
          } else {
            denied++;
          }
          continue;
        }
        if (usable.length >= limit) {
          truncated = true;
          break;
        }
        usable.add(fact);
      }
      if (stop) break;
      if (usable.length >= limit) {
        if (rows.length == pageSize) truncated = true;
        break;
      }
      if (rows.length < pageSize) break;
    }
    if (scanned >= maxRows && usable.length < limit) truncated = true;
    return MemoryEngineFactRead(
      usable: List.unmodifiable(usable),
      denied: denied,
      unknown: unknown,
      totalScanned: scanned,
      truncated: truncated,
      rowsRead: rowsRead,
      pages: pages,
    );
  }

  /// Validates many fact references with a fixed number of SQL round trips
  /// instead of five queries per reference. Results are scoped to the read
  /// that requested them and never persisted or reused across mutations.
  Future<Map<String, MemoryEngineSourceState>> _sourceStatesForRefs(
    String assistantId,
    Map<String, ({String stream, String messageId, String revision})> refs,
  ) async {
    final result = <String, MemoryEngineSourceState>{};
    if (refs.isEmpty) return result;
    final pairInfo = <String, ({String stream, String messageId})>{};
    final refPair = <String, String>{};
    for (final entry in refs.entries) {
      final pair = '${entry.value.stream}\u0000${entry.value.messageId}';
      refPair[entry.key] = pair;
      pairInfo[pair] = (
        stream: entry.value.stream,
        messageId: entry.value.messageId,
      );
    }
    final sortedPairs = pairInfo.keys.toList(growable: false);

    final streams = pairInfo.values.map((p) => p.stream).toSet().toList();
    final ownedStreams = <String>{};
    for (final chunk in _chunks(streams, 200)) {
      final placeholders = List.filled(chunk.length, '?').join(',');
      final rows = await _db
          .customSelect(
            'SELECT id, assistant_id FROM conversation_rows '
            'WHERE id IN ($placeholders)',
            variables: chunk.map(Variable<String>.new).toList(),
          )
          .get();
      for (final row in rows) {
        final owner = row.readNullable<String>('assistant_id');
        if (owner == null || owner == assistantId) {
          ownedStreams.add(row.read<String>('id'));
        }
      }
    }

    final rawExtras = <String, String?>{};
    for (final chunk in _chunks(sortedPairs, 80)) {
      final where = List.filled(
        chunk.length,
        '(conversation_id=? AND id=?)',
      ).join(' OR ');
      final vars = <Variable<Object>>[];
      for (final pair in chunk) {
        final info = pairInfo[pair]!;
        vars.add(Variable<String>(info.stream));
        vars.add(Variable<String>(info.messageId));
      }
      final rows = await _db
          .customSelect(
            'SELECT conversation_id, id, extras_json FROM message_rows '
            'WHERE $where',
            variables: vars,
          )
          .get();
      for (final row in rows) {
        final stream = row.read<String>('conversation_id');
        final id = row.read<String>('id');
        rawExtras['$stream\u0000$id'] = row.readNullable<String>('extras_json');
      }
    }
    final roots = <String, Map<String, String>?>{};
    final excludeKeyForPair = <String, String>{};
    final exclusionKeys = <String>{};
    for (final pair in sortedPairs) {
      final info = pairInfo[pair]!;
      final root = rawExtras.containsKey(pair)
          ? _rootFromExtras(info.stream, info.messageId, rawExtras[pair])
          : null;
      roots[pair] = root;
      if (root != null) {
        final rootStream = root['stream']!;
        final rootMessage = root['messageId']!;
        final exclusionKey = _excludeKey(rootStream, rootMessage);
        excludeKeyForPair[pair] = exclusionKey;
        exclusionKeys.add(exclusionKey);
      }
    }
    final excludedKeys = <String>{};
    final exclusionList = exclusionKeys.toList(growable: false);
    for (final chunk in _chunks(exclusionList, 200)) {
      final placeholders = List.filled(chunk.length, '?').join(',');
      final rows = await _db
          .customSelect(
            'SELECT key FROM chat_storage_meta_rows WHERE key IN ($placeholders)',
            variables: chunk.map(Variable<String>.new).toList(),
          )
          .get();
      for (final row in rows) {
        excludedKeys.add(row.read<String>('key'));
      }
    }
    final excludedPairs = <String>{};
    for (final pair in sortedPairs) {
      final exclusionKey = excludeKeyForPair[pair];
      if (exclusionKey != null && excludedKeys.contains(exclusionKey)) {
        excludedPairs.add(pair);
      }
    }

    final sourcePairs = sortedPairs
        .where((pair) {
          final info = pairInfo[pair]!;
          return ownedStreams.contains(info.stream) &&
              roots[pair] != null &&
              !excludedPairs.contains(pair);
        })
        .toList(growable: false);
    final sourceStamps = <String, String>{};
    for (final chunk in _chunks(sourcePairs, 40)) {
      final where = List.filled(
        chunk.length,
        '(m.conversation_id=? AND m.id=?)',
      ).join(' OR ');
      final vars = <Variable<Object>>[];
      for (final pair in chunk) {
        final info = pairInfo[pair]!;
        vars.add(Variable<String>(info.stream));
        vars.add(Variable<String>(info.messageId));
      }
      final rows = await _db.customSelect('''
SELECT m.conversation_id AS stream_key, m.id, COALESCE(m.updated_at,m.timestamp) AS rev,
 p.updated_at AS part_rev, p.part_id,
 CASE WHEN length(p.payload)<=6000 AND length(CAST(p.payload AS BLOB))<=24000
      THEN p.payload END AS body
FROM message_rows m JOIN message_part_rows p ON p.revision_id=m.id AND p.ordinal=0
WHERE ($where)
  AND m.role='user' AND m.is_streaming=0
  AND m.sender_id IS NULL AND m.extras_json='{}' AND p.kind='text'
  AND NOT EXISTS(SELECT 1 FROM message_part_rows x WHERE x.revision_id=m.id AND x.ordinal<>0)
''', variables: vars).get();
      for (final row in rows) {
        final stream = row.read<String>('stream_key');
        final id = row.read<String>('id');
        sourceStamps['$stream\u0000$id'] = _digest([
          id,
          row.read<int>('rev'),
          row.read<int>('part_rev'),
          row.read<int>('part_id'),
          row.readNullable<String>('body'),
        ]);
      }
    }

    final selectedPairs = <String>{};
    final foundPairs = sourcePairs
        .where((pair) => sourceStamps.containsKey(pair))
        .toList(growable: false);
    for (final chunk in _chunks(foundPairs, 80)) {
      final where = List.filled(
        chunk.length,
        '(m.conversation_id=? AND m.id=?)',
      ).join(' OR ');
      final vars = <Variable<Object>>[];
      for (final pair in chunk) {
        final info = pairInfo[pair]!;
        vars.add(Variable<String>(info.stream));
        vars.add(Variable<String>(info.messageId));
      }
      final rows = await _db.customSelect(
        '''SELECT m.conversation_id AS stream_key, m.id FROM message_rows m
JOIN timeline_group_rows g
  ON g.conversation_id=m.conversation_id AND g.group_id=COALESCE(m.group_id,m.id)
LEFT JOIN timeline_selection_rows s
  ON s.conversation_id=g.conversation_id AND s.group_id=g.group_id
WHERE ($where) AND m.id=${MessageTimelineIndex.selectedRevision('g')}''',
        variables: vars,
      ).get();
      for (final row in rows) {
        selectedPairs.add(
          '${row.read<String>('stream_key')}\u0000${row.read<String>('id')}',
        );
      }
    }

    for (final entry in refs.entries) {
      final ref = entry.value;
      final pair = refPair[entry.key]!;
      MemoryEngineSourceState state;
      if (!ownedStreams.contains(ref.stream) || roots[pair] == null) {
        state = MemoryEngineSourceState.missing;
      } else if (excludedPairs.contains(pair)) {
        state = MemoryEngineSourceState.excluded;
      } else if (!sourceStamps.containsKey(pair)) {
        state = MemoryEngineSourceState.missing;
      } else {
        state = MemoryEngineSourceState.valid;
        if (sourceStamps[pair] != ref.revision ||
            !selectedPairs.contains(pair)) {
          state = MemoryEngineSourceState.changed;
        }
      }
      result[entry.key] = state;
    }
    return result;
  }

  Iterable<List<T>> _chunks<T>(List<T> items, int size) sync* {
    for (var start = 0; start < items.length; start += size) {
      final end = start + size > items.length ? items.length : start + size;
      yield items.sublist(start, end);
    }
  }

  Future<bool> isSourceExcluded(String stream, String messageId) =>
      _isSourceExcluded(stream, messageId);

  /// A forget target is owned only when both its conversation and (if present)
  /// its lineage root belong to the requesting assistant. Missing rows remain
  /// visible to preview as unresolved instead of authorizing another owner.
  Future<bool> isTargetOwnedBy(
    MemoryEngineExclusionTarget target,
    String assistantId,
  ) async {
    if (!await _owned(target.stream, assistantId)) return false;
    final root = await _originRoot(target.stream, target.messageId);
    if (root == null) return true;
    return _owned(root['stream']!, assistantId);
  }

  Future<MemoryEngineControlResult> deleteFact({
    required String key,
    required String assistantId,
    required int expectedRevision,
    required DateTime now,
  }) => _db.transaction(() async {
    final current = await _get(key);
    if (current == null ||
        current['v'] != 1 ||
        current['assistant'] != assistantId) {
      return const MemoryEngineControlResult(
        MemoryEngineControlStatus.notFound,
      );
    }
    final status = _status(current['status']);
    if (status != MemoryEngineStatus.active) {
      return MemoryEngineControlResult(
        MemoryEngineControlStatus.applied,
        revision: current['revision'] is int ? current['revision'] as int : 1,
      );
    }
    if ((current['revision'] as int? ?? 1) != expectedRevision) {
      return const MemoryEngineControlResult(
        MemoryEngineControlStatus.conflict,
      );
    }
    final revision = expectedRevision + 1;
    await _put(key, {
      'v': 1,
      'assistant': assistantId,
      'kind': current['kind'],
      'refs': current['refs'] ?? const [],
      'status': 'deleted',
      'revision': revision,
      'deletedAt': now.toUtc().millisecondsSinceEpoch,
    });
    await _markClaimsDirty(assistantId, 'fact_removed');
    _bumpEpoch();
    return MemoryEngineControlResult(
      MemoryEngineControlStatus.applied,
      revision: revision,
      affected: 1,
    );
  });

  Future<MemoryEngineControlResult> correctFact({
    required String key,
    required String assistantId,
    required int expectedRevision,
    required DateTime now,
  }) => _db.transaction(() async {
    final current = await _get(key);
    if (current == null ||
        current['v'] != 1 ||
        current['assistant'] != assistantId) {
      return const MemoryEngineControlResult(
        MemoryEngineControlStatus.notFound,
      );
    }
    if (_status(current['status']) != MemoryEngineStatus.active) {
      return MemoryEngineControlResult(
        MemoryEngineControlStatus.applied,
        revision: current['revision'] is int ? current['revision'] as int : 1,
      );
    }
    if ((current['revision'] as int? ?? 1) != expectedRevision) {
      return const MemoryEngineControlResult(
        MemoryEngineControlStatus.conflict,
      );
    }
    final kind = current['kind'];
    final text = current['text'];
    if (kind is! String || text is! String) {
      return const MemoryEngineControlResult(MemoryEngineControlStatus.denied);
    }
    final revision = expectedRevision + 1;
    final normalized = text
        .trim()
        .replaceAll(RegExp(r'\s+'), ' ')
        .toLowerCase();
    await _put(_correctionKey(assistantId, kind, normalized), {
      'v': 1,
      'assistant': assistantId,
      'kind': kind,
      'at': now.toUtc().millisecondsSinceEpoch,
    });
    await _put(key, {
      'v': 1,
      'assistant': assistantId,
      'kind': kind,
      'refs': current['refs'] ?? const [],
      'status': 'corrected',
      'revision': revision,
      'correctedAt': now.toUtc().millisecondsSinceEpoch,
    });
    await _markClaimsDirty(assistantId, 'fact_removed');
    _bumpEpoch();
    return MemoryEngineControlResult(
      MemoryEngineControlStatus.applied,
      revision: revision,
      affected: 1,
    );
  });

  String _correctionKey(String assistantId, String kind, String normalized) =>
      '$_corrections${_key(assistantId)}.${_digest([kind, normalized])}';

  Future<Map<String, String>> _targetRoot(
    MemoryEngineExclusionTarget target,
  ) async {
    final root = await _originRoot(target.stream, target.messageId);
    return root ?? {'stream': target.stream, 'messageId': target.messageId};
  }

  Future<MemoryEngineExclusionImpact> previewSourceExclusion(
    List<MemoryEngineExclusionTarget> targets,
  ) async {
    if (targets.isEmpty) {
      return const MemoryEngineExclusionImpact(
        factIds: [],
        unresolvedTargets: [],
        removesRuleCount: 0,
      );
    }
    final targetRoots = <String>[];
    final unresolved = <MemoryEngineExclusionTarget>[];
    for (final target in targets) {
      final root = await _originRoot(target.stream, target.messageId);
      if (root == null) {
        unresolved.add(target);
        targetRoots.add(_excludeKey(target.stream, target.messageId));
      } else {
        targetRoots.add(_excludeKey(root['stream']!, root['messageId']!));
      }
    }
    final excluded = targetRoots.toSet();
    final affected = <String>{};
    final allRows = await _db
        .customSelect(
          'SELECT key,value FROM chat_storage_meta_rows WHERE key GLOB ?',
          variables: [Variable<String>('$_facts*')],
        )
        .get();
    for (final row in allRows) {
      try {
        final json = jsonDecode(row.read<String>('value'));
        if (json is! Map) continue;
        final refs = json['refs'];
        if (refs is! List) continue;
        for (final raw in refs) {
          if (raw is! List || raw.length < 2) continue;
          final stream = raw[0];
          final id = raw[1];
          if (stream is! String || id is! String) continue;
          final root = await _originRoot(stream, id);
          final key = root == null
              ? _excludeKey(stream, id)
              : _excludeKey(root['stream']!, root['messageId']!);
          if (excluded.contains(key)) {
            affected.add(row.read<String>('key'));
            break;
          }
        }
      } catch (_) {
        // Unreadable facts are not presented as preview content.
      }
    }
    final affectedClaims = await _claimsAffectedByFacts(affected);
    return MemoryEngineExclusionImpact(
      factIds: List.unmodifiable(affected.toList()..sort()),
      unresolvedTargets: List.unmodifiable(unresolved),
      removesRuleCount: affectedClaims.length,
    );
  }

  Future<MemoryEngineExclusionImpact> excludeSources({
    required List<MemoryEngineExclusionTarget> targets,
    required DateTime now,
    String? assistantId,
  }) async {
    final impact = await previewSourceExclusion(targets);
    if (targets.isEmpty) return impact;
    await _db.transaction(() async {
      final roots = <String, Map<String, String>>{};
      for (final target in targets) {
        final root = await _targetRoot(target);
        final key = _excludeKey(root['stream']!, root['messageId']!);
        roots[key] = root;
      }
      for (final entry in roots.entries) {
        await _put(entry.key, {
          'v': 1,
          'stream': entry.value['stream'],
          'messageId': entry.value['messageId'],
          'at': now.toUtc().millisecondsSinceEpoch,
        });
      }
      final affected = impact.factIds.toSet();
      for (final key in affected) {
        final current = await _get(key);
        if (current == null || current['v'] != 1) continue;
        await _put(key, {
          'v': 1,
          'assistant': current['assistant'],
          'kind': current['kind'],
          'refs': current['refs'] ?? const [],
          'status': 'forgotten',
          'revision':
              (current['revision'] is int ? current['revision'] as int : 1) + 1,
          'forgottenAt': now.toUtc().millisecondsSinceEpoch,
        });
      }
      final affectedClaims = await _claimsAffectedByFacts(affected);
      for (final claim in affectedClaims) {
        final current = await _get(claim.id);
        if (current == null || current['v'] != 1) continue;
        await _put(claim.id, {
          ...current,
          'status': 'forgotten',
          'revision':
              (current['revision'] is int ? current['revision'] as int : 1) + 1,
          'forgottenAt': now.toUtc().millisecondsSinceEpoch,
        });
      }
      if (assistantId != null &&
          (affected.isNotEmpty || affectedClaims.isNotEmpty)) {
        await _markClaimsDirty(assistantId, 'source_excluded');
      }
      // Only windows belonging to the affected conversation or a copied
      // lineage of it need re-preparation; unrelated chats and assistants keep
      // their progress boundary.
      final affectedStreams = <String>{
        for (final root in roots.values) root['stream']!,
      };
      // Project only the origin tuple in SQL instead of decoding every row's
      // extras in Dart; malformed or missing markers never widen the scope.
      final copyRows = await _db
          .customSelect(
            'SELECT conversation_id, '
            "json_extract(extras_json,'\$.memoryOrigin.conversationId') AS root_stream, "
            "json_extract(extras_json,'\$.memoryOrigin.messageId') AS root_message "
            'FROM message_rows WHERE extras_json LIKE ? '
            "AND json_valid(extras_json)=1 "
            "AND json_type(extras_json,'\$.memoryOrigin')='object'",
            variables: [Variable<String>('%memoryOrigin%')],
          )
          .get();
      for (final row in copyRows) {
        final rootStream = row.readNullable<String>('root_stream');
        final rootMessage = row.readNullable<String>('root_message');
        if (rootStream == null ||
            rootStream.isEmpty ||
            rootMessage == null ||
            rootMessage.isEmpty) {
          continue;
        }
        if (roots.containsKey(_excludeKey(rootStream, rootMessage))) {
          affectedStreams.add(row.read<String>('conversation_id'));
        }
      }
      final taskRows = await _db
          .customSelect(
            'SELECT key,value FROM chat_storage_meta_rows WHERE key GLOB ?',
            variables: [Variable<String>('$_tasks*')],
          )
          .get();
      for (final row in taskRows) {
        try {
          final task = jsonDecode(row.read<String>('value'));
          if (task is! Map || task['v'] != 1) continue;
          if (task['state'] != 'pending' && task['state'] != 'running') {
            continue;
          }
          final stream = task['stream'];
          final owner = task['assistant'];
          if (stream is! String || !affectedStreams.contains(stream)) {
            continue;
          }
          if (assistantId != null && owner != assistantId) continue;
          if (owner is! String || !await _owned(stream, owner)) continue;
          await _put(row.read<String>('key'), {
            ...task.cast<String, dynamic>(),
            'state': 'revoked',
            'run': null,
            'reason': 'source_excluded',
          });
        } catch (_) {
          // A malformed task cannot authorize a dispatch.
        }
      }
    });
    _bumpEpoch();
    return impact;
  }

  /// R3 has no generated activity yet. The persistent barrier prevents an old
  /// event from recreating a removed activity in later phases.
  Future<int> removeActivity({
    required String stream,
    required String assistantId,
    required DateTime now,
  }) => _db.transaction(() async {
    final key = '$_removedActivity${_key(stream)}';
    await _put(key, {
      'v': 1,
      'stream': stream,
      'assistant': assistantId,
      'at': now.toUtc().millisecondsSinceEpoch,
    });
    _bumpEpoch();
    return 0;
  });

  Future<bool> isActivityRemoved(String stream) async =>
      await _get('$_removedActivity${_key(stream)}') != null;

  /// Clears only automatic facts/tasks for one assistant. Manual memories,
  /// exclusions and correction boundaries are deliberately retained.
  Future<int> clearAutomatic({
    required String assistantId,
    required DateTime now,
  }) => _db.transaction(() async {
    final facts = await _factRows(assistantId);
    for (final fact in facts) {
      await _db.customStatement(
        'DELETE FROM chat_storage_meta_rows WHERE key=?',
        [fact.key],
      );
    }
    final taskRows = await _db
        .customSelect(
          'SELECT key,value FROM chat_storage_meta_rows WHERE key GLOB ?',
          variables: [Variable<String>('$_tasks*')],
        )
        .get();
    for (final row in taskRows) {
      try {
        final task = jsonDecode(row.read<String>('value'));
        if (task is! Map ||
            task['v'] != 1 ||
            task['assistant'] != assistantId) {
          continue;
        }
        await _put(row.read<String>('key'), {
          ...task.cast<String, dynamic>(),
          'state': 'revoked',
          'run': null,
          'failures': 0,
          'reason': 'auto_cleared',
        });
      } catch (_) {
        // Malformed tasks are never claimed; clear them defensively below.
      }
    }
    await _db.customStatement(
      "DELETE FROM chat_storage_meta_rows WHERE key GLOB ? AND value NOT LIKE '%\"v\":1%'",
      ['$_tasks*'],
    );
    await _clearClaimsFor(assistantId);
    // Advance the learning generation so any task created before the clear
    // (even a stale in-memory or raced row) can never prepare or commit.
    final generationKey = '$_learningGeneration${_key(assistantId)}';
    final previousGeneration = await _currentLearningGeneration(assistantId);
    await _put(generationKey, {
      'v': 1,
      'assistant': assistantId,
      'generation': previousGeneration + 1,
      'at': now.toUtc().millisecondsSinceEpoch,
    });
    // Pin every owned conversation at its current end so old history cannot
    // be learned again (tasks above are revoked and their run tokens dead).
    final conversations = await _db
        .customSelect(
          'SELECT c.id AS id, (SELECT count(*) FROM message_rows m '
          'WHERE m.conversation_id=c.id) AS total FROM conversation_rows c '
          'WHERE c.assistant_id=? OR c.assistant_id IS NULL',
          variables: [Variable<String>(assistantId)],
        )
        .get();
    for (final row in conversations) {
      final total = row.read<int>('total');
      if (total <= 0) continue;
      final stream = row.read<String>('id');
      await _put('$_clearBoundary${_key(stream)}', {
        'v': 1,
        'stream': stream,
        'assistant': assistantId,
        'position': total - 1,
        'at': now.toUtc().millisecondsSinceEpoch,
      });
    }
    _bumpEpoch();
    return facts.length;
  });

  // ---------------------------------------------------------------------
  // R4: derived cognition (claims), dependency cascade and rebuild drafts.
  // ---------------------------------------------------------------------

  String _claimDirtyKey(String assistant) => '$_claimDirty${_key(assistant)}';

  String _claimStateKey(String assistant) => '$_claimRebuild${_key(assistant)}';

  Future<void> _markClaimsDirty(String assistant, String reason) async {
    final key = _claimDirtyKey(assistant);
    final existing = await _get(key);
    final reasons = <String>{
      if (existing != null && existing['reasons'] is List)
        for (final item in existing['reasons'] as List)
          if (item is String) item,
      reason,
    }.toList();
    await _put(key, {
      'v': 1,
      'assistant': assistant,
      'at': DateTime.now().toUtc().millisecondsSinceEpoch,
      'reasons': reasons.length > 8
          ? reasons.sublist(reasons.length - 8)
          : reasons,
    });
  }

  Future<bool> claimsDirty(String assistant) async =>
      await _get(_claimDirtyKey(assistant)) != null;

  Future<void> _clearClaimsDirty(String assistant) => _db.customStatement(
    'DELETE FROM chat_storage_meta_rows WHERE key=?',
    [_claimDirtyKey(assistant)],
  );

  Future<List<Map<String, dynamic>>> _claimRows(String assistant) async {
    final rows = await _db
        .customSelect(
          'SELECT value FROM chat_storage_meta_rows WHERE key GLOB ? ORDER BY key',
          variables: [Variable<String>('$_claims${_key(assistant)}.*')],
        )
        .get();
    final result = <Map<String, dynamic>>[];
    for (final row in rows) {
      try {
        final value = jsonDecode(row.read<String>('value'));
        if (value is Map) result.add(value.cast<String, dynamic>());
      } catch (_) {
        // Unreadable records are counted as unknown, never interpreted.
      }
    }
    return result;
  }

  Future<List<MapEntry<String, Map<String, dynamic>>>> _claimEntries(
    String assistant,
  ) async {
    final rows = await _db
        .customSelect(
          'SELECT key,value FROM chat_storage_meta_rows WHERE key GLOB ? ORDER BY key',
          variables: [Variable<String>('$_claims${_key(assistant)}.*')],
        )
        .get();
    final result = <MapEntry<String, Map<String, dynamic>>>[];
    for (final row in rows) {
      try {
        final value = jsonDecode(row.read<String>('value'));
        if (value is Map) {
          result.add(
            MapEntry(row.read<String>('key'), value.cast<String, dynamic>()),
          );
        }
      } catch (_) {
        // ignore malformed
      }
    }
    return result;
  }

  MemoryClaimStatus? _claimStatus(Object? raw) => switch (raw) {
    'active' || null => MemoryClaimStatus.active,
    'archived' => MemoryClaimStatus.archived,
    'corrected' => MemoryClaimStatus.corrected,
    'forgotten' => MemoryClaimStatus.forgotten,
    _ => null,
  };

  MemoryEngineClaim? _parseClaim(String key, Map<String, dynamic> json) {
    if (json['v'] != 1) return null;
    final assistant = json['assistant'];
    final typeRaw = json['type'];
    final statement = json['statement'];
    final when = json['when'];
    final exceptions = json['exceptions'];
    final refs = json['refs'];
    final status = _claimStatus(json['status']);
    final revision = json['revision'] is int ? json['revision'] as int : 1;
    if (assistant is! String ||
        typeRaw is! String ||
        statement is! String ||
        when is! String ||
        exceptions is! List ||
        refs is! List ||
        status == null) {
      return null;
    }
    final type = memoryClaimTypeFromName(typeRaw);
    if (type == null) return null;
    final parsedRefs = <String>[];
    for (final ref in refs) {
      if (ref is! String || ref.isEmpty) return null;
      parsedRefs.add(ref);
    }
    final parsedExceptions = <String>[];
    for (final item in exceptions) {
      if (item is! String) return null;
      parsedExceptions.add(item);
    }
    DateTime? until;
    final rawUntil = json['until'];
    if (rawUntil != null) {
      if (rawUntil is! String) return null;
      try {
        until = DateTime.parse(rawUntil);
      } catch (_) {
        return null;
      }
    }
    if (status == MemoryClaimStatus.active &&
        (statement.trim().isEmpty ||
            parsedRefs.isEmpty ||
            statement.length > memoryClaimMaxStatementLength)) {
      return null;
    }
    return MemoryEngineClaim(
      id: key,
      assistantId: assistant,
      type: type,
      statement: statement,
      when: when,
      exceptions: List.unmodifiable(parsedExceptions),
      refs: List.unmodifiable(parsedRefs),
      status: status,
      revision: revision,
      userCorrected: json['userCorrected'] == true,
      until: until,
    );
  }

  MemoryClaimDraft _draftOfClaim(MemoryEngineClaim claim) => MemoryClaimDraft(
    type: claim.type,
    statement: claim.statement,
    when: claim.when,
    exceptions: claim.exceptions,
    refs: claim.refs,
    until: claim.until,
  );

  String _claimKeyFor(String assistant, MemoryClaimDraft draft) =>
      '$_claims${_key(assistant)}.${_digest(memoryClaimId(assistantId: assistant, type: draft.type, statement: draft.statement, when: draft.when, until: draft.until))}';

  String _claimCorrectedKey(String assistant, String normalized) =>
      '$_claimCorrected${_key(assistant)}.${_digest([normalized])}';

  Future<Set<String>> _correctedClaimStatements(String assistant) async {
    final rows = await _db
        .customSelect(
          'SELECT value FROM chat_storage_meta_rows WHERE key GLOB ?',
          variables: [Variable<String>('$_claimCorrected${_key(assistant)}.*')],
        )
        .get();
    final result = <String>{};
    for (final row in rows) {
      try {
        final value = jsonDecode(row.read<String>('value'));
        if (value is Map && value['normalized'] is String) {
          result.add(value['normalized'] as String);
        }
      } catch (_) {
        // ignore malformed
      }
    }
    return result;
  }

  Future<void> _recordClaimCorrection(
    String assistant,
    String statement,
  ) async {
    final normalized = normalizeClaimText(statement);
    if (normalized.isEmpty) return;
    await _put(_claimCorrectedKey(assistant, normalized), {
      'v': 1,
      'assistant': assistant,
      'normalized': normalized,
      'at': DateTime.now().toUtc().millisecondsSinceEpoch,
    });
  }

  Future<MemoryClaimEvidence?> _evidenceForFact(MemoryEngineFact fact) async {
    final roots = <String, MemoryClaimRoot>{};
    for (final ref in fact.refs) {
      final root = await _originRoot(ref.stream, ref.messageId);
      if (root == null) return null;
      final source = await _source(ref.messageId, ref.stream);
      if (source == null) return null;
      roots['${root['stream']}\u0000${root['messageId']}'] = MemoryClaimRoot(
        rootStream: root['stream']!,
        normalizedSource: normalizeClaimText(source.text ?? ''),
      );
    }
    if (roots.isEmpty) return null;
    return MemoryClaimEvidence(
      factKey: fact.id,
      kind: fact.kind,
      text: fact.text,
      roots: List.unmodifiable(roots.values),
    );
  }

  /// All facts that are active and whose every source is still valid, keyed
  /// by stored fact key. This is the only evidence set claims may cite.
  Future<Map<String, MemoryClaimEvidence>> _usableEvidence(
    String assistantId,
  ) async {
    final rows = await _factRows(assistantId);
    final result = <String, MemoryClaimEvidence>{};
    for (final row in rows) {
      final fact = _parseFact(row.key, row.value);
      if (fact == null || fact.assistantId != assistantId) continue;
      if (fact.status != MemoryEngineStatus.active || fact.text.isEmpty) {
        continue;
      }
      if (await _sourceStateFor(fact) != MemoryEngineSourceState.valid) {
        continue;
      }
      final evidence = await _evidenceForFact(fact);
      if (evidence != null) result[row.key] = evidence;
    }
    return result;
  }

  Future<List<MemoryEngineClaim>> _claimsAffectedByFacts(
    Set<String> factKeys,
  ) async {
    if (factKeys.isEmpty) return const [];
    final rows = await _db
        .customSelect(
          'SELECT key,value FROM chat_storage_meta_rows WHERE key GLOB ? ORDER BY key',
          variables: [Variable<String>('$_claims*')],
        )
        .get();
    final affected = <MemoryEngineClaim>[];
    for (final row in rows) {
      try {
        final value = jsonDecode(row.read<String>('value'));
        if (value is! Map) continue;
        final claim = _parseClaim(
          row.read<String>('key'),
          value.cast<String, dynamic>(),
        );
        if (claim == null || claim.status != MemoryClaimStatus.active) continue;
        if (claim.refs.any(factKeys.contains)) affected.add(claim);
      } catch (_) {
        // ignore malformed
      }
    }
    return affected;
  }

  /// Revalidates every claim's dependencies and evidence gate on each read.
  /// A claim whose evidence dropped below the threshold is hidden immediately.
  Future<MemoryEngineClaimRead> readEngineClaims({
    required String assistantId,
    required DateTime now,
    required MemoryEnginePermissions permissions,
    required MemoryEnginePurpose purpose,
    MemoryEnginePolicy policy = const MemoryEnginePolicy(),
    int limit = 24,
  }) async {
    if (permissions.assistantId != assistantId) {
      return const MemoryEngineClaimRead(
        usable: [],
        denied: 0,
        unknown: 0,
        totalScanned: 0,
        truncated: false,
      );
    }
    final entries = await _claimEntries(assistantId);
    final fixed = await _correctedClaimStatements(assistantId);
    final usable = <MemoryEngineClaim>[];
    var denied = 0;
    var unknown = 0;
    var scanned = 0;
    var truncated = false;
    for (final entry in entries) {
      scanned++;
      final claim = _parseClaim(entry.key, entry.value);
      if (claim == null || claim.assistantId != assistantId) {
        unknown++;
        continue;
      }
      if (claim.status != MemoryClaimStatus.active) {
        denied++;
        continue;
      }
      final access = policy.evaluate(
        MemoryAccessRequest(
          permissions: permissions,
          purpose: purpose,
          scope: MemoryEngineScope.assistant,
          targetAssistantId: assistantId,
          status: MemoryEngineStatus.active,
          sourceState: MemoryEngineSourceState.valid,
          now: now,
          validUntil: claim.until,
        ),
      );
      if (!access.usable) {
        if (access.kind == MemoryAccessKind.unknown) {
          unknown++;
        } else {
          denied++;
        }
        continue;
      }
      final evidence = <String, MemoryClaimEvidence>{};
      var evidenceOk = true;
      for (final ref in claim.refs) {
        final json = await _get(ref);
        final fact = json == null ? null : _parseFact(ref, json);
        if (fact == null ||
            fact.assistantId != assistantId ||
            fact.status != MemoryEngineStatus.active) {
          evidenceOk = false;
          break;
        }
        if (await _sourceStateFor(fact) != MemoryEngineSourceState.valid) {
          evidenceOk = false;
          break;
        }
        final item = await _evidenceForFact(fact);
        if (item == null) {
          evidenceOk = false;
          break;
        }
        evidence[ref] = item;
      }
      if (!evidenceOk ||
          validateMemoryClaimDraft(
                _draftOfClaim(claim),
                evidence,
                now,
                correctedStatements: claim.userCorrected
                    ? const <String>{}
                    : fixed,
              ) !=
              MemoryClaimReject.none) {
        denied++;
        continue;
      }
      if (usable.length >= limit) {
        truncated = true;
        continue;
      }
      usable.add(claim);
    }
    return MemoryEngineClaimRead(
      usable: List.unmodifiable(usable),
      denied: denied,
      unknown: unknown,
      totalScanned: scanned,
      truncated: truncated,
    );
  }

  Future<String> _consolidationSnapshot(
    String assistantId,
    List<String> factKeys,
    List<MemoryEngineClaim> claims,
  ) async {
    final sorted = [...factKeys]..sort();
    final facts = <Object?>[];
    for (final key in sorted) {
      final json = await _get(key);
      facts.add([key, json?['revision']]);
    }
    final claimRows = [
      for (final claim in claims) [claim.id, claim.revision],
    ];
    return _digest([facts, claimRows]);
  }

  /// Input for one incremental synthesis pass or one rebuild batch.
  Future<MemoryConsolidationInput> readConsolidationInput({
    required String assistantId,
    required DateTime now,
    required MemoryEnginePermissions permissions,
    MemoryEnginePolicy policy = const MemoryEnginePolicy(),
    int factLimit = 100,
  }) async {
    final factsRead = await readEngineFacts(
      assistantId: assistantId,
      now: now,
      permissions: permissions,
      purpose: MemoryEnginePurpose.maintenance,
      policy: policy,
      limit: factLimit,
    );
    final claimsRead = await readEngineClaims(
      assistantId: assistantId,
      now: now,
      permissions: permissions,
      purpose: MemoryEnginePurpose.maintenance,
      policy: policy,
      limit: 100,
    );
    final evidence = await _usableEvidence(assistantId);
    final facts = <MemoryConsolidationFact>[];
    for (final fact in factsRead.usable) {
      final item = evidence[fact.id];
      if (item == null) continue;
      facts.add(
        MemoryConsolidationFact(
          fact: fact,
          roots: item.roots.map((root) => root.rootStream).toSet().length,
          evidence: item,
        ),
      );
    }
    final snapshot = await _consolidationSnapshot(
      assistantId,
      facts.map((item) => item.fact.id).toList(),
      claimsRead.usable,
    );
    return MemoryConsolidationInput(
      facts: List.unmodifiable(facts),
      claims: claimsRead.usable,
      snapshot: snapshot,
      dirty: await claimsDirty(assistantId),
    );
  }

  Map<String, Object?> _serializeDraft(MemoryClaimDraft draft) => {
    'type': memoryClaimTypeName(draft.type),
    'statement': draft.statement,
    'when': draft.when,
    'exceptions': draft.exceptions,
    'refs': draft.refs,
    'until': draft.until?.toUtc().toIso8601String(),
  };

  MemoryClaimDraft? _parseStoredDraft(Object? raw) {
    if (raw is! Map) return null;
    final type = raw['type'];
    final statement = raw['statement'];
    final when = raw['when'];
    final exceptions = raw['exceptions'];
    final refs = raw['refs'];
    if (type is! String ||
        statement is! String ||
        when is! String ||
        exceptions is! List ||
        refs is! List) {
      return null;
    }
    final parsedType = memoryClaimTypeFromName(type);
    if (parsedType == null) return null;
    final parsedRefs = <String>[];
    for (final ref in refs) {
      if (ref is! String) return null;
      parsedRefs.add(ref);
    }
    final parsedExceptions = <String>[];
    for (final item in exceptions) {
      if (item is! String) return null;
      parsedExceptions.add(item);
    }
    DateTime? until;
    final rawUntil = raw['until'];
    if (rawUntil != null) {
      if (rawUntil is! String) return null;
      try {
        until = DateTime.parse(rawUntil);
      } catch (_) {
        return null;
      }
    }
    return MemoryClaimDraft(
      type: parsedType,
      statement: statement,
      when: when,
      exceptions: List.unmodifiable(parsedExceptions),
      refs: List.unmodifiable(parsedRefs),
      until: until,
    );
  }

  /// Incremental apply: only claims overlapping the newly proposed refs (or
  /// claims whose dependencies are no longer valid) are replaced; every
  /// uncovered existing claim survives a model omission untouched.
  Future<MemoryConsolidationOutcome> applyIncrementalClaims({
    required String assistantId,
    required DateTime now,
    required List<MemoryClaimDraft> drafts,
    required String expectedSnapshot,
  }) async {
    return _db
        .transaction(() async {
          final evidence = await _usableEvidence(assistantId);
          final active = <MemoryEngineClaim>[];
          for (final entry in await _claimEntries(assistantId)) {
            final claim = _parseClaim(entry.key, entry.value);
            if (claim == null || claim.assistantId != assistantId) continue;
            if (claim.status == MemoryClaimStatus.active) active.add(claim);
          }
          final snapshot = await _consolidationSnapshot(
            assistantId,
            evidence.keys.toList(),
            active,
          );
          if (snapshot != expectedSnapshot) {
            return MemoryConsolidationOutcome.stale;
          }
          final corrected = await _correctedClaimStatements(assistantId);
          final nowMs = now.toUtc().millisecondsSinceEpoch;
          final archived = <String>{};
          var applied = 0;
          Future<void> archive(
            MemoryEngineClaim claim,
            String reason, {
            String? supersededBy,
          }) async {
            if (!archived.add(claim.id)) return;
            final current = await _get(claim.id);
            if (current == null) return;
            await _put(claim.id, {
              ...current,
              'status': 'archived',
              'revision': claim.revision + 1,
              'archivedAt': nowMs,
              'archiveReason': reason,
              if (supersededBy != null) 'supersededBy': supersededBy,
            });
          }

          for (final claim in active) {
            if (claim.userCorrected) continue;
            final valid =
                claim.refs.every(evidence.containsKey) &&
                validateMemoryClaimDraft(
                      _draftOfClaim(claim),
                      evidence,
                      now,
                      correctedStatements: corrected,
                    ) ==
                    MemoryClaimReject.none;
            if (!valid) await archive(claim, 'dependency_invalid');
          }
          for (final draft in drafts) {
            if (validateMemoryClaimDraft(
                  draft,
                  evidence,
                  now,
                  correctedStatements: corrected,
                ) !=
                MemoryClaimReject.none) {
              continue;
            }
            final key = _claimKeyFor(assistantId, draft);
            MemoryEngineClaim? existing;
            for (final claim in active) {
              if (claim.id == key) {
                existing = claim;
                break;
              }
            }
            if (existing != null && existing.userCorrected) continue;
            for (final claim in active) {
              if (claim.id == key || claim.userCorrected) continue;
              if (claim.refs.any(draft.refs.contains)) {
                await archive(claim, 'superseded', supersededBy: key);
              }
            }
            final previous = await _get(key);
            await _put(key, {
              'v': 1,
              'assistant': assistantId,
              'type': memoryClaimTypeName(draft.type),
              'statement': draft.statement,
              'when': draft.when,
              'exceptions': draft.exceptions,
              'refs': draft.refs,
              'until': draft.until?.toUtc().toIso8601String(),
              'status': 'active',
              'revision':
                  (previous?['revision'] is int
                      ? previous!['revision'] as int
                      : 0) +
                  1,
              'userCorrected': false,
              'createdAt': previous?['createdAt'] ?? nowMs,
              'updatedAt': nowMs,
            });
            applied++;
          }
          await _clearClaimsDirty(assistantId);
          _bumpEpoch();
          return MemoryConsolidationOutcome.applied;
        })
        .then(
          (value) => value,
          onError: (_) => MemoryConsolidationOutcome.failed,
        );
  }

  Future<Map<String, dynamic>?> _rebuildState(String assistant) =>
      _get(_claimStateKey(assistant));

  Future<void> _clearClaimDrafts(String assistant) async {
    await _db.customStatement(
      'DELETE FROM chat_storage_meta_rows WHERE key GLOB ?',
      ['$_claimDraft${_key(assistant)}.*'],
    );
    await _db.customStatement(
      'DELETE FROM chat_storage_meta_rows WHERE key=?',
      [_claimStateKey(assistant)],
    );
  }

  /// Starts or resumes a rebuild. A different snapshot discards stale drafts;
  /// the same snapshot resumes completed batches without re-calling the model.
  Future<bool> startClaimRebuild({
    required String assistantId,
    required String snapshot,
    required int totalBatches,
  }) async {
    final state = await _rebuildState(assistantId);
    if (state != null &&
        state['v'] == 1 &&
        state['snapshot'] == snapshot &&
        state['totalBatches'] == totalBatches) {
      return true;
    }
    await _clearClaimDrafts(assistantId);
    await _put(_claimStateKey(assistantId), {
      'v': 1,
      'assistant': assistantId,
      'snapshot': snapshot,
      'totalBatches': totalBatches,
      'completed': <int>[],
      'at': DateTime.now().toUtc().millisecondsSinceEpoch,
    });
    return true;
  }

  Future<ClaimRebuildState> readClaimRebuildState(String assistantId) async {
    final state = await _rebuildState(assistantId);
    if (state == null || state['v'] != 1) {
      return const ClaimRebuildState(
        snapshot: '',
        totalBatches: 0,
        completed: [],
        drafts: [],
      );
    }
    final snapshot = state['snapshot'];
    final total = state['totalBatches'];
    final completedRaw = state['completed'];
    if (snapshot is! String || total is! int || completedRaw is! List) {
      return const ClaimRebuildState(
        snapshot: '',
        totalBatches: 0,
        completed: [],
        drafts: [],
      );
    }
    final completed = <int>[
      for (final item in completedRaw)
        if (item is int) item,
    ]..sort();
    final draftEntries = await _db
        .customSelect(
          'SELECT value FROM chat_storage_meta_rows WHERE key GLOB ? ORDER BY key',
          variables: [Variable<String>('$_claimDraft${_key(assistantId)}.*')],
        )
        .get();
    final drafts = <MemoryClaimDraft>[];
    for (final row in draftEntries) {
      try {
        final value = jsonDecode(row.read<String>('value'));
        if (value is! Map || value['snapshot'] != snapshot) continue;
        final rawClaims = value['claims'];
        if (rawClaims is! List) continue;
        for (final raw in rawClaims) {
          final draft = _parseStoredDraft(raw);
          if (draft != null) drafts.add(draft);
        }
      } catch (_) {
        // Corrupt drafts are ignored and the batch is treated as incomplete.
      }
    }
    return ClaimRebuildState(
      snapshot: snapshot,
      totalBatches: total,
      completed: List.unmodifiable(completed),
      drafts: List.unmodifiable(drafts),
    );
  }

  Future<bool> writeClaimRebuildBatch({
    required String assistantId,
    required String snapshot,
    required int batch,
    required List<MemoryClaimDraft> drafts,
  }) async {
    final state = await _rebuildState(assistantId);
    if (state == null || state['v'] != 1 || state['snapshot'] != snapshot) {
      return false;
    }
    final completed = <int>{
      if (state['completed'] is List)
        for (final item in state['completed'] as List)
          if (item is int) item,
      batch,
    }.toList()..sort();
    await _put(
      '$_claimDraft${_key(assistantId)}.${_digest([snapshot, batch])}',
      {
        'v': 1,
        'snapshot': snapshot,
        'batch': batch,
        'claims': [for (final draft in drafts) _serializeDraft(draft)],
      },
    );
    await _put(_claimStateKey(assistantId), {...state, 'completed': completed});
    return true;
  }

  /// Swaps all rebuilt claims atomically. It re-checks the fact snapshot and
  /// every draft dependency inside the transaction; any change keeps the old
  /// valid version and leaves drafts isolated.
  Future<MemoryConsolidationOutcome> commitClaimRebuild({
    required String assistantId,
    required DateTime now,
    required String snapshot,
  }) async {
    return _db.transaction(() async {
      final state = await _rebuildState(assistantId);
      if (state == null ||
          state['v'] != 1 ||
          state['snapshot'] != snapshot ||
          state['totalBatches'] is! int) {
        return MemoryConsolidationOutcome.stale;
      }
      final read = await readClaimRebuildState(assistantId);
      if (read.completed.length < read.totalBatches ||
          read.snapshot != snapshot) {
        return MemoryConsolidationOutcome.stale;
      }
      final evidence = await _usableEvidence(assistantId);
      final active = <MemoryEngineClaim>[];
      for (final entry in await _claimEntries(assistantId)) {
        final claim = _parseClaim(entry.key, entry.value);
        if (claim == null || claim.assistantId != assistantId) continue;
        if (claim.status == MemoryClaimStatus.active) active.add(claim);
      }
      final currentSnapshot = await _consolidationSnapshot(
        assistantId,
        evidence.keys.toList(),
        active,
      );
      if (currentSnapshot != snapshot) {
        await _clearClaimDrafts(assistantId);
        return MemoryConsolidationOutcome.stale;
      }
      final corrected = await _correctedClaimStatements(assistantId);
      final nowMs = now.toUtc().millisecondsSinceEpoch;
      final kept = <String, Map<String, dynamic>>{};
      final keptIds = <String>{};
      for (final entry in await _claimEntries(assistantId)) {
        final claim = _parseClaim(entry.key, entry.value);
        if (claim != null &&
            claim.userCorrected &&
            claim.status == MemoryClaimStatus.active) {
          keptIds.add(claim.id);
          kept[claim.id] = {...entry.value};
        }
      }
      final written = <String, Map<String, Object?>>{};
      for (final draft in read.drafts) {
        if (validateMemoryClaimDraft(
              draft,
              evidence,
              now,
              correctedStatements: corrected,
            ) !=
            MemoryClaimReject.none) {
          continue;
        }
        final key = _claimKeyFor(assistantId, draft);
        if (keptIds.contains(key)) continue;
        final previous = written[key];
        written[key] = {
          'v': 1,
          'assistant': assistantId,
          'type': memoryClaimTypeName(draft.type),
          'statement': draft.statement,
          'when': draft.when,
          'exceptions': draft.exceptions,
          'refs': draft.refs,
          'until': draft.until?.toUtc().toIso8601String(),
          'status': 'active',
          'revision':
              (previous?['revision'] is int
                  ? previous!['revision'] as int
                  : 0) +
              1,
          'userCorrected': false,
          'createdAt': previous?['createdAt'] ?? nowMs,
          'updatedAt': nowMs,
        };
      }
      await _db.customStatement(
        'DELETE FROM chat_storage_meta_rows WHERE key GLOB ?',
        ['$_claims${_key(assistantId)}.*'],
      );
      for (final entry in kept.entries) {
        await _put(entry.key, entry.value);
      }
      for (final entry in written.entries) {
        await _put(entry.key, entry.value);
      }
      await _clearClaimDrafts(assistantId);
      await _clearClaimsDirty(assistantId);
      _bumpEpoch();
      return MemoryConsolidationOutcome.applied;
    });
  }

  Future<void> abortClaimRebuild(String assistantId) =>
      _clearClaimDrafts(assistantId);

  Future<MemoryEngineControlResult> correctClaim({
    required String assistantId,
    required String claimKey,
    required int expectedRevision,
    required DateTime now,
    String? statement,
    String? when,
    List<String>? exceptions,
  }) => _db.transaction(() async {
    final current = await _get(claimKey);
    final claim = current == null ? null : _parseClaim(claimKey, current);
    if (claim == null || claim.assistantId != assistantId) {
      return const MemoryEngineControlResult(
        MemoryEngineControlStatus.notFound,
      );
    }
    if (claim.status != MemoryClaimStatus.active) {
      return const MemoryEngineControlResult(MemoryEngineControlStatus.denied);
    }
    if (claim.revision != expectedRevision) {
      return const MemoryEngineControlResult(
        MemoryEngineControlStatus.conflict,
      );
    }
    final draft = MemoryClaimDraft(
      type: claim.type,
      statement: (statement ?? claim.statement).trim(),
      when: (when ?? claim.when).trim(),
      exceptions: List.unmodifiable(exceptions ?? claim.exceptions),
      refs: claim.refs,
      until: claim.until,
    );
    final evidence = await _usableEvidence(assistantId);
    if (validateMemoryClaimDraft(draft, evidence, now) !=
        MemoryClaimReject.none) {
      return const MemoryEngineControlResult(MemoryEngineControlStatus.denied);
    }
    final nowMs = now.toUtc().millisecondsSinceEpoch;
    final key = _claimKeyFor(assistantId, draft);
    await _recordClaimCorrection(assistantId, claim.statement);
    await _recordClaimCorrection(assistantId, draft.statement);
    if (key == claimKey) {
      await _put(claimKey, {
        ...current!,
        'statement': draft.statement,
        'when': draft.when,
        'exceptions': draft.exceptions,
        'revision': claim.revision + 1,
        'userCorrected': true,
        'updatedAt': nowMs,
      });
    } else {
      await _put(claimKey, {
        ...current!,
        'status': 'archived',
        'revision': claim.revision + 1,
        'archivedAt': nowMs,
        'archiveReason': 'user_corrected',
        'supersededBy': key,
      });
      final previous = await _get(key);
      await _put(key, {
        'v': 1,
        'assistant': assistantId,
        'type': memoryClaimTypeName(draft.type),
        'statement': draft.statement,
        'when': draft.when,
        'exceptions': draft.exceptions,
        'refs': draft.refs,
        'until': draft.until?.toUtc().toIso8601String(),
        'status': 'active',
        'revision':
            (previous?['revision'] is int ? previous!['revision'] as int : 0) +
            1,
        'userCorrected': true,
        'createdAt': previous?['createdAt'] ?? nowMs,
        'updatedAt': nowMs,
      });
    }
    await _markClaimsDirty(assistantId, 'claim_corrected');
    _bumpEpoch();
    return MemoryEngineControlResult(
      MemoryEngineControlStatus.applied,
      revision: claim.revision + 1,
      affected: 1,
    );
  });

  Future<MemoryEngineControlResult> deleteClaim({
    required String assistantId,
    required String claimKey,
    required int expectedRevision,
    required DateTime now,
  }) => _db.transaction(() async {
    final current = await _get(claimKey);
    final claim = current == null ? null : _parseClaim(claimKey, current);
    if (claim == null || claim.assistantId != assistantId) {
      return const MemoryEngineControlResult(
        MemoryEngineControlStatus.notFound,
      );
    }
    if (claim.status != MemoryClaimStatus.active) {
      return const MemoryEngineControlResult(MemoryEngineControlStatus.denied);
    }
    if (claim.revision != expectedRevision) {
      return const MemoryEngineControlResult(
        MemoryEngineControlStatus.conflict,
      );
    }
    await _recordClaimCorrection(assistantId, claim.statement);
    await _put(claimKey, {
      ...current!,
      'status': 'corrected',
      'revision': claim.revision + 1,
      'correctedAt': now.toUtc().millisecondsSinceEpoch,
    });
    await _markClaimsDirty(assistantId, 'claim_corrected');
    _bumpEpoch();
    return MemoryEngineControlResult(
      MemoryEngineControlStatus.applied,
      revision: claim.revision + 1,
      affected: 1,
    );
  });

  Future<void> _clearClaimsFor(String assistantId) async {
    await _db.customStatement(
      'DELETE FROM chat_storage_meta_rows WHERE key GLOB ?',
      ['$_claims${_key(assistantId)}.*'],
    );
    await _clearClaimDrafts(assistantId);
    await _clearClaimsDirty(assistantId);
  }

  /// R5: reads recent allowed conversations directly from authoritative rows.
  /// Nothing is copied to new storage; removed-activity barriers, temporary
  /// conversations, other assistants and missing history permission exclude a
  /// candidate. Only the newest safe user snippets and an allowed processed
  /// summary are returned.
  Future<List<MemoryContinuityCandidate>> readRecentContinuity({
    required String assistantId,
    required String? currentStream,
    required DateTime now,
    required MemoryEnginePermissions permissions,
    MemoryEnginePolicy policy = const MemoryEnginePolicy(),
    Set<String> temporaryStreams = const {},
    int maxConversations = 5,
  }) async {
    final access = policy.evaluate(
      MemoryAccessRequest(
        permissions: permissions,
        purpose: MemoryEnginePurpose.historySearch,
        scope: MemoryEngineScope.assistant,
        targetAssistantId: assistantId,
        status: MemoryEngineStatus.active,
        sourceState: MemoryEngineSourceState.valid,
        now: now,
      ),
    );
    if (!access.usable) return const [];
    final cutoff = now.subtract(const Duration(days: 7)).microsecondsSinceEpoch;
    final rows = await _db
        .customSelect(
          'SELECT id,title,updated_at,summary,last_summarized_message_count '
          'FROM conversation_rows WHERE assistant_id=? AND id<>? '
          'AND updated_at>=? ORDER BY updated_at DESC, id ASC LIMIT 20',
          variables: [
            Variable<String>(assistantId),
            Variable<String>(currentStream ?? ''),
            Variable<int>(cutoff),
          ],
        )
        .get();
    final candidates = <MemoryContinuityCandidate>[];
    for (final row in rows) {
      if (candidates.length >= maxConversations) break;
      final stream = row.read<String>('id');
      if (temporaryStreams.contains(stream)) continue;
      if (await isActivityRemoved(stream)) continue;
      // Read-only path: never backfill or mutate the timeline index here
      // (previews must stay side-effect free). Unindexed conversations are
      // simply not offered as continuity candidates.
      final messages = await _db
          .customSelect(
            '''SELECT m.id FROM message_rows m
JOIN timeline_group_rows g ON g.conversation_id=m.conversation_id
  AND g.group_id=COALESCE(m.group_id,m.id)
LEFT JOIN timeline_selection_rows s ON s.conversation_id=g.conversation_id
  AND s.group_id=g.group_id
WHERE m.conversation_id=? AND m.role='user' AND m.is_streaming=0
  AND m.id=${MessageTimelineIndex.selectedRevision('g')}
ORDER BY m.message_order DESC LIMIT 4''',
            variables: [Variable<String>(stream)],
          )
          .get();
      final rawMessages = <String>[];
      for (final message in messages) {
        final part = await _db
            .customSelect(
              "SELECT payload FROM message_part_rows WHERE revision_id=? "
              "AND kind='text' ORDER BY ordinal LIMIT 1",
              variables: [Variable<String>(message.read<String>('id'))],
            )
            .getSingleOrNull();
        if (part == null) continue;
        final payload = part.readNullable<String>('payload');
        if (payload == null || payload.isEmpty) continue;
        rawMessages.add(payload);
      }
      final snippets = memoryContinuitySnippets(rawMessages);
      final rawSummary = row.readNullable<String>('summary');
      final summarized =
          (row.readNullable<int>('last_summarized_message_count') ?? 0) > 0;
      final summary =
          permissions.summaryEnabled &&
              summarized &&
              rawSummary != null &&
              rawSummary.trim().isNotEmpty
          ? safeContinuitySnippet(rawSummary, limit: 300)
          : '';
      if (snippets.isEmpty && summary.isEmpty) continue;
      candidates.add(
        MemoryContinuityCandidate(
          stream: stream,
          title: row.read<String>('title'),
          snippets: List.unmodifiable(snippets),
          summary: summary.isEmpty ? null : summary,
          updatedAtMicros: row.read<int>('updated_at'),
        ),
      );
    }
    return List.unmodifiable(candidates);
  }

  /// Revalidates the dependencies of one cached R5 selection without
  /// trusting cached authorization. Any source, revision, barrier or expiry
  /// change invalidates the entry.
  Future<bool> revalidateSelectionDeps({
    required String assistantId,
    required Map<String, int> factRevisions,
    required Map<String, int> claimRevisions,
    required Map<String, int> continuityUpdatedAt,
    required DateTime now,
    required Set<String> temporaryStreams,
  }) async {
    for (final entry in factRevisions.entries) {
      final json = await _get(entry.key);
      final fact = json == null ? null : _parseFact(entry.key, json);
      if (fact == null ||
          fact.assistantId != assistantId ||
          fact.status != MemoryEngineStatus.active ||
          fact.revision != entry.value) {
        return false;
      }
      if (fact.validUntil != null && !fact.validUntil!.isAfter(now)) {
        return false;
      }
      if (await _sourceStateFor(fact) != MemoryEngineSourceState.valid) {
        return false;
      }
    }
    for (final entry in claimRevisions.entries) {
      final json = await _get(entry.key);
      final claim = json == null ? null : _parseClaim(entry.key, json);
      if (claim == null ||
          claim.assistantId != assistantId ||
          claim.status != MemoryClaimStatus.active ||
          claim.revision != entry.value) {
        return false;
      }
      if (claim.until != null && !claim.until!.isAfter(now)) return false;
      for (final ref in claim.refs) {
        final factJson = await _get(ref);
        final fact = factJson == null ? null : _parseFact(ref, factJson);
        if (fact == null ||
            fact.assistantId != assistantId ||
            fact.status != MemoryEngineStatus.active ||
            await _sourceStateFor(fact) != MemoryEngineSourceState.valid) {
          return false;
        }
      }
    }
    for (final entry in continuityUpdatedAt.entries) {
      if (temporaryStreams.contains(entry.key)) return false;
      if (await isActivityRemoved(entry.key)) return false;
      final row = await _db
          .customSelect(
            'SELECT updated_at FROM conversation_rows WHERE id=? '
            'AND assistant_id=?',
            variables: [
              Variable<String>(entry.key),
              Variable<String>(assistantId),
            ],
          )
          .getSingleOrNull();
      if (row == null || row.read<int>('updated_at') != entry.value) {
        return false;
      }
    }
    return true;
  }

  /// Assistants with an unapplied cognition change, for the isolated writer's
  /// single incremental pass after writer work.
  Future<List<String>> dirtyClaimAssistants() async {
    final rows = await _db
        .customSelect(
          'SELECT value FROM chat_storage_meta_rows WHERE key GLOB ? ORDER BY key',
          variables: [Variable<String>('$_claimDirty*')],
        )
        .get();
    final owners = <String>{};
    for (final row in rows) {
      try {
        final value = jsonDecode(row.read<String>('value'));
        if (value is Map && value['assistant'] is String) {
          owners.add(value['assistant'] as String);
        }
      } catch (_) {
        // Ignore malformed markers; they cannot authorize anything.
      }
    }
    final sorted = owners.toList()..sort();
    return sorted;
  }

  /// True when a previously corrected automatic statement may not be
  /// recreated from old or similar extraction output.
  Future<bool> isCorrectedClaim({
    required String assistantId,
    required String kind,
    required String text,
  }) async {
    final normalized = text
        .trim()
        .replaceAll(RegExp(r'\s+'), ' ')
        .toLowerCase();
    return await _get(_correctionKey(assistantId, kind, normalized)) != null;
  }
}

final class _WriterCommitRevoked implements Exception {
  const _WriterCommitRevoked();
}
