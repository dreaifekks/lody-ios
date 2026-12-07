import { z } from 'zod/v4';

export const RepoStorageUpdateRow = z
  .object({
    id: z.number().int().nonnegative(),
    data: z.string(),
  })
  .meta({ id: 'RepoStorageUpdateRow' });

export const RepoStorageCheckpoint = z
  .object({
    generation: z.string().min(1),
    cursorsJson: z.string(),
  })
  .meta({ id: 'RepoStorageCheckpoint' });

export const RepoStorageWriteItem = z
  .discriminatedUnion('type', [
    z.object({
      type: z.literal('doc-snapshot'),
      docId: z.string().min(1),
      data: z.string(),
      expectedDigest: z.string().optional(),
    }),
    z.object({
      type: z.literal('doc-update'),
      docId: z.string().min(1),
      data: z.string(),
    }),
    z.object({
      type: z.literal('flock-doc-snapshot'),
      flockDocId: z.string().min(1),
      data: z.string(),
    }),
    z.object({
      type: z.literal('flock-doc-update'),
      flockDocId: z.string().min(1),
      data: z.string(),
    }),
    z.object({
      type: z.literal('meta-snapshot'),
      data: z.string(),
      expectedDigest: z.string().optional(),
    }),
    z.object({
      type: z.literal('meta-update'),
      data: z.string(),
    }),
  ])
  .meta({ id: 'RepoStorageWriteItem' });
export type RepoStorageWriteItem = z.input<typeof RepoStorageWriteItem>;

export const RepoStorageParams = z
  .discriminatedUnion('operation', [
    z.object({
      operation: z.literal('loadDoc'),
      workspaceId: z.string().min(1),
      accountId: z.string(),
      docId: z.string().min(1),
    }),
    z.object({
      operation: z.literal('saveDocSnapshot'),
      workspaceId: z.string().min(1),
      accountId: z.string(),
      docId: z.string().min(1),
      snapshot: z.string(),
      deleteUpdatesUpTo: z.number().int().nonnegative().optional(),
    }),
    z.object({
      operation: z.literal('deleteDoc'),
      workspaceId: z.string().min(1),
      accountId: z.string(),
      docId: z.string().min(1),
    }),
    z.object({
      operation: z.literal('captureReplica'),
      workspaceId: z.string().min(1),
      accountId: z.string(),
      flockDocId: z.string().min(1).optional(),
      createCheckpoint: z.boolean(),
    }),
    z.object({
      operation: z.literal('compactFlock'),
      workspaceId: z.string().min(1),
      accountId: z.string(),
      flockDocId: z.string().min(1).optional(),
      hadSnapshot: z.boolean(),
      expectedDigest: z.string().optional(),
      maxUpdateId: z.number().int().nonnegative(),
      snapshot: z.string(),
    }),
    z.object({
      operation: z.literal('deleteFlockDoc'),
      workspaceId: z.string().min(1),
      accountId: z.string(),
      flockDocId: z.string().min(1),
    }),
    z.object({
      operation: z.literal('writeCheckpoint'),
      workspaceId: z.string().min(1),
      accountId: z.string(),
      flockDocId: z.string().min(1).optional(),
      generation: z.string().min(1),
      streamUrl: z.string().min(1),
      cursorJson: z.string().optional(),
    }),
    z.object({
      operation: z.literal('saveMany'),
      workspaceId: z.string().min(1),
      accountId: z.string(),
      payloads: z.array(RepoStorageWriteItem),
    }),
    z.object({
      operation: z.literal('docCursorIndexLoad'),
      workspaceId: z.string().min(1),
      accountId: z.string(),
      docId: z.string().min(1),
    }),
    z.object({
      operation: z.literal('docCursorIndexAdd'),
      workspaceId: z.string().min(1),
      accountId: z.string(),
      docId: z.string().min(1),
      streamUrl: z.string().min(1),
    }),
    z.object({
      operation: z.literal('docCursorIndexDelete'),
      workspaceId: z.string().min(1),
      accountId: z.string(),
      docId: z.string().min(1),
    }),
    z.object({
      operation: z.literal('loadCursor'),
      workspaceId: z.string().min(1),
      accountId: z.string(),
      streamUrl: z.string().min(1),
    }),
    z.object({
      operation: z.literal('saveCursor'),
      workspaceId: z.string().min(1),
      accountId: z.string(),
      streamUrl: z.string().min(1),
      cursorJson: z.string(),
    }),
    z.object({
      operation: z.literal('deleteCursor'),
      workspaceId: z.string().min(1),
      accountId: z.string(),
      streamUrl: z.string().min(1),
    }),
    z.object({
      operation: z.literal('loadRecovery'),
      workspaceId: z.string().min(1),
      accountId: z.string(),
      streamUrl: z.string().min(1),
    }),
    z.object({
      operation: z.literal('saveRecovery'),
      workspaceId: z.string().min(1),
      accountId: z.string(),
      streamUrl: z.string().min(1),
      recordJson: z.string(),
    }),
    z.object({
      operation: z.literal('deleteRecovery'),
      workspaceId: z.string().min(1),
      accountId: z.string(),
      streamUrl: z.string().min(1),
    }),
  ])
  .meta({ id: 'RepoStorageParams' });
export type RepoStorageParams = z.input<typeof RepoStorageParams>;

export const RepoStorageResult = z
  .object({
    snapshot: z.string().optional(),
    snapshotDigest: z.string().optional(),
    updates: z.array(RepoStorageUpdateRow).optional(),
    checkpoint: RepoStorageCheckpoint.optional(),
    applied: z.boolean().optional(),
    digests: z.record(z.string(), z.string()).optional(),
    urls: z.array(z.string()).optional(),
    cursorJson: z.string().optional(),
    recordJson: z.string().optional(),
  })
  .meta({ id: 'RepoStorageResult' });
export type RepoStorageResult = z.output<typeof RepoStorageResult>;
