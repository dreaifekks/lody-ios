import CoreText
import Litext
import LodyCore
import MarkdownParser
import MarkdownView
import UIKit

// Decorate parsed links, never regex-rewrite Markdown source (code fences and
// escaped text must remain literal). Sizing and visible views use this together.
final class FileMarkdownView: MarkdownTextView {
  private static let marker = "\u{F0000}lody-file:"
  private static let imageMarker = "\u{F0000}lody-image:"
  private static let htmlMarker = "\u{F0000}lody-html:"
  static let searchExcluded = NSAttributedString.Key("lody-search-excluded")
  static let imageSource = NSAttributedString.Key("lody-markdown-image-source")
  var onImage: ((String) -> Void)?

  // MarkdownView forwards the highlight's link payload from body and table labels.
  static func imageLinkSource(_ value: String) -> String? {
    guard value.hasPrefix(imageMarker) else { return nil }
    return String(value.dropFirst(imageMarker.count))
  }

  static func content(_ source: MarkdownContent, streaming: Bool = false, linkify: Bool = false) -> MarkdownContent {
    let ruby = MarkdownRuby.blocks(source.blocks)
    let rendered = streaming ? ruby : MarkdownMermaid.blocks(ruby)
    let linked = linkify ? linkified(rendered) : rendered
    let blocks = rewriteBlocks(linked)
    return MarkdownContent(blocks: blocks, rendered: source.rendered, highlightMaps: source.highlightMaps, locale: source.locale)
  }

  /// Walk parents first so explicit links and images keep their literal labels.
  private static func linkified(_ blocks: [MarkdownBlockNode]) -> [MarkdownBlockNode] {
    func inline(_ node: MarkdownInlineNode) -> [MarkdownInlineNode] {
      switch node {
      case .link, .image: return [node]
      case let .text(value):
        return ChatBareLinks.split(value).map { segment in
          if let href = segment.href { return .link(destination: href, children: [.text(segment.text)]) }
          return .text(segment.text)
        }
      case .code: return [node]
      default:
        var copy = node
        copy.children = node.children.flatMap(inline)
        return [copy]
      }
    }
    return blocks.rewrite { (block: MarkdownBlockNode) -> [MarkdownBlockNode] in
      switch block {
      case let .paragraph(content): return [.paragraph(content: content.flatMap(inline))]
      case let .heading(level, content): return [.heading(level: level, content: content.flatMap(inline))]
      case let .table(alignments, rows):
        return [.table(columnAlignments: alignments, rows: rows.map { row in
          RawTableRow(cells: row.cells.map { RawTableCell(content: $0.content.flatMap(inline)) })
        })]
      default: return [block]
      }
    }
  }

  private static func rewriteBlocks(_ blocks: [MarkdownBlockNode]) -> [MarkdownBlockNode] {
    blocks.map { block in
      switch block {
      case .blockquote(let children):
        return .blockquote(children: rewriteBlocks(children))
      case .bulletedList(let isTight, let items):
        return .bulletedList(isTight: isTight, items: items.map { RawListItem(children: rewriteBlocks($0.children)) })
      case .numberedList(let isTight, let start, let items):
        return .numberedList(isTight: isTight, start: start, items: items.map { RawListItem(children: rewriteBlocks($0.children)) })
      case .taskList(let isTight, let items):
        return .taskList(isTight: isTight, items: items.map {
          RawTaskListItem(isCompleted: $0.isCompleted, children: rewriteBlocks($0.children))
        })
      case .codeBlock:
        return block
      case .paragraph(let content):
        return .paragraph(content: rewriteInlines(content, insideLink: false, depth: 0))
      case .heading(let level, let content):
        return .heading(level: level, content: rewriteInlines(content, insideLink: false, depth: 0))
      case .table(let alignments, let rows):
        return .table(columnAlignments: alignments, rows: rows.map { row in
          RawTableRow(cells: row.cells.map { RawTableCell(content: rewriteInlines($0.content, insideLink: false, depth: 0)) })
        })
      case .thematicBreak:
        return block
      }
    }
  }

  private static func rewriteInlines(_ nodes: [MarkdownInlineNode], insideLink: Bool, depth: Int) -> [MarkdownInlineNode] {
    var result: [MarkdownInlineNode] = []
    result.reserveCapacity(nodes.count)
    var index = 0
    while index < nodes.count {
      let node = nodes[index]
      switch node {
      case .text, .softBreak, .lineBreak, .math:
        result.append(node)
      case .image(let source, _):
        result.append(.text(imageMarker + source))
      case .html(let source):
        result.append(.text(htmlMarker + source))
      case .emphasis(let children):
        result.append(.emphasis(children: rewriteInlines(children, insideLink: insideLink, depth: depth)))
      case .strong(let children):
        result.append(.strong(children: rewriteInlines(children, insideLink: insideLink, depth: depth)))
      case .strikethrough(let children):
        result.append(.strikethrough(children: rewriteInlines(children, insideLink: insideLink, depth: depth)))
      case .code(let code):
        if insideLink {
          result.append(.code(code))
        } else if let path = ChatFileLink.markdownCode(code) {
          // Inline code that is exactly one Markdown file path reads as a file link, as on Web.
          result.append(.link(destination: path, children: [.text(marker + path), .text(code)]))
        } else if let url = ChatWebLink.inlineCodeURL(code) {
          result.append(.link(destination: url, children: [.code(code)]))
        } else {
          result.append(.code(code))
        }
      case .link(let destination, let children):
        if insideLink {
          result.append(contentsOf: rewriteInlines(children, insideLink: true, depth: depth))
        } else if children.count == 1, case let .text(label) = children[0],
                  ChatWebLink.isBareAutolink(destination: destination, label: label) {
          let nextText: String?
          if index + 1 < nodes.count, case let .text(value) = nodes[index + 1] {
            nextText = value
          } else {
            nextText = nil
          }
          let handled = rewriteBareAutolink(destination: destination, label: label, nextText: nextText, depth: depth)
          result.append(contentsOf: handled.nodes)
          if let remainingNext = handled.remainingNextText {
            index += 1
            if !remainingNext.isEmpty {
              result.append(.text(remainingNext))
            }
          }
        } else {
          let rewrittenChildren = rewriteInlines(children, insideLink: true, depth: depth)
          if ChatFileLink(destination) != nil {
            result.append(.link(destination: destination, children: [.text(marker + destination)] + rewrittenChildren))
          } else {
            result.append(.link(destination: destination, children: rewrittenChildren))
          }
        }
      }
      index += 1
    }
    return result
  }

  private struct BareAutolinkRewrite {
    let nodes: [MarkdownInlineNode]
    /// Non-nil when the immediately following `.text` sibling was partially or fully consumed.
    let remainingNextText: String?
  }

  private static func rewriteBareAutolink(
    destination: String,
    label: String,
    nextText: String?,
    depth: Int
  ) -> BareAutolinkRewrite {
    if depth < 32, let split = ChatWebLink.splitBareAutolink(destination: destination, label: label) {
      let leading: MarkdownInlineNode
      if ChatWebLink.isLoopbackURL(split.destination) {
        leading = .text(split.label)
      } else {
        leading = .link(destination: split.destination, children: [.text(split.label)])
      }

      if let nextText,
         let merged = mergeClosingDelimiters(trailing: split.trailing, nextText: nextText) {
        let reparsed = parseInlineSuffix(merged.combined)
        if reparsed.contains(where: isFormattedInlineNode) {
          let rewrittenSuffix = rewriteInlines(reparsed, insideLink: false, depth: depth + 1)
          return BareAutolinkRewrite(nodes: [leading] + rewrittenSuffix, remainingNextText: merged.remainder)
        }
      }

      let suffixNodes: [MarkdownInlineNode]
      if needsInlineSuffixReparse(split.trailing) {
        let parsed = parseInlineSuffix(split.trailing)
        suffixNodes = rewriteInlines(parsed, insideLink: false, depth: depth + 1)
      } else {
        suffixNodes = [.text(split.trailing)]
      }
      return BareAutolinkRewrite(nodes: [leading] + suffixNodes, remainingNextText: nil)
    }

    if ChatWebLink.isLoopbackURL(destination) {
      return BareAutolinkRewrite(nodes: [.text(label)], remainingNextText: nil)
    }
    return BareAutolinkRewrite(nodes: [.link(destination: destination, children: [.text(label)])], remainingNextText: nil)
  }

  private static func needsInlineSuffixReparse(_ value: String) -> Bool {
    if value.contains("://") || value.lowercased().contains("www.") { return true }
    for character in value {
      switch character {
      case "*", "_", "~", "`", "[", "<", "\\": return true
      default: continue
      }
    }
    return false
  }

  private static func isFormattedInlineNode(_ node: MarkdownInlineNode) -> Bool {
    switch node {
    case .strong, .emphasis, .strikethrough, .code, .link: return true
    default: return false
    }
  }

  private static func parseInlineSuffix(_ source: String) -> [MarkdownInlineNode] {
    guard !source.isEmpty else { return [] }
    guard !source.contains(where: \.isNewline) else { return [.text(source)] }
    let parsed = MarkdownParser().parse(source)
    guard parsed.mathContext.isEmpty,
          parsed.document.count == 1,
          case let .paragraph(children) = parsed.document[0] else {
      return [.text(source)]
    }
    let cleaned = children.filter { node in
      if case let .text(text) = node { return !text.isEmpty }
      return true
    }
    return cleaned.isEmpty ? [.text(source)] : cleaned
  }

  /// Recover inline delimiters (`**`, `*`, `~~`, `~`, `__`, `_`, backticks) that `cmark-gfm`
  /// split across an autolink boundary by consuming only through the matching closer in `nextText`.
  private static func mergeClosingDelimiters(
    trailing: String,
    nextText: String
  ) -> (combined: String, remainder: String)? {
    let expectedClosers = unclosedInlineDelimiters(in: trailing)
    guard !expectedClosers.isEmpty, !nextText.isEmpty else { return nil }
    var cursor = nextText.startIndex
    for delimiter in expectedClosers.reversed() {
      guard nextText[cursor...].hasPrefix(delimiter) else {
        return nil
      }
      cursor = nextText.index(cursor, offsetBy: delimiter.count)
    }
    return (trailing + nextText[..<cursor], String(nextText[cursor...]))
  }

  private static func unclosedInlineDelimiters(in value: String) -> [String] {
    var stack: [String] = []
    var index = value.startIndex
    while index < value.endIndex {
      let current = value[index]
      if current == "\\" {
        let escaped = value.index(after: index)
        index = escaped < value.endIndex ? value.index(after: escaped) : escaped
        continue
      }
      if current == "`" {
        var runEnd = index
        while runEnd < value.endIndex && value[runEnd] == "`" {
          runEnd = value.index(after: runEnd)
        }
        let ticks = String(value[index..<runEnd])
        if let close = findExactBacktickRun(ticks, in: value, from: runEnd) {
          index = close.upperBound
          continue
        }
        return [ticks]
      }
      if current == "*" || current == "~" || current == "_" {
        var runEnd = index
        while runEnd < value.endIndex && value[runEnd] == current {
          runEnd = value.index(after: runEnd)
        }
        let count = value.distance(from: index, to: runEnd)
        if current == "_" {
          let precededByWord = index > value.startIndex && isWordCharacter(value[value.index(before: index)])
          let followedByWord = runEnd < value.endIndex && isWordCharacter(value[runEnd])
          if precededByWord && followedByWord {
            index = runEnd
            continue
          }
        }
        if current == "~" {
          if count == 1 || count == 2 {
            toggleDelimiter(String(repeating: "~", count: count), in: &stack)
          }
        } else {
          var remaining = count
          while remaining >= 2 {
            toggleDelimiter(String(repeating: current, count: 2), in: &stack)
            remaining -= 2
          }
          if remaining == 1 {
            toggleDelimiter(String(current), in: &stack)
          }
        }
        index = runEnd
        continue
      }
      index = value.index(after: index)
    }
    return stack
  }

  private static func toggleDelimiter(_ token: String, in stack: inout [String]) {
    if stack.last == token {
      stack.removeLast()
    } else {
      stack.append(token)
    }
  }

  private static func isWordCharacter(_ character: Character) -> Bool {
    character.isLetter || character.isNumber
  }

  private static func findExactBacktickRun(
    _ ticks: String,
    in value: String,
    from start: String.Index
  ) -> Range<String.Index>? {
    let targetLength = ticks.count
    var index = start
    while index < value.endIndex {
      if value[index] == "`" {
        var end = index
        while end < value.endIndex && value[end] == "`" {
          end = value.index(after: end)
        }
        if value.distance(from: index, to: end) == targetLength {
          return index..<end
        }
        index = end
      } else {
        index = value.index(after: index)
      }
    }
    return nil
  }

  override func layoutSubviews() {
    MarkdownMermaid.resize(textLabelView, width: bounds.width)
    super.layoutSubviews()
    ChatTableViewport.apply(to: self)
    ChatContextViewProbe.record(self)
    MarkdownMermaid.record(self)
  }

  override func boundingSize(for width: CGFloat) -> CGSize {
    MarkdownMermaid.resize(textLabelView, width: width)
    return super.boundingSize(for: width)
  }

  override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
    guard !isHidden, alpha > 0.01, isUserInteractionEnabled else { return nil }
    for table in ChatTableViewport.tables(in: self) {
      let local = table.convert(point, from: self)
      if table.bounds.contains(local), let hit = table.hitTest(local, with: event) { return hit }
    }
    return super.hitTest(point, with: event)
  }

  override func decorate(inlineText text: NSAttributedString, theme: MarkdownTheme) -> NSAttributedString {
    if let diagram = MarkdownMermaid.attachment(text.string, label: textLabelView, traits: traitCollection) {
      return diagram.attributedString(attributes: [.font: theme.fonts.body])
    }
    if let ruby = MarkdownRuby.decode(text.string) {
      // The marker starts with a private-use glyph, whose cached fallback is LastResort.
      var attributes: [NSAttributedString.Key: Any] = [.font: theme.fonts.body, .foregroundColor: theme.colors.body]
      if !ruby.reading.isEmpty {
        attributes[NSAttributedString.Key(kCTRubyAnnotationAttributeName as String)] =
          CTRubyAnnotationCreateWithAttributes(.auto, .auto, .before, ruby.reading as CFString,
            [kCTRubyAnnotationSizeFactorAttributeName: 0.5] as CFDictionary)
      }
      return NSAttributedString(string: ruby.base, attributes: attributes)
    }
    for prefix in [Self.imageMarker, Self.htmlMarker] where text.string.hasPrefix(prefix) {
      let source = String(text.string.dropFirst(prefix.count))
      var attributes: [NSAttributedString.Key: Any] = [Self.searchExcluded: true]
      if prefix == Self.imageMarker {
        let link = onImage == nil ? source : Self.imageMarker + source
        attributes.merge([.link: link, Self.imageSource: source, .font: theme.fonts.body, .foregroundColor: theme.colors.body]) { _, new in new }
      } else {
        attributes.merge([.font: theme.fonts.codeInline, .foregroundColor: theme.colors.code,
          .backgroundColor: theme.colors.codeBackground.withAlphaComponent(0.05)]) { _, new in new }
      }
      return NSAttributedString(string: source, attributes: attributes)
    }
    guard text.string.hasPrefix(Self.marker) else { return text }
    let href = String(text.string.dropFirst(Self.marker.count))
    guard let target = ChatFileLink(href) else { return text }
    let icon = FileLinkButton(type: .system)
    icon.setImage(MaterialFileIcon.image(for: target.path), for: .normal)
    icon.imageView?.contentMode = .scaleAspectFit
    icon.tintColor = .lodyAccent
    icon.accessibilityLabel = (target.path as NSString).lastPathComponent
    icon.addAction(UIAction { [weak self] _ in
      self?.linkHandler?(.string(href), NSRange(location: 0, length: 0), .zero)
    }, for: .touchUpInside)
    let attachment = TextLabel.Attachment()
    attachment.size = CGSize(width: theme.fonts.body.pointSize + 5, height: theme.fonts.body.pointSize)
    attachment.view = icon
    let result = NSMutableAttributedString(attributedString: attachment.attributedString(attributes: text.attributes(at: 0, effectiveRange: nil)))
    // The run delegate supplies the icon's width; no placeholder glyph is drawn.
    result.replaceCharacters(in: NSRange(location: 0, length: result.length), with: "\u{200B}")
    return result
  }

  func fileActions(_ content: MarkdownContent) -> [UIAccessibilityCustomAction] {
    func inlineNodes(_ blocks: [MarkdownBlockNode]) -> [MarkdownInlineNode] {
      blocks.flatMap { block in
        switch block {
        case .paragraph(let content), .heading(_, let content): return content
        case .table(_, let rows): return rows.flatMap { $0.cells.flatMap(\.content) }
        default: return inlineNodes(block.children)
        }
      }
    }
    // Read the parsed content, including tables and the latest streamed links,
    // rather than the label's previous frame while throttled rendering catches up.
    return MarkdownMermaid.actions(content.blocks) + inlineNodes(content.blocks).collect { node -> [UIAccessibilityCustomAction] in
      if case let .text(value) = node, value.hasPrefix(Self.imageMarker), self.onImage != nil {
        let source = String(value.dropFirst(Self.imageMarker.count))
        let label = String.localizedStringWithFormat(String(localized: "native.chat.image.label", bundle: .lody), source)
          + " · " + String(localized: "native.chat.image.openPreview", bundle: .lody)
        return [UIAccessibilityCustomAction(name: label) { [weak self] _ in
          self?.onImage?(source)
          return true
        }]
      }
      guard case let .link(href, children) = node else { return [] }
      let label = Self.visibleLinkLabel(children)
      let name: String
      if let target = ChatFileLink(href) {
        name = label.isEmpty ? (target.path as NSString).lastPathComponent : label
      } else if ChatWebLink.openableURL(href) != nil || SessionLink(href) != nil || AppLink.parse(href) != nil {
        name = label.isEmpty ? href : label
      } else {
        return []
      }
      return [UIAccessibilityCustomAction(name: name) { [weak self] _ in
        self?.linkHandler?(.string(href), NSRange(location: 0, length: 0), .zero)
        return true
      }]
    }
  }

  private static func visibleLinkLabel(_ children: [MarkdownInlineNode]) -> String {
    children.collect { child -> [String] in
      switch child {
      case .text(let text):
        if text.hasPrefix(Self.marker) || text.hasPrefix(Self.imageMarker) || text.hasPrefix(Self.htmlMarker) {
          return []
        }
        if let ruby = MarkdownRuby.decode(text) {
          return [ruby.base]
        }
        return [text]
      case .code(let text):
        return [text]
      case .softBreak, .lineBreak:
        return [" "]
      case .math(let content, _):
        return [content]
      default:
        return []
      }
    }.joined().trimmingCharacters(in: .whitespacesAndNewlines)
  }

}

@MainActor
enum ChatTableViewport {
  static func apply(to root: UIView) {
    for table in tables(in: root) { configure(table) }
  }

  static func markdown(from view: UIView) -> FileMarkdownView? {
    var current: UIView? = view
    while let node = current {
      if let markdown = node as? FileMarkdownView { return markdown }
      current = node.superview
    }
    return nil
  }

  static func isTable(_ view: UIView) -> Bool {
    let name = NSStringFromClass(type(of: view))
    return name.contains("TableView") && !(view is UITableView)
  }

  static func isCode(_ view: UIView) -> Bool {
    NSStringFromClass(type(of: view)).hasSuffix("CodeView")
  }

  static func tables(in view: UIView) -> [UIView] {
    var found: [UIView] = []
    if isTable(view) { found.append(view) }
    for subview in view.subviews { found += tables(in: subview) }
    return found
  }

  static func codeLabels(in root: UIView) -> [TextLabelView] {
    var found: [TextLabelView] = []
    func walk(_ view: UIView, insideCode: Bool) {
      if insideCode, let label = view as? TextLabelView, label.isSelectable {
        found.append(label)
        return
      }
      let next = insideCode || isCode(view)
      for subview in view.subviews { walk(subview, insideCode: next) }
    }
    walk(root, insideCode: false)
    return found
  }

  static func selectionGroups(in root: UIView) -> [TextSelectionGroup] {
    var groups: [TextSelectionGroup] = []
    var seen = Set<ObjectIdentifier>()
    func firstGroup(in view: UIView) -> TextSelectionGroup? {
      if let label = view as? TextLabelView, let group = label.selectionGroup { return group }
      for subview in view.subviews {
        if let group = firstGroup(in: subview) { return group }
      }
      return nil
    }
    for table in tables(in: root) {
      guard let group = firstGroup(in: table) else { continue }
      if seen.insert(ObjectIdentifier(group)).inserted { groups.append(group) }
    }
    return groups
  }

  static func scroll(in table: UIView) -> UIScrollView? {
    table.subviews.compactMap { $0 as? UIScrollView }.first
  }

  static func contentSpan(_ scroll: UIScrollView) -> CGFloat {
    let frames = scroll.subviews.filter { !($0 is UIImageView) }.map(\.frame)
    guard let minX = frames.map(\.minX).min(), let maxX = frames.map(\.maxX).max() else {
      return scroll.contentSize.width
    }
    return max(0, maxX - minX)
  }

  static func configure(_ table: UIView) {
    guard table.window != nil, let scroll = scroll(in: table) else { return }
    // MarkdownView owns the viewport and its selection-aware clipping mask.
    // Widening just the scroller lets text escape the stationary table border.
    scroll.contentInsetAdjustmentBehavior = .never
    scroll.isDirectionalLockEnabled = true
    scroll.accessibilityIdentifier = "markdown-table-scroll"
    watch(scroll)
    dump()
  }

  static func watch(_ scroll: UIScrollView) {
    guard LodyUIVerify.enabled else { return }
    let id = ObjectIdentifier(scroll)
    if offsetWatches[id] == nil {
      offsetWatches[id] = scroll.observe(\.contentOffset, options: [.new]) { _, _ in
        MainActor.assumeIsolated { dump() }
      }
    }
    guard timer == nil else { return }
    timer = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: true) { _ in
      MainActor.assumeIsolated { dump() }
    }
  }

  static func dump() {
    guard LodyUIVerify.enabled else { return }
    guard let window = UIApplication.shared.connectedScenes
      .compactMap({ $0 as? UIWindowScene })
      .flatMap(\.windows)
      .first(where: \.isKeyWindow)
    else { return }
    var rows: [[String: Double]] = []
    var labels: [[String: Any]] = []
    var systemSelections: [[String: Any]] = []
    var customHandles = 0
    func walk(_ view: UIView) {
      if let handle = view as? SelectionHandle, !handle.isHidden, handle.window === window {
        customHandles += 1
      }
      if #available(iOS 17.0, *) {
        for interaction in view.interactions.compactMap({ $0 as? UITextSelectionDisplayInteraction }) where interaction.isActivated {
          let handles = interaction.handleViews.filter { !$0.isHidden && $0.window === window }
          guard !handles.isEmpty else { continue }
          systemSelections.append([
            "handles": handles.map { handle in
              let frame = handle.convert(handle.bounds, to: window)
              return ["x": frame.minX, "y": frame.minY, "width": frame.width, "height": frame.height]
            },
            "rectCount": interaction.highlightView.selectionRects.count,
          ])
        }
      }
      if let label = view as? TextLabelView {
        let frame = label.convert(label.bounds, to: window)
        var item: [String: Any] = ["text": label.attributedText.string,
          "x": frame.minX, "y": frame.minY, "width": frame.width, "height": frame.height]
        if let range = label.selectionRange {
          item["selected"] = label.selectedPlainText() ?? ""
          item["rects"] = label.textLayout.rects(for: range).map { rect in
            let box = label.convert(label.viewRect(fromLayoutRect: rect), to: window)
            return ["x": box.minX, "y": box.minY, "width": box.width, "height": box.height]
          }
        }
        labels.append(item)
      }
      if let scroll = view as? UIScrollView, scroll.accessibilityIdentifier == "markdown-table-scroll" {
        let frame = scroll.convert(scroll.bounds, to: window)
        let tableFrame = scroll.superview.map { $0.convert($0.bounds, to: window) } ?? frame
        rows.append([
          "x": Double(frame.minX),
          "y": Double(frame.minY),
          "width": Double(frame.width),
          "height": Double(frame.height),
          "offsetX": Double(scroll.contentOffset.x),
          "contentWidth": Double(scroll.contentSize.width),
          "boundsWidth": Double(scroll.bounds.width),
          "naturalWidth": Double(contentSpan(scroll)),
          "tableWidth": Double(scroll.bounds.width),
          "borderX": Double(tableFrame.minX),
          "borderWidth": Double(tableFrame.width),
          "contentLeft": Double(scroll.subviews.filter { !($0 is UIImageView) }.map(\.frame.minX).min() ?? 0),
        ])
      }
      for subview in view.subviews { walk(subview) }
    }
    walk(window)
    let selectionURL = FileManager.default.temporaryDirectory.appendingPathComponent("lody-markdown-selection.json")
    try? JSONSerialization.data(withJSONObject: labels).write(to: selectionURL, options: .atomic)
    let displayURL = FileManager.default.temporaryDirectory.appendingPathComponent("lody-system-selection.json")
    try? JSONSerialization.data(withJSONObject: ["displays": systemSelections, "customHandles": customHandles]).write(to: displayURL, options: .atomic)
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("lody-table-bleed.json")
    guard let data = try? JSONSerialization.data(withJSONObject: rows) else { return }
    try? data.write(to: url, options: .atomic)
  }

  private static var offsetWatches: [ObjectIdentifier: NSKeyValueObservation] = [:]
  private static var timer: Timer?
}

@MainActor
enum ChatContextViewProbe {
  static func checkHitTesting() {
    guard LodyUIVerify.enabled else { return }
    let store = ChatMarkdownStore(traits: .current)
    let row = ChatRow(id: "hit-test", entryID: "hit-test", kind: "text", text: "Folded process text")
    let markdown = store.view(id: row.id, text: row.text, secondary: false, streaming: false, width: 300)
    let cell = ChatMarkdownCell(frame: CGRect(x: 0, y: 0, width: 320, height: 80))
    cell.configure(row, markdown: markdown)
    cell.layoutIfNeeded()
    let point = CGPoint(x: 30, y: 20)
    var checks: [String: Bool] = [:]
    // UIKit can keep a deleted cell in its reuse pool with its old text attached.
    let host = UIView(frame: cell.frame)
    let button = UIButton(frame: host.bounds)
    host.addSubview(button)
    host.addSubview(cell)
    checks["visibleTextReceivesTouch"] = host.hitTest(point, with: nil)?.isDescendant(of: markdown) == true
    cell.isHidden = true
    checks["hiddenCellPassesToButton"] = host.hitTest(point, with: nil) === button
    cell.isHidden = false
    cell.alpha = 0
    checks["transparentCellPassesToButton"] = host.hitTest(point, with: nil) === button
    cell.alpha = 1
    cell.isUserInteractionEnabled = false
    checks["disabledCellPassesToButton"] = host.hitTest(point, with: nil) === button
    cell.isUserInteractionEnabled = true
    for (name, view) in [("markdown", markdown as UIView), ("block", markdown.subviews[0])] {
      let local = view.convert(point, from: cell)
      view.isHidden = true
      checks[name + "Hidden"] = view.hitTest(local, with: nil) == nil
      view.isHidden = false
      view.alpha = 0
      checks[name + "Transparent"] = view.hitTest(local, with: nil) == nil
      view.alpha = 1
      view.isUserInteractionEnabled = false
      checks[name + "Disabled"] = view.hitTest(local, with: nil) == nil
      view.isUserInteractionEnabled = true
    }
    let next = ChatMarkdownCell(frame: cell.frame)
    next.configure(row, markdown: markdown)
    next.layoutIfNeeded()
    checks["oldCellCannotReachReparentedText"] = cell.hitTest(point, with: nil)?.isDescendant(of: markdown) != true
    let source = "Before <ruby>Tokyo<rt>toh-kee-oh</rt></ruby> after"
    for streaming in [false, true] {
      let rendered = store.view(id: "ruby", text: source, secondary: false, streaming: streaming, width: 300)
      let label = (rendered.subviews.first as! FileMarkdownView).textLabelView
      let text = label.attributedText
      let range = (text.string as NSString).range(of: "Tokyo")
      var reading: String?
      if range.location != NSNotFound,
         let value = text.attribute(NSAttributedString.Key(kCTRubyAnnotationAttributeName as String), at: range.location, effectiveRange: nil) {
        reading = CTRubyAnnotationGetTextForPosition(value as! CTRubyAnnotation, .before) as String?
      }
      checks["rubyReading-\(streaming)"] = reading == "toh-kee-oh"
      checks["rubySelectableBase-\(streaming)"] = text.string.trimmingCharacters(in: .whitespacesAndNewlines) == "Before Tokyo after"
      checks["rubyHeight-\(streaming)"] = rendered.measuredHeight > store.height(id: "plain", text: "Before Tokyo after", secondary: false, streaming: streaming, width: 300)
    }
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("lody-markdown-hit-testing.json")
    try? JSONSerialization.data(withJSONObject: checks, options: .sortedKeys).write(to: url, options: .atomic)
  }

  static func checkInlineCode() {
    guard LodyUIVerify.enabled else { return }
    let store = ChatMarkdownStore(traits: .current)
    var checks: [String: Bool] = [:]
    for secondary in [false, true] {
      for streaming in [false, true] {
        let rendered = store.view(id: "inline-\(secondary)-\(streaming)",
          text: "Body `inline` and **`boldcode`** and [`linkedcode`](https://example.com)",
          secondary: secondary, streaming: streaming, width: 300)
        let text = (rendered.subviews.first as! FileMarkdownView).textLabelView.attributedText
        let bodyRange = (text.string as NSString).range(of: "Body")
        let bodyFont = text.attribute(.font, at: bodyRange.location, effectiveRange: nil) as? UIFont
        checks["bodySize-\(secondary)-\(streaming)"] = bodyFont?.pointSize == UIFont.dynamic(of: secondary ? 15 : 16, compatibleWith: .current).pointSize
        let heading = store.view(id: "heading-\(secondary)-\(streaming)", text: "## Heading",
          secondary: secondary, streaming: streaming, width: 300)
        let headingText = (heading.subviews.first as! FileMarkdownView).textLabelView.attributedText
        let headingFont = headingText.attribute(.font, at: 0, effectiveRange: nil) as? UIFont
        checks["headingSize-\(secondary)-\(streaming)"] = headingFont?.pointSize == UIFont.dynamic(of: secondary ? 17 : 18, compatibleWith: .current).pointSize
        for token in ["inline", "boldcode", "linkedcode"] {
          let range = (text.string as NSString).range(of: token)
          let key = "inline-\(token)-\(secondary)-\(streaming)"
          guard range.location != NSNotFound else { checks[key] = false; continue }
          let font = text.attribute(.font, at: range.location, effectiveRange: nil) as? UIFont
          let color = text.attribute(.foregroundColor, at: range.location, effectiveRange: nil) as? UIColor
          checks[key + "-bodySize"] = font != nil && font?.pointSize == bodyFont?.pointSize
          checks[key + "-monospaced"] = font?.fontDescriptor.symbolicTraits.contains(.traitMonoSpace) == true
          let expectedColor: UIColor
          if token == "linkedcode" {
            expectedColor = store.theme(secondary: secondary).colors.highlight
          } else {
            expectedColor = secondary ? .secondaryLabel : .lodyInlineCode
          }
          checks[key + "-color"] = color == expectedColor
        }
      }
    }
    let rendered = store.view(id: "fenced", text: "```\nfenced\n```", secondary: false, streaming: false, width: 300)
    func labels(_ view: UIView) -> [TextLabelView] {
      (view as? TextLabelView).map { [$0] } ?? view.subviews.flatMap { labels($0) }
    }
    let code = labels(rendered).first { $0.attributedText.string.contains("fenced") }?.attributedText
    checks["fencedColor"] = code?.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? UIColor == .lodyInk
    checks["fencedSize"] = (code?.attribute(.font, at: 0, effectiveRange: nil) as? UIFont)?.pointSize == store.theme.fonts.code.pointSize
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("lody-inline-code.json")
    try? JSONSerialization.data(withJSONObject: checks, options: .sortedKeys).write(to: url, options: .atomic)
  }

  static func record(_ markdown: UIView) {
    guard LodyUIVerify.enabled else { return }
    var grown: [String] = []
    for view in markdown.subviews {
      let name = NSStringFromClass(type(of: view))
      guard name.hasSuffix("CodeView") || ChatTableViewport.isTable(view) else { continue }
      for key in view.layer.animationKeys() ?? [] {
        guard let animation = view.layer.animation(forKey: key) as? CABasicAnimation,
          let path = animation.keyPath, path.hasPrefix("bounds") || path.hasPrefix("position") else { continue }
        grown.append("\(name) \(path) from \(String(describing: animation.fromValue)) frame \(view.frame)")
      }
    }
    guard !grown.isEmpty else { return }
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("lody-context-view-grown.json")
    let existing = (try? JSONSerialization.jsonObject(with: Data(contentsOf: url))) as? [String] ?? []
    try? JSONSerialization.data(withJSONObject: existing + grown).write(to: url, options: .atomic)
  }
}

private final class FileLinkButton: UIButton {
  override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
    bounds.insetBy(dx: min(0, (bounds.width - 44) / 2), dy: min(0, (bounds.height - 44) / 2)).contains(point)
  }
}

enum MaterialFileIcon {
  static func image(for path: String) -> UIImage? {
    let name = "material-\(ChatFileLink.iconName(for: path))"
    let image = UIImage(named: name, in: Bundle.main, compatibleWith: nil)
    return image?.withRenderingMode(.alwaysOriginal)
  }
}
