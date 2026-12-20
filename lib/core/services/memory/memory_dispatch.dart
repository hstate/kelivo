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
  bool recordSelection = false,
}) async {
  if (budgetTokens <= 0) {
    if (recordSelection) {
      await engine.recordEmptySelection(
        assistantId: assistantId,
        outcome: 'zero_budget',
        budgetExcluded: true,
      );
    }
    return '';
  }
  final defaults = await engine.recallInstructionDefaults(
    assistantId,
    purpose,
    stream: stream,
    query: query,
    budgetTokens: budgetTokens,
    temporaryStreams: temporaryStreams,
    recordSelection: recordSelection,
  );
  if (defaults.isEmpty) return '';
  return MemoryEngine.formatDefaultsSuffixWithinTokenBudget(
    defaults,
    budgetTokens,
  );
}

/// Counts a host request the way the host's own statistics count it. Injected
/// by the caller so preview and dispatch use one estimator.
typedef MemoryHostInputTokens =
    int Function(
      List<Map<String, dynamic>> hostMessages,
      List<Map<String, dynamic>> hostTools,
    );

/// What the last-mile decision did to the host request. The host request is
/// always sent as it was built; only the optional block depends on this.
enum MemoryBlockOutcome {
  /// One app-owned memory block fits the whole-request budget.
  stacked,

  /// Nothing was selected, nothing fit, or memory is not allowed this turn.
  empty,

  /// Selection failed. The host request is sent without memory.
  unavailable,
}

typedef MemoryBlockSelection = ({String block, MemoryBlockOutcome outcome});

/// One memory block for a real host request, selected inside the budget that
/// remains after the host's own messages, tools, media, output reserve and
/// safety margin (§10.2).
///
/// Preview (§10.3) and the last-mile dispatch both call this with the host's
/// own request and the host's own estimator, so the query, the budget and the
/// selection rule cannot drift between what is previewed and what is sent.
/// Optional memory never blocks chat: any failure returns an empty block and
/// the host request goes out unchanged.
Future<MemoryBlockSelection> selectMemoryBlockForHostRequest({
  required MemoryEngine engine,
  required String assistantId,
  required String? stream,
  required List<Map<String, dynamic>> hostMessages,
  required List<Map<String, dynamic>> hostTools,
  required MemoryHostInputTokens estimateInputTokens,
  required int? contextWindow,
  required int? maxTokens,
  required int? maxOutput,
  int? memoryBudgetTokens,
  required Set<String> temporaryStreams,
  MemoryEnginePurpose purpose = MemoryEnginePurpose.recall,
  bool recordSelection = false,
}) async {
  try {
    final budget = isolatedMemoryTokenBudget(
      contextWindow: contextWindow,
      maxTokens: maxTokens,
      maxOutput: maxOutput,
      memoryBudgetTokens: memoryBudgetTokens,
      // `estimateRequestInput` already charges image and attachment tokens via
      // the wire projection, so media is never subtracted a second time.
      inputTokens: estimateInputTokens(hostMessages, hostTools),
    );
    final block = await selectMemoryDispatchSuffix(
      engine: engine,
      assistantId: assistantId,
      stream: stream,
      query: memoryDispatchQuery(hostMessages),
      budgetTokens: budget,
      temporaryStreams: temporaryStreams,
      purpose: purpose,
      recordSelection: recordSelection,
    );
    return (
      block: block,
      outcome: block.isEmpty
          ? MemoryBlockOutcome.empty
          : MemoryBlockOutcome.stacked,
    );
  } catch (_) {
    if (recordSelection) {
      await engine.recordEmptySelection(
        assistantId: assistantId,
        outcome: 'unavailable',
      );
    }
    return (block: '', outcome: MemoryBlockOutcome.unavailable);
  }
}
