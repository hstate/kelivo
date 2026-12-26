import '../../../utils/utf16_safe_cut.dart';
import '../../database/chat_database_repository.dart';
import '../../models/adaptive_memory.dart';
import '../../models/assistant.dart';

/// One rolling recent-session summary merging 0-LLM chat lookup with any
/// async Writer [RecentActivity] digest.
class ContinuityItem {
  const ContinuityItem({
    required this.conversationId,
    required this.title,
    required this.updatedAt,
    required this.topic,
    this.currentTask,
    this.decisions = const <String>[],
    this.openQuestions = const <String>[],
    this.recentSnippets = const <String>[],
  });

  final String conversationId;
  final String title;
  final DateTime updatedAt;
  final String topic;
  final String? currentTask;
  final List<String> decisions;
  final List<String> openQuestions;
  final List<String> recentSnippets;
}

/// Layer-3 rolling cross-session continuity reader.
///
/// Works immediately at 0 LLM cost by reading recent conversations from SQLite
/// and enriching them with async [RecentActivity] summaries when available.
abstract final class RecentContinuityService {
  RecentContinuityService._();

  static final RegExp _codeFencePattern = RegExp(r'```[\s\S]*?```');
  static final RegExp _urlPattern = RegExp(r'https?://\S+');
  static final RegExp _secretPattern = RegExp(
    r'(sk-[A-Za-z0-9_\-]{12,}|AIza[0-9A-Za-z_\-]{20,}|ghp_[A-Za-z0-9]{20,}|Bearer\s+[A-Za-z0-9._\-]{12,})',
  );
  static final RegExp _whitespacePattern = RegExp(r'\s+');

  /// Strips code blocks, URLs, and obvious secrets, collapses whitespace, and
  /// truncates safely to [maxChars] UTF-16 code units.
  static String sanitizeSnippet(String raw, {int maxChars = 220}) {
    if (raw.isEmpty) return '';
    var text = raw.replaceAll(_codeFencePattern, ' [code] ');
    text = text.replaceAll(_urlPattern, '[link]');
    text = text.replaceAll(_secretPattern, '[REDACTED]');
    text = text.replaceAll(_whitespacePattern, ' ').trim();
    if (text.length <= maxChars) return text;
    final end = utf16SafeHeadEnd(text, maxChars);
    return '${text.substring(0, end).trimRight()}…';
  }

  /// Loads up to [maxConversations] recent non-temporary, non-subagent,
  /// non-dismissed conversations for [assistant].
  ///
  /// Returns immediately when [Assistant.allowPastConversationRecall] is false.
  static Future<List<ContinuityItem>> loadRecentActivity({
    required ChatDatabaseRepository chatRepository,
    required Assistant assistant,
    required String excludeConversationId,
    DateTime? now,
    int maxConversations = 5,
    Duration lookback = const Duration(days: 7),
  }) async {
    if (!assistant.allowPastConversationRecall || maxConversations <= 0) {
      return const <ContinuityItem>[];
    }

    final at = (now ?? DateTime.now()).toUtc();
    final since = at.subtract(lookback);

    final conversations = await chatRepository
        .readRecentConversationsForContinuity(
          assistantId: assistant.id,
          excludeConversationId: excludeConversationId,
          since: since,
          maxConversations: maxConversations,
          maxUserMessagesPerConversation: 2,
          maxCharsPerMessage: 300,
        );
    final storedActivities = await chatRepository.readRecentActivities(
      assistantId: assistant.id,
      includeDismissed: true,
    );
    final activityById = <String, RecentActivity>{
      for (final a in storedActivities) a.conversationId: a,
    };

    final result = <ContinuityItem>[];
    for (final convo in conversations) {
      if (result.length >= maxConversations) break;
      final stored = activityById[convo.id];
      if (stored?.dismissed == true) continue;

      final snippets = <String>[
        for (final msg in convo.userMessages)
          if (sanitizeSnippet(msg.text) case final s when s.isNotEmpty) s,
      ];
      final sanitizedTitle = sanitizeSnippet(convo.title, maxChars: 100);
      final storedTopic = stored == null
          ? ''
          : sanitizeSnippet(stored.topic, maxChars: 120);
      final topic = storedTopic.isNotEmpty ? storedTopic : sanitizedTitle;
      if (topic.isEmpty && snippets.isEmpty) continue;

      result.add(
        ContinuityItem(
          conversationId: convo.id,
          title: sanitizedTitle,
          updatedAt:
              convo.updatedAt.isAfter(stored?.updatedAt ?? convo.updatedAt)
              ? convo.updatedAt
              : (stored?.updatedAt ?? convo.updatedAt),
          topic: topic,
          currentTask: stored?.currentTask == null
              ? null
              : sanitizeSnippet(stored!.currentTask!, maxChars: 180),
          decisions: [
            for (final d in stored?.decisions ?? const <String>[])
              if (sanitizeSnippet(d, maxChars: 140) case final s
                  when s.isNotEmpty)
                s,
          ],
          openQuestions: [
            for (final q in stored?.openQuestions ?? const <String>[])
              if (sanitizeSnippet(q, maxChars: 140) case final s
                  when s.isNotEmpty)
                s,
          ],
          recentSnippets: storedTopic.isNotEmpty && snippets.isNotEmpty
              ? snippets.take(1).toList(growable: false)
              : snippets.take(2).toList(growable: false),
        ),
      );
    }

    result.sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    return result;
  }
}
