import assert from 'node:assert/strict';
import test from 'node:test';
import {
  pauseEmptyPoll,
  retrySessionRead,
  wakeSessionReads,
} from '../../../../packages/cloud-runtime/src/runtime/session-read.ts';

const tick = () => new Promise((resolve) => setImmediate(resolve));

test('session reads reconnect automatically with capped backoff', async (t) => {
  t.mock.timers.enable({ apis: ['setTimeout'] });
  const controller = new AbortController();
  let attempts = 0;
  const failures = [];
  const result = retrySessionRead(
    controller.signal,
    async () => {
      attempts++;
      if (attempts <= 7) throw new Error('network unavailable');
      return 'fresh history';
    },
    (error) => failures.push(error),
  );
  await tick();
  for (const delay of [1000, 2000, 4000, 8000, 16000, 30000, 30000]) {
    const before = attempts;
    t.mock.timers.tick(delay - 1);
    await tick();
    assert.equal(attempts, before);
    t.mock.timers.tick(1);
    await tick();
    assert.equal(attempts, before + 1);
  }
  assert.equal(await result, 'fresh history');
  assert.equal(failures.length, 7);
});

test('stopping a session cancels a pending retry and ignores late reads', async (t) => {
  t.mock.timers.enable({ apis: ['setTimeout'] });
  const controller = new AbortController();
  let attempts = 0;
  const result = retrySessionRead(
    controller.signal,
    async () => {
      attempts++;
      throw new Error('offline');
    },
    () => {},
  );
  const rejected = assert.rejects(result, { name: 'AbortError' });
  await tick();
  controller.abort();
  await rejected;
  t.mock.timers.tick(60000);
  await tick();
  assert.equal(attempts, 1);

  const late = new AbortController();
  let resolve;
  const pending = retrySessionRead(
    late.signal,
    () =>
      new Promise((done) => {
        resolve = done;
      }),
    () => assert.fail('cancelled reads must not retry'),
  );
  late.abort();
  resolve('stale history');
  await assert.rejects(pending, { name: 'AbortError' });
});

test('a stale read failing after wakeSessionReads retries immediately once, then resumes backoff', async (t) => {
  t.mock.timers.enable({ apis: ['setTimeout'] });
  const controller = new AbortController();
  let attempts = 0;
  let rejectStale;
  const result = retrySessionRead(
    controller.signal,
    () => {
      attempts++;
      if (attempts === 1) {
        return new Promise((_, reject) => {
          rejectStale = reject;
        });
      }
      if (attempts === 2) return Promise.reject(new Error('fresh_failed'));
      return Promise.resolve('recovered');
    },
    () => {},
  );
  await tick();
  assert.equal(attempts, 1);

  // Foreground resume runs before WebKit delivers the stale socket failure.
  wakeSessionReads();
  rejectStale(new Error('network_error'));
  await tick();
  await tick();
  // Immediate retry ran with 0 ms delay, and its failure now enters normal 1000 ms backoff.
  assert.equal(attempts, 2);

  t.mock.timers.tick(999);
  await tick();
  assert.equal(attempts, 2);
  t.mock.timers.tick(1);
  await tick();
  assert.equal(await result, 'recovered');
  assert.equal(attempts, 3);
});

test('pauseEmptyPoll resolves early on wakeSessionReads and aborts on signal', async (t) => {
  t.mock.timers.enable({ apis: ['setTimeout'] });
  const controller = new AbortController();
  let woke = false;
  const wait = pauseEmptyPoll(1000, controller.signal).then(() => {
    woke = true;
  });
  await tick();
  assert.equal(woke, false);
  wakeSessionReads();
  await wait;
  assert.equal(woke, true);

  const aborted = new AbortController();
  const cancelled = pauseEmptyPoll(1000, aborted.signal);
  aborted.abort(new Error('stopped'));
  await assert.rejects(cancelled, /stopped/);
});
