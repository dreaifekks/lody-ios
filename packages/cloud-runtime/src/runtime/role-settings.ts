import { Flock } from '@loro-dev/flock-wasm/base64';
import type {
  AgentRoleItem,
  AgentRoleRequest,
  AgentRoleSnapshot,
  RoleAgent,
  RoleTarget,
} from '../models/agent-roles';
import {
  DEFAULT_ROLE_EMOJI,
  readRole,
  roleEmoji,
  readableRole,
  record,
  resolveCanonicalAgentRoleRunConfig,
  roleRunConfig,
  roleSlug,
  type RoleRunConfig,
} from '../protocol/agent-roles';
import { encodeFrame } from '../frames';
import { forgetSettings, openSettings } from './settings';
import { creationOptions, readRoleTargetCapability } from './create-session';
import { clientFor } from './session';

type TargetChange = NonNullable<
  Extract<AgentRoleRequest, { action: 'save' }>['targetChanges']
>[number];

function hasMachineMemory(
  machines: Map<string, Flock>,
  machineId: string,
  memory: unknown,
): boolean {
  if (
    !record(memory) ||
    typeof memory.providerId !== 'string' ||
    typeof memory.memoryId !== 'string'
  )
    return false;
  const providerId = memory.providerId.trim();
  const memoryId = memory.memoryId.trim();
  if (!providerId || !memoryId) return false;
  const stored = machines.get(machineId)?.get(['memory', providerId, memoryId]);
  return (
    record(stored) &&
    stored.machineId === machineId &&
    stored.providerId === providerId &&
    stored.memoryId === memoryId &&
    typeof stored.name === 'string' &&
    !!stored.name.trim()
  );
}

function machineNameFor(meta: Flock, machineId: string): string | undefined {
  const direct = meta.get(['m', `machine-${machineId}`, 'name']);
  if (typeof direct === 'string' && direct) return direct;
  const entry = meta.get(['m', `machine-${machineId}`]);
  if (record(entry) && typeof entry.name === 'string' && entry.name)
    return entry.name;
  return undefined;
}

function changeRoleTargets(
  value: Record<string, unknown>,
  targets: RoleTarget[],
  changes: TargetChange[],
  agents: RoleAgent[],
  machines: Map<string, Flock>,
) {
  const changesByMachine = new Map<string, TargetChange>();
  const sources = new Set<string>();
  for (const change of changes) {
    const original = targets.find(
      (target) => target.machineId === change.fromMachineId,
    );
    if (!original || sources.has(change.fromMachineId))
      throw new Error('role_invalid');
    sources.add(change.fromMachineId);
    if (
      original.machineId === change.machineId &&
      original.agentConfigId === change.agentConfigId
    )
      continue;
    if (
      !agents.some(
        (agent) =>
          agent.machineId === change.machineId &&
          agent.id === change.agentConfigId,
      )
    )
      throw new Error('role_target_unavailable');
    changesByMachine.set(change.fromMachineId, change);
  }
  if (!changesByMachine.size) return false;

  const expected = new Map(
    targets.map((target) => {
      const destination = changesByMachine.get(target.machineId) ?? target;
      return [destination.machineId, destination.agentConfigId];
    }),
  );
  if (expected.size !== targets.length) throw new Error('role_invalid');

  const seenSources = new Set<string>();
  const rewrite = (target: unknown) => {
    if (!record(target) || typeof target.machineId !== 'string') return target;
    const machineId = target.machineId;
    seenSources.add(machineId);
    const change = changesByMachine.get(machineId);
    if (!change) return target;
    const rawMemory = record(target.runConfig)
      ? target.runConfig.memory
      : undefined;
    // Memory associations belong to a machine: preserve on the same machine,
    // and across machines only when the destination has the same association.
    const keepMemory =
      rawMemory !== undefined &&
      (change.machineId === machineId ||
        hasMachineMemory(machines, change.machineId, rawMemory));
    return {
      ...target,
      machineId: change.machineId,
      agentConfigId: change.agentConfigId,
      runConfig: keepMemory ? { memory: rawMemory } : {},
    };
  };

  if (value.v === 2 && Array.isArray(value.targets)) {
    const next: unknown[] = [];
    for (const target of value.targets) {
      if (
        record(target) &&
        typeof target.machineId === 'string' &&
        seenSources.has(target.machineId)
      )
        continue;
      next.push(rewrite(target));
    }
    value.targets = next;
  } else {
    Object.assign(value, rewrite(value));
    if (Array.isArray(value.additionalTargets)) {
      const next: unknown[] = [];
      for (const target of value.additionalTargets) {
        if (
          record(target) &&
          typeof target.machineId === 'string' &&
          seenSources.has(target.machineId)
        )
          continue;
        next.push(rewrite(target));
      }
      if (next.length) value.additionalTargets = next;
      else delete value.additionalTargets;
    }
  }
  const updated = readRole(value, value.id)?.targets;
  if (
    updated?.length !== expected.size ||
    updated.some(
      (target) => expected.get(target.machineId) !== target.agentConfigId,
    )
  )
    throw new Error('role_invalid');
  return true;
}

export type RoleWorkspaceOptions = {
  /** Live, caught-up `${workspaceId}:wf:workspace` replica owned by the runtime watcher. */
  workspaceReplica?: () =>
    { flock: Flock; missing?: boolean; synced?: boolean } | undefined;
  /** Called after a write lands on the server with the updated Flock and whether it created the stream. */
  onWritten?: (flock: Flock, created: boolean) => void;
  /** Called when a list read finds a stream the watcher still marks as missing. */
  onStreamDiscovered?: () => void;
};

export function roleSnapshot(
  flock: Flock,
  userId: string,
  meta: Flock,
  machines: Map<string, Flock>,
): AgentRoleSnapshot {
  const agents = creationOptions(undefined, meta, machines).agents;
  const roles: AgentRoleItem[] = [];
  for (const row of flock.scan({ prefix: ['agentRole'], includeRaw: false })) {
    if (row.key.length !== 2 || row.key[0] !== 'agentRole') continue;
    const role = readRole(row.value, row.key[1]);
    if (!role || !readableRole(role, userId)) continue;
    roles.push({
      id: role.id,
      ownerUserId: role.ownerUserId,
      visibility: role.visibility,
      name: role.name,
      description: role.description ?? '',
      promptPrefix: role.promptPrefix ?? '',
      emoji: role.emoji ?? DEFAULT_ROLE_EMOJI,
      revision: role.revision,
      updatedAt: role.updatedAt,
      targets: role.targets.map((target) => {
        const agent = agents.find(
          (agent) =>
            agent.machineId === target.machineId &&
            agent.id === target.agentConfigId,
        );
        let state: AgentRoleItem['targets'][number]['state'] = 'configured';
        if (!machines.has(target.machineId)) state = 'machineUnavailable';
        else if (!agent) state = 'agentUnavailable';
        // Memory stays out of the listing; the runtime applies it when the Role runs.
        const rawPinned = roleRunConfig(target.runConfig);
        const canonical = agent
          ? resolveCanonicalAgentRoleRunConfig(rawPinned, {
              cliType: agent.cliType,
              capability: readRoleTargetCapability(
                machines.get(target.machineId),
                target.agentConfigId,
                agent,
              ),
            })
          : undefined;
        let pinned: Omit<RoleRunConfig, 'memory'>;
        if (canonical) {
          pinned = {
            ...(canonical.modelId !== undefined
              ? { modelId: canonical.modelId }
              : {}),
            ...(canonical.modeId !== undefined
              ? { modeId: canonical.modeId }
              : {}),
            ...(canonical.configOptionValues
              ? { configOptionValues: canonical.configOptionValues }
              : {}),
          };
        } else {
          const { memory: _memory, ...rest } = rawPinned;
          pinned = rest;
        }
        return {
          ...(target.id ? { id: target.id } : {}),
          machineId: target.machineId,
          agentConfigId: target.agentConfigId,
          ...(target.alias ? { alias: target.alias } : {}),
          ...(Object.keys(pinned).length ? { runConfig: pinned } : {}),
          machineName:
            agent?.machineName ??
            machineNameFor(meta, target.machineId) ??
            target.machineId,
          agentName: agent?.name ?? target.agentConfigId,
          state,
        };
      }),
    });
  }
  return {
    roles: roles.sort(
      (a, b) => a.name.localeCompare(b.name) || a.id.localeCompare(b.id),
    ),
    agents,
  };
}

export async function roleSettings(
  request: AgentRoleRequest,
  userId: string,
  meta: Flock,
  machines: Map<string, Flock>,
  grant: Parameters<typeof openSettings>[1],
  signal: AbortSignal,
  checkScope: () => void = () => {},
  options?: RoleWorkspaceOptions,
) {
  if (!userId || !['list', 'save', 'delete'].includes(request.action))
    throw new Error('role_invalid');
  checkScope();
  const synced =
    request.action === 'list' ? options?.workspaceReplica?.() : undefined;
  if (synced?.synced && !synced.missing)
    return roleSnapshot(synced.flock, userId, meta, machines);
  const stream = `${request.workspaceId}:wf:workspace`;
  let replica;
  let missing = false;
  try {
    replica = await openSettings(stream, grant, signal, {
      cached: true,
    });
    if (request.action === 'list' && synced?.missing)
      options?.onStreamDiscovered?.();
  } catch (error) {
    if (error instanceof Error && error.message === 'forbidden')
      throw new Error('role_forbidden');
    if (!(error instanceof Error) || error.message !== 'not_found') throw error;
    if (
      request.action !== 'list' &&
      (request.action !== 'save' || request.base !== null)
    )
      throw new Error('role_conflict');
    replica = {
      flock: new Flock(`lody-ios-roles-${crypto.randomUUID()}`),
      client: await clientFor(stream, grant),
    };
    missing = true;
  }
  const { flock, client } = replica;
  checkScope();
  const snapshot = () => roleSnapshot(flock, userId, meta, machines);
  const before = snapshot();
  if (request.action === 'list') return before;
  const base = request.base;
  const id = request.action === 'save' ? request.id : base?.id;
  if (
    typeof id !== 'string' ||
    !id ||
    /[\s@\x00-\x1f\x7f]/.test(id) ||
    id.length > 4096
  )
    throw new Error('role_invalid');
  const key = ['agentRole', id];
  const raw = flock.get(key);
  const current = before.roles.find((role) => role.id === id);
  if (base) {
    if (!current || current.ownerUserId !== userId || base.id !== id)
      throw new Error('role_read_only');
    const fields = [
      'name',
      'description',
      'promptPrefix',
      'visibility',
      'ownerUserId',
      'revision',
      'updatedAt',
    ] as const;
    const targets = (value: AgentRoleItem) =>
      value.targets.map((target) => [
        target.id ?? '',
        target.machineId,
        target.agentConfigId,
        target.alias ?? '',
      ]);
    if (
      !Array.isArray(base.targets) ||
      !base.targets.every(record) ||
      fields.some((field) => current[field] !== base[field]) ||
      JSON.stringify(targets(current)) !== JSON.stringify(targets(base))
    )
      throw new Error('role_conflict');
  } else if (raw !== undefined) throw new Error('role_conflict');
  const version = flock.version();
  if (request.action === 'delete') {
    if (!base) throw new Error('role_invalid');
    flock.delete(key);
  } else {
    const fields = request.fields;
    if (
      !record(fields) ||
      typeof fields.name !== 'string' ||
      !roleSlug(fields.name) ||
      Array.from(fields.name.trim()).length > 60 ||
      /[\x00-\x1f\x7f]/.test(fields.name) ||
      typeof fields.description !== 'string' ||
      Array.from(fields.description).length > 140 ||
      typeof fields.promptPrefix !== 'string' ||
      fields.promptPrefix.length > 32000 ||
      fields.promptPrefix.includes('\0') ||
      !['private', 'workspace'].includes(fields.visibility) ||
      (fields.emoji !== undefined &&
        (typeof fields.emoji !== 'string' ||
          !roleEmoji(fields.emoji) ||
          Array.from(fields.emoji).length > 8))
    )
      throw new Error('role_invalid');
    const slug = roleSlug(fields.name);
    if (
      before.roles.some(
        (role) =>
          role.id !== id &&
          [role.name, ...role.targets.map((t) => t.alias ?? '')].some(
            (label) => roleSlug(label) === slug,
          ),
      ) ||
      current?.targets.some(
        (target) => !!target.alias && roleSlug(target.alias) === slug,
      )
    )
      throw new Error('role_duplicate');
    let value: Record<string, unknown>;
    let switched = false;
    if (current && record(raw)) {
      value = { ...raw };
      switched = changeRoleTargets(
        value,
        current.targets,
        request.targetChanges ?? [],
        before.agents,
        machines,
      );
    } else {
      if (request.targetChanges?.length) throw new Error('role_invalid');
      const agent = before.agents.find(
        (agent) =>
          agent.id === request.target?.agentConfigId &&
          agent.machineId === request.target?.machineId,
      );
      if (!agent) throw new Error('role_target_unavailable');
      value = {
        v: 1,
        id,
        ownerUserId: userId,
        createdAt: Date.now(),
        machineId: agent.machineId,
        agentConfigId: agent.id,
        runConfig: {},
      };
    }
    const name = fields.name.trim(),
      description = fields.description,
      promptPrefix = fields.promptPrefix.trim(),
      emoji = fields.emoji === undefined ? undefined : roleEmoji(fields.emoji);
    if (
      current &&
      !switched &&
      current.name === name &&
      current.description === description &&
      current.promptPrefix === promptPrefix &&
      current.visibility === fields.visibility &&
      (emoji === undefined || current.emoji === emoji)
    )
      return snapshot();
    Object.assign(value, {
      name,
      description,
      promptPrefix,
      visibility: fields.visibility,
      ...(emoji ? { emoji } : {}),
      revision: (current?.revision ?? 0) + 1,
      updatedAt: Date.now(),
    });
    flock.set(key, value as Parameters<Flock['set']>[1]);
  }
  flock.commit();
  signal.throwIfAborted();
  checkScope();
  let saved;
  try {
    if (missing) {
      const created = await client.create({
        contentType: 'application/octet-stream',
      });
      if (!created.ok)
        throw new Error(
          created.result.code === 'forbidden'
            ? 'role_forbidden'
            : 'role_write_unknown',
        );
      signal.throwIfAborted();
      checkScope();
    }
    saved = await client.append({
      part: {
        contentType: 'application/octet-stream',
        body: encodeFrame(
          new TextEncoder().encode(JSON.stringify(flock.exportJson(version))),
        ),
      },
    });
  } catch (error) {
    if (error instanceof Error && error.message === 'role_forbidden')
      throw error;
    throw new Error('role_write_unknown');
  }
  if (!saved.ok)
    throw new Error(
      saved.result.code === 'forbidden'
        ? 'role_forbidden'
        : 'role_write_unknown',
    );
  checkScope();
  forgetSettings(stream);
  options?.onWritten?.(flock, missing);
  return snapshot();
}
