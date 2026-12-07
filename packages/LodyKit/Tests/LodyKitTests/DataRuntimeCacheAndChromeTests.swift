import Foundation
import UIKit
import XCTest
@testable import LodyKit

@MainActor
final class DataRuntimeCacheAndChromeTests: XCTestCase {
  private func makeTempStore() -> (store: LocalStore, dir: URL) {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("lody-cache-tests-\(UUID().uuidString)")
    let store = LocalStore(url: dir.appendingPathComponent("catalog.sqlite"))
    return (store, dir)
  }

  private func sessionKey(userId: String = "user-1", workspace: String = "ws-1", id: String) throws -> String {
    let data = try JSONSerialization.data(withJSONObject: [userId, workspace, id], options: [.withoutEscapingSlashes])
    return "session:" + String(decoding: data, as: UTF8.self)
  }

  private func drainLocalStoreQueue() async {
    await withCheckedContinuation { continuation in
      LocalStore.queue.async { continuation.resume() }
    }
  }

  private func makeEnvelope(entries: [[String: Any]]) throws -> String {
    let object: [String: Any] = ["v": 1, "entries": entries]
    let data = try JSONSerialization.data(withJSONObject: object)
    return String(decoding: data, as: UTF8.self)
  }

  func testPerSessionWriteCoalescingAndImmediateFlushes() async throws {
    let (store, dir) = makeTempStore()
    defer { try? FileManager.default.removeItem(at: dir) }

    let runtime = DataRuntime(localStore: store, sessionCacheDebounceNanoseconds: 80_000_000)
    runtime.workspace = "ws-1"
    runtime.userId = "user-1"
    runtime.generation = 1

    // 1. First initial sync of a session caches immediately without waiting for debounce.
    runtime.receiveSession("s1", session: #"{"v":1,"rev":0}"#, synced: true, work: nil, active: true)
    XCTAssertEqual(runtime.sessionWriteDispatchCount, 1)
    XCTAssertEqual(runtime.pendingSessionWriteCount, 0)
    await drainLocalStoreQueue()
    XCTAssertEqual(try store.read(sessionKey(id: "s1")), #"{"v":1,"rev":0}"#)

    // 2. Burst of 20 streaming updates collapses into one debounced write with the latest payload.
    for idx in 1...20 {
      runtime.receiveSession(
        "s1",
        session: #"{"v":1,"rev":\#(idx)}"#,
        synced: true,
        work: ("w1", "receiving"),
        active: true
      )
    }
    XCTAssertEqual(runtime.sessionWriteDispatchCount, 1)
    XCTAssertEqual(runtime.pendingSessionWriteCount, 1)

    try await Task.sleep(nanoseconds: 140_000_000)
    XCTAssertEqual(runtime.sessionWriteDispatchCount, 2)
    XCTAssertEqual(runtime.pendingSessionWriteCount, 0)
    await drainLocalStoreQueue()
    XCTAssertEqual(try store.read(sessionKey(id: "s1")), #"{"v":1,"rev":20}"#)

    // 3. Session finishing work (completed via sessionCache progress event with nil session) flushes immediately.
    runtime.receiveSession("s1", session: #"{"v":1,"rev":21}"#, synced: true, work: ("w1", "receiving"), active: true)
    XCTAssertEqual(runtime.sessionWriteDispatchCount, 2)
    XCTAssertEqual(runtime.pendingSessionWriteCount, 1)
    runtime.receiveSession("s1", session: nil, synced: nil, work: ("w1", "completed"), active: false)
    XCTAssertEqual(runtime.sessionWriteDispatchCount, 3)
    XCTAssertEqual(runtime.pendingSessionWriteCount, 0)
    await drainLocalStoreQueue()
    XCTAssertEqual(try store.read(sessionKey(id: "s1")), #"{"v":1,"rev":21}"#)

    // 3b. Transitioning work from active ("receiving") to nil also flushes immediately.
    runtime.receiveSession("s1", session: #"{"v":1,"rev":210}"#, synced: true, work: ("w1b", "receiving"), active: true)
    XCTAssertEqual(runtime.pendingSessionWriteCount, 1)
    runtime.receiveSession("s1", session: #"{"v":1,"rev":211}"#, synced: true, work: nil, active: true)
    XCTAssertEqual(runtime.sessionWriteDispatchCount, 4)
    XCTAssertEqual(runtime.pendingSessionWriteCount, 0)
    await drainLocalStoreQueue()
    XCTAssertEqual(try store.read(sessionKey(id: "s1")), #"{"v":1,"rev":211}"#)

    // 4. closeSession flushes any pending debounced write immediately.
    runtime.receiveSession("s1", session: #"{"v":1,"rev":22}"#, synced: true, work: ("w2", "receiving"), active: true)
    XCTAssertEqual(runtime.pendingSessionWriteCount, 1)
    runtime.closeSession("s1")
    XCTAssertEqual(runtime.sessionWriteDispatchCount, 5)
    XCTAssertEqual(runtime.pendingSessionWriteCount, 0)
    await drainLocalStoreQueue()
    XCTAssertEqual(try store.read(sessionKey(id: "s1")), #"{"v":1,"rev":22}"#)

    // 5. didEnterBackgroundNotification flushes pending writes across multiple sessions immediately.
    runtime.receiveSession("s2", session: #"{"v":1,"rev":0}"#, synced: true, work: nil, active: false)
    XCTAssertEqual(runtime.sessionWriteDispatchCount, 6)
    runtime.receiveSession("s1", session: #"{"v":1,"rev":23}"#, synced: true, work: ("w3", "receiving"), active: true)
    runtime.receiveSession("s2", session: #"{"v":1,"rev":1}"#, synced: true, work: ("w4", "receiving"), active: false)
    XCTAssertEqual(runtime.pendingSessionWriteCount, 2)
    NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
    XCTAssertEqual(runtime.sessionWriteDispatchCount, 8)
    XCTAssertEqual(runtime.pendingSessionWriteCount, 0)
    await drainLocalStoreQueue()
    XCTAssertEqual(try store.read(sessionKey(id: "s1")), #"{"v":1,"rev":23}"#)
    XCTAssertEqual(try store.read(sessionKey(id: "s2")), #"{"v":1,"rev":1}"#)

    // 6. stop() drops pending writes so sign-out / unsubscribe never writes stale data.
    runtime.receiveSession("s1", session: #"{"v":1,"rev":24}"#, synced: true, work: ("w5", "receiving"), active: true)
    XCTAssertEqual(runtime.pendingSessionWriteCount, 1)
    runtime.stop()
    XCTAssertEqual(runtime.pendingSessionWriteCount, 0)
    try await Task.sleep(nanoseconds: 120_000_000)
    await drainLocalStoreQueue()
    XCTAssertEqual(runtime.sessionWriteDispatchCount, 8)
    XCTAssertEqual(try store.read(sessionKey(userId: "user-1", workspace: "ws-1", id: "s1")), #"{"v":1,"rev":23}"#)
  }

  func testScopeChangeDropsPendingWritesAndGenerationFence() async throws {
    let (store, dir) = makeTempStore()
    defer { try? FileManager.default.removeItem(at: dir) }

    let ws1 = "ws-scope-a-\(UUID().uuidString)"
    let ws2 = "ws-scope-b-\(UUID().uuidString)"
    try WorkspaceModePins.shared.observe(ws1, mode: .plaintext)
    try WorkspaceModePins.shared.observe(ws2, mode: .plaintext)

    let runtime = DataRuntime(localStore: store, sessionCacheDebounceNanoseconds: 80_000_000)
    runtime.backgroundProbe = true
    runtime.start(workspace: ws1, owner: "owner-1", userId: "user-1")
    runtime.receiveSession("s1", session: #"{"v":1,"rev":1}"#, synced: true, work: nil, active: true)
    await drainLocalStoreQueue()
    XCTAssertEqual(try store.read(sessionKey(userId: "user-1", workspace: ws1, id: "s1")), #"{"v":1,"rev":1}"#)

    runtime.receiveSession("s1", session: #"{"v":1,"rev":2}"#, synced: true, work: ("w1", "receiving"), active: true)
    XCTAssertEqual(runtime.pendingSessionWriteCount, 1)

    // Switching workspace cancels and drops the pending write for ws1.
    runtime.start(workspace: ws2, owner: "owner-2", userId: "user-1")
    XCTAssertEqual(runtime.pendingSessionWriteCount, 0)
    try await Task.sleep(nanoseconds: 120_000_000)
    await drainLocalStoreQueue()
    XCTAssertEqual(try store.read(sessionKey(userId: "user-1", workspace: ws1, id: "s1")), #"{"v":1,"rev":1}"#)

    // LocalStore generation fence drops stale writes after clear().
    let staleGen = store.generation
    try store.clear()
    try store.writeSession(#"{"v":1,"rev":99}"#, userId: "user-1", workspace: ws2, id: "s1", generation: staleGen)
    XCTAssertNil(try store.read(sessionKey(userId: "user-1", workspace: ws2, id: "s1")))
    runtime.stop()
  }

  func testHeartbeatTimerDisarmsInBackgroundAndRearmsInForeground() throws {
    let (store, dir) = makeTempStore()
    defer { try? FileManager.default.removeItem(at: dir) }

    let ws = "ws-timer-\(UUID().uuidString)"
    try WorkspaceModePins.shared.observe(ws, mode: .plaintext)

    let runtime = DataRuntime(localStore: store)
    runtime.backgroundProbe = true
    runtime.start(workspace: ws, owner: "owner-1", userId: "user-1")
    XCTAssertTrue(runtime.isTimerArmed)

    runtime.enterBackground()
    XCTAssertTrue(runtime.backgrounded)
    XCTAssertFalse(runtime.isTimerArmed)

    runtime.resumeFromBackground()
    XCTAssertFalse(runtime.backgrounded)
    XCTAssertTrue(runtime.isTimerArmed)

    runtime.stop()
    XCTAssertFalse(runtime.isTimerArmed)
  }

  func testLocalStoreWriteSessionProseOptimizationAndCorrectness() throws {
    let (store, dir) = makeTempStore()
    defer { try? FileManager.default.removeItem(at: dir) }

    let first = try makeEnvelope(entries: [
      [
        "id": "e1",
        "role": "assistant",
        "items": [
          ["itemId": "t1", "type": "text", "text": "Alpha **needle** summary"],
          ["itemId": "th1", "type": "thought", "text": "Internal reasoning step"],
        ],
      ],
    ])
    try store.writeSession(first, userId: "u1", workspace: "w1", id: "s1")
    XCTAssertEqual(store.proseIndexMutationCount, 1)

    // Rewriting with identical prose (only non-prose field changed) skips session_prose mutations.
    let sameProseObject: [String: Any] = [
      "v": 1,
      "usage": ["totalTokens": 42],
      "entries": [
        [
          "id": "e1",
          "role": "assistant",
          "items": [
            ["itemId": "t1", "type": "text", "text": "Alpha **needle** summary"],
            ["itemId": "th1", "type": "thought", "text": "Internal reasoning step"],
          ],
        ],
      ],
    ]
    let sameProse = String(decoding: try JSONSerialization.data(withJSONObject: sameProseObject), as: UTF8.self)
    try store.writeSession(sameProse, userId: "u1", workspace: "w1", id: "s1")
    XCTAssertEqual(store.proseIndexMutationCount, 1)

    // Appending a new turn updates search index without rewriting earlier rows.
    let appended = try makeEnvelope(entries: [
      [
        "id": "e1",
        "role": "assistant",
        "items": [
          ["itemId": "t1", "type": "text", "text": "Alpha **needle** summary"],
          ["itemId": "th1", "type": "thought", "text": "Internal reasoning step"],
        ],
      ],
      [
        "id": "e2",
        "role": "assistant",
        "items": [
          ["itemId": "p1", "type": "proposed_plan", "markdown": "Second lighthouse plan", "status": "completed"],
        ],
      ],
    ])
    try store.writeSession(appended, userId: "u1", workspace: "w1", id: "s1")
    XCTAssertEqual(store.proseIndexMutationCount, 2)

    let hit1 = try store.searchInbox(userID: "u1", workspaceID: "w1", query: "needle")["sessions"] as? [[String: Any]] ?? []
    XCTAssertEqual(hit1.count, 1)
    let hit2 = try store.searchInbox(userID: "u1", workspaceID: "w1", query: "lighthouse")["sessions"] as? [[String: Any]] ?? []
    XCTAssertEqual(hit2.count, 1)

    // Editing/replacing prose removes old hits and keeps new hits.
    let replaced = try makeEnvelope(entries: [
      [
        "id": "e1",
        "role": "assistant",
        "items": [
          ["itemId": "t1", "type": "text", "text": "Updated **compass** summary"],
        ],
      ],
    ])
    try store.writeSession(replaced, userId: "u1", workspace: "w1", id: "s1")
    XCTAssertEqual(store.proseIndexMutationCount, 3)
    XCTAssertTrue((try store.searchInbox(userID: "u1", workspaceID: "w1", query: "lighthouse")["sessions"] as? [[String: Any]] ?? []).isEmpty)
    XCTAssertEqual((try store.searchInbox(userID: "u1", workspaceID: "w1", query: "compass")["sessions"] as? [[String: Any]] ?? []).count, 1)
  }

  func testInboxChromeNoOpUpdateGuardAndSyncTransitions() throws {
    let wsId = "ws-chrome-\(UUID().uuidString)"
    try WorkspaceModePins.shared.observe(wsId, mode: .plaintext)
    let ws = AuthWorkspace(id: wsId, name: "Workspace", slug: nil, image: nil, contentMode: .plaintext)

    let host = UIViewController()
    _ = UINavigationController(rootViewController: host)
    let content = UIViewController()
    let scrollView = UIScrollView()
    host.addChild(content)
    host.view.addSubview(content.view)
    content.didMove(toParent: host)

    let chrome = InboxChrome()
    chrome.attach(to: host, content: content, scrollView: scrollView)

    let liveModel = InboxChrome.Model(
      accountEmail: "dev@lody.ai",
      workspaces: [ws],
      selected: ws,
      devices: InboxDevices(catalog: SessionCatalog(), presence: .unknown),
      connection: .live
    )

    // First .live update configures workspace once and does NOT rebuild syncPill or layout bar.
    chrome.update(liveModel)
    XCTAssertEqual(chrome.workspaceApplyCount, 1)
    XCTAssertEqual(chrome.syncConfigurationUpdateCount, 0)
    XCTAssertEqual(chrome.syncLayoutPassCount, 0)
    XCTAssertNil(chrome.currentSyncShown)
    XCTAssertFalse(chrome.isWorkspaceCollapsed)
    XCTAssertNil(host.navigationItem.titleView)

    // Repeated identical .live updates are complete no-ops for syncPill and workspace button.
    for _ in 0..<10 {
      chrome.update(liveModel)
    }
    XCTAssertEqual(chrome.workspaceApplyCount, 1)
    XCTAssertEqual(chrome.syncConfigurationUpdateCount, 0)
    XCTAssertEqual(chrome.syncLayoutPassCount, 0)

    // Transition to .syncing updates syncPill and collapses workspace once.
    var syncingModel = liveModel
    syncingModel.connection = .syncing
    chrome.update(syncingModel)
    XCTAssertEqual(chrome.workspaceApplyCount, 2)
    XCTAssertEqual(chrome.syncConfigurationUpdateCount, 1)
    XCTAssertEqual(chrome.syncLayoutPassCount, 1)
    XCTAssertEqual(chrome.currentSyncShown, .syncing)
    XCTAssertTrue(chrome.isWorkspaceCollapsed)
    XCTAssertNotNil(host.navigationItem.titleView)

    // Repeated .syncing updates (even when device summary changes) do not rebuild syncPill or re-layout bar.
    var syncingUpdatedDevices = syncingModel
    let presence = SettingsMachinePresence(state: "live", onlineMachineIds: [])
    syncingUpdatedDevices.devices = InboxDevices(catalog: SessionCatalog(), presence: presence)
    chrome.update(syncingUpdatedDevices)
    chrome.update(syncingUpdatedDevices)
    XCTAssertEqual(chrome.workspaceApplyCount, 3)
    XCTAssertEqual(chrome.syncConfigurationUpdateCount, 1)
    XCTAssertEqual(chrome.syncLayoutPassCount, 1)

    // Transition to .connecting updates syncPill.
    var connectingModel = syncingUpdatedDevices
    connectingModel.connection = .connecting
    chrome.update(connectingModel)
    XCTAssertEqual(chrome.syncConfigurationUpdateCount, 2)
    XCTAssertEqual(chrome.syncLayoutPassCount, 2)
    XCTAssertEqual(chrome.currentSyncShown, .connecting)

    // Transition back to .live shows .recovered briefly, and repeated .live updates during flash stay no-ops.
    var recoveredModel = connectingModel
    recoveredModel.connection = .live
    chrome.update(recoveredModel)
    XCTAssertEqual(chrome.syncConfigurationUpdateCount, 3)
    XCTAssertEqual(chrome.syncLayoutPassCount, 3)
    XCTAssertEqual(chrome.currentSyncShown, .recovered)
    chrome.update(recoveredModel)
    XCTAssertEqual(chrome.syncConfigurationUpdateCount, 3)
    XCTAssertEqual(chrome.syncLayoutPassCount, 3)

    // setDetailTitle uncollapses sync pill while in detail column, and re-collapses when cleared.
    chrome.update(syncingModel)
    XCTAssertTrue(chrome.isWorkspaceCollapsed)
    chrome.setDetailTitle("Schedules")
    XCTAssertFalse(chrome.isWorkspaceCollapsed)
    XCTAssertNil(host.navigationItem.titleView)
    chrome.setDetailTitle(nil)
    XCTAssertTrue(chrome.isWorkspaceCollapsed)
    XCTAssertNotNil(host.navigationItem.titleView)

    // Clearing via update(nil) resets chrome cleanly.
    chrome.update(nil)
    XCTAssertNil(chrome.currentSyncShown)
    XCTAssertFalse(chrome.isWorkspaceCollapsed)
    XCTAssertNil(host.navigationItem.titleView)
    chrome.detach()
  }
}
