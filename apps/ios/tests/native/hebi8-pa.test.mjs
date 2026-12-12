import test from 'node:test';
import assert from 'node:assert/strict';
import { build } from 'esbuild';
import { LoroDoc, LoroMap, LoroList } from 'loro-crdt/base64';
import { openTestSession } from '../helpers.mjs';

const bundle = await build({
  stdin: {
    contents: `
      export {
        normalizeWorkspaceHebi8PaSetting,
        classifyLanHubHosting,
        isEligiblePaHostMachine,
        parseStreamingPaSayInput,
        parseStreamingPaSayParts,
        splitOversizedPaSayParts,
        extractPaSayFromToolItem,
        reconcilePaSayToolItems,
        extractPaDelegationCardsFromToolItem,
        paSayPartTargetId,
        provisionalPaSaySpokeId,
        classifyPaUserTurn,
        classifyPaUserWakeup,
      } from './packages/cloud-runtime/src/protocol/hebi8-pa.ts';
      export { projectRows } from './packages/cloud-runtime/src/protocol/catalog.ts';
      export {
        projectSession,
        projectSessionFull,
      } from './packages/cloud-runtime/src/runtime/project.ts';
      export {
        resolvePaRpcTargetMachineId,
        registerPa,
      } from './packages/cloud-runtime/src/runtime/handlers/pa.ts';
    `,
    resolveDir: process.cwd(),
  },
  bundle: true,
  format: 'esm',
  platform: 'browser',
  write: false,
});

const {
  normalizeWorkspaceHebi8PaSetting,
  classifyLanHubHosting,
  isEligiblePaHostMachine,
  parseStreamingPaSayInput,
  parseStreamingPaSayParts,
  splitOversizedPaSayParts,
  extractPaSayFromToolItem,
  reconcilePaSayToolItems,
  paSayPartTargetId,
  provisionalPaSaySpokeId,
  classifyPaUserTurn,
  classifyPaUserWakeup,
  projectRows,
  projectSession,
  projectSessionFull,
  resolvePaRpcTargetMachineId,
  registerPa,
} = await import(
  `data:text/javascript;base64,${Buffer.from(bundle.outputFiles[0].text).toString('base64')}`
);

test('normalizeWorkspaceHebi8PaSetting handles v1/v2/v3 and messageStyleExplicit default vs explicit', () => {
  assert.equal(normalizeWorkspaceHebi8PaSetting(null), null);
  assert.equal(normalizeWorkspaceHebi8PaSetting({}), null);

  // v1 legacy record without messageStyle defaults to telegram with messageStyleExplicit: false
  const v1 = normalizeWorkspaceHebi8PaSetting({
    paSessionId: 'pa-sess-1',
    hostMachineId: 'mac-1',
  });
  assert.ok(v1);
  assert.equal(v1.paSessionId, 'pa-sess-1');
  assert.equal(v1.hostMachineId, 'mac-1');
  assert.equal(v1.messageStyle, 'telegram');
  assert.equal(v1.messageStyleExplicit, false);
  assert.equal(v1.legacyBoardsMode, 'readonly');
  assert.equal(v1.holdMs, 1800);
  assert.equal(v1.displayName, 'Hebi8');
  assert.equal(v1.reactionWakeMode, 'silent');
  assert.ok(v1.quickReactions.length > 0);

  // Explicit 'lody' is preserved with messageStyleExplicit: true
  const explicitLody = normalizeWorkspaceHebi8PaSetting({
    v: 3,
    paSessionId: 'pa-sess-2',
    hostMachineId: 'mac-2',
    messageStyle: 'lody',
    legacyBoardsMode: 'hidden',
    holdMs: 3000,
    displayName: 'Alpha',
    avatar: 'https://example.invalid/a.png',
    reactionWakeMode: 'always',
    quickReactions: ['👍', '🔥'],
  });
  assert.ok(explicitLody);
  assert.equal(explicitLody.messageStyle, 'lody');
  assert.equal(explicitLody.messageStyleExplicit, true);
  assert.equal(explicitLody.legacyBoardsMode, 'hidden');
  assert.equal(explicitLody.holdMs, 3000);
  assert.equal(explicitLody.displayName, 'Alpha');
  assert.equal(explicitLody.avatar, 'https://example.invalid/a.png');
  assert.equal(explicitLody.reactionWakeMode, 'always');
  assert.deepEqual(explicitLody.quickReactions, ['👍', '🔥']);

  // Explicit 'telegram' sets messageStyleExplicit: true
  const explicitTg = normalizeWorkspaceHebi8PaSetting({
    v: 3,
    paSessionId: 'pa-sess-3',
    hostMachineId: 'mac-3',
    messageStyle: 'telegram',
  });
  assert.ok(explicitTg);
  assert.equal(explicitTg.messageStyle, 'telegram');
  assert.equal(explicitTg.messageStyleExplicit, true);
});

test('isEligiblePaHostMachine excludes --no-agent hub_only machines (both boolean and string forms)', () => {
  assert.equal(classifyLanHubHosting({ hosting: true }, 0, 0), 'hub_only');
  assert.equal(
    classifyLanHubHosting({ hosting: 'hub_only' }, 0, 0),
    'hub_only',
  );
  assert.equal(
    isEligiblePaHostMachine({
      lanHubHosting: 'hub_only',
      lanAgentCount: 0,
      syncedConfigCount: 0,
    }),
    false,
  );
  assert.equal(
    isEligiblePaHostMachine({
      lanHubHosting: true,
      lanAgentCount: 0,
      syncedConfigCount: 0,
    }),
    false,
  );

  // Hub that ALSO runs agents is eligible
  assert.equal(classifyLanHubHosting({ hosting: true }, 2, 0), 'hub_and_agent');
  assert.equal(
    isEligiblePaHostMachine({
      lanHubHosting: 'hub_and_agent',
      lanAgentCount: 2,
      syncedConfigCount: 0,
    }),
    true,
  );
  assert.equal(
    isEligiblePaHostMachine({
      lanHubHosting: 'hub_only',
      lanAgentCount: 0,
      syncedConfigCount: 1,
    }),
    true,
  );

  // Ordinary agent machine (not hosting hub) before agent catalog sync
  assert.equal(classifyLanHubHosting({ hosting: false }, 1, 0), undefined);
  assert.equal(
    isEligiblePaHostMachine({
      lanHubHosting: undefined,
      lanAgentCount: 0,
      syncedConfigCount: 0,
    }),
    true,
  );

  // Non-hub machine whose synced agent catalog confirms 0 agents is ineligible
  assert.equal(
    isEligiblePaHostMachine({
      lanHubHosting: undefined,
      lanAgentCount: 0,
      syncedConfigCount: 0,
      hasAgentCatalog: true,
    }),
    false,
  );
  assert.equal(
    isEligiblePaHostMachine({
      lanHubHosting: undefined,
      lanAgentCount: 0,
      syncedConfigCount: 1,
      hasAgentCatalog: true,
    }),
    true,
  );
  assert.equal(
    isEligiblePaHostMachine({
      lanHubHosting: undefined,
      lanAgentCount: 1,
      syncedConfigCount: 0,
      hasAgentCatalog: true,
    }),
    true,
  );
});

test('parseStreamingPaSayParts handles partial JSON, escapes, unicode truncation, and wrappers', () => {
  const partial1 = parseStreamingPaSayParts(
    '{"parts":["Hello world","Line 1\\nLine 2\\u4e2d',
  );
  assert.deepEqual(partial1, ['Hello world', 'Line 1\nLine 2中']);

  const partialUnicode = parseStreamingPaSayParts(
    '{"parts":["Working on \\"quotes\\" and \\u4e',
  );
  assert.deepEqual(partialUnicode, ['Working on "quotes" and ']);

  const escaped = parseStreamingPaSayParts(
    '{"parts":["Path C:\\\\tmp\\\\\\"a\\"","Second"]',
  );
  assert.deepEqual(escaped, ['Path C:\\tmp\\"a"', 'Second']);

  const textOnly = parseStreamingPaSayParts('{"text":"Quick update...');
  assert.deepEqual(textOnly, ['Quick update...']);

  assert.deepEqual(
    parseStreamingPaSayParts({ arguments: { parts: ['Part A', 'Part B'] } }),
    ['Part A', 'Part B'],
  );
  assert.deepEqual(
    parseStreamingPaSayParts({ input: '{"parts":["Wrapped stream' }),
    ['Wrapped stream'],
  );
});

test('extractPaSayFromToolItem transitions cleanly from provisional streaming to authoritative _meta.lody.paSay', () => {
  const streamingItem = {
    toolCallId: 'tc_1234567890ab',
    type: 'tool_call',
    toolName: 'mcp__lody__lody_pa_say',
    status: 'in_progress',
    rawInput: '{"parts":["First bubble","Second bubble in progress',
  };
  const streamingSay = extractPaSayFromToolItem(
    streamingItem,
    1_700_000_000_000,
  );
  assert.ok(streamingSay);
  assert.equal(
    streamingSay.spokeId,
    provisionalPaSaySpokeId('tc_1234567890ab'),
  );
  assert.equal(streamingSay.authoritative, false);
  assert.equal(streamingSay.streaming, true);
  assert.deepEqual(streamingSay.parts, [
    'First bubble',
    'Second bubble in progress',
  ]);
  assert.equal(streamingSay.timestampMs, 1_700_000_000_000);

  const settledItem = {
    ...streamingItem,
    status: 'completed',
    _meta: {
      lody: {
        paSayTimestamp: 1_700_000_001_500,
        paSay: {
          spokeId: 'say_auth_42',
          parts: ['First bubble', 'Second bubble done!'],
          replyTo: 'u1',
          react: '👀',
        },
      },
    },
  };
  const settledSay = extractPaSayFromToolItem(settledItem, 1_700_000_000_000);
  assert.ok(settledSay);
  assert.equal(settledSay.spokeId, 'say_auth_42');
  assert.equal(settledSay.authoritative, true);
  assert.equal(settledSay.streaming, false);
  assert.deepEqual(settledSay.parts, ['First bubble', 'Second bubble done!']);
  assert.equal(settledSay.timestampMs, 1_700_000_001_500);
  assert.equal(settledSay.replyTo, 'u1');
  assert.equal(settledSay.react, '👀');

  assert.equal(paSayPartTargetId('say_auth_42', 0), 'say_auth_42');
  assert.equal(paSayPartTargetId('say_auth_42', 1), 'say_auth_42:1');
});

test('classifyPaUserWakeup implements Option A (hidden reaction, system wakeup, human null)', () => {
  assert.deepEqual(
    classifyPaUserWakeup({
      id: 'pa-react-abc',
      role: 'user',
      items: [{ type: 'text', text: '👍' }],
    }),
    { kind: 'hidden_reaction' },
  );

  const sched = classifyPaUserWakeup({
    id: 'u-sched-1',
    role: 'user',
    inputConfig: { scheduleRun: { scheduleId: 's1', title: 'Morning digest' } },
    items: [{ type: 'text', text: 'Run daily check' }],
  });
  assert.equal(sched?.kind, 'wakeup');
  assert.ok(sched?.source);
  assert.ok(sched?.summary.includes('Morning digest'));

  const agentWake = classifyPaUserWakeup({
    id: 'u-agent-1',
    role: 'user',
    author: { kind: 'agent', name: 'Worker' },
    items: [{ type: 'text', text: 'Build finished on devNuc' }],
  });
  assert.equal(agentWake?.kind, 'wakeup');
  assert.equal(agentWake?.source, 'Worker');

  const receiptWake = classifyPaUserWakeup({
    id: 'u-receipt-1',
    role: 'user',
    items: [{ type: 'operation_completion_batch', memberCount: 2 }],
  });
  assert.equal(receiptWake?.kind, 'wakeup');
  assert.ok(receiptWake?.source);

  assert.equal(
    classifyPaUserWakeup({
      id: 'u-human-1',
      role: 'user',
      items: [{ type: 'text', text: 'Hello Hebi8!' }],
    }),
    null,
  );
});

test('projectSession (Loro incremental) and projectSessionFull (JSON full) produce 100% identical PA projections', () => {
  const doc = new LoroDoc();
  const history = doc.getList('history');

  const pushEntry = (raw) => {
    const map = history.pushContainer(new LoroMap());
    for (const [k, v] of Object.entries(raw)) {
      if (k === 'items') {
        const list = map.setContainer('items', new LoroList());
        for (const item of v) {
          const itemMap = list.pushContainer(new LoroMap());
          for (const [ik, iv] of Object.entries(item)) {
            itemMap.set(ik, iv);
          }
        }
      } else {
        map.set(k, v);
      }
    }
  };

  // Real server fold rollover notice uses id "pa-fold:<runId>" with role "system" (MUST be preserved)
  pushEntry({
    id: 'pa-fold:run-1',
    role: 'system',
    status: 'completed',
    finished: true,
    timestamp: '2026-12-11T10:00:00.000Z',
    items: [
      {
        itemId: 'fold-1',
        type: 'system_notice',
        name: 'pa_fold_rollover',
        meta: {
          kind: 'fold_rollover',
          trigger: 'auto',
          status: 'done',
          nodeId: 'seg-7',
          foldId: 'fold-2',
          foldedCount: 4,
          usedBefore: 120000,
          usedAfter: 16000,
        },
      },
    ],
  });

  // Internal pa-fold:* user/assistant entries (MUST be hidden by both paths)
  pushEntry({
    id: 'pa-fold:internal-u1',
    role: 'user',
    status: 'completed',
    finished: true,
    timestamp: '2026-12-11T10:00:01.000Z',
    items: [{ itemId: 't-f1', type: 'text', text: 'Summarize context' }],
  });
  pushEntry({
    id: 'pa-fold:internal-a1',
    role: 'assistant',
    status: 'completed',
    finished: true,
    timestamp: '2026-12-11T10:00:01.500Z',
    items: [
      { itemId: 't-fa0', type: 'text', text: 'Direct assistant fold turn' },
    ],
  });
  pushEntry({
    id: 'a-fold-1',
    role: 'assistant',
    userTurnId: 'pa-fold:internal-u1',
    status: 'completed',
    finished: true,
    timestamp: '2026-12-11T10:00:02.000Z',
    items: [{ itemId: 't-fa1', type: 'text', text: 'Summary body' }],
  });

  // Internal reaction wakeup (pa-react-*)
  pushEntry({
    id: 'pa-react-999',
    role: 'user',
    status: 'completed',
    finished: true,
    timestamp: '2026-12-11T10:00:05.000Z',
    items: [{ itemId: 't-r1', type: 'text', text: 'User reacted 👍' }],
  });

  // Automated schedule wakeup (Option A)
  pushEntry({
    id: 'u-wake-1',
    role: 'user',
    status: 'completed',
    finished: true,
    timestamp: '2026-12-11T10:00:10.000Z',
    inputConfig: { scheduleRun: { title: 'Daily CI check' } },
    items: [{ itemId: 't-w1', type: 'text', text: 'Verify overnight CI' }],
  });

  // Human turn with paDelivery, paReplyTo, paReactions
  pushEntry({
    id: 'u-1',
    role: 'user',
    status: 'pending',
    finished: false,
    timestamp: '2026-12-11T10:01:00.000Z',
    paDelivery: 'holding',
    paReplyTo: { targetId: 'say_prev', from: 'pa', quote: 'Earlier note' },
    paReactions: { 'u-1': ['👍'] },
    items: [{ itemId: 't-u1', type: 'text', text: 'Check hetz and build' }],
  });

  // Assistant turn with settled paSay, streaming paSay, and delegation card
  pushEntry({
    id: 'a-1',
    role: 'assistant',
    userTurnId: 'u-1',
    status: 'streaming',
    finished: false,
    timestamp: '2026-12-11T10:01:05.000Z',
    paReactions: { say_settled: ['🎉'] },
    items: [
      {
        toolCallId: 'say-settled-call',
        type: 'tool_call',
        toolName: 'lody_pa_say',
        status: 'completed',
        _meta: {
          lody: {
            paSayTimestamp: '2026-12-11T10:01:06.000Z',
            paSay: {
              spokeId: 'say_settled',
              parts: ['Checking now.', 'Almost ready.'],
              react: '👀',
              replyTo: 'u-1',
            },
          },
        },
      },
      {
        toolCallId: 'say-stream-call',
        type: 'tool_call',
        toolName: 'mcp__lody__lody_pa_say',
        status: 'in_progress',
        rawInput: '{"parts":["Streaming partial reply',
      },
      {
        toolCallId: 'deleg-call',
        type: 'tool_call',
        toolName: 'lody_session_create',
        status: 'completed',
        rawOutput: JSON.stringify({
          sessionId: 'child-sess-1',
          title: 'Run tests on devNuc',
          status: 'running',
        }),
      },
    ],
  });

  doc.commit();

  const fixedNow = 1796983270000;
  const origDateNow = Date.now;
  Date.now = () => fixedNow;
  try {
    const incremental = projectSession(doc, 'live');
    const full = projectSessionFull(doc, 'live');

    assert.deepEqual(
      incremental.entries.map((e) => e.id),
      full.entries.map((e) => e.id),
    );
    assert.ok(
      !incremental.entries.some(
        (e) =>
          e.id === 'pa-fold:internal-u1' ||
          e.id === 'pa-fold:internal-a1' ||
          e.id === 'a-fold-1',
      ),
    );
    assert.deepEqual(incremental.entries, full.entries);

    const foldEntry = incremental.entries.find((e) => e.id === 'pa-fold:run-1');
    assert.equal(foldEntry?.role, 'system');
    assert.equal(foldEntry?.items[0]?.name, 'pa_fold_rollover');
    assert.equal(foldEntry?.items[0]?.meta?.nodeId, 'seg-7');
    assert.equal(foldEntry?.items[0]?.meta?.usedBefore, 120000);
    assert.equal(foldEntry?.items[0]?.meta?.usedAfter, 16000);

    const reactEntry = incremental.entries.find((e) => e.id === 'pa-react-999');
    assert.deepEqual(reactEntry?.paWakeup, { kind: 'hidden_reaction' });

    const wakeEntry = incremental.entries.find((e) => e.id === 'u-wake-1');
    assert.equal(wakeEntry?.paWakeup?.kind, 'wakeup');
    assert.ok(wakeEntry?.paWakeup?.summary.includes('Daily CI check'));

    const userEntry = incremental.entries.find((e) => e.id === 'u-1');
    assert.equal(userEntry?.paDelivery, 'holding');
    assert.deepEqual(userEntry?.paReplyTo, {
      targetId: 'say_prev',
      from: 'pa',
      quote: 'Earlier note',
    });
    assert.deepEqual(userEntry?.paReactions, { 'u-1': ['👍'] });

    const asstEntry = incremental.entries.find((e) => e.id === 'a-1');
    assert.deepEqual(asstEntry?.paReactions, { say_settled: ['🎉'] });
    const settledItem = asstEntry?.items.find(
      (i) => i.itemId === 'say-settled-call',
    );
    assert.equal(settledItem?.isPaSay, true);
    assert.equal(settledItem?.paSay?.spokeId, 'say_settled');
    assert.deepEqual(settledItem?.paSay?.parts, [
      'Checking now.',
      'Almost ready.',
    ]);
    assert.equal(settledItem?.paSay?.authoritative, true);
    assert.equal(settledItem?.paSay?.timestampMs, 1796983266000);
    assert.equal(settledItem?.paSay?.replyTo, 'u-1');
    assert.equal(settledItem?.paSay?.react, '👀');

    const streamItem = asstEntry?.items.find(
      (i) => i.itemId === 'say-stream-call',
    );
    assert.equal(streamItem?.isPaSay, true);
    assert.equal(streamItem?.paSay?.authoritative, false);
    assert.equal(streamItem?.paSay?.streaming, true);
    assert.deepEqual(streamItem?.paSay?.parts, ['Streaming partial reply']);
    assert.equal(streamItem?.paSay?.timestampMs, fixedNow);

    const delegItem = asstEntry?.items.find((i) => i.itemId === 'deleg-call');
    assert.equal(delegItem?.paDelegationCards?.[0]?.sessionId, 'child-sess-1');
    assert.equal(
      delegItem?.paDelegationCards?.[0]?.title,
      'Run tests on devNuc',
    );
  } finally {
    Date.now = origDateNow;
  }
});

test('projectRows exposes machinePaHostEligible and machineLanHubHosting (excluding --no-agent hub_only)', () => {
  const catalog = projectRows(
    [
      { key: ['e', 'machine-mac-mini'], value: true },
      { key: ['e', 'machine-hetz-hub'], value: true },
      { key: ['e', 'machine-combo-box'], value: true },
      {
        key: ['m', 'machine-mac-mini'],
        value: { name: 'Mac mini', lanAgents: ['claude'] },
      },
      {
        key: ['m', 'machine-hetz-hub'],
        value: { name: 'hetz', lanHubRole: { hosting: true }, lanAgents: [] },
      },
      {
        key: ['m', 'machine-combo-box'],
        value: {
          name: 'Combo',
          lanHubRole: { hosting: true },
          lanAgents: ['codex'],
        },
      },
    ],
    'meta',
  );
  assert.equal(catalog.machinePaHostEligible?.['mac-mini'], true);
  assert.equal(catalog.machineLanAgentCounts?.['mac-mini'], 1);
  assert.equal(catalog.machineLanHubHosting?.['mac-mini'], undefined);
  assert.equal(catalog.machinePaHostEligible?.['hetz-hub'], false);
  assert.equal(catalog.machineLanAgentCounts?.['hetz-hub'], 0);
  assert.equal(catalog.machineLanHubHosting?.['hetz-hub'], 'hub_only');
  assert.equal(catalog.machinePaHostEligible?.['combo-box'], true);
  assert.equal(catalog.machineLanAgentCounts?.['combo-box'], 1);
  assert.equal(catalog.machineLanHubHosting?.['combo-box'], 'hub_and_agent');
});

test('sendTurn PA routing never uses mq during holdMs bursts and accepts mid-round busy steer', async () => {
  const rpcCalls = [];
  const fixture = await openTestSession({
    resolveTarget: () => ({ backend: 'loro' }),
    onRpc(request) {
      rpcCalls.push(request);
      if (request.method === 'session/dispatch-turn') {
        return { result: { accepted: true } };
      }
      if (request.method === 'session/steer') {
        return {
          result: {
            applied: false,
            recoveryOwned: true,
            disposition: 'busy',
          },
        };
      }
      return { result: { ok: true } };
    },
  });

  try {
    const id1 = '00000000-0000-4000-8000-000000000101';
    const id2 = '00000000-0000-4000-8000-000000000102';
    const id3 = '00000000-0000-4000-8000-000000000103';
    const id4 = '00000000-0000-4000-8000-000000000104';

    // 1. First idle PA message during holdMs -> writes history with paDelivery: 'holding', NOT mq
    const r1 = await fixture.runtime.sendTurn({
      sessionId: 's1',
      id: id1,
      machineId: 'mac-mini',
      userId: 'local:u1',
      cliType: 'builtin',
      agentType: 'claude',
      text: 'First burst line',
      isPaSession: true,
      paHoldMs: 1800,
      paReplyTo: { targetId: 'say_001', from: 'pa', quote: 'Prior bubble' },
    });
    assert.equal(r1.state, 'accepted');

    // 2. Second burst message while id1 is STILL pending -> STILL writes history, NEVER mq
    const r2 = await fixture.runtime.sendTurn({
      sessionId: 's1',
      id: id2,
      machineId: 'mac-mini',
      userId: 'local:u1',
      cliType: 'builtin',
      agentType: 'claude',
      text: 'Second burst line',
      isPaSession: true,
      paHoldMs: 1800,
      queue: true,
    });
    assert.equal(r2.state, 'accepted');

    // 3. Immediate PA message -> paDelivery: 'delivered' and inputConfig._paImmediate = true
    const r3 = await fixture.runtime.sendTurn({
      sessionId: 's1',
      id: id3,
      machineId: 'mac-mini',
      userId: 'local:u1',
      cliType: 'builtin',
      agentType: 'claude',
      text: 'Send immediately',
      isPaSession: true,
      paHoldMs: 1800,
      paImmediate: true,
    });
    assert.equal(r3.state, 'accepted');

    const jsonAfterIdle = fixture.server.toJSON();
    assert.equal(
      (jsonAfterIdle.mq ?? []).length,
      0,
      'PA must never write to mq',
    );
    const historyAfterIdle = jsonAfterIdle.history ?? [];
    assert.equal(historyAfterIdle.length, 3);
    assert.equal(historyAfterIdle[0].id, id1);
    assert.equal(historyAfterIdle[0].paDelivery, 'holding');
    assert.deepEqual(historyAfterIdle[0].paReplyTo, {
      targetId: 'say_001',
      from: 'pa',
      quote: 'Prior bubble',
    });
    assert.equal(historyAfterIdle[1].id, id2);
    assert.equal(historyAfterIdle[1].paDelivery, 'holding');
    assert.equal(historyAfterIdle[2].id, id3);
    assert.equal(historyAfterIdle[2].paDelivery, 'delivered');
    assert.equal(historyAfterIdle[2].inputConfig?._paImmediate, true);

    // 4. Push an unfinished active assistant turn, then send mid-round interjection
    const historyList = fixture.server.getList('history');
    const activeAssistant = historyList.pushContainer(new LoroMap());
    activeAssistant.set('id', 'pa-a1');
    activeAssistant.set('role', 'assistant');
    activeAssistant.set('userTurnId', id1);
    activeAssistant.set('status', 'streaming');
    activeAssistant.set('finished', false);
    activeAssistant.set('timestamp', '2026-12-11T10:02:00.000Z');
    activeAssistant.setContainer('items', new LoroList());
    fixture.server.commit();
    await fixture.pushUpdate();

    const r4 = await fixture.runtime.sendTurn({
      sessionId: 's1',
      id: id4,
      machineId: 'mac-mini',
      userId: 'local:u1',
      cliType: 'builtin',
      agentType: 'claude',
      text: 'Mid-round steering note',
      isPaSession: true,
      paHoldMs: 1800,
    });
    assert.equal(r4.state, 'uploaded');
    assert.equal(r4.awaitingGuide, true);

    // Wait briefly for the background session/steer RPC + receipt update to settle
    for (let i = 0; i < 40; i += 1) {
      if (
        rpcCalls.some(
          (req) =>
            req.method === 'session/steer' && req.params?.userTurnId === id4,
        )
      ) {
        break;
      }
      await new Promise((resolve) => setTimeout(resolve, 15));
    }

    const jsonAfterMidRound = fixture.server.toJSON();
    assert.equal(
      (jsonAfterMidRound.mq ?? []).length,
      0,
      'Mid-round PA send must never write to mq',
    );
    const midRoundEntry = jsonAfterMidRound.history.find((e) => e.id === id4);
    assert.ok(midRoundEntry);
    assert.equal(midRoundEntry.paDelivery, 'queued_mid_round');
    assert.ok(
      rpcCalls.some(
        (req) =>
          req.method === 'session/steer' && req.params?.userTurnId === id4,
      ),
      'Mid-round PA send must dispatch session/steer',
    );
    // Give steerTurn's reply promise a tick to settle and confirm PA busy is NOT marked rejected
    await new Promise((resolve) => setTimeout(resolve, 50));
    const latestProjected = fixture.events
      .at(-1)
      ?.entries?.find((e) => e.id === id4);
    assert.notEqual(latestProjected?.delivery, 'rejected');
  } finally {
    await fixture.close();
  }
});

test('resolvePaRpcTargetMachineId and registerPa handlers prefer eligible online host and forward exact wire params', async () => {
  const meta = {
    machineIds: ['offline-host', 'hetz-hub', 'dev-nuc'],
    machinePaHostEligible: {
      'offline-host': true,
      'hetz-hub': false,
      'dev-nuc': true,
    },
  };

  // Offline host falls back to online eligible dev-nuc, skipping hub_only hetz-hub
  assert.equal(
    resolvePaRpcTargetMachineId({
      meta,
      presence: { state: 'live', onlineMachineIds: ['hetz-hub', 'dev-nuc'] },
      hebi8Pa: { hostMachineId: 'offline-host' },
    }),
    'dev-nuc',
  );

  // If host is online and eligible, prefer it
  assert.equal(
    resolvePaRpcTargetMachineId({
      meta,
      presence: {
        state: 'live',
        onlineMachineIds: ['offline-host', 'hetz-hub', 'dev-nuc'],
      },
      hebi8Pa: { hostMachineId: 'offline-host' },
    }),
    'offline-host',
  );

  // If only hub_only is online, falls back to eligible configured host rather than hub_only
  assert.equal(
    resolvePaRpcTargetMachineId({
      meta,
      presence: { state: 'live', onlineMachineIds: ['hetz-hub'] },
      hebi8Pa: { hostMachineId: 'offline-host' },
    }),
    'offline-host',
  );

  // Register PA handlers with injected PaRpcTransport
  const registered = new Map();
  const rpcLog = [];
  let publishedCount = 0;
  const mockState = {
    workspace: 'lw_test',
    userId: 'local:u1',
    hebi8Pa: {
      v: 1,
      paSessionId: 'pa-1',
      hostMachineId: 'mac-mini',
      legacyBoardsMode: 'readonly',
      holdMs: 1800,
      messageStyle: 'telegram',
      messageStyleExplicit: false,
      displayName: 'Hebi8',
      avatar: '',
      quickReactions: ['👍'],
      reactionWakeMode: 'silent',
      attentionPromptScope: 'low_stimulus',
    },
    presence: { state: 'live', onlineMachineIds: ['mac-mini', 'dev-nuc'] },
    catalogs: new Map([
      [
        'meta',
        {
          machineIds: ['mac-mini', 'dev-nuc', 'hetz-hub'],
          machinePaHostEligible: {
            'mac-mini': true,
            'dev-nuc': true,
            'hetz-hub': false,
          },
        },
      ],
    ]),
  };
  const ctx = {
    state: mockState,
    channel: {
      handle(name, fn) {
        registered.set(name, fn);
      },
    },
    publish() {
      publishedCount += 1;
    },
  };
  const transport = async (_ws, machineId, method, params) => {
    rpcLog.push({ machineId, method, params });
    if (method === 'pa/ensure') {
      return {
        result: {
          created: true,
          setting: {
            v: 1,
            paSessionId: 'pa-created',
            hostMachineId: machineId,
            messageStyle: 'telegram',
            holdMs: 1800,
          },
        },
      };
    }
    if (method === 'pa/update-settings') {
      return {
        result: {
          ok: true,
          setting: {
            v: 1,
            paSessionId: 'pa-created',
            hostMachineId: machineId,
            messageStyle: params.messageStyle ?? 'telegram',
            holdMs: params.holdMs ?? 1800,
          },
        },
      };
    }
    if (method === 'pa/switch-host') {
      return {
        result: {
          ok: true,
          syncedFiles: 3,
          setting: {
            v: 1,
            paSessionId: 'pa-created',
            hostMachineId: params.targetMachineId,
            messageStyle: 'telegram',
          },
        },
      };
    }
    if (method === 'pa/react') {
      return { result: { ok: true, queued: false, woke: true } };
    }
    return { result: { ok: true } };
  };

  registerPa(ctx, transport);
  assert.equal(registered.size, 9);

  const ensureRes = await registered.get('paEnsure')({});
  assert.equal(ensureRes.paSessionId, 'pa-created');
  assert.equal(ensureRes.created, true);
  assert.equal(rpcLog.at(-1)?.method, 'pa/ensure');
  assert.equal(rpcLog.at(-1)?.params?.schemaVersion, 2);

  const updateRes = await registered.get('paUpdateSettings')({
    patch: { messageStyle: 'lody', holdMs: 3000 },
  });
  assert.equal(updateRes.ok, true);
  assert.equal(updateRes.setting.messageStyle, 'lody');
  assert.equal(updateRes.setting.messageStyleExplicit, true);
  assert.equal(rpcLog.at(-1)?.method, 'pa/update-settings');
  assert.equal(rpcLog.at(-1)?.params?.schemaVersion, 2);
  assert.equal(rpcLog.at(-1)?.params?.messageStyle, 'lody');
  assert.equal(rpcLog.at(-1)?.params?.holdMs, 3000);

  const switchRes = await registered.get('paSwitchHost')({
    targetMachineId: 'dev-nuc',
  });
  assert.equal(switchRes.ok, true);
  assert.equal(switchRes.hostMachineId, 'dev-nuc');
  assert.equal(switchRes.syncedFiles, 3);
  assert.equal(mockState.hebi8Pa.hostMachineId, 'dev-nuc');
  assert.ok(publishedCount >= 3);

  const reactRes = await registered.get('paReact')({
    targetId: 'say_001',
    emoji: '👍',
    active: true,
  });
  assert.equal(reactRes.ok, true);
  assert.equal(reactRes.woke, true);
});

test('v3 contract parity: parseStreamingPaSayInput terminates on malformed brackets and isolates Codex toolSummary', () => {
  assert.deepEqual(parseStreamingPaSayInput('{"parts":["ok", }]}'), {
    parts: ['ok'],
  });
  assert.deepEqual(parseStreamingPaSayInput('{"parts":["ok", ]}'), {
    parts: ['ok'],
  });
  assert.deepEqual(parseStreamingPaSayInput('{"parts":["ok", , }'), {
    parts: ['ok'],
  });
  assert.equal(parseStreamingPaSayInput('{"end":}'), null);
  assert.equal(parseStreamingPaSayInput('{"unknown":]}'), null);

  assert.deepEqual(
    parseStreamingPaSayInput(
      JSON.stringify({
        server: 'lody',
        tool: 'lody_pa_say',
        toolSummary: 'should never become part',
        arguments: {
          parts: ['序列化对象包络正文'],
          toolSummary: 'nested summary ignored',
        },
      }),
    ),
    { parts: ['序列化对象包络正文'] },
  );

  assert.deepEqual(
    parseStreamingPaSayInput(
      '{"server":"lody","tool":"lody_pa_say","arguments":"{\\"parts\\":[\\"双层序列化流式\\u4e',
    ),
    { parts: ['双层序列化流式'] },
  );

  assert.equal(
    parseStreamingPaSayInput(
      JSON.stringify({
        server: 'lody',
        tool: 'lody_pa_say',
        toolSummary: 'only summary',
      }),
    ),
    null,
  );
});

test('v3 contract parity: splitOversizedPaSayParts, paSayTimestamp ISO sibling, and synthetic pa_say_* dedup in projectSession', () => {
  const looseListLongItem = `- ${'超长宽松列表项说明文字，用于触发 280 字符阈值，确保列表项本身已超过单气泡预算。'.repeat(6)}`;
  const looseListContinuation =
    '  这段是两空格缩进的列表续段，必须和上一条列表项留在同一气泡内并保留缩进。';
  const conclusion = '列表结束后的普通收尾段落。'.repeat(16);
  const listSplit = splitOversizedPaSayParts([
    `${looseListLongItem}\n\n${looseListContinuation}\n\n${conclusion}`,
  ]);
  assert.equal(listSplit.length, 2);
  assert.ok(listSplit[0].includes(looseListLongItem));
  assert.ok(listSplit[0].includes(`\n\n${looseListContinuation}`));
  assert.equal(listSplit[1], conclusion);

  const intro = '先说明一下缩进代码块的背景逻辑。'.repeat(20);
  const indentedCodeA = '    const a = 1;\n    const b = 2;';
  const indentedCodeB = '    return a + b;';
  const codeSplit = splitOversizedPaSayParts([
    `${intro}\n\n${indentedCodeA}\n\n${indentedCodeB}`,
  ]);
  assert.equal(codeSplit.length, 2);
  assert.equal(codeSplit[0], intro);
  assert.equal(codeSplit[1], `${indentedCodeA}\n\n${indentedCodeB}`);

  // Completed legacy rawInput-only say preserves original part indices (:1), while live streaming splits oversized parts.
  const oversizedPart0 = `${'第一段历史长文本第一句。'.repeat(16)}\n\n${'第一段历史长文本第二句。'.repeat(16)}`;
  const part1 = '原来的第二段内容，应该继续保持 :1 索引。';
  const completedLegacy = extractPaSayFromToolItem(
    {
      toolCallId: 'call_abcd1234',
      toolName: 'lody_pa_say',
      status: 'completed',
      rawInput: { parts: [oversizedPart0, part1] },
      _meta: { lody: { paSayTimestamp: '2026-12-07T10:00:01.000Z' } },
    },
    0,
  );
  assert.ok(completedLegacy);
  assert.equal(completedLegacy.authoritative, false);
  assert.equal(completedLegacy.streaming, false);
  assert.deepEqual(completedLegacy.parts, [oversizedPart0, part1]);
  assert.equal(
    completedLegacy.timestampMs,
    Date.parse('2026-12-07T10:00:01.000Z'),
  );

  const liveStreaming = extractPaSayFromToolItem(
    {
      toolCallId: 'call_abcd1234',
      toolName: 'lody_pa_say',
      status: 'in_progress',
      rawInput: { parts: [oversizedPart0, part1] },
      recordedAtMs: Date.parse('2026-12-07T10:00:01.000Z'),
    },
    0,
  );
  assert.ok(liveStreaming);
  assert.equal(liveStreaming.streaming, true);
  assert.equal(liveStreaming.parts.length, 3);
  assert.equal(
    liveStreaming.timestampMs,
    Date.parse('2026-12-07T10:00:01.000Z'),
  );

  // Project Loro doc with concurrent empty + streaming says and synthetic pa_say_* merge
  const t1 = '2026-12-07T10:00:01.000Z';
  const t2 = '2026-12-07T10:00:02.000Z';
  const t3 = '2026-12-07T10:00:03.000Z';
  const doc = new LoroDoc();
  const history = doc.getList('history');
  const asst = history.pushContainer(new LoroMap());
  asst.set('id', 'a-conc');
  asst.set('role', 'assistant');
  asst.set('status', 'streaming');
  asst.set('finished', false);
  asst.set('timestamp', '2026-12-07T10:00:00.000Z');
  const items = asst.setContainer('items', new LoroList());

  const tcEmpty = items.pushContainer(new LoroMap());
  tcEmpty.set('type', 'tool_call');
  tcEmpty.set('toolCallId', 'tc-empty-a');
  tcEmpty.set('toolName', 'mcp_lody_lody_pa_say');
  tcEmpty.set('status', 'in_progress');
  tcEmpty.set('recordedAtMs', Date.parse(t1));

  const tcStream = items.pushContainer(new LoroMap());
  tcStream.set('type', 'tool_call');
  tcStream.set('toolCallId', 'tc-stream-b');
  tcStream.set('toolName', 'mcp_lody_lody_pa_say');
  tcStream.set('status', 'in_progress');
  tcStream.set('rawInput', { parts: ['正在'] });
  tcStream.set('recordedAtMs', Date.parse(t2));

  const tcSynth = items.pushContainer(new LoroMap());
  tcSynth.set('type', 'tool_call');
  tcSynth.set('toolCallId', 'pa_say_say_empty1111');
  tcSynth.set('toolName', 'lody_pa_say');
  tcSynth.set('status', 'completed');
  tcSynth.set('_meta', {
    lody: {
      paSay: { spokeId: 'say_empty1111', parts: ['正在查配置'] },
      paSayTimestamp: t3,
    },
  });
  doc.commit();

  // While ambiguous (tc-stream-b '正在' is a prefix of '正在查配置' and tc-empty-a is empty), synthetic is deferred
  const midInc = projectSession(doc, 'live');
  const midFull = projectSessionFull(doc, 'live');
  assert.deepEqual(midInc.entries, midFull.entries);
  const midSays = midInc.entries[0].items.filter((i) => i.paSay);
  assert.equal(midSays.length, 1);
  assert.equal(midSays[0].itemId, 'tc-stream-b');
  assert.deepEqual(midSays[0].paSay.parts, ['正在']);

  // Once tc-stream-b disambiguates to '正在查日志', synthetic claims tc-empty-a in place with earlier t1 timestamp!
  tcStream.set('rawInput', { parts: ['正在查日志'] });
  doc.commit();

  const resInc = projectSession(doc, 'live');
  const resFull = projectSessionFull(doc, 'live');
  assert.deepEqual(resInc.entries, resFull.entries);
  const resolvedSays = resInc.entries[0].items.filter((i) => i.paSay);
  assert.equal(resolvedSays.length, 2);
  assert.equal(resolvedSays[0].itemId, 'tc-empty-a');
  assert.equal(resolvedSays[0].paSay.spokeId, 'say_empty1111');
  assert.equal(resolvedSays[0].paSay.authoritative, true);
  assert.equal(resolvedSays[0].paSay.timestampMs, Date.parse(t1));
  assert.equal(resolvedSays[1].itemId, 'tc-stream-b');
  assert.deepEqual(resolvedSays[1].paSay.parts, ['正在查日志']);
  assert.equal(resolvedSays[1].paSay.timestampMs, Date.parse(t2));
});

test('v3 contract parity: classifyPaUserTurn trusts explicit human author over text prefixes and matches all wakeup labels', () => {
  const humanAuthor = { v: 1, kind: 'human', userId: 'me' };
  assert.deepEqual(
    classifyPaUserTurn({
      id: 'u-paste-sched',
      role: 'user',
      author: humanAuthor,
      items: [{ type: 'text', text: 'Scheduled task: backup failed at 03:00' }],
    }),
    { kind: 'human' },
  );
  assert.equal(
    classifyPaUserWakeup({
      id: 'u-paste-sched',
      role: 'user',
      author: humanAuthor,
      items: [{ type: 'text', text: 'Scheduled task: backup failed at 03:00' }],
    }),
    null,
  );
  assert.deepEqual(
    classifyPaUserTurn({
      id: 'u-paste-receipt',
      role: 'user',
      author: humanAuthor,
      items: [
        { type: 'text', text: 'Results returned by delegated work:\n- ok' },
      ],
    }),
    { kind: 'human' },
  );
  assert.deepEqual(
    classifyPaUserTurn({
      id: 'u-paste-agent',
      role: 'user',
      author: humanAuthor,
      items: [
        {
          type: 'text',
          text: '[Lody] This message was sent by another agent, not by a human.\nSource Session: "Demo"',
        },
      ],
    }),
    { kind: 'human' },
  );

  // Author-less legacy prefixes and completion IDs
  assert.deepEqual(
    classifyPaUserTurn({
      id: 'u-legacy-receipt',
      role: 'user',
      items: [
        { type: 'text', text: 'Results returned by delegated work:\n- ok' },
      ],
    }),
    { kind: 'system_wake', label: '子任务回执' },
  );
  assert.deepEqual(
    classifyPaUserTurn({
      id: 'inbox:completion:123',
      role: 'user',
      items: [{ type: 'text', text: 'Completed worker' }],
    }),
    { kind: 'system_wake', label: '子任务回执' },
  );
  assert.deepEqual(
    classifyPaUserTurn({
      id: 'u-legacy-agent',
      role: 'user',
      items: [
        {
          type: 'text',
          text: '[Lody] This message was sent by another agent, not by a human.\nSource Session: "Nightly Builder"',
        },
      ],
    }),
    { kind: 'system_wake', label: 'Nightly Builder' },
  );
  assert.deepEqual(
    classifyPaUserTurn({
      id: 'u-role-agent',
      role: 'user',
      author: {
        v: 1,
        kind: 'agent',
        sessionId: 's-child',
        turnId: 't-1',
        name: 'Claude',
        role: { id: 'r1', revision: 1, name: 'QA Reviewer', emoji: '🔍' },
      },
      items: [{ type: 'text', text: 'All checks passed' }],
    }),
    { kind: 'system_wake', label: 'QA Reviewer' },
  );
  assert.deepEqual(
    classifyPaUserTurn({
      id: 'u-auto-compact',
      role: 'user',
      inputConfig: { _lodyAutomation: { maintenance: { kind: 'compact' } } },
      items: [],
    }),
    { kind: 'system_wake', label: '上下文整理' },
  );
  assert.deepEqual(
    classifyPaUserTurn({
      id: 'u-cont',
      role: 'user',
      inputConfig: { _lodyDeliveryKind: 'continue' },
      items: [{ type: 'text', text: 'Continue' }],
    }),
    { kind: 'continue' },
  );
  assert.equal(
    classifyPaUserWakeup({
      id: 'u-cont',
      role: 'user',
      inputConfig: { _lodyDeliveryKind: 'continue' },
      items: [{ type: 'text', text: 'Continue' }],
    }),
    null,
  );
});
