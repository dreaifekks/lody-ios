import LodyDesignSystem
import UIKit

/// Safe-area-docked bottom batch action bar for multi-block selection mode (spec: Multi-block selection).
@MainActor
final class TodayBatchBar: UIView {
  enum Action {
    case cycleTodo
    case indent
    case outdent
    case moveUp
    case moveDown
    case convertToTask
    case moveToToday
    case copy
    case delete
    case done
  }

  var onAction: ((Action) -> Void)?

  private let separator = UIView()
  private let countLabel = UILabel()
  private let doneButton = UIButton(type: .system)
  private let actionsStack = UIStackView()
  private var convertButton: UIButton?
  private var moveTodayButton: UIButton?

  override init(frame: CGRect) {
    super.init(frame: frame)
    backgroundColor = TodayPalette.elevatedSurface
    isHidden = true
    accessibilityIdentifier = "today-batch-bar"

    separator.backgroundColor = TodayPalette.separator
    separator.translatesAutoresizingMaskIntoConstraints = false
    addSubview(separator)

    countLabel.font = .dynamic(of: 13, weight: .semibold)
    countLabel.textColor = TodayPalette.secondaryLabel
    countLabel.translatesAutoresizingMaskIntoConstraints = false

    var doneConfig = UIButton.Configuration.plain()
    doneConfig.title = String(localized: "common.done", bundle: .lody)
    doneConfig.baseForegroundColor = TodayPalette.accent
    doneButton.configuration = doneConfig
    doneButton.accessibilityIdentifier = "today-batch-done"
    doneButton.addAction(UIAction { [weak self] _ in self?.onAction?(.done) }, for: .touchUpInside)

    let topBar = UIStackView(arrangedSubviews: [countLabel, UIView(), doneButton])
    topBar.axis = .horizontal
    topBar.alignment = .center
    topBar.translatesAutoresizingMaskIntoConstraints = false
    addSubview(topBar)

    actionsStack.axis = .vertical
    actionsStack.distribution = .fillEqually
    actionsStack.spacing = 4
    actionsStack.translatesAutoresizingMaskIntoConstraints = false
    addSubview(actionsStack)

    let rows = (0..<2).map { _ in
      let row = UIStackView()
      row.distribution = .fillEqually
      row.spacing = 4
      actionsStack.addArrangedSubview(row)
      return row
    }

    let items: [(String, String, String, Bool, Action)] = [
      ("calendar", "today.batch.moveToToday", "today-batch-move-to-today", false, .moveToToday),
      ("checkmark.square", "today.toolbar.todo", "today-batch-todo", false, .cycleTodo),
      ("increase.indent", "today.toolbar.indent", "today-batch-indent", false, .indent),
      ("decrease.indent", "today.toolbar.outdent", "today-batch-outdent", false, .outdent),
      ("arrow.up", "today.toolbar.moveUp", "today-batch-up", false, .moveUp),
      ("arrow.down", "today.toolbar.moveDown", "today-batch-down", false, .moveDown),
      ("sparkles", "today.action.convertToTask", "today-batch-convert", false, .convertToTask),
      ("doc.on.doc", "today.action.copy", "today-batch-copy", false, .copy),
      ("trash", "today.action.delete", "today-batch-delete", true, .delete),
    ]
    for (offset, item) in items.enumerated() {
      let (symbol, key, id, destructive, action) = item
      let btn = makeActionButton(symbol: symbol, titleKey: key, id: id, destructive: destructive, action: action)
      if action == .moveToToday {
        moveTodayButton = btn
        btn.isHidden = true
      }
      if action == .convertToTask { convertButton = btn }
      rows[offset < 5 ? 0 : 1].addArrangedSubview(btn)
    }

    NSLayoutConstraint.activate([
      separator.topAnchor.constraint(equalTo: topAnchor),
      separator.leadingAnchor.constraint(equalTo: leadingAnchor),
      separator.trailingAnchor.constraint(equalTo: trailingAnchor),
      separator.heightAnchor.constraint(equalToConstant: 1 / UIScreen.main.scale),

      topBar.topAnchor.constraint(equalTo: topAnchor, constant: 4),
      topBar.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor, constant: 16),
      topBar.trailingAnchor.constraint(equalTo: safeAreaLayoutGuide.trailingAnchor, constant: -8),
      topBar.heightAnchor.constraint(equalToConstant: 34),

      actionsStack.topAnchor.constraint(equalTo: topBar.bottomAnchor, constant: 2),
      actionsStack.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor, constant: 8),
      actionsStack.trailingAnchor.constraint(equalTo: safeAreaLayoutGuide.trailingAnchor, constant: -8),
      actionsStack.heightAnchor.constraint(equalToConstant: 92),
      actionsStack.bottomAnchor.constraint(equalTo: safeAreaLayoutGuide.bottomAnchor, constant: -6),
    ])
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  func update(selectedCount: Int, canMoveToToday: Bool = false) {
    let hide = selectedCount == 0
    if isHidden != hide {
      isHidden = hide
      superview?.setNeedsLayout()
    }
    moveTodayButton?.isHidden = !canMoveToToday
    countLabel.text = String.localizedStringWithFormat(
      String(localized: "today.batch.selectedCount", bundle: .lody),
      selectedCount
    )
    let canConvert = selectedCount == 1
    convertButton?.isEnabled = canConvert
    convertButton?.alpha = canConvert ? 1 : 0.38
  }

  private func makeActionButton(
    symbol: String,
    titleKey: String,
    id: String,
    destructive: Bool,
    action: Action
  ) -> UIButton {
    let foreground = destructive ? UIColor.systemRed : TodayPalette.label
    var config = UIButton.Configuration.filled()
    config.cornerStyle = .medium
    config.baseBackgroundColor = destructive ? UIColor.systemRed.withAlphaComponent(0.14) : TodayPalette.cardFill
    config.baseForegroundColor = foreground
    config.contentInsets = .zero
    let button = UIButton(configuration: config, primaryAction: UIAction { [weak self] _ in self?.onAction?(action) })

    let image = action == .moveToToday
      ? LodyIcon.calendarArrowUp.uiImage
      : UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 18, weight: .medium))
    let icon = UIImageView(image: image?.withRenderingMode(.alwaysTemplate))
    icon.tintColor = foreground
    icon.contentMode = .scaleAspectFit

    let title = UILabel()
    title.text = String(localized: String.LocalizationValue(titleKey), bundle: .lody)
    title.font = .systemFont(ofSize: 11, weight: .semibold)
    title.textAlignment = .center
    title.textColor = foreground
    title.adjustsFontSizeToFitWidth = true
    title.minimumScaleFactor = 0.85

    let content = UIStackView(arrangedSubviews: [icon, title])
    content.axis = .vertical
    content.alignment = .fill
    content.spacing = 2
    content.isUserInteractionEnabled = false
    content.accessibilityElementsHidden = true
    content.translatesAutoresizingMaskIntoConstraints = false
    button.addSubview(content)
    NSLayoutConstraint.activate([
      content.leadingAnchor.constraint(equalTo: button.leadingAnchor, constant: 2),
      content.trailingAnchor.constraint(equalTo: button.trailingAnchor, constant: -2),
      content.centerYAnchor.constraint(equalTo: button.centerYAnchor),
      icon.heightAnchor.constraint(equalToConstant: 18),
      button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
    ])
    button.accessibilityIdentifier = id
    button.accessibilityLabel = title.text
    return button
  }
}
