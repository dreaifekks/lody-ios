import ChatKit
import LodyDesignSystem
import UIKit

enum ChatQueueAction {
  case steer(ChatQueuedDraft)
  case send(ChatQueuedDraft)
  case edit(ChatQueuedDraft)
  case details(ChatQueuedDraft)
  case moveToTop(ChatQueuedDraft)
  case moveUp(ChatQueuedDraft)
  case moveDown(ChatQueuedDraft)
  case remove(ChatQueuedDraft)
  case focusEdit(ChatQueuedDraft)
}

struct ChatQueuedDraft: Equatable {
  let cid: String
  let id: String
  let text: String
  var displayText: String = ""
  var editText: String = ""
  var quotes: [QueuedMessageQuote] = []
  var keptAttachments: [QueuedMessageAttachment] = []
  var attachments: [String] = []
  var userId: String?
  var userName: String?
  var timestamp: String?
  var paused = false
  var isEditing = false
  var editingStartedAt: Double?
  var steering = false
  var canSteer = true
  var isPendingLocal = false
  var runConfig: QueuedMessageRunConfig?

  init(
    cid: String? = nil,
    id: String,
    text: String,
    displayText: String? = nil,
    editText: String? = nil,
    quotes: [QueuedMessageQuote] = [],
    keptAttachments: [QueuedMessageAttachment] = [],
    canSteer: Bool = true,
    attachments: [String] = [],
    userId: String? = nil,
    userName: String? = nil,
    timestamp: String? = nil,
    paused: Bool = false,
    isEditing: Bool = false,
    editingStartedAt: Double? = nil,
    steering: Bool = false,
    isPendingLocal: Bool = false,
    runConfig: QueuedMessageRunConfig? = nil
  ) {
    self.cid = cid ?? id
    self.id = id
    self.text = text
    self.displayText = displayText ?? text
    self.editText = editText ?? text
    self.quotes = quotes
    self.keptAttachments = keptAttachments
    self.canSteer = canSteer
    self.attachments = attachments
    self.userId = userId
    self.userName = userName
    self.timestamp = timestamp
    self.paused = paused
    self.isEditing = isEditing
    self.editingStartedAt = editingStartedAt
    self.steering = steering
    self.isPendingLocal = isPendingLocal
    self.runConfig = runConfig
  }

  static let headerHeight: CGFloat = 36

  static func rowHeight(_ draft: ChatQueuedDraft) -> CGFloat {
    let hasCaption = !draft.attachments.isEmpty || draft.paused
    let caption = hasCaption ? ceil(UIFont.dynamic(of: 12).lineHeight) + 2 : 0
    return max(44, ceil(UIFont.dynamic(of: 15).lineHeight) + caption + 10)
  }

  static func panelHeight(_ drafts: [ChatQueuedDraft], expanded: Bool) -> CGFloat {
    guard !drafts.isEmpty else { return 0 }
    if !expanded { return headerHeight }
    let rowsHeight = drafts.prefix(3).reduce(CGFloat(0)) { $0 + rowHeight($1) }
    return headerHeight + rowsHeight
  }
}

struct ChatComposerQueueEdit: Equatable {
  let cid: String
  let id: String
  let position: Int
  var keptAttachments: [QueuedMessageAttachment]
  let original: ChatQueuedDraft
}

final class ChatQueueView: CKGlassSurface {
  private let headerButton = UIButton(type: .system)
  private let chevronView = UIImageView()
  private let headerTitle = UILabel()
  private let headerCount = UILabel()
  private let headerSeparator = UIView()
  private let scroll = UIScrollView()
  private let stack = UIStackView()

  private var rendered: [ChatQueuedDraft] = []
  private var rows: [String: UIView] = [:]
  private var moreButtons: [String: UIButton] = [:]
  private var expanded = true
  private var lastKey = ""

  var onSteer: ((String) -> Void)?
  var onAction: ((ChatQueueAction) -> Void)?
  var onHeightChange: (() -> Void)?
  private(set) var panelHeight: CGFloat = 0

  init() {
    super.init(interactive: true)
    accessibilityIdentifier = "session-queue"
    onHidden = { [weak self] in
      guard let self else { return }
      self.panelHeight = 0
      self.onHeightChange?()
    }
    lodySetCorners(.fixed(20))

    chevronView.image = UIImage(
      systemName: "chevron.down",
      withConfiguration: UIImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
    )
    chevronView.tintColor = .secondaryLabel
    chevronView.contentMode = .scaleAspectFit
    chevronView.setContentHuggingPriority(.required, for: .horizontal)

    headerTitle.font = .dynamic(of: 13, weight: .medium)
    headerTitle.textColor = .label
    headerTitle.text = String(localized: "native.chat.queue.upNext", bundle: .lody)
    headerTitle.setContentHuggingPriority(.required, for: .horizontal)
    headerTitle.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

    headerCount.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
    headerCount.textColor = .secondaryLabel
    headerCount.setContentHuggingPriority(.defaultLow, for: .horizontal)
    headerCount.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

    let headerRow = UIStackView(arrangedSubviews: [chevronView, headerTitle, headerCount])
    headerRow.axis = .horizontal
    headerRow.alignment = .center
    headerRow.spacing = 6
    headerRow.isUserInteractionEnabled = false
    headerRow.translatesAutoresizingMaskIntoConstraints = false

    headerButton.accessibilityIdentifier = "session-queue-toggle"
    headerButton.addAction(UIAction { [weak self] _ in self?.toggleExpanded() }, for: .touchUpInside)
    headerButton.addSubview(headerRow)
    NSLayoutConstraint.activate([
      headerRow.leadingAnchor.constraint(equalTo: headerButton.leadingAnchor, constant: 14),
      headerRow.trailingAnchor.constraint(equalTo: headerButton.trailingAnchor, constant: -14),
      headerRow.centerYAnchor.constraint(equalTo: headerButton.centerYAnchor),
    ])

    headerSeparator.backgroundColor = .separator

    stack.axis = .vertical
    scroll.addSubview(stack)
    contentView.addSubview(headerButton)
    contentView.addSubview(headerSeparator)
    contentView.addSubview(scroll)

    for view in [headerButton, headerSeparator, scroll, stack] {
      view.translatesAutoresizingMaskIntoConstraints = false
    }
    NSLayoutConstraint.activate([
      headerButton.topAnchor.constraint(equalTo: contentView.topAnchor),
      headerButton.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
      headerButton.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
      headerButton.heightAnchor.constraint(equalToConstant: ChatQueuedDraft.headerHeight),
      headerSeparator.topAnchor.constraint(equalTo: headerButton.bottomAnchor),
      headerSeparator.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
      headerSeparator.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
      headerSeparator.heightAnchor.constraint(equalToConstant: 1 / UIScreen.main.scale),
      scroll.topAnchor.constraint(equalTo: headerSeparator.bottomAnchor),
      scroll.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
      scroll.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
      scroll.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
      stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
      stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
      stack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
      stack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
      stack.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor),
    ])
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  private func toggleExpanded() {
    expanded.toggle()
    updateDisclosureVisuals(animated: true)
    panelHeight = ChatQueuedDraft.panelHeight(rendered, expanded: expanded)
    onHeightChange?()
  }

  private func updateDisclosureVisuals(animated: Bool) {
    let transform = expanded ? CGAffineTransform.identity : CGAffineTransform(rotationAngle: -.pi / 2)
    let apply = {
      self.chevronView.transform = transform
      self.scroll.isHidden = !self.expanded
      self.headerSeparator.isHidden = !self.expanded
    }
    if animated && UIView.areAnimationsEnabled {
      UIView.animate(withDuration: 0.2, animations: apply)
    } else {
      apply()
    }
    headerButton.accessibilityValue = expanded
      ? String(localized: "native.chat.queue.expanded", bundle: .lody)
      : String(localized: "native.chat.queue.collapsed", bundle: .lody)
  }

  func render(
    _ drafts: [ChatQueuedDraft],
    canMutate: Bool,
    running: Bool,
    canSteerNow: Bool,
    steeringID: String,
    firstOnly: Bool,
    editingCid: String?,
    suppressedHandoffIDs: Set<String> = []
  ) {
    let countText = String.localizedStringWithFormat(
      String(localized: "native.chat.queue.count", bundle: .lody),
      drafts.count
    )
    headerCount.text = countText
    headerButton.accessibilityLabel = "\(headerTitle.text ?? ""), \(countText)"
    updateDisclosureVisuals(animated: false)

    let renderKey = "\(canMutate)|\(running)|\(canSteerNow)|\(steeringID)|\(firstOnly)|\(editingCid ?? "")"
    if rendered != drafts || lastKey != renderKey {
      for draft in rendered where !drafts.contains(where: { $0.id == draft.id }) {
        guard !suppressedHandoffIDs.contains(draft.id), !suppressedHandoffIDs.contains(draft.cid),
              let row = rows[draft.id], !draft.text.isEmpty else { continue }
        ChatSendHandoff.begin(id: draft.id, source: row, straight: true)
      }
      rendered = drafts
      lastKey = renderKey
      stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
      rows.removeAll()
      moreButtons.removeAll()

      let realDrafts = drafts.filter { !$0.isPendingLocal }
      let firstSteerableId = realDrafts.first(where: \.canSteer)?.id
      let anyEditing = editingCid != nil

      for (index, draft) in drafts.enumerated() {
        let isEditedHere = editingCid != nil && (draft.cid == editingCid || draft.id == editingCid)
        let isEditedElsewhere = !isEditedHere && draft.isEditing
        let rowView = buildRow(
          draft: draft,
          index: index,
          realCount: realDrafts.count,
          canMutate: canMutate,
          running: running,
          canSteerNow: canSteerNow,
          steeringID: steeringID,
          firstOnly: firstOnly,
          firstSteerableId: firstSteerableId,
          isEditedHere: isEditedHere,
          isEditedElsewhere: isEditedElsewhere,
          anyEditing: anyEditing
        )
        stack.addArrangedSubview(rowView)
        rowView.heightAnchor.constraint(equalToConstant: ChatQueuedDraft.rowHeight(draft)).isActive = true
        rows[draft.id] = rowView
      }
    }

    if !drafts.isEmpty {
      panelHeight = ChatQueuedDraft.panelHeight(drafts, expanded: expanded)
    }
    // onHidden releases the height once the glass finishes leaving.
    setVisible(!drafts.isEmpty)
  }

  private func buildRow(
    draft: ChatQueuedDraft,
    index: Int,
    realCount: Int,
    canMutate: Bool,
    running: Bool,
    canSteerNow: Bool,
    steeringID: String,
    firstOnly: Bool,
    firstSteerableId: String?,
    isEditedHere: Bool,
    isEditedElsewhere: Bool,
    anyEditing: Bool
  ) -> UIView {
    let container = UIView()
    container.accessibilityIdentifier = draft.id + ":queue-row"

    let indexLabel = UILabel()
    indexLabel.text = "\(index + 1)"
    indexLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
    indexLabel.textColor = .tertiaryLabel
    indexLabel.textAlignment = .center
    indexLabel.setContentHuggingPriority(.required, for: .horizontal)
    indexLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
    indexLabel.widthAnchor.constraint(equalToConstant: 18).isActive = true

    let previewText = draft.displayText.isEmpty ? draft.text : draft.displayText
    let textLabel = UILabel()
    textLabel.text = previewText.isEmpty
      ? String(localized: "native.chat.row.queuedAttachmentsOnly", bundle: .lody)
      : previewText
    textLabel.font = .dynamic(of: 15)
    textLabel.textColor = previewText.isEmpty ? .tertiaryLabel : .label
    textLabel.lineBreakMode = .byTruncatingTail
    textLabel.numberOfLines = 1
    textLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
    textLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    textLabel.accessibilityIdentifier = draft.id + ":queued"
    textLabel.accessibilityLabel = ([String(localized: "native.chat.row.queued", bundle: .lody) + ": " + previewText] + draft.attachments)
      .filter { !$0.isEmpty }.joined(separator: ", ")

    let bodyStack = UIStackView(arrangedSubviews: [textLabel])
    bodyStack.axis = .vertical
    bodyStack.spacing = 2
    bodyStack.setContentHuggingPriority(.defaultLow, for: .horizontal)
    bodyStack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    if draft.paused || !draft.attachments.isEmpty {
      bodyStack.addArrangedSubview(Self.caption(draft.attachments, paused: draft.paused))
    }

    let dimmed = isEditedHere || isEditedElsewhere
    indexLabel.alpha = dimmed ? 0.55 : 1
    bodyStack.alpha = dimmed ? 0.55 : 1

    let trailingView: UIView
    if draft.isPendingLocal {
      let spinner = UIActivityIndicatorView(style: .medium)
      spinner.transform = CGAffineTransform(scaleX: 0.72, y: 0.72)
      spinner.startAnimating()
      spinner.widthAnchor.constraint(equalToConstant: 44).isActive = true
      spinner.heightAnchor.constraint(equalToConstant: 44).isActive = true
      trailingView = spinner
    } else if isEditedHere {
      let badge = UIButton(type: .system)
      var config = UIButton.Configuration.plain()
      config.title = String(localized: "native.chat.queue.editing", bundle: .lody)
      config.image = UIImage(
        systemName: "pencil",
        withConfiguration: UIImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
      )
      config.imagePadding = 4
      config.contentInsets = .init(top: 6, leading: 8, bottom: 6, trailing: 10)
      config.baseForegroundColor = LodyAccent.color
      config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
        var out = incoming
        out.font = .dynamic(of: 12, weight: .semibold)
        return out
      }
      badge.configuration = config
      badge.accessibilityIdentifier = draft.id + ":editing"
      badge.accessibilityLabel = String(localized: "native.chat.queue.editingInComposer", bundle: .lody)
      badge.addAction(UIAction { [weak self] _ in self?.onAction?(.focusEdit(draft)) }, for: .touchUpInside)
      badge.setContentCompressionResistancePriority(.required, for: .horizontal)
      badge.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
      trailingView = badge
    } else if isEditedElsewhere {
      let label = UILabel()
      label.text = String(localized: "native.chat.queue.editing", bundle: .lody)
      label.font = .dynamic(of: 12, weight: .medium)
      label.textColor = .tertiaryLabel
      label.setContentCompressionResistancePriority(.required, for: .horizontal)
      trailingView = label
    } else {
      let button = UIButton(type: .system)
      button.configuration = .plain()
      button.setImage(
        UIImage(systemName: "ellipsis", withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .medium)),
        for: .normal
      )
      button.tintColor = .secondaryLabel
      button.accessibilityIdentifier = draft.id + ":queue-more"
      button.accessibilityLabel = String(localized: "native.chat.queue.moreActions", bundle: .lody)
      button.showsMenuAsPrimaryAction = true
      button.menu = buildRowMenu(
        draft: draft,
        index: index,
        realCount: realCount,
        canMutate: canMutate,
        running: running,
        canSteerNow: canSteerNow,
        steeringID: steeringID,
        firstOnly: firstOnly,
        firstSteerableId: firstSteerableId,
        anyEditing: anyEditing
      )
      button.setContentCompressionResistancePriority(.required, for: .horizontal)
      button.widthAnchor.constraint(equalToConstant: 44).isActive = true
      button.heightAnchor.constraint(equalToConstant: 44).isActive = true
      moreButtons[draft.id] = button
      trailingView = button
    }

    let tapTarget = UIControl()
    tapTarget.addAction(UIAction { [weak self] _ in
      guard let self, !draft.isPendingLocal else { return }
      if isEditedHere {
        self.onAction?(.focusEdit(draft))
      } else {
        self.onAction?(.details(draft))
      }
    }, for: .touchUpInside)
    tapTarget.translatesAutoresizingMaskIntoConstraints = false
    tapTarget.accessibilityIdentifier = draft.id + ":tap"

    let row = UIStackView(arrangedSubviews: [indexLabel, bodyStack, trailingView])
    row.alignment = .center
    row.spacing = 8
    row.isLayoutMarginsRelativeArrangement = true
    row.directionalLayoutMargins = .init(top: 4, leading: 12, bottom: 4, trailing: 4)
    row.translatesAutoresizingMaskIntoConstraints = false

    container.addSubview(row)
    container.addSubview(tapTarget)
    // Let taps on body pass to tapTarget while trailingView buttons handle their own touches.
    bodyStack.isUserInteractionEnabled = false
    indexLabel.isUserInteractionEnabled = false

    NSLayoutConstraint.activate([
      tapTarget.topAnchor.constraint(equalTo: container.topAnchor),
      tapTarget.bottomAnchor.constraint(equalTo: container.bottomAnchor),
      tapTarget.leadingAnchor.constraint(equalTo: container.leadingAnchor),
      tapTarget.trailingAnchor.constraint(equalTo: trailingView.leadingAnchor),
      row.topAnchor.constraint(equalTo: container.topAnchor),
      row.bottomAnchor.constraint(equalTo: container.bottomAnchor),
      row.leadingAnchor.constraint(equalTo: container.leadingAnchor),
      row.trailingAnchor.constraint(equalTo: container.trailingAnchor),
    ])

    if index > 0 {
      let separator = UIView()
      separator.backgroundColor = .separator
      separator.translatesAutoresizingMaskIntoConstraints = false
      container.addSubview(separator)
      NSLayoutConstraint.activate([
        separator.topAnchor.constraint(equalTo: container.topAnchor),
        separator.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 14),
        separator.trailingAnchor.constraint(equalTo: container.trailingAnchor),
        separator.heightAnchor.constraint(equalToConstant: 1 / UIScreen.main.scale),
      ])
    }
    return container
  }

  private func buildRowMenu(
    draft: ChatQueuedDraft,
    index: Int,
    realCount: Int,
    canMutate: Bool,
    running: Bool,
    canSteerNow: Bool,
    steeringID: String,
    firstOnly: Bool,
    firstSteerableId: String?,
    anyEditing: Bool
  ) -> UIMenu {
    var actions: [UIMenuElement] = []

    let waiting = steeringID == draft.id || !draft.canSteer
    if running {
      let canSteerRow = canSteerNow && !waiting && (!firstOnly || draft.id == firstSteerableId || draft.paused)
      if canSteerRow {
        actions.append(UIAction(
          title: String(localized: "native.chat.composer.steer", bundle: .lody),
          image: UIImage(systemName: "arrow.up.circle")
        ) { [weak self] _ in
          if let onAction = self?.onAction {
            onAction(.steer(draft))
          } else {
            self?.onSteer?(draft.id)
          }
        })
      }
    } else if canMutate && !waiting {
      actions.append(UIAction(
        title: String(localized: "native.chat.queue.sendNow", bundle: .lody),
        image: UIImage(systemName: "paperplane")
      ) { [weak self] _ in
        self?.onAction?(.send(draft))
      })
    }

    if canMutate && !anyEditing {
      actions.append(UIAction(
        title: String(localized: "common.edit", bundle: .lody),
        image: UIImage(systemName: "pencil")
      ) { [weak self] _ in
        self?.onAction?(.edit(draft))
      })
    }

    if canMutate && realCount > 1 && !anyEditing {
      var reorderItems: [UIAction] = []
      if index > 0 {
        reorderItems.append(UIAction(
          title: String(localized: "native.chat.queue.moveToTop", bundle: .lody),
          image: UIImage(systemName: "arrow.up.to.line")
        ) { [weak self] _ in
          self?.onAction?(.moveToTop(draft))
        })
        reorderItems.append(UIAction(
          title: String(localized: "native.chat.queue.moveUp", bundle: .lody),
          image: UIImage(systemName: "arrow.up")
        ) { [weak self] _ in
          self?.onAction?(.moveUp(draft))
        })
      }
      if index < realCount - 1 {
        reorderItems.append(UIAction(
          title: String(localized: "native.chat.queue.moveDown", bundle: .lody),
          image: UIImage(systemName: "arrow.down")
        ) { [weak self] _ in
          self?.onAction?(.moveDown(draft))
        })
      }
      if !reorderItems.isEmpty {
        actions.append(UIMenu(options: .displayInline, children: reorderItems))
      }
    }

    actions.append(UIAction(
      title: String(localized: "native.chat.queue.details", bundle: .lody),
      image: UIImage(systemName: "info.circle")
    ) { [weak self] _ in
      self?.onAction?(.details(draft))
    })

    if canMutate {
      let removeAction = UIAction(
        title: String(localized: "common.delete", bundle: .lody),
        image: UIImage(systemName: "trash"),
        attributes: .destructive
      ) { [weak self] _ in
        self?.onAction?(.remove(draft))
      }
      actions.append(UIMenu(options: .displayInline, children: [removeAction]))
    }

    return UIMenu(children: actions)
  }

  private static func caption(_ attachments: [String], paused: Bool) -> UIView {
    let line = UIStackView()
    line.alignment = .center
    line.spacing = 4
    if paused {
      let badge = UILabel()
      badge.text = String(localized: "native.chat.queue.paused", bundle: .lody)
      badge.font = .dynamic(of: 11, weight: .medium)
      badge.textColor = .secondaryLabel
      badge.setContentHuggingPriority(attachments.isEmpty ? .defaultLow : .required, for: .horizontal)
      badge.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
      line.addArrangedSubview(badge)
    }
    if !attachments.isEmpty {
      let clip = UIImageView(
        image: UIImage(systemName: "paperclip", withConfiguration: UIImage.SymbolConfiguration(pointSize: 11, weight: .regular))
      )
      clip.tintColor = .tertiaryLabel
      clip.setContentHuggingPriority(.required, for: .horizontal)
      let names = UILabel()
      names.text = attachments.joined(separator: " · ")
      names.font = .dynamic(of: 12)
      names.textColor = .tertiaryLabel
      names.lineBreakMode = .byTruncatingMiddle
      names.setContentHuggingPriority(.defaultLow, for: .horizontal)
      names.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
      line.addArrangedSubview(clip)
      line.addArrangedSubview(names)
    }
    return line
  }
}

final class ChatQueueEditBannerView: UIView {
  private let glyph = UIImageView()
  private let titleLabel = UILabel()
  private let closeButton = UIButton(type: .system)
  private let chipsScroll = UIScrollView()
  private let chipsStack = UIStackView()
  private let separator = UIView()
  private var chipsHeight: NSLayoutConstraint!

  var onCancel: (() -> Void)?
  var onRemoveKept: ((String) -> Void)?
  private(set) var bannerHeight: CGFloat = 0

  override init(frame: CGRect) {
    super.init(frame: frame)
    accessibilityIdentifier = "composer-queue-edit-banner"
    clipsToBounds = true

    glyph.image = UIImage(
      systemName: "pencil",
      withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
    )
    glyph.tintColor = LodyAccent.color
    glyph.setContentHuggingPriority(.required, for: .horizontal)

    titleLabel.font = .dynamic(of: 12, weight: .medium)
    titleLabel.textColor = .secondaryLabel
    titleLabel.lineBreakMode = .byTruncatingTail
    titleLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
    titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

    closeButton.setImage(
      UIImage(systemName: "xmark", withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .semibold)),
      for: .normal
    )
    closeButton.tintColor = .secondaryLabel
    closeButton.accessibilityIdentifier = "composer-queue-edit-close"
    closeButton.accessibilityLabel = String(localized: "native.chat.queue.cancelEdit", bundle: .lody)
    closeButton.addAction(UIAction { [weak self] _ in self?.onCancel?() }, for: .touchUpInside)
    closeButton.setContentHuggingPriority(.required, for: .horizontal)

    let topRow = UIStackView(arrangedSubviews: [glyph, titleLabel, closeButton])
    topRow.axis = .horizontal
    topRow.alignment = .center
    topRow.spacing = 6

    chipsStack.axis = .horizontal
    chipsStack.alignment = .center
    chipsStack.spacing = 6
    chipsScroll.showsHorizontalScrollIndicator = false
    chipsScroll.addSubview(chipsStack)

    separator.backgroundColor = .separator

    for view in [topRow, chipsScroll, chipsStack, separator] {
      view.translatesAutoresizingMaskIntoConstraints = false
    }
    addSubview(topRow)
    addSubview(chipsScroll)
    addSubview(separator)

    chipsHeight = chipsScroll.heightAnchor.constraint(equalToConstant: 0)
    NSLayoutConstraint.activate([
      topRow.topAnchor.constraint(equalTo: topAnchor, constant: 4),
      topRow.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
      topRow.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
      topRow.heightAnchor.constraint(equalToConstant: 28),
      closeButton.widthAnchor.constraint(equalToConstant: 36),
      closeButton.heightAnchor.constraint(equalToConstant: 28),
      chipsScroll.topAnchor.constraint(equalTo: topRow.bottomAnchor, constant: 2),
      chipsScroll.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
      chipsScroll.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
      chipsHeight,
      chipsStack.topAnchor.constraint(equalTo: chipsScroll.contentLayoutGuide.topAnchor),
      chipsStack.bottomAnchor.constraint(equalTo: chipsScroll.contentLayoutGuide.bottomAnchor),
      chipsStack.leadingAnchor.constraint(equalTo: chipsScroll.contentLayoutGuide.leadingAnchor),
      chipsStack.trailingAnchor.constraint(equalTo: chipsScroll.contentLayoutGuide.trailingAnchor),
      chipsStack.heightAnchor.constraint(equalTo: chipsScroll.frameLayoutGuide.heightAnchor),
      separator.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
      separator.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
      separator.bottomAnchor.constraint(equalTo: bottomAnchor),
      separator.heightAnchor.constraint(equalToConstant: 1 / UIScreen.main.scale),
    ])
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  func render(_ edit: ChatComposerQueueEdit?) {
    guard let edit else {
      isHidden = true
      bannerHeight = 0
      chipsHeight.constant = 0
      chipsStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
      return
    }
    isHidden = false
    titleLabel.text = String.localizedStringWithFormat(
      String(localized: "native.chat.queue.editingBanner", bundle: .lody),
      edit.position
    )
    chipsStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
    for item in edit.keptAttachments {
      chipsStack.addArrangedSubview(makeChip(item))
    }
    let hasChips = !edit.keptAttachments.isEmpty
    chipsScroll.isHidden = !hasChips
    chipsHeight.constant = hasChips ? 30 : 0
    bannerHeight = hasChips ? 70 : 36
  }

  private func makeChip(_ attachment: QueuedMessageAttachment) -> UIView {
    let chip = UIView()
    chip.backgroundColor = .tertiarySystemFill
    chip.layer.cornerRadius = 8
    chip.layer.cornerCurve = .continuous

    let symbolName: String
    switch attachment.type {
    case "image": symbolName = "photo"
    case "comment_reference", "visual_annotation_reference": symbolName = "text.quote"
    default: symbolName = "doc"
    }
    let icon = UIImageView(
      image: UIImage(systemName: symbolName, withConfiguration: UIImage.SymbolConfiguration(pointSize: 11, weight: .medium))
    )
    icon.tintColor = .secondaryLabel
    icon.setContentHuggingPriority(.required, for: .horizontal)

    let label = UILabel()
    label.text = attachment.displayName
    label.font = .dynamic(of: 12)
    label.textColor = .label
    label.lineBreakMode = .byTruncatingMiddle
    label.widthAnchor.constraint(lessThanOrEqualToConstant: 140).isActive = true

    let remove = UIButton(type: .system)
    remove.setImage(
      UIImage(systemName: "xmark", withConfiguration: UIImage.SymbolConfiguration(pointSize: 10, weight: .semibold)),
      for: .normal
    )
    remove.tintColor = .secondaryLabel
    remove.accessibilityLabel = String(localized: "native.chat.queue.removeAttachment", bundle: .lody)
    let editId = attachment.editId
    remove.addAction(UIAction { [weak self] _ in self?.onRemoveKept?(editId) }, for: .touchUpInside)
    remove.widthAnchor.constraint(equalToConstant: 24).isActive = true
    remove.heightAnchor.constraint(equalToConstant: 24).isActive = true

    let stack = UIStackView(arrangedSubviews: [icon, label, remove])
    stack.axis = .horizontal
    stack.alignment = .center
    stack.spacing = 4
    stack.translatesAutoresizingMaskIntoConstraints = false
    chip.addSubview(stack)
    NSLayoutConstraint.activate([
      stack.topAnchor.constraint(equalTo: chip.topAnchor, constant: 2),
      stack.bottomAnchor.constraint(equalTo: chip.bottomAnchor, constant: -2),
      stack.leadingAnchor.constraint(equalTo: chip.leadingAnchor, constant: 8),
      stack.trailingAnchor.constraint(equalTo: chip.trailingAnchor, constant: -4),
    ])
    return chip
  }
}

#if !LODY_SHARE_EXTENSION
final class ChatQueueDetailsController: UIViewController {
  private let draft: ChatQueuedDraft
  private let senderName: String?
  private let runConfig: DescribedQueuedRunConfig
  private let editDisabled: Bool
  private let onEdit: () -> Void

  init(
    draft: ChatQueuedDraft,
    senderName: String?,
    runConfig: DescribedQueuedRunConfig,
    editDisabled: Bool,
    onEdit: @escaping () -> Void
  ) {
    self.draft = draft
    self.senderName = senderName
    self.runConfig = runConfig
    self.editDisabled = editDisabled
    self.onEdit = onEdit
    super.init(nibName: nil, bundle: nil)
    modalPresentationStyle = .pageSheet
    if let sheet = sheetPresentationController {
      sheet.detents = [.medium(), .large()]
      sheet.prefersGrabberVisible = true
    }
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .lodyGround

    let titleLabel = UILabel()
    titleLabel.text = String(localized: "native.chat.queue.details", bundle: .lody)
    titleLabel.font = .dynamic(of: 17, weight: .semibold)
    titleLabel.textColor = .label

    let closeButton = UIButton(type: .system)
    closeButton.setImage(
      UIImage(systemName: "xmark", withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold)),
      for: .normal
    )
    closeButton.tintColor = .secondaryLabel
    closeButton.accessibilityLabel = String(localized: "common.close", bundle: .lody)
    closeButton.addAction(UIAction { [weak self] _ in self?.dismiss(animated: true) }, for: .touchUpInside)
    closeButton.widthAnchor.constraint(equalToConstant: 44).isActive = true
    closeButton.heightAnchor.constraint(equalToConstant: 44).isActive = true

    let header = UIStackView(arrangedSubviews: [titleLabel, UIView(), closeButton])
    header.axis = .horizontal
    header.alignment = .center

    let scroll = UIScrollView()
    let content = UIStackView()
    content.axis = .vertical
    content.spacing = 14

    let fullText = draft.displayText.isEmpty ? draft.text : draft.displayText
    if !fullText.isEmpty {
      let well = UIView()
      well.backgroundColor = .lodyInset
      well.layer.cornerRadius = 12
      well.layer.cornerCurve = .continuous

      let textView = UITextView()
      textView.isEditable = false
      textView.isScrollEnabled = false
      textView.backgroundColor = .clear
      textView.font = .dynamic(of: 15)
      textView.textColor = .label
      textView.textContainerInset = .init(top: 12, left: 10, bottom: 12, right: 10)
      textView.text = fullText
      textView.translatesAutoresizingMaskIntoConstraints = false
      well.addSubview(textView)
      NSLayoutConstraint.activate([
        textView.topAnchor.constraint(equalTo: well.topAnchor),
        textView.bottomAnchor.constraint(equalTo: well.bottomAnchor),
        textView.leadingAnchor.constraint(equalTo: well.leadingAnchor),
        textView.trailingAnchor.constraint(equalTo: well.trailingAnchor),
      ])
      content.addArrangedSubview(well)
    }

    if !draft.keptAttachments.isEmpty {
      let attachRow = UIStackView()
      attachRow.axis = .vertical
      attachRow.spacing = 6
      for attachment in draft.keptAttachments {
        let chip = UILabel()
        chip.text = attachment.displayName
        chip.font = .dynamic(of: 13)
        chip.textColor = .secondaryLabel
        attachRow.addArrangedSubview(chip)
      }
      content.addArrangedSubview(attachRow)
    }

    var rows: [(String, String)] = []
    if let senderName, !senderName.isEmpty {
      rows.append((String(localized: "native.chat.queue.details.sender", bundle: .lody), senderName))
    }
    if let formattedTime = formattedQueuedTime(draft.timestamp) {
      rows.append((String(localized: "native.chat.queue.details.queuedAt", bundle: .lody), formattedTime))
    }
    if draft.paused {
      rows.append((
        String(localized: "native.chat.queue.details.status", bundle: .lody),
        String(localized: "native.chat.queue.paused", bundle: .lody)
      ))
    }
    if let roleName = runConfig.roleName, !roleName.isEmpty {
      rows.append((String(localized: "native.chat.queue.details.role", bundle: .lody), roleName))
    }
    if let agent = runConfig.agentLabel, !agent.isEmpty {
      rows.append((String(localized: "native.chat.queue.details.agent", bundle: .lody), agent))
    }
    if let model = runConfig.modelLabel, !model.isEmpty {
      rows.append((String(localized: "native.chat.queue.details.model", bundle: .lody), model))
    }
    if let reasoning = runConfig.reasoningLabel, !reasoning.isEmpty {
      rows.append((String(localized: "native.chat.queue.details.reasoning", bundle: .lody), reasoning))
    }
    if let mode = runConfig.modeLabel, !mode.isEmpty {
      rows.append((String(localized: "native.chat.queue.details.mode", bundle: .lody), mode))
    }
    let onLabel = String(localized: "native.chat.queue.details.on", bundle: .lody)
    if runConfig.planOn {
      rows.append((String(localized: "native.chat.queue.details.plan", bundle: .lody), onLabel))
    }
    if runConfig.fastOn {
      rows.append((String(localized: "native.chat.queue.details.fast", bundle: .lody), onLabel))
    }

    if !rows.isEmpty {
      let card = UIStackView()
      card.axis = .vertical
      card.spacing = 8
      card.isLayoutMarginsRelativeArrangement = true
      card.directionalLayoutMargins = .init(top: 12, leading: 14, bottom: 12, trailing: 14)
      card.backgroundColor = .lodyInset
      card.layer.cornerRadius = 12
      card.layer.cornerCurve = .continuous
      for (term, value) in rows {
        let termLabel = UILabel()
        termLabel.text = term
        termLabel.font = .dynamic(of: 13)
        termLabel.textColor = .secondaryLabel
        termLabel.setContentHuggingPriority(.required, for: .horizontal)

        let valueLabel = UILabel()
        valueLabel.text = value
        valueLabel.font = .dynamic(of: 13, weight: .medium)
        valueLabel.textColor = .label
        valueLabel.textAlignment = .right
        valueLabel.lineBreakMode = .byTruncatingTail

        let line = UIStackView(arrangedSubviews: [termLabel, valueLabel])
        line.axis = .horizontal
        line.spacing = 12
        card.addArrangedSubview(line)
      }
      content.addArrangedSubview(card)
    }

    let editButton = UIButton(type: .system)
    var editConfig = UIButton.Configuration.filled()
    editConfig.title = String(localized: "common.edit", bundle: .lody)
    editConfig.image = UIImage(
      systemName: "pencil",
      withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
    )
    editConfig.imagePadding = 6
    editConfig.cornerStyle = .capsule
    editConfig.baseBackgroundColor = LodyAccent.color
    editConfig.baseForegroundColor = LodyAccent.foregroundColor
    editConfig.contentInsets = .init(top: 12, leading: 20, bottom: 12, trailing: 20)
    editButton.configuration = editConfig
    editButton.accessibilityIdentifier = "queue-details-edit"
    editButton.isEnabled = !editDisabled
    editButton.addAction(UIAction { [weak self] _ in
      guard let self else { return }
      let callback = self.onEdit
      self.dismiss(animated: true) { callback() }
    }, for: .touchUpInside)

    for subview in [header, scroll, content, editButton] {
      subview.translatesAutoresizingMaskIntoConstraints = false
    }
    view.addSubview(header)
    view.addSubview(scroll)
    scroll.addSubview(content)
    view.addSubview(editButton)

    NSLayoutConstraint.activate([
      header.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 12),
      header.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
      header.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -10),
      scroll.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 8),
      scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      scroll.bottomAnchor.constraint(equalTo: editButton.topAnchor, constant: -12),
      content.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 4),
      content.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -8),
      content.leadingAnchor.constraint(equalTo: scroll.frameLayoutGuide.leadingAnchor, constant: 20),
      content.trailingAnchor.constraint(equalTo: scroll.frameLayoutGuide.trailingAnchor, constant: -20),
      editButton.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
      editButton.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -20),
      editButton.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -16),
      editButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
    ])
  }

  private func formattedQueuedTime(_ iso: String?) -> String? {
    guard let iso, !iso.isEmpty else { return nil }
    let parser = ISO8601DateFormatter()
    parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    let date = parser.date(from: iso) ?? ISO8601DateFormatter().date(from: iso)
    guard let date else { return nil }
    let formatter = DateFormatter()
    formatter.dateStyle = .medium
    formatter.timeStyle = .short
    return formatter.string(from: date)
  }
}
#endif
