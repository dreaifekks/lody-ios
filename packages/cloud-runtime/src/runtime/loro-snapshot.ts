import { decodeImportBlobMeta, LoroDoc } from 'loro-crdt/base64';

/**
 * Avoids loro-crdt FastSnapshot import panic (`change_store.rs`:
 * "counter should be continuous") when merging a FastSnapshot with differing
 * SSTable block boundaries onto a non-empty `LoroDoc`.
 */
export function importSnapshotIntoDoc(doc: LoroDoc, snapshot: Uint8Array) {
  const currentVersion = doc.oplogVersion();
  try {
    if (currentVersion.length() === 0) return doc.import(snapshot);
    let isFastSnapshot = false;
    try {
      const meta = decodeImportBlobMeta(snapshot, false);
      try {
        isFastSnapshot = meta.mode === 'snapshot';
      } finally {
        meta.partialStartVersionVector?.free?.();
        meta.partialEndVersionVector?.free?.();
      }
    } catch {
      isFastSnapshot = false;
    }
    if (!isFastSnapshot) return doc.import(snapshot);
    let delta: Uint8Array | undefined;
    const tmp = LoroDoc.fromSnapshot(snapshot);
    try {
      if (!tmp.isShallow()) {
        delta = tmp.export({ mode: 'update', from: currentVersion });
      }
    } finally {
      tmp.free?.();
    }
    return doc.import(delta ?? snapshot);
  } finally {
    currentVersion.free?.();
  }
}
