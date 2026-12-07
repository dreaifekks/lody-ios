import LodyDesignSystem
import UIKit

extension NSAttributedString.Key {
  static let todayMentionKind = NSAttributedString.Key("todayMentionKind")
  static let todayMentionId = NSAttributedString.Key("todayMentionId")
  static let todayMentionOffset = NSAttributedString.Key("todayMentionOffset")
  static let todayMentionFillColor = NSAttributedString.Key("todayMentionFillColor")
  static let todayMentionStrokeColor = NSAttributedString.Key("todayMentionStrokeColor")
}

/// Maps one atomic Loro mention (`U+FFFC` at `modelOffset`) to its multi-character inline display range.
struct TodayMentionSpan: Equatable, Sendable {
  let modelOffset: Int
  let displayRange: NSRange
  let kind: String
  let id: String
}

/// Rendered inline attributed string alongside the exact bidirectional model<->display span map.
struct TodayRenderedText {
  let attributed: NSAttributedString
  let spans: [TodayMentionSpan]

  static var empty: TodayRenderedText { TodayRenderedText(attributed: NSAttributedString(), spans: []) }

  /// Maps a Loro model UTF-16 offset (each mention = 1 U+FFFC) to the corresponding display UTF-16 offset.
  func displayOffset(forModelOffset modelOffset: Int) -> Int {
    var shift = 0
    for span in spans {
      if span.modelOffset < modelOffset {
        shift += span.displayRange.length - 1
      } else {
        break
      }
    }
    return min(attributed.length, max(0, modelOffset + shift))
  }

  /// Maps a display UTF-16 offset back to the Loro model UTF-16 offset.
  func modelOffset(forDisplayOffset displayOffset: Int, snapInsideToEnd: Bool = false) -> Int {
    var shift = 0
    for span in spans {
      let start = span.displayRange.location
      let end = NSMaxRange(span.displayRange)
      if displayOffset <= start {
        break
      }
      if displayOffset >= end {
        shift += span.displayRange.length - 1
      } else {
        return snapInsideToEnd ? span.modelOffset + 1 : span.modelOffset
      }
    }
    return max(0, displayOffset - shift)
  }

  /// Maps a display UTF-16 range to a model UTF-16 range, expanding to whole mentions if partially overlapped.
  func modelRange(forDisplayRange displayRange: NSRange) -> NSRange {
    let start = displayRange.location
    let end = NSMaxRange(displayRange)
    if displayRange.length == 0 {
      return NSRange(location: modelOffset(forDisplayOffset: start, snapInsideToEnd: true), length: 0)
    }
    let modelStart = modelOffset(forDisplayOffset: start, snapInsideToEnd: false)
    let modelEnd: Int
    if let endSpan = spans.first(where: { end > $0.displayRange.location && end < NSMaxRange($0.displayRange) }) {
      modelEnd = endSpan.modelOffset + 1
    } else {
      modelEnd = modelOffset(forDisplayOffset: end, snapInsideToEnd: true)
    }
    return NSRange(location: modelStart, length: max(0, modelEnd - modelStart))
  }

  /// Finds the mention span containing a display UTF-16 character index.
  func span(atDisplayIndex index: Int) -> TodayMentionSpan? {
    spans.first { index >= $0.displayRange.location && index < NSMaxRange($0.displayRange) }
  }

  /// Finds the mention span for a given Loro model UTF-16 offset.
  func span(atModelOffset modelOffset: Int) -> TodayMentionSpan? {
    spans.first { $0.modelOffset == modelOffset }
  }
}

/// Static attributed text builder for Today outline rows and naturally flowing inline mentions (updated spec 4A).
/// Session & member mentions render as a compact non-breaking icon/countdown prefix joined via U+2060 (WORD JOINER)
/// to native flowing title text so long titles wrap naturally across lines while staying atomic entities.
@MainActor
enum TodayRowRenderer {
  static let mentionScalar: Character = "\u{FFFC}"
  static let mentionUTF16: unichar = 0xFFFC
  static let wordJoiner = "\u{2060}"

  private static let attachmentImageCache: NSCache<NSString, UIImage> = {
    let cache = NSCache<NSString, UIImage>()
    cache.countLimit = 128
    return cache
  }()

  static func render(
    for row: TodayNodeRow,
    source: SessionSource,
    sessionSnapshot: TodaySessionSnapshot? = nil,
    memberName: (String) -> String?,
    maxCapsuleWidth: CGFloat,
    font: UIFont = .dynamic(of: 16),
    selectedMentionOffset: Int? = nil,
    traits: UITraitCollection = .current,
    includeImages: Bool = true
  ) -> TodayRenderedText {
    render(
      text: row.text,
      mentions: row.mentions,
      isDone: row.todo == .done,
      source: source,
      sessionSnapshot: sessionSnapshot,
      memberName: memberName,
      maxCapsuleWidth: maxCapsuleWidth,
      font: font,
      selectedMentionOffset: selectedMentionOffset,
      traits: traits,
      includeImages: includeImages
    )
  }

  static func attributedText(
    for row: TodayNodeRow,
    source: SessionSource,
    sessionSnapshot: TodaySessionSnapshot? = nil,
    memberName: (String) -> String?,
    maxCapsuleWidth: CGFloat,
    font: UIFont = .dynamic(of: 16),
    selectedMentionOffset: Int? = nil,
    traits: UITraitCollection = .current,
    includeImages: Bool = true
  ) -> NSAttributedString {
    render(
      for: row,
      source: source,
      sessionSnapshot: sessionSnapshot,
      memberName: memberName,
      maxCapsuleWidth: maxCapsuleWidth,
      font: font,
      selectedMentionOffset: selectedMentionOffset,
      traits: traits,
      includeImages: includeImages
    ).attributed
  }

  static func render(
    text: String,
    mentions: [TodayMentionRef],
    isDone: Bool,
    source: SessionSource,
    sessionSnapshot: TodaySessionSnapshot? = nil,
    memberName: (String) -> String?,
    maxCapsuleWidth _: CGFloat,
    font: UIFont = .dynamic(of: 16),
    selectedMentionOffset: Int? = nil,
    traits: UITraitCollection = .current,
    includeImages: Bool = true
  ) -> TodayRenderedText {
    let result = NSMutableAttributedString()
    var spans: [TodayMentionSpan] = []

    let paragraph = NSMutableParagraphStyle()
    paragraph.lineSpacing = 6
    paragraph.lineBreakMode = .byWordWrapping

    let baseColor: UIColor = isDone ? TodayPalette.tertiaryLabel : TodayPalette.label
    var baseAttrs: [NSAttributedString.Key: Any] = [
      .font: font,
      .foregroundColor: baseColor,
      .paragraphStyle: paragraph,
    ]
    if isDone {
      baseAttrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
      baseAttrs[.strikethroughColor] = TodayPalette.tertiaryLabel
    }

    if mentions.isEmpty, !text.contains(mentionScalar) {
      if !text.isEmpty {
        result.append(NSAttributedString(string: text, attributes: baseAttrs))
      }
      return TodayRenderedText(attributed: result, spans: [])
    }

    let mentionsByOffset = Dictionary(mentions.map { ($0.start, $0) }, uniquingKeysWith: { first, _ in first })
    var lazySnapshot = sessionSnapshot
    let now = StatusViewActions.now
    let nsText = text as NSString
    let length = nsText.length
    var runStart = 0

    func flushPlain(upTo end: Int, beforeMention: Bool) {
      guard end > runStart else { return }
      let chunk = nsText.substring(with: NSRange(location: runStart, length: end - runStart))
      if isDone && beforeMention && chunk.hasSuffix(" ") {
        let trimmed = String(chunk.dropLast())
        if !trimmed.isEmpty {
          result.append(NSAttributedString(string: trimmed, attributes: baseAttrs))
        }
        var spaceAttrs = baseAttrs
        spaceAttrs.removeValue(forKey: .strikethroughStyle)
        result.append(NSAttributedString(string: " ", attributes: spaceAttrs))
        return
      }
      result.append(NSAttributedString(string: chunk, attributes: baseAttrs))
    }

    var index = 0
    while index < length {
      if nsText.character(at: index) == mentionUTF16 {
        flushPlain(upTo: index, beforeMention: true)
        let mention = mentionsByOffset[index]
        let selected = selectedMentionOffset == index
        let displayStart = result.length
        if mention?.kind == "session", lazySnapshot == nil {
          lazySnapshot = TodaySessionSnapshot(source: source)
        }
        let token = buildFlowingMention(
          mention: mention,
          modelOffset: index,
          sessionSnapshot: lazySnapshot,
          now: now,
          memberName: memberName,
          font: font,
          paragraph: paragraph,
          selected: selected,
          traits: traits,
          includeImages: includeImages
        )
        result.append(token)
        let displayRange = NSRange(location: displayStart, length: token.length)
        spans.append(TodayMentionSpan(
          modelOffset: index,
          displayRange: displayRange,
          kind: mention?.kind ?? "",
          id: mention?.id ?? ""
        ))
        runStart = index + 1
      }
      index += 1
    }
    flushPlain(upTo: length, beforeMention: false)
    return TodayRenderedText(attributed: result, spans: spans)
  }

  private static func buildFlowingMention(
    mention: TodayMentionRef?,
    modelOffset: Int,
    sessionSnapshot: TodaySessionSnapshot?,
    now: Double,
    memberName: (String) -> String?,
    font: UIFont,
    paragraph: NSParagraphStyle,
    selected: Bool,
    traits: UITraitCollection,
    includeImages: Bool
  ) -> NSAttributedString {
    let kind = mention?.kind ?? ""
    if kind == "session", let id = mention?.id {
      let resolved: TodayResolvedSession
      if let sessionSnapshot {
        resolved = sessionSnapshot.resolve(sessionId: id, now: now)
      } else {
        resolved = TodayResolvedSession(
          id: id,
          title: String(localized: "today.mention.sessionMissing", bundle: .lody),
          status: .missing,
          isAccessible: false,
          isUnread: false,
          statusRow: nil
        )
      }
      return buildSessionFlowingToken(
        resolved: resolved,
        modelOffset: modelOffset,
        font: font,
        paragraph: paragraph,
        selected: selected,
        traits: traits,
        includeImages: includeImages
      )
    }
    if kind == "member", let id = mention?.id {
      let name = memberName(id) ?? String(localized: "today.mention.unknownMember", bundle: .lody)
      return buildMemberFlowingToken(
        id: id,
        name: name,
        modelOffset: modelOffset,
        font: font,
        paragraph: paragraph,
        selected: selected,
        traits: traits,
        includeImages: includeImages
      )
    }
    let placeholder = String(localized: "today.mention.unsupported", bundle: .lody)
    let token = NSMutableAttributedString(string: placeholder, attributes: [
      .font: font,
      .foregroundColor: TodayPalette.secondaryLabel,
      .paragraphStyle: paragraph,
      .todayMentionKind: kind,
      .todayMentionId: mention?.id ?? "",
      .todayMentionOffset: modelOffset,
      .todayMentionFillColor: selected ? TodayPalette.mentionSelectedFill : TodayPalette.mentionDoneFill,
    ])
    if selected {
      token.addAttribute(.todayMentionStrokeColor, value: TodayPalette.mentionSelectedStroke, range: NSRange(location: 0, length: token.length))
    }
    return token
  }

  /// Flowing `@Session` mention: compact status icon (+ optional Later countdown) joined via U+2060
  /// directly to the naturally wrapping title text.
  private static func buildSessionFlowingToken(
    resolved: TodayResolvedSession,
    modelOffset: Int,
    font: UIFont,
    paragraph: NSParagraphStyle,
    selected: Bool,
    traits: UITraitCollection,
    includeImages: Bool
  ) -> NSAttributedString {
    let titleColor: UIColor
    let fillColor: UIColor
    let strokeColor: UIColor?
    var struck = false

    switch resolved.status {
    case .settledOrArchived:
      titleColor = TodayPalette.tertiaryLabel
      fillColor = selected ? TodayPalette.mentionSelectedFill : TodayPalette.mentionDoneFill
      strokeColor = selected ? TodayPalette.mentionSelectedStroke : nil
      struck = true
    case .missing:
      titleColor = TodayPalette.tertiaryLabel
      fillColor = selected ? TodayPalette.mentionSelectedFill : TodayPalette.mentionDoneFill
      strokeColor = selected ? TodayPalette.mentionSelectedStroke : nil
    case .waiting, .running, .later, .unread, .idle:
      titleColor = TodayPalette.accent
      fillColor = selected ? TodayPalette.mentionSelectedFill : TodayPalette.mentionFill
      strokeColor = selected ? TodayPalette.mentionSelectedStroke : nil
    }

    var sharedAttrs: [NSAttributedString.Key: Any] = [
      .font: font,
      .paragraphStyle: paragraph,
      .todayMentionKind: "session",
      .todayMentionId: resolved.id,
      .todayMentionOffset: modelOffset,
      .todayMentionFillColor: fillColor,
    ]
    if let strokeColor {
      sharedAttrs[.todayMentionStrokeColor] = strokeColor
    }

    let prefixAttachment = renderSessionPrefixAttachment(
      resolved: resolved,
      font: font,
      traits: traits,
      includeImage: includeImages
    )
    let out = NSMutableAttributedString(attachment: prefixAttachment)
    out.addAttributes(sharedAttrs, range: NSRange(location: 0, length: out.length))

    // U+2060 WORD JOINER locks the status icon (+ countdown) to the opening glyph of the title so they never split across lines.
    var titleAttrs = sharedAttrs
    titleAttrs[.foregroundColor] = titleColor
    if struck {
      titleAttrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
      titleAttrs[.strikethroughColor] = TodayPalette.tertiaryLabel
    }
    let titleRun = NSAttributedString(string: wordJoiner + resolved.title, attributes: titleAttrs)
    out.append(titleRun)
    return out
  }

  /// Flowing `@Member` mention: compact avatar dot joined via U+2060 to `@Name`.
  private static func buildMemberFlowingToken(
    id: String,
    name: String,
    modelOffset: Int,
    font: UIFont,
    paragraph: NSParagraphStyle,
    selected: Bool,
    traits: UITraitCollection,
    includeImages: Bool
  ) -> NSAttributedString {
    let fillColor: UIColor = selected ? TodayPalette.mentionSelectedFill : TodayPalette.mentionFill
    var sharedAttrs: [NSAttributedString.Key: Any] = [
      .font: font,
      .foregroundColor: TodayPalette.accent,
      .paragraphStyle: paragraph,
      .todayMentionKind: "member",
      .todayMentionId: id,
      .todayMentionOffset: modelOffset,
      .todayMentionFillColor: fillColor,
    ]
    if selected {
      sharedAttrs[.todayMentionStrokeColor] = TodayPalette.mentionSelectedStroke
    }
    let avatarAttachment = renderMemberAvatarAttachment(
      name: name,
      font: font,
      traits: traits,
      includeImage: includeImages
    )
    let out = NSMutableAttributedString(attachment: avatarAttachment)
    out.addAttributes(sharedAttrs, range: NSRange(location: 0, length: out.length))
    out.append(NSAttributedString(string: wordJoiner + "@\(name)", attributes: sharedAttrs))
    return out
  }

  private static func statusCacheKey(_ status: TodaySessionStatusKind) -> String {
    switch status {
    case .waiting: return "waiting"
    case .running: return "running"
    case .later(let countdown): return "later:\(countdown)"
    case .settledOrArchived: return "settled"
    case .unread: return "unread"
    case .idle: return "idle"
    case .missing: return "missing"
    }
  }

  /// Compact inline status icon (+ optional Later countdown) precisely baseline-aligned to `font.capHeight`.
  private static func renderSessionPrefixAttachment(
    resolved: TodayResolvedSession,
    font: UIFont,
    traits: UITraitCollection,
    includeImage: Bool
  ) -> NSTextAttachment {
    let iconSize = max(12, min(18, round(font.capHeight * 1.05)))
    let countdownFont = UIFont.monospacedDigitSystemFont(ofSize: max(11, round(font.pointSize * 0.78)), weight: .medium)

    var countdownText: String?
    if case .later(let countdown) = resolved.status { countdownText = countdown }

    let countdownSize: CGSize
    if let countdownText {
      countdownSize = (countdownText as NSString).size(withAttributes: [.font: countdownFont])
    } else {
      countdownSize = .zero
    }

    let leadingPad: CGFloat = 1
    let trailingGap: CGFloat = 4
    let countdownGap: CGFloat = countdownText == nil ? 0 : 3
    let width = ceil(leadingPad + iconSize + countdownGap + countdownSize.width + trailingGap)
    let height = ceil(max(iconSize, countdownSize.height))

    let attachment = NSTextAttachment()
    if includeImage {
      let scale = traits.displayScale > 0 ? traits.displayScale : UIScreen.main.scale
      let cacheKey = "s:\(statusCacheKey(resolved.status)):\(Int(width))x\(Int(height)):\(Int(round(font.pointSize * 10))):\(Int(scale)):\(traits.userInterfaceStyle.rawValue)" as NSString
      if let cached = attachmentImageCache.object(forKey: cacheKey) {
        attachment.image = cached
      } else {
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        let image = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).image { ctx in
          traits.performAsCurrent {
            let iconRect = CGRect(x: leadingPad, y: (height - iconSize) * 0.5, width: iconSize, height: iconSize)
            drawSessionStatusIcon(resolved.status, in: iconRect, cgContext: ctx.cgContext)
            if let countdownText {
              let cRect = CGRect(
                x: leadingPad + iconSize + countdownGap,
                y: (height - countdownSize.height) * 0.5,
                width: ceil(countdownSize.width),
                height: ceil(countdownSize.height)
              )
              (countdownText as NSString).draw(in: cRect, withAttributes: [.font: countdownFont, .foregroundColor: TodayPalette.accent])
            }
          }
        }
        attachmentImageCache.setObject(image, forKey: cacheKey)
        attachment.image = image
      }
    }
    // Center the prefix optically on the font's capHeight for crisp alignment with adjacent letters and row bullet.
    let yOffset = (font.capHeight - height) * 0.5
    attachment.bounds = CGRect(x: 0, y: yOffset, width: width, height: height)
    return attachment
  }

  private static func renderMemberAvatarAttachment(
    name: String,
    font: UIFont,
    traits: UITraitCollection,
    includeImage: Bool
  ) -> NSTextAttachment {
    let avatarSize = max(14, min(20, round(font.capHeight * 1.15)))
    let trailingGap: CGFloat = 4
    let width = ceil(avatarSize + trailingGap)
    let height = avatarSize
    let attachment = NSTextAttachment()
    if includeImage {
      let initial = String(name.trimmingCharacters(in: .whitespaces).prefix(1)).uppercased()
      let scale = traits.displayScale > 0 ? traits.displayScale : UIScreen.main.scale
      let cacheKey = "m:\(initial):\(Int(avatarSize)):\(Int(scale)):\(traits.userInterfaceStyle.rawValue)" as NSString
      if let cached = attachmentImageCache.object(forKey: cacheKey) {
        attachment.image = cached
      } else {
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        let image = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).image { _ in
          traits.performAsCurrent {
            let avatarRect = CGRect(x: 0, y: 0, width: avatarSize, height: avatarSize)
            TodayPalette.memberAvatarFill.setFill()
            UIBezierPath(ovalIn: avatarRect).fill()
            let initFont = UIFont.systemFont(ofSize: max(9, round(avatarSize * 0.62)), weight: .bold)
            let initSize = (initial as NSString).size(withAttributes: [.font: initFont])
            (initial as NSString).draw(
              at: CGPoint(x: avatarRect.midX - initSize.width * 0.5, y: avatarRect.midY - initSize.height * 0.5),
              withAttributes: [.font: initFont, .foregroundColor: TodayPalette.accent]
            )
          }
        }
        attachmentImageCache.setObject(image, forKey: cacheKey)
        attachment.image = image
      }
    }
    attachment.bounds = CGRect(x: 0, y: (font.capHeight - height) * 0.5, width: width, height: height)
    return attachment
  }

  /// Draws the exact static status icon matching the desktop/mobile priority table in specs/today-outline.md.
  static func drawSessionStatusIcon(_ status: TodaySessionStatusKind, in rect: CGRect, cgContext: CGContext) {
    cgContext.saveGState()
    defer { cgContext.restoreGState() }
    let accent = TodayPalette.accent
    let muted = TodayPalette.tertiaryLabel
    let symbolPointSize = max(9, round(rect.width * 0.85))
    switch status {
    case .waiting:
      if let symbol = UIImage(systemName: "hand.raised.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: symbolPointSize, weight: .semibold))?.withTintColor(accent, renderingMode: .alwaysOriginal) {
        symbol.draw(in: rect)
      }
    case .running:
      // Accent stroked circle, right half filled (static, no animation).
      let inset = rect.insetBy(dx: 0.75, dy: 0.75)
      let circle = UIBezierPath(ovalIn: inset)
      accent.setStroke()
      circle.lineWidth = 1.25
      circle.stroke()
      let center = CGPoint(x: inset.midX, y: inset.midY)
      let radius = inset.width * 0.5
      let half = UIBezierPath()
      half.move(to: center)
      half.addArc(withCenter: center, radius: radius, startAngle: -.pi / 2, endAngle: .pi / 2, clockwise: true)
      half.close()
      accent.setFill()
      half.fill()
    case .later:
      if let symbol = UIImage(systemName: "clock", withConfiguration: UIImage.SymbolConfiguration(pointSize: symbolPointSize, weight: .semibold))?.withTintColor(accent, renderingMode: .alwaysOriginal) {
        symbol.draw(in: rect)
      }
    case .settledOrArchived:
      if let symbol = UIImage(systemName: "checkmark.circle", withConfiguration: UIImage.SymbolConfiguration(pointSize: symbolPointSize, weight: .regular))?.withTintColor(muted, renderingMode: .alwaysOriginal) {
        symbol.draw(in: rect)
      }
    case .unread:
      // Accent ring with solid center dot.
      let inset = rect.insetBy(dx: 0.75, dy: 0.75)
      let ring = UIBezierPath(ovalIn: inset)
      accent.setStroke()
      ring.lineWidth = 1.25
      ring.stroke()
      let dotInset = max(3.0, rect.width * 0.28)
      let dot = UIBezierPath(ovalIn: rect.insetBy(dx: dotInset, dy: dotInset))
      accent.setFill()
      dot.fill()
    case .idle:
      let inset = rect.insetBy(dx: 0.75, dy: 0.75)
      let dashed = UIBezierPath(ovalIn: inset)
      dashed.setLineDash([2.2, 2.0], count: 2, phase: 0)
      dashed.lineWidth = 1.25
      accent.setStroke()
      dashed.stroke()
    case .missing:
      if let symbol = UIImage(systemName: "slash.circle", withConfiguration: UIImage.SymbolConfiguration(pointSize: symbolPointSize, weight: .regular))?.withTintColor(muted, renderingMode: .alwaysOriginal) {
        symbol.draw(in: rect)
      }
    }
  }
}

/// Draws rounded multi-line inline highlights behind flowing mention spans using pure TextKit 2 (`textLayoutManager`).
/// Never touches `UITextView.layoutManager`.
@MainActor
final class TodayMentionBackdropView: UIView {
  struct Segment: Equatable {
    let rect: CGRect
    let fill: UIColor
    let stroke: UIColor?
  }

  private(set) var segments: [Segment] = []

  override init(frame: CGRect) {
    super.init(frame: frame)
    backgroundColor = .clear
    isOpaque = false
    isUserInteractionEnabled = false
    contentMode = .redraw
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  /// Computes tight per-line glyph rects (in `textView` coordinates) for a flowing mention span.
  /// Queries each `NSTextLineFragment` overlap individually with `type: .standard` and trims line-wrap
  /// whitespace so wrapped first/middle lines hug actual glyphs instead of stretching to the container right edge.
  static func lineSegmentRects(
    for textView: UITextView,
    span: TodayMentionSpan,
    font: UIFont
  ) -> [CGRect] {
    guard let textLayoutManager = textView.textLayoutManager,
          let contentManager = textLayoutManager.textContentManager,
          let attr = textView.attributedText,
          attr.length > 0,
          span.displayRange.location >= 0,
          NSMaxRange(span.displayRange) <= attr.length else {
      return []
    }

    let docStart = contentManager.documentRange.location
    guard let startLoc = contentManager.location(docStart, offsetBy: span.displayRange.location),
          let endLoc = contentManager.location(startLoc, offsetBy: span.displayRange.length),
          let fullRange = NSTextRange(location: startLoc, end: endLoc) else {
      return []
    }

    textLayoutManager.ensureLayout(for: fullRange)
    let inset = textView.textContainerInset
    let nsString = attr.string as NSString
    let spanEnd = NSMaxRange(span.displayRange)
    var rects: [CGRect] = []

    func appendTightSegment(rect: CGRect, baselinePosition: CGFloat, maxLineRight: CGFloat?) {
      guard rect.width > 0.5, rect.height > 0.5 else { return }
      let clampedMaxX: CGFloat
      if let maxLineRight {
        clampedMaxX = min(rect.maxX, maxLineRight)
      } else {
        clampedMaxX = rect.maxX
      }
      let tightWidth = clampedMaxX - rect.minX
      guard tightWidth > 0.5 else { return }

      let glyphTop: CGFloat
      let glyphBottom: CGFloat
      if baselinePosition > 0 {
        glyphTop = max(rect.minY, rect.minY + baselinePosition - font.ascender)
        glyphBottom = min(rect.maxY, rect.minY + baselinePosition - font.descender)
      } else {
        glyphTop = rect.minY
        glyphBottom = min(rect.maxY, rect.minY + font.lineHeight)
      }
      let rawHeight = max(0, glyphBottom - glyphTop)
      let verticalInset: CGFloat = rawHeight > 12 ? 0.5 : 0
      let box = CGRect(
        x: rect.minX,
        y: glyphTop + verticalInset,
        width: tightWidth,
        height: max(1, rawHeight - verticalInset * 2)
      ).offsetBy(dx: inset.left, dy: inset.top)
      rects.append(box)
    }

    textLayoutManager.enumerateTextLayoutFragments(from: startLoc, options: [.ensuresLayout]) { layoutFragment in
      let fragDocStart = contentManager.offset(from: docStart, to: layoutFragment.rangeInElement.location)
      if fragDocStart >= spanEnd {
        return false
      }
      let fragFrame = layoutFragment.layoutFragmentFrame
      for lineFragment in layoutFragment.textLineFragments {
        let lineDocRange = NSRange(
          location: fragDocStart + lineFragment.characterRange.location,
          length: lineFragment.characterRange.length
        )
        let overlap = NSIntersectionRange(lineDocRange, span.displayRange)
        guard overlap.length > 0 else { continue }

        // Trim trailing whitespace/newlines on wrapped non-final lines so highlights hug the last visible glyph.
        var trimmedLength = overlap.length
        if NSMaxRange(overlap) < spanEnd {
          while trimmedLength > 0 {
            let codeUnit = nsString.character(at: overlap.location + trimmedLength - 1)
            if codeUnit == 0x0020 || codeUnit == 0x0009 || codeUnit == 0x000A || codeUnit == 0x000D || codeUnit == 0x200B {
              trimmedLength -= 1
            } else {
              break
            }
          }
        }
        guard trimmedLength > 0 else { continue }

        guard let lineStartLoc = contentManager.location(docStart, offsetBy: overlap.location),
              let lineEndLoc = contentManager.location(lineStartLoc, offsetBy: trimmedLength),
              let lineTextRange = NSTextRange(location: lineStartLoc, end: lineEndLoc) else {
          continue
        }

        let maxLineRight = fragFrame.minX + lineFragment.typographicBounds.maxX
        textLayoutManager.enumerateTextSegments(in: lineTextRange, type: .standard, options: []) { _, rect, baselinePosition, _ in
          appendTightSegment(rect: rect, baselinePosition: baselinePosition, maxLineRight: maxLineRight)
          return true
        }
      }
      return true
    }

    if rects.isEmpty {
      textLayoutManager.enumerateTextSegments(in: fullRange, type: .standard, options: []) { _, rect, baselinePosition, _ in
        appendTightSegment(rect: rect, baselinePosition: baselinePosition, maxLineRight: nil)
        return true
      }
    }
    return rects
  }

  static func computeSegments(for textView: UITextView, spans: [TodayMentionSpan]) -> [Segment] {
    guard !spans.isEmpty,
          let attr = textView.attributedText,
          attr.length > 0 else {
      return []
    }

    let defaultFont = textView.font ?? .dynamic(of: 16)
    let maxRight = max(0, textView.bounds.width)
    var next: [Segment] = []

    for span in spans {
      guard span.displayRange.location >= 0, NSMaxRange(span.displayRange) <= attr.length else { continue }
      let fill = (attr.attribute(.todayMentionFillColor, at: span.displayRange.location, effectiveRange: nil) as? UIColor)
        ?? TodayPalette.mentionFill
      let stroke = attr.attribute(.todayMentionStrokeColor, at: span.displayRange.location, effectiveRange: nil) as? UIColor
      let font = (attr.attribute(.font, at: span.displayRange.location, effectiveRange: nil) as? UIFont) ?? defaultFont

      let lineRects = lineSegmentRects(for: textView, span: span, font: font)
      for box in lineRects {
        let paddedMinX = max(0, box.minX - 2)
        let paddedMaxX = maxRight > 0 ? min(maxRight, box.maxX + 2) : (box.maxX + 2)
        let tight = CGRect(
          x: paddedMinX,
          y: box.minY,
          width: max(1, paddedMaxX - paddedMinX),
          height: box.height
        )
        next.append(Segment(rect: tight, fill: fill, stroke: stroke))
      }
    }

    return enforceVerticalSeparation(next, minGap: 2.0)
  }

  /// Ensures segments on distinct visual lines (including adjacent cross-line mentions) keep at least `minGap` pt separation.
  private static func enforceVerticalSeparation(_ segments: [Segment], minGap: CGFloat) -> [Segment] {
    guard segments.count > 1 else { return segments }
    var adjusted = segments
    for i in 0..<adjusted.count {
      for j in (i + 1)..<adjusted.count {
        let a = adjusted[i].rect
        let b = adjusted[j].rect
        // Same visual line: centers are within half a line height -> do not alter vertical bounds.
        if abs(a.midY - b.midY) < min(a.height, b.height) * 0.5 {
          continue
        }
        let upperIdx = a.minY <= b.minY ? i : j
        let lowerIdx = a.minY <= b.minY ? j : i
        let upper = adjusted[upperIdx].rect
        let lower = adjusted[lowerIdx].rect
        let gap = lower.minY - upper.maxY
        if gap < minGap {
          let trim = (minGap - gap) * 0.5
          let newUpperHeight = max(1, upper.height - trim)
          let newLowerHeight = max(1, lower.height - trim)
          adjusted[upperIdx] = Segment(
            rect: CGRect(x: upper.minX, y: upper.minY, width: upper.width, height: newUpperHeight),
            fill: adjusted[upperIdx].fill,
            stroke: adjusted[upperIdx].stroke
          )
          adjusted[lowerIdx] = Segment(
            rect: CGRect(x: lower.minX, y: lower.minY + trim, width: lower.width, height: newLowerHeight),
            fill: adjusted[lowerIdx].fill,
            stroke: adjusted[lowerIdx].stroke
          )
        }
      }
    }
    return adjusted
  }

  func update(for textView: UITextView, spans: [TodayMentionSpan]) {
    let next = Self.computeSegments(for: textView, spans: spans)
    if next != segments {
      segments = next
      setNeedsDisplay()
    }
  }

  override func draw(_ rect: CGRect) {
    guard !segments.isEmpty else { return }
    for seg in segments {
      let path = UIBezierPath(roundedRect: seg.rect, cornerRadius: 5)
      seg.fill.setFill()
      path.fill()
      if let stroke = seg.stroke {
        stroke.setStroke()
        path.lineWidth = 1.0
        path.stroke()
      }
    }
  }
}

/// Shared pure TextKit 2 segment hit-tester for multi-line flowing mention spans.
@MainActor
enum TodayMentionHitTest {
  static func hitSpan(in textView: UITextView, spans: [TodayMentionSpan], at point: CGPoint) -> (TodayMentionSpan, CGRect)? {
    guard !spans.isEmpty,
          let attr = textView.attributedText,
          attr.length > 0 else { return nil }

    let defaultFont = textView.font ?? .dynamic(of: 16)

    for span in spans {
      guard span.displayRange.location >= 0, NSMaxRange(span.displayRange) <= attr.length else { continue }
      let font = (attr.attribute(.font, at: span.displayRange.location, effectiveRange: nil) as? UIFont) ?? defaultFont
      let rects = TodayMentionBackdropView.lineSegmentRects(for: textView, span: span, font: font)
      for rect in rects {
        if rect.insetBy(dx: -3, dy: -2).contains(point) {
          return (span, rect)
        }
      }
    }
    return nil
  }
}
