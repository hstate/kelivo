/// Replay policy for memory-management tool results.
///
/// Memory tool outputs are authorized for the round that produced them. They
/// can become stale (permission revoked, source edited, exclusions added), so
/// persisted history must never send the original text again. The call shape
/// stays valid for provider message validity; the result is a placeholder and
/// the model can call the read-only tool again for fresh, verified data.
const Set<String> memoryReplayToolNames = <String>{
  'memory_read',
  'memory_update',
  'memory_search_profile',
  'memory_edit',
  'memory_delete',
  'update_user_profile',
  'chat_search',
  'create_memory',
  'edit_memory',
  'delete_memory',
};

const String memoryToolOmittedContent =
    '{"omitted":"memory_tool_result_not_replayed",'
    '"instruction":"Call the memory tool again if current verified data is needed."}';

bool isMemoryReplayToolName(String name) =>
    memoryReplayToolNames.contains(name.trim());

String historyToolResultContent(String name, String content) =>
    isMemoryReplayToolName(name) ? memoryToolOmittedContent : content;
