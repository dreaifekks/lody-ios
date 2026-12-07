export {
  createRoostHistoryReplica,
  ROOST_HISTORY_REPLICA_DB_PREFIX,
  resetRoostDeviceIdentityCacheForTests,
} from './packages/components/src/lib/roost-history-replica';
export {
  RoostCloudHistoryRequestError,
  RoostCloudHistoryTransportError,
} from './packages/shared/src/roost-cloud-history';
export { getLoroSessionHistoryStreamId } from './packages/shared/src/loro-streams-routing';
export { readSessionHistoryMetadata } from './session-data';
export { buildPendingUserHistoryEntry } from './packages/shared/src/session-input';
export {
  HistoryEntryWriteSchema,
  parseHistoryWrite,
} from './packages/shared/src/history-write-schema';
export {
  SESSION_HISTORY_PROTOCOL_VERSION,
  resolveNewSessionHistoryBackend,
  machineSupportsSessionHistoryProtocol,
} from './packages/shared/src/machine-protocol-capabilities';
