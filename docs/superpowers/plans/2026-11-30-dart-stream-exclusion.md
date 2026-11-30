# Dart Stream Exclusion Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** One `StreamLocks` holder serialises every read-then-write span over a stream and every load-modify-save span over a channel in the Dart core, so a materializer cannot fold an entry twice and a merge cannot land in a channel that has been cleared.

**Architecture:** A small `AsyncLock` primitive beside `KeyedTaskChain`; a `StreamLocks` holder in `sync/application` mirroring Kotlin's (`withChannel`, `withStream`, `withStreams`); `ChannelService`, `MaterializationService`, `GossipEngine` and the `DeltaMerger` it builds all take the one instance the coordinator builds. The three private chains are deleted. Removal becomes one span that clears entries, materializers, the aggregate and the engine's per-channel bookkeeping through a new `clearPendingForChannel` seam.

**Tech Stack:** Dart 3 (`packages/gossip`, pure Dart, `dart test`), single isolate (ADR-001).

**Spec:** `docs/superpowers/specs/2026-11-30-dart-stream-exclusion-design.md`

## Global Constraints

- All work in `packages/gossip`; run tests from that directory with `dart test <file>`; the full suite is `dart test` (about 1,530 tests on main).
- Container setup: see project memory `gossip-container-setup` (download the Dart SDK, slim the workspace `pubspec.yaml` without committing it, format with `dart format --language-version=3.10`).
- Boundary rule: `sync/` imports `shared/` and itself only; `test/architecture/boundary_test.dart` must stay green.
- No silent errors: every caught exception is logged or emitted via `ErrorCallback`.
- No defaults for `StreamLocks` on any constructor. A service built without one fails to compile.
- The lock is not re-entrant; a channel lock may be held while stream locks are taken, never the reverse.
- Comments say why, never how. Doc comments mirror Kotlin's `StreamLocks.kt` where the semantics match.
- Commit after every task; no model identifiers in commit messages.

## Review Focus

- A body that throws inside `withStream` must release the lock; the next holder runs. Pinned in Task 1.
- `withStreams` on an empty stream list runs the body with nothing held and releases nothing. Pinned in Task 2.
- `compactStream` must not call the public locked `resetState`/`removeEntries` from inside its own span (self-deadlock). Pinned in Task 4 by the compaction-vs-append test completing.
- A merge whose stream was removed while it waited must return without appending and without issuing a continuation, and log at trace. Pinned in Task 6.
- `removeChannel` on a channel with no streams takes the channel lock and no stream locks, and still clears the engine. Pinned in Task 7.

---

### Task 1: `AsyncLock`

**Files:**
- Create: `lib/src/shared/domain/services/async_lock.dart`
- Test: `test/shared/domain/services/async_lock_test.dart`

**Interfaces:**
- Produces: `class AsyncLock { Future<T> synchronized<T>(Future<T> Function() body); Future<void> acquire(); void release(); bool get isLocked; }`. `synchronized` is `acquire`, run, `release` in a `finally`. `acquire` queues in arrival order.

- [ ] **Step 1: Write the failing tests**

```dart
test('bodies run one at a time in arrival order', () async {
  final lock = AsyncLock();
  final order = <String>[];
  final first = Completer<void>();
  final a = lock.synchronized(() async { order.add('a-in'); await first.future; order.add('a-out'); });
  final b = lock.synchronized(() async { order.add('b-in'); });
  await Future<void>.delayed(Duration.zero);
  expect(order, ['a-in']);
  first.complete();
  await Future.wait([a, b]);
  expect(order, ['a-in', 'a-out', 'b-in']);
});

test('a body that throws releases the lock for the next holder', () async {
  final lock = AsyncLock();
  await expectLater(lock.synchronized(() async => throw StateError('x')), throwsStateError);
  expect(lock.isLocked, isFalse);
  expect(await lock.synchronized(() async => 42), 42);
});

test('acquire and release pair across awaits', () async {
  final lock = AsyncLock();
  await lock.acquire();
  expect(lock.isLocked, isTrue);
  final waiter = lock.acquire();
  lock.release();
  await waiter;
  expect(lock.isLocked, isTrue);
  lock.release();
  expect(lock.isLocked, isFalse);
});

test('release without a holder throws', () {
  expect(() => AsyncLock().release(), throwsStateError);
});
```

- [ ] **Step 2: Run to verify they fail**

Run: `dart test test/shared/domain/services/async_lock_test.dart`
Expected: FAIL, `AsyncLock` undefined.

- [ ] **Step 3: Implement `AsyncLock` in `lib/src/shared/domain/services/async_lock.dart`**

A completer queue: `acquire` returns immediately when unlocked, else appends a `Completer<void>` and awaits it; `release` completes the head waiter or unlocks. Doc comment: why it exists (a holder can hold several locks and release them all, which a future chain cannot express), that it is not re-entrant, and that the gate batch moves it to `shared/infrastructure` with `KeyedTaskChain`.

- [ ] **Step 4: Run to verify they pass**

Run: `dart test test/shared/domain/services/async_lock_test.dart`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add lib/src/shared/domain/services/async_lock.dart test/shared/domain/services/async_lock_test.dart
git commit -m "Add AsyncLock, a mutual-exclusion value a holder can take several of"
```

---

### Task 2: `StreamLocks`

**Files:**
- Create: `lib/src/sync/application/stream_locks.dart`
- Test: `test/sync/application/stream_locks_test.dart`

**Interfaces:**
- Consumes: `AsyncLock` (Task 1).
- Produces: `class StreamLocks { Future<T> withChannel<T>(ChannelId channelId, Future<T> Function() body); Future<T> withStream<T>(ChannelId channelId, StreamId streamId, Future<T> Function() body); Future<T> withStreams<T>(ChannelId channelId, Iterable<StreamId> streamIds, Future<T> Function() body); }`. Locks are minted on first use and never dropped. `withStreams` sorts by `StreamId.value`, acquires in order, releases in reverse in a `finally`.

- [ ] **Step 1: Write the failing tests** (mirror Kotlin's `StreamLocksTest`)

```dart
test('two holders of the same stream run one after the other', ...);   // same shape as AsyncLock's order test, through withStream
test('withStreams takes locks in sorted order and releases them all on failure', () async {
  // hold stream 'b' from outside; start withStreams(['c','a','b']) whose body throws;
  // assert it is parked until 'b' is released, then throws, then every lock is free
  // (a follow-up withStream on each of a, b, c completes without waiting).
});
test('a stream lock and a channel lock are independent', ...);          // withChannel parked does not block withStream on that channel
test('withStreams with no streams runs the body holding nothing', () async {
  expect(await locks.withStreams(channel, const [], () async => 1), 1);
});
```

- [ ] **Step 2: Run to verify they fail**

Run: `dart test test/sync/application/stream_locks_test.dart`
Expected: FAIL, `StreamLocks` undefined.

- [ ] **Step 3: Implement `StreamLocks` in `lib/src/sync/application/stream_locks.dart`**

Two maps, `Map<(ChannelId, StreamId), AsyncLock>` and `Map<ChannelId, AsyncLock>`. Port Kotlin's class and member doc comments, dropping the cancellation and `LockPlacementTest` sentences; state the nesting order and that removal is the one path holding both.

- [ ] **Step 4: Run to verify they pass**

Run: `dart test test/sync/application/stream_locks_test.dart`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add lib/src/sync/application/stream_locks.dart test/sync/application/stream_locks_test.dart
git commit -m "Add StreamLocks, the sync context's one holder for stream and channel exclusion"
```

---

### Task 3: `MaterializationService` on the holder

**Files:**
- Modify: `lib/src/sync/application/materialization/materialization_service.dart` (constructor, `getState`; `_ops` stays until Task 7, when the stream span exists on every fold path)
- Modify: `lib/src/sync/application/materialization/materializer_state.dart` (`bool disposed`, set by `dispose()`)
- Modify: every `MaterializationService(` construction site (7 files; `grep -rln "MaterializationService(" lib test`)
- Test: `test/sync/application/materialization/materialization_service_test.dart` (or the existing materialization test file; add there)

**Interfaces:**
- Consumes: `StreamLocks` (Task 2).
- Produces: `MaterializationService({required EntryRepository entryRepository, required StreamLocks locks})`. `getState` first-use initialisation runs inside `locks.withStream`, re-looks the state up by key inside the span, and returns null when it is gone or `disposed`. `MaterializerState.disposed` is true after `dispose()`. The `StreamLocks` built in the coordinator here is the one instance Tasks 4, 6 and 7 pass on.

- [ ] **Step 1: Write the failing test**

```dart
test('a first-use initialisation waits for the stream lock', () async {
  // hold locks.withStream(channel, stream) from outside with a completer;
  // call service.getState<int>(channel, stream) on an uninitialised materializer;
  // after a microtask the materializer's initial() has NOT been called;
  // release; await getState; initial() called once.
});
test('a first-use initialisation parked behind a disposal answers null', () async {
  // hold the stream lock; call getState on an uninitialised materializer; while parked,
  // service.disposeChannel(channel); release; getState returns null and initial() was never called.
});
```

- [ ] **Step 2: Run to verify it fails**

Run: `dart test test/sync/application/materialization/ --name "first-use"`
Expected: FAIL, no `locks` parameter.

- [ ] **Step 3: Implement**

Add the required `locks` parameter; add `disposed` to `MaterializerState`; wrap `getState`'s initialisation in `locks.withStream` with the in-span re-lookup and null answer. Leave `_ops`, `foldEntries` and `reset` as they are. Update the 7 construction sites with `locks: StreamLocks()` in tests; in `Coordinator.create` build one `final streamLocks = StreamLocks();` before the services and pass it here (Tasks 4 and 6 pass the same local).

- [ ] **Step 4: Run the materialization tests and the full suite**

Run: `dart test test/sync/application/materialization/ && dart test`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add -A lib test
git commit -m "Materialization's first-use initialisation takes the stream lock and answers null after a disposal"
```

---

### Task 4: `ChannelService` on the holder

**Files:**
- Modify: `lib/src/sync/application/channel_service.dart` (constructor; `appendEntry`, `createChannel`, `_withChannel`, `registerMaterializer`, `resetState`, `removeEntries`, `compactStream`; delete `_appendChain`)
- Modify: every `ChannelService(` construction site (14 files)
- Test: `test/sync/application/channel_service_stream_exclusion_test.dart` (new), existing race tests unchanged

**Interfaces:**
- Consumes: `StreamLocks`.
- Produces: `ChannelService({..., required StreamLocks locks, ...})`; private `_resetStateUnlocked(ChannelId, StreamId)` and `_removeEntriesUnlocked(ChannelId, StreamId, List<LogEntryId>)` used by `compactStream`.

- [ ] **Step 1: Write the failing tests** (mirror Kotlin's `ChannelServiceConcurrencyTest` names)

Use a delegating `EntryRepository` fake whose `append`/`appendAll`/`removeEntries` park on a completer the test completes, built once in `test/support/parking_entry_repository.dart` (create it in this task; Tasks 6 and 7 reuse it).

```dart
test('an append and a compaction to the same stream do not interleave', ...);          // compaction parked in removeEntries; append issued; append's entry lands after the prune
test('two concurrent createChannel calls persist the channel once', ...);              // repository save count == 1, one ChannelCreated
test('a repeat createStream cannot overwrite a stream another caller creates meanwhile', ...);
test('resetState waits for an append in flight on the stream', ...);                   // public resetState parked behind an append parked in append()
test('a createChannel that parks between its lookup and its save cannot erase a stream another joiner registers meanwhile', ...); // channel repo fake parks findById; second caller creates channel+stream; first resumes; stream survives
```

- [ ] **Step 2: Run to verify they fail**

Run: `dart test test/sync/application/channel_service_stream_exclusion_test.dart`
Expected: FAIL (no `locks` parameter; interleavings observed).

- [ ] **Step 3: Implement**

`appendEntry`: replace `_appendChain.enqueue` with `_locks.withStream(channelId, streamId, () => _appendEntryNow(...))`; delete `_appendChain`. `createChannel` and `_withChannel`: wrap the whole body in `_locks.withChannel`. `registerMaterializer`: `withChannel`, no existence check. `resetState` and `removeEntries`: `withStream` around a private unlocked variant; `compactStream`: `withStream` around the whole body, calling the unlocked variants. `compactAll` unchanged. Update the 14 construction sites.

- [ ] **Step 4: Run the new file, the existing race tests, then the full suite**

Run: `dart test test/sync/application/channel_service_stream_exclusion_test.dart test/sync/application/channel_service_append_race_test.dart test/sync/application/channel_service_append_compaction_race_test.dart && dart test`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add -A lib test
git commit -m "ChannelService takes the stream and channel locks; the private append chain is gone"
```

---

### Task 5: The engine's clear-for-channel seam

**Files:**
- Modify: `lib/src/sync/domain/aggregates/stalled_range_registry.dart` (add `clearForChannel`)
- Modify: `lib/src/sync/application/delta_merger.dart` (add `clearReportedGapsForChannel`)
- Modify: `lib/src/sync/application/reactive_pusher.dart` (add `clearForChannel`)
- Modify: `lib/src/sync/application/gossip_engine.dart` (add `clearPendingForChannel`)
- Test: `test/sync/application/gossip_engine_channel_scope_test.dart` (add), `test/sync/domain/aggregates/stalled_range_registry_test.dart` (add)

**Interfaces:**
- Produces: `void StalledRangeRegistry.clearForChannel(ChannelId channelId)`; `void DeltaMerger.clearReportedGapsForChannel(ChannelId channelId)`; `void ReactivePusher.clearForChannel(ChannelId channelId)`; `void GossipEngine.clearPendingForChannel(ChannelId channelId)` which calls `OutstandingPullTracker.clearForChannel`, the three above, and `_recordNews()`.

- [ ] **Step 1: Write the failing tests**

```dart
test('clearForChannel drops that channel\'s records and keeps another\'s', ...);       // registry
test('clearPendingForChannel drops pulls, gaps, stalled ranges and buffered pushes for the channel only', () async {
  // harness engine with two channels; issue a pull on each (outstandingPullCount == 2);
  // buffer a write on each (notifyLocalWrite); clearPendingForChannel(a);
  // outstandingPullCount == 1; after the debounce fires only b's push is sent.
});
```

- [ ] **Step 2: Run to verify they fail**

Run: `dart test test/sync/application/gossip_engine_channel_scope_test.dart test/sync/domain/aggregates/stalled_range_registry_test.dart`
Expected: FAIL, methods undefined.

- [ ] **Step 3: Implement the four methods**, each a `removeWhere` on its map keyed by channel; the engine's doc mirrors Kotlin's `clearPendingFor` (why it runs inside the removal span).

- [ ] **Step 4: Run to verify they pass**

Run: same two files.
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add -A lib test
git commit -m "The engine forgets a channel's pulls, gaps, stalled ranges and buffered pushes on request"
```

---

### Task 6: `DeltaMerger` merges inside the stream span

**Files:**
- Modify: `lib/src/sync/application/delta_merger.dart` (constructor gains `required StreamLocks locks` and `required ChannelRepository channelRepository`; `merge` uses `locks.withStream`; in-span existence re-check; delete `_mergeChain`)
- Modify: `lib/src/sync/application/gossip_engine.dart` (constructor gains `required StreamLocks locks`, `required ChannelRepository channelRepository`; passes both to the merger)
- Modify: `test/sync/application/gossip_engine_test_harness.dart` and every other `GossipEngine(` site (33 total; most go through the harness) and `test/sync/application/delta_merger_test.dart`'s construction
- Modify: `lib/src/coordinator/coordinator.dart` (`Coordinator.create` passes the shared `StreamLocks` and `cachedChannelRepo`)
- Test: `test/sync/application/delta_merger_test.dart` (add)

**Interfaces:**
- Consumes: `StreamLocks`, `ChannelRepository.findById`, `ChannelAggregate.hasStream`.
- Produces: the two new constructor parameters on both classes.

- [ ] **Step 1: Write the failing test**

```dart
test('a stream removed while the merge waited is not merged into', () async {
  // hold the stream lock from outside; call merger.merge(response with 2 entries, answered: null);
  // while parked, delete the channel from the ChannelRepository; release;
  // result.mergedNewEntries == false, continuation == null, repository.getAll empty,
  // a trace log line mentions the stream.
});
```

- [ ] **Step 2: Run to verify it fails**

Run: `dart test test/sync/application/delta_merger_test.dart --name "removed while the merge waited"`
Expected: FAIL, no `locks` parameter.

- [ ] **Step 3: Implement**

Every existing merger test and the engine harness must seed an `InMemoryChannelRepository` with each channel and stream they hand to `setChannels` (or build in `deltaOf`), otherwise the in-span re-check rejects every merge and the suite goes red; do this first, in the harness's channel setup helper so the 33 sites inherit it. `merge` = `_locks.withStream(channelId, streamId, () => _mergeInner(...))`. First statement of `_mergeInner`: `final channel = await _channelRepository.findById(response.channelId); if (channel == null || !channel.hasStream(response.streamId)) { _log(LogLevel.trace, 'a page for <ch>/<st> from <peer> arrived after the stream was removed; nothing merged'); return (continuation: null, mergedNewEntries: false); }`. Delete `_mergeChain` and its doc; move the serialisation reason onto the `withStream` call. Thread the two parameters through the engine and the harness.

- [ ] **Step 4: Run the merger and engine tests, then the full suite**

Run: `dart test test/sync/application/delta_merger_test.dart test/sync/application/ && dart test`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add -A lib test
git commit -m "Inbound merges run inside the stream span and re-check the stream under the lock"
```

---

### Task 7: The removal span

**Files:**
- Modify: `lib/src/sync/application/channel_service.dart` (`removeChannel(ChannelId channelId, {required void Function(ChannelId) forget})`)
- Modify: `lib/src/coordinator/coordinator.dart` (`removeChannel` passes `forget: (id) => _gossipEngine?.clearPendingForChannel(id)`; `create` builds one `StreamLocks` and hands it to `ChannelService`, `MaterializationService` and `GossipEngine`)
- Test: `test/sync/application/channel_service_stream_exclusion_test.dart` (add), `test/sync/application/materialization/` (add the double-fold reproduction), `test/coordinator/` (add)

**Interfaces:**
- Consumes: `StreamLocks.withChannel`/`withStreams`, `MaterializationService.disposeChannel`, `GossipEngine.clearPendingForChannel`.

- [ ] **Step 1: Write the failing tests**

```dart
test('a rebuild and an incremental fold queued behind it fold each entry exactly once', () async {
  // ChannelService + MaterializationService on one StreamLocks; a counting materializer;
  // the test holds locks.withStream(channel, stream) itself and, inside it, after appendEntry(E1)
  // has stored E1 but before its fold ran, calls foldMergedEntries(containsOutOfOrderEntries: true)
  // (the merge's span, simulated: foldEntries takes no lock of its own); after both complete,
  // the fold count for E1 is 1. (On main the rebuild's getAll folds E1, then the incremental fold again.)
});
test('an operation that queued behind a disposal neither folds nor resurrects the state', ...); // foldEntries parked behind removeChannel; after release no state for the channel exists
test('compactAll reports nothing when a removal takes the channel between the listing and the stream lock', ...);
test('an inbound floor adoption racing removeChannel cannot outlive the clear', ...);           // merge with a floor parked in adoptVersionFloor; removal; release; floor gone
test('a continuation decided inside a merge keeps nothing in flight across a removal that follows', ...); // hasMore page merged, then removeChannel; outstandingPullCount == 0
test('a pull planned into a removal takes no mark and merges nothing', ...);                    // engine plans a pull for the channel during the span; the answer is dropped by the re-check; no stalled-range mark
test('an inbound merge racing removeChannel cannot land an entry after the clear', ...);  // merge parked in appendAll on the parking repo; removeChannel issued; release; getAll empty OR the merge found the stream gone
test('a channel with many streams is removed and its stream locks are all released', ...); // 500 streams; afterwards withStream on each completes without waiting
test('the engine forgets a removed channel while a recreation of it is still queued', ...); // forget called before createChannel(same id) runs; recorded order
test('removing a channel with no streams clears the engine', ...);                          // forget called once
```

- [ ] **Step 2: Run to verify they fail**

Run: `dart test test/sync/application/channel_service_stream_exclusion_test.dart test/sync/application/materialization/`
Expected: FAIL (double fold observed; no `forget` parameter).

- [ ] **Step 3: Implement `removeChannel` as the design's span** (channel lock, `findById`, `withStreams(channel.streamIds)`: `disposeChannel`, `clearChannel`, `delete`, `forget`, emit `ChannelRemoved`); wire the coordinator. Now that every fold path (append in Task 4, merge in Task 6) runs inside a stream span, delete `MaterializationService._ops`: `foldEntries` and `reset` call `_foldForState`/`_fullRebuild` directly (keep the `Future.wait` over all materializers and its reason) and their doc states they are called only inside a stream span.

- [ ] **Step 4: Run the new tests, then the full suite**

Run: `dart test test/sync/application/channel_service_stream_exclusion_test.dart test/sync/application/materialization/ test/coordinator/ && dart test`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add -A lib test
git commit -m "Channel removal is one span under the channel and stream locks; the engine forgets inside it"
```

---

### Task 8: A channel created during `start()` is handed to the engine

**Files:**
- Modify: `lib/src/coordinator/coordinator.dart` (`start()`: keep the pre-transition load and `startListening`; after the engines are started, load once more and hand the fresh map to `setChannels`, re-checking `_lifecycleEpoch` and `_state` after that await as `resume()` does, so an interleaved `stop()` wins)
- Test: `test/coordinator/coordinator_lifecycle_test.dart` (or the nearest coordinator start test; add)

- [ ] **Step 1: Write the failing test**

```dart
test('a channel created during start\'s channel load is gossiped without a restart', () async {
  // channel repository fake whose listIds() parks on a completer; call start(); while parked,
  // createChannel(c); release; await start; the engine's channels contain c (use the engine's
  // existing channel-scope seam or observe a digest naming c on the bus).
});
```

- [ ] **Step 2: Run to verify it fails**

Run: `dart test test/coordinator/ --name "created during start"`
Expected: FAIL, channel absent.

- [ ] **Step 3: Implement**: second load after `start()`'s engines are up, guarded by the epoch and state re-check, then `setChannels`; one-line comment on why (the window between the first load and the transition). The no-window invariant stated above the first load stays true.

- [ ] **Step 4: Run coordinator tests**

Run: `dart test test/coordinator/`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add -A lib test
git commit -m "A channel created while start() loads its channels reaches the engine"
```

---

### Task 9: Documentation, format, full suite

**Files:**
- Modify: `CLAUDE.md` (gossip root: a paragraph on `StreamLocks` under the core package)
- Modify: `docs/backlog/health-minor-findings-sweep.md` (per-channel cleanup line done), `docs/backlog/kt-normalize-twin-divergences.md` (removeChannel row closed; new row: Dart `withStreams` has no cancellation story), `docs/roadmap.md` (assessment step 1 under the current focus, with the assessment doc link)
- Modify: `test/sync/application/channel_service_stream_exclusion_test.dart` header comment listing Kotlin's cancellation pins that have no Dart twin and why

- [ ] **Step 1: Make the edits**

- [ ] **Step 2: Format and run everything**

Run: `dart format --language-version=3.10 lib test && dart analyze && dart test`
Expected: no diff beyond this branch's files; analyze clean; all tests pass.

- [ ] **Step 3: Commit and push**

```bash
git add -A
git commit -m "Record the Dart stream-exclusion holder in the guide, the backlog and the register"
git push -u origin claude/project-thread-on7pi2
```
