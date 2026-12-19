import 'package:Kelivo/core/services/memory/memory_block_builder.dart';
import 'package:Kelivo/core/services/memory/memory_prompts.dart';
import 'package:Kelivo/features/home/services/manual_memory_frozen_input.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final prefix = MemoryBlockBuilder.buildFullSnapshotPrefix(
    '<user_profile/>\n',
    '<user_memory type="identity"/>\n'
        '<user_memory type="workflow"/>\n'
        '<user_memory type="voice"/>\n'
        '<user_memory type="instruction">\n'
        '- synthetic-revoked\n'
        '</user_memory>\n',
    MemoryPromptLang.en,
  );

  test('removes only a verified app snapshot and preserves user text', () {
    const text = '<user_memory type="instruction">user text</user_memory>';
    expect(
      cleanManualMemoryFrozenInput(
        payload: '$prefix$text',
        carriesMemorySnapshot: true,
        originalUserText: text,
      ),
      text,
    );
  });

  test('does not parse or strip unmarked user text', () {
    final userText = '${prefix}ordinary text';
    expect(
      cleanManualMemoryFrozenInput(
        payload: userText,
        carriesMemorySnapshot: false,
        originalUserText: userText,
      ),
      userText,
    );
  });

  test('rejects unknown or truncated app snapshots rather than replaying', () {
    for (final input in [
      'unknown synthetic-revoked',
      prefix.substring(0, 12),
    ]) {
      expect(
        () => cleanManualMemoryFrozenInput(
          payload: input,
          carriesMemorySnapshot: true,
          originalUserText: 'user text',
        ),
        throwsA(isA<UnverifiableMemorySnapshot>()),
      );
    }
  });

  test(
    'rejects mismatched original text and an unmarked divergent payload',
    () {
      expect(
        () => cleanManualMemoryFrozenInput(
          payload: '${prefix}altered',
          carriesMemorySnapshot: true,
          originalUserText: 'original',
        ),
        throwsA(isA<UnverifiableMemorySnapshot>()),
      );
      expect(
        () => cleanManualMemoryFrozenInput(
          payload: 'possibly stale',
          carriesMemorySnapshot: false,
          originalUserText: 'original',
        ),
        throwsA(isA<UnverifiableMemorySnapshot>()),
      );
    },
  );
}
