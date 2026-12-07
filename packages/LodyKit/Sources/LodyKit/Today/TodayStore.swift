import Foundation
import LodyCore
import UIKit

/// Application-wide coordinator for Today entry points, deep links, and add-to-Today.
@MainActor
final class TodayCoordinator {
  static let shared = TodayCoordinator()

  func openStream(
    workspaceId: String,
    accountUserId: String,
    ownerUserId: String,
    anchorDate: String?,
    source: SessionSource = .live,
    service: TodayService = .live,
    from presenter: UIViewController?
  ) {
    let store = TodayStore(
      workspaceId: workspaceId,
      accountUserId: accountUserId,
      ownerUserId: ownerUserId,
      anchorDate: anchorDate ?? TodayDateHelper.localToday(),
      source: source,
      service: service
    )
    let controller = TodayStreamController(store: store)
    if let presenter {
      LodyShell.shared.pushNative(controller, title: String(localized: "today.title", bundle: .lody), from: presenter)
    } else {
      LodyShell.shared.pushRootNative(controller, title: String(localized: "today.title", bundle: .lody))
    }
  }

  func openDeepLink(workspaceId: String, ownerUserId: String, date: String) {
    let state = SessionSource.live.state
    guard !state.userId.isEmpty else { return }
    if state.workspaceId != workspaceId {
      guard state.workspaces.contains(where: { $0.id == workspaceId }) else { return }
      CatalogSession.shared.selectWorkspace(workspaceId)
    }
    if HomeController.current != nil {
      LodyShell.shared.openTodayFromExternal(ownerUserId: ownerUserId, anchorDate: date)
    } else {
      openStream(workspaceId: workspaceId, accountUserId: state.userId, ownerUserId: ownerUserId, anchorDate: date, from: nil)
    }
  }

  func appendSessionToToday(
    sessionId: String,
    workspaceId: String,
    accountUserId: String,
    source: SessionSource = .live,
    service: TodayService = .live,
    from presenter: UIViewController?
  ) {
    guard service.workspaceMode(workspaceId) == .plaintext else {
      LodyToastOverlay.shared.show(message: String(localized: "today.e2ee.blockedToast", bundle: .lody), kind: .warning)
      return
    }
    let today = TodayDateHelper.localToday()
    let generation = LocalStore.shared.generation
    Task { @MainActor [weak presenter] in
      do {
        let cached = await service.readLocalSnapshot(accountUserId, workspaceId, accountUserId, today)
        let result = try await service.appendSession(workspaceId, accountUserId, today, sessionId, cached)
        if let snapshot = result.snapshotBase64 {
          service.writeLocalSnapshot(snapshot, accountUserId, workspaceId, accountUserId, today, generation)
        }
        LodyToastOverlay.shared.show(
          message: String(localized: "today.toast.addedToToday", bundle: .lody),
          kind: .neutral,
          actionTitle: String(localized: "today.toast.open", bundle: .lody)
        ) { [weak presenter] in
          if (presenter == nil || presenter is InboxController), let home = HomeController.current {
            home.openToday(ownerUserId: accountUserId, anchorDate: today)
          } else {
            self.openStream(
              workspaceId: workspaceId,
              accountUserId: accountUserId,
              ownerUserId: accountUserId,
              anchorDate: today,
              source: source,
              service: service,
              from: presenter
            )
          }
        }
      } catch {
        LodyToastOverlay.shared.show(message: String(localized: "today.toast.addFailed", bundle: .lody), kind: .error)
      }
    }
  }
}

/// Manages Today pages, paginated lazy loading/release, local snapshot caching, member switching, and live runtime updates.
@MainActor
final class TodayStore {
  struct Change: Equatable {
    var changedDates: Set<String> = []
    var structureChanged = false
    var sessionsChanged = false

    static let structure = Change(structureChanged: true)
    static let sessions = Change(sessionsChanged: true)

    mutating func merge(_ other: Change) {
      changedDates.formUnion(other.changedDates)
      structureChanged = structureChanged || other.structureChanged
      sessionsChanged = sessionsChanged || other.sessionsChanged
    }

    var isEmpty: Bool {
      changedDates.isEmpty && !structureChanged && !sessionsChanged
    }
  }

  let workspaceId: String
  let accountUserId: String
  let source: SessionSource
  let service: TodayService
  let storeGeneration: Int

  private(set) var ownerUserId: String
  private(set) var anchorDate: String
  private(set) var localToday: String
  private(set) var registeredDates: Set<String> = []
  private(set) var streamDates: [String] = []
  private(set) var pages: [String: TodayPageModel] = [:]
  private(set) var members: [String: WorkspaceMember] = [:]
  private(set) var isPlaintext: Bool
  private(set) var pinnedDates: Set<String> = []
  private(set) var sessionSnapshot: TodaySessionSnapshot
  private(set) var sessionSnapshotVersion: Int = 0

  var onChange: ((Change) -> Void)?
  var onFocusIntent: ((String, TodayFocusTarget) -> Void)?
  var onDayRollover: ((String) -> Void)?

  private var rowsByDate: [String: [String: TodayNodeRow]] = [:]
  private var allCandidateDates: [String] = []
  private var streamLimit: Int
  private var linkedDates: Set<String> = []
  private var movingDates: Set<String> = []
  private var openDates: Set<String> = []
  private var failedDates: Set<String> = []
  private var pendingLoadDates: [String] = []
  private var inFlightLoads: [String: Task<Void, Never>] = [:]
  private var loadGeneration: Int = 0
  private var observers: [NSObjectProtocol] = []
  private var membersTask: Task<Void, Never>?

  private let initialStreamLimit = 3
  private let streamPageStep = 3
  private let maxRetainedPages = 8
  private let maxConcurrentLoads = 2

  var isViewingOtherMember: Bool { ownerUserId != accountUserId }
  var isAnchoredAtToday: Bool { anchorDate == localToday }
  var hasMoreDates: Bool { streamDates.count < allCandidateDates.count }
  var hasUnsettledStreamDates: Bool {
    streamDates.contains { !openDates.contains($0) && !failedDates.contains($0) }
  }

  init(
    workspaceId: String,
    accountUserId: String,
    ownerUserId: String,
    anchorDate: String,
    source: SessionSource = .live,
    service: TodayService = .live
  ) {
    self.workspaceId = workspaceId
    self.accountUserId = accountUserId
    self.ownerUserId = ownerUserId
    self.localToday = TodayDateHelper.localToday()
    self.anchorDate = anchorDate
    self.source = source
    self.service = service
    self.storeGeneration = LocalStore.shared.generation
    self.isPlaintext = service.workspaceMode(workspaceId) == .plaintext
    self.streamLimit = initialStreamLimit
    self.sessionSnapshot = TodaySessionSnapshot(source: source)
    installObservers()
  }

  isolated deinit {
    membersTask?.cancel()
    for task in inFlightLoads.values { task.cancel() }
    observers.forEach(NotificationCenter.default.removeObserver)
  }

  func row(date: String, nodeId: String) -> TodayNodeRow? {
    rowsByDate[date]?[nodeId]
  }

  func start() {
    isPlaintext = service.workspaceMode(workspaceId) == .plaintext
    guard isPlaintext else {
      onChange?(.structure)
      return
    }
    failedDates.removeAll()
    loadMembers()
    rebuildStreamDates()
    Task { @MainActor [weak self] in
      await self?.refreshDatesAndOpenInitial()
    }
  }

  func dispose() {
    loadGeneration += 1
    membersTask?.cancel()
    for task in inFlightLoads.values { task.cancel() }
    inFlightLoads.removeAll()
    pendingLoadDates.removeAll()
    for date in openDates {
      service.closePage(workspaceId, ownerUserId, date)
    }
    linkedDates.removeAll()
    movingDates.removeAll()
    openDates.removeAll()
    failedDates.removeAll()
  }

  func pinDate(_ date: String, pinned: Bool) {
    if pinned { pinnedDates.insert(date) }
    else { pinnedDates.remove(date) }
  }

  func switchOwner(to nextOwnerUserId: String) {
    guard nextOwnerUserId != ownerUserId else { return }
    loadGeneration += 1
    for task in inFlightLoads.values { task.cancel() }
    inFlightLoads.removeAll()
    pendingLoadDates.removeAll()
    for date in openDates {
      service.closePage(workspaceId, ownerUserId, date)
    }
    linkedDates.removeAll()
    movingDates.removeAll()
    openDates.removeAll()
    failedDates.removeAll()
    pages.removeAll()
    rowsByDate.removeAll()
    registeredDates.removeAll()
    ownerUserId = nextOwnerUserId
    anchorDate = TodayDateHelper.localToday()
    localToday = anchorDate
    streamLimit = initialStreamLimit
    rebuildStreamDates()
    onChange?(.structure)
    Task { @MainActor [weak self] in
      await self?.refreshDatesAndOpenInitial()
    }
  }

  func jumpToDate(_ date: String) {
    guard AppLink.validTodayDate(date) != nil else { return }
    anchorDate = date
    streamLimit = initialStreamLimit
    failedDates.removeAll()
    pendingLoadDates.removeAll()
    rebuildStreamDates()
    let activeSet = Set(streamDates)
    for open in openDates where !activeSet.contains(open) && !pinnedDates.contains(open) && !linkedDates.contains(open) && !movingDates.contains(open) {
      service.closePage(workspaceId, ownerUserId, open)
      openDates.remove(open)
      pages.removeValue(forKey: open)
      rowsByDate.removeValue(forKey: open)
    }
    onChange?(.structure)
    enqueueLoads(Array(streamDates.prefix(initialStreamLimit)), prioritize: true)
  }

  func backToToday() {
    localToday = TodayDateHelper.localToday()
    jumpToDate(localToday)
  }

  func ownerDisplayName() -> String {
    if let member = members[ownerUserId], !member.name.isEmpty {
      return member.name
    }
    if ownerUserId == accountUserId, let me = AuthSession.shared.snapshot.account?.user, !me.name.isEmpty {
      return me.name
    }
    return ownerUserId
  }

  func memberName(for userId: String) -> String? {
    if let member = members[userId], !member.name.isEmpty { return member.name }
    if userId == accountUserId, let me = AuthSession.shared.snapshot.account?.user, !me.name.isEmpty {
      return me.name
    }
    return nil
  }

  func orderedMembers() -> [WorkspaceMember] {
    var list = Array(members.values)
    if !list.contains(where: { $0.id == accountUserId }),
       let me = AuthSession.shared.snapshot.account?.user, me.id == accountUserId {
      list.insert(WorkspaceMember(id: me.id, name: me.name, image: me.image), at: 0)
    }
    return list.sorted { lhs, rhs in
      if lhs.id == accountUserId { return true }
      if rhs.id == accountUserId { return false }
      return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
    }
  }

  func ensureDateLoaded(_ date: String) {
    guard isPlaintext, !openDates.contains(date) else { return }
    failedDates.remove(date)
    enqueueLoads([date], prioritize: true)
  }

  /// Lazily extends the paginated stream, loads nearby dates with bounded concurrency,
  /// and releases distant runtime docs (never releasing pinned/linked/moving dates).
  func updateVisibleWindow(visibleDates: Set<String>) {
    guard isPlaintext, !visibleDates.isEmpty else { return }
    let indices = visibleDates.compactMap { streamDates.firstIndex(of: $0) }
    guard let minIdx = indices.min(), let maxIdx = indices.max() else { return }

    // Only extend the stream once currently materialized dates have settled, preventing empty-header collapse
    // from pulling dozens of days onto screen during initial load.
    if hasMoreDates, !hasUnsettledStreamDates, maxIdx >= max(0, streamDates.count - 2) {
      let previousCount = streamDates.count
      streamLimit = min(allCandidateDates.count, streamLimit + streamPageStep)
      rebuildStreamDates()
      if streamDates.count > previousCount {
        let newlyRevealed = Array(streamDates[previousCount..<streamDates.count])
        onChange?(.structure)
        enqueueLoads(newlyRevealed)
      }
    }

    let loadStart = max(0, minIdx - 1)
    let loadEnd = min(streamDates.count - 1, maxIdx + 1)
    if loadStart <= loadEnd {
      let toLoad = (loadStart...loadEnd).map { streamDates[$0] }.filter {
        !openDates.contains($0) && !failedDates.contains($0)
      }
      if !toLoad.isEmpty {
        enqueueLoads(toLoad)
      }
    }

    let keepStart = max(0, minIdx - 2)
    let keepEnd = min(streamDates.count - 1, maxIdx + 2)
    let keepSet = Set((keepStart...keepEnd).map { streamDates[$0] })

    if openDates.count > maxRetainedPages {
      pendingLoadDates.removeAll { !keepSet.contains($0) && $0 != anchorDate && !pinnedDates.contains($0) }
      for date in openDates where date != anchorDate && !keepSet.contains(date) && !pinnedDates.contains(date) && !linkedDates.contains(date) && !movingDates.contains(date) {
        service.closePage(workspaceId, ownerUserId, date)
        openDates.remove(date)
      }
    }

    if pages.count > maxRetainedPages {
      var evictedBelowViewport = false
      for date in Array(pages.keys) where date != anchorDate && !openDates.contains(date) && !keepSet.contains(date) && !pinnedDates.contains(date) && !linkedDates.contains(date) && !movingDates.contains(date) {
        let index = streamDates.firstIndex(of: date)
        if index == nil || index! > keepEnd {
          pages.removeValue(forKey: date)
          rowsByDate.removeValue(forKey: date)
          evictedBelowViewport = true
        }
      }
      if evictedBelowViewport {
        streamLimit = max(initialStreamLimit, keepEnd + 1)
        rebuildStreamDates()
        onChange?(.structure)
      }
    }
  }

  func runCommand(date: String, command: RuntimeContract.TodayCommand) async -> TodayPageModel? {
    await commandOutcome(date: date, command: command)?.page
  }

  private func commandOutcome(date: String, command: RuntimeContract.TodayCommand, notifyFocus: Bool = true) async -> (changed: Bool, page: TodayPageModel, otherPage: TodayPageModel?)? {
    guard isPlaintext else { return nil }
    if !openDates.contains(date) {
      await ensureLoadedNow(dates: [date])
    }
    let owner = ownerUserId
    do {
      let result = try await service.runCommand(workspaceId, owner, date, command)
      guard owner == ownerUserId, openDates.contains(date) else { return nil }
      if let other = result.otherPage {
        linkedDates = [date, other.date]
        applyPageUpdate(result.page, notifyFocus: false)
        applyPageUpdate(other, notifyFocus: false)
        if notifyFocus, let focus = other.focusIntent ?? result.page.focusIntent {
          let destination = other.focusIntent == nil ? date : other.date
          onFocusIntent?(destination, focus)
        }
      } else {
        applyPageUpdate(result.page, notifyFocus: notifyFocus)
      }
      return result
    } catch {
      return nil
    }
  }

  func moveAcross(date: String, targetDate: String, ids: [String], parentId: String? = nil, index: Int? = nil, within: String? = nil, sourceRows: [TodayNodeRow]? = nil) async -> TodayPageModel? {
    guard date != targetDate, movingDates.isEmpty else { return nil }
    let owner = ownerUserId
    let selected = Set(ids)
    let rows = sourceRows ?? pages[date]?.visible ?? []
    let parents = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
    let roots = rows.filter { row in
      guard row.id != within, selected.contains(row.id) else { return false }
      var parent = row.parentId
      while let id = parent {
        if selected.contains(id), id != within { return false }
        parent = parents[id]?.parentId
      }
      return true
    }.map(\.id)
    guard !roots.isEmpty else { return nil }
    movingDates = [date, targetDate]
    defer { if owner == ownerUserId { movingDates.removeAll() } }
    await ensureLoadedNow(dates: [targetDate])
    guard owner == ownerUserId, openDates.contains(date), openDates.contains(targetDate) else { return nil }
    let outcome = await commandOutcome(date: date, command: .moveAcross(.init(ids: roots, targetDate: targetDate, parentId: parentId, index: index, within: within)), notifyFocus: false)
    return outcome?.otherPage
  }

  func getSubtree(date: String, rootId: String) async -> TodaySubtreeModel? {
    guard isPlaintext else { return nil }
    if !openDates.contains(date) {
      await ensureLoadedNow(dates: [date])
    }
    return try? await service.getSubtree(workspaceId, ownerUserId, date, rootId)
  }

  func extract(date: String, ids: [String], includeAncestors: Bool = false) async -> TodayExtractOutput? {
    guard isPlaintext else { return nil }
    if !openDates.contains(date) {
      await ensureLoadedNow(dates: [date])
    }
    return try? await service.extract(workspaceId, ownerUserId, date, ids, includeAncestors)
  }

  private func refreshDatesAndOpenInitial() async {
    let targetOwner = ownerUserId
    let generation = loadGeneration
    let localDates = await service.listLocalDates(accountUserId, workspaceId, targetOwner)
    let remoteDates = (try? await service.listDates(workspaceId, targetOwner)) ?? []
    guard ownerUserId == targetOwner, loadGeneration == generation else { return }
    registeredDates = Set(localDates).union(remoteDates)
    rebuildStreamDates()
    onChange?(.structure)
    enqueueLoads(Array(streamDates.prefix(initialStreamLimit)), prioritize: true)
  }

  private func enqueueLoads(_ dates: [String], prioritize: Bool = false) {
    guard isPlaintext else { return }
    var additions: [String] = []
    for date in dates {
      guard !openDates.contains(date), inFlightLoads[date] == nil else { continue }
      if let existingIdx = pendingLoadDates.firstIndex(of: date) {
        if prioritize {
          pendingLoadDates.remove(at: existingIdx)
          additions.append(date)
        }
        continue
      }
      if !additions.contains(date) {
        additions.append(date)
      }
    }
    if prioritize {
      pendingLoadDates.insert(contentsOf: additions, at: 0)
    } else {
      pendingLoadDates.append(contentsOf: additions)
    }
    drainLoadQueue()
  }

  private func drainLoadQueue() {
    guard isPlaintext else { return }
    while inFlightLoads.count < maxConcurrentLoads, !pendingLoadDates.isEmpty {
      let date = pendingLoadDates.removeFirst()
      guard !openDates.contains(date), inFlightLoads[date] == nil else { continue }
      startLoadTask(for: date)
    }
  }

  @discardableResult
  private func startLoadTask(for date: String) -> Task<Void, Never> {
    if let existing = inFlightLoads[date] {
      return existing
    }
    let targetOwner = ownerUserId
    let generation = loadGeneration
    let task = Task { @MainActor [weak self] in
      guard let self else { return }
      let cached = await self.service.readLocalSnapshot(self.accountUserId, self.workspaceId, targetOwner, date)
      guard !Task.isCancelled, self.ownerUserId == targetOwner, self.loadGeneration == generation else {
        if self.loadGeneration == generation {
          self.inFlightLoads.removeValue(forKey: date)
          self.drainLoadQueue()
        }
        return
      }
      do {
        let model = try await self.service.openPage(self.workspaceId, targetOwner, date, cached)
        if self.loadGeneration == generation {
          self.inFlightLoads.removeValue(forKey: date)
        }
        guard !Task.isCancelled, self.ownerUserId == targetOwner, self.loadGeneration == generation else {
          self.service.closePage(self.workspaceId, targetOwner, date)
          return
        }
        self.failedDates.remove(date)
        self.openDates.insert(date)
        self.applyPageUpdate(model, notifyFocus: false)
      } catch {
        if self.loadGeneration == generation {
          self.inFlightLoads.removeValue(forKey: date)
          self.failedDates.insert(date)
        }
      }
      if self.loadGeneration == generation {
        self.drainLoadQueue()
      }
    }
    inFlightLoads[date] = task
    return task
  }

  private func ensureLoadedNow(dates: [String]) async {
    let targetOwner = ownerUserId
    let generation = loadGeneration
    for date in dates {
      guard ownerUserId == targetOwner, loadGeneration == generation else { return }
      if openDates.contains(date) { continue }
      failedDates.remove(date)
      pendingLoadDates.removeAll { $0 == date }
      let task = startLoadTask(for: date)
      await task.value
    }
  }

  private func applyPageUpdate(_ page: TodayPageModel, notifyFocus: Bool) {
    guard page.workspaceId == workspaceId, page.userId == ownerUserId else { return }
    if let snapshot = page.snapshotBase64, !snapshot.isEmpty {
      service.writeLocalSnapshot(snapshot, accountUserId, workspaceId, ownerUserId, page.date, storeGeneration)
    }

    // Never retain multi-MB snapshotBase64 strings in Swift memory after scheduling SQLite persistence.
    var stored = page
    stored.snapshotBase64 = nil
    stored.focusIntent = nil

    let previous = pages[page.date]
    let contentChanged = previous == nil
      || previous?.visible != stored.visible
      || previous?.isEmpty != stored.isEmpty
      || previous?.canUndo != stored.canUndo
      || previous?.canRedo != stored.canRedo
      || previous?.syncState != stored.syncState

    pages[page.date] = stored
    if previous == nil || previous?.visible != stored.visible {
      var index: [String: TodayNodeRow] = [:]
      index.reserveCapacity(stored.visible.count)
      for row in stored.visible {
        index[row.id] = row
      }
      rowsByDate[page.date] = index
    }

    var structureChanged = false
    if !stored.isEmpty, registeredDates.insert(page.date).inserted {
      structureChanged = true
    }
    if previous?.isEmpty != stored.isEmpty || previous?.syncState != stored.syncState {
      let oldStream = streamDates
      rebuildStreamDates()
      if oldStream != streamDates {
        structureChanged = true
      }
    }

    if contentChanged || structureChanged {
      onChange?(Change(changedDates: [page.date], structureChanged: structureChanged))
    }
    if notifyFocus, let intent = page.focusIntent {
      onFocusIntent?(page.date, intent)
    }
  }

  /// Builds the vertical date stream: anchorDate on top, followed by earlier non-empty registered dates
  /// paginated up to `streamLimit` so initial open never floods the collection view with empty headers.
  private func rebuildStreamDates() {
    var result: [String] = [anchorDate]
    let candidates = registeredDates
      .filter { $0 < anchorDate }
      .sorted(by: >)
    for date in candidates {
      // Skip registered dates that have been loaded and found to be empty (spec: don't show emptied dates, don't delete doc).
      if let page = pages[date], page.isEmpty, page.syncState == .live {
        continue
      }
      result.append(date)
    }
    allCandidateDates = result
    streamDates = Array(result.prefix(max(initialStreamLimit, streamLimit)))
  }

  private func loadMembers() {
    membersTask?.cancel()
    guard source === SessionSource.live, !LodyUIVerify.enabled else { return }
    membersTask = Task { @MainActor [weak self] in
      guard let self else { return }
      await WorkspaceMembers.load(userId: self.accountUserId, workspaceId: self.workspaceId) { [weak self] loaded in
        guard let self else { return }
        if self.members != loaded {
          self.members = loaded
          self.onChange?(Change(structureChanged: true, sessionsChanged: true))
        }
      }
    }
  }

  private func installObservers() {
    observers.append(NotificationCenter.default.addObserver(forName: .lodyTodayPageUpdated, object: nil, queue: .main) { [weak self] note in
      guard let payload = note.object as? RuntimeContract.TodayPageSnapshotPayload else { return }
      MainActor.assumeIsolated {
        self?.applyPageUpdate(TodayPageModel(payload), notifyFocus: payload.focusIntent != nil)
      }
    })
    observers.append(NotificationCenter.default.addObserver(forName: .lodyTodayDatesChanged, object: nil, queue: .main) { [weak self] note in
      guard let payload = note.object as? RuntimeContract.TodayDatesChangedEvent else { return }
      MainActor.assumeIsolated {
        guard let self, payload.workspaceId == self.workspaceId, payload.userId == self.ownerUserId else { return }
        let before = self.registeredDates
        self.registeredDates.formUnion(payload.dates)
        guard self.registeredDates != before else { return }
        self.failedDates.removeAll()
        let oldStream = self.streamDates
        self.rebuildStreamDates()
        if oldStream != self.streamDates {
          self.onChange?(.structure)
        }
      }
    })
    observers.append(NotificationCenter.default.addObserver(forName: .NSCalendarDayChanged, object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self else { return }
        let nextToday = TodayDateHelper.localToday()
        guard nextToday != self.localToday else { return }
        let wasAtToday = self.anchorDate == self.localToday
        self.localToday = nextToday
        if wasAtToday {
          self.anchorDate = nextToday
          self.rebuildStreamDates()
          self.onChange?(.structure)
          self.onDayRollover?(nextToday)
          self.ensureDateLoaded(nextToday)
        }
      }
    })
    observers.append(NotificationCenter.default.addObserver(forName: .lodyWorkspaceEncryptionObserved, object: nil, queue: .main) { [weak self] note in
      let observedWorkspaceId = note.object as? String
      MainActor.assumeIsolated {
        guard let self, observedWorkspaceId == self.workspaceId else { return }
        self.isPlaintext = false
        self.dispose()
        self.onChange?(.structure)
      }
    })
    for name in source.changes {
      observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated {
          guard let self else { return }
          self.sessionSnapshot = TodaySessionSnapshot(source: self.source)
          self.sessionSnapshotVersion += 1
          self.failedDates.removeAll()
          self.onChange?(.sessions)
        }
      })
    }
  }
}
