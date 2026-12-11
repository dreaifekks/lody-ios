export const HEBI8_PA_TITLE = 'Hebi8' as const;
export const DEFAULT_PA_DISPLAY_NAME = HEBI8_PA_TITLE;
export const HEBI8_PA_DEFAULT_HOLD_MS = 1_800;
export const DEFAULT_PA_HOLD_MS = HEBI8_PA_DEFAULT_HOLD_MS;
export const HEBI8_PA_MIN_HOLD_MS = 0;
export const HEBI8_PA_MAX_HOLD_MS = 10_000;

export const PA_FOLD_TURN_PREFIX = 'pa-fold:' as const;
export const PA_REACT_TURN_PREFIX = 'pa-react-' as const;

export const PA_LEGACY_BOARDS_MODES = ['readonly', 'hidden', 'active'] as const;
export type PaLegacyBoardsMode = (typeof PA_LEGACY_BOARDS_MODES)[number];

export const PA_MESSAGE_STYLES = ['lody', 'telegram'] as const;
export type PaMessageStyle = (typeof PA_MESSAGE_STYLES)[number];

export const PA_REACTION_WAKE_MODES = [
  'silent',
  'confirm_only',
  'always',
] as const;
export type PaReactionWakeMode = (typeof PA_REACTION_WAKE_MODES)[number];

export const PA_ATTENTION_PROMPT_SCOPES = [
  'low_stimulus',
  'blockers_only',
  'off',
] as const;
export type PaAttentionPromptScope =
  (typeof PA_ATTENTION_PROMPT_SCOPES)[number];

export const PA_DELIVERY_STATES = [
  'holding',
  'queued_mid_round',
  'delivered',
] as const;
export type PaDeliveryState = (typeof PA_DELIVERY_STATES)[number];

export const DEFAULT_PA_QUICK_REACTIONS = [
  '👍',
  '👌',
  '❤️',
  '🤔',
  '👀',
  '🎉',
] as const;

export const PA_SAY_TOOL_NAMES = [
  'lody_pa_say',
  'mcp__lody__lody_pa_say',
  'mcp_lody_lody_pa_say',
] as const;

export type WorkspaceHebi8PaSetting = {
  v: 1;
  paSessionId: string;
  hostMachineId: string;
  legacyBoardsMode: PaLegacyBoardsMode;
  holdMs: number;
  messageStyle: PaMessageStyle;
  /** True iff the persisted setting explicitly chose `'telegram'` or `'lody'`. */
  messageStyleExplicit: boolean;
  displayName: string;
  avatar: string;
  quickReactions: string[];
  reactionWakeMode: PaReactionWakeMode;
  attentionPromptScope: PaAttentionPromptScope;
  schemaVersion?: number;
  updatedAt?: string;
};

export type PaReplyTo = {
  targetId: string;
  from: 'pa' | 'user' | 'session_card';
  linkedSessionId?: string;
  quote: string;
};

export type PaSaySummary = {
  spokeId: string;
  parts: string[];
  timestampMs: number;
  streaming: boolean;
  authoritative?: boolean;
  replyTo?: string;
  react?: string;
  end?: boolean;
};

export type PaDelegationCardSummary = {
  kind: 'create' | 'chat';
  sessionId: string;
  operationId?: string;
  title?: string;
  status: 'running' | 'succeeded' | 'failed';
  detail?: string;
};

export type PaUserWakeupSummary =
  | { kind: 'hidden_reaction' }
  | {
      kind: 'wakeup';
      source: string;
      summary: string;
      detail?: string;
    };

export type LanHubHostingKind = 'hub_only' | 'hub_and_agent';

function asRecord(value: unknown): Record<string, unknown> | undefined {
  if (!value || typeof value !== 'object' || Array.isArray(value)) {
    return undefined;
  }
  return value as Record<string, unknown>;
}

function nonEmptyString(value: unknown): string | undefined {
  if (typeof value !== 'string') return undefined;
  const trimmed = value.trim();
  return trimmed.length > 0 ? trimmed : undefined;
}

function pickNonEmptyString(...values: unknown[]): string | undefined {
  for (const value of values) {
    const str = nonEmptyString(value);
    if (str !== undefined) return str;
  }
  return undefined;
}

export function normalizePaQuickReactions(value: unknown): string[] {
  if (!Array.isArray(value)) return [...DEFAULT_PA_QUICK_REACTIONS];
  const deduped: string[] = [];
  for (const item of value) {
    if (typeof item !== 'string') continue;
    const trimmed = item.trim();
    if (!trimmed || trimmed.length > 16 || deduped.includes(trimmed)) continue;
    deduped.push(trimmed);
    if (deduped.length >= 12) break;
  }
  if (deduped.length > 0) return deduped;
  return [...DEFAULT_PA_QUICK_REACTIONS];
}

export function normalizeWorkspaceHebi8PaSetting(
  value: unknown,
): WorkspaceHebi8PaSetting | null {
  const record = asRecord(value);
  if (!record) return null;
  const rawVersion = record.v;
  if (
    rawVersion !== undefined &&
    rawVersion !== 1 &&
    rawVersion !== 2 &&
    rawVersion !== 3
  ) {
    return null;
  }
  const paSessionId = nonEmptyString(record.paSessionId);
  const hostMachineId = nonEmptyString(record.hostMachineId);
  if (
    !paSessionId ||
    paSessionId.length > 256 ||
    !hostMachineId ||
    hostMachineId.length > 256
  ) {
    return null;
  }

  let legacyBoardsMode: PaLegacyBoardsMode = 'readonly';
  if (
    record.legacyBoardsMode === 'readonly' ||
    record.legacyBoardsMode === 'hidden' ||
    record.legacyBoardsMode === 'active'
  ) {
    legacyBoardsMode = record.legacyBoardsMode;
  }

  let holdMs = HEBI8_PA_DEFAULT_HOLD_MS;
  if (typeof record.holdMs === 'number' && Number.isFinite(record.holdMs)) {
    holdMs = Math.max(
      HEBI8_PA_MIN_HOLD_MS,
      Math.min(HEBI8_PA_MAX_HOLD_MS, Math.round(record.holdMs)),
    );
  }

  const rawStyle = record.messageStyle;
  const messageStyleExplicit = rawStyle === 'telegram' || rawStyle === 'lody';
  const messageStyle: PaMessageStyle = messageStyleExplicit
    ? rawStyle
    : 'telegram';

  const rawDisplayName = nonEmptyString(record.displayName);
  const displayName = rawDisplayName
    ? rawDisplayName.slice(0, 48)
    : HEBI8_PA_TITLE;

  const avatar =
    typeof record.avatar === 'string' ? record.avatar.trim().slice(0, 512) : '';

  let reactionWakeMode: PaReactionWakeMode = 'silent';
  if (
    record.reactionWakeMode === 'silent' ||
    record.reactionWakeMode === 'confirm_only' ||
    record.reactionWakeMode === 'always'
  ) {
    reactionWakeMode = record.reactionWakeMode;
  }

  let attentionPromptScope: PaAttentionPromptScope = 'low_stimulus';
  if (
    record.attentionPromptScope === 'low_stimulus' ||
    record.attentionPromptScope === 'blockers_only' ||
    record.attentionPromptScope === 'off'
  ) {
    attentionPromptScope = record.attentionPromptScope;
  }

  const schemaVersion =
    typeof record.schemaVersion === 'number' &&
    Number.isInteger(record.schemaVersion) &&
    record.schemaVersion >= 1
      ? record.schemaVersion
      : undefined;
  const updatedAt = nonEmptyString(record.updatedAt);

  return {
    v: 1,
    paSessionId,
    hostMachineId,
    legacyBoardsMode,
    holdMs,
    messageStyle,
    messageStyleExplicit,
    displayName,
    avatar,
    quickReactions: normalizePaQuickReactions(record.quickReactions),
    reactionWakeMode,
    attentionPromptScope,
    ...(schemaVersion !== undefined ? { schemaVersion } : {}),
    ...(updatedAt !== undefined ? { updatedAt } : {}),
  };
}

export function classifyLanHubHosting(
  lanHubRole: unknown,
  lanAgentCount: number,
  syncedConfigCount = 0,
): LanHubHostingKind | undefined {
  const role = asRecord(lanHubRole);
  if (!role) return undefined;
  if (role.hosting === 'hub_only') return 'hub_only';
  if (role.hosting === 'hub_and_agent') return 'hub_and_agent';
  if (role.hosting === true) {
    return lanAgentCount > 0 || syncedConfigCount > 0
      ? 'hub_and_agent'
      : 'hub_only';
  }
  return undefined;
}

/**
 * Filters out `--no-agent` hub-only machines (hosting without active `lanAgents`
 * or synced configs) and machines whose synced agent catalog has zero agents
 * (aligned with CLI `isEligiblePaHostMachine`).
 */
export function isEligiblePaHostMachine(input: {
  lanHubHosting?: LanHubHostingKind | boolean;
  lanAgentCount?: number;
  syncedConfigCount?: number;
  /** True when the machine's agent config catalog has been synced/observed. */
  hasAgentCatalog?: boolean;
}): boolean {
  const lanAgentCount =
    typeof input.lanAgentCount === 'number' &&
    Number.isFinite(input.lanAgentCount)
      ? Math.max(0, input.lanAgentCount)
      : 0;
  const syncedConfigCount =
    typeof input.syncedConfigCount === 'number' &&
    Number.isFinite(input.syncedConfigCount)
      ? Math.max(0, input.syncedConfigCount)
      : 0;
  if (input.lanHubHosting === 'hub_only' || input.lanHubHosting === true) {
    return lanAgentCount > 0 || syncedConfigCount > 0;
  }
  if (
    input.hasAgentCatalog === true &&
    lanAgentCount === 0 &&
    syncedConfigCount === 0
  ) {
    return false;
  }
  return true;
}

export function paSayPartTargetId(spokeId: string, partIdx: number): string {
  return partIdx === 0 ? spokeId : `${spokeId}:${partIdx}`;
}

export function provisionalPaSaySpokeId(toolCallId: string): string {
  const tail = toolCallId.slice(-8);
  return `say_${tail || 'fallback'}`;
}

export function isPaFoldTurnId(id: unknown): boolean {
  return typeof id === 'string' && id.startsWith(PA_FOLD_TURN_PREFIX);
}

export function isPaReactTurnId(id: unknown): boolean {
  return typeof id === 'string' && id.startsWith(PA_REACT_TURN_PREFIX);
}

export function normalizePaDeliveryState(
  value: unknown,
): PaDeliveryState | undefined {
  if (
    value === 'holding' ||
    value === 'queued_mid_round' ||
    value === 'delivered'
  ) {
    return value;
  }
  return undefined;
}

export function normalizePaReplyTo(value: unknown): PaReplyTo | undefined {
  const record = asRecord(value);
  if (!record) return undefined;
  const targetId = nonEmptyString(record.targetId);
  if (!targetId || targetId.length > 256) return undefined;
  const rawFrom = record.from ?? record.role;
  let from: PaReplyTo['from'] | undefined;
  if (rawFrom === 'pa' || rawFrom === 'assistant') {
    from = 'pa';
  } else if (rawFrom === 'user') {
    from = 'user';
  } else if (rawFrom === 'session_card') {
    from = 'session_card';
  }
  if (!from) return undefined;
  const quote =
    typeof record.quote === 'string' ? record.quote.slice(0, 1_000) : '';
  const linkedSessionId = nonEmptyString(record.linkedSessionId);
  return {
    targetId,
    from,
    ...(linkedSessionId && linkedSessionId.length <= 256
      ? { linkedSessionId }
      : {}),
    quote,
  };
}

export function normalizePaReactions(
  value: unknown,
): Record<string, string[]> | undefined {
  const record = asRecord(value);
  if (!record) return undefined;
  const out: Record<string, string[]> = {};
  let count = 0;
  for (const [rawTarget, rawEmojis] of Object.entries(record)) {
    const targetId = rawTarget.trim();
    if (!targetId || targetId.length > 256 || !Array.isArray(rawEmojis)) {
      continue;
    }
    const emojis: string[] = [];
    for (const rawEmoji of rawEmojis) {
      if (typeof rawEmoji !== 'string') continue;
      const emoji = rawEmoji.trim();
      if (!emoji || emoji.length > 32 || emojis.includes(emoji)) continue;
      emojis.push(emoji);
      if (emojis.length >= 24) break;
    }
    if (emojis.length > 0) {
      out[targetId] = emojis;
      count += 1;
    }
  }
  return count > 0 ? out : undefined;
}

const PA_TOOL_SEPARATORS = /__|[./:]\s*|\s+/;
const AGY_SINGLE_UNDERSCORE_PA_TOOL_RE =
  /^mcp_([a-z0-9_-]+)_(lody_pa_[a-z0-9_]+)$/i;
const AGY_SINGLE_UNDERSCORE_DELEGATION_RE =
  /^mcp_([a-z0-9_-]+)_(lody_session_(?:create|chat))$/i;

function splitLodyToolName(
  name: string,
): { server: string | null; tool: string } | null {
  const trimmed = name.trim();
  if (!trimmed) return null;
  if (!trimmed.includes('__')) {
    const agyPa = trimmed.match(AGY_SINGLE_UNDERSCORE_PA_TOOL_RE);
    if (agyPa && agyPa[1] && agyPa[2]) {
      return { server: agyPa[1].toLowerCase(), tool: agyPa[2].toLowerCase() };
    }
    const agyDelegation = trimmed.match(AGY_SINGLE_UNDERSCORE_DELEGATION_RE);
    if (agyDelegation && agyDelegation[1] && agyDelegation[2]) {
      return {
        server: agyDelegation[1].toLowerCase(),
        tool: agyDelegation[2].toLowerCase(),
      };
    }
  }
  const parts = trimmed
    .split(PA_TOOL_SEPARATORS)
    .filter((part) => part.length > 0);
  const tool = parts.at(-1);
  if (!tool || parts.length > 4) return null;
  const server = parts.length >= 2 ? (parts.at(-2) ?? null) : null;
  return {
    server: server ? server.toLowerCase() : null,
    tool: tool.toLowerCase(),
  };
}

function isCodexEnvelope(
  raw: unknown,
): raw is { server: string; tool: string; arguments?: unknown } {
  const rec = asRecord(raw);
  return (
    rec !== undefined &&
    typeof rec.server === 'string' &&
    typeof rec.tool === 'string'
  );
}

function matchToolCandidates(item: {
  toolName?: unknown;
  title?: unknown;
  name?: unknown;
  rawInput?: unknown;
}): Array<{ server: string | null; tool: string }> {
  if (isCodexEnvelope(item.rawInput)) {
    return [
      {
        server: item.rawInput.server.toLowerCase(),
        tool: item.rawInput.tool.toLowerCase(),
      },
    ];
  }
  const candidates: Array<{ server: string | null; tool: string }> = [];
  for (const name of [item.toolName, item.title, item.name]) {
    if (typeof name !== 'string') continue;
    const split = splitLodyToolName(name);
    if (!split) continue;
    if (name === item.toolName && split.server !== null) {
      return [split];
    }
    candidates.push(split);
  }
  return candidates;
}

export function isPaSayToolItem(item: {
  toolCallId?: unknown;
  toolName?: unknown;
  title?: unknown;
  name?: unknown;
  rawInput?: unknown;
  _meta?: unknown;
}): boolean {
  if (
    typeof item.toolCallId === 'string' &&
    item.toolCallId.startsWith('pa_say_')
  ) {
    return true;
  }
  const metaLody = asRecord(asRecord(item._meta)?.lody);
  if (metaLody?.paSay !== undefined) {
    return true;
  }
  for (const { server, tool } of matchToolCandidates(item)) {
    if ((server === null || server === 'lody') && tool === 'lody_pa_say') {
      return true;
    }
  }
  return false;
}

export function matchPaDelegationToolItem(item: {
  toolName?: unknown;
  title?: unknown;
  name?: unknown;
  rawInput?: unknown;
}): 'create' | 'chat' | null {
  for (const { server, tool } of matchToolCandidates(item)) {
    if (server !== null && server !== 'lody') continue;
    if (tool === 'lody_session_create') return 'create';
    if (tool === 'lody_session_chat') return 'chat';
  }
  return null;
}

type PartialStringResult = {
  value: string;
  endIndex: number;
  closed: boolean;
};

function readPartialJsonString(
  src: string,
  startQuoteIdx: number,
): PartialStringResult {
  let out = '';
  let i = startQuoteIdx + 1;
  while (i < src.length) {
    const ch = src[i]!;
    if (ch === '"') {
      return { value: out, endIndex: i + 1, closed: true };
    }
    if (ch === '\\') {
      if (i + 1 >= src.length) {
        return { value: out, endIndex: src.length, closed: false };
      }
      const esc = src[i + 1]!;
      if (esc === '"') {
        out += '"';
        i += 2;
      } else if (esc === '\\') {
        out += '\\';
        i += 2;
      } else if (esc === '/') {
        out += '/';
        i += 2;
      } else if (esc === 'b') {
        out += '\b';
        i += 2;
      } else if (esc === 'f') {
        out += '\f';
        i += 2;
      } else if (esc === 'n') {
        out += '\n';
        i += 2;
      } else if (esc === 'r') {
        out += '\r';
        i += 2;
      } else if (esc === 't') {
        out += '\t';
        i += 2;
      } else if (esc === 'u') {
        if (i + 6 > src.length) {
          return { value: out, endIndex: src.length, closed: false };
        }
        const hex = src.slice(i + 2, i + 6);
        if (/^[0-9a-fA-F]{4}$/.test(hex)) {
          out += String.fromCharCode(parseInt(hex, 16));
          i += 6;
        } else {
          i += 2;
        }
      } else {
        out += esc;
        i += 2;
      }
      continue;
    }
    out += ch;
    i += 1;
  }
  return { value: out, endIndex: src.length, closed: false };
}

function skipWhitespace(src: string, index: number): number {
  let i = index;
  while (i < src.length) {
    const code = src.charCodeAt(i);
    if (code === 32 || code === 9 || code === 10 || code === 13) {
      i += 1;
    } else {
      break;
    }
  }
  return i;
}

function skipJsonValue(src: string, index: number): number {
  const start = skipWhitespace(src, index);
  if (start >= src.length) return src.length;
  const ch = src[start]!;
  if (ch === '"') {
    return readPartialJsonString(src, start).endIndex;
  }
  if (ch === '{' || ch === '[') {
    const stack: string[] = [ch === '{' ? '}' : ']'];
    let i = start + 1;
    while (i < src.length && stack.length > 0) {
      const c = src[i]!;
      if (c === '"') {
        const res = readPartialJsonString(src, i);
        i = res.endIndex;
        if (!res.closed) return src.length;
        continue;
      }
      if (c === '{') {
        stack.push('}');
      } else if (c === '[') {
        stack.push(']');
      } else if (c === stack[stack.length - 1]) {
        stack.pop();
      }
      i += 1;
    }
    return i;
  }
  let i = start;
  while (i < src.length) {
    const c = src[i]!;
    if (c === ',' || c === '}' || c === ']' || /\s/.test(c)) break;
    i += 1;
  }
  return i;
}

type ParsedStreamingPaSay = {
  parts: string[];
  replyTo?: string;
  react?: string;
  end?: boolean;
};

function parseStreamingPaSayObject(
  record: Record<string, unknown>,
  depth = 0,
): ParsedStreamingPaSay {
  if (depth > 4) return { parts: [] };
  if (record.arguments !== undefined) {
    const nested = parseStreamingPaSayInputInternal(
      record.arguments,
      depth + 1,
    );
    if (
      nested.parts.length > 0 ||
      nested.react !== undefined ||
      nested.end === true
    ) {
      return nested;
    }
  }
  if (record.input !== undefined) {
    const nested = parseStreamingPaSayInputInternal(record.input, depth + 1);
    if (
      nested.parts.length > 0 ||
      nested.react !== undefined ||
      nested.end === true
    ) {
      return nested;
    }
  }
  const parts: string[] = [];
  if (Array.isArray(record.parts)) {
    for (const part of record.parts) {
      if (typeof part === 'string' && part.trim().length > 0) {
        parts.push(part);
      }
    }
  }
  if (parts.length === 0) {
    const fallbackText =
      typeof record.text === 'string'
        ? record.text
        : typeof record.message === 'string'
          ? record.message
          : undefined;
    if (fallbackText && fallbackText.trim().length > 0) {
      parts.push(fallbackText);
    }
  }
  const replyTo = nonEmptyString(record.replyTo);
  const react = nonEmptyString(record.react);
  const end = record.end === true ? true : undefined;
  return {
    parts,
    ...(replyTo ? { replyTo } : {}),
    ...(react ? { react } : {}),
    ...(end ? { end } : {}),
  };
}

function parseStreamingPaSayJsonString(
  raw: string,
  depth = 0,
): ParsedStreamingPaSay {
  if (depth > 4) return { parts: [] };
  const trimmed = raw.trim();
  if (!trimmed) return { parts: [] };
  if (trimmed.startsWith('{') && trimmed.endsWith('}')) {
    try {
      const parsed = JSON.parse(trimmed) as unknown;
      const rec = asRecord(parsed);
      if (rec) return parseStreamingPaSayObject(rec, depth + 1);
    } catch {
      // Fall through to incremental partial JSON scanner.
    }
  }

  let i = skipWhitespace(trimmed, 0);
  if (trimmed[i] !== '{') return { parts: [] };
  i += 1;

  const parts: string[] = [];
  let fallbackText: string | undefined;
  let replyTo: string | undefined;
  let react: string | undefined;
  let end: boolean | undefined;

  while (i < trimmed.length) {
    i = skipWhitespace(trimmed, i);
    if (i >= trimmed.length || trimmed[i] === '}') break;
    if (trimmed[i] === ',') {
      i += 1;
      continue;
    }
    if (trimmed[i] !== '"') break;
    const keyRes = readPartialJsonString(trimmed, i);
    i = keyRes.endIndex;
    if (!keyRes.closed) break;
    i = skipWhitespace(trimmed, i);
    if (trimmed[i] !== ':') break;
    i = skipWhitespace(trimmed, i + 1);
    if (i >= trimmed.length) break;

    const key = keyRes.value;
    if (key === 'parts') {
      if (trimmed[i] !== '[') {
        i = skipJsonValue(trimmed, i);
        continue;
      }
      i += 1;
      while (i < trimmed.length) {
        i = skipWhitespace(trimmed, i);
        if (i >= trimmed.length) break;
        if (trimmed[i] === ']') {
          i += 1;
          break;
        }
        if (trimmed[i] === ',') {
          i += 1;
          continue;
        }
        if (trimmed[i] === '"') {
          const itemRes = readPartialJsonString(trimmed, i);
          i = itemRes.endIndex;
          if (itemRes.value.trim().length > 0) {
            parts.push(itemRes.value);
          }
          if (!itemRes.closed) break;
        } else {
          i = skipJsonValue(trimmed, i);
        }
      }
      continue;
    }
    if (key === 'text' || key === 'message') {
      if (trimmed[i] === '"') {
        const textRes = readPartialJsonString(trimmed, i);
        i = textRes.endIndex;
        if (textRes.value.trim().length > 0) {
          fallbackText = textRes.value;
        }
        if (!textRes.closed) break;
      } else {
        i = skipJsonValue(trimmed, i);
      }
      continue;
    }
    if (key === 'replyTo' || key === 'react') {
      if (trimmed[i] === '"') {
        const strRes = readPartialJsonString(trimmed, i);
        i = strRes.endIndex;
        if (strRes.closed && strRes.value.trim().length > 0) {
          if (key === 'replyTo') replyTo = strRes.value.trim();
          else react = strRes.value.trim();
        }
        if (!strRes.closed) break;
      } else {
        i = skipJsonValue(trimmed, i);
      }
      continue;
    }
    if (key === 'end') {
      if (trimmed.startsWith('true', i)) {
        end = true;
        i += 4;
      } else {
        i = skipJsonValue(trimmed, i);
      }
      continue;
    }
    if (key === 'arguments' || key === 'input') {
      if (trimmed[i] === '"') {
        const argRes = readPartialJsonString(trimmed, i);
        i = argRes.endIndex;
        const nested = parseStreamingPaSayJsonString(argRes.value, depth + 1);
        if (
          nested.parts.length > 0 ||
          nested.react !== undefined ||
          nested.end === true
        ) {
          return nested;
        }
        if (!argRes.closed) break;
      } else if (trimmed[i] === '{') {
        const nested = parseStreamingPaSayJsonString(
          trimmed.slice(i),
          depth + 1,
        );
        if (
          nested.parts.length > 0 ||
          nested.react !== undefined ||
          nested.end === true
        ) {
          return nested;
        }
        i = skipJsonValue(trimmed, i);
      } else {
        i = skipJsonValue(trimmed, i);
      }
      continue;
    }
    i = skipJsonValue(trimmed, i);
  }

  if (parts.length === 0 && fallbackText) {
    parts.push(fallbackText);
  }
  return {
    parts,
    ...(replyTo ? { replyTo } : {}),
    ...(react ? { react } : {}),
    ...(end ? { end } : {}),
  };
}

function parseStreamingPaSayInputInternal(
  rawInput: unknown,
  depth = 0,
): ParsedStreamingPaSay {
  if (typeof rawInput === 'string') {
    return parseStreamingPaSayJsonString(rawInput, depth);
  }
  const rec = asRecord(rawInput);
  if (rec) {
    return parseStreamingPaSayObject(rec, depth);
  }
  return { parts: [] };
}

/**
 * Tolerant incremental parser for streaming `lody_pa_say` `rawInput`
 * (supports partial unclosed JSON strings, escape truncation, parsed objects,
 * `{ text }`, and Codex/MCP argument wrappers).
 */
export function parseStreamingPaSayParts(rawInput: unknown): string[] {
  return parseStreamingPaSayInputInternal(rawInput).parts;
}

function parseIsoTimestampMs(value: unknown): number | undefined {
  if (typeof value === 'number' && Number.isFinite(value) && value > 0) {
    return value;
  }
  if (typeof value !== 'string') return undefined;
  const trimmed = value.trim();
  if (!trimmed || trimmed.length > 64) return undefined;
  const parsed = Date.parse(trimmed);
  return Number.isFinite(parsed) ? parsed : undefined;
}

function parseAuthoritativePaSayRecord(
  record: Record<string, unknown>,
  siblingTimestamp?: unknown,
): {
  spokeId: string;
  parts: string[];
  timestampMs?: number;
  replyTo?: string;
  react?: string;
  end?: boolean;
} | null {
  const payload = asRecord(record.paSay) ?? record;
  const spokeId = nonEmptyString(payload.spokeId);
  if (!spokeId || spokeId.length > 128) return null;
  if (!Array.isArray(payload.parts)) return null;
  const parts: string[] = [];
  for (const part of payload.parts) {
    if (typeof part !== 'string') continue;
    if (part.length > 64 * 1024) parts.push(part.slice(0, 64 * 1024));
    else parts.push(part);
    if (parts.length >= 32) break;
  }
  const replyTo = nonEmptyString(payload.replyTo);
  const react = nonEmptyString(payload.react);
  const end = payload.end === true ? true : undefined;
  const timestampMs =
    parseIsoTimestampMs(siblingTimestamp) ??
    parseIsoTimestampMs(record.paSayTimestamp) ??
    parseIsoTimestampMs(payload.timestamp);
  return {
    spokeId,
    parts,
    ...(timestampMs !== undefined ? { timestampMs } : {}),
    ...(replyTo ? { replyTo } : {}),
    ...(react ? { react } : {}),
    ...(end ? { end } : {}),
  };
}

export function extractPaSayFromToolItem(
  item: {
    toolCallId?: unknown;
    itemId?: unknown;
    toolName?: unknown;
    title?: unknown;
    name?: unknown;
    status?: unknown;
    _meta?: unknown;
    rawInput?: unknown;
    rawOutput?: unknown;
    content?: unknown;
  },
  fallbackTimestampMs: number,
): PaSaySummary | null {
  if (item.status === 'failed') return null;
  let toolCallId = 'fallback';
  if (typeof item.toolCallId === 'string' && item.toolCallId.length > 0) {
    toolCallId = item.toolCallId;
  } else if (typeof item.itemId === 'string' && item.itemId.length > 0) {
    toolCallId = item.itemId;
  }
  const streaming = item.status !== 'completed';

  const metaLody = asRecord(asRecord(item._meta)?.lody);
  if (metaLody?.paSay !== undefined) {
    const fromMeta = parseAuthoritativePaSayRecord(
      metaLody,
      metaLody.paSayTimestamp,
    );
    if (fromMeta) {
      const isSynthetic = toolCallId.startsWith('pa_say_');
      const provisionalId = provisionalPaSaySpokeId(toolCallId);
      return {
        spokeId: fromMeta.spokeId,
        parts: fromMeta.parts,
        timestampMs: fromMeta.timestampMs ?? fallbackTimestampMs,
        streaming: false,
        authoritative: isSynthetic || fromMeta.spokeId !== provisionalId,
        ...(fromMeta.replyTo ? { replyTo: fromMeta.replyTo } : {}),
        ...(fromMeta.react ? { react: fromMeta.react } : {}),
        ...(fromMeta.end ? { end: true } : {}),
      };
    }
  }

  if (!isPaSayToolItem(item)) return null;

  const rawOut = asRecord(item.rawOutput);
  if (rawOut) {
    const parsedOut = parseAuthoritativePaSayRecord(rawOut);
    if (parsedOut) {
      return {
        spokeId: parsedOut.spokeId,
        parts: parsedOut.parts,
        timestampMs: parsedOut.timestampMs ?? fallbackTimestampMs,
        streaming: false,
        authoritative: true,
        ...(parsedOut.replyTo ? { replyTo: parsedOut.replyTo } : {}),
        ...(parsedOut.react ? { react: parsedOut.react } : {}),
        ...(parsedOut.end ? { end: true } : {}),
      };
    }
  }

  if (Array.isArray(item.content)) {
    for (const block of item.content) {
      const rec = asRecord(block);
      const inner = asRecord(rec?.content);
      const text =
        rec?.type === 'content' &&
        inner?.type === 'text' &&
        typeof inner.text === 'string'
          ? inner.text.trim()
          : undefined;
      if (text && text.startsWith('{')) {
        try {
          const decoded = asRecord(JSON.parse(text));
          if (decoded) {
            const parsed = parseAuthoritativePaSayRecord(decoded);
            if (parsed) {
              return {
                spokeId: parsed.spokeId,
                parts: parsed.parts,
                timestampMs: parsed.timestampMs ?? fallbackTimestampMs,
                streaming: false,
                authoritative: true,
                ...(parsed.replyTo ? { replyTo: parsed.replyTo } : {}),
                ...(parsed.react ? { react: parsed.react } : {}),
                ...(parsed.end ? { end: true } : {}),
              };
            }
          }
        } catch {
          continue;
        }
      }
    }
  }

  const fromInput = parseStreamingPaSayInputInternal(item.rawInput);
  if (
    fromInput.parts.length === 0 &&
    !fromInput.react &&
    fromInput.end !== true
  ) {
    return null;
  }
  return {
    spokeId: provisionalPaSaySpokeId(toolCallId),
    parts: fromInput.parts,
    timestampMs: fallbackTimestampMs,
    streaming,
    authoritative: false,
    ...(fromInput.replyTo ? { replyTo: fromInput.replyTo } : {}),
    ...(fromInput.react ? { react: fromInput.react } : {}),
    ...(fromInput.end ? { end: true } : {}),
  };
}

function parseJsonObjectString(
  text: string,
): Record<string, unknown> | undefined {
  const trimmed = text.trim();
  if (!trimmed.startsWith('{')) return undefined;
  try {
    return asRecord(JSON.parse(trimmed));
  } catch {
    return undefined;
  }
}

export function extractPaDelegationCardsFromToolItem(item: {
  toolName?: unknown;
  title?: unknown;
  name?: unknown;
  status?: unknown;
  rawInput?: unknown;
  rawOutput?: unknown;
  content?: unknown;
}): PaDelegationCardSummary[] {
  const kind = matchPaDelegationToolItem(item);
  if (!kind) return [];
  let defaultStatus: PaDelegationCardSummary['status'] = 'running';
  if (item.status === 'failed') defaultStatus = 'failed';
  else if (item.status === 'completed') defaultStatus = 'succeeded';

  let inputRecord = asRecord(item.rawInput);
  if (isCodexEnvelope(item.rawInput)) {
    inputRecord = asRecord(item.rawInput.arguments) ?? inputRecord;
  } else if (typeof item.rawInput === 'string') {
    inputRecord = parseJsonObjectString(item.rawInput);
  }
  const inputOperationId = pickNonEmptyString(inputRecord?.operationId);
  const fallbackTitle = pickNonEmptyString(
    inputRecord?.title,
    inputRecord?.sessionTitle,
    inputRecord?.prompt,
    inputRecord?.task,
  )?.slice(0, 120);

  const outputRecords: Record<string, unknown>[] = [];
  const rawOut =
    asRecord(item.rawOutput) ??
    (typeof item.rawOutput === 'string'
      ? parseJsonObjectString(item.rawOutput)
      : undefined);
  if (rawOut) outputRecords.push(rawOut);
  if (Array.isArray(item.content)) {
    for (const block of item.content) {
      const rec = asRecord(block);
      const inner = asRecord(rec?.content);
      if (
        rec?.type === 'content' &&
        inner?.type === 'text' &&
        typeof inner.text === 'string'
      ) {
        const parsed = parseJsonObjectString(inner.text);
        if (parsed) outputRecords.push(parsed);
      } else if (
        rec?.type === 'terminal_output' &&
        typeof rec.output === 'string'
      ) {
        const parsed = parseJsonObjectString(rec.output);
        if (parsed) outputRecords.push(parsed);
      }
    }
  }

  const cards: PaDelegationCardSummary[] = [];
  const seenKeys = new Set<string>();
  const addCard = (
    sessionIdRaw: unknown,
    titleRaw?: unknown,
    detailRaw?: unknown,
    itemStatusRaw?: unknown,
    operationIdRaw?: unknown,
  ) => {
    const sessionId = pickNonEmptyString(sessionIdRaw);
    if (!sessionId) return;
    const operationId = pickNonEmptyString(operationIdRaw, inputOperationId);
    const dedupKey = `${operationId ?? ''}\0${sessionId}`;
    if (seenKeys.has(dedupKey)) return;
    seenKeys.add(dedupKey);
    let derivedStatus = defaultStatus;
    if (itemStatusRaw === 'failed') {
      derivedStatus = 'failed';
    } else if (itemStatusRaw === 'succeeded' || itemStatusRaw === 'completed') {
      derivedStatus = 'succeeded';
    } else if (
      itemStatusRaw === 'running' ||
      itemStatusRaw === 'active' ||
      itemStatusRaw === 'pending'
    ) {
      derivedStatus = 'running';
    }
    const title = pickNonEmptyString(titleRaw, fallbackTitle);
    const detail = pickNonEmptyString(detailRaw)?.slice(0, 240);
    cards.push({
      kind,
      sessionId,
      ...(operationId ? { operationId } : {}),
      ...(title ? { title } : {}),
      status: derivedStatus,
      ...(detail ? { detail } : {}),
    });
  };

  for (const rec of outputRecords) {
    const nestedSession = asRecord(rec.session);
    const nestedTarget = asRecord(rec.target);
    const nestedOperation = asRecord(rec.operation);
    const recOperationId = pickNonEmptyString(
      rec.operationId,
      nestedOperation?.operationId,
      nestedOperation?.id,
      inputOperationId,
    );
    const directId = pickNonEmptyString(
      rec.sessionId,
      rec.createdSessionId,
      rec.targetSessionId,
      nestedSession?.id,
      nestedTarget?.sessionId,
    );
    if (directId) {
      addCard(
        directId,
        pickNonEmptyString(
          rec.title,
          rec.sessionTitle,
          nestedSession?.title,
          nestedTarget?.title,
        ),
        pickNonEmptyString(
          rec.reply,
          rec.output,
          rec.summary,
          rec.error,
          rec.message,
        ),
        rec.status,
        recOperationId,
      );
    }
    for (const listKey of [
      'items',
      'results',
      'sessions',
      'targets',
    ] as const) {
      const list = rec[listKey];
      if (!Array.isArray(list)) continue;
      for (const entry of list) {
        const row = asRecord(entry);
        if (!row) continue;
        const rowTarget = asRecord(row.target);
        const rowOutput = asRecord(row.output);
        const rowError = asRecord(row.error);
        addCard(
          pickNonEmptyString(
            row.sessionId,
            row.createdSessionId,
            row.id,
            rowTarget?.sessionId,
          ),
          pickNonEmptyString(row.title, row.label, rowTarget?.title),
          pickNonEmptyString(
            row.reply,
            rowOutput?.text,
            rowError?.message,
            row.error,
          ),
          row.status,
          pickNonEmptyString(row.operationId, recOperationId),
        );
      }
    }
  }

  if (cards.length === 0 && kind === 'chat') {
    const inputSessionId = pickNonEmptyString(
      inputRecord?.sessionId,
      inputRecord?.targetSessionId,
    );
    if (inputSessionId) {
      addCard(
        inputSessionId,
        fallbackTitle,
        undefined,
        undefined,
        inputOperationId,
      );
    }
  }
  return cards;
}

function summarizeWakeupText(
  items: readonly Record<string, unknown>[] | undefined,
): { firstLine?: string; detail?: string } {
  if (!Array.isArray(items) || items.length === 0) return {};
  const texts: string[] = [];
  for (const item of items) {
    if (item?.type === 'text' && typeof item.text === 'string') {
      const trimmed = item.text.trim();
      if (trimmed) texts.push(trimmed);
    }
  }
  if (texts.length === 0) return {};
  const detail = texts.join('\n\n').slice(0, 4_000);
  const firstLine = detail.split('\n')[0]?.trim().slice(0, 120);
  return { firstLine, detail };
}

/**
 * Option A non-human wakeup classifier for PA user turns:
 * - `pa-react-*` -> `{ kind: 'hidden_reaction' }` (never render as user bubble)
 * - automation / schedule / agent / operation completion receipts -> `{ kind: 'wakeup', source, summary, detail }`
 * - ordinary human messages -> `null`
 */
export function classifyPaUserWakeup(entry: {
  id?: unknown;
  role?: unknown;
  inputOrigin?: unknown;
  scheduleRun?: unknown;
  author?: unknown;
  inputConfig?: unknown;
  items?: readonly Record<string, unknown>[];
}): PaUserWakeupSummary | null {
  if (entry.role !== undefined && entry.role !== 'user') return null;
  if (isPaReactTurnId(entry.id)) {
    return { kind: 'hidden_reaction' };
  }

  const inputConfig = asRecord(entry.inputConfig);
  const author = asRecord(entry.author);
  const items = Array.isArray(entry.items) ? entry.items : [];
  const { firstLine, detail } = summarizeWakeupText(items);

  const rawAutomation = inputConfig?._lodyAutomation;
  if (rawAutomation) {
    const autoRec = asRecord(rawAutomation);
    const source =
      pickNonEmptyString(
        autoRec?.source,
        autoRec?.kind,
        autoRec?.trigger,
        autoRec?.label,
      ) ?? 'automation';
    const summary =
      pickNonEmptyString(
        autoRec?.summary,
        autoRec?.scheduleTitle,
        autoRec?.reason,
        autoRec?.label,
        firstLine,
      )?.slice(0, 120) ?? source;
    return {
      kind: 'wakeup',
      source,
      summary,
      ...(detail ? { detail } : {}),
    };
  }

  const scheduleRun = entry.scheduleRun ?? inputConfig?.scheduleRun;
  if (scheduleRun) {
    const schedRec = asRecord(scheduleRun);
    const summary =
      pickNonEmptyString(
        schedRec?.title,
        schedRec?.scheduleTitle,
        schedRec?.name,
        firstLine,
      )?.slice(0, 120) ?? 'schedule';
    return {
      kind: 'wakeup',
      source: 'schedule',
      summary,
      ...(detail ? { detail } : {}),
    };
  }

  const receiptItem = items.find(
    (item) =>
      item?.type === 'operation_completion' ||
      item?.type === 'operation_completion_batch',
  );
  if (receiptItem) {
    const op = asRecord(receiptItem.operation);
    const summary =
      pickNonEmptyString(
        op?.title,
        op?.summary,
        op?.reply,
        receiptItem.operationKind,
        firstLine,
      )?.slice(0, 120) ?? 'operation';
    return {
      kind: 'wakeup',
      source: 'receipt',
      summary,
      ...(detail ? { detail } : {}),
    };
  }

  const inputOrigin = nonEmptyString(
    entry.inputOrigin ?? inputConfig?._lodyInputOrigin,
  );
  const isAgentAuthor = author?.kind === 'agent';
  if (
    isAgentAuthor ||
    inputOrigin === 'agent' ||
    inputOrigin === 'automation' ||
    inputOrigin === 'schedule' ||
    inputOrigin === 'system'
  ) {
    const source =
      pickNonEmptyString(author?.roleName, author?.name, inputOrigin) ??
      'agent';
    const summary = (firstLine ?? source).slice(0, 120);
    return {
      kind: 'wakeup',
      source,
      summary,
      ...(detail ? { detail } : {}),
    };
  }

  return null;
}
