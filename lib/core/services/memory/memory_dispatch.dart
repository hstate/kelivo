import 'memory_defaults_format.dart';
import 'memory_engine.dart';
import 'memory_engine_policy.dart';

/// The current user body is the only intent input. Quoted, code and URL
/// material is stripped later by the pure relevance rules.
String memoryDispatchQuery(List<Map<String, dynamic>> messages) {
  for (final message in messages.reversed) {
    if (message['role'] != 'user') continue;
    final content = message['content'];
    if (content is String) return content;
    if (content is List) {
      final buffer = StringBuffer();
      for (final part in content) {
        if (part is Map && part['type'] == 'text' && part['text'] is String) {
          buffer.write(part['text']);
        }
      }
      return buffer.toString();
    }
    return '';
  }
  return '';
}

/// Shared last-mile selection for preview, statistics and actual dispatch.
/// The caller binds authorization and the whole-request budget before calling;
/// the returned suffix contains only whole items that fit that budget.
Future<String> selectMemoryDispatchSuffix({
  required MemoryEngine engine,
  required String assistantId,
  required String? stream,
  required String query,
  required int budgetTokens,
  required Set<String> temporaryStreams,
  MemoryEnginePurpose purpose = MemoryEnginePurpose.recall,
}) async {
  if (budgetTokens <= 0) return '';
  final defaults = await engine.recallInstructionDefaults(
    assistantId,
    purpose,
    stream: stream,
    query: query,
    budgetTokens: budgetTokens,
    temporaryStreams: temporaryStreams,
  );
  if (defaults.isEmpty) return '';
  return MemoryEngine.formatDefaultsSuffixWithinTokenBudget(
    defaults,
    budgetTokens,
  );
}
