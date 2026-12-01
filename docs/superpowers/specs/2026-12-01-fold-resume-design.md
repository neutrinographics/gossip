# Resuming a fold where a late entry lands — design

**Status:** draft for the owner's approval, 2026-12-01. **Item:** step 2 of
the [baseline assessment](https://claude.ai/artifact/CQPVfPJJotayqdSMNCAeVU),
bug 4 ("any late-arriving entry triggers a full rebuild of every
materializer on the stream"). Approach B chosen by the owner 2026-12-01;
"library only, no change to what a materializer must store or declare"
chosen 2026-11-30. **Applies to:** `gossip` (the Dart core) first, then
`gossip-kt` as its twin, one pull request each. **Not in this design:** bug
3 (the Kotlin receive collector waits on every merge), which turned out to
share nothing with this but the symptom; see "Follow-up outside this item".
**Register rows touched:** "Full-position tail for the tail-tie rule"
(closed for the fold); one new row for the positional read the Kotlin port
gains and the Dart port cannot.

## Intent

A materializer folds a stream's entries, in one agreed order, into the view
an application reads. When an entry lands that belongs earlier in that order
than entries the view has already folded, the view today is thrown away and
folded again from the first entry: one whole-log read and one fold per entry
in the log, for every materializer on the stream. On a stream with several
writers that is not an exception, it is most merges.

After this change a view goes back only as far as it has to. It keeps a few
of the states it passed through, and when a late entry lands it resumes from
the nearest of them that is below the entry. Whether an entry is late is
decided against the view's own position, exactly, so an entry that merely
ties the tail's timestamp no longer counts, and a local write is held to the
same rule as a merged one.

## Goals

- A late entry costs a fold of the entries above the checkpoint it resumes
  from: fewer than four times the number of entries above the late entry
  itself, plus the batch, while a checkpoint is in reach.
- Late-or-not is one pure rule over full positions (timestamp, author,
  sequence), asked by the view about its own cursor. The merge's timestamp
  comparison against the stream's tail no longer decides what is folded.
- A view's cursor never moves backwards. Today a local append whose entry
  sorts below the cursor is folded on top and the cursor follows it down,
  so after a restart everything between is folded a second time.
- A node that does not turn checkpoints on behaves as it does today in
  every respect but the two above: a late entry is still a full rebuild
  through `initial(isReset: true)`.
- The same rule, the same names and the same tests on both twins.

## Non-goals

- No change to `StateMaterializer`: nothing new to implement, store or
  declare. The declarations that would let a view skip the work entirely
  are [a backlog item](../../backlog/engine-materializer-declared-fold-properties.md).
- Checkpoints do not survive a restart. The first late entry after one
  costs a full rebuild, which leaves checkpoints behind it.
- The rebuild marker ([backlog](../../backlog/engine-materializer-rebuild-marker.md))
  stays open across a restart. Its in-memory half closes here, because the
  view now remembers the lowest position it still owes a fold for.
- No wire change, and no change to what `EntriesMerged` reports.
- Entries stamped far in the future are not refused or held back at the
  merge. Refusing one stalls its author's whole stream behind it.
- Compaction still ends in a full rebuild: it removes entries, so no state
  folded from them is a state of the stream any more.

## Anti-goals

- A view that differs between two devices that hold the same entries. Every
  path here must end in exactly the state a fold of the whole stream from
  its first entry would give.
- Breaking an application whose materializer is not pure. The phone app has
  three (see "Who gets checkpoints"); they must see no new call pattern
  unless the application asks for one.
- A lock or a chain of the materializer's own. Everything here runs inside
  the stream's span, which step 1 made the one place a stream is mutated.

## Approaches considered

**A. Checkpoints, fed by batch and flag.** Keep the merge's "contains
out-of-order entries" flag as the fold's input and add checkpoints behind
it. Smallest diff, but the flag is the tail-timestamp comparison: ties
still count as late, a local append is still never checked, and the cursor
can still move backwards.

**B. Checkpoints, decided by position (chosen, 2026-12-01).** The view is
handed the entries that landed and decides for itself, against its own
cursor and checkpoints, where to resume from. One rule covers merges and
local appends, ties stop costing anything, and the cursor cannot regress.

**C. Coalesced full rebuilds.** Mark the view stale and rebuild once when a
burst settles. Helps a catch-up burst, but a steady trickle of late entries
still pays for the whole log each time.

Two refinements to B as it was described to the owner, both mine and both
flagged for review:

- The view is handed the batch, not only "the lowest new position". In the
  common case, an entry that sorts after everything folded so far, the batch
  is folded straight onto the current state with no read of the store. A
  view that only followed the log would read the store on every append, and
  an existing adapter without a positional read would answer that with the
  whole stream.
- The fold stays inline, inside the append's or the merge's own span, on
  both twins. Moving the fold onto a worker of its own (what was sketched as
  "stage 2" for bug 3) would separate an append from its fold: a process
  that stops between the two has stored entries no view has folded, and one
  of them below the saved cursor then never is. See "Follow-up outside this
  item" for where bug 3 goes instead.

## Design

### Vocabulary

- **Position.** Where an entry sits in fold order: timestamp, then author,
  then sequence. `FoldCursor` already is this value. On Kotlin it lives in
  `sync/domain/values`; on Dart it moves from
  `sync/application/materialization` to `sync/domain/value_objects`, the
  place its twin has, because a domain rule now takes it.
- **Cursor.** The position of the last entry a view has folded.
- **Landing.** The lowest position among entries that are in the store and
  that the view has not yet committed a fold of.
- **Checkpoint.** A state the view passed through, the position it is the
  fold up to, and its **ordinal**: how many entries the view had folded
  since its base when it passed through that state.
- **Base.** Where a view's count starts: the empty state a rebuild begins
  from, or the state and cursor `initial(isReset: false)` loaded.
- **Resume point.** Where a fold starts from: the tail, a checkpoint, or
  the start.

### The rule: where to resume from

`FoldResume` is a pure domain service in `sync/domain/services`. It sees
positions only, never a state:

```
FoldResume.plan(cursor, checkpoints, landing) -> ResumePoint
  cursor is null, or cursor precedes landing      -> ResumePoint.tail
  else, the newest checkpoint that precedes landing -> ResumePoint.checkpoint(index)
  else                                             -> ResumePoint.start
```

`checkpoints` are the checkpoint positions, oldest first. `ResumePoint` is a
small sealed value in `sync/domain/value_objects` (`values` on Kotlin).

`precedes` is a new method on `FoldCursor`: `a.precedes(b)` is true when `b`
sorts strictly after `a` and that is certain. The existing
`isBefore(entry)` becomes `precedes(FoldCursor.fromEntry(entry))`. A legacy
timestamp-only cursor (one read back from a string persisted before the
position was complete) keeps its rule that a tie is not certain, so a tie
against one resolves towards the start, never towards skipping an entry.

### The rule: which checkpoints to keep

`CheckpointSpacing` is the second pure domain service. A view with its tail
at ordinal `n` keeps the checkpoint at ordinal `o < n` when

```
o is a multiple of the largest power of two not above (n - o)
```

so one checkpoint survives per doubling of the distance from the tail:
distance 1, one in 2..3, one in 4..7, one in 8..15, and so on. Two
properties make this the whole policy, and both are pinned by tests:

- **It only ever drops.** If the rule keeps `o` when the tail is at `n + 1`
  it also kept `o` when the tail was at `n`, so a checkpoint wanted later
  was never thrown away earlier. The view can apply the rule after every
  fold and never has to go back for a state.
- **It bounds the refold.** For an entry landing with `d` entries above it,
  the nearest checkpoint below it has fewer than `4d` entries above it, or
  the view is less than `4d` entries long.

`CheckpointSpacing.retain(ordinals, tail, capacity)` applies the rule and
then keeps the newest `capacity` of what is left. Capacity zero keeps
nothing: that is checkpoints turned off.

Ordinals count from the view's base, so they need no knowledge of how many
entries lie below a cursor loaded from storage, and the rule holds for any
origin.

### What a view keeps

`MaterializerState` (application, as today) gains three things beside its
state and cursor:

- `checkpoints`: a list of `FoldCheckpoint<T>` (state, position, ordinal),
  oldest first. `FoldCheckpoint` is an application type: it carries the
  application's state. Only its positions and ordinals go to the domain.
- `ordinal`: the ordinal of the current state.
- `owedFrom`: the landing of a fold that did not commit, or null.

A checkpoint is a reference to a state the fold already produced, not a
copy. That is sound because the contract already asks for an immutable
state, and it is why a materializer that mutates the state it is handed
must not have checkpoints turned on.

A checkpoint is valid while no entry has been inserted at or below its
position and none removed. So a late entry drops every checkpoint above it,
and a reset drops them all; both follow from how each fold below chooses
what to carry forward, not from a separate invalidation step.

### Folding what landed

`MaterializationService.foldEntries(channel, stream, entries)` loses its
`containsOutOfOrderEntries` parameter. It is still called only from inside
the stream's span, still starts every materializer of the stream before
awaiting any (Dart) or isolates one failure from the rest (Kotlin), and now
does this for each:

```
landing = lower of (owedFrom, position of the lowest entry handed in)

not initialized:
  (state, cursor) = initial(isReset: false)
  cursor unreadable, or a cursor that does not precede landing -> rebuild
  else fold the store's entries after cursor onto state

initialized, by FoldResume.plan(cursor, checkpoint positions, landing):
  tail        fold the entries handed in onto the current state
  checkpoint  fold the store's entries after that checkpoint onto its state
  start       rebuild: initial(isReset: true), fold every entry in the store
```

The batch is folded in fold order whatever order it was handed in. Kotlin
already refuses an unsorted batch; Dart, which trusted the caller, sorts a
copy, since the lowest entry is now an input to a decision.

Each run captures the checkpoints `CheckpointSpacing` will want at the new
tail as it passes them, then carries forward the older ones that are still
valid:

| Resume point | Carried forward | Captured |
| --- | --- | --- |
| tail | every checkpoint, and the state the run started from | states inside the batch |
| checkpoint | that checkpoint and those below it | states inside the run |
| start | nothing | states inside the run |
| first initialisation | the loaded state and cursor, when the cursor is a full position | states inside the run |

and `CheckpointSpacing.retain` picks what stays.

Every run ends in the one commit the Dart service already has, and Kotlin
takes on: save first, then replace state, cursor, ordinal and checkpoints
together and clear `owedFrom`, then emit. A save that throws leaves the view
uninitialized with `owedFrom` set to the run's landing and no checkpoints,
so the next fold reads the persisted state back and, if what it owes lies
below the persisted cursor, rebuilds instead of resuming past it. That is
the in-memory half of the rebuild marker. Kotlin today mutates before it
saves; taking Dart's order there is part of this twin, with Dart's
`materialization_commit_test` as the pins to mirror.

`getState`'s first-use initialisation takes the same path as an
uninitialized fold, with `owedFrom` as its landing, so a read after a failed
save cannot resume past what the view still owes. `reset` is unchanged in
what it calls. Both leave checkpoints behind when checkpoints are on.

### Reading the entries after a position

A resume from a checkpoint needs the store's entries above it.

- **Kotlin:** `EntryRepository.entriesAfter(channelId, streamId, after:
  FoldCursor)` joins the port with a default body that filters `getAll`, so
  no existing adapter changes. An adapter that can answer it with an indexed
  read overrides it; the published `EntryRepositoryContractTest` gains the
  case that holds an override to the default's answer. This is the query
  that lets the server skip the whole-stream read.
- **Dart:** the port is an `abstract interface class`, so a new member would
  break every adapter at compile time, and no Dart node turns checkpoints on
  today. The service filters `getAll`. Recorded on the register as the one
  divergence this design leaves, to close when a Dart application turns
  checkpoints on.

### Who gets checkpoints

Resuming from a checkpoint is invisible to a materializer that keeps the
contract: a pure `fold`, an immutable state, and an `initial(isReset: true)`
that is only a way to get an empty state. It is visible to one that does
not, because a late entry no longer produces "`initial`, then every entry
again". The phone app has three such materializers: playback stamps each
signal with the device clock inside `fold` and hands its retained state back
from `initial` so re-folded signals tie; scripture highlights and user keep
bookkeeping keyed to those calls. The server's eleven are pure.

So checkpoints are a setting of the node, off by default:

```
CoordinatorConfig.foldCheckpoints: int = 0
```

The number is the most checkpoints one materializer may hold. Zero is
today's behaviour. The server sets it when it bumps its pin (16 covers a
late entry up to about 32,000 entries deep); the phone app leaves it alone.
`StateMaterializer`'s documentation gains a section saying what turning it
on assumes. Memory is the cost: up to that many states per materializer
that has folded since the node started, each a reference to whatever the
application's state type holds.

*The owner chose this on 2026-12-01 over a per-registration flag and over
turning it on for every node. A per-registration flag would move the number
from the config to `registerMaterializer` and change nothing else in this
design.*

### The far-future clock

A peer whose clock runs ahead of everyone leaves an entry at the tail that
every later entry sorts below.

- With checkpoints on, each later entry resumes from the checkpoint one
  below the tail and folds two entries: itself and the future one.
- With checkpoints off, each later entry is a full rebuild. For merges that
  is today's cost. For local appends it is new: today they are folded on top
  and the cursor follows them down, which is cheap and wrong. Correct and
  costly is the trade this design takes for a node that has not asked for
  checkpoints, on a condition that needs a peer with a broken clock.

### What does not change

- `DeltaMerger` still reads the tail timestamp and still computes
  `containsOutOfOrderEntries`; the coordinator still puts it on
  `EntriesMerged`. Its doc now says it is the conservative timestamp
  comparison and no longer decides what a materializer does.
  `ChannelService.foldMergedEntries` drops the parameter.
- `EntryRepository.getTailTimestamp` stays. The full-position tail the
  register asked for is no longer needed for the fold.
- The stream span, the removal span and every lock are as step 1 left them.
- `StateMaterializer`, `FoldCursor`'s persisted string, and the legacy
  cursor's handling.

## Tests

Written first, red on main where marked. Dart file names; Kotlin twins sit
in the matching test classes.

`fold_resume_test.dart` (domain): a null cursor and a cursor below the
landing answer tail; a landing below the cursor answers the newest
checkpoint below it; a landing below every checkpoint answers start; a
landing tying the cursor's timestamp but sorting after it on author answers
tail; a legacy cursor tied by the landing does not answer tail.

`checkpoint_spacing_test.dart` (domain): the rule on a worked table; "only
ever drops", checked exhaustively for every tail up to a few thousand; the
`4d` bound, checked the same way; capacity keeps the newest; capacity zero
keeps none.

`fold_cursor_test.dart` additions: `precedes` over full positions and the
legacy tie.

`materialization_resume_test.dart` (application), each asserting the final
state equals a fold of the whole stream and counting `fold` calls:

- (red) a local append that sorts below the cursor does not move the cursor
  down, and after a restart no entry is folded twice;
- an entry tying the cursor's timestamp and sorting after it on the author
  tie-break is folded on top, with no `initial(isReset: true)`; and (red)
  the same entry arriving through the merger, whose flag is true for it,
  does not rebuild;
- checkpoints off: a late entry calls `initial(isReset: true)` and folds
  every entry, exactly as today;
- checkpoints on: a late entry folds only the entries above the checkpoint
  it resumed from, and `initial` is not called;
- a second late entry above the first resumes from a checkpoint the first
  resume left;
- a late entry below every checkpoint rebuilds;
- under a far-future tail, ten appends fold two entries each;
- a late entry below a cursor loaded from storage rebuilds; one above it
  resumes from the loaded state;
- a batch handed in out of fold order is folded in fold order (Dart);
- a resume whose save throws leaves the view uninitialized, and the next
  in-order fold still folds the late entry (the marker's in-memory half);
- a reset leaves no checkpoint from before it;
- an order-sensitive materializer (an approval is dropped unless its request
  was folded first) reaches the right state when the request lands late,
  with checkpoints on and off.

Existing tests that pass `containsOutOfOrderEntries` are rewritten to make
the entry late by position instead; each keeps its assertion.

`coordinator` test: `foldCheckpoints` reaches the service; a negative value
is refused.

Kotlin only: the `EntryRepositoryContractTest` case for `entriesAfter`; the
commit-order pins mirrored from Dart; the seven architecture gates stay
green, with the two services pure and under `domain/services`.

## Documentation, in the same pull requests

- `CLAUDE.md` on both repos: the fold's rule and the two services, in the
  core package's key components and the Kotlin sync application section.
- `StateMaterializer`: what `foldCheckpoints` assumes of a materializer.
- `MaterializationService` (Kotlin): the "known limitation" note narrowed
  to the restart case.
- `docs/backlog/kt-normalize-twin-divergences.md`: the full-position tail
  row closed for the fold; the positional-read row added.
- `docs/backlog/engine-hot-path-performance.md`: the rebuild bullet done.
- `docs/backlog/engine-materializer-rebuild-marker.md`: the in-memory half
  noted as closed.
- `docs/roadmap.md`: the affected lines.
- A note for the server's pin bump: set `foldCheckpoints`, and optionally
  override `entriesAfter` in the Postgres adapter.

## Left to the builder

- Whether `ResumePoint` is a sealed class with three cases or an enum plus
  an index; the rule's three answers are what matters.
- The private shape of a fold run inside `MaterializationService`.
- Whether Kotlin's in-memory repository overrides `entriesAfter` with a
  binary search or takes the default.
- Wording of the trace line when a view resumes from a checkpoint.

## Calls made in this design, for the owner to check

1. The batch is handed to the view, not only the lowest new position.
2. The fold stays inline; nothing is moved onto a worker.
3. Checkpoints are a node setting, off by default (the owner's choice,
   2026-12-01).
4. The Dart port is not changed; Kotlin's gains `entriesAfter` with a
   default.
5. `FoldCursor` moves to the domain on Dart.
6. Kotlin takes Dart's save-first commit order as part of its twin.
7. With checkpoints off, a local append below the cursor is now a full
   rebuild instead of a wrong cheap fold.
8. `EntriesMerged.containsOutOfOrderEntries` keeps its conservative
   meaning.

## Follow-up outside this item

- **Bug 3**, the Kotlin receive collector. The sound fix keeps an append and
  its fold together and moves the whole delta merge off the shared collector
  onto a lane per peer. That is a change to the engine's receive path with
  its own decisions (lane bounds, a paused engine's queued pages, peer
  cleanup, where the primitive sits under the lock-placement gate), so it
  gets its own design, in its own thread (the owner's choice, 2026-12-01).
- The declarations that would let a view skip the work
  ([backlog](../../backlog/engine-materializer-declared-fold-properties.md)).
- The rebuild marker across a restart
  ([backlog](../../backlog/engine-materializer-rebuild-marker.md)).
- A positional read on the Dart port, when a Dart application turns
  checkpoints on.
