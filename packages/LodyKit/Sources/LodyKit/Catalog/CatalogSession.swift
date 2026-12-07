import Foundation
import LodyCore
#if canImport(UIKit)
import UIKit
#endif

@MainActor
final class CatalogSession {
  static let shared = CatalogSession()
  nonisolated static let published = CatalogPublished()

  private final class Watch {
    let owner: String
    let key: String
    let workspaceId: String
    let generation: Int
    var received = false
    var saveErrorShown = false
    var state = "syncing"
    var machines = 0
    var syncedAt: Int?
    var decodeSeq = 0

    init(owner: String, key: String, workspaceId: String, generation: Int) {
      self.owner = owner
      self.key = key
      self.workspaceId = workspaceId
      self.generation = generation
    }
  }

  private struct Trigger: Equatable {
    let userId: String
    let key: String
    let refresh: Int
    let localReady: Bool
    let mode: WorkspaceContentMode
  }

  private struct PendingPersist {
    let key: String
    let value: String
    let generation: Int
    let owner: String
  }

  private weak var runtime: DataRuntime?
  private var observer: NSObjectProtocol?
  private var modeObserver: NSObjectProtocol?
  private var lifecycleObservers: [NSObjectProtocol] = []
  private var choice = (user: "", workspace: "")
  private var trigger: Trigger?
  private var refreshes = 0
  private var owners = 0
  private var watch: Watch?
  private var snapshot = CatalogSnapshot()
  private var raw = "null"
  private var latestUserMessages: [String: String] = [:]
  private static let decodeQueue = DispatchQueue(label: "ai.lody.mobile.catalog-decode", qos: .userInitiated)
  private var pendingPersist: PendingPersist?
  private var persistTask: Task<Void, Never>?

  func attach(_ runtime: DataRuntime) {
    if self.runtime !== runtime {
      self.runtime?.onCatalogUpdate = nil
      self.runtime?.onMachinePresence = nil
      self.runtime = runtime
      runtime.onCatalogUpdate = { [weak self] owner, state, catalog in
        self?.receive(owner: owner, state: state, catalog: catalog)
      }
      runtime.onMachinePresence = { [weak self] owner, presence in
        self?.receive(owner: owner, presence: presence)
      }
      trigger = nil
    }
    if observer == nil {
      observer = NotificationCenter.default.addObserver(forName: .lodyAuthDidChange, object: nil, queue: nil) { _ in
        MainActor.assumeIsolated { CatalogSession.shared.reconcile() }
      }
    }
    if modeObserver == nil {
      modeObserver = NotificationCenter.default.addObserver(forName: .lodyWorkspaceEncryptionObserved, object: nil, queue: .main) { _ in
        MainActor.assumeIsolated { CatalogSession.shared.reconcile() }
      }
    }
    #if canImport(UIKit)
    if lifecycleObservers.isEmpty {
      lifecycleObservers = [UIApplication.willResignActiveNotification, UIApplication.didEnterBackgroundNotification].map { name in
        NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
          MainActor.assumeIsolated { CatalogSession.shared.flushPendingPersist() }
        }
      }
    }
    #endif
    reconcile()
  }

  func selectWorkspace(_ id: String) {
    guard let account = AuthSession.shared.catalogScope.account else { return }
    if let selected = account.workspaces.first(where: { $0.id == id }), selected.resolvedMode != .plaintext {
      let key = selected.resolvedMode == .e2ee ? "workspace.e2ee.unsupported" : "workspace.mode.unknown"
      if selected.resolvedMode == .e2ee { toast(key) }
      if selected.resolvedMode == .unknown { Task { await AuthSession.shared.refreshWorkspaceModes() } }
    }
    choice = (account.user.id, id)
    let key = "workspace:\(account.user.id)"
    let generation = LocalStore.shared.generation
    let value = (try? JSONSerialization.data(withJSONObject: id, options: [.fragmentsAllowed, .withoutEscapingSlashes]))
      .map { String(decoding: $0, as: UTF8.self) } ?? "\"\""
    LocalStore.queue.async {
      do { try LocalStore.shared.write(key, value, generation: generation) } catch {
        DispatchQueue.main.async {
          MainActor.assumeIsolated { CatalogSession.shared.toast("catalog.toast.workspaceSaveFailed") }
        }
      }
    }
    reconcile()
  }

  func refresh() {
    refreshes += 1
    reconcile()
  }

  private func reconcile() {
    guard let runtime else { return }
    let scope = AuthSession.shared.catalogScope
    let account = scope.account
    let userId = account?.user.id ?? ""
    let workspaceId = !userId.isEmpty && choice.user == userId ? choice.workspace : scope.initialWorkspace
    let selected = account?.workspaces.first { $0.id == workspaceId } ?? account?.workspaces.first
    let key = selected.map { "catalog:\(userId):\($0.id)" } ?? ""
    let next = Trigger(userId: userId, key: key, refresh: refreshes, localReady: scope.localReady, mode: selected?.resolvedMode ?? .unknown)
    guard trigger != next else { return }
    trigger = next
    let previous = watch
    watch = nil
    persistTask?.cancel()
    persistTask = nil
    pendingPersist = nil
    if let previous { runtime.stop(owner: previous.owner) }
    snapshot.userId = userId
    snapshot.workspaceId = selected?.id ?? ""
    snapshot.presence = CatalogPresence(workspaceId: selected?.id ?? "")
    guard let account, let selected else {
      setCatalog("null", sessions: [:])
      snapshot.key = ""
      snapshot.loading = false
      snapshot.connected = false
      snapshot.syncedAt = nil
      if scope.localReady { snapshot.connection = CatalogConnection(state: "offline", machines: 0) }
      publish()
      return
    }
    guard selected.resolvedMode == .plaintext else {
      setCatalog("null", sessions: [:])
      snapshot.key = key
      snapshot.loading = false
      snapshot.connected = false
      snapshot.syncedAt = nil
      snapshot.connection = CatalogConnection(state: "offline", machines: 0)
      publish()
      return
    }
    owners += 1
    let watch = Watch(owner: "catalog-\(owners)", key: key, workspaceId: selected.id, generation: LocalStore.shared.generation)
    self.watch = watch
    let seed = selected.id == scope.initialWorkspace ? SavedCatalogDigest.decode(scope.initialCatalog) : nil
    watch.syncedAt = seed?.syncedAt
    watch.machines = seed?.catalog.machineIds.count ?? 0
    runtime.knownRepos = seed?.catalog.repos ?? [:]
    if snapshot.key != key {
      setCatalog(seed == nil ? "null" : scope.initialCatalog ?? "null", sessions: seed?.catalog.latestUserMessages ?? [:])
      snapshot.syncedAt = watch.syncedAt
    }
    snapshot.key = key
    snapshot.loading = true
    snapshot.connected = true
    snapshot.connection = CatalogConnection(state: watch.state, machines: watch.machines, syncedAt: watch.syncedAt)
    publish()
    readLocal(key: key, owner: watch.owner)
    runtime.start(workspace: selected.id,
                  owner: watch.owner, userId: account.user.id)
  }

  private func readLocal(key: String, owner: String) {
    LocalStore.queue.async {
      let raw = (try? LocalStore.shared.read(key)) ?? nil
      let saved = SavedCatalogDigest.decode(raw)
      DispatchQueue.main.async {
        MainActor.assumeIsolated { CatalogSession.shared.restore(owner: owner, raw: raw, saved: saved) }
      }
    }
  }

  private func restore(owner: String, raw: String?, saved: SavedCatalogDigest?) {
    guard let watch, watch.owner == owner, !watch.received, let raw, let saved else { return }
    runtime?.knownRepos = saved.catalog.repos
    watch.syncedAt = saved.syncedAt
    watch.machines = saved.catalog.machineIds.count
    let newer = saved.syncedAt.map { (snapshot.syncedAt ?? 0) > $0 } ?? false
    if snapshot.key != watch.key || !newer {
      setCatalog(raw, sessions: saved.catalog.latestUserMessages)
      snapshot.syncedAt = saved.syncedAt
      snapshot.loading = watch.state == "syncing"
      snapshot.connected = watch.state != "offline"
    }
    snapshot.connection = CatalogConnection(state: watch.state, machines: watch.machines, syncedAt: watch.syncedAt)
    publish()
  }

  private func receive(owner: String, state phase: String, catalog: String?) {
    guard let watch, watch.owner == owner else { return }
    if let catalog {
      watch.decodeSeq += 1
      let seq = watch.decodeSeq
      let syncedAt = Int(Date().timeIntervalSince1970 * 1000)
      let saved = #"{"catalog":"# + catalog + #","syncedAt":\#(syncedAt)}"#
      // Decode multi-MB catalog payloads off the main actor and pre-seed SessionPublished
      // so neither CatalogDigest nor SessionCatalog blocks UI/outbox main-thread work.
      Self.decodeQueue.async {
        let digest = CatalogDigest.decode(catalog)
        let decoded = digest == nil ? nil : SessionCatalog.decode(saved: Data(saved.utf8))
        DispatchQueue.main.async {
          MainActor.assumeIsolated {
            CatalogSession.shared.finishReceive(
              owner: owner, seq: seq, phase: phase, syncedAt: syncedAt,
              saved: saved, digest: digest, decoded: decoded
            )
          }
        }
      }
      return
    }
    applyPhase(phase, watch: watch)
  }

  private func finishReceive(
    owner: String,
    seq: Int,
    phase: String,
    syncedAt: Int,
    saved: String,
    digest: CatalogDigest?,
    decoded: SessionCatalog?
  ) {
    guard let watch, watch.owner == owner, watch.decodeSeq == seq else { return }
    var phase = phase
    if let digest {
      runtime?.knownRepos = digest.repos
      watch.received = true
      watch.syncedAt = syncedAt
      watch.machines = digest.machineIds.count
      setCatalog(saved, sessions: digest.latestUserMessages)
      if let decoded {
        SessionPublished.seed(
          userId: snapshot.userId, workspaceId: watch.workspaceId,
          revision: snapshot.catalogRevision, catalog: decoded
        )
      }
      persist(saved, watch: watch)
    } else {
      phase = "failed"
    }
    applyPhase(phase, watch: watch)
  }

  private func applyPhase(_ phase: String, watch: Watch) {
    if ["starting", "failed", "stopped", "background"].contains(phase) {
      snapshot.presence = CatalogPresence(workspaceId: watch.workspaceId)
    }
    let loading = ["starting", "syncing", "background"].contains(phase)
    let connected = !["offline", "failed", "stopped"].contains(phase)
    if !connected { watch.state = "offline" }
    else if loading { watch.state = "syncing" }
    else { watch.state = "live" }
    snapshot.loading = loading
    snapshot.connected = connected
    snapshot.syncedAt = watch.syncedAt ?? snapshot.syncedAt
    snapshot.connection = CatalogConnection(state: watch.state, machines: watch.machines, syncedAt: watch.syncedAt)
    publish()
  }

  private func receive(owner: String, presence: RuntimeContract.MachinePresence?) {
    guard let watch, watch.owner == owner else { return }
    snapshot.presence = CatalogPresence(workspaceId: watch.workspaceId, presence: presence ?? CatalogPresence.unknown)
    publish()
  }

  private func persist(_ value: String, watch: Watch) {
    // Coalesce bursty catalog updates so multi-MB SQLite writes do not serialize behind urgent outbox writes.
    pendingPersist = PendingPersist(key: watch.key, value: value, generation: watch.generation, owner: watch.owner)
    persistTask?.cancel()
    persistTask = Task { @MainActor [weak self] in
      do {
        try await Task.sleep(nanoseconds: 500_000_000)
      } catch {
        return
      }
      self?.flushPendingPersist()
    }
  }

  func flushPendingPersist() {
    persistTask?.cancel()
    persistTask = nil
    guard let pending = pendingPersist else { return }
    pendingPersist = nil
    LocalStore.queue.async {
      do { try LocalStore.shared.write(pending.key, pending.value, generation: pending.generation) } catch {
        DispatchQueue.main.async {
          MainActor.assumeIsolated { CatalogSession.shared.saveFailed(owner: pending.owner) }
        }
      }
    }
  }

  private func saveFailed(owner: String) {
    guard let watch, watch.owner == owner, !watch.saveErrorShown else { return }
    watch.saveErrorShown = true
    toast("catalog.toast.localSaveFailed")
  }

  private func toast(_ key: String) {
    LodyToastOverlay.shared.show(message: String(localized: String.LocalizationValue(key), bundle: .lody), kind: .error)
  }

  private func setCatalog(_ value: String, sessions: [String: String]) {
    raw = value
    latestUserMessages = sessions
    snapshot.catalogRevision += 1
  }

  func outboxChanged() {
    publish()
  }

  private func publish() {
    let outbox = OutboxSession.shared
    snapshot.pendingSessions = WorkspaceModePins.shared.mode(snapshot.workspaceId) == .plaintext ? outbox.pendingSessions(user: snapshot.userId, workspace: snapshot.workspaceId, excluding: latestUserMessages) : []
    guard Self.published.set(snapshot.json, catalog: raw) else { return }
    NotificationCenter.default.post(name: .lodyCatalogDidChange, object: nil)
    outbox.catalogChanged(snapshot, latestUserMessages: latestUserMessages)
  }
}

extension Notification.Name {
  static let lodyCatalogDidChange = Notification.Name("LodyCatalogDidChange")
}
