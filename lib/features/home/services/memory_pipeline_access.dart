import 'package:flutter/widgets.dart';
import 'package:provider/provider.dart';

import '../../../core/services/memory/memory_pipeline.dart';

/// Reads the memory pipeline through the provider port without letting a
/// missing/disposed provider break chat completion.
MemoryPipelineService? readMemoryPipelineSafely(BuildContext context) {
  try {
    return context.read<MemoryPipelineService?>();
  } catch (_) {
    return null;
  }
}

/// Single decision point for whether the isolated writer/engine is active.
bool isolatedMemoryWriterEnabled(BuildContext context) {
  try {
    return context.read<MemoryPipelineService?>()?.usesIsolatedWriter ?? false;
  } catch (_) {
    return false;
  }
}

/// Isolated memory currently accepts plain single-turn chat text only.
/// Requests outside this policy keep the normal chat path but omit memory
/// entirely (no legacy fallback and no isolated recall) until those kinds are
/// implemented and validated.
bool isolatedMemoryRequestSupported({
  required bool hasAssistant,
  required bool hasSubtask,
  required bool scheduled,
  required bool continuation,
  required bool hasUserImages,
  required bool hasCustomBody,
}) =>
    hasAssistant &&
    !hasSubtask &&
    !scheduled &&
    !continuation &&
    !hasUserImages &&
    !hasCustomBody;
