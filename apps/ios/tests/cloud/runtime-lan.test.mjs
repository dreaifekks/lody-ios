import assert from 'node:assert/strict';
import test from 'node:test';
import { fileURLToPath } from 'node:url';
import { build } from 'esbuild';
import { Flock } from '@loro-dev/flock-wasm/base64';
import { LoroDoc } from 'loro-crdt/base64';

const settle = () => new Promise((resolve) => setImmediate(resolve));
async function until(check) {
  const deadline = Date.now() + 5000;
  while (!check()) {
    if (Date.now() > deadline) assert.fail('runtime condition timed out');
    await new Promise((resolve) => setTimeout(resolve, 10));
  }
}
const ok = (result) => ({ ok: true, result });
const failure = (code) => ({ ok: false, result: { code } });
async function harness(
  {
    meta = new Flock('catalog'),
    history = new LoroDoc(),
    machine = new Flock('machine'),
    onHead,
    onBootstrap,
    onRead,
    onAppend,
    mockRepo,
    waitSynced = true,
  } = {},
  t,
) {
  const events = [],
    reads = [],
    bootstraps = [],
    appends = [],
    replies = new Map();
  let closed = false;
  const snapshot = meta.exportFile();
  globalThis.__lanRuntimeRepo = mockRepo;
  globalThis.__lanRuntimeClient = class {
    constructor({ url }) {
      this.stream = decodeURIComponent(url).split('/ds/lody/')[1];
    }
    async head() {
      if (closed) return new Promise(() => {});
      if (onHead) return onHead(this.stream);
      return failure('not_found');
    }
    async bootstrap() {
      if (closed) return new Promise(() => {});
      bootstraps.push(this.stream);
      if (onBootstrap) {
        const custom = await onBootstrap(
          this.stream,
          bootstraps.filter((s) => s === this.stream).length,
        );
        if (custom) return custom;
      }
      let body = snapshot;
      if (this.stream.includes(':s:'))
        body = history.export({ mode: 'snapshot' });
      else if (this.stream.includes(':mf:')) body = machine.exportFile();
      return ok({
        snapshotOffset: '7',
        snapshot: { body },
        updates: [],
        nextOffset: '7',
        cursor: 'cursor-7',
        upToDate: true,
      });
    }
    async readOnce(request) {
      if (closed) return new Promise(() => {});
      const item = { ...request, stream: this.stream };
      reads.push(item);
      if (this.stream.endsWith(':meta') && onRead)
        return onRead(
          item,
          reads.filter((r) => r.stream === this.stream).length,
        );
      return new Promise(() => {});
    }
    async create() {
      return ok({});
    }
    async append(request) {
      appends.push(request);
      return onAppend ? onAppend(request) : ok({});
    }
  };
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
                  token: 'fixture',
                  gatewayBaseUrl: 'https://example.invalid',
                  expiresIn: 3600,
                },
              }),
            );
          } else if (message.kind === 'result' || message.kind === 'error')
            replies.get(message.id)?.(message);
        },
      },
    },
  };
  const bundle = await build({
    entryPoints: ['packages/cloud-runtime/src/runtime/index.ts'],
    bundle: true,
    format: 'esm',
    platform: 'browser',
    write: false,
    plugins: [
      {
        name: 'offline-streams',
        setup(b) {
          b.onResolve({ filter: /^loro-crdt$/ }, () =>
            b.resolve('loro-crdt/base64', {
              resolveDir: process.cwd(),
              kind: 'import-statement',
            }),
          );
          b.onResolve({ filter: /^@loro-dev\/flock-wasm$/ }, () =>
            b.resolve('@loro-dev/flock-wasm/base64', {
              resolveDir: process.cwd(),
              kind: 'import-statement',
            }),
          );
          b.onResolve({ filter: /\.\/workspace-repo(\.ts)?$/ }, () => ({
            path: 'workspace-repo',
            namespace: 'workspace-repo-stub',
          }));
          b.onLoad({ filter: /.*/, namespace: 'workspace-repo-stub' }, () => ({
            contents:
              'export class WorkspaceRepoStorageError extends Error {}; export const workspaceRepoErrorCode = () => "unknown"; export const isWorkspaceRepoAvailable = () => Boolean(globalThis.__lanRuntimeRepo); export const isStreamNotFoundError = () => false; export const isWorkspaceRepoStorageError = () => false; export const openWorkspaceRepo = async () => { if (!globalThis.__lanRuntimeRepo) throw new Error("stub"); return globalThis.__lanRuntimeRepo; };',
          }));
          b.onResolve({ filter: /^\.\/server-clock\.ts$/ }, () => ({
            path: 'clock',
            namespace: 'clock-fixture',
          }));
          b.onLoad({ filter: /.*/, namespace: 'clock-fixture' }, () => ({
            contents:
              'export const serverClock = { now: () => Date.now(), offset: () => 0, synced: () => false, sync: async () => false };',
          }));
          b.onResolve({ filter: /^@loro-dev\/streams-crdt\/loro$/ }, () => ({
            path: 'presence',
            namespace: 'presence-fixture',
          }));
          b.onLoad({ filter: /.*/, namespace: 'presence-fixture' }, () => ({
            contents:
              'export const EphemeralStoreAdaptor = s => s; export class EphemeralStreamCrdt { join() { throw new Error("presence must stay offline"); } }',
          }));
          b.onResolve({ filter: /^@loro-dev\/streams-client$/ }, () => ({
            path: 'client',
            namespace: 'fixture',
          }));
          b.onLoad({ filter: /.*/, namespace: 'fixture' }, () => ({
            contents: `export * from ${JSON.stringify(fileURLToPath(import.meta.resolve('@loro-dev/streams-client')))}; export const StreamsClient = globalThis.__lanRuntimeClient;`,
            resolveDir: '/',
          }));
        },
      },
    ],
  });
  const previousBroadcastChannel = globalThis.BroadcastChannel;
  globalThis.BroadcastChannel = undefined;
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
  t?.after(async () => {
    closed = true;
    delete globalThis.__lanRuntimeRepo;
    await call('start', {
      workspaceId: 'closed',
      userId: 'local:hub',
      active: false,
    }).catch(() => {});
    globalThis.BroadcastChannel = previousBroadcastChannel;
  });
  await call('hello', { protocol: 1, gen: 1 });
  await call('start', {
    workspaceId: 'w',
    userId: 'local:hub',
    active: false,
    ...(mockRepo ? { nativeRepoStorage: true } : {}),
  });
  if (waitSynced) await until(() => events.some((e) => e.method === 'synced'));
  return { call, events, reads, bootstraps, appends };
}

test('catalog transport failures keep the replica and cursor, leave live after grace, and resume without bootstrap', async (t) => {
  let second, third;
  let now = Date.now();
  t.mock.method(Date, 'now', () => now);
  const f = await harness(
    {
      onRead(request, n) {
        if (n === 1) return failure('network_error');
        if (n === 2)
          return new Promise((resolve) => {
            second = resolve;
          });
        if (n === 3)
          return new Promise((resolve) => {
            third = resolve;
          });
        return new Promise(() => {});
      },
    },
    t,
  );
  await until(() => second);
  assert.equal(f.events.filter((e) => e.method === 'syncError').length, 0);
  now += 16000;
  second(failure('timeout'));
  await until(() => f.events.some((e) => e.method === 'syncError'));
  await until(() => third);
  const previousSynced = f.events.filter((e) => e.method === 'synced').length;
  third(
    ok({ nextOffset: '8', cursor: 'cursor-8', upToDate: true, closed: false }),
  );
  await until(
    () => f.events.filter((e) => e.method === 'synced').length > previousSynced,
  );
  assert.deepEqual(
    f.bootstraps.filter((stream) => stream === 'w:meta'),
    ['w:meta'],
  );
  assert.deepEqual(
    f.reads
      .filter((r) => r.stream === 'w:meta')
      .slice(0, 3)
      .map((r) => [r.offset, r.cursor]),
    Array(3).fill(['7', 'cursor-7']),
  );
  assert.deepEqual(
    [
      f.reads.filter((r) => r.stream === 'w:meta').at(-1).offset,
      f.reads.filter((r) => r.stream === 'w:meta').at(-1).cursor,
    ],
    ['8', 'cursor-8'],
  );
  assert.equal(f.appends.length, 0);
});

test('server clock targets the LAN hub origin under lody-hub: instead of Cloud', async () => {
  const { serverTimeOrigin } =
    await import('../../../../packages/cloud-runtime/src/runtime/server-clock.ts');
  assert.equal(
    serverTimeOrigin('lody-hub:', 'lody-hub://hub123'),
    'lody-hub://hub123',
  );
  assert.equal(
    serverTimeOrigin('https:', 'https://lody.ai'),
    'https://api.lody.ai',
  );
});

test('a thrown catalog transport error keeps the same cursor; a gone cursor bootstraps instead', async (t) => {
  let recover;
  const f = await harness(
    {
      onRead(_request, n) {
        if (n === 1) throw new Error('connection closed');
        if (n === 2) return failure('gone');
        recover = true;
        return new Promise(() => {});
      },
    },
    t,
  );
  await until(() => recover);
  assert.deepEqual(
    f.bootstraps.filter((stream) => stream === 'w:meta'),
    ['w:meta', 'w:meta'],
  );
  assert.deepEqual(
    f.reads.filter((r) => r.stream === 'w:meta').map((r) => r.cursor),
    ['cursor-7', 'cursor-7', 'cursor-7'],
  );
});

test('a live catalog crossing 16 MiB retains its display and reports non-live until a fresh snapshot catches up', async (t) => {
  let restart;
  const f = await harness(
    {
      onRead(_request, n) {
        if (n === 1)
          return ok({
            payload: { body: new Uint8Array(16 * 1024 * 1024 + 1) },
            nextOffset: '8',
            upToDate: true,
          });
        restart = true;
        return new Promise(() => {});
      },
    },
    t,
  );
  await until(() => restart);
  assert.equal(f.events.filter((e) => e.method === 'catalog').length, 1);
  const error = f.events.findIndex(
    (e) => e.method === 'syncError' && e.payload.reason === 'catalog_limit',
  );
  assert.ok(error >= 0);
  assert.ok(
    f.events
      .slice(error + 1)
      .some(
        (e) => e.method === 'diagnostic' && e.payload.stage === 'bootstrap',
      ),
  );
  assert.deepEqual(
    f.bootstraps.filter((stream) => stream === 'w:meta'),
    ['w:meta', 'w:meta'],
  );
});

test('typed confirmation repairs a seen turn pointer only after ACK and appends a producer tuple', async (t) => {
  const meta = new Flock('meta-pointer');
  meta.set(['e', 'session-s'], true);
  meta.set(['m', 'session-s'], { machineId: 'm', userId: 'local:hub' });
  meta.commit();
  const history = new LoroDoc();
  history
    .getList('history')
    .push({ id: 't', role: 'user', status: 'seen', items: [] });
  history.commit();
  const pending = [];
  const f = await harness(
    {
      meta,
      history,
      onAppend(request) {
        assert.ok(request.producer.producerId);
        assert.deepEqual(
          [request.producer.epoch, request.producer.seq],
          [0, 0],
        );
        const copy = new Flock(`candidate-${pending.length}`);
        copy.importFile(meta.exportFile());
        copy.importJson(
          JSON.parse(new TextDecoder().decode(request.part.body.subarray(4))),
        );
        assert.equal(copy.get(['m', 'session-s', 'latestUserMsgId']), 't');
        return new Promise((resolve) => pending.push(resolve));
      },
    },
    t,
  );
  await f.call('ensureSession', { sessionId: 's' });
  const first = f.call('confirmSessionTurn', { sessionId: 's', id: 't' });
  await until(() => pending.length === 1);
  // While the first pointer append is unacknowledged, live meta still lacks the
  // pointer, so a second confirmation also queues a pointer append.
  const second = f.call('confirmSessionTurn', { sessionId: 's', id: 't' });
  await settle();
  pending.shift()(failure('timeout'));
  assert.equal((await first).kind, 'error');
  await until(() => pending.length === 1);
  pending.shift()(ok({}));
  assert.deepEqual((await second).payload, {
    state: 'seen',
    delivery: 'uploaded',
  });
  assert.deepEqual(
    (await f.call('confirmSessionTurn', { sessionId: 's', id: 't' })).payload,
    { state: 'seen', delivery: 'uploaded' },
  );
  assert.equal(f.appends.length, 2);
  const absent = (
    await f.call('confirmSessionTurn', { sessionId: 's', id: 'absent' })
  ).payload;
  assert.equal(absent.state, 'absent');
  assert.match(absent.retryId, /^[0-9a-f-]{36}$/);
  assert.deepEqual(
    (
      await f.call('confirmSessionCreation', {
        workspaceId: 'w',
        sessionId: 's',
      })
    ).payload,
    { state: 'seen' },
  );
});

test('creation confirmation waits for a read issued after the uncertain attempt ended', async (t) => {
  const meta = new Flock('creation-meta'),
    machine = new Flock('creation-machine');
  meta.set(['e', 'machine-m'], true);
  meta.set(['m', 'machine-m'], { name: 'Fixture' });
  meta.commit();
  machine.set(['agentConfig', 'a'], {
    id: 'a',
    machineId: 'm',
    name: 'Agent',
    cliType: 'builtin',
    agentType: 'codex',
  });
  machine.commit();
  const livePolls = [];
  const confirmReads = [];
  const f = await harness(
    {
      meta,
      machine,
      onRead(request) {
        return new Promise((resolve) => {
          if (request.live === 'long-poll') livePolls.push(resolve);
          else confirmReads.push(resolve);
        });
      },
      onAppend: () => failure('timeout'),
    },
    t,
  );
  await until(() =>
    f.events.some(
      (e) =>
        e.method === 'agentProvidersChanged' && e.payload.machineId === 'm',
    ),
  );
  await until(() => livePolls.length === 1);
  const sessionId = crypto.randomUUID();
  const args = {
    workspaceId: 'w',
    sessionId,
    machineId: 'm',
    agentConfigId: 'a',
    userId: 'local:hub',
    title: 'Fixture',
    billingEntitlement: null,
  };
  assert.equal((await f.call('createSession', args)).payload.state, 'unknown');
  const confirm = () =>
    f.call('confirmSessionCreation', { workspaceId: 'w', sessionId });

  // Two concurrent confirmation calls for the same sessionId coalesce into one
  // active non-live catch-up read.
  const firstConfirm = confirm();
  const secondConfirm = confirm();
  await until(() => confirmReads.length === 1);
  let settledEarly = false;
  void firstConfirm.then(() => {
    settledEarly = true;
  });

  // Resolving the delayed pre-attempt long-poll must never prove absence.
  const synced = f.events.filter((e) => e.method === 'synced').length;
  livePolls[0](ok({ nextOffset: '8', cursor: 'cursor-8', upToDate: true }));
  await until(
    () =>
      livePolls.length === 2 &&
      f.events.filter((e) => e.method === 'synced').length > synced,
  );
  await settle();
  assert.equal(
    settledEarly,
    false,
    'the delayed old poll cannot prove absence',
  );
  assert.equal(
    confirmReads.length,
    1,
    'concurrent confirmSessionCreation calls must coalesce into one read',
  );

  // Once the post-attempt non-live confirmation read reaches upToDate, both settle to absent.
  confirmReads[0](ok({ nextOffset: '9', cursor: 'cursor-9', upToDate: true }));
  assert.deepEqual((await firstConfirm).payload, { state: 'absent' });
  assert.deepEqual((await secondConfirm).payload, { state: 'absent' });
  assert.equal(
    (await f.call('createSession', args)).payload.state,
    'unknown',
    'proved absence releases the attempted creation ID',
  );
  assert.equal(f.appends.length, 2);
});

test('native repo creation confirmation resolves quiet catalogs via syncMetaOnce and ignores debounced pre-attempt publishes', async (t) => {
  const meta = new Flock('repo-creation-meta');
  const machine = new Flock('repo-creation-machine');
  const wsFlock = new Flock('repo-creation-ws');
  meta.set(['e', 'machine-m'], true);
  meta.set(['m', 'machine-m'], { name: 'Fixture' });
  meta.commit();
  machine.set(['agentConfig', 'a'], {
    id: 'a',
    machineId: 'm',
    name: 'Agent',
    cliType: 'builtin',
    agentType: 'codex',
  });
  machine.commit();

  const syncMetaGates = [];
  const makeSubscription = () => ({
    status: 'joined',
    onStatusChange(cb) {
      cb('joined');
      return () => {};
    },
    async waitFor() {
      return { status: 'complete' };
    },
    unsubscribe() {},
  });
  const mockRepo = {
    accountId: 'local:hub',
    workspaceId: 'w',
    gatewayBaseUrl: 'https://example.invalid',
    storageBackend: 'native_sqlite',
    repo: { getMeta: () => meta },
    destroyed: () => false,
    getRoomFailure: () => undefined,
    clearRoomFailure: () => {},
    async joinMeta() {
      return { flock: meta, subscription: makeSubscription() };
    },
    async syncMetaOnce() {
      const result = await new Promise((resolve) => {
        syncMetaGates.push(resolve);
      });
      return { flock: meta, result };
    },
    async joinFlock(streamId) {
      const flock = streamId.endsWith(':wf:workspace') ? wsFlock : machine;
      return { flock, subscription: makeSubscription() };
    },
    async destroy() {},
  };

  const f = await harness(
    {
      meta,
      machine,
      mockRepo,
      onAppend: () => failure('timeout'),
    },
    t,
  );
  await until(() =>
    f.events.some(
      (e) =>
        e.method === 'agentProvidersChanged' && e.payload.machineId === 'm',
    ),
  );

  // Case 1: quiet catalog (no SSE events) — concurrent confirms coalesce into
  // one syncMetaOnce call and settle cleanly to absent instead of sticking in pending.
  const quietSessionId = crypto.randomUUID();
  const quietArgs = {
    workspaceId: 'w',
    sessionId: quietSessionId,
    machineId: 'm',
    agentConfigId: 'a',
    userId: 'local:hub',
    title: 'Quiet',
    billingEntitlement: null,
  };
  assert.equal(
    (await f.call('createSession', quietArgs)).payload.state,
    'unknown',
  );
  const q1 = f.call('confirmSessionCreation', {
    workspaceId: 'w',
    sessionId: quietSessionId,
  });
  const q2 = f.call('confirmSessionCreation', {
    workspaceId: 'w',
    sessionId: quietSessionId,
  });
  await until(() => syncMetaGates.length === 1);
  syncMetaGates.shift()({ ok: true });
  assert.deepEqual((await q1).payload, { state: 'absent' });
  assert.deepEqual((await q2).payload, { state: 'absent' });

  // Case 2: unrelated meta change fires flock.subscribe right before createSession
  // ends, so its 100ms debounced publish runs AFTER createSession ended. That
  // stale debounced publish must never cause a premature absent verdict.
  const debouncedSessionId = crypto.randomUUID();
  meta.set(['m', 'machine-m', 'name'], 'Fixture Renamed Before Create');
  meta.commit();
  assert.equal(
    (
      await f.call('createSession', {
        ...quietArgs,
        sessionId: debouncedSessionId,
        title: 'Debounced',
      })
    ).payload.state,
    'unknown',
  );
  // Wait > 120ms so the 100ms debounced scheduleApply publish definitely runs first.
  await new Promise((resolve) => setTimeout(resolve, 140));

  const debouncedConfirm = f.call('confirmSessionCreation', {
    workspaceId: 'w',
    sessionId: debouncedSessionId,
  });
  let settledBeforeSync = false;
  void debouncedConfirm.then(() => {
    settledBeforeSync = true;
  });
  await until(() => syncMetaGates.length === 1);
  assert.equal(
    settledBeforeSync,
    false,
    '100ms debounced pre-attempt publish must not settle creation as absent',
  );
  // Hub actually persisted the session: syncMetaOnce imports it and confirm returns seen.
  meta.set(['e', `session-${debouncedSessionId}`], true);
  meta.set(['m', `session-${debouncedSessionId}`], {
    title: 'Debounced',
    machineId: 'm',
    agentConfigId: 'a',
    createdAt: new Date().toISOString(),
  });
  meta.commit();
  syncMetaGates.shift()({ ok: true });
  assert.deepEqual((await debouncedConfirm).payload, { state: 'seen' });
});

test('HTTP fallback retries after initial bootstrap catalog_limit and recovers once snapshot shrinks', async (t) => {
  const meta = new Flock('compact-meta');
  meta.set(['e', 'machine-m'], true);
  meta.set(['m', 'machine-m'], { name: 'Compacted' });
  meta.commit();
  const compactSnapshot = meta.exportFile();
  const oversizedSnapshot = new Uint8Array(16 * 1024 * 1024 + 1);
  let metaBootstrapCount = 0;

  const f = await harness(
    {
      meta,
      waitSynced: false,
      onBootstrap(stream) {
        if (stream !== 'w:meta') return undefined;
        metaBootstrapCount += 1;
        return ok({
          snapshotOffset: String(metaBootstrapCount),
          snapshot: {
            body:
              metaBootstrapCount === 1 ? oversizedSnapshot : compactSnapshot,
          },
          updates: [],
          nextOffset: String(metaBootstrapCount),
          cursor: `cursor-${metaBootstrapCount}`,
          upToDate: true,
        });
      },
    },
    t,
  );

  // First bootstrap hits catalog_limit and reports syncError, then backs off (2s)
  // and retries automatically once the hub serves a compacted snapshot.
  await until(() =>
    f.events.some(
      (e) => e.method === 'syncError' && e.payload.reason === 'catalog_limit',
    ),
  );
  await until(
    () =>
      metaBootstrapCount >= 2 &&
      f.events.some((e) => e.method === 'synced') &&
      f.events.some((e) => e.method === 'catalog'),
  );
  assert.equal(metaBootstrapCount, 2);
});

test('HTTP preparedBootstrap uses refresh-start sequence and cannot settle a later uncertain createSession as absent', async (t) => {
  const meta = new Flock('prepared-bootstrap-meta');
  const machine = new Flock('prepared-bootstrap-machine');
  meta.set(['e', 'machine-m'], true);
  meta.set(['m', 'machine-m'], { name: 'Fixture' });
  meta.commit();
  machine.set(['agentConfig', 'a'], {
    id: 'a',
    machineId: 'm',
    name: 'Agent',
    cliType: 'builtin',
    agentType: 'codex',
  });
  machine.commit();
  const staleSnapshot = meta.exportFile();

  const livePolls = [];
  const confirmReads = [];
  let refreshBootstrapGate;
  let metaBootstraps = 0;

  const f = await harness(
    {
      meta,
      machine,
      onHead(stream) {
        if (stream !== 'w:meta') return failure('not_found');
        return ok({ snapshotOffset: '400000', nextOffset: '400000' });
      },
      onBootstrap(stream) {
        if (stream !== 'w:meta') return undefined;
        metaBootstraps += 1;
        if (metaBootstraps === 1) {
          return ok({
            snapshotOffset: '7',
            snapshot: { body: staleSnapshot },
            updates: [],
            nextOffset: '7',
            cursor: 'cursor-7',
            upToDate: true,
          });
        }
        // Hold readCatalogRefresh's bootstrap so createSession finishes after refresh started.
        return new Promise((resolve) => {
          refreshBootstrapGate = resolve;
        });
      },
      onRead(request) {
        return new Promise((resolve) => {
          if (request.live === 'long-poll') livePolls.push(resolve);
          else confirmReads.push(resolve);
        });
      },
      onAppend: () => failure('timeout'),
    },
    t,
  );

  await until(() =>
    f.events.some(
      (e) =>
        e.method === 'agentProvidersChanged' && e.payload.machineId === 'm',
    ),
  );
  await until(() => livePolls.length === 1);

  // Trigger readCatalogRefresh on the meta watcher while live.
  livePolls[0](ok({ nextOffset: '8', cursor: 'cursor-8', upToDate: false }));
  await until(() => Boolean(refreshBootstrapGate));

  // Uncertain createSession finishes AFTER readCatalogRefresh started.
  const sessionId = crypto.randomUUID();
  const created = await f.call('createSession', {
    workspaceId: 'w',
    sessionId,
    machineId: 'm',
    agentConfigId: 'a',
    userId: 'local:hub',
    title: 'After Refresh Start',
    billingEntitlement: null,
  });
  assert.equal(created.payload.state, 'unknown');

  // Resolve readCatalogRefresh with the pre-creation snapshot (sessionId absent).
  // The watcher reuses preparedBootstrap on the next loop iteration.
  const rebootstrapCount = f.events.filter(
    (e) =>
      e.method === 'diagnostic' && e.payload.stage === 'catalog_rebootstrap',
  ).length;
  refreshBootstrapGate(
    ok({
      snapshotOffset: '400000',
      snapshot: { body: staleSnapshot },
      updates: [],
      nextOffset: '400000',
      cursor: 'cursor-400000',
      upToDate: true,
    }),
  );
  await until(
    () =>
      f.events.filter(
        (e) =>
          e.method === 'diagnostic' &&
          e.payload.stage === 'catalog_rebootstrap',
      ).length > rebootstrapCount && livePolls.length === 2,
  );

  // Reused preparedBootstrap must NOT prove absence because its refreshSeq predates createSession.
  const confirmPromise = f.call('confirmSessionCreation', {
    workspaceId: 'w',
    sessionId,
  });
  let settledEarly = false;
  void confirmPromise.then(() => {
    settledEarly = true;
  });
  await until(() => confirmReads.length === 1);
  assert.equal(
    settledEarly,
    false,
    'reused preparedBootstrap sampled before createSession ended must not return absent',
  );

  // The fresh post-attempt confirmation read delivers the session that landed on the hub.
  const delta = new Flock('hub-delta');
  delta.set(['e', `session-${sessionId}`], true);
  delta.set(['m', `session-${sessionId}`], {
    title: 'After Refresh Start',
    machineId: 'm',
    agentConfigId: 'a',
    createdAt: new Date().toISOString(),
  });
  delta.commit();
  confirmReads[0](
    ok({
      payload: {
        body: new TextEncoder().encode(JSON.stringify(delta.exportJson())),
      },
      nextOffset: '400001',
      cursor: 'cursor-400001',
      upToDate: true,
    }),
  );
  assert.deepEqual((await confirmPromise).payload, { state: 'seen' });
});
