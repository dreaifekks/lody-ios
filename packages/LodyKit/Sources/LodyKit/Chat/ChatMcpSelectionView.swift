#if !LODY_SHARE_EXTENSION
import AnchoredOverlayKit
import LodyCore
import UIKit

/// Pushed second level of the composer `+` popover for per-turn MCP multi-select (matching Web mobile's pushed panel).
@MainActor
final class ChatMcpSelectionView: UIView, OverlayContentSizing {
  var onBack: (() -> Void)?
  var onToggle: ((String) -> Void)?

  private var state: ChatComposerMcpState
  private let metrics: OverlayControlMetrics
  private let rootStack = UIStackView()
  private let backButton = UIButton(type: .custom)
  private let scrollView = UIScrollView()
  private let rowsStack = UIStackView()
  private let hintSeparator = UIView()
  private let hintContainer = UIView()
  private let hintLabel = UILabel()
  private let feedback = UIImpactFeedbackGenerator(style: .light)
  private var rowViews: [String: McpRowButton] = [:]

  init(state: ChatComposerMcpState, metrics: OverlayControlMetrics = .init()) {
    self.state = state
    self.metrics = metrics
    super.init(frame: .zero)
    configure()
    rebuildRows()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  func update(_ next: ChatComposerMcpState) {
    let structureChanged = next.servers != state.servers || next.existingSession != state.existingSession
    state = next
    if structureChanged {
      rebuildRows()
    } else {
      let selected = Set(next.selectedIds)
      for (id, row) in rowViews {
        row.setSelected(selected.contains(id), enabled: !next.disabled)
      }
    }
    hintSeparator.isHidden = !next.existingSession
    hintContainer.isHidden = !next.existingSession
    hintLabel.isHidden = !next.existingSession
  }

  func overlayHeight(forWidth width: CGFloat) -> CGFloat {
    let targetWidth = max(width, 200)
    let verticalPadding = metrics.menuVerticalInset * 2
    let backHeight: CGFloat = 44
    let topDividerHeight: CGFloat = 1
    let rowsSize = rowsStack.systemLayoutSizeFitting(
      CGSize(width: targetWidth, height: UIView.layoutFittingCompressedSize.height),
      withHorizontalFittingPriority: .required,
      verticalFittingPriority: .fittingSizeLevel
    )
    var total = verticalPadding + backHeight + topDividerHeight + rowsSize.height
    if state.existingSession {
      let hintWidth = max(1, targetWidth - metrics.menuSideInset * 2)
      let hintHeight = hintLabel.sizeThatFits(CGSize(width: hintWidth, height: .greatestFiniteMagnitude)).height
      total += 1 + 16 + hintHeight
    }
    return ceil(total)
  }

  private func configure() {
    rootStack.axis = .vertical
    rootStack.spacing = 0
    rootStack.translatesAutoresizingMaskIntoConstraints = false
    addSubview(rootStack)
    NSLayoutConstraint.activate([
      rootStack.topAnchor.constraint(equalTo: topAnchor, constant: metrics.menuVerticalInset),
      rootStack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -metrics.menuVerticalInset),
      rootStack.leadingAnchor.constraint(equalTo: leadingAnchor),
      rootStack.trailingAnchor.constraint(equalTo: trailingAnchor),
    ])

    configureBackButton()
    rootStack.addArrangedSubview(backButton)
    rootStack.addArrangedSubview(Self.separatorView())

    scrollView.alwaysBounceVertical = false
    scrollView.showsHorizontalScrollIndicator = false
    scrollView.translatesAutoresizingMaskIntoConstraints = false
    rowsStack.axis = .vertical
    rowsStack.spacing = 0
    rowsStack.translatesAutoresizingMaskIntoConstraints = false
    scrollView.addSubview(rowsStack)
    NSLayoutConstraint.activate([
      rowsStack.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor),
      rowsStack.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor),
      rowsStack.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor),
      rowsStack.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor),
      rowsStack.widthAnchor.constraint(equalTo: scrollView.frameLayoutGuide.widthAnchor),
    ])
    let scrollHeight = scrollView.heightAnchor.constraint(equalTo: rowsStack.heightAnchor)
    scrollHeight.priority = .defaultLow
    scrollHeight.isActive = true
    rootStack.addArrangedSubview(scrollView)

    hintSeparator.backgroundColor = .separator.withAlphaComponent(0.35)
    hintSeparator.translatesAutoresizingMaskIntoConstraints = false
    hintSeparator.heightAnchor.constraint(equalToConstant: 1 / UIScreen.main.scale).isActive = true
    hintSeparator.isHidden = !state.existingSession
    rootStack.addArrangedSubview(hintSeparator)

    hintLabel.text = String(localized: "session.mcp.nextStartHint", bundle: .lody)
    hintLabel.font = .preferredFont(forTextStyle: .caption1)
    hintLabel.adjustsFontForContentSizeCategory = true
    hintLabel.textColor = .secondaryLabel
    hintLabel.numberOfLines = 0
    hintLabel.translatesAutoresizingMaskIntoConstraints = false
    hintContainer.addSubview(hintLabel)
    NSLayoutConstraint.activate([
      hintLabel.topAnchor.constraint(equalTo: hintContainer.topAnchor, constant: 8),
      hintLabel.bottomAnchor.constraint(equalTo: hintContainer.bottomAnchor, constant: -8),
      hintLabel.leadingAnchor.constraint(equalTo: hintContainer.leadingAnchor, constant: metrics.menuSideInset),
      hintLabel.trailingAnchor.constraint(equalTo: hintContainer.trailingAnchor, constant: -metrics.menuSideInset),
    ])
    hintContainer.isHidden = !state.existingSession
    rootStack.addArrangedSubview(hintContainer)
    hintLabel.isHidden = !state.existingSession
  }

  private func configureBackButton() {
    let titleText = String(localized: "session.mcp.title", bundle: .lody)
    backButton.accessibilityLabel = titleText
    backButton.accessibilityIdentifier = "attachment-mcp-back"
    backButton.configurationUpdateHandler = { button in
      button.alpha = button.isHighlighted ? 0.55 : 1
    }
    backButton.addAction(UIAction { [weak self] _ in
      self?.onBack?()
    }, for: .touchUpInside)

    let chevron = UIImageView(image: UIImage(systemName: "chevron.left"))
    chevron.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
    chevron.tintColor = .secondaryLabel
    chevron.contentMode = .center
    chevron.translatesAutoresizingMaskIntoConstraints = false
    chevron.isUserInteractionEnabled = false

    let label = UILabel()
    label.text = titleText
    label.font = .systemFont(ofSize: UIFont.preferredFont(forTextStyle: .body).pointSize, weight: .medium)
    label.adjustsFontForContentSizeCategory = true
    label.textColor = .label
    label.translatesAutoresizingMaskIntoConstraints = false
    label.isUserInteractionEnabled = false

    backButton.addSubview(chevron)
    backButton.addSubview(label)
    NSLayoutConstraint.activate([
      backButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
      chevron.leadingAnchor.constraint(equalTo: backButton.leadingAnchor, constant: metrics.menuSideInset),
      chevron.centerYAnchor.constraint(equalTo: backButton.centerYAnchor),
      chevron.widthAnchor.constraint(equalToConstant: 18),
      chevron.heightAnchor.constraint(equalToConstant: 18),
      label.leadingAnchor.constraint(equalTo: chevron.trailingAnchor, constant: 8),
      label.trailingAnchor.constraint(lessThanOrEqualTo: backButton.trailingAnchor, constant: -metrics.menuSideInset),
      label.centerYAnchor.constraint(equalTo: backButton.centerYAnchor),
    ])
  }

  private func rebuildRows() {
    for subview in rowsStack.arrangedSubviews {
      rowsStack.removeArrangedSubview(subview)
      subview.removeFromSuperview()
    }
    rowViews = [:]
    let selected = Set(state.selectedIds)
    for server in state.servers {
      let row = McpRowButton(
        server: server,
        selected: selected.contains(server.id),
        enabled: !state.disabled,
        metrics: metrics
      ) { [weak self] in
        guard let self, !self.state.disabled else { return }
        self.feedback.impactOccurred()
        self.onToggle?(server.id)
      }
      rowViews[server.id] = row
      rowsStack.addArrangedSubview(row)
    }
  }

  private static func separatorView() -> UIView {
    let view = UIView()
    view.backgroundColor = .separator.withAlphaComponent(0.35)
    view.translatesAutoresizingMaskIntoConstraints = false
    view.heightAnchor.constraint(equalToConstant: 1 / UIScreen.main.scale).isActive = true
    return view
  }
}

@MainActor
private final class McpRowButton: UIButton {
  private let checkView = UIImageView()
  private let nameLabel = UILabel()
  private let detailLabel = UILabel()

  init(
    server: RuntimeContract.McpServerItem,
    selected: Bool,
    enabled: Bool,
    metrics: OverlayControlMetrics,
    onTap: @escaping () -> Void
  ) {
    super.init(frame: .zero)
    let detail = SessionMcpLogic.detail(for: server)
    accessibilityLabel = server.name
    accessibilityValue = detail.text
    accessibilityIdentifier = "attachment-mcp-server-\(server.id)"
    addAction(UIAction { _ in onTap() }, for: .touchUpInside)
    configurationUpdateHandler = { button in
      button.alpha = !button.isEnabled || button.isHighlighted ? 0.55 : 1
    }

    checkView.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
    checkView.tintColor = .lodyAccent
    checkView.contentMode = .center
    checkView.translatesAutoresizingMaskIntoConstraints = false
    checkView.isUserInteractionEnabled = false

    nameLabel.text = server.name
    nameLabel.font = .preferredFont(forTextStyle: .body)
    nameLabel.adjustsFontForContentSizeCategory = true
    nameLabel.textColor = .label
    nameLabel.numberOfLines = 1
    nameLabel.lineBreakMode = .byTruncatingTail
    nameLabel.translatesAutoresizingMaskIntoConstraints = false
    nameLabel.isUserInteractionEnabled = false

    detailLabel.text = detail.text
    if detail.monospaced {
      detailLabel.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
    } else {
      detailLabel.font = .preferredFont(forTextStyle: .footnote)
    }
    detailLabel.adjustsFontForContentSizeCategory = true
    detailLabel.textColor = .secondaryLabel
    detailLabel.numberOfLines = 2
    detailLabel.lineBreakMode = .byTruncatingTail
    detailLabel.translatesAutoresizingMaskIntoConstraints = false
    detailLabel.isUserInteractionEnabled = false

    let textStack = UIStackView(arrangedSubviews: [nameLabel, detailLabel])
    textStack.axis = .vertical
    textStack.spacing = 2
    textStack.translatesAutoresizingMaskIntoConstraints = false
    textStack.isUserInteractionEnabled = false

    addSubview(checkView)
    addSubview(textStack)
    NSLayoutConstraint.activate([
      heightAnchor.constraint(greaterThanOrEqualToConstant: 48),
      checkView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: metrics.menuSideInset),
      checkView.centerYAnchor.constraint(equalTo: centerYAnchor),
      checkView.widthAnchor.constraint(equalToConstant: 18),
      checkView.heightAnchor.constraint(equalToConstant: 18),
      textStack.leadingAnchor.constraint(equalTo: checkView.trailingAnchor, constant: 10),
      textStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -metrics.menuSideInset),
      textStack.topAnchor.constraint(equalTo: topAnchor, constant: 8),
      textStack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
    ])

    setSelected(selected, enabled: enabled)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  func setSelected(_ selected: Bool, enabled: Bool) {
    isEnabled = enabled
    checkView.image = selected ? UIImage(systemName: "checkmark") : nil
    if selected {
      accessibilityTraits.insert(.selected)
    } else {
      accessibilityTraits.remove(.selected)
    }
  }
}
#endif
