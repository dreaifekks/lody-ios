import assert from 'node:assert/strict';
import test from 'node:test';
import {
  decodeGenerateSessionTitleReply,
  runGenerateSessionTitle,
} from '../../../../packages/cloud-runtime/src/runtime/generate-session-title.ts';

test('decodeGenerateSessionTitleReply collapses newlines, trims/caps length, and rejects mismatched sessionId', () => {
  const ready = decodeGenerateSessionTitleReply('sess-1', {
    result: {
      type: 'session/generate-title_response',
      sessionId: 'sess-1',
      success: true,
      title: `  Refactor\n\rauth pipeline ${'x'.repeat(220)}  `,
    },
  });
  assert.equal(ready.state, 'ready');
  if (ready.state === 'ready') {
    assert.equal(ready.title.length, 200);
    assert.ok(ready.title.startsWith('Refactor auth pipeline '));
    assert.equal(ready.title.includes('\n'), false);
  }

  const mismatch = decodeGenerateSessionTitleReply('sess-1', {
    result: {
      type: 'session/generate-title_response',
      sessionId: 'sess-other',
      success: true,
      title: 'Wrong session',
    },
  });
  assert.deepEqual(mismatch, { state: 'failed', code: 'generation_failed' });
});

test('decodeGenerateSessionTitleReply maps daemon errors and old-daemon JSON-RPC errors', () => {
  const emptyHistory = decodeGenerateSessionTitleReply('sess-1', {
    result: {
      type: 'session/generate-title_response',
      sessionId: 'sess-1',
      success: false,
      error: { code: 'EMPTY_HISTORY', message: 'No recent messages' },
    },
  });
  assert.deepEqual(emptyHistory, {
    state: 'failed',
    code: 'empty_history',
    message: 'No recent messages',
  });

  const oldDaemon = decodeGenerateSessionTitleReply('sess-1', {
    error: { code: '-32601', message: 'Method not found' },
  });
  assert.deepEqual(oldDaemon, {
    state: 'failed',
    code: 'unsupported',
    message: 'Method not found',
  });

  const methodUnavailable = decodeGenerateSessionTitleReply('sess-1', {
    error: { code: 'method_unavailable', message: 'Unsupported' },
  });
  assert.deepEqual(methodUnavailable, {
    state: 'failed',
    code: 'unsupported',
    message: 'Unsupported',
  });
});

test('runGenerateSessionTitle rejects archived sessions and unsupported machines before RPC', async () => {
  let called = false;
  const archived = await runGenerateSessionTitle({
    sessionId: 'sess-1',
    machineId: 'machine-1',
    archived: true,
    requestedByUserId: 'user-1',
    capabilities: { sessionTitleRegeneration: 1 },
    callRpc: async () => {
      called = true;
      return {};
    },
  });
  assert.deepEqual(archived, { state: 'failed', code: 'session_archived' });
  assert.equal(called, false);

  const unsupported = await runGenerateSessionTitle({
    sessionId: 'sess-1',
    machineId: 'machine-1',
    archived: false,
    requestedByUserId: 'user-1',
    capabilities: { messageQuotes: 1 },
    callRpc: async () => {
      called = true;
      return {};
    },
  });
  assert.deepEqual(unsupported, { state: 'failed', code: 'unsupported' });
  assert.equal(called, false);
});

test('runGenerateSessionTitle forwards exact session/generate-title params and handles cancel & timeout', async (t) => {
  t.mock.timers.enable({ apis: ['setTimeout'] });
  let captured = null;
  const ok = await runGenerateSessionTitle({
    sessionId: 'sess-42',
    machineId: 'machine-9',
    archived: false,
    requestedByUserId: 'user-7',
    capabilities: { sessionTitleRegeneration: 1 },
    callRpc: async (machineId, params) => {
      captured = { machineId, params };
      return {
        result: {
          type: 'session/generate-title_response',
          sessionId: 'sess-42',
          success: true,
          title: 'Fix mobile title dialog',
        },
      };
    },
  });
  assert.deepEqual(captured, {
    machineId: 'machine-9',
    params: { sessionId: 'sess-42', requestedByUserId: 'user-7' },
  });
  assert.deepEqual(ok, { state: 'ready', title: 'Fix mobile title dialog' });

  const abortController = new AbortController();
  const cancelledPromise = runGenerateSessionTitle({
    sessionId: 'sess-42',
    machineId: 'machine-9',
    archived: false,
    requestedByUserId: 'user-7',
    capabilities: { sessionTitleRegeneration: 1 },
    signal: abortController.signal,
    callRpc: (_machineId, _params, signal) =>
      new Promise((_resolve, reject) => {
        signal.addEventListener('abort', () => reject(new Error('cancelled')), {
          once: true,
        });
      }),
  });
  abortController.abort();
  assert.deepEqual(await cancelledPromise, {
    state: 'failed',
    code: 'cancelled',
  });

  const timedOutPromise = runGenerateSessionTitle({
    sessionId: 'sess-42',
    machineId: 'machine-9',
    archived: false,
    requestedByUserId: 'user-7',
    capabilities: { sessionTitleRegeneration: 1 },
    timeoutMs: 500,
    callRpc: (_machineId, _params, signal) =>
      new Promise((_resolve, reject) => {
        signal.addEventListener('abort', () => reject(new Error('cancelled')), {
          once: true,
        });
      }),
  });
  t.mock.timers.tick(500);
  assert.deepEqual(await timedOutPromise, { state: 'failed', code: 'timeout' });
});
