import assert from 'node:assert/strict';
import test from 'node:test';
import { build } from 'esbuild';
import { LoroDoc, LoroList, LoroMap } from 'loro-crdt/base64';
import {
  DEFAULT_AGENT_ROLE_EMOJI,
  formatAgentAuthorModelDisplayName,
  readAgentMessageAuthor,
} from '../../../../packages/cloud-runtime/src/protocol/message-author.ts';

async function loadProjectModule() {
  const bundle = await build({
    entryPoints: ['packages/cloud-runtime/src/runtime/project.ts'],
    bundle: true,
    format: 'esm',
    platform: 'node',
    external: ['loro-crdt/base64'],
    write: false,
  });
  return import(
    `data:text/javascript;base64,${Buffer.from(bundle.outputFiles[0].text).toString('base64')}`
  );
}

test('readAgentMessageAuthor parses delegated Role and Agent Config snapshots and formats gateway model IDs', () => {
  const roleAuthor = readAgentMessageAuthor({
    v: 1,
    kind: 'agent',
    sessionId: 'source-session',
    turnId: 'source-turn',
    agentConfigId: 'cfg-claude',
    cliType: 'builtin',
    agentType: 'claude',
    brandId: 'deepseek',
    name: 'Claude Code',
    role: { id: 'planner', revision: 2, name: 'G3 阶段二 planner', emoji: '' },
    model: {
      id: '550e8400-e29b-41d4-a716-446655440000/codex%2Fgpt-6.2-sol',
      source: 'configured',
    },
    reasoningEffort: 'high',
    fastMode: true,
    planMode: false,
  });

  assert.deepEqual(roleAuthor, {
    kind: 'agent',
    sessionId: 'source-session',
    turnId: 'source-turn',
    agentConfigId: 'cfg-claude',
    cliType: 'builtin',
    agentType: 'claude',
    brandId: 'deepseek',
    name: 'Claude Code',
    role: {
      id: 'planner',
      revision: 2,
      name: 'G3 阶段二 planner',
      emoji: DEFAULT_AGENT_ROLE_EMOJI,
    },
    model: {
      id: '550e8400-e29b-41d4-a716-446655440000/codex%2Fgpt-6.2-sol',
      displayName: 'codex/gpt-6.2-sol',
      source: 'configured',
    },
    reasoningEffort: 'high',
    fastMode: true,
    planMode: false,
  });

  assert.equal(
    formatAgentAuthorModelDisplayName({
      id: '550e8400-e29b-41d4-a716-446655440000/codex%2Fgpt-6.2-sol',
      name: 'GPT-6.2 Sol (Recommended)',
    }),
    'GPT-6.2 Sol',
  );
  assert.equal(
    formatAgentAuthorModelDisplayName({
      id: 'my-custom-model-100%',
    }),
    'my-custom-model-100%',
  );

  // Human, system, future-version and malformed authors do not project as agent authors.
  assert.equal(
    readAgentMessageAuthor({ v: 1, kind: 'human', userId: 'user-1' }),
    undefined,
  );
  assert.equal(readAgentMessageAuthor({ v: 1, kind: 'system' }), undefined);
  assert.equal(
    readAgentMessageAuthor({
      v: 2,
      kind: 'agent',
      sessionId: 's',
      turnId: 't',
      name: 'Future Agent',
    }),
    undefined,
  );
});

test('projectSession preserves agent author metadata alongside human authorization userId in Loro and Roost history', async () => {
  const { projectSession } = await loadProjectModule();
  const doc = new LoroDoc();
  const history = doc.getList('history');

  const delegated = history.insertContainer(0, new LoroMap());
  delegated.set('id', 'turn-delegated');
  delegated.set('role', 'user');
  delegated.set('status', 'seen');
  delegated.set('finished', true);
  delegated.set('userId', 'user-tomahawkd');
  delegated.set('author', {
    v: 1,
    kind: 'agent',
    sessionId: 'planner-session',
    turnId: 'planner-turn-1',
    cliType: 'builtin',
    agentType: 'codex',
    name: 'Codex',
    role: { id: 'role-planner', revision: 1, name: 'Planner', emoji: '🧭' },
    model: { id: 'gpt-5.4', name: 'GPT-5.4', source: 'runtime' },
    reasoningEffort: 'medium',
  });
  const items = delegated.setContainer('items', new LoroList());
  const textItem = items.insertContainer(0, new LoroMap());
  textItem.set('type', 'text');
  textItem.set('text', 'Stage 2 report');

  const human = history.insertContainer(1, new LoroMap());
  human.set('id', 'turn-human');
  human.set('role', 'user');
  human.set('status', 'seen');
  human.set('finished', true);
  human.set('userId', 'user-tomahawkd');
  human.set('author', { v: 1, kind: 'human', userId: 'user-tomahawkd' });
  const humanItems = human.setContainer('items', new LoroList());
  const humanText = humanItems.insertContainer(0, new LoroMap());
  humanText.set('type', 'text');
  humanText.set('text', 'Looks good');
  doc.commit();

  const loroProjected = projectSession(doc, 'live');
  assert.equal(loroProjected.entries.length, 2);
  assert.equal(loroProjected.entries[0]?.userId, 'user-tomahawkd');
  assert.equal(loroProjected.entries[0]?.author?.kind, 'agent');
  assert.equal(loroProjected.entries[0]?.author?.sessionId, 'planner-session');
  assert.equal(loroProjected.entries[0]?.author?.role?.name, 'Planner');
  assert.equal(loroProjected.entries[0]?.author?.role?.emoji, '🧭');
  assert.equal(loroProjected.entries[0]?.author?.model?.displayName, 'GPT-5.4');
  assert.equal(loroProjected.entries[1]?.userId, 'user-tomahawkd');
  assert.equal(loroProjected.entries[1]?.author, undefined);

  const roostProjected = projectSession(
    doc,
    'live',
    undefined,
    undefined,
    undefined,
    [
      {
        id: 'roost-delegated',
        role: 'user',
        status: 'seen',
        finished: true,
        userId: 'user-tomahawkd',
        author: {
          v: 1,
          kind: 'agent',
          sessionId: 'reviewer-session',
          turnId: 'reviewer-turn-2',
          name: 'Claude Code',
          cliType: 'builtin',
          agentType: 'claude',
        },
        items: [{ type: 'text', text: 'Reviewed changes' }],
      },
    ],
  );
  assert.equal(roostProjected.entries.length, 1);
  assert.equal(roostProjected.entries[0]?.userId, 'user-tomahawkd');
  assert.equal(roostProjected.entries[0]?.author?.name, 'Claude Code');
  assert.equal(
    roostProjected.entries[0]?.author?.sessionId,
    'reviewer-session',
  );
});
