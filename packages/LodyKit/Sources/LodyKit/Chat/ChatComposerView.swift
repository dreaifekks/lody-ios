#if !LODY_SHARE_EXTENSION
import AnchoredOverlayKit
import AVFoundation
import Photos
#endif
import ChatKit
import EditorHistoryPlugin
import Lexical
import LexicalHTML
import LexicalLinkPlugin
import LexicalListPlugin
import LexicalMarkdown
import LodyDesignSystem
import UIKit
import UniformTypeIdentifiers

private struct ChatComposerState: Decodable {
  var mentionItems: [ChatMentionItem]?
  var actionBar: ChatActionBarState?
#if !LODY_SHARE_EXTENSION
  var usage: ChatSessionUsage?
#endif
  var editable = true
  var canSend = false
  var canMutateQueue: Bool?
  var sending = false
  var running: Bool?
  var canStop: Bool?
  var stopping: Bool?
  var controlling: Bool?
  var steerID: String?
  var steerInterrupts: Bool?
  var queuedMessageBehavior: String?
  var isPaSession: Bool?
  var notice = ""
  var quotaNotice: String?
  var reconnect = false
  var connection: String?
  var placeholder = String(localized: "native.chat.composer.placeholder", bundle: .lody)
}

struct ComposerPaste {
  let trial: RichPaste.Trial
  let plainText: String?

  var fileName: String { trial.source == .plain ? ChatAttachment.pastedTextName : "Text.md" }
  var fileText: String { trial.source == .plain ? plainText ?? trial.markdown : trial.markdown }
}

// The editor is only touched on the main actor; the trial runs on a headless peer.
private final class ComposerPasteJob: @unchecked Sendable {
  let editor: Editor
  let providers: [NSItemProvider]

  init(editor: Editor, providers: [NSItemProvider]) {
    self.editor = editor
    self.providers = providers
  }
}

final class ChatComposerInput: TextView {
  var onPasteItems: (([NSItemProvider]) -> Bool)?
  var onPasteLongText: ((ComposerPaste) -> Bool)?
  /// Return on a hardware keyboard sends, as on web; Shift-Return keeps inserting a line break.
  /// Software keyboards never deliver key commands, so their Return still types a newline.
  var onHardwareReturn: (() -> Void)?

  private lazy var hardwareReturnCommand: UIKeyCommand = {
    let command = UIKeyCommand(input: "\r", modifierFlags: [], action: #selector(hardwareReturn(_:)))
    command.wantsPriorityOverSystemBehavior = true
    return command
  }()

  override var keyCommands: [UIKeyCommand]? {
    (super.keyCommands ?? []) + [hardwareReturnCommand]
  }

  @objc private func hardwareReturn(_ sender: Any?) {
    onHardwareReturn?()
  }

  static func makeEditorView() -> LexicalView {
    let theme = Theme()
    theme.indentSize = 22.0
    theme.root = [.font: UIFont.dynamic(of: 17), .foregroundColor: UIColor.label]
    theme.code = [
      .paddingHead: 8.0, .paddingTail: -8.0,
      .codeBlockCustomDrawing: CodeBlockCustomDrawingAttributes(background: .secondarySystemFill, border: .separator, borderWidth: 0.5),
    ]
    theme.quote = [
      .paddingHead: 12.0,
      .quoteCustomDrawing: QuoteCustomDrawingAttributes(barColor: .separator, barWidth: 3, rounded: true, barInsets: .zero),
    ]
    setContentFonts(of: theme, body: UIFont.dynamic(of: 17))
    let history = EditorHistoryPlugin()
    let config = EditorConfig(theme: theme, plugins: [ListPlugin(), LinkPlugin(), MarkdownShortcutPlugin(), history])
    let view = LexicalView(editorConfig: config, featureFlags: FeatureFlags(), textViewType: ChatComposerInput.self)
    try? view.editor.registerNode(nodeType: .lodyReference, class: ChatReferenceNode.self)
    ChatReferenceNode.registerChipDrawing(in: view.editor)
    (view.textView as? ChatComposerInput)?.history = history
    return view
  }

  // Matches ChatMarkdownTheme's title font, which the transcript uses for every heading level.
  private static func setContentFonts(of theme: Theme, body: UIFont) {
    let code = UIFont.monospacedSystemFont(ofSize: body.pointSize, weight: .regular)
    theme.setValue(.text, forSubtype: TextNodeThemeSubtype.code, value: [.font: code, .backgroundColor: UIColor.tertiarySystemFill])
    theme.code?[.font] = code
    let font = UIFont.systemFont(ofSize: body.pointSize * 20 / 17, weight: .semibold)
    for tag in ["h1", "h2", "h3", "h4", "h5", "h6"] {
      theme.setValue(.heading, forSubtype: tag, value: [.font: font])
    }
  }

  private var history: EditorHistoryPlugin? {
    didSet {
      guard let undoManager = history?.undoManager else { return }
      for name in [Notification.Name.NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange] {
        NotificationCenter.default.addObserver(self, selector: #selector(historyDidChange), name: name, object: undoManager)
      }
    }
  }

  override var undoManager: UndoManager? {
    history?.undoManager ?? super.undoManager
  }

  @objc private func historyDidChange() {
    delegate?.textViewDidChange?(self)
  }

  override var font: UIFont? {
    didSet {
      guard let font, (editor.getTheme().root?[.font] as? UIFont) != font else { return }
      editor.getTheme().root?[.font] = font
      Self.setContentFonts(of: editor.getTheme(), body: font)
      try? editor.update { editor.dirtyType = .fullReconcile }
    }
  }

  /// A reference chip's label to the token the agent receives, for chips that show something
  /// friendlier than their token (an Agent Role reads "🧪 Reviewer" but sends `@role:<id>`).
  private(set) var labelledReferences: [String: String] = [:]

  /// The text sent: each labelled chip's token restored in place, chip by chip in order.
  var markdown: String {
    let legacy = labelledReferences
    let exporter = MarkdownExporter(transformers: [.textMatch { node, _, _ in
      guard let reference = node as? ChatReferenceNode else { return nil }
      return reference.referenceToken ?? legacy[reference.getTextContent()] ?? reference.getTextContent()
    }] + MarkdownExporter.gfm.transformers, escapesText: false, preservesNewlines: true)
    return (try? exporter.export(editor)) ?? (text ?? "")
  }

  /// The chips' UTF-16 ranges in `text`, so the sent bubble draws the same chips over the
  /// shown text before the runtime's own reference spans arrive.
  var chipReferences: [[String: Any]] {
    var result: [[String: Any]] = []
    textStorage.enumerateAttribute(.lodyReferenceChip, in: NSRange(location: 0, length: textStorage.length)) { value, range, _ in
      guard value != nil, range.length > 0 else { return }
      result.append(["start": range.location, "end": NSMaxRange(range), "kind": "mention"])
    }
    return result
  }

  /// The labels of the chips in the editor, in document order.
  private var referenceLabels: [String] {
    var labels: [String] = []
    try? editor.read {
      func collect(_ node: Node) {
        if let reference = node as? ChatReferenceNode { labels.append(reference.getTextContent()) }
        (node as? ElementNode)?.getChildren().forEach(collect)
      }
      getRoot().map(collect)
    }
    return labels
  }

  func hydrateReferences(_ items: [ChatMentionItem]) {
    let labels = Dictionary(items.filter { $0.kind == "session" || $0.kind == "role" }.map { item in
      (item.insertText ?? "@" + item.path, item.kind == "session" ? "@" + item.name : ChatRoleLabel(emoji: item.emoji ?? "🪼", name: item.name).text)
    }, uniquingKeysWith: { first, _ in first })
    var needsUpdate = false
    try? editor.read {
      func inspect(_ node: Node) {
        if let reference = node as? ChatReferenceNode {
          let token = reference.referenceToken ?? labelledReferences[reference.getTextContent()] ?? reference.getTextContent()
          if let label = labels[token], label != reference.getTextContent() { needsUpdate = true }
        }
        (node as? ElementNode)?.getChildren().forEach(inspect)
      }
      getRoot().map(inspect)
    }
    guard needsUpdate else { return }
    try? editor.update {
      func visit(_ node: Node) throws {
        if let reference = node as? ChatReferenceNode {
          let token = reference.referenceToken ?? labelledReferences[reference.getTextContent()] ?? reference.getTextContent()
          if let label = labels[token], label != reference.getTextContent() {
            let writable: ChatReferenceNode = try reference.getWritable()
            writable.referenceToken = token
            try writable.setText(label)
          }
        }
        for child in (node as? ElementNode)?.getChildren() ?? [] { try visit(child) }
      }
      if let root = getRoot() { try visit(root) }
    }
  }

  var serializedState: String? {
    text.isEmpty ? nil : try? editor.getEditorState().toJSON()
  }

  // Drafts persist the editor state; anything else is plain text from an older build.
  var draftEnvelope: String {
    guard let state = serializedState, let json = try? JSONSerialization.jsonObject(with: Data(state.utf8)) else { return text ?? "" }
    var envelope: [String: Any] = ["v": 1, "lexical": json]
    // Labelled chips keep their tokens across restores.
    if !labelledReferences.isEmpty { envelope["references"] = labelledReferences }
    guard let data = try? JSONSerialization.data(withJSONObject: envelope), let value = String(data: data, encoding: .utf8) else { return text ?? "" }
    return value
  }

  func restoreDraft(_ stored: String) {
    if let data = stored.data(using: .utf8), let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      object["v"] as? Int == 1, let lexical = object["lexical"], let state = try? JSONSerialization.data(withJSONObject: lexical),
      let json = String(data: state, encoding: .utf8), restore(state: json) {
      labelledReferences = (object["references"] as? [String: String]) ?? [:]
      return
    }
    text = stored
  }

  @discardableResult
  func restore(state json: String) -> Bool {
    guard let state = try? EditorState.fromJSON(json: json, editor: editor), (try? editor.setEditorState(state)) != nil else { return false }
    try? editor.update { _ = try getRoot()?.selectEnd() }
    return true
  }

  func appendParagraphs(_ value: String) {
    guard !text.isEmpty else {
      text = value
      return
    }
    try? editor.update {
      guard let root = getRoot() else { return }
      var last: ParagraphNode?
      for line in [""] + value.components(separatedBy: "\n") {
        let paragraph = createParagraphNode()
        if !line.isEmpty { try paragraph.append([createTextNode(text: line)]) }
        try root.append([paragraph])
        last = paragraph
      }
      _ = try last?.selectEnd()
    }
  }

  /// Inserts a reference chip over `range`. With a `label` the chip shows it and sends `token`.
  @discardableResult
  func insertReference(_ token: String, label: String? = nil, replacing range: NSRange) -> NodeKey? {
    insertSegments([ChatComposerSegment(text: label ?? token, token: label == nil ? nil : token, reference: true)], replacing: range).first
  }

  /// Inserts text and reference chips over `range` (a prompt shortcut's body, with its references
  /// as chips), then a space. Returns the inserted chips' node keys.
  @discardableResult
  func insertSegments(_ segments: [ChatComposerSegment], replacing range: NSRange) -> [NodeKey] {
    var keys: [NodeKey] = []
    try? editor.update {
      guard let selection = try getSelection() as? RangeSelection else { return }
      try selection.applyNativeSelection(NativeSelection(range: range, affinity: .forward))
      let nodes = try makeNodes(segments) + [createTextNode(text: " ")]
      _ = try selection.insertNodes(nodes: nodes, selectStart: false)
      keys = nodes.compactMap { ($0 as? ChatReferenceNode)?.key }
    }
    delegate?.textViewDidChange?(self)
    return keys
  }

  /// Replaces one chip (still sending `token`) with `segments`, leaving the rest of the prompt
  /// and the caret where they are. False when the chip is gone (deleted, sent or replaced).
  @discardableResult
  func replaceReference(_ key: NodeKey, token: String, with segments: [ChatComposerSegment]) -> Bool {
    var replaced = false
    try? editor.update {
      guard let chip: ChatReferenceNode = getNodeByKey(key: key), chip.referenceToken == token,
            chip.getParent() != nil else { return }
      let selection = try getSelection() as? RangeSelection
      let caretOnChip = selection.map { $0.anchor.key == key || $0.focus.key == key } ?? false
      let label = chip.getTextContent()
      let nodes = try makeNodes(segments)
      guard let first = nodes.first else { return }
      var last = try chip.replace(replaceWith: first)
      for node in nodes.dropFirst() { last = try last.insertAfter(nodeToInsert: node) }
      if caretOnChip { _ = try last.selectNext(anchorOffset: 0, focusOffset: 0) }
      // The chip's label leaves the draft's references once no chip shows it.
      var shown = false
      func find(_ node: Node) {
        if let reference = node as? ChatReferenceNode, reference.getTextContent() == label { shown = true }
        (node as? ElementNode)?.getChildren().forEach(find)
      }
      getRoot().map(find)
      if !shown { labelledReferences[label] = nil }
      replaced = true
    }
    if replaced { delegate?.textViewDidChange?(self) }
    return replaced
  }

  private func makeNodes(_ segments: [ChatComposerSegment]) throws -> [Node] {
    var nodes: [Node] = []
    for segment in segments where !segment.text.isEmpty {
      if segment.reference {
        if let token = segment.token, token != segment.text { labelledReferences[segment.text] = token }
        let node = ChatReferenceNode(text: segment.text, key: nil)
        node.referenceToken = segment.token ?? segment.text
        nodes.append(node)
        continue
      }
      // A body's newlines become line breaks.
      let lines = segment.text.components(separatedBy: "\n")
      for (index, line) in lines.enumerated() {
        if index > 0 { nodes.append(createLineBreakNode()) }
        if !line.isEmpty { nodes.append(createTextNode(text: line)) }
      }
    }
    return nodes
  }

  var referenceTokens: [String] {
    var tokens: [String] = []
    try? editor.read {
      func collect(_ node: Node) {
        if let reference = node as? ChatReferenceNode { tokens.append(reference.getTextContent()) }
        (node as? ElementNode)?.getChildren().forEach(collect)
      }
      getRoot().map(collect)
    }
    return tokens
  }

  override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
    // While an input method is composing (pinyin, kana…), Return commits the candidate.
    if action == #selector(hardwareReturn(_:)) { return isEditable && markedTextRange == nil && onHardwareReturn != nil }
    if action == #selector(pastePlainText(_:)) { return isEditable && UIPasteboard.general.hasStrings }
    if action == #selector(paste(_:)), isEditable, UIPasteboard.general.numberOfItems > 0 { return true }
    return super.canPerformAction(action, withSender: sender)
  }

  override func canPaste(_ itemProviders: [NSItemProvider]) -> Bool {
    ChatAttachment.canPaste(itemProviders) || super.canPaste(itemProviders)
  }

  override func paste(itemProviders: [NSItemProvider]) {
    pasteContent(itemProviders, plainTextOnly: false)
  }

  override func paste(_ sender: Any?) {
    pasteContent(UIPasteboard.general.itemProviders, plainTextOnly: false)
  }

  @objc func pastePlainText(_ sender: Any?) {
    pastePlainText(from: UIPasteboard.general.itemProviders)
  }

  func pastePlainText(from providers: [NSItemProvider]) {
    pasteContent(providers, plainTextOnly: true)
  }

  private func pasteContent(_ providers: [NSItemProvider], plainTextOnly: Bool) {
    guard isEditable else { return }
    if !plainTextOnly, onPasteItems?(providers) == true { return }
    unmarkText()
    let job = ComposerPasteJob(editor: editor, providers: providers)
    let plain = plainTextOnly || ((try? RichPaste.gfm.prefersPlainText(in: editor)) ?? false)
    Task { @MainActor [weak self] in
      let sources = await PasteboardReader.sources(job.providers, plainTextOnly: plain)
      let trial = await Task.detached { try? RichPaste.gfm.trial(sources, for: job.editor) }.value
      guard let self, self.isEditable else { return }
      guard let trial else {
        if !plainTextOnly && sources.isEmpty { self.pasteProviders(providers) }
        return
      }
      let paste = ComposerPaste(trial: trial, plainText: sources.first { $0.kind == .plain }?.text)
      if !plainTextOnly, ChatAttachment.shouldPromotePastedText(trial.markdown), self.onPasteLongText?(paste) == true { return }
      self.insertPaste(paste)
    }
  }

  @discardableResult
  func insertPaste(_ paste: ComposerPaste, at location: Int? = nil) -> Bool {
    if let location { selectedRange = NSRange(location: min(location, (text as NSString).length), length: 0) }
    guard delegate?.textView?(self, shouldChangeTextIn: selectedRange, replacementText: paste.trial.markdown) != false,
      (try? RichPaste.gfm.insert(paste.trial, into: editor)) != nil
    else { return false }
    delegate?.textViewDidChange?(self)
    return true
  }

  private func pasteProviders(_ providers: [NSItemProvider]) {
    super.paste(itemProviders: providers)
  }
}

private final class ChatComposerProgressView: UIView {
  private static let rotationKey = "composer.loading.rotation"
  private let arc = CAShapeLayer()
  private var animating = false

  override init(frame: CGRect) {
    super.init(frame: frame)
    accessibilityIdentifier = "session-action-progress"
    isUserInteractionEnabled = false
    arc.fillColor = UIColor.clear.cgColor
    arc.strokeColor = UIColor.white.cgColor
    arc.lineCap = .round
    arc.lineWidth = 2.25
    layer.addSublayer(arc)
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(refreshAnimation),
      name: UIAccessibility.reduceMotionStatusDidChangeNotification,
      object: nil
    )
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override func didMoveToWindow() {
    super.didMoveToWindow()
    refreshAnimation()
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    arc.frame = bounds
    let inset = arc.lineWidth / 2
    arc.path = UIBezierPath(
      arcCenter: CGPoint(x: bounds.midX, y: bounds.midY),
      radius: max(0, min(bounds.width, bounds.height) / 2 - inset),
      startAngle: -.pi / 2,
      endAngle: .pi,
      clockwise: true
    ).cgPath
  }

  func startAnimating() {
    animating = true
    isHidden = false
    refreshAnimation()
  }

  func stopAnimating() {
    animating = false
    isHidden = true
    refreshAnimation()
  }

  @objc private func refreshAnimation() {
    let shouldAnimate = animating && !isHidden && window != nil && !UIAccessibility.isReduceMotionEnabled
    guard shouldAnimate else {
      layer.removeAnimation(forKey: Self.rotationKey)
      return
    }
    guard layer.animation(forKey: Self.rotationKey) == nil else { return }
    let rotation = CABasicAnimation(keyPath: "transform.rotation.z")
    rotation.fromValue = 0
    rotation.toValue = CGFloat.pi * 2
    rotation.duration = 0.8
    rotation.repeatCount = .infinity
    rotation.timingFunction = CAMediaTimingFunction(name: .linear)
    layer.add(rotation, forKey: Self.rotationKey)
  }
}

private enum ChatComposerActionMode {
  case send
  case save
  case loading
  case stop
  case dictate

  var color: UIColor {
    switch self {
    case .send, .save: LodyAccent.color
    case .loading: .systemGray
    case .stop: LodyAccent.color
    case .dictate: .clear
    }
  }

  var symbolTint: UIColor {
    switch self {
    case .send, .save, .stop: LodyAccent.foregroundColor
    case .dictate: .label
    case .loading: .white
    }
  }

  var symbolName: String {
    switch self {
    case .send, .loading: "arrow.up"
    case .save: "checkmark"
    case .stop: "stop.fill"
    case .dictate: "mic"
    }
  }

  var symbolConfiguration: UIImage.SymbolConfiguration {
    if self == .dictate { return UIImage.SymbolConfiguration(pointSize: 17, weight: .regular) }
    return UIImage.SymbolConfiguration(pointSize: 14, weight: .bold, scale: .medium)
  }
}

private final class ChatComposerActionVisual: UIView {
  private let content = UIView()
  private let symbol = UIImageView()
  private let progress = ChatComposerProgressView()
  private var mode: ChatComposerActionMode?

  override init(frame: CGRect) {
    super.init(frame: frame)
    accessibilityIdentifier = "session-action-visual"
    isUserInteractionEnabled = false
    layer.cornerCurve = .continuous
    content.accessibilityIdentifier = "session-action-content"
    content.isUserInteractionEnabled = false
    symbol.contentMode = .center
    symbol.tintColor = .white
    addSubview(content)
    content.addSubview(symbol)
    content.addSubview(progress)
    content.translatesAutoresizingMaskIntoConstraints = false
    symbol.translatesAutoresizingMaskIntoConstraints = false
    progress.translatesAutoresizingMaskIntoConstraints = false
    NSLayoutConstraint.activate([
      content.topAnchor.constraint(equalTo: topAnchor),
      content.bottomAnchor.constraint(equalTo: bottomAnchor),
      content.leadingAnchor.constraint(equalTo: leadingAnchor),
      content.trailingAnchor.constraint(equalTo: trailingAnchor),
      symbol.topAnchor.constraint(equalTo: content.topAnchor),
      symbol.bottomAnchor.constraint(equalTo: content.bottomAnchor),
      symbol.leadingAnchor.constraint(equalTo: content.leadingAnchor),
      symbol.trailingAnchor.constraint(equalTo: content.trailingAnchor),
      progress.centerXAnchor.constraint(equalTo: content.centerXAnchor),
      progress.centerYAnchor.constraint(equalTo: content.centerYAnchor),
      progress.widthAnchor.constraint(equalToConstant: 15),
      progress.heightAnchor.constraint(equalToConstant: 15),
    ])
    render(.send)
    NotificationCenter.default.addObserver(self, selector: #selector(refreshAccent), name: .lodyAppearanceDidChange, object: nil)
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override func layoutSubviews() {
    super.layoutSubviews()
    layer.cornerRadius = bounds.width / 2
  }

  @objc private func refreshAccent() {
    backgroundColor = mode?.color
    symbol.tintColor = mode?.symbolTint
  }

  func render(_ nextMode: ChatComposerActionMode) {
    guard mode != nextMode else { return }
    let shouldAnimate = mode != nil && window != nil
    mode = nextMode
    symbol.tintColor = nextMode.symbolTint
    guard shouldAnimate else {
      backgroundColor = nextMode.color
      applyContent(nextMode)
      return
    }

    let duration = UIAccessibility.isReduceMotionEnabled ? 0.18 : 0.2
    UIView.transition(
      with: content,
      duration: duration,
      options: [.transitionCrossDissolve, .beginFromCurrentState, .allowAnimatedContent]
    ) {
      self.applyContent(nextMode)
    }
    UIView.animate(
      withDuration: duration,
      delay: 0,
      options: [.beginFromCurrentState, .curveEaseInOut]
    ) {
      self.backgroundColor = nextMode.color
    }
    guard !UIAccessibility.isReduceMotionEnabled else { return }
    UIView.animateKeyframes(
      withDuration: duration,
      delay: 0,
      options: [.beginFromCurrentState, .calculationModeCubic]
    ) {
      UIView.addKeyframe(withRelativeStartTime: 0, relativeDuration: 0.45) {
        self.content.transform = CGAffineTransform(scaleX: 0.72, y: 0.72)
      }
      UIView.addKeyframe(withRelativeStartTime: 0.45, relativeDuration: 0.55) {
        self.content.transform = .identity
      }
    }
  }

  private func applyContent(_ mode: ChatComposerActionMode) {
    symbol.image = UIImage(systemName: mode.symbolName, withConfiguration: mode.symbolConfiguration)
    symbol.isHidden = mode == .loading
    if mode == .loading { progress.startAnimating() } else { progress.stopAnimating() }
  }
}

final class ChatComposerView: UIView, UITextViewDelegate {
  private let composer = UIVisualEffectView(effect: nil)
  private let inputSurface = UIVisualEffectView(effect: nil)
  private let editorView = ChatComposerInput.makeEditorView()
  private lazy var input = editorView.textView as! ChatComposerInput
  private let hint = UILabel()
  private let notice = UIButton(type: .system)
  private let quotaNotice = UILabel()
  private let send = UIButton(type: .system)
  private let sendVisual = ChatComposerActionVisual()
  private lazy var dictator = ComposerDictator(input: input) { [weak self] in
    self?.updateComposer()
    self?.scheduleDraftSave()
  }
  var dictation: ComposerDictating? {
    get { dictator.engine }
    set {
      dictator.cancel()
      dictator.engine = newValue
      updateComposer()
    }
  }
  private var offersDictation = false
  private let sendFeedback = UIImpactFeedbackGenerator(style: .medium)
  #if !LODY_SHARE_EXTENSION
  private let attachmentOverlay = AnchoredOverlayController()
  private lazy var attachmentPages = OverlayPages(controller: attachmentOverlay, transitionStyle: .blurredCrossfade)
  private weak var attachmentMenuView: ChatAttachmentMenuView?
  private weak var mcpSelectionView: ChatMcpSelectionView?
  #endif
  /// Per-turn MCP selection exposed in the `+` menu when the workspace has servers.
  var mcpState: ChatComposerMcpState? {
    didSet {
      guard mcpState != oldValue else { return }
      #if !LODY_SHARE_EXTENSION
      attachmentMenuView?.updateMcp(mcpState)
      if let mcpState, mcpState.hasServers {
        mcpSelectionView?.update(mcpState)
      } else if attachmentPages.pageID == "mcp" {
        attachmentPages.back()
      }
      #endif
    }
  }
  var onMcpSelectionChange: (([String]) -> Void)?
  private enum AttachmentPage { case photos, camera }
  private let attach = UIButton(type: .system)
  private var attachLeading: NSLayoutConstraint!
  private let sheetContent = UILayoutGuide()
  private var sheetContentBottom: NSLayoutConstraint!
  private let accessoryBar = UIView()
  private let modelButton = UIButton(type: .system)
  /// The collapsed one-line composer's run-config affordance: the agent mark beside
  /// Send. Tapping it opens the composer and then its model panel.
  private let collapsedMark = UIButton(type: .system)
  private let usageButton = UIButton(type: .system)
  private var usageWidth: NSLayoutConstraint!
#if !LODY_SHARE_EXTENSION
  private weak var usagePanel: ChatUsagePanel?
  var usageNow: () -> Date = Date.init
#endif
  private var movingAgentMark: UIImageView?
  private weak var optionsPopover: ChatComposerModelPanel?
  private let attachmentBar = ChatAttachmentBar()
  private let attachmentStack = ChatComposerAttachmentStack()
  var attachmentImportIdentity: @MainActor () -> String = { "" }
  var attachmentLimit: @MainActor () -> Int = { 16 }
  private var attachments: [ChatAttachment] = []
  /// Quote cards (web message quotes), in insertion order after the attachments.
  private var quotes: [ChatMessageQuote] = []
  /// Whether the conversation's computer delivers quotes (`protocolCapabilities.messageQuotes`).
  /// Unset means no: a card is never created or sent, so a quote is never sent as plain text.
  var quotesSupported: (() -> Bool)?
  private let filePicker = ChatAttachmentPicker()
  private let libraryPicker = ChatPhotoLibraryPicker()
  private var inputHeight: NSLayoutConstraint!
  private var accessoryHeight: NSLayoutConstraint!
  private var hintLeading: NSLayoutConstraint!
  private var hintTop: NSLayoutConstraint!
  private var noticeHeight: NSLayoutConstraint!
  private var quotaNoticeHeight: NSLayoutConstraint!
  private var quotaGap: NSLayoutConstraint!
  private var attachmentHeight: NSLayoutConstraint!
  private var attachmentTop: NSLayoutConstraint!
  /// Docked between the prompt and the keyboard (Notion-style); the prompt rises above it.
  private let mentionPanel = ChatMentionPanel(frame: .zero)
  private var separateMentionItems: [ChatMentionItem]?
  private var usesSeparateMentionItems = false
  private var activeMentionItems: [ChatMentionItem]? { usesSeparateMentionItems ? separateMentionItems : state.mentionItems }
  func setMentionItems(_ json: String) {
    usesSeparateMentionItems = true
    separateMentionItems = try? JSONDecoder().decode([ChatMentionItem].self, from: Data(json.utf8))
    updateComposer()
  }
  private let mentionButton = UIButton(type: .system)
  private let permissionButton = UIButton(type: .system)
  /// Web's mobile composer order after +: @, the run-config chip (assistant mark, model ·
  /// effort, fast), the permission shield. A stack, so hidden controls close their gap.
  private let controls = UIStackView()
  private var mentionHeight: NSLayoutConstraint!
  private let queueView = ChatQueueView()
  private var queueHeight: NSLayoutConstraint!
  private var queueGap: NSLayoutConstraint!
  private let queueEditBanner = ChatQueueEditBannerView()
  private var queueEditBannerHeight: NSLayoutConstraint!
#if !LODY_SHARE_EXTENSION
  private let paReplyBar = PaReplyBarView(frame: .zero)
  private var paReplyBarHeight: NSLayoutConstraint!
  private(set) var paReplyTo: ChatPaReplyTo?
  private var pendingPaReplyTo: ChatPaReplyTo?
  private var paDisplayName: String = "Hebi8"
  var onPaReplyClear: (() -> Void)?
#endif
  private var queueEdit: ChatComposerQueueEdit?
  private var queueEditSaving = false
  private var queueEditStash: (text: String, attachments: [ChatAttachment], state: String?, quotes: [ChatMessageQuote])?
  var editingQueueCid: String? { queueEdit?.cid }
  var isEditingQueuedMessage: Bool { queueEdit != nil }
  private let actionBar = ChatActionBarView(frame: .zero)
  var primaryActionAnchor: (view: UIView, rect: CGRect) {
    (actionBar, actionBar.primaryFrame.isEmpty ? CGRect(x: actionBar.bounds.maxX - ChatActionBarView.rowHeight, y: 0, width: ChatActionBarView.rowHeight, height: ChatActionBarView.rowHeight) : actionBar.primaryFrame)
  }
  private var actionBarHeight: NSLayoutConstraint!
  private var queuedDrafts: [ChatQueuedDraft] = []
  private var suppressedQueueHandoffIDs = Set<String>()
  var retiringQueueHeight: CGFloat { queuedDrafts.isEmpty ? queueView.panelHeight + queueGap.constant : 0 }
  private var state = ChatComposerState()
  private var composerOptions = ChatComposerOptions()
  private var composerExpanded = false
  var allowsFullScreen = false { didSet { updateComposer() } }
  /// Container whose bounds bound full-screen expansion, grabber drag, and dimming.
  /// Nil defaults to `superview` (when the composer sits directly inside the page view).
  weak var fullScreenContainer: UIView?
  /// Host chrome below the safe area (a page-owned header) that full screen must stay under.
  var fullScreenTopInset: CGFloat = 0 { didSet { if fullScreen { updateComposer() } } }
  /// Vertical room reserved above the composer while auto-growing inline (such as the new-chat
  /// context rows). When set, typing grows the input until the reserved content reaches the header
  /// instead of stopping at `maximumCollapsedHeight`; dragging the grabber still covers that room.
  var inlineTopReservedHeight: CGFloat? {
    didSet {
      guard oldValue != inlineTopReservedHeight else { return }
      updateComposer()
    }
  }
  /// Inline height (before full-screen drag/expansion) so hosts can anchor content above the
  /// composer at its inline top while full-screen expansion glides over it.
  private(set) var inlineTotalHeight: CGFloat = 64
  var isFullScreenActive: Bool { fullScreen || dragProgress != nil }
  var onBeginEditing: (() -> Void)?
  private var fullScreen = false
  private var fittedRoom: CGFloat?
  private var fittingRoom = false
  private let grabber = ChatComposerGrabber(frame: .zero)
  private var grabberHeight: NSLayoutConstraint!
  private var dragProgress: CGFloat?
  private var dragStart: CGFloat = 0
  private var dragDistance: CGFloat = 1
  private let fullScreenDim = UIView()
  private var pendingDraft: (text: String, attachments: [ChatAttachment], state: String?, quotes: [ChatMessageQuote])?
  private var sentStates: [String: String] = [:]
  var sendHandoff = true
  /// A pushed creation host keeps its keyboard edge until the destination replaces it.
  var dismissesKeyboardOnSend = true
  var autoFocus = false
  private var lastRestoreToken = 0
  private var hasInitialDraft = false
  private var hasInitialAttachments = false
  private var lastClearToken = 0
  var onSend: (([String: Any]) -> Void)?
  var prepareSend: (([String: Any]) -> Bool)?
  var relaying = false
  var previewBeforeSubmit: (() -> Bool)?
  var onStop: (() -> Void)?
  var onSteer: ((String) -> Void)?
  var onQueueAction: ((ChatQueueAction) -> Void)?
  var onQueueEditSave: (([String: Any]) -> Void)?
  var onQueueEditCancel: ((String) -> Void)?
  var guidesSubmission: Bool {
    if state.isPaSession == true { return state.running == true }
    return state.queuedMessageBehavior == "guide" && state.running == true && state.steerInterrupts != true
  }
  var queuesSubmission: Bool {
    if state.isPaSession == true { return false }
    return !guidesSubmission && (state.running == true || !queuedDrafts.isEmpty)
  }
  var onReconnect: (() -> Void)?
  var onPreview: ((String) -> Void)?
  var onMentionBrowse: (([String: String]) -> Void)?
  private var mentionResultID = ""
  private var mentionNeedsFocus = false
  var onComposerOptionChange: (([String: Any]) -> Void)?
  var onDraftChange: ((String) -> Void)?
  var onHeightChange: ((CGFloat) -> Void)?
  var displayError: String? { didSet { updateComposer() } }
  private var measuredWidth: CGFloat = 0
  /// Web's mobile composer card instead of the glass pill / keyboard sheet: always shows its
  /// controls row (+, the run-config chip, Send) and has no @ button. Set by the new-session page
  /// and the conversation.
  /// Card style: the run-config chip opens the host's sheet instead of the model popover.
  var onRunConfig: (() -> Void)?
  private var cardFocused = false
  var cardStyle = false {
    didSet {
      guard cardStyle != oldValue else { return }
      (surfaceLayout as? ChatComposerLiquidGlassSurfaceLayout)?.setCard(cardStyle)
      applyLaneInset()
      updateComposer()
    }
  }
  /// The conversation's card rests as one line — +, the prompt, the agent mark ⌄ and Send — and
  /// opens into the card (prompt over +, the run-config chip and Send) while editing.
  var restsCollapsed = false {
    didSet { if restsCollapsed != oldValue { updateComposer() } }
  }
  /// The card is open: always on the new-chat page; in a conversation while editing, and at
  /// rest while a typed draft remains, so the prompt keeps showing its lines.
  private var cardOpen: Bool { cardStyle && (!restsCollapsed || input.isFirstResponder || hasDraftText || queueEdit != nil) }
  private var hasDraftText: Bool { !input.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
  /// The action bar and queue line up with the resting surface's edges.
  private var laneInset: CGFloat { ChatComposerLiquidGlassSurfaceLayout.restInset(card: cardStyle) }
  private lazy var laneConstraints: [NSLayoutConstraint] = [
    queueView.leadingAnchor.constraint(equalTo: composer.leadingAnchor),
    queueView.trailingAnchor.constraint(equalTo: composer.trailingAnchor),
    actionBar.leadingAnchor.constraint(equalTo: composer.leadingAnchor),
    actionBar.trailingAnchor.constraint(equalTo: composer.trailingAnchor),
  ]
  private func applyLaneInset() {
    for constraint in laneConstraints { constraint.constant = constraint.firstAttribute == .leading ? laneInset : -laneInset }
  }
  private lazy var surfaceLayout: any ChatComposerSurfaceLayout = ChatComposerLiquidGlassSurfaceLayout(
    container: composer,
    inputSurface: inputSurface
  )

  func setInputIdentifier(_ id: String) { input.accessibilityIdentifier = id }

  func adoptConfiguration(from other: ChatComposerView) {
    state = other.state
    composerOptions = other.composerOptions
    separateMentionItems = other.separateMentionItems
    usesSeparateMentionItems = other.usesSeparateMentionItems
    queuedDrafts = other.queuedDrafts
    lastRestoreToken = other.lastRestoreToken
    lastClearToken = other.lastClearToken
    hasInitialDraft = true
    hasInitialAttachments = true
    updateComposerOptions()
    updateComposer()
  }

  var relayInputState: [String: Any] {
    ["focused": input.isFirstResponder, "selection": [input.selectedRange.location, input.selectedRange.length],
     "appearance": traitCollection.userInterfaceStyle.rawValue]
  }

  func attachScrollEdge(to scrollView: UIScrollView?) {
    if let scrollView { LodyScrollEdges.floatingControls(scrollView) }
    LodyScrollEdges.shape(self, around: scrollView, edge: .bottom)
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override func layoutSubviews() {
    super.layoutSubviews()
    if abs(input.bounds.width - measuredWidth) > 0.5 {
      measuredWidth = input.bounds.width
      updateComposer()
    }
  }

  override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
    super.traitCollectionDidChange(previousTraitCollection)
    // The agent mark in the model chip is drawn in resolved ink.
    if traitCollection.hasDifferentColorAppearance(comparedTo: previousTraitCollection), composerOptions.agentAsset != nil {
      updateComposerOptions()
    }
    guard previousTraitCollection?.preferredContentSizeCategory != traitCollection.preferredContentSizeCategory else { return }
    input.font = .dynamic(of: 17, compatibleWith: traitCollection)
    hint.font = input.font
    notice.titleLabel?.font = .dynamic(of: 13, compatibleWith: traitCollection)
    quotaNotice.font = .dynamic(of: 13, compatibleWith: traitCollection)
    updateComposer()
  }

  override init(frame: CGRect) {
    super.init(frame: frame)
    composer.backgroundColor = .clear
    input.backgroundColor = .clear
    input.font = .dynamic(of: 17)
    input.textColor = .label
    input.textContainerInset = UIEdgeInsets(top: 13, left: 16, bottom: 13, right: 46)
    input.delegate = self
    input.pasteConfiguration = UIPasteConfiguration(acceptableTypeIdentifiers: [UTType.item.identifier])
    input.onPasteItems = { [weak self] providers in
      guard let self, self.state.editable else { return false }
      let scope = self.attachmentImportIdentity()
      return ChatAttachment.paste(providers) { [weak self] picked in
        guard let self, self.attachmentImportIdentity() == scope else { ChatAttachment.discardImports(picked); return }
        self.addAttachments(picked)
      }
    }
    input.onPasteLongText = { [weak self] paste in
      self?.pasteLongText(paste) ?? false
    }
    input.onHardwareReturn = { [weak self] in self?.submitFromKeyboard() }
    input.accessibilityIdentifier = "session-input"
    input.accessibilityLabel = String(localized: "native.chat.composer.input", bundle: .lody)
    hint.text = state.placeholder
    hint.font = input.font
    hint.textColor = .placeholderText
    hint.isUserInteractionEnabled = false
    hint.isAccessibilityElement = false
    send.tintColor = .lodyAccent
    sendVisual.translatesAutoresizingMaskIntoConstraints = false
    send.addSubview(sendVisual)
    NSLayoutConstraint.activate([
      sendVisual.centerXAnchor.constraint(equalTo: send.centerXAnchor),
      sendVisual.centerYAnchor.constraint(equalTo: send.centerYAnchor),
      sendVisual.widthAnchor.constraint(equalToConstant: 30),
      sendVisual.heightAnchor.constraint(equalToConstant: 30),
    ])
    send.accessibilityLabel = String(localized: "native.chat.composer.send", bundle: .lody)
    send.accessibilityIdentifier = "session-send"
    send.addTarget(self, action: #selector(submit), for: .touchUpInside)
    NotificationCenter.default.addObserver(self, selector: #selector(appDidEnterBackground), name: UIApplication.didEnterBackgroundNotification, object: nil)
    attach.setImage(UIImage(systemName: "plus", withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .regular)), for: .normal)
    attach.configuration = .plain()
    attach.configuration?.cornerStyle = .capsule
    attach.tintColor = .label
    attach.accessibilityLabel = String(localized: "native.chat.composer.attach", bundle: .lody)
    attach.accessibilityIdentifier = "session-attach"
#if LODY_SHARE_EXTENSION
    attach.showsMenuAsPrimaryAction = true
    attach.menu = UIMenu(children: [
      UIAction(title: String(localized: "native.chat.composer.recentPhotos", bundle: .lody), image: UIImage(systemName: "photo")) { [weak self] _ in self?.presentRecentPhotos() },
      UIAction(title: String(localized: "native.chat.composer.takePhoto", bundle: .lody), image: UIImage(systemName: "camera")) { [weak self] _ in
        self?.presentAttachmentCamera()
      },
      UIAction(title: String(localized: "native.chat.composer.photoLibrary", bundle: .lody), image: UIImage(systemName: "photo.on.rectangle.angled")) { [weak self] _ in
        guard let self, let controller = self.presenter() else { return }
        self.libraryPicker.present(from: controller)
      },
      UIAction(title: String(localized: "native.chat.composer.files", bundle: .lody), image: UIImage(systemName: "folder")) { [weak self] _ in
        guard let self, let controller = self.presenter() else { return }
        self.filePicker.files(from: controller)
      },
    ])
#else
    attachmentOverlay.anchorTransition = .fade
    attach.addTarget(self, action: #selector(presentAttachments), for: .touchUpInside)
#endif
    modelButton.accessibilityIdentifier = "session-model"
    modelButton.addTarget(self, action: #selector(presentComposerOptions), for: .touchUpInside)
    collapsedMark.accessibilityIdentifier = "session-model-collapsed"
    collapsedMark.addTarget(self, action: #selector(openFromCollapsedMark), for: .touchUpInside)
    modelButton.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    filePicker.identity = { [weak self] in self?.attachmentImportIdentity() ?? "closed" }
    libraryPicker.identity = { [weak self] in self?.attachmentImportIdentity() ?? "closed" }
    filePicker.onPick = { [weak self] picked in self?.addAttachments(picked) }
    libraryPicker.onPick = { [weak self] picked in self?.addAttachments(picked) }
    attachmentBar.onPreview = { [weak self] id in
      if let quote = self?.quotes.first(where: { ChatAttachmentBar.quoteID($0) == id }) {
        self?.presentQuoteSheet(quote, editing: true)
        return
      }
      guard let self, let index = self.attachments.firstIndex(where: { $0.id == id }), let controller = self.presenter() else { return }
      controller.present(ChatAttachmentPreview(self.attachments, index: index), animated: true)
    }
    attachmentBar.onRemove = { [weak self] id in
      guard let self else { return }
      self.attachments.removeAll { $0.id == id }
      let removedQuote = self.quotes.contains { ChatAttachmentBar.quoteID($0) == id }
      self.quotes.removeAll { ChatAttachmentBar.quoteID($0) == id }
      self.attachmentBar.render(self.attachments, quotes: self.quotes, animatedRemoval: true)
      UIImpactFeedbackGenerator(style: .light).impactOccurred()
      self.updateComposer()
      if removedQuote { self.saveDraft() }
    }
    notice.titleLabel?.font = .dynamic(of: 13)
    notice.titleLabel?.numberOfLines = 0
    notice.addTarget(self, action: #selector(reconnect), for: .touchUpInside)
    quotaNotice.font = .dynamic(of: 13)
    quotaNotice.textColor = .secondaryLabel
    quotaNotice.numberOfLines = 0
    quotaNotice.accessibilityIdentifier = "session-free-turn-notice"
    mentionButton.setImage(UIImage(systemName: "at", withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .regular)), for: .normal)
    mentionButton.tintColor = .label
    mentionButton.accessibilityLabel = String(localized: "native.chat.mention.open", bundle: .lody)
    mentionButton.accessibilityIdentifier = "session-mention"
    mentionButton.addTarget(self, action: #selector(openMentions), for: .touchUpInside)
    permissionButton.setImage(UIImage(systemName: "shield.lefthalf.filled", withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .regular)), for: .normal)
    permissionButton.tintColor = .label
    permissionButton.accessibilityLabel = String(localized: "model.tab.permission", bundle: .lody)
    permissionButton.accessibilityIdentifier = "session-permission"
    permissionButton.showsMenuAsPrimaryAction = true
    grabber.onToggle = { [weak self] in self?.toggleFullScreen() }
    grabber.onPan = { [weak self] in self?.dragGrabber($0) }
    fullScreenDim.backgroundColor = UIColor.black.withAlphaComponent(0.22)
    fullScreenDim.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    fullScreenDim.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(toggleFullScreen)))
    mentionPanel.onChange = { [weak self] in self?.updateComposer() }
    attachmentBar.onHeightChange = { [weak self] in self?.updateComposer() }
    queueView.onHeightChange = { [weak self] in self?.updateComposer() }
    mentionPanel.onBrowse = { [weak self] in self?.onMentionBrowse?($0) }
    #if !LODY_SHARE_EXTENSION
    // Choosing a prompt shortcut writes its body (web); the Share Extension has no runtime.
    mentionPanel.loadShortcut = { id in try await PromptShortcutsController.body(id: id) }
    #endif
    addSubview(composer)
    composer.contentView.addSubview(queueView)
    queueView.onSteer = { [weak self] in self?.onSteer?($0) }
    queueView.onAction = { [weak self] in self?.onQueueAction?($0) }
    queueEditBanner.isHidden = true
    queueEditBanner.onCancel = { [weak self] in self?.cancelQueueEditFromUI() }
    queueEditBanner.onRemoveKept = { [weak self] in self?.removeKeptAttachment($0) }
    // Its own glass panel: it must not also contribute to the composer's merged glass.
    addSubview(actionBar)
    actionBar.onAction = { [weak self] in self?.onPreview?("bar:" + $0) }
    composer.contentView.addSubview(notice)
    composer.contentView.addSubview(quotaNotice)
    composer.contentView.addSubview(inputSurface)
    inputSurface.contentView.addLayoutGuide(sheetContent)
    sheetContentBottom = sheetContent.bottomAnchor.constraint(equalTo: inputSurface.contentView.bottomAnchor)
    NSLayoutConstraint.activate([
      sheetContent.topAnchor.constraint(equalTo: inputSurface.contentView.topAnchor),
      sheetContent.leadingAnchor.constraint(equalTo: inputSurface.contentView.leadingAnchor),
      sheetContent.trailingAnchor.constraint(equalTo: inputSurface.contentView.trailingAnchor),
      sheetContentBottom,
    ])
    controls.axis = .horizontal
    controls.alignment = .center
    controls.spacing = 0
    for view in [mentionButton, modelButton, permissionButton] { controls.addArrangedSubview(view) }
    // Above the composer's glass, on the keyboard: not part of the merged glass surface.
    addSubview(mentionPanel)
    for view in [queueEditBanner, attachmentBar, editorView, hint, accessoryBar, attach, attachmentStack, controls, collapsedMark, usageButton, send, grabber] {
      inputSurface.contentView.addSubview(view)
    }
    for view in [composer, mentionPanel, mentionButton, permissionButton, queueView, queueEditBanner, actionBar, inputSurface, attachmentStack, notice, attachmentBar, quotaNotice, editorView, hint, accessoryBar, send, attach, modelButton, controls, collapsedMark, usageButton, grabber] {
      view.translatesAutoresizingMaskIntoConstraints = false
    }
#if !LODY_SHARE_EXTENSION
    paReplyBar.translatesAutoresizingMaskIntoConstraints = false
    paReplyBar.onClear = { [weak self] in
      self?.setPaReplyTo(nil, paDisplayName: self?.paDisplayName ?? "Hebi8")
      self?.onPaReplyClear?()
    }
    inputSurface.contentView.addSubview(paReplyBar)
    paReplyBarHeight = paReplyBar.heightAnchor.constraint(equalToConstant: 0)
#endif
    usageWidth = usageButton.widthAnchor.constraint(equalToConstant: 0)
    usageWidth.isActive = true
    usageButton.isHidden = true
    usageButton.accessibilityIdentifier = "session-usage"
#if !LODY_SHARE_EXTENSION
    usageButton.addTarget(self, action: #selector(presentUsage), for: .touchUpInside)
#endif
    inputHeight = editorView.heightAnchor.constraint(equalToConstant: 48)
    accessoryHeight = accessoryBar.heightAnchor.constraint(equalToConstant: 0)
    hintLeading = hint.leadingAnchor.constraint(equalTo: editorView.leadingAnchor, constant: 21)
    hintTop = hint.topAnchor.constraint(equalTo: editorView.topAnchor, constant: 13)
    noticeHeight = notice.heightAnchor.constraint(equalToConstant: 0)
    quotaNoticeHeight = quotaNotice.heightAnchor.constraint(equalToConstant: 0)
    quotaGap = inputSurface.topAnchor.constraint(equalTo: quotaNotice.bottomAnchor)
    queueEditBannerHeight = queueEditBanner.heightAnchor.constraint(equalToConstant: 0)
    attachmentHeight = attachmentBar.heightAnchor.constraint(equalToConstant: 0)
    grabberHeight = grabber.heightAnchor.constraint(equalToConstant: 0)
#if !LODY_SHARE_EXTENSION
    attachmentTop = attachmentBar.topAnchor.constraint(equalTo: paReplyBar.bottomAnchor)
#else
    attachmentTop = attachmentBar.topAnchor.constraint(equalTo: queueEditBanner.bottomAnchor)
#endif
    queueHeight = queueView.heightAnchor.constraint(equalToConstant: 0)
    queueGap = queueView.topAnchor.constraint(equalTo: actionBar.bottomAnchor)
    actionBarHeight = actionBar.heightAnchor.constraint(equalToConstant: 0)
    mentionHeight = mentionPanel.heightAnchor.constraint(equalToConstant: 0)
    surfaceLayout.activate()
    applyLaneInset()
    NSLayoutConstraint.activate(laneConstraints)
    NSLayoutConstraint.activate([
      composer.topAnchor.constraint(equalTo: topAnchor),
      composer.leadingAnchor.constraint(equalTo: leadingAnchor),
      composer.trailingAnchor.constraint(equalTo: trailingAnchor),
      composer.bottomAnchor.constraint(equalTo: bottomAnchor),
      grabber.topAnchor.constraint(equalTo: inputSurface.contentView.topAnchor),
      grabber.leadingAnchor.constraint(equalTo: inputSurface.contentView.leadingAnchor),
      grabber.trailingAnchor.constraint(equalTo: inputSurface.contentView.trailingAnchor), grabberHeight,
      queueEditBanner.topAnchor.constraint(equalTo: grabber.bottomAnchor),
      queueEditBanner.leadingAnchor.constraint(equalTo: inputSurface.contentView.leadingAnchor),
      queueEditBanner.trailingAnchor.constraint(equalTo: inputSurface.contentView.trailingAnchor), queueEditBannerHeight,
      mentionPanel.leadingAnchor.constraint(equalTo: leadingAnchor),
      mentionPanel.trailingAnchor.constraint(equalTo: trailingAnchor),
      mentionPanel.bottomAnchor.constraint(equalTo: bottomAnchor), mentionHeight,
      queueHeight, queueGap,
      actionBar.topAnchor.constraint(equalTo: notice.bottomAnchor), actionBarHeight,
      notice.topAnchor.constraint(equalTo: composer.topAnchor), notice.leadingAnchor.constraint(equalTo: composer.leadingAnchor, constant: 20),
      notice.trailingAnchor.constraint(equalTo: composer.trailingAnchor, constant: -20), noticeHeight,
      attachmentTop,
      attachmentBar.leadingAnchor.constraint(equalTo: inputSurface.contentView.leadingAnchor, constant: 16),
      attachmentBar.trailingAnchor.constraint(equalTo: inputSurface.contentView.trailingAnchor, constant: -16), attachmentHeight,
      quotaNotice.topAnchor.constraint(equalTo: queueView.bottomAnchor),
      quotaNotice.leadingAnchor.constraint(equalTo: inputSurface.leadingAnchor, constant: 16),
      quotaNotice.trailingAnchor.constraint(equalTo: inputSurface.trailingAnchor, constant: -16), quotaNoticeHeight,
      quotaGap,
      attach.bottomAnchor.constraint(equalTo: sheetContent.bottomAnchor, constant: -2),
      attach.widthAnchor.constraint(equalToConstant: 44), attach.heightAnchor.constraint(equalToConstant: 44),
      attachmentStack.leadingAnchor.constraint(equalTo: attach.trailingAnchor),
      attachmentStack.centerYAnchor.constraint(equalTo: attach.centerYAnchor),
      editorView.topAnchor.constraint(equalTo: attachmentBar.bottomAnchor),
      editorView.leadingAnchor.constraint(equalTo: inputSurface.contentView.leadingAnchor),
      editorView.trailingAnchor.constraint(equalTo: inputSurface.contentView.trailingAnchor), inputHeight,
      accessoryBar.topAnchor.constraint(equalTo: editorView.bottomAnchor),
      accessoryBar.leadingAnchor.constraint(equalTo: inputSurface.contentView.leadingAnchor),
      accessoryBar.trailingAnchor.constraint(equalTo: inputSurface.contentView.trailingAnchor),
      accessoryBar.bottomAnchor.constraint(equalTo: sheetContent.bottomAnchor), accessoryHeight,
      hintLeading, hintTop,
      hint.trailingAnchor.constraint(lessThanOrEqualTo: collapsedMark.leadingAnchor),
      send.trailingAnchor.constraint(equalTo: inputSurface.contentView.trailingAnchor, constant: -2),
      send.bottomAnchor.constraint(equalTo: sheetContent.bottomAnchor, constant: -2),
      send.widthAnchor.constraint(equalToConstant: 44), send.heightAnchor.constraint(equalToConstant: 44),
      controls.leadingAnchor.constraint(equalTo: attach.trailingAnchor),
      controls.centerYAnchor.constraint(equalTo: send.centerYAnchor),
      controls.trailingAnchor.constraint(lessThanOrEqualTo: usageButton.leadingAnchor, constant: -2),
      mentionButton.widthAnchor.constraint(equalToConstant: 44), mentionButton.heightAnchor.constraint(equalToConstant: 44),
      permissionButton.widthAnchor.constraint(equalToConstant: 44), permissionButton.heightAnchor.constraint(equalToConstant: 44),
      modelButton.heightAnchor.constraint(equalToConstant: 44),
      collapsedMark.trailingAnchor.constraint(equalTo: usageButton.leadingAnchor),
      usageButton.trailingAnchor.constraint(equalTo: send.leadingAnchor),
      usageButton.centerYAnchor.constraint(equalTo: send.centerYAnchor),
      usageButton.heightAnchor.constraint(equalToConstant: 44),
      collapsedMark.centerYAnchor.constraint(equalTo: send.centerYAnchor),
      collapsedMark.heightAnchor.constraint(equalToConstant: 44),
    ])
    attachLeading = attach.leadingAnchor.constraint(equalTo: inputSurface.contentView.leadingAnchor, constant: 2)
    attachLeading.isActive = true
#if !LODY_SHARE_EXTENSION
    NSLayoutConstraint.activate([
      paReplyBar.topAnchor.constraint(equalTo: queueEditBanner.bottomAnchor),
      paReplyBar.leadingAnchor.constraint(equalTo: inputSurface.contentView.leadingAnchor),
      paReplyBar.trailingAnchor.constraint(equalTo: inputSurface.contentView.trailingAnchor),
      paReplyBarHeight,
    ])
#endif
    updateComposer()
  }

#if !LODY_SHARE_EXTENSION
  func setPaReplyTo(_ reply: ChatPaReplyTo?, paDisplayName: String, focus: Bool = false) {
    self.paDisplayName = paDisplayName
    paReplyTo = reply
    paReplyBar.configure(reply, paDisplayName: paDisplayName)
    paReplyBarHeight.constant = reply != nil ? PaReplyBarView.barHeight : 0
    if focus && reply != nil && state.editable {
      _ = input.becomeFirstResponder()
    }
    updateComposer()
  }
#endif

  func setInitialDraft(_ text: String) {
    guard !hasInitialDraft else { return }
    hasInitialDraft = true
    guard pendingDraft == nil else { return }
    input.text = text
    updateComposer()
  }
  /// The editor's plain text, so a host can tell whether its seeded draft is still unedited.
  var draftText: String { input.text }
  /// Swaps a seeded draft the user has not edited (Today's include-parent switch).
  func replaceSeededDraft(_ text: String) {
    input.text = text
    updateComposer()
  }
  private var lastAppendedDraftID = ""
  func appendDraft(_ json: String) {
    guard let data = json.data(using: .utf8), let value = try? JSONSerialization.jsonObject(with: data) as? [String: String],
          let id = value["id"], !id.isEmpty, id != lastAppendedDraftID,
          let text = value["text"], !text.isEmpty else { return }
    lastAppendedDraftID = id
    // Keep the user's existing text AND attachments. Sending remains explicit.
    input.appendParagraphs(text)
    updateComposer()
    saveDraft()
  }
  func focusDraft() {
    guard state.editable else { return }
    if !input.isFirstResponder { input.becomeFirstResponder() }
    updateComposer()
  }
  func setStoredDraft(_ text: String) {
    guard !text.isEmpty, input.text.isEmpty, quotes.isEmpty else { return }
    // Quote cards ride the draft envelope beside the editor state (`draftValue`).
    if let data = text.data(using: .utf8), let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
       object["v"] as? Int == 1, object["quotes"] != nil {
      quotes = ChatMessageQuote.decode(object["quotes"])
      if object["lexical"] != nil { input.restoreDraft(text) }
      else if let plain = object["text"] as? String { input.text = plain }
    } else {
      input.restoreDraft(text)
    }
    updateComposer()
  }
  /// Restores an edited message's quotes as cards (the edit page).
  func setInitialQuotes(_ restored: [ChatMessageQuote]) {
    guard quotes.isEmpty, pendingDraft == nil else { return }
    quotes = restored
    updateComposer()
  }
  private var draftValue: String {
    let base = input.draftEnvelope
    guard !quotes.isEmpty else { return base }
    var envelope: [String: Any] = ["v": 1]
    if let data = base.data(using: .utf8), let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
       object["v"] as? Int == 1 {
      envelope = object
    } else if !base.isEmpty {
      envelope["text"] = base
    }
    envelope["quotes"] = quotes.map(\.json)
    guard let data = try? JSONSerialization.data(withJSONObject: envelope), let value = String(data: data, encoding: .utf8) else { return base }
    return value
  }
  private func saveDraft() {
    guard queueEdit == nil else { return }
    draftSave?.cancel()
    draftSave = nil
    onDraftChange?(draftValue)
  }
  /// Typing persists shortly after it pauses, so a draft survives the app being killed
  /// while the page is open, not only leaving the page or the app.
  private var draftSave: DispatchWorkItem?
  private func scheduleDraftSave() {
    guard queueEdit == nil, onDraftChange != nil else { return }
    draftSave?.cancel()
    let work = DispatchWorkItem { [weak self] in self?.saveDraft() }
    draftSave = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
  }
  @objc private func appDidEnterBackground() {
    saveDraft()
  }
  override func didMoveToWindow() {
    super.didMoveToWindow()
    if window == nil {
      dictator.cancel()
      saveDraft()
      #if !LODY_SHARE_EXTENSION
      attachmentOverlay.cancel()
      #endif
      optionsPopover?.dismiss(animated: false)
    }
    else if mentionNeedsFocus || autoFocus {
      if autoFocus { input.selectedRange = NSRange(location: (input.text as NSString).length, length: 0) }
      autoFocus = false
      focusAfterMentionPicker()
    }
  }
  func setInitialAttachments(_ json: String) {
    guard !hasInitialAttachments else { return }
    struct DraftAttachment: Decodable {
      let id: String
      let name: String
      let uri: URL
      let kind: String
    }
    guard let drafts = try? JSONDecoder().decode([DraftAttachment].self, from: Data(json.utf8)),
      drafts.allSatisfy({ $0.uri.isFileURL && ($0.kind == "image" || $0.kind == "file") }) else { return }
    hasInitialAttachments = true
    guard pendingDraft == nil else { return }
    attachments = drafts.map { ChatAttachment(id: $0.id, name: $0.name, url: $0.uri, isImage: $0.kind == "image") }
    updateComposer()
  }
  func clearDraft(token: Int) {
    guard token > lastClearToken else { return }
    lastClearToken = token
    guard pendingDraft != nil else { return }
    acknowledgedSendID = pendingSendID
    pendingSendID.map { sentStates[$0] = nil }
    pendingDraft = nil
    pendingSendID = nil
#if !LODY_SHARE_EXTENSION
    pendingPaReplyTo = nil
#endif
    updateComposer()
    saveDraft()
  }
  func clearPendingSend(id: String) {
    guard pendingSendID == id else { return }
    acknowledgedSendID = id
    sentStates[id] = nil
    pendingDraft = nil
    pendingSendID = nil
#if !LODY_SHARE_EXTENSION
    pendingPaReplyTo = nil
#endif
    updateComposer()
    saveDraft()
  }
  func restoreDraft(token: Int) {
    guard token > lastRestoreToken else { return }
    lastRestoreToken = token
    let id = pendingSendID ?? UUID().uuidString.lowercased()
    ChatSendHandoff.cancel(id: id)
    pendingSendID = nil
    if let draft = pendingDraft {
      if !sendHandoff || ((input.text ?? "").isEmpty && attachments.isEmpty && quotes.isEmpty) {
        if draft.state.map({ input.restore(state: $0) }) != true { input.text = draft.text }
        attachments = draft.attachments
        // A rejected send keeps its cards exactly as they were.
        quotes = draft.quotes
#if !LODY_SHARE_EXTENSION
        if let restoredReply = pendingPaReplyTo {
          setPaReplyTo(restoredReply, paDisplayName: paDisplayName)
          pendingPaReplyTo = nil
        }
#endif
      } else {
        failedDraft = ChatPendingSend(id: id, text: draft.text, attachments: draft.attachments.map { item in
          ChatPendingSend.Attachment(id: item.id, name: item.name, uri: item.url.absoluteString, kind: item.isImage ? "image" : "file")
        }, status: "", failed: true, quotes: draft.quotes)
      }
      pendingDraft = nil
    }
    updateComposer()
  }
  private var pendingSendID: String?
  private var acknowledgedSendID: String?
  private var restoredSendID: String?
  private var failedDraft: ChatPendingSend?

  func setPendingSend(_ pending: ChatPendingSend) {
    if pending.phase == "accepted", pending.rpcAccepted == false {
      // A durable handoff can arrive after the clear token has already been applied.
      clearPendingSend(id: pending.id)
      return
    }
    guard pending.id != restoredSendID, pending.id != acknowledgedSendID else { return }
    if pending.failed == true {
      pendingDraft = nil
      pendingSendID = nil
      updateComposer()
      return
    }
    guard pendingSendID != pending.id else { return }
    pendingSendID = pending.id
    pendingDraft = (pending.text, pending.attachments.compactMap { item in
      guard let url = URL(string: item.uri), url.isFileURL else { return nil }
      return ChatAttachment(id: item.id, name: item.name, url: url, isImage: item.kind == "image")
    }, sentStates[pending.id], pending.quotes ?? [])
    updateComposer()
  }

  private func takeDraft() {
    dictator.cancel()
    guard pendingDraft == nil else { return }
    pendingDraft = (input.markdown, attachments, input.serializedState, quotes)
    // Cross-container creation keeps its draft visible while its host dismisses.
    guard sendHandoff else { return }
    input.text = ""
    attachments = []
    quotes = []
  }
  #if LODY_SHARE_EXTENSION
  private func presentAttachmentCamera() {
    guard let controller = presenter() else { return }
    let camera = ChatAttachmentSheet(cameraOnly: true)
    let scope = attachmentImportIdentity()
    camera.onPick = { [weak self] picked in
      guard let self, self.attachmentImportIdentity() == scope else { ChatAttachment.discardImports(picked); return }
      self.addAttachments(picked)
    }
    controller.present(camera, animated: true)
  }
  private func presentRecentPhotos() {
    guard let controller = presenter() else { return }
    let sheet = ChatAttachmentSheet()
    let scope = attachmentImportIdentity()
    sheet.onPick = { [weak self] picked in
      guard let self, self.attachmentImportIdentity() == scope else { ChatAttachment.discardImports(picked); return }
      self.addAttachments(picked)
    }
    controller.present(sheet, animated: true)
  }
  #else
  @objc private func presentAttachments() {
    guard attach.isEnabled else { return }
    if attachmentOverlay.isPresented { attachmentOverlay.dismiss(); return }
    let page = OverlayPage(id: "attachments", layout: OverlayLayout(width: .fixed(280), height: .content(max: 340)),
      appearance: OverlayAppearance(corners: .fixed(OverlayControlMetrics().menuRadius)), contentScaling: .fit) { [weak self] in
      let menu = ChatAttachmentMenu.content(mcp: self?.mcpState) { [weak self] action in
        guard let self else { return }
        switch action {
        case .recentPhotos: self.presentRecentPhotos()
        case .takePhoto: self.openCamera()
        case .files:
          self.finishAttachmentOverlay { owner, controller in owner.filePicker.files(from: controller) }
        case .mcp: self.presentMcpSelection()
        }
      }
      self?.attachmentMenuView = menu
      return menu
    }
    if attachmentPages.present(page, anchoredTo: attach, dismissLabel: String(localized: "native.close", bundle: .lody)) == .presented {
      UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }
  }

  private func presentMcpSelection() {
    guard let initial = mcpState, initial.hasServers else { return }
    let page = OverlayPage(id: "mcp", layout: OverlayLayout(width: .fixed(320), height: .content(max: 380)),
      appearance: OverlayAppearance(corners: .fixed(OverlayControlMetrics().menuRadius)), contentScaling: .fit) { [weak self] in
      let current = self?.mcpState ?? initial
      let view = ChatMcpSelectionView(state: current)
      view.onBack = { [weak self] in self?.attachmentPages.back() }
      view.onToggle = { [weak self] serverId in
        guard let self, let active = self.mcpState else { return }
        let next = SessionMcpLogic.toggled(selectedIds: active.selectedIds, serverId: serverId)
        self.onMcpSelectionChange?(next)
      }
      self?.mcpSelectionView = view
      return view
    }
    attachmentPages.push(page)
  }

  private func finishAttachmentOverlay(onCancel: (() -> Void)? = nil, _ action: @escaping (ChatComposerView, UIViewController) -> Void) {
    let scope = attachmentImportIdentity()
    attachmentOverlay.dismissWithResult { [weak self] result in
      guard result == .dismissed, let self, self.attachmentImportIdentity() == scope, self.window != nil,
            self.attach.isEnabled, let controller = self.presenter() else { onCancel?(); return }
      action(self, controller)
    }
  }

  private var attachmentMediaLayout: OverlayLayout {
    .bottomEdge(inset: 12, height: .viewportFraction(0.60))
  }

  private func presentRecentPhotos() {
    let scope = attachmentImportIdentity()
    attachmentPages.push(OverlayPage(id: "recent-photos", layout: attachmentMediaLayout,
      appearance: ChatRecentPhotosView.initialAppearance) { [weak self] in
      let photos = ChatRecentPhotosView()
      photos.onBack = { [weak self] in self?.attachmentPages.back() }
      photos.onLibrary = { [weak self] in
        self?.finishAttachmentOverlay { owner, controller in owner.libraryPicker.present(from: controller) }
      }
      photos.onRequestAccess = { [weak self] in self?.requestPhotoAccess() }
      photos.onManageLimited = { [weak self] in
        self?.performMediaAccess { controller, complete in
          PHPhotoLibrary.shared().presentLimitedLibraryPicker(from: controller) { _ in
            Task { @MainActor in complete(true) }
          }
        }
      }
      photos.onPick = { [weak self] picked in
        guard let self else { ChatAttachment.discardImports(picked); return }
        self.acceptOverlayAttachments(picked, identity: scope)
      }
      return photos
    })
  }
  private func openCamera() {
    if !ChatCameraCapture.fixture && AVCaptureDevice.authorizationStatus(for: .video) == .notDetermined {
      requestCameraAccess()
    } else { presentCamera() }
  }

  private func presentCamera() {
    let scope = attachmentImportIdentity()
    attachmentPages.push(OverlayPage(id: "camera", layout: attachmentMediaLayout,
      appearance: OverlayAppearance(corners: .bottomConcentric(top: 40)), contentLayout: .stable) { [weak self] in
      let camera = ChatCameraPage()
      camera.onBack = { [weak self] in self?.attachmentPages.back() }
      camera.onRequestAccess = { [weak self] in self?.requestCameraAccess() }
      camera.onPick = { [weak self] photo in
        guard let self else { try? FileManager.default.removeItem(at: photo.url); return }
        self.acceptOverlayAttachments([photo], identity: scope)
      }
      return camera
    })
  }

  /// The draft owns imports before the visual handoff; animation cancellation
  /// must never discard an accepted attachment.
  private func acceptOverlayAttachments(_ picked: [ChatAttachment], identity: String) {
    guard attachmentImportIdentity() == identity, window != nil, attach.isEnabled, attachmentOverlay.isPresented else {
      ChatAttachment.discardImports(picked.filter { item in !attachments.contains { $0.url == item.url } })
      return
    }
    let accepted = picked.filter { item in !attachments.contains { $0.id == item.id } }
    ChatAttachment.discardImports(picked.filter { item in
      attachments.contains { $0.id == item.id } && !attachments.contains { $0.url == item.url }
    })
    guard let first = accepted.first else { attachmentOverlay.dismiss(); return }
    if !input.isFirstResponder { input.becomeFirstResponder() }
    guard addAttachments(accepted) else { attachmentOverlay.dismiss(); return }
    window?.layoutIfNeeded()
    // The photo lands in the new pill's own thumbnail, which stays hidden until
    // the panel arrives so the swap is invisible.
    guard let image = ChatAttachment.thumbnail(first.url) else { attachmentOverlay.dismiss(); return }
    let representation = UIImageView(image: image)
    representation.contentMode = .scaleAspectFill
    representation.clipsToBounds = true
    attachmentOverlay.dismiss(to: attachmentBar.handoffDestination(id: first.id), representation: representation,
      cornerRadius: ChatAttachmentBar.thumbnailRadius, destinationVisibility: .hideDuringTransition) { _ in }
  }

  private func requestCameraAccess() {
    let needsPrompt = AVCaptureDevice.authorizationStatus(for: .video) == .notDetermined
    performMediaAccess(page: .camera, waitForActivation: !needsPrompt) { _, complete in
      if needsPrompt {
        AVCaptureDevice.requestAccess(for: .video) { _ in
          Task { @MainActor in complete(true) }
        }
      } else if let url = URL(string: UIApplication.openSettingsURLString) {
        UIApplication.shared.open(url) { opened in
          Task { @MainActor in complete(opened) }
        }
      }
    }
  }

  private func requestPhotoAccess() {
    let needsPrompt = PHPhotoLibrary.authorizationStatus(for: .readWrite) == .notDetermined
    performMediaAccess(waitForActivation: !needsPrompt) { _, complete in
      if needsPrompt {
        PHPhotoLibrary.requestAuthorization(for: .readWrite) { _ in
          Task { @MainActor in complete(true) }
        }
      } else if let url = URL(string: UIApplication.openSettingsURLString) {
        UIApplication.shared.open(url) { opened in
          Task { @MainActor in complete(opened) }
        }
      }
    }
  }

  private func performMediaAccess(page: AttachmentPage = .photos, waitForActivation: Bool = false,
      _ action: @escaping (UIViewController, @escaping @MainActor (Bool) -> Void) -> Void) {
    guard let controller = presenter() else { return }
    attachmentOverlay.performExternalInteraction(from: controller,
      interaction: waitForActivation ? .leavingApp : .inApp,
      isValid: { [weak self, weak controller] in
        guard let self, let controller else { return false }
        return self.attach.isEnabled && self.presenter() === controller
      }, operation: action, resume: { [weak self] in
        guard let self else { return }
        self.presentAttachments()
        switch page {
        case .photos: self.presentRecentPhotos()
        case .camera: self.presentCamera()
        }
      })
  }

  #endif

  @discardableResult
  private func addAttachments(_ picked: [ChatAttachment]) -> Bool {
    let imported = picked.filter { new in !attachments.contains { $0.id == new.id } }
    guard attachments.count + imported.count <= attachmentLimit() else {
      ChatAttachment.discardImports(imported)
      let key = attachmentLimit() == 8 ? "native.attachment.error.lanLimit" : "native.attachment.error.limit"
      LodyToastOverlay.shared.show(message: String(localized: String.LocalizationValue(key), bundle: .lody), kind: .neutral)
      return false
    }
    attachments += imported
    UIImpactFeedbackGenerator(style: .light).impactOccurred()
    updateComposer()
    return true
  }

  private func pasteLongText(_ paste: ComposerPaste) -> Bool {
    guard state.editable, let file = ChatAttachment.makePastedTextFile(paste.fileText, name: paste.fileName) else { return false }
    let location = input.selectedRange.location
    guard addAttachments([file]) else { return false }
    LodyToastOverlay.shared.show(
      message: String.localizedStringWithFormat(String(localized: "native.chat.composer.pasteAsFile", bundle: .lody), String(describing: file.name)),
      kind: .neutral,
      actionTitle: String(localized: "native.chat.composer.pasteUndo", bundle: .lody)
    ) { [weak self] in
      self?.undoPastedTextFile(id: file.id, paste: paste, location: location)
    }
    return true
  }

  private func undoPastedTextFile(id: String, paste: ComposerPaste, location: Int) {
    guard pendingDraft == nil, let index = attachments.firstIndex(where: { $0.id == id }), input.insertPaste(paste, at: location) else { return }
    attachments.remove(at: index)
    updateComposer()
    saveDraft()
  }
  /// Whether this composer takes quote cards: the conversation composer while editable.
  var canQuote: Bool { quotesSupported != nil && state.editable }

  /// Quotes a selected passage (the transcript's Quote action): checks the limits and the
  /// computer's support, then opens the comment sheet; Add puts the card in the strip.
  func beginQuote(_ selection: String) {
    guard state.editable, !state.sending, pendingDraft == nil else { return }
    let snapshot: String
    switch ChatMessageQuote.snapshot(of: selection) {
    case .success(let value): snapshot = value
    case .failure(.empty): return
    case .failure(.tooLong):
      LodyToastOverlay.shared.show(message: ChatMessageQuote.tooLongMessage, kind: .warning)
      return
    }
    guard quotesSupported?() == true else {
      LodyToastOverlay.shared.show(message: ChatMessageQuote.upgradeMessage, kind: .warning)
      return
    }
    presentQuoteSheet(ChatMessageQuote(text: snapshot), editing: false)
  }

  private func presentQuoteSheet(_ quote: ChatMessageQuote, editing: Bool) {
    guard let controller = presenter(), controller.presentedViewController == nil else { return }
    let sheet = ChatQuoteSheetController(quote: quote, editing: editing, onCommit: { [weak self] next in
      guard let self, self.pendingDraft == nil else { return }
      if let index = self.quotes.firstIndex(where: { $0.id == next.id }) { self.quotes[index] = next }
      else if !editing { self.quotes.append(next) }
      self.updateComposer()
      self.saveDraft()
    }, onRemove: { [weak self] in
      guard let self, self.pendingDraft == nil else { return }
      self.quotes.removeAll { $0.id == quote.id }
      self.updateComposer()
      self.saveDraft()
    })
    controller.present(sheet, animated: true)
  }

  private func presenter() -> UIViewController? {
    owningController().map { $0.presentedViewController ?? $0 } ?? window?.rootViewController
  }
  private func owningController() -> UIViewController? {
    var responder: UIResponder? = next
    while let current = responder {
      if let controller = current as? UIViewController { return controller }
      responder = current.next
    }
    return nil
  }
  private var roomContainer: UIView? { fullScreenContainer ?? superview }

  /// Direct subview of `container` holding the composer (`self` in `LodyChatView`, `host` in `CreateSessionController`).
  private func containerAnchor(in container: UIView) -> UIView? {
    var current: UIView? = self
    while let view = current {
      if view.superview === container { return view }
      current = view.superview
    }
    return nil
  }

  /// The highest edge the composer may reach, in `container`: under the safe area and the page's header.
  private func pageTop(in container: UIView) -> CGFloat? {
    guard let host = owningController()?.view else { return nil }
    // Touches outside `container` never reach the composer, so the controller's safe area alone is not enough.
    return max(host.convert(CGPoint(x: 0, y: host.safeAreaInsets.top), to: container).y, container.safeAreaInsets.top) + fullScreenTopInset + 8
  }
  private var layoutRoot: UIView { owningController()?.view ?? superview ?? self }
  private func fullScreenInputHeight(chrome: CGFloat, minimum: CGFloat) -> CGFloat {
    guard let room = pageRoom else { return max(ChatMessageContent.maximumCollapsedHeight, minimum) }
    return max(minimum, room - chrome)
  }
  /// Room above the keyboard in hosts that let the composer grow up to their header.
  private var pageRoom: CGFloat? {
    guard allowsFullScreen, let container = roomContainer, let anchor = containerAnchor(in: container),
          let top = pageTop(in: container), anchor.frame.maxY > 0
    else { return nil }
    return anchor.frame.maxY - top
  }
  /// The keyboard or the header moved: fit the docked panel and the input to the new room.
  func fitPageRoom() {
    guard let room = pageRoom, abs(room - (fittedRoom ?? 0)) > 0.5 else { return }
    // Called from the host's layout pass, which already carries any keyboard animation.
    fittingRoom = true
    updateComposer()
    fittingRoom = false
  }
  private func attachFullScreenDim(in container: UIView, behind anchor: UIView) {
    fullScreenDim.frame = container.bounds
    if fullScreenDim.superview !== container {
      fullScreenDim.alpha = 0
      container.addSubview(fullScreenDim)
    }
    container.bringSubviewToFront(anchor)
  }
  @objc private func toggleFullScreen() {
    setFullScreen(!fullScreen)
  }
  private func setFullScreen(_ value: Bool, animated: Bool = true) {
    guard fullScreen != value, let container = roomContainer, let anchor = containerAnchor(in: container) else { return }
    layoutRoot.layoutIfNeeded()
    fullScreen = value
    if value { attachFullScreenDim(in: container, behind: anchor) }
    updateComposer()
    let changes = {
      self.fullScreenDim.alpha = value ? 1 : 0
      self.layoutRoot.layoutIfNeeded()
      self.input.scrollRangeToVisible(self.input.selectedRange)
    }
    let finish = { (_: Bool) in
      if !self.fullScreen { self.fullScreenDim.removeFromSuperview() }
    }
    guard animated, window != nil, !UIAccessibility.isReduceMotionEnabled else {
      changes()
      finish(true)
      return
    }
    UIView.lodySpring(duration: 0.42, bounce: 0, options: [.beginFromCurrentState], animations: changes, completion: finish)
  }
  enum GrabberRelease { case close, sheet, fullScreen }
  static func grabberRelease(fromFullScreen: Bool, progress: CGFloat, translation: CGFloat, velocity: CGFloat) -> GrabberRelease {
    if !fromFullScreen && translation > 0 && (translation > 60 || velocity > 600) && velocity >= 0 { return .close }
    if abs(velocity) > 600 { return velocity < 0 ? .fullScreen : .sheet }
    return progress > 0.5 ? .fullScreen : .sheet
  }
  private func dragGrabber(_ pan: UIPanGestureRecognizer) {
    guard let container = roomContainer, let anchor = containerAnchor(in: container),
          allowsFullScreen, input.isFirstResponder
    else { return }
    let translation = pan.translation(in: container).y
    switch pan.state {
    case .began:
      dragStart = fullScreen ? 1 : 0
      if fullScreenDim.superview !== container {
        attachFullScreenDim(in: container, behind: anchor)
      }
      dragProgress = dragStart
    case .changed:
      let progress = min(1, max(0, dragStart - translation / dragDistance))
      dragProgress = progress
      fullScreenDim.alpha = progress
      updateComposer()
      layoutRoot.layoutIfNeeded()
    default:
      let velocity = pan.velocity(in: container).y
      let progress = dragProgress ?? dragStart
      dragProgress = nil
      let release = Self.grabberRelease(fromFullScreen: dragStart == 1, progress: progress, translation: translation, velocity: velocity)
      if release == .close {
        fullScreenDim.removeFromSuperview()
        input.resignFirstResponder()
        return
      }
      let target = release == .fullScreen
      fullScreen = target
      updateComposer()
      let settle = {
        self.fullScreenDim.alpha = target ? 1 : 0
        self.layoutRoot.layoutIfNeeded()
        self.input.scrollRangeToVisible(self.input.selectedRange)
      }
      let finish = { (_: Bool) in
        if !self.fullScreen { self.fullScreenDim.removeFromSuperview() }
      }
      guard window != nil, !UIAccessibility.isReduceMotionEnabled else {
        settle()
        finish(true)
        return
      }
      UIView.lodySpring(duration: 0.42, bounce: 0, options: [.beginFromCurrentState], animations: settle, completion: finish)
    }
  }
  var connection: String { state.connection ?? "" }

  private(set) var suppressesComposer = false

  func setComposerState(_ json: String) {
    guard let value = try? JSONDecoder().decode(ChatComposerState.self, from: Data(json.utf8)) else { return }
    if value.sending && !state.sending && !relaying { takeDraft() }
    state = value
    suppressesComposer = quotaLocked(json)
    updateComposer()
  }

  private func quotaLocked(_ json: String) -> Bool {
    guard let data = json.data(using: .utf8),
          let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    else { return false }
    return object["quotaLocked"] as? Bool == true
  }
  func setComposerOptions(_ json: String) {
    guard let value = try? JSONDecoder().decode(ChatComposerOptions.self, from: Data(json.utf8)) else { return }
    // A mark arriving or leaving changes the collapsed line's insets, so lay the composer out again.
    let markChanged = composerOptions.agentAsset != value.agentAsset
    composerOptions = value
    if markChanged { updateComposer() } else { updateComposerOptions() }
  }
  func setQueue(_ drafts: [ChatQueuedDraft], suppressedHandoffIDs: Set<String> = []) {
    suppressedQueueHandoffIDs.formUnion(suppressedHandoffIDs)
    guard queuedDrafts != drafts else { return }
    queuedDrafts = drafts
    if let edit = queueEdit,
       let idx = drafts.firstIndex(where: { $0.cid == edit.cid || $0.id == edit.id }),
       edit.position != idx + 1 {
      queueEdit = ChatComposerQueueEdit(
        cid: edit.cid,
        id: edit.id,
        position: idx + 1,
        keptAttachments: edit.keptAttachments,
        original: edit.original
      )
    }
    updateComposer()
  }

  func beginQueueEdit(_ item: ChatQueuedDraft, position: Int) {
    dictator.cancel()
    if queueEditStash == nil {
      queueEditStash = (input.markdown, attachments, input.serializedState, quotes)
    }
    queueEditSaving = false
    queueEdit = ChatComposerQueueEdit(
      cid: item.cid,
      id: item.id,
      position: position,
      keptAttachments: item.keptAttachments,
      original: item
    )
    attachments = []
    quotes = item.quotes.map { ChatMessageQuote(id: $0.id, text: $0.text, comment: $0.comment ?? "") }
    input.text = item.editText
    updateComposer()
    input.becomeFirstResponder()
    let end = (input.text as NSString).length
    input.selectedRange = NSRange(location: end, length: 0)
  }

  func setQueueEditSaving(_ saving: Bool) {
    guard queueEditSaving != saving else { return }
    queueEditSaving = saving
    updateComposer()
  }

  func finishQueueEdit(restore: Bool) {
    guard queueEdit != nil else { return }
    queueEdit = nil
    queueEditSaving = false
    let stash = queueEditStash
    queueEditStash = nil
    if restore, let stash {
      if stash.state.map({ input.restore(state: $0) }) != true {
        input.text = stash.text
      }
      attachments = stash.attachments
      quotes = stash.quotes
    }
    if restore && dismissesKeyboardOnSend && input.isFirstResponder {
      input.resignFirstResponder()
    }
    updateComposer()
    saveDraft()
  }

  func focusComposer() {
    input.becomeFirstResponder()
    updateComposer()
  }

  private func cancelQueueEditFromUI() {
    guard let cid = queueEdit?.cid, !queueEditSaving else { return }
    finishQueueEdit(restore: true)
    onQueueEditCancel?(cid)
  }

  private func removeKeptAttachment(_ editId: String) {
    guard var edit = queueEdit, !queueEditSaving else { return }
    edit.keptAttachments.removeAll { $0.editId == editId }
    queueEdit = edit
    updateComposer()
  }
  private func updateComposer() {
    if dictator.isActive && !state.editable {
      dictator.cancel()
      return
    }
    input.hydrateReferences(activeMentionItems ?? [])
    mentionPanel.update(input: input, items: activeMentionItems ?? [], enabled: activeMentionItems != nil)
    // Card style (new session) has no @ button, like web: typing @ still opens mentions.
    mentionButton.isHidden = cardStyle || activeMentionItems == nil || !input.isFirstResponder
    mentionButton.isEnabled = state.editable && !state.sending && pendingDraft == nil
    let sending = state.sending || pendingDraft != nil || queueEditSaving
    if !state.editable && input.isFirstResponder { input.resignFirstResponder() }
    queueEditBanner.render(queueEdit)
    queueEditBannerHeight.constant = queueEditBanner.bannerHeight
    let expanded = input.isFirstResponder || cardOpen
    // The card always shows its controls; editing is what gives the bar's row to the editor.
    let editing = input.isFirstResponder
    let expansionChanged = composerExpanded != expanded
    // The bottom anchor belongs to the host; animate its layout with the contents.
    let layoutRoot = window ?? superview ?? self
    if expansionChanged && window != nil { layoutRoot.layoutIfNeeded() }
    // Keep one visible mark while its two button layouts exchange places.
    var movingMark: UIImageView?
    if expansionChanged && restsCollapsed && window != nil && !UIAccessibility.isReduceMotionEnabled,
       composerOptions.roleEmoji?.isEmpty != false {
      let source = movingAgentMark ?? (composerExpanded ? modelButton.imageView : collapsedMark.imageView)
      if let source, let image = source.image, !source.bounds.isEmpty {
        let mark = UIImageView(image: image)
        mark.contentMode = .scaleAspectFit
        if source === movingAgentMark {
          mark.frame = source.layer.presentation()?.frame ?? source.frame
        } else {
          mark.frame = source.convert(source.bounds, to: inputSurface.contentView)
        }
        movingAgentMark?.removeFromSuperview()
        inputSurface.contentView.addSubview(mark)
        movingAgentMark = mark
        movingMark = mark
      }
    }
    composerExpanded = expanded
    input.isEditable = state.editable && (sendHandoff || !sending)
    attach.isEnabled = state.editable && !sending
    #if !LODY_SHARE_EXTENSION
    if !attach.isEnabled { attachmentOverlay.cancel() }
    if !attachmentOverlay.isPresented { attach.alpha = attach.isEnabled ? 1 : 0.5 }
    #else
    attach.alpha = attach.isEnabled ? 1 : 0.5
    #endif
    attachmentBar.isUserInteractionEnabled = state.editable && !sending
    attachmentBar.render(attachments, quotes: quotes)
    attachmentBar.isHidden = !expanded
    let showsAttachmentRow = expanded && attachmentBar.hasVisiblePills
    attachmentHeight.constant = showsAttachmentRow ? attachmentBar.rowHeight : 0
    attachmentTop.constant = showsAttachmentRow ? 8 : 0
    attachmentStack.render(attachments, quotes: quotes)
    attachmentStack.isHidden = expanded || (attachments.isEmpty && quotes.isEmpty)
    hint.text = attachments.isEmpty && quotes.isEmpty ? state.placeholder : String(localized: "native.chat.composer.addMessage", bundle: .lody)
    hint.isHidden = !input.text.isEmpty
    // A quote card alone is a message: Send is enabled without main text.
    let keptCount = queueEdit?.keptAttachments.count ?? 0
    let hasContent = !input.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty || !quotes.isEmpty || keptCount > 0
    let isQueueEdit = queueEdit != nil
    let stop = !isQueueEdit && !hasContent && state.running == true
    let loading = sending || state.stopping == true
    let blocked = failedDraft != nil || displayError != nil || !state.editable || state.controlling == true
    offersDictation = !isQueueEdit && dictator.isAvailable && !dictator.isActive && !hasContent && !stop && !loading && !blocked
    var label = "native.chat.composer.send"
    if isQueueEdit { label = "native.chat.queue.saveEdit" }
    if stop { label = "native.chat.composer.stop" }
    if sending { label = isQueueEdit ? "native.chat.queue.savingEdit" : "native.chat.composer.sending" }
    if state.stopping == true { label = "native.chat.composer.stopping" }
    let actionable: Bool
    if isQueueEdit {
      actionable = state.editable && hasContent
    } else if stop {
      actionable = state.canStop == true
    } else {
      actionable = state.canSend && hasContent
    }
    var actionMode: ChatComposerActionMode = .send
    if isQueueEdit { actionMode = .save }
    if stop { actionMode = .stop }
    if loading { actionMode = .loading }
    send.isEnabled = !blocked && actionable && !loading
    switch dictator.state {
    case .listening:
      actionMode = .stop
      label = "native.chat.composer.stopDictation"
      send.isEnabled = true
    case .preparing, .finishing:
      actionMode = .loading
      label = "native.chat.composer.stopDictation"
      send.isEnabled = dictator.state == .preparing
    case .idle where offersDictation:
      actionMode = .dictate
      label = "native.chat.composer.dictate"
      send.isEnabled = true
    case .idle:
      break
    }
    if send.isEnabled && (actionMode == .send || actionMode == .save) { sendFeedback.prepare() }
    send.accessibilityLabel = String(localized: String.LocalizationValue(label), bundle: .lody)
    if isQueueEdit {
      send.accessibilityIdentifier = "composer-queue-edit-save"
    } else if stop && !dictator.isActive {
      send.accessibilityIdentifier = "session-stop"
    } else {
      send.accessibilityIdentifier = "session-send"
    }
    sendVisual.render(actionMode)
    sendVisual.isHidden = false
    sendVisual.alpha = send.isEnabled || actionMode == .loading ? 1 : 0.35
    // The one-line composer keeps Send in place (dimmed until there is something to send).
    send.isHidden = false
    let canMutate = state.editable && !sending && state.controlling != true && (state.canMutateQueue ?? (state.canSend || state.canStop == true))
    let suppressedHandoff = suppressedQueueHandoffIDs
    suppressedQueueHandoffIDs.removeAll()
    queueView.render(
      queuedDrafts,
      canMutate: canMutate,
      running: state.running == true,
      canSteerNow: state.canStop == true && !sending && state.controlling != true,
      steeringID: state.steerID ?? "",
      firstOnly: state.steerInterrupts == true,
      editingCid: queueEdit?.cid,
      suppressedHandoffIDs: suppressedHandoff
    )
    queueHeight.constant = queueView.panelHeight
    // The action bar stays while typing; expanded editing gives its row to the editor.
    let showsBar = !editing && ChatActionBarView.shows(state.actionBar)
    actionBar.render(state.actionBar, visible: showsBar, animated: true)
    // One row of capsules; the stacked fallback at very large text is taller.
    actionBarHeight.constant = showsBar ? actionBar.fittingHeight(width: max(0, bounds.width - 2 * laneInset)) : 0
    queueGap.constant = showsBar && queueHeight.constant > 0 ? 8 : 0
    let noticeText = failedDraft == nil ? (displayError ?? state.notice) : String(localized: "native.chat.composer.failedDraft", bundle: .lody)
    let canReconnect = failedDraft != nil || displayError != nil || state.reconnect
    notice.setTitle(noticeText, for: .normal)
    notice.isHidden = noticeText.isEmpty
    notice.setTitleColor(canReconnect ? .lodyAccent : .secondaryLabel, for: .normal)
    notice.isUserInteractionEnabled = canReconnect
    notice.accessibilityTraits = canReconnect ? .button : .staticText
    let noticeSize = notice.sizeThatFits(CGSize(width: max(1, bounds.width - 40), height: .greatestFiniteMagnitude))
    noticeHeight.constant = noticeText.isEmpty ? 0 : max(44, noticeSize.height + 12)
    quotaNotice.text = state.quotaNotice
    quotaNotice.isHidden = state.quotaNotice?.isEmpty != false
    quotaNotice.isAccessibilityElement = !quotaNotice.isHidden
    let quotaWidth = inputSurface.bounds.width > 32 ? inputSurface.bounds.width - 32 : bounds.width - 96
    let quotaSize = quotaNotice.sizeThatFits(CGSize(width: max(1, quotaWidth), height: .greatestFiniteMagnitude))
    quotaNoticeHeight.constant = quotaNotice.isHidden ? 0 : max(quotaNotice.font.lineHeight, quotaSize.height)
    quotaGap.constant = quotaNotice.isHidden ? 8 : 6
    if (fullScreen || dragProgress != nil) && (!allowsFullScreen || !editing || !state.editable) {
      fullScreen = false
      dragProgress = nil
      fullScreenDim.removeFromSuperview()
    }
    let showsGrabber = editing && allowsFullScreen
    grabber.isHidden = !showsGrabber
    grabberHeight.constant = showsGrabber ? ChatComposerGrabber.height : 0
    grabber.accessibilityLabel = String(localized: String.LocalizationValue(fullScreen ? "native.chat.composer.collapse" : "native.chat.composer.expand"), bundle: .lody)
    var fullProgress = dragProgress ?? (fullScreen ? 1 : 0)
    accessoryHeight.constant = expanded ? 48 : 0
    attachLeading.constant = expanded ? 8 : 2
    sheetContentBottom.constant = expanded && !cardStyle ? -ChatComposerLiquidGlassSurfaceLayout.sheetBleed : 0
    var verticalInset = max(0, (48 - input.font!.lineHeight) / 2)
    if expanded { verticalInset = cardStyle ? 10 : 14 }
    var topInset = showsGrabber ? 4 : verticalInset
    if showsAttachmentRow { topInset = 8 }
    // UITextView adds line-fragment padding inside its text-container inset.
    // Align the visible text and placeholder with the attachment row's 16 pt edge.
    let expandedInset = 16 - input.textContainer.lineFragmentPadding
    var leadingInset: CGFloat = expandedInset
    if !expanded {
      leadingInset = attachmentStack.isHidden ? 46 : 46 + attachmentStack.stackWidth + 8
    }
    input.textContainer.maximumNumberOfLines = expanded ? 0 : 1
    input.textContainer.lineBreakMode = expanded ? .byWordWrapping : .byTruncatingTail
#if !LODY_SHARE_EXTENSION
    renderUsage()
#endif
    renderCollapsedMark()
    let showsMark = showsCollapsedMark(expanded: expanded)
    var trailingInset: CGFloat = 46 + usageWidth.constant
    if showsMark { trailingInset += collapsedMarkWidth }
    if expanded { trailingInset = expandedInset }
    input.textContainerInset = UIEdgeInsets(top: topInset, left: leadingInset, bottom: verticalInset, right: trailingInset)
    hintLeading.constant = leadingInset + input.textContainer.lineFragmentPadding
    hintTop.constant = topInset
    let height = input.sizeThatFits(CGSize(width: max(1, input.bounds.width), height: .greatestFiniteMagnitude)).height
#if !LODY_SHARE_EXTENSION
    let paReplyExtra = paReplyBarHeight.constant
#else
    let paReplyExtra: CGFloat = 0
#endif
    let others = queueHeight.constant + queueGap.constant + actionBarHeight.constant + noticeHeight.constant + queueEditBannerHeight.constant + paReplyExtra + attachmentTop.constant + attachmentHeight.constant + quotaNoticeHeight.constant + accessoryHeight.constant + grabberHeight.constant + (expanded ? 8 : 16)
    // Attached media takes the third line's room so larger previews grow upward
    // without adding an empty writing line. Typed text can still grow naturally.
    var minimumHeight: CGFloat = 132
    if cardStyle {
      var lines: CGFloat = 1
      if input.isFirstResponder { lines = showsAttachmentRow ? 2 : 3 }
      minimumHeight = topInset + verticalInset + lines * input.font!.lineHeight
    }
    // Below the page header: the docked panel gives up rows first (its lists scroll), then the
    // input stops growing and scrolls, down to one line.
    var dock = mentionPanel.panelHeight
    fittedRoom = pageRoom
    var inlineCap = ChatMessageContent.maximumCollapsedHeight
    if let reserved = inlineTopReservedHeight, let room = fittedRoom {
      inlineCap = max(minimumHeight, room - reserved - others - dock)
    }
    var inlineHeight = expanded ? min(inlineCap, max(minimumHeight, height)) : 48
    if let room = fittedRoom, expanded {
      if dock > 0 { dock = min(dock, max(ChatMentionPanel.minimumDockHeight, room - others - inlineHeight)) }
      inlineHeight = min(inlineHeight, max(topInset + verticalInset + input.font!.lineHeight, room - others - dock))
    }
    let dockChanged = mentionHeight.constant != dock
    mentionHeight.constant = dock
    // The prompt (and everything above it) sits on top of the docked panel.
    (surfaceLayout as? ChatComposerLiquidGlassSurfaceLayout)?.setBottomInset(dock)
    let chrome = others + dock
    if dock > 0 { fullProgress = 0 }
    // A conversation's card opens with focus (the expansion's own animation carries it).
    // A conversation's card can also stay open across a focus change when a draft keeps it open.
    let cardFocusChanged = cardStyle && !expansionChanged && cardFocused != input.isFirstResponder
    cardFocused = input.isFirstResponder
    let fullHeight = fullScreenInputHeight(chrome: chrome, minimum: inlineHeight)
    dragDistance = max(1, fullHeight - inlineHeight)
    if fullProgress > 0 {
      inputHeight.constant = inlineHeight + (fullHeight - inlineHeight) * fullProgress
    } else {
      inputHeight.constant = inlineHeight
    }
    let wasScrollEnabled = input.isScrollEnabled
    input.isScrollEnabled = expanded && (fullProgress > 0 || height > inputHeight.constant + 0.5)
    if !wasScrollEnabled && input.isScrollEnabled && input.isFirstResponder {
      DispatchQueue.main.async { [weak self] in
        guard let self, self.input.isFirstResponder, self.input.isScrollEnabled else { return }
        self.input.scrollRangeToVisible(self.input.selectedRange)
      }
    }
    if !expanded { input.contentOffset = .zero }
    updateComposerOptions()
    inlineTotalHeight = chrome + inlineHeight
    onHeightChange?(chrome + inputHeight.constant)
    setNeedsLayout()
    // The card is always "expanded", so its focus change grows the input here: ride along with
    // the keyboard on the same spring rather than jumping.
    if (cardFocusChanged || dockChanged) && !fittingRoom && window != nil && !UIAccessibility.isReduceMotionEnabled {
      UIView.lodySpring(duration: 0.35, bounce: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
        (self.window ?? self.superview ?? self).layoutIfNeeded()
      }
    }
    // Carry the mark between buttons while the controls fade on the expansion's own curve.
    let markAlpha: CGFloat = showsMark ? 1 : 0
    let controlsAlpha: CGFloat = expanded ? 1 : 0
    if expansionChanged {
      if window != nil && !UIAccessibility.isReduceMotionEnabled {
        UIView.animate(withDuration: 0.24, delay: 0, options: [.beginFromCurrentState, .curveEaseOut]) {
          self.surfaceLayout.update(isFocused: expanded)
          self.collapsedMark.alpha = markAlpha
          self.controls.alpha = controlsAlpha
          layoutRoot.layoutIfNeeded()
          if let movingMark,
             let destination = expanded ? self.modelButton.imageView : self.collapsedMark.imageView {
            movingMark.frame = destination.convert(destination.bounds, to: self.inputSurface.contentView)
          }
        } completion: { finished in
          if let movingMark, self.movingAgentMark === movingMark {
            movingMark.removeFromSuperview()
            self.movingAgentMark = nil
            self.modelButton.imageView?.alpha = 1
            self.collapsedMark.imageView?.alpha = 1
          }
          if finished && self.composerExpanded == expanded { self.surfaceLayout.completeTransition() }
        }
      } else {
        surfaceLayout.update(isFocused: expanded)
        collapsedMark.alpha = markAlpha
        controls.alpha = controlsAlpha
        layoutRoot.layoutIfNeeded()
        surfaceLayout.completeTransition()
      }
    } else {
      collapsedMark.alpha = markAlpha
      controls.alpha = cardOpen ? 1 : controlsAlpha
    }
    collapsedMark.isUserInteractionEnabled = showsMark
    collapsedMark.accessibilityElementsHidden = !showsMark
    collapsedMark.isAccessibilityElement = showsMark
  }

  /// Width the collapsed mark takes beside Send (mark, chevron and their padding).
  private var collapsedMarkWidth: CGFloat { collapsedMark.intrinsicContentSize.width }

  private func showsCollapsedMark(expanded: Bool) -> Bool {
    !expanded && composerOptions.agentAsset != nil
  }

  /// The collapsed face of the run-config chip: the agent mark alone, tinted like text.
  private func renderCollapsedMark() {
    guard let asset = composerOptions.agentAsset,
          let mark = UIImage(named: asset, in: .main, compatibleWith: traitCollection) else { return }
    let side: CGFloat = 20
    let face = UIGraphicsImageRenderer(size: CGSize(width: side, height: side)).image { _ in
      mark.withTintColor(.label.resolvedColor(with: traitCollection)).draw(in: CGRect(x: 0, y: 0, width: side, height: side))
    }
    var configuration = UIButton.Configuration.plain()
    configuration.image = face.withRenderingMode(.alwaysOriginal)
    // The 44 pt target keeps its width but leans its padding leading, so the mark sits close
    // to the context ring and Send.
    configuration.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 18, bottom: 0, trailing: 6)
    collapsedMark.configuration = configuration
    collapsedMark.imageView?.alpha = movingAgentMark == nil ? 1 : 0
    collapsedMark.isEnabled = modelButton.isEnabled
    collapsedMark.accessibilityLabel = modelButton.accessibilityLabel
  }

  @objc private func openFromCollapsedMark() {
    // The card's run config is a sheet: open it straight from the mark, no keyboard first.
    if cardStyle, let onRunConfig {
      guard state.editable, modelButton.isEnabled || composerOptions.agentAsset != nil else { return }
      return onRunConfig()
    }
    guard state.editable, input.becomeFirstResponder() else { return }
    // Opening runs on the expansion's curve; the panel follows once the chip has landed.
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.28) { [weak self] in
      guard let self, self.composerExpanded, !self.composerOptions.models.isEmpty else { return }
      self.presentComposerOptions()
    }
  }
  private func updateComposerOptions() {
    let permissions = composerOptions.permissions ?? []
    // Card style shows the mode inside the run-config chip (web's face), not as a shield button.
    permissionButton.isHidden = !composerExpanded || permissions.isEmpty || cardStyle
    permissionButton.isEnabled = state.editable && !state.sending && pendingDraft == nil
    permissionButton.accessibilityValue = permissions.first { $0.id == composerOptions.permissionId }?.title
      ?? String(localized: "model.useDefault", bundle: .lody)
    permissionButton.menu = UIMenu(title: String(localized: "model.tab.permission", bundle: .lody), children: permissions.map { option in
      UIAction(title: option.title, subtitle: option.description, state: option.id == composerOptions.permissionId ? .on : .off) { [weak self] _ in
        guard let self, self.permissionButton.isEnabled,
          self.composerOptions.permissions?.contains(where: { $0.id == option.id }) == true else { return }
        self.composerOptions.permissionId = option.id
        self.updateComposerOptions()
        self.onComposerOptionChange?(["modelId": self.composerOptions.modelId, "effort": self.composerOptions.effort, "permissionId": option.id])
      }
    })
    // Whenever the collapsed mark opens the run config, the expanded chip must too.
    let hasRunConfig = cardStyle && onRunConfig != nil
      && (composerOptions.agentName?.isEmpty == false || composerOptions.agentAsset != nil)
    modelButton.isHidden = !composerExpanded || (composerOptions.models.isEmpty && !hasRunConfig)
    modelButton.isEnabled = state.editable && !state.sending && pendingDraft == nil
    // Web's run-config chip: assistant mark, model · effort, and a fast bolt, in one line.
    let font = LodyTextStyle.subhead.uiFont
    let dot = NSAttributedString(string: "  ·  ", attributes: [.foregroundColor: UIColor.tertiaryLabel])
    let modelId = composerOptions.displayModelId ?? composerOptions.modelId
    let modelTitle: String
    if !modelId.isEmpty && modelId.lowercased() != "default" {
      modelTitle = composerOptions.models.first { $0.id == modelId }?.title ?? modelId
    } else {
      modelTitle = composerOptions.agentName.flatMap { $0.isEmpty ? nil : $0 } ?? String(localized: "model.title", bundle: .lody)
    }
    let title = NSMutableAttributedString(string: modelTitle, attributes: [.foregroundColor: UIColor.label])
    let effort = composerOptions.displayEffort ?? composerOptions.effort
    if !effort.isEmpty && effort.lowercased() != "default" {
      title.append(dot)
      title.append(NSAttributedString(string: composerOptions.effortTitle(for: effort), attributes: [.foregroundColor: UIColor.label]))
    }
    var summary = title.string
    if cardStyle, let mode = composerOptions.permissions?.first(where: { $0.id == composerOptions.permissionId }) {
      summary += " · " + mode.title
      let icon: LodyIcon?
      var tint = LodyUIColor.textSecondary
      switch mode.id {
      case "agent", "default": icon = .permissionDefault
      case "read-only": icon = .eye
      case "acceptEdits", "accept-edits": icon = .edit
      case "plan": icon = .permissionPlan
      case "agent-full-access", "danger-full-access", "dontAsk", "bypassPermissions", "yolo", "always-approve":
        icon = .permissionWarning
        tint = LodyUIColor.warningDefault
      case "auto", "auto_review", "agent-auto-review":
        icon = nil
        title.append(dot)
        title.append(NSAttributedString(string: "Auto", attributes: [.foregroundColor: tint]))
      default: icon = nil
      }
      if let icon {
        let mark = NSTextAttachment()
        mark.image = icon.uiImage?.withTintColor(tint, renderingMode: .alwaysOriginal)
        mark.bounds = CGRect(x: 0, y: font.descender, width: font.lineHeight, height: font.lineHeight)
        title.append(dot)
        title.append(NSAttributedString(attachment: mark))
      }
    }
    if composerOptions.fast == true {
      let symbol = NSTextAttachment()
      symbol.image = UIImage(systemName: "bolt", withConfiguration: UIImage.SymbolConfiguration(pointSize: font.pointSize, weight: .medium))?
        .withTintColor(.lodyAccent, renderingMode: .alwaysOriginal)
      title.append(dot)
      title.append(NSAttributedString(attachment: symbol))
    }
    var agentImage: UIImage?
    if let emoji = composerOptions.roleEmoji, !emoji.isEmpty {
      // An Agent Role leads with its emoji instead of the assistant's mark (web's Role face).
      title.addAttribute(.font, value: font, range: NSRange(location: 0, length: title.length))
      title.setAttributedString(roleFace(emoji: emoji, name: composerOptions.roleName ?? "", rest: title, font: font))
      summary = [composerOptions.roleName ?? "", summary].filter { !$0.isEmpty }.joined(separator: " · ")
    } else if let asset = composerOptions.agentAsset, let mark = UIImage(named: asset, in: .main, compatibleWith: traitCollection) {
      // Marks are template images: draw them in the title's ink so they read in dark mode.
      agentImage = UIGraphicsImageRenderer(size: CGSize(width: font.lineHeight, height: font.lineHeight)).image { _ in
        mark.withTintColor(.label.resolvedColor(with: traitCollection)).draw(in: CGRect(x: 0, y: 0, width: font.lineHeight, height: font.lineHeight))
      }.withRenderingMode(.alwaysOriginal)
    }
    title.addAttribute(.font, value: font, range: NSRange(location: 0, length: title.length))
    var configuration = UIButton.Configuration.plain()
    configuration.attributedTitle = AttributedString(title)
    configuration.image = agentImage
    configuration.imagePadding = 8
    configuration.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 8, bottom: 0, trailing: 8)
    configuration.baseForegroundColor = .label
    configuration.titleLineBreakMode = .byTruncatingTail
    modelButton.configuration = configuration
    modelButton.imageView?.alpha = movingAgentMark == nil ? 1 : 0
    modelButton.accessibilityLabel = String.localizedStringWithFormat(String(localized: "native.chat.composer.modelButton", bundle: .lody), String(describing: summary))
    modelButton.accessibilityValue = composerOptions.fast == true ? String(localized: "native.chat.composer.fast", bundle: .lody) + ": " + String(localized: "native.chat.composer.fastOn", bundle: .lody) : nil
    optionsPopover?.render(composerOptions)
    if !modelButton.isEnabled { optionsPopover?.dismiss(animated: true) }
    renderCollapsedMark()
  }
  /// The chip with an Agent Role: emoji, the Role's name, then model · effort · mode in secondary
  /// ink — or, when that does not fit the chip's room, the emoji right before the model.
  private func roleFace(emoji: String, name: String, rest: NSAttributedString, font: UIFont) -> NSAttributedString {
    let glyph = NSAttributedString(string: emoji + "  ", attributes: [.font: font])
    let compact = NSMutableAttributedString(attributedString: glyph)
    compact.append(rest)
    guard !name.isEmpty else { return compact }
    let named = NSMutableAttributedString(attributedString: glyph)
    named.append(NSAttributedString(string: name, attributes: [.font: font, .foregroundColor: UIColor.label]))
    named.append(NSAttributedString(string: "   ", attributes: [.font: font]))
    let quiet = NSMutableAttributedString(attributedString: rest)
    quiet.enumerateAttribute(.foregroundColor, in: NSRange(location: 0, length: quiet.length)) { value, range, _ in
      // Model and effort recede; status colour (a warning mode) and the dots keep theirs.
      if (value as? UIColor) == UIColor.label { quiet.addAttribute(.foregroundColor, value: UIColor.secondaryLabel, range: range) }
    }
    named.append(quiet)
    // The chip shares the bottom row with +, the usage ring and Send (44 pt each) and its own insets.
    let room = input.bounds.width - 44 * 2 - 24 - usageWidth.constant
    return room > 0 && named.size().width <= room ? named : compact
  }

#if !LODY_SHARE_EXTENSION
  private func renderUsage() {
    let usage = state.usage
    if let panel = usagePanel, panel.usage != usage { panel.dismiss(animated: false) }
    let visible = usage?.visible == true
    usageButton.isHidden = !visible
    usageWidth.constant = 0
    guard let usage, visible else {
      usagePanel?.dismiss(animated: false)
      return
    }
    // Sized to its content (ring, gap, percentage, 2 pt each side) so the agent mark, the ring
    // and Send sit close together.
    let font = UIFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
    let title = "\(Int((usage.percentage ?? 0).rounded()))%"
    var config = UIButton.Configuration.plain()
    config.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 2, bottom: 0, trailing: 2)
    config.imagePadding = 4
    config.baseForegroundColor = .secondaryLabel
    config.title = title
    config.image = ChatUsageRing.image(usage.percentage ?? 0)
    config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
      var result = incoming
      result.font = font
      return result
    }
    let titleWidth = (title as NSString).size(withAttributes: [.font: font]).width
    usageWidth.constant = ceil(ChatUsageRing.side + 4 + titleWidth + 4)
    if usage.isContextCompacting == true {
      config.title = nil
      config.image = nil
      config.showsActivityIndicator = true
    }
    usageButton.configuration = config
    usageButton.accessibilityLabel = usage.isContextCompacting == true ? ChatSessionUsage.text("compacting") : ChatSessionUsage.text("title")
    usageButton.accessibilityValue = ChatSessionUsage.used(usage.percentage ?? 0)
  }

  @objc func presentUsage() {
    guard let usage = state.usage, usage.visible, let controller = presenter(), usagePanel == nil else { return }
    let panel = ChatUsagePanel(usage: usage, now: usageNow)
    panel.modalPresentationStyle = .popover
    if let popover = panel.popoverPresentationController {
      popover.sourceView = usageButton
      popover.sourceRect = usageButton.bounds
      popover.permittedArrowDirections = .down
      popover.delegate = panel
    }
    usagePanel = panel
    controller.present(panel, animated: true)
  }
#endif

  @objc private func presentComposerOptions() {
    if cardStyle, let onRunConfig {
      guard modelButton.isEnabled else { return }
      return onRunConfig()
    }
    guard modelButton.isEnabled, let controller = presenter(), optionsPopover == nil else { return }
    let panel = ChatComposerModelPanel()
    panel.onModel = { [weak self] in self?.selectModel($0) }
    panel.onEffort = { [weak self] in self?.selectEffort($0) }
    panel.onFast = { [weak self] enabled in
      guard let self else { return }
      self.composerOptions.fast = enabled
      self.updateComposerOptions()
      self.onComposerOptionChange?(["modelId": self.composerOptions.modelId, "effort": self.composerOptions.effort, "fast": enabled])
    }
    panel.loadViewIfNeeded()
    panel.render(composerOptions)
    panel.modalPresentationStyle = .popover
    if let popover = panel.popoverPresentationController {
      popover.sourceView = modelButton
      popover.sourceRect = modelButton.bounds
      popover.permittedArrowDirections = .down
      popover.delegate = panel
    }
    optionsPopover = panel
    controller.present(panel, animated: true)
  }
  private func selectModel(_ id: String) {
    guard composerOptions.modelId != id else { return }
    composerOptions.displayModelId = nil
    composerOptions.displayEffort = nil
    composerOptions.modelId = id
    composerOptions.effort = ""
    composerOptions.efforts = []
    updateComposerOptions()
    onComposerOptionChange?(["modelId": id, "effort": ""])
  }
  private func selectEffort(_ id: String) {
    guard composerOptions.effort != id else { return }
    composerOptions.displayEffort = nil
    composerOptions.effort = id
    updateComposerOptions()
    onComposerOptionChange?(["modelId": composerOptions.modelId, "effort": id])
  }
  func setMentionResult(_ json: String) {
    struct Result: Decodable { let id: String; var path: String?; var item: ChatMentionItem? }
    guard let data = json.data(using: .utf8), let result = try? JSONDecoder().decode(Result.self, from: data), result.id != mentionResultID else { return }
    mentionResultID = result.id
    mentionNeedsFocus = true
    mentionPanel.finishBrowse(path: result.path, selectedItem: result.item)
    focusAfterMentionPicker()
  }
  private func focusAfterMentionPicker() {
    let focus = { [weak self] in
      guard let self, self.window != nil else { return }
      self.mentionNeedsFocus = false
      self.input.becomeFirstResponder()
      self.updateComposer()
    }
    if let transition = presenter()?.transitionCoordinator {
      transition.animate(alongsideTransition: nil) { _ in focus() }
    } else { focus() }
  }
  @objc private func openMentions() { mentionPanel.open(input: input) }
  func textViewDidChangeSelection(_ textView: UITextView) {
    guard activeMentionItems != nil else { return }
    updateComposer()
  }
  func textViewDidChange(_ textView: UITextView) {
    dictator.cancel()
    updateComposer()
    scheduleDraftSave()
  }
  func textViewDidBeginEditing(_ textView: UITextView) {
    onBeginEditing?()
    updateComposer()
  }
  func textViewDidEndEditing(_ textView: UITextView) {
    setFullScreen(false)
    updateComposer()
    saveDraft()
  }
  func textView(_ textView: UITextView, editMenuForTextIn range: NSRange, suggestedActions: [UIMenuElement]) -> UIMenu? {
    let action = #selector(ChatComposerInput.pastePlainText(_:))
    guard textView.canPerformAction(action, withSender: nil) else {
      return UIMenu(children: suggestedActions)
    }
    let plainText = UIAction(title: String(localized: "native.chat.composer.pastePlainText", bundle: .lody)) { [weak textView] _ in
      (textView as? ChatComposerInput)?.pastePlainText(nil)
    }
    return UIMenu(children: [plainText] + suggestedActions)
  }
  func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
    !relaying && (textView.text as NSString).length - range.length + (text as NSString).length <= 32000
  }
  /// Return never stops a running turn: with nothing to send, Send is Stop, and only a tap means it.
  private func submitFromKeyboard() {
    guard hasDraftText || !attachments.isEmpty || !quotes.isEmpty || (queueEdit?.keptAttachments.isEmpty == false) else { return }
    submit()
  }

  @objc private func submit() {
    guard send.isEnabled else { return }
    switch dictator.state {
    case .preparing, .listening:
      dictator.stop()
      return
    case .finishing:
      return
    case .idle where offersDictation:
      dictator.start()
      return
    case .idle:
      break
    }
    if let edit = queueEdit {
      if !quotes.isEmpty && quotesSupported?() != true {
        LodyToastOverlay.shared.show(message: ChatMessageQuote.upgradeMessage, kind: .warning)
        return
      }
      sendFeedback.impactOccurred(intensity: 0.85)
      if fullScreen { UIView.performWithoutAnimation { setFullScreen(false, animated: false) } }
      var payload: [String: Any] = [
        "cid": edit.cid,
        "id": edit.id,
        "text": input.markdown,
        "retainedIds": edit.keptAttachments.map(\.editId),
        "attachments": attachments.map {
          ["id": $0.id, "name": $0.name, "uri": $0.url.absoluteString, "kind": $0.isImage ? "image" : "file"]
        },
      ]
      if !quotes.isEmpty { payload["quotes"] = quotes.map(\.json) }
      onQueueEditSave?(payload)
      return
    }
    if previewBeforeSubmit?() == true { return }
    if state.running == true && input.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && attachments.isEmpty && quotes.isEmpty {
      onStop?()
      return
    }
    // Never send quotes as plain text to a computer that cannot read them; keep the draft.
    if !quotes.isEmpty && quotesSupported?() != true {
      LodyToastOverlay.shared.show(message: ChatMessageQuote.upgradeMessage, kind: .warning)
      return
    }
    sendFeedback.impactOccurred(intensity: 0.85)
    if fullScreen { UIView.performWithoutAnimation { setFullScreen(false, animated: false) } }
    let queued = queuesSubmission
    let guiding = guidesSubmission
    let id = UUID().uuidString.lowercased()
    let body = input.markdown
    var payload: [String: Any] = [
      "id": id, "queue": queued, "guide": guiding, "text": body, "displayText": input.text ?? body,
      "references": input.text == nil ? [] : input.chipReferences,
      "startedAt": Date().timeIntervalSince1970 * 1000,
      "attachments": attachments.map {
        ["id": $0.id, "name": $0.name, "uri": $0.url.absoluteString, "kind": $0.isImage ? "image" : "file"]
      },
    ]
    if !quotes.isEmpty { payload["quotes"] = quotes.map(\.json) }
    if state.isPaSession == true {
      payload["isPaSession"] = true
      payload["queue"] = false
    }
#if !LODY_SHARE_EXTENSION
    if let reply = paReplyTo {
      payload["paReplyTo"] = reply.wireDictionary
      pendingPaReplyTo = reply
      setPaReplyTo(nil, paDisplayName: paDisplayName)
    }
#endif
    if relaying || prepareSend?(payload) == true { return }
    commitSend(payload)
    onSend?(payload)
  }

  /// The creation host publishes once; the adopted composer starts the visual send later.
  func commitSend(_ payload: [String: Any]) {
    guard let id = payload["id"] as? String else { return }
    let queued = payload["queue"] as? Bool == true
    let guiding = payload["guide"] as? Bool == true
    let body = input.text ?? ""
    relaying = false
    if !queued && sendHandoff {
      if !body.isEmpty { ChatSendHandoff.begin(id: id, source: input, straight: guiding) }
      ChatSendHandoff.beginAttachments(id: id, attachments: attachments, source: attachmentBar)
    }
    LodyToastOverlay.shared.dismiss()
    input.serializedState.map { sentStates[id] = $0 }
    takeDraft()
    saveDraft()
    pendingSendID = id
    // A pushed creation page disappears with its keyboard. Ending editing earlier
    // lowers the form before its destination can receive the flying message.
    if dismissesKeyboardOnSend && input.isFirstResponder { input.resignFirstResponder() }
    updateComposer()
  }
  @objc private func reconnect() {
    guard let failed = failedDraft else { onReconnect?(); return }
    let restored = input.text.isEmpty && sentStates[failed.id].map { input.restore(state: $0) } == true
    if !restored { input.appendParagraphs(failed.text) }
    for item in failed.attachments where !attachments.contains(where: { $0.id == item.id }) {
      guard let url = URL(string: item.uri), url.isFileURL else { continue }
      attachments.append(ChatAttachment(id: item.id, name: item.name, url: url, isImage: item.kind == "image"))
    }
    for quote in failed.quotes ?? [] where !quotes.contains(where: { $0.id == quote.id }) { quotes.append(quote) }
    restoredSendID = failed.id
    failedDraft = nil
    updateComposer()
    saveDraft()
  }
}
