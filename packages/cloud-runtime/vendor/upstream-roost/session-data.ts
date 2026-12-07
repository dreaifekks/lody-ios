// Browser-safe session-data exports needed by the upstream Roost 0.4.0 replica.
export {
  createRoostDirectoryRow,
  projectRoostSegments,
} from './packages/shared/src/session-data/roost';
export {
  applyRoostMessageState,
  applyRoostPermissionResponses,
  collectPendingPermissionRequestIds,
  normalizeRoostSessionEntry,
  parseRoostPermissionResponse,
  projectRoostEntry,
  stripMutableUserTurnFields,
  type RoostPermissionResponseRecord,
} from './packages/shared/src/session-data/roost-message-state';
export {
  readSessionHistoryMetadata,
  selectTurnOutput,
} from './packages/shared/src/session-data/read';
export type {
  SessionDataChangeListener,
  SessionDirectoryRow,
  SessionEntry,
  SessionHistoryDirectoryPage,
  SessionHistoryReader,
  SessionInputAcceptanceResult,
  SessionTurn,
  SessionTurnRead,
} from './packages/shared/src/session-data/types';
