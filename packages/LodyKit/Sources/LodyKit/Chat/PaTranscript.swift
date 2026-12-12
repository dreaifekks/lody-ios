import Foundation
import LodyCore

/// Projects a Hebi8 PA conversation into a chronologically interleaved timeline
/// aligned with desktop v3 semantics (`pa-conversation-stream.tsx`):
/// - Internal `pa-fold:*` and `pa-react-*` turns are hidden.
/// - Non-human wakeups (`paWakeup.kind == "wakeup"`) render as minimal Option A centered capsules.
/// - `pa_fold_rollover` notices render as tappable fold dividers linked to the Context Node Tree.
/// - `lody_pa_say` calls (both streaming provisional and persisted authoritative, zero double-display)
///   split into independent bubbles at their real timestamps and interleave chronologically with
///   mid-round user messages.
/// - Consecutive same-side bubbles group for Telegram avatar merging and tight corner radii.
enum PaTranscript {
  /// Maximum gap between adjacent bubbles in the same visual Telegram group (5 minutes).
  static let groupGapMs: Double = 300_000

  struct ResolvedSay: Equatable {
    let itemId: String
    let say: ChatPaSay
  }

  /// Target ID for a specific part of a `lody_pa_say` call (matches shared `paSayPartTargetId`).
  static func partTargetId(spokeId: String, partIndex: Int) -> String {
    partIndex == 0 ? spokeId : "\(spokeId):\(partIndex)"
  }

  /// Deduplicates streaming provisional and authoritative persisted `lody_pa_say` items inside one assistant turn.
  static func resolveSayItems(from items: [ChatItem]) -> [ResolvedSay] {
    var authoritativeSpokeIds = Set<String>()
    var authoritativeItemIds = Set<String>()
    for item in items {
      guard let say = item.paSay, !say.isProvisional else { continue }
      authoritativeSpokeIds.insert(say.spokeId)
      authoritativeItemIds.insert(item.itemId)
    }
    var seenSpokeIds = Set<String>()
    var seenItemIds = Set<String>()
    var resolved: [ResolvedSay] = []
    for item in items {
      guard let say = item.paSay, !say.parts.isEmpty else { continue }
      if say.isProvisional {
        if authoritativeItemIds.contains(item.itemId) || authoritativeSpokeIds.contains(say.spokeId) {
          continue
        }
      }
      if !seenItemIds.insert(item.itemId).inserted { continue }
      if !say.isProvisional && !seenSpokeIds.insert(say.spokeId).inserted { continue }
      resolved.append(ResolvedSay(itemId: item.itemId, say: say))
    }
    return resolved
  }

  static func isHiddenInternalEntry(_ entry: ChatEntry) -> Bool {
    if entry.id.hasPrefix("pa-fold:") && entry.role != "system" { return true }
    if entry.userTurnId?.hasPrefix("pa-fold:") == true { return true }
    if entry.id.hasPrefix("pa-react-") { return true }
    if entry.paWakeup?.kind == "hidden_reaction" { return true }
    return false
  }

  static func formatShortTime(_ timestampMs: Double) -> String {
    guard timestampMs.isFinite, timestampMs > 0 else { return "" }
    let date = Date(timeIntervalSince1970: timestampMs / 1000)
    let components = Calendar.current.dateComponents([.hour, .minute], from: date)
    return String(format: "%02d:%02d", components.hour ?? 0, components.minute ?? 0)
  }

  /// Drops optimistic reaction overrides once server-persisted `paReactions` reflect the target state.
  static func reconcileOptimisticReactions(
    _ optimistic: [String: [String: Bool]],
    entries: [ChatEntry]
  ) -> [String: [String: Bool]] {
    guard !optimistic.isEmpty else { return optimistic }
    var serverByTarget: [String: Set<String>] = [:]
    for entry in entries {
      guard let reactions = entry.paReactions else { continue }
      for (targetId, emojis) in reactions {
        var set = serverByTarget[targetId] ?? []
        for emoji in emojis where !emoji.isEmpty {
          set.insert(emoji)
        }
        serverByTarget[targetId] = set
      }
    }
    var next: [String: [String: Bool]] = [:]
    for (targetId, overrides) in optimistic {
      let serverSet = serverByTarget[targetId] ?? []
      var remaining: [String: Bool] = [:]
      for (emoji, desiredActive) in overrides {
        if serverSet.contains(emoji) != desiredActive {
          remaining[emoji] = desiredActive
        }
      }
      if !remaining.isEmpty {
        next[targetId] = remaining
      }
    }
    return next
  }

  static func formatFoldDivider(_ meta: ChatItem.NoticeMeta?) -> String {
    guard let meta else {
      return String(localized: "pa.fold.divider.done", bundle: .lody)
    }
    let status = meta.status ?? "done"
    if status == "running" || status == "requested" || status == "sealing" {
      return String(localized: "pa.fold.divider.running", bundle: .lody)
    }
    if status == "failed" {
      return String(localized: "pa.fold.divider.failed", bundle: .lody)
    }
    if let before = meta.usedBefore, let after = meta.usedAfter,
       before.isFinite, after.isFinite, before > 0, after >= 0 {
      let style = FloatingPointFormatStyle<Double>.number.notation(.compactName).precision(.fractionLength(0...1))
      let range = "\(before.formatted(style)) -> \(after.formatted(style))"
      return String.localizedStringWithFormat(
        String(localized: "pa.fold.divider.doneTokens", bundle: .lody),
        range
      )
    }
    if let count = meta.foldedCount, count > 0 {
      return String.localizedStringWithFormat(
        String(localized: "pa.fold.divider.doneCount", bundle: .lody),
        count
      )
    }
    return String(localized: "pa.fold.divider.done", bundle: .lody)
  }

  /// Merges server-persisted user reactions, PA outbound `say.react` emojis, and optimistic local toggles.
  static func mergedReactions(
    targetId: String,
    serverReactions: [String: [String]]?,
    paOutbound: [String],
    optimistic: [String: [String: Bool]]
  ) -> [ChatPaReactionPill] {
    var order: [String] = []
    var userSet = Set<String>()
    var paSet = Set<String>()

    func touch(_ emoji: String) {
      guard !emoji.isEmpty else { return }
      if !order.contains(emoji) { order.append(emoji) }
    }

    if let list = serverReactions?[targetId] {
      for emoji in list where !emoji.isEmpty {
        touch(emoji)
        userSet.insert(emoji)
      }
    }
    for emoji in paOutbound where !emoji.isEmpty {
      touch(emoji)
      paSet.insert(emoji)
    }
    if let overrides = optimistic[targetId] {
      for (emoji, active) in overrides.sorted(by: { $0.key < $1.key }) where !emoji.isEmpty {
        if active {
          touch(emoji)
          userSet.insert(emoji)
        } else {
          userSet.remove(emoji)
        }
      }
    }

    var pills: [ChatPaReactionPill] = []
    for emoji in order {
      let fromUser = userSet.contains(emoji)
      let fromPa = paSet.contains(emoji)
      let count = (fromUser ? 1 : 0) + (fromPa ? 1 : 0)
      guard count > 0 else { continue }
      pills.append(ChatPaReactionPill(emoji: emoji, fromUser: fromUser, fromPa: fromPa, count: count))
    }
    return pills
  }

  struct Projection: Equatable {
    let rows: [ChatRow]
    let rawRowIds: [String]
    let duplicateRowIds: [String]
  }

  private struct TimelineUnit {
    let sortTimeMs: Double
    let entryOrder: Int
    let itemOrder: Int
    let row: ChatRow
  }

  private static func isInlineCardItem(_ item: ChatItem) -> Bool {
    item.isAttachment
      || item.type == "proposed_plan"
      || item.proposal != nil
      || item.isChatFailure
      || (item.type == "system_notice" && item.name == "agent_warning")
      || (item.type == "tool_call" && item.permission?.pending == true)
  }

  /// Projects PA entries into chronologically interleaved `ChatRow`s.
  static func rows(
    entries: [ChatEntry],
    config: ChatPaConfig,
    expandedWork: Set<String> = [],
    expandedThoughts: Set<String> = [],
    now: Double = Date().timeIntervalSince1970 * 1000,
    turnStartedAt: [String: Double] = [:]
  ) -> [ChatRow] {
    project(
      entries: entries,
      config: config,
      expandedWork: expandedWork,
      expandedThoughts: expandedThoughts,
      now: now,
      turnStartedAt: turnStartedAt
    ).rows
  }

  /// Projects PA entries and exposes pre-deduplication row IDs / collisions so unit tests can
  /// assert genuine row-ID uniqueness while production keeps Pass 4 safety deduplication.
  static func project(
    entries: [ChatEntry],
    config: ChatPaConfig,
    expandedWork: Set<String> = [],
    expandedThoughts: Set<String> = [],
    now: Double = Date().timeIntervalSince1970 * 1000,
    turnStartedAt: [String: Double] = [:]
  ) -> Projection {
    let expandedEntries = ChatEntry.showingCarriedPlans(entries)
    let visibleEntries = expandedEntries.filter { !isHiddenInternalEntry($0) }
    guard !visibleEntries.isEmpty else {
      return Projection(rows: [], rawRowIds: [], duplicateRowIds: [])
    }

    // Pass 1: Gather replied user turn IDs, PA outbound reactions, server reaction maps, and quote index.
    var repliedUserIds = Set<String>()
    var paOutboundByTarget: [String: [String]] = [:]
    var serverReactionsByTarget: [String: [String]] = [:]
    var quoteIndex: [String: (from: String, quote: String)] = [:]
    var lastHumanUserId: String?

    for entry in visibleEntries {
      if let reactions = entry.paReactions {
        for (targetId, emojis) in reactions {
          var existing = serverReactionsByTarget[targetId] ?? []
          for emoji in emojis where !existing.contains(emoji) {
            existing.append(emoji)
          }
          serverReactionsByTarget[targetId] = existing
        }
      }
      if entry.role == "user" {
        if entry.paWakeup?.kind != "wakeup" && !entry.isQueued && entry.deliveryKind != "continue" {
          lastHumanUserId = entry.id
          let (userText, _) = extractUserTextAndReferences(from: entry.items)
          if !userText.isEmpty {
            quoteIndex[entry.id] = (from: "user", quote: compactQuote(userText))
          }
        }
      } else if entry.role == "assistant" {
        if let userTurnId = entry.userTurnId, !userTurnId.isEmpty {
          repliedUserIds.insert(userTurnId)
        } else if let lastHumanUserId {
          repliedUserIds.insert(lastHumanUserId)
        }
        let resolvedSays = resolveSayItems(from: entry.items)
        if resolvedSays.isEmpty {
          if let firstText = entry.items.first(where: {
            $0.type == "text" && !($0.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
          })?.text?.trimmingCharacters(in: .whitespacesAndNewlines), !firstText.isEmpty {
            quoteIndex[entry.id] = (from: "pa", quote: compactQuote(firstText))
          }
        }
        for resolved in resolvedSays {
          for (partIdx, partText) in resolved.say.parts.enumerated() {
            let trimmed = partText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
              quoteIndex[partTargetId(spokeId: resolved.say.spokeId, partIndex: partIdx)] = (
                from: "pa",
                quote: compactQuote(trimmed)
              )
            }
          }
          if let react = resolved.say.react, !react.emoji.isEmpty {
            let target = [
              react.targetId,
              resolved.say.replyTo?.resolvedTargetId,
              entry.userTurnId,
              lastHumanUserId,
            ]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
            if let target {
              var existing = paOutboundByTarget[target] ?? []
              if !existing.contains(react.emoji) {
                existing.append(react.emoji)
              }
              paOutboundByTarget[target] = existing
            }
          }
        }
      }
    }

    // Pass 2: Assign monotonic base timestamps and decompose each entry into timeline units.
    var units: [TimelineUnit] = []
    var lastKnownTimeMs: Double = 0
    for (entryIndex, entry) in visibleEntries.enumerated() {
      let parsedStart = ChatWorkDuration.startMilliseconds(for: entry)
        ?? turnStartedAt[entry.id]
        ?? entry.endedAt
      let entryTimeMs: Double
      if let parsedStart, parsedStart.isFinite, parsedStart > 0 {
        entryTimeMs = parsedStart
        lastKnownTimeMs = max(lastKnownTimeMs, parsedStart)
      } else {
        lastKnownTimeMs += 10
        entryTimeMs = lastKnownTimeMs
      }

      if entry.role == "system" {
        var systemItemOrder = 0
        for item in entry.items {
          if item.type == "system_notice", item.name == "pa_fold_rollover" {
            let trigger = item.meta?.trigger ?? ""
            let status = item.meta?.status ?? ""
            if (trigger == "auto" || trigger == "recovery") && status == "interrupted" {
              continue
            }
            let row = ChatRow(
              id: "\(entry.id):\(item.itemId)",
              entryID: entry.id,
              kind: "pa_fold_divider",
              text: formatFoldDivider(item.meta),
              itemID: item.itemId,
              actionable: true,
              paFoldMeta: item.meta
            )
            units.append(TimelineUnit(sortTimeMs: entryTimeMs, entryOrder: entryIndex, itemOrder: systemItemOrder, row: row))
            systemItemOrder += 1
          }
        }
        if systemItemOrder == 0 {
          let fallback = ChatTranscript(entries: [entry], expandedWork: expandedWork, expandedThoughts: expandedThoughts)
            .rows(now: now, turnStartedAt: turnStartedAt)
            .filter { $0.kind != "meta" }
          for (idx, row) in fallback.enumerated() {
            units.append(TimelineUnit(sortTimeMs: entryTimeMs, entryOrder: entryIndex, itemOrder: idx, row: row))
          }
        }
        continue
      }

      if entry.role == "user" {
        if entry.isQueued { continue }
        if entry.deliveryKind == "continue", entry.delivery == nil, entry.status != "delivery_unknown" {
          let row = ChatRow(
            id: "\(entry.id):user",
            entryID: entry.id,
            kind: "continued",
            text: String(localized: "native.chat.message.continued", bundle: .lody),
            symbol: "play.circle"
          )
          units.append(TimelineUnit(sortTimeMs: entryTimeMs, entryOrder: entryIndex, itemOrder: 0, row: row))
          continue
        }
        if let wakeup = entry.paWakeup, wakeup.kind == "wakeup" {
          let summary = wakeup.summary?.trimmingCharacters(in: .whitespacesAndNewlines)
          let fallbackSummary = String(localized: "pa.wakeup.defaultSummary", bundle: .lody)
          let displaySummary = (summary?.isEmpty == false ? summary! : fallbackSummary)
          let row = ChatRow(
            id: "\(entry.id):pa-wakeup",
            entryID: entry.id,
            kind: "pa_wakeup",
            text: displaySummary,
            actionable: true,
            paWakeup: wakeup
          )
          units.append(TimelineUnit(sortTimeMs: entryTimeMs, entryOrder: entryIndex, itemOrder: 0, row: row))
          continue
        }

        let attachments = extractUserAttachments(from: entry.items)
        var itemOrder = 0
        if !attachments.isEmpty {
          let row = ChatRow(
            id: "\(entry.id):attachments",
            entryID: entry.id,
            kind: "attachments",
            text: "",
            attachments: attachments
          )
          units.append(TimelineUnit(sortTimeMs: entryTimeMs, entryOrder: entryIndex, itemOrder: itemOrder, row: row))
          itemOrder += 1
        }

        let (text, references) = extractUserTextAndReferences(from: entry.items)
        if !text.isEmpty || attachments.isEmpty {
          let delivery = resolvedUserDelivery(entry: entry, repliedUserIds: repliedUserIds)
          let reactions = mergedReactions(
            targetId: entry.id,
            serverReactions: serverReactionsByTarget,
            paOutbound: paOutboundByTarget[entry.id] ?? [],
            optimistic: config.optimisticReactions
          )
          let bubble = ChatPaBubbleData(
            isFromUser: true,
            targetId: entry.id,
            turnId: entry.id,
            spokeId: nil,
            partIndex: 0,
            displayName: String(localized: "pa.reply.authorYou", bundle: .lody),
            avatar: "",
            timeLabel: formatShortTime(entryTimeMs),
            timestampMs: entryTimeMs,
            delivery: delivery,
            replyTo: entry.paReplyTo,
            reactions: reactions,
            quickReactions: config.quickReactions,
            groupPosition: .single,
            style: config.style,
            streaming: false
          )
          let row = ChatRow(
            id: "\(entry.id):user",
            entryID: entry.id,
            kind: "pa_bubble",
            text: text,
            references: references,
            paBubble: bubble
          )
          units.append(TimelineUnit(sortTimeMs: entryTimeMs, entryOrder: entryIndex, itemOrder: itemOrder, row: row))
        }
        continue
      }

      if entry.role == "assistant" {
        let resolvedSays = resolveSayItems(from: entry.items)
        let sayItemIds = Set(resolvedSays.map(\.itemId))
        let hasWorkItems = entry.items.contains { item in
          if sayItemIds.contains(item.itemId) || item.isPaSay == true { return false }
          if isInlineCardItem(item) { return false }
          if item.type == "thought" { return true }
          if item.type == "tool_call"
            && item.operation == nil
            && (item.paDelegationCards?.isEmpty ?? true)
          {
            return true
          }
          if !resolvedSays.isEmpty && item.type == "text" { return true }
          return false
        }

        // Compute the timestamp anchor for the round's work strip.
        let earliestSayTimeMs = resolvedSays.compactMap(\.say.timestampMs).min()
        let workTimeMs: Double
        if let earliestSayTimeMs, earliestSayTimeMs > 0 {
          workTimeMs = min(entryTimeMs, earliestSayTimeMs - 1)
        } else {
          workTimeMs = entryTimeMs
        }

        var itemOrder = 0
        if hasWorkItems || entry.isRunning {
          let durationMs = ChatWorkDuration.milliseconds(for: entry, now: now, startOverride: entryTimeMs) ?? 0
          let title: String
          if entry.isRunning && durationMs < 1000 {
            title = String(localized: "pa.work.thinking", bundle: .lody)
          } else {
            title = ChatWorkDuration.title(durationMs, running: entry.isRunning)
          }
          var workRow = ChatRow(
            id: "\(entry.id):duration",
            entryID: entry.id,
            kind: "duration",
            text: title,
            processStartID: "__work__",
            actionable: hasWorkItems,
            running: entry.isRunning,
            workDurationMs: durationMs
          )
          workRow.disclosed = expandedWork.contains(entry.id)
          units.append(TimelineUnit(sortTimeMs: workTimeMs, entryOrder: entryIndex, itemOrder: itemOrder, row: workRow))
          itemOrder += 1

          if workRow.disclosed && hasWorkItems {
            let expandedRows = expandedProcessRows(
              for: entry,
              excludingSayItemIds: sayItemIds,
              includeDraftText: !resolvedSays.isEmpty,
              expandedThoughts: expandedThoughts,
              now: now
            )
            for processRow in expandedRows {
              units.append(TimelineUnit(sortTimeMs: workTimeMs, entryOrder: entryIndex, itemOrder: itemOrder, row: processRow))
              itemOrder += 1
            }
          }
        }

        // Emit each `lody_pa_say` part as an independent bubble at its real timestamp.
        var lastSayTimeMs = entryTimeMs
        for (sayIdx, resolved) in resolvedSays.enumerated() {
          let say = resolved.say
          let sayTimeMs: Double
          if let ts = say.timestampMs, ts.isFinite, ts > 0 {
            sayTimeMs = ts
            lastSayTimeMs = max(lastSayTimeMs, ts)
          } else {
            lastSayTimeMs += Double(sayIdx + 1)
            sayTimeMs = lastSayTimeMs
          }

          for (partIndex, partText) in say.parts.enumerated() {
            let trimmed = partText.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            let targetId = partTargetId(spokeId: say.spokeId, partIndex: partIndex)
            let reactions = mergedReactions(
              targetId: targetId,
              serverReactions: serverReactionsByTarget,
              paOutbound: paOutboundByTarget[targetId] ?? [],
              optimistic: config.optimisticReactions
            )
            let isLastPart = partIndex == say.parts.count - 1
            let resolvedReply: ChatPaReplyTo?
            if partIndex == 0, let ref = say.replyTo {
              switch ref {
              case .full(let full):
                resolvedReply = full
              case .targetId(let id):
                if let looked = quoteIndex[id] {
                  resolvedReply = ChatPaReplyTo(targetId: id, from: looked.from, linkedSessionId: nil, quote: looked.quote)
                } else {
                  resolvedReply = ChatPaReplyTo(targetId: id, from: "user", linkedSessionId: nil, quote: id)
                }
              }
            } else {
              resolvedReply = nil
            }
            let bubble = ChatPaBubbleData(
              isFromUser: false,
              targetId: targetId,
              turnId: entry.id,
              spokeId: say.spokeId,
              partIndex: partIndex,
              displayName: config.displayName,
              avatar: config.avatar,
              timeLabel: formatShortTime(sayTimeMs),
              timestampMs: sayTimeMs,
              delivery: nil,
              replyTo: resolvedReply,
              reactions: reactions,
              quickReactions: config.quickReactions,
              groupPosition: .single,
              style: config.style,
              streaming: say.streaming && isLastPart
            )
            // Key by entry + toolCall itemId + partIndex so streaming -> persisted
            // updates the exact same row in place with zero double-display.
            let row = ChatRow(
              id: "\(entry.id):pa-say:\(resolved.itemId):\(partIndex)",
              entryID: entry.id,
              kind: "pa_bubble",
              text: partText,
              itemID: resolved.itemId,
              streaming: say.streaming && isLastPart,
              paBubble: bubble
            )
            units.append(TimelineUnit(
              sortTimeMs: sayTimeMs + Double(partIndex) * 0.001,
              entryOrder: entryIndex,
              itemOrder: itemOrder,
              row: row
            ))
            itemOrder += 1
          }
        }

        // Emit native inline cards (operations, delegation cards, images, files, plans, proposals, failures, pending permissions).
        let cardTimeMs = max(lastSayTimeMs, entry.endedAt ?? entryTimeMs)
        var inlineCardItems: [ChatItem] = []
        for item in entry.items where !sayItemIds.contains(item.itemId) && item.isPaSay != true {
          if let operation = item.operation {
            for opRow in operation.rows(entryID: entry.id, itemID: item.itemId) {
              units.append(TimelineUnit(sortTimeMs: cardTimeMs, entryOrder: entryIndex, itemOrder: itemOrder, row: opRow))
              itemOrder += 1
            }
            continue
          }
          if let delegationCards = item.paDelegationCards, !delegationCards.isEmpty {
            let createdCards = delegationCards.enumerated().compactMap { cardIdx, card -> ChatOperationCard? in
              guard card.kind != "chat" else { return nil }
              return ChatOperationCard(
                id: "pa-deleg:\(cardIdx):\(card.sessionId)",
                kind: "created",
                sessionId: card.sessionId,
                label: card.title,
                status: card.status ?? "running",
                detail: card.resolvedDetail.isEmpty ? nil : card.resolvedDetail,
                reply: nil
              )
            }
            let replyCards = delegationCards.enumerated().compactMap { cardIdx, card -> ChatOperationCard? in
              guard card.kind == "chat" else { return nil }
              return ChatOperationCard(
                id: "pa-deleg:\(cardIdx):\(card.sessionId)",
                kind: "reply",
                sessionId: card.sessionId,
                label: card.title,
                status: card.status ?? "running",
                detail: card.resolvedDetail.isEmpty ? nil : card.resolvedDetail,
                reply: nil
              )
            }
            let presentation = ChatOperationPresentation(cards: createdCards + replyCards, notices: [])
            for opRow in presentation.rows(entryID: entry.id, itemID: item.itemId) {
              units.append(TimelineUnit(sortTimeMs: cardTimeMs, entryOrder: entryIndex, itemOrder: itemOrder, row: opRow))
              itemOrder += 1
            }
            continue
          }
          if isInlineCardItem(item) {
            inlineCardItems.append(item)
          }
        }
        if !inlineCardItems.isEmpty {
          var cardEntry = entry
          cardEntry.items = inlineCardItems
          let cardRows = ChatTranscript(entries: [cardEntry])
            .rows(processEntryID: entry.id, processStartID: "__subagent__", now: now, turnStartedAt: turnStartedAt)
            .filter {
              $0.kind != "duration" && $0.kind != "meta"
                && $0.kind != "changesHeader" && $0.kind != "changes"
            }
          for cardRow in cardRows {
            units.append(TimelineUnit(sortTimeMs: cardTimeMs, entryOrder: entryIndex, itemOrder: itemOrder, row: cardRow))
            itemOrder += 1
          }
        }
        if entry.finished {
          let files = (entry.fileDiffs ?? []).filter { !$0.path.isEmpty }
          if !files.isEmpty {
            let add = files.reduce(0) { $0 + ($1.add ?? 0) }
            let del = files.reduce(0) { $0 + ($1.del ?? 0) }
            var header = ChatRow(
              id: entry.id + ":changes",
              entryID: entry.id,
              kind: "changesHeader",
              text: String.localizedStringWithFormat(
                String(localized: "native.chat.transcript.fileCount", bundle: .lody),
                files.count
              ),
              actionable: true,
              fileDiff: ChatFileDiff(path: "", add: add, del: del, status: nil)
            )
            header.group = "only"
            units.append(TimelineUnit(sortTimeMs: cardTimeMs, entryOrder: entryIndex, itemOrder: itemOrder, row: header))
            itemOrder += 1
          }
        }

        // Fallback: if this assistant turn produced 0 `lody_pa_say` calls, display visible text items directly.
        if resolvedSays.isEmpty {
          let textItems = entry.items.filter {
            $0.type == "text" && !($0.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
          }
          for (idx, item) in textItems.enumerated() {
            let textValue = item.text ?? ""
            let fallbackTime: Double
            if let endedAt = entry.endedAt, endedAt.isFinite, endedAt > 0 {
              fallbackTime = endedAt
            } else if entry.finished {
              fallbackTime = entryTimeMs
            } else {
              fallbackTime = max(entryTimeMs + 1, now)
            }
            let isStreaming = entry.isRunning && item.itemId == entry.textTailID
            let targetId = idx == 0 ? entry.id : "\(entry.id):\(item.itemId)"
            let reactions = mergedReactions(
              targetId: targetId,
              serverReactions: serverReactionsByTarget,
              paOutbound: paOutboundByTarget[targetId] ?? [],
              optimistic: config.optimisticReactions
            )
            let bubble = ChatPaBubbleData(
              isFromUser: false,
              targetId: targetId,
              turnId: entry.id,
              spokeId: nil,
              partIndex: idx,
              displayName: config.displayName,
              avatar: config.avatar,
              timeLabel: formatShortTime(fallbackTime),
              timestampMs: fallbackTime,
              delivery: nil,
              replyTo: nil,
              reactions: reactions,
              quickReactions: config.quickReactions,
              groupPosition: .single,
              style: config.style,
              streaming: isStreaming
            )
            let row = ChatRow(
              id: "\(entry.id):\(item.itemId)",
              entryID: entry.id,
              kind: "pa_bubble",
              text: textValue,
              itemID: item.itemId,
              streaming: isStreaming,
              paBubble: bubble
            )
            units.append(TimelineUnit(
              sortTimeMs: fallbackTime + Double(idx) * 0.001,
              entryOrder: entryIndex,
              itemOrder: itemOrder,
              row: row
            ))
            itemOrder += 1
          }
        }
      }
    }

    // Pass 3: True chronological sort across rounds & mid-round user turns.
    units.sort { lhs, rhs in
      if lhs.sortTimeMs != rhs.sortTimeMs { return lhs.sortTimeMs < rhs.sortTimeMs }
      if lhs.entryOrder != rhs.entryOrder { return lhs.entryOrder < rhs.entryOrder }
      return lhs.itemOrder < rhs.itemOrder
    }

    // Pass 4: Deduplicate row IDs deterministically and compute Telegram consecutive bubble groups.
    let rawRowIds = units.map(\.row.id)
    var seenRowIds = Set<String>()
    var duplicateRowIds: [String] = []
    var rows: [ChatRow] = []
    rows.reserveCapacity(units.count)
    for unit in units {
      if seenRowIds.insert(unit.row.id).inserted {
        rows.append(unit.row)
      } else {
        duplicateRowIds.append(unit.row.id)
      }
    }
    assignBubbleGroupPositions(&rows)
    return Projection(rows: rows, rawRowIds: rawRowIds, duplicateRowIds: duplicateRowIds)
  }

  /// Groups consecutive `pa_bubble` rows on the same side when their gap is within `groupGapMs`.
  static func assignBubbleGroupPositions(_ rows: inout [ChatRow]) {
    var index = 0
    while index < rows.count {
      guard rows[index].kind == "pa_bubble", let startBubble = rows[index].paBubble else {
        index += 1
        continue
      }
      var end = index
      var prevTime = startBubble.timestampMs
      while end + 1 < rows.count,
            rows[end + 1].kind == "pa_bubble",
            let nextBubble = rows[end + 1].paBubble,
            nextBubble.isFromUser == startBubble.isFromUser,
            nextBubble.style == startBubble.style,
            abs(nextBubble.timestampMs - prevTime) <= groupGapMs {
        prevTime = nextBubble.timestampMs
        end += 1
      }
      if index == end {
        rows[index].paBubble?.groupPosition = .single
      } else {
        rows[index].paBubble?.groupPosition = .first
        if end - index > 1 {
          for mid in (index + 1)..<end {
            rows[mid].paBubble?.groupPosition = .middle
          }
        }
        rows[end].paBubble?.groupPosition = .last
      }
      index = end + 1
    }
  }

  private static func compactQuote(_ text: String) -> String {
    let collapsed = text
      .components(separatedBy: .whitespacesAndNewlines)
      .filter { !$0.isEmpty }
      .joined(separator: " ")
    if collapsed.count <= 140 { return collapsed }
    return String(collapsed.prefix(139)) + "..."
  }

  private static func resolvedUserDelivery(entry: ChatEntry, repliedUserIds: Set<String>) -> String {
    let raw = entry.paDelivery
    let consumed = ["handled", "completed", "done"].contains(entry.status)
      || (repliedUserIds.contains(entry.id) && entry.status != "pending")
    if raw == "holding" {
      return consumed ? "delivered" : "holding"
    }
    if raw == "queued_mid_round" {
      return consumed ? "delivered" : "queued_mid_round"
    }
    if let raw, !raw.isEmpty { return raw }
    if entry.status == "pending" { return "delivered" }
    return "delivered"
  }

  private static func extractUserAttachments(from items: [ChatItem]) -> [ChatMessageAttachment] {
    items.compactMap { item in
      if let image = item.image, item.type == "image" {
        return ChatMessageAttachment(
          id: image.id, fileName: image.fileName, image: image,
          storageSessionId: image.storageSessionId, transport: image.transport,
          sizeBytes: image.sizeBytes, mimeType: image.mimeType,
          machineId: image.machineId, sha256: image.sha256
        )
      }
      if item.type == "file" { return item.file?.shownAsImage }
      if item.type == "local_attachment" { return item.file }
      return nil
    }
  }

  private static func extractUserTextAndReferences(from items: [ChatItem]) -> (String, [ChatTextReference]) {
    var text = ""
    var references: [ChatTextReference] = []
    for item in items where item.type == "text" {
      guard let value = item.text else { continue }
      if !text.isEmpty { text += "\n\n" }
      let offset = (text as NSString).length
      for reference in item.references ?? [] {
        var shifted = reference
        shifted.start += offset
        shifted.end += offset
        references.append(shifted)
      }
      text += value
    }
    return (text, references)
  }

  private static func expandedProcessRows(
    for entry: ChatEntry,
    excludingSayItemIds: Set<String>,
    includeDraftText: Bool,
    expandedThoughts: Set<String>,
    now: Double
  ) -> [ChatRow] {
    var filtered = entry
    filtered.items = entry.items.filter { item in
      if excludingSayItemIds.contains(item.itemId) || item.isPaSay == true { return false }
      if !includeDraftText && item.type == "text" { return false }
      if item.operation != nil || !(item.paDelegationCards?.isEmpty ?? true) { return false }
      if isInlineCardItem(item) { return false }
      return true
    }
    guard !filtered.items.isEmpty else { return [] }
    return ChatTranscript(entries: [filtered], expandedWork: [entry.id], expandedThoughts: expandedThoughts)
      .rows(processEntryID: entry.id, processStartID: "__subagent__", now: now)
      .filter { $0.kind != "duration" && $0.kind != "meta" }
  }
}
