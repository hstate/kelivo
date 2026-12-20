import 'package:flutter_test/flutter_test.dart';

import 'package:Kelivo/core/services/memory/memory_claim_prompt.dart';
import 'package:Kelivo/core/services/memory/memory_claim_response.dart';
import 'package:Kelivo/core/services/memory/memory_legacy_prompt_registry.dart';
import 'package:Kelivo/core/services/memory/memory_prompts.dart';
import 'package:Kelivo/core/services/memory/memory_writer_response.dart';
import 'package:Kelivo/core/services/memory/memory_writer_window.dart';
import 'package:Kelivo/core/services/memory/memory_writer_worker.dart';

void main() {
  group('template origin', () {
    test('absent and untouched defaults are not custom', () {
      expect(
        MemoryLegacyPromptRegistry.originOf(
          MemoryLegacyPromptRegistry.legacyRulesZhKey,
          null,
        ),
        MemoryPromptTemplateOrigin.absent,
      );
      expect(
        MemoryLegacyPromptRegistry.isCustom(
          MemoryLegacyPromptRegistry.legacyRulesZhKey,
          null,
        ),
        isFalse,
      );
      for (final entry in MemoryLegacyPromptRegistry.builtInDefaults.entries) {
        final resolution = MemoryLegacyPromptRegistry.resolve(
          entry.key,
          entry.value,
        );
        expect(
          resolution.origin,
          MemoryPromptTemplateOrigin.builtIn,
          reason: entry.key,
        );
        expect(resolution.isCustom, isFalse);
        expect(resolution.mustNotBeRewritten, isFalse);
        expect(resolution.text, entry.value);
      }
    });

    test('one changed character makes the template custom (T17)', () {
      final builtIn = MemoryPrompts.legacyRulesZh;
      // Exactly one character differs from this build's default.
      final edited = builtIn.replaceRange(
        builtIn.length - 1,
        builtIn.length,
        '!',
      );
      expect(edited, isNot(builtIn));
      final resolution = MemoryLegacyPromptRegistry.resolve(
        MemoryLegacyPromptRegistry.legacyRulesZhKey,
        edited,
      );
      expect(resolution.origin, MemoryPromptTemplateOrigin.custom);
      expect(resolution.isCustom, isTrue);
      expect(resolution.mustNotBeRewritten, isTrue);
      expect(resolution.isolatedFromEngineV2, isTrue);
      // The user's text is returned verbatim: switching engines may not
      // replace it with this build's default.
      expect(resolution.text, edited);
      expect(resolution.text, isNot(resolution.builtInText));
      expect(
        MemoryLegacyPromptRegistry.customOverride(
          MemoryLegacyPromptRegistry.legacyRulesZhKey,
          edited,
        ),
        edited,
      );
      expect(
        MemoryLegacyPromptRegistry.customOverride(
          MemoryLegacyPromptRegistry.legacyRulesZhKey,
          builtIn,
        ),
        isNull,
      );
    });

    test('whitespace-only edits and empty stored values are classified', () {
      final builtIn = MemoryPrompts.legacyRulesZh;
      final spaced = '$builtIn\n';
      final resolution = MemoryLegacyPromptRegistry.resolve(
        MemoryLegacyPromptRegistry.legacyRulesZhKey,
        spaced,
      );
      expect(resolution.origin, MemoryPromptTemplateOrigin.custom);
      expect(resolution.text, spaced);
      expect(
        MemoryLegacyPromptRegistry.resolve(
          MemoryLegacyPromptRegistry.legacyRulesZhKey,
          '',
        ).origin,
        MemoryPromptTemplateOrigin.absent,
      );
    });

    test('a template matching no current default stays custom', () {
      // A default shipped by an older build cannot be proven to be a default,
      // so it is preserved as custom rather than silently upgraded.
      const olderDefault = '## Memory Tool\nOld release wording.';
      final resolution = MemoryLegacyPromptRegistry.resolve(
        MemoryLegacyPromptRegistry.legacyRulesEnKey,
        olderDefault,
      );
      expect(resolution.origin, MemoryPromptTemplateOrigin.custom);
      expect(resolution.mustNotBeRewritten, isTrue);
      expect(resolution.text, olderDefault);
    });

    test('an unknown template key is treated as custom and preserved', () {
      final resolution = MemoryLegacyPromptRegistry.resolve(
        'memory_future_prompt_v9',
        'user text',
      );
      expect(resolution.origin, MemoryPromptTemplateOrigin.custom);
      expect(resolution.text, 'user text');
      expect(resolution.builtInText, isEmpty);
    });
  });

  group('isolation from the v2 engine', () {
    test('v2 prompt contracts are built in code, never from a template', () {
      final templateKeys = MemoryLegacyPromptRegistry.builtInDefaults.keys
          .toSet();
      for (final engineKey in MemoryLegacyPromptRegistry.engineV2PromptKeys) {
        expect(templateKeys, isNot(contains(engineKey)));
      }
    });

    test('a custom legacy template never reaches the v2 prompts', () {
      const marker = 'ZZ-custom-legacy-template-marker-ZZ';
      final resolution = MemoryLegacyPromptRegistry.resolve(
        MemoryLegacyPromptRegistry.legacyRulesZhKey,
        '${MemoryPrompts.legacyRulesZh}\n$marker',
      );
      expect(resolution.isCustom, isTrue);
      expect(resolution.text, contains(marker));

      final writerPrompt = buildWriterV1Prompt(const <MemoryWriterSource>[]);
      expect(writerPrompt, isNot(contains(marker)));
      final claimPrompt = buildMemoryClaimPrompt(
        facts: const [
          MemoryClaimPromptFact(
            alias: 'f1',
            kind: 'fact',
            text: 'User writes Dart on iOS.',
            roots: 3,
          ),
        ],
        existingClaims: const <MemoryClaimPromptClaim>[],
        focusRefs: const {'f1'},
      );
      expect(claimPrompt, isNot(contains(marker)));
    });
  });

  group('old protocol responses are not parsed by the v2 engines', () {
    bool permits(String text) => true;
    const aliases = {'u1'};

    test('writer v1 rejects legacy shapes', () {
      const legacyShapes = [
        // Legacy Smart Add / extraction JSON.
        '{"memories":[{"content":"User likes tea","type":"preference"}]}',
        // Legacy tool call envelope (create_memory / edit_memory).
        '{"name":"create_memory","arguments":{"content":"User likes tea"}}',
        // Legacy migration output.
        '{"results":[{"id":1,"content":"User likes tea"}]}',
        // Legacy injected block echoed back verbatim.
        '<memories><record><id>m1</id><content>User likes tea</content>'
            '</record></memories>',
        // Right shape, wrong version.
        '{"v":2,"items":[],"activity":null}',
        '{"v":1,"memories":[]}',
      ];
      for (final raw in legacyShapes) {
        final parsed = parseMemoryWriterResponse(
          raw,
          allowedUserAliases: aliases,
          summaryEnabled: false,
          permitsText: permits,
        );
        expect(parsed.status, MemoryWriterResponseStatus.invalid, reason: raw);
        expect(parsed.items, isEmpty);
        expect(parsed.activity, isNull);
      }
    });

    test('claim v1 rejects legacy shapes', () {
      const legacyShapes = [
        '[{"statement":"User likes tea","type":"preference"}]',
        '{"memories":[{"statement":"User likes tea"}]}',
        '{"claims":[{"type":"preference","statement":"User likes tea",'
            '"when":"","exceptions":[],"refs":["f1"],"score":0.9}]}',
        '{"claims":[{"type":"identity","statement":"User likes tea",'
            '"when":"","exceptions":[],"refs":["f1"]}]}',
      ];
      for (final raw in legacyShapes) {
        final parsed = parseMemoryClaimResponse(
          raw,
          allowedFactAliases: const {'f1'},
          permitsText: permits,
        );
        expect(parsed.status, MemoryClaimResponseStatus.invalid, reason: raw);
        expect(parsed.claims, isEmpty);
      }
    });
  });
}
