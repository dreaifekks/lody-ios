import Foundation
import LodyCore
import LodyDesignSystem
import UIKit
import XCTest
@testable import LodyKit

/// The conversation composer's run config when the computer's creation options arrive late: the
/// runtime can answer before the computer's stream caught up, listing no capability for it.
@MainActor
final class SessionComposerModelTests: XCTestCase {
  private struct Unready: Error {}

  private final class Options {
    var replies: [Result<CreationOptions, Error>] = []
    var reads = 0
  }

  private let session = SessionItem(id: "s1", agentConfigId: "a1", machineId: "m1", cliType: "builtin", agentType: "codex")
  private let complete = CreationOptions(
    sessionId: "s1",
    agents: [CreationAgent(id: "a1", name: "Codex", machineId: "m1", machineName: "Mac", cliType: "builtin", agentType: "codex")],
    capabilities: [Capability(
      machineId: "m1", agentConfigId: "a1", cliType: "builtin", agentType: "codex",
      models: [CapabilityChoice(id: "gpt", name: "GPT")], reasoningEfforts: ["gpt": ["low", "high"]])])
  private var caughtUpLate: CreationOptions { CreationOptions(sessionId: "s1", agents: complete.agents, capabilities: []) }

  private func model(_ options: Options, probes: Probes? = nil, configNames: [String: String] = [:]) -> SessionComposerModel {
    SessionComposerModel(choice: nil, service: SessionComposerService(
      options: { _, _ in
        options.reads += 1
        return try options.replies.removeFirst().get()
      },
      tier: { _, _ in nil },
      roles: { _ in [] },
      probe: { _, _, configId in probes?.configs.append(configId) },
      configName: { _, configId in configNames[configId] }))
  }

  private final class Probes {
    var configs: [String] = []
  }

  private let custom = SessionItem(
    id: "s2", agentConfigId: "c1", machineId: "m1", cliType: "custom", agentType: "custom-8c130ff1-9d74-4f46-a79b-6a1f0e2d3c4b")

  private func agentTitle(_ model: SessionComposerModel) -> String? {
    model.runConfig.first { $0.id == "agent" }?.title
  }

  /// The run-config rows the computer's options decide (the Role row follows the Roles list).
  private func rows(_ model: SessionComposerModel) -> [String] {
    model.runConfig.map(\.id).filter { $0 != "role" }
  }

  /// Runs an action and waits for the options read it started.
  private func settle(_ model: SessionComposerModel, _ action: () -> Void) async {
    action()
    await model.capabilityTask?.value
  }

  func testOptionsWithoutTheComputersCapabilityAreReadAgainWhenTheyChange() async {
    let options = Options()
    options.replies = [.success(caughtUpLate), .success(complete)]
    let model = model(options)
    await settle(model) { model.load(workspaceId: "w1", projectId: nil, session: session) }
    XCTAssertNil(model.capability)
    XCTAssertEqual(rows(model), ["agent"], "without a capability the sheet has only the locked agent")

    // Renders of the same conversation do not re-read; changed options do.
    model.load(workspaceId: "w1", projectId: nil, session: session)
    XCTAssertEqual(options.reads, 1)
    await settle(model) { model.optionsChanged() }
    XCTAssertEqual(options.reads, 2)
    XCTAssertEqual(rows(model), ["agent", "model"])
    XCTAssertEqual(model.runConfig.first { $0.id == "agent" }?.title, "Codex")

    // Once complete, further option changes leave the conversation alone.
    model.optionsChanged()
    model.load(workspaceId: "w1", projectId: nil, session: session)
    XCTAssertEqual(options.reads, 2)
  }

  func testAFailedReadWaitsForChangedOptionsAndRetriesKeepTheCapability() async {
    let options = Options()
    options.replies = [.failure(Unready()), .success(CreationOptions(sessionId: "s1", agents: [], capabilities: complete.capabilities)), .failure(Unready())]
    let model = model(options)
    await settle(model) { model.load(workspaceId: "w1", projectId: nil, session: session) }
    XCTAssertNil(model.capability)
    // A failed read is not retried by every render (that re-read in a loop while the runtime started).
    model.load(workspaceId: "w1", projectId: nil, session: session)
    XCTAssertEqual(options.reads, 1)

    // The computer is offline: its capability is listed, its agent is not, so it reads again.
    await settle(model) { model.optionsChanged() }
    XCTAssertEqual(rows(model), ["agent", "model"])
    XCTAssertNil(model.agentName)

    await settle(model) { model.optionsChanged() }
    XCTAssertEqual(options.reads, 3)
    XCTAssertEqual(rows(model), ["agent", "model"], "a failed retry keeps the capability it had")

    // A retry while the computer's stream imports updates lists neither; what was found stays.
    options.replies.append(.success(CreationOptions(sessionId: "s1", agents: [], capabilities: [])))
    await settle(model) { model.optionsChanged() }
    XCTAssertEqual(options.reads, 4)
    XCTAssertEqual(rows(model), ["agent", "model"], "a retry missing the computer keeps its capability")
  }

  func testACustomAgentShowsItsConfiguredNameNeverItsInternalType() async {
    let options = Options()
    // The computer is offline: the options list neither its agent nor a capability.
    options.replies = [.success(CreationOptions(sessionId: "s2", agents: [], capabilities: []))]
    let named = model(options, configNames: ["c1": "Cursor yolo"])
    await settle(named) { named.load(workspaceId: "w1", projectId: nil, session: custom) }
    XCTAssertEqual(agentTitle(named), "Cursor yolo")
    XCTAssertTrue(named.optionsJSON.contains("Cursor yolo"), "the collapsed mark names it too")

    options.replies = [.failure(Unready())]
    let unknown = model(options)
    await settle(unknown) { unknown.load(workspaceId: "w1", projectId: nil, session: custom) }
    let title = agentTitle(unknown) ?? ""
    XCTAssertFalse(title.isEmpty)
    XCTAssertFalse(title.contains("custom-"), "the agent type is an internal slug, not a name")
    XCTAssertFalse(unknown.optionsJSON.contains("custom-8c130ff1"))
  }

  func testAnOnlineAgentWithoutACapabilityIsProbedOnceAndItsAnswerLoadsTheOptions() async {
    let options = Options(), probes = Probes()
    let agent = CreationAgent(id: "c1", name: "Cursor yolo", machineId: "m1", machineName: "Mac", cliType: "custom", agentType: custom.agentType)
    let unprobed = CreationOptions(sessionId: "s2", agents: [agent], capabilities: [])
    let probed = CreationOptions(sessionId: "s2", agents: [agent], capabilities: [Capability(
      machineId: "m1", agentConfigId: "c1", cliType: "custom", agentType: custom.agentType,
      models: [CapabilityChoice(id: "auto", name: "Auto")], reasoningEfforts: [:])])
    options.replies = [.success(unprobed), .success(unprobed), .success(probed)]
    let model = model(options, probes: probes)
    await settle(model) { model.load(workspaceId: "w1", projectId: nil, session: custom) }
    await model.probeTask?.value
    XCTAssertEqual(probes.configs, ["c1"])
    XCTAssertEqual(agentTitle(model), "Cursor yolo")
    XCTAssertEqual(rows(model), ["agent"])

    // A change before the probe answers does not probe again.
    await settle(model) { model.optionsChanged() }
    XCTAssertEqual(probes.configs, ["c1"])

    await settle(model) { model.optionsChanged() }
    XCTAssertEqual(rows(model), ["agent", "model"])
    XCTAssertEqual(probes.configs, ["c1"])
  }

  @MainActor
  private final class Signal {
    private var count = 0
    private var waiter: CheckedContinuation<Void, Never>?

    func fire() {
      if let waiter {
        self.waiter = nil
        waiter.resume()
      } else {
        count += 1
      }
    }

    func wait() async {
      if count > 0 {
        count -= 1
        return
      }
      await withCheckedContinuation { continuation in
        waiter = continuation
      }
    }
  }

  func testCreateRunConfigSheetDismissesCleanlyAndNeverCollapsesWhenMachineGoesOffline() async {
    UIView.setAnimationsEnabled(false)
    defer { UIView.setAnimationsEnabled(true) }

    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
    let input = LodyComposerView(frame: .zero)
    let controller = CreateSessionController(composer: input.composer, host: input)
    controller.form = CreateSessionForm(
      userId: "u1",
      workspaceId: "w1",
      projects: [CreateProject(id: "github:LodyAI/Lody", machineId: "", name: "LodyAI/Lody")],
      machineNames: ["m1": "Mac Studio"],
      machineOs: ["m1": "darwin"]
    )
    controller.form.open(projectId: "github:LodyAI/Lody", context: nil)
    controller.form.applyBranches(CreateBranches(names: ["main"], defaultBranch: "main"))

    let selectionSignal = Signal()
    let liveGate = Signal()
    var liveReply: CheckedContinuation<CreationOptions, Error>?
    var nextOptions: CreationOptions?
    var presentedSheet: CreateRunConfigSheetController?

    controller.presentSheet = { viewController, _ in
      guard let sheet = viewController as? CreateRunConfigSheetController else { return }
      presentedSheet = sheet
      sheet.onDismissed = {
        if presentedSheet === sheet { presentedSheet = nil }
      }
    }
    controller.onSelection = { _ in selectionSignal.fire() }
    controller.loadCachedOptions = { [complete] in complete }
    controller.loadOptions = {
      if let nextOptions { return nextOptions }
      return try await withCheckedThrowingContinuation { continuation in
        liveReply = continuation
        liveGate.fire()
      }
    }

    window.rootViewController = UINavigationController(rootViewController: controller)
    window.makeKeyAndVisible()
    controller.loadViewIfNeeded()
    window.layoutIfNeeded()

    await selectionSignal.wait()
    await liveGate.wait()

    input.composer.onRunConfig?()
    guard let sheet = presentedSheet else {
      return XCTFail("Expected CreateRunConfigSheetController to be presented from cached options")
    }
    XCTAssertTrue(controller.runConfigSheet === sheet)
    sheet.loadViewIfNeeded()
    sheet.view.frame = CGRect(x: 0, y: 0, width: 393, height: 420)
    sheet.view.layoutIfNeeded()
    XCTAssertEqual(sheet.view.backgroundColor, LodyUIColor.bgBase)
    XCTAssertEqual(sheet.state.runConfig.map(\.id), ["agent", "model"])

    // Live options arrive with the selected computer offline while the sheet is open.
    let offline = CreationOptions(availability: "offline", sessionId: "s-offline", agents: [], capabilities: [])
    liveReply?.resume(returning: offline)
    liveReply = nil
    await selectionSignal.wait()

    XCTAssertTrue(sheet.isDismissPending, "Offline options must mark the presented run-config sheet for dismissal")
    XCTAssertEqual(
      sheet.state.runConfig.map(\.id),
      ["agent", "model"],
      "The dismissing sheet keeps its last rows rather than blanking out mid-transition"
    )
    XCTAssertFalse(controller.form.canSend)
    XCTAssertNotNil(controller.form.current.unavailableMessage)
    XCTAssertNil(controller.runConfigSheet)
    XCTAssertNil(presentedSheet, "The run-config sheet must dismiss when no rows remain")

    // Tapping run-config while the selected computer remains offline must not open an empty sheet.
    input.composer.onRunConfig?()
    XCTAssertNil(controller.runConfigSheet)
    XCTAssertNil(presentedSheet)

    // Defense-in-depth: even if a sheet's state is emptied directly, its scroll surface stays full-width
    // and its detent height stays above the minimum floor rather than collapsing to a narrow title pill.
    let standaloneWindow = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 320))
    let standaloneState = CreatePanelState()
    standaloneState.runConfig = [CreatePicker(id: "agent", glyph: .lody(.agent), title: "Codex")]
    let standalone = CreateRunConfigSheetController(state: standaloneState)
    standaloneWindow.rootViewController = standalone
    standaloneWindow.makeKeyAndVisible()
    standaloneWindow.layoutIfNeeded()
    standaloneState.runConfig = []
    standaloneState.recents = []
    standalone.view.setNeedsLayout()
    standaloneWindow.layoutIfNeeded()
    let scrollViews = Self.descendantScrollViews(in: standalone.view)
    XCTAssertFalse(scrollViews.isEmpty)
    for scrollView in scrollViews {
      XCTAssertEqual(scrollView.bounds.width, 393, accuracy: 1, "Empty run-config ScrollView must never shrink horizontally to title width")
    }
    XCTAssertGreaterThanOrEqual(standalone.contentHeight, CreateRunConfigSheetController.minimumDetentHeight)
    standaloneWindow.isHidden = true

    // When the computer comes back online, run configuration can be opened again cleanly.
    nextOptions = complete
    controller.load(background: true)
    await selectionSignal.wait()
    XCTAssertTrue(controller.form.canSend)
    input.composer.onRunConfig?()
    guard let reopened = presentedSheet else {
      return XCTFail("Expected run-config sheet to reopen once the computer is online again")
    }
    XCTAssertTrue(controller.runConfigSheet === reopened)
    reopened.dismissCleanly(animated: false)
    XCTAssertNil(presentedSheet)
    window.isHidden = true
  }

  private func descendantScrollViews(in root: UIView) -> [UIScrollView] {
    Self.descendantScrollViews(in: root)
  }

  private func roleItem(
    _ id: String,
    _ name: String,
    state: RuntimeContract.AgentRoleItemTargetsItemState = .configured
  ) -> RuntimeContract.AgentRoleItem {
    RuntimeContract.AgentRoleItem(
      id: id,
      ownerUserId: "u1",
      visibility: .workspace,
      name: name,
      description: "",
      promptPrefix: "",
      emoji: "🧪",
      revision: 1,
      updatedAt: 1,
      targets: [
        RuntimeContract.AgentRoleItemTargetsItem(
          machineId: "m1",
          agentConfigId: "a1",
          runConfig: .init(modelId: "gpt"),
          machineName: "Mac",
          agentName: "Codex",
          state: state
        ),
      ]
    )
  }

  func testCreateSessionRestoresCachedRolesAndRetriesFailedRoleReadWithoutHidingSend() async {
    UIView.setAnimationsEnabled(false)
    defer { UIView.setAnimationsEnabled(true) }

    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
    let input = LodyComposerView(frame: .zero)
    let controller = CreateSessionController(composer: input.composer, host: input)
    controller.form = CreateSessionForm(
      userId: "u1",
      workspaceId: "w1",
      projects: [],
      machineNames: ["m1": "Mac"],
      machineOs: ["m1": "darwin"]
    )
    controller.form.open(projectId: nil, context: "chat")

    let cachedRole = roleItem("r-cached", "Cached Reviewer")
    let liveRole = roleItem("r-live", "Live Reviewer")
    var roleAttempts = 0
    var roleReplies: [Result<[RuntimeContract.AgentRoleItem], Error>] = [
      .failure(Unready()),
      .success([liveRole]),
      .failure(Unready()),
    ]
    var presentedSheet: CreateRunConfigSheetController?
    controller.presentSheet = { viewController, _ in
      guard let sheet = viewController as? CreateRunConfigSheetController else { return }
      presentedSheet = sheet
    }
    controller.loadCachedOptions = { [complete] in complete }
    controller.loadOptions = { [complete] in complete }
    controller.loadCachedRoles = { [cachedRole] in [cachedRole] }
    controller.loadRoles = {
      roleAttempts += 1
      return try roleReplies.removeFirst().get()
    }

    window.rootViewController = UINavigationController(rootViewController: controller)
    window.makeKeyAndVisible()
    controller.loadViewIfNeeded()
    window.layoutIfNeeded()
    await controller.rolesTask?.value

    let noneLabel = String(localized: "create.role.none", bundle: .lody)
    // First live read failed while runtime started: cached Role row still renders immediately.
    XCTAssertFalse(controller.rolesLoaded)
    XCTAssertEqual(roleAttempts, 1)
    input.composer.onRunConfig?()
    guard let sheet = presentedSheet else {
      return XCTFail("Expected CreateRunConfigSheetController to present with cached Role row")
    }
    XCTAssertEqual(sheet.state.runConfig.map(\.id), ["role", "agent", "model"])
    XCTAssertEqual(sheet.state.runConfig.first?.options.map(\.title), [noneLabel, "Cached Reviewer"])

    // Runtime turns live: retrying loadAgentRoles replaces cached rows with live rows in the open sheet.
    controller.loadAgentRoles()
    await controller.rolesTask?.value
    XCTAssertTrue(controller.rolesLoaded)
    XCTAssertEqual(roleAttempts, 2)
    XCTAssertEqual(sheet.state.runConfig.first?.options.map(\.title), [noneLabel, "Live Reviewer"])

    // A later transient failure on `agentRolesChanged` keeps the last loaded Role list.
    controller.loadAgentRoles()
    await controller.rolesTask?.value
    XCTAssertEqual(roleAttempts, 3)
    XCTAssertEqual(sheet.state.runConfig.first?.options.map(\.title), [noneLabel, "Live Reviewer"])

    sheet.dismissCleanly(animated: false)
    window.isHidden = true
  }

  func testSessionComposerRetriesUnloadedRolesOnOptionsAndRolesEventsAndKeepsLoadedList() async {
    let noneLabel = String(localized: "create.role.none", bundle: .lody)
    let options = Options()
    options.replies = [.success(complete), .success(complete)]
    let cachedRole = roleItem("r-cached", "Cached Reviewer")
    let liveRole = roleItem("r-live", "Live Reviewer")
    var roleReads = 0
    var roleReplies: [Result<[RuntimeContract.AgentRoleItem], Error>] = [
      .failure(Unready()),
      .success([liveRole]),
      .failure(Unready()),
    ]
    let composer = SessionComposerModel(choice: nil, service: SessionComposerService(
      options: { _, _ in
        options.reads += 1
        return try options.replies.removeFirst().get()
      },
      tier: { _, _ in nil },
      cachedRoles: { _ in [cachedRole] },
      roles: { _ in
        roleReads += 1
        return try roleReplies.removeFirst().get()
      }
    ))

    await settle(composer) { composer.load(workspaceId: "w1", projectId: nil, session: session) }
    await composer.rolesTask?.value
    XCTAssertEqual(roleReads, 1)
    XCTAssertEqual(composer.runConfig.first?.id, "role", "Cached Roles keep the Role row visible while live read is unready")
    XCTAssertEqual(composer.runConfig.first?.options.map(\.title), [noneLabel, "Cached Reviewer"])

    // Ordinary renders do not loop failed Role reads; `optionsChanged` (runtime live) retries an unloaded Role list
    // even when capability/agent options were already complete.
    composer.load(workspaceId: "w1", projectId: nil, session: session)
    XCTAssertEqual(roleReads, 1)
    composer.optionsChanged()
    await composer.rolesTask?.value
    XCTAssertEqual(roleReads, 2)
    XCTAssertEqual(composer.runConfig.first?.options.map(\.title), [noneLabel, "Live Reviewer"])

    // Once loaded, routine live `optionsChanged()` stops re-reading Roles, while explicit
    // `optionsChanged(refreshRoles: true)` (creationOptionsChanged) and `rolesChanged` refresh.
    composer.optionsChanged()
    await composer.rolesTask?.value
    XCTAssertEqual(roleReads, 2)
    composer.rolesChanged()
    await composer.rolesTask?.value
    XCTAssertEqual(roleReads, 3)
    XCTAssertEqual(composer.runConfig.first?.options.map(\.title), [noneLabel, "Live Reviewer"])
  }

  func testSessionComposerRefreshesUnavailableRoleStateWhenMachineOptionsCatchUp() async {
    let options = Options()
    options.replies = [.success(caughtUpLate), .success(complete)]
    let staleRole = roleItem("r1", "Steward", state: .machineUnavailable)
    let readyRole = roleItem("r1", "Steward", state: .configured)
    var roleReads = 0
    var roleReplies: [Result<[RuntimeContract.AgentRoleItem], Error>] = [
      .success([staleRole]),
      .success([readyRole]),
    ]
    let composer = SessionComposerModel(choice: nil, service: SessionComposerService(
      options: { _, _ in
        options.reads += 1
        return try options.replies.removeFirst().get()
      },
      tier: { _, _ in nil },
      roles: { _ in
        roleReads += 1
        return try roleReplies.removeFirst().get()
      }
    ))

    await settle(composer) { composer.load(workspaceId: "w1", projectId: nil, session: session) }
    await composer.rolesTask?.value
    XCTAssertEqual(roleReads, 1)
    XCTAssertEqual(composer.roleItems.first?.unavailable, "create.role.unavailable.machine")
    XCTAssertEqual(composer.runConfig.first?.options.last?.disabled, true)

    // Machine stream finishes catching up: creationOptionsChanged refreshes both options and Roles
    // even though the initial Roles read already succeeded.
    await settle(composer) { composer.optionsChanged(refreshRoles: true) }
    await composer.rolesTask?.value
    XCTAssertEqual(roleReads, 2)
    XCTAssertNil(composer.roleItems.first?.unavailable)
    XCTAssertEqual(composer.runConfig.first?.options.last?.disabled, false)

    composer.selectRole("r1")
    XCTAssertEqual(composer.activeRole?.role.id, "r1")
    XCTAssertEqual(composer.active.modelId, "gpt")
  }

  func testMcpSelectionResolvesProjectDefaultsOverridesAndPersistedSelections() async {
    let catalog = RuntimeContract.McpCatalogResult(
      servers: [
        .init(id: "docs", name: "Docs", transport: .http, description: "Docs API", connectionSummary: "https://example.invalid/mcp", enabledByDefault: true),
        .init(id: "local", name: "Local", transport: .stdio, description: nil, connectionSummary: "npx -y @acme/mcp", enabledByDefault: false),
        .init(id: "bare", name: "Bare", transport: .http, description: nil, connectionSummary: nil, enabledByDefault: false),
      ],
      projectDefaults: [
        "github:lodyai/lody": ["local"],
        "m1:local:p1": [],
      ],
      synced: true
    )

    // New conversation inherits workspace defaults without a project override, or project overrides (including []).
    XCTAssertEqual(SessionMcpLogic.effectiveDefaults(catalog: catalog, projectId: nil), ["docs"])
    XCTAssertEqual(SessionMcpLogic.effectiveDefaults(catalog: catalog, projectId: "github:LodyAI/Lody"), ["local"])
    XCTAssertEqual(SessionMcpLogic.effectiveDefaults(catalog: catalog, projectId: "m1:local:p1"), [])
    XCTAssertEqual(SessionMcpLogic.effectiveDefaults(catalog: catalog, projectId: "group:1234"), ["docs"])

    // Detail formatting matches Web: description (non-mono), connectionSummary (mono), then transport label (mono).
    let docsDetail = SessionMcpLogic.detail(for: catalog.servers[0])
    XCTAssertEqual(docsDetail.text, "Docs API")
    XCTAssertFalse(docsDetail.monospaced)
    let localDetail = SessionMcpLogic.detail(for: catalog.servers[1])
    XCTAssertEqual(localDetail.text, "npx -y @acme/mcp")
    XCTAssertTrue(localDetail.monospaced)
    let bareDetail = SessionMcpLogic.detail(for: catalog.servers[2])
    XCTAssertEqual(bareDetail.text, "Streamable HTTP")
    XCTAssertTrue(bareDetail.monospaced)

    // CreateSessionForm scopes manual MCP edits to the target project and includes mcpServerIds on the draft.
    var form = CreateSessionForm(
      userId: "u1",
      workspaceId: "w1",
      projects: [
        CreateProject(id: "github:LodyAI/Lody", machineId: "", name: "LodyAI/Lody"),
        CreateProject(id: "m1:local:p1", machineId: "m1", name: "Local"),
      ]
    )
    form.mcpCatalog = catalog
    form.open(projectId: "github:LodyAI/Lody", context: nil)
    form.applyOptions(complete)
    form.applyBranches(CreateBranches(names: ["main"], defaultBranch: "main"))
    XCTAssertEqual(form.selectedMcpIds, ["local"])
    form.setSelectedMcpIds(["docs", "local"])
    XCTAssertEqual(form.draft(sessionId: "s1")?.mcpServerIds, ["docs", "local"])

    // Switching project resets the manual override and adopts the new project's defaults ([] disables all).
    form.selectProject(form.projects[1])
    XCTAssertEqual(form.selectedMcpIds, [])
    XCTAssertEqual(form.draft(sessionId: "s1")?.mcpServerIds, [])

    // Existing session retains persisted selection (including []) and drops local edits when a newer turn lands.
    let options = Options()
    options.replies = [.success(complete)]
    let composer = SessionComposerModel(choice: nil, service: SessionComposerService(
      options: { _, _ in try options.replies.removeFirst().get() },
      tier: { _, _ in nil },
      roles: { _ in [] },
      mcpCatalog: { _ in catalog }
    ))
    composer.load(workspaceId: "w1", projectId: nil, session: session, isDraftTab: false)
    await composer.mcpTask?.value
    composer.hydrate(pending: nil, ready: true, snapshot: nil, role: nil, mcpServerIds: [])
    XCTAssertEqual(composer.selectedMcpIds, [], "existing session with [] must not adopt workspace defaults")
    composer.setSelectedMcpIds(["local"])
    XCTAssertEqual(composer.selectedMcpIds, ["local"])
    XCTAssertEqual(composer.sendMcpServerIds, ["local"])
    XCTAssertEqual(composer.mcpState(disabled: false)?.existingSession, true)

    // A newer persisted turn resets the local override to the new persisted selection.
    composer.hydrate(pending: nil, ready: true, snapshot: nil, role: nil, mcpServerIds: ["docs"])
    XCTAssertEqual(composer.selectedMcpIds, ["docs"])
    XCTAssertEqual(composer.sendMcpServerIds, ["docs"])
  }

  func testComposerFollowsLatestRemoteTurnsAndDropsUnsentOverrideWhenNewerTurnLands() async {
    let options = Options()
    let rich = CreationOptions(
      sessionId: "s1",
      agents: complete.agents,
      capabilities: [Capability(
        machineId: "m1", agentConfigId: "a1", cliType: "builtin", agentType: "codex",
        models: [CapabilityChoice(id: "gpt", name: "GPT"), CapabilityChoice(id: "mini", name: "Mini")],
        modes: [CapabilityChoice(id: "agent-auto-review", name: "Auto"), CapabilityChoice(id: "agent-full-access", name: "Full")],
        reasoningEfforts: ["gpt": ["low", "high"], "mini": ["low"]],
        reasoningEffortConfigId: "thinking",
        configOptions: [ConfigOption(
          id: "thinking", name: "Thinking", category: "thought_level", type: "select", currentValue: .string("low"),
          options: [CapabilityChoice(id: "low", name: "Low"), CapabilityChoice(id: "high", name: "High")])])])
    options.replies = [.success(rich)]
    let composer = model(options)
    await settle(composer) { composer.load(workspaceId: "w1", projectId: nil, session: session) }

    // First remote turn uses custom `thinking` option key and `agent-auto-review`.
    composer.hydrate(
      pending: nil, ready: true,
      snapshot: ModelChoice(modelId: "gpt", modeId: "agent-auto-review", configOptionValues: ["thinking": .string("high")]),
      role: nil, turnKey: "turn:t1")
    XCTAssertEqual(composer.active.modelId, "gpt")
    XCTAssertEqual(CreateLogic.chosenEffort(composer.capability, composer.active), "high")
    XCTAssertTrue(composer.sendChoice.isEmpty, "untouched composer delegates inheritance to sendTurn")

    // Another client sends a second turn switching model and mode: iOS follows immediately.
    composer.hydrate(
      pending: nil, ready: true,
      snapshot: ModelChoice(modelId: "mini", effort: "low", modeId: "agent-full-access"),
      role: nil, turnKey: "turn:t2")
    XCTAssertEqual(composer.active.modelId, "mini")
    XCTAssertEqual(composer.active.modeId, "agent-full-access")

    // Local unsent edit holds across streaming frames of the same turn, then yields to a newer turn.
    composer.pick("model", "gpt")
    composer.pick("effort", "high")
    XCTAssertEqual(composer.active.modelId, "gpt")
    XCTAssertEqual(composer.sendChoice["modelId"], .string("gpt"))
    XCTAssertEqual(composer.sendChoice["effort"], .string("high"))
    composer.hydrate(
      pending: nil, ready: true,
      snapshot: ModelChoice(modelId: "mini", effort: "low", modeId: "agent-full-access"),
      role: nil, turnKey: "turn:t2")
    XCTAssertEqual(composer.active.modelId, "gpt", "same-turn streaming frame preserves unsent edit")

    composer.hydrate(
      pending: nil, ready: true,
      snapshot: ModelChoice(modelId: "mini", effort: "low", modeId: "agent-auto-review"),
      role: nil, turnKey: "turn:t3")
    XCTAssertEqual(composer.active.modelId, "mini", "a newly sent turn becomes the authority")
    XCTAssertEqual(composer.active.modeId, "agent-auto-review")
    XCTAssertTrue(composer.sendChoice.isEmpty)
  }

  func testDurableRoleStaysActiveWhenSnapshotStoresCustomThoughtLevelInConfigOptionValues() async {
    let antigravitySession = SessionItem(
      id: "s-ag", agentConfigId: "ag1", machineId: "m1", cliType: "builtin", agentType: "antigravity"
    )
    let options = Options()
    options.replies = [.success(CreationOptions(
      sessionId: "s-ag",
      agents: [CreationAgent(id: "ag1", name: "Antigravity", machineId: "m1", machineName: "Mac", cliType: "builtin", agentType: "antigravity")],
      capabilities: [Capability(
        machineId: "m1", agentConfigId: "ag1", cliType: "builtin", agentType: "antigravity",
        models: [CapabilityChoice(id: "gemini", name: "Gemini")],
        modes: [CapabilityChoice(id: "auto", name: "Auto")],
        reasoningEfforts: ["gemini": ["low", "high", "xhigh"]],
        reasoningEffortConfigId: "thought_level",
        configOptions: [ConfigOption(
          id: "thought_level", name: "Thinking", category: "thought_level", type: "select",
          currentValue: .string("high"),
          options: [
            CapabilityChoice(id: "low", name: "Low"),
            CapabilityChoice(id: "high", name: "High"),
            CapabilityChoice(id: "xhigh", name: "Extra"),
          ]
        )]
      )]
    ))]
    let leader = RuntimeContract.AgentRoleItem(
      id: "leader", ownerUserId: "u1", visibility: .private, name: "Leader", description: "",
      promptPrefix: "Lead.", emoji: nil, revision: 1, updatedAt: 1,
      targets: [.init(
        machineId: "m1", agentConfigId: "ag1",
        runConfig: .init(modelId: "gemini", modeId: "auto", configOptionValues: ["thought_level": .string("xhigh")]),
        machineName: "Mac", agentName: "Antigravity", state: .configured
      )]
    )
    let composer = SessionComposerModel(choice: nil, service: SessionComposerService(
      options: { _, _ in try options.replies.removeFirst().get() },
      tier: { _, _ in nil },
      roles: { _ in [leader] }
    ))
    await settle(composer) { composer.load(workspaceId: "w1", projectId: nil, session: antigravitySession) }
    await composer.rolesTask?.value

    // Hydrated snapshot from cloud-runtime leaves custom thought_level in configOptionValues with effort == nil.
    composer.hydrate(
      pending: nil, ready: true,
      snapshot: ModelChoice(modelId: "gemini", modeId: "auto", configOptionValues: ["thought_level": .string("xhigh")]),
      role: .some("leader"),
      turnKey: "turn:t1"
    )
    XCTAssertEqual(composer.activeRole?.role.id, "leader")
    XCTAssertEqual(composer.sendRole, .string("leader"))
    XCTAssertEqual(CreateLogic.chosenEffort(composer.capability, composer.active), "xhigh")

    // Changing effort away from the pinned custom thought_level detaches the Role and sends explicit null.
    composer.pick("effort", "high")
    XCTAssertNil(composer.activeRole)
    XCTAssertEqual(composer.sendRole, .null)
  }

  func testCreateSessionHidesFailureWarningAndAutoRetriesWithoutPollingOnceLive() async {
    UIView.setAnimationsEnabled(false)
    defer { UIView.setAnimationsEnabled(true) }

    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
    let input = LodyComposerView(frame: .zero)
    let controller = CreateSessionController(composer: input.composer, host: input)
    controller.retryDelays = [.milliseconds(15), .milliseconds(15), .milliseconds(15)]
    controller.form = CreateSessionForm(
      userId: "u1",
      workspaceId: "w1",
      projects: [CreateProject(id: "m1:local:p1", machineId: "m1", name: "App", rootPath: "/app")],
      machineNames: ["m1": "Mac"],
      machineOs: ["m1": "darwin"]
    )
    controller.form.open(projectId: nil, context: nil)
    // While still loading a local project without options, never falsely show an offline warning.
    XCTAssertNil(controller.form.current.unavailableMessage)
    XCTAssertEqual(CreateSessionContext.panel(controller.form).note, "")

    let unknown = CreationOptions(availability: "unknown", sessionId: "s-unknown", agents: [], capabilities: [])
    let replies: [Result<CreationOptions, Error>] = [
      .failure(Unready()),
      .success(unknown),
      .success(complete),
    ]
    var attempts = 0
    var beforeRetries = 0
    let recovered = Signal()
    let firstFailure = Signal()

    controller.onBeforeRetry = { beforeRetries += 1 }
    controller.loadCachedOptions = { [complete] in complete }
    controller.loadOptions = {
      let index = attempts
      attempts += 1
      let reply = replies[min(index, replies.count - 1)]
      return try reply.get()
    }
    controller.onSelection = { form in
      if form.current.failed && attempts == 1 {
        firstFailure.fire()
      }
      if form.canSend {
        recovered.fire()
      }
    }

    window.rootViewController = UINavigationController(rootViewController: controller)
    window.makeKeyAndVisible()
    controller.loadViewIfNeeded()
    window.layoutIfNeeded()

    await firstFailure.wait()
    XCTAssertTrue(controller.form.current.failed)
    XCTAssertFalse(controller.form.canSend)
    XCTAssertEqual(controller.form.current.options, complete, "failed refresh retains cached options")
    XCTAssertNil(controller.form.current.unavailableMessage, "transient failure must not surface a tap-to-retry warning")
    XCTAssertEqual(CreateSessionContext.panel(controller.form).note, "")

    await recovered.wait()
    XCTAssertEqual(attempts, 3, "bounded auto-retry recovers across failure and unknown presence")
    XCTAssertEqual(beforeRetries, 2)
    XCTAssertTrue(controller.form.canSend)
    XCTAssertFalse(controller.form.current.failed)
    XCTAssertEqual(CreateSessionContext.panel(controller.form).note, "")

    // Once live options succeed, auto-retry stops and does not poll.
    try? await Task.sleep(for: .milliseconds(60))
    XCTAssertEqual(attempts, 3)
    window.isHidden = true
  }

  private static func descendantScrollViews(in root: UIView) -> [UIScrollView] {
    var result: [UIScrollView] = []
    if let scroll = root as? UIScrollView { result.append(scroll) }
    for child in root.subviews {
      result.append(contentsOf: descendantScrollViews(in: child))
    }
    return result
  }

  func testRegistryRoleReopenAndObservedPermissionOptionStayUnified() async {
    let neonModes = [CapabilityChoice(id: "ask", name: "Ask"), CapabilityChoice(id: "yolo", name: "YOLO")]
    let registryCapability = Capability(
      machineId: "m1", agentConfigId: "agy", cliType: "registry", agentType: "antigravity",
      models: [CapabilityChoice(id: "gemini-3", name: "Gemini 3"), CapabilityChoice(id: "gemini-4-neon", name: "Gemini 4 Neon")],
      modes: neonModes, legacyModes: [],
      configOptions: [
        ConfigOption(id: "model", name: "Model", category: "model", type: "select", currentValue: .string("gemini-3"),
                     options: [CapabilityChoice(id: "gemini-3", name: "Gemini 3"), CapabilityChoice(id: "gemini-4-neon", name: "Gemini 4 Neon")]),
        ConfigOption(id: "mode", name: "Permission", category: "mode", type: "select", currentValue: .string("ask"), options: neonModes),
      ],
      observedModelConfigOptions: [
        "gemini-4-neon": [
          ConfigOption(id: "permission_mode", name: "Permission", category: "mode", type: "select", currentValue: .string("ask"), options: neonModes),
        ],
      ]
    )
    let agent = CreationAgent(id: "agy", name: "Antigravity", machineId: "m1", machineName: "Mini", cliType: "registry", agentType: "antigravity")
    let agyRole = RuntimeContract.AgentRoleItem(
      id: "agy-yolo", ownerUserId: "u1", visibility: .private, name: "Agy YOLO", description: "", promptPrefix: "Ship.",
      emoji: "🚀", revision: 1, updatedAt: 1,
      targets: [.init(
        machineId: "m1", agentConfigId: "agy",
        runConfig: .init(configOptionValues: ["model": .string("gemini-4-neon"), "permission_mode": .string("yolo")]),
        machineName: "Mini", agentName: "Antigravity", state: .configured
      )]
    )
    let registrySession = SessionItem(id: "s-reg", agentConfigId: "agy", machineId: "m1", cliType: "registry", agentType: "antigravity")
    let model = SessionComposerModel(choice: nil, service: SessionComposerService(
      options: { _, _ in CreationOptions(sessionId: "s-reg", agents: [agent], capabilities: [registryCapability]) },
      tier: { _, _ in nil },
      roles: { _ in [agyRole] }
    ))
    await settle(model) { model.load(workspaceId: "w1", projectId: nil, session: registrySession) }
    // Wait for roles task to settle.
    for _ in 0..<20 where model.roleItems.isEmpty { await Task.yield() }

    // Reopen with model stored only in configOptionValues: Role stays active and permission panel shows YOLO.
    model.hydrate(
      pending: nil, ready: true,
      snapshot: ModelChoice(configOptionValues: ["model": .string("gemini-4-neon"), "permission_mode": .string("yolo")]),
      role: .some("agy-yolo")
    )
    XCTAssertEqual(model.activeRole?.role.id, "agy-yolo")
    XCTAssertEqual(model.sendRole, .string("agy-yolo"))
    XCTAssertTrue(model.sendChoice.isEmpty)
    XCTAssertEqual(model.explicitSendChoice["modelId"], .string("gemini-4-neon"))
    XCTAssertEqual(model.runConfig.first { $0.id == "permission" }?.title, "YOLO")

    // Changing permission in the panel writes `permission_mode` = `ask` and detaches the Role cleanly.
    model.pick("permission", "ask")
    XCTAssertEqual(model.runConfig.first { $0.id == "permission" }?.title, "Ask")
    XCTAssertNil(model.activeRole)
    XCTAssertEqual(model.sendRole, .null)
    if case .object(let sentOptions)? = model.sendChoice["configOptionValues"] {
      XCTAssertEqual(sentOptions["permission_mode"], .string("ask"))
      XCTAssertNil(sentOptions["model"])
    } else {
      XCTFail("Expected configOptionValues in sendChoice")
    }
  }

  func testHiddenActiveMaintenanceTurnRemainsStoppableInSessionControl() throws {
    let envelope = try XCTUnwrap(SessionEnvelope.prepare(#"""
    {"v":1,"revision":5,"status":"live","activeTurnId":"a-compact","usage":{"context":null,"isContextCompacting":true,"quotaEligible":false,"quota":null},"entries":[
      {"id":"u1","role":"user","status":"handled","finished":true,"items":[]},
      {"id":"a1","role":"assistant","finished":true,"items":[]}
    ]}
    """#))
    XCTAssertEqual(envelope.transcript.unfinishedTurnId, "a-compact")
    var capturedPayload: String?
    let control = SessionControl { payload in
      capturedPayload = payload
      return #"{"state":"stopped"}"#
    }
    let state = control.state(session: session, transcript: envelope.transcript, live: true, overflow: false, steerable: false)
    XCTAssertTrue(state.running)
    XCTAssertTrue(state.canStop)
    control.act("stop", session: session, transcript: envelope.transcript, live: true, overflow: false, steerable: false)
    let expectation = expectation(description: "stop dispatched")
    Task { @MainActor in
      for _ in 0..<20 where capturedPayload == nil { await Task.yield() }
      expectation.fulfill()
    }
    wait(for: [expectation], timeout: 1)
    let sent = try XCTUnwrap(capturedPayload)
    XCTAssertTrue(sent.contains(#""turnId":"a-compact""#), "Expected active maintenance turnId in stop payload: \(sent)")
  }

  func testAntigravityRoleWithThoughtLevelAndLegacyModesStaysActiveAndEditsModeConfig() async {
    let agyModes = [
      CapabilityChoice(id: "ask", name: "Ask"),
      CapabilityChoice(id: "auto", name: "Auto"),
      CapabilityChoice(id: "yolo", name: "YOLO"),
    ]
    let agyCapability = Capability(
      machineId: "m1", agentConfigId: "agy", cliType: "registry", agentType: "antigravity",
      models: [CapabilityChoice(id: "gemini-4-neon", name: "Gemini 4 Neon")],
      modes: agyModes, legacyModes: agyModes,
      reasoningEfforts: ["gemini-4-neon": ["high", "xhigh"]],
      reasoningEffortConfigId: "thought_level",
      configOptions: [
        ConfigOption(id: "model", name: "Model", category: "model", type: "select", currentValue: .string("gemini-4-neon"),
                     options: [CapabilityChoice(id: "gemini-4-neon", name: "Gemini 4 Neon")]),
        ConfigOption(id: "interaction_mode", name: "Interaction", category: "mode", type: "select", currentValue: .string("code"),
                     options: [CapabilityChoice(id: "code", name: "Code")]),
        ConfigOption(id: "mode", name: "Permission", category: "mode", type: "select", currentValue: .string("ask"), options: agyModes),
        ConfigOption(id: "thought_level", name: "Reasoning", category: "thought_level", type: "select", currentValue: .string("high"),
                     options: [CapabilityChoice(id: "high", name: "High"), CapabilityChoice(id: "xhigh", name: "XHigh")]),
      ]
    )
    let agent = CreationAgent(id: "agy", name: "Antigravity", machineId: "m1", machineName: "Mini", cliType: "registry", agentType: "antigravity")
    let agyRole = RuntimeContract.AgentRoleItem(
      id: "agy-xhigh", ownerUserId: "u1", visibility: .private, name: "Neon XHigh", description: "", promptPrefix: "Ship.",
      emoji: "⚡", revision: 1, updatedAt: 1,
      targets: [.init(
        machineId: "m1", agentConfigId: "agy",
        runConfig: .init(configOptionValues: ["model": .string("gemini-4-neon"), "mode": .string("yolo"), "thought_level": .string("xhigh")]),
        machineName: "Mini", agentName: "Antigravity", state: .configured
      )]
    )
    let agySession = SessionItem(id: "s-agy", agentConfigId: "agy", machineId: "m1", cliType: "registry", agentType: "antigravity")
    let model = SessionComposerModel(choice: nil, service: SessionComposerService(
      options: { _, _ in CreationOptions(sessionId: "s-agy", agents: [agent], capabilities: [agyCapability]) },
      tier: { _, _ in nil },
      roles: { _ in [agyRole] }
    ))
    await settle(model) { model.load(workspaceId: "w1", projectId: nil, session: agySession) }
    for _ in 0..<20 where model.roleItems.isEmpty { await Task.yield() }

    // Reopen with lifted effort + configOptionValues.mode (and stale legacy modeId): Role stays active and panel shows YOLO / xhigh.
    model.hydrate(
      pending: nil, ready: true,
      snapshot: ModelChoice(modelId: "gemini-4-neon", effort: "xhigh", modeId: "ask", configOptionValues: ["mode": .string("yolo")]),
      role: .some("agy-xhigh")
    )
    XCTAssertEqual(model.activeRole?.role.id, "agy-xhigh")
    XCTAssertEqual(model.sendRole, .string("agy-xhigh"))
    XCTAssertTrue(model.sendChoice.isEmpty)
    XCTAssertEqual(model.explicitSendChoice["effort"], .string("xhigh"))
    XCTAssertEqual(model.explicitSendChoice["reasoningEffortConfigId"], .string("thought_level"))
    XCTAssertEqual(model.runConfig.first { $0.id == "effort" }?.title, "xhigh")
    XCTAssertEqual(model.runConfig.first { $0.id == "permission" }?.title, "YOLO")

    // Changing permission writes configOptionValues.mode = auto, clears stale modeId, preserves thought_level=xhigh, and detaches Role.
    model.pick("permission", "auto")
    XCTAssertEqual(model.runConfig.first { $0.id == "permission" }?.title, "Auto")
    XCTAssertNil(model.activeRole)
    XCTAssertEqual(model.sendRole, .null)
    XCTAssertNil(model.sendChoice["modeId"])
    XCTAssertEqual(model.sendChoice["effort"], .string("xhigh"))
    XCTAssertEqual(model.sendChoice["reasoningEffortConfigId"], .string("thought_level"))
    if case .object(let sentOptions)? = model.sendChoice["configOptionValues"] {
      XCTAssertEqual(sentOptions["mode"], .string("auto"))
      XCTAssertNil(sentOptions["thought_level"])
    } else {
      XCTFail("Expected configOptionValues in sendChoice")
    }
  }
}
