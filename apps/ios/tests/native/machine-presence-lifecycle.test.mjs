import test from 'node:test';
import assert from 'node:assert/strict';

test('presence reconnects a stalled join, expires heartbeats and fences replaced transports and teardown', async (t) => {
  t.mock.timers.enable({
    apis: ['setTimeout', 'setInterval', 'Date'],
    now: 100_000,
  });
  const rooms = [];
  class Store {
    states = {};
    getAllStates() {
      return this.states;
    }
    subscribe(listener) {
      this.listener = listener;
      return () => {
        this.listener = undefined;
      };
    }
    destroy() {
      this.destroyed = true;
    }
  }
  class Room {
    constructor({ adaptor }) {
      this.store = adaptor;
      rooms.push(this);
    }
    async join({ onStatusChange }) {
      this.status = onStatusChange;
      return { ok: true };
    }
    async close() {
      this.closed = true;
    }
  }
  t.mock.module('loro-crdt/base64', {
    namedExports: { EphemeralStore: Store },
  });
  t.mock.module('@loro-dev/streams-crdt/loro', {
    namedExports: {
      EphemeralStreamCrdt: Room,
      EphemeralStoreAdaptor: (store) => store,
    },
  });
  const { watchMachinePresence } =
    await import('../../../../packages/cloud-runtime/src/runtime/machine-presence.ts');
  const events = [];
  const stop = watchMachinePresence(
    'w',
    async () => ({
      token: 'fixture',
      gatewayBaseUrl: 'https://example.invalid',
    }),
    (value) => events.push(value),
  );
  t.after(stop);
  const flush = async () => {
    for (let i = 0; i < 8; i++) await Promise.resolve();
  };
  await flush();
  assert.equal(events.at(-1).state, 'unknown');
  assert.equal(rooms.length, 1);
  t.mock.timers.tick(25_000);
  assert.equal(
    rooms[0].closed,
    true,
    'a permanently connecting room must be replaced',
  );
  t.mock.timers.tick(3_000);
  await flush();
  assert.equal(rooms.length, 2);
  rooms[0].status('joined');
  assert.equal(
    events.at(-1).state,
    'unknown',
    'late old callbacks cannot make the workspace live',
  );
  const room = rooms[1];
  room.store.states = {
    a: {
      kind: 'machine',
      machineId: 'a',
      instanceId: 'one',
      updatedAt: Date.now(),
    },
  };
  room.status('joined');
  assert.deepEqual(events.at(-1), { state: 'live', onlineMachineIds: ['a'] });
  t.mock.timers.tick(90_000);
  assert.deepEqual(
    events.at(-1),
    { state: 'live', onlineMachineIds: [] },
    'registration and old heartbeats cannot keep a machine online',
  );
  room.status('reconnecting');
  assert.equal(
    events.at(-1).state,
    'unknown',
    'network uncertainty is not a machine-offline observation',
  );
  t.mock.timers.tick(25_000);
  assert.equal(
    room.closed,
    true,
    'reconnecting after an earlier successful join also has a deadline',
  );
  stop();
  t.mock.timers.tick(60_000);
  await flush();
  assert.equal(rooms.length, 2, 'suspension/logout cancels pending reconnects');
  room.status('joined');
  assert.equal(events.at(-1).state, 'unknown');
});

test('presence readers serve cached O(1) lookups without calling store.getAllStates() and expire across TTL', async (t) => {
  t.mock.timers.enable({
    apis: ['setTimeout', 'setInterval', 'Date'],
    now: 100_000,
  });
  let getAllStatesCalls = 0;
  const rooms = [];
  class Store {
    states = {};
    getAllStates() {
      getAllStatesCalls += 1;
      return this.states;
    }
    subscribe(listener) {
      this.listener = listener;
      return () => {
        this.listener = undefined;
      };
    }
    destroy() {
      this.destroyed = true;
    }
  }
  class Room {
    constructor({ adaptor }) {
      this.store = adaptor;
      rooms.push(this);
    }
    async join({ onStatusChange }) {
      this.status = onStatusChange;
      return { ok: true };
    }
    async close() {
      this.closed = true;
    }
  }
  t.mock.module('loro-crdt/base64', {
    namedExports: { EphemeralStore: Store },
  });
  t.mock.module('@loro-dev/streams-crdt/loro', {
    namedExports: {
      EphemeralStreamCrdt: Room,
      EphemeralStoreAdaptor: (store) => store,
    },
  });
  const { watchMachinePresence } =
    await import('../../../../packages/cloud-runtime/src/runtime/machine-presence.ts?cache=1');

  let sessionReader;
  let liveSessionReader;
  const stop = watchMachinePresence(
    'w',
    async () => ({
      token: 'fixture',
      gatewayBaseUrl: 'https://example.invalid',
    }),
    () => {},
    (reader) => {
      sessionReader = reader;
    },
    (reader) => {
      liveSessionReader = reader;
    },
  );
  t.after(stop);
  const flush = async () => {
    for (let i = 0; i < 8; i++) await Promise.resolve();
  };
  await flush();

  const room = rooms[0];
  room.store.states = {
    s1: {
      kind: 'session',
      sessionId: 's1',
      status: { type: 'running' },
      updatedAt: 13_000,
    },
    s2: {
      kind: 'session',
      sessionId: 's2',
      status: { type: 'requestPermission', requestId: 'req-1' },
      updatedAt: 95_000,
    },
  };
  room.status('joined');
  assert.ok(sessionReader);
  assert.ok(liveSessionReader);

  const callsAfterJoin = getAllStatesCalls;
  for (let i = 0; i < 100; i += 1) {
    assert.equal(sessionReader('s1'), 'running');
    assert.equal(sessionReader('s2'), 'waiting');
    assert.equal(sessionReader('missing'), undefined);
    assert.deepEqual(liveSessionReader('s1'), { type: 'running' });
    assert.deepEqual(liveSessionReader('s2'), {
      type: 'requestPermission',
    });
    assert.equal(liveSessionReader('missing'), undefined);
  }
  assert.equal(
    getAllStatesCalls,
    callsAfterJoin,
    'repeated reads must not invoke store.getAllStates()',
  );

  // Advance 4s (before 5s tick): s1 (updatedAt=13_000) crosses 90s TTL at 103_000.
  t.mock.timers.tick(4_000);
  assert.equal(getAllStatesCalls, callsAfterJoin);
  assert.equal(liveSessionReader('s1'), undefined);
  assert.equal(sessionReader('s1'), undefined);
  assert.equal(sessionReader('s2'), 'waiting');
  assert.equal(getAllStatesCalls, callsAfterJoin);
});
