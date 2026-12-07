import LodyDesignSystem
import UIKit

/// Draws 1px vertical hierarchy guide lines for an outline row (spec 1A + 6.2A parent highlight).
@MainActor
final class TodayOutlineGuidesView: UIView {
  var depth: Int = 0 { didSet { if depth != oldValue { setNeedsDisplay() } } }
  var highlightedDepth: Int? { didSet { if highlightedDepth != oldValue { setNeedsDisplay() } } }

  override init(frame: CGRect) {
    super.init(frame: frame)
    backgroundColor = .clear
    isOpaque = false
    isUserInteractionEnabled = false
    contentMode = .redraw
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func draw(_ rect: CGRect) {
    guard depth > 0, let ctx = UIGraphicsGetCurrentContext() else { return }
    let scale = traitCollection.displayScale > 0 ? traitCollection.displayScale : UIScreen.main.scale
    let pixel = 1.0 / scale
    let positions = TodayIndentMetrics.guidePositions(forDepth: depth)
    for (level, x) in positions.enumerated() {
      let highlighted = highlightedDepth == level
      let color: UIColor = highlighted ? TodayPalette.accent : TodayPalette.separator
      ctx.setFillColor(color.resolvedColor(with: traitCollection).cgColor)
      let lineWidth = highlighted ? 1.5 : pixel
      ctx.fill(CGRect(x: x - lineWidth * 0.5, y: 0, width: lineWidth, height: bounds.height))
    }
  }
}

/// 120Hz UIKit outline row cell with compact visual spacing (`r = 16 + depth * 18`) and invisible expanded hit targets.
@MainActor
final class TodayRowCell: UICollectionViewCell {
  static let reuseId = "TodayRowCell"

  private let guidesView = TodayOutlineGuidesView()
  private let selectionBackdrop = UIView()
  private let leadingButton = UIButton(type: .custom)
  private let treeIconView = UIImageView()
  private let todoButton = UIButton(type: .custom)
  private let todoIconView = UIImageView()
  private let staticTextView = TodayBrowseTextView()
  private let editorContainer = UIView()

  private var leadingHitLeadingConstraint: NSLayoutConstraint!
  private var leadingHitWidthConstraint: NSLayoutConstraint!
  private var treeIconCenterXConstraint: NSLayoutConstraint!
  private var todoHitLeadingConstraint: NSLayoutConstraint!
  private var textLeadingConstraint: NSLayoutConstraint!

  private var currentRow: TodayNodeRow?
  private var currentDate: String = ""
  private var isEditingRow = false

  var onTapLeading: (() -> Void)?
  var onTapTodo: (() -> Void)?
  var onTapBrowseText: ((_ characterOffset: Int) -> Void)?
  var onTapBrowseSessionMention: ((_ sessionId: String, _ sourceView: UIView, _ sourceRect: CGRect) -> Void)?
  var onTapBrowseMemberMention: ((_ userId: String) -> Void)?

  override init(frame: CGRect) {
    super.init(frame: frame)
    backgroundColor = .clear
    contentView.backgroundColor = .clear
    clipsToBounds = false
    contentView.clipsToBounds = false

    selectionBackdrop.backgroundColor = TodayPalette.blockSelectionFill
    selectionBackdrop.layer.cornerRadius = 8
    selectionBackdrop.layer.cornerCurve = .continuous
    selectionBackdrop.isHidden = true
    selectionBackdrop.isUserInteractionEnabled = false
    selectionBackdrop.translatesAutoresizingMaskIntoConstraints = false
    contentView.addSubview(selectionBackdrop)

    guidesView.translatesAutoresizingMaskIntoConstraints = false
    contentView.addSubview(guidesView)

    leadingButton.translatesAutoresizingMaskIntoConstraints = false
    leadingButton.addAction(UIAction { [weak self] _ in self?.onTapLeading?() }, for: .touchUpInside)
    contentView.addSubview(leadingButton)

    treeIconView.contentMode = .center
    treeIconView.isUserInteractionEnabled = false
    treeIconView.translatesAutoresizingMaskIntoConstraints = false
    leadingButton.addSubview(treeIconView)

    todoButton.translatesAutoresizingMaskIntoConstraints = false
    todoButton.isHidden = true
    todoButton.addAction(UIAction { [weak self] _ in self?.onTapTodo?() }, for: .touchUpInside)
    contentView.addSubview(todoButton)

    todoIconView.contentMode = .center
    todoIconView.isUserInteractionEnabled = false
    todoIconView.translatesAutoresizingMaskIntoConstraints = false
    todoButton.addSubview(todoIconView)

    staticTextView.translatesAutoresizingMaskIntoConstraints = false
    staticTextView.onTapCharacter = { [weak self] offset in self?.onTapBrowseText?(offset) }
    staticTextView.onTapMention = { [weak self] kind, id, rect in
      guard let self else { return }
      if kind == "session" {
        self.onTapBrowseSessionMention?(id, self.staticTextView, rect)
      } else if kind == "member" {
        self.onTapBrowseMemberMention?(id)
      }
    }
    contentView.addSubview(staticTextView)

    editorContainer.backgroundColor = .clear
    editorContainer.isHidden = true
    editorContainer.translatesAutoresizingMaskIntoConstraints = false
    contentView.addSubview(editorContainer)

    let initialTreeHit = TodayIndentMetrics.treeHitRange(forDepth: 0)
    let initialTodoHit = TodayIndentMetrics.todoHitRange(forDepth: 0)
    leadingHitLeadingConstraint = leadingButton.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: initialTreeHit.minX)
    leadingHitWidthConstraint = leadingButton.widthAnchor.constraint(equalToConstant: initialTreeHit.width)
    treeIconCenterXConstraint = treeIconView.centerXAnchor.constraint(equalTo: contentView.leadingAnchor, constant: TodayIndentMetrics.treeCenterX(forDepth: 0))
    todoHitLeadingConstraint = todoButton.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: initialTodoHit.minX)
    textLeadingConstraint = staticTextView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: TodayIndentMetrics.textLeadingX(forDepth: 0, hasTodo: false))

    NSLayoutConstraint.activate([
      selectionBackdrop.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 1),
      selectionBackdrop.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -1),
      selectionBackdrop.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 8),
      selectionBackdrop.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -8),

      guidesView.topAnchor.constraint(equalTo: contentView.topAnchor),
      guidesView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
      guidesView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
      guidesView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),

      leadingHitLeadingConstraint,
      leadingHitWidthConstraint,
      leadingButton.centerYAnchor.constraint(equalTo: contentView.topAnchor, constant: TodayIndentMetrics.markerCenterY),
      leadingButton.heightAnchor.constraint(equalToConstant: TodayIndentMetrics.hitSlotHeight),

      treeIconCenterXConstraint,
      treeIconView.centerYAnchor.constraint(equalTo: leadingButton.centerYAnchor),
      treeIconView.widthAnchor.constraint(equalToConstant: 18),
      treeIconView.heightAnchor.constraint(equalToConstant: 18),

      todoHitLeadingConstraint,
      todoButton.centerYAnchor.constraint(equalTo: leadingButton.centerYAnchor),
      todoButton.widthAnchor.constraint(equalToConstant: initialTodoHit.width),
      todoButton.heightAnchor.constraint(equalToConstant: TodayIndentMetrics.hitSlotHeight),

      todoIconView.leadingAnchor.constraint(equalTo: todoButton.leadingAnchor, constant: 4),
      todoIconView.centerYAnchor.constraint(equalTo: todoButton.centerYAnchor),
      todoIconView.widthAnchor.constraint(equalToConstant: TodayIndentMetrics.todoVisualSize),
      todoIconView.heightAnchor.constraint(equalToConstant: TodayIndentMetrics.todoVisualSize),

      textLeadingConstraint,
      staticTextView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -TodayIndentMetrics.trailingPadding),
      staticTextView.topAnchor.constraint(equalTo: contentView.topAnchor, constant: TodayIndentMetrics.rowVerticalPadding),
      staticTextView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -TodayIndentMetrics.rowVerticalPadding),

      editorContainer.leadingAnchor.constraint(equalTo: staticTextView.leadingAnchor),
      editorContainer.trailingAnchor.constraint(equalTo: staticTextView.trailingAnchor),
      editorContainer.topAnchor.constraint(equalTo: staticTextView.topAnchor),
      editorContainer.bottomAnchor.constraint(equalTo: staticTextView.bottomAnchor),
    ])
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func prepareForReuse() {
    super.prepareForReuse()
    detachEditor()
    onTapLeading = nil
    onTapTodo = nil
    onTapBrowseText = nil
    onTapBrowseSessionMention = nil
    onTapBrowseMemberMention = nil
  }

  func configure(
    date: String,
    row: TodayNodeRow,
    source: SessionSource,
    sessionSnapshot: TodaySessionSnapshot? = nil,
    memberName: (String) -> String?,
    isEditing: Bool,
    isBlockSelected: Bool,
    isMultiSelecting: Bool,
    highlightedGuideDepth: Int?,
    availableWidth: CGFloat,
    activeEditor: TodayActiveEditorView?
  ) {
    currentDate = date
    currentRow = row
    isEditingRow = isEditing

    let hasTodo = row.todo != nil
    let treeHit = TodayIndentMetrics.treeHitRange(forDepth: row.depth)
    let todoHit = TodayIndentMetrics.todoHitRange(forDepth: row.depth)
    leadingHitLeadingConstraint.constant = treeHit.minX
    leadingHitWidthConstraint.constant = treeHit.width
    treeIconCenterXConstraint.constant = TodayIndentMetrics.treeCenterX(forDepth: row.depth)
    todoHitLeadingConstraint.constant = todoHit.minX
    textLeadingConstraint.constant = TodayIndentMetrics.textLeadingX(forDepth: row.depth, hasTodo: hasTodo)
    guidesView.depth = row.depth
    guidesView.highlightedDepth = highlightedGuideDepth
    selectionBackdrop.isHidden = !isBlockSelected

    configureTreeSlot(row: row, isEditing: isEditing, isBlockSelected: isBlockSelected, isMultiSelecting: isMultiSelecting)
    configureTodoSlot(row: row)

    let textWidth = Self.textWidth(forCellWidth: availableWidth, depth: row.depth, hasTodo: hasTodo)
    if isEditing, let activeEditor {
      staticTextView.isHidden = true
      editorContainer.isHidden = false
      if activeEditor.superview !== editorContainer {
        activeEditor.removeFromSuperview()
        activeEditor.translatesAutoresizingMaskIntoConstraints = false
        editorContainer.addSubview(activeEditor)
        NSLayoutConstraint.activate([
          activeEditor.topAnchor.constraint(equalTo: editorContainer.topAnchor),
          activeEditor.bottomAnchor.constraint(equalTo: editorContainer.bottomAnchor),
          activeEditor.leadingAnchor.constraint(equalTo: editorContainer.leadingAnchor),
          activeEditor.trailingAnchor.constraint(equalTo: editorContainer.trailingAnchor),
        ])
      }
      activeEditor.syncExternalRow(row, maxWidth: textWidth)
    } else {
      detachEditor()
      staticTextView.isHidden = false
      editorContainer.isHidden = true
      let rendered = TodayRowRenderer.render(
        for: row,
        source: source,
        sessionSnapshot: sessionSnapshot,
        memberName: memberName,
        maxCapsuleWidth: textWidth,
        traits: traitCollection
      )
      staticTextView.apply(rendered: rendered)
      staticTextView.accessibilityIdentifier = "today-row-text-\(row.id)"
    }
    accessibilityIdentifier = "today-row-\(row.id)"
  }

  func detachEditor() {
    for subview in editorContainer.subviews {
      subview.removeFromSuperview()
    }
  }

  static func textWidth(forCellWidth cellWidth: CGFloat, depth: Int, hasTodo: Bool) -> CGFloat {
    let leading = TodayIndentMetrics.textLeadingX(forDepth: depth, hasTodo: hasTodo)
    return max(80, cellWidth - leading - TodayIndentMetrics.trailingPadding)
  }

  static func measureHeight(
    row: TodayNodeRow,
    cellWidth: CGFloat,
    source: SessionSource,
    sessionSnapshot: TodaySessionSnapshot? = nil,
    memberName: (String) -> String?,
    traits: UITraitCollection
  ) -> CGFloat {
    let width = textWidth(forCellWidth: cellWidth, depth: row.depth, hasTodo: row.todo != nil)
    if row.text.isEmpty {
      return TodayIndentMetrics.singleLineRowHeight
    }
    let attributed = TodayRowRenderer.attributedText(
      for: row,
      source: source,
      sessionSnapshot: sessionSnapshot,
      memberName: memberName,
      maxCapsuleWidth: width,
      traits: traits,
      includeImages: false
    )
    let bounds = attributed.boundingRect(
      with: CGSize(width: width, height: .greatestFiniteMagnitude),
      options: [.usesLineFragmentOrigin, .usesFontLeading],
      context: nil
    )
    // 5pt cell top + 3pt textContainerInset top + 3pt textContainerInset bottom + 5pt cell bottom = 16pt.
    return max(TodayIndentMetrics.singleLineRowHeight, ceil(bounds.height) + 16)
  }

  /// Column 1: tree structure slot (`6x6pt` dot for leaves; `14pt` linear chevron replacing dot in place for parents).
  private func configureTreeSlot(row: TodayNodeRow, isEditing: Bool, isBlockSelected: Bool, isMultiSelecting: Bool) {
    leadingButton.accessibilityIdentifier = "today-row-lead-\(row.id)"

    if isMultiSelecting {
      let symbol = isBlockSelected ? "checkmark.circle.fill" : "circle"
      let config = UIImage.SymbolConfiguration(pointSize: 17, weight: .regular)
      treeIconView.image = UIImage(systemName: symbol, withConfiguration: config)
      treeIconView.tintColor = isBlockSelected ? TodayPalette.accent : TodayPalette.tertiaryLabel
      treeIconView.alpha = 1
      leadingButton.accessibilityLabel = String(localized: "today.action.multiSelect", bundle: .lody)
      return
    }

    if row.hasChildren {
      treeIconView.image = makeChevronImage(collapsed: row.collapsed)
      treeIconView.tintColor = TodayPalette.secondaryLabel
      treeIconView.alpha = 1
      leadingButton.accessibilityLabel = String(localized: row.collapsed ? "today.action.expand" : "today.action.collapse", bundle: .lody)
      return
    }

    // Empty non-todo leaf hides bullet unless editing or selected.
    let hideDot = row.isEmptyLeaf && row.todo == nil && !isEditing && !isBlockSelected
    if hideDot {
      treeIconView.image = nil
      treeIconView.alpha = 0.01
      leadingButton.accessibilityLabel = String(localized: "today.action.focusNode", bundle: .lody)
      return
    }

    treeIconView.image = makeBulletImage()
    treeIconView.tintColor = TodayPalette.secondaryLabel
    treeIconView.alpha = 1
    leadingButton.accessibilityLabel = String(localized: "today.action.focusNode", bundle: .lody)
  }

  /// Column 2: independent 18x18pt todo checkbox (`r + 20 .. r + 38`) inside `[r + 16, r + 46]` hit area.
  private func configureTodoSlot(row: TodayNodeRow) {
    guard let todo = row.todo else {
      todoButton.isHidden = true
      todoIconView.image = nil
      todoButton.accessibilityIdentifier = nil
      return
    }
    todoButton.isHidden = false
    todoIconView.image = makeCheckboxImage(done: todo == .done)
    todoButton.accessibilityIdentifier = "today-row-todo-\(row.id)"
    todoButton.accessibilityLabel = String(localized: todo == .done ? "today.todo.done" : "today.todo.open", bundle: .lody)
  }

  private static let iconCache: NSCache<NSString, UIImage> = {
    let cache = NSCache<NSString, UIImage>()
    cache.countLimit = 32
    return cache
  }()

  /// Web-matched 18x18pt rounded checkbox (`cornerRadius: 5`):
  /// unchecked = `1.5pt` `tertiaryLabel` stroke; checked = soft `checkboxDoneFill` + thin `secondaryLabel` checkmark.
  private func makeCheckboxImage(done: Bool) -> UIImage {
    let scale = traitCollection.displayScale > 0 ? traitCollection.displayScale : UIScreen.main.scale
    let key = "cb:\(done ? 1 : 0):\(Int(scale)):\(traitCollection.userInterfaceStyle.rawValue)" as NSString
    if let cached = Self.iconCache.object(forKey: key) { return cached }
    let side = TodayIndentMetrics.todoVisualSize
    let size = CGSize(width: side, height: side)
    let format = UIGraphicsImageRendererFormat()
    format.scale = scale
    let image = UIGraphicsImageRenderer(size: size, format: format).image { _ in
      traitCollection.performAsCurrent {
        if done {
          let rect = CGRect(x: 0.5, y: 0.5, width: side - 1, height: side - 1)
          let bg = UIBezierPath(roundedRect: rect, cornerRadius: 5)
          TodayPalette.checkboxDoneFill.setFill()
          bg.fill()

          let check = UIBezierPath()
          check.move(to: CGPoint(x: 5.0, y: 9.2))
          check.addLine(to: CGPoint(x: 7.8, y: 12.1))
          check.addLine(to: CGPoint(x: 13.1, y: 6.2))
          check.lineWidth = 1.65
          check.lineCapStyle = .round
          check.lineJoinStyle = .round
          TodayPalette.secondaryLabel.setStroke()
          check.stroke()
        } else {
          let rect = CGRect(x: 0.75, y: 0.75, width: side - 1.5, height: side - 1.5)
          let box = UIBezierPath(roundedRect: rect, cornerRadius: 5)
          box.lineWidth = 1.5
          TodayPalette.tertiaryLabel.setStroke()
          box.stroke()
        }
      }
    }.withRenderingMode(.alwaysOriginal)
    Self.iconCache.setObject(image, forKey: key)
    return image
  }

  /// Linear disclosure chevron (`chevron.right` / `chevron.down`) centered inside a `14x14pt` box so the 1px vertical guide bisects it at `r + 7`.
  private func makeChevronImage(collapsed: Bool) -> UIImage {
    let scale = traitCollection.displayScale > 0 ? traitCollection.displayScale : UIScreen.main.scale
    let key = "ch:\(collapsed ? 1 : 0):\(Int(scale)):\(traitCollection.userInterfaceStyle.rawValue)" as NSString
    if let cached = Self.iconCache.object(forKey: key) { return cached }
    let box = TodayIndentMetrics.treeVisualSize
    let size = CGSize(width: box, height: box)
    let format = UIGraphicsImageRendererFormat()
    format.scale = scale
    let image = UIGraphicsImageRenderer(size: size, format: format).image { _ in
      traitCollection.performAsCurrent {
        let name = collapsed ? "chevron.right" : "chevron.down"
        let config = UIImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
        if let sym = UIImage(systemName: name, withConfiguration: config)?.withTintColor(TodayPalette.secondaryLabel, renderingMode: .alwaysOriginal) {
          let drawSize = sym.size
          let origin = CGPoint(x: (box - drawSize.width) * 0.5, y: (box - drawSize.height) * 0.5)
          sym.draw(in: CGRect(origin: origin, size: drawSize))
        }
      }
    }.withRenderingMode(.alwaysOriginal)
    Self.iconCache.setObject(image, forKey: key)
    return image
  }

  /// `6x6pt` filled bullet centered inside a `14x14pt` box (`r + 4 .. r + 10`, center at `r + 7`).
  private func makeBulletImage() -> UIImage {
    let scale = traitCollection.displayScale > 0 ? traitCollection.displayScale : UIScreen.main.scale
    let key = "bu:\(Int(scale)):\(traitCollection.userInterfaceStyle.rawValue)" as NSString
    if let cached = Self.iconCache.object(forKey: key) { return cached }
    let box = TodayIndentMetrics.treeVisualSize
    let dot = TodayIndentMetrics.treeBulletSize
    let size = CGSize(width: box, height: box)
    let format = UIGraphicsImageRendererFormat()
    format.scale = scale
    let image = UIGraphicsImageRenderer(size: size, format: format).image { _ in
      traitCollection.performAsCurrent {
        TodayPalette.secondaryLabel.setFill()
        let inset = (box - dot) * 0.5
        UIBezierPath(ovalIn: CGRect(x: inset, y: inset, width: dot, height: dot)).fill()
      }
    }.withRenderingMode(.alwaysOriginal)
    Self.iconCache.setObject(image, forKey: key)
    return image
  }
}

/// Pure TextKit 2 non-editable text view for browse-mode rendering, multi-line inline highlights, and exact hit testing.
@MainActor
final class TodayBrowseTextView: UITextView {
  private let mentionBackdrop = TodayMentionBackdropView()
  private var renderedText: TodayRenderedText = .empty

  var onTapCharacter: ((Int) -> Void)?
  var onTapMention: ((_ kind: String, _ id: String, _ rect: CGRect) -> Void)?

  init() {
    super.init(frame: .zero, textContainer: nil)
    backgroundColor = .clear
    isEditable = false
    isSelectable = false
    isScrollEnabled = false
    textContainerInset = UIEdgeInsets(top: 3, left: 0, bottom: 3, right: 0)
    textContainer.lineFragmentPadding = 0
    insertSubview(mentionBackdrop, at: 0)
    let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
    addGestureRecognizer(tap)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  func apply(rendered: TodayRenderedText) {
    renderedText = rendered
    attributedText = rendered.attributed
    setNeedsLayout()
    if bounds.width > 0 {
      refreshMentionBackdrop()
    }
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    mentionBackdrop.frame = bounds
    if mentionBackdrop.superview === self, subviews.first !== mentionBackdrop {
      sendSubviewToBack(mentionBackdrop)
    }
    if bounds.width > 0 {
      refreshMentionBackdrop()
    }
  }

  private func refreshMentionBackdrop() {
    if renderedText.spans.isEmpty, mentionBackdrop.segments.isEmpty {
      return
    }
    mentionBackdrop.update(for: self, spans: renderedText.spans)
  }

  @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
    let point = gesture.location(in: self)
    let attr = attributedText ?? NSAttributedString()
    guard attr.length > 0 else {
      onTapCharacter?(0)
      return
    }
    // Check multi-line flowing mention hit rects first (covers every wrapped line of @Session / @Member).
    if let (span, rect) = TodayMentionHitTest.hitSpan(in: self, spans: renderedText.spans, at: point),
       !span.kind.isEmpty, !span.id.isEmpty {
      onTapMention?(span.kind, span.id, rect)
      return
    }
    guard let position = closestPosition(to: point) else {
      onTapCharacter?(renderedText.modelOffset(forDisplayOffset: attr.length, snapInsideToEnd: true))
      return
    }
    let rawOffset = self.offset(from: beginningOfDocument, to: position)
    let modelOffset = renderedText.modelOffset(forDisplayOffset: min(max(rawOffset, 0), attr.length), snapInsideToEnd: true)
    onTapCharacter?(modelOffset)
  }
}

/// Day section heading cell; tapping focuses that single day (spec: Focus view).
@MainActor
final class TodayDayHeaderCell: UICollectionViewCell {
  static let reuseId = "TodayDayHeaderCell"

  private let titleLabel = UILabel()
  private let subtitleLabel = UILabel()
  private let syncDot = UIView()
  private let chevron = UIImageView()
  var onTapDay: (() -> Void)?

  override init(frame: CGRect) {
    super.init(frame: frame)
    backgroundColor = .clear
    contentView.backgroundColor = .clear

    titleLabel.font = .dynamic(of: 22, weight: .bold)
    titleLabel.textColor = TodayPalette.label
    subtitleLabel.font = .dynamic(of: 13)
    subtitleLabel.textColor = TodayPalette.secondaryLabel
    syncDot.layer.cornerRadius = 3
    syncDot.isHidden = true
    syncDot.translatesAutoresizingMaskIntoConstraints = false
    chevron.image = UIImage(systemName: "chevron.right", withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .semibold))
    chevron.tintColor = TodayPalette.tertiaryLabel

    let topRow = UIStackView(arrangedSubviews: [titleLabel, syncDot, UIView(), chevron])
    topRow.axis = .horizontal
    topRow.alignment = .center
    topRow.spacing = 8

    let stack = UIStackView(arrangedSubviews: [topRow, subtitleLabel])
    stack.axis = .vertical
    stack.spacing = 2
    stack.translatesAutoresizingMaskIntoConstraints = false
    contentView.addSubview(stack)

    NSLayoutConstraint.activate([
      syncDot.widthAnchor.constraint(equalToConstant: 6),
      syncDot.heightAnchor.constraint(equalToConstant: 6),
      stack.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: TodayIndentMetrics.horizontalPadding),
      stack.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -TodayIndentMetrics.horizontalPadding),
      stack.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 20),
      stack.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -6),
    ])

    let tap = UITapGestureRecognizer(target: self, action: #selector(tapped))
    contentView.addGestureRecognizer(tap)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  func configure(date: String, syncState: TodaySyncStatus) {
    let heading = TodayDateHelper.displayTitle(for: date)
    let full = TodayDateHelper.displaySubtitle(for: date)
    titleLabel.text = heading
    subtitleLabel.text = heading == full ? date : full
    switch syncState {
    case .live, .idle:
      syncDot.isHidden = true
    case .syncing:
      syncDot.isHidden = false
      syncDot.backgroundColor = TodayPalette.accent.withAlphaComponent(0.50)
    case .offline:
      syncDot.isHidden = false
      syncDot.backgroundColor = UIColor.systemOrange.withAlphaComponent(0.75)
    }
    accessibilityIdentifier = "today-day-header-\(date)"
  }

  @objc private func tapped() { onTapDay?() }
}

/// Tappable empty area at the end of Today (or empty subtree) to append a new line (spec 3B).
@MainActor
final class TodayAppendAreaCell: UICollectionViewCell {
  static let reuseId = "TodayAppendAreaCell"

  private let iconView = UIImageView()
  private let label = UILabel()
  var onTapAppend: (() -> Void)?

  override init(frame: CGRect) {
    super.init(frame: frame)
    backgroundColor = .clear
    contentView.backgroundColor = .clear

    iconView.image = UIImage(systemName: "plus", withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .medium))
    iconView.tintColor = TodayPalette.tertiaryLabel
    iconView.contentMode = .center
    iconView.translatesAutoresizingMaskIntoConstraints = false
    label.font = .dynamic(of: 15)
    label.textColor = TodayPalette.tertiaryLabel

    let row = UIStackView(arrangedSubviews: [iconView, label, UIView()])
    row.axis = .horizontal
    row.alignment = .center
    row.spacing = 6
    row.translatesAutoresizingMaskIntoConstraints = false
    contentView.addSubview(row)

    NSLayoutConstraint.activate([
      iconView.widthAnchor.constraint(equalToConstant: TodayIndentMetrics.treeVisualSize),
      row.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: TodayIndentMetrics.horizontalPadding),
      row.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -TodayIndentMetrics.horizontalPadding),
      row.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 10),
      row.bottomAnchor.constraint(lessThanOrEqualTo: contentView.bottomAnchor, constant: -10),
    ])

    let tap = UITapGestureRecognizer(target: self, action: #selector(tapped))
    contentView.addGestureRecognizer(tap)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  func configure(placeholder: String, identifier: String) {
    label.text = placeholder
    accessibilityIdentifier = identifier
    isAccessibilityElement = true
    accessibilityLabel = placeholder
    accessibilityTraits = .button
  }

  @objc private func tapped() { onTapAppend?() }
}
