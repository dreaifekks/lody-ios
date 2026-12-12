import test from 'node:test';
import assert from 'node:assert/strict';
import { build } from 'esbuild';
import { LoroDoc, LoroMap, LoroList, LoroText } from 'loro-crdt/base64';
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
        normalizePaReplyTo,
        normalizePaReactions,
        paSayPartTargetId,
        provisionalPaSaySpokeId,
        classifyPaUserTurn,
        classifyPaUserWakeup,
      } from './packages/cloud-runtime/src/protocol/hebi8-pa.ts';
      export { projectRows } from './packages/cloud-runtime/src/protocol/catalog.ts';
      export {
        projectSession,
        projectSessionFull,
        itemRev,
        subagentRun,
      } from './packages/cloud-runtime/src/runtime/project.ts';
      export {
        resolvePaRpcTargetMachineId,
        registerPa,
      } from './packages/cloud-runtime/src/runtime/handlers/pa.ts';
      export {
        PaReplyTo,
        PaEnsureParams,
        PaLineExpandParams,
        PaLinePinParams,
        PaLineFoldParams,
        PaSwitchHostParams,
        PaSettingsPatch,
        PaUpdateSettingsParams,
        PaReactParams,
      } from './packages/cloud-runtime/src/contract/pa.ts';
      export {
        buildPendingUserHistoryEntry,
        HistoryEntryWriteSchema,
        parseHistoryWrite,
      } from './packages/cloud-runtime/src/runtime/upstream-roost.js';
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
  normalizePaReplyTo,
  normalizePaReactions,
  paSayPartTargetId,
  provisionalPaSaySpokeId,
  classifyPaUserTurn,
  classifyPaUserWakeup,
  projectRows,
  projectSession,
  projectSessionFull,
  itemRev,
  subagentRun,
  resolvePaRpcTargetMachineId,
  registerPa,
  PaReplyTo,
  PaEnsureParams,
  PaLineExpandParams,
  PaLinePinParams,
  PaLineFoldParams,
  PaSwitchHostParams,
  PaSettingsPatch,
  PaUpdateSettingsParams,
  PaReactParams,
  buildPendingUserHistoryEntry,
  HistoryEntryWriteSchema,
  parseHistoryWrite,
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
  // Hub-only machine with cached configs but 0 active lanAgents remains ineligible (v3 parity)
  assert.equal(classifyLanHubHosting({ hosting: true }, 0, 1), 'hub_only');
  assert.equal(
    isEligiblePaHostMachine({
      lanHubHosting: 'hub_only',
      lanAgentCount: 0,
      syncedConfigCount: 1,
    }),
    false,
  );
  assert.equal(
    isEligiblePaHostMachine({
      lanHubHosting: true,
      lanAgentCount: 0,
      syncedConfigCount: 1,
    }),
    false,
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

  assert.deepEqual(parseStreamingPaSayParts('{"text":"Quick update...'), []);
  assert.deepEqual(
    parseStreamingPaSayParts({ arguments: { parts: ['Part A', 'Part B'] } }),
    ['Part A', 'Part B'],
  );
  assert.deepEqual(
    parseStreamingPaSayParts({ argumentsJson: '{"parts":["Wrapped stream' }),
    ['Wrapped stream'],
  );
  assert.deepEqual(
    parseStreamingPaSayParts({
      input: '{"parts":["Ignored non-shared wrapper',
    }),
    [],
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
  assert.equal(streamingSay.interactive, false);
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
        paSayTimestamp: '2023-11-14T22:13:21.500Z',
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
  assert.equal(settledSay.interactive, true);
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
    scheduleRun: { scheduleId: 's1', title: 'Morning digest' },
    items: [{ type: 'text', text: 'Run daily check' }],
  });
  assert.equal(sched?.kind, 'wakeup');
  assert.ok(sched?.source);
  assert.ok(sched?.summary.includes('Morning digest'));

  const agentWake = classifyPaUserWakeup({
    id: 'u-agent-1',
    role: 'user',
    author: {
      v: 1,
      kind: 'agent',
      sessionId: 's-worker',
      turnId: 't-worker',
      name: 'Worker',
    },
    items: [{ type: 'text', text: 'Build finished on devNuc' }],
  });
  assert.equal(agentWake?.kind, 'wakeup');
  assert.equal(agentWake?.source, 'Worker');
  assert.equal(agentWake?.summary, 'Worker');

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
    scheduleRun: { title: 'Daily CI check' },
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
    assert.equal(streamItem?.paSay?.interactive, false);
    assert.equal(streamItem?.paSay?.streaming, true);
    assert.deepEqual(streamItem?.paSay?.parts, ['Streaming partial reply']);
    assert.equal(streamItem?.paSay?.timestampMs, 1796983266000);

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
    // Wait for steerTurn's reply promise and emitted projection to settle, confirming PA busy is NOT marked rejected
    let latestProjected;
    for (let i = 0; i < 40; i += 1) {
      latestProjected = fixture.events
        .at(-1)
        ?.entries?.find((e) => e.id === id4);
      if (latestProjected && latestProjected.delivered === true) break;
      await new Promise((resolve) => setTimeout(resolve, 15));
    }
    assert.ok(latestProjected);
    assert.equal(latestProjected.paDelivery, 'queued_mid_round');
    assert.equal(latestProjected.delivered, true);
    assert.notEqual(latestProjected.delivery, 'rejected');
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

test('R3 B03 + B04: duplicate raw toolCallId merges to single authoritative say and itemRev matches projected item.rev across transitions', () => {
  // 1. B03: two tool_call items sharing raw toolCallId "call_12345678"
  const dupDoc = new LoroDoc();
  const dupHist = dupDoc.getList('history');
  const dupAsst = dupHist.pushContainer(new LoroMap());
  dupAsst.set('id', 'a-dup-call');
  dupAsst.set('role', 'assistant');
  dupAsst.set('status', 'completed');
  dupAsst.set('finished', true);
  dupAsst.set('timestamp', '2025-12-11T10:00:00.000Z');
  const dupItems = dupAsst.setContainer('items', new LoroList());

  const item0 = dupItems.pushContainer(new LoroMap());
  item0.set('type', 'tool_call');
  item0.set('toolCallId', 'call_12345678');
  item0.set('toolName', 'lody_pa_say');
  item0.set('status', 'in_progress');
  item0.set('rawInput', { parts: ['hello'] });
  item0.set('recordedAtMs', 1765447202000);

  const item1 = dupItems.pushContainer(new LoroMap());
  item1.set('type', 'tool_call');
  item1.set('toolCallId', 'call_12345678');
  item1.set('toolName', 'lody_pa_say');
  item1.set('status', 'completed');
  item1.set('_meta', {
    lody: {
      paSay: { spokeId: 'say_a', parts: ['hello world'] },
      paSayTimestamp: '2025-12-11T10:00:03.000Z',
    },
  });
  dupDoc.commit();

  const dupInc = projectSession(dupDoc, 'live');
  const dupFull = projectSessionFull(dupDoc, 'live');
  assert.deepEqual(dupInc.entries, dupFull.entries);
  const visibleSays = dupInc.entries[0].items.filter((i) => i.paSay);
  assert.equal(visibleSays.length, 1);
  assert.equal(visibleSays[0].itemId, 'call_12345678');
  assert.equal(visibleSays[0].paSay.spokeId, 'say_a');
  assert.deepEqual(visibleSays[0].paSay.parts, ['hello world']);
  assert.equal(visibleSays[0].paSay.timestampMs, 1765447202000);
  assert.equal(visibleSays[0].paSay.interactive, true);
  for (const projectedItem of dupInc.entries[0].items) {
    assert.equal(
      projectedItem.rev,
      itemRev(dupDoc, 'a-dup-call', projectedItem.itemId),
    );
  }

  // 2. B04: multi-stage provisional -> synthetic claim -> authoritative takeover -> synthetic removed
  const revDoc = new LoroDoc();
  const revHist = revDoc.getList('history');
  const revAsst = revHist.pushContainer(new LoroMap());
  revAsst.set('id', 'a-rev');
  revAsst.set('role', 'assistant');
  revAsst.set('status', 'streaming');
  revAsst.set('finished', false);
  revAsst.set('timestamp', '2025-12-11T10:00:00.000Z');
  const revItems = revAsst.setContainer('items', new LoroList());

  const realCall = revItems.pushContainer(new LoroMap());
  realCall.set('type', 'tool_call');
  realCall.set('toolCallId', 'call_12345678');
  realCall.set('toolName', 'lody_pa_say');
  realCall.set('status', 'in_progress');
  realCall.set('rawInput', { parts: ['Hi'] });
  realCall.set('recordedAtMs', 1765447201000);

  const synthCall = revItems.pushContainer(new LoroMap());
  synthCall.set('type', 'tool_call');
  synthCall.set('toolCallId', 'pa_say_say_a');
  synthCall.set('toolName', 'lody_pa_say');
  synthCall.set('status', 'completed');
  synthCall.set('_meta', {
    lody: {
      paSay: { spokeId: 'say_a', parts: ['Hi'] },
      paSayTimestamp: '2025-12-11T10:00:02.000Z',
    },
  });
  revDoc.commit();

  // Stage A: synthetic claims provisional
  const stageA = projectSession(revDoc, 'live');
  assert.deepEqual(stageA.entries, projectSessionFull(revDoc, 'live').entries);
  const stageACall = stageA.entries[0].items.find(
    (i) => i.itemId === 'call_12345678',
  );
  const stageASynth = stageA.entries[0].items.find(
    (i) => i.itemId === 'pa_say_say_a',
  );
  assert.deepEqual(stageACall.paSay.parts, ['Hi']);
  assert.equal(stageASynth.paSay, undefined);
  assert.equal(stageACall.rev, itemRev(revDoc, 'a-rev', 'call_12345678'));
  assert.equal(stageASynth.rev, itemRev(revDoc, 'a-rev', 'pa_say_say_a'));

  // Stage B: real authoritative arrives with updated text "Hi there"
  realCall.set('status', 'completed');
  realCall.set('_meta', {
    lody: {
      paSay: { spokeId: 'say_a', parts: ['Hi there'] },
      paSayTimestamp: '2025-12-11T10:00:02.000Z',
    },
  });
  revDoc.commit();

  const stageB = projectSession(revDoc, 'live');
  assert.deepEqual(stageB.entries, projectSessionFull(revDoc, 'live').entries);
  const stageBCall = stageB.entries[0].items.find(
    (i) => i.itemId === 'call_12345678',
  );
  assert.deepEqual(stageBCall.paSay.parts, ['Hi there']);
  assert.ok(
    stageBCall.rev > stageACall.rev,
    'Visible text transition must increment item.rev',
  );
  assert.equal(stageBCall.rev, itemRev(revDoc, 'a-rev', 'call_12345678'));

  // Stage C: synthetic record deleted from list
  revItems.delete(1, 1);
  revDoc.commit();
  const stageC = projectSession(revDoc, 'live');
  assert.deepEqual(stageC.entries, projectSessionFull(revDoc, 'live').entries);
  const stageCCall = stageC.entries[0].items.find(
    (i) => i.itemId === 'call_12345678',
  );
  assert.deepEqual(stageCCall.paSay.parts, ['Hi there']);
  assert.equal(stageCCall.rev, itemRev(revDoc, 'a-rev', 'call_12345678'));
});

test('R3 B05 + B06: large multi-part PA payload (70 KB+) and real-timestamp / earliest-itemIndex synthetic merge match shared', () => {
  // 1. B05: 5 parts x 14,000 ASCII chars (> 64 KiB serialized) preserved identically in incremental and full projection
  const largeParts = Array.from({ length: 5 }, (_, n) =>
    String(n).repeat(14_000),
  );
  const largeDoc = new LoroDoc();
  const largeAsst = largeDoc.getList('history').pushContainer(new LoroMap());
  largeAsst.set('id', 'a-large');
  largeAsst.set('role', 'assistant');
  largeAsst.set('status', 'completed');
  largeAsst.set('finished', true);
  largeAsst.set('timestamp', '2025-12-11T10:00:00.000Z');
  const largeItems = largeAsst.setContainer('items', new LoroList());
  const largeCall = largeItems.pushContainer(new LoroMap());
  largeCall.set('type', 'tool_call');
  largeCall.set('toolCallId', 'call_large');
  largeCall.set('toolName', 'lody_pa_say');
  largeCall.set('status', 'completed');
  const metaMap = largeCall.setContainer('_meta', new LoroMap());
  const lodyMap = metaMap.setContainer('lody', new LoroMap());
  lodyMap.set('paSayTimestamp', '2025-12-11T10:00:02.000Z');
  const paSayMap = lodyMap.setContainer('paSay', new LoroMap());
  paSayMap.set('spokeId', 'say_large');
  const partsList = paSayMap.setContainer('parts', new LoroList());
  for (const part of largeParts) partsList.push(part);
  largeDoc.commit();

  const largeInc = projectSession(largeDoc, 'live');
  const largeFull = projectSessionFull(largeDoc, 'live');
  assert.deepEqual(largeInc.entries, largeFull.entries);
  assert.deepEqual(largeInc.entries[0].items[0].paSay.parts, largeParts);

  // 2. B06.1: timeless completed rawInput + synthetic with paSayTimestamp=10:00:03 must keep 10:00:03 (not entry start 10:00:00)
  const tsDoc = new LoroDoc();
  const tsAsst = tsDoc.getList('history').pushContainer(new LoroMap());
  tsAsst.set('id', 'a-ts');
  tsAsst.set('role', 'assistant');
  tsAsst.set('status', 'completed');
  tsAsst.set('finished', true);
  tsAsst.set('timestamp', '2025-12-11T10:00:00.000Z');
  const tsItems = tsAsst.setContainer('items', new LoroList());
  const rawItem = tsItems.pushContainer(new LoroMap());
  rawItem.set('type', 'tool_call');
  rawItem.set('toolCallId', 'call_vis');
  rawItem.set('toolName', 'lody_pa_say');
  rawItem.set('status', 'completed');
  rawItem.set('rawInput', { parts: ['visible'] });
  const synthItem = tsItems.pushContainer(new LoroMap());
  synthItem.set('type', 'tool_call');
  synthItem.set('toolCallId', 'pa_say_say_vis');
  synthItem.set('toolName', 'lody_pa_say');
  synthItem.set('status', 'completed');
  synthItem.set('_meta', {
    lody: {
      paSay: { spokeId: 'say_vis', parts: ['visible'] },
      paSayTimestamp: '2025-12-11T10:00:03.000Z',
    },
  });
  tsDoc.commit();

  const tsInc = projectSession(tsDoc, 'live');
  const tsFull = projectSessionFull(tsDoc, 'live');
  assert.deepEqual(tsInc.entries, tsFull.entries);
  const tsSays = tsInc.entries[0].items.filter((i) => i.paSay);
  assert.equal(tsSays.length, 1);
  assert.equal(
    tsSays[0].paSay.timestampMs,
    Date.parse('2025-12-11T10:00:03.000Z'),
  );

  // 3. B06.2: [index 0: synthetic say_a, index 1: auth say_b, index 2: completed rawInput call_a] -> say_a then say_b
  const ordDoc = new LoroDoc();
  const ordAsst = ordDoc.getList('history').pushContainer(new LoroMap());
  ordAsst.set('id', 'a-ord');
  ordAsst.set('role', 'assistant');
  ordAsst.set('status', 'completed');
  ordAsst.set('finished', true);
  ordAsst.set('timestamp', '2025-12-11T10:00:05.000Z');
  const ordItems = ordAsst.setContainer('items', new LoroList());

  const idx0 = ordItems.pushContainer(new LoroMap());
  idx0.set('type', 'tool_call');
  idx0.set('toolCallId', 'pa_say_say_a');
  idx0.set('toolName', 'lody_pa_say');
  idx0.set('status', 'completed');
  idx0.set('_meta', {
    lody: {
      paSay: { spokeId: 'say_a', parts: ['first'] },
      paSayTimestamp: '2025-12-11T10:00:05.000Z',
    },
  });

  const idx1 = ordItems.pushContainer(new LoroMap());
  idx1.set('type', 'tool_call');
  idx1.set('toolCallId', 'call_b');
  idx1.set('toolName', 'lody_pa_say');
  idx1.set('status', 'completed');
  idx1.set('_meta', {
    lody: {
      paSay: { spokeId: 'say_b', parts: ['second'] },
      paSayTimestamp: '2025-12-11T10:00:05.000Z',
    },
  });

  const idx2 = ordItems.pushContainer(new LoroMap());
  idx2.set('type', 'tool_call');
  idx2.set('toolCallId', 'call_a');
  idx2.set('toolName', 'lody_pa_say');
  idx2.set('status', 'completed');
  idx2.set('rawInput', { parts: ['first'] });
  ordDoc.commit();

  const ordInc = projectSession(ordDoc, 'live');
  const ordFull = projectSessionFull(ordDoc, 'live');
  assert.deepEqual(ordInc.entries, ordFull.entries);
  const orderedSays = ordInc.entries[0].items.filter((i) => i.paSay);
  assert.deepEqual(
    orderedSays.map((i) => [i.itemId, i.paSay.spokeId]),
    [
      ['call_a', 'say_a'],
      ['call_b', 'say_b'],
    ],
  );
});

test('R3 B09 + B10: strict streaming/authoritative boundaries and single-source classifyPaUserWakeup parity', () => {
  // B09 streaming rejections
  assert.equal(parseStreamingPaSayInput({ text: 'summary' }), null);
  assert.equal(parseStreamingPaSayInput('{"text":"summary"}'), null);
  assert.deepEqual(
    parseStreamingPaSayInput({
      input: { parts: ['inner'] },
      parts: ['real'],
    }),
    { parts: ['real'] },
  );
  assert.equal(
    parseStreamingPaSayInput({
      server: 'lody',
      tool: 'lody_pa_say',
      input: { parts: ['inner'] },
    }),
    null,
  );

  // B09 invalid authoritative payload falls back to rawInput identically in incremental and full projection
  const badMetaDoc = new LoroDoc();
  const badAsst = badMetaDoc.getList('history').pushContainer(new LoroMap());
  badAsst.set('id', 'a-bad-meta');
  badAsst.set('role', 'assistant');
  badAsst.set('status', 'completed');
  badAsst.set('finished', true);
  badAsst.set('timestamp', '2025-12-11T10:00:00.000Z');
  const badItems = badAsst.setContainer('items', new LoroList());

  const badPartsCall = badItems.pushContainer(new LoroMap());
  badPartsCall.set('type', 'tool_call');
  badPartsCall.set('toolCallId', 'call_bad_parts');
  badPartsCall.set('toolName', 'lody_pa_say');
  badPartsCall.set('status', 'completed');
  badPartsCall.set('rawInput', { parts: ['ok'] });
  badPartsCall.set('_meta', {
    lody: {
      paSay: { spokeId: 'say_bad_1', parts: ['a', null, 'b'] },
    },
  });

  const badReplyCall = badItems.pushContainer(new LoroMap());
  badReplyCall.set('type', 'tool_call');
  badReplyCall.set('toolCallId', 'call_bad_reply');
  badReplyCall.set('toolName', 'lody_pa_say');
  badReplyCall.set('status', 'completed');
  badReplyCall.set('rawInput', { parts: ['ok-reply'] });
  badReplyCall.set('_meta', {
    lody: {
      paSay: {
        spokeId: 'say_bad_2',
        parts: ['ignored'],
        replyTo: 'x'.repeat(257),
      },
    },
  });
  badMetaDoc.commit();

  const badInc = projectSession(badMetaDoc, 'live');
  const badFull = projectSessionFull(badMetaDoc, 'live');
  assert.deepEqual(badInc.entries, badFull.entries);
  assert.deepEqual(badInc.entries[0].items[0].paSay.parts, ['ok']);
  assert.equal(badInc.entries[0].items[0].paSay.authoritative, false);
  assert.equal(badInc.entries[0].items[0].paSay.interactive, true);
  assert.deepEqual(badInc.entries[0].items[1].paSay.parts, ['ok-reply']);
  assert.equal(badInc.entries[0].items[1].paSay.authoritative, false);

  // B10 wakeup single-source parity
  assert.equal(
    classifyPaUserWakeup({
      id: 'u-origin-1',
      role: 'user',
      inputOrigin: 'agent',
      items: [{ type: 'text', text: 'hello' }],
    }),
    null,
  );
  assert.equal(
    classifyPaUserWakeup({
      id: 'u-origin-2',
      role: 'user',
      inputConfig: { _lodyInputOrigin: 'system' },
      items: [{ type: 'text', text: 'hello' }],
    }),
    null,
  );
  assert.equal(
    classifyPaUserWakeup({
      id: 'u-input-sched',
      role: 'user',
      inputConfig: { scheduleRun: { title: 'foo' } },
      items: [{ type: 'text', text: 'hello' }],
    }),
    null,
  );
  assert.deepEqual(
    classifyPaUserTurn({
      id: 'u-sched-no-title',
      role: 'user',
      scheduleRun: { name: 'abc' },
      items: [{ type: 'text', text: 'run' }],
    }),
    { kind: 'system_wake', label: '定时任务' },
  );
  assert.deepEqual(
    classifyPaUserTurn({
      id: 'u-unversioned-agent',
      role: 'user',
      author: { kind: 'agent', name: 'Worker' },
      items: [{ type: 'text', text: 'msg' }],
    }),
    { kind: 'system_wake', label: 'Agent 消息' },
  );
});

test('R3 B11 + B12 + B13: ineligible host veto, Roost PA history round-trip, and strict trimmed RPC contract schemas', async () => {
  // B11: sole known ineligible machine returns undefined and invokePaRpc throws PA_NO_ELIGIBLE_HOST
  assert.equal(
    resolvePaRpcTargetMachineId({
      meta: {
        machineIds: ['h'],
        machinePaHostEligible: { h: false },
      },
      presence: { state: 'live', onlineMachineIds: ['h'] },
      hebi8Pa: { hostMachineId: 'h' },
      preferredMachineId: 'h',
    }),
    undefined,
  );

  const handlers = new Map();
  registerPa(
    {
      state: {
        workspace: 'lw_ineligible',
        userId: 'local:u1',
        hebi8Pa: {
          v: 1,
          paSessionId: 'pa-1',
          hostMachineId: 'h',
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
        presence: { state: 'live', onlineMachineIds: ['h'] },
        catalogs: new Map([
          [
            'meta',
            {
              machineIds: ['h'],
              machinePaHostEligible: { h: false },
              machineLanHubHosting: { h: 'hub_only' },
              machineLanAgentCounts: { h: 0 },
            },
          ],
          [
            'h',
            {
              agentUsage: { h: { configs: [{ id: 'stale-cfg' }], quotas: [] } },
            },
          ],
        ]),
      },
      channel: {
        handle(name, fn) {
          handlers.set(name, fn);
        },
      },
      publish() {},
    },
    async () => ({ result: { ok: true } }),
  );

  await assert.rejects(
    () => handlers.get('paFlushHold')({}),
    /PA_NO_ELIGIBLE_HOST/,
  );

  // B12: Roost pending entry -> parseHistoryWrite -> projectSession (historyOverride) preserves PA fields
  const pendingRoost = buildPendingUserHistoryEntry({
    userId: 'local:u1',
    inputBlocks: [{ type: 'text', text: 'hello via roost' }],
    timestamp: '2025-12-11T10:05:00.000Z',
    status: 'pending',
    inputConfig: {
      prompt: 'hello via roost',
      paDelivery: 'holding',
      paReplyTo: { targetId: 'say_1', from: 'pa', quote: '  quoted  ' },
      _paImmediate: true,
    },
  });
  assert.ok(pendingRoost);
  const parsedRoostEntry = parseHistoryWrite(HistoryEntryWriteSchema, {
    ...pendingRoost,
    id: 'u-roost-1',
  });
  assert.equal(parsedRoostEntry.paDelivery, 'holding');
  assert.deepEqual(parsedRoostEntry.paReplyTo, {
    targetId: 'say_1',
    from: 'pa',
    quote: '  quoted  ',
  });
  assert.equal(parsedRoostEntry.inputConfig?._paImmediate, true);

  const roostProjected = projectSession(
    new LoroDoc(),
    'live',
    undefined,
    undefined,
    undefined,
    [parsedRoostEntry],
  );
  assert.equal(roostProjected.entries.length, 1);
  assert.equal(roostProjected.entries[0].paDelivery, 'holding');
  assert.deepEqual(roostProjected.entries[0].paReplyTo, {
    targetId: 'say_1',
    from: 'pa',
    quote: '  quoted  ',
  });

  // B13: strict trimmed RPC schemas reject whitespace-only strings, trim padded strings, and leave quote untrimmed
  assert.equal(
    PaReactParams.safeParse({
      turnId: 't',
      targetId: 'a',
      emoji: '   ',
      active: true,
    }).success,
    false,
  );
  assert.equal(
    PaReactParams.safeParse({
      turnId: '   ',
      targetId: 'a',
      emoji: '👍',
      active: true,
    }).success,
    false,
  );
  const trimmedReact = PaReactParams.parse({
    turnId: '  t1  ',
    targetId: '  say_1  ',
    quote: '  preserve outer quote spaces  ',
    emoji: ' 👍 ',
    active: true,
  });
  assert.deepEqual(trimmedReact, {
    turnId: 't1',
    targetId: 'say_1',
    quote: '  preserve outer quote spaces  ',
    emoji: '👍',
    active: true,
  });

  assert.equal(
    PaSwitchHostParams.safeParse({ targetMachineId: '   ' }).success,
    false,
  );
  assert.equal(
    PaSwitchHostParams.safeParse({ targetMachineId: 'm'.repeat(257) }).success,
    false,
  );
  assert.equal(
    PaEnsureParams.safeParse({ hostMachineId: '  ' }).success,
    false,
  );
  assert.equal(
    PaSettingsPatch.safeParse({ displayName: '   ' }).success,
    false,
  );
  assert.equal(
    PaSettingsPatch.safeParse({ displayName: 'd'.repeat(49) }).success,
    false,
  );
  assert.equal(
    PaSettingsPatch.safeParse({ quickReactions: ['  '] }).success,
    false,
  );
  assert.equal(
    PaReplyTo.safeParse({ targetId: '  ', from: 'pa', quote: 'hi' }).success,
    false,
  );
  assert.equal(
    PaUpdateSettingsParams.parse({
      patch: { displayName: '  Alpha  ', quickReactions: [' 👍 '] },
    }).patch.displayName,
    'Alpha',
  );
  assert.equal(
    PaLineExpandParams.safeParse({ nodeId: 'n'.repeat(65) }).success,
    false,
  );
  assert.equal(
    PaLinePinParams.safeParse({ nodeId: '', pinned: true }).success,
    false,
  );
  assert.equal(
    PaLineFoldParams.safeParse({ trigger: 'invalid' }).success,
    false,
  );
});

test('R3 F02 + F05 + F06 + F08 + F11: finalized item reference reuse, duplicate entry rev parity, deleted-duplicate convergence, delegation monotonic clamping, and mq item revs', () => {
  const doc = new LoroDoc();
  const history = doc.getList('history');
  const baseIso = '2025-12-11T10:00:00.000Z';
  const baseMs = Date.parse(baseIso);

  // Two assistant entries sharing raw id 'a' (F05), plus unchanged tool for F02 reference check
  const a0 = history.pushContainer(new LoroMap());
  a0.set('id', 'a');
  a0.set('role', 'assistant');
  a0.set('status', 'streaming');
  a0.set('finished', false);
  a0.set('timestamp', baseIso);
  const a0Items = a0.setContainer('items', new LoroList());
  const readTool = a0Items.pushContainer(new LoroMap());
  readTool.set('type', 'tool_call');
  readTool.set('toolCallId', 'tc-fixed');
  readTool.set('kind', 'read');
  readTool.set('title', 'Read config');
  readTool.set('status', 'completed');
  const say0Stream = a0Items.pushContainer(new LoroMap());
  say0Stream.set('type', 'tool_call');
  say0Stream.set('toolCallId', 'c');
  say0Stream.set('toolName', 'lody_pa_say');
  say0Stream.set('status', 'in_progress');
  say0Stream.set('rawInput', { parts: ['hi'] });

  const a1 = history.pushContainer(new LoroMap());
  a1.set('id', 'a');
  a1.set('role', 'assistant');
  a1.set('status', 'completed');
  a1.set('finished', true);
  a1.set('timestamp', baseIso);
  const a1Items = a1.setContainer('items', new LoroList());
  // Empty in-progress `c` @ +1s followed by authoritative `c` @ +5s must keep +5s (F06 variant)
  const emptyC = a1Items.pushContainer(new LoroMap());
  emptyC.set('type', 'tool_call');
  emptyC.set('toolCallId', 'c');
  emptyC.set('toolName', 'lody_pa_say');
  emptyC.set('status', 'in_progress');
  emptyC.set('recordedAtMs', baseMs + 1_000);
  const authC = a1Items.pushContainer(new LoroMap());
  authC.set('type', 'tool_call');
  authC.set('toolCallId', 'c');
  authC.set('toolName', 'lody_pa_say');
  authC.set('status', 'completed');
  authC.set('_meta', {
    lody: {
      paSay: { spokeId: 'say_a1', parts: ['from second entry'] },
      paSayTimestamp: '2025-12-11T10:00:05.000Z',
    },
  });

  // Third entry: delegation @ +5s followed by say @ +1s clamps say to +5s (F08)
  const a2 = history.pushContainer(new LoroMap());
  a2.set('id', 'a-order');
  a2.set('role', 'assistant');
  a2.set('status', 'completed');
  a2.set('finished', true);
  a2.set('timestamp', baseIso);
  const a2Items = a2.setContainer('items', new LoroList());
  const deleg = a2Items.pushContainer(new LoroMap());
  deleg.set('type', 'tool_call');
  deleg.set('toolCallId', 'd-5s');
  deleg.set('toolName', 'lody_session_chat');
  deleg.set('status', 'completed');
  deleg.set('recordedAtMs', baseMs + 5_000);
  deleg.set('rawOutput', { sessionId: 'child-1', reply: 'ok' });
  const sayAfterDeleg = a2Items.pushContainer(new LoroMap());
  sayAfterDeleg.set('type', 'tool_call');
  sayAfterDeleg.set('toolCallId', 's-1s');
  sayAfterDeleg.set('toolName', 'lody_pa_say');
  sayAfterDeleg.set('status', 'completed');
  sayAfterDeleg.set('_meta', {
    lody: {
      paSay: { spokeId: 'say_clamped', parts: ['after delegation'] },
      paSayTimestamp: '2025-12-11T10:00:01.000Z',
    },
  });

  // Queued message `mq` item rev check (F11)
  const mq = doc.getMovableList('mq');
  const q0 = mq.pushContainer(new LoroMap());
  q0.set('userTurnId', 'uq-1');
  q0.set('task', 'Task X');
  doc.commit();

  const p1 = projectSession(doc, 'live');
  const f1 = projectSessionFull(doc, 'live');
  assert.deepEqual(p1.entries, f1.entries);
  assert.equal(p1.entries[0].id, 'a');
  assert.equal(p1.entries[1].id, 'a#1');
  assert.equal(
    itemRev(doc, 'a', p1.entries[0].items[1].itemId),
    p1.entries[0].items[1].rev,
  );
  assert.equal(
    itemRev(doc, 'a#1', p1.entries[1].items[1].itemId),
    p1.entries[1].items[1].rev,
  );
  // F06 variant: empty in_progress @ +1s did NOT pollute authoritative @ +5s, nor did entry `a` pollute `a#1`
  assert.equal(p1.entries[1].items[1].paSay?.timestampMs, baseMs + 5_000);
  // F08: delegation recordedAtMs preserved and subsequent say clamped to +5s
  assert.equal(p1.entries[2].items[0].recordedAtMs, baseMs + 5_000);
  assert.equal(p1.entries[2].items[1].paSay?.timestampMs, baseMs + 5_000);
  // F11: queued entry item rev starts at 1 (never stuck at 0)
  const qEntry1 = p1.entries.find((e) => e.id === 'uq-1');
  assert.equal(qEntry1?.items[0]?.rev, 1);

  // Append authoritative duplicate `c` @ +3s on `a`, verify F02 reference reuse on `tc-fixed`, and edit `mq` task to Y
  const say0Auth = a0Items.pushContainer(new LoroMap());
  say0Auth.set('type', 'tool_call');
  say0Auth.set('toolCallId', 'c');
  say0Auth.set('toolName', 'lody_pa_say');
  say0Auth.set('status', 'completed');
  say0Auth.set('_meta', {
    lody: {
      paSay: { spokeId: 'say_a0', parts: ['hi settled'] },
      paSayTimestamp: '2025-12-11T10:00:03.000Z',
    },
  });
  q0.set('task', 'Task Y');
  doc.commit();

  const p2 = projectSession(doc, 'live');
  const f2 = projectSessionFull(doc, 'live');
  // F02: untouched tool item `tc-fixed` inside mutated entry `a` preserves strict reference equality
  assert.strictEqual(p2.entries[0].items[0], p1.entries[0].items[0]);
  assert.equal(p2.entries[0].items[1].paSay?.timestampMs, baseMs + 3_000);
  assert.deepEqual(p2.entries, f2.entries);
  const qEntry2 = p2.entries.find((e) => e.id === 'uq-1');
  assert.equal(qEntry2?.items[0]?.rev, 2);

  // F06: delete the authoritative duplicate `c` from `a`; incremental and full must stay 100% identical (+0s, rev 3)
  a0Items.delete(2, 1);
  doc.commit();

  const p3 = projectSession(doc, 'live');
  const f3 = projectSessionFull(doc, 'live');
  assert.equal(p3.entries[0].items[1].paSay?.timestampMs, baseMs);
  assert.equal(f3.entries[0].items[1].paSay?.timestampMs, baseMs);
  assert.equal(p3.entries[0].items[1].rev, f3.entries[0].items[1].rev);
  assert.equal(itemRev(doc, 'a', 'c'), p3.entries[0].items[1].rev);
  assert.deepEqual(p3.entries, f3.entries);
});

test('R3 F03 + F05: duplicate raw toolCallId with pending permission never leaks unapproved speech and respondPermission/itemDetail succeed on deduplicated entry & item IDs', async () => {
  const fixture = await openTestSession({
    resolveTarget: () => ({ backend: 'loro', machineId: 'mac-mini' }),
    seedServer(doc) {
      const history = doc.getList('history');
      // First entry with id 'a'
      const firstA = history.pushContainer(new LoroMap());
      firstA.set('id', 'a');
      firstA.set('role', 'assistant');
      firstA.set('status', 'completed');
      firstA.set('finished', true);
      firstA.set('timestamp', '2025-12-11T10:00:00.000Z');
      firstA.setContainer('items', new LoroList());

      // Second entry ALSO with raw id 'a' -> deduplicated to 'a#1'
      const secondA = history.pushContainer(new LoroMap());
      secondA.set('id', 'a');
      secondA.set('role', 'assistant');
      secondA.set('status', 'streaming');
      secondA.set('finished', false);
      secondA.set('timestamp', '2025-12-11T10:00:05.000Z');
      const items = secondA.setContainer('items', new LoroList());

      const streamCall = items.pushContainer(new LoroMap());
      streamCall.set('type', 'tool_call');
      streamCall.set('toolCallId', 'c');
      streamCall.set('toolName', 'lody_pa_say');
      streamCall.set('status', 'in_progress');
      streamCall.set('rawInput', { parts: ['initial'] });

      const pendingCall = items.pushContainer(new LoroMap());
      pendingCall.set('type', 'tool_call');
      pendingCall.set('toolCallId', 'c');
      pendingCall.set('toolName', 'lody_pa_say');
      pendingCall.set('status', 'pending');
      pendingCall.set('rawInput', { parts: ['unapproved'] });
      pendingCall.set('permissionRequest', {
        requestId: 'req-dup-c',
        options: [{ optionId: 'yes', name: 'Allow', kind: 'allow_once' }],
      });
    },
  });

  try {
    const latest = fixture.events.at(-1);
    assert.ok(latest);
    const dupEntry = latest.entries.find((e) => e.id === 'a#1');
    assert.ok(dupEntry, 'Expected deduplicated entry a#1');
    assert.equal(dupEntry.items.length, 2);
    const [firstItem, secondItem] = dupEntry.items;
    assert.equal(firstItem.itemId, 'c');
    assert.notEqual(secondItem.itemId, 'c');
    assert.ok(secondItem.itemId.startsWith('c#'));
    // Unapproved speech must be suppressed across ALL physical copies of raw toolCallId 'c'
    assert.equal(firstItem.paSay, undefined);
    assert.equal(secondItem.paSay, undefined);
    assert.equal(secondItem.permission?.pending, true);
    assert.equal(secondItem.permission?.requestId, 'req-dup-c');

    // itemDetail & respondPermission must resolve both deduplicated entryId 'a#1' and deduplicated itemId 'c#<loroId>'
    const detail = await fixture.runtime.itemDetail({
      sessionId: 's1',
      entryId: 'a#1',
      itemId: secondItem.itemId,
    });
    assert.equal(detail.itemId, secondItem.itemId);
    assert.equal(detail.rev, secondItem.rev);

    const permRes = await fixture.runtime.respondPermission({
      sessionId: 's1',
      entryId: 'a#1',
      itemId: secondItem.itemId,
      requestId: 'req-dup-c',
      optionId: 'yes',
    });
    assert.equal(permRes.state, 'accepted');

    // Once approved, outcome is persisted on physical item 1 and speech is unlocked
    const serverHistory = fixture.server.toJSON().history;
    assert.deepEqual(serverHistory[1].items[1].permissionRequest.outcome, {
      outcome: 'selected',
      optionId: 'yes',
    });
  } finally {
    await fixture.close();
  }
});

test('R3 F07 + F09.2 + F10 + S01: structured large/escaped PA & delegation payloads, trim-before-max, strict tool identity, and author brandId validation', () => {
  const doc = new LoroDoc();
  const history = doc.getList('history');
  const asst = history.pushContainer(new LoroMap());
  asst.set('id', 'a-bounds');
  asst.set('role', 'assistant');
  asst.set('status', 'completed');
  asst.set('finished', true);
  asst.set('timestamp', '2025-12-11T10:00:00.000Z');
  const items = asst.setContainer('items', new LoroList());

  // F07.1: 32 x 65,536 backslashes (> 4 MiB JSON serialized) in rawOutput
  const bigBackslash = items.pushContainer(new LoroMap());
  bigBackslash.set('type', 'tool_call');
  bigBackslash.set('toolCallId', 'c-backslash');
  bigBackslash.set('toolName', 'lody_pa_say');
  bigBackslash.set('status', 'completed');
  bigBackslash.set('rawOutput', {
    spokeId: 's_backslash',
    parts: Array(32).fill('\\'.repeat(65_536)),
  });

  // F07.1b: 12 x 65,536 control chars (> 4.7 MiB JSON serialized) in rawOutput
  const bigCtrl = items.pushContainer(new LoroMap());
  bigCtrl.set('type', 'tool_call');
  bigCtrl.set('toolCallId', 'c-ctrl');
  bigCtrl.set('toolName', 'lody_pa_say');
  bigCtrl.set('status', 'completed');
  bigCtrl.set('rawOutput', {
    spokeId: 's_ctrl',
    parts: Array(12).fill('\u0001'.repeat(65_536)),
  });

  // F07.2: leading spaces exceeding raw maxLen before `.trim()` on spokeId & replyTo, plus F10.3 `paSay: null`
  const padded = items.pushContainer(new LoroMap());
  padded.set('type', 'tool_call');
  padded.set('toolCallId', 'c-padded');
  padded.set('toolName', 'lody_pa_say');
  padded.set('status', 'completed');
  padded.set('rawOutput', {
    paSay: null,
    spokeId: `${' '.repeat(130)}s_trimmed`,
    parts: ['ok'],
    replyTo: `${' '.repeat(260)}u_trimmed`,
  });

  // F09.2: > 16 KiB delegation reply in rawOutput preserves delegation card in incremental projection
  const bigDeleg = items.pushContainer(new LoroMap());
  bigDeleg.set('type', 'tool_call');
  bigDeleg.set('toolCallId', 'd-large');
  bigDeleg.set('toolName', 'lody_session_chat');
  bigDeleg.set('status', 'completed');
  bigDeleg.set('rawOutput', {
    sessionId: 'child-large',
    reply: 'a'.repeat(17_000),
  });

  // F10.1: Bash tool with malformed `_meta.lody.paSay` and `rawInput.parts` must NOT produce fake speech
  const bashFakeMeta = items.pushContainer(new LoroMap());
  bashFakeMeta.set('type', 'tool_call');
  bashFakeMeta.set('toolCallId', 'c-bash');
  bashFakeMeta.set('toolName', 'Bash');
  bashFakeMeta.set('status', 'completed');
  bashFakeMeta.set('_meta', { lody: { paSay: { parts: ['wrong'] } } });
  bashFakeMeta.set('rawInput', { parts: ['bad'] });

  // F10.2: Uppercase Codex envelope `{ server: 'LODY', tool: 'LODY_PA_SAY' }` must NOT match
  const upperCodex = items.pushContainer(new LoroMap());
  upperCodex.set('type', 'tool_call');
  upperCodex.set('toolCallId', 'c-upper-codex');
  upperCodex.set('status', 'completed');
  upperCodex.set('rawInput', {
    server: 'LODY',
    tool: 'LODY_PA_SAY',
    arguments: { parts: ['hey'] },
  });

  doc.commit();

  const inc = projectSession(doc, 'live');
  const full = projectSessionFull(doc, 'live');
  assert.deepEqual(inc.entries, full.entries);

  const projectedItems = inc.entries[0].items;
  assert.equal(projectedItems[0].paSay?.spokeId, 's_backslash');
  assert.equal(projectedItems[0].paSay?.parts.length, 32);
  assert.equal(projectedItems[0].paSay?.parts[0].length, 65_536);

  assert.equal(projectedItems[1].paSay?.spokeId, 's_ctrl');
  assert.equal(projectedItems[1].paSay?.parts.length, 12);
  assert.equal(projectedItems[1].paSay?.parts[0].length, 65_536);

  assert.equal(projectedItems[2].paSay?.spokeId, 's_trimmed');
  assert.equal(projectedItems[2].paSay?.replyTo, 'u_trimmed');

  assert.equal(projectedItems[3].paDelegationCards?.length, 1);
  assert.equal(
    projectedItems[3].paDelegationCards?.[0]?.sessionId,
    'child-large',
  );
  assert.equal(
    projectedItems[3].paDelegationCards?.[0]?.detail?.length,
    17_000,
  );

  assert.equal(projectedItems[4].isPaSay, undefined);
  assert.equal(projectedItems[4].paSay, undefined);

  assert.equal(projectedItems[5].isPaSay, undefined);
  assert.equal(projectedItems[5].paSay, undefined);

  // F10.4: 6-level already-parsed `arguments` object wrapper unwraps cleanly
  assert.deepEqual(
    parseStreamingPaSayInput({
      arguments: {
        arguments: {
          arguments: {
            arguments: {
              arguments: {
                arguments: { parts: ['hi'] },
              },
            },
          },
        },
      },
    }),
    { parts: ['hi'] },
  );

  // S01: unknown `brandId` invalidates AgentMessageAuthor snapshot, falling back to generic Agent label
  assert.deepEqual(
    classifyPaUserTurn({
      id: 'u-bad-brand',
      role: 'user',
      author: {
        v: 1,
        kind: 'agent',
        sessionId: 'sess-src',
        turnId: 'turn-src',
        name: 'Worker',
        brandId: 'new-brand',
        role: { id: 'r1', revision: 1, name: 'dev', emoji: '🛠️' },
      },
      items: [
        { type: 'text', text: '[Lody] This message was sent by another agent' },
      ],
    }),
    { kind: 'system_wake', label: 'Agent 消息' },
  );
});

test('R3 G03 + G06 + G08: reject/cancelled/failed permission suppression, delegation dedup, strict pendingOutcomes scoping, and mixed Loro container approval routing', async () => {
  const fixture = await openTestSession({
    resolveTarget: () => ({ backend: 'loro', machineId: 'mac-mini' }),
    seedServer(doc) {
      const history = doc.getList('history');

      // Entry 0 (`a`): duplicate raw toolCallId `c` (say -> reject_once), `d` (delegation -> allow_once),
      // `c-cancel` (withdrawn/cancelled), and `c-fail` (streaming provisional followed by failed copy).
      const e0 = history.pushContainer(new LoroMap());
      e0.set('id', 'a');
      e0.set('role', 'assistant');
      e0.set('status', 'streaming');
      e0.set('finished', false);
      e0.set('timestamp', '2025-12-11T10:00:00.000Z');
      const items0 = e0.setContainer('items', new LoroList());

      const cStream = items0.pushContainer(new LoroMap());
      cStream.set('type', 'tool_call');
      cStream.set('toolCallId', 'c');
      cStream.set('toolName', 'lody_pa_say');
      cStream.set('status', 'in_progress');
      cStream.set('rawInput', { parts: ['initial'] });

      const cPerm = items0.pushContainer(new LoroMap());
      cPerm.set('type', 'tool_call');
      cPerm.set('toolCallId', 'c');
      cPerm.set('toolName', 'lody_pa_say');
      cPerm.set('status', 'pending');
      cPerm.set('rawInput', { parts: ['unapproved'] });
      cPerm.set('permissionRequest', {
        requestId: 'req-reject',
        options: [
          { optionId: 'yes', name: 'Allow', kind: 'allow_once' },
          { optionId: 'no', name: 'Reject', kind: 'reject_once' },
        ],
      });

      const dStream = items0.pushContainer(new LoroMap());
      dStream.set('type', 'tool_call');
      dStream.set('toolCallId', 'd');
      dStream.set('toolName', 'lody_session_chat');
      dStream.set('status', 'in_progress');
      dStream.set('rawInput', { sessionId: 'child-1', prompt: 'Check logs' });

      const dPerm = items0.pushContainer(new LoroMap());
      dPerm.set('type', 'tool_call');
      dPerm.set('toolCallId', 'd');
      dPerm.set('toolName', 'lody_session_chat');
      dPerm.set('status', 'completed');
      dPerm.set('rawInput', { sessionId: 'child-1', prompt: 'Check logs' });
      dPerm.set('rawOutput', { sessionId: 'child-1', reply: 'All green' });
      dPerm.set('permissionRequest', {
        requestId: 'req-deleg',
        options: [
          { optionId: 'yes', name: 'Allow', kind: 'allow_once' },
          { optionId: 'no', name: 'Reject', kind: 'reject_once' },
        ],
      });

      const cCancelled = items0.pushContainer(new LoroMap());
      cCancelled.set('type', 'tool_call');
      cCancelled.set('toolCallId', 'c-cancel');
      cCancelled.set('toolName', 'lody_pa_say');
      cCancelled.set('status', 'completed');
      cCancelled.set('rawInput', { parts: ['cancelled speech'] });
      cCancelled.set('permissionRequest', {
        requestId: 'req-cancelled',
        options: [{ optionId: 'yes', name: 'Allow', kind: 'allow_once' }],
        outcome: { outcome: 'cancelled' },
      });

      const cFail0 = items0.pushContainer(new LoroMap());
      cFail0.set('type', 'tool_call');
      cFail0.set('toolCallId', 'c-fail');
      cFail0.set('toolName', 'lody_pa_say');
      cFail0.set('status', 'in_progress');
      cFail0.set('rawInput', { parts: ['initial before fail'] });

      const cFail1 = items0.pushContainer(new LoroMap());
      cFail1.set('type', 'tool_call');
      cFail1.set('toolCallId', 'c-fail');
      cFail1.set('toolName', 'lody_pa_say');
      cFail1.set('status', 'failed');

      // Entry 1 (`a#1`): plain JS objects inside LoroList (`G08` form 1)
      const e1 = history.pushContainer(new LoroMap());
      e1.set('id', 'a');
      e1.set('role', 'assistant');
      e1.set('status', 'streaming');
      e1.set('finished', false);
      e1.set('timestamp', '2025-12-11T10:00:05.000Z');
      const items1 = e1.setContainer('items', new LoroList());
      items1.push({
        type: 'tool_call',
        toolCallId: 'c',
        toolName: 'Bash',
        status: 'in_progress',
      });
      items1.push({
        type: 'tool_call',
        toolCallId: 'c',
        toolName: 'Bash',
        status: 'pending',
        rawInput: { cmd: 'plain-list-obj' },
        permissionRequest: {
          requestId: 'req-plain-list',
          options: [{ optionId: 'yes', name: 'Allow', kind: 'allow_once' }],
        },
      });

      // Entry 2 (`a#2`): plain JS `items` array inside LoroMap (`G08` form 2)
      const e2 = history.pushContainer(new LoroMap());
      e2.set('id', 'a');
      e2.set('role', 'assistant');
      e2.set('status', 'streaming');
      e2.set('finished', false);
      e2.set('timestamp', '2025-12-11T10:00:10.000Z');
      e2.set('items', [
        {
          type: 'tool_call',
          toolCallId: 'c',
          toolName: 'Bash',
          status: 'in_progress',
        },
        {
          type: 'tool_call',
          toolCallId: 'c',
          toolName: 'Bash',
          status: 'pending',
          rawInput: { cmd: 'plain-array' },
          permissionRequest: {
            requestId: 'req-plain-array',
            options: [{ optionId: 'yes', name: 'Allow', kind: 'allow_once' }],
          },
        },
      ]);
    },
  });

  try {
    const initial = fixture.events.at(-1);
    assert.ok(initial);
    const e0Before = initial.entries.find((e) => e.id === 'a');
    assert.ok(e0Before);
    // Before approval: 0 paSay and 0 paDelegationCards across all blocked/cancelled/failed items
    for (const item of e0Before.items) {
      assert.equal(item.paSay, undefined, `Unexpected paSay on ${item.itemId}`);
      assert.equal(
        item.paDelegationCards,
        undefined,
        `Unexpected paDelegationCards on ${item.itemId}`,
      );
    }

    // Reject `c` via `reject_once` (`no`) and approve `d` via `allow_once` (`yes`)
    const cPermItem = e0Before.items.find(
      (i) => i.permission?.requestId === 'req-reject',
    );
    const dPermItem = e0Before.items.find(
      (i) => i.permission?.requestId === 'req-deleg',
    );
    assert.ok(cPermItem && dPermItem);

    const waitReject = fixture.nextEmit();
    const rejectRes = await fixture.runtime.respondPermission({
      sessionId: 's1',
      entryId: 'a',
      itemId: cPermItem.itemId,
      requestId: 'req-reject',
      optionId: 'no',
    });
    assert.equal(rejectRes.state, 'accepted');
    await waitReject;

    const waitAllow = fixture.nextEmit();
    const allowDelegRes = await fixture.runtime.respondPermission({
      sessionId: 's1',
      entryId: 'a',
      itemId: dPermItem.itemId,
      requestId: 'req-deleg',
      optionId: 'yes',
    });
    assert.equal(allowDelegRes.state, 'accepted');
    await waitAllow;

    const afterDecisions = fixture.events.at(-1);
    const e0After = afterDecisions.entries.find((e) => e.id === 'a');
    assert.ok(e0After);
    // G03: Rejected `c` STILL emits 0 paSay across ALL physical copies!
    for (const item of e0After.items.filter(
      (i) => i.itemId === 'c' || i.itemId.startsWith('c#'),
    )) {
      assert.equal(item.paSay, undefined);
    }
    // G03: Approved duplicate `d` emits exactly 1 merged delegation card across both physical copies!
    const allDelegCards = e0After.items.flatMap(
      (i) => i.paDelegationCards ?? [],
    );
    assert.equal(allDelegCards.length, 1);
    assert.equal(allDelegCards[0].sessionId, 'child-1');
    assert.equal(allDelegCards[0].detail, 'All green');

    // G08: Both mixed Loro storage forms (`a#1` plain object in LoroList & `a#2` plain array in LoroMap)
    // support `itemDetail` and `respondPermission` without returning `item_not_found` or `stale`.
    for (const [entryId, reqId] of [
      ['a#1', 'req-plain-list'],
      ['a#2', 'req-plain-array'],
    ]) {
      const targetEntry = afterDecisions.entries.find((e) => e.id === entryId);
      assert.ok(targetEntry);
      const targetPerm = targetEntry.items.find(
        (i) => i.permission?.requestId === reqId,
      );
      assert.ok(targetPerm && targetPerm.permission?.pending === true);
      const det = await fixture.runtime.itemDetail({
        sessionId: 's1',
        entryId,
        itemId: targetPerm.itemId,
      });
      assert.equal(det.itemId, targetPerm.itemId);
      assert.equal(det.rev, targetPerm.rev);
      const waitMixed = fixture.nextEmit();
      const ans = await fixture.runtime.respondPermission({
        sessionId: 's1',
        entryId,
        itemId: targetPerm.itemId,
        requestId: reqId,
        optionId: 'yes',
      });
      assert.equal(ans.state, 'accepted');
      await waitMixed;
      const settledMixed = fixture.events
        .at(-1)
        .entries.find((e) => e.id === entryId);
      const settledPerm = settledMixed.items.find(
        (i) => i.permission?.requestId === reqId,
      );
      assert.equal(settledPerm?.permission?.pending, false);
    }
  } finally {
    await fixture.close();
  }

  // G06: `pendingOutcomes` targeting `a/c/req` must NEVER pollute `a#1/c/req` or `a/c#<dup>/req`.
  const docG06 = new LoroDoc();
  const h06 = docG06.getList('history');
  for (let idx = 0; idx < 2; idx += 1) {
    const entry = h06.pushContainer(new LoroMap());
    entry.set('id', 'a');
    entry.set('role', 'assistant');
    entry.set('status', 'completed');
    entry.set('finished', true);
    const list = entry.setContainer('items', new LoroList());
    for (let k = 0; k < 2; k += 1) {
      const tc = list.pushContainer(new LoroMap());
      tc.set('type', 'tool_call');
      tc.set('toolCallId', 'c');
      tc.set('toolName', 'Bash');
      tc.set('status', 'completed');
      tc.set('permissionRequest', {
        requestId: 'req',
        options: [{ optionId: 'yes', name: 'Allow', kind: 'allow_once' }],
        outcome: { outcome: 'selected', optionId: 'yes' },
      });
    }
  }
  docG06.commit();
  const pendingMap = new Map([
    ['a/c/req', { outcome: 'selected', optionId: 'yes' }],
  ]);
  const inc06 = projectSession(docG06, 'live', undefined, pendingMap);
  const full06 = projectSessionFull(docG06, 'live', undefined, pendingMap);
  assert.deepEqual(inc06.entries, full06.entries);
  assert.equal(inc06.entries[0].items[0].permission?.pending, true);
  assert.equal(inc06.entries[0].items[1].permission?.pending, false);
  assert.equal(inc06.entries[1].items[0].permission?.pending, false);
  assert.equal(inc06.entries[1].items[1].permission?.pending, false);
});

test('R3 G05 + G07 + G09: post-projection duplicate entry append + subagentRun stability, slash ID isolation, and Roost rawOutput-only detail rev bump', () => {
  // G05: Project `a` FIRST, THEN append duplicate raw entry `a` (`a#1`), plus `subagent_task` runs.
  const doc = new LoroDoc();
  const history = doc.getList('history');

  const makeEntryWithToolAndRun = (bodyLabel) => {
    const entry = history.pushContainer(new LoroMap());
    entry.set('id', 'a');
    entry.set('role', 'assistant');
    entry.set('status', 'completed');
    entry.set('finished', true);
    const items = entry.setContainer('items', new LoroList());

    const tc = items.pushContainer(new LoroMap());
    tc.set('type', 'tool_call');
    tc.set('toolCallId', 'c');
    tc.set('toolName', 'Read');
    tc.set('status', 'completed');
    tc.set('rawOutput', { body: bodyLabel });

    const sub = items.pushContainer(new LoroMap());
    sub.set('type', 'subagent_task');
    sub.set('taskId', `task-${bodyLabel}`);
    sub.set('status', 'completed');
    const run = sub.setContainer('run', new LoroMap());
    run.set('sessionId', `sub-${bodyLabel}`);
    run.set('snapshot', { state: 'completed' });
    const runItems = run.setContainer('items', new LoroList());
    const childTc = runItems.pushContainer(new LoroMap());
    childTc.set('type', 'tool_call');
    childTc.set('toolCallId', 'c');
    childTc.set('toolName', 'Read');
    childTc.set('status', 'completed');
    childTc.set('rawOutput', { childBody: bodyLabel });
    return { entry, items, tc, sub, childTc };
  };

  const first = makeEntryWithToolAndRun('first');
  doc.commit();

  const p1 = projectSession(doc, 'live');
  const f1 = projectSessionFull(doc, 'live');
  assert.deepEqual(p1.entries, f1.entries);
  assert.equal(p1.entries[0].items[0].rev, 1);
  assert.equal(itemRev(doc, 'a', 'c'), 1);

  // Now append second entry with raw ID 'a' -> becomes 'a#1'
  const second = makeEntryWithToolAndRun('second');
  doc.commit();

  const p2 = projectSession(doc, 'live');
  const f2 = projectSessionFull(doc, 'live');
  assert.deepEqual(p2.entries, f2.entries);
  assert.equal(p2.entries[0].items[0].rev, 1);
  assert.equal(f2.entries[0].items[0].rev, 1);
  assert.equal(itemRev(doc, 'a', 'c'), 1);
  assert.equal(p2.entries[1].items[0].rev, 1);
  assert.equal(itemRev(doc, 'a#1', 'c'), 1);

  // Calling `subagentRun` and `projectSessionFull` repeatedly without edits must NEVER advance revs!
  const subId0 = p2.entries[0].items[1].itemId;
  const subId1 = p2.entries[1].items[1].itemId;
  const subRev0Before = itemRev(doc, 'a', subId0);
  const subRev1Before = itemRev(doc, 'a#1', subId1);
  const run0Read1 = subagentRun(doc, 'a', subId0, first.sub);
  const run1Read1 = subagentRun(doc, 'a#1', subId1, second.sub);
  assert.equal(itemRev(doc, 'a', subId0), subRev0Before);
  assert.equal(itemRev(doc, 'a#1', subId1), subRev1Before);
  const p2Repeat = projectSession(doc, 'live');
  const f2Repeat = projectSessionFull(doc, 'live');
  assert.deepEqual(p2Repeat.entries, f2Repeat.entries);
  assert.deepEqual(p2Repeat.entries, p2.entries);
  const run0Read2 = subagentRun(doc, 'a', subId0, first.sub);
  const run1Read2 = subagentRun(doc, 'a#1', subId1, second.sub);
  assert.deepEqual(run0Read2, run0Read1);
  assert.deepEqual(run1Read2, run1Read1);

  // Mutating `second.childTc` rawOutput bumps ONLY `a#1`'s subagent run, leaving `a` at rev 1
  second.childTc.set('rawOutput', { childBody: 'second-updated' });
  doc.commit();
  const p3 = projectSession(doc, 'live');
  const f3 = projectSessionFull(doc, 'live');
  assert.deepEqual(p3.entries, f3.entries);
  assert.equal(p3.entries[0].items[0].rev, 1);
  assert.equal(p3.entries[0].items[1].rev, subRev0Before);
  assert.equal(p3.entries[1].items[1].rev, subRev1Before + 1);
  assert.equal(itemRev(doc, 'a#1', subId1), subRev1Before + 1);

  // G07: `(entryId: 'a', itemId: 'b/c')` vs `(entryId: 'a/b', itemId: 'c')` never collide in `revs` / `finalizedItems`
  const slashDoc = new LoroDoc();
  const slashHist = slashDoc.getList('history');
  for (const [eId, tcId, outVal] of [
    ['a', 'b/c', 'one'],
    ['a/b', 'c', 'two'],
  ]) {
    const e = slashHist.pushContainer(new LoroMap());
    e.set('id', eId);
    e.set('role', 'assistant');
    e.set('status', 'completed');
    e.set('finished', true);
    const list = e.setContainer('items', new LoroList());
    const tc = list.pushContainer(new LoroMap());
    tc.set('type', 'tool_call');
    tc.set('toolCallId', tcId);
    tc.set('toolName', 'Read');
    tc.set('status', 'completed');
    tc.set('rawOutput', { outVal });
  }
  slashDoc.commit();
  const slashInc = projectSession(slashDoc, 'live');
  const slashFull = projectSessionFull(slashDoc, 'live');
  assert.deepEqual(slashInc.entries, slashFull.entries);
  assert.equal(slashInc.entries[0].items[0].rev, 1);
  assert.equal(slashInc.entries[1].items[0].rev, 1);
  assert.equal(itemRev(slashDoc, 'a', 'b/c'), 1);
  assert.equal(itemRev(slashDoc, 'a/b', 'c'), 1);

  // G09: Roost (`historyOverride`) `rawOutput`-only streaming update increments item.rev, entry.rev, and itemRev
  // while keeping untouched sibling items strictly reference-equal (`===`).
  const roostDoc = new LoroDoc();
  const roostTurnV1 = [
    {
      id: 'r-turn-1',
      role: 'assistant',
      status: 'streaming',
      finished: false,
      timestamp: '2025-12-11T10:00:00.000Z',
      items: [
        {
          type: 'tool_call',
          toolCallId: 'read',
          toolName: 'Read',
          status: 'in_progress',
          rawOutput: { body: 'first' },
        },
        {
          type: 'tool_call',
          toolCallId: 'untouched',
          toolName: 'Read',
          status: 'completed',
          rawOutput: { body: 'stable' },
        },
      ],
    },
  ];
  const r1 = projectSession(
    roostDoc,
    'live',
    undefined,
    undefined,
    undefined,
    roostTurnV1,
  );
  assert.equal(r1.entries[0].rev, 1);
  assert.equal(r1.entries[0].items[0].rev, 1);
  assert.equal(r1.entries[0].items[1].rev, 1);
  assert.equal(itemRev(roostDoc, 'r-turn-1', 'read'), 1);

  const roostTurnV2 = [
    {
      ...roostTurnV1[0],
      items: [
        {
          ...roostTurnV1[0].items[0],
          rawOutput: { body: 'first-update' },
        },
        roostTurnV1[0].items[1],
      ],
    },
  ];
  const r2 = projectSession(
    roostDoc,
    'live',
    undefined,
    undefined,
    undefined,
    roostTurnV2,
  );
  const r2Full = projectSessionFull(
    roostDoc,
    'live',
    undefined,
    undefined,
    undefined,
    roostTurnV2,
  );
  assert.deepEqual(r2.entries, r2Full.entries);
  assert.equal(r2.entries[0].rev, 2);
  assert.equal(r2.entries[0].items[0].rev, 2);
  assert.equal(itemRev(roostDoc, 'r-turn-1', 'read'), 2);
  assert.strictEqual(r2.entries[0].items[1], r1.entries[0].items[1]);
  assert.equal(r2.entries[0].items[1].rev, 1);
});

test('R3 G10 + G11 + G12 + G13 + G14 + G15: multi-record timestamp attribution, Unicode code-point limits, unbounded rawInput & 65-layer wrappers, delegation fidelity, conflicting Codex envelopes, and goal summary', () => {
  const baseIso = '2025-12-11T10:00:00.000Z';
  const baseMs = Date.parse(baseIso);
  const doc = new LoroDoc();
  const history = doc.getList('history');

  // G10 Variant 1: provisional `c` (no timestamp) + authoritative `c` (`recordedAtMs: +1s`, `paSayTimestamp: +5s`) -> `+5s`
  const eVar1 = history.pushContainer(new LoroMap());
  eVar1.set('id', 'a-g10-1');
  eVar1.set('role', 'assistant');
  eVar1.set('status', 'completed');
  eVar1.set('finished', true);
  eVar1.set('timestamp', baseIso);
  const itemsVar1 = eVar1.setContainer('items', new LoroList());
  const v1a = itemsVar1.pushContainer(new LoroMap());
  v1a.set('type', 'tool_call');
  v1a.set('toolCallId', 'c');
  v1a.set('toolName', 'lody_pa_say');
  v1a.set('status', 'in_progress');
  v1a.set('rawInput', { parts: ['hello'] });
  const v1b = itemsVar1.pushContainer(new LoroMap());
  v1b.set('type', 'tool_call');
  v1b.set('toolCallId', 'c');
  v1b.set('toolName', 'lody_pa_say');
  v1b.set('status', 'completed');
  v1b.set('recordedAtMs', baseMs + 1_000);
  v1b.set('_meta', {
    lody: {
      paSayTimestamp: '2025-12-11T10:00:05.000Z',
      paSay: { spokeId: 's_v1', parts: ['hello'] },
    },
  });

  // G10 Variant 2: provisional `c` (no timestamp) + synthetic `pa_say_s_v2` (`recordedAtMs: +1s`, `paSayTimestamp: +5s`) -> `+5s`
  const eVar2 = history.pushContainer(new LoroMap());
  eVar2.set('id', 'a-g10-2');
  eVar2.set('role', 'assistant');
  eVar2.set('status', 'completed');
  eVar2.set('finished', true);
  eVar2.set('timestamp', baseIso);
  const itemsVar2 = eVar2.setContainer('items', new LoroList());
  const v2a = itemsVar2.pushContainer(new LoroMap());
  v2a.set('type', 'tool_call');
  v2a.set('toolCallId', 'c');
  v2a.set('toolName', 'lody_pa_say');
  v2a.set('status', 'in_progress');
  v2a.set('rawInput', { parts: ['hello'] });
  const v2b = itemsVar2.pushContainer(new LoroMap());
  v2b.set('type', 'tool_call');
  v2b.set('toolCallId', 'pa_say_s_v2');
  v2b.set('toolName', 'lody_pa_say');
  v2b.set('status', 'completed');
  v2b.set('recordedAtMs', baseMs + 1_000);
  v2b.set('_meta', {
    lody: {
      paSayTimestamp: '2025-12-11T10:00:05.000Z',
      paSay: { spokeId: 's_v2', parts: ['hello'] },
    },
  });

  // G10 Variant 3: provisional `c` (no timestamp) + duplicate `c` (`recordedAtMs: +5s`, NO authoritative timestamp) -> round baseline `baseMs`
  const eVar3 = history.pushContainer(new LoroMap());
  eVar3.set('id', 'a-g10-3');
  eVar3.set('role', 'assistant');
  eVar3.set('status', 'completed');
  eVar3.set('finished', true);
  eVar3.set('timestamp', baseIso);
  const itemsVar3 = eVar3.setContainer('items', new LoroList());
  const v3a = itemsVar3.pushContainer(new LoroMap());
  v3a.set('type', 'tool_call');
  v3a.set('toolCallId', 'c');
  v3a.set('toolName', 'lody_pa_say');
  v3a.set('status', 'in_progress');
  v3a.set('rawInput', { parts: ['hello'] });
  const v3b = itemsVar3.pushContainer(new LoroMap());
  v3b.set('type', 'tool_call');
  v3b.set('toolCallId', 'c');
  v3b.set('toolName', 'lody_pa_say');
  v3b.set('status', 'completed');
  v3b.set('recordedAtMs', baseMs + 5_000);
  v3b.set('rawInput', { parts: ['hello'] });

  // G11 + G12 + G13 + G14 + G15 combined entry
  const eEdge = history.pushContainer(new LoroMap());
  eEdge.set('id', 'a-edges');
  eEdge.set('role', 'assistant');
  eEdge.set('status', 'completed');
  eEdge.set('finished', true);
  eEdge.set('timestamp', baseIso);
  const edgeItems = eEdge.setContainer('items', new LoroList());

  // G11 A1: 65,536 Unicode code points (`'x'.repeat(65535) + '🙂'`, UTF-16 length 65,537)
  const emojiBoundaryPart = `${'x'.repeat(65_535)}🙂`;
  const g11A1 = edgeItems.pushContainer(new LoroMap());
  g11A1.set('type', 'tool_call');
  g11A1.set('toolCallId', 'c-g11-a1');
  g11A1.set('toolName', 'lody_pa_say');
  g11A1.set('status', 'completed');
  g11A1.set('_meta', {
    lody: {
      paSay: { spokeId: 's_g11_a1', parts: [emojiBoundaryPart] },
    },
  });

  // G11 A2: 32,769 emojis (`'🙂'.repeat(32769)`, UTF-16 length 65,538, <= 65,536 code points)
  const manyEmojisPart = '🙂'.repeat(32_769);
  const g11A2 = edgeItems.pushContainer(new LoroMap());
  g11A2.set('type', 'tool_call');
  g11A2.set('toolCallId', 'c-g11-a2');
  g11A2.set('toolName', 'lody_pa_say');
  g11A2.set('status', 'completed');
  g11A2.set('rawOutput', {
    spokeId: 's_g11_a2',
    parts: [manyEmojisPart],
  });

  // G12: 70,000-char single part & 34 parts in historical `rawInput`, plus 65-layer parsed `arguments` wrapper
  const g12Long = edgeItems.pushContainer(new LoroMap());
  g12Long.set('type', 'tool_call');
  g12Long.set('toolCallId', 'c-g12-70k');
  g12Long.set('toolName', 'lody_pa_say');
  g12Long.set('status', 'completed');
  g12Long.set('rawInput', { parts: ['a'.repeat(70_000)] });

  const g12ManyParts = edgeItems.pushContainer(new LoroMap());
  g12ManyParts.set('type', 'tool_call');
  g12ManyParts.set('toolCallId', 'c-g12-34');
  g12ManyParts.set('toolName', 'lody_pa_say');
  g12ManyParts.set('status', 'completed');
  g12ManyParts.set('rawInput', {
    parts: Array.from({ length: 34 }, (_, idx) => `p-${idx}`),
  });

  let deepWrapped = { parts: ['hi-65'] };
  for (let d = 0; d < 65; d += 1) {
    deepWrapped = { arguments: deepWrapped };
  }
  const g12Deep = edgeItems.pushContainer(new LoroMap());
  g12Deep.set('type', 'tool_call');
  g12Deep.set('toolCallId', 'c-g12-deep');
  g12Deep.set('toolName', 'lody_pa_say');
  g12Deep.set('status', 'completed');
  g12Deep.set('rawInput', deepWrapped);

  // G13: 65 delegation items, 1,100-char title, and untrimmed `status: ' failed '` on completed tool
  const longDelegTitle = 'T'.repeat(1_100);
  const g13Deleg = edgeItems.pushContainer(new LoroMap());
  g13Deleg.set('type', 'tool_call');
  g13Deleg.set('toolCallId', 'd-g13');
  g13Deleg.set('toolName', 'lody_session_create');
  g13Deleg.set('status', 'completed');
  g13Deleg.set('rawOutput', {
    items: Array.from({ length: 65 }, (_, idx) => ({
      sessionId: `child-${idx}`,
      title: idx === 0 ? longDelegTitle : `Worker ${idx}`,
      status: idx === 0 ? ' failed ' : 'succeeded',
    })),
  });

  // G14 A: foreign server Codex envelope with conflicting `toolName: 'lody_pa_say'`
  const g14Foreign = edgeItems.pushContainer(new LoroMap());
  g14Foreign.set('type', 'tool_call');
  g14Foreign.set('toolCallId', 'c-g14-foreign');
  g14Foreign.set('toolName', 'lody_pa_say');
  g14Foreign.set('status', 'completed');
  g14Foreign.set('rawInput', {
    server: 'other',
    tool: 'lody_pa_say',
    arguments: { parts: ['wrong'] },
  });

  // G14 B: `kind: 'switch_mode'` combined with `toolName: 'lody_pa_say'`
  const g14Switch = edgeItems.pushContainer(new LoroMap());
  g14Switch.set('type', 'tool_call');
  g14Switch.set('toolCallId', 'c-g14-switch');
  g14Switch.set('kind', 'switch_mode');
  g14Switch.set('toolName', 'lody_pa_say');
  g14Switch.set('status', 'completed');
  g14Switch.set('rawInput', { parts: ['ok-switch'] });

  // G15: `goal` item retains objective/title/status
  const g15Goal = edgeItems.pushContainer(new LoroMap());
  g15Goal.set('type', 'goal');
  g15Goal.set('threadId', 'thread-1');
  g15Goal.set('objective', 'do it');
  g15Goal.set('status', 'active');

  doc.commit();

  const inc = projectSession(doc, 'live');
  const full = projectSessionFull(doc, 'live');
  assert.deepEqual(inc.entries, full.entries);

  // Verify G10 timestamps match desktop `collectPaAssistantTimelineUnits`
  assert.equal(inc.entries[0].items[0].paSay?.timestampMs, baseMs + 5_000);
  assert.equal(inc.entries[1].items[0].paSay?.timestampMs, baseMs + 5_000);
  assert.equal(inc.entries[2].items[0].paSay?.timestampMs, baseMs);

  const projectedEdge = inc.entries[3].items;
  // G11 A1 & A2
  assert.equal(projectedEdge[0].paSay?.parts[0], emojiBoundaryPart);
  assert.equal(projectedEdge[0].paSay?.parts[0].isWellFormed(), true);
  assert.equal(projectedEdge[1].paSay?.parts[0], manyEmojisPart);
  assert.equal(projectedEdge[1].paSay?.parts[0].isWellFormed(), true);

  // G12
  assert.equal(projectedEdge[2].paSay?.parts[0].length, 70_000);
  assert.equal(projectedEdge[3].paSay?.parts.length, 34);
  assert.deepEqual(projectedEdge[4].paSay?.parts, ['hi-65']);

  // G13
  assert.equal(projectedEdge[5].paDelegationCards?.length, 65);
  assert.equal(projectedEdge[5].paDelegationCards?.[0]?.title, longDelegTitle);
  assert.equal(projectedEdge[5].paDelegationCards?.[0]?.status, 'succeeded');
  assert.equal(projectedEdge[5].paDelegationCards?.[64]?.sessionId, 'child-64');

  // G14 A & B
  assert.equal(projectedEdge[6].isPaSay, undefined);
  assert.equal(projectedEdge[6].paSay, undefined);
  assert.equal(projectedEdge[6].rev, 1);
  assert.equal(itemRev(doc, 'a-edges', 'c-g14-foreign'), 1);
  assert.equal(projectedEdge[7].isPaSay, true);
  assert.deepEqual(projectedEdge[7].paSay?.parts, ['ok-switch']);

  // G15
  assert.equal(projectedEdge[8].type, 'goal');
  assert.equal(projectedEdge[8].objective, 'do it');
  assert.equal(projectedEdge[8].title, 'do it');
  assert.equal(projectedEdge[8].status, 'active');

  // G11 C & D: quote Unicode code-point slicing, 17-emoji reaction, and 129-emoji human author name
  const emojiQuote = `${'x'.repeat(999)}🙂`;
  const replyNormalized = normalizePaReplyTo({
    targetId: 'u-1',
    from: 'user',
    quote: emojiQuote,
  });
  assert.equal(replyNormalized?.quote, emojiQuote);
  assert.equal(replyNormalized?.quote.isWellFormed(), true);

  const emoji17 = '🙂'.repeat(17);
  assert.deepEqual(normalizePaReactions({ 'u-1': [emoji17] }), {
    'u-1': [emoji17],
  });

  const humanAuthor129 = {
    v: 1,
    kind: 'human',
    userId: 'user-emoji',
    name: '🙂'.repeat(129),
  };
  assert.equal(
    classifyPaUserWakeup({
      id: 'u-human-emoji',
      role: 'user',
      author: humanAuthor129,
      items: [
        { type: 'text', text: '[Lody] This message was sent by another agent' },
      ],
    }),
    null,
  );
  assert.deepEqual(
    classifyPaUserTurn({
      id: 'u-human-emoji',
      role: 'user',
      author: humanAuthor129,
      items: [
        { type: 'text', text: '[Lody] This message was sent by another agent' },
      ],
    }),
    { kind: 'human' },
  );
});

test('R3 H01 + H02: mixed Loro storage permission retry never overwrites sibling decisions or duplicates entries, and plain list tool itemId remains stable across approval', async () => {
  let blockSessionAppend = false;
  let dropSessionAck = false;
  const fixture = await openTestSession({
    resolveTarget: () => ({ backend: 'loro', machineId: 'mac-mini' }),
    failAppend: (url) => blockSessionAppend && !url.includes(':rpc:'),
    loseAck: (url) => dropSessionAck && !url.includes(':rpc:'),
    seedServer(doc) {
      const history = doc.getList('history');
      const makePermItem = (toolCallId, requestId) => ({
        type: 'tool_call',
        toolCallId,
        toolName: 'Bash',
        status: 'pending',
        rawInput: { cmd: `echo ${requestId}` },
        rawOutput: { detailFor: requestId },
        permissionRequest: {
          requestId,
          options: [{ optionId: 'yes', name: 'Allow', kind: 'allow_once' }],
        },
      });

      // 1. Standard LoroMap tools in LoroList
      const eMap = history.pushContainer(new LoroMap());
      eMap.set('id', 'e-loromap');
      eMap.set('role', 'assistant');
      eMap.set('status', 'streaming');
      eMap.set('finished', false);
      const listMap = eMap.setContainer('items', new LoroList());
      for (const [cid, rid] of [
        ['A', 'req-map-a'],
        ['B', 'req-map-b'],
      ]) {
        const m = listMap.pushContainer(new LoroMap());
        m.set('type', 'tool_call');
        m.set('toolCallId', cid);
        m.set('toolName', 'Bash');
        m.set('status', 'pending');
        m.set('rawOutput', { detailFor: rid });
        m.set('permissionRequest', {
          requestId: rid,
          options: [{ optionId: 'yes', name: 'Allow', kind: 'allow_once' }],
        });
      }

      // 2. Plain JSON tools in LoroList (with duplicate toolCallId 'A' at index 1 to also verify H02!)
      const ePlainList = history.pushContainer(new LoroMap());
      ePlainList.set('id', 'e-plain-list');
      ePlainList.set('role', 'assistant');
      ePlainList.set('status', 'streaming');
      ePlainList.set('finished', false);
      const listPlain = ePlainList.setContainer('items', new LoroList());
      listPlain.push({
        type: 'tool_call',
        toolCallId: 'A',
        toolName: 'Bash',
        status: 'completed',
        rawOutput: { detailFor: 'first-A' },
      });
      listPlain.push(makePermItem('A', 'req-plist-a'));
      listPlain.push(makePermItem('B', 'req-plist-b'));

      // 3. Plain JSON `items` array inside LoroMap
      const ePlainArr = history.pushContainer(new LoroMap());
      ePlainArr.set('id', 'e-plain-arr');
      ePlainArr.set('role', 'assistant');
      ePlainArr.set('status', 'streaming');
      ePlainArr.set('finished', false);
      ePlainArr.set('items', [
        makePermItem('A', 'req-parr-a'),
        makePermItem('B', 'req-parr-b'),
      ]);

      // 4. Plain JSON entry inside `history` LoroList (explicit fail retry)
      history.push({
        id: 'e-plain-entry',
        role: 'assistant',
        status: 'streaming',
        finished: false,
        items: [
          makePermItem('A', 'req-pentry-a'),
          makePermItem('B', 'req-pentry-b'),
        ],
      });

      // 5. Plain JSON entry inside `history` LoroList (lost-ACK on A -> B -> retry A)
      history.push({
        id: 'e-plain-lostack',
        role: 'assistant',
        status: 'streaming',
        finished: false,
        items: [
          makePermItem('A', 'req-lost-a'),
          makePermItem('B', 'req-lost-b'),
        ],
      });
    },
  });

  try {
    const initial = fixture.events.at(-1);
    assert.equal(initial.entries.length, 5);

    const cases = [
      ['e-loromap', 'req-map-a', 'req-map-b'],
      ['e-plain-list', 'req-plist-a', 'req-plist-b'],
      ['e-plain-arr', 'req-parr-a', 'req-parr-b'],
      ['e-plain-entry', 'req-pentry-a', 'req-pentry-b'],
    ];

    for (const [entryId, reqA, reqB] of cases) {
      const entryBefore = fixture.events
        .at(-1)
        .entries.find((e) => e.id === entryId);
      assert.ok(entryBefore, `missing ${entryId}`);
      const itemABefore = entryBefore.items.find(
        (i) => i.permission?.requestId === reqA,
      );
      const itemBBefore = entryBefore.items.find(
        (i) => i.permission?.requestId === reqB,
      );
      assert.ok(itemABefore && itemBBefore);
      const originalItemAId = itemABefore.itemId;
      const originalItemBId = itemBBefore.itemId;

      // Step 1: Approve A while append explicitly fails -> upload_failed
      blockSessionAppend = true;
      await assert.rejects(
        fixture.runtime.respondPermission({
          sessionId: 's1',
          entryId,
          itemId: originalItemAId,
          requestId: reqA,
          optionId: 'yes',
        }),
        /upload_failed/,
      );

      // Step 2: Restore upload, approve B -> accepted
      blockSessionAppend = false;
      const waitB = fixture.nextEmit();
      const resB = await fixture.runtime.respondPermission({
        sessionId: 's1',
        entryId,
        itemId: originalItemBId,
        requestId: reqB,
        optionId: 'yes',
      });
      assert.deepEqual(resB, { state: 'accepted' });
      await waitB;

      // Step 3: Retry A using its original pre-approval itemId -> accepted
      const waitA = fixture.nextEmit();
      const resA = await fixture.runtime.respondPermission({
        sessionId: 's1',
        entryId,
        itemId: originalItemAId,
        requestId: reqA,
        optionId: 'yes',
      });
      assert.deepEqual(resA, { state: 'accepted' });
      await waitA;

      // Step 4 (H02): Post-approval projected itemId is unchanged and `itemDetail` with original ID succeeds!
      const entryAfter = fixture.events
        .at(-1)
        .entries.find((e) => e.id === entryId);
      assert.ok(entryAfter);
      const itemAAfter = entryAfter.items.find(
        (i) => i.permission?.requestId === reqA,
      );
      const itemBAfter = entryAfter.items.find(
        (i) => i.permission?.requestId === reqB,
      );
      assert.equal(itemAAfter?.itemId, originalItemAId);
      assert.equal(itemBAfter?.itemId, originalItemBId);
      assert.equal(itemAAfter?.permission?.pending, false);
      assert.equal(itemAAfter?.permission?.chosenOptionId, 'yes');
      assert.equal(itemBAfter?.permission?.pending, false);
      assert.equal(itemBAfter?.permission?.chosenOptionId, 'yes');

      const detailA = await fixture.runtime.itemDetail({
        sessionId: 's1',
        entryId,
        itemId: originalItemAId,
      });
      assert.deepEqual(detailA.rawOutput, { detailFor: reqA });
      assert.equal(detailA.outcome?.optionId, 'yes');
    }

    // Verify lost-ACK on A followed by B and retry A on plain JSON entry in `history`:
    const lostEntryBefore = fixture.events
      .at(-1)
      .entries.find((e) => e.id === 'e-plain-lostack');
    const lostA = lostEntryBefore.items.find(
      (i) => i.permission?.requestId === 'req-lost-a',
    );
    const lostB = lostEntryBefore.items.find(
      (i) => i.permission?.requestId === 'req-lost-b',
    );
    dropSessionAck = true;
    await assert.rejects(
      fixture.runtime.respondPermission({
        sessionId: 's1',
        entryId: 'e-plain-lostack',
        itemId: lostA.itemId,
        requestId: 'req-lost-a',
        optionId: 'yes',
      }),
      /upload_failed/,
    );
    dropSessionAck = false;
    const waitLostB = fixture.nextEmit();
    assert.deepEqual(
      await fixture.runtime.respondPermission({
        sessionId: 's1',
        entryId: 'e-plain-lostack',
        itemId: lostB.itemId,
        requestId: 'req-lost-b',
        optionId: 'yes',
      }),
      { state: 'accepted' },
    );
    await waitLostB;
    assert.deepEqual(
      await fixture.runtime.respondPermission({
        sessionId: 's1',
        entryId: 'e-plain-lostack',
        itemId: lostA.itemId,
        requestId: 'req-lost-a',
        optionId: 'yes',
      }),
      { state: 'accepted' },
    );

    // Server snapshot integrity: STILL exactly 5 entries, and EVERY A & B has outcome 'yes'!
    const serverHistory = fixture.server.toJSON().history;
    assert.equal(serverHistory.length, 5);
    for (const [entryId, reqA, reqB] of [
      ...cases,
      ['e-plain-lostack', 'req-lost-a', 'req-lost-b'],
    ]) {
      const serverEntries = serverHistory.filter((e) => e.id === entryId);
      assert.equal(serverEntries.length, 1, `duplicated entry for ${entryId}`);
      const sItems = serverEntries[0].items;
      const sA = sItems.find((i) => i.permissionRequest?.requestId === reqA);
      const sB = sItems.find((i) => i.permissionRequest?.requestId === reqB);
      assert.equal(sA?.permissionRequest?.outcome?.optionId, 'yes');
      assert.equal(sB?.permissionRequest?.outcome?.optionId, 'yes');
    }

    const incServer = projectSession(fixture.server, 'live');
    const fullServer = projectSessionFull(fixture.server, 'live');
    assert.deepEqual(incServer.entries, fullServer.entries);
  } finally {
    await fixture.close();
  }
});

test('R3 H03 + H04: subagent child ID namespace isolation from top-level toolCallId and detail rev advancement across all Loro mixed containers + Roost content-only updates', async () => {
  // Part 1 (H03): Top-level toolCallId literally equal to `["idx:0:0","c"]` must NEVER collide with subagent child `["idx:0:0","c"]`
  const fixture = await openTestSession({
    resolveTarget: () => ({ backend: 'loro', machineId: 'mac-mini' }),
    seedServer(doc) {
      const history = doc.getList('history');
      const e0 = history.pushContainer(new LoroMap());
      e0.set('id', 'e-h03');
      e0.set('role', 'assistant');
      e0.set('status', 'completed');
      e0.set('finished', true);
      e0.set('items', [
        {
          type: 'subagent_task',
          taskId: 'sub-1',
          status: 'completed',
          run: {
            sessionId: 'sub-sess',
            snapshot: { state: 'completed' },
            items: [
              {
                type: 'tool_call',
                toolCallId: 'c',
                toolName: 'Read',
                status: 'completed',
                rawOutput: { text: 'inside' },
              },
            ],
          },
        },
        {
          type: 'tool_call',
          toolCallId: '["idx:0:0","c"]',
          toolName: 'Read',
          status: 'completed',
          rawOutput: { text: 'outside' },
        },
      ]);
    },
  });

  try {
    const snap1 = fixture.events.at(-1);
    const entry1 = snap1.entries.find((e) => e.id === 'e-h03');
    assert.ok(entry1);
    const parentSub = entry1.items[0];
    const topTool = entry1.items[1];
    assert.equal(parentSub.itemId, 'idx:0:0');
    const childTool = parentSub.run.items[0];
    assert.equal(childTool.itemId, '["idx:0:0","c"]');
    assert.notEqual(topTool.itemId, childTool.itemId);

    const insideDetail = await fixture.runtime.itemDetail({
      sessionId: 's1',
      entryId: 'e-h03',
      itemId: childTool.itemId,
    });
    const outsideDetail = await fixture.runtime.itemDetail({
      sessionId: 's1',
      entryId: 'e-h03',
      itemId: topTool.itemId,
    });
    assert.deepEqual(insideDetail.rawOutput, { text: 'inside' });
    assert.deepEqual(outsideDetail.rawOutput, { text: 'outside' });

    // Alternating incremental, full, run sheet, and itemDetail with 0 edits must NEVER drift rev!
    for (let round = 0; round < 4; round += 1) {
      const inc = fixture.runtime.projectSession(fixture.server, 'live');
      const full = fixture.runtime.projectSessionFull(fixture.server, 'live');
      assert.deepEqual(inc.entries, full.entries);
      const runRes = await fixture.runtime.itemDetail({
        sessionId: 's1',
        entryId: 'e-h03',
        itemId: parentSub.itemId,
        run: true,
      });
      assert.equal(runRes.run.items[0].rev, 1);
      assert.equal(inc.entries[0].items[1].rev, 1);
      assert.equal(
        insideDetail.rev,
        fixture.runtime.projectSession(fixture.server, 'live').entries[0]
          .items[0].run.items[0].rev,
      );
    }

    // Mutating ONLY the subagent child's `rawOutput` bumps child & parent subagent_task rev, keeping top-level tool at rev 1!
    const topRefBefore = fixture.runtime.projectSession(fixture.server, 'live')
      .entries[0].items[1];
    const e0Server = fixture.server.getList('history').get(0);
    const prevItems = e0Server.get('items');
    e0Server.set('items', [
      {
        ...prevItems[0],
        run: {
          ...prevItems[0].run,
          items: [
            {
              ...prevItems[0].run.items[0],
              rawOutput: { text: 'inside-v2' },
            },
          ],
        },
      },
      prevItems[1],
    ]);
    fixture.server.commit();
    await fixture.pushUpdate();

    const incAfter = fixture.runtime.projectSession(fixture.server, 'live');
    const fullAfter = fixture.runtime.projectSessionFull(
      fixture.server,
      'live',
    );
    assert.deepEqual(incAfter.entries, fullAfter.entries);
    assert.equal(incAfter.entries[0].items[0].run.items[0].rev, 2);
    assert.equal(incAfter.entries[0].items[0].rev, 2);
    assert.equal(incAfter.entries[0].items[1].rev, 1);
    assert.equal(incAfter.entries[0].items[1], topRefBefore);
  } finally {
    await fixture.close();
  }

  // Part 2 (H04): All 4 Loro storage forms advance rev on `rawOutput` change + Roost advances rev on `content`-only change
  const docH04 = new LoroDoc();
  const h04 = docH04.getList('history');

  // Form 1: LoroMap tool
  const f1 = h04.pushContainer(new LoroMap());
  f1.set('id', 'f-map');
  f1.set('role', 'assistant');
  f1.set('finished', true);
  const f1List = f1.setContainer('items', new LoroList());
  const f1T0 = f1List.pushContainer(new LoroMap());
  f1T0.set('type', 'tool_call');
  f1T0.set('toolCallId', 't0');
  f1T0.set('status', 'completed');
  f1T0.set('rawOutput', { info: 'a' });
  const f1T1 = f1List.pushContainer(new LoroMap());
  f1T1.set('type', 'tool_call');
  f1T1.set('toolCallId', 't1');
  f1T1.set('status', 'completed');
  f1T1.set('rawOutput', { keep: 1 });

  // Form 2: LoroMap plain JSON array
  const f2 = h04.pushContainer(new LoroMap());
  f2.set('id', 'f-arr');
  f2.set('role', 'assistant');
  f2.set('finished', true);
  f2.set('items', [
    {
      type: 'tool_call',
      toolCallId: 't0',
      status: 'completed',
      rawOutput: { info: 'a' },
    },
    {
      type: 'tool_call',
      toolCallId: 't1',
      status: 'completed',
      rawOutput: { keep: 1 },
    },
  ]);

  // Form 3: LoroList plain JSON tool
  const f3 = h04.pushContainer(new LoroMap());
  f3.set('id', 'f-plist');
  f3.set('role', 'assistant');
  f3.set('finished', true);
  const f3List = f3.setContainer('items', new LoroList());
  f3List.push({
    type: 'tool_call',
    toolCallId: 't0',
    status: 'completed',
    rawOutput: { info: 'a' },
  });
  f3List.push({
    type: 'tool_call',
    toolCallId: 't1',
    status: 'completed',
    rawOutput: { keep: 1 },
  });

  // Form 4: history plain JSON entry
  h04.push({
    id: 'f-pentry',
    role: 'assistant',
    finished: true,
    items: [
      {
        type: 'tool_call',
        toolCallId: 't0',
        status: 'completed',
        rawOutput: { info: 'a' },
      },
      {
        type: 'tool_call',
        toolCallId: 't1',
        status: 'completed',
        rawOutput: { keep: 1 },
      },
    ],
  });
  docH04.commit();

  const before04 = projectSession(docH04, 'live');
  assert.deepEqual(
    before04.entries,
    projectSessionFull(docH04, 'live').entries,
  );
  const siblingRefs04 = before04.entries.map((e) => e.items[1]);
  for (const e of before04.entries) {
    assert.equal(e.rev, 1);
    assert.equal(e.items[0].rev, 1);
    assert.equal(itemRev(docH04, e.id, 't0'), 1);
  }

  // Update `t0.rawOutput` from `{ info: 'a' }` to `{ info: 'b' }` in all 4 storage forms:
  f1T0.set('rawOutput', { info: 'b' });
  f2.set('items', [
    {
      type: 'tool_call',
      toolCallId: 't0',
      status: 'completed',
      rawOutput: { info: 'b' },
    },
    f2.get('items')[1],
  ]);
  f3List.delete(0, 1);
  f3List.insert(0, {
    type: 'tool_call',
    toolCallId: 't0',
    status: 'completed',
    rawOutput: { info: 'b' },
  });
  const oldPentry = h04.get(3);
  h04.delete(3, 1);
  h04.insert(3, {
    ...oldPentry,
    items: [
      {
        type: 'tool_call',
        toolCallId: 't0',
        status: 'completed',
        rawOutput: { info: 'b' },
      },
      oldPentry.items[1],
    ],
  });
  docH04.commit();

  const after04 = projectSession(docH04, 'live');
  const after04Full = projectSessionFull(docH04, 'live');
  assert.deepEqual(after04.entries, after04Full.entries);
  after04.entries.forEach((e, idx) => {
    assert.equal(e.items[0].rev, 2, `${e.id} t0 rev did not bump`);
    assert.equal(e.rev, 2, `${e.id} entry rev did not bump`);
    assert.equal(itemRev(docH04, e.id, 't0'), 2);
    assert.equal(e.items[1].rev, 1);
    assert.equal(e.items[1], siblingRefs04[idx]);
  });

  // Roost content-only update (`hello` -> `world`) advances item.rev, entry.rev, and itemRev while reusing sibling ref:
  const roostDoc = new LoroDoc();
  const makeRoostHistory = (textValue) => [
    {
      id: 'roost-content-1',
      role: 'assistant',
      status: 'completed',
      finished: true,
      items: [
        {
          type: 'tool_call',
          toolCallId: 'rc-0',
          toolName: 'Read',
          status: 'completed',
          content: [
            { type: 'content', content: { type: 'text', text: textValue } },
          ],
        },
        {
          type: 'tool_call',
          toolCallId: 'rc-1',
          toolName: 'Read',
          status: 'completed',
          content: [
            { type: 'content', content: { type: 'text', text: 'unchanged' } },
          ],
        },
      ],
    },
  ];
  const r1 = projectSession(
    roostDoc,
    'live',
    undefined,
    undefined,
    undefined,
    makeRoostHistory('hello'),
  );
  const rc1Ref = r1.entries[0].items[1];
  assert.equal(r1.entries[0].items[0].rev, 1);
  assert.equal(r1.entries[0].rev, 1);
  assert.equal(itemRev(roostDoc, 'roost-content-1', 'rc-0'), 1);

  const r2 = projectSession(
    roostDoc,
    'live',
    undefined,
    undefined,
    undefined,
    makeRoostHistory('world'),
  );
  assert.equal(r2.entries[0].items[0].rev, 2);
  assert.equal(r2.entries[0].rev, 2);
  assert.equal(itemRev(roostDoc, 'roost-content-1', 'rc-0'), 2);
  assert.equal(r2.entries[0].items[1].rev, 1);
  assert.equal(r2.entries[0].items[1], rc1Ref);
});

test('R3 H05 + H06 + H07 + H08 + H09 + H10 + H13: unnamed failed say revocation, delegation finality, LoroText & 16MiB streaming input, Codex outer envelope isolation, surrogate-safe slicing, zero/invalid-sibling timestamps, and setting UTF-16 parity', () => {
  const baseIso = '2025-12-11T10:00:00.000Z';
  const baseMs = Date.parse(baseIso);

  const doc = new LoroDoc();
  const history = doc.getList('history');

  // Entry 0: H05 (unnamed failed copy revokes provisional in both orders; authoritative survives failed) + H06 + H08
  const e0 = history.pushContainer(new LoroMap());
  e0.set('id', 'e-h05-06-08');
  e0.set('role', 'assistant');
  e0.set('status', 'completed');
  e0.set('finished', true);
  e0.set('timestamp', baseIso);
  e0.set('items', [
    // H05 forward: provisional say followed by unnamed failed copy -> 0 visible says
    {
      type: 'tool_call',
      toolCallId: 'c-unnamed-fwd',
      toolName: 'lody_pa_say',
      status: 'in_progress',
      rawInput: { parts: ['before failure'] },
    },
    {
      type: 'tool_call',
      toolCallId: 'c-unnamed-fwd',
      status: 'failed',
    },
    // H05 reverse: unnamed failed copy followed by provisional say -> 0 visible says
    {
      type: 'tool_call',
      toolCallId: 'c-unnamed-rev',
      status: 'failed',
    },
    {
      type: 'tool_call',
      toolCallId: 'c-unnamed-rev',
      toolName: 'lody_pa_say',
      status: 'in_progress',
      rawInput: { parts: ['after failure'] },
    },
    // H05 authoritative + unnamed failed copy -> authoritative survives!
    {
      type: 'tool_call',
      toolCallId: 'c-auth-survives',
      toolName: 'lody_pa_say',
      status: 'completed',
      _meta: {
        lody: {
          paSay: { spokeId: 'say_auth_ok', parts: ['authoritative survives'] },
        },
      },
    },
    {
      type: 'tool_call',
      toolCallId: 'c-auth-survives',
      status: 'failed',
    },
    // H06 A: completed (`succeeded` + detail `green`) followed by stale `in_progress` and `failed` -> stays `succeeded` with `green`!
    {
      type: 'tool_call',
      toolCallId: 'd-done-first',
      toolName: 'lody_session_chat',
      status: 'completed',
      rawInput: { sessionId: 'child-done', title: 'Done Worker' },
      rawOutput: { sessionId: 'child-done', reply: 'green' },
    },
    {
      type: 'tool_call',
      toolCallId: 'd-done-first',
      toolName: 'lody_session_chat',
      status: 'in_progress',
      rawInput: { sessionId: 'child-done' },
    },
    {
      type: 'tool_call',
      toolCallId: 'd-done-first',
      toolName: 'lody_session_chat',
      status: 'failed',
      rawInput: { sessionId: 'child-done' },
    },
    // H06 B: standalone failed `lody_session_chat` (not permission-blocked) -> emits `failed` card (1:1 with shared)
    {
      type: 'tool_call',
      toolCallId: 'd-standalone-fail',
      toolName: 'lody_session_chat',
      status: 'failed',
      rawInput: { sessionId: 'child-failed', title: 'Failed Worker' },
    },
    // H08: Codex delegation envelope missing `arguments` and with half-JSON `arguments: '{'` -> 0 cards (never inherits `outer`)
    {
      type: 'tool_call',
      toolCallId: 'd-codex-missing',
      toolName: 'lody_session_chat',
      status: 'completed',
      rawInput: {
        server: 'lody',
        tool: 'lody_session_chat',
        sessionId: 'outer',
        operationId: 'op-outer',
        title: 'Outer Leak',
      },
    },
    {
      type: 'tool_call',
      toolCallId: 'd-codex-half',
      toolName: 'lody_session_chat',
      status: 'in_progress',
      rawInput: {
        server: 'lody',
        tool: 'lody_session_chat',
        sessionId: 'outer-2',
        arguments: '{',
      },
    },
  ]);

  // Entry 1: H07 (`LoroText` arguments & argumentsJson with/without Codex envelope + 16 MiB leading spaces)
  const e1 = history.pushContainer(new LoroMap());
  e1.set('id', 'e-h07');
  e1.set('role', 'assistant');
  e1.set('status', 'streaming');
  e1.set('finished', false);
  e1.set('timestamp', baseIso);
  const items1 = e1.setContainer('items', new LoroList());

  const draftText = items1.pushContainer(new LoroMap());
  draftText.set('type', 'text');
  draftText.set('text', 'Internal working note that must stay folded');

  const addLoroTextSay = (id, keyName, withEnvelope) => {
    const tc = items1.pushContainer(new LoroMap());
    tc.set('type', 'tool_call');
    tc.set('toolCallId', id);
    tc.set('toolName', 'lody_pa_say');
    tc.set('status', 'in_progress');
    const rawIn = tc.setContainer('rawInput', new LoroMap());
    if (withEnvelope) {
      rawIn.set('server', 'lody');
      rawIn.set('tool', 'lody_pa_say');
    }
    const txt = rawIn.setContainer(keyName, new LoroText());
    txt.insert(0, `{"parts":["hello-${id}"]}`);
  };
  addLoroTextSay('lt-plain-1', 'arguments', false);
  addLoroTextSay('lt-json-2', 'argumentsJson', false);
  addLoroTextSay('lt-cdx-a3', 'arguments', true);
  addLoroTextSay('lt-cdx-j4', 'argumentsJson', true);

  const bigWs = items1.pushContainer(new LoroMap());
  bigWs.set('type', 'tool_call');
  bigWs.set('toolCallId', 'lt-16m');
  bigWs.set('toolName', 'lody_pa_say');
  bigWs.set('status', 'in_progress');
  const bigRawIn = bigWs.setContainer('rawInput', new LoroMap());
  bigRawIn.set(
    'argumentsJson',
    `${' '.repeat(16 * 1024 * 1024)}{"parts":["trailing"]}`,
  );

  // Entry 2 & 3: H10 (`recordedAtMs = 0` and unparseable sibling `paSayTimestamp: "not-a-date"`)
  const e2 = history.pushContainer(new LoroMap());
  e2.set('id', 'e-h10');
  e2.set('role', 'assistant');
  e2.set('status', 'completed');
  e2.set('finished', true);
  e2.set('timestamp', baseIso);
  e2.set('items', [
    {
      type: 'tool_call',
      toolCallId: 'c-zero-rec',
      toolName: 'lody_pa_say',
      status: 'completed',
      recordedAtMs: 0,
      _meta: {
        lody: {
          paSayTimestamp: new Date(baseMs + 5_000).toISOString(),
          paSay: { spokeId: 'say_zero_rec', parts: ['before 3s user'] },
        },
      },
    },
    {
      type: 'tool_call',
      toolCallId: 'c-bad-sibling',
      toolName: 'lody_pa_say',
      status: 'completed',
      _meta: {
        lody: {
          paSayTimestamp: 'not-a-date',
          paSay: {
            spokeId: 'say_bad_sib',
            parts: ['bad sibling falls back to base'],
            timestamp: new Date(baseMs + 5_000).toISOString(),
          },
        },
      },
    },
  ]);

  const uInterject = history.pushContainer(new LoroMap());
  uInterject.set('id', 'u-3s');
  uInterject.set('role', 'user');
  uInterject.set('status', 'seen');
  uInterject.set('finished', true);
  uInterject.set('timestamp', new Date(baseMs + 3_000).toISOString());
  uInterject.set('items', [{ type: 'text', text: 'User at +3s' }]);

  doc.commit();

  const inc = projectSession(doc, 'live');
  const full = projectSessionFull(doc, 'live');
  assert.deepEqual(inc.entries, full.entries);

  // Verify H05 + H06 + H08 on Entry 0:
  const p0 = inc.entries[0].items;
  const visibleSays0 = p0.flatMap((i) => i.paSay?.parts ?? []);
  assert.deepEqual(visibleSays0, ['authoritative survives']);

  const delegDone = p0
    .filter((i) => i.itemId.startsWith('d-done-first'))
    .flatMap((i) => i.paDelegationCards ?? []);
  assert.equal(delegDone.length, 1);
  assert.equal(delegDone[0].sessionId, 'child-done');
  assert.equal(delegDone[0].status, 'succeeded');
  assert.equal(delegDone[0].detail, 'green');

  const delegStandaloneFail = p0.find((i) => i.itemId === 'd-standalone-fail');
  assert.equal(delegStandaloneFail?.paDelegationCards?.length, 1);
  assert.equal(delegStandaloneFail?.paDelegationCards?.[0]?.status, 'failed');
  assert.equal(
    delegStandaloneFail?.paDelegationCards?.[0]?.sessionId,
    'child-failed',
  );

  assert.equal(
    p0.find((i) => i.itemId === 'd-codex-missing')?.paDelegationCards,
    undefined,
  );
  assert.equal(
    p0.find((i) => i.itemId === 'd-codex-half')?.paDelegationCards,
    undefined,
  );

  // Verify H07 on Entry 1:
  const p1Says = inc.entries[1].items.flatMap((i) => i.paSay?.parts ?? []);
  assert.deepEqual(p1Says, [
    'hello-lt-plain-1',
    'hello-lt-json-2',
    'hello-lt-cdx-a3',
    'hello-lt-cdx-j4',
    'trailing',
  ]);

  // Verify H10 on Entry 2 (both says resolve to `baseMs` < `baseMs + 3_000` user interjection!):
  const p2 = inc.entries[2].items;
  assert.equal(p2[0].paSay?.timestampMs, baseMs);
  assert.equal(p2[1].paSay?.timestampMs, baseMs);
  assert.ok(p2[0].paSay.timestampMs < Date.parse(inc.entries[3].timestamp));

  // Verify H09: zero lone UTF-16 surrogates across spokeId and wakeup summary/detail slices
  const spokeEmoji = provisionalPaSaySpokeId('🙂1234567');
  assert.equal(spokeEmoji.isWellFormed(), true);
  assert.equal(spokeEmoji, 'say_1234567');
  assert.equal(provisionalPaSaySpokeId('🙂🙂🙂🙂').isWellFormed(), true);

  const wakeSched = classifyPaUserWakeup({
    id: 'u-sched-surrogate',
    role: 'user',
    scheduleRun: { title: `${'x'.repeat(35)}🙂` },
    items: [{ type: 'text', text: `${'x'.repeat(3999)}🙂` }],
  });
  assert.equal(wakeSched?.kind, 'wakeup');
  assert.equal(wakeSched.summary.isWellFormed(), true);
  assert.equal(wakeSched.detail?.isWellFormed(), true);

  const wakeAgent = classifyPaUserWakeup({
    id: 'u-agent-surrogate',
    role: 'user',
    author: {
      v: 1,
      kind: 'agent',
      sessionId: 's-other',
      turnId: 't-other',
      name: `${'x'.repeat(47)}🙂`,
    },
    items: [{ type: 'text', text: 'hello' }],
  });
  assert.equal(wakeAgent?.kind, 'wakeup');
  assert.equal(wakeAgent.summary.isWellFormed(), true);

  // Verify H13: workspace setting UTF-16 parity with `@lody/shared` + surrogate safety
  const normalizedSetting = normalizeWorkspaceHebi8PaSetting({
    v: 1,
    paSessionId: 'pa-s',
    hostMachineId: 'host-m',
    legacyBoardsMode: 'readonly',
    messageStyle: 'telegram',
    quickReactions: ['🙂'.repeat(9)],
    avatar: '🙂'.repeat(257),
    displayName: '🙂'.repeat(25),
  });
  assert.ok(normalizedSetting);
  assert.equal(normalizedSetting.quickReactions.length, 6);
  assert.equal(normalizedSetting.avatar, '🙂'.repeat(256));
  assert.equal(normalizedSetting.avatar.isWellFormed(), true);
  assert.equal(normalizedSetting.displayName, '🙂'.repeat(24));
  assert.equal(normalizedSetting.displayName.isWellFormed(), true);

  const oddBoundarySetting = normalizeWorkspaceHebi8PaSetting({
    v: 1,
    paSessionId: 'pa-s',
    hostMachineId: 'host-m',
    legacyBoardsMode: 'readonly',
    messageStyle: 'telegram',
    avatar: `x${'🙂'.repeat(256)}`,
    displayName: `x${'🙂'.repeat(24)}`,
  });
  assert.ok(oddBoundarySetting);
  assert.equal(oddBoundarySetting.avatar.isWellFormed(), true);
  assert.equal(oddBoundarySetting.displayName.isWellFormed(), true);
});

test('R3 I01: lost-ACK atomic permission/notice updates resist read timeouts and cross-type notice writes without losing decisions or duplicating entries', async () => {
  const makePermItem = (toolCallId, requestId) => ({
    type: 'tool_call',
    toolCallId,
    toolName: 'Bash',
    kind: 'execute',
    title: `Approve ${toolCallId}`,
    status: 'pending',
    rawOutput: { detailFor: requestId },
    permissionRequest: {
      requestId,
      options: [
        { optionId: 'yes', name: 'Allow', kind: 'allow_once' },
        { optionId: 'no', name: 'Reject', kind: 'reject_once' },
      ],
    },
  });

  // 1. Counterexample A across all 4 Loro storage forms:
  // A chooses `yes` (server applies, ACK lost -> `upload_failed`),
  // B chooses `no` while `beforeBootstrap` throws `read timeout` -> B must fail cleanly with retryable
  // `upload_failed` instead of constructing a blind concurrent atomic replacement; once reads recover,
  // B (`no`) and retry A (`yes`) both succeed with 1 server entry and both decisions intact!
  let dropSessionAck = false;
  let failBootstrapRead = false;
  const fixtureA = await openTestSession({
    loseAck: (url) => dropSessionAck && url.endsWith(':s:s1'),
    beforeBootstrap: async (url) => {
      if (failBootstrapRead && url.endsWith(':s:s1')) {
        throw new Error('read timeout');
      }
    },
    seedServer: (doc) => {
      const history = doc.getList('history');

      // Form 1: LoroMap entry -> LoroList items -> LoroMap item
      const eMap = history.pushContainer(new LoroMap());
      eMap.set('id', 'e-map');
      eMap.set('role', 'assistant');
      eMap.set('status', 'streaming');
      eMap.set('finished', false);
      const mapList = eMap.setContainer('items', new LoroList());
      for (const [tcId, reqId] of [
        ['A', 'req-m-a'],
        ['B', 'req-m-b'],
      ]) {
        const it = mapList.pushContainer(new LoroMap());
        it.set('type', 'tool_call');
        it.set('toolCallId', tcId);
        it.set('toolName', 'Bash');
        it.set('kind', 'execute');
        it.set('title', `Approve ${tcId}`);
        it.set('status', 'pending');
        const pr = it.setContainer('permissionRequest', new LoroMap());
        pr.set('requestId', reqId);
        pr.set('options', [
          { optionId: 'yes', name: 'Allow', kind: 'allow_once' },
          { optionId: 'no', name: 'Reject', kind: 'reject_once' },
        ]);
      }

      // Form 2: LoroMap entry -> LoroList items -> plain JS item
      const ePlainList = history.pushContainer(new LoroMap());
      ePlainList.set('id', 'e-plist');
      ePlainList.set('role', 'assistant');
      ePlainList.set('status', 'streaming');
      ePlainList.set('finished', false);
      const plist = ePlainList.setContainer('items', new LoroList());
      plist.push(makePermItem('A', 'req-pl-a'));
      plist.push(makePermItem('B', 'req-pl-b'));

      // Form 3: LoroMap entry -> plain JS `items` array
      const ePlainArr = history.pushContainer(new LoroMap());
      ePlainArr.set('id', 'e-parr');
      ePlainArr.set('role', 'assistant');
      ePlainArr.set('status', 'streaming');
      ePlainArr.set('finished', false);
      ePlainArr.set('items', [
        makePermItem('A', 'req-pa-a'),
        makePermItem('B', 'req-pa-b'),
      ]);

      // Form 4: plain JS entry inside `history` LoroList
      history.push({
        id: 'e-pentry',
        role: 'assistant',
        status: 'streaming',
        finished: false,
        items: [makePermItem('A', 'req-pe-a'), makePermItem('B', 'req-pe-b')],
      });

      // Form 4b: plain JS entry testing idempotent same-frame retry of A while reads are STILL failing
      history.push({
        id: 'e-idempotent-offline-read',
        role: 'assistant',
        status: 'streaming',
        finished: false,
        items: [makePermItem('A', 'req-id-a'), makePermItem('B', 'req-id-b')],
      });
    },
  });

  try {
    const cases = [
      ['e-map', 'req-m-a', 'req-m-b', false],
      ['e-plist', 'req-pl-a', 'req-pl-b', true],
      ['e-parr', 'req-pa-a', 'req-pa-b', true],
      ['e-pentry', 'req-pe-a', 'req-pe-b', true],
    ];

    for (const [entryId, reqA, reqB, isAtomic] of cases) {
      const entry = fixtureA.events
        .at(-1)
        .entries.find((e) => e.id === entryId);
      assert.ok(entry);
      const itemA = entry.items.find((i) => i.permission?.requestId === reqA);
      const itemB = entry.items.find((i) => i.permission?.requestId === reqB);
      assert.ok(itemA && itemB);

      // 1) A chooses `yes`, server applies A, ACK is lost -> `upload_failed`
      dropSessionAck = true;
      await assert.rejects(
        fixtureA.runtime.respondPermission({
          sessionId: 's1',
          entryId,
          itemId: itemA.itemId,
          requestId: reqA,
          optionId: 'yes',
        }),
        /upload_failed/,
      );
      dropSessionAck = false;

      // 2) B chooses `no` while bootstrap read throws `read timeout`
      failBootstrapRead = true;
      if (isAtomic) {
        await assert.rejects(
          fixtureA.runtime.respondPermission({
            sessionId: 's1',
            entryId,
            itemId: itemB.itemId,
            requestId: reqB,
            optionId: 'no',
          }),
          /upload_failed/,
        );
        // Recover reads, then execute B (`no`) and retry A (`yes`)
        failBootstrapRead = false;
        const waitB = fixtureA.nextEmit();
        assert.deepEqual(
          await fixtureA.runtime.respondPermission({
            sessionId: 's1',
            entryId,
            itemId: itemB.itemId,
            requestId: reqB,
            optionId: 'no',
          }),
          { state: 'accepted' },
        );
        await waitB;
      } else {
        // Non-atomic nested LoroMap does not need ancestor replacement disambiguation
        const waitB = fixtureA.nextEmit();
        assert.deepEqual(
          await fixtureA.runtime.respondPermission({
            sessionId: 's1',
            entryId,
            itemId: itemB.itemId,
            requestId: reqB,
            optionId: 'no',
          }),
          { state: 'accepted' },
        );
        await waitB;
        failBootstrapRead = false;
      }

      assert.deepEqual(
        await fixtureA.runtime.respondPermission({
          sessionId: 's1',
          entryId,
          itemId: itemA.itemId,
          requestId: reqA,
          optionId: 'yes',
        }),
        { state: 'accepted' },
      );
    }

    // Verify same-baseline, same-decision, same-frame idempotent retry of A succeeds EVEN while reads fail!
    {
      const entry = fixtureA.events
        .at(-1)
        .entries.find((e) => e.id === 'e-idempotent-offline-read');
      const itemA = entry.items.find(
        (i) => i.permission?.requestId === 'req-id-a',
      );
      const itemB = entry.items.find(
        (i) => i.permission?.requestId === 'req-id-b',
      );
      dropSessionAck = true;
      await assert.rejects(
        fixtureA.runtime.respondPermission({
          sessionId: 's1',
          entryId: 'e-idempotent-offline-read',
          itemId: itemA.itemId,
          requestId: 'req-id-a',
          optionId: 'yes',
        }),
        /upload_failed/,
      );
      dropSessionAck = false;
      failBootstrapRead = true;
      const waitRetryA = fixtureA.nextEmit();
      assert.deepEqual(
        await fixtureA.runtime.respondPermission({
          sessionId: 's1',
          entryId: 'e-idempotent-offline-read',
          itemId: itemA.itemId,
          requestId: 'req-id-a',
          optionId: 'yes',
        }),
        { state: 'accepted' },
      );
      await waitRetryA;
      // Now A is confirmed in local `state.doc`, so B also succeeds cleanly!
      const waitB = fixtureA.nextEmit();
      assert.deepEqual(
        await fixtureA.runtime.respondPermission({
          sessionId: 's1',
          entryId: 'e-idempotent-offline-read',
          itemId: itemB.itemId,
          requestId: 'req-id-b',
          optionId: 'no',
        }),
        { state: 'accepted' },
      );
      await waitB;
      failBootstrapRead = false;
    }

    const serverHistoryA = fixtureA.server.toJSON().history;
    assert.equal(serverHistoryA.length, 5);
    for (const [entryId, reqA, reqB] of [
      ['e-map', 'req-m-a', 'req-m-b'],
      ['e-plist', 'req-pl-a', 'req-pl-b'],
      ['e-parr', 'req-pa-a', 'req-pa-b'],
      ['e-pentry', 'req-pe-a', 'req-pe-b'],
      ['e-idempotent-offline-read', 'req-id-a', 'req-id-b'],
    ]) {
      const matching = serverHistoryA.filter((e) => e.id === entryId);
      assert.equal(matching.length, 1, `server duplicated ${entryId}`);
      const sA = matching[0].items.find(
        (i) => i.permissionRequest?.requestId === reqA,
      );
      const sB = matching[0].items.find(
        (i) => i.permissionRequest?.requestId === reqB,
      );
      assert.equal(sA?.permissionRequest?.outcome?.optionId, 'yes');
      assert.equal(sB?.permissionRequest?.outcome?.optionId, 'no');
    }
    assert.deepEqual(
      projectSession(fixtureA.server, 'live').entries,
      projectSessionFull(fixtureA.server, 'live').entries,
    );
  } finally {
    await fixtureA.close();
  }

  // 2. Counterexample B: Cross-type interleaving between `respondPermission` and `writeNoticeMeta`
  // on the same plain JSON entry (tested in BOTH directions: Perm-lost-ACK -> Notice -> Perm-retry
  // AND Notice-lost-ACK -> Perm -> Notice-retry)!
  let dropNoticePermAck = false;
  const fixtureB = await openTestSession({
    loseAck: (url) => dropNoticePermAck && url.endsWith(':s:s1'),
    seedServer: (doc) => {
      const history = doc.getList('history');
      history.push({
        id: 'e-perm-then-notice',
        role: 'assistant',
        status: 'streaming',
        finished: false,
        items: [
          makePermItem('A', 'req-pn-a'),
          {
            type: 'system_notice',
            name: 'agent_role_proposal',
            meta: { kind: 'agent_role', action: 'create', roleId: 'r-1' },
          },
        ],
      });
      history.push({
        id: 'e-notice-then-perm',
        role: 'assistant',
        status: 'streaming',
        finished: false,
        items: [
          makePermItem('A', 'req-np-a'),
          {
            type: 'system_notice',
            name: 'agent_role_proposal',
            meta: { kind: 'agent_role', action: 'create', roleId: 'r-2' },
          },
        ],
      });
    },
  });

  try {
    // Direction 1: A `respondPermission` lost ACK -> B `writeNoticeMeta` -> A `respondPermission` retry
    const e1 = fixtureB.events
      .at(-1)
      .entries.find((e) => e.id === 'e-perm-then-notice');
    const perm1 = e1.items.find((i) => i.type === 'tool_call');
    const notice1 = e1.items.find((i) => i.type === 'system_notice');

    dropNoticePermAck = true;
    await assert.rejects(
      fixtureB.runtime.respondPermission({
        sessionId: 's1',
        entryId: 'e-perm-then-notice',
        itemId: perm1.itemId,
        requestId: 'req-pn-a',
        optionId: 'yes',
      }),
      /upload_failed/,
    );
    dropNoticePermAck = false;

    const waitNotice1 = fixtureB.nextEmit();
    await fixtureB.runtime.writeNoticeMeta({
      sessionId: 's1',
      entryId: 'e-perm-then-notice',
      itemId: notice1.itemId,
      name: 'agent_role_proposal',
      patch: { outcome: 'saved' },
    });
    await waitNotice1;

    assert.deepEqual(
      await fixtureB.runtime.respondPermission({
        sessionId: 's1',
        entryId: 'e-perm-then-notice',
        itemId: perm1.itemId,
        requestId: 'req-pn-a',
        optionId: 'yes',
      }),
      { state: 'accepted' },
    );

    // Direction 2: B `writeNoticeMeta` lost ACK -> A `respondPermission` -> B `writeNoticeMeta` retry
    const e2 = fixtureB.events
      .at(-1)
      .entries.find((e) => e.id === 'e-notice-then-perm');
    const perm2 = e2.items.find((i) => i.type === 'tool_call');
    const notice2 = e2.items.find((i) => i.type === 'system_notice');

    dropNoticePermAck = true;
    await assert.rejects(
      fixtureB.runtime.writeNoticeMeta({
        sessionId: 's1',
        entryId: 'e-notice-then-perm',
        itemId: notice2.itemId,
        name: 'agent_role_proposal',
        patch: { outcome: 'saved' },
      }),
      /upload_failed/,
    );
    dropNoticePermAck = false;

    const waitPerm2 = fixtureB.nextEmit();
    assert.deepEqual(
      await fixtureB.runtime.respondPermission({
        sessionId: 's1',
        entryId: 'e-notice-then-perm',
        itemId: perm2.itemId,
        requestId: 'req-np-a',
        optionId: 'no',
      }),
      { state: 'accepted' },
    );
    await waitPerm2;

    await fixtureB.runtime.writeNoticeMeta({
      sessionId: 's1',
      entryId: 'e-notice-then-perm',
      itemId: notice2.itemId,
      name: 'agent_role_proposal',
      patch: { outcome: 'saved' },
    });

    const serverHistoryB = fixtureB.server.toJSON().history;
    assert.equal(serverHistoryB.length, 2);
    const s1 = serverHistoryB.filter((e) => e.id === 'e-perm-then-notice');
    assert.equal(s1.length, 1);
    assert.equal(s1[0].items[0].permissionRequest.outcome.optionId, 'yes');
    assert.equal(s1[0].items[1].meta.outcome, 'saved');

    const s2 = serverHistoryB.filter((e) => e.id === 'e-notice-then-perm');
    assert.equal(s2.length, 1);
    assert.equal(s2[0].items[0].permissionRequest.outcome.optionId, 'no');
    assert.equal(s2[0].items[1].meta.outcome, 'saved');

    assert.deepEqual(
      projectSession(fixtureB.server, 'live').entries,
      projectSessionFull(fixtureB.server, 'live').entries,
    );
  } finally {
    await fixtureB.close();
  }
});

test('R3 I04..I12 + S05: consecutive LoroMap replacement revs, 5-layer Codex say, non-Codex object argumentsJson, multi-target delegation, single-trim detail, and well-formed UTF-16 across all boundaries', async () => {
  // 1. I04: Consecutive physical `LoroMap` replacements of logical `toolCallId = "t"` (`val = 0 -> 1..5`)
  // strictly advance `entry.rev`, `item.rev`, `itemRev`, and `itemDetail.rev` (`1..6`) while keeping
  // untouched sibling `"sib"` at `rev = 1` with exact object reference reuse!
  const fixtureRev = await openTestSession({
    seedServer: (doc) => {
      const history = doc.getList('history');
      const e = history.pushContainer(new LoroMap());
      e.set('id', 'e-replace');
      e.set('role', 'assistant');
      e.set('status', 'completed');
      e.set('finished', true);
      const items = e.setContainer('items', new LoroList());
      const t0 = items.pushContainer(new LoroMap());
      t0.set('type', 'tool_call');
      t0.set('toolCallId', 't');
      t0.set('toolName', 'Read');
      t0.set('status', 'completed');
      t0.set('rawOutput', { val: 0 });
      const sib = items.pushContainer(new LoroMap());
      sib.set('type', 'tool_call');
      sib.set('toolCallId', 'sib');
      sib.set('toolName', 'Read');
      sib.set('status', 'completed');
    },
  });

  try {
    const docInc = new LoroDoc();
    const docFull = new LoroDoc();
    const syncReplicaDocs = (fromVersion) => {
      const delta = fromVersion
        ? fixtureRev.server.export({ mode: 'update', from: fromVersion })
        : fixtureRev.server.export({ mode: 'snapshot' });
      docInc.import(delta);
      docFull.import(delta);
    };
    syncReplicaDocs();

    let prevIncSibRef;
    const checkStep = async (expectedVal, expectedRev) => {
      const inc = projectSession(docInc, 'live');
      const full = projectSessionFull(docFull, 'live');
      assert.deepEqual(inc.entries, full.entries);
      const incEntry = inc.entries[0];
      const incT = incEntry.items.find((i) => i.itemId === 't');
      const incSib = incEntry.items.find((i) => i.itemId === 'sib');
      assert.equal(incEntry.rev, expectedRev);
      assert.equal(incT?.rev, expectedRev);
      assert.equal(itemRev(docInc, 'e-replace', 't'), expectedRev);
      assert.equal(itemRev(docFull, 'e-replace', 't'), expectedRev);
      assert.equal(incSib?.rev, 1);
      if (prevIncSibRef) {
        assert.equal(incSib, prevIncSibRef);
      }
      prevIncSibRef = incSib;

      // No-edit repeat read must NOT advance revision
      const incRepeat = projectSession(docInc, 'live');
      assert.equal(incRepeat.entries[0].rev, expectedRev);
      assert.equal(incRepeat.entries[0].items[0], incT);

      const clientDetail = await fixtureRev.runtime.itemDetail({
        sessionId: 's1',
        entryId: 'e-replace',
        itemId: 't',
      });
      assert.deepEqual(clientDetail.rawOutput, { val: expectedVal });
      assert.equal(clientDetail.rev, expectedRev);
    };

    await checkStep(0, 1);

    // Step 1: In-place edit `rawOutput` -> `{ val: 1 }`
    {
      const before = fixtureRev.server.version();
      const entry = fixtureRev.server.getList('history').get(0);
      const items = entry.get('items');
      items.get(0).set('rawOutput', { val: 1 });
      fixtureRev.server.commit();
      syncReplicaDocs(before);
      await fixtureRev.pushUpdate();
      await checkStep(1, 2);
    }

    // Steps 2..5: 4 consecutive physical `LoroMap` container replacements (`val = 2, 3, 4, 5`)
    for (const val of [2, 3, 4, 5]) {
      const before = fixtureRev.server.version();
      const entry = fixtureRev.server.getList('history').get(0);
      const items = entry.get('items');
      items.delete(0, 1);
      const nextMap = items.insertContainer(0, new LoroMap());
      nextMap.set('type', 'tool_call');
      nextMap.set('toolCallId', 't');
      nextMap.set('toolName', 'Read');
      nextMap.set('status', 'completed');
      nextMap.set('rawOutput', { val });
      fixtureRev.server.commit();
      syncReplicaDocs(before);
      await fixtureRev.pushUpdate();
      await checkStep(val, val + 1);
    }
  } finally {
    await fixtureRev.close();
  }

  // 2. I05 & I06: 5-layer Codex string / LoroText `arguments`, and non-Codex object `argumentsJson`
  let fiveLayer = { parts: ['public'] };
  for (let i = 0; i < 5; i += 1) {
    fiveLayer = { arguments: fiveLayer };
  }
  const docSay = new LoroDoc();
  {
    const h = docSay.getList('history');
    const e = h.pushContainer(new LoroMap());
    e.set('id', 'a-say-edge');
    e.set('role', 'assistant');
    e.set('status', 'streaming');
    e.set('finished', false);
    const items = e.setContainer('items', new LoroList());

    // I05a: Codex plain string `arguments` with 5 layers
    const cStr = items.pushContainer(new LoroMap());
    cStr.set('type', 'tool_call');
    cStr.set('toolCallId', 'c-codex-5str');
    cStr.set('status', 'in_progress');
    cStr.set('rawInput', {
      server: 'lody',
      tool: 'lody_pa_say',
      arguments: JSON.stringify(fiveLayer),
    });

    // I05b: Codex `LoroText` `arguments` with 5 layers
    const cTxt = items.pushContainer(new LoroMap());
    cTxt.set('type', 'tool_call');
    cTxt.set('toolCallId', 'c-codex-5txt');
    cTxt.set('status', 'in_progress');
    const cTxtIn = cTxt.setContainer('rawInput', new LoroMap());
    cTxtIn.set('server', 'lody');
    cTxtIn.set('tool', 'lody_pa_say');
    const argsTxt = cTxtIn.setContainer('arguments', new LoroText());
    argsTxt.insert(0, JSON.stringify(fiveLayer));

    // I06a: Non-Codex object `argumentsJson` must NOT preempt valid `arguments`
    const nonCodexBoth = items.pushContainer(new LoroMap());
    nonCodexBoth.set('type', 'tool_call');
    nonCodexBoth.set('toolCallId', 'c-obj-argsjson-both');
    nonCodexBoth.set('toolName', 'lody_pa_say');
    nonCodexBoth.set('status', 'in_progress');
    nonCodexBoth.set('rawInput', {
      argumentsJson: { parts: ['hidden'] },
      arguments: { parts: ['real'] },
    });

    // I06b: Non-Codex object `argumentsJson` alone must NOT emit speech
    const nonCodexOnly = items.pushContainer(new LoroMap());
    nonCodexOnly.set('type', 'tool_call');
    nonCodexOnly.set('toolCallId', 'c-obj-argsjson-only');
    nonCodexOnly.set('toolName', 'lody_pa_say');
    nonCodexOnly.set('status', 'in_progress');
    nonCodexOnly.set('rawInput', {
      argumentsJson: { parts: ['hidden'] },
    });

    // I06c: Non-Codex `LoroText` `argumentsJson` IS a string on the wire and MUST emit speech
    const nonCodexLoroText = items.pushContainer(new LoroMap());
    nonCodexLoroText.set('type', 'tool_call');
    nonCodexLoroText.set('toolCallId', 'c-txt-argsjson');
    nonCodexLoroText.set('toolName', 'lody_pa_say');
    nonCodexLoroText.set('status', 'in_progress');
    const ncIn = nonCodexLoroText.setContainer('rawInput', new LoroMap());
    const ncAj = ncIn.setContainer('argumentsJson', new LoroText());
    ncAj.insert(0, '{"parts":["from_lorotext"]}');

    // 3. I07 + I08 + S05: Multi-target failed delegation, single-trim internal whitespace detail,
    // and legacy stringified Codex delegation envelope
    const multiFailed = items.pushContainer(new LoroMap());
    multiFailed.set('type', 'tool_call');
    multiFailed.set('toolCallId', 'd-multi-failed');
    multiFailed.set('toolName', 'lody_session_chat');
    multiFailed.set('status', 'failed');
    multiFailed.set('rawOutput', {
      results: [
        { sessionId: 'a', status: 'completed' },
        { sessionId: 'b', status: 'running' },
        { sessionId: 'c', status: 'failed' },
      ],
    });

    const internalSpaces = items.pushContainer(new LoroMap());
    internalSpaces.set('type', 'tool_call');
    internalSpaces.set('toolCallId', 'd-spaces');
    internalSpaces.set('toolName', 'lody_session_chat');
    internalSpaces.set('status', 'completed');
    internalSpaces.set('rawInput', {
      prompt: `A${' '.repeat(50)}B${' '.repeat(500)}C`,
    });
    internalSpaces.set('rawOutput', {
      sessionId: 'real',
      reply: `A${' '.repeat(512)}B`,
    });

    const stringifiedCodexDeleg = items.pushContainer(new LoroMap());
    stringifiedCodexDeleg.set('type', 'tool_call');
    stringifiedCodexDeleg.set('toolCallId', 'd-str-codex');
    stringifiedCodexDeleg.set('toolName', 'lody_session_chat');
    stringifiedCodexDeleg.set('status', 'in_progress');
    stringifiedCodexDeleg.set(
      'rawInput',
      JSON.stringify({
        server: 'lody',
        tool: 'lody_session_chat',
        sessionId: 'outer',
        operationId: 'op',
        title: 'leak',
        arguments: '{',
      }),
    );

    // 4. I09 + I10: Complete lone high/low surrogate JSON escapes + worktree_script 8,000-unit boundary
    const loneHigh = items.pushContainer(new LoroMap());
    loneHigh.set('type', 'tool_call');
    loneHigh.set('toolCallId', 'c-lone-high');
    loneHigh.set('toolName', 'lody_pa_say');
    loneHigh.set('status', 'in_progress');
    loneHigh.set('rawInput', { arguments: '{"parts":["a\\ud83d"]}' });

    const loneLow = items.pushContainer(new LoroMap());
    loneLow.set('type', 'tool_call');
    loneLow.set('toolCallId', 'c-lone-low');
    loneLow.set('toolName', 'lody_pa_say');
    loneLow.set('status', 'in_progress');
    loneLow.set('rawInput', { arguments: '{"parts":["a\\udca0"]}' });

    const worktreeItem = items.pushContainer(new LoroMap());
    worktreeItem.set('type', 'worktree_script');
    worktreeItem.set('phase', 'setup');
    worktreeItem.set('status', 'completed');
    worktreeItem.set('steps', [
      {
        command: 'echo hi',
        status: 'completed',
        output: `🙂${'q'.repeat(7_999)}`,
      },
    ]);

    docSay.commit();
  }

  const docSayFull = new LoroDoc();
  docSayFull.import(docSay.export({ mode: 'snapshot' }));
  const incSay = projectSession(docSay, 'live');
  const fullSay = projectSessionFull(docSayFull, 'live');
  assert.deepEqual(incSay.entries, fullSay.entries);

  const byId = new Map(incSay.entries[0].items.map((it) => [it.itemId, it]));
  assert.deepEqual(byId.get('c-codex-5str')?.paSay?.parts, ['public']);
  assert.deepEqual(byId.get('c-codex-5txt')?.paSay?.parts, ['public']);
  assert.deepEqual(byId.get('c-obj-argsjson-both')?.paSay?.parts, ['real']);
  assert.equal(byId.get('c-obj-argsjson-only')?.paSay, undefined);
  assert.deepEqual(byId.get('c-txt-argsjson')?.paSay?.parts, ['from_lorotext']);

  assert.deepEqual(
    byId
      .get('d-multi-failed')
      ?.paDelegationCards?.map((c) => [c.sessionId, c.status]),
    [
      ['a', 'succeeded'],
      ['b', 'running'],
      ['c', 'failed'],
    ],
  );

  const spacedCard = byId.get('d-spaces')?.paDelegationCards?.[0];
  assert.equal(spacedCard?.detail, `A${' '.repeat(512)}B`);
  assert.equal(spacedCard?.detail?.length, 514);
  assert.equal(spacedCard?.title, `A${' '.repeat(50)}B`);
  assert.equal(spacedCard?.title?.length, 52);

  assert.equal(byId.get('d-str-codex')?.paDelegationCards, undefined);

  assert.equal(byId.get('c-lone-high')?.paSay?.parts[0]?.isWellFormed(), true);
  assert.equal(byId.get('c-lone-high')?.paSay?.parts[0], 'a\ufffd');
  assert.equal(byId.get('c-lone-low')?.paSay?.parts[0]?.isWellFormed(), true);
  assert.equal(byId.get('c-lone-low')?.paSay?.parts[0], 'a\ufffd');

  // Verify incomplete trailing `\ud83d` at streaming EOF still holds back cleanly without `\ufffd`
  assert.deepEqual(parseStreamingPaSayInput('{"parts":["a\\ud83d'), {
    parts: ['a'],
  });
  assert.deepEqual(parseStreamingPaSayInput('{"parts":["a\\ud83d\\ude42"]}'), {
    parts: ['a🙂'],
  });

  // Authoritative lone surrogates in `_meta.lody.paSay` / `replyTo` / `react` are also sanitized
  const authSanitized = extractPaSayFromToolItem({
    toolCallId: 'c-auth-lone',
    toolName: 'lody_pa_say',
    status: 'completed',
    _meta: {
      lody: {
        paSay: {
          spokeId: 'sp_\ud83d',
          parts: ['hello_\udca0'],
          replyTo: 'u_\ud83d',
          react: '\ud83d',
        },
      },
    },
  });
  assert.ok(authSanitized);
  assert.equal(authSanitized.spokeId.isWellFormed(), true);
  assert.equal(authSanitized.parts[0].isWellFormed(), true);
  assert.equal(authSanitized.replyTo?.isWellFormed(), true);
  assert.equal(authSanitized.react?.isWellFormed(), true);

  // I10: `worktree_script` 8,000-unit boundary never leaves a lone low surrogate
  const wtItem = incSay.entries[0].items.find(
    (it) => it.type === 'worktree_script',
  );
  assert.ok(wtItem);
  assert.equal(wtItem.steps[0].output.isWellFormed(), true);
  assert.equal(wtItem.steps[0].output, 'q'.repeat(7_999));
  assert.equal(JSON.stringify(incSay).isWellFormed(), true);

  // 5. I11: Legacy agent-forwarded `Source Session` title uses 48 UTF-16 units (matching `@lody/shared`)
  const legacyWake = classifyPaUserTurn({
    id: 'u-legacy-agent',
    role: 'user',
    items: [
      {
        type: 'text',
        text: `[Lody] This message was sent by another agent\nSource Session: "${'🙂'.repeat(32)}"`,
      },
    ],
  });
  assert.equal(legacyWake.kind, 'system_wake');
  assert.equal(legacyWake.label.length, 48);
  assert.equal(legacyWake.label, '🙂'.repeat(24));
  assert.equal(legacyWake.label.isWellFormed(), true);

  const legacyWakeOdd = classifyPaUserTurn({
    id: 'u-legacy-agent-odd',
    role: 'user',
    items: [
      {
        type: 'text',
        text: `[Lody] This message was sent by another agent\nSource Session: "x${'🙂'.repeat(32)}"`,
      },
    ],
  });
  assert.equal(legacyWakeOdd.kind, 'system_wake');
  assert.equal(legacyWakeOdd.label.length, 47);
  assert.equal(legacyWakeOdd.label.isWellFormed(), true);

  // 6. I12: `normalizeWorkspaceHebi8PaSetting` post-slice trim on `avatar` + strict `legacyBoardsMode`
  const trailingSpaceAvatar = normalizeWorkspaceHebi8PaSetting({
    v: 1,
    paSessionId: 'p',
    hostMachineId: 'h',
    legacyBoardsMode: 'readonly',
    messageStyle: 'telegram',
    avatar: `${'🙂'.repeat(255)}x y`,
  });
  assert.ok(trailingSpaceAvatar);
  assert.equal(trailingSpaceAvatar.avatar.length, 511);
  assert.equal(trailingSpaceAvatar.avatar, `${'🙂'.repeat(255)}x`);
  assert.equal(trailingSpaceAvatar.avatar.isWellFormed(), true);

  assert.equal(
    normalizeWorkspaceHebi8PaSetting({
      v: 1,
      paSessionId: 'p',
      hostMachineId: 'h',
      legacyBoardsMode: 'invalid_mode',
    }),
    null,
  );
});

test('R3 J01 & J02: delayed unconfirmed atomic frames causally supersede without duplicating entries, and post-sync option/question mutations reject stale outcomes', async () => {
  const makePerm = (toolCallId, requestId, toolName = 'Bash', rawInput) => ({
    type: 'tool_call',
    toolCallId,
    toolName,
    kind: 'execute',
    title: `Approve ${toolCallId}`,
    status: 'in_progress',
    ...(rawInput ? { rawInput } : {}),
    permissionRequest: {
      requestId,
      options: [
        { optionId: 'yes', name: 'Allow', kind: 'allow_once' },
        { optionId: 'no', name: 'Reject', kind: 'reject_once' },
      ],
    },
  });

  // 1. J01 across all 3 atomic container shapes & all 3 delayed-arrival orderings:
  //    (a) A times out in transit -> B succeeds -> delayed A lands on server -> retry A
  //    (b) A times out in transit -> B attempt 1 syncs V0 (no A) then fails upload -> delayed A lands -> B attempt 2 succeeds
  //    (c) A times out in transit -> sibling notice writeNoticeMeta succeeds -> delayed A lands -> retry A
  const capturedFrames = [];
  let interceptAndFailAppend = false;
  let throwOnAppend = false;
  const fixtureJ01 = await openTestSession({
    onAppend: async ({ url, part }) => {
      if (!url.endsWith(':s:s1')) return;
      if (interceptAndFailAppend) {
        capturedFrames.push(new Uint8Array(part.body.subarray(4)));
        if (throwOnAppend) {
          throw new Error('timeout');
        }
      }
    },
    failAppend: (url) => interceptAndFailAppend && url.endsWith(':s:s1'),
    seedServer: (doc) => {
      const history = doc.getList('history');

      // Shape 1 (plain JSON history entry) — ordering (a)
      history.push({
        id: 'e-delay-plain-entry',
        role: 'assistant',
        status: 'streaming',
        finished: false,
        items: [makePerm('A', 'req-dpe-a'), makePerm('B', 'req-dpe-b')],
      });

      // Shape 2 (LoroMap entry + plain items array) — ordering (a)
      const eMapArr = history.pushContainer(new LoroMap());
      eMapArr.set('id', 'e-delay-map-arr');
      eMapArr.set('role', 'assistant');
      eMapArr.set('status', 'streaming');
      eMapArr.set('finished', false);
      eMapArr.set('items', [
        makePerm('A', 'req-dma-a'),
        makePerm('B', 'req-dma-b'),
      ]);

      // Shape 3 (LoroMap entry + LoroList with plain items + LoroMap sibling) — ordering (a)
      const eMapList = history.pushContainer(new LoroMap());
      eMapList.set('id', 'e-delay-map-list');
      eMapList.set('role', 'assistant');
      eMapList.set('status', 'streaming');
      eMapList.set('finished', false);
      const list = eMapList.setContainer('items', new LoroList());
      const keepMap = list.pushContainer(new LoroMap());
      keepMap.set('type', 'text');
      keepMap.set('text', 'Keep LoroMap sibling intact');
      list.push(makePerm('A', 'req-dml-a'));
      list.push(makePerm('B', 'req-dml-b'));

      // Ordering (b): A times out -> sync sees V0 -> B attempt 1 fails -> A lands late -> B attempt 2
      history.push({
        id: 'e-delay-sync-then-land',
        role: 'assistant',
        status: 'streaming',
        finished: false,
        items: [makePerm('A', 'req-dsl-a'), makePerm('B', 'req-dsl-b')],
      });

      // Ordering (c): A times out -> sibling notice succeeds -> A lands late -> retry A
      history.push({
        id: 'e-delay-perm-notice',
        role: 'assistant',
        status: 'streaming',
        finished: false,
        items: [
          makePerm('A', 'req-dpn-a'),
          {
            type: 'system_notice',
            name: 'agent_role_proposal',
            meta: { kind: 'agent_role', action: 'create', roleId: 'r-delay' },
          },
        ],
      });
    },
  });

  try {
    for (const [entryId, reqA, reqB] of [
      ['e-delay-plain-entry', 'req-dpe-a', 'req-dpe-b'],
      ['e-delay-map-arr', 'req-dma-a', 'req-dma-b'],
      ['e-delay-map-list', 'req-dml-a', 'req-dml-b'],
    ]) {
      const entry = fixtureJ01.events
        .at(-1)
        .entries.find((e) => e.id === entryId);
      const itemA = entry.items.find((i) => i.permission?.requestId === reqA);
      const itemB = entry.items.find((i) => i.permission?.requestId === reqB);

      capturedFrames.length = 0;
      interceptAndFailAppend = true;
      throwOnAppend = true;
      await assert.rejects(
        fixtureJ01.runtime.respondPermission({
          sessionId: 's1',
          entryId,
          itemId: itemA.itemId,
          requestId: reqA,
          optionId: 'yes',
        }),
        /timeout/,
      );
      assert.equal(capturedFrames.length, 1);
      const delayedFrameA = capturedFrames[0];
      interceptAndFailAppend = false;
      throwOnAppend = false;

      // B succeeds while delayedFrameA has NOT arrived on server yet
      const waitB = fixtureJ01.nextEmit();
      assert.deepEqual(
        await fixtureJ01.runtime.respondPermission({
          sessionId: 's1',
          entryId,
          itemId: itemB.itemId,
          requestId: reqB,
          optionId: 'yes',
        }),
        { state: 'accepted' },
      );
      await waitB;

      // Now delayedFrameA arrives late on server: must NOT duplicate entry or erase B, nor silently mark A without retry!
      fixtureJ01.server.import(delayedFrameA);
      const midHistory = fixtureJ01.server
        .toJSON()
        .history.filter((e) => e.id === entryId);
      assert.equal(
        midHistory.length,
        1,
        `delayed frame duplicated ${entryId} before A retry`,
      );
      const midB = midHistory[0].items.find(
        (i) => i.permissionRequest?.requestId === reqB,
      );
      assert.equal(midB.permissionRequest.outcome.optionId, 'yes');

      // Explicit retry of A now commits cleanly on top of B
      const waitRetryA = fixtureJ01.nextEmit();
      assert.deepEqual(
        await fixtureJ01.runtime.respondPermission({
          sessionId: 's1',
          entryId,
          itemId: itemA.itemId,
          requestId: reqA,
          optionId: 'yes',
        }),
        { state: 'accepted' },
      );
      await waitRetryA;

      const finalMatches = fixtureJ01.server
        .toJSON()
        .history.filter((e) => e.id === entryId);
      assert.equal(finalMatches.length, 1);
      const finA = finalMatches[0].items.find(
        (i) => i.permissionRequest?.requestId === reqA,
      );
      const finB = finalMatches[0].items.find(
        (i) => i.permissionRequest?.requestId === reqB,
      );
      assert.equal(finA.permissionRequest.outcome.optionId, 'yes');
      assert.equal(finB.permissionRequest.outcome.optionId, 'yes');
    }

    // Ordering (b): A times out -> B attempt 1 syncs V0 (doesn't see A) then fails upload -> A lands late -> B attempt 2
    {
      const entryId = 'e-delay-sync-then-land';
      const entry = fixtureJ01.events
        .at(-1)
        .entries.find((e) => e.id === entryId);
      const itemA = entry.items.find(
        (i) => i.permission?.requestId === 'req-dsl-a',
      );
      const itemB = entry.items.find(
        (i) => i.permission?.requestId === 'req-dsl-b',
      );

      capturedFrames.length = 0;
      interceptAndFailAppend = true;
      throwOnAppend = false;
      await assert.rejects(
        fixtureJ01.runtime.respondPermission({
          sessionId: 's1',
          entryId,
          itemId: itemA.itemId,
          requestId: 'req-dsl-a',
          optionId: 'yes',
        }),
        /upload_failed/,
      );
      const delayedA = capturedFrames[0];

      // B attempt 1 runs remote sync (sees V0 without A), stages updateB1, then fails upload
      await assert.rejects(
        fixtureJ01.runtime.respondPermission({
          sessionId: 's1',
          entryId,
          itemId: itemB.itemId,
          requestId: 'req-dsl-b',
          optionId: 'no',
        }),
        /upload_failed/,
      );
      assert.equal(capturedFrames.length, 2);

      // Delayed A now lands on server!
      fixtureJ01.server.import(delayedA);
      interceptAndFailAppend = false;

      // B attempt 2 must STILL sync remote (never downgraded ackUncertain!), observe A=yes, and preserve both A=yes & B=no!
      assert.deepEqual(
        await fixtureJ01.runtime.respondPermission({
          sessionId: 's1',
          entryId,
          itemId: itemB.itemId,
          requestId: 'req-dsl-b',
          optionId: 'no',
        }),
        { state: 'accepted' },
      );
      const matches = fixtureJ01.server
        .toJSON()
        .history.filter((e) => e.id === entryId);
      assert.equal(matches.length, 1);
      assert.equal(
        matches[0].items[0].permissionRequest.outcome.optionId,
        'yes',
      );
      assert.equal(
        matches[0].items[1].permissionRequest.outcome.optionId,
        'no',
      );
    }

    // Ordering (c): A permission times out -> sibling notice succeeds -> delayed A lands -> retry A
    {
      const entryId = 'e-delay-perm-notice';
      const entry = fixtureJ01.events
        .at(-1)
        .entries.find((e) => e.id === entryId);
      const itemA = entry.items.find((i) => i.type === 'tool_call');
      const notice = entry.items.find((i) => i.type === 'system_notice');

      capturedFrames.length = 0;
      interceptAndFailAppend = true;
      await assert.rejects(
        fixtureJ01.runtime.respondPermission({
          sessionId: 's1',
          entryId,
          itemId: itemA.itemId,
          requestId: 'req-dpn-a',
          optionId: 'yes',
        }),
        /upload_failed/,
      );
      const delayedPermA = capturedFrames[0];
      interceptAndFailAppend = false;

      await fixtureJ01.runtime.writeNoticeMeta({
        sessionId: 's1',
        entryId,
        itemId: notice.itemId,
        name: 'agent_role_proposal',
        patch: { outcome: 'saved' },
      });
      fixtureJ01.server.import(delayedPermA);
      assert.equal(
        fixtureJ01.server.toJSON().history.filter((e) => e.id === entryId)
          .length,
        1,
      );

      assert.deepEqual(
        await fixtureJ01.runtime.respondPermission({
          sessionId: 's1',
          entryId,
          itemId: itemA.itemId,
          requestId: 'req-dpn-a',
          optionId: 'yes',
        }),
        { state: 'accepted' },
      );
      const matches = fixtureJ01.server
        .toJSON()
        .history.filter((e) => e.id === entryId);
      assert.equal(matches.length, 1);
      assert.equal(
        matches[0].items[0].permissionRequest.outcome.optionId,
        'yes',
      );
      assert.equal(matches[0].items[1].meta.outcome, 'saved');
    }

    assert.deepEqual(
      projectSession(fixtureJ01.server, 'live').entries,
      projectSessionFull(fixtureJ01.server, 'live').entries,
    );
  } finally {
    await fixtureJ01.close();
  }

  // 2. J02: Remote removes option, flips option `kind` (allow -> reject), or mutates `ask_user_question` `_meta`
  // before post-sync validation, plus direct projection rejects unknown selected `optionId`.
  let dropJ02Ack = false;
  const fixtureJ02 = await openTestSession({
    loseAck: (url) => dropJ02Ack && url.endsWith(':s:s1'),
    seedServer: (doc) => {
      const history = doc.getList('history');
      const e = history.pushContainer(new LoroMap());
      e.set('id', 'e-j02');
      e.set('role', 'assistant');
      e.set('status', 'streaming');
      e.set('finished', false);
      e.set('items', [
        makePerm('A', 'req-j02-a'),
        makePerm('B', 'req-j02-removed', 'lody_pa_say', {
          parts: ['not-approved-removed'],
        }),
        makePerm('C', 'req-j02-flipped', 'lody_pa_say', {
          parts: ['not-approved-flipped'],
        }),
        {
          type: 'tool_call',
          toolCallId: 'Q',
          toolName: 'AskUserQuestion',
          kind: 'ask_user_question',
          title: 'Question',
          status: 'in_progress',
          permissionRequest: {
            requestId: 'req-j02-q',
            kind: 'ask_user_question',
            options: [
              { optionId: 'submit', name: 'Submit', kind: 'allow_once' },
              { optionId: 'cancel', name: 'Cancel', kind: 'reject_once' },
            ],
            _meta: {
              lody: {
                elicitation: {
                  version: 1,
                  questions: [
                    {
                      id: 'q1',
                      header: 'Choice',
                      question: 'Pick one',
                      options: [{ label: 'Alpha' }, { label: 'Beta' }],
                    },
                  ],
                },
              },
            },
          },
        },
      ]);
    },
  });

  try {
    const entry = fixtureJ02.events
      .at(-1)
      .entries.find((e) => e.id === 'e-j02');
    const itemA = entry.items.find((i) => i.itemId === 'A');
    const itemB = entry.items.find((i) => i.itemId === 'B');
    const itemC = entry.items.find((i) => i.itemId === 'C');
    const itemQ = entry.items.find((i) => i.itemId === 'Q');

    // Step 1: A loses ACK so `state.unsent` forces remote sync on subsequent atomic mutations
    dropJ02Ack = true;
    await assert.rejects(
      fixtureJ02.runtime.respondPermission({
        sessionId: 's1',
        entryId: 'e-j02',
        itemId: itemA.itemId,
        requestId: 'req-j02-a',
        optionId: 'yes',
      }),
      /upload_failed/,
    );
    dropJ02Ack = false;

    // Mutate B on server (remove `yes` option while keeping `requestId` unchanged)
    const serverEntry = fixtureJ02.server.getList('history').get(0);
    const nextServerItems = structuredClone(serverEntry.get('items'));
    nextServerItems[1].permissionRequest.options = [
      { optionId: 'no', name: 'Reject', kind: 'reject_once' },
    ];
    serverEntry.set('items', nextServerItems);
    fixtureJ02.server.commit();

    assert.deepEqual(
      await fixtureJ02.runtime.respondPermission({
        sessionId: 's1',
        entryId: 'e-j02',
        itemId: itemB.itemId,
        requestId: 'req-j02-removed',
        optionId: 'yes',
      }),
      { state: 'stale' },
    );
    assert.equal(
      fixtureJ02.server.toJSON().history[0].items[1].permissionRequest.outcome,
      undefined,
    );

    // Step 2: Lose ACK on A is already cleared; create another uncertain state via C/A or mutate C after A2?
    // Wait: make Q lose ACK or re-trigger on a fresh item to test kind flip (`allow_once` -> `reject_once`) & question `_meta` change!
    dropJ02Ack = true;
    await assert.rejects(
      fixtureJ02.runtime.respondPermission({
        sessionId: 's1',
        entryId: 'e-j02',
        itemId: itemB.itemId,
        requestId: 'req-j02-removed',
        optionId: 'no',
      }),
      /upload_failed/,
    );
    dropJ02Ack = false;

    const itemsAfterB = structuredClone(serverEntry.get('items'));
    // Flip `yes` on C from `allow_once` to `reject_once`!
    itemsAfterB[2].permissionRequest.options = [
      { optionId: 'yes', name: 'Actually Reject', kind: 'reject_once' },
    ];
    serverEntry.set('items', itemsAfterB);
    fixtureJ02.server.commit();

    assert.deepEqual(
      await fixtureJ02.runtime.respondPermission({
        sessionId: 's1',
        entryId: 'e-j02',
        itemId: itemC.itemId,
        requestId: 'req-j02-flipped',
        optionId: 'yes',
      }),
      { state: 'stale' },
    );
    assert.equal(
      fixtureJ02.server.toJSON().history[0].items[2].permissionRequest.outcome,
      undefined,
    );

    // Also test question `_meta` replacement under same `requestId`:
    dropJ02Ack = true;
    await assert.rejects(
      fixtureJ02.runtime.respondPermission({
        sessionId: 's1',
        entryId: 'e-j02',
        itemId: itemC.itemId,
        requestId: 'req-j02-flipped',
        optionId: 'yes',
      }),
      /upload_failed/,
    );
    dropJ02Ack = false;

    const itemsAfterC = structuredClone(serverEntry.get('items'));
    itemsAfterC[3].permissionRequest._meta = {
      lody: {
        elicitation: {
          version: 1,
          questions: [
            {
              id: 'q-replaced',
              header: 'New Choice',
              question: 'Different question',
              options: [{ label: 'Gamma' }],
            },
          ],
        },
      },
    };
    serverEntry.set('items', itemsAfterC);
    fixtureJ02.server.commit();

    assert.deepEqual(
      await fixtureJ02.runtime.respondPermission({
        sessionId: 's1',
        entryId: 'e-j02',
        itemId: itemQ.itemId,
        requestId: 'req-j02-q',
        optionId: 'submit',
        answers: { q1: 'Alpha' },
      }),
      { state: 'stale' },
    );
    assert.equal(
      fixtureJ02.server.toJSON().history[0].items[3].permissionRequest.outcome,
      undefined,
    );

    // Direct projection verification: unknown `selected` optionId in stored history NEVER grants `'allowed'`
    const docUnknownOpt = new LoroDoc();
    docUnknownOpt.getList('history').push({
      id: 'a-unknown-opt',
      role: 'assistant',
      status: 'completed',
      finished: true,
      items: [
        {
          type: 'tool_call',
          toolCallId: 'say-unapproved',
          toolName: 'lody_pa_say',
          status: 'completed',
          rawInput: { parts: ['must-stay-hidden'] },
          permissionRequest: {
            requestId: 'r-unk',
            options: [{ optionId: 'no', name: 'No', kind: 'reject_once' }],
            outcome: { outcome: 'selected', optionId: 'yes' },
          },
        },
        {
          type: 'tool_call',
          toolCallId: 'del-unapproved',
          toolName: 'lody_session_chat',
          status: 'completed',
          rawInput: { sessionId: 'child-1', prompt: 'secret' },
          permissionRequest: {
            requestId: 'r-unk-2',
            options: [{ optionId: 'no', name: 'No', kind: 'reject_once' }],
            outcome: { outcome: 'selected', optionId: 'yes' },
          },
        },
      ],
    });
    docUnknownOpt.commit();
    for (const proj of [
      projectSession(docUnknownOpt, 'live'),
      projectSessionFull(docUnknownOpt, 'live'),
    ]) {
      const items = proj.entries[0].items;
      assert.equal(items[0].paSay, undefined);
      assert.equal(items[1].paDelegationCards, undefined);
    }
  } finally {
    await fixtureJ02.close();
  }
});

test('R3 J03 & J04: closeSession during in-flight append still settles accepted, and terminal proposal notice outcomes reject conflicting overwrites', async () => {
  // 1. J03: `closeSession()` invoked AFTER server imports `append` and BEFORE `append` returns
  let closeDuringAppend = false;
  const fixtureJ03 = await openTestSession({
    afterAppend: async (url) => {
      if (closeDuringAppend && url.endsWith(':s:s1')) {
        fixtureJ03.runtime.closeSession();
      }
    },
    seedServer: (doc) => {
      const history = doc.getList('history');
      const e = history.pushContainer(new LoroMap());
      e.set('id', 'e-j03');
      e.set('role', 'assistant');
      e.set('status', 'streaming');
      e.set('finished', false);
      const items = e.setContainer('items', new LoroList());
      const perm = items.pushContainer(new LoroMap());
      perm.set('type', 'tool_call');
      perm.set('toolCallId', 'perm-j03');
      perm.set('toolName', 'Bash');
      perm.set('kind', 'execute');
      perm.set('status', 'in_progress');
      perm.set('permissionRequest', {
        requestId: 'req-j03',
        options: [{ optionId: 'yes', name: 'Allow', kind: 'allow_once' }],
      });
      const notice = items.pushContainer(new LoroMap());
      notice.set('type', 'system_notice');
      notice.set('name', 'agent_role_proposal');
      notice.set('meta', {
        kind: 'agent_role',
        action: 'create',
        roleId: 'r-j03',
      });
    },
  });

  try {
    const entry = fixtureJ03.events
      .at(-1)
      .entries.find((e) => e.id === 'e-j03');
    const perm = entry.items.find((i) => i.type === 'tool_call');
    const notice = entry.items.find((i) => i.type === 'system_notice');

    closeDuringAppend = true;
    const permRes = await fixtureJ03.runtime.respondPermission({
      sessionId: 's1',
      entryId: 'e-j03',
      itemId: perm.itemId,
      requestId: 'req-j03',
      optionId: 'yes',
    });
    assert.deepEqual(permRes, { state: 'accepted' });
    assert.equal(
      fixtureJ03.server.toJSON().history[0].items[0].permissionRequest.outcome
        .optionId,
      'yes',
    );

    // Re-open `s1` and test `writeNoticeMeta` when `closeSession()` runs mid-append,
    // AND also test foreground session switch (`openSession('s2')` mid-append)!
    closeDuringAppend = false;
    const reopened = fixtureJ03.nextEmit((s) => s.status === 'live');
    fixtureJ03.reopen();
    await reopened;

    closeDuringAppend = true;
    await fixtureJ03.runtime.writeNoticeMeta({
      sessionId: 's1',
      entryId: 'e-j03',
      itemId: notice.itemId,
      name: 'agent_role_proposal',
      patch: { outcome: 'saved' },
    });
    assert.equal(
      fixtureJ03.server.toJSON().history[0].items[1].meta.outcome,
      'saved',
    );
  } finally {
    await fixtureJ03.close();
  }

  // 2. J04: Terminal proposal outcomes (`saved <-> dismissed`, `created <-> dismissed`, `applied <-> dismissed`)
  // resist conflicting overwrites after lost ACK on BOTH LoroMap notices and plain JSON entries,
  // while generic non-outcome notice metadata stays mutable.
  const transitions = [
    ['agent_role_proposal', 'saved', 'dismissed'],
    ['agent_role_proposal', 'dismissed', 'saved'],
    ['schedule_proposal', 'created', 'dismissed'],
    ['schedule_proposal', 'dismissed', 'created'],
    ['schedule_edit_proposal', 'applied', 'dismissed'],
    ['schedule_edit_proposal', 'dismissed', 'applied'],
  ];

  let loseJ04Ack = false;
  const fixtureJ04 = await openTestSession({
    loseAck: (url) => loseJ04Ack && url.endsWith(':s:s1'),
    seedServer: (doc) => {
      const history = doc.getList('history');
      for (let idx = 0; idx < transitions.length; idx += 1) {
        const [noticeName] = transitions[idx];
        // LoroMap entry + LoroMap notice + LoroMap meta
        const mapEntry = history.pushContainer(new LoroMap());
        mapEntry.set('id', `e-j04-map-${idx}`);
        mapEntry.set('role', 'assistant');
        mapEntry.set('status', 'completed');
        mapEntry.set('finished', true);
        const items = mapEntry.setContainer('items', new LoroList());
        const nMap = items.pushContainer(new LoroMap());
        nMap.set('type', 'system_notice');
        nMap.set('name', noticeName);
        const metaMap = nMap.setContainer('meta', new LoroMap());
        metaMap.set('proposalId', `p-map-${idx}`);

        // Plain JSON entry + plain JSON notice
        history.push({
          id: `e-j04-plain-${idx}`,
          role: 'assistant',
          status: 'completed',
          finished: true,
          items: [
            {
              type: 'system_notice',
              name: noticeName,
              meta: { proposalId: `p-plain-${idx}` },
            },
          ],
        });
      }
      // Generic mutable non-outcome notice
      const genericEntry = history.pushContainer(new LoroMap());
      genericEntry.set('id', 'e-j04-generic');
      genericEntry.set('role', 'assistant');
      genericEntry.set('status', 'completed');
      genericEntry.set('finished', true);
      const gItems = genericEntry.setContainer('items', new LoroList());
      const gNotice = gItems.pushContainer(new LoroMap());
      gNotice.set('type', 'system_notice');
      gNotice.set('name', 'schedule_proposal');
      gNotice.set('meta', { status: 'pending' });
    },
  });

  try {
    const latestEntries = fixtureJ04.events.at(-1).entries;
    for (let idx = 0; idx < transitions.length; idx += 1) {
      const [noticeName, firstOutcome, oppositeOutcome] = transitions[idx];
      for (const prefix of ['e-j04-map', 'e-j04-plain']) {
        const entryId = `${prefix}-${idx}`;
        const entry = latestEntries.find((e) => e.id === entryId);
        const noticeItem = entry.items[0];

        // First write lands on server, ACK is lost
        loseJ04Ack = true;
        await assert.rejects(
          fixtureJ04.runtime.writeNoticeMeta({
            sessionId: 's1',
            entryId,
            itemId: noticeItem.itemId,
            name: noticeName,
            patch: { outcome: firstOutcome },
          }),
          /upload_failed/,
        );
        loseJ04Ack = false;

        // Opposite decision MUST reject with `proposal_conflict` and keep `firstOutcome` on server!
        await assert.rejects(
          fixtureJ04.runtime.writeNoticeMeta({
            sessionId: 's1',
            entryId,
            itemId: noticeItem.itemId,
            name: noticeName,
            patch: { outcome: oppositeOutcome },
          }),
          /proposal_conflict/,
        );

        // Idempotent retry of `firstOutcome` succeeds cleanly
        await fixtureJ04.runtime.writeNoticeMeta({
          sessionId: 's1',
          entryId,
          itemId: noticeItem.itemId,
          name: noticeName,
          patch: { outcome: firstOutcome },
        });

        const readBack = await fixtureJ04.runtime.noticeAt({
          sessionId: 's1',
          entryId,
          itemId: noticeItem.itemId,
        });
        assert.equal(readBack?.meta?.outcome, firstOutcome);

        const serverMatching = fixtureJ04.server
          .toJSON()
          .history.filter((e) => e.id === entryId);
        assert.equal(serverMatching.length, 1);
        assert.equal(serverMatching[0].items[0].meta.outcome, firstOutcome);
      }
    }

    // Generic non-outcome metadata (`status`) remains freely mutable
    const genericItem = latestEntries.find((e) => e.id === 'e-j04-generic')
      .items[0];
    await fixtureJ04.runtime.writeNoticeMeta({
      sessionId: 's1',
      entryId: 'e-j04-generic',
      itemId: genericItem.itemId,
      name: 'schedule_proposal',
      patch: { status: 'applied' },
    });
    await fixtureJ04.runtime.writeNoticeMeta({
      sessionId: 's1',
      entryId: 'e-j04-generic',
      itemId: genericItem.itemId,
      name: 'schedule_proposal',
      patch: { status: 'dismissed' },
    });
    const genericAfter = await fixtureJ04.runtime.noticeAt({
      sessionId: 's1',
      entryId: 'e-j04-generic',
      itemId: genericItem.itemId,
    });
    assert.equal(genericAfter?.meta?.status, 'dismissed');
  } finally {
    await fixtureJ04.close();
  }
});

test('R3 J05..J07, J09, J10 & S02: double-encoded Codex say, multi-copy explicit delegation status, sentinel-free delegation title, ZWJ wire quote schema, non-tail subagent itemRevs, and unambiguous entry.rev', () => {
  // 1. J05: Double-JSON-encoded Codex `arguments` across depths 0, 1, 2, 4, 5, 8, 20, 65 and LoroText
  const wrapDepth = (leaf, key, depth) => {
    let cur = leaf;
    for (let d = 0; d < depth; d += 1) {
      cur = { [key]: cur };
    }
    return cur;
  };
  const docJ05 = new LoroDoc();
  const eJ05 = docJ05.getList('history').pushContainer(new LoroMap());
  eJ05.set('id', 'a-j05');
  eJ05.set('role', 'assistant');
  eJ05.set('status', 'completed');
  eJ05.set('finished', true);
  const itemsJ05 = eJ05.setContainer('items', new LoroList());
  for (const depth of [0, 1, 2, 4, 5, 8, 20, 65]) {
    for (const doubleEncode of [false, true]) {
      for (const useLoroText of [false, true]) {
        const inner = doubleEncode
          ? JSON.stringify(
              JSON.stringify({
                parts: [`pub-d${depth}-${doubleEncode}-${useLoroText}`],
              }),
            )
          : JSON.stringify({
              parts: [`pub-d${depth}-${doubleEncode}-${useLoroText}`],
            });
        const tc = itemsJ05.pushContainer(new LoroMap());
        tc.set('type', 'tool_call');
        tc.set(
          'toolCallId',
          `codex-${depth}-${Number(doubleEncode)}-${Number(useLoroText)}`,
        );
        tc.set('status', 'completed');
        if (depth === 0) {
          const ri = tc.setContainer('rawInput', new LoroMap());
          ri.set('server', 'lody');
          ri.set('tool', 'lody_pa_say');
          if (useLoroText) {
            const t = ri.setContainer('arguments', new LoroText());
            t.insert(0, inner);
          } else {
            ri.set('arguments', inner);
          }
        } else {
          tc.set('rawInput', {
            server: 'lody',
            tool: 'lody_pa_say',
            arguments: wrapDepth(inner, 'arguments', depth),
          });
        }
      }
    }
  }
  docJ05.commit();
  const incJ05 = projectSession(docJ05, 'live');
  const fullJ05 = projectSessionFull(docJ05, 'live');
  assert.deepEqual(incJ05.entries, fullJ05.entries);
  const depth0Double = incJ05.entries[0].items.find(
    (it) => it.itemId === 'codex-0-1-0',
  );
  assert.deepEqual(depth0Double?.paSay?.parts, ['pub-d0-true-false']);
  const depth0DoubleText = incJ05.entries[0].items.find(
    (it) => it.itemId === 'codex-0-1-1',
  );
  assert.deepEqual(depth0DoubleText?.paSay?.parts, ['pub-d0-true-true']);

  // 2. J06: Failed multi-target delegation with explicit `running` | `active` | `pending` sub-target
  // paired with stale `in_progress` copy in BOTH `[failed, in_progress]` and `[in_progress, failed]` orders!
  for (const explicitRunning of ['running', 'active', 'pending']) {
    for (const failedFirst of [true, false]) {
      const failedCopy = {
        type: 'tool_call',
        toolCallId: 'call',
        toolName: 'lody_session_chat',
        status: 'failed',
        rawInput: { sessionId: 's' },
        rawOutput: {
          results: [
            { sessionId: 's', status: explicitRunning },
            { sessionId: 'b', status: 'failed' },
            { sessionId: 'ok', status: 'completed' },
          ],
        },
      };
      const staleCopy = {
        type: 'tool_call',
        toolCallId: 'call',
        toolName: 'lody_session_chat',
        status: 'in_progress',
        rawInput: { sessionId: 's' },
      };
      const ordered = failedFirst
        ? [failedCopy, staleCopy]
        : [staleCopy, failedCopy];
      const docJ06 = new LoroDoc();
      const eJ06 = docJ06.getList('history').pushContainer(new LoroMap());
      eJ06.set('id', 'a-j06');
      eJ06.set('role', 'assistant');
      eJ06.set('status', 'completed');
      eJ06.set('finished', true);
      const listJ06 = eJ06.setContainer('items', new LoroList());
      for (const copy of ordered) {
        const m = listJ06.pushContainer(new LoroMap());
        for (const [k, v] of Object.entries(copy)) m.set(k, v);
      }
      docJ06.commit();
      const incJ06 = projectSession(docJ06, 'live');
      const fullJ06 = projectSessionFull(docJ06, 'live');
      assert.deepEqual(incJ06.entries, fullJ06.entries);
      const cards = incJ06.entries[0].items.flatMap(
        (it) => it.paDelegationCards ?? [],
      );
      const statusMap = Object.fromEntries(
        cards.map((c) => [c.sessionId, c.status]),
      );
      assert.deepEqual(statusMap, {
        s: 'running',
        b: 'failed',
        ok: 'succeeded',
      });
    }
  }

  // 3. J07: Delegation fallback title across 118, 119, 120 ASCII + emoji and 119 ASCII + space + emoji
  // for BOTH `prompt` and `task` fields — zero `_` sentinel leak and 100% inc/full equivalence!
  const docJ07 = new LoroDoc();
  const eJ07 = docJ07.getList('history').pushContainer(new LoroMap());
  eJ07.set('id', 'a-j07');
  eJ07.set('role', 'assistant');
  eJ07.set('status', 'completed');
  eJ07.set('finished', true);
  const listJ07 = eJ07.setContainer('items', new LoroList());
  const titleVectors = [
    ['v118', `${'A'.repeat(118)}${'🙂'.repeat(80)}`, `${'A'.repeat(118)}🙂`],
    ['v119', `${'A'.repeat(119)}${'🙂'.repeat(80)}`, 'A'.repeat(119)],
    ['v120', `${'A'.repeat(120)}${'🙂'.repeat(80)}`, 'A'.repeat(120)],
    ['v119sp', `${'A'.repeat(119)} ${'🙂'.repeat(80)}`, 'A'.repeat(119)],
  ];
  for (const field of ['prompt', 'task']) {
    for (const [tag, rawTitle] of titleVectors) {
      const m = listJ07.pushContainer(new LoroMap());
      m.set('type', 'tool_call');
      m.set('toolCallId', `del-${field}-${tag}`);
      m.set('toolName', 'lody_session_chat');
      m.set('status', 'completed');
      const ri = m.setContainer('rawInput', new LoroMap());
      ri.set('sessionId', `s-${field}-${tag}`);
      ri.set(field, rawTitle);
    }
  }
  docJ07.commit();
  const incJ07 = projectSession(docJ07, 'live');
  const fullJ07 = projectSessionFull(docJ07, 'live');
  assert.deepEqual(incJ07.entries, fullJ07.entries);
  for (const field of ['prompt', 'task']) {
    for (const [tag, , expectedTitle] of titleVectors) {
      const it = incJ07.entries[0].items.find(
        (x) => x.itemId === `del-${field}-${tag}`,
      );
      const title = it?.paDelegationCards?.[0]?.title;
      assert.equal(title, expectedTitle);
      assert.equal(title.includes('_'), false);
      assert.equal(title.isWellFormed(), true);
    }
  }

  // 4. J09 wire schema check: clamped 90 ZWJ clusters + '...' (993 UTF-16 units) passes PaReplyTo & PaReactParams
  const clampedZwjQuote = `${'👩‍❤️‍💋‍👨'.repeat(90)}...`;
  assert.equal(clampedZwjQuote.length, 993);
  assert.equal(clampedZwjQuote.isWellFormed(), true);
  assert.equal(
    PaReplyTo.safeParse({
      targetId: 'say_1',
      from: 'pa',
      quote: clampedZwjQuote,
    }).success,
    true,
  );
  assert.equal(
    PaReactParams.safeParse({
      workspaceId: 'w1',
      targetId: 'say_1',
      quote: clampedZwjQuote,
      emoji: '👍',
      active: true,
    }).success,
    true,
  );

  // 5. J10: Non-tail subagent child `run.itemRevs` advances in session envelope across physical replacements
  const docJ10 = new LoroDoc();
  const eJ10 = docJ10.getList('history').pushContainer(new LoroMap());
  eJ10.set('id', 'a-j10');
  eJ10.set('role', 'assistant');
  eJ10.set('status', 'streaming');
  eJ10.set('finished', false);
  const listJ10 = eJ10.setContainer('items', new LoroList());
  const parentTask = listJ10.pushContainer(new LoroMap());
  parentTask.set('type', 'subagent_task');
  parentTask.set('taskId', 'parent');
  parentTask.set('status', 'in_progress');
  const runMap = parentTask.setContainer('run', new LoroMap());
  runMap.set('sessionId', 'child-sess');
  runMap.set('snapshot', { state: 'running' });
  const runSteps = runMap.setContainer('items', new LoroList());
  const older0 = runSteps.pushContainer(new LoroMap());
  older0.set('type', 'tool_call');
  older0.set('toolCallId', 'older');
  older0.set('title', 'Older step');
  older0.set('status', 'completed');
  older0.set('rawOutput', { val: 0 });
  const tail0 = runSteps.pushContainer(new LoroMap());
  tail0.set('type', 'tool_call');
  tail0.set('toolCallId', 'tail');
  tail0.set('title', 'Tail step');
  tail0.set('status', 'in_progress');
  tail0.set('rawOutput', { val: 99 });
  docJ10.commit();

  const olderEncodedId = JSON.stringify([
    projectSession(docJ10, 'live').entries[0].items[0].itemId,
    'older',
  ]);
  const snap0 = projectSession(docJ10, 'live');
  assert.deepEqual(snap0.entries, projectSessionFull(docJ10, 'live').entries);
  const rev0 = snap0.entries[0].items[0].run.itemRevs[olderEncodedId];
  assert.equal(rev0, itemRev(docJ10, 'a-j10', olderEncodedId));

  let prevOlderRev = rev0;
  for (const val of [1, 2, 3]) {
    runSteps.delete(0, 1);
    const replacement = runSteps.insertContainer(0, new LoroMap());
    replacement.set('type', 'tool_call');
    replacement.set('toolCallId', 'older');
    replacement.set('title', 'Older step');
    replacement.set('status', 'completed');
    replacement.set('rawOutput', { val });
    docJ10.commit();

    const snap = projectSession(docJ10, 'live');
    assert.deepEqual(snap.entries, projectSessionFull(docJ10, 'live').entries);
    const nextOlderRev = snap.entries[0].items[0].run.itemRevs[olderEncodedId];
    assert.ok(nextOlderRev > prevOlderRev);
    assert.equal(nextOlderRev, itemRev(docJ10, 'a-j10', olderEncodedId));
    // Repeat no-edit read keeps rev stable
    assert.equal(
      projectSession(docJ10, 'live').entries[0].items[0].run.itemRevs[
        olderEncodedId
      ],
      nextOlderRev,
    );
    prevOlderRev = nextOlderRev;
  }

  // 6. S02: Unambiguous `entry.rev` fingerprint when replacing `[a@1, b@1]` with `["a:1,b"@1]`
  const docS02 = new LoroDoc();
  const eS02 = docS02.getList('history').pushContainer(new LoroMap());
  eS02.set('id', 'e-s02');
  eS02.set('role', 'assistant');
  eS02.set('status', 'completed');
  eS02.set('finished', true);
  const listS02 = eS02.setContainer('items', new LoroList());
  for (const id of ['a', 'b']) {
    const m = listS02.pushContainer(new LoroMap());
    m.set('type', 'tool_call');
    m.set('toolCallId', id);
    m.set('title', id);
    m.set('status', 'completed');
  }
  docS02.commit();
  const entryRevBeforeInc = projectSession(docS02, 'live').entries[0].rev;
  const entryRevBeforeFull = projectSessionFull(docS02, 'live').entries[0].rev;

  listS02.delete(0, 2);
  const ambig = listS02.pushContainer(new LoroMap());
  ambig.set('type', 'tool_call');
  ambig.set('toolCallId', 'a:1,b');
  ambig.set('title', 'c');
  ambig.set('status', 'completed');
  docS02.commit();

  const afterS02Inc = projectSession(docS02, 'live').entries[0];
  const afterS02Full = projectSessionFull(docS02, 'live').entries[0];
  assert.ok(afterS02Inc.rev > entryRevBeforeInc);
  assert.ok(afterS02Full.rev > entryRevBeforeFull);
});
