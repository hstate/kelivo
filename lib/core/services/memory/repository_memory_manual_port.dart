import '../../database/chat_database_repository.dart';
import '../../models/memory_entry.dart';
import '../../models/user_profile_field.dart';
import 'memory_engine.dart';
import 'memory_engine_models.dart';
import 'memory_repository.dart';

/// Production adapter over the existing authoritative memory/profile stores.
/// No new copy of manual data is created, and reads are only exposed through
/// MemoryEngine to model-facing callers.
final class RepositoryMemoryManualPort
    implements MemoryManualPort, MemoryManualOperationPort {
  RepositoryMemoryManualPort({
    required this.memories,
    required this.chatRepository,
  });

  final MemoryRepository memories;
  final ChatDatabaseRepository chatRepository;

  @override
  Future<MemoryOperationManualEntry> ensureOperationManual({
    required String operationId,
    required MemoryScope scope,
    String? assistantId,
    required MemoryType type,
    required String content,
    required MemorySource source,
  }) => memories.ensureOperationManual(
    operationId: operationId,
    scope: scope,
    assistantId: assistantId,
    type: type,
    content: content,
    source: source,
  );

  @override
  Future<MemoryEntry?> findOperationManual(String operationId) =>
      memories.findOperationManual(operationId);

  @override
  Future<bool> removeOperationManual({
    required String operationId,
    required MemoryEntry entry,
  }) => memories.removeOperationManual(operationId: operationId, entry: entry);

  @override
  Future<List<MemoryEntry>> readMemories() => memories.readAll();

  @override
  Future<MemoryEntry> createManual({
    required MemoryScope scope,
    String? assistantId,
    required MemoryType type,
    required String content,
    required MemorySource source,
  }) => memories.create(
    scope: scope,
    assistantId: assistantId,
    type: type,
    content: content,
    source: source,
  );

  @override
  Future<ManualReplaceResult> replaceManual({
    required String id,
    required String content,
    required int expectedRevision,
  }) => memories.runExclusive(() async {
    final all = await memories.readAll();
    final index = all.indexWhere((entry) => entry.id == id);
    if (index == -1) {
      return const ManualReplaceResult(ManualReplaceStatus.notFound);
    }
    final current = all[index];
    if (current.updatedAt.microsecondsSinceEpoch != expectedRevision) {
      return const ManualReplaceResult(ManualReplaceStatus.conflict);
    }
    var nextTime = DateTime.now().toUtc();
    if (nextTime.microsecondsSinceEpoch <= expectedRevision) {
      nextTime = DateTime.fromMicrosecondsSinceEpoch(
        expectedRevision + 1,
        isUtc: true,
      );
    }
    final updated = current.copyWith(content: content, updatedAt: nextTime);
    all[index] = updated;
    await memories.writeAll(all);
    return ManualReplaceResult(
      ManualReplaceStatus.applied,
      entry: updated,
      revision: updated.updatedAt.microsecondsSinceEpoch,
    );
  });

  @override
  Future<bool> removeManual({
    required String id,
    required int expectedRevision,
  }) => memories.runExclusive(() async {
    final all = await memories.readAll();
    final index = all.indexWhere((entry) => entry.id == id);
    if (index == -1 ||
        all[index].updatedAt.microsecondsSinceEpoch != expectedRevision) {
      return false;
    }
    all.removeAt(index);
    for (var i = 0; i < all.length; i++) {
      if (!all[i].relatedIds.contains(id)) continue;
      all[i] = all[i].copyWith(
        relatedIds: all[i].relatedIds
            .where((related) => related != id)
            .toList(growable: false),
      );
    }
    await memories.writeAll(all);
    return true;
  });

  @override
  Future<List<UserProfileField>> readProfileFields() =>
      chatRepository.readProfileFields();

  @override
  Future<void> writeProfileField({
    required String key,
    required String value,
    required MemorySource source,
    required bool Function() canWrite,
  }) => memories.putProfileField(key, value, source, canWrite: canWrite);

  @override
  Future<bool> removeProfileField(String key) =>
      memories.removeProfileField(key);
}
