import Foundation

enum PaMessageStyleOption: String, Codable, Equatable, Sendable {
  case lody
  case telegram
}

enum PaLegacyBoardsModeOption: String, Codable, Equatable, Sendable {
  case readonly
  case hidden
  case active
}

enum PaReactionWakeModeOption: String, Codable, Equatable, Sendable {
  case silent
  case confirmOnly = "confirm_only"
  case always
}

/// Device-local PA message style override per workspace (`lody.pa.messageStyle.<workspaceId>`).
/// Because desktop CLI persists `'lody'` on `pa/ensure` and `pa/update-settings`, mobile defaults
/// to Telegram bubbles until the user explicitly picks a style in iOS PA Settings.
enum PaLocalStylePreference {
  private static func key(workspaceId: String) -> String {
    let trimmed = workspaceId.trimmingCharacters(in: .whitespacesAndNewlines)
    let scope = trimmed.isEmpty ? "default" : trimmed
    return "lody.pa.messageStyle." + scope
  }

  static func stored(
    for workspaceId: String,
    defaults: UserDefaults = .standard
  ) -> PaMessageStyleOption? {
    guard let raw = defaults.string(forKey: key(workspaceId: workspaceId)) else { return nil }
    return PaMessageStyleOption(rawValue: raw)
  }

  static func save(
    _ style: PaMessageStyleOption,
    for workspaceId: String,
    defaults: UserDefaults = .standard
  ) {
    defaults.set(style.rawValue, forKey: key(workspaceId: workspaceId))
  }

  static func clear(
    for workspaceId: String,
    defaults: UserDefaults = .standard
  ) {
    defaults.removeObject(forKey: key(workspaceId: workspaceId))
  }

  static func resolve(
    workspaceId: String,
    setting: WorkspaceHebi8PaSetting?,
    defaults: UserDefaults = .standard
  ) -> PaMessageStyleOption {
    if let local = stored(for: workspaceId, defaults: defaults) {
      return local
    }
    if setting?.messageStyle == .telegram {
      return .telegram
    }
    return .telegram
  }
}

struct WorkspaceHebi8PaSetting: Decodable, Equatable, Sendable {
  static let defaultDisplayName = "Hebi8"
  static let defaultHoldMs = 1800
  static let defaultQuickReactions = [
    "\u{1F44D}", "\u{1F44C}", "\u{2764}\u{FE0F}", "\u{1F914}", "\u{1F440}", "\u{1F389}",
  ]

  var v: Int = 1
  var paSessionId: String
  var hostMachineId: String
  var legacyBoardsMode: PaLegacyBoardsModeOption = .readonly
  var holdMs: Int = defaultHoldMs
  var messageStyle: PaMessageStyleOption = .telegram
  var messageStyleExplicit = false
  var displayName: String = defaultDisplayName
  var avatar = ""
  var quickReactions: [String] = defaultQuickReactions
  var reactionWakeMode: PaReactionWakeModeOption = .silent
  var attentionPromptScope = "low_stimulus"

  /// Mobile defaults to Telegram bubble layout unless the workspace explicitly set a style.
  var effectiveMessageStyle: PaMessageStyleOption {
    messageStyleExplicit ? messageStyle : .telegram
  }

  private enum CodingKeys: String, CodingKey {
    case v, paSessionId, hostMachineId, legacyBoardsMode, holdMs
    case messageStyle, messageStyleExplicit, displayName, avatar
    case quickReactions, reactionWakeMode, attentionPromptScope
  }

  init(
    v: Int = 1,
    paSessionId: String,
    hostMachineId: String,
    legacyBoardsMode: PaLegacyBoardsModeOption = .readonly,
    holdMs: Int = WorkspaceHebi8PaSetting.defaultHoldMs,
    messageStyle: PaMessageStyleOption = .telegram,
    messageStyleExplicit: Bool = false,
    displayName: String = WorkspaceHebi8PaSetting.defaultDisplayName,
    avatar: String = "",
    quickReactions: [String] = WorkspaceHebi8PaSetting.defaultQuickReactions,
    reactionWakeMode: PaReactionWakeModeOption = .silent,
    attentionPromptScope: String = "low_stimulus"
  ) {
    self.v = v
    self.paSessionId = paSessionId
    self.hostMachineId = hostMachineId
    self.legacyBoardsMode = legacyBoardsMode
    self.holdMs = holdMs
    self.messageStyle = messageStyle
    self.messageStyleExplicit = messageStyleExplicit
    self.displayName = displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      ? Self.defaultDisplayName
      : displayName.trimmingCharacters(in: .whitespacesAndNewlines)
    self.avatar = avatar.trimmingCharacters(in: .whitespacesAndNewlines)
    self.quickReactions = quickReactions.isEmpty ? Self.defaultQuickReactions : quickReactions
    self.reactionWakeMode = reactionWakeMode
    self.attentionPromptScope = attentionPromptScope
  }

  init(from decoder: any Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    v = (try? values.decodeIfPresent(Int.self, forKey: .v)) ?? 1
    paSessionId = try values.decode(String.self, forKey: .paSessionId)
    hostMachineId = try values.decode(String.self, forKey: .hostMachineId)
    legacyBoardsMode = (try? values.decodeIfPresent(PaLegacyBoardsModeOption.self, forKey: .legacyBoardsMode)) ?? .readonly
    holdMs = (try? values.decodeIfPresent(Int.self, forKey: .holdMs)) ?? Self.defaultHoldMs
    let decodedStyle = try? values.decodeIfPresent(PaMessageStyleOption.self, forKey: .messageStyle)
    let explicitFlag = try? values.decodeIfPresent(Bool.self, forKey: .messageStyleExplicit)
    if let explicitFlag {
      messageStyleExplicit = explicitFlag
      messageStyle = decodedStyle ?? .telegram
    } else if let decodedStyle {
      messageStyleExplicit = true
      messageStyle = decodedStyle
    } else {
      messageStyleExplicit = false
      messageStyle = .telegram
    }
    let rawName = ((try? values.decodeIfPresent(String.self, forKey: .displayName)) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    displayName = rawName.isEmpty ? Self.defaultDisplayName : rawName
    avatar = ((try? values.decodeIfPresent(String.self, forKey: .avatar)) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    let decodedReactions = (try? values.decodeIfPresent([String].self, forKey: .quickReactions)) ?? []
    quickReactions = decodedReactions.isEmpty ? Self.defaultQuickReactions : decodedReactions
    reactionWakeMode = (try? values.decodeIfPresent(PaReactionWakeModeOption.self, forKey: .reactionWakeMode)) ?? .silent
    attentionPromptScope = (try? values.decodeIfPresent(String.self, forKey: .attentionPromptScope)) ?? "low_stimulus"
  }
}

struct SessionPullRequest: Decodable, Equatable, Sendable {
  var repository: String
  var number: Int
  var status: String
  var ci: String?
  var url: String? = nil
  /// GitHub merge state: `c` clean, `b` blocked, `d` conflicts, `h` behind, `u` unstable.
  var merge: String? = nil
}

/// A PR link the computer has not associated yet (web `SessionPullRequestLinkListItem` pending):
/// `checking` until GitHub confirms it, `unreadable` when the computer's GitHub account could not
/// read it, `unsupported` for a provider Lody does not read.
struct SessionPullRequestLink: Decodable, Equatable, Sendable {
  var url: String
  var repository: String?
  var number: Int?
  var reason: String
}

/// One repository or folder of a Project group conversation, in placement order.
struct SessionProjectMember: Decodable, Equatable, Sendable {
  var id: String
  /// Path under the conversation's directory, e.g. `api/proto`.
  var path: String
  /// `github` or `local`.
  var kind: String
  var depth = 0
  var submodule = false
  /// `additional` / `link`: a local folder used in place, with no branch or PR.
  var access: String?
  var repoFullName: String?
  var branch: String?
  var diff: SessionDiff?
  var dirty: Bool?
  var unpushed: Bool?
  /// The member repository's current PR (the last one recorded for it).
  var pullRequest: SessionPullRequest?

  /// Web `repoFullName ?? path`.
  var identity: String { repoFullName ?? path }
  var inPlace: Bool { access == "additional" || access == "link" }
}

struct SessionDiff: Decodable, Equatable, Sendable {
  var add: Int
  var del: Int
  var files: Int?
}

/// The frozen Project group snapshot of a conversation (session meta `projectRun`).
struct SessionProjectRun: Decodable, Equatable, Sendable {
  var id: String
  var name: String
  var members: [SessionProjectMember]

  /// Current PRs across members, one per repository.
  var pullRequests: [SessionPullRequest] { members.compactMap(\.pullRequest) }
}

struct SessionItem: Equatable, Sendable {
  var id: String
  var title = ""
  var status = "idle"
  var archived = false
  var isTabClosed = false
  var pinned = false
  /// The owning Lody user; nil from runtimes older than the field.
  var userId: String?
  /// The agent config (ACP provider) the session runs; picks its model capability.
  var agentConfigId: String?
  var projectId = ""
  var createdAt = ""
  var openedBySessionId: String?
  var openedByRootSessionId: String?
  var childSessionPlacement: String?
  var parentSessionId: String?
  var lastMessageAt: Double?
  var lastReadAt: Double?
  var awaitingUserSince: Double?
  /// Latest user turn the machine finished (session meta `lastHandledUserMsgId`).
  var lastHandledUserMsgId: String?
  /// Latest user turn that ended in failure (session meta `lastFailedUserMsgId`).
  var lastFailedUserMsgId: String?
  /// Latest failed user turn acknowledged in the foreground (session meta `lastSeenFailedUserMsgId`).
  var lastSeenFailedUserMsgId: String?
  /// Device-local seen failed turn watermark overlaid from `LocalStore`.
  var localSeenFailedUserMsgId: String?
  var branchName: String?
  /// Web `session.baseBranch || project.branch`; the Copy menu offers it beside a different current branch.
  var baseBranch: String?
  var modelName: String?
  var modelNeverRan = false
  var diff: [String: Int] = [:]
  var lastViewedMessageAt: Double?
  var machineId = ""
  var cliType = ""
  var agentType = ""
  var resume: String?
  var pullRequests: [SessionPullRequest] = []
  /// Linked PRs not yet associated, in link order (runtime `pullRequestLinks`).
  var pullRequestLinks: [SessionPullRequestLink] = []
  var iosSimulatorPreviewRequestId: String?
  var androidEmulatorPreviewRequestId: String?
  /// Uncommitted changes / local commits the remote lacks (the action bar's Commit & Push).
  var workspaceDirty = false
  var workspaceUnpushed = false
  /// Present for Project group conversations.
  var projectRun: SessionProjectRun?
  /// A local creation the catalog has not read back yet (Outbox); the runtime layout cannot list it.
  var pending = false
  /// Last heartbeat timestamp (epoch ms) recorded while the session was actively running.
  var lastRunningSeen: Double? = nil

  var activityAt: Double { lastMessageAt ?? SessionItem.parse(createdAt) }

  private static func parse(_ value: String) -> Double {
    let precise = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    guard let date = (try? precise.parse(value)) ?? (try? Date.ISO8601FormatStyle().parse(value)) else { return .nan }
    return date.timeIntervalSince1970 * 1000
  }
}

extension SessionItem {
  /// The latest finished turn failed and has not been closed, archived, or viewed yet
  /// (web `hasUnseenFailedLatestTurn`). A later handled or canceled turn moves
  /// `lastHandledUserMsgId` on, and viewing writes `lastSeenFailedUserMsgId`.
  var latestTurnFailed: Bool {
    guard !isTabClosed, !archived, let failed = lastFailedUserMsgId else { return false }
    guard failed == lastHandledUserMsgId else { return false }
    return lastSeenFailedUserMsgId != failed && localSeenFailedUserMsgId != failed
  }
}

extension SessionItem {
  /// Offline fixtures only: what the catalog shows once the runtime has written the unlink.
  mutating func unlinkPullRequest(_ url: String) {
    let key = url.lowercased()
    pullRequests.removeAll { ($0.url ?? "").lowercased() == key }
    pullRequestLinks.removeAll { $0.url.lowercased() == key }
  }
}

extension SessionItem {
  static func markedPending(_ session: SessionItem) -> SessionItem {
    var session = session
    session.pending = true
    return session
  }
}

extension SessionItem: Decodable {
  private enum CodingKeys: String, CodingKey {
    case id, title, status, isTabClosed, archived, pinned, projectId, createdAt, openedBySessionId, openedByRootSessionId
    case childSessionPlacement, parentSessionId, lastMessageAt, lastReadAt, lastRunningSeen, awaitingUserSince, branchName, baseBranch, lastModel, diff, machineId
    case lastHandledUserMsgId, lastFailedUserMsgId, lastSeenFailedUserMsgId
    case cliType, agentType, resume, pullRequests, pullRequestLinks, iosSimulatorPreviewRequestId, androidEmulatorPreviewRequestId, userId, agentConfigId
    case workspaceDirty, workspaceUnpushed, projectRun
  }

  private struct Model: Decodable {
    var modelId: String?
    var name: String?
  }

  private struct Diff: Decodable {
    var add: Int?
    var del: Int?
    var files: Int?
  }

  init(from decoder: any Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    func present(_ text: String?) -> String? { text?.isEmpty == false ? text : nil }
    func value<T: Decodable>(_ key: CodingKeys) -> T? { (try? values.decodeIfPresent(T.self, forKey: key)) ?? nil }
    id = try values.decode(String.self, forKey: .id)
    title = value(.title) ?? ""
    status = value(.status) ?? "idle"
    archived = value(.archived) ?? false
    isTabClosed = value(.isTabClosed) ?? false
    pinned = value(.pinned) ?? false
    userId = present(value(.userId))
    agentConfigId = present(value(.agentConfigId))
    projectId = value(.projectId) ?? ""
    createdAt = value(.createdAt) ?? ""
    openedBySessionId = present(value(.openedBySessionId))
    openedByRootSessionId = present(value(.openedByRootSessionId))
    parentSessionId = present(value(.parentSessionId))
    childSessionPlacement = present(value(.childSessionPlacement))
    lastMessageAt = value(.lastMessageAt)
    lastReadAt = value(.lastReadAt)
    lastRunningSeen = value(.lastRunningSeen)
    awaitingUserSince = value(.awaitingUserSince)
    lastHandledUserMsgId = present(value(.lastHandledUserMsgId))
    lastFailedUserMsgId = present(value(.lastFailedUserMsgId))
    lastSeenFailedUserMsgId = present(value(.lastSeenFailedUserMsgId))
    branchName = present(value(.branchName))
    baseBranch = present(value(.baseBranch))
    machineId = value(.machineId) ?? ""
    cliType = value(.cliType) ?? ""
    agentType = value(.agentType) ?? ""
    resume = present(value(.resume))
    pullRequests = value(.pullRequests) ?? []
    pullRequestLinks = value(.pullRequestLinks) ?? []
    iosSimulatorPreviewRequestId = present(value(.iosSimulatorPreviewRequestId))
    androidEmulatorPreviewRequestId = present(value(.androidEmulatorPreviewRequestId))
    workspaceDirty = value(.workspaceDirty) ?? false
    workspaceUnpushed = value(.workspaceUnpushed) ?? false
    projectRun = value(.projectRun)
    modelNeverRan = values.contains(.lastModel) && ((try? values.decodeNil(forKey: .lastModel)) ?? false)
    if let model: Model = value(.lastModel) {
      modelName = [model.name, model.modelId].compactMap { $0 }.first { !$0.isEmpty } ?? ""
    }
    if let diff: Diff = value(.diff), let add = diff.add, let del = diff.del {
      self.diff = ["add": add, "del": del]
      if let files = diff.files { self.diff["files"] = files }
    }
  }
}

struct SessionProject: Decodable, Equatable, Sendable {
  var id: String
  var name = ""
  var rootPath = ""
  var machineId = ""
  var repoFullName: String?
  /// A multi-repository project's GitHub members (`projectRun`), in member order.
  var repositories: [String] = []
  /// A Project group (`group:<id>`): its member count, from the workspace's group list.
  var memberCount: Int?

  var isGroup: Bool { id.hasPrefix("group:") }

  private enum CodingKeys: String, CodingKey { case id, name, rootPath, repoFullName, machineId, repositories }

  init(id: String, name: String = "", rootPath: String = "", repoFullName: String? = nil) {
    self.id = id
    self.name = name
    self.rootPath = rootPath
    self.repoFullName = repoFullName
  }

  init(from decoder: any Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    id = try values.decode(String.self, forKey: .id)
    name = (try? values.decodeIfPresent(String.self, forKey: .name)) ?? ""
    rootPath = (try? values.decodeIfPresent(String.self, forKey: .rootPath)) ?? ""
    machineId = (try? values.decodeIfPresent(String.self, forKey: .machineId)) ?? ""
    repoFullName = (try? values.decodeIfPresent(String.self, forKey: .repoFullName)) ?? nil
    repositories = (try? values.decodeIfPresent([String].self, forKey: .repositories)) ?? []
  }

  /// GitHub repositories whose PRs belong to this project: its repository, or a group's members.
  var githubRepositories: [String] {
    var result = repositories
    if let repoFullName, !repoFullName.isEmpty { result.insert(repoFullName, at: 0) }
    if result.isEmpty, id.hasPrefix("github:") { result.append(String(id.dropFirst(7))) }
    return result
  }
}

struct SessionCatalog: Equatable, Sendable {
  var projects: [SessionProject] = []
  var sessions: [SessionItem] = []
  var machineIds: [String] = []
  var machineNames: [String: String] = [:]
  var machineTerminals: [String: LanTerminalEndpoint] = [:]
  /// Computer id to OS (`darwin` / `win32` / `linux`), for its icon.
  var machineOs: [String: String] = [:]
  /// Computer id to `available` / `upgrade-required` for iOS Simulator preview (Macs only).
  var machineSimulators: [String: String] = [:]
  var machineLanSimulators: [String: String] = [:]
  /// Computer id to `available` when its CLI offers Android Emulator preview, on any OS.
  var machineEmulators: [String: String] = [:]
  /// Computer id to numeric protocol capability versions advertised by its CLI.
  var machineCapabilities: [String: [String: Int]] = [:]
  /// Per-machine PA host eligibility (excludes `--no-agent` hub-only machines).
  var machinePaHostEligible: [String: Bool] = [:]
  /// Per-machine LAN hub hosting mode (`hub_only` or `hub_and_agent`).
  var machineLanHubHosting: [String: String] = [:]
  /// Workspace singleton Hebi8 PA setting.
  var hebi8Pa: WorkspaceHebi8PaSetting? = nil
  /// The shared runtime's Status view and pin layout; nil from a runtime or cache older than it.
  var statusView: StatusViewLayouts?
  /// Pin section definitions in display order.
  var pinSections: [StatusViewPinSection] = []

  func isPaHostEligible(_ machineId: String) -> Bool {
    machinePaHostEligible[machineId] ?? true
  }

  func isPaSession(_ sessionId: String) -> Bool {
    guard let paId = hebi8Pa?.paSessionId, !paId.isEmpty else { return false }
    return paId == sessionId
  }

  func simulatorAvailability(for session: SessionItem, lan: Bool) -> String? {
    if !lan { return machineSimulators[session.machineId] }
    guard !session.archived, machineTerminals[session.machineId] != nil else { return nil }
    return machineLanSimulators[session.machineId]
  }

  func session(_ id: String) -> SessionItem? { sessions.first { $0.id == id } }

  func supportsPreviewStopProcess(machineId: String) -> Bool {
    (machineCapabilities[machineId]?["previewStopProcess"] ?? 0) >= 1
  }

  func viewed(_ views: [String: Double], seenFailures: [String: String] = [:]) -> SessionCatalog {
    guard !views.isEmpty || !seenFailures.isEmpty else { return self }
    var next = self
    next.sessions = sessions.map { session in
      var session = session
      if let viewedAt = views[session.id] {
        session.lastViewedMessageAt = viewedAt
      }
      if let seenFailed = seenFailures[session.id] {
        session.localSeenFailedUserMsgId = seenFailed
      }
      return session
    }
    return next
  }

  static func decode(saved: Data, pending: [SessionItem] = []) -> SessionCatalog? {
    struct Shape: Decodable {
      var projects: [Lossy<SessionProject>]
      var sessions: [Lossy<SessionItem>]
      var machineIds: [Lossy<String>]
      var machineNames: Lossy<[String: String]>?
      var machineTerminals: Lossy<[String: Lossy<LanTerminalEndpoint>]>?
      var machineOs: Lossy<[String: String]>?
      var machineSimulators: Lossy<[String: String]>?
      var machineLanSimulators: Lossy<[String: String]>?
      var machineEmulators: Lossy<[String: String]>?
      var machineCapabilities: Lossy<[String: [String: Int]]>?
      var machinePaHostEligible: Lossy<[String: Bool]>?
      var machineLanHubHosting: Lossy<[String: String]>?
      var hebi8Pa: Lossy<WorkspaceHebi8PaSetting>?
      var statusView: Lossy<StatusViewLayouts>?
      var pinSections: [Lossy<StatusViewPinSection>]?
    }
    struct Saved: Decodable {
      var catalog: Shape
      /// Device time the catalog was received (`CatalogSession` wraps every saved catalog with it).
      var syncedAt: Double?
    }
    guard let wrapper = try? JSONDecoder().decode(Saved.self, from: saved) else { return nil }
    let shape = wrapper.catalog
    var statusView = shape.statusView?.value
    statusView?.receivedAt = wrapper.syncedAt
    return SessionCatalog(
      projects: shape.projects.compactMap(\.value), sessions: shape.sessions.compactMap(\.value) + pending,
      machineIds: shape.machineIds.compactMap(\.value), machineNames: shape.machineNames?.value ?? [:],
      machineTerminals: (shape.machineTerminals?.value ?? [:]).compactMapValues(\.value),
      machineOs: shape.machineOs?.value ?? [:], machineSimulators: shape.machineSimulators?.value ?? [:],
      machineLanSimulators: shape.machineLanSimulators?.value ?? [:],
      machineEmulators: shape.machineEmulators?.value ?? [:], machineCapabilities: shape.machineCapabilities?.value ?? [:],
      machinePaHostEligible: shape.machinePaHostEligible?.value ?? [:],
      machineLanHubHosting: shape.machineLanHubHosting?.value ?? [:],
      hebi8Pa: shape.hebi8Pa?.value,
      statusView: statusView, pinSections: (shape.pinSections ?? []).compactMap(\.value)
    )
  }
}

// A malformed entry is dropped rather than discarding the whole catalog.
struct Lossy<T: Decodable>: Decodable {
  var value: T?

  init(from decoder: any Decoder) throws {
    value = try? T(from: decoder)
  }
}
