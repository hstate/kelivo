import 'package:flutter_test/flutter_test.dart';
import 'package:Kelivo/core/services/memory/memory_tool_replay.dart';

void main() {
  test('memory tool results are omitted from replayed history', () {
    for (final name in const [
      'memory_read',
      'memory_search_profile',
      'chat_search',
      'update_user_profile',
      'memory_delete',
      'create_memory',
    ]) {
      expect(isMemoryReplayToolName(name), isTrue, reason: name);
      expect(
        historyToolResultContent(name, 'private remembered text'),
        memoryToolOmittedContent,
        reason: name,
      );
    }
    expect(historyToolResultContent('read_file', 'file body'), 'file body');
  });
}
