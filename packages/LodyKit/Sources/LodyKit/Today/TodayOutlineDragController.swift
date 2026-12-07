import LodyDesignSystem
import UIKit

/// Browse-mode long-press disambiguation & drag-to-reorder controller (locked spec 6.2A).
/// Hold ~300ms + haptic -> release within 8pt opens Node Menu; move > 8pt enters drag reorder.
@MainActor
final class TodayOutlineDragController: NSObject, UIGestureRecognizerDelegate {
  struct DragRowDescriptor {
    let date: String
    let row: TodayNodeRow
    let indexPath: IndexPath
  }

  struct DropPlan: Equatable {
    let date: String
    let parentId: String?
    let index: Int
    let visualDepth: Int
    let insertionY: CGFloat
    let highlightedParentDepth: Int?
  }

  private weak var collectionView: UICollectionView?
  private weak var containerView: UIView?
  private lazy var longPress: UILongPressGestureRecognizer = {
    let gr = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
    gr.minimumPressDuration = 0.30
    gr.allowableMovement = 2000
    gr.delegate = self
    return gr
  }()

  private let liftHaptic = UIImpactFeedbackGenerator(style: .medium)
  private let tickHaptic = UIImpactFeedbackGenerator(style: .light)

  private var activeDescriptor: DragRowDescriptor?
  private var startPointInContainer: CGPoint = .zero
  private var dragging = false
  private weak var dragTitle: UILabel?
  private var nodeTitle: String?
  private var floatingCard: UIView?
  private var insertionLine: UIView?
  private var currentPlan: DropPlan?
  private var expandHover: Task<Void, Never>?

  var isEditingActive: () -> Bool = { false }
  var descriptorAt: (IndexPath) -> DragRowDescriptor? = { _ in nil }
  var dateAtPoint: (CGPoint) -> String? = { _ in nil }
  var visibleRowsForDate: (String) -> [TodayNodeRow] = { _ in [] }
  var frameForRow: (_ date: String, _ nodeId: String) -> CGRect? = { _, _ in nil }
  var selectedBlockIds: () -> [String] = { [] }

  var onOpenNodeMenu: ((_ descriptor: DragRowDescriptor, _ sourceView: UIView) -> Void)?
  var onDragStateChanged: ((_ sourceDate: String?, _ targetDate: String?, _ highlightedDepth: Int?) -> Void)?
  var onHoverFoldedParent: ((_ date: String, _ nodeId: String) -> Void)?
  var onCommitMove: ((_ sourceDate: String, _ targetDate: String, _ ids: [String], _ parentId: String?, _ index: Int) -> Void)?

  func attach(to collectionView: UICollectionView, container: UIView) {
    self.collectionView = collectionView
    self.containerView = container
    collectionView.addGestureRecognizer(longPress)
  }

  func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
    guard !isEditingActive(), let collectionView else { return false }
    let point = gestureRecognizer.location(in: collectionView)
    guard let indexPath = collectionView.indexPathForItem(at: point),
          descriptorAt(indexPath) != nil else { return false }
    return true
  }

  @objc private func handleLongPress(_ gesture: UILongPressGestureRecognizer) {
    guard let collectionView, let containerView else { return }
    let locationInContainer = gesture.location(in: containerView)
    let locationInCollection = gesture.location(in: collectionView)

    switch gesture.state {
    case .began:
      guard let indexPath = collectionView.indexPathForItem(at: locationInCollection),
            let descriptor = descriptorAt(indexPath) else { return }
      activeDescriptor = descriptor
      startPointInContainer = locationInContainer
      dragging = false
      currentPlan = nil
      liftHaptic.impactOccurred()

    case .changed:
      guard let descriptor = activeDescriptor else { return }
      let dx = locationInContainer.x - startPointInContainer.x
      let dy = locationInContainer.y - startPointInContainer.y
      if !dragging {
        guard hypot(dx, dy) > 8 else { return }
        dragging = true
        beginDragVisual(descriptor: descriptor, at: locationInContainer, in: containerView)
        onDragStateChanged?(descriptor.date, descriptor.date, nil)
      }
      updateFloatingCard(at: locationInContainer)
      updateDropTarget(descriptor: descriptor, atCollectionPoint: locationInCollection, containerPoint: locationInContainer)

    case .ended:
      guard let descriptor = activeDescriptor else { return }
      if !dragging {
        let sourceCell = collectionView.cellForItem(at: descriptor.indexPath) ?? collectionView
        cleanupDrag()
        onOpenNodeMenu?(descriptor, sourceCell)
        return
      }
      updateDropTarget(descriptor: descriptor, atCollectionPoint: locationInCollection, containerPoint: locationInContainer)
      let plan = currentPlan
      let movingIds = movingNodeIds(for: descriptor)
      if let plan {
        onCommitMove?(descriptor.date, plan.date, movingIds, plan.parentId, plan.index)
        cleanupDrag()
      } else {
        let card = floatingCard
        floatingCard = nil
        let center = card.map { cardCenter(at: startPointInContainer, size: $0.bounds.size, in: containerView) }
        cleanupDrag()
        UIView.animate(withDuration: UIAccessibility.isReduceMotionEnabled ? 0 : 0.15) {
          if let center { card?.center = center }
          card?.alpha = 0
        } completion: { _ in card?.removeFromSuperview() }
      }

    case .cancelled, .failed:
      cleanupDrag()

    default:
      break
    }
  }

  private func movingNodeIds(for descriptor: DragRowDescriptor) -> [String] {
    let selected = selectedBlockIds()
    if selected.contains(descriptor.row.id) {
      return selected
    }
    return [descriptor.row.id]
  }

  private func beginDragVisual(descriptor: DragRowDescriptor, at point: CGPoint, in container: UIView) {
    container.endEditing(true)
    let movingIds = movingNodeIds(for: descriptor)
    let extraCount = movingIds.count > 1 ? movingIds.count - 1 : descriptor.row.descendantCount

    let card = UIView()
    card.backgroundColor = TodayPalette.elevatedSurface
    card.layer.cornerRadius = 12
    card.layer.cornerCurve = .continuous
    card.layer.shadowColor = UIColor.black.cgColor
    card.layer.shadowOpacity = 0.16
    card.layer.shadowRadius = 12
    card.layer.shadowOffset = CGSize(width: 0, height: 6)
    card.layer.borderWidth = 1 / UIScreen.main.scale
    card.layer.borderColor = TodayPalette.separator.resolvedColor(with: container.traitCollection).cgColor
    card.isUserInteractionEnabled = false
    card.isAccessibilityElement = true
    card.accessibilityIdentifier = "today-drag-card"

    let label = UILabel()
    let rawTitle = descriptor.row.text.replacingOccurrences(of: "\u{FFFC}", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
    label.text = rawTitle.isEmpty ? String(localized: "today.node.untitled", bundle: .lody) : rawTitle
    card.accessibilityLabel = label.text
    nodeTitle = label.text
    dragTitle = label
    label.font = .dynamic(of: 15, weight: .medium)
    label.textColor = TodayPalette.label
    label.numberOfLines = 1
    label.lineBreakMode = .byTruncatingTail

    let stack = UIStackView(arrangedSubviews: [label])
    stack.axis = .horizontal
    stack.alignment = .center
    stack.spacing = 8
    stack.translatesAutoresizingMaskIntoConstraints = false
    card.addSubview(stack)

    if extraCount > 0 {
      let badge = UILabel()
      badge.text = "+\(extraCount)"
      badge.font = .monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
      badge.textColor = TodayPalette.onAccent
      badge.backgroundColor = TodayPalette.accent
      badge.textAlignment = .center
      badge.layer.cornerRadius = 9
      badge.clipsToBounds = true
      badge.translatesAutoresizingMaskIntoConstraints = false
      NSLayoutConstraint.activate([
        badge.widthAnchor.constraint(greaterThanOrEqualToConstant: 26),
        badge.heightAnchor.constraint(equalToConstant: 18),
      ])
      stack.addArrangedSubview(badge)
    }

    NSLayoutConstraint.activate([
      stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 12),
      stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -12),
      stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 10),
      stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -10),
    ])

    let cardWidth = min(260, container.safeAreaLayoutGuide.layoutFrame.width - 24)
    card.frame = CGRect(x: 0, y: 0, width: cardWidth, height: 42)
    container.addSubview(card)
    floatingCard = card
    updateFloatingCard(at: point)

    let line = UIView()
    line.backgroundColor = TodayPalette.accent
    line.layer.cornerRadius = 1.5
    line.isUserInteractionEnabled = false
    line.isHidden = true
    collectionView?.addSubview(line)
    insertionLine = line
  }

  /// Offsets floating card upward ~28pt so the user's finger doesn't occlude left indent guides (spec 6.2A).
  private func updateFloatingCard(at point: CGPoint) {
    guard let floatingCard, let containerView else { return }
    floatingCard.center = cardCenter(at: point, size: floatingCard.bounds.size, in: containerView)
  }

  private func cardCenter(at point: CGPoint, size: CGSize, in container: UIView) -> CGPoint {
    let viewport = container.safeAreaLayoutGuide.layoutFrame.insetBy(dx: 12, dy: 8)
    return CGPoint(
      x: min(max(point.x, viewport.minX + size.width / 2), viewport.maxX - size.width / 2),
      y: min(max(point.y - 28, viewport.minY + size.height / 2), viewport.maxY - size.height / 2)
    )
  }

  private func updateDropTarget(
    descriptor: DragRowDescriptor,
    atCollectionPoint point: CGPoint,
    containerPoint: CGPoint
  ) {
    guard let collectionView else { return }
    let inViewport = collectionView.bounds.inset(by: collectionView.adjustedContentInset).contains(point)
    guard inViewport, let hoveredDate = dateAtPoint(point) else {
      dragTitle?.text = String(localized: "today.drag.crossDayDenied", bundle: .lody)
      insertionLine?.isHidden = true
      currentPlan = nil
      expandHover?.cancel()
      onDragStateChanged?(descriptor.date, nil, nil)
      return
    }
    dragTitle?.text = nodeTitle
    let rows = visibleRowsForDate(hoveredDate)
    let movingSet = hoveredDate == descriptor.date ? Set(movingNodeIds(for: descriptor)) : []
    // Filter out moving rows and their visible descendants.
    var candidateRows: [TodayNodeRow] = []
    var skippingDepth: Int?
    for row in rows {
      if let d = skippingDepth {
        if row.depth > d { continue }
        skippingDepth = nil
      }
      if movingSet.contains(row.id) {
        skippingDepth = row.depth
        continue
      }
      candidateRows.append(row)
    }

    guard !candidateRows.isEmpty || hoveredDate != descriptor.date else {
      insertionLine?.isHidden = true
      currentPlan = nil
      return
    }

    // Find insertion slot between visible candidate rows.
    var insertBeforeIdx = candidateRows.count
    var lineY = point.y
    for (idx, row) in candidateRows.enumerated() {
      guard let frame = frameForRow(hoveredDate, row.id) else { continue }
      if point.y < frame.midY {
        insertBeforeIdx = idx
        lineY = frame.minY
        break
      }
      lineY = frame.maxY
    }

    let previousRow: TodayNodeRow? = insertBeforeIdx > 0 ? candidateRows[insertBeforeIdx - 1] : nil
    let nextRow: TodayNodeRow? = insertBeforeIdx < candidateRows.count ? candidateRows[insertBeforeIdx] : nil
    let minDepth = nextRow?.depth ?? 0
    let maxDepth = previousRow.map { $0.depth + 1 } ?? 0
    let desiredDepth = TodayIndentMetrics.depth(forLeadingX: containerPoint.x, maxDepth: maxDepth)
    let targetDepth = min(max(desiredDepth, minDepth), maxDepth)

    // Compute (parentId, siblingIndex) for targetDepth at insertBeforeIdx.
    let parentId: String?
    if targetDepth == 0 {
      parentId = nil
    } else {
      var foundParent: String?
      for idx in stride(from: insertBeforeIdx - 1, through: 0, by: -1) {
        let candidate = candidateRows[idx]
        if candidate.depth == targetDepth - 1 {
          foundParent = candidate.id
          break
        }
      }
      parentId = foundParent
    }

    var siblingIndex = 0
    for idx in 0..<insertBeforeIdx {
      let row = candidateRows[idx]
      if row.parentId == parentId {
        siblingIndex += 1
      }
    }

    let highlightedParentDepth: Int? = targetDepth > 0 ? targetDepth - 1 : nil
    let nextPlan = DropPlan(
      date: hoveredDate,
      parentId: parentId,
      index: siblingIndex,
      visualDepth: targetDepth,
      insertionY: lineY,
      highlightedParentDepth: highlightedParentDepth
    )

    if nextPlan.date != currentPlan?.date || nextPlan.parentId != currentPlan?.parentId {
      expandHover?.cancel()
      if let parentId, rows.contains(where: { $0.id == parentId && $0.collapsed }) {
        expandHover = Task { @MainActor [weak self] in
          do { try await Task.sleep(for: .milliseconds(500)) }
          catch { return }
          self?.onHoverFoldedParent?(hoveredDate, parentId)
        }
      }
    }
    if nextPlan != currentPlan {
      tickHaptic.impactOccurred()
      currentPlan = nextPlan
      onDragStateChanged?(descriptor.date, hoveredDate, highlightedParentDepth)
    }

    let indentX = TodayIndentMetrics.horizontalPadding + TodayIndentMetrics.indent(forDepth: targetDepth)
    insertionLine?.isHidden = false
    insertionLine?.frame = CGRect(
      x: indentX,
      y: lineY - 1.5,
      width: max(40, collectionView.bounds.width - indentX - TodayIndentMetrics.horizontalPadding),
      height: 3
    )
  }

  private func cleanupDrag() {
    expandHover?.cancel()
    expandHover = nil
    let wasDragging = dragging
    activeDescriptor = nil
    dragging = false
    currentPlan = nil
    floatingCard?.removeFromSuperview()
    floatingCard = nil
    insertionLine?.removeFromSuperview()
    insertionLine = nil
    if wasDragging {
      onDragStateChanged?(nil, nil, nil)
    }
  }
}
