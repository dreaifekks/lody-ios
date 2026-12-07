import LodyDesignSystem
import UIKit

/// Device-local preferences for the iPad pinned Today column, matching Web's
/// `todayPinnedAtom` and `todayColumnWidthAtom`.
@MainActor
enum TodayPinnedPreferences {
  static let pinnedKey = "todayPinned"
  static let widthKey = "todayPinnedColumnWidth"

  static func loadPinned() -> Bool {
    UserDefaults.standard.bool(forKey: pinnedKey)
  }

  static func storePinned(_ pinned: Bool) {
    UserDefaults.standard.set(pinned, forKey: pinnedKey)
  }

  static func loadWidth() -> CGFloat {
    let raw = UserDefaults.standard.double(forKey: widthKey)
    guard raw > 0 else { return PinnedTodayLayout.defaultWidth }
    return PinnedTodayLayout.clampStoredWidth(CGFloat(raw))
  }

  static func storeWidth(_ width: CGFloat) {
    let clamped = PinnedTodayLayout.clampStoredWidth(width)
    UserDefaults.standard.set(Double(clamped), forKey: widthKey)
  }

  static func resetForTesting() {
    UserDefaults.standard.removeObject(forKey: pinnedKey)
    UserDefaults.standard.removeObject(forKey: widthKey)
  }
}

/// Pure geometry resolver for the pinned Today column inside the secondary split container.
enum PinnedTodayLayout {
  static let defaultWidth: CGFloat = 360
  static let minTodayWidth: CGFloat = 280
  static let maxTodayWidth: CGFloat = 520
  static let minMainWidth: CGFloat = 340
  static let minimumContainerWidth: CGFloat = minTodayWidth + minMainWidth

  struct Geometry: Equatable {
    let showsColumn: Bool
    let todayWidth: CGFloat
    let mainWidth: CGFloat
    let minWidth: CGFloat
    let maxWidth: CGFloat
  }

  static func clampStoredWidth(_ width: CGFloat) -> CGFloat {
    min(max(width.rounded(), minTodayWidth), maxTodayWidth)
  }

  static func canFit(containerWidth: CGFloat, regular: Bool, folded: Bool, panelOpen: Bool) -> Bool {
    regular && !folded && !panelOpen && containerWidth >= minimumContainerWidth
  }

  static func resolve(
    containerWidth: CGFloat,
    preferredWidth: CGFloat,
    pinned: Bool,
    regular: Bool,
    folded: Bool,
    panelOpen: Bool
  ) -> Geometry {
    let width = max(0, containerWidth)
    guard pinned, canFit(containerWidth: width, regular: regular, folded: folded, panelOpen: panelOpen) else {
      return Geometry(
        showsColumn: false,
        todayWidth: 0,
        mainWidth: width,
        minWidth: minTodayWidth,
        maxWidth: minTodayWidth
      )
    }
    let maxAllowed = max(minTodayWidth, min(maxTodayWidth, width - minMainWidth))
    let clampedToday = min(max(preferredWidth, minTodayWidth), maxAllowed).rounded()
    let mainWidth = max(0, width - clampedToday)
    return Geometry(
      showsColumn: true,
      todayWidth: clampedToday,
      mainWidth: mainWidth,
      minWidth: minTodayWidth,
      maxWidth: maxAllowed
    )
  }
}

/// Explicit `UINavigationController` wrapper for `PinnedTodaySplitController` in
/// `UISplitViewController(.doubleColumn)`. Providing a `UINavigationController` directly for
/// `.secondary` prevents UIKit from synthesizing an unowned wrapper navigation controller whose
/// visible bar pushes down `SessionController`'s page-owned header and adds a duplicate Back button
/// on compact widths.
@MainActor
final class PinnedTodayColumnNavigation: UINavigationController {
  let host: PinnedTodaySplitController

  init(host: PinnedTodaySplitController) {
    self.host = host
    super.init(rootViewController: host)
    super.setNavigationBarHidden(true, animated: false)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var childForStatusBarStyle: UIViewController? { host }

  override func viewDidLoad() {
    super.viewDidLoad()
    super.setNavigationBarHidden(true, animated: false)
  }

  override func viewWillAppear(_ animated: Bool) {
    super.viewWillAppear(animated)
    super.setNavigationBarHidden(true, animated: false)
  }

  override func setNavigationBarHidden(_ hidden: Bool, animated: Bool) {
    super.setNavigationBarHidden(true, animated: false)
  }
}

/// Secondary split host that keeps `mainNavigation` (Session / Schedules / placeholder) mounted at
/// all times and places a resizable `todayNavigation` column to its left when Today is pinned on
/// regular-width iPad layouts (`Chats | Today | Main`).
@MainActor
final class PinnedTodaySplitController: UIViewController, LodyNestedNavigationHost, UIPointerInteractionDelegate {
  let mainNavigation: UINavigationController
  let todayNavigation: UINavigationController
  var hostedNavigation: UINavigationController { mainNavigation }

  var onColumnVisibilityChanged: ((Bool) -> Void)?

  private(set) var isShowingTodayColumn = false
  private var pinned = false
  private var regular = false
  private var folded = false
  private var panelOpen = false
  private var preferredWidth: CGFloat = TodayPinnedPreferences.loadWidth()
  private var currentGeometry = PinnedTodayLayout.Geometry(
    showsColumn: false,
    todayWidth: 0,
    mainWidth: 0,
    minWidth: PinnedTodayLayout.minTodayWidth,
    maxWidth: PinnedTodayLayout.minTodayWidth
  )
  private var dragStartWidth: CGFloat = PinnedTodayLayout.defaultWidth
  private var isDraggingSash = false
  private var isHoveringSash = false
  private var isApplyingLayout = false

  private let dividerView = UIView()
  private let sashView = PinnedTodaySashView()
  private let sashIndicator = UIView()

  init(mainNavigation: UINavigationController) {
    self.mainNavigation = mainNavigation
    self.todayNavigation = UINavigationController()
    super.init(nibName: nil, bundle: nil)
    todayNavigation.view.accessibilityIdentifier = "ipad-today-pinned"
    LodyShell.shared.configureNavigation(todayNavigation)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  var canFitPinnedColumn: Bool {
    let width = isViewLoaded ? view.bounds.width : 0
    return PinnedTodayLayout.canFit(containerWidth: width, regular: regular, folded: folded, panelOpen: panelOpen)
  }

  /// Whether Today can be pinned from its current presentation (regular non-folded width wide enough
  /// for both columns, or already showing so the user can always unpin).
  var isPinAvailable: Bool {
    isShowingTodayColumn || canFitPinnedColumn
  }

  override var childForStatusBarStyle: UIViewController? { mainNavigation }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .lodyBackground
    view.accessibilityIdentifier = "ipad-detail-host"

    addChild(mainNavigation)
    mainNavigation.view.clipsToBounds = true
    todayNavigation.view.clipsToBounds = true
    view.addSubview(mainNavigation.view)
    mainNavigation.didMove(toParent: self)

    dividerView.backgroundColor = TodayPalette.separator
    dividerView.isUserInteractionEnabled = false
    dividerView.isHidden = true
    view.addSubview(dividerView)

    sashView.backgroundColor = .clear
    sashView.isHidden = true
    sashView.isAccessibilityElement = true
    sashView.accessibilityIdentifier = "today-pinned-sash"
    sashView.accessibilityLabel = String(localized: "today.action.resize", bundle: .lody)
    sashView.accessibilityTraits = .adjustable
    sashView.onStep = { [weak self] delta in
      self?.stepWidth(by: delta)
    }
    let pan = UIPanGestureRecognizer(target: self, action: #selector(handleSashPan(_:)))
    sashView.addGestureRecognizer(pan)
    let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleSashDoubleTap))
    doubleTap.numberOfTapsRequired = 2
    sashView.addGestureRecognizer(doubleTap)
    sashView.addInteraction(UIPointerInteraction(delegate: self))
    view.addSubview(sashView)

    sashIndicator.backgroundColor = TodayPalette.accent
    sashIndicator.layer.cornerRadius = 1
    sashIndicator.alpha = 0
    sashIndicator.isUserInteractionEnabled = false
    sashView.addSubview(sashIndicator)
  }

  override func viewDidLayoutSubviews() {
    super.viewDidLayoutSubviews()
    reconcileLayout(animated: false)
  }

  /// Updates the host's layout inputs from `HomeController`.
  func updateState(pinned: Bool, regular: Bool, folded: Bool, panelOpen: Bool, animated: Bool) {
    self.pinned = pinned
    self.regular = regular
    self.folded = folded
    self.panelOpen = panelOpen
    preferredWidth = TodayPinnedPreferences.loadWidth()
    guard isViewLoaded else { return }
    reconcileLayout(animated: animated)
  }

  /// Attaches a `LodyPageController` as the root of `todayNavigation` without triggering close callbacks.
  func setTodayRoot(_ page: LodyPageController) {
    if todayNavigation.viewControllers.first === page { return }
    page.isTransferringNavigation = true
    todayNavigation.setViewControllers([page], animated: false)
    page.isTransferringNavigation = false
  }

  /// Releases the root (and any pushed Focus pages) from `todayNavigation` cleanly before returning
  /// the root page to another container (such as the compact tab or detail column).
  func clearTodayRoot() {
    guard !todayNavigation.viewControllers.isEmpty else { return }
    let hosted = todayNavigation.viewControllers.compactMap { $0 as? LodyPageController }
    hosted.forEach { $0.isTransferringNavigation = true }
    todayNavigation.setViewControllers([], animated: false)
    hosted.forEach { $0.isTransferringNavigation = false }
  }

  func popTodayToRoot(animated: Bool) {
    guard todayNavigation.viewControllers.count > 1 else { return }
    todayNavigation.popToRootViewController(animated: animated && !UIAccessibility.isReduceMotionEnabled)
  }

  private func reconcileLayout(animated: Bool) {
    guard !isApplyingLayout, isViewLoaded else { return }
    isApplyingLayout = true
    defer { isApplyingLayout = false }

    let bounds = view.bounds
    let next = PinnedTodayLayout.resolve(
      containerWidth: bounds.width,
      preferredWidth: preferredWidth,
      pinned: pinned,
      regular: regular,
      folded: folded,
      panelOpen: panelOpen
    )
    currentGeometry = next
    let visibilityChanged = next.showsColumn != isShowingTodayColumn
    isShowingTodayColumn = next.showsColumn

    if next.showsColumn {
      attachTodayNavigationIfNeeded()
      dividerView.isHidden = false
      sashView.isHidden = false
    } else {
      dividerView.isHidden = true
      sashView.isHidden = true
      isDraggingSash = false
      isHoveringSash = false
      sashIndicator.alpha = 0
    }

    let applyFrames = { [self] in
      let scale = max(1, traitCollection.displayScale)
      let hairline = 1 / scale
      if next.showsColumn {
        todayNavigation.view.frame = CGRect(x: 0, y: 0, width: next.todayWidth, height: bounds.height)
        mainNavigation.view.frame = CGRect(
          x: next.todayWidth,
          y: 0,
          width: next.mainWidth,
          height: bounds.height
        )
        dividerView.frame = CGRect(x: next.todayWidth - hairline, y: 0, width: hairline, height: bounds.height)
        let sashTop = view.safeAreaInsets.top + 44
        let sashHeight = max(0, bounds.height - sashTop)
        sashView.frame = CGRect(x: next.todayWidth - 8, y: sashTop, width: 16, height: sashHeight)
        sashView.accessibilityValue = "\(Int(next.todayWidth)) pt"
        sashIndicator.frame = CGRect(x: 7, y: 12, width: 2, height: max(0, sashHeight - 24))
      } else {
        mainNavigation.view.frame = bounds
        if todayNavigation.parent != nil {
          todayNavigation.view.frame = CGRect(x: -next.minWidth, y: 0, width: next.minWidth, height: bounds.height)
        }
      }
      view.bringSubviewToFront(dividerView)
      view.bringSubviewToFront(sashView)
    }

    let shouldAnimate = animated && visibilityChanged && !UIAccessibility.isReduceMotionEnabled && view.window != nil
    if shouldAnimate {
      if next.showsColumn {
        // Slide the column in from the left edge without snapping main content abruptly.
        todayNavigation.view.frame = CGRect(x: -next.todayWidth, y: 0, width: next.todayWidth, height: bounds.height)
        todayNavigation.view.layoutIfNeeded()
      }
      UIView.animate(
        withDuration: 0.26,
        delay: 0,
        options: [.beginFromCurrentState, .curveEaseInOut, .allowUserInteraction],
        animations: applyFrames
      ) { [weak self] _ in
        guard let self, !self.isShowingTodayColumn else { return }
        self.detachTodayNavigationIfNeeded()
      }
    } else {
      applyFrames()
      if !next.showsColumn {
        detachTodayNavigationIfNeeded()
      }
    }

    if visibilityChanged {
      onColumnVisibilityChanged?(next.showsColumn)
    }
  }

  private func attachTodayNavigationIfNeeded() {
    guard todayNavigation.parent == nil else { return }
    addChild(todayNavigation)
    view.insertSubview(todayNavigation.view, belowSubview: mainNavigation.view)
    todayNavigation.didMove(toParent: self)
  }

  private func detachTodayNavigationIfNeeded() {
    guard todayNavigation.parent != nil else { return }
    todayNavigation.willMove(toParent: nil)
    todayNavigation.view.removeFromSuperview()
    todayNavigation.removeFromParent()
  }

  // MARK: - Resize sash

  @objc private func handleSashPan(_ gesture: UIPanGestureRecognizer) {
    guard isShowingTodayColumn else { return }
    switch gesture.state {
    case .began:
      isDraggingSash = true
      dragStartWidth = currentGeometry.todayWidth
      updateSashIndicator(animated: true)
      UIImpactFeedbackGenerator(style: .light).impactOccurred()
    case .changed:
      let delta = gesture.translation(in: view).x
      let candidate = dragStartWidth + delta
      let clamped = min(max(candidate, currentGeometry.minWidth), currentGeometry.maxWidth)
      preferredWidth = clamped.rounded()
      reconcileLayout(animated: false)
    case .ended, .cancelled, .failed:
      isDraggingSash = false
      TodayPinnedPreferences.storeWidth(preferredWidth)
      updateSashIndicator(animated: true)
    default:
      break
    }
  }

  @objc private func handleSashDoubleTap() {
    guard isShowingTodayColumn else { return }
    preferredWidth = PinnedTodayLayout.defaultWidth
    TodayPinnedPreferences.storeWidth(preferredWidth)
    let apply = { [self] in reconcileLayout(animated: false) }
    if UIAccessibility.isReduceMotionEnabled {
      apply()
    } else {
      UIView.animate(withDuration: 0.2, delay: 0, options: [.curveEaseInOut], animations: apply)
    }
  }

  private func stepWidth(by delta: CGFloat) {
    guard isShowingTodayColumn else { return }
    let next = min(max(currentGeometry.todayWidth + delta, currentGeometry.minWidth), currentGeometry.maxWidth)
    preferredWidth = next.rounded()
    TodayPinnedPreferences.storeWidth(preferredWidth)
    reconcileLayout(animated: false)
  }

  private func updateSashIndicator(animated: Bool) {
    let targetAlpha: CGFloat = (isDraggingSash || isHoveringSash) ? 1 : 0
    if animated && !UIAccessibility.isReduceMotionEnabled {
      UIView.animate(withDuration: 0.15) { [weak self] in
        self?.sashIndicator.alpha = targetAlpha
      }
    } else {
      sashIndicator.alpha = targetAlpha
    }
  }

  // MARK: - UIPointerInteractionDelegate

  func pointerInteraction(_ interaction: UIPointerInteraction, regionFor request: UIPointerRegionRequest, defaultRegion: UIPointerRegion) -> UIPointerRegion? {
    isShowingTodayColumn ? defaultRegion : nil
  }

  func pointerInteraction(_ interaction: UIPointerInteraction, styleFor region: UIPointerRegion) -> UIPointerStyle? {
    UIPointerStyle(shape: .verticalBeam(length: 28), constrainedAxes: [])
  }

  func pointerInteraction(_ interaction: UIPointerInteraction, willEnter region: UIPointerRegion, animator: any UIPointerInteractionAnimating) {
    isHoveringSash = true
    animator.addAnimations { [weak self] in
      self?.sashIndicator.alpha = 1
    }
  }

  func pointerInteraction(_ interaction: UIPointerInteraction, willExit region: UIPointerRegion, animator: any UIPointerInteractionAnimating) {
    isHoveringSash = false
    guard !isDraggingSash else { return }
    animator.addAnimations { [weak self] in
      self?.sashIndicator.alpha = 0
    }
  }
}

@MainActor
private final class PinnedTodaySashView: UIView {
  var onStep: ((CGFloat) -> Void)?

  override func accessibilityIncrement() {
    onStep?(16)
  }

  override func accessibilityDecrement() {
    onStep?(-16)
  }
}
