import LodyCore
import LodyDesignSystem
import SwiftUI
import UIKit

@MainActor
struct SessionSendEnvironment {
  var store: @MainActor (_ userId: String, _ workspaceId: String) -> OutboxStore?
  var services: @MainActor () -> OutboxServices
  var inflight: OutboxInflight
  var serverCreated: @MainActor (_ sessionId: String) -> Bool
  var foreground: @MainActor (_ sessionId: String, _ active: Bool) -> Void
  var control: SessionControl.Request
  var manageQueue: @MainActor (_ payload: String) async throws -> String = { payload in
    guard let runtime = DataRuntime.current else { throw OutboxError.scopeExpired }
    return try await withCheckedThrowingContinuation { runtime.manageMessageQueue(payload, sink: .continuation($0)) }
  }
  var composer: SessionComposerService
  var retryInput: @MainActor (String, String, String, String) async throws -> RuntimeContract.RetryPendingInputResultState = { workspace, user, sessionId, inputId in
    guard let runtime = DataRuntime.current, runtime.workspace == workspace, runtime.userId == user else { throw OutboxError.scopeExpired }
    _ = try await withCheckedThrowingContinuation { runtime.ensureSession(sessionId, sink: .continuation($0)) }
    guard runtime.workspace == workspace, runtime.userId == user else { throw OutboxError.scopeExpired }
    let result = try await runtime.workspaceCall(RuntimeContract.Calls.RetryPendingInput.self) { _, _ in
      RuntimeContract.ForgetPendingInputParams(sessionId: sessionId, inputId: inputId)
    }
    return result.state
  }
  var forgetInput: @MainActor (String, String, String, String) async throws -> Void = { workspace, user, sessionId, inputId in
    guard let runtime = DataRuntime.current, runtime.workspace == workspace, runtime.userId == user else { throw OutboxError.scopeExpired }
    _ = try await runtime.workspaceCall(RuntimeContract.Calls.ForgetPendingInput.self) { _, _ in
      RuntimeContract.ForgetPendingInputParams(sessionId: sessionId, inputId: inputId)
    }
  }
  var turn: @MainActor (_ payload: String) async throws -> String = { payload in
    guard let runtime = DataRuntime.current else { throw OutboxError.scopeExpired }
    return try await withCheckedThrowingContinuation { runtime.sendTurn(payload, sink: .continuation($0)) }
  }
  var readEdit: @MainActor (_ payload: String) async throws -> String = { payload in
    guard let runtime = DataRuntime.current else { throw OutboxError.scopeExpired }
    return try await withCheckedThrowingContinuation {
      runtime.dispatchTurn(payload, sink: .continuation($0), billing: nil, edit: true)
    }
  }

  static let live = SessionSendEnvironment(
    store: { OutboxSession.shared.outboxStore(user: $0, workspace: $1) },
    services: { OutboxSession.shared.services },
    inflight: OutboxSession.published.inflight,
    serverCreated: { OutboxSession.shared.serverCreated($0) },
    foreground: { id, active in
      if active { OutboxSession.shared.setForeground(id) } else { OutboxSession.shared.leaveForeground(id) }
    },
    control: SessionControl.live,
    composer: .live
  )
}

extension SessionController {
  func startSender(_ state: SessionListState) {
    guard sender == nil else { return }
    let sender = SessionSender(
      sessionId: sessionId, store: environment.store(state.userId, state.workspaceId),
      services: environment.services(), inflight: environment.inflight
    )
    let scope = state.key
    sender.changed = { [weak self] in
      guard let self, self.source.state.key == scope else { return }
      self.renderComposer()
    }
    sender.clearDraft = { [weak self] token in
      guard let self, self.source.state.key == scope else { return }
      self.chat.clearDraft(token: token)
    }
    sender.restoreDraft = { [weak self] token in
      guard let self, self.source.state.key == scope else { return }
      self.chat.restoreDraft(token: token)
    }
    composerModel.changed = { [weak self] in self?.renderComposer() }
    control.changed = { [weak self] in self?.renderComposer() }
    self.sender = sender
    environment.foreground(sessionId, true)
    if persistsDraft { chat.setDraftKey("draft:\(state.userId):\(state.workspaceId):\(sessionId)") }
  }

  func wireSendEvents() {
    composerModel.changed = { [weak self] in self?.renderComposer() }
    chat.onSend = { [weak self] body in
      guard let self, !SessionActions.isDeleting(self.source.state.workspaceId, self.sessionId), !self.planDecision.pending
      else { return }
      if self.isDraftTab {
        self.submitDraftTab(body)
        return
      }
      var submitBody = body
      if self.isPaSession {
        submitBody["isPaSession"] = true
        submitBody["queue"] = false
        if let holdMs = self.activePaSetting?.holdMs {
          submitBody["paHoldMs"] = holdMs
        }
      }
      self.sender?.submit(
        submitBody,
        choice: self.composerModel.sendChoice,
        role: self.composerModel.sendRole,
        mcpServerIds: self.composerModel.sendMcpServerIds
      )
    }
    chat.onRetrySend = { [weak self] body in
      if body["pendingActions"] as? Bool == true { self?.presentPendingActions(body["id"] as? String) }
      else if body["forget"] as? Bool == true { self?.confirmForgetPendingInput(body["id"] as? String) }
      else if let id = body["id"] as? String { self?.sender?.retry(id) }
    }
    chat.onComposerOptionChange = { [weak self] body in self?.composerModel.change(body) }
    // The conversation composer is the new-chat composer (web's mobile session page): a card
    // with +, the run-config chip and Send, no @ button; the chip opens the run-config sheet.
    chat.composer.cardStyle = true
    // At rest one line (+, prompt, agent mark ⌄, Send); the card opens while editing.
    chat.composer.restsCollapsed = true
    chat.composer.onRunConfig = { [weak self] in self?.presentRunConfig() }
    chat.composer.onMcpSelectionChange = { [weak self] ids in self?.composerModel.setSelectedMcpIds(ids) }
    // Quotes need the conversation's computer to advertise `messageQuotes` (web gate).
    chat.composer.quotesSupported = { [weak self] in self?.supportsMessageQuotes == true }
    chat.onStop = { [weak self] _ in self?.controlTurn("stop") }
    chat.onSteer = { [weak self] body in self?.controlTurn("steer", messageId: body["id"] as? String) }
    chat.onQueueAction = { [weak self] action in self?.handleQueueAction(action) }
    chat.onQueueEditSave = { [weak self] payload in self?.saveQueueEdit(payload) }
    chat.onQueueEditCancel = { [weak self] cid in self?.cancelQueueEdit(cid: cid) }
  }

  /// A computer that catches up, comes online or a runtime that becomes ready changes the
  /// creation options; the composer reads them again while its last read was incomplete.
  func observeAgentRoles() -> NSObjectProtocol {
    NotificationCenter.default.addObserver(forName: .lodyRolesChanged, object: nil, queue: .main) { [weak self] note in
      let eventScope = note.userInfo?["scopeKey"] as? String
      MainActor.assumeIsolated {
        guard let self, eventScope == self.source.state.key else { return }
        self.composerModel.rolesChanged()
      }
    }
  }

  func observeMcpCatalog() -> NSObjectProtocol {
    NotificationCenter.default.addObserver(forName: .lodyMcpCatalogChanged, object: nil, queue: .main) { [weak self] note in
      let eventScope = note.userInfo?["scopeKey"] as? String
      MainActor.assumeIsolated {
        guard let self, eventScope == self.source.state.key else { return }
        self.composerModel.mcpCatalogChanged()
      }
    }
  }

  func observeCreationOptions() -> NSObjectProtocol {
    NotificationCenter.default.addObserver(forName: .lodyDataRuntimeEvent, object: nil, queue: .main) { [weak self] note in
      let optionsChanged = note.userInfo?["creationOptionsChanged"] as? Bool == true
      let live = note.userInfo?["state"] as? String == "live"
      guard optionsChanged || live else { return }
      MainActor.assumeIsolated {
        guard let self, DataRuntime.current?.workspace == self.source.state.workspaceId else { return }
        self.pendingRoleRefresh = self.pendingRoleRefresh || optionsChanged
        self.optionsRefresh?.cancel()
        self.optionsRefresh = Task { [weak self] in
          do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
          guard let self else { return }
          let refreshRoles = self.pendingRoleRefresh
          self.pendingRoleRefresh = false
          self.composerModel.optionsChanged(refreshRoles: refreshRoles)
        }
      }
    }
  }

  var supportsMessageQuotes: Bool {
    let catalog = source.state.catalog
    guard let session = catalog.session(sessionId) else { return false }
    return (catalog.machineCapabilities[session.machineId]?[ChatMessageQuote.capability] ?? 0) >= 1
  }

  private func retryPendingInput(_ id: String) {
    let workspace = source.state.workspaceId, user = source.state.userId
    Task { @MainActor [weak self] in
      guard let self, self.source.state.workspaceId == workspace, self.source.state.userId == user else { return }
      do {
        let result = try await self.environment.retryInput(workspace, user, self.sessionId, id)
        guard self.source.state.workspaceId == workspace, self.source.state.userId == user else { return }
        switch result {
        case .settled: try await self.sender?.discardPending(id)
        case .accepted: try await self.sender?.confirmPending(id)
        case .queued: try await self.sender?.markQueued(id)
        case .notSaved: try await self.sender?.markNotSaved(id)
        case .terminal: try await self.sender?.markTerminal(id)
        case .pending: break
        }
      } catch {
        guard self.source.state.workspaceId == workspace, self.source.state.userId == user else { return }
        LodyToastOverlay.shared.show(message: String(localized: "send.recover.failed", bundle: .lody), kind: .error)
      }
    }
  }

  private func presentPendingActions(_ selectedId: String?) {
    guard let record = sender?.record, record.sendId == selectedId, ["unknown", "uploaded"].contains(record.phase) else { return }
    let workspace = source.state.workspaceId, user = source.state.userId, inputId = record.sendId
    let alert = UIAlertController(title: String(localized: "send.recover.title", bundle: .lody),
      message: String(localized: "send.recover.message", bundle: .lody), preferredStyle: .alert)
    alert.addAction(UIAlertAction(title: String(localized: "send.recover.action", bundle: .lody), style: .default) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self, self.source.state.workspaceId == workspace, self.source.state.userId == user,
              self.sender?.record?.sendId == inputId else { return }
        self.retryPendingInput(inputId)
      }
    })
    alert.addAction(UIAlertAction(title: String(localized: "send.forget.action", bundle: .lody), style: .destructive) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self, self.source.state.workspaceId == workspace, self.source.state.userId == user,
              self.sender?.record?.sendId == inputId else { return }
        self.forgetPendingInput(inputId, workspace: workspace, user: user)
      }
    })
    alert.addAction(UIAlertAction(title: String(localized: "common.cancel", bundle: .lody), style: .cancel))
    present(alert, animated: true)
  }

  private func confirmForgetPendingInput(_ selectedId: String?) {
    guard let inputId = selectedId ?? sender?.record?.sendId, !inputId.isEmpty else { return }
    let workspace = source.state.workspaceId, user = source.state.userId
    SettingsPage.confirm(from: self, title: String(localized: "send.forget.title", bundle: .lody),
      message: String(localized: "send.forget.message", bundle: .lody), action: String(localized: "send.forget.action", bundle: .lody), destructive: true) { [weak self] in
      self?.forgetPendingInput(inputId, workspace: workspace, user: user)
    }
  }

  private func forgetPendingInput(_ inputId: String, workspace: String, user: String) {
    Task { @MainActor [weak self] in
      guard let self, self.source.state.workspaceId == workspace, self.source.state.userId == user else { return }
      do {
        try await self.environment.forgetInput(workspace, user, self.sessionId, inputId)
        guard self.source.state.workspaceId == workspace, self.source.state.userId == user else { return }
        try await self.sender?.discardPending(inputId)
      } catch {
        guard self.source.state.workspaceId == workspace, self.source.state.userId == user else { return }
        LodyToastOverlay.shared.show(message: String(localized: "send.forget.failed", bundle: .lody), kind: .error)
      }
    }
  }

  func controlTurn(_ action: String, messageId: String? = nil) {
    guard let session = source.state.catalog.session(sessionId), let state = feed?.state else { return }
    control.act(
      action, messageId: messageId, session: session, transcript: state.transcript, live: state.controlReady,
      overflow: state.overflow, steerable: composerModel.steerable
    )
  }

  func renderComposer() {
    guard isViewLoaded, let session = activeSession else { return }
    if !isDraftTab, sender?.record?.creation == nil {
      if let feed, !feed.watching { feed.start() }
      if mentions == nil { renderMentions(source.state, session) }
    }
    renderComposer(session, feed?.state ?? SessionFeedState())
  }

  /// Creates the shared-directory Tab and sends its first turn through the shared Outbox pipeline
  /// (same createSession + sendTurn flow as CreateSessionHostController).
  func submitDraftTab(_ body: [String: Any]) {
    let state = source.state
    guard let draft = draftTab,
          state.workspace?.resolvedMode == .plaintext,
          !state.userId.isEmpty, !state.workspaceId.isEmpty,
          let agentConfigId = draft.agentConfigId ?? composerModel.matchedAgentConfigId,
          let store = environment.store(state.userId, state.workspaceId),
          let parentSessionId = draft.parentSessionId, !parentSessionId.isEmpty,
          var send = SessionSender.object(body) else {
      draftRestoreToken += 1
      chat.restoreDraft(token: draftRestoreToken)
      LodyToastOverlay.shared.show(message: String(localized: "session.tabs.failed", bundle: .lody), kind: .error)
      return
    }
    let message = body["text"] as? String ?? ""
    let shown = (body["displayText"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    let title = CreateDraftRecord.title(shown ?? message, fallback: String(localized: "session.tabs.defaultTitle", bundle: .lody))
    let createdAt = CreateDraftRecord.now()
    var sessionValue: [String: OutboxValue] = [
      "id": .string(sessionId),
      "projectId": .string(draft.projectId),
      "machineId": .string(draft.machineId),
      "cliType": .string(draft.cliType),
      "agentType": .string(draft.agentType),
      "agentConfigId": .string(agentConfigId),
      "parentSessionId": .string(parentSessionId),
      "title": .string(title),
      "status": .string("idle"),
      "archived": .bool(false),
      "pinned": .bool(false),
      "createdAt": .string(createdAt),
    ]
    if let branch = draft.branchName, !branch.isEmpty { sessionValue["branchName"] = .string(branch) }
    var creationFields: [String: Any] = [
      "workspaceId": state.workspaceId,
      "sessionId": sessionId,
      "parentSessionId": parentSessionId,
      "machineId": draft.machineId,
      "agentConfigId": agentConfigId,
      "userId": state.userId,
      "title": title,
    ]
    if let role = composerModel.activeRole?.role {
      creationFields["agentRoleId"] = role.id
      creationFields["agentRoleRevision"] = role.revision
    }
    send["choice"] = .object(composerModel.explicitSendChoice)
    send["agentRoleId"] = composerModel.sendRole
    if let mcpServerIds = composerModel.sendMcpServerIds {
      send["mcpServerIds"] = .array(mcpServerIds.map(OutboxValue.string))
    }
    send["creation"] = .string(Self.json(creationFields))
    send["phase"] = .string("waiting")
    let record = OutboxRecord(session: sessionValue, send: send)
    draftTabSubmitted = true
    let put = store.put(record)
    render()
    Task { @MainActor in
      guard case .failure = await put.result else { return }
      store.put(record.with(phase: "failed", reason: String(localized: "send.error.draftSaveShort", bundle: .lody)))
    }
  }

  func renderComposer(_ session: SessionItem, _ feed: SessionFeedState) {
    let state = source.state, live = feed.status == "live"
    composerModel.hydrate(
      pending: sender?.record, ready: sender?.ready == true,
      snapshot: feed.composerJSON.flatMap { CreateJSON.decode(ModelChoice.self, $0) },
      role: Self.composerRole(feed.composerJSON),
      mcpServerIds: Self.composerMcpIds(feed.composerJSON),
      turnKey: feed.composerTurnKey
    )
    let project = state.catalog.projects.first { $0.id == session.projectId }
    // A multi-repository project's session reads workspace-wide options, as a plain chat.
    let optionsProject = project?.id.hasPrefix(CreateSessionSelection.groupPrefix) == true ? nil : project?.id
    composerModel.load(workspaceId: state.workspaceId, projectId: optionsProject, session: session, isDraftTab: isDraftTab)
    let billable = feed.sendReady ? feed.billableTurnCount : nil
    composerModel.watchTier(workspaceId: state.workspaceId, userId: state.userId, watch: (billable ?? 0) >= 25)
    let locked = SessionQuota.locked(count: billable, tier: composerModel.tier)
    announceQuota(live: live, locked: locked)
    let steerable = composerModel.steerable
    let behavior = queuedMessageBehavior
    let context = OutboxForeground(
      live: feed.sendReady, overflow: feed.overflow, serverCreated: environment.serverCreated(sessionId), steerable: steerable,
      isPaSession: isPaSession,
      promptBusy: OutboxDispatcher.busy.contains(session.status), queuedMessageBehavior: behavior, transcript: feed.transcript
    )
    let inputs = SessionSender.Inputs(
      userId: state.userId, connected: state.connected && !state.loading, session: session, context: context
    )
    if let sender, sender.inputs != inputs { sender.update(inputs) }
    let control = self.control.state(
      session: session, transcript: feed.transcript, live: feed.controlReady, overflow: feed.overflow, steerable: steerable
    )
    let deleting = SessionActions.isDeleting(state.workspaceId, sessionId)
    let draft = isDraftTab
    let draftReady = draft && state.workspace?.resolvedMode == .plaintext
      && !state.userId.isEmpty && !state.workspaceId.isEmpty
      && (session.agentConfigId ?? composerModel.matchedAgentConfigId) != nil
    var composer: [String: Any] = [
      "editable": !session.archived && !deleting && !locked,
      "canSend": (draft ? draftReady : sender?.canSend == true) && !deleting && !locked && !planDecision.pending && !errorRetry.pending,
      "canMutateQueue": !session.archived && !deleting && !locked && (feed.sendReady || feed.controlReady) && !queueEditState.busy,
      "sending": sender?.sending == true,
      "running": control.running || sender?.awaitingReply == true,
      "canStop": control.canStop, "stopping": control.stopping, "controlling": control.controlling,
      "steerID": control.steerID, "steerInterrupts": control.steerInterrupts,
      "queuedMessageBehavior": behavior,
      "isPaSession": isPaSession,
      "notice": feed.overflow ? String(localized: "chat.notice.syncStopped", bundle: .lody) : "",
      "quotaNotice": locked ? "" : quotaNotice(feed.billableTurnCount, live: live),
      "quotaLocked": locked,
      "reconnect": feed.overflow,
      "connection": draft ? "" : connection(feed),
      "placeholder": placeholder(session, locked: locked),
    ]
    let busy = control.running || sender?.awaitingReply == true || sender?.sending == true || OutboxDispatcher.busy.contains(session.status)
    composer["actionBar"] = draft ? [:] : actionBarState(session, busy: busy)
    composer["usage"] = sessionUsage(session, feed: feed)
    adjustComposer(&composer)
    apply("composer", Self.json(composer), chat.setComposerState)
    chat.setLiveStatusLabel(draft ? nil : SessionLiveStatusLabel.text(for: feed.liveStatus))
    apply("options", composerModel.optionsJSON, chat.setComposerOptions)
    chat.composer.mcpState = composerModel.mcpState(disabled: session.archived || deleting || locked || sender?.sending == true)
    if let sheet = runConfigSheet {
      let rows = composerModel.runConfig
      if rows.isEmpty || session.archived || deleting {
        runConfigSheet = nil
        sheet.dismissCleanly()
      } else if !sheet.isDismissPending {
        if sheet.state.runConfig != rows { sheet.state.runConfig = rows }
        if let open = sheet.state.openInSheet,
           !rows.contains(where: { $0.id == open && !$0.options.isEmpty }) {
          sheet.state.openInSheet = nil
        }
      }
    }
    apply("pending", sender?.pendingSendJSON ?? "", chat.setPendingSendJSON)
    renderDecisions(feed)
    renderEditable(feed, enabled: live && state.connected && !state.loading && !session.archived && sender?.sending != true
      && !control.controlling && !feed.overflow && !deleting && !locked)
  }

  private func sessionUsage(_ session: SessionItem, feed: SessionFeedState) -> [String: Any]? {
    var usage = feed.usageJSON.flatMap { CreateJSON.decode(ChatSessionUsage.self, $0) } ?? ChatSessionUsage()
    let model = CreateLogic.selectedModelId(composerModel.capability, composerModel.active)
    let catalog = RemoteSettingsContext.current().agentUsage[session.machineId]
    if catalog != nil || (model != nil && model != usage.modelId) { usage.quota = nil }
    if let quota = SessionUsageSelection.quota(catalog, configId: session.agentConfigId, provider: session.agentType, model: model) {
      usage.quota = .init(name: quota.name, windows: quota.windows.map {
        .init(label: $0.label, usedPercent: $0.usedPercent, duration: $0.duration, resetsAt: $0.resetsAt)
      })
    }
    let previousLabel = model == usage.modelId ? usage.modelLabel : nil
    usage.modelLabel = composerModel.capability?.models.first { $0.id == model }?.name ?? previousLabel ?? model
    usage.quotaEligible = usage.quota != nil
    guard usage.visible, let data = try? JSONEncoder().encode(usage) else { return nil }
    return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
  }

  func apply(_ key: String, _ value: String, _ set: (String) -> Void) {
    guard rendered[key] != value else { return }
    rendered[key] = value
    set(value)
  }

  private func connection(_ feed: SessionFeedState) -> String {
    if feed.overflow || feed.status == "live" {
      connectingTask?.cancel()
      connectingTask = nil
      connectingShown = false
      return ""
    }
    if ["offline", "failed", "stopped"].contains(feed.status) {
      connectingTask?.cancel()
      connectingTask = nil
      connectingShown = false
      return "paused"
    }
    if connectingShown { return "connecting" }
    if connectingTask == nil {
      connectingTask = Task { @MainActor [weak self] in
        do { try await Task.sleep(for: .milliseconds(4000)) } catch { return }
        guard let self else { return }
        self.connectingTask = nil
        self.connectingShown = true
        self.renderComposer()
      }
    }
    return ""
  }

  private func placeholder(_ session: SessionItem, locked: Bool) -> String {
    if session.archived { return String(localized: "chat.composer.archived", bundle: .lody) }
    if locked { return "" }
    // Web: "Work with <assistant>" — the Agent Role when one is, else the conversation's agent.
    guard let name = composerModel.activeRole?.role.name ?? composerModel.agentName, !name.isEmpty else {
      return String(localized: "chat.composer.placeholder", bundle: .lody)
    }
    return String.localizedStringWithFormat(String(localized: "create.composer.placeholderAgent", bundle: .lody), name)
  }

  /// The Role the latest turn ran as, from the runtime's composer projection: absent is unknown,
  /// null an explicit None.
  static func composerRole(_ json: String?) -> String?? {
    guard let data = json?.data(using: .utf8),
          let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let value = object["agentRoleId"] else { return nil }
    if let id = value as? String, !id.isEmpty { return .some(id) }
    return value is NSNull ? .some(nil) : nil
  }

  /// The conversation's persisted MCP server selection from the runtime's composer projection.
  static func composerMcpIds(_ json: String?) -> [String]? {
    guard let data = json?.data(using: .utf8),
          let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let ids = object["mcpServerIds"] as? [String] else { return nil }
    return ids
  }

  /// Web's mobile run-config sheet from the composer chip, the same sheet as a new chat.
  func presentRunConfig() {
    guard presentedViewController == nil, runConfigSheet?.isActive != true else { return }
    let rows = composerModel.runConfig
    guard !rows.isEmpty else { return }
    chat.endEditing(true)
    let state = CreatePanelState()
    state.runConfig = rows
    state.onPick = { [weak self, weak state] row, option in
      guard let self else { return }
      self.composerModel.pick(row, option)
      state?.runConfig = self.composerModel.runConfig
    }
    let sheet = CreateRunConfigSheetController(state: state)
    sheet.view.accessibilityIdentifier = "session-run-config"
    runConfigSheet = sheet
    present(sheet, animated: UIView.areAnimationsEnabled)
  }

  private func quotaNotice(_ count: Int?, live: Bool) -> String {
    guard live, let remaining = SessionQuota.remaining(count: count, tier: composerModel.tier) else { return "" }
    if remaining == 0 { return String(localized: "chat.composer.freeTurnLimit", bundle: .lody) }
    return String.localizedStringWithFormat(String(localized: "chat.composer.freeTurnsRemaining", bundle: .lody), remaining)
  }

  private func announceQuota(live: Bool, locked: Bool) {
    guard live, composerModel.tier != nil, quotaEntry == "pending" else { return }
    quotaEntry = locked ? "closed" : "open"
    guard locked else { return }
    let alert = UIAlertController(
      title: String(localized: "chat.composer.freeTurnLimitTitle", bundle: .lody),
      message: String(localized: "chat.composer.freeTurnLimitBody", bundle: .lody), preferredStyle: .alert
    )
    alert.addAction(UIAlertAction(title: String(localized: "common.ok", bundle: .lody), style: .default))
    present(alert, animated: true)
  }
}
