import Foundation
import LodyCore

/// Injectable bridge for workspace Hebi8 PA runtime calls (`pa/*`).
/// Offline Debug previews and unit tests can replace `.live` with in-memory handlers.
@MainActor
struct PaService: Sendable {
  var ensure: @MainActor (RuntimeContract.PaEnsureParams) async throws -> RuntimeContract.PaEnsureResult
  var lineTree: @MainActor () async throws -> RuntimeContract.PaLineTreeResult
  var lineExpand: @MainActor (RuntimeContract.PaLineExpandParams) async throws -> RuntimeContract.PaLineExpandResult
  var linePin: @MainActor (RuntimeContract.PaLinePinParams) async throws -> RuntimeContract.PaLinePinResult
  var lineFold: @MainActor (RuntimeContract.PaLineFoldParams) async throws -> RuntimeContract.PaLineFoldResult
  var switchHost: @MainActor (RuntimeContract.PaSwitchHostParams) async throws -> RuntimeContract.PaSwitchHostResult
  var flushHold: @MainActor () async throws -> RuntimeContract.PaFlushHoldResult
  var updateSettings: @MainActor (RuntimeContract.PaSettingsPatch) async throws -> RuntimeContract.PaUpdateSettingsResult
  var react: @MainActor (RuntimeContract.PaReactParams) async throws -> RuntimeContract.PaReactResult

  static let live = PaService(
    ensure: { params in
      guard let runtime = DataRuntime.current else {
        throw DataRuntime.failure("not_ready", String(localized: "native.runtime.sessionNotSynced", bundle: .lody))
      }
      return try await runtime.perform(RuntimeContract.Calls.PaEnsure.self, params, timeout: 60)
    },
    lineTree: {
      guard let runtime = DataRuntime.current else {
        throw DataRuntime.failure("not_ready", String(localized: "native.runtime.sessionNotSynced", bundle: .lody))
      }
      return try await runtime.perform(RuntimeContract.Calls.PaLineTree.self, .init(), timeout: 30)
    },
    lineExpand: { params in
      guard let runtime = DataRuntime.current else {
        throw DataRuntime.failure("not_ready", String(localized: "native.runtime.sessionNotSynced", bundle: .lody))
      }
      return try await runtime.perform(RuntimeContract.Calls.PaLineExpand.self, params, timeout: 30)
    },
    linePin: { params in
      guard let runtime = DataRuntime.current else {
        throw DataRuntime.failure("not_ready", String(localized: "native.runtime.sessionNotSynced", bundle: .lody))
      }
      return try await runtime.perform(RuntimeContract.Calls.PaLinePin.self, params, timeout: 30)
    },
    lineFold: { params in
      guard let runtime = DataRuntime.current else {
        throw DataRuntime.failure("not_ready", String(localized: "native.runtime.sessionNotSynced", bundle: .lody))
      }
      return try await runtime.perform(RuntimeContract.Calls.PaLineFold.self, params, timeout: 120)
    },
    switchHost: { params in
      guard let runtime = DataRuntime.current else {
        throw DataRuntime.failure("not_ready", String(localized: "native.runtime.sessionNotSynced", bundle: .lody))
      }
      return try await runtime.perform(RuntimeContract.Calls.PaSwitchHost.self, params, timeout: 90)
    },
    flushHold: {
      guard let runtime = DataRuntime.current else {
        throw DataRuntime.failure("not_ready", String(localized: "native.runtime.sessionNotSynced", bundle: .lody))
      }
      return try await runtime.perform(RuntimeContract.Calls.PaFlushHold.self, .init(), timeout: 30)
    },
    updateSettings: { patch in
      guard let runtime = DataRuntime.current else {
        throw DataRuntime.failure("not_ready", String(localized: "native.runtime.sessionNotSynced", bundle: .lody))
      }
      return try await runtime.perform(RuntimeContract.Calls.PaUpdateSettings.self, .init(patch: patch), timeout: 30)
    },
    react: { params in
      guard let runtime = DataRuntime.current else {
        throw DataRuntime.failure("not_ready", String(localized: "native.runtime.sessionNotSynced", bundle: .lody))
      }
      return try await runtime.perform(RuntimeContract.Calls.PaReact.self, params, timeout: 30)
    }
  )
}
