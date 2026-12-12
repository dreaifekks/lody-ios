export const DEFAULT_AGENT_ROLE_EMOJI = '🪼';

export type AgentBrandId = 'deepseek' | 'mimo' | 'minimax' | 'glm';
export type AgentAuthorCliType = 'builtin' | 'registry' | 'custom';
export type AgentAuthorModelSource = 'configured' | 'runtime';

export type AgentRoleAuthorSummary = {
  id: string;
  revision: number;
  name: string;
  emoji: string;
  instanceLabel?: string;
};

export type AgentModelAuthorSummary = {
  id: string;
  name?: string;
  displayName: string;
  source: AgentAuthorModelSource;
};

export type AgentMessageAuthorSummary = {
  kind: 'agent';
  sessionId: string;
  turnId: string;
  agentConfigId?: string;
  cliType?: AgentAuthorCliType;
  agentType?: string;
  brandId?: AgentBrandId;
  name: string;
  role?: AgentRoleAuthorSummary;
  model?: AgentModelAuthorSummary;
  reasoningEffort?: string;
  fastMode?: boolean;
  planMode?: boolean;
};

const AGENT_BRAND_IDS = new Set<AgentBrandId>([
  'deepseek',
  'mimo',
  'minimax',
  'glm',
]);
const CLI_TYPES = new Set<AgentAuthorCliType>([
  'builtin',
  'registry',
  'custom',
]);
const MODEL_SOURCES = new Set<AgentAuthorModelSource>([
  'configured',
  'runtime',
]);
const UUID_PREFIX_RE =
  /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\//i;
const HIGH_SURROGATE_RE = /[\ud800-\udbff]/;

function isCodePointLengthAtMost(str: string, max: number): boolean {
  const units = str.length;
  if (units <= max) return true;
  if (units > max * 2) return false;
  if (!HIGH_SURROGATE_RE.test(str)) return false;
  let count = 0;
  for (let i = 0; i < units; i += 1) {
    count += 1;
    if (count > max) return false;
    if (
      i + 1 < units &&
      (str.charCodeAt(i) & 0xfc00) === 0xd800 &&
      (str.charCodeAt(i + 1) & 0xfc00) === 0xdc00
    ) {
      i += 1;
    }
  }
  return true;
}

function isPlainObject(value: unknown): value is Record<string, unknown> {
  return Boolean(value) && typeof value === 'object' && !Array.isArray(value);
}

function parseBoundedText(value: unknown): string | undefined {
  if (typeof value !== 'string') return undefined;
  const trimmed = value.trim();
  if (trimmed.length < 1 || !isCodePointLengthAtMost(trimmed, 256)) {
    return undefined;
  }
  return trimmed;
}

function decodePercentSegment(value: string): string {
  if (!value.includes('%')) return value;
  try {
    return decodeURIComponent(value);
  } catch {
    return value;
  }
}

export function getAgentRoleEmoji(emoji: string | undefined): string {
  return emoji || DEFAULT_AGENT_ROLE_EMOJI;
}

export function formatAgentModelIdFallback(modelId: string): string {
  const trimmed = modelId.trim();
  if (!trimmed) return modelId;
  const withoutUuidPrefix = UUID_PREFIX_RE.test(trimmed)
    ? trimmed.slice(trimmed.indexOf('/') + 1)
    : trimmed;
  const decoded = decodePercentSegment(withoutUuidPrefix).trim();
  return decoded || trimmed;
}

export function formatAgentAuthorModelDisplayName(model: {
  id: string;
  name?: string;
}): string {
  const rawName = model.name?.trim();
  const candidate =
    rawName && rawName !== model.id.trim()
      ? rawName
      : formatAgentModelIdFallback(model.id);
  return candidate.replace(/\s*\(recommended\)/gi, '').trim() || model.id;
}

/**
 * Tolerant read of stored `AgentMessageAuthor` (`@lody/shared` `readMessageAuthor`):
 * malformed or future versions return `undefined` without throwing.
 */
export function readAgentMessageAuthor(
  value: unknown,
): AgentMessageAuthorSummary | undefined {
  if (!isPlainObject(value) || value.v !== 1 || value.kind !== 'agent') {
    return undefined;
  }
  const sessionId = parseBoundedText(value.sessionId);
  const turnId = parseBoundedText(value.turnId);
  const name = parseBoundedText(value.name);
  if (!sessionId || !turnId || !name) return undefined;

  let agentConfigId: string | undefined;
  if (value.agentConfigId !== undefined) {
    agentConfigId = parseBoundedText(value.agentConfigId);
    if (!agentConfigId) return undefined;
  }

  let cliType: AgentAuthorCliType | undefined;
  if (value.cliType !== undefined) {
    if (
      typeof value.cliType !== 'string' ||
      !CLI_TYPES.has(value.cliType as AgentAuthorCliType)
    ) {
      return undefined;
    }
    cliType = value.cliType as AgentAuthorCliType;
  }

  let agentType: string | undefined;
  if (value.agentType !== undefined) {
    agentType = parseBoundedText(value.agentType);
    if (!agentType) return undefined;
  }

  let brandId: AgentBrandId | undefined;
  if (value.brandId !== undefined) {
    if (
      typeof value.brandId !== 'string' ||
      !AGENT_BRAND_IDS.has(value.brandId as AgentBrandId)
    ) {
      return undefined;
    }
    brandId = value.brandId as AgentBrandId;
  }

  let role: AgentRoleAuthorSummary | undefined;
  if (value.role !== undefined) {
    if (!isPlainObject(value.role)) return undefined;
    const roleId = parseBoundedText(value.role.id);
    const roleName = parseBoundedText(value.role.name);
    const revision = value.role.revision;
    const rawEmoji = value.role.emoji;
    if (
      !roleId ||
      !roleName ||
      typeof revision !== 'number' ||
      !Number.isInteger(revision) ||
      revision < 0 ||
      typeof rawEmoji !== 'string' ||
      !isCodePointLengthAtMost(rawEmoji, 64)
    ) {
      return undefined;
    }
    let instanceLabel: string | undefined;
    if (value.role.instanceLabel !== undefined) {
      instanceLabel = parseBoundedText(value.role.instanceLabel);
      if (!instanceLabel) return undefined;
    }
    role = {
      id: roleId,
      revision,
      name: roleName,
      emoji: getAgentRoleEmoji(rawEmoji),
      ...(instanceLabel ? { instanceLabel } : {}),
    };
  }

  let model: AgentModelAuthorSummary | undefined;
  if (value.model !== undefined) {
    if (!isPlainObject(value.model)) return undefined;
    const modelId = parseBoundedText(value.model.id);
    const source = value.model.source;
    if (
      !modelId ||
      typeof source !== 'string' ||
      !MODEL_SOURCES.has(source as AgentAuthorModelSource)
    ) {
      return undefined;
    }
    let modelName: string | undefined;
    if (value.model.name !== undefined) {
      modelName = parseBoundedText(value.model.name);
      if (!modelName) return undefined;
    }
    model = {
      id: modelId,
      ...(modelName ? { name: modelName } : {}),
      displayName: formatAgentAuthorModelDisplayName({
        id: modelId,
        name: modelName,
      }),
      source: source as AgentAuthorModelSource,
    };
  }

  let reasoningEffort: string | undefined;
  if (value.reasoningEffort !== undefined) {
    reasoningEffort = parseBoundedText(value.reasoningEffort);
    if (!reasoningEffort) return undefined;
  }

  let fastMode: boolean | undefined;
  if (value.fastMode !== undefined) {
    if (typeof value.fastMode !== 'boolean') return undefined;
    fastMode = value.fastMode;
  }

  let planMode: boolean | undefined;
  if (value.planMode !== undefined) {
    if (typeof value.planMode !== 'boolean') return undefined;
    planMode = value.planMode;
  }

  return {
    kind: 'agent',
    sessionId,
    turnId,
    ...(agentConfigId ? { agentConfigId } : {}),
    ...(cliType ? { cliType } : {}),
    ...(agentType ? { agentType } : {}),
    ...(brandId ? { brandId } : {}),
    name,
    ...(role ? { role } : {}),
    ...(model ? { model } : {}),
    ...(reasoningEffort ? { reasoningEffort } : {}),
    ...(fastMode !== undefined ? { fastMode } : {}),
    ...(planMode !== undefined ? { planMode } : {}),
  };
}
