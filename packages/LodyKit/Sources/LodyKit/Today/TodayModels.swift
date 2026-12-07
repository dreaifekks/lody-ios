import Foundation
import LodyCore
import LodyDesignSystem
import UIKit

enum TodayTodo: String, Codable, Equatable, Hashable, Sendable {
  case todo
  case done
}

enum TodaySyncStatus: String, Codable, Equatable, Hashable, Sendable {
  case idle
  case syncing
  case live
  case offline
}

struct TodayMentionRef: Codable, Equatable, Hashable, Sendable {
  let start: Int
  let kind: String
  let id: String
}

struct TodayNodeRow: Codable, Equatable, Hashable, Sendable {
  let id: String
  let parentId: String?
  let depth: Int
  let text: String
  let mentions: [TodayMentionRef]
  let collapsed: Bool
  let hasChildren: Bool
  let descendantCount: Int
  let todo: TodayTodo?

  var isEmptyLeaf: Bool {
    text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !hasChildren && todo == nil
  }

  init(
    id: String,
    parentId: String?,
    depth: Int,
    text: String,
    mentions: [TodayMentionRef],
    collapsed: Bool,
    hasChildren: Bool,
    descendantCount: Int,
    todo: TodayTodo?
  ) {
    self.id = id
    self.parentId = parentId
    self.depth = depth
    self.text = text
    self.mentions = mentions
    self.collapsed = collapsed
    self.hasChildren = hasChildren
    self.descendantCount = descendantCount
    self.todo = todo
  }

  init(_ wire: RuntimeContract.TodayRow) {
    self.id = wire.id
    self.parentId = wire.parentId
    self.depth = wire.depth
    self.text = wire.text
    self.mentions = wire.mentions.map { TodayMentionRef(start: $0.start, kind: $0.kind, id: $0.id) }
    self.collapsed = wire.collapsed
    self.hasChildren = wire.hasChildren
    self.descendantCount = wire.descendantCount
    self.todo = wire.todo.flatMap { TodayTodo(rawValue: $0.rawValue) }
  }
}

enum TodayFocusTarget: Equatable, Sendable {
  case caret(nodeId: String, offset: Int?, toEnd: Bool)
  case blockSelect([String])

  init?(_ wire: RuntimeContract.TodayFocusIntent?) {
    guard let wire else { return nil }
    switch wire {
    case .caret(let value):
      self = .caret(nodeId: value.nodeId, offset: value.offset, toEnd: value.toEnd)
    case .blockSelect(let value):
      self = .blockSelect(value.nodeIds)
    }
  }
}

struct TodayBreadcrumbItem: Equatable, Hashable, Sendable {
  let id: String
  let text: String
  let mentions: [TodayMentionRef]

  init(id: String, text: String, mentions: [TodayMentionRef] = []) {
    self.id = id
    self.text = text
    self.mentions = mentions
  }

  init(_ wire: RuntimeContract.TodayBreadcrumb) {
    self.id = wire.id
    self.text = wire.text
    self.mentions = wire.mentions.map { TodayMentionRef(start: $0.start, kind: $0.kind, id: $0.id) }
  }
}

struct TodayPageModel: Equatable, Sendable {
  let workspaceId: String
  let userId: String
  let date: String
  var visible: [TodayNodeRow]
  var isEmpty: Bool
  var canUndo: Bool
  var canRedo: Bool
  var syncState: TodaySyncStatus
  var revision: Int
  var focusIntent: TodayFocusTarget?
  var snapshotBase64: String?

  init(
    workspaceId: String,
    userId: String,
    date: String,
    visible: [TodayNodeRow],
    isEmpty: Bool,
    canUndo: Bool,
    canRedo: Bool,
    syncState: TodaySyncStatus,
    revision: Int,
    focusIntent: TodayFocusTarget? = nil,
    snapshotBase64: String? = nil
  ) {
    self.workspaceId = workspaceId
    self.userId = userId
    self.date = date
    self.visible = visible
    self.isEmpty = isEmpty
    self.canUndo = canUndo
    self.canRedo = canRedo
    self.syncState = syncState
    self.revision = revision
    self.focusIntent = focusIntent
    self.snapshotBase64 = snapshotBase64
  }

  init(_ wire: RuntimeContract.TodayPageSnapshotPayload) {
    self.workspaceId = wire.workspaceId
    self.userId = wire.userId
    self.date = wire.date
    self.visible = wire.visible.map(TodayNodeRow.init)
    self.isEmpty = wire.isEmpty
    self.canUndo = wire.canUndo
    self.canRedo = wire.canRedo
    self.syncState = TodaySyncStatus(rawValue: wire.syncState.rawValue) ?? .idle
    self.revision = wire.revision
    self.focusIntent = TodayFocusTarget(wire.focusIntent)
    self.snapshotBase64 = wire.snapshotBase64
  }
}

struct TodaySubtreeModel: Equatable, Sendable {
  let workspaceId: String
  let userId: String
  let date: String
  let rootId: String
  let exists: Bool
  let root: TodayNodeRow?
  let breadcrumbs: [TodayBreadcrumbItem]
  let visible: [TodayNodeRow]
  let isEmpty: Bool
  let canUndo: Bool
  let canRedo: Bool
  let syncState: TodaySyncStatus
  let revision: Int

  init(
    workspaceId: String,
    userId: String,
    date: String,
    rootId: String,
    exists: Bool,
    root: TodayNodeRow?,
    breadcrumbs: [TodayBreadcrumbItem],
    visible: [TodayNodeRow],
    isEmpty: Bool,
    canUndo: Bool,
    canRedo: Bool,
    syncState: TodaySyncStatus,
    revision: Int
  ) {
    self.workspaceId = workspaceId
    self.userId = userId
    self.date = date
    self.rootId = rootId
    self.exists = exists
    self.root = root
    self.breadcrumbs = breadcrumbs
    self.visible = visible
    self.isEmpty = isEmpty
    self.canUndo = canUndo
    self.canRedo = canRedo
    self.syncState = syncState
    self.revision = revision
  }

  init(_ wire: RuntimeContract.TodaySubtreePayload) {
    self.workspaceId = wire.workspaceId
    self.userId = wire.userId
    self.date = wire.date
    self.rootId = wire.rootId
    self.exists = wire.exists
    self.root = wire.root.map(TodayNodeRow.init)
    self.breadcrumbs = wire.breadcrumbs.map(TodayBreadcrumbItem.init)
    self.visible = wire.visible.map(TodayNodeRow.init)
    self.isEmpty = wire.isEmpty
    self.canUndo = wire.canUndo
    self.canRedo = wire.canRedo
    self.syncState = TodaySyncStatus(rawValue: wire.syncState.rawValue) ?? .idle
    self.revision = wire.revision
  }
}

struct TodayExtractOutput: Equatable, Sendable {
  let fragmentsJson: String
  let markdown: String
  let markdownWithAncestors: String?
}

/// 1:1 compact outline metrics (`r = 16 + depth * 18`) with invisible expanded non-overlapping hit targets.
enum TodayIndentMetrics {
  static let horizontalPadding: CGFloat = 16
  static let indentStep: CGFloat = 18
  static let trailingPadding: CGFloat = 16
  static let treeVisualSize: CGFloat = 14
  static let treeBulletSize: CGFloat = 6
  static let todoVisualSize: CGFloat = 18
  static let hitSlotHeight: CGFloat = 40
  static let singleLineRowHeight: CGFloat = 36
  static let rowVerticalPadding: CGFloat = 5
  static let markerCenterY: CGFloat = 18

  static func step(forLevel level: Int) -> CGFloat {
    level <= 0 ? 0 : indentStep
  }

  static func indent(forDepth depth: Int) -> CGFloat {
    guard depth > 0 else { return 0 }
    return CGFloat(depth) * indentStep
  }

  /// Row visual left edge `r = 16 + depth * 18` (aligns flush with the date heading at depth 0).
  static func rowOriginX(forDepth depth: Int) -> CGFloat {
    horizontalPadding + indent(forDepth: depth)
  }

  /// Geometric center X of the Column 1 tree marker (`•` / linear chevron) at `r + 7`.
  static func treeCenterX(forDepth depth: Int) -> CGFloat {
    rowOriginX(forDepth: depth) + 7
  }

  /// Invisible expanded hit target for the Column 1 tree slot:
  /// depth 0: `[r - 8, r + 16]` (`8..32`, avoiding system left-edge swipe); depth >= 1: `[r - 12, r + 16]`.
  static func treeHitRange(forDepth depth: Int) -> (minX: CGFloat, width: CGFloat) {
    let r = rowOriginX(forDepth: depth)
    let minX = depth <= 0 ? (r - 8) : (r - 12)
    let maxX = r + 16
    return (minX, maxX - minX)
  }

  /// Visual leading X of the `18x18pt` Column 2 todo checkbox (`r + 20`, `36..54` at depth 0).
  static func todoVisualLeadingX(forDepth depth: Int) -> CGFloat {
    rowOriginX(forDepth: depth) + 20
  }

  /// Geometric center X of the `18x18pt` Column 2 todo checkbox (`r + 29`, `45` at depth 0).
  static func todoCenterX(forDepth depth: Int) -> CGFloat {
    rowOriginX(forDepth: depth) + 29
  }

  /// Invisible expanded hit target for the Column 2 todo checkbox: `[r + 16, r + 46]` (`32..62` at depth 0).
  /// Meets the tree hit target cleanly at `r + 16` with zero overlap and zero dead gap.
  static func todoHitRange(forDepth depth: Int) -> (minX: CGFloat, width: CGFloat) {
    let r = rowOriginX(forDepth: depth)
    return (r + 16, 30)
  }

  /// Leading X of row text content (`r + 20` for regular rows; `r + 46` for todo rows).
  static func textLeadingX(forDepth depth: Int, hasTodo: Bool) -> CGFloat {
    let r = rowOriginX(forDepth: depth)
    return hasTodo ? (r + 46) : (r + 20)
  }

  /// X positions (in cell coordinates) for 1px vertical hierarchy guide lines passing through parent chevron centers (`r + 7`).
  static func guidePositions(forDepth depth: Int) -> [CGFloat] {
    guard depth > 0 else { return [] }
    return (0..<depth).map { level in
      treeCenterX(forDepth: level)
    }
  }

  /// Converts a horizontal pointer x coordinate into a clamped outline depth during drag reorder.
  static func depth(forLeadingX x: CGFloat, maxDepth: Int) -> Int {
    guard maxDepth > 0 else { return 0 }
    let relative = max(0, x - horizontalPadding)
    var best = 0
    var bestDistance = abs(relative)
    for candidate in 1...maxDepth {
      let distance = abs(relative - indent(forDepth: candidate))
      if distance < bestDistance {
        bestDistance = distance
        best = candidate
      }
    }
    return best
  }
}

enum TodayDateHelper {
  static func localToday(now: Date = Date(), calendar: Calendar = .current) -> String {
    format(date: now, calendar: calendar)
  }

  static func format(date: Date, calendar: Calendar = .current) -> String {
    let comps = calendar.dateComponents([.year, .month, .day], from: date)
    let y = comps.year ?? 2026
    let m = comps.month ?? 1
    let d = comps.day ?? 1
    return String(format: "%04d-%02d-%02d", y, m, d)
  }

  static func parse(_ string: String, calendar: Calendar = .current) -> Date? {
    guard AppLink.validTodayDate(string) != nil else { return nil }
    let parts = string.split(separator: "-")
    guard parts.count == 3, let y = Int(parts[0]), let m = Int(parts[1]), let d = Int(parts[2]) else { return nil }
    return calendar.date(from: DateComponents(year: y, month: m, day: d))
  }

  static func offset(_ string: String, days: Int, calendar: Calendar = .current) -> String? {
    guard let base = parse(string, calendar: calendar),
          let next = calendar.date(byAdding: .day, value: days, to: base) else { return nil }
    return format(date: next, calendar: calendar)
  }

  static func displayTitle(for dateString: String, now: Date = Date(), calendar: Calendar = .current) -> String {
    let today = localToday(now: now, calendar: calendar)
    if dateString == today {
      return String(localized: "today.date.today", bundle: .lody)
    }
    if let yesterday = offset(today, days: -1, calendar: calendar), dateString == yesterday {
      return String(localized: "today.date.yesterday", bundle: .lody)
    }
    if let tomorrow = offset(today, days: 1, calendar: calendar), dateString == tomorrow {
      return String(localized: "today.date.tomorrow", bundle: .lody)
    }
    guard let date = parse(dateString, calendar: calendar) else { return dateString }
    return date.formatted(.dateTime.year().month(.abbreviated).day().weekday(.abbreviated))
  }

  static func displaySubtitle(for dateString: String, calendar: Calendar = .current) -> String {
    guard let date = parse(dateString, calendar: calendar) else { return dateString }
    return date.formatted(.dateTime.year().month(.abbreviated).day().weekday(.wide))
  }

  static func buildLink(workspaceId: String, userId: String, date: String) -> String {
    "lody://today/\(AppLink.encodeURIComponent(userId))/\(date)?workspace=\(AppLink.encodeURIComponent(workspaceId))"
  }

  static func buildSessionLink(workspaceId: String, sessionId: String) -> String {
    "lody://session/\(AppLink.encodeURIComponent(sessionId))?workspace=\(AppLink.encodeURIComponent(workspaceId))"
  }
}

/// Resolves real-time session mention badge/state by reusing the live SessionCatalog & StatusViewLayout.
enum TodaySessionStatusKind: Equatable, Sendable {
  case waiting
  case running
  case later(countdown: String)
  case settledOrArchived
  case unread
  case idle
  case missing
}

struct TodayResolvedSession: Equatable, Sendable {
  let id: String
  let title: String
  let status: TodaySessionStatusKind
  let isAccessible: Bool
  let isUnread: Bool
  let statusRow: StatusViewRow?
}

/// Pre-indexed snapshot of `SessionSource.state` built once per catalog refresh so row measurement and
/// cell configuration resolve `@Session` mentions in O(1) without re-decoding published JSON per mention.
@MainActor
final class TodaySessionSnapshot {
  let sessionsById: [String: SessionItem]
  let teamIndex: [String: StatusViewRow]
  let mineIndex: [String: StatusViewRow]
  let revision: Int?
  let workspaceId: String

  init(state: SessionListState) {
    self.revision = state.catalogRevision
    self.workspaceId = state.workspaceId
    var byId: [String: SessionItem] = [:]
    byId.reserveCapacity(state.catalog.sessions.count)
    for session in state.catalog.sessions where byId[session.id] == nil {
      byId[session.id] = session
    }
    self.sessionsById = byId
    let readOnly = StatusViewActions.readOnly(state)
    self.teamIndex = state.catalog.statusView?.layout(team: true, readOnly: readOnly).index ?? [:]
    self.mineIndex = state.catalog.statusView?.layout(team: false, readOnly: readOnly).index ?? [:]
  }

  convenience init(source: SessionSource) {
    self.init(state: source.state)
  }

  func resolve(sessionId: String, now: Double = StatusViewActions.now) -> TodayResolvedSession {
    guard let session = sessionsById[sessionId] else {
      return TodayResolvedSession(
        id: sessionId,
        title: String(localized: "today.mention.sessionMissing", bundle: .lody),
        status: .missing,
        isAccessible: false,
        isUnread: false,
        statusRow: nil
      )
    }
    let layoutRow = teamIndex[sessionId] ?? mineIndex[sessionId]
    let sessionState = SessionState(session)
    let unread = layoutRow?.unread ?? SessionRows.needsEmphasis(session)

    if sessionState == .attention {
      return TodayResolvedSession(id: session.id, title: session.title, status: .waiting, isAccessible: true, isUnread: unread, statusRow: layoutRow)
    }
    if sessionState == .live {
      return TodayResolvedSession(id: session.id, title: session.title, status: .running, isAccessible: true, isUnread: unread, statusRow: layoutRow)
    }
    if let snoozedUntil = layoutRow?.snoozedUntil, snoozedUntil > now {
      let countdown = StatusViewFormat.countdown(until: snoozedUntil, now: now) ?? "<1m"
      return TodayResolvedSession(id: session.id, title: session.title, status: .later(countdown: countdown), isAccessible: true, isUnread: unread, statusRow: layoutRow)
    }
    if session.archived || layoutRow?.tier == .settled {
      return TodayResolvedSession(id: session.id, title: session.title, status: .settledOrArchived, isAccessible: true, isUnread: false, statusRow: layoutRow)
    }
    if unread {
      return TodayResolvedSession(id: session.id, title: session.title, status: .unread, isAccessible: true, isUnread: true, statusRow: layoutRow)
    }
    return TodayResolvedSession(id: session.id, title: session.title, status: .idle, isAccessible: true, isUnread: false, statusRow: layoutRow)
  }
}

@MainActor
enum TodaySessionStatusResolver {
  static func resolve(sessionId: String, source: SessionSource) -> TodayResolvedSession {
    TodaySessionSnapshot(source: source).resolve(sessionId: sessionId)
  }

  static func resolve(sessionId: String, snapshot: TodaySessionSnapshot, now: Double = StatusViewActions.now) -> TodayResolvedSession {
    snapshot.resolve(sessionId: sessionId, now: now)
  }
}

/// Injectable I/O boundary for Today pages (production uses DataRuntime + LocalStore; previews inject deterministic in-memory state).
@MainActor
struct TodayService {
  var listDates: @MainActor (_ workspaceId: String, _ userId: String) async throws -> [String]
  var openPage: @MainActor (_ workspaceId: String, _ userId: String, _ date: String, _ cachedSnapshotBase64: String?) async throws -> TodayPageModel
  var closePage: @MainActor (_ workspaceId: String, _ userId: String, _ date: String) -> Void
  var closeAll: @MainActor () -> Void
  var getSubtree: @MainActor (_ workspaceId: String, _ userId: String, _ date: String, _ rootId: String) async throws -> TodaySubtreeModel
  var runCommand: @MainActor (_ workspaceId: String, _ userId: String, _ date: String, _ command: RuntimeContract.TodayCommand) async throws -> (changed: Bool, page: TodayPageModel, otherPage: TodayPageModel?)
  var extract: @MainActor (_ workspaceId: String, _ userId: String, _ date: String, _ ids: [String], _ includeAncestors: Bool) async throws -> TodayExtractOutput
  var appendSession: @MainActor (_ workspaceId: String, _ userId: String, _ date: String, _ sessionId: String, _ cachedSnapshotBase64: String?) async throws -> (nodeId: String, snapshotBase64: String?)
  var readLocalSnapshot: @MainActor (_ accountUserId: String, _ workspaceId: String, _ ownerUserId: String, _ date: String) async -> String?
  var writeLocalSnapshot: @MainActor (_ snapshotBase64: String, _ accountUserId: String, _ workspaceId: String, _ ownerUserId: String, _ date: String, _ generation: Int) -> Void
  var listLocalDates: @MainActor (_ accountUserId: String, _ workspaceId: String, _ ownerUserId: String) async -> [String]
  var workspaceMode: @MainActor (_ workspaceId: String) -> WorkspaceContentMode

  static var live: TodayService { NativeHomeFixture.active ? TodayHomeFixture.shared.service : cloud }

  static let cloud = TodayService(
    listDates: { workspaceId, userId in
      guard let runtime = DataRuntime.current, runtime.workspace == workspaceId else {
        throw DataRuntime.failure("not_ready", String(localized: "native.runtime.sessionNotSynced", bundle: .lody))
      }
      return try await runtime.todayListDates(userId: userId).dates
    },
    openPage: { workspaceId, userId, date, cached in
      guard let runtime = DataRuntime.current, runtime.workspace == workspaceId else {
        throw DataRuntime.failure("not_ready", String(localized: "native.runtime.sessionNotSynced", bundle: .lody))
      }
      return TodayPageModel(try await runtime.todayOpenPage(userId: userId, date: date, cachedSnapshotBase64: cached))
    },
    closePage: { workspaceId, userId, date in
      guard let runtime = DataRuntime.current, runtime.workspace == workspaceId else { return }
      runtime.todayClosePage(userId: userId, date: date)
    },
    closeAll: {
      DataRuntime.current?.todayCloseAll()
    },
    getSubtree: { workspaceId, userId, date, rootId in
      guard let runtime = DataRuntime.current, runtime.workspace == workspaceId else {
        throw DataRuntime.failure("not_ready", String(localized: "native.runtime.sessionNotSynced", bundle: .lody))
      }
      return TodaySubtreeModel(try await runtime.todayGetSubtree(userId: userId, date: date, rootId: rootId))
    },
    runCommand: { workspaceId, userId, date, command in
      guard let runtime = DataRuntime.current, runtime.workspace == workspaceId else {
        throw DataRuntime.failure("not_ready", String(localized: "native.runtime.sessionNotSynced", bundle: .lody))
      }
      let result = try await runtime.todayCommand(userId: userId, date: date, command: command)
      return (result.changed, TodayPageModel(result.page), result.otherPage.map(TodayPageModel.init))
    },
    extract: { workspaceId, userId, date, ids, includeAncestors in
      guard let runtime = DataRuntime.current, runtime.workspace == workspaceId else {
        throw DataRuntime.failure("not_ready", String(localized: "native.runtime.sessionNotSynced", bundle: .lody))
      }
      let result = try await runtime.todayExtract(userId: userId, date: date, ids: ids, includeAncestors: includeAncestors)
      return TodayExtractOutput(
        fragmentsJson: result.fragmentsJson,
        markdown: result.markdown,
        markdownWithAncestors: result.markdownWithAncestors
      )
    },
    appendSession: { workspaceId, userId, date, sessionId, cached in
      guard let runtime = DataRuntime.current, runtime.workspace == workspaceId else {
        throw DataRuntime.failure("not_ready", String(localized: "native.runtime.sessionNotSynced", bundle: .lody))
      }
      let result = try await runtime.todayAppendSession(userId: userId, date: date, sessionId: sessionId, cachedSnapshotBase64: cached)
      return (result.nodeId, result.snapshotBase64)
    },
    readLocalSnapshot: { accountUserId, workspaceId, ownerUserId, date in
      guard WorkspaceModePins.shared.mode(workspaceId) == .plaintext else { return nil }
      return await withCheckedContinuation { done in
        LocalStore.queue.async {
          let data = (try? LocalStore.shared.readTodaySnapshot(
            accountUserId: accountUserId, workspaceId: workspaceId, ownerUserId: ownerUserId, date: date
          )) ?? nil
          done.resume(returning: data?.base64EncodedString())
        }
      }
    },
    writeLocalSnapshot: { base64, accountUserId, workspaceId, ownerUserId, date, generation in
      guard WorkspaceModePins.shared.mode(workspaceId) == .plaintext, !base64.isEmpty else { return }
      LocalStore.queue.async {
        guard let data = Data(base64Encoded: base64) else { return }
        try? LocalStore.shared.writeTodaySnapshot(
          data, accountUserId: accountUserId, workspaceId: workspaceId, ownerUserId: ownerUserId, date: date, generation: generation
        )
      }
    },
    listLocalDates: { accountUserId, workspaceId, ownerUserId in
      guard WorkspaceModePins.shared.mode(workspaceId) == .plaintext else { return [] }
      return await withCheckedContinuation { done in
        LocalStore.queue.async {
          let dates = (try? LocalStore.shared.listCachedTodayDates(
            accountUserId: accountUserId, workspaceId: workspaceId, ownerUserId: ownerUserId
          )) ?? []
          done.resume(returning: dates)
        }
      }
    },
    workspaceMode: { workspaceId in
      WorkspaceModePins.shared.mode(workspaceId)
    }
  )
}
