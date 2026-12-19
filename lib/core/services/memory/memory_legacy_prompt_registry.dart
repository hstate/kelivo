import 'memory_prompts.dart';

/// Where one stored memory prompt template came from (§12.3).
enum MemoryPromptTemplateOrigin {
  /// Nothing stored: the built-in default applies.
  absent,

  /// Byte-identical to the built-in default shipped by this build.
  builtIn,

  /// Anything else — a user edit, or an older built-in whose version this
  /// build cannot prove. Treated as custom and preserved as-is.
  custom,
}

/// One resolved template with the two facts callers must respect.
final class MemoryPromptTemplateResolution {
  const MemoryPromptTemplateResolution({
    required this.key,
    required this.origin,
    required this.text,
    required this.builtInText,
  });

  final String key;
  final MemoryPromptTemplateOrigin origin;

  /// Text to use for the old execution path. A custom template is returned
  /// verbatim; the built-in is never written over it.
  final String text;

  /// Current built-in default for this key.
  final String builtInText;

  bool get isCustom => origin == MemoryPromptTemplateOrigin.custom;

  /// Legacy templates are read only by the old execution path. The v2 writer
  /// and claim prompts are built in code, so a custom template never reaches
  /// the new engine (see [MemoryLegacyPromptRegistry.engineV2PromptKeys]).
  bool get isolatedFromEngineV2 => true;

  /// The stored custom text differs from this build's default, so silently
  /// upgrading (or "migrating") it would change what the user wrote.
  bool get mustNotBeRewritten => isCustom;
}

/// Built-in defaults and origin rules for the user-editable memory prompt
/// templates.
///
/// §12.3: old custom templates are never rewritten automatically, old
/// responses are never parsed with the new protocol, and a template this build
/// cannot prove is a built-in default counts as custom and stays isolated from
/// the v2 engine.
abstract final class MemoryLegacyPromptRegistry {
  MemoryLegacyPromptRegistry._();

  static const legacyRulesZhKey = 'memory_legacy_prompt_zh_v1';
  static const legacyRulesEnKey = 'memory_legacy_prompt_en_v1';
  static const rulesZhKey = 'memory_rules_prompt_zh_v1';
  static const rulesEnKey = 'memory_rules_prompt_en_v1';
  static const gateZhKey = 'memory_gate_prompt_zh_v1';
  static const gateEnKey = 'memory_gate_prompt_en_v1';
  static const extractZhKey = 'memory_extract_prompt_zh_v1';
  static const extractEnKey = 'memory_extract_prompt_en_v1';
  static const smartAddZhKey = 'memory_smart_add_prompt_zh_v1';
  static const smartAddEnKey = 'memory_smart_add_prompt_en_v1';
  static const smartAddBatchZhKey = 'memory_smart_add_batch_prompt_zh_v1';
  static const smartAddBatchEnKey = 'memory_smart_add_batch_prompt_en_v1';
  static const profileDistillZhKey = 'memory_profile_distill_prompt_zh_v1';
  static const profileDistillEnKey = 'memory_profile_distill_prompt_en_v1';
  static const migrateZhKey = 'memory_migrate_prompt_zh_v1';
  static const migrateEnKey = 'memory_migrate_prompt_en_v1';

  /// Built-in defaults of this build, keyed by their settings key.
  static Map<String, String> get builtInDefaults => <String, String>{
    legacyRulesZhKey: MemoryPrompts.legacyRulesZh,
    legacyRulesEnKey: MemoryPrompts.legacyRulesEn,
    rulesZhKey: MemoryPrompts.rulesZh,
    rulesEnKey: MemoryPrompts.rulesEn,
    gateZhKey: MemoryPrompts.gateZh,
    gateEnKey: MemoryPrompts.gateEn,
    extractZhKey: MemoryPrompts.extractZh,
    extractEnKey: MemoryPrompts.extractEn,
    smartAddZhKey: MemoryPrompts.smartAddZh,
    smartAddEnKey: MemoryPrompts.smartAddEn,
    smartAddBatchZhKey: MemoryPrompts.smartAddBatchZh,
    smartAddBatchEnKey: MemoryPrompts.smartAddBatchEn,
    profileDistillZhKey: MemoryPrompts.profileDistillZh,
    profileDistillEnKey: MemoryPrompts.profileDistillEn,
    migrateZhKey: MemoryPrompts.migrateZh,
    migrateEnKey: MemoryPrompts.migrateEn,
  };

  /// v2 prompt contracts that are assembled in code and accept no stored
  /// template. Listed so a test can assert the two sets never intersect.
  static const engineV2PromptKeys = <String>[
    'memory.writer.v1.prompt',
    'memory.claim.v1.prompt',
  ];

  static MemoryPromptTemplateOrigin originOf(String key, String? stored) {
    if (stored == null || stored.isEmpty) {
      return MemoryPromptTemplateOrigin.absent;
    }
    final builtIn = builtInDefaults[key];
    if (builtIn == null) return MemoryPromptTemplateOrigin.custom;
    // Byte-identical only: whitespace-only edits are user custom text too.
    return stored == builtIn
        ? MemoryPromptTemplateOrigin.builtIn
        : MemoryPromptTemplateOrigin.custom;
  }

  static bool isCustom(String key, String? stored) =>
      originOf(key, stored) == MemoryPromptTemplateOrigin.custom;

  /// Returns the exact custom text for the legacy executor, or null when the
  /// stored value is absent/byte-equivalent to this build's built-in default.
  /// The old executor writes this decision into its task snapshot so a
  /// template edit made while a window is in flight cannot mix versions.
  static String? customOverride(String key, String? stored) {
    final resolution = resolve(key, stored);
    return resolution.isCustom ? resolution.text : null;
  }

  static MemoryPromptTemplateResolution resolve(String key, String? stored) {
    final builtIn = builtInDefaults[key] ?? '';
    final origin = originOf(key, stored);
    return MemoryPromptTemplateResolution(
      key: key,
      origin: origin,
      // Custom text is preserved exactly; absent/built-in resolves to this
      // build's default without touching storage.
      text: origin == MemoryPromptTemplateOrigin.custom ? stored! : builtIn,
      builtInText: builtIn,
    );
  }
}
