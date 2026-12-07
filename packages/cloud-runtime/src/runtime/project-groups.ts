import { openSettings } from './settings';
import {
  listWorkspaceProjects,
  type WorkspaceProject,
} from '../protocol/project-groups.ts';

type Grant = Parameters<typeof openSettings>[1];

export type WorkspaceProjectsReplica = {
  flock: { scan(): Iterable<{ key: unknown[]; value?: unknown }> };
  missing?: boolean;
  synced?: boolean;
};

/** The workspace's multi-repository projects from `${workspaceId}:wf:workspace`. */
export async function readWorkspaceProjects(
  workspaceId: string,
  grant: Grant,
  signal: AbortSignal,
  workspaceReplica?: () => WorkspaceProjectsReplica | undefined,
): Promise<WorkspaceProject[]> {
  const synced = workspaceReplica?.();
  if (synced?.synced) {
    if (synced.missing) return [];
    return listWorkspaceProjects([...synced.flock.scan()]);
  }
  try {
    const { flock } = await openSettings(
      `${workspaceId}:wf:workspace`,
      grant,
      signal,
      { cached: true },
    );
    return listWorkspaceProjects(flock.scan());
  } catch (error) {
    if (error instanceof Error && error.message === 'not_found') return [];
    if (synced?.missing) return [];
    if (synced) return listWorkspaceProjects([...synced.flock.scan()]);
    throw error;
  }
}
