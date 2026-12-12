import UIKit

/// Telegram-style (and native Lody-style) Hebi8 PA message bubble cell with:
/// - Consecutive same-side avatar merging & directional Telegram corner radii.
/// - Embedded Markdown rendering via `ChatMarkdownView` (`ChatMarkdownStore`).
/// - Reply quote banner with tap-to-scroll / tap-to-open-session.
/// - Compact bottom-right timestamp + delivery micro-badge (with tappable flush for `holding`).
/// - Emoji reaction pills below the bubble + long-press quick reaction menu.
/// - Left-swipe-to-reply gesture with rubber-band physics and haptic threshold.
final class PaBubbleCell: UICollectionViewCell, UIGestureRecognizerDelegate, UIContextMenuInteractionDelegate {
  private static let avatarSize: CGFloat = 28
  private static let avatarGap: CGFloat = 8
  private static let bubblePaddingH: CGFloat = 12
  private static let bubblePaddingTop: CGFloat = 8
  private static let bubblePaddingBottom: CGFloat = 6
  private static let quoteHeight: CGFloat = 34
  private static let quoteSpacing: CGFloat = 6
  private static let footerHeight: CGFloat = 18
  private static let footerSpacing: CGFloat = 4
  private static let reactionsHeight: CGFloat = 28
  private static let reactionsSpacing: CGFloat = 4
  private static let swipeThreshold: CGFloat = 40
  private static let swipeMaxOffset: CGFloat = 56

  var onLink: ((String) -> Void)?
  var onImage: ((String) -> Void)?
  var onReply: ((ChatPaReplyTo) -> Void)?
  var onToggleReaction: ((_ targetId: String, _ turnId: String, _ emoji: String, _ active: Bool, _ quote: String) -> Void)?
  var onFlushHold: (() -> Void)?
  var onQuoteTap: ((ChatPaReplyTo) -> Void)?

  private(set) var row: ChatRow?
  private var markdown: ChatMarkdownView?
  private var loadedAvatarURL: URL?
  private var loadedAvatarImage: UIImage?
  private var displayActive = true

  private let swipeContainer = UIView()
  private let swipeReplyIcon = UIImageView()
  private let avatarContainer = UIView()
  private let avatarImageView = UIImageView()
  private let avatarLabel = UILabel()
  private let bubbleView = UIView()
  private let borderLayer = CAShapeLayer()
  private let quoteButton = UIButton(type: .system)
  private let quoteStripe = UIView()
  private let quoteAuthorLabel = UILabel()
  private let quoteBodyLabel = UILabel()
  private let footerStack = UIStackView()
  private let flushButton = UIButton(type: .system)
  private let timeLabel = UILabel()
  private let statusIcon = UIImageView()
  private let reactionsStack = UIStackView()

  private lazy var swipePan = UIPanGestureRecognizer(target: self, action: #selector(handleSwipePan(_:)))
  private let swipeFeedback = UIImpactFeedbackGenerator(style: .medium)
  private var swipeTriggered = false

  override init(frame: CGRect) {
    super.init(frame: frame)
    backgroundColor = .clear
    contentView.backgroundColor = .clear
    clipsToBounds = false
    contentView.clipsToBounds = false

    swipeReplyIcon.image = UIImage(
      systemName: "arrowshape.turn.up.left.fill",
      withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold)
    )
    swipeReplyIcon.tintColor = .lodyAccent
    swipeReplyIcon.contentMode = .center
    swipeReplyIcon.alpha = 0
    contentView.addSubview(swipeReplyIcon)

    contentView.addSubview(swipeContainer)

    avatarContainer.clipsToBounds = true
    avatarContainer.layer.cornerRadius = Self.avatarSize / 2
    avatarImageView.contentMode = .scaleAspectFill
    avatarLabel.textAlignment = .center
    avatarContainer.addSubview(avatarImageView)
    avatarContainer.addSubview(avatarLabel)
    swipeContainer.addSubview(avatarContainer)

    bubbleView.clipsToBounds = false
    bubbleView.layer.addSublayer(borderLayer)
    borderLayer.fillColor = UIColor.clear.cgColor
    swipeContainer.addSubview(bubbleView)

    quoteButton.backgroundColor = UIColor.tertiarySystemFill.withAlphaComponent(0.75)
    quoteButton.layer.cornerRadius = 8
    quoteButton.layer.cornerCurve = .continuous
    quoteButton.addAction(UIAction { [weak self] _ in
      guard let reply = self?.row?.paBubble?.replyTo else { return }
      self?.onQuoteTap?(reply)
    }, for: .touchUpInside)
    quoteStripe.backgroundColor = .lodyAccent
    quoteStripe.layer.cornerRadius = 1.25
    quoteStripe.isUserInteractionEnabled = false
    quoteAuthorLabel.font = .systemFont(ofSize: 11, weight: .semibold)
    quoteAuthorLabel.textColor = .lodyAccent
    quoteAuthorLabel.lineBreakMode = .byTruncatingTail
    quoteAuthorLabel.isUserInteractionEnabled = false
    quoteBodyLabel.font = .systemFont(ofSize: 11.5, weight: .regular)
    quoteBodyLabel.textColor = .secondaryLabel
    quoteBodyLabel.lineBreakMode = .byTruncatingTail
    quoteBodyLabel.isUserInteractionEnabled = false
    quoteButton.addSubview(quoteStripe)
    quoteButton.addSubview(quoteAuthorLabel)
    quoteButton.addSubview(quoteBodyLabel)
    bubbleView.addSubview(quoteButton)

    footerStack.axis = .horizontal
    footerStack.alignment = .center
    footerStack.spacing = 4
    var flushConfig = UIButton.Configuration.plain()
    flushConfig.image = UIImage(
      systemName: "arrow.up.circle.fill",
      withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
    )
    flushConfig.title = String(localized: "pa.delivery.sendNow", bundle: .lody)
    flushConfig.imagePadding = 3
    flushConfig.baseForegroundColor = .lodyAccent
    flushConfig.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 2, bottom: 0, trailing: 2)
    flushConfig.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
      var out = incoming
      out.font = UIFont.systemFont(ofSize: 11, weight: .semibold)
      return out
    }
    flushButton.configuration = flushConfig
    flushButton.accessibilityIdentifier = "pa-flush-hold-button"
    flushButton.addAction(UIAction { [weak self] _ in
      UIImpactFeedbackGenerator(style: .light).impactOccurred()
      self?.onFlushHold?()
    }, for: .touchUpInside)

    timeLabel.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
    timeLabel.textColor = .tertiaryLabel
    statusIcon.contentMode = .scaleAspectFit
    footerStack.addArrangedSubview(flushButton)
    footerStack.addArrangedSubview(timeLabel)
    footerStack.addArrangedSubview(statusIcon)
    bubbleView.addSubview(footerStack)

    reactionsStack.axis = .horizontal
    reactionsStack.alignment = .center
    reactionsStack.spacing = 5
    swipeContainer.addSubview(reactionsStack)

    swipePan.delegate = self
    swipeContainer.addGestureRecognizer(swipePan)
    bubbleView.addInteraction(UIContextMenuInteraction(delegate: self))

    lodyObserveTraitChanges([.userInterfaceStyle, .preferredContentSizeCategory]) { (cell: PaBubbleCell, _) in
      cell.applyAppearance()
      cell.setNeedsLayout()
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  func configure(_ row: ChatRow, markdown: ChatMarkdownView) {
    self.row = row
    if self.markdown !== markdown {
      if self.markdown?.superview === bubbleView {
        self.markdown?.clearSelection()
        self.markdown?.removeFromSuperview()
      }
      self.markdown = markdown
      bubbleView.addSubview(markdown)
    }
    markdown.onLink = { [weak self] in self?.onLink?($0) }
    markdown.onImage = { [weak self] in self?.onImage?($0) }
    markdown.setDisplayActive(displayActive)

    guard let bubble = row.paBubble else { return }

    // Quote bar
    if let reply = bubble.replyTo {
      quoteButton.isHidden = false
      quoteAuthorLabel.text = reply.authorLabel(paDisplayName: bubble.displayName)
      quoteBodyLabel.text = reply.quote.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    } else {
      quoteButton.isHidden = true
    }

    // Footer status & timestamp
    timeLabel.text = bubble.timeLabel
    timeLabel.isHidden = bubble.timeLabel.isEmpty
    if bubble.isFromUser {
      let delivery = bubble.delivery ?? "delivered"
      flushButton.isHidden = delivery != "holding"
      if delivery == "holding" {
        statusIcon.isHidden = true
      } else if delivery == "queued_mid_round" {
        statusIcon.isHidden = false
        statusIcon.image = UIImage(systemName: "clock", withConfiguration: UIImage.SymbolConfiguration(pointSize: 10.5, weight: .medium))
        statusIcon.tintColor = .secondaryLabel
      } else {
        statusIcon.isHidden = false
        statusIcon.image = UIImage(systemName: "checkmark", withConfiguration: UIImage.SymbolConfiguration(pointSize: 10.5, weight: .semibold))
        statusIcon.tintColor = .lodyAccent
      }
    } else {
      flushButton.isHidden = true
      statusIcon.isHidden = true
    }

    // Avatar
    let showAvatar = bubble.style == "telegram" && !bubble.isFromUser && (bubble.groupPosition == .single || bubble.groupPosition == .last)
    avatarContainer.isHidden = !showAvatar
    if showAvatar {
      configureAvatar(bubble.avatar)
    }

    // Reactions
    rebuildReactions(bubble)

    accessibilityIdentifier = "pa-bubble:" + bubble.targetId
    applyAppearance()
    setNeedsLayout()
  }

  func setDisplayActive(_ active: Bool) {
    guard displayActive != active else { return }
    displayActive = active
    if markdown?.superview === bubbleView {
      markdown?.setDisplayActive(active)
    }
  }

  func flashHighlight() {
    let targetRowId = row?.id
    let flashColor = UIColor.lodyAccent.withAlphaComponent(0.26)
    UIView.animate(withDuration: 0.16, animations: {
      self.bubbleView.backgroundColor = flashColor
    }, completion: { [weak self] _ in
      guard let self, self.row?.id == targetRowId else { return }
      UIView.animate(withDuration: 0.45) {
        self.applyAppearance()
      }
    })
  }

  private func configureAvatar(_ raw: String) {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.hasPrefix("data:"), let comma = trimmed.firstIndex(of: ",") {
      let payload = String(trimmed[trimmed.index(after: comma)...])
      if let data = Data(base64Encoded: payload), let img = UIImage(data: data) {
        avatarImageView.isHidden = false
        avatarLabel.isHidden = true
        avatarImageView.contentMode = .scaleAspectFill
        avatarImageView.image = img
        avatarContainer.backgroundColor = .clear
        return
      }
    }
    if trimmed.hasPrefix("https://") || trimmed.hasPrefix("http://"), let url = URL(string: trimmed) {
      if loadedAvatarURL == url, let loadedAvatarImage {
        avatarImageView.isHidden = false
        avatarLabel.isHidden = true
        avatarImageView.contentMode = .scaleAspectFill
        avatarImageView.image = loadedAvatarImage
        avatarContainer.backgroundColor = .clear
        return
      }
      if let cached = LodyListPhoto.image(for: url, shape: .original, ready: { [weak self] img in
        guard let self,
              self.row?.paBubble?.avatar.trimmingCharacters(in: .whitespacesAndNewlines) == trimmed else { return }
        self.loadedAvatarURL = url
        self.loadedAvatarImage = img
        self.avatarImageView.isHidden = false
        self.avatarLabel.isHidden = true
        self.avatarImageView.contentMode = .scaleAspectFill
        self.avatarImageView.image = img
        self.avatarContainer.backgroundColor = .clear
      }) {
        loadedAvatarURL = url
        loadedAvatarImage = cached
        avatarImageView.isHidden = false
        avatarLabel.isHidden = true
        avatarImageView.contentMode = .scaleAspectFill
        avatarImageView.image = cached
        avatarContainer.backgroundColor = .clear
        return
      }
    }
    if !trimmed.isEmpty && !trimmed.hasPrefix("http") {
      avatarImageView.isHidden = true
      avatarLabel.isHidden = false
      avatarLabel.text = String(trimmed.prefix(2))
      avatarLabel.font = .systemFont(ofSize: 14)
      avatarContainer.backgroundColor = .secondarySystemFill
      return
    }
    avatarImageView.isHidden = false
    avatarLabel.isHidden = true
    avatarImageView.image = UIImage(
      systemName: "sparkles",
      withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
    )
    avatarImageView.tintColor = .lodyAccent
    avatarImageView.contentMode = .center
    avatarContainer.backgroundColor = UIColor.lodyAccent.withAlphaComponent(0.14)
  }

  private func rebuildReactions(_ bubble: ChatPaBubbleData) {
    for view in reactionsStack.arrangedSubviews {
      reactionsStack.removeArrangedSubview(view)
      view.removeFromSuperview()
    }
    reactionsStack.isHidden = bubble.reactions.isEmpty
    guard !bubble.reactions.isEmpty else { return }

    let quoteText = Self.quoteExcerpt(from: row?.text ?? "")
    for pill in bubble.reactions {
      let button = UIButton(type: .system)
      var config = UIButton.Configuration.filled()
      config.cornerStyle = .capsule
      config.contentInsets = NSDirectionalEdgeInsets(top: 3, leading: 8, bottom: 3, trailing: 8)
      let label = pill.count > 1 ? "\(pill.emoji) \(pill.count)" : pill.emoji
      var attrs = AttributeContainer()
      attrs.font = UIFont.systemFont(ofSize: 12, weight: pill.fromUser ? .semibold : .regular)
      attrs.foregroundColor = pill.fromUser ? UIColor.lodyAccent : UIColor.label
      config.attributedTitle = AttributedString(label, attributes: attrs)
      config.baseBackgroundColor = pill.fromUser
        ? UIColor.lodyAccent.withAlphaComponent(0.16)
        : UIColor.secondarySystemFill
      button.configuration = config
      button.layer.borderWidth = pill.fromUser ? 1 : 0.5
      button.layer.borderColor = (pill.fromUser ? UIColor.lodyAccent.withAlphaComponent(0.45) : UIColor.separator.withAlphaComponent(0.35))
        .resolvedColor(with: traitCollection).cgColor
      button.layer.cornerRadius = 12
      button.accessibilityIdentifier = "pa-reaction:\(bubble.targetId):\(pill.emoji)"
      button.isUserInteractionEnabled = bubble.interactive
      if bubble.interactive {
        button.addAction(UIAction { [weak self] _ in
          UIImpactFeedbackGenerator(style: .light).impactOccurred()
          self?.onToggleReaction?(bubble.targetId, bubble.turnId, pill.emoji, !pill.fromUser, quoteText)
        }, for: .touchUpInside)
      }
      reactionsStack.addArrangedSubview(button)
    }
  }

  private func applyAppearance() {
    guard let bubble = row?.paBubble else { return }
    let isTelegram = bubble.style == "telegram"
    let isPendingDelivery = bubble.isFromUser && (bubble.delivery == "holding" || bubble.delivery == "queued_mid_round")

    if !isTelegram && !bubble.isFromUser {
      bubbleView.backgroundColor = .clear
      borderLayer.strokeColor = UIColor.clear.cgColor
      borderLayer.lineDashPattern = nil
      borderLayer.lineWidth = 0
      return
    }

    if bubble.isFromUser {
      bubbleView.backgroundColor = isPendingDelivery
        ? UIColor.lodyAccent.withAlphaComponent(0.07)
        : UIColor.lodyAccent.withAlphaComponent(0.14)
      let stroke = isPendingDelivery
        ? UIColor.lodyAccent.withAlphaComponent(0.55)
        : UIColor.lodyAccent.withAlphaComponent(0.24)
      borderLayer.strokeColor = stroke.resolvedColor(with: traitCollection).cgColor
      borderLayer.lineWidth = isPendingDelivery ? 1.25 : 0.75
      borderLayer.lineDashPattern = isPendingDelivery ? [5, 3] : nil
    } else {
      bubbleView.backgroundColor = .secondarySystemBackground
      borderLayer.strokeColor = UIColor.separator.withAlphaComponent(0.22).resolvedColor(with: traitCollection).cgColor
      borderLayer.lineWidth = 0.5
      borderLayer.lineDashPattern = nil
    }
  }

  private static func cornerRadii(for bubble: ChatPaBubbleData) -> (tl: CGFloat, tr: CGFloat, br: CGFloat, bl: CGFloat) {
    if bubble.style != "telegram" {
      return bubble.isFromUser ? (16, 16, 16, 16) : (0, 0, 0, 0)
    }
    let full: CGFloat = 18
    let mid: CGFloat = 8
    let tail: CGFloat = 5
    if bubble.isFromUser {
      switch bubble.groupPosition {
      case .single: return (full, full, tail, full)
      case .first: return (full, full, mid, full)
      case .middle: return (full, mid, mid, full)
      case .last: return (full, mid, tail, full)
      }
    } else {
      switch bubble.groupPosition {
      case .single: return (full, full, full, tail)
      case .first: return (full, full, full, mid)
      case .middle: return (mid, full, full, mid)
      case .last: return (mid, full, full, tail)
      }
    }
  }

  private static func roundedRectPath(rect: CGRect, tl: CGFloat, tr: CGFloat, br: CGFloat, bl: CGFloat) -> UIBezierPath {
    let path = UIBezierPath()
    let minX = rect.minX, maxX = rect.maxX, minY = rect.minY, maxY = rect.maxY
    path.move(to: CGPoint(x: minX + tl, y: minY))
    path.addLine(to: CGPoint(x: maxX - tr, y: minY))
    path.addArc(withCenter: CGPoint(x: maxX - tr, y: minY + tr), radius: tr, startAngle: -.pi / 2, endAngle: 0, clockwise: true)
    path.addLine(to: CGPoint(x: maxX, y: maxY - br))
    path.addArc(withCenter: CGPoint(x: maxX - br, y: maxY - br), radius: br, startAngle: 0, endAngle: .pi / 2, clockwise: true)
    path.addLine(to: CGPoint(x: minX + bl, y: maxY))
    path.addArc(withCenter: CGPoint(x: minX + bl, y: maxY - bl), radius: bl, startAngle: .pi / 2, endAngle: .pi, clockwise: true)
    path.addLine(to: CGPoint(x: minX, y: minY + tl))
    path.addArc(withCenter: CGPoint(x: minX + tl, y: minY + tl), radius: tl, startAngle: .pi, endAngle: 3 * .pi / 2, clockwise: true)
    path.close()
    return path
  }

  static func verticalPadding(for bubble: ChatPaBubbleData) -> (top: CGFloat, bottom: CGFloat) {
    if bubble.style != "telegram" { return (6, 6) }
    switch bubble.groupPosition {
    case .single: return (5, 5)
    case .first: return (5, 2)
    case .middle: return (2, 2)
    case .last: return (2, 5)
    }
  }

  static func maxBubbleWidth(for bubble: ChatPaBubbleData, columnWidth: CGFloat) -> CGFloat {
    if bubble.style != "telegram" && !bubble.isFromUser {
      return max(1, columnWidth)
    }
    let ratio: CGFloat = bubble.style == "telegram" ? 0.82 : 0.85
    let cap: CGFloat = bubble.style == "telegram" ? 520 : 560
    let leftReserved: CGFloat = (bubble.style == "telegram" && !bubble.isFromUser) ? (avatarSize + avatarGap) : 0
    return max(120, min(columnWidth - leftReserved - 16, min(columnWidth * ratio, cap)))
  }

  static func bubbleWidth(for row: ChatRow, columnWidth: CGFloat, traits: UITraitCollection) -> CGFloat {
    guard let bubble = row.paBubble else { return max(120, columnWidth) }
    if bubble.style != "telegram" && !bubble.isFromUser {
      return max(1, columnWidth)
    }
    let maxW = maxBubbleWidth(for: bubble, columnWidth: columnWidth)
    let text = row.text
    let hasBlockSyntax = text.contains("\n") || text.contains("```") || text.contains("|")
      || text.hasPrefix("#") || text.hasPrefix("- ") || text.hasPrefix("* ")
    if hasBlockSyntax {
      return maxW
    }
    let bodyFont = UIFont.dynamic(of: 16, compatibleWith: traits)
    let textW = ceil((text as NSString).size(withAttributes: [.font: bodyFont]).width) + 12
    var minContentW: CGFloat = bubble.isFromUser && bubble.delivery == "holding" ? 116 : 64
    if let reply = bubble.replyTo {
      let quoteFont = UIFont.systemFont(ofSize: 12, weight: .regular)
      let quoteW = ceil((reply.quote as NSString).size(withAttributes: [.font: quoteFont]).width) + 28
      minContentW = max(minContentW, min(maxW - bubblePaddingH * 2, quoteW))
    }
    let desired = max(minContentW, textW) + bubblePaddingH * 2
    return min(maxW, max(96, desired))
  }

  static func markdownWidth(for row: ChatRow, columnWidth: CGFloat, traits: UITraitCollection) -> CGFloat {
    guard let bubble = row.paBubble else { return max(40, columnWidth) }
    let w = bubbleWidth(for: row, columnWidth: columnWidth, traits: traits)
    if bubble.style != "telegram" && !bubble.isFromUser { return w }
    return max(40, w - bubblePaddingH * 2)
  }

  static func height(row: ChatRow, markdownHeight: CGFloat, columnWidth: CGFloat) -> CGFloat {
    guard let bubble = row.paBubble else { return max(36, markdownHeight + 16) }
    let pad = verticalPadding(for: bubble)
    let isFlatLodyPa = bubble.style != "telegram" && !bubble.isFromUser
    var innerHeight: CGFloat = isFlatLodyPa ? 0 : (bubblePaddingTop + bubblePaddingBottom)
    if bubble.replyTo != nil {
      innerHeight += quoteHeight + quoteSpacing
    }
    innerHeight += max(20, markdownHeight)
    if !bubble.timeLabel.isEmpty || bubble.isFromUser {
      innerHeight += footerSpacing + footerHeight
    }
    var total = pad.top + innerHeight + pad.bottom
    if !bubble.reactions.isEmpty {
      total += reactionsSpacing + reactionsHeight
    }
    return ceil(max(36, total))
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    guard let row, let bubble = row.paBubble, let markdown else { return }

    let width = contentView.bounds.width
    let height = contentView.bounds.height
    swipeContainer.frame = contentView.bounds
    swipeReplyIcon.frame = CGRect(x: width - 34, y: (height - 28) / 2, width: 28, height: 28)

    let pad = Self.verticalPadding(for: bubble)
    let isTelegram = bubble.style == "telegram"
    let isFlatLodyPa = !isTelegram && !bubble.isFromUser
    let contentPadH: CGFloat = isFlatLodyPa ? 0 : Self.bubblePaddingH
    let contentPadTop: CGFloat = isFlatLodyPa ? 0 : Self.bubblePaddingTop
    let contentPadBottom: CGFloat = isFlatLodyPa ? 0 : Self.bubblePaddingBottom
    let bubbleW = Self.bubbleWidth(for: row, columnWidth: width, traits: traitCollection)
    let mdMaxWidth = Self.markdownWidth(for: row, columnWidth: width, traits: traitCollection)

    markdown.measure(width: mdMaxWidth)
    let mdHeight = max(20, markdown.measuredHeight)
    let hasFooter = !bubble.timeLabel.isEmpty || bubble.isFromUser
    let hasQuote = bubble.replyTo != nil

    var cursorY = contentPadTop
    if hasQuote {
      let quoteW = max(40, bubbleW - contentPadH * 2)
      quoteButton.frame = CGRect(x: contentPadH, y: cursorY, width: quoteW, height: Self.quoteHeight)
      quoteStripe.frame = CGRect(x: 6, y: 5, width: 2.5, height: Self.quoteHeight - 10)
      quoteAuthorLabel.frame = CGRect(x: 14, y: 4, width: max(10, quoteW - 20), height: 13)
      quoteBodyLabel.frame = CGRect(x: 14, y: 17, width: max(10, quoteW - 20), height: 14)
      cursorY += Self.quoteHeight + Self.quoteSpacing
    }

    markdown.frame = CGRect(x: contentPadH, y: cursorY, width: mdMaxWidth, height: mdHeight)
    cursorY += mdHeight

    if hasFooter {
      cursorY += Self.footerSpacing
      let footerFit = footerStack.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize)
      let footerW = min(bubbleW - contentPadH * 2, ceil(footerFit.width))
      footerStack.frame = CGRect(
        x: bubbleW - contentPadH - footerW,
        y: cursorY,
        width: footerW,
        height: Self.footerHeight
      )
      cursorY += Self.footerHeight
    }

    let bubbleH = cursorY + contentPadBottom
    let bubbleX: CGFloat
    if bubble.isFromUser {
      bubbleX = width - bubbleW
    } else if isTelegram {
      bubbleX = Self.avatarSize + Self.avatarGap
    } else {
      bubbleX = 0
    }
    bubbleView.frame = CGRect(x: bubbleX, y: pad.top, width: bubbleW, height: bubbleH)

    if !isFlatLodyPa {
      let r = Self.cornerRadii(for: bubble)
      let path = Self.roundedRectPath(rect: bubbleView.bounds, tl: r.tl, tr: r.tr, br: r.br, bl: r.bl)
      let mask = CAShapeLayer()
      mask.path = path.cgPath
      bubbleView.layer.mask = mask
      borderLayer.frame = bubbleView.bounds
      borderLayer.path = path.cgPath
    } else {
      bubbleView.layer.mask = nil
      borderLayer.path = nil
    }

    if !avatarContainer.isHidden {
      avatarContainer.frame = CGRect(
        x: 0,
        y: bubbleView.frame.maxY - Self.avatarSize,
        width: Self.avatarSize,
        height: Self.avatarSize
      )
      avatarImageView.frame = avatarContainer.bounds
      avatarLabel.frame = avatarContainer.bounds
    }

    if !reactionsStack.isHidden {
      let fit = reactionsStack.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize)
      let rxW = min(width - bubbleX, ceil(fit.width))
      let rxX = bubble.isFromUser ? max(0, width - rxW) : bubbleX
      reactionsStack.frame = CGRect(
        x: rxX,
        y: bubbleView.frame.maxY + Self.reactionsSpacing,
        width: rxW,
        height: Self.reactionsHeight
      )
    }

    var ancestor: UIView? = superview
    while let current = ancestor, !(current is UIScrollView) { ancestor = current.superview }
    markdown.trackedScrollView = ancestor as? UIScrollView
    ChatTableViewport.apply(to: markdown)
  }

  override func prepareForReuse() {
    super.prepareForReuse()
    row = nil
    loadedAvatarURL = nil
    loadedAvatarImage = nil
    onLink = nil
    onImage = nil
    onReply = nil
    onToggleReaction = nil
    onFlushHold = nil
    onQuoteTap = nil
    swipeTriggered = false
    swipeContainer.transform = .identity
    swipeReplyIcon.alpha = 0
    displayActive = true
    if markdown?.superview === bubbleView {
      markdown?.clearSelection()
      markdown?.onLink = nil
      markdown?.onImage = nil
      markdown?.removeFromSuperview()
    }
    markdown = nil
  }

  // MARK: - Swipe Left To Reply

  func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
    guard gestureRecognizer === swipePan else { return true }
    var view = touch.view
    while let current = view, current !== swipeContainer, current !== contentView {
      if let scrollView = current as? UIScrollView,
         scrollView.isScrollEnabled,
         scrollView.contentSize.width > scrollView.bounds.width + 1
      {
        return false
      }
      view = current.superview
    }
    return true
  }

  override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
    guard gestureRecognizer === swipePan else { return super.gestureRecognizerShouldBegin(gestureRecognizer) }
    guard row?.paBubble?.interactive == true else { return false }
    let velocity = swipePan.velocity(in: swipeContainer)
    return velocity.x < 0 && abs(velocity.x) > abs(velocity.y) * 1.4
  }

  @objc private func handleSwipePan(_ pan: UIPanGestureRecognizer) {
    let translation = pan.translation(in: contentView)
    switch pan.state {
    case .began:
      swipeTriggered = false
      swipeFeedback.prepare()
    case .changed:
      let dx = min(0, translation.x)
      let clamped = max(-Self.swipeMaxOffset, dx * 0.65)
      swipeContainer.transform = CGAffineTransform(translationX: clamped, y: 0)
      let progress = min(1, abs(clamped) / Self.swipeThreshold)
      swipeReplyIcon.alpha = progress
      swipeReplyIcon.transform = CGAffineTransform(scaleX: 0.75 + 0.25 * progress, y: 0.75 + 0.25 * progress)
      if abs(clamped) >= Self.swipeThreshold && !swipeTriggered {
        swipeTriggered = true
        swipeFeedback.impactOccurred()
      }
    case .ended, .cancelled, .failed:
      let shouldReply = pan.state == .ended && swipeTriggered
      UIView.animate(withDuration: 0.24, delay: 0, usingSpringWithDamping: 0.78, initialSpringVelocity: 0.4) {
        self.swipeContainer.transform = .identity
        self.swipeReplyIcon.alpha = 0
        self.swipeReplyIcon.transform = .identity
      }
      if shouldReply, let reply = makeReplyPayload() {
        onReply?(reply)
      }
      swipeTriggered = false
    default:
      break
    }
  }

  // MARK: - Long-Press Quick Reactions & Context Menu

  func contextMenuInteraction(
    _ interaction: UIContextMenuInteraction,
    configurationForMenuAtLocation location: CGPoint
  ) -> UIContextMenuConfiguration? {
    guard let row, let bubble = row.paBubble else { return nil }
    let quoteText = Self.quoteExcerpt(from: row.text)
    let activeUserEmojis = Set(bubble.reactions.filter(\.fromUser).map(\.emoji))
    return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
      var sections: [UIMenuElement] = []

      if bubble.interactive {
        let reactionActions = bubble.quickReactions.map { emoji in
          let isActive = activeUserEmojis.contains(emoji)
          return UIAction(
            title: emoji,
            state: isActive ? .on : .off
          ) { [weak self] _ in
            self?.onToggleReaction?(bubble.targetId, bubble.turnId, emoji, !isActive, quoteText)
          }
        }
        if !reactionActions.isEmpty {
          let reactionMenu = UIMenu(
            title: String(localized: "pa.reaction.menuTitle", bundle: .lody),
            options: .displayInline,
            children: reactionActions
          )
          sections.append(reactionMenu)
        }
      }

      var primaryActions: [UIAction] = []
      if bubble.interactive {
        primaryActions.append(
          UIAction(
            title: String(localized: "pa.action.reply", bundle: .lody),
            image: UIImage(systemName: "arrowshape.turn.up.left")
          ) { [weak self] _ in
            if let reply = self?.makeReplyPayload() {
              self?.onReply?(reply)
            }
          }
        )
      }
      primaryActions.append(
        UIAction(
          title: String(localized: "native.chat.copy", bundle: .lody),
          image: UIImage(systemName: "doc.on.doc")
        ) { _ in
          UIPasteboard.general.setMessageMarkdown(row.text)
        }
      )
      if bubble.isFromUser && bubble.delivery == "holding" {
        primaryActions.insert(
          UIAction(
            title: String(localized: "pa.delivery.sendNow", bundle: .lody),
            image: UIImage(systemName: "arrow.up.circle")
          ) { [weak self] _ in
            self?.onFlushHold?()
          },
          at: 0
        )
      }
      sections.append(UIMenu(options: .displayInline, children: primaryActions))
      return UIMenu(children: sections)
    }
  }

  func makeReplyPayload() -> ChatPaReplyTo? {
    guard let row, let bubble = row.paBubble, bubble.interactive else { return nil }
    return ChatPaReplyTo(
      targetId: bubble.targetId,
      from: bubble.isFromUser ? "user" : "pa",
      linkedSessionId: nil,
      quote: Self.quoteExcerpt(from: row.text)
    )
  }

  static func quoteExcerpt(from text: String) -> String {
    let collapsed = text
      .components(separatedBy: .whitespacesAndNewlines)
      .filter { !$0.isEmpty }
      .joined(separator: " ")
    return ChatPaReplyTo.clampWireQuote(
      collapsed,
      maxCharacters: ChatPaReplyTo.maxPreviewQuoteCharacters,
      maxUTF16Units: ChatPaReplyTo.maxWireQuoteUTF16Units
    )
  }
}
