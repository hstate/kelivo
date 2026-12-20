import 'dart:io';

import 'package:Kelivo/core/database/app_database.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

import 'memory_engine_policy_test.dart';
import 'memory_engine_r3_scenarios.dart';

void main() {
  test('R3 access policy matrix', runPolicyChecks);

  test(
    'R3 controls, tools and source invalidation over a reopened database',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'kelivo-memory-r3-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final file = File('${directory.path}/r3.sqlite');
      await memoryEngineR3Scenarios(
        () async => AppDatabase(
          NativeDatabase(file, setup: AppDatabase.installSearchFunctions),
        ),
      );
    },
  );
}
