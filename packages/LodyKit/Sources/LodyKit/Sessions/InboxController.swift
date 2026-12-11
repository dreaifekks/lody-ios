import LodyCore
import UIKit

@MainActor
final class InboxController: UIViewController {
  let list = SessionListView()
  let source: SessionSource
  private let chrome = InboxChrome()
  private lazy var actions = SessionActions(source: source)
  private lazy var status = StatusViewActions(source: source)
  private var query = ""
  /// Settled shows every conversation; not persisted, so it opens folded.
  private var settledExpanded = false
  /// A dropped row's order, held until the catalog reads the move back.
  /// Dropped orders, oldest first, each held until the catalog reads its move back.
  private var holds: [(key: String, generation: Int, value: StatusViewHold)] = []
  private var holdGeneration = 0
  /// The layout the list shows (hold applied); drag, drop and accessibility moves resolve against it.
  private var shownLayout: StatusViewLayout?
  /// Re-renders Later countdowns each minute while any are listed.
  private var countdownTimer: Timer?
  private struct SearchKey: Equatable {
    var userId: String
    var workspaceId: String
    var archived: Bool
    var term: String
  }

  private struct SearchInput: Equatable {
    struct Project: Equatable {
      var id: String
      var name: String
      var rootPath: String
    }

    struct Session: Equatable {
      var id: String
      var title: String
      var projectId: String
      var branchName: String?
      var archived: Bool
      var lastMessageAt: Double?
    }

    var projects: [Project]
    var sessions: [Session]

    init(_ catalog: SessionCatalog) {
      projects = catalog.projects.map { Project(id: $0.id, name: $0.name, rootPath: $0.rootPath) }
      sessions = catalog.sessions.map {
        let messageAt = $0.lastMessageAt.flatMap { $0.isFinite ? $0 : nil }
        return Session(
          id: $0.id, title: $0.title, projectId: $0.projectId, branchName: $0.branchName,
          archived: $0.archived, lastMessageAt: messageAt
        )
      }
    }
  }

  typealias SearchRunner = @Sendable (_ userId: String, _ workspaceId: String, _ query: String) async throws -> InboxSearchHits

  private var search: (key: SearchKey, input: SearchInput, hits: InboxSearchHits)?
  private var requested: (key: SearchKey, input: SearchInput)?
  private var searchTask: Task<Void, Never>?
  private let searchDebounce: Duration
  private let runSearch: SearchRunner
  private var views: [String: Double] = [:]
  private var seenFailures: [String: String] = [:]
  private var viewsKey = ""
  private var viewsLoad = 0
  private var members: [String: WorkspaceMember] = [:]
  private var memberScope = ""
  private var memberTask: Task<Void, Never>?
  private var observers: [NSObjectProtocol] = []
  private var renderedInput: (userId: String, workspaceId: String, catalogRevision: Int?, pendingEmpty: Bool, catalog: SessionCatalog)?
  /// Account/workspace whose catalog has loaded empty once; later resyncs or reconnects keep the guide.
  private var onboardingSettledKey: String?
  private var leaving = false
  private var needsRender = false
  private var ensuringPa = false

  init(
    source: SessionSource = .live,
    searchDebounce: Duration = .milliseconds(120),
    runSearch: @escaping SearchRunner = InboxController.localSearch
  ) {
    self.source = source
    self.searchDebounce = searchDebounce
    self.runSearch = runSearch
    super.init(nibName: nil, bundle: nil)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  isolated deinit {
    searchTask?.cancel()
    memberTask?.cancel()
    countdownTimer?.invalidate()
    for observer in observers { NotificationCenter.default.removeObserver(observer) }
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    list.frame = view.bounds
    list.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    list.accessibilityIdentifier = "ipad-inbox-list"
    list.forwarded = { [weak self] name, body in self?.event(name, body) }
    status.runMove = { [weak self] command in self?.runMove(command) }
    list.shareOnboarding = { [weak self] items, source in
      let sheet = UIActivityViewController(activityItems: items, applicationActivities: nil)
      sheet.popoverPresentationController?.sourceView = source
      self?.present(sheet, animated: true)
    }
    view.addSubview(list)
    wireChrome()
    observers = (source.changes + [UIApplication.didBecomeActiveNotification, .lodyHomeGroupingChanged, .lodyProjectGroupsDidChange, .lodyWorkspaceRoleDidChange]).map { name in
      NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated {
          self?.render(onlyIfContentChanged: name == .lodyCatalogDidChange || name == .lodySessionCatalogPreviewDidChange)
          if name == UIApplication.didBecomeActiveNotification, self?.source === SessionSource.live,
             self?.source.state.workspace?.resolvedMode == .unknown {
            Task { await AuthSession.shared.refreshWorkspaceModes() }
          }
        }
      }
    }
    lodyObserveTraitChanges([.userInterfaceStyle, .horizontalSizeClass]) { (view: InboxController, _: UITraitCollection) in view.render() }
  }

  override func viewWillAppear(_ animated: Bool) {
    super.viewWillAppear(animated)
    leaving = false
    if needsRender {
      needsRender = false
      render()
    }
    list.deselectOnReturn(animated: animated, coordinator: transitionCoordinator)
  }

  override func viewWillDisappear(_ animated: Bool) {
    super.viewWillDisappear(animated)
    leaving = true
  }

  override func viewDidLayoutSubviews() {
    super.viewDidLayoutSubviews()
    LodyScrollEdges.bind(list.scrollView, to: self)
    chrome.layout()
  }

  override func didMove(toParent parent: UIViewController?) {
    super.didMove(toParent: parent)
    if let parent {
      chrome.attach(to: parent, content: self, scrollView: list.scrollView)
      render()
    } else {
      chrome.detach()
    }
  }

  func render(onlyIfContentChanged: Bool = false) {
    guard isViewLoaded else { return }
    if leaving {
      needsRender = true
      return
    }
    needsRender = false
    let state = source.state
    let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
    if source === SessionSource.live {
      ProjectGroupStore.shared.ensure(userId: state.userId, workspaceId: state.workspaceId, catalog: state.catalog)
    }
    if state.userId.isEmpty {
      chrome.update(nil)
      list.setPlaceholder("")
      list.setRetry(nil)
    } else {
      chrome.update(InboxChrome.Model(
        accountEmail: state.accountEmail,
        workspaces: state.workspaces, selected: state.workspace,
        devices: InboxDevices(catalog: state.catalog, presence: state.presence),
        connection: syncState(state)
      ))
      if term.isEmpty { list.setPlaceholder(listPlaceholder(state)) }
      let unknown = source === SessionSource.live && state.workspace?.resolvedMode == .unknown
      list.setRetry(unknown && term.isEmpty ? { Task { await AuthSession.shared.refreshWorkspaceModes() } } : nil)
    }
    // The guide follows loading / connection too, so it is set before the content-only guard.
    if list.setOnboarding(term.isEmpty && showsOnboarding(state)) {
      LodyScrollEdges.bind(list.scrollView, to: self)
      chrome.attachScrollEdge(list.scrollView)
    }
    // Presence and connection updates still refresh chrome, but cannot change rows.
    // Explicit renders bypass this guard for search results, identities and watermarks.
    if onlyIfContentChanged, let renderedInput,
      renderedInput.userId == state.userId, renderedInput.workspaceId == state.workspaceId {
      let sameRevision = state.catalogRevision != nil && renderedInput.catalogRevision == state.catalogRevision
        && renderedInput.pendingEmpty && state.pendingSessionIds.isEmpty
      if sameRevision || renderedInput.catalog == state.catalog { return }
    }
    renderedInput = (state.userId, state.workspaceId, state.catalogRevision, state.pendingSessionIds.isEmpty, state.catalog)
    if memberScope != state.key {
      memberTask?.cancel()
      memberScope = state.key
      members = [:]
      if source === SessionSource.live, !LodyUIVerify.enabled, !state.key.isEmpty {
        memberTask = Task { [weak self] in
          await WorkspaceMembers.load(userId: state.userId, workspaceId: state.workspaceId) { [weak self] members in
            guard let self, self.source.state.key == state.key else { return }
            self.members = members
            self.render()
          }
        }
      }
    }
    var identities = members
    if let me = AuthSession.shared.snapshot.account?.user, me.id == state.userId {
      identities[me.id] = identities[me.id] ?? WorkspaceMember(id: me.id, name: me.name, image: me.image)
    }
    loadViews(state)
    list.setProjectIndexEnabled(!state.userId.isEmpty && !HomeArchive.shown && term.isEmpty && HomeGrouping.stored == .project)
    guard !state.userId.isEmpty else {
      list.setOwners([:])
      list.setSections([])
      return
    }
    let archived = HomeArchive.shown
    list.setArchivedStyle(archived)
    var catalog = state.catalog.viewed(views, seenFailures: seenFailures)
    // The Archived switch narrows every view, search included, to archived chats.
    if archived { catalog.sessions = catalog.sessions.filter(\.archived) }
    let owners: [String: WorkspaceMember] = HomeScope.stored == .team ? Dictionary(catalog.sessions.map { session in
      (session.id, identities[session.userId ?? ""] ?? WorkspaceMember(id: session.userId ?? "", name: "", image: nil))
    }, uniquingKeysWith: { _, new in new }) : [:]
    list.setOwners(owners)
    list.setPinsGroupLabels(term.isEmpty)
    let layout = statusLayout(state)
    shownLayout = term.isEmpty && !archived ? layout : nil
    list.setStatusHooks(shownLayout == nil ? nil : statusHooks)
    scheduleCountdown(shownLayout)
    guard term.isEmpty else {
      renderSearch(term, state: state, catalog: catalog, archived: archived)
      return
    }
    searchTask?.cancel()
    searchTask = nil
    requested = nil
    if archived {
      setSections(InboxSections.archived(catalog, owner: HomeScope.stored == .mine ? state.userId : nil), for: state)
      return
    }
    // Every size class groups by the view menu's choice (time / project / status).
    let owner = HomeScope.stored == .mine ? state.userId : nil
    let hasEligiblePaHost = catalog.machineIds.contains { catalog.isPaHostEligible($0) }
    let includePaEntry = !state.workspaceId.isEmpty && (catalog.hebi8Pa != nil || hasEligiblePaHost)
    // Layout times are on the server clock, so its rows age and count down against it.
    setSections(InboxSections.home(
      catalog, grouping: HomeGrouping.stored, owner: owner, layout: layout, settledExpanded: settledExpanded,
      now: layout == nil ? LodyRelativeTime.now() : StatusViewActions.now,
      includePaEntry: includePaEntry, ensuringPa: ensuringPa
    ), for: state)
  }

  private func setSections(_ sections: [LodyListSection], for state: SessionListState) {
    let scoped = SessionRows.restrictingCloud(sections, lan: LanInvite.isWorkspace(state.workspaceId))
    list.setSections(StatusViewActions.readOnly(state) ? InboxSections.readOnly(scoped) : scoped)
  }

  // MARK: Status view

  /// The runtime layout for the current scope, with a held drop applied until it reads back.
  private func statusLayout(_ state: SessionListState) -> StatusViewLayout? {
    if let view = state.catalog.statusView {
      // `nowMs` belongs with the instant the catalog arrived, not with this render.
      StatusViewActions.clock.observe(serverNow: view.nowMs, deviceNow: view.receivedAt ?? LodyRelativeTime.now())
    }
    guard let published = state.catalog.statusView?.layout(team: HomeScope.stored == .team, readOnly: StatusViewActions.readOnly(state)) else {
      holds = []
      return nil
    }
    let key = state.key + HomeScope.stored.rawValue
    holds.removeAll { $0.key != key || $0.value.released(by: published) }
    return StatusViewHold.apply(holds.map(\.value), to: published)
  }

  /// Outside the Status grouping only the Pinned area is on screen, so only its rows reorder there.
  private func movable(_ id: String) -> Bool {
    guard HomeGrouping.stored != .status else { return true }
    guard let area = shownLayout?.root(of: id)?.area, case .pinned = area else { return false }
    return true
  }

  private lazy var statusHooks = ChatListStatusHooks(
    menu: { [weak self] id in
      guard let self else { return [] }
      return self.status.menu(id, from: self, reorders: self.movable(id))
    },
    canDrag: { [weak self] id in
      guard let self, self.movable(id), let row = self.shownLayout?.index[id] else { return false }
      return row.tier == .pinned ? row.canPrefer : row.canManage || row.canPrefer
    },
    drop: { [weak self] id, sectionId, beforeId in
      guard let layout = self?.shownLayout, let row = layout.index[id], let area = StatusViewArea(sectionId: sectionId) else { return nil }
      let before = StatusViewPlanning.knownBefore(beforeId, moving: id, in: area, of: layout)
      return StatusViewPlanning.drop(row, into: area, beforeId: before)
    },
    moveDirections: { [weak self] in
      guard let self, let layout = self.shownLayout else { return [:] }
      return StatusViewPlanning.moveDirections(in: layout).filter { self.movable($0.key) }
    },
    step: { [weak self] id, up in
      guard let self, self.movable(id) else { return nil }
      return self.shownLayout.flatMap { StatusViewPlanning.step(id, up: up, in: $0) }
    },
    perform: { [weak self] command in self?.runMove(command) }
  )

  /// Drops, Move to section, Move to top and accessibility moves: the list shows the new order at
  /// once and keeps it until the catalog reads the write back (or the write fails).
  private func runMove(_ command: StatusViewCommand) {
    let state = source.state
    guard let base = state.catalog.statusView?.layout(team: HomeScope.stored == .team, readOnly: StatusViewActions.readOnly(state)),
      var value = StatusViewHold(command, base: base)
    else {
      status.run(command)
      return
    }
    // Dropped where it already was: nothing to write, but the list must settle again.
    guard !value.landed(in: base) else {
      render()
      return
    }
    holdGeneration += 1
    let generation = holdGeneration
    // A newer move of the same row replaces its older hold; other rows keep theirs.
    let key = state.key + HomeScope.stored.rawValue
    holds.removeAll { $0.key != key || $0.value.sessionId == value.sessionId }
    for index in holds.indices {
      value.concurrentMoves.insert(holds[index].value.sessionId)
      holds[index].value.concurrentMoves.insert(value.sessionId)
    }
    holds.append((key, generation, value))
    render()
    Task { [weak self] in
      guard let self else { return }
      let writes = await self.status.perform(command)
      guard let index = self.holds.firstIndex(where: { $0.generation == generation }) else { return }
      // 0 writes: the planner refused the move or it changed nothing, so no read-back will come.
      if let writes, writes > 0 { self.holds[index].value.acknowledged = true } else { self.holds[index].value.failed = true }
      self.render()
      guard (writes ?? 0) > 0 else { return }
      // An accepted write that never moves the published row (another device won the race) must not
      // pin the local order forever.
      try? await Task.sleep(for: .seconds(5))
      guard let late = self.holds.firstIndex(where: { $0.generation == generation }) else { return }
      self.holds[late].value.failed = true
      self.render()
    }
  }

  private func scheduleCountdown(_ layout: StatusViewLayout?) {
    let needed = HomeGrouping.stored == .status && !(layout?.later.isEmpty ?? true)
    guard needed != (countdownTimer != nil) else { return }
    countdownTimer?.invalidate()
    countdownTimer = needed
      ? Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
        MainActor.assumeIsolated { self?.render() }
      }
      : nil
  }

  private func wireChrome() {
    chrome.selectWorkspace = { [weak self] id in self?.selectWorkspace(id) }
    // The application shell owns these presentations so external links can dismiss them.
    chrome.openSettings = { [weak self] in
      LodyShell.shared.openPage("settings", options: ["present": true], from: self?.parent)
    }
    chrome.openDebug = { [weak self] in LodyShell.shared.openPage("debug", from: self?.parent) }
    // While Schedules fills the regular-width detail column, the list's create action adds a schedule.
    chrome.newSession = { [weak self] in
      guard let self else { return }
      if self.chrome.destination == .schedules { HomeController.current?.newSchedule() } else { self.newSession() }
    }
    chrome.selectDestination = { HomeController.current?.selectTab($0) }
    chrome.searchChanged = { [weak self] text in self?.setQuery(text) }
  }

  func setQuery(_ text: String) {
    guard text != query else { return }
    query = text
    render()
  }

  private func renderSearch(_ term: String, state: SessionListState, catalog: SessionCatalog, archived: Bool) {
    let key = SearchKey(userId: state.userId, workspaceId: state.workspaceId, archived: archived, term: term)
    let input = SearchInput(catalog)
    if requested?.key != key || requested?.input != input {
      requestSearch(term, key: key, input: input, state: state, catalog: catalog)
    }
    // Keep the last completed hits for this query visible while a background refresh runs so live
    // catalog ticks never wipe results to the loading placeholder.
    let current = search.flatMap { $0.key == key ? $0 : nil }
    list.setPlaceholder(String(localized: String.LocalizationValue(current == nil ? "search.placeholder.loading" : "search.placeholder.noMatch"), bundle: .lody))
    setSections(InboxSections.search(catalog, hits: current?.hits ?? InboxSearchHits(), query: term), for: state)
  }

  private func requestSearch(_ term: String, key: SearchKey, input: SearchInput, state: SessionListState, catalog: SessionCatalog) {
    requested = (key, input)
    searchTask?.cancel()
    guard !state.workspaceId.isEmpty else { return }
    let (user, workspace) = (state.userId, state.workspaceId)
    let debounce = searchDebounce
    let runner = runSearch
    searchTask = Task { [weak self] in
      if debounce > .zero { try? await Task.sleep(for: debounce) }
      guard !Task.isCancelled else { return }
      let result: Result<InboxSearchHits, Error>
      do { result = .success(try await runner(user, workspace, term)) }
      catch { result = .failure(error) }
      guard let self, !Task.isCancelled, self.requested?.key == key, self.requested?.input == input else { return }
      let previous = self.search
      let hits: InboxSearchHits
      switch result {
      case .success(let value):
        hits = value
      case .failure:
        LodyToastOverlay.shared.show(message: String(localized: "search.toast.failed", bundle: .lody), kind: .error)
        hits = InboxSections.match(catalog, keyword: term)
      }
      self.search = (key, input, hits)
      if previous?.key != key || previous?.hits != hits { self.render() }
    }
  }

  private nonisolated static func localSearch(userId: String, workspaceId: String, query: String) async throws -> InboxSearchHits {
    try await withCheckedThrowingContinuation { done in
      LocalStore.queue.async {
        done.resume(with: Result {
          Self.hits(try LocalStore.shared.searchInbox(userID: userId, workspaceID: workspaceId, query: query))
        })
      }
    }
  }

  private nonisolated static func hits(_ raw: [String: Any]) -> InboxSearchHits {
    let sessions = (raw["sessions"] as? [[String: Any]] ?? []).compactMap { item -> (id: String, snippet: String?)? in
      guard let id = item["id"] as? String else { return nil }
      return (id, item["snippet"] as? String)
    }.sorted { $0.id < $1.id }
    return InboxSearchHits(projectIds: raw["projectIds"] as? [String] ?? [], sessions: sessions)
  }

  private func syncState(_ state: SessionListState) -> HomeSyncState {
    if !state.connected { return .connecting }
    return state.loading ? .syncing : .live
  }

  /// Web mobile Home's first-run guide: a signed-in plaintext workspace, outside Archived,
  /// with neither a computer nor a conversation. Like web it waits only for the first
  /// loaded, connected catalog of that account/workspace; a later foreground resync or
  /// reconnect keeps it until a computer or conversation appears. Search is excluded by the caller.
  private func showsOnboarding(_ state: SessionListState) -> Bool {
    let empty = state.catalog.machineIds.isEmpty && state.catalog.sessions.isEmpty
    if !empty || state.key.isEmpty {
      onboardingSettledKey = nil
    } else if !state.loading, state.connected {
      onboardingSettledKey = state.key
    }
    guard empty, !state.userId.isEmpty, !HomeArchive.shown, state.workspace?.resolvedMode == .plaintext else { return false }
    return onboardingSettledKey == state.key
  }

  private func listPlaceholder(_ state: SessionListState) -> String {
    if source === SessionSource.live, let workspace = AuthSession.shared.snapshot.account?.workspaces.first(where: { $0.id == state.workspaceId }) {
      switch workspace.resolvedMode {
      case .e2ee: return String(localized: "workspace.e2ee.unsupported", bundle: .lody)
      case .unknown: return String(localized: "workspace.mode.unknown", bundle: .lody)
      case .plaintext: break
      }
    }
    if state.loading { return String(localized: "sessions.placeholder.loading", bundle: .lody) }
    if !state.connected { return String(localized: "sessions.placeholder.offline", bundle: .lody) }
    let empty = HomeArchive.shown ? "home.archived.empty" : "sessions.placeholder.empty"
    return String(localized: String.LocalizationValue(empty), bundle: .lody)
  }

  private func loadViews(_ state: SessionListState) {
    if state.key != viewsKey {
      viewsKey = state.key
      views = [:]
      seenFailures = [:]
    }
    viewsLoad += 1
    let load = viewsLoad
    Task { [weak self] in
      let next = await SessionSource.views(userId: state.userId, workspaceId: state.workspaceId)
      let nextFailures = await SessionSource.seenFailures(userId: state.userId, workspaceId: state.workspaceId)
      guard let self, self.viewsLoad == load, next != self.views || nextFailures != self.seenFailures else { return }
      self.views = next
      self.seenFailures = nextFailures
      self.render()
    }
  }

  private func event(_ name: String, _ body: [String: Any]) {
    guard let id = body["id"] as? String else { return }
    switch name {
    case "rowPress":
      if InboxSections.isHebi8PaRow(id) {
        openHebi8Pa(rowId: id)
        DispatchQueue.main.async { [weak self] in
          guard let self, !self.leaving else { return }
          self.list.clearSelection()
        }
        return
      }
      if consume(id) { return }
      let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
      actions.open(id, findQuery: term.isEmpty ? nil : term, from: self)
      // A row stays selected only while its page covers the list; split columns and refusals clear it.
      DispatchQueue.main.async { [weak self] in
        guard let self, !self.leaving else { return }
        self.list.clearSelection()
      }
    case "rowAction":
      guard let action = body["actionId"] as? String else { return }
      if status.perform(action, row: id, from: self) { return }
      actions.perform(action, row: id, from: self)
    case "sectionAction":
      guard let action = body["actionId"] as? String else { return }
      status.performSection(action, section: id, from: self)
    default:
      break
    }
  }

  private func openHebi8Pa(rowId: String) {
    let state = source.state
    if let paSessionId = InboxSections.hebi8PaSessionId(ofRow: rowId),
      state.catalog.session(paSessionId) != nil
    {
      actions.open(paSessionId, from: self)
      return
    }
    guard !ensuringPa, !state.workspaceId.isEmpty else { return }
    let workspaceId = state.workspaceId
    ensuringPa = true
    render()
    Task { [weak self] in
      defer {
        self?.ensuringPa = false
        self?.render()
      }
      do {
        let result = try await PaService.live.ensure(RuntimeContract.PaEnsureParams())
        guard let self, self.source.state.workspaceId == workspaceId else { return }
        if self.source.state.catalog.session(result.paSessionId) != nil {
          self.actions.open(result.paSessionId, from: self)
          return
        }
        let payload: [String: Any] = [
          "id": result.paSessionId,
          "machineId": result.hostMachineId,
          "title": result.setting.displayName,
          "status": "idle",
          "archived": false,
          "pinned": false,
          "projectId": "\(result.hostMachineId):unassigned",
          "createdAt": "",
        ]
        if let data = try? JSONSerialization.data(withJSONObject: payload),
          let raw = String(data: data, encoding: .utf8)
        {
          LodyShell.shared.sessionIntent("open", ["workspaceId": workspaceId, "session": raw])
        }
      } catch {
        LodyToastOverlay.shared.show(
          message: String(localized: "pa.ensure.failed", bundle: .lody),
          kind: .error
        )
      }
    }
  }

  private func consume(_ id: String) -> Bool {
    // The Chats pseudo-project and the "hidden in this view" lines have no page of their own.
    if id.hasPrefix(InboxSections.hiddenRowPrefix) { return true }
    guard id == InboxSections.settledMoreId else { return InboxSections.isChatRow(id) }
    settledExpanded.toggle()
    render()
    return true
  }

  private func selectWorkspace(_ id: String) {
    guard NativeHomeFixture.active else {
      CatalogSession.shared.selectWorkspace(id)
      return
    }
    Task { try? await NativeHomeFixture.request("selectWorkspace", ["workspaceId": id]) }
  }

  /// Regular width: which Home destination the detail column shows (the bottom bar's selection).
  func setDestination(_ tab: HomeTab) { chrome.destination = tab }

  func newSession() {
    let state = source.state
    guard let workspace = state.workspace, !state.userId.isEmpty else {
      LodyToastOverlay.shared.show(message: String(localized: "tabs.toast.signInFirst", bundle: .lody), kind: .neutral)
      return
    }
    switch workspace.resolvedMode {
    case .plaintext:
      SessionActions.create(["workspaceId": state.workspaceId, "zoomSourceLabel": String(localized: "tabs.newSession", bundle: .lody)])
    case .e2ee:
      LodyToastOverlay.shared.show(message: String(localized: "workspace.e2ee.unsupported", bundle: .lody), kind: .error)
    case .unknown:
      if source === SessionSource.live { Task { await AuthSession.shared.refreshWorkspaceModes() } }
      LodyToastOverlay.shared.show(message: String(localized: "workspace.mode.unknown", bundle: .lody), kind: .neutral)
    }
  }
}
