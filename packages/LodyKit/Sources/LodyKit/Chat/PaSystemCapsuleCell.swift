import UIKit

/// Centered system rows inside a Hebi8 PA conversation:
/// - `pa_wakeup`: Option A minimal single-line light-gray wakeup capsule (tappable for details).
/// - `pa_fold_divider`: dashed horizontal divider with tappable fold pill linking into the Context Node Tree.
final class PaSystemCapsuleCell: UICollectionViewCell {
  static let wakeupHeight: CGFloat = 38
  static let foldHeight: CGFloat = 44

  var onTap: (() -> Void)?

  private let leftRule = CAShapeLayer()
  private let rightRule = CAShapeLayer()
  private let pill = UIButton(type: .system)
  private var row: ChatRow?

  override init(frame: CGRect) {
    super.init(frame: frame)
    backgroundColor = .clear
    contentView.backgroundColor = .clear

    for rule in [leftRule, rightRule] {
      rule.fillColor = UIColor.clear.cgColor
      rule.lineWidth = 1
      rule.lineDashPattern = [4, 3]
      contentView.layer.addSublayer(rule)
    }

    pill.addAction(UIAction { [weak self] _ in self?.onTap?() }, for: .touchUpInside)
    contentView.addSubview(pill)

    lodyObserveTraitChanges([.userInterfaceStyle, .preferredContentSizeCategory]) { (cell: PaSystemCapsuleCell, _) in
      cell.applyStyle()
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  func configure(_ row: ChatRow) {
    self.row = row
    applyStyle()
    setNeedsLayout()
  }

  private func applyStyle() {
    guard let row else { return }
    let isFold = row.kind == "pa_fold_divider"
    leftRule.isHidden = !isFold
    rightRule.isHidden = !isFold
    let ruleColor = UIColor.separator.resolvedColor(with: traitCollection).cgColor
    leftRule.strokeColor = ruleColor
    rightRule.strokeColor = ruleColor

    var config = UIButton.Configuration.filled()
    config.cornerStyle = .capsule
    let font = UIFont.preferredFont(forTextStyle: .caption1, compatibleWith: traitCollection)
    var attributes = AttributeContainer()
    attributes.font = font
    attributes.foregroundColor = UIColor.secondaryLabel
    config.attributedTitle = AttributedString(row.text, attributes: attributes)
    config.titleLineBreakMode = .byTruncatingTail
    config.imagePadding = 5
    config.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(pointSize: max(11, font.pointSize - 1), weight: .medium)

    if isFold {
      config.baseBackgroundColor = UIColor.secondarySystemFill.withAlphaComponent(0.9)
      config.baseForegroundColor = .secondaryLabel
      config.image = UIImage(systemName: "arrow.triangle.2.circlepath")
      config.contentInsets = NSDirectionalEdgeInsets(top: 5, leading: 11, bottom: 5, trailing: 11)
      pill.accessibilityIdentifier = "pa-fold-divider:" + (row.paFoldMeta?.nodeId ?? row.id)
    } else {
      config.baseBackgroundColor = UIColor.tertiarySystemFill
      config.baseForegroundColor = .secondaryLabel
      config.image = UIImage(systemName: "bolt.fill")
      config.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 10, bottom: 4, trailing: 10)
      pill.accessibilityIdentifier = "pa-wakeup-capsule:" + row.entryID
    }
    pill.configuration = config
    pill.accessibilityLabel = row.text
    accessibilityIdentifier = row.id
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    let bounds = contentView.bounds
    let maxPillWidth = max(44, bounds.width - 24)
    let fitting = pill.sizeThatFits(CGSize(width: maxPillWidth, height: bounds.height))
    let pillWidth = min(maxPillWidth, max(44, ceil(fitting.width)))
    let pillHeight = min(bounds.height, max(28, ceil(fitting.height)))
    let pillX = floor((bounds.width - pillWidth) / 2)
    let pillY = floor((bounds.height - pillHeight) / 2)
    pill.frame = CGRect(x: pillX, y: pillY, width: pillWidth, height: pillHeight)

    if !leftRule.isHidden {
      let y = bounds.midY
      let leftEnd = max(0, pillX - 10)
      let leftPath = UIBezierPath()
      leftPath.move(to: CGPoint(x: 4, y: y))
      leftPath.addLine(to: CGPoint(x: leftEnd, y: y))
      leftRule.path = leftEnd > 8 ? leftPath.cgPath : nil

      let rightStart = min(bounds.width, pillX + pillWidth + 10)
      let rightPath = UIBezierPath()
      rightPath.move(to: CGPoint(x: rightStart, y: y))
      rightPath.addLine(to: CGPoint(x: bounds.width - 4, y: y))
      rightRule.path = bounds.width - rightStart > 8 ? rightPath.cgPath : nil
    }
  }

  override func prepareForReuse() {
    super.prepareForReuse()
    row = nil
    onTap = nil
  }

  static func height(for row: ChatRow) -> CGFloat {
    row.kind == "pa_fold_divider" ? foldHeight : wakeupHeight
  }
}
