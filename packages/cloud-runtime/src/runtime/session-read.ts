// Retry reads only. Durable writes and Machine RPC must never use this helper.
const retryWaiters = new Set<() => void>();
let resumeEpoch = 0;

export function wakeSessionReads() {
  resumeEpoch += 1;
  for (const wake of [...retryWaiters]) wake();
}

/**
 * Waits `ms` after an immediate empty live poll to guard against hot loops,
 * while aborting on `signal` and resolving immediately on foreground resume.
 */
export function pauseEmptyPoll(ms: number, signal: AbortSignal): Promise<void> {
  return new Promise<void>((resolve, reject) => {
    if (signal.aborted) {
      reject(signal.reason ?? new Error('cancelled'));
      return;
    }
    const cleanup = () => {
      clearTimeout(timer);
      retryWaiters.delete(wake);
      signal.removeEventListener('abort', abort);
    };
    const abort = () => {
      cleanup();
      reject(signal.reason ?? new Error('cancelled'));
    };
    const wake = () => {
      cleanup();
      resolve();
    };
    const timer = setTimeout(() => {
      cleanup();
      resolve();
    }, ms);
    retryWaiters.add(wake);
    signal.addEventListener('abort', abort, { once: true });
  });
}

function retryAfterOf(error: unknown): number | undefined {
  if (!error || typeof error !== 'object') return undefined;
  const value = (error as { retryAfterMs?: unknown }).retryAfterMs;
  if (typeof value !== 'number' || !Number.isFinite(value) || value <= 0)
    return undefined;
  return value;
}

export async function retrySessionRead<T>(
  signal: AbortSignal,
  read: () => Promise<T>,
  onRetry: (error: unknown) => void,
  { fixedDelayMs }: { fixedDelayMs?: number } = {},
): Promise<T> {
  let delay = fixedDelayMs ?? 1000;
  for (;;) {
    signal.throwIfAborted();
    const startedEpoch = resumeEpoch;
    try {
      const result = await read();
      signal.throwIfAborted();
      return result;
    } catch (error) {
      signal.throwIfAborted();
      onRetry(error);
      signal.throwIfAborted();
      const retryAfter = retryAfterOf(error);
      // If foreground resume arrived while this read was in flight (e.g., native
      // LanHubSchemeHandler.reconnect() failing stale sockets asynchronously
      // after SetActive(true)), retry immediately on the fresh socket once.
      if (resumeEpoch !== startedEpoch && retryAfter === undefined) {
        delay = fixedDelayMs ?? 1000;
        continue;
      }
      const waitMs =
        retryAfter !== undefined ? Math.max(delay, retryAfter) : delay;
      let woke = false;
      await new Promise<void>((resolve, reject) => {
        const cleanup = () => {
          clearTimeout(timer);
          retryWaiters.delete(wake);
          signal.removeEventListener('abort', abort);
        };
        const abort = () => {
          cleanup();
          reject(signal.reason);
        };
        const wake = () => {
          woke = true;
          cleanup();
          resolve();
        };
        const timer = setTimeout(() => {
          cleanup();
          resolve();
        }, waitMs);
        retryWaiters.add(wake);
        signal.addEventListener('abort', abort, { once: true });
      });
      delay = fixedDelayMs ?? (woke ? 1000 : Math.min(delay * 2, 30000));
    }
  }
}
