import XCTest
@testable import LodyCore

final class AppRoutingTests: XCTestCase {
  func testSessionLinksDecodeSegmentsWithoutAllowingPathInjection() {
    XCTAssertEqual(AppLink.parse("lody://team/sessions/session%201"), .session(workspace: "team", session: "session 1"))
    for path in ["lody://team/sessions/a%2Fb", "lody://team/sessions/%2e%2e", "https://team/sessions/a", "lody://team/sessions/a/extra"] {
      XCTAssertNil(AppLink.parse(path), path)
    }
  }

  func testWebConversationURLsParseStrictlyAndRejectNonConversationRoutes() {
    XCTAssertEqual(
      AppLink.parse("https://lody.ai/my-team/sessions/sess_123"),
      .session(workspace: "my-team", session: "sess_123")
    )
    XCTAssertEqual(
      AppLink.parse("https://lody.ai/my-team/sessions/sess_123/"),
      .session(workspace: "my-team", session: "sess_123")
    )
    XCTAssertEqual(
      AppLink.parse("https://lody.ai/my-team/sessions/root_1?tab=session:child_2&utm_source=slack#msg"),
      .session(workspace: "my-team", session: "child_2")
    )
    XCTAssertEqual(
      AppLink.parse("https://lody.ai/my-team/sessions/root_1?tab=draft:abc"),
      .session(workspace: "my-team", session: "root_1")
    )
    XCTAssertEqual(
      AppLink.parse("https://LODY.AI/my-team/sessions/sess-1?pr=42"),
      .session(workspace: "my-team", session: "sess-1")
    )
    for rejected in [
      "http://lody.ai/my-team/sessions/sess_123",
      "https://www.lody.ai/my-team/sessions/sess_123",
      "https://lody.ai:443/my-team/sessions/sess_123",
      "https://user:pass@lody.ai/my-team/sessions/sess_123",
      "https://lody.ai/",
      "https://lody.ai/docs/sessions/sess_123",
      "https://lody.ai/zh/sessions/sess_123",
      "https://lody.ai/recovery/sessions/sess_123",
      "https://lody.ai/invite/abc",
      "https://lody.ai/my-team/today",
      "https://lody.ai/my-team/sessions/",
      "https://lody.ai/sessions/sess_123",
      "https://lody.ai/my-team/sessions/sess_123/extra",
      "https://lody.ai/my-team/sessions/a%2Fb",
      "https://lody.ai/my-team/sessions/..",
    ] {
      XCTAssertNil(AppLink.parse(rejected), rejected)
    }
  }

  func testCanonicalLodySessionLinksMatchDeepLinkSpec() {
    XCTAssertEqual(
      AppLink.parse("lody://session/s_1?workspace=ws_1"),
      .session(workspace: "ws_1", session: "s_1")
    )
    XCTAssertEqual(
      AppLink.parse("lody://session/s_1?workspace=ws_1&tab=s_2"),
      .session(workspace: "ws_1", session: "s_2")
    )
    XCTAssertEqual(
      AppLink.parse("lody://session/s_1"),
      .session(workspace: nil, session: "s_1")
    )
    for bad in [
      "lody://session/s_1?workspace=ws_1&workspace=ws_2",
      "lody://session/s_1?workspace=ws_1&unknown=1",
      "lody://session/s_1#frag",
      "lody://session/a%20b?workspace=ws_1",
      "lody://session/",
    ] {
      XCTAssertNil(AppLink.parse(bad), bad)
    }
  }

  func testNotificationBlocksEncryptedWorkspacesAndMatchesCaseInsensitiveSlugs() {
    let state = NotificationNavigation.Context(
      ready: true,
      userId: "alice",
      workspaces: [("w-plain", "Team-One"), ("w-e2ee", "Secret")],
      selectedId: "w-plain",
      loading: false,
      connected: true,
      sessionIds: ["s-1"],
      e2eeWorkspaceIds: ["w-e2ee"]
    )
    XCTAssertEqual(
      NotificationNavigation.resolve(workspace: "team-one", session: "s-1", recipient: nil, context: state),
      .session("s-1")
    )
    XCTAssertEqual(
      NotificationNavigation.resolve(workspace: nil, session: "s-1", recipient: nil, context: state),
      .session("s-1")
    )
    XCTAssertEqual(
      NotificationNavigation.resolve(workspace: "secret", session: "s-9", recipient: nil, context: state),
      .discard(.encryptedWorkspace)
    )
  }

  func testShareWakeRequiresAnInboxIdentifier() {
    XCTAssertEqual(AppLink.parse("lody://share/90A118A4-1FBC-4459-9D23-D32ED9BD8FCA"), .share)
    XCTAssertNil(AppLink.parse("lody://share/arbitrary"))
  }

  func testTodayLinksValidateCanonicalUserIdRealDatesAndWorkspace() {
    XCTAssertEqual(
      AppLink.parse("lody://today/local%3Aalice/2026-11-29?workspace=ws-1"),
      .today(workspace: "ws-1", userId: "local:alice", date: "2026-11-29")
    )
    XCTAssertEqual(
      AppLink.parse("lody://today/user_1/2026-02-28?workspace=team"),
      .today(workspace: "team", userId: "user_1", date: "2026-02-28")
    )
    for bad in [
      "lody://today/local%3aalice/2026-11-29?workspace=ws-1",
      "lody://today/alice/2026-02-30?workspace=ws-1",
      "lody://today/alice/2026-11-29",
      "lody://today/alice/2026-11-29?workspace=",
      "lody://today/a%2Fb/2026-11-29?workspace=ws-1",
    ] {
      XCTAssertNil(AppLink.parse(bad), bad)
    }
  }

  func testNotificationCannotCrossAccountsOrInventSessions() {
    var state = NotificationNavigation.Context(ready: true, userId: "alice", workspaces: [("w", "team")],
      selectedId: "w", loading: false, connected: true, sessionIds: ["s"])
    XCTAssertEqual(NotificationNavigation.resolve(route: "/team/sessions/s", recipient: "bob", context: state), .discard(.wrongAccount))
    XCTAssertEqual(NotificationNavigation.resolve(route: "/team/sessions/s", recipient: "alice", context: state), .session("s"))
    XCTAssertEqual(NotificationNavigation.resolve(route: "/team/sessions/missing", recipient: "alice", context: state), .discard(.sessionMissing))
    state.connected = false
    XCTAssertEqual(NotificationNavigation.resolve(route: "/team/sessions/missing", recipient: "alice", context: state), .wait)
  }

  func testNotificationSwitchesWorkspaceBeforeResolvingItsCatalog() {
    let state = NotificationNavigation.Context(ready: true, userId: "alice", workspaces: [("w", "team")],
      selectedId: "other", loading: false, connected: true, sessionIds: ["s"])
    XCTAssertEqual(NotificationNavigation.resolve(route: "/team/sessions/s", recipient: "alice", context: state), .workspace("w"))
  }
  func testColdStartLinkWaitsForRestorationWithoutAnAccountFence() {
    var state = NotificationNavigation.Context(ready: false, userId: "", workspaces: [],
      selectedId: "", loading: true, connected: false, sessionIds: [])
    XCTAssertEqual(NotificationNavigation.resolve(route: "/team/sessions/s", recipient: nil, context: state), .wait)
    state = .init(ready: true, userId: "alice", workspaces: [("w", "team")],
      selectedId: "w", loading: false, connected: true, sessionIds: ["s"])
    XCTAssertEqual(NotificationNavigation.resolve(route: "/team/sessions/s", recipient: nil, context: state), .session("s"))
  }

  func testShareInboxDiscardsOtherAccountsAndRemovedWorkspaces() {
    XCTAssertEqual(ShareInboxRouting.resolve(user: "alice", workspaces: ["w"], selected: "w", loading: false,
      entryUser: "bob", entryWorkspace: "w"), .discard)
    XCTAssertEqual(ShareInboxRouting.resolve(user: "alice", workspaces: ["w"], selected: "w", loading: false,
      entryUser: "alice", entryWorkspace: "removed"), .discard)
  }

  func testShareInboxSwitchesBeforeWaitingForTheTargetCatalog() {
    XCTAssertEqual(ShareInboxRouting.resolve(user: "alice", workspaces: ["w"], selected: "other", loading: true,
      entryUser: "alice", entryWorkspace: "w"), .workspace("w"))
    XCTAssertEqual(ShareInboxRouting.resolve(user: "alice", workspaces: ["w"], selected: "w", loading: true,
      entryUser: "alice", entryWorkspace: "w"), .wait)
    XCTAssertEqual(ShareInboxRouting.resolve(user: "alice", workspaces: ["w"], selected: "w", loading: false,
      entryUser: "alice", entryWorkspace: "w"), .deliver)
  }

}
