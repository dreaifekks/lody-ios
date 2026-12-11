import LodyCore
import UIKit

/// Native PA Settings sheet (`pa/update-settings` & `pa/switch-host`).
@MainActor
final class PaSettingsSheetController: UITableViewController {
  struct MachineChoice: Equatable {
    let id: String
    let name: String
    let online: Bool
    let eligible: Bool
  }

  private enum Section: Int, CaseIterable {
    case messageStyle
    case hostMachine
    case holdWindow
    case reactionWake
    case legacyBoards
  }

  private static let holdPresetsMs: [Int] = [0, 1000, 1800, 3000, 5000]

  private let workspaceId: String
  private var setting: WorkspaceHebi8PaSetting
  private let machines: [MachineChoice]
  private let service: PaService
  private let onSettingChanged: (WorkspaceHebi8PaSetting) -> Void
  private var busy = false

  init(
    workspaceId: String = "",
    setting: WorkspaceHebi8PaSetting,
    machines: [MachineChoice],
    service: PaService = .live,
    onSettingChanged: @escaping (WorkspaceHebi8PaSetting) -> Void
  ) {
    self.workspaceId = workspaceId
    self.setting = setting
    self.machines = machines
    self.service = service
    self.onSettingChanged = onSettingChanged
    super.init(style: .insetGrouped)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  static func present(
    from presenter: UIViewController,
    workspaceId: String = "",
    setting: WorkspaceHebi8PaSetting,
    catalog: SessionCatalog,
    presence: SettingsMachinePresence,
    service: PaService = .live,
    onSettingChanged: @escaping (WorkspaceHebi8PaSetting) -> Void
  ) {
    let machineIds = Array(Set(catalog.machineNames.keys).union([setting.hostMachineId]).filter { !$0.isEmpty }).sorted {
      (catalog.machineNames[$0] ?? $0).localizedCaseInsensitiveCompare(catalog.machineNames[$1] ?? $1) == .orderedAscending
    }
    let choices = machineIds.map { id in
      MachineChoice(
        id: id,
        name: catalog.machineNames[id] ?? id,
        online: presence.status(of: id) == "online",
        eligible: catalog.isPaHostEligible(id)
      )
    }
    let sheet = PaSettingsSheetController(
      workspaceId: workspaceId,
      setting: setting,
      machines: choices,
      service: service,
      onSettingChanged: onSettingChanged
    )
    let nav = UINavigationController(rootViewController: sheet)
    nav.modalPresentationStyle = .pageSheet
    if let presentation = nav.sheetPresentationController {
      presentation.detents = [.medium(), .large()]
      presentation.prefersGrabberVisible = true
      presentation.selectedDetentIdentifier = .large
    }
    presenter.present(nav, animated: UIView.areAnimationsEnabled)
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    title = String(localized: "pa.settings.title", bundle: .lody)
    view.accessibilityIdentifier = "pa-settings-sheet"
    tableView.register(UITableViewCell.self, forCellReuseIdentifier: "settingCell")
    navigationItem.leftBarButtonItem = UIBarButtonItem(
      barButtonSystemItem: .close,
      target: self,
      action: #selector(closeSheet)
    )
  }

  @objc private func closeSheet() {
    dismiss(animated: true)
  }

  private func updateRightIndicator() {
    if busy {
      let spinner = UIActivityIndicatorView(style: .medium)
      spinner.startAnimating()
      navigationItem.rightBarButtonItem = UIBarButtonItem(customView: spinner)
    } else {
      navigationItem.rightBarButtonItem = nil
    }
  }

  private func applyPatch(
    _ patch: RuntimeContract.PaSettingsPatch,
    localStyle: PaMessageStyleOption? = nil
  ) {
    guard !busy else { return }
    if let localStyle {
      PaLocalStylePreference.save(localStyle, for: workspaceId)
      setting.messageStyle = localStyle
      setting.messageStyleExplicit = true
      onSettingChanged(setting)
      tableView.reloadData()
    }
    busy = true
    updateRightIndicator()
    Task { @MainActor [weak self] in
      guard let self else { return }
      defer {
        self.busy = false
        self.updateRightIndicator()
      }
      do {
        let result = try await self.service.updateSettings(patch)
        self.setting = Self.convert(result.setting)
        self.onSettingChanged(self.setting)
        self.tableView.reloadData()
      } catch {
        guard localStyle == nil else { return }
        LodyToastOverlay.shared.show(
          message: String(localized: "pa.settings.saveFailed", bundle: .lody),
          kind: .error
        )
      }
    }
  }

  private func switchHost(to machineId: String) {
    guard !busy, machineId != setting.hostMachineId else { return }
    busy = true
    updateRightIndicator()
    Task { @MainActor [weak self] in
      guard let self else { return }
      defer {
        self.busy = false
        self.updateRightIndicator()
      }
      do {
        let result = try await self.service.switchHost(.init(targetMachineId: machineId))
        self.setting = Self.convert(result.setting)
        self.onSettingChanged(self.setting)
        self.tableView.reloadData()
        LodyToastOverlay.shared.show(
          message: String(localized: "pa.settings.hostSwitched", bundle: .lody),
          kind: .neutral
        )
      } catch {
        LodyToastOverlay.shared.show(
          message: String(localized: "pa.settings.hostSwitchFailed", bundle: .lody),
          kind: .error
        )
      }
    }
  }

  static func convert(_ wire: RuntimeContract.PaSetting) -> WorkspaceHebi8PaSetting {
    WorkspaceHebi8PaSetting(
      v: wire.v,
      paSessionId: wire.paSessionId,
      hostMachineId: wire.hostMachineId,
      legacyBoardsMode: PaLegacyBoardsModeOption(rawValue: wire.legacyBoardsMode.rawValue) ?? .readonly,
      holdMs: wire.holdMs,
      messageStyle: PaMessageStyleOption(rawValue: wire.messageStyle.rawValue) ?? .telegram,
      messageStyleExplicit: wire.messageStyleExplicit,
      displayName: wire.displayName,
      avatar: wire.avatar,
      quickReactions: wire.quickReactions,
      reactionWakeMode: PaReactionWakeModeOption(rawValue: wire.reactionWakeMode.rawValue) ?? .confirmOnly,
      attentionPromptScope: wire.attentionPromptScope.rawValue
    )
  }

  // MARK: - UITableViewDataSource & Delegate

  override func numberOfSections(in tableView: UITableView) -> Int {
    Section.allCases.count
  }

  override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
    guard let s = Section(rawValue: section) else { return nil }
    switch s {
    case .messageStyle: return String(localized: "pa.settings.section.style", bundle: .lody)
    case .hostMachine: return String(localized: "pa.settings.section.host", bundle: .lody)
    case .holdWindow: return String(localized: "pa.settings.section.holdMs", bundle: .lody)
    case .reactionWake: return String(localized: "pa.settings.section.reactionWake", bundle: .lody)
    case .legacyBoards: return String(localized: "pa.settings.section.legacyBoards", bundle: .lody)
    }
  }

  override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
    guard let s = Section(rawValue: section) else { return 0 }
    switch s {
    case .messageStyle: return 2
    case .hostMachine: return max(1, machines.count)
    case .holdWindow: return Self.holdPresetsMs.count
    case .reactionWake: return 3
    case .legacyBoards: return 3
    }
  }

  override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
    let cell = tableView.dequeueReusableCell(withIdentifier: "settingCell", for: indexPath)
    var config = cell.defaultContentConfiguration()
    cell.accessoryType = .none
    cell.selectionStyle = .default

    guard let s = Section(rawValue: indexPath.section) else { return cell }
    switch s {
    case .messageStyle:
      let isTelegram = indexPath.row == 0
      config.text = String(
        localized: String.LocalizationValue(isTelegram ? "pa.settings.style.telegram" : "pa.settings.style.lody"),
        bundle: .lody
      )
      let currentIsTelegram = PaLocalStylePreference.resolve(
        workspaceId: workspaceId,
        setting: setting
      ) == .telegram
      cell.accessoryType = (isTelegram == currentIsTelegram) ? .checkmark : .none
      cell.accessibilityIdentifier = isTelegram ? "pa-style-telegram" : "pa-style-lody"

    case .hostMachine:
      if machines.isEmpty {
        config.text = String(localized: "pa.settings.host.empty", bundle: .lody)
        config.textProperties.color = .secondaryLabel
        cell.selectionStyle = .none
      } else {
        let machine = machines[indexPath.row]
        config.text = machine.name
        config.textProperties.color = machine.eligible ? .label : .tertiaryLabel
        config.image = UIImage(systemName: "circle.fill")
        config.imageProperties.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 9, weight: .bold)
        if !machine.eligible {
          config.imageProperties.tintColor = .quaternaryLabel
          config.secondaryText = String(localized: "pa.settings.host.hubOnly", bundle: .lody)
          config.secondaryTextProperties.color = .tertiaryLabel
          cell.selectionStyle = .none
        } else {
          config.imageProperties.tintColor = machine.online ? .systemGreen : .systemGray3
          config.secondaryText = String(
            localized: String.LocalizationValue(machine.online ? "pa.settings.host.online" : "pa.settings.host.offline"),
            bundle: .lody
          )
          config.secondaryTextProperties.color = .secondaryLabel
          cell.selectionStyle = machine.online ? .default : .none
        }
        cell.accessoryType = machine.id == setting.hostMachineId ? .checkmark : .none
        cell.accessibilityIdentifier = "pa-host:" + machine.id
      }

    case .holdWindow:
      let ms = Self.holdPresetsMs[indexPath.row]
      if ms == 0 {
        config.text = String(localized: "pa.settings.hold.off", bundle: .lody)
      } else {
        let seconds = String(format: "%.1f", Double(ms) / 1000.0)
        config.text = String.localizedStringWithFormat(
          String(localized: "pa.settings.hold.seconds", bundle: .lody),
          seconds
        )
      }
      cell.accessoryType = setting.holdMs == ms ? .checkmark : .none

    case .reactionWake:
      let modes: [(PaReactionWakeModeOption, String)] = [
        (.confirmOnly, "pa.settings.reactionWake.confirmOnly"),
        (.silent, "pa.settings.reactionWake.silent"),
        (.always, "pa.settings.reactionWake.always"),
      ]
      let item = modes[indexPath.row]
      config.text = String(localized: String.LocalizationValue(item.1), bundle: .lody)
      cell.accessoryType = setting.reactionWakeMode == item.0 ? .checkmark : .none

    case .legacyBoards:
      let modes: [(PaLegacyBoardsModeOption, String)] = [
        (.readonly, "pa.settings.legacyBoards.readonly"),
        (.hidden, "pa.settings.legacyBoards.hidden"),
        (.active, "pa.settings.legacyBoards.active"),
      ]
      let item = modes[indexPath.row]
      config.text = String(localized: String.LocalizationValue(item.1), bundle: .lody)
      cell.accessoryType = setting.legacyBoardsMode == item.0 ? .checkmark : .none
    }

    cell.contentConfiguration = config
    return cell
  }

  override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
    tableView.deselectRow(at: indexPath, animated: true)
    guard !busy, let s = Section(rawValue: indexPath.section) else { return }
    switch s {
    case .messageStyle:
      let nextOption: PaMessageStyleOption = indexPath.row == 0 ? .telegram : .lody
      let next: RuntimeContract.PaMessageStyle = nextOption == .telegram ? .telegram : .lody
      applyPatch(.init(messageStyle: next), localStyle: nextOption)
    case .hostMachine:
      guard indexPath.row < machines.count else { return }
      let choice = machines[indexPath.row]
      guard choice.eligible && choice.online else { return }
      switchHost(to: choice.id)
    case .holdWindow:
      let ms = Self.holdPresetsMs[indexPath.row]
      applyPatch(.init(holdMs: ms))
    case .reactionWake:
      let values: [RuntimeContract.PaReactionWakeMode] = [.confirmOnly, .silent, .always]
      applyPatch(.init(reactionWakeMode: values[indexPath.row]))
    case .legacyBoards:
      let values: [RuntimeContract.PaLegacyBoardsMode] = [.readonly, .hidden, .active]
      applyPatch(.init(legacyBoardsMode: values[indexPath.row]))
    }
  }
}
