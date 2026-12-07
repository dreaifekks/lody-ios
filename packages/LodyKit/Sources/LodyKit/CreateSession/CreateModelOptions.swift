import LodyCore
import Foundation

enum CreateModelOptions {
  static let defaultId = "lody:default"

  private static func text(_ key: String) -> String { String(localized: String.LocalizationValue(key), bundle: .lody) }

  static func isPermission(_ option: ConfigOption) -> Bool {
    option.category == "_permission" || option.id == "permission_mode"
  }

  static func configRowId(_ id: String, _ value: String) -> String { "config:\(id):\(value)" }

  static func configTitle(_ option: ConfigOption) -> String {
    let titles = [
      "permission_mode": "model.tab.permission", "fast-mode": "model.config.fast", "fast": "model.config.fast",
      "collaboration_mode": "model.config.collaboration", "agent_preset": "model.config.preset",
    ]
    return titles[option.id].map(text) ?? option.name
  }

  static func configValueTitle(_ option: ConfigOption, _ id: String) -> String {
    if isPermission(option) {
      let labels = [
        "ask": "model.permission.ask", "auto": "model.permission.auto",
        "always-approve": "model.permission.alwaysApprove",
      ]
      if let key = labels[id] { return text(key) }
    }
    return option.options.first { $0.id == id }?.name ?? id
  }

  static func hasTabs(_ capability: Capability) -> Bool {
    !capability.modes.isEmpty || !capability.reasoningEfforts.isEmpty
      || !CreateLogic.effortsFor(capability).isEmpty || !CreateLogic.extraConfigOptions(capability).isEmpty
  }

  static func modelTitle(_ capability: Capability, _ value: ModelChoice) -> String {
    if let id = CreateLogic.chosenModelId(capability, value) {
      if let matched = capability.models.first(where: { $0.id == id }) { return matched.name }
      if id.lowercased() != "default" { return id }
    }
    if let id = CreateLogic.selectedModelOptionId(capability, value),
       let matched = capability.models.first(where: { $0.id == id }) {
      return matched.name
    }
    guard let id = CreateLogic.resolvedModelId(capability, value) else { return text("model.unavailable") }
    return capability.models.first { $0.id == id }?.name ?? id
  }

  static func effortTitle(_ capability: Capability, _ value: ModelChoice) -> String {
    if let effort = CreateLogic.chosenEffort(capability, value), effort.lowercased() != "default" { return effort }
    if let effort = CreateLogic.resolvedEffort(capability, value) { return effort }
    let model = CreateLogic.resolvedModelId(capability, value)
    if let option = CreateLogic.configOptions(capability, modelId: model).first(where: CreateLogic.isThoughtLevel) {
      var candidate = CreateLogic.chosenEffort(capability, value)
      if candidate == nil, case .string(let current)? = option.currentValue { candidate = current }
      if let candidate, let matched = option.options.first(where: { $0.id == candidate }) { return matched.name }
    }
    return text("model.effortUnavailable")
  }

  static func summary(_ capability: Capability, _ value: ModelChoice) -> String {
    let modelId = CreateLogic.resolvedModelId(capability, value)
    let model = modelId.map { id in capability.models.first { $0.id == id }?.name ?? id } ?? text("model.unavailable")
    let mode = capability.modes.first { $0.id == value.modeId }
    let extras = CreateLogic.extraConfigOptions(capability, modelId: modelId).compactMap { option -> String? in
      switch value.configOptionValues?[option.id] {
      case .bool(let flag): "\(configTitle(option)): \(text(flag ? "model.config.on" : "model.config.off"))"
      case .string(let id): configValueTitle(option, id)
      case nil: nil
      }
    }
    return ([model, CreateLogic.resolvedEffort(capability, value), mode?.name] + extras)
      .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
  }

  static func tabs(_ capability: Capability, _ value: ModelChoice) -> [(id: String, title: String)] {
    let selectedModel = CreateLogic.selectedModelId(capability, value)
    let extras = CreateLogic.extraConfigOptions(capability, modelId: selectedModel)
    var tabs = [("model", text("model.tab.model"))]
    if !CreateLogic.effortsFor(capability, modelId: selectedModel).isEmpty { tabs.append(("effort", text("model.tab.effort"))) }
    if !capability.modes.isEmpty { tabs.append(("mode", text("model.tab.mode"))) }
    if extras.contains(where: isPermission) { tabs.append(("permission", text("model.tab.permission"))) }
    if extras.contains(where: { !isPermission($0) }) { tabs.append(("more", text("model.tab.more"))) }
    return tabs
  }

  private static func visibleOptions(_ capability: Capability, _ value: ModelChoice, tab: String) -> [ConfigOption] {
    CreateLogic.extraConfigOptions(capability, modelId: CreateLogic.selectedModelId(capability, value)).filter {
      tab == "permission" ? isPermission($0) : !isPermission($0)
    }
  }

  static func sections(_ capability: Capability, _ value: ModelChoice, tab: String) -> [LodyListSection] {
    if tab == "permission" || tab == "more" {
      return visibleOptions(capability, value, tab: tab).map { option in
        let selected = value.configOptionValues?[option.id]
        var rows: [LodyListRow] = [.item(
          configRowId(option.id, defaultId), text("model.useDefault"), image: selected == nil ? "checkmark" : "")]
        if option.type == "boolean" {
          rows.append(.item(option.id, configTitle(option), toggle: (selected ?? option.currentValue) == .bool(true)))
        } else {
          rows += option.options.map { item in
            .item(
              configRowId(option.id, item.id), configValueTitle(option, item.id), subtitle: item.description ?? "",
              image: selected == .string(item.id) ? "checkmark" : "")
          }
        }
        return .group(option.id, header: configTitle(option), footer: option.description ?? "", rows)
      }
    }
    let rows: [(id: String, title: String, subtitle: String, selected: Bool)]
    let selectedModel = CreateLogic.selectedModelId(capability, value)
    let selectedEffort = CreateLogic.selectedEffort(capability, value)
    switch tab {
    case "effort":
      rows = [(defaultId, text("model.useDefault"), "", selectedEffort == nil)]
        + CreateLogic.effortsFor(capability, modelId: selectedModel).map { ($0, $0, "", $0 == selectedEffort) }
    case "mode":
      rows = [(defaultId, text("model.useDefault"), "", value.modeId == nil)]
        + capability.modes.map { ($0.id, $0.name, $0.description ?? "", $0.id == value.modeId) }
    default:
      rows = [(defaultId, text("model.useDefault"), "", selectedModel == nil)]
        + capability.models.map { ($0.id, $0.name, "", $0.id == selectedModel) }
    }
    let footers = ["effort": "model.footer.effort", "mode": "model.footer.mode"]
    return [.group(tab, footer: text(footers[tab] ?? "model.footer.model"), rows.map {
      .item($0.id, $0.title, subtitle: $0.subtitle, image: $0.selected ? "checkmark" : "")
    })]
  }

  static func toggled(_ value: ModelChoice, id: String, on: Bool) -> ModelChoice {
    setConfig(value, id: id, to: .bool(on))
  }

  // Returns nil for a model pick: switching models restores that model's remembered choice.
  static func pressed(_ capability: Capability, _ value: ModelChoice, tab: String, id: String) -> ModelChoice? {
    if tab == "permission" || tab == "more" {
      for option in visibleOptions(capability, value, tab: tab) {
        if id == configRowId(option.id, defaultId) { return setConfig(value, id: option.id, to: nil) }
        if let item = option.options.first(where: { id == configRowId(option.id, $0.id) }) {
          return setConfig(value, id: option.id, to: .string(item.id))
        }
      }
      return value
    }
    let picked = id == defaultId ? nil : id
    var next = value
    switch tab {
    case "effort": next.effort = picked
    case "mode": next.modeId = picked
    default: return nil
    }
    return next
  }

  private static func setConfig(_ value: ModelChoice, id: String, to selected: ConfigValue?) -> ModelChoice {
    var next = value
    var values = value.configOptionValues ?? [:]
    values[id] = selected
    next.configOptionValues = values
    return next
  }
}
