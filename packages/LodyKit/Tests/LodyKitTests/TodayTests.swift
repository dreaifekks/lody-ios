import LodyCore
import XCTest
@testable import LodyKit

@MainActor
final class TodayTests: XCTestCase {
  override func setUp() {
    super.setUp()
    UserDefaults.standard.removeObject(forKey: "experimentalFeaturesEnabled")
    UserDefaults.standard.removeObject(forKey: "todayExperimentEnabled")
    TodayPinnedPreferences.resetForTesting()
  }

  override func tearDown() {
    UserDefaults.standard.removeObject(forKey: "experimentalFeaturesEnabled")
    UserDefaults.standard.removeObject(forKey: "todayExperimentEnabled")
    TodayPinnedPreferences.resetForTesting()
    super.tearDown()
  }

  func testAllNineBatchActionsFitIn360Points() {
    let host = UIView(frame: CGRect(x: 0, y: 0, width: 360, height: 200))
    let bar = TodayBatchBar()
    bar.translatesAutoresizingMaskIntoConstraints = false
    host.addSubview(bar)
    NSLayoutConstraint.activate([
      bar.leadingAnchor.constraint(equalTo: host.leadingAnchor),
      bar.trailingAnchor.constraint(equalTo: host.trailingAnchor),
      bar.bottomAnchor.constraint(equalTo: host.bottomAnchor),
    ])
    bar.update(selectedCount: 1, canMoveToToday: true)
    host.layoutIfNeeded()

    func buttons(in view: UIView) -> [UIButton] {
      if let button = view as? UIButton { return button.isHidden ? [] : [button] }
      return view.subviews.flatMap { buttons(in: $0) }
    }
    let actions = buttons(in: bar).filter { $0.accessibilityIdentifier != "today-batch-done" }
    XCTAssertEqual(actions.count, 9)
    for action in actions {
      XCTAssertGreaterThanOrEqual(action.bounds.width, 44)
      XCTAssertGreaterThanOrEqual(action.bounds.height, 44)
      XCTAssertTrue(bar.bounds.contains(action.convert(action.bounds, to: bar)))
      action.layoutIfNeeded()
      let content = action.subviews.compactMap { $0 as? UIStackView }.first
      guard let title = content?.arrangedSubviews.last as? UILabel, let text = title.text,
            let icon = content?.arrangedSubviews.first as? UIImageView else {
        XCTFail("Missing visible icon or title for \(action.accessibilityIdentifier ?? "")")
        continue
      }
      XCTAssertFalse(text.isEmpty)
      XCTAssertFalse(title.isHidden)
      XCTAssertEqual(title.numberOfLines, 1)
      XCTAssertTrue(title.adjustsFontSizeToFitWidth)
      let readableFont = title.font.withSize(10)
      let readableWidth = (text as NSString).size(withAttributes: [.font: readableFont]).width
      XCTAssertGreaterThanOrEqual(title.bounds.width + 0.5, readableWidth, text)
      XCTAssertTrue(action.bounds.contains(title.convert(title.bounds, to: action)), text)
      XCTAssertLessThanOrEqual(icon.convert(icon.bounds, to: action).maxY, title.convert(title.bounds, to: action).minY + 0.01, text)
    }
  }

  func testSettingsSectionsOmitExperimentalTodayToggleEvenWithLegacyDisabledPreferences() {
    UserDefaults.standard.set(false, forKey: "experimentalFeaturesEnabled")
    UserDefaults.standard.set(false, forKey: "todayExperimentEnabled")

    let sections = SettingsSections.make(SettingsState(), developer: false)
    XCTAssertFalse(sections.contains { $0.id == "experimental-features" })
    XCTAssertFalse(sections.flatMap(\.rows).contains { $0.id == "today-experiment" })
    XCTAssertEqual(sections.last?.id, "developer-mode")
  }

  func testHomeTopBarOmitsTodayButtonAndBottomTabsIncludeToday() {
    UserDefaults.standard.set(false, forKey: "experimentalFeaturesEnabled")
    UserDefaults.standard.set(false, forKey: "todayExperimentEnabled")

    let host = UIViewController()
    let scrollView = UIScrollView()
    let chrome = InboxChrome()
    chrome.attach(to: host, content: host, scrollView: scrollView)
    let workspace = AuthWorkspace(id: "ws-1", name: "Acme", slug: "acme", image: nil)
    let state = SessionListState()
    chrome.update(InboxChrome.Model(
      accountEmail: "u@lody.ai",
      workspaces: [workspace],
      selected: workspace,
      devices: InboxDevices(catalog: state.catalog, presence: state.presence)
    ))

    let rightIds = (host.navigationItem.rightBarButtonItems ?? []).compactMap(\.accessibilityIdentifier)
    XCTAssertFalse(rightIds.contains("home-today-button"))

    XCTAssertEqual(HomeTab.allCases, [.chats, .today, .schedules, .settings])
    XCTAssertEqual(HomeTab.today.icon, .calendarDays)
    XCTAssertNotNil(HomeTab.today.icon.uiImage)
    XCTAssertEqual(HomeTab.today.title, String(localized: "today.title", bundle: .lody))
  }

  func testHomeBottomBarHostsTodayTabAndPadBarFitsFourTabs() throws {
    let suffix = UUID().uuidString
    let plainID = "today-tab-plain-\(suffix)"
    let e2eeID = "today-tab-e2ee-\(suffix)"
    try WorkspaceModePins.shared.observe(plainID, mode: .plaintext)
    try WorkspaceModePins.shared.observe(e2eeID, mode: .e2ee)

    let plainWorkspace = AuthWorkspace(id: plainID, name: "Plain", slug: "plain", image: nil, contentMode: .plaintext)
    let e2eeWorkspace = AuthWorkspace(id: e2eeID, name: "Encrypted", slug: "e2ee", image: nil, contentMode: .e2ee)
    let changed = Notification.Name("TodayTabTests.\(suffix)")
    var state = SessionListState(
      userId: "u-1",
      accountEmail: "u@lody.ai",
      workspaceId: plainID,
      workspaces: [plainWorkspace, e2eeWorkspace]
    )
    let source = SessionSource(changes: [changed], read: { state }, write: { _, _, _ in })

    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
    let home = HomeController(source: source)
    LodyShell.shared.start(in: window, content: home)
    window.layoutIfNeeded()

    home.selectTab(.today)
    window.layoutIfNeeded()

    func descendants(_ view: UIView) -> [UIView] {
      [view] + view.subviews.flatMap(descendants)
    }

    let plainViews = descendants(window)
    XCTAssertTrue(plainViews.contains { $0.accessibilityIdentifier == "today-stream-page" })
    XCTAssertTrue(plainViews.contains { $0.accessibilityIdentifier == "today-outline-list" })
    XCTAssertFalse(plainViews.contains { $0.accessibilityIdentifier == "today-e2ee-lock" })

    // Switching to an E2EE workspace updates the persistent Today tab to its lock state.
    state.workspaceId = e2eeID
    NotificationCenter.default.post(name: changed, object: nil)
    window.layoutIfNeeded()
    let e2eeViews = descendants(window)
    XCTAssertTrue(e2eeViews.contains { $0.accessibilityIdentifier == "today-e2ee-lock" })

    // Regular-width InboxPadBar fits all 4 tabs + create within the 320pt sidebar column without overlap.
    let padBar = InboxPadBar(frame: CGRect(x: 0, y: 0, width: 320, height: InboxPadBar.height))
    padBar.layoutIfNeeded()
    let buttons = descendants(padBar).compactMap { $0 as? UIButton }
    let orderedIds = ["home-tab-chats", "home-tab-today", "home-tab-schedules", "home-tab-settings", "home-create"]
    let frames = orderedIds.compactMap { id in buttons.first(where: { $0.accessibilityIdentifier == id })?.convert(buttons.first(where: { $0.accessibilityIdentifier == id })!.bounds, to: padBar) }
    XCTAssertEqual(frames.count, orderedIds.count)
    for idx in 0..<(frames.count - 1) {
      XCTAssertLessThanOrEqual(frames[idx].maxX, frames[idx + 1].minX + 0.5)
    }
    XCTAssertLessThanOrEqual(frames.last?.maxX ?? 999, 320)
  }

  func testHomeBottomBarTabsAreIconOnlyWithVoiceOverLabels() {
    let source = SessionSource(changes: [], read: { SessionListState() }, write: { _, _, _ in })
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
    let home = HomeController(source: source)
    LodyShell.shared.start(in: window, content: home)
    window.layoutIfNeeded()

    func findTabs(in controller: UIViewController) -> HomeTabsController? {
      if let tabs = controller as? HomeTabsController { return tabs }
      for child in controller.children {
        if let found = findTabs(in: child) { return found }
      }
      return nil
    }
    guard let tabsHost = findTabs(in: home) else {
      return XCTFail("Missing HomeTabsController")
    }

    if #available(iOS 18.0, *) {
      for destination in HomeTab.allCases {
        let id = "home-tab-\(destination)"
        guard let tab = tabsHost.tab(forIdentifier: id) else {
          XCTFail("Missing UITab \(id)")
          continue
        }
        XCTAssertEqual(tab.title, "", "Bottom tab \(id) must not show visible text")
        XCTAssertNotNil(tab.image, "Bottom tab \(id) must keep its icon")
        XCTAssertEqual(tab.accessibilityIdentifier, id)
        XCTAssertEqual(tab.accessibilityLabel, destination.title, "Bottom tab \(id) must keep its VoiceOver label")
      }
      for destination in [HomeTab.today, .schedules, .settings, .chats] {
        home.selectTab(destination)
        XCTAssertEqual(tabsHost.selectedTab?.identifier, "home-tab-\(destination)")
      }
    } else {
      let controllers = tabsHost.viewControllers ?? []
      XCTAssertEqual(controllers.count, HomeTab.allCases.count)
      for (index, destination) in HomeTab.allCases.enumerated() {
        let item = controllers[index].tabBarItem
        XCTAssertEqual(item?.title, "", "Classic tab \(destination) must not show visible text")
        XCTAssertNotNil(item?.image, "Classic tab \(destination) must keep its icon")
        XCTAssertEqual(item?.accessibilityIdentifier, "home-tab-\(destination)")
        XCTAssertEqual(item?.accessibilityLabel, destination.title, "Classic tab \(destination) must keep its VoiceOver label")
      }
    }
  }

  func testSessionRowMenuOffersAddToTodayByDefaultForActiveSessionsOnly() {
    UserDefaults.standard.set(false, forKey: "experimentalFeaturesEnabled")
    UserDefaults.standard.set(false, forKey: "todayExperimentEnabled")

    let activeRow = SessionRows.row(SessionItem(id: "s-1", title: "Test chat", archived: false))
    XCTAssertTrue(activeRow.menuActions.contains { $0.id == "addToToday" })

    let archivedRow = SessionRows.row(SessionItem(id: "s-2", title: "Archived", archived: true))
    XCTAssertFalse(archivedRow.menuActions.contains { $0.id == "addToToday" })
  }

  func testSeparatedTreeAndTodoLayoutMetrics() {
    // Uniform 18pt per depth level (`r = 16 + depth * 18`).
    XCTAssertEqual(TodayIndentMetrics.horizontalPadding, 16)
    XCTAssertEqual(TodayIndentMetrics.trailingPadding, 16)
    XCTAssertEqual(TodayIndentMetrics.indentStep, 18)
    XCTAssertEqual(TodayIndentMetrics.indent(forDepth: 0), 0)
    XCTAssertEqual(TodayIndentMetrics.indent(forDepth: 1), 18)
    XCTAssertEqual(TodayIndentMetrics.indent(forDepth: 2), 36)
    XCTAssertEqual(TodayIndentMetrics.indent(forDepth: 3), 54)

    // Depth 0 (`r = 16`) exact coordinates matching 1:1 Web & iOS parity spec.
    XCTAssertEqual(TodayIndentMetrics.rowOriginX(forDepth: 0), 16)
    XCTAssertEqual(TodayIndentMetrics.treeCenterX(forDepth: 0), 23)
    XCTAssertEqual(TodayIndentMetrics.todoVisualLeadingX(forDepth: 0), 36)
    XCTAssertEqual(TodayIndentMetrics.todoCenterX(forDepth: 0), 45)
    XCTAssertEqual(TodayIndentMetrics.textLeadingX(forDepth: 0, hasTodo: false), 36)
    XCTAssertEqual(TodayIndentMetrics.textLeadingX(forDepth: 0, hasTodo: true), 62)

    // Invisible expanded hit targets: non-overlapping and seamless at `r + 16`.
    let treeHit0 = TodayIndentMetrics.treeHitRange(forDepth: 0)
    let todoHit0 = TodayIndentMetrics.todoHitRange(forDepth: 0)
    XCTAssertEqual(treeHit0.minX, 8)
    XCTAssertEqual(treeHit0.minX + treeHit0.width, 32)
    XCTAssertEqual(todoHit0.minX, 32)
    XCTAssertEqual(todoHit0.minX + todoHit0.width, 62)

    let treeHit1 = TodayIndentMetrics.treeHitRange(forDepth: 1)
    let todoHit1 = TodayIndentMetrics.todoHitRange(forDepth: 1)
    XCTAssertEqual(treeHit1.minX, 22)
    XCTAssertEqual(treeHit1.minX + treeHit1.width, 50)
    XCTAssertEqual(todoHit1.minX, 50)
    XCTAssertEqual(todoHit1.minX + todoHit1.width, 80)

    // Row height & hit target vertical alignment.
    XCTAssertEqual(TodayIndentMetrics.singleLineRowHeight, 36)
    XCTAssertEqual(TodayIndentMetrics.hitSlotHeight, 40)
    XCTAssertEqual(TodayIndentMetrics.markerCenterY, 18)

    // 1px vertical guides bisect each ancestor's chevron center (`r + 7`) exactly.
    let guides = TodayIndentMetrics.guidePositions(forDepth: 3)
    XCTAssertEqual(guides, [23, 41, 59])

    // Adding/folding children only swaps the Column 1 icon in place; Column 2 checkbox and text never shift.
    XCTAssertEqual(TodayRowCell.textWidth(forCellWidth: 390, depth: 0, hasTodo: false), 338)
    XCTAssertEqual(TodayRowCell.textWidth(forCellWidth: 390, depth: 0, hasTodo: true), 312)
  }

  func testTodayLocalStoreAllowsPlaintextWithLegacyDisabledPrefsAndEnforcesE2EEAndGenerationFence() throws {
    UserDefaults.standard.set(false, forKey: "experimentalFeaturesEnabled")
    UserDefaults.standard.set(false, forKey: "todayExperimentEnabled")

    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let store = LocalStore(url: tempDir.appendingPathComponent("today-test.sqlite"))
    let wsPlain = "ws-plain-\(UUID().uuidString)"
    let wsE2EE = "ws-e2ee-\(UUID().uuidString)"
    _ = try WorkspaceModePins.shared.observe(wsPlain, mode: .plaintext)
    _ = try WorkspaceModePins.shared.observe(wsE2EE, mode: .e2ee)

    let payload = Data([1, 2, 3, 4])

    // E2EE workspace remains blocked; plaintext works without any experimental switch.
    try store.writeTodaySnapshot(payload, accountUserId: "u-1", workspaceId: wsE2EE, ownerUserId: "u-1", date: "2026-11-29", generation: store.generation)
    XCTAssertNil(try store.readTodaySnapshot(accountUserId: "u-1", workspaceId: wsE2EE, ownerUserId: "u-1", date: "2026-11-29"))

    let genBeforeClear = store.generation
    try store.writeTodaySnapshot(payload, accountUserId: "u-1", workspaceId: wsPlain, ownerUserId: "u-1", date: "2026-11-29", generation: genBeforeClear)
    XCTAssertEqual(try store.readTodaySnapshot(accountUserId: "u-1", workspaceId: wsPlain, ownerUserId: "u-1", date: "2026-11-29"), payload)
    XCTAssertEqual(try store.listCachedTodayDates(accountUserId: "u-1", workspaceId: wsPlain, ownerUserId: "u-1"), ["2026-11-29"])

    // Logout clear wipes today_docs and fences stale generation writes.
    try store.clear()
    XCTAssertNil(try store.readTodaySnapshot(accountUserId: "u-1", workspaceId: wsPlain, ownerUserId: "u-1", date: "2026-11-29"))
    try store.writeTodaySnapshot(payload, accountUserId: "u-1", workspaceId: wsPlain, ownerUserId: "u-1", date: "2026-11-29", generation: genBeforeClear)
    XCTAssertNil(try store.readTodaySnapshot(accountUserId: "u-1", workspaceId: wsPlain, ownerUserId: "u-1", date: "2026-11-29"))
  }

  func testTodayLinkEncoding() {
    XCTAssertEqual(
      TodayDateHelper.buildLink(workspaceId: "ws-1", userId: "local:alice", date: "2026-11-29"),
      "lody://today/local%3Aalice/2026-11-29?workspace=ws-1"
    )
  }

  func testFlowingSessionMentionUsesWordJoinerAndExactBidirectionalRangeMapping() {
    let title = "Approve long production deploy migration plan"
    let session = SessionItem(id: "s-long", title: title, status: "running", archived: false)
    let state = SessionListState(
      userId: "u-1",
      accountEmail: "u@lody.ai",
      workspaceId: "ws-1",
      loading: false,
      connected: true,
      catalog: SessionCatalog(sessions: [session])
    )
    let source = SessionSource(changes: [], read: { state }, write: { _, _, _ in }, statusCommand: { _, _, _ in 1 })
    let text = "Follow up on \u{FFFC} right now"
    let mentions = [TodayMentionRef(start: 13, kind: "session", id: "s-long")]

    let rendered = TodayRowRenderer.render(
      text: text,
      mentions: mentions,
      isDone: false,
      source: source,
      memberName: { _ in nil },
      maxCapsuleWidth: 220
    )

    // Flowing mention keeps prefix attachment + U+2060 word joiner + full untruncated title text.
    XCTAssertEqual(rendered.spans.count, 1)
    let span = rendered.spans[0]
    XCTAssertEqual(span.modelOffset, 13)
    XCTAssertEqual(span.kind, "session")
    XCTAssertEqual(span.id, "s-long")
    let spanText = (rendered.attributed.string as NSString).substring(with: span.displayRange)
    XCTAssertTrue(spanText.hasPrefix("\u{FFFC}\u{2060}\(title)"))
    XCTAssertEqual(span.displayRange.length, 2 + (title as NSString).length)

    // Bidirectional model <-> display offset mapping.
    XCTAssertEqual(rendered.displayOffset(forModelOffset: 0), 0)
    XCTAssertEqual(rendered.displayOffset(forModelOffset: 13), 13)
    XCTAssertEqual(rendered.displayOffset(forModelOffset: 14), NSMaxRange(span.displayRange))
    XCTAssertEqual(rendered.displayOffset(forModelOffset: 15), NSMaxRange(span.displayRange) + 1)

    XCTAssertEqual(rendered.modelOffset(forDisplayOffset: 13), 13)
    XCTAssertEqual(rendered.modelOffset(forDisplayOffset: NSMaxRange(span.displayRange)), 14)
    XCTAssertEqual(rendered.modelOffset(forDisplayOffset: NSMaxRange(span.displayRange) + 1), 15)
    // A range partially overlapping the flowing mention expands to cover the whole atomic U+FFFC.
    let mid = span.displayRange.location + 5
    XCTAssertEqual(rendered.modelRange(forDisplayRange: NSRange(location: mid, length: 4)), NSRange(location: 13, length: 1))
  }

  func testActiveEditorTwoStepAtomicBackspaceOnFlowingMention() {
    let session = SessionItem(id: "s-1", title: "Review iOS gesture ergonomics", status: "idle", archived: false)
    let state = SessionListState(
      userId: "u-1",
      accountEmail: "u@lody.ai",
      workspaceId: "ws-1",
      loading: false,
      connected: true,
      catalog: SessionCatalog(sessions: [session])
    )
    let source = SessionSource(changes: [], read: { state }, write: { _, _, _ in }, statusCommand: { _, _, _ in 1 })
    let editor = TodayActiveEditorView(frame: CGRect(x: 0, y: 0, width: 300, height: 60))
    editor.source = source

    var selectedEvents: [String?] = []
    editor.onSelectionMentionChanged = { mention in selectedEvents.append(mention?.id) }

    let row = TodayNodeRow(
      id: "n-1",
      parentId: nil,
      depth: 0,
      text: "Discuss \u{FFFC}",
      mentions: [TodayMentionRef(start: 8, kind: "session", id: "s-1")],
      collapsed: false,
      hasChildren: false,
      descendantCount: 0,
      todo: nil
    )
    editor.mount(date: "2026-11-29", row: row, maxWidth: 300, caretOffset: nil, toEnd: true, becomeFirstResponder: false)

    guard let tv = editor.subviews.first(where: { $0 is UITextView }) as? UITextView else {
      return XCTFail("Expected internal UITextView")
    }
    let lastDisplayIdx = (tv.attributedText?.length ?? 1) - 1
    // Step 1 Backspace at tail of flowing mention selects/highlights without deleting.
    let allowStep1 = editor.textView(tv, shouldChangeTextIn: NSRange(location: lastDisplayIdx, length: 1), replacementText: "")
    XCTAssertFalse(allowStep1)
    XCTAssertEqual(editor.selectedMentionOffset, 8)
    XCTAssertEqual(editor.currentText, "Discuss \u{FFFC}")
    XCTAssertEqual(selectedEvents.last ?? nil, "s-1")

    // Step 2 Backspace deletes the entire atomic flowing mention as one unit.
    let allowStep2 = editor.textView(tv, shouldChangeTextIn: NSRange(location: lastDisplayIdx, length: 1), replacementText: "")
    XCTAssertFalse(allowStep2)
    XCTAssertNil(editor.selectedMentionOffset)
    XCTAssertEqual(editor.currentText, "Discuss ")
    XCTAssertTrue(editor.currentMentions.isEmpty)
  }

  func testWrappedMentionBackdropSegmentsNeverOverlapVertically() {
    let longTitle = "Approve production database schema migration and mobile rollout checklist"
    let session = SessionItem(id: "s-wrap", title: longTitle, status: "requestPermission", archived: false)
    let state = SessionListState(
      userId: "u-1",
      accountEmail: "u@lody.ai",
      workspaceId: "ws-1",
      loading: false,
      connected: true,
      catalog: SessionCatalog(sessions: [session])
    )
    let source = SessionSource(changes: [], read: { state }, write: { _, _, _ in }, statusCommand: { _, _, _ in 1 })

    // Case 1: single long @Session wrapping across multiple lines.
    let singleView = TodayBrowseTextView()
    let singleRendered = TodayRowRenderer.render(
      text: "Follow up on \u{FFFC} today",
      mentions: [TodayMentionRef(start: 13, kind: "session", id: "s-wrap")],
      isDone: false,
      source: source,
      memberName: { _ in nil },
      maxCapsuleWidth: 220
    )
    singleView.frame = CGRect(x: 0, y: 0, width: 220, height: 200)
    singleView.apply(rendered: singleRendered)
    singleView.layoutIfNeeded()

    let singleSegments = TodayMentionBackdropView.computeSegments(for: singleView, spans: singleRendered.spans)
    XCTAssertGreaterThanOrEqual(singleSegments.count, 2, "Expected long @Session mention to wrap across >= 2 lines")
    let sortedSingle = singleSegments.sorted { $0.rect.minY < $1.rect.minY }
    for idx in 0..<(sortedSingle.count - 1) {
      let upper = sortedSingle[idx].rect
      let lower = sortedSingle[idx + 1].rect
      XCTAssertLessThan(upper.maxY, lower.minY, "Wrapped mention lines must not overlap vertically: \(upper) vs \(lower)")
      XCTAssertGreaterThanOrEqual(lower.minY - upper.maxY, 2.0, "Expected >= 2pt clear vertical gap between wrapped mention lines")
    }

    // Case 2: adjacent @Member followed immediately by wrapped @Session across lines.
    let pairView = TodayBrowseTextView()
    let pairRendered = TodayRowRenderer.render(
      text: "Ping \u{FFFC} about \u{FFFC}",
      mentions: [
        TodayMentionRef(start: 5, kind: "member", id: "m-1"),
        TodayMentionRef(start: 13, kind: "session", id: "s-wrap"),
      ],
      isDone: false,
      source: source,
      memberName: { id in id == "m-1" ? "Alice Chen" : nil },
      maxCapsuleWidth: 220
    )
    pairView.frame = CGRect(x: 0, y: 0, width: 220, height: 240)
    pairView.apply(rendered: pairRendered)
    pairView.layoutIfNeeded()

    let pairSegments = TodayMentionBackdropView.computeSegments(for: pairView, spans: pairRendered.spans)
    XCTAssertGreaterThanOrEqual(pairSegments.count, 3)
    for i in 0..<pairSegments.count {
      for j in (i + 1)..<pairSegments.count {
        let a = pairSegments[i].rect
        let b = pairSegments[j].rect
        if abs(a.midY - b.midY) < min(a.height, b.height) * 0.5 { continue }
        let upper = a.minY <= b.minY ? a : b
        let lower = a.minY <= b.minY ? b : a
        XCTAssertLessThan(upper.maxY, lower.minY, "Cross-line adjacent mentions must not overlap vertically: \(upper) vs \(lower)")
        XCTAssertGreaterThanOrEqual(lower.minY - upper.maxY, 2.0, "Expected >= 2pt gap between cross-line mentions")
      }
    }
  }

  func testWrappedMentionFirstLineHugsGlyphsInsteadOfStretchingToRightEdge() {
    // First word "Hi" stays on line 1 while the long second word wraps to line 2, leaving wide empty trailing space on line 1.
    let title = "Hi Supercalifragilisticexpialidocious"
    let session = SessionItem(id: "s-tight", title: title, status: "requestPermission", archived: false)
    let state = SessionListState(
      userId: "u-1",
      accountEmail: "u@lody.ai",
      workspaceId: "ws-1",
      loading: false,
      connected: true,
      catalog: SessionCatalog(sessions: [session])
    )
    let source = SessionSource(changes: [], read: { state }, write: { _, _, _ in }, statusCommand: { _, _, _ in 1 })
    let textView = TodayBrowseTextView()
    let containerWidth: CGFloat = 280
    let rendered = TodayRowRenderer.render(
      text: "Check \u{FFFC}",
      mentions: [TodayMentionRef(start: 6, kind: "session", id: "s-tight")],
      isDone: false,
      source: source,
      memberName: { _ in nil },
      maxCapsuleWidth: containerWidth
    )
    textView.frame = CGRect(x: 0, y: 0, width: containerWidth, height: 140)
    textView.apply(rendered: rendered)
    textView.layoutIfNeeded()

    let segments = TodayMentionBackdropView.computeSegments(for: textView, spans: rendered.spans)
      .sorted { $0.rect.minY < $1.rect.minY }
    XCTAssertGreaterThanOrEqual(segments.count, 2, "Expected mention to wrap across 2 lines")
    let firstLine = segments[0].rect
    // If TextKit 2 stretched line 1 to the container right edge, firstLine.maxX would be ~280.
    // Tightly hugging "[icon]Hi" must leave > 100pt of uncovered trailing space on line 1.
    XCTAssertLessThan(firstLine.maxX, containerWidth - 100, "Wrapped first-line mention highlight must hug actual glyphs, got \(firstLine)")
  }

  func testTodayPaletteMatchesWebLightAndDarkTokens() {
    let light = UITraitCollection(userInterfaceStyle: .light)
    let dark = UITraitCollection(userInterfaceStyle: .dark)

    func assertRGBA(_ color: UIColor, traits: UITraitCollection, hex: UInt32, alpha: CGFloat = 1.0, file: StaticString = #filePath, line: UInt = #line) {
      var r: CGFloat = 0
      var g: CGFloat = 0
      var b: CGFloat = 0
      var a: CGFloat = 0
      XCTAssertTrue(color.resolvedColor(with: traits).getRed(&r, green: &g, blue: &b, alpha: &a), file: file, line: line)
      let expectedR = CGFloat((hex >> 16) & 0xFF) / 255.0
      let expectedG = CGFloat((hex >> 8) & 0xFF) / 255.0
      let expectedB = CGFloat(hex & 0xFF) / 255.0
      XCTAssertEqual(r, expectedR, accuracy: 0.002, file: file, line: line)
      XCTAssertEqual(g, expectedG, accuracy: 0.002, file: file, line: line)
      XCTAssertEqual(b, expectedB, accuracy: 0.002, file: file, line: line)
      XCTAssertEqual(a, alpha, accuracy: 0.002, file: file, line: line)
    }

    assertRGBA(TodayPalette.background, traits: light, hex: 0xF9F9F9)
    assertRGBA(TodayPalette.background, traits: dark, hex: 0x131416)
    assertRGBA(TodayPalette.elevatedSurface, traits: light, hex: 0xFFFFFF)
    assertRGBA(TodayPalette.elevatedSurface, traits: dark, hex: 0x1C1E22)
    assertRGBA(TodayPalette.label, traits: light, hex: 0x1C1C1C)
    assertRGBA(TodayPalette.label, traits: dark, hex: 0xF0F2F5)
    assertRGBA(TodayPalette.secondaryLabel, traits: light, hex: 0x767676)
    assertRGBA(TodayPalette.secondaryLabel, traits: dark, hex: 0xA0A6B0)
    assertRGBA(TodayPalette.tertiaryLabel, traits: light, hex: 0x9E9E9E)
    assertRGBA(TodayPalette.tertiaryLabel, traits: dark, hex: 0x6E747E)
    assertRGBA(TodayPalette.separator, traits: light, hex: 0xEAEAEA)
    assertRGBA(TodayPalette.separator, traits: dark, hex: 0x272A30)
    assertRGBA(TodayPalette.accent, traits: light, hex: 0x5B8DEF)
    assertRGBA(TodayPalette.accent, traits: dark, hex: 0x7CC4E8)
    assertRGBA(TodayPalette.onAccent, traits: light, hex: 0xFFFFFF)
    assertRGBA(TodayPalette.onAccent, traits: dark, hex: 0x131416)
    assertRGBA(TodayPalette.mentionFill, traits: light, hex: 0x5B8DEF, alpha: 0.10)
    assertRGBA(TodayPalette.mentionFill, traits: dark, hex: 0x7CC4E8, alpha: 0.12)
    assertRGBA(TodayPalette.mentionSelectedFill, traits: light, hex: 0x5B8DEF, alpha: 0.26)
    assertRGBA(TodayPalette.mentionSelectedFill, traits: dark, hex: 0x7CC4E8, alpha: 0.26)
    assertRGBA(TodayPalette.mentionDoneFill, traits: light, hex: 0x1C1C1C, alpha: 0.06)
    assertRGBA(TodayPalette.mentionDoneFill, traits: dark, hex: 0xFFFFFF, alpha: 0.06)
    assertRGBA(TodayPalette.checkboxDoneFill, traits: light, hex: 0x1C1C1C, alpha: 0.10)
    assertRGBA(TodayPalette.checkboxDoneFill, traits: dark, hex: 0xFFFFFF, alpha: 0.10)
    assertRGBA(TodayPalette.toolbarChipFill, traits: light, hex: 0x5B8DEF, alpha: 0.14)
    assertRGBA(TodayPalette.toolbarChipFill, traits: dark, hex: 0x7CC4E8, alpha: 0.16)
    assertRGBA(TodayPalette.cardFill, traits: light, hex: 0x1C1C1C, alpha: 0.05)
    assertRGBA(TodayPalette.cardFill, traits: dark, hex: 0xFFFFFF, alpha: 0.07)
  }

  func testTodayStorePaginatesInitialStreamCapsConcurrencyStripsSnapshotAndEvicts() async throws {
    let allDates = (1...15).reversed().map { String(format: "2026-11-%02d", $0) }
    var activeOpens = 0
    var maxConcurrentOpens = 0
    var openedDates: [String] = []
    var closedDates: [String] = []
    var persistedSnapshots: [String] = []

    let service = TodayService(
      listDates: { _, _ in allDates },
      openPage: { ws, user, date, _ in
        activeOpens += 1
        maxConcurrentOpens = max(maxConcurrentOpens, activeOpens)
        openedDates.append(date)
        try? await Task.sleep(for: .milliseconds(15))
        activeOpens -= 1
        return TodayPageModel(
          workspaceId: ws,
          userId: user,
          date: date,
          visible: [
            TodayNodeRow(
              id: "row-\(date)",
              parentId: nil,
              depth: 0,
              text: "Notes for \(date)",
              mentions: [],
              collapsed: false,
              hasChildren: false,
              descendantCount: 0,
              todo: nil
            ),
          ],
          isEmpty: false,
          canUndo: false,
          canRedo: false,
          syncState: .live,
          revision: 1,
          snapshotBase64: "AAAA"
        )
      },
      closePage: { _, _, date in closedDates.append(date) },
      closeAll: {},
      getSubtree: { _, _, _, _ in fatalError("unused") },
      runCommand: { _, _, _, _ in fatalError("unused") },
      extract: { _, _, _, _, _ in fatalError("unused") },
      appendSession: { _, _, _, _, _ in fatalError("unused") },
      readLocalSnapshot: { _, _, _, _ in nil },
      writeLocalSnapshot: { base64, _, _, _, date, _ in persistedSnapshots.append("\(date):\(base64)") },
      listLocalDates: { _, _, _ in [] },
      workspaceMode: { _ in .plaintext }
    )

    let state = SessionListState(userId: "u-1", workspaceId: "ws-1")
    let source = SessionSource(changes: [], read: { state }, write: { _, _, _ in })
    let store = TodayStore(
      workspaceId: "ws-1",
      accountUserId: "u-1",
      ownerUserId: "u-1",
      anchorDate: allDates[0],
      source: source,
      service: service
    )
    defer { store.dispose() }

    store.start()
    for _ in 0..<40 where store.pages.count < 3 {
      try await Task.sleep(for: .milliseconds(15))
    }

    // Initial open paginates to 3 dates instead of dumping all 15 empty headers on screen.
    XCTAssertEqual(store.streamDates, Array(allDates.prefix(3)))
    XCTAssertTrue(store.hasMoreDates)
    XCTAssertEqual(openedDates.count, 3)
    XCTAssertLessThanOrEqual(maxConcurrentOpens, 2)

    // Snapshot base64 is persisted to LocalStore and immediately stripped from in-memory pages.
    XCTAssertEqual(persistedSnapshots.count, 3)
    for date in store.streamDates {
      XCTAssertNil(store.pages[date]?.snapshotBase64)
      XCTAssertEqual(store.row(date: date, nodeId: "row-\(date)")?.text, "Notes for \(date)")
    }

    // Repeated visible-window updates before scrolling further stay bounded and extend lazily by page step.
    for step in 0..<4 {
      let tail = store.streamDates.last!
      store.updateVisibleWindow(visibleDates: [tail])
      let expectedCount = min(allDates.count, 3 + (step + 1) * 3)
      for _ in 0..<60 where store.pages.count < expectedCount && closedDates.isEmpty {
        try await Task.sleep(for: .milliseconds(15))
      }
      if step == 0 {
        XCTAssertEqual(store.streamDates.count, 6)
      }
    }

    // Scrolling back near the top after opening > 8 pages closes distant runtime docs and prunes pages below viewport.
    store.updateVisibleWindow(visibleDates: [allDates[0], allDates[1]])
    XCTAssertFalse(closedDates.isEmpty)
    for closed in closedDates {
      if let idx = allDates.firstIndex(of: closed), idx > 3 {
        XCTAssertNil(store.pages[closed], "Closed page \(closed) below viewport should be evicted from memory")
      }
    }
  }

  func testTodaySessionSnapshotAvoidsRepeatedSourceReadsAndMatchesMeasuredHeight() {
    let sessions = (0..<25).map { idx in
      SessionItem(id: "s-\(idx)", title: "Session title number \(idx) with enough words to wrap", status: "running", archived: false)
    }
    let state = SessionListState(
      userId: "u-1",
      accountEmail: "u@lody.ai",
      workspaceId: "ws-1",
      loading: false,
      connected: true,
      catalog: SessionCatalog(sessions: sessions)
    )
    var readCount = 0
    let source = SessionSource(changes: [], read: {
      readCount += 1
      return state
    }, write: { _, _, _ in })

    let snapshot = TodaySessionSnapshot(source: source)
    XCTAssertEqual(readCount, 1)

    let traits = UITraitCollection(displayScale: 3)
    for idx in 0..<25 {
      let row = TodayNodeRow(
        id: "n-\(idx)",
        parentId: nil,
        depth: 0,
        text: "Review \u{FFFC} before shipping",
        mentions: [TodayMentionRef(start: 7, kind: "session", id: "s-\(idx)")],
        collapsed: false,
        hasChildren: false,
        descendantCount: 0,
        todo: nil
      )
      let measured = TodayRowCell.measureHeight(
        row: row,
        cellWidth: 390,
        source: source,
        sessionSnapshot: snapshot,
        memberName: { _ in nil },
        traits: traits
      )
      let renderedWithImages = TodayRowRenderer.attributedText(
        for: row,
        source: source,
        sessionSnapshot: snapshot,
        memberName: { _ in nil },
        maxCapsuleWidth: 338,
        traits: traits,
        includeImages: true
      )
      let width = TodayRowCell.textWidth(forCellWidth: 390, depth: 0, hasTodo: false)
      let expected = max(
        TodayIndentMetrics.singleLineRowHeight,
        ceil(renderedWithImages.boundingRect(with: CGSize(width: width, height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil).height) + 16
      )
      XCTAssertEqual(measured, expected)
    }

    // Measuring and rendering 25 session-mention rows read `source.state` only once.
    XCTAssertEqual(readCount, 1)
  }

  func testConvertToTaskDisablesSendHandoffAndLeavesNoWindowSnapshot() async {
    let prompt = "- [ ] Fix blurry share image"
    let sendId = "today-convert-handoff-\(UUID().uuidString)"
    defer { ChatSendHandoff.cancel(id: sendId) }

    var params = CreateSessionHostParams()
    params.userId = "u-1"
    params.workspaceId = "ws-plain"

    let service = CreateSessionService(
      options: { _, _ in CreationOptions(sessionId: "s-1", agents: [], capabilities: []) },
      repositories: { _ in [] },
      branches: { _, _, _ in CreateBranches(names: []) },
      readPrefs: { _ in nil },
      writePrefs: { _, _ in },
      put: { _, _, _ in Task {} },
      persistShare: false,
      workspaceMode: { _ in .plaintext }
    )

    let controller = TodayConvertTaskController(
      breadcrumbText: "Today \u{203A} 2026-12-02",
      plainPrompt: prompt,
      promptWithAncestors: nil,
      hostParams: params,
      service: service
    ) { _ in }

    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
    window.rootViewController = controller
    window.makeKeyAndVisible()
    controller.loadViewIfNeeded()

    for _ in 0..<200 {
      window.layoutIfNeeded()
      if controller.composer.window === window, !controller.composer.draftText.isEmpty { break }
      await Task.yield()
    }

    XCTAssertFalse(controller.composer.sendHandoff)
    XCTAssertTrue(controller.composer.window === window, "Expected Convert to Task composer to mount in window")
    XCTAssertEqual(controller.composer.draftText, prompt)

    let subviewsBeforeSend = window.subviews.count
    controller.composer.commitSend(["id": sendId])

    XCTAssertFalse(ChatSendHandoff.isInFlight(id: sendId))
    XCTAssertEqual(window.subviews.count, subviewsBeforeSend)
    XCTAssertEqual(controller.composer.draftText, prompt)
  }

  func testPinnedTodayLayoutGeometryAndBounds() {
    // 11" iPad landscape beside 320 pt sidebar (1194 - 320 = 874 pt).
    let elevenInch = PinnedTodayLayout.resolve(
      containerWidth: 874,
      preferredWidth: PinnedTodayLayout.defaultWidth,
      pinned: true,
      regular: true,
      folded: false,
      panelOpen: false
    )
    XCTAssertTrue(elevenInch.showsColumn)
    XCTAssertEqual(elevenInch.todayWidth, 360)
    XCTAssertEqual(elevenInch.mainWidth, 514)

    // 13" iPad landscape honors a wider stored column width.
    let thirteenInch = PinnedTodayLayout.resolve(
      containerWidth: 1046,
      preferredWidth: 440,
      pinned: true,
      regular: true,
      folded: false,
      panelOpen: false
    )
    XCTAssertTrue(thirteenInch.showsColumn)
    XCTAssertEqual(thirteenInch.todayWidth, 440)
    XCTAssertEqual(thirteenInch.mainWidth, 606)

    // Narrower regular width clamps Today so the main area keeps at least minMainWidth (340 pt).
    let clamped = PinnedTodayLayout.resolve(
      containerWidth: 660,
      preferredWidth: 440,
      pinned: true,
      regular: true,
      folded: false,
      panelOpen: false
    )
    XCTAssertTrue(clamped.showsColumn)
    XCTAssertEqual(clamped.todayWidth, 320)
    XCTAssertEqual(clamped.mainWidth, 340)

    // Below minimumContainerWidth (620 pt), compact, folded, or with Inspector open hides the column.
    XCTAssertFalse(PinnedTodayLayout.resolve(containerWidth: 600, preferredWidth: 360, pinned: true, regular: true, folded: false, panelOpen: false).showsColumn)
    XCTAssertFalse(PinnedTodayLayout.resolve(containerWidth: 874, preferredWidth: 360, pinned: true, regular: false, folded: false, panelOpen: false).showsColumn)
    XCTAssertFalse(PinnedTodayLayout.resolve(containerWidth: 874, preferredWidth: 360, pinned: true, regular: true, folded: true, panelOpen: false).showsColumn)
    XCTAssertFalse(PinnedTodayLayout.resolve(containerWidth: 874, preferredWidth: 360, pinned: true, regular: true, folded: false, panelOpen: true).showsColumn)
  }

  func testPinnedTodayColumnLifecycleOnRegularIPadWindow() throws {
    let suffix = UUID().uuidString
    let plainID = "today-pin-plain-\(suffix)"
    try WorkspaceModePins.shared.observe(plainID, mode: .plaintext)

    let workspace = AuthWorkspace(id: plainID, name: "Plain", slug: "plain", image: nil, contentMode: .plaintext)
    let session = SessionItem(id: "sess-pad-1", title: "iPad Split Session", status: "idle")
    let state = SessionListState(
      userId: "u-1",
      accountEmail: "u@lody.ai",
      workspaceId: plainID,
      workspaces: [workspace],
      catalog: SessionCatalog(sessions: [session])
    )
    let source = SessionSource(changes: [], read: { state }, write: { _, _, _ in })

    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 1194, height: 834))
    let home = HomeController(source: source)
    if #available(iOS 17.0, *) {
      home.traitOverrides.horizontalSizeClass = .regular
    }
    LodyShell.shared.start(in: window, content: home)
    window.layoutIfNeeded()

    // Unpinned by default.
    XCTAssertFalse(home.isShowingPinnedToday)

    // Pin Today on regular iPad width.
    home.setTodayPinned(true)
    window.layoutIfNeeded()
    XCTAssertTrue(TodayPinnedPreferences.loadPinned())
    XCTAssertTrue(home.isShowingPinnedToday)

    func findView(_ id: String, in root: UIView) -> UIView? {
      if root.accessibilityIdentifier == id { return root }
      for child in root.subviews {
        if let hit = findView(id, in: child) { return hit }
      }
      return nil
    }

    let todayView = try XCTUnwrap(findView("ipad-today-pinned", in: window))
    let detailView = try XCTUnwrap(findView("ipad-detail", in: window))
    let todayFrame = todayView.convert(todayView.bounds, to: window)
    let detailFrame = detailView.convert(detailView.bounds, to: window)
    XCTAssertGreaterThanOrEqual(todayFrame.width, PinnedTodayLayout.minTodayWidth)
    XCTAssertLessThanOrEqual(abs(todayFrame.maxX - detailFrame.minX), 1)

    // Opening a session keeps Today pinned beside it and never shows an extra wrapper navigation bar.
    home.openSession(session.id)
    window.layoutIfNeeded()
    XCTAssertTrue(home.isShowingPinnedToday)
    XCTAssertNotNil(findView("ipad-today-pinned", in: window))
    let detailHeader = try XCTUnwrap(findView("chat-page-header", in: window))
    let detailHeaderFrame = detailHeader.convert(detailHeader.bounds, to: window)
    XCTAssertLessThanOrEqual(
      abs(detailHeaderFrame.minY - window.safeAreaInsets.top),
      1,
      "Regular iPad session header must not be pushed down by a wrapper navigation bar"
    )

    // Unpinning hides the column while keeping the open session in the main column.
    home.setTodayPinned(false)
    window.layoutIfNeeded()
    XCTAssertFalse(TodayPinnedPreferences.loadPinned())
    XCTAssertFalse(home.isShowingPinnedToday)
    let expandedDetailFrame = detailView.convert(detailView.bounds, to: window)
    XCTAssertGreaterThan(expandedDetailFrame.width, detailFrame.width + 200)
  }

  func testCompactSessionDoesNotShowDuplicateNavigationBarAbovePageHeader() throws {
    let suffix = UUID().uuidString
    let plainID = "compact-nav-plain-\(suffix)"
    try WorkspaceModePins.shared.observe(plainID, mode: .plaintext)

    let workspace = AuthWorkspace(id: plainID, name: "Plain", slug: "plain", image: nil, contentMode: .plaintext)
    let session = SessionItem(id: "sess-compact-1", title: "Compact Session", status: "idle")
    let state = SessionListState(
      userId: "u-1",
      accountEmail: "u@lody.ai",
      workspaceId: plainID,
      workspaces: [workspace],
      catalog: SessionCatalog(sessions: [session])
    )
    let source = SessionSource(changes: [], read: { state }, write: { _, _, _ in })

    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
    let home = HomeController(source: source)
    if #available(iOS 17.0, *) {
      home.traitOverrides.horizontalSizeClass = .compact
    }
    LodyShell.shared.start(in: window, content: home)
    window.layoutIfNeeded()

    UIView.performWithoutAnimation {
      home.openSession(session.id)
      window.layoutIfNeeded()
    }
    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    window.layoutIfNeeded()

    func allControllers(from root: UIViewController) -> [UIViewController] {
      [root] + root.children.flatMap(allControllers)
    }

    func findView(_ id: String, in root: UIView) -> UIView? {
      if root.accessibilityIdentifier == id { return root }
      for child in root.subviews {
        if let hit = findView(id, in: child) { return hit }
      }
      return nil
    }

    let navControllers = allControllers(from: home).compactMap { $0 as? UINavigationController }
    let visibleNavBars = navControllers.filter { nav in
      nav.view.window != nil && !nav.isNavigationBarHidden && !nav.navigationBar.isHidden
    }
    let debugDesc = visibleNavBars.map { nav in
      "\(type(of: nav))(hidden=\(nav.isNavigationBarHidden), vcs=\(nav.viewControllers.map { "\(type(of: $0))" }), barFrame=\(nav.navigationBar.convert(nav.navigationBar.bounds, to: window)))"
    }.joined(separator: "; ")

    let pageHeader = try XCTUnwrap(findView("chat-page-header", in: window))
    let headerFrame = pageHeader.convert(pageHeader.bounds, to: window)
    let sessionVC = try XCTUnwrap(allControllers(from: home).compactMap { $0 as? SessionController }.first)
    let compactNav = try XCTUnwrap(navControllers.compactMap { $0 as? HomeCompactNavigation }.first)
    let detailColumn = try XCTUnwrap(navControllers.compactMap { $0 as? PinnedTodayColumnNavigation }.first)
    let secondaryNav = try XCTUnwrap(sessionVC.navigationController)

    XCTAssertTrue(
      compactNav.isNavigationBarHidden,
      "HomeCompactNavigation bar must stay hidden for SessionController; visibleNavBars=\(debugDesc)"
    )
    XCTAssertTrue(detailColumn.isNavigationBarHidden, "PinnedTodayColumnNavigation bar must always stay hidden")
    XCTAssertTrue(
      visibleNavBars.isEmpty,
      "No UINavigationBar should be visible above SessionController's page-owned header: \(debugDesc)"
    )
    XCTAssertLessThanOrEqual(
      abs(headerFrame.minY - window.safeAreaInsets.top),
      1,
      "SessionController pageHeader was pushed down (y=\(headerFrame.minY) vs safeTop=\(window.safeAreaInsets.top)); visibleNavBars=\(debugDesc)"
    )
    XCTAssertTrue(
      compactNav.interactivePopGestureRecognizer?.delegate is PageHeaderPopGestureDelegate,
      "Compact swipe-back delegate must stay installed for SessionController"
    )

    // Pushing a nested page inside the session stack must show only secondary's navigation bar
    // and hand edge-swipe back to secondary until popped back to SessionController.
    let childContent = UIViewController()
    let childPage = LodyPageController(
      spec: .init(title: "Details", style: "push", animation: "none", dismissible: true, headerShown: true, headerVariant: "transparent"),
      inSheet: false,
      content: childContent
    )
    UIView.performWithoutAnimation {
      secondaryNav.pushViewController(childPage, animated: false)
      window.layoutIfNeeded()
    }
    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    window.layoutIfNeeded()

    XCTAssertTrue(compactNav.isNavigationBarHidden)
    XCTAssertTrue(detailColumn.isNavigationBarHidden)
    XCTAssertFalse(secondaryNav.isNavigationBarHidden)
    XCTAssertFalse(compactNav.interactivePopGestureRecognizer?.delegate is PageHeaderPopGestureDelegate)

    UIView.performWithoutAnimation {
      secondaryNav.popViewController(animated: false)
      window.layoutIfNeeded()
    }
    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    window.layoutIfNeeded()

    XCTAssertTrue(compactNav.isNavigationBarHidden)
    XCTAssertTrue(detailColumn.isNavigationBarHidden)
    XCTAssertTrue(secondaryNav.isNavigationBarHidden)
    XCTAssertTrue(compactNav.interactivePopGestureRecognizer?.delegate is PageHeaderPopGestureDelegate)
  }
}
