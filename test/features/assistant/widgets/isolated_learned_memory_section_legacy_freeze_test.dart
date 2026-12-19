import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import 'package:Kelivo/core/services/memory/legacy_memory_progress.dart';
import 'package:Kelivo/core/services/memory/memory_engine.dart';
import 'package:Kelivo/core/services/memory/memory_engine_models.dart';
import 'package:Kelivo/core/services/memory/memory_pipeline.dart';
import 'package:Kelivo/features/assistant/widgets/isolated_learned_memory_section.dart';
import 'package:Kelivo/l10n/app_localizations.dart';
import 'package:Kelivo/shared/widgets/snackbar.dart';

const _assistantId = 'assistant-legacy-freeze';
const _otherAssistantId = 'assistant-legacy-freeze-other';

const _bannerKey = ValueKey('memory-insights-legacy-freeze');
const _actionKey = ValueKey('memory-insights-legacy-freeze-action');
const _confirmKey = ValueKey('memory-insights-legacy-freeze-confirm');

MemoryWriterProgress _progress({bool frozen = true}) => MemoryWriterProgress(
  activity: MemoryWriterActivity.idle,
  queued: 0,
  running: 0,
  blocked: 0,
  legacyFrozen: frozen,
  legacyFreezeReason: frozen ? 'legacy_progress' : '',
);

const _frozenGate = LegacyMemoryGate.frozen(reasonCode: 'legacy_progress');

/// Minimal memory pipeline port for the notice: only the durable writer
/// progress, the read-only legacy gate and the explicit future-only
/// confirmation are needed, and [MemoryEngine] stays unimplemented because the
/// notice must never require an engine to report a durable freeze.
class _FakePipeline implements MemoryPipelineService {
  bool isolated = true;
  Object? progressError;
  Future<MemoryWriterProgress> Function(String assistantId)? onProgress;
  Future<LegacyMemoryGate> Function(String assistantId)? onGate;
  Future<bool> Function(String assistantId)? onConfirm;
  int progressReads = 0;
  int gateReads = 0;
  final List<String> confirmCalls = <String>[];

  @override
  bool get usesIsolatedWriter => isolated;

  @override
  MemoryEngine? get memoryEngine => null;

  @override
  Future<MemoryWriterProgress> isolatedWriterProgress({
    required String assistantId,
  }) {
    progressReads++;
    final error = progressError;
    if (error != null) return Future<MemoryWriterProgress>.error(error);
    return onProgress?.call(assistantId) ??
        Future<MemoryWriterProgress>.value(_progress());
  }

  @override
  Future<LegacyMemoryGate> isolatedLegacyMemoryGate({
    required String assistantId,
  }) {
    gateReads++;
    return onGate?.call(assistantId) ??
        Future<LegacyMemoryGate>.value(_frozenGate);
  }

  @override
  Future<bool> confirmIsolatedLegacyFutureOnly({required String assistantId}) {
    confirmCalls.add(assistantId);
    return onConfirm?.call(assistantId) ?? Future<bool>.value(false);
  }

  @override
  Future<ClaimRebuildProgress> isolatedClaimRebuildProgress({
    required String assistantId,
  }) => Future<ClaimRebuildProgress>.value(ClaimRebuildProgress.empty);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Widget _app({required Widget child, _FakePipeline? pipeline}) {
  final body = Scaffold(body: SingleChildScrollView(child: child));
  return MaterialApp(
    locale: const Locale('en'),
    localizationsDelegates: AppLocalizations.localizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
    home: pipeline == null
        ? body
        : Provider<MemoryPipelineService>.value(value: pipeline, child: body),
  );
}

Widget _section({String assistantId = _assistantId}) =>
    IsolatedLearnedMemorySection(
      assistantId: assistantId,
      memoryModelId: null,
      memoryEnabled: false,
      autoLearningEnabled: false,
      historyEnabled: false,
    );

Widget _notice({
  String assistantId = _assistantId,
  int reloadToken = 0,
  VoidCallback? onChanged,
}) => IsolatedLegacyFreezeNotice(
  assistantId: assistantId,
  reloadToken: reloadToken,
  onChanged: onChanged,
);

/// The notice starts its durable read from a post-frame callback and resolves
/// it in a microtask, so settle twice before asserting on it.
Future<void> _settle(WidgetTester tester) async {
  await tester.pump();
  await tester.pumpAndSettle();
  await tester.pumpAndSettle();
}

Future<void> _drainToasts(WidgetTester tester) async {
  // Finish the toast exit animation while this test still owns the navigator,
  // so no real-time dismiss timer outlives the widget tree.
  AppSnackBarManager().dismissAll();
  await tester.pumpAndSettle();
  await tester.pump(const Duration(seconds: 4));
  await tester.pumpAndSettle();
}

String _toastMessage() =>
    AppSnackBarManager().activeToasts.last.notification.message;

void main() {
  final l10n = lookupAppLocalizations(const Locale('en'));

  testWidgets('section shows the freeze notice while the writer is frozen', (
    tester,
  ) async {
    final pipeline = _FakePipeline();
    await tester.pumpWidget(_app(child: _section(), pipeline: pipeline));
    await _settle(tester);

    expect(find.byKey(_bannerKey), findsOneWidget);
    expect(find.text(l10n.memoryInsightsLegacyFreezeTitle), findsOneWidget);
    expect(find.text(l10n.memoryInsightsLegacyFreezeBody), findsOneWidget);
    expect(find.text(l10n.memoryInsightsLegacyFreezeAction), findsOneWidget);
    // The freeze is read from the writer, never confirmed automatically.
    expect(pipeline.progressReads, greaterThanOrEqualTo(1));
    expect(pipeline.confirmCalls, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('section hides the notice when progress is not frozen', (
    tester,
  ) async {
    final pipeline = _FakePipeline();
    pipeline.onProgress = (_) async => _progress(frozen: false);
    pipeline.onGate = (_) async => const LegacyMemoryGate.clear();
    await tester.pumpWidget(_app(child: _section(), pipeline: pipeline));
    await _settle(tester);

    expect(find.byKey(_bannerKey), findsNothing);
    expect(pipeline.progressReads, greaterThanOrEqualTo(1));
    expect(pipeline.confirmCalls, isEmpty);
  });

  testWidgets('section hides the notice when the gate is already future-only', (
    tester,
  ) async {
    final pipeline = _FakePipeline()
      ..onGate = (_) async =>
          const LegacyMemoryGate.futureOnly(boundaryRowId: 12);
    await tester.pumpWidget(_app(child: _section(), pipeline: pipeline));
    await _settle(tester);

    expect(find.byKey(_bannerKey), findsNothing);
    expect(pipeline.gateReads, greaterThanOrEqualTo(1));
  });

  testWidgets('section hides the notice when the isolated writer is inactive', (
    tester,
  ) async {
    final pipeline = _FakePipeline()..isolated = false;
    await tester.pumpWidget(_app(child: _section(), pipeline: pipeline));
    await _settle(tester);

    expect(find.byKey(_bannerKey), findsNothing);
    expect(pipeline.progressReads, 0);
    expect(pipeline.confirmCalls, isEmpty);
  });

  testWidgets('notice stays hidden without a pipeline provider', (
    tester,
  ) async {
    await tester.pumpWidget(_app(child: _notice()));
    await _settle(tester);

    expect(find.byKey(_bannerKey), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('notice stays hidden for a missing assistant id', (tester) async {
    final pipeline = _FakePipeline();
    await tester.pumpWidget(
      _app(
        child: _notice(assistantId: '  '),
        pipeline: pipeline,
      ),
    );
    await _settle(tester);

    expect(find.byKey(_bannerKey), findsNothing);
    expect(pipeline.progressReads, 0);
    expect(pipeline.confirmCalls, isEmpty);
  });

  testWidgets('notice fails closed when the writer progress read fails', (
    tester,
  ) async {
    final pipeline = _FakePipeline()..progressError = StateError('read failed');
    await tester.pumpWidget(_app(child: _notice(), pipeline: pipeline));
    await _settle(tester);

    expect(find.byKey(_bannerKey), findsNothing);
    expect(pipeline.confirmCalls, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('future-only start is only recorded after the dialog confirms', (
    tester,
  ) async {
    var frozen = true;
    final pipeline = _FakePipeline();
    pipeline.onProgress = (_) async => _progress(frozen: frozen);
    pipeline.onGate = (_) async => frozen
        ? _frozenGate
        : const LegacyMemoryGate.futureOnly(boundaryRowId: 3);
    pipeline.onConfirm = (_) async {
      frozen = false;
      return true;
    };

    await tester.pumpWidget(_app(child: _section(), pipeline: pipeline));
    await _settle(tester);
    expect(find.byKey(_bannerKey), findsOneWidget);

    // Opening the dialog and cancelling must never confirm.
    await tester.tap(find.byKey(_actionKey));
    await tester.pumpAndSettle();
    expect(find.text(l10n.memoryInsightsLegacyFreezeConfirm), findsOneWidget);
    expect(pipeline.confirmCalls, isEmpty);
    await tester.tap(find.text(l10n.scheduledTasksCancel));
    await tester.pumpAndSettle();
    expect(pipeline.confirmCalls, isEmpty);
    expect(find.byKey(_bannerKey), findsOneWidget);
    expect(AppSnackBarManager().activeToasts, isEmpty);

    // Only the explicit confirmation records the future-only start.
    await tester.tap(find.byKey(_actionKey));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(_confirmKey));
    await tester.pumpAndSettle();
    await _settle(tester);

    expect(pipeline.confirmCalls, [_assistantId]);
    // The refreshed writer state is no longer frozen: the warning is gone and
    // the section is back to its normal state.
    expect(find.byKey(_bannerKey), findsNothing);
    expect(_toastMessage(), l10n.memoryInsightsSaved);
    expect(tester.takeException(), isNull);
    await _drainToasts(tester);
  });

  testWidgets('a refused confirmation keeps the notice and reports failure', (
    tester,
  ) async {
    final pipeline = _FakePipeline()..onConfirm = (_) async => false;
    await tester.pumpWidget(_app(child: _notice(), pipeline: pipeline));
    await _settle(tester);
    expect(find.byKey(_bannerKey), findsOneWidget);

    await tester.tap(find.byKey(_actionKey));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(_confirmKey));
    await tester.pumpAndSettle();
    await _settle(tester);

    expect(pipeline.confirmCalls, [_assistantId]);
    expect(find.byKey(_bannerKey), findsOneWidget);
    expect(_toastMessage(), l10n.memoryInsightsWriteFailed);
    await _drainToasts(tester);
  });

  testWidgets('a thrown confirmation error keeps the notice and reports it', (
    tester,
  ) async {
    final pipeline = _FakePipeline()
      ..onConfirm = (_) async => throw StateError('writer closed');
    await tester.pumpWidget(_app(child: _notice(), pipeline: pipeline));
    await _settle(tester);

    await tester.tap(find.byKey(_actionKey));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(_confirmKey));
    await tester.pumpAndSettle();
    await _settle(tester);

    expect(pipeline.confirmCalls, [_assistantId]);
    expect(find.byKey(_bannerKey), findsOneWidget);
    expect(_toastMessage(), l10n.memoryInsightsWriteFailed);
    expect(tester.takeException(), isNull);
    await _drainToasts(tester);
  });

  testWidgets('an assistant switch while the dialog is open drops the choice', (
    tester,
  ) async {
    final pipeline = _FakePipeline()..onConfirm = (_) async => true;
    await tester.pumpWidget(
      _app(
        child: _notice(assistantId: _assistantId),
        pipeline: pipeline,
      ),
    );
    await _settle(tester);
    await tester.tap(find.byKey(_actionKey));
    await tester.pumpAndSettle();
    expect(find.text(l10n.memoryInsightsLegacyFreezeConfirm), findsOneWidget);

    // The section re-targets another assistant while the dialog is still open.
    await tester.pumpWidget(
      _app(
        child: _notice(assistantId: _otherAssistantId),
        pipeline: pipeline,
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(_confirmKey));
    await tester.pumpAndSettle();
    await _settle(tester);

    expect(pipeline.confirmCalls, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a confirmation completing after disposal is ignored', (
    tester,
  ) async {
    final pending = Completer<bool>();
    final pipeline = _FakePipeline()..onConfirm = (_) => pending.future;
    await tester.pumpWidget(_app(child: _notice(), pipeline: pipeline));
    await _settle(tester);

    await tester.tap(find.byKey(_actionKey));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(_confirmKey));
    await tester.pumpAndSettle();
    expect(pipeline.confirmCalls, [_assistantId]);

    // The settings page goes away before the writer answers.
    await tester.pumpWidget(
      _app(child: const SizedBox.shrink(), pipeline: pipeline),
    );
    await tester.pumpAndSettle();
    pending.complete(true);
    await tester.pumpAndSettle();

    expect(find.byKey(_bannerKey), findsNothing);
    expect(AppSnackBarManager().activeToasts, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a disposed notice drops a progress read that finishes later', (
    tester,
  ) async {
    final pending = Completer<MemoryWriterProgress>();
    final pipeline = _FakePipeline()..onProgress = (_) => pending.future;
    await tester.pumpWidget(_app(child: _notice(), pipeline: pipeline));
    await tester.pump();

    await tester.pumpWidget(
      _app(child: const SizedBox.shrink(), pipeline: pipeline),
    );
    await tester.pumpAndSettle();
    pending.complete(_progress());
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(AppSnackBarManager().activeToasts, isEmpty);
  });

  testWidgets('reload token refreshes the notice visibility', (tester) async {
    var frozen = true;
    final pipeline = _FakePipeline();
    pipeline.onProgress = (_) async => _progress(frozen: frozen);
    pipeline.onGate = (_) async => frozen
        ? _frozenGate
        : const LegacyMemoryGate.futureOnly(boundaryRowId: 1);
    await tester.pumpWidget(
      _app(child: _notice(reloadToken: 0), pipeline: pipeline),
    );
    await _settle(tester);
    expect(find.byKey(_bannerKey), findsOneWidget);

    frozen = false;
    await tester.pumpWidget(
      _app(child: _notice(reloadToken: 1), pipeline: pipeline),
    );
    await _settle(tester);

    expect(find.byKey(_bannerKey), findsNothing);
    expect(pipeline.confirmCalls, isEmpty);
  });
}
