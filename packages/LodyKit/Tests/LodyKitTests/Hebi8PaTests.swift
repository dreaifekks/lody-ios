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
}
