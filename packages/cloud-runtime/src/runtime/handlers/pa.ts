import {
  PaEnsureParams,
  PaLineExpandParams,
  PaLineFoldParams,
  PaLinePinParams,
  PaReactParams,
  PaSwitchHostParams,
  PaUpdateSettingsParams,
} from '../../contract/pa.ts';
import type { Catalog } from '../../models/catalog.ts';
import type { MachinePresence } from '../../models/machines.ts';
import {
  isEligiblePaHostMachine,
  normalizeWorkspaceHebi8PaSetting,
  type WorkspaceHebi8PaSetting,
} from '../../protocol/hebi8-pa.ts';
import { machineRpc, type RpcReply } from '../machine-rpc.ts';
import { scopedWorkspaceGrant, type RuntimeContext } from './context.ts';

type PaRpcMethod =
  | 'pa/ensure'
  | 'pa/line-tree'
  | 'pa/line-expand'
  | 'pa/line-pin'
  | 'pa/line-fold'
  | 'pa/switch-host'
  | 'pa/flush-hold'
  | 'pa/update-settings'
  | 'pa/react';

export function resolvePaRpcTargetMachineId(input: {
  meta?: Pick<Catalog, 'machineIds' | 'machinePaHostEligible'>;
  presence: MachinePresence;
  hebi8Pa?: Pick<WorkspaceHebi8PaSetting, 'hostMachineId'>;
  preferredMachineId?: string;
}): string | undefined {
  const { meta, presence, hebi8Pa, preferredMachineId } = input;
  const machineIds = meta?.machineIds ?? [];
  const eligible = (id: string) => meta?.machinePaHostEligible?.[id] !== false;
  const liveOnline =
    presence.state === 'live' ? new Set(presence.onlineMachineIds) : undefined;
  const isOnline = (id: string) => (liveOnline ? liveOnline.has(id) : true);

  if (
    preferredMachineId &&
    eligible(preferredMachineId) &&
    isOnline(preferredMachineId)
  ) {
    return preferredMachineId;
  }
  const hostId = hebi8Pa?.hostMachineId;
  if (hostId && eligible(hostId) && isOnline(hostId)) {
    return hostId;
  }
  if (liveOnline) {
    for (const id of machineIds) {
      if (eligible(id) && liveOnline.has(id)) return id;
    }
  }
  if (hostId && eligible(hostId)) return hostId;
  if (preferredMachineId && eligible(preferredMachineId)) {
    return preferredMachineId;
  }
  for (const id of machineIds) {
    if (eligible(id)) return id;
  }
  return undefined;
}

export type PaRpcTransport = (
  workspaceId: string,
  machineId: string,
  method: PaRpcMethod,
  params: Record<string, unknown>,
  timeoutMs: number,
) => Promise<RpcReply>;

function parseSettingOrThrow(
  raw: unknown,
  fallbackHostId: string,
): WorkspaceHebi8PaSetting {
  const normalized = normalizeWorkspaceHebi8PaSetting(raw);
  if (!normalized) {
    throw new Error('PA_INVALID_RESPONSE');
  }
  return {
    ...normalized,
    hostMachineId: normalized.hostMachineId || fallbackHostId,
  };
}

export function registerPa(ctx: RuntimeContext, transport?: PaRpcTransport) {
  const { channel, state } = ctx;

  async function invokePaRpc<T>(
    method: PaRpcMethod,
    params: Record<string, unknown>,
    options: { preferredMachineId?: string; timeoutMs: number },
  ): Promise<{ result: T; targetMachineId: string }> {
    const workspaceId = state.workspace;
    const userId = state.userId;
    if (!workspaceId) throw new Error('workspace_not_ready');
    const rawMeta = state.catalogs.get('meta');
    let effectiveMeta:
      Pick<Catalog, 'machineIds' | 'machinePaHostEligible'> | undefined =
      rawMeta;
    if (rawMeta) {
      const mergedEligible: Record<string, boolean> = {
        ...(rawMeta.machinePaHostEligible ?? {}),
      };
      for (const id of rawMeta.machineIds) {
        const machineCatalog = state.catalogs.get(id);
        if (!machineCatalog) continue;
        const syncedConfigCount =
          machineCatalog.agentUsage?.[id]?.configs.length ?? 0;
        const lanAgentCount = rawMeta.machineLanAgentCounts?.[id] ?? 0;
        mergedEligible[id] = isEligiblePaHostMachine({
          lanHubHosting: rawMeta.machineLanHubHosting?.[id],
          lanAgentCount,
          syncedConfigCount,
          hasAgentCatalog: true,
        });
      }
      effectiveMeta = {
        machineIds: rawMeta.machineIds,
        machinePaHostEligible: mergedEligible,
      };
    }
    const targetMachineId = resolvePaRpcTargetMachineId({
      meta: effectiveMeta,
      presence: state.presence,
      hebi8Pa: state.hebi8Pa,
      preferredMachineId: options.preferredMachineId,
    });
    if (!targetMachineId) {
      throw new Error(
        'PA_NO_ELIGIBLE_HOST:No agent-capable machine is available to host Hebi8 PA.',
      );
    }
    const reply = transport
      ? await transport(
          workspaceId,
          targetMachineId,
          method,
          params,
          options.timeoutMs,
        )
      : await machineRpc(
          workspaceId,
          targetMachineId,
          method,
          params,
          scopedWorkspaceGrant(ctx, workspaceId, userId),
          AbortSignal.timeout(options.timeoutMs),
          undefined,
          options.timeoutMs,
        );
    if (reply.error) {
      throw new Error(reply.error.message || `PA RPC ${method} failed`);
    }
    return { result: reply.result as T, targetMachineId };
  }

  function applyUpdatedSetting(
    workspaceId: string,
    setting: WorkspaceHebi8PaSetting,
  ) {
    if (state.workspace !== workspaceId) return;
    state.hebi8Pa = setting;
    ctx.publish();
  }

  channel.handle('paEnsure', async (rawArgs) => {
    const args = PaEnsureParams.parse(rawArgs);
    const workspaceId = state.workspace;
    const rpcParams: Record<string, unknown> = { schemaVersion: 2 };
    if (args.hostMachineId) rpcParams.hostMachineId = args.hostMachineId;
    if (args.agentConfigId) rpcParams.agentConfigId = args.agentConfigId;
    if (args.modelId) rpcParams.modelId = args.modelId;
    if (args.modeId) rpcParams.modeId = args.modeId;
    if (args.legacyBoardsMode)
      rpcParams.legacyBoardsMode = args.legacyBoardsMode;
    if (args.holdMs !== undefined) rpcParams.holdMs = args.holdMs;

    const { result, targetMachineId } = await invokePaRpc<{
      setting: unknown;
      created: boolean;
    }>('pa/ensure', rpcParams, {
      preferredMachineId: args.hostMachineId,
      timeoutMs: 40_000,
    });
    const setting = parseSettingOrThrow(result?.setting, targetMachineId);
    applyUpdatedSetting(workspaceId, setting);
    ctx.warmSession?.(setting.paSessionId);
    return {
      paSessionId: setting.paSessionId,
      hostMachineId: setting.hostMachineId,
      created: result?.created === true,
      setting,
    };
  });

  channel.handle('paLineTree', async () => {
    const { result } = await invokePaRpc<{
      hostMachineId: string;
      paSessionId: string;
      headTurns: number;
      maxPins: number;
      pins: string[];
      nodes: any[];
      inRound: boolean;
    }>('pa/line-tree', {}, { timeoutMs: 25_000 });
    return {
      hostMachineId: String(result?.hostMachineId ?? ''),
      paSessionId: String(
        result?.paSessionId ?? state.hebi8Pa?.paSessionId ?? '',
      ),
      headTurns: Number.isFinite(result?.headTurns) ? result.headTurns : 0,
      maxPins: Number.isFinite(result?.maxPins) ? result.maxPins : 8,
      pins: Array.isArray(result?.pins) ? result.pins.map(String) : [],
      nodes: Array.isArray(result?.nodes) ? result.nodes : [],
      inRound: result?.inRound === true,
    };
  });

  channel.handle('paLineExpand', async (rawArgs) => {
    const args = PaLineExpandParams.parse(rawArgs);
    const rpcParams: Record<string, unknown> = { nodeId: args.nodeId };
    if (args.offset !== undefined) rpcParams.offset = args.offset;
    if (args.limit !== undefined) rpcParams.limit = args.limit;
    if (args.charOffset !== undefined) rpcParams.charOffset = args.charOffset;
    const { result } = await invokePaRpc<Record<string, any>>(
      'pa/line-expand',
      rpcParams,
      { timeoutMs: 25_000 },
    );
    return {
      paSessionId: String(
        result?.paSessionId ?? state.hebi8Pa?.paSessionId ?? '',
      ),
      ...(typeof result?.summary === 'string'
        ? { summary: result.summary }
        : {}),
      ...(result?.summaryTruncated === true ? { summaryTruncated: true } : {}),
      pinned: result?.pinned === true,
      offset: Number.isFinite(result?.offset) ? result.offset : 0,
      limit: Number.isFinite(result?.limit) ? result.limit : 20,
      ...(Number.isFinite(result?.totalChildren)
        ? { totalChildren: result.totalChildren }
        : {}),
      ...(Array.isArray(result?.children) ? { children: result.children } : {}),
      ...(Number.isFinite(result?.totalTurns)
        ? { totalTurns: result.totalTurns }
        : {}),
      ...(Array.isArray(result?.turns) ? { turns: result.turns } : {}),
      hasMore: result?.hasMore === true,
      ...(Number.isFinite(result?.nextOffset)
        ? { nextOffset: result.nextOffset }
        : {}),
      ...(Number.isFinite(result?.nextCharOffset)
        ? { nextCharOffset: result.nextCharOffset }
        : {}),
      ...(result?.truncatedByBytes === true ? { truncatedByBytes: true } : {}),
    };
  });

  channel.handle('paLinePin', async (rawArgs) => {
    const args = PaLinePinParams.parse(rawArgs);
    const { result } = await invokePaRpc<{
      ok: boolean;
      nodeId: string;
      pinned: boolean;
      pins: string[];
      maxPins: number;
    }>(
      'pa/line-pin',
      { nodeId: args.nodeId, pinned: args.pinned },
      { timeoutMs: 25_000 },
    );
    const pins = Array.isArray(result?.pins) ? result.pins.map(String) : [];
    return {
      ok: result?.ok === true,
      nodeId: String(result?.nodeId ?? args.nodeId),
      pinned: result?.pinned === true,
      pins,
      maxPins: Number.isFinite(result?.maxPins) ? result.maxPins : 8,
      pinnedCount: pins.length,
    };
  });

  channel.handle('paLineFold', async (rawArgs) => {
    const args = PaLineFoldParams.parse(rawArgs);
    const rpcParams: Record<string, unknown> = {
      trigger: args.trigger ?? 'manual',
    };
    const { result } = await invokePaRpc<Record<string, any>>(
      'pa/line-fold',
      rpcParams,
      { timeoutMs: 110_000 },
    );
    return {
      ok: result?.ok === true,
      ...(typeof result?.nodeId === 'string' ? { nodeId: result.nodeId } : {}),
      ...(typeof result?.foldId === 'string' ? { foldId: result.foldId } : {}),
      ...(Number.isFinite(result?.foldedCount)
        ? { foldedCount: result.foldedCount }
        : {}),
      ...(Number.isFinite(result?.usedBefore)
        ? { usedBefore: result.usedBefore }
        : {}),
      ...(Number.isFinite(result?.usedAfter)
        ? { usedAfter: result.usedAfter }
        : {}),
      ...(typeof result?.reason === 'string' ? { reason: result.reason } : {}),
    };
  });

  channel.handle('paSwitchHost', async (rawArgs) => {
    const args = PaSwitchHostParams.parse(rawArgs);
    const workspaceId = state.workspace;
    const { result, targetMachineId } = await invokePaRpc<{
      ok: boolean;
      setting: unknown;
      syncedFiles: number;
    }>(
      'pa/switch-host',
      { targetMachineId: args.targetMachineId, schemaVersion: 2 },
      { timeoutMs: 85_000 },
    );
    const setting = parseSettingOrThrow(
      result?.setting,
      args.targetMachineId || targetMachineId,
    );
    applyUpdatedSetting(workspaceId, setting);
    return {
      ok: result?.ok === true,
      hostMachineId: setting.hostMachineId,
      syncedFiles: Number.isFinite(result?.syncedFiles)
        ? result.syncedFiles
        : 0,
      setting,
    };
  });

  channel.handle('paFlushHold', async () => {
    const { result } = await invokePaRpc<{
      ok: boolean;
      flushedCount: number;
    }>('pa/flush-hold', {}, { timeoutMs: 25_000 });
    return {
      ok: result?.ok === true,
      flushedCount: Number.isFinite(result?.flushedCount)
        ? result.flushedCount
        : 0,
    };
  });

  channel.handle('paUpdateSettings', async (rawArgs) => {
    const args = PaUpdateSettingsParams.parse(rawArgs);
    const workspaceId = state.workspace;
    const rpcParams: Record<string, unknown> = { schemaVersion: 2 };
    const patch = args.patch;
    if (patch.hostMachineId !== undefined)
      rpcParams.hostMachineId = patch.hostMachineId;
    if (patch.legacyBoardsMode !== undefined)
      rpcParams.legacyBoardsMode = patch.legacyBoardsMode;
    if (patch.holdMs !== undefined) rpcParams.holdMs = patch.holdMs;
    if (patch.messageStyle !== undefined)
      rpcParams.messageStyle = patch.messageStyle;
    if (patch.displayName !== undefined)
      rpcParams.displayName = patch.displayName;
    if (patch.avatar !== undefined) rpcParams.avatar = patch.avatar;
    if (patch.quickReactions !== undefined)
      rpcParams.quickReactions = patch.quickReactions;
    if (patch.reactionWakeMode !== undefined)
      rpcParams.reactionWakeMode = patch.reactionWakeMode;
    if (patch.attentionPromptScope !== undefined)
      rpcParams.attentionPromptScope = patch.attentionPromptScope;

    const { result, targetMachineId } = await invokePaRpc<{
      ok: boolean;
      setting: unknown;
    }>('pa/update-settings', rpcParams, { timeoutMs: 25_000 });
    const setting = parseSettingOrThrow(result?.setting, targetMachineId);
    applyUpdatedSetting(workspaceId, setting);
    return {
      ok: result?.ok === true,
      setting,
    };
  });

  channel.handle('paReact', async (rawArgs) => {
    const args = PaReactParams.parse(rawArgs);
    const rpcParams: Record<string, unknown> = {
      targetId: args.targetId,
      emoji: args.emoji,
      active: args.active,
    };
    if (args.turnId) rpcParams.turnId = args.turnId;
    if (args.quote !== undefined) rpcParams.quote = args.quote;
    const { result } = await invokePaRpc<{
      ok: boolean;
      queued: boolean;
      woke: boolean;
    }>('pa/react', rpcParams, { timeoutMs: 25_000 });
    return {
      ok: result?.ok === true,
      queued: result?.queued === true,
      woke: result?.woke === true,
    };
  });
}
