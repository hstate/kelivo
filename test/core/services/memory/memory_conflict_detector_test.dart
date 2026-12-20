import 'package:Kelivo/core/services/memory/memory_conflict_detector.dart';
import 'package:flutter_test/flutter_test.dart';

MemoryConflictMatch? _detect(String existing, String candidate) =>
    detectMemoryConflict(existing: existing, candidate: candidate);

void _expectConflict(
  String existing,
  String candidate,
  MemoryConflictReason reason,
) {
  final match = _detect(existing, candidate);
  expect(match, isNotNull, reason: '$existing <> $candidate');
  expect(match!.reason, reason, reason: '$existing <> $candidate');
  expect(match.reasonCode, reason.name);
  expect(match.existingText, existing);
  // Symmetry: reversing the direction still reports the same kind and
  // returns the new existing text unchanged.
  final reversed = _detect(candidate, existing);
  expect(reversed, isNotNull, reason: '$candidate <> $existing');
  expect(reversed!.reason, reason, reason: '$candidate <> $existing');
  expect(reversed.existingText, candidate);
}

void _expectNoConflict(String existing, String candidate) {
  expect(
    _detect(existing, candidate),
    isNull,
    reason: '$existing <> $candidate',
  );
}

void main() {
  group('fail-open for non-conflicting shapes', () {
    test('duplicates after safe normalization are not conflicts', () {
      _expectNoConflict('Use Chinese.', ' use   chinese ');
      _expectNoConflict('默认用中文回答。', '默认用中文回答');
      _expectNoConflict('I like tea!', 'I like tea');
      _expectNoConflict('  \n\t', '默认用中文回答');
      _expectNoConflict('', '');
    });

    test('compatible qualifiers and related statements stay null', () {
      _expectNoConflict('默认用中文回答', '写代码时默认用中文回答');
      _expectNoConflict('I like tea', 'I like green tea');
      _expectNoConflict('我用中文回答', '写代码时我用中文回答');
      _expectNoConflict('I always use tabs', 'I use tabs');
      _expectNoConflict('默认用中文回答', '默认用中文回答，除非我要求英文');
    });

    test('different subjects, objects and topics stay null', () {
      _expectNoConflict('我喜欢茶', '他讨厌茶');
      _expectNoConflict('我喜欢茶', '我喜欢咖啡');
      _expectNoConflict('I like tea', 'I hate coffee');
      _expectNoConflict('I like tea', 'I hate tea in another cup');
      _expectNoConflict('我允许使用插件', '我禁止使用其他插件');
    });

    test('questions, observations and hedges stay null', () {
      _expectNoConflict('这次我用英文回答', '这次我用中文回答');
      _expectNoConflict(
        'I replied in English this time',
        'I replied in Chinese this time',
      );
      _expectNoConflict('Reply in Chinese?', 'Reply in English?');
      _expectNoConflict('Do you use Chinese', 'Do you use English');
      _expectNoConflict('你喜欢茶吗', '你喜欢茶');
      _expectNoConflict('I used Chinese', 'I used English');
    });

    test('only constructions, double negation and hedges stay null', () {
      _expectNoConflict('我不得不喜欢茶', '我喜欢茶');
      _expectNoConflict('我不仅喜欢茶', '我喜欢茶');
      _expectNoConflict('I do not only like tea', 'I like tea');
      _expectNoConflict('I can not only use Chinese', 'I use Chinese');
      _expectNoConflict('我不太喜欢茶', '我喜欢茶');
      _expectNoConflict('我不讨厌茶', '我喜欢茶');
      _expectNoConflict('我不喜欢茶', '我讨厌茶');
      _expectNoConflict('我没用过', '我用过');
      _expectNoConflict('This is not necessarily final', 'This is final');
    });

    test('digits and code-like tokens are never merged', () {
      _expectNoConflict('我不吃2个苹果', '我吃20个苹果');
      _expectNoConflict('Enable feature_1', 'Disable feature_10');
      _expectNoConflict('Version 1.5 is stable', 'Version 15 is stable');
      _expectNoConflict('Keep 1,000 rows', 'Keep 1000 rows');
    });

    test('bounded Chinese negation words are not matched inside words', () {
      _expectNoConflict('别人喜欢茶', '人喜欢茶');
      _expectNoConflict('我特别喜欢茶', '我喜欢茶');
      _expectNoConflict('我不管这件事', '我管这件事');
    });

    test('both statements being negated is not a polarity difference', () {
      _expectNoConflict('我不喜欢茶', '我不讨厌茶');
      _expectNoConflict("I don't like tea", "I don't hate tea");
      _expectNoConflict('I never like tea', "I don't like tea");
    });
  });

  group('negation polarity', () {
    test('Chinese 不/不要/不用/没有/从不/别', () {
      _expectConflict('我不喜欢吃辣。', '我喜欢吃辣', MemoryConflictReason.negation);
      _expectConflict('不要用中文回答', '用中文回答', MemoryConflictReason.negation);
      _expectConflict('不用中文回答', '用中文回答', MemoryConflictReason.negation);
      _expectConflict('我没有用过这个库', '我用过这个库', MemoryConflictReason.negation);
      _expectConflict('我从不用中文回答', '我用中文回答', MemoryConflictReason.negation);
      _expectConflict('你别用中文回答', '你用中文回答', MemoryConflictReason.negation);
      _expectConflict('这个方案不行', '这个方案行', MemoryConflictReason.negation);
    });

    test('English not / do not / don\'t / never / cannot / can\'t', () {
      _expectConflict(
        "I don't like spicy food",
        'I like spicy food',
        MemoryConflictReason.negation,
      );
      _expectConflict(
        'I do not like spicy food',
        'I like spicy food',
        MemoryConflictReason.negation,
      );
      _expectConflict(
        'I never eat meat',
        'I eat meat',
        MemoryConflictReason.negation,
      );
      _expectConflict(
        'I cannot use Dart',
        'I can use Dart',
        MemoryConflictReason.negation,
      );
      _expectConflict(
        "I can't use Dart",
        'I can use Dart',
        MemoryConflictReason.negation,
      );
      _expectConflict(
        'I can not use Dart',
        'I can use Dart',
        MemoryConflictReason.negation,
      );
      _expectConflict(
        "I don't use Dart",
        'I do use Dart',
        MemoryConflictReason.negation,
      );
    });

    test('negation does not require the existing statement to be positive', () {
      _expectConflict(
        'I like spicy food',
        "I don't like spicy food",
        MemoryConflictReason.negation,
      );
      _expectConflict('我用中文回答', '我从未用中文回答', MemoryConflictReason.negation);
    });

    test('too-short residuals and different frames stay null', () {
      _expectNoConflict('不', '');
      _expectNoConflict('我不吃', '我吃很多');
      _expectNoConflict("I don't like tea", 'I like coffee');
      _expectNoConflict('I do not use Dart', 'I use Rust');
      _expectNoConflict('我不吃2个苹果', '我吃20个苹果');
    });
  });

  group('opposite predicates', () {
    test('Chinese opposite pairs with the same residual frame', () {
      _expectConflict('我喜欢茶', '我讨厌茶', MemoryConflictReason.oppositeValue);
      _expectConflict('我偏好茶', '我反感茶', MemoryConflictReason.oppositeValue);
      _expectConflict(
        '写代码时优先用本地库',
        '写代码时避免用本地库',
        MemoryConflictReason.oppositeValue,
      );
      _expectConflict('我允许使用插件', '我禁止使用插件', MemoryConflictReason.oppositeValue);
      _expectConflict('开启深色模式', '关闭深色模式', MemoryConflictReason.oppositeValue);
      _expectConflict(
        '我总是用中文回答',
        '我从不用中文回答',
        MemoryConflictReason.oppositeValue,
      );
      _expectConflict('我支持这个方案', '我反对这个方案', MemoryConflictReason.oppositeValue);
    });

    test('English opposite pairs with the same residual frame', () {
      _expectConflict(
        'I like tea',
        'I hate tea',
        MemoryConflictReason.oppositeValue,
      );
      _expectConflict(
        'I prefer tea',
        'I avoid tea',
        MemoryConflictReason.oppositeValue,
      );
      _expectConflict(
        'I allow plugins',
        'I forbid plugins',
        MemoryConflictReason.oppositeValue,
      );
      _expectConflict(
        'I enable dark mode',
        'I disable dark mode',
        MemoryConflictReason.oppositeValue,
      );
      _expectConflict(
        'I always use tabs',
        'I never use tabs',
        MemoryConflictReason.oppositeValue,
      );
      _expectConflict(
        'I turn on notifications',
        'I turn off notifications',
        MemoryConflictReason.oppositeValue,
      );
    });

    test('synonyms, negation and multiple predicates stay null', () {
      _expectNoConflict('我喜欢茶', '我喜爱茶');
      _expectNoConflict('我讨厌茶', '我反感茶');
      _expectNoConflict('我不喜欢茶', '我讨厌茶');
      _expectNoConflict('我不讨厌茶', '我喜欢茶');
      _expectNoConflict('I do not like tea', 'I hate tea');
      _expectNoConflict('我喜欢茶和喜欢咖啡', '我讨厌茶和讨厌咖啡');
      _expectNoConflict('I like tea', 'I hate coffee');
      _expectNoConflict('I like tea', 'I hate green tea');
    });
  });

  group('mutually exclusive language choice', () {
    test('Chinese language choices with the same action frame', () {
      _expectConflict(
        '默认用中文回答',
        '默认用英文回答',
        MemoryConflictReason.languageChoice,
      );
      _expectConflict(
        '默认用中文回答',
        '默认用日语回答',
        MemoryConflictReason.languageChoice,
      );
      _expectConflict(
        '默认用西班牙语回答',
        '默认用俄语回答',
        MemoryConflictReason.languageChoice,
      );
      _expectConflict('请用中文回答', '请用英文回答', MemoryConflictReason.languageChoice);
      _expectConflict('用中文', '用英文', MemoryConflictReason.languageChoice);
      _expectConflict('中文回答', '英文回答', MemoryConflictReason.languageChoice);
    });

    test('English language choices with the same action frame', () {
      _expectConflict(
        'Reply in Chinese',
        'Reply in English',
        MemoryConflictReason.languageChoice,
      );
      _expectConflict(
        'Use Chinese by default',
        'Use English by default',
        MemoryConflictReason.languageChoice,
      );
      _expectConflict(
        'I prefer Chinese',
        'I prefer English',
        MemoryConflictReason.languageChoice,
      );
      _expectConflict(
        'Default to Japanese',
        'Default to Korean',
        MemoryConflictReason.languageChoice,
      );
      _expectConflict(
        'Answer in Spanish',
        'Answer in Russian',
        MemoryConflictReason.languageChoice,
      );
    });

    test(
      'speaking or describing languages without a choice cue stays null',
      () {
        _expectNoConflict('我会说中文', '我会说英文');
        _expectNoConflict('中文很好', '英文很好');
        _expectNoConflict('中文有用', '英文有用');
        _expectNoConflict('I speak Chinese', 'I speak English');
        _expectNoConflict('Chinese is easy', 'English is easy');
        _expectNoConflict('中文', '英文');
        _expectNoConflict('I like Chinese food', 'I like English food');
      },
    );

    test('negated, qualifying and multi-language frames stay null', () {
      _expectNoConflict('默认不用中文回答', '默认不用英文回答');
      _expectNoConflict('默认用中文回答', '默认用中文回答，除非我要求英文');
      _expectNoConflict('默认用中文回答', '默认用英文回答，除非我要求中文');
      _expectNoConflict(
        'I use Chinese on my laptop',
        'I use English on my phone',
      );
      _expectNoConflict('这次用中文回答', '这次用英文回答');
      _expectNoConflict('我使用简体中文', '我使用繁体中文');
    });
  });
}
