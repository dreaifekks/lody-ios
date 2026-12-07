import Foundation

public enum AppLink: Equatable, Sendable {
  case session(workspace: String?, session: String)
  case today(workspace: String, userId: String, date: String)
  case share
  case page(String, [String: String])

  /// Top-level `lody.ai` paths that are never workspace slugs (mirrors `@lody/shared` `RESERVED_WORKSPACE_SLUGS`).
  private static let reservedWorkspaceSlugs: Set<String> = [
    "blog", "changelog", "docs", "es", "fr", "ja", "ko", "ru", "zh", "zh-hant",
    "account-deletion", "download", "home", "price", "privacy", "support", "terms",
    "app", "complete-email", "desktop", "device", "invite", "login", "workspace",
    "agent", "agents", "archive", "archives", "chat", "diff", "flock", "machine", "machines",
    "notification", "notifications", "project", "projects", "repositories", "repository",
    "repo", "repos", "session", "sessions", "setting", "settings", "task", "tasks",
    "thread", "threads", "workflow", "workflows",
    "account", "accounts", "admin", "auth", "billing", "callback", "callbacks", "console",
    "create", "dashboard", "delete", "edit", "email", "forgot-password", "inbox", "join",
    "logout", "magic-link", "me", "member", "members", "new", "oauth", "org", "orgs",
    "owner", "organization", "organizations", "password", "profile", "profiles", "recovery",
    "register", "reset-password", "root", "saml", "search", "sign-in", "sign-up", "signin",
    "signup", "sso", "team", "teams", "user", "users", "verify", "workspaces",
    "about", "affiliates", "article", "articles", "brand", "careers", "case-studies",
    "community", "contact", "customer", "customers", "demo", "doc", "documentation",
    "downloads", "enterprise", "faq", "features", "guide", "guides", "help", "jobs",
    "learn", "legal", "lody", "mobile", "news", "newsletter", "partner", "partners",
    "plans", "post", "posts", "press", "pricing", "privacy-policy", "product", "releases",
    "resources", "roadmap", "sales", "security", "solutions", "status", "terms-of-service",
    "tos", "update", "updates",
    "apple", "bitbucket", "cli", "discord", "git", "github", "gitlab", "google",
    "integrations", "linear", "notion", "slack",
    "api", "assets", "build", "cdn", "css", "debug", "dist", "events", "feed", "files",
    "fonts", "graphql", "health", "healthz", "hooks", "img", "images", "internal", "js",
    "mail", "media", "metrics", "ping", "private", "public", "rpc", "smtp", "sse",
    "static", "storage", "system", "trpc", "upload", "uploads", "version", "webhook",
    "webhooks", "websocket", "www", "ws",
    "401", "403", "404", "500", "502", "503", "ads", "app-ads",
    "apple-app-site-association", "favicon", "humans", "og-image", "robots",
    "security-txt", "sitemap", "well-known", ".well-known",
    "cn", "de", "en", "en-us", "id", "it", "nl", "pt", "pt-br", "vi", "zh-cn", "zh-hans",
  ]

  public static func parse(_ raw: String) -> AppLink? {
    guard raw.count <= 8192,
          !raw.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 || $0 == "\\" || CharacterSet.whitespacesAndNewlines.contains($0) })
    else { return nil }

    let lowered = raw.lowercased()
    if lowered.hasPrefix("https://") {
      return parseWebSessionURL(raw)
    }
    guard lowered.hasPrefix("lody://") else { return nil }
    let tail = String(raw.dropFirst(7))
    let path = String(tail.prefix { $0 != "?" && $0 != "#" })
    let pieces = path.split(separator: "/", omittingEmptySubsequences: false)
    let segments = pieces.first == "" ? Array(pieces.dropFirst()) : pieces

    if segments.count == 2, segments[0] == "session" {
      return parseCanonicalSessionLink(raw, rawSession: String(segments[1]))
    }
    if segments.count == 3, segments[1] == "sessions",
       let workspace = segment(String(segments[0])), let session = segment(String(segments[2])) {
      return .session(workspace: workspace, session: session)
    }
    if segments.count == 2, segments[0] == "share", UUID(uuidString: String(segments[1])) != nil { return .share }
    let query = URLComponents(string: raw)?.queryItems?.reduce(into: [String: String]()) { $0[$1.name] = $1.value ?? "" } ?? [:]
    if segments.count == 3, segments[0] == "today",
       let userId = canonicalEncodedSegment(String(segments[1])),
       let date = validTodayDate(String(segments[2])),
       let rawWorkspace = query["workspace"], let workspace = segment(rawWorkspace) {
      return .today(workspace: workspace, userId: userId, date: date)
    }
    if segments.count == 1, ["activity", "diagnostics", "debug"].contains(String(segments[0])) {
      return .page(String(segments[0]), query)
    }
    if segments.count == 2, segments[0] == "project", let id = segment(String(segments[1])) {
      return .page("project", ["projectId": id])
    }
    return nil
  }

  /// Parses `https://lody.ai/<workspaceSlug>/sessions/<sessionId>` (plus optional `?tab=session:<tabId>`).
  private static func parseWebSessionURL(_ raw: String) -> AppLink? {
    guard let components = URLComponents(string: raw),
          components.scheme?.lowercased() == "https",
          components.host?.lowercased() == "lody.ai",
          components.user == nil,
          components.password == nil,
          components.port == nil else { return nil }

    let rawPath = components.percentEncodedPath
    guard rawPath.hasPrefix("/") else { return nil }
    var trimmed = String(rawPath.dropFirst())
    if trimmed.hasSuffix("/") {
      trimmed.removeLast()
    }
    let segments = trimmed.split(separator: "/", omittingEmptySubsequences: false)
    guard segments.count == 3, segments[1] == "sessions" else { return nil }

    guard let workspace = segment(String(segments[0])),
          !reservedWorkspaceSlugs.contains(workspace.lowercased()) else { return nil }
    let routeSessionId = String(segments[2])
    guard safeIdentifier(routeSessionId) else { return nil }

    var targetSessionId = routeSessionId
    if let tab = components.queryItems?.first(where: { $0.name == "tab" })?.value {
      let normalized = tab.trimmingCharacters(in: .whitespacesAndNewlines)
      if normalized.hasPrefix("session:") {
        let candidate = String(normalized.dropFirst("session:".count))
        if safeIdentifier(candidate) {
          targetSessionId = candidate
        }
      }
    }
    return .session(workspace: workspace, session: targetSessionId)
  }

  /// Parses canonical `lody://session/<sessionId>[?workspace=<workspaceId>[&tab=<tabSessionId>]]`.
  private static func parseCanonicalSessionLink(_ raw: String, rawSession: String) -> AppLink? {
    guard !raw.contains("%"), !raw.contains("#"), safeIdentifier(rawSession),
          let components = URLComponents(string: raw),
          components.scheme?.lowercased() == "lody",
          components.host?.lowercased() == "session",
          components.user == nil,
          components.password == nil,
          components.port == nil,
          components.fragment == nil else { return nil }

    var workspaceId: String?
    var tabSessionId: String?
    for item in components.queryItems ?? [] {
      guard let value = item.value, safeIdentifier(value) else { return nil }
      switch item.name {
      case "workspace":
        guard workspaceId == nil else { return nil }
        workspaceId = value
      case "tab":
        guard tabSessionId == nil else { return nil }
        tabSessionId = value
      default:
        return nil
      }
    }
    return .session(workspace: workspaceId, session: tabSessionId ?? rawSession)
  }

  public static func validTodayDate(_ raw: String) -> String? {
    let parts = raw.split(separator: "-", omittingEmptySubsequences: false)
    guard parts.count == 3, parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
          let year = Int(parts[0]), let month = Int(parts[1]), let day = Int(parts[2]),
          (1...12).contains(month), (1...31).contains(day) else { return nil }
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT: 0)!
    let components = DateComponents(year: year, month: month, day: day)
    guard let date = calendar.date(from: components) else { return nil }
    let verified = calendar.dateComponents([.year, .month, .day], from: date)
    guard verified.year == year, verified.month == month, verified.day == day else { return nil }
    return raw
  }

  public static func encodeURIComponent(_ value: String) -> String {
    var out = ""
    let hex = Array("0123456789ABCDEF".utf8)
    for byte in value.utf8 {
      let unreserved = (byte >= 0x41 && byte <= 0x5A) // A-Z
        || (byte >= 0x61 && byte <= 0x7A) // a-z
        || (byte >= 0x30 && byte <= 0x39) // 0-9
        || byte == 0x2D || byte == 0x5F || byte == 0x2E || byte == 0x21
        || byte == 0x7E || byte == 0x2A || byte == 0x27 || byte == 0x28 || byte == 0x29
      if unreserved {
        out.append(Character(UnicodeScalar(byte)))
      } else {
        out.append("%")
        out.append(Character(UnicodeScalar(hex[Int(byte >> 4)])))
        out.append(Character(UnicodeScalar(hex[Int(byte & 0x0F)])))
      }
    }
    return out
  }

  private static func canonicalEncodedSegment(_ raw: String) -> String? {
    guard let decoded = raw.removingPercentEncoding, !decoded.isEmpty,
          decoded != ".", decoded != "..",
          !decoded.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 || $0 == "/" || $0 == "\\" }),
          encodeURIComponent(decoded) == raw else { return nil }
    return decoded
  }

  private static func segment(_ raw: String) -> String? {
    guard let value = raw.removingPercentEncoding, !value.isEmpty, value != ".", value != "..",
      !value.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 || $0 == "/" || $0 == "\\" }) else { return nil }
    return value
  }

  private static func safeIdentifier(_ raw: String) -> Bool {
    guard !raw.isEmpty, raw.count <= 200 else { return false }
    return raw.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }
  }
}

public enum NotificationNavigation {
  public struct Context {
    public var ready: Bool
    public var userId: String
    public var workspaces: [(id: String, slug: String?)]
    public var selectedId: String
    public var loading: Bool
    public var connected: Bool
    public var sessionIds: Set<String>
    public var e2eeWorkspaceIds: Set<String>

    public init(ready: Bool, userId: String, workspaces: [(String, String?)], selectedId: String,
                loading: Bool, connected: Bool, sessionIds: Set<String>,
                e2eeWorkspaceIds: Set<String> = []) {
      self.ready = ready; self.userId = userId; self.workspaces = workspaces; self.selectedId = selectedId
      self.loading = loading; self.connected = connected; self.sessionIds = sessionIds
      self.e2eeWorkspaceIds = e2eeWorkspaceIds
    }
  }

  public enum Failure: String, Sendable { case wrongAccount, unknownRoute, noWorkspace, sessionMissing, encryptedWorkspace }
  public enum Destination: Equatable, Sendable { case wait, discard(Failure), workspace(String), session(String) }

  public static func resolve(route: String, recipient: String?, context: Context) -> Destination {
    guard context.ready else { return .wait }
    guard !context.userId.isEmpty, (recipient == nil || recipient == context.userId) else { return .discard(.wrongAccount) }
    guard route.hasPrefix("/"), !route.contains("?"), !route.contains("#"),
      case .session(let slug, let session) = AppLink.parse("lody://" + route) else { return .discard(.unknownRoute) }
    return resolve(workspace: slug, session: session, recipient: recipient, context: context)
  }

  public static func resolve(workspace: String?, session: String, recipient: String?, context: Context) -> Destination {
    guard context.ready else { return .wait }
    guard !context.userId.isEmpty, (recipient == nil || recipient == context.userId) else { return .discard(.wrongAccount) }
    let targetWorkspaceId: String
    if let workspace {
      guard let matched = context.workspaces.first(where: {
        $0.id == workspace || ($0.slug?.caseInsensitiveCompare(workspace) == .orderedSame)
      }) else { return .discard(.noWorkspace) }
      targetWorkspaceId = matched.id
    } else {
      guard !context.selectedId.isEmpty else { return .wait }
      targetWorkspaceId = context.selectedId
    }
    if context.e2eeWorkspaceIds.contains(targetWorkspaceId) { return .discard(.encryptedWorkspace) }
    if targetWorkspaceId != context.selectedId { return .workspace(targetWorkspaceId) }
    if context.sessionIds.contains(session) { return .session(session) }
    if context.loading || !context.connected { return .wait }
    return .discard(.sessionMissing)
  }
}

public enum ShareInboxRouting {
  public enum Step: Equatable, Sendable { case discard, workspace(String), wait, deliver }

  public static func resolve(user: String, workspaces: [String], selected: String, loading: Bool,
                             entryUser: String, entryWorkspace: String) -> Step {
    guard user == entryUser, workspaces.contains(entryWorkspace) else { return .discard }
    if selected != entryWorkspace { return .workspace(entryWorkspace) }
    if loading { return .wait }
    return .deliver
  }
}
