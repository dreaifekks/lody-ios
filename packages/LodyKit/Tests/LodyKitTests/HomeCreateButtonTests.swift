import Foundation
import UIKit
import XCTest
@testable import LodyKit

@MainActor
final class HomeCreateButtonTests: XCTestCase {
  private static func descendants(_ view: UIView) -> [UIView] {
    [view] + view.subviews.flatMap(descendants)
  }

  private func makeWindow(size: CGSize) -> UIWindow {
    let window = UIWindow(frame: CGRect(origin: .zero, size: size))
    window.makeKeyAndVisible()
    return window
  }

  private func compactCreateButton(in controller: UIViewController) -> UIButton? {
    Self.descendants(controller.view).compactMap { $0 as? UIButton }.first {
      $0.accessibilityIdentifier == "home-new-session"
    }
  }

  private func padCreateButton(in view: UIView) -> UIButton? {
    Self.descendants(view).compactMap { $0 as? UIButton }.first {
      $0.accessibilityIdentifier == "home-create"
    }
  }

  private func latestToastMessage() -> String? {
    guard let window = LodyToastOverlay.shared.hostedWindow else { return nil }
    return Self.descendants(window).compactMap { $0 as? LodyToastPillView }.last?.message
  }

  func testCompactCreateButtonStaysEnabledAcrossAllWorkspaceAndConnectionStates() throws {
    let suffix = UUID().uuidString
    let unknownID = "verify-unknown-\(suffix)"
    let e2eeID = "verify-e2ee-\(suffix)"
    let plainID = "verify-plain-\(suffix)"
    try WorkspaceModePins.shared.observe(plainID, mode: .plaintext)

    let unknownWorkspace = AuthWorkspace(id: unknownID, name: "Unknown", slug: nil, image: nil)
    let e2eeWorkspace = AuthWorkspace(id: e2eeID, name: "Encrypted", slug: nil, image: nil, contentMode: .e2ee)
    let plainWorkspace = AuthWorkspace(id: plainID, name: "Plain", slug: nil, image: nil, contentMode: .plaintext)

    let changed = Notification.Name("HomeCreateButtonTests.\(suffix)")
    var state = SessionListState()
    let source = SessionSource(
      changes: [changed],
      read: { state },
      write: { _, _, _ in }
    )

    let window = makeWindow(size: CGSize(width: 393, height: 852))
    let home = HomeController(source: source)
    LodyShell.shared.start(in: window, content: home)
    window.layoutIfNeeded()

    // On iOS < 27 the create action is the floating UIButton; on iOS 27+ it is the prominent UITab.
    func assertCreateEnabled(_ context: String) {
      if #available(iOS 27.0, *) {
        if let tabController = Self.findTabBarController(in: home) {
          let createTab = tabController.tab(forIdentifier: "home-new-session")
          XCTAssertEqual(createTab?.isEnabled, true, "iOS 27 create tab must stay enabled: \(context)")
        } else {
          XCTFail("Missing HomeTabsController: \(context)")
        }
      } else {
        guard let button = compactCreateButton(in: home) else {
          XCTFail("Missing floating create button: \(context)")
          return
        }
        XCTAssertTrue(button.isEnabled, "Floating create button must stay enabled (not gray): \(context)")
      }
    }

    // 1. Cold start / pre-hydration: signed out / workspace nil.
    assertCreateEnabled("cold launch before auth hydration (workspace == nil)")

    // 2. Signed in, workspace mode .unknown (offline/timeout/uncached describe).
    state = SessionListState(
      userId: "user-1",
      accountEmail: "tester@example.test",
      workspaceId: unknownID,
      loading: true,
      connected: false,
      presence: .unknown,
      workspaces: [unknownWorkspace, e2eeWorkspace, plainWorkspace]
    )
    NotificationCenter.default.post(name: changed, object: nil)
    window.layoutIfNeeded()
    assertCreateEnabled("unknown workspace encryption mode")

    // 3. Signed in, encrypted workspace (.e2ee).
    state.workspaceId = e2eeID
    state.loading = false
    state.connected = false
    NotificationCenter.default.post(name: changed, object: nil)
    window.layoutIfNeeded()
    assertCreateEnabled("e2ee workspace")

    // 4. Plaintext workspace while syncing, offline, and with no online machines.
    state.workspaceId = plainID
    state.loading = true
    state.connected = false
    state.presence = SettingsMachinePresence(state: "live", onlineMachineIds: [])
    NotificationCenter.default.post(name: changed, object: nil)
    window.layoutIfNeeded()
    assertCreateEnabled("plaintext syncing + offline + no online machines")

    // 5. Normal live plaintext workspace.
    state.loading = false
    state.connected = true
    state.presence = SettingsMachinePresence(state: "live", onlineMachineIds: ["m1"])
    NotificationCenter.default.post(name: changed, object: nil)
    window.layoutIfNeeded()
    assertCreateEnabled("plaintext live normal")
  }

  func testPadCreateButtonStaysEnabledAcrossAllWorkspaceStates() throws {
    let suffix = UUID().uuidString
    let unknownID = "verify-pad-unknown-\(suffix)"
    let e2eeID = "verify-pad-e2ee-\(suffix)"
    let plainID = "verify-pad-plain-\(suffix)"
    try WorkspaceModePins.shared.observe(plainID, mode: .plaintext)

    let unknownWorkspace = AuthWorkspace(id: unknownID, name: "Unknown", slug: nil, image: nil)
    let e2eeWorkspace = AuthWorkspace(id: e2eeID, name: "Encrypted", slug: nil, image: nil, contentMode: .e2ee)
    let plainWorkspace = AuthWorkspace(id: plainID, name: "Plain", slug: nil, image: nil, contentMode: .plaintext)

    let host = UIViewController()
    let content = UIViewController()
    let scroll = UIScrollView()
    let nav = UINavigationController(rootViewController: host)
    let window = makeWindow(size: CGSize(width: 1024, height: 768))
    if #available(iOS 17.0, *) {
      host.traitOverrides.horizontalSizeClass = .regular
    }
    window.rootViewController = nav
    window.layoutIfNeeded()

    let chrome = InboxChrome()
    chrome.attach(to: host, content: content, scrollView: scroll)

    for (label, selected) in [
      ("unknown", unknownWorkspace),
      ("e2ee", e2eeWorkspace),
      ("plaintext", plainWorkspace),
    ] {
      chrome.update(InboxChrome.Model(
        accountEmail: "tester@example.test",
        workspaces: [unknownWorkspace, e2eeWorkspace, plainWorkspace],
        selected: selected,
        devices: InboxDevices(catalog: SessionCatalog(), presence: .unknown),
        connection: .connecting
      ))
      window.layoutIfNeeded()
      let button = padCreateButton(in: host.view)
      XCTAssertNotNil(button, "Expected InboxPadBar create button in \(label)")
      XCTAssertTrue(button?.isEnabled == true, "iPad create button must stay enabled (not gray) in \(label)")
    }
  }

  func testTapEnforcesWorkspaceBoundariesAndPreventsDuplicateCreateNavigation() throws {
    let suffix = UUID().uuidString
    let unknownID = "verify-tap-unknown-\(suffix)"
    let e2eeID = "verify-tap-e2ee-\(suffix)"
    let plainID = "verify-tap-plain-\(suffix)"
    try WorkspaceModePins.shared.observe(plainID, mode: .plaintext)

    let unknownWorkspace = AuthWorkspace(id: unknownID, name: "Unknown", slug: nil, image: nil)
    let e2eeWorkspace = AuthWorkspace(id: e2eeID, name: "Encrypted", slug: nil, image: nil, contentMode: .e2ee)
    let plainWorkspace = AuthWorkspace(id: plainID, name: "Plain", slug: nil, image: nil, contentMode: .plaintext)

    let changed = Notification.Name("HomeCreateTapTests.\(suffix)")
    var state = SessionListState()
    let source = SessionSource(
      changes: [changed],
      read: { state },
      write: { _, _, _ in }
    )

    let window = makeWindow(size: CGSize(width: 393, height: 852))
    let home = HomeController(source: source)
    LodyShell.shared.start(in: window, content: home)
    window.layoutIfNeeded()
    guard let rootNav = window.rootViewController as? UINavigationController else {
      XCTFail("Missing root navigation controller")
      return
    }

    let inbox = Self.findInboxController(in: home)
    XCTAssertNotNil(inbox, "Missing InboxController")

    // Signed out / workspace == nil -> stays on Home, shows signInFirst toast.
    LodyToastOverlay.shared.dismiss()
    inbox?.newSession()
    XCTAssertEqual(rootNav.viewControllers.count, 1, "Signed-out tap must not push CreateSession")
    XCTAssertEqual(latestToastMessage(), String(localized: "tabs.toast.signInFirst", bundle: .lody))

    // Unknown workspace -> stays on Home, shows unknown-mode feedback, never opens plaintext creation.
    state = SessionListState(
      userId: "user-1",
      accountEmail: "tester@example.test",
      workspaceId: unknownID,
      workspaces: [unknownWorkspace, e2eeWorkspace, plainWorkspace]
    )
    NotificationCenter.default.post(name: changed, object: nil)
    LodyToastOverlay.shared.dismiss()
    inbox?.newSession()
    XCTAssertEqual(rootNav.viewControllers.count, 1, "Unknown workspace tap must not open CreateSession")
    XCTAssertEqual(latestToastMessage(), String(localized: "workspace.mode.unknown", bundle: .lody))
    XCTAssertThrowsError(try SessionNavigation.handle("create", ["workspaceId": unknownID]))

    // E2EE workspace -> stays on Home, shows E2EE unsupported feedback, never opens plaintext creation.
    state.workspaceId = e2eeID
    NotificationCenter.default.post(name: changed, object: nil)
    LodyToastOverlay.shared.dismiss()
    inbox?.newSession()
    XCTAssertEqual(rootNav.viewControllers.count, 1, "E2EE workspace tap must not open CreateSession")
    XCTAssertEqual(latestToastMessage(), String(localized: "workspace.e2ee.unsupported", bundle: .lody))
    XCTAssertThrowsError(try SessionNavigation.handle("create", ["workspaceId": e2eeID]))

    // Plaintext workspace (even while syncing/offline/no machines) -> opens standard CreateSession once.
    state.workspaceId = plainID
    state.loading = true
    state.connected = false
    state.presence = SettingsMachinePresence(state: "live", onlineMachineIds: [])
    NotificationCenter.default.post(name: changed, object: nil)

    let first = try SessionNavigation.handle("create", ["workspaceId": plainID])
    XCTAssertNotNil(first, "Plaintext create must open CreateSessionHostController")
    first?.loadViewIfNeeded()
    let second = try SessionNavigation.handle("create", ["workspaceId": plainID])
    XCTAssertTrue(first === second, "Duplicate create tap while open must reuse active page instead of stacking")
    let createPages = rootNav.viewControllers.filter { page in
      page.loadViewIfNeeded()
      return page.children.contains { $0 is CreateSessionHostController }
    }
    XCTAssertEqual(createPages.count, 1, "Root navigation must hold only one CreateSession page")

    // After closing, tapping again opens a fresh CreateSession page.
    first?.markClosed()
    rootNav.popToRootViewController(animated: false)
    let third = try SessionNavigation.handle("create", ["workspaceId": plainID])
    XCTAssertNotNil(third)
    XCTAssertFalse(first === third, "After closing, create must open a new page")
    third?.markClosed()
    rootNav.popToRootViewController(animated: false)
  }

  func testSchedulesNewScheduleEnforcesWorkspaceBoundaries() throws {
    let suffix = UUID().uuidString
    let unknownID = "verify-sched-unknown-\(suffix)"
    let e2eeID = "verify-sched-e2ee-\(suffix)"
    let plainID = "verify-sched-plain-\(suffix)"
    try WorkspaceModePins.shared.observe(plainID, mode: .plaintext)

    let unknownWorkspace = AuthWorkspace(id: unknownID, name: "Unknown", slug: nil, image: nil)
    let e2eeWorkspace = AuthWorkspace(id: e2eeID, name: "Encrypted", slug: nil, image: nil, contentMode: .e2ee)
    let plainWorkspace = AuthWorkspace(id: plainID, name: "Plain", slug: nil, image: nil, contentMode: .plaintext)

    let changed = Notification.Name("HomeCreateScheduleTests.\(suffix)")
    var state = SessionListState(
      userId: "user-1",
      accountEmail: "tester@example.test",
      workspaceId: unknownID,
      workspaces: [unknownWorkspace, e2eeWorkspace, plainWorkspace]
    )
    let source = SessionSource(changes: [changed], read: { state }, write: { _, _, _ in })
    let schedules = SchedulesController(source: source, service: ScheduleFixture.shared.service)
    let nav = UINavigationController(rootViewController: schedules)
    let window = makeWindow(size: CGSize(width: 393, height: 852))
    window.rootViewController = nav
    window.layoutIfNeeded()

    LodyToastOverlay.shared.dismiss()
    schedules.newSchedule()
    XCTAssertEqual(nav.viewControllers.count, 1, "Unknown workspace must not open schedule editor")
    XCTAssertEqual(latestToastMessage(), String(localized: "workspace.mode.unknown", bundle: .lody))

    state.workspaceId = e2eeID
    LodyToastOverlay.shared.dismiss()
    schedules.newSchedule()
    XCTAssertEqual(nav.viewControllers.count, 1, "E2EE workspace must not open schedule editor")
    XCTAssertEqual(latestToastMessage(), String(localized: "workspace.e2ee.unsupported", bundle: .lody))
  }

  func testStatusViewRowNaNActivityAtEqualityIsReflexive() {
    let nanRow = StatusViewRow(id: "s1", tier: .focus, activityAt: .nan, canManage: true)
    XCTAssertEqual(nanRow, nanRow)
    let finiteRow = StatusViewRow(id: "s1", tier: .focus, activityAt: 1_700_000_000_000, canManage: true)
    XCTAssertNotEqual(nanRow, finiteRow)

    let layout = StatusViewLayout(focus: [nanRow])
    let catalog = SessionCatalog(statusView: StatusViewLayouts(mine: layout, team: layout, nowMs: 1_700_000_000_000))
    XCTAssertEqual(catalog, catalog)
  }

  func testArchivedSearchIgnoresNonArchivedAndStatusViewUpdatesWithoutBlanking() async throws {
    let suffix = UUID().uuidString
    let workspaceId = "verify-archived-search-\(suffix)"
    try WorkspaceModePins.shared.observe(workspaceId, mode: .plaintext)
    let workspace = AuthWorkspace(id: workspaceId, name: "Plain", slug: nil, image: nil, contentMode: .plaintext)
    let changed = Notification.Name("HomeArchivedSearchTests.\(suffix)")

    let archivedOne = SessionItem(
      id: "arch-1", title: "Alpha archive one", status: "completed", archived: true,
      userId: "user-1", projectId: "proj-1", lastMessageAt: 1_700_000_000_000
    )
    let archivedTwo = SessionItem(
      id: "arch-2", title: "Alpha archive two", status: "completed", archived: true,
      userId: "user-1", projectId: "proj-1", lastMessageAt: 1_700_000_050_000
    )
    let activeOne = SessionItem(
      id: "active-1", title: "Live work", status: "running", archived: false,
      userId: "user-1", projectId: "proj-1", lastMessageAt: 1_700_000_100_000
    )
    let nanRow = StatusViewRow(id: activeOne.id, tier: .focus, activityAt: .nan, canManage: true)
    let baseLayout = StatusViewLayout(focus: [nanRow])

    var state = SessionListState(
      userId: "user-1",
      accountEmail: "tester@example.test",
      workspaceId: workspaceId,
      workspaces: [workspace],
      catalog: SessionCatalog(
        projects: [SessionProject(id: "proj-1", name: "Lody", rootPath: "/tmp/lody")],
        sessions: [archivedOne, activeOne],
        machineIds: ["m1"],
        statusView: StatusViewLayouts(mine: baseLayout, team: baseLayout, nowMs: 1_700_000_100_000)
      )
    )
    let source = SessionSource(changes: [changed], read: { state }, write: { _, _, _ in })

    let box = SearchCallBox()
    let inbox = InboxController(source: source, searchDebounce: .zero) { _, _, _ in
      await box.next()
    }
    let window = makeWindow(size: CGSize(width: 393, height: 852))
    let nav = UINavigationController(rootViewController: inbox)
    window.rootViewController = nav
    window.layoutIfNeeded()

    let previousArchive = HomeArchive.shown
    HomeArchive.set(true)
    defer { HomeArchive.set(previousArchive) }

    inbox.setQuery("Alpha")
    await box.waitForStart(call: 1)
    let loadingText = String(localized: "search.placeholder.loading", bundle: .lody)
    let placeholderLabel = Self.descendants(inbox.list).compactMap { $0 as? UILabel }.first { $0.text == loadingText }
    XCTAssertNotNil(placeholderLabel, "Initial search before first result should show loading placeholder")
    XCTAssertEqual(placeholderLabel?.isHidden, false)

    let collection = try XCTUnwrap(inbox.list.scrollView as? UICollectionView)
    // Completing the search continuation only makes the main-actor render runnable.
    // Wait for the collection to apply it before inspecting its rows.
    func waitForRows(_ count: Int) async throws -> Bool {
      let clock = ContinuousClock()
      let deadline = clock.now + .seconds(5)
      repeat {
        window.layoutIfNeeded()
        if collection.numberOfSections > 0, collection.numberOfItems(inSection: 0) == count { return true }
        try await Task.sleep(for: .milliseconds(10))
      } while clock.now < deadline
      return false
    }
    await box.complete(call: 1, hits: InboxSearchHits(sessions: [(archivedOne.id, nil)]))
    guard try await waitForRows(1) else { return XCTFail("Initial archived hit did not render") }
    XCTAssertEqual(collection.numberOfSections, 1)
    XCTAssertEqual(collection.numberOfItems(inSection: 0), 1)
    XCTAssertEqual(placeholderLabel?.isHidden, true)
    let callsAfterFirst = await box.startedCount()
    XCTAssertEqual(callsAfterFirst, 1)

    // Live updates to active (non-archived) sessions and statusView.nowMs must not re-run archived search or wipe rows.
    for tick in 1...4 {
      var updatedActive = activeOne
      updatedActive.lastMessageAt = 1_700_000_100_000 + Double(tick) * 1_000
      updatedActive.title = "Live work \(tick)"
      let extraActive = SessionItem(
        id: "active-extra-\(tick)", title: "Alpha live \(tick)", status: "running", archived: false,
        userId: "user-1", projectId: "proj-1", lastMessageAt: 1_700_000_200_000 + Double(tick) * 1_000
      )
      let nextLayout = StatusViewLayout(focus: [
        nanRow,
        StatusViewRow(id: extraActive.id, tier: .focus, activityAt: extraActive.lastMessageAt ?? .nan, canManage: true),
      ])
      state.catalog.sessions = [archivedOne, updatedActive, extraActive]
      state.catalog.statusView = StatusViewLayouts(
        mine: nextLayout, team: nextLayout, nowMs: 1_700_000_200_000 + Double(tick) * 1_000
      )
      NotificationCenter.default.post(name: changed, object: nil)
      await Task.yield()
      window.layoutIfNeeded()
      XCTAssertEqual(collection.numberOfItems(inSection: 0), 1, "Archived search result must stay rendered on live tick \(tick)")
      XCTAssertEqual(placeholderLabel?.isHidden, true, "Loading placeholder must not flash on live tick \(tick)")
    }
    let callsAfterLiveUpdates = await box.startedCount()
    XCTAssertEqual(callsAfterLiveUpdates, 1, "Live non-archived/statusView updates must not re-trigger archived search")

    // When an archived session actually changes, re-search runs in the background while keeping current hits visible.
    state.catalog.sessions = [archivedOne, archivedTwo, activeOne]
    NotificationCenter.default.post(name: changed, object: nil)
    await box.waitForStart(call: 2)
    window.layoutIfNeeded()
    XCTAssertEqual(collection.numberOfItems(inSection: 0), 1, "Existing hit must stay visible while refreshed search is in flight")
    XCTAssertEqual(placeholderLabel?.isHidden, true, "Refreshing an existing query must not flash loading placeholder")

    await box.complete(call: 2, hits: InboxSearchHits(sessions: [(archivedOne.id, nil), (archivedTwo.id, nil)]))
    guard try await waitForRows(2) else { return XCTFail("Refreshed archived hits did not render") }
    XCTAssertEqual(collection.numberOfItems(inSection: 0), 2, "Refreshed search should append the new archived hit")
    XCTAssertEqual(placeholderLabel?.isHidden, true)
  }

  func testMoreNewCurrentDirectoryDraftTabSurvivesCatalogUpdatesUntilParentDeleted() throws {
    let suffix = UUID().uuidString
    let workspaceId = "verify-draft-tab-\(suffix)"
    try WorkspaceModePins.shared.observe(workspaceId, mode: .plaintext)
    let workspace = AuthWorkspace(id: workspaceId, name: "Plain", slug: "plain", image: nil, contentMode: .plaintext)
    let changed = Notification.Name("HomeDraftTabTests.\(suffix)")

    let rootSession = SessionItem(
      id: "root-\(suffix)",
      title: "Root conversation",
      status: "idle",
      archived: false,
      userId: "user-1",
      agentConfigId: "cfg-1",
      projectId: "proj-1",
      machineId: "m1",
      cliType: "claude-code",
      agentType: "claude"
    )
    let siblingConversation = SessionItem(
      id: "other-\(suffix)",
      title: "Other conversation",
      status: "running",
      archived: false,
      userId: "user-1",
      projectId: "proj-1",
      machineId: "m1"
    )

    var state = SessionListState(
      userId: "user-1",
      accountEmail: "tester@example.test",
      workspaceId: workspaceId,
      loading: false,
      connected: true,
      presence: SettingsMachinePresence(state: "live", onlineMachineIds: ["m1"]),
      workspaces: [workspace],
      catalog: SessionCatalog(
        projects: [SessionProject(id: "proj-1", name: "Lody", rootPath: "/tmp/lody")],
        sessions: [rootSession, siblingConversation],
        machineIds: ["m1"],
        machineNames: ["m1": "Studio"]
      )
    )
    let source = SessionSource(changes: [changed], read: { state }, write: { _, _, _ in })

    let window = makeWindow(size: CGSize(width: 393, height: 852))
    let home = HomeController(source: source)
    LodyShell.shared.start(in: window, content: home)
    window.layoutIfNeeded()

    UIView.performWithoutAnimation {
      home.openSession(rootSession.id)
      window.layoutIfNeeded()
    }
    let openedRoot = try XCTUnwrap(Self.findSessionController(in: home))
    XCTAssertEqual(openedRoot.sessionId, rootSession.id)
    XCTAssertNotNil(openedRoot.view.window)

    let newTabTitle = String(localized: "session.tabs.new", bundle: .lody)
    let newTabAction = try XCTUnwrap(
      openedRoot.moreMenuElements().first { $0.title == newTabTitle } as? UIAction,
      "Expected New session action in conversation More menu"
    )
    XCTAssertFalse(newTabAction.attributes.contains(.disabled))
    UIView.performWithoutAnimation {
      openedRoot.createTab()
      window.layoutIfNeeded()
    }

    let draftController = try XCTUnwrap(Self.findSessionController(in: home))
    XCTAssertNotEqual(draftController.sessionId, rootSession.id)
    XCTAssertTrue(draftController.isDraftTab)
    XCTAssertEqual(draftController.draftTab?.parentSessionId, rootSession.id)
    XCTAssertNotNil(draftController.view.window, "Draft Tab conversation page must be visible after tapping More -> New session")

    // Simulate background presence, view-watermark and catalog updates while the draft Tab is unsent.
    state.presence = SettingsMachinePresence(state: "live", onlineMachineIds: [])
    NotificationCenter.default.post(name: changed, object: nil)
    window.layoutIfNeeded()
    XCTAssertTrue(Self.findSessionController(in: home) === draftController, "Presence update must not pop unsent draft Tab back to list")
    XCTAssertNotNil(draftController.view.window)

    state.loading = true
    NotificationCenter.default.post(name: changed, object: nil)
    state.loading = false
    state.catalog.sessions = [rootSession]
    NotificationCenter.default.post(name: changed, object: nil)
    window.layoutIfNeeded()
    XCTAssertTrue(Self.findSessionController(in: home) === draftController, "Unrelated catalog updates and resyncs must keep unsent draft Tab open")
    XCTAssertTrue(draftController.isDraftTab)
    XCTAssertNotNil(draftController.view.window)

    // Deleting the parent root conversation clears the orphaned draft Tab and returns to the list.
    state.catalog.sessions = []
    NotificationCenter.default.post(name: changed, object: nil)
    window.layoutIfNeeded()
    XCTAssertNil(Self.findSessionController(in: home), "Deleting the root conversation must clear its unsent draft Tab")
  }

  private static func findSessionController(in controller: UIViewController) -> SessionController? {
    if let session = controller as? SessionController { return session }
    for child in controller.children {
      if let found = findSessionController(in: child) { return found }
    }
    return nil
  }

  private static func findTabBarController(in controller: UIViewController) -> UITabBarController? {
    if let tab = controller as? UITabBarController { return tab }
    for child in controller.children {
      if let found = findTabBarController(in: child) { return found }
    }
    return nil
  }

  private static func findInboxController(in controller: UIViewController) -> InboxController? {
    if let inbox = controller as? InboxController { return inbox }
    for child in controller.children {
      if let found = findInboxController(in: child) { return found }
    }
    return nil
  }
}

private actor SearchCallBox {
  private var started = 0
  private var startWaiters: [Int: [CheckedContinuation<Void, Never>]] = [:]
  private var resultContinuations: [Int: CheckedContinuation<InboxSearchHits, Never>] = [:]
  private var prefilledResults: [Int: InboxSearchHits] = [:]

  func next() async -> InboxSearchHits {
    started += 1
    let call = started
    for waiter in startWaiters.removeValue(forKey: call) ?? [] {
      waiter.resume()
    }
    if let ready = prefilledResults.removeValue(forKey: call) {
      return ready
    }
    return await withCheckedContinuation { continuation in
      resultContinuations[call] = continuation
    }
  }

  func waitForStart(call: Int) async {
    if started >= call { return }
    await withCheckedContinuation { continuation in
      startWaiters[call, default: []].append(continuation)
    }
  }

  func complete(call: Int, hits: InboxSearchHits) {
    if let continuation = resultContinuations.removeValue(forKey: call) {
      continuation.resume(returning: hits)
    } else {
      prefilledResults[call] = hits
    }
  }

  func startedCount() -> Int { started }
}
