import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import test from 'node:test';
import { fileURLToPath } from 'node:url';
import { build } from 'esbuild';
import { IDBFactory, IDBKeyRange } from 'fake-indexeddb';
import { createLoroDocAdapter } from '@loro-dev/streams-crdt/loro';
import { IndexedDBStorageAdaptor } from 'loro-repo/storage/indexeddb';
import { Flock } from '@loro-dev/flock-wasm/base64';
import { LoroDoc } from 'loro-crdt';
import { LoroDoc as Base64LoroDoc } from 'loro-crdt/base64';
import { importSnapshotIntoDoc } from '../../../../packages/cloud-runtime/src/runtime/loro-snapshot.ts';
import {
  NativeSqliteRepoStore,
  bytesToBase64,
} from '../../../../packages/cloud-runtime/src/runtime/native-sqlite-repo-store.ts';

const root = new URL('../../../../', import.meta.url).pathname;

/**
 * Generates two valid FastSnapshots (`r1Snap` subset of `r2Snap`) whose internal
 * Loro ChangeStore SSTable block boundaries differ for shared peers because each
 * replica persisted snapshots at different points during alternating two-peer writes.
 */
function createMismatchedSnapshotPair(DocClass = LoroDoc) {
  const peerA = new DocClass();
  peerA.setPeerId('1');
  const peerB = new DocClass();
  peerB.setPeerId('2');

  const updates = [];
  try {
    for (let round = 0; round < 6; round += 1) {
      const beforeA = peerA.oplogVersion();
      try {
        const textA = peerA.getText('t');
        for (let i = 0; i < 50; i += 1)
          textA.insert(textA.length, `a${round}_${i};`);
        peerA.commit();
        const updateA = peerA.export({ mode: 'update', from: beforeA });
        updates.push(updateA);
        peerB.import(updateA);
      } finally {
        beforeA.free();
      }

      const beforeB = peerB.oplogVersion();
      try {
        const textB = peerB.getText('t');
        for (let i = 0; i < 50; i += 1)
          textB.insert(textB.length, `b${round}_${i};`);
        peerB.commit();
        const updateB = peerB.export({ mode: 'update', from: beforeB });
        updates.push(updateB);
        peerA.import(updateB);
      } finally {
        beforeB.free();
      }
    }

    let r1 = new DocClass();
    let r2 = new DocClass();
    try {
      for (let i = 0; i < 6; i += 1) {
        r1.import(updates[i]);
        if (i === 0 || i === 3 || i === 5) {
          const snap = r1.export({ mode: 'snapshot' });
          r1.free();
          r1 = DocClass.fromSnapshot(snap);
        }
      }
      const r1Snap = r1.export({ mode: 'snapshot' });

      for (let i = 0; i < updates.length; i += 1) {
        r2.import(updates[i]);
        if (i === 1 || i === 4 || i === 8 || i === 11) {
          const snap = r2.export({ mode: 'snapshot' });
          r2.free();
          r2 = DocClass.fromSnapshot(snap);
        }
      }
      const r2Snap = r2.export({ mode: 'snapshot' });
      const r2Json = r2.toJSON();
      return { r1Snap, r2Snap, r2Json };
    } finally {
      r1.free();
      r2.free();
    }
  } finally {
    peerA.free();
    peerB.free();
  }
}

test('patched streams-crdt, loro-repo IndexedDB, NativeSqliteRepoStore and importSnapshotIntoDoc merge mismatched dual-peer FastSnapshots without panicking', async () => {
  const { r1Snap, r2Snap, r2Json } = createMismatchedSnapshotPair(LoroDoc);

  // 1. Patched @loro-dev/streams-crdt createLoroDocAdapter().applySnapshot
  const streamsDoc = LoroDoc.fromSnapshot(r1Snap);
  try {
    const adapter = createLoroDocAdapter(streamsDoc);
    adapter.applySnapshot(r2Snap);
    assert.deepEqual(streamsDoc.toJSON(), r2Json);
  } finally {
    streamsDoc.free();
  }

  // 2. Patched loro-repo IndexedDBStorageAdaptor.mergeSnapshots via save()
  const prevIdb = {
    indexedDB: globalThis.indexedDB,
    IDBKeyRange: globalThis.IDBKeyRange,
  };
  globalThis.indexedDB = new IDBFactory();
  globalThis.IDBKeyRange = IDBKeyRange;
  try {
    const storage = new IndexedDBStorageAdaptor({
      dbName: `fast-snapshot-regression-${crypto.randomUUID()}`,
    });
    await storage.save({
      type: 'doc-snapshot',
      docId: 'session-dual-peer',
      snapshot: r1Snap,
    });
    await storage.save({
      type: 'doc-snapshot',
      docId: 'session-dual-peer',
      snapshot: r2Snap,
    });
    const loaded = await storage.loadDoc('session-dual-peer');
    assert.ok(loaded);
    try {
      assert.deepEqual(loaded.toJSON(), r2Json);
    } finally {
      loaded.free();
    }
    storage.close();
  } finally {
    globalThis.indexedDB = prevIdb.indexedDB;
    globalThis.IDBKeyRange = prevIdb.IDBKeyRange;
  }

  // 3. Cloud-runtime base64 LoroDoc helper & NativeSqliteRepoStore doc-snapshot merge
  const base64Pair = createMismatchedSnapshotPair(Base64LoroDoc);
  const directDoc = Base64LoroDoc.fromSnapshot(base64Pair.r1Snap);
  try {
    importSnapshotIntoDoc(directDoc, base64Pair.r2Snap);
    assert.deepEqual(directDoc.toJSON(), base64Pair.r2Json);
  } finally {
    directDoc.free();
  }

  let storedSnapshot = bytesToBase64(base64Pair.r1Snap);
  let storedDigest = 'digest-r1';
  const nativeStore = new NativeSqliteRepoStore({
    accountId: 'local:hub1',
    workspaceId: 'lw_hub1',
    callHost: async (params) => {
      if (params.operation === 'loadDoc') {
        return {
          snapshot: storedSnapshot,
          snapshotDigest: storedDigest,
          updates: [],
        };
      }
      if (params.operation === 'saveMany') {
        const snap = params.payloads.find(
          (item) => item.type === 'doc-snapshot',
        );
        assert.ok(snap && snap.type === 'doc-snapshot');
        storedSnapshot = snap.data;
        storedDigest = 'digest-r2';
        return { digests: { [`doc:${snap.docId}`]: storedDigest } };
      }
      return {};
    },
  });
  await nativeStore.storage.save({
    type: 'doc-snapshot',
    docId: 'session-dual-peer',
    snapshot: base64Pair.r2Snap,
  });
  const merged = await nativeStore.storage.loadDoc('session-dual-peer');
  assert.ok(merged);
  try {
    assert.deepEqual(merged.toJSON(), base64Pair.r2Json);
  } finally {
    merged.free();
    nativeStore.close();
  }
});

test('openWorkspaceRepo forces WebSocket off for lody-hub:// even when webSocketEnabled is true', async () => {
  const { mkdir, rm, writeFile } = await import('node:fs/promises');
  const result = await build({
    absWorkingDir: root,
    entryPoints: ['packages/cloud-runtime/src/runtime/workspace-repo.ts'],
    bundle: true,
    packages: 'external',
    format: 'esm',
    platform: 'node',
    write: false,
    define: { LODY_MOBILE_STREAMS_WS: 'true' },
  });
  const dir = `${root}node_modules/.cache/lody-ios-tests`;
  await mkdir(dir, { recursive: true });
  const file = `${dir}/workspace-repo-lan-ws-${process.pid}-${crypto.randomUUID()}.mjs`;
  await writeFile(file, result.outputFiles[0].text);
  let mod;
  try {
    mod = await import(file);
  } finally {
    await rm(file, { force: true });
  }
  const wsCalls = [];
  const prevWs = globalThis.WebSocket;
  globalThis.WebSocket = function (...args) {
    wsCalls.push(args);
    throw new Error('WebSocket must never be constructed for lody-hub:');
  };
  let session;
  try {
    session = await mod.openWorkspaceRepo({
      accountId: 'local:hub1',
      workspaceId: 'lw_hub1',
      webSocketEnabled: true,
      getGrant: async () => ({
        token: 'lan-hub',
        gatewayBaseUrl: 'lody-hub://hub1',
      }),
      nativeStorage: async (params) => {
        if (params.operation === 'captureReplica') {
          return {
            checkpoint: { generation: 1, cursorsJson: '[]' },
            updates: [],
          };
        }
        if (params.operation === 'docCursorIndexLoad') return { urls: [] };
        return {};
      },
    });
    assert.equal(session.storageBackend, 'native_sqlite');
    assert.equal(session.gatewayBaseUrl, 'lody-hub://hub1');
    assert.equal(wsCalls.length, 0);
    // StreamsTransportAdapter must not carry any WebSocket config for lody-hub:.
    assert.equal(session.transport.webSocketOptions, undefined);
    assert.equal(session.transport.options?.webSocket, undefined);
  } finally {
    await session?.destroy();
    if (prevWs === undefined) delete globalThis.WebSocket;
    else globalThis.WebSocket = prevWs;
  }
});

async function until(check, timeoutMs = 5000) {
  const deadline = Date.now() + timeoutMs;
  while (!check()) {
    if (Date.now() > deadline) assert.fail('runtime condition timed out');
    await new Promise((resolve) => setTimeout(resolve, 10));
  }
}

async function lanRuntimeHarness(
  {
    meta = new Flock('lan-guard-meta'),
    machines = new Map(),
    streams = new Map(),
    onRead,
    onAppend,
    onMachineRpc,
    active = true,
  } = {},
  t,
) {
  const events = [];
  const reads = [];
  const rpcs = [];
  const replies = new Map();
  let closed = false;
  let emitPresence;
  const metaSnapshot = meta.exportFile();

  globalThis.__lanGuardPresence = (_ws, _grant, onPresence) => {
    emitPresence = onPresence;
    return () => {};
  };
  globalThis.__lanGuardMachineRpc = async (
    workspaceId,
    machineId,
    method,
    params,
  ) => {
    rpcs.push({ workspaceId, machineId, method, params });
    if (onMachineRpc)
      return onMachineRpc({ workspaceId, machineId, method, params });
    return { result: { success: true } };
  };
  globalThis.__lanGuardClient = class {
    constructor({ url }) {
      this.stream = decodeURIComponent(url).split('/ds/lody/')[1];
    }
    async bootstrap() {
      if (closed) return new Promise(() => {});
      if (streams.has(this.stream)) {
        const entry = streams.get(this.stream);
        if (entry instanceof Uint8Array) {
          return {
            ok: true,
            result: {
              snapshotOffset: '1',
              snapshot: { body: entry },
              updates: [],
              nextOffset: '1',
              cursor: 'cursor-1',
              upToDate: true,
            },
          };
        }
        return {
          ok: true,
          result: {
            snapshotOffset: '-1',
            snapshot: null,
            updates: entry.map((body) => ({ body })),
            nextOffset: String(entry.length),
            cursor: `cursor-${entry.length}`,
            upToDate: true,
          },
        };
      }
      if (this.stream.includes(':shortcut')) {
        return { ok: false, result: { code: 'not_found' } };
      }
      if (this.stream.includes(':mf:')) {
        const machineId = this.stream.split(':mf:')[1];
        const flock = machines.get(machineId);
        if (!flock) return { ok: false, result: { code: 'not_found' } };
        return {
          ok: true,
          result: {
            snapshotOffset: '1',
            snapshot: { body: flock.exportFile() },
            updates: [],
            nextOffset: '1',
            cursor: 'cursor-1',
            upToDate: true,
          },
        };
      }
      if (this.stream.endsWith(':wf:workspace')) {
        return { ok: false, result: { code: 'not_found' } };
      }
      return {
        ok: true,
        result: {
          snapshotOffset: '7',
          snapshot: { body: metaSnapshot },
          updates: [],
          nextOffset: '7',
          cursor: 'cursor-7',
          upToDate: true,
        },
      };
    }
    async readOnce(request) {
      if (closed) return new Promise(() => {});
      const item = { ...request, stream: this.stream, at: Date.now() };
      reads.push(item);
      if (this.stream.includes(':shortcut') && !request.live) {
        const list = streams.get(this.stream);
        const start = Number(request.offset ?? 0);
        const tail = Array.isArray(list) ? list.slice(start) : [];
        const totalBytes = tail.reduce((sum, part) => sum + part.length, 0);
        let payload;
        if (totalBytes > 0) {
          const body = new Uint8Array(totalBytes);
          let pos = 0;
          for (const part of tail) {
            body.set(part, pos);
            pos += part.length;
          }
          payload = { body };
        }
        return {
          ok: true,
          result: {
            nextOffset: String(Array.isArray(list) ? list.length : start),
            cursor: `cursor-${Array.isArray(list) ? list.length : start}`,
            upToDate: true,
            closed: false,
            ...(payload ? { payload } : {}),
          },
        };
      }
      if (this.stream.endsWith(':meta') && onRead) {
        return onRead(
          item,
          reads.filter((r) => r.stream === this.stream).length,
        );
      }
      return new Promise(() => {});
    }
    async create() {
      if (this.stream.includes(':shortcut') && !streams.has(this.stream)) {
        streams.set(this.stream, []);
      }
      return { ok: true, result: {} };
    }
    async append(request) {
      if (this.stream.includes(':shortcut')) {
        const list = streams.get(this.stream);
        if (Array.isArray(list)) list.push(request.part.body);
      }
      if (onAppend) return onAppend(this.stream, request);
      return { ok: true, result: {} };
    }
  };
  const prevLocation = Object.getOwnPropertyDescriptor(globalThis, 'location');
  Object.defineProperty(globalThis, 'location', {
    configurable: true,
    value: { protocol: 'lody-hub:', origin: 'lody-hub://hub1' },
  });
  const prevBroadcast = globalThis.BroadcastChannel;
  globalThis.BroadcastChannel = undefined;
  globalThis.webkit = {
    messageHandlers: {
      dataRuntime: {
        postMessage(event) {
          if (event.type !== 'envelope') return;
          const message = JSON.parse(event.envelope);
          events.push(message);
          if (message.kind === 'request' && message.method === 'grant') {
            queueMicrotask(() =>
              receive({
                ...message,
                kind: 'result',
                payload: {
                  token: 'lan-hub',
                  gatewayBaseUrl: 'lody-hub://hub1',
                  expiresIn: 3600,
                },
              }),
            );
          } else if (message.kind === 'result' || message.kind === 'error') {
            replies.get(message.id)?.(message);
          }
        },
      },
    },
  };

  const bundle = await build({
    absWorkingDir: root,
    entryPoints: ['packages/cloud-runtime/src/runtime/index.ts'],
    bundle: true,
    format: 'esm',
    platform: 'browser',
    write: false,
    plugins: [
      {
        name: 'lan-guard-runtime',
        setup(b) {
          b.onResolve({ filter: /^loro-crdt$/ }, () =>
            b.resolve('loro-crdt/base64', {
              resolveDir: root,
              kind: 'import-statement',
            }),
          );
          b.onResolve({ filter: /^@loro-dev\/flock-wasm$/ }, () =>
            b.resolve('@loro-dev/flock-wasm/base64', {
              resolveDir: root,
              kind: 'import-statement',
            }),
          );
          b.onResolve({ filter: /\.\/workspace-repo(\.ts)?$/ }, () => ({
            path: 'workspace-repo',
            namespace: 'stub',
          }));
          b.onLoad({ filter: /^workspace-repo$/, namespace: 'stub' }, () => ({
            contents:
              'export class WorkspaceRepoStorageError extends Error {}; export const workspaceRepoErrorCode = () => "unknown"; export const isWorkspaceRepoAvailable = () => false; export const isStreamNotFoundError = () => false; export const isWorkspaceRepoStorageError = () => false; export const openWorkspaceRepo = async () => { throw new Error("stub"); };',
          }));
          b.onResolve({ filter: /^\.\/server-clock(\.ts)?$/ }, () => ({
            path: 'clock',
            namespace: 'stub',
          }));
          b.onLoad({ filter: /^clock$/, namespace: 'stub' }, () => ({
            contents:
              'export const serverClock = { now: () => Date.now(), offset: () => 0, synced: () => false, sync: async () => false };',
          }));
          b.onResolve({ filter: /^\.\/machine-presence(\.ts)?$/ }, () => ({
            path: 'presence',
            namespace: 'stub',
          }));
          b.onLoad({ filter: /^presence$/, namespace: 'stub' }, () => ({
            contents:
              'export const unknownPresence = { state: "unknown", onlineMachineIds: [] }; export const watchMachinePresence = (...args) => globalThis.__lanGuardPresence(...args);',
          }));
          b.onResolve({ filter: /^\.\/machine-rpc(\.ts)?$/ }, () => ({
            path: 'rpc',
            namespace: 'stub',
          }));
          b.onLoad({ filter: /^rpc$/, namespace: 'stub' }, () => ({
            contents:
              'export const prepareRpcReply = async () => undefined; export const sealedRpc = (...args) => globalThis.__lanGuardMachineRpc(...args); export const machineRpc = (...args) => globalThis.__lanGuardMachineRpc(...args);',
          }));
          b.onResolve({ filter: /^@loro-dev\/streams-client$/ }, () => ({
            path: 'client',
            namespace: 'stub',
          }));
          b.onLoad({ filter: /^client$/, namespace: 'stub' }, () => ({
            contents: `export * from ${JSON.stringify(fileURLToPath(import.meta.resolve('@loro-dev/streams-client')))}; export const StreamsClient = globalThis.__lanGuardClient;`,
            resolveDir: '/',
          }));
        },
      },
    ],
  });

  await import(
    `data:text/javascript;base64,${Buffer.from(bundle.outputFiles[0].text + `\n// ${crypto.randomUUID()}`).toString('base64')}`
  );
  const receive = (message) =>
    globalThis.dataRuntime.receive(JSON.stringify(message));
  let next = 0;
  const call = (method, payload = {}) => {
    const id = `req-${++next}`;
    const result = new Promise((resolve) => replies.set(id, resolve));
    receive({ v: 1, gen: 1, kind: 'request', id, method, payload });
    return result;
  };
  t.after(async () => {
    closed = true;
    await call('start', {
      workspaceId: 'lw_closed',
      userId: 'local:hub1',
      active: false,
    }).catch(() => {});
    globalThis.BroadcastChannel = prevBroadcast;
    if (prevLocation)
      Object.defineProperty(globalThis, 'location', prevLocation);
    else delete globalThis.location;
  });

  await call('hello', { protocol: 1, gen: 1 });
  await call('start', {
    workspaceId: 'lw_hub1',
    userId: 'local:hub1',
    active,
  });
  await until(() => events.some((e) => e.method === 'synced'));
  return {
    call,
    events,
    reads,
    rpcs,
    emitPresence: (value) => emitPresence?.(value),
  };
}

test('askGitState skips offline machines and queries automatically when a machine comes online', async (t) => {
  const meta = new Flock('git-gate-meta');
  meta.set(['e', 'machine-m-on'], true);
  meta.set(['m', 'machine-m-on'], { name: 'Online Mac' });
  meta.set(['e', 'machine-m-off'], true);
  meta.set(['m', 'machine-m-off'], { name: 'Offline NUC' });
  meta.commit();

  const onFlock = new Flock('mf-on');
  onFlock.set(['localProject', 'p-repo'], {
    id: 'p-repo',
    name: 'Repo',
    path: '/tmp/repo',
  });
  onFlock.set(['localProject', 'p-plain'], {
    id: 'p-plain',
    name: 'Plain',
    path: '/tmp/plain',
  });
  onFlock.commit();

  const offFlock = new Flock('mf-off');
  offFlock.set(['localProject', 'p-off'], {
    id: 'p-off',
    name: 'OffRepo',
    path: '/tmp/off',
  });
  offFlock.commit();

  const f = await lanRuntimeHarness(
    {
      meta,
      machines: new Map([
        ['m-on', onFlock],
        ['m-off', offFlock],
      ]),
      onMachineRpc({ machineId, method, params }) {
        assert.equal(method, 'local-project/git-state');
        if (machineId === 'm-on' && params.localProjectId === 'p-repo') {
          return {
            result: {
              success: true,
              state: { git: true, githubRepoFullName: 'acme/online' },
            },
          };
        }
        if (machineId === 'm-off' && params.localProjectId === 'p-off') {
          return {
            result: {
              success: true,
              state: { git: true, githubRepoFullName: 'acme/came-online' },
            },
          };
        }
        return { result: { success: true, state: { git: false } } };
      },
    },
    t,
  );

  // Wait until both machine Flocks have loaded into the catalog while presence is still unknown.
  await until(() => {
    const latest = f.events.filter((e) => e.method === 'catalog').at(-1);
    const catalog = latest ? JSON.parse(latest.payload.catalog) : undefined;
    return (catalog?.projects?.length ?? 0) >= 3;
  });
  await new Promise((resolve) => setTimeout(resolve, 100));
  assert.equal(
    f.rpcs.length,
    0,
    'no git-state RPCs should fire while machine presence is unknown',
  );

  // Only m-on is online: m-on projects are queried once; m-off gets 0 RPCs.
  f.emitPresence({ state: 'live', onlineMachineIds: ['m-on'] });
  await until(() => f.rpcs.length === 2);
  assert.deepEqual(
    f.rpcs.map((r) => `${r.machineId}:${r.params.localProjectId}`).sort(),
    ['m-on:p-plain', 'm-on:p-repo'],
  );
  await until(() => {
    const latest = f.events.filter((e) => e.method === 'catalog').at(-1);
    const catalog = latest ? JSON.parse(latest.payload.catalog) : undefined;
    return catalog?.projects?.some(
      (p) => p.id === 'm-on:local:p-repo' && p.repoFullName === 'acme/online',
    );
  });

  // Subsequent publish must not re-ask m-on's non-git folder or ask offline m-off.
  await f.call('setActive', { active: true });
  await new Promise((resolve) => setTimeout(resolve, 100));
  assert.equal(f.rpcs.length, 2);

  // Once m-off comes online, askGitState automatically queries m-off once and publishes its repo.
  f.emitPresence({ state: 'live', onlineMachineIds: ['m-on', 'm-off'] });
  await until(() => f.rpcs.length === 3);
  assert.equal(f.rpcs[2].machineId, 'm-off');
  assert.equal(f.rpcs[2].params.localProjectId, 'p-off');
  await until(() => {
    const latest = f.events.filter((e) => e.method === 'catalog').at(-1);
    const catalog = latest ? JSON.parse(latest.payload.catalog) : undefined;
    return catalog?.projects?.some(
      (p) =>
        p.id === 'm-off:local:p-off' && p.repoFullName === 'acme/came-online',
    );
  });
});

test('foreground resume retries delayed reconnect failure immediately and enters long-poll after empty catchup without 1000ms sleeps', async (t) => {
  let failStalePoll;
  let resolveCatchup;
  const metaReads = [];
  const f = await lanRuntimeHarness(
    {
      active: false,
      onRead(request, n) {
        metaReads.push(request);
        if (n === 1) {
          return new Promise((resolve) => {
            failStalePoll = () =>
              resolve({ ok: false, result: { code: 'network_error' } });
          });
        }
        if (n === 2) {
          return new Promise((resolve) => {
            resolveCatchup = () =>
              resolve({
                ok: true,
                result: {
                  nextOffset: '8',
                  cursor: 'cursor-8',
                  upToDate: true,
                  closed: false,
                },
              });
          });
        }
        return new Promise(() => {});
      },
    },
    t,
  );

  await until(() => metaReads.length === 1);
  assert.equal(metaReads[0].live, 'long-poll');

  // Simulate DataRuntime.resumeFromBackground(): SetActive(true) arrives before WebKit delivers the failure.
  await f.call('setActive', { active: true });
  const resumeFailedAt = Date.now();
  failStalePoll();
  await until(() => metaReads.length === 2);
  const retryElapsed = metaReads[1].at - resumeFailedAt;
  assert.equal(metaReads[1].live, undefined);
  assert.ok(
    retryElapsed < 400,
    `expected immediate catchup retry after foreground resume, got ${retryElapsed}ms`,
  );

  // Empty catchup response (!livePoll) must transition immediately into live long-poll without a 1000ms sleep.
  const catchupResolvedAt = Date.now();
  resolveCatchup();
  await until(() => metaReads.length === 3);
  const longPollElapsed = metaReads[2].at - catchupResolvedAt;
  assert.equal(metaReads[2].live, 'long-poll');
  assert.ok(
    longPollElapsed < 400,
    `expected immediate long-poll after empty catchup, got ${longPollElapsed}ms`,
  );
});

test('Prompt Shortcuts save, list in slash mentions, and expand on sendTurn under lody-hub:', async (t) => {
  const meta = new Flock('lan-shortcut-meta');
  meta.set(['e', 'machine-m1'], true);
  meta.set(['m', 'machine-m1'], { name: 'Mini' });
  meta.set(['e', 'session-s1'], true);
  meta.set(['m', 'session-s1'], {
    machineId: 'm1',
    userId: 'local:hub1',
    cliType: 'builtin',
    agentType: 'codex',
    title: 'LAN Chat',
  });
  meta.commit();

  const sessionHistory = new Base64LoroDoc();
  const appendedHistory = [];
  const streams = new Map([
    ['lw_hub1:s:s1', sessionHistory.export({ mode: 'snapshot' })],
  ]);

  const f = await lanRuntimeHarness(
    {
      meta,
      machines: new Map([['m1', new Flock('mf-m1')]]),
      streams,
      onAppend(stream, request) {
        if (stream === 'lw_hub1:s:s1') {
          const checkDoc = new Base64LoroDoc();
          checkDoc.import(request.part.body.subarray(4));
          appendedHistory.push(checkDoc.toJSON());
          checkDoc.free();
        }
        return { ok: true, result: {} };
      },
      onMachineRpc({ method }) {
        if (method === 'session/dispatch-turn') {
          return { result: { accepted: true } };
        }
        return { result: { success: true } };
      },
    },
    t,
  );

  await until(() =>
    f.events.some(
      (e) =>
        e.method === 'agentProvidersChanged' && e.payload.machineId === 'm1',
    ),
  );

  // Settings CRUD: save a Prompt Shortcut to workspace streams under lody-hub:.
  const savedReply = await f.call('promptShortcuts', {
    workspaceId: 'lw_hub1',
    userId: 'local:hub1',
    action: 'save',
    entry: null,
    bodyDocId: 'body-review',
    value: {
      v: 1,
      id: 'sc-review',
      workspaceId: 'lw_hub1',
      ownerUserId: 'local:hub1',
      name: 'Code Review',
      slug: 'review',
      prompt: 'Please review the diff carefully',
      scope: {},
      mentions: [],
      revision: 'rev-1',
      createdAt: 1,
      updatedAt: 1,
    },
  });
  assert.equal(savedReply.kind, 'result', JSON.stringify(savedReply));
  assert.ok(streams.has('lw_hub1:shortcut-index'));
  assert.ok(streams.has('lw_hub1:shortcut:body-review'));

  // Slash command mentions must include the LAN workspace Prompt Shortcut under lody-hub:.
  const mentionsReply = await f.call('mentionCatalog', {
    workspaceId: 'lw_hub1',
    userId: 'local:hub1',
    sessionId: 's1',
    machineId: 'm1',
    category: 'cmd',
  });
  assert.equal(mentionsReply.kind, 'result', JSON.stringify(mentionsReply));
  assert.ok(
    mentionsReply.payload.items.some(
      (item) =>
        item.name === '/shortcut:review' && item.subtitle === 'Code Review',
    ),
    `expected /shortcut:review in LAN cmd mentions, got ${JSON.stringify(mentionsReply.payload.items)}`,
  );

  // Sending /shortcut:review under lody-hub: must expand into the shortcut prompt body.
  await f.call('openSession', { sessionId: 's1' });
  await until(() =>
    f.events.some(
      (e) =>
        e.method === 'session' &&
        e.payload.sessionId === 's1' &&
        JSON.parse(e.payload.session).status === 'live',
    ),
  );
  const sendReply = await f.call('sendTurn', {
    sessionId: 's1',
    machineId: 'm1',
    userId: 'local:hub1',
    cliType: 'builtin',
    agentType: 'codex',
    text: '/shortcut:review',
    billingEntitlement: null,
  });
  assert.equal(sendReply.kind, 'result', JSON.stringify(sendReply));
  assert.equal(sendReply.payload.state, 'accepted');
  assert.equal(appendedHistory.length, 1);
  assert.equal(
    appendedHistory[0].history[0].items[0].text,
    'Please review the diff carefully',
  );
});

test('askGitState retries automatically after mid-flight timeout when the machine reconnects', async (t) => {
  const meta = new Flock('git-retry-meta');
  meta.set(['e', 'machine-m1'], true);
  meta.set(['m', 'machine-m1'], { name: 'Flaky Mac' });
  meta.commit();

  const m1Flock = new Flock('mf-m1');
  m1Flock.set(['localProject', 'p-retry'], {
    id: 'p-retry',
    name: 'RetryRepo',
    path: '/tmp/retry',
  });
  m1Flock.commit();

  let rpcAttempt = 0;
  const f = await lanRuntimeHarness(
    {
      meta,
      machines: new Map([['m1', m1Flock]]),
      onMachineRpc({ machineId, method, params }) {
        assert.equal(method, 'local-project/git-state');
        assert.equal(machineId, 'm1');
        assert.equal(params.localProjectId, 'p-retry');
        rpcAttempt += 1;
        if (rpcAttempt === 1) {
          return Promise.reject(new Error('timeout'));
        }
        return {
          result: {
            success: true,
            state: { git: true, githubRepoFullName: 'acme/recovered' },
          },
        };
      },
    },
    t,
  );

  await until(() => {
    const latest = f.events.filter((e) => e.method === 'catalog').at(-1);
    const catalog = latest ? JSON.parse(latest.payload.catalog) : undefined;
    return catalog?.projects?.some((p) => p.id === 'm1:local:p-retry');
  });

  // Machine comes online: first git-state RPC times out.
  f.emitPresence({ state: 'live', onlineMachineIds: ['m1'] });
  await until(() => rpcAttempt === 1);
  await new Promise((resolve) => setTimeout(resolve, 100));

  // While continuously online within cooldown, publish must not hammer the machine.
  await f.call('setActive', { active: true });
  await new Promise((resolve) => setTimeout(resolve, 100));
  assert.equal(rpcAttempt, 1, 'failure cooldown must avoid tight retry loops');

  // Machine goes offline then reconnects: cooldown clears and git-state retries automatically.
  f.emitPresence({ state: 'live', onlineMachineIds: [] });
  f.emitPresence({ state: 'live', onlineMachineIds: ['m1'] });
  await until(() => rpcAttempt === 2);
  await until(() => {
    const latest = f.events.filter((e) => e.method === 'catalog').at(-1);
    const catalog = latest ? JSON.parse(latest.payload.catalog) : undefined;
    return catalog?.projects?.some(
      (p) => p.id === 'm1:local:p-retry' && p.repoFullName === 'acme/recovered',
    );
  });

  // Confirmed success enters resolved state: later bounce must not re-query.
  f.emitPresence({ state: 'live', onlineMachineIds: [] });
  f.emitPresence({ state: 'live', onlineMachineIds: ['m1'] });
  await new Promise((resolve) => setTimeout(resolve, 100));
  assert.equal(rpcAttempt, 2);
});

test('askGitState automatically retries after cooldown expires while machine stays online and catalog is quiet', async (t) => {
  const meta = new Flock('git-cooldown-meta');
  meta.set(['e', 'machine-m1'], true);
  meta.set(['m', 'machine-m1'], { name: 'Quiet Mac' });
  meta.commit();

  const m1Flock = new Flock('mf-m1-quiet');
  m1Flock.set(['localProject', 'p-quiet'], {
    id: 'p-quiet',
    name: 'QuietRepo',
    path: '/tmp/quiet',
  });
  m1Flock.commit();

  const wsFlock = new Flock('ws-quiet');
  wsFlock.commit();

  let rpcAttempt = 0;
  let clockOffset = 0;
  const realNow = Date.now;
  t.mock.method(Date, 'now', () => realNow() + clockOffset);

  const origSetTimeout = globalThis.setTimeout;
  const origClearTimeout = globalThis.clearTimeout;
  let captureRetryTimer = false;
  const capturedRetryTimers = [];
  t.mock.method(globalThis, 'setTimeout', (fn, ms, ...rest) => {
    const handle = origSetTimeout(fn, ms, ...rest);
    if (captureRetryTimer && typeof ms === 'number' && ms >= 25_000) {
      handle.unref?.();
      capturedRetryTimers.push({ handle, fn, ms });
    }
    return handle;
  });

  const f = await lanRuntimeHarness(
    {
      meta,
      machines: new Map([['m1', m1Flock]]),
      streams: new Map([['lw_hub1:wf:workspace', wsFlock.exportFile()]]),
      onMachineRpc({ machineId, method, params }) {
        assert.equal(method, 'local-project/git-state');
        assert.equal(machineId, 'm1');
        assert.equal(params.localProjectId, 'p-quiet');
        rpcAttempt += 1;
        if (rpcAttempt === 1) {
          return Promise.reject(new Error('timeout'));
        }
        return {
          result: {
            success: true,
            state: {
              git: true,
              githubRepoFullName: 'acme/cooldown-recovered',
            },
          },
        };
      },
    },
    t,
  );

  await until(() => {
    const latest = f.events.filter((e) => e.method === 'catalog').at(-1);
    const catalog = latest ? JSON.parse(latest.payload.catalog) : undefined;
    return catalog?.projects?.some((p) => p.id === 'm1:local:p-quiet');
  });

  // Machine stays continuously online; first git-state RPC fails and schedules cooldown retry.
  captureRetryTimer = true;
  f.emitPresence({ state: 'live', onlineMachineIds: ['m1'] });
  await until(() => rpcAttempt === 1 && capturedRetryTimers.length === 1);
  assert.ok(
    capturedRetryTimers[0].ms >= 29_000 && capturedRetryTimers[0].ms <= 30_000,
    `expected ~30s cooldown timer, got ${capturedRetryTimers[0].ms}ms`,
  );

  // Mid-cooldown: no retry fires while machine remains online and catalog stays quiet.
  clockOffset += 15_000;
  await new Promise((resolve) => origSetTimeout(resolve, 100));
  assert.equal(rpcAttempt, 1);

  // Cooldown expires with zero presence changes and zero catalog updates:
  // the scheduled retry timer automatically triggers the second git-state RPC.
  clockOffset += 16_000;
  const retryTimer = capturedRetryTimers[0];
  origClearTimeout(retryTimer.handle);
  retryTimer.fn();

  await until(() => rpcAttempt === 2);
  await until(() => {
    const latest = f.events.filter((e) => e.method === 'catalog').at(-1);
    const catalog = latest ? JSON.parse(latest.payload.catalog) : undefined;
    return catalog?.projects?.some(
      (p) =>
        p.id === 'm1:local:p-quiet' &&
        p.repoFullName === 'acme/cooldown-recovered',
    );
  });
  assert.equal(rpcAttempt, 2);
});
