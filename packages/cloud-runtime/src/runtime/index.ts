// First: later modules use Web APIs newer than the oldest supported WebView.
import './platform-fallbacks.ts';
import { sessionQuotaProjection } from '../protocol/session-usage.ts';
import { Flock } from '@loro-dev/flock-wasm/base64';
import { StreamsClient } from '@loro-dev/streams-client';
import { decompress } from 'fzstd';
import type { Project } from '../models/catalog.ts';
import { keepRepos, projectRows } from '../protocol/catalog.ts';
import { mergeAgentQuotas } from '../protocol/agent-usage.ts';
import {
  sessionDoc,
  reservedSessionIds,
  resumeSessions,
  retainedSessionIds,
  setSessionTraceSink,
  setSessionLiveStatusReader,
  setSessionUsageReader,
  setSessionSendObserver,
  setSessionWorkspaceRepo,
  refreshSessionLiveStatus,
  refreshSessionUsage,
} from './session';
import { setSettingsWorkspaceRepo } from './settings';
import {
  isStreamNotFoundError,
  isWorkspaceRepoAvailable,
  isWorkspaceRepoStorageError,
  openWorkspaceRepo,
  workspaceRepoErrorCode,
  WorkspaceRepoStorageError,
  type WorkspaceRepoSession,
} from './workspace-repo.ts';
import {
  lastStagedBeforeVersion,
  stageFlockAppend,
  streamErrorFromResult,
} from './flock-stage.ts';
import { machineRpc } from './machine-rpc';
import { pauseEmptyPoll, retrySessionRead } from './session-read';
import { providerRows } from './provider-settings';
import { encodeFrame } from '../frames';
import {
  catalogImportCheckpoint,
  importCatalogUpdates,
  readCatalogRefresh,
  catalogBootstrapSlots,
} from './catalog-sync';
import { watchMachinePresence } from './machine-presence';
import {
  applyStatusViewWrites,
  catalogStatusView,
  conversationOf,
  pinSectionRows,
  planCommand,
  setSessionPatch,
  type StatusViewDirtyReplica,
  statusViewNextChangeAt,
  WORKSPACE_STREAM,
  type StatusViewSources,
} from './status-view.ts';
import { serverClock } from './server-clock.ts';
import { unknownPresence } from '../models/machines.ts';
import type {
  Grant,
  SessionRuntimeEvent,
  ShareRequestParams,
} from '../contract/methods.ts';
import { ContractError, createChannel } from './channel.ts';
import type {
  MetaObserverBatch,
  MetaReplica,
  RuntimeContext,
  RuntimeState,
} from './handlers/context.ts';
import { registerContent } from './handlers/content.ts';
import { registerDebug } from './handlers/debug.ts';
import { registerLan } from './handlers/lan.ts';
import { registerLifecycle } from './handlers/lifecycle.ts';
import { registerMentions } from './handlers/mentions.ts';
import { registerProjects } from './handlers/projects.ts';
import { registerSessions } from './handlers/sessions.ts';
import { registerSettings } from './handlers/settings.ts';
import { registerSchedules } from './handlers/schedules.ts';
import { registerProposals } from './handlers/proposals.ts';
import { registerSharing } from './handlers/sharing.ts';
import { registerStatusView } from './handlers/status-view.ts';
import { registerToday } from './handlers/today.ts';
import { registerPa } from './handlers/pa.ts';
import {
  isEligiblePaHostMachine,
  normalizeWorkspaceHebi8PaSetting,
  type LanHubHostingKind,
} from '../protocol/hebi8-pa.ts';
import {
  createTailReader,
  streamsWebSocket,
  streamsWebSocketFor,
} from './live-read.ts';
const host = (globalThis as any).webkit.messageHandlers.dataRuntime;
const send = (message: object) => host.postMessage(message);
const channel = createChannel(
  (envelope) => send({ type: 'envelope', envelope }),
  {
    onDroppedKeys: (method, paths) =>
      channel.emit('diagnostic', {
        stage: `contract_dropped ${paths.join(' ')}`,
        stream: method,
      }),
  },
);
setSessionTraceSink((event) => channel.emit('sessionTrace', event));
function emitSession(event: SessionRuntimeEvent) {
  if (event.type === 'session') {
    const { type, ...payload } = event;
    channel.emit(type, payload);
  } else if (event.type === 'sessionCache') {
    const { type, ...payload } = event;
    channel.emit(type, payload);
  } else {
    const { type, ...payload } = event;
    channel.emit(type, payload);
  }
}
const publishSubscriptions = () =>
  channel.emit('sessionSubscriptions', {
    ids: retainedSessionIds(),
    reserved: reservedSessionIds(),
  });
let grant: Grant | undefined,
  expiresAt = 0;
let grantPending: Promise<Grant> | undefined;
function invalidateGrant(failedToken?: string) {
  if (!failedToken || grant?.token === failedToken) {
    grant = undefined;
    expiresAt = 0;
  }
}
const getGrant = Object.assign(
  async function getGrant() {
    if (grant && Date.now() < expiresAt) return grant;
    grantPending ??= channel
      .request('grant', {})
      .then((value) => {
        grant = value;
        expiresAt = Date.now() + Math.max(1, value.expiresIn - 30) * 1000;
        return value;
      })
      .finally(() => {
        grantPending = undefined;
      });
    return grantPending;
  },
  { invalidate: invalidateGrant },
);
const delay = (ms: number, signal: AbortSignal) =>
  new Promise<void>((resolve, reject) => {
    if (signal.aborted) {
      reject(new Error('cancelled'));
      return;
    }
    const abort = () => {
      clearTimeout(timer);
      reject(new Error('cancelled'));
    };
    const timer = setTimeout(() => {
      signal.removeEventListener('abort', abort);
      resolve();
    }, ms);
    signal.addEventListener('abort', abort, { once: true });
  });
const state: RuntimeState = {
  workspace: '',
  userId: '',
  workspaceReadOnly: false,
  nativeRepoStorage: false,
  metaReplica: undefined,
  presence: unknownPresence,
  knownProjects: [],
  machineReplicas: new Map(),
  catalogs: new Map(),
  unhealthy: new Set(),
  catchingUp: new Map(),
  workspaceReplica: undefined,
  pinSections: { sections: [], loaded: false },
};
const { machineReplicas, catalogs, unhealthy } = state;
const WORKSPACE_REPO_STORAGE_COOLDOWN_MS = 60_000;
const REPO_ERROR_GRACE_MS = 3_000;
let workspaceRepo: WorkspaceRepoSession | undefined;
let workspaceRepoPending:
  | { key: string; gen: number; promise: Promise<WorkspaceRepoSession> }
  | undefined;
let workspaceRepoGen = 0;
let workspaceRepoCooldownUntil = 0;

function currentWorkspaceRepo(): WorkspaceRepoSession | undefined {
  if (
    workspaceRepo &&
    workspaceRepo.workspaceId === state.workspace &&
    workspaceRepo.accountId === state.userId &&
    !workspaceRepo.destroyed()
  ) {
    return workspaceRepo;
  }
  return undefined;
}

function canUseWorkspaceRepo(): boolean {
  return (
    Date.now() >= workspaceRepoCooldownUntil &&
    isWorkspaceRepoAvailable(state.nativeRepoStorage)
  );
}

function enterWorkspaceRepoCooldown() {
  workspaceRepoCooldownUntil = Date.now() + WORKSPACE_REPO_STORAGE_COOLDOWN_MS;
}

setSettingsWorkspaceRepo(currentWorkspaceRepo);
setSessionWorkspaceRepo(async (workspaceId, signal) => {
  if (!canUseWorkspaceRepo() || state.workspace !== workspaceId) {
    return undefined;
  }
  const existing = currentWorkspaceRepo();
  if (existing) return existing;
  try {
    const repo = await ensureWorkspaceRepo(
      AbortSignal.any([signal, AbortSignal.timeout(8_000)]),
    );
    return repo.workspaceId === workspaceId && !repo.destroyed()
      ? repo
      : undefined;
  } catch (error) {
    if (isWorkspaceRepoStorageError(error)) {
      enterWorkspaceRepoCooldown();
    }
    return undefined;
  }
});

async function resetWorkspaceRepo() {
  workspaceRepoGen += 1;
  workspaceRepoCooldownUntil = 0;
  clearGitStateRetryTimer();
  gitStateRetryAfter.clear();
  lastCreationOptionsSignature = '';
  lastMetaProjectedFlock = undefined;
  lastMetaProjectedVersion = '';
  machineCatalogVersions.clear();
  const existing = workspaceRepo;
  workspaceRepo = undefined;
  workspaceRepoPending = undefined;
  if (existing) await existing.destroy();
}

function reconnectWorkspaceRepo() {
  void currentWorkspaceRepo()?.reconnect();
}

function raceSignal<T>(
  promise: Promise<T>,
  signal: AbortSignal,
  onLateResolve?: (value: T) => void,
): Promise<T> {
  if (signal.aborted) {
    if (onLateResolve) {
      void promise.then(onLateResolve, () => {});
    } else {
      void promise.catch(() => {});
    }
    return Promise.reject(new Error('cancelled'));
  }
  return new Promise<T>((resolve, reject) => {
    let settled = false;
    const onAbort = () => {
      settled = true;
      reject(new Error('cancelled'));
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

async function ensureWorkspaceRepo(
  signal: AbortSignal,
): Promise<WorkspaceRepoSession> {
  const existing = currentWorkspaceRepo();
  if (existing) return existing;
  const accountId = state.userId;
  const workspaceId = state.workspace;
  const key = `${accountId}:${workspaceId}`;
  const gen = workspaceRepoGen;
  if (
    !workspaceRepoPending ||
    workspaceRepoPending.key !== key ||
    workspaceRepoPending.gen !== gen
  ) {
    const stale = workspaceRepo;
    workspaceRepo = undefined;
    const scopedGrant: typeof getGrant = Object.assign(
      async () => {
        if (
          workspaceRepoGen !== gen ||
          state.workspace !== workspaceId ||
          state.userId !== accountId
        ) {
          throw new Error('workspace_changed');
        }
        return getGrant();
      },
      { invalidate: getGrant.invalidate },
    );
    const promise = (async () => {
      if (stale) await stale.destroy();
      const useNativeStorage = state.nativeRepoStorage;
      let created: WorkspaceRepoSession;
      try {
        created = await openWorkspaceRepo({
          accountId,
          workspaceId,
          getGrant: scopedGrant,
          ...(useNativeStorage
            ? {
                nativeStorage: (params) =>
                  channel.request('repoStorage', params),
              }
            : {}),
        });
      } catch (error) {
        if (isWorkspaceRepoStorageError(error)) {
          channel.emit('diagnostic', {
            stage: 'repo_open_failed',
            stream: 'repo',
            code: workspaceRepoErrorCode(error),
          });
        }
        throw error;
      }
      if (
        workspaceRepoGen !== gen ||
        state.workspace !== workspaceId ||
        state.userId !== accountId
      ) {
        await created.destroy();
        throw new Error('workspace_changed');
      }
      workspaceRepo = created;
      channel.emit('diagnostic', {
        stage: 'repo_storage_backend',
        stream: 'repo',
        code: created.storageBackend,
      });
      return created;
    })();
    workspaceRepoPending = { key, gen, promise };
    void promise.finally(() => {
      if (workspaceRepoPending?.promise === promise) {
        workspaceRepoPending = undefined;
      }
    });
  }
  return raceSignal(workspaceRepoPending.promise, signal);
}

function retryAfterOf(error: unknown): number {
  if (!error || typeof error !== 'object') return 0;
  const record = error as { retryAfterMs?: unknown; cause?: unknown };
  if (
    typeof record.retryAfterMs === 'number' &&
    Number.isFinite(record.retryAfterMs) &&
    record.retryAfterMs > 0
  ) {
    return record.retryAfterMs;
  }
  return record.cause ? retryAfterOf(record.cause) : 0;
}

const streamErrorFrom = streamErrorFromResult;

let stopPresence: (() => void) | undefined;
function startPresence() {
  stopPresence?.();
  stopPresence = watchMachinePresence(
    state.workspace,
    getGrant,
    (value) => {
      const previousOnline =
        state.presence.state === 'live'
          ? new Set(state.presence.onlineMachineIds)
          : undefined;
      state.presence = value;
      channel.emit('machinePresence', value);
      if (value.state === 'live') {
        const nextOnline = new Set(value.onlineMachineIds);
        if (previousOnline) {
          for (const id of previousOnline) {
            if (!nextOnline.has(id)) clearGitStateCooldown(id);
          }
        }
        let cameOnline = false;
        for (const id of nextOnline) {
          if (!previousOnline?.has(id)) {
            clearGitStateCooldown(id);
            cameOnline = true;
          }
        }
        if (cameOnline) publish();
      } else if (previousOnline) {
        for (const id of previousOnline) clearGitStateCooldown(id);
      }
    },
    (reader) => {
      state.getLiveSessionPresence = reader;
    },
    (liveReader) => {
      setSessionLiveStatusReader((sessionId, fallback) =>
        state.presence.state === 'live'
          ? liveReader?.(sessionId)
          : fallback?.type === 'initializing'
            ? fallback
            : undefined,
      );
      refreshSessionLiveStatus();
    },
  );
}

/** What the Status view layout and planner read, at the server clock's now. */
function statusSources(): StatusViewSources | undefined {
  const meta = catalogs.get('meta');
  if (!meta) return undefined;
  const machineCatalogs = new Map(
    meta.machineIds.flatMap((id) => {
      const catalog = catalogs.get(id);
      return catalog ? [[id, catalog] as const] : [];
    }),
  );
  return {
    catalog: meta,
    machineCatalogs,
    userId: state.userId,
    readOnly: state.workspaceReadOnly,
    sections: state.pinSections.sections,
    sectionsLoaded: state.pinSections.loaded,
    nowMs: serverClock.now(),
  };
}

/**
 * A failed append left a local commit the server never accepted. Drop that
 * replica and bootstrap it again so the commit is neither shown nor replayed.
 * A newer replica (the stream already reconnected) is left alone.
 */
function discardReplica(replica: StatusViewDirtyReplica, flock: Flock) {
  const current =
    replica === 'meta' ? state.metaReplica : state.workspaceReplica;
  if (current?.flock !== flock) return;
  const mode = replica === 'meta' ? 'meta' : WORKSPACE_STREAM;
  watchers.get(mode)?.abort();
  watchers.delete(mode);
  if (replica === 'meta') {
    state.metaReplica = undefined;
    metaHttpCursor = undefined;
  } else state.workspaceReplica = undefined;
  channel.emit('diagnostic', { stage: 'replica_discarded', stream: mode });
  watch(mode);
}

/** The Status view plans for the conversation a Tab or side chat belongs to. */
function touchWrites(sessionId: string) {
  const sources = statusSources();
  return sources
    ? planCommand(sources, {
        type: 'touchOnSend',
        sessionId: conversationOf(sources.catalog.sessions, sessionId),
      })
    : [];
}

/** A send outside the dispatch pointer (guide, edit and resend): `touchOnSend` alone. */
async function touchOnSend(sessionId: string) {
  const meta = state.metaReplica;
  if (!meta || state.unhealthy.has('meta')) return;
  const writes = touchWrites(sessionId);
  if (!writes.length) return;
  await applyStatusViewWrites(writes, meta, undefined, (replica) =>
    discardReplica(replica, meta.flock),
  );
  void currentWorkspaceRepo()
    ?.persistMeta()
    .catch(() => {});
  if (state.metaReplica === meta) {
    projectMeta(meta.flock);
    publish();
  }
}
setSessionSendObserver((sessionId) => {
  void touchOnSend(sessionId).catch(() =>
    channel.emit('diagnostic', {
      stage: 'touch_on_send_failed',
      stream: 'meta',
    }),
  );
});

async function markDispatch(sessionId: string, turnId: string, queued = false) {
  if (!state.metaReplica) throw new Error('metadata_not_ready');
  const { flock, client } = state.metaReplica;
  await stageFlockAppend(flock, client, (staged) => {
    // A sent message brings a Later or Settled conversation back (`touchOnSend`),
    // in the same append as the dispatch pointer.
    for (const write of touchWrites(sessionId))
      if (write.type === 'session') setSessionPatch(staged, write);
    if (queued) {
      const key = ['m', `session-${sessionId}`, 'messageQueueUpdatedAt'];
      const previous = staged.get(key);
      const updatedAt = Math.max(
        Date.now(),
        typeof previous === 'number' && Number.isFinite(previous)
          ? previous + 1
          : 0,
      );
      staged.set(key, updatedAt);
      const frontiers = sessionDoc(sessionId)?.frontiers();
      if (frontiers) {
        staged.set(['m', `session-${sessionId}`, 'messageQueueUpdateVersion'], {
          updatedAt,
          frontiers,
        });
      }
    } else {
      staged.set(['m', `session-${sessionId}`, 'latestUserMsgId'], turnId);
      staged.set(
        ['m', `session-${sessionId}`, 'lastMissingHistoryUserMsgId'],
        undefined,
      );
    }
  });
  void currentWorkspaceRepo()
    ?.persistMeta()
    .catch(() => {});
  if (state.metaReplica?.flock === flock) {
    projectMetaRooms(flock, [`session-${sessionId}`]);
    publish();
  }
}
const STALL_GRACE_MS = 15_000;
const CATALOG_LIMIT = 16 * 1024 * 1024;
const watchers = new Map<string, AbortController>();
let metaNextReadSeq = 0;
let metaConfirmedReadSeq = 0;
let metaHttpCursor:
  | { replica: MetaReplica; offset: string; cursor: string | undefined }
  | undefined;
let metaConfirmSync:
  { workspaceId: string; seq: number; promise: Promise<void> } | undefined;

async function syncMetaForConfirmation(
  workspaceId: string,
  minSeq: number,
): Promise<void> {
  if (state.workspace !== workspaceId) return;
  if (metaConfirmedReadSeq >= minSeq) return;
  if (
    metaConfirmSync &&
    metaConfirmSync.workspaceId === workspaceId &&
    metaConfirmSync.seq >= minSeq
  ) {
    return metaConfirmSync.promise;
  }
  const replica = state.metaReplica;
  if (!replica || state.unhealthy.has('meta')) return;
  const syncSeq = ++metaNextReadSeq;
  const watcherSignal = watchers.get('meta')?.signal;
  const abort = new AbortController();
  const timer = setTimeout(() => abort.abort(), 8_000);
  const syncSignal = watcherSignal
    ? AbortSignal.any([watcherSignal, abort.signal])
    : abort.signal;
  const run = (async () => {
    const repo = currentWorkspaceRepo();
    if (
      repo &&
      repo.workspaceId === workspaceId &&
      (repo.repo.getMeta() as unknown as Flock) === replica.flock
    ) {
      const { flock, result } = await repo.syncMetaOnce(syncSignal);
      if (
        !result.ok ||
        state.workspace !== workspaceId ||
        state.metaReplica !== replica ||
        state.metaReplica.flock !== flock ||
        state.unhealthy.has('meta')
      ) {
        return;
      }
      metaConfirmedReadSeq = Math.max(metaConfirmedReadSeq, syncSeq);
      if (projectMeta(flock)) publish();
      return;
    }
    const cursorState = metaHttpCursor;
    if (!cursorState || cursorState.replica !== replica) return;
    let offset = cursorState.offset;
    let cursor = cursorState.cursor;
    let size = 0;
    let imported = false;
    const checkpoint = catalogImportCheckpoint(syncSignal);
    for (let page = 0; page < 100; page++) {
      syncSignal.throwIfAborted();
      const res = await replica.client.readOnce({
        offset,
        cursor,
        signal: syncSignal,
      });
      if (
        !res.ok ||
        state.workspace !== workspaceId ||
        state.metaReplica !== replica ||
        state.unhealthy.has('meta')
      ) {
        return;
      }
      const next = res.result;
      if (next.payload?.body.length) {
        size += next.payload.body.length;
        if (size > CATALOG_LIMIT) return;
        checkpoint.reset?.();
        await importCatalogUpdates(
          replica.flock,
          next.payload.body,
          checkpoint,
        );
        if (
          state.workspace !== workspaceId ||
          state.metaReplica !== replica ||
          state.unhealthy.has('meta')
        ) {
          return;
        }
        imported = true;
      }
      if (next.nextOffset === offset && !next.upToDate) return;
      offset = next.nextOffset;
      cursor = next.cursor;
      if (next.upToDate) {
        metaConfirmedReadSeq = Math.max(metaConfirmedReadSeq, syncSeq);
        if (imported && projectMeta(replica.flock)) publish();
        return;
      }
      if (next.closed) return;
    }
  })()
    .catch(() => {})
    .finally(() => {
      clearTimeout(timer);
      if (metaConfirmSync?.promise === run) metaConfirmSync = undefined;
    });
  metaConfirmSync = { workspaceId, seq: syncSeq, promise: run };
  return run;
}
const broker = async (operation: string, args: object) => {
  try {
    const { value } = await channel.request('shareRequest', {
      workspaceId: state.workspace,
      operation,
      args,
    } as ShareRequestParams);
    return value;
  } catch (error) {
    throw new Error(
      error instanceof ContractError && error.code === 'timeout'
        ? 'share_request_timeout'
        : 'share_request_failed',
    );
  }
};
const GIT_STATE_FAILURE_COOLDOWN_MS = 30_000;
const gitRepos = new Map<string, string>();
const gitStateInFlight = new Set<string>();
const gitStateResolved = new Set<string>();
const gitStateRetryAfter = new Map<
  string,
  { until: number; machineId: string }
>();
const gitStateMachineEpoch = new Map<string, number>();
let gitStateQueue = Promise.resolve();
let gitStateRetryTimer: ReturnType<typeof setTimeout> | undefined;

function clearGitStateRetryTimer() {
  if (gitStateRetryTimer !== undefined) {
    clearTimeout(gitStateRetryTimer);
    gitStateRetryTimer = undefined;
  }
}

function scheduleGitStateRetry() {
  clearGitStateRetryTimer();
  const workspace = state.workspace;
  if (!foreground || !workspace || !gitStateRetryAfter.size) return;
  const prefix = `${workspace}\0`;
  let earliest = Infinity;
  for (const [key, entry] of gitStateRetryAfter) {
    if (key.startsWith(prefix) && entry.until < earliest) {
      earliest = entry.until;
    }
  }
  if (!Number.isFinite(earliest)) return;
  const waitMs = Math.max(0, earliest - Date.now());
  gitStateRetryTimer = setTimeout(() => {
    gitStateRetryTimer = undefined;
    const now = Date.now();
    let shouldPublish = false;
    for (const [key, entry] of [...gitStateRetryAfter]) {
      if (entry.until > now) continue;
      gitStateRetryAfter.delete(key);
      if (
        foreground &&
        state.workspace === workspace &&
        key.startsWith(prefix) &&
        state.presence.state === 'live' &&
        state.presence.onlineMachineIds.includes(entry.machineId)
      ) {
        shouldPublish = true;
      }
    }
    scheduleGitStateRetry();
    if (shouldPublish) publish();
  }, waitMs);
}

function clearGitStateCooldown(machineId: string) {
  gitStateMachineEpoch.set(
    machineId,
    (gitStateMachineEpoch.get(machineId) ?? 0) + 1,
  );
  let removed = false;
  for (const [key, entry] of gitStateRetryAfter) {
    if (entry.machineId === machineId) {
      gitStateRetryAfter.delete(key);
      removed = true;
    }
  }
  if (removed) scheduleGitStateRetry();
}

// ponytail: one confirmed ask per project per runtime once its machine is online;
// offline machines skip without blocking the queue, transient RPC failures back
// off briefly instead of sticking forever, and offline/online transitions clear
// cooldown so reconnected machines retry automatically.
function askGitState(project: Project) {
  const localProjectId = project.id.split(':local:')[1];
  const workspace = state.workspace;
  const askedKey = `${workspace}\0${project.id}`;
  if (
    project.repoFullName ||
    !localProjectId ||
    !workspace ||
    !state.userId ||
    gitStateInFlight.has(askedKey) ||
    gitStateResolved.has(askedKey) ||
    state.presence.state !== 'live' ||
    !state.presence.onlineMachineIds.includes(project.machineId)
  )
    return;
  const cooldown = gitStateRetryAfter.get(askedKey);
  if (cooldown && Date.now() < cooldown.until) return;
  if (gitStateRetryAfter.delete(askedKey)) scheduleGitStateRetry();
  gitStateInFlight.add(askedKey);
  gitStateQueue = gitStateQueue.then(() => {
    if (
      state.workspace !== workspace ||
      !state.userId ||
      state.presence.state !== 'live' ||
      !state.presence.onlineMachineIds.includes(project.machineId)
    ) {
      gitStateInFlight.delete(askedKey);
      return;
    }
    const startedEpoch = gitStateMachineEpoch.get(project.machineId) ?? 0;
    const rpcAbort = new AbortController();
    const rpcTimer = setTimeout(() => rpcAbort.abort(), 20000);
    let retryAfterBounce = false;
    const recordFailure = () => {
      if (state.workspace !== workspace) return;
      const currentEpoch = gitStateMachineEpoch.get(project.machineId) ?? 0;
      if (currentEpoch !== startedEpoch) {
        retryAfterBounce = true;
        return;
      }
      gitStateRetryAfter.set(askedKey, {
        until: Date.now() + GIT_STATE_FAILURE_COOLDOWN_MS,
        machineId: project.machineId,
      });
      scheduleGitStateRetry();
    };
    return machineRpc(
      workspace,
      project.machineId,
      'local-project/git-state',
      { localProjectId, requestedByUserId: state.userId },
      getGrant,
      rpcAbort.signal,
    )
      .then(
        (reply) => {
          if (state.workspace !== workspace) return;
          const result = reply.result as
            | {
                success?: boolean;
                state?: { git?: boolean; githubRepoFullName?: unknown };
              }
            | undefined;
          if (!result?.success) {
            recordFailure();
            return;
          }
          gitStateResolved.add(askedKey);
          if (gitStateRetryAfter.delete(askedKey)) scheduleGitStateRetry();
          const repo = result.state?.git
            ? String(result.state.githubRepoFullName ?? '').trim()
            : '';
          if (!repo) return;
          gitRepos.set(project.id, repo);
          publish();
        },
        () => {
          recordFailure();
        },
      )
      .finally(() => {
        clearTimeout(rpcTimer);
        gitStateInFlight.delete(askedKey);
        if (
          retryAfterBounce &&
          state.workspace === workspace &&
          state.presence.state === 'live' &&
          state.presence.onlineMachineIds.includes(project.machineId)
        ) {
          publish();
        }
      });
  });
}
setSessionUsageReader((sessionId, modelId) => {
  const meta = catalogs.get('meta');
  const session = meta?.sessions.find((s) => s.id === sessionId);
  const machine =
    session && catalogs.get(session.machineId)?.agentUsage?.[session.machineId];
  return sessionQuotaProjection(
    session,
    session
      ? {
          configs: machine?.configs ?? [],
          quotas: mergeAgentQuotas(
            meta?.agentUsage?.[session.machineId]?.quotas ?? [],
            machine?.quotas ?? [],
          ),
        }
      : undefined,
    modelId,
  );
});
const acquireCatalogBootstrap = catalogBootstrapSlots(2);
let revision = 0;
let lastPublished = '';
let lastCreationOptionsSignature = '';
let lastMetaProjectedFlock: Flock | undefined;
let lastMetaProjectedVersion = '';
let metaDirty: {
  flock: Flock | undefined;
  full: boolean;
  rooms: Set<string>;
} = { flock: undefined, full: true, rooms: new Set() };
const machineCatalogVersions = new Map<string, number>();
let publishTimer: ReturnType<typeof setTimeout> | undefined;
let statusTimer: ReturnType<typeof setTimeout> | undefined;
let foreground = false;

function flockVersionKey(flock: Flock): string | undefined {
  if (typeof flock.version !== 'function') return undefined;
  return JSON.stringify(flock.version());
}

function recordMetaBatch(
  flock: Flock,
  batch?: { events?: readonly { key: unknown[] }[] },
) {
  if (metaDirty.flock !== flock) {
    metaDirty = { flock, full: true, rooms: new Set() };
    return;
  }
  if (!batch || !Array.isArray(batch.events)) {
    metaDirty.full = true;
    return;
  }
  for (const ev of batch.events) {
    const key = ev?.key;
    if (!Array.isArray(key) || key.length < 2) continue;
    const prefix = key[0];
    const room = key[1];
    if ((prefix !== 'e' && prefix !== 'm') || typeof room !== 'string')
      continue;
    if (room.startsWith('session-') && !room.startsWith('session-comment-')) {
      metaDirty.rooms.add(room);
    } else if (room.startsWith('machine-')) {
      metaDirty.full = true;
    }
  }
}

function mergeMetaProjects(
  existing: Project[],
  incoming: Project[],
): Project[] {
  if (!incoming.length) return existing;
  const unique = new Map(existing.map((p) => [p.id, p]));
  let changed = false;
  for (const p of incoming) {
    const first = unique.get(p.id);
    if (!first) {
      unique.set(p.id, p);
      changed = true;
      continue;
    }
    const repositories = [
      ...new Set([...(first.repositories ?? []), ...(p.repositories ?? [])]),
    ];
    const nextRepo =
      !first.repoFullName && p.repoFullName
        ? p.repoFullName
        : first.repoFullName;
    const sameRepos =
      repositories.length === (first.repositories?.length ?? 0) &&
      repositories.every((r, i) => r === first.repositories?.[i]);
    if (nextRepo === first.repoFullName && sameRepos) continue;
    unique.set(p.id, {
      ...first,
      ...(nextRepo ? { repoFullName: nextRepo } : {}),
      ...(repositories.length ? { repositories } : {}),
    });
    changed = true;
  }
  return changed ? [...unique.values()] : existing;
}

function projectMeta(flock: Flock): boolean {
  const version = flockVersionKey(flock);
  if (
    version !== undefined &&
    flock === lastMetaProjectedFlock &&
    version === lastMetaProjectedVersion &&
    catalogs.has('meta')
  ) {
    metaDirty = { flock, full: false, rooms: new Set() };
    return false;
  }
  catalogs.set('meta', projectRows(flock.scan({ includeRaw: false }), 'meta'));
  lastMetaProjectedFlock = flock;
  lastMetaProjectedVersion = version ?? '';
  metaDirty = { flock, full: false, rooms: new Set() };
  return true;
}

function projectMetaRooms(
  flock: Flock,
  extraRooms: readonly string[] = [],
): boolean {
  const version = flockVersionKey(flock);
  if (
    version !== undefined &&
    flock === lastMetaProjectedFlock &&
    version === lastMetaProjectedVersion &&
    catalogs.has('meta')
  ) {
    metaDirty = { flock, full: false, rooms: new Set() };
    return false;
  }
  const current = catalogs.get('meta');
  if (
    !current ||
    flock !== lastMetaProjectedFlock ||
    metaDirty.flock !== flock ||
    metaDirty.full
  ) {
    return projectMeta(flock);
  }
  const rooms = new Set<string>(metaDirty.rooms);
  for (const room of extraRooms) {
    if (room.startsWith('session-') && !room.startsWith('session-comment-'))
      rooms.add(room);
  }
  metaDirty.rooms.clear();
  if (!rooms.size) {
    lastMetaProjectedVersion = version ?? '';
    return false;
  }
  const nextSessions = [...current.sessions];
  const indexById =
    rooms.size > 2
      ? new Map(nextSessions.map((s, i) => [s.id, i] as const))
      : undefined;
  const addedProjects: Project[] = [];
  let changed = false;
  for (const room of rooms) {
    const id = room.slice(8);
    const active = flock.get(['e', room]) === true;
    const existingIndex = indexById
      ? (indexById.get(id) ?? -1)
      : nextSessions.findIndex((s) => s.id === id);
    if (!active) {
      if (existingIndex >= 0) return projectMeta(flock);
      continue;
    }
    const rows = flock.scan({ prefix: ['m', room], includeRaw: false });
    const projected = projectRows(
      [{ key: ['e', room], value: true }, ...rows],
      'meta',
    );
    const nextSession = projected.sessions[0];
    if (!nextSession) {
      if (existingIndex >= 0) return projectMeta(flock);
      continue;
    }
    if (existingIndex >= 0) {
      if (nextSessions[existingIndex]!.projectId !== nextSession.projectId)
        return projectMeta(flock);
      nextSessions[existingIndex] = nextSession;
    } else {
      if (indexById) indexById.set(nextSession.id, nextSessions.length);
      nextSessions.push(nextSession);
    }
    if (projected.projects.length) addedProjects.push(...projected.projects);
    changed = true;
  }
  const nextProjects = mergeMetaProjects(current.projects, addedProjects);
  if (changed || nextProjects !== current.projects) {
    catalogs.set('meta', {
      ...current,
      sessions: nextSessions,
      projects: nextProjects,
    });
  }
  lastMetaProjectedFlock = flock;
  lastMetaProjectedVersion = version ?? '';
  return changed || nextProjects !== current.projects;
}

function patchMetaSession(
  flock: Flock,
  sessionId: string,
  patch: Partial<import('../models/catalog.ts').Session>,
): boolean {
  const current = catalogs.get('meta');
  if (!current || state.metaReplica?.flock !== flock) return false;
  const index = current.sessions.findIndex((s) => s.id === sessionId);
  if (index < 0) return false;
  const nextSessions = [...current.sessions];
  nextSessions[index] = { ...nextSessions[index]!, ...patch };
  catalogs.set('meta', { ...current, sessions: nextSessions });
  const before = lastStagedBeforeVersion(flock);
  const after = flockVersionKey(flock);
  if (
    before !== undefined &&
    after !== undefined &&
    flock === lastMetaProjectedFlock &&
    before === lastMetaProjectedVersion
  ) {
    lastMetaProjectedVersion = after;
  }
  return true;
}
/**
 * Republishes when the Status view changes by time alone (wake-up, auto-settle).
 * Only in the foreground: becoming active republishes anyway.
 */
function scheduleStatusRefresh(at: number | null) {
  if (statusTimer !== undefined) clearTimeout(statusTimer);
  statusTimer = undefined;
  if (at === null || !foreground) return;
  const delay = Math.min(2 ** 31 - 1, Math.max(0, at - serverClock.now()) + 50);
  statusTimer = setTimeout(() => {
    statusTimer = undefined;
    publish();
  }, delay);
}
/**
 * Metadata observers follow the current meta replica. A reconnect replaces
 * that replica, so callers never subscribe to a Flock captured earlier.
 */
const metaObservers = new Set<{
  wake: (batch?: MetaObserverBatch) => void;
  filter?: (batch: MetaObserverBatch) => boolean;
}>();
let metaObserved: { flock: Flock; unsubscribe: () => void } | undefined;
function notifyMetaObservers(batch?: MetaObserverBatch) {
  for (const observer of [...metaObservers]) {
    if (!batch || !observer.filter || observer.filter(batch)) {
      observer.wake(batch);
    }
  }
}
function followMetaReplica(notify: boolean) {
  const flock = metaObservers.size ? state.metaReplica?.flock : undefined;
  if (metaObserved?.flock === flock) return;
  metaObserved?.unsubscribe();
  metaObserved = flock && {
    flock,
    unsubscribe: flock.subscribe((batch) => notifyMetaObservers(batch)),
  };
  if (flock && notify) notifyMetaObservers();
}
function observeMeta(
  wake: (batch?: MetaObserverBatch) => void,
  filter?: (batch: MetaObserverBatch) => boolean,
) {
  const entry = { wake, filter };
  metaObservers.add(entry);
  followMetaReplica(false);
  return () => {
    metaObservers.delete(entry);
    followMetaReplica(false);
  };
}
function publish() {
  // Every installed or caught-up catalog publishes; follow a replaced replica.
  followMetaReplica(true);
  if (publishTimer !== undefined) return;
  // Keep initial startup crisp (16ms), then coalesce subsequent bursts gently.
  // Read the current scope at flush time; never retain an old catalog payload.
  const delayMs = lastPublished ? 50 : 16;
  publishTimer = setTimeout(() => {
    publishTimer = undefined;
    publishNow();
  }, delayMs);
}
function publishNow() {
  const meta = catalogs.get('meta');
  if (!meta) return;
  const expected = new Set(['meta', WORKSPACE_STREAM, ...meta.machineIds]);
  for (const [id, controller] of watchers)
    if (!expected.has(id)) {
      controller.abort();
      watchers.delete(id);
      catalogs.delete(id);
      machineReplicas.delete(id);
      machineCatalogVersions.delete(id);
      unhealthy.delete(id);
    }
  const onlineSet =
    state.presence.state === 'live'
      ? new Set(state.presence.onlineMachineIds)
      : undefined;
  const orderedMachines = onlineSet
    ? [
        ...meta.machineIds.filter((id) => onlineSet.has(id)),
        ...meta.machineIds.filter((id) => !onlineSet.has(id)),
      ]
    : meta.machineIds;
  for (const machine of orderedMachines)
    if (!watchers.has(machine)) watch(machine);
  if (!watchers.has(WORKSPACE_STREAM)) watch(WORKSPACE_STREAM);
  refreshSessionUsage();
  const nextCreationOptionsSignature = JSON.stringify({
    workspace: state.workspace,
    metaUnhealthy: unhealthy.has('meta'),
    machineIds: meta.machineIds,
    machineNames: meta.machineNames,
    unhealthy: [...unhealthy].sort(),
    machines: meta.machineIds.map((id) => [
      id,
      machineCatalogVersions.get(id) ?? 0,
    ]),
  });
  if (nextCreationOptionsSignature !== lastCreationOptionsSignature) {
    lastCreationOptionsSignature = nextCreationOptionsSignature;
    channel.emit('creationOptionsChanged', {});
  }
  if (unhealthy.has('meta')) return;
  const projects = new Map(meta.projects.map((p) => [p.id, p]));
  for (const id of meta.machineIds)
    for (const p of catalogs.get(id)?.projects ?? [])
      projects.set(p.id, { ...projects.get(p.id), ...p });
  for (const [id, p] of projects) {
    const repo = gitRepos.get(id);
    if (repo && !p.repoFullName) projects.set(id, { ...p, repoFullName: repo });
    else askGitState(p);
  }
  const agentUsage = Object.fromEntries(
    meta.machineIds.map((id) => {
      const usage = catalogs.get(id)?.agentUsage?.[id];
      return [
        id,
        {
          configs: usage?.configs ?? [],
          quotas: mergeAgentQuotas(
            meta.agentUsage?.[id]?.quotas ?? [],
            usage?.quotas ?? [],
          ),
        },
      ];
    }),
  );
  const machineLanHubHosting: Record<string, LanHubHostingKind> = {
    ...(meta.machineLanHubHosting ?? {}),
  };
  const machinePaHostEligible: Record<string, boolean> = {};
  for (const id of meta.machineIds) {
    const hasSyncedCatalog = catalogs.has(id);
    const syncedConfigCount = agentUsage[id]?.configs.length ?? 0;
    const lanAgentCount = meta.machineLanAgentCounts?.[id] ?? 0;
    const hosting = machineLanHubHosting[id];
    if (hosting === 'hub_only' && syncedConfigCount > 0) {
      machineLanHubHosting[id] = 'hub_and_agent';
    }
    const effectiveHosting = machineLanHubHosting[id];
    machinePaHostEligible[id] = isEligiblePaHostMachine({
      lanHubHosting: effectiveHosting,
      lanAgentCount,
      syncedConfigCount,
      hasAgentCatalog: hasSyncedCatalog,
    });
  }
  const merged = keepRepos(
    {
      ...meta,
      agentUsage,
      machinePaHostEligible,
      ...(Object.keys(machineLanHubHosting).length
        ? { machineLanHubHosting }
        : {}),
      projects: [...projects.values()].sort((a, b) =>
        a.name.localeCompare(b.name),
      ),
      sessions: [...meta.sessions].sort((a, b) =>
        b.createdAt.localeCompare(a.createdAt),
      ),
    },
    { projects: state.knownProjects },
  );
  state.knownProjects = merged.projects;
  const sources = statusSources();
  const statusView = sources && catalogStatusView(sources);
  scheduleStatusRefresh(statusView ? statusViewNextChangeAt(statusView) : null);
  const baseJson = JSON.stringify({
    ...merged,
    pinSections: state.pinSections.sections,
    ...(state.hebi8Pa ? { hebi8Pa: state.hebi8Pa } : {}),
  });
  // The computation instant alone is not a change worth a new revision, but a
  // new server-clock calibration is: hosts learn the offset from `nowMs`.
  let statusViewSig = '';
  let catalogJson = baseJson;
  if (statusView) {
    const mineJson = JSON.stringify(statusView.mine);
    const teamJson = JSON.stringify(statusView.team);
    const loadedJson = JSON.stringify(statusView.sectionsLoaded);
    statusViewSig = `${mineJson}|${teamJson}|${loadedJson}`;
    const statusViewField = `"statusView":{"mine":${mineJson},"team":${teamJson},"nowMs":${JSON.stringify(statusView.nowMs)},"sectionsLoaded":${loadedJson}}`;
    catalogJson =
      baseJson === '{}'
        ? `{${statusViewField}}`
        : `${baseJson.slice(0, -1)},${statusViewField}}`;
  }
  const signature = `${baseJson}|${statusViewSig}|${serverClock.offset()}`;
  if (signature !== lastPublished) {
    lastPublished = signature;
    channel.emit('catalog', {
      catalog: catalogJson,
      revision: ++revision,
    });
  }
  channel.emit('synced', { revision, streams: watchers.size });
}
function watch(mode: string) {
  // The workspace settings stream only feeds pin sections: its health never
  // gates machines, files or the catalog (`unhealthy`), and it keeps the last
  // sections through failures.
  const workspaceStream = mode === WORKSPACE_STREAM;
  const markUnhealthy = () => {
    if (workspaceStream) {
      if (state.workspaceReplica) state.workspaceReplica.synced = false;
      return;
    }
    unhealthy.add(mode);
  };
  let finishCatchUp: (() => void) | undefined;
  const trackCatchUp = () => {
    if (finishCatchUp || !state.catchingUp) return;
    let pending!: Promise<void>;
    pending = new Promise<void>((resolve) => {
      finishCatchUp = () => {
        finishCatchUp = undefined;
        if (state.catchingUp?.get(mode) === pending)
          state.catchingUp.delete(mode);
        resolve();
      };
    });
    state.catchingUp.set(mode, pending);
  };
  const startCatchUp = () => {
    if (workspaceStream) {
      if (state.workspaceReplica) state.workspaceReplica.synced = false;
      return;
    }
    unhealthy.add(mode);
    trackCatchUp();
  };
  const endCatchUp = () => finishCatchUp?.();
  watchers.get(mode)?.abort();
  const controller = new AbortController();
  watchers.set(mode, controller);
  const { signal } = controller;
  signal.addEventListener('abort', endCatchUp, { once: true });
  // Track initial error-free meta and machine stream bootstraps without marking
  // unhealthy so read-only creation options and Role listings can wait briefly
  // instead of failing or reporting missing machines right after Home syncs.
  if (!workspaceStream) trackCatchUp();
  const reportError = (
    reason:
      'catalog_limit' | 'stream_closed' | 'stalled_cursor' | 'network_or_auth',
  ) => {
    // Native hosts interpret syncError as workspace unavailability. A machine
    // failure only removes that machine's readiness, not the meta directory.
    if (mode === 'meta') channel.emit('syncError', { reason, stream: mode });
    else
      channel.emit('diagnostic', {
        stage: `sync_error:${reason}`,
        stream: mode,
      });
  };
  void (async () => {
    try {
      let failures = 0;
      let providerSignature = '';
      let roleSignature = '';
      let mcpSignature = '';
      let preparedBootstrap:
        | {
            data: NonNullable<Awaited<ReturnType<typeof readCatalogRefresh>>>;
            seq: number;
          }
        | undefined;
      const streamNameFor = () => {
        if (mode === 'meta') return `${state.workspace}:meta`;
        if (workspaceStream) return `${state.workspace}:wf:workspace`;
        return `${state.workspace}:mf:${mode}`;
      };
      const publishWorkspaceFlock = (flock: Flock, client: StreamsClient) => {
        if (state.workspaceReplica?.flock !== flock)
          state.workspaceReplica = { flock, client, synced: true };
        else {
          state.workspaceReplica.missing = false;
          state.workspaceReplica.synced = true;
        }
        state.pinSections = {
          sections: pinSectionRows(
            flock.scan({ prefix: ['pinSection'], includeRaw: false }),
          ),
          loaded: true,
        };
        state.hebi8Pa =
          normalizeWorkspaceHebi8PaSetting(flock.get(['setting', 'hebi8Pa'])) ??
          undefined;
        const nextRoleSignature = JSON.stringify(
          flock
            .scan({ prefix: ['agentRole'], includeRaw: false })
            .filter((row) => row.key.length === 2 && row.key[0] === 'agentRole')
            .map((row) => [String(row.key[1]), row.value] as const)
            .sort(([a], [b]) => a.localeCompare(b)),
        );
        if (nextRoleSignature !== roleSignature) {
          roleSignature = nextRoleSignature;
          channel.emit('agentRolesChanged', {});
        }
        const nextMcpSignature = JSON.stringify([
          flock
            .scan({ prefix: ['mcpServer'], includeRaw: false })
            .filter((row) => row.key.length === 2 && row.key[0] === 'mcpServer')
            .map((row) => [String(row.key[1]), row.value] as const)
            .sort(([a], [b]) => a.localeCompare(b)),
          flock
            .scan({ prefix: ['projectMcpDefault'], includeRaw: false })
            .filter(
              (row) =>
                row.key.length === 2 && row.key[0] === 'projectMcpDefault',
            )
            .map((row) => [String(row.key[1]), row.value] as const)
            .sort(([a], [b]) => a.localeCompare(b)),
        ]);
        if (nextMcpSignature !== mcpSignature) {
          mcpSignature = nextMcpSignature;
          channel.emit('mcpCatalogChanged', {});
        }
        publish();
      };
      const publishCatalogFlock = (
        flock: Flock,
        client: StreamsClient,
        incremental = false,
      ) => {
        if (mode === 'meta') {
          const first = !state.metaReplica;
          const replaced = state.metaReplica?.flock !== flock;
          const wasUnhealthy = unhealthy.has(mode);
          const changed =
            !incremental || first || replaced || wasUnhealthy
              ? projectMeta(flock)
              : projectMetaRooms(flock);
          // Keep the replica's identity across polls: in-flight calls
          // compare it to detect a reconnect, not a routine update.
          if (replaced) state.metaReplica = { flock, client };
          unhealthy.delete(mode);
          endCatchUp();
          if (first || replaced || wasUnhealthy || failures > 0)
            resumeSessions();
          if (!changed && !first && !replaced && !wasUnhealthy) return;
        } else {
          const rows = flock.scan({ includeRaw: false });
          catalogs.set(mode, projectRows(rows, mode));
          machineReplicas.set(mode, flock);
          machineCatalogVersions.set(
            mode,
            (machineCatalogVersions.get(mode) ?? 0) + 1,
          );
          unhealthy.delete(mode);
          endCatchUp();
          const nextSignature = JSON.stringify(
            providerRows(flock, mode, false, rows),
          );
          if (nextSignature !== providerSignature) {
            providerSignature = nextSignature;
            channel.emit('agentProvidersChanged', { machineId: mode });
          }
        }
        publish();
      };

      const handleMissingWorkspace = (
        createClient: () => StreamsClient | undefined,
      ) => {
        let changed = false;
        if (!state.workspaceReplica) {
          const missingClient = createClient();
          if (missingClient) {
            state.workspaceReplica = {
              flock: new Flock(`lody-ios-${crypto.randomUUID()}`),
              client: missingClient,
              missing: true,
              synced: false,
            };
            state.pinSections = { sections: [], loaded: true };
            changed = true;
          }
        } else if (
          state.workspaceReplica.missing &&
          (state.workspaceReplica.synced || !state.pinSections.loaded)
        ) {
          state.workspaceReplica.synced = false;
          state.pinSections = { sections: [], loaded: true };
          state.hebi8Pa = undefined;
          changed = true;
        }
        if (state.hebi8Pa !== undefined) {
          state.hebi8Pa = undefined;
          changed = true;
        }
        if (roleSignature !== '[]') {
          roleSignature = '[]';
          channel.emit('agentRolesChanged', {});
          changed = true;
        }
        if (mcpSignature !== '[]') {
          mcpSignature = '[]';
          channel.emit('mcpCatalogChanged', {});
          changed = true;
        }
        if (changed) publish();
      };
      const handleMissingMachine = () => {
        const existing = catalogs.get(mode);
        const hadEmpty =
          existing !== undefined &&
          existing.projects.length === 0 &&
          existing.sessions.length === 0 &&
          existing.machineIds.length === 0 &&
          !existing.agentUsage;
        const wasUnhealthy = unhealthy.delete(mode);
        endCatchUp();
        if (!hadEmpty) {
          catalogs.set(mode, { projects: [], sessions: [], machineIds: [] });
          publish();
        } else if (wasUnhealthy) {
          publish();
        }
      };
      if (canUseWorkspaceRepo()) {
        let degradedToHttp = false;
        while (!signal.aborted && !degradedToHttp) {
          let subscription:
            | Awaited<
                ReturnType<WorkspaceRepoSession['joinMeta']>
              >['subscription']
            | undefined;
          let unsubFlock: (() => void) | undefined;
          let unsubStatus: (() => void) | undefined;
          let errorGraceTimer: ReturnType<typeof setTimeout> | undefined;
          let applyTimer: ReturnType<typeof setTimeout> | undefined;
          const clearErrorGrace = () => {
            if (errorGraceTimer !== undefined) {
              clearTimeout(errorGraceTimer);
              errorGraceTimer = undefined;
            }
          };
          const clearApplyTimer = () => {
            if (applyTimer !== undefined) {
              clearTimeout(applyTimer);
              applyTimer = undefined;
            }
          };
          let releaseBootstrap = () => {};
          const cleanupRoom = () => {
            clearErrorGrace();
            clearApplyTimer();
            unsubFlock?.();
            unsubFlock = undefined;
            unsubStatus?.();
            unsubStatus = undefined;
            subscription?.unsubscribe();
            subscription = undefined;
            releaseBootstrap();
            releaseBootstrap = () => {};
            endCatchUp();
          };
          try {
            const repoSession = await ensureWorkspaceRepo(signal);
            if (signal.aborted) return;
            if (mode !== 'meta' && !workspaceStream)
              releaseBootstrap = await acquireCatalogBootstrap(
                signal,
                () =>
                  state.presence.state === 'live' &&
                  state.presence.onlineMachineIds.includes(mode),
              );
            const stream = streamNameFor();
            const roomKey = mode === 'meta' ? 'meta' : `flock:${stream}`;
            const client = new StreamsClient({
              url: `${repoSession.gatewayBaseUrl}/ds/lody/${encodeURIComponent(stream)}`,
              auth: async () => (await getGrant()).token,
              ...streamsWebSocketFor(
                getGrant,
                repoSession.gatewayBaseUrl,
                stream,
              ),
              retry: { maxAttempts: 1 },
              timeout: {
                connectTimeoutMs: 15000,
                uploadTimeoutMs: 15000,
                pollTimeoutMs: 35000,
              },
            });
            channel.emit('diagnostic', { stage: 'repo_join', stream: mode });
            const joinSeq = mode === 'meta' ? ++metaNextReadSeq : 0;
            const joinPromise =
              mode === 'meta'
                ? repoSession.joinMeta()
                : repoSession.joinFlock(stream);
            const joined = await raceSignal(joinPromise, signal, (late) =>
              late.subscription.unsubscribe(),
            );
            const { flock } = joined;
            subscription = joined.subscription;
            if (signal.aborted) {
              subscription.unsubscribe();
              return;
            }
            let syncedOnce = false;
            let wasDown = false;
            let pendingApply = false;
            let rejectTerminalLoss: ((error: Error) => void) | undefined;
            let terminalLossError: Error | undefined;
            const terminalLoss = new Promise<never>((_resolve, reject) => {
              rejectTerminalLoss = reject;
            });
            // Avoid unhandled rejections if a terminal status arrives before we await terminalLoss.
            terminalLoss.catch(() => {});
            const applyCurrent = (incremental = false) => {
              if (signal.aborted) return;
              if (workspaceStream) {
                if (stream !== `${state.workspace}:wf:workspace`) return;
                publishWorkspaceFlock(flock, client);
              } else {
                publishCatalogFlock(flock, client, incremental);
              }
            };
            const scheduleApply = () => {
              if (pendingApply || signal.aborted) return;
              pendingApply = true;
              applyTimer = setTimeout(() => {
                applyTimer = undefined;
                pendingApply = false;
                if (!signal.aborted && syncedOnce) applyCurrent(true);
              }, 100);
            };
            unsubStatus = subscription.onStatusChange((status) => {
              if (signal.aborted) return;
              if (status === 'joined') {
                clearErrorGrace();
                repoSession.clearRoomFailure?.(roomKey);
                if (syncedOnce && wasDown) {
                  wasDown = false;
                  failures = 0;
                  channel.emit('diagnostic', {
                    stage: 'repo_room_recovered',
                    stream: mode,
                  });
                  applyCurrent();
                  if (mode === 'meta') resumeSessions();
                }
              } else if (
                status === 'reconnecting' ||
                status === 'disconnected'
              ) {
                clearErrorGrace();
                wasDown = true;
                if (workspaceStream && state.workspaceReplica) {
                  state.workspaceReplica.synced = false;
                }
                if (status === 'reconnecting') {
                  repoSession.wakeRoomAfterResume?.(roomKey);
                  startCatchUp();
                } else {
                  markUnhealthy();
                  endCatchUp();
                }
                channel.emit('creationOptionsChanged', {});
                if (status === 'disconnected') {
                  const failure = repoSession.getRoomFailure?.(roomKey);
                  channel.emit('diagnostic', {
                    stage: 'repo_room_disconnected',
                    stream: mode,
                    ...(failure ? { code: failure.code } : {}),
                  });
                  const err =
                    failure?.kind === 'storage'
                      ? new WorkspaceRepoStorageError(
                          'repo_room_disconnected',
                          failure.error,
                          failure.code,
                        )
                      : new Error('repo_room_disconnected');
                  terminalLossError ??= err;
                  rejectTerminalLoss?.(err);
                }
              } else if (status === 'error') {
                if (wasDown) endCatchUp();
                // StreamsCrdt emits non-terminal 'error' during transient cursor
                // persistence degradation while reads keep running and self-heal
                // back to 'joined'. Allow a short grace window before tearing down
                // the live room, and distinguish local persistence failures from
                // network/auth failures so local storage issues degrade cleanly
                // without flashing "offline / reconnecting".
                const initialFailure = repoSession.getRoomFailure?.(roomKey);
                channel.emit('diagnostic', {
                  stage:
                    initialFailure?.kind === 'storage'
                      ? 'repo_room_persistence_error'
                      : 'repo_room_error',
                  stream: mode,
                  ...(initialFailure ? { code: initialFailure.code } : {}),
                });
                if (errorGraceTimer === undefined) {
                  errorGraceTimer = setTimeout(() => {
                    errorGraceTimer = undefined;
                    if (signal.aborted) return;
                    const failure = repoSession.getRoomFailure?.(roomKey);
                    if (failure?.kind === 'storage') {
                      const storageErr = new WorkspaceRepoStorageError(
                        'repo_room_persistence_error',
                        failure.error,
                        failure.code,
                      );
                      terminalLossError ??= storageErr;
                      rejectTerminalLoss?.(storageErr);
                      return;
                    }
                    wasDown = true;
                    if (workspaceStream && state.workspaceReplica) {
                      state.workspaceReplica.synced = false;
                    }
                    markUnhealthy();
                    endCatchUp();
                    channel.emit('creationOptionsChanged', {});
                    reportError('network_or_auth');
                    grant = undefined;
                    const err =
                      failure?.error instanceof Error
                        ? failure.error
                        : new Error('repo_room_error');
                    terminalLossError ??= err;
                    rejectTerminalLoss?.(err);
                  }, REPO_ERROR_GRACE_MS);
                }
              }
            });
            const waited = await Promise.race([
              subscription.waitFor({
                phase: 'caught-up',
                signal,
              }),
              terminalLoss,
            ]);
            releaseBootstrap();
            releaseBootstrap = () => {};
            if (signal.aborted || waited.status === 'aborted') return;
            if (waited.status !== 'complete') {
              const failure = repoSession.getRoomFailure?.(roomKey);
              if (failure?.kind === 'storage') {
                throw new WorkspaceRepoStorageError(
                  `repo_sync_${waited.status}`,
                  failure.error,
                  failure.code,
                );
              }
              throw waited.error ?? new Error(`repo_sync_${waited.status}`);
            }
            channel.emit('diagnostic', { stage: 'repo_synced', stream: mode });
            if (mode === 'meta' && joinSeq > 0) {
              metaConfirmedReadSeq = Math.max(metaConfirmedReadSeq, joinSeq);
            }
            syncedOnce = true;
            applyCurrent();
            if (
              subscription.status === 'joined' &&
              errorGraceTimer === undefined &&
              !terminalLossError
            ) {
              failures = 0;
            }
            if (terminalLossError) throw terminalLossError;
            unsubFlock = flock.subscribe((batch) => {
              if (signal.aborted) return;
              if (mode === 'meta') recordMetaBatch(flock, batch);
              if (syncedOnce) scheduleApply();
            });
            const aborted = new Promise<void>((resolve) => {
              if (signal.aborted) resolve();
              else
                signal.addEventListener('abort', () => resolve(), {
                  once: true,
                });
            });
            await Promise.race([aborted, terminalLoss]);
            return;
          } catch (error) {
            cleanupRoom();
            if (signal.aborted) return;
            if (isWorkspaceRepoStorageError(error)) {
              enterWorkspaceRepoCooldown();
              degradedToHttp = true;
              channel.emit('diagnostic', {
                stage: 'repo_storage_fallback',
                stream: mode,
                code: workspaceRepoErrorCode(error),
              });
              break;
            }
            if (isStreamNotFoundError(error) && workspaceStream) {
              const authorization = await getGrant().catch(() => undefined);
              if (signal.aborted) return;
              const stream = `${state.workspace}:wf:workspace`;
              handleMissingWorkspace(() => {
                if (!authorization) return undefined;
                return new StreamsClient({
                  url: `${authorization.gatewayBaseUrl.replace(/\/$/, '')}/ds/lody/${encodeURIComponent(stream)}`,
                  auth: async () => (await getGrant()).token,
                  ...streamsWebSocketFor(
                    getGrant,
                    authorization.gatewayBaseUrl,
                    stream,
                  ),
                  retry: { maxAttempts: 1 },
                  timeout: {
                    connectTimeoutMs: 15000,
                    uploadTimeoutMs: 15000,
                    pollTimeoutMs: 35000,
                  },
                });
              });
              try {
                await delay(30000, signal);
              } catch {
                return;
              }
              continue;
            }
            if (isStreamNotFoundError(error) && mode !== 'meta') {
              handleMissingMachine();
              try {
                await delay(30000, signal);
              } catch {
                return;
              }
              continue;
            }
            markUnhealthy();
            endCatchUp();
            channel.emit('creationOptionsChanged', {});
            reportError('network_or_auth');
            const retryDelay = Math.max(
              Math.min(30000, 2000 * 2 ** Math.min(failures++, 4)),
              retryAfterOf(error),
            );
            try {
              await delay(retryDelay, signal);
            } catch {
              return;
            }
          } finally {
            cleanupRoom();
          }
        }
        if (!degradedToHttp) return;
      }

      while (!signal.aborted) {
        let caughtUp = false;
        let releaseBootstrap = () => {};
        let tail: ReturnType<typeof createTailReader> | undefined;
        try {
          const authorization = await getGrant();
          if (signal.aborted) return;
          const stream = streamNameFor();
          const client = new StreamsClient({
            url: `${authorization.gatewayBaseUrl.replace(/\/$/, '')}/ds/lody/${encodeURIComponent(stream)}`,
            auth: async () => (await getGrant()).token,
            ...streamsWebSocketFor(
              getGrant,
              authorization.gatewayBaseUrl,
              stream,
            ),
            retry: { maxAttempts: 1 },
            // Keep writes within the native command budget; SDK 0.12+ defaults uploads to 60s.
            timeout: {
              connectTimeoutMs: 15000,
              uploadTimeoutMs: 15000,
              pollTimeoutMs: 35000,
            },
          });
          // Without the build switch (or on lody-hub:) every read stays HTTP long-poll.
          const webSocket = streamsWebSocket(
            getGrant,
            authorization.gatewayBaseUrl,
            state.workspace,
          );
          const reader = (tail = webSocket
            ? createTailReader(client, webSocket)
            : undefined);
          if (mode !== 'meta' && !workspaceStream)
            releaseBootstrap = await acquireCatalogBootstrap(
              signal,
              () =>
                state.presence.state === 'live' &&
                state.presence.onlineMachineIds.includes(mode),
            );
          const checkpoint = catalogImportCheckpoint(signal, () => {
            if (caughtUp) startCatchUp();
          });
          channel.emit('diagnostic', { stage: 'bootstrap', stream: mode });
          const reusedBootstrap = preparedBootstrap;
          preparedBootstrap = undefined;
          let bootstrapSeq = 0;
          if (reusedBootstrap) bootstrapSeq = reusedBootstrap.seq;
          else if (mode === 'meta') bootstrapSeq = ++metaNextReadSeq;
          const initial = reusedBootstrap
            ? { ok: true as const, result: reusedBootstrap.data }
            : await client.bootstrap({ signal });
          channel.emit('diagnostic', {
            stage: initial.ok ? 'bootstrap_ok' : initial.result.code,
            stream: mode,
          });
          if (!initial.ok) {
            if (initial.result.code === 'not_found' && workspaceStream) {
              // No settings stream yet: sections are known to be empty, and the
              // first section write creates the stream (`missing`). A replica
              // that has just created it keeps its rows until a read returns them.
              handleMissingWorkspace(() => client);
              await delay(30000, signal);
              continue;
            }
            if (initial.result.code === 'not_found' && mode !== 'meta') {
              handleMissingMachine();
              releaseBootstrap();
              await delay(30000, signal);
              continue;
            }
            throw streamErrorFrom(initial.result);
          }
          const flock = new Flock(`lody-ios-${crypto.randomUUID()}`);
          const data = initial.result;
          const snapshotBytes = data.snapshot?.body.length ?? 0;
          let size = 0;
          if (data.snapshotOffset !== '-1' && data.snapshot) {
            const bytes = data.snapshot.body;
            size += bytes.length;
            if (size > CATALOG_LIMIT) throw new Error('catalog_limit');
            await checkpoint(true);
            flock.importFile(
              bytes[0] === 0x28 &&
                bytes[1] === 0xb5 &&
                bytes[2] === 0x2f &&
                bytes[3] === 0xfd
                ? decompress(bytes)
                : bytes,
            );
          }
          await checkpoint();
          for (const part of data.updates) {
            size += part.body.length;
            if (size > CATALOG_LIMIT) throw new Error('catalog_limit');
            await importCatalogUpdates(flock, part.body, checkpoint);
          }
          let offset = data.nextOffset,
            cursor = data.cursor,
            upToDate = data.upToDate;
          let pages = 0;
          let checkedWindow = false;
          let stalledSince = 0;
          while (!signal.aborted) {
            if (upToDate && workspaceStream) {
              // A scope change mid-loop must not publish another workspace's sections.
              if (stream !== `${state.workspace}:wf:workspace`)
                throw new Error('workspace_changed');
              caughtUp = true;
              await checkpoint();
              publishWorkspaceFlock(flock, client);
              checkedWindow = false;
              failures = 0;
              pages = 0;
              size = 0;
            } else if (upToDate) {
              await checkpoint();
              caughtUp = true;
              publishCatalogFlock(flock, client, false);
              if (mode === 'meta' && state.metaReplica?.flock === flock) {
                metaHttpCursor = {
                  replica: state.metaReplica,
                  offset,
                  cursor,
                };
                if (bootstrapSeq > 0) {
                  metaConfirmedReadSeq = Math.max(
                    metaConfirmedReadSeq,
                    bootstrapSeq,
                  );
                }
              }
              releaseBootstrap();
              checkedWindow = false;
              failures = 0;
              pages = 0;
              // Bootstrap includes its snapshot. Each later live/catch-up window
              // gets a fresh budget, retained across transient read retries.
              size = 0;
            }
            // A failed read has not imported bytes or advanced the cursor. Keep
            // that verified replica through transport loss and host suspension.
            // Protocol/cursor failures still leave this loop for a fresh bootstrap.
            let issuedAt = Date.now();
            let readSeq = 0;
            let livePoll = upToDate;
            const response = await retrySessionRead(
              signal,
              async () => {
                issuedAt = Date.now();
                if (mode === 'meta') readSeq = ++metaNextReadSeq;
                const read = { offset, cursor, signal };
                let result;
                try {
                  result =
                    livePoll && reader
                      ? await reader.read(read)
                      : await client.readOnce({
                          ...read,
                          ...(livePoll ? { live: 'long-poll' as const } : {}),
                        });
                } catch (cause) {
                  signal.throwIfAborted();
                  throw new Error('network_error', { cause });
                }
                if (!result.ok) {
                  const error = result.result;
                  const aborted =
                    error.code === 'unknown' &&
                    (error.cause instanceof Error ||
                      error.cause instanceof DOMException) &&
                    error.cause.name === 'AbortError';
                  const suspended =
                    aborted && error.cause.message === 'runtime_suspended';
                  if (
                    [
                      'network_error',
                      'timeout',
                      'unauthorized',
                      'forbidden',
                      'rate_limited',
                    ].includes(error.code) ||
                    aborted ||
                    (error.code === 'unknown' && (error.status ?? 0) >= 500)
                  )
                    throw streamErrorFrom(
                      error,
                      suspended ? 'runtime_suspended' : error.code,
                    );
                }
                return result;
              },
              (error) => {
                livePoll = false;
                const transient =
                  error instanceof Error &&
                  ['network_error', 'timeout', 'runtime_suspended'].includes(
                    error.message,
                  );
                if (transient) {
                  stalledSince ||= Date.now();
                  if (Date.now() - stalledSince < STALL_GRACE_MS) return;
                }
                markUnhealthy();
                endCatchUp();
                channel.emit('creationOptionsChanged', {});
                reportError('network_or_auth');
                if (!(
                  error instanceof Error &&
                  (error.message === 'runtime_suspended' ||
                    error.message === 'rate_limited')
                ))
                  grant = undefined;
              },
            );
            if (!response.ok) throw streamErrorFrom(response.result);
            stalledSince = 0;
            const next = response.result;
            if (signal.aborted) return;
            if (
              caughtUp &&
              !checkedWindow &&
              (!next.upToDate || (next.payload?.body.length ?? 0) >= 256 * 1024)
            ) {
              checkedWindow = true;
              const refreshSeq = mode === 'meta' ? ++metaNextReadSeq : 0;
              const refreshed = await readCatalogRefresh(
                client,
                offset,
                snapshotBytes,
                CATALOG_LIMIT,
                signal,
              );
              if (refreshed) {
                preparedBootstrap = { data: refreshed, seq: refreshSeq };
                throw new Error('catalog_rebootstrap');
              }
            }
            if (!next.upToDate) startCatchUp();
            if (next.payload) {
              size += next.payload.body.length;
              if (size > CATALOG_LIMIT) {
                if (caughtUp) reportError('catalog_limit');
                throw new Error('catalog_limit');
              }
              checkpoint.reset?.();
              await importCatalogUpdates(flock, next.payload.body, checkpoint);
            }
            if (next.nextOffset === offset && !next.upToDate)
              throw new Error('stalled_cursor');
            if (++pages > 100 && !next.upToDate)
              throw new Error('catalog_limit');
            offset = next.nextOffset;
            cursor = next.cursor;
            upToDate = next.upToDate;
            if (mode === 'meta' && state.metaReplica?.flock === flock) {
              metaHttpCursor = { replica: state.metaReplica, offset, cursor };
              if (upToDate && readSeq > 0) {
                metaConfirmedReadSeq = Math.max(metaConfirmedReadSeq, readSeq);
              }
            }
            if (next.closed) throw new Error('stream_closed');
            // Plain catchup transitions into live long-poll immediately; only
            // pause when a live long-poll returns empty right away (hot-loop guard).
            if (
              livePoll &&
              !next.payload?.body.length &&
              upToDate &&
              Date.now() - issuedAt < 1000
            ) {
              await pauseEmptyPoll(1000, signal);
            }
          }
        } catch (error) {
          releaseBootstrap();
          if (signal.aborted) return;
          const reason = error instanceof Error ? error.message : 'sync_failed';
          if (mode === 'meta') {
            state.metaReplica = undefined;
            metaHttpCursor = undefined;
          } else if (workspaceStream && reason !== 'rate_limited')
            state.workspaceReplica = undefined;
          else if (!workspaceStream) machineReplicas.delete(mode);
          markUnhealthy();
          endCatchUp();
          channel.emit('creationOptionsChanged', {});
          if (
            reason === 'catalog_rebootstrap' ||
            (reason === 'catalog_limit' && caughtUp)
          ) {
            // An old replica can have an arbitrarily long backlog. Discard it
            // and try the server's compacted snapshot before declaring a limit.
            channel.emit('diagnostic', {
              stage: 'catalog_rebootstrap',
              stream: mode,
            });
            continue;
          }
          reportError(
            (
              ['catalog_limit', 'stream_closed', 'stalled_cursor'] as const
            ).find((known) => known === reason) ?? 'network_or_auth',
          );
          if (reason !== 'rate_limited' && reason !== 'catalog_limit')
            grant = undefined;
          try {
            const retryDelay = Math.max(
              Math.min(30000, 2000 * 2 ** Math.min(failures++, 4)),
              retryAfterOf(error),
            );
            await delay(retryDelay, signal);
          } catch {
            return;
          }
        } finally {
          tail?.close();
          releaseBootstrap();
          endCatchUp();
        }
      }
    } finally {
      if (watchers.get(mode) === controller) watchers.delete(mode);
    }
  })();
}
const ctx: RuntimeContext = {
  channel,
  state,
  getGrant,
  broker,
  publish,
  projectMeta(flock) {
    projectMeta(flock);
  },
  projectMetaRooms(flock, rooms) {
    projectMetaRooms(flock, rooms);
  },
  patchMetaSession(flock, sessionId, patch) {
    return patchMetaSession(flock, sessionId, patch);
  },
  publishSubscriptions,
  emitSession,
  markDispatch,
  statusSources,
  discardReplica,
  observeMeta,
  resetWorkspaceRepo,
  reconnectWorkspaceRepo,
  refreshWorkspace() {
    watchers.get(WORKSPACE_STREAM)?.abort();
    watchers.delete(WORKSPACE_STREAM);
    watch(WORKSPACE_STREAM);
  },
  syncClock: () => serverClock.sync(undefined, 60_000),
  setForeground(active) {
    foreground = active;
    if (!active) {
      scheduleStatusRefresh(null);
      clearGitStateRetryTimer();
    } else {
      scheduleGitStateRetry();
    }
  },
  watch,
  nextMetaReadSeq: () => ++metaNextReadSeq,
  metaConfirmedReadSeq: () => metaConfirmedReadSeq,
  syncMetaForConfirmation,
  startPresence,
  stopPresence: () => {
    stopPresence?.();
    stopPresence = undefined;
    state.getLiveSessionPresence = undefined;
  },
};
registerLifecycle(ctx);
registerLan(ctx);
registerSettings(ctx);
const getMentions = registerMentions(ctx);
registerProjects(ctx);
registerSchedules(ctx);
registerProposals(ctx);
registerSharing(ctx);
registerStatusView(ctx);
const today = registerToday(ctx);
ctx.closeTodayPages = () => today.closeAll();
registerContent(ctx);
registerSessions(ctx, getMentions);
registerPa(ctx);
registerDebug(ctx);
Object.assign(globalThis, {
  dataRuntime: {
    receive(envelope: string) {
      channel.receive(envelope);
    },
  },
});
send({ type: 'ready' });
