import {
  proposalOf,
  type ProposalPresentation,
} from '../protocol/proposals.ts';
import {
  PA_FOLD_TURN_PREFIX,
  classifyPaUserWakeup,
  extractPaDelegationCardsFromToolItem,
  extractPaSayFromToolItem,
  hasExplicitDelegationCardStatus,
  isPaSayToolCallName,
  isPaSayToolItem,
  markExplicitDelegationCardStatus,
  matchPaDelegationToolItem,
  normalizePaDeliveryState,
  normalizePaReactions,
  normalizePaReplyTo,
  parseStreamingPaSayInput,
  reconcilePaSayToolItems,
  sanitizeWellFormedUtf16,
  sliceCodePoints,
  sliceUtf16PrefixWellFormed,
  sliceUtf16SuffixWellFormed,
  type PaDelegationCardSummary,
  type PaDeliveryState,
  type PaReplyTo,
  type PaSaySummary,
  type PaUserWakeupSummary,
} from '../protocol/hebi8-pa.ts';
import {
  operationPresentation,
  type OperationPresentation,
} from './operation-presentation.ts';
import {
  type SessionUsage,
  projectSessionUsage,
} from '../protocol/session-usage.ts';
import {
  readAgentMessageAuthor,
  type AgentMessageAuthorSummary,
} from '../protocol/message-author.ts';
import { presentMessageText } from '../protocol/message-references.ts';
import { splitMessageQuotes } from '../protocol/message-quotes.ts';
import {
  readTurnMetadata,
  type TurnMetadata,
} from '../protocol/turnMetadata.ts';
import { resolveSessionComposerState } from '../protocol/session-composer.ts';
import { executionProjection, type SteerReceipt } from './execution';
import { userTurnItems } from './edit-session.ts';
import type {
  ContainerID,
  LoroDoc,
  LoroList,
  LoroMap,
  LoroMovableList,
  LoroText,
} from 'loro-crdt/base64';

const LORO_CONTAINERS = new Set([
  'Text',
  'Map',
  'List',
  'Tree',
  'MovableList',
  'Counter',
]);
function isContainer(
  value: unknown,
): value is { id: ContainerID; kind(): string; toJSON(): unknown } {
  if (typeof value !== 'object' || value === null) return false;
  const proto = Object.getPrototypeOf(value);
  if (
    proto === null ||
    typeof proto !== 'object' ||
    typeof (proto as { kind?: unknown }).kind !== 'function'
  )
    return false;
  return LORO_CONTAINERS.has((value as { kind(): string }).kind());
}
import {
  disposeHistoryIndex,
  getHistoryIndex,
  hasEntryExecutionBlocker,
  isLoroList,
  isLoroMap,
  readContainerValue,
  readField,
  readScalar,
  readShallowInputConfig,
  readString,
  type LoroHistoryIndex,
} from './loro-history.ts';
import {
  parseQuestionMeta,
  samePermissionOutcome,
} from '../protocol/permissionQuestions.ts';
import type {
  LiveSessionStatus,
  QuestionMeta,
  QueuedAttachmentSummary,
  QueuedMessageSummary,
  QueuedRunConfigSummary,
} from '../models/session.ts';
import { billableTurnCount } from './billing';
import type { RoostHistorySyncState } from './upstream-roost.js';
import { previewSummary } from './preview';

export type SystemNoticeMeta = {
  reason?: string;
  code?: string;
  message?: string;
  trigger?: string;
  status?: string;
  kind?: string;
  generation?: number;
  nodeId?: string;
  usedBefore?: number;
  usedAfter?: number;
  foldedCount?: number;
  foldId?: string;
  command?: {
    action: string;
    name?: string;
    description?: string;
    promptPrefix?: string;
    patch?: RoleProposalFields;
  };
  before?: RoleProposalFields;
  outcome?: string;
  /** `agent_warning`: which Lody path raised it (web `AgentWarningNoticeBody`). */
  source?: string;
  /** `session_fork_origin`: the conversation this one was forked from. */
  sourceSessionId?: string;
  sourceTitle?: string;
  /** `resume_from_external_chat_history`: the imported history was cut to fit. */
  truncated?: boolean;
};

const SESSION_ROLLOVER_TURN_PREFIX = 'session-rollover:';
const BOARD_MAINTENANCE_TURN_PREFIX = 'board-maintenance:';

/**
 * Internal maintenance/rollover assistant replies (`:seal`, `:renew`, `:fold`,
 * `:memory`, `:compact`, `:handoff`) stay out of the visible chat transcript
 * and execution/unread state; their paired system divider represents the run.
 */
export function isHiddenInternalAssistantEntry(entry: any): boolean {
  if (
    entry?.role === 'assistant' &&
    typeof entry.userTurnId === 'string' &&
    (entry.userTurnId.startsWith(SESSION_ROLLOVER_TURN_PREFIX) ||
      entry.userTurnId.startsWith(BOARD_MAINTENANCE_TURN_PREFIX) ||
      entry.userTurnId.startsWith(PA_FOLD_TURN_PREFIX))
  ) {
    return true;
  }
  if (
    (entry?.role === 'assistant' || entry?.role === 'user') &&
    typeof entry.id === 'string' &&
    entry.id.startsWith(PA_FOLD_TURN_PREFIX)
  ) {
    return true;
  }
  return false;
}
type RoleProposalFields = {
  name?: string;
  description?: string;
  promptPrefix?: string;
};
export type OperationMemberSummary = {
  title: string;
  status: string;
};

/** Web `WorktreeScriptNoticeView` reads at most this much of a step's output. */
const WORKTREE_OUTPUT_TAIL = 8000;

export type ItemSummary =
  | {
      itemId: string;
      rev: number;
      type:
        | 'operation_progress'
        | 'operation_completion'
        | 'operation_completion_batch';
      operation: OperationPresentation;
      memberCount?: number;
      deliveryStatus?: string;
      members?: OperationMemberSummary[];
    }
  | {
      itemId: string;
      rev: number;
      type: 'system_notice';
      name: string;
      meta?: SystemNoticeMeta;
      /** `agent_role_proposal` / `schedule_proposal` / `schedule_edit_proposal`, when well-formed. */
      proposal?: ProposalPresentation;
    }
  | {
      itemId: string;
      rev: number;
      type: 'worktree_script';
      phase: 'setup' | 'cleanup';
      status: 'in_progress' | 'completed' | 'failed';
      /** Each command with the tail of its output. */
      steps: {
        command: string;
        status: 'in_progress' | 'completed' | 'failed';
        output: string;
      }[];
    }
  | { itemId: string; rev: number; type: 'text'; text: string }
  | { itemId: string; rev: number; type: 'thought'; text: string }
  | {
      itemId: string;
      rev: number;
      type: 'proposed_plan';
      turnId: string;
      markdown: string;
      status: 'delta' | 'completed' | 'cleared';
      isLatest: boolean;
    }
  | {
      itemId: string;
      rev: number;
      type: 'tool_call';
      kind: string;
      title: string;
      toolName?: string;
      status: string;
      path?: string;
      added?: number;
      removed?: number;
      hasDetail: boolean;
      recordedAtMs?: number;
      isPaSay?: boolean;
      paSay?: PaSaySummary;
      paDelegationCards?: PaDelegationCardSummary[];
      /** Plan text a `switch_mode` (plan-approval) card carries; see `planExitMarkdown`. */
      plan?: string;
      /** Web `isProcessStatusToolCall`: a one-line status (e.g. context compaction), not a tool card. */
      activityKind?: 'context_compaction' | 'codex_retry';
      permission?: {
        requestId: string;
        pending: boolean;
        options?: { optionId: string; name: string; kind?: string }[];
        kind?: 'permission' | 'ask_user_question';
        questionMeta?: QuestionMeta;
        /** The option a settled request was answered with (history `outcome.optionId`). */
        chosenOptionId?: string;
        /** The request was withdrawn (history outcome `cancelled`), not answered. */
        withdrawn?: boolean;
      };
    }
  | {
      itemId: string;
      rev: number;
      type: 'plan';
      entries: { content: string; status: string; priority?: string }[];
    }
  | {
      itemId: string;
      rev: number;
      type: 'goal';
      objective?: string;
      title?: string;
      status?: string;
    }
  | {
      itemId: string;
      rev: number;
      type: 'subagent_task';
      taskId: string;
      status: string;
      actor?: string;
      description?: string;
      lastToolName?: string;
      summary?: string;
      error?: string;
      isBackgrounded?: boolean;
      skipTranscript?: boolean;
      run?: SubagentRunSummary;
    }
  | { itemId: string; rev: number; type: string };

export type SubagentRunSummary = {
  sessionId?: string;
  state: string;
  modelId?: string;
  outputIncomplete?: boolean;
  cancel?: boolean;
  totalTokens?: number;
  toolCallCount?: number;
  contextUsagePercent?: number;
  /**
   * The session envelope carries only the latest step, with `itemCount` set to
   * the run's length; `subagentRun` reads every step when a sheet asks for it.
   */
  items: ItemSummary[];
  itemCount?: number;
  /** Compact `itemId -> rev` map for non-tail steps so an open detail sheet refreshes live. */
  itemRevs?: Record<string, number>;
};

export type EntrySummary = TurnMetadata & {
  id: string;
  rev: number;
  role: string;
  status: string;
  delivered?: boolean;
  finished: boolean;
  userTurnId?: string;
  /** A turn sent to resume an interrupted one. */
  deliveryKind?: 'continue';
  userId?: string;
  author?: AgentMessageAuthorSummary;
  executionId?: string;
  executionFinished?: boolean;
  steerCount?: number;
  delivery?: string;
  holdOpen?: boolean;
  timestamp?: string;
  startedAt?: number;
  endedAt?: number;
  permissionWaitMs?: number;
  modelInfo?: { modelId?: string; name?: string; thoughtLevel?: string };
  paDelivery?: PaDeliveryState;
  paReplyTo?: PaReplyTo;
  paReactions?: Record<string, string[]>;
  paWakeup?: PaUserWakeupSummary;
  items: ItemSummary[];
};

export type Envelope = {
  v: 1;
  status: string;
  reason?: string;
  liveStatus?: LiveSessionStatus;
  revision: number;
  sendReady?: boolean;
  controlReady?: boolean;
  billableTurnCount?: number;
  usage?: SessionUsage;
  historyHasMore?: boolean;
  historyLoading?: boolean;
  historySync?: RoostHistorySyncState;
  awaitingUserSince?: number;
  preview?: { label: string; active: boolean };
  composer?: {
    modelId?: string;
    modeId?: string;
    effort?: string;
    configOptionValues?: Record<string, string | boolean>;
    /** The Role the latest turn ran as; null after an explicit None (web). */
    agentRoleId?: string | null;
    /** The conversation's persisted MCP server selection (including [] when none). */
    mcpServerIds?: string[];
  };
  /** Active unfinished assistant turn ID from full history (including hidden maintenance turns). */
  activeTurnId?: string;
  composerTurnKey?: string;
  queuedMessages?: QueuedMessageSummary[];
  entries: EntrySummary[];
};

let revision = 0;
type CachedLoroEntry = {
  generation: number;
  version: number;
  entryDetailVersion: number;
  pendingKey: string;
  value: EntrySummary & { userTurnId?: string };
};
type CachedLoroItem = {
  generation: number;
  version: number;
  detailVersion: number;
  entryId: string;
  role: string;
  identity: string;
  projectedItemId: string;
  parentItemId?: string;
  value: ItemSummary;
};
type Projection = {
  revs: Map<string, { rev: number; fingerprint: string }>;
  finalizedItems: Map<
    string,
    { fingerprint: string; rev: number; value: ItemSummary }
  >;
  /** Invalidate tool details from change events without reading provider payloads. */
  detailVersions: Map<string, number>;
  itemDetailVersions: Map<string, number>;
  entries: Map<
    string,
    { fingerprint: string; value: EntrySummary & { userTurnId?: string } }
  >;
  loroEntries: Map<string, CachedLoroEntry>;
  loroItems: Map<string, CachedLoroItem>;
  unsubscribe: () => void;
};
const HISTORY = 'history';
const projections = new WeakMap<LoroDoc, Projection>();
function projectionFor(doc: LoroDoc) {
  let projection = projections.get(doc);
  if (!projection) {
    const history = doc.getList(HISTORY);
    projection = {
      revs: new Map(),
      finalizedItems: new Map(),
      detailVersions: new Map(),
      itemDetailVersions: new Map(),
      entries: new Map(),
      loroEntries: new Map(),
      loroItems: new Map(),
      unsubscribe: () => {},
    };
    projection.unsubscribe = doc.subscribe((batch) => {
      if (batch.by === 'checkout') {
        projection!.detailVersions.clear();
        projection!.itemDetailVersions.clear();
        return;
      }
      const changedEntries = new Set<string>();
      const changedItems = new Set<string>();
      for (const event of batch.events) {
        const [root, index] = event.path;
        if (root !== HISTORY || event.path.length < 2) continue;
        const entry =
          typeof index === 'number' && index >= 0 && index < history.length
            ? history.get(index)
            : undefined;
        const detailsChanged =
          event.path.some((part) =>
            ['content', 'rawInput', 'rawOutput', '_meta', 'run'].includes(
              String(part),
            ),
          ) ||
          (event.diff.type === 'map' &&
            Object.keys(event.diff.updated).some((key) =>
              [
                'content',
                'rawInput',
                'rawOutput',
                '_meta',
                'run',
                'items',
              ].includes(key),
            ));
        if (!detailsChanged || typeof index !== 'number') continue;
        if (
          isMap(entry) &&
          event.path.length >= 4 &&
          event.path[2] === 'items' &&
          typeof event.path[3] === 'number'
        ) {
          const itemsList = entry.get('items');
          if (
            isList(itemsList) &&
            event.path[3] >= 0 &&
            event.path[3] < itemsList.length
          ) {
            const topItem = itemsList.get(event.path[3]);
            if (
              isMap(topItem) &&
              event.path.length >= 7 &&
              event.path[4] === 'run' &&
              event.path[5] === 'items' &&
              typeof event.path[6] === 'number'
            ) {
              const runVal = topItem.get('run');
              const runItemsVal = readField(runVal, 'items');
              if (
                isList(runItemsVal) &&
                event.path[6] >= 0 &&
                event.path[6] < runItemsVal.length
              ) {
                const subItem = runItemsVal.get(event.path[6]);
                if (isMap(subItem)) {
                  changedItems.add(String(subItem.id));
                  continue;
                }
              }
            }
            if (isMap(topItem)) {
              changedItems.add(String(topItem.id));
              continue;
            }
            if (typeof (itemsList as LoroList).getIdAt === 'function') {
              changedItems.add(
                identityAt(itemsList as LoroList, event.path[3]),
              );
              continue;
            }
          }
        }
        if (index >= 0 && index < history.length) {
          changedEntries.add(identityAt(history, index));
        }
      }
      for (const id of changedEntries) {
        projection!.detailVersions.set(
          id,
          (projection!.detailVersions.get(id) ?? 0) + 1,
        );
      }
      for (const itemIdentity of changedItems) {
        projection!.itemDetailVersions.set(
          itemIdentity,
          (projection!.itemDetailVersions.get(itemIdentity) ?? 0) + 1,
        );
      }
    });
    projections.set(doc, projection);
  }
  return projection;
}
export function disposeProjection(doc: LoroDoc) {
  projections.get(doc)?.unsubscribe();
  projections.delete(doc);
  disposeHistoryIndex(doc);
}
/** Stops following a replica that is being discarded. */
export function releaseProjection(doc: LoroDoc) {
  disposeProjection(doc);
}

const plain = (value: unknown): any =>
  isText(value)
    ? value.toString()
    : isContainer(value)
      ? (value as { toJSON(): unknown }).toJSON()
      : value;
const kindOf = (value: unknown) =>
  isContainer(value) ? value.kind() : undefined;
const isText = (value: unknown): value is LoroText => kindOf(value) === 'Text';
const isMap = (value: unknown): value is LoroMap => kindOf(value) === 'Map';
const isList = (value: unknown): value is LoroList | LoroMovableList =>
  kindOf(value) === 'List' || kindOf(value) === 'MovableList';
const PAYLOAD_KEYS = new Set(['_meta', 'rawInput', 'rawOutput']);

type PermissionDecisionKind = 'pending' | 'allowed' | 'rejected' | 'withdrawn';

type InternalItemMeta = {
  readonly detailFingerprint?: string;
  readonly rawToolCallId?: string;
  readonly permissionDecision?: PermissionDecisionKind;
};
const internalItemMeta = new WeakMap<object, InternalItemMeta>();

function copyInternalItemMeta<T extends object>(source: object, target: T): T {
  const meta = internalItemMeta.get(source);
  if (meta) internalItemMeta.set(target, meta);
  return target;
}

function hashDetailPayload(
  content: unknown,
  rawInput: unknown,
  rawOutput: unknown,
  meta: unknown,
): string {
  let h1 = 0xdeadbeef;
  let h2 = 0x41c6ce57;
  const feed = (str: string) => {
    for (let i = 0; i < str.length; i += 1) {
      const ch = str.charCodeAt(i);
      h1 = Math.imul(h1 ^ ch, 2654435761);
      h2 = Math.imul(h2 ^ ch, 1597334677);
    }
  };
  const seen = new Set<object>();
  const visit = (val: unknown) => {
    const resolved = isContainer(val) ? plain(val) : val;
    if (resolved === undefined) {
      feed('u;');
      return;
    }
    if (resolved === null) {
      feed('n;');
      return;
    }
    const t = typeof resolved;
    if (t === 'string') {
      feed(`s:${(resolved as string).length}:`);
      feed(resolved as string);
      feed(';');
      return;
    }
    if (t === 'number' || t === 'boolean') {
      feed(`${t[0]}:${String(resolved)};`);
      return;
    }
    if (t !== 'object') {
      feed(`x:${String(resolved)};`);
      return;
    }
    const obj = resolved as object;
    if (seen.has(obj)) {
      feed('cyc;');
      return;
    }
    seen.add(obj);
    try {
      if (Array.isArray(obj)) {
        feed(`a:${obj.length}[`);
        for (let i = 0; i < obj.length; i += 1) {
          visit(obj[i]);
        }
        feed(']');
        return;
      }
      const rec = obj as Record<string, unknown>;
      const keys = Object.keys(rec).sort();
      feed(`o:${keys.length}{`);
      for (const k of keys) {
        feed(`k:${k.length}:`);
        feed(k);
        feed('=');
        visit(rec[k]);
      }
      feed('}');
    } finally {
      seen.delete(obj);
    }
  };
  visit(content);
  visit(rawInput);
  visit(rawOutput);
  visit(meta);
  h1 =
    Math.imul(h1 ^ (h1 >>> 16), 2246822507) ^
    Math.imul(h2 ^ (h2 >>> 13), 3266489909);
  h2 =
    Math.imul(h2 ^ (h2 >>> 16), 2246822507) ^
    Math.imul(h1 ^ (h1 >>> 13), 3266489909);
  return `${(h2 >>> 0).toString(16).padStart(8, '0')}${(h1 >>> 0).toString(16).padStart(8, '0')}`;
}

function boundRawPaSayString(value: unknown, maxCodePoints: number): unknown {
  const raw = plain(value);
  if (typeof raw === 'string' && raw.length > maxCodePoints) {
    return sliceCodePoints(raw, maxCodePoints + 1);
  }
  return raw;
}

function boundTrimmedPaSayString(
  value: unknown,
  maxCodePoints: number,
): unknown {
  const raw = plain(value);
  if (typeof raw !== 'string') return raw;
  const trimmed = raw.trim();
  if (trimmed.length > maxCodePoints) {
    return sliceCodePoints(trimmed, maxCodePoints + 1);
  }
  return trimmed;
}

function readFieldProp(target: unknown, key: string): unknown {
  if (isMap(target)) return target.get(key);
  if (target && typeof target === 'object' && !Array.isArray(target)) {
    return (target as Record<string, unknown>)[key];
  }
  return undefined;
}

function readBoundedPaSayCandidate(paSayField: unknown): unknown {
  if (paSayField === undefined) return undefined;
  if (isMap(paSayField)) {
    const rawParts = paSayField.get('parts');
    let partsList: unknown[] | undefined;
    if (isList(rawParts)) {
      if (rawParts.length > 32) return { invalid: true };
      partsList = [];
      for (let i = 0; i < rawParts.length; i += 1) {
        partsList.push(boundRawPaSayString(rawParts.get(i), 64 * 1024));
      }
    } else {
      const plainParts = plain(rawParts);
      if (!Array.isArray(plainParts) || plainParts.length > 32) {
        return { invalid: true };
      }
      partsList = plainParts.map((part) =>
        boundRawPaSayString(part, 64 * 1024),
      );
    }
    const out: Record<string, unknown> = { parts: partsList };
    const spokeId = paSayField.get('spokeId');
    if (spokeId !== undefined) {
      out.spokeId = boundTrimmedPaSayString(spokeId, 128);
    }
    const replyTo = paSayField.get('replyTo');
    if (replyTo !== undefined) {
      out.replyTo = boundTrimmedPaSayString(replyTo, 256);
    }
    const react = paSayField.get('react');
    if (react !== undefined) out.react = boundTrimmedPaSayString(react, 32);
    const end = paSayField.get('end');
    if (end !== undefined) out.end = plain(end);
    const timestamp = paSayField.get('timestamp');
    if (timestamp !== undefined) {
      out.timestamp = boundRawPaSayString(timestamp, 64);
    }
    return out;
  }
  if (
    !paSayField ||
    typeof paSayField !== 'object' ||
    Array.isArray(paSayField)
  ) {
    return { invalid: true };
  }
  const rec = paSayField as Record<string, unknown>;
  if (!Array.isArray(rec.parts) || rec.parts.length > 32) {
    return { invalid: true };
  }
  return {
    ...(rec.spokeId !== undefined
      ? { spokeId: boundTrimmedPaSayString(rec.spokeId, 128) }
      : {}),
    parts: rec.parts.map((part) => boundRawPaSayString(part, 64 * 1024)),
    ...(rec.replyTo !== undefined
      ? { replyTo: boundTrimmedPaSayString(rec.replyTo, 256) }
      : {}),
    ...(rec.react !== undefined
      ? { react: boundTrimmedPaSayString(rec.react, 32) }
      : {}),
    ...(rec.end !== undefined ? { end: rec.end } : {}),
    ...(rec.timestamp !== undefined
      ? { timestamp: boundRawPaSayString(rec.timestamp, 64) }
      : {}),
  };
}

function readBoundedPaSayMeta(metaField: unknown): unknown {
  if (metaField == null) return undefined;
  const lody = readFieldProp(metaField, 'lody');
  if (lody == null) return undefined;
  const paSayRaw = readFieldProp(lody, 'paSay');
  const paSayTimestampRaw = plain(readFieldProp(lody, 'paSayTimestamp'));
  if (paSayRaw === undefined && paSayTimestampRaw === undefined) {
    return undefined;
  }
  const boundedSay = readBoundedPaSayCandidate(paSayRaw);
  const boundedTimestamp =
    typeof paSayTimestampRaw === 'string'
      ? boundTrimmedPaSayString(paSayTimestampRaw, 64)
      : undefined;
  if (boundedSay === undefined && boundedTimestamp === undefined) {
    return undefined;
  }
  return {
    lody: {
      ...(boundedSay !== undefined ? { paSay: boundedSay } : {}),
      ...(boundedTimestamp !== undefined
        ? { paSayTimestamp: boundedTimestamp }
        : {}),
    },
  };
}

function readBoundedPaSayOutput(outputField: unknown): unknown {
  if (outputField == null) return outputField;
  if (
    !isMap(outputField) &&
    (typeof outputField !== 'object' || Array.isArray(outputField))
  ) {
    return true;
  }
  const paSayProp = readFieldProp(outputField, 'paSay');
  const paSayPlain = paSayProp === undefined ? undefined : plain(paSayProp);
  const candidateSource =
    paSayProp !== undefined && paSayPlain !== null ? paSayProp : outputField;
  const boundedCandidate = readBoundedPaSayCandidate(candidateSource);
  const paSayTimestampRaw = plain(readFieldProp(outputField, 'paSayTimestamp'));
  const boundedTimestamp =
    typeof paSayTimestampRaw === 'string'
      ? boundTrimmedPaSayString(paSayTimestampRaw, 64)
      : undefined;
  if (
    paSayProp !== undefined &&
    paSayPlain !== null &&
    boundedCandidate !== undefined
  ) {
    return {
      paSay: boundedCandidate,
      ...(boundedTimestamp !== undefined
        ? { paSayTimestamp: boundedTimestamp }
        : {}),
    };
  }
  if (
    boundedCandidate &&
    typeof boundedCandidate === 'object' &&
    !Array.isArray(boundedCandidate)
  ) {
    return {
      ...(boundedCandidate as Record<string, unknown>),
      ...(boundedTimestamp !== undefined
        ? { paSayTimestamp: boundedTimestamp }
        : {}),
    };
  }
  return true;
}

function collapseBoundedPaSayString(
  rawStr: string,
  allowCodexJsonObjectFallback: boolean,
): string {
  const direct = parseStreamingPaSayInput(rawStr);
  if (direct) return JSON.stringify(direct);
  if (allowCodexJsonObjectFallback) {
    const trimmed = rawStr.trim();
    if (trimmed.length > 0) {
      try {
        const parsed = JSON.parse(trimmed);
        const fallback = parseStreamingPaSayInput(parsed);
        if (fallback) return JSON.stringify(fallback);
      } catch {
        // Incomplete or invalid JSON string
      }
    }
  }
  return '';
}

function readBoundedPaSayInput(inputField: unknown): unknown {
  if (inputField == null) return inputField;
  type BuildFrame =
    | {
        kind: 'enter';
        source: unknown;
        isRoot?: boolean;
        allowCodexJsonObjectFallback?: boolean;
        assign?: { target: Record<string, unknown>; key: string };
      }
    | {
        kind: 'finish';
        source: object;
        out: Record<string, unknown>;
        assign?: { target: Record<string, unknown>; key: string };
      };
  const rootHolder: Record<string, unknown> = {};
  const activeAncestors = new Set<object>();
  const stack: BuildFrame[] = [
    {
      kind: 'enter',
      source: inputField,
      isRoot: true,
      assign: { target: rootHolder, key: 'root' },
    },
  ];
  while (stack.length > 0) {
    const frame = stack.pop()!;
    if (frame.kind === 'finish') {
      activeAncestors.delete(frame.source);
      const val = Object.keys(frame.out).length > 0 ? frame.out : true;
      if (frame.assign) frame.assign.target[frame.assign.key] = val;
      continue;
    }
    const current = isText(frame.source)
      ? frame.source.toString()
      : frame.source;
    if (current == null) {
      if (frame.assign) frame.assign.target[frame.assign.key] = current;
      continue;
    }
    if (!isContainer(current) && typeof current === 'string') {
      if (frame.assign) {
        frame.assign.target[frame.assign.key] = collapseBoundedPaSayString(
          current,
          frame.allowCodexJsonObjectFallback === true,
        );
      }
      continue;
    }
    if (
      !isMap(current) &&
      (typeof current !== 'object' || Array.isArray(current))
    ) {
      const raw = plain(current);
      if (frame.assign) {
        frame.assign.target[frame.assign.key] =
          typeof raw === 'string'
            ? collapseBoundedPaSayString(
                raw,
                frame.allowCodexJsonObjectFallback === true,
              )
            : true;
      }
      continue;
    }
    const objRef = current as object;
    if (activeAncestors.has(objRef)) {
      if (frame.assign) frame.assign.target[frame.assign.key] = true;
      continue;
    }
    activeAncestors.add(objRef);
    const out: Record<string, unknown> = {};
    const server = plain(readFieldProp(current, 'server'));
    const tool = plain(readFieldProp(current, 'tool'));
    if (typeof server === 'string') out.server = server;
    if (typeof tool === 'string') out.tool = tool;
    const isRootCodexEnvelope =
      frame.isRoot === true &&
      typeof server === 'string' &&
      typeof tool === 'string';
    const rawParts = readFieldProp(current, 'parts');
    if (isList(rawParts)) {
      const parts: unknown[] = [];
      for (let i = 0; i < rawParts.length; i += 1) {
        parts.push(plain(rawParts.get(i)));
      }
      out.parts = parts;
    } else if (rawParts !== undefined) {
      const plainParts = plain(rawParts);
      if (Array.isArray(plainParts)) {
        out.parts = plainParts.map((part) => plain(part));
      }
    }
    const replyTo = readFieldProp(current, 'replyTo');
    if (replyTo !== undefined) {
      const rawReplyTo = plain(replyTo);
      if (typeof rawReplyTo === 'string') out.replyTo = rawReplyTo;
    }
    const react = readFieldProp(current, 'react');
    if (react !== undefined) {
      const rawReact = plain(react);
      if (typeof rawReact === 'string') out.react = rawReact;
    }
    const end = readFieldProp(current, 'end');
    if (end !== undefined) {
      out.end = plain(end);
    }
    stack.push({
      kind: 'finish',
      source: objRef,
      out,
      assign: frame.assign,
    });
    const args = readFieldProp(current, 'arguments');
    if (args !== undefined) {
      stack.push({
        kind: 'enter',
        source: args,
        allowCodexJsonObjectFallback: isRootCodexEnvelope,
        assign: { target: out, key: 'arguments' },
      });
    }
    const argsJson = readFieldProp(current, 'argumentsJson');
    if (argsJson !== undefined) {
      stack.push({
        kind: 'enter',
        source: argsJson,
        assign: { target: out, key: 'argumentsJson' },
      });
    }
  }
  return rootHolder.root ?? true;
}

function readDelegationUntrimmedString(value: unknown): string | undefined {
  const raw = plain(value);
  return typeof raw === 'string' ? raw : undefined;
}

function readDelegationTrimmedIdentity(value: unknown): string | undefined {
  const raw = plain(value);
  if (typeof raw !== 'string') return undefined;
  const trimmed = raw.trim();
  return trimmed.length > 0 ? trimmed : undefined;
}

function readDelegationDetailString(value: unknown): string | undefined {
  const raw = plain(value);
  if (typeof raw !== 'string') return undefined;
  const trimmed = sanitizeWellFormedUtf16(raw.trim());
  return trimmed.length > 0 ? trimmed : undefined;
}

function readDelegationBoundedTitleFallback(
  value: unknown,
): string | undefined {
  const raw = plain(value);
  if (typeof raw !== 'string') return undefined;
  const trimmed = sanitizeWellFormedUtf16(raw.trim());
  if (!trimmed) return undefined;
  const sliced = sliceUtf16PrefixWellFormed(trimmed, 120).trim();
  return sliced.length > 0 ? sliced : undefined;
}

function readBoundedPaDelegationRow(
  rowField: unknown,
): Record<string, unknown> | undefined {
  if (
    !isMap(rowField) &&
    (!rowField || typeof rowField !== 'object' || Array.isArray(rowField))
  ) {
    return undefined;
  }
  const out: Record<string, unknown> = {};
  for (const key of [
    'sessionId',
    'createdSessionId',
    'targetSessionId',
    'id',
    'operationId',
    'title',
    'sessionTitle',
    'label',
  ] as const) {
    const str = readDelegationTrimmedIdentity(readFieldProp(rowField, key));
    if (str !== undefined) out[key] = str;
  }
  const rawStatus = readDelegationUntrimmedString(
    readFieldProp(rowField, 'status'),
  );
  if (rawStatus !== undefined) {
    out.status = rawStatus;
  }
  for (const key of ['reply', 'summary', 'message'] as const) {
    const str = readDelegationDetailString(readFieldProp(rowField, key));
    if (str !== undefined) out[key] = str;
  }
  const outputField = readFieldProp(rowField, 'output');
  if (outputField !== undefined) {
    const outStr = readDelegationDetailString(outputField);
    if (outStr !== undefined) {
      out.output = outStr;
    } else {
      const outText = readDelegationDetailString(
        readFieldProp(outputField, 'text'),
      );
      if (outText !== undefined) out.output = { text: outText };
    }
  }
  const errorField = readFieldProp(rowField, 'error');
  if (errorField !== undefined) {
    const errStr = readDelegationDetailString(errorField);
    if (errStr !== undefined) {
      out.error = errStr;
    } else {
      const errMsg = readDelegationDetailString(
        readFieldProp(errorField, 'message'),
      );
      if (errMsg !== undefined) out.error = { message: errMsg };
    }
  }
  const targetField = readFieldProp(rowField, 'target');
  if (targetField !== undefined) {
    const targetSessionId = readDelegationTrimmedIdentity(
      readFieldProp(targetField, 'sessionId'),
    );
    const targetTitle = readDelegationTrimmedIdentity(
      readFieldProp(targetField, 'title'),
    );
    if (targetSessionId !== undefined || targetTitle !== undefined) {
      out.target = {
        ...(targetSessionId !== undefined
          ? { sessionId: targetSessionId }
          : {}),
        ...(targetTitle !== undefined ? { title: targetTitle } : {}),
      };
    }
  }
  const sessionField = readFieldProp(rowField, 'session');
  if (sessionField !== undefined) {
    const sessId = readDelegationTrimmedIdentity(
      readFieldProp(sessionField, 'id'),
    );
    const sessTitle = readDelegationTrimmedIdentity(
      readFieldProp(sessionField, 'title'),
    );
    if (sessId !== undefined || sessTitle !== undefined) {
      out.session = {
        ...(sessId !== undefined ? { id: sessId } : {}),
        ...(sessTitle !== undefined ? { title: sessTitle } : {}),
      };
    }
  }
  const operationField = readFieldProp(rowField, 'operation');
  if (operationField !== undefined) {
    const opId = readDelegationTrimmedIdentity(
      readFieldProp(operationField, 'operationId'),
    );
    const id = readDelegationTrimmedIdentity(
      readFieldProp(operationField, 'id'),
    );
    if (opId !== undefined || id !== undefined) {
      out.operation = {
        ...(opId !== undefined ? { operationId: opId } : {}),
        ...(id !== undefined ? { id } : {}),
      };
    }
  }
  return Object.keys(out).length > 0 ? out : undefined;
}

function readBoundedPaDelegationOutput(outputField: unknown): unknown {
  if (outputField == null) return outputField;
  const resolved = isText(outputField) ? outputField.toString() : outputField;
  if (!isContainer(resolved) && typeof resolved === 'string') {
    const trimmed = resolved.trim();
    if (trimmed.startsWith('{')) {
      try {
        const parsed = JSON.parse(trimmed);
        return readBoundedPaDelegationOutput(parsed);
      } catch {
        return true;
      }
    }
    return true;
  }
  if (
    !isMap(resolved) &&
    (typeof resolved !== 'object' || Array.isArray(resolved))
  ) {
    const raw = plain(resolved);
    if (typeof raw === 'string') return readBoundedPaDelegationOutput(raw);
    return true;
  }
  const base = readBoundedPaDelegationRow(resolved) ?? {};
  for (const listKey of ['items', 'results', 'sessions', 'targets'] as const) {
    const listField = readFieldProp(resolved, listKey);
    if (isList(listField)) {
      const rows: Record<string, unknown>[] = [];
      for (let i = 0; i < listField.length; i += 1) {
        const row = readBoundedPaDelegationRow(listField.get(i));
        if (row) rows.push(row);
      }
      if (rows.length > 0) base[listKey] = rows;
    } else if (Array.isArray(listField)) {
      const rows: Record<string, unknown>[] = [];
      for (const elem of listField) {
        const row = readBoundedPaDelegationRow(elem);
        if (row) rows.push(row);
      }
      if (rows.length > 0) base[listKey] = rows;
    }
  }
  return Object.keys(base).length > 0 ? base : true;
}

function readBoundedPaDelegationInputObject(
  inputField: unknown,
): Record<string, unknown> | undefined {
  if (
    !isMap(inputField) &&
    (!inputField || typeof inputField !== 'object' || Array.isArray(inputField))
  ) {
    return undefined;
  }
  const out: Record<string, unknown> = {};
  for (const key of [
    'operationId',
    'sessionId',
    'targetSessionId',
    'title',
    'sessionTitle',
  ] as const) {
    const str = readDelegationTrimmedIdentity(readFieldProp(inputField, key));
    if (str !== undefined) out[key] = str;
  }
  for (const key of ['prompt', 'task'] as const) {
    const str = readDelegationBoundedTitleFallback(
      readFieldProp(inputField, key),
    );
    if (str !== undefined) out[key] = str;
  }
  return Object.keys(out).length > 0 ? out : undefined;
}

function readBoundedPaDelegationInput(inputField: unknown): unknown {
  if (inputField == null) return inputField;
  const resolved = isText(inputField) ? inputField.toString() : inputField;
  if (!isContainer(resolved) && typeof resolved === 'string') {
    const trimmed = resolved.trim();
    if (trimmed.startsWith('{')) {
      try {
        return readBoundedPaDelegationInput(JSON.parse(trimmed));
      } catch {
        return true;
      }
    }
    return true;
  }
  if (
    !isMap(resolved) &&
    (typeof resolved !== 'object' || Array.isArray(resolved))
  ) {
    const raw = plain(resolved);
    if (typeof raw === 'string') return readBoundedPaDelegationInput(raw);
    return true;
  }
  const server = plain(readFieldProp(resolved, 'server'));
  const tool = plain(readFieldProp(resolved, 'tool'));
  if (typeof server === 'string' && typeof tool === 'string') {
    const argsField = readFieldProp(resolved, 'arguments');
    let boundedArgs: unknown;
    if (argsField !== undefined) {
      const argsPlain = isText(argsField)
        ? argsField.toString()
        : isContainer(argsField)
          ? isMap(argsField)
            ? undefined
            : plain(argsField)
          : argsField;
      if (typeof argsPlain === 'string') {
        const trimmed = argsPlain.trim();
        if (trimmed.startsWith('{')) {
          try {
            boundedArgs = readBoundedPaDelegationInputObject(
              JSON.parse(trimmed),
            );
          } catch {
            boundedArgs = undefined;
          }
        }
      } else {
        boundedArgs = readBoundedPaDelegationInputObject(argsField);
      }
    }
    return {
      server,
      tool,
      ...(boundedArgs !== undefined ? { arguments: boundedArgs } : {}),
    };
  }
  return readBoundedPaDelegationInputObject(resolved) ?? true;
}

function isCodexLodyPaInput(rawInput: unknown): {
  isSay: boolean;
  isDelegation: boolean;
} {
  const server = plain(readFieldProp(rawInput, 'server'));
  const tool = plain(readFieldProp(rawInput, 'tool'));
  if (
    typeof server !== 'string' ||
    typeof tool !== 'string' ||
    server.trim().toLowerCase() !== 'lody'
  ) {
    return { isSay: false, isDelegation: false };
  }
  return {
    isSay: isPaSayToolCallName({ toolName: tool }),
    isDelegation: matchPaDelegationToolItem({ toolName: tool }) !== null,
  };
}

function buildLightRawInput(
  field: unknown,
  options: {
    isPlanSwitch: boolean;
    isNamedPaSay: boolean;
    isPaDelegation: boolean;
    hasCodexEnvelope: boolean;
  },
): unknown {
  if (field == null) return field;
  let base: unknown;
  if (options.isNamedPaSay) {
    base = readBoundedPaSayInput(field);
  } else if (options.isPaDelegation) {
    base = readBoundedPaDelegationInput(field);
  } else if (options.hasCodexEnvelope) {
    const server = plain(readFieldProp(field, 'server'));
    const tool = plain(readFieldProp(field, 'tool'));
    if (typeof server === 'string' && typeof tool === 'string') {
      base = { server, tool };
    }
  }
  if (options.isPlanSwitch) {
    const plan = plain(readFieldProp(field, 'plan'));
    if (typeof plan === 'string') {
      if (base && typeof base === 'object' && !Array.isArray(base)) {
        return { ...(base as Record<string, unknown>), plan };
      }
      return { plan };
    }
  }
  return base !== undefined ? base : true;
}

function lightPaSayContent(value: unknown) {
  const rawList = isList(value) ? (value.toJSON() as unknown[]) : value;
  if (!Array.isArray(rawList)) return lightContent(value);
  return rawList.map((block: any) => {
    if (block?.type === 'diff') return block;
    if (
      block?.type === 'content' &&
      block.content?.type === 'text' &&
      typeof block.content.text === 'string'
    ) {
      const trimmed = block.content.text.trim();
      if (trimmed.startsWith('{')) {
        try {
          const parsed = JSON.parse(trimmed);
          const bounded = readBoundedPaSayOutput(parsed);
          if (bounded && typeof bounded === 'object') {
            return {
              type: 'content',
              content: {
                type: 'text',
                text: JSON.stringify(bounded),
              },
            };
          }
        } catch {
          // Not valid complete JSON
        }
      }
    }
    return lightBlock(block);
  });
}

function lightPaDelegationContent(value: unknown) {
  const rawList = isList(value) ? (value.toJSON() as unknown[]) : value;
  if (!Array.isArray(rawList)) return lightContent(value);
  return rawList.map((block: any) => {
    if (block?.type === 'diff') return block;
    if (
      block?.type === 'content' &&
      block.content?.type === 'text' &&
      typeof block.content.text === 'string'
    ) {
      const trimmed = block.content.text.trim();
      if (trimmed.startsWith('{')) {
        const bounded = readBoundedPaDelegationOutput(trimmed);
        if (bounded && typeof bounded === 'object') {
          return {
            type: 'content',
            content: {
              type: 'text',
              text: JSON.stringify(bounded),
            },
          };
        }
      }
    }
    if (block?.type === 'terminal_output' && typeof block.output === 'string') {
      const trimmed = block.output.trim();
      if (trimmed.startsWith('{')) {
        const bounded = readBoundedPaDelegationOutput(trimmed);
        if (bounded && typeof bounded === 'object') {
          return {
            type: 'terminal_output',
            output: JSON.stringify(bounded),
          };
        }
      }
    }
    return lightBlock(block);
  });
}

function lightBlock(block: unknown) {
  if (isMap(block)) {
    const type = plain(block.get('type'));
    return type === 'diff' ? block.toJSON() : { type };
  }
  const value = block as any;
  return value?.type === 'diff' ? value : { type: value?.type };
}
function lightContent(value: unknown) {
  if (isList(value)) {
    const blocks = [];
    for (let i = 0; i < value.length; i++)
      blocks.push(lightBlock(value.get(i)));
    return blocks;
  }
  return Array.isArray(value) ? value.map(lightBlock) : plain(value);
}
function lightItems(value: unknown) {
  if (isList(value)) {
    const items = [];
    for (let i = 0; i < value.length; i++) items.push(lightItem(value.get(i)));
    return items;
  }
  return Array.isArray(value) ? value.map(lightItem) : plain(value);
}
function lightRun(run: unknown) {
  if (isMap(run)) {
    const value: Record<string, unknown> = {};
    for (const key of run.keys())
      value[key] =
        key === 'items' ? lightItems(run.get(key)) : plain(run.get(key));
    return value;
  }
  const value = run as any;
  return value && typeof value === 'object' && 'items' in value
    ? { ...value, items: lightItems(value.items) }
    : value;
}
function lightItem(item: unknown): any {
  if (isMap(item)) {
    const isPlanSwitch = plain(item.get('kind')) === 'switch_mode';
    const toolCallId = plain(item.get('toolCallId'));
    const toolName = plain(item.get('toolName'));
    const title = plain(item.get('title'));
    const rawMetaField = item.get('_meta');
    const paSayMeta = readBoundedPaSayMeta(rawMetaField);
    const rawInputField = item.get('rawInput');
    const hasCodexEnvelope =
      typeof plain(readFieldProp(rawInputField, 'server')) === 'string' &&
      typeof plain(readFieldProp(rawInputField, 'tool')) === 'string';
    const codexHint = isCodexLodyPaInput(rawInputField);
    const isNamedPaSay =
      (typeof toolCallId === 'string' && toolCallId.startsWith('pa_say_')) ||
      (hasCodexEnvelope
        ? codexHint.isSay
        : isPaSayToolCallName({ toolName, title }));
    const isPaDelegation =
      !isNamedPaSay &&
      (hasCodexEnvelope
        ? codexHint.isDelegation
        : matchPaDelegationToolItem({ toolName, title }) !== null);
    const value: Record<string, unknown> = {};
    for (const key of item.keys()) {
      if (PAYLOAD_KEYS.has(key)) {
        const field = item.get(key);
        if (key === '_meta') {
          if (paSayMeta !== undefined) value._meta = paSayMeta;
        } else if (key === 'rawInput') {
          if (field != null) {
            value.rawInput = buildLightRawInput(field, {
              isPlanSwitch,
              isNamedPaSay,
              isPaDelegation,
              hasCodexEnvelope,
            });
          }
        } else if (key === 'rawOutput' && isNamedPaSay) {
          if (field != null) value.rawOutput = readBoundedPaSayOutput(field);
        } else if (key === 'rawOutput' && isPaDelegation) {
          if (field != null) {
            value.rawOutput = readBoundedPaDelegationOutput(field);
          }
        } else if (field != null) {
          value[key] = true;
        }
        continue;
      }
      const field = item.get(key);
      if (key === 'content') {
        if (isPlanSwitch) value.content = plain(field);
        else if (isNamedPaSay) value.content = lightPaSayContent(field);
        else if (isPaDelegation) {
          value.content = lightPaDelegationContent(field);
        } else value.content = lightContent(field);
      } else if (key === 'run') {
        value.run = lightRun(field);
      } else {
        value[key] = plain(field);
      }
    }
    return value;
  }
  if (!item || typeof item !== 'object' || Array.isArray(item)) return item;
  const rec = item as Record<string, unknown>;
  const isPlanSwitch = rec.kind === 'switch_mode';
  const paSayMeta = readBoundedPaSayMeta(rec._meta);
  const hasCodexEnvelope =
    typeof readFieldProp(rec.rawInput, 'server') === 'string' &&
    typeof readFieldProp(rec.rawInput, 'tool') === 'string';
  const codexHint = isCodexLodyPaInput(rec.rawInput);
  const isNamedPaSay =
    (typeof rec.toolCallId === 'string' &&
      rec.toolCallId.startsWith('pa_say_')) ||
    (hasCodexEnvelope
      ? codexHint.isSay
      : isPaSayToolCallName({
          toolName: rec.toolName,
          title: rec.title,
        }));
  const isPaDelegation =
    !isNamedPaSay &&
    (hasCodexEnvelope
      ? codexHint.isDelegation
      : matchPaDelegationToolItem({
          toolName: rec.toolName,
          title: rec.title,
        }) !== null);
  const value: Record<string, unknown> = {};
  for (const [key, field] of Object.entries(rec)) {
    if (PAYLOAD_KEYS.has(key)) {
      if (key === '_meta') {
        if (paSayMeta !== undefined) value._meta = paSayMeta;
      } else if (key === 'rawInput') {
        if (field != null) {
          value.rawInput = buildLightRawInput(field, {
            isPlanSwitch,
            isNamedPaSay,
            isPaDelegation,
            hasCodexEnvelope,
          });
        }
      } else if (key === 'rawOutput' && isNamedPaSay) {
        if (field != null) value.rawOutput = readBoundedPaSayOutput(field);
      } else if (key === 'rawOutput' && isPaDelegation) {
        if (field != null) {
          value.rawOutput = readBoundedPaDelegationOutput(field);
        }
      } else if (field != null) {
        value[key] = true;
      }
      continue;
    }
    if (key === 'content') {
      if (isPlanSwitch) value.content = field;
      else if (isNamedPaSay) value.content = lightPaSayContent(field);
      else if (isPaDelegation) value.content = lightPaDelegationContent(field);
      else value.content = lightContent(field);
    } else if (key === 'run') {
      value.run = lightRun(field);
    } else {
      value[key] = field;
    }
  }
  return value;
}
export function decodeSubagentChildItemId(
  itemId: string,
): [string, string] | null {
  if (!itemId.startsWith('[')) return null;
  try {
    const parsed = JSON.parse(itemId);
    if (
      Array.isArray(parsed) &&
      parsed.length === 2 &&
      typeof parsed[0] === 'string' &&
      typeof parsed[1] === 'string'
    ) {
      return [parsed[0], parsed[1]];
    }
  } catch {
    return null;
  }
  return null;
}

const itemRevKey = (entryId: string, itemId: string) => {
  const sub = decodeSubagentChildItemId(itemId);
  return sub
    ? JSON.stringify(['subitem', entryId, sub[0], sub[1]])
    : JSON.stringify(['item', entryId, itemId]);
};
const entryRevKey = (entryId: string) => JSON.stringify(['entry', entryId]);
const queueRevKey = (queuedId: string) => JSON.stringify(['queue', queuedId]);

export function pendingPermissionKey(
  entryId: string,
  itemId: string,
  requestId: string,
): string {
  return JSON.stringify(['perm', entryId, itemId, requestId]);
}

export function pendingNoticeKey(entryId: string, itemId: string): string {
  return JSON.stringify(['notice', entryId, itemId]);
}

export function parsePendingNoticeEntryId(noticeKey: string): string {
  if (noticeKey.startsWith('[')) {
    try {
      const parsed = JSON.parse(noticeKey);
      if (
        Array.isArray(parsed) &&
        parsed[0] === 'notice' &&
        typeof parsed[1] === 'string'
      ) {
        return parsed[1];
      }
    } catch {
      // Fall back to legacy slash split
    }
  }
  const slashIdx = noticeKey.indexOf('/');
  return slashIdx >= 0 ? noticeKey.slice(0, slashIdx) : '';
}

function bump(projection: Projection, key: string, fingerprint: string) {
  const previous = projection.revs.get(key);
  if (previous && previous.fingerprint === fingerprint) return previous.rev;
  const rev = (previous?.rev ?? 0) + 1;
  projection.revs.set(key, { rev, fingerprint });
  return rev;
}

export function itemRev(doc: LoroDoc, entryId: string, itemId: string) {
  return projectionFor(doc).revs.get(itemRevKey(entryId, itemId))?.rev ?? 0;
}

export function identityAt(list: LoroList, index: number) {
  const id = list.getIdAt(index);
  return id ? `${id.peer}:${id.counter}` : `idx:${index}`;
}

export function entryFallbackIdentity(
  history: LoroList | undefined,
  position: number,
): string {
  if (!history) return `idx:${position}`;
  const container = history.get(position);
  return isMap(container) ? identityAt(history, position) : `idx:${position}`;
}

export function itemFallbackIdentity(
  history: LoroList | undefined,
  entryIndex: number,
  rawEntryId: string,
  itemsContainer: unknown,
  itemIndex: number,
): string {
  if (!history) return `idx:${rawEntryId}:${itemIndex}`;
  if (
    isList(itemsContainer) &&
    typeof (itemsContainer as LoroList).getIdAt === 'function' &&
    itemIndex >= 0 &&
    itemIndex < itemsContainer.length &&
    isMap((itemsContainer as LoroList).get(itemIndex))
  ) {
    return identityAt(itemsContainer as LoroList, itemIndex);
  }
  return `idx:${entryIndex}:${itemIndex}`;
}

export function uniqueEntryId(
  seen: Set<string>,
  rawId: unknown,
  fallbackIdentity: string,
  position: number,
): string {
  const rawStr = rawId !== undefined && rawId !== null ? String(rawId) : '';
  const base = rawStr.length > 0 ? rawStr : fallbackIdentity;
  if (!seen.has(base)) {
    seen.add(base);
    return base;
  }
  let seq = position;
  let next = `${base}#${seq}`;
  while (seen.has(next)) {
    seq += 1;
    next = `${base}#${seq}`;
  }
  seen.add(next);
  return next;
}

export function uniqueItemId(
  seen: Set<string>,
  candidate: string,
  fallbackIdentity: string,
  index: number,
  options?: { allowSubagentEncodedShape?: boolean },
): string {
  const base = candidate.length > 0 ? candidate : fallbackIdentity;
  const reservedTopLevel =
    options?.allowSubagentEncodedShape !== true &&
    decodeSubagentChildItemId(base) !== null;
  if (!reservedTopLevel && !seen.has(base)) {
    seen.add(base);
    return base;
  }
  const withIdentity = `${base}#${fallbackIdentity}`;
  if (!seen.has(withIdentity)) {
    seen.add(withIdentity);
    return withIdentity;
  }
  let seq = index;
  let next = `${base}#${seq}`;
  while (seen.has(next)) {
    seq += 1;
    next = `${base}#${seq}`;
  }
  seen.add(next);
  return next;
}

function finalizeEntryItemRevs(
  projection: Projection,
  entryId: string,
  items: ItemSummary[],
): ItemSummary[] {
  let changed = false;
  const result = items.map((item) => {
    const meta = internalItemMeta.get(item);
    const key = itemRevKey(entryId, item.itemId);
    const fingerprint = JSON.stringify({
      ...item,
      rev: 0,
      ...(meta?.detailFingerprint !== undefined
        ? { _detail: meta.detailFingerprint }
        : {}),
    });
    const rev = bump(projection, key, fingerprint);
    const prev = projection.finalizedItems.get(key);
    if (prev && prev.rev === rev && prev.fingerprint === fingerprint) {
      if (meta) internalItemMeta.set(prev.value, meta);
      if (prev.value !== item) changed = true;
      return prev.value;
    }
    const finalized =
      item.rev === rev ? item : copyInternalItemMeta(item, { ...item, rev });
    if (finalized !== item) changed = true;
    projection.finalizedItems.set(key, {
      fingerprint,
      rev,
      value: finalized,
    });
    return finalized;
  });
  return changed ? result : items;
}

function finiteNumberOrUndefined(value: unknown): number | undefined {
  return typeof value === 'number' && Number.isFinite(value)
    ? value
    : undefined;
}

/**
 * Plan text carried by a plan-approval (`switch_mode`) card — web
 * `resolvePlanExitMarkdown` (`packages/components/.../plan-surface.ts`).
 * Claude puts it in `rawInput.plan` (its `content` can later be replaced by a
 * status message), Kimi in the first `content` text block; Codex carries none
 * here and renders a separate `proposed_plan` item instead.
 */
function planExitMarkdown(raw: any): string | undefined {
  const rawPlan = raw.rawInput?.plan;
  if (typeof rawPlan === 'string' && rawPlan.trim()) return rawPlan.trim();
  const block = (Array.isArray(raw.content) ? raw.content : []).find(
    (block: any) =>
      block?.type === 'content' &&
      block.content?.type === 'text' &&
      typeof block.content.text === 'string' &&
      block.content.text.trim(),
  );
  return block ? String(block.content.text).trim() : undefined;
}
function countDiff(content: unknown) {
  if (!Array.isArray(content)) return undefined;
  let added = 0,
    removed = 0,
    path: string | undefined;
  for (const block of content) {
    if (!block || block.type !== 'diff') continue;
    path ??= typeof block.path === 'string' ? block.path : undefined;
    const before = String(block.oldText ?? '').split('\n');
    const after = String(block.newText ?? '').split('\n');
    const shared = new Set(before);
    for (const line of after) if (!shared.has(line)) added += 1;
    const target = new Set(after);
    for (const line of before) if (!target.has(line)) removed += 1;
  }
  return path === undefined && added === 0 && removed === 0
    ? undefined
    : { path, added, removed };
}

type EntryTiming = {
  timestampMs: number;
  unfinished: boolean;
};

function resolveEntryTiming(
  timestamp: string | undefined,
  startedAt: number | undefined,
  finished: boolean,
  endedAt: number | undefined,
): EntryTiming {
  let timestampMs = 0;
  if (typeof timestamp === 'string' && timestamp) {
    const parsed = Date.parse(timestamp);
    if (Number.isFinite(parsed) && parsed > 0) timestampMs = parsed;
  }
  if (
    timestampMs === 0 &&
    typeof startedAt === 'number' &&
    Number.isFinite(startedAt)
  ) {
    timestampMs = startedAt;
  }
  const unfinished = !finished && typeof endedAt !== 'number';
  return { timestampMs, unfinished };
}

function resolvePermissionDecision(
  outcome: any,
  options: any[] | undefined,
): PermissionDecisionKind {
  if (outcome == null) return 'pending';
  if (outcome?.outcome === 'cancelled') return 'withdrawn';
  if (outcome?.outcome === 'rejected' || outcome?.outcome === 'denied') {
    return 'rejected';
  }
  if (outcome?.outcome === 'selected') {
    if (
      typeof outcome.optionId !== 'string' ||
      outcome.optionId.length === 0 ||
      !Array.isArray(options)
    ) {
      return 'rejected';
    }
    const chosen = options.find((opt) => opt?.optionId === outcome.optionId);
    if (!chosen) {
      return 'rejected';
    }
    if (typeof chosen.kind === 'string' && chosen.kind.startsWith('reject')) {
      return 'rejected';
    }
    return 'allowed';
  }
  return 'allowed';
}

function summarizeItem(
  projection: Projection,
  raw: any,
  entryId: string,
  identity: string,
  parentItemId?: string,
  _entryTiming?: EntryTiming,
  projectedLocalId?: string,
  detailEntryKey?: string,
  parentDetailKey?: string,
  usePayloadDetailDigest = false,
  precomputedDetailDigest?: string,
  backingContainer?: unknown,
) {
  const type = String(raw?.type ?? 'unknown');
  const rawToolCallId =
    type === 'tool_call' &&
    typeof raw.toolCallId === 'string' &&
    raw.toolCallId.length > 0
      ? raw.toolCallId
      : undefined;
  const localId = projectedLocalId ?? rawToolCallId ?? identity;
  const itemId = parentItemId
    ? JSON.stringify([parentItemId, localId])
    : localId;

  if (
    [
      'operation_progress',
      'operation_completion',
      'operation_completion_batch',
    ].includes(type)
  ) {
    const operation = operationPresentation(raw);
    if (
      type === 'operation_completion' ||
      type === 'operation_completion_batch'
    ) {
      const members = (
        type === 'operation_completion_batch'
          ? (raw.members ?? []).slice(0, 50)
          : [raw]
      )
        .flatMap((member: any): OperationMemberSummary[] => {
          const completion = member.completion;
          const result =
            completion?.type === 'result'
              ? completion.value
              : completion?.partial;
          if (completion?.type === 'error')
            return [
              {
                title: completion.error.message,
                status: 'failed',
              },
            ];
          if (
            completion?.type === 'result' &&
            (member.operationKind === 'board_report' ||
              member.source === 'board_report')
          ) {
            return (result?.boardReport?.events ?? []).map((event: any) => ({
              title: event.title ?? event.sessionId,
              status: event.kind,
            }));
          }
          return (result?.items ?? []).map((item: any) => ({
            title: item.label ?? item.target?.sessionId ?? member.operationKind,
            status: item.status,
          }));
        })
        .slice(0, 50);
      return {
        itemId,
        rev: 0,
        type,
        operation,
        memberCount: raw.memberCount ?? members.length,
        deliveryStatus: raw.deliveryStatus,
        members,
      } as ItemSummary;
    }
    return {
      itemId,
      rev: 0,
      type,
      operation,
    } as ItemSummary;
  }

  if (type === 'system_notice') {
    const name = typeof raw.name === 'string' ? raw.name : '';
    const string = (field: string) =>
      typeof raw.meta?.[field] === 'string'
        ? (raw.meta[field] as string)
        : undefined;
    const noticeMeta: SystemNoticeMeta = {
      reason: string('reason'),
      code: string('code'),
      message: string('message'),
    };
    for (const field of ['source', 'sourceSessionId', 'sourceTitle'] as const) {
      const value = string(field);
      if (value !== undefined) noticeMeta[field] = value;
    }
    if (raw.meta?.truncated === true) noticeMeta.truncated = true;
    const finiteNumber = (field: string) =>
      typeof raw.meta?.[field] === 'number' && Number.isFinite(raw.meta[field])
        ? (raw.meta[field] as number)
        : undefined;
    if (name === 'board_context_maintenance') {
      const usedBefore = finiteNumber('usedBefore');
      const usedAfter = finiteNumber('usedAfter');
      const nodeId = string('nodeId');
      const foldedCount = finiteNumber('foldedCount');
      const foldId = string('foldId');
      Object.assign(noticeMeta, {
        trigger: string('trigger'),
        status: string('status'),
        kind: string('kind'),
        ...(usedBefore !== undefined ? { usedBefore } : {}),
        ...(usedAfter !== undefined ? { usedAfter } : {}),
        ...(nodeId !== undefined ? { nodeId } : {}),
        ...(foldedCount !== undefined ? { foldedCount } : {}),
        ...(foldId !== undefined ? { foldId } : {}),
      });
    }
    if (name === 'session_context_rollover') {
      const generation = finiteNumber('generation');
      const nodeId = string('nodeId');
      const usedBefore = finiteNumber('usedBefore');
      const usedAfter = finiteNumber('usedAfter');
      Object.assign(noticeMeta, {
        kind: string('kind'),
        trigger: string('trigger'),
        status: string('status'),
        ...(generation !== undefined ? { generation } : {}),
        ...(nodeId !== undefined ? { nodeId } : {}),
        ...(usedBefore !== undefined ? { usedBefore } : {}),
        ...(usedAfter !== undefined ? { usedAfter } : {}),
      });
    }
    if (name === 'pa_fold_rollover') {
      const nodeId = string('nodeId');
      const foldId = string('foldId');
      const foldedCount = finiteNumber('foldedCount');
      const usedBefore = finiteNumber('usedBefore');
      const usedAfter = finiteNumber('usedAfter');
      Object.assign(noticeMeta, {
        kind: string('kind') ?? 'pa_fold_rollover',
        trigger: string('trigger'),
        status: string('status'),
        ...(nodeId !== undefined ? { nodeId } : {}),
        ...(foldId !== undefined ? { foldId } : {}),
        ...(foldedCount !== undefined ? { foldedCount } : {}),
        ...(usedBefore !== undefined ? { usedBefore } : {}),
        ...(usedAfter !== undefined ? { usedAfter } : {}),
      });
    }
    if (name === 'agent_role_proposal' && raw.meta?.command) {
      const fields = ({
        name,
        description,
        promptPrefix,
      }: RoleProposalFields) => ({ name, description, promptPrefix });
      const command = raw.meta.command;
      noticeMeta.command = {
        action: command.action,
        ...fields(command),
        ...(command.patch ? { patch: fields(command.patch) } : {}),
      };
      if (raw.meta.before) noticeMeta.before = fields(raw.meta.before);
      noticeMeta.outcome = raw.meta.outcome;
    }
    const proposal = proposalOf(name, raw.meta);
    return {
      itemId,
      rev: 0,
      type,
      name,
      meta: noticeMeta,
      ...(proposal ? { proposal } : {}),
    };
  }

  if (
    type === 'worktree_script' &&
    (raw.phase === 'setup' || raw.phase === 'cleanup') &&
    ['in_progress', 'completed', 'failed'].includes(raw.status)
  ) {
    const status = (value: unknown) =>
      value === 'in_progress' || value === 'completed' || value === 'failed'
        ? value
        : undefined;
    const steps = (Array.isArray(raw.steps) ? raw.steps : []).flatMap(
      (step: any) => {
        const state = status(step?.status);
        if (typeof step?.command !== 'string' || !state) return [];
        const output = typeof step.output === 'string' ? step.output : '';
        return [
          {
            command: step.command,
            status: state,
            output: sliceUtf16SuffixWellFormed(output, WORKTREE_OUTPUT_TAIL),
          },
        ];
      },
    );
    const script = {
      phase: raw.phase,
      status: raw.status,
      steps,
    };
    return {
      itemId,
      rev: 0,
      type,
      ...script,
    } as ItemSummary;
  }

  if (type === 'text' || type === 'thought') {
    const text = typeof raw.text === 'string' ? raw.text : '';
    return {
      itemId,
      rev: 0,
      type,
      text,
      ...(raw.references?.length ? { references: raw.references } : {}),
    } as ItemSummary;
  }

  if (type === 'proposed_plan') {
    const plan = {
      turnId: typeof raw.turnId === 'string' ? raw.turnId : '',
      markdown: typeof raw.markdown === 'string' ? raw.markdown : '',
      status:
        raw.status === 'delta' || raw.status === 'completed'
          ? raw.status
          : 'cleared',
      isLatest: raw.isLatest === true,
    };
    return {
      itemId,
      rev: 0,
      type,
      ...plan,
    } as ItemSummary;
  }

  if (type === 'image' || type === 'image_group') {
    const sources = type === 'image' ? [raw] : raw.images;
    const images = (Array.isArray(sources) ? sources : [])
      .filter(
        (image: any) =>
          (typeof image?.imageId === 'string' && image.imageId.length > 0) ||
          (typeof image?.localImageId === 'string' &&
            image.localImageId.length > 0),
      )
      .map((raw: any) => {
        const localImageId =
          typeof raw.localImageId === 'string' && raw.localImageId.length > 0
            ? raw.localImageId
            : undefined;
        const id =
          typeof raw.imageId === 'string' && raw.imageId.length > 0
            ? raw.imageId
            : (localImageId ?? '');
        return {
          id,
          fileName: String(raw.fileName ?? '图片'),
          storageSessionId:
            typeof raw.storageSessionId === 'string'
              ? raw.storageSessionId
              : undefined,
          width:
            typeof raw.width === 'number' && raw.width > 0
              ? raw.width
              : undefined,
          height:
            typeof raw.height === 'number' && raw.height > 0
              ? raw.height
              : undefined,
          ...(typeof raw.transport === 'string'
            ? { transport: raw.transport }
            : {}),
          ...(typeof raw.machineId === 'string' && raw.machineId.length > 0
            ? { machineId: raw.machineId }
            : {}),
          ...(localImageId ? { localImageId } : {}),
          ...(Number.isSafeInteger(raw.sizeBytes) && raw.sizeBytes > 0
            ? { sizeBytes: raw.sizeBytes }
            : {}),
          ...(typeof raw.mimeType === 'string' && raw.mimeType.length <= 255
            ? { mimeType: raw.mimeType }
            : {}),
        };
      });
    const media = type === 'image' ? { image: images[0] } : { images };
    return {
      itemId,
      rev: 0,
      type,
      ...media,
    } as ItemSummary;
  }
  if (type === 'local_attachment') {
    const path = typeof raw.path === 'string' ? raw.path.trim() : '';
    const machineId =
      typeof raw.machineId === 'string' ? raw.machineId.trim() : '';
    if (!path || !machineId) return { itemId, rev: 0, type };
    const fileName =
      typeof raw.fileName === 'string' && raw.fileName.trim()
        ? raw.fileName.trim()
        : '附件';
    const mimeType =
      typeof raw.mimeType === 'string' &&
      raw.mimeType.trim() &&
      raw.mimeType.length <= 255
        ? raw.mimeType.trim()
        : 'application/octet-stream';
    const kind = raw.kind === 'image' ? 'image' : 'file';
    const sizeBytes =
      Number.isSafeInteger(raw.sizeBytes) && raw.sizeBytes >= 0
        ? raw.sizeBytes
        : undefined;
    const file = {
      id: `local:${machineId}:${path}`,
      fileName,
      mimeType,
      transport: 'local_attachment',
      machineId,
      path,
      kind,
      ...(sizeBytes !== undefined ? { sizeBytes } : {}),
    };
    return {
      itemId,
      rev: 0,
      type,
      file,
    } as ItemSummary;
  }
  if (type === 'file') {
    const mimeType = typeof raw.mimeType === 'string' ? raw.mimeType : '';
    const file = {
      id: String(raw.fileId ?? ''),
      fileName: String(raw.fileName ?? '附件'),
      mimeType:
        typeof raw.mimeType === 'string' && raw.mimeType.length <= 255
          ? raw.mimeType
          : undefined,
      transport: typeof raw.transport === 'string' ? raw.transport : undefined,
      sizeBytes: Number.isSafeInteger(raw.sizeBytes)
        ? raw.sizeBytes
        : undefined,
      storageSessionId:
        typeof raw.storageSessionId === 'string'
          ? raw.storageSessionId
          : undefined,
      // A LAN machine gives a kept file back by id, checked against these.
      ...(raw.transport === 'local' &&
      typeof raw.machineId === 'string' &&
      typeof raw.sha256 === 'string'
        ? {
            machineId: raw.machineId,
            sha256: raw.sha256,
            mimeType,
          }
        : {}),
    };
    return {
      itemId,
      rev: 0,
      type,
      file,
    } as ItemSummary;
  }

  if (type === 'tool_call') {
    const diff = countDiff(raw.content);
    const plan = raw.kind === 'switch_mode' ? planExitMarkdown(raw) : undefined;
    const activityKind =
      raw.activityKind === 'context_compaction' ||
      raw.activityKind === 'codex_retry'
        ? (raw.activityKind as 'context_compaction' | 'codex_retry')
        : undefined;
    const questionMeta = parseQuestionMeta(raw.permissionRequest?._meta);
    const isQuestion =
      !!questionMeta ||
      raw.permissionRequest?.kind === 'ask_user_question' ||
      raw.kind === 'ask_user_question';
    // Only the decision itself: question answers (possibly secret) stay in `itemDetail`.
    const outcome = raw.permissionRequest?.outcome;
    const validOptions = Array.isArray(raw.permissionRequest?.options)
      ? raw.permissionRequest.options.filter(
          (option: unknown) =>
            Boolean(option) &&
            typeof option === 'object' &&
            !Array.isArray(option),
        )
      : undefined;
    const permissionDecision: PermissionDecisionKind | undefined =
      !parentItemId && raw.permissionRequest
        ? resolvePermissionDecision(outcome, validOptions)
        : undefined;
    const permissionBlocked =
      permissionDecision === 'pending' ||
      permissionDecision === 'rejected' ||
      permissionDecision === 'withdrawn';
    const permission =
      !parentItemId && raw.permissionRequest
        ? {
            requestId: String(raw.permissionRequest.requestId ?? ''),
            pending: outcome == null,
            options: validOptions,
            kind: isQuestion
              ? ('ask_user_question' as const)
              : ('permission' as const),
            questionMeta,
            ...(outcome?.outcome === 'selected' &&
            typeof outcome.optionId === 'string'
              ? { chosenOptionId: outcome.optionId }
              : {}),
            ...(outcome?.outcome === 'cancelled' ? { withdrawn: true } : {}),
          }
        : undefined;
    const toolName =
      typeof raw.toolName === 'string' && raw.toolName.trim().length > 0
        ? raw.toolName.trim()
        : undefined;
    const recordedAtMs =
      typeof raw.recordedAtMs === 'number' && Number.isFinite(raw.recordedAtMs)
        ? raw.recordedAtMs
        : undefined;
    const isPaSay = !parentItemId && isPaSayToolItem(raw);
    const paSay =
      isPaSay && !permissionBlocked && raw.status !== 'failed'
        ? (extractPaSayFromToolItem(raw, undefined, {
            includeRecordedAt: false,
          }) ?? undefined)
        : undefined;
    const paDelegationCards =
      !parentItemId && !isPaSay && !permissionBlocked
        ? extractPaDelegationCardsFromToolItem(raw)
        : [];
    const summary: ItemSummary = {
      itemId,
      rev: 0,
      type,
      kind: String(raw.kind ?? 'other'),
      title: String(raw.title ?? raw.toolName ?? ''),
      ...(toolName ? { toolName } : {}),
      status: String(raw.status ?? 'pending'),
      path: diff?.path,
      added: diff?.added,
      removed: diff?.removed,
      hasDetail:
        (Array.isArray(raw.content) && raw.content.length > 0) ||
        raw.rawInput != null ||
        raw.rawOutput != null,
      ...(recordedAtMs !== undefined ? { recordedAtMs } : {}),
      ...(isPaSay ? { isPaSay: true } : {}),
      ...(paSay ? { paSay } : {}),
      ...(paDelegationCards.length > 0 ? { paDelegationCards } : {}),
      ...(plan ? { plan } : {}),
      ...(activityKind ? { activityKind } : {}),
      permission,
    } as ItemSummary;
    const physicalContainerId = isMap(backingContainer)
      ? String(backingContainer.id)
      : undefined;
    const itemDetailKey = physicalContainerId ?? identity;
    const detailFingerprint = usePayloadDetailDigest
      ? (precomputedDetailDigest ??
        hashDetailPayload(raw.content, raw.rawInput, raw.rawOutput, raw._meta))
      : JSON.stringify({
          containerId: physicalContainerId ?? identity,
          content: lightContent(raw.content),
          detailVersion:
            (detailEntryKey
              ? (projection.detailVersions.get(detailEntryKey) ?? 0)
              : 0) +
            (projection.itemDetailVersions.get(itemDetailKey) ?? 0) +
            (parentDetailKey
              ? (projection.itemDetailVersions.get(parentDetailKey) ?? 0)
              : 0),
        });
    internalItemMeta.set(summary, {
      rawToolCallId,
      permissionDecision,
      detailFingerprint,
    });
    return summary;
  }

  if (type === 'plan') {
    const entries = (Array.isArray(raw.entries) ? raw.entries : []).map(
      (e: any) => ({
        content: String(e?.content ?? ''),
        status: String(e?.status ?? 'pending'),
        priority: e?.priority == null ? undefined : String(e.priority),
      }),
    );
    return {
      itemId,
      rev: 0,
      type,
      entries,
    } as ItemSummary;
  }

  if (type === 'goal') {
    const objective =
      typeof raw.objective === 'string' ? raw.objective : undefined;
    const status = typeof raw.status === 'string' ? raw.status : undefined;
    return {
      itemId,
      rev: 0,
      type,
      ...(objective !== undefined ? { objective, title: objective } : {}),
      ...(status !== undefined ? { status } : {}),
    } as ItemSummary;
  }

  if (type === 'subagent_task') {
    const rawBackingRun = isMap(backingContainer)
      ? backingContainer.get('run')
      : undefined;
    const rawBackingItems = readField(rawBackingRun, 'items');
    const backingRunItems = isLoroList(rawBackingItems)
      ? rawBackingItems
      : undefined;
    const fullRun = summarizeRun(
      projection,
      raw.run,
      entryId,
      itemId,
      raw.taskId,
      detailEntryKey,
      identity,
      usePayloadDetailDigest,
      backingRunItems,
    );
    const nonTailItemRevs = fullRun
      ? buildNonTailSubagentRunItemRevs(fullRun.items)
      : undefined;
    const summary: ItemSummary = {
      itemId,
      rev: 0,
      type,
      taskId: String(raw.taskId ?? itemId),
      status: String(raw.status ?? 'pending'),
      actor: raw.actor == null ? undefined : String(raw.actor),
      description:
        raw.description == null ? undefined : String(raw.description),
      lastToolName:
        raw.lastToolName == null ? undefined : String(raw.lastToolName),
      summary: raw.summary == null ? undefined : String(raw.summary),
      error: raw.error == null ? undefined : String(raw.error),
      isBackgrounded:
        raw.isBackgrounded == null ? undefined : Boolean(raw.isBackgrounded),
      skipTranscript:
        raw.skipTranscript == null ? undefined : Boolean(raw.skipTranscript),
      group: taskGroup(raw),
      run: fullRun
        ? {
            ...fullRun,
            items: fullRun.items.slice(-1),
            itemCount: fullRun.items.length,
            ...(nonTailItemRevs ? { itemRevs: nonTailItemRevs } : {}),
          }
        : undefined,
    } as ItemSummary;
    // Every step counts toward the rev, so an open run sheet reads it again.
    if (fullRun) {
      internalItemMeta.set(summary, {
        detailFingerprint: JSON.stringify(fullRun),
      });
    }
    return summary;
  }

  return { itemId, rev: 0, type } as ItemSummary;
}

const finite = (value: unknown) =>
  typeof value === 'number' && Number.isFinite(value) ? value : undefined;

function buildNonTailSubagentRunItemRevs(
  items: readonly ItemSummary[],
): Record<string, number> | undefined {
  if (items.length <= 1) return undefined;
  const revs: Record<string, number> = {};
  for (let i = 0; i < items.length - 1; i += 1) {
    const child = items[i]!;
    revs[child.itemId] = child.rev;
  }
  return revs;
}

function buildEntryRevFingerprint(args: {
  items: readonly ItemSummary[];
  role: string;
  status: string;
  finished: boolean;
  timestamp: string | undefined;
  startedAt: number | undefined;
  endedAt: number | undefined;
  permissionWaitMs: number | undefined;
  userTurnId: string | undefined;
  userId: string | undefined;
  deliveryKind: string | undefined;
  paDelivery: string | undefined;
  paReplyTo: unknown;
  paReactions: unknown;
  paWakeup: unknown;
  fileDiffs: unknown;
  modelInfo: unknown;
  metadata: unknown;
  author: unknown;
}): string {
  return JSON.stringify([
    args.items.map((i) => [i.itemId, i.rev]),
    args.role,
    args.status,
    args.finished,
    args.timestamp ?? null,
    args.startedAt ?? null,
    args.endedAt ?? null,
    args.permissionWaitMs ?? null,
    args.userTurnId ?? null,
    args.userId ?? null,
    args.deliveryKind ?? null,
    args.paDelivery ?? null,
    args.paReplyTo ?? null,
    args.paReactions ?? null,
    args.paWakeup ?? null,
    args.fileDiffs,
    args.modelInfo,
    args.metadata,
    args.author ?? null,
  ]);
}

function summarizeRun(
  projection: Projection,
  run: any,
  entryId: string,
  parentItemId: string,
  fallbackTaskId?: unknown,
  detailEntryKey?: string,
  parentDetailKey?: string,
  usePayloadDetailDigest = false,
  backingRunItems?: LoroList,
): SubagentRunSummary | undefined {
  if (!run || typeof run !== 'object' || !Array.isArray(run.items)) return;
  const snapshot = run.snapshot ?? {};
  const progress = run.progress ?? {};
  const items: unknown[] = Array.isArray(run.items) ? run.items : [];
  const seenChildIds = new Set<string>();
  const runItems: ItemSummary[] = [];
  for (let index = 0; index < items.length; index += 1) {
    const item: any = items[index];
    if (!['text', 'thought', 'tool_call', 'plan'].includes(item?.type))
      continue;
    const childIdentity = `run:${index}`;
    const childRawCallId =
      item?.type === 'tool_call' &&
      typeof item.toolCallId === 'string' &&
      item.toolCallId.length > 0
        ? item.toolCallId
        : undefined;
    const projectedChildId = uniqueItemId(
      seenChildIds,
      childRawCallId ?? childIdentity,
      childIdentity,
      index,
      { allowSubagentEncodedShape: true },
    );
    const backingChild =
      backingRunItems && index < backingRunItems.length
        ? backingRunItems.get(index)
        : undefined;
    const childIsLoroMap =
      !usePayloadDetailDigest &&
      backingRunItems !== undefined &&
      isLoroMap(backingChild);
    const childDigest =
      !childIsLoroMap &&
      backingChild !== undefined &&
      item?.type === 'tool_call'
        ? hashDetailPayload(
            (backingChild as any)?.content,
            (backingChild as any)?.rawInput,
            (backingChild as any)?.rawOutput,
            (backingChild as any)?._meta,
          )
        : undefined;
    runItems.push(
      summarizeItem(
        projection,
        item,
        entryId,
        childIdentity,
        parentItemId,
        undefined,
        projectedChildId,
        childIsLoroMap ? detailEntryKey : undefined,
        undefined,
        !childIsLoroMap,
        childDigest,
        backingChild,
      ),
    );
  }
  return {
    sessionId: String(run.sessionId ?? fallbackTaskId ?? parentItemId),
    state: String(snapshot.state ?? 'unknown'),
    modelId:
      typeof snapshot.modelId === 'string' ? snapshot.modelId : undefined,
    outputIncomplete: snapshot.outputIncomplete === true || undefined,
    cancel: snapshot.support?.cancel === true || undefined,
    totalTokens: finite(progress.totalTokens),
    toolCallCount: finite(progress.toolCallCount),
    contextUsagePercent: finite(progress.contextUsagePercent),
    items: finalizeEntryItemRevs(projection, entryId, runItems),
  };
}

function resolveSubagentRunKeysFromDoc(
  doc: LoroDoc,
  entryId: string,
  itemId: string,
  item: { get(key: string): unknown },
): {
  detailEntryKey?: string;
  parentDetailKey?: string;
  usePayloadDetailDigest: boolean;
} {
  if (!isContainer(item)) {
    const history = doc.getList(HISTORY);
    if (history.length === 0) {
      return { usePayloadDetailDigest: true };
    }
  }
  const history = doc.getList(HISTORY);
  const seenEntryIds = new Set<string>();
  for (let i = 0; i < history.length; i += 1) {
    const entry = history.get(i);
    const entryIdentity = entryFallbackIdentity(history, i);
    const rawId = isLoroMap(entry)
      ? readScalar(entry.get('id'))
      : (entry as any)?.id;
    const resolvedEntryId = uniqueEntryId(
      seenEntryIds,
      rawId,
      entryIdentity,
      i,
    );
    if (resolvedEntryId !== entryId) continue;
    const rawEntryId = String(rawId ?? entryIdentity);
    const items = isLoroMap(entry) ? entry.get('items') : (entry as any)?.items;
    if (isLoroList(items)) {
      const seenItemIds = new Set<string>();
      for (let j = 0; j < items.length; j += 1) {
        const child = items.get(j);
        const childIsLoroMap = isLoroMap(child);
        const childIdentity = itemFallbackIdentity(
          history,
          i,
          rawEntryId,
          items,
          j,
        );
        const childType = childIsLoroMap
          ? readString(child.get('type'))
          : (child as any)?.type;
        const callId =
          childType === 'tool_call'
            ? childIsLoroMap
              ? readString(child.get('toolCallId'))
              : (child as any)?.toolCallId
            : undefined;
        const resolvedItemId = uniqueItemId(
          seenItemIds,
          typeof callId === 'string' && callId.length > 0
            ? callId
            : childIdentity,
          childIdentity,
          j,
        );
        if (resolvedItemId === itemId) {
          return childIsLoroMap
            ? {
                detailEntryKey: entryIdentity,
                parentDetailKey: String(child.id),
                usePayloadDetailDigest: false,
              }
            : {
                usePayloadDetailDigest: true,
              };
        }
      }
    } else if (Array.isArray(items)) {
      const seenItemIds = new Set<string>();
      for (let j = 0; j < items.length; j += 1) {
        const child = items[j];
        const childIdentity = `idx:${i}:${j}`;
        const callId =
          child?.type === 'tool_call' &&
          typeof child.toolCallId === 'string' &&
          child.toolCallId.length > 0
            ? child.toolCallId
            : childIdentity;
        const resolvedItemId = uniqueItemId(
          seenItemIds,
          callId,
          childIdentity,
          j,
        );
        if (resolvedItemId === itemId) {
          return {
            usePayloadDetailDigest: true,
          };
        }
      }
    }
    return isLoroMap(entry)
      ? { detailEntryKey: entryIdentity, usePayloadDetailDigest: false }
      : { usePayloadDetailDigest: true };
  }
  return { usePayloadDetailDigest: !isContainer(item) };
}

/**
 * Every step of the run a `subagent_task` item holds, for the sheet that shows
 * it. The session envelope carries only the latest step.
 */
export function subagentRun(
  doc: LoroDoc,
  entryId: string,
  itemId: string,
  item: { get(key: string): unknown },
  options?: {
    detailEntryKey?: string;
    parentDetailKey?: string;
    usePayloadDetailDigest?: boolean;
  },
): SubagentRunSummary | undefined {
  const resolved =
    options ?? resolveSubagentRunKeysFromDoc(doc, entryId, itemId, item);
  const usePayloadDetailDigest = resolved.usePayloadDetailDigest === true;
  const rawRun = item.get('run');
  const rawBackingItems = readField(rawRun, 'items');
  const backingRunItems = isLoroList(rawBackingItems)
    ? rawBackingItems
    : undefined;
  return summarizeRun(
    projectionFor(doc),
    usePayloadDetailDigest || !backingRunItems
      ? plain(rawRun)
      : lightRun(rawRun),
    entryId,
    itemId,
    readScalar(item.get('taskId')),
    resolved.detailEntryKey,
    resolved.parentDetailKey,
    usePayloadDetailDigest,
    backingRunItems,
  );
}

type ToolCallItemSummary = Extract<
  ItemSummary,
  { type: 'tool_call'; kind: string }
>;

function isToolCallItemSummary(item: ItemSummary): item is ToolCallItemSummary {
  return item.type === 'tool_call' && 'kind' in item;
}

function isPaInlineSurfaceToolItem(item: ToolCallItemSummary): boolean {
  if (item.permission?.pending === true) return true;
  if (item.isPaSay === true) return false;
  if (item.kind === 'switch_mode') return true;
  if (item.permission?.kind === 'ask_user_question') return true;
  if (item.paDelegationCards && item.paDelegationCards.length > 0) return true;
  return false;
}

function mergePaDelegationCard(
  prev: PaDelegationCardSummary,
  next: PaDelegationCardSummary,
): PaDelegationCardSummary {
  const rank = (status: PaDelegationCardSummary['status']): number =>
    status === 'succeeded' ? 3 : status === 'failed' ? 2 : 1;
  const prevExplicit = hasExplicitDelegationCardStatus(prev);
  const nextExplicit = hasExplicitDelegationCardStatus(next);
  const preferNext =
    nextExplicit !== prevExplicit
      ? nextExplicit
      : rank(next.status) >= rank(prev.status);
  const primary = preferNext ? next : prev;
  const secondary = preferNext ? prev : next;
  const operationId = primary.operationId ?? secondary.operationId;
  const title = primary.title ?? secondary.title;
  const detail = primary.detail ?? secondary.detail;
  const merged: PaDelegationCardSummary = {
    kind: primary.kind,
    sessionId: primary.sessionId,
    ...(operationId ? { operationId } : {}),
    ...(title ? { title } : {}),
    status: primary.status,
    ...(detail ? { detail } : {}),
  };
  if (prevExplicit || nextExplicit) {
    markExplicitDelegationCardStatus(merged);
  }
  return merged;
}

function reconcileAssistantPaSayItems(
  items: ItemSummary[],
  entryTiming?: EntryTiming,
): ItemSummary[] {
  const hasPaSay = items.some(
    (item) => isToolCallItemSummary(item) && item.isPaSay === true,
  );
  const blockedRawIds = new Set<string>();
  const delegationGroupCounts = new Map<string, number>();
  const rawIdHasCompletedDelegation = new Set<string>();
  const rawIdHasFailedCopy = new Set<string>();

  for (const item of items) {
    if (!isToolCallItemSummary(item)) continue;
    const meta = internalItemMeta.get(item);
    const rawId = meta?.rawToolCallId ?? item.itemId;
    const decision = meta?.permissionDecision;
    if (
      item.permission?.pending === true ||
      decision === 'pending' ||
      decision === 'rejected' ||
      decision === 'withdrawn'
    ) {
      blockedRawIds.add(rawId);
    }
    if (item.paDelegationCards?.length) {
      delegationGroupCounts.set(
        rawId,
        (delegationGroupCounts.get(rawId) ?? 0) + 1,
      );
      if (item.status === 'completed') {
        rawIdHasCompletedDelegation.add(rawId);
      }
    }
    if (item.status === 'failed') {
      rawIdHasFailedCopy.add(rawId);
    }
  }

  let hasDuplicateDelegationGroup = false;
  for (const count of delegationGroupCounts.values()) {
    if (count > 1) {
      hasDuplicateDelegationGroup = true;
      break;
    }
  }
  const hasFailedDelegationGroup = [...rawIdHasFailedCopy].some(
    (rawId) =>
      !rawIdHasCompletedDelegation.has(rawId) &&
      (delegationGroupCounts.get(rawId) ?? 0) > 0,
  );

  if (
    !hasPaSay &&
    blockedRawIds.size === 0 &&
    !hasDuplicateDelegationGroup &&
    !hasFailedDelegationGroup
  ) {
    return items;
  }

  let workingItems = items;
  if (
    blockedRawIds.size > 0 ||
    hasDuplicateDelegationGroup ||
    hasFailedDelegationGroup
  ) {
    // Merge / suppress `paDelegationCards` per raw tool group:
    // - Blocked (`pending` / `rejected` / `withdrawn`) groups emit 0 cards.
    // - Allowed multi-copy groups merge unique `(operationId, sessionId)` cards onto the first copy
    //   using finality priority (`succeeded` > `failed` > `running`) while preserving completed
    //   detail/title, and transition running cards to `failed` if a sibling copy failed without completion.
    const explicitTargetsByRawId = new Map<string, Set<string>>();
    for (const item of workingItems) {
      if (!isToolCallItemSummary(item) || !item.paDelegationCards?.length) {
        continue;
      }
      const rawId = internalItemMeta.get(item)?.rawToolCallId ?? item.itemId;
      if (blockedRawIds.has(rawId)) continue;
      for (const rawCard of item.paDelegationCards) {
        if (!hasExplicitDelegationCardStatus(rawCard)) continue;
        let set = explicitTargetsByRawId.get(rawId);
        if (!set) {
          set = new Set<string>();
          explicitTargetsByRawId.set(rawId, set);
        }
        set.add(`${rawCard.operationId ?? ''}\0${rawCard.sessionId}`);
      }
    }

    const mergedCardsByRawId = new Map<string, PaDelegationCardSummary[]>();
    const ownerIdxByRawId = new Map<string, number>();
    for (let idx = 0; idx < workingItems.length; idx += 1) {
      const item = workingItems[idx]!;
      if (!isToolCallItemSummary(item) || !item.paDelegationCards?.length) {
        continue;
      }
      const rawId = internalItemMeta.get(item)?.rawToolCallId ?? item.itemId;
      if (blockedRawIds.has(rawId)) {
        continue;
      }
      if (!ownerIdxByRawId.has(rawId)) {
        ownerIdxByRawId.set(rawId, idx);
      }
      const existing = mergedCardsByRawId.get(rawId) ?? [];
      const byKey = new Map<string, number>();
      for (let cIdx = 0; cIdx < existing.length; cIdx += 1) {
        const c = existing[cIdx]!;
        byKey.set(`${c.operationId ?? ''}\0${c.sessionId}`, cIdx);
      }
      const nextCards = [...existing];
      const promoteInferredRunningToFailed =
        item.status !== 'failed' &&
        rawIdHasFailedCopy.has(rawId) &&
        !rawIdHasCompletedDelegation.has(rawId);
      const explicitTargetSet = explicitTargetsByRawId.get(rawId);
      for (const rawCard of item.paDelegationCards) {
        const key = `${rawCard.operationId ?? ''}\0${rawCard.sessionId}`;
        const card =
          promoteInferredRunningToFailed &&
          rawCard.status === 'running' &&
          !hasExplicitDelegationCardStatus(rawCard) &&
          !explicitTargetSet?.has(key)
            ? { ...rawCard, status: 'failed' as const }
            : rawCard;
        const prevPos = byKey.get(key);
        if (prevPos === undefined) {
          byKey.set(key, nextCards.length);
          nextCards.push(card);
        } else {
          nextCards[prevPos] = mergePaDelegationCard(nextCards[prevPos]!, card);
        }
      }
      mergedCardsByRawId.set(rawId, nextCards);
    }

    let modifiedDelegations = false;
    const next = workingItems.map((item, idx) => {
      if (!isToolCallItemSummary(item) || !item.paDelegationCards?.length) {
        return item;
      }
      const rawId = internalItemMeta.get(item)?.rawToolCallId ?? item.itemId;
      const ownerIdx = ownerIdxByRawId.get(rawId);
      if (ownerIdx !== idx) {
        modifiedDelegations = true;
        const { paDelegationCards: _prevCards, ...rest } = item;
        return copyInternalItemMeta(item, rest);
      }
      const merged = mergedCardsByRawId.get(rawId)!;
      if (
        merged.length === item.paDelegationCards.length &&
        merged.every((c, cIdx) => c === item.paDelegationCards![cIdx])
      ) {
        return item;
      }
      modifiedDelegations = true;
      return copyInternalItemMeta(item, {
        ...item,
        paDelegationCards: merged,
      });
    });
    if (modifiedDelegations) workingItems = next;
  }

  if (!hasPaSay) {
    return workingItems;
  }

  const reconciled = reconcilePaSayToolItems(
    workingItems.map((item) => {
      if (!isToolCallItemSummary(item)) {
        return { itemId: item.itemId, status: 'completed' };
      }
      const rawToolCallId =
        internalItemMeta.get(item)?.rawToolCallId ?? item.itemId;
      return {
        itemId: item.itemId,
        rawToolCallId,
        status: item.status,
        isPaSay: item.isPaSay,
        paSay: item.paSay,
        recordedAtMs: item.recordedAtMs,
        permissionPending: item.permission?.pending === true,
        permissionBlocked: blockedRawIds.has(rawToolCallId),
      };
    }),
  );

  if (reconciled) {
    const { overrides, orderRanks } = reconciled;
    if (overrides.size > 0) {
      workingItems = workingItems.map((item, idx) => {
        if (!overrides.has(idx) || !isToolCallItemSummary(item)) return item;
        const nextSay = overrides.get(idx);
        const { paSay: _prevPaSay, ...rest } = item;
        return copyInternalItemMeta(item, {
          ...rest,
          ...(nextSay ? { paSay: nextSay } : {}),
        });
      });
    }
    if (orderRanks.size > 0) {
      const indexed = workingItems.map((item, idx) => ({
        item,
        idx,
        rank: orderRanks.get(idx) ?? idx,
      }));
      indexed.sort((a, b) =>
        a.rank !== b.rank ? a.rank - b.rank : a.idx - b.idx,
      );
      workingItems = indexed.map((entry) => entry.item);
    }
  }

  let monotonicMs = entryTiming?.timestampMs ?? 0;
  let timestampsAdjusted = false;
  const monotonicItems = workingItems.map((item) => {
    if (!isToolCallItemSummary(item)) return item;
    if (item.paSay) {
      const candidateMs = item.paSay.timestampMs;
      const atMs =
        typeof candidateMs === 'number' && Number.isFinite(candidateMs)
          ? Math.max(candidateMs, monotonicMs)
          : monotonicMs;
      monotonicMs = atMs;
      if (atMs === item.paSay.timestampMs) return item;
      timestampsAdjusted = true;
      return copyInternalItemMeta(item, {
        ...item,
        paSay: { ...item.paSay, timestampMs: atMs },
      });
    }
    if (
      isPaInlineSurfaceToolItem(item) &&
      typeof item.recordedAtMs === 'number' &&
      Number.isFinite(item.recordedAtMs)
    ) {
      monotonicMs = Math.max(monotonicMs, item.recordedAtMs);
    }
    return item;
  });

  return timestampsAdjusted ? monotonicItems : workingItems;
}

function summarizeEntry(
  projection: Projection,
  history: LoroList | undefined,
  entry: any,
  index: number,
  pendingOutcomes?: ReadonlyMap<string, unknown>,
  resolvedEntryId?: string,
) {
  const container = history?.get(index);
  const entryIsLoroMap = isLoroMap(container);
  const entryIdentity = history
    ? entryFallbackIdentity(history, index)
    : undefined;
  const rawEntryId = String(entry?.id ?? entryIdentity ?? `idx:${index}`);
  const id = resolvedEntryId ?? rawEntryId;
  const items = entryIsLoroMap ? container.get('items') : undefined;
  const rawItems = Array.isArray(entry?.items) ? entry.items : [];
  if (pendingOutcomes?.size && Array.isArray(entry?.items)) {
    const pendingSeenIds = new Set<string>();
    entry = {
      ...entry,
      items: entry.items.map((item: any, i: number) => {
        const identity = itemFallbackIdentity(
          history,
          index,
          rawEntryId,
          items,
          i,
        );
        const rawCallId =
          item?.type === 'tool_call' &&
          typeof item.toolCallId === 'string' &&
          item.toolCallId.length > 0
            ? item.toolCallId
            : undefined;
        const projectedItemId = uniqueItemId(
          pendingSeenIds,
          rawCallId ?? identity,
          identity,
          i,
        );
        const adjusted = applyPendingOverrideToItem(
          item,
          id,
          projectedItemId,
          pendingOutcomes,
        );
        return adjusted.value;
      }),
    };
  }
  const updatedRawItems = Array.isArray(entry?.items) ? entry.items : [];
  const list: any[] =
    entry?.role === 'user' ? userTurnItems(entry) : updatedRawItems;
  const entryTimestamp =
    typeof entry?.timestamp === 'string' ? entry.timestamp : undefined;
  const entryStartedAt = finiteNumberOrUndefined(entry?.startedAt);
  const entryEndedAt = finiteNumberOrUndefined(entry?.endedAt);
  const entryFinished = entry?.finished === true;
  const entryTiming = resolveEntryTiming(
    entryTimestamp,
    entryStartedAt,
    entryFinished,
    entryEndedAt,
  );
  const seenItemIds = new Set<string>();
  const summarizedItems: ItemSummary[] = list.map((item: any, i: number) => {
    const identity = itemFallbackIdentity(history, index, rawEntryId, items, i);
    const backingChild =
      entryIsLoroMap &&
      isLoroList(items) &&
      i < rawItems.length &&
      i < items.length
        ? items.get(i)
        : undefined;
    const backingChildIsLoroMap = isLoroMap(backingChild);
    const rawCallId =
      item?.type === 'tool_call' &&
      typeof item.toolCallId === 'string' &&
      item.toolCallId.length > 0
        ? item.toolCallId
        : undefined;
    const projectedItemId = uniqueItemId(
      seenItemIds,
      rawCallId ?? identity,
      identity,
      i,
    );
    return summarizeItem(
      projection,
      entry.role === 'user' && item?.type === 'text'
        ? { ...item, ...presentMessageText(item.text ?? '', item.spans) }
        : item,
      id,
      identity,
      undefined,
      entryTiming,
      projectedItemId,
      backingChildIsLoroMap ? entryIdentity : undefined,
      undefined,
      !backingChildIsLoroMap,
      undefined,
      backingChild,
    );
  });
  const fileDiffs = (Array.isArray(entry?.fileDiff) ? entry.fileDiff : [])
    .filter((diff: any) => diff && typeof diff.filePath === 'string')
    .map((diff: any) => ({
      path: String(diff.filePath),
      add: Number(diff.add) || 0,
      del: Number(diff.del) || 0,
    }));
  const model = entry?.modelInfo;
  const modelInfo = {
    modelId:
      typeof model?.modelId === 'string' ? model.modelId.trim() : undefined,
    name: typeof model?.name === 'string' ? model.name.trim() : undefined,
    thoughtLevel:
      typeof model?._meta?.lodyThoughtLevel === 'string'
        ? model._meta.lodyThoughtLevel.trim()
        : undefined,
  };
  const metadata = readTurnMetadata(entry);
  const author = readAgentMessageAuthor(entry?.author);
  const deliveryKind =
    entry?.inputConfig?._lodyDeliveryKind === 'continue'
      ? ('continue' as const)
      : undefined;
  const entryRole = String(entry?.role ?? 'assistant');
  const reconciledItems =
    entryRole === 'assistant'
      ? reconcileAssistantPaSayItems(summarizedItems, entryTiming)
      : summarizedItems;
  const finalSummarizedItems = finalizeEntryItemRevs(
    projection,
    id,
    reconciledItems,
  );
  const paDelivery =
    entryRole === 'user'
      ? normalizePaDeliveryState(entry?.paDelivery)
      : undefined;
  const paReplyTo =
    entryRole === 'user'
      ? normalizePaReplyTo(entry?.paReplyTo ?? entry?.inputConfig?.paReplyTo)
      : undefined;
  const paReactions = normalizePaReactions(entry?.paReactions);
  const paWakeup =
    entryRole === 'user'
      ? (classifyPaUserWakeup({
          id,
          role: entryRole,
          inputOrigin: entry?.inputOrigin,
          scheduleRun: entry?.scheduleRun,
          author: entry?.author,
          inputConfig: entry?.inputConfig,
          items: finalSummarizedItems as unknown as Record<string, unknown>[],
        }) ?? undefined)
      : undefined;
  const entryStatus = String(
    entry?.status ?? (entry?.read ? 'seen' : 'pending'),
  );
  const entryPermissionWaitMs = finiteNumberOrUndefined(
    entry?.permissionWaitMs,
  );
  const entryUserTurnId =
    typeof entry?.userTurnId === 'string' && entry.userTurnId.length > 0
      ? entry.userTurnId
      : undefined;
  const entryUserId =
    typeof entry?.userId === 'string' ? entry.userId : undefined;
  const normalizedModelInfo =
    modelInfo.name || modelInfo.modelId ? modelInfo : undefined;
  const value = {
    ...metadata,
    id,
    rev: bump(
      projection,
      entryRevKey(id),
      buildEntryRevFingerprint({
        items: finalSummarizedItems,
        role: entryRole,
        status: entryStatus,
        finished: entryFinished,
        timestamp: entryTimestamp,
        startedAt: entryStartedAt,
        endedAt: entryEndedAt,
        permissionWaitMs: entryPermissionWaitMs,
        userTurnId: entryUserTurnId,
        userId: entryUserId,
        deliveryKind,
        paDelivery,
        paReplyTo,
        paReactions,
        paWakeup,
        fileDiffs,
        modelInfo: normalizedModelInfo,
        metadata,
        author,
      }),
    ),
    role: entryRole,
    status: entryStatus,
    finished: entryFinished,
    timestamp: entryTimestamp,
    startedAt: entryStartedAt,
    endedAt: entryEndedAt,
    permissionWaitMs: entryPermissionWaitMs,
    modelInfo: normalizedModelInfo,
    userTurnId: entryUserTurnId,
    ...(deliveryKind ? { deliveryKind } : {}),
    ...(paDelivery ? { paDelivery } : {}),
    ...(paReplyTo ? { paReplyTo } : {}),
    ...(paReactions ? { paReactions } : {}),
    ...(paWakeup ? { paWakeup } : {}),
    // Who sent a user turn, for its avatar and name.
    userId: entryUserId,
    ...(author ? { author } : {}),
    items: finalSummarizedItems,
    ...(fileDiffs.length ? { fileDiffs } : {}),
  };
  return value;
}

/**
 * The session's turn configurations, newest first, in the order of Lody's
 * `collectSessionConversationSources`: what is queued runs after everything in
 * history, so the next turn and the composer follow the queue's tail.
 */
export function conversationConfigs(history: any[], queue: any[]): any[] {
  return [
    ...queue.map((item) => item?.acpSessionConfig).reverse(),
    ...history
      .filter((entry) => entry?.role === 'user')
      .map((entry) => entry.inputConfig)
      .reverse(),
  ];
}

function hasPendingNoticeForTarget(
  pendingOutcomes: ReadonlyMap<string, unknown>,
  entryId: string,
  projectedItemId: string,
): boolean {
  if (pendingOutcomes.has(pendingNoticeKey(entryId, projectedItemId))) {
    return true;
  }
  if (!entryId.includes('/') && !projectedItemId.includes('/')) {
    return pendingOutcomes.has(`${entryId}/${projectedItemId}/notice`);
  }
  return false;
}

function getPendingPermissionForTarget(
  pendingOutcomes: ReadonlyMap<string, unknown>,
  entryId: string,
  projectedItemId: string,
  requestId: string | undefined,
): { found: boolean; value: unknown } {
  if (typeof requestId !== 'string' || requestId.length === 0) {
    return { found: false, value: undefined };
  }
  const structuredKey = pendingPermissionKey(
    entryId,
    projectedItemId,
    requestId,
  );
  if (pendingOutcomes.has(structuredKey)) {
    return { found: true, value: pendingOutcomes.get(structuredKey) };
  }
  if (
    !entryId.includes('/') &&
    !projectedItemId.includes('/') &&
    !requestId.includes('/')
  ) {
    const legacyKey = `${entryId}/${projectedItemId}/${requestId}`;
    if (pendingOutcomes.has(legacyKey)) {
      return { found: true, value: pendingOutcomes.get(legacyKey) };
    }
  }
  return { found: false, value: undefined };
}

function pendingKeyTargetsEntry(key: string, entryId: string): boolean {
  if (key.startsWith('[')) {
    try {
      const parsed = JSON.parse(key);
      if (
        Array.isArray(parsed) &&
        (parsed[0] === 'perm' || parsed[0] === 'notice') &&
        parsed[1] === entryId
      ) {
        return true;
      }
    } catch {
      return false;
    }
    return false;
  }
  return !entryId.includes('/') && key.startsWith(`${entryId}/`);
}

function entryPendingKey(
  entryId: string,
  pendingOutcomes?: ReadonlyMap<string, unknown>,
): string {
  if (!pendingOutcomes?.size) return '';
  const parts: string[] = [];
  for (const [key, value] of pendingOutcomes) {
    if (!pendingKeyTargetsEntry(key, entryId)) {
      continue;
    }
    parts.push(`${key}=${JSON.stringify(value)}`);
  }
  return parts.join('\u0000');
}

function applyPendingOverrideToItem(
  raw: any,
  entryId: string,
  projectedItemId: string,
  pendingOutcomes?: ReadonlyMap<string, unknown>,
): { value: any; overridden: boolean } {
  if (!pendingOutcomes?.size) return { value: raw, overridden: false };
  if (raw?.type === 'system_notice') {
    if (hasPendingNoticeForTarget(pendingOutcomes, entryId, projectedItemId)) {
      const { outcome: _outcome, ...meta } = raw.meta ?? {};
      return { value: { ...raw, meta }, overridden: true };
    }
    return { value: raw, overridden: false };
  }
  const request = raw?.permissionRequest;
  const match = getPendingPermissionForTarget(
    pendingOutcomes,
    entryId,
    projectedItemId,
    request?.requestId,
  );
  if (match.found && samePermissionOutcome(request?.outcome, match.value)) {
    return {
      value: { ...raw, permissionRequest: { ...request, outcome: null } },
      overridden: true,
    };
  }
  return { value: raw, overridden: false };
}

function itemHasPendingOverride(
  item: LoroMap,
  type: string,
  entryId: string,
  projectedItemId: string,
  pendingOutcomes?: ReadonlyMap<string, unknown>,
): boolean {
  if (!pendingOutcomes?.size) return false;
  if (type === 'system_notice') {
    return hasPendingNoticeForTarget(pendingOutcomes, entryId, projectedItemId);
  }
  const request = item.get('permissionRequest');
  if (request == null) return false;
  const requestId = readString(readField(request, 'requestId'));
  return getPendingPermissionForTarget(
    pendingOutcomes,
    entryId,
    projectedItemId,
    requestId,
  ).found;
}

function summarizeLoroSubagentTask(
  projection: Projection,
  index: LoroHistoryIndex,
  item: LoroMap,
  entryId: string,
  role: string,
  identity: string,
  parentItemId?: string,
  projectedLocalId?: string,
  detailEntryKey?: string,
): ItemSummary {
  const localId = projectedLocalId ?? identity;
  const itemId = parentItemId
    ? JSON.stringify([parentItemId, localId])
    : localId;
  const rawTaskId = readScalar(item.get('taskId'));
  const rawStatus = readScalar(item.get('status'));
  const rawActor = readScalar(item.get('actor'));
  const rawDescription = readScalar(item.get('description'));
  const rawLastToolName = readScalar(item.get('lastToolName'));
  const rawSummary = readScalar(item.get('summary'));
  const rawError = readScalar(item.get('error'));
  const rawIsBackgrounded = item.get('isBackgrounded');
  const rawSkipTranscript = item.get('skipTranscript');
  const rawTaskKind = readScalar(item.get('taskKind'));
  const rawSubagentType = readScalar(item.get('subagentType'));
  const rawTaskType = readScalar(item.get('taskType'));
  const run = item.get('run');
  const runItems = readField(run, 'items');
  const runSnapshot = readField(run, 'snapshot');
  const runProgress = readField(run, 'progress');
  const readRunMeta = () => {
    const runSessionId = readScalar(readField(run, 'sessionId'));
    const runSnapshotState = readScalar(readField(runSnapshot, 'state'));
    const runModelId = readScalar(readField(runSnapshot, 'modelId'));
    const runOutputIncomplete = readField(runSnapshot, 'outputIncomplete');
    const runCancel = readField(readField(runSnapshot, 'support'), 'cancel');
    const runTotalTokens = readScalar(readField(runProgress, 'totalTokens'));
    const runToolCallCount = readScalar(
      readField(runProgress, 'toolCallCount'),
    );
    const runContextUsagePercent = readScalar(
      readField(runProgress, 'contextUsagePercent'),
    );
    return {
      sessionId: String(runSessionId ?? rawTaskId ?? itemId),
      state: String(runSnapshotState ?? 'unknown'),
      modelId: typeof runModelId === 'string' ? runModelId : undefined,
      outputIncomplete: runOutputIncomplete === true || undefined,
      cancel: runCancel === true || undefined,
      totalTokens: finite(runTotalTokens),
      toolCallCount: finite(runToolCallCount),
      contextUsagePercent: finite(runContextUsagePercent),
    };
  };

  let projectedRun: SubagentRunSummary | undefined;
  if (isLoroList(runItems)) {
    const childSummaries: ItemSummary[] = [];
    const seenChildIds = new Set<string>();
    for (let childIndex = 0; childIndex < runItems.length; childIndex += 1) {
      const child = runItems.get(childIndex);
      const childType = readString(readField(child, 'type'));
      if (
        !childType ||
        !['text', 'thought', 'tool_call', 'plan'].includes(childType)
      ) {
        continue;
      }
      const childIdentity = `run:${childIndex}`;
      const childRawCallId =
        childType === 'tool_call'
          ? readString(readField(child, 'toolCallId'))
          : undefined;
      const projectedChildId = uniqueItemId(
        seenChildIds,
        childRawCallId && childRawCallId.length > 0
          ? childRawCallId
          : childIdentity,
        childIdentity,
        childIndex,
        { allowSubagentEncodedShape: true },
      );
      childSummaries.push(
        summarizeLoroItem(
          projection,
          index,
          child,
          entryId,
          role,
          childIdentity,
          undefined,
          itemId,
          undefined,
          projectedChildId,
          detailEntryKey,
          isLoroMap(child) ? undefined : String(item.id),
        ),
      );
    }
    projectedRun = {
      ...readRunMeta(),
      items: finalizeEntryItemRevs(projection, entryId, childSummaries),
    };
  } else if (Array.isArray(runItems)) {
    const childSummaries: ItemSummary[] = [];
    const seenChildIds = new Set<string>();
    for (let childIndex = 0; childIndex < runItems.length; childIndex += 1) {
      const child = runItems[childIndex];
      if (!['text', 'thought', 'tool_call', 'plan'].includes(child?.type)) {
        continue;
      }
      const childIdentity = `run:${childIndex}`;
      const childRawCallId =
        child?.type === 'tool_call' &&
        typeof child.toolCallId === 'string' &&
        child.toolCallId.length > 0
          ? child.toolCallId
          : undefined;
      const projectedChildId = uniqueItemId(
        seenChildIds,
        childRawCallId ?? childIdentity,
        childIdentity,
        childIndex,
        { allowSubagentEncodedShape: true },
      );
      childSummaries.push(
        summarizeItem(
          projection,
          child,
          entryId,
          childIdentity,
          itemId,
          undefined,
          projectedChildId,
          undefined,
          undefined,
          true,
        ),
      );
    }
    projectedRun = {
      ...readRunMeta(),
      items: finalizeEntryItemRevs(projection, entryId, childSummaries),
    };
  }

  const nonTailItemRevs = projectedRun
    ? buildNonTailSubagentRunItemRevs(projectedRun.items)
    : undefined;
  const summary: ItemSummary = {
    itemId,
    rev: 0,
    type: 'subagent_task' as const,
    taskId: String(rawTaskId ?? itemId),
    status: String(rawStatus ?? 'pending'),
    actor: rawActor == null ? undefined : String(rawActor),
    description: rawDescription == null ? undefined : String(rawDescription),
    lastToolName: rawLastToolName == null ? undefined : String(rawLastToolName),
    summary: rawSummary == null ? undefined : String(rawSummary),
    error: rawError == null ? undefined : String(rawError),
    isBackgrounded:
      rawIsBackgrounded == null ? undefined : Boolean(rawIsBackgrounded),
    skipTranscript:
      rawSkipTranscript == null ? undefined : Boolean(rawSkipTranscript),
    group: taskGroup({
      taskKind: rawTaskKind,
      subagentType: rawSubagentType,
      run,
      taskType: rawTaskType,
      actor: rawActor,
    }),
    run: projectedRun
      ? {
          ...projectedRun,
          items: projectedRun.items.slice(-1),
          itemCount: projectedRun.items.length,
          ...(nonTailItemRevs ? { itemRevs: nonTailItemRevs } : {}),
        }
      : undefined,
  } as ItemSummary;
  if (projectedRun) {
    internalItemMeta.set(summary, {
      detailFingerprint: JSON.stringify(projectedRun),
    });
  }
  return summary;
}

function summarizeLoroItem(
  projection: Projection,
  index: LoroHistoryIndex,
  rawItem: unknown,
  entryId: string,
  role: string,
  identity: string,
  pendingOutcomes?: ReadonlyMap<string, unknown>,
  parentItemId?: string,
  entryTiming?: EntryTiming,
  projectedLocalId?: string,
  detailEntryKey?: string,
  parentDetailKey?: string,
): ItemSummary {
  if (isLoroMap(rawItem)) {
    const type = readString(rawItem.get('type')) ?? 'unknown';
    const rawToolCallId =
      type === 'tool_call' ? readString(rawItem.get('toolCallId')) : undefined;
    const toolCallId =
      rawToolCallId && rawToolCallId.length > 0 ? rawToolCallId : undefined;
    const rawItemId = toolCallId ?? identity;
    const effectiveItemId = projectedLocalId ?? rawItemId;
    const mayHavePending =
      !parentItemId &&
      itemHasPendingOverride(
        rawItem,
        type,
        entryId,
        effectiveItemId,
        pendingOutcomes,
      );
    const generation = index.generation;
    const version = index.containerVersionOf(rawItem.id);
    const detailVersion =
      (detailEntryKey
        ? (projection.detailVersions.get(detailEntryKey) ?? 0)
        : 0) +
      (projection.itemDetailVersions.get(String(rawItem.id)) ?? 0) +
      (parentDetailKey
        ? (projection.itemDetailVersions.get(parentDetailKey) ?? 0)
        : 0);
    if (!mayHavePending) {
      const cached = projection.loroItems.get(rawItem.id);
      if (
        cached &&
        cached.generation === generation &&
        cached.version === version &&
        cached.detailVersion === detailVersion &&
        cached.entryId === entryId &&
        cached.role === role &&
        cached.identity === identity &&
        cached.projectedItemId === effectiveItemId &&
        cached.parentItemId === parentItemId
      ) {
        return cached.value;
      }
    }

    let value: ItemSummary;
    if (type === 'subagent_task' && !mayHavePending) {
      value = summarizeLoroSubagentTask(
        projection,
        index,
        rawItem,
        entryId,
        role,
        identity,
        parentItemId,
        effectiveItemId,
        detailEntryKey,
      );
    } else {
      const materialized: any = lightItem(rawItem);
      const adjusted = parentItemId
        ? { value: materialized, overridden: false }
        : applyPendingOverrideToItem(
            materialized,
            entryId,
            effectiveItemId,
            pendingOutcomes,
          );
      const input =
        role === 'user' && adjusted.value?.type === 'text'
          ? {
              ...adjusted.value,
              ...presentMessageText(
                adjusted.value.text ?? '',
                adjusted.value.spans,
              ),
            }
          : adjusted.value;
      value = summarizeItem(
        projection,
        input,
        entryId,
        identity,
        parentItemId,
        entryTiming,
        effectiveItemId,
        detailEntryKey,
        parentDetailKey,
        false,
        undefined,
        rawItem,
      );
      if (adjusted.overridden) return value;
    }

    if (!mayHavePending) {
      projection.loroItems.set(rawItem.id, {
        generation,
        version,
        detailVersion,
        entryId,
        role,
        identity,
        projectedItemId: effectiveItemId,
        parentItemId,
        value,
      });
    }
    return value;
  }

  let rawItemId = identity;
  const rawObj =
    rawItem && typeof rawItem === 'object' && !Array.isArray(rawItem)
      ? (rawItem as Record<string, unknown>)
      : undefined;
  const precomputedDetailDigest =
    rawObj?.type === 'tool_call'
      ? hashDetailPayload(
          rawObj.content,
          rawObj.rawInput,
          rawObj.rawOutput,
          rawObj._meta,
        )
      : undefined;
  const plainItem = (
    rawObj?.type === 'subagent_task' ? rawObj : lightItem(rawItem)
  ) as any;
  if (
    plainItem?.type === 'tool_call' &&
    typeof plainItem.toolCallId === 'string' &&
    plainItem.toolCallId.length > 0
  ) {
    rawItemId = plainItem.toolCallId;
  }
  const effectiveItemId = projectedLocalId ?? rawItemId;
  const adjusted = parentItemId
    ? { value: plainItem, overridden: false }
    : applyPendingOverrideToItem(
        plainItem,
        entryId,
        effectiveItemId,
        pendingOutcomes,
      );
  const input =
    role === 'user' && adjusted.value?.type === 'text'
      ? {
          ...adjusted.value,
          ...presentMessageText(
            adjusted.value.text ?? '',
            adjusted.value.spans,
          ),
        }
      : adjusted.value;
  return summarizeItem(
    projection,
    input,
    entryId,
    identity,
    parentItemId,
    entryTiming,
    effectiveItemId,
    undefined,
    undefined,
    true,
    precomputedDetailDigest,
  );
}

function summarizeLoroEntry(
  projection: Projection,
  index: LoroHistoryIndex,
  history: LoroList,
  entryIndex: number,
  pendingOutcomes?: ReadonlyMap<string, unknown>,
  steerLink?: { targetId: string; mode: string },
  resolvedEntryId?: string,
): EntrySummary & { userTurnId?: string } {
  const container = history.get(entryIndex);
  if (!isLoroMap(container)) {
    const plainEntry =
      steerLink && container && typeof container === 'object'
        ? {
            ...(container as Record<string, unknown>),
            inputConfig: {
              ...((container as any).inputConfig ?? {}),
              _lodyDeliveryKind: 'steer',
              _lodySteerTarget: steerLink.targetId,
              _lodySteerMode: steerLink.mode,
            },
          }
        : container;
    return summarizeEntry(
      projection,
      history,
      plainEntry,
      entryIndex,
      pendingOutcomes,
      resolvedEntryId,
    );
  }

  const entryIdentity = identityAt(history, entryIndex);
  const rawId = readScalar(container.get('id'));
  const rawEntryId = String(rawId ?? entryIdentity);
  const id = resolvedEntryId ?? rawEntryId;
  const generation = index.generation;
  const version = index.containerVersionOf(container.id);
  const entryDetailVersion = projection.detailVersions.get(entryIdentity) ?? 0;
  const steerKey = steerLink
    ? `|s:${steerLink.targetId}:${steerLink.mode}`
    : '';
  const pendingKey = entryPendingKey(id, pendingOutcomes) + steerKey;
  const cached = projection.loroEntries.get(container.id);
  if (
    cached &&
    cached.generation === generation &&
    cached.version === version &&
    cached.entryDetailVersion === entryDetailVersion &&
    cached.pendingKey === pendingKey &&
    cached.value.id === id
  ) {
    return cached.value;
  }

  const rawRole = readScalar(container.get('role'));
  const role = String(rawRole ?? 'assistant');
  const rawStatus = readScalar(container.get('status'));
  const readFlag = container.get('read');
  let status: string;
  if (rawStatus !== undefined && rawStatus !== null) {
    status = String(rawStatus);
  } else if (readFlag) {
    status = 'seen';
  } else {
    status = 'pending';
  }
  const finished = container.get('finished') === true;
  const rawTimestamp = readScalar(container.get('timestamp'));
  const timestamp = typeof rawTimestamp === 'string' ? rawTimestamp : undefined;
  const startedAt = finiteNumberOrUndefined(
    readScalar(container.get('startedAt')),
  );
  const endedAt = finiteNumberOrUndefined(readScalar(container.get('endedAt')));
  const permissionWaitMs = finiteNumberOrUndefined(
    readScalar(container.get('permissionWaitMs')),
  );
  const rawUserTurnId = readString(container.get('userTurnId'));
  const userTurnId =
    rawUserTurnId && rawUserTurnId.length > 0 ? rawUserTurnId : undefined;
  const userId = readString(container.get('userId'));

  const entryTiming = resolveEntryTiming(
    timestamp,
    startedAt,
    finished,
    endedAt,
  );
  const itemsContainer = container.get('items');
  const summarizedItems: ItemSummary[] = [];
  const seenItemIds = new Set<string>();
  if (isLoroList(itemsContainer)) {
    for (let i = 0; i < itemsContainer.length; i += 1) {
      const child = itemsContainer.get(i);
      const identity = itemFallbackIdentity(
        history,
        entryIndex,
        rawEntryId,
        itemsContainer,
        i,
      );
      const childType = isLoroMap(child)
        ? readString(child.get('type'))
        : (child as any)?.type;
      const rawCallId =
        childType === 'tool_call'
          ? isLoroMap(child)
            ? readString(child.get('toolCallId'))
            : typeof (child as any)?.toolCallId === 'string'
              ? (child as any).toolCallId
              : undefined
          : undefined;
      const projectedItemId = uniqueItemId(
        seenItemIds,
        rawCallId && rawCallId.length > 0 ? rawCallId : identity,
        identity,
        i,
      );
      summarizedItems.push(
        summarizeLoroItem(
          projection,
          index,
          child,
          id,
          role,
          identity,
          pendingOutcomes,
          undefined,
          entryTiming,
          projectedItemId,
          entryIdentity,
        ),
      );
    }
  } else if (Array.isArray(itemsContainer)) {
    for (let i = 0; i < itemsContainer.length; i += 1) {
      const child = itemsContainer[i];
      const identity = `idx:${entryIndex}:${i}`;
      const rawCallId =
        child?.type === 'tool_call' &&
        typeof child.toolCallId === 'string' &&
        child.toolCallId.length > 0
          ? child.toolCallId
          : undefined;
      const projectedItemId = uniqueItemId(
        seenItemIds,
        rawCallId ?? identity,
        identity,
        i,
      );
      summarizedItems.push(
        summarizeLoroItem(
          projection,
          index,
          child,
          id,
          role,
          identity,
          pendingOutcomes,
          undefined,
          entryTiming,
          projectedItemId,
          entryIdentity,
        ),
      );
    }
  }

  const rawFileDiff = container.get('fileDiff');
  let rawFileDiffArray: any[] = [];
  if (isLoroList(rawFileDiff)) {
    if (rawFileDiff.length > 0) {
      rawFileDiffArray = rawFileDiff.toJSON() as any[];
    }
  } else if (Array.isArray(rawFileDiff)) {
    rawFileDiffArray = rawFileDiff;
  }
  const fileDiffs = rawFileDiffArray
    .filter((diff: any) => diff && typeof diff.filePath === 'string')
    .map((diff: any) => ({
      path: String(diff.filePath),
      add: Number(diff.add) || 0,
      del: Number(diff.del) || 0,
    }));

  const rawModel = readContainerValue(container.get('modelInfo')) as
    Record<string, any> | undefined;
  const modelInfo = {
    modelId:
      typeof rawModel?.modelId === 'string'
        ? rawModel.modelId.trim()
        : undefined,
    name: typeof rawModel?.name === 'string' ? rawModel.name.trim() : undefined,
    thoughtLevel:
      typeof rawModel?._meta?.lodyThoughtLevel === 'string'
        ? rawModel._meta.lodyThoughtLevel.trim()
        : undefined,
  };

  const tokenUsage = readContainerValue(container.get('tokenUsage'));
  const rawShallowInput = readShallowInputConfig(container);
  const shallowInput = steerLink
    ? {
        ...rawShallowInput,
        _lodyDeliveryKind: 'steer',
        _lodySteerTarget: steerLink.targetId,
        _lodySteerMode: steerLink.mode,
      }
    : rawShallowInput;
  const metadata = readTurnMetadata({
    tokenUsage,
    inputConfig: shallowInput,
  });
  let finalItems =
    role === 'assistant'
      ? reconcileAssistantPaSayItems(summarizedItems, entryTiming)
      : summarizedItems;
  if (role === 'user') {
    const rawBlocks = readField(container.get('inputConfig'), 'inputBlocks');
    const blocks =
      rawBlocks === undefined ? undefined : readContainerValue(rawBlocks);
    if (Array.isArray(blocks) && blocks.length > 0) {
      const existingRawItems = isLoroList(itemsContainer)
        ? (itemsContainer.toJSON() as any[])
        : Array.isArray(itemsContainer)
          ? itemsContainer
          : [];
      const mergedItems = userTurnItems({
        items: existingRawItems,
        inputConfig: { inputBlocks: blocks },
      });
      if (mergedItems.length > existingRawItems.length) {
        const extraSummaries = [...summarizedItems];
        for (let i = existingRawItems.length; i < mergedItems.length; i += 1) {
          const item = mergedItems[i];
          const identity = `idx:${entryIndex}:${i}`;
          const rawCallId =
            item?.type === 'tool_call' &&
            typeof item.toolCallId === 'string' &&
            item.toolCallId.length > 0
              ? item.toolCallId
              : undefined;
          const projectedItemId = uniqueItemId(
            seenItemIds,
            rawCallId ?? identity,
            identity,
            i,
          );
          extraSummaries.push(
            summarizeItem(
              projection,
              item?.type === 'text'
                ? {
                    ...item,
                    ...presentMessageText(item.text ?? '', item.spans),
                  }
                : item,
              id,
              identity,
              undefined,
              undefined,
              projectedItemId,
              entryIdentity,
              undefined,
              false,
            ),
          );
        }
        finalItems = extraSummaries;
      }
    }
  }
  finalItems = finalizeEntryItemRevs(projection, id, finalItems);
  const rawAuthor = container.get('author');
  const authorValue =
    rawAuthor === undefined ? undefined : readContainerValue(rawAuthor);
  const author =
    authorValue === undefined ? undefined : readAgentMessageAuthor(authorValue);
  const deliveryKind =
    shallowInput?._lodyDeliveryKind === 'continue'
      ? ('continue' as const)
      : undefined;
  const paDelivery =
    role === 'user'
      ? normalizePaDeliveryState(readScalar(container.get('paDelivery')))
      : undefined;
  const rawPaReplyTo = container.get('paReplyTo');
  const paReplyTo =
    role === 'user'
      ? normalizePaReplyTo(
          (rawPaReplyTo === undefined
            ? undefined
            : readContainerValue(rawPaReplyTo)) ?? shallowInput?.paReplyTo,
        )
      : undefined;
  const rawPaReactions = container.get('paReactions');
  const paReactions =
    rawPaReactions === undefined
      ? undefined
      : normalizePaReactions(readContainerValue(rawPaReactions));
  const rawScheduleRun = container.get('scheduleRun');
  let wakeupInputConfig: Record<string, unknown> | undefined = shallowInput;
  if (
    role === 'user' &&
    !finalItems.some(
      (item) =>
        item.type === 'text' &&
        'text' in item &&
        typeof item.text === 'string' &&
        item.text.trim().length > 0,
    )
  ) {
    const fallbackPrompt = readString(
      readField(container.get('inputConfig'), 'prompt'),
    );
    if (fallbackPrompt) {
      wakeupInputConfig = { ...shallowInput, prompt: fallbackPrompt };
    }
  }
  const paWakeup =
    role === 'user'
      ? (classifyPaUserWakeup({
          id,
          role,
          inputOrigin: readScalar(container.get('inputOrigin')),
          scheduleRun:
            rawScheduleRun === undefined
              ? undefined
              : readContainerValue(rawScheduleRun),
          author: authorValue,
          inputConfig: wakeupInputConfig,
          items: finalItems as unknown as Record<string, unknown>[],
        }) ?? undefined)
      : undefined;

  const normalizedModelInfo =
    modelInfo.name || modelInfo.modelId ? modelInfo : undefined;
  const value: EntrySummary & { userTurnId?: string } = {
    ...metadata,
    id,
    rev: bump(
      projection,
      entryRevKey(id),
      buildEntryRevFingerprint({
        items: finalItems,
        role,
        status,
        finished,
        timestamp,
        startedAt,
        endedAt,
        permissionWaitMs,
        userTurnId,
        userId,
        deliveryKind,
        paDelivery,
        paReplyTo,
        paReactions,
        paWakeup,
        fileDiffs,
        modelInfo: normalizedModelInfo,
        metadata,
        author,
      }),
    ),
    role,
    status,
    finished,
    timestamp,
    startedAt,
    endedAt,
    permissionWaitMs,
    modelInfo: normalizedModelInfo,
    userTurnId,
    ...(deliveryKind ? { deliveryKind } : {}),
    ...(paDelivery ? { paDelivery } : {}),
    ...(paReplyTo ? { paReplyTo } : {}),
    ...(paReactions ? { paReactions } : {}),
    ...(paWakeup ? { paWakeup } : {}),
    userId,
    ...(author ? { author } : {}),
    items: finalItems,
    ...(fileDiffs.length ? { fileDiffs } : {}),
  };
  projection.loroEntries.set(container.id, {
    generation,
    version,
    entryDetailVersion,
    pendingKey,
    value,
  });
  return value;
}

/**
 * Projects the replica for the chat. Only entries a change reached since the
 * previous call are read again, and without provider payloads.
 */
export function projectSession(
  doc: LoroDoc,
  status: string,
  reason?: string,
  pendingOutcomes?: ReadonlyMap<string, unknown>,
  steerReceipts?: ReadonlyMap<string, SteerReceipt>,
  historyOverride?: readonly unknown[],
  historyMetadata?: readonly Record<string, unknown>[],
  /**
   * First history index sent to the host. Earlier entries still feed usage,
   * billing, execution and the composer; only the transcript is windowed.
   */
  historyStart = 0,
  /**
   * Transient client-side RPC fast-path / steer delivery overlay (web
   * `rpcDeliveredTurnsAtom`). Never mutates durable CRDT `status`.
   */
  rpcDeliveredTurns?: ReadonlySet<string>,
): Envelope {
  return project(
    doc,
    false,
    status,
    reason,
    pendingOutcomes,
    steerReceipts,
    historyOverride,
    historyMetadata,
    historyStart,
    rpcDeliveredTurns,
  );
}

/**
 * Projects every entry again from its complete JSON: the reference that the
 * incremental `projectSession` must equal.
 */
export function projectSessionFull(
  doc: LoroDoc,
  status: string,
  reason?: string,
  pendingOutcomes?: ReadonlyMap<string, unknown>,
  steerReceipts?: ReadonlyMap<string, SteerReceipt>,
  historyOverride?: readonly unknown[],
  historyMetadata?: readonly Record<string, unknown>[],
  historyStart = 0,
  rpcDeliveredTurns?: ReadonlySet<string>,
): Envelope {
  return project(
    doc,
    true,
    status,
    reason,
    pendingOutcomes,
    steerReceipts,
    historyOverride,
    historyMetadata,
    historyStart,
    rpcDeliveredTurns,
  );
}

function project(
  doc: LoroDoc,
  full: boolean,
  status: string,
  reason?: string,
  pendingOutcomes?: ReadonlyMap<string, unknown>,
  steerReceipts?: ReadonlyMap<string, SteerReceipt>,
  historyOverride?: readonly unknown[],
  historyMetadata?: readonly Record<string, unknown>[],
  historyStart = 0,
  rpcDeliveredTurns?: ReadonlySet<string>,
): Envelope {
  const projection = projectionFor(doc);
  const history = historyOverride
    ? undefined
    : (doc.getList(HISTORY) as LoroList);
  const links = doc.getMap('lodySteerLinks').toJSON() as Record<string, any>;
  const configFor = (id: string | undefined, input: any) => {
    const link = typeof id === 'string' ? links[id] : undefined;
    if (
      !link ||
      typeof link.targetId !== 'string' ||
      !['interrupt', 'native'].includes(link.mode)
    )
      return input;
    return {
      ...input,
      _lodyDeliveryKind: 'steer',
      _lodySteerTarget: link.targetId,
      _lodySteerMode: link.mode,
    };
  };

  let rawForMetadata: any[];
  let summarized: (EntrySummary & { userTurnId?: string })[];
  let landedUserIds: Set<string>;
  let usage: SessionUsage;
  let billableHistoryCount: number | undefined;
  let hasSegmentBlocker: ((entry: any) => boolean) | undefined;

  if (historyOverride || full) {
    const source = (historyOverride ?? (history!.toJSON() as any[])) as any[];
    rawForMetadata = source.map((entry) => ({
      ...entry,
      inputConfig: configFor(entry?.id, entry?.inputConfig),
    }));
    const seenEntryIds = new Set<string>();
    const resolvedEntryIds = rawForMetadata.map((entry, position) =>
      uniqueEntryId(
        seenEntryIds,
        entry?.id,
        history && !historyOverride
          ? entryFallbackIdentity(history, position)
          : `idx:${position}`,
        position,
      ),
    );
    const start = Math.min(Math.max(0, historyStart), rawForMetadata.length);
    summarized = rawForMetadata
      .slice(start)
      .map((entry, offset) =>
        summarizeEntry(
          projection,
          historyOverride ? undefined : history,
          entry,
          start + offset,
          pendingOutcomes,
          resolvedEntryIds[start + offset],
        ),
      );
    landedUserIds = new Set(
      summarized.filter((e) => e.role === 'user').map((e) => e.id),
    );
    for (const entry of rawForMetadata) {
      if (entry?.role === 'user' && typeof entry.id === 'string') {
        landedUserIds.add(entry.id);
      }
    }
    usage = projectSessionUsage(rawForMetadata);
  } else {
    const index = getHistoryIndex(doc);
    const metaRows = index.getRows();
    rawForMetadata = metaRows.map((row) => {
      const linked = configFor(row.id, row.inputConfig);
      if (linked === row.inputConfig) return row;
      return { ...row, inputConfig: linked };
    });
    const seenEntryIds = new Set<string>();
    const resolvedEntryIds: string[] = [];
    for (let position = 0; position < history!.length; position += 1) {
      const container = history!.get(position);
      const rawId = isLoroMap(container)
        ? readScalar(container.get('id'))
        : (container as any)?.id;
      resolvedEntryIds.push(
        uniqueEntryId(
          seenEntryIds,
          rawId,
          entryFallbackIdentity(history!, position),
          position,
        ),
      );
    }
    const start = Math.min(Math.max(0, historyStart), metaRows.length);
    summarized = [];
    for (let position = start; position < history!.length; position += 1) {
      const rowId = metaRows[position]?.id;
      const rawLink = typeof rowId === 'string' ? links[rowId] : undefined;
      const steerLink =
        rawLink &&
        typeof rawLink.targetId === 'string' &&
        ['interrupt', 'native'].includes(rawLink.mode)
          ? { targetId: rawLink.targetId, mode: rawLink.mode }
          : undefined;
      summarized.push(
        summarizeLoroEntry(
          projection,
          index,
          history!,
          position,
          pendingOutcomes,
          steerLink,
          resolvedEntryIds[position],
        ),
      );
    }
    landedUserIds = new Set(index.landedUserIds);
    for (const entry of summarized) {
      if (entry.role === 'user') landedUserIds.add(entry.id);
    }
    usage = index.readSessionUsage();
    billableHistoryCount = index.userTurnCount;
    hasSegmentBlocker = (entry: any) =>
      typeof entry?.index === 'number' &&
      hasEntryExecutionBlocker(history!, entry.index);
  }

  let activeTurnId: string | undefined;
  for (let index = rawForMetadata.length - 1; index >= 0; index -= 1) {
    const entry = rawForMetadata[index];
    if (!entry || entry.role !== 'assistant') continue;
    if (
      entry.finished !== true &&
      typeof entry.endedAt !== 'number' &&
      typeof entry.id === 'string' &&
      entry.id
    ) {
      activeTurnId = entry.id;
    }
    break;
  }

  const visibleRaw = rawForMetadata.filter(
    (entry) => !isHiddenInternalAssistantEntry(entry),
  );
  const visibleSummarized = summarized.filter(
    (entry) => !isHiddenInternalAssistantEntry(entry),
  );

  // A daemon history-sync timeout can place a concurrent reply before its input.
  // Use its explicit causal link; never sort streamed turns by arrival time.
  const userIds = new Set(
    visibleSummarized.filter((e) => e.role === 'user').map((e) => e.id),
  );
  const replies = new Map<string, typeof visibleSummarized>();
  for (const entry of visibleSummarized)
    if (entry.role === 'assistant' && userIds.has(entry.userTurnId!)) {
      const group = replies.get(entry.userTurnId!) ?? [];
      group.push(entry);
      replies.set(entry.userTurnId!, group);
    }
  const ordered = visibleSummarized.flatMap((entry) =>
    entry.role === 'assistant' && userIds.has(entry.userTurnId!)
      ? []
      : [
          entry,
          ...(entry.role === 'user' ? (replies.get(entry.id) ?? []) : []),
        ],
  );
  const explicitRepliedUserIds = new Set<string>(replies.keys());
  for (const entry of visibleRaw) {
    if (
      entry?.role === 'assistant' &&
      typeof entry.userTurnId === 'string' &&
      entry.userTurnId
    ) {
      explicitRepliedUserIds.add(entry.userTurnId);
    }
  }
  const repliedUserIds = new Set<string>(explicitRepliedUserIds);
  let precedingUserId: string | undefined;
  for (const entry of ordered) {
    if (entry.role === 'user') {
      precedingUserId = entry.id;
    } else if (entry.role === 'assistant') {
      const target = entry.userTurnId || precedingUserId;
      if (target) repliedUserIds.add(target);
    }
  }

  const mqList = doc.getMovableList('mq');
  const rawMq = mqList.toJSON() as any[];
  const queued = rawMq.map((item, index) => {
    const container = mqList.get(index) as { id?: unknown } | undefined;
    let cid = `idx:${index}`;
    if (
      container &&
      typeof container === 'object' &&
      typeof container.id === 'string' &&
      container.id
    ) {
      cid = container.id;
    } else if (typeof item?.userTurnId === 'string' && item.userTurnId) {
      cid = item.userTurnId;
    }
    return {
      ...item,
      $cid: cid,
      acpSessionConfig: configFor(item?.userTurnId, item?.acpSessionConfig),
    };
  });
  const composerState = resolveSessionComposerState({
    history: rawForMetadata,
    historyMetadata,
    messageQueue: queued,
    acpRuntimeConfig: doc.getMap('acpRuntimeConfig').toJSON(),
  });
  const activeQueued = queued.filter((item) => {
    const turnId =
      typeof item.userTurnId === 'string' && item.userTurnId.trim()
        ? item.userTurnId.trim()
        : undefined;
    return !turnId || !landedUserIds.has(turnId);
  });
  const queuedMessages: QueuedMessageSummary[] = activeQueued.map((item) =>
    summarizeQueuedItem(item),
  );
  const execution = executionProjection(
    [
      ...visibleRaw,
      ...activeQueued
        .filter((item) => typeof item.userTurnId === 'string')
        .map((item) => ({
          id: item.userTurnId,
          role: 'user',
          status:
            item.acpSessionConfig?._lodySteerMode === 'interrupt'
              ? 'pending_apply'
              : 'queued',
          inputConfig: item.acpSessionConfig,
        })),
    ],
    status === 'live',
    steerReceipts,
    hasSegmentBlocker,
  );
  const emittedEntryIds = new Set(ordered.map((entry) => entry.id));
  const queuedEntries = activeQueued.flatMap((item) => {
    const queuedId =
      typeof item.userTurnId === 'string' ? item.userTurnId.trim() : '';
    if (!queuedId || emittedEntryIds.has(queuedId)) return [];
    emittedEntryIds.add(queuedId);
    const blocks = item.acpSessionConfig?.inputBlocks ?? [
      { type: 'text', text: item.task },
    ];
    const seenQueueItemIds = new Set<string>();
    const queuedItems = finalizeEntryItemRevs(
      projection,
      queuedId,
      blocks.map((block: any, index: number) => {
        const identity = `queue:${index}`;
        const rawCallId =
          block?.type === 'tool_call' &&
          typeof block.toolCallId === 'string' &&
          block.toolCallId.length > 0
            ? block.toolCallId
            : undefined;
        const projectedItemId = uniqueItemId(
          seenQueueItemIds,
          rawCallId ?? identity,
          identity,
          index,
        );
        return summarizeItem(
          projection,
          block?.type === 'text'
            ? {
                ...block,
                ...presentMessageText(block.text ?? '', block.spans),
              }
            : block,
          queuedId,
          identity,
          undefined,
          undefined,
          projectedItemId,
        );
      }),
    );
    const author = readAgentMessageAuthor(item.author);
    return [
      {
        id: queuedId,
        role: 'user',
        status:
          item.acpSessionConfig?._lodySteerMode === 'interrupt'
            ? 'pending_apply'
            : 'queued',
        ...execution.get(queuedId),
        ...(typeof item.userId === 'string' && item.userId
          ? { userId: item.userId }
          : {}),
        ...(author ? { author } : {}),
        ...(item.acpSessionConfig?._lodyDeliveryKind === 'continue'
          ? { deliveryKind: 'continue' as const }
          : {}),
        finished: false,
        rev: bump(projection, queueRevKey(queuedId), JSON.stringify(item)),
        timestamp:
          typeof item.timestamp === 'string' ? item.timestamp : undefined,
        items: queuedItems,
      },
    ];
  });
  revision += 1;
  const session = doc.getMap('session').toJSON();
  return {
    v: 1,
    status,
    reason,
    revision,
    usage,
    billableTurnCount:
      billableHistoryCount !== undefined
        ? billableHistoryCount + queued.length
        : billableTurnCount({ history: rawForMetadata, mq: queued }),
    awaitingUserSince:
      typeof session?.awaitingUserSince === 'number'
        ? session.awaitingUserSince
        : undefined,
    preview: previewSummary(doc),
    ...(activeTurnId ? { activeTurnId } : {}),
    ...(composerState.composer ? { composer: composerState.composer } : {}),
    ...(composerState.composerTurnKey
      ? { composerTurnKey: composerState.composerTurnKey }
      : {}),
    ...(queuedMessages.length ? { queuedMessages } : {}),
    entries: [
      ...ordered.map((entry) => {
        const exec = execution.get(entry.id);
        let delivered = false;
        if (entry.role === 'user') {
          if (entry.status === 'pending') {
            delivered =
              rpcDeliveredTurns?.has(entry.id) === true ||
              repliedUserIds.has(entry.id);
          } else if (entry.status === 'pending_apply') {
            delivered =
              rpcDeliveredTurns?.has(entry.id) === true ||
              exec?.delivery === 'accepted' ||
              explicitRepliedUserIds.has(entry.id);
          }
        }
        if (exec && delivered) return { ...entry, ...exec, delivered: true };
        if (exec) return { ...entry, ...exec };
        if (delivered) return { ...entry, delivered: true };
        return entry;
      }),
      ...queuedEntries,
    ],
  };
}

const QUEUED_SENSITIVE_KEY =
  /(?:api[_-]?key|auth|bearer|credential|password|passwd|secret|token)/i;

function summarizeQueuedRunConfig(
  rawConfig: unknown,
): QueuedRunConfigSummary | undefined {
  if (!rawConfig || typeof rawConfig !== 'object' || Array.isArray(rawConfig))
    return undefined;
  const config = rawConfig as Record<string, unknown>;
  const modelId =
    typeof config.modelId === 'string' && config.modelId.trim()
      ? config.modelId.trim()
      : undefined;
  const modeId =
    typeof config.modeId === 'string' && config.modeId.trim()
      ? config.modeId.trim()
      : undefined;
  const rawOptions =
    config.configOptionValues &&
    typeof config.configOptionValues === 'object' &&
    !Array.isArray(config.configOptionValues)
      ? (config.configOptionValues as Record<string, unknown>)
      : {};
  const cleanOptions: Record<string, string | boolean> = {};
  for (const [key, value] of Object.entries(rawOptions)) {
    if (
      key.length > 0 &&
      key.length <= 128 &&
      !QUEUED_SENSITIVE_KEY.test(key) &&
      (typeof value === 'boolean' ||
        (typeof value === 'string' && value.length > 0 && value.length <= 512))
    ) {
      cleanOptions[key] = value;
    }
  }
  const effort = [
    cleanOptions.reasoning_effort,
    cleanOptions.effort,
    cleanOptions.thought_level,
  ].find(
    (value): value is string => typeof value === 'string' && value.length > 0,
  );
  const configOptionValues = Object.fromEntries(
    Object.entries(cleanOptions).filter(
      ([key]) =>
        key !== 'effort' &&
        key !== 'reasoning_effort' &&
        key !== 'thought_level',
    ),
  );
  let agentRoleId: string | null | undefined;
  if (typeof config.agentRoleId === 'string' && config.agentRoleId.trim()) {
    agentRoleId = config.agentRoleId.trim();
  } else if (config.agentRoleId === null) {
    agentRoleId = null;
  }
  const snapshot =
    config.agentRoleSnapshot &&
    typeof config.agentRoleSnapshot === 'object' &&
    !Array.isArray(config.agentRoleSnapshot)
      ? (config.agentRoleSnapshot as Record<string, unknown>)
      : undefined;
  const agentRoleName =
    typeof snapshot?.name === 'string' && snapshot.name.trim()
      ? snapshot.name.trim()
      : undefined;
  const resolvedModelId =
    modelId ??
    (typeof cleanOptions.model === 'string' && cleanOptions.model.trim()
      ? cleanOptions.model.trim()
      : undefined);
  if (
    !resolvedModelId &&
    !modeId &&
    !effort &&
    Object.keys(configOptionValues).length === 0 &&
    agentRoleId === undefined
  ) {
    return undefined;
  }
  return {
    ...(resolvedModelId ? { modelId: resolvedModelId } : {}),
    ...(modeId ? { modeId } : {}),
    ...(effort ? { effort } : {}),
    ...(Object.keys(configOptionValues).length ? { configOptionValues } : {}),
    ...(agentRoleId !== undefined ? { agentRoleId } : {}),
    ...(agentRoleName ? { agentRoleName } : {}),
  };
}

function summarizeQueuedItem(item: Record<string, any>): QueuedMessageSummary {
  const cid = String(item.$cid);
  const id =
    typeof item.userTurnId === 'string' && item.userTurnId.trim()
      ? item.userTurnId.trim()
      : cid;
  const config =
    item.acpSessionConfig && typeof item.acpSessionConfig === 'object'
      ? (item.acpSessionConfig as Record<string, any>)
      : undefined;
  const rawBlocks: any[] = Array.isArray(config?.inputBlocks)
    ? config.inputBlocks
    : [];
  const textBlocks = rawBlocks.filter(
    (block) =>
      block &&
      typeof block === 'object' &&
      block.type === 'text' &&
      typeof block.text === 'string',
  );
  let rawText = '';
  let textSpans: unknown;
  if (textBlocks.length === 1) {
    rawText = textBlocks[0].text;
    textSpans = textBlocks[0].spans;
  } else if (textBlocks.length > 1) {
    rawText = textBlocks
      .map((block) => block.text.trim())
      .filter(Boolean)
      .join('\n\n');
  } else if (typeof config?.prompt === 'string' && config.prompt.trim()) {
    rawText = config.prompt;
  } else if (!config && typeof item.task === 'string') {
    rawText = item.task;
  }
  const split = splitMessageQuotes(rawText, textSpans);
  const presented = presentMessageText(rawText, textSpans);
  const task =
    typeof item.task === 'string' && item.task.trim()
      ? item.task.trim()
      : presented.text.trim();
  const nonText = rawBlocks.filter(
    (block) => block && typeof block === 'object' && block.type !== 'text',
  );
  const attachments: QueuedAttachmentSummary[] = nonText.map(
    (block, index): QueuedAttachmentSummary => {
      const type = block.type;
      const summary: QueuedAttachmentSummary = {
        editId: `kept:${index}`,
        type:
          type === 'image' ||
          type === 'file' ||
          type === 'comment_reference' ||
          type === 'visual_annotation_reference' ||
          type === 'local_attachment'
            ? type
            : 'file',
      };
      if (typeof block.fileName === 'string' && block.fileName)
        summary.fileName = block.fileName;
      if (typeof block.imageId === 'string' && block.imageId)
        summary.imageId = block.imageId;
      if (typeof block.fileId === 'string' && block.fileId)
        summary.fileId = block.fileId;
      if (typeof block.mimeType === 'string' && block.mimeType)
        summary.mimeType = block.mimeType;
      if (typeof block.sizeBytes === 'number')
        summary.sizeBytes = block.sizeBytes;
      if (typeof block.width === 'number') summary.width = block.width;
      if (typeof block.height === 'number') summary.height = block.height;
      if (typeof block.storageSessionId === 'string' && block.storageSessionId)
        summary.storageSessionId = block.storageSessionId;
      if (typeof block.path === 'string' && block.path)
        summary.path = block.path;
      if (typeof block.lineNumber === 'number')
        summary.lineNumber = block.lineNumber;
      return summary;
    },
  );
  const steering = config?._lodySteerMode === 'interrupt';
  const isEditing = item.isEditing === true;
  const runConfig = summarizeQueuedRunConfig(config);
  return {
    cid,
    id,
    task,
    displayText: presented.text || task,
    editText: split.text,
    ...(split.quotes.length
      ? {
          quotes: split.quotes.map((quote) => ({
            id: quote.id,
            text: quote.text,
            ...(quote.comment ? { comment: quote.comment } : {}),
          })),
        }
      : {}),
    attachments,
    ...(typeof item.userId === 'string' && item.userId
      ? { userId: item.userId }
      : {}),
    ...(typeof item.userName === 'string' && item.userName
      ? { userName: item.userName }
      : {}),
    ...(typeof item.timestamp === 'string' && item.timestamp
      ? { timestamp: item.timestamp }
      : {}),
    ...(item.paused === true ? { paused: true } : {}),
    ...(isEditing ? { isEditing: true } : {}),
    ...(typeof item.editingStartedAt === 'number' &&
    Number.isFinite(item.editingStartedAt)
      ? { editingStartedAt: item.editingStartedAt }
      : {}),
    ...(steering ? { steering: true } : {}),
    canSteer: !steering && !isEditing,
    ...(runConfig ? { runConfig } : {}),
  };
}

/**
 * Web `groupOf` (`subagent-task-state.tsx`): a scheduled wakeup is a task; anything with a
 * subagent type or a run is a subagent; else a shell command, MCP task or monitor is a task and
 * an unrecognised type stays with the subagents.
 */
const NON_AGENT_TASK_TYPES = new Set(['local_bash', 'mcp_task', 'monitor_mcp']);
function taskGroup(raw: any): 'subagents' | 'tasks' {
  if (raw?.taskKind === 'scheduled') return 'tasks';
  if (raw?.subagentType || raw?.run) return 'subagents';
  const type = raw?.taskType ?? raw?.actor;
  return typeof type === 'string' && NON_AGENT_TASK_TYPES.has(type)
    ? 'tasks'
    : 'subagents';
}
