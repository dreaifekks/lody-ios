import LodyDesignSystem
import UIKit

/// Single active TextKit 2 editor mounted ONLY on the currently editing Today row (spec 7.2A).
/// Renders `@Session` and `@Member` mentions as naturally flowing multi-line inline spans while preserving
/// atomic entity selection, two-step Backspace deletion, and exact Loro `U+FFFC` round-tripping.
/// Never accesses `UITextView.layoutManager` so TextKit 2 remains active at all times.
@MainActor
final class TodayActiveEditorView: UIView, UITextViewDelegate {
  private let textView: TodayTextKit2TextView
  private(set) var nodeId: String = ""
  private(set) var date: String = ""
  private(set) var currentText: String = ""
  private(set) var currentMentions: [TodayMentionRef] = []
  private(set) var selectedMentionOffset: Int?
  private var rendered: TodayRenderedText = .empty
  private var isDone = false
  private var maxCapsuleWidth: CGFloat = 260
  private var isApplyingModel = false
  private var pendingSyncTask: Task<Void, Never>?

  var source: SessionSource = .live
  var memberName: (String) -> String? = { _ in nil }

  var onEditCommitted: ((_ nodeId: String, _ text: String, _ mentions: [TodayMentionRef], _ caretOffset: Int) -> Void)?
  var onSplit: ((_ nodeId: String, _ offset: Int) -> Void)?
  var onEnterOnEmpty: ((_ nodeId: String) -> Void)?
  var onMergeWithPrevious: ((_ nodeId: String) -> Void)?
  var onIndent: (() -> Void)?
  var onOutdent: (() -> Void)?
  var onCycleTodo: (() -> Void)?
  var onUndo: (() -> Void)?
  var onRedo: (() -> Void)?
  var onPasteText: ((_ nodeId: String, _ offset: Int, _ text: String) -> Void)?
  var onSelectionMentionChanged: ((_ mention: TodayMentionRef?) -> Void)?
  var onMentionTriggerChanged: ((_ query: String?, _ replaceRange: NSRange?) -> Void)?
  var onHeightChanged: (() -> Void)?
  var onEndEditing: (() -> Void)?

  var accessoryToolbar: UIView? {
    get { textView.inputAccessoryView }
    set { textView.inputAccessoryView = newValue }
  }

  var isEditing: Bool { textView.isFirstResponder }
  var currentCaretOffset: Int {
    rendered.modelOffset(forDisplayOffset: textView.selectedRange.location, snapInsideToEnd: true)
  }
  var selectedMention: TodayMentionRef? {
    guard let offset = selectedMentionOffset else { return nil }
    return currentMentions.first { $0.start == offset }
  }

  override init(frame: CGRect) {
    textView = TodayTextKit2TextView()
    super.init(frame: frame)
    backgroundColor = .clear
    textView.backgroundColor = .clear
    textView.isScrollEnabled = false
    textView.textContainerInset = UIEdgeInsets(top: 3, left: 0, bottom: 3, right: 0)
    textView.textContainer.lineFragmentPadding = 0
    textView.font = .dynamic(of: 16)
    textView.textColor = TodayPalette.label
    textView.tintColor = TodayPalette.accent
    textView.returnKeyType = .default
    textView.delegate = self
    textView.translatesAutoresizingMaskIntoConstraints = false
    textView.onBackwardDeleteAtZero = { [weak self] in
      guard let self, self.textView.markedTextRange == nil else { return }
      self.flushPendingEditNow()
      self.onMergeWithPrevious?(self.nodeId)
    }
    textView.onTapFlowingMention = { [weak self] span in
      guard let self else { return }
      self.selectMentionAtomically(modelOffset: span.modelOffset)
    }
    textView.onHardwareTab = { [weak self] shift in
      guard let self, self.textView.markedTextRange == nil else { return }
      self.flushPendingEditNow()
      if shift { self.onOutdent?() } else { self.onIndent?() }
    }
    textView.onHardwareCycleTodo = { [weak self] in
      guard let self, self.textView.markedTextRange == nil else { return }
      self.flushPendingEditNow()
      self.onCycleTodo?()
    }
    textView.onHardwareUndo = { [weak self] redo in
      guard let self, self.textView.markedTextRange == nil else { return }
      self.flushPendingEditNow()
      if redo { self.onRedo?() } else { self.onUndo?() }
    }
    textView.onPastePlain = { [weak self] pasted in
      guard let self else { return false }
      let needsRichPaste = pasted.contains("\n") || pasted.contains("lody://")
      guard needsRichPaste else { return false }
      self.flushPendingEditNow()
      self.onPasteText?(self.nodeId, self.currentCaretOffset, pasted)
      return true
    }
    addSubview(textView)
    NSLayoutConstraint.activate([
      textView.topAnchor.constraint(equalTo: topAnchor),
      textView.bottomAnchor.constraint(equalTo: bottomAnchor),
      textView.leadingAnchor.constraint(equalTo: leadingAnchor),
      textView.trailingAnchor.constraint(equalTo: trailingAnchor),
    ])
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  func mount(
    date: String,
    row: TodayNodeRow,
    maxWidth: CGFloat,
    caretOffset: Int?,
    toEnd: Bool = false,
    font: UIFont = .dynamic(of: 16),
    becomeFirstResponder: Bool = true
  ) {
    flushPendingEditNow()
    self.date = date
    self.nodeId = row.id
    self.currentText = row.text
    self.currentMentions = row.mentions
    self.isDone = row.todo == .done
    self.maxCapsuleWidth = max(120, maxWidth)
    self.selectedMentionOffset = nil
    textView.font = font
    renderAttributed(font: font, targetModelCaret: toEnd ? (currentText as NSString).length : caretOffset)
    onSelectionMentionChanged?(nil)
    updateMentionTrigger()
    if becomeFirstResponder, !textView.isFirstResponder {
      textView.becomeFirstResponder()
    }
  }

  func syncExternalRow(_ row: TodayNodeRow, maxWidth: CGFloat) {
    guard row.id == nodeId else { return }
    // Never clobber an active IME composition or local buffer that matches pending edits.
    guard textView.markedTextRange == nil, pendingSyncTask == nil else { return }
    let sameContent = row.text == currentText && row.mentions == currentMentions && (row.todo == .done) == isDone
    guard !sameContent else { return }
    let previousModelOffset = currentCaretOffset
    currentText = row.text
    currentMentions = row.mentions
    isDone = row.todo == .done
    maxCapsuleWidth = max(120, maxWidth)
    if let sel = selectedMentionOffset, !currentMentions.contains(where: { $0.start == sel }) {
      selectedMentionOffset = nil
      onSelectionMentionChanged?(nil)
    }
    let clampedModel = min(previousModelOffset, (currentText as NSString).length)
    renderAttributed(font: textView.font ?? .dynamic(of: 16), targetModelCaret: clampedModel)
  }

  func insertInlineNewline() {
    guard textView.markedTextRange == nil else { return }
    let modelRange = rendered.modelRange(forDisplayRange: textView.selectedRange)
    applyModelReplacement(range: modelRange, replacement: "\n")
  }

  func insertAtTrigger() {
    guard textView.markedTextRange == nil else { return }
    let modelRange = rendered.modelRange(forDisplayRange: textView.selectedRange)
    applyModelReplacement(range: modelRange, replacement: "@")
  }

  func flushPendingEditNow() {
    guard pendingSyncTask != nil else { return }
    pendingSyncTask?.cancel()
    pendingSyncTask = nil
    guard !nodeId.isEmpty else { return }
    onEditCommitted?(nodeId, currentText, currentMentions, currentCaretOffset)
  }

  func resignFocus() {
    flushPendingEditNow()
    selectedMentionOffset = nil
    onSelectionMentionChanged?(nil)
    onMentionTriggerChanged?(nil, nil)
    if textView.isFirstResponder {
      textView.resignFirstResponder()
    }
  }

  func measuredHeight(forWidth width: CGFloat) -> CGFloat {
    let fitted = textView.sizeThatFits(CGSize(width: max(40, width), height: .greatestFiniteMagnitude))
    return max(26, ceil(fitted.height))
  }

  /// Atomically highlights a flowing mention in edit mode without dismissing the keyboard (spec 4A).
  private func selectMentionAtomically(modelOffset: Int) {
    selectedMentionOffset = modelOffset
    renderAttributed(font: textView.font ?? .dynamic(of: 16), targetModelCaret: modelOffset + 1)
    onSelectionMentionChanged?(selectedMention)
    updateMentionTrigger()
  }

  private func clearSelectedMentionIfNeeded() {
    guard selectedMentionOffset != nil else { return }
    let caret = currentCaretOffset
    selectedMentionOffset = nil
    renderAttributed(font: textView.font ?? .dynamic(of: 16), targetModelCaret: caret)
    onSelectionMentionChanged?(nil)
  }

  private func renderAttributed(font: UIFont, targetModelCaret: Int?) {
    isApplyingModel = true
    defer { isApplyingModel = false }
    rendered = TodayRowRenderer.render(
      text: currentText,
      mentions: currentMentions,
      isDone: isDone,
      source: source,
      memberName: memberName,
      maxCapsuleWidth: maxCapsuleWidth,
      font: font,
      selectedMentionOffset: selectedMentionOffset,
      traits: traitCollection
    )
    textView.apply(rendered: rendered)
    let displayLoc: Int
    if let targetModelCaret {
      displayLoc = rendered.displayOffset(forModelOffset: min(max(targetModelCaret, 0), (currentText as NSString).length))
    } else {
      displayLoc = min(textView.selectedRange.location, rendered.attributed.length)
    }
    textView.selectedRange = NSRange(location: displayLoc, length: 0)
    resetPlainTypingAttributes(font: font)
  }

  private func resetPlainTypingAttributes(font: UIFont) {
    let paragraph = NSMutableParagraphStyle()
    paragraph.lineSpacing = 4
    paragraph.lineBreakMode = .byWordWrapping
    var attrs: [NSAttributedString.Key: Any] = [
      .font: font,
      .foregroundColor: isDone ? TodayPalette.tertiaryLabel : TodayPalette.label,
      .paragraphStyle: paragraph,
    ]
    if isDone {
      attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
      attrs[.strikethroughColor] = TodayPalette.tertiaryLabel
    }
    textView.typingAttributes = attrs
  }

  private func applyModelReplacement(range: NSRange, replacement: String) {
    let nsText = currentText as NSString
    let safeLoc = min(max(range.location, 0), nsText.length)
    let safeLen = min(max(range.length, 0), nsText.length - safeLoc)
    let safeRange = NSRange(location: safeLoc, length: safeLen)
    let delta = (replacement as NSString).length - safeRange.length

    currentText = nsText.replacingCharacters(in: safeRange, with: replacement)
    var updatedMentions: [TodayMentionRef] = []
    for mention in currentMentions {
      if mention.start < safeRange.location {
        updatedMentions.append(mention)
      } else if mention.start >= safeRange.location + safeRange.length {
        updatedMentions.append(TodayMentionRef(start: mention.start + delta, kind: mention.kind, id: mention.id))
      }
    }
    currentMentions = updatedMentions
    selectedMentionOffset = nil
    onSelectionMentionChanged?(nil)

    let nextModelCaret = safeRange.location + (replacement as NSString).length
    renderAttributed(font: textView.font ?? .dynamic(of: 16), targetModelCaret: nextModelCaret)
    scheduleSync()
    updateMentionTrigger()
    onHeightChanged?()
  }

  /// Collapses a flowing attributed string back into Loro `(text, mentions)` where each atomic mention is 1 `U+FFFC`.
  private func collapseDisplayToModel(_ attr: NSAttributedString) -> (String, [TodayMentionRef]) {
    var out = ""
    var mentions: [TodayMentionRef] = []
    let nsString = attr.string as NSString
    let full = NSRange(location: 0, length: attr.length)
    var modelOffset = 0
    var lastEmittedMentionTag: Int?

    attr.enumerateAttributes(in: full, options: []) { attrs, range, _ in
      if let kind = attrs[.todayMentionKind] as? String, !kind.isEmpty,
         let id = attrs[.todayMentionId] as? String, !id.isEmpty,
         let tag = attrs[.todayMentionOffset] as? Int {
        if lastEmittedMentionTag != tag {
          out.append(TodayRowRenderer.mentionScalar)
          mentions.append(TodayMentionRef(start: modelOffset, kind: kind, id: id))
          modelOffset += 1
          lastEmittedMentionTag = tag
        }
      } else {
        lastEmittedMentionTag = nil
        let chunk = nsString.substring(with: range)
        out.append(chunk)
        modelOffset += (chunk as NSString).length
      }
    }
    return (out, mentions)
  }

  private func scheduleSync() {
    pendingSyncTask?.cancel()
    let targetNode = nodeId
    let textSnapshot = currentText
    let mentionsSnapshot = currentMentions
    let caretSnapshot = currentCaretOffset
    pendingSyncTask = Task { @MainActor [weak self] in
      try? await Task.sleep(for: .milliseconds(80))
      guard let self, !Task.isCancelled, self.nodeId == targetNode else { return }
      self.pendingSyncTask = nil
      self.onEditCommitted?(targetNode, textSnapshot, mentionsSnapshot, caretSnapshot)
    }
  }

  private func updateMentionTrigger() {
    guard textView.isFirstResponder, textView.markedTextRange == nil else {
      onMentionTriggerChanged?(nil, nil)
      return
    }
    let selection = textView.selectedRange
    guard selection.length == 0 else {
      onMentionTriggerChanged?(nil, nil)
      return
    }
    let modelCaret = rendered.modelOffset(forDisplayOffset: selection.location, snapInsideToEnd: true)
    guard modelCaret > 0 else {
      onMentionTriggerChanged?(nil, nil)
      return
    }
    let nsText = currentText as NSString
    guard modelCaret <= nsText.length else {
      onMentionTriggerChanged?(nil, nil)
      return
    }
    let prefix = nsText.substring(to: modelCaret)
    guard let match = prefix.range(of: "(?:^|\\s)[@\\u{FF20}][^\\s@\\u{FF20}\\u{FFFC}]*$", options: .regularExpression),
          let atIdx = prefix[match].firstIndex(where: { $0 == "@" || $0 == "\u{FF20}" }) else {
      onMentionTriggerChanged?(nil, nil)
      return
    }
    let triggerRange = NSRange(atIdx..<prefix.endIndex, in: prefix)
    let query = String(prefix[prefix.index(after: atIdx)...])
    onMentionTriggerChanged?(query, triggerRange)
  }

  // MARK: - UITextViewDelegate

  func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
    guard !isApplyingModel else { return true }
    // Pause outline shortcuts during CJK IME composition (spec: Outline editing).
    if textView.markedTextRange != nil { return true }

    // Enter splits line or promotes empty indented line.
    if text == "\n" {
      flushPendingEditNow()
      if currentText.isEmpty {
        onEnterOnEmpty?(nodeId)
      } else {
        let modelSplit = rendered.modelOffset(forDisplayOffset: range.location, snapInsideToEnd: true)
        onSplit?(nodeId, modelSplit)
      }
      return false
    }

    // Two-step atomic Backspace on flowing mention spans (spec 4A).
    if text.isEmpty, range.length == 1 {
      // Check if Backspace is trying to delete the final character (or any character) of an atomic mention span.
      if let span = rendered.span(atDisplayIndex: range.location) {
        if selectedMentionOffset == span.modelOffset {
          // Step 2: already highlighted -> delete entire atomic mention as one unit.
          applyModelReplacement(range: NSRange(location: span.modelOffset, length: 1), replacement: "")
          return false
        }
        // Step 1: highlight entire mention and reveal Open/Status toolbar buttons without deleting.
        selectMentionAtomically(modelOffset: span.modelOffset)
        return false
      }
    }

    // If a mention is currently highlighted and user types plain text, clear highlight and insert after mention.
    if !currentMentions.isEmpty || text.isEmpty {
      let modelRange = rendered.modelRange(forDisplayRange: range)
      applyModelReplacement(range: modelRange, replacement: text)
      return false
    }
    return true
  }

  func textViewDidChange(_ textView: UITextView) {
    guard !isApplyingModel else { return }
    guard textView.markedTextRange == nil else {
      onHeightChanged?()
      return
    }
    let attr = textView.attributedText ?? NSAttributedString()
    let (rebuiltText, rebuiltMentions) = collapseDisplayToModel(attr)
    if rebuiltText != currentText || rebuiltMentions != currentMentions {
      let rawDisplayLoc = textView.selectedRange.location
      currentText = rebuiltText
      currentMentions = rebuiltMentions
      if !rebuiltMentions.isEmpty {
        // Re-sync rendered span map cleanly after IME commit.
        let approxModel = rendered.modelOffset(forDisplayOffset: rawDisplayLoc, snapInsideToEnd: true)
        renderAttributed(font: textView.font ?? .dynamic(of: 16), targetModelCaret: min(approxModel, (currentText as NSString).length))
      }
      scheduleSync()
    }
    updateMentionTrigger()
    onHeightChanged?()
  }

  func textViewDidChangeSelection(_ textView: UITextView) {
    guard !isApplyingModel, textView.markedTextRange == nil else { return }
    let sel = textView.selectedRange
    resetPlainTypingAttributes(font: textView.font ?? .dynamic(of: 16))

    // Prevent caret from ever landing strictly inside an atomic flowing mention span.
    if sel.length == 0,
       let span = rendered.spans.first(where: { sel.location > $0.displayRange.location && sel.location < NSMaxRange($0.displayRange) }) {
      selectMentionAtomically(modelOffset: span.modelOffset)
      return
    }

    // If caret moved away from the currently selected mention's trailing boundary, clear highlight.
    if let selOffset = selectedMentionOffset,
       let span = rendered.span(atModelOffset: selOffset) {
      let atEnd = sel.length == 0 && sel.location == NSMaxRange(span.displayRange)
      if !atEnd {
        clearSelectedMentionIfNeeded()
      }
    }
    updateMentionTrigger()
  }

  func textViewDidEndEditing(_ textView: UITextView) {
    flushPendingEditNow()
    onMentionTriggerChanged?(nil, nil)
    onEndEditing?()
  }
}

/// Pure TextKit 2 UITextView subclass intercepting backward delete at offset 0, hardware keys,
/// multi-line mention backdrop rendering, and atomic flowing mention taps.
@MainActor
private final class TodayTextKit2TextView: UITextView {
  private let mentionBackdrop = TodayMentionBackdropView()
  private var renderedText: TodayRenderedText = .empty

  var onBackwardDeleteAtZero: (() -> Void)?
  var onTapFlowingMention: ((TodayMentionSpan) -> Void)?
  var onHardwareTab: ((Bool) -> Void)?
  var onHardwareCycleTodo: (() -> Void)?
  var onHardwareUndo: ((Bool) -> Void)?
  var onPastePlain: ((String) -> Bool)?

  init() {
    super.init(frame: .zero, textContainer: nil)
    insertSubview(mentionBackdrop, at: 0)
    let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
    tap.cancelsTouchesInView = false
    addGestureRecognizer(tap)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  func apply(rendered: TodayRenderedText) {
    renderedText = rendered
    attributedText = rendered.attributed
    setNeedsLayout()
    if bounds.width > 0, (!renderedText.spans.isEmpty || !mentionBackdrop.segments.isEmpty) {
      mentionBackdrop.update(for: self, spans: renderedText.spans)
    }
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    mentionBackdrop.frame = bounds
    if mentionBackdrop.superview === self, subviews.first !== mentionBackdrop {
      sendSubviewToBack(mentionBackdrop)
    }
    if bounds.width > 0, (!renderedText.spans.isEmpty || !mentionBackdrop.segments.isEmpty) {
      mentionBackdrop.update(for: self, spans: renderedText.spans)
    }
  }

  override func deleteBackward() {
    if markedTextRange == nil, selectedRange.location == 0, selectedRange.length == 0 {
      onBackwardDeleteAtZero?()
      return
    }
    super.deleteBackward()
  }

  override func paste(_ sender: Any?) {
    if let text = UIPasteboard.general.string, onPastePlain?(text) == true {
      return
    }
    super.paste(sender)
  }

  override var keyCommands: [UIKeyCommand]? {
    let tab = UIKeyCommand(input: "\t", modifierFlags: [], action: #selector(keyTab))
    tab.wantsPriorityOverSystemBehavior = true
    let shiftTab = UIKeyCommand(input: "\t", modifierFlags: [.shift], action: #selector(keyShiftTab))
    shiftTab.wantsPriorityOverSystemBehavior = true
    let todo = UIKeyCommand(input: "\r", modifierFlags: [.command], action: #selector(keyCycleTodo))
    todo.wantsPriorityOverSystemBehavior = true
    let undo = UIKeyCommand(input: "z", modifierFlags: [.command], action: #selector(keyUndo))
    let redo = UIKeyCommand(input: "z", modifierFlags: [.command, .shift], action: #selector(keyRedo))
    return (super.keyCommands ?? []) + [tab, shiftTab, todo, undo, redo]
  }

  @objc private func keyTab() { onHardwareTab?(false) }
  @objc private func keyShiftTab() { onHardwareTab?(true) }
  @objc private func keyCycleTodo() { onHardwareCycleTodo?() }
  @objc private func keyUndo() { onHardwareUndo?(false) }
  @objc private func keyRedo() { onHardwareUndo?(true) }

  /// Edit-mode tap on ANY wrapped line of a flowing mention selects it atomically without dismissing keyboard (spec 4A).
  @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
    guard isFirstResponder, markedTextRange == nil else { return }
    let point = gesture.location(in: self)
    if let (span, _) = TodayMentionHitTest.hitSpan(in: self, spans: renderedText.spans, at: point) {
      onTapFlowingMention?(span)
    }
  }
}
