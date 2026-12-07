import { Flock, type KeyPart, type Value } from '@loro-dev/flock-wasm/base64';
import type { StreamsClient } from '@loro-dev/streams-client';
import { encodeFrame } from '../frames.ts';

const stagingPeers = new WeakMap<Flock, string>();
const stagingTimestamps = new WeakMap<Flock, number>();
const writeQueues = new WeakMap<Flock, Promise<void>>();
const stageBeforeVersions = new WeakMap<Flock, string>();

/** Serialized version of `flock` captured synchronously right before its last staged import. */
export function lastStagedBeforeVersion(flock: Flock): string | undefined {
  return stageBeforeVersions.get(flock);
}

/** Records `flock`'s pre-import version right before importing a staged update. */
export function recordStagedBeforeVersion(flock: Flock) {
  if (typeof flock.version === 'function') {
    stageBeforeVersions.set(flock, JSON.stringify(flock.version()));
  } else {
    stageBeforeVersions.delete(flock);
  }
}

/**
 * Returns one stable staging peer ID per live Flock instance, guaranteed
 * distinct from the live Flock's own peerId so StreamsCrdt never treats the
 * imported ACK as a local write, while preventing unbounded peer accumulation
 * in inclusiveVersion / serverLowerBoundVersion.
 */
export function stagingPeerFor(flock: Flock): string {
  let peer = stagingPeers.get(flock);
  if (!peer) {
    peer = `lody-ios-stage-${crypto.randomUUID()}`;
    stagingPeers.set(flock, peer);
  }
  return peer;
}

/** Strictly monotonic physical time strictly ahead of every entry in `flock`. */
export function nextStagingTimestamp(flock: Flock): number {
  const maxLive =
    typeof flock.getMaxPhysicalTime === 'function'
      ? flock.getMaxPhysicalTime()
      : 0;
  const previous = stagingTimestamps.get(flock) ?? 0;
  const now = Math.max(Date.now(), maxLive + 1, previous + 1);
  stagingTimestamps.set(flock, now);
  return now;
}

/** Serializes staged mutations targeting the same live Flock so HLC clocks stay monotonic per staging peer. */
function serializeFlockWrite<T>(
  flock: Flock,
  work: () => Promise<T>,
): Promise<T> {
  const prev = writeQueues.get(flock) ?? Promise.resolve();
  const next = prev.catch(() => {}).then(work);
  const tail = next.then(
    () => {},
    () => {},
  );
  writeQueues.set(flock, tail);
  void tail.finally(() => {
    if (writeQueues.get(flock) === tail) writeQueues.delete(flock);
  });
  return next;
}

export function streamErrorFromResult(
  result: { code: string; retryAfterMs?: number },
  fallbackMessage?: string,
): Error {
  const error = new Error(fallbackMessage ?? result.code) as Error & {
    retryAfterMs?: number;
  };
  if (typeof result.retryAfterMs === 'number' && result.retryAfterMs > 0) {
    error.retryAfterMs = result.retryAfterMs;
  }
  return error;
}

export type StagedFlock = Pick<Flock, 'get' | 'set' | 'delete'>;

/**
 * Stages a Flock mutation on a lightweight empty Flock using a stable staging
 * peer and an HLC timestamp strictly ahead of `flock`, appends the resulting
 * JSON update via StreamsClient, and imports the update into the live Flock
 * (`importJson`) ONLY after server ACK. Avoids cloning multi-MB Flocks via
 * `exportFile`/`importFile` on every write.
 */
export function stageFlockAppend(
  flock: Flock,
  client: StreamsClient,
  mutate: (staged: StagedFlock) => void,
) {
  return serializeFlockWrite(flock, async () => {
    const now = nextStagingTimestamp(flock);
    const staged = new Flock(stagingPeerFor(flock));
    const localWrites = new Map<string, Value | undefined>();
    const facade: StagedFlock = {
      get(key: KeyPart[]) {
        const id = JSON.stringify(key);
        if (localWrites.has(id)) return localWrites.get(id);
        return flock.get(key);
      },
      set(key: KeyPart[], value: Value | undefined) {
        localWrites.set(JSON.stringify(key), value);
        staged.set(key, value, now);
      },
      delete(key: KeyPart[]) {
        const id = JSON.stringify(key);
        const present = localWrites.has(id)
          ? localWrites.get(id) !== undefined
          : flock.get(key) !== undefined;
        if (!present) return;
        if (staged.get(key) === undefined) {
          staged.set(key, true, now - 1);
        }
        localWrites.set(id, undefined);
        staged.delete(key, now);
      },
    };
    mutate(facade);
    staged.commit();
    const update = staged.exportJson();
    const result = await client.append({
      part: {
        contentType: 'application/octet-stream',
        body: encodeFrame(new TextEncoder().encode(JSON.stringify(update))),
      },
      producer: { producerId: crypto.randomUUID(), epoch: 0, seq: 0 },
    });
    if (!result.ok) throw streamErrorFromResult(result.result);
    recordStagedBeforeVersion(flock);
    flock.importJson(update);
    return update;
  });
}
