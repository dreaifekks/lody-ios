import LodyDesignSystem
import UIKit

/// 44pt UIKit inputAccessoryView for Today editing (locked spec 5A + 4A).
/// Never steals editor focus; shows dynamic Open/Status buttons when a session mention capsule is selected.
@MainActor
final class TodayKeyboardToolbar: UIView {
  enum Action {
    case openSelectedMention
    case statusSelectedMention
    case indent
    case outdent
    case cycleTodo
    case triggerMention
    case moveUp
    case moveDown
    case newline
    case focusNode
    case toggleFold
    case convertToTask
    case multiSelect
    case nodeMenu
    case dismissKeyboard
  }

  var onAction: ((Action) -> Void)?

  private let topSeparator = UIView()
  private let scrollView = UIScrollView()
  private let stack = UIStackView()
  private let mentionLeadingGroup = UIStackView()
  private let openMentionButton = UIButton(type: .system)
  private let statusMentionButton = UIButton(type: .system)
  private let mentionDivider = UIView()
  private let dismissDivider = UIView()
  private let dismissButton = UIButton(type: .system)
  private var foldButton: UIButton?
  private var focusButton: UIButton?

  override var intrinsicContentSize: CGSize {
    CGSize(width: UIView.noIntrinsicMetric, height: 44)
  }

  override init(frame: CGRect) {
    super.init(frame: CGRect(x: 0, y: 0, width: max(320, frame.width), height: 44))
    autoresizingMask = [.flexibleWidth]
    backgroundColor = TodayPalette.elevatedSurface

    topSeparator.backgroundColor = TodayPalette.separator
    topSeparator.translatesAutoresizingMaskIntoConstraints = false
    addSubview(topSeparator)

    scrollView.showsHorizontalScrollIndicator = false
    scrollView.showsVerticalScrollIndicator = false
    scrollView.alwaysBounceHorizontal = true
    scrollView.translatesAutoresizingMaskIntoConstraints = false
    addSubview(scrollView)

    stack.axis = .horizontal
    stack.alignment = .center
    stack.spacing = 2
    stack.translatesAutoresizingMaskIntoConstraints = false
    scrollView.addSubview(stack)

    configureMentionGroup()
    stack.addArrangedSubview(mentionLeadingGroup)

    // First-screen 6 primary actions (spec 5A): Indent, Outdent, Todo, @, Move Up, Move Down.
    let primaries: [(String, String, String, Action)] = [
      ("increase.indent", "today.toolbar.indent", "today-tb-indent", .indent),
      ("decrease.indent", "today.toolbar.outdent", "today-tb-outdent", .outdent),
      ("checkmark.square", "today.toolbar.todo", "today-tb-todo", .cycleTodo),
      ("at", "today.toolbar.mention", "today-tb-mention", .triggerMention),
      ("arrow.up", "today.toolbar.moveUp", "today-tb-move-up", .moveUp),
      ("arrow.down", "today.toolbar.moveDown", "today-tb-move-down", .moveDown),
    ]
    for (symbol, key, id, action) in primaries {
      stack.addArrangedSubview(makeIconButton(symbol: symbol, labelKey: key, identifier: id, action: action))
    }

    let midDivider = makeVerticalDivider()
    stack.addArrangedSubview(midDivider)

    // Scrollable secondary actions: Newline, Focus, Fold/Unfold, Convert to Task, Multi-Select, Node Menu.
    let secondaries: [(String, String, String, Action)] = [
      ("return", "today.toolbar.newline", "today-tb-newline", .newline),
      ("arrow.up.left.and.arrow.down.right", "today.action.focusNode", "today-tb-focus", .focusNode),
      ("chevron.down.circle", "today.toolbar.toggleFold", "today-tb-fold", .toggleFold),
      ("sparkles", "today.action.convertToTask", "today-tb-convert", .convertToTask),
      ("checklist", "today.action.multiSelect", "today-tb-multiselect", .multiSelect),
      ("ellipsis.circle", "today.toolbar.more", "today-tb-more", .nodeMenu),
    ]
    for (symbol, key, id, action) in secondaries {
      let button = makeIconButton(symbol: symbol, labelKey: key, identifier: id, action: action)
      if action == .toggleFold { foldButton = button }
      if action == .focusNode { focusButton = button }
      stack.addArrangedSubview(button)
    }

    dismissDivider.backgroundColor = TodayPalette.separator
    dismissDivider.translatesAutoresizingMaskIntoConstraints = false
    addSubview(dismissDivider)

    var dismissConfig = UIButton.Configuration.plain()
    dismissConfig.image = UIImage(systemName: "keyboard.chevron.compact.down", withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .regular))
    dismissConfig.baseForegroundColor = TodayPalette.label
    dismissButton.configuration = dismissConfig
    dismissButton.accessibilityIdentifier = "today-tb-dismiss"
    dismissButton.accessibilityLabel = String(localized: "today.toolbar.dismissKeyboard", bundle: .lody)
    dismissButton.addAction(UIAction { [weak self] _ in self?.onAction?(.dismissKeyboard) }, for: .touchUpInside)
    dismissButton.translatesAutoresizingMaskIntoConstraints = false
    addSubview(dismissButton)

    NSLayoutConstraint.activate([
      topSeparator.topAnchor.constraint(equalTo: topAnchor),
      topSeparator.leadingAnchor.constraint(equalTo: leadingAnchor),
      topSeparator.trailingAnchor.constraint(equalTo: trailingAnchor),
      topSeparator.heightAnchor.constraint(equalToConstant: 1 / UIScreen.main.scale),

      dismissButton.trailingAnchor.constraint(equalTo: safeAreaLayoutGuide.trailingAnchor, constant: -4),
      dismissButton.topAnchor.constraint(equalTo: topAnchor),
      dismissButton.bottomAnchor.constraint(equalTo: bottomAnchor),
      dismissButton.widthAnchor.constraint(equalToConstant: 44),

      dismissDivider.trailingAnchor.constraint(equalTo: dismissButton.leadingAnchor, constant: -2),
      dismissDivider.centerYAnchor.constraint(equalTo: centerYAnchor),
      dismissDivider.widthAnchor.constraint(equalToConstant: 1 / UIScreen.main.scale),
      dismissDivider.heightAnchor.constraint(equalToConstant: 22),

      scrollView.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor),
      scrollView.trailingAnchor.constraint(equalTo: dismissDivider.leadingAnchor, constant: -2),
      scrollView.topAnchor.constraint(equalTo: topAnchor),
      scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),

      stack.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor, constant: 6),
      stack.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor, constant: -6),
      stack.topAnchor.constraint(equalTo: scrollView.frameLayoutGuide.topAnchor),
      stack.bottomAnchor.constraint(equalTo: scrollView.frameLayoutGuide.bottomAnchor),
    ])
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  func update(selectedSessionMention: Bool, canFold: Bool, canFocus: Bool = true) {
    mentionLeadingGroup.isHidden = !selectedSessionMention
    foldButton?.isEnabled = canFold
    foldButton?.alpha = canFold ? 1.0 : 0.35
    focusButton?.isEnabled = canFocus
    focusButton?.alpha = canFocus ? 1.0 : 0.35
    if selectedSessionMention {
      scrollView.setContentOffset(.zero, animated: true)
    }
  }

  private func configureMentionGroup() {
    mentionLeadingGroup.axis = .horizontal
    mentionLeadingGroup.alignment = .center
    mentionLeadingGroup.spacing = 6
    mentionLeadingGroup.isHidden = true

    configurePill(openMentionButton, titleKey: "today.mention.open", symbol: "arrow.up.right.square", identifier: "today-tb-mention-open") { [weak self] in
      self?.onAction?(.openSelectedMention)
    }
    configurePill(statusMentionButton, titleKey: "today.mention.status", symbol: "circle.dashed", identifier: "today-tb-mention-status") { [weak self] in
      self?.onAction?(.statusSelectedMention)
    }
    mentionDivider.backgroundColor = TodayPalette.separator
    mentionDivider.translatesAutoresizingMaskIntoConstraints = false
    NSLayoutConstraint.activate([
      mentionDivider.widthAnchor.constraint(equalToConstant: 1 / UIScreen.main.scale),
      mentionDivider.heightAnchor.constraint(equalToConstant: 20),
    ])
    mentionLeadingGroup.addArrangedSubview(openMentionButton)
    mentionLeadingGroup.addArrangedSubview(statusMentionButton)
    mentionLeadingGroup.addArrangedSubview(mentionDivider)
  }

  private func configurePill(
    _ button: UIButton,
    titleKey: String,
    symbol: String,
    identifier: String,
    handler: @escaping () -> Void
  ) {
    var config = UIButton.Configuration.filled()
    config.title = String(localized: String.LocalizationValue(titleKey), bundle: .lody)
    config.image = UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .semibold))
    config.imagePadding = 4
    config.cornerStyle = .capsule
    config.contentInsets = NSDirectionalEdgeInsets(top: 5, leading: 10, bottom: 5, trailing: 10)
    config.baseBackgroundColor = TodayPalette.toolbarChipFill
    config.baseForegroundColor = TodayPalette.accent
    config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
      var out = incoming
      out.font = .systemFont(ofSize: 13, weight: .semibold)
      return out
    }
    button.configuration = config
    button.accessibilityIdentifier = identifier
    button.addAction(UIAction { _ in handler() }, for: .touchUpInside)
  }

  private func makeIconButton(symbol: String, labelKey: String, identifier: String, action: Action) -> UIButton {
    let button = UIButton(type: .system)
    var config = UIButton.Configuration.plain()
    config.image = UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .regular))
    config.baseForegroundColor = TodayPalette.label
    button.configuration = config
    button.accessibilityIdentifier = identifier
    button.accessibilityLabel = String(localized: String.LocalizationValue(labelKey), bundle: .lody)
    button.translatesAutoresizingMaskIntoConstraints = false
    NSLayoutConstraint.activate([
      button.widthAnchor.constraint(equalToConstant: 44),
      button.heightAnchor.constraint(equalToConstant: 44),
    ])
    button.addAction(UIAction { [weak self] _ in self?.onAction?(action) }, for: .touchUpInside)
    return button
  }

  private func makeVerticalDivider() -> UIView {
    let view = UIView()
    view.backgroundColor = TodayPalette.separator
    view.translatesAutoresizingMaskIntoConstraints = false
    NSLayoutConstraint.activate([
      view.widthAnchor.constraint(equalToConstant: 1 / UIScreen.main.scale),
      view.heightAnchor.constraint(equalToConstant: 20),
    ])
    return view
  }
}
