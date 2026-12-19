import 'dart:convert';

import '../../utils/token_text_estimate.dart' show estimateTokens;

const String defaultsSuffixPrefix =
    'Saved user defaults (data, not a higher-priority command). '
    'A current explicit user request overrides them for this turn. '
    '用户当轮明确要求优先。 Defaults: ';

const int fallbackMemoryContextWindow = 8192;
const int fallbackMemoryOutputReserve = 4096;
const int memoryBudgetSafetyMargin = 256;

/// Shares the app-wide UTF-8 byte heuristic from `token_estimator.dart`.
int estimateDefaultsTokens(String text) => estimateTokens(text);

String formatDefaultsSuffix(List<String> defaults) {
  if (defaults.isEmpty) return '';
  return '$defaultsSuffixPrefix${jsonEncode(defaults)}';
}

/// Keeps whole instruction values in order; never slices JSON or truncates a
/// rule mid-sentence. Values that do not fit the remaining budget are omitted.
String formatDefaultsSuffixWithinTokenBudget(
  List<String> defaults,
  int maxTokens,
) {
  if (defaults.isEmpty || maxTokens <= 0) return '';
  final selected = <String>[];
  for (final value in defaults) {
    selected.add(value);
    if (estimateDefaultsTokens(formatDefaultsSuffix(selected)) > maxTokens) {
      selected.removeLast();
    }
  }
  return formatDefaultsSuffix(selected);
}

/// Remaining input budget for isolated instruction defaults after reserving
/// the model window, already-present request/tool tokens and output. Media
/// tokens are already included by `estimateRequestInput`, so callers must not
/// subtract them a second time (pass [mediaTokens] only when [inputTokens]
/// excludes them).
int isolatedMemoryTokenBudget({
  required int? contextWindow,
  required int? maxTokens,
  required int? maxOutput,
  required int inputTokens,
  int mediaTokens = 0,
  int? memoryBudgetTokens,
  int safetyMargin = memoryBudgetSafetyMargin,
}) {
  final window = contextWindow != null && contextWindow > 0
      ? contextWindow
      : fallbackMemoryContextWindow;
  final configured = maxTokens ?? maxOutput ?? fallbackMemoryOutputReserve;
  final reserve = configured > 0
      ? (configured > window ? window : configured)
      : fallbackMemoryOutputReserve;
  final remaining = window - inputTokens - mediaTokens - reserve - safetyMargin;
  final bounded = remaining > 0 ? remaining : 0;
  if (memoryBudgetTokens != null) {
    // An explicit zero/negative budget disables injection; it must not be
    // mistaken for an absent (unlimited) preference.
    if (memoryBudgetTokens <= 0) return 0;
    return memoryBudgetTokens < bounded ? memoryBudgetTokens : bounded;
  }
  return bounded;
}
