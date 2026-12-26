import 'dart:convert';

import '../../database/business_data.dart';
import '../../database/business_preferences.dart';
import '../../database/chat_database_repository.dart';
import '../../models/adaptive_memory.dart';
import '../../models/memory_entry.dart';
import '../json_blob_store.dart';

/// Persistence layer for synthesized [UserKnowledgeSnapshot]s,
/// [RecentActivity] rows, cleared-profile guards, and durable local-only
/// [MemoryJob]s.
class AdaptiveMemoryStore {
  AdaptiveMemoryStore({required this.preferences, required this.chatRepository})
    : _knowledge = _UserKnowledgeStore(preferences),
      _activities = _RecentActivityStore(preferences);

  static const String clearedProfileKeysPref = 'memory_cleared_profile_keys_v1';
  static const String jobsMetaKey = 'memory_jobs_v1';

  final BusinessPreferences preferences;
  final ChatDatabaseRepository chatRepository;
  final _UserKnowledgeStore _knowledge;
  final _RecentActivityStore _activities;

  // ── UserKnowledge ──────────────────────────────────────────────────────────

  Future<List<UserKnowledgeSnapshot>> readAllKnowledge() =>
      _knowledge.readAll();

  Future<UserKnowledgeSnapshot?> readKnowledge(String scopeKey) async {
    final all = await _knowledge.readAll();
    for (final snap in all) {
      if (snap.id == scopeKey) return snap;
    }
    return null;
  }

  Future<UserKnowledgeSnapshot> readKnowledgeOrEmpty({
    required MemoryScope scope,
    String? assistantId,
  }) async {
    final key = UserKnowledgeSnapshot.scopeKeyFor(scope, assistantId);
    return await readKnowledge(key) ??
        UserKnowledgeSnapshot.empty(scope: scope, assistantId: assistantId);
  }

  Future<void> saveKnowledge(UserKnowledgeSnapshot snapshot) =>
      preferences.runExclusiveMutation(() async {
        final all = await _knowledge.readAll();
        final index = all.indexWhere((s) => s.id == snapshot.id);
        if (index == -1) {
          all.add(snapshot);
        } else {
          all[index] = snapshot;
        }
        await _knowledge.writeAll(all);
      });

  Future<void> markKnowledgeDirty({
    required MemoryScope scope,
    String? assistantId,
    int delta = 1,
  }) => preferences.runExclusiveMutation(() async {
    final key = UserKnowledgeSnapshot.scopeKeyFor(scope, assistantId);
    final all = await _knowledge.readAll();
    final index = all.indexWhere((s) => s.id == key);
    if (index == -1) {
      all.add(
        UserKnowledgeSnapshot.empty(
          scope: scope,
          assistantId: assistantId,
        ).copyWith(isStale: true, dirtyCount: delta),
      );
    } else {
      final prev = all[index];
      all[index] = prev.copyWith(
        isStale: true,
        dirtyCount: prev.dirtyCount + delta,
      );
    }
    await _knowledge.writeAll(all);
  });

  /// Immediately prune references to deleted/archived memory IDs across all
  /// knowledge snapshots without waiting for the next LLM consolidation pass.
  Future<void> pruneMemoryReferences(Set<String> removedIds) =>
      preferences.runExclusiveMutation(() async {
        if (removedIds.isEmpty) return;
        final all = await _knowledge.readAll();
        var changed = false;
        for (var i = 0; i < all.length; i++) {
          final next = all[i].withoutMemoryReferences(removedIds);
          if (!identical(next, all[i])) {
            all[i] = next;
            changed = true;
          }
        }
        if (changed) await _knowledge.writeAll(all);
      });

  Future<void> pruneConversationReferences(String conversationId) =>
      preferences.runExclusiveMutation(() async {
        final all = await _knowledge.readAll();
        var changed = false;
        for (var i = 0; i < all.length; i++) {
          final next = all[i].withoutConversationReferences(conversationId);
          if (!identical(next, all[i])) {
            all[i] = next;
            changed = true;
          }
        }
        if (changed) await _knowledge.writeAll(all);
      });

  Future<void> deleteKnowledgeForScope(String scopeKey) =>
      preferences.runExclusiveMutation(() async {
        final all = await _knowledge.readAll();
        final before = all.length;
        all.removeWhere((s) => s.id == scopeKey);
        if (all.length != before) await _knowledge.writeAll(all);
      });

  // ── RecentActivity ─────────────────────────────────────────────────────────

  Future<List<RecentActivity>> readAllActivities() => _activities.readAll();

  Future<List<RecentActivity>> readActivitiesForAssistant(
    String assistantId, {
    bool includeDismissed = false,
  }) async {
    final all = await _activities.readAll();
    return all
        .where(
          (a) =>
              a.assistantId == assistantId &&
              (includeDismissed || !a.dismissed),
        )
        .toList(growable: false)
      ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
  }

  Future<void> upsertActivity(RecentActivity activity) =>
      preferences.runExclusiveMutation(() async {
        final all = await _activities.readAll();
        final index = all.indexWhere((a) => a.id == activity.id);
        if (index == -1) {
          all.add(activity);
        } else {
          // Respect user dismissal: do not resurrect dismissed activity unless
          // caller explicitly clears dismissed.
          if (all[index].dismissed && !activity.dismissed) {
            all[index] = activity.copyWith(dismissed: true);
          } else {
            all[index] = activity;
          }
        }
        await _activities.writeAll(all);
      });

  Future<bool> dismissActivity(String conversationId) =>
      preferences.runExclusiveMutation(() async {
        final all = await _activities.readAll();
        final index = all.indexWhere((a) => a.id == conversationId);
        if (index == -1) {
          all.add(
            RecentActivity(
              conversationId: conversationId,
              assistantId: '',
              topic: '',
              updatedAt: DateTime.now().toUtc(),
              dismissed: true,
            ),
          );
          await _activities.writeAll(all);
          return true;
        }
        if (all[index].dismissed) return false;
        all[index] = all[index].copyWith(
          dismissed: true,
          updatedAt: DateTime.now().toUtc(),
        );
        await _activities.writeAll(all);
        return true;
      });

  Future<void> removeActivity(String conversationId) =>
      preferences.runExclusiveMutation(() async {
        final all = await _activities.readAll();
        final before = all.length;
        all.removeWhere((a) => a.id == conversationId);
        if (all.length != before) await _activities.writeAll(all);
      });

  // ── Cleared Profile Keys Guard ─────────────────────────────────────────────

  Future<Set<String>> readClearedProfileKeys() async {
    await preferences.load();
    final list = preferences.getStringList(clearedProfileKeysPref);
    return list == null ? const <String>{} : Set<String>.from(list);
  }

  Future<void> markProfileKeyCleared(String key) =>
      preferences.runExclusiveMutation(() async {
        final current = Set<String>.from(await readClearedProfileKeys());
        if (current.add(key)) {
          await preferences.setStringList(
            clearedProfileKeysPref,
            current.toList()..sort(),
          );
        }
      });

  Future<void> unmarkProfileKeyCleared(String key) =>
      preferences.runExclusiveMutation(() async {
        final current = Set<String>.from(await readClearedProfileKeys());
        if (current.remove(key)) {
          await preferences.setStringList(
            clearedProfileKeysPref,
            current.toList()..sort(),
          );
        }
      });

  // ── Durable Local-Only Memory Jobs (`chat_storage_meta_rows`) ──────────────

  Future<List<MemoryJob>> readJobs() async {
    final raw = await chatRepository.readStorageMeta(jobsMetaKey);
    if (raw == null || raw.isEmpty) return const <MemoryJob>[];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return const <MemoryJob>[];
      return [
        for (final item in decoded)
          if (item is Map) MemoryJob.fromPayload(item.cast<String, dynamic>()),
      ];
    } catch (_) {
      return const <MemoryJob>[];
    }
  }

  Future<void> _writeJobs(List<MemoryJob> jobs) =>
      chatRepository.writeStorageMeta(
        jobsMetaKey,
        jsonEncode(jobs.map((j) => j.toPayload()).toList(growable: false)),
      );

  /// Enqueues or refreshes a durable job, deduplicating by `(kind, conversationId|scope)`.
  Future<MemoryJob> enqueueJob(MemoryJob job) =>
      preferences.runExclusiveMutation(() async {
        final jobs = List<MemoryJob>.from(await readJobs());
        final index = jobs.indexWhere((existing) => existing.id == job.id);
        if (index == -1) {
          jobs.add(job);
          await _writeJobs(jobs);
          return job;
        }
        final prev = jobs[index];
        final merged = prev.copyWith(
          nextAttemptAt:
              job.force || job.nextAttemptAt.isBefore(prev.nextAttemptAt)
              ? job.nextAttemptAt
              : prev.nextAttemptAt,
          force: prev.force || job.force,
          attempts: job.force ? 0 : prev.attempts,
          clearLastError: job.force,
        );
        jobs[index] = merged;
        await _writeJobs(jobs);
        return merged;
      });

  Future<void> removeJob(String jobId) =>
      preferences.runExclusiveMutation(() async {
        final jobs = List<MemoryJob>.from(await readJobs());
        final before = jobs.length;
        jobs.removeWhere((j) => j.id == jobId);
        if (jobs.length != before) await _writeJobs(jobs);
      });

  Future<void> removeJobsForConversation(String conversationId) =>
      preferences.runExclusiveMutation(() async {
        final jobs = List<MemoryJob>.from(await readJobs());
        final before = jobs.length;
        jobs.removeWhere((j) => j.conversationId == conversationId);
        if (jobs.length != before) await _writeJobs(jobs);
      });

  Future<void> updateJob(MemoryJob updated) =>
      preferences.runExclusiveMutation(() async {
        final jobs = List<MemoryJob>.from(await readJobs());
        final index = jobs.indexWhere((j) => j.id == updated.id);
        if (index == -1) {
          jobs.add(updated);
        } else {
          jobs[index] = updated;
        }
        await _writeJobs(jobs);
      });

  Future<void> retryAllJobs({DateTime? now}) =>
      preferences.runExclusiveMutation(() async {
        final jobs = await readJobs();
        if (jobs.isEmpty) return;
        final at = (now ?? DateTime.now()).toUtc();
        final reset = [
          for (final job in jobs)
            job.copyWith(attempts: 0, nextAttemptAt: at, clearLastError: true),
        ];
        await _writeJobs(reset);
      });

  /// Returns the earliest eligible job at [now], prioritizing forced jobs.
  Future<MemoryJob?> nextReadyJob(DateTime now) async {
    final jobs = await readJobs();
    final utcNow = now.toUtc();
    final ready = jobs
        .where((j) => j.force || !j.nextAttemptAt.isAfter(utcNow))
        .toList();
    if (ready.isEmpty) return null;
    ready.sort((a, b) {
      if (a.force != b.force) return a.force ? -1 : 1;
      if (a.kind != b.kind) {
        return a.kind == MemoryJobKind.write ? -1 : 1;
      }
      return a.enqueuedAt.compareTo(b.enqueuedAt);
    });
    return ready.first;
  }
}

class _UserKnowledgeStore extends JsonBlobStore<UserKnowledgeSnapshot> {
  _UserKnowledgeStore(super.preferences);

  @override
  String get storageKey => BusinessEntityKind.userKnowledge.sourceKey;

  @override
  UserKnowledgeSnapshot decodeItem(Map<String, dynamic> json) =>
      UserKnowledgeSnapshot.fromPayload(json);

  @override
  Map<String, dynamic> encodeItem(UserKnowledgeSnapshot item) =>
      item.toPayload();
}

class _RecentActivityStore extends JsonBlobStore<RecentActivity> {
  _RecentActivityStore(super.preferences);

  @override
  String get storageKey => BusinessEntityKind.recentActivity.sourceKey;

  @override
  RecentActivity decodeItem(Map<String, dynamic> json) =>
      RecentActivity.fromPayload(json);

  @override
  Map<String, dynamic> encodeItem(RecentActivity item) => item.toPayload();
}
