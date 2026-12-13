import 'dart:async';

import 'package:Kelivo/core/services/memory/memory_model_scheduler.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'notifying with no waiting calls does not starve the event loop',
    () async {
      final scheduler = MemoryModelScheduler();
      scheduler.notifyStateChanged();
      // A microtask spin would starve this timer and hang the test forever.
      await Future<void>.delayed(Duration.zero);
      final result = await scheduler.run<int>(
        manual: false,
        isValid: () => true,
        canStart: () async => true,
        action: () async => 1,
      );
      expect(result, 1);
    },
  );

  test(
    'Writer, conflict, consolidation and rebuild share one permit',
    () async {
      final scheduler = MemoryModelScheduler();
      final firstStarted = Completer<void>();
      final release = Completer<void>();
      var active = 0;
      var peak = 0;
      final order = <String>[];
      Future<String> submit(String kind) => scheduler.run(
        manual: false,
        isValid: () => true,
        canStart: () async => true,
        action: () async {
          active++;
          if (active > peak) peak = active;
          order.add(kind);
          if (kind == 'writer') {
            firstStarted.complete();
            await release.future;
          }
          active--;
          return kind;
        },
      );
      final writer = submit('writer');
      await firstStarted.future;
      final others = [
        submit('conflict'),
        submit('consolidation'),
        submit('rebuild'),
      ];
      await Future<void>.delayed(Duration.zero);
      expect(order, ['writer']);
      release.complete();
      await Future.wait([writer, ...others]);
      expect(peak, 1);
      expect(order, ['writer', 'conflict', 'consolidation', 'rebuild']);
    },
  );

  test(
    'registered manual work wins the next permit without preempting a call',
    () async {
      final scheduler = MemoryModelScheduler();
      final started = Completer<void>();
      final release = Completer<void>();
      final order = <String>[];
      final first = scheduler.run(
        manual: false,
        isValid: () => true,
        canStart: () async => true,
        action: () async {
          order.add('in-flight');
          started.complete();
          await release.future;
        },
      );
      await started.future;
      Future<void> add(String label, bool manual) => scheduler.run(
        manual: manual,
        isValid: () => true,
        canStart: () async => true,
        action: () async {
          order.add(label);
        },
      );
      final auto = add('auto', false);
      final manual = add('manual', true);
      release.complete();
      await Future.wait([first, auto, manual]);
      expect(order, ['in-flight', 'manual', 'auto']);
    },
  );

  test('chat and lifecycle gate calls until explicitly woken', () async {
    final scheduler = MemoryModelScheduler();
    var foreground = false;
    var chatBusy = true;
    var called = false;
    final work = scheduler.run(
      manual: true,
      isValid: () => true,
      canStart: () async => foreground && !chatBusy,
      action: () async {
        called = true;
      },
    );
    await Future<void>.delayed(Duration.zero);
    expect(called, isFalse);
    foreground = true;
    scheduler.notifyStateChanged();
    await Future<void>.delayed(Duration.zero);
    expect(called, isFalse);
    chatBusy = false;
    scheduler.notifyStateChanged();
    await work;
    expect(called, isTrue);
  });

  test('revocation while waiting never invokes the model', () async {
    final scheduler = MemoryModelScheduler();
    var allowed = true;
    var called = false;
    final work = scheduler.run(
      manual: false,
      isValid: () => allowed,
      canStart: () async => false,
      action: () async {
        called = true;
      },
    );
    final rejected = expectLater(work, throwsA(isA<MemoryModelCallRevoked>()));
    await Future<void>.delayed(Duration.zero);
    allowed = false;
    scheduler.notifyStateChanged();
    await rejected;
    expect(called, isFalse);
  });

  test('a failed call releases the permit for the next job', () async {
    final scheduler = MemoryModelScheduler();
    final failure = scheduler.run<void>(
      manual: false,
      isValid: () => true,
      canStart: () async => true,
      action: () async {
        throw StateError('synthetic failure');
      },
    );
    final rejected = expectLater(failure, throwsStateError);
    var nextCalled = false;
    final next = scheduler.run<void>(
      manual: false,
      isValid: () => true,
      canStart: () async => true,
      action: () async {
        nextCalled = true;
      },
    );
    await rejected;
    await next;
    expect(nextCalled, isTrue);
  });
}
