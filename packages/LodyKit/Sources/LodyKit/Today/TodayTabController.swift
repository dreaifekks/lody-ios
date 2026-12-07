import LodyCore
import LodyDesignSystem
import UIKit

/// Host-supplied pin capability and state for regular-width iPad layouts.
struct TodayPinState {
  let available: Bool
  let isPinned: Bool
  let onToggle: @MainActor () -> Void
}

/// Shared Lucide pin bar button matching Web's Today toolbar: tilted 45° in neutral ink when
/// unpinned, upright 0° in accent ink when pinned (without UIKit's heavy selected circle fill).
@MainActor
enum TodayPinBarButton {
  private static let unpinnedImage = renderIcon(rotated: true)
  private static let pinnedImage = renderIcon(rotated: false)

  static func make(pinned: Bool, action: @escaping @MainActor () -> Void) -> UIBarButtonItem {
    let item = UIBarButtonItem(
      image: pinned ? pinnedImage : unpinnedImage,
      primaryAction: UIAction { _ in action() }
    )
    item.accessibilityIdentifier = "today-nav-pin"
    let key = pinned ? "today.action.unpin" : "today.action.pin"
    item.accessibilityLabel = String(localized: String.LocalizationValue(key), bundle: .lody)
    item.accessibilityTraits = pinned ? [.button, .selected] : .button
    if pinned { item.tintColor = TodayPalette.accent }
    return item
  }

  private static func renderIcon(rotated: Bool) -> UIImage? {
    guard let base = LodyIcon.pin.uiImage else {
      return UIImage(systemName: rotated ? "pin" : "pin.fill")
    }
    let canvas = CGSize(width: 24, height: 24)
    let drawSize: CGFloat = 21
    let renderer = UIGraphicsImageRenderer(size: canvas)
    let rendered = renderer.image { context in
      let cg = context.cgContext
      cg.translateBy(x: canvas.width / 2, y: canvas.height / 2)
      if rotated {
        cg.rotate(by: .pi / 4)
      }
      base.draw(in: CGRect(x: -drawSize / 2, y: -drawSize / 2, width: drawSize, height: drawSize))
    }
    return rendered.withRenderingMode(.alwaysTemplate)
  }
}

/// Persistent Home tab / iPad detail-column host for Today daily notes.
/// Tracks account, workspace, and encryption-mode changes while delegating rendering to `TodayStreamController`.
@MainActor
final class TodayTabController: UIViewController {
  private let source: SessionSource
  private let service: TodayService
  var inDetailColumn = false
  var pinState: TodayPinState? {
    didSet { stream?.pinState = pinState }
  }

  private var activeScope: (userId: String, workspaceId: String)?
  private var stream: TodayStreamController?
  private var pendingTarget: (ownerUserId: String?, anchorDate: String?)?
  private var observers: [NSObjectProtocol] = []
  private var scrollObserver: NSObjectProtocol?

  init(source: SessionSource = .live, service: TodayService = .live) {
    self.source = source
    self.service = service
    super.init(nibName: nil, bundle: nil)
    title = String(localized: "today.title", bundle: .lody)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  isolated deinit {
    if let scrollObserver { NotificationCenter.default.removeObserver(scrollObserver) }
    observers.forEach(NotificationCenter.default.removeObserver)
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = TodayPalette.background
    observers = source.changes.map { name in
      NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.reconcile() }
      }
    }
    reconcile()
  }

  override func viewWillAppear(_ animated: Bool) {
    super.viewWillAppear(animated)
    reconcile()
  }

  override func didMove(toParent parent: UIViewController?) {
    super.didMove(toParent: parent)
    if parent != nil {
      reconcile()
      if let stream, let scrollView = stream.contentScrollView(for: .top) {
        LodyScrollEdges.bind(scrollView, to: self)
      }
    }
  }

  /// Navigates Today to a specific member and/or date (used by `lody://today` deep links and add-to-Today).
  func open(ownerUserId: String? = nil, anchorDate: String? = nil) {
    pendingTarget = (ownerUserId, anchorDate)
    if isViewLoaded {
      reconcile()
    }
  }

  /// Returns to the current viewer's local today and scrolls back to the top.
  func focusToday(animated: Bool = true) {
    let viewer = source.state.userId
    open(ownerUserId: viewer.isEmpty ? nil : viewer, anchorDate: TodayDateHelper.localToday())
    stream?.scrollToTop(animated: animated)
  }

  private func reconcile() {
    guard isViewLoaded else { return }
    let state = source.state
    guard !state.userId.isEmpty, !state.workspaceId.isEmpty else {
      teardownStream()
      updateEmptyState(signedIn: false)
      clearNavigationItems()
      return
    }
    updateEmptyState(signedIn: true)
    if let activeScope, activeScope.userId == state.userId, activeScope.workspaceId == state.workspaceId, let stream {
      if !stream.store.isPlaintext, service.workspaceMode(state.workspaceId) == .plaintext {
        stream.store.start()
      }
      applyPendingTarget(to: stream)
      return
    }
    teardownStream()
    let target = pendingTarget
    pendingTarget = nil
    let owner = (target?.ownerUserId?.isEmpty == false) ? target!.ownerUserId! : state.userId
    let anchor = target?.anchorDate ?? TodayDateHelper.localToday()
    let store = TodayStore(
      workspaceId: state.workspaceId,
      accountUserId: state.userId,
      ownerUserId: owner,
      anchorDate: anchor,
      source: source,
      service: service
    )
    let child = TodayStreamController(store: store)
    child.pinState = pinState
    activeScope = (state.userId, state.workspaceId)
    stream = child
    addChild(child)
    child.view.frame = view.bounds
    child.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    view.addSubview(child.view)
    child.didMove(toParent: self)
    scrollObserver = NotificationCenter.default.addObserver(
      forName: LodyScrollEdges.ownerChanged,
      object: child,
      queue: .main
    ) { [weak self, weak child] _ in
      MainActor.assumeIsolated {
        guard let self, let child, self.stream === child else { return }
        if let scrollView = child.contentScrollView(for: .top) {
          LodyScrollEdges.bind(scrollView, to: self)
        }
      }
    }
    if let scrollView = child.contentScrollView(for: .top) {
      LodyScrollEdges.bind(scrollView, to: self)
    }
  }

  private func applyPendingTarget(to stream: TodayStreamController) {
    guard let target = pendingTarget else { return }
    pendingTarget = nil
    stream.exitEditAndSelection()
    if let owner = target.ownerUserId, !owner.isEmpty, owner != stream.store.ownerUserId {
      stream.store.switchOwner(to: owner)
    }
    if let date = target.anchorDate, date != stream.store.anchorDate {
      stream.store.jumpToDate(date)
    }
  }

  private func teardownStream() {
    if let scrollObserver {
      NotificationCenter.default.removeObserver(scrollObserver)
      self.scrollObserver = nil
    }
    if let current = stream {
      current.exitEditAndSelection()
      if let scrollView = current.contentScrollView(for: .top) {
        LodyScrollEdges.unbind(scrollView, from: self)
      }
      current.store.dispose()
      current.willMove(toParent: nil)
      current.view.removeFromSuperview()
      current.removeFromParent()
    }
    stream = nil
    activeScope = nil
  }

  private func clearNavigationItems() {
    let navItem = enclosingPageNavigationItem()
    navItem.title = String(localized: "today.title", bundle: .lody)
    navItem.rightBarButtonItems = nil
  }

  private func enclosingPageNavigationItem() -> UINavigationItem {
    var cursor = parent
    while let current = cursor {
      if let page = current as? LodyPageController { return page.navigationItem }
      cursor = current.parent
    }
    return navigationItem
  }

  private func updateEmptyState(signedIn: Bool) {
    if signedIn {
      lodyContentUnavailable = nil
      return
    }
    var config = LodyEmptyConfiguration()
    config.image = LodyIcon.calendarDays.uiImage
    config.text = String(localized: "today.title", bundle: .lody)
    config.secondaryText = String(localized: "tabs.toast.signInFirst", bundle: .lody)
    lodyContentUnavailable = config
  }
}
