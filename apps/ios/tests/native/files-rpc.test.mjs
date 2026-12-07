import assert from 'node:assert/strict';
import { gzipSync } from 'node:zlib';
import { test } from 'node:test';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { createRequire } from 'node:module';
import { build } from 'esbuild';
import { IDBFactory, IDBKeyRange } from 'fake-indexeddb';
import {
  createMemoryLocalStorage,
  createMockRoostStreamsServer,
  createRoostFrameProducer,
} from '../helpers.mjs';

const bundle = await build({
  define: { LODY_MOBILE_STREAMS_WS: 'false' },
  stdin: {
    contents:
      "export * from './files'; export * from './machine-rpc'; export * from './mentions'; export * from './upstream-roost-history'; export * from './handlers/content'; export * from './handlers/context'; export * from './handlers/sharing';",
    resolveDir: new URL(
      '../../../../packages/cloud-runtime/src/runtime/',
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
      name: 'sharing-fixture',
      setup(b) {
        b.onResolve({ filter: /^\.\.\/sharing\/runtime\.ts$/ }, () => ({
          path: 'sharing',
          namespace: 'sharing-fixture',
        }));
        b.onLoad({ filter: /.*/, namespace: 'sharing-fixture' }, () => ({
          contents: `
          export const createSharingRuntime = deps => async args => ({ history: await deps.history(args.sessionId, AbortSignal.timeout(5000)) });
        `,
        }));
      },
    },
    {
      name: 'streams',
      setup(b) {
        const realStreams = fileURLToPath(
          import.meta.resolve('@loro-dev/streams-client'),
        );
        b.onResolve({ filter: /^loro-crdt\/base64$/ }, () => ({
          path: pathToFileURL(
            createRequire(import.meta.url).resolve('loro-crdt/base64'),
          ).href,
          external: true,
        }));
        b.onResolve({ filter: /^@loro-dev\/streams-client$/ }, () => ({
          path: 'mock',
          namespace: 'test',
        }));
        b.onLoad({ filter: /.*/, namespace: 'test' }, () => ({
          contents: `
            export * from ${JSON.stringify(realStreams)};
            import { StreamsClient as RealStreamsClient } from ${JSON.stringify(realStreams)};
            export class StreamsClient {
              constructor(args) {
                if (args && typeof args.url === 'string' && decodeURIComponent(args.url).includes(':sh:')) {
                  return new RealStreamsClient(args);
                }
                return new globalThis.__projectClient(args);
              }
            }
          `,
          resolveDir: '/',
        }));
      },
    },
  ],
});
const runtime = await import(
  `data:text/javascript;base64,${Buffer.from(bundle.outputFiles[0].text).toString('base64')}`
);
const ctx = () => ({
  ownerSessionId: 's1',
  workspaceId: 'w',
  machineId: 'm',
  getGrant: async () => ({
    token: 'synthetic',
    gatewayBaseUrl: 'https://example.invalid',
    expiresIn: 3600,
  }),
  signal: AbortSignal.timeout(1000),
});

// Replies are produced by a fake machine that unseals the request with the
// same owner-session key and seals its answer back, like machine-rpc-server.
function machine(handler, onSubscription) {
  const calls = [];
  let pending;
  const subscriptions = new Map();
  globalThis.__projectClient = class {
    constructor({ url }) {
      this.replyTo = decodeURIComponent(url).split('/ds/lody/')[1];
    }
    async *live({ signal, mode }) {
      assert.equal(mode, 'long-poll');
      const { envelope, params } = subscriptions.get(this.replyTo);
      for await (const value of onSubscription(params, signal))
        yield {
          type: 'data',
          mode,
          payload: {
            body: new TextEncoder().encode(
              JSON.stringify({
                id: envelope.id,
                result: await runtime.sealPayload(params.sessionId, value),
              }),
            ),
          },
        };
    }
    async create() {
      return { ok: true };
    }
    async append({ part }) {
      const envelope = JSON.parse(part.body);
      const params = runtime.isEnvelope(envelope.params)
        ? await runtime.openPayload(envelope.params)
        : envelope.params;
      if (envelope.method === 'session/history-unsubscribe')
        return { ok: true };
      calls.push({ method: envelope.method, params, id: envelope.id });
      if (envelope.method === 'session/history-subscribe') {
        subscriptions.set(envelope.replyTo, { envelope, params });
        return { ok: true };
      }
      const reply = await handler(envelope.method, params, envelope);
      pending = {
        id: envelope.id,
        ...(reply.error
          ? { error: reply.error }
          : {
              result: runtime.isEnvelope(envelope.params)
                ? await runtime.sealPayload(
                    envelope.params.ownerSessionId,
                    reply.result,
                  )
                : reply.result,
            }),
      };
      return { ok: true };
    }
    async readOnce() {
      return {
        ok: true,
        result: {
          nextOffset: '1',
          payload: {
            body: new TextEncoder().encode(JSON.stringify([pending])),
          },
        },
      };
    }
  };
  return calls;
}

test('sealed payloads round-trip and reject a foreign key id', async () => {
  const sealed = await runtime.sealPayload('s1', { hello: 'world' });
  assert.equal(sealed.type, 'code-collab-v2-content-envelope');
  assert.equal(sealed.keyId, await runtime.contentKeyId('s1'));
  assert.deepEqual(await runtime.openPayload(sealed), { hello: 'world' });
  await assert.rejects(
    runtime.openPayload({ ...sealed, ownerSessionId: 's2' }),
    /envelope_key_mismatch/,
  );
});

test('mobile Roost syncs directly over {workspaceId}:sh:{sessionId} with the workspace Streams grant', async (t) => {
  const prevIdb = globalThis.indexedDB;
  const prevRange = globalThis.IDBKeyRange;
  const prevFetch = globalThis.fetch;
  const prevWs = globalThis.WebSocket;
  const prevStorage = Object.getOwnPropertyDescriptor(
    globalThis,
    'localStorage',
  );
  globalThis.indexedDB = new IDBFactory();
  globalThis.IDBKeyRange = IDBKeyRange;
  Object.defineProperty(globalThis, 'localStorage', {
    configurable: true,
    value: createMemoryLocalStorage(),
  });
  const server = createMockRoostStreamsServer();
  const producer = await createRoostFrameProducer('w', 's1', 1);
  server.appendItems(
    await producer.acceptTurn({
      id: 'u-1',
      role: 'user',
      timestamp: '2026-01-01T00:00:00Z',
      status: 'completed',
      items: [{ itemId: 't-1', type: 'text', text: 'hello streams' }],
    }),
  );
  globalThis.fetch = server.fetch;
  globalThis.WebSocket = undefined;
  const controller = new AbortController();
  let status;
  t.after(async () => {
    controller.abort();
    server.closeSse();
    await runtime.suspendAllMobileRoostReplicas();
    await producer.close();
    globalThis.indexedDB = prevIdb;
    globalThis.IDBKeyRange = prevRange;
    globalThis.fetch = prevFetch;
    globalThis.WebSocket = prevWs;
    if (prevStorage)
      Object.defineProperty(globalThis, 'localStorage', prevStorage);
    else delete globalThis.localStorage;
  });

  const reader = runtime.createUpstreamRoostHistory({
    accountId: 'user-1',
    workspaceId: 'w',
    sessionId: 's1',
    getGrant: ctx().getGrant,
    signal: controller.signal,
    onHistorySync: (next) => (status = next),
  });
  const latest = await reader.latest();
  assert.equal(latest.turns.length, 1);
  assert.equal(latest.turns[0].id, 'u-1');
  assert.equal(latest.turns[0].items[0].text, 'hello streams');
  assert.equal(status.source, 'streams');
  assert.ok(
    server.requestedUrls.every((req) =>
      req.url.includes('/ds/lody/w%3Ash%3As1'),
    ),
    'All Roost requests must target bucket lody stream {workspaceId}:sh:{sessionId}',
  );
  assert.ok(
    server.requestedUrls.every((req) => !req.url.includes('lody-rh')),
    'Legacy lody-rh bucket must never be requested',
  );
});

test('sharing a Roost session reads the complete Streams snapshot without invoking historyToken', async (t) => {
  const prevIdb = globalThis.indexedDB;
  const prevRange = globalThis.IDBKeyRange;
  const prevFetch = globalThis.fetch;
  const prevWs = globalThis.WebSocket;
  const prevStorage = Object.getOwnPropertyDescriptor(
    globalThis,
    'localStorage',
  );
  globalThis.indexedDB = new IDBFactory();
  globalThis.IDBKeyRange = IDBKeyRange;
  Object.defineProperty(globalThis, 'localStorage', {
    configurable: true,
    value: createMemoryLocalStorage(),
  });
  const server = createMockRoostStreamsServer();
  const producer = await createRoostFrameProducer('w', 's1', 2);
  server.appendItems(
    await producer.acceptTurn({
      id: 'turn-1',
      role: 'user',
      timestamp: '2026-01-01T00:00:00Z',
      status: 'completed',
      items: [{ itemId: 't-1', type: 'text', text: 'first' }],
    }),
  );
  server.appendItems(
    await producer.acceptTurn({
      id: 'turn-2',
      role: 'assistant',
      timestamp: '2026-01-01T00:00:01Z',
      finished: true,
      items: [{ itemId: 'a-1', type: 'text', text: 'second' }],
    }),
  );
  globalThis.fetch = server.fetch;
  globalThis.WebSocket = undefined;
  const controller = new AbortController();
  t.after(async () => {
    controller.abort();
    server.closeSse();
    await runtime.suspendAllMobileRoostReplicas();
    await producer.close();
    globalThis.indexedDB = prevIdb;
    globalThis.IDBKeyRange = prevRange;
    globalThis.fetch = prevFetch;
    globalThis.WebSocket = prevWs;
    if (prevStorage)
      Object.defineProperty(globalThis, 'localStorage', prevStorage);
    else delete globalThis.localStorage;
  });

  // Open a live reader first so sharing exercises shared ref-counted replica reuse.
  const reader = runtime.createUpstreamRoostHistory({
    accountId: 'user-1',
    workspaceId: 'w',
    sessionId: 's1',
    getGrant: ctx().getGrant,
    signal: controller.signal,
  });
  await reader.latest();

  const handlers = new Map();
  const flock = {
    get: (key) =>
      key[0] === 'e' ? true : { machineId: 'm', historyBackend: 'roost' },
    scan: () => [],
  };
  runtime.registerSharing({
    state: {
      workspace: 'w',
      userId: 'user-1',
      unhealthy: new Set(),
      metaReplica: { flock },
      catalogs: new Map(),
    },
    channel: { handle: (name, fn) => handlers.set(name, fn), emit() {} },
    getGrant: ctx().getGrant,
    observeMeta: () => () => {},
    broker: () => {
      throw new Error(
        'historyToken broker must not be called for Roost sharing',
      );
    },
  });
  const result = await handlers.get('sessionSharing')({
    workspaceId: 'w',
    sessionId: 's1',
  });
  assert.deepEqual(
    result.history.map((turn) => turn.id),
    ['turn-1', 'turn-2'],
  );
});

test('mobile Roost isolates IndexedDB history and localStorage device identity per account', async (t) => {
  const prevIdb = globalThis.indexedDB;
  const prevRange = globalThis.IDBKeyRange;
  const prevFetch = globalThis.fetch;
  const prevWs = globalThis.WebSocket;
  const prevStorage = Object.getOwnPropertyDescriptor(
    globalThis,
    'localStorage',
  );
  globalThis.indexedDB = new IDBFactory();
  globalThis.IDBKeyRange = IDBKeyRange;
  const storage = createMemoryLocalStorage();
  Object.defineProperty(globalThis, 'localStorage', {
    configurable: true,
    value: storage,
  });
  const server = createMockRoostStreamsServer();
  const producer = await createRoostFrameProducer('w', 's1', 3);
  server.appendItems(
    await producer.acceptTurn({
      id: 'cached-turn',
      role: 'user',
      timestamp: '2026-01-01T00:00:00Z',
      status: 'completed',
      items: [{ itemId: 't-1', type: 'text', text: 'cached' }],
    }),
  );
  globalThis.fetch = server.fetch;
  globalThis.WebSocket = undefined;
  const firstController = new AbortController();
  const secondController = new AbortController();
  const foreignController = new AbortController();
  t.after(async () => {
    firstController.abort();
    secondController.abort();
    foreignController.abort();
    server.closeSse();
    await runtime.suspendAllMobileRoostReplicas();
    await producer.close();
    globalThis.indexedDB = prevIdb;
    globalThis.IDBKeyRange = prevRange;
    globalThis.fetch = prevFetch;
    globalThis.WebSocket = prevWs;
    if (prevStorage)
      Object.defineProperty(globalThis, 'localStorage', prevStorage);
    else delete globalThis.localStorage;
  });

  const first = runtime.createUpstreamRoostHistory({
    accountId: 'account-a',
    workspaceId: 'w',
    sessionId: 's1',
    getGrant: ctx().getGrant,
    signal: firstController.signal,
  });
  assert.equal((await first.latest()).turns[0].id, 'cached-turn');
  const backwardCountAfterFirst = server.backwardRequests.length;
  assert.ok(backwardCountAfterFirst >= 1);
  firstController.abort();
  await runtime.suspendAllMobileRoostReplicas();

  // Warm reopen under the same account reuses persisted IndexedDB history without re-fetching backward pages.
  const second = runtime.createUpstreamRoostHistory({
    accountId: 'account-a',
    workspaceId: 'w',
    sessionId: 's1',
    getGrant: ctx().getGrant,
    signal: secondController.signal,
  });
  assert.equal((await second.latest()).turns[0].id, 'cached-turn');
  assert.equal(server.backwardRequests.length, backwardCountAfterFirst);

  // A 403 refusal fails closed on a foreign account and never leaks account-a's cached data.
  server.setRefuseStatus(403);
  const foreign = runtime.createUpstreamRoostHistory({
    accountId: 'account-b',
    workspaceId: 'w',
    sessionId: 's1',
    getGrant: ctx().getGrant,
    signal: foreignController.signal,
  });
  await assert.rejects(foreign.latest());
  assert.ok(storage.getItem('lody:roost-device-identity-v1:account-a'));
  assert.ok(storage.getItem('lody:roost-device-identity-v1:account-b'));
  assert.notEqual(
    storage.getItem('lody:roost-device-identity-v1:account-a'),
    storage.getItem('lody:roost-device-identity-v1:account-b'),
  );
});

test('turnDiff decodes the requested historical gzip snapshots', async () => {
  const gz = (text) => ({
    encoding: 'gzip-base64',
    data: gzipSync(Buffer.from(text)).toString('base64'),
    rawBytes: text.length,
  });
  const calls = machine(async (method, params) => {
    assert.equal(method, 'code-collab/open-turn-diff');
    return {
      result: {
        status: 'ok',
        path: params.path,
        turnId: params.turnId,
        oldSnapshot: { kind: 'text', text: gz('old\n') },
        newSnapshot: {
          kind: 'text',
          text: { encoding: 'plain', text: 'new\n', rawBytes: 4 },
        },
        add: 1,
        del: 1,
      },
    };
  });
  const turn = await runtime.turnDiff(ctx(), {
    sessionId: 's1',
    entryId: 'e1',
    path: 'a.ts',
  });
  assert.deepEqual(turn, {
    status: 'ok',
    base: 'turn',
    path: 'a.ts',
    old: { kind: 'text', text: 'old\n' },
    new: { kind: 'text', text: 'new\n' },
    add: 1,
    del: 1,
  });
  assert.equal(calls[0].params.turnId, 'e1');
  assert.equal(calls[0].params.sessionId, 's1');
});

test('unavailable turns stay historical even when the current diff is readable', async () => {
  const snapshot = (text) => ({
    kind: 'text',
    text: { encoding: 'plain', text, rawBytes: text.length },
  });
  for (const reason of ['turn_unavailable', 'not_changed', 'transient_io']) {
    machine(async (method, params) => ({
      result:
        method === 'code-collab/open-turn-diff'
          ? {
              status: 'unavailable',
              path: params.path,
              reason,
              message: 'Historical contents are unavailable',
            }
          : {
              status: 'ok',
              path: params.path,
              oldSnapshot: snapshot('value = 0\n'),
              newSnapshot: snapshot('value = 2\n'),
            },
    }));
    for (const entryId of ['e1', 'e2']) {
      assert.deepEqual(
        await runtime.turnDiff(ctx(), {
          sessionId: 's1',
          entryId,
          path: 'a.ts',
        }),
        {
          status: 'unavailable',
          base: 'turn',
          path: 'a.ts',
          reason,
          message: 'Historical contents are unavailable',
        },
      );
    }
    const current = await runtime.fileDiff(ctx(), {
      sessionId: 's1',
      path: 'a.ts',
    });
    assert.equal(current.base, 'current');
    assert.deepEqual(current.old, { kind: 'text', text: 'value = 0\n' });
    assert.deepEqual(current.new, { kind: 'text', text: 'value = 2\n' });
  }
});

test('explicit current diffs retain missing and oversize sides', async () => {
  machine(async () => ({
    result: {
      status: 'ok',
      path: 'b.ts',
      oldSnapshot: { kind: 'missing' },
      newSnapshot: { kind: 'too_large' },
    },
  }));
  const current = await runtime.fileDiff(ctx(), {
    sessionId: 's1',
    path: 'b.ts',
  });
  assert.equal(current.base, 'current');
  assert.deepEqual(current.old, { kind: 'missing', text: '' });
  assert.deepEqual(current.new, { kind: 'too_large' });
});

test('sealed RPC errors surface the machine code and message', async () => {
  machine(async () => ({
    error: { code: 'permission_denied', message: 'archived' },
  }));
  await assert.rejects(
    runtime.fileDiff(ctx(), { sessionId: 's1', path: 'a.ts' }),
    (error) =>
      error.message === 'archived' && error.code === 'permission_denied',
  );
});

test('readFile classifies text and binary previews and reports errors', async () => {
  machine(async (method, params) => {
    assert.equal(method, 'file/preview');
    assert.equal(params.v, 3);
    if (params.path === 'README.md')
      return {
        result: {
          status: 'ok',
          v: 3,
          path: 'README.md',
          digest: 'sha256:' + '0'.repeat(64),
          kind: 'text',
          content: { encoding: 'utf8-plain', text: '# hi\n', rawBytes: 5 },
          sizeBytes: 5,
        },
      };
    if (params.path === 'logo.png')
      return {
        result: {
          status: 'ok',
          v: 3,
          path: 'logo.png',
          digest: 'sha256:' + '0'.repeat(64),
          kind: 'binary',
          content: { encoding: 'base64', data: 'AAEC', rawBytes: 3 },
          mimeType: 'image/png',
          sizeBytes: 3,
        },
      };
    return {
      result: { status: 'error', v: 3, path: params.path, code: 'too_large' },
    };
  });
  assert.deepEqual(
    await runtime.readFile(ctx(), { sessionId: 's1', path: 'README.md' }),
    {
      status: 'ok',
      path: 'README.md',
      kind: 'text',
      text: '# hi\n',
      bytes: 5,
    },
  );
  assert.deepEqual(
    await runtime.readFile(ctx(), { sessionId: 's1', path: 'logo.png' }),
    {
      status: 'ok',
      path: 'logo.png',
      kind: 'binary',
      base64: 'AAEC',
      mimeType: 'image/png',
      bytes: 3,
    },
  );
  assert.deepEqual(
    await runtime.readFile(ctx(), { sessionId: 's1', path: 'big.bin' }),
    {
      status: 'error',
      path: 'big.bin',
      code: 'too_large',
      message: undefined,
    },
  );
});

test('listDir goes through local-project/control and sorts directories first', async () => {
  const calls = machine(async (method, params) => ({
    result: {
      ok: true,
      type: 'local-project/list-dir',
      result: {
        entries: [
          { name: 'z.ts', type: 'file' },
          { name: 'src', type: 'directory' },
          { name: 'A.md', type: 'file' },
        ],
        truncated: false,
      },
    },
  }));
  const result = await runtime.listDir(ctx(), {
    localProjectId: 'p',
    relativePath: '',
    userId: 'u1',
  });
  assert.deepEqual(
    result.entries.map((e) => e.name),
    ['src', 'A.md', 'z.ts'],
  );
  assert.equal(calls[0].method, 'local-project/control');
  assert.equal(calls[0].params.request.type, 'local-project/list-dir');
  assert.equal(calls[0].params.request.localProjectId, 'p');
  assert.equal(calls[0].params.request.requestedByUserId, 'u1');
});

test('listSessionDir lists the session folder through the owner envelope', async () => {
  const calls = machine(async () => ({
    result: {
      status: 'ok',
      v: 3,
      path: 'docs',
      entries: [
        { name: 'b.md', type: 'file' },
        { name: 'guides', type: 'directory' },
      ],
      truncated: true,
    },
  }));
  const result = await runtime.listSessionDir(ctx(), {
    sessionId: 'child',
    relativePath: 'docs',
  });
  assert.deepEqual(result, {
    entries: [
      { name: 'guides', type: 'directory' },
      { name: 'b.md', type: 'file' },
    ],
    truncated: true,
  });
  assert.equal(calls[0].method, 'file/list-dir');
  assert.deepEqual(calls[0].params, {
    v: 3,
    sessionId: 'child',
    path: 'docs',
    limit: 2000,
  });
});

test('listSessionDir yields to the project listing only when the machine cannot list', async () => {
  machine(async () => ({
    result: { status: 'error', v: 3, code: 'unsupported_protocol' },
  }));
  assert.equal(
    await runtime.listSessionDir(ctx(), { sessionId: 's1', relativePath: '' }),
    null,
  );
  machine(async () => ({
    result: { status: 'error', v: 3, code: 'path_not_allowed' },
  }));
  await assert.rejects(
    runtime.listSessionDir(ctx(), { sessionId: 's1', relativePath: 'escape' }),
    /path_not_allowed/,
  );
});

test('real file mentions use the owning project RPC, preserve spaces, and reject escaped paths', async () => {
  const calls = machine(async (_method, params) => ({
    result: {
      ok: true,
      type: params.request.type,
      result: {
        paths: [
          'src/auth/session.ts',
          'docs/My Notes.md',
          '../secret',
          '/outside',
          'bad\\path',
        ],
        truncated: false,
      },
    },
  }));
  const result = await runtime.mentionCatalog(
    { ...ctx(), localProjectId: 'p' },
    'file',
    'owner',
  );
  assert.equal(calls[0].method, 'local-project/control');
  assert.equal(calls[0].params.request.type, 'local-project/list-files');
  assert.equal(calls[0].params.request.localProjectId, 'p');
  assert.equal(calls[0].params.request.requestedByUserId, 'owner');
  assert.equal(
    result.items.find((item) => item.path === 'docs/My Notes.md').insertText,
    '@"docs/My Notes.md"',
  );
  assert(
    result.items.some(
      (item) => item.path === 'src/auth' && item.kind === 'directory',
    ),
  );
  assert(
    !result.items.some(
      (item) => item.path.includes('secret') || item.path === '/outside',
    ),
  );
  assert(result.incomplete);
});

test('skills retain the machine path behind a short token and report incomplete results', () => {
  const result = runtime.skillMentions([
    {
      groups: [
        {
          dir: '~/.agents/skills',
          scope: 'global',
          truncated: true,
          skills: [
            {
              name: 'auth-review',
              absolutePath: '/Users/test/My Skills/auth/SKILL.md',
              relativePath: '.agents/skills/auth/SKILL.md',
              description: 'Review auth',
            },
          ],
        },
        { dir: '.claude/skills', skills: [], error: 'offline' },
      ],
    },
  ]);
  assert.equal(result.items.length, 1);
  assert.equal(result.items[0].insertText, '$auth-review');
  assert(result.truncated && result.incomplete);
  assert.throws(
    () => runtime.skillMentions([{ groups: [{}] }]),
    /invalid_skill_group/,
  );
  assert.throws(
    () => runtime.fileMentions({ paths: null }),
    /invalid_file_list/,
  );
});

test('child file and diff requests use the workspace owner envelope but keep the child as the business session', async () => {
  const calls = machine(async (method, params, request) => {
    assert.equal(request.params.ownerSessionId, 'parent');
    assert.equal(params.sessionId, 'child');
    if (method === 'file/preview') {
      return {
        result: {
          status: 'ok',
          path: params.path,
          kind: 'text',
          content: {
            encoding: 'utf8-plain',
            text: '# child file',
            rawBytes: 12,
          },
          sizeBytes: 12,
        },
      };
    }
    if (method === 'code-collab/open-turn-diff') {
      return {
        result: {
          status: 'unavailable',
          path: params.path,
          reason: 'turn_unavailable',
        },
      };
    }
    return {
      result: {
        status: 'ok',
        path: params.path,
        oldSnapshot: { kind: 'missing' },
        newSnapshot: {
          kind: 'text',
          text: { encoding: 'plain', text: 'changed', rawBytes: 7 },
        },
      },
    };
  });
  const context = { ...ctx(), ownerSessionId: 'parent' };
  assert.equal(
    (await runtime.readFile(context, { sessionId: 'child', path: 'README.md' }))
      .text,
    '# child file',
  );
  assert.equal(
    (await runtime.fileDiff(context, { sessionId: 'child', path: 'README.md' }))
      .new.text,
    'changed',
  );
  assert.deepEqual(
    await runtime.turnDiff(context, {
      sessionId: 'child',
      entryId: 'turn',
      path: 'README.md',
    }),
    {
      status: 'unavailable',
      base: 'turn',
      path: 'README.md',
      reason: 'turn_unavailable',
      message: undefined,
    },
  );
  assert.deepEqual(calls.at(-1).params, {
    sessionId: 'child',
    turnId: 'turn',
    path: 'README.md',
  });
});

test('workspace changes use the session worktree and owner key, retaining deferred and binary files without projecting file bodies into UI state', async () => {
  const text = {
    kind: 'text',
    text: { encoding: 'plain', text: 'private body', rawBytes: 12 },
  };
  const calls = machine((method, params, envelope) => {
    assert.equal(method, 'code-collab/open-all-changes-diff');
    assert.equal(envelope.params.ownerSessionId, 'parent');
    assert.deepEqual(params, { sessionId: 'child' });
    return {
      result: {
        status: 'ok',
        base: 'abc123',
        truncated: true,
        entries: [
          {
            status: 'ok',
            path: 'new.ts',
            oldSnapshot: { kind: 'missing' },
            newSnapshot: text,
            add: 1,
            del: 0,
          },
          {
            status: 'ok',
            path: 'removed.ts',
            oldSnapshot: text,
            newSnapshot: { kind: 'missing' },
            add: 0,
            del: 1,
          },
          {
            status: 'ok',
            path: 'image.png',
            oldSnapshot: { kind: 'binary' },
            newSnapshot: { kind: 'binary' },
          },
          { status: 'deferred', path: 'large.ts', add: 200, del: 10 },
          {
            status: 'unavailable',
            path: 'unchanged.ts',
            reason: 'not_changed',
          },
        ],
      },
    };
  });
  const result = await runtime.workspaceChanges(
    { ...ctx(), ownerSessionId: 'parent' },
    { sessionId: 'child' },
  );
  assert.equal(result.base, 'abc123');
  assert.deepEqual(
    result.files.map((file) => file.path),
    ['image.png', 'large.ts', 'new.ts', 'removed.ts'],
  );
  assert.equal(result.files[1].add, 200);
  assert.equal(result.files[2].kind, 'added');
  assert.equal(result.files[3].kind, 'deleted');
  assert.ok(!JSON.stringify(result).includes('private body'));
  assert.equal(calls.length, 1);
});

test('uncommitted scope reaches the machine and keeps each file’s line changes', async () => {
  const text = {
    kind: 'text',
    text: { encoding: 'plain', text: 'one\ntwo', rawBytes: 7 },
  };
  const calls = machine((method, params) => {
    if (method === 'code-collab/open-all-changes-diff') {
      assert.deepEqual(params, { sessionId: 's1', scope: 'uncommitted' });
      return {
        result: {
          status: 'ok',
          base: 'HEAD',
          truncated: false,
          entries: [
            {
              status: 'ok',
              path: 'a.ts',
              oldSnapshot: text,
              newSnapshot: text,
              add: 4,
              del: 2,
            },
            { status: 'deferred', path: 'large.ts', add: 200, del: 10 },
            { status: 'unavailable', path: 'gone.ts', reason: 'not_changed' },
          ],
        },
      };
    }
    assert.equal(method, 'code-collab/open-current-diff');
    assert.deepEqual(params, {
      sessionId: 's1',
      path: 'a.ts',
      scope: 'uncommitted',
    });
    return {
      result: {
        status: 'ok',
        path: 'a.ts',
        oldSnapshot: text,
        newSnapshot: text,
        add: 4,
        del: 2,
      },
    };
  });
  const changes = await runtime.workspaceChanges(ctx(), {
    sessionId: 's1',
    scope: 'uncommitted',
  });
  assert.equal(changes.status, 'ok');
  assert.equal(changes.base, 'HEAD');
  assert.deepEqual(
    changes.files.map((file) => [file.path, file.add, file.del, file.kind]),
    [
      ['a.ts', 4, 2, 'modified'],
      ['large.ts', 200, 10, undefined],
    ],
  );
  const diff = await runtime.fileDiff(ctx(), {
    sessionId: 's1',
    path: 'a.ts',
    scope: 'uncommitted',
  });
  assert.equal(diff.status, 'ok');
  assert.equal(diff.add, 4);
  assert.equal(diff.del, 2);
  assert.deepEqual(diff.old, { kind: 'text', text: 'one\ntwo' });
  assert.deepEqual(diff.new, { kind: 'text', text: 'one\ntwo' });
  assert.equal(calls.length, 2);
});

test('workspace changes distinguish unavailable, rejected and successfully empty reads', async () => {
  machine(() => ({
    result: { status: 'unavailable', reason: 'transient_io' },
  }));
  assert.equal(
    (await runtime.workspaceChanges(ctx(), { sessionId: 's1' })).status,
    'unavailable',
  );
  machine(() => ({
    error: { code: 'method_not_found', message: 'Upgrade required' },
  }));
  await assert.rejects(runtime.workspaceChanges(ctx(), { sessionId: 's1' }));
  machine(() => ({
    result: { status: 'ok', base: 'HEAD', entries: [], truncated: false },
  }));
  assert.deepEqual(await runtime.workspaceChanges(ctx(), { sessionId: 's1' }), {
    status: 'ok',
    base: 'HEAD',
    files: [],
  });
});
test('readFile handler succeeds when unrelated machines are unhealthy or target machineReplicas is absent', async () => {
  const calls = machine(async (method, params) => {
    assert.equal(method, 'file/preview');
    return {
      result: {
        status: 'ok',
        v: 3,
        path: params.path,
        kind: 'text',
        content: { encoding: 'utf8-plain', text: '# ok\n', rawBytes: 5 },
        sizeBytes: 5,
      },
    };
  });
  const makeContext = ({
    metaReplica = { flock: { get: () => undefined, scan: () => [] } },
    unhealthy = new Set(),
    machineReplicas = new Map(),
    sessions = [
      {
        id: 's1',
        machineId: 'm-target',
        projectId: 'm-target:local:proj-1',
      },
    ],
  } = {}) => {
    const handlers = new Map();
    const runtimeCtx = {
      state: {
        workspace: 'w',
        userId: 'u1',
        workspaceReadOnly: false,
        metaReplica,
        presence: {},
        knownProjects: [],
        machineReplicas,
        catalogs: new Map([
          ['meta', { projects: [], sessions, machineIds: ['m-target'] }],
        ]),
        unhealthy,
        workspaceReplica: undefined,
        pinSections: { sections: [], loaded: false },
      },
      channel: { handle: (name, fn) => handlers.set(name, fn), emit() {} },
      getGrant: ctx().getGrant,
    };
    runtime.registerContent(runtimeCtx);
    return { runtimeCtx, handlers };
  };

  // (a) An unrelated offline/reconnecting machine in state.unhealthy does not break readFile.
  {
    const { handlers } = makeContext({
      unhealthy: new Set(['m-unrelated']),
      machineReplicas: new Map([['m-target', {}]]),
    });
    const result = await handlers.get('readFile')({
      sessionId: 's1',
      path: 'README.md',
    });
    assert.deepEqual(result, {
      status: 'ok',
      path: 'README.md',
      kind: 'text',
      text: '# ok\n',
      bytes: 5,
    });
  }

  // (b) A session whose machine has no entry in state.machineReplicas (e.g. :mf not ready or not_found) still calls readFile.
  {
    const { handlers } = makeContext({
      unhealthy: new Set(['m-target', 'm-other']),
      machineReplicas: new Map(),
    });
    const result = await handlers.get('readFile')({
      sessionId: 's1',
      path: 'docs/guide.md',
    });
    assert.deepEqual(result, {
      status: 'ok',
      path: 'docs/guide.md',
      kind: 'text',
      text: '# ok\n',
      bytes: 5,
    });
  }

  assert.equal(calls.length, 2);

  // (c) meta unhealthy, missing metaReplica, unknown session, missing machineId, or invalid path still fail properly.
  {
    const { runtimeCtx } = makeContext({ unhealthy: new Set(['meta']) });
    assert.throws(
      () => runtime.machineFor(runtimeCtx, 's1', 'README.md'),
      /metadata_not_ready/,
    );
  }
  {
    const { runtimeCtx } = makeContext({ metaReplica: null });
    assert.throws(
      () => runtime.machineFor(runtimeCtx, 's1', 'README.md'),
      /metadata_not_ready/,
    );
  }
  {
    const { runtimeCtx } = makeContext();
    assert.throws(
      () => runtime.machineFor(runtimeCtx, 'unknown-session', 'README.md'),
      /machine_unavailable/,
    );
  }
  {
    const { runtimeCtx } = makeContext({
      sessions: [{ id: 's-no-machine', machineId: '', projectId: 'p' }],
    });
    assert.throws(
      () => runtime.machineFor(runtimeCtx, 's-no-machine', 'README.md'),
      /machine_unavailable/,
    );
  }
  {
    const { runtimeCtx } = makeContext();
    assert.throws(
      () => runtime.machineFor(runtimeCtx, 's1', 'bad\0path.md'),
      /invalid_path/,
    );
  }
});
test('downloadFileChunk sends file/download-chunk with attachment and revision and validates error codes', async () => {
  const attachment = {
    type: 'local_attachment',
    machineId: 'm1',
    path: '/Users/dev/notes.txt',
    kind: 'file',
    fileName: 'notes.txt',
    mimeType: 'text/plain',
    sizeBytes: 10,
  };
  const revision = 'a'.repeat(64);
  const calls = machine(async (method, params) => {
    assert.equal(method, 'file/download-chunk');
    assert.deepEqual(params.attachment, attachment);
    if (params.offset === 0) {
      return {
        result: {
          status: 'ok',
          path: 'notes.txt',
          revision,
          sizeBytes: 10,
          offset: 0,
          data: Buffer.from('hello').toString('base64'),
        },
      };
    }
    if (params.revision === 'b'.repeat(64)) {
      return { result: { status: 'error', code: 'file_changed' } };
    }
    return {
      result: {
        status: 'ok',
        path: 'notes.txt',
        revision,
        sizeBytes: 10,
        offset: 5,
        data: Buffer.from('world').toString('base64'),
      },
    };
  });

  const first = await runtime.downloadFileChunk(ctx(), {
    sessionId: 's1',
    path: attachment.path,
    attachment,
    offset: 0,
  });
  assert.equal(first.status, 'ok');
  assert.equal(first.revision, revision);
  assert.equal(Buffer.from(first.data, 'base64').toString('utf8'), 'hello');

  const second = await runtime.downloadFileChunk(ctx(), {
    sessionId: 's1',
    path: attachment.path,
    attachment,
    offset: 5,
    revision,
  });
  assert.equal(second.status, 'ok');
  assert.equal(Buffer.from(second.data, 'base64').toString('utf8'), 'world');

  const changed = await runtime.downloadFileChunk(ctx(), {
    sessionId: 's1',
    path: attachment.path,
    attachment,
    offset: 5,
    revision: 'b'.repeat(64),
  });
  assert.deepEqual(changed, { status: 'error', code: 'file_changed' });

  const missingRevision = await runtime.downloadFileChunk(ctx(), {
    sessionId: 's1',
    path: attachment.path,
    attachment,
    offset: 5,
  });
  assert.deepEqual(missingRevision, { status: 'error', code: 'invalid_path' });

  const invalidRequestRevision = await runtime.downloadFileChunk(ctx(), {
    sessionId: 's1',
    path: attachment.path,
    attachment,
    offset: 5,
    revision: 'not-a-sha256',
  });
  assert.deepEqual(invalidRequestRevision, {
    status: 'error',
    code: 'invalid_path',
  });
  assert.equal(calls.length, 3);
});

test('downloadFileChunk rejects non-64-hex revision and oversized base64 chunk payloads', async () => {
  let response;
  machine(async () => ({ result: response }));

  response = {
    status: 'ok',
    path: 'notes.txt',
    revision: 'SHORT-OR-UPPER',
    sizeBytes: 5,
    offset: 0,
    data: Buffer.from('hello').toString('base64'),
  };
  assert.deepEqual(
    await runtime.downloadFileChunk(ctx(), {
      sessionId: 's1',
      path: '/Users/dev/notes.txt',
      offset: 0,
    }),
    { status: 'error', code: 'decode_error' },
  );

  response = {
    status: 'ok',
    path: 'notes.txt',
    revision: 'a'.repeat(64),
    sizeBytes: 600 * 1024,
    offset: 0,
    data: 'A'.repeat(runtime.FILE_DOWNLOAD_CHUNK_MAX_BASE64 + 4),
  };
  assert.deepEqual(
    await runtime.downloadFileChunk(ctx(), {
      sessionId: 's1',
      path: '/Users/dev/notes.txt',
      offset: 0,
    }),
    { status: 'error', code: 'decode_error' },
  );
});
