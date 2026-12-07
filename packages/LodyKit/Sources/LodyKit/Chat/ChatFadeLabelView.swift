import ChatKitCore
import ChatKit
import CoreText
import Litext
import UIKit

final class ChatFadeLayout: TextLabel.Layout {
  var fades: () -> [CKTextFade.RangeFade] = { [] }
  var shines: () -> Bool = { false }
  var displayScale: () -> CGFloat = { 1 }
  var sourceText = NSAttributedString()
  private var cachedTextWidth: (size: CGSize, text: NSAttributedString, width: CGFloat)?

  override func draw(in context: CGContext, visibleRect: CGRect?) {
    super.draw(in: context, visibleRect: visibleRect)
    guard shines() else { return }
    let textWidth: CGFloat
    if let cached = cachedTextWidth, cached.size == containerSize, cached.text.isEqual(to: sourceText) {
      textWidth = cached.width
    } else {
      let computed = min(
        containerSize.width,
        max(1, sizeThatFits(CGSize(width: containerSize.width, height: .greatestFiniteMagnitude)).width)
      )
      cachedTextWidth = (containerSize, sourceText, computed)
      textWidth = computed
    }
    let bounds = CGRect(origin: .zero, size: containerSize)
    let overlay = CKTextShine.overlay(
      for: CGRect(x: 0, y: 0, width: textWidth, height: containerSize.height),
      height: containerSize.height,
      at: CACurrentMediaTime()
    )
    guard let mask = CKTextShine.mask(
      size: containerSize,
      scale: displayScale(),
      overlay: overlay
    ) else { return }
    context.saveGState()
    context.clip(to: bounds, mask: mask)
    context.setBlendMode(.copy)
    context.setAlpha(0.32)
    super.draw(in: context, visibleRect: visibleRect)
    context.restoreGState()
  }

  override func draw(line: CTLine, at index: Int, in context: CGContext) {
    let time = CACurrentMediaTime()
    let lineRange = CTLineGetStringRange(line)
    let ranges = fades()
    var lower = 0
    var upper = ranges.count
    while lower < upper {
      let middle = (lower + upper) / 2
      if NSMaxRange(ranges[middle].range) <= lineRange.location { lower = middle + 1 }
      else { upper = middle }
    }
    var end = lower
    while end < ranges.count && ranges[end].range.location < lineRange.location + lineRange.length { end += 1 }
    let active = ranges[lower..<end].filter { $0.opacity(at: time) < 1 }
    guard !active.isEmpty else { CTLineDraw(line, context); return }
    func opacity(at character: CFIndex) -> CGFloat {
      var low = 0
      var high = active.count
      while low < high {
        let middle = (low + high) / 2
        if NSMaxRange(active[middle].range) <= character { low = middle + 1 }
        else { high = middle }
      }
      guard low < active.count, NSLocationInRange(character, active[low].range) else { return 1 }
      return CGFloat(active[low].opacity(at: time))
    }
    for run in CTLineGetGlyphRuns(line) as! [CTRun] {
      let count = CTRunGetGlyphCount(run)
      guard count > 0 else { continue }
      let runRange = CTRunGetStringRange(run)
      guard active.contains(where: { NSIntersectionRange($0.range, NSRange(location: runRange.location, length: runRange.length)).length > 0 }) else {
        CTRunDraw(run, context, CFRange(location: 0, length: 0))
        continue
      }
      var indices = [CFIndex](repeating: 0, count: count)
      CTRunGetStringIndices(run, CFRange(location: 0, length: 0), &indices)
      var start = 0
      var current = opacity(at: indices[0])
      for glyph in 1...count {
        let next = glyph < count ? opacity(at: indices[glyph]) : -1
        guard next != current else { continue }
        context.saveGState()
        context.setAlpha(current)
        CTRunDraw(run, context, CFRange(location: start, length: glyph - start))
        context.restoreGState()
        start = glyph
        current = next
      }
    }
  }
}

/// Fades newly rendered graphemes in while a message streams. Ticks only redraw;
/// they never touch the attributed string or the layout.
final class ChatFadeLabelView: TextLabelView {
  private var fade = CKTextFade()
  private(set) var timer: Timer?
  private(set) var timerInterval: TimeInterval = 0
  private var animateNext = false
  private var resetNext = false
  private var wasAnimating = false
  private var shineEnabled = false
  private var displayActive = true
  private var appActive = UIApplication.shared.applicationState == .active
  private var observingLifecycle = false
  private weak var fadeLayout: ChatFadeLayout?
  private var fadeRect: CGRect?
  private var fadeRectSize: CGSize = .zero
  private var activeTouch: ObjectIdentifier?
  private var lastEndedTouch: (id: ObjectIdentifier, timestamp: TimeInterval)?
  var isFading: Bool {
    window != nil && !UIAccessibility.isReduceMotionEnabled && fade.isAnimating(at: CACurrentMediaTime())
  }

  func setShine(_ on: Bool) {
    guard shineEnabled != on else { pokeTimer(); return }
    shineEnabled = on
    setNeedsDisplay()
    pokeTimer()
  }

  func setDisplayActive(_ active: Bool) {
    guard displayActive != active else { return }
    displayActive = active
    setNeedsDisplay()
    pokeTimer()
  }

  func prepare(animate: Bool, reset: Bool) {
    animateNext = animate
    if reset { resetNext = true }
  }

  override var attributedText: NSAttributedString {
    didSet {
      fadeRect = nil
      let animate = animateNext && window != nil && !UIAccessibility.isReduceMotionEnabled
      guard animate else { finishAnimation(); return }
      if resetNext {
        fade.update("", animate: false, at: CACurrentMediaTime(), reset: true)
      } else if !wasAnimating {
        fade.update(oldValue.string, animate: false, at: CACurrentMediaTime(), reset: true)
      }
      fade.update(attributedText.string, animate: animate, at: CACurrentMediaTime())
      resetNext = false
      wasAnimating = true
      pokeTimer()
    }
  }

  func finishAnimation() {
    fade = CKTextFade()
    wasAnimating = false
    resetNext = false
    timer?.invalidate()
    timer = nil
    setNeedsDisplay()
    pokeTimer()
  }

  override func makeTextLayout(_ attributedText: NSAttributedString) -> TextLabel.Layout {
    let layout = ChatFadeLayout(attributedString: attributedText)
    layout.sourceText = attributedText
    fadeLayout = layout
    layout.fades = { [weak self] in self?.fade.active ?? [] }
    layout.shines = { [weak self] in
      guard let self else { return false }
      return self.shineEnabled && self.displayActive && self.appActive && !UIAccessibility.isReduceMotionEnabled
    }
    layout.displayScale = { [weak self] in max(1, self?.traitCollection.displayScale ?? 1) }
    return layout
  }

  private func redrawFade() {
    guard !(shineEnabled && displayActive), let layout = fadeLayout, layout.containerSize == bounds.size,
          let first = fade.active.first, let last = fade.active.last else {
      setNeedsDisplay()
      return
    }
    if fadeRect == nil || fadeRectSize != bounds.size {
      fadeRectSize = bounds.size
      let range = NSUnionRange(first.range, last.range)
      let rect = layout.rects(for: range).reduce(CGRect.null) { $0.union($1) }
      if !rect.isNull {
        // Rects are in CoreText coordinates. Include whole line width and a
        // little ink overhang; UIKit retains all pixels outside this dirty area.
        fadeRect = CGRect(x: 0, y: bounds.height - rect.maxY - 4,
          width: bounds.width, height: rect.height + 8).intersection(bounds)
      }
    }
    if let fadeRect { setNeedsDisplay(fadeRect) }
    else { setNeedsDisplay() }
  }

  override func didMoveToWindow() {
    super.didMoveToWindow()
    if !observingLifecycle {
      observingLifecycle = true
      let center = NotificationCenter.default
      center.addObserver(self, selector: #selector(appWillResignActive), name: UIApplication.willResignActiveNotification, object: nil)
      center.addObserver(self, selector: #selector(appDidBecomeActive), name: UIApplication.didBecomeActiveNotification, object: nil)
    }
    appActive = UIApplication.shared.applicationState == .active
    if window == nil {
      activeTouch = nil
      lastEndedTouch = nil
      finishAnimation()
    }
    pokeTimer()
  }

  @objc private func appWillResignActive() {
    appActive = false
    setNeedsDisplay()
    pokeTimer()
  }

  @objc private func appDidBecomeActive() {
    appActive = UIApplication.shared.applicationState == .active
    setNeedsDisplay()
    pokeTimer()
  }

  // UIScrollView delayed-touch flush on iOS 27 can deliver touchesEnded twice
  // for a single quick tap (<150ms), causing Litext to dispatch a link twice.
  override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
    if touches.count == 1, let touch = touches.first {
      let id = ObjectIdentifier(touch)
      if let last = lastEndedTouch, last.id == id, last.timestamp == touch.timestamp { return }
      activeTouch = id
    } else {
      activeTouch = nil
    }
    super.touchesBegan(touches, with: event)
  }

  override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
    if touches.count == 1, let touch = touches.first {
      let id = ObjectIdentifier(touch)
      if let last = lastEndedTouch, last.id == id, last.timestamp == touch.timestamp { return }
      guard activeTouch == id else { return }
      activeTouch = nil
      lastEndedTouch = (id, touch.timestamp)
    } else {
      activeTouch = nil
    }
    super.touchesEnded(touches, with: event)
  }

  override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
    activeTouch = nil
    super.touchesCancelled(touches, with: event)
  }

  private func pokeTimer() {
    let now = CACurrentMediaTime()
    let fading = fade.isAnimating(at: now)
    let activeShine = shineEnabled && displayActive
    let keep = window != nil && appActive && !UIAccessibility.isReduceMotionEnabled && (activeShine || fading)
    guard keep else {
      timer?.invalidate()
      timer = nil
      timerInterval = 0
      return
    }
    let desiredInterval: TimeInterval = fading ? (1.0 / 60) : (1.0 / 30)
    if timer != nil && timerInterval == desiredInterval { return }
    timer?.invalidate()
    timer = nil
    timerInterval = desiredInterval
    let ticker = Timer(timeInterval: desiredInterval, repeats: true) { [weak self] timer in
      guard self != nil else { timer.invalidate(); return }
      MainActor.assumeIsolated {
        guard let self else { return }
        self.redrawFade()
        self.pokeTimer()
      }
    }
    ticker.tolerance = fading ? 0.004 : 0.008
    timer = ticker
    RunLoop.main.add(ticker, forMode: .common)
  }
}
