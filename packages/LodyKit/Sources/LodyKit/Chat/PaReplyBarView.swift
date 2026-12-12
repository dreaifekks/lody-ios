import UIKit

/// Compact single-line reply bar docked above the composer when replying to a Hebi8 PA bubble.
final class PaReplyBarView: UIView {
  static let barHeight: CGFloat = 42

  var onClear: (() -> Void)?

  private let container = UIView()
  private let stripe = UIView()
  private let icon = UIImageView()
  private let authorLabel = UILabel()
  private let quoteLabel = UILabel()
  private let clearButton = UIButton(type: .system)

  private(set) var replyTo: ChatPaReplyTo?

  override init(frame: CGRect) {
    super.init(frame: frame)
    accessibilityIdentifier = "pa-reply-bar"
    clipsToBounds = true
    isHidden = true

    container.backgroundColor = UIColor.secondarySystemFill.withAlphaComponent(0.75)
    container.layer.cornerRadius = 10
    container.layer.cornerCurve = .continuous
    addSubview(container)

    stripe.backgroundColor = .lodyAccent
    stripe.layer.cornerRadius = 1.5
    container.addSubview(stripe)

    let symbolConfig = UIImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
    icon.image = UIImage(systemName: "arrowshape.turn.up.left.fill", withConfiguration: symbolConfig)
    icon.tintColor = .lodyAccent
    icon.contentMode = .scaleAspectFit
    container.addSubview(icon)

    authorLabel.font = .systemFont(ofSize: 12, weight: .semibold)
    authorLabel.textColor = .lodyAccent
    authorLabel.lineBreakMode = .byTruncatingTail
    authorLabel.numberOfLines = 1
    container.addSubview(authorLabel)

    quoteLabel.font = .systemFont(ofSize: 12, weight: .regular)
    quoteLabel.textColor = .secondaryLabel
    quoteLabel.lineBreakMode = .byTruncatingTail
    quoteLabel.numberOfLines = 1
    container.addSubview(quoteLabel)

    var buttonConfig = UIButton.Configuration.plain()
    buttonConfig.image = UIImage(
      systemName: "xmark.circle.fill",
      withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .regular)
    )
    buttonConfig.baseForegroundColor = .tertiaryLabel
    clearButton.configuration = buttonConfig
    clearButton.accessibilityIdentifier = "pa-reply-clear"
    clearButton.accessibilityLabel = String(localized: "pa.reply.clear", bundle: .lody)
    clearButton.addAction(UIAction { [weak self] _ in self?.onClear?() }, for: .touchUpInside)
    container.addSubview(clearButton)

    for subview in [container, stripe, icon, authorLabel, quoteLabel, clearButton] {
      subview.translatesAutoresizingMaskIntoConstraints = false
    }

    let collapsiblePriority = UILayoutPriority(999)
    let containerTop = container.topAnchor.constraint(equalTo: topAnchor, constant: 4)
    containerTop.priority = collapsiblePriority
    let containerBottom = container.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2)
    containerBottom.priority = collapsiblePriority
    let stripeTop = stripe.topAnchor.constraint(equalTo: container.topAnchor, constant: 6)
    stripeTop.priority = collapsiblePriority
    let stripeBottom = stripe.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -6)
    stripeBottom.priority = collapsiblePriority
    let iconHeight = icon.heightAnchor.constraint(equalToConstant: 12)
    iconHeight.priority = collapsiblePriority
    let authorTop = authorLabel.topAnchor.constraint(equalTo: container.topAnchor, constant: 4)
    authorTop.priority = collapsiblePriority
    let quoteTop = quoteLabel.topAnchor.constraint(equalTo: authorLabel.bottomAnchor, constant: 1)
    quoteTop.priority = collapsiblePriority
    let clearHeight = clearButton.heightAnchor.constraint(equalToConstant: 44)
    clearHeight.priority = collapsiblePriority

    NSLayoutConstraint.activate([
      containerTop,
      container.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
      container.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
      containerBottom,

      stripe.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 8),
      stripeTop,
      stripeBottom,
      stripe.widthAnchor.constraint(equalToConstant: 2.5),

      icon.leadingAnchor.constraint(equalTo: stripe.trailingAnchor, constant: 8),
      icon.centerYAnchor.constraint(equalTo: authorLabel.centerYAnchor),
      icon.widthAnchor.constraint(equalToConstant: 12),
      iconHeight,

      authorLabel.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 4),
      authorTop,
      authorLabel.trailingAnchor.constraint(lessThanOrEqualTo: clearButton.leadingAnchor, constant: -4),

      quoteLabel.leadingAnchor.constraint(equalTo: stripe.trailingAnchor, constant: 8),
      quoteTop,
      quoteLabel.trailingAnchor.constraint(lessThanOrEqualTo: clearButton.leadingAnchor, constant: -4),

      clearButton.trailingAnchor.constraint(equalTo: container.trailingAnchor),
      clearButton.centerYAnchor.constraint(equalTo: container.centerYAnchor),
      clearButton.widthAnchor.constraint(equalToConstant: 44),
      clearHeight,
    ])
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  func configure(_ replyTo: ChatPaReplyTo?, paDisplayName: String) {
    self.replyTo = replyTo
    guard let replyTo else {
      isHidden = true
      return
    }
    authorLabel.text = replyTo.authorLabel(paDisplayName: paDisplayName)
    let compactQuote = replyTo.quote
      .replacingOccurrences(of: "\n", with: " ")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    quoteLabel.text = compactQuote
    isHidden = false
  }
}
