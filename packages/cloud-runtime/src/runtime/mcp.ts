import { openSettings } from './settings';

const object = (value: unknown): Record<string, unknown> =>
  value && typeof value === 'object' && !Array.isArray(value)
    ? (value as Record<string, unknown>)
    : {};
const text = (value: unknown) => (typeof value === 'string' ? value : '');

class McpCatalogUnavailable extends Error {
  constructor(readonly retryable: boolean) {
    super('mcp_catalog_unavailable');
  }
}

export type WorkspaceMcpFallback = {
  flock: { scan(): Iterable<{ key: unknown[]; value?: unknown }> };
  missing?: boolean;
  synced?: boolean;
};

export type McpCatalogServer = {
  id: string;
  name: string;
  transport: 'stdio' | 'http';
  description?: string;
  connectionSummary?: string;
  enabledByDefault: boolean;
};

export type McpCatalogSnapshot = {
  servers: McpCatalogServer[];
  projectDefaults: Record<string, string[]>;
  synced: boolean;
};

type ParsedMcpServer = McpCatalogServer & { configured: boolean };

/**
 * Normalize a workspace Flock `projectMcpDefault` key (`["v1","github",repo]` or
 * `["v1","local",machineId,localProjectId]`) to mobile's project key format.
 */
export function parseProjectMcpKey(rawKey: string): string | undefined {
  try {
    const parts: unknown = JSON.parse(rawKey);
    if (!Array.isArray(parts) || parts[0] !== 'v1') return undefined;
    if (parts[1] === 'github' && parts.length === 3) {
      const repo = text(parts[2]).trim().toLowerCase();
      if (!repo || JSON.stringify(parts) !== rawKey) return undefined;
      return `github:${repo}`;
    }
    if (parts[1] === 'local' && parts.length === 4) {
      const machine = text(parts[2]).trim();
      const localId = text(parts[3]).trim();
      if (!machine || !localId || JSON.stringify(parts) !== rawKey)
        return undefined;
      return `${machine}:local:${localId}`;
    }
  } catch {
    return undefined;
  }
  return undefined;
}

/** Derive mobile's normalized project key from session metadata `project` and `machineId`. */
export function projectMcpKeyFromMeta(
  project: unknown,
  machineId: unknown,
): string | undefined {
  const ref = object(project);
  if (ref.kind === 'github') {
    const repo = text(ref.repoFullName).trim().toLowerCase();
    return repo ? `github:${repo}` : undefined;
  }
  if (ref.kind === 'local') {
    const machine = text(machineId).trim();
    const localId = text(ref.localProjectId).trim();
    return machine && localId ? `${machine}:local:${localId}` : undefined;
  }
  return undefined;
}

/** One-line non-secret connection summary matching Web `describeMcpConnection`. */
function describeMcpConnection(
  connection: Record<string, unknown>,
  transport: 'stdio' | 'http',
): string | undefined {
  if (connection.transport !== transport) return undefined;
  if (transport === 'http') {
    const url = text(connection.url).trim();
    return url || undefined;
  }
  const command = text(connection.command);
  const args = Array.isArray(connection.args)
    ? connection.args.filter((item): item is string => typeof item === 'string')
    : [];
  const parts = [command, ...args].filter((part) => part.length > 0);
  return parts.join(' ') || undefined;
}

function normalizeServerIdList(value: unknown): string[] | undefined {
  if (!Array.isArray(value)) return undefined;
  const seen = new Set<string>();
  const ids: string[] = [];
  for (const item of value) {
    if (typeof item !== 'string') return undefined;
    const trimmed = item.trim();
    if (!trimmed) return undefined;
    if (!seen.has(trimmed)) {
      seen.add(trimmed);
      ids.push(trimmed);
    }
  }
  return ids;
}

export function mcpCatalogFromRows(
  rows: Iterable<{ key: unknown[]; value?: unknown }>,
): { servers: ParsedMcpServer[]; projectDefaults: Record<string, string[]> } {
  const servers: ParsedMcpServer[] = [];
  const projectDefaults: Record<string, string[]> = {};
  for (const row of rows) {
    if (row.key.length !== 2) continue;
    const family = row.key[0];
    const keyId = text(row.key[1]);
    if (!keyId) continue;
    if (family === 'mcpServer') {
      const value = object(row.value);
      const transport = text(value.transport);
      if (value.id !== keyId || (transport !== 'stdio' && transport !== 'http'))
        continue;
      const name = text(value.name).trim();
      if (!name) continue;
      const connection = object(value.connection);
      let configured = false;
      if (connection.transport === transport) {
        configured =
          transport === 'http'
            ? !!text(connection.url).trim()
            : !!text(connection.command).trim();
      }
      const description = text(value.description).trim();
      const connectionSummary = describeMcpConnection(connection, transport);
      servers.push({
        id: keyId,
        name,
        transport,
        ...(description ? { description } : {}),
        ...(connectionSummary ? { connectionSummary } : {}),
        enabledByDefault: value.enabledByDefault === true,
        configured,
      });
      continue;
    }
    if (family === 'projectMcpDefault') {
      const projectKey = parseProjectMcpKey(keyId);
      if (!projectKey) continue;
      const value = object(row.value);
      const ids = normalizeServerIdList(value.ids);
      if (ids !== undefined) projectDefaults[projectKey] = ids;
    }
  }
  servers.sort(
    (a, b) => a.name.localeCompare(b.name) || a.id.localeCompare(b.id),
  );
  return { servers, projectDefaults };
}

function publicSnapshot(parsed: {
  servers: ParsedMcpServer[];
  projectDefaults: Record<string, string[]>;
}): McpCatalogSnapshot {
  return {
    servers: parsed.servers.map(({ configured: _configured, ...item }) => item),
    projectDefaults: parsed.projectDefaults,
    synced: true,
  };
}

export async function readMcpCatalog(
  workspaceId: string,
  grant: Parameters<typeof openSettings>[1],
  signal: AbortSignal,
  checkScope: () => void = () => {},
  options?: {
    workspaceReplica?: () => WorkspaceMcpFallback | undefined;
    onStreamDiscovered?: () => void;
  },
): Promise<McpCatalogSnapshot> {
  checkScope();
  const synced = options?.workspaceReplica?.();
  if (synced?.synced && !synced.missing) {
    return publicSnapshot(mcpCatalogFromRows(synced.flock.scan()));
  }
  const stream = `${workspaceId}:wf:workspace`;
  try {
    const replica = await openSettings(stream, grant, signal, { cached: true });
    if (synced?.missing) options?.onStreamDiscovered?.();
    checkScope();
    return publicSnapshot(mcpCatalogFromRows(replica.flock.scan()));
  } catch (error) {
    if (error instanceof Error && error.message === 'not_found') {
      return { servers: [], projectDefaults: {}, synced: true };
    }
    if (synced?.missing) {
      return { servers: [], projectDefaults: {}, synced: true };
    }
    throw error;
  }
}

// Selection is absent for a fresh draft, but [] explicitly disables all servers.
export async function sessionMcpSelection(
  workspaceId: string,
  grant: Parameters<typeof openSettings>[1],
  persisted: unknown,
  signal: AbortSignal,
  fallback?: () => WorkspaceMcpFallback | undefined,
  projectKey?: string,
): Promise<string[]> {
  if (Array.isArray(persisted) && persisted.length === 0) return [];
  let rows: Iterable<{ key: unknown[]; value?: unknown }> = [];
  const live = fallback?.();
  if (live?.synced) {
    if (live.missing) return [];
    rows = live.flock.scan();
  } else {
    try {
      const { flock } = await openSettings(
        `${workspaceId}:wf:workspace`,
        grant,
        signal,
        { cached: true },
      );
      rows = flock.scan();
    } catch (error) {
      if (error instanceof Error && error.message === 'not_found') return [];
      if (error instanceof Error && error.message === 'workspace_changed')
        throw error;
      if (error instanceof Error && error.message === 'forbidden')
        throw new McpCatalogUnavailable(false);
      const synced = fallback?.();
      if (!synced) {
        // Only known transport failures/deadlines are safe to wait and retry. A
        // forbidden catalog, malformed data or missing connection needs user action.
        const network =
          error instanceof Error &&
          ['network_error', 'timeout'].includes(error.message);
        const interrupted =
          error instanceof Error &&
          (['AbortError', 'TimeoutError'].includes(error.name) ||
            error.message === 'unknown');
        const deadline =
          interrupted &&
          signal.aborted &&
          signal.reason instanceof Error &&
          signal.reason.name === 'TimeoutError';
        throw new McpCatalogUnavailable(network || deadline);
      }
      if (synced.missing) return [];
      rows = synced.flock.scan();
    }
  }
  const { servers, projectDefaults } = mcpCatalogFromRows(rows);
  let selected: unknown[];
  if (Array.isArray(persisted)) {
    selected = persisted;
  } else if (
    projectKey &&
    Object.prototype.hasOwnProperty.call(projectDefaults, projectKey)
  ) {
    selected = projectDefaults[projectKey]!;
  } else {
    selected = servers
      .filter((server) => server.enabledByDefault)
      .map((server) => server.id);
  }
  const available = new Map(servers.map((server) => [server.id, server]));
  const ids = [
    ...new Set(
      selected.filter(
        (id): id is string => typeof id === 'string' && available.has(id),
      ),
    ),
  ];
  if (ids.some((id) => !available.get(id)?.configured))
    throw new Error('mcp_connection_missing');
  return ids;
}
