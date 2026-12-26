import '../../database/chat_database_repository.dart';
import '../../models/assistant.dart';
import 'memory_context_composer.dart';
import 'memory_prompts.dart';

typedef MemorySnapshotState = ({String prefix, String hash, bool isEmpty});

/// Composes the adaptive stable snapshot (with full metadata including
/// [StableMemoryComposition.includedMemoryIds]) for prompt assembly.
Future<StableMemoryComposition> readAdaptiveStableSnapshot({
  required ChatDatabaseRepository repository,
  required Assistant assistant,
  required MemoryPromptLang lang,
  required int maxItems,
  int? contextWindow,
  int? availableInputBudget,
  DateTime? now,
}) async {
  final data = await repository.readAdaptiveSnapshotData(
    assistantId: assistant.id,
    includeUserProfile: assistant.canUseUserProfile,
  );
  return MemoryContextComposer.composeStable(
    profileFields: data.profile,
    includeUserProfile: assistant.canUseUserProfile,
    visibleMemories: data.memories,
    globalKnowledge: data.globalKnowledge,
    assistantKnowledge: data.assistantKnowledge,
    lang: lang,
    maxItemsPerLegacyType: maxItems,
    fullInjectionTypes: assistant.memoryFullInjectionTypes,
    contextWindow: contextWindow,
    availableInputBudget: availableInputBudget,
    now: now,
  );
}

/// The same effective profile and memory blocks for requests and usage caches.
Future<MemorySnapshotState> readMemorySnapshot({
  required ChatDatabaseRepository repository,
  required Assistant assistant,
  required MemoryPromptLang lang,
  required int maxItems,
}) async {
  final composed = await readAdaptiveStableSnapshot(
    repository: repository,
    assistant: assistant,
    lang: lang,
    maxItems: maxItems,
  );
  return (
    prefix: composed.prefix,
    hash: composed.hash,
    isEmpty: composed.isEmpty,
  );
}
