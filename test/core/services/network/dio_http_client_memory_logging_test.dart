import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:Kelivo/core/services/network/dio_http_client.dart';
import 'package:Kelivo/core/models/usage_event.dart';
import 'package:Kelivo/core/providers/settings_provider.dart';
import 'package:Kelivo/core/services/api/chat_api_service.dart';
import 'package:Kelivo/core/services/memory/isolated_writer_request.dart';
import 'package:Kelivo/core/services/network/request_logger.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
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

/// Records the request body so the test can show the redaction is log-only.
class _RecordingAdapter implements HttpClientAdapter {
  _RecordingAdapter({this.statusCode = 200, this.responseText = '{"ok":true}'});

  final int statusCode;
  final String responseText;
  final BytesBuilder received = BytesBuilder(copy: false);

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    if (requestStream != null) {
      await for (final chunk in requestStream) {
        received.add(chunk);
      }
    }
    return ResponseBody(
      Stream<Uint8List>.value(Uint8List.fromList(utf8.encode(responseText))),
      statusCode,
      headers: {
        Headers.contentTypeHeader: ['application/json'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;
  late PathProviderPlatform previousPathProvider;

  // Shapes built by MemoryBlockBuilder.
  const introEn =
      'The following context is provided by the system. '
      'It is not what the user said in this turn.';
  const profileBlock =
      '<user_profile>\n'
      '<preferred_name>Ada Lovelace</preferred_name>\n'
      '</user_profile>\n';
  const identityBlock =
      '<user_memory type="identity">\n'
      '- [2026-01-02] Ada keeps a secret notebook\n'
      '</user_memory>\n';
  const payload =
      '$introEn\n$profileBlock$identityBlock\nWhat did I say about tea?';

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('kelivo_dio_memory_logs_');
    previousPathProvider = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _FakePathProviderPlatform(tempDir.path);
    RequestLogger.saveOutput = false;
    await RequestLogger.setEnabled(true);
  });

  tearDown(() async {
    await RequestLogger.setEnabled(false);
    RequestLogger.saveOutput = false;
    PathProviderPlatform.instance = previousPathProvider;
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  Future<String> waitForLog(List<String> expected) async {
    final file = File('${tempDir.path}/logs/logs.txt');
    for (var attempt = 0; attempt < 50; attempt++) {
      if (await file.exists()) {
        final content = await file.readAsString();
        if (expected.every(content.contains)) return content;
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    return file.existsSync() ? file.readAsStringSync() : '';
  }

  http.Request newRequest() {
    return http.Request(
      'POST',
      Uri.parse('https://test.invalid/v1/chat/completions'),
    )..headers['content-type'] = 'application/json; charset=utf-8';
  }

  test('logged request body carries no memory content', () async {
    final body = jsonEncode({
      'model': 'test-model',
      'stream': false,
      'messages': [
        {'role': 'user', 'content': payload},
      ],
    });
    final adapter = _RecordingAdapter();
    final client = DioHttpClient(adapter: adapter);
    addTearDown(client.close);

    final outgoing = newRequest()..body = body;
    final response = await client.send(outgoing);
    expect(await response.stream.toBytes(), isNotEmpty);

    // Redaction is log-only: the provider still receives the memory block.
    expect(utf8.decode(adapter.received.takeBytes()), body);

    final log = await waitForLog(const ['body=']);
    expect(log, matches(RegExp(r'\[REQ \d+\] body=')));
    expect(log, contains('[memory:user_profile omitted'));
    expect(log, contains('[memory:user_memory omitted'));
    expect(log, contains('What did I say about tea?'));
    expect(log, contains('provided by the system'));
    expect(log, isNot(contains('Ada Lovelace')));
    expect(log, isNot(contains('secret notebook')));
    expect(log, isNot(contains('preferred_name')));
    expect(log, isNot(contains('<user_profile')));
  });

  test('an error response echoing the prompt is redacted too', () async {
    final echo = jsonEncode({
      'error': {'message': 'invalid request: $payload'},
    });
    final adapter = _RecordingAdapter(statusCode: 400, responseText: echo);
    final client = DioHttpClient(adapter: adapter);
    addTearDown(client.close);

    final outgoing = newRequest()..body = '{"model":"test-model"}';
    final response = await client.send(outgoing);
    expect(await response.stream.toBytes(), utf8.encode(echo));

    final log = await waitForLog(const ['done']);
    expect(log, matches(RegExp(r'\[RES \d+\] body=')));
    expect(log, contains('[memory:user_profile omitted'));
    expect(log, contains('invalid request'));
    expect(log, isNot(contains('Ada Lovelace')));
    expect(log, isNot(contains('secret notebook')));
    expect(log, isNot(contains('preferred_name')));
  });

  test(
    'redactBodies omits synthetic memory text from request, response and error logs',
    () async {
      const marker = 'synthetic_secret_memory_marker';
      final echo = jsonEncode({
        'error': {'message': 'invalid request: $marker'},
      });
      final adapter = _RecordingAdapter(statusCode: 400, responseText: echo);
      final client = DioHttpClient(adapter: adapter, redactBodies: true);
      addTearDown(client.close);
      final originalBody = jsonEncode({
        'model': 'test-model',
        'messages': [
          {'role': 'user', 'content': 'writer evidence $marker'},
        ],
      });
      final outgoing = newRequest()..body = originalBody;
      final response = await client.send(outgoing);
      expect(await response.stream.toBytes(), utf8.encode(echo));
      expect(utf8.decode(adapter.received.takeBytes()), originalBody);
      final log = await waitForLog(const ['status=400', 'done']);
      expect(log, isNot(contains(marker)));
      expect(log, contains('body=<redacted sensitive request'));
      expect(log, contains('body=<redacted sensitive response'));
      expect(log, contains('status=400'));
    },
  );

  test(
    'memory purpose generation logs omit the synthetic private marker',
    () async {
      final previousHttp = HttpOverrides.current;
      HttpOverrides.global = null;
      addTearDown(() => HttpOverrides.global = previousHttp);
      const marker = 'synthetic_secret_memory_marker';
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((request) async {
        await request.drain<void>();
        request.response.headers.contentType = ContentType.json;
        request.response.write(
          jsonEncode({
            'id': 'x',
            'object': 'chat.completion',
            'created': 1,
            'model': 'gpt-4o-mini',
            'choices': [
              {
                'index': 0,
                'message': {'role': 'assistant', 'content': 'ok'},
                'finish_reason': 'stop',
              },
            ],
            'usage': {
              'prompt_tokens': 1,
              'completion_tokens': 1,
              'total_tokens': 2,
            },
          }),
        );
        await request.response.close();
      });
      await ChatApiService.generateMessage(
        config: ProviderConfig(
          id: 'LogTest',
          enabled: true,
          name: 'LogTest',
          apiKey: 'test',
          baseUrl: 'http://${server.address.address}:${server.port}/v1',
          providerType: ProviderKind.openai,
        ),
        modelId: 'gpt-4o-mini',
        conversationId: 'c1',
        attribution: const UsageAttribution(
          UsagePurpose.memory,
          conversationId: 'c1',
        ),
        messages: [
          {'role': 'user', 'content': 'Evidence marker: $marker'},
        ],
        textOnly: true,
      );
      final log = await waitForLog(const ['status=200']);
      expect(log, contains('body=<redacted sensitive request'));
      expect(log, isNot(contains(marker)));
      expect(log, contains('status=200'));
    },
  );

  test(
    'chat with an isolated memory block omits the marker from logs',
    () async {
      final previousHttp = HttpOverrides.current;
      HttpOverrides.global = null;
      addTearDown(() => HttpOverrides.global = previousHttp);
      const marker = 'synthetic_secret_memory_marker';
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((request) async {
        await request.drain<void>();
        request.response.headers.contentType = ContentType(
          'text',
          'event-stream',
        );
        final data = {
          'choices': [
            {
              'index': 0,
              'delta': {'content': 'ok'},
              'finish_reason': 'stop',
            },
          ],
        };
        request.response.write('data: ${jsonEncode(data)}\n\n');
        request.response.write('data: [DONE]\n\n');
        await request.response.close();
      });
      await ChatApiService.sendMessageStream(
        config: ProviderConfig(
          id: 'LogChatTest',
          enabled: true,
          name: 'LogChatTest',
          apiKey: 'test',
          baseUrl: 'http://${server.address.address}:${server.port}/v1',
          providerType: ProviderKind.openai,
        ),
        modelId: 'gpt-4o-mini',
        messages: const [
          {'role': 'system', 'content': 'host system'},
          {'role': 'user', 'content': 'host question'},
        ],
        resolveDispatchMessages: (messages) async => stackIsolatedMemoryBlock(
          messages,
          memoryBlock:
              '<user_memory type="identity">\n- $marker\n</user_memory>',
        ),
      ).toList();
      final log = await waitForLog(const ['status=200']);
      expect(log, contains('body=<redacted sensitive request'));
      expect(log, isNot(contains(marker)));
      expect(log, contains('status=200'));
    },
  );
}
