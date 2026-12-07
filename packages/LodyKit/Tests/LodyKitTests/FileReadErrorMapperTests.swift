import Foundation
import XCTest
@testable import LodyKit

final class FileReadErrorMapperTests: XCTestCase {
  private func makeError(_ description: String) -> NSError {
    NSError(domain: "LodyKit.FileReadErrorMapperTests", code: 1, userInfo: [NSLocalizedDescriptionKey: description])
  }

  func testAllFilePreviewV3ErrorCodesMapToSpecificLocalizedMessages() {
    let expected: [String: String] = [
      "too_large": "native.file.error.tooLarge",
      "file_not_found": "native.file.error.notFound",
      "permission_denied": "native.file.error.permissionDenied",
      "path_not_allowed": "native.file.error.pathNotAllowed",
      "decode_error": "native.file.error.decode",
      "machine_offline": "native.file.error.offline",
      "workspace_root_unavailable": "native.file.error.workspaceRootUnavailable",
      "session_not_found": "native.file.error.sessionNotFound",
      "not_a_file": "native.file.error.notAFile",
      "invalid_path": "native.file.error.invalidPath",
      "unsupported_protocol": "native.file.error.unsupportedProtocol",
      "transient_io": "native.file.error.transientIo",
    ]

    let generic = FileReadErrorMapper.message(forCode: "unrecognized_code")
    XCTAssertNotEqual(generic, FileReadErrorMapper.fallbackKey)

    for (code, expectedKey) in expected {
      let classified = FileReadErrorMapper.classify(code: code)
      XCTAssertEqual(classified.code, code, "Code should be preserved for \(code)")
      XCTAssertEqual(classified.localizationKey, expectedKey, "Wrong key for \(code)")

      let localized = FileReadErrorMapper.message(for: classified)
      XCTAssertFalse(localized.isEmpty, "Empty message for \(code)")
      XCTAssertNotEqual(localized, expectedKey, "Unresolved localization key \(expectedKey)")
      XCTAssertNotEqual(localized, generic, "Code \(code) fell back to generic read error")
    }

    // Trimming and case normalization on explicit error codes.
    XCTAssertEqual(
      FileReadErrorMapper.classify(code: "  MACHINE_OFFLINE \n"),
      .init(code: "machine_offline", localizationKey: "native.file.error.offline")
    )

    // Unknown and empty codes fall back to the generic read error while keeping safe diagnostic codes.
    XCTAssertEqual(
      FileReadErrorMapper.classify(code: "future_error_code"),
      .init(code: "future_error_code", localizationKey: "native.file.error.read")
    )
    XCTAssertEqual(
      FileReadErrorMapper.classify(code: "/Users/secret/path.md"),
      .init(code: "unknown", localizationKey: "native.file.error.read")
    )
    XCTAssertEqual(
      FileReadErrorMapper.classify(code: ""),
      .init(code: "unknown", localizationKey: "native.file.error.read")
    )
  }

  func testThrownErrorClassificationCoversOfflineTimeoutNotReadyAndEmbeddedPreviewCodes() {
    let offlineCases: [(String, String)] = [
      ("command_failed: machine_offline", "machine_offline"),
      ("command_failed: machine_unavailable", "machine_unavailable"),
      ("Machine is offline right now", "offline"),
      ("Peer disconnected unexpectedly", "disconnected"),
      ("Transport not_connected", "not_connected"),
    ]
    for (description, expectedCode) in offlineCases {
      let classified = FileReadErrorMapper.classify(error: makeError(description))
      XCTAssertEqual(classified.code, expectedCode, description)
      XCTAssertEqual(classified.localizationKey, "native.file.error.offline", description)
    }

    let timeoutCases: [(Error, String)] = [
      (makeError("send_timeout: Request timed out"), "send_timeout"),
      (makeError("command_failed: timeout"), "timeout"),
      (makeError("TimeoutError: signal aborted"), "timeout"),
      (makeError("The operation timed out."), "timeout"),
      (NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut), "timeout"),
    ]
    for (error, expectedCode) in timeoutCases {
      let classified = FileReadErrorMapper.classify(error: error)
      XCTAssertEqual(classified.code, expectedCode, "\(error)")
      XCTAssertEqual(classified.localizationKey, "native.file.error.timeout", "\(error)")
    }

    let notReadyCases: [(String, String)] = [
      ("command_failed: metadata_not_ready", "metadata_not_ready"),
      ("not_ready: The session is not synced yet", "not_ready"),
    ]
    for (description, expectedCode) in notReadyCases {
      let classified = FileReadErrorMapper.classify(error: makeError(description))
      XCTAssertEqual(classified.code, expectedCode, description)
      XCTAssertEqual(classified.localizationKey, "native.file.error.notReady", description)
    }

    for (code, expectedKey) in FileReadErrorMapper.previewErrorKeys {
      let classified = FileReadErrorMapper.classify(error: makeError("command_failed: \(code)"))
      XCTAssertEqual(classified.code, code, "Embedded preview code \(code)")
      XCTAssertEqual(classified.localizationKey, expectedKey, "Embedded preview key \(code)")
    }

    // Unrelated RPC rejections and unknown errors map to generic read failure without mislabeling.
    let unknownCases = [
      "Code Collab RPC owner session mismatch.",
      "Unexpected runtime failure",
      "custom_not_ready_token",
    ]
    for description in unknownCases {
      let classified = FileReadErrorMapper.classify(error: makeError(description))
      XCTAssertEqual(classified.code, "unknown", description)
      XCTAssertEqual(classified.localizationKey, "native.file.error.read", description)
    }
  }

  func testRecordFailurePersistsStructuredDiagnosticsWithoutLeakingSensitivePaths() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: "lody-file-error-diag-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let store = DiagnosticsStore(directory: root, process: .app)

    FileReadErrorMapper.recordFailure(
      sessionId: "sensitive-session-id-123",
      stage: .contentRpc,
      code: "metadata_not_ready",
      store: store
    )
    FileReadErrorMapper.recordFailure(
      sessionId: "sensitive-session-id-123",
      stage: .quickLookResponse,
      code: "/Users/alice/private-secret.md",
      store: store
    )
    store.flush()

    let exportURL = try store.export(since: 3600)
    defer { try? FileManager.default.removeItem(at: exportURL.deletingLastPathComponent()) }
    let text = try String(contentsOf: exportURL, encoding: .utf8)
    XCTAssertFalse(text.contains("sensitive-session-id-123"))
    XCTAssertFalse(text.contains("private-secret.md"))

    let records = try text.split(separator: "\n").filter { $0.hasPrefix("{") }.map {
      try XCTUnwrap(try JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])
    }
    XCTAssertEqual(records.count, 2)

    let firstFields = try XCTUnwrap(records[0]["fields"] as? [String: String])
    XCTAssertEqual(records[0]["category"] as? String, "file-preview")
    XCTAssertEqual(records[0]["event"] as? String, "read_failed")
    XCTAssertEqual(firstFields["stage"], "file_content_rpc")
    XCTAssertEqual(firstFields["fileErrorCode"], "metadata_not_ready")
    XCTAssertEqual(firstFields["session"], DiagnosticsStore.correlation("sensitive-session-id-123"))

    let secondFields = try XCTUnwrap(records[1]["fields"] as? [String: String])
    XCTAssertEqual(secondFields["stage"], "quicklook_response")
    XCTAssertEqual(secondFields["fileErrorCode"], "unknown")
  }
}
