import Foundation

public enum CreateLogic {
  public static let chatTarget = "chat"
  public static let fullAccessModes = ["agent-full-access", "danger-full-access", "bypassPermissions", "yolo", "always-approve"]
  public static let builtinDefaultModeIds: [String: String] = [
    "antigravity": "default",
    "kimi": "auto",
    "grok": "default",
    "claude": "auto",
    "codex": "agent-auto-review",
    "deepseek": "workspace-write",
  ]

  public static func builtinDefaultModeId(cliType: String?, agentType: String?) -> String? {
    guard cliType == "builtin", let agentType else { return nil }
    return builtinDefaultModeIds[agentType]
  }

  /// Permission tier matching Lody's shared `permission-tier.ts`.
  public enum PermissionTier: String, Equatable, Sendable {
    case ask
    case edit
    case auto
    case full
  }

  private static let modeTiers: [String: PermissionTier] = [
    // Claude Code
    "default": .ask,
    "plan": .ask,
    "acceptEdits": .edit,
    "auto": .auto,
    "dontAsk": .ask,
    "bypassPermissions": .full,
    // Codex
    "agent": .edit,
    "read-only": .ask,
    "agent-auto-review": .auto,
    "agent-full-access": .full,
    "danger-full-access": .full,
    // DeepSeek Harness
    "workspace-write": .edit,
    // Google Antigravity / agy CLI / Gemini / Kimi
    "auto_edit": .edit,
    "accept-edits": .edit,
    "auto_review": .auto,
    "yolo": .full,
    // Grok
    "ask": .ask,
    "always-approve": .full,
  ]

  public static func permissionTier(for modeId: String?) -> PermissionTier? {
    guard let modeId else { return nil }
    return modeTiers[modeId.trimmingCharacters(in: .whitespacesAndNewlines)]
  }

  /// LAN fork: Lody's former Antigravity Auto Review (`auto_review`) was removed;
  /// sessions, Roles and remembered choices saved with it run in agy's own `auto`.
  public static func normalizedModeId(_ modeId: String?) -> String? {
    guard let modeId else { return nil }
    return modeId == "auto_review" ? "auto" : modeId
  }

  public static func normalizedConfigValue(_ value: ConfigValue?, optionId: String) -> ConfigValue? {
    if optionId == "mode", value == .string("auto_review") { return .string("auto") }
    return value
  }

  // `lw_` is the LAN workspace identity, also present in the credential-free
  // Share catalog. No credential or network access is needed to resolve this policy.
  public static func typedBranch(_ query: String, workspaceId: String, listed: [String]) -> String? {
    let name = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard workspaceId.hasPrefix("lw_"), !name.isEmpty,
      !name.contains(where: \.isWhitespace), !listed.contains(name) else { return nil }
    return name
  }

  public static func isThoughtLevel(_ option: ConfigOption) -> Bool {
    option.type == "select" && (option.category == "thought_level" || option.id == "reasoning_effort")
  }

  private static func isModelSelector(_ option: ConfigOption) -> Bool {
    option.type == "select" && option.category == "model"
  }

  private static func isFastToggle(_ option: ConfigOption) -> Bool {
    option.type == "boolean" && ["fast-mode", "fast"].contains(option.id)
  }

  private static func isConfigOptionDriven(_ capability: Capability?) -> Bool {
    capability?.cliType == "registry" || capability?.cliType == "custom"
  }

  private static func isPermissionOrModeSelector(_ option: ConfigOption) -> Bool {
    option.type == "select" && (
      option.id == "permission_mode" || option.category == "_permission"
        || (option.category == "mode" && option.id != "interaction_mode" && !isThoughtLevel(option))
    )
  }

  public static func permissionOptionIds(_ capability: Capability?) -> Set<String> {
    var ids: Set<String> = ["mode", "permission_mode"]
    for option in capability?.configOptions ?? [] where isPermissionOrModeSelector(option) {
      ids.insert(option.id)
    }
    if let observed = capability?.observedModelConfigOptions {
      for options in observed.values {
        for option in options where isPermissionOrModeSelector(option) {
          ids.insert(option.id)
        }
      }
    }
    return ids
  }

  public static func modelOptionId(_ capability: Capability?) -> String? {
    capability?.configOptions?.first(where: isModelSelector)?.id
  }

  public static func effortOptionId(_ capability: Capability?, modelId: String? = nil) -> String? {
    if let id = configOptions(capability, modelId: modelId).first(where: isThoughtLevel)?.id, !id.isEmpty {
      return id
    }
    if let id = capability?.reasoningEffortConfigId?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty {
      return id
    }
    return nil
  }

  /// Canonical selected model from top-level `modelId` and the model config option.
  public static func selectedModelId(
    _ capability: Capability?, _ choice: ModelChoice, modelOptionId: String? = nil
  ) -> String? {
    let key = modelOptionId ?? Self.modelOptionId(capability) ?? "model"
    let fromOption: String?
    if case .string(let value)? = choice.configOptionValues?[key] {
      let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
      fromOption = trimmed.isEmpty ? nil : trimmed
    } else {
      fromOption = nil
    }
    let trimmedTop = choice.modelId?.trimmingCharacters(in: .whitespacesAndNewlines)
    let topLevel = trimmedTop.flatMap { $0.isEmpty ? nil : $0 }
    return isConfigOptionDriven(capability) ? (fromOption ?? topLevel) : (topLevel ?? fromOption)
  }

  /// Canonical selected reasoning effort from top-level `effort` and thought-level config options.
  public static func selectedEffort(
    _ capability: Capability?, _ choice: ModelChoice, effortOptionId: String? = nil
  ) -> String? {
    if let trimmedTop = choice.effort?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmedTop.isEmpty {
      return trimmedTop
    }
    let model = selectedModelId(capability, choice)
    let resolvedKey = effortOptionId ?? Self.effortOptionId(capability, modelId: model)
    var keys: [String] = []
    if let resolvedKey, !resolvedKey.isEmpty { keys.append(resolvedKey) }
    for fallback in ["thought_level", "reasoning_effort", "effort"] where !keys.contains(fallback) {
      keys.append(fallback)
    }
    for key in keys {
      if case .string(let value)? = choice.configOptionValues?[key] {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
      }
    }
    return nil
  }

  /// Aligns with `resolveConfigOptionsForModel`: keeps the snapshot's model
  /// selector and order while substituting the target model's observed options,
  /// and preserves a declared Fast toggle when `fastModes[model] == true`.
  public static func configOptions(_ capability: Capability?, modelId: String?) -> [ConfigOption] {
    let snapshot = capability?.configOptions ?? []
    let currentModel: String?
    if case .string(let value)? = snapshot.first(where: isModelSelector)?.currentValue, !value.isEmpty {
      currentModel = value
    } else {
      currentModel = nil
    }
    var composed: [ConfigOption]
    if let modelId, !modelId.isEmpty, modelId != currentModel,
       let observed = capability?.observedModelConfigOptions?[modelId] {
      let observedById = Dictionary(observed.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
      var merged: [ConfigOption] = []
      var used = Set<String>()
      for option in snapshot {
        if isModelSelector(option) {
          merged.append(option)
          continue
        }
        if let replacement = observedById[option.id] {
          merged.append(replacement)
          used.insert(option.id)
        }
      }
      for option in observed where !used.contains(option.id) && !isModelSelector(option) {
        merged.append(option)
      }
      composed = merged
    } else {
      composed = snapshot
    }
    let effectiveModel = (modelId?.isEmpty == false ? modelId : nil) ?? currentModel
    if let effectiveModel {
      let declaredFast = capability?.fastModes?[effectiveModel]
      if declaredFast == true, !composed.contains(where: isFastToggle) {
        if let existing = snapshot.first(where: isFastToggle) {
          composed.append(existing)
        } else {
          let fastId = capability?.agentType == "claude" ? "fast" : "fast-mode"
          composed.append(ConfigOption(id: fastId, name: "Fast", type: "boolean", currentValue: .bool(false), options: []))
        }
      } else if declaredFast == false, modelId != nil {
        composed.removeAll(where: isFastToggle)
      }
    }
    return composed
  }

  public static func extraConfigOptions(_ capability: Capability?, modelId: String? = nil) -> [ConfigOption] {
    configOptions(capability, modelId: modelId).filter { option in
      !(option.type == "select" && ["model", "mode"].contains(option.category ?? "")) && !isThoughtLevel(option)
    }
  }

  public static func validConfigValue(_ option: ConfigOption, _ value: ConfigValue?) -> Bool {
    switch value {
    case .bool: option.type == "boolean"
    case .string(let id): option.type != "boolean" && option.options.contains { $0.id == id }
    case nil: false
    }
  }

  public static func effortsFor(_ capability: Capability?, modelId: String? = nil) -> [String] {
    var model = modelId
    if model == nil, case .string(let current)? = capability?.configOptions?.first(where: { $0.category == "model" })?.currentValue {
      model = current
    }
    if let model, let efforts = capability?.reasoningEfforts[model] { return efforts }
    return configOptions(capability, modelId: model).first(where: isThoughtLevel)?.options.map(\.id) ?? []
  }

  public static func chosenModelId(_ capability: Capability?, _ choice: ModelChoice) -> String? {
    selectedModelId(capability, choice)
  }

  public static func selectedModelOptionId(_ capability: Capability, _ choice: ModelChoice) -> String? {
    if let chosen = chosenModelId(capability, choice) { return chosen }
    if let option = capability.configOptions?.first(where: isModelSelector),
       case .string(let current)? = option.currentValue,
       capability.models.contains(where: { $0.id == current }) {
      return current
    }
    return nil
  }

  public static func chosenEffort(_ capability: Capability?, _ choice: ModelChoice) -> String? {
    selectedEffort(capability, choice)
  }

  // Display-only: an inherited Agent value must never be persisted or sent as an override.
  public static func resolvedModelId(_ capability: Capability?, modelId: String? = nil) -> String? {
    if let modelId, !modelId.isEmpty, modelId.lowercased() != "default" { return modelId }
    if case .string(let current)? = capability?.configOptions?.first(where: isModelSelector)?.currentValue,
       !current.isEmpty, current.lowercased() != "default" { return current }
    return nil
  }

  public static func resolvedModelId(_ capability: Capability?, _ choice: ModelChoice) -> String? {
    resolvedModelId(capability, modelId: chosenModelId(capability, choice))
  }

  public static func resolvedEffort(_ capability: Capability?, _ choice: ModelChoice) -> String? {
    if let effort = selectedEffort(capability, choice), effort.lowercased() != "default" { return effort }
    let model = resolvedModelId(capability, modelId: selectedModelId(capability, choice))
    guard case .string(let current)? = configOptions(capability, modelId: model).first(where: isThoughtLevel)?.currentValue,
          current.lowercased() != "default",
          effortsFor(capability, modelId: model).contains(current) else { return nil }
    return current
  }

  public static func capabilityFor(_ options: CreationOptions?, _ agent: CreationAgent?) -> Capability? {
    guard let options, let agent else { return nil }
    return capability(in: options.capabilities, machineId: agent.machineId, configId: agent.id, cliType: agent.cliType, agentType: agent.agentType)
  }

  /// The capability probed for this agent config (ACP provider); runtimes that predate per-config
  /// capabilities only key them by agent type, so fall back to that.
  public static func capability(
    in capabilities: [Capability], machineId: String, configId: String?, cliType: String, agentType: String
  ) -> Capability? {
    if let configId, !configId.isEmpty,
      let exact = capabilities.first(where: { $0.machineId == machineId && $0.agentConfigId == configId }) {
      return exact
    }
    return capabilities.first {
      $0.machineId == machineId && $0.agentConfigId == nil && $0.cliType == cliType && $0.agentType == agentType
    }
  }

  public static func fastMode(_ capability: Capability?, _ choice: ModelChoice) -> (id: String, enabled: Bool)? {
    var model = selectedModelId(capability, choice)
    if model == nil, case .string(let current)? = capability?.configOptions?.first(where: { $0.category == "model" })?.currentValue { model = current }
    if let model, capability?.fastModes?[model] == false { return nil }
    guard let option = configOptions(capability, modelId: model).first(where: isFastToggle)
    else { return nil }
    let value = choice.configOptionValues?[option.id] ?? option.currentValue
    return (option.id, value == .bool(true))
  }

  public static func withFastMode(_ capability: Capability?, _ choice: ModelChoice, enabled: Bool) -> ModelChoice {
    guard let mode = fastMode(capability, choice) else { return choice }
    var next = choice
    next.configOptionValues = (choice.configOptionValues ?? [:]).merging([mode.id: .bool(enabled)]) { $1 }
    return next
  }

  /// A combined reset is one change; a Fast-only toggle preserves model and effort.
  public static func applyingComposerChange(_ capability: Capability?, _ choice: ModelChoice, body: [String: Any]) -> ModelChoice {
    if let permission = body["permissionId"] as? String {
      return withPermissionMode(capability, choice, value: permission)
    }
    var next = choice
    let fast = body["fast"] as? Bool
    if let fast { next = withFastMode(capability, next, enabled: fast) }
    if fast == nil || body["modelId"] != nil || body["effort"] != nil {
      next.modelId = (body["modelId"] as? String).flatMap { $0.isEmpty ? nil : $0 }
      next.effort = (body["effort"] as? String).flatMap { $0.isEmpty ? nil : $0 }
      if body["modelId"] != nil {
        let modelKey = modelOptionId(capability) ?? "model"
        next.configOptionValues?.removeValue(forKey: modelKey)
        if modelKey != "model" { next.configOptionValues?.removeValue(forKey: "model") }
      }
      if body["modelId"] != nil || body["effort"] != nil {
        let previousEffortKey = effortOptionId(capability, modelId: choice.modelId)
        let effortKey = effortOptionId(capability, modelId: next.modelId)
        let defaultEffortKey = capability?.configOptions?.first(where: isThoughtLevel)?.id
        for stale in [previousEffortKey, effortKey, defaultEffortKey, "thought_level", "reasoning_effort", "effort"].compactMap({ $0 }) {
          next.configOptionValues?.removeValue(forKey: stale)
        }
      }
      if next.configOptionValues?.isEmpty == true { next.configOptionValues = nil }
    }
    return next
  }

  /// Web's Plan switch (`isAcpPlanModeConfigOption`): Lody's boolean `plan_mode`, or a
  /// collaboration mode whose `plan` value turns it on and `default` off.
  public static func planMode(_ capability: Capability?, _ choice: ModelChoice) -> (id: String, enabled: Bool)? {
    let options = configOptions(capability, modelId: selectedModelId(capability, choice))
    guard let option = options.first(where: { option in
      (option.id == "plan_mode" && option.type == "boolean")
        || ((option.id == "collaboration_mode" || option.category == "collaboration_mode") && option.type == "select"
          && option.options.contains { $0.id == "plan" })
    }) else { return nil }
    let value = choice.configOptionValues?[option.id] ?? option.currentValue
    return (option.id, value == .bool(true) || value == .string("plan"))
  }

  public static func withPlanMode(_ capability: Capability?, _ choice: ModelChoice, enabled: Bool) -> ModelChoice {
    let options = configOptions(capability, modelId: selectedModelId(capability, choice))
    guard let mode = planMode(capability, choice),
          let option = options.first(where: { $0.id == mode.id }) else { return choice }
    let value: ConfigValue = option.type == "boolean" ? .bool(enabled) : .string(enabled ? "plan" : "default")
    var next = choice
    next.configOptionValues = (choice.configOptionValues ?? [:]).merging([mode.id: value]) { $1 }
    return next
  }

  // Same precedence as OSS resolvePermissionModeFace and the chat projection,
  // with config-option-driven (registry/custom) agents preferring their resolved
  // mode config option before falling back to legacy modes.
  public static func permissionMode(_ capability: Capability?, _ choice: ModelChoice)
    -> (options: [CapabilityChoice], value: String?, configId: String?)?
  {
    let selectors = configOptions(capability, modelId: selectedModelId(capability, choice)).filter { $0.type == "select" }
    let configDriven = isConfigOptionDriven(capability)
    let explicitOption = selectors.first { $0.id == "permission_mode" || $0.category == "_permission" }
    let modeOption = selectors.first { $0.category == "mode" && $0.id != "interaction_mode" && !isThoughtLevel($0) }
    let builtinDefault = builtinDefaultModeId(cliType: capability?.cliType, agentType: capability?.agentType)
    if explicitOption == nil, !(configDriven && modeOption != nil),
       let modes = capability?.legacyModes ?? capability?.modes, !modes.isEmpty {
      func validMode(_ candidate: String?) -> String? {
        guard let candidate = normalizedModeId(candidate), modes.contains(where: { $0.id == candidate }) else { return nil }
        return candidate
      }
      var modeFromConfig: String?
      if let modeOption, case .string(let id)? = choice.configOptionValues?[modeOption.id] {
        modeFromConfig = validMode(id)
      }
      var modeFromCurrent: String?
      if let modeOption, case .string(let id)? = modeOption.currentValue {
        modeFromCurrent = validMode(id)
      }
      let resolved = validMode(choice.modeId) ?? modeFromConfig ?? validMode(builtinDefault) ?? modeFromCurrent
      return (modes, resolved, nil)
    }
    guard let option = explicitOption ?? modeOption, !option.options.isEmpty else { return nil }
    let selected = normalizedConfigValue(choice.configOptionValues?[option.id], optionId: option.id)
    let migratedModeId = option.id == "mode" ? normalizedModeId(choice.modeId) : choice.modeId
    var current: ConfigValue?
    if validConfigValue(option, selected) {
      current = selected
    } else if explicitOption == nil, let modeId = migratedModeId, validConfigValue(option, .string(modeId)) {
      current = .string(modeId)
    } else if let builtinDefault, validConfigValue(option, .string(builtinDefault)) {
      current = .string(builtinDefault)
    } else if validConfigValue(option, option.currentValue) {
      current = option.currentValue
    }
    var value: String?
    if case .string(let id) = current { value = id }
    return (option.options, value, option.id)
  }

  public static func withPermissionMode(_ capability: Capability?, _ choice: ModelChoice, value: String) -> ModelChoice {
    guard let permission = permissionMode(capability, choice), permission.options.contains(where: { $0.id == value }) else { return choice }
    var next = choice
    let configDriven = isConfigOptionDriven(capability)
    if let id = permission.configId {
      var values = choice.configOptionValues ?? [:]
      if configDriven {
        for stale in permissionOptionIds(capability) where stale != id {
          values.removeValue(forKey: stale)
        }
        next.modeId = nil
      }
      values[id] = .string(value)
      next.configOptionValues = values
    } else {
      next.modeId = value
      if configDriven, var values = choice.configOptionValues {
        for stale in permissionOptionIds(capability) {
          values.removeValue(forKey: stale)
        }
        next.configOptionValues = values.isEmpty ? nil : values
      }
    }
    return next
  }

  public static func rememberedProject(_ prefs: CreatePrefs?, _ projects: [CreateProject]) -> String? {
    projects.first { $0.id == prefs?.projectId }?.id
  }

  public static func modelKey(_ agentKey: String, _ modelId: String?) -> String {
    CreateJSON.encode([agentKey, modelId].map { $0.map(JSONScalar.string) ?? .null })
  }

  public static func restoreSelection(_ prefs: CreatePrefs?, target: String, options: CreationOptions)
    -> (machineId: String, agentKey: String, choice: ModelChoice)
  {
    let saved = prefs?.projects?[target] ?? ProjectPrefs()
    let agent = options.agents.first { $0.key == saved.agentKey }
      ?? options.agents.first { $0.machineId == saved.machineId }
      ?? options.agents.first
    let capability = capabilityFor(options, agent)
    let modelId = capability?.models.contains { $0.id == saved.modelId } == true ? saved.modelId : nil
    return (
      agent?.machineId ?? "",
      agent?.key ?? "",
      rememberedModelChoice(prefs, agentKey: agent?.key ?? "", capability: capability, modelId: modelId, legacy: saved)
    )
  }

  public static func rememberedModelChoice(
    _ prefs: CreatePrefs?, agentKey: String, capability: Capability?, modelId: String? = nil, legacy: ProjectPrefs? = nil
  ) -> ModelChoice {
    let remembered = prefs?.modelChoices?[modelKey(agentKey, modelId)]
    let saved = remembered ?? (legacy?.agentKey == agentKey && legacy?.modelId == modelId ? legacy?.choice : nil)
    let candidateEffort = saved.flatMap { selectedEffort(capability, $0) }
    let effort = candidateEffort.flatMap { effortsFor(capability, modelId: modelId).contains($0) ? $0 : nil }
    var modeId = normalizedModeId(saved?.modeId)
    if (remembered == nil && modeId == nil) || (modeId != nil && capability?.modes.contains { $0.id == modeId } != true) {
      modeId = capability?.modes.first { fullAccessModes.contains($0.id) }?.id
    }
    var values: [String: ConfigValue] = [:]
    let options = configOptions(capability, modelId: modelId)
    // Mode config values selected by the composer must survive reopening too.
    for option in options where option.category != "model" && !isThoughtLevel(option) {
      let value = normalizedConfigValue(saved?.configOptionValues?[option.id], optionId: option.id)
      if validConfigValue(option, value) { values[option.id] = value }
    }
    if isConfigOptionDriven(capability),
       let perm = permissionMode(capability, ModelChoice(modelId: modelId, modeId: modeId, configOptionValues: values.isEmpty ? nil : values)),
       let permId = perm.configId,
       let option = options.first(where: { $0.id == permId }) {
      if values[permId] == nil, let mode = modeId, validConfigValue(option, .string(mode)) {
        values[permId] = .string(mode)
      }
      if let mode = modeId, values[permId] != .string(mode) {
        modeId = nil
      }
    }
    return ModelChoice(modelId: modelId, effort: effort, modeId: modeId, configOptionValues: values.isEmpty ? nil : values)
  }

  public static func withSelection(_ prefs: CreatePrefs?, target: String, selection: ProjectPrefs, chat: Bool) -> CreatePrefs {
    var next = prefs ?? CreatePrefs()
    next.context = chat ? "chat" : "project"
    if !chat { next.projectId = target }
    var models = next.modelChoices ?? [:]
    models[modelKey(selection.agentKey ?? "", selection.modelId)] = selection.choice
    next.modelChoices = models
    var projects = next.projects ?? [:]
    projects[target] = selection
    next.projects = projects
    if let machineId = selection.machineId, !machineId.isEmpty {
      var machines = next.machines ?? [:]
      machines[machineId] = selection
      next.machines = machines
    }
    return next
  }

  /// The agent and choice to show when a computer is picked: the last ones used there, while
  /// that agent is still offered, else its first agent with that agent's remembered choice.
  public static func restoreMachine(_ prefs: CreatePrefs?, machineId: String, options: CreationOptions?)
    -> (agentKey: String, choice: ModelChoice)
  {
    let agents = (options?.agents ?? []).filter { $0.machineId == machineId }
    let saved = prefs?.machines?[machineId]
    let agent = agents.first { $0.key == saved?.agentKey } ?? agents.first
    let capability = capabilityFor(options, agent)
    let legacy = saved?.agentKey == agent?.key ? saved : nil
    let modelId = capability?.models.contains { $0.id == legacy?.modelId } == true ? legacy?.modelId : nil
    return (
      agent?.key ?? "",
      rememberedModelChoice(prefs, agentKey: agent?.key ?? "", capability: capability, modelId: modelId, legacy: legacy)
    )
  }

  // MARK: Recently used run configurations (web `lib/recent-run-configs.ts`)

  /// Stored deeper than shown, so one one-off run cannot evict a combination used every day.
  public static let maxStoredRecents = 12
  public static let maxVisibleRecents = 3

  private struct RecentIdentity: Encodable {
    let agentKey: String
    let choice: ModelChoice
    let agentRoleId: String?
  }

  /// Two runs are the same configuration only when every value matches.
  public static func recentKey(agentKey: String, choice: ModelChoice, agentRoleId: String?) -> String {
    CreateJSON.encode(RecentIdentity(agentKey: agentKey, choice: choice, agentRoleId: agentRoleId))
  }

  public static func recentKey(_ record: RecentRunConfig) -> String {
    recentKey(agentKey: record.agentKey, choice: record.choice, agentRoleId: record.agentRoleId)
  }

  /// Most recent first, deduplicated by identity, capped.
  public static func withRecent(_ prefs: CreatePrefs?, _ record: RecentRunConfig) -> CreatePrefs {
    var next = prefs ?? CreatePrefs()
    let key = recentKey(record)
    next.recents = Array(([record] + (next.recents ?? []).filter { recentKey($0) != key }).prefix(maxStoredRecents))
    return next
  }

  /// A recorded choice limited to what the agent offers now: a model, effort, mode or option
  /// it dropped is left out rather than forced back in.
  public static func applicableChoice(_ saved: ModelChoice, capability: Capability?) -> ModelChoice {
    let candidateModelId = selectedModelId(capability, saved)
    let modelId = capability?.models.contains { $0.id == candidateModelId } == true ? candidateModelId : nil
    let candidateEffort = selectedEffort(capability, saved)
    let effort = candidateEffort.flatMap { effortsFor(capability, modelId: modelId).contains($0) ? $0 : nil }
    var modeId = normalizedModeId(saved.modeId).flatMap { id in capability?.modes.contains { $0.id == id } == true ? id : nil }
    var values: [String: ConfigValue] = [:]
    let options = configOptions(capability, modelId: modelId)
    for option in options where option.category != "model" && !isThoughtLevel(option) {
      let value = normalizedConfigValue(saved.configOptionValues?[option.id], optionId: option.id)
      if validConfigValue(option, value) { values[option.id] = value }
    }
    if isConfigOptionDriven(capability),
       let perm = permissionMode(capability, ModelChoice(modelId: modelId, modeId: modeId, configOptionValues: values.isEmpty ? nil : values)),
       let permId = perm.configId,
       let option = options.first(where: { $0.id == permId }) {
      if values[permId] == nil, let mode = modeId, validConfigValue(option, .string(mode)) {
        values[permId] = .string(mode)
      }
      if let mode = modeId, values[permId] != .string(mode) {
        modeId = nil
      }
    }
    return ModelChoice(modelId: modelId, effort: effort, modeId: modeId, configOptionValues: values.isEmpty ? nil : values)
  }
}

enum JSONScalar: Encodable {
  case string(String)
  case null

  func encode(to encoder: Encoder) throws {
    var container = encoder.singleValueContainer()
    switch self {
    case .string(let value): try container.encode(value)
    case .null: try container.encodeNil()
    }
  }
}
