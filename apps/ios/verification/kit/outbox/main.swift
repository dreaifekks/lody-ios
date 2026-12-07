import Foundation
import LodyCore

@MainActor final class Gate {
  private var waiters: [CheckedContinuation<Void, Error>] = []
  private var outcome: Result<Void, Error>?

  func wait() async throws {
    if let outcome { return try outcome.get() }
    try await withCheckedThrowingContinuation { waiters.append($0) }
  }

  func open(_ result: Result<Void, Error> = .success(())) {
    outcome = result
    waiters.forEach { $0.resume(with: result) }
    waiters = []
  }
}

@MainActor final class Disk {
  var generation = 0
  var values: [String: String] = [:]
  var writes: [(key: String, value: String)] = []
  var hydration: [String: Gate] = [:]
  var block: Gate?

  var persistence: OutboxPersistence {
    OutboxPersistence(
      generation: { MainActor.assumeIsolated { self.generation } },
      read: { key in await self.read(key) },
      write: { key, value, generation in try await self.write(key, value, generation) })
  }

  func read(_ key: String) async -> String? {
    if let gate = hydration[key] { try? await gate.wait() }
    return values[key]
  }

  func write(_ key: String, _ value: String, _ version: Int) async throws {
    writes.append((key, value))
    if let block { try await block.wait() }
    if version == generation { values[key] = value }
  }

  func records(_ key: String) -> [OutboxRecord] {
    values[key].flatMap { try? JSONDecoder().decode([OutboxRecord].self, from: Data($0.utf8)) } ?? []
  }
}

@MainActor final class Network {
  var ensured: [String] = []
  var sent: [[String: OutboxValue]] = []
  var reconciled: [(String, String)] = []
  var sleeps: [Int] = []
  var created: [String] = []
  var released: [String] = []
  var alerts: [(String, String)] = []
  var ensure: (String) async throws -> Void = { _ in }
  var send: ([String: OutboxValue]) async throws -> String = { _ in #"{"state":"accepted"}"# }
  var reconcile: ((String, String) async throws -> RuntimeContract.RetryPendingInputResultState)? = nil
  var sleep: (Int) async throws -> Void = { _ in }
  var create: (String) async throws -> String = { _ in throw OutboxError.invalidRecord }

  var services: OutboxServices {
    let reconciler: (@MainActor (String, String) async throws -> RuntimeContract.RetryPendingInputResultState)?
    if let fn = reconcile {
      reconciler = { sessionId, inputId in
        self.reconciled.append((sessionId, inputId))
        return try await fn(sessionId, inputId)
      }
    } else {
      reconciler = nil
    }
    return OutboxServices(
      createSession: { payload in self.created.append(payload); return try await self.create(payload) },
      ensureSession: { id in self.ensured.append(id); try await self.ensure(id) },
      sendSessionTurn: { payload in
        let args = try JSONDecoder().decode(OutboxValue.self, from: Data(payload.utf8)).object ?? [:]
        self.sent.append(args)
        return try await self.send(args)
      },
      reconcilePendingInput: reconciler,
      sleep: { ms in
        self.sleeps.append(ms)
        try await self.sleep(ms)
      },
      releaseReserve: { self.released.append($0) },
      alert: { self.alerts.append(($0, $1)) })
  }
}

func settle() async {
  for _ in 0..<6 {
    try? await Task.sleep(nanoseconds: 2_000_000)
    await Task.yield()
  }
}

@MainActor func waitUntil(_ condition: () -> Bool) async throws {
  let deadline = ContinuousClock.now + .seconds(5)
  while !condition() && ContinuousClock.now < deadline {
    try await Task.sleep(for: .milliseconds(10))
  }
}

func session(_ id: String, status: String = "idle") -> [String: OutboxValue] {
  ["id": .string(id), "machineId": .string("m1"), "cliType": .string("builtin"), "agentType": .string("codex"),
   "archived": .bool(false), "status": .string(status)]
}

func record(_ id: String, phase: String = "waiting", sendId: String? = nil, extra: [String: OutboxValue] = [:]) -> OutboxRecord {
  var send: [String: OutboxValue] = [
    "id": .string(sendId ?? "turn-\(id)"), "text": .string("hello"), "startedAt": .number(1_780_000_000_000),
    "attachments": .array([.object(["id": .string("file"), "uri": .string("file:///draft"), "name": .string("draft.txt"), "kind": .string("file")])]),
    "phase": .string(phase), "choice": .object([:]),
  ]
  send.merge(extra) { $1 }
  return OutboxRecord(session: session(id), send: send)
}

@MainActor func phases(_ store: OutboxStore) -> [String] { store.snapshot.records.map(\.phase) }

@MainActor var retained: [AnyObject] = []

@MainActor func harness(_ records: [OutboxRecord], _ network: Network, inputs: OutboxDispatcher.Inputs? = nil,
                        foreground: String? = nil) async -> (OutboxDispatcher, OutboxStore, Disk) {
  let disk = Disk()
  disk.values["pending-sends:u1:w"] = OutboxRecord.encode(records)
  let stores = OutboxStores(persistence: disk.persistence, awaitingConfirmation: { "send.reason.awaitingConfirmation" })
  retained.append(stores)
  let store = stores.store(user: "u1", workspace: "w")!
  let dispatcher = OutboxDispatcher(services: network.services, inflight: OutboxInflight(), foreground: foreground, text: { $0 })
  stores.onChange = { [weak dispatcher] _ in dispatcher?.schedule() }
  dispatcher.update(store: store, inputs: inputs ?? .init(userId: "u1", connected: true))
  await settle()
  return (dispatcher, store, disk)
}

// The production submit method runs against injected mode and actual OutboxStore ports.
@MainActor struct CreateSessionService {
  var workspaceMode: (String) -> WorkspaceContentMode
  var put: (String, String, String) -> Task<Void, Error>
}

@main struct OutboxCheck {
  @MainActor static func main() async throws {
    let admissionDisk = Disk()
    let admissionStore = OutboxStore(key: "pending-sends:u:guarded", generation: 0, persistence: admissionDisk.persistence, awaitingConfirmation: "waiting")
    var mode: WorkspaceContentMode = .unknown
    let service = CreateSessionService(workspaceMode: { _ in mode }, put: { _, _, json in
      guard let record = OutboxRecord.decode(json) else { return Task { throw OutboxError.invalidRecord } }
      return admissionStore.put(record)
    })
    let json = String(decoding: try JSONEncoder().encode(record("blocked-prompt")), as: UTF8.self)
    for blocked in [WorkspaceContentMode.e2ee, .unknown] {
      mode = blocked
      do { _ = try service.submit(user: "u", workspace: "guarded", json: json); preconditionFailure("Blocked creation entered the outbox") }
      catch WorkspaceContentError.blocked { }
      precondition(admissionStore.snapshot.records.isEmpty && admissionDisk.values.isEmpty, "Encrypted/unknown creation must not publish or persist prompt/attachments")
    }
    mode = .plaintext
    try await service.submit(user: "u", workspace: "guarded", json: json).value
    precondition(admissionDisk.records("pending-sends:u:guarded").count == 1 && admissionStore.snapshot.records.count == 1)
    print("PASS: production CreateSessionService.submit blocks encrypted/unknown prompts before outbox publication and persistence; plaintext still writes")
    let lateDisk = Disk(), hydration = Gate()
    lateDisk.hydration["late-admission"] = hydration
    var admitted = true
    let lateStore = OutboxStore(key: "late-admission", generation: 0, persistence: lateDisk.persistence, awaitingConfirmation: "waiting", admit: {
      if !admitted { throw WorkspaceContentError.blocked }
    })
    let queued = lateStore.put(record("queued-before-encryption"))
    admitted = false; hydration.open()
    do { try await queued.value; preconditionFailure("A queued plaintext write must recheck admission") }
    catch WorkspaceContentError.blocked { }
    precondition(lateDisk.values.isEmpty, "Encryption discovered before queued write admission must prevent disk persistence")
    print("PASS: queued outbox writes recheck mode immediately before persistence without blocking cleanup")
    try await pendingSends()
    try await dispatch()
    try await foreground()
    try await handoff()
    try await failedSendRecovery()
    try await retryReferences()
    try await reconciledDelivery()
    try await automaticReconciliationAndQueue()
  }

  @MainActor static func automaticReconciliationAndQueue() async throws {
    // 1. Foreground unknown send reconciles automatically across all authoritative states without replaying sendSessionTurn.
    var network = Network()
    network.reconcile = { _, _ in .accepted }
    var (dispatcher, store, _) = await harness([record("s1", phase: "unknown", sendId: "auto-accepted")], network, inputs: page(), foreground: "s1")
    precondition(network.sent.isEmpty && network.reconciled.count == 1 && network.reconciled[0] == ("s1", "auto-accepted"))
    precondition(phases(store) == ["accepted"] && store.snapshot.records[0].send["rpcAccepted"] == .bool(false))

    // 2. Unconfirmed queued send reconciles first (even when mq entry is already projected), then removes once queued.
    network = Network()
    network.reconcile = { _, _ in .queued }
    let queuedEntries: [[String: Any]] = [["id": "auto-queued", "role": "user", "status": "queued"]]
    (dispatcher, store, _) = await harness([record("s1", phase: "unknown", sendId: "auto-queued", extra: ["queue": .bool(true)])],
                                           network, inputs: page(queuedEntries), foreground: "s1")
    await settle()
    precondition(network.sent.isEmpty && network.reconciled.count == 1 && network.reconciled[0] == ("s1", "auto-queued"),
      "Queued unknown send must reconcile to repair messageQueueUpdatedAt before acknowledging")
    precondition(store.snapshot.records.isEmpty, "Once reconciled to queued and present in transcript.queued, the Outbox record clears")

    // 3. Authoritative not_saved and terminal transitions unlock the composer without replaying or showing modal alert storms.
    network = Network()
    network.reconcile = { _, _ in .notSaved }
    (dispatcher, store, _) = await harness([record("s1", phase: "unknown", sendId: "auto-missing")], network, inputs: page(), foreground: "s1")
    precondition(network.sent.isEmpty && phases(store) == ["failed"] && store.snapshot.records[0].send["reason"] == .string("not_saved"))
    precondition(network.alerts.isEmpty, "Background/automatic reconciliation must not spam modal alerts")

    network = Network()
    network.reconcile = { _, _ in .terminal }
    (dispatcher, store, _) = await harness([record("s1", phase: "unknown", sendId: "auto-terminal")], network, inputs: page(), foreground: "s1")
    precondition(network.sent.isEmpty && phases(store) == ["failed"] && store.snapshot.records[0].sendId != "auto-terminal")

    // 4. Persistent failure is bounded to maxReconcileAttempts per live epoch and resets after offline -> live reconnect.
    network = Network()
    var failReconcile = true
    network.reconcile = { _, _ in
      if failReconcile { throw OutboxError.invalidRecord }
      return .settled
    }
    (dispatcher, store, _) = await harness([record("s1", phase: "unknown", sendId: "bounded")], network, inputs: page(), foreground: "s1")
    await settle()
    precondition(network.reconciled.count == OutboxDispatcher.maxReconcileAttempts, "Expected \(OutboxDispatcher.maxReconcileAttempts) bounded attempts, got \(network.reconciled.count)")
    precondition(network.sleeps == OutboxDispatcher.reconcileBackoffMs, "Expected backoff \(OutboxDispatcher.reconcileBackoffMs), got \(network.sleeps)")
    precondition(network.sent.isEmpty && phases(store) == ["unknown"])
    dispatcher.update(store: store, inputs: page(live: false))
    await settle()
    failReconcile = false
    dispatcher.update(store: store, inputs: page(live: true))
    await settle()
    precondition(network.reconciled.count == OutboxDispatcher.maxReconcileAttempts + 1 && store.snapshot.records.isEmpty,
      "Offline -> live transition resets the bounded reconciliation budget and clears settled turns")

    // 5. Background dispatcher reconciles non-foreground unknown records and releases reserves when settled.
    network = Network()
    network.reconcile = { _, _ in .settled }
    (dispatcher, store, _) = await harness([record("bg1", phase: "unknown", sendId: "bg-settled")], network)
    await settle()
    precondition(network.sent.isEmpty && network.reconciled.count == 1 && store.snapshot.records.isEmpty && network.released == ["bg1"])

    // 6. Deleting a queued row discards its matching Outbox record.
    let senderDisk = Disk(), senderNet = Network()
    let senderStore = OutboxStore(key: "queue-discard", generation: 0, persistence: senderDisk.persistence, awaitingConfirmation: "unknown")
    try await senderStore.put(record("s1", phase: "queued", sendId: "q-del", extra: ["queue": .bool(true)])).value
    let sender = SessionSender(sessionId: "s1", store: senderStore, services: senderNet.services, inflight: OutboxInflight())
    sender.discardMatching("other")
    precondition(sender.record?.sendId == "q-del")
    sender.discardMatching("q-del")
    await settle()
    precondition(sender.record == nil)
    _ = dispatcher
    print("PASS: automatic Outbox reconciliation repairs or fails uncertain turns within bounded retries without replaying, and bounds queued handoff")
  }

  @MainActor static func reconciledDelivery() async throws {
    let disk = Disk(), network = Network()
    let store = OutboxStore(key: "reconciled-input", generation: 0, persistence: disk.persistence, awaitingConfirmation: "unknown")
    store.onChange = { NotificationCenter.default.post(name: .lodyOutboxDidChange, object: store) }
    let original = record("s1", phase: "unknown", sendId: "original")
    try await store.put(original).value
    let sender = SessionSender(sessionId: "s1", store: store, services: network.services, inflight: OutboxInflight())
    sender.update(.init(userId: "u1", connected: true, session: SessionItem(id: "s1"), context: OutboxForeground(live: true)))
    defer { store.onChange = nil }
    try await sender.confirmPending("unrelated")
    precondition(sender.record?.phase == "unknown")
    precondition(!sender.canSend, "Unknown delivery locks fresh sends until reconciled")
    try await sender.confirmPending("original")
    var expectedConfirmed = original.with(phase: "accepted")
    expectedConfirmed.send["reason"] = nil
    expectedConfirmed.send["rpcAccepted"] = .bool(false)
    precondition(sender.record == expectedConfirmed, "Delivery confirmation preserves payload, unlocks composer, and does not infer active execution")
    precondition(sender.canSend && !sender.awaitingReply, "Confirmed handoff without RPC ACK unlocks composer without inferring running")
    precondition(disk.records("reconciled-input").first?.phase == "accepted", "Confirmation must survive restart")
    precondition(network.sent.isEmpty, "Reconciliation must not replay the original send")
    let notSaved = record("s1", phase: "unknown", sendId: "not-saved")
    try await store.put(notSaved).value
    try await sender.markNotSaved("not-saved")
    precondition(sender.record?.phase == "failed" && sender.record?.sendId == "not-saved" && sender.canSend,
      "Authoritative not_saved transitions unknown to retryable failed keeping identity and payload")
    let tombstoned = record("s1", phase: "unknown", sendId: "tombstoned")
    try await store.put(tombstoned).value
    try await sender.markTerminal("tombstoned", replacementId: "fresh-uuid")
    precondition(sender.record?.phase == "failed" && sender.record?.sendId == "fresh-uuid" && sender.canSend,
      "Terminal tombstone replaces the send ID so retry never replays a tombstoned ID")
    let queuedUnknown = record("s1", phase: "unknown", sendId: "queued-id")
    try await store.put(queuedUnknown).value
    try await sender.markQueued("queued-id")
    precondition(sender.record?.phase == "queued" && sender.record?.send["queue"] == .bool(true) && sender.canSend,
      "Queued reconciliation transitions unknown to queued and unlocks composer")
    let replacement = record("s1", phase: "unknown", sendId: "replacement")
    try await store.put(replacement).value
    try await sender.confirmPending("original")
    try await sender.markNotSaved("original")
    try await sender.markTerminal("original")
    try await sender.markQueued("original")
    try await sender.discardPending("original")
    precondition(sender.record == replacement, "Late exact-ID results cannot replace or remove a newer pending turn")
    try await sender.discardPending("replacement")
    precondition(sender.record == nil)
    // Durable handoff without RPC ACK from sendTurn also unlocks composer without awaitingReply.
    let durableNet = Network()
    durableNet.send = { _ in #"{"state":"accepted","id":"D-durable","rpcAccepted":false}"# }
    let (_, durableStore, _) = await harness([record("s1", sendId: "D-durable")], durableNet, inputs: page(), foreground: "s1")
    precondition(durableStore.snapshot.records.first?.phase == "accepted" && durableStore.snapshot.records.first?.send["rpcAccepted"] == .bool(false))
    print("PASS: explicit handoff reconciliation confirms delivery without replay, handles not_saved/terminal/queued, survives restart, and fences late results by exact input")
  }

  @MainActor static func retryReferences() async throws {
    let disk = Disk(), network = Network()
    let store = OutboxStore(key: "references", generation: 0, persistence: disk.persistence, awaitingConfirmation: "unknown")
    store.onChange = { NotificationCenter.default.post(name: .lodyOutboxDidChange, object: store) }
    var draft = record("s1", phase: "failed", extra: [
      "text": .string("$audit @role:reviewer"), "displayText": .string("$audit 🧪 Reviewer"),
      "quotes": .array([.object(["id": .string("q"), "text": .string("Quote")])]),
      "reason": .string("mention_expansion_failed"),
    ])
    var legacy = draft.with(phase: "waiting")
    legacy.send["reason"] = nil
    legacy.send["literalReferences"] = .bool(true)
    let restored = OutboxRecord.restore(OutboxRecord.encode([legacy]), awaitingConfirmation: "unknown")
    precondition(restored == [draft], "An old queued literal send must wait for explicit retry before expanding references")
    legacy.send["phase"] = .string("sending")
    let uncertain = OutboxRecord.restore(OutboxRecord.encode([legacy]), awaitingConfirmation: "unknown")
    precondition(uncertain == [draft.with(phase: "unknown", reason: "unknown")])
    try await store.put(restored[0]).value
    let sender = SessionSender(sessionId: "s1", store: store, services: network.services, inflight: OutboxInflight())
    sender.update(.init(userId: "u1", connected: true, session: SessionItem(id: "s1"), context: OutboxForeground(live: true)))
    defer { store.onChange = nil; sender.changed = nil }
    sender.retry("replaced")
    precondition(sender.record == draft)
    let accepted = Gate()
    sender.changed = { if sender.record?.phase == "accepted", sender.canSend { accepted.open() } }
    sender.retry(draft.sendId)
    sender.retry(draft.sendId)
    try await accepted.wait()
    precondition(network.sent.count == 1)
    var payload = network.sent[0]
    precondition(payload["id"] == draft.send["id"] && payload["attachments"] == draft.send["attachments"])
    payload["billingEntitlement"] = .null
    let params = try JSONDecoder().decode(RuntimeContract.SendTurnParams.self, from: JSONEncoder().encode(payload))
    let wire = try JSONDecoder().decode([String: OutboxValue].self, from: JSONEncoder().encode(params))
    precondition(wire["text"] == draft.send["text"])
    precondition(wire["quotes"] == draft.send["quotes"])
    draft.send["phase"] = .string("unknown")
    try await store.put(draft).value
    sender.retry(draft.sendId)
    precondition(sender.record == draft)
    print("PASS: explicit retry sends the original reference tokens once, preserving identity, quotes and attachments")
  }

  @MainActor static func failedSendRecovery() async throws {
    let disk = Disk()
    let store = OutboxStore(key: "pending-sends:u1:w", generation: 0, persistence: disk.persistence, awaitingConfirmation: "unknown")
    store.onChange = { NotificationCenter.default.post(name: .lodyOutboxDidChange, object: store) }
    try await store.put(record("s1", phase: "failed", sendId: "failed-image")).value
    let network = Network()
    let completed = Gate()
    let inflight = OutboxInflight()
    let sender = SessionSender(sessionId: "s1", store: store, services: network.services, inflight: inflight)
    defer { store.onChange = nil; sender.changed = nil }
    sender.update(.init(userId: "u1", connected: true, session: SessionItem(id: "s1"), context: OutboxForeground(live: true)))
    precondition(sender.canSend, "A definite upload failure must allow a fresh turn")
    precondition(sender.record?.sendId == "failed-image" && sender.pendingSendJSON.contains("draft.txt"),
      "The failed draft stays available for explicit retry until the user submits a replacement")
    sender.changed = { if sender.record?.phase == "accepted", sender.canSend { completed.open() } }
    sender.submit(["id": "new-text", "text": "A fresh message", "attachments": []], choice: [:])
    try await completed.wait()
    precondition(sender.record?.sendId == "new-text" && sender.record?.phase == "accepted")
    precondition(network.sent.count == 1 && network.sent[0]["text"] == .string("A fresh message") && network.sent[0]["attachments"] == .array([]),
      "A new send must not replay the failed image or its message identity")
    sender.changed = nil
    try await store.put(record("s1", phase: "unknown")).value
    precondition(!sender.canSend, "An unknown delivery still prevents duplicate submissions")
    print("PASS: a failed attachment does not lock fresh sends; failed content remains retryable and unknown delivery stays fenced")
  }

  @MainActor static func pendingSends() async throws {
    let disk = Disk()
    let hydration = Gate()
    disk.hydration["pending-sends:u:w"] = hydration
    let invalid: OutboxValue = .array([
      .object(["session": .object(["id": .string("no-text")]), "send": .object(["id": .string("x"), "attachments": .array([]), "choice": .object([:])])]),
      .string("garbage"),
    ])
    let saved = [record("old", phase: "sending"), record("creating", phase: "creating"), record("failed", phase: "failed")]
    let invalidJSON = String(decoding: try JSONEncoder().encode(invalid), as: UTF8.self)
    let original = "[" + String(OutboxRecord.encode(saved).dropFirst().dropLast()) + "," + String(invalidJSON.dropFirst())
    disk.values["pending-sends:u:w"] = original
    let stores = OutboxStores(persistence: disk.persistence, awaitingConfirmation: { "send.reason.awaitingConfirmation" })
    let store = stores.store(user: "u", workspace: "w")!
    precondition(stores.store(user: "", workspace: "w") == nil, "an unscoped outbox has no durable store")
    var draft = record("new")
    disk.block = Gate()
    let put = store.put(draft)
    draft.send["text"] = .string("mutated outside store")
    precondition(store.snapshot.records.map(\.sessionId) == ["new"] && !store.snapshot.ready)
    precondition(store.snapshot.records[0].send["text"] == .string("hello"))
    await settle()
    precondition(disk.writes.isEmpty, "durable writes wait for hydration")
    hydration.open()
    await settle()
    precondition(store.snapshot.ready)
    precondition(phases(store) == ["unknown", "unknown", "failed", "waiting"], "\(phases(store))")
    precondition(store.snapshot.records[0].send["reason"] == .string("send.reason.awaitingConfirmation"))
    precondition(store.snapshot.records[2].send["reason"] == nil)
    precondition(disk.writes.count == 1 && !disk.writes[0].value.contains("mutated"))
    precondition(disk.values["pending-sends:u:w"] == original, "the merged write is not durable until it completes")
    disk.block?.open()
    disk.block = nil
    try await put.value
    let durable = disk.records("pending-sends:u:w")
    precondition(durable.count == 4 && durable.map(\.phase) == ["unknown", "unknown", "failed", "waiting"])
    precondition(durable[3].send["attachments"] == record("new").send["attachments"])
    print("PASS: pending sends publish before durable writes, merge hydration, and restore dispatch in flight as unknown")

    let writes = disk.writes.count
    disk.block = Gate()
    let first = store.put(record("new", phase: "sending"))
    let second = store.put(record("new", phase: "uploaded"))
    await settle()
    precondition(disk.writes.count == writes + 1, "a later write waits for the earlier one")
    disk.block?.open()
    disk.block = nil
    try await first.value
    try await second.value
    let last = disk.writes.suffix(2).map { write in
      (try? JSONDecoder().decode([OutboxRecord].self, from: Data(write.value.utf8)))?.last?.phase
    }
    precondition(last == ["sending", "uploaded"], "\(last)")
    precondition(stores.store(user: "other", workspace: "w") !== store && stores.store(user: "u", workspace: "w") === store)
    let failure = Gate()
    disk.block = failure
    let failedWrite = store.put(record("failed-write"))
    failure.open(.failure(OutboxError.invalidRecord))
    let failedResult = await failedWrite.result
    precondition(failedResult.isFailure)
    precondition(store.snapshot.records.contains { $0.sessionId == "failed-write" }, "a failed write keeps the published draft")
    disk.block = nil
    try await store.remove("failed-write").value
    precondition(!disk.records("pending-sends:u:w").contains { $0.sessionId == "failed-write" })
    disk.generation += 1
    let stale = await store.put(record("stale")).result
    precondition(stale.error == .scopeExpired && !store.snapshot.records.contains { $0.sessionId == "stale" })
    precondition(stores.store(user: "u", workspace: "w") !== store)
    print("PASS: pending sends serialize writes, isolate scopes, surface write failures and expire with the local generation")
  }

  @MainActor static func dispatch() async throws {
    var network = Network()
    var (dispatcher, store, disk) = await harness([record("s1", sendId: "D1")], network)
    precondition(network.ensured == ["s1"] && network.sent.count == 1 && network.sent[0]["id"] == .string("D1"))
    precondition(phases(store) == ["accepted"] && disk.records("pending-sends:u1:w").map(\.phase) == ["accepted"])
    precondition(network.sent[0]["queue"] == .bool(false) && network.sent[0]["machineId"] == .string("m1"))
    precondition(network.sent[0]["attachments"] == record("s1").send["attachments"])
    precondition(network.released == ["s1"], "an accepted send releases its reserve")
    print("PASS: a waiting send without a message page is ensured, then dispatched")

    network = Network()
    (dispatcher, store, _) = await harness([record("s1")], network, inputs: .init(userId: "u1", connected: true, foregroundSessionId: "s1"))
    precondition(network.ensured.isEmpty && phases(store) == ["waiting"])
    print("PASS: the foreground session is left to its page and does not consume a reserve slot")

    network = Network()
    (dispatcher, store, _) = await harness([record("s1", sendId: "D3")], network, inputs: .init(userId: "u1", connected: false))
    precondition(network.ensured.isEmpty && phases(store) == ["waiting"])
    dispatcher.update(store: store, inputs: .init(userId: "u1", connected: true))
    await settle()
    precondition(network.sent.count == 1 && phases(store) == ["accepted"])
    print("PASS: offline sends wait for a live connection, then dispatch")

    network = Network()
    (dispatcher, store, _) = await harness([record("s1", phase: "accepted", sendId: "D3")], network)
    precondition(network.released == ["s1"] && network.sent.isEmpty)
    dispatcher.schedule()
    await settle()
    precondition(network.released == ["s1"], "an unchanged accepted record releases once")
    try await store.put(record("s1", phase: "failed", sendId: "D3")).value
    await settle()
    precondition(network.released == ["s1", "s1"])
    try await store.put(record("s1", phase: "unknown", sendId: "D3")).value
    await settle()
    precondition(network.sent.isEmpty && phases(store) == ["unknown"], "unknown is never replayed")
    dispatcher.update(store: store, inputs: .init(userId: "u1", connected: true, latestUserMessages: ["s1": "D3"]))
    await settle()
    precondition(store.snapshot.records.isEmpty && network.released == ["s1", "s1", "s1"])
    print("PASS: accepted and failed records release reserves; unknown waits for catalog evidence")

    network = Network()
    let blocked = Gate()
    network.send = { _ in try await blocked.wait(); return #"{"state":"accepted"}"# }
    let nine = (0...OutboxDispatcher.maxSessionReserves).map { record("s\($0)", sendId: "0000000\($0)") }
    precondition(OutboxDispatcher.maxSessionReserves == 8)
    (dispatcher, store, _) = await harness(nine, network)
    try await waitUntil { network.ensured.count >= OutboxDispatcher.maxSessionReserves }
    precondition(network.ensured.count == 8 && !network.ensured.contains("s8"))
    precondition(store.snapshot.records.first { $0.sessionId == "s8" }?.phase == "waiting")
    blocked.open()
    try await waitUntil { phases(store).allSatisfy { $0 == "accepted" } }
    precondition(network.ensured.contains("s8") && phases(store).allSatisfy { $0 == "accepted" })
    print("PASS: the ninth background waiting send is not ensured until a reserve frees")

    network = Network()
    network.create = { payload in #"{"state":"created","session":"# + payload + "}" }
    (dispatcher, store, _) = await harness([record("s1", extra: ["creation": .string(#"{"id":"s1","title":"created"}"#)])], network)
    precondition(network.created.count == 1 && network.ensured == ["s1"] && phases(store) == ["accepted"])
    precondition(store.snapshot.records[0].send["creation"] == nil && store.snapshot.records[0].session["title"] == .string("created"))
    print("PASS: create then first turn still run after the session page is gone")

    network = Network()
    network.create = { _ in #"{"state":"rejected","reason":"free_session_limit_reached"}"# }
    (dispatcher, store, _) = await harness([record("s1", extra: ["creation": .string("{}")])], network)
    precondition(phases(store) == ["failed"] && store.snapshot.records[0].send["reason"] == .string("send.error.freeSessionLimit"))
    precondition(store.snapshot.records[0].send["creation"] == .string("{}") && network.ensured.isEmpty)
    precondition(network.alerts.map(\.0) == ["send.alert.title"] && network.alerts[0].1 == "send.error.freeSessionLimit")
    network = Network()
    network.create = { _ in throw OutboxError.invalidRecord }
    (dispatcher, store, _) = await harness([record("s1", extra: ["creation": .string("{}")])], network)
    precondition(phases(store) == ["unknown"] && network.alerts.isEmpty, "an ambiguous creation is never retried")
    dispatcher.update(store: store, inputs: .init(userId: "u1", connected: true, latestUserMessages: ["s1": ""]))
    await settle()
    precondition(network.created.count == 1 && network.ensured == ["s1"] && phases(store) == ["accepted"])
    print("PASS: quota rejection keeps the draft with its alert; an unknown creation resumes only once the session exists")

    // Transient readiness rejections retry automatically with bounded backoff without showing an error alert.
    network = Network()
    var transientAttempts = 0
    network.create = { payload in
      transientAttempts += 1
      if transientAttempts == 1 { return #"{"state":"rejected","reason":"machine_not_ready"}"# }
      if transientAttempts == 2 { return #"{"state":"rejected","reason":"connection_switched"}"# }
      return #"{"state":"created","session":"# + payload + "}"
    }
    (dispatcher, store, _) = await harness([record("s1", extra: ["creation": .string(#"{"id":"s1","title":"shared"}"#)])], network)
    try await waitUntil { phases(store) == ["accepted"] }
    precondition(network.created.count == 3 && network.sleeps == [500, 1_500] && network.alerts.isEmpty && network.ensured == ["s1"])
    precondition(store.snapshot.records[0].send["creation"] == nil)

    // Persistent transient readiness rejections exhaust the bounded budget and fail with a sync-retry message.
    network = Network()
    network.create = { _ in #"{"state":"rejected","reason":"metadata_not_ready"}"# }
    (dispatcher, store, _) = await harness([record("s1", extra: ["creation": .string(#"{"id":"s1","title":"shared"}"#)])], network)
    try await waitUntil { phases(store) == ["failed"] }
    precondition(network.created.count == 1 + OutboxDispatcher.maxCreationRetries && network.sleeps == OutboxDispatcher.creationRetryBackoffMs)
    precondition(store.snapshot.records[0].send["reason"] == .string("native.runtime.sessionNotSyncedRetry"))
    precondition(store.snapshot.records[0].send["creation"] == .string(#"{"id":"s1","title":"shared"}"#))
    precondition(network.alerts.map(\.0) == ["send.alert.title"] && network.alerts[0].1 == "native.runtime.sessionNotSyncedRetry")

    // A permanent reason-less rejection fails immediately without automatic retries.
    network = Network()
    network.create = { _ in #"{"state":"rejected"}"# }
    (dispatcher, store, _) = await harness([record("s1", extra: ["creation": .string(#"{"id":"s1","title":"shared"}"#)])], network)
    precondition(network.created.count == 1 && network.sleeps.isEmpty && phases(store) == ["failed"])
    precondition(store.snapshot.records[0].send["reason"] == .string("send.error.sessionNotCreated"))
    print("PASS: transient createSession readiness rejections retry with bounded backoff; permanent rejections fail immediately")

    network = Network()
    let ack = Gate()
    network.send = { _ in try await ack.wait(); return #"{"state":"accepted"}"# }
    var owned: OutboxDispatcher?
    let dropped = await harness([record("s1")], network)
    owned = dropped.0
    store = dropped.1
    precondition(owned != nil && network.sent.count == 1)
    owned = nil
    ack.open()
    await settle()
    precondition(phases(store) == ["accepted"])
    print("PASS: dropping the dispatcher does not cancel an in-flight send")

    network = Network()
    var ready = false
    network.ensure = { _ in if !ready { throw OutboxError.scopeExpired } }
    (dispatcher, store, _) = await harness([record("s1")], network)
    precondition(network.sent.isEmpty && phases(store) == ["failed"] && store.snapshot.records[0].send["text"] == .string("hello"))
    precondition(store.snapshot.records[0].send["reason"] == .string("native.runtime.sessionNotSyncedRetry"))
    precondition(network.released == ["s1"] && network.alerts.count == 1)
    ready = true
    try await store.put(store.snapshot.records[0].with(phase: "waiting")).value
    await settle()
    precondition(network.sent.count == 1 && phases(store) == ["accepted"])
    print("PASS: a preparation failure retains a retryable draft without dispatching or occupying an unknown slot")

    network = Network()
    (dispatcher, store, _) = await harness([record("s1", extra: ["guide": .bool(true)])], network)
    precondition(network.sent.count == 1 && network.sent[0]["guide"] == .bool(true) && network.sent[0]["queue"] == .bool(false))
    network = Network()
    var busy = record("s2")
    busy.session["status"] = .string("running")
    (dispatcher, store, _) = await harness([busy], network)
    precondition(network.sent[0]["queue"] == .bool(true) && network.sent[0]["guide"] == .bool(false))
    print("PASS: a guide keeps its intent and busy sessions queue when the dispatcher takes over")

    network = Network()
    var replies = [
      #"{"state":"not_sent","reason":"session_not_ready"}"#,
      #"{"state":"not_sent","reason":"metadata_not_ready"}"#,
      #"{"state":"not_sent","reason":"mention_expansion_failed"}"#,
    ]
    network.send = { _ in replies.removeFirst() }
    (dispatcher, store, _) = await harness([record("s1")], network)
    precondition(network.sent.count == 1 && phases(store) == ["waiting"] && network.alerts.isEmpty)
    dispatcher.update(store: store, inputs: .init(userId: "u1", connected: true, catalogRevision: 1))
    await settle()
    precondition(network.sent.count == 2 && phases(store) == ["waiting"] && network.alerts.isEmpty)
    dispatcher.update(store: store, inputs: .init(userId: "u1", connected: true, catalogRevision: 2))
    await settle()
    precondition(network.sent.count == 3 && phases(store) == ["failed"] && network.alerts.count == 1)
    precondition(store.snapshot.records[0].send["reason"] == .string("mention_expansion_failed"))
    network = Network()
    network.send = { _ in "not json" }
    (dispatcher, store, _) = await harness([record("s1")], network)
    precondition(phases(store) == ["unknown"] && network.alerts.isEmpty, "an unreadable ACK is ambiguous, not failed")
    print("PASS: session_not_ready waits again, definite rejections fail with an alert, ambiguous replies become unknown")
    _ = dispatcher
  }

  @MainActor static func page(_ entries: [[String: Any]] = [], live: Bool = true, running: Bool = false, steer: Bool = false,
                              behavior: String = "queue", serverCreated: Bool = false) -> OutboxDispatcher.Inputs {
    let context = OutboxForeground(
      live: live, serverCreated: serverCreated, steerable: steer, promptBusy: running, queuedMessageBehavior: behavior,
      transcript: SessionTranscriptFacts(entries: entries))
    return .init(userId: "u1", connected: true, context: context)
  }

  @MainActor static func foreground() async throws {
    var network = Network()
    let choice: OutboxValue = .object(["configOptionValues": .object(["permission_mode": .string("always-approve"), "fast": .bool(false)])])
    var (dispatcher, store, _) = await harness([record("s1", sendId: "F1", extra: ["choice": choice]), record("s2")], network,
                                               inputs: page(live: false), foreground: "s1")
    precondition(network.ensured.isEmpty && phases(store) == ["waiting", "waiting"])
    var settles = 0
    dispatcher.settled = { settles += 1 }
    dispatcher.update(store: store, inputs: page())
    await settle()
    precondition(settles == 1, "the page learns when its dispatch releases the session")
    precondition(network.ensured == ["s1"] && network.sent.count == 1 && network.sent[0]["id"] == .string("F1"))
    precondition(network.sent[0]["attachments"] == record("s1").send["attachments"] && network.sent[0]["queue"] == .bool(false))
    precondition(network.sent[0]["configOptionValues"] == choice.object?["configOptionValues"])
    precondition(phases(store).sorted() == ["accepted", "waiting"] && network.released.isEmpty, "the page leaves other sessions and reserves alone")
    print("PASS: the page dispatcher sends its own session once the transcript is live, with the same identity and choices")

    for state in ["not_sent", "unknown"] {
      network = Network()
      network.send = { _ in #"{"state":"\#(state)","reason":"session_not_ready"}"# }
      (dispatcher, store, _) = await harness([record("s1")], network, inputs: page(), foreground: "s1")
      precondition(phases(store) == [state == "not_sent" ? "failed" : "unknown"] && store.snapshot.records[0].send["text"] == .string("hello"))
      precondition(network.alerts.count == (state == "not_sent" ? 1 : 0))
      dispatcher.update(store: store, inputs: page([["id": "other", "role": "user"]]))
      await settle()
      precondition(network.sent.count == 1, "a definite or ambiguous result is never replayed automatically")
    }
    try await store.put(store.snapshot.records[0].with(phase: "failed")).value
    try await store.put(store.snapshot.records[0].with(phase: "waiting")).value
    await settle()
    precondition(network.sent.count == 2 && network.sent[1]["id"] == network.sent[0]["id"])
    print("PASS: page failures keep the draft, unknown results never replay, and an explicit retry reuses the identity")

    network = Network()
    network.create = { _ in #"{"state":"created","session":{"id":"s1","machineId":"m1"}}"# }
    (dispatcher, store, _) = await harness([record("s1", extra: ["creation": .string("{}")])], network,
                                           inputs: page(live: false), foreground: "s1")
    precondition(network.created.count == 1 && network.sent.isEmpty && phases(store) == ["waiting"])
    dispatcher.update(store: store, inputs: page())
    await settle()
    precondition(network.created.count == 1 && network.sent.count == 1 && phases(store) == ["accepted"])
    network = Network()
    (dispatcher, store, _) = await harness([record("s1", phase: "unknown", extra: ["creation": .string("{}")])], network,
                                           inputs: page(serverCreated: true), foreground: "s1")
    precondition(network.created.isEmpty && network.sent.count == 1 && phases(store) == ["accepted"])
    print("PASS: creation becomes one first turn after the destination is live; a server-created session resumes once")

    network = Network()
    (dispatcher, store, _) = await harness([record("s1", phase: "unknown", sendId: "D")], network,
                                           inputs: page([["id": "D", "role": "user"]]), foreground: "s1")
    precondition(phases(store) == ["unknown"])
    for entries: [[String: Any]] in [
      [["id": "D", "role": "user"], ["id": "x", "role": "assistant", "userTurnId": "other"]],
      [["id": "D", "role": "user"], ["id": "other", "role": "user"], ["id": "legacy", "role": "assistant"]],
    ] {
      dispatcher.update(store: store, inputs: page(entries))
      await settle()
      precondition(phases(store) == ["unknown"], "an unrelated reply cannot settle the send")
    }
    dispatcher.update(store: store, inputs: page([["id": "own", "role": "assistant", "userTurnId": "D"]]))
    await settle()
    precondition(store.snapshot.records.isEmpty && network.sent.isEmpty)
    network = Network()
    (dispatcher, store, _) = await harness([record("s1", sendId: "D")], network, inputs: page([["id": "D", "role": "user"]]), foreground: "s1")
    precondition(network.sent.isEmpty && phases(store) == ["waiting"], "a cached user row blocks a replay")
    print("PASS: only a causally matching reply settles a page send; a cached user row never confirms or replays it")

    let running: [[String: Any]] = [["id": "active", "role": "assistant", "finished": false]]
    for (steer, behavior, queue, guide) in [(true, "guide", false, true), (true, "queue", true, false), (false, "guide", true, false)] {
      network = Network()
      (dispatcher, store, _) = await harness([record("s1")], network,
                                             inputs: page(running, running: true, steer: steer, behavior: behavior), foreground: "s1")
      precondition(network.sent[0]["queue"] == .bool(queue) && network.sent[0]["guide"] == .bool(guide), "\(steer) \(behavior)")
      precondition(store.snapshot.records[0].send["guide"] == .bool(guide))
    }
    network = Network()
    (dispatcher, store, _) = await harness([record("s1", extra: ["guide": .bool(true)])], network, inputs: page(), foreground: "s1")
    precondition(network.sent[0]["guide"] == .bool(false) && network.sent[0]["queue"] == .bool(false), "guide needs steer capability")
    print("PASS: page routing guides only with steer capability and the guide preference, and queues behind a running reply")
    _ = dispatcher
  }

  @MainActor static func handoff() async throws {
    for creation in [false, true] {
      let network = Network()
      let ack = Gate()
      network.send = { _ in try await ack.wait(); return #"{"state":"accepted"}"# }
      network.create = { _ in try await ack.wait(); return #"{"state":"created","session":{"id":"s1","machineId":"m1"}}"# }
      let disk = Disk()
      let extra: [String: OutboxValue] = creation ? ["creation": .string("{}")] : [:]
      disk.values["pending-sends:u1:w"] = OutboxRecord.encode([record("s1", sendId: "H", extra: extra)])
      let stores = OutboxStores(persistence: disk.persistence, awaitingConfirmation: { "send.reason.awaitingConfirmation" })
      let store = stores.store(user: "u1", workspace: "w")!
      let inflight = OutboxInflight()
      let global = OutboxDispatcher(services: network.services, inflight: inflight, text: { $0 })
      var owned: OutboxDispatcher? = OutboxDispatcher(services: network.services, inflight: inflight, foreground: "s1", text: { $0 })
      stores.onChange = { [weak global, weak owned] _ in global?.schedule(); owned?.schedule() }
      global.update(store: store, inputs: .init(userId: "u1", connected: true, foregroundSessionId: "s1"))
      owned?.update(store: store, inputs: page(live: true))
      await settle()
      precondition(network.sent.count + network.created.count == 1, "the page dispatches its session once")
      global.update(store: store, inputs: .init(userId: "u1", connected: true, latestUserMessages: creation ? [:] : ["s1": ""]))
      owned?.update(store: nil, inputs: .init())
      owned = nil
      await settle()
      precondition(network.sent.count + network.created.count == 1, "leaving the page mid-send never redispatches the same id")
      ack.open()
      await settle()
      let ids = network.sent.compactMap { $0["id"]?.string }
      precondition(ids == ["H"] && network.created.count == (creation ? 1 : 0) && phases(store) == ["accepted"], "\(ids) \(phases(store))")
    }
    let network = Network()
    let ack = Gate()
    network.send = { _ in try await ack.wait(); return #"{"state":"accepted"}"# }
    let (global, store, _) = await harness([record("s1", sendId: "B")], network)
    let owned = OutboxDispatcher(services: network.services, inflight: global.inflight, foreground: "s1", text: { $0 })
    global.update(store: store, inputs: .init(userId: "u1", connected: true, foregroundSessionId: "s1"))
    owned.update(store: store, inputs: page(live: true))
    await settle()
    ack.open()
    await settle()
    precondition(network.sent.count == 1 && phases(store) == ["accepted"], "a page opened mid-send leaves the background write alone")
    try await pageWakesAfterBackgroundRelease()
    print("PASS: the page and background dispatchers hand a session over without dispatching the same id twice")
  }

  /// A page opened while the background dispatcher still holds its session must settle the record
  /// once that hold ends, even when nothing else on the page changes afterwards.
  @MainActor static func pageWakesAfterBackgroundRelease() async throws {
    let network = Network()
    let ack = Gate()
    network.send = { _ in try await ack.wait(); throw OutboxError.invalidRecord }
    let disk = Disk()
    disk.values["pending-sends:u1:w"] = OutboxRecord.encode([record("s1", sendId: "R")])
    let stores = OutboxStores(persistence: disk.persistence, awaitingConfirmation: { "send.reason.awaitingConfirmation" })
    let store = stores.store(user: "u1", workspace: "w")!
    let inflight = OutboxInflight()
    let global = OutboxDispatcher(services: network.services, inflight: inflight, text: { $0 })
    let owned = OutboxDispatcher(services: network.services, inflight: inflight, foreground: "s1", text: { $0 })
    stores.onChange = { [weak global, weak owned] _ in global?.schedule(); owned?.schedule() }
    global.update(store: store, inputs: .init(userId: "u1", connected: true, latestUserMessages: ["s1": ""]))
    await settle()
    precondition(network.sent.count == 1 && phases(store) == ["sending"], "the background dispatcher sends first")
    // The reply is already on the page; the background result's write is still in flight when the page runs.
    let entries: [[String: Any]] = [["id": "R", "role": "user"], ["id": "a1", "role": "assistant", "userTurnId": "R", "finished": true]]
    global.update(store: store, inputs: .init(userId: "u1", connected: true, foregroundSessionId: "s1", latestUserMessages: ["s1": ""]))
    owned.update(store: store, inputs: page(entries))
    let write = Gate()
    disk.block = write
    ack.open()
    await settle()
    precondition(phases(store) == ["unknown"] && inflight.contains("s1"), "the ambiguous result is published while its write is pending")
    write.open()
    await settle()
    precondition(phases(store).isEmpty && network.sent.count == 1,
      "the page clears a replied turn once the background hold ends instead of staying on confirming: \(phases(store))")
    stores.onChange = nil
  }
}

extension Result {
  var isFailure: Bool {
    if case .failure = self { return true }
    return false
  }

}

extension Result where Failure == Error {
  var error: OutboxError? {
    if case .failure(let error) = self { return error as? OutboxError }
    return nil
  }
}
