import AnchoredOverlayKit
import UIKit

/// App-owned actions/localization; layout and controls belong to the overlay kit.
@MainActor enum ChatAttachmentMenu {
  static var mediaActionAppearance: OverlayActionAppearance {
    .clearGlass(backingColor: .black.withAlphaComponent(0.60))
  }

  enum Action: String, CaseIterable {
    case recentPhotos, takePhoto, files, mcp
    var image: String {
      switch self {
      case .recentPhotos: return "photo"
      case .takePhoto: return "camera"
      case .files: return "paperclip"
      case .mcp: return "powerplug"
      }
    }
  }

  static func content(mcp: ChatComposerMcpState? = nil, onSelect: @escaping (Action) -> Void) -> ChatAttachmentMenuView {
    ChatAttachmentMenuView(mcp: mcp, onSelect: onSelect)
  }
}

/// Root view of the composer `+` popover: attachment items, plus a separated MCP entry when the workspace has servers.
@MainActor
final class ChatAttachmentMenuView: UIView {
  private let metrics: OverlayControlMetrics
  private let stack = UIStackView()
  private let mcpSeparator = UIView()
  private let mcpButton = UIButton(type: .custom)
  private let mcpLabel = UILabel()
  private let onSelect: (ChatAttachmentMenu.Action) -> Void

  init(mcp: ChatComposerMcpState?, metrics: OverlayControlMetrics = .init(), onSelect: @escaping (ChatAttachmentMenu.Action) -> Void) {
    self.metrics = metrics
    self.onSelect = onSelect
    super.init(frame: .zero)
    stack.axis = .vertical
    stack.translatesAutoresizingMaskIntoConstraints = false
    addSubview(stack)
    NSLayoutConstraint.activate([
      stack.topAnchor.constraint(equalTo: topAnchor, constant: metrics.menuVerticalInset),
      stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -metrics.menuVerticalInset),
      stack.leadingAnchor.constraint(equalTo: leadingAnchor),
      stack.trailingAnchor.constraint(equalTo: trailingAnchor),
    ])

    let attachmentActions: [ChatAttachmentMenu.Action] = [.recentPhotos, .takePhoto, .files]
    for action in attachmentActions {
      let title = String(localized: String.LocalizationValue("native.chat.composer." + action.rawValue), bundle: .lody)
      stack.addArrangedSubview(makeRow(
        title: title,
        systemImage: action.image,
        identifier: "attachment-menu-" + action.rawValue,
        trailingChevron: false
      ) {
        onSelect(action)
      })
    }

    mcpSeparator.backgroundColor = .separator.withAlphaComponent(0.35)
    mcpSeparator.translatesAutoresizingMaskIntoConstraints = false
    mcpSeparator.heightAnchor.constraint(equalToConstant: 1 / UIScreen.main.scale).isActive = true
    stack.addArrangedSubview(mcpSeparator)

    configureMcpButton()
    stack.addArrangedSubview(mcpButton)
    updateMcp(mcp)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  func updateMcp(_ mcp: ChatComposerMcpState?) {
    let visible = mcp?.hasServers == true
    mcpSeparator.isHidden = !visible
    mcpButton.isHidden = !visible
    guard let mcp, visible else { return }
    let title = SessionMcpLogic.menuLabel(selectedCount: mcp.selectedCount)
    mcpLabel.text = title
    mcpButton.accessibilityLabel = title
    mcpButton.isEnabled = !mcp.disabled
  }

  private func configureMcpButton() {
    configureRow(
      button: mcpButton,
      label: mcpLabel,
      title: SessionMcpLogic.menuLabel(selectedCount: 0),
      systemImage: ChatAttachmentMenu.Action.mcp.image,
      identifier: "attachment-menu-mcp",
      trailingChevron: true
    ) { [weak self] in
      self?.onSelect(.mcp)
    }
  }

  private func makeRow(
    title: String,
    systemImage: String,
    identifier: String,
    trailingChevron: Bool,
    action: @escaping () -> Void
  ) -> UIButton {
    let button = UIButton(type: .custom)
    let label = UILabel()
    configureRow(
      button: button,
      label: label,
      title: title,
      systemImage: systemImage,
      identifier: identifier,
      trailingChevron: trailingChevron,
      action: action
    )
    return button
  }

  private func configureRow(
    button: UIButton,
    label: UILabel,
    title: String,
    systemImage: String,
    identifier: String,
    trailingChevron: Bool,
    action: @escaping () -> Void
  ) {
    button.accessibilityLabel = title
    button.accessibilityIdentifier = identifier
    button.addAction(UIAction { _ in action() }, for: .touchUpInside)
    button.configurationUpdateHandler = { control in
      control.alpha = !control.isEnabled || control.isHighlighted ? 0.55 : 1
    }

    let icon = UIImageView(image: UIImage(systemName: systemImage))
    icon.preferredSymbolConfiguration = metrics.symbolConfiguration
    icon.tintColor = .label
    icon.contentMode = .center
    icon.translatesAutoresizingMaskIntoConstraints = false

    let disc = UIView()
    disc.backgroundColor = .label.withAlphaComponent(0.08)
    disc.layer.cornerRadius = metrics.diameter / 2
    disc.translatesAutoresizingMaskIntoConstraints = false
    disc.isUserInteractionEnabled = false
    disc.isAccessibilityElement = false
    disc.addSubview(icon)

    label.text = title
    label.font = .preferredFont(forTextStyle: .body)
    label.adjustsFontForContentSizeCategory = true
    label.textColor = .label
    label.translatesAutoresizingMaskIntoConstraints = false
    label.isUserInteractionEnabled = false
    label.isAccessibilityElement = false

    button.addSubview(disc)
    button.addSubview(label)

    var constraints: [NSLayoutConstraint] = [
      button.heightAnchor.constraint(greaterThanOrEqualToConstant: metrics.rowHeight),
      disc.leadingAnchor.constraint(equalTo: button.leadingAnchor, constant: metrics.menuSideInset),
      disc.centerYAnchor.constraint(equalTo: button.centerYAnchor),
      disc.widthAnchor.constraint(equalToConstant: metrics.diameter),
      disc.heightAnchor.constraint(equalToConstant: metrics.diameter),
      icon.centerXAnchor.constraint(equalTo: disc.centerXAnchor),
      icon.centerYAnchor.constraint(equalTo: disc.centerYAnchor),
      icon.widthAnchor.constraint(equalToConstant: metrics.symbolBox),
      icon.heightAnchor.constraint(equalToConstant: metrics.symbolBox),
      label.leadingAnchor.constraint(equalTo: disc.trailingAnchor, constant: metrics.labelGap),
      label.centerYAnchor.constraint(equalTo: button.centerYAnchor),
      label.topAnchor.constraint(greaterThanOrEqualTo: button.topAnchor, constant: 12),
      label.bottomAnchor.constraint(lessThanOrEqualTo: button.bottomAnchor, constant: -12),
    ]

    if trailingChevron {
      let chevron = UIImageView(image: UIImage(systemName: "chevron.right"))
      chevron.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
      chevron.tintColor = .tertiaryLabel
      chevron.contentMode = .center
      chevron.translatesAutoresizingMaskIntoConstraints = false
      chevron.isUserInteractionEnabled = false
      button.addSubview(chevron)
      constraints += [
        chevron.trailingAnchor.constraint(equalTo: button.trailingAnchor, constant: -metrics.menuSideInset),
        chevron.centerYAnchor.constraint(equalTo: button.centerYAnchor),
        chevron.widthAnchor.constraint(equalToConstant: metrics.symbolBox),
        label.trailingAnchor.constraint(lessThanOrEqualTo: chevron.leadingAnchor, constant: -metrics.labelGap),
      ]
    } else {
      constraints.append(label.trailingAnchor.constraint(lessThanOrEqualTo: button.trailingAnchor, constant: -metrics.menuSideInset))
    }

    NSLayoutConstraint.activate(constraints)
  }
}
