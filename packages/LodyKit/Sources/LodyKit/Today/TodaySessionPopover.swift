import AnchoredOverlayKit
import LodyDesignSystem
import UIKit

/// Compact AnchoredOverlayKit popover for browse-mode `@Session` capsule tap (locked spec 4A).
@MainActor
final class TodaySessionPopoverPresenter {
  private let overlay = AnchoredOverlayController()

  func dismiss() {
    overlay.dismiss(animated: true)
  }

  func present(
    sessionId: String,
    workspaceId: String,
    source: SessionSource,
    statusActions: StatusViewActions,
    sessionActions: SessionActions,
    anchoredTo anchorView: UIView,
    hostController: UIViewController,
    onOpenConversation: @escaping () -> Void
  ) {
    let resolved = TodaySessionStatusResolver.resolve(sessionId: sessionId, source: source)
    let card = TodaySessionPopoverView(
      resolved: resolved,
      workspaceId: workspaceId,
      traits: hostController.traitCollection,
      onToggleRead: { [weak self, weak hostController] in
        self?.overlay.dismiss(animated: true)
        guard let hostController else { return }
        sessionActions.perform(resolved.isUnread ? "read" : "unread", row: sessionId, from: hostController)
      },
      onLater: { [weak self, weak hostController] in
        self?.overlay.dismiss(animated: true)
        guard let hostController else { return }
        statusActions.presentLater(sessionId, from: hostController)
      },
      onSettleOrFocus: { [weak self, weak hostController] in
        self?.overlay.dismiss(animated: true)
        guard let hostController else { return }
        if resolved.statusRow?.tier == .settled {
          statusActions.moveToFocus(sessionId, from: hostController)
        } else {
          statusActions.settle(sessionId, from: hostController)
        }
      },
      onOpen: { [weak self] in
        self?.overlay.dismiss(animated: true)
        onOpenConversation()
      },
      onCopyLink: { [weak self] in
        self?.overlay.dismiss(animated: true)
        UIPasteboard.general.string = TodayDateHelper.buildSessionLink(workspaceId: workspaceId, sessionId: sessionId)
        LodyToastOverlay.shared.show(message: String(localized: "today.toast.linkCopied", bundle: .lody), kind: .neutral)
      }
    )
    let preferredWidth: CGFloat = min(312, max(260, (hostController.view.bounds.width) - 32))
    let fitted = card.systemLayoutSizeFitting(
      CGSize(width: preferredWidth, height: UIView.layoutFittingCompressedSize.height),
      withHorizontalFittingPriority: .required,
      verticalFittingPriority: .fittingSizeLevel
    )
    overlay.present(
      content: card,
      anchoredTo: anchorView,
      preferredSize: CGSize(width: preferredWidth, height: max(120, ceil(fitted.height))),
      dismissLabel: String(localized: "native.close", bundle: .lody)
    )
  }
}

@MainActor
private final class TodaySessionPopoverView: UIView {
  init(
    resolved: TodayResolvedSession,
    workspaceId: String,
    traits: UITraitCollection,
    onToggleRead: @escaping () -> Void,
    onLater: @escaping () -> Void,
    onSettleOrFocus: @escaping () -> Void,
    onOpen: @escaping () -> Void,
    onCopyLink: @escaping () -> Void
  ) {
    super.init(frame: .zero)
    backgroundColor = TodayPalette.elevatedSurface
    accessibilityIdentifier = "today-session-popover"

    let root = UIStackView()
    root.axis = .vertical
    root.spacing = 12
    root.translatesAutoresizingMaskIntoConstraints = false
    addSubview(root)
    NSLayoutConstraint.activate([
      root.topAnchor.constraint(equalTo: topAnchor, constant: 14),
      root.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -14),
      root.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
      root.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
    ])

    // Header: status icon + full untruncated title.
    let icon = UIImageView()
    let format = UIGraphicsImageRendererFormat()
    format.scale = traits.displayScale > 0 ? traits.displayScale : UIScreen.main.scale
    icon.image = UIGraphicsImageRenderer(size: CGSize(width: 14, height: 14), format: format).image { ctx in
      traits.performAsCurrent {
        TodayRowRenderer.drawSessionStatusIcon(resolved.status, in: CGRect(x: 1, y: 1, width: 12, height: 12), cgContext: ctx.cgContext)
      }
    }.withRenderingMode(.alwaysOriginal)
    icon.translatesAutoresizingMaskIntoConstraints = false
    NSLayoutConstraint.activate([
      icon.widthAnchor.constraint(equalToConstant: 14),
      icon.heightAnchor.constraint(equalToConstant: 14),
    ])

    let titleLabel = UILabel()
    titleLabel.text = resolved.title
    titleLabel.font = .dynamic(of: 15, weight: .semibold)
    titleLabel.textColor = resolved.isAccessible ? TodayPalette.label : TodayPalette.secondaryLabel
    titleLabel.numberOfLines = 3

    let headerRow = UIStackView(arrangedSubviews: [icon, titleLabel])
    headerRow.axis = .horizontal
    headerRow.alignment = .top
    headerRow.spacing = 8
    root.addArrangedSubview(headerRow)

    // 44pt quick status row (when accessible and manageable).
    let canManage = resolved.isAccessible && (resolved.statusRow?.canManage ?? true)
    if canManage {
      let statusRow = UIStackView()
      statusRow.axis = .horizontal
      statusRow.distribution = .fillEqually
      statusRow.spacing = 6

      let readKey = resolved.isUnread ? "session.action.read" : "session.action.unread"
      let readSymbol = resolved.isUnread ? "envelope.open" : "envelope.badge"
      statusRow.addArrangedSubview(Self.quickButton(titleKey: readKey, symbol: readSymbol, id: "today-pop-read", action: onToggleRead))
      statusRow.addArrangedSubview(Self.quickButton(titleKey: "home.status.later", symbol: "clock", id: "today-pop-later", action: onLater))
      let isSettled = resolved.statusRow?.tier == .settled
      let settleKey = isSettled ? "home.status.moveToFocus" : "home.status.settle"
      let settleSymbol = isSettled ? "arrow.uturn.backward.circle" : "checkmark.circle"
      statusRow.addArrangedSubview(Self.quickButton(titleKey: settleKey, symbol: settleSymbol, id: "today-pop-settle", action: onSettleOrFocus))

      root.addArrangedSubview(statusRow)
    }

    // Action row: primary Open Conversation + secondary Copy Link.
    let actionsRow = UIStackView()
    actionsRow.axis = .horizontal
    actionsRow.spacing = 8

    if resolved.isAccessible {
      var openConfig = UIButton.Configuration.filled()
      openConfig.title = String(localized: "today.mention.openConversation", bundle: .lody)
      openConfig.cornerStyle = .medium
      openConfig.baseBackgroundColor = TodayPalette.accent
      openConfig.baseForegroundColor = TodayPalette.onAccent
      let openButton = UIButton(configuration: openConfig, primaryAction: UIAction { _ in onOpen() })
      openButton.accessibilityIdentifier = "today-pop-open"
      openButton.heightAnchor.constraint(equalToConstant: 44).isActive = true
      actionsRow.addArrangedSubview(openButton)
    }

    var copyConfig = UIButton.Configuration.filled()
    copyConfig.image = UIImage(systemName: "link")
    copyConfig.title = resolved.isAccessible ? nil : String(localized: "today.action.copyLink", bundle: .lody)
    copyConfig.cornerStyle = .medium
    copyConfig.baseBackgroundColor = TodayPalette.cardFill
    copyConfig.baseForegroundColor = TodayPalette.label
    let copyButton = UIButton(configuration: copyConfig, primaryAction: UIAction { _ in onCopyLink() })
    copyButton.accessibilityIdentifier = "today-pop-copy"
    copyButton.accessibilityLabel = String(localized: "today.action.copyLink", bundle: .lody)
    copyButton.heightAnchor.constraint(equalToConstant: 44).isActive = true
    if resolved.isAccessible {
      copyButton.widthAnchor.constraint(equalToConstant: 44).isActive = true
    }
    actionsRow.addArrangedSubview(copyButton)
    root.addArrangedSubview(actionsRow)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  private static func quickButton(titleKey: String, symbol: String, id: String, action: @escaping () -> Void) -> UIButton {
    var config = UIButton.Configuration.filled()
    config.image = UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .medium))
    config.title = String(localized: String.LocalizationValue(titleKey), bundle: .lody)
    config.imagePlacement = .top
    config.imagePadding = 3
    config.cornerStyle = .medium
    config.baseBackgroundColor = TodayPalette.cardFill
    config.baseForegroundColor = TodayPalette.label
    config.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 4, bottom: 6, trailing: 4)
    config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
      var out = incoming
      out.font = .systemFont(ofSize: 11, weight: .medium)
      return out
    }
    let button = UIButton(configuration: config, primaryAction: UIAction { _ in action() })
    button.accessibilityIdentifier = id
    button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
    return button
  }
}
