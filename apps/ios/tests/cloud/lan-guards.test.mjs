import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import test from 'node:test';
import { build } from 'esbuild';
import { IDBFactory, IDBKeyRange } from 'fake-indexeddb';
import { createLoroDocAdapter } from '@loro-dev/streams-crdt/loro';
import { IndexedDBStorageAdaptor } from 'loro-repo/storage/indexeddb';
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
