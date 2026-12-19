import '../../models/memory_entry.dart';

typedef ManualRecallAccess = ({
  String assistantId,
  bool enabled,
  bool temporary,
  int generation,
});

enum ManualRecallStatus { available, empty, denied, unavailable }

typedef ManualRecallResult = ({
  ManualRecallStatus status,
  List<String> instructions,
});

/// Isolated R1 use case. No providers, model requests, caches or legacy reads.
/// A result is for the current request only; it is not authorization to send.
final class ManualMemoryRecall {
  const ManualMemoryRecall(this._read);

  final Future<List<MemoryEntry>> Function(String assistantId) _read;

  Future<ManualRecallResult> recall({
    required String assistantId,
    required ManualRecallAccess? Function() access,
    required int characterBudget,
  }) async {
    try {
      final before = access();
      if (before == null ||
          !before.enabled ||
          before.temporary ||
          assistantId.isEmpty ||
          before.assistantId != assistantId) {
        return _none(ManualRecallStatus.denied);
      }
      if (characterBudget <= 0) {
        return _none(ManualRecallStatus.empty);
      }
      final entries = await _read(assistantId);
      if (access() != before) {
        return _none(ManualRecallStatus.denied);
      }
      final selected = <String>{};
      var remaining = characterBudget;
      for (final entry in entries) {
        if (entry.scope != MemoryScope.assistant ||
            entry.assistantId != assistantId ||
            entry.type != MemoryType.instruction ||
            entry.status != MemoryStatus.active ||
            !entry.sourceKnown ||
            entry.source != MemorySource.manual) {
          continue;
        }
        final text = entry.content.trim();
        if (text.isNotEmpty && text.length <= remaining && selected.add(text)) {
          remaining -= text.length;
        }
      }
      return (
        status: selected.isEmpty
            ? ManualRecallStatus.empty
            : ManualRecallStatus.available,
        instructions: List<String>.unmodifiable(selected),
      );
    } catch (_) {
      return _none(ManualRecallStatus.unavailable);
    }
  }

  static ManualRecallResult _none(ManualRecallStatus status) =>
      (status: status, instructions: const <String>[]);
}
