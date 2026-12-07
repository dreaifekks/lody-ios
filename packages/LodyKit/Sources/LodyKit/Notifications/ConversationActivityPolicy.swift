import Foundation

/// Pure lifecycle policy for the conversation Live Activity, shared by production
/// reconciliation and deterministic native verification.
enum ConversationActivityPolicy {
  /// Proactively refresh an active Live Activity's `staleDate` once less than this
  /// much lifetime remains, so returning to the app renews it before iOS marks it stale.
  static let staleRefreshThreshold: TimeInterval = 900

  enum ActivityLifecycle: Equatable, Sendable {
    case active
    case stale
    case ended
    case dismissed
  }

  enum WorkspaceMode: Equatable, Sendable {
    case plaintext
    case e2ee
    case unknown
  }

  struct ExistingActivity: Equatable, Sendable {
    let id: String
    let activityId: String
    let workspaceId: String
    let lifecycle: ActivityLifecycle
    let workspaceMode: WorkspaceMode

    func belongsTo(userId: String) -> Bool {
      guard !userId.isEmpty else { return false }
      return activityId == "lody-conversations:v5:\(workspaceId):\(userId)"
    }
  }

  struct ReconcileContext: Equatable, Sendable {
    let supported: Bool
    let preferenceEnabled: Bool
    let systemAuthorized: Bool
    let userId: String
    let workspaceId: String
    let workspaceMode: WorkspaceMode
    let loading: Bool

    var expectedActivityId: String {
      "lody-conversations:v5:\(workspaceId):\(userId)"
    }
  }

  enum ExistingPlan: Equatable, Sendable {
    case disabled(endImmediately: [String])
    case deferReconcile(endImmediately: [String])
    case ready(keepId: String?, endImmediately: [String], endedSummaryIds: [String])
  }

  enum EndStrategy: Equatable, Sendable {
    case none
    case keepCompletedSummary
    case preserveEndedSummary
    case dismissImmediately
  }

  static func planExisting(
    _ activities: [ExistingActivity],
    context: ReconcileContext
  ) -> ExistingPlan {
    let globallyAllowed = context.supported
      && context.preferenceEnabled
      && context.systemAuthorized
      && !context.userId.isEmpty
      && context.workspaceMode != .e2ee
    guard globallyAllowed else {
      return .disabled(endImmediately: activities.map(\.id))
    }

    // While catalog scoping or workspace mode resolution is still in flight, never tear down
    // an existing same-user non-E2EE activity; still fence wrong-user or E2EE activities immediately.
    if context.loading || context.workspaceMode == .unknown {
      let forbidden = activities.compactMap { activity -> String? in
        guard activity.belongsTo(userId: context.userId), activity.workspaceMode != .e2ee else {
          return activity.id
        }
        return nil
      }
      return .deferReconcile(endImmediately: forbidden)
    }

    var keepId: String?
    var endImmediately: [String] = []
    var endedSummaryIds: [String] = []

    for activity in activities {
      let matchesExpected = activity.activityId == context.expectedActivityId
        && activity.workspaceMode != .e2ee
      guard matchesExpected else {
        endImmediately.append(activity.id)
        continue
      }
      switch activity.lifecycle {
      case .active, .stale:
        if keepId == nil {
          keepId = activity.id
        } else {
          endImmediately.append(activity.id)
        }
      case .ended:
        endedSummaryIds.append(activity.id)
      case .dismissed:
        break
      }
    }

    return .ready(
      keepId: keepId,
      endImmediately: endImmediately,
      endedSummaryIds: endedSummaryIds
    )
  }

  static func needsStaleRefresh(
    staleDate: Date?,
    now: Date,
    threshold: TimeInterval = staleRefreshThreshold
  ) -> Bool {
    guard let staleDate else { return true }
    return staleDate.timeIntervalSince(now) <= threshold
  }

  static func endStrategy(
    activeCount: Int,
    hasItems: Bool,
    hasActiveActivity: Bool
  ) -> EndStrategy {
    if activeCount > 0 && hasItems {
      return .none
    }
    if hasItems {
      return hasActiveActivity ? .keepCompletedSummary : .preserveEndedSummary
    }
    return .dismissImmediately
  }
}
