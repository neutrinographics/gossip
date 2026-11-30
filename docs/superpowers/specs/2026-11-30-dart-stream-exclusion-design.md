# Stream exclusion for the Dart library — design

**Status:** draft for the owner's approval, 2026-11-30. **Item:** step 1 of
the [baseline assessment](https://claude.ai/artifact/CQPVfPJJotayqdSMNCAeVU)
(bugs 1, 2 and 14; drift item 1; parity gap 3), approach A chosen by the
owner the same day. **Applies to:** `gossip` (the Dart core) only. The
Kotlin library has carried this shape as `StreamLocks` since its
architecture remediation (September 2026); this closes the gap in the
direction Kotlin is ahead. **Register rows touched:** none closed by name;
one new row recording that the Dart holder has no `withStreams` cancellation
story because Dart futures cannot be cancelled.

## Intent

Everything that reads and then writes one stream's entries on a Dart node
runs one at a time per stream: a local append and its fold, an inbound
merge and its fold, a compaction with its materializer reset, and a channel
removal. Today three private task chains serialise three of those paths
against themselves and nothing serialises them against each other, so a
materializer can fold an entry twice and a merge can land in a channel that
has just been cleared. After this change the Dart node holds one lock
holder for the whole sync context, the shape Kotlin already has, and the
two corruption bugs cannot occur.

## Goals

- One holder, `StreamLocks`, in the sync application layer: a per-stream
  lock around every read-then-write span and a per-channel lock around
  channel creation, stream creation, membership changes and removal.
- Removal is one span: channel lock, then every stream lock of the channel,
  then dispose the materializers, clear the entries, delete the aggregate,
  tell the engine to forget the channel, emit `ChannelRemoved`.
- The engine forgets a removed channel completely: outstanding pulls,
  reported-gap dedup, stalled ranges, buffered reactive pushes.
- A channel created while the coordinator is loading its channels during
  `start()` is handed to the engine (bug 14).
- Every Kotlin test that pins the shared behaviour has a Dart twin where
  the behaviour exists on a single isolate.

## Non-goals

- No wire change. No change to what is folded, only to when.
- No change to the materializer cursor model, the out-of-order rule or the
  full-rebuild cost (assessment bug 4 is step 2, its own design).
- No move of `KeyedTaskChain` or `GenerationScheduler` out of
  `shared/domain/services` (assessment drift item 7 is step 6, the gate
  batch). The new primitive is placed where that batch will want it.
- No cancellation semantics. Dart futures cannot be cancelled, so Kotlin's
  `NonCancellable` destructive span and its claim-and-release quiescence
  have no counterpart; the lock alone gives the ordering.

## Anti-goals

- A second private chain anywhere in the sync context. The whole point is
  that exclusion only one side observes is no exclusion.
- A lock that can be dropped. Kotlin's holder deliberately never evicts a
  lock, because no moment can be shown free of holders. Same here.
- Locks taken inside the domain. The holder is application infrastructure
  wired by the composition root; aggregates and domain services stay pure.

## Approaches considered

**A. Port the holder (chosen, 2026-11-30).** One `StreamLocks` with
`withChannel`, `withStream` and `withStreams`, taken by append, merge,
compaction, create and remove; removal as Kotlin's span; a clear-for-channel
seam on the engine. Closes both bugs, the drift item and the parity gap in
one shape, and Kotlin's tests are the pins to mirror.

**B. Patch the two paths.** Cursor-guard the incremental fold and give
removal a tombstone the merge re-checks after its awaits. Smaller, but
compaction still races merges, the three chains stay, and the structural
cause of the next bug stays with them. Rejected.

**C. Serialise everything on the entry repository.** Make the repository
the lock by routing folds through it. Rejected: the repository is a port
the application provides, and a persistent implementation cannot be asked
to serialise application-level spans it knows nothing about.

## Design

### The primitive

`AsyncLock` is a small mutual-exclusion value: `Future<T> synchronized<T>(
Future<T> Function() body)` runs bodies one at a time in arrival order, and
a body that throws releases the lock for the next. It is a completer queue,
the same idiom `KeyedTaskChain` already uses, with one difference: a holder
can hold several locks at once and release them all, which a chain of
futures cannot express. It lives in `shared/domain/services/async_lock.dart`
beside `KeyedTaskChain`, with a doc comment naming it as the thing the gate
batch (step 6) will move to `shared/infrastructure` together with its
sibling. Single-isolate, so no atomics; the only subtlety is that
re-entrancy is a deadlock, and the holder's doc states the one nesting order
that is allowed.

### The holder

`StreamLocks` lives in `sync/application/stream_locks.dart`, mirroring
Kotlin's file and doc line for line where the semantics match:

- `withChannel(channelId, body)`: serialises every load-modify-save span
  over one channel aggregate, and channel creation.
- `withStream(channelId, streamId, body)`: serialises every read-then-write
  span over one stream's entries.
- `withStreams(channelId, streamIds, body)`: holds every listed stream's
  lock for the span, acquired in sorted order and released in reverse,
  whether the body returned or threw.

Nesting order: a channel lock may be held while stream locks are taken,
never the reverse. Removal is the one path that holds both. A lock is
minted on first use and never dropped.

The coordinator builds one `StreamLocks` in `Coordinator.create()` and hands
the same instance to `ChannelService`, `MaterializationService` and
`GossipEngine`, which passes it to the `DeltaMerger` it builds. The engine
also takes the `ChannelRepository`, as Kotlin's engine and merger do, so the
merger can re-check a stream's existence inside its span against the
repository rather than against the engine's channel map, which the
coordinator refreshes only after removal returns. The repository is passed
rather than a `streamExists` callback because the merger's question is a
domain port's to answer, a callback would hide the dependency the merger
really has, and it is the twin's shape; the engine only carries it. There
is no default on any of the four: a service built without the holder is a
construction error, so a test cannot accidentally run on a private holder. The
null-repository mode `ChannelService` supports is unchanged, and the locks
are taken in it too; a lock around a span that writes nothing costs
nothing and keeps one rule.

### Who takes which lock

| Path | Today | After |
| --- | --- | --- |
| `ChannelService.appendEntry` | `_appendChain` per stream | `withStream` around read-sequence, stamp, append, emit, fold |
| `ChannelService.createChannel`, `createStream`, `addMember`, `removeMember`, `setRetentionPolicy`, `registerMaterializer` | nothing | `withChannel` around load-modify-save; registration keeps Dart's rule that a materializer may be registered before its stream exists (Kotlin refuses a missing channel; the lock alone closes the register-during-removal race) |
| `ChannelService.resetState`, `removeEntries` (public, also reached from `EventStream`) | nothing | `withStream`; `compactStream` calls private unlocked variants of both inside its own span, since the lock is not re-entrant |
| `ChannelService.compactStream` | nothing | `withStream` around read, prune, version read, materializer reset, emit |
| `ChannelService.removeChannel` | nothing | the removal span below |
| `DeltaMerger.merge` | `_mergeChain` per stream | `withStream` around filter, tail read, append, fold callback, continuation decision |
| `MaterializationService.foldEntries` / `reset` | `_ops` per materializer | called only from inside a stream span; `_ops` is removed |
| `MaterializationService.getState` first-use initialisation | `_ops` per materializer | `withStream` taken by the materialization service itself, so an initialisation cannot read a stream a removal is clearing; `ChannelService.getState` must not lock around it. `MaterializerState` gains a `disposed` mark set by `dispose()`; inside the span `getState` looks its state up again and answers null when the state is gone or disposed, Kotlin's `withLive` answer |

`_appendChain`, `_mergeChain` and `_ops` are deleted. The materializer
service keeps no chain of its own: ordering per materializer follows from
ordering per stream, since every materializer of a stream is folded inside
that stream's span.

### The removal span

```
removeChannel(channelId, forget):
  withChannel(channelId):
    channel = repository.findById(channelId); if null return false
    withStreams(channelId, channel.streamIds):
      materializationService.disposeChannel(channelId)
      entryRepository.clearChannel(channelId)
      channelRepository.delete(channelId)
      forget(channelId)
      emit ChannelRemoved
    return true
```

`forget` is the engine's new `clearPendingForChannel(channelId)`, passed in
by the coordinator exactly as Kotlin passes it, so the engine's bookkeeping
is cleared inside the span and a channel recreated under the same id starts
clean. It drops outstanding pulls (`OutstandingPullTracker.clearForChannel`,
which exists and has no caller), reported gaps
(`DeltaMerger.clearReportedGapsForChannel`, new), stalled ranges
(`StalledRangeRegistry.clearForChannel`, new) and buffered pushes
(`ReactivePusher.clearForChannel`, new). The coordinator still refreshes the
engine's channel map after the service returns, as today.

A merge that was already past the engine's ingestion guard when the removal
began waits on the stream lock and, inside its span, re-checks that the
stream still exists through the repository before appending; a stream the
removal took is logged at trace and the merge returns without merging,
Kotlin's "a stream removed while the merge waited is not merged into".

### Accepted residuals

Two interleavings remain outside the span, both harmless and both pinned
on Kotlin, so they are recorded rather than closed:

- Between the removal span ending and the coordinator refreshing the
  engine's channel map, a round the removal's news woke can still plan a
  pull for the removed channel. Its answer is rejected by the merger's
  in-span re-check, and the pull expires on its own. A pin: a pull planned
  into a removal takes no stalled-range mark and merges nothing.
- A reactive push whose debounce copied its batches before `forget` ran
  still sends the removed channel's entry once; the receiver drops it as a
  channel it does not hold.

### Channel creation during start

`Coordinator.start()` loads the channel map and hands it to the engine
before the state becomes running, and must keep doing so: the invariant is
that no window exists in which the state says running while the engine is
not listening. A `createChannel` that completes between the load and the
transition is lost until the next restart. After the transition the
coordinator loads once more and hands the engine the fresh map through
`setChannels`, re-checking the lifecycle epoch and state after that await
exactly as `resume()` does, so a `stop()` interleaved with the second load
wins. The cost is one repository listing per start.

### What does not change

- The engine's ingestion guard stays where it is, before the merge: it reads
  engine-owned channel state. The in-span re-check is the merger's.
- `foldMergedEntries` is still called from the coordinator's
  `_handleEntriesMerged`, which the merger awaits inside its span, so the
  merged fold is under the stream lock without the coordinator knowing
  about locks.
- Compaction's auto loop and `compactAll` call `compactStream`, which takes
  the lock itself; the loop takes none.

## Tests

Kotlin's `ChannelServiceConcurrencyTest` has twenty-four pins; the ones
whose behaviour exists on a single isolate get a Dart twin under
`test/sync/application/`, driven by a repository fake whose reads and writes
park on completers so the test chooses the interleaving:

- `stream_locks_test.dart`: two holders of one stream run one after the
  other; `withStreams` acquires in sorted order and releases every lock when
  the body throws; a stream lock and a channel lock are independent.
- `channel_service_stream_exclusion_test.dart`: an append and a merge to
  one stream do not interleave; compaction and an append do not interleave;
  an inbound merge racing `removeChannel` cannot land an entry after the
  clear; an inbound merge racing `compactStream` cannot fold onto a state
  compaction has rebuilt; a repeat `createStream` cannot overwrite a stream
  another caller creates meanwhile; two concurrent `createChannel` calls
  persist the channel once; a `createChannel` that parks between its lookup
  and its save cannot erase a stream another joiner registers meanwhile; a
  channel with many streams is removed and its locks are all released; the
  engine forgets a removed channel while a recreation of it is still
  queued; `compactAll` reports nothing when a removal takes the channel
  between the listing and the stream lock; an inbound floor adoption racing
  `removeChannel` cannot outlive the clear; a continuation decided inside a
  merge keeps nothing in flight across a removal that follows; a pull
  planned into a removal takes no mark and merges nothing.
- `materialization_service_test.dart` additions: a rebuild and an
  incremental fold queued behind it fold each entry exactly once (the
  double-fold reproduction, written first and red on main, driven by an
  explicit `withStream` held around the out-of-order fold since the fold
  itself takes no lock); a first-use initialisation waits for a removal in
  flight and answers null; an operation that queued behind a disposal
  neither folds nor resurrects the state.
- `delta_merger_test.dart` addition: a stream removed while the merge
  waited is not merged into.
- `gossip_engine_channel_scope_test.dart` addition: `clearPendingForChannel`
  drops pulls, gaps, stalled ranges and buffered pushes for that channel and
  nothing for another.
- `coordinator` addition: a channel created during `start()`'s load is
  gossiped without a restart (bug 14, red on main).
- The existing append-race and append-compaction-race tests keep passing
  on the new holder. `KeyedTaskChain` and its tests stay as they are; only
  the three chain fields are deleted.

Kotlin pins with no Dart twin, recorded in the test file's header: the
cancellation set (an append cancelled inside the fold, a removal cancelled
while it waits, a registration during a removal's wait), since Dart cannot
cancel a future.

## Documentation, in the same PR

- `CLAUDE.md` (gossip): a paragraph under the core package on `StreamLocks`,
  the nesting order, and that removal is the one path holding both.
- `docs/backlog/health-minor-findings-sweep.md`: the per-channel cleanup
  line marked done by this item.
- `docs/backlog/kt-normalize-twin-divergences.md`: the removeChannel row
  closed; the new cancellation row added.
- `docs/roadmap.md`: the assessment's step 1 recorded under the current
  focus.

## Left to the builder

- Whether `AsyncLock` exposes a `tryLock` for a diagnostic; the design needs
  only `synchronized`.
- The trace wording for a merge that finds its stream gone; mirror
  Kotlin's.
- Whether the Dart `withStreams` sorts by `StreamId.value` string order
  (Kotlin does); any total order will do.
- The engine's constructor gains two required parameters (`StreamLocks`,
  `ChannelRepository`); the test harness and its construction sites follow.

## Follow-up outside this item

- Step 2 of the assessment (materializer cost on merge) changes the fold's
  cursor model; it builds on this holder and must not reintroduce a chain.
- Step 6 moves `AsyncLock` and `KeyedTaskChain` to infrastructure with the
  lock-placement gate.
