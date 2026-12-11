import { z } from 'zod/v4';
import { PaReplyTo } from './pa.ts';
import { ScheduleRule as ScheduleRuleRef } from './schedules.ts';

const workspaceId = z.string().min(1);
const sessionId = z.string().min(1);
const blocks = z.array(z.record(z.string(), z.unknown()));

export const BillingEntitlement = z
  .object({
    effectivePlanTier: z.enum(['free', 'plus', 'enterprise']),
    checkoutPending: z.boolean(),
  })
  .meta({ id: 'BillingEntitlement' });

export const QuotaReason = z
  .enum([
    'workspace_payment_required',
    'free_session_limit_reached',
    'free_session_turn_limit_reached',
  ])
  .meta({ id: 'QuotaReason' });

export const CreateSessionRejectReason = z
  .enum([
    'workspace_payment_required',
    'free_session_limit_reached',
    'free_session_turn_limit_reached',
    'metadata_not_ready',
    'machine_not_ready',
    'connection_switched',
  ])
  .meta({ id: 'CreateSessionRejectReason' });

// Absent keeps the session's previous value; a boxed null clears it. The host
// folds a bare JSON null into absent, so the null travels inside the box.
export const ClearableString = z
  .object({ value: z.string().nullable() })
  .meta({ id: 'ClearableString' });

export const CreateTabParams = z
  .object({
    workspaceId,
    sessionId: z.string().uuid(),
    parentSessionId: z.string().min(1),
    preferRoost: z.boolean().optional(),
    title: z.string().min(1).max(200),
    /** A Tab is a session: the free-plan session quota applies as on Web (null fails open). */
    billingEntitlement: BillingEntitlement.nullable(),
  })
  .meta({ id: 'CreateTabParams' });

export const CreateSessionParams = z
  .object({
    workspaceId,
    projectId: z.string().optional(),
    sessionId: z.string(),
    machineId: z.string(),
    agentConfigId: z.string(),
    userId: z.string(),
    preferRoost: z.boolean().optional(),
    title: z.string(),
    branch: z.string().optional(),
    /** Local projects: start in a new git worktree (web `project.useWorktree`). */
    useWorktree: z.boolean().optional(),
    /** Provenance only (web): the Role this session starts as, frozen at its revision. */
    agentRoleId: z.string().min(1).optional(),
    agentRoleRevision: z.number().int().positive().optional(),
    /**
     * Start in a multi-repository project (web Project group): the runtime reads the
     * group fresh and writes its `projectRun` snapshot. `projectId` is then omitted.
     */
    projectGroupId: z.string().uuid().optional(),
    /** Root conversation of a shared-directory Tab; the runtime copies its directory context from meta. */
    parentSessionId: z.string().min(1).optional(),
    billingEntitlement: BillingEntitlement.nullable(),
  })
  .meta({ id: 'CreateSessionParams' });

export const CreatedSession = z
  .object({
    id: z.string(),
    machineId: z.string(),
    title: z.string(),
    status: z.string(),
    archived: z.boolean(),
    pinned: z.boolean(),
    projectId: z.string(),
    parentSessionId: z.string().optional(),
    createdAt: z.string(),
    cliType: z.string().optional(),
    agentType: z.string().optional(),
  })
  .meta({ id: 'CreatedSession' });

export const CreateSessionResult = z
  .discriminatedUnion('state', [
    z.object({ state: z.literal('created'), session: CreatedSession }),
    z.object({
      state: z.literal('unknown'),
      session: CreatedSession.optional(),
    }),
    z.object({
      state: z.literal('rejected'),
      reason: CreateSessionRejectReason.optional(),
    }),
  ])
  .meta({ id: 'CreateSessionResult' });

export const DeleteSessionParams = z
  .object({ workspaceId, sessionId, sessionIds: z.array(z.string()) })
  .meta({ id: 'DeleteSessionParams' });

export const DeleteSessionResult = z
  .object({ sessionIds: z.array(z.string()) })
  .meta({ id: 'DeleteSessionResult' });

export const ArchiveSessionParams = z
  .object({ workspaceId, sessionId, archived: z.boolean() })
  .meta({ id: 'ArchiveSessionParams' });

export const SetTabClosedParams = z
  .object({ workspaceId, sessionId, closed: z.boolean() })
  .meta({ id: 'SetTabClosedParams' });

export const UnlinkPullRequestParams = z
  .object({ workspaceId, sessionId, url: z.string() })
  .meta({ id: 'UnlinkPullRequestParams' });

export const PinSessionParams = z
  .object({ workspaceId, sessionId, pinned: z.boolean() })
  .meta({ id: 'PinSessionParams' });

export const MarkSessionReadParams = z
  .object({
    workspaceId,
    sessionId,
    lastReadAt: z.number().optional(),
    seenFailedUserMsgId: z.string().min(1).optional(),
  })
  .refine(
    (value) =>
      value.lastReadAt !== undefined || value.seenFailedUserMsgId !== undefined,
    { message: 'markSessionRead requires lastReadAt or seenFailedUserMsgId' },
  )
  .meta({ id: 'MarkSessionReadParams' });

export const MarkSessionUnreadParams = z
  .object({ workspaceId, sessionId })
  .meta({ id: 'MarkSessionUnreadParams' });

export const RenameSessionParams = z
  .object({ workspaceId, sessionId, title: z.string() })
  .meta({ id: 'RenameSessionParams' });

export const GenerateSessionTitleErrorCode = z
  .enum([
    'session_not_found',
    'session_archived',
    'machine_access_denied',
    'empty_history',
    'provider_unavailable',
    'generation_failed',
    'timeout',
    'cancelled',
    'unsupported',
    'internal_error',
  ])
  .meta({ id: 'GenerateSessionTitleErrorCode' });

export const GenerateSessionTitleParams = z
  .discriminatedUnion('action', [
    z.object({
      action: z.literal('generate'),
      workspaceId,
      sessionId,
      requestId: z.string().min(1).max(128).optional(),
    }),
    z.object({
      action: z.literal('cancel'),
      workspaceId,
      sessionId,
      requestId: z.string().min(1).max(128),
    }),
  ])
  .meta({ id: 'GenerateSessionTitleParams' });

export const GenerateSessionTitleResult = z
  .discriminatedUnion('state', [
    z.object({ state: z.literal('ready'), title: z.string().min(1) }),
    z.object({
      state: z.literal('failed'),
      code: GenerateSessionTitleErrorCode,
      message: z.string().optional(),
    }),
  ])
  .meta({ id: 'GenerateSessionTitleResult' });

export const SetSessionOwnerParams = z
  .object({ workspaceId, sessionId, userId: z.string().min(1) })
  .meta({ id: 'SetSessionOwnerParams' });

export const SessionWorkspacePathParams = z
  .object({ workspaceId, sessionId })
  .meta({ id: 'SessionWorkspacePathParams' });

export const SessionWorkspacePathResult = z
  .object({ path: z.string().nullable() })
  .meta({ id: 'SessionWorkspacePathResult' });

export const ConversationMarkdownParams = z
  .object({
    workspaceId,
    sessionId,
    /** Display names keyed by userId; the builder shows them only for multi-human sessions. */
    participants: z.record(z.string(), z.string()),
    /** Localized header line used only when the final assistant turn is unfinished. */
    incompleteNotice: z.string(),
  })
  .meta({ id: 'ConversationMarkdownParams' });

export const ConversationMarkdownResult = z
  .discriminatedUnion('state', [
    z.object({ state: z.literal('empty') }),
    z.object({
      state: z.literal('ready'),
      markdown: z.string(),
      estimatedTokens: z.number(),
      overBudget: z.boolean(),
      toolCallsCollapsed: z.boolean(),
      thinkingTruncated: z.boolean(),
      terminalTrimmed: z.boolean(),
      toolResultsTruncated: z.number(),
    }),
  ])
  .meta({ id: 'ConversationMarkdownResult' });

export const ConversationShareReference = z
  .object({
    start: z.number().int().nonnegative(),
    end: z.number().int().positive(),
    kind: z.string(),
    label: z.string(),
    target: z.string().optional(),
    mark: z.string().optional(),
    quote: z.string().optional(),
  })
  .meta({ id: 'ConversationShareReference' });

export const ConversationShareMessage = z
  .object({
    id: z.string().min(1),
    role: z.enum(['user', 'assistant']),
    text: z.string(),
    references: z.array(ConversationShareReference).optional(),
    estimatedTokens: z.number().nonnegative(),
    modelName: z.string().optional(),
    userTurnId: z.string().optional(),
  })
  .meta({ id: 'ConversationShareMessage' });

export const ConversationShareMessagesParams = z
  .object({
    workspaceId,
    sessionId,
  })
  .meta({ id: 'ConversationShareMessagesParams' });

export const ConversationShareMessagesResult = z
  .discriminatedUnion('state', [
    z.object({ state: z.literal('empty') }),
    z.object({
      state: z.literal('ready'),
      title: z.string().optional(),
      createdAt: z.string().optional(),
      cliType: z.string().optional(),
      agentType: z.string().optional(),
      agentName: z.string().optional(),
      messages: z.array(ConversationShareMessage),
    }),
  ])
  .meta({ id: 'ConversationShareMessagesResult' });

export const CheckTurnQuotaParams = z
  .object({ sessionId, billingEntitlement: BillingEntitlement.nullable() })
  .meta({ id: 'CheckTurnQuotaParams' });

export const CheckTurnQuotaResult = z
  .discriminatedUnion('state', [
    z.object({ state: z.literal('allowed') }),
    z.object({ state: z.literal('not_sent'), reason: QuotaReason }),
  ])
  .meta({ id: 'CheckTurnQuotaResult' });

export const ForgetPendingInputParams = z
  .object({ sessionId, inputId: z.string().min(1).max(256) })
  .meta({ id: 'ForgetPendingInputParams' });

export const RetryPendingInputResult = z
  .object({
    state: z.enum([
      'pending',
      'accepted',
      'queued',
      'settled',
      'not_saved',
      'terminal',
    ]),
  })
  .meta({ id: 'RetryPendingInputResult' });
export type RetryPendingInputResult = z.infer<typeof RetryPendingInputResult>;

/** A composer quote card: a read-only snapshot and the comment on it (web message quotes). */
export const MessageQuoteInput = z
  .object({
    id: z.string(),
    text: z.string(),
    comment: z.string().optional(),
  })
  .meta({ id: 'MessageQuoteInput' });

export const SendTurnParams = z
  .object({
    sessionId,
    id: z.string().optional(),
    backgroundTaskId: z.string().min(1).optional(),
    queue: z.boolean().optional(),
    guide: z.boolean().optional(),
    deliveryKind: z.literal('continue').optional(),
    machineId: z.string(),
    userId: z.string().optional(),
    text: z.string(),
    attachmentBlocks: blocks.optional(),
    /** Quote cards; the runtime appends them after the rewritten text. */
    quotes: z.array(MessageQuoteInput).optional(),
    cliType: z.string().optional(),
    agentType: z.string().optional(),
    resume: z.string().optional(),
    modelId: ClearableString.optional(),
    modeId: z.string().optional(),
    reasoningEffort: ClearableString.optional(),
    reasoningEffortConfigId: z.string().optional(),
    configOptionValues: z.record(z.string(), z.unknown()).optional(),
    /**
     * The turn may run as an Agent Role (web session composer). Only the id
     * crosses: the runtime reads the Role row itself and applies its memory and
     * provenance — and, on a session's first turn only, its prompt prefix — or
     * refuses (`role_unavailable` / `role_changed`). `{ value: null }` is an
     * explicit None that ends the conversation's Role; omitted inherits it.
     */
    agentRoleId: ClearableString.optional(),
    /**
     * Explicit per-turn MCP server selection; `[]` disables all MCP servers.
     * Omitted uses the session's persisted selection or project/workspace defaults.
     */
    mcpServerIds: z.array(z.string().min(1).max(256)).max(256).optional(),
    /** Hebi8 PA send options: never queues to `mq`; supports HoldMS burst and reply quotes. */
    isPaSession: z.boolean().optional(),
    paHoldMs: z.number().int().min(0).max(10_000).optional(),
    paImmediate: z.boolean().optional(),
    paReplyTo: PaReplyTo.optional(),
    billingEntitlement: BillingEntitlement.nullable(),
  })
  .meta({ id: 'SendTurnParams' });

export const SendTurnResult = z
  .discriminatedUnion('state', [
    z.object({
      state: z.literal('not_sent'),
      reason: z.string(),
      id: z.string().optional(),
      retryable: z.boolean().optional(),
    }),
    z.object({
      state: z.literal('unknown'),
      id: z.string(),
      reason: z.string().optional(),
    }),
    z.object({
      state: z.literal('uploaded'),
      id: z.string(),
      reason: z.string().optional(),
      awaitingGuide: z.boolean().optional(),
    }),
    z.object({ state: z.literal('queued'), id: z.string() }),
    z.object({
      state: z.literal('accepted'),
      id: z.string(),
      rpcAccepted: z.boolean().optional(),
    }),
  ])
  .meta({ id: 'SendTurnResult' });

const edit = {
  sessionId,
  expectedUserTurnId: z.string(),
  id: z.string().optional(),
  userId: z.string(),
  billingEntitlement: BillingEntitlement.nullable(),
};

export const EditSessionParams = z
  .discriminatedUnion('action', [
    z.object({ ...edit, action: z.literal('read') }),
    z.object({
      ...edit,
      action: z.literal('send'),
      backgroundTaskId: z.string().min(1).optional(),
      text: z.string().optional(),
      retainedIds: z.array(z.string()).optional(),
      attachmentBlocks: blocks.optional(),
      quotes: z.array(MessageQuoteInput).optional(),
    }),
  ])
  .meta({ id: 'EditSessionParams' });

const stored = {
  editId: z.string(),
  fileName: z.string().optional(),
  mimeType: z.string().optional(),
  sizeBytes: z.number().optional(),
  storageSessionId: z.string().optional(),
};

export const EditAttachment = z
  .discriminatedUnion('type', [
    z.object({
      ...stored,
      type: z.literal('image'),
      imageId: z.string().optional(),
      transport: z.string().optional(),
      machineId: z.string().optional(),
      localImageId: z.string().optional(),
      width: z.number().optional(),
      height: z.number().optional(),
    }),
    z.object({
      ...stored,
      type: z.literal('file'),
      fileId: z.string().optional(),
      sha256: z.string().optional(),
      textPreview: z.boolean().optional(),
      sourcePath: z.string().optional(),
      transport: z.string().optional(),
      machineId: z.string().optional(),
      uploadedAt: z.number().optional(),
    }),
    z.object({
      ...stored,
      type: z.literal('local_attachment'),
      machineId: z.string().optional(),
      path: z.string().optional(),
      kind: z.enum(['file', 'image']).optional(),
    }),
  ])
  .meta({ id: 'EditAttachment' });

export const EditSessionResult = z
  .discriminatedUnion('state', [
    z.object({
      state: z.literal('ready'),
      id: z.string(),
      text: z.string(),
      /** The message's quotes, restored as cards; `text` is the main text before them. */
      quotes: z.array(MessageQuoteInput).optional(),
      attachments: z.array(EditAttachment),
    }),
    z.object({ state: z.literal('accepted'), id: z.string() }),
    z.object({ state: z.literal('not_sent'), reason: z.string() }),
    z.object({ state: z.literal('unknown'), reason: z.string().optional() }),
  ])
  .meta({ id: 'EditSessionResult' });

export const ControlTurnParams = z
  .object({
    action: z.enum(['stop', 'steer']),
    sessionId,
    machineId: z.string().min(1),
    turnId: z.string().min(1),
    messageId: z.string().optional(),
    interrupt: z.boolean().optional(),
  })
  .meta({ id: 'ControlTurnParams' });

export const ControlTurnResult = z
  .discriminatedUnion('state', [
    z.object({ state: z.literal('stopped') }),
    z.object({ state: z.literal('applied') }),
    z.object({
      state: z.literal('not_applied'),
      reason: z.string().optional(),
    }),
  ])
  .meta({ id: 'ControlTurnResult' });

export const ManageMessageQueueParams = z
  .discriminatedUnion('action', [
    z.object({
      action: z.literal('remove'),
      sessionId,
      itemId: z.string().min(1),
    }),
    z.object({
      action: z.literal('reorder'),
      sessionId,
      orderedIds: z.array(z.string().min(1)).min(1),
    }),
    z.object({
      action: z.literal('lock'),
      sessionId,
      itemId: z.string().min(1),
    }),
    z.object({
      action: z.literal('unlock'),
      sessionId,
      itemId: z.string().min(1),
    }),
    z.object({
      action: z.literal('save'),
      sessionId,
      itemId: z.string().min(1),
      userId: z.string().min(1),
      userName: z.string().optional(),
      text: z.string(),
      quotes: z.array(MessageQuoteInput).optional(),
      retainedIds: z.array(z.string()).optional(),
      attachmentBlocks: blocks.optional(),
      configChanged: z.boolean().optional(),
      modelId: ClearableString.optional(),
      modeId: z.string().optional(),
      reasoningEffort: ClearableString.optional(),
      reasoningEffortConfigId: z.string().optional(),
      configOptionValues: z.record(z.string(), z.unknown()).optional(),
      agentRoleId: ClearableString.optional(),
    }),
    z.object({
      action: z.literal('send'),
      sessionId,
      machineId: z.string().min(1),
      itemId: z.string().min(1),
      userId: z.string().min(1),
      userName: z.string().optional(),
    }),
  ])
  .meta({ id: 'ManageMessageQueueParams' });

export const ManageMessageQueueResult = z
  .object({
    state: z.enum(['ok', 'gone', 'rejected', 'unknown']),
    reason: z.string().optional(),
  })
  .meta({ id: 'ManageMessageQueueResult' });

export const RespondPermissionParams = z
  .object({
    sessionId,
    entryId: z.string().min(1),
    itemId: z.string().min(1),
    requestId: z.string().min(1),
    optionId: z.string().min(1),
    answers: z.record(z.string(), z.unknown()).optional(),
  })
  .meta({ id: 'RespondPermissionParams' });

export const RespondPermissionResult = z
  .object({ state: z.enum(['accepted', 'stale', 'conflict']) })
  .meta({ id: 'RespondPermissionResult' });

/**
 * Accept or dismiss an Agent's proposal notice (`agent_role_proposal` saves the
 * Role, `schedule_proposal` creates the schedule, `schedule_edit_proposal` applies
 * the change) and record the outcome in history.
 */
export const DecideProposalParams = z
  .object({
    workspaceId,
    sessionId,
    entryId: z.string().min(1),
    itemId: z.string().min(1),
    decision: z.enum(['accept', 'dismiss']),
  })
  .meta({ id: 'DecideProposalParams' });

export const DecideProposalResult = z
  .object({
    outcome: z.enum(['saved', 'created', 'applied', 'dismissed']),
    scheduleId: z.string().optional(),
  })
  .meta({ id: 'DecideProposalResult' });

/** Read what an undecided `schedule_edit_proposal` would change in the live schedule. */
export const InspectProposalParams = z
  .object({
    workspaceId,
    sessionId,
    entryId: z.string().min(1),
    itemId: z.string().min(1),
  })
  .meta({ id: 'InspectProposalParams' });

export const PromptDiffLine = z
  .object({
    kind: z.enum(['same', 'add', 'del', 'gap']),
    text: z.string(),
  })
  .meta({ id: 'PromptDiffLine' });

/**
 * Web `ScheduleEditProposalNotice` reasons, in its order: `unavailable` (deleted or
 * a scheduled message), `stale` (edited since the proposal), then the save rule
 * (`not_owner`, `machine_unsupported`, `target_unavailable`). Only `ready` applies.
 */
export const InspectProposalResult = z
  .object({
    state: z.enum([
      'ready',
      'unavailable',
      'stale',
      'not_owner',
      'machine_unsupported',
      'target_unavailable',
    ]),
    /** The owner may dismiss even when Apply is refused. */
    isOwner: z.boolean(),
    currentTitle: z.string().optional(),
    currentRule: ScheduleRuleRef.optional(),
    /** The execution machine's zone a proposed wall-clock rule is read in. */
    timeZone: z.string(),
    /** Web `diffPromptLines` of a proposed prompt; absent when it cannot be compared. */
    promptDiff: z.array(PromptDiffLine).optional(),
  })
  .meta({ id: 'InspectProposalResult' });

export type BillingEntitlement = z.infer<typeof BillingEntitlement>;
export type CreateSessionResult = z.input<typeof CreateSessionResult>;
export type CheckTurnQuotaResult = z.input<typeof CheckTurnQuotaResult>;
export type SendTurnResult = z.input<typeof SendTurnResult>;
export type EditSessionResult = z.input<typeof EditSessionResult>;
export type ControlTurnResult = z.input<typeof ControlTurnResult>;
export type ManageMessageQueueResult = z.input<typeof ManageMessageQueueResult>;

export const ConfirmSessionTurnParams = z
  .object({ sessionId, id: z.string().min(1) })
  .meta({ id: 'ConfirmSessionTurnParams' });
export const ConfirmSessionTurnResult = z
  .object({
    state: z.enum(['seen', 'pending', 'absent', 'not_ready']),
    delivery: z.enum(['uploaded', 'queued']).optional(),
    retryId: z.string().optional(),
  })
  .meta({ id: 'ConfirmSessionTurnResult' });
export const ConfirmSessionCreationParams = z
  .object({ workspaceId, sessionId })
  .meta({ id: 'ConfirmSessionCreationParams' });
export const ConfirmSessionCreationResult = z
  .object({ state: z.enum(['seen', 'pending', 'absent', 'not_ready']) })
  .meta({ id: 'ConfirmSessionCreationResult' });

export const ForkSessionParams = z
  .object({
    workspaceId,
    sourceSessionId: sessionId,
    sourceTurnId: z.string().min(1),
    action: z.enum(['read', 'send']),
    targetSessionId: z.string().uuid().optional(),
  })
  .meta({ id: 'ForkSessionParams' });
export const ForkSessionResult = z
  .object({
    state: z.enum(['ready', 'created', 'rejected', 'unknown']),
  })
  .meta({ id: 'ForkSessionResult' });
