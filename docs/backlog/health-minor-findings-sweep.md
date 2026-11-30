# Sweep the remaining minor audit findings

**Track:** Code health   **Depends on:** nothing

## What this is

The catch-all closing round ("R14") of the 2026-07-08 audit — everything
small that remains open, enumerated here so nothing hides behind a label.

**Two latent correctness bugs** (small, but real bugs waiting on
unlucky inputs):

- **Unbudgeted sync-request size (COR3-28).** The "what I already have"
  summary sent when requesting missing data is an unbounded list; a node
  whose summary for one stream outgrows the message size limit can
  advertise that stream but never pull it — a permanent, silent stall.
  Bound it the same way the digests were.
- **Payloads are held by reference, not copied (COR3-30).** An application
  that reuses a scratch buffer after appending can corrupt what gets
  stored and synced — and because entry equality ignores payload bytes,
  local and remote copies can differ silently. Copy at the public API
  boundary.
- **`appendAll` registers a phantom empty stream on a rejected batch.**
  `getOrPut` creates the stream-map entry before the batch is validated,
  so a batch rejected in full still leaves behind an empty stream — a
  stream that reads as having been written when it never was. Surfaced by
  the Kotlin port's Batch KT-B review, which found the identical shape on
  the Dart side and fixed it on the Kotlin side (`fb0cd32`); see the
  [twin-divergence register](kt-normalize-twin-divergences.md)'s
  `appendAll` phantom-stream row. Validate before the `getOrPut`, same fix
  shape.
- **A first-cycle `nextDelay` throw escapes `GenerationScheduler.start()`
  synchronously.** The scheduler calls `nextDelay()` as the argument to
  `timePort.delay(...)`, so on the first cycle a throwing `nextDelay`
  propagates out of `start()` while on every later cycle the same throw
  reaches `onSchedulingError` — one defect, two failure surfaces. Surfaced
  by the Kotlin port's Batch KT-C review, whose port calls `nextDelay()`
  inside the loop's own error handling and is uniform; see the
  [twin-divergence register](kt-normalize-twin-divergences.md)'s
  `nextDelay` error-uniformity row. Move the call inside the scheduled
  chain, same shape as the Kotlin side.

**Transport behavior minors** (each small; none has another home):

- Silent code paths in the BLE transport that swallow outcomes without a
  log conduit (MIN-14), and its pending-send count excluding the message
  currently in flight (MIN-15).
- Maps keyed by radio address that grow without pruning under iOS address
  rotation (MIN-17).
- The Nearby transport's robustness edges: an unguarded parse of the
  peer's advertised name can throw on hostile input (MIN-18), and it has
  no reconnect/backoff/adapter-state handling at all (MIN-19).
- The BLE send queue's remaining halves of MIN-16 (per-lane aging and
  queue metrics; the depth ceiling itself is
  [its own item](engine-send-queue-depth-cap.md)).
- The stalled-range probe-marking clock split: Dart reads `timePort.nowMs`
  separately when shaping a request and when marking its probes, so a probe
  window opening during the send's latency is consumed by a request that
  was shaped for that author (2026-09-01 kt port review; kt already fixed
  it — capture the shaping instant once and pass it to `markProbed`).
- Per-channel cleanup for the sync engine's per-peer bookkeeping: removing
  a channel clears neither the merger's reported-gap dedup nor the
  stalled-range registry (2026-09-01 branch review, finding 6) — both
  linger until peer removal or `stop()`, an unbounded-in-principle map in
  long-lived processes with ephemeral channels. Fix both with one
  clear-for-channel seam.
  **Done (2026-11-30, Dart stream-exclusion branch):** `GossipEngine.clearPendingForChannel`
  is that seam and `ChannelService.removeChannel` runs it inside the
  removal's own span; it clears the pulls, reported gaps, stalled ranges
  and buffered reactive pushes of the channel.
- `MaterializationService.foldEntries` and `reset` join their materializers
  with `Future.wait`, which surfaces only the first failure and drops the
  others — against the no-silent-errors rule (every failure must be logged
  or reach `ErrorCallback`). Kotlin keeps them all. Pre-existing; found in
  the stream-exclusion branch's review (2026-11-30). Report each failure,
  not just the first.
- The coordinator's channel-map reloads are last-writer-wins: `start()`'s
  second load, `createChannel`, `removeChannel` and `resume()` each list
  the channels from the repository and hand the result to the engine's
  `setChannels`. On a repository whose reads can complete out of order, an
  older listing can land after a newer one and overwrite it, so the engine
  forgets a channel just created or keeps one just removed until the next
  reload. Pre-existing; found in the stream-exclusion branch's final review
  (2026-11-30). Serialize the reloads, or drop a listing older than the one
  already applied.
- Digest handling can write an authorship floor into a removed channel's
  cleared store. `GossipEngine._evaluateStreamDigest` gates on the engine's
  channel map, then reads the version vector and may call
  `adoptVersionFloor` with no stream lock; a digest handled between a
  removal's `clearChannel` and the coordinator's `setChannels` refresh reads
  an empty vector and re-creates `{local: N}`, which outlives the removal.
  Narrow (the floor names only our own authorship; a recreated channel that
  peers still hold adopts the same floor anyway) and pre-existing; found in
  the stream-exclusion branch's final review (2026-11-30). Kotlin closes it:
  `PullPlanner.decidePull` runs each stream's step under the stream lock and
  re-checks the stream through the channel repository first. Dart flow-back:
  the same span and re-check around the per-stream decision, then twin the
  three planner pins listed as untwinned in
  `channel_service_stream_exclusion_test.dart`.
- `Coordinator.dispose()` awaits each materializer state stream's close in
  turn, and a broadcast close completes only once every subscriber has taken
  done, so dispose never completes while a state subscriber is paused. No
  lock is held, so nothing else wedges; pre-existing, found in the
  stream-exclusion branch's final review (2026-11-30). Report close failures
  without awaiting them, as removal now does.
- ADR-001 still says the library uses no locks or synchronization
  primitives; since 2026-11-30 the sync context has `StreamLocks`, async
  mutual exclusion within the one isolate. Add a dated amendment.

**Hygiene** (the rest of the MIN-series and actionable observations):
dead types and phantom events (MIN-4/5/6/7, OBS-9's vestigial API),
retention-policy input validation, safe parsing (`tryParse`),
documentation drift, unused dependencies, persistence-call multiplicity
for pluggable stores (MIN-10/OBS-6), and naming normalization across the
transports (OBS-7). A reusable `EntryRepository` conformance suite
(restart-survival of high-water marks and compaction floors across a
process restart) is where COR3-8's guarantee ultimately lives for a
persistent implementation — there's only the in-memory one today, so
"restart" is moot until one exists; future work when it does.

**Wire-scheduling audit minors (the 2026-08 audit's R9 tail):** the
remaining small findings WIRE4-16, -17, -18, -21, -22, -24, -26, -28,
and -30 through -36 — each graded small in that audit's recommendations
table; sweep them the same way (the doc-drift half of -34 was already
fixed with the pacing work; -19 piggybacking grew into
[its own item](engine-digest-on-probe-piggyback.md)).

**Docs links pass:** rename the bounded-context ADR file
(`010-ddd-layered-architecture.md`) to match its rewritten title and
update every inbound link (GLOSSARY, backlog files, specs) in one sweep.

## Why it matters

Individually small; collectively they are the gap between "audited" and
"clean". The two latents above deserve to be fixed first — they are
bugs, not polish.

## Seeds

- The example chat app's settings sheet
  (`examples/gossip_chat/lib/presentation/screens/settings_sheet.dart`)
  still describes the core's probing as "SWIM", including a user-visible
  "SWIM probe interval" label, and its pinning test asserts that exact
  label text
  (`examples/gossip_chat/test/presentation/screens/settings_sheet_test.dart`);
  the core renamed the mechanism to failure detection on 2026-09-18 (the
  transport packages already followed, C10), and these should too.
- One Bluetooth-transport integration test (the reconnect-during-a-chunked-send
  case in the adverse link-supersession suite) is timing-sensitive: it passes
  every time on its own and on the main branch, but has failed once inside
  the concurrent whole-monorepo run (2026-09-18). Either give it a
  deterministic wait or mark the harness expectation it depends on.

## Related

- Findings COR3-28, COR3-30, and the MIN-/OBS-series in
  [audits/2026-07-08-comprehensive-audit.md](../audits/2026-07-08-comprehensive-audit.md).
- **OBS-3 (the responder's digest fitting never rotated) shipped** — the
  responder path now has its own rotation cursor, independent of the
  requester's, so an over-budget response covers every stream across
  successive exchanges instead of truncating the same tail forever.
- SWIM probe-timing observations (OBS-4/OBS-5) live with
  [the failure-detection threshold item](engine-swim-threshold-tuning.md).
- Test-port production-fidelity (MIN-13) lives with
  [the harness quality-of-life item](testing-harness-niceties.md).
- [One Bluetooth link per device pair in a mesh](engine-mesh-connection-tiebreak.md)
  — the tie-break/star documentation drift named by the audit was fixed
  with that item.
