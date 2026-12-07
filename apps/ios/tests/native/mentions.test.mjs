import assert from 'node:assert/strict';
import test from 'node:test';
import { build } from 'esbuild';
import { Flock } from '@loro-dev/flock-wasm/base64';
import { openTestSession } from '../helpers.mjs';

const bundle = await build({
  stdin: {
    contents:
      "export * from './mentions'; export * from './mention-expansion'; export * from './agent-roles'; export * from './handlers/mentions'; export * from './catalog-sync';",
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
});
const mentions = await import(
  `data:text/javascript;base64,${Buffer.from(bundle.outputFiles[0].text).toString('base64')}`
);
const skill = {
  path: '/home/My Skills/auth)/SKILL.md',
  name: 'auth',
  kind: 'skill',
  subtitle: '',
  insertText: '$auth',
};
const session = {
  path: 's2',
  name: 'Other conversation',
  kind: 'session',
  subtitle: '',
  insertText: '@session:s2',
};
const role = {
  path: 'reviewer@mac',
  name: 'Reviewer',
  kind: 'role',
  subtitle: '',
  insertText: '@role:reviewer@mac',
  roleName: 'Reviewer',
};
const items = [skill, session, role];
const load = async (category) => ({
  items: items.filter((item) => item.kind === category),
  truncated: false,
  incomplete: false,
});
const text =
  '@src/file.ts $auth @session:s2 @role:reviewer@mac #11 #12 /compact';
// OSS mention-skill/session/agent-role-source prompt formats, not copied tables.
const expected =
  '@src/file.ts use /auth [Skill Path](/home/My Skills/auth\\)/SKILL.md) [@Other conversation](lody://session/s2?workspace=w1) [Agent Role: Reviewer (agentRoleId: reviewer, agentRoleMachineId: mac)] #11 #12 /compact';

test('session mention labels escape markdown and preserve workspace addressing', () => {
  assert.equal(
    mentions.mentionPrompt(
      { ...session, name: '  [Title] \\ path  ' },
      'lw_hub',
    ),
    '[@\\[Title\\] \\\\ path](lody://session/s2?workspace=lw_hub)',
  );
  assert.equal(
    mentions.mentionPrompt({ ...session, name: ' ' }, 'w1'),
    '[@s2](lody://session/s2?workspace=w1)',
  );
});

test('send expansion matches OSS prompts; paths, GitHub references and commands remain verbatim', async () => {
  assert.equal(await mentions.expandMentions(text, load, 'w1'), expected);
  assert.equal(
    mentions.expandMentionText(expected, items),
    expected,
    'Re-sending an expanded prompt must be idempotent',
  );
  assert.equal(
    mentions.expandMentionText('@"src/My $auth File.ts"', items),
    '@"src/My $auth File.ts"',
    'A quoted file path must not turn into a skill instruction',
  );
  assert.equal(
    mentions.expandMentionText(
      '$unknown @session:deleted @role:deleted',
      items,
    ),
    '$unknown @session:deleted @role:deleted',
  );
  assert.equal(
    mentions.expandMentionText('$auth [Skill Path](already)', items),
    '$auth [Skill Path](already)',
  );
  assert.equal(
    await mentions.expandMentions(
      '/compact #12 @src/file.ts costs $100 and $5.99 arg $1 `$auth` ```sh\necho $HOME @session:s2\n```',
      () => {
        throw new Error(
          'Verbatim references, currency amounts and code must not load a catalog',
        );
      },
    ),
    '/compact #12 @src/file.ts costs $100 and $5.99 arg $1 `$auth` ```sh\necho $HOME @session:s2\n```',
  );
  assert.throws(
    () =>
      mentions.expandMentionText('$auth', [
        skill,
        { ...skill, path: '/another/SKILL.md' },
      ]),
    /ambiguous_mention/,
  );
});

test('partial discovery cannot expand a global skill while its project override is unavailable', async () => {
  for (const flag of ['incomplete', 'truncated']) {
    await assert.rejects(
      mentions.expandMentions('$auth', async () => ({
        ...(await load('skill')),
        [flag]: true,
      })),
      /mention_expansion_failed/,
    );
  }
});

test('workspace sessions exclude self, prefer unarchived entries, and retain stable ids through renames', () => {
  const fixture = (id, archived, createdAt) => ({
    id,
    title: id,
    archived,
    createdAt,
    projectId: 'p',
    machineId: 'm',
  });
  const result = mentions.sessionMentions(
    [
      fixture('self', false, '2026-09-11'),
      fixture('old', true, '2026-09-12'),
      fixture('active', false, '2026-09-10'),
    ],
    [{ id: 'p', name: 'Project' }],
    'self',
  );
  assert.deepEqual(
    result.items.map((item) => item.path),
    ['active', 'old'],
  );
  assert.equal(result.items[0].subtitle, 'Project');
  assert.equal(
    mentions.expandMentionText('@session:active', [
      { ...result.items[0], name: 'Renamed' },
    ]),
    '[@Renamed](lody://session/active)',
  );
  assert.equal(mentions.sessionMentions([], []).items.length, 0);
  assert.equal(
    mentions.sessionMentions([fixture('first', false, '')], []).items.length,
    1,
    'CreateSession has no current id to exclude',
  );
});

test('skill references keep project precedence and expand the correct scope path', () => {
  const result = mentions.skillMentions([
    {
      groups: [
        {
          scope: 'global',
          dir: '~/.agents/skills',
          skills: [
            {
              name: 'auth',
              absolutePath: '/home/.agents/skills/auth/SKILL.md',
              relativePath: '.agents/skills/auth/SKILL.md',
            },
          ],
        },
        {
          scope: 'project',
          dir: '.agents/skills',
          skills: [
            {
              name: 'Authentication review',
              absolutePath: '/repo/.agents/skills/auth/SKILL.md',
              relativePath: '.agents/skills/auth/SKILL.md',
            },
          ],
        },
      ],
    },
  ]);
  assert.equal(result.items.length, 1);
  assert.equal(result.items[0].insertText, '$auth');
  assert.equal(
    mentions.expandMentionText('$auth', result.items),
    'use /auth [Skill Path](.agents/skills/auth/SKILL.md)',
  );
});

test('Role references filter private rows and invalid machine bindings before expansion', () => {
  const agents = new Map(
    ['m', 'unnamed-machine'].map((machineId) => [
      machineId,
      {
        get: (key) =>
          key[1] === 'a' ? { id: 'a', machineId, name: 'Agent' } : undefined,
      },
    ]),
  );
  const row = (id, patch = {}) => ({
    key: ['agentRole', id],
    value: {
      v: 1,
      id,
      name: id,
      ownerUserId: 'me',
      visibility: 'private',
      machineId: 'm',
      agentConfigId: 'a',
      revision: 1,
      createdAt: 1,
      updatedAt: 1,
      ...patch,
    },
  });
  const rows = [
    row('own'),
    row('shared', { ownerUserId: 'them', visibility: 'workspace' }),
    row('private', { ownerUserId: 'them' }),
    row('deleted-agent', { agentConfigId: 'missing' }),
    row('other-machine', { machineId: 'other' }),
    row('far', { machineId: 'unnamed-machine' }),
  ];
  const result = mentions.roleMentions(rows, 'me', agents, {
    state: 'live',
    onlineMachineIds: ['m'],
  });
  assert.deepEqual(
    result.items.map((item) => [item.path, item.name]),
    [
      ['far', 'far'],
      ['own', 'own'],
      ['shared', 'shared'],
    ],
  );
  assert.equal(
    mentions.roleMentions(rows, 'me', agents, {
      state: 'live',
      onlineMachineIds: ['other'],
    }).items.length,
    3,
  );
  assert.equal(
    mentions.expandMentionText('@role:own', result.items),
    '[Agent Role: own (agentRoleId: own)]',
  );
});

test('v2 Role targets list every machine and put the composer machine first', () => {
  const machines = new Map(
    ['mac', 'nuc'].map((machineId) => [
      machineId,
      { get: (key) => ({ id: key[1], machineId, name: 'Coder' }) },
    ]),
  );
  const rows = [
    {
      key: ['agentRole', 'review'],
      value: {
        v: 2,
        id: 'review',
        name: 'Review',
        ownerUserId: 'me',
        visibility: 'private',
        revision: 1,
        createdAt: 1,
        updatedAt: 1,
        targets: [
          { machineId: 'mac', agentConfigId: 'a' },
          { machineId: 'nuc', agentConfigId: 'b' },
        ],
      },
    },
  ];
  const names = new Map([
    ['mac', 'MacBook'],
    ['nuc', 'Home NUC'],
  ]);
  const list = (preferred) =>
    mentions.roleMentions(
      rows,
      'me',
      machines,
      { state: 'live', onlineMachineIds: ['mac', 'nuc'] },
      names,
      preferred,
    ).items;
  assert.deepEqual(
    list('mac').map((item) => [item.path, item.name]),
    [
      ['review@mac', 'Review · MacBook'],
      ['review@nuc', 'Review · Home NUC'],
    ],
  );
  assert.deepEqual(
    list('nuc').map((item) => item.path),
    ['review@nuc', 'review@mac'],
  );
  assert.equal(
    mentions.expandMentionText('@role:review@mac', list('nuc')),
    '[Agent Role: Review (agentRoleId: review, agentRoleMachineId: mac)]',
  );
});

test('only advertised well-formed commands are selectable', () => {
  assert.deepEqual(mentions.commandMentions(undefined).items, []);
  assert.deepEqual(
    mentions
      .commandMentions([
        { name: 'compact' },
        { name: 'bad\ncommand' },
        { name: '/goal' },
        { name: 'compact' },
      ])
      .items.map((item) => item.insertText),
    ['/compact'],
  );
});

test('a session lists its agent’s reported commands before the config’s probe preview', () => {
  const agent = { cliType: 'custom', agentType: 'custom-a1' };
  const preview = {
    ...agent,
    availableCommands: [{ name: 'probe', description: 'Probe' }],
  };
  const names = (actual, capability) =>
    mentions
      .agentCommandMentions(actual, capability, agent)
      .items.map((item) => item.insertText);
  // The probe of a custom command can finish before it advertises commands.
  assert.deepEqual(
    names([{ name: 'review' }, { name: 'init' }], {
      ...agent,
      availableCommands: [],
    }),
    ['/review', '/init'],
  );
  assert.deepEqual(
    names([], preview),
    [],
    'a reported empty list clears the menu',
  );
  assert.deepEqual(names(undefined, preview), ['/probe']);
  assert.deepEqual(
    names(undefined, { ...preview, agentType: 'custom-other' }),
    [],
    'another agent’s preview is never shown',
  );
  assert.deepEqual(names(undefined, undefined), []);
});

test('first turn, queue and Steer persist the same expansion before delivery; failure writes nothing', async () => {
  const requests = [];
  const fixture = await openTestSession({
    onRpc: (request) => {
      requests.push(request);
      return { result: { accepted: true, applied: true } };
    },
  });
  const args = {
    sessionId: 's1',
    machineId: 'm1',
    userId: 'u1',
    cliType: 'builtin',
    agentType: 'codex',
    text,
  };
  let expansions = 0;
  const expand = (value) => {
    expansions++;
    return mentions.expandMentions(value, load, 'w1');
  };
  try {
    const failed = await fixture.runtime.sendTurn(args, async () => {
      throw new Error('skills_unavailable');
    });
    assert.equal(failed.state, 'not_sent');
    assert.equal(
      fixture.appends.length,
      0,
      'No history, queue or RPC may be written before expansion succeeds',
    );
    assert.equal(
      (await fixture.runtime.sendTurn(args, expand)).state,
      'accepted',
    );
    assert.equal(
      fixture.server.toJSON().history[0].inputConfig.prompt,
      expected,
    );
    assert.equal(fixture.server.toJSON().history[0].items[0].text, expected);
    assert.equal(requests[0].params.inputConfig.prompt, expected);
    assert.equal(
      requests[0].params.inputConfig.agentRoleId,
      undefined,
      "Mentioning a Role never changes this turn's Role",
    );
    fixture.server
      .getList('history')
      .push({ id: 'reply', role: 'assistant', finished: false, items: [] });
    fixture.server.commit();
    await fixture.pushUpdate();
    const queued = await fixture.runtime.sendTurn(
      { ...args, queue: true },
      expand,
    );
    assert.equal(queued.state, 'queued');
    assert.equal(fixture.server.toJSON().mq[0].task, expected);
    assert.equal(
      fixture.server.toJSON().mq[0].acpSessionConfig.prompt,
      expected,
    );
    await fixture.runtime.controlTurn({
      action: 'steer',
      sessionId: 's1',
      machineId: 'm1',
      turnId: 'reply',
      messageId: queued.id,
    });
    assert.equal(requests.at(-1).method, 'session/steer');
    assert.equal(requests.at(-1).params.inputConfig.prompt, expected);
    assert.equal(
      expansions,
      2,
      'Steer must not reinterpret an already expanded queued prompt',
    );
    assert.equal(args.text, text, 'Failure/retry state retains the raw draft');
  } finally {
    fixture.close();
  }
});

test('a LAN Role retains same-machine v2 target identities in mentions', () => {
  const machines = new Map([
    ['mac', { get: (key) => ({ id: key[1], machineId: 'mac', name: key[1] }) }],
  ]);
  const rows = [
    {
      key: ['agentRole', 'review'],
      value: {
        v: 2,
        id: 'review',
        name: 'Review',
        ownerUserId: 'me',
        visibility: 'private',
        revision: 1,
        createdAt: 1,
        updatedAt: 1,
        targets: [
          {
            id: 'opus',
            machineId: 'mac',
            agentConfigId: 'claude',
            alias: 'Opus',
          },
          { id: 'sol', machineId: 'mac', agentConfigId: 'codex', alias: 'Sol' },
        ],
      },
    },
  ];
  const { items } = mentions.roleMentions(rows, 'me', machines, {
    state: 'live',
    onlineMachineIds: ['mac'],
  });
  assert.deepEqual(
    items.map((item) => item.path),
    ['review@mac@opus', 'review@mac@sol'],
  );
  for (const target of rows[0].value.targets) delete target.alias;
  const unaliased = mentions.roleMentions(rows, 'me', machines, {
    state: 'live',
    onlineMachineIds: ['mac'],
  });
  assert.deepEqual(
    unaliased.items.map((item) => item.name),
    ['Review · claude · 未命名电脑', 'Review · codex · 未命名电脑'],
  );
  assert.equal(
    mentions.expandMentionText('@role:review@mac@sol', items),
    '[Agent Role: Review (agentRoleId: review, agentRoleMachineId: mac, agentRoleInstanceId: sol)]',
  );
  assert.equal(
    mentions.mentionPrompt({
      kind: 'role',
      name: 'Review · Sol',
      roleName: 'Review',
      path: 'review@@sol',
      insertText: '@role:review@@sol',
    }),
    '[Agent Role: Review (agentRoleId: review, agentRoleInstanceId: sol)]',
  );
});

test('single-target and cross-machine Role targets carry stable agentRoleInstanceId and keep legacy draft compatibility', async () => {
  const machines = new Map(
    ['mac', 'nuc'].map((machineId) => [
      machineId,
      { get: (key) => ({ id: key[1], machineId, name: key[1] }) },
    ]),
  );
  const rows = [
    {
      key: ['agentRole', 'solo'],
      value: {
        v: 2,
        id: 'solo',
        name: 'Solo',
        ownerUserId: 'me',
        visibility: 'private',
        revision: 1,
        createdAt: 1,
        updatedAt: 1,
        targets: [{ id: 'solo-target', machineId: 'mac', agentConfigId: 'a' }],
      },
    },
    {
      key: ['agentRole', 'cross'],
      value: {
        v: 2,
        id: 'cross',
        name: 'Cross',
        ownerUserId: 'me',
        visibility: 'private',
        revision: 1,
        createdAt: 1,
        updatedAt: 1,
        targets: [
          { id: 'mac-t', machineId: 'mac', agentConfigId: 'a' },
          { id: 'nuc-t', machineId: 'nuc', agentConfigId: 'b' },
        ],
      },
    },
  ];
  const catalog = mentions.roleMentions(rows, 'me', machines, {
    state: 'live',
    onlineMachineIds: ['mac', 'nuc'],
  });
  assert.deepEqual(
    catalog.items.map((item) => item.path),
    ['cross@mac@mac-t', 'cross@nuc@nuc-t', 'solo@mac@solo-target'],
  );
  assert.equal(
    mentions.expandMentionText('@role:solo@mac@solo-target', catalog.items),
    '[Agent Role: Solo (agentRoleId: solo, agentRoleMachineId: mac, agentRoleInstanceId: solo-target)]',
  );
  assert.equal(
    mentions.expandMentionText('@role:cross@nuc@nuc-t', catalog.items),
    '[Agent Role: Cross (agentRoleId: cross, agentRoleMachineId: nuc, agentRoleInstanceId: nuc-t)]',
  );
  // Legacy draft tokens without `@<targetId>` resolve when unambiguous.
  assert.equal(
    await mentions.expandMentions(
      '@role:solo and @role:cross@nuc',
      async () => catalog,
    ),
    '[Agent Role: Solo (agentRoleId: solo, agentRoleMachineId: mac, agentRoleInstanceId: solo-target)] and [Agent Role: Cross (agentRoleId: cross, agentRoleMachineId: nuc, agentRoleInstanceId: nuc-t)]',
  );
  // Ambiguous legacy `@role:cross` (two targets across machines) is rejected.
  await assert.rejects(
    mentions.expandMentions('@role:cross', async () => catalog),
    /mention_expansion_failed/,
  );
  assert.throws(
    () => mentions.expandMentionText('@role:cross', catalog.items),
    /ambiguous_mention/,
  );
});

test('retry keeps the original references and writes the same input once the catalog recovers', async () => {
  const flock = new Flock('retry-meta');
  flock.set(['m', 'session-s1'], { machineId: 'm1', agentConfigId: 'a1' });
  const fixture = await openTestSession({
    settings: () => new Flock('retry-settings').exportFile(),
    onRpc: () => ({ result: { accepted: true } }),
  });
  try {
    let recovered = false;
    const handlers = new Map();
    fixture.runtime.registerSessions(
      {
        channel: { handle: (name, fn) => handlers.set(name, fn) },
        state: { workspace: 'w1', userId: 'u1', metaReplica: { flock } },
        getGrant: async () => ({
          token: 'fixture',
          gatewayBaseUrl: 'https://example.invalid',
        }),
      },
      async ({ category }) =>
        recovered
          ? load(category)
          : { items: [], incomplete: true, truncated: false },
    );
    const send = handlers.get('sendTurn');
    const args = {
      id: '00000000-0000-4000-8000-000000000012',
      sessionId: 's1',
      machineId: 'm1',
      userId: 'u1',
      cliType: 'builtin',
      agentType: 'codex',
      text,
    };
    for (const attempt of [args, { ...args, literalReferences: true }]) {
      const rejected = await send(attempt);
      assert.equal(rejected.state, 'not_sent');
      assert.equal(rejected.reason, 'mention_expansion_failed');
    }
    assert.equal(fixture.appends.length, 0);
    recovered = true;
    const result = await send(args);
    assert.equal(result.state, 'accepted', result.reason);
    const history = fixture.server.toJSON().history;
    assert.deepEqual(
      history.map((entry) => [entry.id, entry.inputConfig.prompt]),
      [[args.id, expected]],
    );
  } finally {
    fixture.close();
  }
});

test('new-session references wait out active stream catch-up, fall back to live meta Flock rows, and still fail fast on unhealthy streams', async () => {
  const meta = new Flock('new-session-meta');
  meta.set(['e', 'session-existing'], true);
  meta.set(['m', 'session-existing'], {
    id: 'existing',
    title: 'Other conversation',
    machineId: 'm1',
    createdAt: '2026-11-26T00:00:00.000Z',
  });
  meta.set(['e', 'session-new'], true);
  meta.set(['m', 'session-new'], {
    id: 'new',
    title: 'New chat',
    machineId: 'm1',
    agentConfigId: 'a1',
    createdAt: '2026-11-26T00:01:00.000Z',
  });
  const machine = new Flock('new-session-machine');
  machine.set(['agentConfig', 'a1'], {
    id: 'a1',
    machineId: 'm1',
    name: 'Agent',
  });
  const state = {
    workspace: 'w1',
    userId: 'u1',
    metaReplica: { flock: meta },
    machineReplicas: new Map([['m1', machine]]),
    // Intentionally omit 'new' from catalogs.get('meta') to simulate first-turn send before catalog flush.
    catalogs: new Map(),
    unhealthy: new Set(),
    catchingUp: new Map(),
    presence: { state: 'live', onlineMachineIds: ['m1'] },
  };
  const getMentions = mentions.registerMentions({
    state,
    channel: { handle() {} },
    getGrant: async () => ({
      token: 'fixture',
      gatewayBaseUrl: 'https://example.invalid',
    }),
  });

  // 1. Freshly created session resolves @session from live meta Flock even before catalogs.set('meta', ...).
  const initialExpanded = await mentions.expandMentions(
    'Follow @session:existing for $100',
    (category) =>
      getMentions({
        workspaceId: 'w1',
        sessionId: 'new',
        userId: 'u1',
        category,
      }),
  );
  assert.equal(
    initialExpanded,
    'Follow [@Other conversation](lody://session/existing) for $100',
  );

  // 2. Active error-free meta catch-up (e.g. multi-page burst right after createSession) waits and succeeds.
  let finishMetaCatchUp;
  state.unhealthy.add('meta');
  state.catchingUp.set(
    'meta',
    new Promise((resolve) => {
      finishMetaCatchUp = () => {
        state.unhealthy.delete('meta');
        state.catchingUp.delete('meta');
        resolve();
      };
    }),
  );
  setTimeout(finishMetaCatchUp, 10);
  const afterCatchUp = await mentions.expandMentions(
    'Continue @session:existing',
    (category) =>
      getMentions({
        workspaceId: 'w1',
        sessionId: 'new',
        userId: 'u1',
        category,
      }),
  );
  assert.equal(
    afterCatchUp,
    'Continue [@Other conversation](lody://session/existing)',
  );

  // 3. Genuine stream failure (unhealthy without active catchingUp) rejects immediately.
  state.unhealthy.add('meta');
  const started = performance.now();
  await assert.rejects(
    mentions.expandMentions('Continue @session:existing', (category) =>
      getMentions({
        workspaceId: 'w1',
        sessionId: 'new',
        userId: 'u1',
        category,
      }),
    ),
    /mention_expansion_failed/,
  );
  assert.ok(
    performance.now() - started < 500,
    'Offline/failed metadata must reject without waiting on the catch-up deadline',
  );
  state.unhealthy.delete('meta');

  // 4. Resetting catalogImportCheckpoint after idle I/O keeps sub-12ms live updates synchronous.
  let yields = 0;
  const controller = new AbortController();
  const checkpoint = mentions.catalogImportCheckpoint(
    controller.signal,
    () => yields++,
  );
  await new Promise((resolve) => setTimeout(resolve, 20));
  checkpoint.reset();
  await checkpoint();
  assert.equal(
    yields,
    0,
    'Fresh slice after network idle must not yield or mark unhealthy on a fast live frame',
  );

  // 5. Targeted lookup for an unprojected or missing session avoids full meta Flock scans.
  const origScan = meta.scan.bind(meta);
  meta.scan = (opts) => {
    assert.ok(
      opts && opts.prefix,
      'Single-session mention lookup must not run an unfiltered full meta scan',
    );
    return origScan(opts);
  };
  try {
    const issues = await getMentions({
      workspaceId: 'w1',
      sessionId: 'new',
      userId: 'u1',
      category: 'issue',
    });
    assert.deepEqual(issues, {
      items: [],
      truncated: false,
      incomplete: false,
    });
    await assert.rejects(
      getMentions({
        workspaceId: 'w1',
        sessionId: 'does-not-exist',
        userId: 'u1',
        category: 'issue',
      }),
      /session_unavailable/,
    );
  } finally {
    meta.scan = origScan;
  }
});
