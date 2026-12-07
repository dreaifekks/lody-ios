# Upstream Roost 0.4.0 replica snapshot

The browser Roost 0.4.0 replica (`packages/components/src/lib/roost-history-replica.ts`,
`packages/components/src/lib/roost-replica/*`, `json-value-equal.ts`) and shared
session-data / Streams routing support files are copied from public Lody commit
[`0450059f8459732116e5f6f8df4342d5bfd6f475`](https://github.com/LodyAI/Lody/commit/0450059f8459732116e5f6f8df4342d5bfd6f475)
(Milestone 4 Parts 1–3: `#3675`, `#3676`, `#3677`).

Mobile adds three thin direct-write/reconciliation methods on `RoostHistoryReplica`
(`lookupUserTurnById`, `writeNoticeState`, and `waitForUploadAck`) in
`roost-replica/direct-writes.ts` and `roost-history-replica.ts` so mobile Outbox
reconciliation and proposal-notice decisions run directly over `{workspaceId}:sh:{sessionId}`
without legacy owner history RPC tokens.

`packages/acp-extension-dsh/src/capabilities.ts` is from its upstream submodule
commit `b1b0735fd8c38d191c87d6fbd14f7a27c0f0421e`, with its
[license](../../licenses/acp-extension-dsh-LICENSE.txt) in the runtime package.
The public `acp-extension-core` dependency is pinned to `0.3.0`.

To refresh, export each file's repository-relative path from its recorded public
source commit. Keep the three browser export selectors (`entry.ts`, `shared-entry.ts`,
`session-data.ts`) local; they select public APIs without implementing Roost behavior.

The runtime bundle uses `@loro-dev/roost@0.4.0` bundled into `src/runtime/upstream-roost.js`
while externalizing `effect`, `@loro-dev/streams-client`, and `@loro-dev/streams-crdt`
(and `@loro-dev/streams-crdt/effect`) so both iOS and Android share one runtime copy of
Effect and the workspace Streams WebSocket multiplexer. Run
`node scripts/build-upstream-roost.mjs` to regenerate `src/runtime/upstream-roost.js`.
The iOS asset build verifies the module. Android's runtime snapshot carries the verified
browser module and its license files.
