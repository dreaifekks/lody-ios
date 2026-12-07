import UIKit
import XCTest
@testable import LodyKit

@MainActor
private final class LayoutInvalidationSpyFlowLayout: UICollectionViewFlowLayout {
  var invalidationCount = 0

  override func invalidateLayout() {
    invalidationCount += 1
    super.invalidateLayout()
  }

  override func invalidateLayout(with context: UICollectionViewLayoutInvalidationContext) {
    invalidationCount += 1
    super.invalidateLayout(with: context)
  }
}

@MainActor
final class UIAnimationThermalTests: XCTestCase {
  func testChatNumericTextHostPausesModelShinesWhenDetachedAndDisplayInactive() {
    let host = ChatNumericTextHost(frame: CGRect(x: 0, y: 0, width: 240, height: 24))
    let text = NSAttributedString(string: "Running 2 commands", attributes: [
      .font: UIFont.systemFont(ofSize: 13),
      .foregroundColor: UIColor.secondaryLabel,
    ])

    // Detached host keeps desiredShines without ticking model.shines.
    host.apply(text: text, animated: false, shines: true)
    XCTAssertTrue(host.desiredShines)
    XCTAssertFalse(host.model.shines)

    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
    window.makeKeyAndVisible()
    window.addSubview(host)
    XCTAssertTrue(host.model.shines)

    // Offscreen collection cell pause (`didEndDisplaying` -> `setDisplayActive(false)`).
    host.setDisplayActive(false)
    XCTAssertTrue(host.desiredShines)
    XCTAssertFalse(host.model.shines)

    // Scrolling back onscreen (`willDisplay` -> `setDisplayActive(true)`).
    host.setDisplayActive(true)
    XCTAssertTrue(host.model.shines)

    // Detaching from window pauses again; re-attaching resumes.
    host.removeFromSuperview()
    XCTAssertFalse(host.model.shines)
    window.addSubview(host)
    XCTAssertTrue(host.model.shines)

    host.reset()
    XCTAssertFalse(host.desiredShines)
    XCTAssertFalse(host.model.shines)
  }

  func testLodyStatusGlyphViewStopsSpinningWhenHidden() {
    XCTAssertTrue(LodyStatusGlyphView.rotates(kind: .live, reduceMotion: false, inWindow: true))
    XCTAssertFalse(LodyStatusGlyphView.rotates(kind: .live, reduceMotion: false, inWindow: true, isHidden: true))

    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 120, height: 120))
    window.makeKeyAndVisible()

    let glyph = LodyStatusGlyphView(kind: .live)
    glyph.frame = CGRect(x: 0, y: 0, width: 14, height: 14)
    window.addSubview(glyph)
    glyph.layoutIfNeeded()

    func isSpinning(_ view: UIView) -> Bool {
      view.layer.sublayers?.contains { ($0.animationKeys() ?? []).contains("lody.spin") } == true
    }

    if !UIAccessibility.isReduceMotionEnabled {
      XCTAssertTrue(isSpinning(glyph))
      glyph.isHidden = true
      XCTAssertFalse(isSpinning(glyph))
      glyph.isHidden = false
      XCTAssertTrue(isSpinning(glyph))
    }

    // ConversationTreeRow hides its `.live` glyph underneath `LodyWorkingGrid`; the hidden glyph must not spin.
    let treeRow = ConversationTreeRow(frame: CGRect(x: 0, y: 0, width: 300, height: 44))
    window.addSubview(treeRow)
    treeRow.glyph.kind = .live
    treeRow.layoutSubviews()
    XCTAssertTrue(treeRow.glyph.isHidden)
    XCTAssertFalse(isSpinning(treeRow.glyph))
  }

  func testWorkDurationTimerUpdatesDurationTextWithoutInvalidatingCollectionLayout() async throws {
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
    let view = LodyChatView(frame: window.bounds)
    let spyLayout = LayoutInvalidationSpyFlowLayout()
    spyLayout.minimumLineSpacing = 0
    spyLayout.minimumInteritemSpacing = 0
    spyLayout.sectionInset = UIEdgeInsets(
      top: ChatReadingColumn.sectionTop,
      left: ChatReadingColumn.cellMargin,
      bottom: ChatReadingColumn.sectionBottom,
      right: ChatReadingColumn.cellMargin
    )
    view.collection.collectionViewLayout = spyLayout
    window.addSubview(view)
    window.makeKeyAndVisible()
    await waitForApplyToSettle(view)

    let json = """
    [
      {"id":"u1","role":"user","status":"handled","finished":true,"startedAt":1700000000000,
       "items":[{"itemId":"ut1","type":"text","text":"Check overheating"}]},
      {"id":"a1","role":"assistant","status":"running","finished":false,"userTurnId":"u1",
       "startedAt":1700000001000,
       "items":[{"itemId":"t1","type":"text","text":"Working..."}]}
    ]
    """
    view.transcript.entries = try PreparedChatEntries.decode(json)
    view.applyRows()
    await waitForApplyToSettle(view)
    view.layoutIfNeeded()
    view.collection.layoutIfNeeded()

    let durationID = "u1:duration"
    let initialRow = try XCTUnwrap(view.rows[durationID])
    let baseline = try XCTUnwrap(view.workDurationBaselines[durationID])
    let indexPath = try XCTUnwrap(view.dataSource.indexPath(for: durationID))
    let cell = try XCTUnwrap(view.collection.cellForItem(at: indexPath) as? ChatCell)
    XCTAssertEqual(cell.processTitle.text, initialRow.text)

    if UIApplication.shared.applicationState == .active {
      XCTAssertNotNil(view.workDurationTimer)
    }

    spyLayout.invalidationCount = 0
    let changed = view.tickWorkDuration(now: baseline.projectedAt + 5_000)
    XCTAssertTrue(changed)
    let updatedRow = try XCTUnwrap(view.rows[durationID])
    XCTAssertNotEqual(updatedRow.text, initialRow.text)
    XCTAssertEqual(cell.processTitle.text, updatedRow.text)
    XCTAssertEqual(spyLayout.invalidationCount, 0)

    NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
    XCTAssertNil(view.workDurationTimer)
  }

  func testChatFadeLabelViewCapsShineAt30FpsAndPausesOffscreenOrInactive() {
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 120))
    window.makeKeyAndVisible()
    let label = ChatFadeLabelView(frame: CGRect(x: 0, y: 0, width: 300, height: 30))
    label.attributedText = NSAttributedString(string: "Streaming response", attributes: [
      .font: UIFont.systemFont(ofSize: 15),
    ])
    window.addSubview(label)
    label.setShine(true)

    if UIApplication.shared.applicationState == .active && !UIAccessibility.isReduceMotionEnabled {
      XCTAssertNotNil(label.timer)
      XCTAssertEqual(label.timerInterval, 1.0 / 30, accuracy: 0.0001)

      label.setDisplayActive(false)
      XCTAssertNil(label.timer)

      label.setDisplayActive(true)
      XCTAssertNotNil(label.timer)

      NotificationCenter.default.post(name: UIApplication.willResignActiveNotification, object: nil)
      XCTAssertNil(label.timer)

      NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
      XCTAssertNotNil(label.timer)
    }

    label.removeFromSuperview()
    XCTAssertNil(label.timer)
  }

  func testSimulatorStreamViewSkipsForegroundReconnectWhenOffscreenAndReconnectsOnAttach() {
    let streamID = "thermal-test-\(UUID().uuidString)"
    let json = """
    {"streamId":"\(streamID)","url":"https://127.0.0.1:1/stream","udid":"sim-1","name":"iPhone"}
    """
    guard let stream = SimulatorStreamView.shared(json) else {
      XCTFail("Expected SimulatorStreamView")
      return
    }
    defer { stream.stop() }
    XCTAssertTrue(stream.hasActiveConnection)

    stream.handleDidEnterBackground()
    XCTAssertFalse(stream.hasActiveConnection)

    // Detached offscreen stream must NOT reconnect on foreground.
    stream.handleWillEnterForeground()
    XCTAssertFalse(stream.hasActiveConnection)

    // Attaching to a window reconnects lazily.
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
    window.makeKeyAndVisible()
    window.addSubview(stream)
    XCTAssertTrue(stream.hasActiveConnection)

    // Reconnecting on foreground succeeds when attached to a window.
    stream.handleDidEnterBackground()
    XCTAssertFalse(stream.hasActiveConnection)
    stream.handleWillEnterForeground()
    XCTAssertTrue(stream.hasActiveConnection)
  }

  private func waitForApplyToSettle(_ view: LodyChatView) async {
    let deadline = Date().addingTimeInterval(5)
    while (view.applying || view.needsApply) && Date() < deadline {
      await Task.yield()
    }
  }
}
