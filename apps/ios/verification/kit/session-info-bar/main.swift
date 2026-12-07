import Foundation

func check(_ value: Bool, _ message: String) { if !value { fatalError(message) } }
let draft = SessionPullRequest(repository: "owner/repo", number: 7, status: "draft", merge: "c")
var session = SessionItem(id: "session")
session.pullRequests = [draft]
var updates = SessionPullRequestUpdates()
func bar(_ value: SessionItem) -> SessionInfoBar { SessionInfoBar(session: value, repository: "owner/repo", busy: false) }
check(bar(updates.apply(session)).actions == [.readyForReview], "unconfirmed writes leave the action intact")
updates.confirm(draft, merged: false)
check(bar(updates.apply(session)).pullRequest?.status == "open", "ready success immediately opens the PR")
check(!bar(updates.apply(session)).actions.contains(.readyForReview), "stale catalog cannot restore Ready")
updates.confirm(draft, merged: true)
check(bar(updates.apply(session)).pullRequest?.status == "merged", "merge succeeds even before ready sync arrives")
check(bar(updates.apply(session)).actions.isEmpty, "merged PR cannot offer more writes")
session.pullRequests = [SessionPullRequest(repository: "another/repo", number: 7, status: "draft")]
check(updates.apply(session).pullRequests.first?.status == "draft", "same PR number in another repository is untouched")

updates = SessionPullRequestUpdates()
updates.confirm(draft, merged: false)
session.pullRequests = [draft]
session.pullRequests[0].status = "open"
session.pullRequests[0].ci = "f"
check(bar(updates.apply(session)).actions == [.fixCi, .merge], "fresh CI survives reconciliation")
session.pullRequests[0].status = "draft"
check(bar(updates.apply(session)).actions == [.readyForReview], "after convergence, a later re-draft is authoritative")
print("PASS: confirmed PR transitions and catalog convergence")

// Merge is offered whenever GitHub would accept it, including while CI runs.
var open = SessionPullRequest(repository: "owner/repo", number: 8, status: "open", ci: "p", merge: "u")
session.pullRequests = [open]
check(bar(session).actions == [.merge], "unstable while CI runs offers Merge")
open.ci = "f"; session.pullRequests = [open]
check(bar(session).actions == [.fixCi, .merge], "failing optional checks keep Merge behind Fix CI")
for blocked in ["b", "h", "d"] {
  open.ci = "p"; open.merge = blocked; session.pullRequests = [open]
  check(!bar(session).actions.contains(.merge), "\(blocked) cannot be merged")
}
open.merge = nil; session.pullRequests = [open]
check(bar(session).actions.isEmpty, "an unknown merge state offers no Merge")
print("PASS: Merge follows GitHub's merge state, not CI completion")

updates = SessionPullRequestUpdates()
session.pullRequests = [draft]
updates.begin(draft, merged: false)
check(bar(updates.apply(session)).pullRequest?.status == "draft", "ready in flight keeps the catalog status")
updates.finish(success: false)
check(bar(updates.apply(session)).pullRequest?.status == "draft", "failed ready restores the catalog")
updates.begin(draft, merged: true)
check(bar(updates.apply(session)).pullRequest?.status == "draft", "merge in flight is not shown as merged")
updates.finish(success: true)
check(bar(updates.apply(session)).pullRequest?.status == "merged", "success survives old catalog frames")
print("PASS: PR status changes only after GitHub acknowledges the write")

// Ready for review on a draft (no catalog merge state): Merge appears from GitHub's own read.
updates = SessionPullRequestUpdates()
let pendingDraft = SessionPullRequest(repository: "owner/repo", number: 7, status: "draft")
session.pullRequests = [pendingDraft]
updates.confirm(pendingDraft, merged: false)
check(bar(updates.apply(session)).actions.isEmpty, "a ready PR without a merge state offers no Merge yet")
updates.observeMerge(pendingDraft, merge: "c")
check(bar(updates.apply(session)).actions == [.merge], "GitHub's clean state offers Merge before the catalog catches up")
session.pullRequests[0].status = "open"
check(bar(updates.apply(session)).actions == [.merge], "an open catalog frame still lacking merge keeps the read state")
session.pullRequests[0].merge = "b"
check(bar(updates.apply(session)).actions.isEmpty, "the catalog's own merge state wins")
session.pullRequests[0].merge = nil
check(bar(updates.apply(session)).actions.isEmpty, "a read state is dropped once the catalog reported one")
updates.observeMerge(pendingDraft, merge: "c")
session.pullRequests[0].status = "draft"
check(bar(updates.apply(session)).actions == [.readyForReview], "a re-drafted PR drops the read state")
session.pullRequests[0].status = "open"
check(bar(updates.apply(session)).actions.isEmpty, "the dropped read state does not return")

check(PullRequestMergeSettle.code(state: "clean", mergeable: true, draft: false) == "c", "clean maps to c")
check(PullRequestMergeSettle.code(state: "has_hooks", mergeable: true, draft: false) == "u", "has_hooks maps to u")
check(PullRequestMergeSettle.code(state: "unknown", mergeable: nil, draft: false) == nil, "unknown is still pending")
check(PullRequestMergeSettle.code(state: "unknown", mergeable: false, draft: false) == "d", "unknown + not mergeable is a conflict")
check(PullRequestMergeSettle.code(state: "clean", mergeable: true, draft: true) == nil, "a draft has no merge state")

var reads: [String?] = [nil, nil, "c"]
var sleeps = 0
var settled = await PullRequestMergeSettle.run(read: { reads.removeFirst() }, sleep: { sleeps += 1 })
check(settled == "c" && sleeps == 2, "settling stops at the first computed state")
sleeps = 0
settled = await PullRequestMergeSettle.run(attempts: 3, read: { nil }, sleep: { sleeps += 1 })
check(settled == nil && sleeps == 2, "settling is bounded")
settled = await PullRequestMergeSettle.run(read: { throw NSError(domain: "synthetic-read", code: 1) }, sleep: { sleeps += 1 })
check(settled == nil, "a failed read ends settling")
print("PASS: merge state read after Ready for review until the catalog converges")

// Web `resolveSessionPullRequestLinkList`: every PR across repositories, primary first.
do {
  var linked = SessionItem(id: "linked")
  let older = SessionPullRequest(repository: "owner/repo", number: 1, status: "merged", url: "https://github.com/owner/repo/pull/1")
  let current = SessionPullRequest(repository: "owner/repo", number: 4, status: "open", url: "https://github.com/owner/repo/pull/4")
  let other = SessionPullRequest(repository: "acme/api", number: 9, status: "open", url: "https://github.com/acme/api/pull/9")
  linked.pullRequests = [older, current, other]
  linked.pullRequestLinks = [SessionPullRequestLink(url: "https://github.com/acme/web/pull/2", repository: "acme/web", number: 2, reason: "checking")]
  let links = bar(linked).links
  check(bar(linked).pullRequest == current, "the repository's latest PR stays primary over a newer PR elsewhere")
  check(links.map(\.url) == [current.url!, other.url!, older.url!, "https://github.com/acme/web/pull/2"],
        "primary first, other associations newest first, then unconfirmed links")
  check(links.map(\.primary) == [true, false, false, false], "only the primary PR is marked")
  check(links.last?.pullRequest == nil && links.last?.reason == "checking", "an unconfirmed link keeps its reason")
  linked.pullRequests = [other]
  check(bar(linked).pullRequest == other, "without a PR in the repository the latest PR anywhere is primary")
  linked.pullRequests = []
  check(bar(linked).pullRequest == nil && bar(linked).links.count == 1 && bar(linked).actions.isEmpty,
        "a pending link alone lists without inventing a PR or PR actions")
  var copy = SessionItem(id: "copy")
  copy.pullRequests = [current, other]
  copy.unlinkPullRequest("https://github.com/OWNER/repo/pull/4")
  check(copy.pullRequests == [other], "an unlinked URL leaves the fixture catalog case-insensitively")
}
print("PASS: linked PRs list across repositories with the primary first")

// Release the pending write explicitly after navigation, without clocks or network.
@MainActor final class ArchiveGate {
  var continuation: CheckedContinuation<Void, Error>?
  var current = true
  func write() async throws {
    try await withCheckedThrowingContinuation { continuation = $0 }
  }
}
for outcome in ["success", "failure", "retired-scope"] {
  let gate = ArchiveGate()
  var atHome = false
  var warning = false
  var completed = false
  let operation = SessionArchive.start(isCurrent: { gate.current }, write: {
    try await gate.write()
    completed = true
  }, returnToList: { atHome = true }, failed: { warning = true })
  check(atHome && !completed && !warning, "Archive must navigate synchronously before completion")
  while gate.continuation == nil { await Task.yield() }
  if outcome == "retired-scope" { gate.current = false }
  if outcome == "success" { gate.continuation!.resume() }
  else { gate.continuation!.resume(throwing: NSError(domain: "synthetic-archive", code: 1)) }
  await operation.value
  check(atHome, "A delayed result must not reopen the page")
  check(completed == (outcome == "success"), "Archive write must survive navigation")
  check(warning == (outcome == "failure"), "Only failure in the original active scope warns")
}
print("PASS: immediate archive navigation, delayed completion and scoped failure feedback")


var zeroLineSession = SessionItem(id: "zero-line")
zeroLineSession.diff = ["add": 0, "del": 0, "files": 2]
let zeroLineBar = SessionInfoBar(session: zeroLineSession, repository: "", busy: false)
check(zeroLineBar.hasDiff && zeroLineBar.hasContext && zeroLineBar.files == 2, "Zero-line changes keep the context and complete file count")
zeroLineSession.diff = ["add": 3, "del": 1, "files": 2]
check(bar(zeroLineSession).added == 3 && bar(zeroLineSession).removed == 1, "Mixed text and binary changes retain the text totals")
zeroLineSession.diff = ["add": 3, "del": 1, "files": 0]
check(!bar(zeroLineSession).hasDiff, "An explicit empty comparison removes the diff entry")
zeroLineSession.diff = ["add": 3, "del": 1]
check(bar(zeroLineSession).hasDiff, "Older daemons keep text-only entries")
let zeroLineData = Data(#"{"id":"files","diff":{"add":0,"del":0,"files":2}}"#.utf8)
let decodedZeroLine = try JSONDecoder().decode(SessionItem.self, from: zeroLineData)
check(decodedZeroLine.diff["files"] == 2 && bar(decodedZeroLine).hasDiff, "Catalog decoding preserves file counts independently of text lines")
print("PASS: zero-line and mixed workspace summaries retain the review entry")

// Any valid GitHub PR link opens the native PR page (same-repo, cross-repo, or no-repo); non-PR links return nil.
let projectRepos = ["Lody/Zed", "lody/docs"]
let knownPr = SessionPullRequest(repository: "Lody/Zed", number: 7, status: "draft", ci: "p", url: "https://github.com/Lody/Zed/pull/7")
let sameRepoLink = ChatPullRequestLink("https://github.com/lody/zed/pull/7/files?w=1#diff")
check(sameRepoLink != nil, "same-repo PR sub-page parses")
check(sameRepoLink!.resolved(known: [knownPr], projectRepositories: projectRepos) == knownPr, "known same-repo PR preserves catalog metadata")

let sameRepoOther = ChatPullRequestLink("http://www.github.com/lody/docs/pull/12")
check(sameRepoOther?.resolved(known: [knownPr], projectRepositories: projectRepos) == SessionPullRequest(repository: "lody/docs", number: 12, status: "", ci: nil, url: "https://github.com/lody/docs/pull/12"), "project member PR normalizes repository casing")

let crossRepoLink = ChatPullRequestLink("https://github.com/other/zed/pull/7")
check(crossRepoLink?.resolved(known: [knownPr], projectRepositories: projectRepos) == SessionPullRequest(repository: "other/zed", number: 7, status: "", ci: nil, url: "https://github.com/other/zed/pull/7"), "cross-repo PR opens its own owner/repo without matching unrelated session PRs")

let noRepoLink = ChatPullRequestLink("https://github.com/facebook/react/pull/30000/commits")
check(noRepoLink?.resolved(known: [], projectRepositories: []) == SessionPullRequest(repository: "facebook/react", number: 30000, status: "", ci: nil, url: "https://github.com/facebook/react/pull/30000"), "session without repository binding still opens GitHub PRs")

for ignored in [
  "https://github.com/lody/zed/issues/7",
  "https://github.com/lody/zed/pull/+7",
  "https://github.com/lody/zed/pull/0",
  "https://github.com/../zed/pull/7",
  "https://github.com/lody/../pull/7",
  "https://gist.github.com/lody/zed/pull/7",
] {
  check(ChatPullRequestLink(ignored) == nil, "non-PR or malformed URL stays external: \(ignored)")
}
print("PASS: GitHub PR link resolution accepts same-repo, cross-repo and no-repo targets while ignoring non-PR links")
