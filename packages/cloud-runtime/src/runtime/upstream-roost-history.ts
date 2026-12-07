import {
  createRoostHistoryReplica,
  readSessionHistoryMetadata,
  type RoostDirectoryPage,
  type RoostHistoryReplica,
  type RoostHistorySyncState,
  type RoostStreamsTransportAccess,
  type RoostTurn,
  type RoostUserTurnLookupResult,
} from './upstream-roost.js';
import {
  isStreamsWebSocketEnabled,
  streamsWebSocketEnabled,
  workspaceSocketPoolKey,
} from './live-read.ts';

declare const LODY_MOBILE_STORAGE_SUFFIX: string;

const ROOST_DEVICE_SEED_KEY_PREFIX = 'lody:roost-device-identity-v1:';
const HEX_64 = /^[0-9a-f]{64}$/;
const DEFAULT_PAGE_SIZE = 40;
const MAX_RESTORE_ANCHOR_PAGES = 25;
const STREAM_COALESCE_MS = 120;
const MAX_TRACKED_CHANGED_IDS = DEFAULT_PAGE_SIZE;
const MAX_TRACKED_METADATA_IDS = 64;

export type RoostWindow = {
  cursor: string | null;
  hasMore: boolean;
  turns: readonly RoostTurn[];
};

export type MobileRoostGrant = (() => Promise<RoostStreamsTransportAccess>) & {
  invalidate?: (failedToken?: string) => void;
};

export function roostStorageAccount(accountId: string): string {
  const suffix =
    typeof LODY_MOBILE_STORAGE_SUFFIX === 'undefined'
      ? ''
      : LODY_MOBILE_STORAGE_SUFFIX;
  return suffix ? JSON.stringify([suffix, accountId]) : accountId;
}

const hex = (bytes: Uint8Array): string =>
  Array.from(bytes, (value) => value.toString(16).padStart(2, '0')).join('');

const unhex = (value: string): Uint8Array =>
  Uint8Array.from(value.match(/../g) ?? [], (byte) =>
    Number.parseInt(byte, 16),
  );

const cachedSeeds = new Map<string, Uint8Array>();

export function mobileRoostDeviceSeed(
  accountId: string | null | undefined,
): Uint8Array {
  const scoped = roostStorageAccount(accountId?.trim() || 'local');
  const cached = cachedSeeds.get(scoped);
  if (cached) return cached;
  const key = `${ROOST_DEVICE_SEED_KEY_PREFIX}${scoped}`;
  try {
    const stored = globalThis.localStorage?.getItem(key);
    if (stored && HEX_64.test(stored)) {
      const seed = unhex(stored);
      cachedSeeds.set(scoped, seed);
      return seed;
    }
  } catch {}
  const seed = globalThis.crypto.getRandomValues(new Uint8Array(32));
  try {
    globalThis.localStorage?.setItem(key, hex(seed));
  } catch {}
  cachedSeeds.set(scoped, seed);
  return seed;
}

export function resetMobileRoostDeviceSeedsForTests(): void {
  cachedSeeds.clear();
}

export type MobileRoostReplicaOptions = {
  accountId?: string | null;
  workspaceId: string;
  sessionId: string;
  getGrant: MobileRoostGrant;
  signal: AbortSignal;
  isCurrent?: () => boolean;
  webSocketEnabled?: boolean;
  fetch?: typeof fetch;
  dbName?: string;
  deviceSeed?: Uint8Array;
  onSyncCheckpoint?: (checkpoint: string) => void;
  onHistorySync?: (state: RoostHistorySyncState) => void;
};

type ReplicaHolder = {
  checkAllowed: () => boolean;
  getGrant: MobileRoostGrant;
  onSyncCheckpoint?: (checkpoint: string) => void;
};

type SharedReplicaEntry = {
  replica: RoostHistoryReplica;
  holders: Set<ReplicaHolder>;
  suspended: boolean;
  resumeWaiters: Set<() => void>;
};

const sharedReplicas = new Map<string, SharedReplicaEntry>();
const replicaEntries = new WeakMap<RoostHistoryReplica, SharedReplicaEntry>();

function wakeSharedReplicaEntry(entry: SharedReplicaEntry): void {
  entry.suspended = false;
  for (const resolve of [...entry.resumeWaiters]) {
    entry.resumeWaiters.delete(resolve);
    resolve();
  }
}

function attachSharedHolder(
  key: string,
  entry: SharedReplicaEntry,
  holder: ReplicaHolder,
): { replica: RoostHistoryReplica; release: () => void } {
  entry.holders.add(holder);
  let released = false;
  return {
    replica: entry.replica,
    release: () => {
      if (released) return;
      released = true;
      entry.holders.delete(holder);
      if (entry.holders.size === 0) {
        if (sharedReplicas.get(key) === entry) {
          sharedReplicas.delete(key);
        }
        entry.replica.dispose();
      }
    },
  };
}

function buildTransportResolver(
  getActiveGrant: () => MobileRoostGrant | undefined,
  isAllowed: () => boolean,
) {
  return async (opts?: {
    readonly forceRefresh?: boolean;
    readonly previousToken?: string;
    readonly signal?: AbortSignal;
  }): Promise<RoostStreamsTransportAccess> => {
    opts?.signal?.throwIfAborted();
    if (!isAllowed()) throw new Error('workspace_changed');
    const getGrant = getActiveGrant();
    if (!getGrant) throw new Error('workspace_changed');
    if (opts?.forceRefresh || opts?.previousToken) {
      getGrant.invalidate?.(opts.previousToken);
    }
    const grant = await getGrant();
    opts?.signal?.throwIfAborted();
    if (!isAllowed()) throw new Error('workspace_changed');
    return {
      token: grant.token,
      gatewayBaseUrl: grant.gatewayBaseUrl,
      ...(grant.shardHostSuffix
        ? { shardHostSuffix: grant.shardHostSuffix }
        : {}),
    };
  };
}

function raceAbort<T>(promise: Promise<T>, signal: AbortSignal): Promise<T> {
  if (signal.aborted) {
    promise.catch(() => {});
    return Promise.reject(signal.reason ?? new Error('aborted'));
  }
  return new Promise<T>((resolve, reject) => {
    const onAbort = () => {
      promise.catch(() => {});
      reject(signal.reason ?? new Error('aborted'));
    };
    signal.addEventListener('abort', onAbort, { once: true });
    promise.then(
      (value) => {
        signal.removeEventListener('abort', onAbort);
        resolve(value);
      },
      (error) => {
        signal.removeEventListener('abort', onAbort);
        reject(error);
      },
    );
  });
}

export function acquireMobileRoostReplica(options: MobileRoostReplicaOptions): {
  replica: RoostHistoryReplica;
  release: () => void;
} {
  const scopedAccount = options.accountId
    ? roostStorageAccount(options.accountId)
    : options.accountId;
  const checkAllowed = () =>
    !options.signal.aborted && (options.isCurrent?.() ?? true);
  const holder: ReplicaHolder = {
    checkAllowed,
    getGrant: options.getGrant,
    onSyncCheckpoint: options.onSyncCheckpoint,
  };
  const shareable = !options.dbName && !options.fetch && !options.deviceSeed;
  const key = `${scopedAccount ?? 'local'}:${options.workspaceId}:${options.sessionId}`;

  if (shareable) {
    const existing = sharedReplicas.get(key);
    if (existing) {
      if (existing.replica.syncStatus().phase === 'refused') {
        sharedReplicas.delete(key);
      } else {
        if (existing.suspended) wakeSharedReplicaEntry(existing);
        return attachSharedHolder(key, existing, holder);
      }
    }
  }

  const holders = new Set<ReplicaHolder>([holder]);
  const isAnyAllowed = () => [...holders].some((h) => h.checkAllowed());
  const getActiveGrant = () => {
    const list = [...holders];
    for (let i = list.length - 1; i >= 0; i -= 1) {
      if (list[i].checkAllowed()) return list[i].getGrant;
    }
    return undefined;
  };
  const wsEnabled = isStreamsWebSocketEnabled(
    undefined,
    options.webSocketEnabled ?? streamsWebSocketEnabled,
  );
  const replica = createRoostHistoryReplica({
    accountId: scopedAccount,
    workspaceId: options.workspaceId,
    sessionId: options.sessionId,
    resolveStreamsTransport: buildTransportResolver(
      getActiveGrant,
      isAnyAllowed,
    ),
    isSyncAllowed: isAnyAllowed,
    webSocketEnabled: wsEnabled,
    wsAuthPoolKey: wsEnabled
      ? workspaceSocketPoolKey(
          options.workspaceId,
          options.accountId ?? undefined,
        )
      : undefined,
    ...(options.fetch ? { fetch: options.fetch } : {}),
    ...(options.dbName ? { dbName: options.dbName } : {}),
    deviceSeed: options.deviceSeed ?? mobileRoostDeviceSeed(options.accountId),
    disableWebLocks: true,
    onSyncState: ({ checkpoint }) => {
      for (const activeHolder of holders) {
        if (!activeHolder.onSyncCheckpoint) continue;
        try {
          activeHolder.onSyncCheckpoint(checkpoint);
        } catch {}
      }
    },
  });

  if (!shareable) {
    let released = false;
    return {
      replica,
      release: () => {
        if (released) return;
        released = true;
        replica.dispose();
      },
    };
  }

  const entry: SharedReplicaEntry = {
    replica,
    holders,
    suspended: false,
    resumeWaiters: new Set(),
  };
  sharedReplicas.set(key, entry);
  replicaEntries.set(replica, entry);
  return attachSharedHolder(key, entry, holder);
}

/** Capture a complete Roost session history snapshot via the shared mobile replica. */
export async function readMobileRoostSnapshot(
  options: MobileRoostReplicaOptions,
): Promise<RoostTurn[]> {
  const { replica, release } = acquireMobileRoostReplica(options);
  try {
    options.signal.throwIfAborted();
    return await raceAbort(replica.readPublishedSnapshot(), options.signal);
  } finally {
    release();
  }
}

export async function suspendAllMobileRoostReplicas(): Promise<void> {
  await Promise.allSettled(
    [...sharedReplicas.values()].map((entry) => {
      entry.suspended = true;
      return entry.replica.suspendSync();
    }),
  );
}

type RoostBatchTurnReader = {
  readTurns?: (
    ids: readonly string[],
  ) => Promise<readonly { readonly state: string; readonly turn?: unknown }[]>;
};

type ChangeTracker = {
  needsStructure: boolean;
  ids: Set<string>;
};

function recordTrackedChange(
  tracker: ChangeTracker,
  change: unknown,
  maxIds: number,
): void {
  if (tracker.needsStructure) return;
  if (!change || typeof change !== 'object') {
    tracker.needsStructure = true;
    tracker.ids.clear();
    return;
  }
  const value = change as { kind?: unknown; ids?: unknown };
  if (
    value.kind !== 'changed' ||
    !Array.isArray(value.ids) ||
    value.ids.length === 0
  ) {
    tracker.needsStructure = true;
    tracker.ids.clear();
    return;
  }
  for (const id of value.ids) {
    if (typeof id !== 'string' || !id) {
      tracker.needsStructure = true;
      tracker.ids.clear();
      return;
    }
    tracker.ids.add(id);
    if (tracker.ids.size > maxIds) {
      tracker.needsStructure = true;
      tracker.ids.clear();
      return;
    }
  }
}

function restoreTrackedChanges(
  tracker: ChangeTracker,
  prevNeedsStructure: boolean,
  prevIds: readonly string[],
  maxIds: number,
): void {
  if (prevNeedsStructure) {
    tracker.needsStructure = true;
    tracker.ids.clear();
    return;
  }
  if (tracker.needsStructure) return;
  for (const id of prevIds) {
    tracker.ids.add(id);
    if (tracker.ids.size > maxIds) {
      tracker.needsStructure = true;
      tracker.ids.clear();
      return;
    }
  }
}

/** Observe a Roost 0.4.0 bidirectional Streams replica in the mobile transcript window format. */
export function createUpstreamRoostHistory(options: MobileRoostReplicaOptions) {
  const { replica, release } = acquireMobileRoostReplica(options);
  const sharedEntry = replicaEntries.get(replica);
  let generation = 0;
  let consumed = 0;
  const windowChanges: ChangeTracker = {
    needsStructure: false,
    ids: new Set(),
  };
  const metadataChanges: ChangeTracker = {
    needsStructure: false,
    ids: new Set(),
  };
  let lastChangeDeliveredAt = 0;
  let notify: (() => void) | undefined;
  let cancelWait: (() => void) | undefined;
  const resumeWaiterRefs = new Set<() => void>();
  let disposed = false;

  const emitSync = () => {
    if (disposed || options.signal.aborted) return;
    const sync = replica.syncStatus();
    options.onHistorySync?.({
      source: 'streams',
      phase: sync.phase,
      ...(sync.httpStatus !== undefined ? { httpStatus: sync.httpStatus } : {}),
      ...(sync.writeBlocked ? { writeBlocked: true } : {}),
    });
  };
  const unwatchStatus = replica.watchSyncStatus(emitSync);
  emitSync();

  const observation = replica.history.observe((change) => {
    recordTrackedChange(windowChanges, change, MAX_TRACKED_CHANGED_IDS);
    recordTrackedChange(metadataChanges, change, MAX_TRACKED_METADATA_IDS);
    generation += 1;
    notify?.();
  });
  void observation.initial.catch(() => {});
  let initial: Promise<RoostDirectoryPage> | undefined =
    observation.initialPage;

  const waitWhileSuspended = async (): Promise<void> => {
    if (!sharedEntry?.suspended) return;
    options.signal.throwIfAborted();
    if (disposed) throw new Error('Roost history reader disposed');
    await new Promise<void>((resolve, reject) => {
      const onAbort = () => {
        sharedEntry.resumeWaiters.delete(onResume);
        resumeWaiterRefs.delete(onResume);
        reject(options.signal.reason ?? new Error('aborted'));
      };
      const onResume = () => {
        options.signal.removeEventListener('abort', onAbort);
        sharedEntry.resumeWaiters.delete(onResume);
        resumeWaiterRefs.delete(onResume);
        if (options.signal.aborted) {
          reject(options.signal.reason ?? new Error('aborted'));
          return;
        }
        if (disposed) {
          reject(new Error('Roost history reader disposed'));
          return;
        }
        resolve();
      };
      sharedEntry.resumeWaiters.add(onResume);
      resumeWaiterRefs.add(onResume);
      options.signal.addEventListener('abort', onAbort, { once: true });
    });
    options.signal.throwIfAborted();
  };

  const readTurnsByIds = async (
    turnIds: readonly string[],
  ): Promise<RoostTurn[]> => {
    if (turnIds.length === 0) return [];
    const batchReader = (replica.history as unknown as RoostBatchTurnReader)
      .readTurns;
    const reads = batchReader
      ? await batchReader(turnIds)
      : await Promise.all(turnIds.map((id) => replica.history.readTurn(id)));
    options.signal.throwIfAborted();
    if (reads.length !== turnIds.length) {
      throw new Error('history_turn_unavailable');
    }
    return reads.map((read) => {
      if (
        read.state !== 'ready' ||
        !read.turn ||
        typeof read.turn !== 'object'
      ) {
        throw new Error('history_turn_unavailable');
      }
      return read.turn as RoostTurn;
    });
  };

  const pageWindow = async (page: RoostDirectoryPage): Promise<RoostWindow> => {
    const turnIds = page.rows.map((row) => {
      if (row.state !== 'ready' || !row.turnId) {
        throw new Error('history_turn_unavailable');
      }
      return row.turnId;
    });
    const turns = await readTurnsByIds(turnIds);
    options.signal.throwIfAborted();
    return {
      cursor: page.cursor,
      hasMore: page.hasMoreOlder,
      turns,
    };
  };

  const cleanup = () => {
    if (disposed) return;
    disposed = true;
    unwatchStatus();
    observation.unsubscribe();
    release();
    notify?.();
    cancelWait?.();
    for (const wakeWaiter of [...resumeWaiterRefs]) {
      wakeWaiter();
    }
  };
  if (options.signal.aborted) {
    cleanup();
  } else {
    options.signal.addEventListener('abort', cleanup, { once: true });
  }

  const older = async (window: RoostWindow): Promise<RoostWindow> => {
    if (!window.cursor) return window;
    const page = await pageWindow(
      await replica.history.readOlderDirectoryPage(
        window.cursor,
        DEFAULT_PAGE_SIZE,
      ),
    );
    const existingIds = new Set(window.turns.map((turn) => turn.id));
    const prepended = page.turns.filter((turn) => !existingIds.has(turn.id));
    return {
      cursor: page.cursor,
      hasMore: page.hasMore,
      turns: [...prepended, ...window.turns],
    };
  };

  const readLatestWindow = async (): Promise<RoostWindow> => {
    await waitWhileSuspended();
    const pending = initial;
    initial = undefined;
    let page: RoostDirectoryPage;
    let started: number;
    let prevNeedsStructure: boolean;
    let prevIds: string[];
    if (pending) {
      page = await pending;
      // observation.initialPage includes tail-join's initial import; snapshot
      // generation and pending changes after it resolves so its own structure
      // notification does not trigger an immediate duplicate page read.
      started = generation;
      prevNeedsStructure = windowChanges.needsStructure;
      prevIds = [...windowChanges.ids];
      windowChanges.needsStructure = false;
      windowChanges.ids.clear();
    } else {
      started = generation;
      prevNeedsStructure = windowChanges.needsStructure;
      prevIds = [...windowChanges.ids];
      windowChanges.needsStructure = false;
      windowChanges.ids.clear();
      try {
        page = await replica.history.readLatestDirectoryPage(DEFAULT_PAGE_SIZE);
      } catch (error) {
        restoreTrackedChanges(
          windowChanges,
          prevNeedsStructure,
          prevIds,
          MAX_TRACKED_CHANGED_IDS,
        );
        throw error;
      }
    }
    try {
      const window = await pageWindow(page);
      consumed = started;
      return window;
    } catch (error) {
      restoreTrackedChanges(
        windowChanges,
        prevNeedsStructure,
        prevIds,
        MAX_TRACKED_CHANGED_IDS,
      );
      throw error;
    }
  };

  const waitForNextSignal = (): Promise<void> =>
    new Promise<void>((resolve, reject) => {
      const onAbort = () => {
        if (notify === onNotify) notify = undefined;
        if (cancelWait === onNotify) cancelWait = undefined;
        reject(options.signal.reason ?? new Error('aborted'));
      };
      const onNotify = () => {
        options.signal.removeEventListener('abort', onAbort);
        if (notify === onNotify) notify = undefined;
        if (cancelWait === onNotify) cancelWait = undefined;
        if (options.signal.aborted) {
          reject(options.signal.reason ?? new Error('aborted'));
          return;
        }
        if (disposed) {
          reject(new Error('Roost history reader disposed'));
          return;
        }
        resolve();
      };
      notify = onNotify;
      cancelWait = onNotify;
      options.signal.addEventListener('abort', onAbort, { once: true });
    });

  const waitCoalesceDelay = (delayMs: number): Promise<void> =>
    new Promise<void>((resolve, reject) => {
      const onAbort = () => {
        clearTimeout(timer);
        if (cancelWait === finish) cancelWait = undefined;
        reject(options.signal.reason ?? new Error('aborted'));
      };
      const finish = () => {
        clearTimeout(timer);
        options.signal.removeEventListener('abort', onAbort);
        if (cancelWait === finish) cancelWait = undefined;
        if (options.signal.aborted) {
          reject(options.signal.reason ?? new Error('aborted'));
          return;
        }
        if (disposed) {
          reject(new Error('Roost history reader disposed'));
          return;
        }
        resolve();
      };
      const timer = setTimeout(finish, delayMs);
      cancelWait = finish;
      options.signal.addEventListener('abort', onAbort, { once: true });
    });

  return {
    replica,
    syncStatus: () => replica.syncStatus(),
    wake() {
      if (sharedEntry) wakeSharedReplicaEntry(sharedEntry);
      if (!disposed) replica.refresh();
    },
    reload() {
      lastChangeDeliveredAt = 0;
      windowChanges.needsStructure = true;
      windowChanges.ids.clear();
      metadataChanges.needsStructure = true;
      metadataChanges.ids.clear();
      generation += 1;
      notify?.();
    },
    consumeMetadataRefresh(
      metadata: readonly Record<string, unknown>[] | undefined,
      windowTurns?: readonly RoostTurn[],
    ): 'none' | 'patch' | 'full' {
      const needsStructure = metadataChanges.needsStructure;
      const ids = [...metadataChanges.ids];
      metadataChanges.needsStructure = false;
      metadataChanges.ids.clear();
      if (!metadata) return 'full';
      const windowFirstId = windowTurns?.[0]?.id;
      const canPatchFromWindow =
        windowFirstId !== undefined &&
        metadata.some((row) => row.id === windowFirstId);
      if (needsStructure) {
        return canPatchFromWindow ? 'patch' : 'full';
      }
      if (ids.length === 0) return 'none';
      const roles = new Map(metadata.map((row) => [row.id, row.role]));
      const windowIds = new Set((windowTurns ?? []).map((turn) => turn.id));
      let needsPatch = false;
      for (const id of ids) {
        if (roles.has(id) && roles.get(id) !== 'user') continue;
        if (!windowIds.has(id)) return 'full';
        needsPatch = true;
      }
      if (!needsPatch) return 'none';
      return canPatchFromWindow ? 'patch' : 'full';
    },
    metadataChanged(metadata: readonly Record<string, unknown>[] | undefined) {
      return this.consumeMetadataRefresh(metadata) !== 'none';
    },
    async metadata() {
      await waitWhileSuspended();
      return readSessionHistoryMetadata(replica.history);
    },
    latest: readLatestWindow,
    async refreshWindow(currentWindow?: RoostWindow): Promise<RoostWindow> {
      await waitWhileSuspended();
      if (
        !currentWindow ||
        windowChanges.needsStructure ||
        windowChanges.ids.size === 0
      ) {
        return readLatestWindow();
      }
      const indexById = new Map<string, number>();
      for (let i = 0; i < currentWindow.turns.length; i += 1) {
        indexById.set(currentWindow.turns[i].id, i);
      }
      const changedIds = [...windowChanges.ids];
      if (!changedIds.every((id) => indexById.has(id))) {
        return readLatestWindow();
      }
      const started = generation;
      windowChanges.ids.clear();
      try {
        const batchReader = (replica.history as unknown as RoostBatchTurnReader)
          .readTurns;
        const reads = batchReader
          ? await batchReader(changedIds)
          : await Promise.all(
              changedIds.map((id) => replica.history.readTurn(id)),
            );
        options.signal.throwIfAborted();
        if (reads.length !== changedIds.length) {
          return readLatestWindow();
        }
        const nextTurns = [...currentWindow.turns];
        for (let i = 0; i < changedIds.length; i += 1) {
          const read = reads[i];
          if (
            read.state !== 'ready' ||
            !read.turn ||
            typeof read.turn !== 'object'
          ) {
            // Fall back to a full page read if a turn was superseded or removed.
            return readLatestWindow();
          }
          const turn = read.turn as RoostTurn;
          const idx = indexById.get(changedIds[i]);
          if (idx === undefined || turn.id !== changedIds[i]) {
            return readLatestWindow();
          }
          nextTurns[idx] = turn;
        }
        consumed = started;
        return {
          cursor: currentWindow.cursor,
          hasMore: currentWindow.hasMore,
          turns: nextTurns,
        };
      } catch (error) {
        restoreTrackedChanges(
          windowChanges,
          false,
          changedIds,
          MAX_TRACKED_CHANGED_IDS,
        );
        throw error;
      }
    },
    older,
    async restoreToAnchor(
      window: RoostWindow,
      anchorTurnId: string,
      maxPages = MAX_RESTORE_ANCHOR_PAGES,
    ): Promise<RoostWindow> {
      let current = window;
      let pages = 0;
      while (
        current.cursor &&
        pages < maxPages &&
        !current.turns.some((turn) => turn.id === anchorTurnId)
      ) {
        current = await older(current);
        pages += 1;
      }
      return current;
    },
    async waitForChange(): Promise<void> {
      options.signal.throwIfAborted();
      if (disposed) throw new Error('Roost history reader disposed');
      if (consumed === generation) {
        await waitForNextSignal();
      }
      const remaining =
        lastChangeDeliveredAt > 0
          ? STREAM_COALESCE_MS - (Date.now() - lastChangeDeliveredAt)
          : 0;
      if (remaining > 0) {
        await waitCoalesceDelay(remaining);
      }
      lastChangeDeliveredAt = Date.now();
    },
    readTurn(turnId: string) {
      return replica.history.readTurn(turnId);
    },
    compareTurnOrder(a: string, b: string) {
      return replica.history.compareTurnOrder
        ? replica.history.compareTurnOrder(a, b)
        : Promise.resolve(null);
    },
    readPublishedSnapshot() {
      return replica.readPublishedSnapshot();
    },
    acceptUserTurn(entry: {
      readonly id: string;
      readonly [key: string]: unknown;
    }) {
      return replica.acceptUserTurn(entry);
    },
    lookupUserTurnById(turnId: string): Promise<RoostUserTurnLookupResult> {
      return replica.lookupUserTurnById(turnId);
    },
    respondPermission(
      requestId: string,
      outcome: Record<string, unknown>,
      opts?: { readonly turnId?: string },
    ) {
      return replica.respondPermission(requestId, outcome, opts);
    },
    writeNoticeState(
      turnId: string,
      nextEntry: Record<string, unknown>,
      suffix: string,
    ) {
      return replica.writeNoticeState(turnId, nextEntry, suffix);
    },
    waitForUploadAck(
      timeoutMs?: number,
      signal?: AbortSignal,
      uploadOptions?: { readonly resumeWriteBlocked?: boolean },
    ) {
      return replica.waitForUploadAck(timeoutMs, signal, uploadOptions);
    },
    dispose: cleanup,
  };
}
