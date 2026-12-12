import {
  proposalOf,
  type ProposalPresentation,
} from '../protocol/proposals.ts';
import {
  PA_FOLD_TURN_PREFIX,
  classifyPaUserWakeup,
  extractPaDelegationCardsFromToolItem,
  extractPaSayFromToolItem,
  isPaSayToolCallName,
  isPaSayToolItem,
  matchPaDelegationToolItem,
  normalizePaDeliveryState,
  normalizePaReactions,
  normalizePaReplyTo,
  reconcilePaSayToolItems,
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
          typeof index === 'number' ? history.get(index) : undefined;
        const detailsChanged =
          event.path.some((part) =>
            ['content', 'rawInput', 'rawOutput', '_meta'].includes(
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
        if (!detailsChanged || !isMap(entry)) continue;
        if (
          event.path.length >= 4 &&
          event.path[2] === 'items' &&
          typeof event.path[3] === 'number'
        ) {
          const itemsList = entry.get('items');
          if (
            isList(itemsList) &&
            typeof (itemsList as LoroList).getIdAt === 'function' &&
            event.path[3] >= 0 &&
            event.path[3] < itemsList.length
          ) {
            changedItems.add(identityAt(itemsList as LoroList, event.path[3]));
            continue;
          }
        }
        const id = plain(entry.get('id'));
        if (typeof id === 'string') changedEntries.add(id);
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
  isContainer(value) ? (value as { toJSON(): unknown }).toJSON() : value;
const kindOf = (value: unknown) =>
  isContainer(value) ? value.kind() : undefined;
const isMap = (value: unknown): value is LoroMap => kindOf(value) === 'Map';
const isList = (value: unknown): value is LoroList | LoroMovableList =>
  kindOf(value) === 'List' || kindOf(value) === 'MovableList';
const PAYLOAD_KEYS = new Set(['_meta', 'rawInput', 'rawOutput']);
const PA_SAY_STREAMING_STRING_BUDGET = 16 * 1024 * 1024;
const PA_DELEGATION_FIELD_MAX_CHARS = 1024;
const PA_DELEGATION_MAX_LIST_ITEMS = 64;

type InternalItemMeta = {
  readonly detailFingerprint?: string;
  readonly rawToolCallId?: string;
};
const internalItemMeta = new WeakMap<object, InternalItemMeta>();

function copyInternalItemMeta<T extends object>(source: object, target: T): T {
  const meta = internalItemMeta.get(source);
  if (meta) internalItemMeta.set(target, meta);
  return target;
}

function boundRawPaSayString(value: unknown, maxLen: number): unknown {
  const raw = plain(value);
  if (typeof raw === 'string' && raw.length > maxLen + 1) {
    return raw.slice(0, maxLen + 1);
  }
  return raw;
}

function boundTrimmedPaSayString(value: unknown, maxLen: number): unknown {
  const raw = plain(value);
  if (typeof raw !== 'string') return raw;
  const trimmed = raw.trim();
  if (trimmed.length > maxLen + 1) {
    return trimmed.slice(0, maxLen + 1);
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

function readBoundedPaSayInputAt(inputField: unknown, depth: number): unknown {
  if (inputField == null) return inputField;
  if (depth > 64) return true;
  if (!isContainer(inputField) && typeof inputField === 'string') {
    return inputField.length > PA_SAY_STREAMING_STRING_BUDGET
      ? inputField.slice(0, PA_SAY_STREAMING_STRING_BUDGET)
      : inputField;
  }
  if (
    !isMap(inputField) &&
    (typeof inputField !== 'object' || Array.isArray(inputField))
  ) {
    const raw = plain(inputField);
    if (typeof raw === 'string') {
      return raw.length > PA_SAY_STREAMING_STRING_BUDGET
        ? raw.slice(0, PA_SAY_STREAMING_STRING_BUDGET)
        : raw;
    }
    return true;
  }
  const out: Record<string, unknown> = {};
  const server = plain(readFieldProp(inputField, 'server'));
  const tool = plain(readFieldProp(inputField, 'tool'));
  if (typeof server === 'string') out.server = server.slice(0, 256);
  if (typeof tool === 'string') out.tool = tool.slice(0, 256);
  const argsJson = readFieldProp(inputField, 'argumentsJson');
  if (argsJson !== undefined) {
    out.argumentsJson = readBoundedPaSayInputAt(argsJson, depth + 1);
  }
  const args = readFieldProp(inputField, 'arguments');
  if (args !== undefined) {
    out.arguments = readBoundedPaSayInputAt(args, depth + 1);
  }
  const rawParts = readFieldProp(inputField, 'parts');
  if (isList(rawParts)) {
    const limit = Math.min(rawParts.length, 33);
    const parts: unknown[] = [];
    for (let i = 0; i < limit; i += 1) {
      parts.push(boundRawPaSayString(rawParts.get(i), 64 * 1024));
    }
    out.parts = parts;
  } else if (rawParts !== undefined) {
    const plainParts = plain(rawParts);
    if (Array.isArray(plainParts)) {
      out.parts = plainParts
        .slice(0, 33)
        .map((part) => boundRawPaSayString(part, 64 * 1024));
    }
  }
  const replyTo = readFieldProp(inputField, 'replyTo');
  if (replyTo !== undefined) {
    out.replyTo = boundTrimmedPaSayString(replyTo, 256);
  }
  const react = readFieldProp(inputField, 'react');
  if (react !== undefined) {
    out.react = boundTrimmedPaSayString(react, 32);
  }
  const end = readFieldProp(inputField, 'end');
  if (end !== undefined) {
    out.end = plain(end);
  }
  return Object.keys(out).length > 0 ? out : true;
}

function boundDelegationScalarString(
  value: unknown,
  maxChars = PA_DELEGATION_FIELD_MAX_CHARS,
): string | undefined {
  const raw = plain(value);
  if (typeof raw !== 'string') return undefined;
  const trimmed = raw.trim();
  if (!trimmed) return undefined;
  return trimmed.length > maxChars ? trimmed.slice(0, maxChars) : trimmed;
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
    'status',
    'reply',
    'summary',
    'message',
  ] as const) {
    const str = boundDelegationScalarString(readFieldProp(rowField, key));
    if (str !== undefined) out[key] = str;
  }
  const outputField = readFieldProp(rowField, 'output');
  if (outputField !== undefined) {
    const outStr = boundDelegationScalarString(outputField);
    if (outStr !== undefined) {
      out.output = outStr;
    } else {
      const outText = boundDelegationScalarString(
        readFieldProp(outputField, 'text'),
      );
      if (outText !== undefined) out.output = { text: outText };
    }
  }
  const errorField = readFieldProp(rowField, 'error');
  if (errorField !== undefined) {
    const errStr = boundDelegationScalarString(errorField);
    if (errStr !== undefined) {
      out.error = errStr;
    } else {
      const errMsg = boundDelegationScalarString(
        readFieldProp(errorField, 'message'),
      );
      if (errMsg !== undefined) out.error = { message: errMsg };
    }
  }
  const targetField = readFieldProp(rowField, 'target');
  if (targetField !== undefined) {
    const targetSessionId = boundDelegationScalarString(
      readFieldProp(targetField, 'sessionId'),
    );
    const targetTitle = boundDelegationScalarString(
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
    const sessId = boundDelegationScalarString(
      readFieldProp(sessionField, 'id'),
    );
    const sessTitle = boundDelegationScalarString(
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
    const opId = boundDelegationScalarString(
      readFieldProp(operationField, 'operationId'),
    );
    const id = boundDelegationScalarString(readFieldProp(operationField, 'id'));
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
  if (!isContainer(outputField) && typeof outputField === 'string') {
    const trimmed = outputField.trim();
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
    !isMap(outputField) &&
    (typeof outputField !== 'object' || Array.isArray(outputField))
  ) {
    const raw = plain(outputField);
    if (typeof raw === 'string') return readBoundedPaDelegationOutput(raw);
    return true;
  }
  const base = readBoundedPaDelegationRow(outputField) ?? {};
  for (const listKey of ['items', 'results', 'sessions', 'targets'] as const) {
    const listField = readFieldProp(outputField, listKey);
    if (isList(listField)) {
      const limit = Math.min(listField.length, PA_DELEGATION_MAX_LIST_ITEMS);
      const rows: Record<string, unknown>[] = [];
      for (let i = 0; i < limit; i += 1) {
        const row = readBoundedPaDelegationRow(listField.get(i));
        if (row) rows.push(row);
      }
      if (rows.length > 0) base[listKey] = rows;
    } else if (Array.isArray(listField)) {
      const rows: Record<string, unknown>[] = [];
      for (const elem of listField.slice(0, PA_DELEGATION_MAX_LIST_ITEMS)) {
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
    'prompt',
    'task',
  ] as const) {
    const str = boundDelegationScalarString(readFieldProp(inputField, key));
    if (str !== undefined) out[key] = str;
  }
  return Object.keys(out).length > 0 ? out : undefined;
}

function readBoundedPaDelegationInput(inputField: unknown): unknown {
  if (inputField == null) return inputField;
  if (!isContainer(inputField) && typeof inputField === 'string') {
    const trimmed = inputField.trim();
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
    !isMap(inputField) &&
    (typeof inputField !== 'object' || Array.isArray(inputField))
  ) {
    const raw = plain(inputField);
    if (typeof raw === 'string') return readBoundedPaDelegationInput(raw);
    return true;
  }
  const server = plain(readFieldProp(inputField, 'server'));
  const tool = plain(readFieldProp(inputField, 'tool'));
  if (typeof server === 'string' && typeof tool === 'string') {
    const argsField = readFieldProp(inputField, 'arguments');
    let boundedArgs: unknown;
    if (argsField !== undefined) {
      const argsPlain = isContainer(argsField)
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
  return readBoundedPaDelegationInputObject(inputField) ?? true;
}

function isCodexLodyPaInput(rawInput: unknown): {
  isSay: boolean;
  isDelegation: boolean;
} {
  const server = plain(readFieldProp(rawInput, 'server'));
  const tool = plain(readFieldProp(rawInput, 'tool'));
  if (server !== 'lody' || typeof tool !== 'string') {
    return { isSay: false, isDelegation: false };
  }
  return {
    isSay: tool === 'lody_pa_say',
    isDelegation:
      tool === 'lody_session_create' || tool === 'lody_session_chat',
  };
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
        } else if (key === 'rawInput' && isPlanSwitch) {
          const plan = isMap(field)
            ? plain(field.get('plan'))
            : (field as any)?.plan;
          if (typeof plan === 'string') value.rawInput = { plan };
          else if (field != null) value.rawInput = true;
        } else if (key === 'rawInput' && isNamedPaSay) {
          if (field != null) value.rawInput = readBoundedPaSayInputAt(field, 0);
        } else if (key === 'rawOutput' && isNamedPaSay) {
          if (field != null) value.rawOutput = readBoundedPaSayOutput(field);
        } else if (key === 'rawInput' && isPaDelegation) {
          if (field != null) {
            value.rawInput = readBoundedPaDelegationInput(field);
          }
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
      } else if (key === 'rawInput' && isPlanSwitch) {
        const plan = (field as any)?.plan;
        if (typeof plan === 'string') value.rawInput = { plan };
        else if (field != null) value.rawInput = true;
      } else if (key === 'rawInput' && isNamedPaSay) {
        if (field != null) value.rawInput = readBoundedPaSayInputAt(field, 0);
      } else if (key === 'rawOutput' && isNamedPaSay) {
        if (field != null) value.rawOutput = readBoundedPaSayOutput(field);
      } else if (key === 'rawInput' && isPaDelegation) {
        if (field != null) value.rawInput = readBoundedPaDelegationInput(field);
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
function bump(projection: Projection, key: string, fingerprint: string) {
  const previous = projection.revs.get(key);
  if (previous && previous.fingerprint === fingerprint) return previous.rev;
  const rev = (previous?.rev ?? 0) + 1;
  projection.revs.set(key, { rev, fingerprint });
  return rev;
}

export function itemRev(doc: LoroDoc, entryId: string, itemId: string) {
  return projectionFor(doc).revs.get(`${entryId}/${itemId}`)?.rev ?? 0;
}

export function identityAt(list: LoroList, index: number) {
  const id = list.getIdAt(index);
  return id ? `${id.peer}:${id.counter}` : `idx:${index}`;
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
): string {
  const base = candidate.length > 0 ? candidate : fallbackIdentity;
  if (!seen.has(base)) {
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
    const key = `${entryId}/${item.itemId}`;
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

function summarizeItem(
  projection: Projection,
  raw: any,
  entryId: string,
  identity: string,
  parentItemId?: string,
  _entryTiming?: EntryTiming,
  projectedLocalId?: string,
  detailEntryKey?: string,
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
            output: output.slice(-WORKTREE_OUTPUT_TAIL),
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
    const permission =
      !parentItemId && raw.permissionRequest
        ? {
            requestId: String(raw.permissionRequest.requestId ?? ''),
            pending: outcome == null,
            options: Array.isArray(raw.permissionRequest.options)
              ? raw.permissionRequest.options.filter(
                  (option: unknown) =>
                    Boolean(option) &&
                    typeof option === 'object' &&
                    !Array.isArray(option),
                )
              : undefined,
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
      typeof raw.recordedAtMs === 'number' &&
      Number.isFinite(raw.recordedAtMs) &&
      raw.recordedAtMs > 0
        ? raw.recordedAtMs
        : undefined;
    const isPaSay = !parentItemId && isPaSayToolItem(raw);
    const paSay =
      isPaSay && raw.status !== 'failed'
        ? (extractPaSayFromToolItem(raw, 0) ?? undefined)
        : undefined;
    const paDelegationCards =
      !parentItemId && !isPaSay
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
    internalItemMeta.set(summary, {
      rawToolCallId,
      detailFingerprint: JSON.stringify({
        content: lightContent(raw.content),
        detailVersion:
          (projection.detailVersions.get(detailEntryKey ?? entryId) ?? 0) +
          (projection.itemDetailVersions.get(identity) ?? 0) +
          (parentItemId
            ? (projection.itemDetailVersions.get(parentItemId) ?? 0)
            : 0),
      }),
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

  if (type === 'subagent_task') {
    const fullRun = summarizeRun(
      projection,
      raw.run,
      entryId,
      itemId,
      raw.taskId,
      detailEntryKey,
    );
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

function summarizeRun(
  projection: Projection,
  run: any,
  entryId: string,
  parentItemId: string,
  fallbackTaskId?: unknown,
  detailEntryKey?: string,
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
    );
    runItems.push(
      summarizeItem(
        projection,
        item,
        entryId,
        childIdentity,
        parentItemId,
        undefined,
        projectedChildId,
        detailEntryKey,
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

/**
 * Every step of the run a `subagent_task` item holds, for the sheet that shows
 * it. The session envelope carries only the latest step.
 */
export function subagentRun(
  doc: LoroDoc,
  entryId: string,
  itemId: string,
  item: { get(key: string): unknown },
): SubagentRunSummary | undefined {
  return summarizeRun(
    projectionFor(doc),
    lightRun(item.get('run')),
    entryId,
    itemId,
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

function reconcileAssistantPaSayItems(
  items: ItemSummary[],
  entryTiming?: EntryTiming,
): ItemSummary[] {
  const hasPaSay = items.some(
    (item) => isToolCallItemSummary(item) && item.isPaSay === true,
  );
  const pendingRawIds = new Set<string>();
  for (const item of items) {
    if (isToolCallItemSummary(item) && item.permission?.pending === true) {
      pendingRawIds.add(
        internalItemMeta.get(item)?.rawToolCallId ?? item.itemId,
      );
    }
  }
  if (!hasPaSay && pendingRawIds.size === 0) {
    return items;
  }

  let workingItems = items;
  if (pendingRawIds.size > 0) {
    let suppressedDelegations = false;
    const next = workingItems.map((item) => {
      if (!isToolCallItemSummary(item)) return item;
      const rawId = internalItemMeta.get(item)?.rawToolCallId ?? item.itemId;
      if (!pendingRawIds.has(rawId) || !item.paDelegationCards?.length) {
        return item;
      }
      suppressedDelegations = true;
      const { paDelegationCards: _prevCards, ...rest } = item;
      return copyInternalItemMeta(item, rest);
    });
    if (suppressedDelegations) workingItems = next;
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
        candidateMs > 0 ? Math.max(candidateMs, monotonicMs) : monotonicMs;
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
      item.recordedAtMs > 0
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
  const rawEntryId = String(
    entry?.id ?? (history ? identityAt(history, index) : `idx:${index}`),
  );
  const id = resolvedEntryId ?? rawEntryId;
  const fallbackItemId = (itemIndex: number) => {
    if (history) return `idx:${index}:${itemIndex}`;
    return `idx:${rawEntryId}:${itemIndex}`;
  };
  const container = history?.get(index) as LoroMap | undefined;
  const items =
    container && typeof (container as any).get === 'function'
      ? ((container as any).get('items') as LoroList | undefined)
      : undefined;
  const rawItems = Array.isArray(entry?.items) ? entry.items : [];
  const useLoroIdentity =
    rawItems.length > 0 && items && typeof items.getIdAt === 'function';
  if (pendingOutcomes?.size && Array.isArray(entry?.items)) {
    const pendingSeenIds = new Set<string>();
    entry = {
      ...entry,
      items: entry.items.map((item: any, i: number) => {
        const identity =
          useLoroIdentity && i < rawItems.length
            ? identityAt(items!, i)
            : fallbackItemId(i);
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
          rawEntryId,
          rawCallId ?? identity,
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
    const identity =
      useLoroIdentity && i < rawItems.length
        ? identityAt(items!, i)
        : fallbackItemId(i);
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
      rawEntryId,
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
  const value = {
    ...metadata,
    id,
    rev: bump(
      projection,
      `entry/${id}`,
      finalSummarizedItems.map((i) => `${i.itemId}:${i.rev}`).join(',') +
        `|${entry?.status}|${entryFinished}|${deliveryKind ?? ''}|${paDelivery ?? ''}|${JSON.stringify(paReplyTo)}|${JSON.stringify(paReactions)}|${JSON.stringify(paWakeup)}|${JSON.stringify(fileDiffs)}|${JSON.stringify(modelInfo)}|${JSON.stringify(metadata)}|${JSON.stringify(author)}`,
    ),
    role: entryRole,
    status: String(entry?.status ?? (entry?.read ? 'seen' : 'pending')),
    finished: entryFinished,
    timestamp: entryTimestamp,
    startedAt: entryStartedAt,
    endedAt: entryEndedAt,
    permissionWaitMs: finiteNumberOrUndefined(entry?.permissionWaitMs),
    modelInfo: modelInfo.name || modelInfo.modelId ? modelInfo : undefined,
    userTurnId:
      typeof entry?.userTurnId === 'string' && entry.userTurnId.length > 0
        ? entry.userTurnId
        : undefined,
    ...(deliveryKind ? { deliveryKind } : {}),
    ...(paDelivery ? { paDelivery } : {}),
    ...(paReplyTo ? { paReplyTo } : {}),
    ...(paReactions ? { paReactions } : {}),
    ...(paWakeup ? { paWakeup } : {}),
    // Who sent a user turn, for its avatar and name.
    userId: typeof entry?.userId === 'string' ? entry.userId : undefined,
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

function entryPendingKey(
  entryId: string,
  pendingOutcomes?: ReadonlyMap<string, unknown>,
  rawEntryId?: string,
): string {
  if (!pendingOutcomes?.size) return '';
  const prefix = `${entryId}/`;
  const rawPrefix =
    rawEntryId && rawEntryId !== entryId ? `${rawEntryId}/` : undefined;
  const parts: string[] = [];
  for (const [key, value] of pendingOutcomes) {
    if (!key.startsWith(prefix) && (!rawPrefix || !key.startsWith(rawPrefix))) {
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
  rawEntryId?: string,
  rawItemId?: string,
): { value: any; overridden: boolean } {
  if (!pendingOutcomes?.size) return { value: raw, overridden: false };
  const entryCandidates =
    rawEntryId && rawEntryId !== entryId ? [entryId, rawEntryId] : [entryId];
  const itemCandidates =
    rawItemId && rawItemId !== projectedItemId
      ? [projectedItemId, rawItemId]
      : [projectedItemId];
  if (raw?.type === 'system_notice') {
    for (const eId of entryCandidates) {
      for (const iId of itemCandidates) {
        if (pendingOutcomes.has(`${eId}/${iId}/notice`)) {
          const { outcome: _outcome, ...meta } = raw.meta ?? {};
          return { value: { ...raw, meta }, overridden: true };
        }
      }
    }
    return { value: raw, overridden: false };
  }
  const request = raw?.permissionRequest;
  for (const eId of entryCandidates) {
    for (const iId of itemCandidates) {
      const key = `${eId}/${iId}/${request?.requestId}`;
      if (
        pendingOutcomes.has(key) &&
        samePermissionOutcome(request?.outcome, pendingOutcomes.get(key))
      ) {
        return {
          value: { ...raw, permissionRequest: { ...request, outcome: null } },
          overridden: true,
        };
      }
    }
  }
  return { value: raw, overridden: false };
}

function itemHasPendingOverride(
  item: LoroMap,
  type: string,
  entryId: string,
  projectedItemId: string,
  pendingOutcomes?: ReadonlyMap<string, unknown>,
  rawEntryId?: string,
  rawItemId?: string,
): boolean {
  if (!pendingOutcomes?.size) return false;
  const entryCandidates =
    rawEntryId && rawEntryId !== entryId ? [entryId, rawEntryId] : [entryId];
  const itemCandidates =
    rawItemId && rawItemId !== projectedItemId
      ? [projectedItemId, rawItemId]
      : [projectedItemId];
  if (type === 'system_notice') {
    return entryCandidates.some((eId) =>
      itemCandidates.some((iId) => pendingOutcomes.has(`${eId}/${iId}/notice`)),
    );
  }
  const request = item.get('permissionRequest');
  if (request == null) return false;
  const requestId = readString(readField(request, 'requestId'));
  return entryCandidates.some((eId) =>
    itemCandidates.some((iId) =>
      pendingOutcomes.has(`${eId}/${iId}/${requestId}`),
    ),
  );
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
          detailEntryKey,
        ),
      );
    }
    projectedRun = {
      ...readRunMeta(),
      items: finalizeEntryItemRevs(projection, entryId, childSummaries),
    };
  }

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
  rawEntryId?: string,
): ItemSummary {
  const detailKey = rawEntryId ?? entryId;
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
        rawEntryId,
        rawItemId,
      );
    const generation = index.generation;
    const version = index.containerVersionOf(rawItem.id);
    const detailVersion =
      (projection.detailVersions.get(detailKey) ?? 0) +
      (projection.itemDetailVersions.get(identity) ?? 0) +
      (parentItemId
        ? (projection.itemDetailVersions.get(parentItemId) ?? 0)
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
        detailKey,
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
            rawEntryId,
            rawItemId,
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
        detailKey,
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
  const plain = rawItem as any;
  if (
    plain?.type === 'tool_call' &&
    typeof plain.toolCallId === 'string' &&
    plain.toolCallId.length > 0
  ) {
    rawItemId = plain.toolCallId;
  }
  const effectiveItemId = projectedLocalId ?? rawItemId;
  const adjusted = parentItemId
    ? { value: plain, overridden: false }
    : applyPendingOverrideToItem(
        plain,
        entryId,
        effectiveItemId,
        pendingOutcomes,
        rawEntryId,
        rawItemId,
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
    detailKey,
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

  const rawId = readScalar(container.get('id'));
  const rawEntryId = String(rawId ?? identityAt(history, entryIndex));
  const id = resolvedEntryId ?? rawEntryId;
  const generation = index.generation;
  const version = index.containerVersionOf(container.id);
  const steerKey = steerLink
    ? `|s:${steerLink.targetId}:${steerLink.mode}`
    : '';
  const pendingKey =
    entryPendingKey(id, pendingOutcomes, rawEntryId) + steerKey;
  const cached = projection.loroEntries.get(container.id);
  if (
    cached &&
    cached.generation === generation &&
    cached.version === version &&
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
      const identity = identityAt(itemsContainer, i);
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
          rawEntryId,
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
          rawEntryId,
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
              rawEntryId,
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

  const value: EntrySummary & { userTurnId?: string } = {
    ...metadata,
    id,
    rev: bump(
      projection,
      `entry/${id}`,
      finalItems.map((i) => `${i.itemId}:${i.rev}`).join(',') +
        `|${rawStatus}|${finished}|${deliveryKind ?? ''}|${paDelivery ?? ''}|${JSON.stringify(paReplyTo)}|${JSON.stringify(paReactions)}|${JSON.stringify(paWakeup)}|${JSON.stringify(fileDiffs)}|${JSON.stringify(modelInfo)}|${JSON.stringify(metadata)}|${JSON.stringify(author)}`,
    ),
    role,
    status,
    finished,
    timestamp,
    startedAt,
    endedAt,
    permissionWaitMs,
    modelInfo: modelInfo.name || modelInfo.modelId ? modelInfo : undefined,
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
          ? identityAt(history, position)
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
          identityAt(history!, position),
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
        rev: bump(projection, `queue/${queuedId}`, JSON.stringify(item)),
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
