import 'package:flutter_test/flutter_test.dart';
import 'package:Kelivo/core/services/memory/memory_defaults_format.dart';

void main() {
  test('explicit non-positive memory budget disables injection', () {
    final available = isolatedMemoryTokenBudget(
      contextWindow: 8192,
      maxTokens: 1024,
      maxOutput: null,
      inputTokens: 512,
      memoryBudgetTokens: 0,
    );
    expect(available, 0);
    expect(
      isolatedMemoryTokenBudget(
        contextWindow: 8192,
        maxTokens: 1024,
        maxOutput: null,
        inputTokens: 512,
        memoryBudgetTokens: -1,
      ),
      0,
    );
    // Absent preference still uses remaining model budget.
    final unset = isolatedMemoryTokenBudget(
      contextWindow: 8192,
      maxTokens: 1024,
      maxOutput: null,
      inputTokens: 512,
    );
    expect(unset, greaterThan(0));
    // Positive user budget is clamped to the remaining model budget.
    expect(
      isolatedMemoryTokenBudget(
        contextWindow: 8192,
        maxTokens: 1024,
        maxOutput: null,
        inputTokens: 512,
        memoryBudgetTokens: 100,
      ),
      100,
    );
  });
}
