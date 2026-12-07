import Foundation
import LodyCore
import UIKit

/// Deterministic offline fixture for Today UI verification and Debug previews (zero cloud/login required).
@MainActor
enum TodayPreviewController {
  static func make(scenario: String = "live") -> TodayStreamController {
    let today = TodayDateHelper.localToday()
    let yesterday = TodayDateHelper.offset(today, days: -1) ?? "2026-11-28"
    let mode: WorkspaceContentMode = scenario == "e2ee" ? .e2ee : .plaintext
    let mockEngine = TodayPreviewEngine(today: today, yesterday: yesterday, mode: mode, compactMoveFixture: scenario == "move")
    let mockSource = Self.makePreviewSessionSource()
    let store = TodayStore(
      workspaceId: "preview-ws",
      accountUserId: "preview-user",
      ownerUserId: "preview-user",
      anchorDate: today,
      source: mockSource,
      service: mockEngine.makeService()
    )
    return TodayStreamController(store: store)
  }

  private static func makePreviewSessionSource() -> SessionSource {
    let now = Date().timeIntervalSince1970 * 1000
    let sessions: [SessionItem] = [
      SessionItem(id: "sess-working", title: "Implement Today native outline", status: "running", archived: false, pinned: false, lastMessageAt: now - 30_000, lastReadAt: now - 30_000),
      SessionItem(id: "sess-waiting", title: "Approve production deploy migration", status: "requestPermission", archived: false, pinned: false, lastMessageAt: now - 120_000, lastReadAt: now - 120_000),
      SessionItem(id: "sess-unread", title: "Review iOS gesture ergonomics", status: "idle", archived: false, pinned: false, lastMessageAt: now - 60_000, lastReadAt: now - 300_000),
      SessionItem(id: "sess-settled", title: "Archive Q3 sprint checklist", status: "completed", archived: true, pinned: false, lastMessageAt: now - 86_400_000, lastReadAt: now - 86_400_000),
    ]
    let state = SessionListState(
      userId: "preview-user",
      accountEmail: "preview@lody.ai",
      workspaceId: "preview-ws",
      loading: false,
      connected: true,
      catalog: SessionCatalog(sessions: sessions)
    )
    return SessionSource(
      changes: [],
      read: { state },
      write: { _, _, _ in },
      statusCommand: { _, _, _ in 1 }
    )
  }
}

/// Deterministic offline Today outline fixture used by `--ui-verify-home` (such as iPad pinned
/// Today verification), referencing the real sessions from `DebugHome.json`.
@MainActor
final class TodayHomeFixture {
  static let shared = TodayHomeFixture()

  private var engine: TodayPreviewEngine?

  func reset() {
    engine = nil
  }

  var service: TodayService {
    if let engine { return engine.makeService() }
    let today = TodayDateHelper.localToday()
    let yesterday = TodayDateHelper.offset(today, days: -1) ?? "2026-11-28"
    let created = TodayPreviewEngine(
      today: today,
      yesterday: yesterday,
      mode: .plaintext,
      compactMoveFixture: false,
      sessionIds: (working: "ui-design", waiting: "ui-pinned", unread: "ui-design", settled: "ui-pinned")
    )
    engine = created
    return created.makeService()
  }
}

/// Deterministic in-memory Today outline backend for offline UI verification.
@MainActor
private final class TodayPreviewEngine {
  struct Node {
    let id: String
    var parentId: String?
    var text: String
    var mentions: [TodayMentionRef]
    var collapsed: Bool
    var todo: TodayTodo?
  }

  private let today: String
  private let yesterday: String
  private let mode: WorkspaceContentMode
  private var pages: [String: [Node]] = [:]
  private var nextId = 100
  private var undoStack: [String: [[Node]]] = [:]
  private var redoStack: [String: [[Node]]] = [:]
  private var revision = 1

  init(
    today: String,
    yesterday: String,
    mode: WorkspaceContentMode,
    compactMoveFixture: Bool,
    sessionIds: (working: String, waiting: String, unread: String, settled: String) = (
      working: "sess-working",
      waiting: "sess-waiting",
      unread: "sess-unread",
      settled: "sess-settled"
    )
  ) {
    self.today = today
    self.yesterday = yesterday
    self.mode = mode
    pages[today] = [
      // Todo expanded parent (▾ + ☐)
      Node(id: "n-1", parentId: nil, text: "Ship Today notes on iOS", mentions: [], collapsed: false, todo: .todo),
      // Regular leaf (•)
      Node(id: "n-2", parentId: "n-1", text: "Check \u{FFFC} before release", mentions: [TodayMentionRef(start: 6, kind: "session", id: sessionIds.working)], collapsed: false, todo: nil),
      // Todo leaf (• + ☑)
      Node(id: "n-3", parentId: "n-1", text: "Follow up on \u{FFFC}", mentions: [TodayMentionRef(start: 13, kind: "session", id: sessionIds.waiting)], collapsed: false, todo: .done),
      // Todo collapsed parent (▸ + ☐)
      Node(id: "n-4", parentId: nil, text: "Collapsed backlog items", mentions: [], collapsed: true, todo: .todo),
      Node(id: "n-5", parentId: "n-4", text: "Hidden child one", mentions: [], collapsed: false, todo: nil),
      Node(id: "n-6", parentId: "n-4", text: "Hidden child two", mentions: [], collapsed: false, todo: nil),
      // Regular expanded parent (▾)
      Node(id: "n-7", parentId: nil, text: "Discuss \u{FFFC} in standup", mentions: [TodayMentionRef(start: 8, kind: "session", id: sessionIds.unread)], collapsed: false, todo: nil),
      Node(id: "n-8", parentId: "n-7", text: "Share visual metrics with team", mentions: [], collapsed: false, todo: nil),
      // Regular collapsed parent (▸)
      Node(id: "n-9", parentId: nil, text: "Archived meeting notes", mentions: [], collapsed: true, todo: nil),
      Node(id: "n-10", parentId: "n-9", text: "Hidden regular child", mentions: [], collapsed: false, todo: nil),
    ]
    if compactMoveFixture {
      pages[today] = pages[today]?.filter { $0.id == "n-1" || $0.id == "n-9" }
    }
    pages[yesterday] = [
      Node(id: "y-1", parentId: nil, text: "Wrapped up \u{FFFC}", mentions: [TodayMentionRef(start: 11, kind: "session", id: sessionIds.settled)], collapsed: false, todo: .done),
      Node(id: "y-2", parentId: nil, text: "Outline next steps", mentions: [], collapsed: false, todo: nil),
      Node(id: "y-3", parentId: nil, text: "Prepare the agenda", mentions: [], collapsed: false, todo: nil),
    ]
  }

  func makeService() -> TodayService {
    TodayService(
      listDates: { _, _ in
        [self.today, self.yesterday]
      },
      openPage: { ws, user, date, _ in
        self.snapshot(workspaceId: ws, userId: user, date: date)
      },
      closePage: { _, _, _ in },
      closeAll: {},
      getSubtree: { ws, user, date, rootId in
        self.subtree(workspaceId: ws, userId: user, date: date, rootId: rootId)
      },
      runCommand: { ws, user, date, command in
        self.apply(workspaceId: ws, userId: user, date: date, command: command)
      },
      extract: { _, _, date, ids, includeAncestors in
        let nodes = self.pages[date] ?? []
        let lines = ids.compactMap { id in nodes.first { $0.id == id } }.map { "- \($0.text)" }
        let md = lines.joined(separator: "\n")
        return TodayExtractOutput(fragmentsJson: "[]", markdown: md, markdownWithAncestors: includeAncestors ? "- Parent\n  \(md)" : nil)
      },
      appendSession: { _, _, date, sessionId, _ in
        self.nextId += 1
        let id = "n-\(self.nextId)"
        self.pages[date, default: []].append(Node(id: id, parentId: nil, text: "\u{FFFC}", mentions: [TodayMentionRef(start: 0, kind: "session", id: sessionId)], collapsed: false, todo: nil))
        return (id, nil)
      },
      readLocalSnapshot: { _, _, _, _ in nil },
      writeLocalSnapshot: { _, _, _, _, _, _ in },
      listLocalDates: { _, _, _ in [] },
      workspaceMode: { _ in self.mode }
    )
  }

  private func childrenOf(_ parentId: String?, in nodes: [Node]) -> [Node] {
    nodes.filter { $0.parentId == parentId }
  }

  private func descendantCount(_ id: String, in nodes: [Node]) -> Int {
    var total = 0
    for child in childrenOf(id, in: nodes) {
      total += 1 + descendantCount(child.id, in: nodes)
    }
    return total
  }

  private func buildVisible(rootParent: String?, in nodes: [Node]) -> [TodayNodeRow] {
    var out: [TodayNodeRow] = []
    func walk(parentId: String?, depth: Int) {
      for node in childrenOf(parentId, in: nodes) {
        let kids = childrenOf(node.id, in: nodes)
        out.append(TodayNodeRow(
          id: node.id,
          parentId: node.parentId,
          depth: depth,
          text: node.text,
          mentions: node.mentions,
          collapsed: node.collapsed,
          hasChildren: !kids.isEmpty,
          descendantCount: descendantCount(node.id, in: nodes),
          todo: node.todo
        ))
        if !node.collapsed {
          walk(parentId: node.id, depth: depth + 1)
        }
      }
    }
    walk(parentId: rootParent, depth: 0)
    return out
  }

  private func snapshot(workspaceId: String, userId: String, date: String, focus: TodayFocusTarget? = nil) -> TodayPageModel {
    let nodes = pages[date] ?? []
    let visible = buildVisible(rootParent: nil, in: nodes)
    let isEmpty = !nodes.contains { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    return TodayPageModel(
      workspaceId: workspaceId,
      userId: userId,
      date: date,
      visible: visible,
      isEmpty: isEmpty,
      canUndo: !(undoStack[date] ?? []).isEmpty,
      canRedo: !(redoStack[date] ?? []).isEmpty,
      syncState: .live,
      revision: revision,
      focusIntent: focus
    )
  }

  private func subtree(workspaceId: String, userId: String, date: String, rootId: String) -> TodaySubtreeModel {
    let nodes = pages[date] ?? []
    guard let root = nodes.first(where: { $0.id == rootId }) else {
      return TodaySubtreeModel(workspaceId: workspaceId, userId: userId, date: date, rootId: rootId, exists: false, root: nil, breadcrumbs: [], visible: [], isEmpty: true, canUndo: false, canRedo: false, syncState: .live, revision: revision)
    }
    var crumbs: [TodayBreadcrumbItem] = []
    var pid = root.parentId
    while let current = pid, let anc = nodes.first(where: { $0.id == current }) {
      crumbs.insert(TodayBreadcrumbItem(id: anc.id, text: anc.text, mentions: anc.mentions), at: 0)
      pid = anc.parentId
    }
    let rootRow = TodayNodeRow(
      id: root.id, parentId: root.parentId, depth: 0, text: root.text, mentions: root.mentions,
      collapsed: root.collapsed, hasChildren: !childrenOf(root.id, in: nodes).isEmpty,
      descendantCount: descendantCount(root.id, in: nodes), todo: root.todo
    )
    let visible = buildVisible(rootParent: root.id, in: nodes)
    return TodaySubtreeModel(
      workspaceId: workspaceId, userId: userId, date: date, rootId: rootId, exists: true, root: rootRow,
      breadcrumbs: crumbs, visible: visible, isEmpty: visible.isEmpty,
      canUndo: !(undoStack[date] ?? []).isEmpty, canRedo: !(redoStack[date] ?? []).isEmpty,
      syncState: .live, revision: revision
    )
  }

  private func recordUndo(date: String) {
    undoStack[date, default: []].append(pages[date] ?? [])
    redoStack[date] = []
  }

  private func apply(workspaceId: String, userId: String, date: String, command: RuntimeContract.TodayCommand) -> (Bool, TodayPageModel, TodayPageModel?) {
    var nodes = pages[date] ?? []
    var focus: TodayFocusTarget?
    var changed = true
    var otherPage: TodayPageModel?

    switch command {
    case .insertFirst(let p):
      recordUndo(date: date)
      nextId += 1
      let id = "n-\(nextId)"
      nodes.append(Node(id: id, parentId: p.parentId, text: p.text ?? "", mentions: [], collapsed: false, todo: nil))
      focus = .caret(nodeId: id, offset: (p.text ?? "").count, toEnd: true)
    case .editText(let p):
      recordUndo(date: date)
      if let idx = nodes.firstIndex(where: { $0.id == p.nodeId }) {
        nodes[idx].text = p.text
        nodes[idx].mentions = p.mentions.map { TodayMentionRef(start: $0.start, kind: $0.kind, id: $0.id) }
      }
    case .split(let p):
      recordUndo(date: date)
      if let idx = nodes.firstIndex(where: { $0.id == p.nodeId }) {
        let orig = nodes[idx]
        let ns = orig.text as NSString
        let splitAt = min(max(p.offset, 0), ns.length)
        nodes[idx].text = ns.substring(to: splitAt)
        nextId += 1
        let newId = "n-\(nextId)"
        let parent = p.intoChildren == true ? orig.id : orig.parentId
        nodes.insert(Node(id: newId, parentId: parent, text: ns.substring(from: splitAt), mentions: [], collapsed: false, todo: orig.todo == nil ? nil : .todo), at: idx + 1)
        focus = .caret(nodeId: newId, offset: 0, toEnd: false)
      }
    case .enterOnEmpty(let p):
      recordUndo(date: date)
      if let idx = nodes.firstIndex(where: { $0.id == p.nodeId }) {
        if nodes[idx].todo != nil {
          nodes[idx].todo = nil
          focus = .caret(nodeId: p.nodeId, offset: 0, toEnd: false)
        } else {
          nextId += 1
          let newId = "n-\(nextId)"
          nodes.insert(Node(id: newId, parentId: nodes[idx].parentId, text: "", mentions: [], collapsed: false, todo: nil), at: idx + 1)
          focus = .caret(nodeId: newId, offset: 0, toEnd: false)
        }
      }
    case .cycleTodo(let p):
      recordUndo(date: date)
      for id in p.ids {
        guard let idx = nodes.firstIndex(where: { $0.id == id }) else { continue }
        switch nodes[idx].todo {
        case nil: nodes[idx].todo = .todo
        case .todo: nodes[idx].todo = .done
        case .done: nodes[idx].todo = nil
        }
      }
    case .setTodo(let p):
      recordUndo(date: date)
      for id in p.ids {
        guard let idx = nodes.firstIndex(where: { $0.id == id }) else { continue }
        switch p.state {
        case .todo: nodes[idx].todo = .todo
        case .done: nodes[idx].todo = .done
        case .none: nodes[idx].todo = nil
        }
      }
    case .setCollapsed(let p):
      if let idx = nodes.firstIndex(where: { $0.id == p.nodeId }) {
        nodes[idx].collapsed = p.collapsed
      }
    case .indent(let p):
      recordUndo(date: date)
      for id in p.ids {
        guard let idx = nodes.firstIndex(where: { $0.id == id }) else { continue }
        let sibs = childrenOf(nodes[idx].parentId, in: nodes)
        if let sibIdx = sibs.firstIndex(where: { $0.id == id }), sibIdx > 0 {
          nodes[idx].parentId = sibs[sibIdx - 1].id
        }
      }
    case .outdent(let p):
      recordUndo(date: date)
      for id in p.ids {
        guard let idx = nodes.firstIndex(where: { $0.id == id }),
              let pid = nodes[idx].parentId, pid != p.within,
              let parent = nodes.first(where: { $0.id == pid }) else { continue }
        nodes[idx].parentId = parent.parentId
      }
    case .moveAcross(let p):
      let roots = Set(p.ids)
      var movedIds = roots
      for _ in nodes {
        let descendants = nodes.filter { node in node.parentId.map { movedIds.contains($0) } ?? false }
        let next = movedIds.union(descendants.map(\.id))
        if next == movedIds { break }
        movedIds = next
      }
      var target = pages[p.targetDate] ?? []
      recordUndo(date: date)
      recordUndo(date: p.targetDate)
      var moved = nodes.filter { movedIds.contains($0.id) }
      for idx in moved.indices where roots.contains(moved[idx].id) {
        moved[idx].parentId = p.parentId
      }
      let siblings = target.indices.filter { target[$0].parentId == p.parentId }
      let index = p.index.flatMap { siblings.indices.contains($0) ? siblings[$0] : nil } ?? target.endIndex
      if let parent = target.firstIndex(where: { $0.id == p.parentId }) { target[parent].collapsed = false }
      target.insert(contentsOf: moved, at: index)
      pages[p.targetDate] = target
      nodes.removeAll { movedIds.contains($0.id) }
      otherPage = snapshot(workspaceId: workspaceId, userId: userId, date: p.targetDate, focus: .blockSelect(p.ids))
    case .deleteNodes(let p):
      recordUndo(date: date)
      let removed = Set(p.ids)
      nodes.removeAll { removed.contains($0.id) || ($0.parentId.map { removed.contains($0) } ?? false) }
    case .insertMention(let p):
      recordUndo(date: date)
      if let idx = nodes.firstIndex(where: { $0.id == p.nodeId }) {
        let ns = nodes[idx].text as NSString
        let loc = min(max(p.offset, 0), ns.length)
        let len = min(max(p.deleteCount, 0), ns.length - loc)
        nodes[idx].text = ns.replacingCharacters(in: NSRange(location: loc, length: len), with: "\u{FFFC}")
        nodes[idx].mentions.append(TodayMentionRef(start: loc, kind: p.kind, id: p.id))
        focus = .caret(nodeId: p.nodeId, offset: loc + 1, toEnd: false)
      }
    case .undo:
      if let previous = undoStack[date]?.popLast() {
        redoStack[date, default: []].append(nodes)
        nodes = previous
      } else { changed = false }
    case .redo:
      if let next = redoStack[date]?.popLast() {
        undoStack[date, default: []].append(nodes)
        nodes = next
      } else { changed = false }
    default:
      changed = false
    }

    pages[date] = nodes
    revision += 1
    return (changed, snapshot(workspaceId: workspaceId, userId: userId, date: date, focus: focus), otherPage)
  }
}
