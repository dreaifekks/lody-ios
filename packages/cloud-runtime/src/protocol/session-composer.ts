import {
  migrateLegacyAntigravityModeId,
  migrateLegacyAntigravityModeOption,
} from './capability.ts';

export type SessionComposerProjection = {
  modelId?: string;
  modeId?: string;
  effort?: string;
  configOptionValues?: Record<string, string | boolean>;
  /** The Role the latest turn ran as; null after an explicit None (web). */
  agentRoleId?: string | null;
  /** Persisted MCP server selection from the latest turn or queue item. */
  mcpServerIds?: string[];
};

export type SessionComposerSendBaseline = {
  modeId?: string;
  modelId?: string;
  configOptionValues: Record<string, string | boolean>;
  agentRoleId?: string | null;
  agentRoleRevision?: number;
  agentRoleSnapshot?: Record<string, unknown>;
  memory?: unknown;
  turnPrevious: Record<string, any>;
};

export type ResolvedSessionComposerState = {
  composer?: SessionComposerProjection;
  composerTurnKey?: string;
  sendBaseline: SessionComposerSendBaseline;
};

const SENSITIVE_OPTION_KEY =
  /(?:api[_-]?key|auth|bearer|credential|password|passwd|secret|token)/i;

function sanitizeConfigOptions(raw: unknown): Record<string, string | boolean> {
  if (!raw || typeof raw !== 'object' || Array.isArray(raw)) return {};
  const entries = Object.entries(raw as Record<string, unknown>).filter(
    ([key, value]) =>
      key.length > 0 &&
      key.length <= 128 &&
      !SENSITIVE_OPTION_KEY.test(key) &&
      (typeof value === 'boolean' ||
        (typeof value === 'string' && value.length > 0 && value.length <= 512)),
  ) as [string, string | boolean][];
  return Object.fromEntries(entries.slice(0, 64));
}

const trimmedString = (value: unknown): string | undefined =>
  typeof value === 'string' && value.trim() ? value.trim() : undefined;

/**
 * Resolves the conversation composer's run-config projection and send baseline
 * from the same two durable authorities as Desktop/Web:
 *
 * 1. Latest queued (`mq`) or accepted (`pendingInputs` / `history`) user turn,
 *    with sticky `agentRoleId` fallback across turns that omit the field.
 * 2. `SessionDoc.acpRuntimeConfig`, causally fenced by `basedOnUserTurnId` to
 *    the latest landed user turn and suppressed whenever a queued or pending
 *    turn sits ahead of history.
 */
export function resolveSessionComposerState(args: {
  history?: readonly any[];
  historyMetadata?: readonly Record<string, unknown>[];
  messageQueue?: readonly any[];
  pendingInputs?: readonly Record<string, unknown>[];
  acpRuntimeConfig?: unknown;
  suppressRuntimeConfig?: boolean;
}): ResolvedSessionComposerState {
  const raw = args.history ?? [];
  const rawIds = new Set<string>();
  for (const entry of raw) {
    if (typeof entry?.id === 'string' && entry.id) rawIds.add(entry.id);
  }
  const landedHistory = [
    ...(args.historyMetadata ?? []).filter(
      (entry) => typeof entry?.id === 'string' && !rawIds.has(entry.id),
    ),
    ...raw,
  ];
  const landedUserIds = new Set<string>();
  let latestLandedUserTurn: { id: string; inputConfig?: any } | undefined;
  for (const entry of landedHistory) {
    if (entry?.role === 'user' && typeof entry.id === 'string' && entry.id) {
      landedUserIds.add(entry.id);
      latestLandedUserTurn = entry as { id: string; inputConfig?: any };
    }
  }

  type Source = {
    turnKey: string;
    inputConfig: Record<string, any> | undefined;
    blocksRuntime: boolean;
  };
  const sources: Source[] = [];

  const queue = args.messageQueue ?? [];
  for (let index = queue.length - 1; index >= 0; index -= 1) {
    const item = queue[index];
    const turnId = trimmedString(item?.userTurnId);
    if (turnId && landedUserIds.has(turnId)) continue;
    const cid = trimmedString(item?.$cid) ?? String(index);
    sources.push({
      turnKey: `turn:${turnId ?? `queued-${cid}`}`,
      inputConfig:
        item?.acpSessionConfig && typeof item.acpSessionConfig === 'object'
          ? (item.acpSessionConfig as Record<string, any>)
          : undefined,
      blocksRuntime: true,
    });
  }

  const pending = args.pendingInputs ?? [];
  for (let index = pending.length - 1; index >= 0; index -= 1) {
    const entry = pending[index];
    if (entry?.role && entry.role !== 'user') continue;
    const turnId = trimmedString(entry?.id);
    if (turnId && landedUserIds.has(turnId)) continue;
    sources.push({
      turnKey: `turn:${turnId ?? `pending-${index}`}`,
      inputConfig:
        entry?.inputConfig && typeof entry.inputConfig === 'object'
          ? (entry.inputConfig as Record<string, any>)
          : undefined,
      blocksRuntime: true,
    });
  }

  for (let index = landedHistory.length - 1; index >= 0; index -= 1) {
    const entry = landedHistory[index] as Record<string, any> | undefined;
    if (entry?.role !== 'user') continue;
    const turnId = trimmedString(entry.id);
    sources.push({
      turnKey: turnId ? `turn:${turnId}` : `history:${index}`,
      inputConfig:
        entry.inputConfig && typeof entry.inputConfig === 'object'
          ? (entry.inputConfig as Record<string, any>)
          : undefined,
      blocksRuntime: false,
    });
  }

  const latestSource = sources[0];
  const turnPrevious = latestSource?.inputConfig ?? {};

  let agentRoleId: string | null | undefined;
  let agentRoleRevision: number | undefined;
  let agentRoleSnapshot: Record<string, unknown> | undefined;
  for (const source of sources) {
    const candidate = source.inputConfig?.agentRoleId;
    if (typeof candidate === 'string' && candidate.trim()) {
      agentRoleId = candidate.trim();
      const rev = source.inputConfig?.agentRoleRevision;
      if (typeof rev === 'number' && Number.isFinite(rev)) {
        agentRoleRevision = rev;
      }
      const snap = source.inputConfig?.agentRoleSnapshot;
      if (snap && typeof snap === 'object' && !Array.isArray(snap)) {
        agentRoleSnapshot = snap as Record<string, unknown>;
      }
      break;
    }
    if (candidate === null) {
      agentRoleId = null;
      break;
    }
  }

  let mcpServerIds: string[] | undefined;
  for (const source of sources) {
    const rawMcp = source.inputConfig?.mcpServerIds;
    if (Array.isArray(rawMcp)) {
      mcpServerIds = [
        ...new Set(
          rawMcp
            .filter((id): id is string => typeof id === 'string')
            .map((id) => id.trim())
            .filter((id) => id.length > 0),
        ),
      ];
      break;
    }
  }
  if (mcpServerIds === undefined && sources.length > 0) {
    mcpServerIds = [];
  }

  const runtimeRaw =
    args.acpRuntimeConfig &&
    typeof args.acpRuntimeConfig === 'object' &&
    !Array.isArray(args.acpRuntimeConfig)
      ? (args.acpRuntimeConfig as Record<string, unknown>)
      : undefined;
  const blocksRuntime =
    args.suppressRuntimeConfig === true ||
    sources.some((source) => source.blocksRuntime);
  const runtimeValid = Boolean(
    !blocksRuntime &&
    runtimeRaw &&
    trimmedString(runtimeRaw.acpSessionId) &&
    trimmedString(runtimeRaw.basedOnUserTurnId) &&
    typeof runtimeRaw.revision === 'number' &&
    Number.isFinite(runtimeRaw.revision) &&
    (latestLandedUserTurn
      ? runtimeRaw.basedOnUserTurnId === latestLandedUserTurn.id
      : sources.length === 0),
  );

  const turnModeId = trimmedString(turnPrevious.modeId);
  const turnModelId = trimmedString(turnPrevious.modelId);
  const runtimeModeId = runtimeValid
    ? trimmedString(runtimeRaw!.modeId)
    : undefined;
  const runtimeModelId = runtimeValid
    ? trimmedString(runtimeRaw!.modelId)
    : undefined;
  const hasRuntimeOptionTable = Boolean(
    runtimeValid &&
    Object.prototype.hasOwnProperty.call(runtimeRaw, 'configOptionValues') &&
    runtimeRaw!.configOptionValues &&
    typeof runtimeRaw!.configOptionValues === 'object' &&
    !Array.isArray(runtimeRaw!.configOptionValues),
  );

  const rawModeId = runtimeModeId ?? turnModeId;
  const modeId = rawModeId
    ? migrateLegacyAntigravityModeId(rawModeId)
    : undefined;
  const sanitizedOptions = migrateLegacyAntigravityModeOption(
    sanitizeConfigOptions(
      hasRuntimeOptionTable
        ? runtimeRaw!.configOptionValues
        : turnPrevious.configOptionValues,
    ),
  );
  const optionModelId =
    typeof sanitizedOptions.model === 'string'
      ? trimmedString(sanitizedOptions.model)
      : undefined;
  const isConfigOptionDriven =
    turnPrevious.cliType === 'registry' || turnPrevious.cliType === 'custom';
  const modelId = isConfigOptionDriven
    ? (runtimeModelId ?? optionModelId ?? turnModelId)
    : (runtimeModelId ?? turnModelId ?? optionModelId);
  const effort = [
    sanitizedOptions.reasoning_effort,
    sanitizedOptions.effort,
    sanitizedOptions.thought_level,
  ].find(
    (value): value is string => typeof value === 'string' && value.length > 0,
  );
  const composerValues = Object.fromEntries(
    Object.entries(sanitizedOptions).filter(
      ([id]) =>
        id !== 'effort' &&
        id !== 'reasoning_effort' &&
        id !== 'thought_level' &&
        (!isConfigOptionDriven || id !== 'model'),
    ),
  );

  const composerTurnKey =
    latestSource?.turnKey ??
    (runtimeValid ? `runtime:${String(runtimeRaw!.acpSessionId)}` : undefined);

  const hasComposerSource = Boolean(
    latestSource?.inputConfig || runtimeValid || mcpServerIds !== undefined,
  );
  const composer: SessionComposerProjection | undefined = hasComposerSource
    ? {
        ...(modelId ? { modelId } : {}),
        ...(modeId ? { modeId } : {}),
        ...(effort ? { effort } : {}),
        ...(Object.keys(composerValues).length
          ? { configOptionValues: composerValues }
          : {}),
        ...(agentRoleId !== undefined ? { agentRoleId } : {}),
        ...(mcpServerIds !== undefined ? { mcpServerIds } : {}),
      }
    : undefined;

  return {
    ...(composer ? { composer } : {}),
    ...(composerTurnKey ? { composerTurnKey } : {}),
    sendBaseline: {
      ...(modeId ? { modeId } : {}),
      ...(modelId ? { modelId } : {}),
      configOptionValues: sanitizedOptions,
      ...(agentRoleId !== undefined ? { agentRoleId } : {}),
      ...(agentRoleRevision !== undefined ? { agentRoleRevision } : {}),
      ...(agentRoleSnapshot !== undefined ? { agentRoleSnapshot } : {}),
      ...(agentRoleId !== null && turnPrevious.memory !== undefined
        ? { memory: turnPrevious.memory }
        : {}),
      turnPrevious,
    },
  };
}
