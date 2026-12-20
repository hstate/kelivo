import 'package:flutter_test/flutter_test.dart';

import 'package:Kelivo/core/services/memory/memory_engine_policy.dart';

void verifyPolicy(bool condition, String name) {
  if (!condition) throw StateError('policy failed: $name');
}

void runPolicyChecks() {
  const policy = MemoryEnginePolicy();
  final now = DateTime.utc(2026, 12, 19, 0, 0);
  MemoryAccessRequest req({
    MemoryEnginePermissions? permissions,
    MemoryEnginePurpose purpose = MemoryEnginePurpose.recall,
    MemoryEngineScope scope = MemoryEngineScope.assistant,
    String? target = 'A',
    MemoryEngineStatus status = MemoryEngineStatus.active,
    MemoryEngineSourceState source = MemoryEngineSourceState.valid,
    DateTime? until,
    bool evidence = true,
    bool profile = false,
  }) => MemoryAccessRequest(
    permissions:
        permissions ??
        const MemoryEnginePermissions(
          assistantId: 'A',
          memoryEnabled: true,
          autoLearnEnabled: true,
          profileEnabled: true,
          historyEnabled: true,
          summaryEnabled: true,
          globalReadEnabled: true,
        ),
    purpose: purpose,
    scope: scope,
    targetAssistantId: target,
    status: status,
    sourceState: source,
    now: now,
    validUntil: until,
    evidenceKnown: evidence,
    profileDerived: profile,
  );

  verifyPolicy(policy.evaluate(req()).allowed, 'baseline allow');
  verifyPolicy(
    policy
            .evaluate(
              req(
                permissions: const MemoryEnginePermissions(
                  assistantId: 'A',
                  memoryEnabled: true,
                  temporary: true,
                ),
              ),
            )
            .reason ==
        'temporary',
    'temporary denies reads and tools',
  );
  verifyPolicy(
    policy
            .evaluate(
              req(permissions: const MemoryEnginePermissions(assistantId: 'A')),
            )
            .reason ==
        'memory_disabled',
    'memory disabled',
  );
  verifyPolicy(
    policy
            .evaluate(
              req(
                purpose: MemoryEnginePurpose.writer,
                permissions: const MemoryEnginePermissions(
                  assistantId: 'A',
                  memoryEnabled: true,
                ),
              ),
            )
            .reason ==
        'auto_learning_disabled',
    'auto off blocks writer but not reads',
  );
  verifyPolicy(
    policy
        .evaluate(
          req(
            permissions: const MemoryEnginePermissions(
              assistantId: 'A',
              memoryEnabled: true,
              autoLearnEnabled: true,
            ),
            purpose: MemoryEnginePurpose.preview,
          ),
        )
        .allowed,
    'auto off does not block preview',
  );
  verifyPolicy(
    policy
            .evaluate(
              req(
                profile: true,
                permissions: const MemoryEnginePermissions(
                  assistantId: 'A',
                  memoryEnabled: true,
                ),
              ),
            )
            .reason ==
        'profile_disabled',
    'profile disabled blocks derived data',
  );
  verifyPolicy(
    policy
            .evaluate(
              req(
                purpose: MemoryEnginePurpose.historySearch,
                permissions: const MemoryEnginePermissions(
                  assistantId: 'A',
                  memoryEnabled: true,
                ),
              ),
            )
            .reason ==
        'history_disabled',
    'history disabled blocks history search',
  );
  verifyPolicy(
    policy
            .evaluate(
              req(
                purpose: MemoryEnginePurpose.compression,
                permissions: const MemoryEnginePermissions(
                  assistantId: 'A',
                  memoryEnabled: true,
                ),
              ),
            )
            .reason ==
        'summary_disabled',
    'summary disabled blocks compression use',
  );
  verifyPolicy(
    policy
            .evaluate(
              req(
                scope: MemoryEngineScope.global,
                target: null,
                permissions: const MemoryEnginePermissions(
                  assistantId: 'A',
                  memoryEnabled: true,
                ),
              ),
            )
            .reason ==
        'global_read_denied',
    'global needs explicit read authorization',
  );
  verifyPolicy(
    policy.evaluate(req(target: 'B')).reason == 'owner_mismatch',
    'assistant cannot read B',
  );
  verifyPolicy(
    policy
            .evaluate(
              req(
                purpose: MemoryEnginePurpose.toolWrite,
                scope: MemoryEngineScope.global,
                target: null,
              ),
            )
            .reason ==
        'global_write_denied',
    'global read does not authorize global writes',
  );
  verifyPolicy(
    policy
        .evaluate(
          req(
            purpose: MemoryEnginePurpose.toolWrite,
            scope: MemoryEngineScope.global,
            target: null,
            permissions: const MemoryEnginePermissions(
              assistantId: 'A',
              memoryEnabled: true,
              globalReadEnabled: true,
              globalWriteEnabled: true,
            ),
          ),
        )
        .allowed,
    'explicit global write permission allows global writes',
  );
  for (final status in [
    MemoryEngineStatus.deleted,
    MemoryEngineStatus.corrected,
    MemoryEngineStatus.forgotten,
    MemoryEngineStatus.pending,
    MemoryEngineStatus.legacy,
  ]) {
    verifyPolicy(
      !policy.evaluate(req(status: status)).usable,
      'status ${status.name} is unreadable',
    );
  }
  verifyPolicy(
    policy.evaluate(req(until: now)).reason == 'expired',
    'exact expiry denies',
  );
  verifyPolicy(
    policy
        .evaluate(req(until: now.add(const Duration(microseconds: 1))))
        .allowed,
    'one microsecond before expiry allowed',
  );
  verifyPolicy(
    policy.evaluate(req(source: MemoryEngineSourceState.missing)).reason ==
        'source_missing',
    'missing source',
  );
  verifyPolicy(
    policy.evaluate(req(source: MemoryEngineSourceState.changed)).reason ==
        'source_changed',
    'changed source',
  );
  verifyPolicy(
    policy.evaluate(req(source: MemoryEngineSourceState.excluded)).reason ==
        'source_excluded',
    'excluded source',
  );
  const noMemory = MemoryEnginePermissions(
    assistantId: 'A',
    memoryEnabled: false,
    historyEnabled: true,
    summaryEnabled: true,
    profileEnabled: true,
  );
  verifyPolicy(
    policy
        .evaluate(
          req(
            purpose: MemoryEnginePurpose.historySearch,
            permissions: noMemory,
          ),
        )
        .allowed,
    'history search remains independent when long-term memory is off',
  );
  verifyPolicy(
    policy
        .evaluate(
          req(purpose: MemoryEnginePurpose.compression, permissions: noMemory),
        )
        .allowed,
    'summary channel remains independent when memory is off',
  );
  verifyPolicy(
    policy.evaluate(req(profile: true, permissions: noMemory)).allowed,
    'profile channel remains independent when memory is off',
  );
  verifyPolicy(
    !policy.evaluate(req(permissions: noMemory)).allowed,
    'long-term recall still off in the reverse combination',
  );
  final unknown = policy.evaluate(req(source: MemoryEngineSourceState.unknown));
  verifyPolicy(
    unknown.kind == MemoryAccessKind.unknown && !unknown.usable,
    'unknown never usable',
  );
  final evidenceUnknown = policy.evaluate(req(evidence: false));
  verifyPolicy(
    evidenceUnknown.kind == MemoryAccessKind.unknown && !evidenceUnknown.usable,
    'unknown evidence never usable',
  );
}

void main() {
  test('Memory engine authorization policy', runPolicyChecks);
}
