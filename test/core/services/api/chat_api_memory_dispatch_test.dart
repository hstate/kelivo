import 'dart:convert';
import 'dart:io';

import 'package:Kelivo/core/models/auto_retry_options.dart';
import 'package:Kelivo/core/providers/settings_provider.dart';
import 'package:Kelivo/core/services/api/chat_api_service.dart';
import 'package:Kelivo/core/services/memory/isolated_writer_request.dart';
import 'package:flutter_test/flutter_test.dart';

ProviderConfig _openAIConfig(String baseUrl) => ProviderConfig(
  id: 'MemoryDispatchApiTest',
  enabled: true,
  name: 'MemoryDispatchApiTest',
  apiKey: 'test-key',
  baseUrl: baseUrl,
  providerType: ProviderKind.openai,
);

AutoRetryOptions _retryOnce() => AutoRetryOptions(
  enabled: true,
  maxRetries: 1,
  initialDelayMs: 0,
  multiplier: 2,
  maxDelayMs: 0,
  jitter: false,
  retryOnNetworkError: true,
  retryStatusCodes: AutoRetryOptions.defaultRetryStatusCodes,
  retryKeywords: AutoRetryOptions.defaultRetryKeywords,
  stopKeywords: AutoRetryOptions.defaultStopKeywords,
);

void main() {
  test('retry re-runs the memory resolver and sends the fresh block', () async {
    final bodies = <String>[];
    var requests = 0;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      requests++;
      bodies.add(await utf8.decoder.bind(request).join());
      if (requests == 1) {
        request.response.statusCode = HttpStatus.serviceUnavailable;
        request.response.write('overloaded');
        await request.response.close();
        return;
      }
      request.response.statusCode = HttpStatus.ok;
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

    const firstBlock = '第一轮记忆正文 alpha';
    const secondBlock = '第二轮记忆正文 beta';
    var resolverCalls = 0;
    final chunks = await ChatApiService.sendMessageStream(
      config: _openAIConfig(
        'http://${server.address.address}:${server.port}/v1',
      ),
      modelId: 'gpt-4o-mini',
      messages: const [
        {'role': 'system', 'content': 'host system'},
        {'role': 'user', 'content': 'hello'},
      ],
      resolveDispatchMessages: (messages) async {
        resolverCalls++;
        return stackIsolatedMemoryBlock(
          messages,
          memoryBlock: resolverCalls == 1 ? firstBlock : secondBlock,
        );
      },
      retryOverride: _retryOnce(),
    ).toList();

    expect(requests, 2);
    expect(resolverCalls, 2);
    expect(bodies, hasLength(2));
    expect(bodies[0], contains(firstBlock));
    expect(bodies[0], isNot(contains(secondBlock)));
    expect(bodies[1], contains(secondBlock));
    expect(bodies[1], isNot(contains(firstBlock)));
    expect(bodies[1], contains('host system'));
    expect(chunks, isNotEmpty);
  });

  test('tool follow-up after revocation sends no stale memory body', () async {
    final bodies = <String>[];
    var requests = 0;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      requests++;
      bodies.add(await utf8.decoder.bind(request).join());
      request.response.statusCode = HttpStatus.ok;
      request.response.headers.contentType = ContentType(
        'text',
        'event-stream',
      );
      final data = requests == 1
          ? {
              'choices': [
                {
                  'index': 0,
                  'delta': {
                    'role': 'assistant',
                    'tool_calls': [
                      {
                        'index': 0,
                        'id': 'call_1',
                        'type': 'function',
                        'function': {'name': 'lookup', 'arguments': '{}'},
                      },
                    ],
                  },
                  'finish_reason': 'tool_calls',
                },
              ],
            }
          : {
              'choices': [
                {
                  'index': 0,
                  'delta': {'content': 'done'},
                  'finish_reason': 'stop',
                },
              ],
            };
      request.response.write('data: ${jsonEncode(data)}\n\n');
      request.response.write('data: [DONE]\n\n');
      await request.response.close();
    });

    const memory = '权限撤销后不得再次发送的记忆正文';
    var memoryAllowed = true;
    var resolverCalls = 0;
    var toolCalls = 0;
    final chunks = await ChatApiService.sendMessageStream(
      config: _openAIConfig(
        'http://${server.address.address}:${server.port}/v1',
      ),
      modelId: 'gpt-4o-mini',
      messages: const [
        {'role': 'system', 'content': 'host system'},
        {'role': 'user', 'content': 'look it up'},
      ],
      tools: const [
        {
          'type': 'function',
          'function': {
            'name': 'lookup',
            'description': 'Lookup a value',
            'parameters': {'type': 'object', 'properties': <String, dynamic>{}},
          },
        },
      ],
      onToolCall: (name, arguments, {toolCallId}) async {
        toolCalls++;
        // Permissions are revoked while the tool runs, before the follow-up.
        memoryAllowed = false;
        return 'tool result text';
      },
      resolveDispatchMessages: (messages) async {
        resolverCalls++;
        if (!memoryAllowed) return messages;
        return stackIsolatedMemoryBlock(messages, memoryBlock: memory);
      },
      retryOverride: const AutoRetryOptions.defaults(),
    ).toList();

    expect(requests, 2);
    expect(toolCalls, 1);
    expect(resolverCalls, 1);
    expect(bodies, hasLength(2));
    expect(bodies[0], contains(memory));
    expect(bodies[0], isNot(contains(isolatedMemoryMarkerKey)));
    expect(bodies[1], isNot(contains(memory)));
    expect(bodies[1], isNot(contains(isolatedMemoryMarkerKey)));
    expect(bodies[1], contains('host system'));
    expect(bodies[1], contains('tool result text'));
    expect(bodies[1], contains('lookup'));
    expect(chunks, isNotEmpty);
  });

  test('tool follow-up re-resolves a fresh memory block', () async {
    final bodies = <String>[];
    var requests = 0;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      requests++;
      bodies.add(await utf8.decoder.bind(request).join());
      request.response.statusCode = HttpStatus.ok;
      request.response.headers.contentType = ContentType(
        'text',
        'event-stream',
      );
      final data = requests == 1
          ? {
              'choices': [
                {
                  'index': 0,
                  'delta': {
                    'role': 'assistant',
                    'tool_calls': [
                      {
                        'index': 0,
                        'id': 'call_1',
                        'type': 'function',
                        'function': {'name': 'lookup', 'arguments': '{}'},
                      },
                    ],
                  },
                  'finish_reason': 'tool_calls',
                },
              ],
            }
          : {
              'choices': [
                {
                  'index': 0,
                  'delta': {'content': 'done'},
                  'finish_reason': 'stop',
                },
              ],
            };
      request.response.write('data: ${jsonEncode(data)}\n\n');
      request.response.write('data: [DONE]\n\n');
      await request.response.close();
    });

    const first = '第一轮旧记忆正文';
    const fresh = '工具之后重新复核的新记忆正文';
    var followUpCalls = 0;
    final chunks = await ChatApiService.sendMessageStream(
      config: _openAIConfig(
        'http://${server.address.address}:${server.port}/v1',
      ),
      modelId: 'gpt-4o-mini',
      messages: const [
        {'role': 'system', 'content': 'host system'},
        {'role': 'user', 'content': 'look it up'},
      ],
      tools: const [
        {
          'type': 'function',
          'function': {
            'name': 'lookup',
            'description': 'Lookup a value',
            'parameters': {'type': 'object', 'properties': <String, dynamic>{}},
          },
        },
      ],
      onToolCall: (name, arguments, {toolCallId}) async => 'tool result text',
      resolveDispatchMessages: (messages) async =>
          stackIsolatedMemoryBlock(messages, memoryBlock: first),
      resolveFollowUpMemoryBlock: (extraInputTokens) async {
        followUpCalls++;
        return fresh;
      },
      retryOverride: const AutoRetryOptions.defaults(),
    ).toList();

    expect(requests, 2);
    expect(followUpCalls, 1);
    expect(bodies[0], contains(first));
    expect(bodies[1], isNot(contains(first)));
    expect(bodies[1], contains(fresh));
    expect(bodies[1], isNot(contains(isolatedMemoryMarkerKey)));
    expect(bodies[1], contains('host system'));
    expect(bodies[1], contains('tool result text'));
    expect(bodies[1], contains('lookup'));
    expect(chunks, isNotEmpty);
  });
}
