import type { RpcReply } from './machine-rpc.ts';

export const TITLE_REGENERATION_CAPABILITY = 'sessionTitleRegeneration';
export const TITLE_REGENERATION_TIMEOUT_MS = 60_000;
const MAX_TITLE_LENGTH = 200;

export type GenerateSessionTitleErrorCode =
  | 'session_not_found'
  | 'session_archived'
  | 'machine_access_denied'
  | 'empty_history'
  | 'provider_unavailable'
  | 'generation_failed'
  | 'timeout'
  | 'cancelled'
  | 'unsupported'
  | 'internal_error';

export type GenerateSessionTitleOutcome =
  | { state: 'ready'; title: string }
  | {
      state: 'failed';
      code: GenerateSessionTitleErrorCode;
      message?: string;
    };

const DAEMON_ERROR_CODE_MAP: Record<string, GenerateSessionTitleErrorCode> = {
  SESSION_NOT_FOUND: 'session_not_found',
  SESSION_ARCHIVED: 'session_archived',
  MACHINE_ACCESS_DENIED: 'machine_access_denied',
  EMPTY_HISTORY: 'empty_history',
  PROVIDER_UNAVAILABLE: 'provider_unavailable',
  GENERATION_FAILED: 'generation_failed',
  TIMEOUT: 'timeout',
  CANCELLED: 'cancelled',
  UNSUPPORTED: 'unsupported',
  INTERNAL_ERROR: 'internal_error',
};

export function supportsSessionTitleRegeneration(
  capabilities: Record<string, unknown> | null | undefined,
): boolean {
  if (!capabilities || typeof capabilities !== 'object') return false;
  return Number(capabilities[TITLE_REGENERATION_CAPABILITY]) >= 1;
}

function trimmedString(value: unknown): string | undefined {
  if (typeof value !== 'string') return undefined;
  const trimmed = value.trim();
  return trimmed.length > 0 ? trimmed : undefined;
}

function normalizePlainTextTitle(value: unknown): string | undefined {
  if (typeof value !== 'string') return undefined;
  const normalized = value.replace(/[\r\n]+/g, ' ').trim();
  return normalized.length > 0
    ? normalized.slice(0, MAX_TITLE_LENGTH)
    : undefined;
}

function isUnsupportedRpcError(error: {
  code?: unknown;
  message?: unknown;
}): boolean {
  const code = error.code;
  if (code === -32601 || code === '-32601') return true;
  if (typeof code === 'string') {
    const normalized = code.trim().toLowerCase();
    if (
      normalized === 'method_not_found' ||
      normalized === 'method_unavailable' ||
      normalized === 'unsupported' ||
      normalized === 'unsupported_method' ||
      normalized === 'unsupported_protocol'
    ) {
      return true;
    }
  }
  const message = trimmedString(error.message)?.toLowerCase() ?? '';
  return (
    message.includes('method not found') ||
    message.includes('unsupported method') ||
    message.includes('method_unavailable')
  );
}

export function decodeGenerateSessionTitleReply(
  sessionId: string,
  reply: RpcReply,
): GenerateSessionTitleOutcome {
  if (reply.error) {
    const message = trimmedString(reply.error.message);
    return {
      state: 'failed',
      code: isUnsupportedRpcError(reply.error)
        ? 'unsupported'
        : 'internal_error',
      ...(message ? { message } : {}),
    };
  }
  const raw = reply.result;
  if (!raw || typeof raw !== 'object' || Array.isArray(raw)) {
    return { state: 'failed', code: 'generation_failed' };
  }
  const result = raw as Record<string, unknown>;
  if (
    result.type !== 'session/generate-title_response' ||
    result.sessionId !== sessionId
  ) {
    return { state: 'failed', code: 'generation_failed' };
  }
  if (result.success === true) {
    const title = normalizePlainTextTitle(result.title);
    if (title) {
      return { state: 'ready', title };
    }
    return { state: 'failed', code: 'generation_failed' };
  }
  const errorObject =
    result.error &&
    typeof result.error === 'object' &&
    !Array.isArray(result.error)
      ? (result.error as Record<string, unknown>)
      : undefined;
  const daemonCode = trimmedString(errorObject?.code);
  const code =
    (daemonCode ? DAEMON_ERROR_CODE_MAP[daemonCode] : undefined) ??
    'generation_failed';
  const message = trimmedString(errorObject?.message);
  return {
    state: 'failed',
    code,
    ...(message ? { message } : {}),
  };
}

export async function runGenerateSessionTitle(options: {
  sessionId: string;
  machineId: string | undefined;
  archived: boolean;
  requestedByUserId: string | undefined;
  capabilities: Record<string, unknown> | undefined;
  signal?: AbortSignal;
  timeoutMs?: number;
  callRpc: (
    machineId: string,
    params: { sessionId: string; requestedByUserId: string },
    signal: AbortSignal,
    timeoutMs: number,
  ) => Promise<RpcReply>;
}): Promise<GenerateSessionTitleOutcome> {
  if (options.archived) {
    return { state: 'failed', code: 'session_archived' };
  }
  const machineId = trimmedString(options.machineId);
  const requestedByUserId = trimmedString(options.requestedByUserId);
  if (!machineId || !requestedByUserId) {
    return { state: 'failed', code: 'machine_access_denied' };
  }
  if (!supportsSessionTitleRegeneration(options.capabilities)) {
    return { state: 'failed', code: 'unsupported' };
  }
  if (options.signal?.aborted) {
    return { state: 'failed', code: 'cancelled' };
  }

  const timeoutMs = options.timeoutMs ?? TITLE_REGENERATION_TIMEOUT_MS;
  const controller = new AbortController();
  const onExternalAbort = () => controller.abort('cancelled');
  options.signal?.addEventListener('abort', onExternalAbort, { once: true });
  const timer = setTimeout(() => controller.abort('timeout'), timeoutMs);

  try {
    const reply = await options.callRpc(
      machineId,
      { sessionId: options.sessionId, requestedByUserId },
      controller.signal,
      timeoutMs,
    );
    if (options.signal?.aborted) {
      return { state: 'failed', code: 'cancelled' };
    }
    return decodeGenerateSessionTitleReply(options.sessionId, reply);
  } catch (error) {
    if (controller.signal.aborted) {
      return {
        state: 'failed',
        code: controller.signal.reason === 'timeout' ? 'timeout' : 'cancelled',
      };
    }
    const errorCode =
      error && typeof error === 'object' && 'code' in error
        ? (error as { code?: unknown }).code
        : undefined;
    if (errorCode === 'timeout') {
      return { state: 'failed', code: 'timeout' };
    }
    const message =
      error instanceof Error ? trimmedString(error.message) : undefined;
    return {
      state: 'failed',
      code: 'generation_failed',
      ...(message ? { message } : {}),
    };
  } finally {
    clearTimeout(timer);
    options.signal?.removeEventListener('abort', onExternalAbort);
  }
}
