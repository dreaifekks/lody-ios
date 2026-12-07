import type { Flock } from '@loro-dev/flock-wasm/base64';
import type { LoroDoc } from 'loro-crdt/base64';
import {
  IndexedDbRemoteCursorStore,
  InMemoryRemoteCursorStore,
  type IncompleteRecoveryStore,
  type IndexedDbRemoteCursorStoreOptions,
  type JsonObject,
  type RemoteCursor,
  type RemoteCursorStore,
  type SnapshotCodec,
  type StreamsAuthProvider,
  type StreamsCrdtShardUrlsOptions,
} from '@loro-dev/streams-crdt';
import { decompress } from 'fzstd';
import {
  LoroRepo,
  type RepoRoomSubscription,
  type StorageAdapter,
  type TransportSyncResult,
} from 'loro-repo';
import { IndexedDBStorageAdaptor } from 'loro-repo/storage/indexeddb';
import {
  StreamsTransportAdapter,
  createRepoStreamsPersistence,
  type StreamsReplicaPersistence,
} from 'loro-repo/transport/streams';
import { z } from 'zod';
import type { Grant } from '../contract/methods.ts';
import {
  isLanHubGateway,
  isStreamsWebSocketEnabled,
  streamsWebSocketEnabled,
  workspaceSocketPoolKey,
} from './live-read.ts';
import {
  NativeSqliteRepoStore,
  type NativeRepoStorageCall,
} from './native-sqlite-repo-store.ts';
import {
  isWorkspaceRepoStorageError,
  workspaceRepoErrorCode,
  WorkspaceRepoStorageError,
  type WorkspaceRepoRoomFailure,
} from './workspace-repo-errors.ts';

export {
  isWorkspaceRepoStorageError,
  workspaceRepoErrorCode,
  WorkspaceRepoStorageError,
  type WorkspaceRepoRoomFailure,
};

declare const LODY_MOBILE_STORAGE_SUFFIX: string;

const LORO_STREAMS_BUCKET_ID = 'lody';
const DEFAULT_REMOTE_CURSOR_STORE_TIMEOUT_MS = 4_000;
const DEFAULT_REMOTE_CURSOR_COOLDOWN_MS = 30_000;
const DEFAULT_REMOTE_CURSOR_MAX_FAILURES = 3;
const WORKSPACE_REPO_OPEN_TIMEOUT_MS = 8_000;
const WORKSPACE_REPO_DESTROY_TIMEOUT_MS = 5_000;
const DEFAULT_META_DEBOUNCE_COMMIT_MS = 30;
const DEFAULT_META_PERSIST_DEBOUNCE_MS = 2_000;
const DEFAULT_DOC_PERSIST_DEBOUNCE_MS = 1_500;
const DEFAULT_CURSOR_PERSIST_COALESCE_MS = 1_500;
const MIN_CATCHUP_BYTES = 1024 * 1024;
const SNAPSHOT_COST_FACTOR = 2n;
const PROBE_TIMEOUT_MS = 1_500;
const LORO_STREAMS_CONTROL_SHARD_IDS = ['a', 'b', 'c'] as const;
const LORO_STREAMS_OTHER_SHARD_IDS = ['a', 'b'] as const;
const LORO_STREAMS_WRITE_SHARD_IDS = ['a', 'b', 'c', 'd'] as const;
const LORO_STREAMS_LARGE_POST_SHARD_MIN_BYTES = 64 * 1024;
const SHARD_HOST_SUFFIX_PATTERN =
  /^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$/i;
const ZSTD_MAGIC = [0x28, 0xb5, 0x2f, 0xfd] as const;

export type GrantSource = (() => Promise<Grant>) & {
  invalidate?: (failedToken?: string) => void;
};

/** Whether the runtime host provides persistent storage (native SQLite or IndexedDB) for LoroRepo. */
export function isWorkspaceRepoAvailable(nativeStorage = false): boolean {
  return nativeStorage || typeof indexedDB !== 'undefined';
}

function storageSuffix(): string {
  return typeof LODY_MOBILE_STORAGE_SUFFIX === 'undefined'
    ? ''
    : LODY_MOBILE_STORAGE_SUFFIX;
}

/** Deterministic per-account, per-workspace, per-backend IndexedDB database names. */
export function workspaceRepoDbNames(
  accountId: string,
  workspaceId: string,
  suffix = storageSuffix(),
) {
  const scope = `${suffix}:${accountId}:${workspaceId}`;
  const repoDbName = `lody-mobile-repo:${scope}`;
  return {
    repoDbName,
    remoteCursorDbName: `lody-mobile-cursors:${scope}`,
    incompleteRecoveryDbName: `${repoDbName}-incomplete-recovery`,
  };
}

/** Validates a runtime-injected shard host suffix delivered in the Streams grant. */
export function normalizeShardHostSuffix(
  value?: string | null,
): string | undefined {
  const trimmed = value?.trim().toLowerCase();
  if (!trimmed) return undefined;
  return SHARD_HOST_SUFFIX_PATTERN.test(trimmed) ? trimmed : undefined;
}

/** Builds per-traffic-class shard origin pools from the runtime-injected suffix. */
export function getLoroStreamsShardUrls(
  baseUrl: string,
  shardHostSuffix?: string | null,
): StreamsCrdtShardUrlsOptions | undefined {
  try {
    new URL(baseUrl);
  } catch {
    return undefined;
  }
  const suffix = normalizeShardHostSuffix(shardHostSuffix);
  if (!suffix) return undefined;
  const origin = (traffic: string, id: string) =>
    `https://${traffic}-${id}.${suffix}`;
  return {
    bootstrap: LORO_STREAMS_CONTROL_SHARD_IDS.map((id) =>
      origin('control', id),
    ),
    catchup: LORO_STREAMS_CONTROL_SHARD_IDS.map((id) => origin('control', id)),
    largePost: LORO_STREAMS_WRITE_SHARD_IDS.map((id) => origin('write', id)),
    other: LORO_STREAMS_OTHER_SHARD_IDS.map((id) => origin('api', id)),
    largePostMinBytes: LORO_STREAMS_LARGE_POST_SHARD_MIN_BYTES,
  };
}

/** Pure-JS Zstd decompression codec for inline WKWebView DataRuntime HTML (no external wasm/worker). */
export const mobileSnapshotCodec: SnapshotCodec = {
  compress: async (snapshot) => snapshot,
  decompress: async (snapshot) => {
    if (
      snapshot.byteLength >= 4 &&
      snapshot[0] === ZSTD_MAGIC[0] &&
      snapshot[1] === ZSTD_MAGIC[1] &&
      snapshot[2] === ZSTD_MAGIC[2] &&
      snapshot[3] === ZSTD_MAGIC[3]
    ) {
      return decompress(snapshot);
    }
    return snapshot;
  },
};

export function createWorkspaceRepoStorage(
  dbName: string,
): IndexedDBStorageAdaptor {
  return new IndexedDBStorageAdaptor({ dbName });
}

class RemoteCursorStoreTimeoutError extends Error {
  constructor(operation: string, dbName: string, timeoutMs: number) {
    super(
      `Timed out while accessing Loro Streams remote cursor cache (${operation}, ${dbName}, ${timeoutMs}ms)`,
    );
    this.name = 'RemoteCursorStoreTimeoutError';
  }
}

async function withTimeout<T>(
  promise: Promise<T>,
  timeoutMs: number,
  createTimeoutError: () => Error,
): Promise<T> {
  if (timeoutMs <= 0) return await promise;
  let timer: ReturnType<typeof setTimeout> | undefined;
  try {
    return await Promise.race([
      promise,
      new Promise<T>((_, reject) => {
        timer = setTimeout(() => reject(createTimeoutError()), timeoutMs);
      }),
    ]);
  } finally {
    if (timer !== undefined) clearTimeout(timer);
  }
}

export type ResilientRemoteCursorStoreOptions<
  TVersion extends JsonObject = JsonObject,
> = {
  dbName: string;
  timeoutMs?: number;
  cooldownMs?: number;
  maxConsecutiveFailures?: number;
  indexedDb?: IDBFactory;
  locks?: Pick<LockManager, 'request'>;
  createPrimaryStore?: (
    options: IndexedDbRemoteCursorStoreOptions,
  ) => RemoteCursorStore<TVersion>;
  createFallbackStore?: () => RemoteCursorStore<TVersion>;
};

/**
 * Resilient IndexedDB-backed RemoteCursorStore modeled on LodyAI/Lody:
 * bounds every IDB call with a timeout, fails open to an in-memory store so
 * a slow/wedged IndexedDB never blocks sync, and uses a bounded cooldown after
 * consecutive failures so cursor persistence recovers once storage clears.
 */
export class ResilientRemoteCursorStore<
  TVersion extends JsonObject = JsonObject,
> implements RemoteCursorStore<TVersion> {
  private readonly primary: RemoteCursorStore<TVersion>;
  private readonly fallback: RemoteCursorStore<TVersion>;
  private readonly dbName: string;
  private readonly timeoutMs: number;
  private readonly cooldownMs: number;
  private readonly maxConsecutiveFailures: number;
  private readonly locks: Pick<LockManager, 'request'> | undefined;
  private consecutiveFailures = 0;
  private cooldownUntil = 0;

  constructor(options: ResilientRemoteCursorStoreOptions<TVersion>) {
    this.dbName = options.dbName;
    this.timeoutMs =
      options.timeoutMs ?? DEFAULT_REMOTE_CURSOR_STORE_TIMEOUT_MS;
    this.cooldownMs = options.cooldownMs ?? DEFAULT_REMOTE_CURSOR_COOLDOWN_MS;
    this.maxConsecutiveFailures = Math.max(
      1,
      options.maxConsecutiveFailures ?? DEFAULT_REMOTE_CURSOR_MAX_FAILURES,
    );
    this.locks = options.locks ?? globalThis.navigator?.locks;
    this.primary =
      options.createPrimaryStore?.({
        dbName: options.dbName,
        indexedDb: options.indexedDb,
      }) ??
      new IndexedDbRemoteCursorStore<TVersion>({
        dbName: options.dbName,
        indexedDb: options.indexedDb,
      });
    this.fallback =
      options.createFallbackStore?.() ??
      new InMemoryRemoteCursorStore<TVersion>();
  }

  private isCoolingDown(): boolean {
    return Date.now() < this.cooldownUntil;
  }

  private recordPrimarySuccess(): void {
    this.consecutiveFailures = 0;
    this.cooldownUntil = 0;
  }

  private recordPrimaryFailure(): void {
    this.consecutiveFailures += 1;
    if (this.consecutiveFailures >= this.maxConsecutiveFailures) {
      this.cooldownUntil = Date.now() + this.cooldownMs;
    }
  }

  private async withWriter<T>(
    streamUrl: string,
    operation: () => Promise<T>,
    fallbackOp: () => Promise<T>,
  ): Promise<T> {
    if (!this.locks || this.isCoolingDown()) return operation();
    const budget =
      this.timeoutMs > 0
        ? this.timeoutMs
        : DEFAULT_REMOTE_CURSOR_STORE_TIMEOUT_MS;
    try {
      return await this.locks.request(
        JSON.stringify([
          'lody-mobile:remote-cursor-write',
          this.dbName,
          streamUrl,
        ]),
        { signal: AbortSignal.timeout(budget) },
        operation,
      );
    } catch {
      this.recordPrimaryFailure();
      return await fallbackOp();
    }
  }

  async load(streamUrl: string): Promise<RemoteCursor<TVersion> | null> {
    if (this.isCoolingDown()) return await this.fallback.load(streamUrl);
    return await this.runPrimary(
      'load',
      () => this.primary.load(streamUrl),
      () => this.fallback.load(streamUrl),
    );
  }

  save(cursor: RemoteCursor<TVersion>): Promise<void> {
    const saveFallback = () => this.fallback.save(cursor);
    return this.withWriter(
      cursor.streamUrl,
      async () => {
        if (this.isCoolingDown()) {
          await saveFallback();
          return;
        }
        await this.runPrimary(
          'save',
          async () => {
            await this.primary.save(cursor);
            await saveFallback();
          },
          saveFallback,
        );
      },
      saveFallback,
    );
  }

  delete(streamUrl: string): Promise<void> {
    const deleteFallback = async () => {
      await this.fallback.delete?.(streamUrl);
    };
    return this.withWriter(
      streamUrl,
      async () => {
        if (this.isCoolingDown()) {
          await deleteFallback();
          return;
        }
        await this.runPrimary(
          'delete',
          async () => {
            await this.primary.delete?.(streamUrl);
            await deleteFallback();
          },
          deleteFallback,
        );
      },
      deleteFallback,
    );
  }

  private async runPrimary<T>(
    operation: 'load' | 'save' | 'delete',
    primaryOp: () => Promise<T>,
    fallbackOp: () => Promise<T>,
  ): Promise<T> {
    try {
      const value = await withTimeout(
        Promise.resolve().then(primaryOp),
        this.timeoutMs,
        () =>
          new RemoteCursorStoreTimeoutError(
            operation,
            this.dbName,
            this.timeoutMs,
          ),
      );
      this.recordPrimarySuccess();
      return value;
    } catch {
      this.recordPrimaryFailure();
      return await fallbackOp();
    }
  }
}

export function createResilientRemoteCursorStore<
  TVersion extends JsonObject = JsonObject,
>(
  options: ResilientRemoteCursorStoreOptions<TVersion>,
): ResilientRemoteCursorStore<TVersion> {
  return new ResilientRemoteCursorStore<TVersion>(options);
}

const incompleteRecoveryRecord = z.object({
  streamUrl: z.string().url(),
  observedTailOffset: z.string().min(1),
  observedSnapshotOffset: z.string().nullable(),
  attempts: z.number().int().nonnegative(),
  updatedAtMs: z.number().finite(),
});

/** Separate rebuildable metadata DB for incomplete-recovery budgets (never upgrades the Repo DB). */
export function createWorkspaceIncompleteRecoveryStore(
  repoDbName: string,
): IncompleteRecoveryStore {
  const dbName = `${repoDbName}-incomplete-recovery`;
  let dbPromise: Promise<IDBDatabase> | null = null;

  const openDb = (): Promise<IDBDatabase> => {
    if (dbPromise) return dbPromise;
    let expired = false;
    let timeout: ReturnType<typeof setTimeout> | undefined;
    const opening = new Promise<IDBDatabase>((resolve, reject) => {
      const fail = (error: unknown) => {
        expired = true;
        if (timeout !== undefined) clearTimeout(timeout);
        if (dbPromise === opening) dbPromise = null;
        reject(error);
      };
      timeout = setTimeout(() => {
        fail(new Error('Recovery metadata database timed out'));
      }, DEFAULT_REMOTE_CURSOR_STORE_TIMEOUT_MS);
      const request = indexedDB.open(dbName, 1);
      request.onupgradeneeded = () => {
        if (!request.result.objectStoreNames.contains('records')) {
          request.result.createObjectStore('records');
        }
      };
      request.onerror = () => fail(request.error);
      request.onblocked = () =>
        fail(new Error('Recovery metadata database blocked'));
      request.onsuccess = () => {
        if (timeout !== undefined) clearTimeout(timeout);
        const db = request.result;
        if (expired) {
          db.close();
          return;
        }
        const clear = () => {
          if (dbPromise === opening) dbPromise = null;
        };
        db.onversionchange = () => {
          clear();
          db.close();
        };
        db.onclose = clear;
        resolve(db);
      };
    });
    dbPromise = opening;
    return opening;
  };

  async function run<T>(
    mode: IDBTransactionMode,
    action: (store: IDBObjectStore) => IDBRequest<T>,
  ): Promise<T> {
    const db = await openDb();
    let transaction: IDBTransaction | undefined;
    let timeout: ReturnType<typeof setTimeout> | undefined;
    try {
      return await new Promise<T>((resolve, reject) => {
        const fail = (error: unknown) => {
          if (timeout !== undefined) clearTimeout(timeout);
          reject(error);
        };
        timeout = setTimeout(() => {
          fail(new Error('Recovery metadata database timed out'));
          transaction?.abort();
        }, DEFAULT_REMOTE_CURSOR_STORE_TIMEOUT_MS);
        try {
          const tx = db.transaction('records', mode);
          transaction = tx;
          const result = action(tx.objectStore('records'));
          tx.oncomplete = () => {
            if (timeout !== undefined) clearTimeout(timeout);
            resolve(result.result);
          };
          tx.onabort = () => fail(tx.error);
          tx.onerror = () => fail(tx.error);
        } catch (error) {
          dbPromise = null;
          fail(error);
        }
      });
    } finally {
      if (timeout !== undefined) clearTimeout(timeout);
    }
  }

  return {
    async load(streamUrl) {
      try {
        const parsed = incompleteRecoveryRecord.safeParse(
          await run<unknown>('readonly', (store) => store.get(streamUrl)),
        );
        return parsed.success && parsed.data.streamUrl === streamUrl
          ? parsed.data
          : null;
      } catch {
        return null;
      }
    },
    async save(record) {
      try {
        await run('readwrite', (store) => store.put(record, record.streamUrl));
      } catch {
        // Advisory recovery metadata must never break sync.
      }
    },
    async delete(streamUrl) {
      try {
        await run('readwrite', (store) => store.delete(streamUrl));
      } catch {
        // Advisory recovery metadata must never break sync.
      }
    },
  };
}

const byteOffset = (value: string | null | undefined): bigint | null =>
  value && /^\d{20}$/.test(value) ? BigInt(value) : null;

function covers(local: JsonObject, remote: JsonObject): boolean {
  return Object.entries(local).every(([peer, clock]) => {
    const known = remote[peer];
    return (
      clock !== null &&
      typeof clock === 'object' &&
      !Array.isArray(clock) &&
      known !== null &&
      typeof known === 'object' &&
      !Array.isArray(known) &&
      typeof clock.physicalTime === 'number' &&
      typeof clock.logicalCounter === 'number' &&
      clock.physicalTime === known.physicalTime &&
      clock.logicalCounter === known.logicalCounter
    );
  });
}

async function snapshotIsCheaper(
  url: string,
  cursor: RemoteCursor,
  auth: StreamsAuthProvider | undefined,
): Promise<{ useSnapshot: boolean; conclusive: boolean }> {
  const local = byteOffset(cursor.nextOffset);
  if (local === null) return { useSnapshot: false, conclusive: false };
  const signal = AbortSignal.timeout(PROBE_TIMEOUT_MS);
  let rejectAbort!: (reason: unknown) => void;
  const aborted = new Promise<never>((_resolve, reject) => {
    rejectAbort = reject;
  });
  const onAbort = () => rejectAbort(signal.reason);
  signal.addEventListener('abort', onAbort, { once: true });
  const request = async (
    endpoint: string,
    method: 'HEAD' | 'GET',
  ): Promise<Response> => {
    const token =
      typeof auth === 'function'
        ? await Promise.race([
            Promise.resolve(auth({ reason: 'request' }, signal)),
            aborted,
          ])
        : auth;
    signal.throwIfAborted();
    return Promise.race([
      fetch(endpoint, {
        method,
        signal,
        redirect: 'error',
        headers: token ? { Authorization: `Bearer ${token}` } : {},
      }),
      aborted,
    ]);
  };
  try {
    const response = await request(url, 'HEAD');
    if (!response.ok) {
      return {
        useSnapshot: false,
        conclusive: response.status === 404 || response.status === 410,
      };
    }
    const tail = byteOffset(response.headers.get('Stream-Next-Offset'));
    const snapshot = byteOffset(response.headers.get('Stream-Snapshot-Offset'));
    if (
      tail === null ||
      snapshot === null ||
      snapshot <= local ||
      tail < snapshot ||
      tail - local <= BigInt(MIN_CATCHUP_BYTES)
    ) {
      return { useSnapshot: false, conclusive: true };
    }
    const sizeResponse = await request(
      `${url}/snapshot/${snapshot.toString().padStart(20, '0')}`,
      'GET',
    );
    await Promise.race([sizeResponse.body?.cancel(), aborted]);
    if (!sizeResponse.ok) {
      return {
        useSnapshot: false,
        conclusive: sizeResponse.status === 404 || sizeResponse.status === 410,
      };
    }
    const length = sizeResponse.headers.get('Content-Length');
    if (!length || !/^\d{1,20}$/.test(length))
      return { useSnapshot: false, conclusive: true };
    const bytes = BigInt(length);
    if (bytes <= 0n) return { useSnapshot: false, conclusive: true };
    const cost = SNAPSHOT_COST_FACTOR * bytes + tail - snapshot;
    const minCost =
      cost > BigInt(MIN_CATCHUP_BYTES) ? cost : BigInt(MIN_CATCHUP_BYTES);
    return { useSnapshot: tail - local > minCost, conclusive: true };
  } catch {
    return { useSnapshot: false, conclusive: false };
  } finally {
    signal.removeEventListener('abort', onAbort);
  }
}

type PendingCursorSave = {
  store: RemoteCursorStore<JsonObject>;
  cursor: RemoteCursor;
};

type CoalescedRoomState = {
  lastFlushedAt: number;
  deferCurrentCursor: boolean;
  pendingPersist?: () => Promise<void>;
  pendingCursor?: PendingCursorSave;
  timer?: ReturnType<typeof setTimeout>;
  inFlight: Promise<void>;
};

function isStaleReplicaError(error: unknown): boolean {
  return error instanceof Error && error.name === 'StaleReplicaError';
}

export function wrapAdapterPersistence(
  createAdapter: (
    persistence: StreamsReplicaPersistence,
  ) => StreamsTransportAdapter,
  options: {
    persistence: StreamsReplicaPersistence;
    auth: StreamsAuthProvider | undefined;
    coalesceMs?: number;
    roomKeyForDocStreamUrl: (streamUrl: string) => string;
    probeSnapshotBeforeLoad?: boolean;
    recoverFlockCheckpointsOnTimeout?: boolean;
    onPersistenceFailure?: (roomKey: string, error: unknown) => void;
    onPersistenceSuccess?: (roomKey: string) => void;
  },
): {
  adapter: StreamsTransportAdapter;
  flushRoom: (roomKey: string) => Promise<void>;
  flushAllRooms: () => Promise<void>;
} {
  const { persistence } = options;
  const coalesceMs = Math.max(
    0,
    options.coalesceMs ?? DEFAULT_CURSOR_PERSIST_COALESCE_MS,
  );
  const forced = new WeakSet<object>();
  const recovered = new WeakSet<object>();
  const probedUrls = new Set<string>();
  const inFlightProbes = new Map<string, Promise<boolean>>();
  const rooms = new Map<string, CoalescedRoomState>();
  let closed = false;

  const getRoom = (roomKey: string): CoalescedRoomState => {
    let room = rooms.get(roomKey);
    if (!room) {
      room = {
        lastFlushedAt: 0,
        deferCurrentCursor: false,
        inFlight: Promise.resolve(),
      };
      rooms.set(roomKey, room);
    }
    return room;
  };

  const clearRoomTimer = (room: CoalescedRoomState) => {
    if (room.timer !== undefined) {
      clearTimeout(room.timer);
      room.timer = undefined;
    }
  };

  const trackPersistence = async <T>(
    roomKey: string,
    work: () => Promise<T>,
  ): Promise<T> => {
    try {
      const value = await work();
      options.onPersistenceSuccess?.(roomKey);
      return value;
    } catch (error) {
      if (!isStaleReplicaError(error)) {
        options.onPersistenceFailure?.(roomKey, error);
      }
      throw error;
    }
  };

  const flushRoom = (roomKey: string): Promise<void> => {
    const room = rooms.get(roomKey);
    if (!room) return Promise.resolve();
    clearRoomTimer(room);
    const task = room.inFlight
      .catch(() => {})
      .then(async () => {
        while (room.pendingPersist || room.pendingCursor) {
          const persist = room.pendingPersist;
          const cursorSave = room.pendingCursor;
          room.pendingPersist = undefined;
          room.pendingCursor = undefined;
          if (persist) {
            try {
              await trackPersistence(roomKey, persist);
            } catch (error) {
              // Never advance cursor ahead of persisted CRDT bytes.
              room.lastFlushedAt = 0;
              if (isStaleReplicaError(error)) return;
              throw error;
            }
          }
          if (cursorSave) {
            try {
              await trackPersistence(roomKey, () =>
                cursorSave.store.save(cursorSave.cursor),
              );
              room.lastFlushedAt = Date.now();
            } catch (error) {
              room.lastFlushedAt = 0;
              if (isStaleReplicaError(error)) return;
              throw error;
            }
          }
        }
      });
    room.inFlight = task.catch(() => {});
    return task;
  };

  const flushAllRooms = async (): Promise<void> => {
    const keys = [...rooms.keys()];
    await Promise.allSettled(keys.map((key) => flushRoom(key)));
  };

  const coalescedPersist = async (
    roomKey: string,
    rawPersist: () => Promise<void>,
  ): Promise<void> => {
    const room = getRoom(roomKey);
    if (coalesceMs <= 0) {
      room.deferCurrentCursor = false;
      const run = room.inFlight
        .catch(() => {})
        .then(() => trackPersistence(roomKey, rawPersist));
      room.inFlight = run.catch(() => {});
      await run;
      return;
    }
    const now = Date.now();
    const shouldFlushNow =
      closed ||
      room.lastFlushedAt === 0 ||
      now - room.lastFlushedAt >= coalesceMs;
    if (shouldFlushNow) {
      clearRoomTimer(room);
      room.pendingPersist = rawPersist;
      room.deferCurrentCursor = false;
      const run = room.inFlight
        .catch(() => {})
        .then(async () => {
          const pendingPersist = room.pendingPersist;
          // Any older deferred cursor will be superseded by the save immediately
          // following this beforeRemoteCursorSave call.
          room.pendingCursor = undefined;
          room.pendingPersist = undefined;
          if (pendingPersist) {
            try {
              await trackPersistence(roomKey, pendingPersist);
            } catch (error) {
              room.lastFlushedAt = 0;
              throw error;
            }
          }
        });
      room.inFlight = run.catch(() => {});
      await run;
      return;
    }
    room.pendingPersist = rawPersist;
    room.deferCurrentCursor = true;
  };

  const saveCoalescedCursor = async (
    roomKey: string,
    rawStore: RemoteCursorStore<JsonObject>,
    cursor: RemoteCursor,
  ): Promise<void> => {
    const room = getRoom(roomKey);
    if (
      coalesceMs > 0 &&
      !closed &&
      (room.deferCurrentCursor ||
        room.pendingPersist !== undefined ||
        room.pendingCursor !== undefined)
    ) {
      room.deferCurrentCursor = false;
      room.pendingCursor = { store: rawStore, cursor };
      if (room.timer === undefined) {
        const remaining = Math.max(
          1,
          room.lastFlushedAt + coalesceMs - Date.now(),
        );
        room.timer = setTimeout(() => {
          room.timer = undefined;
          void flushRoom(roomKey).catch(() => {});
        }, remaining);
        (room.timer as { unref?: () => void }).unref?.();
      }
      return;
    }
    room.deferCurrentCursor = false;
    // Flush any deferred CRDT persistence first on the immediate path so
    // the stored cursor can never advance ahead of unflushed CRDT bytes.
    clearRoomTimer(room);
    room.pendingCursor = { store: rawStore, cursor };
    await flushRoom(roomKey);
  };

  const deleteCoalescedCursor = async (
    roomKey: string,
    rawStore: RemoteCursorStore<JsonObject>,
    streamUrl: string,
  ): Promise<void> => {
    const room = rooms.get(roomKey);
    if (room) {
      clearRoomTimer(room);
      room.pendingPersist = undefined;
      room.pendingCursor = undefined;
      room.deferCurrentCursor = false;
      room.lastFlushedAt = 0;
      await room.inFlight.catch(() => {});
    }
    if (rawStore.delete) {
      await trackPersistence(roomKey, () => rawStore.delete!(streamUrl));
    }
  };

  const probeSnapshotOnce = async (
    url: string,
    cursor: RemoteCursor,
  ): Promise<boolean> => {
    if (byteOffset(cursor.nextOffset) === null) return false;
    if (probedUrls.has(url)) return false;
    const inFlight = inFlightProbes.get(url);
    if (inFlight) return inFlight;
    const probe = snapshotIsCheaper(url, cursor, options.auth)
      .then((outcome) => {
        if (outcome.conclusive) probedUrls.add(url);
        return outcome.useSnapshot;
      })
      .finally(() => {
        if (inFlightProbes.get(url) === probe) inFlightProbes.delete(url);
      });
    inFlightProbes.set(url, probe);
    return probe;
  };

  const rawDocCursorStore = persistence.documentRemoteCursorStore;
  const wrappedDocCursorStore: RemoteCursorStore<JsonObject> = {
    async load(url) {
      const roomKey = options.roomKeyForDocStreamUrl(url);
      await flushRoom(roomKey).catch(() => {});
      return await trackPersistence(roomKey, () => rawDocCursorStore.load(url));
    },
    save: (cursor) =>
      saveCoalescedCursor(
        options.roomKeyForDocStreamUrl(cursor.streamUrl),
        rawDocCursorStore,
        cursor,
      ),
    delete: rawDocCursorStore.delete
      ? (url) =>
          deleteCoalescedCursor(
            options.roomKeyForDocStreamUrl(url),
            rawDocCursorStore,
            url,
          )
      : undefined,
  };

  const adapter = createAdapter({
    ...persistence,
    documentRemoteCursorStore: wrappedDocCursorStore,
    ...(persistence.persistMeta
      ? {
          persistMeta: (flock) =>
            coalescedPersist('meta', () => persistence.persistMeta!(flock)),
        }
      : {}),
    ...(persistence.persistDoc
      ? {
          persistDoc: (docId, doc) =>
            coalescedPersist(`doc:${docId}`, () =>
              persistence.persistDoc!(docId, doc),
            ),
        }
      : {}),
    ...(persistence.persistFlockDoc
      ? {
          persistFlockDoc: (flockDocId, flock) =>
            coalescedPersist(`flock:${flockDocId}`, () =>
              persistence.persistFlockDoc!(flockDocId, flock),
            ),
        }
      : {}),
    cursorStoreFor: (target) => {
      const store = persistence.cursorStoreFor(target);
      const roomKey =
        target.kind === 'meta' ? 'meta' : `flock:${target.flockDocId}`;
      return {
        async load(url) {
          await flushRoom(roomKey).catch(() => {});
          const cursor = await trackPersistence(roomKey, () => store.load(url));
          if (!cursor) {
            forced.delete(target.flock);
            return null;
          }
          if (
            forced.has(target.flock) ||
            (options.probeSnapshotBeforeLoad !== false &&
              covers(target.flock.version(), cursor.serverLowerBoundVersion) &&
              (await probeSnapshotOnce(url, cursor)) &&
              covers(target.flock.version(), cursor.serverLowerBoundVersion))
          ) {
            await deleteCoalescedCursor(roomKey, store, url);
            forced.delete(target.flock);
            return null;
          }
          return cursor;
        },
        save: (cursor) => saveCoalescedCursor(roomKey, store, cursor),
        delete: store.delete
          ? (url) => deleteCoalescedCursor(roomKey, store, url)
          : undefined,
      };
    },
  });

  const requestBootstrap = (flock: object) => {
    if (!options.recoverFlockCheckpointsOnTimeout || recovered.has(flock))
      return;
    recovered.add(flock);
    forced.add(flock);
  };

  const join = adapter.joinFlockDocRoom.bind(adapter);
  adapter.joinFlockDocRoom = (id, flock, params) => {
    const subscription = join(id, flock, params);
    void subscription.firstSyncedWithRemote.catch((error: unknown) => {
      if (
        error &&
        typeof error === 'object' &&
        'streamsCode' in error &&
        error.streamsCode === 'initial_sync_timeout'
      ) {
        requestBootstrap(flock);
      }
    });
    return subscription;
  };
  const sync = adapter.syncFlockDoc.bind(adapter);
  adapter.syncFlockDoc = async (id, flock, params) => {
    try {
      const result = await sync(id, flock, params);
      if (!result.ok && result.error?.streamsCode === 'initial_sync_timeout') {
        requestBootstrap(flock);
      }
      return result;
    } finally {
      await flushRoom(`flock:${id}`).catch(() => {});
    }
  };
  const syncMeta = adapter.syncMeta.bind(adapter);
  adapter.syncMeta = async (flock, params) => {
    try {
      return await syncMeta(flock, params);
    } finally {
      await flushRoom('meta').catch(() => {});
    }
  };
  const syncDoc = adapter.syncDoc.bind(adapter);
  adapter.syncDoc = async (docId, doc, params) => {
    try {
      return await syncDoc(docId, doc, params);
    } finally {
      await flushRoom(`doc:${docId}`).catch(() => {});
    }
  };
  const rawClose = adapter.close.bind(adapter);
  adapter.close = async () => {
    closed = true;
    await flushAllRooms().catch(() => {});
    return await rawClose();
  };
  return { adapter, flushRoom, flushAllRooms };
}

export type WorkspaceRepoSession = {
  readonly accountId: string;
  readonly workspaceId: string;
  readonly gatewayBaseUrl: string;
  readonly storageBackend: 'native_sqlite' | 'indexeddb';
  readonly repo: LoroRepo;
  readonly transport: StreamsTransportAdapter;
  readonly remoteCursorStore: RemoteCursorStore<JsonObject>;
  readonly destroyed: () => boolean;
  getRoomFailure: (roomKey: string) => WorkspaceRepoRoomFailure | undefined;
  clearRoomFailure: (roomKey: string) => void;
  joinMeta: () => Promise<{ flock: Flock; subscription: RepoRoomSubscription }>;
  syncMetaOnce: (
    signal?: AbortSignal,
  ) => Promise<{ flock: Flock; result: TransportSyncResult }>;
  joinFlock: (
    streamId: string,
  ) => Promise<{ flock: Flock; subscription: RepoRoomSubscription }>;
  syncFlockOnce: (
    streamId: string,
    signal?: AbortSignal,
  ) => Promise<{ flock: Flock; result: TransportSyncResult }>;
  joinSessionDoc: (
    sessionId: string,
  ) => Promise<{ doc: LoroDoc; subscription: RepoRoomSubscription }>;
  unloadSessionDoc: (sessionId: string) => Promise<void>;
  persistMeta: () => Promise<void>;
  persistFlock: (streamId: string, flock: Flock) => Promise<void>;
  persistSessionDoc: (sessionId: string, doc: LoroDoc) => Promise<void>;
  reconnect: () => Promise<void>;
  /** Wakes a LAN room once if a stale fetch rejection arrives right after foreground resume. */
  wakeRoomAfterResume?: (roomKey: string) => void;
  destroy: () => Promise<void>;
};

/**
 * Creates a workspace-scoped LoroRepo + StreamsTransportAdapter modeled on LodyAI/Lody:
 * - On iOS native hosts, Meta, named Flock docs (`:meta`, `:wf:workspace`, `:mf:*`, `:sr`,
 *   `:shortcut-index`), LoroDoc sessions (`:s:<id>`), cursors and recovery metadata persist
 *   in native Swift SQLite via `NativeSqliteRepoStore`.
 * - On non-native hosts, falls back to IndexedDBStorageAdaptor + ResilientRemoteCursorStore.
 * - All live rooms and explicit-ACK clients share one pooled loro-ds-v1 WebSocket per workspace.
 */
export async function openWorkspaceRepo(options: {
  accountId: string;
  workspaceId: string;
  getGrant: GrantSource;
  nativeStorage?: NativeRepoStorageCall;
  webSocketEnabled?: boolean;
  storageSuffix?: string;
  authPoolKey?: string;
  openTimeoutMs?: number;
  metaDebounceCommitMs?: number;
  metaPersistDebounceMs?: number;
  docPersistDebounceMs?: number;
  cursorPersistCoalesceMs?: number;
  signal?: AbortSignal;
}): Promise<WorkspaceRepoSession> {
  const { accountId, workspaceId, getGrant, signal } = options;
  signal?.throwIfAborted();
  // Overlap initial grant acquisition with local LoroRepo storage hydration so
  // SQLite/WASM startup never waits behind the Streams token network RTT.
  const grantPromise = Promise.resolve().then(() => getGrant());
  grantPromise.catch(() => {});

  const names = workspaceRepoDbNames(
    accountId,
    workspaceId,
    options.storageSuffix,
  );
  const openTimeoutMs = options.openTimeoutMs ?? WORKSPACE_REPO_OPEN_TIMEOUT_MS;
  const storageBackend: 'native_sqlite' | 'indexeddb' = options.nativeStorage
    ? 'native_sqlite'
    : 'indexeddb';
  let repo: LoroRepo;
  let remoteCursorStore: RemoteCursorStore<JsonObject>;
  let incompleteRecoveryStore: IncompleteRecoveryStore;
  const roomFailures = new Map<string, WorkspaceRepoRoomFailure>();

  const recordRoomFailure = (
    roomKey: string,
    kind: 'storage' | 'transport',
    error: unknown,
  ) => {
    roomFailures.set(roomKey, {
      kind,
      code: workspaceRepoErrorCode(error),
      error,
      at: Date.now(),
    });
  };
  const clearRoomFailure = (roomKey: string) => {
    roomFailures.delete(roomKey);
  };

  try {
    let repoStorage: StorageAdapter;
    if (options.nativeStorage) {
      const nativeStore = new NativeSqliteRepoStore({
        accountId,
        workspaceId,
        callHost: options.nativeStorage,
      });
      repoStorage = nativeStore.storage;
      remoteCursorStore = nativeStore.cursorStore;
      incompleteRecoveryStore = nativeStore.incompleteRecoveryStore;
    } else {
      repoStorage = createWorkspaceRepoStorage(names.repoDbName);
      remoteCursorStore = createResilientRemoteCursorStore({
        dbName: names.remoteCursorDbName,
      });
      incompleteRecoveryStore = createWorkspaceIncompleteRecoveryStore(
        names.repoDbName,
      );
    }
    const createPromise = LoroRepo.create({
      storageAdapter: repoStorage,
      metaDebounceCommitMs:
        options.metaDebounceCommitMs ?? DEFAULT_META_DEBOUNCE_COMMIT_MS,
      metaPersistDebounceMs:
        options.metaPersistDebounceMs ?? DEFAULT_META_PERSIST_DEBOUNCE_MS,
      docPersistDebounceMs:
        options.docPersistDebounceMs ?? DEFAULT_DOC_PERSIST_DEBOUNCE_MS,
    });
    try {
      repo = await withTimeout(
        createPromise,
        openTimeoutMs,
        () =>
          new WorkspaceRepoStorageError(
            `Timed out opening LoroRepo storage (${names.repoDbName}, ${openTimeoutMs}ms)`,
            undefined,
            'storage_open_timeout',
          ),
      );
    } catch (openError) {
      // Ensure a late-resolving LoroRepo.create never leaks an open handle.
      void createPromise.then(
        (lateRepo) => lateRepo.destroy().catch(() => {}),
        () => {},
      );
      throw openError;
    }
  } catch (error) {
    if (error instanceof WorkspaceRepoStorageError) throw error;
    throw new WorkspaceRepoStorageError(
      `Failed to open LoroRepo ${storageBackend} storage`,
      error,
    );
  }
  const destroyOpenedRepo = async () => {
    await withTimeout(
      repo.destroy().catch(() => {}),
      WORKSPACE_REPO_DESTROY_TIMEOUT_MS,
      () => new Error('destroy_timeout'),
    ).catch(() => {});
  };
  if (signal?.aborted) {
    await destroyOpenedRepo();
    signal.throwIfAborted();
  }
  let initialGrant: Grant;
  try {
    initialGrant = await grantPromise;
  } catch (error) {
    await destroyOpenedRepo();
    throw error;
  }
  if (signal?.aborted) {
    await destroyOpenedRepo();
    signal.throwIfAborted();
  }
  const gatewayBaseUrl = initialGrant.gatewayBaseUrl.replace(/\/+$/g, '');

  let lastToken: string | undefined = initialGrant.token;
  const auth: StreamsAuthProvider = async (context) => {
    if (context?.reason === 'unauthorized') {
      getGrant.invalidate?.(lastToken);
    }
    const next = await getGrant();
    lastToken = next.token;
    return next.token;
  };

  const wsEnabled = isStreamsWebSocketEnabled(
    gatewayBaseUrl,
    options.webSocketEnabled ?? streamsWebSocketEnabled,
  );
  const poolKey =
    options.authPoolKey ?? workspaceSocketPoolKey(workspaceId, accountId);
  const incompleteRecoveryScope = {};
  const shardUrls = getLoroStreamsShardUrls(
    gatewayBaseUrl,
    initialGrant.shardHostSuffix,
  );

  const docStreamBasePrefix = `${gatewayBaseUrl}/ds/${encodeURIComponent(LORO_STREAMS_BUCKET_ID)}/`;
  const sessionStreamPrefix = `${workspaceId}:s:`;
  const roomKeyForDocStreamUrl = (streamUrl: string): string => {
    const encoded = streamUrl.startsWith(docStreamBasePrefix)
      ? streamUrl.slice(docStreamBasePrefix.length)
      : streamUrl.slice(streamUrl.lastIndexOf('/') + 1);
    let streamId: string;
    try {
      streamId = decodeURIComponent(encoded);
    } catch {
      streamId = encoded;
    }
    const docId = streamId.startsWith(sessionStreamPrefix)
      ? `session-${streamId.slice(sessionStreamPrefix.length)}`
      : streamId;
    return `doc:${docId}`;
  };

  const {
    adapter: transport,
    flushRoom,
    flushAllRooms,
  } = wrapAdapterPersistence(
    (persistence) =>
      new StreamsTransportAdapter({
        bucketId: LORO_STREAMS_BUCKET_ID,
        metaStreamId: `${workspaceId}:meta`,
        docStreamId: (docId) =>
          docId.startsWith('session-')
            ? `${workspaceId}:s:${docId.slice('session-'.length)}`
            : docId,
        flockDocStreamId: (flockDocId) => flockDocId,
        auth,
        baseUrl: gatewayBaseUrl,
        shardUrls,
        snapshotCodec: mobileSnapshotCodec,
        snapshotUpload: { canUpload: async () => false },
        createStreamIfMissing: false,
        incompleteRecoveryScope,
        incompleteRecoveryStore,
        diagnostics: (event) => {
          if (!event.error) return;
          let roomKey = 'meta';
          if (event.roomKind === 'doc' && event.roomId) {
            roomKey = `doc:${event.roomId}`;
          } else if (event.roomKind === 'flock-doc' && event.roomId) {
            roomKey = `flock:${event.roomId}`;
          }
          const err = event.error as {
            failureKind?: unknown;
            context?: { source?: unknown };
            streamsContext?: { source?: unknown };
          };
          const source = err.streamsContext?.source ?? err.context?.source;
          const isStorage =
            err.failureKind === 'local-storage' ||
            source === 'cursor_store' ||
            source === 'durability_hook' ||
            isWorkspaceRepoStorageError(event.error);
          recordRoomFailure(
            roomKey,
            isStorage ? 'storage' : 'transport',
            event.error,
          );
        },
        ...(wsEnabled
          ? {
              webSocket: {
                enabled: true,
                probe: false,
                url: gatewayBaseUrl,
                authPoolKey: poolKey,
                auth: async ({ reason }) => {
                  const previous = lastToken;
                  if (reason === 'reauth') {
                    getGrant.invalidate?.(previous);
                  }
                  let next = await getGrant();
                  // Match LodyAI/Lody createLoroStreamsWebSocketAuth: on `renew`,
                  // only force-refresh if the grant returned the same expiring token.
                  if (
                    reason === 'renew' &&
                    previous !== undefined &&
                    next.token === previous
                  ) {
                    getGrant.invalidate?.(previous);
                    next = await getGrant();
                  }
                  lastToken = next.token;
                  return next.token;
                },
              },
            }
          : {}),
        persistence,
      }),
    {
      auth,
      coalesceMs: options.cursorPersistCoalesceMs,
      roomKeyForDocStreamUrl,
      persistence: createRepoStreamsPersistence(repo, {
        documentRemoteCursorStore: remoteCursorStore,
      }),
      // When WebSocket is enabled, WS v1.1 `open` already reports tail/snapshot
      // offsets & snapshot size so streams-crdt decides bootstrap vs catchup
      // without paying an extra serial HTTP HEAD RTT before cursor load.
      probeSnapshotBeforeLoad: !wsEnabled,
      recoverFlockCheckpointsOnTimeout: true,
      onPersistenceFailure: (roomKey, error) => {
        recordRoomFailure(roomKey, 'storage', error);
      },
      onPersistenceSuccess: (roomKey) => {
        if (roomFailures.get(roomKey)?.kind === 'storage') {
          roomFailures.delete(roomKey);
        }
      },
    },
  );

  await repo.addTransport('cloud', transport);
  if (signal?.aborted) {
    await withTimeout(
      repo.destroy().catch(() => {}),
      WORKSPACE_REPO_DESTROY_TIMEOUT_MS,
      () => new Error('destroy_timeout'),
    ).catch(() => {});
    signal.throwIfAborted();
  }

  let isDestroyed = false;
  let lanResumeUntil = 0;
  const lanResumeWoken = new Set<string>();

  return {
    accountId,
    workspaceId,
    gatewayBaseUrl,
    storageBackend,
    repo,
    transport,
    remoteCursorStore,
    destroyed: () => isDestroyed || repo.destroyed,
    getRoomFailure: (roomKey) => roomFailures.get(roomKey),
    clearRoomFailure,
    async joinMeta() {
      const flock = repo.getMeta() as unknown as Flock;
      const subscription = await repo.joinMetaRoom();
      return { flock, subscription };
    },
    async syncMetaOnce(syncSignal) {
      const flock = repo.getMeta();
      const result = await transport.syncMeta(flock, { signal: syncSignal });
      return { flock: flock as unknown as Flock, result };
    },
    async joinFlock(streamId) {
      const handle = await repo.openFlockDoc(streamId);
      const subscription = await repo.joinFlockDocRoom(streamId);
      return { flock: handle.flock as unknown as Flock, subscription };
    },
    async syncFlockOnce(streamId, syncSignal) {
      const handle = await repo.openFlockDoc(streamId);
      const result = await transport.syncFlockDoc(streamId, handle.flock, {
        signal: syncSignal,
      });
      return { flock: handle.flock as unknown as Flock, result };
    },
    async joinSessionDoc(sessionId) {
      const docId = `session-${sessionId}`;
      const handle = await repo.openPersistedDoc(docId);
      const subscription = await repo.joinDocRoom(docId);
      return { doc: handle.doc as unknown as LoroDoc, subscription };
    },
    async unloadSessionDoc(sessionId) {
      if (isDestroyed || repo.destroyed) return;
      await withTimeout(
        flushRoom(`doc:session-${sessionId}`).catch(() => {}),
        WORKSPACE_REPO_DESTROY_TIMEOUT_MS,
        () => new Error('unload_flush_timeout'),
      ).catch(() => {});
      await withTimeout(
        repo.unloadDoc(`session-${sessionId}`).catch(() => {}),
        WORKSPACE_REPO_DESTROY_TIMEOUT_MS,
        () => new Error('unload_timeout'),
      ).catch(() => {});
    },
    async persistMeta() {
      if (!isDestroyed && !repo.destroyed) await repo.persistMetaNow();
    },
    async persistFlock(streamId, flock) {
      if (!isDestroyed && !repo.destroyed) {
        await repo.persistFlockDocNow(
          streamId,
          flock as unknown as Parameters<LoroRepo['persistFlockDocNow']>[1],
        );
      }
    },
    async persistSessionDoc(sessionId, doc) {
      if (!isDestroyed && !repo.destroyed) {
        await repo.persistDocNow(
          `session-${sessionId}`,
          doc as unknown as Parameters<LoroRepo['persistDocNow']>[1],
        );
      }
    },
    async reconnect() {
      if (!isDestroyed && !repo.destroyed) {
        if (isLanHubGateway(gatewayBaseUrl)) {
          lanResumeUntil = Date.now() + 1500;
          lanResumeWoken.clear();
        }
        await repo
          .reconnect({ verifyLive: true, resetBackoff: true })
          .catch(() => {});
      }
    },
    wakeRoomAfterResume(roomKey: string) {
      if (
        isDestroyed ||
        repo.destroyed ||
        Date.now() > lanResumeUntil ||
        lanResumeWoken.has(roomKey)
      ) {
        return;
      }
      lanResumeWoken.add(roomKey);
      void repo
        .reconnect({ verifyLive: false, resetBackoff: true })
        .catch(() => {});
    },
    async destroy() {
      if (isDestroyed) return;
      isDestroyed = true;
      await withTimeout(
        flushAllRooms().catch(() => {}),
        WORKSPACE_REPO_DESTROY_TIMEOUT_MS,
        () => new Error('destroy_flush_timeout'),
      ).catch(() => {});
      await withTimeout(
        repo.destroy().catch(() => {}),
        WORKSPACE_REPO_DESTROY_TIMEOUT_MS,
        () => new Error('destroy_timeout'),
      ).catch(() => {});
    },
  };
}

/** True when a Repo/Streams error indicates the remote stream does not exist yet (HTTP 404). */
export function isStreamNotFoundError(error: unknown): boolean {
  if (!error || typeof error !== 'object') return false;
  const record = error as {
    status?: unknown;
    streamsCode?: unknown;
    code?: unknown;
    cause?: unknown;
    message?: unknown;
  };
  if (
    record.status === 404 ||
    record.streamsCode === 'not_found' ||
    record.streamsCode === 'stream_not_found' ||
    record.code === 'not_found' ||
    record.code === 'stream_not_found'
  ) {
    return true;
  }
  if (record.cause && isStreamNotFoundError(record.cause)) return true;
  return (
    record.message === 'not_found' || record.message === 'stream_not_found'
  );
}
