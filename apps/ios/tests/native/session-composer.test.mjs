import assert from 'node:assert/strict';
import test from 'node:test';
import { LoroDoc, LoroMap } from 'loro-crdt/base64';
import { resolveSessionComposerState } from '../../../../packages/cloud-runtime/src/protocol/session-composer.ts';
import { openTestSession } from '../helpers.mjs';

test('composer projection and untouched send inherit causally-attached acpRuntimeConfig', async () => {
  const calls = [];
  const f = await openTestSession({
    onRpc(request) {
      calls.push(request);
      return { result: { accepted: true } };
    },
  });
  try {
    assert.equal(
      (
        await f.runtime.sendTurn({
          id: '11111111-1111-4111-8111-111111111111',
          sessionId: 's1',
          machineId: 'm1',
          userId: 'u1',
          cliType: 'builtin',
          agentType: 'claude',
          text: 'Plan first',
          modelId: 'sonnet',
          modeId: 'plan',
          reasoningEffort: 'medium',
          reasoningEffortConfigId: 'effort',
          configOptionValues: { plan_mode: true },
        })
      ).state,
      'accepted',
    );

    const beforeRuntime = f.runtime.projectSession(f.server, 'live');
    assert.equal(
      beforeRuntime.composerTurnKey,
      'turn:11111111-1111-4111-8111-111111111111',
    );
    assert.deepEqual(beforeRuntime.composer, {
      modelId: 'sonnet',
      modeId: 'plan',
      effort: 'medium',
      configOptionValues: { plan_mode: true },
      mcpServerIds: [],
    });

    // Simulate the ACP runtime exiting Plan mode during this turn.
    const runtimeMap = f.server.getMap('acpRuntimeConfig');
    runtimeMap.set('acpSessionId', 'acp-1');
    runtimeMap.set('basedOnUserTurnId', '11111111-1111-4111-8111-111111111111');
    runtimeMap.set('revision', 1);
    runtimeMap.set('modeId', 'auto');
    runtimeMap.set('modelId', 'opus[1m]');
    const opts = runtimeMap.setContainer('configOptionValues', new LoroMap());
    opts.set('effort', 'high');
    opts.set('plan_mode', false);
    f.server.commit();
    await f.pushUpdate();

    const afterRuntime = f.runtime.projectSession(f.server, 'live');
    assert.deepEqual(afterRuntime.composer, {
      modelId: 'opus[1m]',
      modeId: 'auto',
      effort: 'high',
      configOptionValues: { plan_mode: false },
      mcpServerIds: [],
    });

    const history = f.server.getList('history');
    history.get(0).set('status', 'handled');
    f.server.commit();
    await f.pushUpdate();

    assert.equal(
      (
        await f.runtime.sendTurn({
          id: '22222222-2222-4222-8222-222222222222',
          sessionId: 's1',
          machineId: 'm1',
          userId: 'u1',
          cliType: 'builtin',
          agentType: 'claude',
          text: 'Continue with current settings',
        })
      ).state,
      'accepted',
    );
    const secondInput = calls.at(-1).params.inputConfig;
    assert.equal(secondInput.modelId, 'opus[1m]');
    assert.equal(secondInput.modeId, 'auto');
    assert.deepEqual(secondInput.configOptionValues, {
      effort: 'high',
      plan_mode: false,
    });
  } finally {
    f.close();
  }
});

test('queued turns outrank older history and runtime snapshots while keeping a stable turnKey across promotion', () => {
  const doc = new LoroDoc();
  const resolved = resolveSessionComposerState({
    history: [
      {
        id: 'u1',
        role: 'user',
        inputConfig: {
          modelId: 'gpt-old',
          modeId: 'ask',
          agentRoleId: 'reviewer',
          agentRoleRevision: 2,
          configOptionValues: { reasoning_effort: 'low' },
        },
      },
      {
        id: 'u2',
        role: 'user',
        inputConfig: {
          modelId: 'gpt-mid',
          modeId: 'auto',
          configOptionValues: { thinking: 'high', model: 'generic-model' },
        },
      },
    ],
    messageQueue: [
      {
        $cid: 'q1',
        userTurnId: 'u3',
        acpSessionConfig: {
          modeId: 'agent-full-access',
          configOptionValues: { reasoning_effort: 'xhigh', fast: true },
        },
      },
    ],
    acpRuntimeConfig: {
      acpSessionId: 'acp-1',
      basedOnUserTurnId: 'u2',
      revision: 4,
      modeId: 'plan',
      modelId: 'stale-runtime',
    },
  });

  assert.equal(resolved.composerTurnKey, 'turn:u3');
  assert.deepEqual(resolved.composer, {
    modeId: 'agent-full-access',
    effort: 'xhigh',
    configOptionValues: { fast: true },
    agentRoleId: 'reviewer',
    mcpServerIds: [],
  });

  // Promoting u3 from mq into history keeps the exact same composerTurnKey.
  const promoted = resolveSessionComposerState({
    history: [
      {
        id: 'u1',
        role: 'user',
        inputConfig: { agentRoleId: 'reviewer', agentRoleRevision: 2 },
      },
      {
        id: 'u3',
        role: 'user',
        inputConfig: {
          modeId: 'agent-full-access',
          configOptionValues: { reasoning_effort: 'xhigh', fast: true },
        },
      },
    ],
    messageQueue: [
      {
        $cid: 'q1',
        userTurnId: 'u3',
        acpSessionConfig: { modeId: 'stale' },
      },
    ],
  });
  assert.equal(promoted.composerTurnKey, 'turn:u3');
  assert.equal(promoted.composer?.agentRoleId, 'reviewer');

  // Generic model selector in configOptionValues.model populates composer.modelId.
  const generic = resolveSessionComposerState({
    history: [
      {
        id: 'u4',
        role: 'user',
        inputConfig: {
          configOptionValues: { model: 'gemini-pro', thinking: 'high' },
        },
      },
    ],
  });
  assert.deepEqual(generic.composer, {
    modelId: 'gemini-pro',
    configOptionValues: { model: 'gemini-pro', thinking: 'high' },
    mcpServerIds: [],
  });
  void doc;
});
