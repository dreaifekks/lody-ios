import LodyCore
import UIKit

/// Credential-free offline preview for the native Telegram-style Hebi8 PA conversation,
/// exercising chronological `lody_pa_say` interleaving, mid-round user interjection,
/// Option A wakeup capsule, fold rollover divider, reply quotes, quick Emoji reactions,
/// Context Node Tree sheet, and PA Settings sheet (with Hub-only `--no-agent` machine disabled).
@MainActor
final class Hebi8PaPreviewController: SessionController {
  private static let previewSessionId = "pa-preview-session"
  private static let previewWorkspaceId = "lw_hebi8_preview"
  private static let changeNotification = Notification.Name("LodyHebi8PaPreviewChanged")

  @MainActor
  private final class FixtureState {
    private var receive: (@MainActor (SessionRuntimeEvent) -> Void)?
    let envelope: String = Hebi8PaPreviewController.sampleEnvelope()
    var setting = WorkspaceHebi8PaSetting(
      v: 3,
      paSessionId: Hebi8PaPreviewController.previewSessionId,
      hostMachineId: "mac-mini",
      legacyBoardsMode: .readonly,
      holdMs: 1800,
      messageStyle: .telegram,
      messageStyleExplicit: false,
      displayName: "Hebi8",
      avatar: "",
      quickReactions: ChatPaConfig.defaultQuickReactions,
      reactionWakeMode: .confirmOnly,
      attentionPromptScope: "low_stimulus"
    )
    var pins: [String] = ["seg-2"]
    var headTurns = 3
    var nodes: [RuntimeContract.PaLineTreeNode] = [
      .init(
        id: "fold-1",
        kind: .fold,
        seq: 3,
        level: 1,
        coversFrom: "2026-12-10T08:00:00Z",
        coversTo: "2026-12-10T18:30:00Z",
        title: "LAN hub migration & sync checks",
        tags: ["lan", "hub"],
        summary: "Migrated hub to hetz hub-only node and verified stream cursor recovery.",
        summaryQuality: .written,
        pinned: false,
        parentFoldId: nil,
        turnCount: nil,
        covers: ["seg-1", "seg-2"],
        coveredTurns: 14,
        coveredSegments: 2
      ),
      .init(
        id: "seg-2",
        kind: .segment,
        seq: 2,
        level: 0,
        coversFrom: "2026-12-10T13:00:00Z",
        coversTo: "2026-12-10T18:30:00Z",
        title: "Stream cursor & watchdog validation",
        tags: ["sync"],
        summary: "Confirmed 410 gone bootstrap recovery and foreground reconnect handling.",
        summaryQuality: .written,
        pinned: true,
        parentFoldId: "fold-1",
        turnCount: 8,
        covers: nil,
        coveredTurns: nil,
        coveredSegments: nil
      ),
      .init(
        id: "seg-1",
        kind: .segment,
        seq: 1,
        level: 0,
        coversFrom: "2026-12-10T08:00:00Z",
        coversTo: "2026-12-10T12:45:00Z",
        title: "Hub-only deployment checklist",
        tags: ["infra"],
        summary: "Verified --no-agent flag on hetz and preserved LAN credentials.",
        summaryQuality: .written,
        pinned: false,
        parentFoldId: "fold-1",
        turnCount: 6,
        covers: nil,
        coveredTurns: nil,
        coveredSegments: nil
      ),
    ]

    func listState() -> SessionListState {
      let now = Date().timeIntervalSince1970 * 1000
      let session = SessionItem(
        id: Hebi8PaPreviewController.previewSessionId,
        title: setting.displayName,
        status: "idle",
        userId: "local:preview",
        projectId: "mac-mini:unassigned",
        lastMessageAt: now - 5_000,
        machineId: setting.hostMachineId
      )
      var catalog = SessionCatalog(
        sessions: [session],
        machineIds: ["mac-mini", "dev-nuc", "hetz-hub"],
        machineNames: [
          "mac-mini": "Mac mini",
          "dev-nuc": "devNuc",
          "hetz-hub": "hetz (Hub only)",
        ],
        machinePaHostEligible: [
          "mac-mini": true,
          "dev-nuc": true,
          "hetz-hub": false,
        ],
        machineLanHubHosting: [
          "mac-mini": "none",
          "dev-nuc": "none",
          "hetz-hub": "hub_only",
        ],
        hebi8Pa: setting
      )
      catalog.machineCapabilities = [:]
      return SessionListState(
        userId: "local:preview",
        workspaceId: Hebi8PaPreviewController.previewWorkspaceId,
        presence: SettingsMachinePresence(state: "live", onlineMachineIds: ["mac-mini", "dev-nuc", "hetz-hub"]),
        workspaces: [AuthWorkspace(id: Hebi8PaPreviewController.previewWorkspaceId, name: "LAN Preview", slug: "lan", image: nil)],
        catalog: catalog
      )
    }

    func wireSetting() -> RuntimeContract.PaSetting {
      RuntimeContract.PaSetting(
        v: setting.v,
        paSessionId: setting.paSessionId,
        hostMachineId: setting.hostMachineId,
        legacyBoardsMode: RuntimeContract.PaLegacyBoardsMode(rawValue: setting.legacyBoardsMode.rawValue) ?? .readonly,
        holdMs: setting.holdMs,
        messageStyle: RuntimeContract.PaMessageStyle(rawValue: setting.messageStyle.rawValue) ?? .telegram,
        messageStyleExplicit: setting.messageStyleExplicit,
        displayName: setting.displayName,
        avatar: setting.avatar,
        quickReactions: setting.quickReactions,
        reactionWakeMode: RuntimeContract.PaReactionWakeMode(rawValue: setting.reactionWakeMode.rawValue) ?? .confirmOnly,
        attentionPromptScope: RuntimeContract.PaAttentionPromptScope(rawValue: setting.attentionPromptScope) ?? .lowStimulus
      )
    }

    func watch(_ receive: @escaping @MainActor (SessionRuntimeEvent) -> Void) -> @MainActor () -> Void {
      self.receive = receive
      receive(SessionRuntimeEvent(
        generation: 1,
        state: "live",
        sessionId: Hebi8PaPreviewController.previewSessionId,
        session: envelope
      ))
      return { [weak self] in self?.receive = nil }
    }
  }

  private let fixture: FixtureState

  init() {
    let fixture = FixtureState()
    self.fixture = fixture
    PaLocalStylePreference.clear(for: Self.previewWorkspaceId)
    _ = try? WorkspaceModePins.shared.observe(Self.previewWorkspaceId, mode: .plaintext)
    var env = SessionSendEnvironment.live
    env.store = { _, _ in nil }
    env.control = { _ in #"{"state":"applied"}"# }
    let envelope = fixture.envelope
    super.init(
      sessionId: Self.previewSessionId,
      source: SessionSource(
        changes: [Self.changeNotification],
        read: { fixture.listState() },
        write: { _, _, _ in }
      ),
      feed: SessionFeedService(
        watch: { _, receive in fixture.watch(receive) },
        reconnect: { _ in },
        cached: { _, _, _ in envelope }
      ),
      environment: env,
      previewCache: SessionPreviewCache(observeMemoryWarning: false)
    )
    chat.usesLAN = { true }
    paService = Self.makePreviewService(fixture: fixture)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var persistsDraft: Bool { false }

  private static func makePreviewService(fixture: FixtureState) -> PaService {
    PaService(
      ensure: { _ in
        .init(
          paSessionId: fixture.setting.paSessionId,
          hostMachineId: fixture.setting.hostMachineId,
          created: false,
          setting: fixture.wireSetting()
        )
      },
      lineTree: {
        .init(
          hostMachineId: fixture.setting.hostMachineId,
          paSessionId: fixture.setting.paSessionId,
          headTurns: fixture.headTurns,
          maxPins: 8,
          pins: fixture.pins,
          nodes: fixture.nodes,
          inRound: false
        )
      },
      lineExpand: { params in
        .init(
          paSessionId: fixture.setting.paSessionId,
          summary: fixture.nodes.first(where: { $0.id == params.nodeId })?.summary,
          pinned: fixture.pins.contains(params.nodeId),
          offset: params.offset ?? 0,
          limit: params.limit ?? 20,
          totalTurns: 2,
          turns: [
            .init(
              id: "hist-u1",
              role: .user,
              timestamp: "2026-12-10T13:10:00Z",
              text: "Check the hub-only machine eligibility after migration."
            ),
            .init(
              id: "hist-a1",
              role: .assistant,
              timestamp: "2026-12-10T13:10:18Z",
              userTurnId: "hist-u1",
              text: "Verified hetz reports hub_only with zero local agents and is excluded from PA host selection."
            ),
          ],
          hasMore: false
        )
      },
      linePin: { params in
        if params.pinned {
          if !fixture.pins.contains(params.nodeId) { fixture.pins.append(params.nodeId) }
        } else {
          fixture.pins.removeAll { $0 == params.nodeId }
        }
        fixture.nodes = fixture.nodes.map { node in
          var next = node
          next.pinned = fixture.pins.contains(node.id)
          return next
        }
        return .init(
          ok: true,
          nodeId: params.nodeId,
          pinned: params.pinned,
          pins: fixture.pins,
          maxPins: 8,
          pinnedCount: fixture.pins.count
        )
      },
      lineFold: { _ in
        fixture.headTurns = 0
        return .init(ok: true, nodeId: "seg-3", foldId: "fold-1", foldedCount: 3, usedBefore: 86_000, usedAfter: 14_200)
      },
      switchHost: { params in
        fixture.setting.hostMachineId = params.targetMachineId
        NotificationCenter.default.post(name: Self.changeNotification, object: nil)
        return .init(ok: true, hostMachineId: params.targetMachineId, syncedFiles: 4, setting: fixture.wireSetting())
      },
      flushHold: {
        .init(ok: true, flushedCount: 1)
      },
      updateSettings: { patch in
        if let style = patch.messageStyle {
          fixture.setting.messageStyle = PaMessageStyleOption(rawValue: style.rawValue) ?? .telegram
          fixture.setting.messageStyleExplicit = true
        }
        if let holdMs = patch.holdMs { fixture.setting.holdMs = holdMs }
        if let wake = patch.reactionWakeMode {
          fixture.setting.reactionWakeMode = PaReactionWakeModeOption(rawValue: wake.rawValue) ?? .confirmOnly
        }
        if let boards = patch.legacyBoardsMode {
          fixture.setting.legacyBoardsMode = PaLegacyBoardsModeOption(rawValue: boards.rawValue) ?? .readonly
        }
        NotificationCenter.default.post(name: Self.changeNotification, object: nil)
        return .init(ok: true, setting: fixture.wireSetting())
      },
      react: { _ in
        .init(ok: true, queued: false, woke: false)
      }
    )
  }

  private static func sampleEnvelope() -> String {
    let baseMs: Double = 1_765_400_000_000
    func iso(_ offsetSec: Double) -> String {
      ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: (baseMs + offsetSec * 1000) / 1000))
    }
    let entries: [[String: Any]] = [
      [
        "id": "pa-fold:run-1",
        "role": "system",
        "status": "completed",
        "finished": true,
        "timestamp": iso(0),
        "items": [[
          "itemId": "fold-notice-1",
          "type": "system_notice",
          "name": "pa_fold_rollover",
          "meta": [
            "kind": "fold_rollover",
            "trigger": "auto",
            "status": "done",
            "nodeId": "seg-2",
            "foldId": "fold-1",
            "foldedCount": 3,
            "usedBefore": 124_000,
            "usedAfter": 18_500,
          ],
        ]],
      ],
      [
        "id": "u-wake-1",
        "role": "user",
        "status": "completed",
        "finished": true,
        "timestamp": iso(30),
        "paWakeup": [
          "kind": "wakeup",
          "source": "schedule",
          "summary": "Scheduled morning digest check",
          "detail": "Triggered by daily schedule 09:00 UTC to verify overnight CI runs across Mac mini and devNuc.",
        ],
        "items": [["itemId": "t-w1", "type": "text", "text": "Run morning digest check"]],
      ],
      [
        "id": "u-human-1",
        "role": "user",
        "status": "completed",
        "finished": true,
        "timestamp": iso(60),
        "paDelivery": "delivered",
        "paReactions": ["u-human-1": ["\u{1F44D}"]],
        "items": [["itemId": "t-u1", "type": "text", "text": "Can you check the iOS build and summarize any blockers?"]],
      ],
      [
        "id": "a-round-1",
        "role": "assistant",
        "status": "completed",
        "finished": true,
        "userTurnId": "u-human-1",
        "timestamp": iso(62),
        "startedAt": baseMs + 62_000,
        "endedAt": baseMs + 95_000,
        "paReactions": ["say_001": ["\u{1F44D}", "\u{1F389}"]],
        "items": [
          [
            "itemId": "tool-check",
            "type": "tool_call",
            "toolName": "Bash",
            "title": "pnpm check",
            "status": "completed",
          ],
          [
            "itemId": "say-call-1",
            "type": "tool_call",
            "toolName": "lody_pa_say",
            "isPaSay": true,
            "status": "completed",
            "paSay": [
              "spokeId": "say_001",
              "parts": [
                "On it — checking `cloud-runtime` and the native iOS build now.",
                "First pass looks clean, running the localization gate next.",
              ],
              "react": "\u{1F440}",
              "streaming": false,
              "authoritative": true,
              "timestampMs": baseMs + 66_000,
            ],
          ],
          [
            "itemId": "say-call-2",
            "type": "tool_call",
            "toolName": "lody_pa_say",
            "isPaSay": true,
            "status": "completed",
            "paSay": [
              "spokeId": "say_002",
              "parts": [
                "Got your note! Verified `hetz` is filtered out as Hub-only, and all checks are green.",
              ],
              "replyTo": "u-human-2",
              "streaming": false,
              "authoritative": true,
              "timestampMs": baseMs + 88_000,
            ],
          ],
        ],
      ],
      [
        "id": "u-human-2",
        "role": "user",
        "status": "completed",
        "finished": true,
        "timestamp": iso(75),
        "paDelivery": "delivered",
        "paReplyTo": [
          "targetId": "say_001",
          "from": "pa",
          "quote": "On it — checking cloud-runtime and the native iOS build now.",
        ],
        "items": [["itemId": "t-u2", "type": "text", "text": "Also double-check that hetz hub-only is excluded from host picker."]],
      ],
      [
        "id": "u-holding-3",
        "role": "user",
        "status": "pending",
        "finished": false,
        "timestamp": iso(120),
        "paDelivery": "holding",
        "items": [["itemId": "t-u3", "type": "text", "text": "Great, one more thing before we wrap up..."]],
      ],
    ]
    let envelope: [String: Any] = [
      "status": "live",
      "revision": 1,
      "entries": entries,
    ]
    let data = try! JSONSerialization.data(withJSONObject: envelope)
    return String(decoding: data, as: UTF8.self)
  }
}
