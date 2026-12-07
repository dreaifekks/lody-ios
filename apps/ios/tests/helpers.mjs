import { build } from 'esbuild';
import { LoroDoc } from 'loro-crdt/base64';
import { createRequire } from 'node:module';
import { pathToFileURL } from 'node:url';
import { IDBFactory, IDBKeyRange } from 'fake-indexeddb';
import { Identity, IndexedDbStorage, Store } from '@loro-dev/roost';
import { ExplicitSync, logicalWorkScope } from '@loro-dev/roost/sync';
import { LodyHistory, fromApplicationJson } from '@loro-dev/roost/lody-history';
import { encodeUvarU64 } from '@loro-dev/streams-client';

export { fromApplicationJson };

const textEncoder = new TextEncoder();

export function streamOffset(bytes) {
  return String(bytes).padStart(20, '0');
}

export function encodeRoostStreamItems(items) {
  let total = 0;
  for (const item of items) total += 4 + item.byteLength;
  const out = new Uint8Array(total);
  const view = new DataView(out.buffer);
  let pos = 0;
  for (const item of items) {
    view.setUint32(pos, item.byteLength, false);
    pos += 4;
    out.set(item, pos);
    pos += item.byteLength;
  }
  return out;
}

export function decodeRoostStreamItems(raw) {
  const items = [];
  const view = new DataView(raw.buffer, raw.byteOffset, raw.byteLength);
  let pos = 0;
  while (pos < raw.byteLength) {
    if (pos + 4 > raw.byteLength) throw new Error('truncated_roost_frame');
    const len = view.getUint32(pos, false);
    pos += 4;
    if (pos + len > raw.byteLength) throw new Error('truncated_roost_frame');
    items.push(raw.slice(pos, pos + len));
    pos += len;
  }
  return items;
}

export function backwardHistoryPage(messages, opts = {}) {
  const chunks = [Uint8Array.of(1)];
  let totalBytes = 0;
  for (const message of messages) {
    const length = encodeUvarU64(BigInt(message.byteLength));
    chunks.push(Uint8Array.of(0), length, message);
    totalBytes += message.byteLength;
  }
  const bodyLen = chunks.reduce((sum, chunk) => sum + chunk.byteLength, 0);
  const body = new Uint8Array(bodyLen);
  let pos = 0;
  for (const chunk of chunks) {
    body.set(chunk, pos);
    pos += chunk.byteLength;
  }
  const prevOffset = opts.prevOffset ?? 0;
  const endOffset = opts.endOffset ?? prevOffset + totalBytes;
  const atStart = opts.atStart ?? true;
  const atRetainedStart = opts.atRetainedStart ?? atStart;
  return new Response(body, {
    headers: {
      'content-type': 'application/vnd.loro-streams.frames',
      'stream-prev-offset': streamOffset(prevOffset),
      'stream-end-offset': streamOffset(endOffset),
      'stream-at-start': atStart ? 'true' : 'false',
      'stream-at-retained-start': atRetainedStart ? 'true' : 'false',
    },
  });
}

export function sseControlStream(
  nextOffset,
  signal,
  onRegister,
  initialBodies = [],
) {
  const stream = new ReadableStream({
    start(controller) {
      let closed = false;
      const close = () => {
        if (closed) return;
        closed = true;
        try {
          controller.close();
        } catch {}
      };
      const push = (body, updatedOffset) => {
        if (closed) return;
        try {
          controller.enqueue(
            textEncoder.encode(
              `event: data\ndata: ${Buffer.from(body).toString('base64')}\n\nevent: control\ndata: ${JSON.stringify({ streamNextOffset: updatedOffset, upToDate: true })}\n\n`,
            ),
          );
        } catch {}
      };
      onRegister?.({ close, push });
      for (const body of initialBodies) {
        controller.enqueue(
          textEncoder.encode(
            `event: data\ndata: ${Buffer.from(body).toString('base64')}\n\n`,
          ),
        );
      }
      controller.enqueue(
        textEncoder.encode(
          `event: control\ndata: ${JSON.stringify({ streamNextOffset: nextOffset, upToDate: true })}\n\n`,
        ),
      );
      if (signal?.aborted) {
        close();
        return;
      }
      signal?.addEventListener('abort', close, { once: true });
    },
  });
  return new Response(stream, {
    status: 200,
    headers: {
      'content-type': 'text/event-stream',
      'stream-sse-data-encoding': 'base64',
    },
  });
}

export function createMockRoostStreamsServer() {
  const chunks = [];
  let totalBytes = 0;
  let streamExists = false;
  let refuseStatus = null;
  let postStatus = null;
  let readOnlyPosts = false;
  let quotaPosts = false;
  let postGate = null;
  const backwardRequests = [];
  const postedBatches = [];
  const requestedUrls = [];
  const sseHandles = new Set();
  let forwardReadCount = 0;

  const appendItems = (items, { broadcast = true } = {}) => {
    streamExists = true;
    const body = encodeRoostStreamItems(items);
    const startOffset = totalBytes;
    totalBytes += body.byteLength;
    chunks.push({
      index: chunks.length,
      startOffset,
      endOffset: totalBytes,
      body,
    });
    if (broadcast) {
      const nextOffset = streamOffset(totalBytes);
      for (const handle of sseHandles) handle.push(body, nextOffset);
    }
  };

  const fetchImpl = async (input, init) => {
    let rawUrl;
    if (typeof input === 'string') rawUrl = input;
    else if (input instanceof URL) rawUrl = input.href;
    else rawUrl = input.url;
    const url = new URL(rawUrl);
    const method = (
      init?.method ?? (input instanceof Request ? input.method : 'GET')
    ).toUpperCase();
    requestedUrls.push({ method, url: url.href });
    if (refuseStatus !== null) {
      return new Response(JSON.stringify({ error: 'refused' }), {
        status: refuseStatus,
      });
    }
    if (method === 'HEAD') {
      if (!streamExists) return new Response(null, { status: 404 });
      return new Response(null, {
        status: 200,
        headers: {
          'content-type': 'application/octet-stream',
          'stream-next-offset': streamOffset(totalBytes),
        },
      });
    }
    if (method === 'PUT') {
      if (readOnlyPosts) {
        return new Response(JSON.stringify({ code: 'space_read_only' }), {
          status: 403,
          headers: {
            'content-type': 'application/json',
            'stream-error-code': 'space_read_only',
          },
        });
      }
      const existed = streamExists;
      streamExists = true;
      return new Response(null, {
        status: existed ? 200 : 201,
        headers: { 'stream-next-offset': streamOffset(totalBytes) },
      });
    }
    if (method === 'POST') {
      if (postStatus !== null) {
        return new Response(JSON.stringify({ error: 'post_failed' }), {
          status: postStatus,
        });
      }
      if (readOnlyPosts) {
        return new Response(JSON.stringify({ code: 'space_read_only' }), {
          status: 403,
          headers: {
            'content-type': 'application/json',
            'stream-error-code': 'space_read_only',
          },
        });
      }
      if (quotaPosts) {
        return new Response(
          JSON.stringify({ code: 'storage_quota_exceeded' }),
          {
            status: 403,
            headers: {
              'content-type': 'application/json',
              'stream-error-code': 'storage_quota_exceeded',
            },
          },
        );
      }
      if (postGate) {
        await new Promise((resolve, reject) => {
          if (init?.signal?.aborted)
            return reject(new DOMException('Aborted', 'AbortError'));
          const onAbort = () =>
            reject(new DOMException('Aborted', 'AbortError'));
          init?.signal?.addEventListener('abort', onAbort, { once: true });
          void postGate.then(() => {
            init?.signal?.removeEventListener('abort', onAbort);
            resolve();
          });
        });
      }
      if (!streamExists) return new Response(null, { status: 404 });
      const raw =
        init?.body instanceof Uint8Array
          ? new Uint8Array(init.body)
          : new Uint8Array(await new Response(init?.body).arrayBuffer());
      const startOffset = totalBytes;
      totalBytes += raw.byteLength;
      chunks.push({
        index: chunks.length,
        startOffset,
        endOffset: totalBytes,
        body: raw,
      });
      postedBatches.push(decodeRoostStreamItems(raw));
      return new Response(null, {
        status: 204,
        headers: {
          'stream-prev-offset': streamOffset(startOffset),
          'stream-next-offset': streamOffset(totalBytes),
        },
      });
    }

    if (!streamExists) return new Response(null, { status: 404 });

    if (url.searchParams.get('direction') === 'backward') {
      const beforeParam = url.searchParams.get('before');
      const before = beforeParam !== null ? Number(beforeParam) : totalBytes;
      let target;
      for (let i = chunks.length - 1; i >= 0; i -= 1) {
        if (chunks[i].endOffset <= before) {
          target = chunks[i];
          break;
        }
      }
      if (!target) {
        return backwardHistoryPage([], {
          prevOffset: 0,
          endOffset: 0,
          atStart: true,
        });
      }
      backwardRequests.push(target.index);
      return backwardHistoryPage([target.body], {
        prevOffset: target.startOffset,
        endOffset: target.endOffset,
        atStart: target.index === 0,
      });
    }

    forwardReadCount += 1;
    if (url.searchParams.get('live') === 'sse') {
      const sseOffset = url.searchParams.get('offset');
      const requestedSse =
        sseOffset && sseOffset !== 'now' && sseOffset !== '-1'
          ? Number(sseOffset)
          : totalBytes;
      const initialBodies =
        sseOffset && sseOffset !== 'now'
          ? chunks
              .filter((chunk) => chunk.startOffset >= requestedSse)
              .map((chunk) => chunk.body)
          : [];
      return sseControlStream(
        streamOffset(totalBytes),
        init?.signal,
        (handle) => {
          sseHandles.add(handle);
        },
        initialBodies,
      );
    }

    const offsetParam = url.searchParams.get('offset');
    const requestedFrom =
      offsetParam && offsetParam !== '-1' ? Number(offsetParam) : 0;
    const pending = chunks.filter(
      (chunk) => chunk.startOffset >= requestedFrom,
    );
    const body = new Uint8Array(
      pending.reduce((sum, chunk) => sum + chunk.body.byteLength, 0),
    );
    let pos = 0;
    for (const chunk of pending) {
      body.set(chunk.body, pos);
      pos += chunk.body.byteLength;
    }
    return new Response(body, {
      status: 200,
      headers: {
        'content-type': 'application/octet-stream',
        'stream-next-offset': streamOffset(totalBytes),
        'stream-up-to-date': 'true',
      },
    });
  };

  return {
    fetch: fetchImpl,
    appendItems,
    backwardRequests,
    postedBatches,
    requestedUrls,
    chunks,
    get forwardReadCount() {
      return forwardReadCount;
    },
    setRefuseStatus(status) {
      refuseStatus = status;
    },
    setPostStatus(status) {
      postStatus = status;
    },
    setReadOnlyPosts(enabled) {
      readOnlyPosts = enabled;
    },
    setQuotaPosts(enabled) {
      quotaPosts = enabled;
    },
    setPostGate(gate) {
      postGate = gate;
    },
    closeSse() {
      for (const handle of sseHandles) handle.close();
      sseHandles.clear();
    },
  };
}

export async function createRoostFrameProducer(
  workspaceId,
  sessionId,
  writerSeedByte = 1,
  options = {},
) {
  const prevIdb = globalThis.indexedDB;
  const prevRange = globalThis.IDBKeyRange;
  const idb = new IDBFactory();
  Object.assign(globalThis, { indexedDB: idb, IDBKeyRange });
  let clock = options.initialClockMs ?? 1_700_000_000_000n;
  const storage = await IndexedDbStorage.open(
    options.dbName ?? `writer-${writerSeedByte}-${sessionId}`,
  );
  const store = new Store(storage, () => true, {
    clock: () => {
      clock += 10n;
      return clock;
    },
    randomBytes: () => globalThis.crypto.getRandomValues(new Uint8Array(16)),
  });
  const explicitSync = new ExplicitSync(storage);
  const physicalStreamId = `${workspaceId}:sh:${sessionId}`;
  const stream = store.stream(physicalStreamId);
  const identity = Identity.fromSeed(new Uint8Array(32).fill(writerSeedByte));
  const history = new LodyHistory(stream, identity);
  const scope = logicalWorkScope(
    new Uint8Array(16).fill(writerSeedByte),
    physicalStreamId,
  );

  const runWithIdb = async (work) => {
    const savedIdb = globalThis.indexedDB;
    const savedRange = globalThis.IDBKeyRange;
    Object.assign(globalThis, { indexedDB: idb, IDBKeyRange });
    try {
      return await work();
    } finally {
      Object.assign(globalThis, {
        indexedDB: savedIdb,
        IDBKeyRange: savedRange,
      });
    }
  };

  const pullChunk = () =>
    runWithIdb(async () => {
      const items = [];
      for (;;) {
        const batch = await explicitSync.pullPendingBatch(stream, scope, {
          maxBytes: 1024 * 1024,
          partial: true,
        });
        if (!batch || batch.items.length === 0) break;
        items.push(...batch.items);
        await explicitSync.confirmPendingBatch(scope, batch.receipt);
      }
      return items;
    });

  const acceptTurn = (turn) =>
    runWithIdb(async () => {
      const parent = await history.latestSealedTurn();
      await history.accept(
        {
          kind: 'message',
          businessId: turn.id,
          segmentId: 'primary',
          parents: parent ? [parent] : [],
          content: fromApplicationJson(turn),
        },
        { seal: true },
      );
      return pullChunk();
    });

  const applyItems = (items) =>
    runWithIdb(async () => {
      for (const item of items) await stream.apply(item);
    });

  Object.assign(globalThis, { indexedDB: prevIdb, IDBKeyRange: prevRange });

  return {
    idb,
    history,
    stream,
    pullChunk,
    acceptTurn,
    applyItems,
    runWithIdb,
    async close() {
      await runWithIdb(async () => {
        await store.close().catch(() => {});
        await storage.close().catch(() => {});
      });
    },
  };
}

export function createMemoryLocalStorage() {
  const data = new Map();
  return {
    getItem(key) {
      return data.has(key) ? data.get(key) : null;
    },
    setItem(key, value) {
      data.set(String(key), String(value));
    },
    removeItem(key) {
      data.delete(String(key));
    },
    clear() {
      data.clear();
    },
    get length() {
      return data.size;
    },
    key(index) {
      return [...data.keys()][index] ?? null;
    },
  };
}

const realStreamsClientHref = import.meta.resolve('@loro-dev/streams-client');

export async function loadRuntime(storageSuffix = '') {
  const bundle = await build({
    define: {
      LODY_MOBILE_STORAGE_SUFFIX: JSON.stringify(storageSuffix),
      LODY_MOBILE_STREAMS_WS: 'false',
    },
    stdin: {
      contents:
        "export * from './session.ts'; export { forgetSettings } from './settings.ts'; export { suspendAllMobileRoostReplicas, createUpstreamRoostHistory, readMobileRoostSnapshot } from './upstream-roost-history.ts'; export { sealPayload, openPayload } from './machine-rpc.ts'; export { registerSessions } from './handlers/sessions.ts';",
      resolveDir: new URL(
        '../../../packages/cloud-runtime/src/runtime/',
        import.meta.url,
      ).pathname,
      loader: 'ts',
    },
    bundle: true,
    format: 'esm',
    platform: 'browser',
    write: false,
    plugins: [
      {
        name: 'stream',
        setup(b) {
          // Fixtures and runtime must share one WASM instance: passing a Loro
          // container between independently bundled instances corrupts pointers.
          b.onResolve({ filter: /^loro-crdt\/base64$/ }, () => ({
            path: pathToFileURL(
              createRequire(import.meta.url).resolve('loro-crdt/base64'),
            ).href,
            external: true,
          }));
          b.onResolve({ filter: /^@loro-dev\/streams-client$/ }, (args) => {
            if (args.namespace === 'streams-proxy') {
              return { path: realStreamsClientHref, external: true };
            }
            return {
              path: 'streams-proxy',
              namespace: 'streams-proxy',
            };
          });
          b.onLoad({ filter: /.*/, namespace: 'streams-proxy' }, () => ({
            contents: `
              export * from '@loro-dev/streams-client';
              import { StreamsClient as RealStreamsClient } from '@loro-dev/streams-client';
              export class StreamsClient {
                constructor(a) {
                  if (a && typeof a.url === 'string' && decodeURIComponent(a.url).includes(':sh:')) {
                    return new RealStreamsClient(a);
                  }
                  return new globalThis.__sessionClient(a);
                }
              }
            `,
          }));
        },
      },
    ],
  });
  return import(
    `data:text/javascript;base64,${Buffer.from(bundle.outputFiles[0].text).toString('base64')}`
  );
}

/** The projection alone, sharing the test's Loro so it can read its containers. */
export async function loadProject() {
  const bundle = await build({
    entryPoints: [
      new URL(
        '../../../packages/cloud-runtime/src/runtime/project.ts',
        import.meta.url,
      ).pathname,
    ],
    bundle: true,
    format: 'esm',
    platform: 'neutral',
    write: false,
    plugins: [
      {
        name: 'loro',
        setup(b) {
          b.onResolve({ filter: /^loro-crdt\/base64$/ }, () => ({
            path: pathToFileURL(
              createRequire(import.meta.url).resolve('loro-crdt/base64'),
            ).href,
            external: true,
          }));
        },
      },
    ],
  });
  return import(
    `data:text/javascript;base64,${Buffer.from(bundle.outputFiles[0].text).toString('base64')}`
  );
}

export function frame(bytes) {
  const result = new Uint8Array(bytes.length + 4);
  new DataView(result.buffer).setUint32(0, bytes.length, false);
  result.set(bytes, 4);
  return result;
}

export async function openTestSession({
  failAppend = () => false,
  loseAck = () => false,
  reachable = () => true,
  afterAppend,
  onAppend = async () => {},
  beforeBootstrap,
  readSession,
  readCatchup,
  markDispatch = async () => {},
  onRpc,
  onEvent = () => {},
  readyWhen = (snapshot) => snapshot.status === 'live',
  target,
  resolveTarget,
  roostServer,
  indexedDBAvailable = true,
  indexedDBFactory,
  localStorageMock,
  storageSuffix,
  seedServer = () => {},
  catchupServer,
  /** Bytes of the workspace settings Flock (`w1:wf:workspace`), e.g. Agent Role rows. */
  settings,
} = {}) {
  const previousIndexedDB = globalThis.indexedDB;
  const previousIDBKeyRange = globalThis.IDBKeyRange;
  const previousFetch = globalThis.fetch;
  const previousWebSocket = globalThis.WebSocket;
  const previousLocalStorage = Object.getOwnPropertyDescriptor(
    globalThis,
    'localStorage',
  );
  const previousNavigator = Object.getOwnPropertyDescriptor(
    globalThis,
    'navigator',
  );
  const locks = new Map();
  Object.defineProperty(globalThis, 'navigator', {
    configurable: true,
    value: {
      locks: {
        request(name, { signal }, work) {
          const previous = locks.get(name) ?? Promise.resolve();
          let granted = false;
          const current = previous
            .catch(() => {})
            .then(() => {
              signal?.throwIfAborted();
              granted = true;
              return work();
            });
          locks.set(name, current);
          return new Promise((resolve, reject) => {
            const abort = () => {
              if (!granted)
                reject(new DOMException('Lock request aborted', 'AbortError'));
            };
            signal?.addEventListener('abort', abort, { once: true });
            current
              .then(resolve, reject)
              .finally(() => signal?.removeEventListener('abort', abort));
          });
        },
      },
    },
  });
  Object.defineProperty(globalThis, 'localStorage', {
    configurable: true,
    value: localStorageMock ?? createMemoryLocalStorage(),
  });
  globalThis.indexedDB = indexedDBAvailable
    ? (indexedDBFactory ?? new IDBFactory())
    : {
        open() {
          const error = new Error('IndexedDB unavailable');
          error.stack = undefined;
          throw error;
        },
      };
  globalThis.IDBKeyRange = IDBKeyRange;
  const isRoost =
    Boolean(roostServer) ||
    target?.backend === 'roost' ||
    resolveTarget?.()?.backend === 'roost';
  const activeRoostServer = isRoost
    ? (roostServer ?? createMockRoostStreamsServer())
    : undefined;
  if (activeRoostServer) {
    globalThis.fetch = activeRoostServer.fetch;
    globalThis.WebSocket = undefined;
  }
  const server = new LoroDoc();
  seedServer(server);
  const ok = (result) => ({ ok: true, result });
  let sessionRead;
  let catchupUpdate;
  let offset = 1;
  const appends = [];
  const producers = [];
  const probes = [];
  const reads = [];
  const replies = new Map();
  globalThis.__sessionClient = class {
    constructor({ url }) {
      this.url = decodeURIComponent(url);
    }
    async bootstrap() {
      if (beforeBootstrap) await beforeBootstrap(this.url);
      if (this.url.includes(':wf:') && settings)
        return ok({
          snapshotOffset: '1',
          nextOffset: '1',
          upToDate: true,
          snapshot: { body: settings() },
          updates: [],
        });
      const snapshot = server.export({ mode: 'snapshot' });
      if (catchupServer) {
        const version = server.version();
        catchupServer(server);
        catchupUpdate = server.export({ mode: 'update', from: version });
      }
      return ok({
        snapshotOffset: '1',
        nextOffset: '1',
        upToDate: !catchupUpdate,
        snapshot: { body: snapshot },
        updates: [],
      });
    }
    async readOnce(options = {}) {
      const { signal } = options;
      if (this.url.includes(':rpc:res:')) {
        const request = replies.get(this.url.split('/ds/lody/')[1]);
        if (!request) throw new Error('RPC reply stream has no request');
        if (!onRpc && request.method !== 'session/dispatch-turn')
          throw new Error(`Unexpected fixture RPC: ${request.method}`);
        // Routine dispatch gets an ACK. Tests for other machine behavior supply onRpc.
        const result = onRpc
          ? await onRpc(request, runtime, signal)
          : { result: { accepted: true } };
        return ok({
          nextOffset: '1',
          upToDate: true,
          closed: false,
          payload: {
            body: new TextEncoder().encode(
              JSON.stringify({ id: request.id, ...result }),
            ),
          },
        });
      }
      if (this.url.includes(':wf:') && settings) {
        return ok({
          nextOffset: options.offset ?? '1',
          upToDate: true,
          closed: false,
        });
      }
      if (catchupUpdate) {
        const bytes = catchupUpdate;
        catchupUpdate = undefined;
        return ok({
          nextOffset: '2',
          upToDate: true,
          closed: false,
          payload: { body: frame(bytes) },
        });
      }
      if (readSession && this.url.endsWith(':s:s1'))
        return readSession(options);
      reads.push(this.url);
      if (!options.live && this.url.endsWith(':s:s1') && reachable(this.url)) {
        if (beforeBootstrap) await beforeBootstrap(this.url);
        if (readCatchup) {
          const custom = await readCatchup(options, server);
          if (custom !== undefined) return custom;
        }
        if (catchupServer) catchupServer(server);
        const bytes = server.export({ mode: 'snapshot' });
        return ok({
          nextOffset: String(offset),
          upToDate: true,
          closed: false,
          payload: { body: frame(bytes) },
        });
      }
      return new Promise((resolve) => {
        sessionRead = resolve;
        // A restarted read reports the failure the real client would.
        signal?.addEventListener('abort', () =>
          resolve({ ok: false, result: { code: 'network_error' } }),
        );
      });
    }
    async create() {
      return ok({});
    }
    async head() {
      probes.push(this.url);
      if (!reachable(this.url))
        return { ok: false, result: { code: 'timeout' } };
      return ok({ nextOffset: String(offset) });
    }
    async append({ part, producer }) {
      appends.push(this.url);
      producers.push(producer);
      await onAppend({ url: this.url, part, producer });
      if (failAppend(this.url))
        return { ok: false, result: { code: 'timeout' } };
      if (this.url.includes(':rpc:req:')) {
        const request = JSON.parse(part.body);
        replies.set(request.replyTo, request);
      } else if (!this.url.includes(':rpc:'))
        server.import(part.body.subarray(4));
      if (afterAppend) await afterAppend(this.url, part);
      // The write is durable; only its acknowledgement is lost.
      if (loseAck(this.url)) return { ok: false, result: { code: 'timeout' } };
      return ok({ nextOffset: String(++offset) });
    }
  };
  const runtime = await loadRuntime(storageSuffix);
  let resolveEmit;
  const events = [];
  const background = [];
  const nextEmit = (matches = () => true) =>
    new Promise((resolve) => {
      resolveEmit = (value) => {
        if (!matches(value)) return;
        resolveEmit = undefined;
        resolve(value);
      };
    });
  const ready = Promise.withResolvers();
  const emit = (e) => {
    onEvent(e);
    if (e.backgroundWork) background.push(e.backgroundWork);
    if (!e.session) return;
    const value = JSON.parse(e.session);
    events.push(value);
    if (readyWhen(value)) ready.resolve();
    if (value.status === 'live') resolveEmit?.(value);
  };
  const targetResolver = resolveTarget ?? (target ? () => target : undefined);
  const resolver =
    targetResolver &&
    Object.assign(() => {
      const value = targetResolver();
      if (value?.backend !== 'roost') return value;
      return {
        accountId: 'u1',
        protocolSupported: true,
        ...value,
      };
    }, targetResolver);
  const reopen = (historyStart, historyAnchorId) =>
    runtime.openSession(
      's1',
      'w1',
      async () => ({
        token: 'synthetic',
        gatewayBaseUrl: 'https://x.invalid',
        expiresIn: 3600,
      }),
      emit,
      markDispatch,
      true,
      resolver,
      historyStart,
      historyAnchorId,
    );
  await reopen();
  await ready.promise;
  let version = server.version();
  const pushUpdate = async () => {
    const update = server.export({ mode: 'update', from: version });
    version = server.version();
    const emitted = nextEmit();
    sessionRead(
      ok({
        nextOffset: String(++offset),
        upToDate: true,
        closed: false,
        payload: { body: frame(update) },
      }),
    );
    return emitted;
  };
  const close = () => {
    runtime.forgetSettings();
    runtime.stopSessions();
    activeRoostServer?.closeSse();
    if (previousNavigator)
      Object.defineProperty(globalThis, 'navigator', previousNavigator);
    else delete globalThis.navigator;
    if (previousLocalStorage)
      Object.defineProperty(globalThis, 'localStorage', previousLocalStorage);
    else delete globalThis.localStorage;
    delete globalThis.__sessionClient;
    globalThis.fetch = previousFetch;
    globalThis.WebSocket = previousWebSocket;
    globalThis.indexedDB = previousIndexedDB;
    globalThis.IDBKeyRange = previousIDBKeyRange;
    return runtime.suspendAllMobileRoostReplicas();
  };
  return {
    runtime,
    server,
    roostServer: activeRoostServer,
    pushUpdate,
    reopen,
    nextEmit,
    events,
    background,
    appends,
    producers,
    probes,
    reads,
    close,
  };
}
