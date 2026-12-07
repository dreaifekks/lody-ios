export type WorkspaceRepoRoomFailure = {
  readonly kind: 'storage' | 'transport';
  readonly code: string;
  readonly error: unknown;
  readonly at: number;
};

export function workspaceRepoErrorCode(error: unknown): string {
  if (!error || typeof error !== 'object') return 'unknown';
  const record = error as {
    code?: unknown;
    streamsCode?: unknown;
    name?: unknown;
    cause?: unknown;
  };
  for (const candidate of [record.code, record.streamsCode]) {
    if (typeof candidate === 'string' && candidate.length > 0) {
      const normalized = candidate
        .toLowerCase()
        .replace(/[^a-z0-9_]+/g, '_')
        .replace(/^_+|_+$/g, '')
        .slice(0, 48);
      if (/^[a-z][a-z0-9_]*$/.test(normalized)) return normalized;
    }
  }
  if (typeof record.name === 'string' && record.name.length > 0) {
    const normalized = record.name
      .replace(/([a-z0-9])([A-Z])/g, '$1_$2')
      .toLowerCase()
      .replace(/[^a-z0-9_]+/g, '_')
      .replace(/^_+|_+$/g, '')
      .slice(0, 48);
    if (
      /^[a-z][a-z0-9_]*$/.test(normalized) &&
      normalized !== 'error' &&
      normalized !== 'workspace_repo_storage_error'
    ) {
      return normalized;
    }
  }
  if (record.cause) return workspaceRepoErrorCode(record.cause);
  return 'unknown';
}

export class WorkspaceRepoStorageError extends Error {
  readonly code?: string;
  constructor(message: string, cause?: unknown, code?: string) {
    super(message, cause !== undefined ? { cause } : undefined);
    this.name = 'WorkspaceRepoStorageError';
    this.code = code ?? workspaceRepoErrorCode(cause);
  }
}

export function isWorkspaceRepoStorageError(error: unknown): boolean {
  if (error instanceof WorkspaceRepoStorageError) {
    return true;
  }
  if (!error || typeof error !== 'object') return false;
  const record = error as { name?: unknown; code?: unknown; cause?: unknown };
  if (
    record.name === 'WorkspaceRepoStorageError' ||
    record.name === 'NativeSqliteStorageError' ||
    record.name === 'RepoStorageError' ||
    record.name === 'QuotaExceededError' ||
    record.name === 'InvalidStateError' ||
    record.name === 'UnknownError' ||
    record.name === 'AbortError'
  ) {
    return true;
  }
  if (
    typeof record.code === 'string' &&
    (record.code.startsWith('sqlite_') ||
      record.code === 'native_storage_error' ||
      record.code === 'missing_checkpoint')
  ) {
    return true;
  }
  return record.cause ? isWorkspaceRepoStorageError(record.cause) : false;
}
