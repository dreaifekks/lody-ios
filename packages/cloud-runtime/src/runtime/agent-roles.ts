import type { Flock } from '@loro-dev/flock-wasm/base64';
import type { MentionCatalog, MentionItem } from '../models/mentions';
import { openSettings } from './settings';
import {
  DEFAULT_ROLE_EMOJI,
  readRole,
  readableRole,
  resolveCanonicalAgentRoleRunConfig,
  roleRunConfig,
  type RoleRunConfig,
  type RoleRunConfigTarget,
} from '../protocol/agent-roles';
import type { MachinePresence } from '../models/machines';

export type WorkspaceFlockReplica = {
  flock: Pick<Flock, 'get' | 'scan'>;
  missing?: boolean;
  synced?: boolean;
};

// Shared workspace catalog owner for Role consumers. Authorization is checked
// from the synced workspace replica (or a cached incremental read); the UI
// never supplies Role instructions.
export async function workspaceRoleMentions(
  workspaceId: string,
  userId: string,
  machines: Map<string, Flock>,
  getGrant: Parameters<typeof openSettings>[1],
  getPresence: () => MachinePresence,
  machineNames: Record<string, string> | Map<string, string> = {},
  preferredMachineId?: string,
  unhealthy?: ReadonlySet<string>,
  workspaceReplica?: () => WorkspaceFlockReplica | undefined,
): Promise<MentionCatalog> {
  const synced = workspaceReplica?.();
  let rows: { key: unknown[]; value?: unknown }[];
  if (synced?.synced) {
    if (synced.missing)
      return { items: [], truncated: false, incomplete: false };
    rows = synced.flock.scan();
  } else {
    try {
      const { flock } = await openSettings(
        `${workspaceId}:wf:workspace`,
        getGrant,
        AbortSignal.timeout(30000),
        { cached: true },
      );
      rows = flock.scan();
    } catch (error) {
      if (error instanceof Error && error.message === 'not_found')
        return { items: [], truncated: false, incomplete: false };
      if (synced?.missing)
        return { items: [], truncated: false, incomplete: false };
      if (synced) rows = synced.flock.scan();
      else throw error;
    }
  }
  return roleMentions(
    rows,
    userId,
    machines,
    getPresence(),
    machineNames,
    preferredMachineId,
    unhealthy,
  );
}

export function roleMentions(
  rows: { key: unknown[]; value?: unknown }[],
  userId: string,
  machines: Map<string, Pick<Flock, 'get'>>,
  presence: MachinePresence,
  machineNames: Record<string, string> | Map<string, string> = {},
  preferredMachineId?: string,
  unhealthy?: ReadonlySet<string>,
): MentionCatalog {
  const machineLabel = (id: string) =>
    machineNames instanceof Map ? machineNames.get(id) : machineNames[id];
  const items: MentionItem[] = [];
  const itemMachines = new Map<string, string>();
  let incomplete = presence.state !== 'live';
  for (const row of rows) {
    if (
      row.key.length !== 2 ||
      row.key[0] !== 'agentRole' ||
      !row.value ||
      typeof row.value !== 'object'
    )
      continue;
    const role = readRole(row.value, row.key[1]);
    if (!role || !readableRole(role, userId)) continue;
    for (const target of role.targets) {
      if (unhealthy?.has(target.machineId)) {
        incomplete = true;
        continue;
      }
      const agent = machines
        .get(target.machineId)
        ?.get(['agentConfig', target.agentConfigId]) as
        Record<string, unknown> | undefined;
      if (
        !agent ||
        agent.id !== target.agentConfigId ||
        agent.machineId !== target.machineId
      )
        continue;
      const multi = role.targets.length > 1;
      const sameMachine =
        role.targets.filter((item) => item.machineId === target.machineId)
          .length > 1;
      let path = multi ? `${role.id}@${target.machineId}` : role.id;
      if (target.id) path = `${role.id}@${target.machineId}@${target.id}`;
      let name = role.name;
      if (
        sameMachine &&
        !target.alias &&
        typeof agent.name === 'string' &&
        agent.name
      )
        name = `${role.name} · ${agent.name}`;
      if (multi)
        name = `${target.alias || name} · ${machineLabel(target.machineId) || '未命名电脑'}`;
      itemMachines.set(path, target.machineId);
      items.push({
        path,
        name,
        roleName: role.name,
        emoji: role.emoji ?? DEFAULT_ROLE_EMOJI,
        kind: 'role',
        subtitle: role.description?.slice(0, 140) || String(agent.name ?? ''),
        insertText: `@role:${path}`,
      });
    }
  }
  items.sort(
    (a, b) =>
      Number(itemMachines.get(b.path) === preferredMachineId) -
        Number(itemMachines.get(a.path) === preferredMachineId) ||
      a.name.localeCompare(b.name) ||
      a.path.localeCompare(b.path),
  );
  return { items, truncated: false, incomplete };
}

/** A Role as one session's first turn runs it (web `bindAgentRoleTarget` + snapshot). */
export type TurnRole = {
  id: string;
  revision: number;
  name: string;
  emoji: string;
  promptPrefix: string;
  runConfig: RoleRunConfig;
};

/**
 * Resolve a Role for a session's first turn from the fresh workspace row, never
 * from anything the UI supplies: it must be readable by this user and bound, on
 * the session's machine, to exactly the session's Agent Config. A Role never
 * falls back to another target or config (web `bindAgentRoleTarget`).
 */
export async function resolveTurnRole(
  args: {
    workspaceId: string;
    roleId: string;
    userId: string;
    machineId: string;
    agentConfigId: string;
    target?: RoleRunConfigTarget;
  },
  getGrant: Parameters<typeof openSettings>[1],
  signal: AbortSignal,
  open: typeof openSettings = openSettings,
  workspaceReplica?: () => WorkspaceFlockReplica | undefined,
): Promise<TurnRole> {
  const synced = workspaceReplica?.();
  if (synced?.synced) {
    if (synced.missing) throw new Error('role_unavailable');
    return bindTurnRole(synced.flock.get(['agentRole', args.roleId]), args);
  }
  const { flock } = await open(
    `${args.workspaceId}:wf:workspace`,
    getGrant,
    signal,
    { cached: true },
  );
  return bindTurnRole(flock.get(['agentRole', args.roleId]), args);
}

export function bindTurnRole(
  row: unknown,
  args: {
    roleId: string;
    userId: string;
    machineId: string;
    agentConfigId: string;
    target?: RoleRunConfigTarget;
  },
): TurnRole {
  const role = readRole(row, args.roleId);
  if (!role || !readableRole(role, args.userId))
    throw new Error('role_unavailable');
  const target = role.targets.find(
    (entry) => entry.machineId === args.machineId,
  );
  if (!target || target.agentConfigId !== args.agentConfigId)
    throw new Error('role_unavailable');
  const normalized = roleRunConfig(target.runConfig);
  let runConfig: RoleRunConfig = normalized;
  if (args.target) {
    const canonical = resolveCanonicalAgentRoleRunConfig(
      normalized,
      args.target,
    );
    runConfig = {
      ...(canonical.modelId !== undefined
        ? { modelId: canonical.modelId }
        : {}),
      ...(canonical.modeId !== undefined ? { modeId: canonical.modeId } : {}),
      ...(canonical.configOptionValues
        ? { configOptionValues: canonical.configOptionValues }
        : {}),
      ...(normalized.memory ? { memory: normalized.memory } : {}),
    };
  }
  return {
    id: role.id,
    revision: role.revision,
    name: role.name,
    emoji: role.emoji ?? DEFAULT_ROLE_EMOJI,
    promptPrefix: role.promptPrefix ?? '',
    runConfig,
  };
}
