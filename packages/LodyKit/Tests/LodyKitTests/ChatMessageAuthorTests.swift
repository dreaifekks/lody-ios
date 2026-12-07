import XCTest
@testable import LodyKit

@MainActor
final class ChatMessageAuthorTests: XCTestCase {
  private func settle(_ chat: LodyChatView) async {
    while chat.applying || chat.needsApply {
      await withCheckedContinuation { continuation in
        DispatchQueue.main.async { continuation.resume() }
      }
    }
  }

  func testDelegatedTurnRetainsAgentIdentityOverHumanMemberProjection() async throws {
    let chat = LodyChatView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
    chat.operationCurrentID = "target-session"
    chat.operationTitles = ["source-session": "Coordinate PR #789 fix"]

    let entries: [[String: Any]] = [
      [
        "id": "delegated-1",
        "role": "user",
        "status": "seen",
        "finished": true,
        "timestamp": "2026-10-05T00:55:00Z",
        "userId": "user-tomahawkd",
        "author": [
          "kind": "agent",
          "sessionId": "source-session",
          "turnId": "source-turn-1",
          "cliType": "builtin",
          "agentType": "codex",
          "name": "Codex",
          "role": [
            "id": "planner",
            "revision": 1,
            "name": "G3 Planner",
            "emoji": "🧭",
          ],
          "model": [
            "id": "gpt-5.4",
            "displayName": "GPT-5.4",
            "source": "runtime",
          ],
          "reasoningEffort": "high",
        ],
        "items": [
          ["itemId": "t1", "type": "text", "text": "Stage 2 planner report."],
        ],
      ],
      [
        "id": "human-1",
        "role": "user",
        "status": "seen",
        "finished": true,
        "timestamp": "2026-10-05T00:56:00Z",
        "userId": "user-tomahawkd",
        "items": [
          ["itemId": "t2", "type": "text", "text": "Confirmed, proceed."],
        ],
      ],
    ]
    let json = String(decoding: try JSONSerialization.data(withJSONObject: entries), as: UTF8.self)
    let decoded = try JSONDecoder().decode([ChatEntry].self, from: Data(json.utf8))
    chat.transcript = ChatTranscript(entries: decoded)
    chat.members = [
      "user-tomahawkd": WorkspaceMember(id: "user-tomahawkd", name: "Tomahawkd", image: "https://example.com/avatar.png"),
    ]
    await settle(chat)

    let delegatedRow = try XCTUnwrap(chat.rows["delegated-1:user"])
    XCTAssertEqual(delegatedRow.authorName, "G3 Planner")
    XCTAssertEqual(delegatedRow.authorImage, "")
    XCTAssertEqual(delegatedRow.agentAuthor?.name, "Codex")
    XCTAssertEqual(delegatedRow.agentAuthor?.resolvedEmoji, "🧭")
    XCTAssertTrue(delegatedRow.authorSourceNavigable)
    XCTAssertEqual(delegatedRow.authorSourceTitle, "Coordinate PR #789 fix")

    let humanRow = try XCTUnwrap(chat.rows["human-1:user"])
    XCTAssertNil(humanRow.agentAuthor)
    XCTAssertEqual(humanRow.authorName, "Tomahawkd")
    XCTAssertEqual(humanRow.authorImage, "https://example.com/avatar.png")
    XCTAssertFalse(humanRow.authorSourceNavigable)

    // Same-session or unindexed source conversation hides the inline return link.
    chat.operationTitles = [:]
    chat.applyRows()
    await settle(chat)
    let unindexedRow = try XCTUnwrap(chat.rows["delegated-1:user"])
    XCTAssertFalse(unindexedRow.authorSourceNavigable)
    XCTAssertEqual(unindexedRow.authorName, "G3 Planner")
  }
}
