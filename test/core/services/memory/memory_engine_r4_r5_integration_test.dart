import 'dart:io';

import 'package:Kelivo/core/database/app_database.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

import 'memory_engine_r4_r5_scenarios.dart';

void main() {
  test('R4 claim protocol, thresholds and rebuild rules', verifyR4PureRules);

  test('R5 relevance, continuity and budget rules', verifyR5PureRules);

  test('RC2 pure rules', verifyRc2PureRules);

  test('R4 cognition over a reopened database', () async {
    final directory = await Directory.systemTemp.createTemp(
      'kelivo-memory-r4-',
    );
    addTearDown(() => directory.delete(recursive: true));
    final file = File('${directory.path}/r4.sqlite');
    await memoryEngineR4Scenarios(
      () async => AppDatabase(
        NativeDatabase(file, setup: AppDatabase.installSearchFunctions),
      ),
    );
  });

  test(
    'R5 continuity, cache expiry and bounded reads over a reopened database',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'kelivo-memory-r5-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final file = File('${directory.path}/r5.sqlite');
      await memoryEngineR5Scenarios(
        () async => AppDatabase(
          NativeDatabase(file, setup: AppDatabase.installSearchFunctions),
        ),
      );
    },
  );

  test(
    'RC2 reliability, cognition, recall and core context over a reopened database',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'kelivo-memory-rc2-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final file = File('${directory.path}/rc2.sqlite');
      await memoryEngineRc2Scenarios(
        () async => AppDatabase(
          NativeDatabase(file, setup: AppDatabase.installSearchFunctions),
        ),
      );
    },
  );
}
