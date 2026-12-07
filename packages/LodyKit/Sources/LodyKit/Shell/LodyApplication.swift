import GoogleSignIn
import LodyCore
import UIKit

/// One scene owns the runtime and the application coordinators, independently of page lifetimes.
@MainActor
public final class LodyApplication {
  public static let shared = LodyApplication()
  private let accent = LodyAccentLifecycle()
  private var activities: ConversationActivities { ConversationActivities.shared }
  private let push = PushLifecycle()

  private struct PendingSessionLink {
    let id: UUID
    let workspace: String?
    let session: String
    let user: String?
    let fallbackURL: URL?
  }

  public func launch(_ application: UIApplication, options: [UIApplication.LaunchOptionsKey: Any]?) {
    _ = accent.application(application, didFinishLaunchingWithOptions: options)
    _ = push.application(application, didFinishLaunchingWithOptions: options)
  }
  public func active() { accent.applicationDidBecomeActive(.shared); push.applicationDidBecomeActive(.shared); shares.wake() }
  public func pushToken(_ data: Data) { PushNotifications.shared.deviceToken(data) }
  public func pushRegistrationFailed() {
    DiagnosticsStore.shared.record("notification", "apns_registration_failed")
    PushNotifications.shared.registrationFailed()
  }
  public func background() { push.applicationDidEnterBackground(.shared) }
  public func geometryChanged(in scene: UIWindowScene) { HomeController.current?.geometryChanged(in: scene) }

  private let runtime = DataRuntime(localStore: .shared)
  private var observers: [NSObjectProtocol] = []
  private var onboarding: LodyPageController?
  private var link: PendingSessionLink?
  private var linkTimeoutTask: Task<Void, Never>?
  private let shares = NativeShareCoordinator()

  public func start(in window: UIWindow) {
    precondition(observers.isEmpty, "Lody supports one active scene")
    var speech: ComposerDictating?
    if #available(iOS 26.0, *) { speech = SpeechDictation.shared }
    ComposerDictator.defaultEngine = DictationFixture.engine ?? speech
    ContentPreview.clearAll()
    if LodyUIVerify.offline { URLProtocol.registerClass(OfflineProbe.self) }
    lodyApplyWindowAccent()
    runtime.hostWindow = window
    DataRuntime.current = runtime
    AuthSession.shared.presenter = { LodyShell.shared.presenter }
    AuthSession.shared.stopRuntime = { [weak self] in
      self?.clearPendingLinkTimeout()
      if self?.link?.user != nil { self?.link = nil }
      SessionPreviewCache.shared.clearAll()
      self?.runtime.stop()
    }
    AuthSession.shared.restartRuntime = { CatalogSession.shared.refresh() }
    AuthSession.shared.clearRuntimeStorage = {
      await DataRuntime.clearPersistentStorage()
    }
    OutboxSession.shared.presenter = { LodyShell.shared.presenter }
    OutboxSession.shared.attach(runtime)
    shares.prepareDelivery = { [weak self] workspaceId, userId in
      guard let self, self.runtime.workspace == workspaceId else { return }
      self.runtime.billing.warm(workspace: workspaceId, user: userId)
    }
    CatalogSession.shared.attach(runtime)
    for name in [Notification.Name.lodyAuthDidChange, .lodyCatalogDidChange, .lodyLANHubDidMove, UIApplication.didBecomeActiveNotification] {
      observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.reconcile() }
      })
    }
    // The in-app switch only starts or ends the conversation Live Activity.
    observers.append(NotificationCenter.default.addObserver(forName: .lodyPreferencesDidChange, object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated {
        guard !LodyUIVerify.enabled else { return }
        self?.activities.refresh()
        if PushNotifications.shared.lanMode { LanPush.shared.sync() }
      }
    })
    PushNotifications.shared.onClickAvailable = { [weak self] in self?.reconcile() }
    if LodyUIVerify.enabled {
      NativeDebug.start(in: window)
    } else {
      LodyShell.shared.start(in: window, content: HomeController())
      AuthSession.shared.start()
    }
  }

  public func continueUserActivity(_ activity: NSUserActivity) {
    guard activity.activityType == NSUserActivityTypeBrowsingWeb,
          let url = activity.webpageURL else { return }
    guard case .session(let workspace, let session) = AppLink.parse(url.absoluteString) else {
      UIApplication.shared.open(url)
      return
    }
    acceptSessionLink(workspace: workspace, session: session, fallbackURL: url)
  }

  public func open(_ url: URL) {
    if GIDSignIn.sharedInstance.handle(url) { return }
    guard let destination = AppLink.parse(url.absoluteString) else { return }
    switch destination {
    case .share: shares.wake()
    case .session(let workspace, let session):
      let fallback = url.scheme?.lowercased() == "https" ? url : nil
      acceptSessionLink(workspace: workspace, session: session, fallbackURL: fallback)
    case .today(let workspace, let userId, let date):
      TodayCoordinator.shared.openDeepLink(workspaceId: workspace, ownerUserId: userId, date: date)
    case .page(let id, let params):
      if id == "debug" { NativeDebug.open(params); return }
      var fields: [String: Any] = params
      if id == "activity" {
        let state = SessionSource.live.state
        fields["userId"] = state.userId; fields["workspaceId"] = state.workspaceId
      }
      let json = SessionController.json(fields)
      LodyShell.shared.openPage(id, params: json, from: nil)
    }
  }

  private func acceptSessionLink(workspace: String?, session: String, fallbackURL: URL?) {
    clearPendingLinkTimeout()
    link = PendingSessionLink(
      id: UUID(),
      workspace: workspace,
      session: session,
      user: AuthSession.shared.snapshot.account?.user.id,
      fallbackURL: fallbackURL
    )
    if NativeHomeFixture.active { routeNotification() }
    else { reconcile() }
  }

  private func reconcile() {
    guard !LodyUIVerify.enabled else { return }
    let auth = AuthSession.shared.snapshot
    guard auth.localReady, !auth.busy else { return }
    PushNotifications.shared.withdrawSettledPermissions(catalogJSON: CatalogSession.published.json)
    activities.refresh()
    if auth.account == nil {
      clearPendingLinkTimeout()
      SessionPreviewCache.shared.clearAll()
      shares.stop()
      guard onboarding == nil else { return }
      let regular = HomeController.current?.traitCollection.horizontalSizeClass == .regular
      let page = LodyShell.shared.presentNative(OnboardingController(), title: "", dismissible: false,
        style: regular ? "formSheet" : "fullScreen", headerShown: false)
      onboarding = page
      page.onClose = { [weak self] in self?.onboarding = nil; self?.reconcile() }
      return
    }
    routeNotification()
    shares.reconcile()
  }

  private func routeNotification() {
    let pending = PushNotifications.shared.readPending()
    let activeLink = link
    guard activeLink != nil || pending?["route"] != nil else { return }
    let state = SessionSource.live.state
    let auth = AuthSession.shared.snapshot
    let e2eeIds = Set((auth.account?.workspaces ?? []).filter { $0.resolvedMode == .e2ee }.map(\.id))
    let context: NotificationNavigation.Context
    if NativeHomeFixture.active {
      context = NativeHomeFixture.routingContext()
    } else {
      context = NotificationNavigation.Context(
        ready: auth.localReady && !auth.busy,
        userId: auth.account?.user.id ?? "",
        workspaces: auth.account?.workspaces.map { ($0.id, $0.slug) } ?? [],
        selectedId: state.workspaceId,
        loading: state.loading,
        connected: state.connected,
        sessionIds: Set(state.catalog.sessions.map(\.id)),
        e2eeWorkspaceIds: e2eeIds
      )
    }

    let destination: NotificationNavigation.Destination
    if let activeLink {
      destination = NotificationNavigation.resolve(
        workspace: activeLink.workspace,
        session: activeLink.session,
        recipient: activeLink.user,
        context: context
      )
    } else if let route = pending?["route"] {
      destination = NotificationNavigation.resolve(route: route, recipient: pending?["userId"], context: context)
    } else {
      return
    }

    switch destination {
    case .wait:
      if let activeLink { schedulePendingLinkTimeout(for: activeLink) }
      return
    case .workspace(let id):
      if let activeLink { schedulePendingLinkTimeout(for: activeLink) }
      if NativeHomeFixture.active {
        try! NativeHomeFixture.apply("selectWorkspace", ["workspaceId": id])
        routeNotification()
      } else { CatalogSession.shared.selectWorkspace(id) }
      return
    case .session(let id):
      clearPendingLinkTimeout()
      DiagnosticsStore.shared.record("notification", "navigation_opened", fields: [:])
      LodyShell.shared.openSessionFromExternal(id)
    case .discard(let failure):
      clearPendingLinkTimeout()
      DiagnosticsStore.shared.record("notification", "navigation_rejected", fields: ["reason": failure.rawValue])
      showRouteFailureToast(failure, fallbackURL: activeLink?.fallbackURL)
    }
    if activeLink != nil { link = nil }
    else if let id = pending?["id"] { PushNotifications.shared.acknowledge(id) }
  }

  private func schedulePendingLinkTimeout(for pending: PendingSessionLink) {
    guard linkTimeoutTask == nil else { return }
    let linkId = pending.id
    let fallbackURL = pending.fallbackURL
    linkTimeoutTask = Task { [weak self] in
      try? await Task.sleep(nanoseconds: 15_000_000_000)
      guard !Task.isCancelled, let self, self.link?.id == linkId else { return }
      self.link = nil
      self.linkTimeoutTask = nil
      DiagnosticsStore.shared.record("notification", "navigation_rejected", fields: ["reason": "timeout"])
      self.showRouteFailureToast(.sessionMissing, fallbackURL: fallbackURL)
    }
  }

  private func clearPendingLinkTimeout() {
    linkTimeoutTask?.cancel()
    linkTimeoutTask = nil
  }

  private func showRouteFailureToast(_ failure: NotificationNavigation.Failure, fallbackURL: URL?) {
    let message: String
    let kind: LodyToastKind
    if failure == .encryptedWorkspace {
      message = String(localized: "workspace.e2ee.unsupported", bundle: .lody)
      kind = .warning
    } else {
      let keys: [NotificationNavigation.Failure: String] = [
        .wrongAccount: "wrongAccount",
        .unknownRoute: "unknown",
        .noWorkspace: "noWorkspace",
        .sessionMissing: "gone",
      ]
      let key = keys[failure] ?? "unknown"
      message = String(localized: String.LocalizationValue("notifications.route." + key), bundle: .lody)
      kind = .error
    }
    if let fallbackURL {
      LodyToastOverlay.shared.show(
        message: message,
        kind: kind,
        actionTitle: String(localized: "session.preview.openInSafari", bundle: .lody)
      ) {
        UIApplication.shared.open(fallbackURL)
      }
    } else {
      LodyToastOverlay.shared.show(message: message, kind: kind)
    }
  }
}
