import 'package:flutter_test/flutter_test.dart';

import 'package:Kelivo/core/providers/settings_provider.dart';
import 'package:Kelivo/core/services/memory/memory_legacy_guard.dart';

import '../../support/business_test_harness.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  tearDown(MemoryLegacyGuard.reset);

  Future<({SettingsProvider settings, BusinessTestHarness harness})>
  create() async {
    final harness = await createBusinessTestHarness();
    final settings = SettingsProvider(harness.preferences);
    await settings.loaded;
    return (settings: settings, harness: harness);
  }

  final blocked = MemoryLegacyGuard.evaluate(const [
    'memory.engine.v1.exclude.YXNzaXN0YW50.dXNlcg',
  ]);

  test(
    'a blocked guard keeps the old executor off even if stored on',
    () async {
      final (:settings, :harness) = await create();
      await settings.setLegacyMemoryMode(true);
      expect(settings.legacyMemoryMode, isTrue);
      expect(settings.legacyMemoryModeSuppressedByGuard, isFalse);

      settings.bindMemoryLegacyGuard();
      MemoryLegacyGuard.install(blocked);

      expect(settings.memoryLegacyGuardBlocked, isTrue);
      // T20: legacy memory may not inject or write; the reply is a no-memory
      // chat. The stored preference is untouched, so nothing is lost.
      expect(settings.legacyMemoryMode, isFalse);
      expect(settings.legacyMemoryModeSuppressedByGuard, isTrue);
      expect(settings.memoryInjectionAllowedByGuard, isFalse);
      expect(harness.preferences.getBool('memory_legacy_mode_v1'), isTrue);

      // Once the blocking data is gone the stored choice works again.
      MemoryLegacyGuard.install(MemoryLegacyGuard.evaluate(const []));
      expect(settings.legacyMemoryMode, isTrue);
      expect(settings.legacyMemoryModeSuppressedByGuard, isFalse);
      expect(settings.memoryInjectionAllowedByGuard, isTrue);
    },
  );

  test('the legacy switch refuses to turn on while blocked', () async {
    final (:settings, :harness) = await create();
    settings.bindMemoryLegacyGuard();
    MemoryLegacyGuard.install(blocked);

    await settings.setLegacyMemoryMode(true);

    expect(settings.legacyMemoryMode, isFalse);
    expect(settings.legacyMemoryModeSuppressedByGuard, isFalse);
    // The blocked switch never persists an enabled legacy preference.
    expect(harness.preferences.getBool('memory_legacy_mode_v1'), isNull);
  });

  test('a fresh install without v2 semantics keeps every behaviour', () async {
    final (:settings, :harness) = await create();
    settings.bindMemoryLegacyGuard();
    MemoryLegacyGuard.install(MemoryLegacyGuard.evaluate(const []));

    expect(settings.memoryLegacyGuardBlocked, isFalse);
    await settings.setLegacyMemoryMode(true);
    expect(settings.legacyMemoryMode, isTrue);
    expect(harness.preferences.getBool('memory_legacy_mode_v1'), isTrue);
  });
}
