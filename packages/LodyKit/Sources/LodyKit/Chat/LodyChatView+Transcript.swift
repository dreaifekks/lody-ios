import LodyCore
import UIKit

extension LodyChatView {
  func setPlanDecisionState(_ json: String) {
    let next = try? JSONDecoder().decode(ChatPlanDecisionState.self, from: Data(json.utf8))
    guard next != planDecisionState else { return }
    planDecisionState = next
    applyRows()
  }

  /// A proposal decision's progress or failure (`nil` clears it once the transcript carries the outcome).
  func setProposalState(entryId: String, itemId: String, _ state: ChatProposalState?) {
    let key = entryId + "/" + itemId
    guard proposalStates[key] != state else { return }
    proposalStates[key] = state
    applyRows()
  }

  /// An edit proposal's live schedule; `nil` forgets it so the next projection reads it again.
  func setProposalInspection(entryId: String, itemId: String, _ value: RuntimeContract.InspectProposalResult?) {
    let key = entryId + "/" + itemId
    if value == nil { proposalInspectRequested.remove(key) }
    guard proposalInspections[key] != value else { return }
    proposalInspections[key] = value
    applyRows()
  }

  /// Native has no schedule subscription: edit proposals read their schedule again whenever the
  /// conversation returns to the screen. The last answer stays shown until the new one lands.
  func rereadProposals() {
    guard !proposalInspectRequested.isEmpty else { return }
    proposalInspectRequested.removeAll()
    applyRows()
  }

  func setErrorRetryState(_ json: String) {
    let next = try? JSONDecoder().decode(ChatErrorRetryState.self, from: Data(json.utf8))
    guard next != errorRetryState else { return }
    errorRetryState = next
    applyRows()
  }

  func setProcessStartID(_ id: String) {
    guard processStartID != id else { return }
    processStartID = id
    deferredRows.removeAll()
    applyRows()
  }

  func setProcessEntryID(_ id: String) {
    guard processEntryID != id else { return }
    if !id.isEmpty, shareSelection != nil { endShareSelection() }
    processEntryID = id
    deferredRows.removeAll()
    backgroundColor = processBackground
    composer.isHidden = !id.isEmpty || composerRetired || shareSelection != nil
    edgeFade.isHidden = !id.isEmpty || shareSelection != nil
    setNeedsLayout()
    applyRows()
  }

  func setEntries(_ json: String, animate: Bool = true) {
    if historyLoadStarted == 0 { historyLoadStarted = CACurrentMediaTime() }
    pendingSnapshotEpoch += 1
    if transcriptLive { liveSnapshotEpoch = pendingSnapshotEpoch }
    pendingEntries = (json, animate && (pendingEntries?.animate ?? true), pendingSnapshotEpoch)
  }

  func scheduleUpdate() {
    // All props have arrived. Cached first content is already decoded before push.
    guard !decoding, let input = pendingEntries else { return }
    let json = input.json
    let epoch = input.epoch
    pendingEntries = nil
    if let prepared = preparedEntries {
      preparedEntries = nil
      if prepared.json == json {
        receiveEntries(prepared.entries, animate: false, epoch: epoch)
        return
      }
      // Live props can overtake mounting. Keep the prepared first frame while
      // decoding that newer snapshot, just as an already-visible chat would.
      if !hasPositionedContent { receiveEntries(prepared.entries, animate: false, epoch: decodedSnapshotEpoch) }
    }
    decoding = true
    preparation.async { [weak self] in
      let decoded = Result { try PreparedChatEntries.decode(json) }
      DispatchQueue.main.async { [weak self] in
        guard let self else { return }
        self.decoding = false
        switch decoded {
        case .success(let entries): self.receiveEntries(entries, animate: input.animate, epoch: epoch)
        case .failure(let error):
          self.recordTranscriptDecodeError(error)
          self.displayError = String(localized: "native.chat.error.transcript", bundle: .lody)
        }
        self.scheduleUpdate()
      }
    }
  }

  static func filteringHiddenThoughts(_ received: [ChatEntry], showsThoughts: Bool) -> [ChatEntry] {
    guard !showsThoughts else { return received }
    return received.map { entry in
      var entry = entry
      entry.items.removeAll {
        if $0.type == "tool_call", $0.permission?.pending == true { return false }
        return $0.type == "thought" || ($0.type == "tool_call" && $0.kind == "think")
      }
      return entry
    }
  }

  private func receiveEntries(_ received: [ChatEntry], animate: Bool, epoch: Int) {
    decodedSnapshotEpoch = max(decodedSnapshotEpoch, epoch)
    if !animate { pendingSnapshotEntries.formUnion(received.map(\.id)) }
    // Web shows reasoning only for builtin DSH; other providers' thoughts and non-pending `think`
    // steps never reach the transcript, while any pending-permission `tool_call` stays actionable.
    let entries = Self.filteringHiddenThoughts(received, showsThoughts: showsThoughts)
    if let page = messageDetailsPage { page.update(entries.first { $0.id == page.entryId }) }
    streamPerformanceProbe?.receive(entries)
    displayError = nil
    let user = entries.last { $0.role == "user" && !$0.isQueued }
    let userID = user?.id
    if processEntryID.isEmpty, userID != lastUserID, user?.delivery != nil {
      anchoredUserID = nil
      awaitingUserAnchor = false
    }
    if processEntryID.isEmpty, let userID, userID != lastUserID, awaitingUserAnchor {
      liveEntryID = nil
      anchoredUserID = userID + ":user"
      awaitingUserAnchor = false
      trackingPausedByGesture = false
      followsBottom = true
    }
    lastUserID = userID
    stream.receive(entries, animate: animate && window != nil && !UIAccessibility.isReduceMotionEnabled, deferredEntries: Set(deferredRows.keys), initialSnapshot: !hasPositionedContent)
    if hasPositionedContent { startFrameTimer() }
    else { renderFrame() }
  }

  func startFrameTimer() {
    guard frameTimer == nil else { return }
    guard !rendering else { framePending = true; return }
    guard window != nil else { stream.finish(); return }
    let interval = ChatStream.commitInterval(tailLength: renderTailLength)
    let delay = max(0.001, lastRenderTime + interval - CACurrentMediaTime())
    let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self else { return }
        self.frameTimer = nil
        if UIAccessibility.isReduceMotionEnabled { self.stream.finish() }
        self.renderFrame()
      }
    }
    frameTimer = timer
    RunLoop.main.add(timer, forMode: .common)
  }

  func renderFrame() {
    guard !rendering else { framePending = true; return }
    updateDeferredStreams()
    rendering = true
    lastRenderTime = CACurrentMediaTime()
    let animating = Set(rows.values.filter { store.isAnimating(id: $0.id) }.map(\.entryID))
    stream.advance(animatingEntries: animating)
    let entries = stream.presentation
    let epoch = decodedSnapshotEpoch
    let snapshots = pendingSnapshotEntries
    pendingSnapshotEntries.removeAll()
    if !hasPositionedContent {
      // The first snapshot belongs to this layout transaction, not a later timer.
      transcript.entries = entries
      reconcilePaOptimisticReactions(with: entries)
      renderedSnapshotEpoch = max(renderedSnapshotEpoch, epoch)
      snapshotEntries.formUnion(snapshots)
      applyRows()
      rendering = false
      // The first layout may receive another snapshot while its diff is committing.
      // Do not strand pending reveals until the next network update.
      if framePending || stream.hasPending {
        framePending = false
        startFrameTimer()
      }
      return
    }
    let parser = store.parser
    let deferred = Set(deferredRows.keys)
    let prepareIDs = Set(entries.suffix(2).map(\.id)).union(catchingUpEntries)
    preparation.async { [weak self] in
      for entry in entries where prepareIDs.contains(entry.id) && !deferred.contains(entry.id) {
        for item in entry.items {
          if item.type == "text" || item.type == "thought" {
            _ = parser.parse(item.text ?? "", streaming: entry.isRunning && item.itemId == entry.textTailID)
          } else if let say = item.paSay {
            for (partIdx, partText) in say.parts.enumerated() {
              _ = parser.parse(partText, streaming: say.streaming && partIdx == say.parts.count - 1)
            }
          }
        }
      }
      DispatchQueue.main.async { [weak self] in
        guard let self else { return }
        self.transcript.entries = entries
        self.reconcilePaOptimisticReactions(with: entries)
        self.renderedSnapshotEpoch = max(self.renderedSnapshotEpoch, epoch)
        self.snapshotEntries.formUnion(snapshots)
        self.applyRows()
        self.rendering = false
        self.updateDeferredStreams()
        if self.framePending || self.stream.hasPending {
          self.framePending = false
          self.startFrameTimer()
        }
      }
    }
  }

  private func reconcilePaOptimisticReactions(with entries: [ChatEntry]) {
    guard paConfig.enabled, !paConfig.optimisticReactions.isEmpty else { return }
    let reconciled = PaTranscript.reconcileOptimisticReactions(paConfig.optimisticReactions, entries: entries)
    guard reconciled != paConfig.optimisticReactions else { return }
    suppressPaConfigApply = true
    paConfig.optimisticReactions = reconciled
    suppressPaConfigApply = false
    onPaOptimisticReactionsReconciled(reconciled)
  }

  func text(for row: ChatRow) -> NSAttributedString {
    let scale = UIFont.dynamicScale(compatibleWith: traitCollection)
    let paragraph = NSMutableParagraphStyle()
    if row.kind == "delivery" { paragraph.alignment = .right }
    let lineHeight = (row.kind == "user" ? 25 : 18) * scale
    paragraph.minimumLineHeight = lineHeight
    paragraph.maximumLineHeight = lineHeight
    let font = ChatCell.messageFont(for: row, compatibleWith: traitCollection)
    if row.kind == "tool_call" { paragraph.lineBreakMode = .byTruncatingTail }
    let displayText = row.kind == "tool_call"
      ? row.text.components(separatedBy: .newlines).joined(separator: " ") : row.text
    let text = NSAttributedString(string: displayText, attributes: [
      .font: font,
      .foregroundColor: textColor(for: row),
      .paragraphStyle: paragraph,
      .baselineOffset: (lineHeight - font.lineHeight) / 2,
    ])
    if row.kind == "user" {
      return ChatUserMentions.decorate(text, references: row.references, repository: mentionRepository, traits: traitCollection)
    }
    return text
  }

  func applyOverlay() {
    if !processEntryID.isEmpty {
      overlay.slot = .idle
      return
    }
    overlay.slot = ChatOverlay.slot(connection: composer.connection, liveStatus: liveStatusLabel)
  }

  func updateComposerQueue(suppressedHandoffIDs: Set<String> = []) {
    let unconfirmedQueuedID: String?
    if let pendingSend,
       pendingSend.failed == true || (["unknown", "uploaded"].contains(pendingSend.phase ?? "") && pendingSend.guide != true) {
      unconfirmedQueuedID = pendingSend.id
    } else {
      unconfirmedQueuedID = nil
    }
    var queue: [ChatQueuedDraft]
    if hasAuthoritativeQueue || !queuedItems.isEmpty {
      queue = queuedItems.map { item in
        ChatQueuedDraft(
          cid: item.cid,
          id: item.id,
          text: item.task,
          displayText: item.displayText,
          editText: item.editText,
          quotes: item.quotes,
          keptAttachments: item.attachments,
          canSteer: item.canSteer,
          attachments: item.attachments.map(\.displayName),
          userId: item.userId,
          userName: item.userName,
          timestamp: item.timestamp,
          paused: item.paused,
          isEditing: item.isEditing,
          editingStartedAt: item.editingStartedAt,
          steering: item.steering,
          isPendingLocal: false,
          runConfig: item.runConfig
        )
      }
    } else {
      queue = transcript.entries.filter(\.isQueued).map { entry in
        ChatQueuedDraft(
          id: entry.id,
          text: entry.items.compactMap { $0.type == "text" ? $0.text : nil }.joined(separator: "\n"),
          canSteer: entry.canSteer != false,
          attachments: entry.items.compactMap { $0.image?.fileName ?? $0.file?.fileName }
        )
      }
    }
    if let unconfirmedQueuedID {
      queue.removeAll { $0.id == unconfirmedQueuedID }
    }
    if let pendingSend, pendingSend.queue == true, unconfirmedQueuedID == nil,
       !transcript.entries.contains(where: { $0.id == pendingSend.id }),
       !queue.contains(where: { $0.id == pendingSend.id }) {
      queue.append(ChatQueuedDraft(
        id: pendingSend.id,
        text: pendingSend.displayText ?? pendingSend.text,
        canSteer: false,
        attachments: pendingSend.attachments.map(\.name),
        isPendingLocal: true
      ))
    }
    if !suppressedQueueKeys.isEmpty {
      queue.removeAll { suppressedQueueKeys.contains($0.cid) || suppressedQueueKeys.contains($0.id) }
    }
    composer.setQueue(queue, suppressedHandoffIDs: suppressedHandoffIDs.union(suppressedQueueKeys))
  }

  func applyRows() {
    if let pendingSend, LodyComposerView.relays[pendingSend.id] != nil { return }
    applyOverlay()
    guard !applying else { needsApply = true; return }
    catchingUpEntries.formUnion(snapshotEntries)
    snapshotEntries.removeAll()
    applying = true
    let commitEpoch = renderedSnapshotEpoch
    let commitStart = CACurrentMediaTime()
    let previousOffset = collection.contentOffset.y
    let previousHistoryStart = historyStartID
    if composerHasAcknowledgedSend, let pendingSend,
       transcript.entries.contains(where: { $0.id == pendingSend.id && !$0.isQueued }),
       pendingSend.rows(entries: transcript.entries).isEmpty {
      self.pendingSend = nil
    }
    updateComposerQueue()
    let now = Date().timeIntervalSince1970 * 1000
    transcript.expandedWork = expandedWork
    transcript.expandedThoughts = expandedThoughts
    var projected: [ChatRow]
    if paConfig.enabled && processEntryID.isEmpty {
      let paProjected = PaTranscript.project(
        entries: transcript.entries,
        config: paConfig,
        expandedWork: expandedWork,
        expandedThoughts: expandedThoughts,
        now: now,
        turnStartedAt: turnStartedAt
      )
      projected = paProjected.rows
      if let dup = paProjected.duplicateDiagnostics.first {
        let normalizedKind = dup.droppedKind
          .lowercased()
          .map { ($0.isASCII && ($0.isLetter || $0.isNumber)) ? String($0) : "_" }
          .joined()
        let syncCode = DiagnosticsStore.syncCode("duplicate_row_" + normalizedKind) ?? "duplicate_row_other"
        var fields = [
          "syncCode": syncCode,
          "count": String(paProjected.duplicateDiagnostics.count),
          "keptKind": dup.keptKind,
          "droppedKind": dup.droppedKind,
          "entry": DiagnosticsStore.correlation(dup.entryId),
          "pendingPermission": dup.hasPendingPermission ? "true" : "false",
        ]
        if !dup.itemId.isEmpty { fields["item"] = DiagnosticsStore.correlation(dup.itemId) }
        if !imageSession.isEmpty { fields["session"] = DiagnosticsStore.correlation(imageSession) }
        DiagnosticsStore.shared.record("session-sync", "transcript_duplicate_row", fields: fields)
      }
    } else {
      projected = transcript.rows(
        processEntryID: processEntryID,
        processStartID: processStartID,
        now: now,
        turnStartedAt: turnStartedAt
      )
    }
    deferredRows = deferredRows.filter { id, _ in transcript.entries.contains { $0.id == id } }
    if !deferredRows.isEmpty {
      let byEntry = Dictionary(grouping: projected, by: \.entryID)
      var deferredInserted = Set<String>()
      projected = projected.flatMap { row -> [ChatRow] in
        guard let frozen = deferredRows[row.entryID] else { return [row] }
        guard deferredInserted.insert(row.entryID).inserted else { return [] }
        return ChatStream.deferringMarkdown(byEntry[row.entryID] ?? [], previous: frozen)
      }
    }
    projected = ChatOperationPresentation.visible(projected, expanded: expandedOperations, titles: operationTitles)
    for index in projected.indices {
      guard let card = projected[index].operation else { continue }
      projected[index].operationCurrent = card.sessionId == operationCurrentID
      projected[index].operationAgentType = operationAgentTypes[card.sessionId]
      projected[index].operationCLIType = operationCLITypes[card.sessionId]

    }
    projected = ChatOperationGrouping.rows(projected, roots: operationRoots, opened: operationOpened)
    for index in projected.indices where projected[index].kind == "proposed_plan" {
      if let state = planDecisionState, state.entryId == projected[index].entryID, state.itemId == projected[index].itemID {
        projected[index].planDecision = state
      }
      // Web `PlanPanel`: a plan waiting on the reader's approval opens in full once; the reader
      // may still fold it, and it clamps again as history.
      if !projected[index].planPermissionItemID.isEmpty, awaitingPlansOpened.insert(projected[index].id).inserted {
        expandedPlans.insert(projected[index].id)
      }
    }
    for index in projected.indices where projected[index].kind == "proposal" {
      let row = projected[index]
      let key = row.entryID + "/" + row.itemID
      projected[index].proposalState = proposalStates[key]
      projected[index].proposalInspection = proposalInspections[key]
      if row.proposal?.isEdit == true, row.proposal?.decided == false, proposalInspectRequested.insert(key).inserted {
        onProposalInspect(row)
      }
      let requester = row.proposal?.requesterUserId
      projected[index].proposalDecidable = !proposalUserID.isEmpty
        && (row.proposal?.isRole != true || requester == proposalUserID)
    }
    for index in projected.indices where projected[index].kind == "chat_failed" {
      projected[index].errorSignIn = agentSignInAvailable && projected[index].errorMeta?.reason == "acp_auth_required"
      if let state = errorRetryState, state.entryId == projected[index].entryID, state.itemId == projected[index].itemID {
        projected[index].errorRetry = state
      }
    }
    var usedOverlayIDs = Set(projected.map(\.id))
    func uniqueOverlayRow(_ row: ChatRow) -> ChatRow {
      if usedOverlayIDs.insert(row.id).inserted { return row }
      var seq = 1
      var candidate = "\(row.id)#overlay:\(seq)"
      while !usedOverlayIDs.insert(candidate).inserted {
        seq += 1
        candidate = "\(row.id)#overlay:\(seq)"
      }
      return row.withID(candidate)
    }
    var pendingUserRowID: String?
    var pendingDeliveryRowID: String?
    var pendingFailedRowID: String?
    if processEntryID.isEmpty, let pendingSend {
      if paConfig.enabled {
        let alreadyInEntries = transcript.entries.contains { $0.id == pendingSend.id }
        if !alreadyInEntries {
          let media = pendingSend.attachments.compactMap { attachment -> ChatMessageAttachment? in
            guard URL(string: attachment.uri)?.isFileURL == true else { return nil }
            let image = attachment.kind == "image"
              ? ChatImage(id: attachment.id, fileName: attachment.name, storageSessionId: nil, width: nil, height: nil)
              : nil
            return ChatMessageAttachment(id: attachment.id, fileName: attachment.name, image: image, localURI: attachment.uri)
          }
          if !media.isEmpty {
            let attachmentsRow = uniqueOverlayRow(ChatRow(
              id: pendingSend.id + ":attachments",
              entryID: pendingSend.id,
              kind: "attachments",
              text: pendingSend.status,
              running: pendingSend.failed != true && pendingSend.reconnect != true && !["accepted", "uploaded", "unknown"].contains(pendingSend.phase ?? ""),
              attachments: media,
              uploadProgress: pendingSend.uploadProgress ?? [:]
            ))
            pendingUserRowID = attachmentsRow.id
            projected.append(attachmentsRow)
          }
          let trimmedText = pendingSend.text.trimmingCharacters(in: .whitespacesAndNewlines)
          let bodyText = (pendingSend.displayText ?? pendingSend.text).trimmingCharacters(in: .whitespacesAndNewlines)
          if !bodyText.isEmpty {
            let pendingTime = pendingSend.startedAt ?? now
            let uncertainDelivery = pendingSend.reconnect == true
              || ["unknown", "uploaded"].contains(pendingSend.phase ?? "")
            let pendingDelivery: String
            if pendingSend.guide == true {
              pendingDelivery = "queued_mid_round"
            } else if uncertainDelivery || (paConfig.holdMs > 0 && !trimmedText.hasPrefix("/")) {
              pendingDelivery = "holding"
            } else {
              pendingDelivery = "delivered"
            }
            let bubble = ChatPaBubbleData(
              isFromUser: true,
              targetId: pendingSend.id,
              turnId: pendingSend.id,
              spokeId: nil,
              partIndex: 0,
              displayName: String(localized: "pa.reply.authorYou", bundle: .lody),
              avatar: "",
              timeLabel: PaTranscript.formatShortTime(pendingTime),
              timestampMs: pendingTime,
              delivery: pendingDelivery,
              replyTo: nil,
              reactions: [],
              quickReactions: paConfig.quickReactions,
              groupPosition: .single,
              style: paConfig.style,
              streaming: false,
              interactive: false
            )
            let userRow = uniqueOverlayRow(ChatRow(
              id: pendingSend.id + ":user",
              entryID: pendingSend.id,
              kind: "pa_bubble",
              text: pendingSend.displayText ?? pendingSend.text,
              references: pendingSend.references ?? [],
              paBubble: bubble
            ))
            pendingUserRowID = userRow.id
            projected.append(userRow)
            PaTranscript.assignBubbleGroupPositions(&projected)
          }
        }
        if pendingSend.failed == true {
          let reason = pendingSend.status.isEmpty ? String(localized: "native.chat.message.retry", bundle: .lody) : pendingSend.status
          let failedRow = uniqueOverlayRow(ChatRow(
            id: pendingSend.id + ":pending",
            entryID: pendingSend.id,
            kind: "pending",
            text: reason,
            actionable: true,
            attention: true
          ))
          pendingFailedRowID = failedRow.id
          projected.append(failedRow)
        } else if pendingSend.reconnect == true || ["unknown", "uploaded"].contains(pendingSend.phase ?? "") {
          let recoverable = ["unknown", "uploaded"].contains(pendingSend.phase ?? "") && pendingSend.guide != true
          let baseStatus = pendingSend.status.isEmpty
            ? String(localized: "send.status.awaitingConnection", bundle: .lody)
            : pendingSend.status
          let label: String
          if pendingSend.phase == "unknown" && pendingSend.reconciling == true {
            label = baseStatus
          } else if pendingSend.phase == "unknown" && recoverable {
            label = String(localized: "send.recover.title", bundle: .lody) + " · " + String(localized: "send.recover.action", bundle: .lody)
          } else if pendingSend.phase == "unknown" {
            label = String(localized: "send.recover.title", bundle: .lody) + " · " + String(localized: "send.forget.hint", bundle: .lody)
          } else {
            label = baseStatus
          }
          let deliveryRow = uniqueOverlayRow(ChatRow(
            id: pendingSend.id + ":delivery",
            entryID: pendingSend.id,
            kind: "delivery",
            text: label,
            actionable: pendingSend.phase == "unknown" || recoverable,
            attention: pendingSend.phase == "unknown"
          ))
          pendingDeliveryRowID = deliveryRow.id
          projected.append(deliveryRow)
        }
      } else {
        for rawRow in pendingSend.rows(entries: transcript.entries) {
          let row = uniqueOverlayRow(rawRow)
          if row.kind == "delivery" {
            pendingDeliveryRowID = row.id
          } else if row.kind == "pending" {
            pendingFailedRowID = row.id
          } else if (row.kind == "user" || row.kind == "attachments") && pendingUserRowID == nil {
            pendingUserRowID = row.id
          }
          if row.kind == "delivery", let index = projected.lastIndex(where: { $0.entryID == row.entryID }) {
            projected.insert(row, at: index + 1)
          } else {
            projected.append(row)
          }
        }
      }
    }
    activePendingUserRowID = pendingUserRowID
    activePendingDeliveryRowID = pendingDeliveryRowID
    activePendingFailedRowID = pendingFailedRowID
    if let pendingSend, anchoredUserID == pendingSend.id + ":user", let pendingUserRowID {
      anchoredUserID = pendingUserRowID
    } else if let currentAnchor = anchoredUserID,
              currentAnchor.hasSuffix(":user"),
              !projected.contains(where: { $0.id == currentAnchor && ["user", "pa_bubble", "attachments", "continued"].contains($0.kind) }) {
      let targetEntryID = String(currentAnchor.dropLast(5))
      if let rekeyedAnchor = projected.first(where: { $0.entryID == targetEntryID && ["user", "pa_bubble", "attachments", "continued"].contains($0.kind) }) {
        anchoredUserID = rekeyedAnchor.id
      }
    }
    if processEntryID.isEmpty, let liveStatusLabel, !liveStatusLabel.isEmpty {
      if let index = projected.lastIndex(where: { $0.kind == "duration" && $0.running }) {
        if projected[index].detail.isEmpty {
          projected[index].detail = liveStatusLabel
        }
      } else if let pendingSend,
                let deliveryID = pendingDeliveryRowID,
                let index = projected.lastIndex(where: { $0.id == deliveryID && $0.kind == "delivery" }),
                pendingSend.failed != true, pendingSend.phase != "unknown" {
        projected[index].text = liveStatusLabel
      } else if !projected.isEmpty {
        var liveEntryCandidate = "__live_status__"
        var liveRowCandidate = "__live_status__:duration"
        var liveSeq = 1
        while usedOverlayIDs.contains(liveRowCandidate) || projected.contains(where: { $0.entryID == liveEntryCandidate }) {
          liveEntryCandidate = "__live_status_\(liveSeq)__"
          liveRowCandidate = "\(liveEntryCandidate):duration"
          liveSeq += 1
        }
        usedOverlayIDs.insert(liveRowCandidate)
        projected.append(ChatRow(
          id: liveRowCandidate,
          entryID: liveEntryCandidate,
          kind: "duration",
          text: liveStatusLabel,
          running: true
        ))
      }
    }
    for index in projected.indices where projected[index].kind == "attachments" {
      let entry = projected[index].entryID
      if projected[index].attachments.contains(where: { $0.localURI != nil }) {
        localAttachments[entry] = projected[index].attachments
      } else if let local = localAttachments[entry], local.count == projected[index].attachments.count {
        for item in projected[index].attachments.indices {
          let remote = projected[index].attachments[item]
          let convertedImage = local[item].image != nil && remote.image != nil
            && (local[item].fileName as NSString).deletingPathExtension == (remote.fileName as NSString).deletingPathExtension
          guard local[item].fileName == remote.fileName || convertedImage else { continue }
          projected[index].attachments[item].localURI = local[item].localURI
          projected[index].attachments[item].localID = local[item].id
        }
      }
    }
    localAttachments = localAttachments.filter { key, _ in projected.contains { $0.entryID == key } }
    projected = ChatPendingSend.hidingStatus(
      projected,
      inFlight: Set(projected.map(\.entryID).filter { ChatSendHandoff.isInFlight(id: $0) })
    )
    // Keep a confirmed status in the layout while its height and opacity shrink.
    // Remove it only after the adjacent bubble has reached its final position.
    let activeIDs = Set(projected.map(\.id))
    for id in deliveryExits.keys where activeIDs.contains(id) {
      deliveryExits[id] = nil
      rowHeights[id] = nil
    }
    if hasPositionedContent && window != nil && !UIAccessibility.isReduceMotionEnabled {
      for row in rows.values where row.kind == "delivery" && !activeIDs.contains(row.id) {
        guard let index = projected.lastIndex(where: { $0.entryID == row.entryID }) else { continue }
        if deliveryExits[row.id] == nil {
          let width = transcriptItemWidth
          let height = rowHeight(row, width: width)
          deliveryExits[row.id] = height
          rowHeights[row.id] = (height, 0, width)
        }
        if rowHeights[row.id] != nil { projected.insert(row, at: index + 1) }
      }
    }
    deliveryExits = deliveryExits.filter { id, _ in projected.contains { $0.id == id } }
    let signedInUser = AuthSession.shared.snapshot.account?.user
    for index in projected.indices where !projected[index].author.isEmpty {
      if let agentAuthor = projected[index].agentAuthor {
        projected[index].authorName = agentAuthor.displayName
        projected[index].authorImage = ""
        if !agentAuthor.sessionId.isEmpty,
           agentAuthor.sessionId != operationCurrentID,
           let rawTitle = operationTitles[agentAuthor.sessionId]
        {
          projected[index].authorSourceNavigable = true
          projected[index].authorSourceTitle = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
          projected[index].authorSourceNavigable = false
          projected[index].authorSourceTitle = ""
        }
        continue
      }
      let author = projected[index].author
      let memberID = author == ChatAuthors.unknownSender ? signedInUser?.id : author
      if let memberID, let member = members[memberID] {
        projected[index].authorName = member.name
        projected[index].authorImage = member.image ?? ""
      } else if let user = signedInUser, author == ChatAuthors.unknownSender || author == user.id {
        projected[index].authorName = user.name
        projected[index].authorImage = user.image ?? ""
      }
    }
    workDurationBaselines = Dictionary(
      projected.compactMap { row -> (String, (projectedAt: Double, durationMs: Int))? in
        guard row.kind == "duration", row.running, let ms = row.workDurationMs else { return nil }
        return (row.id, (projectedAt: now, durationMs: ms))
      },
      uniquingKeysWith: { _, last in last }
    )
    updateWorkDurationTimer(rows: projected)
    let entryIDsToRetain = Set(projected.map(\.entryID))
    expandedMessages.formIntersection(entryIDsToRetain)
    expandedAttachments.formIntersection(entryIDsToRetain)
    if tabClosed { projected = [] }
    let retainedIDs = Set(projected.map(\.id))
    expandedPlans.formIntersection(retainedIDs)
    awaitingPlansOpened.formIntersection(retainedIDs)
    projected = prepareHistory(projected)
    let insertingHistory = previousHistoryStart != nil && previousHistoryStart != historyStartID
    // Starting/waiting for a page changes only the header, not the collection.
    if preparingHistory, projected.count == rows.count,
       projected.allSatisfy({ rows[$0.id] == $0 }) {
      applying = false
      updateHistoryHeader()
      return
    }
    let liveEntryID = transcript.entries.last { $0.isRunning && (processEntryID.isEmpty || $0.id == processEntryID) }?.id
    let previousLive = self.liveEntryID
    let starting = previousLive == nil && liveEntryID != nil
    let nearTail = collection.contentSize.height - collection.bounds.height + collection.adjustedContentInset.bottom - previousOffset < CGFloat(ChatScroll.resumeDistance)
    let following = followsBottom || (starting && nearTail && !trackingPausedByGesture)
    followsBottom = following
    // Guidance joins the current reply without reserving a new turn's viewport.
    let delivered = projected.last {
      $0.kind == "user" && $0.entryID != handoffID && ChatSendHandoff.isWaiting(id: $0.entryID)
    }
    if let delivered {
      let guiding = transcript.entries.contains { $0.id == delivered.entryID && $0.delivery != nil }
      if guiding { anchoredUserID = nil }
      else if following { anchoredUserID = delivered.id }
    }
    let completing = previousLive != nil && liveEntryID == nil
    // A stale running reply can complete together with an entire newer history or
    // initial bulk sync. Only fold in place for a live completion at the tail.
    let folding = completing && hasPositionedContent && !insertingHistory && catchingUpEntries.isEmpty
      && deferredRows[previousLive ?? ""] == nil && processEntryID.isEmpty && window != nil
      && projected.last?.entryID == previousLive
    let toggled = toggleAnchor.flatMap { id in projected.contains { $0.id == id } ? id : nil }
    toggleAnchor = nil
    let anchorID = toggled ?? (folding && following
      ? projected.last(where: { $0.entryID == previousLive && $0.kind == "text" })?.id
      : collection.indexPathsForVisibleItems.sorted().compactMap { dataSource.itemIdentifier(for: $0) }.first(where: { id in projected.contains { $0.id == id } }))
    let anchor = anchorID.flatMap { id -> (String, CGFloat)? in
      guard let index = dataSource.indexPath(for: id), let frame = collection.layoutAttributesForItem(at: index)?.frame else { return nil }
      return (id, frame.minY - previousOffset)
    }
    guard Set(projected.map(\.id)).count == projected.count else {
      applying = false
      recordDuplicateRowError(in: projected)
      displayError = String(localized: "native.chat.error.transcript", bundle: .lody)
      return
    }
    if ChatHaptics.shouldNotifyTurnCompletion(
      previousLive: previousLive,
      nextLive: liveEntryID,
      processEntryID: processEntryID,
      inWindow: window != nil
    ) {
      turnFeedback.notificationOccurred(.success)
    }
    if liveEntryID != nil && processEntryID.isEmpty && window != nil && previousLive != liveEntryID {
      turnFeedback.prepare()
    }
    if replyHaptics.armed, let liveEntryID, processEntryID.isEmpty, window != nil, !catchingUpEntries.contains(liveEntryID) {
      let length = projected.reduce(0) { $1.entryID == liveEntryID && $1.kind == "text" ? $0 + $1.text.utf8.count : $0 }
      let before = replyText?.entryID == liveEntryID ? replyText?.length ?? 0 : 0
      if length > before { replyHaptics.textGrew() }
      replyText = (liveEntryID, length)
    } else {
      replyText = nil
    }
    self.liveEntryID = liveEntryID
    let previous = rows
    let previousSnapshot = dataSource.snapshot()
    if !deferredRows.isEmpty, previousSnapshot.itemIdentifiers == projected.map(\.id),
       projected.allSatisfy({ previous[$0.id] == $0 }) {
      appliedSnapshotEpoch = max(appliedSnapshotEpoch, commitEpoch)
      applying = false
      scrollToTargetTurn()
      updateBottomButton()
      return
    }
    store.nonAnimatedRows = Set(projected.filter { catchingUpEntries.contains($0.entryID) }.map(\.id))
    prepareRowHeights(projected, previous: previous, animate: !folding && delivered == nil)
    for (id, height) in deliveryExits where rowHeights[id] == nil {
      rowHeights[id] = (height, 0, transcriptItemWidth)
    }
    retiringRows = previous
    rows = Dictionary(projected.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
    let settlingDelivery = hasPositionedContent && window != nil && !insertingHistory && catchingUpEntries.isEmpty
      && previous.values.contains { row in row.kind == "delivery" && rows[row.id] == nil && entryIDsToRetain.contains(row.entryID) }
    measurements = measurements.filter { retainedIDs.contains($0.key) }
    store.retain(retainedIDs)
    var snapshot = NSDiffableDataSourceSnapshot<String, String>()
    let diffableSections = Self.buildDiffableSections(for: projected)
    var nextSectionBounds: [String: (first: String, last: String)] = [:]
    nextSectionBounds.reserveCapacity(diffableSections.count)
    for section in diffableSections {
      snapshot.appendSections([section.sectionID])
      snapshot.appendItems(section.itemIDs, toSection: section.sectionID)
      if let first = section.itemIDs.first, let last = section.itemIDs.last {
        nextSectionBounds[section.sectionID] = (first: first, last: last)
      }
    }
    retiringPaSectionBounds = paSectionBounds
    paSectionBounds = nextSectionBounds
    let previousIDs = Set(previousSnapshot.itemIdentifiers)
    var toReload: [String] = []
    var toReconfigure: [String] = []
    for row in projected {
      guard previousIDs.contains(row.id), let old = previous[row.id], old != row else { continue }
      let changedCellKind = Self.cellKind(for: old) != Self.cellKind(for: row)
      let changedSection = previousSnapshot.sectionIdentifier(containingItem: row.id) != snapshot.sectionIdentifier(containingItem: row.id)
      if changedCellKind || changedSection {
        toReload.append(row.id)
      } else {
        toReconfigure.append(row.id)
      }
    }
    if !toReload.isEmpty { snapshot.reloadItems(toReload) }
    if !toReconfigure.isEmpty { snapshot.reconfigureItems(toReconfigure) }
    empty.isHidden = displayError != nil || (!tabClosed && !projected.isEmpty)
    let updateLayout = { [self] in
      // Queue/attachment removal changes the composer's intrinsic height and
      // therefore the scroll inset used to calculate the flight destination.
      self.layoutIfNeeded()
      self.collection.collectionViewLayout.invalidateLayout()
      self.collection.layoutIfNeeded()
      self.updateBottomInset()
      if !folding || !self.followsBottom { self.restoreAnchor(anchor) }
      if !self.followsBottom, let (id, offset) = anchor, let index = self.dataSource.indexPath(for: id), let frame = self.collection.layoutAttributesForItem(at: index)?.frame {
        self.historyAnchorError = max(self.historyAnchorError, abs(frame.minY - self.collection.contentOffset.y - offset))
      }
      if self.followsBottom { self.scrollToBottom() }
      if !projected.isEmpty { self.hasPositionedContent = true }
      if !self.rowHeights.isEmpty { self.startMotion() }
      self.updateBottomButton()
      self.deliverPendingContent()
    }
    let finish = { [weak self] in
      // UIKit may invoke snapshot completion before its apply call returns.
      DispatchQueue.main.async { [weak self] in
        guard let self else { return }
        if folding { ChatContextViewProbe.checkHitTesting() }
        self.recordHistoryCommit()
        self.streamPerformanceProbe?.commit(milliseconds: (CACurrentMediaTime() - commitStart) * 1000)
        self.appliedSnapshotEpoch = max(self.appliedSnapshotEpoch, commitEpoch)
        self.applying = false
        self.retiringRows.removeAll()
        self.retiringPaSectionBounds.removeAll()
        self.scrollToEditedMessage()
        self.scrollToTargetTurn()
        self.catchingUpEntries.removeAll()
        self.store.nonAnimatedRows.removeAll()
        self.updateDeferredStreams()
        self.refreshFind()
        self.updateHistoryHeader()
        self.syncShareSelectionToolbar()
        self.refreshVisibleShareSelections()
        self.prefetchHistoryIfNeeded()
        self.deliverPendingContent()
        if let tail = projected.last(where: { $0.streaming }) {
          self.renderTailLength = self.store.tailLength(id: tail.id)
        }
        if self.needsApply || self.needsTextRefresh {
          self.drainChatUpdates()
        } else if self.imagePreviewFollowsTranscript {
          self.imagePreview?.updateItems(ChatImageGallery.items(from: projected))
        }
      }
    }
    if folding && !UIAccessibility.isReduceMotionEnabled {
      UIView.animate(withDuration: 0.22, delay: 0, options: [.curveEaseInOut]) {
        self.dataSource.apply(snapshot, animatingDifferences: true, completion: finish)
        updateLayout()
      }
    } else if folding || (settlingDelivery && UIAccessibility.isReduceMotionEnabled) {
      UIView.transition(with: collection, duration: 0.12, options: [.transitionCrossDissolve]) {
        self.dataSource.apply(snapshot, animatingDifferences: false)
        updateLayout()
      } completion: { _ in finish() }
    } else if insertingHistory || !catchingUpEntries.isEmpty {
      // Resolve the viewport inside UIKit's update, before the first new frame.
      historyLayoutAnchor = anchor
      UIView.performWithoutAnimation {
        dataSource.apply(snapshot, animatingDifferences: true) {
          updateLayout()
          self.historyLayoutAnchor = nil
          finish()
        }
      }
    } else {
      dataSource.apply(snapshot, animatingDifferences: false) {
        updateLayout()
        finish()
      }
    }
  }

  private func recordTranscriptDecodeError(_ error: Error) {
    let code: String
    if let decoding = error as? DecodingError {
      switch decoding {
      case .typeMismatch: code = "decode_type_mismatch"
      case .keyNotFound: code = "decode_key_not_found"
      case .valueNotFound: code = "decode_value_not_found"
      case .dataCorrupted: code = "decode_data_corrupted"
      @unknown default: code = "decode_unknown"
      }
    } else if (error as NSError).domain == "LodyChat" {
      code = (error as NSError).code == 2 ? "duplicate_item_id" : "duplicate_entry_id"
    } else {
      code = "decode_unknown"
    }
    var fields = ["syncCode": code]
    if !imageSession.isEmpty { fields["session"] = DiagnosticsStore.correlation(imageSession) }
    DiagnosticsStore.shared.record("session-sync", "transcript_decode_failed", fields: fields)
  }

  private func recordDuplicateRowError(in projected: [ChatRow]) {
    var seen: Set<String> = []
    let duplicateKind = projected.first { !seen.insert($0.id).inserted }?.kind ?? "other"
    let normalizedKind = duplicateKind
      .lowercased()
      .map { ($0.isASCII && ($0.isLetter || $0.isNumber)) ? String($0) : "_" }
      .joined()
    let syncCode = DiagnosticsStore.syncCode("duplicate_row_" + normalizedKind) ?? "duplicate_row_other"
    var fields = ["syncCode": syncCode, "count": String(projected.count)]
    if !imageSession.isEmpty { fields["session"] = DiagnosticsStore.correlation(imageSession) }
    DiagnosticsStore.shared.record("session-sync", "transcript_duplicate_row", fields: fields)
  }

  func updateWorkDurationTimer(rows: [ChatRow]) {
    let needsTimer = window != nil
      && UIApplication.shared.applicationState == .active
      && ChatWorkDuration.needsTimer(rows)
    guard needsTimer else {
      workDurationTimer?.invalidate()
      workDurationTimer = nil
      return
    }
    guard workDurationTimer == nil else { return }
    let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated { self?.tickWorkDuration() }
    }
    timer.tolerance = 0.1
    workDurationTimer = timer
    RunLoop.main.add(timer, forMode: .common)
  }

  @discardableResult
  func tickWorkDuration(now: Double = Date().timeIntervalSince1970 * 1000) -> Bool {
    guard window != nil, !applying else { return false }
    let runningIDs = rows.values
      .filter { $0.kind == "duration" && $0.running && $0.workDurationMs != nil }
      .map(\.id)
    guard !runningIDs.isEmpty else {
      workDurationTimer?.invalidate()
      workDurationTimer = nil
      return false
    }
    var updatedAny = false
    for id in runningIDs {
      guard var row = rows[id] else { continue }
      let baseline: (projectedAt: Double, durationMs: Int)
      if let existing = workDurationBaselines[id] {
        baseline = existing
      } else {
        let fallback = (projectedAt: now, durationMs: row.workDurationMs ?? 0)
        workDurationBaselines[id] = fallback
        baseline = fallback
      }
      let nextMs = max(0, baseline.durationMs + Int(max(0, now - baseline.projectedAt)))
      let nextText = ChatWorkDuration.title(nextMs, running: true)
      let textChanged = row.text != nextText
      row.workDurationMs = nextMs
      row.text = nextText
      rows[id] = row
      if textChanged {
        updatedAny = true
        if let indexPath = dataSource?.indexPath(for: id),
           let cell = collection.cellForItem(at: indexPath) as? ChatCell {
          cell.updateDuration(row)
        }
      }
    }
    return updatedAny
  }
}

private func textColor(for row: ChatRow) -> UIColor {
  if row.kind == "chat_failed" { return .systemRed }
  // No warning orange in a conversation (failed steps look like any other).
  if row.kind == "changes" || row.kind == "file" || (row.kind == "summary" && row.running) { return .lodyAccent }
  if row.kind == "user" { return .label }
  return .secondaryLabel
}

extension LodyChatView {
  /// Keep the displayed boundary by entry ID so live appends do not evict history.
  /// Only the next page is measured; UIKit text measurement stays on main.
  func prepareHistory(_ projected: [ChatRow]) -> [ChatRow] {
    historyPreparation?.cancel()
    historyPreparation = nil
    let entryIDs = projected.reduce(into: [String]()) { ids, row in
      if ids.last != row.entryID { ids.append(row.entryID) }
    }
    historyFirstID = entryIDs.first
    guard !entryIDs.isEmpty else {
      historyStartID = nil
      historyTargetID = nil
      preparingHistory = false
      hasEarlierHistory = remoteHasEarlierHistory
      hasPagedHistory = remoteHasEarlierHistory
      return projected
    }
    let retainedStart = historyStartID.flatMap { entryIDs.firstIndex(of: $0) }
    var start = retainedStart ?? max(0, entryIDs.count - 50)
    if !targetTurnID.isEmpty,
       let targetIndex = entryIDs.firstIndex(of: targetTurnID),
       targetIndex < start {
      start = targetIndex
    }
    historyStartID = entryIDs[start]
    hasEarlierHistory = start > 0 || remoteHasEarlierHistory
    hasPagedHistory = hasEarlierHistory || (retainedStart != nil && hasPagedHistory)
    let width = transcriptItemWidth
    if width != historyWidth {
      preparedHistory.removeAll()
      historyWidth = width
    }
    if preparingHistory {
      let target = min(start, historyTargetID.flatMap { entryIDs.firstIndex(of: $0) } ?? max(0, start - 50))
      historyTargetID = entryIDs[target]
      let page = Set(entryIDs[target..<start])
      let remaining = projected.filter { page.contains($0.entryID) && preparedHistory[$0.id] != $0 }
      if remaining.isEmpty && !historyScrollIsMoving {
        historyStartID = historyTargetID
        historyTargetID = nil
        preparingHistory = false
        preparedHistory.removeAll()
        hasEarlierHistory = target > 0 || remoteHasEarlierHistory
      } else if !remaining.isEmpty, window != nil {
        prepareHistorySlice(remaining, index: 0, width: width)
      }
    }
    let boundary = projected.firstIndex { $0.entryID == historyStartID } ?? 0
    return Array(projected[boundary...])
  }

  var historyScrollIsMoving: Bool {
    collection.isTracking || collection.isDecelerating || scrollingToTop
  }

  func commitPreparedHistory() {
    if preparingHistory { applyRows() }
  }

  func loadEarlierHistory() {
    guard hasEarlierHistory, !preparingHistory, !applying, window != nil else { return }
    if historyStartID == historyFirstID, remoteHasEarlierHistory {
      guard !remoteHistoryLoading else { return }
      onLoadEarlierHistory()
      return
    }
    pauseTracking()
    preparingHistory = true
    applyRows()
  }

  func prefetchHistoryIfNeeded() {
    guard !findPresented, !followsBottom, hasPositionedContent,
          collection.contentOffset.y + collection.adjustedContentInset.top < collection.bounds.height else { return }
    loadEarlierHistory()
  }

  func updateHistoryHeader() {
    for case let header as ChatHistoryHeader in collection.visibleSupplementaryViews(ofKind: UICollectionView.elementKindSectionHeader) {
      header.configure(loading: preparingHistory || remoteHistoryLoading, hasEarlier: hasEarlierHistory)
    }
  }

  private func prepareHistorySlice(_ rows: [ChatRow], index: Int, width: CGFloat) {
    let work = DispatchWorkItem { [weak self] in
      guard let self, self.window != nil else { return }
      self.historyPreparation = nil
      guard self.transcriptItemWidth == width else {
        self.applyRows()
        return
      }
      let started = CACurrentMediaTime()
      let deadline = started + 0.004
      var next = index
      // ponytail: one row can exceed the budget; block-level measurement is the
      // next step if individual huge messages dominate, rather than history size.
      repeat {
        let row = rows[next]
        let previousKind = next > 0 ? rows[next - 1].kind : nil
        _ = self.rowHeight(row, width: width, previousKind: previousKind)
        self.preparedHistory[row.id] = row
        next += 1
      } while next < rows.count && CACurrentMediaTime() < deadline
      self.historySliceTimes.append((CACurrentMediaTime() - started) * 1000)
      if next == rows.count {
        if !self.historyScrollIsMoving { self.applyRows() }
      } else {
        self.prepareHistorySlice(rows, index: next, width: width)
      }
    }
    historyPreparation = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.008, execute: work)
  }

  func recordHistoryCommit() {
    guard transcript.entries.first?.id == "perf-0", historyLoadStarted > 0 else { return }
    let elapsed = (CACurrentMediaTime() - historyLoadStarted) * 1000
    if historyFirstContent == 0, !rows.isEmpty {
      historyFirstContent = elapsed
      historyFirstRows = rows.count
    }
    if !preparingHistory, historyPages.last?["rows"] as? Int != rows.count {
      historyPages.append(["rows": rows.count, "firstEntry": historyStartID ?? "", "elapsedMs": elapsed])
    }
    guard !preparingHistory, !hasEarlierHistory, rows.count == 15_000 else { return }
    let report: [String: Any] = [
      "firstContentMs": historyFirstContent, "firstRows": historyFirstRows,
      "completeMs": elapsed, "rows": rows.count,
      "sliceMs": historySliceTimes, "pages": historyPages, "anchorError": historyAnchorError,
      "metric": "Native entries prop to layout completion; excludes JS fixture creation",
    ]
    if let data = try? JSONSerialization.data(withJSONObject: report, options: .sortedKeys) {
      try? data.write(to: FileManager.default.temporaryDirectory.appendingPathComponent("lody-chat-loading.json"), options: .atomic)
    }
    historyLoadStarted = 0
  }

  /// Builds contiguous diffable sections by `entryID` while guaranteeing globally unique section IDs
  /// even when `project.ts` has deduplicated duplicate history entry IDs as `a`, `a#1`, etc.
  static func buildDiffableSections(for projected: [ChatRow]) -> [(sectionID: String, itemIDs: [String])] {
    var runs: [(entryID: String, rows: [ChatRow])] = []
    var reservedIDs = Set<String>()
    for row in projected {
      reservedIDs.insert(row.entryID)
      if row.kind == "duration" {
        reservedIDs.insert(row.id)
      }
      if let last = runs.last, last.entryID == row.entryID {
        runs[runs.count - 1].rows.append(row)
      } else {
        runs.append((row.entryID, [row]))
      }
    }

    var emittedSectionIDs = Set<String>()
    var sectionOccurrences: [String: Int] = [:]
    var sections: [(sectionID: String, itemIDs: [String])] = []
    sections.reserveCapacity(runs.count + 1)

    func allocateSectionID(preferred: String, allowPreferredIfUnused: Bool, hintIndex: Int) -> String {
      if allowPreferredIfUnused && !emittedSectionIDs.contains(preferred) {
        emittedSectionIDs.insert(preferred)
        return preferred
      }
      var seq = max(1, hintIndex)
      var candidate = "\(preferred)##run\(seq)"
      while emittedSectionIDs.contains(candidate) || reservedIDs.contains(candidate) {
        seq += 1
        candidate = "\(preferred)##run\(seq)"
      }
      emittedSectionIDs.insert(candidate)
      return candidate
    }

    for run in runs {
      let id = run.entryID
      let entryRows = run.rows
      guard !entryRows.isEmpty else { continue }
      let occurrence = sectionOccurrences[id, default: 0]
      sectionOccurrences[id] = occurrence + 1
      if let duration = entryRows.firstIndex(where: { $0.kind == "duration" }) {
        // The local timer already occupies the reply section. Server takeover
        // replaces its contents without moving the timer across section insets.
        if duration > 0 {
          let headSectionID = allocateSectionID(
            preferred: id,
            allowPreferredIfUnused: occurrence == 0,
            hintIndex: occurrence
          )
          let headIds = entryRows[..<duration].map(\.id)
          sections.append((sectionID: headSectionID, itemIDs: headIds))
        }
        let replySectionID = allocateSectionID(
          preferred: entryRows[duration].id,
          allowPreferredIfUnused: true,
          hintIndex: occurrence
        )
        let tailIds = entryRows[duration...].map(\.id)
        sections.append((sectionID: replySectionID, itemIDs: tailIds))
      } else {
        let sectionID = allocateSectionID(
          preferred: id,
          allowPreferredIfUnused: occurrence == 0,
          hintIndex: occurrence
        )
        sections.append((sectionID: sectionID, itemIDs: entryRows.map(\.id)))
      }
    }
    return sections
  }
}
