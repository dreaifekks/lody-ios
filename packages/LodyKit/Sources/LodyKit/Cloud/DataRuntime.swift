import LodyRuntime
import LodyCore
import WebKit
import UIKit

// The owner lives in Swift, so a wedged JS event loop cannot disable its watchdog.
@MainActor
final class DataRuntime: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
  private struct SessionCacheKey: Hashable {
    let userId: String
    let workspace: String
    let id: String
  }

  private struct PendingSessionWrite {
    let key: SessionCacheKey
    let session: String
    let generation: Int
    let storeGeneration: Int
    var task: Task<Void, Never>?
  }

  private static let activeWorkStates: Set<String> = ["syncing", "sent", "receiving"]
  private static let terminalWorkStates: Set<String> = ["completed", "waiting", "failed"]

  static weak var current: DataRuntime?
  weak var hostWindow: UIWindow?
  var webView: WKWebView?
  var sessionId: String?
  private var sessionHistoryStart: Int?
  private var sessionHistoryAnchorId: String?
  private(set) var sessionSnapshot: (generation: Int, json: String)?
  private var retainedSessions: [String] = []
  private var sessionWatchers = SessionSubscriptions()
  var reservedSessions: [String] = []
  var userId = ""
  private let localStore: LocalStore
  private let sessionCacheDebounceNanoseconds: UInt64
  private var pendingSessionWrites: [SessionCacheKey: PendingSessionWrite] = [:]
  private var syncedSessions: Set<SessionCacheKey> = []
  private var activeWorkSessions: Set<SessionCacheKey> = []
  private(set) var sessionWriteDispatchCount = 0
  let billing = WorkspaceBilling()
  private var cacheErrorShown = false
  // One diagnostic per opened session: every later projection of an oversized session repeats the same outcome.
  private var overflowReported: String?
  private var timer: Timer?
  var isTimerArmed: Bool { timer != nil }
  var pendingSessionWriteCount: Int { pendingSessionWrites.count }
  var attachmentTasks: [String: Task<Void, Never>] = [:]
  var attachmentAttempts: [String: UUID] = [:]
  var grantTask: URLSessionDataTask?
  var prefetchedGrant: (value: RuntimeContract.Grant, requestedAt: ContinuousClock.Instant)?
  var grantWaiters: [String] = []
  var channel: RuntimeChannel?
  var contractReady = false
  private var handshakeDeferred = false
  var githubTasks: [String: Task<Void, Never>] = [:]
  var shareTasks: [String: Task<Void, Never>] = [:]
  var health = RuntimeHealth()
  private var pingPending = false
  var simulatorClients: [WeakLanSimulator] = []
  var lan: LanInvite?
  private var lanHandler: LanHubSchemeHandler?
  private var followTask: Task<Void, Never>?
  private var followAttempt = UUID()
  private var followedAt: TimeInterval = -.infinity
  private var lastCatalog: String?
  var isLAN: Bool { lan != nil }
  var workspace: String?
  private var workspaceSlug = ""
  private var workspaceName = ""
  var owner = ""
  var generation = 0
  var backgrounded = false
  private var phase = "stopped"
  private var reason = ""
  private var restartLimitReached: Bool { phase == "failed" && reason == "restart_limit" }
  private var lastStartReason = ""
  private var acknowledgements = 0
  var backgroundProbe = false
  var probeUpdates = 0
  var probeBackgroundUpdates = 0
  private let observers = NotificationObservers()
  var onCatalogUpdate: ((_ owner: String, _ state: String, _ catalog: String?) -> Void)?
  var onMachinePresence: ((_ owner: String, _ presence: RuntimeContract.MachinePresence?) -> Void)?
  var knownRepos: [String: String] = [:]
  private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

  init(localStore: LocalStore, sessionCacheDebounceNanoseconds: UInt64 = 1_500_000_000) {
    self.localStore = localStore
    self.sessionCacheDebounceNanoseconds = sessionCacheDebounceNanoseconds
    super.init()
    observers.add(NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { self?.enterBackground() }
    })
    observers.add(NotificationCenter.default.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main) { _ in
      MainActor.assumeIsolated { ContentStore.shared.clearAll() }
    })
    for notification in [UIApplication.willEnterForegroundNotification, UIApplication.didBecomeActiveNotification] {
      observers.add(NotificationCenter.default.addObserver(forName: notification, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.resumeFromBackground() }
      })
    }
  }
  func enterBackground() {
    guard workspace != nil else { return }
    backgrounded = true
    disarmTimer()
    flushPendingSessionWrites()
    health.suspend(at: now)
    publishPresenceUnknown()
    dispatch(RuntimeContract.Calls.SetActive.self, .init(active: false))
  }
  func resumeFromBackground() {
    guard workspace != nil, backgrounded else { return }
    backgrounded = false
    recordRuntime("runtime_resume", phase: phase, reason: reason, extra: [
      "hasView": String(webView != nil), "contractReady": String(contractReady),
      "handshakeDeferred": String(handshakeDeferred),
    ])
    lanHandler?.reconnect()
    followHub(force: true)
    health.resume(at: now)
    if webView == nil {
      guard !restartLimitReached else { return }
      if health.startupExpired(at: now) { publish("failed", reason: "restart_limit"); return }
      build(reason: "foreground")
    } else {
      if let view = webView { attachToHostWindow(view) }
      armTimer()
      dispatch(RuntimeContract.Calls.SetActive.self, .init(active: true))
      if handshakeDeferred, let view = webView {
        handshakeDeferred = false
        handshake(view)
      }
      tick()
    }
  }
  func start(workspace: String, slug: String = "", name: String = "", owner: String, userId: String) {
    guard LanInvite.isWorkspace(workspace) || WorkspaceModePins.shared.mode(workspace) == .plaintext else { stop(); return }
    cancelFollow()
    lastCatalog = nil
    lan = LanHub.credential(for: workspace)
    followedAt = -.infinity
    if self.workspace != workspace || self.userId != userId {
      dropPendingSessionWrites()
      sessionId = nil; sessionHistoryStart = nil; sessionHistoryAnchorId = nil; sessionSnapshot = nil; retainedSessions = []; reservedSessions = []; billing.clear()
    }
    disposeView()
    self.userId = userId; cacheErrorShown = false
    self.workspace = workspace; self.owner = owner; health = RuntimeHealth()
    workspaceSlug = slug; workspaceName = name
    guard !LanInvite.isWorkspace(workspace) || lan != nil else {
      publish("failed", reason: "missing_lan_credential"); return
    }
    backgrounded = UIApplication.shared.applicationState == .background
    if backgrounded { publish("background", reason: "paused") }
    else {
      if !isLAN { billing.warm(workspace: workspace, user: userId) }
      build(reason: "subscribe")
      followHub(force: true)
    }
  }
  func stop(owner: String? = nil) {
    if let owner, self.owner != owner { return }
    cancelFollow(); lastCatalog = nil; lan = nil
    dropPendingSessionWrites()
    workspace = nil; sessionId = nil; sessionHistoryStart = nil; sessionHistoryAnchorId = nil; retainedSessions = []; reservedSessions = []; userId = ""; billing.clear(); disposeView(); publish("stopped", reason: "unsubscribe")
  }
  private static let pendingStorageClearKey = "lody.runtime.pendingIndexedDBClear"

  static func clearPersistentStorage() async {
    StreamsGrantKeychain.clear()
    await withCheckedContinuation { continuation in
      RepoSqliteStore.queue.async {
        RepoSqliteStore.shared.clearAll()
        continuation.resume()
      }
    }
    UserDefaults.standard.set(true, forKey: pendingStorageClearKey)
    let completed = await removeIndexedDBData(timeoutSeconds: 5)
    if !completed {
      DiagnosticsStore.shared.record("runtime", "indexeddb_clear_timeout")
    }
  }

  private static func removeIndexedDBData(timeoutSeconds: TimeInterval) async -> Bool {
    await withCheckedContinuation { continuation in
      @MainActor final class Gate {
        private var continuation: CheckedContinuation<Bool, Never>?
        var timer: Task<Void, Never>?
        init(_ continuation: CheckedContinuation<Bool, Never>) {
          self.continuation = continuation
        }
        func finish(_ value: Bool) {
          guard let continuation else { return }
          self.continuation = nil
          timer?.cancel()
          timer = nil
          continuation.resume(returning: value)
        }
      }
      let gate = Gate(continuation)
      gate.timer = Task { @MainActor in
        try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
        gate.finish(false)
      }
      WKWebsiteDataStore.default().removeData(
        ofTypes: [WKWebsiteDataTypeIndexedDBDatabases, WKWebsiteDataTypeLocalStorage],
        modifiedSince: .distantPast
      ) {
        Task { @MainActor in
          UserDefaults.standard.removeObject(forKey: pendingStorageClearKey)
          gate.finish(true)
        }
      }
    }
  }
  func status() -> [String: any Sendable] {
    var value: [String: any Sendable] = ["owner": owner, "generation": generation, "state": phase, "reason": reason, "acknowledgements": acknowledgements, "lastStartReason": lastStartReason]
    if backgroundProbe {
      value["probeBackgroundUpdates"] = probeBackgroundUpdates
      value["probeUpdates"] = probeUpdates
      value["backgroundTaskState"] = SessionBackgroundTasks.shared.debugState
      value["backgroundTaskCount"] = SessionBackgroundTasks.shared.debugCount
    }
    return value
  }
  private func publish(_ state: String, reason: String, catalog: String? = nil) {
    if state != phase { recordRuntime("runtime_phase", phase: state, reason: reason) }
    self.phase = state; self.reason = reason
    emitStatus()
    onCatalogUpdate?(owner, state, catalog)
  }
  private func emitStatus(_ extra: [String: Any] = [:]) {
    let event = (status() as [String: Any]).merging(extra, uniquingKeysWith: { _, new in new })
    if sessionSnapshot?.generation != generation || ["starting", "background", "failed", "stopped"].contains(phase) {
      sessionSnapshot = nil
    }
    if let json = extra["session"] as? String { sessionSnapshot = (generation, json) }
    NotificationCenter.default.post(name: .lodyDataRuntimeEvent, object: self, userInfo: event)
  }
  private func publishPresenceUnknown() {
    emitStatus()
    onMachinePresence?(owner, nil)
  }
  private func build(reason: String) {
    guard workspace != nil else { return }
    disposeView(); lastStartReason = reason; generation += 1; health.started(at: now); acknowledgements = 0
    let view = RuntimeDocument.makeWebView(handler: self, delegate: self) { config in
      if let lan = self.lan, !self.backgroundProbe {
        if #available(iOS 17.0, *) { config.preferences.inactiveSchedulingPolicy = .none }
        let handler = LanHubSchemeHandler(invite: lan)
        config.setURLSchemeHandler(handler, forURLScheme: LanHubSchemeHandler.scheme)
        self.lanHandler = handler
      }
    }
    // A signature drift silently drops the optional policy witness, and with it the navigation guard.
    assert(responds(to: #selector(webView(_:decidePolicyFor:decisionHandler:) as (WKWebView, WKNavigationAction, @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) -> Void)))
    webView = view
    attachToHostWindow(view)
    publish("starting", reason: reason)
    armTimer()
    if backgroundProbe {
      view.loadHTMLString(Self.backgroundProbeHTML, baseURL: URL(string: "https://lody.ai"))
      return
    }
    do {
      if lan == nil { fetchGrant(allowCached: true) }
      try RuntimeDocument.load(in: view, bundle: Bundle.main, origin: pageOrigin)
    } catch { disposeView(); publish("failed", reason: "missing_resource") }
  }
  private func armTimer() {
    guard timer == nil, !backgrounded, webView != nil else { return }
    let timer = Timer(timeInterval: 2, repeats: true) { [weak self] timer in
      guard self != nil else { timer.invalidate(); return }
      MainActor.assumeIsolated { self?.tick() }
    }
    self.timer = timer
    RunLoop.main.add(timer, forMode: .common)
  }
  private func disarmTimer() {
    timer?.invalidate()
    timer = nil
  }
  private func disposeView() {
    simulatorClients.forEach { $0.value?.release() }; simulatorClients.removeAll()
    flushPendingSessionWrites()
    SessionBackgroundTasks.shared.finishAll(owner: owner)
    for task in attachmentTasks.values { task.cancel() }
    attachmentTasks.removeAll()
    attachmentAttempts.removeAll()
    disarmTimer()
    grantTask?.cancel(); grantTask = nil; grantWaiters.removeAll(); prefetchedGrant = nil
    channel?.close("runtime_replaced"); channel = nil; contractReady = false; handshakeDeferred = false
    githubTasks.values.forEach { $0.cancel() }; githubTasks.removeAll()
    shareTasks.values.forEach { $0.cancel() }; shareTasks.removeAll()
    lanHandler?.invalidate(); lanHandler = nil
    pingPending = false
    let old = webView; webView = nil
    old?.configuration.userContentController.removeScriptMessageHandler(forName: "dataRuntime")
    old?.navigationDelegate = nil
    old?.stopLoading()
    old?.removeFromSuperview()
  }
  /// Keeps the runtime WebView attached to the foreground window hierarchy so iOS WebKit
  /// does not aggressively suspend WebContent / NetworkStorageManager (which aborts active
  /// IndexedDB transactions and stalls pooled Streams WebSockets).
  private func attachToHostWindow(_ view: WKWebView) {
    guard view.superview == nil else { return }
    let window = hostWindow ?? activeForegroundWindow()
    guard let window else { return }
    view.frame = CGRect(x: 0, y: 0, width: 1, height: 1)
    view.alpha = 0.01
    view.isUserInteractionEnabled = false
    view.isAccessibilityElement = false
    view.accessibilityElementsHidden = true
    window.insertSubview(view, at: 0)
  }
  private func activeForegroundWindow() -> UIWindow? {
    let windows = UIApplication.shared.connectedScenes
      .compactMap { $0 as? UIWindowScene }
      .flatMap(\.windows)
    return windows.first(where: \.isKeyWindow) ?? windows.first
  }
  func recover(_ reason: String) {
    guard workspace != nil else { return }
    recordRuntime("runtime_recover", phase: phase, reason: reason, extra: ["hasView": String(webView != nil)])
    if backgrounded { disposeView(); publish("background", reason: reason); return }
    if health.allowRestart(at: now) { build(reason: reason) }
    else { disposeView(); publish("failed", reason: "restart_limit") }
  }
  private func tick() {
    guard !backgrounded, webView != nil else { return }
    if health.timedOut(at: now) { recover(health.ready ? "heartbeat_timeout" : "startup_timeout"); return }
    guard health.ready, contractReady, !pingPending, let channel else { return }
    pingPending = true
    Task { @MainActor [weak self] in
      let alive = (try? await channel.call(RuntimeContract.Calls.Ping.self, .init())) != nil
      guard let self, self.channel === channel else { return }
      self.pingPending = false
      if alive { self.health.acknowledged(at: self.now); self.acknowledgements += 1 }
    }
  }
  func dispatch<C: RuntimeCall>(_ call: C.Type, _ params: C.Params) {
    guard contractReady, let channel else { return }
    Task { @MainActor in _ = try? await channel.call(call, params) }
  }
  func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
    guard let view = webView, message.webView === view, message.frameInfo.isMainFrame,
          let body = message.body as? [String: Any], let type = body["type"] as? String else { return }
    switch type {
    case "ready":
      guard !health.ready, workspace != nil else { return }
      health.acknowledged(at: now)
      publish("syncing", reason: "runtime_ready")
      handshake(view)
    case "envelope":
      guard let envelope = body["envelope"] as? String else { return }
      channel?.receive(envelope)
    case "backgroundProbe":
      guard backgroundProbe else { return }
      probeUpdates += 1
      if UIApplication.shared.applicationState == .background { probeBackgroundUpdates += 1 }
      emitStatus()
    default: break
    }
  }
  func receiveSession(_ id: String, session: String?, synced: Bool?, work: (id: String, state: String)?, active: Bool, historyStart: Int? = nil, historyAnchorId: String? = nil) {
    if let work { SessionBackgroundTasks.shared.update(id: work.id, state: work.state, owner: owner) }
    let key: SessionCacheKey? = if let workspace, !userId.isEmpty {
      SessionCacheKey(userId: userId, workspace: workspace, id: id)
    } else {
      nil
    }
    let workFinished: Bool
    if let key {
      let isActiveWork = work.map { Self.activeWorkStates.contains($0.state) } ?? false
      let isTerminalWork = work.map { Self.terminalWorkStates.contains($0.state) } ?? false
      let wasActiveWork = activeWorkSessions.contains(key)
      if isActiveWork {
        activeWorkSessions.insert(key)
        workFinished = false
      } else {
        activeWorkSessions.remove(key)
        workFinished = isTerminalWork || wasActiveWork
      }
    } else {
      workFinished = false
    }
    guard let session else {
      if workFinished, let key { flushPendingSessionWrite(for: key) }
      return
    }
    let fits = session.utf8.count <= 12 * 1024 * 1024
    if fits, synced == true, let key {
      let isInitialSync = syncedSessions.insert(key).inserted
      enqueueSessionWrite(session, for: key, immediate: isInitialSync || workFinished)
    } else if workFinished, let key {
      flushPendingSessionWrite(for: key)
    }
    guard active, id == sessionId else { return }
    if fits, synced == true || historyStart != nil { sessionHistoryStart = historyStart }
    if fits, synced == true || historyAnchorId != nil { sessionHistoryAnchorId = historyAnchorId }
    if !fits, overflowReported != id {
      overflowReported = id
      DiagnosticsStore.shared.record("session-sync", "session_overflow", fields: [
        "session": DiagnosticsStore.correlation(id), "sessionBytes": String(session.utf8.count),
      ])
    }
    let payload = fits ? session : #"{"v":1,"overflow":true}"#
    emitStatus(["sessionId": id, "session": payload])
  }
  private func enqueueSessionWrite(_ session: String, for key: SessionCacheKey, immediate: Bool) {
    pendingSessionWrites[key]?.task?.cancel()
    let pending = PendingSessionWrite(
      key: key,
      session: session,
      generation: generation,
      storeGeneration: localStore.generation,
      task: nil
    )
    if immediate {
      pendingSessionWrites.removeValue(forKey: key)
      dispatchSessionWrite(pending)
      return
    }
    var scheduled = pending
    let delay = sessionCacheDebounceNanoseconds
    scheduled.task = Task { @MainActor [weak self] in
      do {
        try await Task.sleep(nanoseconds: delay)
      } catch {
        return
      }
      guard !Task.isCancelled else { return }
      self?.flushPendingSessionWrite(for: key)
    }
    pendingSessionWrites[key] = scheduled
  }
  private func flushPendingSessionWrite(for key: SessionCacheKey) {
    guard var pending = pendingSessionWrites.removeValue(forKey: key) else { return }
    pending.task?.cancel()
    pending.task = nil
    dispatchSessionWrite(pending)
  }
  func flushPendingSessionWrites() {
    let keys = Array(pendingSessionWrites.keys)
    for key in keys {
      flushPendingSessionWrite(for: key)
    }
  }
  private func dropPendingSessionWrites() {
    for pending in pendingSessionWrites.values {
      pending.task?.cancel()
    }
    pendingSessionWrites.removeAll()
    syncedSessions.removeAll()
    activeWorkSessions.removeAll()
  }
  private func dispatchSessionWrite(_ pending: PendingSessionWrite) {
    guard pending.key.workspace == workspace,
          pending.key.userId == userId,
          pending.generation == generation,
          !pending.key.userId.isEmpty else { return }
    sessionWriteDispatchCount += 1
    let generation = pending.generation
    let storeGeneration = pending.storeGeneration
    let key = pending.key
    let session = pending.session
    LocalStore.queue.async { [weak self] in
      guard let self else { return }
      do { try self.localStore.writeSession(session, userId: key.userId, workspace: key.workspace, id: key.id, generation: storeGeneration) }
      catch {
        DispatchQueue.main.async { [weak self] in
          guard let self, self.generation == generation, self.workspace != nil, !self.cacheErrorShown else { return }
          self.cacheErrorShown = true
          self.emitStatus(["reason": "session_cache_failed"])
        }
      }
    }
  }
  func recoverIfRestartLimitReached() {
    guard restartLimitReached, !backgrounded, workspace != nil else { return }
    health = RuntimeHealth()
    build(reason: "create_retry")
  }
  func reconnectSession(_ id: String) {
    if restartLimitReached {
      guard !backgrounded, sessionId == id else { return }
      health = RuntimeHealth()
      build(reason: "manual_retry")
      return
    }
    openSession(id)
  }
  func openSession(_ id: String) {
    if sessionId != id { sessionHistoryStart = nil; sessionHistoryAnchorId = nil; sessionSnapshot = nil; overflowReported = nil }
    sessionId = id
    dispatch(RuntimeContract.Calls.OpenSession.self, .init(sessionId: id, historyStart: sessionHistoryStart, historyAnchorId: sessionHistoryAnchorId))
  }
  func loadOlderSession(_ id: String) {
    dispatch(RuntimeContract.Calls.LoadOlderSession.self, .init(sessionId: id))
  }
  func watchSession(_ id: String) {
    sessionWatchers.retain(id)
    openSession(id)
    if restartLimitReached { emitStatus() }
  }
  // A replaced chat page can deinit after its successor opened the same session.
  func unwatchSession(_ id: String) {
    if sessionWatchers.release(id) { closeSession(id) }
  }
  func closeSession(_ id: String) {
    ContentStore.shared.clear(session: id)
    if let workspace, !userId.isEmpty {
      flushPendingSessionWrite(for: SessionCacheKey(userId: userId, workspace: workspace, id: id))
    }
    guard sessionId == id else { return }
    sessionId = nil
    sessionHistoryStart = nil
    sessionHistoryAnchorId = nil
    sessionSnapshot = nil
    dispatch(RuntimeContract.Calls.CloseSession.self, .init())
    emitStatus()
  }
  func ensureSession(_ id: String, sink: ReplySink) {
    guard workspace != nil, !id.isEmpty else {
      fail(sink, "not_ready", String(localized: "native.runtime.sessionNotSynced", bundle: .lody))
      return
    }
    call(RuntimeContract.Calls.EnsureSession.self, .init(sessionId: id), sink: sink) { _ in nil }
  }
  private func handshake(_ view: WKWebView) {
    self.channel?.close("runtime_replaced")
    let channel = RuntimeChannel(generation: generation, post: { [weak view] envelope in
      guard let view else { return }
      RuntimeDocument.deliver(envelope, to: view)
    })
    channel.onEvent = { [weak self] event in self?.handle(event) }
    channel.onRequest = { [weak self] id, request in self?.handle(id, request) }
    self.channel = channel
    let generation = self.generation
    Task { @MainActor [weak self, weak view] in
      let outcome: Result<RuntimeContract.HelloResult, RuntimeFailure>
      do { outcome = .success(try await channel.call(RuntimeContract.Calls.Hello.self, .init(protocol: RuntimeContract.version, gen: generation))) }
      catch { outcome = .failure(error as? RuntimeFailure ?? RuntimeFailure(code: "handshake_failed")) }
      guard let self, let view, self.webView === view, self.channel === channel else { return }
      if case .success(let hello) = outcome, hello.protocol == RuntimeContract.version,
         Set(RuntimeContract.runtimeMethods).isSubset(of: hello.methods) {
        self.contractReady = true
        self.startRuntime(view)
        return
      }
      if case .failure(let failure) = outcome, failure.code != "protocol_mismatch" {
        if self.backgrounded { self.handshakeDeferred = true }
        else { self.recover("handshake_failed") }
        return
      }
      self.disposeView()
      self.publish("failed", reason: "protocol_mismatch")
    }
  }
  private func startRuntime(_ view: WKWebView) {
    guard let workspace, let channel else { return }
    // The runtime cannot see the member's role; Home also withdraws actions once the role is read later.
    let params = RuntimeContract.StartParams(
      workspaceId: workspace, userId: userId, active: !backgrounded, knownRepos: knownRepos,
      workspaceReadOnly: WorkspaceMembers.readOnly(userId: userId, workspaceId: workspace),
      nativeRepoStorage: true
    )
    Task { @MainActor [weak self, weak view] in
      let started = (try? await channel.call(RuntimeContract.Calls.Start.self, params)) != nil
      guard let self, let view, self.webView === view, self.channel === channel else { return }
      guard started else { self.recover("start_failed"); return }
      self.health.startupCompleted()
      let current = self.sessionId.flatMap { $0.isEmpty ? nil : $0 }
      self.dispatch(RuntimeContract.Calls.RestoreSessions.self, .init(
        ids: self.retainedSessions, current: current, reserved: self.reservedSessions,
        historyStart: self.sessionHistoryStart, historyAnchorId: self.sessionHistoryAnchorId))
    }
  }
  private func handle(_ event: RuntimeContract.Event) {
    switch event {
    case .catalog(let value):
      guard value.catalog.utf8.count <= 12 * 1024 * 1024 else { return }
      lastCatalog = value.catalog
      publish("live", reason: "catalog", catalog: value.catalog)
    case .agentProvidersChanged(let value):
      NotificationCenter.default.post(name: .lodyProvidersChanged, object: value, userInfo: ["scopeKey": "\(userId):\(workspace ?? "")"])
    case .agentRolesChanged:
      NotificationCenter.default.post(name: .lodyRolesChanged, object: nil, userInfo: ["scopeKey": "\(userId):\(workspace ?? "")"])
    case .mcpCatalogChanged:
      NotificationCenter.default.post(name: .lodyMcpCatalogChanged, object: nil, userInfo: ["scopeKey": "\(userId):\(workspace ?? "")"])
    case .agentProviderAuthChanged(let value):
      NotificationCenter.default.post(name: .lodyProviderAuthChanged, object: value, userInfo: ["scopeKey": "\(userId):\(workspace ?? "")"])
    case .agentProviderOperationProgress(let value):
      NotificationCenter.default.post(name: .lodyProviderOperationProgress, object: value, userInfo: ["scopeKey": "\(userId):\(workspace ?? "")"])
    case .agentProviderRefreshProgress(let value):
      NotificationCenter.default.post(name: .lodyProviderRefreshProgress, object: value, userInfo: ["scopeKey": "\(userId):\(workspace ?? "")"])
    case .shareProgress(let value):
      NotificationCenter.default.post(name: .lodyShareProgress, object: value)
    case .machinePresence(let value):
      guard !backgrounded, value.onlineMachineIds.reduce(0, { $0 + $1.utf8.count }) <= 1024 * 1024 else { return }
      reason = "machine_presence"
      emitStatus(["creationOptionsChanged": true])
      onMachinePresence?(owner, value)
    case .creationOptionsChanged:
      emitStatus(["creationOptionsChanged": true])
    case .synced:
      if phase != "live" { publish("live", reason: "synced") }
      emitStatus(["creationOptionsChanged": true])
    case .syncError(let value):
      publish("offline", reason: value.reason.rawValue)
      followHub()
    case .sessionSubscriptions(let value):
      retainedSessions = value.ids
      reservedSessions = value.reserved
    case .session(let value):
      receiveSession(value.sessionId, session: value.session, synced: value.synced,
        work: value.backgroundWork.map { ($0.id, $0.state.rawValue) }, active: true,
        historyStart: value.historyStart, historyAnchorId: value.historyAnchorId)
    case .sessionCache(let value):
      receiveSession(value.sessionId, session: value.session, synced: value.synced,
        work: value.backgroundWork.map { ($0.id, $0.state.rawValue) }, active: false)
    case .sessionTrace(let value):
      recordSessionTrace(value)
    case .todayPageUpdated(let value):
      guard let workspace, workspace == value.workspaceId,
            WorkspaceModePins.shared.mode(workspace) == .plaintext else { return }
      NotificationCenter.default.post(name: .lodyTodayPageUpdated, object: value)
    case .todayDatesChanged(let value):
      guard let workspace, workspace == value.workspaceId,
            WorkspaceModePins.shared.mode(workspace) == .plaintext else { return }
      NotificationCenter.default.post(name: .lodyTodayDatesChanged, object: value)
    case .diagnostic(let value):
      #if DEBUG
      NSLog("LodyRuntime stage=%@ stream=%@ code=%@", value.stage, value.stream, value.code ?? "")
      #endif
      recordRuntimeDiagnostic(value)
    }
  }
  private var pageOrigin: String {
    guard let lan, !backgroundProbe else { return "https://lody.ai/" }
    return LanHubSchemeHandler.origin(lan) + "/"
  }

  private func cancelFollow() {
    followAttempt = UUID()
    followTask?.cancel(); followTask = nil
  }

  private func followHub(force: Bool = false) {
    guard let lan, !backgroundProbe, !backgrounded, workspace != nil,
      followTask == nil, force || now - followedAt >= 60 else { return }
    followedAt = now
    let attempt = UUID(); followAttempt = attempt
    let owner = self.owner, catalog = lastCatalog
    let key = "catalog:\(userId):\(workspace ?? "")", store = localStore
    followTask = Task { [weak self] in
      let next = await LanHubFollower.locate(lan) {
        let text: String?
        if let catalog { text = catalog }
        else {
          text = await withCheckedContinuation { continuation in
            LocalStore.queue.async { continuation.resume(returning: try? store.read(key)) }
          }
        }
        return LanHubFollower.members(catalog: text)
      }
      guard let self, !Task.isCancelled, self.followAttempt == attempt else { return }
      self.followTask = nil
      guard let next, self.owner == owner, self.workspace == lan.workspaceId,
        self.lan == lan, (try? LanHub.read()) == lan else { return }
      do { try LanHub.save(next) } catch { return }
      self.lan = next
      AuthSession.shared.lanHubMoved(next)
      guard next.url != lan.url else { return }
      if self.backgrounded { self.disposeView(); self.publish("background", reason: "hub_moved") }
      else { self.build(reason: "hub_moved") }
      NotificationCenter.default.post(name: .lodyLANHubDidMove, object: LanHub.summary(next))
    }
  }

  func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
    guard self.webView === webView else { decisionHandler(.cancel); return }
    decisionHandler(RuntimeDocument.allows(navigationAction, origin: pageOrigin) ? .allow : .cancel)
  }
  func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { if self.webView === webView { recover("process_terminated") } }
  func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { if self.webView === webView { recover("navigation_failed") } }
  func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { if self.webView === webView { recover("navigation_failed") } }
}

final class NotificationObservers {
  private var tokens: [NSObjectProtocol] = []
  func add(_ token: NSObjectProtocol) { tokens.append(token) }
  deinit { for token in tokens { NotificationCenter.default.removeObserver(token) } }
}
