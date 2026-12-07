import UIKit
import XCTest
@testable import LodyKit

@MainActor
private final class InlineCompletionDataSource: UICollectionViewDiffableDataSource<String, String> {
  var depth = 0
  var nestedApply = false
  var onFirstCompletion: (() -> Void)?
  var onSecondCompletion: (() -> Void)?
  var applications = 0

  override func apply(
    _ snapshot: NSDiffableDataSourceSnapshot<String, String>,
    animatingDifferences: Bool = true,
    completion: (() -> Void)? = nil
  ) {
    depth += 1
    nestedApply = nestedApply || depth > 1
    applications += 1
    let application = applications
    // UIKit permits an inline completion. Force that timing while still applying
    // the real snapshot to UIKit, so the regression does not depend on scheduling.
    super.apply(snapshot, animatingDifferences: false)
    if application == 1 { onFirstCompletion?() }
    completion?()
    if application == 2 { onSecondCompletion?() }
    depth -= 1
  }
}

@MainActor
final class ChatSnapshotReentrancyTests: XCTestCase {
  func testInlineSnapshotCompletionDefersReentrantUpdate() async throws {
    let view = LodyChatView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
    view.collection.register(UICollectionViewCell.self, forCellWithReuseIdentifier: "test")
    let source = InlineCompletionDataSource(collectionView: view.collection) { collection, index, _ in
      collection.dequeueReusableCell(withReuseIdentifier: "test", for: index)
    }
    view.dataSource = source
    let first = try entries("first")
    let latest = try entries("latest")
    view.transcript.entries = first
    let completed = expectation(description: "queued snapshot committed")
    var enteredCompletion = false
    source.onFirstCompletion = {
      enteredCompletion = true
      XCTAssertTrue(view.applying)
      view.transcript.entries = latest
      view.applyRows()
      XCTAssertTrue(view.needsApply)
    }
    source.onSecondCompletion = { completed.fulfill() }
    view.applyRows()
    XCTAssertTrue(enteredCompletion, "The test must inject its update inside the first apply")
    await fulfillment(of: [completed], timeout: 5)
    XCTAssertFalse(source.nestedApply, "A completion must not start another snapshot before apply returns")
    let actual = source.snapshot().itemIdentifiers.compactMap { view.rows[$0]?.text }
    XCTAssertTrue(actual.contains("latest"), "The queued snapshot must contain the newest transcript")
    XCTAssertFalse(actual.contains("first"))
  }

  func testCompactSheetAndProcessBackgroundFollowSystemGlassSupport() {
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
    let spec = ShellPageSpec(
      title: "Activity", style: "formSheet", animation: "none",
      dismissible: true, headerShown: true, headerVariant: "transparent"
    )
    let page = LodyPageController(spec: spec, inSheet: true, content: UIViewController())
    let navigation = UINavigationController(rootViewController: page)
    navigation.modalPresentationStyle = .formSheet
    window.rootViewController = navigation
    window.makeKeyAndVisible()
    page.loadViewIfNeeded()
    page.beginAppearanceTransition(true, animated: false)
    page.endAppearanceTransition()

    let chat = LodyChatView(frame: window.bounds)
    window.addSubview(chat)
    chat.setProcessEntryID("entry-1")

    let lightTraits = UITraitCollection(userInterfaceStyle: .light)
    let darkTraits = UITraitCollection(userInterfaceStyle: .dark)

    if #available(iOS 26.0, *) {
      XCTAssertEqual(page.view.backgroundColor, .clear)
      XCTAssertNil(page.navigationItem.standardAppearance?.backgroundEffect)
      XCTAssertEqual(chat.backgroundColor, .clear)
    } else {
      for traits in [lightTraits, darkTraits] {
        var pageAlpha: CGFloat = 0
        page.view.backgroundColor?.resolvedColor(with: traits).getRed(nil, green: nil, blue: nil, alpha: &pageAlpha)
        XCTAssertGreaterThan(pageAlpha, 0.99)
      }
      XCTAssertNil(page.navigationItem.scrollEdgeAppearance?.backgroundEffect)
      XCTAssertNotNil(page.navigationItem.standardAppearance?.backgroundEffect)

      XCTAssertEqual(
        chat.backgroundColor?.resolvedColor(with: lightTraits),
        UIColor.lodyBackground.resolvedColor(with: lightTraits)
      )
      XCTAssertEqual(
        chat.backgroundColor?.resolvedColor(with: darkTraits),
        UIColor.lodyBackground.resolvedColor(with: darkTraits)
      )
    }

    let overlaySpec = ShellPageSpec(
      title: "Overlay", style: "overFullScreen", animation: "none",
      dismissible: true, headerShown: false, headerVariant: "transparent"
    )
    let overlay = LodyPageController(spec: overlaySpec, inSheet: true, content: UIViewController())
    let overlayNav = UINavigationController(rootViewController: overlay)
    overlayNav.modalPresentationStyle = .overFullScreen
    window.rootViewController = overlayNav
    overlay.loadViewIfNeeded()
    overlay.beginAppearanceTransition(true, animated: false)
    overlay.endAppearanceTransition()
    XCTAssertEqual(overlay.view.backgroundColor, .clear)
  }

  private func entries(_ text: String) throws -> [ChatEntry] {
    let json = """
    [{"id":"message","role":"user","status":"completed","finished":true,
      "items":[{"itemId":"text","type":"text","text":"\(text)"}]}]
    """
    return try JSONDecoder().decode([ChatEntry].self, from: Data(json.utf8))
  }

  func testLiveStatusEnvelopeParsingAndLabelsCoverIntermediateStages() async throws {
    let envelope = SessionEnvelope.prepare("""
    {"v":1,"status":"live","revision":4,"liveStatus":{"type":"initializing","stage":"resuming","detail":"Resuming agent session"},"entries":[]}
    """)
    XCTAssertEqual(
      envelope?.liveStatus,
      SessionLiveStatus(type: "initializing", stage: "resuming", detail: "Resuming agent session")
    )
    XCTAssertEqual(
      SessionLiveStatusLabel.text(for: envelope?.liveStatus),
      String(localized: "native.chat.liveStatus.resuming", bundle: .lody)
    )
    XCTAssertEqual(
      SessionLiveStatusLabel.text(for: SessionLiveStatus(type: "initializing", stage: "acp", detail: "Starting agent process")),
      String(localized: "native.chat.liveStatus.startingAgent", bundle: .lody)
    )
    XCTAssertEqual(
      SessionLiveStatusLabel.text(for: SessionLiveStatus(type: "initializing", stage: "git-clone", detail: "Cloning repository")),
      String(localized: "native.chat.liveStatus.cloningRepo", bundle: .lody)
    )
    XCTAssertEqual(
      SessionLiveStatusLabel.text(for: SessionLiveStatus(type: "initializing", stage: "git-clone", detail: "Preparing worktree")),
      String(localized: "native.chat.liveStatus.preparingWorktree", bundle: .lody)
    )
    XCTAssertEqual(
      SessionLiveStatusLabel.text(for: SessionLiveStatus(
        type: "initializing",
        stage: "git-clone",
        detail: #"lody-project-prep:{"step":"member","done":1,"total":3,"path":"apps/web"}"#
      )),
      String.localizedStringWithFormat(
        String(localized: "native.chat.liveStatus.projectPrep.member", bundle: .lody),
        1, 3, "apps/web"
      )
    )
    XCTAssertEqual(
      SessionLiveStatusLabel.text(for: SessionLiveStatus(type: "initializing", stage: "managed-runtime", detail: "Downloading Codex runtime 42%")),
      "Downloading Codex runtime 42%"
    )
    XCTAssertEqual(
      SessionLiveStatusLabel.text(for: SessionLiveStatus(type: "running", phase: "finalizing")),
      String(localized: "native.chat.liveStatus.finalizing", bundle: .lody)
    )
    XCTAssertNil(SessionLiveStatusLabel.text(for: SessionLiveStatus(type: "running")))
    XCTAssertEqual(ChatOverlay.slot(connection: "connecting"), .connecting)
    XCTAssertEqual(ChatOverlay.slot(connection: "connecting", liveStatus: "Resuming session…"), .progress("Resuming session…"))

    let view = LodyChatView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
    view.collection.register(UICollectionViewCell.self, forCellWithReuseIdentifier: "test")
    let source = InlineCompletionDataSource(collectionView: view.collection) { collection, index, _ in
      collection.dequeueReusableCell(withReuseIdentifier: "test", for: index)
    }
    let cleared = expectation(description: "live status row cleared")
    source.onSecondCompletion = { cleared.fulfill() }
    view.dataSource = source
    view.transcript.entries = try entries("continue please")
    view.setLiveStatusLabel("Starting agent process…")
    XCTAssertEqual(view.rows["__live_status__:duration"]?.text, "Starting agent process…")
    view.setLiveStatusLabel(nil)
    await fulfillment(of: [cleared], timeout: 5)
    XCTAssertNil(view.rows["__live_status__:duration"])
  }

  func testCellProviderNeverReturnsNilWhenRowIsMissingOrRetiring() async throws {
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
    let view = LodyChatView(frame: window.bounds)
    window.addSubview(view)
    window.makeKeyAndVisible()
    await waitForApplyToSettle(view)
    view.transcript.entries = try runningTurnEntries(finished: false, endedAt: nil)
    view.applyRows()
    await waitForApplyToSettle(view)
    view.layoutIfNeeded()
    view.collection.layoutIfNeeded()

    let existingPath = try XCTUnwrap(view.dataSource.indexPath(for: "a1:t1"))
    let outgoingRow = try XCTUnwrap(view.rows["a1:t1"])

    // Simulate UIKit querying an outgoing row after `rows` dropped it while `retiringRows` still holds it.
    view.retiringRows = ["a1:t1": outgoingRow]
    view.rows.removeValue(forKey: "a1:t1")
    let retiringCell = view.dataSource.collectionView(view.collection, cellForItemAt: existingPath)
    XCTAssertTrue(retiringCell is ChatMarkdownCell)

    // Even when a row is absent from both `rows` and `retiringRows`, cellProvider must return a valid fallback cell.
    view.retiringRows.removeAll()
    let fallbackCell = view.dataSource.collectionView(view.collection, cellForItemAt: existingPath)
    XCTAssertEqual(fallbackCell.reuseIdentifier, "fallback")
  }

  func testUserRowGainingAttachmentsReloadsInsteadOfReconfiguringAcrossCellRegistrations() async throws {
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
    let view = LodyChatView(frame: window.bounds)
    window.addSubview(view)
    window.makeKeyAndVisible()
    await waitForApplyToSettle(view)

    let textOnlyJSON = """
    [{"id":"u1","role":"user","status":"completed","finished":true,
      "items":[{"itemId":"t1","type":"text","text":"hello"}]}]
    """
    view.transcript.entries = try JSONDecoder().decode([ChatEntry].self, from: Data(textOnlyJSON.utf8))
    view.applyRows()
    await waitForApplyToSettle(view)
    view.collection.layoutIfNeeded()
    let initialPath = try XCTUnwrap(view.dataSource.indexPath(for: "u1:user"))
    XCTAssertTrue(view.collection.cellForItem(at: initialPath) is ChatCell)

    // The same row ID (`u1:user`) switches from `"user"` (`ChatCell`) to `"attachments"` (`ChatMessageAttachmentsCell`).
    let withImageJSON = """
    [{"id":"u1","role":"user","status":"completed","finished":true,
      "items":[
        {"itemId":"img1","type":"image","image":{"id":"i1","fileName":"photo.png","width":100,"height":100}},
        {"itemId":"t1","type":"text","text":"hello"}
      ]}]
    """
    view.transcript.entries = try JSONDecoder().decode([ChatEntry].self, from: Data(withImageJSON.utf8))
    view.applyRows()
    await waitForApplyToSettle(view)
    view.collection.layoutIfNeeded()
    let updatedPath = try XCTUnwrap(view.dataSource.indexPath(for: "u1:user"))
    XCTAssertTrue(view.collection.cellForItem(at: updatedPath) is ChatMessageAttachmentsCell)
    XCTAssertNotNil(view.dataSource.indexPath(for: "u1:user-text"))
  }

  func testBulkSyncAndLiveFoldCompletionSurviveSectionChangeAndAttachmentContextUpdate() async throws {
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
    let view = LodyChatView(frame: window.bounds)
    window.addSubview(view)
    window.makeKeyAndVisible()
    await waitForApplyToSettle(view)

    // Initial cached frame: running assistant turn with a duration row in section `u1:duration`.
    view.transcript.entries = try runningTurnEntries(finished: false, endedAt: nil)
    view.applyRows()
    await waitForApplyToSettle(view)
    XCTAssertEqual(view.dataSource.snapshot().sectionIdentifier(containingItem: "a1:t1"), "u1:duration")

    // Attachment context updates must refresh through diffable data source without breaking subsequent applies.
    view.setAttachmentContext(#"{"workspaceId":"ws-1","sessionId":"s-1"}"#)

    // Initial non-animated bulk sync completes the turn without `endedAt`, removing `u1:duration`
    // and moving `a1:t1` from section `u1:duration` to section `a1`.
    view.snapshotEntries = ["u1", "a1"]
    view.transcript.entries = try runningTurnEntries(finished: true, endedAt: nil)
    view.applyRows()
    await waitForApplyToSettle(view)
    XCTAssertTrue(view.retiringRows.isEmpty)
    XCTAssertEqual(view.dataSource.snapshot().sectionIdentifier(containingItem: "a1:t1"), "a1")
    XCTAssertNil(view.dataSource.indexPath(for: "u1:duration"))

    // Live animated fold completion (`catchingUpEntries` empty, `folding == true`) with section move.
    view.transcript.entries = try runningTurnEntries(finished: false, endedAt: nil)
    view.applyRows()
    await waitForApplyToSettle(view)
    XCTAssertEqual(view.dataSource.snapshot().sectionIdentifier(containingItem: "a1:t1"), "u1:duration")

    view.transcript.entries = try runningTurnEntries(finished: true, endedAt: nil)
    view.applyRows()
    await waitForApplyToSettle(view)
    XCTAssertTrue(view.retiringRows.isEmpty)
    XCTAssertEqual(view.dataSource.snapshot().sectionIdentifier(containingItem: "a1:t1"), "a1")
    XCTAssertNil(view.dataSource.indexPath(for: "u1:duration"))

    // Live animated fold completion with `endedAt` keeps section `u1:duration` and absorbs `a1:process`.
    view.transcript.entries = try runningTurnEntries(finished: false, endedAt: nil)
    view.applyRows()
    await waitForApplyToSettle(view)
    view.transcript.entries = try runningTurnEntries(finished: true, endedAt: 1700000005000)
    view.applyRows()
    await waitForApplyToSettle(view)
    XCTAssertTrue(view.retiringRows.isEmpty)
    XCTAssertEqual(view.dataSource.snapshot().sectionIdentifier(containingItem: "a1:t1"), "u1:duration")
    XCTAssertNil(view.dataSource.indexPath(for: "a1:process"))
  }

  func testMultipleAssistantEntriesAfterOneUserTurnKeepUniqueDurationRowIDs() async throws {
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
    let view = LodyChatView(frame: window.bounds)
    window.addSubview(view)
    window.makeKeyAndVisible()
    await waitForApplyToSettle(view)

    // First assistant reply is linked to u1; second is an autonomous/goal turn with no userTurnId;
    // third explicitly repeats userTurnId = u1. All three must get distinct duration row/section IDs.
    let json = """
    [
      {"id":"u1","role":"user","status":"handled","finished":true,"startedAt":1700000000000,
       "items":[{"itemId":"ut1","type":"text","text":"work on PR #3812"}]},
      {"id":"a1","role":"assistant","status":"completed","finished":true,"userTurnId":"u1",
       "startedAt":1700000001000,"endedAt":1700000005000,
       "items":[{"itemId":"t1","type":"text","text":"First reply."}]},
      {"id":"a2","role":"assistant","status":"running","finished":false,
       "startedAt":1700000060000,
       "items":[{"itemId":"t2","type":"text","text":"Goal continuation running…"}]},
      {"id":"a3","role":"assistant","status":"completed","finished":true,"userTurnId":"u1",
       "startedAt":1700000070000,"endedAt":1700000075000,
       "items":[{"itemId":"t3","type":"text","text":"Second reply for u1."}]},
      {"id":"a4","role":"assistant","status":"running","finished":false,"userTurnId":"u1","holdOpen":true,
       "startedAt":1700000062000,
       "items":[{"itemId":"t4","type":"text","text":"Held-open continuation for u1."}]}
    ]
    """
    let decoded = try PreparedChatEntries.decode(json)
    let now = 1700000068000.0
    let rows = ChatTranscript(entries: decoded).rows(now: now)
    XCTAssertEqual(Set(rows.map(\.id)).count, rows.count)

    let durationRows = rows.filter { $0.kind == "duration" }
    XCTAssertEqual(durationRows.map(\.id), ["u1:duration", "a2:duration", "a3:duration", "a4:duration"])
    // a2, a3, and a4 must measure from their own clocks rather than inheriting u1's timestamp.
    XCTAssertEqual(durationRows[0].workDurationMs, 5_000)
    XCTAssertEqual(durationRows[1].workDurationMs, 8_000)
    XCTAssertEqual(durationRows[2].workDurationMs, 5_000)
    XCTAssertEqual(durationRows[3].workDurationMs, 6_000)

    view.transcript.entries = decoded
    view.applyRows()
    await waitForApplyToSettle(view)
    XCTAssertNil(view.displayError)
    XCTAssertTrue(view.empty.isHidden)
    XCTAssertNotNil(view.dataSource.indexPath(for: "u1:duration"))
    XCTAssertNotNil(view.dataSource.indexPath(for: "a2:duration"))
    XCTAssertNotNil(view.dataSource.indexPath(for: "a3:duration"))
    XCTAssertNotNil(view.dataSource.indexPath(for: "a4:duration"))
    XCTAssertNotNil(view.dataSource.indexPath(for: "a2:t2"))
    XCTAssertNotNil(view.dataSource.indexPath(for: "a4:t4"))
  }

  func testTranscriptDecodeErrorHidesEmptyPromptAndRecoversOnValidSnapshot() async throws {
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
    let view = LodyChatView(frame: window.bounds)
    window.addSubview(view)
    window.makeKeyAndVisible()
    await waitForApplyToSettle(view)

    view.setEmptyText("What would you like to do next?")
    view.setEntries("not valid json", animate: false)
    view.scheduleUpdate()
    let failed = expectation(description: "decode failure surfaced")
    func pollFailure() {
      if view.displayError != nil { failed.fulfill() }
      else { DispatchQueue.main.async(execute: pollFailure) }
    }
    DispatchQueue.main.async(execute: pollFailure)
    await fulfillment(of: [failed], timeout: 5)

    XCTAssertEqual(view.displayError, String(localized: "native.chat.error.transcript", bundle: .lody))
    XCTAssertTrue(view.empty.isHidden, "Empty welcome prompt must stay hidden when displayError is shown")

    let validJSON = """
    [{"id":"u1","role":"user","status":"handled","finished":true,
      "items":[{"itemId":"t1","type":"text","text":"recovered"}]}]
    """
    view.setEntries(validJSON, animate: false)
    view.scheduleUpdate()
    let recovered = expectation(description: "recovered after valid snapshot")
    func pollRecovered() {
      if view.displayError == nil && view.dataSource.indexPath(for: "u1:user") != nil {
        recovered.fulfill()
      } else {
        DispatchQueue.main.async(execute: pollRecovered)
      }
    }
    DispatchQueue.main.async(execute: pollRecovered)
    await fulfillment(of: [recovered], timeout: 5)
    XCTAssertNil(view.displayError)
    XCTAssertTrue(view.empty.isHidden)
  }

  private func runningTurnEntries(finished: Bool, endedAt: Double?) throws -> [ChatEntry] {
    let ended = endedAt.map { ",\"endedAt\":\($0)" } ?? ""
    let json = """
    [
      {"id":"u1","role":"user","status":"completed","finished":true,"startedAt":1700000000000,
       "items":[{"itemId":"ut1","type":"text","text":"help"}]},
      {"id":"a1","role":"assistant","status":"\(finished ? "completed" : "running")","finished":\(finished),"userTurnId":"u1","startedAt":1700000001000\(ended),
       "items":[
         {"itemId":"tool1","type":"tool_call","kind":"read","title":"Read file","status":"completed"},
         {"itemId":"t1","type":"text","text":"Done."}
       ]}
    ]
    """
    return try JSONDecoder().decode([ChatEntry].self, from: Data(json.utf8))
  }

  private func waitForApplyToSettle(_ view: LodyChatView) async {
    let settled = expectation(description: "apply settled")
    func check() {
      if !view.applying && !view.needsApply && !view.needsTextRefresh {
        settled.fulfill()
      } else {
        DispatchQueue.main.async(execute: check)
      }
    }
    DispatchQueue.main.async(execute: check)
    await fulfillment(of: [settled], timeout: 5)
  }
}
