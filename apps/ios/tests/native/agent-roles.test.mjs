import assert from 'node:assert/strict';
import test from 'node:test';
import { build } from 'esbuild';
import { Flock } from '@loro-dev/flock-wasm/base64';
import { openTestSession } from '../helpers.mjs';

const bundle = await build({
  stdin: {
    contents: `export {roleSettings,roleSnapshot} from './packages/cloud-runtime/src/runtime/role-settings.ts';
export {roleMentions,workspaceRoleMentions} from './packages/cloud-runtime/src/runtime/agent-roles.ts';
export {expandMentions} from './packages/cloud-runtime/src/runtime/mention-expansion.ts';
export {registerMentions} from './packages/cloud-runtime/src/runtime/handlers/mentions.ts';
export {registerSettings} from './packages/cloud-runtime/src/runtime/handlers/settings.ts';`,
    resolveDir: process.cwd(),
  },
  bundle: true,
  format: 'esm',
  platform: 'browser',
  write: false,
  plugins: [
    {
      name: 'streams',
      setup(b) {
        b.onResolve({ filter: /^@loro-dev\/streams-client$/ }, () => ({
          path: 'mock',
          namespace: 'test',
        }));
        b.onLoad({ filter: /.*/, namespace: 'test' }, () => ({
          contents: `export * from ${JSON.stringify(import.meta.resolve('@loro-dev/streams-client').replace(/^file:\/\//, ''))}; export class StreamsClient { constructor(args) { return new globalThis.__roleClient(args); } }`,
          resolveDir: '/',
        }));
      },
    },
  ],
});
const runtime = await import(
  `data:text/javascript;base64,${Buffer.from(bundle.outputFiles[0].text).toString('base64')}`
);
const grant = async () => ({
  token: 'fixture',
  gatewayBaseUrl: 'https://example.invalid',
});
const fields = (name = 'Reviewer') => ({
  name,
  description: 'Find regressions',
  promptPrefix: 'Review carefully.',
  visibility: 'private',
});
const row = (id, patch = {}) => ({
  v: 1,
  id,
  ownerUserId: 'me',
  ...fields(id),
  machineId: 'm1',
  agentConfigId: 'a1',
  runConfig: { modelId: 'model', configOptionValues: { safe: 'yes' } },
  revision: 1,
  createdAt: 1,
  updatedAt: 1,
  ...patch,
});
function catalog(machineIds = ['m1', 'm2']) {
  const remote = new Flock(`role-${crypto.randomUUID()}`),
    meta = new Flock('meta');
  const machines = new Map(
    machineIds.map((machineId, i) => {
      const flock = new Flock(machineId);
      flock.set(['agentConfig', `a${i + 1}`], {
        id: `a${i + 1}`,
        machineId,
        name: 'Coder',
        cliType: 'builtin',
        agentType: 'codex',
        env: { TOKEN: 'fixture-secret' },
      });
      flock.commit();
      meta.set(['m', `machine-${machineId}`, 'name'], `Machine ${i + 1}`);
      return [machineId, flock];
    }),
  );
  meta.commit();
  let presence = { state: 'live', onlineMachineIds: ['m1', 'm2'] };
  let writes = 0,
    creates = 0,
    denied = false,
    lost = false,
    missing = false,
    bootstrapHook;
  globalThis.__roleClient = class {
    constructor({ url }) {
      assert.equal(
        decodeURIComponent(url),
        'https://example.invalid/ds/lody/w:wf:workspace',
      );
    }
    async bootstrap() {
      bootstrapHook?.();
      if (missing) return { ok: false, result: { code: 'not_found' } };
      return {
        ok: true,
        result: {
          snapshotOffset: '1',
          snapshot: { body: remote.exportFile() },
          updates: [],
          nextOffset: '1',
          upToDate: true,
        },
      };
    }
    async create() {
      creates++;
      missing = false;
      return { ok: true, result: {} };
    }
    async append({ part }) {
      writes++;
      if (denied) return { ok: false, result: { code: 'forbidden' } };
      assert.equal(
        new DataView(part.body.buffer, part.body.byteOffset).getUint32(0),
        part.body.length - 4,
      );
      remote.importJson(
        JSON.parse(new TextDecoder().decode(part.body.subarray(4))),
      );
      if (lost) throw new Error('lost ACK');
      return { ok: true, result: {} };
    }
  };
  const put = (id, patch = {}) => {
    remote.set(['agentRole', id], row(id, patch));
    remote.commit();
  };
  const call = (request, user = 'me', check = () => {}) =>
    runtime.roleSettings(
      { workspaceId: 'w', ...request },
      user,
      meta,
      machines,
      grant,
      AbortSignal.timeout(5000),
      check,
    );
  return {
    remote,
    meta,
    machines,
    put,
    call,
    list: (user) => call({ action: 'list' }, user),
    presence: (value) => (presence = value),
    writes: () => writes,
    creates: () => creates,
    deny: () => (denied = true),
    lose: () => (lost = true),
    missing: () => (missing = true),
    bootstrap: (fn) => (bootstrapHook = fn),
    save: (base, patch) =>
      call({
        action: 'save',
        id: base.id,
        base,
        fields: {
          name: base.name,
          description: base.description,
          promptPrefix: base.promptPrefix,
          visibility: base.visibility,
          ...patch,
        },
      }),
    mentions: () =>
      runtime.workspaceRoleMentions('w', 'me', machines, grant, () => presence),
  };
}
test('discovery filters private rows, keeps broken targets visible, and lists only safe pinned run config', async () => {
  const c = catalog();
  c.put('mine', {
    emoji: '🧪',
    runConfig: {
      modelId: 'model',
      configOptionValues: { safe: 'yes', api_key: 'fixture-secret' },
      memory: { providerId: 'p', memoryId: 'fixture-memory' },
    },
  });
  c.put('shared', { ownerUserId: 'other', visibility: 'workspace' });
  c.put('hidden', { ownerUserId: 'other' });
  c.put('broken', { agentConfigId: 'deleted' });
  c.put('future', { v: 3 });
  c.put('malformed-memory', {
    runConfig: {
      memory: { providerId: 'p', memoryId: 'm', secret: 'fixture-secret' },
    },
  });
  const snapshot = await c.list();
  assert.deepEqual(
    snapshot.roles.map((x) => x.id),
    ['broken', 'mine', 'shared'],
  );
  assert.equal(snapshot.roles[0].targets[0].state, 'agentUnavailable');
  assert.equal(snapshot.roles[0].targets[0].machineName, 'Machine 1');
  assert.equal(JSON.stringify(snapshot).includes('fixture-secret'), false);
  // The new-chat Role row seeds the composer from what a target pins (web), so the
  // safe pinned values are listed; secret-shaped keys and memory never leave the row.
  const mine = snapshot.roles.find((role) => role.id === 'mine');
  assert.deepEqual(mine.targets[0].runConfig, {
    modelId: 'model',
    configOptionValues: { safe: 'yes' },
  });
  assert.equal(mine.emoji, '🧪');
  assert.equal(snapshot.roles.find((role) => role.id === 'shared').emoji, '🪼');
  assert.equal(JSON.stringify(snapshot).includes('fixture-memory'), false);
  assert.deepEqual(
    (await c.mentions()).items.map((x) => x.path),
    ['mine', 'shared'],
  );
  assert.deepEqual(
    (await c.list('other')).roles.map((x) => x.id),
    ['hidden', 'shared'],
  );
});
test('a new private role uses a verified Agent and round-trips through the official framed Flock row', async () => {
  const c = catalog();
  c.missing();
  assert.equal((await c.list()).roles.length, 0);
  assert.equal(c.creates(), 0);
  await assert.rejects(
    c.call({
      action: 'save',
      id: 'new',
      base: null,
      fields: fields(''),
      target: { machineId: 'm1', agentConfigId: 'a1' },
    }),
    /role_invalid/,
  );
  assert.equal(c.creates(), 0, 'Validation precedes stream creation');
  const result = await c.call({
    action: 'save',
    id: 'new',
    base: null,
    fields: fields(),
    target: { machineId: 'm2', agentConfigId: 'a2' },
  });
  assert.equal(c.creates(), 1);
  assert.equal(c.writes(), 1);
  assert.equal(result.roles[0].visibility, 'private');
  const saved = c.remote.get(['agentRole', 'new']);
  assert.equal(saved.v, 1);
  assert.equal(saved.ownerUserId, 'me');
  assert.equal(saved.machineId, 'm2');
  assert.deepEqual(saved.runConfig, {});
  assert.equal(saved.revision, 1);
  await assert.rejects(
    c.call({
      action: 'save',
      id: 'new',
      base: null,
      fields: fields(),
      target: { machineId: 'm2', agentConfigId: 'a2' },
    }),
    /role_conflict/,
  );
  assert.equal(c.writes(), 1, 'An uncertain create ID is never replayed');
});
test('editing shared fields preserves v2 targets, memory, future fields and frozen run config; no-op keeps revision', async () => {
  const c = catalog();
  const targets = [
    {
      machineId: 'm1',
      agentConfigId: 'a1',
      alias: 'Studio-review',
      runConfig: { modelId: 'm', memory: { providerId: 'p', memoryId: 'mem' } },
    },
    {
      machineId: 'm2',
      agentConfigId: 'a2',
      runConfig: { modeId: 'plan', configOptionValues: { reasoning: 'high' } },
    },
  ];
  c.put('multi', {
    v: 2,
    targets,
    futureField: { keep: 'yes' },
    description: '  Old guidance  ',
    promptPrefix: '  Prefix  ',
  });
  const initial = (await c.list()).roles[0];
  // Swift JSONSerialization may reorder object keys while preserving the same value.
  const base = Object.fromEntries(Object.entries(initial).reverse());
  base.targets = base.targets.map((target) =>
    Object.fromEntries(Object.entries(target).reverse()),
  );
  await c.save(base, {});
  assert.equal(c.writes(), 0);
  await c.save(base, {
    name: 'Mobile',
    description: 'New guidance',
    visibility: 'workspace',
  });
  const saved = c.remote.get(['agentRole', 'multi']);
  assert.equal(saved.v, 2);
  assert.deepEqual(saved.targets, targets);
  assert.deepEqual(saved.futureField, { keep: 'yes' });
  assert.equal(saved.revision, 2);
  assert.equal(saved.createdAt, 1);
  const mentions = await c.mentions();
  assert.deepEqual(mentions.items.map((x) => x.path).sort(), [
    'multi@m1',
    'multi@m2',
  ]);
  assert.ok(mentions.items.every((x) => x.subtitle === 'New guidance'));
  console.log(
    JSON.stringify({
      observation: 'metadata-edit',
      storedVersion: saved.v,
      revision: saved.revision,
      targetsPreserved: true,
      mentions: mentions.items.map((x) => x.insertText),
    }),
  );
});
test('switching an inline target preserves memory on the same machine and only carries it across machines with a matching association', async () => {
  const c = catalog();
  const m1 = c.machines.get('m1');
  m1.set(['agentConfig', 'a1b'], {
    id: 'a1b',
    machineId: 'm1',
    name: 'Researcher',
    cliType: 'builtin',
    agentType: 'claude',
  });
  m1.commit();
  const memory = { providerId: 'p', memoryId: 'mem' };
  c.put('review', {
    alias: 'Studio-review',
    runConfig: { modelId: 'old', modeId: 'plan', memory },
  });

  // Same-machine switch clears model/mode and keeps the machine's memory binding.
  const [initial] = (await c.list()).roles;
  const sameMachineRequest = {
    action: 'save',
    id: initial.id,
    base: initial,
    fields: fields(initial.name),
    targetChanges: [
      { fromMachineId: 'm1', machineId: 'm1', agentConfigId: 'a1b' },
    ],
  };
  await c.call(sameMachineRequest);
  const sameMachine = c.remote.get(['agentRole', initial.id]);
  assert.equal(sameMachine.v, 1);
  assert.equal(sameMachine.machineId, 'm1');
  assert.equal(sameMachine.agentConfigId, 'a1b');
  assert.equal(sameMachine.alias, 'Studio-review');
  assert.equal(sameMachine.revision, 2);
  assert.deepEqual(sameMachine.runConfig, { memory });
  await assert.rejects(c.call(sameMachineRequest), /role_conflict/);
  assert.equal(c.writes(), 1);

  // Moving to another machine without that memory association drops memory.
  const [afterSame] = (await c.list()).roles;
  await c.call({
    action: 'save',
    id: afterSame.id,
    base: afterSame,
    fields: fields(afterSame.name),
    targetChanges: [
      { fromMachineId: 'm1', machineId: 'm2', agentConfigId: 'a2' },
    ],
  });
  const movedWithoutMemory = c.remote.get(['agentRole', initial.id]);
  assert.equal(movedWithoutMemory.machineId, 'm2');
  assert.equal(movedWithoutMemory.agentConfigId, 'a2');
  assert.deepEqual(movedWithoutMemory.runConfig, {});

  // Moving to another machine that has the same memory association preserves it.
  const m2 = c.machines.get('m2');
  m2.set(['memory', 'p', 'mem'], {
    providerId: 'p',
    memoryId: 'mem',
    machineId: 'm2',
    name: 'Shared identity',
  });
  m2.commit();
  c.put('with-memory', {
    runConfig: { modelId: 'old', memory },
  });
  const withMemory = (await c.list()).roles.find(
    (role) => role.id === 'with-memory',
  );
  await c.call({
    action: 'save',
    id: withMemory.id,
    base: withMemory,
    fields: fields(withMemory.name),
    targetChanges: [
      { fromMachineId: 'm1', machineId: 'm2', agentConfigId: 'a2' },
    ],
  });
  const movedWithMemory = c.remote.get(['agentRole', 'with-memory']);
  assert.equal(movedWithMemory.machineId, 'm2');
  assert.equal(movedWithMemory.agentConfigId, 'a2');
  assert.deepEqual(movedWithMemory.runConfig, { memory });
  const readback = (await c.list()).roles.find(
    (role) => role.id === 'with-memory',
  );
  assert.equal(readback.targets[0].agentConfigId, 'a2');
});

test('switches in v2 and legacy additional targets preserve the other binding', async () => {
  for (const v of [1, 2]) {
    const c = catalog();
    const first = {
      machineId: 'm1',
      agentConfigId: 'a1',
      runConfig: { modelId: 'keep' },
    };
    const second = {
      machineId: 'm2',
      agentConfigId: 'removed',
      runConfig: { modeId: 'old' },
      future: 'keep',
    };
    c.put(
      'multi',
      v === 1
        ? { ...first, additionalTargets: [second] }
        : { v, targets: [first, second] },
    );
    const [base] = (await c.list()).roles;
    const request = {
      action: 'save',
      id: base.id,
      base,
      fields: fields(base.name),
    };
    for (const [machineId, agentConfigId, error] of [
      ['m1', 'a1', /role_invalid/],
      ['m2', 'removed-again', /role_target_unavailable/],
    ]) {
      await assert.rejects(
        c.call({
          ...request,
          targetChanges: [{ fromMachineId: 'm2', machineId, agentConfigId }],
        }),
        error,
      );
    }
    assert.equal(c.writes(), 0);
    await c.call({
      ...request,
      targetChanges: [
        { fromMachineId: 'm2', machineId: 'm2', agentConfigId: 'a2' },
      ],
    });
    const saved = c.remote.get(['agentRole', base.id]);
    assert.equal(saved.v, v);
    const [storedFirst, storedSecond] =
      v === 1 ? [saved, ...saved.additionalTargets] : saved.targets;
    assert.deepEqual(storedFirst.runConfig, first.runConfig);
    assert.deepEqual(storedSecond, {
      ...second,
      agentConfigId: 'a2',
      runConfig: {},
    });
    assert.equal(c.writes(), 1);
  }
});

test('moving bindings prunes shadowed duplicate targets instead of exposing stale config', async () => {
  for (const v of [1, 2]) {
    const c = catalog(['m1', 'm2', 'm3']);
    const first = { machineId: 'm1', agentConfigId: 'a1' };
    const hidden = { ...first, alias: 'Old', runConfig: { modelId: 'old' } };
    const second = {
      machineId: 'm2',
      agentConfigId: 'a2',
      alias: 'Current',
      runConfig: { memory: { providerId: 'p', memoryId: 'mem' } },
    };
    c.put(
      'multi',
      v === 1
        ? { ...first, additionalTargets: [hidden, second] }
        : { v, targets: [first, hidden, second] },
    );
    const [base] = (await c.list()).roles;
    assert.equal(base.targets.length, 2);
    await c.call({
      action: 'save',
      id: base.id,
      base,
      fields: fields(base.name),
      targetChanges: [
        { fromMachineId: 'm1', machineId: 'm3', agentConfigId: 'a3' },
        { fromMachineId: 'm2', machineId: 'm1', agentConfigId: 'a1' },
      ],
    });
    assert.equal(c.writes(), 1);
    const saved = c.remote.get(['agentRole', base.id]);
    const storedTargets =
      v === 1 ? [saved, ...(saved.additionalTargets ?? [])] : saved.targets;
    assert.equal(storedTargets.length, 2);
    assert.equal(storedTargets[0].machineId, 'm3');
    assert.equal(storedTargets[0].agentConfigId, 'a3');
    assert.equal(storedTargets[1].machineId, 'm1');
    assert.equal(storedTargets[1].agentConfigId, 'a1');
    assert.equal(storedTargets[1].alias, 'Current');
    assert.deepEqual(storedTargets[1].runConfig, {});
  }
});

test('only the owner can mutate; private and forged bases do not bypass discovery or write grants', async () => {
  const c = catalog();
  c.put('shared', { visibility: 'workspace', ownerUserId: 'other' });
  c.put('private', { ownerUserId: 'other' });
  const shared = (await c.list()).roles[0];
  await assert.rejects(
    c.save({ ...shared, ownerUserId: 'me' }, { name: 'Takeover' }),
    /role_read_only/,
  );
  await assert.rejects(
    c.call({ action: 'delete', base: shared }),
    /role_read_only/,
  );
  await assert.rejects(
    c.call({
      action: 'delete',
      base: { ...shared, id: 'private', ownerUserId: 'me' },
    }),
    /role_read_only/,
  );
  assert.equal(c.writes(), 0);
  c.put('owned');
  const owned = (await c.list()).roles.find((x) => x.id === 'owned');
  c.deny();
  await assert.rejects(c.save(owned, { name: 'Denied' }), /role_forbidden/);
  assert.equal(c.remote.get(['agentRole', 'owned']).name, 'owned');
  c.bootstrap(() => {
    throw new Error('forbidden');
  });
  await assert.rejects(c.list(), /role_forbidden/);
});
test('name aliases, invalid bindings, stale save/delete and workspace changes are rejected before append', async () => {
  const c = catalog();
  c.put('one', { name: 'Code Reviewer' });
  c.put('two');
  let base = (await c.list()).roles.find((x) => x.id === 'two');
  await assert.rejects(
    c.save(base, { name: 'Code-Reviewer' }),
    /role_duplicate/,
  );
  await assert.rejects(
    c.call({
      action: 'save',
      id: 'missing',
      base: null,
      fields: fields(),
      target: { machineId: 'm2', agentConfigId: 'a1' },
    }),
    /role_target_unavailable/,
  );
  c.put('two', { revision: 2, promptPrefix: 'Updated on desktop' });
  await assert.rejects(c.save(base, { name: 'Overwrite' }), /role_conflict/);
  await assert.rejects(c.call({ action: 'delete', base }), /role_conflict/);
  let switched = false;
  c.bootstrap(() => (switched = true));
  await assert.rejects(
    c.call({ action: 'list' }, 'me', () => {
      if (switched) throw new Error('workspace_changed');
    }),
    /workspace_changed/,
  );
  assert.equal(c.writes(), 0);
});
test('a lost delete ACK requires refresh and never replays a destructive write', async () => {
  const c = catalog();
  c.put('delete');
  const base = (await c.list()).roles[0];
  c.lose();
  await assert.rejects(
    c.call({ action: 'delete', base }),
    /role_write_unknown/,
  );
  assert.equal(c.writes(), 1);
  assert.equal((await c.list()).roles.length, 0);
  await assert.rejects(c.call({ action: 'delete', base }), /role_read_only/);
  assert.equal(c.writes(), 1);
  console.log(
    JSON.stringify({
      observation: 'lost-delete-ack',
      writes: c.writes(),
      readback: 'absent',
    }),
  );
});
test('fresh v2 role references reach durable history and queue with an explicit machine, never change the current turn Role', async () => {
  const c = catalog();
  c.put('multi', {
    v: 2,
    targets: [
      { machineId: 'm1', agentConfigId: 'a1' },
      { machineId: 'm2', agentConfigId: 'a2' },
    ],
  });
  const base = (await c.list()).roles[0];
  await c.save(base, { name: 'Latest', promptPrefix: 'LATEST INSTRUCTIONS' });
  const calls = [];
  const f = await openTestSession({
    onRpc(request) {
      calls.push(request);
      return { result: { accepted: true } };
    },
  });
  const args = {
    sessionId: 's1',
    machineId: 'm1',
    userId: 'u1',
    cliType: 'builtin',
    agentType: 'codex',
    text: '@role:multi@m2 Review changes',
  };
  const expand = (text) => runtime.expandMentions(text, c.mentions);
  try {
    const result = await f.runtime.sendTurn(args, expand);
    assert.equal(result.state, 'accepted');
    const prompt = calls[0].params.inputConfig.prompt;
    assert.equal(
      prompt,
      '[Agent Role: Latest (agentRoleId: multi, agentRoleMachineId: m2)] Review changes',
    );
    assert.equal(
      prompt.includes('LATEST INSTRUCTIONS'),
      false,
      'Only IDs cross into the instruction; daemon resolves the catalog',
    );
    assert.equal(calls[0].params.inputConfig.agentRoleId, undefined);
    assert.equal(f.server.toJSON().history[0].inputConfig.prompt, prompt);
    const queued = await f.runtime.sendTurn({ ...args, queue: true }, expand);
    assert.equal(queued.state, 'queued');
    assert.equal(f.server.toJSON().mq[0].acpSessionConfig.prompt, prompt);
    const latest = (await c.list()).roles[0];
    await c.call({ action: 'delete', base: latest });
    const count = f.appends.length;
    const blocked = await f.runtime.sendTurn({ ...args, queue: true }, expand);
    assert.equal(blocked.state, 'not_sent');
    assert.equal(f.appends.length, count);
    assert.equal(calls.length, 1);
    console.log(
      JSON.stringify({
        observation: 'role-reference-delivery',
        persisted: f.server.toJSON().history[0].inputConfig.prompt,
        queued: f.server.toJSON().mq[0].acpSessionConfig.prompt,
        deletedReference: blocked.state,
      }),
    );
  } finally {
    f.runtime.closeSession();
  }
});

test('Role references retain all authorized machines while presence syncs', async () => {
  const c = catalog();
  c.put('multi', {
    v: 2,
    targets: [
      { machineId: 'm1', agentConfigId: 'a1' },
      { machineId: 'm2', agentConfigId: 'a2' },
    ],
  });
  c.presence({ state: 'live', onlineMachineIds: ['m2'] });
  assert.deepEqual(
    (await c.mentions()).items.map((item) => item.path),
    ['multi@m1', 'multi@m2'],
  );
  c.bootstrap(() => c.presence({ state: 'unknown', onlineMachineIds: [] }));
  const unavailable = await c.mentions();
  assert.equal(unavailable.incomplete, true);
  assert.deepEqual(
    unavailable.items.map((item) => item.path),
    ['multi@m1', 'multi@m2'],
  );
  // An authorized Role target still expands while presence syncs; a missing target rejects.
  assert.equal(
    await runtime.expandMentions('@role:multi@m2', c.mentions),
    '[Agent Role: multi (agentRoleId: multi, agentRoleMachineId: m2)]',
  );
  await assert.rejects(
    runtime.expandMentions('@role:missing@m2', c.mentions),
    /mention_expansion_failed/,
  );
  assert.equal(c.writes(), 0);
});

test('legacy Role primary targets do not borrow the Role id and target key namespaces stay distinct', async () => {
  const { readRole } =
    await import('../../../../packages/cloud-runtime/src/protocol/agent-roles.ts');
  const legacy = row('legacy', {
    additionalTargets: [
      { machineId: 'm1', agentConfigId: 'a1' },
      { machineId: 'm2', agentConfigId: 'a2' },
    ],
  });
  const targets = readRole(legacy, 'legacy').targets;
  assert.deepEqual(
    targets.map((target) => [target.machineId, target.id]),
    [
      ['m1', undefined],
      ['m2', undefined],
    ],
  );
  const v2 = row('multi', {
    v: 2,
    targets: [
      { id: 'm2', machineId: 'm1', agentConfigId: 'a1' },
      { machineId: 'm2', agentConfigId: 'a2' },
    ],
  });
  assert.equal(readRole(v2, 'multi').targets.length, 2);
  for (const id of ['', 'bad id', 'bad@id', 7]) {
    const invalid = {
      ...v2,
      targets: [{ id, machineId: 'm1', agentConfigId: 'a1' }],
    };
    assert.equal(readRole(invalid, 'multi'), undefined);
  }
});

test('Role settings preserve target ids and reject editing a replaced target', async () => {
  const c = catalog();
  const target = { id: 'original', machineId: 'm1', agentConfigId: 'a1' };
  c.put('stable', { v: 2, targets: [target] });
  const base = (await c.list()).roles[0];
  assert.equal(base.targets[0].id, 'original');
  c.put('stable', { v: 2, targets: [{ ...target, id: 'replacement' }] });
  await assert.rejects(c.save(base, { name: 'Stale edit' }), /role_conflict/);
  assert.equal(c.writes(), 0);
});

test('same-machine v2 targets keep separate mention identities, with the preferred machine first', async () => {
  const c = catalog();
  c.put('instances', {
    v: 2,
    targets: [
      { id: 'first', machineId: 'm1', agentConfigId: 'a1' },
      { id: 'second', machineId: 'm1', agentConfigId: 'a1', alias: 'Second' },
      { id: 'remote', machineId: 'm2', agentConfigId: 'a2' },
    ],
  });
  const mentions = runtime.roleMentions(
    c.remote.scan(),
    'me',
    c.machines,
    { state: 'live', onlineMachineIds: ['m1', 'm2'] },
    new Map([
      ['m1', 'Home'],
      ['m2', 'Remote'],
    ]),
    'm2',
  );
  assert.equal(mentions.items[0].path, 'instances@m2@remote');
  assert.deepEqual(
    new Set(mentions.items.map((item) => item.path)),
    new Set([
      'instances@m1@first',
      'instances@m1@second',
      'instances@m2@remote',
    ]),
  );
  assert.match(
    mentions.items.find((item) => item.path.endsWith('@first')).name,
    /Home/,
  );
  const expanded = await runtime.expandMentions(
    '@role:instances@m1@second',
    async () => mentions,
  );
  assert.match(expanded, /agentRoleMachineId: m1, agentRoleInstanceId: second/);
  const expandedRemote = await runtime.expandMentions(
    '@role:instances@m2@remote',
    async () => mentions,
  );
  assert.match(
    expandedRemote,
    /agentRoleMachineId: m2, agentRoleInstanceId: remote/,
  );
  // Legacy `@role:<id>@<machineId>` draft token uniquely resolves to the single target on m2.
  const expandedLegacyRemote = await runtime.expandMentions(
    '@role:instances@m2',
    async () => mentions,
  );
  assert.equal(expandedLegacyRemote, expandedRemote);
  // Legacy `@role:<id>@<machineId>` with multiple targets on m1 fails instead of guessing.
  await assert.rejects(
    runtime.expandMentions('@role:instances@m1', async () => mentions),
    /mention_expansion_failed/,
  );
});

test('fork v1 instances retain every machine and same-machine identity through discovery, editing and expansion', async () => {
  const c = catalog();
  const instances = [
    {
      id: 'nuc-opus',
      machineId: 'm1',
      agentConfigId: 'a1',
      alias: 'Opus',
      runConfig: { modelId: 'opus' },
    },
    {
      id: 'nuc-sol',
      machineId: 'm1',
      agentConfigId: 'a1',
      alias: 'Sol',
      runConfig: { modelId: 'sol' },
    },
    {
      id: 'mini-sol',
      machineId: 'm2',
      agentConfigId: 'a2',
      alias: 'Mini',
      runConfig: { memory: { providerId: 'p', memoryId: 'm' } },
    },
  ];
  c.put('fork', { instances, targetId: 'nuc-opus' });
  const base = (await c.list()).roles[0];
  assert.deepEqual(
    base.targets.map((target) => target.id),
    instances.map((target) => target.id),
  );
  const mentions = runtime.roleMentions(
    c.remote.scan(),
    'me',
    c.machines,
    { state: 'unknown', onlineMachineIds: [] },
    new Map([
      ['m1', 'NUC'],
      ['m2', 'Mini'],
    ]),
    'm2',
  );
  assert.equal(mentions.incomplete, true);
  assert.deepEqual(
    mentions.items.map((item) => item.path),
    ['fork@m2@mini-sol', 'fork@m1@nuc-opus', 'fork@m1@nuc-sol'],
  );
  await c.save(base, { name: 'Changed on iOS' });
  assert.deepEqual(c.remote.get(['agentRole', 'fork']).instances, instances);
  assert.equal(c.remote.get(['agentRole', 'fork']).targetId, 'nuc-opus');
  const expanded = await runtime.expandMentions(
    '@role:fork@m1@nuc-sol',
    c.mentions,
  );
  assert.equal(
    expanded,
    '[Agent Role: Changed on iOS (agentRoleId: fork, agentRoleMachineId: m1, agentRoleInstanceId: nuc-sol)]',
  );
  c.put('inline', { targetId: 'stable-primary' });
  const inline = (await c.list()).roles.find((role) => role.id === 'inline');
  assert.equal(inline.targets[0].id, 'stable-primary');
});

test('Role runConfig migrates legacy Antigravity auto_review to auto', async () => {
  const c = catalog();
  c.machines.get('m1').set(['agentConfig', 'agy'], {
    id: 'agy',
    machineId: 'm1',
    name: 'Antigravity',
    cliType: 'registry',
    agentType: 'antigravity',
  });
  c.machines.get('m1').commit();
  c.put('builtin-role', {
    runConfig: {
      modelId: 'gemini-3.8-flash',
      modeId: 'auto_review',
      configOptionValues: { mode: 'auto_review', thought_level: 'high' },
    },
  });
  c.put('agy-role', {
    agentConfigId: 'agy',
    runConfig: {
      modelId: 'gemini-3.8-flash',
      modeId: 'auto_review',
      configOptionValues: { mode: 'auto_review', thought_level: 'high' },
    },
  });
  const roles = (await c.list()).roles;
  const builtin = roles.find((role) => role.id === 'builtin-role');
  assert.deepEqual(builtin.targets[0].runConfig, {
    modelId: 'gemini-3.8-flash',
    modeId: 'auto',
    configOptionValues: { thought_level: 'high' },
  });
  const registry = roles.find((role) => role.id === 'agy-role');
  assert.deepEqual(registry.targets[0].runConfig, {
    modelId: 'gemini-3.8-flash',
    configOptionValues: { mode: 'auto', thought_level: 'high' },
  });
});

test('a Role on a healthy computer still expands while another catalog cannot sync', async () => {
  const c = catalog();
  c.put('reviewer');
  c.put('other', { machineId: 'm2', agentConfigId: 'a2' });
  const unhealthy = new Set(['m2']);
  const catalogFor = runtime.registerMentions({
    state: {
      workspace: 'w',
      userId: 'me',
      metaReplica: { flock: c.meta },
      catalogs: new Map(),
      machineReplicas: c.machines,
      unhealthy,
      presence: { state: 'live', onlineMachineIds: ['m1', 'm2'] },
    },
    channel: { handle() {} },
    getGrant: grant,
  });
  const partial = await catalogFor({
    category: 'role',
    workspaceId: 'w',
    userId: 'me',
  });
  assert.deepEqual(
    partial.items.map((item) => item.path),
    ['reviewer'],
  );
  assert.equal(partial.incomplete, true);
  const expand = () =>
    runtime.expandMentions('@role:reviewer', (category) =>
      catalogFor({ category, workspaceId: 'w', userId: 'me' }),
    );
  assert.equal(
    await expand(),
    '[Agent Role: reviewer (agentRoleId: reviewer)]',
  );
  unhealthy.add('m1');
  await assert.rejects(expand(), /mention_expansion_failed/);
  unhealthy.clear();
  unhealthy.add('meta');
  await assert.rejects(expand(), /mention_expansion_failed/);
});

test('agentRoles handler ignores unhealthy machine streams, reuses synced workspaceReplica, and updates it on writes', async () => {
  const c = catalog();
  c.put('reviewer');
  c.put('other-machine', { machineId: 'm2', agentConfigId: 'a2' });
  const workspaceFlock = new Flock('ws-synced');
  workspaceFlock.importFile(c.remote.exportFile());
  const unhealthy = new Set(['m2']);
  const handlers = new Map();
  let refreshed = 0;
  let bootstraps = 0;
  c.bootstrap(() => {
    bootstraps++;
  });
  const state = {
    workspace: 'w',
    userId: 'me',
    metaReplica: { flock: c.meta },
    workspaceReplica: { flock: workspaceFlock, synced: true, missing: false },
    catalogs: new Map(),
    machineReplicas: c.machines,
    unhealthy,
    presence: { state: 'live', onlineMachineIds: ['m1'] },
  };
  runtime.registerSettings({
    state,
    channel: {
      handle(name, fn) {
        handlers.set(name, fn);
      },
      emit() {},
    },
    getGrant: grant,
    publish() {},
    refreshWorkspace() {
      refreshed++;
    },
  });
  const agentRoles = handlers.get('agentRoles');
  // Unhealthy machine m2 must not fail agentRoles; synced workspaceReplica avoids any bootstrap.
  const listed = await agentRoles({
    workspaceId: 'w',
    userId: 'me',
    action: 'list',
  });
  assert.equal(bootstraps, 0);
  assert.deepEqual(
    listed.agents.map((a) => a.machineId),
    ['m1'],
  );
  assert.equal(
    listed.roles.find((r) => r.id === 'other-machine').targets[0].state,
    'machineUnavailable',
  );
  // Saving bootstraps fresh, updates remote, and merges into the synced workspaceReplica immediately.
  const reviewer = listed.roles.find((r) => r.id === 'reviewer');
  const saved = await agentRoles({
    workspaceId: 'w',
    userId: 'me',
    action: 'save',
    id: reviewer.id,
    base: reviewer,
    fields: {
      name: 'Renamed Reviewer',
      description: reviewer.description,
      promptPrefix: reviewer.promptPrefix,
      visibility: reviewer.visibility,
    },
  });
  assert.equal(bootstraps, 1);
  assert.equal(
    saved.roles.find((r) => r.id === 'reviewer').name,
    'Renamed Reviewer',
  );
  const reread = await agentRoles({
    workspaceId: 'w',
    userId: 'me',
    action: 'list',
  });
  assert.equal(bootstraps, 1, 'Immediate reread uses updated workspaceReplica');
  assert.equal(
    reread.roles.find((r) => r.id === 'reviewer').name,
    'Renamed Reviewer',
  );
  // If workspaceReplica was marked missing, a list that discovers the stream wakes the watcher.
  state.workspaceReplica = {
    flock: new Flock('ws-missing'),
    missing: true,
    synced: false,
  };
  const discovered = await agentRoles({
    workspaceId: 'w',
    userId: 'me',
    action: 'list',
  });
  assert.equal(refreshed, 1);
  assert.equal(
    discovered.roles.find((r) => r.id === 'reviewer').name,
    'Renamed Reviewer',
  );
  // An active error-free meta catch-up resolves before agentRoles list checks replicaScope.
  let finishCatchUp;
  const catchingUp = new Map([
    [
      'meta',
      new Promise((resolve) => {
        finishCatchUp = resolve;
      }),
    ],
  ]);
  state.catchingUp = catchingUp;
  state.workspaceReplica = {
    flock: workspaceFlock,
    synced: true,
    missing: false,
  };
  unhealthy.add('meta');
  const pendingList = agentRoles({
    workspaceId: 'w',
    userId: 'me',
    action: 'list',
  });
  setTimeout(() => {
    unhealthy.delete('meta');
    catchingUp.delete('meta');
    finishCatchUp();
  }, 10);
  const afterCatchUp = await pendingList;
  assert.equal(
    afterCatchUp.roles.find((r) => r.id === 'reviewer').name,
    'Renamed Reviewer',
  );
  // Active error-free machine catch-up (unhealthy) and initial bootstrap (missing from
  // machineReplicas) both resolve before agentRoles list classifies target availability.
  let finishM2CatchUp;
  catchingUp.set(
    'm2',
    new Promise((resolve) => {
      finishM2CatchUp = resolve;
    }),
  );
  unhealthy.add('m2');
  const pendingMachineCatchUp = agentRoles({
    workspaceId: 'w',
    userId: 'me',
    action: 'list',
  });
  setTimeout(() => {
    unhealthy.delete('m2');
    catchingUp.delete('m2');
    finishM2CatchUp();
  }, 10);
  const afterMachineCatchUp = await pendingMachineCatchUp;
  assert.equal(
    afterMachineCatchUp.roles.find((r) => r.id === 'other-machine').targets[0]
      .state,
    'configured',
  );
  const m2Flock = state.machineReplicas.get('m2');
  state.machineReplicas.delete('m2');
  let finishM2Bootstrap;
  catchingUp.set(
    'm2',
    new Promise((resolve) => {
      finishM2Bootstrap = resolve;
    }),
  );
  const pendingMachineBootstrap = agentRoles({
    workspaceId: 'w',
    userId: 'me',
    action: 'list',
  });
  setTimeout(() => {
    state.machineReplicas.set('m2', m2Flock);
    catchingUp.delete('m2');
    finishM2Bootstrap();
  }, 10);
  const afterMachineBootstrap = await pendingMachineBootstrap;
  assert.equal(
    afterMachineBootstrap.roles.find((r) => r.id === 'other-machine').targets[0]
      .state,
    'configured',
  );
  // Meta unhealthy without an active catch-up must still reject agentRoles immediately.
  unhealthy.add('meta');
  await assert.rejects(
    agentRoles({ workspaceId: 'w', userId: 'me', action: 'list' }),
    /workspace_changed/,
  );
});
