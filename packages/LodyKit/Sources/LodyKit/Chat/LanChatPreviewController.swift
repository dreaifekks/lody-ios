import UIKit

/// Credential-free chat projections rendered by the production transcript.
@MainActor
final class LanChatPreviewController: UIViewController {
  private let chat = LodyChatView(frame: .zero)
  private let board: Bool

  init(board: Bool = false) {
    self.board = board
    super.init(nibName: nil, bundle: nil)
  }
  required init?(coder: NSCoder) { fatalError() }

  override func viewDidLoad() {
    super.viewDidLoad()
    chat.usesLAN = { true }
    chat.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(chat)
    NSLayoutConstraint.activate([
      chat.topAnchor.constraint(equalTo: view.topAnchor),
      chat.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      chat.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      chat.bottomAnchor.constraint(equalTo: view.bottomAnchor),
    ])
    let entries: [[String: Any]] = [
      ["id": "delegated", "role": "user", "status": "completed", "finished": true,
       "author": [
         "kind": "agent",
         "sessionId": "origin-session",
         "turnId": "origin-turn",
         "name": "Planner",
         "role": ["id": "role-ios", "revision": 1, "name": "iosDev", "emoji": "📱", "instanceLabel": "Mini"],
         "model": ["id": "gpt-5.4", "name": "GPT", "source": "runtime"],
       ],
       "items": [["itemId": "text", "type": "text", "text": "Check the native chat layout."]]],
      ["id": "human", "role": "user", "status": "completed", "finished": true,
       "items": [["itemId": "text", "type": "text", "text": "A message without an author stays unchanged."]]],
    ]
    let json = String(decoding: try! JSONSerialization.data(withJSONObject: board ? Self.boardEntries : entries), as: UTF8.self)
    chat.setEntries(json, animate: false)
    chat.scheduleUpdate()
  }
  private static let boardEntries: [[String: Any]] = [
    ["id": "results", "role": "system", "status": "completed", "finished": true, "items": [
      ["itemId": "batch", "type": "operation_completion_batch", "memberCount": 2, "members": [
        ["title": "Layout check", "status": "succeeded"], ["title": "Wire check", "status": "failed"]]],
      ["itemId": "single", "type": "operation_completion", "memberCount": 1, "deliveryStatus": "unknown", "members": [
        ["title": "Agent reply", "status": "waiting_user"]]]]],
    ["id": "maintenance", "role": "system", "status": "completed", "finished": true, "items": [
      ["itemId": "compact", "type": "system_notice", "name": "board_context_maintenance", "meta": ["kind": "compact", "status": "done", "trigger": "manual"]],
      ["itemId": "fold", "type": "system_notice", "name": "board_context_maintenance", "meta": [
        "kind": "fold_rollover", "status": "done", "trigger": "manual",
        "usedBefore": 150000, "usedAfter": 18000, "nodeId": "seg-3", "foldedCount": 3, "foldId": "fold-1"]],
      ["itemId": "limit", "type": "system_notice", "name": "board_chain_limit"]]],
    ["id": "rollover", "role": "system", "status": "completed", "finished": true, "items": [
      ["itemId": "done", "type": "system_notice", "name": "session_context_rollover", "meta": [
        "kind": "linear_rollover", "trigger": "manual", "status": "done", "generation": 2, "usedBefore": 180000, "usedAfter": 12500]]]],
    ["id": "rolloverSilent", "role": "system", "status": "completed", "finished": true, "items": [
      ["itemId": "hidden", "type": "system_notice", "name": "session_context_rollover", "meta": [
        "kind": "linear_rollover", "trigger": "auto", "status": "interrupted", "generation": 3]]]],
    ["id": "proposal", "role": "system", "status": "completed", "finished": true, "items": [
      ["itemId": "role", "type": "system_notice", "name": "agent_role_proposal", "meta": [
        "command": ["action": "update", "patch": ["description": "Review native chat", "promptPrefix": "Use UIKit."]],
        "before": ["name": "iosDev"], "outcome": "saved"]]]],
    ["id": "idle", "role": "system", "status": "completed", "finished": true, "items": [
      ["itemId": "hidden", "type": "system_notice", "name": "board_context_maintenance", "meta": ["kind": "compact", "status": "interrupted", "trigger": "idle"]]]],
  ]
}
