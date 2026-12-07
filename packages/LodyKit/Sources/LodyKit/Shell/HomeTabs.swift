import LodyDesignSystem
import UIKit

/// iPhone Home's top-level destinations. iPad keeps the split view and does not show tabs.
enum HomeTab: CaseIterable, Sendable {
  case chats, today, schedules, settings

  var icon: LodyIcon {
    switch self {
    case .chats: .sessions
    case .today: .calendarDays
    case .schedules: .clock
    case .settings: .settings
    }
  }

  var title: String {
    switch self {
    case .chats: String(localized: "home.tab.chats", bundle: .lody)
    case .today: String(localized: "today.title", bundle: .lody)
    case .schedules: String(localized: "schedules.title", bundle: .lody)
    case .settings: String(localized: "tabs.settings", bundle: .lody)
    }
  }
}

/// UIKit owns tab layout, minimization and the selected icon throughout each transition.
@MainActor
final class HomeTabsController: UITabBarController, UITabBarControllerDelegate {
  var onSelect: (HomeTab) -> Void = { _ in }
  var onCreate: () -> Void = {}
  var onDebug: () -> Void = {}
  private static let createID = "home-new-session"
  /// On systems without prominent tabs the create action floats above the tab bar's trailing edge instead of taking a tab.
  private lazy var floatingCreate: UIButton? = Self.makeFloatingCreate()
  private var floatingBarConstraint: NSLayoutConstraint?
  private static let floatingSize: CGFloat = 56
  private static let floatingMargin: CGFloat = 16

  private static func makeFloatingCreate() -> UIButton? {
    if #available(iOS 27.0, *) { return nil }
    var configuration = UIButton.Configuration.lodyProminent()
    configuration.image = LodyIcon.compose.uiImage?.withRenderingMode(.alwaysTemplate)
    configuration.cornerStyle = .capsule
    let button = UIButton(configuration: configuration)
    button.accessibilityIdentifier = createID
    button.layer.shadowColor = UIColor.black.cgColor
    button.layer.shadowOpacity = 0.18
    button.layer.shadowRadius = 8
    button.layer.shadowOffset = CGSize(width: 0, height: 3)
    return button
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    delegate = self
    // `mode` is iOS 18; earlier systems only have the classic tab bar.
    if #available(iOS 18.0, *) { mode = .tabBar }
    if #available(iOS 26.0, *) { tabBarMinimizeBehavior = .onScrollDown }
    tabBar.tintColor = LodyUIColor.accentFg
    tabBar.unselectedItemTintColor = LodyUIColor.iconSecondary
    tabBar.addGestureRecognizer(UILongPressGestureRecognizer(target: self, action: #selector(longPressed(_:))))
    if let floatingCreate {
      floatingCreate.addAction(UIAction { [weak self] _ in
        self?.onCreate()
      }, for: .primaryActionTriggered)
      floatingCreate.translatesAutoresizingMaskIntoConstraints = false
      view.addSubview(floatingCreate)
      let safeBottom = floatingCreate.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -Self.floatingMargin)
      safeBottom.priority = .defaultHigh
      floatingBarConstraint = floatingCreate.bottomAnchor.constraint(equalTo: tabBar.topAnchor, constant: -Self.floatingMargin)
      NSLayoutConstraint.activate([
        floatingCreate.widthAnchor.constraint(equalToConstant: Self.floatingSize),
        floatingCreate.heightAnchor.constraint(equalToConstant: Self.floatingSize),
        floatingCreate.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -Self.floatingMargin),
        safeBottom,
      ])
    }
  }

  override func viewDidLayoutSubviews() {
    super.viewDidLayoutSubviews()
    // UIKit inserts the selected tab's view on each switch; keep the action above it.
    if let floatingCreate {
      // UIKit can load the compact controller before attaching its tab bar on iPad.
      floatingBarConstraint?.isActive = tabBar.isDescendant(of: view)
      view.bringSubviewToFront(floatingCreate)
    }
  }

  func install(navigation: @escaping (HomeTab) -> UINavigationController) {
    // Restore roots moved into the regular-width detail column even when UIKit has
    // already resolved a tab's provider. Each navigation keeps its original tab:
    // UIKit rejects a controller resolved by one UITab being handed to another, so a
    // second compact install (folding an iPhone Duo again) must reuse the first tabs.
    let navigations = HomeTab.allCases.map { ($0, navigation($0)) }
    if #available(iOS 18.0, *) {
      if tabs.isEmpty { installTabs(navigations) }
    } else if viewControllers == nil {
      // Classic tab bar items show only icons while keeping VoiceOver labels and identifiers.
      for (index, (destination, controller)) in navigations.enumerated() {
        let item = UITabBarItem(title: "", image: destination.icon.uiImage, tag: index)
        item.imageInsets = UIEdgeInsets(top: 6, left: 0, bottom: -6, right: 0)
        item.accessibilityIdentifier = "home-tab-\(destination)"
        item.accessibilityLabel = destination.title
        controller.tabBarItem = item
      }
      viewControllers = navigations.map(\.1)
    }
    // Lists keep their last rows clear of the floating create action.
    if floatingCreate != nil {
      for (destination, controller) in navigations {
        if #unavailable(iOS 26.0), destination == .settings { continue }
        controller.additionalSafeAreaInsets.bottom = Self.floatingSize + Self.floatingMargin
      }
    }
  }

  @available(iOS 18.0, *)
  private func installTabs(_ navigations: [(HomeTab, UINavigationController)]) {
    var built = navigations.map { destination, controller in
      let tab = UITab(title: "", image: destination.icon.uiImage,
        identifier: "home-tab-\(destination)") { _ in controller }
      tab.accessibilityIdentifier = tab.identifier
      tab.accessibilityLabel = destination.title
      return tab
    }
    if #available(iOS 27.0, *) {
      let create = UITab(title: String(localized: "tabs.newSession", bundle: .lody), image: LodyIcon.compose.uiImage,
        identifier: Self.createID) { _ in UIViewController() }
      create.accessibilityIdentifier = Self.createID
      built.append(create)
    }
    tabs = built
    if #available(iOS 27.0, *) {
      prominentTabIdentifier = Self.createID
    }
  }

  func show(_ destination: HomeTab) {
    if #available(iOS 18.0, *) {
      selectedTab = tab(forIdentifier: "home-tab-\(destination)")
    } else {
      selectedIndex = HomeTab.allCases.firstIndex(of: destination) ?? 0
    }
    if #available(iOS 26.0, *) { tabBarMinimizeBehavior = destination == .chats ? .onScrollDown : .never }
    updateCreate(destination)
  }

  /// The create action keeps the compose glyph; on Schedules it adds a schedule, elsewhere it starts a chat.
  private func updateCreate(_ destination: HomeTab) {
    let title = String(localized: String.LocalizationValue(destination == .schedules ? "schedules.new" : "tabs.newSession"), bundle: .lody)
    if #available(iOS 27.0, *) { tab(forIdentifier: Self.createID)?.title = title }
    floatingCreate?.accessibilityLabel = title
    if #unavailable(iOS 26.0) { floatingCreate?.isHidden = destination == .settings }
  }

  @available(iOS 18.0, *)
  func tabBarController(_ tabBarController: UITabBarController, shouldSelectTab tab: UITab) -> Bool {
    if tab.identifier == Self.createID { onCreate(); return false }
    return true
  }

  @available(iOS 18.0, *)
  func tabBarController(_ tabBarController: UITabBarController, didSelectTab selectedTab: UITab, previousTab: UITab?) {
    guard let destination = HomeTab.allCases.first(where: { selectedTab.identifier == "home-tab-\($0)" }) else { return }
    didSelect(destination)
  }

  // The create action never exists as a classic tab bar item (the floating
  // button covers it below iOS 27), so every classic selection is a real tab.
  func tabBarController(_ tabBarController: UITabBarController, didSelect viewController: UIViewController) {
    guard let index = viewControllers?.firstIndex(of: viewController),
          index < HomeTab.allCases.count else { return }
    didSelect(HomeTab.allCases[index])
  }

  private func didSelect(_ destination: HomeTab) {
    if #available(iOS 26.0, *) { tabBarMinimizeBehavior = destination == .chats ? .onScrollDown : .never }
    updateCreate(destination)
    onSelect(destination)
  }

  @objc private func longPressed(_ gesture: UILongPressGestureRecognizer) {
    guard gesture.state == .began else { return }
    if #available(iOS 18.0, *) {
      guard selectedTab?.identifier == "home-tab-settings" else { return }
    } else {
      guard selectedIndex == HomeTab.allCases.firstIndex(of: .settings) else { return }
    }
    onDebug()
  }
}

/// The split view needs a navigation host to push its detail on compact width.
/// The tabs already own navigation bars; hide the outer bar whenever they return.
@MainActor
final class HomeCompactNavigation: UINavigationController, UINavigationControllerDelegate {
  override func viewDidLoad() {
    super.viewDidLoad()
    delegate = self
    PageHeaderPopGestureDelegate.install(on: self)
  }

  func navigationController(_ navigationController: UINavigationController, didShow viewController: UIViewController, animated: Bool) {
    PageHeaderPopGestureDelegate.install(on: self)
  }

  func navigationController(_ navigationController: UINavigationController, willShow viewController: UIViewController, animated: Bool) {
    var current: UIViewController? = viewController
    var hostsNestedNavigation = false
    while let candidate = current {
      if let host = candidate as? LodyNestedNavigationHost {
        hostsNestedNavigation = true
        current = host.hostedNavigation.topViewController
      } else if let nav = candidate as? UINavigationController {
        current = nav.topViewController
      } else {
        break
      }
    }
    let hideBar = viewController is HomeTabsController
      || hostsNestedNavigation
      || (current as? LodyPageController)?.ownsHeader == true
    setNavigationBarHidden(hideBar, animated: animated)
  }
}
