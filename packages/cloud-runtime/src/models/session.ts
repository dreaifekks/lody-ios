import type { OperationPresentation } from '../runtime/operation-presentation.ts';
import type { AgentMessageAuthorSummary } from '../protocol/message-author.ts';
import type {
  PaDelegationCardSummary,
  PaDeliveryState,
  PaReplyTo,
  PaSaySummary,
  PaUserWakeupSummary,
} from '../protocol/hebi8-pa.ts';
import { type SessionUsage } from '../protocol/session-usage.ts';
import { type TurnMetadata } from '../protocol/turnMetadata.ts';
export type SystemNoticeMeta = {
  reason?: string;
  code?: string;
  message?: string;
  kind?: string;
  trigger?: string;
  status?: string;
  nodeId?: string;
  foldId?: string;
  foldedCount?: number;
  usedBefore?: number;
  usedAfter?: number;
};

export type ItemSummary =
  | {
      itemId: string;
      rev: number;
      type:
        | 'operation_progress'
        | 'operation_completion'
        | 'operation_completion_batch';
      operation: OperationPresentation;
    }
  | {
      itemId: string;
      rev: number;
      type: 'system_notice';
      name: string;
      meta?: SystemNoticeMeta;
    }
  | { itemId: string; rev: number; type: 'text'; text: string }
  | { itemId: string; rev: number; type: 'thought'; text: string }
  | {
      itemId: string;
      rev: number;
      type: 'proposed_plan';
      turnId: string;
      markdown: string;
      status: 'delta' | 'completed' | 'cleared';
      isLatest: boolean;
    }
  | {
      itemId: string;
      rev: number;
      type: 'tool_call';
      kind: string;
      title: string;
      toolName?: string;
      status: string;
      path?: string;
      added?: number;
      removed?: number;
      hasDetail: boolean;
      recordedAtMs?: number;
      isPaSay?: boolean;
      paSay?: PaSaySummary;
      paDelegationCards?: PaDelegationCardSummary[];
      activityKind?: 'context_compaction' | 'codex_retry';
      permission?: {
        requestId: string;
        pending: boolean;
        options?: PermissionOption[];
        kind?: 'permission' | 'ask_user_question';
        questionMeta?: QuestionMeta;
      };
    }
  | {
      itemId: string;
      rev: number;
      type: 'plan';
      entries: { content: string; status: string; priority?: string }[];
    }
  | {
      itemId: string;
      rev: number;
      type: 'goal';
      objective?: string;
      title?: string;
      status?: string;
    }
  | {
      itemId: string;
      rev: number;
      type: 'subagent_task';
      taskId: string;
      status: string;
      actor?: string;
      description?: string;
      lastToolName?: string;
      summary?: string;
      error?: string;
      isBackgrounded?: boolean;
      skipTranscript?: boolean;
      /** Web `groupOf`: an agent run is a subagent; a command, MCP task, monitor or wakeup a task. */
      group?: 'subagents' | 'tasks';
      run?: {
        sessionId?: string;
        state: string;
        modelId?: string;
        outputIncomplete?: boolean;
        cancel?: boolean;
        totalTokens?: number;
        toolCallCount?: number;
        contextUsagePercent?: number;
        /** In the session envelope, only the latest step. */
        items: ItemSummary[];
        /** The run's length when `items` holds only its latest step. */
        itemCount?: number;
      };
    }
  | { itemId: string; rev: number; type: string };

export type EntrySummary = TurnMetadata & {
  id: string;
  rev: number;
  role: string;
  status: string;
  delivered?: boolean;
  finished: boolean;
  canSteer?: boolean;
  userTurnId?: string;
  /** A turn sent to resume an interrupted one. */
  deliveryKind?: 'continue';
  userId?: string;
  author?: AgentMessageAuthorSummary;
  executionId?: string;
  executionFinished?: boolean;
  steerCount?: number;
  delivery?: string;
  holdOpen?: boolean;
  timestamp?: string;
  startedAt?: number;
  endedAt?: number;
  permissionWaitMs?: number;
  modelInfo?: { modelId?: string; name?: string; thoughtLevel?: string };
  paDelivery?: PaDeliveryState;
  paReplyTo?: PaReplyTo;
  paReactions?: Record<string, string[]>;
  paWakeup?: PaUserWakeupSummary;
  items: ItemSummary[];
  fileDiffs?: { path: string; add: number; del: number }[];
};

export type QueuedAttachmentSummary = {
  editId: string;
  type:
    | 'image'
    | 'file'
    | 'comment_reference'
    | 'visual_annotation_reference'
    | 'local_attachment';
  fileName?: string;
  imageId?: string;
  fileId?: string;
  mimeType?: string;
  sizeBytes?: number;
  width?: number;
  height?: number;
  storageSessionId?: string;
  path?: string;
  lineNumber?: number;
};

export type QueuedRunConfigSummary = {
  modelId?: string;
  modeId?: string;
  effort?: string;
  configOptionValues?: Record<string, string | boolean>;
  agentRoleId?: string | null;
  agentRoleName?: string;
};

export type QueuedMessageSummary = {
  cid: string;
  id: string;
  task: string;
  displayText: string;
  editText: string;
  quotes?: { id: string; text: string; comment?: string }[];
  attachments: QueuedAttachmentSummary[];
  userId?: string;
  userName?: string;
  timestamp?: string;
  paused?: boolean;
  isEditing?: boolean;
  editingStartedAt?: number;
  steering?: boolean;
  canSteer?: boolean;
  runConfig?: QueuedRunConfigSummary;
};

export type LiveSessionStatus = {
  type: 'initializing' | 'running' | 'requestPermission';
  stage?: 'git-clone' | 'managed-runtime' | 'acp' | 'resuming';
  detail?: string;
  phase?: 'finalizing';
  activity?: 'image_generation';
};

const LIVE_STATUS_STAGES = new Set<NonNullable<LiveSessionStatus['stage']>>([
  'git-clone',
  'managed-runtime',
  'acp',
  'resuming',
]);
const LIVE_STATUS_DETAIL_MAX_LENGTH = 512;

export function parseLiveSessionStatus(
  status: unknown,
): LiveSessionStatus | undefined {
  if (!status || typeof status !== 'object') return undefined;
  const record = status as Record<string, unknown>;
  if (record.type === 'requestPermission') {
    return { type: 'requestPermission' };
  }
  if (record.type === 'running') {
    const result: LiveSessionStatus = { type: 'running' };
    if (record.phase === 'finalizing') result.phase = 'finalizing';
    if (record.activity === 'image_generation')
      result.activity = 'image_generation';
    return result;
  }
  if (record.type === 'initializing') {
    const result: LiveSessionStatus = { type: 'initializing' };
    if (
      typeof record.stage === 'string' &&
      LIVE_STATUS_STAGES.has(
        record.stage as NonNullable<LiveSessionStatus['stage']>,
      )
    ) {
      result.stage = record.stage as NonNullable<LiveSessionStatus['stage']>;
    }
    if (typeof record.detail === 'string') {
      const trimmed = record.detail.trim();
      if (trimmed) {
        result.detail = trimmed.slice(0, LIVE_STATUS_DETAIL_MAX_LENGTH);
      }
    }
    return result;
  }
  return undefined;
}

export type Envelope = {
  v: 1;
  status: string;
  reason?: string;
  liveStatus?: LiveSessionStatus;
  revision: number;
  billableTurnCount?: number;
  usage?: SessionUsage;
  awaitingUserSince?: number;
  preview?: { label: string; active: boolean };
  composer?: {
    modelId?: string;
    modeId?: string;
    effort?: string;
    configOptionValues?: Record<string, string | boolean>;
    agentRoleId?: string | null;
    mcpServerIds?: string[];
  };
  /** Active unfinished assistant turn ID from full history (including hidden maintenance turns). */
  activeTurnId?: string;
  composerTurnKey?: string;
  queuedMessages?: QueuedMessageSummary[];
  entries: EntrySummary[];
};

export type Snapshot = Omit<Envelope, 'v'>;

export type DetailBlock = {
  type: string;
  path?: string;
  oldText?: string;
  newText?: string;
  command?: string;
  args?: string[];
  cwd?: string;
  output?: string;
  exitStatus?: { exitCode?: number | null; signal?: string | null };
};

export type DetailResponse = {
  itemId: string;
  rev: number;
  blocks: DetailBlock[];
  rawInput?: unknown;
  rawOutput?: unknown;
  options?: PermissionOption[];
  outcome?: unknown;
  truncated: boolean;
  nextCursor?: string;
};

export type PermissionTarget = {
  questionMeta?: QuestionMeta;
  options?: PermissionOption[];
  entryId: string;
  itemId: string;
  requestId: string;
  kind: string;
  title: string;
  path?: string;
};

export type PermissionTargetState = {
  ready: boolean;
  target?: PermissionTarget;
};

export type PermissionOption = {
  optionId: string;
  name: string;
  kind?: string;
};

export type PermissionDetail = {
  options: PermissionOption[];
  command?: DetailBlock;
};

export type PermissionResult = { requestId: string } | undefined;

export type Question = {
  id?: string;
  header: string;
  question: string;
  options: { label: string; description?: string; preview?: string }[];
  multiSelect: boolean;
  allowCustomAnswer?: boolean;
  isSecret?: boolean;
};

export type QuestionMeta = {
  source: 'lody' | 'claude' | 'codex';
  version: number;
  questions: Question[];
  allowCustomAnswer: boolean;
  autoResolveAt?: number;
};

export type QuestionAnswers = Record<string, string | string[]>;
