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
    let itemIndex: Int
    let itemId: String
    let say: ChatPaSay
  }

  /// Target ID for a specific part of a `lody_pa_say` call (matches shared `paSayPartTargetId`).
  static func partTargetId(spokeId: String, partIndex: Int) -> String {
    partIndex == 0 ? spokeId : "\(spokeId):\(partIndex)"
  }

  private static func isPendingPermissionToolCall(_ item: ChatItem) -> Bool {
    item.type == "tool_call" && item.permission?.pending == true
  }

  /// Deduplicates streaming provisional and authoritative persisted `lody_pa_say` items inside one assistant turn.
  /// Pending-permission `lody_pa_say` calls are excluded until approved so their approval card is never swallowed.
  /// Any non-pending `item.paSay` resolved by Runtime (including empty-`parts` payloads whose `spokeId` matches
  /// `provisionalPaSaySpokeId`) counts as a valid logical say so internal draft text stays folded (1:1 with desktop).
  static func resolveSayItems(from items: [ChatItem]) -> [ResolvedSay] {
    var authoritativeSpokeIds = Set<String>()
    var authoritativeItemIds = Set<String>()
    for item in items {
      if isPendingPermissionToolCall(item) { continue }
      guard let say = item.paSay, !say.isProvisional else { continue }
      authoritativeSpokeIds.insert(say.spokeId)
      authoritativeItemIds.insert(item.itemId)
    }
    var seenSpokeIds = Set<String>()
    var seenItemIds = Set<String>()
    var resolved: [ResolvedSay] = []
    for (itemIndex, item) in items.enumerated() {
      if isPendingPermissionToolCall(item) { continue }
      guard let say = item.paSay else { continue }
      if say.isProvisional {
        if authoritativeItemIds.contains(item.itemId) || authoritativeSpokeIds.contains(say.spokeId) {
          continue
        }
      }
      if !seenItemIds.insert(item.itemId).inserted { continue }
      if !say.isProvisional && !seenSpokeIds.insert(say.spokeId).inserted { continue }
      resolved.append(ResolvedSay(itemIndex: itemIndex, itemId: item.itemId, say: say))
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

  static func isNonHumanUserEntry(_ entry: ChatEntry) -> Bool {
    if isHiddenInternalEntry(entry) { return true }
    if entry.isQueued { return true }
    if entry.deliveryKind == "continue" { return true }
    if let wakeupKind = entry.paWakeup?.kind, wakeupKind == "wakeup" || wakeupKind == "hidden_reaction" {
      return true
    }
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

  struct DuplicateDiagnostic: Equatable, Sendable {
    let rowId: String
    let entryId: String
    let itemId: String
    let keptKind: String
    let droppedKind: String
    let hasPendingPermission: Bool
  }

  struct Projection: Equatable {
    let rows: [ChatRow]
    let rawRowIds: [String]
    let duplicateRowIds: [String]
    let duplicateDiagnostics: [DuplicateDiagnostic]
  }

  private struct TimelineUnit {
    let sortTimeMs: Double
    let entryOrder: Int
    let itemOrder: Int
    let row: ChatRow
  }

  private struct FallbackTextGroup {
    let firstItemId: String
    var text: String
    let index: Int
    var containsTail: Bool
  }

  /// Matches `@lody/shared` `isPaNativeAssistantItem` + desktop `PaAssistantTurnView`:
  /// items that act as native timeline boundaries (splitting fallback text runs even when a
  /// native block such as an empty `plan` emits zero visible rows).
  private static func isFallbackBreakItem(_ item: ChatItem) -> Bool {
    if isPendingPermissionToolCall(item) { return true }
    if item.isPaSay == true { return false }
    if item.isAttachment { return true }
    if ["plan", "proposed_plan", "goal", "system_notice"].contains(item.type) {
      return true
    }
    if item.operation != nil && !item.hidesFromTranscript { return true }
    if !(item.paDelegationCards?.isEmpty ?? true) { return true }
    if item.type == "tool_call" && (item.kind == "switch_mode" || item.permission?.kind == "ask_user_question") {
      return true
    }
    if item.proposal != nil || item.isChatFailure { return true }
    return false
  }

  private static func isInlineSurfaceItem(_ item: ChatItem) -> Bool {
    if isPendingPermissionToolCall(item) { return true }
    if item.isPaSay == true { return false }
    if item.isAttachment { return true }
    if item.type == "proposed_plan" && !item.hidesFromTranscript { return true }
    if item.type == "plan" && !(item.entries ?? []).isEmpty { return true }
    if item.type == "goal" { return true }
    if item.operation != nil && !item.hidesFromTranscript { return true }
    if !(item.paDelegationCards?.isEmpty ?? true) { return true }
    if item.type == "tool_call" && (item.kind == "switch_mode" || item.permission?.kind == "ask_user_question") {
      return true
    }
    if item.proposal != nil || item.isChatFailure { return true }
    if item.type == "system_notice" && item.name == "agent_warning" && ChatNotice.warning(item.meta) != nil {
      return true
    }
    return false
  }

  private static func collectFallbackGroups(for entry: ChatEntry) -> [FallbackTextGroup] {
    var groups: [FallbackTextGroup] = []
    var currentGroup: FallbackTextGroup?
    var fallbackIndex = 0
    for item in entry.items {
      if item.type == "thought" || item.type == "subagent_task" || item.type == "available_commands" {
        continue
      }
      if item.type == "text" {
        let trimmed = (item.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { continue }
        let isTail = item.itemId == entry.textTailID
        if var existing = currentGroup {
          existing.text += "\n\n" + trimmed
          existing.containsTail = existing.containsTail || isTail
          currentGroup = existing
        } else {
          currentGroup = FallbackTextGroup(
            firstItemId: item.itemId,
            text: trimmed,
            index: fallbackIndex,
            containsTail: isTail
          )
          fallbackIndex += 1
        }
        continue
      }
      if isFallbackBreakItem(item) {
        if let open = currentGroup {
          groups.append(open)
          currentGroup = nil
        }
      }
    }
    if let open = currentGroup {
      groups.append(open)
    }
    return groups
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
      return Projection(rows: [], rawRowIds: [], duplicateRowIds: [], duplicateDiagnostics: [])
    }

    // Choose a synthetic row-ID namespace guaranteed disjoint from every actual `entry.id` and
    // `item.itemId` so real `ChatTranscript` item rows (`"\(entry.id):\(item.itemId)"`) can never
    // collide with PA-generated or derived rows (`duration`, `changes`, `say`, `fallback`, `fold`,
    // `operation`, `paDelegationCards`, `proposed_plan`, derived `:image:` rows).
    var syntheticPrefix = "__pa__"
    var prefixSeq = 1
    while visibleEntries.contains(where: { entry in
      entry.id.hasPrefix(syntheticPrefix)
        || entry.items.contains(where: { $0.itemId.hasPrefix(syntheticPrefix) })
    }) {
      syntheticPrefix = "__pa_\(prefixSeq)__"
      prefixSeq += 1
    }
    func syntheticRowId(_ entryId: String, kind: String, suffix: String = "") -> String {
      let base = "\(syntheticPrefix):\(entryId.utf8.count):\(entryId):\(kind)"
      return suffix.isEmpty ? base : "\(base):\(suffix)"
    }
    var realRowOwnerEntryById: [String: String] = [:]
    for entry in visibleEntries where entry.role == "user" && !entry.isQueued {
      realRowOwnerEntryById["\(entry.id):user"] = entry.id
      realRowOwnerEntryById["\(entry.id):pa-wakeup"] = entry.id
      realRowOwnerEntryById["\(entry.id):attachments"] = entry.id
    }
    func isolateCrossEntryRowId(_ row: ChatRow, entryId: String) -> ChatRow {
      if let owner = realRowOwnerEntryById[row.id], owner != entryId {
        return row.withID(syntheticRowId(entryId, kind: "item", suffix: "\(row.itemID.utf8.count):\(row.itemID):\(row.id)"))
      }
      realRowOwnerEntryById[row.id] = entryId
      return row
    }

    // Pass 1: Gather non-human user IDs (including hidden turns), server reaction maps,
    // replied user turn IDs, PA outbound reactions, and quote index.
    var nonHumanUserIds = Set<String>()
    var serverReactionsByTarget: [String: [String]] = [:]
    for entry in expandedEntries {
      if let reactions = entry.paReactions {
        for (targetId, emojis) in reactions {
          var existing = serverReactionsByTarget[targetId] ?? []
          for emoji in emojis where !existing.contains(emoji) {
            existing.append(emoji)
          }
          serverReactionsByTarget[targetId] = existing
        }
      }
      if entry.role == "user" && isNonHumanUserEntry(entry) {
        nonHumanUserIds.insert(entry.id)
      }
    }

    var repliedUserIds = Set<String>()
    var paOutboundByTarget: [String: [String]] = [:]
    var quoteIndex: [String: (from: String, quote: String)] = [:]
    var lastHumanUserId: String?

    for entry in visibleEntries {
      if entry.role == "user" {
        if !isNonHumanUserEntry(entry) {
          lastHumanUserId = entry.id
          let (userText, _) = extractUserTextAndReferences(from: entry.items)
          if !userText.isEmpty {
            quoteIndex[entry.id] = (from: "user", quote: compactQuote(userText))
          }
        } else if entry.paWakeup?.kind == "wakeup" {
          let (wakeText, _) = extractUserTextAndReferences(from: entry.items)
          let sourceText = !wakeText.isEmpty ? wakeText : (entry.paWakeup?.detail ?? entry.paWakeup?.summary ?? "")
          if !sourceText.isEmpty {
            quoteIndex[entry.id] = (from: "user", quote: compactQuote(sourceText))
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
          let fallbackGroups = collectFallbackGroups(for: entry)
          let allFallbackText = fallbackGroups.map(\.text).joined(separator: " ")
          if !allFallbackText.isEmpty {
            quoteIndex[entry.id] = (from: "pa", quote: compactQuote(allFallbackText))
          }
          for group in fallbackGroups where group.index > 0 {
            quoteIndex["\(entry.id)-fallback-\(group.index)"] = (from: "pa", quote: compactQuote(group.text))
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
            let owningHumanTurnId: String?
            if let uid = entry.userTurnId?.trimmingCharacters(in: .whitespacesAndNewlines),
               !uid.isEmpty,
               !nonHumanUserIds.contains(uid),
               !uid.hasPrefix("pa-react-"),
               !uid.hasPrefix("pa-fold:")
            {
              owningHumanTurnId = uid
            } else {
              owningHumanTurnId = nil
            }
            let target = [
              react.targetId,
              resolved.say.replyTo?.resolvedTargetId,
              owningHumanTurnId,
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
              id: syntheticRowId(entry.id, kind: "fold", suffix: item.itemId),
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
            let isolatedRow = isolateCrossEntryRowId(row, entryId: entry.id)
            units.append(TimelineUnit(sortTimeMs: entryTimeMs, entryOrder: entryIndex, itemOrder: idx, row: isolatedRow))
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
        let resolvedSaysByIndex = Dictionary(uniqueKeysWithValues: resolvedSays.map { ($0.itemIndex, $0) })
        let sayItemIds = Set(resolvedSays.map(\.itemId))
        let hasWorkItems = entry.items.contains { item in
          if isPendingPermissionToolCall(item) { return false }
          if sayItemIds.contains(item.itemId) || item.isPaSay == true { return false }
          if isFallbackBreakItem(item) { return false }
          if item.type == "thought" { return true }
          if item.type == "tool_call" { return true }
          if !resolvedSays.isEmpty && item.type == "text" {
            return !(item.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
          }
          return false
        }

        let pendingPlanSwitchItemId = entry.items.first {
          $0.type == "tool_call" && $0.kind == "switch_mode" && $0.permission?.pending == true
        }?.itemId ?? ""

        let workTimeMs = entryTimeMs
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
            id: syntheticRowId(entry.id, kind: "duration"),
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
              thoughtSummaryIdPrefix: syntheticRowId(entry.id, kind: "thought") + ":",
              now: now
            )
            for processRow in expandedRows {
              let isolatedRow = processRow.id.hasPrefix(syntheticPrefix)
                ? processRow
                : isolateCrossEntryRowId(processRow, entryId: entry.id)
              units.append(TimelineUnit(sortTimeMs: workTimeMs, entryOrder: entryIndex, itemOrder: itemOrder, row: isolatedRow))
              itemOrder += 1
            }
          }
        }

        // Helper to emit a single inline card / pending-permission / delegation / operation / plan item.
        func emitInlineCardItem(_ item: ChatItem, itemIndex: Int, at cardTimeMs: Double) {
          if isPendingPermissionToolCall(item) {
            var pendingItem = item
            pendingItem.operation = nil
            pendingItem.paDelegationCards = nil
            pendingItem.isPaSay = nil
            pendingItem.paSay = nil
            pendingItem.activityKind = nil
            var cardEntry = entry
            cardEntry.items = [pendingItem]
            let cardRows = ChatTranscript(entries: [cardEntry])
              .rows(processEntryID: entry.id, processStartID: "__subagent__", now: now, turnStartedAt: turnStartedAt)
              .filter {
                $0.kind != "duration" && $0.kind != "meta"
                  && $0.kind != "changesHeader" && $0.kind != "changes"
              }
            for cardRow in cardRows {
              let isolatedRow = isolateCrossEntryRowId(cardRow, entryId: entry.id)
              units.append(TimelineUnit(sortTimeMs: cardTimeMs, entryOrder: entryIndex, itemOrder: itemOrder, row: isolatedRow))
              itemOrder += 1
            }
            return
          }
          if item.isPaSay == true { return }
          if let operation = item.operation {
            for (opIdx, opRow) in operation.rows(entryID: entry.id, itemID: item.itemId).enumerated() {
              let isolatedRow = opRow.withID(
                syntheticRowId(
                  entry.id,
                  kind: "op",
                  suffix: "\(itemIndex):\(item.itemId.utf8.count):\(item.itemId):\(opIdx):\(opRow.id)"
                )
              )
              units.append(TimelineUnit(sortTimeMs: cardTimeMs, entryOrder: entryIndex, itemOrder: itemOrder, row: isolatedRow))
              itemOrder += 1
            }
            return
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
            for (opIdx, opRow) in presentation.rows(entryID: entry.id, itemID: item.itemId).enumerated() {
              let isolatedRow = opRow.withID(
                syntheticRowId(
                  entry.id,
                  kind: "deleg",
                  suffix: "\(itemIndex):\(item.itemId.utf8.count):\(item.itemId):\(opIdx):\(opRow.id)"
                )
              )
              units.append(TimelineUnit(sortTimeMs: cardTimeMs, entryOrder: entryIndex, itemOrder: itemOrder, row: isolatedRow))
              itemOrder += 1
            }
            return
          }
          if isInlineSurfaceItem(item) {
            var cardEntry = entry
            cardEntry.items = [item]
            let cardRows = ChatTranscript(entries: [cardEntry])
              .rows(processEntryID: entry.id, processStartID: "__subagent__", now: now, turnStartedAt: turnStartedAt)
              .filter {
                $0.kind != "duration" && $0.kind != "meta"
                  && $0.kind != "changesHeader" && $0.kind != "changes"
              }
            for (cardIdx, var cardRow) in cardRows.enumerated() {
              if cardRow.kind == "proposed_plan", cardRow.planIsLatest, !pendingPlanSwitchItemId.isEmpty {
                cardRow.planPermissionItemID = pendingPlanSwitchItemId
              }
              let isolatedRow: ChatRow
              if cardRow.kind == "proposed_plan" || cardRow.kind == "image" || cardRow.kind == "imageStack" {
                var rekeyed = cardRow.withID(
                  syntheticRowId(
                    entry.id,
                    kind: "surface",
                    suffix: "\(itemIndex):\(item.itemId.utf8.count):\(item.itemId):\(cardIdx):\(cardRow.id)"
                  )
                )
                if !rekeyed.stack.isEmpty {
                  rekeyed.stack = rekeyed.stack.enumerated().map { stackIdx, preview in
                    ChatImagePreviewItem(
                      id: syntheticRowId(
                        entry.id,
                        kind: "surfaceimg",
                        suffix: "\(itemIndex):\(item.itemId.utf8.count):\(item.itemId):\(stackIdx):\(preview.id)"
                      ),
                      image: preview.image,
                      localURI: preview.localURI,
                      remoteURL: preview.remoteURL
                    )
                  }
                }
                isolatedRow = rekeyed
              } else {
                isolatedRow = isolateCrossEntryRowId(cardRow, entryId: entry.id)
              }
              units.append(TimelineUnit(sortTimeMs: cardTimeMs, entryOrder: entryIndex, itemOrder: itemOrder, row: isolatedRow))
              itemOrder += 1
            }
          }
        }

        // Single logical-order traversal across `entry.items` sharing intra-turn `monotonicMs`
        // and `maxToolRecordedAtMs` (1:1 with desktop `collectPaAssistantTimelineUnits`).
        var monotonicMs = entryTimeMs
        var maxToolRecordedAtMs = entryTimeMs
        var openFallback: (group: FallbackTextGroup, atMs: Double)?
        var nextFallbackIndex = 0

        func flushOpenFallback() {
          guard let pending = openFallback else { return }
          openFallback = nil
          let group = pending.group
          let groupTimeMs = pending.atMs
          let isStreaming = entry.isRunning && group.containsTail
          let targetId = group.index == 0 ? entry.id : "\(entry.id)-fallback-\(group.index)"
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
            partIndex: group.index,
            displayName: config.displayName,
            avatar: config.avatar,
            timeLabel: formatShortTime(groupTimeMs),
            timestampMs: groupTimeMs,
            delivery: nil,
            replyTo: nil,
            reactions: reactions,
            quickReactions: config.quickReactions,
            groupPosition: .single,
            style: config.style,
            streaming: isStreaming,
            interactive: true
          )
          let row = ChatRow(
            id: syntheticRowId(entry.id, kind: "fallback", suffix: "\(group.index):\(group.firstItemId)"),
            entryID: entry.id,
            kind: "pa_bubble",
            text: group.text,
            itemID: group.firstItemId,
            streaming: isStreaming,
            paBubble: bubble
          )
          units.append(TimelineUnit(
            sortTimeMs: groupTimeMs,
            entryOrder: entryIndex,
            itemOrder: itemOrder,
            row: row
          ))
          itemOrder += 1
        }

        for (itemIdx, item) in entry.items.enumerated() {
          if item.type == "tool_call", let recMs = item.recordedAtMs, recMs.isFinite {
            maxToolRecordedAtMs = max(maxToolRecordedAtMs, recMs)
          }
          if item.type == "thought" || item.type == "subagent_task" || item.type == "available_commands" {
            continue
          }
          if item.type == "text" {
            let trimmed = (item.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if resolvedSays.isEmpty {
              let isTail = item.itemId == entry.textTailID
              if var current = openFallback {
                current.group.text += "\n\n" + trimmed
                current.group.containsTail = current.group.containsTail || isTail
                openFallback = current
              } else {
                let groupAtMs = max(monotonicMs, maxToolRecordedAtMs)
                monotonicMs = groupAtMs
                openFallback = (
                  group: FallbackTextGroup(
                    firstItemId: item.itemId,
                    text: trimmed,
                    index: nextFallbackIndex,
                    containsTail: isTail
                  ),
                  atMs: groupAtMs
                )
                nextFallbackIndex += 1
              }
            }
            continue
          }
          if let resolved = resolvedSaysByIndex[itemIdx] {
            let say = resolved.say
            let sayTs = (say.timestampMs != nil && say.timestampMs!.isFinite)
              ? say.timestampMs!
              : nil
            let recTs = (item.recordedAtMs != nil && item.recordedAtMs!.isFinite)
              ? item.recordedAtMs!
              : nil
            let candidateMs = sayTs ?? recTs ?? monotonicMs
            let sayTimeMs = max(candidateMs, monotonicMs)
            monotonicMs = sayTimeMs
            let sayInteractive = say.isInteractive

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
                streaming: say.streaming && isLastPart,
                interactive: sayInteractive
              )
              // Key inside synthetic PA namespace by entry + toolCall itemId + partIndex so streaming -> persisted
              // updates the exact same row in place with zero double-display and zero raw-ID collision.
              let row = ChatRow(
                id: syntheticRowId(entry.id, kind: "say", suffix: "\(resolved.itemId):\(partIndex)"),
                entryID: entry.id,
                kind: "pa_bubble",
                text: partText,
                itemID: resolved.itemId,
                streaming: say.streaming && isLastPart,
                paBubble: bubble
              )
              units.append(TimelineUnit(
                sortTimeMs: sayTimeMs,
                entryOrder: entryIndex,
                itemOrder: itemOrder,
                row: row
              ))
              itemOrder += 1
            }
            continue
          }
          if !isPendingPermissionToolCall(item) && item.isPaSay == true {
            continue
          }
          if isFallbackBreakItem(item) {
            flushOpenFallback()
            if isInlineSurfaceItem(item) {
              let cardTimeMs: Double
              if item.type == "tool_call", let recMs = item.recordedAtMs, recMs.isFinite {
                cardTimeMs = max(recMs, monotonicMs)
              } else {
                cardTimeMs = monotonicMs
              }
              monotonicMs = cardTimeMs
              emitInlineCardItem(item, itemIndex: itemIdx, at: cardTimeMs)
            }
            continue
          }
        }
        flushOpenFallback()

        if entry.finished {
          let cardTimeMs = max(monotonicMs, entry.endedAt ?? entryTimeMs)
          let files = (entry.fileDiffs ?? []).filter { !$0.path.isEmpty }
          if !files.isEmpty {
            let add = files.reduce(0) { $0 + ($1.add ?? 0) }
            let del = files.reduce(0) { $0 + ($1.del ?? 0) }
            var header = ChatRow(
              id: syntheticRowId(entry.id, kind: "changes"),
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
      }
    }

    // Pass 3: True chronological sort across rounds & mid-round user turns.
    units.sort { lhs, rhs in
      if lhs.sortTimeMs != rhs.sortTimeMs { return lhs.sortTimeMs < rhs.sortTimeMs }
      if lhs.entryOrder != rhs.entryOrder { return lhs.entryOrder < rhs.entryOrder }
      return lhs.itemOrder < rhs.itemOrder
    }

    // Pass 4: Deduplicate row IDs deterministically (never dropping a pending-permission row in
    // favor of a non-pending row), record collision diagnostics, and compute Telegram bubble groups.
    let rawRowIds = units.map(\.row.id)
    var seenRowIds = Set<String>()
    var keptRowsById: [String: ChatRow] = [:]
    var keptRowIndexById: [String: Int] = [:]
    var duplicateRowIds: [String] = []
    var duplicateDiagnostics: [DuplicateDiagnostic] = []
    var rows: [ChatRow] = []
    rows.reserveCapacity(units.count)
    for unit in units {
      if seenRowIds.insert(unit.row.id).inserted {
        keptRowIndexById[unit.row.id] = rows.count
        keptRowsById[unit.row.id] = unit.row
        rows.append(unit.row)
      } else {
        duplicateRowIds.append(unit.row.id)
        let kept = keptRowsById[unit.row.id]
        let keptIsPending = kept?.kind == "tool_call" && kept?.attention == true
        let incomingIsPending = unit.row.kind == "tool_call" && unit.row.attention
        let hasPending = keptIsPending || incomingIsPending
        if incomingIsPending && !keptIsPending, let prevIdx = keptRowIndexById[unit.row.id] {
          rows[prevIdx] = unit.row
          keptRowsById[unit.row.id] = unit.row
          duplicateDiagnostics.append(DuplicateDiagnostic(
            rowId: unit.row.id,
            entryId: unit.row.entryID,
            itemId: unit.row.itemID,
            keptKind: unit.row.kind,
            droppedKind: kept?.kind ?? "unknown",
            hasPendingPermission: true
          ))
        } else {
          duplicateDiagnostics.append(DuplicateDiagnostic(
            rowId: unit.row.id,
            entryId: unit.row.entryID,
            itemId: unit.row.itemID,
            keptKind: kept?.kind ?? "unknown",
            droppedKind: unit.row.kind,
            hasPendingPermission: hasPending
          ))
        }
      }
    }
    assignBubbleGroupPositions(&rows)
    return Projection(
      rows: rows,
      rawRowIds: rawRowIds,
      duplicateRowIds: duplicateRowIds,
      duplicateDiagnostics: duplicateDiagnostics
    )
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
    thoughtSummaryIdPrefix: String,
    now: Double
  ) -> [ChatRow] {
    var filtered = entry
    filtered.items = entry.items.filter { item in
      if isPendingPermissionToolCall(item) { return false }
      if excludingSayItemIds.contains(item.itemId) || item.isPaSay == true { return false }
      if !includeDraftText && item.type == "text" { return false }
      if isFallbackBreakItem(item) { return false }
      return true
    }
    guard !filtered.items.isEmpty else { return [] }
    let innerExpandedThoughts = Set(expandedThoughts.map { id -> String in
      if id.hasPrefix(thoughtSummaryIdPrefix) {
        return String(id.dropFirst(thoughtSummaryIdPrefix.count))
      }
      return id
    })
    return ChatTranscript(entries: [filtered], expandedWork: [entry.id], expandedThoughts: innerExpandedThoughts)
      .rows(processEntryID: entry.id, processStartID: "__subagent__", now: now)
      .filter { $0.kind != "duration" && $0.kind != "meta" }
      .enumerated()
      .map { rowIndex, source in
        if source.kind == "summary" {
          var row = source.withID(thoughtSummaryIdPrefix + source.id)
          row.disclosed = expandedThoughts.contains(row.id)
          return row
        }
        if source.kind == "image" || source.kind == "imageStack" {
          var row = source.withID("\(thoughtSummaryIdPrefix)img:\(rowIndex):\(source.id)")
          if !row.stack.isEmpty {
            row.stack = row.stack.enumerated().map { stackIdx, preview in
              ChatImagePreviewItem(
                id: "\(thoughtSummaryIdPrefix)imgitem:\(rowIndex):\(stackIdx):\(preview.id)",
                image: preview.image,
                localURI: preview.localURI,
                remoteURL: preview.remoteURL
              )
            }
          }
          return row
        }
        return source
      }
  }
}
