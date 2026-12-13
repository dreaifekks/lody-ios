import LodyCore
import UIKit
import XCTest
@testable import LodyKit

@MainActor
final class Hebi8PaTests: XCTestCase {
  private func decodeEntries(_ objects: [[String: Any]]) throws -> [ChatEntry] {
    let data = try JSONSerialization.data(withJSONObject: objects)
    return try JSONDecoder().decode([ChatEntry].self, from: data)
  }

  private func settle(_ chat: LodyChatView) async {
    while chat.applying || chat.needsApply {
      await Task.yield()
    }
  }

  private func makeAttachedChatView() -> (UIWindow, LodyChatView) {
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
    let controller = UIViewController()
    let view = LodyChatView(frame: window.bounds)
    view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    controller.view.addSubview(view)
    window.rootViewController = controller
    window.makeKeyAndVisible()
    view.layoutIfNeeded()
    return (window, view)
  }

  private func waitUntil(
    timeout: TimeInterval = 5,
    condition: @escaping @MainActor () -> Bool
  ) async throws {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() {
      if Date() >= deadline {
        XCTFail("Timed out waiting for chat snapshot condition")
        return
      }
      try await Task.sleep(nanoseconds: 20_000_000)
    }
  }

  func testChronologicalInterleavingOrdersMidRoundUserBetweenSayCalls() async throws {
    let entries = try decodeEntries([
      [
        "id": "u1",
        "role": "user",
        "status": "completed",
        "finished": true,
        "timestamp": "2025-12-11T10:00:00.000Z",
        "paDelivery": "delivered",
        "items": [["itemId": "t1", "type": "text", "text": "Start check"]],
      ],
      [
        "id": "a1",
        "role": "assistant",
        "userTurnId": "u1",
        "status": "completed",
        "finished": true,
        "timestamp": "2025-12-11T10:00:02.000Z",
        "startedAt": 1_765_447_202_000.0,
        "endedAt": 1_765_447_230_000.0,
        "items": [
          [
            "itemId": "say-call-1",
            "type": "tool_call",
            "toolName": "lody_pa_say",
            "isPaSay": true,
            "status": "completed",
            "paSay": [
              "spokeId": "say_1",
              "parts": ["First reply before interjection"],
              "streaming": false,
              "provisional": false,
              "timestampMs": 1_765_447_205_000.0,
            ],
          ],
          [
            "itemId": "say-call-2",
            "type": "tool_call",
            "toolName": "lody_pa_say",
            "isPaSay": true,
            "status": "completed",
            "paSay": [
              "spokeId": "say_2",
              "parts": ["Second reply after interjection"],
              "streaming": false,
              "provisional": false,
              "timestampMs": 1_765_447_220_000.0,
            ],
          ],
        ],
      ],
      [
        "id": "u2",
        "role": "user",
        "status": "completed",
        "finished": true,
        "timestamp": "2025-12-11T10:00:12.000Z",
        "paDelivery": "queued_mid_round",
        "items": [["itemId": "t2", "type": "text", "text": "Mid-round note"]],
      ],
    ])

    let config = ChatPaConfig(enabled: true, style: "telegram", displayName: "Hebi8")
    let projection = PaTranscript.project(entries: entries, config: config)
    XCTAssertTrue(projection.duplicateRowIds.isEmpty)
    XCTAssertEqual(Set(projection.rawRowIds).count, projection.rawRowIds.count)
    let rows = projection.rows
    let bubbleTargets = rows.compactMap { $0.paBubble?.targetId }
    XCTAssertEqual(bubbleTargets, ["u1", "say_1", "u2", "say_2"])
    XCTAssertEqual(
      rows.first { $0.paBubble?.targetId == "u1" }?.paBubble?.timestampMs,
      1_765_447_200_000.0
    )
    XCTAssertEqual(
      rows.first { $0.paBubble?.targetId == "u2" }?.paBubble?.timestampMs,
      1_765_447_212_000.0
    )

    // Verify LodyChatView preserves contiguous section order without regrouping a1 rows together.
    let chat = LodyChatView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
    chat.transcript = ChatTranscript(entries: entries)
    chat.paConfig = config
    await settle(chat)
    let snapshotTargets = chat.dataSource.snapshot().itemIdentifiers.compactMap {
      chat.rows[$0]?.paBubble?.targetId
    }
    XCTAssertEqual(snapshotTargets, ["u1", "say_1", "u2", "say_2"])
  }

  func testConsecutiveSameRoleBubbleGroupingAndProvisionalDedup() throws {
    let entries = try decodeEntries([
      [
        "id": "a1",
        "role": "assistant",
        "status": "completed",
        "finished": true,
        "timestamp": "2025-12-11T10:00:00.000Z",
        "items": [
          [
            "itemId": "call-1",
            "type": "tool_call",
            "toolName": "lody_pa_say",
            "isPaSay": true,
            "status": "completed",
            "paSay": [
              "spokeId": "say_1",
              "parts": ["Part one", "Part two", "Part three"],
              "streaming": false,
              "authoritative": true,
              "timestampMs": 1_765_447_205_000.0,
            ],
          ],
          [
            "itemId": "call-1",
            "type": "tool_call",
            "toolName": "lody_pa_say",
            "isPaSay": true,
            "status": "in_progress",
            "paSay": [
              "spokeId": "say_1",
              "parts": ["Duplicate provisional"],
              "streaming": true,
              "authoritative": false,
              "timestampMs": 1_765_447_204_000.0,
            ],
          ],
        ],
      ],
      [
        "id": "u1",
        "role": "user",
        "status": "completed",
        "finished": true,
        "timestamp": "2025-12-11T10:00:20.000Z",
        "items": [["itemId": "t1", "type": "text", "text": "Thanks!"]],
      ],
    ])

    let config = ChatPaConfig(enabled: true, style: "telegram", displayName: "Hebi8")
    let rows = PaTranscript.rows(entries: entries, config: config)
    let bubbles = rows.compactMap(\.paBubble)
    XCTAssertEqual(bubbles.count, 4)
    XCTAssertEqual(bubbles.map(\.targetId), ["say_1", "say_1:1", "say_1:2", "u1"])
    XCTAssertEqual(bubbles.map(\.groupPosition), [.first, .middle, .last, .single])
  }

  func testWakeupCapsuleHiddenReactionFoldHidingAndOptimisticReactions() throws {
    let entries = try decodeEntries([
      [
        "id": "pa-fold:internal",
        "role": "user",
        "status": "completed",
        "finished": true,
        "timestamp": "2025-12-11T09:58:00.000Z",
        "items": [["itemId": "f1", "type": "text", "text": "Hidden fold prompt"]],
      ],
      [
        "id": "a-fold-internal",
        "role": "assistant",
        "userTurnId": "pa-fold:internal",
        "status": "completed",
        "finished": true,
        "timestamp": "2025-12-11T09:58:10.000Z",
        "items": [["itemId": "fa1", "type": "text", "text": "Hidden fold reply"]],
      ],
      [
        "id": "pa-react-abc",
        "role": "user",
        "status": "completed",
        "finished": true,
        "timestamp": "2025-12-11T09:59:00.000Z",
        "paWakeup": ["kind": "hidden_reaction"],
        "items": [["itemId": "r1", "type": "text", "text": "Hidden reaction"]],
      ],
      [
        "id": "pa-fold:run-1",
        "role": "system",
        "status": "completed",
        "finished": true,
        "timestamp": "2025-12-11T09:59:30.000Z",
        "items": [[
          "itemId": "n1",
          "type": "system_notice",
          "name": "pa_fold_rollover",
          "meta": ["status": "done", "nodeId": "seg-5", "usedBefore": 100_000.0, "usedAfter": 12_000.0],
        ]],
      ],
      [
        "id": "u-wake",
        "role": "user",
        "status": "completed",
        "finished": true,
        "timestamp": "2025-12-11T10:00:00.000Z",
        "paWakeup": ["kind": "wakeup", "source": "schedule", "summary": "Morning digest"],
        "items": [["itemId": "w1", "type": "text", "text": "Run digest"]],
      ],
      [
        "id": "u-human",
        "role": "user",
        "status": "completed",
        "finished": true,
        "timestamp": "2025-12-11T10:01:00.000Z",
        "paReactions": ["u-human": ["\u{1F44D}"]],
        "items": [["itemId": "h1", "type": "text", "text": "Hello Hebi8"]],
      ],
      [
        "id": "a-reply",
        "role": "assistant",
        "userTurnId": "u-human",
        "status": "completed",
        "finished": true,
        "timestamp": "2025-12-11T10:01:05.000Z",
        "items": [[
          "itemId": "say-1",
          "type": "tool_call",
          "toolName": "lody_pa_say",
          "isPaSay": true,
          "status": "completed",
          "paSay": [
            "spokeId": "say_hello",
            "parts": ["Hi there!"],
            "replyTo": "u-human",
            "react": "\u{1F440}",
            "streaming": false,
            "authoritative": true,
            "timestampMs": 1_765_447_265_000.0,
          ],
        ]],
      ],
    ])

    var config = ChatPaConfig(enabled: true, style: "telegram", displayName: "Hebi8")
    config.optimisticReactions = [
      "say_hello": ["\u{1F389}": true],
      "u-human": ["\u{1F44D}": false],
    ]
    let projection = PaTranscript.project(entries: entries, config: config)
    let rows = projection.rows

    XCTAssertFalse(rows.contains { $0.entryID == "pa-fold:internal" })
    XCTAssertFalse(rows.contains { $0.entryID == "a-fold-internal" })
    XCTAssertFalse(rows.contains { $0.entryID == "pa-react-abc" })
    XCTAssertTrue(rows.contains {
      $0.entryID == "pa-fold:run-1" && $0.kind == "pa_fold_divider" && $0.paFoldMeta?.nodeId == "seg-5"
    })
    XCTAssertTrue(rows.contains { $0.kind == "pa_wakeup" && $0.text == "Morning digest" })
    XCTAssertTrue(projection.duplicateRowIds.isEmpty)
    XCTAssertEqual(Set(projection.rawRowIds).count, projection.rawRowIds.count)
    XCTAssertEqual(Set(rows.map(\.id)).count, rows.count)

    let userBubble = try XCTUnwrap(rows.first { $0.paBubble?.targetId == "u-human" }?.paBubble)
    // Optimistic removal drops user thumbs-up while PA outbound eye reaction stays visible.
    XCTAssertEqual(userBubble.reactions.map(\.emoji), ["\u{1F440}"])
    XCTAssertEqual(userBubble.reactions.first?.fromPa, true)
    XCTAssertEqual(userBubble.reactions.first?.fromUser, false)

    let sayBubble = try XCTUnwrap(rows.first { $0.paBubble?.targetId == "say_hello" }?.paBubble)
    XCTAssertEqual(sayBubble.replyTo?.targetId, "u-human")
    XCTAssertEqual(sayBubble.replyTo?.quote, "Hello Hebi8")
    XCTAssertEqual(sayBubble.reactions.map(\.emoji), ["\u{1F389}"])
    XCTAssertEqual(sayBubble.reactions.first?.fromUser, true)
  }

  func testOutboxForegroundAndDispatcherPaRoutingNeverQueues() throws {
    var foreground = OutboxForeground()
    foreground.isPaSession = true
    foreground.promptBusy = true
    foreground.steerable = false
    foreground.transcript = SessionTranscriptFacts()
    foreground.transcript.unfinishedTurnId = nil

    // Idle PA send (even while promptBusy is flagged): never queues, not guiding without unfinishedTurnId.
    let idlePlan = foreground.plan(["queue": .bool(true)])
    XCTAssertEqual(idlePlan.queue, false)
    XCTAssertEqual(idlePlan.guide, false)

    // Active round PA send: never queues, guides even when steerable is false.
    foreground.transcript.unfinishedTurnId = "a-live"
    let midRoundPlan = foreground.plan(["queue": .bool(true)])
    XCTAssertEqual(midRoundPlan.queue, false)
    XCTAssertEqual(midRoundPlan.guide, true)

    // OutboxDispatcher.turn forwards PA fields and forces queue: false.
    let record = OutboxRecord(
      session: ["id": .string("pa-s1"), "machineId": .string("mac-1"), "status": .string("running")],
      send: [
        "id": .string("u-pa-1"),
        "phase": .string("waiting"),
        "text": .string("Burst message"),
        "isPaSession": .bool(true),
        "paHoldMs": .number(1800),
        "paImmediate": .bool(true),
        "paReplyTo": .object([
          "targetId": .string("say_1"),
          "from": .string("pa"),
          "quote": .string("Quoted text"),
        ]),
        "queue": .bool(true),
        "guide": .bool(true),
        "choice": .object([:]),
      ]
    )
    let json = OutboxDispatcher.turn(record, userId: "local:u1", plan: nil)
    let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
    XCTAssertEqual(payload["queue"] as? Bool, false)
    XCTAssertEqual(payload["guide"] as? Bool, true)
    XCTAssertEqual(payload["isPaSession"] as? Bool, true)
    XCTAssertEqual(payload["paHoldMs"] as? Int, 1800)
    XCTAssertEqual(payload["paImmediate"] as? Bool, true)
    let reply = try XCTUnwrap(payload["paReplyTo"] as? [String: Any])
    XCTAssertEqual(reply["targetId"] as? String, "say_1")
    XCTAssertEqual(reply["from"] as? String, "pa")
  }

  func testCatalogPaSettingDecodingHostEligibilityAndHomePinnedDeduplication() throws {
    let raw = """
    {
      "catalog": {
        "projects": [],
        "sessions": [
          { "id": "pa-main", "title": "Hebi8", "status": "idle", "machineId": "mac-mini", "lastMessageAt": 2000 },
          { "id": "normal-1", "title": "Regular chat", "status": "idle", "machineId": "mac-mini", "lastMessageAt": 1000 }
        ],
        "machineIds": ["mac-mini", "hetz-hub"],
        "machineNames": { "mac-mini": "Mac mini", "hetz-hub": "hetz" },
        "machinePaHostEligible": { "mac-mini": true, "hetz-hub": false },
        "machineLanHubHosting": { "mac-mini": "none", "hetz-hub": "hub_only" },
        "hebi8Pa": {
          "v": 3,
          "paSessionId": "pa-main",
          "hostMachineId": "mac-mini",
          "messageStyle": "lody",
          "messageStyleExplicit": false,
          "displayName": "Hebi8"
        }
      }
    }
    """
    let catalog = try XCTUnwrap(SessionCatalog.decode(saved: Data(raw.utf8)))
    XCTAssertEqual(catalog.hebi8Pa?.v, 3)
    XCTAssertEqual(catalog.hebi8Pa?.paSessionId, "pa-main")
    // When messageStyleExplicit is false, iOS defaults to Telegram bubbles.
    XCTAssertEqual(catalog.hebi8Pa?.effectiveMessageStyle, .telegram)
    XCTAssertTrue(catalog.isPaSession("pa-main"))
    XCTAssertFalse(catalog.isPaSession("normal-1"))
    XCTAssertTrue(catalog.isPaHostEligible("mac-mini"))
    XCTAssertFalse(catalog.isPaHostEligible("hetz-hub"))

    let sections = InboxSections.home(
      catalog,
      grouping: .status,
      includePaEntry: true
    )
    XCTAssertEqual(sections.first?.id, InboxSections.hebi8PaSectionId)
    XCTAssertEqual(sections.first?.rows.first?.id, InboxSections.hebi8PaRowPrefix + "pa-main")
    // PA session is deduplicated from normal lower sections.
    let lowerRowIds = sections.dropFirst().flatMap { $0.rows.map(\.id) }
    XCTAssertFalse(lowerRowIds.contains("pa-main"))
    XCTAssertTrue(lowerRowIds.contains("normal-1"))
  }

  func testDelegationCreateCardAgentWarningAndFileDiffsKeepUniqueRowIds() throws {
    let entries = try decodeEntries([
      [
        "id": "pa-fold:run-42",
        "role": "system",
        "status": "completed",
        "finished": true,
        "timestamp": "2025-12-11T10:00:00.000Z",
        "items": [[
          "itemId": "fold-42",
          "type": "system_notice",
          "name": "pa_fold_rollover",
          "meta": ["status": "done", "nodeId": "seg-42", "foldedCount": 3],
        ]],
      ],
      [
        "id": "a-complex",
        "role": "assistant",
        "userTurnId": "u1",
        "status": "completed",
        "finished": true,
        "timestamp": "2025-12-11T10:01:00.000Z",
        "startedAt": 1_765_447_260_000.0,
        "endedAt": 1_765_447_280_000.0,
        "fileDiffs": [
          ["path": "packages/LodyKit/Sources/LodyKit/Chat/PaTranscript.swift", "add": 12, "del": 3],
        ],
        "items": [
          [
            "itemId": "tool-bash",
            "type": "tool_call",
            "toolName": "Bash",
            "title": "pnpm check",
            "status": "completed",
          ],
          [
            "itemId": "say-1",
            "type": "tool_call",
            "toolName": "lody_pa_say",
            "isPaSay": true,
            "status": "completed",
            "paSay": [
              "spokeId": "say_c1",
              "parts": ["Spawned a worker and checked the warnings."],
              "streaming": false,
              "authoritative": true,
              "timestampMs": 1_765_447_265_000.0,
            ],
          ],
          [
            "itemId": "deleg-create-1",
            "type": "tool_call",
            "toolName": "lody_session_create",
            "status": "completed",
            "paDelegationCards": [[
              "kind": "create",
              "sessionId": "child-sess-1",
              "title": "Worker task",
              "status": "running",
              "detail": "Running verification",
            ]],
          ],
          [
            "itemId": "warn-1",
            "type": "system_notice",
            "name": "agent_warning",
            "meta": ["message": "Rate limit nearing threshold"],
          ],
          [
            "itemId": "fail-1",
            "type": "system_notice",
            "name": "chat_failed",
            "meta": ["reason": "network", "message": "Transient error"],
          ],
          [
            "itemId": "perm-1",
            "type": "tool_call",
            "toolName": "Bash",
            "title": "Run script",
            "status": "pending",
            "permission": ["pending": true, "requestId": "req-1"],
          ],
        ],
      ],
    ])

    let config = ChatPaConfig(enabled: true, style: "telegram", displayName: "Hebi8")

    // Collapsed work strip: pending permission must still be directly visible on the PA timeline.
    let collapsedProjection = PaTranscript.project(entries: entries, config: config, expandedWork: [])
    XCTAssertTrue(collapsedProjection.duplicateRowIds.isEmpty)
    XCTAssertEqual(Set(collapsedProjection.rawRowIds).count, collapsedProjection.rawRowIds.count)
    let collapsedPerm = try XCTUnwrap(collapsedProjection.rows.first { $0.id == "a-complex:perm-1" })
    XCTAssertEqual(collapsedPerm.kind, "tool_call")
    XCTAssertTrue(collapsedPerm.attention)
    XCTAssertTrue(collapsedPerm.actionable)
    XCTAssertFalse(collapsedProjection.rows.contains { $0.id == "a-complex:tool-bash" })

    // Expanded work strip: tool-bash expands inside work while perm-1 stays visible once with zero ID collisions.
    let expandedProjection = PaTranscript.project(entries: entries, config: config, expandedWork: ["a-complex"])
    XCTAssertTrue(expandedProjection.duplicateRowIds.isEmpty)
    XCTAssertEqual(Set(expandedProjection.rawRowIds).count, expandedProjection.rawRowIds.count)
    let rows = expandedProjection.rows
    XCTAssertEqual(Set(rows.map(\.id)).count, rows.count)
    XCTAssertEqual(rows.filter { $0.id == "a-complex:perm-1" }.count, 1)
    XCTAssertEqual(rows.filter { $0.id == "a-complex:tool-bash" }.count, 1)

    let visible = ChatOperationPresentation.visible(
      rows,
      expanded: [],
      titles: ["child-sess-1": "Worker task"]
    )
    XCTAssertEqual(Set(visible.map(\.id)).count, visible.count)
    XCTAssertEqual(visible.filter { $0.kind == "operationHeader" }.count, 1)
    XCTAssertEqual(visible.filter { $0.kind == "operationCard" && $0.operation?.sessionId == "child-sess-1" }.count, 1)
    XCTAssertEqual(visible.filter { $0.kind == "agent_warning" }.count, 1)
    XCTAssertEqual(visible.filter { $0.kind == "changesHeader" }.count, 1)
    XCTAssertEqual(visible.filter { $0.kind == "pa_fold_divider" && $0.entryID == "pa-fold:run-42" }.count, 1)
  }

  func testMidRoundSayReactTargetFallbackBubbleAndOptimisticReconcile() throws {
    let entries = try decodeEntries([
      [
        "id": "u1",
        "role": "user",
        "status": "completed",
        "finished": true,
        "timestamp": "2025-12-11T10:00:00.000Z",
        "items": [["itemId": "t1", "type": "text", "text": "Initial message"]],
      ],
      [
        "id": "u2",
        "role": "user",
        "status": "completed",
        "finished": true,
        "timestamp": "2025-12-11T10:00:10.000Z",
        "items": [["itemId": "t2", "type": "text", "text": "Mid-round follow-up"]],
      ],
      [
        "id": "a1",
        "role": "assistant",
        "userTurnId": "u1",
        "status": "completed",
        "finished": true,
        "timestamp": "2025-12-11T10:00:02.000Z",
        "startedAt": 1_765_447_202_000.0,
        "endedAt": 1_765_447_220_000.0,
        "paReactions": ["say_2": ["\u{1F389}"]],
        "items": [[
          "itemId": "say-call-2",
          "type": "tool_call",
          "toolName": "lody_pa_say",
          "isPaSay": true,
          "status": "completed",
          "paSay": [
            "spokeId": "say_2",
            "parts": ["Replying directly to your mid-round note."],
            "replyTo": "u2",
            "react": "\u{1F44D}",
            "streaming": false,
            "authoritative": true,
            "timestampMs": 1_765_447_215_000.0,
          ],
        ]],
      ],
      [
        "id": "a-fallback",
        "role": "assistant",
        "userTurnId": "u2",
        "status": "completed",
        "finished": true,
        "timestamp": "2025-12-11T10:00:30.000Z",
        "items": [["itemId": "plain-1", "type": "text", "text": "Fallback plain response"]],
      ],
      [
        "id": "u3",
        "role": "user",
        "status": "completed",
        "finished": true,
        "timestamp": "2025-12-11T10:01:00.000Z",
        "items": [["itemId": "t3", "type": "text", "text": "Later message"]],
      ],
    ])

    let config = ChatPaConfig(enabled: true, style: "telegram", displayName: "Hebi8")
    let futureNow = 1_765_447_999_000.0
    let rows = PaTranscript.rows(entries: entries, config: config, now: futureNow)

    let u1Bubble = try XCTUnwrap(rows.first { $0.paBubble?.targetId == "u1" }?.paBubble)
    let u2Bubble = try XCTUnwrap(rows.first { $0.paBubble?.targetId == "u2" }?.paBubble)
    XCTAssertTrue(u1Bubble.reactions.isEmpty)
    XCTAssertEqual(u2Bubble.reactions.map(\.emoji), ["\u{1F44D}"])
    XCTAssertEqual(u2Bubble.reactions.first?.fromPa, true)

    // 0-say finished fallback bubble uses entry.id as targetId and entryTimeMs (not futureNow) so it precedes u3.
    let targets = rows.compactMap { $0.paBubble?.targetId }
    XCTAssertEqual(targets, ["u1", "u2", "say_2", "a-fallback", "u3"])
    let fallbackBubble = try XCTUnwrap(rows.first { $0.paBubble?.targetId == "a-fallback" }?.paBubble)
    XCTAssertLessThan(fallbackBubble.timestampMs, futureNow)

    // Optimistic reaction reconciliation prunes confirmed entries and retains unconfirmed ones.
    let reconciled = PaTranscript.reconcileOptimisticReactions(
      [
        "say_2": ["\u{1F389}": true, "\u{1F440}": true],
        "u1": ["\u{1F44D}": false],
      ],
      entries: entries
    )
    XCTAssertEqual(reconciled, ["say_2": ["\u{1F440}": true]])
  }

  func testLocalStylePreferenceAndVersionedPaSettingInit() throws {
    let suiteName = "lody.test.pa.style.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let serverLody = WorkspaceHebi8PaSetting(
      v: 3,
      paSessionId: "pa-main",
      hostMachineId: "mac-mini",
      messageStyle: .lody,
      messageStyleExplicit: true
    )
    XCTAssertEqual(serverLody.v, 3)

    // Unset on this iOS device defaults to .telegram even when CLI persisted 'lody'.
    XCTAssertEqual(
      PaLocalStylePreference.resolve(workspaceId: "ws-1", setting: serverLody, defaults: defaults),
      .telegram
    )

    // Explicit iOS choice is preserved across subsequent server refreshes.
    PaLocalStylePreference.save(.lody, for: "ws-1", defaults: defaults)
    XCTAssertEqual(
      PaLocalStylePreference.resolve(workspaceId: "ws-1", setting: serverLody, defaults: defaults),
      .lody
    )

    PaLocalStylePreference.save(.telegram, for: "ws-1", defaults: defaults)
    XCTAssertEqual(
      PaLocalStylePreference.resolve(workspaceId: "ws-1", setting: serverLody, defaults: defaults),
      .telegram
    )
  }

  func testOptimisticPendingPaBubbleRespectsHoldMsAndAttachmentOnlySend() async {
    let chat = LodyChatView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
    chat.paConfig = ChatPaConfig(enabled: true, style: "telegram", displayName: "Hebi8", holdMs: 0)
    chat.pendingSend = ChatPendingSend(
      id: "p-no-hold",
      text: "Immediate message",
      attachments: [],
      status: ""
    )
    chat.applyRows()
    await settle(chat)
    XCTAssertEqual(chat.rows["p-no-hold:user"]?.paBubble?.delivery, "delivered")

    chat.paConfig = ChatPaConfig(enabled: true, style: "telegram", displayName: "Hebi8", holdMs: 1800)
    chat.pendingSend = ChatPendingSend(
      id: "p-slash",
      text: "/compact",
      attachments: [],
      status: ""
    )
    chat.applyRows()
    await settle(chat)
    XCTAssertEqual(chat.rows["p-slash:user"]?.paBubble?.delivery, "delivered")

    chat.pendingSend = ChatPendingSend(
      id: "p-media",
      text: "",
      attachments: [
        ChatPendingSend.Attachment(
          id: "att-1",
          name: "shot.png",
          uri: "file:///tmp/shot.png",
          kind: "image"
        ),
      ],
      status: "Uploading"
    )
    chat.applyRows()
    await settle(chat)
    XCTAssertEqual(chat.rows["p-media:attachments"]?.kind, "attachments")
    XCTAssertNil(chat.rows["p-media:user"])
  }

  func testOngoingPendingPermissionContinueTurnSectionInsetsAndCollisionObservability() async throws {
    let entries = try decodeEntries([
      [
        "id": "u1",
        "role": "user",
        "status": "completed",
        "finished": true,
        "timestamp": "2025-12-11T10:00:00.000Z",
        "items": [["itemId": "t1", "type": "text", "text": "First burst message"]],
      ],
      [
        "id": "u2",
        "role": "user",
        "status": "completed",
        "finished": true,
        "timestamp": "2025-12-11T10:00:05.000Z",
        "items": [["itemId": "t2", "type": "text", "text": "Second burst message"]],
      ],
      [
        "id": "u-cont",
        "role": "user",
        "status": "completed",
        "finished": true,
        "deliveryKind": "continue",
        "timestamp": "2025-12-11T10:00:10.000Z",
        "items": [["itemId": "tc", "type": "text", "text": "Continue"]],
      ],
      [
        "id": "a-live",
        "role": "assistant",
        "status": "streaming",
        "finished": false,
        "timestamp": "2025-12-11T10:00:12.000Z",
        "startedAt": 1_765_447_212_000.0,
        "items": [
          [
            "itemId": "say-live",
            "type": "tool_call",
            "toolName": "lody_pa_say",
            "isPaSay": true,
            "status": "completed",
            "paSay": [
              "spokeId": "say_live_1",
              "parts": ["Need approval to run the deployment check."],
              "react": "\u{1F44C}",
              "streaming": false,
              "authoritative": true,
              "timestampMs": 1_765_447_215_000.0,
            ],
          ],
          [
            "itemId": "perm-live",
            "type": "tool_call",
            "toolName": "Bash",
            "title": "deploy --dry-run",
            "status": "pending",
            "permission": ["pending": true, "requestId": "req-live-1"],
          ],
        ],
      ],
    ])

    let config = ChatPaConfig(enabled: true, style: "telegram", displayName: "Hebi8")
    let nowMs = 1_765_447_220_000.0
    let collapsed = PaTranscript.project(entries: entries, config: config, expandedWork: [], now: nowMs)
    XCTAssertTrue(collapsed.duplicateRowIds.isEmpty)
    // Ongoing round with collapsed work strip still displays pending permission directly on timeline.
    let livePerm = try XCTUnwrap(collapsed.rows.first { $0.id == "a-live:perm-live" })
    XCTAssertEqual(livePerm.kind, "tool_call")
    XCTAssertTrue(livePerm.attention)
    XCTAssertTrue(livePerm.actionable)

    // Continue delivery renders as `continued` and does not steal `lastHumanUserId` from u2.
    XCTAssertTrue(collapsed.rows.contains { $0.id == "u-cont:user" && $0.kind == "continued" })
    let u2Bubble = try XCTUnwrap(collapsed.rows.first { $0.paBubble?.targetId == "u2" }?.paBubble)
    XCTAssertEqual(u2Bubble.reactions.map(\.emoji), ["\u{1F44C}"])

    // Consecutive user sections (u1 -> u2) have 0 inner section spacing via O(1) sectionID bounds cache.
    let chat = LodyChatView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
    chat.transcript = ChatTranscript(entries: entries)
    chat.paConfig = config
    await settle(chat)
    let layout = chat.collection.collectionViewLayout
    let inset0 = chat.collectionView(chat.collection, layout: layout, insetForSectionAt: 0)
    let inset1 = chat.collectionView(chat.collection, layout: layout, insetForSectionAt: 1)
    XCTAssertGreaterThan(inset0.top, 0)
    XCTAssertEqual(inset0.bottom, 0)
    XCTAssertEqual(inset1.top, 0)
    XCTAssertGreaterThan(inset1.bottom, 0)

    // Verify N4 observability: synthetic duplicate itemIds in raw input surface in `duplicateRowIds`
    // while production `rows` still deduplicates safely.
    let colliding = try decodeEntries([
      [
        "id": "a-dup",
        "role": "assistant",
        "status": "completed",
        "finished": true,
        "timestamp": "2025-12-11T10:00:30.000Z",
        "items": [
          [
            "itemId": "dup-warn",
            "type": "system_notice",
            "name": "agent_warning",
            "meta": ["message": "First warning"],
          ],
          [
            "itemId": "dup-warn",
            "type": "system_notice",
            "name": "agent_warning",
            "meta": ["message": "Duplicate warning"],
          ],
        ],
      ],
    ])
    let dupProjection = PaTranscript.project(entries: colliding, config: config)
    XCTAssertEqual(dupProjection.duplicateRowIds, ["a-dup:dup-warn"])
    XCTAssertEqual(dupProjection.rows.filter { $0.id == "a-dup:dup-warn" }.count, 1)
  }

  func testDuplicateEntryIdRunsProduceGloballyUniqueDiffableSections() async throws {
    // R3 B01 counterexample: runtime deduplicates duplicate history entry IDs as `a` and `a#1`.
    // Chronological interleaving produces 4 runs: a (c1@+1s) -> u (@+2s) -> a (c2@+3s) -> a#1 (c3@+4s).
    let entries = try decodeEntries([
      [
        "id": "a",
        "role": "assistant",
        "status": "completed",
        "finished": true,
        "timestamp": "2025-12-11T10:00:00.000Z",
        "startedAt": 1_765_447_200_000.0,
        "endedAt": 1_765_447_203_500.0,
        "items": [
          [
            "itemId": "c1",
            "type": "tool_call",
            "toolName": "lody_pa_say",
            "isPaSay": true,
            "status": "completed",
            "paSay": [
              "spokeId": "say_c1",
              "parts": ["First from a"],
              "streaming": false,
              "authoritative": true,
              "timestampMs": 1_765_447_201_000.0,
            ],
          ],
          [
            "itemId": "c2",
            "type": "tool_call",
            "toolName": "lody_pa_say",
            "isPaSay": true,
            "status": "completed",
            "paSay": [
              "spokeId": "say_c2",
              "parts": ["Second from a"],
              "streaming": false,
              "authoritative": true,
              "timestampMs": 1_765_447_203_000.0,
            ],
          ],
        ],
      ],
      [
        "id": "a#1",
        "role": "assistant",
        "status": "completed",
        "finished": true,
        "timestamp": "2025-12-11T10:00:03.800Z",
        "startedAt": 1_765_447_203_800.0,
        "endedAt": 1_765_447_204_500.0,
        "items": [
          [
            "itemId": "c3",
            "type": "tool_call",
            "toolName": "lody_pa_say",
            "isPaSay": true,
            "status": "completed",
            "paSay": [
              "spokeId": "say_c3",
              "parts": ["First from a#1"],
              "streaming": false,
              "authoritative": true,
              "timestampMs": 1_765_447_204_000.0,
            ],
          ],
        ],
      ],
      [
        "id": "u",
        "role": "user",
        "status": "completed",
        "finished": true,
        "timestamp": "2025-12-11T10:00:02.000Z",
        "items": [["itemId": "tu", "type": "text", "text": "Mid-round user interjection"]],
      ],
    ])

    let config = ChatPaConfig(enabled: true, style: "telegram", displayName: "Hebi8")
    let projected = PaTranscript.project(entries: entries, config: config)
    XCTAssertTrue(projected.duplicateRowIds.isEmpty)

    let sections = LodyChatView.buildDiffableSections(for: projected.rows)
    XCTAssertEqual(sections.count, 4)
    let sectionIDs = sections.map(\.sectionID)
    XCTAssertEqual(Set(sectionIDs).count, 4, "Diffable section IDs must be globally unique: \(sectionIDs)")

    let chat = LodyChatView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
    chat.transcript = ChatTranscript(entries: entries)
    chat.paConfig = config
    await settle(chat)

    let snapshot = chat.dataSource.snapshot()
    XCTAssertEqual(snapshot.sectionIdentifiers.count, 4)
    XCTAssertEqual(Set(snapshot.sectionIdentifiers).count, 4)
    let bubbleTargets = snapshot.itemIdentifiers.compactMap { chat.rows[$0]?.paBubble?.targetId }
    XCTAssertEqual(bubbleTargets, ["say_c1", "u", "say_c2", "say_c3"])
  }

  func testPendingPermissionTakesTopPriorityAcrossOrdinaryDelegationAndPaSayTools() throws {
    // R3 B02 + F04: pending permission must render as 1 actionable attention row across:
    // (1) ordinary Bash, (2) delegation tool with paDelegationCards, (3) lody_pa_say with isPaSay/paSay,
    // (4) reserved raw toolCallId == "duration", (5) reserved raw toolCallId == "changes" (with fileDiffs),
    // across ongoing/finished x collapsed/expanded with zero row-ID collisions.
    let toolFixtures: [(label: String, itemId: String, item: [String: Any])] = [
      (
        "bash",
        "perm-item",
        [
          "itemId": "perm-item",
          "type": "tool_call",
          "toolName": "Bash",
          "title": "rm -rf build",
          "status": "pending",
          "permission": ["pending": true, "requestId": "req-bash"],
        ]
      ),
      (
        "delegation",
        "perm-item",
        [
          "itemId": "perm-item",
          "type": "tool_call",
          "toolName": "lody_session_chat",
          "title": "lody_session_chat",
          "status": "pending",
          "paDelegationCards": [
            ["kind": "chat", "sessionId": "child-1", "status": "running", "title": "Child Worker"],
          ],
          "permission": ["pending": true, "requestId": "req-deleg"],
        ]
      ),
      (
        "pa_say",
        "perm-item",
        [
          "itemId": "perm-item",
          "type": "tool_call",
          "toolName": "lody_pa_say",
          "title": "lody_pa_say",
          "isPaSay": true,
          "status": "pending",
          "paSay": [
            "spokeId": "say_permpending",
            "parts": ["Unapproved provisional speech"],
            "streaming": true,
            "authoritative": false,
            "interactive": false,
            "timestampMs": 1_765_447_205_000.0,
          ],
          "permission": ["pending": true, "requestId": "req-say"],
        ]
      ),
      (
        "reserved_duration",
        "duration",
        [
          "itemId": "duration",
          "type": "tool_call",
          "toolName": "lody_pa_say",
          "title": "lody_pa_say",
          "isPaSay": true,
          "status": "pending",
          "paSay": [
            "spokeId": "say_duration",
            "parts": ["hi"],
            "streaming": true,
            "authoritative": false,
            "interactive": false,
            "timestampMs": 1_765_447_205_000.0,
          ],
          "permission": ["pending": true, "requestId": "req-duration"],
        ]
      ),
      (
        "reserved_changes",
        "changes",
        [
          "itemId": "changes",
          "type": "tool_call",
          "toolName": "Bash",
          "title": "git apply",
          "status": "pending",
          "permission": ["pending": true, "requestId": "req-changes"],
        ]
      ),
      (
        "context_compaction",
        "perm-compact",
        [
          "itemId": "perm-compact",
          "type": "tool_call",
          "toolName": "Compact",
          "title": "Compact context",
          "activityKind": "context_compaction",
          "status": "pending",
          "permission": ["pending": true, "requestId": "req-compact"],
        ]
      ),
    ]

    let config = ChatPaConfig(enabled: true, style: "telegram", displayName: "Hebi8")
    for fixture in toolFixtures {
      for finished in [false, true] {
        var entryDict: [String: Any] = [
          "id": "a-perm",
          "role": "assistant",
          "status": finished ? "completed" : "streaming",
          "finished": finished,
          "timestamp": "2025-12-11T10:00:00.000Z",
          "startedAt": 1_765_447_200_000.0,
          "fileDiffs": [
            ["path": "Sources/App.swift", "add": 2, "del": 1],
          ],
          "items": [
            ["itemId": "th-1", "type": "thought", "text": "Checking approval gate"],
            fixture.item,
          ],
        ]
        if finished {
          entryDict["endedAt"] = 1_765_447_210_000.0
        }
        let entries = try decodeEntries([entryDict])
        for expanded in [Set<String>(), Set(["a-perm"])] {
          let projection = PaTranscript.project(
            entries: entries,
            config: config,
            expandedWork: expanded,
            now: 1_765_447_215_000.0
          )
          XCTAssertTrue(
            projection.duplicateRowIds.isEmpty,
            "Duplicate row IDs for \(fixture.label) finished=\(finished) expanded=\(!expanded.isEmpty): \(projection.duplicateRowIds)"
          )
          let expectedRowId = "a-perm:\(fixture.itemId)"
          let permRows = projection.rows.filter { $0.id == expectedRowId }
          XCTAssertEqual(
            permRows.count,
            1,
            "Expected 1 permission row for \(fixture.label) finished=\(finished) expanded=\(!expanded.isEmpty)"
          )
          let permRow = try XCTUnwrap(permRows.first)
          XCTAssertEqual(permRow.kind, "tool_call")
          XCTAssertEqual(permRow.itemID, fixture.itemId)
          XCTAssertTrue(permRow.attention)
          XCTAssertTrue(permRow.actionable)
          XCTAssertEqual(projection.rows.filter { $0.kind == "duration" }.count, 1)
          if finished {
            XCTAssertEqual(projection.rows.filter { $0.kind == "changesHeader" }.count, 1)
          }
          // Unapproved pa_say / delegation must not simultaneously render a speech bubble or delegation card.
          XCTAssertFalse(projection.rows.contains { $0.kind == "pa_bubble" })
          XCTAssertFalse(projection.rows.contains { $0.kind == "operationCard" })
        }
      }
    }
  }

  func testEmptyPartsReactAndEndNonHumanOwningTurnInteractiveGatingAndFallbackGrouping() throws {
    // Covers R3 B06.3 (monotonic say timestamps & atomic multi-part say), B07 (empty-parts react/end + non-human userTurnId),
    // and B08 (provisional interactive gating + desktop-aligned contiguous fallback targetIds).
    let entries = try decodeEntries([
      [
        "id": "u-human",
        "role": "user",
        "status": "completed",
        "finished": true,
        "timestamp": "2025-12-11T10:00:00.000Z",
        "items": [["itemId": "tu1", "type": "text", "text": "Deploy when tests finish"]],
      ],
      [
        "id": "u-cont",
        "role": "user",
        "status": "completed",
        "finished": true,
        "deliveryKind": "continue",
        "timestamp": "2025-12-11T10:00:05.000Z",
        "items": [["itemId": "tuc", "type": "text", "text": "Continue"]],
      ],
      [
        "id": "u-wake",
        "role": "user",
        "status": "completed",
        "finished": true,
        "timestamp": "2025-12-11T10:00:08.000Z",
        "paWakeup": ["kind": "wakeup", "source": "receipt", "summary": "子任务回执"],
        "items": [["itemId": "tuw", "type": "text", "text": "Worker done"]],
      ],
      [
        "id": "a-pure-react",
        "role": "assistant",
        "userTurnId": "u-cont",
        "status": "completed",
        "finished": true,
        "timestamp": "2025-12-11T10:00:10.000Z",
        "startedAt": 1_765_447_210_000.0,
        "endedAt": 1_765_447_212_000.0,
        "items": [
          ["itemId": "draft-1", "type": "text", "text": "Internal draft prose that must stay folded"],
          [
            "itemId": "say-pure-react",
            "type": "tool_call",
            "toolName": "lody_pa_say",
            "isPaSay": true,
            "status": "completed",
            "paSay": [
              "spokeId": "say_react_only",
              "parts": [String](),
              "react": "\u{1F44D}",
              "streaming": false,
              "authoritative": true,
              "interactive": true,
              "timestampMs": 1_765_447_211_000.0,
            ],
          ],
        ],
      ],
      [
        "id": "a-pure-end",
        "role": "assistant",
        "userTurnId": "u-wake",
        "status": "completed",
        "finished": true,
        "timestamp": "2025-12-11T10:00:13.000Z",
        "startedAt": 1_765_447_213_000.0,
        "endedAt": 1_765_447_214_000.0,
        "items": [
          ["itemId": "draft-2", "type": "text", "text": "Silent round closure trace"],
          [
            "itemId": "say-pure-end",
            "type": "tool_call",
            "toolName": "lody_pa_say",
            "isPaSay": true,
            "status": "completed",
            "paSay": [
              "spokeId": "say_end_only",
              "parts": [String](),
              "end": true,
              "streaming": false,
              "authoritative": true,
              "interactive": true,
              "timestampMs": 1_765_447_213_500.0,
            ],
          ],
        ],
      ],
      [
        "id": "a-monotonic",
        "role": "assistant",
        "userTurnId": "u-human",
        "status": "streaming",
        "finished": false,
        "timestamp": "2025-12-11T10:00:18.000Z",
        "startedAt": 1_765_447_218_000.0,
        "items": [
          [
            "itemId": "say-m1",
            "type": "tool_call",
            "toolName": "lody_pa_say",
            "isPaSay": true,
            "status": "completed",
            "paSay": [
              "spokeId": "say_m1",
              "parts": ["First part 0", "First part 1"],
              "streaming": false,
              "authoritative": true,
              "interactive": true,
              "timestampMs": 1_765_447_220_000.0,
            ],
          ],
          [
            "itemId": "say-m2-prov",
            "type": "tool_call",
            "toolName": "lody_pa_say",
            "isPaSay": true,
            "status": "in_progress",
            "paSay": [
              "spokeId": "say_m2prov",
              "parts": ["Unfinished part 0", "Unfinished part 1"],
              "streaming": true,
              "authoritative": false,
              "interactive": false,
              // Out-of-order earlier timestampMs (2025-12-11T10:00:15Z) must clamp monotonically to >= say_m1 (10:00:20Z)
              "timestampMs": 1_765_447_215_000.0,
            ],
          ],
        ],
      ],
      [
        "id": "u-same-ms",
        "role": "user",
        "status": "completed",
        "finished": true,
        "timestamp": "2025-12-11T10:00:20.000Z",
        "items": [["itemId": "tus", "type": "text", "text": "Equal millisecond user message"]],
      ],
      [
        "id": "a-fb-multi",
        "role": "assistant",
        "status": "completed",
        "finished": true,
        "timestamp": "2025-12-11T10:00:30.000Z",
        "startedAt": 1_765_447_230_000.0,
        "endedAt": 1_765_447_235_000.0,
        "items": [
          ["itemId": "fb-1", "type": "text", "text": "Fallback block A1"],
          ["itemId": "fb-th", "type": "thought", "text": "Folded thought does not split fallback text"],
          ["itemId": "fb-tool", "type": "tool_call", "toolName": "Bash", "title": "ls", "status": "completed"],
          ["itemId": "fb-2", "type": "text", "text": "Fallback block A2"],
          [
            "itemId": "fb-deleg",
            "type": "tool_call",
            "toolName": "lody_session_chat",
            "status": "completed",
            "paDelegationCards": [
              ["kind": "chat", "sessionId": "child-fb", "status": "succeeded", "title": "Helper"],
            ],
          ],
          ["itemId": "fb-3", "type": "text", "text": "Fallback block B1"],
        ],
      ],
    ])

    let config = ChatPaConfig(enabled: true, style: "telegram", displayName: "Hebi8")
    let projection = PaTranscript.project(entries: entries, config: config, now: 1_765_447_240_000.0)
    XCTAssertTrue(projection.duplicateRowIds.isEmpty)

    // B07: pure react skipped non-human `u-cont` and landed on `u-human`; draft texts in pure-react and pure-end rounds did not leak.
    let humanBubble = try XCTUnwrap(projection.rows.first { $0.paBubble?.targetId == "u-human" }?.paBubble)
    XCTAssertEqual(humanBubble.reactions.map(\.emoji), ["\u{1F44D}"])
    XCTAssertFalse(projection.rows.contains { $0.entryID == "a-pure-react" && $0.kind == "pa_bubble" })
    XCTAssertFalse(projection.rows.contains { $0.entryID == "a-pure-end" && $0.kind == "pa_bubble" })

    // B06.3: say_m1 parts stay contiguous without u-same-ms splitting them, and say_m2prov clamps after say_m1.
    let monotonicBubbles = projection.rows.filter {
      $0.kind == "pa_bubble" && ($0.entryID == "a-monotonic" || $0.entryID == "u-same-ms")
    }
    XCTAssertEqual(
      monotonicBubbles.compactMap { $0.paBubble?.targetId },
      ["say_m1", "say_m1:1", "say_m2prov", "say_m2prov:1", "u-same-ms"]
    )

    // B08.1: ALL parts of unfinished provisional say have interactive == false, blocking PaBubbleCell reply payload.
    let settledRow = try XCTUnwrap(projection.rows.first { $0.paBubble?.targetId == "say_m1" })
    let provPart0Row = try XCTUnwrap(projection.rows.first { $0.paBubble?.targetId == "say_m2prov" })
    let provPart1Row = try XCTUnwrap(projection.rows.first { $0.paBubble?.targetId == "say_m2prov:1" })
    XCTAssertEqual(settledRow.paBubble?.interactive, true)
    XCTAssertEqual(provPart0Row.paBubble?.interactive, false)
    XCTAssertEqual(provPart1Row.paBubble?.interactive, false)

    let store = ChatMarkdownStore(traits: .current)
    let cell = PaBubbleCell(frame: CGRect(x: 0, y: 0, width: 320, height: 80))
    cell.configure(
      provPart0Row,
      markdown: store.view(id: provPart0Row.id, text: provPart0Row.text, secondary: false, streaming: provPart0Row.streaming, width: 240)
    )
    XCTAssertNil(cell.makeReplyPayload())
    cell.configure(
      settledRow,
      markdown: store.view(id: settledRow.id, text: settledRow.text, secondary: false, streaming: settledRow.streaming, width: 240)
    )
    XCTAssertEqual(cell.makeReplyPayload()?.targetId, "say_m1")

    // B08.2 + F01: contiguous fallback texts separated by an inline `chat` delegation card merge into
    // `a-fb-multi` and `a-fb-multi-fallback-1` (reply cards do not emit an `operationHeader`).
    let fbRows = projection.rows.filter { $0.entryID == "a-fb-multi" && $0.kind != "duration" }
    XCTAssertEqual(fbRows.map(\.kind), ["pa_bubble", "operationCard", "pa_bubble"])
    let firstFb = try XCTUnwrap(fbRows.first)
    let lastFb = try XCTUnwrap(fbRows.last)
    XCTAssertEqual(firstFb.paBubble?.targetId, "a-fb-multi")
    XCTAssertEqual(firstFb.text, "Fallback block A1\n\nFallback block A2")
    XCTAssertEqual(lastFb.paBubble?.targetId, "a-fb-multi-fallback-1")
    XCTAssertEqual(lastFb.text, "Fallback block B1")
  }

  func testEmptyAuthoritativeSaySuppressesDraftCardSayInterleavingAndPlanFallbackSplit() throws {
    // Covers F08 (delegation card `recordedAtMs` advancing intra-turn monotonicMs ahead of subsequent `say` & fallback),
    // F09 (`plan` native surface splitting contiguous fallback text into `a-plan-fb` and `a-plan-fb-fallback-1`),
    // and F12 (valid empty-parts authoritative `say` without react/end folding internal draft prose instead of leaking fallback).
    let entries = try decodeEntries([
      [
        "id": "a-empty-auth",
        "role": "assistant",
        "status": "completed",
        "finished": true,
        "timestamp": "2025-12-11T10:00:00.000Z",
        "startedAt": 1_765_447_200_000.0,
        "endedAt": 1_765_447_201_000.0,
        "items": [
          ["itemId": "draft-hidden", "type": "text", "text": "Internal draft next to valid empty authoritative say"],
          [
            "itemId": "say-empty",
            "type": "tool_call",
            "toolName": "lody_pa_say",
            "isPaSay": true,
            "status": "completed",
            "paSay": [
              "spokeId": "say_empty_auth",
              "parts": [String](),
              "streaming": false,
              "authoritative": true,
              "interactive": true,
              "timestampMs": 1_765_447_200_500.0,
            ],
          ],
        ],
      ],
      [
        "id": "a-card-say",
        "role": "assistant",
        "status": "completed",
        "finished": true,
        "timestamp": "2025-12-11T10:00:02.000Z",
        "startedAt": 1_765_447_202_000.0,
        "endedAt": 1_765_447_208_000.0,
        "items": [
          [
            "itemId": "deleg-5s",
            "type": "tool_call",
            "toolName": "lody_session_chat",
            "status": "completed",
            "recordedAtMs": 1_765_447_205_000.0,
            "paDelegationCards": [
              ["kind": "chat", "sessionId": "child-5s", "status": "succeeded", "title": "Worker 5s"],
            ],
          ],
          [
            "itemId": "say-1s",
            "type": "tool_call",
            "toolName": "lody_pa_say",
            "isPaSay": true,
            "status": "completed",
            "paSay": [
              "spokeId": "say_after_card",
              "parts": ["Speech emitted after delegation card"],
              "streaming": false,
              "authoritative": true,
              "interactive": true,
              "timestampMs": 1_765_447_201_000.0,
            ],
          ],
        ],
      ],
      [
        "id": "u-mid-3s",
        "role": "user",
        "status": "completed",
        "finished": true,
        "timestamp": "2025-12-11T10:00:03.000Z",
        "items": [["itemId": "tu3", "type": "text", "text": "User at +3s"]],
      ],
      [
        "id": "a-plan-fb",
        "role": "assistant",
        "status": "completed",
        "finished": true,
        "timestamp": "2025-12-11T10:00:30.000Z",
        "startedAt": 1_765_447_230_000.0,
        "endedAt": 1_765_447_240_000.0,
        "items": [
          ["itemId": "p-t1", "type": "text", "text": "Before plan"],
          [
            "itemId": "p-plan",
            "type": "plan",
            "entries": [
              ["content": "Review changes", "status": "pending", "priority": "high"],
            ],
          ],
          ["itemId": "p-t2", "type": "text", "text": "Between plan and delegation"],
          [
            "itemId": "p-deleg",
            "type": "tool_call",
            "toolName": "lody_session_chat",
            "status": "completed",
            "recordedAtMs": 1_765_447_235_000.0,
            "paDelegationCards": [
              ["kind": "chat", "sessionId": "child-plan", "status": "succeeded", "title": "Helper"],
            ],
          ],
          ["itemId": "p-t3", "type": "text", "text": "After delegation"],
        ],
      ],
    ])

    let config = ChatPaConfig(enabled: true, style: "telegram", displayName: "Hebi8")
    let collapsed = PaTranscript.project(entries: entries, config: config, expandedWork: [], now: 1_765_447_245_000.0)
    XCTAssertTrue(collapsed.duplicateRowIds.isEmpty)

    // F12: empty-parts authoritative say suppresses public draft fallback bubble while keeping draft inside folded work.
    XCTAssertFalse(collapsed.rows.contains { $0.entryID == "a-empty-auth" && $0.kind == "pa_bubble" })
    XCTAssertEqual(collapsed.rows.filter { $0.entryID == "a-empty-auth" && $0.kind == "duration" }.count, 1)
    let expandedEmpty = PaTranscript.project(
      entries: entries,
      config: config,
      expandedWork: ["a-empty-auth"],
      now: 1_765_447_245_000.0
    )
    XCTAssertTrue(expandedEmpty.duplicateRowIds.isEmpty)
    XCTAssertTrue(expandedEmpty.rows.contains { $0.id == "a-empty-auth:draft-hidden" && $0.kind == "text" })

    // F08: u-mid-3s (+3s) sorts before deleg-5s (+5s), and say_after_card clamps monotonically to +5s AFTER deleg-5s.
    let interleaved = collapsed.rows.filter { $0.entryID == "u-mid-3s" || $0.entryID == "a-card-say" }
    XCTAssertEqual(interleaved.map(\.kind), ["pa_bubble", "operationCard", "pa_bubble"])
    let midUserRow = try XCTUnwrap(interleaved.first)
    let clampedSayRow = try XCTUnwrap(interleaved.last)
    XCTAssertEqual(midUserRow.paBubble?.targetId, "u-mid-3s")
    XCTAssertEqual(clampedSayRow.paBubble?.targetId, "say_after_card")
    XCTAssertEqual(clampedSayRow.paBubble?.timestampMs, 1_765_447_205_000.0)

    // F09 + F08: `plan` and `delegation` split fallback blocks into desktop-aligned targetIds and monotonic timestamps.
    let planFbRows = collapsed.rows.filter { $0.entryID == "a-plan-fb" }
    XCTAssertEqual(planFbRows.map(\.kind), ["pa_bubble", "plan", "pa_bubble", "operationCard", "pa_bubble"])
    let planBubbles = planFbRows.compactMap(\.paBubble)
    XCTAssertEqual(planBubbles.map(\.targetId), ["a-plan-fb", "a-plan-fb-fallback-1", "a-plan-fb-fallback-2"])
    XCTAssertEqual(planBubbles.map(\.timestampMs), [1_765_447_230_000.0, 1_765_447_230_000.0, 1_765_447_235_000.0])
  }

  func testDerivedRowNamespaceIsolationAnsweredQuestionEmptyPlanGoalAndProvisionalSpokeIdEmptySay() throws {
    // Covers G01 (`ChatItem.Permission.kind` decoding for settled `ask_user_question`),
    // G04 (operation `:created`, delegation `:card:pa-deleg:...`, and carried `:plan` row-ID isolation from pending permission tool IDs),
    // G15 (empty `plan` and `goal` native boundaries splitting fallback targetIds),
    // and G16 (completed empty-parts `paSay` whose `spokeId` matches `provisionalPaSaySpokeId` suppressing draft fallback).
    let collisionPayload: [[String: Any]] = [
      [
        "id": "a",
        "role": "assistant",
        "status": "completed",
        "finished": true,
        "timestamp": "2025-12-11T10:00:00.000Z",
        "startedAt": 1_765_447_200_000.0,
        "endedAt": 1_765_447_210_000.0,
        "items": [
          [
            "itemId": "op1",
            "type": "operation_completion",
            "operation": [
              "cards": [
                [
                  "id": "child-op",
                  "kind": "created",
                  "sessionId": "child-op",
                  "label": "Created session",
                  "status": "succeeded",
                ],
              ],
              "notices": [[String: Any]](),
            ],
          ],
          [
            "itemId": "op1:created",
            "type": "tool_call",
            "toolName": "Bash",
            "title": "echo op1-created",
            "status": "pending",
            "permission": ["pending": true, "requestId": "req-op1-created"],
          ],
          [
            "itemId": "d",
            "type": "tool_call",
            "toolName": "lody_session_create",
            "title": "lody_session_create",
            "status": "completed",
            "paDelegationCards": [
              ["kind": "create", "sessionId": "child", "status": "succeeded", "title": "Spawned child"],
            ],
          ],
          [
            "itemId": "d:created",
            "type": "tool_call",
            "toolName": "Bash",
            "title": "echo d-created",
            "status": "pending",
            "permission": ["pending": true, "requestId": "req-d-created"],
          ],
          [
            "itemId": "d:card:pa-deleg:0:child",
            "type": "tool_call",
            "toolName": "Bash",
            "title": "echo d-card",
            "status": "pending",
            "permission": ["pending": true, "requestId": "req-d-card"],
          ],
          [
            "itemId": "c",
            "type": "tool_call",
            "kind": "switch_mode",
            "title": "Exit plan mode",
            "status": "completed",
            "plan": "# Implementation Plan\n1. Ship safely",
          ],
          [
            "itemId": "c:plan",
            "type": "tool_call",
            "toolName": "Bash",
            "title": "echo c-plan",
            "status": "pending",
            "permission": ["pending": true, "requestId": "req-c-plan"],
          ],
        ],
      ],
    ]
    let collisionData = try JSONSerialization.data(withJSONObject: collisionPayload)
    let collisionJson = try XCTUnwrap(String(data: collisionData, encoding: .utf8))
    let preparedEntries = try PreparedChatEntries.decode(collisionJson)
    let config = ChatPaConfig(enabled: true, style: "telegram", displayName: "Hebi8")
    let collisionProj = PaTranscript.project(entries: preparedEntries, config: config, now: 1_765_447_215_000.0)
    XCTAssertTrue(collisionProj.duplicateRowIds.isEmpty, "Unexpected duplicates: \(collisionProj.duplicateRowIds)")
    XCTAssertEqual(Set(collisionProj.rawRowIds).count, collisionProj.rawRowIds.count)

    let visibleCollisionRows = ChatOperationPresentation.visible(collisionProj.rows, expanded: [], titles: [:])
    XCTAssertEqual(Set(visibleCollisionRows.map(\.id)).count, visibleCollisionRows.count)
    for expectedPermItemId in ["op1:created", "d:created", "d:card:pa-deleg:0:child", "c:plan"] {
      let permRow = try XCTUnwrap(
        visibleCollisionRows.first { $0.id == "a:\(expectedPermItemId)" },
        "Missing pending permission row for \(expectedPermItemId)"
      )
      XCTAssertEqual(permRow.kind, "tool_call")
      XCTAssertEqual(permRow.itemID, expectedPermItemId)
      XCTAssertTrue(permRow.attention)
      XCTAssertTrue(permRow.actionable)
    }
    XCTAssertEqual(visibleCollisionRows.filter { $0.kind == "operationCard" }.count, 2)
    XCTAssertEqual(visibleCollisionRows.filter { $0.kind == "proposed_plan" }.count, 1)

    // G01 + G15 + G16
    let boundaryEntries = try decodeEntries([
      [
        "id": "a-empty-plan",
        "role": "assistant",
        "status": "completed",
        "finished": true,
        "timestamp": "2025-12-11T10:00:20.000Z",
        "startedAt": 1_765_447_220_000.0,
        "endedAt": 1_765_447_221_000.0,
        "items": [
          ["itemId": "ep-t1", "type": "text", "text": "A"],
          ["itemId": "ep-plan", "type": "plan", "entries": [[String: Any]]()],
          ["itemId": "ep-t2", "type": "text", "text": "B"],
        ],
      ],
      [
        "id": "a-goal-q",
        "role": "assistant",
        "status": "completed",
        "finished": true,
        "timestamp": "2025-12-11T10:00:30.000Z",
        "startedAt": 1_765_447_230_000.0,
        "endedAt": 1_765_447_232_000.0,
        "items": [
          ["itemId": "gq-t1", "type": "text", "text": "Before goal"],
          ["itemId": "gq-goal", "type": "goal", "objective": "Ship Hebi8 PA v3", "status": "active"],
          ["itemId": "gq-t2", "type": "text", "text": "Between goal and question"],
          [
            "itemId": "gq-q1",
            "type": "tool_call",
            "kind": "other",
            "title": "Clarify deployment window",
            "status": "completed",
            "hasDetail": true,
            "permission": [
              "requestId": "req-q1",
              "pending": false,
              "kind": "ask_user_question",
              "chosenOptionId": "opt-now",
              "options": [
                ["optionId": "opt-now", "name": "Deploy now", "kind": "allow_once"],
              ],
            ],
          ],
          ["itemId": "gq-t3", "type": "text", "text": "After question"],
        ],
      ],
      [
        "id": "a-prov-empty",
        "role": "assistant",
        "status": "completed",
        "finished": true,
        "timestamp": "2025-12-11T10:00:40.000Z",
        "startedAt": 1_765_447_240_000.0,
        "endedAt": 1_765_447_241_000.0,
        "items": [
          ["itemId": "draft-priv", "type": "text", "text": "private"],
          [
            "itemId": "c",
            "type": "tool_call",
            "toolName": "lody_pa_say",
            "isPaSay": true,
            "status": "completed",
            "paSay": [
              "spokeId": "say_c",
              "parts": [String](),
              "streaming": false,
              "authoritative": false,
              "interactive": true,
              "timestampMs": 1_765_447_240_000.0,
            ],
          ],
        ],
      ],
    ])

    let boundaryProj = PaTranscript.project(entries: boundaryEntries, config: config, now: 1_765_447_245_000.0)
    XCTAssertTrue(boundaryProj.duplicateRowIds.isEmpty)

    let emptyPlanRows = boundaryProj.rows.filter { $0.entryID == "a-empty-plan" }
    XCTAssertEqual(emptyPlanRows.map(\.kind), ["pa_bubble", "pa_bubble"])
    XCTAssertEqual(emptyPlanRows.compactMap { $0.paBubble?.targetId }, ["a-empty-plan", "a-empty-plan-fallback-1"])
    XCTAssertEqual(emptyPlanRows.map(\.text), ["A", "B"])

    let goalQRows = boundaryProj.rows.filter { $0.entryID == "a-goal-q" }
    XCTAssertEqual(goalQRows.map(\.kind), ["pa_bubble", "goal", "pa_bubble", "tool_call", "pa_bubble"])
    XCTAssertEqual(goalQRows.first { $0.kind == "goal" }?.text, "Ship Hebi8 PA v3")
    XCTAssertEqual(
      goalQRows.compactMap { $0.paBubble?.targetId },
      ["a-goal-q", "a-goal-q-fallback-1", "a-goal-q-fallback-2"]
    )

    XCTAssertFalse(boundaryProj.rows.contains { $0.entryID == "a-prov-empty" && $0.kind == "pa_bubble" })
    XCTAssertEqual(boundaryProj.rows.filter { $0.entryID == "a-prov-empty" && $0.kind == "duration" }.count, 1)
    let expandedProvEmpty = PaTranscript.project(
      entries: boundaryEntries,
      config: config,
      expandedWork: ["a-prov-empty"],
      now: 1_765_447_245_000.0
    )
    XCTAssertTrue(expandedProvEmpty.duplicateRowIds.isEmpty)
    XCTAssertTrue(expandedProvEmpty.rows.contains { $0.id == "a-prov-empty:draft-priv" && $0.kind == "text" })
  }

  func testCrossEntryUserCollisionLiveStatusThinkFilterMixedOperationBatchScrollAndWithID() async throws {
    let config = ChatPaConfig(enabled: true, style: "telegram")

    // 1. H11 Counterexample A: User entry `a:b` (`"a:b:user"`) + Assistant entry `a` with pending Bash `itemId = "b:user"`
    // tested in BOTH physical orders (user-before-assistant and assistant-before-user).
    let userEntryObj: [String: Any] = [
      "id": "a:b",
      "role": "user",
      "status": "completed",
      "finished": true,
      "timestamp": "2025-12-11T10:00:05.000Z",
      "paDelivery": "delivered",
      "items": [["itemId": "ut", "type": "text", "text": "User message in a:b"]],
    ]
    let assistantEntryObj: [String: Any] = [
      "id": "a",
      "role": "assistant",
      "status": "streaming",
      "finished": false,
      "timestamp": "2025-12-11T10:00:00.000Z",
      "startedAt": 1_765_447_200_000.0,
      "items": [
        [
          "itemId": "b:user",
          "type": "tool_call",
          "toolName": "Bash",
          "kind": "execute",
          "title": "Bash",
          "status": "pending",
          "hasDetail": true,
          "permission": [
            "requestId": "req-b-user",
            "pending": true,
            "options": [["optionId": "yes", "name": "Allow", "kind": "allow_once"]],
          ],
        ],
      ],
    ]

    for objects in [[userEntryObj, assistantEntryObj], [assistantEntryObj, userEntryObj]] {
      let decoded = try decodeEntries(objects)
      let proj = PaTranscript.project(entries: decoded, config: config, now: 1_765_447_210_000.0)
      XCTAssertTrue(proj.duplicateRowIds.isEmpty)
      XCTAssertEqual(Set(proj.rawRowIds).count, proj.rawRowIds.count)
      let userRow = try XCTUnwrap(proj.rows.first { $0.entryID == "a:b" && $0.kind == "pa_bubble" })
      XCTAssertEqual(userRow.id, "a:b:user")
      XCTAssertEqual(userRow.text, "User message in a:b")
      let permRow = try XCTUnwrap(proj.rows.first { $0.entryID == "a" && $0.kind == "tool_call" })
      XCTAssertEqual(permRow.itemID, "b:user")
      XCTAssertTrue(permRow.attention)
      XCTAssertTrue(permRow.actionable)
      XCTAssertNotEqual(permRow.id, userRow.id)
    }

    // 2. H11 Counterexample B + H12: End-to-end `LodyChatView` (`showsThoughts == false`, `setEntries` + `scheduleUpdate`)
    // with finished entry `"__live_status__"`, pending `"duration"` tool, non-empty `liveStatusLabel`, AND pending `kind == "think"` compaction tool!
    let liveAndThinkObjects: [[String: Any]] = [
      [
        "id": "__live_status__",
        "role": "assistant",
        "status": "completed",
        "finished": true,
        "timestamp": "2025-12-11T10:00:00.000Z",
        "startedAt": 1_765_447_200_000.0,
        "endedAt": 1_765_447_202_000.0,
        "items": [
          [
            "itemId": "duration",
            "type": "tool_call",
            "toolName": "Bash",
            "kind": "execute",
            "title": "Approve live-status collision tool",
            "status": "pending",
            "hasDetail": true,
            "permission": [
              "requestId": "req-live-dur",
              "pending": true,
              "options": [["optionId": "yes", "name": "Allow", "kind": "allow_once"]],
            ],
          ],
          ["itemId": "hidden-thought", "type": "thought", "text": "Internal chain of thought"],
          [
            "itemId": "hidden-think-tool",
            "type": "tool_call",
            "kind": "think",
            "title": "Passive think step",
            "status": "completed",
          ],
          [
            "itemId": "c-think-perm",
            "type": "tool_call",
            "kind": "think",
            "activityKind": "context_compaction",
            "title": "Compact context",
            "status": "pending",
            "hasDetail": true,
            "permission": [
              "requestId": "rc",
              "pending": true,
              "options": [["optionId": "yes", "name": "Yes", "kind": "allow_once"]],
            ],
          ],
        ],
      ],
    ]
    let jsonData = try JSONSerialization.data(withJSONObject: liveAndThinkObjects)
    let jsonString = try XCTUnwrap(String(data: jsonData, encoding: .utf8))

    for paEnabled in [true, false] {
      let chat = LodyChatView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
      chat.showsThoughts = false
      chat.paConfig = ChatPaConfig(enabled: paEnabled, style: paEnabled ? "telegram" : "lody")
      chat.liveStatusLabel = "Reconnecting stream..."
      chat.preparedEntries = try PreparedChatEntries(jsonString)
      chat.setEntries(jsonString, animate: false)
      chat.scheduleUpdate()
      await settle(chat)

      XCTAssertNil(chat.displayError)
      let snapshotIDs = chat.dataSource.snapshot().itemIdentifiers
      XCTAssertEqual(Set(snapshotIDs).count, snapshotIDs.count)
      let renderedRows = snapshotIDs.compactMap { chat.rows[$0] }
      XCTAssertFalse(renderedRows.contains { $0.itemID == "hidden-thought" })
      XCTAssertFalse(renderedRows.contains { $0.itemID == "hidden-think-tool" })

      if paEnabled {
        let thinkPermRow = try XCTUnwrap(renderedRows.first { $0.itemID == "c-think-perm" })
        XCTAssertEqual(thinkPermRow.kind, "tool_call")
        XCTAssertTrue(thinkPermRow.attention)
        XCTAssertTrue(thinkPermRow.actionable)

        let durPermRow = try XCTUnwrap(renderedRows.first { $0.entryID == "__live_status__" && $0.itemID == "duration" })
        XCTAssertEqual(durPermRow.kind, "tool_call")
        XCTAssertTrue(durPermRow.attention)

        let liveBannerRow = try XCTUnwrap(renderedRows.first { $0.kind == "duration" && $0.text == "Reconnecting stream..." })
        XCTAssertNotEqual(liveBannerRow.id, durPermRow.id)
        XCTAssertNotEqual(liveBannerRow.entryID, "__live_status__")
      } else {
        let summaryRow = try XCTUnwrap(renderedRows.first { $0.entryID == "__live_status__" && $0.kind == "summary" })
        XCTAssertEqual(summaryRow.id, "__live_status__:process")
        XCTAssertEqual(summaryRow.processStartID, "duration")
        XCTAssertTrue(summaryRow.attention)
        XCTAssertTrue(summaryRow.actionable)

        let turnDurationRow = try XCTUnwrap(renderedRows.first { $0.id == "__live_status__:duration" })
        let liveBannerRow = try XCTUnwrap(renderedRows.first { $0.kind == "duration" && $0.text == "Reconnecting stream..." })
        XCTAssertNotEqual(liveBannerRow.id, turnDurationRow.id)
        XCTAssertNotEqual(liveBannerRow.entryID, "__live_status__")

        // Verify the ordinary-chat process sheet started from `summaryRow.processStartID` surfaces
        // both pending tools (`duration` and `c-think-perm`) while keeping passive thoughts hidden.
        let processChat = LodyChatView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        processChat.showsThoughts = false
        processChat.paConfig = ChatPaConfig(enabled: false, style: "lody")
        processChat.processEntryID = "__live_status__"
        processChat.processStartID = summaryRow.processStartID
        processChat.preparedEntries = try PreparedChatEntries(jsonString)
        processChat.setEntries(jsonString, animate: false)
        processChat.scheduleUpdate()
        await settle(processChat)

        XCTAssertNil(processChat.displayError)
        let processIDs = processChat.dataSource.snapshot().itemIdentifiers
        XCTAssertEqual(Set(processIDs).count, processIDs.count)
        let processRows = processIDs.compactMap { processChat.rows[$0] }
        XCTAssertFalse(processRows.contains { $0.itemID == "hidden-thought" })
        XCTAssertFalse(processRows.contains { $0.itemID == "hidden-think-tool" })

        let procDurPerm = try XCTUnwrap(processRows.first { $0.itemID == "duration" })
        XCTAssertEqual(procDurPerm.kind, "tool_call")
        XCTAssertTrue(procDurPerm.attention)
        XCTAssertTrue(procDurPerm.actionable)

        let procThinkPerm = try XCTUnwrap(processRows.first { $0.itemID == "c-think-perm" })
        XCTAssertEqual(procThinkPerm.kind, "tool_call")
        XCTAssertTrue(procThinkPerm.attention)
        XCTAssertTrue(procThinkPerm.actionable)
      }
    }

    // 3. H14: Mixed `operation_completion_batch` card orders (`[reply, created]` and `[created, reply, created]`)
    // never emit 0-count headers and never duplicate `created` cards in `ChatOperationPresentation.visible`.
    let replyCard = ChatOperationCard(
      id: "rep-1",
      kind: "reply",
      sessionId: "sess-reply",
      label: "Reviewer",
      status: "succeeded",
      detail: "LGTM",
      reply: nil
    )
    let createdCard1 = ChatOperationCard(
      id: "cre-1",
      kind: "created",
      sessionId: "sess-created-1",
      label: "Worker 1",
      status: "succeeded",
      detail: "Spawned 1",
      reply: nil
    )
    let createdCard2 = ChatOperationCard(
      id: "cre-2",
      kind: "created",
      sessionId: "sess-created-2",
      label: "Worker 2",
      status: "succeeded",
      detail: "Spawned 2",
      reply: nil
    )
    let notice = ChatOperationPresentation.Notice(kind: "batchCompleted", detail: nil, count: 2)

    let mixedReplyThenCreated = ChatOperationPresentation(cards: [replyCard, createdCard1], notices: [notice])
    let rawMixed1 = mixedReplyThenCreated.rows(entryID: "e-op", itemID: "op-1")
    let visMixed1 = ChatOperationPresentation.visible(rawMixed1, expanded: [], titles: [:])
    let grpMixed1 = ChatOperationGrouping.rows(visMixed1, roots: [:], opened: [])
    XCTAssertEqual(visMixed1.map(\.kind), ["operationNotice", "operationCard", "operationHeader", "operationCard"])
    XCTAssertEqual(Set(visMixed1.map(\.id)).count, visMixed1.count)
    XCTAssertEqual(grpMixed1.filter { $0.kind == "operationCard" }.count, 2)
    XCTAssertTrue(grpMixed1.allSatisfy { $0.operationPeers.isEmpty })

    let mixedSandwich = ChatOperationPresentation(cards: [createdCard1, replyCard, createdCard2], notices: [])
    let rawMixed2 = mixedSandwich.rows(entryID: "e-op", itemID: "op-2")
    let visMixed2 = ChatOperationPresentation.visible(rawMixed2, expanded: [], titles: [:])
    XCTAssertEqual(
      visMixed2.map(\.kind),
      ["operationHeader", "operationCard", "operationCard", "operationHeader", "operationCard"]
    )
    XCTAssertEqual(Set(visMixed2.map(\.id)).count, visMixed2.count)

    // 4. S01: Production `LodyChatView.resolvePaScrollTargetRow` gives exact `paBubble?.targetId`
    // priority over an earlier `duration` row sharing `entryID == targetId`.
    let scrollEntries = try decodeEntries([
      [
        "id": "a-scroll",
        "role": "assistant",
        "status": "completed",
        "finished": true,
        "timestamp": "2025-12-11T10:00:10.000Z",
        "startedAt": 1_765_447_210_000.0,
        "endedAt": 1_765_447_212_000.0,
        "items": [
          ["itemId": "tool-1", "type": "tool_call", "toolName": "Read", "kind": "read", "status": "completed"],
          ["itemId": "fb-text", "type": "text", "text": "Fallback target bubble"],
        ],
      ],
    ])
    let scrollProj = PaTranscript.project(entries: scrollEntries, config: config, now: 1_765_447_215_000.0)
    XCTAssertEqual(scrollProj.rows.first?.kind, "duration")
    XCTAssertEqual(scrollProj.rows.first?.entryID, "a-scroll")
    let exactMatch = LodyChatView.resolvePaScrollTargetRow(in: scrollProj.rows, targetId: "a-scroll")
    XCTAssertEqual(exactMatch?.kind, "pa_bubble")
    XCTAssertEqual(exactMatch?.text, "Fallback target bubble")

    // 4b. S02 (overlay collision): `pendingSend` attachments, bubble, and delivery rows avoid colliding
    // with existing projected tool rows (`pending:id:attachments`, `pending:id:user`, `pending:id:delivery`,
    // `pending:id:delivery#overlay:1`) while keeping `liveStatusLabel` wired to the rekeyed delivery row.
    let pendingCollisionAssistant: [String: Any] = [
      "id": "pending",
      "role": "assistant",
      "status": "completed",
      "finished": true,
      "timestamp": "2025-12-11T10:00:00.000Z",
      "startedAt": 1_765_447_200_000.0,
      "endedAt": 1_765_447_201_000.0,
      "items": [
        [
          "itemId": "id:attachments",
          "type": "tool_call",
          "toolName": "Bash",
          "kind": "execute",
          "title": "Tool attachments collision",
          "status": "pending",
          "permission": [
            "requestId": "req-att",
            "pending": true,
            "options": [["optionId": "yes", "name": "Allow", "kind": "allow_once"]],
          ],
        ],
        [
          "itemId": "id:user",
          "type": "tool_call",
          "toolName": "Bash",
          "kind": "execute",
          "title": "Tool user collision",
          "status": "pending",
          "permission": [
            "requestId": "req-usr",
            "pending": true,
            "options": [["optionId": "yes", "name": "Allow", "kind": "allow_once"]],
          ],
        ],
        [
          "itemId": "id:delivery",
          "type": "tool_call",
          "toolName": "Bash",
          "kind": "execute",
          "title": "Tool delivery collision",
          "status": "pending",
          "permission": [
            "requestId": "req-del-0",
            "pending": true,
            "options": [["optionId": "yes", "name": "Allow", "kind": "allow_once"]],
          ],
        ],
        [
          "itemId": "id:delivery#overlay:1",
          "type": "tool_call",
          "toolName": "Bash",
          "kind": "execute",
          "title": "Tool delivery overlay-1 collision",
          "status": "pending",
          "permission": [
            "requestId": "req-del-1",
            "pending": true,
            "options": [["optionId": "yes", "name": "Allow", "kind": "allow_once"]],
          ],
        ],
        [
          "itemId": "id:pending",
          "type": "tool_call",
          "toolName": "Bash",
          "kind": "execute",
          "title": "Tool failed-pending collision",
          "status": "pending",
          "permission": [
            "requestId": "req-pend-0",
            "pending": true,
            "options": [["optionId": "yes", "name": "Allow", "kind": "allow_once"]],
          ],
        ],
      ],
    ]
    let pendingCollisionData = try JSONSerialization.data(withJSONObject: [pendingCollisionAssistant])
    let pendingCollisionJSON = try XCTUnwrap(String(data: pendingCollisionData, encoding: .utf8))
    let (overlayWindow, overlayChat) = makeAttachedChatView()
    defer { overlayWindow.isHidden = true }
    var pressedActivities: [[String: Any]] = []
    var retriedSends: [[String: Any]] = []
    overlayChat.onActivityPress = { payload in pressedActivities.append(payload) }
    overlayChat.onRetrySend = { payload in retriedSends.append(payload) }
    overlayChat.paConfig = config
    overlayChat.pendingSend = ChatPendingSend(
      id: "pending:id",
      text: "Optimistic pending text",
      attachments: [
        ChatPendingSend.Attachment(
          id: "att-1",
          name: "photo.png",
          uri: "file:///tmp/photo.png",
          kind: "image"
        ),
      ],
      status: "Uploading",
      startedAt: 1_765_447_205_000.0,
      reconnect: true,
      phase: "uploaded"
    )
    overlayChat.liveStatusLabel = "Reconnecting pending stream..."
    overlayChat.preparedEntries = try PreparedChatEntries(pendingCollisionJSON)
    overlayChat.setEntries(pendingCollisionJSON, animate: false)
    let firstTargetEpoch = overlayChat.pendingSnapshotEpoch
    overlayChat.scheduleUpdate()
    try await waitUntil {
      overlayChat.appliedSnapshotEpoch >= firstTargetEpoch
        && overlayChat.appliedSnapshotEpoch == overlayChat.pendingSnapshotEpoch
        && !overlayChat.applying
        && !overlayChat.needsApply
    }

    XCTAssertNil(overlayChat.displayError)
    let overlayIDs = overlayChat.dataSource.snapshot().itemIdentifiers
    XCTAssertEqual(Set(overlayIDs).count, overlayIDs.count)
    let overlayRows = overlayIDs.compactMap { overlayChat.rows[$0] }
    for expectedToolID in ["id:attachments", "id:user", "id:delivery", "id:delivery#overlay:1", "id:pending"] {
      let toolRow = try XCTUnwrap(overlayRows.first { $0.entryID == "pending" && $0.itemID == expectedToolID })
      XCTAssertEqual(toolRow.id, "pending:\(expectedToolID)")
      XCTAssertEqual(toolRow.kind, "tool_call")
      XCTAssertTrue(toolRow.attention)
      XCTAssertTrue(toolRow.actionable)
    }
    let rekeyedAttachments = try XCTUnwrap(overlayRows.first { $0.kind == "attachments" && $0.entryID == "pending:id" })
    XCTAssertEqual(rekeyedAttachments.id, "pending:id:attachments#overlay:1")
    let rekeyedDelivery = try XCTUnwrap(overlayRows.first { $0.kind == "delivery" && $0.entryID == "pending:id" })
    XCTAssertEqual(rekeyedDelivery.id, "pending:id:delivery#overlay:2")
    XCTAssertEqual(rekeyedDelivery.text, "Reconnecting pending stream...")
    XCTAssertEqual(overlayChat.activePendingDeliveryRowID, "pending:id:delivery#overlay:2")
    let rekeyedBubble = try XCTUnwrap(overlayRows.first { $0.kind == "pa_bubble" && $0.entryID == "pending:id" })
    XCTAssertEqual(rekeyedBubble.id, "pending:id:user#overlay:1")
    XCTAssertEqual(overlayChat.activePendingUserRowID, "pending:id:user#overlay:1")

    // J08: Tapping real permission tools MUST route to `onActivityPress`, NEVER `onRetrySend`,
    // while tapping the rekeyed `#overlay:2` delivery row MUST route to `onRetrySend(pendingActions: true)`.
    for expectedToolID in ["id:delivery", "id:delivery#overlay:1", "id:user", "id:attachments", "id:pending"] {
      pressedActivities.removeAll()
      retriedSends.removeAll()
      let toolPath = try XCTUnwrap(overlayChat.dataSource.indexPath(for: "pending:\(expectedToolID)"))
      overlayChat.collectionView(overlayChat.collection, didSelectItemAt: toolPath)
      XCTAssertEqual(retriedSends.count, 0, "Real tool pending:\(expectedToolID) must never trigger pendingSend recovery")
      XCTAssertEqual(pressedActivities.count, 1)
      XCTAssertEqual(pressedActivities.first?["entryId"] as? String, "pending")
      XCTAssertEqual(pressedActivities.first?["itemId"] as? String, expectedToolID)
    }
    pressedActivities.removeAll()
    retriedSends.removeAll()
    let deliveryOverlayPath = try XCTUnwrap(overlayChat.dataSource.indexPath(for: "pending:id:delivery#overlay:2"))
    overlayChat.collectionView(overlayChat.collection, didSelectItemAt: deliveryOverlayPath)
    XCTAssertEqual(pressedActivities.count, 0, "Rekeyed delivery overlay must not fall through to openProcess")
    XCTAssertEqual(retriedSends.count, 1)
    XCTAssertEqual(retriedSends.first?["id"] as? String, "pending:id")
    XCTAssertEqual(retriedSends.first?["pendingActions"] as? Bool, true)

    // J08 (failed pending branch): failed `pendingSend` rekeys to `pending:id:pending#overlay:1` and routes cleanly.
    overlayChat.pendingSend = ChatPendingSend(
      id: "pending:id",
      text: "Optimistic pending text",
      attachments: [],
      status: "Network lost",
      startedAt: 1_765_447_205_000.0,
      failed: true
    )
    overlayChat.applyRows()
    await settle(overlayChat)
    XCTAssertEqual(overlayChat.activePendingFailedRowID, "pending:id:pending#overlay:1")
    pressedActivities.removeAll()
    retriedSends.removeAll()
    let realPendingToolPath = try XCTUnwrap(overlayChat.dataSource.indexPath(for: "pending:id:pending"))
    overlayChat.collectionView(overlayChat.collection, didSelectItemAt: realPendingToolPath)
    XCTAssertEqual(retriedSends.count, 0)
    XCTAssertEqual(pressedActivities.first?["itemId"] as? String, "id:pending")

    pressedActivities.removeAll()
    retriedSends.removeAll()
    let failedOverlayPath = try XCTUnwrap(overlayChat.dataSource.indexPath(for: "pending:id:pending#overlay:1"))
    overlayChat.collectionView(overlayChat.collection, didSelectItemAt: failedOverlayPath)
    XCTAssertEqual(pressedActivities.count, 0)
    XCTAssertEqual(retriedSends.count, 1)
    XCTAssertEqual(retriedSends.first?["id"] as? String, "pending:id")
    XCTAssertNil(retriedSends.first?["pendingActions"])

    // S01: Once authoritative user entry `"pending:id"` lands with distinct authoritative text and `pendingSend` clears,
    // wait for the second snapshot epoch to actually render & apply on the attached window.
    let landedUserEntry: [String: Any] = [
      "id": "pending:id",
      "role": "user",
      "status": "completed",
      "finished": true,
      "timestamp": "2025-12-11T10:00:05.000Z",
      "paDelivery": "delivered",
      "items": [["itemId": "u-txt", "type": "text", "text": "Authoritative landed text"]],
    ]
    let landedData = try JSONSerialization.data(withJSONObject: [pendingCollisionAssistant, landedUserEntry])
    let landedJSON = try XCTUnwrap(String(data: landedData, encoding: .utf8))
    overlayChat.pendingSend = nil
    overlayChat.liveStatusLabel = nil
    overlayChat.preparedEntries = try PreparedChatEntries(landedJSON)
    overlayChat.setEntries(landedJSON, animate: false)
    let secondTargetEpoch = overlayChat.pendingSnapshotEpoch
    XCTAssertGreaterThan(secondTargetEpoch, firstTargetEpoch)
    overlayChat.scheduleUpdate()
    try await waitUntil(timeout: 3.0) {
      overlayChat.renderedSnapshotEpoch >= secondTargetEpoch
        && overlayChat.appliedSnapshotEpoch >= secondTargetEpoch
        && overlayChat.appliedSnapshotEpoch == overlayChat.pendingSnapshotEpoch
        && !overlayChat.applying
        && !overlayChat.needsApply
        && !overlayChat.dataSource.snapshot().itemIdentifiers.contains("pending:id:delivery#overlay:2")
    }
    XCTAssertNil(overlayChat.displayError)
    let landedSnapshotIDs = overlayChat.dataSource.snapshot().itemIdentifiers
    XCTAssertEqual(Set(landedSnapshotIDs).count, landedSnapshotIDs.count)
    XCTAssertFalse(landedSnapshotIDs.contains("pending:id:user#overlay:1"))
    XCTAssertFalse(landedSnapshotIDs.contains("pending:id:delivery#overlay:2"))
    XCTAssertFalse(landedSnapshotIDs.contains("pending:id:pending#overlay:1"))
    let landedRows = landedSnapshotIDs.compactMap { overlayChat.rows[$0] }
    let landedUserBubbles = landedRows.filter { $0.kind == "pa_bubble" && $0.entryID == "pending:id" }
    XCTAssertEqual(landedUserBubbles.count, 1)
    XCTAssertEqual(landedUserBubbles.first?.id, "pending:id:user")
    XCTAssertEqual(landedUserBubbles.first?.text, "Authoritative landed text")
    XCTAssertEqual(landedUserBubbles.first?.paBubble?.interactive, true)
    XCTAssertEqual(landedUserBubbles.first?.paBubble?.delivery, "delivered")
    let isolatedAssistantTool = landedRows.first {
      $0.entryID == "pending" && $0.itemID == "id:user" && $0.kind == "tool_call"
    }
    XCTAssertNotNil(isolatedAssistantTool)
    XCTAssertEqual(isolatedAssistantTool?.id, "__pa__:7:pending:item:7:id:user:pending:id:user")

    // 5. S02: Full 55-field `ChatRow.withID` round-trip invariance via synthesized `Equatable`
    var fullRow = ChatRow(id: "orig-id", entryID: "entry-55", kind: "pa_bubble", text: "Non-default text")
    fullRow.references = [ChatTextReference(start: 0, end: 3, kind: "file", target: "README.md", quote: "hi")]
    fullRow.errorMeta = ChatItem.NoticeMeta(reason: "err", code: "E1", message: "boom")
    fullRow.errorRetry = ChatErrorRetryState(
      entryId: "entry-55",
      itemId: "item-55",
      enabled: true,
      pending: true,
      visible: true,
      message: "retry"
    )
    fullRow.errorSignIn = true
    fullRow.planIsLatest = false
    fullRow.planPermissionItemID = "plan-perm-1"
    fullRow.planDecision = ChatPlanDecisionState(
      entryId: "entry-55",
      itemId: "item-55",
      enabled: true,
      pending: true,
      message: "deciding"
    )
    fullRow.symbol = "bolt.fill"
    fullRow.itemID = "item-55"
    fullRow.processStartID = "proc-start-1"
    fullRow.actionable = true
    fullRow.running = true
    fullRow.attention = true
    fullRow.streaming = true
    fullRow.localImageURI = "file:///tmp/pic.png"
    let sampleImg = ChatImage(id: "img-1", fileName: "pic.png", storageSessionId: "s-1", width: 100, height: 80)
    fullRow.image = sampleImg
    fullRow.stack = [
      ChatImagePreviewItem(
        id: "prev-1",
        image: sampleImg,
        localURI: "file:///tmp/pic.png",
        remoteURL: URL(string: "https://example.invalid/pic.png")
      ),
    ]
    fullRow.file = ChatMessageAttachment(id: "att-1", fileName: "doc.pdf")
    fullRow.fileDiff = ChatFileDiff(path: "a.swift", add: 3, del: 1, status: "modified")
    fullRow.fileDiffs = [ChatFileDiff(path: "b.swift", add: 2, del: 0, status: "added")]
    fullRow.attachments = [ChatMessageAttachment(id: "att-2", fileName: "note.txt")]
    fullRow.uploadProgress = ["att-2": ChatAttachmentUploadProgress(phase: "uploading", percent: 50)]
    fullRow.workDurationMs = 4200
    fullRow.imageAsset = "custom-asset"
    fullRow.subagent = ChatSubagentCard(
      actor: "Worker",
      description: "Audit",
      status: "completed",
      detail: "OK",
      background: true,
      groupTitle: "Subagents"
    )
    fullRow.operation = createdCard1
    fullRow.proposal = ChatProposal(kind: "agent_role", action: "create", roleId: "r-1", requesterUserId: "u-1")
    fullRow.proposalDecidable = true
    fullRow.proposalState = ChatProposalState(pending: true, message: "Saving")
    fullRow.proposalInspection = RuntimeContract.InspectProposalResult(
      state: .ready,
      isOwner: true,
      timeZone: "UTC"
    )
    fullRow.operationCurrent = true
    fullRow.operationPeers = [
      ChatOperationPeer(
        card: replyCard,
        text: "Peer",
        detail: "LGTM",
        actionable: true,
        cliType: "builtin",
        agentType: "codex",
        current: true
      ),
    ]
    fullRow.operationCLIType = "builtin"
    fullRow.operationAgentType = "codex"
    fullRow.detail = "Extra detail"
    fullRow.treeChild = true
    fullRow.treeLast = true
    fullRow.treeDown = true
    fullRow.group = "middle"
    fullRow.disclosed = true
    fullRow.author = "u-42"
    fullRow.authorImage = "https://example.invalid/u.png"
    fullRow.authorName = "Alice"
    fullRow.authorTime = "10:00"
    fullRow.readState = "seen"
    fullRow.agentAuthor = ChatMessageAuthor(kind: "agent", sessionId: "s-src", turnId: "t-src", name: "Helper")
    fullRow.authorSourceNavigable = true
    fullRow.authorSourceTitle = "Helper Session"
    fullRow.paBubble = ChatPaBubbleData(
      isFromUser: false,
      targetId: "say_55",
      turnId: "entry-55",
      spokeId: "say_55",
      partIndex: 0,
      displayName: "Hebi8",
      avatar: "A",
      timeLabel: "10:00",
      timestampMs: 1_765_447_200_000.0,
      delivery: "delivered",
      replyTo: ChatPaReplyTo(targetId: "u1", from: "user", linkedSessionId: nil, quote: "q"),
      reactions: [ChatPaReactionPill(emoji: "\u{1F44D}", fromUser: true, fromPa: false, count: 1)],
      quickReactions: ["\u{1F44D}"],
      groupPosition: .middle,
      style: "telegram",
      streaming: true,
      interactive: false
    )
    fullRow.paWakeup = ChatPaWakeup(kind: "wakeup", source: "schedule", summary: "Digest", detail: "Full digest")
    fullRow.paFoldMeta = ChatItem.NoticeMeta(
      reason: nil,
      code: nil,
      message: nil,
      trigger: "manual",
      status: "done",
      foldedCount: 4,
      foldId: "fold-1"
    )

    let rekeyed = fullRow.withID("rekeyed-id")
    XCTAssertEqual(rekeyed.id, "rekeyed-id")
    XCTAssertNotEqual(rekeyed, fullRow)
    XCTAssertEqual(rekeyed.withID("orig-id"), fullRow)
  }

  func testQuoteWireClampingAndNonTailSubagentDetailRefresh() async throws {
    // 1. J09: `PaBubbleCell.quoteExcerpt` & `ChatPaReplyTo.clampWireQuote` obey both 140-Character preview
    // and 1,000-UTF16-unit wire limits without splitting ZWJ grapheme clusters or surrogate pairs.
    let ascii140 = String(repeating: "a", count: 140)
    XCTAssertEqual(PaBubbleCell.quoteExcerpt(from: ascii140), ascii140)

    let ascii141 = String(repeating: "a", count: 141)
    let asciiExcerpt = PaBubbleCell.quoteExcerpt(from: ascii141)
    XCTAssertEqual(asciiExcerpt, String(repeating: "a", count: 139) + "...")
    XCTAssertLessThanOrEqual(asciiExcerpt.utf16.count, 1_000)

    let emoji140 = String(repeating: "\u{1F642}", count: 140)
    let emoji140Excerpt = PaBubbleCell.quoteExcerpt(from: emoji140)
    XCTAssertEqual(emoji140Excerpt, emoji140)
    XCTAssertEqual(emoji140Excerpt.count, 140)
    XCTAssertEqual(emoji140Excerpt.utf16.count, 280)

    let zwjCluster = "\u{1F469}\u{200D}\u{2764}\u{FE0F}\u{200D}\u{1F48B}\u{200D}\u{1F468}"
    let zwj130 = String(repeating: zwjCluster, count: 130)
    XCTAssertEqual(zwj130.count, 130)
    XCTAssertGreaterThan(zwj130.utf16.count, 1_000)
    let zwjExcerpt = PaBubbleCell.quoteExcerpt(from: zwj130)
    XCTAssertLessThanOrEqual(zwjExcerpt.count, 140)
    XCTAssertLessThanOrEqual(zwjExcerpt.unicodeScalars.count, 1_000)
    XCTAssertLessThanOrEqual(zwjExcerpt.utf16.count, 1_000)
    XCTAssertTrue(zwjExcerpt.hasSuffix("..."))
    let zwjBody = String(zwjExcerpt.dropLast(3))
    XCTAssertEqual(zwjBody.count, 90)
    XCTAssertTrue(zwjBody.allSatisfy { String($0) == zwjCluster })

    // Single pathological combining-mark Character (> 1,000 UTF-16 units) falls back to whole scalars <= 1,000 UTF-16.
    let megaCombining = "e" + String(repeating: "\u{0301}", count: 1_500)
    XCTAssertEqual(megaCombining.count, 1)
    let megaExcerpt = PaBubbleCell.quoteExcerpt(from: megaCombining)
    XCTAssertEqual(megaExcerpt.utf16.count, 1_000)
    XCTAssertEqual(megaExcerpt.unicodeScalars.count, 1_000)
    XCTAssertTrue(megaExcerpt.hasSuffix("..."))

    // Wire dictionary also enforces the 1,000-UTF16 ceiling even if constructed directly.
    let directReply = ChatPaReplyTo(targetId: "say_1", from: "pa", linkedSessionId: nil, quote: zwj130)
    let wireQuote = try XCTUnwrap(directReply.wireDictionary["quote"] as? String)
    XCTAssertLessThanOrEqual(wireQuote.utf16.count, 1_000)
    XCTAssertTrue(wireQuote.hasSuffix("..."))

    // 2. J10: Open non-tail subagent child `ItemDetailStore` observes `run.itemRevs`, refreshes across
    // multiple edits without spurious loads when unchanged, and resets pagination cursor on revision bump.
    let olderID = "[\"task-1\",\"older\"]"
    let tailID = "[\"task-1\",\"tail\"]"
    var serverRev = 1
    var requestedCursors: [String?] = []
    var observerCallback: (@MainActor (Int, String?) -> Void)?

    let service = ItemDetailService(
      load: { params in
        XCTAssertEqual(params.itemId, olderID)
        requestedCursors.append(params.cursor)
        if serverRev == 1 {
          if params.cursor == nil {
            return RuntimeContract.ItemDetail(
              itemId: olderID,
              rev: 1,
              blocks: [.string("v1-page1")],
              truncated: true,
              nextCursor: "1"
            )
          }
          return RuntimeContract.ItemDetail(
            itemId: olderID,
            rev: 1,
            blocks: [.string("v1-page2")],
            truncated: false
          )
        }
        return RuntimeContract.ItemDetail(
          itemId: olderID,
          rev: serverRev,
          blocks: [.string("v\(serverRev)-full")],
          truncated: false
        )
      },
      observe: { callback in
        observerCallback = callback
        return {}
      }
    )

    func makeEnvelopeJSON(revision: Int, parentRev: Int, olderRev: Int, tailRev: Int) throws -> String {
      let envelope: [String: Any] = [
        "v": 1,
        "revision": revision,
        "status": "live",
        "entries": [
          [
            "id": "a1",
            "items": [
              [
                "itemId": "task-1",
                "rev": parentRev,
                "type": "subagent_task",
                "run": [
                  "items": [["itemId": tailID, "rev": tailRev]],
                  "itemCount": 2,
                  "itemRevs": [olderID: olderRev],
                ],
              ],
            ],
          ],
        ],
      ]
      let data = try JSONSerialization.data(withJSONObject: envelope)
      return try XCTUnwrap(String(data: data, encoding: .utf8))
    }

    let store = ItemDetailStore(sessionId: "s1", entryId: "a1", itemIds: [olderID], generation: 1, service: service)
    store.start()
    defer { store.finish() }
    try await waitUntil { store.items[olderID]?.loading == false && store.items[olderID]?.detail?.rev == 1 }
    XCTAssertEqual(requestedCursors, [nil])

    observerCallback?(1, try makeEnvelopeJSON(revision: 1, parentRev: 1, olderRev: 1, tailRev: 1))
    store.loadMore(olderID)
    try await waitUntil { store.items[olderID]?.loading == false && store.items[olderID]?.detail?.blocks.count == 2 }
    XCTAssertEqual(requestedCursors, [nil, "1"])

    // Edit 1 & Edit 2 & Edit 3 on non-tail `older` while `tail` stays at rev 1: each reloads from cursor `nil`.
    for nextRev in [2, 3, 4] {
      serverRev = nextRev
      observerCallback?(1, try makeEnvelopeJSON(revision: nextRev, parentRev: nextRev, olderRev: nextRev, tailRev: 1))
      try await waitUntil {
        store.items[olderID]?.loading == false && store.items[olderID]?.detail?.rev == nextRev
      }
      XCTAssertEqual(store.items[olderID]?.detail?.blocks, [.string("v\(nextRev)-full")])
    }
    XCTAssertEqual(requestedCursors, [nil, "1", nil, nil, nil])

    // Unrelated update where only `tail` advances (`tailRev: 2`, `olderRev: 4`) triggers zero extra loads.
    let loadCountBeforeUnrelated = requestedCursors.count
    observerCallback?(1, try makeEnvelopeJSON(revision: 5, parentRev: 5, olderRev: 4, tailRev: 2))
    try await Task.sleep(nanoseconds: 40_000_000)
    XCTAssertEqual(requestedCursors.count, loadCountBeforeUnrelated)

    // 3. S04: Independent expand state per `created` segment in mixed operation batch.
    let seg1Cards = (1...6).map { idx in
      ChatOperationCard(
        id: "seg1-card-\(idx)",
        kind: "created",
        sessionId: "seg1-\(idx)",
        label: "Seg1 \(idx)",
        status: "running",
        detail: nil,
        reply: nil
      )
    }
    let midReply = ChatOperationCard(
      id: "mid-reply-card",
      kind: "reply",
      sessionId: "mid-reply",
      label: "Mid",
      status: "succeeded",
      detail: nil,
      reply: "Done"
    )
    let seg2Cards = (1...6).map { idx in
      ChatOperationCard(
        id: "seg2-card-\(idx)",
        kind: "created",
        sessionId: "seg2-\(idx)",
        label: "Seg2 \(idx)",
        status: "running",
        detail: nil,
        reply: nil
      )
    }
    let multiSegBatch = ChatOperationPresentation(cards: seg1Cards + [midReply] + seg2Cards, notices: [])
    let rawMultiSeg = multiSegBatch.rows(entryID: "op-seg", itemID: "b-seg")
    let collapsedMultiSeg = ChatOperationPresentation.visible(rawMultiSeg, expanded: [], titles: [:])
    let headers = collapsedMultiSeg.filter { $0.kind == "operationHeader" }
    XCTAssertEqual(headers.count, 2)
    XCTAssertNotEqual(headers[0].id, headers[1].id)

    let firstOnlyExpanded = ChatOperationPresentation.visible(rawMultiSeg, expanded: [headers[0].id], titles: [:])
    let expandedHeaders = firstOnlyExpanded.filter { $0.kind == "operationHeader" }
    XCTAssertEqual(expandedHeaders[0].disclosed, true)
    XCTAssertEqual(expandedHeaders[1].disclosed, false)
    XCTAssertEqual(firstOnlyExpanded.filter { $0.operation?.sessionId.hasPrefix("seg1-") == true }.count, 6)
    XCTAssertEqual(firstOnlyExpanded.filter { $0.operation?.sessionId.hasPrefix("seg2-") == true }.count, 5)
  }
}
