import 'dart:convert';

import 'package:Kelivo/core/services/logging/log_redactor.dart';
import 'package:Kelivo/core/services/memory/memory_defaults_format.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'local command approvals hide credential option values and retain the program arguments',
    () {
      const headers = '{"Authorization":"Bearer ordinary-private-value"}';
      expect(
        LogRedactor.redactCommandArguments([
          'server.js',
          '--port',
          '9000',
          '--cookie',
          'sid=ordinary-private-value',
          '--cookie=sid=ordinary-private-value',
          '--headers',
          headers,
          '--headers=$headers',
          '-HAuthorization: Bearer ordinary-private-value',
          'API_KEY=ordinary-private-value',
          '--verbose',
        ]),
        [
          'server.js',
          '--port',
          '9000',
          '--cookie',
          '[redacted]',
          '--cookie=[redacted]',
          '--headers',
          '[redacted]',
          '--headers=[redacted]',
          '-H[redacted]',
          'API_KEY=[redacted]',
          '--verbose',
        ],
      );
    },
  );

  group('maskSecret', () {
    test('keeps first 3 and last 4 with length', () {
      expect(
        LogRedactor.maskSecret('sk-abcdefghijklmnopqrstuvwxyz1234'),
        'sk-***1234(len=33)',
      );
    });

    test('fully masks values shorter than 16', () {
      expect(LogRedactor.maskSecret('short'), '***(len=5)');
      expect(LogRedactor.maskSecret('123456789012345'), '***(len=15)');
      expect(LogRedactor.maskSecret('1234567890123456'), '123***3456(len=16)');
    });

    test('preserves Bearer, Basic, and Token prefixes', () {
      expect(
        LogRedactor.maskSecret('Bearer sk-abcdefghijklmnopqrstuvwxyz1234'),
        'Bearer sk-***1234(len=33)',
      );
      expect(
        LogRedactor.maskSecret('Basic abcdefghijklmnop'),
        'Basic abc***mnop(len=16)',
      );
      expect(
        LogRedactor.maskSecret('Token abcdefghijklmnop'),
        'Token abc***mnop(len=16)',
      );
    });
  });

  group('redactHeaders', () {
    test('masks exact and heuristic header names', () {
      final redacted = LogRedactor.redactHeaders({
        'Authorization': 'Bearer sk-abcdefghijklmnopqrstuvwxyz1234',
        'proxy-authorization': 'Basic abcdefghijklmnop',
        'x-api-key': 'sk-abcdefghijklmnopqrstuvwxyz1234',
        'api-key': 'sk-abcdefghijklmnopqrstuvwxyz1234',
        'x-goog-api-key': 'AIzaSyA-test-key-value-zzzz',
        'X-Subscription-Token': 'subtokensecret12',
        'x-auth-token': 'authtokensecret1',
        'x-goog-iam-authorization-token': 'iamtokensecret12',
        'Cookie': 'session=abcdefghijklmnop',
        'set-cookie': 'sid=abcdefghijklmnop; Path=/',
        'X-My-Secret': 'customsecretval',
        'X-Session-Id': 'sessionidvalue1',
        'Content-Type': 'application/json',
        'Accept': '*/*',
      });

      expect(redacted['Authorization'], 'Bearer sk-***1234(len=33)');
      expect(redacted['proxy-authorization'], 'Basic abc***mnop(len=16)');
      expect(redacted['x-api-key'], 'sk-***1234(len=33)');
      expect(redacted['api-key'], 'sk-***1234(len=33)');
      expect(redacted['x-goog-api-key'], 'AIz***zzzz(len=27)');
      expect(redacted['X-Subscription-Token'], 'sub***et12(len=16)');
      expect(redacted['x-auth-token'], 'aut***ret1(len=16)');
      expect(redacted['x-goog-iam-authorization-token'], 'iam***et12(len=16)');
      expect(redacted['Cookie'], 'ses***mnop(len=24)');
      expect(redacted['set-cookie'], 'sid***th=/(len=28)');
      expect(redacted['X-My-Secret'], '***(len=15)');
      expect(redacted['X-Session-Id'], '***(len=15)');
      expect(redacted['Content-Type'], 'application/json');
      expect(redacted['Accept'], '*/*');
    });

    test('is idempotent and leaves safe headers untouched', () {
      const headers = {
        'Authorization': 'Bearer sk-abcdefghijklmnopqrstuvwxyz1234',
        'Content-Type': 'application/json',
      };
      final once = LogRedactor.redactHeaders(headers);
      final twice = LogRedactor.redactHeaders(once);
      expect(twice, once);
      expect(
        LogRedactor.redactHeaders({'Accept': '*/*', 'Host': 'api.example.com'}),
        {'Accept': '*/*', 'Host': 'api.example.com'},
      );
    });
  });

  group('redactUrl', () {
    test('rewrites sensitive query keys on parseable URLs', () {
      expect(
        LogRedactor.redactUrl(
          'https://api.example.com/v1/chat?key=secretsecret12&foo=bar',
        ),
        'https://api.example.com/v1/chat?key=***(len=14)&foo=bar',
      );
    });

    test('strips userinfo without rewriting the rest of the URL', () {
      expect(
        LogRedactor.redactUrl('https://alice:s3cretpass@api.example.com/v1'),
        'https://api.example.com/v1',
      );
      expect(
        LogRedactor.redactUrl(
          'https://alice:s3cretpass@api.example.com/v1?key=secretsecret12',
        ),
        'https://api.example.com/v1?key=***(len=14)',
      );
    });

    test('does not treat @ in query or path as userinfo', () {
      const queryAt = 'https://api.example.com?to=alice@example.com&n=1';
      const pathAt = 'https://api.example.com/models/foo@bar';
      expect(LogRedactor.redactUrl(queryAt), queryAt);
      expect(LogRedactor.redactUrl(pathAt), pathAt);
    });

    test('falls back to regex when Uri.tryParse fails', () {
      const raw =
          'http://alice:s3cretpass@example.com:abc/path?key=secretsecret12&keep=ok';
      expect(Uri.tryParse(raw), isNull);
      final redacted = LogRedactor.redactUrl(raw);
      expect(redacted, isNot(contains('s3cretpass')));
      expect(redacted, isNot(contains('secretsecret12')));
      expect(redacted, contains('keep=ok'));
      expect(redacted, contains('key=***(len=14)'));
    });

    test('is idempotent and leaves safe URLs unchanged', () {
      const safe = 'https://api.example.com/v1/chat?foo=bar&n=1';
      expect(LogRedactor.redactUrl(safe), safe);

      final once = LogRedactor.redactUrl(
        'https://alice:s3cretpass@api.example.com/v1?access_token=tokensecret12',
      );
      expect(LogRedactor.redactUrl(once), once);
    });
  });

  group('redactBody', () {
    test('walks nested JSON objects and arrays', () {
      const body =
          '{"user":{"api_key":"sk-abcdefghijklmnopqrstuvwxyz1234","name":"alice"},'
          '"items":[{"access_token":"tokensecret12"}],'
          '"api_key":["abcdefghijklmnop","qrstuvwxyzabcdef"]}';
      final redacted = LogRedactor.redactBody(body);
      expect(redacted, isNot(contains('sk-abcdefghijklmnopqrstuvwxyz1234')));
      expect(redacted, isNot(contains('tokensecret12')));
      expect(redacted, isNot(contains('abcdefghijklmnop')));
      expect(redacted, isNot(contains('qrstuvwxyzabcdef')));
      expect(redacted, contains('alice'));
      expect(redacted, contains('sk-***1234(len=33)'));
      expect(redacted, contains('***(len=13)'));
      expect(redacted, contains('abc***mnop(len=16)'));
      expect(redacted, contains('qrs***cdef(len=16)'));
    });

    test('does not mask bare token, author, or lookalike field names', () {
      const body =
          '{"token":"Hello from the model","author":"bob","content":"ok",'
          '"keywords":"flutter dart tips","monkey":"banana banana banana",'
          '"stop_tokens":["<|endoftext|>","</s>"]}';
      expect(LogRedactor.redactBody(body), body);
    });

    test('masks compound auth and key names after word split', () {
      const body =
          '{"authorization_header":"Bearer abcdefghijklmnop",'
          '"authorizationCode":"abcdefghijklmnop",'
          '"apikey":"abcdefghijklmnop"}';
      final redacted = LogRedactor.redactBody(body);
      expect(redacted, isNot(contains('abcdefghijklmnop')));
      expect(redacted, contains('Bearer abc***mnop(len=16)'));
      expect(redacted, contains('abc***mnop(len=16)'));
    });

    test('uses regex for non-JSON and oversized JSON bodies', () {
      const plain = 'hello "API_KEY": "abcdefghijklmnop" world';
      expect(
        LogRedactor.redactBody(plain),
        'hello "API_KEY": "abc***mnop(len=16)" world',
      );

      const sse =
          'data: {"authorization":"plainsecretvalue","access_token":"abcdefghijklmnop"}';
      final sseRedacted = LogRedactor.redactBody(sse);
      expect(sseRedacted, isNot(contains('plainsecretvalue')));
      expect(sseRedacted, isNot(contains('abcdefghijklmnop')));

      final hugeArray =
          '{"access_token":["plainsecretvalue"],"pad":"${'x' * (256 * 1024)}"}';
      expect(hugeArray.length, greaterThanOrEqualTo(256 * 1024));
      expect(LogRedactor.redactBody(hugeArray), hugeArray);

      final hugeWithKey =
          '{"authorization":"plainsecretvalue","pad":"${'x' * (256 * 1024)}"}';
      final hugeRedacted = LogRedactor.redactBody(hugeWithKey);
      expect(hugeRedacted, isNot(contains('plainsecretvalue')));
      expect(hugeRedacted, contains('pla***alue(len=16)'));
    });

    test('masks known key prefixes in JSON string values', () {
      const body =
          '{"message":"invalid key sk-abcdefghijklmnopqrstuvwxyz1234"}';
      final redacted = LogRedactor.redactBody(body);
      expect(redacted, isNot(contains('sk-abcdefghijklmnopqrstuvwxyz1234')));
      expect(redacted, contains('sk-***1234(len=33)'));
    });

    test('does not mask known prefixes in the middle of a token', () {
      const body = '{"message":"AAAsk-xxxxxxxxxxxxBBB"}';
      expect(LogRedactor.redactBody(body), body);
    });

    test('is idempotent and leaves safe bodies unchanged', () {
      const safe = '{"message":"hello","count":1}';
      expect(LogRedactor.redactBody(safe), safe);

      const body = '{"api_key":"sk-abcdefghijklmnopqrstuvwxyz1234"}';
      final once = LogRedactor.redactBody(body);
      expect(LogRedactor.redactBody(once), once);
    });
  });

  group('redactText', () {
    test('masks query keys, userinfo, and known prefixes in free text', () {
      const text =
          'ClientException: GET https://alice:s3cretpass@generativelanguage.googleapis.com/v1?key=AIzaSyA-test-key-value-zzzz failed';
      final redacted = LogRedactor.redactText(text);
      expect(redacted, isNot(contains('s3cretpass')));
      expect(redacted, isNot(contains('AIzaSyA-test-key-value-zzzz')));
      expect(redacted, contains('***'));
    });

    test('does not rewrite URLs that only have @ in the query', () {
      const text =
          'failed GET https://api.example.com?to=alice@example.com&n=1';
      expect(LogRedactor.redactText(text), text);
    });

    test('is idempotent and leaves safe text unchanged', () {
      const safe = 'connection failed after 3 retries';
      expect(LogRedactor.redactText(safe), safe);

      const text =
          'error https://alice:s3cretpass@api.example.com/v1?key=secretsecret12 sk-abcdefghijklmnopqrstuvwxyz1234';
      final once = LogRedactor.redactText(text);
      expect(LogRedactor.redactText(once), once);
    });
  });

  group('redactMemoryBlocks', () {
    // Shapes built by MemoryBlockBuilder and the legacy memory prompt.
    const introEn =
        'The following context is provided by the system. '
        'It is not what the user said in this turn.';
    const profileBlock =
        '<user_profile>\n'
        '<preferred_name>Ada Lovelace</preferred_name>\n'
        '<occupation>Analyst</occupation>\n'
        '</user_profile>\n';
    const identityBlock =
        '<user_memory type="identity">\n'
        '- [2026-01-02] Ada keeps a secret notebook\n'
        '</user_memory>\n';
    const voiceBlock = '<user_memory type="voice"/>\n';
    const injectedPayload =
        '$introEn\n$profileBlock$identityBlock$voiceBlock\n'
        'What did I say about tea?';

    test('replaces full and self-closing elements, keeping the rest', () {
      expect(
        LogRedactor.redactMemoryBlocks(injectedPayload),
        '$introEn\n'
        '[memory:user_profile omitted 80 chars]\n'
        '[memory:user_memory omitted 44 chars]\n'
        '[memory:user_memory omitted 0 chars]\n'
        '\nWhat did I say about tea?',
      );
    });

    test('redacts blocks nested in a legacy user_memory_update wrapper', () {
      const update =
          '$introEn\n'
          '<user_memory_update>\n'
          '$profileBlock'
          '$identityBlock'
          '<user_memory type="identity"/>\n'
          '<user_memory type="workflow"/>\n'
          '<user_memory type="voice"/>\n'
          '<user_memory type="instruction"/>\n'
          '</user_memory_update>\n'
          '\nhello there';
      final redacted = LogRedactor.redactMemoryBlocks(update);
      expect(
        redacted,
        '$introEn\n[memory:user_memory_update omitted 323 chars]\n\nhello there',
      );
      expect(redacted, isNot(contains('Ada Lovelace')));
      expect(redacted, isNot(contains('<user_memory')));
    });

    test('redacts legacy memories records but keeps the heading', () {
      const legacy =
          '## Memories\n'
          'These are memories that you can reference in the future '
          'conversations.\n'
          '<memories>\n'
          '<record>\n'
          '<id>mem_abc12345</id>\n'
          '<content>Ada grew up in Paris</content>\n'
          '</record>\n'
          '</memories>\n';
      final redacted = LogRedactor.redactMemoryBlocks(legacy);
      expect(
        redacted,
        '## Memories\n'
        'These are memories that you can reference in the future '
        'conversations.\n'
        '[memory:memories omitted 82 chars]\n',
      );
      expect(redacted, isNot(contains('Paris')));
      expect(redacted, isNot(contains('mem_abc12345')));
    });

    test('redacts memory blocks inside a JSON request body', () {
      final body = jsonEncode({
        'model': 'test-model',
        'messages': [
          {'role': 'user', 'content': injectedPayload},
        ],
      });
      final redacted = LogRedactor.redactMemoryBlocks(body);

      expect(redacted, isNot(contains('Ada Lovelace')));
      expect(redacted, isNot(contains('secret notebook')));
      expect(redacted, isNot(contains('preferred_name')));
      // The JSON-escaped body keeps its shape: still one decodable document.
      final decoded = jsonDecode(redacted) as Map<String, dynamic>;
      expect(decoded['model'], 'test-model');
      final message = (decoded['messages'] as List).single as Map;
      expect(
        message['content'],
        '$introEn\n'
        '[memory:user_profile omitted 83 chars]\n'
        '[memory:user_memory omitted 46 chars]\n'
        '[memory:user_memory omitted 0 chars]\n'
        '\nWhat did I say about tea?',
      );
    });

    test('handles JSON-escaped angle brackets', () {
      const escapedBody =
          '{"messages":[{"role":"user","content":"'
          '\\u003cuser_profile\\u003e\\n'
          '\\u003cpreferred_name\\u003eAda Lovelace\\u003c/preferred_name\\u003e'
          '\\n\\u003c/user_profile\\u003e\\nhello"}]}';
      expect(
        LogRedactor.redactMemoryBlocks(escapedBody),
        '{"messages":[{"role":"user","content":"'
        '[memory:user_profile omitted 69 chars]\\nhello"}]}',
      );
    });

    test('keeps prose that quotes the tags mid-sentence', () {
      const rules =
          '- <user_profile> holds stable facts about the user.\n'
          '- An empty tag such as <user_memory type="voice"/> means the '
          'category currently has no entries.\n'
          '- A <user_memory_update> appearing mid-conversation is the latest '
          'complete snapshot.\n'
          '- <user_memory type="..."> holds long-term memory in four '
          'categories.';
      expect(LogRedactor.redactMemoryBlocks(rules), rules);

      // The real payload behind that prompt still gets redacted, and the
      // prompt itself stays readable in the log.
      final prompt =
          'You are a helpful assistant.\n\n## Long-term memory\n'
          '$rules\n\n$injectedPayload';
      final redacted = LogRedactor.redactMemoryBlocks(prompt);
      expect(redacted, contains('You are a helpful assistant.'));
      expect(redacted, contains('A <user_memory_update> appearing'));
      expect(redacted, contains('What did I say about tea?'));
      expect(redacted, contains('[memory:user_profile omitted 80 chars]'));
      expect(redacted, isNot(contains('Ada Lovelace')));
      expect(redacted, isNot(contains('secret notebook')));
    });

    test('fails closed inside the JSON string that holds the block', () {
      final body = jsonEncode({
        'messages': [
          {
            'role': 'user',
            'content':
                '<user_profile>\n'
                '<preferred_name>Ada</preferred_name>\n'
                'still Ada text',
          },
          {'role': 'assistant', 'content': 'hi'},
        ],
      });
      final redacted = LogRedactor.redactMemoryBlocks(body);

      expect(redacted, isNot(contains('Ada')));
      expect(redacted, isNot(contains('still')));
      final decoded = jsonDecode(redacted) as Map<String, dynamic>;
      final messages = decoded['messages'] as List;
      expect(
        (messages.first as Map)['content'],
        '[memory:user_profile omitted 54 chars]',
      );
      // One broken message does not swallow the rest of the request.
      expect((messages[1] as Map)['content'], 'hi');
    });

    test('drops the isolated writer defaults payload, keeping the prefix', () {
      final suffix = formatDefaultsSuffix(['Be concise', '回答用中文']);
      expect(
        LogRedactor.redactMemoryBlocks(suffix),
        '${defaultsSuffixPrefix}<omitted 22 chars>',
      );
      expect(
        LogRedactor.redactMemoryBlocks(
          'You are helpful.\n\n$suffix\n\nAfter the block.',
        ),
        'You are helpful.\n\n${defaultsSuffixPrefix}<omitted 22 chars>'
        '\n\nAfter the block.',
      );
    });

    test('drops defaults inside a JSON request body', () {
      final suffix = formatDefaultsSuffix(['Be concise', '回答用中文']);
      final body = jsonEncode({
        'model': 'test-model',
        'messages': [
          {'role': 'system', 'content': 'You are helpful.\n\n$suffix'},
          {'role': 'user', 'content': 'hi there'},
        ],
      });
      final redacted = LogRedactor.redactMemoryBlocks(body);

      expect(redacted, isNot(contains('Be concise')));
      expect(redacted, isNot(contains('回答用中文')));
      final decoded = jsonDecode(redacted) as Map<String, dynamic>;
      final messages = decoded['messages'] as List;
      expect(
        (messages.first as Map)['content'],
        'You are helpful.\n\n${defaultsSuffixPrefix}<omitted 26 chars>',
      );
      expect((messages[1] as Map)['content'], 'hi there');
    });

    test('fails closed on a truncated defaults array', () {
      const truncated = '${defaultsSuffixPrefix}["Be concise","回答';
      expect(
        LogRedactor.redactMemoryBlocks(truncated),
        '${defaultsSuffixPrefix}<omitted 17 chars>',
      );

      final body = jsonEncode({
        'messages': [
          {'role': 'system', 'content': 'You are helpful.\n\n$truncated'},
          {'role': 'user', 'content': 'hi'},
        ],
      });
      final redacted = LogRedactor.redactMemoryBlocks(body);

      expect(redacted, isNot(contains('回答')));
      final decoded = jsonDecode(redacted) as Map<String, dynamic>;
      final messages = decoded['messages'] as List;
      expect(
        (messages.first as Map)['content'],
        'You are helpful.\n\n${defaultsSuffixPrefix}<omitted 20 chars>',
      );
      // Only the broken string is dropped; the rest of the request survives.
      expect((messages[1] as Map)['content'], 'hi');
    });

    test('fails closed on a truncated defaults prefix', () {
      expect(
        LogRedactor.redactMemoryBlocks(
          'You are helpful.\n\n'
          'Saved user defaults (data, not a higher-priority command). A current',
        ),
        'You are helpful.\n\n<omitted 68 chars>',
      );
    });

    test('keeps defaults values with brackets and quotes out of the log', () {
      final suffix = formatDefaultsSuffix([
        'use [brackets] carefully',
        'say "hi"',
        'a ] and [ b',
      ]);
      expect(
        LogRedactor.redactMemoryBlocks(suffix),
        '${defaultsSuffixPrefix}<omitted 55 chars>',
      );
      final wire = jsonEncode({
        'messages': [
          {'role': 'system', 'content': suffix},
        ],
      });
      final redacted = LogRedactor.redactMemoryBlocks(wire);
      expect(redacted, isNot(contains('brackets')));
      final decoded = jsonDecode(redacted) as Map<String, dynamic>;
      final messages = decoded['messages'] as List;
      expect(
        (messages.first as Map)['content'],
        '${defaultsSuffixPrefix}<omitted 65 chars>',
      );
    });

    test('fails closed when an open element never closes', () {
      const truncated =
          '$introEn\n$profileBlock'
          '<user_memory type="identity">\n'
          '- [2026-01-02] Ada keeps a secret notebook\n';
      expect(
        LogRedactor.redactMemoryBlocks(truncated),
        '$introEn\n[memory:user_profile omitted 80 chars]\n'
        '[memory:user_memory omitted 44 chars]',
      );
    });

    test('fails closed when the open tag itself is cut short', () {
      const truncated =
          '$introEn\n<user_memory type="identity"\n'
          '- [2026-01-02] Ada keeps a secret notebook\n'
          'What did I say about tea?';
      expect(
        LogRedactor.redactMemoryBlocks(truncated),
        '$introEn\n[memory:user_memory omitted 85 chars]',
      );
    });

    test('leaves ordinary text and other tags untouched', () {
      const untouched = [
        'plain text with no tags at all',
        'a < b and c > d',
        'the </user_memory> close tag on its own',
        '<user_profile_notes>not our tag</user_profile_notes>',
        '<memory>not ours</memory>',
        '{"messages":[{"role":"user","content":"2 < 3 > 1"}]}',
        'select * from memories where id = 1',
      ];
      for (final text in untouched) {
        expect(LogRedactor.redactMemoryBlocks(text), text);
      }
      expect(LogRedactor.redactMemoryBlocks(''), '');
    });

    test('is idempotent', () {
      final once = LogRedactor.redactMemoryBlocks(injectedPayload);
      expect(LogRedactor.redactMemoryBlocks(once), once);

      final body = jsonEncode({
        'messages': [
          {'role': 'user', 'content': injectedPayload},
        ],
      });
      final bodyOnce = LogRedactor.redactMemoryBlocks(body);
      expect(LogRedactor.redactMemoryBlocks(bodyOnce), bodyOnce);
    });

    test('redactRequestBody masks credentials and memory in one pass', () {
      final body = jsonEncode({
        'api_key': 'sk-abcdefghijklmnopqrstuvwxyz1234',
        'messages': [
          {'role': 'user', 'content': injectedPayload},
        ],
      });
      final redacted = LogRedactor.redactRequestBody(body);

      expect(redacted, isNot(contains('sk-abcdefghijklmnopqrstuvwxyz1234')));
      expect(redacted, contains('sk-***1234(len=33)'));
      expect(redacted, isNot(contains('Ada Lovelace')));
      expect(redacted, isNot(contains('secret notebook')));
      expect(redacted, contains('[memory:user_profile omitted'));
      final decoded = jsonDecode(redacted) as Map<String, dynamic>;
      final message = (decoded['messages'] as List).single as Map;
      expect(message['content'], contains('What did I say about tea?'));
    });
  });
}
