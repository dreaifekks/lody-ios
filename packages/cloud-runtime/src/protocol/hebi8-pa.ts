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
  timestampMs?: number;
  streaming: boolean;
  authoritative?: boolean;
  interactive?: boolean;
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

const HIGH_SURROGATE_RE = /[\ud800-\udbff]/;

export function codePointLength(str: string): number {
  const units = str.length;
  if (!HIGH_SURROGATE_RE.test(str)) return units;
  let count = units;
  for (let i = 0; i < units - 1; i += 1) {
    if (
      (str.charCodeAt(i) & 0xfc00) === 0xd800 &&
      (str.charCodeAt(i + 1) & 0xfc00) === 0xdc00
    ) {
      count -= 1;
      i += 1;
    }
  }
  return count;
}

export function isCodePointLengthAtMost(str: string, max: number): boolean {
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

export function sanitizeWellFormedUtf16(str: string): string {
  const units = str.length;
  for (let i = 0; i < units; i += 1) {
    const code = str.charCodeAt(i);
    if ((code & 0xf800) !== 0xd800) continue;
    if (
      (code & 0xfc00) === 0xd800 &&
      i + 1 < units &&
      (str.charCodeAt(i + 1) & 0xfc00) === 0xdc00
    ) {
      i += 1;
      continue;
    }
    let out = str.slice(0, i);
    for (let j = i; j < units; j += 1) {
      const c = str.charCodeAt(j);
      if (
        (c & 0xfc00) === 0xd800 &&
        j + 1 < units &&
        (str.charCodeAt(j + 1) & 0xfc00) === 0xdc00
      ) {
        out += str.slice(j, j + 2);
        j += 1;
      } else if ((c & 0xf800) === 0xd800) {
        out += '\ufffd';
      } else {
        out += str[j]!;
      }
    }
    return out;
  }
  return str;
}

export function sliceUtf16PrefixWellFormed(
  str: string,
  maxUnits: number,
): string {
  if (maxUnits <= 0 || str.length === 0) return '';
  let end = Math.min(str.length, maxUnits);
  if (
    end > 0 &&
    end < str.length &&
    (str.charCodeAt(end - 1) & 0xfc00) === 0xd800 &&
    (str.charCodeAt(end) & 0xfc00) === 0xdc00
  ) {
    end -= 1;
  }
  return sanitizeWellFormedUtf16(str.slice(0, end));
}

export function sliceUtf16SuffixWellFormed(
  str: string,
  maxUnits: number,
): string {
  if (maxUnits <= 0 || str.length === 0) return '';
  let start = Math.max(0, str.length - maxUnits);
  if (
    start > 0 &&
    start < str.length &&
    (str.charCodeAt(start) & 0xfc00) === 0xdc00 &&
    (str.charCodeAt(start - 1) & 0xfc00) === 0xd800
  ) {
    start += 1;
  }
  return sanitizeWellFormedUtf16(str.slice(start));
}

export function sliceCodePoints(str: string, maxCodePoints: number): string {
  if (maxCodePoints <= 0) return '';
  const clean = sanitizeWellFormedUtf16(str);
  const units = clean.length;
  if (units <= maxCodePoints) return clean;
  let count = 0;
  let i = 0;
  while (i < units && count < maxCodePoints) {
    if (
      i + 1 < units &&
      (clean.charCodeAt(i) & 0xfc00) === 0xd800 &&
      (clean.charCodeAt(i + 1) & 0xfc00) === 0xdc00
    ) {
      i += 2;
    } else {
      i += 1;
    }
    count += 1;
  }
  return i >= units ? clean : clean.slice(0, i);
}

function asRecord(value: unknown): Record<string, unknown> | undefined {
  if (!value || typeof value !== 'object' || Array.isArray(value)) {
    return undefined;
  }
  return value as Record<string, unknown>;
}

function nonEmptyString(value: unknown): string | undefined {
  if (typeof value !== 'string') return undefined;
  const trimmed = sanitizeWellFormedUtf16(value.trim());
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
    const trimmed = sanitizeWellFormedUtf16(item.trim());
    if (!trimmed || trimmed.length > 16 || deduped.includes(trimmed)) {
      continue;
    }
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
    !isCodePointLengthAtMost(paSessionId, 256) ||
    !hostMachineId ||
    !isCodePointLengthAtMost(hostMachineId, 256)
  ) {
    return null;
  }

  const rawLegacyBoardsMode = record.legacyBoardsMode ?? 'readonly';
  if (
    rawLegacyBoardsMode !== 'readonly' &&
    rawLegacyBoardsMode !== 'hidden' &&
    rawLegacyBoardsMode !== 'active'
  ) {
    return null;
  }
  const legacyBoardsMode: PaLegacyBoardsMode = rawLegacyBoardsMode;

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
  const slicedDisplayName = rawDisplayName
    ? sliceUtf16PrefixWellFormed(rawDisplayName, 48).trim()
    : '';
  const displayName = slicedDisplayName || HEBI8_PA_TITLE;

  const avatar =
    typeof record.avatar === 'string'
      ? sliceUtf16PrefixWellFormed(record.avatar.trim(), 512).trim()
      : '';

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
  _syncedConfigCount = 0,
): LanHubHostingKind | undefined {
  const role = asRecord(lanHubRole);
  if (!role) return undefined;
  if (role.hosting === 'hub_only') return 'hub_only';
  if (role.hosting === 'hub_and_agent') return 'hub_and_agent';
  if (role.hosting === true) {
    return lanAgentCount > 0 ? 'hub_and_agent' : 'hub_only';
  }
  return undefined;
}

/**
 * Filters out `--no-agent` hub-only machines (hosting without active `lanAgents`)
 * and non-hub machines whose synced agent catalog has zero agents
 * (1:1 with `@lody/shared` `isEligiblePaHostMachine`).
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
  if (
    input.lanHubHosting === 'hub_only' ||
    (input.lanHubHosting === true && lanAgentCount === 0)
  ) {
    return false;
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
  const tail = sliceUtf16SuffixWellFormed(toolCallId, 8);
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
  if (!targetId || !isCodePointLengthAtMost(targetId, 256)) return undefined;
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
    typeof record.quote === 'string'
      ? sliceCodePoints(record.quote, 1_000)
      : '';
  const linkedSessionId = nonEmptyString(record.linkedSessionId);
  return {
    targetId,
    from,
    ...(linkedSessionId && isCodePointLengthAtMost(linkedSessionId, 256)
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
    const targetId = sanitizeWellFormedUtf16(rawTarget.trim());
    if (
      !targetId ||
      !isCodePointLengthAtMost(targetId, 256) ||
      !Array.isArray(rawEmojis)
    ) {
      continue;
    }
    const emojis: string[] = [];
    for (const rawEmoji of rawEmojis) {
      if (typeof rawEmoji !== 'string') continue;
      const emoji = sanitizeWellFormedUtf16(rawEmoji.trim());
      if (
        !emoji ||
        !isCodePointLengthAtMost(emoji, 32) ||
        emojis.includes(emoji)
      ) {
        continue;
      }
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
const SINGLE_UNDERSCORE_LODY_TOOL_RE = /^mcp_([a-z0-9_-]+)_(lody_[a-z0-9_]+)$/i;

function splitPaToolName(
  name: string,
): { server: string | null; tool: string } | null {
  const trimmed = name.trim();
  if (!trimmed) return null;
  if (!trimmed.includes('__')) {
    const agyMatch = trimmed.match(AGY_SINGLE_UNDERSCORE_PA_TOOL_RE);
    if (agyMatch && agyMatch[1] && agyMatch[2]) {
      return {
        server: agyMatch[1].toLowerCase(),
        tool: agyMatch[2].toLowerCase(),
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

function splitDelegationToolName(
  name: string,
): { server: string | null; tool: string } | null {
  const trimmed = name.trim();
  if (!trimmed) return null;
  if (!trimmed.includes('__')) {
    const agyMatch = trimmed.match(SINGLE_UNDERSCORE_LODY_TOOL_RE);
    if (agyMatch && agyMatch[1] && agyMatch[2]) {
      return {
        server: agyMatch[1].toLowerCase(),
        tool: agyMatch[2].toLowerCase(),
      };
    }
  }
  const parts = trimmed
    .split(PA_TOOL_SEPARATORS)
    .filter((part) => part.length > 0);
  const tool = parts.at(-1);
  if (!tool || parts.length > 4) return null;
  const server = parts.length >= 2 ? (parts.at(-2) ?? null) : null;
  return { server, tool };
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

function extractCodexToolArguments(rawInput: unknown): unknown {
  if (!rawInput) return undefined;
  if (isCodexEnvelope(rawInput)) {
    const args = rawInput.arguments;
    if (typeof args === 'string') {
      try {
        return JSON.parse(args) as unknown;
      } catch {
        return undefined;
      }
    }
    return args;
  }
  return rawInput;
}

function paToolNameCandidates(item: {
  toolName?: unknown;
  title?: unknown;
  rawInput?: unknown;
}): Array<{ server: string | null; tool: string }> {
  if (isCodexEnvelope(item.rawInput)) {
    return [{ server: item.rawInput.server, tool: item.rawInput.tool }];
  }
  const candidates: Array<{ server: string | null; tool: string }> = [];
  for (const name of [item.toolName, item.title]) {
    if (typeof name !== 'string') continue;
    const split = splitPaToolName(name);
    if (!split) continue;
    if (name === item.toolName && split.server !== null) {
      return [split];
    }
    candidates.push(split);
  }
  return candidates;
}

function delegationToolNameCandidates(item: {
  toolName?: unknown;
  title?: unknown;
  rawInput?: unknown;
}): Array<{ server: string | null; tool: string }> {
  if (isCodexEnvelope(item.rawInput)) {
    return [{ server: item.rawInput.server, tool: item.rawInput.tool }];
  }
  const candidates: Array<{ server: string | null; tool: string }> = [];
  for (const name of [item.toolName, item.title]) {
    if (typeof name !== 'string') continue;
    const split = splitDelegationToolName(name);
    if (!split) continue;
    if (name === item.toolName && split.server !== null) {
      return [split];
    }
    candidates.push(split);
  }
  return candidates;
}

export function isPaSayToolCallName(item: {
  toolName?: unknown;
  title?: unknown;
  rawInput?: unknown;
}): boolean {
  for (const { server, tool } of paToolNameCandidates(item)) {
    if ((server === null || server === 'lody') && tool === 'lody_pa_say') {
      return true;
    }
  }
  return false;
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
  if (isPaSayToolCallName(item)) {
    return true;
  }
  return parseAuthoritativePaSayMeta(item._meta) !== null;
}

export function matchPaDelegationToolItem(item: {
  toolName?: unknown;
  title?: unknown;
  name?: unknown;
  rawInput?: unknown;
}): 'create' | 'chat' | null {
  for (const { server, tool } of delegationToolNameCandidates(item)) {
    if (server !== null && server !== 'lody') continue;
    if (tool === 'lody_session_create') return 'create';
    if (tool === 'lody_session_chat') return 'chat';
  }
  return null;
}

export const PA_SAY_SPLIT_THRESHOLD_CHARS = 280;
export const PA_SAY_MAX_SPLIT_PARTS = 16;

const MD_FENCE_OPEN_RE = /^[ \t]*(`{3,}|~{3,})(.*)$/;
const MD_LIST_ITEM_RE = /^[ \t]*(?:[-*+]|\d+[.)])\s+/;
const MD_INDENTED_CONT_RE = /^(?: {2,}|\t)\S/;
const MD_INDENTED_CODE_RE = /^(?: {4}|\t)\S/;
const MD_BLOCKQUOTE_RE = /^[ \t]*>/;
const MD_HEADING_RE = /^ {0,3}#{1,6}(?:\s|$)/;
const MD_TABLE_SEP_RE = /^\|?[\s:-]+\|[\s|:-]*$/;

function trimOuterBlankLines(text: string): string {
  const cleanText = sanitizeWellFormedUtf16(text);
  const lines = cleanText.replace(/\r\n/g, '\n').split('\n');
  let start = 0;
  while (start < lines.length && lines[start]!.trim().length === 0) {
    start += 1;
  }
  let end = lines.length;
  while (end > start && lines[end - 1]!.trim().length === 0) {
    end -= 1;
  }
  if (start >= end) return '';
  return lines.slice(start, end).join('\n');
}

function isMarkdownTableLine(line: string): boolean {
  const trimmed = line.trim();
  if (!trimmed.includes('|')) return false;
  return (
    trimmed.startsWith('|') ||
    trimmed.endsWith('|') ||
    MD_TABLE_SEP_RE.test(trimmed)
  );
}

function splitPartIntoAtomicMarkdownBlocks(text: string): string[] {
  const lines = text.split('\n');
  const rawBlocks: string[] = [];
  let currentLines: string[] = [];
  let fenceChar: '`' | '~' | null = null;
  let fenceLen = 0;

  const flushRaw = () => {
    let start = 0;
    while (
      start < currentLines.length &&
      currentLines[start]!.trim().length === 0
    ) {
      start += 1;
    }
    let end = currentLines.length;
    while (end > start && currentLines[end - 1]!.trim().length === 0) {
      end -= 1;
    }
    if (start < end) {
      rawBlocks.push(currentLines.slice(start, end).join('\n'));
    }
    currentLines = [];
  };

  for (const line of lines) {
    if (fenceChar !== null) {
      currentLines.push(line);
      const trimmed = line.trim();
      if (
        trimmed.length >= fenceLen &&
        trimmed.startsWith(fenceChar.repeat(fenceLen)) &&
        Array.from(trimmed).every((ch) => ch === fenceChar)
      ) {
        fenceChar = null;
        fenceLen = 0;
      }
      continue;
    }

    if (line.trim().length === 0) {
      flushRaw();
      continue;
    }

    const fenceMatch = line.match(MD_FENCE_OPEN_RE);
    if (fenceMatch && fenceMatch[1]) {
      const marker = fenceMatch[1];
      const info = fenceMatch[2] ?? '';
      if (marker[0] === '~' || !info.includes('`')) {
        fenceChar = marker[0] as '`' | '~';
        fenceLen = marker.length;
      }
    }
    currentLines.push(line);
  }
  flushRaw();

  if (rawBlocks.length <= 1) return rawBlocks;

  type AtomicBlock = {
    text: string;
    isList: boolean;
    endsWithHeading: boolean;
    endsWithBlockquote: boolean;
    endsWithTable: boolean;
    endsWithIndentedCode: boolean;
  };

  const describeBlock = (blockText: string): AtomicBlock => {
    const blockLines = blockText.split('\n');
    const first = blockLines[0] ?? '';
    const last = blockLines[blockLines.length - 1] ?? '';
    return {
      text: blockText,
      isList: MD_LIST_ITEM_RE.test(first) || MD_LIST_ITEM_RE.test(last),
      endsWithHeading: blockLines.length === 1 && MD_HEADING_RE.test(last),
      endsWithBlockquote: MD_BLOCKQUOTE_RE.test(last),
      endsWithTable: isMarkdownTableLine(last),
      endsWithIndentedCode: MD_INDENTED_CODE_RE.test(last),
    };
  };

  const atomic: AtomicBlock[] = [describeBlock(rawBlocks[0]!)];
  for (let i = 1; i < rawBlocks.length; i += 1) {
    const nextText = rawBlocks[i]!;
    const nextLines = nextText.split('\n');
    const nextFirst = nextLines[0] ?? '';
    const nextLast = nextLines[nextLines.length - 1] ?? '';
    const prev = atomic[atomic.length - 1]!;

    const mergeWithPrev =
      prev.endsWithHeading ||
      (prev.isList &&
        (MD_LIST_ITEM_RE.test(nextFirst) ||
          MD_INDENTED_CONT_RE.test(nextFirst))) ||
      (prev.endsWithBlockquote && MD_BLOCKQUOTE_RE.test(nextFirst)) ||
      (prev.endsWithTable && isMarkdownTableLine(nextFirst)) ||
      (prev.endsWithIndentedCode && MD_INDENTED_CODE_RE.test(nextFirst));

    if (mergeWithPrev) {
      const mergedText = `${prev.text}\n\n${nextText}`;
      atomic[atomic.length - 1] = {
        text: mergedText,
        isList: prev.isList || MD_LIST_ITEM_RE.test(nextLast),
        endsWithHeading: false,
        endsWithBlockquote: MD_BLOCKQUOTE_RE.test(nextLast),
        endsWithTable: isMarkdownTableLine(nextLast),
        endsWithIndentedCode: MD_INDENTED_CODE_RE.test(nextLast),
      };
    } else {
      atomic.push(describeBlock(nextText));
    }
  }

  return atomic.map((entry) => entry.text);
}

/**
 * Deterministically split oversized `lody_pa_say` parts (> 280 chars with blank-line paragraph
 * breaks) into conversational bubbles without breaking fenced code blocks, indented code blocks,
 * tight/loose lists, tables, blockquotes, or headings. Caps total output at `PA_SAY_MAX_SPLIT_PARTS` (16).
 */
export function splitOversizedPaSayParts(parts: readonly string[]): string[] {
  const normalized = parts
    .map((part) => trimOuterBlankLines(part))
    .filter((part) => part.length > 0);
  if (normalized.length === 0 || normalized.length >= PA_SAY_MAX_SPLIT_PARTS) {
    return normalized;
  }

  let extraSlots = PA_SAY_MAX_SPLIT_PARTS - normalized.length;
  const out: string[] = [];

  for (const part of normalized) {
    if (
      extraSlots <= 0 ||
      part.length <= PA_SAY_SPLIT_THRESHOLD_CHARS ||
      !part.includes('\n\n')
    ) {
      out.push(part);
      continue;
    }

    const atomicBlocks = splitPartIntoAtomicMarkdownBlocks(part);
    if (atomicBlocks.length <= 1) {
      out.push(part);
      continue;
    }

    const maxBubbles = 1 + extraSlots;
    const bubbles: string[] = [];
    let current = atomicBlocks[0]!;
    for (let i = 1; i < atomicBlocks.length; i += 1) {
      const block = atomicBlocks[i]!;
      const mustMergeForCap = bubbles.length + 1 >= maxBubbles;
      if (
        mustMergeForCap ||
        current.length + 2 + block.length <= PA_SAY_SPLIT_THRESHOLD_CHARS
      ) {
        current = `${current}\n\n${block}`;
      } else {
        bubbles.push(current);
        current = block;
      }
    }
    bubbles.push(current);

    extraSlots -= bubbles.length - 1;
    out.push(...bubbles);
  }

  return out;
}

export type ParsedStreamingPaSayInput = {
  readonly parts: string[];
  readonly replyTo?: string;
  readonly react?: string;
  readonly end?: boolean;
};

function isHexCharCode(code: number): boolean {
  return (
    (code >= 0x30 && code <= 0x39) ||
    (code >= 0x41 && code <= 0x46) ||
    (code >= 0x61 && code <= 0x66)
  );
}

function decodeStreamingJsonStringAt(
  src: string,
  startQuoteIdx: number,
): { value: string; nextIndex: number; complete: boolean } {
  let out = '';
  let i = startQuoteIdx + 1;
  while (i < src.length) {
    const ch = src[i]!;
    if (ch === '"') {
      return { value: out, nextIndex: i + 1, complete: true };
    }
    if (ch === '\\') {
      if (i + 1 >= src.length) {
        return { value: out, nextIndex: src.length, complete: false };
      }
      const esc = src[i + 1]!;
      switch (esc) {
        case '"':
          out += '"';
          i += 2;
          break;
        case '\\':
          out += '\\';
          i += 2;
          break;
        case '/':
          out += '/';
          i += 2;
          break;
        case 'n':
          out += '\n';
          i += 2;
          break;
        case 'r':
          out += '\r';
          i += 2;
          break;
        case 't':
          out += '\t';
          i += 2;
          break;
        case 'b':
          out += '\b';
          i += 2;
          break;
        case 'f':
          out += '\f';
          i += 2;
          break;
        case 'u': {
          if (i + 6 > src.length) {
            return { value: out, nextIndex: src.length, complete: false };
          }
          const validHex =
            isHexCharCode(src.charCodeAt(i + 2)) &&
            isHexCharCode(src.charCodeAt(i + 3)) &&
            isHexCharCode(src.charCodeAt(i + 4)) &&
            isHexCharCode(src.charCodeAt(i + 5));
          if (!validHex) {
            i += 2;
            break;
          }
          const code = Number.parseInt(src.slice(i + 2, i + 6), 16);
          if (code >= 0xd800 && code <= 0xdbff) {
            if (i + 6 === src.length) {
              return { value: out, nextIndex: src.length, complete: false };
            }
            if (src[i + 6] === '\\') {
              if (i + 7 === src.length) {
                return { value: out, nextIndex: src.length, complete: false };
              }
              if (src[i + 7] === 'u') {
                if (i + 12 > src.length) {
                  return { value: out, nextIndex: src.length, complete: false };
                }
                if (
                  isHexCharCode(src.charCodeAt(i + 8)) &&
                  isHexCharCode(src.charCodeAt(i + 9)) &&
                  isHexCharCode(src.charCodeAt(i + 10)) &&
                  isHexCharCode(src.charCodeAt(i + 11))
                ) {
                  const low = Number.parseInt(src.slice(i + 8, i + 12), 16);
                  if (low >= 0xdc00 && low <= 0xdfff) {
                    out += String.fromCharCode(code, low);
                    i += 12;
                    break;
                  }
                }
              }
            }
            out += '\ufffd';
            i += 6;
            break;
          }
          if (code >= 0xdc00 && code <= 0xdfff) {
            out += '\ufffd';
            i += 6;
            break;
          }
          out += String.fromCharCode(code);
          i += 6;
          break;
        }
        default:
          out += esc;
          i += 2;
          break;
      }
      continue;
    }
    out += ch;
    i += 1;
  }
  return { value: out, nextIndex: src.length, complete: false };
}

function skipJsonWhitespace(src: string, index: number): number {
  let i = index;
  while (i < src.length) {
    const code = src.charCodeAt(i);
    if (code === 0x20 || code === 0x09 || code === 0x0a || code === 0x0d) {
      i += 1;
    } else {
      break;
    }
  }
  return i;
}

function skipStreamingJsonValue(src: string, startIdx: number): number {
  let i = skipJsonWhitespace(src, startIdx);
  if (i >= src.length) return src.length;
  const first = src[i]!;
  if (first === '"') {
    return decodeStreamingJsonStringAt(src, i).nextIndex;
  }
  if (first === '{' || first === '[') {
    let depth = 0;
    while (i < src.length) {
      const ch = src[i]!;
      if (ch === '"') {
        i = decodeStreamingJsonStringAt(src, i).nextIndex;
        continue;
      }
      if (ch === '{' || ch === '[') {
        depth += 1;
      } else if (ch === '}' || ch === ']') {
        depth -= 1;
        if (depth <= 0) return i + 1;
      }
      i += 1;
    }
    return src.length;
  }
  while (i < src.length) {
    const ch = src[i]!;
    if (
      ch === ',' ||
      ch === '}' ||
      ch === ']' ||
      ch === ' ' ||
      ch === '\t' ||
      ch === '\n' ||
      ch === '\r'
    ) {
      break;
    }
    i += 1;
  }
  return i;
}

const MAX_STREAMING_JSON_WRAP_DEPTH = 4;

function scanStreamingPaSayJsonAt(
  src: string,
  startIdx: number,
  depth: number,
): { parsed: ParsedStreamingPaSayInput | null; nextIndex: number } {
  let i = skipJsonWhitespace(src, startIdx);
  if (i >= src.length || src[i] !== '{') return { parsed: null, nextIndex: i };
  i += 1;

  const parts: string[] = [];
  let replyTo: string | undefined;
  let react: string | undefined;
  let end: boolean | undefined;
  let nestedFromEnvelope: ParsedStreamingPaSayInput | null = null;

  while (i < src.length) {
    const loopStart = i;
    i = skipJsonWhitespace(src, i);
    if (i < src.length && src[i] === ',') {
      i += 1;
      continue;
    }
    if (i >= src.length) break;
    if (src[i] === '}') {
      i += 1;
      break;
    }
    if (src[i] !== '"') break;

    const key = decodeStreamingJsonStringAt(src, i);
    if (!key.complete) {
      i = key.nextIndex;
      break;
    }
    i = skipJsonWhitespace(src, key.nextIndex);
    if (i >= src.length || src[i] !== ':') break;
    i = skipJsonWhitespace(src, i + 1);
    if (i >= src.length) break;

    if (key.value === 'parts' && src[i] === '[') {
      i += 1;
      while (i < src.length) {
        const arrLoopStart = i;
        i = skipJsonWhitespace(src, i);
        if (i < src.length && src[i] === ',') {
          i += 1;
          continue;
        }
        if (i >= src.length) break;
        if (src[i] === ']') {
          i += 1;
          break;
        }
        if (src[i] === '"') {
          const elem = decodeStreamingJsonStringAt(src, i);
          const cleaned = trimOuterBlankLines(elem.value);
          if (cleaned.length > 0) {
            parts.push(cleaned);
          }
          i = elem.nextIndex;
          if (!elem.complete) break;
        } else {
          const next = skipStreamingJsonValue(src, i);
          if (next <= i) break;
          i = next;
        }
        if (i <= arrLoopStart) break;
      }
      if (i <= loopStart) break;
      continue;
    }

    if (
      (key.value === 'arguments' || key.value === 'argumentsJson') &&
      depth < MAX_STREAMING_JSON_WRAP_DEPTH
    ) {
      if (src[i] === '"') {
        const val = decodeStreamingJsonStringAt(src, i);
        i = val.nextIndex;
        const inner = scanStreamingPaSayJsonAt(val.value, 0, depth + 1).parsed;
        if (inner && !nestedFromEnvelope) {
          nestedFromEnvelope = inner;
        }
        if (!val.complete) break;
        continue;
      }
      if (key.value === 'arguments' && src[i] === '{') {
        const inner = scanStreamingPaSayJsonAt(src, i, depth + 1);
        if (inner.parsed && !nestedFromEnvelope) {
          nestedFromEnvelope = inner.parsed;
        }
        if (inner.nextIndex <= i) break;
        i = inner.nextIndex;
        continue;
      }
    }

    if (key.value === 'replyTo' && src[i] === '"') {
      const val = decodeStreamingJsonStringAt(src, i);
      i = val.nextIndex;
      if (val.complete) {
        const clean = sanitizeWellFormedUtf16(val.value.trim());
        if (clean.length > 0) replyTo = clean;
      }
      if (!val.complete) break;
      continue;
    }

    if (key.value === 'react' && src[i] === '"') {
      const val = decodeStreamingJsonStringAt(src, i);
      i = val.nextIndex;
      if (val.complete) {
        const clean = sanitizeWellFormedUtf16(val.value.trim());
        if (clean.length > 0) react = clean;
      }
      if (!val.complete) break;
      continue;
    }

    if (key.value === 'end') {
      if (src.startsWith('true', i)) {
        const after = src[i + 4];
        if (
          after === undefined ||
          after === ',' ||
          after === '}' ||
          after === ' ' ||
          after === '\t' ||
          after === '\n' ||
          after === '\r'
        ) {
          end = true;
          i += 4;
          continue;
        }
      }
      const next = skipStreamingJsonValue(src, i);
      if (next <= i) break;
      i = next;
      continue;
    }

    const next = skipStreamingJsonValue(src, i);
    if (next <= i) break;
    i = next;
    if (i <= loopStart) break;
  }

  const direct: ParsedStreamingPaSayInput | null =
    parts.length > 0 || react || end
      ? {
          parts,
          ...(replyTo ? { replyTo } : {}),
          ...(react ? { react } : {}),
          ...(end ? { end: true } : {}),
        }
      : null;

  return {
    parsed: direct ?? nestedFromEnvelope,
    nextIndex: i,
  };
}

function extractDirectPaSayPayloadFromRecord(
  record: Record<string, unknown>,
): ParsedStreamingPaSayInput | null {
  const parts = Array.isArray(record.parts)
    ? record.parts
        .filter((part): part is string => typeof part === 'string')
        .map((part) => trimOuterBlankLines(part))
        .filter((part) => part.length > 0)
    : [];
  const replyTo = nonEmptyString(record.replyTo);
  const react = nonEmptyString(record.react);
  const end = record.end === true ? true : undefined;
  if (parts.length === 0 && !react && !end) return null;
  return {
    parts,
    ...(replyTo ? { replyTo } : {}),
    ...(react ? { react } : {}),
    ...(end ? { end: true } : {}),
  };
}

/**
 * Linear-time iterative parser for streaming `lody_pa_say` `rawInput`
 * (1:1 with `@lody/shared` `parseStreamingPaSayInput`):
 * supports incomplete JSON strings, Codex `{ server, tool, arguments }` envelopes
 * (while isolating `toolSummary`), arbitrarily deep `arguments` / `argumentsJson`
 * object wrappers with ancestor cycle detection, and parsed objects.
 */
export function parseStreamingPaSayInput(
  rawInput: unknown,
): ParsedStreamingPaSayInput | null {
  type StackFrame =
    | { kind: 'visit'; value: unknown }
    | { kind: 'eval_direct'; record: Record<string, unknown> }
    | { kind: 'exit'; record: object };
  const activeAncestors = new Set<object>();
  const stack: StackFrame[] = [{ kind: 'visit', value: rawInput }];
  while (stack.length > 0) {
    const frame = stack.pop()!;
    if (frame.kind === 'exit') {
      activeAncestors.delete(frame.record);
      continue;
    }
    if (frame.kind === 'eval_direct') {
      const direct = extractDirectPaSayPayloadFromRecord(frame.record);
      if (direct) return direct;
      continue;
    }
    const current = frame.value;
    if (typeof current === 'string') {
      const parsed = scanStreamingPaSayJsonAt(current, 0, 0).parsed;
      if (parsed) return parsed;
      continue;
    }
    const record = asRecord(current);
    if (!record) continue;
    if (activeAncestors.has(record)) continue;
    activeAncestors.add(record);
    stack.push({ kind: 'exit', record });

    if (isCodexEnvelope(record)) {
      const wrapped =
        record.arguments ?? (record as Record<string, unknown>).argumentsJson;
      if (wrapped !== undefined) {
        stack.push({ kind: 'visit', value: wrapped });
      }
      continue;
    }

    stack.push({ kind: 'eval_direct', record });
    if (typeof record.arguments === 'string' || asRecord(record.arguments)) {
      stack.push({ kind: 'visit', value: record.arguments });
    }
    if (typeof record.argumentsJson === 'string') {
      stack.push({ kind: 'visit', value: record.argumentsJson });
    }
  }
  return null;
}

export function parseStreamingPaSayParts(rawInput: unknown): string[] {
  return parseStreamingPaSayInput(rawInput)?.parts ?? [];
}

function normalizePaSayTimestampString(value: unknown): string | undefined {
  if (typeof value !== 'string') return undefined;
  const trimmed = sanitizeWellFormedUtf16(value.trim());
  if (!trimmed || trimmed.length > 64) return undefined;
  return trimmed;
}

function parseTimestampStringMs(value: string | undefined): number | undefined {
  if (!value) return undefined;
  const parsed = Date.parse(value);
  return Number.isFinite(parsed) ? parsed : undefined;
}

function parseRecordedAtMs(value: unknown): number | undefined {
  return typeof value === 'number' && Number.isFinite(value)
    ? value
    : undefined;
}

export function pickEarlierPaSayTimestampMs(
  a: number | undefined,
  b: number | undefined,
): number | undefined {
  const aValid = typeof a === 'number' && Number.isFinite(a);
  const bValid = typeof b === 'number' && Number.isFinite(b);
  if (aValid && bValid) return Math.min(a, b);
  if (aValid) return a;
  if (bValid) return b;
  return undefined;
}

type ParsedAuthoritativePaSayPayload = {
  spokeId: string;
  parts: string[];
  timestampStr?: string;
  timestampMs?: number;
  replyTo?: string;
  react?: string;
  end?: boolean;
};

function parseAuthoritativePaSayPayload(
  candidate: unknown,
): ParsedAuthoritativePaSayPayload | null {
  const payload = asRecord(candidate);
  if (!payload) return null;
  if (typeof payload.spokeId !== 'string') return null;
  const spokeId = sanitizeWellFormedUtf16(payload.spokeId.trim());
  if (!spokeId || !isCodePointLengthAtMost(spokeId, 128)) return null;
  if (!Array.isArray(payload.parts) || payload.parts.length > 32) return null;
  const parts: string[] = [];
  for (const part of payload.parts) {
    if (typeof part !== 'string' || !isCodePointLengthAtMost(part, 64 * 1024)) {
      return null;
    }
    parts.push(sanitizeWellFormedUtf16(part));
  }
  let replyTo: string | undefined;
  if (payload.replyTo !== undefined) {
    if (typeof payload.replyTo !== 'string') return null;
    const trimmed = sanitizeWellFormedUtf16(payload.replyTo.trim());
    if (!trimmed || !isCodePointLengthAtMost(trimmed, 256)) return null;
    replyTo = trimmed;
  }
  let react: string | undefined;
  if (payload.react !== undefined) {
    if (typeof payload.react !== 'string') return null;
    const trimmed = sanitizeWellFormedUtf16(payload.react.trim());
    if (!trimmed || !isCodePointLengthAtMost(trimmed, 32)) return null;
    react = trimmed;
  }
  let end: boolean | undefined;
  if (payload.end !== undefined) {
    if (typeof payload.end !== 'boolean') return null;
    if (payload.end) end = true;
  }
  if (
    payload.timestamp !== undefined &&
    (typeof payload.timestamp !== 'string' ||
      payload.timestamp.length < 1 ||
      !isCodePointLengthAtMost(payload.timestamp, 64))
  ) {
    return null;
  }
  const timestampStr = normalizePaSayTimestampString(payload.timestamp);
  const timestampMs = parseTimestampStringMs(timestampStr);
  return {
    spokeId,
    parts,
    ...(timestampStr !== undefined ? { timestampStr } : {}),
    ...(timestampMs !== undefined ? { timestampMs } : {}),
    ...(replyTo ? { replyTo } : {}),
    ...(react ? { react } : {}),
    ...(end ? { end } : {}),
  };
}

export function parseAuthoritativePaSayMeta(
  meta: unknown,
): ParsedAuthoritativePaSayPayload | null {
  const lody = asRecord(asRecord(meta)?.lody);
  const candidate = lody?.paSay;
  if (!candidate) return null;
  const parsed = parseAuthoritativePaSayPayload(candidate);
  if (!parsed) return null;
  const timestampStr =
    normalizePaSayTimestampString(lody?.paSayTimestamp) ?? parsed.timestampStr;
  const timestampMs = parseTimestampStringMs(timestampStr);
  const { timestampStr: _prevStr, timestampMs: _prevMs, ...rest } = parsed;
  return {
    ...rest,
    ...(timestampStr !== undefined ? { timestampStr } : {}),
    ...(timestampMs !== undefined ? { timestampMs } : {}),
  };
}

function parseAuthoritativePaSayRecord(
  record: Record<string, unknown>,
): ParsedAuthoritativePaSayPayload | null {
  const parsed = parseAuthoritativePaSayPayload(record.paSay ?? record);
  if (!parsed) return null;
  const timestampStr =
    normalizePaSayTimestampString(record.paSayTimestamp) ?? parsed.timestampStr;
  const timestampMs = parseTimestampStringMs(timestampStr);
  const { timestampStr: _prevStr, timestampMs: _prevMs, ...rest } = parsed;
  return {
    ...rest,
    ...(timestampStr !== undefined ? { timestampStr } : {}),
    ...(timestampMs !== undefined ? { timestampMs } : {}),
  };
}

export function extractPaSayFirstSeenTimestampMs(item: {
  _meta?: unknown;
  recordedAtMs?: unknown;
}): number | undefined {
  const metaLody = asRecord(asRecord(item._meta)?.lody);
  const metaSay = parseAuthoritativePaSayMeta(item._meta);
  const siblingStr =
    metaSay?.timestampStr ??
    normalizePaSayTimestampString(metaLody?.paSayTimestamp);
  const siblingMs = parseTimestampStringMs(siblingStr);
  const recordedMs = parseRecordedAtMs(item.recordedAtMs);
  return pickEarlierPaSayTimestampMs(siblingMs, recordedMs);
}

export function extractPaSayFromToolItem(
  item: {
    toolCallId?: unknown;
    itemId?: unknown;
    toolName?: unknown;
    title?: unknown;
    name?: unknown;
    status?: unknown;
    recordedAtMs?: unknown;
    _meta?: unknown;
    rawInput?: unknown;
    rawOutput?: unknown;
    content?: unknown;
  },
  fallbackTimestampMs?: number,
  options?: { includeRecordedAt?: boolean },
): PaSaySummary | null {
  if (item.status === 'failed') return null;
  let toolCallId = 'fallback';
  if (typeof item.toolCallId === 'string' && item.toolCallId.length > 0) {
    toolCallId = item.toolCallId;
  } else if (typeof item.itemId === 'string' && item.itemId.length > 0) {
    toolCallId = item.itemId;
  }
  const isCompleted = item.status === 'completed';
  const streaming = !isCompleted;
  const isSynthetic = toolCallId.startsWith('pa_say_');
  const provisionalId = provisionalPaSaySpokeId(toolCallId);
  const includeRecordedAt = options?.includeRecordedAt !== false;

  const metaLody = asRecord(asRecord(item._meta)?.lody);
  const recordedAtMs = includeRecordedAt
    ? parseRecordedAtMs(item.recordedAtMs)
    : undefined;
  const fromMeta = parseAuthoritativePaSayMeta(item._meta);
  const siblingPayloadTimestampStr =
    fromMeta?.timestampStr ??
    normalizePaSayTimestampString(metaLody?.paSayTimestamp);
  const siblingPayloadTimestampMs = parseTimestampStringMs(
    siblingPayloadTimestampStr,
  );
  const siblingTimestampMs = pickEarlierPaSayTimestampMs(
    siblingPayloadTimestampMs,
    recordedAtMs,
  );
  const fromMetaAuthoritative =
    fromMeta !== null && (isSynthetic || fromMeta.spokeId !== provisionalId);
  if (fromMetaAuthoritative) {
    const resolvedTs =
      pickEarlierPaSayTimestampMs(fromMeta.timestampMs, recordedAtMs) ??
      fallbackTimestampMs;
    return {
      spokeId: fromMeta.spokeId,
      parts: fromMeta.parts,
      ...(resolvedTs !== undefined ? { timestampMs: resolvedTs } : {}),
      streaming: false,
      authoritative: true,
      interactive: true,
      ...(fromMeta.replyTo ? { replyTo: fromMeta.replyTo } : {}),
      ...(fromMeta.react ? { react: fromMeta.react } : {}),
      ...(fromMeta.end ? { end: true } : {}),
    };
  }

  if (!isPaSayToolCallName(item)) {
    if (!fromMeta) return null;
    const resolvedTs =
      pickEarlierPaSayTimestampMs(fromMeta.timestampMs, siblingTimestampMs) ??
      fallbackTimestampMs;
    return {
      spokeId: fromMeta.spokeId,
      parts: isCompleted
        ? fromMeta.parts
        : splitOversizedPaSayParts(fromMeta.parts),
      ...(resolvedTs !== undefined ? { timestampMs: resolvedTs } : {}),
      streaming,
      authoritative: false,
      interactive: isCompleted,
      ...(fromMeta.replyTo ? { replyTo: fromMeta.replyTo } : {}),
      ...(fromMeta.react ? { react: fromMeta.react } : {}),
      ...(fromMeta.end ? { end: true } : {}),
    };
  }

  const rawOut = asRecord(item.rawOutput);
  if (rawOut) {
    const parsedOut = parseAuthoritativePaSayRecord(rawOut);
    if (parsedOut) {
      const mergedTs =
        pickEarlierPaSayTimestampMs(
          siblingTimestampMs,
          parsedOut.timestampMs,
        ) ?? fallbackTimestampMs;
      return {
        spokeId: parsedOut.spokeId,
        parts: parsedOut.parts,
        ...(mergedTs !== undefined ? { timestampMs: mergedTs } : {}),
        streaming: false,
        authoritative: true,
        interactive: true,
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
              const mergedTs =
                pickEarlierPaSayTimestampMs(
                  siblingTimestampMs,
                  parsed.timestampMs,
                ) ?? fallbackTimestampMs;
              return {
                spokeId: parsed.spokeId,
                parts: parsed.parts,
                ...(mergedTs !== undefined ? { timestampMs: mergedTs } : {}),
                streaming: false,
                authoritative: true,
                interactive: true,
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

  const fromInput =
    parseStreamingPaSayInput(item.rawInput) ??
    parseStreamingPaSayInput(extractCodexToolArguments(item.rawInput));
  if (fromInput) {
    const parts = isCompleted
      ? fromInput.parts
      : splitOversizedPaSayParts(fromInput.parts);
    if (parts.length > 0 || fromInput.react || fromInput.end === true) {
      const resolvedTs = siblingTimestampMs ?? fallbackTimestampMs;
      return {
        spokeId: provisionalId,
        parts,
        ...(resolvedTs !== undefined ? { timestampMs: resolvedTs } : {}),
        streaming,
        authoritative: false,
        interactive: isCompleted,
        ...(fromInput.replyTo ? { replyTo: fromInput.replyTo } : {}),
        ...(fromInput.react ? { react: fromInput.react } : {}),
        ...(fromInput.end ? { end: true } : {}),
      };
    }
  }

  if (fromMeta) {
    const resolvedTs = siblingTimestampMs ?? fallbackTimestampMs;
    return {
      spokeId: fromMeta.spokeId,
      parts: isCompleted
        ? fromMeta.parts
        : splitOversizedPaSayParts(fromMeta.parts),
      ...(resolvedTs !== undefined ? { timestampMs: resolvedTs } : {}),
      streaming,
      authoritative: false,
      interactive: isCompleted,
      ...(fromMeta.replyTo ? { replyTo: fromMeta.replyTo } : {}),
      ...(fromMeta.react ? { react: fromMeta.react } : {}),
      ...(fromMeta.end ? { end: true } : {}),
    };
  }
  return null;
}

type PaSayMatchPayload = {
  readonly parts: readonly string[];
  readonly replyTo?: string;
  readonly react?: string;
  readonly end?: boolean;
};

function paSayContentSignature(payload: PaSayMatchPayload): string {
  return JSON.stringify([
    payload.parts.map((part) => part.trim()),
    payload.replyTo ?? '',
    payload.react ?? '',
    payload.end === true,
  ]);
}

function normalizePaSayComparableText(parts: readonly string[]): string {
  return parts
    .map((part) => part.replace(/\r\n/g, '\n').trim())
    .filter((part) => part.length > 0)
    .join(' ')
    .replace(/\s+/g, ' ')
    .trim();
}

export type PaSayProvisionalMatchQuality =
  'exact' | 'normalized_exact' | 'prefix' | 'none';

export function classifyProvisionalPaSayMatch(
  provisional: PaSayMatchPayload,
  authoritative: PaSayMatchPayload,
): PaSayProvisionalMatchQuality {
  if (
    paSayContentSignature(provisional) === paSayContentSignature(authoritative)
  ) {
    return 'exact';
  }
  if (
    provisional.replyTo &&
    authoritative.replyTo &&
    provisional.replyTo !== authoritative.replyTo
  ) {
    return 'none';
  }
  if (provisional.react && provisional.react !== authoritative.react) {
    return 'none';
  }
  if (provisional.end === true && authoritative.end !== true) {
    return 'none';
  }
  const provText = normalizePaSayComparableText(provisional.parts);
  const authText = normalizePaSayComparableText(authoritative.parts);
  if (provText.length > 0 && authText.length > 0) {
    if (authText === provText) return 'normalized_exact';
    if (authText.startsWith(provText)) return 'prefix';
  }
  return 'none';
}

export type PaSayProvisionalCandidate<T = unknown> = {
  readonly item: T;
  readonly payload: PaSayMatchPayload | null;
  readonly isInProgress?: boolean;
};

export function selectProvisionalPaSayMatchIndex<T>(
  candidates: readonly PaSayProvisionalCandidate<T>[],
  authoritative: PaSayMatchPayload,
  options?: { allowPrefix?: boolean; allowSoleEmptyInProgress?: boolean },
): number {
  const allowPrefix = options?.allowPrefix ?? true;
  const allowSoleEmpty = options?.allowSoleEmptyInProgress ?? false;

  for (let idx = 0; idx < candidates.length; idx += 1) {
    const payload = candidates[idx]!.payload;
    if (
      payload &&
      classifyProvisionalPaSayMatch(payload, authoritative) === 'exact'
    ) {
      return idx;
    }
  }

  for (let idx = 0; idx < candidates.length; idx += 1) {
    const payload = candidates[idx]!.payload;
    if (
      payload &&
      classifyProvisionalPaSayMatch(payload, authoritative) ===
        'normalized_exact'
    ) {
      return idx;
    }
  }

  const prefixIndices: number[] = [];
  const emptyInProgressIndices: number[] = [];
  for (let idx = 0; idx < candidates.length; idx += 1) {
    const candidate = candidates[idx]!;
    if (candidate.payload === null) {
      if (candidate.isInProgress) emptyInProgressIndices.push(idx);
      continue;
    }
    if (
      classifyProvisionalPaSayMatch(candidate.payload, authoritative) ===
      'prefix'
    ) {
      prefixIndices.push(idx);
    }
  }

  if (
    allowPrefix &&
    prefixIndices.length === 1 &&
    emptyInProgressIndices.length === 0
  ) {
    return prefixIndices[0]!;
  }

  if (
    allowSoleEmpty &&
    prefixIndices.length === 0 &&
    emptyInProgressIndices.length === 1
  ) {
    return emptyInProgressIndices[0]!;
  }

  return -1;
}

export type ReconcilablePaSayToolItem = {
  readonly itemId: string;
  readonly rawToolCallId?: string;
  readonly status: string;
  readonly isPaSay?: boolean;
  readonly paSay?: PaSaySummary;
  readonly recordedAtMs?: number;
  readonly permissionPending?: boolean;
  readonly permissionBlocked?: boolean;
};

export type ReconciledPaSayResult = {
  readonly overrides: Map<number, PaSaySummary | undefined>;
  readonly orderRanks: Map<number, number>;
};

/**
 * Reconciles `isPaSay` tool items within an assistant turn against duplicate raw `toolCallId`s,
 * blocked permission approvals (`pending` / `rejected` / `withdrawn`), failed secondary copies,
 * synthetic `pa_say_*` items, and duplicate `spokeId`s (1:1 with `@lody/shared`
 * `resolvePaSayTimelineItems` + desktop `collectPaAssistantTimelineUnits` timestamp attribution).
 */
export function reconcilePaSayToolItems(
  items: readonly ReconcilablePaSayToolItem[],
): ReconciledPaSayResult | null {
  type ExtractedEntry = {
    itemIndex: number;
    logicalOrderIndex: number;
    itemId: string;
    rawId: string;
    say: PaSaySummary;
    authoritative: boolean;
    interactive: boolean;
    synthetic: boolean;
    isInProgress: boolean;
    payloadTimestampMs?: number;
    recordedAtMs?: number;
    suppressedByFailure?: boolean;
  };
  type EmptyInProgressEntry = {
    itemIndex: number;
    itemId: string;
    rawId: string;
    recordedAtMs?: number;
  };

  const blockedRawIds = new Set<string>();
  const paSayRawIds = new Set<string>();
  const failedRawIds = new Set<string>();
  const authoritativeRawIds = new Set<string>();
  for (const item of items) {
    const rawId = item.rawToolCallId ?? item.itemId;
    if (item.isPaSay) {
      paSayRawIds.add(rawId);
      if (item.status !== 'failed' && item.paSay?.authoritative === true) {
        authoritativeRawIds.add(rawId);
      }
    }
    if (item.status === 'failed') {
      failedRawIds.add(rawId);
    }
    if (item.permissionBlocked === true || item.permissionPending === true) {
      blockedRawIds.add(rawId);
    }
  }
  if (paSayRawIds.size === 0 && blockedRawIds.size === 0) return null;

  const extracted: ExtractedEntry[] = [];
  const seenRawIds = new Map<string, number>();
  const emptyInProgressByRawId = new Map<string, EmptyInProgressEntry>();
  const suppressedIndices = new Set<number>();
  const orderRanks = new Map<number, number>();

  for (let itemIndex = 0; itemIndex < items.length; itemIndex += 1) {
    const item = items[itemIndex]!;
    const rawId = item.rawToolCallId ?? item.itemId;
    if (!item.isPaSay && !paSayRawIds.has(rawId)) continue;
    if (blockedRawIds.has(rawId)) {
      emptyInProgressByRawId.delete(rawId);
      if (item.paSay !== undefined) {
        suppressedIndices.add(itemIndex);
      }
      continue;
    }
    if (item.status === 'failed') {
      emptyInProgressByRawId.delete(rawId);
      const prevIdx = seenRawIds.get(rawId);
      if (prevIdx !== undefined) {
        const prev = extracted[prevIdx]!;
        if (!prev.authoritative) {
          prev.suppressedByFailure = true;
          suppressedIndices.add(prev.itemIndex);
          seenRawIds.delete(rawId);
        }
      }
      if (item.paSay !== undefined) {
        suppressedIndices.add(itemIndex);
      }
      continue;
    }
    if (!item.isPaSay) continue;
    if (
      failedRawIds.has(rawId) &&
      !authoritativeRawIds.has(rawId) &&
      item.paSay?.authoritative !== true
    ) {
      emptyInProgressByRawId.delete(rawId);
      if (item.paSay !== undefined) {
        suppressedIndices.add(itemIndex);
      }
      continue;
    }
    const isSynthetic = rawId.startsWith('pa_say_');
    const isInProgress = item.status !== 'completed';
    const recordedMs = parseRecordedAtMs(item.recordedAtMs);
    if (!item.paSay) {
      if (!seenRawIds.has(rawId) && !isSynthetic) {
        if (isInProgress) {
          const prevEmpty = emptyInProgressByRawId.get(rawId);
          emptyInProgressByRawId.set(rawId, {
            itemIndex: prevEmpty ? prevEmpty.itemIndex : itemIndex,
            itemId: prevEmpty ? prevEmpty.itemId : item.itemId,
            rawId,
            recordedAtMs: pickEarlierPaSayTimestampMs(
              prevEmpty?.recordedAtMs,
              recordedMs,
            ),
          });
        } else {
          emptyInProgressByRawId.delete(rawId);
        }
      }
      continue;
    }
    emptyInProgressByRawId.delete(rawId);
    const payloadTs =
      typeof item.paSay.timestampMs === 'number' &&
      Number.isFinite(item.paSay.timestampMs)
        ? item.paSay.timestampMs
        : undefined;
    const authoritative = item.paSay.authoritative === true;
    const interactive =
      item.paSay.interactive ?? (authoritative || !isInProgress);
    const entry: ExtractedEntry = {
      itemIndex,
      logicalOrderIndex: itemIndex,
      itemId: item.itemId,
      rawId,
      say:
        interactive !== item.paSay.interactive
          ? { ...item.paSay, interactive }
          : item.paSay,
      authoritative,
      interactive,
      synthetic: isSynthetic,
      isInProgress,
      payloadTimestampMs: payloadTs,
      recordedAtMs: recordedMs,
    };
    const existingRawIdx = seenRawIds.get(rawId);
    if (existingRawIdx !== undefined) {
      const prev = extracted[existingRawIdx]!;
      const preferNext = entry.authoritative || !prev.authoritative;
      const chosen = preferNext ? entry : prev;
      const mergedPayloadTs = pickEarlierPaSayTimestampMs(
        prev.payloadTimestampMs,
        entry.payloadTimestampMs,
      );
      const mergedRecordedMs = pickEarlierPaSayTimestampMs(
        prev.recordedAtMs,
        entry.recordedAtMs,
      );
      const mergedInteractive = prev.interactive || entry.interactive;
      suppressedIndices.add(entry.itemIndex);
      const { timestampMs: _prevChosenTs, ...chosenRest } = chosen.say;
      extracted[existingRawIdx] = {
        ...chosen,
        itemIndex: prev.itemIndex,
        logicalOrderIndex: prev.logicalOrderIndex,
        itemId: prev.itemId,
        interactive: mergedInteractive,
        payloadTimestampMs: mergedPayloadTs,
        recordedAtMs: mergedRecordedMs,
        say: {
          ...chosenRest,
          interactive: mergedInteractive,
          ...(mergedPayloadTs !== undefined
            ? { timestampMs: mergedPayloadTs }
            : {}),
        },
      };
    } else {
      seenRawIds.set(rawId, extracted.length);
      extracted.push(entry);
    }
  }

  const bySpokeId: ExtractedEntry[] = [];
  const spokeIdIndex = new Map<string, number>();
  for (const entry of extracted) {
    if (entry.suppressedByFailure) continue;
    const existingIdx = spokeIdIndex.get(entry.say.spokeId);
    if (existingIdx === undefined) {
      spokeIdIndex.set(entry.say.spokeId, bySpokeId.length);
      bySpokeId.push(entry);
      continue;
    }
    const prev = bySpokeId[existingIdx]!;
    const preferNext =
      (entry.authoritative && !prev.authoritative) ||
      (entry.authoritative === prev.authoritative &&
        !entry.synthetic &&
        prev.synthetic);
    const chosen = preferNext ? entry : prev;
    const other = preferNext ? prev : entry;
    const mergedPayloadTs = pickEarlierPaSayTimestampMs(
      chosen.payloadTimestampMs,
      other.payloadTimestampMs,
    );
    const mergedRecordedMs = pickEarlierPaSayTimestampMs(
      prev.recordedAtMs,
      entry.recordedAtMs,
    );
    const mergedInteractive = prev.interactive || entry.interactive;
    const logicalOrderIndex = Math.min(
      prev.logicalOrderIndex,
      entry.logicalOrderIndex,
    );
    const targetItemIndex = !chosen.synthetic
      ? chosen.itemIndex
      : !other.synthetic
        ? other.itemIndex
        : Math.min(prev.itemIndex, entry.itemIndex);
    const droppedItemIndex =
      targetItemIndex === prev.itemIndex ? entry.itemIndex : prev.itemIndex;
    suppressedIndices.add(droppedItemIndex);
    if (logicalOrderIndex !== targetItemIndex) {
      orderRanks.set(targetItemIndex, logicalOrderIndex);
    }
    const { timestampMs: _prevChosenSpokeTs, ...chosenSpokeRest } = chosen.say;
    bySpokeId[existingIdx] = {
      ...chosen,
      itemIndex: targetItemIndex,
      logicalOrderIndex,
      itemId: items[targetItemIndex]!.itemId,
      interactive: mergedInteractive,
      payloadTimestampMs: mergedPayloadTs,
      recordedAtMs: mergedRecordedMs,
      say: {
        ...chosenSpokeRest,
        interactive: mergedInteractive,
        ...(mergedPayloadTs !== undefined
          ? { timestampMs: mergedPayloadTs }
          : {}),
      },
    };
  }

  const emptyInProgressList = [...emptyInProgressByRawId.values()];
  const consumedEmptyIndices = new Set<number>();
  const consumedProvisionals = new Set<number>();
  const matchedSynthetics = new Set<number>();
  const deferredSynthetics = new Set<number>();
  const overrides = new Map<number, PaSaySummary | undefined>();
  for (const idx of suppressedIndices) {
    overrides.set(idx, undefined);
  }

  const resolveSlotTimestampMs = (
    payloadTs: number | undefined,
    logicalSlotIndex: number,
  ): number | undefined => {
    const slotRecordedMs = parseRecordedAtMs(
      items[logicalSlotIndex]?.recordedAtMs,
    );
    return pickEarlierPaSayTimestampMs(payloadTs, slotRecordedMs);
  };

  const withResolvedTimestamp = (
    base: PaSaySummary,
    resolvedTs: number | undefined,
  ): PaSaySummary => {
    if (resolvedTs === base.timestampMs) return base;
    const { timestampMs: _prev, ...rest } = base;
    return resolvedTs !== undefined
      ? { ...rest, timestampMs: resolvedTs }
      : rest;
  };

  const applySyntheticMatch = (authIdx: number, matchIdx: number) => {
    const auth = bySpokeId[authIdx]!;
    const matched = bySpokeId[matchIdx]!;
    matchedSynthetics.add(authIdx);
    consumedProvisionals.add(matchIdx);
    const provisionalTs = pickEarlierPaSayTimestampMs(
      matched.payloadTimestampMs,
      matched.recordedAtMs,
    );
    const mergedPayloadTs = pickEarlierPaSayTimestampMs(
      provisionalTs,
      auth.payloadTimestampMs,
    );
    const logicalOrderIndex = Math.min(
      auth.logicalOrderIndex,
      matched.logicalOrderIndex,
    );
    if (logicalOrderIndex !== matched.itemIndex) {
      orderRanks.set(matched.itemIndex, logicalOrderIndex);
    }
    const resolvedTs = resolveSlotTimestampMs(
      mergedPayloadTs,
      logicalOrderIndex,
    );
    overrides.set(
      matched.itemIndex,
      withResolvedTimestamp(
        {
          ...auth.say,
          streaming: false,
          authoritative: true,
          interactive: true,
        },
        resolvedTs,
      ),
    );
    overrides.set(auth.itemIndex, undefined);
  };

  const applySyntheticEmptyMatch = (authIdx: number, emptyIdx: number) => {
    const auth = bySpokeId[authIdx]!;
    const empty = emptyInProgressList[emptyIdx]!;
    matchedSynthetics.add(authIdx);
    consumedEmptyIndices.add(emptyIdx);
    const mergedPayloadTs = pickEarlierPaSayTimestampMs(
      empty.recordedAtMs,
      auth.payloadTimestampMs,
    );
    const logicalOrderIndex = Math.min(auth.logicalOrderIndex, empty.itemIndex);
    if (logicalOrderIndex !== empty.itemIndex) {
      orderRanks.set(empty.itemIndex, logicalOrderIndex);
    }
    const resolvedTs = resolveSlotTimestampMs(
      mergedPayloadTs,
      logicalOrderIndex,
    );
    overrides.set(
      empty.itemIndex,
      withResolvedTimestamp(
        {
          ...auth.say,
          streaming: false,
          authoritative: true,
          interactive: true,
        },
        resolvedTs,
      ),
    );
    overrides.set(auth.itemIndex, undefined);
  };

  for (let authIdx = 0; authIdx < bySpokeId.length; authIdx += 1) {
    const auth = bySpokeId[authIdx]!;
    if (!auth.authoritative || !auth.synthetic) continue;
    const candidateEntries: Array<{ idx: number; entry: ExtractedEntry }> = [];
    for (let idx = 0; idx < bySpokeId.length; idx += 1) {
      const candidate = bySpokeId[idx]!;
      if (
        idx === authIdx ||
        candidate.authoritative ||
        candidate.synthetic ||
        consumedProvisionals.has(idx)
      ) {
        continue;
      }
      candidateEntries.push({ idx, entry: candidate });
    }
    const matchedLocal = selectProvisionalPaSayMatchIndex(
      candidateEntries.map(({ entry }) => ({
        item: entry,
        payload: entry.say,
        isInProgress: entry.isInProgress,
      })),
      auth.say,
      { allowPrefix: false },
    );
    if (matchedLocal >= 0) {
      applySyntheticMatch(authIdx, candidateEntries[matchedLocal]!.idx);
    }
  }

  for (let authIdx = 0; authIdx < bySpokeId.length; authIdx += 1) {
    const auth = bySpokeId[authIdx]!;
    if (
      !auth.authoritative ||
      !auth.synthetic ||
      matchedSynthetics.has(authIdx)
    ) {
      continue;
    }
    type CombinedRef =
      | { kind: 'non_empty'; bySpokeIdx: number; entry: ExtractedEntry }
      | { kind: 'empty'; emptyIdx: number; empty: EmptyInProgressEntry };
    const combinedRefs: CombinedRef[] = [];
    for (let idx = 0; idx < bySpokeId.length; idx += 1) {
      const candidate = bySpokeId[idx]!;
      if (
        idx === authIdx ||
        candidate.authoritative ||
        candidate.synthetic ||
        consumedProvisionals.has(idx)
      ) {
        continue;
      }
      combinedRefs.push({
        kind: 'non_empty',
        bySpokeIdx: idx,
        entry: candidate,
      });
    }
    for (let eIdx = 0; eIdx < emptyInProgressList.length; eIdx += 1) {
      if (consumedEmptyIndices.has(eIdx)) continue;
      combinedRefs.push({
        kind: 'empty',
        emptyIdx: eIdx,
        empty: emptyInProgressList[eIdx]!,
      });
    }
    const matchedLocal = selectProvisionalPaSayMatchIndex<CombinedRef>(
      combinedRefs.map((ref): PaSayProvisionalCandidate<CombinedRef> =>
        ref.kind === 'non_empty'
          ? {
              item: ref,
              payload: ref.entry.say,
              isInProgress: ref.entry.isInProgress,
            }
          : {
              item: ref,
              payload: null,
              isInProgress: true,
            },
      ),
      auth.say,
      { allowPrefix: true, allowSoleEmptyInProgress: true },
    );
    if (matchedLocal >= 0) {
      const chosen = combinedRefs[matchedLocal]!;
      if (chosen.kind === 'non_empty') {
        applySyntheticMatch(authIdx, chosen.bySpokeIdx);
      } else {
        applySyntheticEmptyMatch(authIdx, chosen.emptyIdx);
      }
      continue;
    }

    let inProgressPrefixCount = 0;
    let unclaimedEmptyCount = 0;
    for (const ref of combinedRefs) {
      if (ref.kind === 'empty') {
        unclaimedEmptyCount += 1;
      } else if (
        ref.entry.isInProgress &&
        classifyProvisionalPaSayMatch(ref.entry.say, auth.say) === 'prefix'
      ) {
        inProgressPrefixCount += 1;
      }
    }
    if (
      inProgressPrefixCount >= 1 &&
      inProgressPrefixCount + unclaimedEmptyCount >= 2
    ) {
      deferredSynthetics.add(authIdx);
      overrides.set(auth.itemIndex, undefined);
    }
  }

  for (let idx = 0; idx < bySpokeId.length; idx += 1) {
    if (consumedProvisionals.has(idx) || deferredSynthetics.has(idx)) continue;
    const entry = bySpokeId[idx]!;
    if (!overrides.has(entry.itemIndex)) {
      const resolvedTs = resolveSlotTimestampMs(
        entry.payloadTimestampMs,
        entry.logicalOrderIndex,
      );
      const nextSay = withResolvedTimestamp(entry.say, resolvedTs);
      if (nextSay !== items[entry.itemIndex]!.paSay) {
        overrides.set(entry.itemIndex, nextSay);
      }
    }
  }

  return overrides.size > 0 || orderRanks.size > 0
    ? { overrides, orderRanks }
    : null;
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

const explicitDelegationCardStatuses = new WeakSet<PaDelegationCardSummary>();

export function hasExplicitDelegationCardStatus(
  card: PaDelegationCardSummary,
): boolean {
  return explicitDelegationCardStatuses.has(card);
}

export function markExplicitDelegationCardStatus(
  card: PaDelegationCardSummary,
): PaDelegationCardSummary {
  explicitDelegationCardStatuses.add(card);
  return card;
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
    inputRecord =
      asRecord(item.rawInput.arguments) ??
      (typeof item.rawInput.arguments === 'string'
        ? parseJsonObjectString(item.rawInput.arguments)
        : undefined);
  } else if (typeof item.rawInput === 'string') {
    const parsedInput = parseJsonObjectString(item.rawInput);
    if (isCodexEnvelope(parsedInput)) {
      inputRecord =
        asRecord(parsedInput.arguments) ??
        (typeof parsedInput.arguments === 'string'
          ? parseJsonObjectString(parsedInput.arguments)
          : undefined);
    } else {
      inputRecord = parsedInput;
    }
  }
  const inputOperationId = pickNonEmptyString(inputRecord?.operationId);
  const rawFallbackTitle = pickNonEmptyString(
    inputRecord?.title,
    inputRecord?.sessionTitle,
    inputRecord?.prompt,
    inputRecord?.task,
  );
  const fallbackTitle = rawFallbackTitle
    ? sliceUtf16PrefixWellFormed(rawFallbackTitle, 120)
    : undefined;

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
    let explicitRowStatus = false;
    if (itemStatusRaw === 'failed') {
      derivedStatus = 'failed';
      explicitRowStatus = true;
    } else if (itemStatusRaw === 'succeeded' || itemStatusRaw === 'completed') {
      derivedStatus = 'succeeded';
      explicitRowStatus = true;
    } else if (
      itemStatusRaw === 'running' ||
      itemStatusRaw === 'active' ||
      itemStatusRaw === 'pending'
    ) {
      derivedStatus = 'running';
      explicitRowStatus = true;
    }
    const title = pickNonEmptyString(titleRaw, fallbackTitle);
    const detail = pickNonEmptyString(detailRaw);
    const card: PaDelegationCardSummary = {
      kind,
      sessionId,
      ...(operationId ? { operationId } : {}),
      ...(title ? { title } : {}),
      status: derivedStatus,
      ...(detail ? { detail } : {}),
    };
    if (explicitRowStatus) {
      markExplicitDelegationCardStatus(card);
    }
    cards.push(card);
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

export type PaUserTurnKind =
  'reaction_wake' | 'continue' | 'system_wake' | 'human';

export type PaUserTurnClassification =
  | { readonly kind: 'reaction_wake' }
  | { readonly kind: 'continue' }
  | { readonly kind: 'system_wake'; readonly label: string }
  | { readonly kind: 'human' };

export type PaUserTurnLike = {
  readonly id?: unknown;
  readonly role?: unknown;
  readonly author?: unknown;
  readonly items?: readonly Record<string, unknown>[];
  readonly inputConfig?: unknown;
  readonly scheduleRun?: unknown;
};

const PA_AGENT_SENDER_PREFIX = '[Lody] This message was sent by another agent';
const PA_SOURCE_SESSION_TITLE_RE = /^Source Session:\s*"([^"\r\n]+)"/m;
const PA_SCHEDULED_TEXT_PREFIX_RE =
  /^(?:Scheduled task:|\[Lody\]\s*Scheduled\b|\[Scheduled\s+task\])/i;
const PA_SCHEDULED_TITLE_LINE_RE = /^Scheduled task:\s*([^\r\n]+)/i;

function extractPaUserTurnPlainText(entry: PaUserTurnLike): string {
  const items = Array.isArray(entry.items) ? entry.items : [];
  const fromItems = items
    .filter((item) => item?.type === 'text' && typeof item.text === 'string')
    .map((item) => item.text as string)
    .join('\n')
    .trim();
  if (fromItems) return fromItems;
  const inputConfig = asRecord(entry.inputConfig);
  return typeof inputConfig?.prompt === 'string'
    ? inputConfig.prompt.trim()
    : '';
}

function extractSourceSessionTitle(text: string): string | undefined {
  const match = text.match(PA_SOURCE_SESSION_TITLE_RE);
  const title = match?.[1]?.trim();
  return title ? sliceUtf16PrefixWellFormed(title, 48) : undefined;
}

type ParsedPaMessageAuthor =
  | { kind: 'human'; userId: string }
  | { kind: 'agent'; name: string; roleName?: string }
  | { kind: 'system' };

function isBoundedNonEmptyString(
  value: unknown,
  maxLen = 256,
): value is string {
  if (typeof value !== 'string') return false;
  const trimmed = value.trim();
  return trimmed.length >= 1 && isCodePointLengthAtMost(trimmed, maxLen);
}

function readPaMessageAuthor(raw: unknown): ParsedPaMessageAuthor | undefined {
  const rec = asRecord(raw);
  if (!rec || rec.v !== 1) return undefined;
  if (rec.kind === 'human') {
    if (!isBoundedNonEmptyString(rec.userId)) return undefined;
    if (rec.name !== undefined && !isBoundedNonEmptyString(rec.name)) {
      return undefined;
    }
    return { kind: 'human', userId: rec.userId.trim() };
  }
  if (rec.kind === 'system') {
    return { kind: 'system' };
  }
  if (rec.kind === 'agent') {
    if (
      !isBoundedNonEmptyString(rec.sessionId) ||
      !isBoundedNonEmptyString(rec.turnId) ||
      !isBoundedNonEmptyString(rec.name)
    ) {
      return undefined;
    }
    if (
      rec.agentConfigId !== undefined &&
      !isBoundedNonEmptyString(rec.agentConfigId)
    ) {
      return undefined;
    }
    if (
      rec.cliType !== undefined &&
      rec.cliType !== 'builtin' &&
      rec.cliType !== 'registry' &&
      rec.cliType !== 'custom'
    ) {
      return undefined;
    }
    if (
      rec.agentType !== undefined &&
      !isBoundedNonEmptyString(rec.agentType)
    ) {
      return undefined;
    }
    if (
      rec.brandId !== undefined &&
      rec.brandId !== 'deepseek' &&
      rec.brandId !== 'mimo' &&
      rec.brandId !== 'minimax' &&
      rec.brandId !== 'glm'
    ) {
      return undefined;
    }
    if (
      rec.reasoningEffort !== undefined &&
      !isBoundedNonEmptyString(rec.reasoningEffort)
    ) {
      return undefined;
    }
    if (rec.fastMode !== undefined && typeof rec.fastMode !== 'boolean') {
      return undefined;
    }
    if (rec.planMode !== undefined && typeof rec.planMode !== 'boolean') {
      return undefined;
    }
    let roleName: string | undefined;
    if (rec.role !== undefined) {
      const role = asRecord(rec.role);
      if (
        !role ||
        !isBoundedNonEmptyString(role.id) ||
        typeof role.revision !== 'number' ||
        !Number.isInteger(role.revision) ||
        role.revision < 0 ||
        !isBoundedNonEmptyString(role.name) ||
        typeof role.emoji !== 'string' ||
        !isCodePointLengthAtMost(role.emoji, 64) ||
        (role.instanceId !== undefined &&
          !isBoundedNonEmptyString(role.instanceId)) ||
        (role.instanceLabel !== undefined &&
          !isBoundedNonEmptyString(role.instanceLabel))
      ) {
        return undefined;
      }
      roleName = role.name.trim();
    }
    if (rec.model !== undefined) {
      const model = asRecord(rec.model);
      if (
        !model ||
        !isBoundedNonEmptyString(model.id) ||
        (model.name !== undefined && !isBoundedNonEmptyString(model.name)) ||
        (model.source !== 'configured' && model.source !== 'runtime')
      ) {
        return undefined;
      }
    }
    return {
      kind: 'agent',
      name: rec.name.trim(),
      ...(roleName ? { roleName } : {}),
    };
  }
  return undefined;
}

/**
 * Classify a user-role history entry in a PA conversation (1:1 contract with
 * `@lody/shared` `classifyPaUserTurn` on `feat/hebi8-pa-v3`):
 * - `'reaction_wake'`: internal `pa-react-*` reaction wake turn (hidden from stream)
 * - `'continue'`: explicit continue delivery marker
 * - `'system_wake'`: non-human automation / schedule / completion receipt / cross-agent message
 * - `'human'`: real human utterance
 */
export function classifyPaUserTurn(
  entry: PaUserTurnLike,
): PaUserTurnClassification {
  if (isPaReactTurnId(entry.id)) {
    return { kind: 'reaction_wake' };
  }
  const inputConfig = asRecord(entry.inputConfig);
  if (inputConfig?._lodyDeliveryKind === 'continue') {
    return { kind: 'continue' };
  }

  const text = extractPaUserTurnPlainText(entry);
  const items = Array.isArray(entry.items) ? entry.items : [];

  const hasCompletionId =
    typeof entry.id === 'string' &&
    (entry.id.startsWith('inbox:completion') ||
      entry.id.includes(':inbox:completion'));
  const hasCompletionItem = items.some(
    (item) =>
      item?.type === 'operation_completion' ||
      item?.type === 'operation_completion_batch',
  );
  if (hasCompletionId || hasCompletionItem) {
    return { kind: 'system_wake', label: '子任务回执' };
  }

  if (inputConfig?._lodyScheduleId || entry.scheduleRun) {
    const schedRec = asRecord(entry.scheduleRun);
    const title =
      typeof schedRec?.title === 'string' ? schedRec.title.trim() : '';
    const slicedTitle = title ? sliceUtf16PrefixWellFormed(title, 36) : '';
    return {
      kind: 'system_wake',
      label: slicedTitle ? `定时任务 · ${slicedTitle}` : '定时任务',
    };
  }

  const rawAutomation = asRecord(inputConfig?._lodyAutomation);
  if (rawAutomation) {
    const maintenance = asRecord(rawAutomation.maintenance);
    if (maintenance?.kind === 'compact') {
      return { kind: 'system_wake', label: '上下文整理' };
    }
    const ruleId =
      typeof rawAutomation.ruleId === 'string' ? rawAutomation.ruleId : '';
    const eventRef =
      typeof rawAutomation.eventRef === 'string' ? rawAutomation.eventRef : '';
    const hint = `${ruleId} ${eventRef}`.toLowerCase();
    if (
      hint.includes('schedule') ||
      hint.includes('cron') ||
      hint.includes('timer')
    ) {
      return { kind: 'system_wake', label: '定时任务' };
    }
    return { kind: 'system_wake', label: '外部检查' };
  }

  if (entry.author !== undefined) {
    const parsedAuthor = readPaMessageAuthor(entry.author);
    if (parsedAuthor?.kind === 'human') {
      return { kind: 'human' };
    }
    const sourceTitle = extractSourceSessionTitle(text);
    if (sourceTitle) {
      return { kind: 'system_wake', label: sourceTitle };
    }
    if (parsedAuthor?.kind === 'agent') {
      const agentLabel = parsedAuthor.roleName || parsedAuthor.name;
      const slicedAgent = agentLabel
        ? sliceUtf16PrefixWellFormed(agentLabel, 48)
        : '';
      return {
        kind: 'system_wake',
        label: slicedAgent || 'Agent 消息',
      };
    }
    if (parsedAuthor?.kind === 'system') {
      if (text.startsWith('Results returned by delegated work')) {
        return { kind: 'system_wake', label: '子任务回执' };
      }
      if (PA_SCHEDULED_TEXT_PREFIX_RE.test(text)) {
        const schedTitle = text.match(PA_SCHEDULED_TITLE_LINE_RE)?.[1]?.trim();
        const slicedSched = schedTitle
          ? sliceUtf16PrefixWellFormed(schedTitle, 36)
          : '';
        return {
          kind: 'system_wake',
          label: slicedSched ? `定时任务 · ${slicedSched}` : '定时任务',
        };
      }
      return { kind: 'system_wake', label: '外部检查' };
    }
    return { kind: 'system_wake', label: 'Agent 消息' };
  }

  if (text.startsWith('Results returned by delegated work')) {
    return { kind: 'system_wake', label: '子任务回执' };
  }

  if (text.startsWith(PA_AGENT_SENDER_PREFIX)) {
    return {
      kind: 'system_wake',
      label: extractSourceSessionTitle(text) ?? 'Agent 消息',
    };
  }

  if (PA_SCHEDULED_TEXT_PREFIX_RE.test(text)) {
    const schedTitle = text.match(PA_SCHEDULED_TITLE_LINE_RE)?.[1]?.trim();
    const slicedSched = schedTitle
      ? sliceUtf16PrefixWellFormed(schedTitle, 36)
      : '';
    return {
      kind: 'system_wake',
      label: slicedSched ? `定时任务 · ${slicedSched}` : '定时任务',
    };
  }

  return { kind: 'human' };
}

function summarizeWakeupDetail(
  items: readonly Record<string, unknown>[],
  inputConfig: Record<string, unknown> | undefined,
): string | undefined {
  const texts: string[] = [];
  for (const item of items) {
    if (item?.type === 'text' && typeof item.text === 'string') {
      const trimmed = item.text.trim();
      if (trimmed) texts.push(trimmed);
    }
  }
  if (texts.length > 0) {
    return sliceUtf16PrefixWellFormed(texts.join('\n\n'), 4_000);
  }
  const completionLines: string[] = [];
  for (const item of items) {
    if (
      item?.type === 'operation_completion' ||
      item?.type === 'operation_completion_batch'
    ) {
      const op = asRecord(item.operation);
      const members = Array.isArray(item.members) ? item.members : [];
      const memberLines = members
        .map((m) => {
          const rec = asRecord(m);
          const title = nonEmptyString(rec?.title);
          const status = nonEmptyString(rec?.status);
          return title && status ? `${title} · ${status}` : (title ?? status);
        })
        .filter((line): line is string => Boolean(line));
      const head = pickNonEmptyString(
        op?.title,
        op?.summary,
        op?.reply,
        item.operationKind,
      );
      if (head) completionLines.push(head);
      completionLines.push(...memberLines);
    }
  }
  if (completionLines.length > 0) {
    return sliceUtf16PrefixWellFormed(completionLines.join('\n'), 4_000);
  }
  if (typeof inputConfig?.prompt === 'string' && inputConfig.prompt.trim()) {
    return sliceUtf16PrefixWellFormed(inputConfig.prompt.trim(), 4_000);
  }
  return undefined;
}

function deriveWakeupSource(
  entry: {
    id?: unknown;
    inputOrigin?: unknown;
    scheduleRun?: unknown;
    author?: unknown;
    inputConfig?: unknown;
    items?: readonly Record<string, unknown>[];
  },
  label: string,
): string {
  const inputConfig = asRecord(entry.inputConfig);
  const items = Array.isArray(entry.items) ? entry.items : [];
  const hasCompletion =
    (typeof entry.id === 'string' &&
      (entry.id.startsWith('inbox:completion') ||
        entry.id.includes(':inbox:completion'))) ||
    items.some(
      (item) =>
        item?.type === 'operation_completion' ||
        item?.type === 'operation_completion_batch',
    ) ||
    label === '子任务回执';
  if (hasCompletion) return 'receipt';
  if (
    inputConfig?._lodyScheduleId ||
    entry.scheduleRun ||
    label.startsWith('定时任务')
  ) {
    return 'schedule';
  }
  const rawAutomation = asRecord(inputConfig?._lodyAutomation);
  if (rawAutomation) {
    return (
      pickNonEmptyString(
        rawAutomation.source,
        rawAutomation.kind,
        rawAutomation.trigger,
        rawAutomation.ruleId,
      ) ?? 'automation'
    );
  }
  const parsedAuthor = readPaMessageAuthor(entry.author);
  if (parsedAuthor?.kind === 'agent') {
    return parsedAuthor.roleName ?? parsedAuthor.name ?? label;
  }
  if (parsedAuthor?.kind === 'system') {
    return 'system';
  }
  const origin = nonEmptyString(
    entry.inputOrigin ?? inputConfig?._lodyInputOrigin,
  );
  return origin ?? label;
}

/**
 * Option A non-human wakeup projection for PA user turns, strictly 1:1 with `classifyPaUserTurn`:
 * - `pa-react-*` -> `{ kind: 'hidden_reaction' }` (never render as user bubble)
 * - `system_wake` -> `{ kind: 'wakeup', source, summary, detail }`
 * - `continue` / `human` -> `null` (never reclassify human turns)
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
  const classification = classifyPaUserTurn(entry);
  if (classification.kind === 'reaction_wake') {
    return { kind: 'hidden_reaction' };
  }
  if (classification.kind === 'system_wake') {
    const inputConfig = asRecord(entry.inputConfig);
    const items = Array.isArray(entry.items) ? entry.items : [];
    const detail = summarizeWakeupDetail(items, inputConfig);
    return {
      kind: 'wakeup',
      source: deriveWakeupSource(entry, classification.label),
      summary: classification.label,
      ...(detail ? { detail } : {}),
    };
  }
  return null;
}
