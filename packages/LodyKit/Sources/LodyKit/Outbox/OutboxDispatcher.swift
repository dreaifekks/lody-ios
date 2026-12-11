import Foundation
import LodyCore

struct OutboxServices: Sendable {
  var createSession: @MainActor (String) async throws -> String
  var ensureSession: @MainActor (String) async throws -> Void
  var sendSessionTurn: @MainActor (String) async throws -> String
  var reconcilePendingInput: (@MainActor (_ sessionId: String, _ inputId: String) async throws -> RuntimeContract.RetryPendingInputResultState)?
  var sleep: @MainActor (_ milliseconds: Int) async throws -> Void
  var releaseReserve: @MainActor (String) -> Void
  var alert: @MainActor (_ title: String, _ message: String) -> Void
  var confirmSessionCreation: (@MainActor (String) async throws -> String)?
  var confirmSessionTurn: (@MainActor (String) async throws -> String)?

  init(
    createSession: @escaping @MainActor (String) async throws -> String,
    ensureSession: @escaping @MainActor (String) async throws -> Void,
    sendSessionTurn: @escaping @MainActor (String) async throws -> String,
    reconcilePendingInput: (@MainActor (_ sessionId: String, _ inputId: String) async throws -> RuntimeContract.RetryPendingInputResultState)? = nil,
    sleep: @escaping @MainActor (_ milliseconds: Int) async throws -> Void = { milliseconds in
      try await Task.sleep(for: .milliseconds(milliseconds))
    },
    releaseReserve: @escaping @MainActor (String) -> Void,
    alert: @escaping @MainActor (_ title: String, _ message: String) -> Void,
    confirmSessionCreation: (@MainActor (String) async throws -> String)? = nil,
    confirmSessionTurn: (@MainActor (String) async throws -> String)? = nil
  ) {
    self.createSession = createSession
    self.ensureSession = ensureSession
    self.sendSessionTurn = sendSessionTurn
    self.reconcilePendingInput = reconcilePendingInput
    self.sleep = sleep
    self.releaseReserve = releaseReserve
    self.alert = alert
    self.confirmSessionCreation = confirmSessionCreation
    self.confirmSessionTurn = confirmSessionTurn
  }
}

final class OutboxInflight: @unchecked Sendable {
  private let lock = NSLock()
  private var ids: [String: UUID] = [:]
  private var reconcilingIds = Set<String>()

  init() {}

  func contains(_ id: String) -> Bool { lock.withLock { ids[id] != nil } }
  func set(_ id: String, _ active: Bool) {
    lock.withLock {
      if active { ids[id] = UUID() } else { ids.removeValue(forKey: id) }
    }
  }
  func begin(_ id: String) -> UUID? {
    lock.withLock {
      guard ids[id] == nil else { return nil }
      let token = UUID(); ids[id] = token; return token
    }
  }
  @discardableResult
  func end(_ id: String, token: UUID) -> Bool {
    lock.withLock {
      guard ids[id] == token else { return false }
      ids.removeValue(forKey: id)
      return true
    }
  }
  func isReconciling(_ id: String) -> Bool { lock.withLock { reconcilingIds.contains(id) } }
  func setReconciling(_ id: String, _ active: Bool) {
    lock.withLock {
      if active { reconcilingIds.insert(id) } else { reconcilingIds.remove(id) }
    }
  }
}

@MainActor
final class OutboxDispatcher {
  struct Inputs: Equatable {
    var userId = ""
    var connected = false
    var foregroundSessionId = ""
    var latestUserMessages: [String: String] = [:]
    var catalogRevision = 0
    var context = OutboxForeground()
  }

  private typealias Plan = (queue: Bool, guide: Bool)

  private struct Trigger: Equatable {
    let store: ObjectIdentifier?
    let revision: Int
    let inputs: Inputs
  }

  static let maxSessionReserves = 8
  static let maxReconcileAttempts = 3
  static let reconcileBackoffMs = [1_000, 2_000]
  static let maxCreationRetries = 3
  static let creationRetryBackoffMs = [500, 1_500, 3_000]
  private static let retryableCreationReasons: Set<String> = [
    "metadata_not_ready",
    "machine_not_ready",
    "connection_switched",
  ]
  private static let occupying: Set<String> = ["creating", "sending", "unknown", "uploaded"]
  private static let settled: Set<String> = ["accepted", "queued", "failed"]
  static let busy: Set<String> = ["running", "initializing", "processing", "in_progress", "queued", "requestPermission", "waiting"]

  let inflight: OutboxInflight
  var settled: (() -> Void)?
  private let services: OutboxServices
  private let text: (String) -> String
  private let foreground: String?
  private var store: OutboxStore?
  private var inputs = Inputs()
  private var released: [String: String] = [:]
  private var trigger: Trigger?
  private var scheduled = false
  private var paused = Set<String>()
  private var pointed = Set<String>()
  private var openFailures: [String: Int] = [:]
  private var wakeup: Task<Void, Never>?
  private var observer: NSObjectProtocol?
  var retryPause: Duration = .milliseconds(1500)
  var confirmationPause: Duration = .seconds(5)
  private var reconcileAttempts: [String: (sendId: String, count: Int, waiting: Bool)] = [:]
  private var reconcileTasks: [String: Task<Void, Never>] = [:]
  private var creationRetries: [String: (sendId: String, count: Int, waiting: Bool)] = [:]
  private var creationRetryTasks: [String: Task<Void, Never>] = [:]
  private var wasReadyForReconcile = false
  private var wasConnectedForCreation = false

  private func wake(after delay: Duration) {
    guard wakeup == nil else { return }
    wakeup = Task { [weak self] in
      try? await Task.sleep(for: delay)
      guard let self, !Task.isCancelled else { return }
      self.wakeup = nil; self.paused.removeAll(); self.trigger = nil; self.schedule()
    }
  }

  init(services: OutboxServices, inflight: OutboxInflight, foreground: String? = nil, text: @escaping (String) -> String) {
    self.services = services
    self.inflight = inflight
    self.foreground = foreground
    self.text = text
    // The page and background dispatchers share one inflight set. A dispatcher that saw a session
    // held by the other one recorded its trigger and returned; nothing else wakes it once the hold
    // ends, so a settled record (unknown, accepted, waiting) would keep its stale status.
    observer = NotificationCenter.default.addObserver(forName: .lodyOutboxInflightReleased, object: inflight, queue: nil) {
      [weak self] note in
      let releaser = note.userInfo?["dispatcher"] as? ObjectIdentifier
      MainActor.assumeIsolated {
        guard let self, releaser != ObjectIdentifier(self) else { return }
        self.trigger = nil
        self.schedule()
        // The page's composer reads the shared set for canSend; refresh it even if no record changes.
        self.settled?()
      }
    }
  }

  isolated deinit {
    wakeup?.cancel()
    if let observer { NotificationCenter.default.removeObserver(observer) }
    for task in reconcileTasks.values { task.cancel() }
    for task in creationRetryTasks.values { task.cancel() }
  }

  func update(store: OutboxStore?, inputs: Inputs) {
    if self.store !== store || self.inputs.userId != inputs.userId {
      wakeup?.cancel(); wakeup = nil; paused.removeAll(); pointed.removeAll(); openFailures.removeAll()
      for task in reconcileTasks.values { task.cancel() }
      reconcileTasks.removeAll()
      reconcileAttempts.removeAll()
      wasReadyForReconcile = false
      for task in creationRetryTasks.values { task.cancel() }
      creationRetryTasks.removeAll()
      creationRetries.removeAll()
      wasConnectedForCreation = false
    } else if self.inputs.catalogRevision != inputs.catalogRevision {
      paused.removeAll()
    }
    if store != nil {
      let nowReady = foreground == nil ? inputs.connected : (inputs.context.live && !inputs.context.overflow)
      if nowReady && !wasReadyForReconcile {
        for task in reconcileTasks.values { task.cancel() }
        reconcileTasks.removeAll()
        reconcileAttempts.removeAll()
      }
      wasReadyForReconcile = nowReady
      if inputs.connected && !wasConnectedForCreation {
        for task in creationRetryTasks.values { task.cancel() }
        creationRetryTasks.removeAll()
        creationRetries.removeAll()
      }
      wasConnectedForCreation = inputs.connected
    }
    self.store = store
    self.inputs = inputs
    schedule()
  }

  func schedule() {
    guard !scheduled else { return }
    scheduled = true
    Task { @MainActor [weak self] in
      guard let self else { return }
      self.scheduled = false
      self.run()
    }
  }

  private func run() {
    let next = Trigger(store: store.map(ObjectIdentifier.init), revision: store?.revision ?? 0, inputs: inputs)
    guard next != trigger else { return }
    trigger = next
    guard let store, store.snapshot.ready else { return }
    let records = store.snapshot.records
    let activeSessions = Set(records.map(\.sessionId))
    for sessionId in Array(reconcileTasks.keys) where !activeSessions.contains(sessionId) {
      reconcileTasks.removeValue(forKey: sessionId)?.cancel()
      reconcileAttempts.removeValue(forKey: sessionId)
    }
    for sessionId in Array(creationRetryTasks.keys) where !activeSessions.contains(sessionId) {
      creationRetryTasks.removeValue(forKey: sessionId)?.cancel()
      creationRetries.removeValue(forKey: sessionId)
    }
    for sessionId in Array(creationRetries.keys) where !activeSessions.contains(sessionId) {
      creationRetries.removeValue(forKey: sessionId)
    }
    if let foreground {
      if let record = records.first(where: { $0.sessionId == foreground }) { considerForeground(record, store: store) }
      return
    }
    guard !inputs.userId.isEmpty else { return }
    var slots = records.filter { $0.sessionId != inputs.foregroundSessionId && Self.occupying.contains($0.phase) }.count
    for record in records { consider(record, store: store, slots: &slots) }
  }

  private func consider(_ record: OutboxRecord, store: OutboxStore, slots: inout Int) {
    let id = record.sessionId, phase = record.phase
    if record.creation == nil { clearCreationRetryState(id) }
    if Self.settled.contains(phase) {
      clearReconcileState(id)
      clearCreationRetryState(id)
      let key = "\(id):\(record.sendId):\(phase)"
      guard released[id] != key else { return }
      released[id] = key
      services.releaseReserve(id)
      return
    }
    released[id] = nil
    guard id != inputs.foregroundSessionId else { return }
    if confirm(record, store: store) { return }
    let latest = inputs.latestUserMessages[id]
    if phase == "unknown" || phase == "uploaded", latest == record.sendId {
      clearReconcileState(id)
      let removal = store.remove(id)
      let services = services
      Task { @MainActor in
        _ = await removal.result
        services.releaseReserve(id)
      }
      return
    }
    if services.confirmSessionCreation == nil, record.creation != nil, latest != nil, phase == "unknown" {
      clearCreationRetryState(id)
      store.put(record.with(phase: "waiting", dropCreation: true))
      return
    }
    if id != inputs.foregroundSessionId, record.creation == nil, !inflight.contains(id),
       inputs.connected, services.reconcilePendingInput != nil,
       phase == "unknown" || (phase == "uploaded" && record.send["guide"]?.truthy != true) {
      if canReconcileNow(record) {
        startReconcile(record, store: store)
      }
      return
    }
    guard id != inputs.foregroundSessionId, phase == "waiting", !paused.contains(record.sendId), !inflight.contains(id),
          inputs.connected, slots < Self.maxSessionReserves,
          record.creation == nil || !isWaitingCreationRetry(record) else { return }
    slots += 1
    start(record, store: store, plan: nil)
  }

  private func considerForeground(_ record: OutboxRecord, store: OutboxStore) {
    let id = record.sessionId, phase = record.phase, context = inputs.context
    if record.creation == nil { clearCreationRetryState(id) }
    guard !inflight.contains(id) else { return }
    if confirm(record, store: store) { return }
    if record.creation == nil,
       context.transcript.replied.contains(record.sendId)
       || context.transcript.settled.contains(record.sendId)
       || (phase == "queued" && context.transcript.queued.contains(record.sendId)) {
      clearReconcileState(id)
      store.remove(id)
      return
    }
    if services.confirmSessionCreation == nil, record.creation != nil, context.serverCreated, phase == "unknown" {
      clearCreationRetryState(id)
      store.put(record.with(phase: "waiting", dropCreation: true))
      return
    }
    let waitingLanded = phase == "waiting" && record.creation == nil && context.transcript.entryIds.contains(record.sendId)
    let uncertain = record.creation == nil
      && (phase == "unknown" || (phase == "uploaded" && record.send["guide"]?.truthy != true) || waitingLanded)
    if uncertain {
      if !context.overflow, !inputs.userId.isEmpty, context.live,
         services.reconcilePendingInput != nil, canReconcileNow(record) {
        startReconcile(record, store: store)
      }
      return
    }
    clearReconcileState(id)
    guard phase == "waiting", !paused.contains(record.sendId), !context.overflow, !inputs.userId.isEmpty,
          record.creation != nil || !context.transcript.entryIds.contains(record.sendId),
          record.creation == nil ? context.live : (inputs.connected && !isWaitingCreationRetry(record)) else { return }
    start(record, store: store, plan: context.plan(record.send))
  }

  private func clearCreationRetryState(_ sessionId: String) {
    creationRetryTasks.removeValue(forKey: sessionId)?.cancel()
    creationRetries.removeValue(forKey: sessionId)
  }

  private func isWaitingCreationRetry(_ record: OutboxRecord) -> Bool {
    let id = record.sessionId
    guard let current = creationRetries[id] else { return false }
    if current.sendId != record.sendId {
      clearCreationRetryState(id)
      return false
    }
    return current.waiting
  }

  private func clearReconcileState(_ sessionId: String) {
    reconcileTasks.removeValue(forKey: sessionId)?.cancel()
    reconcileAttempts.removeValue(forKey: sessionId)
  }

  private func canReconcileNow(_ record: OutboxRecord) -> Bool {
    let id = record.sessionId
    if let current = reconcileAttempts[id] {
      if current.sendId != record.sendId {
        clearReconcileState(id)
        return true
      }
      return !current.waiting && current.count < Self.maxReconcileAttempts
    }
    return true
  }

  private func startReconcile(_ record: OutboxRecord, store: OutboxStore) {
    guard let reconcilePendingInput = services.reconcilePendingInput else { return }
    let id = record.sessionId, sendId = record.sendId
    guard let lease = inflight.begin(id) else { return }
    reconcileTasks.removeValue(forKey: id)?.cancel()
    let attempt = (reconcileAttempts[id]?.sendId == sendId ? (reconcileAttempts[id]?.count ?? 0) : 0) + 1
    reconcileAttempts[id] = (sendId: sendId, count: attempt, waiting: true)
    inflight.setReconciling(id, true)
    settled?()
    Task { @MainActor [weak self] in
      guard let self else { return }
      let resolved = await self.reconcile(record, store: store, reconcilePendingInput: reconcilePendingInput)
      self.inflight.setReconciling(id, false)
      self.release(id, lease: lease)
      if resolved {
        self.clearReconcileState(id)
      } else if self.reconcileAttempts[id]?.sendId == sendId {
        if attempt < Self.maxReconcileAttempts {
          let delayMs = Self.reconcileBackoffMs[min(attempt - 1, Self.reconcileBackoffMs.count - 1)]
          self.reconcileTasks[id] = Task { @MainActor [weak self] in
            do { try await self?.services.sleep(delayMs) } catch { return }
            guard let self, !Task.isCancelled, self.reconcileAttempts[id]?.sendId == sendId else { return }
            self.reconcileTasks.removeValue(forKey: id)
            self.reconcileAttempts[id]?.waiting = false
            self.trigger = nil
            self.schedule()
          }
        } else {
          self.reconcileAttempts[id]?.waiting = false
          if let current = store.snapshot.records.first(where: { $0.sessionId == id }),
             current.sendId == sendId, current.phase == "waiting" {
            store.put(current.with(phase: "unknown"))
          }
        }
      }
      if self.foreground != nil {
        self.trigger = nil
        self.schedule()
        self.settled?()
      }
    }
  }

  private func reconcile(
    _ record: OutboxRecord,
    store: OutboxStore,
    reconcilePendingInput: @MainActor (_ sessionId: String, _ inputId: String) async throws -> RuntimeContract.RetryPendingInputResultState
  ) async -> Bool {
    let id = record.sessionId, sendId = record.sendId
    let stillMatches = { () -> OutboxRecord? in
      guard let current = store.snapshot.records.first(where: { $0.sessionId == id }),
            current.sendId == sendId, current.creation == nil,
            ["unknown", "uploaded", "waiting"].contains(current.phase) else { return nil }
      return current
    }
    guard stillMatches() != nil else { return true }
    do {
      try await services.ensureSession(id)
      guard stillMatches() != nil else { return true }
      let result = try await reconcilePendingInput(id, sendId)
      guard let current = stillMatches() else { return true }
      switch result {
      case .settled:
        let removal = store.remove(id)
        _ = await removal.result
        if foreground == nil { services.releaseReserve(id) }
        return true
      case .accepted:
        var next = current.with(phase: "accepted")
        next.send["reason"] = nil
        next.send["rpcAccepted"] = .bool(false)
        _ = await store.put(next).result
        return true
      case .queued:
        var next = current.with(phase: "queued")
        next.send["reason"] = nil
        next.send["queue"] = .bool(true)
        _ = await store.put(next).result
        return true
      case .notSaved:
        let next = current.with(phase: "failed", reason: "not_saved")
        _ = await store.put(next).result
        return true
      case .terminal:
        var next = current.with(phase: "failed", reason: "input_already_terminal")
        next.send["id"] = .string(UUID().uuidString.lowercased())
        _ = await store.put(next).result
        return true
      case .pending:
        return false
      }
    } catch {
      return false
    }
  }

  private func start(_ record: OutboxRecord, store: OutboxStore, plan: Plan?) {
    let id = record.sessionId
    guard let lease = inflight.begin(id) else { return }
    let marked = record.with(phase: record.creation == nil ? "sending" : "creating")
    let marking = store.put(marked)
    let userId = inputs.userId
    Task { @MainActor in
      await self.dispatch(record, marked: marked, marking: marking, store: store, userId: userId, plan: plan, lease: lease)
      self.release(id, lease: lease)
      guard self.foreground != nil else { return }
      self.trigger = nil
      self.schedule()
      self.settled?()
    }
  }

  private func release(_ id: String, lease: UUID) {
    // A created session is released before its write settles; the page may claim it meanwhile.
    guard inflight.end(id, token: lease) else { return }
    // Wake only the other dispatchers: rerunning this one would retry a session_not_ready
    // background send at once instead of on the next catalog change.
    NotificationCenter.default.post(name: .lodyOutboxInflightReleased, object: inflight,
                                    userInfo: ["dispatcher": ObjectIdentifier(self)])
  }

  private func dispatch(_ record: OutboxRecord, marked: OutboxRecord, marking: Task<Void, Error>,
                        store: OutboxStore, userId: String, plan: Plan?, lease: UUID) async {
    let id = record.sessionId
    var started = false
    do {
      try await marking.value
      guard self.store === store, self.inputs.userId == userId else { return }
      let latest = store.snapshot.records.first { $0.sessionId == id }
      guard latest?.sendId == record.sendId, latest?.phase == marked.phase else { return }
      if let creation = record.creation {
        started = true
        let result = try Self.parse(await services.createSession(creation))
        guard stillOwns(record, in: store) else { return }
        switch result["state"]?.string {
        case "created":
          guard let session = result["session"]?.object else { throw OutboxError.invalidRecord }
          clearCreationRetryState(id)
          release(id, lease: lease)
          var created = record.with(phase: "waiting", dropCreation: true)
          created.session = session
          try await store.put(created).value
        case "rejected":
          let reason = result["reason"]?.string
          if result["retryable"] == .bool(true) || reason.map({ Self.retryableCreationReasons.contains($0) }) == true {
            if foreground == nil && inputs.foregroundSessionId == id {
              clearCreationRetryState(id)
              release(id, lease: lease)
              try await store.put(record.with(phase: "waiting")).value
              return
            }
            let sendId = record.sendId
            let attempt = (creationRetries[id]?.sendId == sendId ? (creationRetries[id]?.count ?? 0) : 0) + 1
            if attempt <= Self.maxCreationRetries {
              creationRetryTasks.removeValue(forKey: id)?.cancel()
              creationRetries[id] = (sendId: sendId, count: attempt, waiting: true)
              release(id, lease: lease)
              try await store.put(record.with(phase: "waiting")).value
              let delayMs = Self.creationRetryBackoffMs[min(attempt - 1, Self.creationRetryBackoffMs.count - 1)]
              creationRetryTasks[id] = Task { @MainActor [weak self] in
                do { try await self?.services.sleep(delayMs) } catch { return }
                guard let self, !Task.isCancelled, self.creationRetries[id]?.sendId == sendId else { return }
                self.creationRetryTasks.removeValue(forKey: id)
                self.creationRetries[id]?.waiting = false
                self.trigger = nil
                self.schedule()
              }
              return
            }
          }
          clearCreationRetryState(id)
          await fail(record, store: store, reason: quotaError(reason, fallback: "send.error.sessionNotCreated"))
        default:
          clearCreationRetryState(id)
          try await store.put(record.with(phase: "unknown")).value
        }
        return
      }
      do { try await services.ensureSession(id); openFailures[record.sendId] = nil } catch {
        guard stillOwns(record, in: store) else { return }
        if !(error is OutboxError) && !(error is CancellationError) {
          let failures = (openFailures[record.sendId] ?? 0) + 1
          if failures < 3 {
            openFailures[record.sendId] = failures
            await wait(record, store: store, lease: lease); return
          }
        }
        openFailures[record.sendId] = nil
        await fail(record, store: store, reason: text("native.runtime.sessionNotSyncedRetry"))
        return
      }
      guard stillOwns(record, in: store) else { return }
      started = true
      let result = try Self.parse(await services.sendSessionTurn(Self.turn(record, userId: userId, plan: plan)))
      guard stillOwns(record, in: store) else { return }
      let state = result["state"]?.string ?? ""
      if state == "not_sent" {
        let reason = result["reason"]?.string
        // An earlier Roost input still awaits its owner and nothing was written. Keep the send
        // pending under the same identity, pausing in background so it does not spin.
        if reason == "previous_input_pending" {
          if plan == nil {
            await wait(record, store: store, lease: lease)
          } else {
            release(id, lease: lease)
            try await store.put(record.with(phase: "waiting")).value
          }
          return
        }
        if Self.notReady(result, background: plan == nil) {
          await wait(record, store: store, lease: lease)
          return
        }
        await fail(record, store: store, reason: quotaError(reason, fallback: "send.error.notSent"))
        return
      }
      var next = record.with(phase: ["accepted", "uploaded", "queued"].contains(state) ? state : "unknown")
      if state == "accepted", result["rpcAccepted"] == .bool(false) {
        next.send["rpcAccepted"] = .bool(false)
      } else {
        next.send["rpcAccepted"] = nil
      }
      if state == "queued" {
        next.send["queue"] = .bool(true)
      }
      if let plan { next.send["guide"] = .bool(plan.guide) }
      try await store.put(next).value
    } catch {
      guard stillOwns(record, in: store) else { return }
      if started { _ = await store.put(record.with(phase: "unknown")).result }
      else { await fail(record, store: store, reason: text("send.error.draftSaveFailed")) }
    }
  }

  private func stillOwns(_ record: OutboxRecord, in store: OutboxStore) -> Bool {
    store.snapshot.records.first(where: { $0.sessionId == record.sessionId })?.sendId == record.sendId
  }

  private func current(_ record: OutboxRecord, store: OutboxStore, userId: String) -> Bool {
    self.store === store && inputs.userId == userId && stillOwns(record, in: store)
  }

  private static func notReady(_ result: [String: OutboxValue], background: Bool = true) -> Bool {
    if result["retryable"] == .bool(true) { return true }
    let reason = result["reason"]?.string ?? ""
    return reason == "metadata_not_ready" || (background && reason == "session_not_ready")
  }

  private func wait(_ record: OutboxRecord, store: OutboxStore, lease: UUID) async {
    guard stillOwns(record, in: store) else { return }
    let attached = self.store === store && inputs.userId != ""
    if attached { paused.insert(record.sendId) }
    release(record.sessionId, lease: lease)
    // Release ownership before the store notification wakes either dispatcher.
    _ = await store.put(record.with(phase: "waiting")).result
    if attached { wake(after: retryPause) }
  }

  /// Confirm an ended attempt from a fresh replica; never replay an unknown write.
  private func confirm(_ record: OutboxRecord, store: OutboxStore) -> Bool {
    guard record.phase == "unknown" || (record.phase == "uploaded" && !pointed.contains(record.sendId)),
      let creation = services.confirmSessionCreation, let turn = services.confirmSessionTurn else { return false }
    guard inputs.connected || inputs.context.live else { return true }
    guard !paused.contains(record.sendId), let lease = inflight.begin(record.sessionId) else { return true }
    paused.insert(record.sendId)
    let user = inputs.userId
    Task { @MainActor [weak self] in
      guard let self else { return }
      defer {
        self.release(record.sessionId, lease: lease)
        if self.store === store, self.inputs.userId == user { self.wake(after: self.confirmationPause) }
      }
      do {
        guard self.current(record, store: store, userId: user) else { return }
        let reply: String
        if let payload = record.creation { reply = try await creation(payload) }
        else {
          try await self.services.ensureSession(record.sessionId)
          guard self.current(record, store: store, userId: user) else { return }
          let payload = OutboxValue.object(["sessionId": .string(record.sessionId), "id": .string(record.sendId)])
          let data = try JSONEncoder().encode(payload)
          reply = try await turn(String(decoding: data, as: UTF8.self))
        }
        let verdict = try Self.parse(reply)
        guard self.store === store, self.inputs.userId == user,
          let latest = store.snapshot.records.first(where: { $0.sessionId == record.sessionId }),
          latest.sendId == record.sendId, latest.phase == record.phase else { return }
        var state = verdict["state"]?.string ?? ""
        if state == "seen" {
          if record.creation != nil { state = "created" }
          else { state = verdict["delivery"]?.string ?? "uploaded" }
        }
        if record.phase == "uploaded" {
          if ["uploaded", "queued", "seen"].contains(state) { self.pointed.insert(record.sendId) }
          return
        }
        switch state {
        case "created":
          self.release(record.sessionId, lease: lease)
          self.paused.remove(record.sendId)
          var next = latest.with(phase: "waiting", dropCreation: true)
          if let session = verdict["session"]?.object { next.session = session }
          _ = await store.put(next).result
        case "uploaded", "queued":
          self.pointed.insert(record.sendId)
          _ = await store.put(latest.with(phase: state)).result
        case "absent":
          var next = latest.with(phase: "failed", reason: self.text("send.error.notDelivered"))
          next.send["id"] = .string(verdict["retryId"]?.string ?? UUID().uuidString)
          guard case .success = await store.put(next).result, self.store === store, self.inputs.userId == user else { return }
          self.services.alert(self.text("send.alert.title"), self.text("send.error.notDelivered"))
        default: break
        }
      } catch { /* Still unknown; ask again after the bounded pause. */ }
    }
    return true
  }

  private func fail(_ record: OutboxRecord, store: OutboxStore, reason: String) async {
    guard case .success = await store.put(record.with(phase: "failed", reason: reason)).result, self.store === store else { return }
    services.alert(text("send.alert.title"), reason == "mention_expansion_failed" ? text("send.error.mentions") : reason)
  }

  func quotaError(_ reason: String?, fallback: String) -> String {
    let keys = [
      "session_not_ready": "native.runtime.sessionNotSyncedRetry",
      "metadata_not_ready": "native.runtime.sessionNotSyncedRetry",
      "machine_not_ready": "native.runtime.sessionNotSyncedRetry",
      "connection_switched": "native.runtime.sessionNotSyncedRetry",
      "invalid_params": "send.error.notSent",
      "roost_input_unsupported": "send.error.notSent",
      "workspace_read_only": "send.error.notSent",
      "storage_quota_exceeded": "send.error.notSent",
      "shortcut_unavailable": "send.error.shortcut",
      "mcp_catalog_unavailable": "send.error.mcpCatalog",
      "mcp_connection_missing": "send.error.mcpConnection",
      "workspace_payment_required": "send.error.workspacePaymentRequired",
      "free_session_limit_reached": "send.error.freeSessionLimit",
      "free_session_turn_limit_reached": "send.error.freeTurnLimit",
    ]
    if let reason, let key = keys[reason] { return text(key) }
    if let reason, !reason.isEmpty { return reason }
    return text(fallback)
  }

  private static func parse(_ json: String) throws -> [String: OutboxValue] {
    guard let value = try JSONDecoder().decode(OutboxValue.self, from: Data(json.utf8)).object else {
      throw OutboxError.invalidRecord
    }
    return value
  }

  static func turn(_ record: OutboxRecord, userId: String, plan: (queue: Bool, guide: Bool)? = nil) -> String {
    let session = record.session, send = record.send
    let isPa = send["isPaSession"] == .bool(true)
    let busy = send["queue"] == .bool(true) || Self.busy.contains(session["status"]?.string ?? "")
    let resolvedPlan: (queue: Bool, guide: Bool)
    if let plan {
      resolvedPlan = (isPa ? false : plan.queue, plan.guide)
    } else if isPa {
      resolvedPlan = (false, send["guide"] == .bool(true))
    } else {
      resolvedPlan = (send["guide"]?.truthy != true && busy, send["guide"] == .bool(true))
    }
    var payload: [String: OutboxValue] = [
      "userId": .string(userId),
      "guide": .bool(resolvedPlan.guide),
      "queue": .bool(resolvedPlan.queue),
    ]
    payload["sessionId"] = session["id"]
    for key in ["machineId", "cliType", "agentType", "resume"] { payload[key] = session[key] }
    for key in [
      "id", "text", "attachments", "agentRoleId", "quotes", "mcpServerIds",
      "isPaSession", "paHoldMs", "paImmediate", "paReplyTo",
    ] {
      payload[key] = send[key]
    }
    let choice = send["choice"]?.object ?? [:]
    for (from, to) in [("modelId", "modelId"), ("modeId", "modeId"), ("effort", "reasoningEffort"),
                       ("reasoningEffortConfigId", "reasoningEffortConfigId"), ("configOptionValues", "configOptionValues")] {
      payload[to] = choice[from]
    }
    let encoder = JSONEncoder()
    encoder.outputFormatting = .withoutEscapingSlashes
    return (try? encoder.encode(OutboxValue.object(payload))).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
  }
}
