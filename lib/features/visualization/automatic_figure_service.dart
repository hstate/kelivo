import 'dart:async';
import 'dart:collection';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:uuid/uuid.dart';

import '../../core/models/model_spec.dart';
import '../../core/models/reasoning_request.dart';
import '../../core/models/usage_event.dart';
import '../../core/providers/settings_provider.dart';
import '../../core/services/api/chat_api_service.dart';
import '../../core/services/model_spec/model_spec_resolver.dart';
import 'automatic_figure_protocol.dart';
import 'automatic_figure_svg.dart';

bool isAutomaticFigureModel(
  SettingsProvider settings,
  String providerKey,
  String modelId,
) {
  final config = settings.providerConfigs[providerKey];
  if (config == null || !config.enabled || !config.isModelEnabled(modelId)) {
    return false;
  }
  final spec = ModelSpecResolver.instance.spec(config, modelId);
  return spec.type == ModelType.chat &&
      spec.input.contains(Modality.text) &&
      spec.output.contains(Modality.text);
}

({String provider, String model})? automaticFigureModel(
  SettingsProvider settings,
) {
  final provider = settings.visualizationModelProvider;
  final model = settings.visualizationModelId;
  return provider != null &&
          model != null &&
          isAutomaticFigureModel(settings, provider, model)
      ? (provider: provider, model: model)
      : null;
}

Future<AutomaticFigureSvg> drawAutomaticFigure({
  required ProviderConfig config,
  required String modelId,
  required bool thinking,
  required String requestId,
  required AutomaticFigureBrief brief,
  required UsageAttribution attribution,
}) async {
  final result = await ChatApiService.generateMessage(
    config: config.forModelProtocol(modelId),
    modelId: modelId,
    messages: [
      {'role': 'system', 'content': automaticFigureDrawingPrompt},
      {
        'role': 'user',
        'content': jsonEncode({
          'title': brief.title,
          'description': brief.description,
        }),
      },
    ],
    reasoning: thinking
        ? const ReasoningRequest(ReasoningLevel.on)
        : ReasoningRequest.off,
    maxTokens: 5500,
    requestId: requestId,
    builtInToolMode: BuiltInToolMode.none,
    skipImageParsing: true,
    parseMarkdownImageLinks: false,
    textOnly: true,
    requestTimeout: const Duration(seconds: 90),
    attribution: attribution,
  );
  return validateAutomaticFigureSvg(result.text);
}

enum AutomaticFigurePhase { queued, generating, ready, failed, cancelled }

typedef AutomaticFigureDraw =
    Future<AutomaticFigureSvg> Function(
      AutomaticFigureBrief brief,
      String requestId,
    );

typedef AutomaticFigureSave =
    Future<void> Function(AutomaticFigureBrief brief, AutomaticFigureSvg svg);

class AutomaticFigureJob extends ChangeNotifier {
  AutomaticFigureJob._(this.brief, this._draw, this._save, this._revision);

  final AutomaticFigureSave? _save;
  final String _revision;

  final AutomaticFigureBrief brief;
  final AutomaticFigureDraw _draw;
  AutomaticFigurePhase phase = AutomaticFigurePhase.queued;
  AutomaticFigureSvg? svg;
  String? _requestId;

  void _update(AutomaticFigurePhase next, [AutomaticFigureSvg? result]) {
    phase = next;
    svg = result;
    notifyListeners();
  }
}

class AutomaticFigurePool extends ChangeNotifier {
  AutomaticFigurePool({void Function(String)? cancelRequest})
    : _cancelRequest = cancelRequest ?? ChatApiService.cancelRequest;

  static final instance = AutomaticFigurePool();
  static const _limit = 2;
  static const _pendingLimit = 24;
  static const _revisionLimit = 40;
  final void Function(String) _cancelRequest;
  final _revisions = <String, Map<String, AutomaticFigureJob>>{};
  final _pending = Queue<AutomaticFigureJob>();
  final _writes = <String, Future<void>>{};
  int _running = 0;

  AutomaticFigureJob? get(String revision, AutomaticFigureBrief brief) =>
      _revisions[revision]?[brief.key];

  void enqueue(
    String revision,
    AutomaticFigureBrief brief,
    AutomaticFigureDraw draw, {
    AutomaticFigureSave? save,
  }) {
    final jobs = _revisions.putIfAbsent(revision, () => {});
    if (jobs.containsKey(brief.key) || jobs.length >= automaticFigureLimit) {
      return;
    }
    final job = AutomaticFigureJob._(brief, draw, save, revision);
    jobs[brief.key] = job;
    while (_revisions.length > _revisionLimit) {
      final oldest = _revisions.keys.first;
      for (final stale in _revisions.remove(oldest)!.values) {
        _cancelJob(stale);
      }
    }
    _schedule(job);
    notifyListeners();
  }

  void retry(String revision, AutomaticFigureJob job) {
    if (!identical(get(revision, job.brief), job) ||
        (job.phase != AutomaticFigurePhase.failed &&
            job.phase != AutomaticFigurePhase.cancelled)) {
      return;
    }
    _schedule(job);
  }

  void cancelFigure(String revision, AutomaticFigureJob job) {
    if (identical(get(revision, job.brief), job)) _cancelJob(job);
  }

  void cancel(String revision) {
    for (final job
        in _revisions[revision]?.values ?? const <AutomaticFigureJob>[]) {
      _cancelJob(job);
    }
  }

  void _cancelJob(AutomaticFigureJob job) {
    if (job.phase != AutomaticFigurePhase.queued &&
        job.phase != AutomaticFigurePhase.generating) {
      return;
    }
    _pending.remove(job);
    final id = job._requestId;
    job._requestId = null;
    if (id != null) _cancelRequest(id);
    job._update(AutomaticFigurePhase.cancelled);
  }

  void _schedule(AutomaticFigureJob job) {
    if (_pending.length >= _pendingLimit) {
      job._update(AutomaticFigurePhase.failed);
      return;
    }
    job._update(AutomaticFigurePhase.queued);
    _pending.add(job);
    _pump();
  }

  void _pump() {
    while (_running < _limit && _pending.isNotEmpty) {
      final job = _pending.removeFirst();
      _running++;
      unawaited(_run(job));
    }
  }

  void _persist(AutomaticFigureJob job, AutomaticFigureSvg svg) {
    final save = job._save;
    if (save == null) return;
    final revision = job._revision;
    final tail = _writes[revision] ?? Future<void>.value();
    // Serialize both the read and write so two completed drawings cannot
    // overwrite each other. A deleted revision fails without being recreated.
    final op = tail
        .then((_) => save(job.brief, svg))
        .then<void>((_) {}, onError: (Object _, StackTrace __) {});
    _writes[revision] = op;
    unawaited(
      op.whenComplete(() {
        if (identical(_writes[revision], op)) _writes.remove(revision);
      }),
    );
  }

  Future<void> _run(AutomaticFigureJob job) async {
    final id = 'automatic-figure:${const Uuid().v4()}';
    job._requestId = id;
    job._update(AutomaticFigurePhase.generating);
    try {
      final svg = await job._draw(job.brief, id);
      if (job._requestId == id) {
        job._update(AutomaticFigurePhase.ready, svg);
        _persist(job, svg);
      }
    } catch (_) {
      // Errors may contain provider data; expose only a generic card state.
      if (job._requestId == id) job._update(AutomaticFigurePhase.failed);
    } finally {
      if (job._requestId == id) job._requestId = null;
      _running--;
      _pump();
    }
  }
}
