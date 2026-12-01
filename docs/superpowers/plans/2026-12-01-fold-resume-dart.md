# Fold Resume (Dart) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A materializer view decides for itself, by full position, whether an entry that landed is late, and when it is, resumes from the nearest in-memory checkpoint below it instead of refolding the whole stream.

**Architecture:** Two pure domain services in `sync/domain/services`: `FoldResume` (where to resume from: tail, a checkpoint, or the start) and `CheckpointSpacing` (which checkpoints to keep). `MaterializationService` (application) holds the checkpoints on each `MaterializerState`, runs the fold the rule names, and commits through the existing save-first `_commit`. The merge's `containsOutOfOrderEntries` flag stops reaching the fold. Checkpoints are off unless `CoordinatorConfig.foldCheckpoints` is above zero.

**Tech Stack:** Dart 3 (`packages/gossip`, pure Dart, `dart test`), single isolate (ADR-001).

**Spec:** `docs/superpowers/specs/2026-12-01-fold-resume-design.md`. Read it first; this plan argues from it.

## Global Constraints

- All work in `packages/gossip`; run tests from that directory. The full suite is `dart test` (about 1,560 tests on main). The gossip repo has no pull-request CI: the suite, `dart analyze` and the format check are run locally and their output is the evidence.
- Container setup: project memory `gossip-container-setup` (download the Dart SDK, slim the workspace `pubspec.yaml` without committing it, format with `dart format --language-version=3.10`). Never `git add -A` at the repo root.
- Branch: `claude/project-thread-u7y8c5`. The spec and this plan are already on it.
- TDD: every test is written and seen failing before the code that passes it.
- Boundary rule: `sync/` imports `shared/` and itself only; `test/architecture/boundary_test.dart` stays green. Layer direction, though not yet gated on Dart: nothing under `sync/domain/` imports `sync/application/`.
- `FoldResume` and `CheckpointSpacing` are pure: `abstract final class` with static methods, no state, no clock, no repository, in the style of `DigestScoping`.
- No change to `StateMaterializer`'s members and none to `EntryRepository`.
- No lock, chain or timer is added. `foldEntries` is still called only from inside a stream span.
- With `checkpointCapacity` zero, what a materializer can observe that differs from main is exactly the spec's list "What a node with checkpoints off can observe" (items 1 to 6 apply to Dart). A difference outside that list is a defect: stop and report it.
- A `fold` that throws is left as on main: the error reaches the caller, the view is exactly as it was before the call (what it owes included), and the entry is not retried.
- Every path ends in the state a fold of the whole stream from its first entry gives. Tests assert that by comparison, not by a hand-computed number alone.
- Comments say why, never how. No model identifiers in commit messages. Commit after every task.

## Review Focus

- **A view initialized with a null cursor and a non-empty cached state** (a materializer whose `initial` returns state and no cursor, then nothing in the store): `FoldResume.plan` answers tail and the batch is folded onto that state. Pinned in Task 4, test "a view with no cursor folds its first batch on top".
- **An empty batch**: `foldEntries` with `[]` does nothing, not even a first initialisation; no caller passes one, and a decision needs a lowest entry. Pinned in Task 4.
- **A batch whose entries straddle the cursor** (one above, one below): the landing is the lowest, so the whole batch is late and nothing is folded twice. Pinned in Task 4.
- **Capacity smaller than the checkpoints a long run captures**: only the newest `capacity` survive, and a late entry deeper than the oldest of them rebuilds rather than resuming from a state that does not precede it. Pinned in Task 5.
- **A store read that throws in the middle of a resume or a rebuild** (a database error on a consumer's adapter): the late entry stays owed and the next in-order fold makes it up. Pinned in Task 4.
- **A persisted legacy cursor** (timestamp only) with nothing above it, then an entry tying it: the cursor is not upgraded by the initialisation, so the tie rebuilds. Pinned in Task 4.

---

### Task 1: `FoldCursor` moves to the domain and learns `precedes`

**Files:**
- Move: `lib/src/sync/application/materialization/fold_cursor.dart` → `lib/src/sync/domain/value_objects/fold_cursor.dart`
- Move: `test/sync/application/materialization/fold_cursor_test.dart` → `test/sync/domain/value_objects/fold_cursor_test.dart`
- Modify: `lib/src/sync/sync.dart:47` (the export path), `lib/src/sync/application/materialization/materialization_service.dart`, `lib/src/sync/application/materialization/materializer_state.dart`, `test/sync/application/materialization/materialization_commit_test.dart` (imports)

**Interfaces:**
- Produces: `bool FoldCursor.precedes(FoldCursor other)`; `bool get FoldCursor.isComplete` (author and sequence present); `isBefore(LogEntry entry)` unchanged in behaviour, now `precedes(FoldCursor.fromEntry(entry))`.

- [ ] **Step 1: Move the two files with `git mv`, fix the five import/export paths, run `dart test test/sync/domain/value_objects/fold_cursor_test.dart test/sync/application/materialization/` and `dart test test/architecture/`.** Expected: all pass, nothing else changed.

- [ ] **Step 2: Write the failing tests** in `fold_cursor_test.dart`, group `precedes`:

```dart
final a1 = FoldCursor(Hlc(1000, 0), author: NodeId('a'), sequence: 1);
final a2 = FoldCursor(Hlc(1000, 0), author: NodeId('a'), sequence: 2);
final b1 = FoldCursor(Hlc(1000, 0), author: NodeId('b'), sequence: 1);
final later = FoldCursor(Hlc(1001, 0), author: NodeId('a'), sequence: 1);
final legacy = FoldCursor(Hlc(1000, 0));

test('a later timestamp is preceded', () {
  expect(a1.precedes(later), isTrue);
  expect(later.precedes(a1), isFalse);
});
test('a timestamp tie is settled by author, then sequence', () {
  expect(a1.precedes(b1), isTrue);
  expect(b1.precedes(a1), isFalse);
  expect(a1.precedes(a2), isTrue);
  expect(a2.precedes(a1), isFalse);
});
test('a position does not precede itself', () {
  expect(a1.precedes(a1), isFalse);
});
test('a legacy cursor is certain about nothing it ties', () {
  expect(legacy.precedes(b1), isFalse);
  expect(b1.precedes(legacy), isFalse);
  expect(legacy.precedes(later), isTrue);
});
test('isComplete is false only for a legacy cursor', () {
  expect(a1.isComplete, isTrue);
  expect(legacy.isComplete, isFalse);
});
```

- [ ] **Step 3: Run** `dart test test/sync/domain/value_objects/fold_cursor_test.dart`. Expected: FAIL, `precedes` and `isComplete` not defined.

- [ ] **Step 4: Implement** `precedes` and `isComplete` on `FoldCursor`, and make `isBefore` delegate to `precedes`. Timestamp first; on a tie, false when either side has no author; else author by `value.compareTo`, then sequence. Update the class doc: the value now sits in the domain because the resume rule takes it.

- [ ] **Step 5: Run** the same file plus `dart test test/sync/application/materialization/`. Expected: PASS.

- [ ] **Step 6: Commit** `Move FoldCursor to the sync domain and give it precedes`.

---

### Task 2: `ResumePoint`, `FoldOwed` and `FoldResume`

**Files:**
- Create: `lib/src/sync/domain/value_objects/resume_point.dart`
- Create: `lib/src/sync/domain/value_objects/fold_owed.dart`
- Test: `test/sync/domain/value_objects/fold_owed_test.dart`
- Create: `lib/src/sync/domain/services/fold_resume.dart`
- Test: `test/sync/domain/services/fold_resume_test.dart`

**Interfaces:**
- Consumes: `FoldCursor.precedes` (Task 1).
- Produces:
  - `sealed class ResumePoint` with `final class ResumeAtTail`, `final class ResumeAtCheckpoint { final int index; }`, `final class ResumeAtStart`, all `const`, value equality.
  - `abstract final class FoldResume { static ResumePoint plan({required FoldCursor? cursor, required List<FoldCursor> checkpoints, required FoldCursor landing}); }`. `checkpoints` are positions, oldest first; `index` indexes that list.
  - `sealed class FoldOwed` with `OwesNothing`, `OwesFrom(FoldCursor position)`, `OwesStart` (all `const`, value equality) and `FoldOwed including(FoldCursor landing)`: `OwesStart` stays; `OwesNothing` becomes `OwesFrom(landing)`; `OwesFrom(p)` becomes `OwesFrom` of whichever of `p` and `landing` the other does not `precedes` (the lower; on an uncertain tie, either).
  - `static bool FoldResume.trustsStored({required FoldCursor? cursor, required FoldOwed owed})`: false when `owed` is `OwesStart`, or is `OwesFrom(p)` and `cursor` is not null and does not `precedes(p)`; true otherwise.

- [ ] **Step 1: Write the failing tests** (below, plus: `including` on each of the three cases, with a lower and a higher landing; `trustsStored` false for `OwesStart`, false for a cursor at or above the owed position, true for a cursor below it, true for a null cursor with `OwesFrom`, true for `OwesNothing`):

```dart
FoldCursor at(int ms, [String author = 'a', int seq = 1]) =>
    FoldCursor(Hlc(ms, 0), author: NodeId(author), sequence: seq);

test('nothing folded yet resumes at the tail', () {
  expect(FoldResume.plan(cursor: null, checkpoints: const [], landing: at(5)),
      const ResumeAtTail());
});
test('a landing above the cursor resumes at the tail', () {
  expect(FoldResume.plan(cursor: at(10), checkpoints: [at(4)], landing: at(11)),
      const ResumeAtTail());
});
test('a landing tying the cursor and sorting after it on author resumes at the tail', () {
  expect(FoldResume.plan(cursor: at(10, 'a'), checkpoints: const [], landing: at(10, 'b')),
      const ResumeAtTail());
});
test('a landing below the cursor resumes at the newest checkpoint below it', () {
  expect(
    FoldResume.plan(cursor: at(10), checkpoints: [at(2), at(4), at(8)], landing: at(5)),
    const ResumeAtCheckpoint(1),
  );
});
test('a landing below every checkpoint resumes at the start', () {
  expect(FoldResume.plan(cursor: at(10), checkpoints: [at(4), at(8)], landing: at(3)),
      const ResumeAtStart());
});
test('a landing below the cursor with no checkpoints resumes at the start', () {
  expect(FoldResume.plan(cursor: at(10), checkpoints: const [], landing: at(3)),
      const ResumeAtStart());
});
test('a legacy cursor tied by the landing does not resume at the tail', () {
  expect(
    FoldResume.plan(cursor: FoldCursor(Hlc(10, 0)), checkpoints: const [], landing: at(10)),
    const ResumeAtStart(),
  );
});
```

- [ ] **Step 2: Run** `dart test test/sync/domain/services/fold_resume_test.dart`. Expected: FAIL, types not defined.

- [ ] **Step 3: Implement** both files. The rule, in full: tail when `cursor == null || cursor.precedes(landing)`; otherwise the highest index whose position `precedes(landing)`; otherwise start. Doc comments name the three answers in the spec's vocabulary (cursor, landing, checkpoint).

- [ ] **Step 4: Run** the test file and `dart test test/architecture/`. Expected: PASS.

- [ ] **Step 5: Commit** `Add FoldResume: where a fold resumes from, decided by position`.

---

### Task 3: `CheckpointSpacing`

**Files:**
- Create: `lib/src/sync/domain/services/checkpoint_spacing.dart`
- Test: `test/sync/domain/services/checkpoint_spacing_test.dart`

**Interfaces:**
- Produces: `abstract final class CheckpointSpacing { static bool keeps(int ordinal, int tail); static List<int> retain(Iterable<int> ordinals, {required int tail, required int capacity}); }`. `keeps` requires `0 <= ordinal < tail` (assert). `retain` answers ascending, drops any ordinal `>= tail`, applies `keeps`, then keeps the highest `capacity`; a `capacity` of zero or below keeps nothing (the config's check is an assert, stripped in release).

- [ ] **Step 1: Write the failing tests:**

```dart
List<int> keptAt(int tail) =>
    [for (var o = 0; o < tail; o++) if (CheckpointSpacing.keeps(o, tail)) o];

test('one checkpoint survives per doubling of the distance from the tail', () {
  expect(keptAt(16), [0, 8, 12, 14, 15]);
  expect(keptAt(13), [0, 8, 10, 12]);
  expect(keptAt(1), [0]);
});

test('it only ever drops: what a later tail keeps, every earlier tail kept', () {
  for (var tail = 1; tail < 3000; tail++) {
    for (var o = 0; o < tail; o++) {
      if (CheckpointSpacing.keeps(o, tail + 1)) {
        expect(CheckpointSpacing.keeps(o, tail), isTrue, reason: 'o=$o tail=$tail');
      }
    }
  }
});

test('the nearest checkpoint below a landing is under four times its depth', () {
  for (var tail = 1; tail < 3000; tail++) {
    final distances = [for (final o in keptAt(tail)) if (o > 0) tail - o];
    for (var depth = 1; depth < tail; depth++) {
      final reachable = distances.where((d) => d >= depth);
      if (reachable.isEmpty) {
        expect(tail < 4 * depth, isTrue, reason: 'tail=$tail depth=$depth');
      } else {
        expect(reachable.reduce(min) < 4 * depth, isTrue, reason: 'tail=$tail depth=$depth');
      }
    }
  }
});

test('retain applies the rule, then keeps the newest capacity', () {
  final all = [for (var o = 0; o < 16; o++) o];
  expect(CheckpointSpacing.retain(all, tail: 16, capacity: 16), [0, 8, 12, 14, 15]);
  expect(CheckpointSpacing.retain(all, tail: 16, capacity: 3), [12, 14, 15]);
});
test('capacity zero, or below, keeps nothing', () {
  expect(CheckpointSpacing.retain([0, 8, 12], tail: 16, capacity: 0), isEmpty);
  expect(CheckpointSpacing.retain([0, 8, 12], tail: 16, capacity: -1), isEmpty);
});
test('an ordinal at or past the tail is not a checkpoint', () {
  expect(CheckpointSpacing.retain([15, 16, 17], tail: 16, capacity: 8), [15]);
});
```

(The third test excludes ordinal 0 on purpose: the empty state a rebuild starts from has no position, so it is never a checkpoint.)

- [ ] **Step 2: Run** `dart test test/sync/domain/services/checkpoint_spacing_test.dart`. Expected: FAIL, type not defined.

- [ ] **Step 3: Implement.** The rule is one line and the tests do not determine it, so here it is:

```dart
static bool keeps(int ordinal, int tail) {
  assert(ordinal >= 0 && ordinal < tail);
  final distance = tail - ordinal;
  final step = 1 << (distance.bitLength - 1);
  return ordinal % step == 0;
}
```

The class doc states the two properties the tests pin and that ordinals count from the start of the stream.

- [ ] **Step 4: Run** the test file. Expected: PASS (the two exhaustive tests take a second or two).

- [ ] **Step 5: Commit** `Add CheckpointSpacing: which fold checkpoints a view keeps`.

---

### Task 4: The view decides by position (checkpoints still off)

This task removes the flag from the fold and makes the rule decide, with capacity fixed at zero. It is the task that changes behaviour for every node.

**Files:**
- Modify: `lib/src/sync/application/materialization/materialization_service.dart`
- Modify: `lib/src/sync/application/materialization/materializer_state.dart`
- Modify: `lib/src/sync/application/channel_service.dart` (`foldMergedEntries`, around line 633)
- Modify: `lib/src/coordinator/coordinator.dart` (`_handleEntriesMerged`, around line 488)
- Modify (docs): `lib/src/sync/domain/events/sync_events.dart` (doc of `containsOutOfOrderEntries`), `lib/src/sync/application/delta_merger.dart` (the comment above the flag, lines 251-258), `lib/src/shared/domain/errors/sync_error.dart:194` (doc of `EntriesMergedCallback`)
- Test: create `test/sync/application/materialization/materialization_resume_test.dart`
- Test: modify `materialization_service_test.dart:243-262`, `materialization_commit_test.dart:203-283` and `:344-430`, `materialization_stream_exclusion_test.dart:86-90`, `test/sync/application/channel_service_stream_exclusion_test.dart:549-554`

**Interfaces:**
- Consumes: `FoldResume.plan`, `FoldResume.trustsStored`, `ResumePoint`, `FoldOwed` (Task 2), `FoldCursor.precedes` (Task 1).
- Produces:
  - `Future<void> MaterializationService.foldEntries(ChannelId, StreamId, List<LogEntry> entries)` (the named parameter is gone).
  - `Future<void> ChannelService.foldMergedEntries(ChannelId, StreamId, List<LogEntry> entries)` (the named parameter is gone).
  - `MaterializerState.owed` (`FoldOwed`, initially `const OwesNothing()`).
  - A private `_FoldRun<T>` (state, cursor) that every path hands to `_commit`; Task 5 adds its ordinal, checkpoints and rooted fields.

- [ ] **Step 1: Write the failing tests** in `materialization_resume_test.dart`. Shared fixtures:

```dart
/// Records the sequence of every entry it folds and persists state and
/// cursor, so a test can restart on it and count folds.
class _RecordingMaterializer extends StateMaterializer<List<String>> {
  (List<String>, String?) persisted = (const [], null);
  int resets = 0;
  int folds = 0;
  bool failSave = false;

  @override
  (List<String>, String?) initial({required bool isReset}) {
    if (isReset) { resets++; return (const [], null); }
    return persisted;
  }
  @override
  List<String> fold(List<String> state, LogEntry entry) {
    folds++;
    return [...state, '${entry.author.value}${entry.sequence}'];
  }
  @override
  Future<void> save(List<String> state, String cursor) async {
    if (failSave) throw StateError('save failed');
    persisted = (state, cursor);
  }
}

LogEntry entry(String author, int seq, int ms) => LogEntry(
  author: NodeId(author), sequence: seq, timestamp: Hlc(ms, 0),
  payload: Uint8List.fromList([seq]));

/// What a fold of the whole stream from its first entry gives.
Future<List<String>> wholeFold(InMemoryEntryRepository repo) async => [
  for (final e in await repo.getAll(channelId, streamId)) '${e.author.value}${e.sequence}',
];

/// Stores [entries] and folds them, the way an append or a merge does.
Future<void> land(InMemoryEntryRepository repo, MaterializationService service, List<LogEntry> entries) async {
  await repo.appendAll(channelId, streamId, entries);
  await service.foldEntries(channelId, streamId, entries);
}
```

Tests (each ends with `expect(await service.getState<List<String>>(channelId, streamId), await wholeFold(repo))` unless it says otherwise):

```dart
test('an entry below the cursor does not move the cursor down, and a restart folds nothing twice', () async {
  await land(repo, service, [entry('z', 1, 9000)]);
  await land(repo, service, [entry('a', 1, 1000)]);
  expect(FoldCursor.tryParse(mat.persisted.$2!)!.timestamp, Hlc(9000, 0));

  final restarted = MaterializationService(entryRepository: repo, locks: StreamLocks());
  await restarted.register<List<String>>(channelId, streamId, mat);
  expect(await restarted.getState<List<String>>(channelId, streamId), ['a1', 'z1']);
});

test('an entry tying the cursor and sorting after it on author is folded on top', () async {
  await land(repo, service, [entry('a', 1, 1000)]);
  await land(repo, service, [entry('b', 1, 1000)]);
  expect(mat.resets, 0);
  expect(mat.folds, 2);
});

test('a late entry rebuilds through initial(isReset: true) and folds every entry', () async {
  await land(repo, service, [entry('a', 1, 1000), entry('a', 2, 2000)]);
  mat.folds = 0;
  await land(repo, service, [entry('b', 1, 1500)]);
  expect(mat.resets, 1);
  expect(mat.folds, 3);
});

test('a batch straddling the cursor is late as a whole', () async {
  await land(repo, service, [entry('a', 1, 2000)]);
  await land(repo, service, [entry('b', 1, 1000), entry('b', 2, 3000)]);
  expect(mat.resets, 1);
});

test('a batch handed in out of fold order is folded in fold order', () async {
  await land(repo, service, [entry('a', 1, 1000)]);   // initialized, cursor at a1
  final later = entry('a', 3, 3000), earlier = entry('a', 2, 2000);
  await repo.appendAll(channelId, streamId, [earlier, later]);
  await service.foldEntries(channelId, streamId, [later, earlier]);
  expect(mat.resets, 0);
  expect(FoldCursor.tryParse(mat.persisted.$2!)!.timestamp, Hlc(3000, 0));
});

test('a view with no cursor folds its first batch on top', () async {
  mat.persisted = (const ['seed'], null);
  await service.getState<List<String>>(channelId, streamId);
  await land(repo, service, [entry('a', 1, 1000)]);
  expect(await service.getState<List<String>>(channelId, streamId), ['seed', 'a1']);
  expect(mat.resets, 0);
});

test('an empty batch does nothing', () async {
  await service.foldEntries(channelId, streamId, const []);
  expect(mat.folds, 0);
  expect(mat.persisted.$2, isNull);
});

test('a late entry below a cursor loaded from storage rebuilds', () async {
  await land(repo, service, [entry('a', 1, 2000)]);
  final restarted = MaterializationService(entryRepository: repo, locks: StreamLocks());
  await restarted.register<List<String>>(channelId, streamId, mat);
  await land(repo, restarted, [entry('b', 1, 1000)]);
  expect(mat.resets, 1);
  expect(await restarted.getState<List<String>>(channelId, streamId), await wholeFold(repo));
});

test('a late fold whose save throws is still owed: the next in-order fold folds the late entry', () async {
  await land(repo, service, [entry('a', 1, 2000)]);
  mat.failSave = true;
  await repo.appendAll(channelId, streamId, [entry('b', 1, 1000)]);
  await expectLater(
    service.foldEntries(channelId, streamId, [entry('b', 1, 1000)]), throwsStateError);
  mat.failSave = false;
  await land(repo, service, [entry('a', 2, 3000)]);
});

test('a read after a failed late fold does not resume past what is owed', () async {
  await land(repo, service, [entry('a', 1, 2000)]);
  mat.failSave = true;
  await repo.appendAll(channelId, streamId, [entry('b', 1, 1000)]);
  await expectLater(
    service.foldEntries(channelId, streamId, [entry('b', 1, 1000)]), throwsStateError);
  mat.failSave = false;
});

test('a store read that throws during a rebuild leaves the late entry owed', () async {
  // `repo` here is a subclass of InMemoryEntryRepository (the fixtures type it so) whose getAll
  // throws a StateError once when armed.
  await land(repo, service, [entry('a', 1, 2000)]);
  await repo.appendAll(channelId, streamId, [entry('b', 1, 1000)]);
  repo.failNextGetAll = true;
  await expectLater(
    service.foldEntries(channelId, streamId, [entry('b', 1, 1000)]), throwsStateError);
  await land(repo, service, [entry('a', 2, 3000)]);
});

test('a fold that throws leaves the view as it was and is not retried', () async {
  // A materializer that throws on sequence 2 of author a, counts otherwise.
  // land a1; land a2 (throws); land a3: state counts a1 and a3, resets == 0,
  // and initial(isReset: false) was called once only. No wholeFold comparison.
});

test('a reset whose save throws does not fall back to the state saved before it', () async {
  await land(repo, service, [entry('a', 1, 1000), entry('a', 2, 2000)]);
  await repo.removeEntries(channelId, streamId, [LogEntryId(NodeId('a'), 1)]);
  mat.failSave = true;
  await expectLater(service.reset(channelId, streamId), throwsStateError);
  mat.failSave = false;
  expect(await service.getState<List<String>>(channelId, streamId), ['a2']);
});

test('a legacy cursor with nothing above it is not upgraded: an entry tying it rebuilds', () async {
  await repo.appendAll(channelId, streamId, [entry('a', 1, 1000)]);
  mat.persisted = (const ['a1'], Hlc(1000, 0).toString());
  await service.getState<List<String>>(channelId, streamId);
  await land(repo, service, [entry('d', 1, 1000)]);
  expect(mat.resets, 1);
});

test('an order-sensitive view is right when the request lands after its approval', () async {
  // _ApprovalMaterializer: state is the set of approved ids; an entry with
  // payload [1, id] requests, [2, id] approves; an approval of an id not yet
  // requested is dropped.
  await land(repo, service, [approve(id: 7, ms: 2000)]);
  expect(await service.getState<Set<int>>(channelId, streamId), isEmpty);
  await land(repo, service, [request(id: 7, ms: 1000)]);
  expect(await service.getState<Set<int>>(channelId, streamId), {7});
});
```

Add one test where the merger's flag reaches the fold, in `channel_service_stream_exclusion_test.dart` beside the harness that wires `onEntriesMerged` to `realService.foldMergedEntries` (line ~543): a `DeltaResponse` carrying one entry that ties the stream tail's timestamp and sorts after it on author is merged, and the registered materializer saw no `initial(isReset: true)`. Name: `a merged entry that ties the tail and sorts after it does not rebuild`.

- [ ] **Step 2: Run** `dart test test/sync/application/materialization/materialization_resume_test.dart`. Expected: the first test FAILS on main at the cursor assertion (the cursor followed the late entry down to 1000); "a late entry rebuilds" fails with `resets == 0`; the straddle, storage, owed, store-read, reset and legacy tests fail; the out-of-order batch test fails on its cursor assertion; the merger test fails with one reset. The rest may pass.

- [ ] **Step 3: Implement.**

`MaterializerState`: add `FoldOwed owed = const OwesNothing();`.

`MaterializationService.foldEntries`: drop the parameter; return at once on an empty list; sort a copy (`[...entries]..sort()`); start `_foldForState(matState, channelId, streamId, landed)` for every state before awaiting any, as today.

Every run goes through one wrapper, which is where "owed until committed" lives:

```
_run(matState, owed, body):
  before = (matState.owed, matState.isInitialized)
  matState.owed = owed
  try body()                       // ends in _commit, which clears owed
  on _FoldThrew(e): put `before` back; rethrow e's cause
  on anything else: matState.isInitialized = false; rethrow   // owed stays
```

`_FoldThrew` is a private wrapper thrown around the one loop that calls `materializer.fold`, so that a failure of the materializer's own `fold` can be told from a failure of the store, `initial` or `save`.

`_foldForState`:

```
owed = matState.owed.including(FoldCursor.fromEntry(landed.first))
_run(matState, owed, () =>
  not initialized          -> _start(matState, channelId, streamId, owed)
  FoldResume.plan(cursor: matState.cursor, checkpoints: const [], landing: owed.position):
    ResumeAtTail           -> fold `landed` onto cachedState, commit
    ResumeAtCheckpoint     -> unreachable while capacity is zero; Task 5
    ResumeAtStart          -> _fullRebuild(matState, channelId, streamId))
```

(An initialized view owes nothing before the call, so `owed` is `OwesFrom` there.)

`_start(…, owed)`: `OwesStart` goes to `_fullRebuild` without calling `initial(isReset: false)`; otherwise `_initialize(…, owed)`.

`_initialize` gains the `owed` argument. After parsing the cursor: `FoldResume.trustsStored(cursor: cursor, owed: owed)` false goes to `_fullRebuild`. Otherwise fold the store's entries after the cursor (all of them when it is null) and commit **the position of the last entry folded, or the loaded cursor when none was** (this replaces `allEntries.last`: spec, "The cursor a run commits").

`getState`'s first use: `_run(current, current.owed, () => _start(current, …, current.owed))`.

`reset`: `_run(matState, const OwesStart(), () => _fullRebuild(…))` for each state.

`_commit(matState, run)`: today's body, plus `matState.owed = const OwesNothing()` on success. Its own catch around `save` goes: `_run` now does that for every failure. Update `_commit`'s doc and delete the long comment in `_foldForState`'s uninitialized branch: the hazard they describe is closed by `owed` for as long as the process lives.

`ChannelService.foldMergedEntries` and `Coordinator._handleEntriesMerged`: stop passing the flag to the fold; the coordinator still puts it on `EntriesMerged`.

Docs: on `EntriesMerged.containsOutOfOrderEntries`, on `EntriesMergedCallback` (`sync_error.dart:194`) and above the flag in `DeltaMerger`, say it is the timestamp comparison against the stream's tail, true for a tie, reported to the application, and no longer what decides a materializer's fold.

- [ ] **Step 4: Rewrite the tests that passed the flag,** keeping each assertion:
  - `materialization_service_test.dart` "containsOutOfOrderEntries triggers full rebuild": rename to "a late entry triggers a full rebuild"; make the third entry late (`_entry(3, ...)` uses `physicalMs` as sequence, so build it by hand with sequence 3 and `Hlc(1, 5)`... any timestamp below entry 2's); expected sum unchanged.
  - `materialization_commit_test.dart` "full rebuild: a failed save throws…": make the second entry late by giving it another author and `Hlc(500, 0)`; drop the flag in all three calls; assertions unchanged.
  - `materialization_commit_test.dart` "out-of-order entries below the committed cursor survive…": drop the flag; rewrite the closing comment to say what the view owes, remembered across the failed save, is what forces the rebuild.
  - Any existing test that asserts the cursor an initialisation saves and now fails does so because of the committed-cursor rule; change its expected cursor only if the entries it folded end below the store's last entry, and say so in the commit message. Anything else failing is a defect.
  - `materialization_stream_exclusion_test.dart:89` and `channel_service_stream_exclusion_test.dart:553`: drop the argument.

- [ ] **Step 5: Run** `dart test test/sync/ test/coordinator/`. Expected: PASS. Then `dart test`. Expected: PASS, test count up by the new tests only.

- [ ] **Step 6: Commit** `Decide a late entry by the view's own position; the cursor never moves backwards`.

---

### Task 5: Checkpoints

**Files:**
- Create: `lib/src/sync/application/materialization/fold_checkpoint.dart`
- Modify: `lib/src/sync/application/materialization/materialization_service.dart`, `materializer_state.dart`
- Test: `test/sync/application/materialization/materialization_resume_test.dart` (group `with checkpoints`)

**Interfaces:**
- Consumes: `CheckpointSpacing.keeps`, `CheckpointSpacing.retain` (Task 3); `_FoldRun` (Task 4).
- Produces:
  - `class FoldCheckpoint<T> { final T state; final FoldCursor position; final int ordinal; }` (immutable; `position.isComplete` asserted).
  - `MaterializationService({required EntryRepository entryRepository, required StreamLocks locks, int checkpointCapacity = 0})`, asserting `checkpointCapacity >= 0`.
  - `MaterializerState.checkpoints` (`List<FoldCheckpoint<T>>`, oldest first, replaced whole, never mutated in place), `MaterializerState.ordinal` (`int`) and `MaterializerState.rooted` (`bool`, false until a rebuild commits).
  - `void MaterializationService.entriesRemoved(ChannelId, StreamId)`: every view of the stream drops its checkpoints and stops being rooted; state and cursor are untouched. Called from `ChannelService._removeEntriesUnlocked` (`channel_service.dart:703`), inside the stream's span, after the store's removal.

- [ ] **Step 1: Write the failing tests**, service built with `checkpointCapacity: 16`, same fixtures. A view keeps checkpoints only once it is rooted, so the group's `setUp` ends with `await service.reset(channelId, streamId);` (a rebuild over the empty stream) and zeroes `mat.resets`:

```dart
test('a late entry folds only what lies above the checkpoint it resumes from', () async {
  for (var i = 1; i <= 16; i++) { await land(repo, service, [entry('a', i, i * 1000)]); }
  mat.folds = 0;
  await land(repo, service, [entry('b', 1, 15500)]);   // one entry above it
  expect(mat.resets, 0);
  expect(mat.folds, lessThanOrEqualTo(4));
});

test('a second late entry above the first resumes from a checkpoint the first left', () async {
  for (var i = 1; i <= 16; i++) { await land(repo, service, [entry('a', i, i * 1000)]); }
  await land(repo, service, [entry('b', 1, 8500)]);
  mat.folds = 0;
  await land(repo, service, [entry('b', 2, 8600)]);
  expect(mat.resets, 0);
  expect(mat.folds, lessThan(18));
});

test('under a far-future tail, each later entry folds two entries', () async {
  await land(repo, service, [entry('a', 1, 1000)]);
  await land(repo, service, [entry('z', 1, 9000000)]);
  for (var i = 2; i <= 11; i++) {
    mat.folds = 0;
    await land(repo, service, [entry('a', i, i * 1000)]);
    expect(mat.folds, 2, reason: 'entry $i');
  }
  expect(mat.resets, 0);
});

test('a late entry below every checkpoint rebuilds', () async {
  for (var i = 1; i <= 16; i++) { await land(repo, service, [entry('a', i, i * 1000)]); }
  await land(repo, service, [entry('b', 1, 500)]);
  expect(mat.resets, 1);
});

test('only the newest capacity checkpoints survive, and a deeper late entry rebuilds', () async {
  final small = MaterializationService(entryRepository: repo, locks: StreamLocks(), checkpointCapacity: 2);
  await small.register<List<String>>(channelId, streamId, mat);
  await small.reset(channelId, streamId);
  mat.resets = 0;
  for (var i = 1; i <= 16; i++) { await land(repo, small, [entry('a', i, i * 1000)]); }
  await land(repo, small, [entry('b', 1, 4500)]);      // twelve entries above it
  expect(mat.resets, 1);
  expect(await small.getState<List<String>>(channelId, streamId), await wholeFold(repo));
});

test('a state loaded from storage is not a checkpoint: the first late entry rebuilds, the next resumes', () async {
  for (var i = 1; i <= 4; i++) { await land(repo, service, [entry('a', i, i * 1000)]); }
  final restarted = MaterializationService(entryRepository: repo, locks: StreamLocks(), checkpointCapacity: 16);
  await restarted.register<List<String>>(channelId, streamId, mat);
  await land(repo, restarted, [entry('a', 5, 5000)]);
  await land(repo, restarted, [entry('b', 1, 4500)]);   // above the loaded cursor, still a rebuild
  expect(mat.resets, 1);
  mat.folds = 0;
  await land(repo, restarted, [entry('b', 2, 4600)]);
  expect(mat.resets, 1);
  expect(mat.folds, lessThan(7));
  expect(await restarted.getState<List<String>>(channelId, streamId), await wholeFold(repo));
});

test('entries removed without a reset leave no checkpoint behind', () async {
  for (var i = 1; i <= 8; i++) { await land(repo, service, [entry('a', i, i * 1000)]); }
  await repo.removeEntries(channelId, streamId, [LogEntryId(NodeId('a'), 1)]);
  service.entriesRemoved(channelId, streamId);
  await land(repo, service, [entry('b', 1, 7500)]);
  expect(mat.resets, 1);
  // wholeFold is over the surviving entries; a resume from a stale checkpoint would still hold a1.
});

test('a reset leaves no checkpoint from before it', () async {
  for (var i = 1; i <= 8; i++) { await land(repo, service, [entry('a', i, i * 1000)]); }
  await repo.removeEntries(channelId, streamId, [LogEntryId(NodeId('a'), 1)]);
  await service.reset(channelId, streamId);
  await land(repo, service, [entry('b', 1, 7500)]);
  // wholeFold is over the surviving entries; a stale checkpoint would still hold a1.
});

test('a resume whose store read throws is still owed', () async {
  // the throwing-read wrapper from Task 4; arm it for the read the resume makes
  for (var i = 1; i <= 8; i++) { await land(repo, service, [entry('a', i, i * 1000)]); }
  await repo.appendAll(channelId, streamId, [entry('b', 1, 6500)]);
  repo.failNextGetAll = true;
  await expectLater(
    service.foldEntries(channelId, streamId, [entry('b', 1, 6500)]), throwsStateError);
  await land(repo, service, [entry('a', 9, 9000)]);
});

test('a resume whose save throws drops its checkpoints and is still owed', () async {
  for (var i = 1; i <= 8; i++) { await land(repo, service, [entry('a', i, i * 1000)]); }
  mat.failSave = true;
  await repo.appendAll(channelId, streamId, [entry('b', 1, 6500)]);
  await expectLater(
    service.foldEntries(channelId, streamId, [entry('b', 1, 6500)]), throwsStateError);
  mat.failSave = false;
  await land(repo, service, [entry('a', 9, 9000)]);
});

test('an order-sensitive view is right when the request lands after its approval', () async {
  // as in Task 4, with checkpoints on and eight unrelated entries folded first
});
```

Every one of them also ends with the `wholeFold` comparison.

Also one test through `ChannelService` (in `test/sync/application/channel_service_test.dart` or the nearest file with a real `MaterializationService` behind it), arranged so that only the wiring can pass it: a service with `checkpointCapacity: 16`; `resetState` once to root the view; eight entries appended; one removed through `ChannelService.removeEntries`; then a late entry stamped above the fourth survivor, so a checkpoint lies below it. Assert exactly one more `initial(isReset: true)` and that the view equals a fold of the surviving entries. Without the `entriesRemoved` call in `ChannelService` the late entry resumes from a stale checkpoint and both assertions fail.

- [ ] **Step 2: Run** the file. Expected: the `with checkpoints` group FAILS (constructor parameter not defined, then `resets` above zero).

- [ ] **Step 3: Implement.**

`FoldCheckpoint<T>` as in Interfaces, with a doc line: a reference to a state the fold produced, sound because the contract asks for immutable state.

One private fold run does the work for every path. Its body is the part the tests do not determine:

```dart
_FoldRun<T> _fold<T>(
  StateMaterializer<T> materializer, {
  required T state,
  required FoldCursor? cursor,
  required int ordinal,
  required List<FoldCheckpoint<T>> carried,
  required List<LogEntry> entries,
  required bool rooted,
}) {
  final capture = rooted && _checkpointCapacity > 0;
  final tail = ordinal + entries.length;
  final candidates = [...carried];
  var current = state;
  for (var i = 0; i < entries.length; i++) {
    current = materializer.fold(current, entries[i]);   // inside the _FoldThrew guard
    final at = ordinal + i + 1;
    if (capture && at < tail && CheckpointSpacing.keeps(at, tail)) {
      candidates.add(FoldCheckpoint(current, FoldCursor.fromEntry(entries[i]), at));
    }
  }
  final kept = CheckpointSpacing.retain(
    [for (final c in candidates) c.ordinal],
    tail: tail,
    capacity: _checkpointCapacity,
  ).toSet();
  return _FoldRun(
    state: current,
    cursor: entries.isEmpty ? cursor : FoldCursor.fromEntry(entries.last),
    ordinal: tail,
    checkpoints: [for (final c in candidates) if (kept.contains(c.ordinal)) c],
    rooted: rooted,
  );
}
```

What each path hands it (`carried` is always oldest first):

| Path | `state`, `cursor`, `ordinal` | `carried` | `entries` | `rooted` |
| --- | --- | --- | --- | --- |
| tail | current state, cursor, `matState.ordinal` | when rooted: `matState.checkpoints`, plus the current state as a checkpoint when the cursor is not null; otherwise none | the batch | `matState.rooted` |
| checkpoint `i` | that checkpoint's state, position, ordinal | `matState.checkpoints.sublist(0, i + 1)` | the store's entries the checkpoint's position `isBefore` | true |
| rebuild | `initial(isReset: true)`'s state, null, 0 | none | every entry in the store | true |
| initialisation | `initial(isReset: false)`'s state, cursor, 0 | none | the store's entries after the cursor (all when it is null) | false |

A view that is not rooted has no checkpoints, so the rule answers tail or start for it and never a checkpoint.

`entriesRemoved`: for each state of the stream, `checkpoints = const []` and `rooted = false`.

`_commit` replaces `cursor`, `cachedState`, `ordinal`, `checkpoints` and `rooted` together on success. `_run`'s failure branch also sets `checkpoints = const []` and `rooted = false`.

`_foldForState`'s `ResumeAtCheckpoint` branch is now live and passes `[for (final c in matState.checkpoints) c.position]` to the rule.

- [ ] **Step 4: Run** the file, then `dart test test/sync/`. Expected: PASS.

- [ ] **Step 5: Commit** `Keep fold checkpoints and resume a late entry from the nearest one below it`.

---

### Task 6: `foldCheckpoints` on the coordinator's config

**Files:**
- Modify: `lib/src/coordinator/coordinator_config.dart`, `lib/src/coordinator/coordinator.dart:270-273`
- Modify: `lib/src/sync/domain/interfaces/state_materializer.dart` (docs only)
- Test: `test/coordinator/coordinator_config_test.dart`; `test/coordinator/coordinator_test.dart` (or the nearest file that builds two entries through a `Coordinator`)

**Interfaces:**
- Consumes: `MaterializationService(checkpointCapacity:)` (Task 5).
- Produces: `final int CoordinatorConfig.foldCheckpoints` (default `0`, asserted `>= 0`).

- [ ] **Step 1: Write the failing tests:** `CoordinatorConfig.defaults.foldCheckpoints == 0`; `CoordinatorConfig(foldCheckpoints: -1)` throws an `AssertionError`; and through a coordinator built with `CoordinatorConfig(foldCheckpoints: 16)`: register a recording materializer on a stream, append sixteen local entries, then deliver one late entry through the in-memory message port from a second coordinator (or, where the file already has a helper for a merged entry, that), and expect the materializer saw no `initial(isReset: true)` after the rooting one. With the default config the same sequence sees one more. Two things the sequence needs: the view is rooted first (call the stream's `resetState` once before the appends), and the late entry's timestamp lies above the eighth local entry's and below the sixteenth's (at tail 16 the checkpoints are at ordinals 8, 12, 14, 15, so anything below the eighth rebuilds).

- [ ] **Step 2: Run** the two files. Expected: FAIL, field not defined.

- [ ] **Step 3: Implement** the field with its doc: the most checkpoints one materializer keeps; zero, the default, rebuilds on every late entry; above zero assumes every materializer registered on this coordinator has a pure `fold`, never mutates the state it is handed, and treats `initial(isReset: true)` as nothing but a way to get an empty state; the cost is that many retained states per materializer that has folded since start. Pass `cfg.foldCheckpoints` to `MaterializationService`.

In `StateMaterializer`'s class doc add a section `## Fold checkpoints`, saying the same from the materializer's side: with them on, a late entry is folded from an earlier state the library kept, so `initial(isReset: true)` is no longer called for it and `fold` sees only the entries above that state.

- [ ] **Step 4: Run** `dart test test/coordinator/`. Expected: PASS.

- [ ] **Step 5: Commit** `Add CoordinatorConfig.foldCheckpoints, off by default`.

---

### Task 7: Documentation, the full suite, and the pull request

**Files:**
- Modify: `CLAUDE.md` (repo root), `docs/backlog/kt-normalize-twin-divergences.md`, `docs/backlog/engine-hot-path-performance.md`, `docs/backlog/engine-materializer-rebuild-marker.md`, `docs/backlog/engine-materializer-declared-fold-properties.md`, `docs/roadmap.md`

- [ ] **Step 1: `CLAUDE.md`,** core package key components: one bullet for the fold. Name `FoldResume` and `CheckpointSpacing` (domain services, pure), `FoldCheckpoint` and where checkpoints live (application, on the view), the rule in one sentence, `foldCheckpoints` and that it is off by default and why (an impure materializer sees a different call pattern).

- [ ] **Step 2: The register** (`kt-normalize-twin-divergences.md`): on the "Full-position tail for the tail-tie rule" row, add that the fold now decides by the view's own position on Dart (this PR) and the tail comparison only feeds `EntriesMerged`; the row closes when the Kotlin twin merges. Add a row "Positional read on the entry store": Kotlin's port gains `entriesAfter` with a default body, Dart's port is an interface a new member would break and filters `getAll`; verdict kt; closes when a Dart application turns checkpoints on.

- [ ] **Step 3: Backlog and roadmap,** following `.claude/skills/roadmap/SKILL.md` (status and priority only in the roadmap): the hot-path item's rebuild bullet marked done on the Dart side with this PR; the rebuild-marker item's Related section notes the in-memory half is closed; both link the declared-fold-properties item, which already links them; the roadmap lines for the hot-path and rebuild-marker items updated to say so.

- [ ] **Step 4: Verify.** Run, and keep the output for the PR body:

```bash
cd packages/gossip
dart format --language-version=3.10 --output=none --set-exit-if-changed lib test
dart analyze
dart test
```

Expected: no formatting changes, no analysis issues, every test passing.

- [ ] **Step 5: Commit** `Docs: the fold resumes where a late entry lands`, push the branch, and open the pull request against `main`. The body starts with the two attribution lines the project requires, then: what changed, the calls from the spec's "Calls made in this design", the verification output, and a note that the Kotlin twin follows on gossip-kt.

---

## Self-review notes

- Spec coverage: vocabulary and the move (Task 1); the resume rule (2); the spacing rule (3); folding what landed, the commit, what a view owes, the committed-cursor rule, the flag's retirement (4); what a view keeps, rooted views, removal and the capture table (5); who gets checkpoints (6); the far-future case (5, test 3); documentation (7). "Reading the entries after a position" on Dart is the `getAll` filter in Task 5's table. The Kotlin half is its own plan in gossip-kt.
- The merger still computes its flag; no task touches `DeltaMerger`'s logic or `EntryRepository`.
