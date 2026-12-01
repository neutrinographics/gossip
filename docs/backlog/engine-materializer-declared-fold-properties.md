# Let an application say what its derived view can tolerate, so a late entry costs nothing

**Track:** Sync engine   **Depends on:** nothing

## What this is

Applications can register a "materializer": a small piece of code that folds
the synchronized entry log into whatever shape the app actually wants — a
member list, a progress record, a counter. Entries are folded in one agreed
order, so every device ends up with the same view.

Sometimes an entry arrives late: it belongs earlier in that order than
entries the view has already folded. The library cannot know whether the
order matters to a given view, so it assumes it always does. It goes back to
a state from before the late entry and folds forward again from there. The
library keeps a few such earlier states in memory to go back to, which makes
this much cheaper than starting from nothing, but it is still repeated work,
and after a restart those remembered states are gone.

This item is the other half: let the application tell the library more about
its view, so the library can do less. Two declarations are worth considering.

- **"Order does not matter to this view."** A view that only counts, or that
  keeps the newest value per key by the entry's own timestamp, reaches the
  same answer whatever order entries are folded in. For such a view a late
  entry can simply be folded on top, and nothing is ever redone.
- **"I will keep earlier states myself."** A view that does depend on order
  could save a few earlier states alongside its latest one, so the library
  still has somewhere to go back to after a restart.

## Why it matters

The library-side fix removes most of the cost of a late entry, but not all
of it, and none of it survives a restart. A busy server with many writers
sees late entries constantly, and its views are saved to a database, so
every bit of repeated folding is repeated database work too. A view that can
honestly say "order does not matter" would never pay for a late entry again.

It was left out of the library-side fix on purpose (owner's decision,
2026-11-30): it changes what applications must write and promise, and a
wrong promise produces a view that silently differs between devices. The
views on the server today do depend on order — an approval that is folded
before the request it approves is dropped — so they would have to be
redesigned before they could make the first promise.

## Rough approach

Both declarations are additions to the contract between the library and a
materializer, so existing materializers must keep working unchanged and the
default must stay "order matters, nothing extra is saved". The first is a
single yes-or-no the materializer answers. The second needs a place to put
earlier states and a rule for which ones to keep, which the library-side fix
already has in memory and could hand over. Either one wants a test kit an
application can run against its own materializer to check the promise it is
making, because the library cannot check it.

## Related

- [Cut redundant work on the message hot path](engine-hot-path-performance.md)
  — where the cost of rebuilding on a late entry was first recorded, with
  the opt-in named as one way out.
- [Remember that a view needs rebuilding, even across a crash](engine-materializer-rebuild-marker.md)
  — the other change to the same contract; the two should be designed
  together so applications are asked to change once.
- The library-side fix: `docs/superpowers/specs/2026-12-01-fold-resume-design.md`.
