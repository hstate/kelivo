import 'dart:convert';
import 'dart:math';

import '../models/adaptive_memory.dart';
import '../models/memory_entry.dart';
import '../models/mcp_presentation.dart';
import '../models/world_book_grouping.dart';
import 'business_data.dart';
import 'business_repository.dart';
import 'business_settings_router.dart';

final class BusinessSettingsMerger {
  BusinessSettingsMerger._();

  static const _activeIdsByAssistantKey =
      'instruction_injections_active_ids_by_assistant_v1';
  static const _asrServicesKey = 'asr_services_v1';
  static const _providerOrderKey = 'providers_order_v1';
  static const _pinnedModelsKey = 'pinned_models_v1';
  static const _relationshipMapKeys = <String>{
    'provider_group_map_v1',
    'provider_group_collapsed_v1',
    'assistant_tag_map_v1',
    'assistant_tag_collapsed_v1',
  };

  static Map<String, Object> merge(
    Map<String, Object?> existing,
    Map<String, Object?> incoming, {
    bool preserveExplicitEmptyInstructionList = false,
  }) {
    final existingSnapshot = BusinessSettingsRouter.normalizeAndRoute(existing);
    if (incoming.containsKey(_pinnedModelsKey) &&
        existing.containsKey(_pinnedModelsKey) &&
        !existingSnapshot.preferences.containsKey(_pinnedModelsKey)) {
      throw const FormatException(_pinnedModelsKey);
    }
    final incomingSnapshot = BusinessSettingsRouter.normalizeAndRoute(
      incoming,
      preserveExplicitEmptyInstructionList:
          preserveExplicitEmptyInstructionList,
    );
    return BusinessSettingsRouter.exportSnapshot(
      mergeSnapshots(
        existingSnapshot,
        incomingSnapshot,
        incomingKeys: incoming.keys.toSet(),
      ),
    );
  }

  static BusinessSnapshot mergeSnapshots(
    BusinessSnapshot existing,
    BusinessSnapshot incoming, {
    required Set<String> incomingKeys,
  }) {
    final effectiveIncomingKeys = <String>{...incomingKeys};
    if (incoming.preferences.containsKey(_activeIdsByAssistantKey)) {
      effectiveIncomingKeys.add(_activeIdsByAssistantKey);
    }

    final entities = <BusinessEntityKind, List<BusinessEntityValue>>{
      for (final kind in BusinessEntityKind.values)
        kind: existing.entities[kind]!,
    };
    for (final kind in BusinessEntityKind.values) {
      if (!effectiveIncomingKeys.contains(kind.sourceKey)) continue;
      final localRows = existing.entities[kind]!;
      final importedRows = incoming.entities[kind]!;
      entities[kind] = switch (kind) {
        BusinessEntityKind.assistant => _mergeAssistants(
          localRows,
          importedRows,
        ),
        BusinessEntityKind.provider => _mergeProviders(
          localRows,
          importedRows,
          preferIncomingOrder: effectiveIncomingKeys.contains(
            _providerOrderKey,
          ),
        ),
        BusinessEntityKind.providerGroup ||
        BusinessEntityKind.mcpServer ||
        BusinessEntityKind.assistantTag => _mergeEntityRowsById(
          localRows,
          importedRows,
        ),
        BusinessEntityKind.assistantMemory => _mergeAssistantMemories(
          localRows,
          importedRows,
        ),
        BusinessEntityKind.memoryEntry => _mergeMemoryEntries(
          localRows,
          importedRows,
        ),
        // Incoming memory ids may be remapped by _mergeMemoryEntries. Never
        // attach imported conclusions/checkpoints to coincidentally equal ids
        // or resume a paid task solely because a settings backup was merged.
        BusinessEntityKind.memoryKnowledge ||
        BusinessEntityKind.memoryForgetIntent ||
        BusinessEntityKind.memoryPendingFact ||
        BusinessEntityKind.memoryJob => localRows,
        BusinessEntityKind.memoryActivity => _mergeActivityExclusions(
          localRows,
          importedRows,
        ),
        BusinessEntityKind.memoryForgetPolicy => _mergeForgetPolicies(
          localRows,
          importedRows,
        ),
        BusinessEntityKind.userProfileField => _mergeProfileFields(
          localRows,
          importedRows,
        ),
        _ => _mergeEntityRowsById(localRows, importedRows),
      };
    }
    _enforceMemoryExclusions(entities);
    if (effectiveIncomingKeys.contains(_providerOrderKey) &&
        !effectiveIncomingKeys.contains(
          BusinessEntityKind.provider.sourceKey,
        )) {
      entities[BusinessEntityKind.provider] = _mergeProviders(
        existing.entities[BusinessEntityKind.provider]!,
        incoming.entities[BusinessEntityKind.provider]!,
        preferIncomingOrder: true,
      );
    }

    final preferences = Map<String, Object>.from(existing.preferences);
    for (final key in effectiveIncomingKeys) {
      final disposition = BusinessKeyRegistry.classify(key);
      if (disposition == BusinessKeyDisposition.entity ||
          disposition == BusinessKeyDisposition.providerOrder ||
          disposition == BusinessKeyDisposition.localOnly ||
          disposition == BusinessKeyDisposition.discarded) {
        continue;
      }
      final imported = incoming.preferences[key];
      if (imported == null) {
        if (key == _pinnedModelsKey) throw FormatException(key);
        continue;
      }
      if (key == 'mcp_presentation_v1') {
        preferences[key] = _mergeMcpPresentation(
          preferences[key] as String?,
          imported as String,
          existingServerIds: existing.entities[BusinessEntityKind.mcpServer]!
              .map((row) => row.id)
              .toSet(),
          mergedServerIds: entities[BusinessEntityKind.mcpServer]!
              .map((row) => row.id)
              .toSet(),
        );
      } else if (key == WorldBookGrouping.preferenceKey) {
        preferences[key] = _mergeWorldBookGrouping(
          preferences[key],
          imported,
          localBookIds: existing.entities[BusinessEntityKind.worldBook]!
              .map((row) => row.id)
              .toSet(),
          mergedBookIds: entities[BusinessEntityKind.worldBook]!
              .map((row) => row.id)
              .toSet(),
        );
      } else if (key == BusinessKeyRegistry.modelSelectorCollapsedGroupsKey &&
          imported is List) {
        final local = preferences[key];
        const kind = BusinessEntityKind.provider;
        // An existing layout owns Favorites ('') and every local provider,
        // including expanded groups which have no entry in the stored list.
        final localGroups = local is List
            ? {'', for (final row in existing.entities[kind]!) row.id}
            : const <String>{};
        final mergedGroups = {'', for (final row in entities[kind]!) row.id};
        preferences[key] = <String>{
          if (local is List)
            ...local.whereType<String>().where(localGroups.contains),
          for (final id in imported.whereType<String>())
            if (!localGroups.contains(id) && mergedGroups.contains(id)) id,
        }.toList();
      } else if (key == _pinnedModelsKey) {
        preferences[key] = _mergeStringLists(
          existing.preferences.containsKey(key)
              ? preferences[key]
              : const <String>[],
          imported,
          key,
        );
      } else if (key == _asrServicesKey || key == 'environment_variables_v1') {
        preferences[key] = _mergeJsonObjectListsByIdPreferExisting(
          preferences[key] as String?,
          imported as String,
          key,
          identityKey: key == 'environment_variables_v1' ? 'name' : 'id',
        );
      } else if (_relationshipMapKeys.contains(key)) {
        preferences[key] = _mergeJsonMapsPreferExisting(
          preferences[key] as String?,
          imported as String,
        );
      } else {
        preferences.putIfAbsent(key, () => imported);
      }
    }

    return BusinessSnapshot(entities: entities, preferences: preferences);
  }

  static String _mergeMcpPresentation(
    String? localJson,
    String importedJson, {
    required Set<String> existingServerIds,
    required Set<String> mergedServerIds,
  }) {
    McpPresentation decode(String raw) => McpPresentation.fromJson(
      (jsonDecode(raw) as Map).cast<String, dynamic>(),
    );
    final local = localJson == null ? McpPresentation() : decode(localJson);
    final imported = decode(importedJson);
    final localGroupIds = local.groups.map((group) => group.id).toSet();
    return jsonEncode(
      McpPresentation(
        groups: [
          ...local.groups,
          ...imported.groups.where(
            (group) => !localGroupIds.contains(group.id),
          ),
        ],
        servers: {
          for (final entry in imported.servers.entries)
            if (mergedServerIds.contains(entry.key)) entry.key: entry.value,
          // A removed server's historical metadata must not override a newly
          // imported server reusing that ID. Explicit local resets still win.
          for (final entry in local.servers.entries)
            if (existingServerIds.contains(entry.key) &&
                mergedServerIds.contains(entry.key))
              entry.key: entry.value,
        },
        collapsed: {
          ...local.collapsed,
          for (final id in imported.collapsed)
            if (!localGroupIds.contains(id) &&
                (id != '__ungrouped__' || localJson == null))
              id,
        },
      ).toJson(),
    );
  }

  static String _mergeWorldBookGrouping(
    Object? localValue,
    Object importedValue, {
    required Set<String> localBookIds,
    required Set<String> mergedBookIds,
  }) {
    final local = WorldBookGrouping.decode(localValue);
    final imported = WorldBookGrouping.decode(importedValue);
    final names = Map<String, String>.of(local.names);
    final usedNames = names.values
        .map((name) => name.trim().toLowerCase())
        .toSet();
    for (final group in imported.names.entries) {
      if (names.containsKey(group.key)) continue;
      final name = group.value.trim();
      var distinctName = name;
      for (
        var suffix = 2;
        !usedNames.add(distinctName.toLowerCase());
        suffix++
      ) {
        distinctName = '$name ($suffix)';
      }
      names[group.key] = distinctName;
    }

    // World Book rows merge local-first, including books kept ungrouped here.
    return WorldBookGrouping(
      names: names,
      memberships: {
        for (final entry in local.memberships.entries)
          if (localBookIds.contains(entry.key)) entry.key: entry.value,
        for (final entry in imported.memberships.entries)
          if (mergedBookIds.contains(entry.key) &&
              !localBookIds.contains(entry.key))
            entry.key: entry.value,
      },
    ).encode();
  }

  static List<BusinessEntityValue> _mergeAssistants(
    List<BusinessEntityValue> existing,
    List<BusinessEntityValue> incoming,
  ) {
    final mergedRows = <BusinessEntityValue>[];
    final indexById = <String, int>{};
    for (final row in _orderedRows(existing)) {
      if (indexById.containsKey(row.id)) continue;
      indexById[row.id] = mergedRows.length;
      mergedRows.add(row);
    }
    for (final row in _orderedRows(incoming)) {
      final localIndex = indexById[row.id];
      if (localIndex == null) {
        indexById[row.id] = mergedRows.length;
        mergedRows.add(row);
        continue;
      }
      final localRow = mergedRows[localIndex];
      final local = _jsonMap(localRow.payload, 'assistants_v1');
      final assistant = _jsonMap(row.payload, 'assistants_v1');
      final merged = <String, dynamic>{...local, ...assistant};
      _preserveLocalAsset(local, assistant, merged, 'avatar');
      _preserveLocalAsset(local, assistant, merged, 'background');
      mergedRows[localIndex] = localRow.copyWith(payload: jsonEncode(merged));
    }
    return _assignSortOrders(mergedRows);
  }

  static void _preserveLocalAsset(
    Map<String, dynamic> local,
    Map<String, dynamic> incoming,
    Map<String, dynamic> merged,
    String key,
  ) {
    final localValue = (local[key] ?? '').toString();
    if (localValue.trim().isNotEmpty) {
      merged[key] = localValue;
      return;
    }
    final incomingValue = incoming[key]?.toString();
    merged[key] = incomingValue == null || incomingValue.trim().isEmpty
        ? null
        : incomingValue;
  }

  static List<BusinessEntityValue> _mergeProviders(
    List<BusinessEntityValue> existing,
    List<BusinessEntityValue> incoming, {
    required bool preferIncomingOrder,
  }) {
    final localRows = _orderedRows(existing);
    final importedRows = _orderedRows(incoming);
    final selected = <String, BusinessEntityValue>{
      for (final row in localRows) row.id: row,
    };
    for (final row in importedRows) {
      final local = selected[row.id];
      if (BusinessSettingsRouter.isProviderOrderOnlyRow(row) &&
          local != null &&
          !BusinessSettingsRouter.isProviderOrderOnlyRow(local)) {
        continue;
      }
      selected[row.id] = row;
    }
    final orderedIds = <String>[];
    final seen = <String>{};
    final primary = preferIncomingOrder ? importedRows : localRows;
    final secondary = preferIncomingOrder ? localRows : importedRows;
    for (final row in <BusinessEntityValue>[...primary, ...secondary]) {
      if (seen.add(row.id)) orderedIds.add(row.id);
    }
    return _assignSortOrders([for (final id in orderedIds) selected[id]!]);
  }

  static List<String> _mergeStringLists(
    Object? existing,
    Object imported,
    String key,
  ) {
    if (existing is! List || existing.any((item) => item is! String)) {
      throw FormatException(key);
    }
    if (imported is! List || imported.any((item) => item is! String)) {
      throw FormatException(key);
    }
    final seen = <String>{};
    return [
      for (final value in <String>[
        ...existing.cast<String>(),
        ...imported.cast<String>(),
      ])
        if (seen.add(value)) value,
    ];
  }

  /// Local/imported exclusions remain authoritative when a backup contains old
  /// facts. Removing them here also prevents an invalid fact blocking every
  /// subsequent consolidation merely because its evidence was excluded.
  static void _enforceMemoryExclusions(
    Map<BusinessEntityKind, List<BusinessEntityValue>> entities,
  ) {
    final policies = [
      for (final row in entities[BusinessEntityKind.memoryForgetPolicy]!)
        MemoryForgetPolicy.fromJson(
          _jsonMap(row.payload, 'memory_forget_policy_v1'),
        ),
    ];
    if (policies.isEmpty) return;
    final removed = <String>{};
    final retained = <BusinessEntityValue>[];
    for (final row in entities[BusinessEntityKind.memoryEntry]!) {
      final entry = MemoryEntry.fromPayload(
        _jsonMap(row.payload, 'memory_entries_v1'),
      );
      if (entry.metadata.evidence.any(
        (source) => policies.any((policy) => policy.excludes(source)),
      )) {
        removed.add(entry.id);
      } else {
        retained.add(row);
      }
    }
    final known = retained.map((row) => row.id).toSet();
    entities[BusinessEntityKind.memoryEntry] = _assignSortOrders([
      for (final row in retained)
        row.copyWith(
          payload: jsonEncode({
            ..._jsonMap(row.payload, 'memory_entries_v1'),
            'relatedIds': [
              for (final id in MemoryEntry.fromPayload(
                _jsonMap(row.payload, 'memory_entries_v1'),
              ).relatedIds)
                if (known.contains(id)) id,
            ],
          }),
        ),
    ]);
    entities[BusinessEntityKind.memoryKnowledge] = [
      for (final row in entities[BusinessEntityKind.memoryKnowledge]!)
        row.copyWith(
          payload: jsonEncode({
            ..._jsonMap(row.payload, 'memory_knowledge_v1'),
            'isStale':
                removed.isNotEmpty ||
                _jsonMap(row.payload, 'memory_knowledge_v1')['isStale'] == true,
            'claims': [
              for (final claim in UserKnowledgeSnapshot.fromJson(
                _jsonMap(row.payload, 'memory_knowledge_v1'),
              ).claims)
                if (claim.sourceRevisions.keys.every(known.contains))
                  claim.toJson(),
            ],
          }),
        ),
    ];
    entities[BusinessEntityKind.memoryJob] = [
      for (final row in entities[BusinessEntityKind.memoryJob]!)
        _invalidateExcludedCheckpoint(row, removedFacts: removed.isNotEmpty),
    ];
    entities[BusinessEntityKind.memoryActivity] = [
      for (final row in entities[BusinessEntityKind.memoryActivity]!)
        _excludeMergedActivity(row, policies),
    ];
  }

  /// A checkpoint can retain derived text after its original fact was already
  /// deleted. When exclusions are present, the retained fact list alone cannot
  /// prove that progress safe. Discard it conservatively before any resume.
  static BusinessEntityValue _invalidateExcludedCheckpoint(
    BusinessEntityValue row, {
    required bool removedFacts,
  }) {
    final job = MemoryJob.fromJson(_jsonMap(row.payload, 'memory_jobs_v1'));
    if (!removedFacts && job.checkpoint == null) return row;
    return row.copyWith(
      payload: jsonEncode(
        job
            .transition(
              MemoryJobState.blocked,
              DateTime.now().toUtc(),
              errorCode: 'source_excluded',
              discardProgress: true,
            )
            .toJson(),
      ),
    );
  }

  static BusinessEntityValue _excludeMergedActivity(
    BusinessEntityValue row,
    List<MemoryForgetPolicy> policies,
  ) {
    final activity = RecentActivity.fromJson(
      _jsonMap(row.payload, 'memory_activity_v1'),
    );
    final excluded =
        policies.any(
          (policy) =>
              policy.scopeKey == activity.scopeKey &&
              activity.latestUserMessageIds.any(policy.messageIds.contains),
        ) ||
        activity.sourceEvidence.any(
          (source) => policies.any((policy) => policy.excludes(source)),
        );
    if (!excluded) return row;
    return row.copyWith(
      payload: jsonEncode(
        RecentActivity(
          conversationId: activity.conversationId,
          assistantId: activity.assistantId,
          scopeKey: activity.scopeKey,
          topic: '',
          updatedAt: activity.updatedAt,
          sourceRevision: activity.sourceRevision,
          excluded: true,
        ).toJson(),
      ),
    );
  }

  /// Activity summaries are derived from the restored chat revisions. Import
  /// only reference-only exclusions; they must win over a local activity row.
  static List<BusinessEntityValue> _mergeActivityExclusions(
    List<BusinessEntityValue> existing,
    List<BusinessEntityValue> incoming,
  ) {
    final byId = {for (final row in _orderedRows(existing)) row.id: row};
    for (final row in _orderedRows(incoming)) {
      final activity = RecentActivity.fromJson(
        _jsonMap(row.payload, 'memory_activity_v1'),
      );
      if (activity.excluded) {
        byId[row.id] = row.copyWith(payload: jsonEncode(activity.toJson()));
      }
    }
    return _assignSortOrders(byId.values.toList());
  }

  /// Merge policies by scope, unioning source ids even if two copies of one
  /// policy have diverged. A backup merge must never weaken either exclusion.
  static List<BusinessEntityValue> _mergeForgetPolicies(
    List<BusinessEntityValue> existing,
    List<BusinessEntityValue> incoming,
  ) {
    final rows = <String, BusinessEntityValue>{};
    final policies = <String, MemoryForgetPolicy>{};
    for (final row in [..._orderedRows(existing), ..._orderedRows(incoming)]) {
      final policy = MemoryForgetPolicy.fromJson(
        _jsonMap(row.payload, 'memory_forget_policy_v1'),
      );
      final before = policies[policy.scopeKey];
      rows.putIfAbsent(policy.scopeKey, () => row);
      policies[policy.scopeKey] = MemoryForgetPolicy(
        id: 'excluded:${policy.scopeKey}',
        scopeKey: policy.scopeKey,
        messageIds: {...?before?.messageIds, ...policy.messageIds}.toList()
          ..sort(),
        effectiveAt:
            before == null || policy.effectiveAt.isBefore(before.effectiveAt)
            ? policy.effectiveAt
            : before.effectiveAt,
      );
    }
    return _assignSortOrders([
      for (final scope in policies.keys)
        rows[scope]!.copyWith(
          id: policies[scope]!.id,
          payload: jsonEncode(policies[scope]!.toJson()),
        ),
    ]);
  }

  static List<BusinessEntityValue> _mergeEntityRowsById(
    List<BusinessEntityValue> existing,
    List<BusinessEntityValue> incoming,
  ) {
    final merged = <BusinessEntityValue>[];
    final seen = <String>{};
    for (final row in <BusinessEntityValue>[
      ..._orderedRows(existing),
      ..._orderedRows(incoming),
    ]) {
      if (seen.add(row.id)) merged.add(row);
    }
    return _assignSortOrders(merged);
  }

  static List<BusinessEntityValue> _orderedRows(
    List<BusinessEntityValue> rows,
  ) => List<BusinessEntityValue>.of(rows)
    ..sort((left, right) {
      final byOrder = left.sortOrder.compareTo(right.sortOrder);
      return byOrder != 0 ? byOrder : left.id.compareTo(right.id);
    });

  static List<BusinessEntityValue> _assignSortOrders(
    List<BusinessEntityValue> rows,
  ) => [
    for (var index = 0; index < rows.length; index++)
      rows[index].sortOrder == index
          ? rows[index]
          : rows[index].copyWith(sortOrder: index),
  ];

  static String _mergeJsonMapsPreferExisting(
    String? existingRaw,
    String incomingRaw,
  ) {
    final existing = existingRaw == null || existingRaw.isEmpty
        ? <String, dynamic>{}
        : _jsonMap(existingRaw, 'relationship_map');
    final incoming = _jsonMap(incomingRaw, 'relationship_map');
    return jsonEncode(<String, dynamic>{...incoming, ...existing});
  }

  static String _mergeJsonObjectListsByIdPreferExisting(
    String? existingRaw,
    String incomingRaw,
    String key, {
    String identityKey = 'id',
  }) {
    List<Map<String, dynamic>> decode(String raw) {
      final decoded = jsonDecode(raw);
      if (decoded is! List || decoded.any((entry) => entry is! Map)) {
        throw FormatException(key);
      }
      return [
        for (final entry in decoded) Map<String, dynamic>.from(entry as Map),
      ];
    }

    final existing = existingRaw == null || existingRaw.isEmpty
        ? <Map<String, dynamic>>[]
        : decode(existingRaw);
    final incoming = decode(incomingRaw);
    final seenIds = <String>{
      for (final service in existing)
        if (service[identityKey] case final String id) id,
    };
    return jsonEncode([
      ...existing,
      for (final service in incoming)
        if (service[identityKey] is! String ||
            seenIds.add(service[identityKey] as String))
          service,
    ]);
  }

  static List<BusinessEntityValue> _mergeAssistantMemories(
    List<BusinessEntityValue> existing,
    List<BusinessEntityValue> incoming,
  ) {
    final merged = <BusinessEntityValue>[];
    final contentKeys = <String>{};
    final usedIds = <int>{};
    var maxId = 0;

    for (final row in _orderedRows(existing)) {
      final item = _jsonMap(row.payload, 'assistant_memories_v1');
      final id = (item['id'] as num?)?.toInt() ?? 0;
      if (id > 0) usedIds.add(id);
      if (id > maxId) maxId = id;
      final key = _memoryContentKey(item);
      if (key != null) contentKeys.add(key);
      merged.add(row);
    }
    for (final row in _orderedRows(incoming)) {
      final item = _jsonMap(row.payload, 'assistant_memories_v1');
      final contentKey = _memoryContentKey(item);
      if (contentKey != null && contentKeys.contains(contentKey)) continue;
      var id = (item['id'] as num?)?.toInt() ?? 0;
      var selected = row;
      if (id <= 0 || usedIds.contains(id)) {
        do {
          maxId++;
        } while (usedIds.contains(maxId));
        id = maxId;
        item['id'] = id;
        selected = row.copyWith(id: '$id', payload: jsonEncode(item));
      } else if (id > maxId) {
        maxId = id;
      }
      usedIds.add(id);
      if (contentKey != null) contentKeys.add(contentKey);
      merged.add(selected);
    }
    return _assignSortOrders(merged);
  }

  static String? _memoryContentKey(Map<String, dynamic> memory) {
    final assistantId = (memory['assistantId'] ?? '').toString().trim();
    final content = (memory['content'] ?? '').toString().trim();
    if (assistantId.isEmpty || content.isEmpty) return null;
    return '$assistantId\n$content';
  }

  static List<BusinessEntityValue> _mergeMemoryEntries(
    List<BusinessEntityValue> existing,
    List<BusinessEntityValue> incoming,
  ) {
    final out = <BusinessEntityValue>[];
    final indexByKey = <String, int>{};
    final seenIds = <String>{};
    final idRemap = <String, String>{};

    for (final row in _orderedRows(existing)) {
      final item = _jsonMap(row.payload, 'memory_entries_v1');
      final key = _memoryEntryDedupeKey(item);
      if (key != null) indexByKey.putIfAbsent(key, () => out.length);
      seenIds.add(row.id);
      out.add(row);
    }
    final localCount = out.length;

    for (final row in _orderedRows(incoming)) {
      final item = _jsonMap(row.payload, 'memory_entries_v1');
      final key = _memoryEntryDedupeKey(item);
      final duplicateIndex = key == null ? null : indexByKey[key];
      if (duplicateIndex != null) {
        out[duplicateIndex] = _mergeMigrationIds(out[duplicateIndex], item);
        continue;
      }

      var selected = row;
      var id = row.id;
      if (seenIds.contains(id)) {
        final newId = _newMemoryEntryId(seenIds);
        idRemap[id] = newId;
        item['id'] = newId;
        id = newId;
        selected = row.copyWith(id: newId, payload: jsonEncode(item));
      }

      if (key != null) indexByKey[key] = out.length;
      out.add(selected);
      seenIds.add(id);
    }

    // Rewrite relatedIds that pointed at remapped incoming ids. Only touch
    // rows that came from the incoming side so local payloads stay identical.
    if (idRemap.isNotEmpty) {
      for (var index = localCount; index < out.length; index++) {
        final row = out[index];
        final item = _jsonMap(row.payload, 'memory_entries_v1');
        final related = item['relatedIds'];
        if (related is! List) continue;
        final rewritten = <String>[
          for (final entry in related)
            if (entry is String) idRemap[entry] ?? entry,
        ];
        if (!_sameStringList(related, rewritten)) {
          item['relatedIds'] = rewritten;
          out[index] = row.copyWith(payload: jsonEncode(item));
        }
      }
    }

    // Drop dangling relatedIds that point at ids absent from the merge result.
    final knownIds = <String>{for (final row in out) row.id};
    for (var index = 0; index < out.length; index++) {
      final row = out[index];
      final item = _jsonMap(row.payload, 'memory_entries_v1');
      final related = item['relatedIds'];
      if (related is! List) continue;
      final filtered = <String>[
        for (final entry in related)
          if (entry is String && knownIds.contains(entry)) entry,
      ];
      if (_sameStringList(related, filtered)) continue;
      item['relatedIds'] = filtered;
      out[index] = row.copyWith(payload: jsonEncode(item));
    }

    return _assignSortOrders(out);
  }

  static BusinessEntityValue _mergeMigrationIds(
    BusinessEntityValue kept,
    Map<String, dynamic> incoming,
  ) {
    final incomingIds = incoming['migrationIds'];
    if (incomingIds is! List) return kept;

    final keptItem = _jsonMap(kept.payload, 'memory_entries_v1');
    final mergedIds = <String>[];
    final seen = <String>{};
    final keptIds = keptItem['migrationIds'];
    if (keptIds is List) {
      for (final id in keptIds) {
        if (id is String && seen.add(id)) mergedIds.add(id);
      }
    }
    var changed = false;
    for (final id in incomingIds) {
      if (id is String && seen.add(id)) {
        mergedIds.add(id);
        changed = true;
      }
    }
    if (!changed) return kept;
    keptItem['migrationIds'] = mergedIds;
    return kept.copyWith(payload: jsonEncode(keptItem));
  }

  static bool _sameStringList(List<dynamic> left, List<String> right) {
    if (left.length != right.length) return false;
    for (var i = 0; i < right.length; i++) {
      if (left[i] != right[i]) return false;
    }
    return true;
  }

  static List<BusinessEntityValue> _mergeProfileFields(
    List<BusinessEntityValue> existing,
    List<BusinessEntityValue> incoming,
  ) {
    // Local field wins by id (field key); incoming only fills gaps.
    return _mergeEntityRowsById(existing, incoming);
  }

  static String? _memoryEntryDedupeKey(Map<String, dynamic> item) {
    final scope = (item['scope'] ?? '').toString();
    final type = (item['type'] ?? '').toString();
    final content = item['content'];
    if (scope.isEmpty || type.isEmpty || content is! String) return null;
    final assistantId = (item['assistantId'] ?? '').toString();
    return '$scope\u0000$assistantId\u0000$type\u0000'
        '${BusinessRepository.normalizeMemoryContent(content)}';
  }

  static String _newMemoryEntryId(Set<String> seenIds) {
    const alphabet =
        'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789';
    final random = Random.secure();
    while (true) {
      final id =
          'mem_${List.generate(8, (_) => alphabet[random.nextInt(alphabet.length)]).join()}';
      if (seenIds.add(id)) return id;
    }
  }

  static Map<String, dynamic> _jsonMap(String raw, String key) {
    final decoded = _decode(raw, key);
    if (decoded is! Map) throw FormatException(key);
    return decoded.map((field, value) => MapEntry(field.toString(), value));
  }

  static Object? _decode(String raw, String key) {
    try {
      return jsonDecode(raw);
    } on FormatException {
      throw FormatException(key);
    }
  }
}
