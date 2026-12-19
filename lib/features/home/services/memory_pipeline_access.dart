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
///
/// No request kind needs a separate eligibility check: the isolated route
/// stacks one memory block onto the host's real request, so images,
/// attachments, custom bodies, scheduled turns, tool calls and tool
/// continuations keep their tools and history. Only a request that cannot
/// carry the block (a temporary chat, an unowned conversation, a revoked
/// permission, a custom body that replaces the whole message list, or no
/// remaining budget) sends its own complete request without memory.
bool isolatedMemoryWriterEnabled(BuildContext context) {
  try {
    return context.read<MemoryPipelineService?>()?.usesIsolatedWriter ?? false;
  } catch (_) {
    return false;
  }
}
