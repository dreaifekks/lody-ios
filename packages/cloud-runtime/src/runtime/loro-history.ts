import type {
  LoroDoc,
  LoroEventBatch,
  LoroList,
  LoroMap,
  LoroText,
} from 'loro-crdt/base64';
import type { SessionUsage } from '../protocol/session-usage.ts';

function containerKind(value: unknown): string | undefined {
  if (!value || typeof value !== 'object') return undefined;
  const candidate = value as { kind?: unknown; id?: unknown };
  if (
    typeof candidate.kind === 'function' &&
    typeof candidate.id === 'string'
  ) {
    return candidate.kind();
  }
  return undefined;
}

export function isLoroMap(value: unknown): value is LoroMap {
  return containerKind(value) === 'Map';
}

export function isLoroList(value: unknown): value is LoroList {
  return containerKind(value) === 'List';
}

export function isLoroText(value: unknown): value is LoroText {
  return containerKind(value) === 'Text';
}

/**
 * Shallow scalar keys read from a user turn's `inputConfig`.
 * Excludes unbounded fields (`prompt`, `inputBlocks`) so directory reads never
 * materialize message bodies.
 */
const SHALLOW_INPUT_CONFIG_KEYS = [
  'modeId',
  'modelId',
  'cliType',
  'agentType',
  'agentRoleId',
  'agentRoleRevision',
  'taskToolsEnabled',
  'configOptionValues',
  'mcpServerIds',
  'memory',
  'agentRoleSnapshot',
  '_lodyDeliveryKind',
  '_lodySteerTarget',
  '_lodySteerMode',
  '_lodyAutomation',
  '_lodyInputOrigin',
  '_lodyScheduleId',
  'scheduleRun',
  'paReplyTo',
  '_paImmediate',
  'resume',
] as const;

export type HistoryMetaRow = {
  index: number;
  id?: string;
  role?: string;
  status?: string;
  finished?: boolean;
  endedAt?: number;
  userTurnId?: string;
  acpTurnId?: string;
  userId?: string;
  read?: boolean;
  inputConfig?: Record<string, unknown>;
};

type CompactionState = 'active' | 'inactive' | 'none';

export function readScalar(value: unknown): unknown {
  if (isLoroText(value)) return value.toString();
  return value;
}

export function readString(value: unknown): string | undefined {
  const scalar = readScalar(value);
  if (typeof scalar === 'string') return scalar;
  return undefined;
}

export function readField(container: unknown, key: string): unknown {
  if (isLoroMap(container)) return container.get(key);
  if (container && typeof container === 'object' && !Array.isArray(container)) {
    return (container as Record<string, unknown>)[key];
  }
  return undefined;
}

export function readContainerValue(value: unknown): unknown {
  if (isLoroText(value)) return value.toString();
  if (isLoroMap(value) || isLoroList(value)) {
    return value.toJSON();
  }
  return value;
}

export function readShallowInputConfig(
  entry: unknown,
): Record<string, unknown> | undefined {
  const config = readField(entry, 'inputConfig');
  if (isLoroMap(config)) {
    const out: Record<string, unknown> = {};
    let hasAny = false;
    for (const key of SHALLOW_INPUT_CONFIG_KEYS) {
      const field = config.get(key);
      if (field === undefined) continue;
      out[key] = readContainerValue(field);
      hasAny = true;
    }
    return hasAny ? out : undefined;
  }
  if (config && typeof config === 'object' && !Array.isArray(config)) {
    const record = config as Record<string, unknown>;
    const out: Record<string, unknown> = {};
    let hasAny = false;
    for (const key of SHALLOW_INPUT_CONFIG_KEYS) {
      if (record[key] === undefined) continue;
      out[key] = record[key];
      hasAny = true;
    }
    return hasAny ? out : undefined;
  }
  return undefined;
}

function readMetaRow(list: LoroList, index: number): HistoryMetaRow {
  const entry = list.get(index);
  const id = readString(readField(entry, 'id'));
  const role = readString(readField(entry, 'role'));
  const status = readString(readField(entry, 'status'));
  const finishedRaw = readField(entry, 'finished');
  const finished = typeof finishedRaw === 'boolean' ? finishedRaw : undefined;
  const endedAtRaw = readField(entry, 'endedAt');
  const endedAt = typeof endedAtRaw === 'number' ? endedAtRaw : undefined;
  const userTurnId = readString(readField(entry, 'userTurnId'));
  const acpTurnId = readString(readField(entry, 'acpTurnId'));
  const userId = readString(readField(entry, 'userId'));
  const readRaw = readField(entry, 'read');
  const read = typeof readRaw === 'boolean' ? readRaw : undefined;
  const inputConfig =
    role === 'user' ? readShallowInputConfig(entry) : undefined;
  return {
    index,
    ...(id !== undefined ? { id } : {}),
    ...(role !== undefined ? { role } : {}),
    ...(status !== undefined ? { status } : {}),
    ...(finished !== undefined ? { finished } : {}),
    ...(endedAt !== undefined ? { endedAt } : {}),
    ...(userTurnId !== undefined ? { userTurnId } : {}),
    ...(acpTurnId !== undefined ? { acpTurnId } : {}),
    ...(userId !== undefined ? { userId } : {}),
    ...(read !== undefined ? { read } : {}),
    ...(inputConfig !== undefined ? { inputConfig } : {}),
  };
}

function scanEntryCompaction(entry: unknown): CompactionState {
  const items = readField(entry, 'items');
  if (isLoroList(items)) {
    for (let index = items.length - 1; index >= 0; index -= 1) {
      const item = items.get(index);
      if (readString(readField(item, 'type')) !== 'tool_call') continue;
      if (readString(readField(item, 'activityKind')) !== 'context_compaction')
        continue;
      const status = readString(readField(item, 'status'));
      if (status === 'pending' || status === 'in_progress') return 'active';
      return 'inactive';
    }
    return 'none';
  }
  if (Array.isArray(items)) {
    for (let index = items.length - 1; index >= 0; index -= 1) {
      const item = items[index];
      if (item?.type !== 'tool_call') continue;
      if (item.activityKind !== 'context_compaction') continue;
      if (item.status === 'pending' || item.status === 'in_progress')
        return 'active';
      return 'inactive';
    }
  }
  return 'none';
}

export function hasEntryExecutionBlocker(
  list: LoroList,
  index: number,
): boolean {
  if (index < 0 || index >= list.length) return false;
  const items = readField(list.get(index), 'items');
  if (isLoroList(items)) {
    for (let i = 0; i < items.length; i += 1) {
      const item = items.get(i);
      if (readString(readField(item, 'name')) === 'chat_failed') return true;
      const request = readField(item, 'permissionRequest');
      if (request != null && readField(request, 'outcome') === null)
        return true;
    }
    return false;
  }
  if (Array.isArray(items)) {
    return items.some(
      (item: any) =>
        item?.name === 'chat_failed' ||
        item?.permissionRequest?.outcome === null,
    );
  }
  return false;
}

/**
 * Per-LoroDoc incremental metadata directory and container-level dirty tracker.
 * Reads scalar fields only — never calls `history.toJSON()` or `doc.toJSON()`.
 */
export class LoroHistoryIndex {
  private readonly doc: LoroDoc;
  private readonly list: LoroList;
  private readonly unsubscribe: () => void;
  private readonly containerVersions = new Map<string, number>();
  private readonly turnCompaction = new Map<string, CompactionState>();
  private rows: HistoryMetaRow[] = [];
  private rowsBuilt = false;
  private changeTick = 1;
  private observedOpCount: number;
  private observedPendingTxn: number;
  private _generation = 1;
  private _userTurnCount = 0;
  private readonly _landedUserIds = new Set<string>();
  private readonly _entryIds = new Set<string>();
  private disposed = false;

  constructor(doc: LoroDoc) {
    this.doc = doc;
    this.list = doc.getList('history');
    this.observedOpCount = doc.opCount();
    this.observedPendingTxn = doc.getPendingTxnLength();
    this.unsubscribe = doc.subscribe((batch) => {
      this.onBatch(batch);
    });
  }

  get generation(): number {
    this.ensureFresh();
    return this._generation;
  }

  get userTurnCount(): number {
    this.ensureFresh();
    this.ensureRows();
    return this._userTurnCount;
  }

  get landedUserIds(): ReadonlySet<string> {
    this.ensureFresh();
    this.ensureRows();
    return this._landedUserIds;
  }

  get entryIds(): ReadonlySet<string> {
    this.ensureFresh();
    this.ensureRows();
    return this._entryIds;
  }

  getRows(): readonly HistoryMetaRow[] {
    this.ensureFresh();
    this.ensureRows();
    return this.rows;
  }

  containerVersionOf(containerId: string): number {
    this.ensureFresh();
    return this.containerVersions.get(containerId) ?? 0;
  }

  /**
   * Latest context-compaction status across the full history without
   * materializing turn bodies. Caches per-turn status by Loro container ID so
   * streaming deltas only inspect the single dirty turn.
   */
  readSessionUsage(): SessionUsage {
    this.ensureFresh();
    for (let index = this.list.length - 1; index >= 0; index -= 1) {
      const entry = this.list.get(index);
      let state: CompactionState;
      if (isLoroMap(entry)) {
        const cached = this.turnCompaction.get(entry.id);
        if (cached !== undefined) {
          state = cached;
        } else {
          state = scanEntryCompaction(entry);
          this.turnCompaction.set(entry.id, state);
        }
      } else {
        state = scanEntryCompaction(entry);
      }
      if (state === 'none') continue;
      return {
        context: null,
        quotaEligible: false,
        quota: null,
        isContextCompacting: state === 'active',
      };
    }
    return {
      context: null,
      quotaEligible: false,
      quota: null,
      isContextCompacting: false,
    };
  }

  dispose(): void {
    if (this.disposed) return;
    this.disposed = true;
    this.unsubscribe();
    this.containerVersions.clear();
    this.turnCompaction.clear();
    this.rows = [];
    this._landedUserIds.clear();
    this._entryIds.clear();
  }

  private invalidateAll(): void {
    this._generation += 1;
    this.rowsBuilt = false;
    this.turnCompaction.clear();
    this.containerVersions.clear();
  }

  private ensureFresh(): void {
    const opCount = this.doc.opCount();
    const pendingTxn = this.doc.getPendingTxnLength();
    if (
      opCount !== this.observedOpCount ||
      pendingTxn !== this.observedPendingTxn
    ) {
      this.observedOpCount = opCount;
      this.observedPendingTxn = pendingTxn;
      this.invalidateAll();
    }
  }

  private ensureRows(): void {
    if (this.rowsBuilt && this.rows.length === this.list.length) return;
    this.rebuildRows();
  }

  private rebuildRows(): void {
    const length = this.list.length;
    const next: HistoryMetaRow[] = new Array(length);
    this._userTurnCount = 0;
    this._landedUserIds.clear();
    this._entryIds.clear();
    for (let index = 0; index < length; index += 1) {
      const row = readMetaRow(this.list, index);
      next[index] = row;
      this.addRowToSets(row);
    }
    this.rows = next;
    this.rowsBuilt = true;
  }

  private addRowToSets(row: HistoryMetaRow): void {
    if (row.id) this._entryIds.add(row.id);
    if (row.role === 'user') {
      this._userTurnCount += 1;
      if (row.id) this._landedUserIds.add(row.id);
    }
  }

  private rebuildSets(): void {
    this._userTurnCount = 0;
    this._landedUserIds.clear();
    this._entryIds.clear();
    for (const row of this.rows) this.addRowToSets(row);
  }

  private onBatch(batch: LoroEventBatch): void {
    this.observedOpCount = this.doc.opCount();
    this.observedPendingTxn = this.doc.getPendingTxnLength();

    let touchedHistory = false;
    let structuralRebuild = false;
    let appendOnly = true;
    const dirtyMetaIndices = new Set<number>();

    for (const event of batch.events) {
      const isListRoot =
        event.target === this.list.id && event.diff.type === 'list';
      if (!isListRoot && event.path[0] !== 'history') continue;
      touchedHistory = true;

      if (isListRoot && event.diff.type === 'list') {
        structuralRebuild = true;
        let cursor = 0;
        const oldLength = this.rows.length;
        let appended = 0;
        for (const delta of event.diff.diff) {
          if (delta.retain !== undefined) {
            cursor += delta.retain;
          } else if (delta.delete !== undefined) {
            appendOnly = false;
          } else if (delta.insert !== undefined) {
            if (cursor !== oldLength + appended) appendOnly = false;
            appended += delta.insert.length;
            cursor += delta.insert.length;
          }
        }
        continue;
      }

      // Walk ancestors so both the modified item and its owning turn invalidate.
      let changed = this.doc.getContainerById(event.target);
      while (changed) {
        this.containerVersions.set(changed.id, this.changeTick + 1);
        this.turnCompaction.delete(changed.id);
        changed = changed.parent();
      }

      const turnIndex = event.path[1];
      if (typeof turnIndex !== 'number') {
        structuralRebuild = true;
        appendOnly = false;
        continue;
      }

      if (event.path.length <= 2 || event.path[2] === 'inputConfig') {
        dirtyMetaIndices.add(turnIndex);
      }
    }

    if (!touchedHistory) return;
    this.changeTick += 1;

    if (!this.rowsBuilt) return;

    if (structuralRebuild) {
      if (appendOnly && this.list.length >= this.rows.length) {
        const start = this.rows.length;
        for (let index = start; index < this.list.length; index += 1) {
          const row = readMetaRow(this.list, index);
          this.rows.push(row);
          this.addRowToSets(row);
        }
        for (const index of dirtyMetaIndices) {
          if (index < start && index >= 0 && index < this.rows.length) {
            const previous = this.rows[index];
            const next = readMetaRow(this.list, index);
            this.rows[index] = next;
            if (previous.id !== next.id || previous.role !== next.role) {
              this.rebuildSets();
            }
          }
        }
      } else {
        this._generation += 1;
        this.rowsBuilt = false;
        this.turnCompaction.clear();
      }
      return;
    }

    let setsDirty = false;
    for (const index of dirtyMetaIndices) {
      if (index < 0 || index >= this.rows.length) continue;
      const previous = this.rows[index];
      const next = readMetaRow(this.list, index);
      this.rows[index] = next;
      if (previous.id !== next.id || previous.role !== next.role) {
        setsDirty = true;
      }
    }
    if (setsDirty) this.rebuildSets();
  }
}

const indices = new WeakMap<LoroDoc, LoroHistoryIndex>();

export function getHistoryIndex(doc: LoroDoc): LoroHistoryIndex {
  let index = indices.get(doc);
  if (!index) {
    index = new LoroHistoryIndex(doc);
    indices.set(doc, index);
  }
  return index;
}

export function disposeHistoryIndex(doc: LoroDoc): void {
  const index = indices.get(doc);
  if (!index) return;
  index.dispose();
  indices.delete(doc);
}
