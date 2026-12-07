import Foundation
import LodyDesignSystem
import UIKit

@MainActor
final class SessionQueueEditState {
  struct OptimisticRemoval {
    let cid: String
    let id: String
    var confirmed: Bool
  }

  var editingItem: ChatQueuedDraft?
  var leaseTask: Task<Void, Never>?
  var busy = false
  var lastLockedAt: Date = .distantPast
  var optimisticRemovals: [String: OptimisticRemoval] = [:]
  var pendingRemovalQueue: [ChatQueuedDraft] = []
  var removalWorker: Task<Void, Never>?

  var suppressedKeys: Set<String> {
    var keys = Set<String>()
    for entry in optimisticRemovals.values {
      keys.insert(entry.cid)
      keys.insert(entry.id)
    }
    return keys
  }

  func isRemoved(cid: String, id: String) -> Bool {
    optimisticRemovals[cid] != nil || optimisticRemovals.values.contains { $0.id == id }
  }
}

extension SessionController {
  private static let queueEditLeaseInterval: Duration = .seconds(60)

  func handleQueueAction(_ action: ChatQueueAction) {
    switch action {
    case .steer(let draft):
      if queueEditState.removalWorker != nil {
        Task { @MainActor [weak self] in
          guard let self else { return }
          await self.waitForPendingQueueRemovals()
          self.controlTurn("steer", messageId: draft.id)
        }
      } else {
        controlTurn("steer", messageId: draft.id)
      }
    case .send(let draft):
      sendQueuedItemNow(draft)
    case .edit(let draft):
      startQueueEdit(draft)
    case .details(let draft):
      presentQueueDetails(draft)
    case .moveToTop(let draft):
      reorderQueuedItem(draft, to: .top)
    case .moveUp(let draft):
      reorderQueuedItem(draft, to: .up)
    case .moveDown(let draft):
      reorderQueuedItem(draft, to: .down)
    case .remove(let draft):
      removeQueuedItem(draft)
    case .focusEdit:
      chat.composer.focusComposer()
    }
  }

  private enum QueueMoveDirection { case top, up, down }

  private func authoritativeQueuedItems() -> [QueuedMessageItem] {
    feed?.state.queuedMessages ?? []
  }

  private func currentQueuedItems() -> [QueuedMessageItem] {
    authoritativeQueuedItems().filter { !queueEditState.isRemoved(cid: $0.cid, id: $0.id) }
  }

  private func waitForPendingQueueRemovals() async {
    while let worker = queueEditState.removalWorker {
      await worker.value
    }
  }

  func reconcileOptimisticQueueRemovals(with items: [QueuedMessageItem]) {
    guard !queueEditState.optimisticRemovals.isEmpty else { return }
    let presentCIDs = Set(items.map(\.cid))
    let presentIDs = Set(items.map(\.id))
    let before = queueEditState.optimisticRemovals.count
    queueEditState.optimisticRemovals = queueEditState.optimisticRemovals.filter { _, entry in
      !entry.confirmed || presentCIDs.contains(entry.cid) || presentIDs.contains(entry.id)
    }
    if queueEditState.optimisticRemovals.count != before {
      chat.setSuppressedQueueKeys(queueEditState.suppressedKeys)
    }
  }

  private func presentQueueDetails(_ draft: ChatQueuedDraft) {
    guard presentedViewController == nil else { return }
    let senderName: String?
    if let uid = draft.userId, let member = chat.members[uid], !member.name.isEmpty {
      senderName = member.name
    } else if let name = draft.userName, !name.isEmpty {
      senderName = name
    } else if draft.userId == source.state.userId {
      senderName = chat.members[source.state.userId]?.name
    } else {
      senderName = nil
    }
    let described = composerModel.describeQueuedRunConfig(draft.runConfig)
    let editDisabled = queueEditState.editingItem != nil || queueEditState.busy || draft.isEditing
      || activeSession?.archived == true || feed?.state.controlReady != true
    let controller = ChatQueueDetailsController(
      draft: draft,
      senderName: senderName,
      runConfig: described,
      editDisabled: editDisabled
    ) { [weak self] in
      self?.startQueueEdit(draft)
    }
    present(controller, animated: UIView.areAnimationsEnabled)
  }

  private func reorderQueuedItem(_ draft: ChatQueuedDraft, to direction: QueueMoveDirection) {
    guard !queueEditState.busy, queueEditState.editingItem == nil else { return }
    let items = currentQueuedItems()
    guard let fromIndex = items.firstIndex(where: { $0.cid == draft.cid || $0.id == draft.id }) else { return }
    let toIndex: Int
    switch direction {
    case .top: toIndex = 0
    case .up: toIndex = max(0, fromIndex - 1)
    case .down: toIndex = min(items.count - 1, fromIndex + 1)
    }
    guard toIndex != fromIndex else { return }
    var reordered = items
    let moved = reordered.remove(at: fromIndex)
    reordered.insert(moved, at: toIndex)
    let orderedIds = reordered.map(\.cid)
    queueEditState.busy = true
    renderComposer()
    let payload = Self.json([
      "action": "reorder",
      "sessionId": sessionId,
      "orderedIds": orderedIds,
    ])
    Task { @MainActor [weak self] in
      guard let self else { return }
      defer {
        self.queueEditState.busy = false
        self.renderComposer()
      }
      await self.waitForPendingQueueRemovals()
      do {
        let raw = try await self.environment.manageQueue(payload)
        let state = Self.queueResultState(raw)
        if state != "ok" {
          LodyToastOverlay.shared.show(message: String(localized: "native.chat.queue.reorderFailed", bundle: .lody), kind: .error)
        }
      } catch {
        LodyToastOverlay.shared.show(message: String(localized: "native.chat.queue.reorderFailed", bundle: .lody), kind: .error)
      }
    }
  }

  private func removeQueuedItem(_ draft: ChatQueuedDraft) {
    guard !queueEditState.busy else { return }
    if let editing = queueEditState.editingItem, editing.cid == draft.cid || editing.id == draft.id {
      return
    }
    guard !queueEditState.isRemoved(cid: draft.cid, id: draft.id) else { return }
    ChatSendHandoff.cancel(id: draft.id)
    queueEditState.optimisticRemovals[draft.cid] = .init(cid: draft.cid, id: draft.id, confirmed: false)
    queueEditState.pendingRemovalQueue.append(draft)
    chat.setSuppressedQueueKeys(queueEditState.suppressedKeys)
    startQueueRemovalWorkerIfNeeded()
  }

  private func startQueueRemovalWorkerIfNeeded() {
    guard queueEditState.removalWorker == nil else { return }
    queueEditState.removalWorker = Task { @MainActor [weak self] in
      defer { self?.queueEditState.removalWorker = nil }
      while let self, !self.queueEditState.pendingRemovalQueue.isEmpty {
        let draft = self.queueEditState.pendingRemovalQueue.removeFirst()
        let payload = Self.json([
          "action": "remove",
          "sessionId": self.sessionId,
          "itemId": draft.cid,
        ])
        do {
          let raw = try await self.environment.manageQueue(payload)
          let state = Self.queueResultState(raw)
          if state == "ok" || state == "gone" {
            self.sender?.discardMatching(draft.id)
            let stillInFeed = self.authoritativeQueuedItems().contains { $0.cid == draft.cid || $0.id == draft.id }
            if stillInFeed {
              self.queueEditState.optimisticRemovals[draft.cid]?.confirmed = true
            } else {
              self.queueEditState.optimisticRemovals.removeValue(forKey: draft.cid)
              self.chat.setSuppressedQueueKeys(self.queueEditState.suppressedKeys)
            }
          } else {
            self.rollbackOptimisticQueueRemoval(draft)
          }
        } catch {
          self.rollbackOptimisticQueueRemoval(draft)
        }
      }
    }
  }

  private func rollbackOptimisticQueueRemoval(_ draft: ChatQueuedDraft) {
    queueEditState.optimisticRemovals.removeValue(forKey: draft.cid)
    chat.setSuppressedQueueKeys(queueEditState.suppressedKeys)
    LodyToastOverlay.shared.show(message: String(localized: "native.chat.queue.removeFailed", bundle: .lody), kind: .error)
  }

  private func sendQueuedItemNow(_ draft: ChatQueuedDraft) {
    guard !queueEditState.busy, let session = activeSession else { return }
    queueEditState.busy = true
    renderComposer()
    var body: [String: Any] = [
      "action": "send",
      "sessionId": sessionId,
      "machineId": session.machineId,
      "itemId": draft.cid,
      "userId": source.state.userId,
    ]
    let name = chat.members[source.state.userId]?.name ?? ""
    if !name.isEmpty { body["userName"] = name }
    let payload = Self.json(body)
    Task { @MainActor [weak self] in
      guard let self else { return }
      defer {
        self.queueEditState.busy = false
        self.renderComposer()
      }
      await self.waitForPendingQueueRemovals()
      do {
        let raw = try await self.environment.manageQueue(payload)
        let state = Self.queueResultState(raw)
        if state == "ok" {
          self.sender?.discardMatching(draft.id)
        } else if state == "gone" {
          self.sender?.discardMatching(draft.id)
          LodyToastOverlay.shared.show(message: String(localized: "native.chat.queue.editTargetGone", bundle: .lody), kind: .neutral)
        } else {
          LodyToastOverlay.shared.show(message: String(localized: "native.chat.composer.controlError", bundle: .lody), kind: .error)
        }
      } catch {
        LodyToastOverlay.shared.show(message: String(localized: "native.chat.composer.controlError", bundle: .lody), kind: .error)
      }
    }
  }

  private func startQueueEdit(_ draft: ChatQueuedDraft) {
    guard queueEditState.editingItem == nil, !queueEditState.busy else { return }
    let items = currentQueuedItems()
    let position = (items.firstIndex(where: { $0.cid == draft.cid || $0.id == draft.id }) ?? 0) + 1
    queueEditState.busy = true
    renderComposer()
    let payload = Self.json([
      "action": "lock",
      "sessionId": sessionId,
      "itemId": draft.cid,
    ])
    Task { @MainActor [weak self] in
      guard let self else { return }
      defer {
        self.queueEditState.busy = false
        self.renderComposer()
      }
      await self.waitForPendingQueueRemovals()
      do {
        let raw = try await self.environment.manageQueue(payload)
        let state = Self.queueResultState(raw)
        if state == "gone" {
          LodyToastOverlay.shared.show(message: String(localized: "native.chat.queue.editTargetGone", bundle: .lody), kind: .neutral)
          return
        }
        guard state == "ok" else {
          LodyToastOverlay.shared.show(message: String(localized: "native.chat.queue.editFailed", bundle: .lody), kind: .error)
          return
        }
        self.queueEditState.editingItem = draft
        self.queueEditState.lastLockedAt = Date()
        self.composerModel.beginQueueEdit(runConfig: draft.runConfig)
        self.chat.composer.beginQueueEdit(draft, position: position)
        self.updateQueueEditLeaseRenewal()
      } catch {
        LodyToastOverlay.shared.show(message: String(localized: "native.chat.queue.editFailed", bundle: .lody), kind: .error)
      }
    }
  }

  func cancelQueueEdit(cid: String) {
    guard queueEditState.editingItem != nil else { return }
    stopQueueEditLeaseRenewal()
    queueEditState.editingItem = nil
    composerModel.endQueueEdit()
    let payload = Self.json([
      "action": "unlock",
      "sessionId": sessionId,
      "itemId": cid,
    ])
    Task { @MainActor [weak self] in
      guard let self else { return }
      await self.waitForPendingQueueRemovals()
      _ = try? await self.environment.manageQueue(payload)
    }
  }

  func saveQueueEdit(_ rawPayload: [String: Any]) {
    guard let editing = queueEditState.editingItem, !queueEditState.busy else { return }
    let text = rawPayload["text"] as? String ?? ""
    let retainedIds = rawPayload["retainedIds"] as? [String] ?? []
    let addedAttachments = rawPayload["attachments"] as? [[String: Any]] ?? []
    let rawQuotes = rawPayload["quotes"] as? [[String: Any]] ?? []

    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty && retainedIds.isEmpty && addedAttachments.isEmpty && rawQuotes.isEmpty {
      LodyToastOverlay.shared.show(message: String(localized: "native.chat.queue.editEmpty", bundle: .lody), kind: .error)
      return
    }

    let originalText = editing.editText.trimmingCharacters(in: .whitespacesAndNewlines)
    let originalRetainedIds = editing.keptAttachments.map(\.editId)
    let originalQuotes = editing.quotes.map { ["id": $0.id, "text": $0.text, "comment": $0.comment ?? ""] }
    let currentQuotes = rawQuotes.map { [
      "id": $0["id"] as? String ?? "",
      "text": $0["text"] as? String ?? "",
      "comment": $0["comment"] as? String ?? "",
    ] }
    let configChanged = composerModel.queueEditConfigChanged
    let contentUnchanged =
      trimmed == originalText &&
      retainedIds == originalRetainedIds &&
      addedAttachments.isEmpty &&
      currentQuotes == originalQuotes

    if !configChanged && contentUnchanged {
      chat.composer.finishQueueEdit(restore: true)
      cancelQueueEdit(cid: editing.cid)
      return
    }

    queueEditState.busy = true
    chat.composer.setQueueEditSaving(true)

    var body: [String: Any] = [
      "action": "save",
      "sessionId": sessionId,
      "itemId": editing.cid,
      "userId": source.state.userId,
      "text": text,
      "retainedIds": retainedIds,
      "configChanged": configChanged,
    ]
    let userName = chat.members[source.state.userId]?.name ?? ""
    if !userName.isEmpty { body["userName"] = userName }
    if !addedAttachments.isEmpty { body["attachments"] = addedAttachments }
    if !rawQuotes.isEmpty { body["quotes"] = rawQuotes }
    if configChanged {
      for (key, value) in composerModel.queueEditRunConfigPayload() {
        body[key] = value
      }
    }
    let payload = Self.json(body)
    Task { @MainActor [weak self] in
      guard let self else { return }
      defer {
        self.queueEditState.busy = false
        self.chat.composer.setQueueEditSaving(false)
        self.renderComposer()
      }
      await self.waitForPendingQueueRemovals()
      do {
        let raw = try await self.environment.manageQueue(payload)
        let state = Self.queueResultState(raw)
        if state == "ok" {
          self.stopQueueEditLeaseRenewal()
          self.queueEditState.editingItem = nil
          self.composerModel.endQueueEdit()
          self.chat.composer.finishQueueEdit(restore: true)
        } else if state == "gone" {
          self.stopQueueEditLeaseRenewal()
          self.queueEditState.editingItem = nil
          self.composerModel.endQueueEdit()
          self.chat.composer.finishQueueEdit(restore: false)
          LodyToastOverlay.shared.show(
            message: String(localized: "native.chat.queue.editTargetGoneDraft", bundle: .lody),
            kind: .neutral
          )
        } else {
          LodyToastOverlay.shared.show(
            message: String(localized: "native.chat.queue.editFailed", bundle: .lody),
            kind: .error
          )
        }
      } catch {
        LodyToastOverlay.shared.show(
          message: String(localized: "native.chat.queue.editFailed", bundle: .lody),
          kind: .error
        )
      }
    }
  }

  func reconcileQueueEdit(ready: Bool, items: [QueuedMessageItem]) {
    guard ready, let editing = queueEditState.editingItem, !queueEditState.busy else { return }
    let stillPresent = items.contains { $0.cid == editing.cid || $0.id == editing.id }
    if !stillPresent {
      stopQueueEditLeaseRenewal()
      queueEditState.editingItem = nil
      composerModel.endQueueEdit()
      chat.composer.finishQueueEdit(restore: false)
      LodyToastOverlay.shared.show(
        message: String(localized: "native.chat.queue.editTargetGoneDraft", bundle: .lody),
        kind: .neutral
      )
    }
  }

  func updateQueueEditLeaseRenewal() {
    guard let editing = queueEditState.editingItem,
          isQueueEditVisible,
          UIApplication.shared.applicationState != .background else {
      stopQueueEditLeaseRenewal()
      return
    }
    guard queueEditState.leaseTask == nil else { return }
    let cid = editing.cid
    queueEditState.leaseTask = Task { @MainActor [weak self] in
      while !Task.isCancelled {
        guard let self else { return }
        let elapsed = Date().timeIntervalSince(self.queueEditState.lastLockedAt)
        if elapsed < 59 {
          let remaining = max(1, Int(ceil(60 - elapsed)))
          do { try await Task.sleep(for: .seconds(remaining)) } catch { return }
        }
        guard !Task.isCancelled,
              self.queueEditState.editingItem?.cid == cid,
              self.isQueueEditVisible,
              UIApplication.shared.applicationState != .background else { return }
        if !self.queueEditState.busy && self.queueEditState.removalWorker == nil {
          let payload = Self.json([
            "action": "lock",
            "sessionId": self.sessionId,
            "itemId": cid,
          ])
          self.queueEditState.lastLockedAt = Date()
          _ = try? await self.environment.manageQueue(payload)
        }
        do { try await Task.sleep(for: Self.queueEditLeaseInterval) } catch { return }
      }
    }
  }

  func stopQueueEditLeaseRenewal() {
    queueEditState.leaseTask?.cancel()
    queueEditState.leaseTask = nil
  }

  private static func queueResultState(_ raw: String) -> String {
    (try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any])?["state"] as? String ?? "unknown"
  }
}
