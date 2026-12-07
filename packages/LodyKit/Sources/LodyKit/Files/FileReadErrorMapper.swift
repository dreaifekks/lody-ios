import Foundation

enum FileReadFailureStage: String, Sendable {
  case contentRpc = "file_content_rpc"
  case contentResponse = "file_content_response"
  case contentStore = "file_content_store"
  case contentDecode = "file_content_decode"
  case quickLookRpc = "quicklook_rpc"
  case quickLookParse = "quicklook_parse"
  case quickLookResponse = "quicklook_response"
  case quickLookPrepare = "quicklook_prepare"
}

enum FileReadErrorMapper {
  struct Classification: Equatable, Sendable {
    let code: String
    let localizationKey: String
  }

  /// All `FilePreviewV3ErrorCode` values returned by the machine's `file/preview` v3 RPC.
  static let previewErrorKeys: [String: String] = [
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

  /// Runtime and transport error codes that can surface when invoking `file/preview`.
  static let transportErrorKeys: [String: String] = [
    "machine_unavailable": "native.file.error.offline",
    "offline": "native.file.error.offline",
    "disconnected": "native.file.error.offline",
    "not_connected": "native.file.error.offline",
    "send_timeout": "native.file.error.timeout",
    "timeout": "native.file.error.timeout",
    "metadata_not_ready": "native.file.error.notReady",
    "not_ready": "native.file.error.notReady",
  ]

  static let fallbackKey = "native.file.error.read"

  /// Ordered from most specific to least specific so compound codes match before shorter tokens.
  private static let orderedErrorMatchers: [(token: String, code: String, key: String)] = [
    ("workspace_root_unavailable", "workspace_root_unavailable", "native.file.error.workspaceRootUnavailable"),
    ("unsupported_protocol", "unsupported_protocol", "native.file.error.unsupportedProtocol"),
    ("permission_denied", "permission_denied", "native.file.error.permissionDenied"),
    ("session_not_found", "session_not_found", "native.file.error.sessionNotFound"),
    ("path_not_allowed", "path_not_allowed", "native.file.error.pathNotAllowed"),
    ("machine_offline", "machine_offline", "native.file.error.offline"),
    ("file_not_found", "file_not_found", "native.file.error.notFound"),
    ("decode_error", "decode_error", "native.file.error.decode"),
    ("invalid_path", "invalid_path", "native.file.error.invalidPath"),
    ("transient_io", "transient_io", "native.file.error.transientIo"),
    ("not_a_file", "not_a_file", "native.file.error.notAFile"),
    ("too_large", "too_large", "native.file.error.tooLarge"),
    ("machine_unavailable", "machine_unavailable", "native.file.error.offline"),
    ("not_connected", "not_connected", "native.file.error.offline"),
    ("disconnected", "disconnected", "native.file.error.offline"),
    ("offline", "offline", "native.file.error.offline"),
    ("metadata_not_ready", "metadata_not_ready", "native.file.error.notReady"),
    ("not_ready", "not_ready", "native.file.error.notReady"),
    ("send_timeout", "send_timeout", "native.file.error.timeout"),
    ("timeouterror", "timeout", "native.file.error.timeout"),
    ("timeout", "timeout", "native.file.error.timeout"),
    ("timed out", "timeout", "native.file.error.timeout"),
  ]

  static func classify(code rawCode: String) -> Classification {
    let normalized = rawCode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if let key = previewErrorKeys[normalized] {
      return Classification(code: normalized, localizationKey: key)
    }
    if let key = transportErrorKeys[normalized] {
      return Classification(code: normalized, localizationKey: key)
    }
    let diagnosticCode = DiagnosticsStore.syncCode(normalized) ?? "unknown"
    return Classification(code: diagnosticCode, localizationKey: fallbackKey)
  }

  static func classify(error: Error) -> Classification {
    let nsError = error as NSError
    if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorTimedOut {
      return Classification(code: "timeout", localizationKey: "native.file.error.timeout")
    }
    let haystack = "\(error.localizedDescription) \(String(describing: error))".lowercased()
    for matcher in orderedErrorMatchers where containsToken(matcher.token, in: haystack) {
      return Classification(code: matcher.code, localizationKey: matcher.key)
    }
    return Classification(code: "unknown", localizationKey: fallbackKey)
  }

  static func message(for classification: Classification, bundle: Bundle = .lody) -> String {
    String(localized: String.LocalizationValue(classification.localizationKey), bundle: bundle)
  }

  static func message(forCode code: String, bundle: Bundle = .lody) -> String {
    message(for: classify(code: code), bundle: bundle)
  }

  static func message(forError error: Error, bundle: Bundle = .lody) -> String {
    message(for: classify(error: error), bundle: bundle)
  }

  /// Records structured file-preview failure metadata without logging file paths or contents.
  static func recordFailure(
    sessionId: String,
    stage: FileReadFailureStage,
    code: String,
    store: DiagnosticsStore = .shared
  ) {
    var fields: [String: String] = [
      "stage": stage.rawValue,
      "fileErrorCode": DiagnosticsStore.syncCode(code) ?? "unknown",
    ]
    if !sessionId.isEmpty {
      fields["session"] = DiagnosticsStore.correlation(sessionId)
    }
    store.record("file-preview", "read_failed", fields: fields)
  }

  private static func isIdentifierByte(_ byte: UInt8) -> Bool {
    (97...122).contains(byte) || (48...57).contains(byte) || byte == 95
  }

  private static func containsToken(_ token: String, in text: String) -> Bool {
    let textBytes = Array(text.utf8)
    let tokenBytes = Array(token.utf8)
    guard !tokenBytes.isEmpty, textBytes.count >= tokenBytes.count else { return false }
    let limit = textBytes.count - tokenBytes.count
    var index = 0
    while index <= limit {
      var matched = true
      for offset in 0..<tokenBytes.count where textBytes[index + offset] != tokenBytes[offset] {
        matched = false
        break
      }
      if matched {
        let beforeOk = index == 0 || !isIdentifierByte(textBytes[index - 1])
        let afterIndex = index + tokenBytes.count
        let afterOk = afterIndex == textBytes.count || !isIdentifierByte(textBytes[afterIndex])
        if beforeOk && afterOk { return true }
      }
      index += 1
    }
    return false
  }
}
