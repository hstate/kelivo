import 'dart:async';

/// A process-wide permit for memory model calls, not for whole jobs. A Writer
/// may await consolidation without recursively holding a job-wide lock.
class MemoryModelScheduler {
  static final shared = MemoryModelScheduler();

  final List<_ScheduledCall> _waiting = [];
  bool _pumping = false;
  bool _wakeRequested = false;

  Future<T> run<T>({
    required bool manual,
    required bool Function() isValid,
    required Future<bool> Function() canStart,
    required Future<T> Function() action,
  }) {
    final call = _ModelCall<T>(manual, isValid, canStart, action);
    _waiting.add(call);
    notifyStateChanged();
    return call.completer.future;
  }

  /// Chat completion, foreground restoration, access revocation and disposal
  /// wake waiting calls. There is no timer or background service here.
  void notifyStateChanged() {
    _wakeRequested = true;
    // Only a waiting call needs the pump. Waking with an empty queue used to
    // leave _wakeRequested set, so the finally block below re-armed itself
    // forever, starving the event loop and freezing the app right after launch.
    if (!_pumping && _waiting.isNotEmpty) scheduleMicrotask(_pump);
  }

  Future<void> _pump() async {
    if (_pumping) return;
    _pumping = true;
    try {
      while (_waiting.isNotEmpty) {
        _wakeRequested = false;
        final ordered = [
          ..._waiting.where((call) => call.manual),
          ..._waiting.where((call) => !call.manual),
        ];
        _ScheduledCall? selected;
        for (final call in ordered) {
          try {
            if (!call.isValid()) {
              _waiting.remove(call);
              call.fail(const MemoryModelCallRevoked(), StackTrace.current);
              continue;
            }
            if (await call.canStart()) {
              if (!call.isValid()) {
                _waiting.remove(call);
                call.fail(const MemoryModelCallRevoked(), StackTrace.current);
                continue;
              }
              selected = call;
              break;
            }
          } catch (error, stack) {
            _waiting.remove(call);
            call.fail(error, stack);
          }
        }
        if (selected == null) break;
        _waiting.remove(selected);
        await selected.execute();
      }
    } finally {
      _pumping = false;
      final again = _wakeRequested && _waiting.isNotEmpty;
      _wakeRequested = false;
      if (again) notifyStateChanged();
    }
  }
}

class MemoryModelCallRevoked implements Exception {
  const MemoryModelCallRevoked();
}

abstract class _ScheduledCall {
  _ScheduledCall(this.manual, this.isValid, this.canStart);
  final bool manual;
  final bool Function() isValid;
  final Future<bool> Function() canStart;
  Future<void> execute();
  void fail(Object error, StackTrace stack);
}

class _ModelCall<T> extends _ScheduledCall {
  _ModelCall(super.manual, super.isValid, super.canStart, this.action);
  final Future<T> Function() action;
  final completer = Completer<T>();

  @override
  Future<void> execute() async {
    try {
      completer.complete(await action());
    } catch (error, stack) {
      fail(error, stack);
    }
  }

  @override
  void fail(Object error, StackTrace stack) =>
      completer.completeError(error, stack);
}
