import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import http from 'node:http';
import { DatabaseSync } from 'node:sqlite';
import test from 'node:test';
import { build } from 'esbuild';
import { IDBFactory, IDBKeyRange } from 'fake-indexeddb';
import { Flock } from '@loro-dev/flock-wasm/base64';
import { LoroDoc, LoroMap } from 'loro-crdt/base64';

const root = new URL('../../../../', import.meta.url).pathname;

function encodeFrame(payload) {
  const out = new Uint8Array(4 + payload.byteLength);
  new DataView(out.buffer).setUint32(0, payload.byteLength, false);
  out.set(payload, 4);
  return out;
}

function encodeFlockUpdateFrame(update) {
  return encodeFrame(new TextEncoder().encode(JSON.stringify(update)));
}

function padOffset(n) {
  return String(n).padStart(20, '0');
}

async function loadWorkspaceRepoModules() {
  const bundle = await build({
    absWorkingDir: root,
    stdin: {
      contents: `
        export * from './packages/cloud-runtime/src/runtime/workspace-repo.ts';
        export * from './packages/cloud-runtime/src/runtime/native-sqlite-repo-store.ts';
        export { Flock } from '@loro-dev/flock-wasm/base64';
        export { LoroDoc } from 'loro-crdt/base64';
        export { stageFlockAppend } from './packages/cloud-runtime/src/runtime/flock-stage.ts';
        export { openSettings, forgetSettings, setSettingsWorkspaceRepo } from './packages/cloud-runtime/src/runtime/settings.ts';
        export { sessionMcpSelection } from './packages/cloud-runtime/src/runtime/mcp.ts';
        export { resolveTurnRole, workspaceRoleMentions } from './packages/cloud-runtime/src/runtime/agent-roles.ts';
        export { readWorkspaceProjects } from './packages/cloud-runtime/src/runtime/project-groups.ts';
        export {
          openSession,
          closeSession,
          stopSessions,
          setSessionWorkspaceRepo,
          actOnPendingInput,
          respondPermission,
          controlTurn,
          sendTurn,
          confirmTurn,
        } from './packages/cloud-runtime/src/runtime/session.ts';
      `,
      resolveDir: root,
      loader: 'ts',
    },
    bundle: true,
    format: 'esm',
    platform: 'browser',
    write: false,
    plugins: [
      {
        name: 'base64-wasm',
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
        },
      },
    ],
  });
  return import(
    `data:text/javascript;base64,${Buffer.from(`${bundle.outputFiles[0].text}\n// ${crypto.randomUUID()}`).toString('base64')}`
  );
}

/** Minimal HTTP Loro Streams server for real LoroRepo + StreamsTransportAdapter tests. */
async function startSyntheticStreamsServer(streams) {
  const requests = [];
  const pendingPolls = new Set();
  const server = http.createServer((req, res) => {
    const parsed = new URL(req.url ?? '/', 'http://127.0.0.1');
    const path = parsed.pathname;
    const prefix = '/ds/lody/';
    if (!path.startsWith(prefix)) {
      res.writeHead(404).end();
      return;
    }
    const rest = path.slice(prefix.length);
    const isBootstrap = rest.endsWith('/bootstrap');
    const streamId = decodeURIComponent(
      isBootstrap ? rest.slice(0, -'/bootstrap'.length) : rest,
    );
    const entry = streams.get(streamId);
    requests.push({
      method: req.method,
      streamId,
      kind: isBootstrap ? 'bootstrap' : 'read',
      offset: parsed.searchParams.get('offset'),
      live: parsed.searchParams.get('live'),
    });

    if (!entry) {
      res.writeHead(404, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify({ code: 'not_found' }));
      return;
    }

    if (entry.rateLimit) {
      res.writeHead(429, {
        'Content-Type': 'application/json',
        ...(entry.retryAfterSeconds
          ? { 'Retry-After': String(entry.retryAfterSeconds) }
          : {}),
      });
      res.end(JSON.stringify({ code: 'rate_limited' }));
      return;
    }

    const totalLen = entry.frames.reduce((acc, f) => acc + f.byteLength, 0);
    const tailOffset = padOffset(totalLen);

    if (req.method === 'HEAD') {
      res.writeHead(200, {
        'Stream-Next-Offset': tailOffset,
        'Stream-Up-To-Date': 'true',
      });
      res.end();
      return;
    }

    if (isBootstrap) {
      const boundary = 'lodytest';
      const chunks = [
        Buffer.from(
          `--${boundary}\r\nContent-Type: application/octet-stream\r\n\r\n`,
        ),
        Buffer.from('\r\n'),
      ];
      for (const frame of entry.frames) {
        chunks.push(
          Buffer.from(
            `--${boundary}\r\nContent-Type: application/octet-stream\r\n\r\n`,
          ),
        );
        chunks.push(Buffer.from(frame));
        chunks.push(Buffer.from('\r\n'));
      }
      chunks.push(Buffer.from(`--${boundary}--\r\n`));
      const body = Buffer.concat(chunks);
      res.writeHead(200, {
        'Content-Type': `multipart/mixed; boundary=${boundary}`,
        'Stream-Snapshot-Offset': '-1',
        'Stream-Next-Offset': tailOffset,
        'Stream-Up-To-Date': 'true',
      });
      res.end(body);
      return;
    }

    const requestedOffset = Number(parsed.searchParams.get('offset') ?? '0');
    const live = parsed.searchParams.get('live');
    let cursor = 0;
    const chunks = [];
    for (const frame of entry.frames) {
      const nextCursor = cursor + frame.byteLength;
      if (cursor >= requestedOffset) {
        chunks.push(frame);
      }
      cursor = nextCursor;
    }

    if (live === 'sse') {
      res.writeHead(200, {
        'Content-Type': 'text/event-stream',
        'Stream-SSE-Data-Encoding': 'base64',
        'Stream-Next-Offset': tailOffset,
        'Stream-Up-To-Date': 'true',
      });
      if (chunks.length > 0) {
        const b64 = Buffer.concat(chunks.map((c) => Buffer.from(c))).toString(
          'base64',
        );
        res.write(`event: data\ndata: ${b64}\n\n`);
      }
      res.write(
        `event: control\ndata: ${JSON.stringify({ streamNextOffset: tailOffset, upToDate: true })}\n\n`,
      );
      const timer = setTimeout(() => {
        pendingPolls.delete(cancel);
        if (!res.writableEnded) res.end();
      }, 250);
      const cancel = () => {
        clearTimeout(timer);
        if (!res.writableEnded) res.end();
      };
      pendingPolls.add(cancel);
      req.on('close', () => {
        pendingPolls.delete(cancel);
        clearTimeout(timer);
      });
      return;
    }

    if (chunks.length === 0 && live === 'long-poll') {
      const timer = setTimeout(() => {
        pendingPolls.delete(cancel);
        if (!res.writableEnded) {
          res.writeHead(204, {
            'Stream-Next-Offset': tailOffset,
            'Stream-Up-To-Date': 'true',
          });
          res.end();
        }
      }, 250);
      const cancel = () => {
        clearTimeout(timer);
        if (!res.writableEnded) res.end();
      };
      pendingPolls.add(cancel);
      req.on('close', () => {
        pendingPolls.delete(cancel);
        clearTimeout(timer);
      });
      return;
    }

    const payload = Buffer.concat(chunks.map((c) => Buffer.from(c)));
    res.writeHead(200, {
      'Content-Type': 'application/octet-stream',
      'Stream-Next-Offset': tailOffset,
      'Stream-Up-To-Date': 'true',
    });
    res.end(payload);
  });

  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  const address = server.address();
  const baseUrl = `http://127.0.0.1:${address.port}`;
  return {
    baseUrl,
    requests,
    async close() {
      for (const cancel of pendingPolls) cancel();
      pendingPolls.clear();
      await new Promise((resolve) => server.close(resolve));
    },
  };
}

test(
  'LoroRepo persists meta, workspace Flock, and session doc with cursors across restarts (zero /bootstrap on warm reopen)',
  { timeout: 30_000 },
  async (t) => {
    const prevIdb = globalThis.indexedDB;
    const prevRange = globalThis.IDBKeyRange;
    const idb = new IDBFactory();
    globalThis.indexedDB = idb;
    globalThis.IDBKeyRange = IDBKeyRange;
    t.after(() => {
      globalThis.indexedDB = prevIdb;
      globalThis.IDBKeyRange = prevRange;
    });

    const mod = await loadWorkspaceRepoModules();

    // Seed meta, workspace Flock, and session LoroDoc streams.
    const metaFlock = new Flock('seed-meta');
    metaFlock.set(['e', 'session-s1'], true);
    metaFlock.set(['m', 'session-s1', 'title'], 'Initial Title');
    metaFlock.commit();

    const wsFlock = new Flock('seed-ws');
    wsFlock.set(['pinSection', 'sec1'], {
      id: 'sec1',
      name: 'Urgent',
      orderKey: '80',
    });
    wsFlock.commit();

    const sessionDoc = new LoroDoc();
    const firstEntry = sessionDoc
      .getList('history')
      .pushContainer(new LoroMap());
    firstEntry.set('id', 'turn-1');
    firstEntry.set('role', 'user');
    sessionDoc.commit();

    const streams = new Map([
      ['w1:meta', { frames: [encodeFlockUpdateFrame(metaFlock.exportJson())] }],
      [
        'w1:wf:workspace',
        { frames: [encodeFlockUpdateFrame(wsFlock.exportJson())] },
      ],
      [
        'w1:s:s1',
        { frames: [encodeFrame(sessionDoc.export({ mode: 'update' }))] },
      ],
    ]);

    const server = await startSyntheticStreamsServer(streams);
    t.after(() => server.close());

    const getGrant = async () => ({
      token: 'tok-1',
      gatewayBaseUrl: server.baseUrl,
      expiresIn: 3600,
    });
    const suffix = `test-${crypto.randomUUID()}`;

    // --- Cold start ---
    const firstRepo = await mod.openWorkspaceRepo({
      accountId: 'u1',
      workspaceId: 'w1',
      getGrant,
      webSocketEnabled: false,
      storageSuffix: suffix,
    });
    const meta1 = await firstRepo.joinMeta();
    const ws1 = await firstRepo.joinFlock('w1:wf:workspace');
    const doc1 = await firstRepo.joinSessionDoc('s1');

    const [metaWait1, wsWait1, docWait1] = await Promise.all([
      meta1.subscription.waitFor({ phase: 'caught-up', timeoutMs: 10_000 }),
      ws1.subscription.waitFor({ phase: 'caught-up', timeoutMs: 10_000 }),
      doc1.subscription.waitFor({ phase: 'caught-up', timeoutMs: 10_000 }),
    ]);
    assert.equal(metaWait1.status, 'complete');
    assert.equal(wsWait1.status, 'complete');
    assert.equal(docWait1.status, 'complete');

    assert.equal(
      meta1.flock.get(['m', 'session-s1', 'title']),
      'Initial Title',
    );
    assert.equal(ws1.flock.get(['pinSection', 'sec1'])?.name, 'Urgent');
    assert.equal(doc1.doc.getList('history').toJSON()[0].id, 'turn-1');

    const coldBootstraps = server.requests.filter(
      (r) => r.kind === 'bootstrap',
    );
    assert.equal(
      coldBootstraps.filter((r) => r.streamId === 'w1:meta').length,
      1,
    );
    assert.equal(
      coldBootstraps.filter((r) => r.streamId === 'w1:wf:workspace').length,
      1,
    );
    assert.equal(
      coldBootstraps.filter((r) => r.streamId === 'w1:s:s1').length,
      1,
    );

    meta1.subscription.unsubscribe();
    ws1.subscription.unsubscribe();
    doc1.subscription.unsubscribe();
    await firstRepo.destroy();

    // Append incremental remote updates while client is offline.
    const wsV1 = wsFlock.version();
    wsFlock.set(['pinSection', 'sec2'], {
      id: 'sec2',
      name: 'Later',
      orderKey: '90',
    });
    wsFlock.commit();
    streams
      .get('w1:wf:workspace')
      .frames.push(encodeFlockUpdateFrame(wsFlock.exportJson(wsV1)));

    const docV1 = sessionDoc.version();
    const secondEntry = sessionDoc
      .getList('history')
      .pushContainer(new LoroMap());
    secondEntry.set('id', 'turn-2');
    secondEntry.set('role', 'assistant');
    sessionDoc.commit();
    streams
      .get('w1:s:s1')
      .frames.push(
        encodeFrame(sessionDoc.export({ mode: 'update', from: docV1 })),
      );

    // Clear request log before warm restart.
    server.requests.length = 0;

    // --- Warm restart (same IndexedDB) ---
    const secondRepo = await mod.openWorkspaceRepo({
      accountId: 'u1',
      workspaceId: 'w1',
      getGrant,
      webSocketEnabled: false,
      storageSuffix: suffix,
    });
    t.after(() => secondRepo.destroy());

    const meta2 = await secondRepo.joinMeta();
    const ws2 = await secondRepo.joinFlock('w1:wf:workspace');
    const doc2 = await secondRepo.joinSessionDoc('s1');

    const [metaWait2, wsWait2, docWait2] = await Promise.all([
      meta2.subscription.waitFor({ phase: 'caught-up', timeoutMs: 10_000 }),
      ws2.subscription.waitFor({ phase: 'caught-up', timeoutMs: 10_000 }),
      doc2.subscription.waitFor({ phase: 'caught-up', timeoutMs: 10_000 }),
    ]);
    assert.equal(metaWait2.status, 'complete');
    assert.equal(wsWait2.status, 'complete');
    assert.equal(docWait2.status, 'complete');

    // Persisted state + incremental catch-up updates both present.
    assert.equal(
      meta2.flock.get(['m', 'session-s1', 'title']),
      'Initial Title',
    );
    assert.equal(ws2.flock.get(['pinSection', 'sec1'])?.name, 'Urgent');
    assert.equal(ws2.flock.get(['pinSection', 'sec2'])?.name, 'Later');
    assert.deepEqual(
      doc2.doc
        .getList('history')
        .toJSON()
        .map((e) => e.id),
      ['turn-1', 'turn-2'],
    );

    // ZERO /bootstrap requests on warm restart!
    const warmBootstraps = server.requests.filter(
      (r) => r.kind === 'bootstrap',
    );
    assert.deepEqual(
      warmBootstraps,
      [],
      `Expected 0 /bootstrap calls on warm restart, got: ${JSON.stringify(warmBootstraps)}`,
    );

    // One-shot cached openSettings via LoroRepo also issues 0 /bootstrap calls
    // for both :wf:workspace and :meta.
    mod.setSettingsWorkspaceRepo(() => secondRepo);
    t.after(() => mod.setSettingsWorkspaceRepo(undefined));
    const settingsRead = await mod.openSettings(
      'w1:wf:workspace',
      getGrant,
      AbortSignal.timeout(5_000),
      { cached: true },
    );
    assert.equal(settingsRead.flock.get(['pinSection', 'sec2'])?.name, 'Later');
    const metaRead = await mod.openSettings(
      'w1:meta',
      getGrant,
      AbortSignal.timeout(5_000),
      { cached: true },
    );
    assert.equal(
      metaRead.flock.get(['m', 'session-s1', 'title']),
      'Initial Title',
    );
    assert.deepEqual(
      server.requests.filter((r) => r.kind === 'bootstrap'),
      [],
    );

    meta2.subscription.unsubscribe();
    ws2.subscription.unsubscribe();
    doc2.subscription.unsubscribe();
  },
);

test('live workspaceReplica serves MCP selection, role resolution, mentions, and projects with zero /bootstrap calls', async () => {
  const mod = await loadWorkspaceRepoModules();
  const wsFlock = new Flock('live-ws');
  const projectId = '11111111-1111-4111-8111-111111111111';
  wsFlock.set(['mcpServer', 'srv1'], {
    v: 1,
    id: 'srv1',
    name: 'Docs',
    transport: 'http',
    connection: {
      transport: 'http',
      url: 'https://mcp.example.test',
    },
    enabledByDefault: true,
    createdAt: 1,
    updatedAt: 1,
  });
  wsFlock.set(['projectMcpDefault', 'p1'], {
    projectId: 'p1',
    mcpServerIds: ['srv1'],
  });
  wsFlock.set(['agentRole', 'r1'], {
    v: 1,
    id: 'r1',
    ownerUserId: 'u1',
    visibility: 'workspace',
    name: 'Reviewer',
    description: 'Checks diffs',
    promptPrefix: 'Review carefully.',
    machineId: 'm1',
    agentConfigId: 'a1',
    runConfig: { modelId: 'gpt' },
    revision: 2,
    createdAt: 1,
    updatedAt: 2,
  });
  wsFlock.set(['project', projectId], {
    v: 1,
    id: projectId,
    name: 'Monorepo',
    ownerUserId: 'u1',
    createdAtMs: 1,
    revision: 1,
    members: [
      {
        id: 'repo1',
        source: { kind: 'github', repoFullName: 'acme/repo' },
        placement: { kind: 'root', dir: 'repo' },
      },
    ],
  });
  wsFlock.commit();

  let grantCalls = 0;
  const forbiddenGrant = async () => {
    grantCalls++;
    throw new Error('should not hit network when workspaceReplica is synced');
  };
  const syncedReplica = () => ({ flock: wsFlock, synced: true });

  const mcpIds = await mod.sessionMcpSelection(
    'w1',
    undefined,
    forbiddenGrant,
    AbortSignal.timeout(5_000),
    syncedReplica,
    'p1',
  );
  assert.deepEqual(mcpIds, ['srv1']);

  const role = await mod.resolveTurnRole(
    {
      workspaceId: 'w1',
      roleId: 'r1',
      userId: 'u1',
      machineId: 'm1',
      agentConfigId: 'a1',
    },
    forbiddenGrant,
    AbortSignal.timeout(5_000),
    undefined,
    syncedReplica,
  );
  assert.equal(role.id, 'r1');
  assert.equal(role.promptPrefix, 'Review carefully.');

  const machineFlock = new Flock('live-m1');
  machineFlock.set(['agentConfig', 'a1'], {
    id: 'a1',
    machineId: 'm1',
    name: 'Codex',
    agentType: 'codex',
    cliType: 'builtin',
  });
  machineFlock.commit();
  const mentions = await mod.workspaceRoleMentions(
    'w1',
    'u1',
    new Map([['m1', machineFlock]]),
    forbiddenGrant,
    () => ({ state: 'live', onlineMachineIds: ['m1'] }),
    { m1: 'Mac' },
    undefined,
    new Set(),
    syncedReplica,
  );
  assert.deepEqual(
    mentions.items.map((r) => r.name),
    ['Reviewer'],
  );

  const projects = await mod.readWorkspaceProjects(
    'w1',
    forbiddenGrant,
    AbortSignal.timeout(5_000),
    syncedReplica,
  );
  assert.deepEqual(
    projects.map((p) => p.id),
    [projectId],
  );
  assert.equal(grantCalls, 0);
});

test('openSettings deduplicates concurrent cached reads and refuses to hammer /bootstrap on rate_limited', async (t) => {
  const mod = await loadWorkspaceRepoModules();
  const streams = new Map([
    [
      'w-rl:wf:workspace',
      { frames: [], rateLimit: true, retryAfterSeconds: 60 },
    ],
    ['w-dedup:wf:workspace', { frames: [] }],
  ]);
  const server = await startSyntheticStreamsServer(streams);
  t.after(() => server.close());
  const getGrant = async () => ({
    token: 'tok',
    gatewayBaseUrl: server.baseUrl,
    expiresIn: 3600,
  });

  // 1. rate_limited with 60s Retry-After fails fast after 1 attempt (not 3 retries in 1s).
  await assert.rejects(
    mod.openSettings(
      'w-rl:wf:workspace',
      getGrant,
      AbortSignal.timeout(5_000),
      { cached: true },
    ),
    /rate_limited/,
  );
  assert.equal(
    server.requests.filter((r) => r.streamId === 'w-rl:wf:workspace').length,
    1,
  );

  // 2. Concurrent cached reads deduplicate into 1 bootstrap request.
  await Promise.all([
    mod.openSettings(
      'w-dedup:wf:workspace',
      getGrant,
      AbortSignal.timeout(5_000),
      { cached: true },
    ),
    mod.openSettings(
      'w-dedup:wf:workspace',
      getGrant,
      AbortSignal.timeout(5_000),
      { cached: true },
    ),
    mod.openSettings(
      'w-dedup:wf:workspace',
      getGrant,
      AbortSignal.timeout(5_000),
      { cached: true },
    ),
  ]);
  assert.equal(
    server.requests.filter(
      (r) => r.streamId === 'w-dedup:wf:workspace' && r.kind === 'bootstrap',
    ).length,
    1,
  );
});

test('ResilientRemoteCursorStore times out on a wedged primary store and degrades to in-memory', async () => {
  const mod = await loadWorkspaceRepoModules();
  const store = mod.createResilientRemoteCursorStore({
    dbName: 'wedged-test',
    timeoutMs: 30,
    locks: undefined,
    createPrimaryStore: () => ({
      load: () => new Promise(() => {}),
      save: () => new Promise(() => {}),
      delete: () => new Promise(() => {}),
    }),
  });
  const cursor = {
    streamUrl: 'https://example.invalid/ds/lody/w1:s:s1',
    nextOffset: padOffset(42),
    serverLowerBoundVersion: {},
  };
  assert.equal(await store.load(cursor.streamUrl), null);
  await store.save(cursor);
  assert.deepEqual(await store.load(cursor.streamUrl), cursor);
  await store.delete(cursor.streamUrl);
  assert.equal(await store.load(cursor.streamUrl), null);
});

test('getLoroStreamsShardUrls validates shardHostSuffix and builds per-traffic pools', async () => {
  const mod = await loadWorkspaceRepoModules();
  assert.equal(
    mod.getLoroStreamsShardUrls('https://gateway.example', undefined),
    undefined,
  );
  assert.equal(
    mod.getLoroStreamsShardUrls('https://gateway.example', 'not a host/bad'),
    undefined,
  );
  const pools = mod.getLoroStreamsShardUrls(
    'https://gateway.example',
    'streams.example.test',
  );
  assert.deepEqual(pools.bootstrap, [
    'https://control-a.streams.example.test',
    'https://control-b.streams.example.test',
    'https://control-c.streams.example.test',
  ]);
  assert.deepEqual(pools.largePost, [
    'https://write-a.streams.example.test',
    'https://write-b.streams.example.test',
    'https://write-c.streams.example.test',
    'https://write-d.streams.example.test',
  ]);
  assert.deepEqual(pools.other, [
    'https://api-a.streams.example.test',
    'https://api-b.streams.example.test',
  ]);
});

test('stageFlockAppend reuses one stable staging peer and isolates failed appends', async () => {
  const mod = await loadWorkspaceRepoModules();
  const live = new Flock('live-peer');
  const appended = [];
  let shouldFail = false;
  const client = {
    async append(req) {
      if (shouldFail) {
        return {
          ok: false,
          result: { code: 'rate_limited', retryAfterMs: 5000 },
        };
      }
      appended.push(req.part.body);
      return { ok: true, result: { nextOffset: padOffset(appended.length) } };
    },
  };

  for (let i = 0; i < 5; i++) {
    await mod.stageFlockAppend(live, client, (staged) => {
      staged.set(['item', `k${i}`], i);
    });
  }
  const versionPeers = Object.keys(live.version());
  assert.equal(
    versionPeers.length,
    1,
    `Expected exactly 1 staging peer across 5 writes, got: ${JSON.stringify(versionPeers)}`,
  );
  assert.notEqual(versionPeers[0], 'live-peer');
  assert.equal(live.get(['item', 'k4']), 4);

  // Failed append leaves live Flock completely untouched.
  shouldFail = true;
  await assert.rejects(
    mod.stageFlockAppend(live, client, (staged) => {
      staged.set(['item', 'failed'], true);
    }),
    /rate_limited/,
  );
  assert.equal(live.get(['item', 'failed']), undefined);
});

test('openSettings decouples concurrent caller aborts and preserves cache on catchUp rate_limited', async (t) => {
  const mod = await loadWorkspaceRepoModules();
  const wsFlock = new Flock('seed-abort');
  wsFlock.set(['k'], 'v1');
  wsFlock.commit();

  const streams = new Map([
    [
      'w-abort:wf:workspace',
      { frames: [encodeFlockUpdateFrame(wsFlock.exportJson())] },
    ],
  ]);
  const server = await startSyntheticStreamsServer(streams);
  t.after(() => server.close());

  let releaseFirstGrant;
  let grantCalls = 0;
  const slowGrant = async () => {
    grantCalls += 1;
    if (grantCalls === 1) {
      await new Promise((resolve) => {
        releaseFirstGrant = resolve;
      });
    }
    return { token: 'tok', gatewayBaseUrl: server.baseUrl, expiresIn: 3600 };
  };

  // Start two concurrent cached reads; abort caller 1 before grant finishes.
  const c1 = new AbortController();
  const c2 = new AbortController();
  const p1 = mod.openSettings('w-abort:wf:workspace', slowGrant, c1.signal, {
    cached: true,
  });
  const p2 = mod.openSettings('w-abort:wf:workspace', slowGrant, c2.signal, {
    cached: true,
  });
  c1.abort(new Error('caller1_aborted'));
  await assert.rejects(p1, /caller1_aborted/);
  releaseFirstGrant();
  const r2 = await p2;
  assert.equal(r2.flock.get(['k']), 'v1');
  assert.equal(
    server.requests.filter(
      (r) => r.streamId === 'w-abort:wf:workspace' && r.kind === 'bootstrap',
    ).length,
    1,
  );

  // Now simulate 429 on catchUp: cached replica must be preserved and ZERO extra /bootstrap issued.
  server.requests.length = 0;
  streams.get('w-abort:wf:workspace').rateLimit = true;
  streams.get('w-abort:wf:workspace').retryAfterSeconds = 60;
  await assert.rejects(
    mod.openSettings(
      'w-abort:wf:workspace',
      slowGrant,
      AbortSignal.timeout(5_000),
      { cached: true },
    ),
    /rate_limited/,
  );
  assert.deepEqual(
    server.requests.filter((r) => r.kind === 'bootstrap'),
    [],
  );

  // Once 429 clears, the preserved cached replica catches up incrementally with 0 /bootstrap.
  streams.get('w-abort:wf:workspace').rateLimit = false;
  server.requests.length = 0;
  const r3 = await mod.openSettings(
    'w-abort:wf:workspace',
    slowGrant,
    AbortSignal.timeout(5_000),
    { cached: true },
  );
  assert.equal(r3.flock.get(['k']), 'v1');
  assert.deepEqual(
    server.requests.filter((r) => r.kind === 'bootstrap'),
    [],
  );
});

test(
  'LoroRepo session survives in-place recovery sync without disconnecting and unloads cleanly across reopen',
  { timeout: 30_000 },
  async (t) => {
    const prevIdb = globalThis.indexedDB;
    const prevRange = globalThis.IDBKeyRange;
    const idb = new IDBFactory();
    globalThis.indexedDB = idb;
    globalThis.IDBKeyRange = IDBKeyRange;
    t.after(() => {
      mod?.stopSessions();
      mod?.setSessionWorkspaceRepo(undefined);
      globalThis.indexedDB = prevIdb;
      globalThis.IDBKeyRange = prevRange;
    });

    const mod = await loadWorkspaceRepoModules();

    const doc = new LoroDoc();
    const turn1 = doc.getList('history').pushContainer(new LoroMap());
    turn1.set('id', 'u-1');
    turn1.set('role', 'user');
    turn1.set('userId', 'u1');
    turn1.set('status', 'handled');
    turn1.set('content', 'hello');
    doc.commit();

    const streams = new Map([
      ['w1:s:s1', { frames: [encodeFrame(doc.export({ mode: 'update' }))] }],
    ]);
    const server = await startSyntheticStreamsServer(streams);
    t.after(() => server.close());

    const getGrant = async () => ({
      token: 'tok-1',
      gatewayBaseUrl: server.baseUrl,
      expiresIn: 3600,
    });
    const repo = await mod.openWorkspaceRepo({
      accountId: 'u1',
      workspaceId: 'w1',
      getGrant,
      webSocketEnabled: false,
      storageSuffix: `session-lifecycle-${crypto.randomUUID()}`,
    });
    t.after(() => repo.destroy());

    // 1. Direct LoroRepo syncDoc in-place keeps live room joined & receives next update.
    const joined = await repo.joinSessionDoc('s1');
    const statuses = [];
    const unsubStatus = joined.subscription.onStatusChange((s) =>
      statuses.push(s),
    );
    const caughtUp = await joined.subscription.waitFor({
      phase: 'caught-up',
      timeoutMs: 10_000,
    });
    assert.equal(caughtUp.status, 'complete');

    const v1 = doc.version();
    const turn2 = doc.getList('history').pushContainer(new LoroMap());
    turn2.set('id', 'a-1');
    turn2.set('role', 'assistant');
    turn2.set('content', 'reply');
    doc.commit();
    streams
      .get('w1:s:s1')
      .frames.push(encodeFrame(doc.export({ mode: 'update', from: v1 })));

    const syncRes = await repo.transport.syncDoc('session-s1', joined.doc);
    assert.equal(syncRes.ok, true);
    assert.equal(
      statuses.includes('disconnected'),
      false,
      `In-place syncDoc must not disconnect live subscription: ${JSON.stringify(statuses)}`,
    );
    assert.deepEqual(
      joined.doc
        .getList('history')
        .toJSON()
        .map((e) => e.id),
      ['u-1', 'a-1'],
    );
    unsubStatus();
    joined.subscription.unsubscribe();
    await repo.unloadSessionDoc('s1');

    // 2. openSession -> closeSession (unloads via repo.unloadDoc, no UAF) -> reopen with 0 /bootstrap.
    server.requests.length = 0;
    mod.setSessionWorkspaceRepo(() => repo);
    const events = [];
    await mod.openSession(
      's1',
      'w1',
      getGrant,
      (ev) => events.push(ev),
      async () => {},
    );
    const deadline = Date.now() + 5_000;
    while (
      Date.now() < deadline &&
      !events.some((e) => e.type === 'session' && e.synced === true)
    ) {
      await new Promise((r) => setTimeout(r, 20));
    }
    assert.ok(
      events.some((e) => e.type === 'session' && e.synced === true),
      'Expected session to reach live via LoroRepo',
    );
    assert.deepEqual(
      server.requests.filter((r) => r.kind === 'bootstrap'),
      [],
      'Expected 0 /bootstrap after warm unload + reopen',
    );

    // 3. actOnPendingInput (recoverLoroInput) syncs in-place without triggering /bootstrap or breaking session.
    const rec = await mod.actOnPendingInput('s1', 'u-1', 'retry', () => ({
      userId: 'u1',
      machineId: 'm1',
      latestUserMsgId: 'u-1',
      dispatchesInput: true,
    }));
    assert.equal(rec.state, 'settled');
    assert.deepEqual(
      server.requests.filter((r) => r.kind === 'bootstrap'),
      [],
    );

    // 4. Close (unloads doc) and immediately reopen cleanly (no UAF, 0 /bootstrap).
    mod.closeSession();
    events.length = 0;
    await mod.openSession(
      's1',
      'w1',
      getGrant,
      (ev) => events.push(ev),
      async () => {},
    );
    const deadline2 = Date.now() + 5_000;
    while (
      Date.now() < deadline2 &&
      !events.some((e) => e.type === 'session' && e.synced === true)
    ) {
      await new Promise((r) => setTimeout(r, 20));
    }
    assert.ok(
      events.some((e) => e.type === 'session' && e.synced === true),
      'Expected reopened session to reach live without UAF',
    );
    assert.deepEqual(
      server.requests.filter((r) => r.kind === 'bootstrap'),
      [],
    );
  },
);

test('openWorkspaceRepo throws WorkspaceRepoStorageError when IndexedDB open hangs past timeout', async (t) => {
  const prevIdb = globalThis.indexedDB;
  const prevRange = globalThis.IDBKeyRange;
  globalThis.indexedDB = {
    open() {
      return {};
    },
  };
  globalThis.IDBKeyRange = IDBKeyRange;
  t.after(() => {
    globalThis.indexedDB = prevIdb;
    globalThis.IDBKeyRange = prevRange;
  });

  const mod = await loadWorkspaceRepoModules();
  await assert.rejects(
    mod.openWorkspaceRepo({
      accountId: 'u1',
      workspaceId: 'w1',
      getGrant: async () => ({
        token: 'tok',
        gatewayBaseUrl: 'http://127.0.0.1:1',
        expiresIn: 3600,
      }),
      webSocketEnabled: false,
      openTimeoutMs: 40,
      storageSuffix: `hung-${crypto.randomUUID()}`,
    }),
    (error) => mod.isWorkspaceRepoStorageError(error),
  );
});

test('ResilientRemoteCursorStore recovers primary persistence after transient failures and cooldown', async () => {
  const mod = await loadWorkspaceRepoModules();
  let wedged = true;
  const persisted = new Map();
  const store = mod.createResilientRemoteCursorStore({
    dbName: 'recover-test',
    timeoutMs: 25,
    cooldownMs: 40,
    maxConsecutiveFailures: 2,
    locks: undefined,
    createPrimaryStore: () => ({
      load: async (url) => {
        if (wedged) return new Promise(() => {});
        return persisted.get(url) ?? null;
      },
      save: async (cursor) => {
        if (wedged) return new Promise(() => {});
        persisted.set(cursor.streamUrl, cursor);
      },
      delete: async (url) => {
        if (wedged) return new Promise(() => {});
        persisted.delete(url);
      },
    }),
  });
  const url = 'https://example.invalid/ds/lody/w1:s:s-recover';
  const c1 = {
    streamUrl: url,
    nextOffset: padOffset(10),
    serverLowerBoundVersion: {},
  };
  const c2 = {
    streamUrl: url,
    nextOffset: padOffset(20),
    serverLowerBoundVersion: {},
  };

  // Two consecutive timeouts fail open to memory and enter cooldown.
  assert.equal(await store.load(url), null);
  await store.save(c1);
  assert.equal(persisted.size, 0);
  // During cooldown, fallback still serves c1 immediately without hanging.
  assert.deepEqual(await store.load(url), c1);

  // Fault clears + cooldown expires -> next save persists to primary again.
  wedged = false;
  await new Promise((r) => setTimeout(r, 55));
  await store.save(c2);
  assert.deepEqual(persisted.get(url), c2);
  assert.deepEqual(await store.load(url), c2);
});

test(
  'same-tick close + reopen on LoroRepo does not unload successor doc, and terminal room error auto-recovers',
  { timeout: 15_000 },
  async (t) => {
    const mod = await loadWorkspaceRepoModules();
    t.after(() => {
      mod.stopSessions();
      mod.setSessionWorkspaceRepo(undefined);
    });

    const doc = new LoroDoc();
    const u1 = doc.getList('history').pushContainer(new LoroMap());
    u1.set('id', 'u-1');
    u1.set('role', 'user');
    u1.set('content', 'hi');
    doc.commit();

    let joinCount = 0;
    let unloadCount = 0;
    let statusCb;
    let unsubCount = 0;

    const fakeRepo = {
      accountId: 'u1',
      workspaceId: 'w1',
      gatewayBaseUrl: 'http://127.0.0.1:1',
      destroyed: () => false,
      async joinSessionDoc() {
        joinCount += 1;
        return {
          doc,
          subscription: {
            onStatusChange(cb) {
              statusCb = cb;
              cb('joined');
              return () => {
                if (statusCb === cb) statusCb = undefined;
              };
            },
            async waitFor() {
              return { status: 'complete' };
            },
            unsubscribe() {
              unsubCount += 1;
            },
          },
        };
      },
      async unloadSessionDoc() {
        unloadCount += 1;
      },
      async persistSessionDoc() {},
    };

    const getGrant = async () => ({
      token: 'tok-1',
      gatewayBaseUrl: 'http://127.0.0.1:1',
      expiresIn: 3600,
    });
    mod.setSessionWorkspaceRepo(() => fakeRepo);

    const events = [];
    await mod.openSession(
      's-reopen',
      'w1',
      getGrant,
      (ev) => events.push(ev),
      async () => {},
    );
    const waitLive = async () => {
      const deadline = Date.now() + 6_000;
      while (
        Date.now() < deadline &&
        !events.some((e) => e.type === 'session' && e.synced === true)
      ) {
        await new Promise((r) => setTimeout(r, 15));
      }
      assert.ok(events.some((e) => e.type === 'session' && e.synced === true));
    };
    await waitLive();
    assert.equal(joinCount, 1);

    // 1. Same-tick close + reopen: delayed cleanup from old SessionState must
    // NOT call unloadSessionDoc while successor owns the same repo/session.
    events.length = 0;
    mod.closeSession();
    await mod.openSession(
      's-reopen',
      'w1',
      getGrant,
      (ev) => events.push(ev),
      async () => {},
    );
    await waitLive();
    await new Promise((r) => setTimeout(r, 30));
    assert.equal(
      unloadCount,
      0,
      'Old SessionState cleanup must not unload a reopened successor on the same repo',
    );
    assert.equal(joinCount, 2);

    // 2a. Transient 'error' that self-heals to 'joined' within the grace window
    // (e.g. StreamsCrdt enterPersistenceDegraded) must NOT tear down the live room.
    events.length = 0;
    const prevUnsubsBeforeTransient = unsubCount;
    statusCb?.('error');
    await new Promise((r) => setTimeout(r, 50));
    statusCb?.('joined');
    await new Promise((r) => setTimeout(r, 50));
    assert.equal(
      joinCount,
      2,
      'Transient error recovering to joined must not tear down and rejoin the live room',
    );
    assert.equal(
      unsubCount,
      prevUnsubsBeforeTransient,
      'Transient error recovering to joined must keep the existing subscription',
    );

    // 2b. Sustained terminal 'error' after initial sync triggers automatic teardown + rejoin
    // once the transient error grace window expires.
    events.length = 0;
    const prevUnsubs = unsubCount;
    statusCb?.('error');
    const rejoinDeadline = Date.now() + 6_000;
    while (Date.now() < rejoinDeadline && joinCount < 3) {
      await new Promise((r) => setTimeout(r, 25));
    }
    await waitLive();
    assert.ok(
      joinCount >= 3,
      `Expected automatic rejoin after terminal room error, joinCount=${joinCount}`,
    );
    assert.ok(
      unsubCount > prevUnsubs,
      'Expected old subscription to be unsubscribed',
    );

    // 3. Hanging unload on old repo instance must NOT block reopen on a new repo instance.
    let resolveHungUnload;
    const hungRepo = {
      ...fakeRepo,
      unloadSessionDoc() {
        return new Promise((resolve) => {
          resolveHungUnload = resolve;
        });
      },
    };
    mod.stopSessions();
    mod.setSessionWorkspaceRepo(() => hungRepo);
    events.length = 0;
    await mod.openSession(
      's-isolated',
      'w1',
      getGrant,
      (ev) => events.push(ev),
      async () => {},
    );
    await waitLive();
    mod.closeSession();
    await new Promise((r) => setTimeout(r, 20));

    // Switch to a fresh repo instance for the same workspace/session id.
    const freshRepo = { ...fakeRepo };
    mod.setSessionWorkspaceRepo(() => freshRepo);
    events.length = 0;
    await mod.openSession(
      's-isolated',
      'w1',
      getGrant,
      (ev) => events.push(ev),
      async () => {},
    );
    await waitLive();
    resolveHungUnload?.();
  },
);

/** In-memory SQLite host mirroring Swift RepoSqliteStore schema, triggers, and RPC contract. */
function createSqliteRepoHost() {
  const db = new DatabaseSync(':memory:');
  db.exec(`
    CREATE TABLE docs (
      scope TEXT NOT NULL,
      doc_id TEXT NOT NULL,
      snapshot BLOB NOT NULL,
      updated_at INTEGER NOT NULL,
      snapshot_digest TEXT NOT NULL,
      PRIMARY KEY (scope, doc_id)
    );
    CREATE TABLE doc_updates (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      scope TEXT NOT NULL,
      doc_id TEXT NOT NULL,
      update_data BLOB NOT NULL,
      created_at INTEGER NOT NULL
    );
    CREATE TABLE flock_docs (
      scope TEXT NOT NULL,
      flock_doc_id TEXT NOT NULL,
      snapshot BLOB NOT NULL,
      updated_at INTEGER NOT NULL,
      snapshot_digest TEXT NOT NULL,
      PRIMARY KEY (scope, flock_doc_id)
    );
    CREATE TABLE flock_doc_updates (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      scope TEXT NOT NULL,
      flock_doc_id TEXT NOT NULL,
      update_data BLOB NOT NULL,
      created_at INTEGER NOT NULL
    );
    CREATE TABLE meta_snapshot (
      scope TEXT PRIMARY KEY,
      snapshot BLOB NOT NULL,
      updated_at INTEGER NOT NULL,
      snapshot_digest TEXT NOT NULL
    );
    CREATE TABLE meta_updates (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      scope TEXT NOT NULL,
      update_data BLOB NOT NULL,
      created_at INTEGER NOT NULL
    );
    CREATE TABLE doc_cursor_urls (
      scope TEXT NOT NULL,
      doc_id TEXT NOT NULL,
      stream_url TEXT NOT NULL,
      PRIMARY KEY (scope, doc_id, stream_url)
    );
    CREATE TABLE remote_cursors (
      scope TEXT NOT NULL,
      stream_url TEXT NOT NULL,
      cursor_json TEXT NOT NULL,
      updated_at_ms INTEGER NOT NULL,
      PRIMARY KEY (scope, stream_url)
    );
    CREATE TABLE replica_checkpoints (
      scope TEXT NOT NULL,
      resource_key TEXT NOT NULL,
      generation TEXT NOT NULL,
      cursors_json TEXT NOT NULL,
      updated_at_ms INTEGER NOT NULL,
      PRIMARY KEY (scope, resource_key)
    );
    CREATE TABLE incomplete_recovery (
      scope TEXT NOT NULL,
      stream_url TEXT NOT NULL,
      record_json TEXT NOT NULL,
      updated_at_ms INTEGER NOT NULL,
      PRIMARY KEY (scope, stream_url)
    );
    CREATE TRIGGER flock_docs_invalidate_checkpoint
    AFTER DELETE ON flock_docs
    BEGIN
      DELETE FROM replica_checkpoints
      WHERE scope = OLD.scope AND resource_key = 'flock:' || OLD.flock_doc_id;
    END;
    CREATE TRIGGER meta_snapshot_invalidate_checkpoint
    AFTER DELETE ON meta_snapshot
    BEGIN
      DELETE FROM replica_checkpoints
      WHERE scope = OLD.scope AND resource_key = 'meta';
    END;
  `);
  const sha = (buf) => crypto.createHash('sha256').update(buf).digest('hex');
  const scopeOf = (p) => `${p.accountId}\x1f${p.workspaceId}`;
  const keyOf = (id) => (id ? `flock:${id}` : 'meta');
  const b64 = (buf) => Buffer.from(buf).toString('base64');
  const fromB64 = (str) => Buffer.from(str, 'base64');
  let failWritesWith = null;

  const callHost = async (params) => {
    const scope = scopeOf(params);
    const now = Date.now();
    switch (params.operation) {
      case 'loadDoc': {
        const row = db
          .prepare(
            'SELECT snapshot, snapshot_digest FROM docs WHERE scope = ? AND doc_id = ?',
          )
          .get(scope, params.docId);
        const updates = db
          .prepare(
            'SELECT id, update_data FROM doc_updates WHERE scope = ? AND doc_id = ? ORDER BY id',
          )
          .all(scope, params.docId)
          .map((r) => ({ id: Number(r.id), data: b64(r.update_data) }));
        return {
          ...(row
            ? {
                snapshot: b64(row.snapshot),
                snapshotDigest: row.snapshot_digest,
              }
            : {}),
          updates,
        };
      }
      case 'saveDocSnapshot': {
        if (failWritesWith) throw failWritesWith;
        const buf = fromB64(params.snapshot);
        const digest = sha(buf);
        db.prepare(
          `INSERT INTO docs (scope, doc_id, snapshot, updated_at, snapshot_digest)
           VALUES (?, ?, ?, ?, ?)
           ON CONFLICT(scope, doc_id) DO UPDATE SET
             snapshot = excluded.snapshot, updated_at = excluded.updated_at, snapshot_digest = excluded.snapshot_digest`,
        ).run(scope, params.docId, buf, now, digest);
        if (params.deleteUpdatesUpTo > 0) {
          db.prepare(
            'DELETE FROM doc_updates WHERE scope = ? AND doc_id = ? AND id <= ?',
          ).run(scope, params.docId, params.deleteUpdatesUpTo);
        }
        return { snapshotDigest: digest };
      }
      case 'deleteDoc': {
        if (failWritesWith) throw failWritesWith;
        db.prepare('DELETE FROM docs WHERE scope = ? AND doc_id = ?').run(
          scope,
          params.docId,
        );
        db.prepare(
          'DELETE FROM doc_updates WHERE scope = ? AND doc_id = ?',
        ).run(scope, params.docId);
        db.prepare(
          'DELETE FROM doc_cursor_urls WHERE scope = ? AND doc_id = ?',
        ).run(scope, params.docId);
        return {};
      }
      case 'captureReplica': {
        const resourceKey = keyOf(params.flockDocId);
        let checkpoint;
        if (params.createCheckpoint) {
          let row = db
            .prepare(
              'SELECT generation, cursors_json FROM replica_checkpoints WHERE scope = ? AND resource_key = ?',
            )
            .get(scope, resourceKey);
          if (!row) {
            const gen = crypto.randomUUID();
            db.prepare(
              'INSERT INTO replica_checkpoints (scope, resource_key, generation, cursors_json, updated_at_ms) VALUES (?, ?, ?, ?, ?)',
            ).run(scope, resourceKey, gen, '[]', now);
            row = { generation: gen, cursors_json: '[]' };
          }
          checkpoint = {
            generation: row.generation,
            cursorsJson: row.cursors_json,
          };
        }
        const snap = params.flockDocId
          ? db
              .prepare(
                'SELECT snapshot, snapshot_digest FROM flock_docs WHERE scope = ? AND flock_doc_id = ?',
              )
              .get(scope, params.flockDocId)
          : db
              .prepare(
                'SELECT snapshot, snapshot_digest FROM meta_snapshot WHERE scope = ?',
              )
              .get(scope);
        const updates = (
          params.flockDocId
            ? db
                .prepare(
                  'SELECT id, update_data FROM flock_doc_updates WHERE scope = ? AND flock_doc_id = ? ORDER BY id',
                )
                .all(scope, params.flockDocId)
            : db
                .prepare(
                  'SELECT id, update_data FROM meta_updates WHERE scope = ? ORDER BY id',
                )
                .all(scope)
        ).map((r) => ({ id: Number(r.id), data: b64(r.update_data) }));
        return {
          ...(snap
            ? {
                snapshot: b64(snap.snapshot),
                snapshotDigest: snap.snapshot_digest,
              }
            : {}),
          updates,
          ...(checkpoint ? { checkpoint } : {}),
        };
      }
      case 'compactFlock': {
        if (failWritesWith) throw failWritesWith;
        const buf = fromB64(params.snapshot);
        const digest = sha(buf);
        if (params.flockDocId) {
          const cur = db
            .prepare(
              'SELECT snapshot_digest FROM flock_docs WHERE scope = ? AND flock_doc_id = ?',
            )
            .get(scope, params.flockDocId);
          if (params.hadSnapshot) {
            if (!cur || cur.snapshot_digest !== params.expectedDigest)
              return { applied: false };
          } else if (cur) {
            return { applied: false };
          }
          db.prepare(
            `INSERT INTO flock_docs (scope, flock_doc_id, snapshot, updated_at, snapshot_digest)
             VALUES (?, ?, ?, ?, ?)
             ON CONFLICT(scope, flock_doc_id) DO UPDATE SET
               snapshot = excluded.snapshot, updated_at = excluded.updated_at, snapshot_digest = excluded.snapshot_digest`,
          ).run(scope, params.flockDocId, buf, now, digest);
          if (params.maxUpdateId > 0) {
            db.prepare(
              'DELETE FROM flock_doc_updates WHERE scope = ? AND flock_doc_id = ? AND id <= ?',
            ).run(scope, params.flockDocId, params.maxUpdateId);
          }
          return { snapshotDigest: digest, applied: true };
        }
        const cur = db
          .prepare('SELECT snapshot_digest FROM meta_snapshot WHERE scope = ?')
          .get(scope);
        if (params.hadSnapshot) {
          if (!cur || cur.snapshot_digest !== params.expectedDigest)
            return { applied: false };
        } else if (cur) {
          return { applied: false };
        }
        db.prepare(
          `INSERT INTO meta_snapshot (scope, snapshot, updated_at, snapshot_digest)
           VALUES (?, ?, ?, ?)
           ON CONFLICT(scope) DO UPDATE SET
             snapshot = excluded.snapshot, updated_at = excluded.updated_at, snapshot_digest = excluded.snapshot_digest`,
        ).run(scope, buf, now, digest);
        if (params.maxUpdateId > 0) {
          db.prepare(
            'DELETE FROM meta_updates WHERE scope = ? AND id <= ?',
          ).run(scope, params.maxUpdateId);
        }
        return { snapshotDigest: digest, applied: true };
      }
      case 'deleteFlockDoc': {
        if (failWritesWith) throw failWritesWith;
        db.prepare(
          'DELETE FROM flock_docs WHERE scope = ? AND flock_doc_id = ?',
        ).run(scope, params.flockDocId);
        db.prepare(
          'DELETE FROM flock_doc_updates WHERE scope = ? AND flock_doc_id = ?',
        ).run(scope, params.flockDocId);
        db.prepare(
          'DELETE FROM replica_checkpoints WHERE scope = ? AND resource_key = ?',
        ).run(scope, keyOf(params.flockDocId));
        return {};
      }
      case 'writeCheckpoint': {
        if (failWritesWith) throw failWritesWith;
        const resourceKey = keyOf(params.flockDocId);
        const row = db
          .prepare(
            'SELECT generation, cursors_json FROM replica_checkpoints WHERE scope = ? AND resource_key = ?',
          )
          .get(scope, resourceKey);
        if (!row || row.generation !== params.generation) {
          const err = new Error('stale_checkpoint');
          err.code = 'stale_checkpoint';
          throw err;
        }
        const list = JSON.parse(row.cursors_json).filter(
          (c) => c.streamUrl !== params.streamUrl,
        );
        if (params.cursorJson) list.push(JSON.parse(params.cursorJson));
        db.prepare(
          'UPDATE replica_checkpoints SET cursors_json = ?, updated_at_ms = ? WHERE scope = ? AND resource_key = ?',
        ).run(JSON.stringify(list), now, scope, resourceKey);
        return {};
      }
      case 'saveMany': {
        if (failWritesWith) throw failWritesWith;
        const digests = {};
        db.exec('BEGIN IMMEDIATE');
        try {
          for (const item of params.payloads) {
            const buf = fromB64(item.data);
            if (item.type === 'doc-snapshot') {
              const digest = sha(buf);
              db.prepare(
                `INSERT INTO docs (scope, doc_id, snapshot, updated_at, snapshot_digest)
                 VALUES (?, ?, ?, ?, ?)
                 ON CONFLICT(scope, doc_id) DO UPDATE SET
                   snapshot = excluded.snapshot, updated_at = excluded.updated_at, snapshot_digest = excluded.snapshot_digest`,
              ).run(scope, item.docId, buf, now, digest);
              digests[`doc:${item.docId}`] = digest;
            } else if (item.type === 'doc-update') {
              db.prepare(
                'INSERT INTO doc_updates (scope, doc_id, update_data, created_at) VALUES (?, ?, ?, ?)',
              ).run(scope, item.docId, buf, now);
            } else if (item.type === 'flock-doc-snapshot') {
              const exists = db
                .prepare(
                  'SELECT 1 FROM flock_docs WHERE scope = ? AND flock_doc_id = ?',
                )
                .get(scope, item.flockDocId);
              if (exists) {
                const info = db
                  .prepare(
                    'INSERT INTO flock_doc_updates (scope, flock_doc_id, update_data, created_at) VALUES (?, ?, ?, ?)',
                  )
                  .run(scope, item.flockDocId, buf, now);
                digests[`flockMaxUpdateId:${item.flockDocId}`] = String(
                  info.lastInsertRowid,
                );
              } else {
                const digest = sha(buf);
                db.prepare(
                  'INSERT INTO flock_docs (scope, flock_doc_id, snapshot, updated_at, snapshot_digest) VALUES (?, ?, ?, ?, ?)',
                ).run(scope, item.flockDocId, buf, now, digest);
                digests[`flock:${item.flockDocId}`] = digest;
              }
            } else if (item.type === 'flock-doc-update') {
              const info = db
                .prepare(
                  'INSERT INTO flock_doc_updates (scope, flock_doc_id, update_data, created_at) VALUES (?, ?, ?, ?)',
                )
                .run(scope, item.flockDocId, buf, now);
              digests[`flockMaxUpdateId:${item.flockDocId}`] = String(
                info.lastInsertRowid,
              );
            } else if (item.type === 'meta-snapshot') {
              const digest = sha(buf);
              const cur = db
                .prepare(
                  'SELECT snapshot_digest FROM meta_snapshot WHERE scope = ?',
                )
                .get(scope);
              if (
                !cur ||
                (item.expectedDigest &&
                  item.expectedDigest === cur.snapshot_digest)
              ) {
                db.prepare(
                  `INSERT INTO meta_snapshot (scope, snapshot, updated_at, snapshot_digest)
                   VALUES (?, ?, ?, ?)
                   ON CONFLICT(scope) DO UPDATE SET
                     snapshot = excluded.snapshot, updated_at = excluded.updated_at, snapshot_digest = excluded.snapshot_digest`,
                ).run(scope, buf, now, digest);
                digests.meta = digest;
              } else {
                const info = db
                  .prepare(
                    'INSERT INTO meta_updates (scope, update_data, created_at) VALUES (?, ?, ?)',
                  )
                  .run(scope, buf, now);
                digests.metaMaxUpdateId = String(info.lastInsertRowid);
              }
            } else if (item.type === 'meta-update') {
              const info = db
                .prepare(
                  'INSERT INTO meta_updates (scope, update_data, created_at) VALUES (?, ?, ?)',
                )
                .run(scope, buf, now);
              digests.metaMaxUpdateId = String(info.lastInsertRowid);
            }
          }
          db.exec('COMMIT');
        } catch (err) {
          db.exec('ROLLBACK');
          throw err;
        }
        return Object.keys(digests).length > 0 ? { digests } : {};
      }
      case 'docCursorIndexLoad':
        return {
          urls: db
            .prepare(
              'SELECT stream_url FROM doc_cursor_urls WHERE scope = ? AND doc_id = ? ORDER BY stream_url',
            )
            .all(scope, params.docId)
            .map((r) => r.stream_url),
        };
      case 'docCursorIndexAdd':
        if (failWritesWith) throw failWritesWith;
        db.prepare(
          'INSERT OR IGNORE INTO doc_cursor_urls (scope, doc_id, stream_url) VALUES (?, ?, ?)',
        ).run(scope, params.docId, params.streamUrl);
        return {};
      case 'docCursorIndexDelete':
        if (failWritesWith) throw failWritesWith;
        db.prepare(
          'DELETE FROM doc_cursor_urls WHERE scope = ? AND doc_id = ?',
        ).run(scope, params.docId);
        return {};
      case 'loadCursor': {
        const row = db
          .prepare(
            'SELECT cursor_json FROM remote_cursors WHERE scope = ? AND stream_url = ?',
          )
          .get(scope, params.streamUrl);
        return row ? { cursorJson: row.cursor_json } : {};
      }
      case 'saveCursor':
        if (failWritesWith) throw failWritesWith;
        db.prepare(
          `INSERT INTO remote_cursors (scope, stream_url, cursor_json, updated_at_ms)
           VALUES (?, ?, ?, ?)
           ON CONFLICT(scope, stream_url) DO UPDATE SET
             cursor_json = excluded.cursor_json, updated_at_ms = excluded.updated_at_ms`,
        ).run(scope, params.streamUrl, params.cursorJson, now);
        return {};
      case 'deleteCursor':
        if (failWritesWith) throw failWritesWith;
        db.prepare(
          'DELETE FROM remote_cursors WHERE scope = ? AND stream_url = ?',
        ).run(scope, params.streamUrl);
        return {};
      case 'loadRecovery': {
        const row = db
          .prepare(
            'SELECT record_json FROM incomplete_recovery WHERE scope = ? AND stream_url = ?',
          )
          .get(scope, params.streamUrl);
        return row ? { recordJson: row.record_json } : {};
      }
      case 'saveRecovery':
        if (failWritesWith) throw failWritesWith;
        db.prepare(
          `INSERT INTO incomplete_recovery (scope, stream_url, record_json, updated_at_ms)
           VALUES (?, ?, ?, ?)
           ON CONFLICT(scope, stream_url) DO UPDATE SET
             record_json = excluded.record_json, updated_at_ms = excluded.updated_at_ms`,
        ).run(scope, params.streamUrl, params.recordJson, now);
        return {};
      case 'deleteRecovery':
        if (failWritesWith) throw failWritesWith;
        db.prepare(
          'DELETE FROM incomplete_recovery WHERE scope = ? AND stream_url = ?',
        ).run(scope, params.streamUrl);
        return {};
      default:
        throw new Error(`Unsupported operation: ${params.operation}`);
    }
  };

  return {
    db,
    callHost,
    setWriteFailure(err) {
      failWritesWith = err;
    },
    close() {
      db.close();
    },
  };
}

test('NativeSqliteRepoStore persists meta, workspace Flock, and session doc across restarts with zero /bootstrap on warm reopen', async (t) => {
  const prevIdb = globalThis.indexedDB;
  // Prove native SQLite works even when IndexedDB is completely absent.
  delete globalThis.indexedDB;
  const host = createSqliteRepoHost();
  t.after(() => {
    host.close();
    if (prevIdb === undefined) delete globalThis.indexedDB;
    else globalThis.indexedDB = prevIdb;
  });

  const metaSeed = new Flock('seed-meta');
  metaSeed.put(['e', 'session-s1'], true);
  metaSeed.put(['m', 'session-s1'], {
    title: 'SQLite Persisted Session',
    machineId: 'm1',
    updatedAt: 1000,
  });

  const wsSeed = new Flock('seed-ws');
  wsSeed.put(['agentRole', 'r1'], {
    id: 'r1',
    name: 'Reviewer',
    description: 'SQLite role',
    archived: false,
  });

  const docSeed = new LoroDoc();
  const h = docSeed.getList('history').pushContainer(new LoroMap());
  h.set('id', 'u-1');
  h.set('role', 'user');
  h.set('content', 'hello sqlite');
  docSeed.commit();

  const streams = new Map([
    [
      'w1:meta',
      {
        frames: [encodeFlockUpdateFrame(metaSeed.exportJson())],
      },
    ],
    [
      'w1:wf:workspace',
      {
        frames: [encodeFlockUpdateFrame(wsSeed.exportJson())],
      },
    ],
    [
      'w1:s:s1',
      {
        frames: [encodeFrame(docSeed.export({ mode: 'snapshot' }))],
      },
    ],
  ]);

  const server = await startSyntheticStreamsServer(streams);
  t.after(async () => server.close());

  const mod = await loadWorkspaceRepoModules();
  assert.equal(mod.isWorkspaceRepoAvailable(false), false);
  assert.equal(mod.isWorkspaceRepoAvailable(true), true);

  const getGrant = async () => ({
    token: 'tok-sqlite',
    gatewayBaseUrl: server.baseUrl,
    expiresIn: 3600,
  });

  // Cold open on native SQLite.
  const cold = await mod.openWorkspaceRepo({
    accountId: 'acc-1',
    workspaceId: 'w1',
    getGrant,
    nativeStorage: host.callHost,
    webSocketEnabled: false,
  });
  assert.equal(cold.storageBackend, 'native_sqlite');

  const metaJoin1 = await cold.joinMeta();
  const metaWait1 = await metaJoin1.subscription.waitFor({
    phase: 'caught-up',
  });
  assert.equal(metaWait1.status, 'complete');
  assert.equal(
    metaJoin1.flock.get(['m', 'session-s1'])?.title,
    'SQLite Persisted Session',
  );

  const wsJoin1 = await cold.joinFlock('w1:wf:workspace');
  const wsWait1 = await wsJoin1.subscription.waitFor({ phase: 'caught-up' });
  assert.equal(wsWait1.status, 'complete');
  assert.equal(wsJoin1.flock.get(['agentRole', 'r1'])?.name, 'Reviewer');

  const docJoin1 = await cold.joinSessionDoc('s1');
  const docWait1 = await docJoin1.subscription.waitFor({ phase: 'caught-up' });
  assert.equal(docWait1.status, 'complete');
  assert.equal(
    docJoin1.doc.getList('history').toJSON()[0]?.content,
    'hello sqlite',
  );

  metaJoin1.subscription.unsubscribe();
  wsJoin1.subscription.unsubscribe();
  docJoin1.subscription.unsubscribe();
  await cold.destroy();

  // Warm reopen: append one incremental meta update and verify ZERO /bootstrap requests.
  const metaDelta = new Flock('seed-meta-2');
  metaDelta.put(['m', 'session-s1'], {
    title: 'SQLite Updated Title',
    machineId: 'm1',
    updatedAt: 2000,
  });
  streams
    .get('w1:meta')
    .frames.push(encodeFlockUpdateFrame(metaDelta.exportJson()));
  server.requests.length = 0;

  const warm = await mod.openWorkspaceRepo({
    accountId: 'acc-1',
    workspaceId: 'w1',
    getGrant,
    nativeStorage: host.callHost,
    webSocketEnabled: false,
  });

  const metaJoin2 = await warm.joinMeta();
  const metaWait2 = await metaJoin2.subscription.waitFor({
    phase: 'caught-up',
  });
  assert.equal(metaWait2.status, 'complete');
  assert.equal(
    metaJoin2.flock.get(['m', 'session-s1'])?.title,
    'SQLite Updated Title',
  );

  const wsJoin2 = await warm.joinFlock('w1:wf:workspace');
  const wsWait2 = await wsJoin2.subscription.waitFor({ phase: 'caught-up' });
  assert.equal(wsWait2.status, 'complete');
  assert.equal(wsJoin2.flock.get(['agentRole', 'r1'])?.name, 'Reviewer');

  const docJoin2 = await warm.joinSessionDoc('s1');
  const docWait2 = await docJoin2.subscription.waitFor({ phase: 'caught-up' });
  assert.equal(docWait2.status, 'complete');
  assert.equal(
    docJoin2.doc.getList('history').toJSON()[0]?.content,
    'hello sqlite',
  );

  const bootstraps = server.requests.filter((r) => r.kind === 'bootstrap');
  assert.equal(
    bootstraps.length,
    0,
    `Warm SQLite reopen must not call /bootstrap, got ${JSON.stringify(bootstraps)}`,
  );

  metaJoin2.subscription.unsubscribe();
  wsJoin2.subscription.unsubscribe();
  docJoin2.subscription.unsubscribe();
  await warm.destroy();
});

test('NativeSqliteRepoStore classifies write failures as storage errors and records roomFailure kind=storage', async (t) => {
  const prevError = console.error;
  console.error = () => {};
  const host = createSqliteRepoHost();
  t.after(() => {
    console.error = prevError;
    host.close();
  });

  const metaSeed = new Flock('seed-meta');
  metaSeed.put(['e', 'session-s1'], true);
  metaSeed.put(['m', 'session-s1'], {
    title: 'Initial',
    machineId: 'm1',
    updatedAt: 1,
  });
  const streams = new Map([
    ['w1:meta', { frames: [encodeFlockUpdateFrame(metaSeed.exportJson())] }],
  ]);
  const server = await startSyntheticStreamsServer(streams);
  t.after(async () => server.close());

  const mod = await loadWorkspaceRepoModules();

  // Verify base64 roundtrip on >32KB payload (multi-chunk).
  const large = new Uint8Array(40_000);
  for (let i = 0; i < large.length; i += 1) large[i] = i & 0xff;
  assert.deepEqual(mod.base64ToBytes(mod.bytesToBase64(large)), large);

  // Verify stale checkpoint rejection and deleteFlockDoc checkpoint invalidation.
  const store = new mod.NativeSqliteRepoStore({
    accountId: 'acc-1',
    workspaceId: 'w1',
    callHost: host.callHost,
  });
  const loaded = await store.storage.loadFlockDocReplica('w1:wf:workspace');
  await loaded.checkpointStore.save({
    streamUrl: 'https://example.test/ds/lody/w1%3Awf%3Aworkspace',
    nextOffset: padOffset(10),
    serverLowerBoundVersion: {},
    updatedAtMs: 100,
  });
  await store.storage.deleteFlockDoc('w1:wf:workspace');
  await assert.rejects(
    loaded.checkpointStore.save({
      streamUrl: 'https://example.test/ds/lody/w1%3Awf%3Aworkspace',
      nextOffset: padOffset(20),
      serverLowerBoundVersion: {},
      updatedAtMs: 200,
    }),
    /deleted Flock replica/,
  );

  // Verify persistence failure on live room marks roomFailure as kind === 'storage'
  // (NOT a network/auth transport failure).
  const repo = await mod.openWorkspaceRepo({
    accountId: 'acc-1',
    workspaceId: 'w1',
    getGrant: async () => ({
      token: 'tok-fail',
      gatewayBaseUrl: server.baseUrl,
      expiresIn: 3600,
    }),
    nativeStorage: host.callHost,
    webSocketEnabled: false,
  });

  const diskFull = new Error('sqlite_full');
  diskFull.code = 'sqlite_full';
  host.setWriteFailure(diskFull);

  const joined = await repo.joinMeta();
  const waited = await joined.subscription.waitFor({ phase: 'caught-up' });
  assert.ok(
    waited.status === 'complete' || waited.status === 'error',
    `Unexpected waitFor status: ${waited.status}`,
  );
  const failure = repo.getRoomFailure('meta');
  assert.equal(failure?.kind, 'storage');
  assert.equal(failure?.code, 'sqlite_full');
  assert.equal(mod.isWorkspaceRepoStorageError(failure?.error), true);
  joined.subscription.unsubscribe();
  host.setWriteFailure(null);
  await repo.destroy();
});

test('openWorkspaceRepo does not misclassify auth failures (failureKind=local, source=auth) as storage errors', async (t) => {
  const prevError = console.error;
  console.error = () => {};
  const host = createSqliteRepoHost();
  t.after(() => {
    console.error = prevError;
    host.close();
  });

  const streams = new Map([['w1:meta', { frames: [] }]]);
  const server = await startSyntheticStreamsServer(streams);
  t.after(async () => server.close());

  const mod = await loadWorkspaceRepoModules();

  let grantCalls = 0;
  const repo = await mod.openWorkspaceRepo({
    accountId: 'acc-auth',
    workspaceId: 'w1',
    getGrant: async () => {
      grantCalls += 1;
      if (grantCalls === 1) {
        return {
          token: 'tok-initial',
          gatewayBaseUrl: server.baseUrl,
          expiresIn: 3600,
        };
      }
      throw new Error('grant_failed');
    },
    nativeStorage: host.callHost,
    webSocketEnabled: false,
  });
  t.after(() => repo.destroy());

  const joined = await repo.joinMeta();
  const deadline = Date.now() + 3_000;
  while (Date.now() < deadline && !repo.getRoomFailure('meta')) {
    await new Promise((r) => setTimeout(r, 20));
  }
  const failure = repo.getRoomFailure('meta');
  assert.ok(failure, 'Expected auth failure to be recorded on meta room');
  assert.equal(
    failure.kind,
    'transport',
    `Auth failure must be classified as transport, not storage (got ${JSON.stringify(failure)})`,
  );
  joined.subscription.unsubscribe();
});

test('NativeSqliteRepoStore compactMeta and compactFlockDoc compact directly from live Flock without SQLite readback and preserve concurrent updates', async (t) => {
  const host = createSqliteRepoHost();
  t.after(() => host.close());

  const operations = [];
  let injectConcurrentDuringCompact = false;
  const wrappedHost = async (params) => {
    operations.push(params.operation);
    if (params.operation === 'compactFlock' && injectConcurrentDuringCompact) {
      injectConcurrentDuringCompact = false;
      const concurrentFlock = new Flock('concurrent-peer');
      concurrentFlock.set(['m', 'session-concurrent', 'title'], 'Concurrent');
      concurrentFlock.commit();
      await host.callHost({
        operation: 'saveMany',
        workspaceId: params.workspaceId,
        accountId: params.accountId,
        payloads: [
          params.flockDocId
            ? {
                type: 'flock-doc-update',
                flockDocId: params.flockDocId,
                data: Buffer.from(
                  JSON.stringify(concurrentFlock.exportJson()),
                ).toString('base64'),
              }
            : {
                type: 'meta-update',
                data: Buffer.from(
                  JSON.stringify(concurrentFlock.exportJson()),
                ).toString('base64'),
              },
        ],
      });
    }
    return host.callHost(params);
  };

  const mod = await loadWorkspaceRepoModules();
  const store = new mod.NativeSqliteRepoStore({
    accountId: 'acc-live',
    workspaceId: 'w1',
    callHost: wrappedHost,
  });
  t.after(() => store.close());

  // Load replicas (cold start): 1 captureReplica each.
  const metaReplica = await store.storage.loadMetaReplica();
  const wsReplica = await store.storage.loadFlockDocReplica('w1:wf:workspace');

  // Persist initial updates via saveMany.
  const metaUpdate = new Flock('u-meta');
  metaUpdate.set(['e', 'session-s1'], true);
  metaUpdate.set(['m', 'session-s1', 'title'], 'Live Compact');
  metaUpdate.commit();
  metaReplica.flock.importJson(metaUpdate.exportJson());

  const wsUpdate = new Flock('u-ws');
  wsUpdate.set(['pinSection', 'sec1'], { id: 'sec1', name: 'Pin' });
  wsUpdate.commit();
  wsReplica.flock.importJson(wsUpdate.exportJson());

  await store.storage.saveMany([
    {
      type: 'meta-update',
      update: new TextEncoder().encode(JSON.stringify(metaUpdate.exportJson())),
    },
    {
      type: 'flock-doc-update',
      flockDocId: 'w1:wf:workspace',
      update: new TextEncoder().encode(JSON.stringify(wsUpdate.exportJson())),
    },
  ]);

  // Clear operation log before compacting.
  operations.length = 0;

  // Compact meta while a concurrent meta-update arrives during compactFlock.
  injectConcurrentDuringCompact = true;
  await store.storage.compactMeta();
  // Compact named Flock doc directly from live Flock.
  await store.storage.compactFlockDoc('w1:wf:workspace');

  assert.equal(
    operations.filter((op) => op === 'captureReplica').length,
    0,
    `Expected 0 captureReplica readbacks during live compaction, got: ${JSON.stringify(operations)}`,
  );
  assert.equal(operations.filter((op) => op === 'compactFlock').length, 2);

  // Subsequent compactMeta with no new updates is a complete no-op (0 IPC calls).
  operations.length = 0;
  await store.storage.compactFlockDoc('w1:wf:workspace');
  assert.deepEqual(operations, []);

  // Verify the concurrent meta-update inserted after export was NOT deleted!
  const remainingMetaUpdates = host.db
    .prepare('SELECT id FROM meta_updates')
    .all();
  assert.equal(remainingMetaUpdates.length, 1);

  // Reopen in a fresh NativeSqliteRepoStore and confirm both compacted snapshot
  // and concurrent update hydrate cleanly.
  const store2 = new mod.NativeSqliteRepoStore({
    accountId: 'acc-live',
    workspaceId: 'w1',
    callHost: host.callHost,
  });
  t.after(() => store2.close());
  const meta2 = await store2.storage.loadMetaReplica();
  assert.equal(meta2.flock.get(['m', 'session-s1', 'title']), 'Live Compact');
  assert.equal(
    meta2.flock.get(['m', 'session-concurrent', 'title']),
    'Concurrent',
  );
  const ws2 = await store2.storage.loadFlockDocReplica('w1:wf:workspace');
  assert.equal(ws2.flock.get(['pinSection', 'sec1'])?.name, 'Pin');
});

test('NativeSqliteRepoStore fallback compaction frees temporary hydrated Flock and survives missing live ref', async (t) => {
  const host = createSqliteRepoHost();
  t.after(() => host.close());

  // Seed SQLite directly (bypassing NativeSqliteRepoStore) so no live Flock is tracked.
  const seed = new Flock('seed-fallback');
  seed.set(['e', 'session-fb'], true);
  seed.set(['m', 'session-fb', 'title'], 'Fallback');
  seed.commit();
  await host.callHost({
    operation: 'saveMany',
    workspaceId: 'w1',
    accountId: 'acc-fb',
    payloads: [
      {
        type: 'meta-update',
        data: Buffer.from(JSON.stringify(seed.exportJson())).toString('base64'),
      },
    ],
  });

  // Track Flock instances hydrated during fallback compaction.
  const mod = await loadWorkspaceRepoModules();
  const hydratedFlocks = [];
  const origImportJson = mod.Flock.prototype.importJson;
  mod.Flock.prototype.importJson = function (...args) {
    hydratedFlocks.push(this);
    return origImportJson.apply(this, args);
  };
  const store = new mod.NativeSqliteRepoStore({
    accountId: 'acc-fb',
    workspaceId: 'w1',
    callHost: host.callHost,
  });
  t.after(() => {
    mod.Flock.prototype.importJson = origImportJson;
    store.close();
  });

  // Fallback compactMeta hydrates a temporary Flock, compacts to V2, and calls .free() on it.
  await store.storage.compactMeta();
  const cap = await host.callHost({
    operation: 'captureReplica',
    workspaceId: 'w1',
    accountId: 'acc-fb',
    createCheckpoint: false,
  });
  assert.ok(cap.snapshot, 'Expected fallback compactMeta to write snapshot');
  assert.equal(cap.updates.length, 0);
  assert.equal(hydratedFlocks.length, 1);
  assert.equal(
    hydratedFlocks[0].inner.__wbg_ptr,
    0,
    'Expected temporary fallback Flock WASM pointer to be freed immediately',
  );
});

test('NativeSqliteRepoStore skips warm-load compaction below threshold and compacts above threshold or for V1 snapshots', async (t) => {
  const host = createSqliteRepoHost();
  t.after(() => host.close());

  const ops = [];
  const trackedHost = async (params) => {
    ops.push(params.operation);
    return host.callHost(params);
  };

  // Seed V2 meta snapshot + 2 small updates, V2 flock snapshot + 2 updates, and LoroDoc snapshot + 2 updates.
  const metaBase = new Flock('meta-base');
  metaBase.set(['e', 's1'], true);
  metaBase.commit();
  const metaDelta = new Flock('meta-delta');
  metaDelta.set(['m', 's1', 'title'], 'Warm Small');
  metaDelta.commit();

  const wsBase = new Flock('ws-base');
  wsBase.set(['k1'], 'v1');
  wsBase.commit();
  const wsDelta = new Flock('ws-delta');
  wsDelta.set(['k2'], 'v2');
  wsDelta.commit();

  const docBase = new LoroDoc();
  docBase.getList('history').push('m1');
  docBase.commit();
  const docV1 = docBase.version();
  docBase.getList('history').push('m2');
  docBase.commit();

  await host.callHost({
    operation: 'saveMany',
    workspaceId: 'w1',
    accountId: 'acc-thresh',
    payloads: [
      {
        type: 'meta-snapshot',
        data: Buffer.from(metaBase.exportFile()).toString('base64'),
      },
      {
        type: 'meta-update',
        data: Buffer.from(JSON.stringify(metaDelta.exportJson())).toString(
          'base64',
        ),
      },
      {
        type: 'flock-doc-snapshot',
        flockDocId: 'w1:wf:workspace',
        data: Buffer.from(wsBase.exportFile()).toString('base64'),
      },
      {
        type: 'flock-doc-update',
        flockDocId: 'w1:wf:workspace',
        data: Buffer.from(JSON.stringify(wsDelta.exportJson())).toString(
          'base64',
        ),
      },
      {
        type: 'doc-snapshot',
        docId: 'session-s1',
        data: Buffer.from(docBase.export({ mode: 'snapshot' })).toString(
          'base64',
        ),
      },
      {
        type: 'doc-update',
        docId: 'session-s1',
        data: Buffer.from(
          docBase.export({ mode: 'update', from: docV1 }),
        ).toString('base64'),
      },
    ],
  });

  const mod = await loadWorkspaceRepoModules();
  const store = new mod.NativeSqliteRepoStore({
    accountId: 'acc-thresh',
    workspaceId: 'w1',
    callHost: trackedHost,
  });
  t.after(() => store.close());

  const metaRep = await store.storage.loadMetaReplica();
  const wsRep = await store.storage.loadFlockDocReplica('w1:wf:workspace');
  const doc = await store.storage.loadDoc('session-s1');

  assert.equal(metaRep.flock.get(['m', 's1', 'title']), 'Warm Small');
  assert.equal(wsRep.flock.get(['k2']), 'v2');
  assert.deepEqual(doc.getList('history').toJSON(), ['m1', 'm2']);

  // Neither warm load nor small update count should trigger compaction.
  assert.equal(ops.includes('compactFlock'), false);
  assert.equal(ops.includes('saveDocSnapshot'), false);
  doc.free();

  // Now seed 35 small updates on a doc + V1 FLOK snapshot on a flock doc -> warm load DOES compact!
  const v1Flock = new Flock('v1-flock');
  v1Flock.set(['v1'], true);
  v1Flock.commit();
  const payloads = [
    {
      type: 'flock-doc-snapshot',
      flockDocId: 'w1:wf:v1',
      data: Buffer.from(v1Flock.exportFileDeprecatedV1()).toString('base64'),
    },
  ];
  const dMany = new LoroDoc();
  for (let i = 0; i < 35; i += 1) {
    const before = dMany.version();
    dMany.getList('items').push(i);
    dMany.commit();
    payloads.push({
      type: 'doc-update',
      docId: 'session-many',
      data: Buffer.from(
        dMany.export({ mode: 'update', from: before }),
      ).toString('base64'),
    });
  }
  await host.callHost({
    operation: 'saveMany',
    workspaceId: 'w1',
    accountId: 'acc-thresh',
    payloads,
  });

  ops.length = 0;
  await store.storage.loadFlockDocReplica('w1:wf:v1');
  const loadedMany = await store.storage.loadDoc('session-many');
  assert.equal(loadedMany.getList('items').toJSON().length, 35);
  assert.equal(ops.includes('compactFlock'), true);
  assert.equal(ops.includes('saveDocSnapshot'), true);
  loadedMany.free();
});

test('openWorkspaceRepo debounces persistence, coalesces live stream updates+cursors, and flushes cleanly on unloadSessionDoc and destroy', async (t) => {
  const host = createSqliteRepoHost();
  t.after(() => host.close());

  const opCounts = {
    saveMany: 0,
    saveCursor: 0,
    writeCheckpoint: 0,
  };
  const countedHost = async (params) => {
    if (params.operation in opCounts) {
      opCounts[params.operation] += 1;
    }
    return host.callHost(params);
  };

  const doc = new LoroDoc();
  const initialEntry = doc.getList('history').pushContainer(new LoroMap());
  initialEntry.set('id', 'u-0');
  initialEntry.set('role', 'user');
  doc.commit();

  const metaSeed = new Flock('meta-seed');
  metaSeed.set(['e', 'session-s1'], true);
  metaSeed.set(['m', 'session-s1', 'title'], 'Stream Coalesce');
  metaSeed.commit();

  const liveClients = new Set();
  const bootstrapRequests = [];
  const streams = new Map([
    ['w1:meta', { frames: [encodeFlockUpdateFrame(metaSeed.exportJson())] }],
    ['w1:s:s1', { frames: [encodeFrame(doc.export({ mode: 'update' }))] }],
  ]);

  const server = http.createServer((req, res) => {
    const parsed = new URL(req.url ?? '/', 'http://127.0.0.1');
    const prefix = '/ds/lody/';
    const rest = parsed.pathname.slice(prefix.length);
    const isBootstrap = rest.endsWith('/bootstrap');
    const streamId = decodeURIComponent(
      isBootstrap ? rest.slice(0, -'/bootstrap'.length) : rest,
    );
    if (isBootstrap) bootstrapRequests.push(streamId);
    const entry = streams.get(streamId);
    if (!entry) {
      res.writeHead(404).end();
      return;
    }
    const totalLen = entry.frames.reduce((acc, f) => acc + f.byteLength, 0);
    const tailOffset = padOffset(totalLen);
    if (req.method === 'HEAD') {
      res.writeHead(200, {
        'Stream-Next-Offset': tailOffset,
        'Stream-Up-To-Date': 'true',
      });
      res.end();
      return;
    }
    if (isBootstrap) {
      const boundary = 'lodytest';
      const chunks = [
        Buffer.from(
          `--${boundary}\r\nContent-Type: application/octet-stream\r\n\r\n\r\n`,
        ),
      ];
      for (const frame of entry.frames) {
        chunks.push(
          Buffer.from(
            `--${boundary}\r\nContent-Type: application/octet-stream\r\n\r\n`,
          ),
        );
        chunks.push(Buffer.from(frame));
        chunks.push(Buffer.from('\r\n'));
      }
      chunks.push(Buffer.from(`--${boundary}--\r\n`));
      res.writeHead(200, {
        'Content-Type': `multipart/mixed; boundary=${boundary}`,
        'Stream-Snapshot-Offset': '-1',
        'Stream-Next-Offset': tailOffset,
        'Stream-Up-To-Date': 'true',
      });
      res.end(Buffer.concat(chunks));
      return;
    }
    const requestedOffset = Number(parsed.searchParams.get('offset') ?? '0');
    const live = parsed.searchParams.get('live');
    let cursor = 0;
    const pending = [];
    for (const frame of entry.frames) {
      if (cursor >= requestedOffset) pending.push(frame);
      cursor += frame.byteLength;
    }
    if (live === 'sse') {
      res.writeHead(200, {
        'Content-Type': 'text/event-stream',
        'Stream-SSE-Data-Encoding': 'base64',
        'Stream-Next-Offset': tailOffset,
        'Stream-Up-To-Date': 'true',
      });
      if (pending.length > 0) {
        const b64 = Buffer.concat(pending.map((c) => Buffer.from(c))).toString(
          'base64',
        );
        res.write(`event: data\ndata: ${b64}\n\n`);
      }
      res.write(
        `event: control\ndata: ${JSON.stringify({ streamNextOffset: tailOffset, upToDate: true })}\n\n`,
      );
      if (streamId === 'w1:s:s1') {
        const client = {
          sendFrame(frame, nextTail) {
            if (res.writableEnded) return;
            res.write(
              `event: data\ndata: ${Buffer.from(frame).toString('base64')}\n\n`,
            );
            res.write(
              `event: control\ndata: ${JSON.stringify({ streamNextOffset: nextTail, upToDate: true })}\n\n`,
            );
          },
          close() {
            if (!res.writableEnded) res.end();
          },
        };
        liveClients.add(client);
        req.on('close', () => liveClients.delete(client));
      } else {
        const timer = setTimeout(() => {
          if (!res.writableEnded) res.end();
        }, 250);
        req.on('close', () => clearTimeout(timer));
      }
      return;
    }
    const payload = Buffer.concat(pending.map((c) => Buffer.from(c)));
    res.writeHead(200, {
      'Content-Type': 'application/octet-stream',
      'Stream-Next-Offset': tailOffset,
      'Stream-Up-To-Date': 'true',
    });
    res.end(payload);
  });
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  t.after(async () => {
    for (const c of liveClients) c.close();
    await new Promise((resolve) => server.close(resolve));
  });

  const mod = await loadWorkspaceRepoModules();
  const baseUrl = `http://127.0.0.1:${server.address().port}`;
  const getGrant = async () => ({
    token: 'tok-coalesce',
    gatewayBaseUrl: baseUrl,
    expiresIn: 3600,
  });

  const repo = await mod.openWorkspaceRepo({
    accountId: 'acc-coalesce',
    workspaceId: 'w1',
    getGrant,
    nativeStorage: countedHost,
    webSocketEnabled: false,
    metaDebounceCommitMs: 50,
    metaPersistDebounceMs: 500,
    docPersistDebounceMs: 500,
    cursorPersistCoalesceMs: 1_000,
  });

  const metaJoined = await repo.joinMeta();
  const docJoined = await repo.joinSessionDoc('s1');
  await Promise.all([
    metaJoined.subscription.waitFor({ phase: 'caught-up', timeoutMs: 10_000 }),
    docJoined.subscription.waitFor({ phase: 'caught-up', timeoutMs: 10_000 }),
  ]);

  // Reset counters after initial bootstrap + leading-edge persist.
  opCounts.saveMany = 0;
  opCounts.saveCursor = 0;

  // Push 8 live SSE chunks rapidly within the 1000ms coalesce window.
  for (let i = 1; i <= 8; i += 1) {
    const prev = doc.version();
    const item = doc.getList('history').pushContainer(new LoroMap());
    item.set('id', `chunk-${i}`);
    item.set('role', 'assistant');
    doc.commit();
    const frame = encodeFrame(doc.export({ mode: 'update', from: prev }));
    const entry = streams.get('w1:s:s1');
    entry.frames.push(frame);
    const totalLen = entry.frames.reduce((acc, f) => acc + f.byteLength, 0);
    const tail = padOffset(totalLen);
    for (const client of liveClients) {
      client.sendFrame(frame, tail);
    }
    await new Promise((r) => setTimeout(r, 10));
  }

  const deadline = Date.now() + 5_000;
  while (
    Date.now() < deadline &&
    docJoined.doc.getList('history').toJSON().length < 9
  ) {
    await new Promise((r) => setTimeout(r, 15));
  }
  assert.equal(docJoined.doc.getList('history').toJSON().length, 9);

  // Leading edge flushed at most once (or 0 if within 1s of bootstrap), NOT 8 times!
  assert.ok(
    opCounts.saveCursor <= 1,
    `Expected <= 1 saveCursor during 8-chunk burst, got ${opCounts.saveCursor}`,
  );
  assert.ok(
    opCounts.saveMany <= 1,
    `Expected <= 1 saveMany during 8-chunk burst, got ${opCounts.saveMany}`,
  );

  // Unload session doc before timer expires -> must flush all 8 chunks + latest cursor!
  docJoined.subscription.unsubscribe();
  await repo.unloadSessionDoc('s1');
  assert.ok(
    opCounts.saveCursor >= 1,
    'Expected unloadSessionDoc to flush coalesced cursor',
  );

  // Also test debounced meta persistence + flush on destroy().
  const savesBeforeMetaBurst = opCounts.saveMany;
  for (let i = 0; i < 5; i += 1) {
    await repo.repo.upsertDocMeta('session-s1', { title: `Burst-${i}` });
  }
  assert.equal(
    opCounts.saveMany,
    savesBeforeMetaBurst,
    'Expected metaPersistDebounceMs to defer immediate SQLite writes',
  );

  metaJoined.subscription.unsubscribe();
  await repo.destroy();
  assert.ok(
    opCounts.saveMany > savesBeforeMetaBurst,
    'Expected destroy() to flush debounced meta updates',
  );

  // Reopen on fresh repo and verify 0 /bootstrap and all 9 history turns + Burst-4 title!
  bootstrapRequests.length = 0;
  const origJoinHost = host.callHost;
  const repo2 = await mod.openWorkspaceRepo({
    accountId: 'acc-coalesce',
    workspaceId: 'w1',
    getGrant,
    nativeStorage: origJoinHost,
    webSocketEnabled: false,
  });
  t.after(() => repo2.destroy());

  const meta2 = await repo2.joinMeta();
  const doc2 = await repo2.joinSessionDoc('s1');
  await Promise.all([
    meta2.subscription.waitFor({ phase: 'caught-up', timeoutMs: 10_000 }),
    doc2.subscription.waitFor({ phase: 'caught-up', timeoutMs: 10_000 }),
  ]);
  assert.deepEqual(
    bootstrapRequests,
    [],
    `Expected 0 /bootstrap calls on warm reopen after coalesced flush, got ${JSON.stringify(bootstrapRequests)}`,
  );
  assert.equal(meta2.flock.get(['m', 'session-s1', 'title']), 'Burst-4');
  assert.equal(doc2.doc.getList('history').toJSON().length, 9);
  assert.equal(doc2.doc.getList('history').toJSON()[8]?.id, 'chunk-8');
  meta2.subscription.unsubscribe();
  doc2.subscription.unsubscribe();
});

test('openWorkspaceRepo coalesced trailing flush never advances cursor ahead of failed persistence', async (t) => {
  const prevError = console.error;
  console.error = () => {};
  const host = createSqliteRepoHost();
  t.after(() => {
    console.error = prevError;
    host.close();
  });

  const savedSessionOffsets = [];
  const spyHost = async (params) => {
    if (
      params.operation === 'saveCursor' &&
      (params.cursor?.streamUrl?.includes('w1%3As%3As1') ||
        params.cursor?.streamUrl?.includes('w1:s:s1'))
    ) {
      savedSessionOffsets.push(params.cursor.nextOffset);
    }
    return host.callHost(params);
  };

  const doc = new LoroDoc();
  const entry0 = doc.getList('history').pushContainer(new LoroMap());
  entry0.set('id', 'u-0');
  entry0.set('role', 'user');
  doc.commit();

  const liveClients = new Set();
  const streams = new Map([
    ['w1:meta', { frames: [] }],
    ['w1:s:s1', { frames: [encodeFrame(doc.export({ mode: 'update' }))] }],
  ]);
  const server = http.createServer((req, res) => {
    const parsed = new URL(req.url ?? '/', 'http://127.0.0.1');
    const rest = parsed.pathname.slice('/ds/lody/'.length);
    const isBootstrap = rest.endsWith('/bootstrap');
    const streamId = decodeURIComponent(
      isBootstrap ? rest.slice(0, -'/bootstrap'.length) : rest,
    );
    const entry = streams.get(streamId);
    if (!entry) {
      res.writeHead(404).end();
      return;
    }
    const totalLen = entry.frames.reduce((acc, f) => acc + f.byteLength, 0);
    const tailOffset = padOffset(totalLen);
    if (isBootstrap) {
      const boundary = 'lodytest';
      const chunks = [
        Buffer.from(
          `--${boundary}\r\nContent-Type: application/octet-stream\r\n\r\n\r\n`,
        ),
      ];
      for (const frame of entry.frames) {
        chunks.push(
          Buffer.from(
            `--${boundary}\r\nContent-Type: application/octet-stream\r\n\r\n`,
          ),
        );
        chunks.push(Buffer.from(frame));
        chunks.push(Buffer.from('\r\n'));
      }
      chunks.push(Buffer.from(`--${boundary}--\r\n`));
      res.writeHead(200, {
        'Content-Type': `multipart/mixed; boundary=${boundary}`,
        'Stream-Snapshot-Offset': '-1',
        'Stream-Next-Offset': tailOffset,
        'Stream-Up-To-Date': 'true',
      });
      res.end(Buffer.concat(chunks));
      return;
    }
    if (parsed.searchParams.get('live') === 'sse' && streamId === 'w1:s:s1') {
      res.writeHead(200, {
        'Content-Type': 'text/event-stream',
        'Stream-SSE-Data-Encoding': 'base64',
        'Stream-Next-Offset': tailOffset,
        'Stream-Up-To-Date': 'true',
      });
      res.write(
        `event: control\ndata: ${JSON.stringify({ streamNextOffset: tailOffset, upToDate: true })}\n\n`,
      );
      const client = {
        sendFrame(frame, nextTail) {
          if (res.writableEnded) return;
          res.write(
            `event: data\ndata: ${Buffer.from(frame).toString('base64')}\n\n`,
          );
          res.write(
            `event: control\ndata: ${JSON.stringify({ streamNextOffset: nextTail, upToDate: true })}\n\n`,
          );
        },
        close() {
          if (!res.writableEnded) res.end();
        },
      };
      liveClients.add(client);
      req.on('close', () => liveClients.delete(client));
      return;
    }
    res.writeHead(200, {
      'Content-Type': 'application/octet-stream',
      'Stream-Next-Offset': tailOffset,
      'Stream-Up-To-Date': 'true',
    });
    res.end();
  });
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  t.after(async () => {
    for (const c of liveClients) c.close();
    await new Promise((resolve) => server.close(resolve));
  });

  const mod = await loadWorkspaceRepoModules();
  const repo = await mod.openWorkspaceRepo({
    accountId: 'acc-fail-coalesce',
    workspaceId: 'w1',
    getGrant: async () => ({
      token: 'tok',
      gatewayBaseUrl: `http://127.0.0.1:${server.address().port}`,
      expiresIn: 3600,
    }),
    nativeStorage: spyHost,
    webSocketEnabled: false,
    docPersistDebounceMs: 25,
    cursorPersistCoalesceMs: 80,
  });
  t.after(() => repo.destroy());

  const joined = await repo.joinSessionDoc('s1');
  await joined.subscription.waitFor({ phase: 'caught-up', timeoutMs: 10_000 });
  const initialCursorCount = savedSessionOffsets.length;

  // Fail writes before sending a live chunk inside the coalesce window.
  const diskFull = new Error('sqlite_full');
  diskFull.code = 'sqlite_full';
  host.setWriteFailure(diskFull);

  const prev = doc.version();
  const entry1 = doc.getList('history').pushContainer(new LoroMap());
  entry1.set('id', 'u-fail');
  entry1.set('role', 'user');
  doc.commit();
  const frame = encodeFrame(doc.export({ mode: 'update', from: prev }));
  const streamEntry = streams.get('w1:s:s1');
  streamEntry.frames.push(frame);
  const tail = padOffset(
    streamEntry.frames.reduce((acc, f) => acc + f.byteLength, 0),
  );
  for (const client of liveClients) client.sendFrame(frame, tail);

  // Wait past coalesceMs (80ms) for trailing flush to attempt persist and fail.
  const deadline = Date.now() + 2_000;
  while (Date.now() < deadline && !repo.getRoomFailure('doc:session-s1')) {
    await new Promise((r) => setTimeout(r, 20));
  }
  const failure = repo.getRoomFailure('doc:session-s1');
  assert.equal(failure?.kind, 'storage');
  assert.equal(failure?.code, 'sqlite_full');
  assert.equal(
    savedSessionOffsets.length,
    initialCursorCount,
    'Cursor must NOT advance when coalesced CRDT persistence fails',
  );
  assert.equal(savedSessionOffsets.includes(tail), false);
  host.setWriteFailure(null);
  joined.subscription.unsubscribe();
});

test('wrapAdapterPersistence defers cursor-only advance while pendingPersist is queued and flushes persist before newer cursor', async () => {
  const mod = await loadWorkspaceRepoModules();
  const events = [];
  let persistSeq = 0;
  let wrapped;
  const fakeAdapter = {
    joinFlockDocRoom: () => ({
      firstSyncedWithRemote: Promise.resolve(),
    }),
    syncFlockDoc: async () => ({ ok: true }),
    syncMeta: async () => ({ ok: true }),
    syncDoc: async () => ({ ok: true }),
    close: async () => {},
  };

  const { adapter, flushRoom } = mod.wrapAdapterPersistence(
    (persistence) => {
      wrapped = persistence;
      return fakeAdapter;
    },
    {
      persistence: {
        persistDoc: async (_docId, _doc) => {
          persistSeq += 1;
          events.push(`persist:${persistSeq}`);
        },
        cursorStoreFor: () => ({
          load: async () => null,
          save: async () => {},
        }),
        documentRemoteCursorStore: {
          load: async () => null,
          save: async (cursor) => {
            events.push(`cursor:${cursor.nextOffset}`);
          },
        },
      },
      auth: undefined,
      coalesceMs: 80,
      roomKeyForDocStreamUrl: (url) => `doc:${url}`,
      probeSnapshotBeforeLoad: false,
    },
  );

  // 1. Leading edge flushes immediately.
  await wrapped.persistDoc('doc-1', {});
  await wrapped.documentRemoteCursorStore.save({
    streamUrl: 'doc-1',
    nextOffset: '0001',
  });
  assert.deepEqual(events, ['persist:1', 'cursor:0001']);

  // 2. Inside coalesce window: CRDT persist + cursor1 are deferred.
  await wrapped.persistDoc('doc-1', {});
  await wrapped.documentRemoteCursorStore.save({
    streamUrl: 'doc-1',
    nextOffset: '0002',
  });
  assert.deepEqual(events, ['persist:1', 'cursor:0001']);

  // 3. Cursor-only advance inside window (no preceding persistDoc call) MUST NOT
  // bypass the deferred pendingPersist and advance ahead of persist:2.
  await wrapped.documentRemoteCursorStore.save({
    streamUrl: 'doc-1',
    nextOffset: '0003',
  });
  assert.deepEqual(
    events,
    ['persist:1', 'cursor:0001'],
    'Cursor-only save must remain deferred while pendingPersist is queued',
  );

  // 4. Trailing timer flush persists CRDT bytes BEFORE saving the newest cursor.
  const deadline = Date.now() + 1_000;
  while (Date.now() < deadline && events.length < 4) {
    await new Promise((r) => setTimeout(r, 15));
  }
  assert.deepEqual(events, [
    'persist:1',
    'cursor:0001',
    'persist:2',
    'cursor:0003',
  ]);

  // 5. Immediate path during close() also drains any pendingPersist before cursor.
  await wrapped.persistDoc('doc-1', {});
  const closePromise = adapter.close();
  await wrapped.documentRemoteCursorStore.save({
    streamUrl: 'doc-1',
    nextOffset: '0004',
  });
  await closePromise;
  await flushRoom('doc:doc-1');
  assert.deepEqual(events, [
    'persist:1',
    'cursor:0001',
    'persist:2',
    'cursor:0003',
    'persist:3',
    'cursor:0004',
  ]);
});

test(
  'confirmTurn stays pending when repo room emits joined before syncDoc finishes importing backlog',
  { timeout: 15_000 },
  async (t) => {
    const mod = await loadWorkspaceRepoModules();
    let capturedBody;
    let shouldDropAck = true;
    const server = http.createServer((req, res) => {
      const chunks = [];
      req.on('data', (chunk) => chunks.push(chunk));
      req.on('end', () => {
        if (req.method === 'POST') {
          capturedBody = Buffer.concat(chunks);
          if (shouldDropAck) {
            // Simulate hub persisting the turn while the iOS client loses the ACK.
            res.writeHead(500, {
              'Content-Type': 'application/json',
              Connection: 'close',
            });
            res.end(JSON.stringify({ error: 'lost_ack' }));
            return;
          }
          res.writeHead(200, {
            'Content-Type': 'application/json',
            Connection: 'close',
          });
          res.end('{}');
          return;
        }
        res.writeHead(200, {
          'Content-Type': 'application/octet-stream',
          Connection: 'close',
        });
        res.end();
      });
    });
    await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
    const port = server.address().port;
    t.after(async () => {
      mod.stopSessions();
      mod.setSessionWorkspaceRepo(undefined);
      server.closeAllConnections?.();
      await new Promise((resolve) => server.close(resolve));
    });

    const doc = new mod.LoroDoc();
    let statusCb;
    const syncGates = [];
    const fakeRepo = {
      accountId: 'u1',
      workspaceId: 'w1',
      gatewayBaseUrl: `http://127.0.0.1:${port}`,
      destroyed: () => false,
      transport: {
        syncDoc: (_docId, _doc) =>
          new Promise((resolve) => {
            syncGates.push(resolve);
          }),
      },
      async joinSessionDoc() {
        return {
          doc,
          subscription: {
            onStatusChange(cb) {
              statusCb = cb;
              cb('joined');
              return () => {
                if (statusCb === cb) statusCb = undefined;
              };
            },
            async waitFor() {
              return { status: 'complete' };
            },
            unsubscribe() {},
          },
        };
      },
      async unloadSessionDoc() {},
      async persistSessionDoc() {},
    };

    const getGrant = async () => ({
      token: 'tok-1',
      gatewayBaseUrl: `http://127.0.0.1:${port}`,
      expiresIn: 3600,
    });
    mod.setSessionWorkspaceRepo(() => fakeRepo);

    const events = [];
    await mod.openSession(
      's-joined-confirm',
      'w1',
      getGrant,
      (ev) => events.push(ev),
      async () => {},
    );
    const deadline = Date.now() + 5_000;
    while (
      Date.now() < deadline &&
      !events.some((e) => e.type === 'session' && e.synced === true)
    ) {
      await new Promise((r) => setTimeout(r, 15));
    }

    const turnId = '11111111-1111-4111-8111-111111111111';
    const sendResult = await mod.sendTurn({
      sessionId: 's-joined-confirm',
      id: turnId,
      machineId: 'm1',
      userId: 'u1',
      text: 'delivered despite lost ack',
      cliType: 'builtin',
      agentType: 'codex',
    });
    assert.equal(sendResult.state, 'unknown', JSON.stringify(sendResult));
    assert.ok(capturedBody && capturedBody.length > 4);
    assert.equal(syncGates.length, 1);

    // Room reconnects and emits `joined` before syncDoc finishes importing the backlog frame.
    statusCb?.('reconnecting');
    statusCb?.('joined');
    assert.deepEqual(
      mod.confirmTurn({ sessionId: 's-joined-confirm', id: turnId }),
      { state: 'pending' },
      'joined must never advance confirmation sequence before backlog frames are imported',
    );
    // Repeated confirmTurn while syncDoc is in flight stays coalesced (no duplicate syncDoc).
    assert.equal(syncGates.length, 1);

    // Now syncDoc finishes importing the delivered frame and resolves ok.
    const frameLength = new DataView(
      capturedBody.buffer,
      capturedBody.byteOffset,
      4,
    ).getUint32(0, false);
    doc.import(capturedBody.subarray(4, 4 + frameLength));
    syncGates.shift()({ ok: true });
    await new Promise((r) => setTimeout(r, 20));

    assert.deepEqual(
      mod.confirmTurn({ sessionId: 's-joined-confirm', id: turnId }),
      { state: 'uploaded', undispatched: true },
    );

    // Second turn truly never lands and initial syncDoc fails offline:
    // joined must trigger a fresh syncDoc instead of prematurely reporting absent.
    const missingId = '22222222-2222-4222-8222-222222222222';
    const missingSend = await mod.sendTurn({
      sessionId: 's-joined-confirm',
      id: missingId,
      machineId: 'm1',
      userId: 'u1',
      text: 'never landed',
      cliType: 'builtin',
      agentType: 'codex',
    });
    assert.equal(missingSend.state, 'unknown');
    assert.equal(syncGates.length, 1);
    syncGates.shift()({ ok: false, error: new Error('offline') });
    await new Promise((r) => setTimeout(r, 20));
    assert.deepEqual(
      mod.confirmTurn({ sessionId: 's-joined-confirm', id: missingId }),
      { state: 'pending' },
    );
    // Polling confirmTurn kicks off a fresh syncDoc once the previous failed one ended.
    assert.equal(syncGates.length, 1);
    statusCb?.('joined');
    assert.deepEqual(
      mod.confirmTurn({ sessionId: 's-joined-confirm', id: missingId }),
      { state: 'pending' },
    );
    syncGates.shift()({ ok: true });
    await new Promise((r) => setTimeout(r, 20));
    const absent = mod.confirmTurn({
      sessionId: 's-joined-confirm',
      id: missingId,
    });
    assert.equal(absent.state, 'absent');
    assert.notEqual(absent.retryId, missingId);
  },
);
