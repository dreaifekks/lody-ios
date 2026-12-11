import {
  MachineStatusParams,
  MachineStatusResult,
  LanFileTargetParams,
  LanFileTargetResult,
} from './lan.ts';
import {
  AgentProviderOperationParams,
  AgentProviderOperationResult,
  AgentProviderOperationProgress,
  AgentProviderRefreshProgress,
  AgentProviderDetailParams,
  AgentProviderDetail,
  AgentProviderProbeParams,
  AgentProviderProbeResult,
  AgentProviderAuthParams,
  AgentProviderAuthState,
} from './provider-details.ts';
import { z } from 'zod/v4';
import {
  CatalogEvent,
  Empty,
  EnsureSessionParams,
  Grant,
  HelloParams,
  HelloResult,
} from './core.ts';
import { ProbeSchemaParams, ProbeSchemaReport } from './debug.ts';
import { GitHubMentionsParams, GitHubMentionsResult } from './github.ts';
import { MentionCatalog, MentionCatalogParams } from './mentions.ts';
import {
  AndroidEmulatorControlParams,
  AndroidEmulatorControlResult,
  IosSimulatorControlParams,
  IosSimulatorControlResult,
  SessionPreviewParams,
  SessionPreviewResult,
} from './preview.ts';
import {
  CreationOptions,
  CreationOptionsParams,
  LocalProjectsParams,
  LocalProjectsResult,
  ProjectGroupsParams,
  ProjectGroupsResult,
} from './projects.ts';
import {
  ScheduleCommandParams,
  ScheduleCommandResult,
  ScheduleDetail,
  ScheduleDetailParams,
  SchedulesParams,
  SchedulesResult,
  SessionLiveStatusParams,
  SessionLiveStatusResult,
} from './schedules.ts';
import {
  OpenSessionParams,
  ReleaseReserveParams,
  RestoreSessionsParams,
  SetActiveParams,
  StartParams,
} from './lifecycle.ts';
import {
  AgentProvidersParams,
  AgentProvidersResult,
  AgentRoleSnapshot,
  AgentRolesParams,
  McpCatalogParams,
  McpCatalogResult,
  RemoteSettingsParams,
  RemoteSettingsResult,
} from './settings.ts';
import {
  SessionSharingParams,
  SessionSharingResult,
  ShareProgressEvent,
  ShareRequestParams,
  ShareRequestResult,
} from './sharing.ts';
import {
  SessionCacheEvent,
  SessionEvent,
  SessionSubscriptionsEvent,
  SessionTraceEvent,
} from './session-events.ts';
import { PromptShortcutsParams, PromptShortcutsResult } from './shortcuts.ts';
import { RepoStorageParams, RepoStorageResult } from './repo-storage.ts';
import {
  DiagnosticEvent,
  MachinePresence,
  SyncErrorEvent,
  SyncedEvent,
} from './sync.ts';
import {
  DirectoryListing,
  DiffResult,
  DownloadFileChunkParams,
  DownloadFileChunkResult,
  FileContent,
  FileDiffParams,
  ListDirParams,
  ReadFileParams,
  TurnDiffParams,
  WorkspaceChanges,
  WorkspaceChangesParams,
} from './files.ts';
import { ItemDetail, ItemDetailParams } from './item-detail.ts';
import {
  SnoozePresetsResult,
  StatusViewCommandParams,
  StatusViewCommandResult,
} from './status-view.ts';
import {
  PaEnsureParams,
  PaEnsureResult,
  PaFlushHoldParams,
  PaFlushHoldResult,
  PaLineExpandParams,
  PaLineExpandResult,
  PaLineFoldParams,
  PaLineFoldResult,
  PaLinePinParams,
  PaLinePinResult,
  PaLineTreeParams,
  PaLineTreeResult,
  PaReactParams,
  PaReactResult,
  PaSwitchHostParams,
  PaSwitchHostResult,
  PaUpdateSettingsParams,
  PaUpdateSettingsResult,
} from './pa.ts';
import {
  TodayAppendSessionParams,
  TodayAppendSessionResult,
  TodayClosePageParams,
  TodayCommandParams,
  TodayCommandResult,
  TodayDatesChangedEvent,
  TodayExtractParams,
  TodayExtractResult,
  TodayGetSubtreeParams,
  TodayListDatesParams,
  TodayListDatesResult,
  TodayOpenPageParams,
  TodayPageSnapshotPayload,
  TodaySubtreePayload,
} from './today.ts';
import {
  ConfirmSessionTurnParams,
  ConfirmSessionTurnResult,
  ConfirmSessionCreationParams,
  ConfirmSessionCreationResult,
  ArchiveSessionParams,
  SetTabClosedParams,
  UnlinkPullRequestParams,
  CheckTurnQuotaParams,
  CheckTurnQuotaResult,
  ControlTurnParams,
  ControlTurnResult,
  ManageMessageQueueParams,
  ManageMessageQueueResult,
  CreateSessionParams,
  CreateTabParams,
  ForkSessionParams,
  ForkSessionResult,
  ForgetPendingInputParams,
  RetryPendingInputResult,
  CreateSessionResult,
  DeleteSessionParams,
  DeleteSessionResult,
  EditSessionParams,
  EditSessionResult,
  MarkSessionReadParams,
  MarkSessionUnreadParams,
  PinSessionParams,
  RenameSessionParams,
  GenerateSessionTitleParams,
  GenerateSessionTitleResult,
  SetSessionOwnerParams,
  SessionWorkspacePathParams,
  SessionWorkspacePathResult,
  ConversationMarkdownParams,
  ConversationMarkdownResult,
  ConversationShareMessagesParams,
  ConversationShareMessagesResult,
  RespondPermissionParams,
  DecideProposalParams,
  DecideProposalResult,
  InspectProposalParams,
  InspectProposalResult,
  RespondPermissionResult,
  SendTurnParams,
  SendTurnResult,
} from './sessions.ts';

export type { Grant } from './core.ts';
export type {
  CheckTurnQuotaResult,
  ControlTurnResult,
  ManageMessageQueueResult,
  CreateSessionResult,
  EditSessionResult,
  SendTurnResult,
  RetryPendingInputResult,
} from './sessions.ts';
export type { CreationOptions } from './projects.ts';
export type { SessionRuntimeEvent, SessionTrace } from './session-events.ts';
export type { RepoStorageParams, RepoStorageResult } from './repo-storage.ts';
export type { ShareRequestParams } from './sharing.ts';

export type CallSpec = {
  params: z.ZodType;
  result: z.ZodType;
  timeoutMs: number;
};

export const runtimeCalls = {
  confirmSessionTurn: {
    params: ConfirmSessionTurnParams,
    result: ConfirmSessionTurnResult,
    timeoutMs: 30_000,
  },
  confirmSessionCreation: {
    params: ConfirmSessionCreationParams,
    result: ConfirmSessionCreationResult,
    timeoutMs: 10_000,
  },
  machineStatus: {
    params: MachineStatusParams,
    result: MachineStatusResult,
    timeoutMs: 15_000,
  },
  lanFileTarget: {
    params: LanFileTargetParams,
    result: LanFileTargetResult,
    timeoutMs: 10_000,
  },
  hello: { params: HelloParams, result: HelloResult, timeoutMs: 10_000 },
  ensureSession: {
    params: EnsureSessionParams,
    result: Empty,
    timeoutMs: 45_000,
  },
  start: { params: StartParams, result: Empty, timeoutMs: 10_000 },
  restoreSessions: {
    params: RestoreSessionsParams,
    result: Empty,
    timeoutMs: 10_000,
  },
  setActive: { params: SetActiveParams, result: Empty, timeoutMs: 10_000 },
  openSession: {
    params: OpenSessionParams,
    result: Empty,
    timeoutMs: 10_000,
  },
  loadOlderSession: {
    params: OpenSessionParams,
    result: Empty,
    timeoutMs: 45_000,
  },
  closeSession: { params: Empty, result: Empty, timeoutMs: 10_000 },
  releaseReserve: {
    params: ReleaseReserveParams,
    result: Empty,
    timeoutMs: 10_000,
  },
  ping: { params: Empty, result: Empty, timeoutMs: 5_000 },
  promptShortcuts: {
    params: PromptShortcutsParams,
    result: PromptShortcutsResult,
    timeoutMs: 130_000,
  },
  remoteSettings: {
    params: RemoteSettingsParams,
    result: RemoteSettingsResult,
    timeoutMs: 45_000,
  },
  agentProviderOperation: {
    params: AgentProviderOperationParams,
    result: AgentProviderOperationResult,
    timeoutMs: 350000,
  },
  agentProviderDetail: {
    params: AgentProviderDetailParams,
    result: AgentProviderDetail,
    timeoutMs: 45000,
  },
  agentProviderProbe: {
    params: AgentProviderProbeParams,
    result: AgentProviderProbeResult,
    // Backstop for a refresh that reads every model; a plain probe answers
    // within the runtime's own 125 s budget.
    timeoutMs: 1_215_000,
  },
  agentProviderAuth: {
    params: AgentProviderAuthParams,
    result: AgentProviderAuthState,
    timeoutMs: 60000,
  },
  agentProviders: {
    params: AgentProvidersParams,
    result: AgentProvidersResult,
    timeoutMs: 135_000,
  },
  agentRoles: {
    params: AgentRolesParams,
    result: AgentRoleSnapshot,
    timeoutMs: 45_000,
  },
  mcpCatalog: {
    params: McpCatalogParams,
    result: McpCatalogResult,
    timeoutMs: 45_000,
  },
  mentionCatalog: {
    params: MentionCatalogParams,
    result: MentionCatalog,
    timeoutMs: 45_000,
  },
  creationOptions: {
    params: CreationOptionsParams,
    result: CreationOptions,
    timeoutMs: 45_000,
  },
  projectGroups: {
    params: ProjectGroupsParams,
    result: ProjectGroupsResult,
    timeoutMs: 45_000,
  },
  schedules: {
    params: SchedulesParams,
    result: SchedulesResult,
    timeoutMs: 45_000,
  },
  scheduleDetail: {
    params: ScheduleDetailParams,
    result: ScheduleDetail,
    timeoutMs: 45_000,
  },
  scheduleCommand: {
    params: ScheduleCommandParams,
    result: ScheduleCommandResult,
    timeoutMs: 70_000,
  },
  sessionLiveStatus: {
    params: SessionLiveStatusParams,
    result: SessionLiveStatusResult,
    timeoutMs: 15_000,
  },
  localProjects: {
    params: LocalProjectsParams,
    result: LocalProjectsResult,
    timeoutMs: 130_000,
  },
  sessionSharing: {
    params: SessionSharingParams,
    result: SessionSharingResult,
    timeoutMs: 130_000,
  },
  sessionPreview: {
    params: SessionPreviewParams,
    result: SessionPreviewResult,
    timeoutMs: 330_000,
  },
  iosSimulatorControl: {
    params: IosSimulatorControlParams,
    result: IosSimulatorControlResult,
    timeoutMs: 100_000,
  },
  androidEmulatorControl: {
    params: AndroidEmulatorControlParams,
    result: AndroidEmulatorControlResult,
    timeoutMs: 100_000,
  },
  itemDetail: {
    params: ItemDetailParams,
    result: ItemDetail,
    timeoutMs: 45_000,
  },
  turnDiff: { params: TurnDiffParams, result: DiffResult, timeoutMs: 45_000 },
  fileDiff: { params: FileDiffParams, result: DiffResult, timeoutMs: 45_000 },
  workspaceChanges: {
    params: WorkspaceChangesParams,
    result: WorkspaceChanges,
    timeoutMs: 45_000,
  },
  readFile: { params: ReadFileParams, result: FileContent, timeoutMs: 45_000 },
  downloadFileChunk: {
    params: DownloadFileChunkParams,
    result: DownloadFileChunkResult,
    timeoutMs: 45_000,
  },
  listDir: {
    params: ListDirParams,
    result: DirectoryListing,
    timeoutMs: 45_000,
  },
  createTab: {
    params: CreateTabParams,
    result: CreateSessionResult,
    timeoutMs: 45_000,
  },
  createSession: {
    params: CreateSessionParams,
    result: CreateSessionResult,
    timeoutMs: 45_000,
  },
  deleteSession: {
    params: DeleteSessionParams,
    result: DeleteSessionResult,
    timeoutMs: 45_000,
  },
  archiveSession: {
    params: ArchiveSessionParams,
    result: Empty,
    timeoutMs: 45_000,
  },
  setTabClosed: {
    params: SetTabClosedParams,
    result: Empty,
    timeoutMs: 45_000,
  },
  unlinkPullRequest: {
    params: UnlinkPullRequestParams,
    result: Empty,
    timeoutMs: 45_000,
  },
  pinSession: { params: PinSessionParams, result: Empty, timeoutMs: 45_000 },
  statusViewCommand: {
    params: StatusViewCommandParams,
    result: StatusViewCommandResult,
    timeoutMs: 45_000,
  },
  snoozePresets: {
    params: Empty,
    result: SnoozePresetsResult,
    timeoutMs: 10_000,
  },
  markSessionRead: {
    params: MarkSessionReadParams,
    result: Empty,
    timeoutMs: 45_000,
  },
  markSessionUnread: {
    params: MarkSessionUnreadParams,
    result: Empty,
    timeoutMs: 45_000,
  },
  renameSession: {
    params: RenameSessionParams,
    result: Empty,
    timeoutMs: 45_000,
  },
  generateSessionTitle: {
    params: GenerateSessionTitleParams,
    result: GenerateSessionTitleResult,
    timeoutMs: 70_000,
  },
  setSessionOwner: {
    params: SetSessionOwnerParams,
    result: Empty,
    timeoutMs: 45_000,
  },
  sessionWorkspacePath: {
    params: SessionWorkspacePathParams,
    result: SessionWorkspacePathResult,
    timeoutMs: 15_000,
  },
  conversationMarkdown: {
    params: ConversationMarkdownParams,
    result: ConversationMarkdownResult,
    timeoutMs: 15_000,
  },
  conversationShareMessages: {
    params: ConversationShareMessagesParams,
    result: ConversationShareMessagesResult,
    timeoutMs: 15_000,
  },
  checkTurnQuota: {
    params: CheckTurnQuotaParams,
    result: CheckTurnQuotaResult,
    timeoutMs: 45_000,
  },
  sendTurn: {
    params: SendTurnParams,
    result: SendTurnResult,
    timeoutMs: 90_000,
  },
  forkSession: {
    params: ForkSessionParams,
    result: ForkSessionResult,
    timeoutMs: 130_000,
  },
  editSession: {
    params: EditSessionParams,
    result: EditSessionResult,
    timeoutMs: 130_000,
  },
  retryPendingInput: {
    params: ForgetPendingInputParams,
    result: RetryPendingInputResult,
    timeoutMs: 60_000,
  },
  forgetPendingInput: {
    params: ForgetPendingInputParams,
    result: Empty,
    timeoutMs: 30_000,
  },
  controlTurn: {
    params: ControlTurnParams,
    result: ControlTurnResult,
    timeoutMs: 45_000,
  },
  manageMessageQueue: {
    params: ManageMessageQueueParams,
    result: ManageMessageQueueResult,
    timeoutMs: 90_000,
  },
  respondPermission: {
    params: RespondPermissionParams,
    result: RespondPermissionResult,
    timeoutMs: 45_000,
  },
  decideProposal: {
    params: DecideProposalParams,
    result: DecideProposalResult,
    timeoutMs: 75_000,
  },
  inspectProposal: {
    params: InspectProposalParams,
    result: InspectProposalResult,
    timeoutMs: 45_000,
  },
  probeSchema: {
    params: ProbeSchemaParams,
    result: ProbeSchemaReport,
    timeoutMs: 45_000,
  },
  todayListDates: {
    params: TodayListDatesParams,
    result: TodayListDatesResult,
    timeoutMs: 15_000,
  },
  todayOpenPage: {
    params: TodayOpenPageParams,
    result: TodayPageSnapshotPayload,
    timeoutMs: 30_000,
  },
  todayClosePage: {
    params: TodayClosePageParams,
    result: Empty,
    timeoutMs: 10_000,
  },
  todayCloseAll: {
    params: Empty,
    result: Empty,
    timeoutMs: 10_000,
  },
  todayGetSubtree: {
    params: TodayGetSubtreeParams,
    result: TodaySubtreePayload,
    timeoutMs: 15_000,
  },
  todayCommand: {
    params: TodayCommandParams,
    result: TodayCommandResult,
    timeoutMs: 15_000,
  },
  todayExtract: {
    params: TodayExtractParams,
    result: TodayExtractResult,
    timeoutMs: 15_000,
  },
  todayAppendSession: {
    params: TodayAppendSessionParams,
    result: TodayAppendSessionResult,
    timeoutMs: 30_000,
  },
  paEnsure: {
    params: PaEnsureParams,
    result: PaEnsureResult,
    timeoutMs: 45_000,
  },
  paLineTree: {
    params: PaLineTreeParams,
    result: PaLineTreeResult,
    timeoutMs: 30_000,
  },
  paLineExpand: {
    params: PaLineExpandParams,
    result: PaLineExpandResult,
    timeoutMs: 30_000,
  },
  paLinePin: {
    params: PaLinePinParams,
    result: PaLinePinResult,
    timeoutMs: 30_000,
  },
  paLineFold: {
    params: PaLineFoldParams,
    result: PaLineFoldResult,
    timeoutMs: 120_000,
  },
  paSwitchHost: {
    params: PaSwitchHostParams,
    result: PaSwitchHostResult,
    timeoutMs: 90_000,
  },
  paFlushHold: {
    params: PaFlushHoldParams,
    result: PaFlushHoldResult,
    timeoutMs: 30_000,
  },
  paUpdateSettings: {
    params: PaUpdateSettingsParams,
    result: PaUpdateSettingsResult,
    timeoutMs: 30_000,
  },
  paReact: {
    params: PaReactParams,
    result: PaReactResult,
    timeoutMs: 30_000,
  },
} satisfies Record<string, CallSpec>;

export const hostCalls = {
  grant: { params: Empty, result: Grant, timeoutMs: 30_000 },
  githubMentions: {
    params: GitHubMentionsParams,
    result: GitHubMentionsResult,
    timeoutMs: 35_000,
  },
  shareRequest: {
    params: ShareRequestParams,
    result: ShareRequestResult,
    timeoutMs: 65_000,
  },
  repoStorage: {
    params: RepoStorageParams,
    result: RepoStorageResult,
    timeoutMs: 15_000,
  },
} satisfies Record<string, CallSpec>;

export const runtimeEvents = {
  agentProviderAuthChanged: AgentProviderAuthState,
  agentProviderOperationProgress: AgentProviderOperationProgress,
  agentProviderRefreshProgress: AgentProviderRefreshProgress,
  agentProvidersChanged: z
    .object({ machineId: z.string() })
    .meta({ id: 'AgentProvidersChangedEvent' }),
  agentRolesChanged: Empty,
  mcpCatalogChanged: Empty,
  catalog: CatalogEvent,
  shareProgress: ShareProgressEvent,
  creationOptionsChanged: Empty,
  machinePresence: MachinePresence,
  synced: SyncedEvent,
  syncError: SyncErrorEvent,
  sessionSubscriptions: SessionSubscriptionsEvent,
  session: SessionEvent,
  sessionCache: SessionCacheEvent,
  sessionTrace: SessionTraceEvent,
  todayPageUpdated: TodayPageSnapshotPayload,
  todayDatesChanged: TodayDatesChangedEvent,
  diagnostic: DiagnosticEvent,
} satisfies Record<string, z.ZodType>;
