import Foundation
import SQLite3

/// Access only on queue. Display projections, never credentials or CRDT state.
final class LocalStore: @unchecked Sendable {
  static let queue = DispatchQueue(label: "ai.lody.mobile.local-store", qos: .userInitiated)
  static let shared = LocalStore()
  private var db: OpaquePointer?
  private let url: URL
  private let generationLock = NSLock()
  private var currentGeneration = 0
  private(set) var proseIndexMutationCount = 0

  var generation: Int { generationLock.withLock { currentGeneration } }

  init(url: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Lody\(BackendEnvironment.storageSuffix)/catalog.sqlite")) {
    self.url = url
  }
  deinit { sqlite3_close(db) }

  private func open() throws {
    if db != nil { return }
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    do {
      guard sqlite3_open(url.path, &db) == SQLITE_OK else { throw failure() }
      // WAL + NORMAL avoids full rollback-journal fsyncs stalling serial store writes (e.g. outbox behind catalog).
      _ = sqlite3_exec(db, "PRAGMA journal_mode = WAL; PRAGMA synchronous = NORMAL; PRAGMA busy_timeout = 5000;", nil, nil, nil)
      try execute("CREATE TABLE IF NOT EXISTS cache (key TEXT PRIMARY KEY, value TEXT NOT NULL)")
      try execute("CREATE TABLE IF NOT EXISTS session_prose (user_id TEXT NOT NULL, workspace_id TEXT NOT NULL, session_id TEXT NOT NULL, entry_id TEXT NOT NULL, item_id TEXT NOT NULL, text TEXT NOT NULL, PRIMARY KEY (user_id, workspace_id, session_id, entry_id, item_id))")
      try execute("CREATE TABLE IF NOT EXISTS today_docs (user_id TEXT NOT NULL, workspace_id TEXT NOT NULL, owner_user_id TEXT NOT NULL, date TEXT NOT NULL, snapshot BLOB NOT NULL, updated_at REAL NOT NULL, PRIMARY KEY (user_id, workspace_id, owner_user_id, date))")
    } catch {
      sqlite3_close(db); db = nil
      throw error
    }
  }
  private func failure() -> NSError {
    NSError(domain: "Lody.LocalStore", code: Int(sqlite3_errcode(db)))
  }
  private func execute(_ sql: String, _ values: [String] = []) throws {
    let statement = try prepare(sql, values)
    defer { sqlite3_finalize(statement) }
    guard sqlite3_step(statement) == SQLITE_DONE else { throw failure() }
  }
  private func prepare(_ sql: String, _ values: [String]) throws -> OpaquePointer {
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw failure() }
    for (index, value) in values.enumerated() {
      sqlite3_bind_text(statement, Int32(index + 1), value, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
    }
    return statement
  }
  func read(_ key: String) throws -> String? {
    try open()
    let statement = try prepare("SELECT value FROM cache WHERE key = ?", [key])
    defer { sqlite3_finalize(statement) }
    let result = sqlite3_step(statement)
    if result == SQLITE_DONE { return nil }
    guard result == SQLITE_ROW, let value = sqlite3_column_text(statement, 0) else { throw failure() }
    return String(cString: value)
  }
  func write(_ key: String, _ value: String) throws {
    // ponytail: one complete projection per workspace, bounded by the runtime's 12 MiB output limit.
    // Move to indexed rows and paged reads if measured catalog restore exceeds the startup budget.
    guard key.utf8.count <= 1024, value.utf8.count <= 12 * 1024 * 1024 else {
      throw NSError(domain: "Lody.LocalStoreLimit", code: 1)
    }
    try open()
    try transaction {
      try execute("INSERT INTO cache VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value", [key, value])
      try indexSession(key, value)
    }
  }

  func write(_ key: String, _ value: String, generation expected: Int?) throws {
    guard expected.map({ $0 == generation }) ?? true else { return }
    try write(key, value)
  }

  private func transaction(_ body: () throws -> Void) throws {
    try execute("BEGIN IMMEDIATE")
    do { try body(); try execute("COMMIT") }
    catch { try? execute("ROLLBACK"); throw error }
  }

  private func indexSession(_ key: String, _ value: String) throws {
    guard key.hasPrefix("session:"),
      let scope = try? JSONSerialization.jsonObject(with: Data(key.dropFirst(8).utf8)) as? [String],
      scope.count == 3, scope.allSatisfy({ !$0.isEmpty }) else { return }
    let extracted = SessionProse.extract(value)
    let existing = try readProseItems(scope: scope)
    guard existing != extracted else { return }
    let rowsToInsert: ArraySlice<SessionProse.Item>
    if !existing.isEmpty && extracted.starts(with: existing) {
      rowsToInsert = extracted[existing.count...]
    } else {
      if !existing.isEmpty {
        try execute("DELETE FROM session_prose WHERE user_id = ? AND workspace_id = ? AND session_id = ?", scope)
      }
      rowsToInsert = extracted[...]
    }
    proseIndexMutationCount += 1
    guard !rowsToInsert.isEmpty else { return }
    try insertProseItems(rowsToInsert, scope: scope)
  }

  private func readProseItems(scope: [String]) throws -> [SessionProse.Item] {
    let statement = try prepare(
      "SELECT entry_id, item_id, text FROM session_prose WHERE user_id = ? AND workspace_id = ? AND session_id = ? ORDER BY rowid",
      scope
    )
    defer { sqlite3_finalize(statement) }
    var items: [SessionProse.Item] = []
    while true {
      let status = sqlite3_step(statement)
      if status == SQLITE_DONE { break }
      guard status == SQLITE_ROW else { throw failure() }
      let entryID = sqlite3_column_text(statement, 0).map { String(cString: $0) } ?? ""
      let itemID = sqlite3_column_text(statement, 1).map { String(cString: $0) } ?? ""
      let text = sqlite3_column_text(statement, 2).map { String(cString: $0) } ?? ""
      items.append(SessionProse.Item(entryID: entryID, itemID: itemID, text: text))
    }
    return items
  }

  private func insertProseItems(_ items: ArraySlice<SessionProse.Item>, scope: [String]) throws {
    let statement = try prepare("INSERT OR REPLACE INTO session_prose VALUES (?, ?, ?, ?, ?, ?)", scope)
    defer { sqlite3_finalize(statement) }
    let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    for item in items {
      sqlite3_reset(statement)
      sqlite3_bind_text(statement, 4, item.entryID, -1, transient)
      sqlite3_bind_text(statement, 5, item.itemID, -1, transient)
      sqlite3_bind_text(statement, 6, item.text, -1, transient)
      guard sqlite3_step(statement) == SQLITE_DONE else { throw failure() }
    }
  }

  private func backfillProse() throws {
    guard try read("session-prose-version") != "1" else { return }
    try transaction {
      let statement = try prepare("SELECT key, value FROM cache WHERE key LIKE 'session:%'", [])
      defer { sqlite3_finalize(statement) }
      while true {
        let status = sqlite3_step(statement)
        if status == SQLITE_DONE { break }
        guard status == SQLITE_ROW else { throw failure() }
        try indexSession(String(cString: sqlite3_column_text(statement, 0)), String(cString: sqlite3_column_text(statement, 1)))
      }
      try execute("INSERT OR REPLACE INTO cache VALUES ('session-prose-version', '1')")
    }
  }

  func searchInbox(userID: String, workspaceID: String, query: String) throws -> [String: Any] {
    let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !term.isEmpty else { return ["projectIds": [String](), "sessions": [[String: Any]]()] }
    try open()
    try backfillProse()
    let saved = try read("catalog:\(userID):\(workspaceID)") ?? "{}"
    let object = (try? JSONSerialization.jsonObject(with: Data(saved.utf8))) as? [String: Any]
    let catalog = object?["catalog"] as? [String: Any] ?? [:]
    let projects = catalog["projects"] as? [[String: Any]] ?? []
    let sessions = catalog["sessions"] as? [[String: Any]] ?? []
    func matches(_ value: Any?) -> Bool { (value as? String)?.localizedStandardContains(term) == true }
    let projectIDs = projects.compactMap { project -> String? in
      guard let id = project["id"] as? String, !id.hasSuffix(":unassigned"),
        matches(project["name"]) || matches(project["rootPath"]) else { return nil }
      return id
    }
    var hits: [String: Any] = [:]
    for session in sessions {
      guard let id = session["id"] as? String else { continue }
      let projectID = session["projectId"] as? String ?? ""
      let project = projects.first { $0["id"] as? String == projectID }
      let name = projectID.hasSuffix(":unassigned") ? String(localized: "inbox.section.chat", bundle: .lody) : project?["name"] as? String
      if [session["title"], name, session["branchName"], project?["rootPath"]].contains(where: matches) {
        hits[id] = NSNull()
      }
    }
    // ponytail: scan cached prose on the store queue; use FTS if measured search latency outgrows this scope.
    let statement = try prepare("SELECT session_id, text FROM session_prose WHERE user_id = ? AND workspace_id = ? ORDER BY rowid", [userID, workspaceID])
    defer { sqlite3_finalize(statement) }
    while true {
      let status = sqlite3_step(statement)
      if status == SQLITE_DONE { break }
      guard status == SQLITE_ROW else { throw failure() }
      let id = String(cString: sqlite3_column_text(statement, 0))
      if hits[id] != nil { continue }
      let body = String(cString: sqlite3_column_text(statement, 1))
      if let snippet = TextSearch.snippet(body, query: term) { hits[id] = snippet }
    }
    return ["projectIds": projectIDs, "sessions": hits.map { ["id": $0.key, "snippet": $0.value] }]
  }
  func writeSession(_ session: String, userId: String, workspace: String, id: String, generation expected: Int? = nil) throws {
    let data = try JSONSerialization.data(withJSONObject: [userId, workspace, id], options: [.withoutEscapingSlashes])
    guard let suffix = String(data: data, encoding: .utf8) else { return }
    try write("session:" + suffix, session, generation: expected)
  }
  func startup() throws -> [String: String] {
    let started = ProcessInfo.processInfo.systemUptime
    defer {
      #if DEBUG
      NSLog("LodyLocal startup_ms=%.2f", (ProcessInfo.processInfo.systemUptime - started) * 1000)
      #endif
    }
    guard let account = try read("account"),
      let data = account.data(using: .utf8),
      let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
      let user = object["user"] as? [String: Any], let id = user["id"] as? String,
      let workspaces = object["workspaces"] as? [[String: Any]] else { return [:] }
    let selection = try read("workspace:\(id)")
    let selected = selection.flatMap { $0.data(using: .utf8) }.flatMap { try? JSONSerialization.jsonObject(with: $0, options: .fragmentsAllowed) as? String }
    let workspace = (workspaces.first { $0["id"] as? String == selected } ?? workspaces.first)?["id"] as? String ?? ""
    return ["account": account, "workspace": workspace, "catalog": try read("catalog:\(id):\(workspace)") ?? "null"]
  }
  func readTodaySnapshot(accountUserId: String, workspaceId: String, ownerUserId: String, date: String) throws -> Data? {
    guard WorkspaceModePins.shared.mode(workspaceId) == .plaintext,
          !accountUserId.isEmpty, !workspaceId.isEmpty, !ownerUserId.isEmpty, !date.isEmpty else { return nil }
    try open()
    let statement = try prepare(
      "SELECT snapshot FROM today_docs WHERE user_id = ? AND workspace_id = ? AND owner_user_id = ? AND date = ?",
      [accountUserId, workspaceId, ownerUserId, date]
    )
    defer { sqlite3_finalize(statement) }
    let result = sqlite3_step(statement)
    if result == SQLITE_DONE { return nil }
    guard result == SQLITE_ROW else { throw failure() }
    guard let bytes = sqlite3_column_blob(statement, 0) else { return nil }
    let count = Int(sqlite3_column_bytes(statement, 0))
    return count > 0 ? Data(bytes: bytes, count: count) : nil
  }

  func writeTodaySnapshot(
    _ snapshot: Data,
    accountUserId: String,
    workspaceId: String,
    ownerUserId: String,
    date: String,
    generation expected: Int?
  ) throws {
    guard expected.map({ $0 == generation }) ?? true else { return }
    guard WorkspaceModePins.shared.mode(workspaceId) == .plaintext,
          !accountUserId.isEmpty, !workspaceId.isEmpty, !ownerUserId.isEmpty, !date.isEmpty,
          snapshot.count <= 8 * 1024 * 1024 else { return }
    try open()
    let sql = """
      INSERT INTO today_docs (user_id, workspace_id, owner_user_id, date, snapshot, updated_at)
      VALUES (?, ?, ?, ?, ?, ?)
      ON CONFLICT(user_id, workspace_id, owner_user_id, date)
      DO UPDATE SET snapshot = excluded.snapshot, updated_at = excluded.updated_at
      """
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw failure() }
    defer { sqlite3_finalize(statement) }
    let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    for (index, value) in [accountUserId, workspaceId, ownerUserId, date].enumerated() {
      sqlite3_bind_text(statement, Int32(index + 1), value, -1, transient)
    }
    _ = snapshot.withUnsafeBytes { buffer in
      sqlite3_bind_blob(statement, 5, buffer.baseAddress, Int32(snapshot.count), transient)
    }
    sqlite3_bind_double(statement, 6, Date().timeIntervalSince1970)
    guard sqlite3_step(statement) == SQLITE_DONE else { throw failure() }
  }

  func listCachedTodayDates(accountUserId: String, workspaceId: String, ownerUserId: String) throws -> [String] {
    guard WorkspaceModePins.shared.mode(workspaceId) == .plaintext,
          !accountUserId.isEmpty, !workspaceId.isEmpty, !ownerUserId.isEmpty else { return [] }
    try open()
    let statement = try prepare(
      "SELECT date FROM today_docs WHERE user_id = ? AND workspace_id = ? AND owner_user_id = ? ORDER BY date DESC",
      [accountUserId, workspaceId, ownerUserId]
    )
    defer { sqlite3_finalize(statement) }
    var dates: [String] = []
    while true {
      let status = sqlite3_step(statement)
      if status == SQLITE_DONE { break }
      guard status == SQLITE_ROW, let text = sqlite3_column_text(statement, 0) else { throw failure() }
      dates.append(String(cString: text))
    }
    return dates
  }

  func clear() throws {
    generationLock.withLock { currentGeneration += 1 }
    try open()
    try transaction {
      try execute("DELETE FROM cache")
      try execute("DELETE FROM session_prose")
      try execute("DELETE FROM today_docs")
    }
    MarkdownPlainText.clearCache()
  }
}
