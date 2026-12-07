import Foundation
import LodyCore

@MainActor
struct SessionComposerService {
  /// A nil project reads the workspace-wide options (plain chats have no catalog project).
  var options: @MainActor (_ workspaceId: String, _ projectId: String?) async throws -> CreationOptions
  var tier: @MainActor (_ workspaceId: String, _ userId: String) async -> String?
  var cachedRoles: @MainActor (_ workspaceId: String) async -> [RuntimeContract.AgentRoleItem]? = { _ in nil }
  /// Agent Roles readable by this user (runtime `agentRoles` list).
  var roles: @MainActor (_ workspaceId: String) async throws -> [RuntimeContract.AgentRoleItem] = { _ in [] }
  /// Workspace MCP server catalog and project defaults (runtime `mcpCatalog`).
  var mcpCatalog: @MainActor (_ workspaceId: String) async throws -> RuntimeContract.McpCatalogResult = { _ in
    .init(servers: [], projectDefaults: [:], synced: false)
  }
  /// Asks the computer to probe an agent config the options list without a capability (the
  /// new-chat page's `creationOptions` with `agentConfigId`); the result arrives as changed options.
  var probe: @MainActor (_ workspaceId: String, _ projectId: String?, _ agentConfigId: String) async -> Void = { _, _, _ in }
  /// The agent config's configured name from the computer's synced configs, whether or not it is
  /// online (creation options list only online agents).
  var configName: @MainActor (_ machineId: String, _ agentConfigId: String) -> String? = { _, _ in nil }

  static let live = SessionComposerService(
    options: { workspaceId, projectId in
      guard let runtime = DataRuntime.current else { throw OutboxError.scopeExpired }
      var body: [String: Any] = ["workspaceId": workspaceId]
      if let projectId { body["projectId"] = projectId }
      let payload = SessionController.json(body)
      let json: String = try await withCheckedThrowingContinuation { runtime.creationOptions(payload, sink: .continuation($0)) }
      guard let options = CreateJSON.decode(CreationOptions.self, json) else { throw OutboxError.invalidRecord }
      return options
    },
    tier: { workspaceId, userId in
      guard let runtime = DataRuntime.current, runtime.workspace == workspaceId, runtime.userId == userId else { return nil }
      return await runtime.billing.entitlement(workspace: workspaceId, user: userId)?["effectivePlanTier"] as? String
    },
    cachedRoles: { workspaceId in
      guard !LodyUIVerify.enabled, let runtime = DataRuntime.current,
            runtime.workspace == workspaceId, !runtime.userId.isEmpty else { return nil }
      return await CreateSessionService.live.cachedRoles(runtime.userId, workspaceId)
    },
    roles: { workspaceId in
      try await CreateSessionService.live.roles(workspaceId)
    },
    mcpCatalog: { workspaceId in
      try await CreateSessionService.live.mcpCatalog(workspaceId)
    },
    probe: { workspaceId, projectId, agentConfigId in
      guard let runtime = DataRuntime.current else { return }
      var body: [String: Any] = ["workspaceId": workspaceId, "agentConfigId": agentConfigId]
      if let projectId { body["projectId"] = projectId }
      let payload = SessionController.json(body)
      _ = try? await withCheckedThrowingContinuation { (done: CheckedContinuation<String, Error>) in
        runtime.creationOptions(payload, sink: .continuation(done))
      }
    },
    configName: { machineId, agentConfigId in
      RemoteSettingsContext.current().agentUsage[machineId]?.configs.first { $0.id == agentConfigId }?.name
    }
  )
}

@MainActor
final class SessionComposerModel {
  private struct OptionsRead {
    var workspaceId: String
    var projectId: String?
    var session: SessionItem
  }

  var changed: (() -> Void)?
  private(set) var capability: Capability?
  private(set) var tier: String?
  /// The session's provider mark; the composer's model chip leads with it (web's run-config chip).
  private(set) var agentAsset: String?
  private let service: SessionComposerService
  private var choice: ModelChoice
  private var hasInitialChoice: Bool
  private var userEdited = false
  private var restored = ""
  private var restoredPending: ModelChoice?
  private var snapshotChoice: ModelChoice?
  private var latestTurnKey: String?
  private var capabilityKey: String?
  private(set) var capabilityTask: Task<Void, Never>?
  /// The last options read failed, or the runtime listed this conversation's computer before
  /// its capability or agent caught up; `optionsChanged` reads it again.
  private var optionsRead: OptionsRead?
  /// The conversation's agent config was probed once for a missing capability (per load key).
  private var probed = false
  private(set) var probeTask: Task<Void, Never>?
  /// The agent config's synced name, for when the options do not list its agent.
  private var configuredName: String?
  private var tierKey = ""
  private var tierTimer: Timer?
  /// The conversation's agent: it never changes here (web locks the Agent row once a chat has history).
  private(set) var agentName: String?
  private var agentKind: (cliType: String, agentType: String) = ("", "")
  private var machineId = ""
  private var agentConfigId: String?
  /// Resolved agent config id (from session metadata, or matched from options for legacy sessions).
  private(set) var matchedAgentConfigId: String?
  /// Agent configs online on the conversation's computer, from the creation options.
  private var online: Set<String> = []
  /// Readable Roles; nil until listed, and then no Role is claimed either way.
  private var roles: [RuntimeContract.AgentRoleItem]?
  private var rolesKey = ""
  private var rolesLoaded = false
  private(set) var rolesTask: Task<Void, Never>?
  /// The Role picked in this composer; `.some(nil)` is an explicit None. Dropped once a newer
  /// turn lands (web fences its selection override by turn keys).
  private var pickedRole: String??
  /// The Role the latest turn ran as (runtime composer projection); `.some(nil)` after a None.
  private var durableRole: String??
  /// Workspace MCP server catalog and project defaults; nil until loaded.
  private(set) var mcpCatalog: RuntimeContract.McpCatalogResult?
  private var mcpKey = ""
  private var mcpLoaded = false
  private(set) var mcpTask: Task<Void, Never>?
  /// Persisted MCP server selection from the session composer projection; nil before any turn.
  private var durableMcpIds: [String]?
  /// User's explicit MCP selection edit in this composer; cleared when a newer turn lands.
  private var pickedMcpIds: [String]?
  private var isDraftTab = false
  private var sessionProjectId: String?

  private struct QueueEditRunConfigStash {
    var choice: ModelChoice
    var userEdited: Bool
    var pickedRole: String??
    var originalChoice: ModelChoice
    var originalRole: String??
  }
  private var queueEditStash: QueueEditRunConfigStash?
  var isQueueEditing: Bool { queueEditStash != nil }

  init(choice: ModelChoice?, service: SessionComposerService = .live) {
    self.choice = choice ?? ModelChoice()
    hasInitialChoice = choice != nil
    self.service = service
  }

  isolated deinit {
    capabilityTask?.cancel()
    probeTask?.cancel()
    rolesTask?.cancel()
    mcpTask?.cancel()
    tierTimer?.invalidate()
  }

  var active: ModelChoice {
    if userEdited { return choice }
    if let restoredPending { return restoredPending }
    if let snapshotChoice { return snapshotChoice }
    return choice
  }
  var steerable: Bool { capability?.steer == true }

  func hydrate(
    pending: OutboxRecord?,
    ready: Bool,
    snapshot: ModelChoice?,
    role: String??,
    mcpServerIds: [String]? = nil,
    turnKey: String? = nil
  ) {
    snapshotChoice = snapshot
    // While editing a queued row in the composer, preserve the edit's own run-config scope.
    if queueEditStash != nil {
      if turnKey != latestTurnKey { latestTurnKey = turnKey }
      if role != durableRole { durableRole = role }
      if mcpServerIds != durableMcpIds { durableMcpIds = mcpServerIds }
      return
    }
    if turnKey != latestTurnKey {
      if latestTurnKey != nil || (userEdited && turnKey != nil) {
        userEdited = false
        hasInitialChoice = false
        pickedRole = nil
        pickedMcpIds = nil
      }
      latestTurnKey = turnKey
    }
    if role != durableRole {
      durableRole = role
      if !userEdited { pickedRole = nil }
    }
    if mcpServerIds != durableMcpIds {
      durableMcpIds = mcpServerIds
      pickedMcpIds = nil
    }
    guard ready else { return }
    if let pending, !["accepted", "queued"].contains(pending.phase) {
      if restored != pending.sendId {
        restored = pending.sendId
        userEdited = false
        hasInitialChoice = false
        if let rawChoice = pending.send["choice"], rawChoice.object?.isEmpty == false {
          restoredPending = Self.choice(rawChoice)
        } else {
          restoredPending = nil
        }
        switch pending.send["agentRoleId"] {
        case .string(let id)?: pickedRole = .some(id)
        case .null?: pickedRole = .some(nil)
        default: break
        }
        if case .array(let items)? = pending.send["mcpServerIds"] {
          pickedMcpIds = items.compactMap(\.string)
        }
      }
    } else {
      if let pending, restored != pending.sendId {
        restored = pending.sendId
        userEdited = false
        hasInitialChoice = false
        pickedMcpIds = nil
      }
      restoredPending = nil
    }
  }

  func load(workspaceId: String, projectId: String?, session: SessionItem, isDraftTab: Bool = false) {
    self.isDraftTab = isDraftTab
    self.sessionProjectId = session.projectId
    let key = [workspaceId, projectId ?? "", session.machineId, session.agentConfigId ?? "", session.cliType, session.agentType].joined(separator: "\n")
    guard key != capabilityKey else { return }
    agentAsset = LodyAgentIcon.asset(cliType: session.cliType, agentType: session.agentType)
    agentKind = (session.cliType, session.agentType)
    machineId = session.machineId
    agentConfigId = session.agentConfigId
    matchedAgentConfigId = session.agentConfigId
    capabilityKey = key
    capabilityTask?.cancel()
    optionsRead = nil
    probed = false
    configuredName = session.agentConfigId.flatMap { service.configName(session.machineId, $0) }
    loadRoles(workspaceId)
    loadMcp(workspaceId)
    // A plain chat's `<machine>:unassigned` project is not in the catalog: still load the
    // workspace's options, or the composer loses its model, reasoning and permission controls.
    guard !workspaceId.isEmpty, !session.cliType.isEmpty, !session.agentType.isEmpty else {
      capability = nil
      return
    }
    readOptions(.init(workspaceId: workspaceId, projectId: projectId, session: session), key: key, retry: false)
  }

  /// The runtime reports changed creation options (a computer caught up, came online or the
  /// runtime became ready): read them again while the last read left this conversation's
  /// capability, agent or Role list incomplete. When `refreshRoles` is true (a machine stream
  /// or presence changed), re-read Roles even after an earlier read so target availability
  /// updates once the computer's stream catches up (matching `CreateSessionHostController`).
  func optionsChanged(refreshRoles: Bool = false) {
    if !rolesKey.isEmpty, refreshRoles || !rolesLoaded {
      readRoles(rolesKey)
    }
    if !mcpLoaded, !mcpKey.isEmpty {
      readMcp(mcpKey)
    }
    guard let read = optionsRead, let key = capabilityKey else { return }
    readOptions(read, key: key, retry: true)
  }

  /// The workspace's Role rows changed: refresh the composer's Role list while keeping the last one on error.
  func rolesChanged() {
    guard !rolesKey.isEmpty else { return }
    readRoles(rolesKey)
  }

  /// The workspace's MCP rows changed: refresh the composer's MCP catalog while keeping the last one on error.
  func mcpCatalogChanged() {
    guard !mcpKey.isEmpty else { return }
    readMcp(mcpKey)
  }

  private func readOptions(_ read: OptionsRead, key: String, retry: Bool) {
    optionsRead = read
    capabilityTask?.cancel()
    let service = service, session = read.session
    capabilityTask = Task { [weak self] in
      let options = try? await service.options(read.workspaceId, read.projectId)
      guard let self, !Task.isCancelled, self.capabilityKey == key else { return }
      // A retry keeps what an earlier read of this conversation found: the computer drops out of
      // the options again while its stream imports updates or reconnects.
      guard let options else {
        if !retry {
          self.capability = nil
          self.agentName = nil
          self.online = []
          self.changed?()
        }
        return
      }
      let capability = CreateLogic.capability(
        in: options.capabilities, machineId: session.machineId, configId: session.agentConfigId,
        cliType: session.cliType, agentType: session.agentType)
      let agents = options.agents.filter { $0.machineId == session.machineId }
      let matched = agents.first { $0.id == session.agentConfigId }
        ?? agents.first { session.agentConfigId == nil && $0.cliType == session.cliType && $0.agentType == session.agentType }
      let agentName = matched?.name
      if let id = matched?.id { self.matchedAgentConfigId = id }
      self.online = Set(agents.map(\.id))
      self.capability = capability ?? (retry ? self.capability : nil)
      self.agentName = agentName ?? (retry ? self.agentName : nil)
      if let configId = session.agentConfigId, let name = service.configName(session.machineId, configId) { self.configuredName = name }
      if self.capability != nil && self.agentName != nil { self.optionsRead = nil }
      if self.capability == nil, !self.probed, let configId = session.agentConfigId, self.online.contains(configId) {
        self.probed = true
        self.probeTask = Task { await service.probe(read.workspaceId, read.projectId, configId) }
      }
      self.changed?()
    }
  }

  private func loadRoles(_ workspaceId: String) {
    guard workspaceId != rolesKey else { return }
    rolesKey = workspaceId
    roles = nil
    rolesLoaded = false
    rolesTask?.cancel()
    guard !workspaceId.isEmpty else { return }
    readRoles(workspaceId)
  }

  private func readRoles(_ workspaceId: String) {
    rolesTask?.cancel()
    let service = service
    rolesTask = Task { [weak self] in
      if let self, self.roles == nil, let cached = await service.cachedRoles(workspaceId) {
        guard !Task.isCancelled, self.rolesKey == workspaceId else { return }
        if self.roles == nil {
          self.roles = cached
          self.changed?()
        }
      }
      guard let roles = try? await service.roles(workspaceId), let self, !Task.isCancelled, self.rolesKey == workspaceId else { return }
      self.rolesLoaded = true
      self.roles = roles
      self.changed?()
    }
  }

  private func loadMcp(_ workspaceId: String) {
    guard workspaceId != mcpKey else { return }
    mcpKey = workspaceId
    mcpCatalog = nil
    mcpLoaded = false
    mcpTask?.cancel()
    guard !workspaceId.isEmpty else { return }
    readMcp(workspaceId)
  }

  private func readMcp(_ workspaceId: String) {
    mcpTask?.cancel()
    let service = service
    mcpTask = Task { [weak self] in
      guard let catalog = try? await service.mcpCatalog(workspaceId), let self, !Task.isCancelled, self.mcpKey == workspaceId else { return }
      self.mcpLoaded = true
      self.mcpCatalog = catalog
      self.changed?()
    }
  }

  // MARK: MCP (web composer "+" menu)

  var selectedMcpIds: [String] {
    SessionMcpLogic.resolveSelected(
      catalog: mcpCatalog,
      override: pickedMcpIds,
      persisted: durableMcpIds,
      existingSession: !isDraftTab,
      projectId: sessionProjectId
    )
  }

  func setSelectedMcpIds(_ ids: [String]) {
    pickedMcpIds = ids
    changed?()
  }

  func mcpState(disabled: Bool) -> ChatComposerMcpState? {
    guard let mcpCatalog, !mcpCatalog.servers.isEmpty else { return nil }
    return ChatComposerMcpState(
      servers: mcpCatalog.servers,
      selectedIds: selectedMcpIds,
      existingSession: !isDraftTab,
      disabled: disabled
    )
  }

  /// Explicit MCP server IDs to attach to the next turn, or nil to let the runtime resolve defaults/persisted selection.
  var sendMcpServerIds: [String]? {
    if pickedMcpIds != nil {
      return selectedMcpIds
    }
    if isDraftTab {
      return mcpCatalog != nil ? selectedMcpIds : nil
    }
    if durableMcpIds != nil {
      return selectedMcpIds
    }
    return nil
  }

  // MARK: Roles (web session composer)

  var roleItems: [CreateRoleItem] {
    SessionRoles.items(roles: roles ?? [], machineId: machineId, agentConfigId: agentConfigId, online: online)
  }

  var activeRole: CreateRoleItem? {
    let selectedModel = CreateLogic.selectedModelId(capability, active)
    return SessionRoles.active(
      roleItems, picked: pickedRole, durable: durableRole, choice: active,
      effortId: CreateLogic.effortOptionId(capability, modelId: selectedModel),
      modelOptionId: CreateLogic.modelOptionId(capability),
      cliType: agentKind.cliType
    )
  }

  /// Picking a Role applies the values it pins; None clears only its name (web).
  func selectRole(_ id: String?) {
    guard let id else {
      pickedRole = .some(nil)
      changed?()
      return
    }
    guard let item = roleItems.first(where: { $0.role.id == id }), item.unavailable == nil else { return }
    choice = SessionRoles.choice(applying: item, to: active, capability: capability)
    userEdited = true
    pickedRole = .some(id)
    changed?()
  }

  /// The next turn's Role (`agentRoleId`): the Role, an explicit None, or nothing to inherit.
  var sendRole: OutboxValue? {
    switch SessionRoles.send(loaded: roles != nil, active: activeRole, picked: pickedRole, durable: durableRole) {
    case .inherit: nil
    case .none: .null
    case .role(let id): .string(id)
    }
  }

  /// Web's mobile run-config sheet in a conversation: Role, the locked Agent, Model, Reasoning,
  /// Mode, then the Plan and Fast switches when the agent offers them.
  var runConfig: [CreatePicker] {
    let value = active
    var rows: [CreatePicker] = []
    let text = { (key: String) in String(localized: String.LocalizationValue(key), bundle: .lody) }
    if roles != nil {
      let current = activeRole
      let none = CreateOption(id: CreateSessionContext.roleNoneOption, title: text("create.role.none"), glyph: .emoji(""), selected: current == nil)
      rows.append(CreatePicker(
        id: "role", glyph: current.map { CreateGlyph.emoji($0.glyph) } ?? .lody(.user), title: current?.role.name ?? text("create.role.none"),
        placeholder: current == nil,
        options: [none] + roleItems.map { item in
          CreateOption(
            id: item.role.id, title: item.role.name, subtitle: item.unavailable.map(text) ?? "",
            glyph: .emoji(item.glyph), selected: item.role.id == current?.role.id, disabled: item.unavailable != nil)
        }))
    }
    // No options: the row shows the conversation's agent and cannot be opened.
    rows.append(CreatePicker(
      id: "agent", glyph: Self.agentGlyph(agentKind.cliType, agentKind.agentType),
      title: displayAgentName ?? text("create.row.selectAgent"), placeholder: displayAgentName == nil))
    guard let capability else { return rows }
    let selectedModelId = CreateLogic.selectedModelOptionId(capability, value)
    let chosenEffort = CreateLogic.chosenEffort(capability, value)
    if !capability.models.isEmpty {
      let current = capability.models.first { $0.id == selectedModelId }
      rows.append(CreatePicker(
        id: "model", glyph: .symbol("cpu"), title: CreateModelOptions.modelTitle(capability, value), placeholder: current == nil,
        options: capability.models.map { CreateOption(id: $0.id, title: $0.name, selected: $0.id == selectedModelId) },
        searchPlaceholder: text("create.context.searchModels")))
    }
    let efforts = CreateLogic.effortsFor(capability, modelId: CreateLogic.chosenModelId(capability, value))
    if !efforts.isEmpty {
      rows.append(CreatePicker(
        id: "effort", glyph: .symbol("brain"), title: CreateModelOptions.effortTitle(capability, value), placeholder: chosenEffort == nil,
        options: efforts.map { CreateOption(id: $0, title: $0, selected: $0 == chosenEffort) }))
    }
    if let permission = CreateLogic.permissionMode(capability, value), !permission.options.isEmpty {
      let current = permission.options.first { $0.id == permission.value }
      rows.append(CreatePicker(
        id: "permission", glyph: .symbol("checkmark.shield"), title: current?.name ?? text("model.default"), placeholder: current == nil,
        options: permission.options.map { CreateOption(id: $0.id, title: $0.name, subtitle: $0.description ?? "", selected: $0.id == permission.value) }))
    }
    if let plan = CreateLogic.planMode(capability, value) {
      rows.append(CreatePicker(id: "plan", glyph: .symbol("checklist"), title: "", toggle: plan.enabled))
    }
    if let fast = CreateLogic.fastMode(capability, value) {
      rows.append(CreatePicker(id: "fast", glyph: .symbol("bolt"), title: "", toggle: fast.enabled))
    }
    return rows
  }

  /// A row picked in the run-config sheet.
  func pick(_ row: String, _ option: String) {
    switch row {
    case "role": selectRole(option == CreateSessionContext.roleNoneOption ? nil : option)
    case "model": change(["modelId": option, "effort": ""])
    case "effort": change(["modelId": CreateLogic.chosenModelId(capability, active) ?? "", "effort": option])
    case "permission": change(["permissionId": option])
    case "fast": change(["fast": option == CreateSessionContext.toggleOn])
    case "plan":
      choice = CreateLogic.withPlanMode(capability, active, enabled: option == CreateSessionContext.toggleOn)
      userEdited = true
      changed?()
    default: break
    }
  }

  /// The conversation's agent name, falling back to its provider's name before (or without) the
  /// computer's options, as the collapsed mark already shows the agent from the session alone.
  private var displayAgentName: String? {
    if let agentName, !agentName.isEmpty { return agentName }
    if let configuredName, !configuredName.isEmpty { return configuredName }
    if agentKind.cliType == "custom" { return String(localized: "settings.providers.custom", bundle: .lody) }
    return agentKind.agentType.isEmpty ? nil : RemoteSettingsSections.agentName(agentKind.agentType)
  }

  private static func agentGlyph(_ cliType: String, _ agentType: String) -> CreateGlyph {
    switch LodyAgentIcon.mark(cliType: cliType, agentType: agentType) {
    case .asset(let name): .asset(name)
    case .terminal: .lody(.terminal)
    case .generic: .lody(.agent)
    }
  }

  func watchTier(workspaceId: String, userId: String, watch: Bool) {
    let key = watch && !workspaceId.isEmpty && !userId.isEmpty ? "\(userId):\(workspaceId)" : ""
    guard key != tierKey else { return }
    tierKey = key
    tier = nil
    tierTimer?.invalidate()
    tierTimer = nil
    guard !key.isEmpty else { return }
    refreshTier(workspaceId, userId, key)
    tierTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated { self?.refreshTier(workspaceId, userId, key) }
    }
  }

  private func refreshTier(_ workspaceId: String, _ userId: String, _ key: String) {
    let service = service
    Task { [weak self] in
      let tier = await service.tier(workspaceId, userId)
      guard let self, self.tierKey == key else { return }
      self.tier = ["free", "plus", "enterprise"].contains(tier ?? "") ? tier : nil
      self.changed?()
    }
  }

  var optionsJSON: String {
    let value = active
    let permission = CreateLogic.permissionMode(capability, value)
    let chosenModel = CreateLogic.chosenModelId(capability, value)
    let chosenEffort = CreateLogic.chosenEffort(capability, value)
    var options: [String: Any] = [
      "permissionId": permission?.value ?? "",
      "permissions": (permission?.options ?? []).map { ["id": $0.id, "title": $0.name, "description": $0.description ?? ""] },
      "modelId": chosenModel ?? "",
      "effort": chosenEffort ?? "",
      "displayModelId": CreateLogic.resolvedModelId(capability, value) ?? "",
      "displayEffort": CreateLogic.resolvedEffort(capability, value) ?? "",
      "models": (capability?.models ?? []).map { ["id": $0.id, "title": $0.name] },
      "efforts": CreateLogic.effortsFor(capability, modelId: chosenModel).map { ["id": $0, "title": $0] },
    ]
    options["fast"] = CreateLogic.fastMode(capability, value)?.enabled
    options["agentAsset"] = agentAsset
    options["agentName"] = displayAgentName
    if let role = activeRole {
      options["roleEmoji"] = role.glyph
      options["roleName"] = role.role.name
    }
    return SessionController.json(options)
  }

  func change(_ body: [String: Any]) {
    choice = CreateLogic.applyingComposerChange(capability, active, body: body)
    userEdited = true
    changed?()
  }

  var sendChoice: [String: OutboxValue] {
    guard userEdited || hasInitialChoice else { return [:] }
    return explicitSendChoice
  }

  var explicitSendChoice: [String: OutboxValue] {
    let value = active
    let chosenModel = CreateLogic.chosenModelId(capability, value)
    let effortConfigId = CreateLogic.effortOptionId(capability, modelId: chosenModel)
    let chosenEffort = CreateLogic.selectedEffort(capability, value, effortOptionId: effortConfigId)
    var result: [String: OutboxValue] = [:]
    let explicit = capability != nil
    for (key, field) in [("modelId", chosenModel), ("effort", chosenEffort)] {
      if let field { result[key] = .string(field) } else if explicit { result[key] = .null }
    }
    if let mode = value.modeId { result["modeId"] = .string(mode) }
    if var values = value.configOptionValues {
      if explicit {
        let modelKey = CreateLogic.modelOptionId(capability) ?? "model"
        values.removeValue(forKey: modelKey)
        if modelKey != "model" { values.removeValue(forKey: "model") }
        for staleEffort in [effortConfigId, "thought_level", "reasoning_effort", "effort"].compactMap({ $0 }) {
          values.removeValue(forKey: staleEffort)
        }
      }
      if !values.isEmpty {
        result["configOptionValues"] = .object(values.mapValues { config in
          switch config {
          case .string(let text): .string(text)
          case .bool(let flag): .bool(flag)
          }
        })
      }
    }
    if let config = effortConfigId { result["reasoningEffortConfigId"] = .string(config) }
    return result
  }

  static func choice(_ value: OutboxValue) -> ModelChoice? {
    guard let data = try? JSONEncoder().encode(value) else { return nil }
    return try? JSONDecoder().decode(ModelChoice.self, from: data)
  }

  // MARK: Queue edit run-config scope

  func beginQueueEdit(runConfig: QueuedMessageRunConfig?) {
    let baseChoice = Self.modelChoice(from: runConfig, fallback: active)
    let baseRole: String??
    if let runConfig, runConfig.hasAgentRoleId {
      baseRole = .some(runConfig.agentRoleId)
    } else {
      baseRole = pickedRole ?? durableRole
    }
    if queueEditStash == nil {
      queueEditStash = QueueEditRunConfigStash(
        choice: choice,
        userEdited: userEdited,
        pickedRole: pickedRole,
        originalChoice: baseChoice,
        originalRole: baseRole
      )
    } else {
      queueEditStash?.originalChoice = baseChoice
      queueEditStash?.originalRole = baseRole
    }
    choice = baseChoice
    userEdited = true
    pickedRole = baseRole
    changed?()
  }

  func endQueueEdit() {
    guard let stash = queueEditStash else { return }
    queueEditStash = nil
    choice = stash.choice
    userEdited = stash.userEdited
    pickedRole = stash.pickedRole
    changed?()
  }

  var queueEditConfigChanged: Bool {
    guard let stash = queueEditStash else { return false }
    if choice != stash.originalChoice { return true }
    let origRole = stash.originalRole.flatMap { $0 }
    let curRole = pickedRole.flatMap { $0 }
    return origRole != curRole
  }

  func queueEditRunConfigPayload() -> [String: Any] {
    var payload: [String: Any] = [:]
    let value = active
    let chosenModel = CreateLogic.chosenModelId(capability, value)
    let chosenEffort = CreateLogic.chosenEffort(capability, value)
    if let chosenModel { payload["modelId"] = chosenModel }
    else if capability != nil { payload["modelId"] = NSNull() }
    if let chosenEffort { payload["reasoningEffort"] = chosenEffort }
    else if capability != nil { payload["reasoningEffort"] = NSNull() }
    if let effortId = CreateLogic.effortOptionId(capability, modelId: chosenModel) {
      payload["reasoningEffortConfigId"] = effortId
    }
    if let mode = value.modeId { payload["modeId"] = mode }
    if let values = value.configOptionValues {
      payload["configOptionValues"] = values.mapValues { config -> Any in
        switch config {
        case .string(let text): return text
        case .bool(let flag): return flag
        }
      }
    }
    if let pickedRole {
      if let id = pickedRole {
        payload["agentRoleId"] = id
      } else {
        payload["agentRoleId"] = NSNull()
      }
    }
    return payload
  }

  func describeQueuedRunConfig(_ runConfig: QueuedMessageRunConfig?) -> DescribedQueuedRunConfig {
    let frozenChoice = Self.modelChoice(from: runConfig, fallback: active)
    let modelId = CreateLogic.resolvedModelId(capability, frozenChoice) ?? runConfig?.modelId
    let modelLabel: String?
    if let modelId, let matched = capability?.models.first(where: { $0.id == modelId }) {
      modelLabel = matched.name
    } else {
      modelLabel = modelId
    }
    let reasoningLabel = CreateLogic.resolvedEffort(capability, frozenChoice) ?? runConfig?.effort
    let modeLabel: String?
    if let modeId = runConfig?.modeId {
      if let permission = CreateLogic.permissionMode(capability, frozenChoice),
         let option = permission.options.first(where: { $0.id == modeId }) {
        modeLabel = option.name
      } else {
        modeLabel = modeId
      }
    } else {
      modeLabel = nil
    }
    let roleName: String?
    if let explicitName = runConfig?.agentRoleName, !explicitName.isEmpty {
      roleName = explicitName
    } else if let roleId = runConfig?.agentRoleId,
              let item = roleItems.first(where: { $0.role.id == roleId }) {
      roleName = item.role.name
    } else {
      roleName = nil
    }
    let planOn = CreateLogic.planMode(capability, frozenChoice)?.enabled == true
    let fastOn = CreateLogic.fastMode(capability, frozenChoice)?.enabled == true
    return DescribedQueuedRunConfig(
      agentLabel: displayAgentName,
      roleName: roleName,
      modelLabel: modelLabel,
      reasoningLabel: reasoningLabel,
      modeLabel: modeLabel,
      planOn: planOn,
      fastOn: fastOn
    )
  }

  private static func modelChoice(from runConfig: QueuedMessageRunConfig?, fallback: ModelChoice) -> ModelChoice {
    guard let runConfig else { return fallback }
    var values: [String: ConfigValue] = fallback.configOptionValues ?? [:]
    for (key, text) in runConfig.configOptionValues {
      values[key] = .string(text)
    }
    for (key, flag) in runConfig.configOptionBools {
      values[key] = .bool(flag)
    }
    return ModelChoice(
      modelId: runConfig.modelId ?? fallback.modelId,
      effort: runConfig.effort ?? fallback.effort,
      modeId: runConfig.modeId ?? fallback.modeId,
      configOptionValues: values.isEmpty ? nil : values
    )
  }
}
