import Foundation

struct QueuedMessageAttachment: Codable, Equatable, Sendable {
  var editId: String
  var type: String
  var fileName: String?
  var imageId: String?
  var fileId: String?
  var mimeType: String?
  var sizeBytes: Int?
  var width: Double?
  var height: Double?
  var storageSessionId: String?
  var path: String?
  var lineNumber: Int?

  var displayName: String {
    if let fileName, !fileName.isEmpty { return fileName }
    if let path, !path.isEmpty {
      if let lineNumber { return "\(path):\(lineNumber)" }
      return path
    }
    return type
  }
}

struct QueuedMessageQuote: Codable, Equatable, Sendable {
  var id: String
  var text: String
  var comment: String?
}

struct DescribedQueuedRunConfig: Equatable {
  var agentLabel: String?
  var roleName: String?
  var modelLabel: String?
  var reasoningLabel: String?
  var modeLabel: String?
  var planOn = false
  var fastOn = false
}

struct QueuedMessageRunConfig: Equatable, Sendable {
  var modelId: String?
  var modeId: String?
  var effort: String?
  var configOptionValues: [String: String] = [:]
  var configOptionBools: [String: Bool] = [:]
  var hasAgentRoleId = false
  var agentRoleId: String?
  var agentRoleName: String?

  init() {}

  init(json: [String: Any]) {
    modelId = (json["modelId"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    modeId = (json["modeId"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    effort = (json["effort"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    if let raw = json["configOptionValues"] as? [String: Any] {
      for (key, value) in raw {
        if let flag = value as? Bool {
          configOptionBools[key] = flag
        } else if let text = value as? String, !text.isEmpty {
          configOptionValues[key] = text
        }
      }
    }
    if let rawRole = json["agentRoleId"] {
      hasAgentRoleId = true
      if let id = rawRole as? String, !id.isEmpty {
        agentRoleId = id
      } else {
        agentRoleId = nil
      }
    }
    agentRoleName = (json["agentRoleName"] as? String).flatMap { $0.isEmpty ? nil : $0 }
  }
}
