import assert from 'node:assert/strict';
import test from 'node:test';
import { build } from 'esbuild';
import { Flock } from '@loro-dev/flock-wasm/base64';
import { LoroDoc } from 'loro-crdt';
import { encodeFrame } from '../../../../packages/cloud-runtime/src/frames.ts';
import {
  configureTodayTextStyles,
  openTodayOutline,
} from '../../../../packages/cloud-runtime/src/protocol/lody-shared/today-outline.ts';
import {
  buildTodayLink,
  getLoroTodayStreamId,
  getTodayDocId,
  parseTodayDate,
  parseTodayDocId,
} from '../../../../packages/cloud-runtime/src/protocol/lody-shared/today-types.ts';
import {
  createTodayManager,
  listRegisteredTodayDates,
  metaBatchTouchesToday,
  parseSessionLinksInRichText,
  serializeFragmentsToMarkdown,
} from '../../../../packages/cloud-runtime/src/runtime/today.ts';

test('today-types encodes local user ids safely and rejects non-canonical docIds', () => {
  const date = parseTodayDate('2026-11-29');
  assert.ok(date);
  assert.equal(parseTodayDate('2026-02-30'), null);
  const docId = getTodayDocId('local:alice', date);
  assert.equal(docId, 'today-local%3Aalice-2026-11-29');
  assert.deepEqual(parseTodayDocId(docId), {
    userId: 'local:alice',
    date: '2026-11-29',
  });
  assert.equal(parseTodayDocId('today-local%3aalice-2026-11-29'), null);
  assert.equal(
    getLoroTodayStreamId('ws-1', 'local:alice', date),
    'ws-1:td:local%3Aalice:2026-11-29',
  );
  assert.equal(
    buildTodayLink('ws-1', 'local:alice', date),
    'lody://today/local%3Aalice/2026-11-29?workspace=ws-1',
  );
});

test('listRegisteredTodayDates filters by exact userId and skips deleted docs', () => {
  const flock = new Flock('today-index');
  flock.set(['e', 'today-alice-2026-11-27'], true);
  flock.set(['m', 'today-alice-2026-11-27', 'userId'], 'alice');
  flock.set(['m', 'today-alice-2026-11-27', 'date'], '2026-11-27');
  flock.set(['e', 'today-alice-2026-11-29'], true);
  flock.set(['m', 'today-alice-2026-11-29', 'userId'], 'alice');
  flock.set(['m', 'today-alice-2026-11-29', 'date'], '2026-11-29');
  flock.set(['e', 'today-alice-2026-11-28'], false);
  flock.set(['m', 'today-alice-2026-11-28', 'userId'], 'alice');
  flock.set(['e', 'today-alice-smith-2026-11-26'], true);
  flock.set(['m', 'today-alice-smith-2026-11-26', 'userId'], 'alice-smith');
  assert.deepEqual(listRegisteredTodayDates(flock, 'alice'), [
    '2026-11-29',
    '2026-11-27',
  ]);
  assert.deepEqual(listRegisteredTodayDates(flock, 'alice-smith'), [
    '2026-11-26',
  ]);
});

test('parseSessionLinksInRichText converts same-workspace session links into U+FFFC mentions', () => {
  const rich = parseSessionLinksInRichText(
    'Check [@Deploy](lody://session/s-1?workspace=ws-1) and lody://session/s-2?workspace=ws-2 and lody://session/s-3?workspace=ws-1!',
    'ws-1',
  );
  assert.equal(
    rich.text,
    'Check \uFFFC and lody://session/s-2?workspace=ws-2 and \uFFFC!',
  );
  assert.deepEqual(rich.mentions, [
    { start: 6, kind: 'session', id: 's-1' },
    { start: 50, kind: 'session', id: 's-3' },
  ]);
});

test('serializeFragmentsToMarkdown renders todos, mentions, and nested indentation', () => {
  const md = serializeFragmentsToMarkdown(
    [
      {
        text: 'Ship \uFFFC with \uFFFC',
        mentions: [
          { start: 5, kind: 'session', id: 's-1' },
          { start: 12, kind: 'member', id: 'u-2' },
        ],
        todo: 'todo',
        children: [{ text: 'Verify build', todo: 'done', children: [] }],
      },
    ],
    'ws-1',
    (id) => (id === 's-1' ? 'Release Notes' : undefined),
    (id) => (id === 'u-2' ? 'Bob' : undefined),
  );
  assert.equal(
    md,
    '- [ ] Ship [@Release Notes](lody://session/s-1?workspace=ws-1) with @Bob\n  - [x] Verify build',
  );
});

test('TodayManager edits, folds, undoes, extracts with ancestors, and registers on first write', async () => {
  const metaFlock = new Flock('meta');
  const metaAppends = [];
  const metaReplica = {
    flock: metaFlock,
    client: {
      async append({ part }) {
        metaAppends.push(part.body);
        return { ok: true };
      },
    },
  };
  const pageUpdates = [];
  const datesEvents = [];
  const manager = createTodayManager({
    getWorkspace: () => 'ws-1',
    getMetaReplica: () => metaReplica,
    isMetaHealthy: () => true,
    getGrant: async () => {
      throw new Error('offline_in_test');
    },
    resolveSessionTitle: (id) => (id === 's-99' ? 'Auth refactor' : undefined),
    discardMetaReplica: () => {},
    observeMeta: () => () => {},
    emitPageUpdated: (payload) => pageUpdates.push(payload),
    emitDatesChanged: (payload) => datesEvents.push(payload),
  });

  try {
    const initial = manager.openPage({
      workspaceId: 'ws-1',
      userId: 'u-1',
      date: '2026-11-29',
    });
    assert.equal(initial.isEmpty, true);
    assert.equal(metaAppends.length, 0);

    const inserted = await manager.runCommand({
      workspaceId: 'ws-1',
      userId: 'u-1',
      date: '2026-11-29',
      command: { type: 'insertFirst', text: 'Parent goal' },
    });
    assert.equal(inserted.changed, true);
    assert.equal(inserted.page.visible.length, 1);
    const parentId = inserted.page.visible[0].id;

    // Wait a tick for async deferred registration on first write.
    await new Promise((r) => setTimeout(r, 20));
    assert.equal(metaAppends.length, 1);
    assert.deepEqual(listRegisteredTodayDates(metaFlock, 'u-1'), [
      '2026-11-29',
    ]);
    assert.equal(datesEvents.length, 1);

    // Split into child + indent + cycle todo
    const split = await manager.runCommand({
      workspaceId: 'ws-1',
      userId: 'u-1',
      date: '2026-11-29',
      command: {
        type: 'split',
        nodeId: parentId,
        offset: 11,
        intoChildren: true,
      },
    });
    const childId = split.page.visible[1].id;
    await manager.runCommand({
      workspaceId: 'ws-1',
      userId: 'u-1',
      date: '2026-11-29',
      command: {
        type: 'editText',
        nodeId: childId,
        text: 'Child task',
        mentions: [],
        caretOffset: 10,
      },
    });
    await manager.runCommand({
      workspaceId: 'ws-1',
      userId: 'u-1',
      date: '2026-11-29',
      command: { type: 'cycleTodo', ids: [childId] },
    });

    // Fold parent and verify descendantCount + subtree view still shows children
    const folded = await manager.runCommand({
      workspaceId: 'ws-1',
      userId: 'u-1',
      date: '2026-11-29',
      command: { type: 'setCollapsed', nodeId: parentId, collapsed: true },
    });
    assert.equal(folded.page.visible.length, 1);
    assert.equal(folded.page.visible[0].collapsed, true);
    assert.equal(folded.page.visible[0].descendantCount, 1);

    const subtree = manager.getSubtree({
      workspaceId: 'ws-1',
      userId: 'u-1',
      date: '2026-11-29',
      rootId: parentId,
    });
    assert.equal(subtree.exists, true);
    assert.equal(subtree.visible.length, 1);
    assert.equal(subtree.visible[0].id, childId);
    assert.equal(subtree.visible[0].todo, 'todo');

    // Extract with ancestors for Convert to Task
    const extracted = manager.extract({
      workspaceId: 'ws-1',
      userId: 'u-1',
      date: '2026-11-29',
      ids: [childId],
      includeAncestors: true,
    });
    assert.equal(extracted.markdown, '- [ ] Child task');
    assert.equal(
      extracted.markdownWithAncestors,
      '- Parent goal\n  - [ ] Child task',
    );

    // Convert child to session mention in place
    const converted = await manager.runCommand({
      workspaceId: 'ws-1',
      userId: 'u-1',
      date: '2026-11-29',
      command: {
        type: 'convertToMention',
        nodeId: childId,
        kind: 'session',
        id: 's-99',
        expectedText: 'Child task',
        expectedMentions: [],
      },
    });
    assert.equal(converted.changed, true);
    const afterSubtree = manager.getSubtree({
      workspaceId: 'ws-1',
      userId: 'u-1',
      date: '2026-11-29',
      rootId: parentId,
    });
    assert.equal(afterSubtree.visible[0].text, '\uFFFC');
    assert.deepEqual(afterSubtree.visible[0].mentions, [
      { start: 0, kind: 'session', id: 's-99' },
    ]);

    // Undo restores previous text
    const undone = await manager.runCommand({
      workspaceId: 'ws-1',
      userId: 'u-1',
      date: '2026-11-29',
      command: { type: 'undo' },
    });
    assert.equal(undone.changed, true);
    const restoredSubtree = manager.getSubtree({
      workspaceId: 'ws-1',
      userId: 'u-1',
      date: '2026-11-29',
      rootId: parentId,
    });
    assert.equal(restoredSubtree.visible[0].text, 'Child task');
  } finally {
    manager.closeAll();
  }
});

test('Today cross-day move keeps subtree data and joins history until another edit', async () => {
  const manager = createTodayManager({
    getWorkspace: () => 'ws-1',
    getMetaReplica: () => undefined,
    isMetaHealthy: () => false,
    getGrant: async () => {
      throw Error('offline');
    },
    observeMeta: () => () => {},
    emitPageUpdated: () => {},
    emitDatesChanged: () => {},
  });
  const scope = { workspaceId: 'ws-1', userId: 'other-member' };
  const source = '2026-11-29';
  const target = '2026-11-30';
  const run = (date, command) =>
    manager.runCommand({ ...scope, date, command });
  try {
    manager.openPage({ ...scope, date: source });
    manager.openPage({ ...scope, date: target });
    const { page: inserted } = await run(source, {
      type: 'insertFirst',
      text: 'Parent',
    });
    const id = inserted.visible[0].id;
    await run(source, { type: 'insertFirst', parentId: id, text: 'Child' });
    await run(source, { type: 'setTodo', ids: [id], state: 'done' });
    await run(source, { type: 'setCollapsed', nodeId: id, collapsed: true });
    await run(target, {
      type: 'insertMentionNode',
      parentId: null,
      index: 0,
      kind: 'session',
      id: 'existing',
    });

    const moved = await run(source, {
      type: 'moveAcross',
      ids: [id],
      targetDate: target,
    });
    assert.equal(moved.changed, true);
    assert.deepEqual(moved.page.visible, []);
    const [existing, parent] = moved.otherPage.visible;
    assert.equal(existing.mentions[0].id, 'existing');
    assert.equal(parent.text, 'Parent');
    assert.equal(parent.todo, 'done');
    assert.equal(parent.collapsed, true);
    assert.equal(parent.descendantCount, 1);
    assert.deepEqual(moved.otherPage.focusIntent, {
      kind: 'blockSelect',
      nodeIds: [parent.id],
    });

    const undone = await run(target, { type: 'undo' });
    assert.deepEqual(
      undone.page.visible.map((r) => r.id),
      [existing.id],
    );
    assert.equal(undone.otherPage.visible[0].id, id);
    const redone = await run(source, { type: 'redo' });
    assert.deepEqual(redone.page.visible, []);
    assert.equal(redone.otherPage.visible[1].text, 'Parent');

    await run(target, { type: 'insertFirst', text: 'Later edit' });
    const unlinked = await run(source, { type: 'undo' });
    assert.equal(unlinked.otherPage, undefined);
    assert.equal(unlinked.page.visible[0].id, id);
    assert.ok(
      manager
        .openPage({ ...scope, date: target })
        .visible.some((row) => row.text === 'Parent'),
    );
  } finally {
    manager.closeAll();
  }
});

test('Today bootstrap coalesces hundreds of update frames into one snapshot emit and bounds concurrency', async () => {
  const sourceDoc = new LoroDoc();
  configureTodayTextStyles(sourceDoc);
  const outline = openTodayOutline(sourceDoc);
  const frameChunks = [];
  let lastVersion = sourceDoc.version();
  for (let i = 0; i < 120; i += 1) {
    outline.insertFirst(`Line ${i}`);
    const delta = sourceDoc.export({ mode: 'update', from: lastVersion });
    lastVersion = sourceDoc.version();
    frameChunks.push(encodeFrame(delta));
  }
  outline.dispose();
  sourceDoc.free();

  const totalLen = frameChunks.reduce((sum, buf) => sum + buf.length, 0);
  const combinedUpdates = new Uint8Array(totalLen);
  let cursor = 0;
  for (const chunk of frameChunks) {
    combinedUpdates.set(chunk, cursor);
    cursor += chunk.length;
  }

  let activeBootstraps = 0;
  let maxConcurrentBootstraps = 0;
  const pageUpdates = [];
  const manager = createTodayManager({
    getWorkspace: () => 'ws-1',
    getMetaReplica: () => undefined,
    isMetaHealthy: () => false,
    getGrant: async () => ({
      token: 'tok',
      gatewayBaseUrl: 'https://streams.lody.test',
      expiresIn: 300,
    }),
    resolveSessionTitle: () => undefined,
    discardMetaReplica: () => {},
    observeMeta: () => () => {},
    emitPageUpdated: (payload) => pageUpdates.push(payload),
    emitDatesChanged: () => {},
    createClient: (streamId) => ({
      async bootstrap({ signal }) {
        activeBootstraps += 1;
        maxConcurrentBootstraps = Math.max(
          maxConcurrentBootstraps,
          activeBootstraps,
        );
        await new Promise((r) => setTimeout(r, 15));
        activeBootstraps -= 1;
        if (signal?.aborted) throw new Error('cancelled');
        if (streamId.endsWith(':2026-11-29')) {
          return {
            ok: true,
            result: {
              snapshotOffset: '-1',
              snapshot: null,
              updates: [{ body: combinedUpdates }],
              nextOffset: '120',
              cursor: 'c-120',
              upToDate: true,
            },
          };
        }
        return { ok: false, result: { code: 'not_found' } };
      },
      async readOnce({ signal }) {
        await new Promise((_, reject) => {
          signal?.addEventListener(
            'abort',
            () => reject(new Error('cancelled')),
            {
              once: true,
            },
          );
        });
      },
      async create() {
        return { ok: true, result: {} };
      },
      async append() {
        return { ok: true, result: {} };
      },
    }),
  });

  try {
    const dates = [
      '2026-11-29',
      '2026-11-28',
      '2026-11-27',
      '2026-11-26',
      '2026-11-25',
    ];
    for (const date of dates) {
      manager.openPage({ workspaceId: 'ws-1', userId: 'u-1', date });
    }
    const deadline = Date.now() + 2000;
    while (
      Date.now() < deadline &&
      !pageUpdates.some(
        (p) => p.date === '2026-11-29' && p.syncState === 'live',
      )
    ) {
      await new Promise((r) => setTimeout(r, 10));
    }
    const heavyDayUpdates = pageUpdates.filter((p) => p.date === '2026-11-29');
    assert.equal(heavyDayUpdates.length, 1);
    assert.equal(heavyDayUpdates[0].visible.length, 120);
    assert.equal(heavyDayUpdates[0].syncState, 'live');
    assert.ok(heavyDayUpdates[0].snapshotBase64);
    assert.ok(
      maxConcurrentBootstraps <= 2,
      `expected <= 2 concurrent bootstraps, got ${maxConcurrentBootstraps}`,
    );

    const beforeEditEmits = pageUpdates.length;
    const edited = await manager.runCommand({
      workspaceId: 'ws-1',
      userId: 'u-1',
      date: '2026-11-29',
      command: { type: 'insertFirst', text: 'Local edit' },
    });
    assert.equal(edited.changed, true);
    assert.equal(edited.page.visible.length, 121);
    assert.ok(edited.page.snapshotBase64);
    assert.equal(pageUpdates.length, beforeEditEmits);
  } finally {
    manager.closeAll();
  }
});

test('markSessionUnread sets lastReadAt before lastMessageAt', async () => {
  const bundle = await build({
    entryPoints: ['packages/cloud-runtime/src/runtime/archive-session.ts'],
    bundle: true,
    format: 'esm',
    platform: 'browser',
    write: false,
  });
  const { markSessionUnread } = await import(
    `data:text/javascript;base64,${Buffer.from(bundle.outputFiles[0].text).toString('base64')}`
  );
  const flock = new Flock('unread-test');
  flock.set(['e', 'session-s1'], true);
  flock.set(['m', 'session-s1', 'lastMessageAt'], 5000);
  flock.set(['m', 'session-s1', 'lastReadAt'], 5000);
  flock.commit();
  let appended = 0;
  await markSessionUnread(
    { sessionId: 's1' },
    {
      flock,
      client: {
        async append() {
          appended += 1;
          return { ok: true };
        },
      },
    },
  );
  assert.equal(appended, 1);
  assert.equal(flock.get(['m', 'session-s1', 'lastReadAt']), 4999);
});

test('listRegisteredTodayDates uses bounded range scan with includeRaw false and ignores non-today entries', () => {
  const flock = new Flock('today-bounded-scan');
  for (let i = 0; i < 200; i += 1) {
    flock.set(['e', `session-s-${i}`], true);
    flock.set(['m', `session-s-${i}`, 'title'], `Session ${i}`);
  }
  flock.set(['e', 'machine-m1'], true);
  flock.set(['m', 'machine-m1', 'name'], 'Mac');
  flock.set(['e', 'today-local%3Aalice-2026-11-27'], true);
  flock.set(['m', 'today-local%3Aalice-2026-11-29', 'userId'], 'local:alice');
  flock.set(['e', 'today-local%3Aalice-2026-11-28'], false);
  flock.set(['m', 'today-local%3Aalice-2026-11-28', 'userId'], 'local:alice');
  flock.set(['e', 'today-bob-2026-11-30'], true);

  const scanCalls = [];
  const originalScan = flock.scan.bind(flock);
  flock.scan = (options) => {
    const rows = originalScan(options);
    scanCalls.push({ options, rowCount: rows.length });
    return rows;
  };

  assert.deepEqual(listRegisteredTodayDates(flock, 'local:alice'), [
    '2026-11-29',
    '2026-11-27',
  ]);
  assert.equal(scanCalls.length, 2);
  for (const call of scanCalls) {
    assert.equal(call.options.includeRaw, false);
    assert.equal(call.options.prefix, undefined);
    assert.equal(call.options.start.kind, 'inclusive');
    assert.equal(call.options.end.kind, 'exclusive');
    assert.equal(call.options.start.key[1], 'today-local%3Aalice-');
    assert.equal(call.options.end.key[1], 'today-local%3Aalice.');
    assert.ok(call.rowCount <= 3, `unexpected scan rowCount ${call.rowCount}`);
  }
  assert.deepEqual(listRegisteredTodayDates(flock, ''), []);
});

test('session and machine :meta updates do not trigger Today meta scans or datesChanged events', async (t) => {
  t.mock.timers.enable({ apis: ['setTimeout'] });
  const metaFlock = new Flock('meta');
  metaFlock.set(['e', 'today-u-1-2026-11-29'], true);
  metaFlock.set(['m', 'today-u-1-2026-11-29', 'userId'], 'u-1');
  metaFlock.commit();

  const metaReplica = {
    flock: metaFlock,
    client: {
      async append() {
        return { ok: true };
      },
    },
  };
  const datesEvents = [];
  let wakeCalls = 0;
  const manager = createTodayManager({
    getWorkspace: () => 'ws-1',
    getMetaReplica: () => metaReplica,
    isMetaHealthy: () => true,
    getGrant: async () => {
      throw new Error('offline_in_test');
    },
    resolveSessionTitle: () => undefined,
    discardMetaReplica: () => {},
    observeMeta: (wake, filter) =>
      metaFlock.subscribe((batch) => {
        if (!filter || filter(batch)) {
          wakeCalls += 1;
          wake(batch);
        }
      }),
    emitPageUpdated: () => {},
    emitDatesChanged: (payload) => datesEvents.push(payload),
  });

  try {
    const listed = manager.listDates({ workspaceId: 'ws-1', userId: 'u-1' });
    assert.deepEqual(listed.dates, ['2026-11-29']);

    let scanCalls = 0;
    const originalScan = metaFlock.scan.bind(metaFlock);
    metaFlock.scan = (options) => {
      scanCalls += 1;
      return originalScan(options);
    };

    for (let i = 0; i < 10; i += 1) {
      metaFlock.set(['e', `session-s-${i}`], true);
      metaFlock.set(['m', `session-s-${i}`, 'title'], `Turn ${i}`);
      metaFlock.set(['m', 'machine-m1', 'name'], `Mac ${i}`);
      metaFlock.commit();
    }
    t.mock.timers.tick(500);
    assert.equal(wakeCalls, 0);
    assert.equal(scanCalls, 0);
    assert.equal(datesEvents.length, 0);

    assert.equal(
      metaBatchTouchesToday({
        events: [{ key: ['m', 'session-s-1', 'title'] }],
      }),
      false,
    );
    assert.equal(
      metaBatchTouchesToday({
        events: [{ key: ['e', 'today-u-1-2026-12-01'] }],
      }),
      true,
    );

    metaFlock.set(['e', 'today-u-1-2026-12-01'], true);
    metaFlock.set(['m', 'today-u-1-2026-12-01', 'userId'], 'u-1');
    metaFlock.commit();
    t.mock.timers.tick(250);

    assert.equal(wakeCalls >= 1, true);
    assert.ok(scanCalls >= 1);
    assert.deepEqual(datesEvents, [
      {
        workspaceId: 'ws-1',
        userId: 'u-1',
        dates: ['2026-12-01', '2026-11-29'],
      },
    ]);
  } finally {
    manager.closeAll();
  }
});
