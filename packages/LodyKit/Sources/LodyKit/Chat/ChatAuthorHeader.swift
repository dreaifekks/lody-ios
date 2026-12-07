import UIKit

final class ChatHeaderHitButton: UIButton {
  var minimumHitSize = CGSize(width: 44, height: 44)
  /// Caps downward hit expansion so header buttons never steal touches inside the message bubble.
  var maxHitBottom: CGFloat?

  override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
    guard !isHidden, isEnabled, alpha > 0.01 else { return false }
    let dx = min(0, (bounds.width - minimumHitSize.width) / 2)
    let dy = min(0, (bounds.height - minimumHitSize.height) / 2)
    var hitBounds = bounds.insetBy(dx: dx, dy: dy)
    if let maxHitBottom, hitBounds.maxY > maxHitBottom {
      hitBounds.size.height = max(0, maxHitBottom - hitBounds.minY)
    }
    return hitBounds.contains(point)
  }
}

enum ChatAuthorVisual: Equatable {
  case emoji(String)
  case asset(String, fallbackInitial: String)
  case terminal
  case initial(String)

  static func resolve(for author: ChatMessageAuthor) -> ChatAuthorVisual {
    if let emoji = author.resolvedEmoji {
      return .emoji(emoji)
    }
    let initial = Self.firstInitial(of: author.name)
    if let brand = author.brandId?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
       !brand.isEmpty,
       let asset = LodyAgentIcon.asset(cliType: "builtin", agentType: brand)
    {
      return .asset(asset, fallbackInitial: initial)
    }
    if let cliType = author.cliType?.trimmingCharacters(in: .whitespacesAndNewlines),
       let agentType = author.agentType?.trimmingCharacters(in: .whitespacesAndNewlines),
       !cliType.isEmpty,
       !agentType.isEmpty
    {
      switch LodyAgentIcon.mark(cliType: cliType, agentType: agentType) {
      case .asset(let asset):
        return .asset(asset, fallbackInitial: initial)
      case .terminal:
        return .terminal
      case .generic:
        return .initial(initial)
      }
    }
    return .initial(initial)
  }

  private static func firstInitial(of name: String) -> String {
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let first = trimmed.first else { return "?" }
    return String(first).uppercased()
  }
}

/// A user turn's header (read mark, time, optional source link, name) and the sender's avatar,
/// drawn on the turn's first row: its attachments when it has some, otherwise its first bubble.
@MainActor
final class ChatAuthorHeader {
  static let avatarSize: CGFloat = 36
  static let avatarSlot: CGFloat = avatarSize + 10
  static let height: CGFloat = 22
  /// One secondary ink for the whole header (mark, time, name): quieter than the message,
  /// clearer than tertiary text.
  static let ink = UIColor.secondaryLabel

  let mark = UIImageView()
  let timeLabel = UILabel()
  let sourceButton = ChatHeaderHitButton(type: .system)
  let separatorLabel = UILabel()
  let label = UILabel()
  let avatar = UIImageView()
  let agentAvatarButton = ChatHeaderHitButton(type: .custom)
  let agentGlyphLabel = UILabel()
  let agentMarkView = UIImageView()

  var onInspectAuthor: ((ChatMessageAuthor, UIView) -> Void)?
  var onOpenSourceSession: ((String) -> Void)?

  private(set) var currentAgentAuthor: ChatMessageAuthor?
  private(set) var currentSourceSessionID: String?
  private(set) var currentAgentVisual: ChatAuthorVisual?
  private var photo: URL?
  private var views: [UIView] {
    [mark, timeLabel, sourceButton, separatorLabel, label, avatar, agentAvatarButton]
  }

  var headerFrame: CGRect {
    var result = label.frame.union(mark.frame)
    if !timeLabel.isHidden { result = result.union(timeLabel.frame) }
    if !sourceButton.isHidden { result = result.union(sourceButton.frame) }
    return result
  }

  init() {
    for item in [timeLabel, separatorLabel, label] {
      item.font = .dynamic(of: 13)
      item.numberOfLines = 1
      item.lineBreakMode = .byTruncatingTail
    }
    timeLabel.font = UIFont.dynamic(of: 13).withTabularNumbers()
    timeLabel.textColor = Self.ink
    separatorLabel.text = "\u{00B7}"
    separatorLabel.textColor = .tertiaryLabel
    label.textColor = Self.ink
    label.textAlignment = .right

    var sourceConfig = UIButton.Configuration.plain()
    sourceConfig.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 2, bottom: 0, trailing: 2)
    sourceConfig.imagePadding = 3
    sourceConfig.image = UIImage(
      systemName: "arrow.turn.left.up",
      withConfiguration: UIImage.SymbolConfiguration(pointSize: 10, weight: .semibold)
    )
    sourceConfig.baseForegroundColor = Self.ink
    sourceConfig.titleLineBreakMode = .byTruncatingTail
    sourceButton.configuration = sourceConfig
    sourceButton.maxHitBottom = Self.height + 4
    sourceButton.addAction(UIAction { [weak self] _ in self?.openSourceSession() }, for: .touchUpInside)

    mark.contentMode = .scaleAspectFit
    mark.tintColor = Self.ink

    avatar.contentMode = .scaleAspectFill
    avatar.clipsToBounds = true
    avatar.layer.cornerRadius = Self.avatarSize / 2

    agentAvatarButton.backgroundColor = .secondarySystemBackground
    agentAvatarButton.clipsToBounds = true
    agentAvatarButton.layer.cornerRadius = Self.avatarSize / 2
    agentAvatarButton.addAction(UIAction { [weak self] _ in self?.inspectAuthor() }, for: .touchUpInside)

    agentGlyphLabel.textAlignment = .center
    agentGlyphLabel.textColor = .label
    agentGlyphLabel.isUserInteractionEnabled = false
    agentAvatarButton.addSubview(agentGlyphLabel)

    agentMarkView.contentMode = .scaleAspectFit
    agentMarkView.tintColor = .label
    agentMarkView.isUserInteractionEnabled = false
    agentAvatarButton.addSubview(agentMarkView)
  }

  func install(in container: UIView) {
    for view in views {
      view.isAccessibilityElement = false
      view.isHidden = true
      container.addSubview(view)
    }
  }

  @discardableResult
  func inspectAuthor() -> Bool {
    guard let author = currentAgentAuthor else { return false }
    onInspectAuthor?(author, agentAvatarButton)
    return true
  }

  @discardableResult
  func openSourceSession() -> Bool {
    guard let id = currentSourceSessionID, !id.isEmpty else { return false }
    onOpenSourceSession?(id)
    return true
  }

  /// Applies the row's sender and returns its spoken summary, or nil when the row has no header.
  @discardableResult
  func apply(_ row: ChatRow) -> String? {
    let shown = !row.author.isEmpty
    if !shown {
      currentAgentAuthor = nil
      currentSourceSessionID = nil
      currentAgentVisual = nil
      for view in views { view.isHidden = true }
      return nil
    }

    mark.isHidden = false
    label.isHidden = false
    let marks = ["seen": "checkmark.circle", "queued": "clock", "sending": "circle.dotted", "sent": "circle"]
    let symbol = marks[row.readState] ?? marks["sent"]!
    mark.image = UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .regular))

    let fallbackMember = String(localized: "native.chat.member", bundle: .lody)
    let senderName: String
    if let agentAuthor = row.agentAuthor {
      currentAgentAuthor = agentAuthor
      senderName = agentAuthor.displayName
      photo = nil
      avatar.isHidden = true
      agentAvatarButton.isHidden = false
      agentAvatarButton.accessibilityIdentifier = row.entryID + ":author-details"
      let detailsTemplate = String(localized: "native.chat.messageAuthor.details", bundle: .lody)
      agentAvatarButton.accessibilityLabel = Self.formatLocalizedField(
        detailsTemplate,
        key: "native.chat.messageAuthor.details",
        fallbackPrefix: "View sender",
        value: senderName
      )
      applyAgentVisual(ChatAuthorVisual.resolve(for: agentAuthor))

      if row.authorSourceNavigable, !agentAuthor.sessionId.isEmpty {
        currentSourceSessionID = agentAuthor.sessionId
        let rawSourceText = String(localized: "native.chat.messageAuthor.source", bundle: .lody)
        let openSourceText = rawSourceText == "native.chat.messageAuthor.source" ? "Open source conversation" : rawSourceText
        let displayTitle: String
        let accessibleTitle: String
        if row.authorSourceTitle.isEmpty {
          displayTitle = openSourceText
          accessibleTitle = openSourceText
        } else {
          displayTitle = row.authorSourceTitle
          accessibleTitle = openSourceText + ": " + row.authorSourceTitle
        }
        var config = sourceButton.configuration ?? .plain()
        var attributed = AttributedString(displayTitle)
        attributed.font = UIFont.dynamic(of: 13)
        config.attributedTitle = attributed
        sourceButton.configuration = config
        sourceButton.accessibilityIdentifier = row.entryID + ":source-session"
        sourceButton.accessibilityLabel = accessibleTitle
        sourceButton.isHidden = false
        separatorLabel.isHidden = false
        timeLabel.text = row.authorTime
        timeLabel.isHidden = row.authorTime.isEmpty
        label.text = senderName
      } else {
        currentSourceSessionID = nil
        sourceButton.isHidden = true
        separatorLabel.isHidden = true
        timeLabel.isHidden = true
        label.text = [row.authorTime, senderName].filter { !$0.isEmpty }.joined(separator: "  ")
      }
    } else {
      currentAgentAuthor = nil
      currentSourceSessionID = nil
      currentAgentVisual = nil
      agentAvatarButton.isHidden = true
      sourceButton.isHidden = true
      separatorLabel.isHidden = true
      timeLabel.isHidden = true
      avatar.isHidden = false
      if row.authorName.isEmpty {
        senderName = fallbackMember
      } else {
        senderName = row.authorName
      }
      label.text = [row.authorTime, senderName].filter { !$0.isEmpty }.joined(separator: "  ")
      let monogram = LodyListPhoto.monogram(String(senderName.prefix(1)).uppercased(), side: Self.avatarSize)
      let url = LodyListPhoto.url(row.authorImage)
      photo = url
      avatar.image = monogram
      if let url {
        if let cached = LodyListPhoto.image(for: url, ready: { [weak self] image in
          guard let self, self.photo == url else { return }
          self.avatar.image = image
        }) { avatar.image = cached }
      }
    }

    let state = String(localized: String.LocalizationValue("native.chat.read." + row.readState), bundle: .lody)
    return [senderName, row.authorTime, state].filter { !$0.isEmpty }.joined(separator: ", ")
  }

  static func formatLocalizedField(_ template: String, key: String, fallbackPrefix: String, value: String) -> String {
    if template == key || !template.contains("%@") {
      return fallbackPrefix + ": " + value
    }
    return String.localizedStringWithFormat(template, value)
  }

  private func applyAgentVisual(_ visual: ChatAuthorVisual) {
    currentAgentVisual = visual
    let traits = agentAvatarButton.traitCollection
    switch visual {
    case .emoji(let emoji):
      agentMarkView.isHidden = true
      agentGlyphLabel.isHidden = false
      agentGlyphLabel.font = .systemFont(ofSize: 18)
      agentGlyphLabel.text = emoji
    case .asset(let name, let fallbackInitial):
      let resolved = UIImage(named: name, in: .main, compatibleWith: traits)
        ?? UIImage(named: name, in: .lody, compatibleWith: traits)
      if let resolved {
        agentGlyphLabel.isHidden = true
        agentMarkView.isHidden = false
        agentMarkView.image = resolved.withRenderingMode(.alwaysTemplate)
      } else {
        agentMarkView.isHidden = true
        agentGlyphLabel.isHidden = false
        agentGlyphLabel.font = .systemFont(ofSize: 15, weight: .semibold)
        agentGlyphLabel.text = fallbackInitial
      }
    case .terminal:
      agentGlyphLabel.isHidden = true
      agentMarkView.isHidden = false
      agentMarkView.image = UIImage(
        systemName: "terminal",
        withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .medium)
      )
    case .initial(let letter):
      agentMarkView.isHidden = true
      agentGlyphLabel.isHidden = false
      agentGlyphLabel.font = .systemFont(ofSize: 15, weight: .semibold)
      agentGlyphLabel.text = letter
    }
  }

  /// Lays the header out right-aligned above `contentTop`, ending at the avatar column, with
  /// the avatar beside the turn's first content.
  func layout(width: CGFloat, top: CGFloat) {
    guard !label.isHidden else { return }
    let right = width - Self.avatarSlot
    let avatarFrame = CGRect(x: width - Self.avatarSize, y: top + Self.height, width: Self.avatarSize, height: Self.avatarSize)
    avatar.frame = avatarFrame
    agentAvatarButton.frame = avatarFrame
    agentGlyphLabel.frame = agentAvatarButton.bounds
    let glyphInset: CGFloat = 9
    agentMarkView.frame = agentAvatarButton.bounds.insetBy(dx: glyphInset, dy: glyphInset)

    let lineHeight = Self.height - 4
    if sourceButton.isHidden {
      let labelWidth = min(right - 18, ceil(label.sizeThatFits(CGSize(width: right, height: Self.height)).width))
      label.frame = CGRect(x: right - labelWidth, y: top, width: labelWidth, height: lineHeight)
      mark.frame = CGRect(x: label.frame.minX - 18, y: label.frame.midY - 7, width: 14, height: 14)
      return
    }

    let available = max(48, right - 18)
    let fittedTime = timeLabel.isHidden ? 0 : ceil(timeLabel.sizeThatFits(CGSize(width: available, height: Self.height)).width)
    let timeReserve = fittedTime > 0 ? fittedTime + 6 : 0
    let separatorWidth = ceil(separatorLabel.sizeThatFits(CGSize(width: 24, height: Self.height)).width)
    let separatorSlot = separatorWidth + 8
    let remainingForNames = max(32, available - timeReserve - separatorSlot)

    let naturalName = ceil(label.sizeThatFits(CGSize(width: remainingForNames, height: Self.height)).width)
    let naturalSource = ceil(sourceButton.sizeThatFits(CGSize(width: remainingForNames, height: Self.height)).width)

    let nameWidth: CGFloat
    let sourceWidth: CGFloat
    if naturalName + naturalSource <= remainingForNames {
      nameWidth = naturalName
      sourceWidth = naturalSource
    } else {
      let half = floor(remainingForNames * 0.5)
      if naturalName <= half {
        nameWidth = naturalName
        sourceWidth = max(24, remainingForNames - nameWidth)
      } else if naturalSource <= half {
        sourceWidth = naturalSource
        nameWidth = max(24, remainingForNames - sourceWidth)
      } else {
        nameWidth = half
        sourceWidth = max(24, remainingForNames - half)
      }
    }

    label.frame = CGRect(x: right - nameWidth, y: top, width: nameWidth, height: lineHeight)
    separatorLabel.frame = CGRect(x: label.frame.minX - 4 - separatorWidth, y: top, width: separatorWidth, height: lineHeight)
    sourceButton.maxHitBottom = top + Self.height + 2
    sourceButton.frame = CGRect(x: separatorLabel.frame.minX - 4 - sourceWidth, y: top, width: sourceWidth, height: lineHeight)

    let leadingEdge: CGFloat
    if !timeLabel.isHidden, fittedTime > 0 {
      timeLabel.frame = CGRect(x: sourceButton.frame.minX - 6 - fittedTime, y: top, width: fittedTime, height: lineHeight)
      leadingEdge = timeLabel.frame.minX
    } else {
      leadingEdge = sourceButton.frame.minX
    }
    mark.frame = CGRect(x: leadingEdge - 18, y: label.frame.midY - 7, width: 14, height: 14)
  }
}

/// Snapshot-only sender popover matching Web `MessageAuthorIdentity`: shows Role / Agent Config
/// details, model/reasoning/mode settings, and optional navigation back to the source conversation.
@MainActor
final class ChatMessageAuthorPopoverController: UIViewController, UIPopoverPresentationControllerDelegate {
  let author: ChatMessageAuthor
  let canOpenSource: Bool
  var onOpenSource: ((String) -> Void)?

  private let stack = UIStackView()

  init(author: ChatMessageAuthor, canOpenSource: Bool, onOpenSource: ((String) -> Void)? = nil) {
    self.author = author
    self.canOpenSource = canOpenSource
    self.onOpenSource = onOpenSource
    super.init(nibName: nil, bundle: nil)
    modalPresentationStyle = .popover
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .systemBackground
    view.accessibilityIdentifier = "message-author-popover"

    stack.axis = .vertical
    stack.alignment = .leading
    stack.spacing = 6
    stack.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(stack)

    let titleLabel = UILabel()
    titleLabel.font = .systemFont(ofSize: 15, weight: .semibold)
    titleLabel.textColor = .label
    titleLabel.numberOfLines = 0
    titleLabel.text = author.displayName
    titleLabel.accessibilityIdentifier = "message-author-title"
    stack.addArrangedSubview(titleLabel)

    if author.role != nil {
      let agentNameLabel = UILabel()
      agentNameLabel.font = .dynamic(of: 12)
      agentNameLabel.textColor = .secondaryLabel
      agentNameLabel.numberOfLines = 0
      agentNameLabel.text = author.name
      agentNameLabel.accessibilityIdentifier = "message-author-agent-name"
      stack.addArrangedSubview(agentNameLabel)
    }

    if let model = author.model, let displayName = author.resolvedModelDisplayName {
      let rowText: String
      if model.source == "runtime" {
        rowText = ChatAuthorHeader.formatLocalizedField(
          String(localized: "native.chat.messageAuthor.model", bundle: .lody),
          key: "native.chat.messageAuthor.model",
          fallbackPrefix: "Model",
          value: displayName
        )
      } else {
        rowText = ChatAuthorHeader.formatLocalizedField(
          String(localized: "native.chat.messageAuthor.configuredModel", bundle: .lody),
          key: "native.chat.messageAuthor.configuredModel",
          fallbackPrefix: "Configured model",
          value: displayName
        )
      }
      stack.addArrangedSubview(detailRow(rowText, id: "message-author-model"))
    }

    if let effort = author.reasoningEffort, !effort.isEmpty {
      stack.addArrangedSubview(detailRow(
        ChatAuthorHeader.formatLocalizedField(
          String(localized: "native.chat.messageAuthor.reasoning", bundle: .lody),
          key: "native.chat.messageAuthor.reasoning",
          fallbackPrefix: "Reasoning",
          value: effort
        ),
        id: "message-author-reasoning"
      ))
    }

    if let fast = author.fastMode {
      let valueText = Self.booleanLabel(fast)
      stack.addArrangedSubview(detailRow(
        ChatAuthorHeader.formatLocalizedField(
          String(localized: "native.chat.messageAuthor.fast", bundle: .lody),
          key: "native.chat.messageAuthor.fast",
          fallbackPrefix: "Fast mode",
          value: valueText
        ),
        id: "message-author-fast"
      ))
    }

    if let plan = author.planMode {
      let valueText = Self.booleanLabel(plan)
      stack.addArrangedSubview(detailRow(
        ChatAuthorHeader.formatLocalizedField(
          String(localized: "native.chat.messageAuthor.plan", bundle: .lody),
          key: "native.chat.messageAuthor.plan",
          fallbackPrefix: "Plan mode",
          value: valueText
        ),
        id: "message-author-plan"
      ))
    }

    if canOpenSource, !author.sessionId.isEmpty {
      var config = UIButton.Configuration.plain()
      config.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0)
      config.imagePadding = 6
      config.image = UIImage(
        systemName: "arrow.turn.left.up",
        withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
      )
      let rawOpenSource = String(localized: "native.chat.messageAuthor.source", bundle: .lody)
      let openSourceTitle = rawOpenSource == "native.chat.messageAuthor.source" ? "Open source conversation" : rawOpenSource
      var attributed = AttributedString(openSourceTitle)
      attributed.font = UIFont.systemFont(ofSize: 13, weight: .medium)
      config.attributedTitle = attributed
      let button = UIButton(configuration: config)
      button.accessibilityIdentifier = "message-author-open-source"
      button.translatesAutoresizingMaskIntoConstraints = false
      button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
      button.addAction(UIAction { [weak self] _ in
        guard let self else { return }
        let targetID = self.author.sessionId
        let handler = self.onOpenSource
        if self.presentingViewController != nil {
          self.dismiss(animated: true) { handler?(targetID) }
        } else {
          handler?(targetID)
        }
      }, for: .touchUpInside)
      stack.addArrangedSubview(button)
    }

    let pad: CGFloat = 14
    NSLayoutConstraint.activate([
      stack.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: pad),
      stack.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: pad),
      stack.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -pad),
      stack.bottomAnchor.constraint(lessThanOrEqualTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -pad),
      stack.widthAnchor.constraint(lessThanOrEqualToConstant: 260),
    ])

    updatePreferredSize()
  }

  override func viewDidLayoutSubviews() {
    super.viewDidLayoutSubviews()
    updatePreferredSize()
  }

  private func updatePreferredSize() {
    let fitted = stack.systemLayoutSizeFitting(
      CGSize(width: 260, height: UIView.layoutFittingCompressedSize.height),
      withHorizontalFittingPriority: .fittingSizeLevel,
      verticalFittingPriority: .fittingSizeLevel
    )
    let size = CGSize(width: max(180, min(288, ceil(fitted.width) + 28)), height: ceil(fitted.height) + 28)
    if preferredContentSize != size { preferredContentSize = size }
  }

  private static func booleanLabel(_ enabled: Bool) -> String {
    if enabled {
      let raw = String(localized: "native.chat.messageAuthor.on", bundle: .lody)
      return raw == "native.chat.messageAuthor.on" ? "On" : raw
    }
    let raw = String(localized: "native.chat.messageAuthor.off", bundle: .lody)
    return raw == "native.chat.messageAuthor.off" ? "Off" : raw
  }

  private func detailRow(_ text: String, id: String) -> UILabel {
    let label = UILabel()
    label.font = .dynamic(of: 13)
    label.textColor = .label
    label.numberOfLines = 0
    label.text = text
    label.accessibilityIdentifier = id
    return label
  }

  func adaptivePresentationStyle(for controller: UIPresentationController) -> UIModalPresentationStyle { .none }
  func adaptivePresentationStyle(for controller: UIPresentationController, traitCollection: UITraitCollection) -> UIModalPresentationStyle { .none }
}
