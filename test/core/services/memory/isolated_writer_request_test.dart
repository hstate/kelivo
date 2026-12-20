import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:Kelivo/core/services/memory/isolated_writer_request.dart';
import 'package:flutter_test/flutter_test.dart';

class _CapturingClient extends http.BaseClient {
  final List<String> bodies = <String>[];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (request is http.Request) {
      bodies.add(utf8.decode(request.bodyBytes));
    }
    return http.StreamedResponse(
      Stream<List<int>>.value(utf8.encode('{}')),
      200,
      headers: const {'content-type': 'application/json'},
    );
  }

  @override
  void close() {}
}

void main() {
  const memory = '证据：这是私有记忆正文';

  test('stacking extracts the block before markers are removed', () {
    final host = <Map<String, dynamic>>[
      {'role': 'system', 'content': 'host system'},
      {'role': 'user', 'content': 'host question'},
    ];
    final stacked = stackIsolatedMemoryBlock(host, memoryBlock: memory);
    expect(isolatedMemoryBlocks(stacked), [memory]);
    expect(stacked.first['content'], contains(memory));
    expect(stacked.first.containsKey(isolatedMemoryMarkerKey), isTrue);
    expect(host.first['content'], 'host system');

    final dispatched = withoutIsolatedMemoryMarkers(stacked);
    expect(dispatched.first['content'], contains(memory));
    expect(
      dispatched.any((m) => m.containsKey(isolatedMemoryMarkerKey)),
      isFalse,
    );
  });

  test('chat completion system message loses only the stacked memory', () {
    final body = <String, dynamic>{
      'model': 'gpt-test',
      'messages': [
        {'role': 'system', 'content': 'host system\n\n$memory'},
        {'role': 'user', 'content': 'question'},
        {'role': 'tool', 'content': 'tool result'},
      ],
    };
    stripIsolatedMemoryFromRequestBody(body, [memory]);
    final messages = (body['messages'] as List).cast<Map>();
    expect(messages.first['content'], 'host system');
    expect(messages[1]['content'], 'question');
    expect(messages[2]['content'], 'tool result');
  });

  test('standalone memory system message is dropped', () {
    final body = <String, dynamic>{
      'messages': [
        {'role': 'system', 'content': 'host system'},
        {'role': 'system', 'content': memory},
        {'role': 'user', 'content': 'question'},
      ],
    };
    stripIsolatedMemoryFromRequestBody(body, [memory]);
    final messages = (body['messages'] as List).cast<Map>();
    expect(messages, hasLength(2));
    expect(messages.first['content'], 'host system');
    expect(messages.last['content'], 'question');
  });

  test(
    'responses instructions, claude system and gemini instruction strip',
    () {
      final responses = <String, dynamic>{
        'instructions': 'host instructions\n\n$memory',
        'input': [
          {'role': 'user', 'content': 'question'},
        ],
      };
      stripIsolatedMemoryFromRequestBody(responses, [memory]);
      expect(responses['instructions'], 'host instructions');
      expect(
        (responses['input'] as List).cast<Map>().single['content'],
        'question',
      );

      final claude = <String, dynamic>{
        'system': 'host system\n\n$memory',
        'messages': [
          {'role': 'user', 'content': 'question'},
        ],
      };
      stripIsolatedMemoryFromRequestBody(claude, [memory]);
      expect(claude['system'], 'host system');

      final gemini = <String, dynamic>{
        'systemInstruction': {
          'parts': [
            {'text': 'host system\n\n$memory'},
          ],
        },
        'contents': [
          {
            'role': 'user',
            'parts': [
              {'text': 'question'},
            ],
          },
        ],
      };
      stripIsolatedMemoryFromRequestBody(gemini, [memory]);
      final parts = ((gemini['systemInstruction'] as Map)['parts'] as List)
          .cast<Map>();
      expect(parts.single['text'], 'host system');
    },
  );

  test('only system fields are stripped, host user text is preserved', () {
    final body = <String, dynamic>{
      'messages': [
        {'role': 'system', 'content': 'host\n\n$memory'},
        {'role': 'user', 'content': 'host question $memory'},
      ],
    };
    stripIsolatedMemoryFromRequestBody(body, [memory]);
    final messages = (body['messages'] as List).cast<Map>();
    expect(messages.first['content'], 'host');
    expect(messages.last['content'], 'host question $memory');
  });

  test('continuation client strips memory from follow-ups only', () async {
    final inner = _CapturingClient();
    final client = IsolatedMemoryContinuationClient(
      inner,
      memoryBlocks: const [memory],
    );
    Future<void> post(Map<String, dynamic> body) async {
      final request =
          http.Request(
              'POST',
              Uri.parse('https://example.test/v1/chat/completions'),
            )
            ..headers['content-type'] = 'application/json; charset=utf-8'
            ..body = jsonEncode(body);
      final response = await client.send(request);
      await response.stream.drain<void>();
    }

    await post({
      'messages': [
        {'role': 'system', 'content': 'host system\n\n$memory'},
        {'role': 'user', 'content': 'question'},
      ],
    });
    await post({
      'messages': [
        {'role': 'system', 'content': 'host system\n\n$memory'},
        {'role': 'user', 'content': 'question'},
        {'role': 'assistant', 'content': 'tool call'},
        {'role': 'tool', 'content': 'tool result'},
      ],
    });

    final first = jsonDecode(inner.bodies[0]) as Map<String, dynamic>;
    final second = jsonDecode(inner.bodies[1]) as Map<String, dynamic>;
    expect(
      ((first['messages'] as List).first as Map)['content'],
      contains(memory),
    );
    final secondMessages = (second['messages'] as List).cast<Map>();
    expect(secondMessages.first['content'], 'host system');
    expect(secondMessages.last['content'], 'tool result');
    expect(inner.bodies[1], isNot(contains(memory)));
  });

  test('append helper adds a block to each provider system shape', () {
    final chat = <String, dynamic>{
      'messages': [
        {'role': 'system', 'content': 'host'},
        {'role': 'user', 'content': 'question'},
      ],
    };
    appendIsolatedMemoryBlockToRequestBody(chat, 'fresh');
    expect(
      ((chat['messages'] as List).first as Map)['content'],
      'host\n\nfresh',
    );

    final responses = <String, dynamic>{
      'instructions': 'host instructions',
      'input': [
        {'role': 'user', 'content': 'question'},
      ],
    };
    appendIsolatedMemoryBlockToRequestBody(responses, 'fresh');
    expect(responses['instructions'], 'host instructions\n\nfresh');

    final claude = <String, dynamic>{
      'system': 'host system',
      'messages': [
        {'role': 'user', 'content': 'question'},
      ],
    };
    appendIsolatedMemoryBlockToRequestBody(claude, 'fresh');
    expect(claude['system'], 'host system\n\nfresh');

    final gemini = <String, dynamic>{
      'systemInstruction': {
        'parts': [
          {'text': 'host'},
        ],
      },
      'contents': [
        {'role': 'user', 'parts': []},
      ],
    };
    appendIsolatedMemoryBlockToRequestBody(gemini, 'fresh');
    final parts = ((gemini['systemInstruction'] as Map)['parts'] as List)
        .cast<Map>();
    expect(parts.last['text'], 'fresh');
  });

  test('continuation client injects fresh block on follow-up', () async {
    final inner = _CapturingClient();
    var resolveCalls = 0;
    final client = IsolatedMemoryContinuationClient(
      inner,
      memoryBlocks: const [memory],
      resolveFollowUpBlock: (extraInputTokens) async {
        resolveCalls++;
        expect(extraInputTokens, greaterThanOrEqualTo(0));
        return 'fresh verified memory';
      },
    );
    Future<void> post(Map<String, dynamic> body) async {
      final request =
          http.Request(
              'POST',
              Uri.parse('https://example.test/v1/chat/completions'),
            )
            ..headers['content-type'] = 'application/json; charset=utf-8'
            ..body = jsonEncode(body);
      final response = await client.send(request);
      await response.stream.drain<void>();
    }

    await post({
      'messages': [
        {'role': 'system', 'content': 'host system\n\n$memory'},
        {'role': 'user', 'content': 'question'},
      ],
    });
    // A provider may have dropped the old block from its follow-up base.
    await post({
      'messages': [
        {'role': 'system', 'content': 'host system'},
        {'role': 'user', 'content': 'question'},
        {'role': 'assistant', 'content': 'tool call'},
        {'role': 'tool', 'content': 'tool result'},
      ],
    });

    expect(resolveCalls, 1);
    final second = jsonDecode(inner.bodies[1]) as Map<String, dynamic>;
    final secondMessages = (second['messages'] as List).cast<Map>();
    expect(
      secondMessages.first['content'],
      'host system\n\nfresh verified memory',
    );
    expect(inner.bodies[1], isNot(contains(memory)));
  });
}
