import '../../../core/services/memory/memory_block_builder.dart';

/// A frozen input could not be proven to contain only current user text after
/// removing the app-owned memory prefix. Do not include the payload in logs.
final class UnverifiableMemorySnapshot implements Exception {
  const UnverifiableMemorySnapshot();
}

/// Isolated R1 building block, not yet enabled in the production send path.
///
/// [carriesMemorySnapshot] must come from trusted persisted metadata, never
/// from looking for markup in user text. [originalUserText] must be derived
/// independently from the authoritative message parts. If those are missing,
/// edited, compressed, or cannot be compared exactly, the caller must stop and
/// rebuild from trustworthy history instead of sending the frozen payload.
String cleanManualMemoryFrozenInput({
  required String payload,
  required bool carriesMemorySnapshot,
  required String? originalUserText,
}) {
  if (originalUserText == null) {
    throw const UnverifiableMemorySnapshot();
  }
  if (!carriesMemorySnapshot) {
    if (payload != originalUserText) {
      throw const UnverifiableMemorySnapshot();
    }
    return originalUserText;
  }
  final split = MemoryBlockBuilder.splitInjectedPrefix(payload);
  if (split == null || split.rest != originalUserText) {
    throw const UnverifiableMemorySnapshot();
  }
  return originalUserText;
}
