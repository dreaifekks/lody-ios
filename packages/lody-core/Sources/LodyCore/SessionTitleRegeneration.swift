import Foundation

/// Availability and title normalization policy for AI-assisted session title regeneration.
public enum SessionTitleRegenerationPolicy {
  public static let capability = "sessionTitleRegeneration"
  public static let maxTitleLength = 200

  public enum Availability: Equatable, Sendable {
    case available
    case archived
    case offline
    case unsupported
  }

  public static func availability(
    archived: Bool,
    machineId: String,
    presenceStatus: String,
    capabilities: [String: Int]?
  ) -> Availability {
    if archived { return .archived }
    if machineId.isEmpty { return .unsupported }
    if presenceStatus == "offline" { return .offline }
    guard (capabilities?[capability] ?? 0) >= 1 else { return .unsupported }
    return .available
  }

  public static func sanitizedTitle(_ raw: String) -> String? {
    let normalized = raw
      .replacingOccurrences(of: #"[\r\n]+"#, with: " ", options: .regularExpression)
      .trimmingCharacters(in: .whitespacesAndNewlines)
    guard !normalized.isEmpty else { return nil }
    return String(normalized.prefix(maxTitleLength))
  }
}
