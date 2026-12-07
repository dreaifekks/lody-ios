import LodyCore
import UIKit

/// Native sheet for renaming a conversation with an optional trailing AI sparkle action
/// that regenerates a draft title from recent conversation history without auto-saving.
@MainActor
final class RenameSessionSheetController: UIViewController, UITextFieldDelegate {
  private let sessionId: String
  private let workspaceId: String
  private let initialTitle: String
  private let source: SessionSource
  private let generateTitle: @MainActor (_ requestId: String) async throws -> RuntimeContract.GenerateSessionTitleResult
  private let cancelGenerate: @MainActor (_ requestId: String) async -> Void
  private let onSave: @MainActor (_ title: String) -> Void

  private let cancelButton = UIButton(type: .system)
  private let saveButton = UIButton(type: .system)
  private let inputContainer = UIView()
  private let textField = UITextField()
  private let aiButton = UIButton(type: .system)
  private let spinner = UIActivityIndicatorView(style: .medium)
  private let feedbackLabel = UILabel()
  private let contentStack = UIStackView()

  private enum GenerationState {
    case idle(error: String?)
    case generating(requestId: String, task: Task<Void, Never>)
    case dismissed

    var isGenerating: Bool {
      if case .generating = self { return true }
      return false
    }

    var errorMessage: String? {
      if case .idle(let error) = self { return error }
      return nil
    }
  }

  private var generationState: GenerationState = .idle(error: nil)
  private var observers: [NSObjectProtocol] = []

  init(
    session: SessionItem,
    workspaceId: String,
    source: SessionSource,
    generateTitle: @escaping @MainActor (_ requestId: String) async throws -> RuntimeContract.GenerateSessionTitleResult,
    cancelGenerate: @escaping @MainActor (_ requestId: String) async -> Void,
    onSave: @escaping @MainActor (_ title: String) -> Void
  ) {
    sessionId = session.id
    self.workspaceId = workspaceId
    initialTitle = session.title
    self.source = source
    self.generateTitle = generateTitle
    self.cancelGenerate = cancelGenerate
    self.onSave = onSave
    super.init(nibName: nil, bundle: nil)
    modalPresentationStyle = .pageSheet
    if let sheet = sheetPresentationController {
      sheet.detents = [
        .custom(identifier: .init("renameCompact")) { [weak self] context in
          guard let self else { return min(160, context.maximumDetentValue) }
          return min(self.measuredSheetHeight(), context.maximumDetentValue)
        },
      ]
      sheet.prefersGrabberVisible = true
      sheet.prefersScrollingExpandsWhenScrolledToEdge = false
    }
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  isolated deinit {
    if case .generating(_, let task) = generationState {
      task.cancel()
    }
    for token in observers {
      NotificationCenter.default.removeObserver(token)
    }
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .lodyGround
    view.accessibilityIdentifier = "rename-session-sheet"

    var cancelConfig = UIButton.Configuration.plain()
    cancelConfig.title = String(localized: "common.cancel", bundle: .lody)
    cancelConfig.baseForegroundColor = .label
    cancelButton.configuration = cancelConfig
    cancelButton.accessibilityIdentifier = "rename-session-cancel"
    cancelButton.addAction(UIAction { [weak self] _ in
      self?.dismissSheet()
    }, for: .touchUpInside)

    var saveConfig = UIButton.Configuration.filled()
    saveConfig.title = String(localized: "common.save", bundle: .lody)
    saveConfig.cornerStyle = .capsule
    saveConfig.baseBackgroundColor = .lodyAccent
    saveConfig.baseForegroundColor = .systemBackground
    saveButton.configuration = saveConfig
    saveButton.accessibilityIdentifier = "rename-session-save"
    saveButton.addAction(UIAction { [weak self] _ in
      self?.commitRename()
    }, for: .touchUpInside)

    let header = makeHeader()

    inputContainer.backgroundColor = .secondarySystemBackground
    inputContainer.layer.cornerRadius = 12
    inputContainer.layer.cornerCurve = .continuous

    textField.text = initialTitle
    textField.placeholder = String(localized: "session.rename.placeholder", bundle: .lody)
    textField.font = .preferredFont(forTextStyle: .body)
    textField.adjustsFontForContentSizeCategory = true
    textField.textColor = .label
    textField.returnKeyType = .done
    textField.clearButtonMode = .never
    textField.delegate = self
    textField.accessibilityIdentifier = "rename-session-input"
    textField.addTarget(self, action: #selector(textDidChange), for: .editingChanged)

    let symbolConfig = UIImage.SymbolConfiguration(pointSize: 16, weight: .medium)
    aiButton.setImage(UIImage(systemName: "sparkles", withConfiguration: symbolConfig), for: .normal)
    aiButton.tintColor = .secondaryLabel
    aiButton.accessibilityIdentifier = "rename-session-generate-title"
    aiButton.addAction(UIAction { [weak self] _ in
      self?.handleAiGenerateTap()
    }, for: .touchUpInside)

    spinner.hidesWhenStopped = true
    spinner.color = .secondaryLabel
    spinner.isUserInteractionEnabled = false

    feedbackLabel.font = .preferredFont(forTextStyle: .footnote)
    feedbackLabel.adjustsFontForContentSizeCategory = true
    feedbackLabel.numberOfLines = 0
    feedbackLabel.accessibilityIdentifier = "rename-session-feedback"

    for child in [textField, aiButton, spinner] {
      child.translatesAutoresizingMaskIntoConstraints = false
      inputContainer.addSubview(child)
    }

    for arranged in [header, inputContainer, feedbackLabel] {
      contentStack.addArrangedSubview(arranged)
    }
    contentStack.axis = .vertical
    contentStack.spacing = 12
    contentStack.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(contentStack)

    NSLayoutConstraint.activate([
      contentStack.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 16),
      contentStack.leadingAnchor.constraint(equalTo: view.layoutMarginsGuide.leadingAnchor),
      contentStack.trailingAnchor.constraint(equalTo: view.layoutMarginsGuide.trailingAnchor),

      inputContainer.heightAnchor.constraint(greaterThanOrEqualToConstant: 48),
      textField.leadingAnchor.constraint(equalTo: inputContainer.leadingAnchor, constant: 12),
      textField.trailingAnchor.constraint(equalTo: aiButton.leadingAnchor, constant: -4),
      textField.topAnchor.constraint(equalTo: inputContainer.topAnchor, constant: 6),
      textField.bottomAnchor.constraint(equalTo: inputContainer.bottomAnchor, constant: -6),
      textField.heightAnchor.constraint(greaterThanOrEqualToConstant: 36),

      aiButton.trailingAnchor.constraint(equalTo: inputContainer.trailingAnchor, constant: -2),
      aiButton.centerYAnchor.constraint(equalTo: inputContainer.centerYAnchor),
      aiButton.widthAnchor.constraint(equalToConstant: 44),
      aiButton.heightAnchor.constraint(equalToConstant: 44),

      spinner.centerXAnchor.constraint(equalTo: aiButton.centerXAnchor),
      spinner.centerYAnchor.constraint(equalTo: aiButton.centerYAnchor),
    ])

    for name in source.changes {
      let token = NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
        Task { @MainActor in
          self?.refreshControls()
        }
      }
      observers.append(token)
    }

    refreshControls()
  }

  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    if !generationState.isGenerating {
      textField.becomeFirstResponder()
    }
  }

  override func viewWillDisappear(_ animated: Bool) {
    super.viewWillDisappear(animated)
    if isBeingDismissed {
      cancelInFlightOnDismiss()
    }
  }

  func textFieldShouldReturn(_ textField: UITextField) -> Bool {
    commitRename()
    return false
  }

  @objc private func textDidChange() {
    if case .idle(let error) = generationState, error != nil {
      generationState = .idle(error: nil)
    }
    refreshControls()
  }

  private func makeHeader() -> UIView {
    let titleLabel = UILabel()
    titleLabel.text = String(localized: "session.action.rename", bundle: .lody)
    titleLabel.font = .preferredFont(forTextStyle: .headline)
    titleLabel.adjustsFontForContentSizeCategory = true
    titleLabel.textAlignment = .center
    titleLabel.accessibilityTraits = .header

    let header = UIView()
    for view in [titleLabel, cancelButton, saveButton] {
      view.translatesAutoresizingMaskIntoConstraints = false
      header.addSubview(view)
    }
    let barHeight = header.heightAnchor.constraint(equalToConstant: 44)
    barHeight.priority = .defaultHigh + 1
    NSLayoutConstraint.activate([
      barHeight,
      header.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
      titleLabel.centerXAnchor.constraint(equalTo: header.centerXAnchor),
      titleLabel.centerYAnchor.constraint(equalTo: header.centerYAnchor),
      titleLabel.topAnchor.constraint(greaterThanOrEqualTo: header.topAnchor),
      titleLabel.widthAnchor.constraint(lessThanOrEqualTo: header.widthAnchor, multiplier: 0.5),
      cancelButton.leadingAnchor.constraint(equalTo: header.leadingAnchor),
      cancelButton.centerYAnchor.constraint(equalTo: header.centerYAnchor),
      cancelButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
      saveButton.trailingAnchor.constraint(equalTo: header.trailingAnchor),
      saveButton.centerYAnchor.constraint(equalTo: header.centerYAnchor),
      saveButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
    ])
    return header
  }

  private func currentAvailability() -> SessionTitleRegenerationPolicy.Availability {
    let state = source.state
    guard state.workspaceId == workspaceId, let session = state.catalog.session(sessionId) else {
      return .unsupported
    }
    let presenceStatus = state.presence.status(of: session.machineId)
    let capabilities = state.catalog.machineCapabilities[session.machineId]
    return SessionTitleRegenerationPolicy.availability(
      archived: session.archived,
      machineId: session.machineId,
      presenceStatus: presenceStatus,
      capabilities: capabilities
    )
  }

  private func refreshControls() {
    let generating = generationState.isGenerating
    let errorMessage = generationState.errorMessage
    let availability = currentAvailability()
    let hasValidDraft = SessionTitleRegenerationPolicy.sanitizedTitle(textField.text ?? "") != nil

    textField.isEnabled = !generating
    saveButton.isEnabled = !generating && hasValidDraft

    let canGenerate = !generating && availability == .available
    aiButton.isEnabled = canGenerate
    aiButton.alpha = canGenerate ? 1.0 : 0.45

    if generating {
      aiButton.setImage(nil, for: .normal)
      spinner.startAnimating()
      aiButton.accessibilityLabel = String(localized: "session.rename.aiGenerating", bundle: .lody)
      aiButton.accessibilityHint = nil
    } else {
      let symbolConfig = UIImage.SymbolConfiguration(pointSize: 16, weight: .medium)
      aiButton.setImage(UIImage(systemName: "sparkles", withConfiguration: symbolConfig), for: .normal)
      spinner.stopAnimating()
      aiButton.accessibilityLabel = String(localized: "session.rename.aiGenerate", bundle: .lody)
      aiButton.accessibilityHint = unavailableReason(for: availability)
    }

    if let errorMessage, !errorMessage.isEmpty {
      feedbackLabel.text = errorMessage
      feedbackLabel.textColor = .systemRed
      feedbackLabel.isHidden = false
    } else if generating {
      feedbackLabel.text = String(localized: "session.rename.aiGenerating", bundle: .lody)
      feedbackLabel.textColor = .secondaryLabel
      feedbackLabel.isHidden = false
    } else if let reason = unavailableReason(for: availability) {
      feedbackLabel.text = reason
      feedbackLabel.textColor = .secondaryLabel
      feedbackLabel.isHidden = false
    } else {
      feedbackLabel.text = nil
      feedbackLabel.isHidden = true
    }

    if view.window != nil {
      sheetPresentationController?.animateChanges {
        self.sheetPresentationController?.invalidateDetents()
      }
    } else {
      sheetPresentationController?.invalidateDetents()
    }
  }

  private func measuredSheetHeight() -> CGFloat {
    let availableWidth = max(240, view.bounds.width - view.layoutMargins.left - view.layoutMargins.right)
    let fitted = contentStack.systemLayoutSizeFitting(
      CGSize(width: availableWidth, height: UIView.layoutFittingCompressedSize.height),
      withHorizontalFittingPriority: .required,
      verticalFittingPriority: .fittingSizeLevel
    ).height
    return ceil(fitted + 32)
  }

  private func unavailableReason(for availability: SessionTitleRegenerationPolicy.Availability) -> String? {
    switch availability {
    case .available:
      return nil
    case .archived:
      return String(localized: "session.rename.aiArchived", bundle: .lody)
    case .offline:
      return String(localized: "session.rename.aiOffline", bundle: .lody)
    case .unsupported:
      return String(localized: "session.rename.aiUnsupported", bundle: .lody)
    }
  }

  private func handleAiGenerateTap() {
    guard case .idle = generationState, currentAvailability() == .available else {
      refreshControls()
      return
    }
    let requestId = UUID().uuidString.lowercased()
    let generator = generateTitle
    let task = Task { @MainActor [weak self] in
      do {
        let result = try await generator(requestId)
        guard let self, case .generating(let activeId, _) = self.generationState, activeId == requestId else {
          return
        }
        switch result {
        case .ready(let payload):
          if let candidate = SessionTitleRegenerationPolicy.sanitizedTitle(payload.title) {
            self.textField.text = candidate
            self.generationState = .idle(error: nil)
            self.refreshControls()
            self.textField.becomeFirstResponder()
          } else {
            self.generationState = .idle(error: String(localized: "session.rename.aiFailed", bundle: .lody))
            self.refreshControls()
          }
        case .failed(let failure):
          let error = failure.code == .cancelled ? nil : self.localizedError(for: failure.code)
          self.generationState = .idle(error: error)
          self.refreshControls()
        }
      } catch {
        guard let self, case .generating(let activeId, _) = self.generationState, activeId == requestId else {
          return
        }
        let error = (error is CancellationError) ? nil : String(localized: "session.rename.aiFailed", bundle: .lody)
        self.generationState = .idle(error: error)
        self.refreshControls()
      }
    }
    generationState = .generating(requestId: requestId, task: task)
    refreshControls()
  }

  private func localizedError(for code: RuntimeContract.GenerateSessionTitleErrorCode) -> String {
    switch code {
    case .emptyHistory:
      return String(localized: "session.rename.aiEmptyHistory", bundle: .lody)
    case .sessionArchived:
      return String(localized: "session.rename.aiArchived", bundle: .lody)
    case .unsupported:
      return String(localized: "session.rename.aiUnsupported", bundle: .lody)
    case .timeout:
      return String(localized: "session.rename.aiTimeout", bundle: .lody)
    case .providerUnavailable, .machineAccessDenied, .sessionNotFound:
      return String(localized: "session.rename.aiUnavailable", bundle: .lody)
    case .generationFailed, .internalError, .cancelled:
      return String(localized: "session.rename.aiFailed", bundle: .lody)
    }
  }

  private func commitRename() {
    guard case .idle = generationState else { return }
    guard let next = SessionTitleRegenerationPolicy.sanitizedTitle(textField.text ?? "") else { return }
    generationState = .dismissed
    onSave(next)
    dismiss(animated: true)
  }

  private func dismissSheet() {
    cancelInFlightOnDismiss()
    dismiss(animated: true)
  }

  private func cancelInFlightOnDismiss() {
    let previous = generationState
    generationState = .dismissed
    if case .generating(let requestId, let task) = previous {
      task.cancel()
      let cancel = cancelGenerate
      Task { @MainActor in
        await cancel(requestId)
      }
    }
  }
}
