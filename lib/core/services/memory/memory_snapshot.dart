import '../../database/chat_database_repository.dart';
import '../../models/assistant.dart';
import 'memory_block_builder.dart';
import 'memory_prompts.dart';
import 'memory_context_composer.dart';

typedef MemorySnapshotState = ({String prefix, String hash, bool isEmpty});

/// The same effective profile and memory blocks for requests and usage caches.
Future<MemorySnapshotState> readMemorySnapshot({
  required ChatDatabaseRepository repository,
  required Assistant assistant,
  required MemoryPromptLang lang,
  required int maxItems,
}) async {
  final data = await repository.readMemorySnapshotData(
    assistantId: assistant.id,
    includeUserProfile: assistant.canUseUserProfile,
  );
  final fields = data.profile;
  final visible = data.memories;
  final profileBlock =
      assistant.canUseUserProfile &&
          fields.any((field) => field.value.trim().isNotEmpty)
      ? MemoryBlockBuilder.buildProfileBlock(fields: fields, lang: lang)
      : '';
  final knowledge = await repository.readValidKnowledge(
    assistant.id,
    DateTime.now().toUtc(),
  );
  final composed = MemoryContextComposer.compose(
    profileBlock: profileBlock,
    knowledge: knowledge,
    memories: visible,
    activities: const [],
    userClues: const {},
    userMessage: '',
    conversationId: '',
    now: DateTime.now().toUtc(),
    maxItems: maxItems,
    fullInjectionTypes: assistant.memoryFullInjectionTypes,
  );
  final prefix = composed.stableBlock.isEmpty
      ? ''
      : MemoryBlockBuilder.buildAdaptiveSnapshotPrefix(
          composed.stableBlock,
          profileBlock: profileBlock,
          lang: lang,
        );
  return (
    prefix: prefix,
    hash: MemoryBlockBuilder.hashBlocks(prefix, ''),
    isEmpty: prefix.isEmpty,
  );
}
