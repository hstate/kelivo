import 'dart:io';

import 'package:Kelivo/core/database/app_database.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

import 'memory_writer_r2_scenarios.dart';

void main() {
  test(
    'durable Writer stages from committed rows to a reopened fake request',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'kelivo-writer-r2-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final file = File('${directory.path}/r2.sqlite');
      await writerStoreScenarios(
        () async => AppDatabase(
          NativeDatabase(file, setup: AppDatabase.installSearchFunctions),
        ),
      );
    },
  );

  test(
    'Writer permit serializes different calls and releases on error',
    writerPermitScenario,
  );
}
