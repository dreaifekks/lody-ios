import { referenceSpans } from '../../protocol/message-references.ts';
import type { MentionItem } from '../../models/mentions.ts';
import { forkableTurn, forkOnce, sessionActionMeta } from '../fork-session';
import { runGenerateSessionTitle } from '../generate-session-title';
import { machineRpc } from '../machine-rpc';
import type { Value } from '@loro-dev/flock-wasm/base64';
import { tabOwner } from '../directory-tab';
import { projectRows } from '../../protocol/catalog.ts';
import { buildConversationMarkdown } from '../../protocol/conversation-markdown.ts';
import { buildConversationShareMessages } from '../../protocol/conversation-share-image.ts';
import { resolveSessionWorkspacePath } from '../../protocol/session-workspace-path.ts';
import {
  archiveSession,
  setTabClosed,
  deleteSession,
  markSessionRead,
  markSessionUnread,
  pinSession,
  renameSession,
  setSessionOwner,
  unlinkPullRequest,
} from '../archive-session';
import {
  creationOptions,
  createSession,
  forgetCreation,
  machineMeta,
  readRoleTargetCapability,
} from '../create-session';
import { planCommand } from '../status-view.ts';
import { readWorkspaceProjects } from '../project-groups';
import { projectMcpKeyFromMeta, sessionMcpSelection } from '../mcp';
import { expandMentions } from '../mention-expansion';
import { expandShortcuts, shortcutAccess } from '../prompt-shortcuts';
import {
  checkTurnQuota,
  controlTurn,
  manageMessageQueue,
  actOnPendingInput,
  editSession,
  sessionDoc,
  readyHistory,
  sessionHistoryMetadata,
  releaseDeletedSessions,
  respondPermission,
  sendTurn,
  confirmTurn,
} from '../session';
import { wakeSessionReads } from '../session-read';
import {
  scopedWorkspaceGrant,
  type MetaReplica,
  type RuntimeContext,
} from './context.ts';
import type { registerMentions } from './mentions.ts';

const cleared = (value?: { value: string | null }) =>
  value === undefined ? undefined : value.value;

export function registerSessions(
  ctx: RuntimeContext,
  getMentions: ReturnType<typeof registerMentions>,
) {
  const { channel, state, getGrant } = ctx;
  let creating = false;
  const creationEndedSeq = new Map<string, number>();
  const creationConfirms = new Map<
    string,
    Promise<{ state: 'seen' | 'absent' | 'pending' | 'not_ready' }>
  >();
  function metaWrite(args: { workspaceId: string }, healthy = false) {
    if (
      args.workspaceId !== state.workspace ||
      !state.metaReplica ||
      (healthy && state.unhealthy.size)
    )
      throw new Error('metadata_not_ready');
    return state.metaReplica;
  }
  function republish(replica: MetaReplica, rooms?: readonly string[]) {
    if (state.metaReplica !== replica) return;
    if (rooms?.length && ctx.projectMetaRooms) {
      ctx.projectMetaRooms(replica.flock, rooms);
    } else if (ctx.projectMeta) {
      ctx.projectMeta(replica.flock);
    } else {
      state.catalogs.set(
        'meta',
        projectRows(replica.flock.scan({ includeRaw: false }), 'meta'),
      );
    }
    ctx.publish();
  }
  const forkAttempts = new Map<string, 'created' | 'rejected' | 'unknown'>();
  const titleGenerations = new Map<
    string,
    { workspaceId: string; controller: AbortController }
  >();
  const abortForeignTitleGenerations = (activeWorkspaceId: string) => {
    for (const [key, entry] of titleGenerations) {
      if (entry.workspaceId !== activeWorkspaceId) {
        titleGenerations.delete(key);
        entry.controller.abort('cancelled');
      }
    }
  };
  channel.handle('forgetPendingInput', async ({ sessionId, inputId }) => {
    if (!state.workspace || !state.userId) throw new Error('workspace_changed');
    await actOnPendingInput(sessionId, inputId, 'forget');
    return {};
  });
  channel.handle('retryPendingInput', async ({ sessionId, inputId }) => {
    if (!state.workspace || !state.userId) throw new Error('workspace_changed');
    const workspace = state.workspace,
      userId = state.userId;
    return actOnPendingInput(sessionId, inputId, 'retry', () => {
      if (state.workspace !== workspace || state.userId !== userId)
        throw new Error('workspace_changed');
      const replica = state.metaReplica;
      if (!replica) throw new Error('metadata_not_ready');
      const room = `session-${sessionId}`;
      const meta = sessionActionMeta(
        replica.flock.get(['m', room]),
        replica.flock.scan({ prefix: ['m', room] }),
        replica.flock.get(['e', room]),
      );
      if (
        !meta ||
        meta.isArchived ||
        !meta.machineId ||
        (meta.historyBackend &&
          meta.historyBackend !== 'loro' &&
          meta.historyBackend !== 'roost')
      )
        throw new Error('session_not_ready');
      return {
        userId,
        machineId: meta.machineId,
        latestUserMsgId:
          typeof meta.latestUserMsgId === 'string'
            ? meta.latestUserMsgId
            : undefined,
        missingHistory:
          meta.lastMissingHistoryUserMsgId === inputId ||
          meta.missingHistoryUserMsgIds?.[inputId] === true,
        historyBackend:
          meta.historyBackend === 'roost'
            ? ('roost' as const)
            : ('loro' as const),
      };
    });
  });
  channel.handle('forkSession', async (args) => {
    const replica = metaWrite(args, true);
    if (!state.userId) return { state: 'rejected' };
    const room = `session-${args.sourceSessionId}`;
    const meta = sessionActionMeta(
      replica.flock.get(['m', room]),
      replica.flock.scan({ prefix: ['m', room] }),
      replica.flock.get(['e', room]),
    );
    const capability =
      meta &&
      (state.machineReplicas
        .get(meta.machineId)
        ?.get(['acpCapability', meta.agentConfigId]) as
        Record<string, any> | undefined);
    const history = sessionHistoryMetadata(args.sourceSessionId) as
      Record<string, any>[] | undefined;
    if (
      !meta ||
      !history ||
      !forkableTurn(history, meta, capability, args.sourceTurnId)
    )
      return { state: 'rejected' };
    if (args.action === 'read') return { state: 'ready' };
    const target = args.targetSessionId;
    if (!target || target === args.sourceSessionId)
      return { state: 'rejected' };
    const key = `${state.workspace}:${target}`;
    const request = {
      sourceSessionId: args.sourceSessionId,
      sourceTurnId: args.sourceTurnId,
      targetSessionId: target,
      requestedByUserId: state.userId,
    };
    return forkOnce(forkAttempts, key, request, () =>
      machineRpc(
        state.workspace,
        meta.machineId,
        'session/fork',
        request,
        getGrant,
        AbortSignal.timeout(120_000),
      ),
    );
  });
  function readTabContext(replica: MetaReplica, parentSessionId: string) {
    const owner = tabOwner(parentSessionId, (id) => {
      const room = `session-${id}`;
      if (replica.flock.get(['e', room]) === false) return undefined;
      const base = replica.flock.get(['m', room]);
      const rows = replica.flock.scan({ prefix: ['m', room] });
      if (!base && !rows.length) return undefined;
      const value = {
        ...(base && typeof base === 'object' && !Array.isArray(base)
          ? base
          : {}),
      } as Record<string, Value | undefined>;
      for (const row of rows)
        if (row.key.length === 3 && typeof row.key[2] === 'string')
          value[row.key[2]] = row.value;
      return value;
    });
    const ownerRoom = `session-${owner.id}`;
    const session =
      state.catalogs.get('meta')?.sessions.find((s) => s.id === owner.id) ??
      (replica.flock.get(['e', ownerRoom]) === true
        ? projectRows(
            [
              { key: ['e', ownerRoom], value: true },
              ...replica.flock.scan({
                prefix: ['m', ownerRoom],
                includeRaw: false,
              }),
            ],
            'meta',
          ).sessions.find((s) => s.id === owner.id)
        : undefined);
    if (!session) return undefined;
    return {
      owner,
      session,
      tabContext: {
        parentSessionId: owner.id,
        projectId: session.projectId,
        project: owner.value.project as Value | undefined,
        repoFullName: owner.value.repoFullName as Value | undefined,
        baseBranch: owner.value.baseBranch as Value | undefined,
        projectRun: owner.value.projectRun as Value | undefined,
      },
    };
  }
  async function waitCatchUp(modes: readonly string[]) {
    const pending = modes.flatMap((mode) => {
      const waiting =
        mode === 'meta'
          ? state.unhealthy.has('meta') || !state.metaReplica
          : state.unhealthy.has(mode) || !state.machineReplicas.has(mode);
      const wait = waiting ? state.catchingUp?.get(mode) : undefined;
      return wait ? [wait] : [];
    });
    if (!pending.length) return;
    let timer: ReturnType<typeof setTimeout> | undefined;
    await Promise.race([
      Promise.all(pending),
      new Promise<void>((resolve) => {
        timer = setTimeout(resolve, 3000);
      }),
    ]);
    if (timer !== undefined) clearTimeout(timer);
  }
  const transientCreateError = (error: unknown) =>
    error instanceof Error &&
    ['network_error', 'timeout', 'rate_limited'].includes(error.message);
  channel.handle('createTab', async (args) => {
    if (args.workspaceId !== state.workspace)
      return { state: 'rejected', reason: 'connection_switched' };
    if (creating || !state.userId)
      return { state: 'rejected', reason: 'metadata_not_ready' };
    await waitCatchUp(['meta']);
    if (args.workspaceId !== state.workspace)
      return { state: 'rejected', reason: 'connection_switched' };
    if (
      creating ||
      !state.userId ||
      !state.metaReplica ||
      state.unhealthy.has('meta')
    )
      return { state: 'rejected', reason: 'metadata_not_ready' };
    const initialResolved = readTabContext(
      state.metaReplica,
      args.parentSessionId,
    );
    if (!initialResolved) return { state: 'rejected' };
    await waitCatchUp([initialResolved.session.machineId]);
    if (args.workspaceId !== state.workspace)
      return { state: 'rejected', reason: 'connection_switched' };
    if (
      creating ||
      !state.userId ||
      !state.metaReplica ||
      state.unhealthy.has('meta')
    )
      return { state: 'rejected', reason: 'metadata_not_ready' };
    const replica = state.metaReplica;
    const resolved = readTabContext(replica, args.parentSessionId);
    if (!resolved) return { state: 'rejected' };
    if (
      state.unhealthy.has(resolved.session.machineId) ||
      (!state.machineReplicas.has(resolved.session.machineId) &&
        replica.flock.get(['e', `machine-${resolved.session.machineId}`]) ===
          true)
    )
      return { state: 'rejected', reason: 'machine_not_ready' };
    creating = true;
    try {
      const { owner, session, tabContext } = resolved;
      const options = creationOptions(
        undefined,
        replica.flock,
        state.machineReplicas,
      );
      const agent = options.agents.find(
        (a) =>
          a.machineId === session.machineId &&
          (owner.value.agentConfigId
            ? a.id === owner.value.agentConfigId
            : a.cliType === session.cliType &&
              a.agentType === session.agentType),
      );
      if (!agent) return { state: 'rejected' };
      const result = await createSession(
        {
          workspaceId: args.workspaceId,
          sessionId: args.sessionId,
          machineId: agent.machineId,
          agentConfigId: agent.id,
          userId: state.userId,
          preferRoost: args.preferRoost,
          title: args.title,
          billingEntitlement: args.billingEntitlement,
          tabContext,
        },
        options,
        replica,
        getGrant,
        undefined,
        undefined,
        () => ctx.warmSession?.(args.sessionId),
      );
      if (result.state === 'created') {
        republish(replica, [`session-${args.sessionId}`]);
        wakeSessionReads();
      }
      return result;
    } catch (error) {
      if (error instanceof Error && error.message === 'session_already_exists')
        return { state: 'unknown' };
      if (transientCreateError(error))
        return { state: 'rejected', reason: 'metadata_not_ready' };
      return { state: 'rejected' };
    } finally {
      creating = false;
      if (ctx.nextMetaReadSeq) {
        creationEndedSeq.set(
          `${args.workspaceId}\0${args.sessionId}`,
          ctx.nextMetaReadSeq(),
        );
      }
    }
  });
  channel.handle('createSession', async (args) => {
    if (args.workspaceId !== state.workspace)
      return { state: 'rejected', reason: 'connection_switched' };
    if (creating) return { state: 'rejected', reason: 'metadata_not_ready' };
    await waitCatchUp(['meta']);
    if (args.workspaceId !== state.workspace)
      return { state: 'rejected', reason: 'connection_switched' };
    if (!state.metaReplica || state.unhealthy.has('meta'))
      return { state: 'rejected', reason: 'metadata_not_ready' };
    await waitCatchUp([args.machineId]);
    if (args.workspaceId !== state.workspace)
      return { state: 'rejected', reason: 'connection_switched' };
    if (creating) return { state: 'rejected', reason: 'metadata_not_ready' };
    if (!state.metaReplica || state.unhealthy.has('meta'))
      return { state: 'rejected', reason: 'metadata_not_ready' };
    const replica = state.metaReplica;
    if (
      state.unhealthy.has(args.machineId) ||
      (!state.machineReplicas.has(args.machineId) &&
        replica.flock.get(['e', `machine-${args.machineId}`]) === true)
    )
      return { state: 'rejected', reason: 'machine_not_ready' };
    creating = true;
    try {
      const resolvedTab = args.parentSessionId
        ? readTabContext(replica, args.parentSessionId)
        : undefined;
      if (
        args.parentSessionId &&
        (!resolvedTab || resolvedTab.session.machineId !== args.machineId)
      )
        return { state: 'rejected' };
      const tabContext = resolvedTab?.tabContext;
      // A multi-repository project: read the group fresh; its run picks the machine's agents.
      const workspace = state.workspace;
      const group =
        !tabContext && args.projectGroupId
          ? (
              await readWorkspaceProjects(
                workspace,
                getGrant,
                AbortSignal.timeout(30000),
                () =>
                  state.workspace === workspace
                    ? state.workspaceReplica
                    : undefined,
              )
            ).find((project) => project.id === args.projectGroupId)
          : undefined;
      if (
        !tabContext &&
        args.projectGroupId &&
        (!group || state.workspace !== workspace)
      )
        return { state: 'rejected' };
      const options = creationOptions(
        tabContext || group ? undefined : args.projectId,
        replica.flock,
        state.machineReplicas,
      );
      const sources = tabContext ? undefined : ctx.statusSources?.();
      const [order] = sources
        ? planCommand(sources, {
            type: 'newSessionOrder',
            sessionId: args.sessionId,
          })
        : [];
      const result = await createSession(
        tabContext
          ? {
              ...args,
              projectId: undefined,
              branch: undefined,
              tabContext,
            }
          : group
            ? { ...args, projectId: undefined }
            : args,
        options,
        replica,
        getGrant,
        group,
        order?.type === 'session' ? order.patch.orderKey : undefined,
        () => ctx.warmSession?.(args.sessionId),
      );
      if (result.state === 'created') {
        republish(replica, [`session-${args.sessionId}`]);
        wakeSessionReads();
      }
      return result;
    } catch (error) {
      if (error instanceof Error && error.message === 'session_already_exists')
        return { state: 'unknown' };
      if (
        transientCreateError(error) ||
        (error instanceof Error && error.message === 'metadata_not_ready')
      )
        return { state: 'rejected', reason: 'metadata_not_ready' };
      return { state: 'rejected' };
    } finally {
      creating = false;
      if (ctx.nextMetaReadSeq) {
        creationEndedSeq.set(
          `${args.workspaceId}\0${args.sessionId}`,
          ctx.nextMetaReadSeq(),
        );
      }
    }
  });
  channel.handle('confirmSessionCreation', async (args) => {
    const key = `${args.workspaceId}\0${args.sessionId}`;
    const checkNow = ():
      | { state: 'not_ready' | 'pending' | 'seen' | 'absent' }
      | { state: 'needs_sync'; requiredSeq: number } => {
      if (
        args.workspaceId !== state.workspace ||
        !state.metaReplica ||
        state.unhealthy.size
      )
        return { state: 'not_ready' };
      if (creating) return { state: 'pending' };
      if (
        state.metaReplica.flock.get(['e', `session-${args.sessionId}`]) !==
        undefined
      ) {
        creationEndedSeq.delete(key);
        return { state: 'seen' };
      }
      const requiredSeq = creationEndedSeq.get(key);
      const confirmedSeq = ctx.metaConfirmedReadSeq?.() ?? 0;
      if (requiredSeq !== undefined && confirmedSeq < requiredSeq) {
        return { state: 'needs_sync', requiredSeq };
      }
      if (
        requiredSeq === undefined &&
        ctx.metaConfirmedReadSeq &&
        confirmedSeq <= 0
      ) {
        return { state: 'needs_sync', requiredSeq: 1 };
      }
      creationEndedSeq.delete(key);
      forgetCreation(args.sessionId);
      return { state: 'absent' };
    };
    const initial = checkNow();
    if (initial.state !== 'needs_sync') return initial;
    const existing = creationConfirms.get(key);
    if (existing) return existing;
    const run = (async (): Promise<{
      state: 'seen' | 'absent' | 'pending' | 'not_ready';
    }> => {
      if (ctx.syncMetaForConfirmation) {
        await ctx.syncMetaForConfirmation(
          args.workspaceId,
          initial.requiredSeq,
        );
      }
      const after = checkNow();
      return after.state === 'needs_sync' ? { state: 'pending' } : after;
    })().finally(() => {
      if (creationConfirms.get(key) === run) creationConfirms.delete(key);
    });
    creationConfirms.set(key, run);
    return run;
  });
  channel.handle('confirmSessionTurn', async (args) => {
    if (
      !state.metaReplica ||
      state.unhealthy.size ||
      !sessionDoc(args.sessionId)
    )
      return { state: 'not_ready' };
    const result = confirmTurn(args);
    if (result.state === 'queued')
      await ctx.markDispatch(args.sessionId, args.id, true);
    if (result.state === 'uploaded' && result.undispatched) {
      const room = `session-${args.sessionId}`;
      const meta = state.metaReplica?.flock;
      const pointer =
        meta?.get(['m', room, 'latestUserMsgId']) ??
        (meta?.get(['m', room]) as Record<string, unknown> | undefined)
          ?.latestUserMsgId;
      if (pointer !== args.id) await ctx.markDispatch(args.sessionId, args.id);
    }
    if (result.state === 'uploaded' || result.state === 'queued')
      return { state: 'seen', delivery: result.state };
    return result;
  });
  channel.handle('deleteSession', async (args) => {
    const replica = metaWrite(args, true);
    const sessionIds = await deleteSession(args, replica);
    if (state.metaReplica === replica) releaseDeletedSessions(sessionIds);
    republish(replica);
    return { sessionIds };
  });
  channel.handle('archiveSession', async (args) => {
    const replica = metaWrite(args);
    await archiveSession(args, replica, state.machineReplicas, getGrant);
    republish(replica);
    return {};
  });
  channel.handle('setTabClosed', async (args) => {
    const replica = metaWrite(args);
    await setTabClosed(args, replica);
    republish(replica);
    return {};
  });
  channel.handle('unlinkPullRequest', async (args) => {
    const replica = metaWrite(args);
    await unlinkPullRequest(args, replica);
    republish(replica);
    return {};
  });
  channel.handle('pinSession', async (args) => {
    const replica = metaWrite(args);
    await pinSession(args, replica);
    republish(replica);
    return {};
  });
  channel.handle('markSessionRead', async (args) => {
    const replica = metaWrite(args);
    const patch = await markSessionRead(args, replica);
    if (patch) {
      if (
        state.metaReplica === replica &&
        ctx.patchMetaSession?.(replica.flock, args.sessionId, patch)
      ) {
        ctx.publish();
      } else {
        republish(replica);
      }
    }
    return {};
  });
  channel.handle('markSessionUnread', async (args) => {
    const replica = metaWrite(args);
    await markSessionUnread(args, replica);
    republish(replica);
    return {};
  });
  channel.handle('renameSession', async (args) => {
    const replica = metaWrite(args);
    await renameSession(args, replica);
    republish(replica);
    return {};
  });
  channel.handle('generateSessionTitle', async (args) => {
    if (args.action === 'cancel') {
      const active = titleGenerations.get(args.requestId);
      if (active) {
        titleGenerations.delete(args.requestId);
        active.controller.abort('cancelled');
      }
      return { state: 'failed' as const, code: 'cancelled' as const };
    }
    abortForeignTitleGenerations(args.workspaceId);
    const replica = metaWrite(args);
    const meta = metaOf(replica.flock, `session-${args.sessionId}`);
    if (!meta) {
      return { state: 'failed' as const, code: 'session_not_found' as const };
    }
    const machineId = text(meta.machineId) || undefined;
    const capabilities = machineId
      ? (machineMeta(replica.flock, machineId).protocolCapabilities as
          Record<string, unknown> | undefined)
      : undefined;
    const workspaceId = args.workspaceId;
    const userId = state.userId;
    const controller = new AbortController();
    const requestKey = args.requestId;
    if (requestKey) {
      titleGenerations.get(requestKey)?.controller.abort('cancelled');
      titleGenerations.set(requestKey, { workspaceId, controller });
    }
    try {
      const outcome = await runGenerateSessionTitle({
        sessionId: args.sessionId,
        machineId,
        archived: meta.isArchived === true,
        requestedByUserId: userId,
        capabilities,
        signal: controller.signal,
        callRpc: (targetMachineId, params, signal, timeoutMs) =>
          machineRpc(
            workspaceId,
            targetMachineId,
            'session/generate-title',
            params,
            scopedWorkspaceGrant(ctx, workspaceId, userId),
            signal,
            undefined,
            timeoutMs,
          ),
      });
      if (state.workspace !== workspaceId) {
        return { state: 'failed' as const, code: 'cancelled' as const };
      }
      return outcome;
    } finally {
      if (
        requestKey &&
        titleGenerations.get(requestKey)?.controller === controller
      ) {
        titleGenerations.delete(requestKey);
      }
    }
  });
  channel.handle('setSessionOwner', async (args) => {
    const replica = metaWrite(args);
    await setSessionOwner(args, replica);
    republish(replica);
    return {};
  });
  /** Metadata may be one legacy object or per-field rows; see `sessionActionMeta`. */
  function metaOf(flock: MetaReplica['flock'], room: string) {
    return sessionActionMeta(
      flock.get(['m', room]),
      flock.scan({ prefix: ['m', room] }),
      flock.get(['e', room]),
    );
  }
  const text = (value: unknown) =>
    typeof value === 'string' ? value.trim() : '';
  channel.handle('sessionWorkspacePath', (args) => {
    const { flock } = metaWrite(args);
    const meta = metaOf(flock, `session-${args.sessionId}`);
    if (!meta) throw new Error('session_not_found');
    const machineId = text(meta.machineId);
    const project = (meta.project ?? {}) as Record<string, unknown>;
    const machine = machineId
      ? state.machineReplicas.get(machineId)
      : undefined;
    const localId =
      project.kind === 'local' ? text(project.localProjectId) : '';
    const local = localId ? machine?.get(['localProject', localId]) : undefined;
    const legacy = machineId
      ? metaOf(flock, `machine-${machineId}`)?.workspacePaths
      : undefined;
    return {
      path: resolveSessionWorkspacePath({
        sessionId: args.sessionId,
        ownerSessionId: text(meta.parentSessionId) || undefined,
        isWorktree: meta.isWorktree === true,
        dotlodyPath: text(machine?.get(['dotlodyPath'])) || null,
        localProjectRootPath:
          local && typeof local === 'object' && !Array.isArray(local)
            ? text((local as Record<string, unknown>).rootPath) || null
            : null,
        repoFullName:
          (project.kind === 'github'
            ? text(project.repoFullName)
            : text(project.githubRepoFullName)) ||
          text(meta.repoFullName) ||
          null,
        legacyWorkspacePath:
          legacy && typeof legacy === 'object'
            ? text((legacy as Record<string, unknown>)[args.sessionId]) || null
            : null,
      }),
    };
  });
  channel.handle('conversationMarkdown', async (args) => {
    const { flock } = metaWrite(args);
    const meta = metaOf(flock, `session-${args.sessionId}`);
    if (!meta) throw new Error('session_not_found');
    const history = await readyHistory(args.sessionId);
    if (!history.length) return { state: 'empty' as const };
    const project = (meta.project ?? {}) as Record<string, unknown>;
    // Web `conversationCopySource`: `owner/repo · branch` provenance for the header.
    const repo =
      (project.kind === 'github'
        ? text(project.repoFullName)
        : text(project.githubRepoFullName)) || text(meta.repoFullName);
    const last = history.at(-1);
    const { markdown, stats } = buildConversationMarkdown({
      workspaceId: args.workspaceId,
      history,
      title: text(meta.title) || undefined,
      source:
        [repo, text(meta.branchName)].filter(Boolean).join(' \u00b7 ') ||
        undefined,
      participants: args.participants,
      incompleteFinalResponse:
        last?.role === 'assistant' && !last.finished
          ? args.incompleteNotice
          : undefined,
    });
    return {
      state: 'ready' as const,
      markdown,
      estimatedTokens: stats.estimatedTokens,
      overBudget: stats.overBudget,
      toolCallsCollapsed: stats.toolCallsCollapsed,
      thinkingTruncated: stats.thinkingTruncated,
      terminalTrimmed:
        stats.terminalOutputOmitted || stats.terminalOutputTruncated,
      toolResultsTruncated: stats.toolResultsTruncated,
    };
  });
  channel.handle('conversationShareMessages', async (args) => {
    const { flock } = metaWrite(args);
    const meta = metaOf(flock, `session-${args.sessionId}`);
    if (!meta) throw new Error('session_not_found');
    const history = await readyHistory(args.sessionId);
    const messages = buildConversationShareMessages(history);
    if (!messages.length) return { state: 'empty' as const };
    const cliType = text(meta.cliType) || undefined;
    const agentType = text(meta.agentType) || undefined;
    const machineId = text(meta.machineId);
    const agentConfigId = text(meta.agentConfigId);
    let agentName: string | undefined;
    if (cliType === 'custom' && agentConfigId) {
      const fromMachine = machineId
        ? state.machineReplicas
            .get(machineId)
            ?.get(['agentConfig', agentConfigId])
        : undefined;
      const fromMeta = metaOf(flock, `agent-${agentConfigId}`);
      const candidate =
        fromMachine &&
        typeof fromMachine === 'object' &&
        !Array.isArray(fromMachine)
          ? (fromMachine as Record<string, unknown>)
          : fromMeta;
      agentName = text(candidate?.name) || undefined;
    }
    return {
      state: 'ready' as const,
      ...(text(meta.title) ? { title: text(meta.title) } : {}),
      ...(text(meta.createdAt) ? { createdAt: text(meta.createdAt) } : {}),
      ...(cliType ? { cliType } : {}),
      ...(agentType ? { agentType } : {}),
      ...(agentName ? { agentName } : {}),
      messages,
    };
  });
  channel.handle('respondPermission', respondPermission);
  channel.handle('controlTurn', (args) => {
    const flock = state.metaReplica?.flock;
    const capabilities = flock
      ? machineMeta(flock, args.machineId).protocolCapabilities
      : undefined;
    const supportsOperationInbox =
      !!capabilities &&
      typeof capabilities === 'object' &&
      Number((capabilities as Record<string, unknown>).operationInbox) >= 1;
    return controlTurn(args, { supportsOperationInbox });
  });
  channel.handle('manageMessageQueue', (wire) => {
    if (wire.action !== 'save') {
      return manageMessageQueue(wire);
    }
    if (!state.metaReplica) {
      return { state: 'rejected' as const, reason: 'metadata_not_ready' };
    }
    const room = `session-${wire.sessionId}`;
    const flock = state.metaReplica.flock;
    const meta = sessionActionMeta(
      flock.get(['m', room]),
      flock.scan({ prefix: ['m', room] }),
      flock.get(['e', room]),
    );
    if (!meta) {
      return { state: 'rejected' as const, reason: 'session_not_ready' };
    }
    const sourceWorkspace = state.workspace;
    const source = {
      workspaceId: sourceWorkspace,
      sessionId: wire.sessionId,
      userId: wire.userId,
      cliType: typeof meta.cliType === 'string' ? meta.cliType : undefined,
      agentType:
        typeof meta.agentType === 'string' ? meta.agentType : undefined,
    };
    const expands =
      wire.text.includes('$') ||
      wire.text.includes('@session:') ||
      wire.text.includes('@role:') ||
      wire.text.includes('/shortcut:');
    const saveSignal = AbortSignal.timeout(expands ? 75_000 : 45_000);
    const access = shortcutAccess(
      sourceWorkspace,
      state.userId,
      scopedWorkspaceGrant(ctx, sourceWorkspace, state.userId),
      AbortSignal.any([saveSignal, AbortSignal.timeout(30000)]),
    );
    return manageMessageQueue(
      {
        ...wire,
        modelId: cleared(wire.modelId),
        reasoningEffort: cleared(wire.reasoningEffort),
        agentRoleId: cleared(wire.agentRoleId),
        machineId:
          typeof meta.machineId === 'string' ? meta.machineId : undefined,
        agentConfigId:
          typeof meta.agentConfigId === 'string'
            ? meta.agentConfigId
            : undefined,
      },
      async (inputText) => {
        const items: MentionItem[] = [];
        const expanded = await expandShortcuts(
          inputText,
          access.list,
          access.read,
          (part) =>
            expandMentions(part, async (category) => {
              const catalog = await getMentions({ ...source, category });
              items.push(...catalog.items);
              return catalog;
            }),
        );
        return { text: expanded, spans: referenceSpans(expanded, items) };
      },
      saveSignal,
      () =>
        state.workspace === sourceWorkspace
          ? state.workspaceReplica
          : undefined,
    );
  });
  channel.handle('checkTurnQuota', checkTurnQuota);
  channel.handle('editSession', (args) => {
    if (!state.metaReplica || state.unhealthy.size)
      return { state: 'not_sent', reason: 'metadata_not_ready' };
    const room = `session-${args.sessionId}`;
    const flock = state.metaReplica.flock;
    const meta = sessionActionMeta(
      flock.get(['m', room]),
      flock.scan({ prefix: ['m', room] }),
      flock.get(['e', room]),
    );
    if (!meta) return { state: 'not_sent', reason: 'session_not_ready' };
    const capability = state.machineReplicas
      .get(meta.machineId)
      ?.get(['acpCapability', meta.agentConfigId]) as
      Record<string, any> | undefined;
    return editSession(args, meta, capability);
  });
  channel.handle('sendTurn', (wire) => {
    if (!state.metaReplica)
      return { state: 'not_sent', reason: 'metadata_not_ready' };
    // A Role binds the session's own Agent Config, read from metadata, never the wire.
    const room = `session-${wire.sessionId}`;
    const flock = state.metaReplica.flock;
    const meta = sessionActionMeta(
      flock.get(['m', room]),
      flock.scan({ prefix: ['m', room] }),
      flock.get(['e', room]),
    );
    if (!meta) return { state: 'not_sent', reason: 'session_not_ready' };
    const agentConfigId =
      typeof meta?.agentConfigId === 'string' ? meta.agentConfigId : undefined;
    const roleCapability = agentConfigId
      ? readRoleTargetCapability(
          state.machineReplicas?.get(wire.machineId),
          agentConfigId,
          { cliType: wire.cliType, agentType: wire.agentType },
        )
      : undefined;
    const paSetting = state.hebi8Pa;
    const isPaSession =
      wire.isPaSession === true ||
      (Boolean(paSetting?.paSessionId) &&
        wire.sessionId === paSetting?.paSessionId);
    const paHoldMs =
      wire.paHoldMs !== undefined ? wire.paHoldMs : paSetting?.holdMs;
    const args = {
      ...wire,
      modelId: cleared(wire.modelId),
      reasoningEffort: cleared(wire.reasoningEffort),
      agentRoleId: cleared(wire.agentRoleId),
      agentConfigId,
      roleCapability,
      isPaSession,
      paHoldMs,
    };
    const sourceWorkspace = state.workspace;
    const source = {
      workspaceId: sourceWorkspace,
      sessionId: args.sessionId,
      userId: args.userId ?? '',
      cliType: args.cliType,
      agentType: args.agentType,
    };
    const wireText = typeof wire.text === 'string' ? wire.text : '';
    const expands =
      wireText.includes('$') ||
      wireText.includes('@session:') ||
      wireText.includes('@role:') ||
      wireText.includes('/shortcut:');
    // Keep internal JS send budget strictly below the host Bridge timeout (90s / 120s).
    const sendSignal = AbortSignal.timeout(expands ? 105_000 : 75_000);
    const access = shortcutAccess(
      sourceWorkspace,
      state.userId,
      scopedWorkspaceGrant(ctx, sourceWorkspace, state.userId),
      AbortSignal.any([sendSignal, AbortSignal.timeout(30000)]),
    );
    const scoped = () => {
      if (state.workspace !== sourceWorkspace || state.userId !== args.userId)
        throw new Error('workspace_changed');
    };
    const machineRoom = `machine-${args.machineId}`;
    const protocolCapabilities = (state.metaReplica.flock.get([
      'm',
      machineRoom,
      'protocolCapabilities',
    ]) ??
      (
        state.metaReplica.flock.get(['m', machineRoom]) as
          Record<string, any> | undefined
      )?.protocolCapabilities) as Record<string, number> | undefined;
    return sendTurn(
      args,
      async (text) => {
        const items: MentionItem[] = [];
        const expand = (part: string) =>
          expandMentions(
            part,
            async (category) => {
              const catalog = await getMentions({ ...source, category });
              items.push(...catalog.items);
              return catalog;
            },
            sourceWorkspace,
          );
        const expanded = await expandShortcuts(
          text,
          access.list,
          access.read,
          expand,
        );
        return {
          text: expanded,
          spans: referenceSpans(expanded, items, sourceWorkspace),
        };
      },
      async (persisted) => {
        scoped();
        const projectKey = projectMcpKeyFromMeta(meta.project, meta.machineId);
        const ids = await sessionMcpSelection(
          sourceWorkspace,
          scopedWorkspaceGrant(ctx, sourceWorkspace, state.userId),
          persisted,
          AbortSignal.any([
            sendSignal,
            AbortSignal.timeout(state.workspaceReplica ? 8000 : 15000),
          ]),
          () =>
            state.workspace === sourceWorkspace
              ? state.workspaceReplica
              : undefined,
          projectKey,
        );
        scoped();
        return ids;
      },
      sendSignal,
      () =>
        state.workspace === sourceWorkspace
          ? state.workspaceReplica
          : undefined,
      protocolCapabilities,
    );
  });
}
