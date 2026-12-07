import LodyCore
import Foundation

extension DataRuntime {
  func confirmSessionCreation(_ payload: String, sink: ReplySink) {
    guard inWorkspace(payload, sink: sink) else { return }
    callJSON(RuntimeContract.Calls.ConfirmSessionCreation.self, payload: payload, sink: sink)
  }
  func confirmSessionTurn(_ payload: String, sink: ReplySink) {
    guard workspace != nil else { fail(sink, "not_ready", "Session unavailable"); return }
    callJSON(RuntimeContract.Calls.ConfirmSessionTurn.self, payload: payload, sink: sink)
  }

  /// The current workspace's plan for a typed call that the free-plan quota gates (a Tab);
  /// nil when unavailable, which fails open like the other writes.
  func billingEntitlement() async -> RuntimeContract.BillingEntitlement? {
    guard let workspace else { return nil }
    guard let value = await billing.entitlement(workspace: workspace, user: userId),
          let tier = (value["effectivePlanTier"] as? String).flatMap(RuntimeContract.BillingEntitlementEffectivePlanTier.init(rawValue:)),
          let pending = value["checkoutPending"] as? Bool else { return nil }
    return .init(effectivePlanTier: tier, checkoutPending: pending)
  }
  func releaseReserve(_ id: String) {
    reservedSessions.removeAll { $0 == id }
    dispatch(RuntimeContract.Calls.ReleaseReserve.self, .init(sessionId: id))
  }
  func createSession(_ payload: String, sink: ReplySink) {
    guard let workspace else {
      sink.resolve(#"{"state":"rejected","reason":"metadata_not_ready"}"#); return
    }
    let user = userId, generation = self.generation, scope = attachmentScope
    Task { @MainActor in
      let entitlement = await billing.entitlement(workspace: workspace, user: user)
      guard self.generation == generation, self.workspace == workspace, self.userId == user, self.attachmentScope == scope else {
        sink.resolve(#"{"state":"rejected","reason":"connection_switched"}"#); return
      }
      guard Self.scope(payload)?["workspaceId"] as? String == workspace else {
        sink.resolve(#"{"state":"rejected","reason":"connection_switched"}"#); return
      }
      guard self.health.ready, self.contractReady, self.channel != nil else {
        sink.resolve(#"{"state":"rejected","reason":"metadata_not_ready"}"#); return
      }
      self.callJSON(RuntimeContract.Calls.CreateSession.self, payload: payload,
        inject: ["billingEntitlement": entitlement ?? NSNull(), "preferRoost": LodyPreferences.roostHistoryEnabled], sink: sink)
    }
  }
  func controlTurn(_ payload: String, sink: ReplySink) {
    guard inOpenSession(payload, sink: sink) else { return }
    callJSON(RuntimeContract.Calls.ControlTurn.self, payload: payload, sink: sink)
  }
  func manageMessageQueue(_ payload: String, sink: ReplySink) {
    guard inOpenSession(payload, sink: sink) else { return }
    guard let data = payload.data(using: .utf8), data.count <= 128 * 1024,
          var args = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      fail(sink, "invalid_params", String(localized: "native.runtime.sessionNotSynced", bundle: .lody))
      return
    }
    let action = args["action"] as? String ?? ""
    if action == "save",
       let attachments = args.removeValue(forKey: "attachments") as? [[String: Any]],
       !attachments.isEmpty {
      guard health.ready, let workspace, let target = args["sessionId"] as? String, !target.isEmpty else {
        fail(sink, "not_ready", String(localized: "native.runtime.sessionNotReady", bundle: .lody))
        return
      }
      let generation = self.generation, transferScope = self.attachmentScope
      Task { @MainActor [weak self] in
        do {
          guard let self, self.generation == generation, self.workspace == workspace, self.attachmentScope == transferScope else {
            sink.resolve(#"{"state":"rejected","reason":"connection_switched"}"#)
            return
          }
          let blocks = try await self.uploadAttachments(attachments, session: target, machineId: args["machineId"] as? String) { _, _, _ in }
          try Task.checkCancellation()
          guard self.generation == generation, self.workspace == workspace, self.attachmentScope == transferScope, !Task.isCancelled else {
            sink.resolve(#"{"state":"rejected","reason":"connection_switched"}"#)
            return
          }
          args["attachmentBlocks"] = blocks
          let prepared = String(data: try JSONSerialization.data(withJSONObject: args), encoding: .utf8)!
          self.dispatchManageMessageQueue(prepared, sink: sink)
        } catch {
          let result = (try? JSONSerialization.data(withJSONObject: ["state": "rejected", "reason": error.localizedDescription])) ?? Data()
          sink.resolve(String(decoding: result, as: UTF8.self))
        }
      }
      return
    }
    dispatchManageMessageQueue(payload, sink: sink)
  }
  private func dispatchManageMessageQueue(_ payload: String, sink: ReplySink) {
    let args = payload.data(using: .utf8).flatMap { data in
      data.count <= 128 * 1024 ? (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] : nil
    }
    guard let args else {
      fail(sink, "invalid_params", String(localized: "native.runtime.sessionNotSynced", bundle: .lody))
      return
    }
    var inject: [String: Any] = [:]
    let action = args["action"] as? String ?? ""
    if action == "save" || action == "send" {
      inject["userId"] = userId
    }
    if action == "save" {
      for key in ["modelId", "reasoningEffort", "agentRoleId"] {
        if let value = args[key] { inject[key] = ["value": value] }
      }
    }
    callJSON(RuntimeContract.Calls.ManageMessageQueue.self, payload: payload, inject: inject, sink: sink)
  }
  func prepareSessionEdit(_ payload: String, sink: ReplySink) {
    let generation = self.generation, scope = attachmentScope
    guard let workspace, let session = sessionId else { fail(sink, "not_ready", "Session unavailable"); return }
    Task { @MainActor in
      do {
        let result: String = try await withCheckedThrowingContinuation {
          self.dispatchTurn(payload, sink: .continuation($0), billing: nil, edit: true)
        }
        guard var draft = try JSONSerialization.jsonObject(with: Data(result.utf8)) as? [String: Any],
              draft["state"] as? String == "ready" else { sink.resolve(result); return }
        var attachments: [[String: Any]] = []
        let originals = draft["attachments"] as? [[String: Any]] ?? []
        guard originals.count <= (isLAN ? 8 : 16) else { throw SessionAttachments.error(String(localized: "native.attachment.error.limit", bundle: .lody)) }
        let downloads = AttachmentDownloadBatch()
        // ponytail: download at most 16 originals for the shared local-file composer; use lazy remote previews if large attachments make editing slow.
        for block in originals {
          guard let editID = block["editId"] as? String else {
            throw SessionAttachments.error(String(localized: "native.attachment.error.invalid", bundle: .lody))
          }
          let blockType = block["type"] as? String ?? ""
          let directory = downloads.makeDirectory()
          var file: ChatMessageAttachment
          if blockType == "local_attachment" {
            guard let machineId = block["machineId"] as? String, !machineId.isEmpty,
                  let path = block["path"] as? String, !path.isEmpty else {
              throw SessionAttachments.error(String(localized: "native.attachment.error.invalid", bundle: .lody))
            }
            let name = block["fileName"] as? String ?? "file"
            file = ChatMessageAttachment(
              id: "local:\(machineId):\(path)", fileName: name,
              transport: "local_attachment",
              sizeBytes: block["sizeBytes"] as? Int, mimeType: block["mimeType"] as? String,
              machineId: machineId, path: path, kind: block["kind"] as? String
            )
          } else {
            let image = blockType == "image"
            let rawId = image ? (block["imageId"] as? String ?? block["localImageId"] as? String) : (block["fileId"] as? String)
            guard let id = rawId, !id.isEmpty else {
              throw SessionAttachments.error(String(localized: "native.attachment.error.invalid", bundle: .lody))
            }
            let name = block["fileName"] as? String ?? (image ? "image.jpg" : "file")
            let local = block["transport"] as? String == "local"
            let chatImage: ChatImage? = image ? ChatImage(
              id: id, fileName: name, storageSessionId: block["storageSessionId"] as? String,
              width: nil, height: nil, transport: block["transport"] as? String,
              machineId: block["machineId"] as? String, localImageId: block["localImageId"] as? String,
              sha256: block["sha256"] as? String, sizeBytes: block["sizeBytes"] as? Int,
              mimeType: block["mimeType"] as? String
            ) : nil
            file = ChatMessageAttachment(id: id, fileName: name, image: chatImage,
              storageSessionId: block["storageSessionId"] as? String, transport: block["transport"] as? String,
              sizeBytes: block["sizeBytes"] as? Int, mimeType: block["mimeType"] as? String,
              machineId: block["machineId"] as? String, sha256: block["sha256"] as? String)
            if local { file = file.shownAsImage }
          }
          let url = try await self.downloadAttachment(file, workspace: workspace, session: session, directory: directory)
          guard self.generation == generation, self.sessionId == session, self.attachmentScope == scope else { throw CancellationError() }
          let kind = (file.image != nil || file.kind == "image") ? "image" : "file"
          attachments.append(["id": editID, "name": file.fileName, "uri": url.absoluteString, "kind": kind])
        }
        guard self.generation == generation, self.sessionId == session, self.attachmentScope == scope else { throw CancellationError() }
        draft["attachments"] = attachments
        let encoded = String(data: try JSONSerialization.data(withJSONObject: draft), encoding: .utf8)!
        downloads.handOff()
        sink.resolve(encoded)
      } catch { fail(sink, "edit_prepare_failed", error.localizedDescription) }
    }
  }
  func sendTurn(_ payload: String, sink: ReplySink, edit: Bool = false) {
    guard let workspace else { dispatchTurn(payload, sink: sink, billing: nil, edit: edit); return }
    let user = userId, generation = self.generation, scope = attachmentScope
    Task { @MainActor in
      let entitlement = await billing.entitlement(workspace: workspace, user: user)
      guard self.generation == generation, self.workspace == workspace, self.userId == user, self.attachmentScope == scope else {
        sink.resolve(notSentJSON("native.runtime.connectionSwitched")); return
      }
      let hasAttachments = payload.data(using: .utf8)
        .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        .flatMap { $0["attachments"] as? [[String: Any]] }
        .map { !$0.isEmpty } ?? false
      if hasAttachments, let quota = await turnQuota(payload, billing: entitlement) {
        sink.resolve(quota); return
      }
      sendTurnWithBilling(payload, sink: sink, billing: entitlement, edit: edit)
    }
  }
  private func turnQuota(_ payload: String, billing: [String: Any]?) async -> String? {
    guard health.ready, contractReady, let channel, workspace != nil, payload.utf8.count <= 128 * 1024,
          let target = Self.scope(payload)?["sessionId"] as? String, !target.isEmpty else {
      return notSentReasonJSON("session_not_ready")
    }
    let entitlement = billing.flatMap { try? RuntimeJSON.decode(RuntimeContract.BillingEntitlement.self, from: $0) }
    let params = RuntimeContract.CheckTurnQuotaParams(sessionId: target, billingEntitlement: entitlement)
    guard case .notSent(let value)? = try? await channel.call(RuntimeContract.Calls.CheckTurnQuota.self, params),
          let data = try? JSONEncoder().encode(RuntimeContract.CheckTurnQuotaResult.notSent(value)) else { return nil }
    return String(decoding: data, as: UTF8.self)
  }
  private func sendTurnWithBilling(_ payload: String, sink: ReplySink, billing: [String: Any]?, edit: Bool) {
    guard let data = payload.data(using: .utf8), data.count <= 128 * 1024,
          var args = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let attachments = args.removeValue(forKey: "attachments") as? [[String: Any]], !attachments.isEmpty else {
      dispatchTurn(payload, sink: sink, billing: billing, edit: edit); return
    }
    guard health.ready, let workspace,
          let target = args["sessionId"] as? String, !target.isEmpty,
          attachmentTasks[target] == nil else {
      sink.resolve(notSentReasonJSON("session_not_ready")); return
    }
    if !backgrounded {
      args["backgroundTaskId"] = SessionBackgroundTasks.shared.begin(owner: owner)
    }
    let backgroundTaskId = args["backgroundTaskId"] as? String
    let generation = self.generation, transferScope = attachmentScope
    let sendID = args["id"] as? String ?? ""
    let attempt = UUID()
    let billingTier = billing?["effectivePlanTier"] as? String
    let checkoutPending = billing?["checkoutPending"] as? Bool
    attachmentAttempts[target] = attempt
    attachmentTasks[target] = Task { @MainActor [weak self] in
      do {
        guard let self, self.attachmentScope == transferScope, self.attachmentAttempts[target] == attempt else { throw CancellationError() }
        args["attachmentBlocks"] = try await self.uploadAttachments(attachments, session: target, machineId: args["machineId"] as? String) { [weak self] attachmentID, phase, percent in
          DispatchQueue.main.async { [weak self] in
            guard let self, self.generation == generation, self.workspace == workspace,
              self.attachmentScope == transferScope, self.attachmentAttempts[target] == attempt, self.attachmentTasks[target] != nil else { return }
            var event: [String: Any] = ["sessionId": target, "sendId": sendID,
              "attachmentId": attachmentID, "phase": phase]
            if let percent { event["percent"] = percent }
            NotificationCenter.default.post(name: .lodyAttachmentUploadProgress, object: nil, userInfo: event)
          }
        }
        try Task.checkCancellation()
        let prepared = String(data: try JSONSerialization.data(withJSONObject: args), encoding: .utf8)!
        await MainActor.run { [weak self] in
          guard let self, self.generation == generation, self.workspace == workspace,
            self.attachmentScope == transferScope, self.attachmentAttempts[target] == attempt, !Task.isCancelled else {
            if let backgroundTaskId { SessionBackgroundTasks.shared.finish(backgroundTaskId, success: false) }
            sink.resolve(notSentJSON("native.runtime.connectionSwitched")); return
          }
          self.attachmentTasks[target] = nil
          self.attachmentAttempts[target] = nil
          var projection: [String: Any]?
          if let billingTier, let checkoutPending {
            projection = ["effectivePlanTier": billingTier, "checkoutPending": checkoutPending]
          }
          self.dispatchTurn(prepared, sink: sink, billing: projection, edit: edit)
        }
      } catch {
        let result = (try? JSONSerialization.data(withJSONObject: ["state": "not_sent", "reason": error.localizedDescription])) ?? Data()
        await MainActor.run { [weak self] in
          if let self, self.generation == generation, self.attachmentAttempts[target] == attempt {
            self.attachmentTasks[target] = nil
            self.attachmentAttempts[target] = nil
          }
          if let backgroundTaskId { SessionBackgroundTasks.shared.finish(backgroundTaskId, success: false) }
          sink.resolve(String(data: result, encoding: .utf8)!)
        }
      }
    }
  }
  func dispatchTurn(_ payload: String, sink: ReplySink, billing: [String: Any]?, edit: Bool) {
    let args = payload.data(using: .utf8).flatMap { data in
      data.count <= 128 * 1024 ? (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] : nil
    }
    let target = args?["sessionId"] as? String
    var task = args?["backgroundTaskId"] as? String
    let allowed = edit ? target == sessionId : workspace != nil && target?.isEmpty == false
    guard health.ready, contractReady, channel != nil, let args, allowed else {
      if let task { SessionBackgroundTasks.shared.finish(task, success: false) }
      if edit { fail(sink, "not_ready", String(localized: "native.runtime.sessionNotSynced", bundle: .lody)) }
      else { sink.resolve(notSentReasonJSON("session_not_ready")) }
      return
    }
    var inject: [String: Any] = ["billingEntitlement": billing ?? NSNull()]
    if edit { inject["userId"] = userId }
    if task == nil, !edit || args["action"] as? String == "send", !backgrounded {
      task = SessionBackgroundTasks.shared.begin(owner: owner)
      if let task { inject["backgroundTaskId"] = task }
    }
    if edit {
      turnCall(RuntimeContract.Calls.EditSession.self, payload, inject: inject, sink: sink, task: task)
      return
    }
    // Clearable on the wire: null clears (an explicit None Role, the agent's default model).
    for key in ["modelId", "reasoningEffort", "agentRoleId"] {
      if let value = args[key] { inject[key] = ["value": value] }
    }
    let text = args["text"] as? String ?? ""
    // Catalog/shortcut expansion precedes the durable send and has its own bounded read.
    let expands = text.contains("$") || text.contains("@session:") || text.contains("@role:") || text.contains("/shortcut:")
    sendTurnCall(payload, inject: inject, sink: sink, task: task, timeout: expands ? 120 : nil)
  }
  private func sendTurnCall(_ payload: String, inject: [String: Any], sink: ReplySink, task: String?, timeout: Double?) {
    let release: @MainActor (Bool) -> Void = { success in
      if let task { SessionBackgroundTasks.shared.finish(task, success: success) }
    }
    guard let workspace, WorkspaceModePins.shared.mode(workspace) == .plaintext,
          health.ready, contractReady, channel != nil,
          let data = payload.data(using: .utf8), data.count <= 128 * 1024,
          var object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      release(false)
      sink.resolve(notSentReasonJSON("session_not_ready"))
      return
    }
    object.merge(inject) { _, injected in injected }
    let params: RuntimeContract.Calls.SendTurn.Params
    do {
      params = try RuntimeJSON.decode(RuntimeContract.Calls.SendTurn.Params.self, from: object)
    } catch {
      release(false)
      sink.resolve(notSentReasonJSON("invalid_params"))
      return
    }
    Task { @MainActor in
      guard let workspace = self.workspace, WorkspaceModePins.shared.mode(workspace) == .plaintext,
            self.health.ready, self.contractReady, let channel = self.channel else {
        release(false)
        sink.resolve(notSentReasonJSON("session_not_ready"))
        return
      }
      do {
        let result = try await channel.call(RuntimeContract.Calls.SendTurn.self, params, timeout: timeout)
        let encoded = try? JSONEncoder().encode(result)
        let reply = encoded.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        if reply?["state"] as? String != "accepted" && reply?["awaitingGuide"] as? Bool != true {
          release(reply?["state"] as? String == "queued")
        }
        sink.resolve(encoded.map { String(decoding: $0, as: UTF8.self) })
      } catch let failure as RuntimeFailure {
        release(false)
        switch failure.code {
        case "timeout": sink.reject(Self.failure("send_timeout", String(localized: "native.runtime.sendTimeout", bundle: .lody)))
        case "runtime_replaced": sink.reject(Self.failure("runtime_replaced", String(localized: "native.runtime.replaced", bundle: .lody)))
        default: sink.reject(Self.failure("command_failed", failure.detail ?? failure.code))
        }
      } catch {
        release(false)
        sink.reject(Self.failure("command_failed", error.localizedDescription))
      }
    }
  }
  private func turnCall<C: RuntimeCall>(_ call: C.Type, _ payload: String, inject: [String: Any], sink: ReplySink,
    task: String?, timeout: Double? = nil) where C.Params: Decodable, C.Result: Encodable {
    let release: @MainActor (Bool) -> Void = { success in
      if let task { SessionBackgroundTasks.shared.finish(task, success: success) }
    }
    guard let params = decodeParams(C.self, payload: payload, inject: inject, sink: sink) else { release(false); return }
    self.call(C.self, params, sink: sink, timeout: timeout, failed: { release(false) }) { result in
      let data = try? JSONEncoder().encode(result)
      let reply = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
      if reply?["state"] as? String != "accepted" && reply?["awaitingGuide"] as? Bool != true {
        release(reply?["state"] as? String == "queued")
      }
      return data.map { String(decoding: $0, as: UTF8.self) }
    }
  }
}

private func notSentJSON(_ key: String) -> String {
  let waiting = ["native.runtime.sessionNotSyncedRetry", "native.runtime.sessionNotReady", "native.runtime.connectionSwitched"].contains(key)
  if waiting { return notSentReasonJSON("session_not_ready", retryable: true) }
  return notSentReasonJSON(String(localized: String.LocalizationValue(key), bundle: .lody))
}

private func notSentReasonJSON(_ reason: String, retryable: Bool = false) -> String {
  var payload: [String: Any] = ["state": "not_sent", "reason": reason]
  if retryable { payload["retryable"] = true }
  guard let data = try? JSONSerialization.data(withJSONObject: payload),
        let json = String(data: data, encoding: .utf8) else { return #"{"state":"not_sent"}"# }
  return json
}
