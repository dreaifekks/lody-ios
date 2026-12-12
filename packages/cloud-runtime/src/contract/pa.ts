import { z } from 'zod/v4';

export const PaMessageStyle = z
  .enum(['lody', 'telegram'])
  .meta({ id: 'PaMessageStyle' });

export const PaLegacyBoardsMode = z
  .enum(['readonly', 'hidden', 'active'])
  .meta({ id: 'PaLegacyBoardsMode' });

export const PaReactionWakeMode = z
  .enum(['silent', 'confirm_only', 'always'])
  .meta({ id: 'PaReactionWakeMode' });

export const PaAttentionPromptScope = z
  .enum(['low_stimulus', 'blockers_only', 'off'])
  .meta({ id: 'PaAttentionPromptScope' });

export const PaReplyTo = z
  .object({
    targetId: z.string().trim().min(1).max(256),
    from: z.enum(['pa', 'user', 'session_card']),
    linkedSessionId: z.string().trim().min(1).max(256).optional(),
    quote: z.string().max(1_000),
  })
  .meta({ id: 'PaReplyTo' });

export const PaSetting = z
  .object({
    v: z.number().int(),
    paSessionId: z.string().min(1),
    hostMachineId: z.string().min(1),
    legacyBoardsMode: PaLegacyBoardsMode,
    holdMs: z.number().int().min(0).max(10_000),
    messageStyle: PaMessageStyle,
    messageStyleExplicit: z.boolean(),
    displayName: z.string(),
    avatar: z.string(),
    quickReactions: z.array(z.string()),
    reactionWakeMode: PaReactionWakeMode,
    attentionPromptScope: PaAttentionPromptScope,
  })
  .meta({ id: 'PaSetting' });

export const PaEnsureParams = z
  .object({
    hostMachineId: z.string().trim().min(1).max(256).optional(),
    agentConfigId: z.string().trim().min(1).max(256).optional(),
    modelId: z.string().trim().min(1).max(256).optional(),
    modeId: z.string().trim().min(1).max(128).optional(),
    legacyBoardsMode: PaLegacyBoardsMode.optional(),
    holdMs: z.number().int().min(0).max(10_000).optional(),
  })
  .meta({ id: 'PaEnsureParams' });

export const PaEnsureResult = z
  .object({
    paSessionId: z.string().min(1),
    hostMachineId: z.string().min(1),
    created: z.boolean(),
    setting: PaSetting,
  })
  .meta({ id: 'PaEnsureResult' });

export const PaLineTreeNode = z
  .object({
    id: z.string().min(1),
    kind: z.enum(['segment', 'fold']),
    seq: z.number().int(),
    level: z.number().int(),
    coversFrom: z.string(),
    coversTo: z.string(),
    title: z.string(),
    tags: z.array(z.string()),
    summary: z.string(),
    summaryQuality: z.enum(['written', 'fallback']),
    pinned: z.boolean(),
    parentFoldId: z.string().optional(),
    turnCount: z.number().int().optional(),
    covers: z.array(z.string()).optional(),
    coveredTurns: z.number().int().optional(),
    coveredSegments: z.number().int().optional(),
  })
  .meta({ id: 'PaLineTreeNode' });

export const PaLineTreeParams = z.object({}).meta({ id: 'PaLineTreeParams' });

export const PaLineTreeResult = z
  .object({
    hostMachineId: z.string(),
    paSessionId: z.string(),
    headTurns: z.number().int(),
    maxPins: z.number().int(),
    pins: z.array(z.string()),
    nodes: z.array(PaLineTreeNode),
    inRound: z.boolean(),
  })
  .meta({ id: 'PaLineTreeResult' });

export const PaLineExpandParams = z
  .object({
    nodeId: z.string().min(1).max(64),
    offset: z.number().int().min(0).optional(),
    limit: z.number().int().min(1).max(100).optional(),
    charOffset: z.number().int().min(0).optional(),
  })
  .meta({ id: 'PaLineExpandParams' });

export const PaExpandedSegmentTurn = z
  .object({
    id: z.string(),
    role: z.enum(['user', 'assistant', 'system']),
    timestamp: z.string(),
    userTurnId: z.string().optional(),
    text: z.string(),
    truncated: z.boolean().optional(),
    charOffset: z.number().int().optional(),
    nextCharOffset: z.number().int().optional(),
    totalChars: z.number().int().optional(),
    hint: z.string().optional(),
  })
  .meta({ id: 'PaExpandedSegmentTurn' });

export const PaExpandedFoldChild = z
  .object({
    id: z.string(),
    missing: z.boolean().optional(),
    kind: z.enum(['segment', 'fold']).optional(),
    seq: z.number().int().optional(),
    level: z.number().int().optional(),
    coversFrom: z.string().optional(),
    coversTo: z.string().optional(),
    title: z.string().optional(),
    tags: z.array(z.string()).optional(),
    summaryQuality: z.enum(['written', 'fallback']).optional(),
    pinned: z.boolean().optional(),
    summary: z.string().optional(),
    summaryTruncated: z.boolean().optional(),
  })
  .meta({ id: 'PaExpandedFoldChild' });

export const PaLineExpandResult = z
  .object({
    paSessionId: z.string(),
    summary: z.string().optional(),
    summaryTruncated: z.boolean().optional(),
    pinned: z.boolean(),
    offset: z.number().int(),
    limit: z.number().int(),
    totalChildren: z.number().int().optional(),
    children: z.array(PaExpandedFoldChild).optional(),
    totalTurns: z.number().int().optional(),
    turns: z.array(PaExpandedSegmentTurn).optional(),
    hasMore: z.boolean(),
    nextOffset: z.number().int().optional(),
    nextCharOffset: z.number().int().optional(),
    truncatedByBytes: z.boolean().optional(),
  })
  .meta({ id: 'PaLineExpandResult' });

export const PaLinePinParams = z
  .object({
    nodeId: z.string().min(1).max(64),
    pinned: z.boolean(),
  })
  .meta({ id: 'PaLinePinParams' });

export const PaLinePinResult = z
  .object({
    ok: z.boolean(),
    nodeId: z.string(),
    pinned: z.boolean(),
    pins: z.array(z.string()),
    maxPins: z.number().int(),
    pinnedCount: z.number().int(),
  })
  .meta({ id: 'PaLinePinResult' });

export const PaLineFoldParams = z
  .object({
    trigger: z.enum(['manual', 'auto']).optional(),
  })
  .meta({ id: 'PaLineFoldParams' });

export const PaLineFoldResult = z
  .object({
    ok: z.boolean(),
    nodeId: z.string().optional(),
    foldId: z.string().optional(),
    foldedCount: z.number().int().optional(),
    usedBefore: z.number().optional(),
    usedAfter: z.number().optional(),
    reason: z.string().optional(),
  })
  .meta({ id: 'PaLineFoldResult' });

export const PaSwitchHostParams = z
  .object({
    targetMachineId: z.string().trim().min(1).max(256),
  })
  .meta({ id: 'PaSwitchHostParams' });

export const PaSwitchHostResult = z
  .object({
    ok: z.boolean(),
    hostMachineId: z.string(),
    syncedFiles: z.number().int(),
    setting: PaSetting,
  })
  .meta({ id: 'PaSwitchHostResult' });

export const PaFlushHoldParams = z.object({}).meta({ id: 'PaFlushHoldParams' });

export const PaFlushHoldResult = z
  .object({
    ok: z.boolean(),
    flushedCount: z.number().int(),
  })
  .meta({ id: 'PaFlushHoldResult' });

export const PaSettingsPatch = z
  .object({
    hostMachineId: z.string().trim().min(1).max(256).optional(),
    legacyBoardsMode: PaLegacyBoardsMode.optional(),
    holdMs: z.number().int().min(0).max(10_000).optional(),
    messageStyle: PaMessageStyle.optional(),
    displayName: z.string().trim().min(1).max(48).optional(),
    avatar: z.string().trim().max(512).optional(),
    quickReactions: z
      .array(z.string().trim().min(1).max(16))
      .min(1)
      .max(12)
      .optional(),
    reactionWakeMode: PaReactionWakeMode.optional(),
    attentionPromptScope: PaAttentionPromptScope.optional(),
  })
  .meta({ id: 'PaSettingsPatch' });

export const PaUpdateSettingsParams = z
  .object({
    patch: PaSettingsPatch,
  })
  .meta({ id: 'PaUpdateSettingsParams' });

export const PaUpdateSettingsResult = z
  .object({
    ok: z.boolean(),
    setting: PaSetting,
  })
  .meta({ id: 'PaUpdateSettingsResult' });

export const PaReactParams = z
  .object({
    turnId: z.string().trim().min(1).max(256).optional(),
    targetId: z.string().trim().min(1).max(256),
    quote: z.string().max(1_000).optional(),
    emoji: z.string().trim().min(1).max(32),
    active: z.boolean(),
  })
  .meta({ id: 'PaReactParams' });

export const PaReactResult = z
  .object({
    ok: z.boolean(),
    queued: z.boolean(),
    woke: z.boolean(),
  })
  .meta({ id: 'PaReactResult' });

export type PaSetting = z.infer<typeof PaSetting>;
export type PaEnsureResult = z.infer<typeof PaEnsureResult>;
export type PaLineTreeResult = z.infer<typeof PaLineTreeResult>;
export type PaLineExpandResult = z.infer<typeof PaLineExpandResult>;
export type PaLinePinResult = z.infer<typeof PaLinePinResult>;
export type PaLineFoldResult = z.infer<typeof PaLineFoldResult>;
export type PaSwitchHostResult = z.infer<typeof PaSwitchHostResult>;
export type PaFlushHoldResult = z.infer<typeof PaFlushHoldResult>;
export type PaUpdateSettingsResult = z.infer<typeof PaUpdateSettingsResult>;
export type PaReactResult = z.infer<typeof PaReactResult>;
