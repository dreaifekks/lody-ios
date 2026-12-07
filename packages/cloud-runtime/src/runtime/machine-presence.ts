import { createPresence } from './presence.ts';
import { EphemeralStore } from 'loro-crdt/base64';
import {
  EphemeralStoreAdaptor,
  EphemeralStreamCrdt,
} from '@loro-dev/streams-crdt/loro';
import { streamsWebSocket } from './live-read.ts';
import type { MachinePresence } from '../models/machines.ts';
import type { CreationOptions } from '../models/send.ts';
import {
  parseLiveSessionStatus,
  type LiveSessionStatus,
} from '../models/session.ts';

// Official Lody presence protocol: durable machine metadata is not liveness.
export const machinePresenceTTL = 90_000;

export type SessionPresenceDetail = 'running' | 'initializing' | 'waiting';
export type SessionPresenceReader = (
  sessionId: string,
) => SessionPresenceDetail | undefined;
export type LiveSessionStatusReader = (
  sessionId: string,
) => LiveSessionStatus | undefined;

export { parseLiveSessionStatus };

export function availableCreationOptions(
  options: CreationOptions,
  presence: MachinePresence,
): CreationOptions {
  const online = new Set(presence.onlineMachineIds);
  let availability: NonNullable<CreationOptions['availability']> = 'online';
  if (presence.state !== 'live') availability = 'unknown';
  else if (
    options.project?.machineId &&
    !options.project.id.startsWith('github:')
  ) {
    if (!online.has(options.project.machineId)) availability = 'offline';
  } else if (!online.size) availability = 'offline';
  return {
    ...options,
    agents: options.agents.filter(
      (agent) => presence.state === 'live' && online.has(agent.machineId),
    ),
    availability,
    onlineMachineIds: presence.state === 'live' ? [...online] : undefined,
  };
}

export function onlineMachines(
  states: Record<string, unknown>,
  now: number,
): string[] {
  const ids = new Set<string>();
  for (const value of Object.values(states)) {
    if (!value || typeof value !== 'object') continue;
    const state = value as Record<string, unknown>;
    if (
      state.kind !== 'machine' ||
      typeof state.machineId !== 'string' ||
      !state.machineId ||
      typeof state.instanceId !== 'string' ||
      !state.instanceId ||
      typeof state.updatedAt !== 'number' ||
      !Number.isFinite(state.updatedAt)
    )
      continue;
    if (now - state.updatedAt < machinePresenceTTL) ids.add(state.machineId);
  }
  return [...ids].sort();
}

function sessionPresenceDetail(
  status: LiveSessionStatus,
): SessionPresenceDetail {
  if (status.type === 'requestPermission') return 'waiting';
  return status.type;
}

function activeLiveSessionEntries(
  states: Record<string, unknown>,
  now: number,
): Map<string, { status: LiveSessionStatus; expiresAt: number }> {
  const latest = new Map<
    string,
    { status: LiveSessionStatus; updatedAt: number }
  >();
  for (const value of Object.values(states)) {
    if (!value || typeof value !== 'object') continue;
    const state = value as Record<string, unknown>;
    if (
      state.kind !== 'session' ||
      typeof state.sessionId !== 'string' ||
      !state.sessionId ||
      typeof state.updatedAt !== 'number' ||
      !Number.isFinite(state.updatedAt)
    )
      continue;
    if (now - state.updatedAt >= machinePresenceTTL) continue;
    const status = parseLiveSessionStatus(state.status);
    if (!status) continue;
    const prev = latest.get(state.sessionId);
    if (!prev || state.updatedAt >= prev.updatedAt)
      latest.set(state.sessionId, { status, updatedAt: state.updatedAt });
  }
  const result = new Map<
    string,
    { status: LiveSessionStatus; expiresAt: number }
  >();
  for (const [sessionId, entry] of latest) {
    result.set(sessionId, {
      status: entry.status,
      expiresAt: entry.updatedAt + machinePresenceTTL,
    });
  }
  return result;
}

export function activeLiveSessionStatuses(
  states: Record<string, unknown>,
  now: number,
): Map<string, LiveSessionStatus> {
  const result = new Map<string, LiveSessionStatus>();
  for (const [sessionId, entry] of activeLiveSessionEntries(states, now)) {
    result.set(sessionId, entry.status);
  }
  return result;
}

export function activeSessionStatuses(
  states: Record<string, unknown>,
  now: number,
): Map<string, SessionPresenceDetail> {
  const result = new Map<string, SessionPresenceDetail>();
  for (const [sessionId, status] of activeLiveSessionStatuses(states, now)) {
    result.set(sessionId, sessionPresenceDetail(status));
  }
  return result;
}

type Grant = {
  token: string;
  gatewayBaseUrl: string;
  shardHostSuffix?: string;
};

export function presenceURL(grant: Grant, workspace: string) {
  const base = new URL(grant.gatewayBaseUrl);
  if (
    base.protocol !== 'lody-hub:' &&
    grant.shardHostSuffix &&
    /^[a-z0-9.-]+$/i.test(grant.shardHostSuffix)
  ) {
    base.protocol = 'https:';
    base.host = `presence.${grant.shardHostSuffix}`;
    base.port = '';
  }
  return `${base.toString().replace(/\/$/, '')}/ds/lody/${encodeURIComponent(`${workspace}:meta`)}?ephemeral=presence`;
}

export function watchMachinePresence(
  workspace: string,
  getGrant: () => Promise<Grant>,
  publish: (value: MachinePresence) => void,
  onSessionReader?: (reader: SessionPresenceReader | undefined) => void,
  onLiveSessionStatuses?: (reader: LiveSessionStatusReader | undefined) => void,
) {
  // The custom origin cannot use the Cloud presence shard. One SSE owner feeds
  // both product availability and LAN diagnostics, accepting legacy heartbeats.
  if (globalThis.location?.protocol === 'lody-hub:') {
    let stopped = false;
    const presence = createPresence(
      async (signal) => {
        const grant = await getGrant();
        signal.throwIfAborted();
        return fetch(`${presenceURL(grant, workspace)}&live=sse`, {
          headers: {
            Accept: 'text/event-stream',
            Authorization: `Bearer ${grant.token}`,
          },
          signal,
        });
      },
      (online) => {
        if (!stopped)
          publish(
            online
              ? { state: 'live', onlineMachineIds: [...online].sort() }
              : { state: 'unknown', onlineMachineIds: [] },
          );
      },
    );
    const refresh = async () => {
      const online = await presence.online();
      if (!stopped)
        publish(
          online
            ? { state: 'live', onlineMachineIds: [...online].sort() }
            : { state: 'unknown', onlineMachineIds: [] },
        );
    };
    publish({ state: 'unknown', onlineMachineIds: [] });
    void refresh();
    const tick = setInterval(() => void refresh(), 5000);
    return () => {
      stopped = true;
      clearInterval(tick);
      presence.stop();
      publish({ state: 'unknown', onlineMachineIds: [] });
    };
  }
  let stopped = false;
  let generation = 0;
  let close = () => {};
  let retry: ReturnType<typeof setTimeout> | undefined;
  let retryAttempt = 0;
  let last = '';
  let lastSessionStatuses = '';
  let hasLiveReader = false;
  const emit = (value: MachinePresence) => {
    const next = JSON.stringify(value);
    if (last === next) return;
    last = next;
    publish(value);
  };
  const emitSessionStatuses = (
    statuses: Map<string, LiveSessionStatus>,
    reader: LiveSessionStatusReader,
  ) => {
    const next = JSON.stringify(
      [...statuses.entries()].sort(([a], [b]) => (a < b ? -1 : a > b ? 1 : 0)),
    );
    if (hasLiveReader && lastSessionStatuses === next) return;
    hasLiveReader = true;
    lastSessionStatuses = next;
    onLiveSessionStatuses?.(reader);
  };
  const unknown = () => {
    onSessionReader?.(undefined);
    if (hasLiveReader) {
      hasLiveReader = false;
      lastSessionStatuses = '';
      onLiveSessionStatuses?.(undefined);
    }
    emit({ state: 'unknown', onlineMachineIds: [] });
  };
  const start = async () => {
    const version = ++generation;
    close();
    unknown();
    try {
      const grant = await getGrant();
      if (stopped || version !== generation) return;
      const store = new EphemeralStore(machinePresenceTTL);
      const webSocket = streamsWebSocket(
        getGrant,
        grant.gatewayBaseUrl,
        workspace,
      );
      const room = new EphemeralStreamCrdt({
        streamUrl: presenceURL(grant, workspace),
        auth: async () => (await getGrant()).token,
        // A shard presence URL still joins over the grant gateway's pooled socket.
        ...(webSocket ? { webSocket } : {}),
        adaptor: EphemeralStoreAdaptor(store),
      });
      let joined = false;
      let disconnectedAt = Date.now();
      let cachedLiveEntries = new Map<
        string,
        { status: LiveSessionStatus; expiresAt: number }
      >();
      const readLiveSessionStatus: LiveSessionStatusReader = (sessionId) => {
        if (stopped || version !== generation || !joined) return undefined;
        const entry = cachedLiveEntries.get(sessionId);
        if (!entry) return undefined;
        if (Date.now() >= entry.expiresAt) {
          cachedLiveEntries.delete(sessionId);
          return undefined;
        }
        return entry.status;
      };
      const readSessionStatus: SessionPresenceReader = (sessionId) => {
        const status = readLiveSessionStatus(sessionId);
        return status ? sessionPresenceDetail(status) : undefined;
      };
      const emitSnapshot = () => {
        if (stopped || version !== generation || !joined) return;
        const allStates = store.getAllStates();
        const now = Date.now();
        const nextEntries = activeLiveSessionEntries(allStates, now);
        cachedLiveEntries = nextEntries;
        const nextStatuses = new Map<string, LiveSessionStatus>();
        for (const [sessionId, entry] of nextEntries) {
          nextStatuses.set(sessionId, entry.status);
        }
        emit({
          state: 'live',
          onlineMachineIds: onlineMachines(allStates, now),
        });
        emitSessionStatuses(nextStatuses, readLiveSessionStatus);
      };
      const detach = store.subscribe(emitSnapshot);
      const tick = setInterval(() => {
        if (!joined && Date.now() - disconnectedAt >= 25_000) reconnect();
        else emitSnapshot();
      }, 5_000);
      close = () => {
        clearInterval(tick);
        detach();
        cachedLiveEntries.clear();
        onSessionReader?.(undefined);
        // Close transport before destroying its WASM store. Only dispose
        // releases the pooled WebSocket lease; `close` alone keeps it open.
        void (webSocket ? room.disposeLegacy() : room.close())
          .catch(() => {})
          .finally(() => store.destroy());
      };
      const result = await room.join({
        onStatusChange: (status) => {
          if (stopped || version !== generation) return;
          if (joined && status !== 'joined') disconnectedAt = Date.now();
          joined = status === 'joined';
          if (joined) {
            retryAttempt = 0;
            onSessionReader?.(readSessionStatus);
            emitSnapshot();
          } else {
            cachedLiveEntries.clear();
            unknown();
            if (status === 'error' || status === 'disconnected') reconnect();
          }
        },
      });
      if (!result.ok && version === generation) reconnect();
    } catch {
      if (version === generation) reconnect();
    }
  };
  function reconnect() {
    if (stopped || retry) return;
    ++generation;
    close();
    close = () => {};
    unknown();
    const delayMs = Math.min(30_000, 3_000 * 2 ** Math.min(retryAttempt++, 4));
    retry = setTimeout(() => {
      retry = undefined;
      void start();
    }, delayMs);
  }
  void start();
  return () => {
    stopped = true;
    ++generation;
    clearTimeout(retry);
    close();
    unknown();
  };
}
