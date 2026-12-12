import LodyCore
import UIKit

extension SessionController {
  var isPaSession: Bool {
    source.state.catalog.isPaSession(sessionId)
  }

  var activePaSetting: WorkspaceHebi8PaSetting? {
    if let paSettingOverride, paSettingOverride.paSessionId == sessionId {
      return paSettingOverride
    }
    return source.state.catalog.hebi8Pa
  }

  func wirePaEvents() {
    chat.onPaToggleReaction = { [weak self] targetId, turnId, emoji, active, quote in
      self?.togglePaReaction(targetId: targetId, turnId: turnId, emoji: emoji, active: active, quote: quote)
    }
    chat.onPaOptimisticReactionsReconciled = { [weak self] reconciled in
      self?.paOptimisticReactions = reconciled
    }
    chat.onPaFlushHold = { [weak self] in
      self?.flushPaHold()
    }
    chat.onPaOpenContextTree = { [weak self] nodeId in
      self?.presentPaContextTree(initialNodeId: nodeId)
    }
    chat.onPaOpenWakeupDetail = { [weak self] wakeup in
      self?.presentPaWakeupDetail(wakeup)
    }
  }

  func renderPaState(_ state: SessionListState) {
    if let override = paSettingOverride, state.catalog.hebi8Pa == override {
      paSettingOverride = nil
    }
    let enabled = isPaSession
    guard enabled else {
      if chat.paConfig.enabled {
        chat.paConfig = ChatPaConfig()
      }
      return
    }
    if !paOptimisticReactions.isEmpty {
      paOptimisticReactions = PaTranscript.reconcileOptimisticReactions(
        paOptimisticReactions,
        entries: chat.transcript.entries
      )
    }
    let setting = activePaSetting
    let displayName = setting?.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
    let resolvedName = (displayName?.isEmpty == false ? displayName! : "Hebi8")
    let resolvedStyle = PaLocalStylePreference.resolve(workspaceId: state.workspaceId, setting: setting)
    let next = ChatPaConfig(
      enabled: true,
      style: resolvedStyle.rawValue,
      displayName: resolvedName,
      avatar: setting?.avatar ?? "",
      holdMs: setting?.holdMs ?? WorkspaceHebi8PaSetting.defaultHoldMs,
      quickReactions: setting?.quickReactions ?? ChatPaConfig.defaultQuickReactions,
      optimisticReactions: paOptimisticReactions
    )
    if chat.paConfig != next {
      chat.paConfig = next
    }
    chat.setNavigationTitle(resolvedName)
  }

  func presentPaContextTree(initialNodeId: String? = nil) {
    let host = parent ?? self
    guard host.presentedViewController == nil else { return }
    chat.endEditing(true)
    PaContextTreeSheetController.present(from: host, service: paService, initialNodeId: initialNodeId)
  }

  func presentPaSettings() {
    let host = parent ?? self
    guard host.presentedViewController == nil else { return }
    chat.endEditing(true)
    let state = source.state
    let fallbackHost = activeSession?.machineId ?? ""
    let setting = activePaSetting ?? WorkspaceHebi8PaSetting(
      paSessionId: sessionId,
      hostMachineId: fallbackHost
    )
    PaSettingsSheetController.present(
      from: host,
      workspaceId: state.workspaceId,
      setting: setting,
      catalog: state.catalog,
      presence: state.presence,
      service: paService,
      onLocalStyleChanged: { [weak self] in
        guard let self else { return }
        self.renderPaState(self.source.state)
        self.renderComposer()
      }
    ) { [weak self] updated in
      guard let self else { return }
      self.paSettingOverride = updated
      self.renderPaState(self.source.state)
      self.renderComposer()
    }
  }

  func presentPaWakeupDetail(_ wakeup: ChatPaWakeup) {
    let host = parent ?? self
    guard host.presentedViewController == nil else { return }
    chat.endEditing(true)
    let detail = PaWakeupDetailSheetController(wakeup: wakeup)
    let nav = UINavigationController(rootViewController: detail)
    nav.modalPresentationStyle = .pageSheet
    if let sheet = nav.sheetPresentationController {
      sheet.detents = [.medium(), .large()]
      sheet.prefersGrabberVisible = true
    }
    host.present(nav, animated: UIView.areAnimationsEnabled)
  }

  private func togglePaReaction(
    targetId: String,
    turnId: String,
    emoji: String,
    active: Bool,
    quote: String
  ) {
    let previous = paOptimisticReactions[targetId]?[emoji]
    var targetMap = paOptimisticReactions[targetId] ?? [:]
    targetMap[emoji] = active
    paOptimisticReactions[targetId] = targetMap
    renderPaState(source.state)

    Task { @MainActor [weak self] in
      guard let self else { return }
      do {
        let wireQuote = ChatPaReplyTo.clampWireQuote(quote)
        _ = try await self.paService.react(.init(
          turnId: turnId.isEmpty ? nil : turnId,
          targetId: targetId,
          quote: wireQuote.isEmpty ? nil : wireQuote,
          emoji: emoji,
          active: active
        ))
        let reconciled = PaTranscript.reconcileOptimisticReactions(
          self.paOptimisticReactions,
          entries: self.chat.transcript.entries
        )
        if reconciled != self.paOptimisticReactions {
          self.paOptimisticReactions = reconciled
          self.renderPaState(self.source.state)
        }
      } catch {
        guard self.paOptimisticReactions[targetId]?[emoji] == active else { return }
        var rollback = self.paOptimisticReactions[targetId] ?? [:]
        if let previous {
          rollback[emoji] = previous
        } else {
          rollback.removeValue(forKey: emoji)
        }
        if rollback.isEmpty {
          self.paOptimisticReactions.removeValue(forKey: targetId)
        } else {
          self.paOptimisticReactions[targetId] = rollback
        }
        self.renderPaState(self.source.state)
        LodyToastOverlay.shared.show(
          message: String(localized: "pa.reaction.failed", bundle: .lody),
          kind: .error
        )
      }
    }
  }

  private func flushPaHold() {
    Task { @MainActor [weak self] in
      guard let self else { return }
      do {
        _ = try await self.paService.flushHold()
      } catch {
        LodyToastOverlay.shared.show(
          message: String(localized: "pa.delivery.flushFailed", bundle: .lody),
          kind: .error
        )
      }
    }
  }
}

/// Native detail sheet for inspecting a minimal Option A PA wakeup capsule.
@MainActor
private final class PaWakeupDetailSheetController: UIViewController {
  private let wakeup: ChatPaWakeup

  init(wakeup: ChatPaWakeup) {
    self.wakeup = wakeup
    super.init(nibName: nil, bundle: nil)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func viewDidLoad() {
    super.viewDidLoad()
    title = String(localized: "pa.wakeup.detailTitle", bundle: .lody)
    view.backgroundColor = .systemBackground
    view.accessibilityIdentifier = "pa-wakeup-detail-sheet"
    navigationItem.rightBarButtonItem = UIBarButtonItem(
      barButtonSystemItem: .close,
      target: self,
      action: #selector(closeSheet)
    )

    let scroll = UIScrollView()
    scroll.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(scroll)

    let stack = UIStackView()
    stack.axis = .vertical
    stack.spacing = 12
    stack.translatesAutoresizingMaskIntoConstraints = false
    scroll.addSubview(stack)

    if let source = wakeup.source, !source.isEmpty {
      let badge = UILabel()
      badge.font = .preferredFont(forTextStyle: .caption1)
      badge.textColor = .secondaryLabel
      badge.text = String.localizedStringWithFormat(
        String(localized: "pa.wakeup.sourceLabel", bundle: .lody),
        source
      )
      stack.addArrangedSubview(badge)
    }

    if let summary = wakeup.summary, !summary.isEmpty {
      let heading = UILabel()
      heading.font = .preferredFont(forTextStyle: .headline)
      heading.textColor = .label
      heading.numberOfLines = 0
      heading.text = summary
      stack.addArrangedSubview(heading)
    }

    let body = UITextView()
    body.isEditable = false
    body.isScrollEnabled = false
    body.backgroundColor = .secondarySystemBackground
    body.layer.cornerRadius = 12
    body.textContainerInset = UIEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
    body.font = .preferredFont(forTextStyle: .body)
    body.textColor = .label
    body.text = (wakeup.detail?.isEmpty == false ? wakeup.detail : wakeup.summary) ?? ""
    stack.addArrangedSubview(body)

    NSLayoutConstraint.activate([
      scroll.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
      scroll.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
      scroll.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
      scroll.bottomAnchor.constraint(equalTo: view.bottomAnchor),

      stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 16),
      stack.leadingAnchor.constraint(equalTo: scroll.frameLayoutGuide.leadingAnchor, constant: 16),
      stack.trailingAnchor.constraint(equalTo: scroll.frameLayoutGuide.trailingAnchor, constant: -16),
      stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -24),
    ])
  }

  @objc private func closeSheet() {
    dismiss(animated: true)
  }
}
