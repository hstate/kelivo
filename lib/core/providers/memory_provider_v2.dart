import 'package:flutter/foundation.dart';

import '../database/chat_database_repository.dart';
import '../models/adaptive_memory.dart';
import '../models/memory_entry.dart';
import '../models/user_profile_field.dart';
import '../services/memory/adaptive_memory_store.dart';
import '../services/memory/memory_consolidator.dart';
import '../services/memory/memory_repository.dart';

/// UI-facing ChangeNotifier for Kelivo's adaptive long-term memory system.
///
/// Intentionally not named [MemoryProvider] — that class remains the legacy
/// read-only store. Mixing the two via `context.read` would silently wire the
/// wrong system.
class MemoryProviderV2 extends ChangeNotifier {
  MemoryProviderV2({
    required this.repository,
    required this.chatRepository,
    AdaptiveMemoryStore? adaptiveStore,
    this.consolidator,
  }) : adaptiveStore =
           adaptiveStore ??
           AdaptiveMemoryStore(
             preferences: repository.preferences,
             chatRepository: chatRepository,
           );

  final MemoryRepository repository;
  final ChatDatabaseRepository chatRepository;
  final AdaptiveMemoryStore adaptiveStore;
  final MemoryConsolidator? consolidator;

  List<MemoryEntry> _entries = const <MemoryEntry>[];
  List<UserProfileField> _profileFields = const <UserProfileField>[];
  Map<String, UserKnowledgeSnapshot> _knowledgeByScope =
      const <String, UserKnowledgeSnapshot>{};
  List<RecentActivity> _recentActivities = const <RecentActivity>[];
  int _orphanCount = 0;
  String? _focusAssistantId;
  bool _loadAll = false;
  bool _initialized = false;
  Future<void>? _initializationFuture;

  /// Full cached entry list from the last [refresh] / [refreshAll].
  List<MemoryEntry> get entries => List<MemoryEntry>.unmodifiable(_entries);

  List<UserProfileField> get profileFields =>
      List<UserProfileField>.unmodifiable(_profileFields);

  int get orphanCount => _orphanCount;

  UserKnowledgeSnapshot? userKnowledge(String scopeKey) =>
      _knowledgeByScope[scopeKey];

  UserKnowledgeSnapshot? get globalKnowledge => _knowledgeByScope['global'];

  UserKnowledgeSnapshot? assistantKnowledge(String assistantId) =>
      _knowledgeByScope['assistant:$assistantId'];

  List<RecentActivity> get allRecentActivities =>
      List<RecentActivity>.unmodifiable(_recentActivities);

  List<RecentActivity> recentActivitiesFor(
    String assistantId, {
    bool includeDismissed = false,
  }) {
    return _recentActivities
        .where(
          (a) =>
              a.assistantId == assistantId &&
              (includeDismissed || !a.dismissed),
        )
        .toList(growable: false);
  }

  /// Active memories visible for [assistantId] (global ∪ assistant).
  List<MemoryEntry> visibleFor(String? assistantId) {
    return _entries
        .where(
          (entry) =>
              entry.status == MemoryStatus.active &&
              _isVisible(entry, assistantId),
        )
        .toList(growable: false);
  }

  /// Archived memories visible for [assistantId] (global ∪ assistant).
  List<MemoryEntry> archivedFor(String? assistantId) {
    return _entries
        .where(
          (entry) =>
              entry.status == MemoryStatus.archived &&
              _isVisible(entry, assistantId),
        )
        .toList(growable: false);
  }

  Future<void> initialize({String? assistantId, bool loadAll = false}) {
    if (_initialized &&
        assistantId == _focusAssistantId &&
        loadAll == _loadAll) {
      return Future<void>.value();
    }
    return _initializationFuture ??= _initialize(
      assistantId: assistantId,
      loadAll: loadAll,
    );
  }

  Future<void> _initialize({String? assistantId, bool loadAll = false}) async {
    try {
      await refresh(assistantId: assistantId, loadAll: loadAll);
      _initialized = true;
    } finally {
      _initializationFuture = null;
    }
  }

  /// Reloads caches from the typed-column read path and adaptive stores.
  Future<void> refresh({String? assistantId, bool loadAll = false}) async {
    _focusAssistantId = assistantId;
    _loadAll = loadAll;
    try {
      final entries = loadAll
          ? await chatRepository.queryAllMemories(includeArchived: true)
          : await chatRepository.queryVisibleMemories(
              assistantId: assistantId,
              includeArchived: true,
            );
      final profile = await chatRepository.readProfileFields();
      final orphans = await chatRepository.countOrphanAssistantMemories();
      final knowledge = await adaptiveStore.readAllKnowledge();
      final activities = await adaptiveStore.readAllActivities();
      activities.sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
      _entries = entries;
      _profileFields = profile;
      _orphanCount = orphans;
      _knowledgeByScope = {for (final snap in knowledge) snap.id: snap};
      _recentActivities = activities;
      notifyListeners();
    } catch (e) {
      debugPrint('MemoryProviderV2.refresh failed: $e');
      _entries = const <MemoryEntry>[];
      _profileFields = const <UserProfileField>[];
      _knowledgeByScope = const <String, UserKnowledgeSnapshot>{};
      _recentActivities = const <RecentActivity>[];
      _orphanCount = 0;
      notifyListeners();
    }
  }

  Future<void> refreshAll() => refresh(loadAll: true);

  Future<void> reloadCurrentScope() =>
      refresh(assistantId: _focusAssistantId, loadAll: _loadAll);

  Future<List<MemoryEntry>> search({
    required List<String> tokens,
    String? assistantId,
    bool acrossAll = false,
    MemoryType? type,
    bool includeArchived = false,
    int limit = 200,
  }) {
    if (acrossAll) {
      return chatRepository.searchAllMemories(
        tokens: tokens,
        type: type,
        includeArchived: includeArchived,
        limit: limit,
      );
    }
    return chatRepository.searchMemories(
      assistantId: assistantId,
      tokens: tokens,
      type: type,
      matchAll: true,
      limit: limit,
    );
  }

  Future<MemoryEntry> create({
    required MemoryScope scope,
    String? assistantId,
    required MemoryType type,
    required String content,
    required MemorySource source,
    MemoryEvidenceKind? evidenceKind,
    MemoryImportance importance = MemoryImportance.normal,
    bool? userConfirmed,
    bool userPinned = false,
    DateTime? validUntil,
    List<String> relatedIds = const [],
  }) async {
    final entry = await repository.create(
      scope: scope,
      assistantId: assistantId,
      type: type,
      content: content,
      source: source,
      evidenceKind: evidenceKind,
      importance: importance,
      userConfirmed: userConfirmed,
      userPinned: userPinned,
      validUntil: validUntil,
      relatedIds: relatedIds,
    );
    await adaptiveStore.markKnowledgeDirty(
      scope: entry.scope,
      assistantId: entry.assistantId,
    );
    await _refreshAfterWrite();
    return entry;
  }

  Future<MemoryEntry?> updateContent(String id, String content) async {
    final entry = await repository.updateContent(id, content);
    if (entry != null) {
      await adaptiveStore.markKnowledgeDirty(
        scope: entry.scope,
        assistantId: entry.assistantId,
      );
    }
    await _refreshAfterWrite();
    return entry;
  }

  Future<MemoryEntry?> updateType(String id, MemoryType type) async {
    final entry = await repository.updateType(id, type);
    if (entry != null) {
      await adaptiveStore.markKnowledgeDirty(
        scope: entry.scope,
        assistantId: entry.assistantId,
      );
    }
    await _refreshAfterWrite();
    return entry;
  }

  Future<MemoryEntry?> updateScope(
    String id, {
    required MemoryScope scope,
    String? assistantId,
  }) async {
    final prior = await chatRepository.memoriesByIds([id]);
    final entry = await repository.updateScope(
      id,
      scope: scope,
      assistantId: assistantId,
    );
    if (prior.isNotEmpty) {
      final old = prior.first;
      if (old.scope != scope || old.assistantId != assistantId) {
        await adaptiveStore.pruneMemoryReferences({id});
        await adaptiveStore.markKnowledgeDirty(
          scope: old.scope,
          assistantId: old.assistantId,
        );
      }
    }
    if (entry != null) {
      await adaptiveStore.markKnowledgeDirty(
        scope: entry.scope,
        assistantId: entry.assistantId,
      );
    }
    await _refreshAfterWrite();
    return entry;
  }

  Future<MemoryEntry?> updatePinAndConfirmation(
    String id, {
    bool? userPinned,
    bool? userConfirmed,
  }) async {
    final updated = await repository.updatePinAndConfirmation(
      id,
      userPinned: userPinned,
      userConfirmed: userConfirmed,
    );
    if (updated != null) {
      await adaptiveStore.markKnowledgeDirty(
        scope: updated.scope,
        assistantId: updated.assistantId,
      );
    }
    await _refreshAfterWrite();
    return updated;
  }

  Future<bool> archive(String id) async {
    final prior = await chatRepository.memoriesByIds([id]);
    final ok = await repository.archive(id);
    if (ok) {
      await adaptiveStore.pruneMemoryReferences({id});
      if (prior.isNotEmpty) {
        await adaptiveStore.markKnowledgeDirty(
          scope: prior.first.scope,
          assistantId: prior.first.assistantId,
        );
      }
    }
    await _refreshAfterWrite();
    return ok;
  }

  Future<bool> restore(String id) async {
    final ok = await repository.restore(id);
    if (ok) {
      final restored = await chatRepository.memoriesByIds([id]);
      if (restored.isNotEmpty) {
        await adaptiveStore.markKnowledgeDirty(
          scope: restored.first.scope,
          assistantId: restored.first.assistantId,
        );
      }
    }
    await _refreshAfterWrite();
    return ok;
  }

  Future<bool> hardDelete(String id) async {
    final prior = await chatRepository.memoriesByIds([id]);
    final ok = await repository.hardDelete(id);
    if (ok) {
      await adaptiveStore.pruneMemoryReferences({id});
      if (prior.isNotEmpty) {
        await adaptiveStore.markKnowledgeDirty(
          scope: prior.first.scope,
          assistantId: prior.first.assistantId,
        );
      }
    }
    await _refreshAfterWrite();
    return ok;
  }

  Future<int> hardDeleteMany(List<String> ids) async {
    final prior = await chatRepository.memoriesByIds(ids);
    final count = await repository.hardDeleteMany(ids);
    if (count > 0) {
      await adaptiveStore.pruneMemoryReferences(ids.toSet());
      final touched = <({MemoryScope scope, String? assistantId})>{
        for (final e in prior) (scope: e.scope, assistantId: e.assistantId),
      };
      for (final target in touched) {
        await adaptiveStore.markKnowledgeDirty(
          scope: target.scope,
          assistantId: target.assistantId,
        );
      }
    }
    await _refreshAfterWrite();
    return count;
  }

  Future<int> clearAllAutoMemories({
    MemoryScope? scope,
    String? assistantId,
  }) async {
    final all = await repository.readAll();
    final targetIds = <String>[
      for (final e in all)
        if (!e.isProtected &&
            (scope == null || e.scope == scope) &&
            (scope != MemoryScope.assistant || e.assistantId == assistantId))
          e.id,
    ];
    if (targetIds.isEmpty) return 0;
    return hardDeleteMany(targetIds);
  }

  Future<void> linkBidirectional(String a, String b) async {
    await repository.linkBidirectional(a, b);
    await _refreshAfterWrite();
  }

  Future<int> deleteOrphanAssistantMemories() async {
    final count = await repository.deleteOrphanAssistantMemories();
    await _refreshAfterWrite();
    return count;
  }

  Future<void> putProfileField(
    String key,
    String value,
    MemorySource source,
  ) async {
    await adaptiveStore.unmarkProfileKeyCleared(key);
    await repository.putProfileField(key, value, source);
    await _refreshAfterWrite();
  }

  Future<bool> removeProfileField(String key) async {
    final ok = await repository.removeProfileField(key);
    if (ok) {
      await adaptiveStore.markProfileKeyCleared(key);
    }
    await _refreshAfterWrite();
    return ok;
  }

  Future<bool> dismissRecentActivity(String conversationId) async {
    final changed = await adaptiveStore.dismissActivity(conversationId);
    if (changed) await _refreshAfterWrite();
    return changed;
  }

  Future<UserKnowledgeSnapshot> rejectKnowledgeClaim({
    required MemoryScope scope,
    String? assistantId,
    required String claimId,
    String? correctionText,
  }) async {
    final engine =
        consolidator ??
        MemoryConsolidator(
          repository: repository,
          chatRepository: chatRepository,
          adaptiveStore: adaptiveStore,
          settings: () => throw StateError('settings unavailable'),
        );
    final updated = await engine.rejectClaim(
      scope: scope,
      assistantId: assistantId,
      claimId: claimId,
      correctionText: correctionText,
    );
    await _refreshAfterWrite();
    return updated;
  }

  Future<UserKnowledgeSnapshot> deleteKnowledgeClaim({
    required MemoryScope scope,
    String? assistantId,
    required String claimId,
  }) async {
    final engine =
        consolidator ??
        MemoryConsolidator(
          repository: repository,
          chatRepository: chatRepository,
          adaptiveStore: adaptiveStore,
          settings: () => throw StateError('settings unavailable'),
        );
    final updated = await engine.deleteClaim(
      scope: scope,
      assistantId: assistantId,
      claimId: claimId,
    );
    await _refreshAfterWrite();
    return updated;
  }

  Future<ConsolidateResult?> consolidateKnowledge({
    required MemoryScope scope,
    String? assistantId,
    ConsolidateMode mode = ConsolidateMode.incremental,
    bool force = true,
  }) async {
    final engine = consolidator;
    if (engine == null) return null;
    final result = await engine.consolidate(
      scope: scope,
      assistantId: assistantId,
      mode: mode,
      force: force,
    );
    await _refreshAfterWrite();
    return result;
  }

  Future<int> dismissAllRecentActivities({String? assistantId}) async {
    final targets = _recentActivities
        .where(
          (a) =>
              !a.dismissed &&
              (assistantId == null || a.assistantId == assistantId),
        )
        .toList(growable: false);
    if (targets.isEmpty) return 0;
    var count = 0;
    for (final item in targets) {
      if (await adaptiveStore.dismissActivity(item.conversationId)) {
        count++;
      }
    }
    if (count > 0) await _refreshAfterWrite();
    return count;
  }

  Future<void> _refreshAfterWrite() => reloadCurrentScope();

  static bool _isVisible(MemoryEntry entry, String? assistantId) {
    if (entry.scope == MemoryScope.global) return true;
    if (assistantId == null) return false;
    return entry.assistantId == assistantId;
  }
}
