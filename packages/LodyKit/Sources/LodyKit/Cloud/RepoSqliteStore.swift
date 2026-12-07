import CryptoKit
import Foundation
import LodyCore
import SQLite3

struct RepoSqliteError: Error, Sendable {
  let code: String
  let sqliteCode: Int32
  let retryable: Bool
}

/// Native SQLite persistence backing `LoroRepo` on iOS.
/// Access only on `RepoSqliteStore.queue` (or an isolated test instance).
final class RepoSqliteStore: @unchecked Sendable {
  static let queue = DispatchQueue(label: "ai.lody.mobile.repo-store", qos: .userInitiated)
  static let shared = RepoSqliteStore()

  private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
  private static let emptyBlobByte: UInt8 = 0

  private var db: OpaquePointer?
  private let url: URL

  init(
    url: URL = FileManager.default
      .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
      .appendingPathComponent("Lody\(BackendEnvironment.storageSuffix)/repo.sqlite")
  ) {
    self.url = url
  }

  deinit {
    close()
  }

  func close() {
    guard let db else { return }
    sqlite3_close_v2(db)
    self.db = nil
  }

  func clearAll() {
    close()
    let fm = FileManager.default
    for suffix in ["", "-wal", "-shm"] {
      let target = URL(fileURLWithPath: url.path + suffix)
      try? fm.removeItem(at: target)
    }
  }

  func execute(_ params: RuntimeContract.RepoStorageParams) throws -> RuntimeContract.RepoStorageResult {
    try open()
    switch params {
    case .loadDoc(let p):
      return try loadDoc(scope: Self.scope(p.accountId, p.workspaceId), docId: p.docId)
    case .saveDocSnapshot(let p):
      return try saveDocSnapshot(
        scope: Self.scope(p.accountId, p.workspaceId),
        docId: p.docId,
        snapshotBase64: p.snapshot,
        deleteUpdatesUpTo: p.deleteUpdatesUpTo
      )
    case .deleteDoc(let p):
      try deleteDoc(scope: Self.scope(p.accountId, p.workspaceId), docId: p.docId)
      return .init()
    case .captureReplica(let p):
      return try captureReplica(
        scope: Self.scope(p.accountId, p.workspaceId),
        flockDocId: p.flockDocId,
        createCheckpoint: p.createCheckpoint
      )
    case .compactFlock(let p):
      return try compactFlock(
        scope: Self.scope(p.accountId, p.workspaceId),
        flockDocId: p.flockDocId,
        hadSnapshot: p.hadSnapshot,
        expectedDigest: p.expectedDigest,
        maxUpdateId: p.maxUpdateId,
        snapshotBase64: p.snapshot
      )
    case .deleteFlockDoc(let p):
      try deleteFlockDoc(scope: Self.scope(p.accountId, p.workspaceId), flockDocId: p.flockDocId)
      return .init()
    case .writeCheckpoint(let p):
      try writeCheckpoint(
        scope: Self.scope(p.accountId, p.workspaceId),
        flockDocId: p.flockDocId,
        generation: p.generation,
        streamUrl: p.streamUrl,
        cursorJson: p.cursorJson
      )
      return .init()
    case .saveMany(let p):
      return try saveMany(scope: Self.scope(p.accountId, p.workspaceId), payloads: p.payloads)
    case .docCursorIndexLoad(let p):
      let urls = try docCursorIndexLoad(scope: Self.scope(p.accountId, p.workspaceId), docId: p.docId)
      return .init(urls: urls)
    case .docCursorIndexAdd(let p):
      try docCursorIndexAdd(scope: Self.scope(p.accountId, p.workspaceId), docId: p.docId, streamUrl: p.streamUrl)
      return .init()
    case .docCursorIndexDelete(let p):
      try docCursorIndexDelete(scope: Self.scope(p.accountId, p.workspaceId), docId: p.docId)
      return .init()
    case .loadCursor(let p):
      let json = try loadCursor(scope: Self.scope(p.accountId, p.workspaceId), streamUrl: p.streamUrl)
      return .init(cursorJson: json)
    case .saveCursor(let p):
      try saveCursor(scope: Self.scope(p.accountId, p.workspaceId), streamUrl: p.streamUrl, cursorJson: p.cursorJson)
      return .init()
    case .deleteCursor(let p):
      try deleteCursor(scope: Self.scope(p.accountId, p.workspaceId), streamUrl: p.streamUrl)
      return .init()
    case .loadRecovery(let p):
      let json = try loadRecovery(scope: Self.scope(p.accountId, p.workspaceId), streamUrl: p.streamUrl)
      return .init(recordJson: json)
    case .saveRecovery(let p):
      try saveRecovery(scope: Self.scope(p.accountId, p.workspaceId), streamUrl: p.streamUrl, recordJson: p.recordJson)
      return .init()
    case .deleteRecovery(let p):
      try deleteRecovery(scope: Self.scope(p.accountId, p.workspaceId), streamUrl: p.streamUrl)
      return .init()
    }
  }

  // MARK: - Open & Schema

  private func open(allowCorruptRecovery: Bool = true) throws {
    if db != nil { return }
    do {
      try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    } catch {
      throw RepoSqliteError(code: "sqlite_ioerr", sqliteCode: SQLITE_IOERR, retryable: false)
    }
    do {
      try openRaw()
    } catch let error as RepoSqliteError
      where allowCorruptRecovery && (error.code == "sqlite_corrupt" || error.code == "sqlite_notadb")
    {
      clearAll()
      try openRaw()
      DiagnosticsStore.shared.record("runtime", "repo_storage_recovered")
    }
  }

  private func openRaw() throws {
    var handle: OpaquePointer?
    let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
    let status = sqlite3_open_v2(url.path, &handle, flags, nil)
    guard status == SQLITE_OK, let handle else {
      let errCode = handle.map { sqlite3_extended_errcode($0) } ?? status
      if let handle { sqlite3_close_v2(handle) }
      throw Self.makeSqliteError(errCode)
    }
    db = handle
    do {
      try execScript(
        """
        PRAGMA journal_mode = WAL;
        PRAGMA synchronous = NORMAL;
        PRAGMA busy_timeout = 5000;
        PRAGMA wal_autocheckpoint = 1000;
        PRAGMA journal_size_limit = 8388608;
        CREATE TABLE IF NOT EXISTS docs (
          scope TEXT NOT NULL,
          doc_id TEXT NOT NULL,
          snapshot BLOB NOT NULL,
          updated_at INTEGER NOT NULL,
          snapshot_digest TEXT NOT NULL,
          PRIMARY KEY (scope, doc_id)
        );
        CREATE TABLE IF NOT EXISTS doc_updates (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          scope TEXT NOT NULL,
          doc_id TEXT NOT NULL,
          update_data BLOB NOT NULL,
          created_at INTEGER NOT NULL
        );
        CREATE INDEX IF NOT EXISTS idx_doc_updates_scope_doc
          ON doc_updates(scope, doc_id, id);
        CREATE TABLE IF NOT EXISTS flock_docs (
          scope TEXT NOT NULL,
          flock_doc_id TEXT NOT NULL,
          snapshot BLOB NOT NULL,
          updated_at INTEGER NOT NULL,
          snapshot_digest TEXT NOT NULL,
          PRIMARY KEY (scope, flock_doc_id)
        );
        CREATE TABLE IF NOT EXISTS flock_doc_updates (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          scope TEXT NOT NULL,
          flock_doc_id TEXT NOT NULL,
          update_data BLOB NOT NULL,
          created_at INTEGER NOT NULL
        );
        CREATE INDEX IF NOT EXISTS idx_flock_doc_updates_scope_doc
          ON flock_doc_updates(scope, flock_doc_id, id);
        CREATE TABLE IF NOT EXISTS meta_snapshot (
          scope TEXT PRIMARY KEY,
          snapshot BLOB NOT NULL,
          updated_at INTEGER NOT NULL,
          snapshot_digest TEXT NOT NULL
        );
        CREATE TABLE IF NOT EXISTS meta_updates (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          scope TEXT NOT NULL,
          update_data BLOB NOT NULL,
          created_at INTEGER NOT NULL
        );
        CREATE INDEX IF NOT EXISTS idx_meta_updates_scope
          ON meta_updates(scope, id);
        CREATE TABLE IF NOT EXISTS doc_cursor_urls (
          scope TEXT NOT NULL,
          doc_id TEXT NOT NULL,
          stream_url TEXT NOT NULL,
          PRIMARY KEY (scope, doc_id, stream_url)
        );
        CREATE TABLE IF NOT EXISTS remote_cursors (
          scope TEXT NOT NULL,
          stream_url TEXT NOT NULL,
          cursor_json TEXT NOT NULL,
          updated_at_ms INTEGER NOT NULL,
          PRIMARY KEY (scope, stream_url)
        );
        CREATE TABLE IF NOT EXISTS replica_checkpoints (
          scope TEXT NOT NULL,
          resource_key TEXT NOT NULL,
          generation TEXT NOT NULL,
          cursors_json TEXT NOT NULL,
          updated_at_ms INTEGER NOT NULL,
          PRIMARY KEY (scope, resource_key)
        );
        CREATE TABLE IF NOT EXISTS incomplete_recovery (
          scope TEXT NOT NULL,
          stream_url TEXT NOT NULL,
          record_json TEXT NOT NULL,
          updated_at_ms INTEGER NOT NULL,
          PRIMARY KEY (scope, stream_url)
        );
        CREATE TRIGGER IF NOT EXISTS flock_docs_invalidate_checkpoint
        AFTER DELETE ON flock_docs
        BEGIN
          DELETE FROM replica_checkpoints
          WHERE scope = OLD.scope AND resource_key = 'flock:' || OLD.flock_doc_id;
        END;
        CREATE TRIGGER IF NOT EXISTS flock_doc_updates_invalidate_checkpoint
        AFTER DELETE ON flock_doc_updates
        WHEN NOT EXISTS (
          SELECT 1 FROM flock_docs WHERE scope = OLD.scope AND flock_doc_id = OLD.flock_doc_id
        )
        BEGIN
          DELETE FROM replica_checkpoints
          WHERE scope = OLD.scope AND resource_key = 'flock:' || OLD.flock_doc_id;
        END;
        CREATE TRIGGER IF NOT EXISTS meta_snapshot_invalidate_checkpoint
        AFTER DELETE ON meta_snapshot
        BEGIN
          DELETE FROM replica_checkpoints
          WHERE scope = OLD.scope AND resource_key = 'meta';
        END;
        CREATE TRIGGER IF NOT EXISTS meta_updates_invalidate_checkpoint
        AFTER DELETE ON meta_updates
        WHEN NOT EXISTS (
          SELECT 1 FROM meta_snapshot WHERE scope = OLD.scope
        )
        BEGIN
          DELETE FROM replica_checkpoints
          WHERE scope = OLD.scope AND resource_key = 'meta';
        END;
        """
      )
    } catch {
      close()
      throw error
    }
  }

  // MARK: - Operations

  private func loadDoc(scope: String, docId: String) throws -> RuntimeContract.RepoStorageResult {
    try transaction(immediate: false) {
      let snapshotRow = try queryOne(
        "SELECT snapshot, snapshot_digest FROM docs WHERE scope = ? AND doc_id = ?",
        [.text(scope), .text(docId)]
      ) { stmt in
        (readBlob(stmt, 0), readText(stmt, 1))
      }
      let updates = try queryAll(
        "SELECT id, update_data FROM doc_updates WHERE scope = ? AND doc_id = ? ORDER BY id",
        [.text(scope), .text(docId)]
      ) { stmt in
        RuntimeContract.RepoStorageUpdateRow(
          id: Int(sqlite3_column_int64(stmt, 0)),
          data: readBlob(stmt, 1).base64EncodedString()
        )
      }
      return RuntimeContract.RepoStorageResult(
        snapshot: snapshotRow?.0.base64EncodedString(),
        snapshotDigest: snapshotRow?.1,
        updates: updates
      )
    }
  }

  private func saveDocSnapshot(
    scope: String,
    docId: String,
    snapshotBase64: String,
    deleteUpdatesUpTo: Int?
  ) throws -> RuntimeContract.RepoStorageResult {
    let data = try decodeBase64(snapshotBase64)
    let digest = Self.sha256Hex(data)
    let now = Self.nowMs()
    try transaction(immediate: true) {
      try run(
        """
        INSERT INTO docs (scope, doc_id, snapshot, updated_at, snapshot_digest)
        VALUES (?, ?, ?, ?, ?)
        ON CONFLICT(scope, doc_id) DO UPDATE SET
          snapshot = excluded.snapshot,
          updated_at = excluded.updated_at,
          snapshot_digest = excluded.snapshot_digest
        """,
        [.text(scope), .text(docId), .blob(data), .int64(now), .text(digest)]
      )
      if let maxId = deleteUpdatesUpTo, maxId > 0 {
        try run(
          "DELETE FROM doc_updates WHERE scope = ? AND doc_id = ? AND id <= ?",
          [.text(scope), .text(docId), .int64(Int64(maxId))]
        )
      }
    }
    return .init(snapshotDigest: digest)
  }

  private func deleteDoc(scope: String, docId: String) throws {
    try transaction(immediate: true) {
      try run("DELETE FROM docs WHERE scope = ? AND doc_id = ?", [.text(scope), .text(docId)])
      try run("DELETE FROM doc_updates WHERE scope = ? AND doc_id = ?", [.text(scope), .text(docId)])
      try run("DELETE FROM doc_cursor_urls WHERE scope = ? AND doc_id = ?", [.text(scope), .text(docId)])
    }
  }

  private func captureReplica(
    scope: String,
    flockDocId: String?,
    createCheckpoint: Bool
  ) throws -> RuntimeContract.RepoStorageResult {
    let resourceKey = Self.checkpointKey(flockDocId)
    return try transaction(immediate: createCheckpoint) {
      var checkpoint: RuntimeContract.RepoStorageCheckpoint?
      if createCheckpoint {
        let existing = try queryOne(
          "SELECT generation, cursors_json FROM replica_checkpoints WHERE scope = ? AND resource_key = ?",
          [.text(scope), .text(resourceKey)]
        ) { stmt in
          RuntimeContract.RepoStorageCheckpoint(generation: readText(stmt, 0), cursorsJson: readText(stmt, 1))
        }
        if let existing {
          checkpoint = existing
        } else {
          let generation = UUID().uuidString.lowercased()
          try run(
            """
            INSERT INTO replica_checkpoints (scope, resource_key, generation, cursors_json, updated_at_ms)
            VALUES (?, ?, ?, '[]', ?)
            """,
            [.text(scope), .text(resourceKey), .text(generation), .int64(Self.nowMs())]
          )
          checkpoint = .init(generation: generation, cursorsJson: "[]")
        }
      }

      let snapshotRow: (Data, String)?
      let updates: [RuntimeContract.RepoStorageUpdateRow]
      if let flockDocId {
        snapshotRow = try queryOne(
          "SELECT snapshot, snapshot_digest FROM flock_docs WHERE scope = ? AND flock_doc_id = ?",
          [.text(scope), .text(flockDocId)]
        ) { stmt in (readBlob(stmt, 0), readText(stmt, 1)) }
        updates = try queryAll(
          "SELECT id, update_data FROM flock_doc_updates WHERE scope = ? AND flock_doc_id = ? ORDER BY id",
          [.text(scope), .text(flockDocId)]
        ) { stmt in
          RuntimeContract.RepoStorageUpdateRow(
            id: Int(sqlite3_column_int64(stmt, 0)),
            data: readBlob(stmt, 1).base64EncodedString()
          )
        }
      } else {
        snapshotRow = try queryOne(
          "SELECT snapshot, snapshot_digest FROM meta_snapshot WHERE scope = ?",
          [.text(scope)]
        ) { stmt in (readBlob(stmt, 0), readText(stmt, 1)) }
        updates = try queryAll(
          "SELECT id, update_data FROM meta_updates WHERE scope = ? ORDER BY id",
          [.text(scope)]
        ) { stmt in
          RuntimeContract.RepoStorageUpdateRow(
            id: Int(sqlite3_column_int64(stmt, 0)),
            data: readBlob(stmt, 1).base64EncodedString()
          )
        }
      }

      return RuntimeContract.RepoStorageResult(
        snapshot: snapshotRow?.0.base64EncodedString(),
        snapshotDigest: snapshotRow?.1,
        updates: updates,
        checkpoint: checkpoint
      )
    }
  }

  private func compactFlock(
    scope: String,
    flockDocId: String?,
    hadSnapshot: Bool,
    expectedDigest: String?,
    maxUpdateId: Int,
    snapshotBase64: String
  ) throws -> RuntimeContract.RepoStorageResult {
    let data = try decodeBase64(snapshotBase64)
    let digest = Self.sha256Hex(data)
    let now = Self.nowMs()
    let applied: Bool = try transaction(immediate: true) {
      if let flockDocId {
        let currentDigest = try queryOne(
          "SELECT snapshot_digest FROM flock_docs WHERE scope = ? AND flock_doc_id = ?",
          [.text(scope), .text(flockDocId)]
        ) { stmt in readText(stmt, 0) }
        if hadSnapshot {
          guard let currentDigest, currentDigest == expectedDigest else { return false }
        } else if currentDigest != nil {
          return false
        }
        try run(
          """
          INSERT INTO flock_docs (scope, flock_doc_id, snapshot, updated_at, snapshot_digest)
          VALUES (?, ?, ?, ?, ?)
          ON CONFLICT(scope, flock_doc_id) DO UPDATE SET
            snapshot = excluded.snapshot,
            updated_at = excluded.updated_at,
            snapshot_digest = excluded.snapshot_digest
          """,
          [.text(scope), .text(flockDocId), .blob(data), .int64(now), .text(digest)]
        )
        if maxUpdateId > 0 {
          try run(
            "DELETE FROM flock_doc_updates WHERE scope = ? AND flock_doc_id = ? AND id <= ?",
            [.text(scope), .text(flockDocId), .int64(Int64(maxUpdateId))]
          )
        }
        return true
      }

      let currentDigest = try queryOne(
        "SELECT snapshot_digest FROM meta_snapshot WHERE scope = ?",
        [.text(scope)]
      ) { stmt in readText(stmt, 0) }
      if hadSnapshot {
        guard let currentDigest, currentDigest == expectedDigest else { return false }
      } else if currentDigest != nil {
        return false
      }
      try run(
        """
        INSERT INTO meta_snapshot (scope, snapshot, updated_at, snapshot_digest)
        VALUES (?, ?, ?, ?)
        ON CONFLICT(scope) DO UPDATE SET
          snapshot = excluded.snapshot,
          updated_at = excluded.updated_at,
          snapshot_digest = excluded.snapshot_digest
        """,
        [.text(scope), .blob(data), .int64(now), .text(digest)]
      )
      if maxUpdateId > 0 {
        try run(
          "DELETE FROM meta_updates WHERE scope = ? AND id <= ?",
          [.text(scope), .int64(Int64(maxUpdateId))]
        )
      }
      return true
    }
    return .init(snapshotDigest: applied ? digest : nil, applied: applied)
  }

  private func deleteFlockDoc(scope: String, flockDocId: String) throws {
    let resourceKey = Self.checkpointKey(flockDocId)
    try transaction(immediate: true) {
      try run("DELETE FROM flock_docs WHERE scope = ? AND flock_doc_id = ?", [.text(scope), .text(flockDocId)])
      try run("DELETE FROM flock_doc_updates WHERE scope = ? AND flock_doc_id = ?", [.text(scope), .text(flockDocId)])
      try run("DELETE FROM replica_checkpoints WHERE scope = ? AND resource_key = ?", [.text(scope), .text(resourceKey)])
    }
  }

  private func writeCheckpoint(
    scope: String,
    flockDocId: String?,
    generation: String,
    streamUrl: String,
    cursorJson: String?
  ) throws {
    let resourceKey = Self.checkpointKey(flockDocId)
    let incomingCursor: [String: Any]?
    if let cursorJson {
      guard let data = cursorJson.data(using: .utf8),
            let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
      else {
        throw RepoSqliteError(code: "invalid_cursor", sqliteCode: 0, retryable: false)
      }
      incomingCursor = parsed
    } else {
      incomingCursor = nil
    }

    try transaction(immediate: true) {
      let existingRow = try queryOne(
        "SELECT generation, cursors_json FROM replica_checkpoints WHERE scope = ? AND resource_key = ?",
        [.text(scope), .text(resourceKey)]
      ) { stmt in (readText(stmt, 0), readText(stmt, 1)) }
      guard let row = existingRow, row.0 == generation else {
        throw RepoSqliteError(code: "stale_checkpoint", sqliteCode: 0, retryable: false)
      }

      var merged: [[String: Any]] = []
      if let existingData = row.1.data(using: .utf8),
         let existing = try? JSONSerialization.jsonObject(with: existingData) as? [[String: Any]]
      {
        for item in existing {
          if let url = item["streamUrl"] as? String, url != streamUrl {
            merged.append(item)
          }
        }
      }
      if let incomingCursor {
        merged.append(incomingCursor)
      }
      guard let encoded = try? JSONSerialization.data(withJSONObject: merged),
            let text = String(data: encoded, encoding: .utf8)
      else {
        throw RepoSqliteError(code: "invalid_cursor", sqliteCode: 0, retryable: false)
      }
      try run(
        "UPDATE replica_checkpoints SET cursors_json = ?, updated_at_ms = ? WHERE scope = ? AND resource_key = ?",
        [.text(text), .int64(Self.nowMs()), .text(scope), .text(resourceKey)]
      )
    }
  }

  private func saveMany(
    scope: String,
    payloads: [RuntimeContract.RepoStorageWriteItem]
  ) throws -> RuntimeContract.RepoStorageResult {
    let now = Self.nowMs()
    var digests: [String: String] = [:]
    try transaction(immediate: true) {
      for payload in payloads {
        switch payload {
        case .docSnapshot(let item):
          let data = try decodeBase64(item.data)
          let digest = Self.sha256Hex(data)
          try run(
            """
            INSERT INTO docs (scope, doc_id, snapshot, updated_at, snapshot_digest)
            VALUES (?, ?, ?, ?, ?)
            ON CONFLICT(scope, doc_id) DO UPDATE SET
              snapshot = excluded.snapshot,
              updated_at = excluded.updated_at,
              snapshot_digest = excluded.snapshot_digest
            """,
            [.text(scope), .text(item.docId), .blob(data), .int64(now), .text(digest)]
          )
          digests["doc:\(item.docId)"] = digest

        case .docUpdate(let item):
          let data = try decodeBase64(item.data)
          try run(
            "INSERT INTO doc_updates (scope, doc_id, update_data, created_at) VALUES (?, ?, ?, ?)",
            [.text(scope), .text(item.docId), .blob(data), .int64(now)]
          )

        case .flockDocSnapshot(let item):
          let data = try decodeBase64(item.data)
          let exists = try queryOne(
            "SELECT 1 FROM flock_docs WHERE scope = ? AND flock_doc_id = ?",
            [.text(scope), .text(item.flockDocId)]
          ) { _ in true } ?? false
          if exists {
            try run(
              "INSERT INTO flock_doc_updates (scope, flock_doc_id, update_data, created_at) VALUES (?, ?, ?, ?)",
              [.text(scope), .text(item.flockDocId), .blob(data), .int64(now)]
            )
            digests["flockMaxUpdateId:\(item.flockDocId)"] = String(lastInsertRowId())
          } else {
            let digest = Self.sha256Hex(data)
            try run(
              """
              INSERT INTO flock_docs (scope, flock_doc_id, snapshot, updated_at, snapshot_digest)
              VALUES (?, ?, ?, ?, ?)
              ON CONFLICT(scope, flock_doc_id) DO UPDATE SET
                snapshot = excluded.snapshot,
                updated_at = excluded.updated_at,
                snapshot_digest = excluded.snapshot_digest
              """,
              [.text(scope), .text(item.flockDocId), .blob(data), .int64(now), .text(digest)]
            )
            digests["flock:\(item.flockDocId)"] = digest
          }

        case .flockDocUpdate(let item):
          let data = try decodeBase64(item.data)
          try run(
            "INSERT INTO flock_doc_updates (scope, flock_doc_id, update_data, created_at) VALUES (?, ?, ?, ?)",
            [.text(scope), .text(item.flockDocId), .blob(data), .int64(now)]
          )
          digests["flockMaxUpdateId:\(item.flockDocId)"] = String(lastInsertRowId())

        case .metaSnapshot(let item):
          let data = try decodeBase64(item.data)
          let digest = Self.sha256Hex(data)
          let currentDigest = try queryOne(
            "SELECT snapshot_digest FROM meta_snapshot WHERE scope = ?",
            [.text(scope)]
          ) { stmt in readText(stmt, 0) }
          if currentDigest == nil || (item.expectedDigest != nil && item.expectedDigest == currentDigest) {
            try run(
              """
              INSERT INTO meta_snapshot (scope, snapshot, updated_at, snapshot_digest)
              VALUES (?, ?, ?, ?)
              ON CONFLICT(scope) DO UPDATE SET
                snapshot = excluded.snapshot,
                updated_at = excluded.updated_at,
                snapshot_digest = excluded.snapshot_digest
              """,
              [.text(scope), .blob(data), .int64(now), .text(digest)]
            )
            digests["meta"] = digest
          } else {
            try run(
              "INSERT INTO meta_updates (scope, update_data, created_at) VALUES (?, ?, ?)",
              [.text(scope), .blob(data), .int64(now)]
            )
            digests["metaMaxUpdateId"] = String(lastInsertRowId())
          }

        case .metaUpdate(let item):
          let data = try decodeBase64(item.data)
          try run(
            "INSERT INTO meta_updates (scope, update_data, created_at) VALUES (?, ?, ?)",
            [.text(scope), .blob(data), .int64(now)]
          )
          digests["metaMaxUpdateId"] = String(lastInsertRowId())
        }
      }
    }
    return .init(digests: digests.isEmpty ? nil : digests)
  }

  private func docCursorIndexLoad(scope: String, docId: String) throws -> [String] {
    try queryAll(
      "SELECT stream_url FROM doc_cursor_urls WHERE scope = ? AND doc_id = ? ORDER BY stream_url",
      [.text(scope), .text(docId)]
    ) { stmt in readText(stmt, 0) }
  }

  private func docCursorIndexAdd(scope: String, docId: String, streamUrl: String) throws {
    try transaction(immediate: true) {
      try run(
        "INSERT OR IGNORE INTO doc_cursor_urls (scope, doc_id, stream_url) VALUES (?, ?, ?)",
        [.text(scope), .text(docId), .text(streamUrl)]
      )
    }
  }

  private func docCursorIndexDelete(scope: String, docId: String) throws {
    try transaction(immediate: true) {
      try run("DELETE FROM doc_cursor_urls WHERE scope = ? AND doc_id = ?", [.text(scope), .text(docId)])
    }
  }

  private func loadCursor(scope: String, streamUrl: String) throws -> String? {
    try queryOne(
      "SELECT cursor_json FROM remote_cursors WHERE scope = ? AND stream_url = ?",
      [.text(scope), .text(streamUrl)]
    ) { stmt in readText(stmt, 0) }
  }

  private func saveCursor(scope: String, streamUrl: String, cursorJson: String) throws {
    try transaction(immediate: true) {
      try run(
        """
        INSERT INTO remote_cursors (scope, stream_url, cursor_json, updated_at_ms)
        VALUES (?, ?, ?, ?)
        ON CONFLICT(scope, stream_url) DO UPDATE SET
          cursor_json = excluded.cursor_json,
          updated_at_ms = excluded.updated_at_ms
        """,
        [.text(scope), .text(streamUrl), .text(cursorJson), .int64(Self.nowMs())]
      )
    }
  }

  private func deleteCursor(scope: String, streamUrl: String) throws {
    try transaction(immediate: true) {
      try run("DELETE FROM remote_cursors WHERE scope = ? AND stream_url = ?", [.text(scope), .text(streamUrl)])
    }
  }

  private func loadRecovery(scope: String, streamUrl: String) throws -> String? {
    try queryOne(
      "SELECT record_json FROM incomplete_recovery WHERE scope = ? AND stream_url = ?",
      [.text(scope), .text(streamUrl)]
    ) { stmt in readText(stmt, 0) }
  }

  private func saveRecovery(scope: String, streamUrl: String, recordJson: String) throws {
    try transaction(immediate: true) {
      try run(
        """
        INSERT INTO incomplete_recovery (scope, stream_url, record_json, updated_at_ms)
        VALUES (?, ?, ?, ?)
        ON CONFLICT(scope, stream_url) DO UPDATE SET
          record_json = excluded.record_json,
          updated_at_ms = excluded.updated_at_ms
        """,
        [.text(scope), .text(streamUrl), .text(recordJson), .int64(Self.nowMs())]
      )
    }
  }

  private func deleteRecovery(scope: String, streamUrl: String) throws {
    try transaction(immediate: true) {
      try run("DELETE FROM incomplete_recovery WHERE scope = ? AND stream_url = ?", [.text(scope), .text(streamUrl)])
    }
  }

  // MARK: - SQLite Helpers

  private enum BindValue {
    case text(String)
    case blob(Data)
    case int64(Int64)
  }

  private func transaction<T>(immediate: Bool, _ body: () throws -> T) throws -> T {
    try run(immediate ? "BEGIN IMMEDIATE" : "BEGIN DEFERRED")
    do {
      let result = try body()
      try run("COMMIT")
      return result
    } catch {
      try? run("ROLLBACK")
      throw error
    }
  }

  private func execScript(_ sql: String) throws {
    guard let db else { throw RepoSqliteError(code: "sqlite_closed", sqliteCode: SQLITE_MISUSE, retryable: false) }
    var errmsg: UnsafeMutablePointer<CChar>?
    let status = sqlite3_exec(db, sql, nil, nil, &errmsg)
    if let errmsg { sqlite3_free(errmsg) }
    guard status == SQLITE_OK else { throw Self.makeSqliteError(sqlite3_extended_errcode(db)) }
  }

  private func prepare(_ sql: String, _ values: [BindValue]) throws -> OpaquePointer {
    guard let db else { throw RepoSqliteError(code: "sqlite_closed", sqliteCode: SQLITE_MISUSE, retryable: false) }
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
      throw Self.makeSqliteError(sqlite3_extended_errcode(db))
    }
    for (index, value) in values.enumerated() {
      let column = Int32(index + 1)
      let status: Int32
      switch value {
      case .text(let string):
        status = sqlite3_bind_text(stmt, column, string, -1, Self.transient)
      case .blob(let data):
        if data.isEmpty {
          var byte = Self.emptyBlobByte
          status = withUnsafeBytes(of: &byte) { raw in
            sqlite3_bind_blob(stmt, column, raw.baseAddress, 0, Self.transient)
          }
        } else {
          status = data.withUnsafeBytes { raw in
            sqlite3_bind_blob(stmt, column, raw.baseAddress, Int32(data.count), Self.transient)
          }
        }
      case .int64(let number):
        status = sqlite3_bind_int64(stmt, column, number)
      }
      guard status == SQLITE_OK else {
        sqlite3_finalize(stmt)
        throw Self.makeSqliteError(sqlite3_extended_errcode(db))
      }
    }
    return stmt
  }

  private func lastInsertRowId() -> Int64 {
    guard let db else { return 0 }
    return sqlite3_last_insert_rowid(db)
  }

  private func run(_ sql: String, _ values: [BindValue] = []) throws {
    let stmt = try prepare(sql, values)
    defer { sqlite3_finalize(stmt) }
    guard sqlite3_step(stmt) == SQLITE_DONE else {
      throw Self.makeSqliteError(sqlite3_extended_errcode(db))
    }
  }

  private func queryOne<T>(_ sql: String, _ values: [BindValue], _ decode: (OpaquePointer) -> T) throws -> T? {
    let stmt = try prepare(sql, values)
    defer { sqlite3_finalize(stmt) }
    let status = sqlite3_step(stmt)
    if status == SQLITE_DONE { return nil }
    guard status == SQLITE_ROW else {
      throw Self.makeSqliteError(sqlite3_extended_errcode(db))
    }
    return decode(stmt)
  }

  private func queryAll<T>(_ sql: String, _ values: [BindValue], _ decode: (OpaquePointer) -> T) throws -> [T] {
    let stmt = try prepare(sql, values)
    defer { sqlite3_finalize(stmt) }
    var rows: [T] = []
    while true {
      let status = sqlite3_step(stmt)
      if status == SQLITE_DONE { return rows }
      guard status == SQLITE_ROW else {
        throw Self.makeSqliteError(sqlite3_extended_errcode(db))
      }
      rows.append(decode(stmt))
    }
  }

  private func readText(_ stmt: OpaquePointer, _ col: Int32) -> String {
    guard let ptr = sqlite3_column_text(stmt, col) else { return "" }
    return String(cString: ptr)
  }

  private func readBlob(_ stmt: OpaquePointer, _ col: Int32) -> Data {
    let length = Int(sqlite3_column_bytes(stmt, col))
    guard length > 0, let ptr = sqlite3_column_blob(stmt, col) else { return Data() }
    return Data(bytes: ptr, count: length)
  }

  private func decodeBase64(_ value: String) throws -> Data {
    guard let data = Data(base64Encoded: value) else {
      throw RepoSqliteError(code: "invalid_base64", sqliteCode: 0, retryable: false)
    }
    return data
  }

  private static func scope(_ accountId: String, _ workspaceId: String) -> String {
    "\(accountId)\u{1F}\(workspaceId)"
  }

  private static func checkpointKey(_ flockDocId: String?) -> String {
    guard let flockDocId else { return "meta" }
    return "flock:\(flockDocId)"
  }

  private static func nowMs() -> Int64 {
    Int64(Date().timeIntervalSince1970 * 1000)
  }

  private static func sha256Hex(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
  }

  private static func makeSqliteError(_ extended: Int32) -> RepoSqliteError {
    let primary = extended & 0xFF
    switch primary {
    case SQLITE_BUSY, SQLITE_LOCKED:
      return RepoSqliteError(code: "sqlite_busy", sqliteCode: extended, retryable: true)
    case SQLITE_FULL:
      return RepoSqliteError(code: "sqlite_full", sqliteCode: extended, retryable: false)
    case SQLITE_IOERR:
      return RepoSqliteError(code: "sqlite_ioerr", sqliteCode: extended, retryable: false)
    case SQLITE_CORRUPT:
      return RepoSqliteError(code: "sqlite_corrupt", sqliteCode: extended, retryable: false)
    case SQLITE_NOTADB:
      return RepoSqliteError(code: "sqlite_notadb", sqliteCode: extended, retryable: false)
    case SQLITE_READONLY:
      return RepoSqliteError(code: "sqlite_readonly", sqliteCode: extended, retryable: false)
    case SQLITE_CANTOPEN:
      return RepoSqliteError(code: "sqlite_cantopen", sqliteCode: extended, retryable: false)
    default:
      return RepoSqliteError(code: "sqlite_error", sqliteCode: extended, retryable: false)
    }
  }
}
