import Foundation
import LodyCore

/// Per-turn MCP selection state rendered by the composer's `+` menu.
struct ChatComposerMcpState: Equatable {
  var servers: [RuntimeContract.McpServerItem]
  var selectedIds: [String]
  var existingSession: Bool
  var disabled: Bool

  var hasServers: Bool { !servers.isEmpty }
  var selectedCount: Int { SessionMcpLogic.selectedCount(in: servers, selectedIds: selectedIds) }
}

/// Pure per-turn MCP selection rules matching Web `useSessionMcpSelection` and `workspace-mcp.ts`.
enum SessionMcpLogic {
  /// Normalize mobile's `projectId` into the key space returned by `McpCatalogResult.projectDefaults`.
  static func projectKey(projectId: String?) -> String? {
    guard let raw = projectId?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
    if raw.hasPrefix("github:") {
      let repo = raw.dropFirst(7).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      return repo.isEmpty ? nil : "github:\(repo)"
    }
    if raw.hasPrefix("group:") || raw.hasSuffix(":unassigned") {
      return nil
    }
    return raw
  }

  /// Resolve workspace or project default MCP server IDs for a new conversation or draft Tab.
  static func effectiveDefaults(catalog: RuntimeContract.McpCatalogResult, projectId: String?) -> [String] {
    let available = Set(catalog.servers.map(\.id))
    let raw: [String]
    if let key = projectKey(projectId: projectId), let projectIds = catalog.projectDefaults[key] {
      raw = projectIds
    } else {
      raw = catalog.servers.filter(\.enabledByDefault).map(\.id)
    }
    return deduplicated(raw).filter { available.contains($0) }
  }

  /// Resolve the active MCP selection for a composer.
  ///
  /// - Existing sessions retain their persisted selection (including `[]`) and never adopt new defaults.
  /// - New conversations and draft Tabs inherit project or workspace defaults unless overridden.
  static func resolveSelected(
    catalog: RuntimeContract.McpCatalogResult?,
    override: [String]?,
    persisted: [String]?,
    existingSession: Bool,
    projectId: String?
  ) -> [String] {
    let base: [String]
    if let override {
      base = override
    } else if let persisted {
      base = persisted
    } else if !existingSession, let catalog {
      base = effectiveDefaults(catalog: catalog, projectId: projectId)
    } else {
      base = []
    }
    let unique = deduplicated(base)
    guard let catalog else { return unique }
    if catalog.servers.isEmpty && !catalog.synced { return unique }
    let available = Set(catalog.servers.map(\.id))
    return unique.filter { available.contains($0) }
  }

  static func toggled(selectedIds: [String], serverId: String) -> [String] {
    if selectedIds.contains(serverId) {
      return selectedIds.filter { $0 != serverId }
    }
    return selectedIds + [serverId]
  }

  static func selectedCount(in servers: [RuntimeContract.McpServerItem], selectedIds: [String]) -> Int {
    let available = Set(servers.map(\.id))
    return Set(selectedIds).filter { available.contains($0) }.count
  }

  static func detail(for server: RuntimeContract.McpServerItem) -> (text: String, monospaced: Bool) {
    if let description = server.description?.trimmingCharacters(in: .whitespacesAndNewlines), !description.isEmpty {
      return (description, false)
    }
    if let summary = server.connectionSummary?.trimmingCharacters(in: .whitespacesAndNewlines), !summary.isEmpty {
      return (summary, true)
    }
    let transportLabel = server.transport == .http ? "Streamable HTTP" : "stdio"
    return (transportLabel, true)
  }

  static func menuLabel(selectedCount: Int) -> String {
    if selectedCount > 0 {
      return String.localizedStringWithFormat(String(localized: "session.mcp.loadCount", bundle: .lody), selectedCount)
    }
    return String(localized: "session.mcp.loadNone", bundle: .lody)
  }

  private static func deduplicated(_ ids: [String]) -> [String] {
    var seen = Set<String>()
    var result: [String] = []
    for raw in ids {
      let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      if !trimmed.isEmpty, seen.insert(trimmed).inserted {
        result.append(trimmed)
      }
    }
    return result
  }
}

extension Notification.Name {
  static let lodyMcpCatalogChanged = Notification.Name("lody.mcp-catalog-changed")
}
