import Foundation
import LodyCore

extension Notification.Name {
  static let lodyTodayPageUpdated = Notification.Name("LodyTodayPageUpdated")
  static let lodyTodayDatesChanged = Notification.Name("LodyTodayDatesChanged")
}

extension DataRuntime {
  private func requireTodayPlaintextWorkspace() throws -> String {
    guard let workspace, WorkspaceModePins.shared.mode(workspace) == .plaintext else {
      throw WorkspaceContentError.blocked
    }
    return workspace
  }

  func todayListDates(userId: String) async throws -> RuntimeContract.TodayListDatesResult {
    let workspace = try requireTodayPlaintextWorkspace()
    return try await perform(RuntimeContract.Calls.TodayListDates.self, .init(workspaceId: workspace, userId: userId))
  }

  func todayOpenPage(
    userId: String,
    date: String,
    cachedSnapshotBase64: String? = nil
  ) async throws -> RuntimeContract.TodayPageSnapshotPayload {
    let workspace = try requireTodayPlaintextWorkspace()
    return try await perform(
      RuntimeContract.Calls.TodayOpenPage.self,
      .init(workspaceId: workspace, userId: userId, date: date, cachedSnapshotBase64: cachedSnapshotBase64)
    )
  }

  func todayClosePage(userId: String, date: String) {
    guard let workspace else { return }
    dispatch(RuntimeContract.Calls.TodayClosePage.self, .init(workspaceId: workspace, userId: userId, date: date))
  }

  func todayCloseAll() {
    dispatch(RuntimeContract.Calls.TodayCloseAll.self, .init())
  }

  func todayGetSubtree(
    userId: String,
    date: String,
    rootId: String
  ) async throws -> RuntimeContract.TodaySubtreePayload {
    let workspace = try requireTodayPlaintextWorkspace()
    return try await perform(
      RuntimeContract.Calls.TodayGetSubtree.self,
      .init(workspaceId: workspace, userId: userId, date: date, rootId: rootId)
    )
  }

  func todayCommand(
    userId: String,
    date: String,
    command: RuntimeContract.TodayCommand
  ) async throws -> RuntimeContract.TodayCommandResult {
    let workspace = try requireTodayPlaintextWorkspace()
    return try await perform(
      RuntimeContract.Calls.TodayCommand.self,
      .init(workspaceId: workspace, userId: userId, date: date, command: command)
    )
  }

  func todayExtract(
    userId: String,
    date: String,
    ids: [String],
    includeAncestors: Bool = false
  ) async throws -> RuntimeContract.TodayExtractResult {
    let workspace = try requireTodayPlaintextWorkspace()
    return try await perform(
      RuntimeContract.Calls.TodayExtract.self,
      .init(workspaceId: workspace, userId: userId, date: date, ids: ids, includeAncestors: includeAncestors)
    )
  }

  func todayAppendSession(
    userId: String,
    date: String,
    sessionId: String,
    cachedSnapshotBase64: String? = nil
  ) async throws -> RuntimeContract.TodayAppendSessionResult {
    let workspace = try requireTodayPlaintextWorkspace()
    return try await perform(
      RuntimeContract.Calls.TodayAppendSession.self,
      .init(
        workspaceId: workspace,
        userId: userId,
        date: date,
        sessionId: sessionId,
        cachedSnapshotBase64: cachedSnapshotBase64
      )
    )
  }
}
