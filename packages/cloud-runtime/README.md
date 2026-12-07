# Shared Cloud runtime

Browser-only Lody Cloud protocol used by the iOS and macOS offscreen WebViews.
There is no root export: mobile imports verified pure helpers and types through
explicit public subpaths; native asset builders bundle `src/runtime/index.ts`.
This package imports no application, React Native, Expo or platform bridge code.

`src/models` owns wire shapes; `src/protocol` owns pure projections and capability
rules. Catalog projection accepts fallback labels. The mobile facade supplies its
current locale; the isolated runtime retains its existing English defaults.
Mobile attachment drafts and the durable send scheduler remain mobile-owned.

`scripts/build.mjs` exports `buildDataRuntime(output)`. It builds a local-only
HTML document with the existing CSP and inline WASM and copies dependency license
text alongside it. Platform builders supply their own output directory.

The runtime and native decoder pin Flock 0.5.0, Loro Repo 0.29.2, Streams Client 0.17.1,
Streams CRDT 0.26.2 and Loro 1.19.1, matching the Lody workspace.
When IndexedDB is available, `src/runtime/workspace-repo.ts` opens one workspace-scoped
`LoroRepo` backed by `IndexedDBStorageAdaptor`, `ResilientRemoteCursorStore`,
`IncompleteRecoveryStore`, and `StreamsTransportAdapter` so `:meta`, `:wf:workspace`,
`:mf:*`, and `:s:<id>` replicas and their remote cursors persist across restarts and
catch up incrementally over the pooled `loro-ds-v1` WebSocket without redundant
`/bootstrap` calls. Synced live `workspaceReplica` serves read-only MCP selection,
Agent Role resolution/mentions, and workspace Project reads directly.
Control reads and durable uploads retain separate 15-second budgets; long-poll
uses a 35-second poll budget. Uploads explicitly set `uploadTimeoutMs` because
Streams Client 0.12+ otherwise defaults to 60 seconds, beyond native command
budgets. An unconfirmed append remains an unknown outcome and is not replayed.

An open session waiting for its history route checks the in-memory workspace
metadata every 250 ms. Network read failures use exponential backoff.

Run `pnpm --filter @lody/cloud-runtime typecheck`. Existing behavioral fixtures
under `apps/ios/tests` now load these shared production sources, retaining
protocol, write ordering, uncertain delivery and recovery checks.

## Streams WebSocket

Built runtimes enable `LODY_MOBILE_STREAMS_WS` by default (set
`LODY_LORO_STREAMS_WS_ENABLED=0` or `false` in `.env.local` or the build
environment to opt out to HTTP long-poll). It does not change the storage
namespace. When on, one pooled `loro-ds-v1` socket per workspace and gateway,
authenticated with the workspace Streams grant, carries:

- caught-up catalog watchers (`:meta`, machine streams, the workspace stream) and
  Loro session reads;
- Machine RPC replies and Roost session-history (`:sh:`) streams;
- machine presence: a read-only ephemeral JOIN of `:meta` `presence` on the grant
  gateway, even when HTTP presence would use the shard host. Stopping it disposes
  the room, which releases its socket lease;
- appends from every `clientFor` and catalog client once that socket is ready.
  Before it is ready, appends use HTTP. The SDK resends over HTTP only when the
  server reports the frame not executed; an unacknowledged socket append is an
  unknown outcome and is not replayed.

The socket renews its grant for the active workspace even after the RPC that
opened it ends. A server auth close invalidates the refused grant before the
read falls back to HTTP. Bootstrap, catch-up, stream creation and every other
request stay on HTTP.

`createTailReader` returns each up-to-date checkpoint in the shape of a
`readOnce({live: 'long-poll'})` result (JSON streams as one JSON array, as HTTP
returns them), so the callers' budgets, cursors and retry rules are unchanged; 30
quiet seconds return an empty up-to-date window, as a long-poll timeout does. Bytes
inside an unfinished batch are never returned past the last offset the server
confirmed. A dropped socket or error finishes that read over HTTP long-poll from
that offset and keeps WebSocket reads off for 30 seconds, doubling to 10 minutes
while it keeps failing.

## Roost sessions

The Developer Mode / Roost History beta preference selects Roost for new sessions
only when the owner advertises `sessionHistory` v5, using the pinned upstream
`resolveNewSessionHistoryBackend` policy. The preference is off by default;
unsupported machines create Loro sessions. The resulting backend is written in
session metadata and never changed by this preference. New Tabs use the same
selection policy.

The session's metadata selects its history backend. A remote plaintext Roost
session syncs bidirectionally over its Loro Streams session-history stream
`{workspaceId}:sh:{sessionId}` in bucket `lody` through `@loro-dev/roost@0.4.0`
and Native Effect `@loro-dev/streams-crdt/effect`, reusing the workspace Streams
grant and pooled `loro-ds-v1` WebSocket (`workspaceSocketPoolKey`). No separate
`historyToken`, `lody-rh` read-grant, or owner history RPC exists. Each account
and backend scope persists its Roost writer identity seed in `localStorage`
(`lody:roost-device-identity-v1:<scope>`), cleared on sign-out alongside
IndexedDB. Active replicas for the same session are ref-counted so sharing
exports reuse the live replica instead of opening a competing IndexedDB owner,
and `disableWebLocks: true` prevents WebKit Web Locks stalls.

Both the control stream (`:s:<id>`) and the Roost history replica must be ready
before the runtime reports a Roost session as live. The replica joins at tail,
loads the latest page, backs scroll with cursor-based older pages, and restores
a reopened session to its last readable `historyAnchorId` turn. User turns
persist `humanInputReceipts` on `:s:<id>` and write directly into the local
Roost CRDT (`acceptUserTurn`), awaiting up to 5 seconds for upload confirmation
before recording the newer-pointer-guarded dispatch pointer on `:meta` and
sending best-effort `session/dispatch-turn` RPC acceleration (an unconfirmed
upload stays `uploaded` and completes dispatch in the background when sync
recovers, reconciled via `RetryPendingInput` and native Outbox). Permission
replies and proposal-notice outcomes write directly to the Roost CRDT and wait
for upload confirmation. HTTP 403 with `space_read_only` latches `writeBlocked`
in `historySync` without interrupting reads. Sharing snapshots read the full
history through the shared replica.

The iOS runtime package holds the authoring source in `vendor/upstream-roost`.
The iOS asset build verifies the generated `src/runtime/upstream-roost.js` against
that source. Android's runtime snapshot carries the verified module and licenses.

## Host contract

The host (iOS and Android) talks to the runtime only through
versioned JSON envelopes: `{v, gen, kind, id?, method, payload | error}` with
`kind` one of `request`, `result`, `error`, `event`. Every host↔runtime method
is on the contract; there is no other bridge. The runtime's only global is
`dataRuntime.receive(envelope)`, and it posts `ready` once followed by
`envelope` messages.

`src/contract` is the single source: schemas live in per-domain files
(`core.ts`, `sessions.ts`, …), each named with `.meta({ id })`, and `methods.ts`
only lists host→runtime calls (`runtimeCalls`), runtime→host calls
(`hostCalls`) and runtime events. `src/runtime/channel.ts` validates every
inbound payload and outbound result, enforces call timeouts, and adopts the
host generation from the `hello` handshake. `src/runtime/index.ts` owns the
bootstrap and catalog replicas; `src/runtime/handlers/*.ts` register the
`channel.handle` implementations by domain and receive the shared state as a
`RuntimeContext` argument.

`pnpm contract` writes `contract/runtime-contract.json` (JSON Schema) and the
generated Swift types in `packages/lody-core/Sources/LodyCore/Contract`;
`pnpm contract:check` fails when either is stale. Unions need a string `const`
discriminator; `z.unknown()` becomes `RuntimeContract.JSONValue`.

To add a method: define its schemas in a domain file and its table entry,
register the runtime side in the matching handler module (`channel.handle`) or
call the host with `channel.request` / `channel.emit`, handle it in the host
through `RuntimeChannel` (iOS: `DataRuntime+*.swift`, using `callForRN` when
the result goes to RN), run `pnpm contract`, and add its envelopes to
`contract/fixtures/to-runtime.json` / `to-host.json`. Both
`apps/ios/tests/cloud/contract.test.mjs` and
`swift test --package-path packages/lody-core` check the same fixtures.

## Conversation usage

Session summaries carry an optional `usage` display projection through the existing
session/sessionCache events: `context: {used,size} | null`,
`isContextCompacting`, `quotaEligible`, `quota: AgentQuota | null`, and optional
`modelId` / `modelLabel`. Context uses the session's `contextWindowUsage`; the
latest context-compaction tool determines compaction state, including completion.
The selected quota matches the session's exact Agent Config and model (named tier,
exact ID, Codex Spark, generic), gated by subscription-account eligibility and the
config's advertised rate-limit capability. Catalog changes refresh retained session
summaries, without another subscription, polling, or forecast service. Quota reset
values are epoch seconds, preserved even after expiry; native UI owns relative /
absolute formatting, never estimating a new balance from the clock. A local,
unsent model choice must not relabel a quota selected for another `modelId`.

## Native provider settings

`agentProviders` is the shared native provider-management contract. It takes the
workspace and authenticated user scope and supports `list`, `save`, `delete`,
`refresh`, `retrySetup`, and `deleteSetup`. Results contain machines (ownership,
live presence and setup support), providers, pending setups and the provider
catalog. Mutations access only the selected machine and return its provider/setup
rows as the write receipt. Hosts merge those rows by target machine instead of
replacing the workspace list. An unrelated machine's failed read cannot prevent
or obscure a successful target write. `list` reads all machines unless given an
explicit `machineId`; list errors remain errors, never a partial success snapshot.
Existing `remoteSettings` remains available, including the native hosts' separate
usage/quota presentation.

Fresh machine metadata authorizes every read or operation on private provider
settings; client-supplied read-only flags do not. List projections contain no env
values or authentication output. `agentProviderDetail` reads one persisted config
or pending setup, returns env key/presence metadata and safe endpoints, and gives
an opaque revision. Advanced edits require that revision. `envPatch` omits a key
to preserve its secret, writes a string (including empty) explicitly, and removes
with null. Runtime overrides use merge/remove or clear; title options use set or
clear. Unedited opaque fields survive. Codex profiles require the machine's
advertised capability, keep their account binding immutable, and reject launch or
environment overrides that could bypass their isolation. Native hosts keep new
secret drafts in memory and secure controls, never preference storage or logs.

Presets and credential modes reuse the Web editor's public definitions, including
fixed env, token prefixes, endpoint choices and custom-endpoint support. Runtime
paths are gated by provider type; the internal Codex profile sentinel is never
editable or exposed. ACP-owned session titles disable manual title settings,
except builtin Codex's existing Lody-owned title behavior. Machine results expose
creation-time Codex profile, authentication and Pi capability flags. Detail adds
provider-specific availability and unavailable-action reasons.

Builtin creation uses the capability-gated durable setup queue. DeepSeek Harness,
explicit runtime overrides, older machines without setup support, custom ACP and
known registry entries use the existing direct config path. Explicit custom
Save-and-test persists first, then `agentProviderProbe` invokes the real
`machine/acp-capabilities-refresh`; there is no temporary draft-probe protocol.
Pending setups remain daemon-owned: queued/verification waits, awaiting-auth uses
the persisted setup config ID, and failed setups may retry. `agentProvidersChanged`
notifies the target machine when safe provider/setup rows change. Hosts reload and
merge that target rather than replacing other machines or polling setup state.
Cancelling a setup persists its durable tombstone before cleanup. Removing the
last managed builtin records its opt-out and removes only its own quota rows.

`agentProviderAuth` owns in-memory flows. Start never replays the same flow ID,
including an unknown result. `method-required` with an interaction ID continues
through submit on that flow; without one, start has ended and a new UUID is needed.
Authenticated progress enters nonterminal `verifying`; only the final receipt,
with authentication no longer required and capability verification not failed,
completes sign-in. Codes, form values, method selection and consent use the
public ECDH-P256/AES-GCM secret envelope and exact flow/interaction AAD. Missing
keys never fall back to plaintext. URLs are restricted to HTTP(S); hosts must
submit required encrypted consent before opening the URL. No raw daemon stdout,
public-key material or incidental response fields reach native UI.

Scope changes immediately fence events and new operations, then await parallel,
freshly authorized remote cancellation with one ten-second budget. Unconfirmed
flow cancellations report `provider_auth_cancel_unknown`; they are not replayed.
A recovered metadata replica creates a new service owner even within the same
workspace/user. Transport, bootstrap and authentication lifetimes are bounded.

`agentProviderOperation` uses actual binary-status/install, Pi-extension and
provider-rate-limit RPCs. Binary creation accepts an allowlisted builtin or known
registry identity without a config ID; Pi creation sends an empty scan params
object. Other operations validate the fresh saved target. Catalog selection
never invokes these operations: native buttons initiate them. Progress is not a
completion receipt. Quota refresh requires protocol, query capability and account
eligibility, coalesces concurrent requests, verifies the response identity, then
reads the target MachineFlock into the retained replica and republishes its catalog.
The operation result contains no cached provider/quota snapshot.

Sorbet credential/provider remote management remains explicitly disabled with
`encrypted_feature_transport_unavailable` when advertised. Its Web facade uses
`requestEncryptedFeature` in `workspace-machine-rpc-facade.ts`, whose encrypted
feature transport is not exposed by the standalone native runtime. Ordinary ACP
authentication does not have that limitation. Do not substitute plaintext or
invent RPC methods for the Sorbet-specific feature boundary.

The registry catalog is a credential-free projection of the reviewed public
`packages/shared/src/acp/registry-generated.ts` identity table. Regenerate it with
`node --experimental-strip-types scripts/provider-catalog.mjs <source-file>`.
Regenerate presets with `node scripts/provider-presets.mjs <agent-config-dialog.tsx>`.
Both generated files record their source SHA; native builds use only the local
projections. Provider envelope fixtures live in
`contract/fixtures/provider-to-{runtime,host}.json`. The settings and provider RPC
suites cover real Flock mutations, secret redaction, revision fencing, authentic
cryptographic envelopes, progress/final ordering, cancellation uncertainty and
capability/identity checks with synthetic data and deterministic signals.

After changing this canonical package, Android must review and export a new
whole-package vendor snapshot with updated source provenance and file hashes;
do not patch the Android vendor copy by hand.

## Status view

The catalog snapshot carries `pinSections` (the workspace Flock's `pinSection`
rows in render order) and `statusView: { mine, team, nowMs, sectionsLoaded }`,
two `StatusViewLayout`s computed by the shared Lody planner vendored in
`src/protocol/lody-shared` (see its README). Native hosts render the pinned
sections and the Focus / Later / Settled rows in the given order and never sort
or classify them. Layout and rows arrive in one catalog event and restore with
the catalog cache.

`src/runtime/status-view.ts` builds the planner input as the desktop sidebar
does. Tabs and side chats never list. A conversation's activity is the latest
`lastMessageAt` (or creation time) of itself and its non-archived Tabs and side
chats, on any machine, while its unread state stays its own. Same-machine Tabs,
but not side chats, lend it their running / waiting state. Rows nest under
`openedBySessionId`, then `openedByRootSessionId`, resolved through Tabs. My
tasks lists each conversation the user owns (`session.userId`, desktop
`isSessionInMyScope`), not whole families, and counts every Pinned-area row it
hid (pinned roots and the rows they carry) under the pinned root's section.
Working and waiting come from durable status (`status`, `awaitingUserSince`),
not live presence. `canManage` ports the web `isSessionEditableToUser` with what
the runtime knows: the machine's `ownerUserId` is the user, or its machine stream
was readable and the conversation is not a local-project one (a Project group
with a local member included). Whether a teammate's local project is shared is
server access state the runtime cannot read, and a machine Flock lists private
projects too, so those rows offer no status actions on native even when desktop
does. `canPrefer` also admits the session's author. Read grants on another
member's machine are not discoverable here and are refused.
`start({ workspaceReadOnly })` removes every status, pin and section action, and
section management waits until the section rows are known.

The workspace Flock is read live beside `:meta` and `:mf:<id>`. `start` opens it
together with `:meta` rather than after the first catalog, so the small section
stream is usually ready before the full conversation list publishes and pinned
sections do not appear after the rows. Its failures are
diagnostics, never `syncError`, and keep the last sections. A workspace without
that stream has no sections; the first section write creates the stream, as Agent
Role saves do, and the read restarts at once. Time is the server clock: the
`/api/time` round-trip midpoint (Lody `time-sync.ts`), using the device clock until a sample succeeds. A foreground return reuses a
calibration younger than a minute if wall and monotonic elapsed time still agree. The runtime republishes at
the layouts' `nextChangeAt` while the host is active, on every foreground, and
whenever a calibration changes the offset, since hosts learn it from `nowMs`.

`statusViewCommand({ workspaceId, command, scope? })` plans against the current
replicas (`scope` names the list a `move` happened in, default `team`) and
writes session fields to the meta Flock and sections to the workspace Flock,
one append each; it returns `{ writes }`, 0 when the planner refused. Each write
stages on a temporary cloned Flock, appends once, and imports into the live
replica via `importJson` only after server confirmation so failed appends never
dirty live replicas or trigger redundant re-bootstraps, and `StreamsCrdt` never
double-uploads. `snoozePresets()` resolves the four presets
on the server clock. Every send clears Later / Settled on the conversation it
belongs to (a Tab or side chat resolves to its conversation, `touchOnSend`): a
dispatch in its pointer append, Loro or Roost, and a guide or an accepted edit
and resend in an append of its own. A new top-level conversation gets the top
Focus `orderKey` (`newSessionOrder`).
`contract/fixtures/catalog-status-view.json` is a decoded catalog with both.

## Catalog recovery

Each bootstrap/catch-up window has a 16 MiB input and 100-page catch-up budget.
The bootstrap budget includes its snapshot; reaching `upToDate` resets both
counters for the next window. Transient read retries retain the current budget
and replica. A limit after a previously synchronized replica discards it and
bootstraps the latest snapshot; a fresh bootstrap that still exceeds the limit
stops that stream. Writes are never replayed.

Healthy `:meta` publishes `catalog` / `synced` pairs independently of machine
streams. Machine projections remain at their last synchronized value while
pending or failed; a machine with no projection contributes no projects.
`syncError` describes metadata unavailability, while machine failures emit
`diagnostic` with `sync_error:<reason>` and clear only that target's readiness.
Creation and other machine operations retain their target readiness checks.

Catalogs and cached settings compare a newer snapshot offset with the retained
cursor using exact decimal byte arithmetic. After the first backlog response,
catalogs check HEAD once per catch-up window; cached settings check before their
read. The estimate uses the last downloaded snapshot size: switch only when
backlog bytes exceed `max(256 KiB, snapshotBytes / 2 + tail - snapshotOffset)`.
HEAD has a two-second budget and failures retain incremental reads. A proposed
replacement must be fully caught up and within the existing input budget before
it replaces the old replica; larger or incomplete candidates keep incremental
catch-up. This is an estimate, not a guarantee about the newest snapshot size.

Frame imports share a 12 ms cooperative slice across bootstrap parts and yield
macrotasks between slices, checking cancellation before further imports. Binary
snapshot imports yield before execution; a single JSON parse or Wasm call cannot
be preempted. Machine initialization has two slots through first sync; metadata
and live reads bypass them. A 16 ms publication window coalesces bursts using the
current scope. Machine catalog and provider projections reuse one Flock scan.
