import type { SessionUsage } from '../protocol/session-usage.ts';
import {
  parseLiveSessionStatus,
  type LiveSessionStatus,
} from '../models/session.ts';
import type { MessageReference } from '../protocol/message-references.ts';
import {
  appendMessageQuotes,
  messageQuotes,
  splitMessageQuotes,
  type MessageQuoteSpan,
} from '../protocol/message-quotes.ts';
import { LoroDoc, LoroMap, LoroList, LoroText } from 'loro-crdt/base64';
import { StreamsClient } from '@loro-dev/streams-client';
import { decompress } from 'fzstd';
import { decodeFrames, encodeFrame } from '../frames';
import {
  decodeSubagentChildItemId,
  disposeProjection,
  entryFallbackIdentity,
  identityAt,
  itemFallbackIdentity,
  itemRev,
  parsePendingNoticeEntryId,
  pendingNoticeKey,
  pendingPermissionKey,
  projectSession,
  releaseProjection,
  subagentRun,
  uniqueEntryId,
  uniqueItemId,
} from './project';
import {
  getHistoryIndex,
  isLoroList,
  isLoroMap,
  readField,
  readString,
} from './loro-history.ts';
import { resolveSessionComposerState } from '../protocol/session-composer.ts';
import {
  normalizePaReplyTo,
  normalizeWorkspaceHebi8PaSetting,
  type PaDeliveryState,
  type PaReplyTo,
} from '../protocol/hebi8-pa.ts';
import type { SteerReceipt } from './execution';
import { machineRpc, prepareRpcReply, type RpcReply } from './machine-rpc';
import {
  createUpstreamRoostHistory,
  type MobileRoostGrant,
  type RoostWindow,
} from './upstream-roost-history';
import {
  buildPendingUserHistoryEntry,
  HistoryEntryWriteSchema,
  parseHistoryWrite,
  RoostCloudHistoryRequestError,
  type RoostHistorySyncState,
  type RoostTurn,
} from './upstream-roost.js';
import {
  pauseEmptyPoll,
  retrySessionRead,
  wakeSessionReads,
} from './session-read';
import {
  resolveTurnRole,
  type TurnRole,
  type WorkspaceFlockReplica,
} from './agent-roles';
import type { WorkspaceRepoSession } from './workspace-repo.ts';
import {
  isWorkspaceRepoStorageError,
  WorkspaceRepoStorageError,
} from './workspace-repo-errors.ts';
import {
  record,
  resolveCanonicalAgentRoleRunConfig,
  resolveEffortOptionId,
  resolveModeOptionId,
  resolveModelOptionId,
  roleRunConfigApplied,
  type RoleRunConfigCapability,
  type RoleRunConfigTarget,
} from '../protocol/agent-roles';
import {
  migrateLegacyAntigravityModeId,
  migrateLegacyAntigravityModeOption,
} from '../protocol/capability.ts';
import type {
  CheckTurnQuotaResult,
  ControlTurnResult,
  ManageMessageQueueResult,
  EditSessionResult,
  SendTurnResult,
  RetryPendingInputResult,
  SessionRuntimeEvent,
  SessionTrace,
} from '../contract/methods.ts';
import { serverClock } from './server-clock';
import {
  editableUserTurn,
  editAttachments,
  validAttachmentBlocks,
  replacementInput,
  userTurnItems,
} from './edit-session';
import {
  billableTurnCount,
  quotaReason,
  type BillingEntitlement,
} from './billing';
import {
  parseQuestionMeta,
  questionOutcome,
  samePermissionOutcome,
} from '../protocol/permissionQuestions.ts';
export { projectSession, projectSessionFull } from './project';
import {
  createTailReader,
  streamsWebSocket,
  streamsWebSocketEnabled,
  streamsWebSocketFor,
} from './live-read.ts';
import { importSnapshotIntoDoc } from './loro-snapshot.ts';

type Grant = {
  token: string;
  gatewayBaseUrl: string;
  shardHostSuffix?: string;
};
export type SessionTarget =
  | { backend: 'loro' }
  | {
      backend: 'roost';
      accountId?: string | null;
      machineId: string;
      protocolSupported?: boolean;
      latestUserMsgId?: string;
      isArchived?: boolean;
      isCurrent?: () => boolean;
    };
type ResolveSessionTarget = (() => SessionTarget | undefined) & {
  isCurrent?: () => boolean;
  legacyFallbackAllowed?: () => boolean;
};
export const MAX_BACKGROUND_SESSION_SYNCS = 3;
const RPC_DELIVERED_TURN_LIMIT = 200;
const ROOST_DISPATCH_UPLOAD_ACK_TIMEOUT_MS = 5_000;
const DISPATCH_RPC_TIMEOUT_MS = 8_000;
const RECOVER_SYNC_TIMEOUT_MS = 40_000;
const RECOVER_RPC_TIMEOUT_MS = 10_000;
export type PendingInputRecoveryTarget = {
  userId: string;
  machineId: string;
  latestUserMsgId?: string;
  missingHistory?: boolean;
  historyBackend?: 'loro' | 'roost';
};
type PendingRoostDispatch = {
  turnId: string;
  waitForUploadAck: (
    timeoutMs?: number,
    signal?: AbortSignal,
  ) => Promise<boolean>;
  dispatchRpc?: {
    machineId: string;
    userId: string;
    timestamp: string;
    inputConfig: Record<string, unknown>;
  };
};
type SessionState = {
  id: string;
  workspace: string;
  doc: LoroDoc;
  target?: SessionTarget;
  resolveTarget?: ResolveSessionTarget;
  scopeIsCurrent?: () => boolean;
  historyReady?: boolean;
  historyReadable?: boolean;
  historySync?: RoostHistorySyncState;
  streamReady?: boolean;
  roostReader?: ReturnType<typeof createUpstreamRoostHistory>;
  roostWindow?: RoostWindow;
  roostMetadata?: Record<string, unknown>[];
  roostTail?: Promise<void>;
  roostLoading?: boolean;
  /**
   * Loro transcript window: the id of its first user entry, `null` for the
   * whole history, unset until the first ready projection fixes it.
   */
  historyAnchor?: string | null;
  resumeHistoryStart?: number;
  resumeHistoryAnchorId?: string;
  /** The last projection dropped window turns to fit the host envelope budget. */
  historyClipped?: boolean;
  client: StreamsClient;
  controller: AbortController;
  /** The read in flight, so a failed probe can restart it. */
  readController?: AbortController;
  /** When the hub last answered a read of this replica. */
  readAt: number;
  ready: boolean;
  sending: boolean;
  working?: boolean;
  sendingId?: string;
  /** Input ids whose append started and ended with an ambiguous outcome; cleared once reconciled. */
  uncertainIds: Set<string>;
  /** Monotonic read sequence required before `confirmTurn` may settle an uncertain id. */
  uncertainConfirmSeq: Map<string, number>;
  nextReadSeq: number;
  lastCompletedReadSeq: number;
  confirmCatchup?: { seq: number; promise: Promise<void> };
  /** Last server-confirmed stream position for incremental recovery reads. */
  syncedOffset?: string;
  syncedCursor?: string;
  /** Set if a non-staged local mutation failed to upload, forcing fresh bootstrap on recovery. */
  docDirty?: boolean;
  recovery?: {
    inputId: string;
    controller: AbortController;
    promise: Promise<RetryPendingInputResult>;
  };
  steerReceipts?: Map<string, SteerReceipt>;
  /** Bounded set of turn IDs ACKed by machine RPC before durable CRDT status syncs back. */
  rpcDeliveredTurns?: Set<string>;
  rpcDeliveredSeq?: number;
  backgroundWork?: { id: string; turnId: string; guide?: boolean };
  status: string;
  reason?: string;
  pending?: ReturnType<typeof setTimeout>;
  firstQueuedAt: number;
  lastSignal: string;
  lastUsage?: string;
  lastLiveStatus?: string;
  unsent: Map<
    string,
    {
      update: Uint8Array;
      outcome: Record<string, unknown>;
      baseVersion: string;
      atomicAncestor: boolean;
      ackUncertain?: boolean;
      selectionSignature?: string;
    }
  >;
  inFlightAtomicFramesByEntry?: Map<string, Uint8Array[]>;
  inFlightEntryMutations?: Map<string, Promise<unknown>>;
  inFlightPermissions?: Map<
    string,
    {
      outcome: Record<string, unknown>;
      promise: Promise<{ state: 'accepted' | 'conflict' | 'stale' }>;
    }
  >;
  inFlightNotices?: Map<string, Promise<void>>;
  roostUnsentPermissions?: Map<string, Record<string, unknown>>;
  roostUnsentNotices?: Map<string, Record<string, unknown>>;
  pendingRoostDispatches?: Map<string, PendingRoostDispatch>;
  drainingRoostDispatches?: boolean;
  drainRoostDispatchesAgain?: boolean;
  roostDispatchRetryTimer?: ReturnType<typeof setTimeout>;
  reconcilingRoostUnsent?: boolean;
  /** WorkspaceRepoSession owning `doc` when opened via LoroRepo (never call `doc.free()` directly). */
  repo?: WorkspaceRepoSession;
  getGrant: () => Promise<Grant>;
  markDispatch: (
    sessionId: string,
    turnId: string,
    queued?: boolean,
  ) => Promise<void>;
  emit: (event: SessionRuntimeEvent) => void;
  controlWaiters?: Array<(error?: Error) => void>;
  read?: { stage: ReadStage; startedAt: number; stalled?: boolean };
  readFailures: number;
  docHolders: number;
  docRetire?: boolean;
  docFreed?: boolean;
};
type ReadStage = 'bootstrap' | 'catchup' | 'poll';
const readLimit: Record<ReadStage, number> = {
  bootstrap: 15_000,
  catchup: 15_000,
  poll: 35_000,
};
const stallGrace = 15_000;
let active: SessionState | undefined;
// Working sessions use visit order; idle visits never enter the background LRU.
const sessions = new Map<string, SessionState>();
const reserved = new Set<string>();
const pendingUnloads = new WeakMap<
  WorkspaceRepoSession,
  Map<string, Promise<void>>
>();

function repoPendingUnloads(repo: WorkspaceRepoSession) {
  let map = pendingUnloads.get(repo);
  if (!map) {
    map = new Map();
    pendingUnloads.set(repo, map);
  }
  return map;
}
type SessionWorkspaceRepoResolver = (
  workspaceId: string,
  signal: AbortSignal,
) =>
  Promise<WorkspaceRepoSession | undefined> | WorkspaceRepoSession | undefined;
let sessionWorkspaceRepoResolver: SessionWorkspaceRepoResolver | undefined;

export function setSessionWorkspaceRepo(
  resolver: SessionWorkspaceRepoResolver | undefined,
) {
  sessionWorkspaceRepoResolver = resolver;
}

function persistSessionDocIfManaged(state: SessionState) {
  if (state.repo && !state.repo.destroyed()) {
    void state.repo.persistSessionDoc(state.id, state.doc).catch(() => {});
  }
}

function markRpcDelivered(state: SessionState, turnId: string) {
  if (!turnId) return;
  if (sessions.get(state.id) !== state || !targetIsCurrent(state)) return;
  state.rpcDeliveredTurns ??= new Set();
  if (state.rpcDeliveredTurns.has(turnId)) return;
  state.rpcDeliveredTurns.add(turnId);
  while (state.rpcDeliveredTurns.size > RPC_DELIVERED_TURN_LIMIT) {
    const oldest = state.rpcDeliveredTurns.values().next().value;
    if (oldest === undefined) break;
    state.rpcDeliveredTurns.delete(oldest);
  }
  state.rpcDeliveredSeq = (state.rpcDeliveredSeq ?? 0) + 1;
  scheduleEmit(state, state.status);
}

function isDeterministicNonExecutionCode(code: string): boolean {
  return [
    'rate_limited',
    'forbidden',
    'unauthorized',
    'not_found',
    'bad_request',
    'payload_too_large',
  ].includes(code);
}

function streamErrorFrom(result: { code: string; retryAfterMs?: number }) {
  const error = new Error(result.code) as Error & { retryAfterMs?: number };
  if (typeof result.retryAfterMs === 'number' && result.retryAfterMs > 0) {
    error.retryAfterMs = result.retryAfterMs;
  }
  return error;
}

function noticeStateSuffix(
  itemId: string,
  patch: Record<string, unknown>,
): string {
  const keys = Object.keys(patch).sort();
  const payload = JSON.stringify([itemId, keys.map((k) => [k, patch[k]])]);
  let h1 = 0x811c9dc5;
  let h2 = 0x01000193;
  for (let i = 0; i < payload.length; i += 1) {
    const ch = payload.charCodeAt(i);
    h1 = Math.imul(h1 ^ ch, 0x01000193) >>> 0;
    h2 = Math.imul(h2 ^ ch, 0x85ebca6b) >>> 0;
  }
  return `notice-${h1.toString(16).padStart(8, '0')}${h2.toString(16).padStart(8, '0')}`;
}

function roostRequestFailureReason(
  error: RoostCloudHistoryRequestError,
): string {
  if (error.status === 507) return 'storage_quota_exceeded';
  if (error.status === 403) return 'workspace_read_only';
  if (error.status === 401) return 'unauthorized';
  return 'history_refused';
}

function currentRoostTarget(state: SessionState) {
  if (state.resolveTarget) {
    try {
      const fresh = state.resolveTarget();
      if (fresh?.backend === 'roost') {
        state.target = fresh;
        return fresh;
      }
    } catch {}
  }
  return state.target?.backend === 'roost' ? state.target : undefined;
}

function clearPendingRoostDispatches(state: SessionState) {
  if (state.roostDispatchRetryTimer !== undefined) {
    clearTimeout(state.roostDispatchRetryTimer);
    state.roostDispatchRetryTimer = undefined;
  }
  state.pendingRoostDispatches?.clear();
}

function scheduleRoostDispatchRetry(state: SessionState) {
  if (
    state.roostDispatchRetryTimer !== undefined ||
    state.controller.signal.aborted ||
    !state.pendingRoostDispatches?.size
  )
    return;
  state.roostDispatchRetryTimer = setTimeout(() => {
    state.roostDispatchRetryTimer = undefined;
    if (
      !state.controller.signal.aborted &&
      sessions.get(state.id) === state &&
      state.pendingRoostDispatches?.size
    ) {
      void drainPendingRoostDispatches(state);
    }
  }, 2_000);
}

function enqueuePendingRoostDispatch(
  state: SessionState,
  pending: PendingRoostDispatch,
) {
  state.pendingRoostDispatches ??= new Map();
  state.pendingRoostDispatches.set(pending.turnId, pending);
  void drainPendingRoostDispatches(state);
}

async function reconcileRoostUnsentWrites(state: SessionState) {
  if (
    state.reconcilingRoostUnsent ||
    state.controller.signal.aborted ||
    sessions.get(state.id) !== state ||
    !targetIsCurrent(state) ||
    !state.roostReader
  ) {
    return;
  }
  if (!(state.roostUnsentPermissions?.size || state.roostUnsentNotices?.size)) {
    return;
  }
  state.reconcilingRoostUnsent = true;
  try {
    const acked = await state.roostReader
      .waitForUploadAck(undefined, state.controller.signal)
      .catch(() => false);
    if (
      !acked ||
      state.controller.signal.aborted ||
      sessions.get(state.id) !== state ||
      !targetIsCurrent(state)
    ) {
      return;
    }
    let cleared = false;
    if (state.roostUnsentPermissions?.size) {
      for (const key of [...state.roostUnsentPermissions.keys()]) {
        if (state.inFlightPermissions?.has(key)) continue;
        state.roostUnsentPermissions.delete(key);
        cleared = true;
      }
    }
    if (state.roostUnsentNotices?.size) {
      for (const noticeKey of [...state.roostUnsentNotices.keys()]) {
        const entryId = parsePendingNoticeEntryId(noticeKey);
        if (entryId && state.inFlightNotices?.has(`roost:${entryId}`)) continue;
        state.roostUnsentNotices.delete(noticeKey);
        cleared = true;
      }
    }
    if (cleared) {
      scheduleEmit(state, state.ready ? 'live' : state.status);
    }
  } finally {
    state.reconcilingRoostUnsent = false;
  }
}

async function drainPendingRoostDispatches(state: SessionState) {
  if (!state.pendingRoostDispatches?.size) return;
  if (state.roostDispatchRetryTimer !== undefined) {
    clearTimeout(state.roostDispatchRetryTimer);
    state.roostDispatchRetryTimer = undefined;
  }
  if (state.drainingRoostDispatches) {
    state.drainRoostDispatchesAgain = true;
    return;
  }
  state.drainingRoostDispatches = true;
  try {
    do {
      state.drainRoostDispatchesAgain = false;
      if (
        state.controller.signal.aborted ||
        sessions.get(state.id) !== state ||
        !targetIsCurrent(state)
      ) {
        return;
      }
      const sync = state.historySync;
      if (sync?.phase === 'refused') {
        clearPendingRoostDispatches(state);
        return;
      }
      if (sync?.phase === 'retrying' || sync?.writeBlocked) {
        return;
      }
      const snapshot = [...(state.pendingRoostDispatches?.values() ?? [])];
      for (const pending of snapshot) {
        if (
          state.controller.signal.aborted ||
          sessions.get(state.id) !== state ||
          !targetIsCurrent(state)
        ) {
          return;
        }
        if (!state.pendingRoostDispatches?.has(pending.turnId)) continue;
        let acked = false;
        try {
          acked = await pending.waitForUploadAck(
            undefined,
            state.controller.signal,
          );
        } catch (error) {
          if (
            error instanceof RoostCloudHistoryRequestError &&
            state.historySync?.phase === 'refused'
          ) {
            clearPendingRoostDispatches(state);
          }
          break;
        }
        if (
          !acked ||
          state.controller.signal.aborted ||
          sessions.get(state.id) !== state ||
          !targetIsCurrent(state)
        ) {
          break;
        }
        if (!state.pendingRoostDispatches?.has(pending.turnId)) continue;
        const latest = currentRoostTarget(state)?.latestUserMsgId;
        if (!(await isNewerRoostPointer(state, latest, pending.turnId))) {
          try {
            await state.markDispatch(state.id, pending.turnId);
          } catch {
            scheduleRoostDispatchRetry(state);
            break;
          }
          if (pending.dispatchRpc) {
            const rpc = pending.dispatchRpc;
            void machineRpc(
              state.workspace,
              rpc.machineId,
              'session/dispatch-turn',
              {
                sessionId: state.id,
                userTurnId: pending.turnId,
                userId: rpc.userId,
                timestamp: rpc.timestamp,
                inputConfig: rpc.inputConfig,
              },
              () => sessionGrant(state),
              AbortSignal.any([
                state.controller.signal,
                AbortSignal.timeout(DISPATCH_RPC_TIMEOUT_MS),
              ]),
            )
              .then((reply) => {
                const rpcResult = reply.result as
                  { accepted?: boolean } | undefined;
                if (rpcResult?.accepted) {
                  markRpcDelivered(state, pending.turnId);
                }
              })
              .catch(() => {});
          }
        }
        state.pendingRoostDispatches?.delete(pending.turnId);
        state.uncertainIds.delete(pending.turnId);
      }
    } while (
      state.drainRoostDispatchesAgain &&
      (state.pendingRoostDispatches?.size ?? 0) > 0
    );
  } finally {
    state.drainingRoostDispatches = false;
    if (
      state !== active &&
      sessions.get(state.id) === state &&
      !state.pendingRoostDispatches?.size
    ) {
      trimSessions();
    }
  }
}

async function persistRoostControlReceipt(
  state: SessionState,
  turnId: string,
  userId: string,
  steerTargetId?: string,
): Promise<void> {
  const trimmed = userId.trim();
  if (!trimmed) throw new Error('invalid_message');
  const existingReceipt = state.doc.getMap('humanInputReceipts').get(turnId) as
    { userId?: string } | undefined;
  const existingLink = steerTargetId
    ? (state.doc.getMap('lodySteerLinks').get(turnId) as
        { targetId?: string; mode?: string } | undefined)
    : undefined;
  if (
    existingReceipt?.userId === trimmed &&
    (!steerTargetId ||
      (existingLink?.targetId === steerTargetId &&
        existingLink?.mode === 'native'))
  ) {
    return;
  }
  const before = state.doc.version();
  const staged = forkStagedSessionDoc(state.doc);
  let update: Uint8Array;
  try {
    staged.getMap('humanInputReceipts').set(turnId, { userId: trimmed });
    if (steerTargetId) {
      staged
        .getMap('lodySteerLinks')
        .set(turnId, { targetId: steerTargetId, mode: 'native' });
    }
    staged.commit();
    update = staged.export({ mode: 'update', from: before });
  } finally {
    staged.free();
  }
  const saved = await state.client.append({
    part: {
      contentType: 'application/octet-stream',
      body: encodeFrame(update),
    },
  });
  if (!saved.ok) throw new Error(saved.result.code);
  state.doc.import(update);
  persistSessionDocIfManaged(state);
}

async function isNewerRoostPointer(
  state: SessionState,
  latestUserMsgId: string | undefined,
  turnId: string,
): Promise<boolean> {
  if (!latestUserMsgId || latestUserMsgId === turnId) return false;
  if (state.roostReader) {
    const order = await state.roostReader
      .compareTurnOrder(latestUserMsgId, turnId)
      .catch(() => null);
    if (order !== null) return order > 0;
  }
  const orderedTurns = (state.roostMetadata ??
    state.roostWindow?.turns ??
    []) as Record<string, any>[];
  const userTurns = orderedTurns.filter((item) => item.role === 'user');
  const turnIndex = userTurns.findIndex((item) => item.id === turnId);
  const latestIndex = userTurns.findIndex(
    (item) => item.id === latestUserMsgId,
  );
  return latestIndex >= 0 && (turnIndex < 0 || latestIndex >= turnIndex);
}

export function resumeSessions() {
  wakeSessionReads();
  for (const state of sessions.values()) {
    state.roostReader?.wake();
    if (state.pendingRoostDispatches?.size) {
      void drainPendingRoostDispatches(state);
    }
  }
}
export const retainedSessionIds = () => [...sessions.keys()];
export const reservedSessionIds = () => [...reserved];
const historyList = (state: SessionState) => {
  if (!state.roostWindow) return state.doc.getList('history');
  const turns = state.roostWindow.turns;
  return {
    length: turns.length,
    get: (index: number) => turns[index],
    toJSON: () => turns,
  };
};
const targetIsCurrent = (state: SessionState) =>
  (state.scopeIsCurrent?.() ?? true) &&
  (state.target?.backend !== 'roost' ||
    !state.target.isCurrent ||
    state.target.isCurrent());
const sessionControlsReady = (state: SessionState) =>
  !state.controller.signal.aborted &&
  state.status !== 'offline' &&
  (state.target?.backend === 'roost'
    ? state.streamReady === true && state.historyReadable === true
    : state.ready);
const sessionSendReady = (state: SessionState) =>
  sessionControlsReady(state) &&
  (state.target?.backend !== 'roost' ||
    (state.roostMetadata !== undefined &&
      state.historySync?.phase !== 'retrying' &&
      state.historySync?.phase !== 'refused'));
const sessionGrant = async (state: SessionState) => {
  if (!targetIsCurrent(state)) throw new Error('workspace_changed');
  const grant = await state.getGrant();
  if (!targetIsCurrent(state)) throw new Error('workspace_changed');
  return grant;
};
function forkStagedSessionDoc(doc: LoroDoc): LoroDoc {
  const frontiers = doc.oplogFrontiers();
  if (frontiers.length === 0) return doc.fork();
  const snapshot = doc.export({ mode: 'shallow-snapshot', frontiers });
  return LoroDoc.fromSnapshot(snapshot);
}

function releaseOwnedDoc(state: SessionState): void {
  if (state.docFreed) return;
  state.docFreed = true;
  if (state.repo) {
    // If a newer SessionState has already reopened the same session on the
    // same WorkspaceRepoSession, hand ownership to it: unloading now would
    // detach the successor's live room and swap its LoroDoc instance.
    const current = sessions.get(state.id);
    if (
      current &&
      current !== state &&
      current.workspace === state.workspace &&
      (!current.repo || current.repo === state.repo)
    ) {
      if (current.doc !== state.doc) disposeProjection(state.doc);
      return;
    }
    disposeProjection(state.doc);
    // Repo owns the LoroDoc instance: never call doc.free(); unload via repo
    // so persisted state flushes cleanly and cached room state drops without UAF.
    const unloads = repoPendingUnloads(state.repo);
    const unload = state.repo.unloadSessionDoc(state.id);
    unloads.set(state.id, unload);
    void unload.finally(() => {
      if (unloads.get(state.id) === unload) unloads.delete(state.id);
    });
  } else {
    disposeProjection(state.doc);
    state.doc.free();
  }
}

function holdDoc(state: SessionState): () => void {
  state.docHolders += 1;
  let released = false;
  return () => {
    if (released) return;
    released = true;
    state.docHolders -= 1;
    if (state.docRetire && state.docHolders === 0 && !state.docFreed) {
      releaseOwnedDoc(state);
    }
  };
}

function retireDoc(state: SessionState): void {
  state.docRetire = true;
  if (state.docHolders === 0 && !state.docFreed) {
    releaseOwnedDoc(state);
  }
}

function historyMetadataRows(
  state: SessionState,
): readonly Record<string, any>[] {
  if (state.roostWindow) return state.roostWindow.turns;
  return getHistoryIndex(state.doc).getRows();
}

function historyHasEntryId(state: SessionState, id: string): boolean {
  if (state.roostWindow) {
    return state.roostWindow.turns.some((entry) => entry.id === id);
  }
  return getHistoryIndex(state.doc).entryIds.has(id);
}

function queueHasTurnId(doc: LoroDoc, id: string): boolean {
  const queue = doc.getMovableList('mq');
  for (let i = 0; i < queue.length; i += 1) {
    if (readString(readField(queue.get(i), 'userTurnId')) === id) return true;
  }
  return false;
}

function materializeEntryAt(
  history: ReturnType<typeof historyList>,
  index: number,
): Record<string, any> | undefined {
  if (index < 0 || index >= history.length) return undefined;
  const entry = history.get(index);
  if (isLoroMap(entry)) return entry.toJSON() as Record<string, any>;
  if (entry && typeof entry === 'object') return entry as Record<string, any>;
  return undefined;
}

function latestGoalStatusInLoroHistory(list: LoroList): string | undefined {
  for (let i = list.length - 1; i >= 0; i -= 1) {
    const items = readField(list.get(i), 'items');
    if (isLoroList(items)) {
      for (let j = items.length - 1; j >= 0; j -= 1) {
        const item = items.get(j);
        if (readString(readField(item, 'type')) === 'goal') {
          return readString(readField(item, 'status'));
        }
      }
    } else if (Array.isArray(items)) {
      for (let j = items.length - 1; j >= 0; j -= 1) {
        const item = items[j];
        if (item?.type === 'goal') {
          return typeof item.status === 'string' ? item.status : undefined;
        }
      }
    }
  }
  return undefined;
}

export const sessionDoc = (id: string) => {
  const state = sessions.get(id);
  return state && targetIsCurrent(state) ? state.doc : undefined;
};
const snapshot = (state: SessionState) => ({
  ...state.doc.toJSON(),
  history: historyList(state).toJSON(),
});
export const sessionHistory = (id: string) => {
  const state = sessions.get(id);
  return state?.ready && targetIsCurrent(state)
    ? historyList(state).toJSON()
    : undefined;
};
export const sessionHistoryMetadata = (id: string) => {
  const state = sessions.get(id);
  if (!state?.ready || !targetIsCurrent(state)) return undefined;
  return historyMetadataRows(state);
};

/** Capture the full history for whole-conversation exports. */
export async function readyHistory(
  id: string,
): Promise<Record<string, unknown>[]> {
  const state = sessions.get(id);
  if (!state?.ready || !targetIsCurrent(state))
    throw new Error('session_not_ready');
  if (state.target?.backend !== 'roost') return historyList(state).toJSON();
  if (!state.roostReader) throw new Error('session_not_ready');
  const history = await state.roostReader.readPublishedSnapshot();
  if (sessions.get(id) !== state || !targetIsCurrent(state))
    throw new Error('workspace_changed');
  return history;
}
function installHistory(state: SessionState, window: RoostWindow) {
  state.roostWindow = window;
}

function mergeRoostWindowIntoMetadata(
  metadata: Record<string, unknown>[],
  windowTurns: readonly RoostTurn[],
): Record<string, unknown>[] | undefined {
  if (windowTurns.length === 0) return undefined;
  const anchorIndex = metadata.findIndex((row) => row.id === windowTurns[0].id);
  if (anchorIndex < 0) return undefined;
  return [
    ...metadata.slice(0, anchorIndex),
    ...windowTurns.map((turn) => ({ ...turn })),
  ];
}

export function canUseLegacyHistory(doc: LoroDoc, allowed: boolean) {
  return (
    allowed &&
    doc.getList('history').length > 0 &&
    doc.getByPath('roostHistoryCursor/cursor') === undefined
  );
}
function queueRoostRead(state: SessionState, work: () => Promise<void>) {
  const next = (state.roostTail ?? Promise.resolve()).then(work);
  state.roostTail = next.catch(() => {});
  return next;
}

function raceWithAbort<T>(
  signal: AbortSignal,
  promise: Promise<T>,
  onLateResolve?: (value: T) => void,
): Promise<T> {
  if (signal.aborted) {
    if (onLateResolve) void promise.then(onLateResolve, () => {});
    else void promise.catch(() => {});
    return Promise.reject(signal.reason ?? new Error('cancelled'));
  }
  return new Promise<T>((resolve, reject) => {
    let settled = false;
    const onAbort = () => {
      settled = true;
      reject(signal.reason ?? new Error('cancelled'));
    };
    signal.addEventListener('abort', onAbort, { once: true });
    promise.then(
      (value) => {
        signal.removeEventListener('abort', onAbort);
        if (settled) {
          onLateResolve?.(value);
          return;
        }
        settled = true;
        resolve(value);
      },
      (error) => {
        signal.removeEventListener('abort', onAbort);
        if (settled) return;
        settled = true;
        reject(error);
      },
    );
  });
}

export async function actOnPendingInput(
  sessionId: string,
  inputId: string,
  action: 'retry' | 'forget',
  recoveryTarget?: () => PendingInputRecoveryTarget,
): Promise<RetryPendingInputResult> {
  const state = sessions.get(sessionId);
  if (!state || !targetIsCurrent(state)) throw new Error('workspace_changed');
  const backend = state.target?.backend;
  if (backend !== 'loro' && backend !== 'roost') {
    throw new Error('session_not_ready');
  }
  if (action === 'forget') {
    if (state.recovery?.inputId === inputId) {
      state.recovery.controller.abort();
      state.recovery = undefined;
    }
    state.uncertainIds.delete(inputId);
    state.uncertainConfirmSeq.delete(inputId);
    uncertain.delete(inputId);
    // The caller removes its native Outbox record; this never claims to cancel remote work.
    return { state: 'pending' as const };
  }
  if (!recoveryTarget) throw new Error('session_not_ready');
  if (state.sending) throw new Error('send_in_progress');
  if (state.recovery) {
    if (state.recovery.inputId !== inputId) throw new Error('send_in_progress');
    return state.recovery.promise;
  }
  const controller = new AbortController();
  const promise =
    backend === 'roost'
      ? recoverRoostInput(state, inputId, recoveryTarget, controller.signal)
      : recoverLoroInput(state, inputId, recoveryTarget, controller.signal);
  const recovery = { inputId, controller, promise };
  state.recovery = recovery;
  try {
    return await promise;
  } finally {
    if (state.recovery === recovery) state.recovery = undefined;
  }
}

async function syncRemoteSessionDoc(
  state: SessionState,
  signal: AbortSignal,
  check: () => void,
): Promise<LoroDoc> {
  const slice = createImportSlice(signal);
  // Repo-owned sessions sync the live repo-owned doc in place so we never pass
  // a different LoroDoc instance into the live room (which would tear down the
  // active subscription and fail persistDocNow with StaleReplicaError).
  if (
    state.repo &&
    !state.repo.destroyed() &&
    !state.docDirty &&
    state.unsent.size === 0 &&
    state.ready
  ) {
    check();
    const synced = await state.repo.transport.syncDoc(
      `session-${state.id}`,
      state.doc,
      { signal },
    );
    check();
    if (synced.ok) {
      return state.doc.fork();
    }
    const err = synced.error as
      | { streamsCode?: string; code?: string; retryAfterMs?: number }
      | undefined;
    throw streamErrorFrom({
      code: err?.streamsCode ?? err?.code ?? 'sync_failed',
      retryAfterMs: err?.retryAfterMs,
    });
  }
  const canCatchUp =
    !state.docDirty &&
    state.unsent.size === 0 &&
    state.ready &&
    state.syncedOffset !== undefined;
  if (canCatchUp) {
    const incremental = state.doc.fork();
    try {
      let offset = state.syncedOffset!;
      let cursor = state.syncedCursor;
      let upToDate = false;
      let size = 0;
      let fallback = false;
      for (let pages = 0; !upToDate; pages++) {
        if (pages >= 100) throw new Error('session_limit');
        check();
        const next = await state.client.readOnce({ offset, cursor, signal });
        check();
        if (!next.ok) {
          if (
            [
              'invalid_cursor',
              'offset_out_of_range',
              'not_found',
              'gone',
            ].includes(next.result.code)
          ) {
            fallback = true;
            break;
          }
          throw new Error(next.result.code);
        }
        if (next.result.closed) throw new Error('stream_closed');
        if (next.result.payload) {
          size += next.result.payload.body.length;
          if (size > 32 * 1024 * 1024) throw new Error('session_limit');
          const frames = decodeFrames(next.result.payload.body);
          for (let i = 0; i < frames.length; i += 1) {
            if (i > 0 && slice.shouldYield()) {
              await slice.yieldNow();
              check();
            }
            incremental.import(frames[i]);
          }
        }
        if (next.result.nextOffset === offset && !next.result.upToDate) {
          fallback = true;
          break;
        }
        ({ nextOffset: offset, cursor, upToDate } = next.result);
      }
      if (!fallback) return incremental;
      incremental.free();
    } catch (error) {
      incremental.free();
      throw error;
    }
  }
  const remote = new LoroDoc();
  try {
    check();
    const initial = await state.client.bootstrap({ signal });
    check();
    if (!initial.ok) throw new Error(initial.result.code);
    slice.reset();
    let size = 0;
    let hasImported = false;
    const consume = async (bytes: Uint8Array, snapshot = false) => {
      size += bytes.length;
      if (size > 32 * 1024 * 1024) throw new Error('session_limit');
      if (snapshot) {
        if (hasImported && slice.shouldYield()) {
          await slice.yieldNow();
          check();
        }
        remote.import(unpack(bytes));
        hasImported = true;
      } else {
        for (const frame of decodeFrames(bytes)) {
          if (hasImported && slice.shouldYield()) {
            await slice.yieldNow();
            check();
          }
          remote.import(frame);
          hasImported = true;
        }
      }
    };
    const data = initial.result;
    if (data.snapshotOffset !== '-1' && data.snapshot) {
      const done = consume(data.snapshot.body, true);
      await done;
    }
    for (const part of data.updates) await consume(part.body);
    let { nextOffset: offset, cursor, upToDate } = data;
    for (let pages = 0; !upToDate; pages++) {
      if (pages >= 100) throw new Error('session_limit');
      const next = await state.client.readOnce({ offset, cursor, signal });
      check();
      if (!next.ok) throw new Error(next.result.code);
      if (next.result.closed) throw new Error('stream_closed');
      if (next.result.payload) await consume(next.result.payload.body);
      if (next.result.nextOffset === offset && !next.result.upToDate)
        throw new Error('stalled_cursor');
      ({ nextOffset: offset, cursor, upToDate } = next.result);
    }
    return remote;
  } catch (error) {
    remote.free();
    throw error;
  }
}

function mergeConfirmedRemote(state: SessionState, remote: LoroDoc) {
  if (sessions.get(state.id) !== state || !targetIsCurrent(state)) return;
  const delta = remote.export({ mode: 'update', from: state.doc.version() });
  if (delta.length) {
    state.doc.import(delta);
    scheduleEmit(state, state.status);
  }
}

async function recoverRoostInput(
  state: SessionState,
  inputId: string,
  resolve: () => PendingInputRecoveryTarget,
  cancelled: AbortSignal,
): Promise<RetryPendingInputResult> {
  const target = resolve();
  if (target.missingHistory) {
    state.uncertainIds.delete(inputId);
    state.uncertainConfirmSeq.delete(inputId);
    uncertain.delete(inputId);
    return { state: 'terminal' };
  }
  const signal = AbortSignal.any([
    state.controller.signal,
    cancelled,
    AbortSignal.timeout(RECOVER_SYNC_TIMEOUT_MS),
  ]);
  const check = () => {
    signal.throwIfAborted();
    if (sessions.get(state.id) !== state || !targetIsCurrent(state))
      throw new Error('workspace_changed');
    const current = resolve();
    if (
      current.machineId !== target.machineId ||
      current.userId !== target.userId
    )
      throw new Error('workspace_changed');
    return current;
  };
  check();
  if (!state.roostReader) throw new Error('session_not_ready');
  const repairRoostDispatchPointer = async (
    current: PendingInputRecoveryTarget,
  ) => {
    if (current.latestUserMsgId === inputId) return;
    if (!(await isNewerRoostPointer(state, current.latestUserMsgId, inputId))) {
      await state.markDispatch(state.id, inputId);
      check();
    }
  };
  const classifyLookup = async (
    lookup: Awaited<ReturnType<typeof state.roostReader.lookupUserTurnById>>,
    current: PendingInputRecoveryTarget,
  ): Promise<RetryPendingInputResult | undefined> => {
    if (lookup.status === 'pending_upload') {
      return { state: 'pending' };
    }
    if (lookup.status !== 'confirmed') return undefined;
    const turn = lookup.turn as Record<string, any>;
    const knownHistory = (state.roostWindow?.turns ??
      state.roostMetadata ??
      []) as Record<string, any>[];
    if (
      ['handled', 'failed', 'canceled'].includes(turn.status) ||
      knownHistory.some(
        (item) => item.role === 'assistant' && item.userTurnId === inputId,
      )
    ) {
      state.pendingRoostDispatches?.delete(inputId);
      state.uncertainIds.delete(inputId);
      return { state: 'settled' };
    }
    if (['pending', 'seen'].includes(turn.status)) {
      await repairRoostDispatchPointer(current);
    }
    state.pendingRoostDispatches?.delete(inputId);
    state.uncertainIds.delete(inputId);
    return { state: 'accepted' };
  };
  const initialLookup = await raceWithAbort(
    signal,
    state.roostReader.lookupUserTurnById(inputId),
  );
  const currentAfterRead = check();
  if (currentAfterRead.missingHistory) {
    state.pendingRoostDispatches?.delete(inputId);
    state.uncertainIds.delete(inputId);
    return { state: 'terminal' };
  }
  const initialOutcome = await classifyLookup(initialLookup, currentAfterRead);
  if (initialOutcome) return initialOutcome;
  // Check control stream mq for queued Roost sends before declaring not_saved.
  const releaseDoc = holdDoc(state);
  try {
    const remote = await syncRemoteSessionDoc(state, signal, () => {
      check();
    });
    try {
      const currentAfterSync = check();
      if (currentAfterSync.missingHistory) {
        state.pendingRoostDispatches?.delete(inputId);
        state.uncertainIds.delete(inputId);
        return { state: 'terminal' };
      }
      const mq = remote.getMovableList('mq').toJSON() as Record<string, any>[];
      const queuedItem = mq.find(
        (item) =>
          item.userTurnId === inputId ||
          item.id === inputId ||
          item.cid === inputId,
      );
      if (queuedItem) {
        if (queuedItem.userId && queuedItem.userId !== target.userId)
          throw new Error('input_owner_changed');
        mergeConfirmedRemote(state, remote);
        await state.markDispatch(state.id, inputId, true);
        state.pendingRoostDispatches?.delete(inputId);
        state.uncertainIds.delete(inputId);
        return { state: 'queued' };
      }
    } finally {
      remote.free();
    }
  } finally {
    releaseDoc();
  }
  // Re-check Roost :sh: after seeing mq empty to close any concurrent daemon mq -> :sh: promotion race.
  const finalLookup = await raceWithAbort(
    signal,
    state.roostReader.lookupUserTurnById(inputId),
  );
  const currentAfterFinal = check();
  if (currentAfterFinal.missingHistory) {
    state.pendingRoostDispatches?.delete(inputId);
    state.uncertainIds.delete(inputId);
    return { state: 'terminal' };
  }
  const finalOutcome = await classifyLookup(finalLookup, currentAfterFinal);
  if (finalOutcome) return finalOutcome;
  state.pendingRoostDispatches?.delete(inputId);
  state.uncertainIds.delete(inputId);
  return { state: 'not_saved' };
}

/** Reconcile an explicit user request; never replay the original history write. */
async function recoverLoroInput(
  state: SessionState,
  inputId: string,
  resolve: () => PendingInputRecoveryTarget,
  cancelled: AbortSignal,
): Promise<RetryPendingInputResult> {
  const target = resolve();
  if (target.missingHistory) {
    state.uncertainIds.delete(inputId);
    state.uncertainConfirmSeq.delete(inputId);
    uncertain.delete(inputId);
    return { state: 'terminal' };
  }
  const syncSignal = AbortSignal.any([
    state.controller.signal,
    cancelled,
    AbortSignal.timeout(RECOVER_SYNC_TIMEOUT_MS),
  ]);
  const check = (signal: AbortSignal) => {
    signal.throwIfAborted();
    if (sessions.get(state.id) !== state || !targetIsCurrent(state))
      throw new Error('workspace_changed');
    const current = resolve();
    if (
      current.machineId !== target.machineId ||
      current.userId !== target.userId
    )
      throw new Error('workspace_changed');
    return current;
  };
  const releaseDoc = holdDoc(state);
  try {
    const remote = await syncRemoteSessionDoc(state, syncSignal, () => {
      check(syncSignal);
    });
    try {
      const latestMeta = check(syncSignal);
      if (latestMeta.missingHistory) {
        state.uncertainIds.delete(inputId);
        uncertain.delete(inputId);
        return { state: 'terminal' };
      }
      const remoteHistory = remote.getList('history');
      const latest = latestMeta.latestUserMsgId;
      let entryIndex = -1;
      let latestIndex = -1;
      let hasAssistantReply = false;
      for (let i = 0; i < remoteHistory.length; i += 1) {
        const raw = remoteHistory.get(i);
        const role = readString(readField(raw, 'role'));
        if (role === 'user') {
          const rowId = readString(readField(raw, 'id'));
          if (entryIndex < 0 && rowId === inputId) entryIndex = i;
          if (latest && latestIndex < 0 && rowId === latest) latestIndex = i;
        } else if (
          !hasAssistantReply &&
          role === 'assistant' &&
          readString(readField(raw, 'userTurnId')) === inputId
        ) {
          hasAssistantReply = true;
        }
      }
      const rawEntry =
        entryIndex >= 0 ? remoteHistory.get(entryIndex) : undefined;
      let entry: Record<string, any> | undefined;
      if (rawEntry instanceof LoroMap) {
        entry = rawEntry.toJSON() as Record<string, any>;
      } else if (rawEntry && typeof rawEntry === 'object') {
        entry = rawEntry as Record<string, any>;
      }
      const mq = remote.getMovableList('mq').toJSON() as Record<string, any>[];
      const queuedItem = mq.find(
        (item) =>
          item.userTurnId === inputId ||
          item.id === inputId ||
          item.cid === inputId,
      );
      if (!entry && !queuedItem) {
        // Authoritative upToDate server read proved the original write never landed.
        state.uncertainIds.delete(inputId);
        uncertain.delete(inputId);
        return { state: 'not_saved' };
      }
      if (!entry && queuedItem) {
        if (queuedItem.userId && queuedItem.userId !== target.userId)
          throw new Error('input_owner_changed');
        mergeConfirmedRemote(state, remote);
        await state.markDispatch(state.id, inputId, true);
        state.uncertainIds.delete(inputId);
        uncertain.delete(inputId);
        return { state: 'queued' };
      }
      if (entry!.userId !== target.userId)
        throw new Error('input_owner_changed');
      mergeConfirmedRemote(state, remote);
      if (
        ['handled', 'failed', 'canceled'].includes(entry!.status) ||
        hasAssistantReply
      ) {
        state.uncertainIds.delete(inputId);
        uncertain.delete(inputId);
        return { state: 'settled' };
      }
      if (entry!.status === 'processing') {
        state.uncertainIds.delete(inputId);
        uncertain.delete(inputId);
        return { state: 'accepted' };
      }
      if (queuedItem) {
        await state.markDispatch(state.id, inputId, true);
        state.uncertainIds.delete(inputId);
        uncertain.delete(inputId);
        return { state: 'queued' };
      }
      if (
        !['pending', 'seen'].includes(entry!.status) ||
        entry!.inputConfig?._lodyDeliveryKind === 'steer'
      )
        throw new Error('input_not_recoverable');
      if (!entry!.inputConfig || typeof entry!.timestamp !== 'string')
        throw new Error('input_not_recoverable');
      // Repair :meta.latestUserMsgId unless a newer user turn already owns it (web activateUserTurn).
      let pointerReady = latest === inputId || latestIndex > entryIndex;
      let markError: unknown;
      if (!pointerReady) {
        try {
          await state.markDispatch(state.id, inputId);
          pointerReady = true;
        } catch (error) {
          markError = error;
        }
      }
      const rpcSignal = AbortSignal.any([
        state.controller.signal,
        cancelled,
        AbortSignal.timeout(RECOVER_RPC_TIMEOUT_MS),
      ]);
      const currentBeforeRpc = check(rpcSignal);
      if (currentBeforeRpc.missingHistory) {
        state.uncertainIds.delete(inputId);
        uncertain.delete(inputId);
        return { state: 'terminal' };
      }
      try {
        const reply = await raceWithAbort(
          rpcSignal,
          machineRpc(
            state.workspace,
            target.machineId,
            'session/dispatch-turn',
            {
              sessionId: state.id,
              userTurnId: inputId,
              userId: target.userId,
              timestamp: entry!.timestamp,
              inputConfig: entry!.inputConfig,
            },
            async () => {
              check(rpcSignal);
              const grant = await sessionGrant(state);
              check(rpcSignal);
              return grant;
            },
            rpcSignal,
            undefined,
            RECOVER_RPC_TIMEOUT_MS,
          ),
        );
        check(rpcSignal);
        const result = reply.result as
          { accepted?: boolean; disposition?: string } | undefined;
        if (result?.accepted) {
          markRpcDelivered(state, inputId);
          state.uncertainIds.delete(inputId);
          uncertain.delete(inputId);
          return {
            state:
              result.disposition === 'already-terminal'
                ? 'settled'
                : 'accepted',
          };
        }
        if (pointerReady) {
          state.uncertainIds.delete(inputId);
          uncertain.delete(inputId);
          return { state: 'accepted' };
        }
        throw new Error('dispatch_unconfirmed');
      } catch (error) {
        if (
          cancelled.aborted ||
          state.controller.signal.aborted ||
          (error instanceof Error && error.message === 'workspace_changed')
        )
          throw error;
        if (pointerReady) {
          state.uncertainIds.delete(inputId);
          uncertain.delete(inputId);
          return { state: 'accepted' };
        }
        throw error ?? markError ?? new Error('dispatch_unconfirmed');
      }
    } finally {
      remote.free();
    }
  } finally {
    releaseDoc();
  }
}

/** User turns in a Loro transcript's first window and in each older page. */
const HISTORY_PAGE_TURNS = 6;
/** UTF-8 budget per envelope; the iOS host replaces envelopes above 12 MiB with an overflow marker. */
const ENVELOPE_BUDGET_BYTES = 8 * 1024 * 1024;
const entryField = (entry: unknown, key: string) =>
  entry instanceof LoroMap ? entry.get(key) : (entry as any)?.[key];
/** Index of the `turns`-th user entry before `end`, or 0 when fewer exist. */
function pageStart(history: LoroList, end: number, turns: number) {
  let seen = 0;
  for (let i = end - 1; i > 0; i--)
    if (entryField(history.get(i), 'role') === 'user' && ++seen === turns)
      return i;
  return 0;
}
function userTurnsFrom(history: LoroList, start: number) {
  let count = 0;
  for (let i = start; i < history.length; i++)
    if (entryField(history.get(i), 'role') === 'user') count += 1;
  return count;
}
/**
 * Loro sessions keep the whole document locally, but only a window of the
 * transcript crosses to the host. The window starts at a user entry, follows
 * new entries and grows backwards only on an explicit older-history request.
 */
function loroWindowStart(state: SessionState, history: LoroList) {
  if (state.historyAnchor === null) return 0;
  if (state.historyAnchor !== undefined)
    for (let i = history.length - 1; i >= 0; i--)
      if (entryField(history.get(i), 'id') === state.historyAnchor) return i;
  const latest = pageStart(history, history.length, HISTORY_PAGE_TURNS);
  const resumed =
    state.resumeHistoryStart !== undefined
      ? Math.min(
          Math.max(0, Math.trunc(state.resumeHistoryStart)),
          history.length,
        )
      : undefined;
  const start =
    state.ready && resumed !== undefined && resumed < latest
      ? pageStart(history, resumed + 1, 1)
      : latest;
  const anchor = entryField(history.get(start), 'id');
  // An empty or still-bootstrapping replica must not fix the window at 0.
  if (state.ready && history.length) {
    state.historyAnchor =
      start === 0 ? null : typeof anchor === 'string' ? anchor : undefined;
    state.resumeHistoryStart = undefined;
  }
  return start;
}

function isRoostHistorySuperseded(error: unknown): boolean {
  return (
    error instanceof Error &&
    (error.message === 'history_observation_superseded' ||
      error.message === 'Roost history observation was superseded' ||
      error.message === 'Roost cached page cursor needs rebasing' ||
      error.message === 'Roost history source changed')
  );
}

export async function loadOlderSession(sessionId: string) {
  const state = sessions.get(sessionId);
  if (!state || !targetIsCurrent(state)) throw new Error('session_not_ready');
  if (state.target?.backend !== 'roost') {
    const history = state.doc.getList('history');
    const start = loroWindowStart(state, history);
    if (start === 0 || state.historyClipped) return;
    const next = pageStart(history, start, HISTORY_PAGE_TURNS);
    const anchor = entryField(history.get(next), 'id');
    state.historyAnchor =
      next === 0 ? null : typeof anchor === 'string' ? anchor : null;
    scheduleEmit(state, state.status);
    return;
  }
  if (!state.roostReader || !state.roostWindow?.cursor || state.roostLoading)
    return;
  state.roostLoading = true;
  scheduleEmit(state, state.status);
  try {
    await queueRoostRead(state, async () => {
      if (!state.roostWindow?.cursor) return;
      const next = await state.roostReader!.older(state.roostWindow);
      if (sessions.get(sessionId) !== state || !targetIsCurrent(state)) return;
      installHistory(state, next);
      if (!next.hasMore)
        state.roostMetadata = next.turns.map((turn) => ({ ...turn }));
    });
  } catch (error) {
    // The active reader will refresh the window after a source change.
    if (!isRoostHistorySuperseded(error)) throw error;
  } finally {
    state.roostLoading = false;
    if (sessions.get(sessionId) === state) scheduleEmit(state, state.status);
  }
}
function traceCode(value: unknown) {
  const pattern = /^[a-z][a-z0-9_]{0,47}$/;
  if (typeof value === 'string') return pattern.test(value) ? value : undefined;
  if (!(value instanceof Error)) return undefined;
  if (pattern.test(value.message)) return value.message;
  return value.name
    .toLowerCase()
    .replace(/[^a-z0-9_]/g, '_')
    .slice(0, 48);
}
/**
 * Sends that never move the dispatch pointer (a guide, an edit and resend)
 * still count as sending a message: the runtime clears Later / Settled then.
 * Dispatches report through `markDispatch` instead.
 */
let sendObserver: (sessionId: string) => void = () => {};
export function setSessionSendObserver(observer: typeof sendObserver) {
  sendObserver = observer;
}
let traceSink: (event: SessionTrace) => void = () => {};
export function setSessionTraceSink(sink: typeof traceSink) {
  traceSink = sink;
}
function trace(
  state: SessionState,
  event: SessionTrace['event'],
  fields: Omit<SessionTrace, 'sessionId' | 'event'> = {},
) {
  traceSink({ sessionId: state.id, event, ...fields });
}
async function readAttempt<T>(
  state: SessionState,
  stage: ReadStage,
  read: () => Promise<T>,
) {
  const attempt = { stage, startedAt: Date.now() };
  state.read = attempt;
  try {
    const result = await read();
    const ageMs = Date.now() - attempt.startedAt;
    if (ageMs > readLimit[stage] + stallGrace)
      trace(state, 'slow', { stage, ageMs, attempts: state.readFailures + 1 });
    state.readFailures = 0;
    return result;
  } catch (error) {
    if (!state.controller.signal.aborted) {
      state.readFailures += 1;
      trace(state, 'retry', {
        stage,
        code: traceCode(error),
        ageMs: Date.now() - attempt.startedAt,
        attempts: state.readFailures,
      });
    }
    throw error;
  } finally {
    if (state.read === attempt) state.read = undefined;
  }
}
export function traceStalledReads(now = Date.now()) {
  for (const state of sessions.values()) {
    const read = state.read;
    if (!read || read.stalled) continue;
    const ageMs = now - read.startedAt;
    if (ageMs < readLimit[read.stage] + stallGrace) continue;
    read.stalled = true;
    trace(state, 'stalled', { stage: read.stage, ageMs, status: state.status });
  }
}
export function traceSessionResume() {
  const state = active;
  if (!state) return;
  const read = state.read;
  trace(state, 'resume', {
    status: state.status,
    ...(read ? { stage: read.stage, ageMs: Date.now() - read.startedAt } : {}),
  });
}
function signalOf(state: SessionState, status: string) {
  const history = historyList(state);
  let finished = 0;
  for (let i = 0; i < history.length; i++) {
    const entry = history.get(i);
    if (
      (entry instanceof LoroMap
        ? entry.get('finished')
        : (entry as any)?.finished) === true
    )
      finished++;
  }
  const awaiting = state.doc.getMap('session').get('awaitingUserSince') != null;
  const live = JSON.stringify(resolveLiveStatus(state) ?? null);
  const historySync = state.historySync;
  const syncSignal = historySync
    ? `${historySync.phase}:${Number(Boolean(historySync.writeBlocked))}:${historySync.httpStatus ?? ''}`
    : '';
  const roostUnsentCount =
    (state.roostUnsentPermissions?.size ?? 0) +
    (state.roostUnsentNotices?.size ?? 0);
  const rpcDeliveredSeq = state.rpcDeliveredSeq ?? 0;
  return `${status}|${awaiting}|${finished}|${sessionControlsReady(state)}|${sessionSendReady(state)}|${live}|${syncSignal}|${roostUnsentCount}|${rpcDeliveredSeq}`;
}
function backgroundStatus(
  state: SessionState,
  reply: { finished?: boolean } | undefined,
) {
  if (state.status === 'offline') return 'failed';
  if (state.status !== 'live') return 'syncing';
  if (!reply) return 'sent';
  if (reply.finished === true) return 'completed';
  if (state.doc.getMap('session').get('awaitingUserSince') != null)
    return 'waiting';
  return 'receiving';
}
/** The newest reply to `turnId`, read field by field from the end of history. */
function latestReply(state: SessionState, turnId: string) {
  const history = state.doc.getList('history');
  for (let i = history.length - 1; i >= 0; i--) {
    const entry = history.get(i);
    const get = (key: string) =>
      entry instanceof LoroMap
        ? plainField(entry.get(key))
        : (entry as any)?.[key];
    if (get('role') === 'assistant' && get('userTurnId') === turnId)
      return { finished: get('finished') };
  }
  return undefined;
}
function plainField(value: unknown): any {
  if (value instanceof LoroText) return value.toString();
  return value instanceof LoroMap || value instanceof LoroList
    ? value.toJSON()
    : value;
}
function backgroundProgress(state: SessionState) {
  const work = state.backgroundWork;
  if (!work || work.guide) return undefined;
  const history = historyList(state);
  let reply: { finished?: boolean } | undefined;
  for (let i = history.length - 1; i >= 0; i -= 1) {
    const entry = history.get(i);
    if (
      readString(readField(entry, 'role')) === 'assistant' &&
      readString(readField(entry, 'userTurnId')) === work.turnId
    ) {
      const finishedRaw = readField(entry, 'finished');
      reply = {
        finished: typeof finishedRaw === 'boolean' ? finishedRaw : undefined,
      };
      break;
    }
  }
  const status = backgroundStatus(state, reply);
  if (['completed', 'waiting', 'failed'].includes(status))
    state.backgroundWork = undefined;
  return { id: work.id, state: status } as const;
}
type QuotaProjection = Pick<
  SessionUsage,
  'context' | 'quota' | 'quotaEligible' | 'modelId' | 'modelLabel'
>;
let readUsage: (
  sessionId: string,
  modelId?: string,
) => QuotaProjection = () => ({
  context: null,
  quota: null,
  quotaEligible: false,
});
let readLiveStatus: (
  sessionId: string,
  fallback?: LiveSessionStatus,
) => LiveSessionStatus | undefined = (_sessionId, fallback) =>
  fallback?.type === 'initializing' ? fallback : undefined;
export function setSessionLiveStatusReader(read: typeof readLiveStatus) {
  readLiveStatus = read;
}
function resolveLiveStatus(state: SessionState): LiveSessionStatus | undefined {
  const durable = parseLiveSessionStatus(
    state.doc.getMap('session').get('status'),
  );
  return readLiveStatus(state.id, durable);
}
export function refreshSessionLiveStatus() {
  for (const state of sessions.values()) {
    const serialized = JSON.stringify(resolveLiveStatus(state) ?? null);
    if (serialized !== state.lastLiveStatus) flush(state);
  }
}
export function setSessionUsageReader(read: typeof readUsage) {
  readUsage = read;
}
/** Catalog updates (quota and context occupancy) reuse retained session owners; no new stream or timer. */
export function refreshSessionUsage() {
  for (const state of sessions.values()) {
    const modelId = resolveSessionComposerState({
      history:
        state.target?.backend === 'roost'
          ? state.roostWindow?.turns
          : getHistoryIndex(state.doc).getRows(),
      historyMetadata: state.roostMetadata,
      messageQueue: state.doc.getMovableList('mq').toJSON() as any[],
      acpRuntimeConfig: state.doc.getMap('acpRuntimeConfig').toJSON(),
    }).composer?.modelId;
    const usage = JSON.stringify(readUsage(state.id, modelId));
    if (usage !== state.lastUsage) flush(state);
  }
}
function flush(state: SessionState) {
  clearTimeout(state.pending);
  state.pending = undefined;
  state.firstQueuedAt = 0;
  if (sessions.get(state.id) !== state || !targetIsCurrent(state)) return;
  const loro = state.target?.backend !== 'roost';
  const history = state.doc.getList('history');
  let start = loro ? loroWindowStart(state, history) : 0;
  const pendingOutcomes = new Map<string, Record<string, unknown>>(
    [...state.unsent].map(([key, pending]) => [key, pending.outcome]),
  );
  if (state.roostUnsentPermissions) {
    for (const [key, outcome] of state.roostUnsentPermissions) {
      pendingOutcomes.set(key, outcome);
    }
  }
  if (state.roostUnsentNotices) {
    for (const [key, patch] of state.roostUnsentNotices) {
      pendingOutcomes.set(key, patch);
    }
  }
  const project = () =>
    projectSession(
      state.doc,
      state.status,
      state.reason,
      pendingOutcomes,
      state.steerReceipts,
      state.roostWindow?.turns,
      state.roostMetadata,
      start,
      state.rpcDeliveredTurns,
    );
  state.historyClipped = false;
  let snapshot = project();
  // The composer comes from the whole history, so every window shares this catalog usage.
  const quota = readUsage(state.id, snapshot.composer?.modelId);
  state.lastUsage = JSON.stringify(quota);
  const liveStatus = resolveLiveStatus(state);
  state.lastLiveStatus = JSON.stringify(liveStatus ?? null);
  const finish = (next: typeof snapshot) => {
    if (next.usage) next.usage = { ...next.usage, ...quota };
    if (liveStatus) next.liveStatus = liveStatus;
    else delete next.liveStatus;
    if (loro) next.historyHasMore = start > 0 && !state.historyClipped;
    return next;
  };
  snapshot = finish(snapshot);
  if (state.target?.backend === 'roost') {
    snapshot.controlReady = sessionControlsReady(state);
    snapshot.sendReady = sessionSendReady(state);
    snapshot.historyHasMore = state.roostWindow?.hasMore === true;
    snapshot.historyLoading = state.roostLoading === true;
    snapshot.historySync = state.historySync;
    if (state.roostMetadata)
      snapshot.billableTurnCount = billableTurnCount({
        history: state.roostMetadata,
        mq: state.doc.getMovableList('mq').toJSON(),
      });
    else delete snapshot.billableTurnCount;
  }
  let session = JSON.stringify(snapshot);
  // A window of long turns can still exceed the host limit: keep the newest
  // half of its turns until it fits or one turn remains. Older history then
  // stays unavailable, because loading it would exceed the limit again.
  while (loro && envelopeBytes(session) > ENVELOPE_BUDGET_BYTES) {
    const turns = userTurnsFrom(history, start);
    if (turns <= 1) break;
    start = pageStart(history, history.length, Math.ceil(turns / 2));
    state.historyClipped = true;
    snapshot = finish(project());
    session = JSON.stringify(snapshot);
  }
  const roostAnchorId = state.roostWindow?.turns[0]?.id;
  let resumePosition:
    { historyStart: number } | { historyAnchorId: string } | undefined;
  if (
    active === state &&
    snapshot.entries.length > 0 &&
    (state.status === 'live' || snapshot.controlReady)
  ) {
    if (loro) {
      resumePosition = { historyStart: start };
    } else if (roostAnchorId) {
      resumePosition = { historyAnchorId: roostAnchorId };
    }
  }
  state.emit({
    type: active === state ? 'session' : 'sessionCache',
    sessionId: state.id,
    synced: state.status === 'live',
    ...resumePosition,
    backgroundWork: backgroundProgress(state),
    session,
  });
}
const encoder = new TextEncoder();
/** A UTF-16 code unit encodes to at most three UTF-8 bytes. */
const envelopeBytes = (json: string) =>
  json.length * 3 <= ENVELOPE_BUDGET_BYTES
    ? json.length
    : encoder.encode(json).length;
function isWorking(state: SessionState) {
  if (state.doc.getMovableList('mq').length) return true;
  const history = historyList(state);
  let replied = false;
  let latestUser = true;
  for (let i = history.length - 1; i >= 0; i--) {
    const entry = history.get(i);
    const get = (key: string) =>
      entry instanceof LoroMap ? entry.get(key) : (entry as any)?.[key];
    if (get('role') === 'assistant') {
      if (!get('finished')) return true;
      replied = true;
    }
    if (get('role') === 'user' && latestUser) {
      // A submitted turn is working before its first assistant event arrives.
      if (
        !replied &&
        ['pending', 'seen', 'processing', 'pending_apply'].includes(
          get('status'),
        )
      )
        return true;
      latestUser = false;
    }
  }
  return false;
}
function scheduleEmit(state: SessionState, status: string, reason?: string) {
  if (status !== state.status && sessions.get(state.id) === state)
    trace(state, 'status', { status, code: traceCode(reason) });
  state.status = status;
  state.reason = reason;
  if (sessions.get(state.id) !== state) return;
  if (state.ready) {
    const working = isWorking(state);
    if (working && state.working !== true) {
      sessions.delete(state.id);
      sessions.set(state.id, state);
    }
    state.working = working;
    trimSessions();
    if (sessions.get(state.id) !== state) return;
  }
  clearTimeout(state.pending);
  const now = Date.now();
  const foreground = active === state;
  const signal = foreground ? signalOf(state, status) : '';
  const maxDelay = foreground ? 200 : 1000;
  if (
    (foreground && signal !== state.lastSignal) ||
    (state.firstQueuedAt && now - state.firstQueuedAt >= maxDelay)
  ) {
    state.lastSignal = signal;
    flush(state);
    return;
  }
  if (!state.firstQueuedAt) state.firstQueuedAt = now;
  state.pending = setTimeout(() => flush(state), foreground ? 100 : 1000);
}
function settleControls(state: SessionState, error?: Error) {
  const waiters = state.controlWaiters;
  state.controlWaiters = undefined;
  waiters?.forEach((waiter) => waiter(error));
}
function evict(state: SessionState) {
  settleControls(state, new Error('session_not_ready'));
  // Publish completion before retiring an idle replica's background allowance.
  if (state.ready) flush(state);
  if (state.backgroundWork) {
    state.emit({
      type: 'sessionCache',
      sessionId: state.id,
      backgroundWork: { id: state.backgroundWork.id, state: 'failed' },
    });
    state.backgroundWork = undefined;
  }
  clearTimeout(state.pending);
  clearPendingRoostDispatches(state);
  state.controller.abort();
  releaseProjection(state.doc);
  sessions.delete(state.id);
  retireDoc(state);
}
function hasInFlightSessionControlMutation(state: SessionState): boolean {
  return Boolean(
    state.inFlightEntryMutations?.size ||
    state.inFlightPermissions?.size ||
    state.inFlightNotices?.size,
  );
}

function settleBackgroundSessionAfterControlMutation(
  state: SessionState,
): void {
  if (
    state !== active &&
    sessions.get(state.id) === state &&
    !hasInFlightSessionControlMutation(state) &&
    !state.pendingRoostDispatches?.size
  ) {
    if (state.working === undefined && !reserved.has(state.id)) {
      evict(state);
      const notify = (active ?? sessions.values().next().value)?.emit;
      notify?.({
        type: 'sessionSubscriptions',
        ids: retainedSessionIds(),
        reserved: reservedSessionIds(),
      });
    }
    trimSessions();
  }
}

function trimSessions() {
  const before = sessions.size;
  const notify = (active ?? sessions.values().next().value)?.emit;
  const background: SessionState[] = [];
  for (const state of sessions.values()) {
    if (
      state === active ||
      reserved.has(state.id) ||
      state.pendingRoostDispatches?.size ||
      hasInFlightSessionControlMutation(state)
    )
      continue;
    if (state.working === false) evict(state);
    else if (state.working === true) background.push(state);
  }
  for (const state of background.slice(0, -MAX_BACKGROUND_SESSION_SYNCS))
    evict(state);
  if (sessions.size !== before)
    notify?.({
      type: 'sessionSubscriptions',
      ids: retainedSessionIds(),
      reserved: reservedSessionIds(),
    });
}
export function closeSession() {
  if (
    active?.working === undefined &&
    active &&
    !reserved.has(active.id) &&
    !active.pendingRoostDispatches?.size &&
    !hasInFlightSessionControlMutation(active)
  )
    evict(active);
  active = undefined;
  trimSessions();
}
export function releaseDeletedSessions(ids: string[]) {
  for (const id of ids) {
    reserved.delete(id);
    const state = sessions.get(id);
    if (active === state) active = undefined;
    if (state) evict(state);
  }
}
export function releaseReserve(id: string) {
  if (!reserved.delete(id)) return;
  const state = sessions.get(id);
  if (
    state &&
    state !== active &&
    state.working === undefined &&
    !state.pendingRoostDispatches?.size &&
    !hasInFlightSessionControlMutation(state)
  ) {
    evict(state);
    const afterEvict = sessions.size;
    trimSessions();
    if (sessions.size === afterEvict)
      state.emit({
        type: 'sessionSubscriptions',
        ids: retainedSessionIds(),
        reserved: reservedSessionIds(),
      });
    return;
  }
  if (state) {
    sessions.delete(id);
    sessions.set(id, state);
  }
  trimSessions();
}
export function stopSessions() {
  for (const state of sessions.values()) {
    settleControls(state, new Error('session_not_ready'));
    clearTimeout(state.pending);
    clearPendingRoostDispatches(state);
    state.controller.abort();
    retireDoc(state);
  }
  sessions.clear();
  reserved.clear();
  uncertain.clear();
  active = undefined;
}
// Turn ids whose append result was lost. This runtime never writes them again.
const uncertain = new Set<string>();
/** Replaces a replica that holds a write the hub never acknowledged with a fresh read. */
function resync(state: SessionState) {
  if (sessions.get(state.id) !== state) return;
  const foreground = active === state;
  let resumeHistoryStart = state.resumeHistoryStart;
  let resumeHistoryAnchorId = state.resumeHistoryAnchorId;
  if (state.target?.backend === 'roost') {
    resumeHistoryAnchorId =
      state.roostWindow?.turns[0]?.id ?? resumeHistoryAnchorId;
  } else if (state.historyAnchor !== undefined) {
    resumeHistoryStart = loroWindowStart(state, state.doc.getList('history'));
  }
  // The unacknowledged write must not be published as session history.
  state.ready = false;
  evict(state);
  if (foreground) active = undefined;
  void openSession(
    state.id,
    state.workspace,
    state.getGrant,
    state.emit,
    state.markDispatch,
    foreground,
    state.resolveTarget,
    resumeHistoryStart,
    resumeHistoryAnchorId,
    state.target,
    state.client,
  );
}
/**
 * Appends exactly once even when the request is sent twice: the hub drops a
 * repeat of one producer tuple, so the client may retry a lost acknowledgement.
 */
export const appendOnce = (
  client: StreamsClient,
  part: { contentType: string; body: Uint8Array | string },
) =>
  client.append({
    part,
    producer: { producerId: crypto.randomUUID(), epoch: 0, seq: 0 },
  });
/** A replica is taken as connected for this long after the hub answered it. */
export const REPLICA_FRESH_MS = 3000;
/**
 * Asks the hub before a write when the replica has not heard from it lately:
 * a route that died silently is found while nothing has been written yet.
 */
async function reachable(state: SessionState) {
  if (Date.now() - state.readAt < REPLICA_FRESH_MS) return true;
  const probe = await state.client.head({ signal: AbortSignal.timeout(5000) });
  if (probe.ok) {
    state.readAt = Date.now();
    return true;
  }
  // A stalled read would hold the replica until its own timeout; start it again.
  state.readController?.abort();
  return false;
}
/**
 * Issues a single coalesced post-attempt remote catch-up read so `confirmTurn`
 * settles only after remote bytes up to the stream tail have finished importing
 * into `state.doc` (never merely because SSE emitted `joined`).
 */
function ensureConfirmTurnCatchup(state: SessionState, requiredSeq: number) {
  if (state.lastCompletedReadSeq >= requiredSeq) return;
  if (state.confirmCatchup && state.confirmCatchup.seq >= requiredSeq) return;
  const catchupSeq = ++state.nextReadSeq;
  const catchupAbort = new AbortController();
  const catchupTimer = setTimeout(() => catchupAbort.abort(), 15_000);
  let run: Promise<void>;
  if (state.repo && !state.repo.destroyed()) {
    const repo = state.repo;
    run = repo.transport
      .syncDoc(`session-${state.id}`, state.doc, {
        signal: AbortSignal.any([state.controller.signal, catchupAbort.signal]),
      })
      .then((synced) => {
        if (sessions.get(state.id) !== state || !synced.ok) return;
        state.readAt = Date.now();
        state.lastCompletedReadSeq = Math.max(
          state.lastCompletedReadSeq,
          catchupSeq,
        );
        scheduleEmit(state, state.status);
      })
      .catch(() => {})
      .finally(() => {
        clearTimeout(catchupTimer);
        if (state.confirmCatchup?.promise === run) {
          state.confirmCatchup = undefined;
        }
      });
  } else {
    run = syncRemoteSessionDoc(
      state,
      AbortSignal.any([state.controller.signal, catchupAbort.signal]),
      () => {
        if (sessions.get(state.id) !== state)
          throw new Error('session_replaced');
      },
    )
      .then((remote) => {
        try {
          if (sessions.get(state.id) !== state) return;
          mergeConfirmedRemote(state, remote);
          state.readAt = Date.now();
          state.lastCompletedReadSeq = Math.max(
            state.lastCompletedReadSeq,
            catchupSeq,
          );
          scheduleEmit(state, state.status);
        } finally {
          remote.free();
        }
      })
      .catch(() => {})
      .finally(() => {
        clearTimeout(catchupTimer);
        if (state.confirmCatchup?.promise === run) {
          state.confirmCatchup = undefined;
        }
      });
  }
  state.confirmCatchup = { seq: catchupSeq, promise: run };
}

/**
 * Settles a turn whose send result was lost. A ready replica was read after
 * every write this runtime attempted, so a turn it lacks never reached the hub.
 */
export function confirmTurn(args: { sessionId: string; id: string }) {
  const state = sessions.get(args.sessionId);
  if (!state?.ready || state.sending) return { state: 'pending' as const };
  const raw = state.doc.toJSON();
  if (((raw.mq ?? []) as any[]).some((item) => item?.userTurnId === args.id)) {
    state.uncertainConfirmSeq.delete(args.id);
    return { state: 'queued' as const };
  }
  const history = (raw.history ?? []) as any[];
  const index = history.findIndex((entry) => entry?.id === args.id);
  const requiredSeq = state.uncertainConfirmSeq.get(args.id);
  if (index >= 0) {
    // Only the newest turn, still untouched by the machine, may need its pointer.
    // Any client viewing the session marks it `seen`; only the machine moves it on.
    const undispatched =
      ['pending', 'seen'].includes(history[index].status) &&
      !history
        .slice(index + 1)
        .some((entry) => entry?.role === 'user' || entry?.role === 'assistant');
    if (!undispatched) {
      state.uncertainConfirmSeq.delete(args.id);
      return { state: 'uploaded' as const, undispatched: false };
    }
    if (requiredSeq !== undefined && state.lastCompletedReadSeq < requiredSeq) {
      ensureConfirmTurnCatchup(state, requiredSeq);
      return { state: 'pending' as const };
    }
    state.uncertainConfirmSeq.delete(args.id);
    return { state: 'uploaded' as const, undispatched: true };
  }
  if (requiredSeq !== undefined && state.lastCompletedReadSeq < requiredSeq) {
    ensureConfirmTurnCatchup(state, requiredSeq);
    return { state: 'pending' as const };
  }
  state.uncertainConfirmSeq.delete(args.id);
  // A late copy of the lost write must never share an id with the retry.
  return { state: 'absent' as const, retryId: crypto.randomUUID() };
}
export function unpack(bytes: Uint8Array) {
  return bytes[0] === 0x28 &&
    bytes[1] === 0xb5 &&
    bytes[2] === 0x2f &&
    bytes[3] === 0xfd
    ? decompress(bytes)
    : bytes;
}
const SESSION_IMPORT_SLICE_MS = 12;

function createImportSlice(
  signal: AbortSignal,
  sliceMs = SESSION_IMPORT_SLICE_MS,
) {
  let started = performance.now();
  return {
    reset() {
      started = performance.now();
    },
    shouldYield() {
      return performance.now() - started >= sliceMs;
    },
    async yieldNow() {
      signal.throwIfAborted();
      await new Promise<void>((resolve) => setTimeout(resolve, 0));
      signal.throwIfAborted();
      started = performance.now();
    },
  };
}

export function importUpdates(doc: LoroDoc, bytes: Uint8Array) {
  for (const frame of decodeFrames(bytes)) importSnapshotIntoDoc(doc, frame);
}
export async function importUpdatesYielding(
  doc: LoroDoc,
  bytes: Uint8Array,
  signal: AbortSignal,
  sliceMs = SESSION_IMPORT_SLICE_MS,
) {
  const slice = createImportSlice(signal, sliceMs);
  const frames = decodeFrames(bytes);
  for (let i = 0; i < frames.length; i += 1) {
    if (i > 0 && slice.shouldYield()) await slice.yieldNow();
    importSnapshotIntoDoc(doc, frames[i]);
  }
}
export async function clientFor(id: string, getGrant: () => Promise<Grant>) {
  const grant = await getGrant();
  return new StreamsClient({
    url: `${grant.gatewayBaseUrl.replace(/\/$/, '')}/ds/lody/${encodeURIComponent(id)}`,
    auth: async () => (await getGrant()).token,
    ...streamsWebSocketFor(getGrant, grant.gatewayBaseUrl, id),
    retry: { maxAttempts: 1 },
    // Keep writes within the native command budget; SDK 0.12+ defaults uploads to 60s.
    timeout: {
      connectTimeoutMs: 15000,
      uploadTimeoutMs: 15000,
      pollTimeoutMs: 35000,
    },
  });
}
export async function ensureSession(
  id: string,
  workspace: string,
  getGrant: () => Promise<Grant>,
  emit: (event: SessionRuntimeEvent) => void,
  markDispatch: (
    sessionId: string,
    turnId: string,
    queued?: boolean,
  ) => Promise<void>,
  resolveTarget?: ResolveSessionTarget,
  signal?: AbortSignal,
) {
  if ([...sessions.values()].some((state) => state.workspace !== workspace))
    stopSessions();
  reserved.add(id);
  const result = await openSession(
    id,
    workspace,
    getGrant,
    emit,
    markDispatch,
    false,
    resolveTarget,
  );
  const state = sessions.get(id);
  if (!state) throw new Error('session_not_ready');
  await waitForSessionControls(state, signal);
  return result;
}

async function waitForSessionControls(
  state: SessionState,
  signal?: AbortSignal,
) {
  signal?.throwIfAborted();
  state.controller.signal.throwIfAborted();
  if (sessionControlsReady(state)) return;
  await new Promise<void>((resolve, reject) => {
    const abort = () => done(signal!.reason ?? new Error('cancelled'));
    const done = (error?: Error) => {
      state.controlWaiters = state.controlWaiters?.filter(
        (item) => item !== done,
      );
      signal?.removeEventListener('abort', abort);
      if (error) reject(error);
      else resolve();
    };
    (state.controlWaiters ??= []).push(done);
    signal?.addEventListener('abort', abort, { once: true });
  });
}
export async function openSession(
  id: string,
  workspace: string,
  getGrant: () => Promise<Grant>,
  emit: (event: SessionRuntimeEvent) => void,
  markDispatch: (
    sessionId: string,
    turnId: string,
    queued?: boolean,
  ) => Promise<void>,
  activate = true,
  resolveTarget?: ResolveSessionTarget,
  resumeHistoryStart?: number,
  resumeHistoryAnchorId?: string,
  initialTarget?: SessionTarget,
  initialClient?: StreamsClient,
) {
  if ([...sessions.values()].some((state) => state.workspace !== workspace))
    stopSessions();
  const existing = sessions.get(id);
  if (
    activate &&
    active &&
    active !== existing &&
    active.working === undefined &&
    !reserved.has(active.id) &&
    !active.pendingRoostDispatches?.size
  )
    evict(active);
  if (existing && existing.status !== 'offline') {
    existing.emit = emit;
    if (resolveTarget) {
      existing.resolveTarget = resolveTarget;
      existing.scopeIsCurrent = resolveTarget.isCurrent;
    }
    if (activate) {
      if (!existing.ready && !existing.historyReadable) {
        existing.resumeHistoryStart ??= resumeHistoryStart;
        existing.resumeHistoryAnchorId ??= resumeHistoryAnchorId;
      }
      active = existing;
      sessions.delete(id);
      sessions.set(id, existing);
    }
    trimSessions();
    flush(existing);
    return 'watching';
  }
  if (existing) evict(existing);
  const controller = new AbortController();
  const state: SessionState = {
    id,
    workspace,
    target: initialTarget,
    resolveTarget,
    scopeIsCurrent: resolveTarget?.isCurrent,
    doc: new LoroDoc(),
    resumeHistoryStart,
    resumeHistoryAnchorId,
    client: initialClient ?? (undefined as unknown as StreamsClient),
    controller,
    readAt: 0,
    ready: false,
    sending: false,
    uncertainIds: new Set(),
    uncertainConfirmSeq: new Map(),
    nextReadSeq: 0,
    lastCompletedReadSeq: 0,
    status: 'syncing',
    firstQueuedAt: 0,
    lastSignal: '',
    unsent: new Map(),
    getGrant,
    markDispatch,
    emit,
    readFailures: 0,
    docHolders: 0,
  };
  if (activate) active = state;
  sessions.set(id, state);
  trimSessions();
  const event = (status: string, reason?: string) => {
    // A terminal read failure still needs a reopen even if the other reader
    // keeps receiving data or retrying.
    if (status === 'syncing' && state.status === 'offline') return;
    scheduleEmit(state, status, reason);
  };
  const retrying = (error: unknown) => {
    state.ready = false;
    event('syncing', error instanceof Error ? error.message : 'sync_failed');
  };
  const retryStream = (error: unknown) => {
    if (isWorkspaceRepoStorageError(error)) throw error;
    if (
      error instanceof Error &&
      (error.message === 'unauthorized' || error.message === 'forbidden')
    )
      (state.getGrant as { invalidate?: () => void }).invalidate?.();
    state.streamReady = false;
    retrying(error);
  };
  const retryHistory = (error: unknown) => {
    if (error instanceof RoostCloudHistoryRequestError && !error.retryable)
      throw error;
    state.historyReadable = false;
    state.historyReady = false;
    retrying(error);
  };
  const updateReadiness = () => {
    state.ready =
      state.status !== 'offline' &&
      state.streamReady === true &&
      (state.target?.backend !== 'roost' ||
        (state.historyReadable === true && state.historyReady === true));
    if (sessionControlsReady(state)) settleControls(state);
  };
  event('syncing');
  let tail: ReturnType<typeof createTailReader> | undefined;
  let repoSubscription:
    | Awaited<
        ReturnType<WorkspaceRepoSession['joinSessionDoc']>
      >['subscription']
    | undefined;
  let unsubRepoDoc: (() => void) | undefined;
  let unsubRepoStatus: (() => void) | undefined;
  let repoErrorGraceTimer: ReturnType<typeof setTimeout> | undefined;
  const clearRepoErrorGrace = () => {
    if (repoErrorGraceTimer !== undefined) {
      clearTimeout(repoErrorGraceTimer);
      repoErrorGraceTimer = undefined;
    }
  };
  let repoSession: WorkspaceRepoSession | undefined;
  const releaseSessionDoc = holdDoc(state);
  void (async () => {
    try {
      const slice = createImportSlice(controller.signal);
      let offset = '';
      let cursor: string | undefined;
      let upToDate = false;
      let size = 0;
      let hasImportedInBatch = false;
      const consumeSyncOrYield = (
        bytes: Uint8Array,
        snapshot = false,
      ): Promise<void> | undefined => {
        size += bytes.length;
        if (size > 32 * 1024 * 1024) throw new Error('session_limit');
        if (snapshot) {
          if (hasImportedInBatch && slice.shouldYield()) {
            return slice.yieldNow().then(() => {
              if (sessions.get(id) !== state) return;
              importSnapshotIntoDoc(state.doc, unpack(bytes));
              hasImportedInBatch = true;
              state.roostReader?.wake();
            });
          }
          importSnapshotIntoDoc(state.doc, unpack(bytes));
          hasImportedInBatch = true;
          state.roostReader?.wake();
          return undefined;
        }
        const frames = decodeFrames(bytes);
        for (let i = 0; i < frames.length; i += 1) {
          if (hasImportedInBatch && slice.shouldYield()) {
            return (async () => {
              await slice.yieldNow();
              if (sessions.get(id) !== state) return;
              for (let j = i; j < frames.length; j += 1) {
                if (j > i && slice.shouldYield()) {
                  await slice.yieldNow();
                  if (sessions.get(id) !== state) return;
                }
                state.doc.import(frames[j]);
                hasImportedInBatch = true;
              }
              state.roostReader?.wake();
            })();
          }
          state.doc.import(frames[i]);
          hasImportedInBatch = true;
        }
        state.roostReader?.wake();
        return undefined;
      };
      if (sessionWorkspaceRepoResolver) {
        const resolved = sessionWorkspaceRepoResolver(
          workspace,
          controller.signal,
        );
        const candidate =
          resolved && typeof (resolved as Promise<unknown>).then === 'function'
            ? await resolved
            : (resolved as WorkspaceRepoSession | undefined);
        if (
          candidate &&
          candidate.workspaceId === workspace &&
          !candidate.destroyed()
        ) {
          repoSession = candidate;
        }
        if (sessions.get(id) !== state || controller.signal.aborted) return;
      }
      let repoRoomLost: Promise<never> | undefined;
      let repoRoomLostError: Error | undefined;
      const attachRepoRoom = async (stage: 'bootstrap' | 'poll') => {
        const teardownRepoRoom = () => {
          clearRepoErrorGrace();
          unsubRepoDoc?.();
          unsubRepoDoc = undefined;
          unsubRepoStatus?.();
          unsubRepoStatus = undefined;
          repoSubscription?.unsubscribe();
          repoSubscription = undefined;
        };
        await retrySessionRead(
          controller.signal,
          () =>
            readAttempt(state, stage, async () => {
              teardownRepoRoom();
              try {
                const attachSeq = ++state.nextReadSeq;
                const joined = await raceWithAbort(
                  controller.signal,
                  repoSession!.joinSessionDoc(id),
                  (late) => late.subscription.unsubscribe(),
                );
                if (sessions.get(id) !== state || controller.signal.aborted) {
                  joined.subscription.unsubscribe();
                  throw new Error('cancelled');
                }
                if (state.doc !== joined.doc) {
                  const previousDoc = state.doc;
                  const previousOwnedByRepo = Boolean(state.repo);
                  state.doc = joined.doc;
                  state.repo = repoSession;
                  if (!previousOwnedByRepo) {
                    disposeProjection(previousDoc);
                    previousDoc.free();
                  }
                } else {
                  state.repo = repoSession;
                }
                repoSubscription = joined.subscription;
                state.client = await clientFor(`${workspace}:s:${id}`, () =>
                  sessionGrant(state),
                );
                controller.signal.throwIfAborted();
                let initialSynced = false;
                let rejectLost: ((error: Error) => void) | undefined;
                repoRoomLostError = undefined;
                repoRoomLost = new Promise<never>((_resolve, reject) => {
                  rejectLost = reject;
                });
                repoRoomLost.catch(() => {});
                const docRoomKey = `doc:session-${id}`;
                unsubRepoStatus = repoSubscription.onStatusChange((status) => {
                  if (controller.signal.aborted || sessions.get(id) !== state)
                    return;
                  if (status === 'joined') {
                    clearRepoErrorGrace();
                    repoSession?.clearRoomFailure?.(docRoomKey);
                    if (initialSynced) {
                      state.readAt = Date.now();
                      state.streamReady = true;
                      updateReadiness();
                      event(state.ready ? 'live' : 'syncing');
                      if (state.uncertainConfirmSeq.size > 0) {
                        const maxRequiredSeq = Math.max(
                          ...state.uncertainConfirmSeq.values(),
                        );
                        ensureConfirmTurnCatchup(state, maxRequiredSeq);
                      }
                    }
                  } else if (
                    status === 'reconnecting' ||
                    status === 'disconnected'
                  ) {
                    clearRepoErrorGrace();
                    if (status === 'reconnecting') {
                      repoSession?.wakeRoomAfterResume?.(docRoomKey);
                    }
                    state.streamReady = false;
                    state.ready = false;
                    event('syncing', status);
                    if (status === 'disconnected') {
                      const failure = repoSession?.getRoomFailure?.(docRoomKey);
                      const err =
                        failure?.kind === 'storage'
                          ? new WorkspaceRepoStorageError(
                              'repo_room_disconnected',
                              failure.error,
                              failure.code,
                            )
                          : new Error('repo_room_disconnected');
                      repoRoomLostError ??= err;
                      rejectLost?.(err);
                    }
                  } else if (status === 'error') {
                    // Allow non-terminal persistence degradation to self-heal
                    // back to 'joined' before tearing down the live session room.
                    if (repoErrorGraceTimer === undefined) {
                      repoErrorGraceTimer = setTimeout(() => {
                        repoErrorGraceTimer = undefined;
                        if (
                          controller.signal.aborted ||
                          sessions.get(id) !== state
                        )
                          return;
                        const failure =
                          repoSession?.getRoomFailure?.(docRoomKey);
                        if (failure?.kind === 'storage') {
                          const storageErr = new WorkspaceRepoStorageError(
                            'repo_room_persistence_error',
                            failure.error,
                            failure.code,
                          );
                          repoRoomLostError ??= storageErr;
                          rejectLost?.(storageErr);
                          return;
                        }
                        state.streamReady = false;
                        state.ready = false;
                        event('syncing', 'error');
                        (
                          state.getGrant as { invalidate?: () => void }
                        ).invalidate?.();
                        const err =
                          failure?.error instanceof Error
                            ? failure.error
                            : new Error('repo_room_error');
                        repoRoomLostError ??= err;
                        rejectLost?.(err);
                      }, 2_500);
                    }
                  }
                });
                const waited = await Promise.race([
                  repoSubscription.waitFor({
                    phase: 'caught-up',
                    signal: controller.signal,
                  }),
                  repoRoomLost,
                ]);
                if (
                  controller.signal.aborted ||
                  waited.status === 'aborted' ||
                  sessions.get(id) !== state
                ) {
                  throw new Error('cancelled');
                }
                if (waited.status !== 'complete') {
                  const failure = repoSession?.getRoomFailure?.(docRoomKey);
                  if (failure?.kind === 'storage') {
                    throw new WorkspaceRepoStorageError(
                      `repo_sync_${waited.status}`,
                      failure.error,
                      failure.code,
                    );
                  }
                  const rawErr = waited.error as
                    | {
                        streamsCode?: string;
                        code?: string;
                        retryAfterMs?: number;
                        message?: string;
                      }
                    | undefined;
                  throw streamErrorFrom({
                    code:
                      rawErr?.streamsCode ??
                      rawErr?.code ??
                      rawErr?.message ??
                      `repo_sync_${waited.status}`,
                    retryAfterMs: rawErr?.retryAfterMs,
                  });
                }
                initialSynced = true;
                state.readAt = Date.now();
                state.lastCompletedReadSeq = Math.max(
                  state.lastCompletedReadSeq,
                  attachSeq,
                );
              } catch (error) {
                teardownRepoRoom();
                throw error;
              }
            }),
          retryStream,
        );
        if (sessions.get(id) !== state || controller.signal.aborted) return;
        unsubRepoDoc = state.doc.subscribe(() => {
          if (controller.signal.aborted || sessions.get(id) !== state) return;
          state.readAt = Date.now();
          state.roostReader?.wake();
          if (state.streamReady) event(state.ready ? 'live' : 'syncing');
        });
      };
      if (repoSession) {
        const pendingUnload = pendingUnloads.get(repoSession)?.get(id);
        if (pendingUnload) {
          await raceWithAbort(controller.signal, pendingUnload);
          if (sessions.get(id) !== state || controller.signal.aborted) return;
        }
        try {
          await attachRepoRoom('bootstrap');
        } catch (error) {
          if (!isWorkspaceRepoStorageError(error)) throw error;
          const oldRepo = repoSession;
          const snapshot = state.doc.export({ mode: 'snapshot' });
          state.doc = LoroDoc.fromSnapshot(snapshot);
          state.repo = undefined;
          repoSession = undefined;
          void oldRepo.unloadSessionDoc(id);
        }
        if (sessions.get(id) !== state || controller.signal.aborted) return;
      }
      if (!repoSession) {
        const data = await retrySessionRead(
          controller.signal,
          () =>
            readAttempt(state, 'bootstrap', async () => {
              state.client = await clientFor(`${workspace}:s:${id}`, () =>
                sessionGrant(state),
              );
              controller.signal.throwIfAborted();
              const initial = await state.client.bootstrap({
                signal: controller.signal,
              });
              if (!initial.ok) throw streamErrorFrom(initial.result);
              return initial.result;
            }),
          retryStream,
        );
        if (sessions.get(id) !== state) return;
        state.readAt = Date.now();
        slice.reset();
        if (data.snapshotOffset !== '-1' && data.snapshot) {
          const pending = consumeSyncOrYield(data.snapshot.body, true);
          if (pending) await pending;
        }
        for (const part of data.updates) {
          if (sessions.get(id) !== state) return;
          const pending = consumeSyncOrYield(part.body);
          if (pending) await pending;
        }
        if (sessions.get(id) !== state) return;
        offset = data.nextOffset;
        cursor = data.cursor;
        upToDate = data.upToDate;
        let pages = 0;
        while (!upToDate && !controller.signal.aborted) {
          if (++pages > 100) throw new Error('session_limit');
          const next = await retrySessionRead(
            controller.signal,
            () =>
              readAttempt(state, 'catchup', async () => {
                const result = await state.client.readOnce({
                  offset,
                  cursor,
                  signal: controller.signal,
                });
                if (!result.ok) throw streamErrorFrom(result.result);
                return result;
              }),
            retryStream,
          );
          if (sessions.get(id) !== state) return;
          state.readAt = Date.now();
          if (next.result.payload) {
            const pending = consumeSyncOrYield(next.result.payload.body);
            if (pending) await pending;
          }
          if (sessions.get(id) !== state) return;
          if (next.result.nextOffset === offset && !next.result.upToDate)
            throw new Error('stalled_cursor');
          offset = next.result.nextOffset;
          cursor = next.result.cursor;
          upToDate = next.result.upToDate;
          if (next.result.closed) throw new Error('stream_closed');
        }
      }
      let target: SessionTarget | undefined = resolveTarget
        ? undefined
        : { backend: 'loro' };
      if (resolveTarget) {
        try {
          target = resolveTarget();
        } catch {
          /* Wait for authoritative metadata. */
        }
        if (
          !target &&
          targetIsCurrent(state) &&
          canUseLegacyHistory(
            state.doc,
            resolveTarget.legacyFallbackAllowed?.() ?? true,
          )
        )
          target = { backend: 'loro' };
        // The catalog watcher owns network retries. This lookup reads local metadata.
        if (!target)
          target = await retrySessionRead(
            controller.signal,
            async () => {
              const value = resolveTarget();
              if (!value) throw new Error('metadata_not_ready');
              return value;
            },
            (error) => {
              const reason =
                error instanceof Error ? error.message : 'sync_failed';
              if (reason !== state.reason) event('syncing', reason);
            },
            { fixedDelayMs: 250 },
          );
      }
      if (!target) throw new Error('metadata_not_ready');
      if (sessions.get(id) !== state) return;
      state.target = target;
      if (target.backend === 'roost') {
        let metadataController: AbortController | undefined;
        let metadataRefreshPending: 'patch' | 'full' | undefined;
        const resetMetadata = () => {
          metadataController?.abort();
          metadataController = undefined;
          metadataRefreshPending = undefined;
          state.roostMetadata = undefined;
        };
        const confirmHistory = () => {
          const phase = reader.syncStatus().phase;
          state.historyReady =
            phase === 'ready' ||
            (phase === 'syncing' && state.historyReadable === true);
          updateReadiness();
          event(state.ready ? 'live' : 'syncing');
        };
        const reader = createUpstreamRoostHistory({
          accountId: target.accountId,
          workspaceId: workspace,
          sessionId: id,
          getGrant: getGrant as MobileRoostGrant,
          signal: controller.signal,
          isCurrent: target.isCurrent,
          onHistorySync: (next) => {
            if (
              controller.signal.aborted ||
              sessions.get(id) !== state ||
              !targetIsCurrent(state)
            )
              return;
            state.historySync = next;
            state.historyReady =
              next.phase === 'ready' ||
              (next.phase === 'syncing' && state.historyReadable === true);
            updateReadiness();
            if (next.phase === 'refused') {
              state.historyReadable = false;
              state.ready = false;
              clearPendingRoostDispatches(state);
              event(
                'offline',
                next.httpStatus === 401 || next.httpStatus === 403
                  ? 'unauthorized'
                  : 'history_refused',
              );
              return;
            }
            if (next.phase === 'retrying') {
              retrying(new Error('history_sync_retrying'));
              return;
            }
            if (
              !next.writeBlocked &&
              (next.phase === 'ready' || next.phase === 'syncing') &&
              state.pendingRoostDispatches?.size
            ) {
              void drainPendingRoostDispatches(state);
            }
            if (
              !next.writeBlocked &&
              next.phase === 'ready' &&
              (state.roostUnsentPermissions?.size ||
                state.roostUnsentNotices?.size)
            ) {
              void reconcileRoostUnsentWrites(state);
            }
            event(
              state.ready ? 'live' : 'syncing',
              state.ready ? undefined : state.reason,
            );
          },
        });
        state.roostReader = reader;
        let window = await retrySessionRead(
          controller.signal,
          () => reader.latest(),
          retryHistory,
        );
        const anchorId = state.resumeHistoryAnchorId;
        if (anchorId) {
          try {
            window = await reader.restoreToAnchor(window, anchorId);
          } catch {
            controller.signal.throwIfAborted();
          }
        }
        state.resumeHistoryAnchorId = undefined;
        state.resumeHistoryStart = undefined;
        if (sessions.get(id) !== state || !targetIsCurrent(state)) return;
        installHistory(state, window);
        state.historyReadable = true;
        const refreshMetadata = (mode: 'patch' | 'full' = 'full') => {
          if (!state.roostWindow?.hasMore) {
            resetMetadata();
            state.roostMetadata = (state.roostWindow?.turns ?? []).map(
              (turn) => ({ ...turn }),
            );
            return;
          }
          if (mode === 'patch' && state.roostMetadata) {
            const patched = mergeRoostWindowIntoMetadata(
              state.roostMetadata,
              state.roostWindow.turns,
            );
            if (patched) {
              state.roostMetadata = patched;
              return;
            }
          }
          // Keep the current coherent result while catching up.
          // New history requests one follow-up without cancelling the current read.
          if (metadataController) {
            const nextPending =
              mode === 'full' && state.roostMetadata !== undefined
                ? 'full'
                : 'patch';
            metadataRefreshPending =
              metadataRefreshPending === 'full' ? 'full' : nextPending;
            return;
          }
          const request = new AbortController();
          metadataController = request;
          const signal = AbortSignal.any([controller.signal, request.signal]);
          void retrySessionRead(
            signal,
            () => reader.metadata(),
            () => {},
          )
            .then((metadata) => {
              if (
                sessions.get(id) !== state ||
                signal.aborted ||
                !targetIsCurrent(state) ||
                !state.roostWindow?.hasMore
              )
                return;
              const merged = mergeRoostWindowIntoMetadata(
                metadata,
                state.roostWindow.turns,
              );
              state.roostMetadata = merged ?? metadata;
              scheduleEmit(state, state.status);
            })
            .catch(() => {})
            .finally(() => {
              if (metadataController !== request) return;
              metadataController = undefined;
              if (!metadataRefreshPending || signal.aborted) return;
              const pendingMode = metadataRefreshPending;
              metadataRefreshPending = undefined;
              refreshMetadata(pendingMode);
            });
        };
        refreshMetadata('full');
        reader.consumeMetadataRefresh(
          state.roostMetadata,
          state.roostWindow?.turns,
        );
        confirmHistory();
        void (async () => {
          try {
            while (!controller.signal.aborted) {
              await retrySessionRead(
                controller.signal,
                () => reader.waitForChange(),
                retryHistory,
              );
              if (sessions.get(id) !== state) return;
              await retrySessionRead(
                controller.signal,
                () =>
                  queueRoostRead(state, async () => {
                    const currentAnchor = state.roostWindow?.turns[0]?.id;
                    const previousLength = state.roostWindow?.turns.length ?? 0;
                    let retained = await reader.refreshWindow(
                      state.roostWindow,
                    );
                    if (
                      currentAnchor &&
                      previousLength > retained.turns.length &&
                      retained.cursor
                    ) {
                      retained = await reader.restoreToAnchor(
                        retained,
                        currentAnchor,
                      );
                    }
                    if (sessions.get(id) !== state) return;
                    installHistory(state, retained);
                    window = retained;
                  }),
                retryHistory,
              );
              const metadataMode = reader.consumeMetadataRefresh(
                state.roostMetadata,
                state.roostWindow?.turns,
              );
              if (metadataMode !== 'none') refreshMetadata(metadataMode);
              state.historyReadable = true;
              confirmHistory();
            }
          } catch (error) {
            if (!controller.signal.aborted && sessions.get(id) === state) {
              state.historyReady = false;
              state.historyReadable = false;
              state.ready = false;
              settleControls(
                state,
                error instanceof Error ? error : new Error('history_failed'),
              );
              event(
                'offline',
                error instanceof Error ? error.message : 'history_failed',
              );
            }
          }
        })();
      }
      if (repoSession) {
        const aborted = new Promise<void>((resolve) => {
          if (controller.signal.aborted) resolve();
          else
            controller.signal.addEventListener('abort', () => resolve(), {
              once: true,
            });
        });
        let degradedToStreams = false;
        while (!controller.signal.aborted && sessions.get(id) === state) {
          let lostError = repoRoomLostError;
          if (!lostError) {
            state.streamReady = true;
            updateReadiness();
            event(state.ready ? 'live' : 'syncing');
            try {
              await (repoRoomLost
                ? Promise.race([aborted, repoRoomLost])
                : aborted);
              return;
            } catch (error) {
              if (controller.signal.aborted || sessions.get(id) !== state)
                return;
              lostError =
                error instanceof Error ? error : new Error('repo_room_error');
            }
          }
          if (isWorkspaceRepoStorageError(lostError)) {
            clearRepoErrorGrace();
            unsubRepoDoc?.();
            unsubRepoDoc = undefined;
            unsubRepoStatus?.();
            unsubRepoStatus = undefined;
            repoSubscription?.unsubscribe();
            repoSubscription = undefined;
            const snapshot = state.doc.export({ mode: 'snapshot' });
            const standaloneDoc = LoroDoc.fromSnapshot(snapshot);
            const oldRepo = repoSession;
            state.doc = standaloneDoc;
            state.repo = undefined;
            repoSession = undefined;
            void oldRepo.unloadSessionDoc(id);
            let degradedBootstrapSeq = 0;
            const bootstrapData = await retrySessionRead(
              controller.signal,
              () =>
                readAttempt(state, 'bootstrap', async () => {
                  degradedBootstrapSeq = ++state.nextReadSeq;
                  state.client = await clientFor(`${workspace}:s:${id}`, () =>
                    sessionGrant(state),
                  );
                  controller.signal.throwIfAborted();
                  const initial = await state.client.bootstrap({
                    signal: controller.signal,
                  });
                  if (!initial.ok) throw streamErrorFrom(initial.result);
                  return initial.result;
                }),
              retryStream,
            );
            if (sessions.get(id) !== state || controller.signal.aborted) return;
            slice.reset();
            if (
              bootstrapData.snapshotOffset !== '-1' &&
              bootstrapData.snapshot
            ) {
              const pending = consumeSyncOrYield(
                bootstrapData.snapshot.body,
                true,
              );
              if (pending) await pending;
            }
            for (const part of bootstrapData.updates) {
              if (sessions.get(id) !== state || controller.signal.aborted)
                return;
              const pending = consumeSyncOrYield(part.body);
              if (pending) await pending;
            }
            if (sessions.get(id) !== state || controller.signal.aborted) return;
            state.readAt = Date.now();
            if (bootstrapData.upToDate) {
              state.lastCompletedReadSeq = Math.max(
                state.lastCompletedReadSeq,
                degradedBootstrapSeq,
              );
            }
            offset = bootstrapData.nextOffset;
            cursor = bootstrapData.cursor;
            upToDate = bootstrapData.upToDate;
            degradedToStreams = true;
            break;
          }
          // Live room transitioned to terminal error/disconnected; tear down and
          // re-join through retrySessionRead so recovery does not stall forever.
          try {
            await attachRepoRoom('poll');
          } catch (error) {
            if (!isWorkspaceRepoStorageError(error)) throw error;
            repoRoomLostError =
              error instanceof Error
                ? error
                : new WorkspaceRepoStorageError('repo_storage_error', error);
          }
        }
        if (!degradedToStreams) return;
      }
      let pages = 0;
      let changed = true;
      // Without the build switch (or on lody-hub:) every read stays HTTP long-poll.
      let tailChecked = false;
      const tailReader = async () => {
        if (!tailChecked) {
          tailChecked = true;
          const ws = streamsWebSocket(
            state.getGrant,
            (await sessionGrant(state)).gatewayBaseUrl,
            workspace,
          );
          if (ws) tail = createTailReader(state.client, ws);
        }
        return tail;
      };
      while (!controller.signal.aborted) {
        if (upToDate) {
          state.syncedOffset = offset;
          state.syncedCursor = cursor;
          state.streamReady = true;
          updateReadiness();
          if (changed || state.status !== 'live')
            event(state.ready ? 'live' : 'syncing');
          changed = false;
          pages = 0;
        } else {
          if (!state.streamReady) event('syncing');
          if (++pages > 100) throw new Error('session_limit');
        }
        let livePoll = false;
        let readSeq = 0;
        let readIssuedAt = 0;
        const next = await retrySessionRead(
          controller.signal,
          () =>
            readAttempt(state, upToDate ? 'poll' : 'catchup', async () => {
              livePoll = upToDate && state.streamReady === true;
              readSeq = ++state.nextReadSeq;
              readIssuedAt = Date.now();
              const readController = new AbortController();
              state.readController = readController;
              const read = {
                offset,
                cursor,
                signal: AbortSignal.any([
                  controller.signal,
                  readController.signal,
                ]),
              };
              const activeTail =
                livePoll && streamsWebSocketEnabled
                  ? await tailReader()
                  : undefined;
              const result = activeTail
                ? await activeTail.read(read)
                : await state.client.readOnce({
                    ...read,
                    ...(livePoll ? { live: 'long-poll' as const } : {}),
                  });
              if (!result.ok && result.result.code === 'gone') return undefined;
              if (!result.ok) throw streamErrorFrom(result.result);
              return result;
            }),
          retryStream,
        );
        if (sessions.get(id) !== state) return;
        if (!next) {
          resync(state);
          return;
        }
        if (next.result.payload) {
          if (livePoll) {
            slice.reset();
            hasImportedInBatch = false;
          }
          const pending = consumeSyncOrYield(next.result.payload.body);
          if (pending) await pending;
          if (sessions.get(id) !== state) return;
          changed = true;
        }
        state.readAt = Date.now();
        if (next.result.upToDate) {
          state.lastCompletedReadSeq = Math.max(
            state.lastCompletedReadSeq,
            readSeq,
          );
        }
        if (next.result.nextOffset === offset && !next.result.upToDate)
          throw new Error('stalled_cursor');
        offset = next.result.nextOffset;
        cursor = next.result.cursor;
        upToDate = next.result.upToDate;
        if (next.result.closed) throw new Error('stream_closed');
        if (
          livePoll &&
          !next.result.payload?.body.length &&
          upToDate &&
          Date.now() - readIssuedAt < 1000
        ) {
          await pauseEmptyPoll(1000, controller.signal);
        }
      }
    } catch (error) {
      const failed = error instanceof Error ? error : new Error('sync_failed');
      settleControls(state, failed);
      if (controller.signal.aborted || sessions.get(id) !== state) return;
      state.streamReady = false;
      state.ready = false;
      event('offline', failed.message);
    } finally {
      clearRepoErrorGrace();
      unsubRepoDoc?.();
      unsubRepoStatus?.();
      repoSubscription?.unsubscribe();
      tail?.close();
      releaseSessionDoc();
    }
  })();
  return 'watching';
}
/** Only human-send entry points stamp provenance; imports and queue moves do not. */
function recordHumanInputReceipt(doc: LoroDoc, id: string, userId: string) {
  const trimmed = userId.trim();
  const receipts = doc.getMap('humanInputReceipts');
  const existing = receipts.get(id);
  if (existing instanceof LoroMap && existing.get('userId') === trimmed)
    return false;
  receipts.setContainer(id, new LoroMap()).set('userId', trimmed);
  return true;
}
function activeAssistantTurn<T extends Record<string, any>>(
  entries: readonly T[],
): T | undefined {
  for (let i = entries.length - 1; i >= 0; i--) {
    const entry = entries[i];
    if (!entry || entry.role !== 'assistant') continue;
    if (entry.finished === true || typeof entry.endedAt === 'number')
      return undefined;
    return entry;
  }
  return undefined;
}

export function appendUserTurn(
  doc: LoroDoc,
  id: string,
  text: string,
  userId: string,
  config: Record<string, any>,
  timestamp: string,
  status = 'pending',
  paMeta?: { paDelivery?: PaDeliveryState; paReplyTo?: PaReplyTo },
) {
  const history = doc.getList('history');
  const entry = history.pushContainer(new LoroMap());
  for (const [key, value] of Object.entries({
    id,
    role: 'user',
    userId,
    // Lody's `MessageAuthor`: a turn typed here is a person's, not an agent's.
    author: { v: 1, kind: 'human', userId },
    timestamp,
    status,
    read: false,
    finished: true,
    fileDiff: [],
    ...(paMeta?.paDelivery ? { paDelivery: paMeta.paDelivery } : {}),
    ...(paMeta?.paReplyTo ? { paReplyTo: paMeta.paReplyTo } : {}),
  }))
    entry.set(key, value);
  const items = entry.setContainer('items', new LoroList());
  for (const block of config.inputBlocks ?? [{ type: 'text', text }]) {
    const item = items.pushContainer(new LoroMap());
    for (const [key, value] of Object.entries(block)) {
      if (key === 'text')
        item.setContainer('text', new LoroText()).insert(0, String(value));
      else if (value !== undefined) item.set(key, value);
    }
  }
  const input = entry.setContainer('inputConfig', new LoroMap());
  for (const [key, value] of Object.entries(config))
    if (value !== undefined) input.set(key, value);
  doc.commit();
}
export function checkTurnQuota(args: {
  sessionId: string;
  billingEntitlement?: BillingEntitlement | null;
}): CheckTurnQuotaResult {
  const state = sessions.get(args.sessionId);
  if (!state || !sessionSendReady(state)) return { state: 'allowed' };
  let count: number | null;
  if (state.target?.backend === 'roost') {
    count = state.roostMetadata
      ? billableTurnCount({
          history: state.roostMetadata,
          mq: state.doc.getMovableList('mq').toJSON(),
        })
      : null;
  } else {
    count =
      getHistoryIndex(state.doc).userTurnCount +
      state.doc.getMovableList('mq').length;
  }
  const reason = quotaReason('turn', args.billingEntitlement, count);
  return reason ? { state: 'not_sent', reason } : { state: 'allowed' };
}

export async function sendTurn(
  args: {
    id?: string;
    backgroundTaskId?: string;
    queue?: boolean;
    guide?: boolean;
    /** `continue` marks a turn that resumes an interrupted one, as Lody's composer does. */
    deliveryKind?: 'continue';
    sessionId: string;
    machineId: string;
    userId?: string;
    text: string;
    attachmentBlocks?: Record<string, any>[];
    /** Composer quote cards, appended after the rewritten text (web message quotes). */
    quotes?: unknown;
    cliType?: string;
    agentType?: string;
    resume?: string;
    modelId?: string | null;
    modeId?: string;
    reasoningEffort?: string | null;
    reasoningEffortConfigId?: string;
    configOptionValues?: Record<string, unknown>;
    /**
     * The Role this turn runs as (resolved here, see `resolveTurnRole`); null is an explicit
     * None that ends the conversation's Role, and undefined inherits it.
     */
    agentRoleId?: string | null;
    /** The session's own Agent Config, from trusted state (meta / the creator), never the wire. */
    agentConfigId?: string;
    /** Probed capability (plus observed per-model config options) for canonical Role resolution. */
    roleCapability?: RoleRunConfigCapability;
    /** Explicit per-turn MCP server selection; [] disables all servers. */
    mcpServerIds?: string[];
    /** Hebi8 PA send options: never queues to `mq`; supports HoldMS burst and reply quotes. */
    isPaSession?: boolean;
    paHoldMs?: number;
    paImmediate?: boolean;
    paReplyTo?: PaReplyTo;
    billingEntitlement?: BillingEntitlement | null;
  },
  expand: (
    text: string,
  ) => Promise<string | { text: string; spans: MessageReference[] }> = async (
    text,
  ) => text,
  selectMcp: (persisted: unknown) => Promise<string[]> = async (ids) =>
    Array.isArray(ids) ? ids : [],
  signalOrCapabilities?: AbortSignal | Record<string, number>,
  workspaceReplica?: () => WorkspaceFlockReplica | undefined,
  protocolCapabilitiesArg?: Record<string, number>,
): Promise<SendTurnResult> {
  const isSignal = (value: unknown): value is AbortSignal =>
    !!value &&
    typeof value === 'object' &&
    'aborted' in value &&
    typeof (value as AbortSignal).addEventListener === 'function';
  const signal = isSignal(signalOrCapabilities)
    ? signalOrCapabilities
    : undefined;
  const protocolCapabilities =
    protocolCapabilitiesArg ??
    (!isSignal(signalOrCapabilities) &&
    signalOrCapabilities &&
    typeof signalOrCapabilities === 'object'
      ? signalOrCapabilities
      : undefined);
  if (args.id && uncertain.has(args.id))
    return { id: args.id, state: 'unknown', reason: 'turn_already_exists' };
  const state = sessions.get(args.sessionId);
  if (!state || !sessionSendReady(state))
    return { state: 'not_sent', reason: 'session_not_ready' };
  if (!targetIsCurrent(state))
    return { state: 'not_sent', reason: 'workspace_changed' };
  if (
    args.id !== undefined &&
    (typeof args.id !== 'string' ||
      !/^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$/i.test(args.id))
  )
    return { state: 'not_sent', reason: 'invalid_message_id' };
  if (
    args.id &&
    (state.sendingId === args.id ||
      state.uncertainIds.has(args.id) ||
      historyHasEntryId(state, args.id) ||
      queueHasTurnId(state.doc, args.id))
  )
    // The local entry or uncertain id may come from a lost append ACK. Never replay its write.
    return { id: args.id, state: 'unknown', reason: 'turn_already_exists' };
  if (state.sending || state.recovery)
    return { state: 'not_sent', reason: 'session_not_ready' };
  const quota = checkTurnQuota(args);
  if (quota.state === 'not_sent') return quota;
  if (typeof args.text !== 'string')
    return { state: 'not_sent', reason: 'invalid_message' };
  const quotes = messageQuotes(args.quotes);
  if (!quotes) return { state: 'not_sent', reason: 'invalid_message' };
  let text = args.text.trim();
  if (
    args.configOptionValues !== undefined &&
    (!args.configOptionValues ||
      typeof args.configOptionValues !== 'object' ||
      Array.isArray(args.configOptionValues) ||
      Object.keys(args.configOptionValues).length > 64 ||
      Object.entries(args.configOptionValues).some(
        ([id, value]) =>
          !id ||
          id.length > 128 ||
          /(?:api[_-]?key|auth|bearer|credential|password|passwd|secret|token)/i.test(
            id,
          ) ||
          !(
            typeof value === 'boolean' ||
            (typeof value === 'string' &&
              value.length > 0 &&
              value.length <= 512)
          ),
      ))
  )
    return { state: 'not_sent', reason: 'invalid_config_options' };
  if (
    args.mcpServerIds !== undefined &&
    (!Array.isArray(args.mcpServerIds) ||
      args.mcpServerIds.length > 256 ||
      args.mcpServerIds.some(
        (id) => typeof id !== 'string' || !id.trim() || id.length > 256,
      ))
  )
    return { state: 'not_sent', reason: 'invalid_message' };
  const attachments = args.attachmentBlocks ?? [];
  if (!validAttachmentBlocks(attachments))
    return { state: 'not_sent', reason: '附件信息无效，请重新选择' };
  if (
    (!text && !attachments.length && !quotes.length) ||
    text.length > 32000 ||
    !args.userId ||
    !args.machineId ||
    !args.agentType ||
    !args.cliType ||
    (args.reasoningEffort !== undefined &&
      args.reasoningEffort !== null &&
      (typeof args.reasoningEffort !== 'string' ||
        !args.reasoningEffort ||
        args.reasoningEffort.length > 128)) ||
    (args.reasoningEffortConfigId !== undefined &&
      (typeof args.reasoningEffortConfigId !== 'string' ||
        !args.reasoningEffortConfigId ||
        args.reasoningEffortConfigId.length > 128))
  )
    return { state: 'not_sent', reason: 'invalid_message' };
  const id = args.id ?? crypto.randomUUID(),
    timestamp = new Date().toISOString();
  const startedAt = Date.now();
  const sendSignal = signal
    ? AbortSignal.any([state.controller.signal, signal])
    : state.controller.signal;
  reserved.add(state.id);
  state.sending = true;
  state.sendingId = id;
  let holdsSession = true;
  let uploaded = false;
  let writeStarted = false;
  const releaseDoc = holdDoc(state);
  try {
    sendSignal.throwIfAborted();
    const expanded = await raceWithAbort(sendSignal, expand(text));
    sendSignal.throwIfAborted();
    text = typeof expanded === 'string' ? expanded : expanded.text;
    let spans: (MessageReference | MessageQuoteSpan)[] | undefined =
      typeof expanded === 'string' ? undefined : expanded.spans;
    // Everything below reads the replica, so the hub is asked first.
    if (!(await reachable(state))) throw new Error('session_not_ready');
    if (sessions.get(state.id) !== state || !sessionControlsReady(state))
      throw new Error('session_not_ready');
    if (text.length > 32000) throw new Error('invalid_message');
    if (quotes.length) {
      // Web order: the rewritten main text, then each quote block and its comment.
      ({ text, spans } = appendMessageQuotes(text, spans ?? [], quotes));
    }
    const pendingQueue = state.doc.getMovableList('mq').toJSON() as any[];
    const composerHistory = historyMetadataRows(state);
    const composerBaseline = resolveSessionComposerState({
      history: composerHistory,
      historyMetadata: state.roostMetadata,
      messageQueue: pendingQueue,
      acpRuntimeConfig: state.doc.getMap('acpRuntimeConfig').toJSON(),
      suppressRuntimeConfig: pendingQueue.length > 0,
    }).sendBaseline;
    const previous = composerBaseline.turnPrevious;
    const hasOwn = (object: Record<string, unknown> | undefined, key: string) =>
      object !== undefined && Object.prototype.hasOwnProperty.call(object, key);
    const cleanConfigOptions = (values: Record<string, unknown>) => {
      const clean: Record<string, string | boolean> = {};
      for (const [key, value] of Object.entries(values)) {
        if (typeof value === 'string' || typeof value === 'boolean')
          clean[key] = value;
      }
      return clean;
    };
    const roleTarget: RoleRunConfigTarget = {
      cliType: args.cliType,
      capability: args.roleCapability,
    };
    const isConfigOptionDriven =
      args.cliType === 'registry' || args.cliType === 'custom';
    const configOptionValues: Record<string, unknown> =
      migrateLegacyAntigravityModeOption({
        ...composerBaseline.configOptionValues,
        ...args.configOptionValues,
      });
    const modelOptionId = resolveModelOptionId(roleTarget, configOptionValues);
    const modelOptionKey = modelOptionId ?? 'model';
    if (
      args.modelId !== undefined &&
      !hasOwn(args.configOptionValues, modelOptionKey)
    ) {
      if (args.modelId === null) {
        delete configOptionValues[modelOptionKey];
      } else if (isConfigOptionDriven && modelOptionId) {
        configOptionValues[modelOptionId] = args.modelId;
      } else if (!isConfigOptionDriven) {
        delete configOptionValues[modelOptionKey];
      }
    }
    const modelId =
      args.modelId === null
        ? undefined
        : (args.modelId ?? composerBaseline.modelId);
    const effectiveModelId = resolveCanonicalAgentRoleRunConfig(
      {
        modelId: typeof modelId === 'string' ? modelId : undefined,
        configOptionValues: cleanConfigOptions(configOptionValues),
      },
      roleTarget,
    ).canonicalModelId;
    const effortOptionId =
      args.reasoningEffortConfigId ||
      resolveEffortOptionId(roleTarget, effectiveModelId, configOptionValues) ||
      'reasoning_effort';
    if (
      args.reasoningEffort !== undefined &&
      !hasOwn(args.configOptionValues, effortOptionId)
    ) {
      if (args.reasoningEffort === null) {
        delete configOptionValues[effortOptionId];
        delete configOptionValues.reasoning_effort;
        delete configOptionValues.effort;
        delete configOptionValues.thought_level;
      } else {
        if (effortOptionId !== 'reasoning_effort')
          delete configOptionValues.reasoning_effort;
        if (effortOptionId !== 'effort') delete configOptionValues.effort;
        if (effortOptionId !== 'thought_level')
          delete configOptionValues.thought_level;
        configOptionValues[effortOptionId] = args.reasoningEffort;
      }
    }
    const modeOptionId = resolveModeOptionId(
      roleTarget,
      effectiveModelId,
      configOptionValues,
    );
    const modeOptionKey = modeOptionId ?? 'mode';
    const explicitModeOption =
      isConfigOptionDriven &&
      modeOptionId !== undefined &&
      hasOwn(args.configOptionValues, modeOptionId);
    // An explicit pick wins; otherwise the turn inherits what the session
    // already used (including ACP runtime updates and queued turns), and an
    // unset value leaves the machine on its default.
    const rawModeId =
      args.modeId ?? (explicitModeOption ? undefined : composerBaseline.modeId);
    const modeId =
      typeof rawModeId === 'string'
        ? migrateLegacyAntigravityModeId(rawModeId)
        : rawModeId;
    if (
      args.modeId !== undefined &&
      !hasOwn(args.configOptionValues, modeOptionKey)
    ) {
      if (isConfigOptionDriven && modeOptionId && typeof modeId === 'string') {
        configOptionValues[modeOptionId] = modeId;
      } else if (!isConfigOptionDriven) {
        delete configOptionValues[modeOptionKey];
      }
    }
    // A Role runs a turn only while every value it pins is what will run (web). Any turn
    // may pick one, but its prompt prefix only ever starts the conversation.
    let role: TurnRole | undefined;
    const started = state.roostMetadata
      ? state.roostMetadata.some((entry) => entry.role === 'user')
      : composerHistory.some((entry) => entry.role === 'user');
    if (args.agentRoleId !== undefined && args.agentRoleId !== null) {
      if (
        typeof args.agentRoleId !== 'string' ||
        !args.agentRoleId ||
        !args.agentConfigId
      )
        throw new Error('role_unavailable');
      role = await resolveTurnRole(
        {
          workspaceId: state.workspace,
          roleId: args.agentRoleId,
          userId: args.userId!,
          machineId: args.machineId,
          agentConfigId: args.agentConfigId,
          target: roleTarget,
        },
        () => sessionGrant(state),
        AbortSignal.any([sendSignal, AbortSignal.timeout(15000)]),
        undefined,
        workspaceReplica,
      );
      sendSignal.throwIfAborted();
      if (sessions.get(state.id) !== state || !sessionControlsReady(state))
        throw new Error('session_not_ready');
      const applied = roleRunConfigApplied(
        role.runConfig,
        {
          modelId:
            args.modelId === null
              ? null
              : (args.modelId ?? composerBaseline.modelId),
          modeId,
          configOptionValues,
        },
        roleTarget,
      );
      if (!applied) throw new Error('role_changed');
    }
    let inheritedRole: {
      agentRoleId?: string | null;
      agentRoleRevision?: number;
      agentRoleSnapshot?: Record<string, unknown>;
    } = {};
    if (!role && args.agentRoleId === undefined) {
      if (typeof composerBaseline.agentRoleId === 'string') {
        inheritedRole = { agentRoleId: composerBaseline.agentRoleId };
        if (Number.isInteger(composerBaseline.agentRoleRevision))
          inheritedRole.agentRoleRevision = composerBaseline.agentRoleRevision;
        if (composerBaseline.agentRoleSnapshot)
          inheritedRole.agentRoleSnapshot = composerBaseline.agentRoleSnapshot;
      } else if (composerBaseline.agentRoleId === null) {
        inheritedRole = { agentRoleId: null };
      }
    }
    let persistedMcp: unknown;
    if (Array.isArray(args.mcpServerIds)) {
      persistedMcp = args.mcpServerIds;
    } else {
      persistedMcp =
        pendingQueue.findLast((item) =>
          Array.isArray(item.acpSessionConfig?.mcpServerIds),
        )?.acpSessionConfig.mcpServerIds ?? previous.mcpServerIds;
      if (!Array.isArray(persistedMcp) && (started || pendingQueue.length > 0))
        persistedMcp = [];
    }
    const mcpServerIds = await raceWithAbort(
      sendSignal,
      selectMcp(persistedMcp),
    );
    sendSignal.throwIfAborted();
    if (
      !(await reachable(state)) ||
      sessions.get(state.id) !== state ||
      !sessionControlsReady(state)
    )
      throw new Error('session_not_ready');
    let dispatchModeId = modeId;
    let dispatchModelId = modelId;
    let dispatchConfigOptionValues: Record<string, unknown> | undefined =
      Object.keys(configOptionValues).length ? configOptionValues : undefined;
    if (role) {
      const cleanOptions = cleanConfigOptions(configOptionValues);
      const canonicalDispatch = resolveCanonicalAgentRoleRunConfig(
        {
          modelId: typeof modelId === 'string' ? modelId : undefined,
          modeId: typeof modeId === 'string' ? modeId : undefined,
          configOptionValues: Object.keys(cleanOptions).length
            ? cleanOptions
            : undefined,
        },
        roleTarget,
      );
      dispatchModeId = canonicalDispatch.modeId;
      dispatchModelId = canonicalDispatch.modelId;
      dispatchConfigOptionValues = canonicalDispatch.configOptionValues;
    }
    const inputConfig = {
      cliType: args.cliType,
      agentType: args.agentType,
      // Web `buildAgentPrompt`: the Role's instruction, then the task. The visible
      // input stays the user's own text.
      prompt: [started ? '' : (role?.promptPrefix ?? ''), text]
        .filter((part) => part.trim())
        .join('\n\n'),
      inputBlocks: [
        ...(text
          ? [{ type: 'text', text, ...(spans?.length ? { spans } : {}) }]
          : []),
        ...attachments,
      ],
      modeId: dispatchModeId,
      modelId: dispatchModelId,
      configOptionValues: dispatchConfigOptionValues,
      // The machine restarts the agent when a turn names another memory than
      // the one it runs with, so the binding travels with the turn. It is the
      // Role instance's, and a turn recorded as None names none, as in Lody.
      memory:
        args.agentRoleId === null || inheritedRole.agentRoleId === null
          ? undefined
          : composerBaseline.memory,
      mcpServerIds,
      taskToolsEnabled: previous.taskToolsEnabled ?? false,
      ...inheritedRole,
      ...(role
        ? {
            agentRoleId: role.id,
            agentRoleRevision: role.revision,
            ...(role.runConfig.memory ? { memory: role.runConfig.memory } : {}),
            agentRoleSnapshot: {
              id: role.id,
              revision: role.revision,
              name: role.name,
              emoji: role.emoji,
            },
          }
        : {}),
      resume: args.resume,
      ...(args.deliveryKind === 'continue'
        ? { _lodyDeliveryKind: 'continue' }
        : {}),
    } as Record<string, any>;
    const workspacePaSetting = normalizeWorkspaceHebi8PaSetting(
      workspaceReplica?.()?.flock.get(['setting', 'hebi8Pa']),
    );
    const isPaSession =
      args.isPaSession === true ||
      (workspacePaSetting !== null &&
        workspacePaSetting.paSessionId === args.sessionId);
    const normalizedPaReplyTo = isPaSession
      ? normalizePaReplyTo(args.paReplyTo)
      : undefined;
    if (isPaSession) {
      if (normalizedPaReplyTo) inputConfig.paReplyTo = normalizedPaReplyTo;
      if (args.paImmediate === true) inputConfig._paImmediate = true;
    }
    if (args.agentRoleId === null) {
      // An explicit None: the conversation no longer runs as its Role.
      inputConfig.agentRoleId = null;
      inputConfig.agentRoleRevision = undefined;
      inputConfig.agentRoleSnapshot = undefined;
      inputConfig.memory = undefined;
    } else if (!role && inputConfig.agentRoleId) {
      const previousOptions = migrateLegacyAntigravityModeOption(
        previous.configOptionValues &&
          typeof previous.configOptionValues === 'object' &&
          !Array.isArray(previous.configOptionValues)
          ? previous.configOptionValues
          : {},
      );
      const previousModeId =
        typeof previous.modeId === 'string'
          ? migrateLegacyAntigravityModeId(previous.modeId)
          : previous.modeId;
      const prevCanonical = resolveCanonicalAgentRoleRunConfig(
        {
          modelId:
            typeof previous.modelId === 'string' ? previous.modelId : undefined,
          modeId:
            typeof previousModeId === 'string' ? previousModeId : undefined,
          configOptionValues: cleanConfigOptions(previousOptions),
        },
        roleTarget,
      );
      const nextCanonical = resolveCanonicalAgentRoleRunConfig(
        {
          modelId:
            typeof inputConfig.modelId === 'string'
              ? inputConfig.modelId
              : undefined,
          modeId:
            typeof inputConfig.modeId === 'string'
              ? inputConfig.modeId
              : undefined,
          configOptionValues: cleanConfigOptions(
            inputConfig.configOptionValues ?? {},
          ),
        },
        roleTarget,
      );
      const isIndependentPlan = (key: string) =>
        key === 'plan_mode' || key === 'collaboration_mode';
      const prevOpts = Object.fromEntries(
        Object.entries(prevCanonical.configOptionValues ?? {}).filter(
          ([key]) => !isIndependentPlan(key),
        ),
      );
      const nextOpts = Object.fromEntries(
        Object.entries(nextCanonical.configOptionValues ?? {}).filter(
          ([key]) => !isIndependentPlan(key),
        ),
      );
      const changed =
        (previous.cliType !== undefined &&
          inputConfig.cliType !== previous.cliType) ||
        (previous.agentType !== undefined &&
          inputConfig.agentType !== previous.agentType) ||
        (prevCanonical.canonicalModelId !== undefined &&
          nextCanonical.canonicalModelId !== prevCanonical.canonicalModelId) ||
        (prevCanonical.canonicalModeId !== undefined &&
          nextCanonical.canonicalModeId !== prevCanonical.canonicalModeId) ||
        JSON.stringify(inputConfig.mcpServerIds) !==
          JSON.stringify(previous.mcpServerIds ?? []) ||
        Object.keys(nextOpts).length !== Object.keys(prevOpts).length ||
        Object.entries(nextOpts).some(
          ([key, value]) => prevOpts[key] !== value,
        );
      if (changed) {
        // A changed run configuration no longer represents the frozen Role.
        inputConfig.agentRoleId = null;
        inputConfig.agentRoleRevision = undefined;
        inputConfig.agentRoleSnapshot = undefined;
        inputConfig.memory = undefined;
      }
    }
    const history = historyMetadataRows(state);
    let lastUser = -1;
    for (let i = history.length - 1; i >= 0; i -= 1) {
      if (history[i]?.role === 'user') {
        lastUser = i;
        break;
      }
    }
    let hasReplyAfterLastUser = false;
    if (lastUser >= 0) {
      for (let i = lastUser + 1; i < history.length; i += 1) {
        if (history[i]?.role === 'assistant') {
          hasReplyAfterLastUser = true;
          break;
        }
      }
    }
    // Re-evaluate after attachment upload, mention expansion and MCP selection. A completed
    // target must follow the ordinary dispatch/queue path, never orphan a guide.
    const activeAssistant = activeAssistantTurn(history);
    const guide =
      isPaSession || args.guide === true ? activeAssistant : undefined;
    let queued = false;
    if (!isPaSession) {
      queued =
        !guide &&
        (args.queue === true ||
          state.doc.getMovableList('mq').length > 0 ||
          Boolean(activeAssistant) ||
          (lastUser >= 0 &&
            ['pending', 'seen', 'processing'].includes(
              history[lastUser].status,
            ) &&
            !hasReplyAfterLastUser));
    }
    let paDelivery: PaDeliveryState | undefined;
    if (isPaSession) {
      if (guide) {
        paDelivery = 'queued_mid_round';
      } else {
        const effectiveHoldMs =
          typeof args.paHoldMs === 'number' && Number.isFinite(args.paHoldMs)
            ? args.paHoldMs
            : (workspacePaSetting?.holdMs ?? 0);
        const isControlCmd = text.trim().startsWith('/');
        if (!args.paImmediate && effectiveHoldMs > 0 && !isControlCmd) {
          paDelivery = 'holding';
        } else {
          paDelivery = 'delivered';
        }
      }
      if (paDelivery) inputConfig.paDelivery = paDelivery;
    }
    if (!targetIsCurrent(state))
      return { id, state: 'not_sent', reason: 'workspace_changed' };
    if (state.target?.backend === 'roost') {
      const roostTarget = currentRoostTarget(state);
      if (!roostTarget || roostTarget.machineId !== args.machineId)
        return { id, state: 'not_sent', reason: 'session_owner_changed' };
      if (
        !state.roostReader ||
        (!queued && roostTarget.protocolSupported === false)
      )
        return { id, state: 'not_sent', reason: 'roost_input_unsupported' };
      if (!queued) {
        const prepared = buildPendingUserHistoryEntry({
          userId: args.userId,
          inputBlocks: inputConfig.inputBlocks,
          timestamp,
          status: guide ? 'pending_apply' : 'pending',
          inputConfig,
        });
        if (!prepared)
          return { id, state: 'not_sent', reason: 'invalid_message' };
        const entry = parseHistoryWrite(HistoryEntryWriteSchema, {
          ...prepared,
          id,
          ...(isPaSession && paDelivery ? { paDelivery } : {}),
          ...(isPaSession && normalizedPaReplyTo
            ? { paReplyTo: normalizedPaReplyTo }
            : {}),
        });
        sendSignal.throwIfAborted();
        try {
          await persistRoostControlReceipt(state, id, args.userId!, guide?.id);
        } catch (error) {
          if (error instanceof Error && error.message === 'forbidden') {
            return { id, state: 'not_sent', reason: 'workspace_read_only' };
          }
          throw error;
        }
        sendSignal.throwIfAborted();
        if (!targetIsCurrent(state))
          return { id, state: 'not_sent', reason: 'workspace_changed' };
        let accepted: Awaited<
          ReturnType<typeof state.roostReader.acceptUserTurn>
        >;
        try {
          accepted = await state.roostReader.acceptUserTurn(entry);
        } catch (error) {
          if (error instanceof RoostCloudHistoryRequestError) {
            return {
              id,
              state: 'not_sent',
              reason: roostRequestFailureReason(error),
            };
          }
          throw error;
        }
        writeStarted = true;
        scheduleEmit(state, state.status);
        if (guide) {
          state.steerReceipts ??= new Map();
          state.steerReceipts.set(id, {
            targetId: guide.id,
            state: 'confirming',
          });
          sendObserver(state.id);
          void steerTurn(
            state,
            args.machineId,
            {
              sessionId: state.id,
              expectedTurnId: guide.id,
              userTurnId: id,
              userId: args.userId,
              timestamp,
              inputConfig,
            },
            isPaSession,
          )
            .catch(() => ({
              state: 'not_applied' as const,
              reason: undefined,
              recoveryOwned: false,
            }))
            .then((result) => {
              if (args.backgroundTaskId) {
                const paQueuedBusy =
                  isPaSession &&
                  result.state === 'not_applied' &&
                  result.reason === 'busy' &&
                  result.recoveryOwned === true;
                const bgState =
                  result.state === 'applied' || paQueuedBusy
                    ? 'completed'
                    : 'failed';
                state.emit({
                  type: 'sessionCache',
                  sessionId: state.id,
                  backgroundWork: {
                    id: args.backgroundTaskId,
                    state: bgState,
                  },
                });
              }
            });
          return { id, state: 'uploaded', awaitingGuide: true };
        }
        if (state.backgroundWork) {
          state.emit({
            type: 'sessionCache',
            sessionId: state.id,
            backgroundWork: { id: state.backgroundWork.id, state: 'failed' },
          });
        }
        state.backgroundWork = args.backgroundTaskId
          ? { id: args.backgroundTaskId, turnId: id }
          : undefined;
        let acked = false;
        try {
          acked = await accepted.waitForUploadAck(
            ROOST_DISPATCH_UPLOAD_ACK_TIMEOUT_MS,
            sendSignal,
          );
        } catch (error) {
          if (error instanceof RoostCloudHistoryRequestError) {
            // The turn is already persisted locally in IndexedDB's pending upload queue,
            // so never claim not_sent (which would wedge native Outbox via waitingLanded).
            state.uncertainIds.add(id);
            return {
              id,
              state: 'unknown',
              reason: roostRequestFailureReason(error),
            };
          }
          throw error;
        }
        if (!acked) {
          state.uncertainIds.add(id);
          enqueuePendingRoostDispatch(state, {
            turnId: id,
            waitForUploadAck: accepted.waitForUploadAck,
          });
          return { id, state: 'uploaded' };
        }
        state.uncertainIds.delete(id);
        uploaded = true;
        const prepareCancel = new AbortController();
        const prepareSignal = AbortSignal.any([
          sendSignal,
          prepareCancel.signal,
        ]);
        const preparedReply = prepareRpcReply(
          state.workspace,
          args.machineId,
          () => sessionGrant(state),
          prepareSignal,
          DISPATCH_RPC_TIMEOUT_MS,
        );
        preparedReply.catch(() => {});
        try {
          const latest = currentRoostTarget(state)?.latestUserMsgId;
          if (!(await isNewerRoostPointer(state, latest, id))) {
            await state.markDispatch(state.id, id);
          }
          if (sessions.get(state.id) !== state)
            throw new Error('runtime_replaced');
        } catch (error) {
          prepareCancel.abort();
          throw error;
        }
        scheduleEmit(state, state.ready ? 'live' : state.status);
        try {
          const rpcSignal = AbortSignal.any([
            sendSignal,
            AbortSignal.timeout(DISPATCH_RPC_TIMEOUT_MS),
          ]);
          const reply = await raceWithAbort(
            rpcSignal,
            machineRpc(
              state.workspace,
              args.machineId,
              'session/dispatch-turn',
              {
                sessionId: state.id,
                userTurnId: id,
                userId: args.userId,
                timestamp,
                inputConfig,
              },
              () => sessionGrant(state),
              rpcSignal,
              undefined,
              DISPATCH_RPC_TIMEOUT_MS,
              undefined,
              preparedReply,
            ),
          );
          const rpcResult = reply.result as { accepted?: boolean } | undefined;
          if (rpcResult?.accepted) {
            markRpcDelivered(state, id);
            return { id, state: 'accepted' };
          }
        } catch {
          prepareCancel.abort();
        }
        return { id, state: 'accepted', rpcAccepted: false };
      }
    }
    if (queued) {
      const writeQueue = async (): Promise<SendTurnResult> => {
        if (!targetIsCurrent(state)) throw new Error('workspace_changed');
        sendSignal.throwIfAborted();
        const before = state.doc.version();
        const staged = forkStagedSessionDoc(state.doc);
        let update: Uint8Array;
        try {
          recordHumanInputReceipt(staged, id, args.userId!);
          const item = staged.getMovableList('mq').pushContainer(new LoroMap());
          for (const [key, value] of Object.entries({
            task: queueTaskPreview(text, attachments),
            userId: args.userId,
            userTurnId: id,
            author: { v: 1, kind: 'human', userId: args.userId },
            timestamp,
          }))
            item.set(key, value);
          const config = item.setContainer('acpSessionConfig', new LoroMap());
          for (const [key, value] of Object.entries({
            ...inputConfig,
            chainDepth: 0,
          }))
            if (value !== undefined) config.set(key, value);
          staged.commit();
          update = staged.export({ mode: 'update', from: before });
        } finally {
          staged.free();
        }
        sendSignal.throwIfAborted();
        writeStarted = true;
        const result = await appendOnce(state.client, {
          contentType: 'application/octet-stream',
          body: encodeFrame(update),
        });
        if (!result.ok) throw new Error(result.result.code);
        state.doc.import(update);
        persistSessionDocIfManaged(state);
        state.uncertainIds.delete(id);
        uploaded = true;
        await state.markDispatch(state.id, id, true);
        scheduleEmit(state, state.status);
        return { id, state: 'queued' };
      };
      return await writeQueue();
    }
    sendSignal.throwIfAborted();
    const before = state.doc.version();
    const staged = forkStagedSessionDoc(state.doc);
    let update: Uint8Array;
    try {
      recordHumanInputReceipt(staged, id, args.userId);
      if (guide)
        staged
          .getMap('lodySteerLinks')
          .set(id, { targetId: guide.id, mode: 'native' });
      appendUserTurn(
        staged,
        id,
        text,
        args.userId,
        inputConfig,
        timestamp,
        guide ? 'pending_apply' : 'pending',
        isPaSession
          ? {
              paDelivery,
              ...(normalizedPaReplyTo
                ? { paReplyTo: normalizedPaReplyTo }
                : {}),
            }
          : undefined,
      );
      update = staged.export({ mode: 'update', from: before });
    } finally {
      staged.free();
    }
    sendSignal.throwIfAborted();
    writeStarted = true;
    const result = await appendOnce(state.client, {
      contentType: 'application/octet-stream',
      body: encodeFrame(update),
    });
    if (!result.ok) throw new Error(result.result.code);
    state.doc.import(update);
    persistSessionDocIfManaged(state);
    state.uncertainIds.delete(id);
    uploaded = true;
    if (guide) {
      state.steerReceipts ??= new Map();
      state.steerReceipts.set(id, { targetId: guide.id, state: 'confirming' });
      sendObserver(state.id);
      // History is durable; receipt tracking belongs to this message, not the
      // session-wide write lock. A later guide can be persisted while RPC waits.
      void steerTurn(
        state,
        args.machineId,
        {
          sessionId: state.id,
          expectedTurnId: guide.id,
          userTurnId: id,
          userId: args.userId,
          timestamp,
          inputConfig,
        },
        isPaSession,
      )
        .catch(() => ({
          state: 'not_applied' as const,
          reason: undefined,
          recoveryOwned: false,
        }))
        .then((result) => {
          if (args.backgroundTaskId) {
            const paQueuedBusy =
              isPaSession &&
              result.state === 'not_applied' &&
              result.reason === 'busy' &&
              result.recoveryOwned === true;
            const bgState =
              result.state === 'applied' || paQueuedBusy
                ? 'completed'
                : 'failed';
            state.emit({
              type: 'sessionCache',
              sessionId: state.id,
              backgroundWork: {
                id: args.backgroundTaskId,
                state: bgState,
              },
            });
          }
        });
      return { id, state: 'uploaded', awaitingGuide: true };
    }
    if (state.backgroundWork) {
      state.emit({
        type: 'sessionCache',
        sessionId: state.id,
        backgroundWork: { id: state.backgroundWork.id, state: 'failed' },
      });
    }
    state.backgroundWork = args.backgroundTaskId
      ? { id: args.backgroundTaskId, turnId: id }
      : undefined;
    // Overlap RPC reply-stream creation with markDispatch so the extra PUT does not sit on the critical path.
    const prepareCancel = new AbortController();
    const prepareSignal = AbortSignal.any([sendSignal, prepareCancel.signal]);
    const preparedReply = prepareRpcReply(
      state.workspace,
      args.machineId,
      () => sessionGrant(state),
      prepareSignal,
      DISPATCH_RPC_TIMEOUT_MS,
    );
    preparedReply.catch(() => {});
    try {
      await state.markDispatch(state.id, id);
      if (sessions.get(state.id) !== state) throw new Error('runtime_replaced');
    } catch (error) {
      prepareCancel.abort();
      throw error;
    }
    scheduleEmit(state, 'live');
    // Both :s:<id> and :meta.latestUserMsgId are durable. Accelerate via Machine RPC
    // best-effort; offline/sleeping computers or transient RPC errors never block send.
    try {
      const rpcSignal = AbortSignal.any([
        sendSignal,
        AbortSignal.timeout(DISPATCH_RPC_TIMEOUT_MS),
      ]);
      const reply = await raceWithAbort(
        rpcSignal,
        machineRpc(
          state.workspace,
          args.machineId,
          'session/dispatch-turn',
          {
            ...((protocolCapabilities?.operationInbox ?? 0) >= 1
              ? { inputOrigin: 'human' }
              : {}),
            sessionId: state.id,
            userTurnId: id,
            userId: args.userId,
            timestamp,
            inputConfig,
          },
          () => sessionGrant(state),
          rpcSignal,
          undefined,
          DISPATCH_RPC_TIMEOUT_MS,
          undefined,
          preparedReply,
        ),
      );
      const rpcResult = reply.result as { accepted?: boolean } | undefined;
      if (rpcResult?.accepted) {
        markRpcDelivered(state, id);
        return { id, state: 'accepted' };
      }
    } catch {
      prepareCancel.abort();
      // Durable dispatch pointer already landed; fall through as accepted without RPC ACK.
    }
    return { id, state: 'accepted', rpcAccepted: false };
  } catch (error) {
    let delivery: 'not_sent' | 'unknown' | 'uploaded' = 'not_sent';
    if (
      writeStarted ||
      (error instanceof Error && error.message === 'input_already_pending')
    ) {
      delivery = 'unknown';
      if (writeStarted && !uploaded) state.uncertainIds.add(id);
    }
    if (uploaded) delivery = 'uploaded';
    if (delivery === 'unknown') {
      // Staged forks never mutate `state.doc` before ACK, so keep the live
      // replica clean and ready while issuing a post-attempt read before
      // `confirmTurn` may settle this id.
      uncertain.add(id);
      const minSeq = ++state.nextReadSeq;
      state.uncertainConfirmSeq.set(id, minSeq);
      ensureConfirmTurnCatchup(state, minSeq);
    }
    let reason = error instanceof Error ? error.message : 'send_failed';
    if (!writeStarted && sendSignal.aborted && !state.controller.signal.aborted)
      reason = 'send_timeout';
    return {
      id,
      state: delivery,
      reason,
      // The native outbox can release inflight and wait only while nothing was
      // written. Preserve the diagnostic reason; never replay unknown writes.
      ...(!writeStarted &&
      error instanceof Error &&
      error.message === 'mcp_catalog_unavailable' &&
      'retryable' in error &&
      error.retryable === true
        ? { retryable: true }
        : {}),
    };
  } finally {
    // A released session may already belong to a later control or edit.
    if (holdsSession) state.sending = false;
    if (state.sendingId === id) state.sendingId = undefined;
    releaseDoc();
  }
}

export async function controlTurn(
  args: {
    action: 'stop' | 'steer';
    sessionId: string;
    machineId: string;
    turnId: string;
    messageId?: string;
    interrupt?: boolean;
  },
  options?: { supportsOperationInbox?: boolean },
): Promise<ControlTurnResult> {
  const state = active;
  if (
    !state ||
    state.id !== args.sessionId ||
    !sessionControlsReady(state) ||
    state.sending
  )
    throw new Error('session_not_ready');
  if (!targetIsCurrent(state)) throw new Error('workspace_changed');
  if (
    state.target?.backend === 'roost' &&
    state.target.machineId !== args.machineId
  )
    throw new Error('session_owner_changed');
  if (
    !['stop', 'steer'].includes(args.action) ||
    typeof args.machineId !== 'string' ||
    !args.machineId.trim() ||
    typeof args.turnId !== 'string' ||
    !args.turnId.trim()
  )
    throw new Error('invalid_control');
  const history = historyList(state);
  const historyMeta = historyMetadataRows(state);
  const activeTurn = activeAssistantTurn(historyMeta);
  if (!activeTurn || activeTurn.id !== args.turnId)
    throw new Error('stale_turn');
  state.sending = true;
  let trackedSteerId = args.messageId;
  const releaseDoc = holdDoc(state);
  try {
    let params: Record<string, unknown> = {
      sessionId: state.id,
      turnId: args.turnId,
    };
    if (args.action === 'steer') {
      if (typeof args.messageId !== 'string' || !args.messageId.trim())
        throw new Error('invalid_message');
      const queue = state.doc.getMovableList('mq');
      const index = findQueueItemIndex(queue, args.messageId);
      const entryIndex = historyMeta.findIndex(
        (item) => item.id === args.messageId,
      );
      const entry =
        entryIndex >= 0 ? materializeEntryAt(history, entryIndex) : undefined;
      const linked = state.doc.getMap('lodySteerLinks').get(args.messageId);
      if (
        entry &&
        (entry.role !== 'user' ||
          entry.status !== 'pending' ||
          (entry.inputConfig?._lodyDeliveryKind !== 'steer' && !linked) ||
          historyMeta.some(
            (item) =>
              item.role === 'assistant' && item.userTurnId === args.messageId,
          ))
      )
        throw new Error('message_not_queued');
      const item = index >= 0 ? (queue.toJSON() as any[])[index] : undefined;
      const itemTurnId =
        typeof item?.userTurnId === 'string' && item.userTurnId.trim()
          ? item.userTurnId.trim()
          : args.messageId;
      if (
        state.uncertainIds.has(args.messageId) ||
        state.uncertainIds.has(itemTurnId)
      )
        throw new Error('message_not_queued');
      trackedSteerId = itemTurnId;
      const config = entry?.inputConfig ?? item?.acpSessionConfig;
      const userId = entry?.userId ?? item?.userId;
      const timestamp = entry?.timestamp ?? item?.timestamp;
      if (
        !config ||
        typeof config !== 'object' ||
        Array.isArray(config) ||
        typeof userId !== 'string' ||
        !userId ||
        typeof timestamp !== 'string' ||
        !timestamp
      )
        throw new Error('message_not_queued');
      if (args.interrupt && ((index !== 0 && item?.paused !== true) || entry))
        throw new Error('message_not_first');
      state.steerReceipts ??= new Map();
      if (!args.interrupt) {
        state.steerReceipts.set(itemTurnId, {
          targetId: args.turnId,
          state: 'confirming',
        });
      }
      if (state.target?.backend === 'roost' && !args.interrupt) {
        const roostTarget = currentRoostTarget(state);
        if (
          !roostTarget ||
          roostTarget.protocolSupported === false ||
          !state.roostReader ||
          entry ||
          index < 0
        )
          throw new Error('message_not_queued');
        const paused = item?.paused === true;
        const nativeSteerId = paused
          ? `queue-resend:${itemTurnId}`
          : itemTurnId;
        trackedSteerId = nativeSteerId;
        if (nativeSteerId !== itemTurnId) {
          state.steerReceipts.delete(itemTurnId);
          state.steerReceipts.set(nativeSteerId, {
            targetId: args.turnId,
            state: 'confirming',
          });
        }
        const cleanConfig = { ...config };
        delete cleanConfig._lodyDeliveryKind;
        const prepared = buildPendingUserHistoryEntry({
          userId,
          inputBlocks: cleanConfig.inputBlocks ?? [
            { type: 'text', text: item.task },
          ],
          timestamp,
          status: 'pending_apply',
          inputConfig: cleanConfig,
        });
        if (!prepared) throw new Error('invalid_message');
        const input = parseHistoryWrite(HistoryEntryWriteSchema, {
          ...prepared,
          id: nativeSteerId,
        });
        await persistRoostControlReceipt(
          state,
          nativeSteerId,
          userId,
          args.turnId,
        );
        if (!targetIsCurrent(state)) throw new Error('workspace_changed');
        await state.roostReader.acceptUserTurn(input);
        if (!targetIsCurrent(state)) throw new Error('workspace_changed');
        const currentIndex = findQueueItemIndex(queue, args.messageId);
        if (currentIndex < 0) throw new Error('message_not_queued');
        const beforeRemove = state.doc.version();
        const stagedRemove = forkStagedSessionDoc(state.doc);
        let removeUpdate: Uint8Array;
        try {
          stagedRemove.getMovableList('mq').delete(currentIndex, 1);
          stagedRemove.commit();
          removeUpdate = stagedRemove.export({
            mode: 'update',
            from: beforeRemove,
          });
        } finally {
          stagedRemove.free();
        }
        state.uncertainIds.add(nativeSteerId);
        const removed = await state.client.append({
          part: {
            contentType: 'application/octet-stream',
            body: encodeFrame(removeUpdate),
          },
        });
        if (!removed.ok) {
          if (isDeterministicNonExecutionCode(removed.result.code)) {
            state.uncertainIds.delete(nativeSteerId);
          }
          throw new Error('steer_unconfirmed');
        }
        state.uncertainIds.delete(nativeSteerId);
        state.doc.import(removeUpdate);
        persistSessionDocIfManaged(state);
        scheduleEmit(state, state.status);
        return await steerTurn(state, args.machineId, {
          sessionId: state.id,
          expectedTurnId: args.turnId,
          userTurnId: nativeSteerId,
          userId,
          timestamp,
          inputConfig: cleanConfig,
        });
      }
      const before = state.doc.version();
      if (args.interrupt) {
        // Cancellation resumes the existing FIFO queue. Stage the exact edge
        // on a scratch replica and import only after hub acknowledgement.
        const stagedInterrupt = forkStagedSessionDoc(state.doc);
        let steerMessageId = itemTurnId;
        let interruptUpdate: Uint8Array;
        try {
          const stagedQueue = stagedInterrupt.getMovableList('mq');
          if (index > 0 && item?.paused === true) stagedQueue.move(index, 0);
          const targetIndex = index > 0 && item?.paused === true ? 0 : index;
          const queued = stagedQueue.get(targetIndex);
          if (!(queued instanceof LoroMap)) throw new Error('invalid_queue');
          const queuedConfig = queued.get('acpSessionConfig');
          if (!(queuedConfig instanceof LoroMap))
            throw new Error('invalid_queue');
          const paused = queued.get('paused') === true;
          steerMessageId = paused ? `queue-resend:${itemTurnId}` : itemTurnId;
          if (paused) {
            queued.delete('paused');
            queued.set('userTurnId', steerMessageId);
          }
          recordHumanInputReceipt(stagedInterrupt, steerMessageId, userId);
          stagedInterrupt.getMap('lodySteerLinks').set(steerMessageId, {
            targetId: args.turnId,
            mode: 'interrupt',
          });
          queuedConfig.delete('_lodyDeliveryKind');
          queuedConfig.set('_lodySteerTarget', args.turnId);
          queuedConfig.set('_lodySteerMode', 'interrupt');
          stagedInterrupt.commit();
          interruptUpdate = stagedInterrupt.export({
            mode: 'update',
            from: before,
          });
        } finally {
          stagedInterrupt.free();
        }
        state.uncertainIds.add(itemTurnId);
        let appendUnconfirmed = true;
        let uploaded;
        try {
          uploaded = await appendOnce(state.client, {
            contentType: 'application/octet-stream',
            body: encodeFrame(interruptUpdate),
          });
          if (uploaded.ok) appendUnconfirmed = false;
        } finally {
          if (appendUnconfirmed) resync(state);
        }
        if (!uploaded.ok) {
          if (isDeterministicNonExecutionCode(uploaded.result.code)) {
            state.uncertainIds.delete(itemTurnId);
          }
          throw new Error('steer_unconfirmed');
        }
        if (sessions.get(state.id) !== state || !targetIsCurrent(state))
          throw new Error('session_not_ready');
        state.uncertainIds.delete(itemTurnId);
        state.doc.import(interruptUpdate);
        persistSessionDocIfManaged(state);
        trackedSteerId = steerMessageId;
        state.steerReceipts.delete(itemTurnId);
        state.steerReceipts.set(steerMessageId, {
          targetId: args.turnId,
          state: 'confirming',
        });
        scheduleEmit(state, state.status);
        const reply = await machineRpc(
          state.workspace,
          args.machineId,
          'session/cancel',
          {
            sessionId: state.id,
            turnId: args.turnId,
            ...(options?.supportsOperationInbox ? { pauseInbox: false } : {}),
          },
          () => sessionGrant(state),
          AbortSignal.any([
            state.controller.signal,
            AbortSignal.timeout(35000),
          ]),
        );
        if (
          reply.error ||
          (reply.result as { success?: boolean })?.success !== true
        )
          throw new Error('steer_unconfirmed');
        return { state: 'applied' };
      }
      const nativeSteerId =
        item?.paused === true ? `queue-resend:${itemTurnId}` : itemTurnId;
      trackedSteerId = nativeSteerId;
      if (nativeSteerId !== itemTurnId) {
        state.steerReceipts.delete(itemTurnId);
        state.steerReceipts.set(nativeSteerId, {
          targetId: args.turnId,
          state: 'confirming',
        });
      }
      // Move the same id atomically. pending_apply is durable intent, not delivery.
      // A lost append/RPC ACK must never trigger an automatic replay.
      const { _lodyDeliveryKind: _ignoredDeliveryKind, ...steerConfig } =
        config;
      const stagedNative = forkStagedSessionDoc(state.doc);
      let nativeUpdate: Uint8Array;
      try {
        stagedNative
          .getMap('humanInputReceipts')
          .set(nativeSteerId, { userId: userId.trim() });
        stagedNative.getMap('lodySteerLinks').set(nativeSteerId, {
          targetId: args.turnId,
          mode: 'native',
        });
        if (!entry) {
          appendUserTurn(
            stagedNative,
            nativeSteerId,
            item.task,
            userId,
            steerConfig,
            timestamp,
            'pending_apply',
          );
        } else {
          const stagedHistory = stagedNative.getList('history');
          const pending = stagedHistory.get(entryIndex);
          if (!(pending instanceof LoroMap)) throw new Error('invalid_history');
          pending.set('status', 'pending_apply');
          pending.set('read', false);
        }
        if (index >= 0) stagedNative.getMovableList('mq').delete(index, 1);
        stagedNative.commit();
        nativeUpdate = stagedNative.export({ mode: 'update', from: before });
      } finally {
        stagedNative.free();
      }
      state.uncertainIds.add(itemTurnId);
      state.uncertainIds.add(nativeSteerId);
      const uploaded = await appendOnce(state.client, {
        contentType: 'application/octet-stream',
        body: encodeFrame(nativeUpdate),
      });
      if (!uploaded.ok) {
        if (isDeterministicNonExecutionCode(uploaded.result.code)) {
          state.uncertainIds.delete(itemTurnId);
          state.uncertainIds.delete(nativeSteerId);
        }
        throw new Error('steer_unconfirmed');
      }
      state.uncertainIds.delete(itemTurnId);
      state.uncertainIds.delete(nativeSteerId);
      state.doc.import(nativeUpdate);
      persistSessionDocIfManaged(state);
      scheduleEmit(state, state.status);
      params = {
        sessionId: state.id,
        expectedTurnId: args.turnId,
        userTurnId: nativeSteerId,
        userId,
        timestamp,
        inputConfig: steerConfig,
      };
      // Release the write lock in finally while this message awaits its receipt.
      return steerTurn(state, args.machineId, params);
    }
    const reply = await machineRpc(
      state.workspace,
      args.machineId,
      'session/cancel',
      params,
      () => sessionGrant(state),
      AbortSignal.any([state.controller.signal, AbortSignal.timeout(35000)]),
    );
    if (reply.error) throw new Error(reply.error.message ?? 'control_failed');
    const result = reply.result as
      { success?: boolean; error?: string } | undefined;
    if (result?.success !== true)
      throw new Error(result?.error ?? 'stop_failed');
    return { state: 'stopped' };
  } catch (error) {
    if (
      args.action === 'steer' &&
      trackedSteerId &&
      state.steerReceipts?.has(trackedSteerId)
    ) {
      state.steerReceipts?.set(trackedSteerId, {
        targetId: args.turnId,
        state: 'unknown',
      });
    }
    throw error;
  } finally {
    state.sending = false;
    scheduleEmit(state, state.status);
    releaseDoc();
  }
}

async function promoteUndeliveredSteer(
  state: SessionState,
  machineId: string,
  params: Record<string, unknown>,
) {
  const before = state.doc.version();
  const staged = forkStagedSessionDoc(state.doc);
  let promoted = false;
  let update: Uint8Array | undefined;
  try {
    const history = staged.getList('history');
    for (let i = 0; i < history.length; i++) {
      const entry = history.get(i);
      if (
        entry instanceof LoroMap &&
        entry.get('id') === params.userTurnId &&
        entry.get('status') === 'pending_apply'
      ) {
        entry.set('status', 'pending');
        entry.set('read', false);
        promoted = true;
      }
    }
    if (promoted) {
      staged.commit();
      update = staged.export({ mode: 'update', from: before });
    }
  } finally {
    staged.free();
  }
  if (!promoted || !update) return;
  const uploaded = await state.client
    .append({
      part: {
        contentType: 'application/octet-stream',
        body: encodeFrame(update),
      },
    })
    .catch(() => null);
  if (
    !uploaded?.ok ||
    sessions.get(state.id) !== state ||
    !targetIsCurrent(state)
  )
    return;
  state.doc.import(update);
  persistSessionDocIfManaged(state);
  scheduleEmit(state, state.status);
  await state.markDispatch(state.id, String(params.userTurnId)).catch(() => {});
  const reply = await machineRpc(
    state.workspace,
    machineId,
    'session/dispatch-turn',
    {
      sessionId: state.id,
      userTurnId: params.userTurnId,
      userId: params.userId,
      timestamp: params.timestamp,
      inputConfig: params.inputConfig,
    },
    () => sessionGrant(state),
    AbortSignal.any([state.controller.signal, AbortSignal.timeout(15000)]),
  ).catch(() => null);
  const rpcResult = reply?.result as { accepted?: boolean } | undefined;
  if (rpcResult?.accepted) {
    markRpcDelivered(state, String(params.userTurnId));
  }
}

async function steerTurn(
  state: SessionState,
  machineId: string,
  params: Record<string, unknown>,
  isPaSession = false,
): Promise<ControlTurnResult & { recoveryOwned?: boolean }> {
  const releaseDoc = holdDoc(state);
  try {
    state.steerReceipts ??= new Map();
    const record = (delivery: SteerReceipt['state']) => {
      state.steerReceipts!.set(String(params.userTurnId), {
        targetId: String(params.expectedTurnId),
        state: delivery,
      });
      scheduleEmit(state, state.status);
    };
    record('confirming');
    const reply = await machineRpc(
      state.workspace,
      machineId,
      'session/steer',
      params,
      () => sessionGrant(state),
      AbortSignal.any([state.controller.signal, AbortSignal.timeout(35000)]),
    ).catch((error: unknown): RpcReply => ({
      error: {
        message: error instanceof Error ? error.message : 'control_failed',
      },
    }));
    if (reply.error) {
      record('unknown');
      return { state: 'not_applied', reason: reply.error.message };
    }
    const result = reply.result as
      | { applied?: boolean; disposition?: string; recoveryOwned?: boolean }
      | undefined;
    if (result?.applied !== true) {
      if (
        state.target?.backend !== 'roost' &&
        !result?.recoveryOwned &&
        result?.disposition === 'promotion-failed'
      ) {
        await promoteUndeliveredSteer(state, machineId, params);
        record('waiting');
        return { state: 'not_applied', reason: result.disposition };
      }
      const requeued =
        result?.recoveryOwned === true &&
        ['no-active-turn', 'stale-turn', 'unsupported', 'busy'].includes(
          result.disposition ?? '',
        );
      if (isPaSession && requeued && result?.disposition === 'busy') {
        markRpcDelivered(state, String(params.userTurnId));
      }
      record(requeued ? 'waiting' : 'unknown');
      return {
        state: 'not_applied',
        reason: result?.disposition ?? 'unknown',
        recoveryOwned: result?.recoveryOwned === true,
      };
    }
    record('accepted');
    markRpcDelivered(state, String(params.userTurnId));
    if (state.target?.backend === 'roost') {
      return { state: 'applied' };
    }
    const before = state.doc.version();
    const staged = forkStagedSessionDoc(state.doc);
    let update: Uint8Array | undefined;
    try {
      const history = staged.getList('history');
      let changed = false;
      for (let i = 0; i < history.length; i++) {
        const entry = history.get(i);
        if (
          entry instanceof LoroMap &&
          entry.get('id') === params.userTurnId &&
          entry.get('status') === 'pending_apply'
        ) {
          entry.set('status', 'processing');
          entry.set('read', true);
          const input = entry.get('inputConfig');
          if (input instanceof LoroMap) input.set('_lodyDeliveryKind', 'steer');
          changed = true;
        }
      }
      if (changed) {
        staged.commit();
        update = staged.export({ mode: 'update', from: before });
      }
    } finally {
      staged.free();
    }
    if (update) {
      // Delivery is confirmed even if this redundant display-status append fails.
      // Import as remote update so StreamsCrdt never double-uploads.
      state.doc.import(update);
      persistSessionDocIfManaged(state);
      scheduleEmit(state, state.status);
      await state.client
        .append({
          part: {
            contentType: 'application/octet-stream',
            body: encodeFrame(update),
          },
        })
        .catch(() => {});
    }
    return { state: 'applied' };
  } finally {
    releaseDoc();
  }
}

export function docSnapshot() {
  return active && targetIsCurrent(active) ? snapshot(active) : undefined;
}

export async function editSession(
  args: {
    action: 'read' | 'send';
    sessionId: string;
    expectedUserTurnId: string;
    backgroundTaskId?: string;
    id?: string;
    text?: string;
    retainedIds?: string[];
    attachmentBlocks?: Record<string, any>[];
    quotes?: unknown;
    userId: string;
    billingEntitlement?: BillingEntitlement | null;
  },
  meta: Record<string, any>,
  capability?: Record<string, any>,
): Promise<EditSessionResult> {
  const state = sessions.get(args.sessionId);
  if (!state?.ready || state.sending)
    return { state: 'not_sent', reason: 'session_not_ready' };
  if (!targetIsCurrent(state))
    return { state: 'not_sent', reason: 'workspace_changed' };
  if (args.id && historyHasEntryId(state, args.id))
    return { state: 'accepted', id: args.id };
  let turn: Record<string, any> | undefined;
  if (state.roostWindow) {
    turn = editableUserTurn(
      [...state.roostWindow.turns] as Record<string, any>[],
      meta,
      capability,
    );
  } else {
    const loroHistory = state.doc.getList('history');
    const historyGoalStatus = latestGoalStatusInLoroHistory(loroHistory);
    const effectiveMeta =
      historyGoalStatus !== undefined
        ? { ...meta, latestGoal: { status: historyGoalStatus } }
        : meta;
    const rows = getHistoryIndex(state.doc).getRows();
    let lastUserIndex = -1;
    for (let i = rows.length - 1; i >= 0; i -= 1) {
      if (rows[i]?.role === 'user') {
        lastUserIndex = i;
        break;
      }
    }
    if (lastUserIndex >= 0) {
      const slice: Record<string, any>[] = [];
      for (let prev = lastUserIndex - 1; prev >= 0; prev -= 1) {
        const row = rows[prev];
        if (row?.role === 'user' || row?.role === 'assistant') {
          slice.push(row);
          break;
        }
      }
      const materialized = materializeEntryAt(loroHistory, lastUserIndex);
      if (materialized) {
        slice.push(materialized);
        turn = editableUserTurn(slice, effectiveMeta, capability);
      }
    }
  }
  if (!turn || turn.id !== args.expectedUserTurnId)
    return { state: 'not_sent', reason: 'message_no_longer_editable' };
  if (args.action === 'read') {
    // Quote spans restore into composer cards; the rest is the main text.
    let joined = '';
    const spans: Record<string, any>[] = [];
    for (const item of userTurnItems(turn)) {
      if (item.type !== 'text') continue;
      if (joined) joined += '\n\n';
      const offset = joined.length;
      for (const span of Array.isArray(item.spans) ? item.spans : [])
        if (span && typeof span === 'object')
          spans.push({
            ...span,
            start: span.start + offset,
            end: span.end + offset,
          });
      joined += item.text ?? '';
    }
    const restored = splitMessageQuotes(joined, spans);
    return {
      state: 'ready',
      id: turn.id,
      text: restored.text,
      ...(restored.quotes.length ? { quotes: restored.quotes } : {}),
      attachments: editAttachments(turn),
    };
  }
  if (
    !args.id ||
    args.id === turn.id ||
    !args.userId ||
    typeof args.text !== 'string'
  )
    return { state: 'not_sent', reason: 'invalid_message' };
  const quota = checkTurnQuota(args);
  if (quota.state === 'not_sent') return quota;
  const quotes = messageQuotes(args.quotes);
  if (!quotes) return { state: 'not_sent', reason: 'invalid_message' };
  let inputConfig;
  try {
    inputConfig = replacementInput(
      turn,
      args.text,
      args.retainedIds ?? [],
      args.attachmentBlocks ?? [],
      quotes,
    );
  } catch {
    return { state: 'not_sent', reason: 'invalid_message' };
  }
  state.sending = true;
  let receiptUnconfirmed = false;
  const releaseDoc = holdDoc(state);
  try {
    if (!(await reachable(state)))
      return { state: 'not_sent', reason: 'session_not_ready' };
    // The machine owns the replacement history. Confirm its receipt before
    // the RPC can write/activate it; a failed append discards this replica.
    const before = state.doc.version();
    const stagedReceipt = forkStagedSessionDoc(state.doc);
    let receiptUpdate: Uint8Array | undefined;
    try {
      if (recordHumanInputReceipt(stagedReceipt, args.id, args.userId)) {
        stagedReceipt.commit();
        receiptUpdate = stagedReceipt.export({ mode: 'update', from: before });
      }
    } finally {
      stagedReceipt.free();
    }
    if (receiptUpdate) {
      receiptUnconfirmed = true;
      const result = await appendOnce(state.client, {
        contentType: 'application/octet-stream',
        body: encodeFrame(receiptUpdate),
      });
      if (!result.ok) throw new Error(result.result.code);
      state.doc.import(receiptUpdate);
      persistSessionDocIfManaged(state);
      receiptUnconfirmed = false;
    }

    const response = await machineRpc(
      state.workspace,
      meta.machineId,
      'session/edit-and-resend',
      {
        sessionId: args.sessionId,
        expectedUserTurnId: turn.id,
        replacementUserTurnId: args.id,
        requestedByUserId: args.userId,
        timestamp: new Date().toISOString(),
        inputConfig,
      },
      () => sessionGrant(state),
      AbortSignal.any([state.controller.signal, AbortSignal.timeout(120000)]),
    );
    if (response.error)
      return { state: 'unknown', reason: response.error.message };
    const result = response.result as
      { success?: boolean; error?: { message?: string } } | undefined;
    if (result?.success === true) {
      markRpcDelivered(state, args.id);
      if (args.backgroundTaskId)
        state.backgroundWork = { id: args.backgroundTaskId, turnId: args.id };
      sendObserver(state.id);
      return { state: 'accepted', id: args.id };
    }
    if (result?.success === false)
      return {
        state: 'not_sent',
        reason: result.error?.message ?? 'edit_failed',
      };
    return { state: 'unknown' };
  } catch (error) {
    if (receiptUnconfirmed) {
      resync(state);
      return {
        state: 'not_sent',
        reason: error instanceof Error ? error.message : 'send_failed',
      };
    }
    return { state: 'unknown' };
  } finally {
    state.sending = false;
    scheduleEmit(state, state.status);
    releaseDoc();
  }
}
function scalar(value: unknown) {
  return value instanceof LoroText ? value.toString() : value;
}

type MutableHistoryItem = {
  get(key: string): unknown;
  toJSON(): unknown;
  set(key: string, value: unknown): void;
};

function makePlainListSlotItem(
  items: LoroList,
  index: number,
  initial: Record<string, any>,
): MutableHistoryItem {
  let current = initial;
  return {
    get: (key: string) => current[key],
    toJSON: () => current,
    set: (key: string, value: unknown) => {
      const next = { ...current, [key]: value };
      items.delete(index, 1);
      items.insert(index, next);
      current = next;
    },
  };
}

function makePlainMapArraySlotItem(
  entry: LoroMap,
  initialItems: any[],
  index: number,
  initial: Record<string, any>,
): MutableHistoryItem {
  let currentItems = initialItems;
  let current = initial;
  return {
    get: (key: string) => current[key],
    toJSON: () => current,
    set: (key: string, value: unknown) => {
      const next = { ...current, [key]: value };
      const nextItems = [...currentItems];
      nextItems[index] = next;
      entry.set('items', nextItems);
      currentItems = nextItems;
      current = next;
    },
  };
}

function makePlainHistoryEntrySlotItem(
  history: LoroList,
  entryIndex: number,
  initialEntry: Record<string, any>,
  itemIndex: number,
  initial: Record<string, any>,
): MutableHistoryItem {
  let currentEntry = initialEntry;
  let current = initial;
  return {
    get: (key: string) => current[key],
    toJSON: () => current,
    set: (key: string, value: unknown) => {
      const next = { ...current, [key]: value };
      const nextItems = [
        ...(Array.isArray(currentEntry.items) ? currentEntry.items : []),
      ];
      nextItems[itemIndex] = next;
      const nextEntry = { ...currentEntry, items: nextItems };
      history.delete(entryIndex, 1);
      history.insert(entryIndex, nextEntry);
      currentEntry = nextEntry;
      current = next;
    },
  };
}

function docVersionKey(doc: LoroDoc): string {
  const raw = doc.version().toJSON() as unknown;
  const pairs: Array<[string, number]> =
    raw instanceof Map
      ? [...raw.entries()].map(([k, v]) => [String(k), Number(v)])
      : raw && typeof raw === 'object'
        ? Object.entries(raw as Record<string, unknown>).map(([k, v]) => [
            k,
            Number(v),
          ])
        : [];
  pairs.sort((a, b) => (a[0] < b[0] ? -1 : a[0] > b[0] ? 1 : 0));
  return JSON.stringify(pairs);
}

function unsentKeyTargetsEntry(unsentKey: string, entryId: string): boolean {
  if (unsentKey.startsWith('[')) {
    try {
      const parsed = JSON.parse(unsentKey);
      return (
        Array.isArray(parsed) &&
        (parsed[0] === 'perm' || parsed[0] === 'notice') &&
        parsed[1] === entryId
      );
    } catch {
      return false;
    }
  }
  return parsePendingNoticeEntryId(unsentKey) === entryId;
}

function readPlainNoticeMetaRecord(rawMeta: unknown): Record<string, unknown> {
  if (rawMeta instanceof LoroMap) {
    return rawMeta.toJSON() as Record<string, unknown>;
  }
  if (rawMeta && typeof rawMeta === 'object' && !Array.isArray(rawMeta)) {
    return rawMeta as Record<string, unknown>;
  }
  return {};
}

const PROPOSAL_TERMINAL_OUTCOMES = new Set([
  'saved',
  'created',
  'applied',
  'dismissed',
]);

function isTerminalProposalOutcome(value: unknown): value is string {
  return typeof value === 'string' && PROPOSAL_TERMINAL_OUTCOMES.has(value);
}

function recordInFlightAtomicFrame(
  state: SessionState,
  entryId: string,
  frame: Uint8Array,
): void {
  state.inFlightAtomicFramesByEntry ??= new Map();
  let list = state.inFlightAtomicFramesByEntry.get(entryId);
  if (!list) {
    list = [];
    state.inFlightAtomicFramesByEntry.set(entryId, list);
  }
  if (!list.includes(frame)) {
    list.push(frame);
  }
}

function clearSupersededInFlightAtomicFrames(
  state: SessionState,
  entryId: string,
  confirmedFrame: Uint8Array,
  supersededFrames: readonly Uint8Array[],
): void {
  const list = state.inFlightAtomicFramesByEntry?.get(entryId);
  if (!list) return;
  const drop = new Set<Uint8Array>([confirmedFrame, ...supersededFrames]);
  const remaining = list.filter((frame) => !drop.has(frame));
  if (remaining.length === 0) {
    state.inFlightAtomicFramesByEntry?.delete(entryId);
  } else {
    state.inFlightAtomicFramesByEntry?.set(entryId, remaining);
  }
}

function findDocEntryIndex(doc: LoroDoc, entryId: string): number {
  const history = doc.getList('history');
  const seenEntryIds = new Set<string>();
  for (let i = 0; i < history.length; i++) {
    const entry = history.get(i);
    const fallbackEntryId = entryFallbackIdentity(history, i);
    const rawEntryIdVal =
      entry instanceof LoroMap ? scalar(entry.get('id')) : (entry as any)?.id;
    const resolvedEntryId = uniqueEntryId(
      seenEntryIds,
      rawEntryIdVal,
      fallbackEntryId,
      i,
    );
    if (resolvedEntryId === entryId) return i;
  }
  return -1;
}

/**
 * Causally supersedes unconfirmed in-flight atomic Loro frames on `entryId` so
 * that even if an earlier timed-out `append` lands on the server AFTER a remote
 * sync observed `V0`, its CRDT list/map op is already in `stagedDoc`'s causal
 * history and tombstoned/overwritten back to `confirmedDoc`'s baseline.
 */
function supersedePriorAtomicFramesInStage(
  confirmedDoc: LoroDoc,
  stagedDoc: LoroDoc,
  entryId: string,
  priorFrames: readonly Uint8Array[],
): void {
  if (priorFrames.length === 0) return;
  const entryIdx = findDocEntryIndex(confirmedDoc, entryId);
  if (entryIdx < 0) {
    for (const frame of priorFrames) stagedDoc.import(frame);
    return;
  }
  const confirmedHistory = confirmedDoc.getList('history');
  const confirmedEntry = confirmedHistory.get(entryIdx);
  if (!(confirmedEntry instanceof LoroMap)) {
    if (!confirmedEntry || typeof confirmedEntry !== 'object') return;
    const confirmedClone = structuredClone(confirmedEntry);
    const keepHistoryOpIds = new Set<string>();
    for (let i = 0; i < confirmedHistory.length; i++) {
      if (i !== entryIdx) {
        keepHistoryOpIds.add(identityAt(confirmedHistory, i));
      }
    }
    const anchorBeforeOpId =
      entryIdx > 0 ? identityAt(confirmedHistory, entryIdx - 1) : null;
    for (const frame of priorFrames) {
      stagedDoc.import(frame);
    }
    const stagedHistory = stagedDoc.getList('history');
    for (let i = stagedHistory.length - 1; i >= 0; i--) {
      if (!keepHistoryOpIds.has(identityAt(stagedHistory, i))) {
        stagedHistory.delete(i, 1);
      }
    }
    let insertIdx = 0;
    if (anchorBeforeOpId !== null) {
      let anchorIdx = -1;
      for (let i = 0; i < stagedHistory.length; i++) {
        if (identityAt(stagedHistory, i) === anchorBeforeOpId) {
          anchorIdx = i;
          break;
        }
      }
      insertIdx =
        anchorIdx >= 0
          ? anchorIdx + 1
          : Math.min(entryIdx, stagedHistory.length);
    }
    stagedHistory.insert(insertIdx, confirmedClone);
    stagedDoc.commit();
    return;
  }

  const confirmedEntryMapId = confirmedEntry.id;
  const confirmedItems = confirmedEntry.get('items');
  if (Array.isArray(confirmedItems)) {
    const confirmedItemsClone = structuredClone(confirmedItems);
    for (const frame of priorFrames) {
      stagedDoc.import(frame);
    }
    const stagedHistory = stagedDoc.getList('history');
    let stagedEntry: LoroMap | undefined;
    for (let i = 0; i < stagedHistory.length; i++) {
      const candidate = stagedHistory.get(i);
      if (
        candidate instanceof LoroMap &&
        candidate.id === confirmedEntryMapId
      ) {
        stagedEntry = candidate;
        break;
      }
    }
    if (!stagedEntry) {
      const idx = findDocEntryIndex(stagedDoc, entryId);
      const fallback = idx >= 0 ? stagedHistory.get(idx) : undefined;
      if (fallback instanceof LoroMap) stagedEntry = fallback;
    }
    if (stagedEntry) {
      stagedEntry.set('items', confirmedItemsClone);
      stagedDoc.commit();
    }
    return;
  }

  if (confirmedItems instanceof LoroList) {
    const confirmedSlots: Array<
      { isMap: true; opId: string } | { isMap: false; plainClone: unknown }
    > = [];
    for (let j = 0; j < confirmedItems.length; j++) {
      const elem = confirmedItems.get(j);
      if (elem instanceof LoroMap) {
        confirmedSlots.push({
          isMap: true,
          opId: identityAt(confirmedItems, j),
        });
      } else {
        confirmedSlots.push({
          isMap: false,
          plainClone: structuredClone(elem),
        });
      }
    }
    for (const frame of priorFrames) {
      stagedDoc.import(frame);
    }
    const stagedHistory = stagedDoc.getList('history');
    let stagedEntry: LoroMap | undefined;
    for (let i = 0; i < stagedHistory.length; i++) {
      const candidate = stagedHistory.get(i);
      if (
        candidate instanceof LoroMap &&
        candidate.id === confirmedEntryMapId
      ) {
        stagedEntry = candidate;
        break;
      }
    }
    const stagedItems = stagedEntry?.get('items');
    if (stagedItems instanceof LoroList) {
      for (let k = stagedItems.length - 1; k >= 0; k--) {
        if (!(stagedItems.get(k) instanceof LoroMap)) {
          stagedItems.delete(k, 1);
        }
      }
      for (let j = 0; j < confirmedSlots.length; j++) {
        const slot = confirmedSlots[j]!;
        if (!slot.isMap) {
          stagedItems.insert(Math.min(j, stagedItems.length), slot.plainClone);
        }
      }
      stagedDoc.commit();
    }
  }
}

function reconcileUnsentEntryStateOnDoc(
  state: SessionState,
  entryId: string,
): boolean {
  let changed = false;
  for (const [k, pending] of [...state.unsent.entries()]) {
    if (!unsentKeyTargetsEntry(k, entryId)) continue;
    let parsed: unknown;
    if (k.startsWith('[')) {
      try {
        parsed = JSON.parse(k);
      } catch {
        continue;
      }
    }
    if (
      Array.isArray(parsed) &&
      parsed[0] === 'perm' &&
      typeof parsed[1] === 'string' &&
      typeof parsed[2] === 'string' &&
      typeof parsed[3] === 'string'
    ) {
      const [, eId, itemId, reqId] = parsed;
      const located = locateDocItem(state.doc, eId, itemId);
      const reqRaw = located?.item.get('permissionRequest');
      const req: any =
        reqRaw instanceof LoroMap ? reqRaw.toJSON() : (reqRaw ?? undefined);
      if (!located || !req || req.requestId !== reqId || req.outcome != null) {
        state.unsent.delete(k);
        changed = true;
      }
      continue;
    }
    if (
      Array.isArray(parsed) &&
      parsed[0] === 'notice' &&
      typeof parsed[1] === 'string' &&
      typeof parsed[2] === 'string'
    ) {
      const [, eId, itemId] = parsed;
      const located = locateDocItem(state.doc, eId, itemId);
      if (!located || scalar(located.item.get('type')) !== 'system_notice') {
        state.unsent.delete(k);
        changed = true;
        continue;
      }
      const currentMeta = readPlainNoticeMetaRecord(located.item.get('meta'));
      const applied = Object.entries(pending.outcome).every(
        ([field, val]) => currentMeta[field] === val,
      );
      const terminalSettled =
        isTerminalProposalOutcome(pending.outcome.outcome) &&
        isTerminalProposalOutcome(currentMeta.outcome);
      if (applied || terminalSettled) {
        state.unsent.delete(k);
        changed = true;
      }
    }
  }
  return changed;
}

async function syncAtomicUnsentFromRemoteIfNeeded(
  state: SessionState,
  entryId: string,
  currentKey: string,
  canReuseIdenticalCachedFrame: boolean,
  options?: { syncSameKeyUncertainNonAtomic?: boolean },
): Promise<void> {
  reconcileUnsentEntryStateOnDoc(state, entryId);
  const priorFrames = state.inFlightAtomicFramesByEntry?.get(entryId) ?? [];
  const cachedCurrent = state.unsent.get(currentKey);
  let needsRemoteDisambiguation = false;
  if (priorFrames.length > 0) {
    const isSoleIdenticalFrame =
      canReuseIdenticalCachedFrame &&
      cachedCurrent !== undefined &&
      priorFrames.length === 1 &&
      priorFrames[0] === cachedCurrent.update;
    if (!isSoleIdenticalFrame) {
      needsRemoteDisambiguation = true;
    }
  }
  if (!needsRemoteDisambiguation) {
    for (const [k, pending] of state.unsent) {
      if (
        pending.ackUncertain === false ||
        !unsentKeyTargetsEntry(k, entryId)
      ) {
        continue;
      }
      if (!pending.atomicAncestor) {
        if (
          options?.syncSameKeyUncertainNonAtomic &&
          k === currentKey &&
          !canReuseIdenticalCachedFrame
        ) {
          needsRemoteDisambiguation = true;
          break;
        }
        continue;
      }
      if (canReuseIdenticalCachedFrame && k === currentKey) {
        continue;
      }
      needsRemoteDisambiguation = true;
      break;
    }
  }
  if (!needsRemoteDisambiguation) return;

  let remote: LoroDoc;
  try {
    remote = await syncRemoteSessionDoc(state, state.controller.signal, () => {
      if (sessions.get(state.id) !== state || !targetIsCurrent(state)) {
        throw new Error('session_not_ready');
      }
    });
  } catch (error) {
    if (
      sessions.get(state.id) !== state ||
      !targetIsCurrent(state) ||
      (error instanceof Error && error.message === 'session_not_ready')
    ) {
      throw new Error('session_not_ready');
    }
    throw new Error('upload_failed');
  }
  try {
    mergeConfirmedRemote(state, remote);
  } finally {
    remote.free();
  }
  if (sessions.get(state.id) !== state || !targetIsCurrent(state)) {
    throw new Error('session_not_ready');
  }
  const pruned = reconcileUnsentEntryStateOnDoc(state, entryId);
  if (pruned) {
    persistSessionDocIfManaged(state);
    if (active === state) scheduleEmit(state, 'live');
  }
}

function withEntryMutationLock<T>(
  state: SessionState,
  entryId: string,
  fn: () => Promise<T>,
): Promise<T> {
  state.inFlightEntryMutations ??= new Map();
  const prev = state.inFlightEntryMutations.get(entryId) ?? Promise.resolve();
  const next = prev.catch(() => {}).then(fn);
  state.inFlightEntryMutations.set(entryId, next);
  return next.finally(() => {
    if (state.inFlightEntryMutations?.get(entryId) === next) {
      state.inFlightEntryMutations.delete(entryId);
    }
  });
}

type LocatedDocItem = {
  item: MutableHistoryItem;
  atomicAncestor: boolean;
};

function locateDocItem(
  doc: LoroDoc,
  entryId: string,
  itemId: string,
): LocatedDocItem | undefined {
  const history = doc.getList('history');
  const seenEntryIds = new Set<string>();
  for (let i = 0; i < history.length; i++) {
    const entry = history.get(i);
    const fallbackEntryId = entryFallbackIdentity(history, i);
    const rawEntryIdVal =
      entry instanceof LoroMap ? scalar(entry.get('id')) : (entry as any)?.id;
    const rawEntryId = String(rawEntryIdVal ?? fallbackEntryId);
    const resolvedEntryId = uniqueEntryId(
      seenEntryIds,
      rawEntryIdVal,
      fallbackEntryId,
      i,
    );
    if (resolvedEntryId !== entryId) continue;
    if (!(entry instanceof LoroMap)) {
      if (!entry || typeof entry !== 'object') return undefined;
      const rawEntry = entry as Record<string, any>;
      if (!Array.isArray(rawEntry.items)) return undefined;
      const seenItemIds = new Set<string>();
      for (let j = 0; j < rawEntry.items.length; j++) {
        const item = rawEntry.items[j];
        const fallbackItemId = itemFallbackIdentity(
          history,
          i,
          rawEntryId,
          rawEntry.items,
          j,
        );
        if (!item || typeof item !== 'object') {
          uniqueItemId(seenItemIds, fallbackItemId, fallbackItemId, j);
          continue;
        }
        const candidate =
          item.type === 'tool_call' &&
          typeof item.toolCallId === 'string' &&
          item.toolCallId.length > 0
            ? item.toolCallId
            : fallbackItemId;
        const resolvedItemId = uniqueItemId(
          seenItemIds,
          candidate,
          fallbackItemId,
          j,
        );
        if (resolvedItemId === itemId) {
          return {
            item: makePlainHistoryEntrySlotItem(
              history,
              i,
              rawEntry,
              j,
              item as Record<string, any>,
            ),
            atomicAncestor: true,
          };
        }
      }
      return undefined;
    }
    const items = entry.get('items');
    if (items instanceof LoroList) {
      const seenItemIds = new Set<string>();
      for (let j = 0; j < items.length; j++) {
        const item = items.get(j);
        const fallbackItemId = itemFallbackIdentity(
          history,
          i,
          rawEntryId,
          items,
          j,
        );
        const itemType =
          item instanceof LoroMap
            ? scalar(item.get('type'))
            : (item as any)?.type;
        const callId =
          item instanceof LoroMap
            ? scalar(item.get('toolCallId'))
            : (item as any)?.toolCallId;
        const candidate =
          itemType === 'tool_call' &&
          typeof callId === 'string' &&
          callId.length > 0
            ? callId
            : fallbackItemId;
        const resolvedItemId = uniqueItemId(
          seenItemIds,
          candidate,
          fallbackItemId,
          j,
        );
        if (resolvedItemId === itemId) {
          if (item instanceof LoroMap) {
            return { item, atomicAncestor: false };
          }
          if (item && typeof item === 'object') {
            return {
              item: makePlainListSlotItem(
                items,
                j,
                item as Record<string, any>,
              ),
              atomicAncestor: true,
            };
          }
          return undefined;
        }
      }
      return undefined;
    }
    if (Array.isArray(items)) {
      const seenItemIds = new Set<string>();
      for (let j = 0; j < items.length; j++) {
        const item = items[j];
        const fallbackItemId = itemFallbackIdentity(
          history,
          i,
          rawEntryId,
          items,
          j,
        );
        if (!item || typeof item !== 'object') {
          uniqueItemId(seenItemIds, fallbackItemId, fallbackItemId, j);
          continue;
        }
        const candidate =
          item.type === 'tool_call' &&
          typeof item.toolCallId === 'string' &&
          item.toolCallId.length > 0
            ? item.toolCallId
            : fallbackItemId;
        const resolvedItemId = uniqueItemId(
          seenItemIds,
          candidate,
          fallbackItemId,
          j,
        );
        if (resolvedItemId === itemId) {
          return {
            item: makePlainMapArraySlotItem(
              entry,
              items,
              j,
              item as Record<string, any>,
            ),
            atomicAncestor: true,
          };
        }
      }
    }
    return undefined;
  }
  return undefined;
}
function locateEntryAndItem(
  entryId: string,
  itemId: string,
  targetState: SessionState | undefined = active,
) {
  const state = targetState;
  if (!state || state.docFreed) return undefined;
  const history = historyList(state);
  const docHistory = state.doc.getList('history');
  const isRoost = Boolean(state.roostWindow);
  const backingHistory = isRoost ? undefined : docHistory;
  const seenEntryIds = new Set<string>();
  for (let i = 0; i < history.length; i++) {
    const entry = history.get(i);
    if (!(entry instanceof LoroMap) && entry && typeof entry === 'object') {
      const raw = entry as Record<string, any>;
      const fallbackEntryId = entryFallbackIdentity(backingHistory, i);
      const rawEntryId = String(raw.id ?? fallbackEntryId);
      const resolvedEntryId = uniqueEntryId(
        seenEntryIds,
        raw.id,
        fallbackEntryId,
        i,
      );
      if (resolvedEntryId !== entryId) continue;
      if (!Array.isArray(raw.items)) return undefined;
      const seenItemIds = new Set<string>();
      for (let j = 0; j < raw.items.length; j++) {
        const item = raw.items[j];
        const fallbackItemId = itemFallbackIdentity(
          backingHistory,
          i,
          rawEntryId,
          raw.items,
          j,
        );
        if (!item || typeof item !== 'object') {
          uniqueItemId(seenItemIds, fallbackItemId, fallbackItemId, j);
          continue;
        }
        const candidate =
          item.type === 'tool_call' &&
          typeof item.toolCallId === 'string' &&
          item.toolCallId.length > 0
            ? item.toolCallId
            : fallbackItemId;
        const resolvedItemId = uniqueItemId(
          seenItemIds,
          candidate,
          fallbackItemId,
          j,
        );
        if (resolvedItemId === itemId)
          return {
            rawEntryId,
            detailEntryKey: undefined,
            parentDetailKey: undefined,
            usePayloadDetailDigest: true,
            item: {
              get: (key: string) => item[key],
              toJSON: () => item,
              set: () => {
                throw new Error('readonly_history');
              },
            },
          };
      }
      return undefined;
    }
    const fallbackEntryId = entryFallbackIdentity(backingHistory, i);
    const rawId =
      entry instanceof LoroMap ? scalar(entry.get('id')) : undefined;
    const resolvedEntryId = uniqueEntryId(
      seenEntryIds,
      rawId,
      fallbackEntryId,
      i,
    );
    if (!(entry instanceof LoroMap) || resolvedEntryId !== entryId) continue;
    const rawEntryId = String(rawId ?? fallbackEntryId);
    const items = entry.get('items');
    if (items instanceof LoroList) {
      const seenItemIds = new Set<string>();
      for (let j = 0; j < items.length; j++) {
        const item = items.get(j);
        const fallbackItemId = itemFallbackIdentity(
          backingHistory,
          i,
          rawEntryId,
          items,
          j,
        );
        // Desktop writes toolCallId as LoroText; the projection reads it via toJSON.
        const itemType =
          item instanceof LoroMap
            ? scalar(item.get('type'))
            : (item as any)?.type;
        const callId =
          item instanceof LoroMap
            ? scalar(item.get('toolCallId'))
            : (item as any)?.toolCallId;
        const candidate =
          itemType === 'tool_call' &&
          typeof callId === 'string' &&
          callId.length > 0
            ? callId
            : fallbackItemId;
        const resolvedItemId = uniqueItemId(
          seenItemIds,
          candidate,
          fallbackItemId,
          j,
        );
        if (resolvedItemId === itemId) {
          if (item instanceof LoroMap) {
            return {
              rawEntryId,
              detailEntryKey: fallbackEntryId,
              parentDetailKey: fallbackItemId,
              usePayloadDetailDigest: false,
              item,
            };
          }
          if (item && typeof item === 'object') {
            const plainObj = item as Record<string, any>;
            return {
              rawEntryId,
              detailEntryKey: undefined,
              parentDetailKey: undefined,
              usePayloadDetailDigest: true,
              item: {
                get: (key: string) => plainObj[key],
                toJSON: () => plainObj,
                set: () => {
                  throw new Error('readonly_history');
                },
              },
            };
          }
          return undefined;
        }
      }
      return undefined;
    }
    if (Array.isArray(items)) {
      const seenItemIds = new Set<string>();
      for (let j = 0; j < items.length; j++) {
        const item = items[j];
        const fallbackItemId = itemFallbackIdentity(
          backingHistory,
          i,
          rawEntryId,
          items,
          j,
        );
        if (!item || typeof item !== 'object') {
          uniqueItemId(seenItemIds, fallbackItemId, fallbackItemId, j);
          continue;
        }
        const candidate =
          item.type === 'tool_call' &&
          typeof item.toolCallId === 'string' &&
          item.toolCallId.length > 0
            ? item.toolCallId
            : fallbackItemId;
        const resolvedItemId = uniqueItemId(
          seenItemIds,
          candidate,
          fallbackItemId,
          j,
        );
        if (resolvedItemId === itemId) {
          return {
            rawEntryId,
            detailEntryKey: undefined,
            parentDetailKey: undefined,
            usePayloadDetailDigest: true,
            item: {
              get: (key: string) => item[key],
              toJSON: () => item,
              set: () => {
                throw new Error('readonly_history');
              },
            },
          };
        }
      }
    }
    return undefined;
  }
  return undefined;
}
function locateItem(
  entryId: string,
  itemId: string,
  targetState: SessionState | undefined = active,
) {
  return locateEntryAndItem(entryId, itemId, targetState)?.item;
}
const DETAIL_LIMIT = 512 * 1024;
function locateRunItem(
  entryId: string,
  itemId: string,
  targetState: SessionState | undefined = active,
) {
  const path = decodeSubagentChildItemId(itemId);
  if (!path) return;
  const parent: any = locateItem(entryId, path[0], targetState)?.toJSON();
  if (parent?.type !== 'subagent_task' || !Array.isArray(parent.run?.items))
    return;
  const seenChildIds = new Set<string>();
  for (let index = 0; index < parent.run.items.length; index += 1) {
    const item = parent.run.items[index];
    if (!['text', 'thought', 'tool_call', 'plan'].includes(item?.type)) {
      continue;
    }
    const fallbackChildId = `run:${index}`;
    const candidate =
      item?.type === 'tool_call' &&
      typeof item.toolCallId === 'string' &&
      item.toolCallId.length > 0
        ? item.toolCallId
        : fallbackChildId;
    const resolvedChildId = uniqueItemId(
      seenChildIds,
      candidate,
      fallbackChildId,
      index,
      { allowSubagentEncodedShape: true },
    );
    if (resolvedChildId === path[1]) return item;
  }
  return undefined;
}
export async function itemDetail(args: {
  sessionId: string;
  entryId: string;
  itemId: string;
  cursor?: string;
  /** Reads every step of a sub-agent run instead of content blocks. */
  run?: boolean;
}) {
  if (!active || active.id !== args.sessionId || !active.ready)
    throw new Error('session_not_ready');
  if (!targetIsCurrent(active)) throw new Error('workspace_changed');
  const isSubagentChild = decodeSubagentChildItemId(args.itemId) !== null;
  const located = isSubagentChild
    ? undefined
    : locateEntryAndItem(args.entryId, args.itemId);
  const item = located?.item;
  if (args.run && item)
    return {
      itemId: args.itemId,
      rev: itemRev(active.doc, args.entryId, args.itemId),
      run:
        subagentRun(active.doc, args.entryId, args.itemId, item, {
          detailEntryKey: located?.detailEntryKey,
          parentDetailKey: located?.parentDetailKey,
          usePayloadDetailDigest: located?.usePayloadDetailDigest,
        }) ?? null,
      blocks: [] as unknown[],
      rawInput: undefined as unknown,
      rawOutput: undefined as unknown,
      options: undefined as unknown,
      outcome: undefined as unknown,
      truncated: false,
      nextCursor: undefined as string | undefined,
    };
  const raw: any = isSubagentChild
    ? locateRunItem(args.entryId, args.itemId)
    : item?.toJSON();
  if (!raw) throw new Error('item_not_found');
  const content: unknown[] = Array.isArray(raw.content) ? raw.content : [];
  const start = Math.max(0, Number(args.cursor ?? 0) || 0);
  const blocks: unknown[] = [];
  let size = 0;
  let next = content.length;
  for (let i = start; i < content.length; i++) {
    const bytes = JSON.stringify(content[i]).length;
    if (blocks.length && size + bytes > DETAIL_LIMIT) {
      next = i;
      break;
    }
    blocks.push(content[i]);
    size += bytes;
  }
  const truncated = next < content.length;
  return {
    itemId: args.itemId,
    rev: itemRev(active.doc, args.entryId, args.itemId),
    blocks,
    rawInput: raw.rawInput,
    rawOutput: raw.rawOutput,
    options: raw.permissionRequest?.options,
    outcome: raw.permissionRequest?.outcome,
    truncated,
    nextCursor: truncated ? String(next) : undefined,
  };
}
type EvaluatedPermissionSelection =
  | { status: 'stale' }
  | { status: 'invalid_option' }
  | { status: 'invalid_answers' }
  | {
      status: 'ok';
      outcome: Record<string, unknown>;
      selectionSignature: string;
    };

function evaluatePermissionSelection(
  item: { get(key: string): unknown } | undefined,
  current: any,
  args: {
    requestId: string;
    optionId: string;
    answers?: unknown;
  },
): EvaluatedPermissionSelection {
  if (!item || !current || current.requestId !== args.requestId) {
    return { status: 'stale' };
  }
  const options: any[] = Array.isArray(current.options) ? current.options : [];
  const selected = options.find((o) => o?.optionId === args.optionId);
  if (!selected) {
    return { status: 'invalid_option' };
  }
  const selectedKind =
    typeof selected.kind === 'string' ? selected.kind : undefined;
  const isReject = Boolean(selectedKind?.startsWith('reject'));
  const itemKind = scalar(item.get('kind'));
  const reqKind = typeof current.kind === 'string' ? current.kind : undefined;
  const isAskQuestion =
    reqKind === 'ask_user_question' || itemKind === 'ask_user_question';
  const meta = parseQuestionMeta(current._meta);
  if (!meta && isAskQuestion && !isReject) {
    return { status: 'invalid_answers' };
  }
  let outcome: Record<string, unknown> = {
    outcome: 'selected',
    optionId: args.optionId,
  };
  if (meta && !isReject) {
    try {
      outcome = questionOutcome(args.optionId, meta, args.answers);
    } catch {
      return { status: 'invalid_answers' };
    }
  }
  const selectionSignature = JSON.stringify([
    args.requestId,
    args.optionId,
    selectedKind ?? null,
    isReject,
    isAskQuestion,
    meta ?? null,
    outcome,
  ]);
  return {
    status: 'ok',
    outcome,
    selectionSignature,
  };
}

export async function respondPermission(args: {
  sessionId: string;
  entryId: string;
  itemId: string;
  requestId: string;
  optionId: string;
  answers?: unknown;
}) {
  const state = active;
  if (!state || state.id !== args.sessionId || !sessionControlsReady(state))
    throw new Error('session_not_ready');
  if (!targetIsCurrent(state)) throw new Error('workspace_changed');
  const located = locateEntryAndItem(args.entryId, args.itemId, state);
  const item = located?.item;
  const targetTurnId = located?.rawEntryId ?? args.entryId;
  const request = item?.get('permissionRequest');
  const current: any =
    request instanceof LoroMap ? request.toJSON() : (request ?? undefined);
  const initialEval = evaluatePermissionSelection(item, current, args);
  if (initialEval.status === 'stale') return { state: 'stale' as const };
  if (initialEval.status === 'invalid_option') {
    throw new Error('invalid_option');
  }
  if (initialEval.status === 'invalid_answers') {
    throw new Error('invalid_answers');
  }
  const key = pendingPermissionKey(args.entryId, args.itemId, args.requestId);
  const outcome = initialEval.outcome;
  const initialSelectionSignature = initialEval.selectionSignature;
  const isRoost = state.target?.backend === 'roost';
  const roostUnsentOutcome = isRoost
    ? state.roostUnsentPermissions?.get(key)
    : undefined;
  if (current.outcome != null) {
    if (!samePermissionOutcome(current.outcome, outcome))
      return { state: 'conflict' as const };
    if (isRoost) {
      if (!roostUnsentOutcome) return { state: 'accepted' as const };
    } else {
      // Loro stages updates on a forked doc and only imports onto `state.doc` after upload succeeds
      // or via remote sync; a matching outcome already on `state.doc` is already durable on server.
      state.unsent.delete(key);
      return { state: 'accepted' as const };
    }
  }
  state.inFlightPermissions ??= new Map();
  const inFlight = state.inFlightPermissions.get(key);
  if (inFlight) {
    if (!samePermissionOutcome(inFlight.outcome, outcome)) {
      return { state: 'conflict' as const };
    }
    return inFlight.promise;
  }
  if (isRoost) {
    if (
      roostUnsentOutcome &&
      !samePermissionOutcome(roostUnsentOutcome, outcome)
    ) {
      return { state: 'conflict' as const };
    }
    const reader = state.roostReader;
    if (!reader) throw new Error('session_not_ready');
    const runRoost = (async (): Promise<{
      state: 'accepted' | 'conflict' | 'stale';
    }> => {
      try {
        state.roostUnsentPermissions ??= new Map();
        const alreadyWritten = state.roostUnsentPermissions.has(key);
        if (!alreadyWritten) {
          state.roostUnsentPermissions.set(key, outcome);
          let accepted = false;
          try {
            accepted = await reader.respondPermission(args.requestId, outcome, {
              turnId: targetTurnId,
            });
          } catch (error) {
            state.roostUnsentPermissions.delete(key);
            throw error;
          }
          if (!accepted) {
            state.roostUnsentPermissions.delete(key);
            return { state: 'stale' as const };
          }
        } else {
          reader.wake();
        }
        const uploaded = await reader.waitForUploadAck(
          15_000,
          state.controller.signal,
          { resumeWriteBlocked: true },
        );
        if (!uploaded) throw new Error('upload_failed');
        state.roostUnsentPermissions.delete(key);
        if (active === state) {
          scheduleEmit(state, state.ready ? 'live' : state.status);
        }
        return { state: 'accepted' as const };
      } catch (error) {
        if (error instanceof RoostCloudHistoryRequestError) {
          throw new Error('upload_failed');
        }
        throw error;
      }
    })();
    state.inFlightPermissions.set(key, { outcome, promise: runRoost });
    try {
      return await runRoost;
    } finally {
      if (state.inFlightPermissions.get(key)?.promise === runRoost) {
        state.inFlightPermissions.delete(key);
      }
      settleBackgroundSessionAfterControlMutation(state);
    }
  }
  const existingUnsent = state.unsent.get(key);
  if (
    existingUnsent &&
    !samePermissionOutcome(existingUnsent.outcome, outcome)
  ) {
    return { state: 'conflict' as const };
  }
  const run = withEntryMutationLock(
    state,
    args.entryId,
    async (): Promise<{
      state: 'accepted' | 'conflict' | 'stale';
    }> => {
      const releaseDoc = holdDoc(state);
      try {
        if (sessions.get(state.id) !== state || !targetIsCurrent(state)) {
          throw new Error('session_not_ready');
        }
        const initialCached = state.unsent.get(key);
        const canReuseInitialFrame = Boolean(
          initialCached &&
          samePermissionOutcome(initialCached.outcome, outcome) &&
          initialCached.selectionSignature === initialSelectionSignature &&
          (!initialCached.atomicAncestor ||
            initialCached.baseVersion === docVersionKey(state.doc)),
        );
        await syncAtomicUnsentFromRemoteIfNeeded(
          state,
          args.entryId,
          key,
          canReuseInitialFrame,
          { syncSameKeyUncertainNonAtomic: true },
        );
        if (sessions.get(state.id) !== state || !targetIsCurrent(state)) {
          throw new Error('session_not_ready');
        }
        const liveItem = locateEntryAndItem(
          args.entryId,
          args.itemId,
          state,
        )?.item;
        const liveReqRaw = liveItem?.get('permissionRequest');
        const liveReq: any =
          liveReqRaw instanceof LoroMap
            ? liveReqRaw.toJSON()
            : (liveReqRaw ?? undefined);
        if (!liveItem || !liveReq || liveReq.requestId !== args.requestId) {
          state.unsent.delete(key);
          return { state: 'stale' as const };
        }
        const liveEval = evaluatePermissionSelection(liveItem, liveReq, args);
        if (liveReq.outcome != null) {
          if (!samePermissionOutcome(liveReq.outcome, outcome)) {
            return { state: 'conflict' as const };
          }
          if (
            liveEval.status !== 'ok' ||
            liveEval.selectionSignature !== initialSelectionSignature
          ) {
            state.unsent.delete(key);
            return { state: 'stale' as const };
          }
          state.unsent.delete(key);
          return { state: 'accepted' as const };
        }
        if (
          liveEval.status !== 'ok' ||
          liveEval.selectionSignature !== initialSelectionSignature
        ) {
          state.unsent.delete(key);
          return { state: 'stale' as const };
        }

        let update: Uint8Array;
        let baseVersion: string;
        let atomicAncestor: boolean;
        const currentVersion = docVersionKey(state.doc);
        const priorAtomicFrames = [
          ...(state.inFlightAtomicFramesByEntry?.get(args.entryId) ?? []),
        ];
        const cachedUnsent = state.unsent.get(key);
        const canReuseCachedAfterSync = Boolean(
          cachedUnsent &&
          samePermissionOutcome(cachedUnsent.outcome, outcome) &&
          cachedUnsent.selectionSignature === initialSelectionSignature &&
          (!cachedUnsent.atomicAncestor ||
            (cachedUnsent.baseVersion === currentVersion &&
              (priorAtomicFrames.length === 0 ||
                (priorAtomicFrames.length === 1 &&
                  priorAtomicFrames[0] === cachedUnsent.update)))),
        );
        let supersededFrames: Uint8Array[] = [];
        if (canReuseCachedAfterSync && cachedUnsent) {
          update = cachedUnsent.update;
          baseVersion = cachedUnsent.baseVersion;
          atomicAncestor = cachedUnsent.atomicAncestor;
          if (atomicAncestor) {
            supersededFrames = [update];
          }
        } else {
          const before = state.doc.version();
          baseVersion = currentVersion;
          const staged = forkStagedSessionDoc(state.doc);
          try {
            if (priorAtomicFrames.length > 0) {
              supersedePriorAtomicFramesInStage(
                state.doc,
                staged,
                args.entryId,
                priorAtomicFrames,
              );
              supersededFrames = priorAtomicFrames;
            }
            const stagedLocated = locateDocItem(
              staged,
              args.entryId,
              args.itemId,
            );
            if (!stagedLocated) return { state: 'stale' as const };
            atomicAncestor =
              stagedLocated.atomicAncestor || priorAtomicFrames.length > 0;
            const stagedItem = stagedLocated.item;
            const stagedRequest = stagedItem.get('permissionRequest');
            const stagedCurrent: any =
              stagedRequest instanceof LoroMap
                ? stagedRequest.toJSON()
                : (stagedRequest ?? undefined);
            const stagedEval = evaluatePermissionSelection(
              stagedItem,
              stagedCurrent,
              args,
            );
            if (
              stagedEval.status !== 'ok' ||
              stagedEval.selectionSignature !== initialSelectionSignature
            ) {
              return { state: 'stale' as const };
            }
            if (stagedRequest instanceof LoroMap) {
              stagedRequest.set('outcome', outcome);
            } else {
              stagedItem.set('permissionRequest', {
                ...stagedCurrent,
                outcome,
              });
            }
            staged.commit();
            update = staged.export({ mode: 'update', from: before });
          } finally {
            staged.free();
          }
        }
        // Register before awaiting: a thrown transport error also needs explicit retry.
        state.unsent.set(key, {
          update,
          outcome,
          baseVersion,
          atomicAncestor,
          ackUncertain: true,
          selectionSignature: initialSelectionSignature,
        });
        if (atomicAncestor) {
          recordInFlightAtomicFrame(state, args.entryId, update);
        }
        let result: Awaited<ReturnType<typeof state.client.append>>;
        try {
          result = await state.client.append({
            part: {
              contentType: 'application/octet-stream',
              body: encodeFrame(update),
            },
          });
        } catch (error) {
          state.unsent.set(key, {
            update,
            outcome,
            baseVersion,
            atomicAncestor,
            ackUncertain: true,
            selectionSignature: initialSelectionSignature,
          });
          throw error;
        }
        if (!result.ok) {
          // `append` can return `!result.ok` on timeouts or lost ACKs where the server
          // already applied the frame; keep `ackUncertain: true` until a remote sync disambiguates.
          state.unsent.set(key, {
            update,
            outcome,
            baseVersion,
            atomicAncestor,
            ackUncertain: true,
            selectionSignature: initialSelectionSignature,
          });
          throw new Error('upload_failed');
        }
        if (!targetIsCurrent(state)) {
          throw new Error('workspace_changed');
        }
        if (
          sessions.get(state.id) !== state ||
          state.controller.signal.aborted ||
          state.docFreed
        ) {
          throw new Error('session_not_ready');
        }
        state.doc.import(update);
        if (atomicAncestor) {
          clearSupersededInFlightAtomicFrames(
            state,
            args.entryId,
            update,
            supersededFrames,
          );
        }
        const mergedItem = locateEntryAndItem(
          args.entryId,
          args.itemId,
          state,
        )?.item;
        const mergedReqRaw = mergedItem?.get('permissionRequest');
        const mergedReq: any =
          mergedReqRaw instanceof LoroMap
            ? mergedReqRaw.toJSON()
            : (mergedReqRaw ?? undefined);
        if (
          !mergedItem ||
          !mergedReq ||
          mergedReq.requestId !== args.requestId
        ) {
          state.unsent.delete(key);
          return { state: 'stale' as const };
        }
        const mergedEval = evaluatePermissionSelection(
          mergedItem,
          mergedReq,
          args,
        );
        if (
          mergedEval.status !== 'ok' ||
          mergedEval.selectionSignature !== initialSelectionSignature
        ) {
          state.unsent.delete(key);
          return { state: 'stale' as const };
        }
        if (!samePermissionOutcome(mergedReq.outcome, outcome)) {
          state.unsent.delete(key);
          return { state: 'conflict' as const };
        }
        persistSessionDocIfManaged(state);
        state.unsent.delete(key);
        if (active === state) scheduleEmit(state, 'live');
        return { state: 'accepted' as const };
      } finally {
        releaseDoc();
      }
    },
  );
  state.inFlightPermissions.set(key, { outcome, promise: run });
  try {
    return await run;
  } finally {
    if (state.inFlightPermissions.get(key)?.promise === run) {
      state.inFlightPermissions.delete(key);
    }
    settleBackgroundSessionAfterControlMutation(state);
  }
}

type NoticeTarget = {
  sessionId: string;
  entryId: string;
  itemId: string;
};

async function readRoostNotice(state: SessionState, args: NoticeTarget) {
  const reader = state.roostReader;
  if (!reader || !targetIsCurrent(state)) throw new Error('session_not_ready');
  const read = await reader.readTurn(args.entryId);
  if (
    sessions.get(state.id) !== state ||
    state.controller.signal.aborted ||
    !targetIsCurrent(state)
  )
    throw new Error('session_not_ready');
  const turn = read.turn;
  if (
    read.state !== 'ready' ||
    !record(turn) ||
    turn.id !== args.entryId ||
    !Array.isArray(turn.items)
  )
    return undefined;
  const index = turn.items.findIndex(
    (_, index) => args.itemId === `idx:${args.entryId}:${index}`,
  );
  const item: unknown = turn.items[index];
  if (
    !record(item) ||
    item.type !== 'system_notice' ||
    typeof item.name !== 'string'
  )
    return undefined;
  return { reader, turn, items: turn.items, index, item, name: item.name };
}

/** A `system_notice` in the open session, read for an action on it. */
export async function noticeAt(args: NoticeTarget) {
  const state =
    active?.id === args.sessionId ? active : sessions.get(args.sessionId);
  if (
    !state ||
    state.id !== args.sessionId ||
    !state.ready ||
    state.controller.signal.aborted
  )
    throw new Error('session_not_ready');
  if (!targetIsCurrent(state)) throw new Error('workspace_changed');
  if (state.target?.backend === 'roost') {
    const notice = await readRoostNotice(state, args);
    if (!notice) return undefined;
    const noticeKey = pendingNoticeKey(args.entryId, args.itemId);
    if (state.roostUnsentNotices?.has(noticeKey) && record(notice.item.meta)) {
      const { outcome: _outcome, ...meta } = notice.item.meta;
      return { name: notice.name, meta };
    }
    return { name: notice.name, meta: notice.item.meta };
  }
  const noticeKey = pendingNoticeKey(args.entryId, args.itemId);
  const hasUncertainNoticeOnEntry =
    state.unsent.has(noticeKey) ||
    (state.inFlightAtomicFramesByEntry?.get(args.entryId)?.length ?? 0) > 0 ||
    [...state.unsent.entries()].some(
      ([k, p]) =>
        p.ackUncertain !== false && unsentKeyTargetsEntry(k, args.entryId),
    );
  if (hasUncertainNoticeOnEntry) {
    await withEntryMutationLock(state, args.entryId, async () => {
      if (sessions.get(state.id) !== state || !targetIsCurrent(state)) return;
      try {
        await syncAtomicUnsentFromRemoteIfNeeded(
          state,
          args.entryId,
          noticeKey,
          false,
          { syncSameKeyUncertainNonAtomic: true },
        );
      } catch {
        // Offline / read failure: keep `state.unsent` intact and return local view;
        // subsequent `writeNoticeMeta` enforces disambiguation before mutating.
      }
    });
  }
  const item = locateItem(args.entryId, args.itemId, state);
  if (!item) return undefined;
  const raw: any = item.toJSON();
  if (raw?.type !== 'system_notice' || typeof raw.name !== 'string')
    return undefined;
  return { name: raw.name, meta: raw.meta };
}

/**
 * Record a decision in a notice's meta (web writes the whole turn back with the
 * changed item). Only the fields given change; the upload is never replayed: a
 * failed append keeps the local version so an explicit retry re-exports it.
 */
export async function writeNoticeMeta(
  args: NoticeTarget & {
    name: string;
    patch: Record<string, unknown>;
  },
) {
  const state =
    active?.id === args.sessionId ? active : sessions.get(args.sessionId);
  if (
    !state ||
    state.id !== args.sessionId ||
    !state.ready ||
    state.controller.signal.aborted
  )
    throw new Error('session_not_ready');
  if (!targetIsCurrent(state)) throw new Error('workspace_changed');
  const patchHasTerminalOutcome = isTerminalProposalOutcome(args.patch.outcome);
  if (state.target?.backend === 'roost') {
    const turnLockKey = `roost:${args.entryId}`;
    const noticeKey = pendingNoticeKey(args.entryId, args.itemId);
    state.inFlightNotices ??= new Map();
    const prevNotice =
      state.inFlightNotices.get(turnLockKey) ?? Promise.resolve();
    const runNotice = prevNotice
      .catch(() => {})
      .then(async () => {
        if (
          sessions.get(state.id) !== state ||
          state.controller.signal.aborted ||
          !targetIsCurrent(state)
        ) {
          throw new Error('session_not_ready');
        }
        const notice = await readRoostNotice(state, args);
        if (!notice || notice.name !== args.name)
          throw new Error('proposal_unavailable');
        const current = record(notice.item.meta) ? notice.item.meta : {};
        state.roostUnsentNotices ??= new Map();
        const roostPending = state.roostUnsentNotices.get(noticeKey);
        if (patchHasTerminalOutcome) {
          if (
            roostPending &&
            isTerminalProposalOutcome(roostPending.outcome) &&
            roostPending.outcome !== args.patch.outcome
          ) {
            throw new Error('proposal_conflict');
          }
          if (
            !roostPending &&
            isTerminalProposalOutcome(current.outcome) &&
            current.outcome !== args.patch.outcome
          ) {
            throw new Error('proposal_conflict');
          }
        }
        const applied =
          Object.entries(args.patch).every(
            ([key, value]) => current[key] === value,
          ) ||
          Boolean(
            !roostPending &&
            patchHasTerminalOutcome &&
            current.outcome === args.patch.outcome,
          );
        if (applied) {
          if (!state.roostUnsentNotices.has(noticeKey)) return;
          notice.reader.wake();
          const acked = await notice.reader.waitForUploadAck(
            15_000,
            state.controller.signal,
            { resumeWriteBlocked: true },
          );
          if (!acked) throw new Error('proposal_write_unknown');
          state.roostUnsentNotices.delete(noticeKey);
          if (active === state) {
            scheduleEmit(state, state.ready ? 'live' : state.status);
          }
          return;
        }
        const items = [...notice.items];
        items[notice.index] = {
          ...notice.item,
          meta: { ...current, ...args.patch },
        };
        state.roostUnsentNotices.set(noticeKey, args.patch);
        try {
          await notice.reader.writeNoticeState(
            args.entryId,
            {
              ...notice.turn,
              id: args.entryId,
              items,
            },
            noticeStateSuffix(args.itemId, args.patch),
          );
          state.roostUnsentNotices.delete(noticeKey);
          if (active === state) {
            scheduleEmit(state, state.ready ? 'live' : state.status);
          }
        } catch (error) {
          if (
            error instanceof Error &&
            error.message === 'proposal_unavailable'
          ) {
            state.roostUnsentNotices.delete(noticeKey);
          }
          throw error;
        }
      });
    state.inFlightNotices.set(turnLockKey, runNotice);
    try {
      await runNotice;
    } finally {
      if (state.inFlightNotices.get(turnLockKey) === runNotice) {
        state.inFlightNotices.delete(turnLockKey);
      }
      settleBackgroundSessionAfterControlMutation(state);
    }
    return;
  }
  const item = locateItem(args.entryId, args.itemId, state);
  if (!item || scalar(item.get('type')) !== 'system_notice')
    throw new Error('proposal_unavailable');
  if (scalar(item.get('name')) !== args.name)
    throw new Error('proposal_unavailable');
  const key = pendingNoticeKey(args.entryId, args.itemId);
  const current = readPlainNoticeMetaRecord(item.get('meta'));
  if (
    patchHasTerminalOutcome &&
    isTerminalProposalOutcome(current.outcome) &&
    current.outcome !== args.patch.outcome
  ) {
    throw new Error('proposal_conflict');
  }
  const applied =
    Object.entries(args.patch).every(
      ([field, value]) => current[field] === value,
    ) ||
    Boolean(patchHasTerminalOutcome && current.outcome === args.patch.outcome);
  if (applied && !state.unsent.has(key)) return;
  state.inFlightNotices ??= new Map();
  const prevNotice = state.inFlightNotices.get(key) ?? Promise.resolve();
  const runNotice = prevNotice
    .catch(() => {})
    .then(() =>
      withEntryMutationLock(state, args.entryId, async () => {
        if (sessions.get(state.id) !== state || !targetIsCurrent(state)) {
          throw new Error('session_not_ready');
        }
        const releaseDoc = holdDoc(state);
        try {
          const initialCached = state.unsent.get(key);
          const canReuseInitialFrame = Boolean(
            initialCached &&
            JSON.stringify(initialCached.outcome) ===
              JSON.stringify(args.patch) &&
            (!initialCached.atomicAncestor ||
              initialCached.baseVersion === docVersionKey(state.doc)),
          );
          await syncAtomicUnsentFromRemoteIfNeeded(
            state,
            args.entryId,
            key,
            canReuseInitialFrame,
            { syncSameKeyUncertainNonAtomic: true },
          );
          if (sessions.get(state.id) !== state || !targetIsCurrent(state)) {
            throw new Error('session_not_ready');
          }
          const liveItem = locateItem(args.entryId, args.itemId, state);
          if (
            !liveItem ||
            scalar(liveItem.get('type')) !== 'system_notice' ||
            scalar(liveItem.get('name')) !== args.name
          ) {
            state.unsent.delete(key);
            throw new Error('proposal_unavailable');
          }
          const liveMeta = readPlainNoticeMetaRecord(liveItem.get('meta'));
          if (patchHasTerminalOutcome) {
            if (isTerminalProposalOutcome(liveMeta.outcome)) {
              if (liveMeta.outcome === args.patch.outcome) {
                state.unsent.delete(key);
                if (active === state) scheduleEmit(state, 'live');
                return;
              }
              state.unsent.delete(key);
              if (active === state) scheduleEmit(state, 'live');
              throw new Error('proposal_conflict');
            }
            const pendingSameNotice = state.unsent.get(key);
            if (
              pendingSameNotice &&
              isTerminalProposalOutcome(pendingSameNotice.outcome.outcome) &&
              pendingSameNotice.outcome.outcome !== args.patch.outcome
            ) {
              throw new Error('proposal_conflict');
            }
          }
          const alreadyApplied = Object.entries(args.patch).every(
            ([field, value]) => liveMeta[field] === value,
          );
          if (alreadyApplied) {
            state.unsent.delete(key);
            if (active === state) scheduleEmit(state, 'live');
            return;
          }

          let update: Uint8Array;
          let baseVersion: string;
          let atomicAncestor: boolean;
          const currentVersion = docVersionKey(state.doc);
          const priorAtomicFrames = [
            ...(state.inFlightAtomicFramesByEntry?.get(args.entryId) ?? []),
          ];
          const cachedUnsent = state.unsent.get(key);
          const canReuseCachedAfterSync = Boolean(
            cachedUnsent &&
            JSON.stringify(cachedUnsent.outcome) ===
              JSON.stringify(args.patch) &&
            (!cachedUnsent.atomicAncestor ||
              (cachedUnsent.baseVersion === currentVersion &&
                (priorAtomicFrames.length === 0 ||
                  (priorAtomicFrames.length === 1 &&
                    priorAtomicFrames[0] === cachedUnsent.update)))),
          );
          let supersededFrames: Uint8Array[] = [];
          if (canReuseCachedAfterSync && cachedUnsent) {
            update = cachedUnsent.update;
            baseVersion = cachedUnsent.baseVersion;
            atomicAncestor = cachedUnsent.atomicAncestor;
            if (atomicAncestor) {
              supersededFrames = [update];
            }
          } else {
            const before = state.doc.version();
            baseVersion = currentVersion;
            const staged = forkStagedSessionDoc(state.doc);
            try {
              if (priorAtomicFrames.length > 0) {
                supersedePriorAtomicFramesInStage(
                  state.doc,
                  staged,
                  args.entryId,
                  priorAtomicFrames,
                );
                supersededFrames = priorAtomicFrames;
              }
              const stagedLocated = locateDocItem(
                staged,
                args.entryId,
                args.itemId,
              );
              if (
                !stagedLocated ||
                scalar(stagedLocated.item.get('type')) !== 'system_notice' ||
                scalar(stagedLocated.item.get('name')) !== args.name
              ) {
                throw new Error('proposal_unavailable');
              }
              atomicAncestor =
                stagedLocated.atomicAncestor || priorAtomicFrames.length > 0;
              const stagedItem = stagedLocated.item;
              const stagedMeta = stagedItem.get('meta');
              const stagedCurrent = readPlainNoticeMetaRecord(stagedMeta);
              if (
                patchHasTerminalOutcome &&
                isTerminalProposalOutcome(stagedCurrent.outcome) &&
                stagedCurrent.outcome !== args.patch.outcome
              ) {
                throw new Error('proposal_conflict');
              }
              if (stagedMeta instanceof LoroMap)
                for (const [field, value] of Object.entries(args.patch))
                  stagedMeta.set(field, value);
              else stagedItem.set('meta', { ...stagedCurrent, ...args.patch });
              staged.commit();
              update = staged.export({ mode: 'update', from: before });
            } finally {
              staged.free();
            }
          }
          state.unsent.set(key, {
            update,
            outcome: args.patch,
            baseVersion,
            atomicAncestor,
            ackUncertain: true,
          });
          if (atomicAncestor) {
            recordInFlightAtomicFrame(state, args.entryId, update);
          }
          let result: Awaited<ReturnType<typeof state.client.append>>;
          try {
            result = await state.client.append({
              part: {
                contentType: 'application/octet-stream',
                body: encodeFrame(update),
              },
            });
          } catch (error) {
            state.unsent.set(key, {
              update,
              outcome: args.patch,
              baseVersion,
              atomicAncestor,
              ackUncertain: true,
            });
            throw error;
          }
          if (!result.ok) {
            state.unsent.set(key, {
              update,
              outcome: args.patch,
              baseVersion,
              atomicAncestor,
              ackUncertain: true,
            });
            throw new Error('upload_failed');
          }
          if (!targetIsCurrent(state)) {
            throw new Error('workspace_changed');
          }
          if (
            sessions.get(state.id) !== state ||
            state.controller.signal.aborted ||
            state.docFreed
          ) {
            throw new Error('session_not_ready');
          }
          state.doc.import(update);
          if (atomicAncestor) {
            clearSupersededInFlightAtomicFrames(
              state,
              args.entryId,
              update,
              supersededFrames,
            );
          }
          const mergedItem = locateItem(args.entryId, args.itemId, state);
          if (
            !mergedItem ||
            scalar(mergedItem.get('type')) !== 'system_notice' ||
            scalar(mergedItem.get('name')) !== args.name
          ) {
            state.unsent.delete(key);
            throw new Error('proposal_unavailable');
          }
          const mergedMeta = readPlainNoticeMetaRecord(mergedItem.get('meta'));
          const mergedApplied = Object.entries(args.patch).every(
            ([field, value]) => mergedMeta[field] === value,
          );
          if (!mergedApplied) {
            state.unsent.delete(key);
            if (
              patchHasTerminalOutcome &&
              isTerminalProposalOutcome(mergedMeta.outcome) &&
              mergedMeta.outcome !== args.patch.outcome
            ) {
              throw new Error('proposal_conflict');
            }
            throw new Error('proposal_unavailable');
          }
          persistSessionDocIfManaged(state);
          if (state.unsent.get(key)?.update === update) {
            state.unsent.delete(key);
          }
          if (active === state) scheduleEmit(state, 'live');
        } finally {
          releaseDoc();
        }
      }),
    );
  state.inFlightNotices.set(key, runNotice);
  try {
    await runNotice;
  } finally {
    if (state.inFlightNotices.get(key) === runNotice) {
      state.inFlightNotices.delete(key);
    }
    settleBackgroundSessionAfterControlMutation(state);
  }
}

function findQueueItemIndex(
  list: ReturnType<LoroDoc['getMovableList']>,
  itemId: string,
): number {
  const json = list.toJSON() as any[];
  for (let i = 0; i < list.length; i++) {
    const elem = list.get(i);
    if (elem instanceof LoroMap && elem.id === itemId) return i;
    const raw = json[i];
    if (raw && typeof raw.userTurnId === 'string' && raw.userTurnId === itemId)
      return i;
  }
  return -1;
}

function queueTaskPreview(text: string, blocks: readonly any[]): string {
  const trimmed = text.trim();
  if (trimmed) return trimmed;
  const files: string[] = [];
  for (const block of blocks) {
    if (!block || typeof block !== 'object') continue;
    if (
      (block.type === 'file' ||
        (block.type === 'local_attachment' && block.kind === 'file')) &&
      typeof block.fileName === 'string' &&
      block.fileName.trim()
    ) {
      files.push(block.fileName.trim());
    }
  }
  if (files.length > 0) return files.join(', ');
  const imagesOnly =
    blocks.length > 0 &&
    blocks.every(
      (block) =>
        block?.type === 'image' ||
        (block?.type === 'local_attachment' && block?.kind === 'image'),
    );
  return imagesOnly ? '[Image message]' : '[Attachment]';
}

function isValidQueueAttachmentBlock(block: any): boolean {
  if (!block || typeof block !== 'object') return false;
  if (block.type !== 'image' && block.type !== 'file') return false;
  const idKey = block.type === 'image' ? 'imageId' : 'fileId';
  if (typeof block[idKey] !== 'string' || !block[idKey]) return false;
  if (typeof block.mimeType !== 'string') return false;
  if (!Number.isInteger(block.sizeBytes) || block.sizeBytes <= 0) return false;
  if (block.type === 'file') {
    if (
      block.transport !== 'r2' ||
      typeof block.sha256 !== 'string' ||
      typeof block.fileName !== 'string' ||
      typeof block.textPreview !== 'boolean' ||
      typeof block.uploadedAt !== 'number'
    )
      return false;
  }
  return true;
}

function isValidQueueConfigOptions(
  options: Record<string, unknown> | undefined,
): boolean {
  if (options === undefined) return true;
  if (!options || typeof options !== 'object' || Array.isArray(options))
    return false;
  if (Object.keys(options).length > 64) return false;
  return !Object.entries(options).some(
    ([id, value]) =>
      !id ||
      id.length > 128 ||
      /(?:api[_-]?key|auth|bearer|credential|password|passwd|secret|token)/i.test(
        id,
      ) ||
      !(
        typeof value === 'boolean' ||
        (typeof value === 'string' && value.length > 0 && value.length <= 512)
      ),
  );
}

async function appendStagedQueueUpdate(
  state: SessionState,
  mutate: (staged: LoroDoc) => { changed: boolean; turnId?: string },
  options?: { bumpQueueWatermark?: boolean },
): Promise<'ok' | 'noop' | 'gone' | 'failed'> {
  if (!targetIsCurrent(state)) throw new Error('workspace_changed');
  const releaseDoc = holdDoc(state);
  try {
    const before = state.doc.version();
    const staged = forkStagedSessionDoc(state.doc);
    let update: Uint8Array | undefined;
    let outcome: { changed: boolean; turnId?: string };
    try {
      outcome = mutate(staged);
      if (!outcome.changed)
        return outcome.turnId === '__gone__' ? 'gone' : 'noop';
      staged.commit();
      update = staged.export({ mode: 'update', from: before });
    } finally {
      staged.free();
    }
    if (!update) return 'noop';
    const result = await state.client.append({
      part: {
        contentType: 'application/octet-stream',
        body: encodeFrame(update),
      },
    });
    if (!result.ok) return 'failed';
    state.doc.import(update);
    persistSessionDocIfManaged(state);
    if (options?.bumpQueueWatermark !== false) {
      await state
        .markDispatch(state.id, outcome.turnId ?? state.id, true)
        .catch(() => undefined);
    }
    scheduleEmit(state, state.status);
    return 'ok';
  } finally {
    releaseDoc();
  }
}

export type ManageMessageQueueArgs =
  | { action: 'remove'; sessionId: string; itemId: string }
  | { action: 'reorder'; sessionId: string; orderedIds: string[] }
  | { action: 'lock'; sessionId: string; itemId: string }
  | { action: 'unlock'; sessionId: string; itemId: string }
  | {
      action: 'save';
      sessionId: string;
      itemId: string;
      userId: string;
      userName?: string;
      text: string;
      quotes?: { id: string; text: string; comment?: string }[];
      retainedIds?: string[];
      attachmentBlocks?: any[];
      configChanged?: boolean;
      modelId?: string | null;
      modeId?: string;
      reasoningEffort?: string | null;
      reasoningEffortConfigId?: string;
      configOptionValues?: Record<string, unknown>;
      agentRoleId?: string | null;
      machineId?: string;
      agentConfigId?: string;
    }
  | {
      action: 'send';
      sessionId: string;
      machineId: string;
      itemId: string;
      userId: string;
      userName?: string;
    };

export async function manageMessageQueue(
  args: ManageMessageQueueArgs,
  expand: (
    text: string,
  ) => Promise<string | { text: string; spans?: MessageReference[] }> = async (
    text,
  ) => text,
  signal?: AbortSignal,
  workspaceReplica?: () => WorkspaceFlockReplica | undefined,
): Promise<ManageMessageQueueResult> {
  const state = active;
  if (!state || state.id !== args.sessionId || !sessionControlsReady(state)) {
    return { state: 'rejected', reason: 'session_not_ready' };
  }
  if (!targetIsCurrent(state)) {
    return { state: 'rejected', reason: 'workspace_changed' };
  }

  if (args.action === 'remove') {
    if (state.sending)
      return { state: 'rejected', reason: 'session_not_ready' };
    state.sending = true;
    try {
      const outcome = await appendStagedQueueUpdate(state, (staged) => {
        const list = staged.getMovableList('mq');
        const index = findQueueItemIndex(list, args.itemId);
        if (index < 0) return { changed: false, turnId: '__gone__' };
        list.delete(index, 1);
        return { changed: true, turnId: args.itemId };
      });
      if (outcome === 'gone') return { state: 'gone' };
      if (outcome === 'failed')
        return { state: 'unknown', reason: 'upload_failed' };
      return { state: 'ok' };
    } catch (error) {
      return {
        state: 'unknown',
        reason: error instanceof Error ? error.message : 'queue_write_failed',
      };
    } finally {
      state.sending = false;
    }
  }

  if (args.action === 'reorder') {
    if (state.sending)
      return { state: 'rejected', reason: 'session_not_ready' };
    if (!Array.isArray(args.orderedIds) || args.orderedIds.length === 0) {
      return { state: 'rejected', reason: 'invalid_order' };
    }
    state.sending = true;
    try {
      const outcome = await appendStagedQueueUpdate(state, (staged) => {
        const list = staged.getMovableList('mq');
        let targetPos = 0;
        let moved = false;
        const seen = new Set<string>();
        for (const wantedId of args.orderedIds) {
          if (seen.has(wantedId)) continue;
          seen.add(wantedId);
          const currentIndex = findQueueItemIndex(list, wantedId);
          if (currentIndex < 0) continue;
          if (currentIndex !== targetPos) {
            list.move(currentIndex, targetPos);
            moved = true;
          }
          targetPos += 1;
        }
        return { changed: moved, turnId: args.orderedIds[0] };
      });
      if (outcome === 'failed')
        return { state: 'unknown', reason: 'upload_failed' };
      return { state: 'ok' };
    } catch (error) {
      return {
        state: 'unknown',
        reason: error instanceof Error ? error.message : 'queue_write_failed',
      };
    } finally {
      state.sending = false;
    }
  }

  if (args.action === 'lock') {
    if (state.sending)
      return { state: 'rejected', reason: 'session_not_ready' };
    state.sending = true;
    try {
      const startedAt = serverClock.now();
      const outcome = await appendStagedQueueUpdate(state, (staged) => {
        const list = staged.getMovableList('mq');
        const index = findQueueItemIndex(list, args.itemId);
        if (index < 0) return { changed: false, turnId: '__gone__' };
        const map = list.get(index);
        if (!(map instanceof LoroMap)) throw new Error('invalid_queue');
        map.set('isEditing', true);
        map.set('editingStartedAt', startedAt);
        return { changed: true, turnId: args.itemId };
      });
      if (outcome === 'gone') return { state: 'gone' };
      if (outcome === 'failed')
        return { state: 'unknown', reason: 'upload_failed' };
      return { state: 'ok' };
    } catch (error) {
      return {
        state: 'unknown',
        reason: error instanceof Error ? error.message : 'queue_write_failed',
      };
    } finally {
      state.sending = false;
    }
  }

  if (args.action === 'unlock') {
    if (state.sending)
      return { state: 'rejected', reason: 'session_not_ready' };
    state.sending = true;
    try {
      const outcome = await appendStagedQueueUpdate(state, (staged) => {
        const list = staged.getMovableList('mq');
        const index = findQueueItemIndex(list, args.itemId);
        if (index < 0) return { changed: false, turnId: '__gone__' };
        const map = list.get(index);
        if (!(map instanceof LoroMap)) throw new Error('invalid_queue');
        if (map.get('isEditing') !== true) return { changed: false };
        map.set('isEditing', false);
        map.delete('editingStartedAt');
        return { changed: true, turnId: args.itemId };
      });
      if (outcome === 'gone') return { state: 'gone' };
      if (outcome === 'failed')
        return { state: 'unknown', reason: 'upload_failed' };
      return { state: 'ok' };
    } catch (error) {
      return {
        state: 'unknown',
        reason: error instanceof Error ? error.message : 'queue_write_failed',
      };
    } finally {
      state.sending = false;
    }
  }

  if (args.action === 'save') {
    if (state.sending)
      return { state: 'rejected', reason: 'session_not_ready' };
    const quotes = messageQuotes(args.quotes);
    if (!quotes) return { state: 'rejected', reason: 'invalid_message' };
    if (typeof args.text !== 'string' || args.text.length > 32000) {
      return { state: 'rejected', reason: 'invalid_message' };
    }
    if (!isValidQueueConfigOptions(args.configOptionValues)) {
      return { state: 'rejected', reason: 'invalid_config_options' };
    }
    const added = args.attachmentBlocks ?? [];
    if (
      !Array.isArray(added) ||
      added.length > 16 ||
      added.some((block) => !isValidQueueAttachmentBlock(block))
    ) {
      return { state: 'rejected', reason: 'invalid_attachment' };
    }
    const saveSignal = signal
      ? AbortSignal.any([state.controller.signal, signal])
      : state.controller.signal;
    state.sending = true;
    try {
      saveSignal.throwIfAborted();
      let composedText = args.text.trim();
      let composedSpans: (MessageReference | MessageQuoteSpan)[] | undefined;
      if (composedText) {
        const expanded = await raceWithAbort(saveSignal, expand(composedText));
        saveSignal.throwIfAborted();
        composedText = typeof expanded === 'string' ? expanded : expanded.text;
        composedSpans =
          typeof expanded === 'string' ? undefined : expanded.spans;
      }
      if (composedText.length > 32000) {
        return { state: 'rejected', reason: 'invalid_message' };
      }
      if (quotes.length > 0) {
        ({ text: composedText, spans: composedSpans } = appendMessageQuotes(
          composedText,
          composedSpans ?? [],
          quotes,
        ));
      }
      if (sessions.get(state.id) !== state || !sessionControlsReady(state)) {
        return { state: 'rejected', reason: 'session_not_ready' };
      }
      const liveList = state.doc.getMovableList('mq');
      const liveIndex = findQueueItemIndex(liveList, args.itemId);
      if (liveIndex < 0) return { state: 'gone' };
      const orig = (liveList.toJSON() as any[])[liveIndex] as Record<
        string,
        any
      >;
      const origConfig =
        orig?.acpSessionConfig && typeof orig.acpSessionConfig === 'object'
          ? (orig.acpSessionConfig as Record<string, any>)
          : {};
      const origNonText = (
        Array.isArray(origConfig.inputBlocks) ? origConfig.inputBlocks : []
      ).filter(
        (block: any) =>
          block && typeof block === 'object' && block.type !== 'text',
      );
      let keptNonText: any[];
      if (args.retainedIds !== undefined) {
        const retained = new Set(args.retainedIds);
        keptNonText = origNonText.filter((_, idx) =>
          retained.has(`kept:${idx}`),
        );
      } else {
        keptNonText = origNonText;
      }
      const combinedAttachments = [...keptNonText, ...added];
      const imageCount = combinedAttachments.filter(
        (block) => block.type === 'image',
      ).length;
      const fileCount = combinedAttachments.filter(
        (block) => block.type === 'file',
      ).length;
      if (imageCount > 8 || fileCount > 8 || combinedAttachments.length > 16) {
        return { state: 'rejected', reason: 'attachment_limit' };
      }
      const inputBlocks: any[] = [
        ...combinedAttachments,
        ...(composedText
          ? [
              {
                type: 'text',
                text: composedText,
                ...(composedSpans?.length ? { spans: composedSpans } : {}),
              },
            ]
          : []),
      ];
      if (inputBlocks.length === 0) {
        return { state: 'rejected', reason: 'empty_message' };
      }
      const task = queueTaskPreview(composedText, inputBlocks);
      let nextConfig: Record<string, any>;
      if (!args.configChanged) {
        nextConfig = {
          ...origConfig,
          prompt: composedText,
          inputBlocks,
        };
      } else {
        const baseOptions =
          origConfig.configOptionValues &&
          typeof origConfig.configOptionValues === 'object' &&
          !Array.isArray(origConfig.configOptionValues)
            ? { ...(origConfig.configOptionValues as Record<string, unknown>) }
            : {};
        const nextOptions: Record<string, unknown> = {
          ...baseOptions,
          ...args.configOptionValues,
        };
        if (args.reasoningEffort !== undefined) {
          const effortKey = args.reasoningEffortConfigId || 'reasoning_effort';
          if (args.reasoningEffort === null) {
            delete nextOptions[effortKey];
            delete nextOptions.reasoning_effort;
            delete nextOptions.effort;
          } else {
            if (effortKey !== 'reasoning_effort')
              delete nextOptions.reasoning_effort;
            if (effortKey !== 'effort') delete nextOptions.effort;
            nextOptions[effortKey] = args.reasoningEffort;
          }
        }
        const nextModeId = args.modeId ?? origConfig.modeId;
        const nextModelId =
          args.modelId === null
            ? undefined
            : (args.modelId ?? origConfig.modelId);
        let role: TurnRole | undefined;
        if (
          args.agentRoleId !== undefined &&
          args.agentRoleId !== null &&
          args.agentRoleId.trim()
        ) {
          if (!args.machineId || !args.agentConfigId) {
            return { state: 'rejected', reason: 'role_unavailable' };
          }
          try {
            role = await resolveTurnRole(
              {
                workspaceId: state.workspace,
                roleId: args.agentRoleId,
                userId: args.userId,
                machineId: args.machineId,
                agentConfigId: args.agentConfigId,
              },
              () => sessionGrant(state),
              AbortSignal.any([saveSignal, AbortSignal.timeout(15000)]),
              undefined,
              workspaceReplica,
            );
          } catch (error) {
            return {
              state: 'rejected',
              reason:
                error instanceof Error ? error.message : 'role_unavailable',
            };
          }
          saveSignal.throwIfAborted();
          if (
            sessions.get(state.id) !== state ||
            !sessionControlsReady(state)
          ) {
            return { state: 'rejected', reason: 'session_not_ready' };
          }
          const applied = roleRunConfigApplied(role.runConfig, {
            modelId: nextModelId ?? null,
            modeId: nextModeId,
            configOptionValues: nextOptions,
          });
          if (!applied) return { state: 'rejected', reason: 'role_changed' };
        }
        nextConfig = {
          ...origConfig,
          prompt: composedText,
          inputBlocks,
          modeId: nextModeId,
          modelId: nextModelId,
          configOptionValues:
            Object.keys(nextOptions).length > 0 ? nextOptions : undefined,
        };
        if (args.agentRoleId === null) {
          nextConfig.agentRoleId = null;
          delete nextConfig.agentRoleRevision;
          delete nextConfig.agentRoleSnapshot;
          delete nextConfig.memory;
        } else if (role) {
          nextConfig.agentRoleId = role.id;
          nextConfig.agentRoleRevision = role.revision;
          nextConfig.agentRoleSnapshot = {
            id: role.id,
            revision: role.revision,
            name: role.name,
            emoji: role.emoji,
          };
          if (role.runConfig.memory) {
            nextConfig.memory = role.runConfig.memory;
          } else {
            delete nextConfig.memory;
          }
        } else if (origConfig.agentRoleId) {
          const isIndependentPlan = (key: string) =>
            key === 'plan_mode' || key === 'collaboration_mode';
          const prevNonPlan = Object.entries(baseOptions).filter(
            ([key]) => !isIndependentPlan(key),
          );
          const nextNonPlan = Object.entries(nextOptions).filter(
            ([key]) => !isIndependentPlan(key),
          );
          const drifted =
            nextModelId !== origConfig.modelId ||
            nextModeId !== origConfig.modeId ||
            prevNonPlan.length !== nextNonPlan.length ||
            nextNonPlan.some(([key, value]) => baseOptions[key] !== value);
          if (drifted) {
            nextConfig.agentRoleId = null;
            delete nextConfig.agentRoleRevision;
            delete nextConfig.agentRoleSnapshot;
            delete nextConfig.memory;
          }
        }
      }
      const userTurnId =
        typeof orig.userTurnId === 'string' && orig.userTurnId.trim()
          ? orig.userTurnId.trim()
          : args.itemId;
      const outcome = await appendStagedQueueUpdate(state, (staged) => {
        const list = staged.getMovableList('mq');
        const index = findQueueItemIndex(list, args.itemId);
        if (index < 0) return { changed: false, turnId: '__gone__' };
        const map = list.get(index);
        if (!(map instanceof LoroMap)) throw new Error('invalid_queue');
        staged
          .getMap('humanInputReceipts')
          .set(userTurnId, { userId: args.userId.trim() });
        map.set('task', task);
        map.set('userId', args.userId);
        if (typeof args.userName === 'string' && args.userName.trim()) {
          map.set('userName', args.userName.trim());
        }
        map.set('isEditing', false);
        map.delete('editingStartedAt');
        const configMap = map.setContainer('acpSessionConfig', new LoroMap());
        for (const [key, value] of Object.entries(nextConfig)) {
          if (value !== undefined) configMap.set(key, value);
        }
        return { changed: true, turnId: userTurnId };
      });
      if (outcome === 'gone') return { state: 'gone' };
      if (outcome === 'failed')
        return { state: 'unknown', reason: 'upload_failed' };
      return { state: 'ok' };
    } catch (error) {
      return {
        state: 'unknown',
        reason: error instanceof Error ? error.message : 'queue_write_failed',
      };
    } finally {
      state.sending = false;
    }
  }

  // action === 'send': explicitly promote & dispatch a queued/paused row while idle
  if (state.sending) return { state: 'rejected', reason: 'session_not_ready' };
  if (
    state.target?.backend === 'roost' &&
    state.target.machineId !== args.machineId
  ) {
    return { state: 'rejected', reason: 'session_owner_changed' };
  }
  state.sending = true;
  const releaseDoc = holdDoc(state);
  try {
    const liveList = state.doc.getMovableList('mq');
    const liveIndex = findQueueItemIndex(liveList, args.itemId);
    if (liveIndex < 0) return { state: 'gone' };
    const elem = liveList.get(liveIndex);
    const cid = elem instanceof LoroMap ? elem.id : args.itemId;
    const item = (liveList.toJSON() as any[])[liveIndex] as Record<string, any>;
    const rawConfig = item?.acpSessionConfig;
    if (
      !rawConfig ||
      typeof rawConfig !== 'object' ||
      Array.isArray(rawConfig)
    ) {
      return { state: 'rejected', reason: 'invalid_queue' };
    }
    const {
      _lodyDeliveryKind: _d,
      _lodySteerMode: _m,
      _lodySteerTarget: _t,
      ...inputConfig
    } = rawConfig as Record<string, any>;
    const paused = item.paused === true;
    const originalTurnId =
      typeof item.userTurnId === 'string' && item.userTurnId.trim()
        ? item.userTurnId.trim()
        : `queued-${cid}`;
    const userTurnId = paused
      ? `queue-resend:${originalTurnId}`
      : originalTurnId;
    let promotedUserId = args.userId;
    if (!paused && typeof item.userId === 'string' && item.userId) {
      promotedUserId = item.userId;
    }
    let promotedTimestamp = new Date().toISOString();
    if (!paused && typeof item.timestamp === 'string' && item.timestamp) {
      promotedTimestamp = item.timestamp;
    }
    let taskText = '';
    if (typeof inputConfig.prompt === 'string') {
      taskText = inputConfig.prompt;
    } else if (typeof item.task === 'string') {
      taskText = item.task;
    }
    if (state.target?.backend === 'roost') {
      const roostTarget = currentRoostTarget(state);
      if (
        !roostTarget ||
        roostTarget.protocolSupported === false ||
        !state.roostReader
      ) {
        return { state: 'rejected', reason: 'session_not_ready' };
      }
      const prepared = buildPendingUserHistoryEntry({
        userId: promotedUserId,
        inputBlocks: inputConfig.inputBlocks ?? [
          { type: 'text', text: taskText },
        ],
        timestamp: promotedTimestamp,
        status: 'pending',
        inputConfig,
      });
      if (!prepared) return { state: 'rejected', reason: 'invalid_message' };
      const input = parseHistoryWrite(HistoryEntryWriteSchema, {
        ...prepared,
        id: userTurnId,
      });
      try {
        await persistRoostControlReceipt(state, userTurnId, promotedUserId);
      } catch (error) {
        if (error instanceof Error && error.message === 'forbidden') {
          return { state: 'rejected', reason: 'workspace_read_only' };
        }
        return { state: 'rejected', reason: 'upload_failed' };
      }
      let accepted: Awaited<
        ReturnType<typeof state.roostReader.acceptUserTurn>
      >;
      try {
        accepted = await state.roostReader.acceptUserTurn(input);
      } catch (error) {
        if (error instanceof RoostCloudHistoryRequestError) {
          return {
            state: 'rejected',
            reason: roostRequestFailureReason(error),
          };
        }
        return { state: 'rejected', reason: 'upload_failed' };
      }
      const outcome = await appendStagedQueueUpdate(
        state,
        (staged) => {
          const list = staged.getMovableList('mq');
          const idx = findQueueItemIndex(list, args.itemId);
          if (idx < 0) return { changed: false, turnId: '__gone__' };
          list.delete(idx, 1);
          return { changed: true, turnId: userTurnId };
        },
        { bumpQueueWatermark: false },
      );
      if (outcome === 'failed')
        return { state: 'unknown', reason: 'upload_failed' };
      let acked = false;
      try {
        acked = await accepted.waitForUploadAck(
          ROOST_DISPATCH_UPLOAD_ACK_TIMEOUT_MS,
          state.controller.signal,
        );
      } catch (error) {
        if (error instanceof RoostCloudHistoryRequestError) {
          return {
            state: 'unknown',
            reason: roostRequestFailureReason(error),
          };
        }
        acked = false;
      }
      const dispatchRpc = {
        machineId: args.machineId,
        userId: promotedUserId,
        timestamp: promotedTimestamp,
        inputConfig,
      };
      if (!acked) {
        enqueuePendingRoostDispatch(state, {
          turnId: userTurnId,
          waitForUploadAck: accepted.waitForUploadAck,
          dispatchRpc,
        });
        return { state: 'ok' };
      }
      const latest = currentRoostTarget(state)?.latestUserMsgId;
      if (!(await isNewerRoostPointer(state, latest, userTurnId))) {
        try {
          await state.markDispatch(state.id, userTurnId);
        } catch {
          enqueuePendingRoostDispatch(state, {
            turnId: userTurnId,
            waitForUploadAck: accepted.waitForUploadAck,
            dispatchRpc,
          });
          return { state: 'ok' };
        }
        void machineRpc(
          state.workspace,
          args.machineId,
          'session/dispatch-turn',
          {
            sessionId: state.id,
            userTurnId,
            userId: promotedUserId,
            timestamp: promotedTimestamp,
            inputConfig,
          },
          () => sessionGrant(state),
          AbortSignal.any([
            state.controller.signal,
            AbortSignal.timeout(DISPATCH_RPC_TIMEOUT_MS),
          ]),
        )
          .then((reply) => {
            const rpcResult = reply.result as
              { accepted?: boolean } | undefined;
            if (rpcResult?.accepted) {
              markRpcDelivered(state, userTurnId);
            }
          })
          .catch(() => {});
      }
      return { state: 'ok' };
    }
    const outcome = await appendStagedQueueUpdate(
      state,
      (staged) => {
        const list = staged.getMovableList('mq');
        const idx = findQueueItemIndex(list, args.itemId);
        if (idx < 0) return { changed: false, turnId: '__gone__' };
        staged
          .getMap('humanInputReceipts')
          .set(userTurnId, { userId: promotedUserId.trim() });
        appendUserTurn(
          staged,
          userTurnId,
          taskText,
          promotedUserId,
          inputConfig,
          promotedTimestamp,
          'pending',
        );
        list.delete(idx, 1);
        return { changed: true, turnId: userTurnId };
      },
      { bumpQueueWatermark: false },
    );
    if (outcome === 'gone') return { state: 'gone' };
    if (outcome === 'failed')
      return { state: 'unknown', reason: 'upload_failed' };
    const prepareCancel = new AbortController();
    const prepareSignal = AbortSignal.any([
      state.controller.signal,
      prepareCancel.signal,
    ]);
    const preparedReply = prepareRpcReply(
      state.workspace,
      args.machineId,
      () => sessionGrant(state),
      prepareSignal,
      DISPATCH_RPC_TIMEOUT_MS,
    );
    preparedReply.catch(() => {});
    try {
      await state.markDispatch(state.id, userTurnId);
    } catch (error) {
      prepareCancel.abort();
      throw error;
    }
    scheduleEmit(state, 'live');
    try {
      const rpcSignal = AbortSignal.any([
        state.controller.signal,
        AbortSignal.timeout(DISPATCH_RPC_TIMEOUT_MS),
      ]);
      const reply = await raceWithAbort(
        rpcSignal,
        machineRpc(
          state.workspace,
          args.machineId,
          'session/dispatch-turn',
          {
            sessionId: state.id,
            userTurnId,
            userId: promotedUserId,
            timestamp: promotedTimestamp,
            inputConfig,
          },
          () => sessionGrant(state),
          rpcSignal,
          undefined,
          DISPATCH_RPC_TIMEOUT_MS,
          undefined,
          preparedReply,
        ),
      );
      const rpcResult = reply.result as { accepted?: boolean } | undefined;
      if (rpcResult?.accepted) {
        markRpcDelivered(state, userTurnId);
      }
    } catch {
      prepareCancel.abort();
      // Durable dispatch pointer already landed.
    }
    return { state: 'ok' };
  } catch (error) {
    return {
      state: 'unknown',
      reason: error instanceof Error ? error.message : 'queue_write_failed',
    };
  } finally {
    state.sending = false;
    releaseDoc();
  }
}
