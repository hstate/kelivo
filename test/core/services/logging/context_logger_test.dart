import 'dart:convert';
import 'dart:io';

import 'package:Kelivo/core/services/logging/context_log_models.dart';
import 'package:Kelivo/core/services/logging/context_logger.dart';
import 'package:Kelivo/core/services/memory/isolated_writer_request.dart';
import 'package:flutter_test/flutter_test.dart';
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

class _FakePathProviderPlatform extends PathProviderPlatform {
  _FakePathProviderPlatform(this.path);

  final String path;

  @override
  Future<String?> getApplicationDocumentsPath() async => path;

  @override
  Future<String?> getApplicationSupportPath() async => path;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;
  late PathProviderPlatform previousPathProvider;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('kelivo_context_logs_');
    previousPathProvider = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _FakePathProviderPlatform(tempDir.path);
    await ContextLogger.setEnabled(false);
  });

  tearDown(() async {
    await ContextLogger.setEnabled(false);
    PathProviderPlatform.instance = previousPathProvider;
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  test('disabled logger writes nothing', () async {
    ContextLogger.logPrepared(
      apiMessages: [
        {'role': 'user', 'content': 'hi'},
      ],
      conversationId: 'c1',
      assistantName: 'A',
      provider: 'p',
      model: 'm',
    );
    await ContextLogger.setEnabled(false);
    final logFile = File(
      '${tempDir.path}/logs/${ContextLogger.activeFileName}',
    );
    expect(await logFile.exists(), isFalse);
  });

  test('enabled logger writes one jsonl snapshot', () async {
    await ContextLogger.setEnabled(true);
    ContextLogger.logPrepared(
      apiMessages: [
        {
          'role': 'system',
          'content': 'sys\n\nrules',
          kelivoContextSegmentsKey: [
            ContextSegmentTags.item(
              source: ContextSource.systemPrompt,
              length: 3,
            ),
            ContextSegmentTags.item(
              source: ContextSource.memoryRules,
              length: 7,
            ),
          ],
        },
        {'role': 'user', 'content': '你好hello'},
      ],
      conversationId: 'c1',
      assistantName: 'Kelivo',
      provider: 'openai',
      model: 'gpt-4.1',
    );
    await ContextLogger.setEnabled(false);

    final logFile = File(
      '${tempDir.path}/logs/${ContextLogger.activeFileName}',
    );
    expect(await logFile.exists(), isTrue);
    final lines = (await logFile.readAsString())
        .split('\n')
        .where((l) => l.trim().isNotEmpty)
        .toList();
    expect(lines, hasLength(1));
    final snapshot = ContextLogSnapshot.fromJson(
      jsonDecode(lines.single) as Map<String, dynamic>,
    );
    expect(snapshot.conversationId, 'c1');
    expect(snapshot.model, 'gpt-4.1');
    expect(snapshot.messages, hasLength(2));
    expect(
      snapshot.messages.first.segments.first.source,
      ContextSource.systemPrompt,
    );
    expect(
      snapshot.messages.first.segments.last.source,
      ContextSource.memoryRules,
    );
    expect(snapshot.messages.last.segments.single.tokens, 3);
    expect(snapshot.totalTokens, 6);
  });

  test(
    'queued logs preserve their original text, tags and write order',
    () async {
      final text = 'long conversation ' * 10000 + '最后一条';
      final part = {'text': text};
      final tag = ContextSegmentTags.item(
        source: ContextSource.workspace,
        length: text.length,
      );
      final user = <String, dynamic>{
        'role': 'user',
        'content': [part],
        kelivoContextSegmentsKey: [tag],
      };
      void log(String id) => ContextLogger.logPrepared(
        apiMessages: [user],
        conversationId: id,
        assistantName: 'A',
        provider: 'p',
        model: 'm',
      );
      await ContextLogger.setEnabled(true);
      log('before');
      final draining = ContextLogger.setEnabled(false);
      log('disabled');
      part['text'] = 'next';
      tag['source'] = ContextSource.chatHistory.wireName;
      user.remove(kelivoContextSegmentsKey);
      await ContextLogger.setEnabled(true);
      log('after');
      await draining;
      await ContextLogger.setEnabled(false);
      final logFile = File(
        '${tempDir.path}/logs/${ContextLogger.activeFileName}',
      );
      final snapshots = (await logFile.readAsLines())
          .map(
            (line) => ContextLogSnapshot.fromJson(
              jsonDecode(line) as Map<String, dynamic>,
            ),
          )
          .toList();
      expect(snapshots.map((s) => s.conversationId), ['before', 'after']);
      final before = snapshots.first.messages.single.segments.single;
      expect(before.text, text);
      expect(before.source, ContextSource.workspace);
      expect(before.tokens, greaterThan(snapshots.last.totalTokens));
      expect(snapshots.last.messages.single.segments.single.text, 'next');
    },
  );

  test('memory snapshot bodies are never written to context logs', () async {
    const secret = '私有记忆正文 private-memory-secret';
    await ContextLogger.setEnabled(true);
    ContextLogger.logPrepared(
      apiMessages: [
        {
          'role': 'user',
          'content': '$secret用户问题',
          kelivoContextSegmentsKey: [
            ContextSegmentTags.item(
              source: ContextSource.memorySnapshot,
              length: secret.length,
            ),
            ContextSegmentTags.item(
              source: ContextSource.chatHistory,
              length: '用户问题'.length,
            ),
          ],
        },
      ],
      conversationId: 'tagged',
      assistantName: 'A',
      provider: 'p',
      model: 'm',
    );
    final stacked = stackIsolatedMemoryBlock([
      {'role': 'system', 'content': 'host system prompt'},
    ], memoryBlock: secret);
    ContextLogger.logPrepared(
      apiMessages: stacked,
      conversationId: 'stacked',
      assistantName: 'A',
      provider: 'p',
      model: 'm',
    );
    await ContextLogger.setEnabled(false);

    final logFile = File(
      '${tempDir.path}/logs/${ContextLogger.activeFileName}',
    );
    final raw = await logFile.readAsString();
    expect(raw, isNot(contains(secret)));
    expect(raw, contains('用户问题'));

    final snapshots = (await logFile.readAsLines())
        .map(
          (line) => ContextLogSnapshot.fromJson(
            jsonDecode(line) as Map<String, dynamic>,
          ),
        )
        .toList();
    final tagged = snapshots.firstWhere((s) => s.conversationId == 'tagged');
    final memorySegment = tagged.messages.single.segments.firstWhere(
      (s) => s.source == ContextSource.memorySnapshot,
    );
    expect(memorySegment.text, contains('omitted'));
    expect(memorySegment.tokens, greaterThan(0));

    final untaggedLog = snapshots.firstWhere(
      (s) => s.conversationId == 'stacked',
    );
    expect(raw, contains('host system prompt'));
    expect(
      untaggedLog.messages.single.segments.single.text,
      'host system prompt',
    );
  });

  test('legacy memory body inside memory rules is redacted', () {
    const content =
        '## Memories\n<memories>\n<record><content>旧记忆秘密</content></record>\n</memories>\nrules';
    final snapshot = ContextLogger.buildSnapshot(
      apiMessages: [
        {
          'role': 'system',
          'content': content,
          kelivoContextSegmentsKey: [
            ContextSegmentTags.item(
              source: ContextSource.memoryRules,
              length: content.length,
            ),
          ],
        },
      ],
      conversationId: 'legacy',
      assistantName: 'A',
      provider: 'p',
      model: 'm',
    );
    final text = snapshot.messages.single.segments.single.text;
    expect(text, isNot(contains('旧记忆秘密')));
    expect(text, contains('omitted'));
    expect(text, contains('rules'));
  });
}
