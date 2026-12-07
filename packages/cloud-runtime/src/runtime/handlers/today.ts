import { createTodayManager } from '../today.ts';
import type { RuntimeContext } from './context.ts';

export function registerToday(ctx: RuntimeContext) {
  const { channel, state, getGrant } = ctx;
  const manager = createTodayManager({
    getWorkspace: () => state.workspace,
    getMetaReplica: () => state.metaReplica,
    isMetaHealthy: () => !state.unhealthy.has('meta'),
    getGrant,
    resolveSessionTitle: (sessionId) =>
      state.catalogs.get('meta')?.sessions.find((s) => s.id === sessionId)
        ?.title,
    discardMetaReplica: (flock) => ctx.discardReplica('meta', flock),
    observeMeta: (wake, filter) => ctx.observeMeta(wake, filter),
    emitPageUpdated: (payload) => channel.emit('todayPageUpdated', payload),
    emitDatesChanged: (payload) => channel.emit('todayDatesChanged', payload),
    emitDiagnostic: (stage, stream) =>
      channel.emit('diagnostic', { stage, stream }),
  });

  channel.handle('todayListDates', (args) => manager.listDates(args));
  channel.handle('todayOpenPage', (args) => manager.openPage(args));
  channel.handle('todayClosePage', (args) => {
    manager.closePage(args);
    return {};
  });
  channel.handle('todayCloseAll', () => {
    manager.closeAll();
    return {};
  });
  channel.handle('todayGetSubtree', (args) => manager.getSubtree(args));
  channel.handle('todayCommand', (args) => manager.runCommand(args));
  channel.handle('todayExtract', (args) => manager.extract(args));
  channel.handle('todayAppendSession', (args) =>
    manager.appendSessionToToday(args),
  );

  return {
    closeAll: () => manager.closeAll(),
  };
}
