import Foundation

var launchPermissionRequests = 0
PushPermissionLaunchRequest.perform {
  launchPermissionRequests += 1
}
precondition(launchPermissionRequests == 1, "app launch requests notification permission")

var clicks = PushClickBuffer()
clicks.receive(id: "first", route: "/work/sessions/one", userId: "alice")
precondition(clicks.pending?["id"] == "first")
clicks.identify("alice")
precondition(clicks.pending?["id"] == "first", "same-account cold restoration preserves intent")
clicks.receive(id: "second", route: "/work/sessions/two", userId: "alice")
clicks.acknowledge("first")
precondition(clicks.pending?["id"] == "second", "stale JS ack must not erase a newer click")
clicks.identify("bob")
precondition(clicks.pending == nil)
clicks.receive(id: "third", route: "/work/sessions/two", userId: "bob")
clicks.identify(nil)
precondition(clicks.pending == nil)
clicks.receive(id: "bad", route: String(repeating: "/", count: 2049), userId: "bob")
precondition(clicks.pending == nil)
for id: String? in [nil, "", "local-placeholder"] { precondition(!PushClickBuffer.isRegistered(id)) }
precondition(PushClickBuffer.isRegistered("server-assigned-subscription"))
print("PASS: launch permission request, cold click retention, latest-intent acknowledgement, account/logout isolation, subscription placeholders")

// Delivery belongs to the current login session, not a raw account ID alone.
@MainActor final class Backend {
  var configuration = Data(#"{"selfHostedEnabled":true}"#.utf8)
  var binding: [String: String]?
  var owner: String?
  var fail = false
  var failRemoval = false
  var hold: CheckedContinuation<Void, Never>?
  var entered: CheckedContinuation<Void, Never>?
  var suspendRegister = false
  func call(_ session: PushRegistration.Session, _ kind: String, _ path: String, _ args: [String: String]) async throws -> Data {
    if fail { throw NSError(domain: "offline", code: 1) }
    if path == "pushSubscriptions:configuration" { return configuration }
    if path == "pushSubscriptions:unregister", failRemoval { throw NSError(domain: "offline", code: 2) }
    if path == "pushSubscriptions:register" {
      if suspendRegister {
        await withCheckedContinuation { continuation in
          hold = continuation
          entered?.resume(); entered = nil
        }
      }
      binding = args; owner = session.credential
    } else if owner == session.credential { binding = nil; owner = nil }
    return Data("null".utf8)
  }
}
let backend = Backend()
var ready = false
var failures = 0
let registration = PushRegistration(installation: "fixture-installation", call: backend.call,
  changed: { _, registered in ready = registered }, failure: { failures += 1 })
registration.deviceToken(String(repeating: "ab", count: 32), bundle: "ai.lody.actual-test-app")
registration.identify(user: "alice", credential: "session-a")
registration.refresh(authorized: false)
await registration.drain()
precondition(backend.binding == nil && !ready, "denied permission cannot register an installation")
registration.refresh(authorized: true)
await registration.drain()
precondition(backend.binding?["bundleId"] == "ai.lody.actual-test-app" && ready, "APNs binds the running app, not a hardcoded topic")
precondition(backend.binding?["purpose"] == "notification", "notifications never register ActivityKit tokens")
registration.deviceToken(String(repeating: "cd", count: 32), bundle: "ai.lody.actual-test-app")
registration.refresh(authorized: true)
await registration.drain()
precondition(backend.binding?["token"] == String(repeating: "cd", count: 32), "APNs token rotation replaces the current installation token")
registration.refresh(authorized: false)
precondition(!ready, "permission revocation immediately clears readiness")
await registration.drain()
precondition(backend.binding == nil, "permission revocation retires remote delivery")
registration.refresh(authorized: true)
await registration.drain()

backend.configuration = Data(#"{"selfHostedEnabled":false}"#.utf8)
registration.refresh(authorized: true)
await registration.drain()
precondition(registration.provider == .oneSignal && backend.binding == nil, "switching to OneSignal retires direct APNs delivery")
backend.configuration = Data(#"{"selfHostedEnabled":"true"}"#.utf8)
registration.refresh(authorized: true)
await registration.drain()
precondition(registration.provider == .oneSignal && failures == 1, "malformed capability must not select a provider")
backend.configuration = Data(#"{"selfHostedEnabled":true}"#.utf8)
backend.fail = true
registration.refresh(authorized: true)
await registration.drain()
backend.fail = false
registration.refresh(authorized: true)
await registration.drain()
precondition(ready && backend.owner == "session-a", "network failure is retryable on foreground refresh")

// An already-dispatched old write completes before retirement and the successor.
backend.suspendRegister = true
await withCheckedContinuation { continuation in
  backend.entered = continuation
  registration.refresh(authorized: true)
}
registration.identify(user: nil, credential: nil)
precondition(!ready, "logout immediately invalidates native readiness")
registration.identify(user: "alice", credential: "session-b")
registration.refresh(authorized: true)
backend.suspendRegister = false
backend.hold?.resume(); backend.hold = nil
await registration.drain()
precondition(backend.owner == "session-b" && ready, "late old-session registration and cleanup cannot overwrite a new login for the same user")
registration.identify(user: nil, credential: nil)
await registration.drain()
precondition(backend.binding == nil && !ready, "logout drains remote registration without retaining a deliverable installation")
print("PASS: session-authorized APNs lifecycle, exact capability, topic binding, transitions, failure recovery and stale write fencing")

for recipient: String? in [nil, "", "bob", " alice "] {
  precondition(!PushClickBuffer.shouldDisplay(userId: "alice", recipient: recipient, route: "/work/sessions/a", visibleRoute: ""), "missing or mismatched recipients cannot display for a raw account")
}
precondition(!PushClickBuffer.shouldDisplay(userId: nil, recipient: "alice", route: nil, visibleRoute: ""), "signed-out foreground delivery is suppressed")
precondition(!PushClickBuffer.shouldDisplay(userId: "alice", recipient: "alice", route: "/work/sessions/a", visibleRoute: "/work/sessions/a"), "the visible conversation does not notify twice")
precondition(PushClickBuffer.shouldDisplay(userId: "alice", recipient: "alice", route: "/work/sessions/b", visibleRoute: "/work/sessions/a"), "another conversation still notifies its owner")
print("PASS: verified recipient foreground ownership")

let direct: [AnyHashable: Any] = ["route": "/work/sessions/a", "recipientUserId": "alice"]
let wrapped: [AnyHashable: Any] = ["custom": ["i": "push-a", "a": direct]]
precondition(PushClickBuffer.payload(direct)?.recipient == "alice")
precondition(PushClickBuffer.payload(wrapped)?.route == "/work/sessions/a", "cold OneSignal clicks retain their raw owner before SDK initialization")
precondition(PushClickBuffer.payload(["route": "/work/sessions/a"]) == nil, "ownerless pushes are never attributed to the next login")
clicks.receive(id: "push-a", route: "/work/sessions/a", userId: "alice")
clicks.acknowledge("push-a")
clicks.receive(id: "push-a", route: "/work/sessions/a", userId: "alice")
precondition(clicks.pending == nil, "native and SDK callbacks for one click must not navigate twice")
print("PASS: cold provider payload decoding and duplicate click acknowledgement")

registration.identify(user: "alice", credential: "session-c")
registration.refresh(authorized: true)
await registration.drain()
backend.failRemoval = true
registration.identify(user: nil, credential: nil)
registration.identify(user: "bob", credential: "session-d")
registration.refresh(authorized: true)
await registration.drain()
precondition(backend.owner == "session-d" && ready, "persistent retirement failure must not block a new session from safely replacing the installation")
backend.failRemoval = false
registration.identify(user: nil, credential: nil)
await registration.drain()
precondition(backend.binding == nil)
print("PASS: failed cleanup stays push-scoped and does not fence safe replacement")

// Hub permission resolution never withdraws another account's request, and a
// catalog arriving immediately after APNs cannot erase a not-yet-synced request.
let deliveredAt = Date(timeIntervalSince1970: 100)
let requested = PermissionNotices.Delivered(identifier: "permission-request", userInfo: ["lodyKind": PermissionNotices.requested,
  "sessionId": "session", "recipientUserId": "local:alice"], threadId: "", date: deliveredAt)
let resolved = PermissionNotices.Delivered(identifier: "permission-resolved", userInfo: ["lodyKind": PermissionNotices.resolved,
  "recipientUserId": "local:alice"], threadId: "", date: deliveredAt)
precondition(PermissionNotices.withdrawable([requested, resolved], userId: "local:bob", waiting: ["session": false], catalogAt: deliveredAt.addingTimeInterval(30)).isEmpty)
precondition(PermissionNotices.withdrawable([requested], userId: "local:alice", waiting: ["session": false], catalogAt: deliveredAt.addingTimeInterval(1)).isEmpty)
precondition(PermissionNotices.withdrawable([requested, resolved], userId: "local:alice", waiting: ["session": false], catalogAt: deliveredAt.addingTimeInterval(30)) == ["permission-request", "permission-resolved"])
precondition(PermissionNotices.waitingOnUser(sessions: [["id": "session", "status": "running", "awaitingUserSince": 10.0]])["session"] == true)
print("PASS: permission catalog lag and recipient fencing")

precondition(ApsEnvironment.of(profile: nil) == "production")
precondition(ApsEnvironment.of(profile: Data("<key>aps-environment</key><string>development</string>".utf8)) == "development")
precondition(ApsEnvironment.of(profile: Data("<key>aps-environment</key><string>production</string>".utf8)) == "production")
print("PASS: APNs environment follows the signed profile")

// Direct-APNs ActivityKit token sync must wait for confirmed installation registration,
// re-sync on each committed registration epoch, retry failed uploads, and stop on logout/switch.
let activitySync = ActivityTokenSync()
var syncEvents: [ActivityTokenSync.Action] = []
var activityRegistration: PushRegistration!
activityRegistration = PushRegistration(installation: "activity-fixture", call: backend.call, changed: { provider, isRegistered in
  let action = activitySync.transition(
    provider: provider,
    authorized: activityRegistration.authorized,
    registered: isRegistered,
    session: activityRegistration.session,
    registrationEpoch: activityRegistration.registrationEpoch
  )
  if action != .unchanged { syncEvents.append(action) }
}, failure: {})
backend.configuration = Data(#"{"selfHostedEnabled":true}"#.utf8)
activityRegistration.identify(user: "alice", credential: "session-1")
activityRegistration.refresh(authorized: true)
await activityRegistration.drain()
precondition(syncEvents.isEmpty && activitySync.active == nil, "ActivityKit token upload must wait until pushSubscriptions:register commits")
activityRegistration.deviceToken(String(repeating: "ef", count: 32), bundle: "ai.lody.actual-test-app")
activityRegistration.refresh(authorized: true)
await activityRegistration.drain()
let firstTarget = ActivityTokenSync.Target(
  session: PushRegistration.Session(user: "alice", credential: "session-1", installation: "activity-fixture"),
  epoch: 1
)
precondition(syncEvents == [.start(firstTarget)], "first committed registration starts ActivityKit token upload")
activityRegistration.refresh(authorized: true)
await activityRegistration.drain()
let secondTarget = ActivityTokenSync.Target(session: firstTarget.session, epoch: 2)
precondition(syncEvents == [.start(firstTarget), .start(secondTarget)], "re-registration advances epoch so ActivityKit tokens re-upload after server-side resets without tearing down mid-refresh")
activitySync.recordUploadFailure(for: firstTarget)
precondition(
  activitySync.transition(provider: .apns, authorized: true, registered: true, session: firstTarget.session, registrationEpoch: 2) == .unchanged,
  "stale upload failure from an older epoch must not retrigger sync"
)
activitySync.recordUploadFailure(for: secondTarget)
precondition(
  activitySync.transition(provider: .apns, authorized: true, registered: true, session: firstTarget.session, registrationEpoch: 2) == .start(secondTarget),
  "current-epoch upload failure retries on next refresh"
)
activityRegistration.identify(user: nil, credential: nil)
precondition(syncEvents.last == .stop && activitySync.active == nil, "logout immediately fences ActivityKit token upload")
print("PASS: ActivityKit token registration gating, epoch re-sync, failure retry and logout fencing")

// Live Activity reconciliation must not tear down valid same-user activities during transient
// catalog loading or unresolved workspace mode, while still fencing logout, disabled toggles,
// wrong-user activities, and E2EE workspaces immediately.
let aliceWorkActivity = ConversationActivityPolicy.ExistingActivity(
  id: "native-1",
  activityId: "lody-conversations:v5:ws-b:alice",
  workspaceId: "ws-b",
  lifecycle: .active,
  workspaceMode: .plaintext
)
let bobActivity = ConversationActivityPolicy.ExistingActivity(
  id: "native-2",
  activityId: "lody-conversations:v5:ws-b:bob",
  workspaceId: "ws-b",
  lifecycle: .active,
  workspaceMode: .plaintext
)
let encryptedActivity = ConversationActivityPolicy.ExistingActivity(
  id: "native-3",
  activityId: "lody-conversations:v5:ws-e2ee:alice",
  workspaceId: "ws-e2ee",
  lifecycle: .active,
  workspaceMode: .e2ee
)
let loadingPlan = ConversationActivityPolicy.planExisting(
  [aliceWorkActivity, bobActivity, encryptedActivity],
  context: ConversationActivityPolicy.ReconcileContext(
    supported: true,
    preferenceEnabled: true,
    systemAuthorized: true,
    userId: "alice",
    workspaceId: "ws-a",
    workspaceMode: .plaintext,
    loading: true
  )
)
precondition(
  loadingPlan == .deferReconcile(endImmediately: ["native-2", "native-3"]),
  "transient loading preserves same-user plaintext activities across workspace scoping while fencing wrong-user and E2EE activities"
)
let unknownModePlan = ConversationActivityPolicy.planExisting(
  [aliceWorkActivity, encryptedActivity],
  context: ConversationActivityPolicy.ReconcileContext(
    supported: true,
    preferenceEnabled: true,
    systemAuthorized: true,
    userId: "alice",
    workspaceId: "ws-b",
    workspaceMode: .unknown,
    loading: false
  )
)
precondition(
  unknownModePlan == .deferReconcile(endImmediately: ["native-3"]),
  "unresolved workspace mode defers killing same-user non-E2EE activity without starting plaintext work"
)
let e2eeSelectedPlan = ConversationActivityPolicy.planExisting(
  [aliceWorkActivity],
  context: ConversationActivityPolicy.ReconcileContext(
    supported: true,
    preferenceEnabled: true,
    systemAuthorized: true,
    userId: "alice",
    workspaceId: "ws-e2ee",
    workspaceMode: .e2ee,
    loading: false
  )
)
precondition(
  e2eeSelectedPlan == .disabled(endImmediately: ["native-1"]),
  "selecting an E2EE workspace immediately ends existing Live Activities"
)
let duplicateActivity = ConversationActivityPolicy.ExistingActivity(
  id: "native-4",
  activityId: "lody-conversations:v5:ws-b:alice",
  workspaceId: "ws-b",
  lifecycle: .stale,
  workspaceMode: .plaintext
)
let endedSummaryActivity = ConversationActivityPolicy.ExistingActivity(
  id: "native-5",
  activityId: "lody-conversations:v5:ws-b:alice",
  workspaceId: "ws-b",
  lifecycle: .ended,
  workspaceMode: .plaintext
)
let steadyPlan = ConversationActivityPolicy.planExisting(
  [endedSummaryActivity, aliceWorkActivity, duplicateActivity, bobActivity],
  context: ConversationActivityPolicy.ReconcileContext(
    supported: true,
    preferenceEnabled: true,
    systemAuthorized: true,
    userId: "alice",
    workspaceId: "ws-b",
    workspaceMode: .plaintext,
    loading: false
  )
)
precondition(
  steadyPlan == .ready(keepId: "native-1", endImmediately: ["native-4", "native-2"], endedSummaryIds: ["native-5"]),
  "steady state keeps the first live activity, separates ended summary cards, and removes duplicates/mismatches"
)

let now = Date(timeIntervalSince1970: 1_700_000_000)
precondition(
  ConversationActivityPolicy.needsStaleRefresh(staleDate: nil, now: now),
  "missing staleDate triggers proactive refresh"
)
precondition(
  ConversationActivityPolicy.needsStaleRefresh(staleDate: now.addingTimeInterval(600), now: now),
  "staleDate within 15 minutes triggers proactive refresh on foreground reconcile"
)
precondition(
  !ConversationActivityPolicy.needsStaleRefresh(staleDate: now.addingTimeInterval(1500), now: now),
  "fresh staleDate avoids redundant ActivityKit updates"
)
precondition(
  ConversationActivityPolicy.endStrategy(activeCount: 1, hasItems: true, hasActiveActivity: true) == .none,
  "running work keeps the Live Activity active"
)
precondition(
  ConversationActivityPolicy.endStrategy(activeCount: 0, hasItems: true, hasActiveActivity: true) == .keepCompletedSummary,
  "completing active work with unread items preserves the Lock Screen summary instead of immediate dismissal"
)
precondition(
  ConversationActivityPolicy.endStrategy(activeCount: 0, hasItems: true, hasActiveActivity: false) == .preserveEndedSummary,
  "subsequent catalog ticks keep an already-ended unread Lock Screen summary until items are read"
)
precondition(
  ConversationActivityPolicy.endStrategy(activeCount: 0, hasItems: false, hasActiveActivity: true) == .dismissImmediately,
  "clearing all unread items immediately dismisses the Live Activity"
)
print("PASS: Live Activity loading/mode preservation, E2EE fencing, proactive stale refresh, and completion summary policy")
