import LodyCore
import LodyDesignSystem
import SwiftUI
import UIKit

@MainActor
final class CreateSessionController: UIViewController, UIGestureRecognizerDelegate {
  var form = CreateSessionForm() {
    didSet {
      let limit = form.workspaceId.hasPrefix("lw_") ? 8 : 16
      composer.attachmentLimit = { limit }
      #if LODY_SHARE_EXTENSION
      let scope = form.userId + ":" + form.workspaceId
      composer.attachmentImportIdentity = { scope }
      #endif
    }
  }
  var loadCachedOptions: (() async -> CreationOptions?)?
  var loadOptions: (() async throws -> CreationOptions)?
  var loadCachedRoles: (() async -> [RuntimeContract.AgentRoleItem]?)?
  /// The workspace's Agent Roles; the run config shows no Role row until they are listed.
  var loadRoles: (() async throws -> [RuntimeContract.AgentRoleItem])?
  var loadMcpCatalog: (() async throws -> RuntimeContract.McpCatalogResult)?
  var loadProjectGroups: (() async throws -> [RuntimeContract.ProjectGroupItem])?
  private var groupsTask: Task<Void, Never>?
  private(set) var rolesTask: Task<Void, Never>?
  private(set) var rolesLoaded = false
  private(set) var mcpTask: Task<Void, Never>?
  private(set) var mcpLoaded = false
  var loadRepositories: (() async throws -> [CreateProject])?
  var loadCachedBranches: ((_ repo: String) async -> CreateBranches?)?
  var loadBranches: ((_ repo: String, _ page: Int) async throws -> CreateBranches)?
  var onBranches: ((String, CreateBranches) -> Void)?
  private var branchTask: Task<Void, Never>?
  private weak var branchPicker: CreateBranchController?
  var browseProject: (() async -> CreateProject?)?
  var onPrefs: ((CreatePrefs) -> Void)?
  var onSelection: ((CreateSessionForm) -> Void)?
  var onSubmit: ((CreateSessionDraft?, [String: Any]) -> Void)?
  var onCancel: (() -> Void)?
  var showMessage: ((String, LodyToastKind) -> Void)?
  var restoreDraft: ((Int) -> Void)?
  var presentSheet: ((UIViewController, Bool) -> Void)?
  var onBeforeRetry: (() -> Void)?
  var retryDelays: [Duration] = [.seconds(1), .seconds(2), .seconds(4), .seconds(8)]
  private(set) var sending = false
  /// Pushed full screen: lead with a back button instead of the sheet's close button.
  var pushed = false
  /// A host's own name for the page (Today's Convert to Task) in place of New session.
  var headerTitle: String?
  /// Where the page was opened from, shown under the title.
  var headerSubtitle: String?
  /// A row pinned under the navigation bar, above the computer and project lines.
  var topAccessory: UIView?
  private var restoreToken = 0

  let composer: ChatComposerView
  private let host: UIView
  /// Computer / project / worktree-or-branch cards with inline lists (SwiftUI), and the
  /// composer chip's run-config sheet, both driven by one state object.
  private let panelState = CreatePanelState()
  private lazy var context = UIHostingController(rootView: CreateContextPanel(state: panelState))
  private(set) weak var runConfigSheet: CreateRunConfigSheetController?
  private let signedOutLabel = UILabel()
  private lazy var hostHeight = host.heightAnchor.constraint(equalToConstant: 64)
  private lazy var contextBottom = context.view.bottomAnchor.constraint(equalTo: host.bottomAnchor, constant: -64)
  private var collapsedContextHeight: CGFloat = 0
  private var optionsTask: Task<Void, Never>?
  private var optionsLoadGeneration = 0
  private var optionsRetryTask: Task<Void, Never>?
  private var optionsRetryAttempt = 0
  private var composingConstraints: [NSLayoutConstraint] = []
  private var searchingConstraints: [NSLayoutConstraint] = []
#if !LODY_SHARE_EXTENSION
  private var catalogObserver: NSObjectProtocol?
#endif
  isolated deinit {
    branchTask?.cancel()
    optionsTask?.cancel()
    optionsRetryTask?.cancel()
    rolesTask?.cancel()
    mcpTask?.cancel()
    groupsTask?.cancel()
#if !LODY_SHARE_EXTENSION
    if let catalogObserver { NotificationCenter.default.removeObserver(catalogObserver) }
#endif
  }

  init(composer: ChatComposerView, host: UIView) {
    self.composer = composer
    self.host = host
    super.init(nibName: nil, bundle: nil)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func viewDidLoad() {
    super.viewDidLoad()
    let pageTitle = headerTitle ?? String(localized: "create.title", bundle: .lody)
    title = pageTitle
    if let headerSubtitle {
      if #available(iOS 26.0, *) { navigationItem.subtitle = headerSubtitle } else { navigationItem.prompt = headerSubtitle }
    }
    navigationItem.backButtonDisplayMode = .minimal
    let close = UIButton(type: .close)
    close.accessibilityLabel = String.localizedStringWithFormat(String(localized: "accessibility.closeSheet", bundle: .lody), pageTitle)
    close.addAction(UIAction { [weak self] _ in self?.onCancel?() }, for: .primaryActionTriggered)
    close.frame = CGRect(x: 0, y: 0, width: 30, height: 30)
    if pushed {
      let back = UIBarButtonItem(image: UIImage(systemName: "chevron.backward"), primaryAction: UIAction { [weak self] _ in self?.onCancel?() })
      back.accessibilityLabel = String(localized: "common.back", bundle: .lody)
      navigationItem.leftBarButtonItem = back
    } else {
      navigationItem.rightBarButtonItem = UIBarButtonItem(customView: close)
    }

    view.backgroundColor = LodyUIColor.bgBase
    let dismissKeyboard = UITapGestureRecognizer(target: self, action: #selector(dismissKeyboard))
    dismissKeyboard.cancelsTouchesInView = false
    dismissKeyboard.delegate = self
    view.addGestureRecognizer(dismissKeyboard)
    panelState.onPick = { [weak self] id, option in self?.optionPicked(id, option) }
    panelState.onWorktree = { [weak self] on in
      guard let self, !self.sending else { return }
      self.form.current.worktree = on
      self.changed(prefs: false)
    }
    panelState.onCollapsedHeight = { [weak self] height in
      guard let self, abs(self.collapsedContextHeight - height) > 0.5 else { return }
      self.collapsedContextHeight = height
      self.updateComposerReservedHeight()
    }
    panelState.onOpenChange = { [weak self] _ in
      self?.updateComposerReservedHeight()
    }
    composer.onRunConfig = { [weak self] in self?.presentRunConfig() }
    composer.onMcpSelectionChange = { [weak self] ids in
      guard let self, !self.sending else { return }
      self.form.setSelectedMcpIds(ids)
      self.renderComposer()
    }
    composer.onBeginEditing = { [weak self] in
      guard let self else { return }
      if self.panelState.open != nil { self.panelState.open = nil }
      self.updateComposerReservedHeight()
    }
    composer.cardStyle = true
    addChild(context)
    context.view.backgroundColor = .clear
    context.view.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(context.view)
    context.didMove(toParent: self)
    signedOutLabel.text = String(localized: "native.share.signIn", bundle: .lody)
    signedOutLabel.font = LodyTextStyle.body.uiFont
    signedOutLabel.adjustsFontForContentSizeCategory = true
    signedOutLabel.textColor = LodyUIColor.textSecondary
    signedOutLabel.textAlignment = .center
    signedOutLabel.numberOfLines = 0
    signedOutLabel.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(signedOutLabel)

    host.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(host)
    let keyboard = host.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor, constant: -LodySpacing.sm)
    keyboard.priority = .defaultHigh
    composingConstraints = [keyboard, contextBottom]
    let searchBottom = context.view.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor, constant: -LodySpacing.sm)
    searchBottom.priority = .defaultHigh
    searchingConstraints = [
      host.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -LodySpacing.sm),
      searchBottom,
      context.view.bottomAnchor.constraint(lessThanOrEqualTo: host.topAnchor),
    ]
    NotificationCenter.default.addObserver(self, selector: #selector(searchFocusChanged(_:)), name: UITextField.textDidBeginEditingNotification, object: nil)
    NotificationCenter.default.addObserver(self, selector: #selector(searchFocusChanged(_:)), name: UITextField.textDidEndEditingNotification, object: nil)
    NSLayoutConstraint.activate([
      host.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      host.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      host.bottomAnchor.constraint(lessThanOrEqualTo: view.bottomAnchor, constant: -16),
      hostHeight,
      // The context fills the space above the composer, bottom-aligned within thumb reach, and
      // rides up with inline typing; dragging the grabber lets the composer glide directly over it.
      context.view.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
      context.view.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
      signedOutLabel.centerYAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerYAnchor),
      signedOutLabel.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: LodyLayout.screenPaddingX * 2),
      signedOutLabel.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -LodyLayout.screenPaddingX * 2),
    ])
    if let topAccessory {
      topAccessory.translatesAutoresizingMaskIntoConstraints = false
      view.addSubview(topAccessory)
      NSLayoutConstraint.activate([
        topAccessory.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
        topAccessory.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: LodyLayout.screenPaddingX),
        topAccessory.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -LodyLayout.screenPaddingX),
        context.view.topAnchor.constraint(equalTo: topAccessory.bottomAnchor),
      ])
    } else {
      context.view.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor).isActive = true
    }
    NSLayoutConstraint.activate(composingConstraints)
    composer.fullScreenContainer = view
    composer.allowsFullScreen = true
    composer.setInputIdentifier("create-session-input")
    composer.setComposerState(CreateJSON.encode(["placeholder": String(localized: "create.composer.placeholder", bundle: .lody)]))
#if !LODY_SHARE_EXTENSION
    // Subscription windows arrive with the catalog's machine meta; follow it while the page is open.
    catalogObserver = NotificationCenter.default.addObserver(forName: .lodyCatalogDidChange, object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { self?.renderComposer() }
    }
#endif
    render()
    // One workspace-wide snapshot; cached options render before the complete runtime response.
    load()
    fetchBranches()
    loadAgentRoles()
    loadMcp()
    loadGroups()
  }

  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    if form.current.failed && optionsTask == nil {
      onBeforeRetry?()
      load(background: true)
      if !rolesLoaded { loadAgentRoles() }
      if !mcpLoaded { loadMcp() }
    }
  }

  override func viewDidLayoutSubviews() {
    super.viewDidLayoutSubviews()
    composer.fitPageRoom()
  }

  @objc private func searchFocusChanged(_ notification: Notification) {
    guard let field = notification.object as? UITextField, field.isDescendant(of: context.view) else { return }
    let searching = notification.name == UITextField.textDidBeginEditingNotification
    NSLayoutConstraint.deactivate(searching ? composingConstraints : searchingConstraints)
    NSLayoutConstraint.activate(searching ? searchingConstraints : composingConstraints)
    view.setNeedsLayout()
  }

  @objc private func dismissKeyboard() { view.endEditing(true) }

  func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
    guard !composer.isFullScreenActive else { return false }
    guard let target = touch.view, !target.isDescendant(of: host) else { return false }
    // Search fields in expanded pickers must still be able to take focus.
    var ancestor: UIView? = target
    while let current = ancestor {
      if current is UITextInput { return false }
      ancestor = current.superview
    }
    return true
  }

  func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool { true }

  private func updateComposerReservedHeight() {
    guard isViewLoaded else { return }
    if panelState.open != nil {
      composer.inlineTopReservedHeight = nil
    } else if collapsedContextHeight > 0 {
      // Inline typing stops below the accessory row as well as the collapsed context lines.
      let accessory = topAccessory?.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize).height ?? 0
      composer.inlineTopReservedHeight = collapsedContextHeight + accessory
    } else {
      composer.inlineTopReservedHeight = nil
    }
  }

  func setComposerHeight(_ height: CGFloat) {
    let inline = composer.inlineTotalHeight > 0 ? min(height, composer.inlineTotalHeight) : height
    let hostChanged = hostHeight.constant != height
    let contextChanged = contextBottom.constant != -inline
    guard hostChanged || contextChanged else { return }
    hostHeight.constant = height
    contextBottom.constant = -inline
    viewIfLoaded?.setNeedsLayout()
  }

  func render() {
    guard isViewLoaded else { return }
    let signedOut = form.signedOut
    signedOutLabel.isHidden = !signedOut
    context.view.isHidden = signedOut
    topAccessory?.isHidden = signedOut
    if !signedOut {
      let panel = CreateSessionContext.panel(form)
      if panelState.panel != panel { panelState.panel = panel }
      if let open = panelState.open {
        let pickers = panel.cards + (panel.branch.map { [$0] } ?? [])
        if !pickers.contains(where: { $0.id == open && !$0.options.isEmpty }) {
          panelState.open = nil
        }
      }
      let rows = CreateSessionContext.runConfig(form)
      let recents = CreateSessionContext.recents(form)
      if panelState.runConfig != rows { panelState.runConfig = rows }
      if panelState.recents != recents { panelState.recents = recents }
      if rows.isEmpty {
        dismissRunConfigSheet()
      } else if let sheet = runConfigSheet, !sheet.isDismissPending {
        if sheet.state.runConfig != rows { sheet.state.runConfig = rows }
        if sheet.state.recents != recents { sheet.state.recents = recents }
        if let open = sheet.state.openInSheet,
           !rows.contains(where: { $0.id == open && !$0.options.isEmpty }) {
          sheet.state.openInSheet = nil
        }
      }
    } else {
      if panelState.open != nil { panelState.open = nil }
      if !panelState.runConfig.isEmpty { panelState.runConfig = [] }
      if !panelState.recents.isEmpty { panelState.recents = [] }
      dismissRunConfigSheet()
    }
    renderComposer()
  }

  private func dismissRunConfigSheet(animated: Bool = UIView.areAnimationsEnabled) {
    guard let sheet = runConfigSheet else { return }
    runConfigSheet = nil
    sheet.dismissCleanly(animated: animated)
  }

  /// Web's run-config sheet from the composer chip: Agent (when there is a choice), Model,
  /// Reasoning and Mode rows that expand in place, then the Plan and Fast switches when offered.
  private func presentRunConfig() {
    let rows = CreateSessionContext.runConfig(form)
    guard !sending, !form.signedOut, presentedViewController == nil,
          runConfigSheet?.isActive != true, !rows.isEmpty else { return }
    view.endEditing(true)
    let state = CreatePanelState()
    state.runConfig = rows
    state.recents = CreateSessionContext.recents(form)
    state.onPick = { [weak self] id, option in self?.optionPicked(id, option) }
    let sheet = CreateRunConfigSheetController(state: state)
    sheet.view.accessibilityIdentifier = "create-run-config"
    runConfigSheet = sheet
    if let presentSheet {
      presentSheet(sheet, UIView.areAnimationsEnabled)
    } else {
      present(sheet, animated: UIView.areAnimationsEnabled)
    }
  }

  /// A choice in the context panel or the run-config sheet.
  private func optionPicked(_ id: String, _ option: String) {
    guard !sending else { return render() }
    switch (id, option) {
    case ("project", CreateSessionContext.chatOption):
      guard !form.current.chat else { return }
      form.selectProject(nil)
      branchTask?.cancel()
      branchPicker = nil
      changed()
    case ("project", CreateSessionContext.moreOption):
      pickProject()
    case ("branch", CreateSessionContext.loadMoreOption):
      fetchBranches()
    case ("branch", _):
      let branch = option.hasPrefix(CreateSessionContext.typedBranchPrefix)
        ? String(option.dropFirst(CreateSessionContext.typedBranchPrefix.count))
        : option
      guard form.selectBranch(branch) else { return }
      changed()
    case ("model", _):
      composerOptionChanged(["modelId": option, "effort": form.current.choice.effort ?? ""])
    case ("effort", _):
      composerOptionChanged(["modelId": form.current.choice.modelId ?? "", "effort": option])
    case ("permission", _):
      composerOptionChanged(["permissionId": option])
    case ("fast", _):
      composerOptionChanged(["fast": option == CreateSessionContext.toggleOn])
    case ("plan", _):
      form.updateChoice(CreateLogic.withPlanMode(form.current.capability, form.current.choice, enabled: option == CreateSessionContext.toggleOn))
      changed()
    case ("project", _):
      guard let project = form.projects.first(where: { $0.id == option }) else { return pickProject() }
      apply(project)
    case ("machine", _):
      pickMachine(option)
    case ("agent", _):
      form.selectAgent(option)
      changed()
    case ("role", _):
      form.selectRole(option == CreateSessionContext.roleNoneOption ? nil : option)
      changed()
    case (CreateSessionContext.recentRow, _):
      form.selectRecent(option)
      changed()
      // A recent entry is a terminal "run it like this" choice (web closes its menu).
      dismissRunConfigSheet()
    default:
      break
    }
  }

  private func renderComposer() {
    let page = form.current
    let capability = page.capability
    let fast = CreateLogic.fastMode(capability, page.choice)
    let chosenModel = CreateLogic.chosenModelId(capability, page.choice)
    let chosenEffort = CreateLogic.chosenEffort(capability, page.choice)
    var options: [String: Any] = [
      "modelId": chosenModel ?? "", "effort": chosenEffort ?? "",
      "displayModelId": CreateLogic.resolvedModelId(capability, page.choice) ?? "",
      "displayEffort": CreateLogic.resolvedEffort(capability, page.choice) ?? "",
      "models": (capability?.models ?? []).map { ["id": $0.id, "title": $0.name] },
      "efforts": CreateLogic.effortsFor(capability, modelId: chosenModel).map { ["id": $0, "title": $0] },
    ]
    if let permission = CreateLogic.permissionMode(capability, page.choice) {
      options["permissionId"] = permission.value ?? ""
      options["permissions"] = permission.options.map { ["id": $0.id, "title": $0.name, "description": $0.description ?? ""] }
    }
    if let fast { options["fast"] = fast.enabled }
    if let agent = page.agent { options["agentName"] = agent.name }
    if let asset = LodyAgentIcon.asset(cliType: page.agent?.cliType, agentType: page.agent?.agentType) { options["agentAsset"] = asset }
    if let role = form.activeRole {
      options["roleEmoji"] = role.glyph
      options["roleName"] = role.role.name
    }
    composer.setComposerOptions(Self.json(options))
    if let catalog = form.mcpCatalog, !catalog.servers.isEmpty {
      composer.mcpState = ChatComposerMcpState(
        servers: catalog.servers,
        selectedIds: form.selectedMcpIds,
        existingSession: false,
        disabled: sending
      )
    } else {
      composer.mcpState = nil
    }
    var state: [String: Any] = [
      "editable": true, "canSend": form.canSend, "sending": sending, "notice": form.notice,
      "reconnect": false, "placeholder": placeholder,
    ]
#if !LODY_SHARE_EXTENSION
    if let usage = usage { state["usage"] = usage }
#endif
    composer.setComposerState(Self.json(state))
  }

#if !LODY_SHARE_EXTENSION
  /// Web's landing composer: the selected agent's subscription windows beside Send, resolved
  /// against the exact computer, agent config and model (no context occupancy before a turn).
  private var usage: [String: Any]? {
    let page = form.current
    guard let agent = page.agent,
          let quota = SessionUsageSelection.quota(RemoteSettingsContext.current().agentUsage[agent.machineId],
                                                  configId: agent.id, provider: agent.agentType, model: page.choice.modelId)
    else { return nil }
    let model = page.choice.modelId
    var usage = ChatSessionUsage()
    usage.quota = .init(name: quota.name, windows: quota.windows.map {
      .init(label: $0.label, usedPercent: $0.usedPercent, duration: $0.duration, resetsAt: $0.resetsAt)
    })
    usage.quotaEligible = true
    usage.modelId = model
    usage.modelLabel = page.capability?.models.first { $0.id == model }?.name ?? model
    guard usage.visible, let data = try? JSONEncoder().encode(usage) else { return nil }
    return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
  }
#endif

  /// Web's landing prompt: "Work with <assistant>" once one is chosen — the Agent Role when one is.
  private var placeholder: String {
    guard let agent = form.current.agent else { return String(localized: "create.composer.placeholder", bundle: .lody) }
    let name = form.activeRole?.role.name ?? agent.name
    return String.localizedStringWithFormat(String(localized: "create.composer.placeholderAgent", bundle: .lody), name)
  }

  private static func json(_ value: [String: Any]) -> String {
    guard let data = try? JSONSerialization.data(withJSONObject: value) else { return "{}" }
    return String(decoding: data, as: UTF8.self)
  }

  private func changed(prefs: Bool = true) {
    render()
    if prefs, let value = form.prefs { onPrefs?(value) }
    onSelection?(form)
  }

  /// The last options read failed or presence was unknown; auto-retry and host events recover it.
  var optionsFailed: Bool { form.current.failed }

  func load(background: Bool = false, resetRetry: Bool = true) {
    guard !sending else { return }
    optionsRetryTask?.cancel()
    optionsRetryTask = nil
    if resetRetry { optionsRetryAttempt = 0 }
    if !background {
      form.current.loading = true
      form.current.failed = false
      render()
    }
    optionsTask?.cancel()
    optionsLoadGeneration += 1
    let generation = optionsLoadGeneration
    optionsTask = Task { [weak self] in
      defer {
        if let self, self.optionsLoadGeneration == generation {
          self.optionsTask = nil
        }
      }
      do {
        if let self, self.form.current.options == nil, let cached = await self.loadCachedOptions?() {
          guard !Task.isCancelled else { return }
          self.form.applyCachedOptions(cached)
          self.changed(prefs: false)
        }
        guard let options = try await self?.loadOptions?() else { return }
        guard let self, !Task.isCancelled else { return }
        if options.availability == "unknown" {
          self.form.failOptions()
          self.changed(prefs: false)
          self.scheduleOptionsRetry()
          return
        }
        self.optionsRetryAttempt = 0
        self.form.applyOptions(options)
        self.changed(prefs: false)
      } catch is CancellationError {
        return
      } catch {
        guard let self, !Task.isCancelled else { return }
        self.form.failOptions()
        self.changed(prefs: false)
        self.scheduleOptionsRetry()
      }
    }
  }

  private func scheduleOptionsRetry() {
    guard !sending, !form.signedOut, !form.deferUnresolved, loadOptions != nil,
          optionsRetryAttempt < retryDelays.count else { return }
    let delay = retryDelays[optionsRetryAttempt]
    optionsRetryAttempt += 1
    optionsRetryTask?.cancel()
    optionsRetryTask = Task { [weak self] in
      do { try await Task.sleep(for: delay) } catch { return }
      guard let self, !Task.isCancelled, !self.sending, self.isViewLoaded, self.view.window != nil else { return }
      self.onBeforeRetry?()
      self.load(background: true, resetRetry: false)
      if !self.rolesLoaded { self.loadAgentRoles() }
      if !self.mcpLoaded { self.loadMcp() }
    }
  }

  /// Multi-repository projects are read once per page; a failure simply leaves them out.
  private func loadGroups() {
    groupsTask?.cancel()
    groupsTask = Task { [weak self] in
      guard let groups = try? await self?.loadProjectGroups?(), let self, !Task.isCancelled else { return }
      self.form.applyGroups(groups)
      self.render()
    }
  }

  /// Restores cached Roles for immediate display, then reads live Roles; a failure retains any
  /// cached list and remains retryable when the runtime catches up or emits `agentRolesChanged`.
  func loadAgentRoles() {
    guard !sending else { return }
    rolesTask?.cancel()
    rolesTask = Task { [weak self] in
      if let self, self.form.roles == nil, let cached = await self.loadCachedRoles?() {
        guard !Task.isCancelled else { return }
        if self.form.roles == nil {
          self.form.roles = cached
          self.render()
        }
      }
      guard let roles = try? await self?.loadRoles?(), let self, !Task.isCancelled else { return }
      self.rolesLoaded = true
      self.form.roles = roles
      self.render()
    }
  }

  /// Reads the workspace's MCP server catalog and project defaults; a failure keeps the last list.
  func loadMcp() {
    guard !sending, let loadMcpCatalog else { return }
    mcpTask?.cancel()
    mcpTask = Task { [weak self] in
      guard let catalog = try? await loadMcpCatalog(), let self, !Task.isCancelled else { return }
      self.mcpLoaded = true
      self.form.mcpCatalog = catalog
      self.renderComposer()
    }
  }

  private func push(_ controller: UIViewController) {
    navigationController?.pushViewController(controller, animated: true)
  }

  private func pickProject() {
    let machine = form.current.machine
    let machineId = machine?.id ?? form.current.machineId
    let picker = CreateProjectPickerController(
      projects: form.availableProjects, machineNames: form.machineNames, selectedId: form.current.projectId,
      machineName: form.machineNames[machineId] ?? machine?.name,
      loadRepositories: loadRepositories, browse: browseProject)
    picker.onPick = { [weak self, weak picker] project in
      guard let self else { return }
      picker?.navigationController?.popViewController(animated: true)
      self.apply(project)
    }
    push(picker)
  }

  private func apply(_ project: CreateProject) {
    let changedProject = project.id != form.current.projectId
    form.selectProject(project)
    if changedProject {
      branchTask?.cancel()
      branchPicker = nil
      fetchBranches()
    }
    changed(prefs: false)
  }

  /// A local project belongs to one computer: picking another moves to that computer's most
  /// recent project, or to a chat there when it has none. Chats and GitHub projects just switch.
  private func pickMachine(_ id: String) {
    let page = form.current
    guard page.local, let current = form.projects.first(where: { $0.id == page.projectId }), current.machineId != id else {
      form.selectMachine(id)
      return changed()
    }
    if let next = form.projects.first(where: { $0.machineId == id && !CreateProjectPicker.isGithub($0.id) }) {
      apply(next)
    } else {
      form.selectProject(nil)
      form.selectMachine(id)
      branchTask?.cancel()
      branchPicker = nil
      changed()
    }
  }

  private func pickMachine() {
    let page = form.current
    push(CreateChoiceController(
      title: String(localized: "create.row.selectMachine", bundle: .lody), header: String(localized: "create.label.machine", bundle: .lody),
      placeholder: String(localized: "create.picker.machine.placeholder", bundle: .lody),
      options: page.machines.map { ($0.id, $0.name, "") }, selected: page.machine?.id
    ) { [weak self] id in
      self?.form.selectMachine(id)
      self?.changed()
    })
  }

  private func pickAgent() {
    let page = form.current
    push(CreateChoiceController(
      title: String(localized: "create.row.selectAgent", bundle: .lody), header: String(localized: "create.label.agent", bundle: .lody),
      placeholder: String(localized: "create.picker.agent.placeholder", bundle: .lody),
      options: page.agents.map { ($0.key, $0.name, $0.machineName) }, selected: page.agentKey,
      marks: Dictionary(page.agents.map { ($0.key, LodyAgentIcon.mark(cliType: $0.cliType, agentType: $0.agentType)) }, uniquingKeysWith: { first, _ in first })
    ) { [weak self] key in
      self?.form.selectAgent(key)
      self?.changed()
    })
  }

  private func pickModel() {
    let page = form.current
    guard let capability = page.capability else { return }
    let title = CreateModelOptions.hasTabs(capability)
      ? (page.agent?.name ?? String(localized: "model.title", bundle: .lody))
      : String(localized: "create.row.selectModel", bundle: .lody)
    let controller = CreateModelController(capability: capability, choice: page.choice)
    controller.title = title
    controller.choiceForModel = { [weak self] modelId in
      guard let self else { return ModelChoice(modelId: modelId) }
      return CreateLogic.rememberedModelChoice(
        self.form.prefs, agentKey: self.form.current.agentKey, capability: capability, modelId: modelId)
    }
    controller.onChange = { [weak self] choice in
      self?.form.updateChoice(choice)
      self?.changed()
    }
    push(controller)
  }

  func fetchBranches() {
    guard form.current.github, !form.current.branchesLoading, let loadBranches else { return }
    if !form.current.branchesStale && form.current.branches != nil && (form.current.branches?.nextPage == nil || form.deferUnresolved) { return }
    let projectId = form.current.projectId
    let repo = String(projectId.dropFirst(7))
    let page = form.current.branchesStale ? 1 : (form.current.branches?.nextPage ?? 1)
    form.current.branchesLoading = true
    form.current.branchesFailed = false
    render()
    updateBranchPicker()
    branchTask?.cancel()
    branchTask = Task { [weak self] in
      if page == 1, let cached = await self?.loadCachedBranches?(repo) {
        guard let self, !Task.isCancelled, self.form.current.projectId == projectId else { return }
        self.form.applyCachedBranches(cached)
        self.form.current.branchesLoading = true
        self.changed(prefs: false)
        self.updateBranchPicker()
      }
      do {
        let value = try await loadBranches(repo, page)
        guard let self, !Task.isCancelled, self.form.current.projectId == projectId else { return }
        self.form.applyBranches(value, replacing: page == 1)
        if let branches = self.form.current.branches { self.onBranches?(repo, branches) }
      } catch {
        guard let self, !Task.isCancelled, self.form.current.projectId == projectId else { return }
        self.form.current.branchesLoading = false
        self.form.current.branchesFailed = true
      }
      self?.changed(prefs: false)
      self?.updateBranchPicker()
    }
  }

  private func updateBranchPicker() {
    branchPicker?.update(form.current, cachedOnly: form.deferUnresolved)
  }

  private func pickBranch() {
    let projectId = form.current.projectId
    let picker = CreateBranchController(repo: String(projectId.dropFirst(7)))
    picker.onMore = { [weak self] in self?.fetchBranches() }
    picker.typed = { [weak self] query in
      guard let self, self.form.current.projectId == projectId else { return nil }
      return self.form.typedBranch(query)
    }
    picker.onPick = { [weak self] name in
      guard let self, self.form.current.projectId == projectId,
        self.form.selectBranch(name) else { return }
      self.changed()
    }
    branchPicker = picker
    updateBranchPicker()
    push(picker)
  }

  func composerOptionChanged(_ body: [String: Any]) {
    let page = form.current
    if let permission = body["permissionId"] as? String {
      form.updateChoice(CreateLogic.withPermissionMode(page.capability, page.choice, value: permission))
    } else if let fast = body["fast"] as? Bool {
      form.updateChoice(CreateLogic.withFastMode(page.capability, page.choice, enabled: fast))
    } else {
      let modelId = (body["modelId"] as? String).flatMap { $0.isEmpty ? nil : $0 }
      if modelId != page.choice.modelId {
        form.selectModel(modelId)
      } else {
        var next = page.choice
        next.effort = (body["effort"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        form.updateChoice(next)
      }
    }
    changed()
  }

  @discardableResult
  func submit(_ payload: [String: Any]) -> Bool {
    let text = payload["text"] as? String ?? ""
    let attachments = payload["attachments"] as? [Any] ?? []
    if form.workspaceId.hasPrefix("lw_"), attachments.count > 8 {
      restore()
      message(String(localized: "native.attachment.error.lanLimit", bundle: .lody))
      return false
    }
    let draft = form.current.options.flatMap { form.draft(sessionId: $0.sessionId) }
    guard !sending, form.canSend, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty,
      draft != nil || form.deferUnresolved
    else {
      restore()
      return false
    }
    if !form.deferUnresolved && form.current.github && form.current.branch.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      restore()
      message(String(localized: "create.toast.branchRequired", bundle: .lody), kind: .warning)
      return false
    }
    form.updateChoice(form.current.choice)
    if draft != nil { form.recordRecent() }
    if let value = form.prefs { onPrefs?(value) }
    dismissRunConfigSheet()
    sending = true
    renderComposer()
    onSubmit?(draft, payload)
    return true
  }

  func submissionFailed() {
    sending = false
    restore()
    renderComposer()
  }

  private func restore() {
    restoreToken += 1
    if let restoreDraft { restoreDraft(restoreToken) } else { composer.restoreDraft(token: restoreToken) }
  }

  func message(_ text: String, kind: LodyToastKind = .error) {
    if let showMessage { return showMessage(text, kind) }
    let alert = UIAlertController(title: text, message: nil, preferredStyle: .alert)
    alert.addAction(UIAlertAction(title: String(localized: "common.ok", bundle: .lody), style: .default))
    present(alert, animated: true)
  }
}
