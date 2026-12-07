import { z } from 'zod/v4';

const workspaceId = z.string().min(1);
const userId = z.string().min(1);
const todayDate = z.string().regex(/^\d{4}-\d{2}-\d{2}$/);
const nodeId = z.string().min(1);

export const TodayMention = z
  .object({
    start: z.number().int().nonnegative(),
    kind: z.string(),
    id: z.string(),
  })
  .meta({ id: 'TodayMention' });
export type TodayMention = z.infer<typeof TodayMention>;

export const TodayTodoState = z
  .enum(['todo', 'done'])
  .meta({ id: 'TodayTodoState' });
export type TodayTodoState = z.infer<typeof TodayTodoState>;

export const TodaySyncState = z
  .enum(['idle', 'syncing', 'live', 'offline'])
  .meta({ id: 'TodaySyncState' });
export type TodaySyncState = z.infer<typeof TodaySyncState>;

export const TodayRow = z
  .object({
    id: nodeId,
    parentId: z.string().nullable(),
    depth: z.number().int().nonnegative(),
    text: z.string(),
    mentions: z.array(TodayMention),
    collapsed: z.boolean(),
    hasChildren: z.boolean(),
    descendantCount: z.number().int().nonnegative(),
    todo: TodayTodoState.optional(),
  })
  .meta({ id: 'TodayRow' });
export type TodayRow = z.infer<typeof TodayRow>;

export const TodayFocusIntent = z
  .discriminatedUnion('kind', [
    z.object({
      kind: z.literal('caret'),
      nodeId,
      offset: z.number().int().nonnegative().optional(),
      toEnd: z.boolean(),
    }),
    z.object({
      kind: z.literal('blockSelect'),
      nodeIds: z.array(nodeId),
    }),
  ])
  .meta({ id: 'TodayFocusIntent' });
export type TodayFocusIntent = z.infer<typeof TodayFocusIntent>;

export const TodayBreadcrumb = z
  .object({
    id: nodeId,
    text: z.string(),
    mentions: z.array(TodayMention),
  })
  .meta({ id: 'TodayBreadcrumb' });
export type TodayBreadcrumb = z.infer<typeof TodayBreadcrumb>;

export const TodayPageSnapshotPayload = z
  .object({
    workspaceId,
    userId,
    date: todayDate,
    visible: z.array(TodayRow),
    isEmpty: z.boolean(),
    canUndo: z.boolean(),
    canRedo: z.boolean(),
    syncState: TodaySyncState,
    revision: z.number().int().nonnegative(),
    focusIntent: TodayFocusIntent.optional(),
    snapshotBase64: z.string().optional(),
  })
  .meta({ id: 'TodayPageSnapshotPayload' });
export type TodayPageSnapshotPayload = z.infer<typeof TodayPageSnapshotPayload>;

export const TodaySubtreePayload = z
  .object({
    workspaceId,
    userId,
    date: todayDate,
    rootId: nodeId,
    exists: z.boolean(),
    root: TodayRow.optional(),
    breadcrumbs: z.array(TodayBreadcrumb),
    visible: z.array(TodayRow),
    isEmpty: z.boolean(),
    canUndo: z.boolean(),
    canRedo: z.boolean(),
    syncState: TodaySyncState,
    revision: z.number().int().nonnegative(),
  })
  .meta({ id: 'TodaySubtreePayload' });
export type TodaySubtreePayload = z.infer<typeof TodaySubtreePayload>;

export const TodayListDatesParams = z
  .object({
    workspaceId,
    userId,
  })
  .meta({ id: 'TodayListDatesParams' });

export const TodayListDatesResult = z
  .object({
    workspaceId,
    userId,
    /** Registered dates for this user, newest first (`YYYY-MM-DD`). */
    dates: z.array(todayDate),
  })
  .meta({ id: 'TodayListDatesResult' });

export const TodayDatesChangedEvent = z
  .object({
    workspaceId,
    userId,
    dates: z.array(todayDate),
  })
  .meta({ id: 'TodayDatesChangedEvent' });

export const TodayOpenPageParams = z
  .object({
    workspaceId,
    userId,
    date: todayDate,
    cachedSnapshotBase64: z.string().optional(),
  })
  .meta({ id: 'TodayOpenPageParams' });

export const TodayClosePageParams = z
  .object({
    workspaceId,
    userId,
    date: todayDate,
  })
  .meta({ id: 'TodayClosePageParams' });

export const TodayGetSubtreeParams = z
  .object({
    workspaceId,
    userId,
    date: todayDate,
    rootId: nodeId,
  })
  .meta({ id: 'TodayGetSubtreeParams' });

export const TodayPasteKind = z
  .enum(['page-start', 'page-end', 'after', 'text'])
  .meta({ id: 'TodayPasteKind' });

export const TodayCommand = z
  .discriminatedUnion('type', [
    z.object({
      type: z.literal('setSelection'),
      nodeId: nodeId.optional(),
      anchor: z.number().int().nonnegative().optional(),
      focus: z.number().int().nonnegative().optional(),
      blockSelect: z.array(nodeId).optional(),
    }),
    z.object({
      type: z.literal('editText'),
      nodeId,
      text: z.string(),
      mentions: z.array(TodayMention),
      caretOffset: z.number().int().nonnegative().optional(),
    }),
    z.object({
      type: z.literal('insertFirst'),
      text: z.string().optional(),
      parentId: nodeId.optional(),
    }),
    z.object({
      type: z.literal('split'),
      nodeId,
      offset: z.number().int().nonnegative(),
      intoChildren: z.boolean().optional(),
    }),
    z.object({
      type: z.literal('enterOnEmpty'),
      nodeId,
      within: nodeId.optional(),
    }),
    z.object({
      type: z.literal('mergeWithPrevious'),
      nodeId,
      within: nodeId.optional(),
    }),
    z.object({
      type: z.literal('mergeWithNext'),
      nodeId,
      within: nodeId.optional(),
    }),
    z.object({
      type: z.literal('indent'),
      ids: z.array(nodeId),
    }),
    z.object({
      type: z.literal('outdent'),
      ids: z.array(nodeId),
      within: nodeId.optional(),
    }),
    z.object({
      type: z.literal('moveUp'),
      ids: z.array(nodeId),
    }),
    z.object({
      type: z.literal('moveDown'),
      ids: z.array(nodeId),
    }),
    z.object({
      type: z.literal('moveTo'),
      ids: z.array(nodeId),
      parentId: z.string().nullable(),
      index: z.number().int().nonnegative(),
    }),
    z.object({
      type: z.literal('moveAcross'),
      ids: z.array(nodeId),
      targetDate: todayDate,
      parentId: nodeId.optional(),
      index: z.number().int().nonnegative().optional(),
      within: nodeId.optional(),
    }),
    z.object({
      type: z.literal('cycleTodo'),
      ids: z.array(nodeId),
    }),
    z.object({
      type: z.literal('setTodo'),
      ids: z.array(nodeId),
      state: z.enum(['todo', 'done', 'none']),
    }),
    z.object({
      type: z.literal('setCollapsed'),
      nodeId,
      collapsed: z.boolean(),
    }),
    z.object({
      type: z.literal('deleteNodes'),
      ids: z.array(nodeId),
      within: nodeId.optional(),
    }),
    z.object({
      type: z.literal('insertMention'),
      nodeId,
      offset: z.number().int().nonnegative(),
      deleteCount: z.number().int().nonnegative(),
      kind: z.string().min(1),
      id: z.string().min(1),
    }),
    z.object({
      type: z.literal('insertMentionNode'),
      parentId: z.string().nullable(),
      index: z.number().int().nonnegative(),
      kind: z.string().min(1),
      id: z.string().min(1),
    }),
    z.object({
      type: z.literal('convertToMention'),
      nodeId,
      kind: z.string().min(1),
      id: z.string().min(1),
      expectedText: z.string(),
      expectedMentions: z.array(TodayMention),
    }),
    z.object({
      type: z.literal('pasteText'),
      positionKind: TodayPasteKind,
      nodeId: nodeId.optional(),
      offset: z.number().int().nonnegative().optional(),
      text: z.string(),
    }),
    z.object({
      type: z.literal('pasteFragments'),
      positionKind: TodayPasteKind,
      nodeId: nodeId.optional(),
      offset: z.number().int().nonnegative().optional(),
      fragmentsJson: z.string(),
    }),
    z.object({
      type: z.literal('undo'),
    }),
    z.object({
      type: z.literal('redo'),
    }),
  ])
  .meta({ id: 'TodayCommand' });
export type TodayCommand = z.infer<typeof TodayCommand>;

export const TodayCommandParams = z
  .object({
    workspaceId,
    userId,
    date: todayDate,
    command: TodayCommand,
  })
  .meta({ id: 'TodayCommandParams' });

export const TodayCommandResult = z
  .object({
    changed: z.boolean(),
    page: TodayPageSnapshotPayload,
    otherPage: TodayPageSnapshotPayload.optional(),
  })
  .meta({ id: 'TodayCommandResult' });

export const TodayExtractParams = z
  .object({
    workspaceId,
    userId,
    date: todayDate,
    ids: z.array(nodeId),
    includeAncestors: z.boolean().optional(),
  })
  .meta({ id: 'TodayExtractParams' });

export const TodayExtractResult = z
  .object({
    fragmentsJson: z.string(),
    markdown: z.string(),
    markdownWithAncestors: z.string().optional(),
  })
  .meta({ id: 'TodayExtractResult' });

export const TodayAppendSessionParams = z
  .object({
    workspaceId,
    userId,
    date: todayDate,
    sessionId: z.string().min(1),
    cachedSnapshotBase64: z.string().optional(),
  })
  .meta({ id: 'TodayAppendSessionParams' });

export const TodayAppendSessionResult = z
  .object({
    nodeId,
    snapshotBase64: z.string().optional(),
  })
  .meta({ id: 'TodayAppendSessionResult' });
