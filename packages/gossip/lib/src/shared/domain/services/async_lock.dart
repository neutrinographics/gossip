import 'dart:async';
import 'dart:collection';

/// A mutual-exclusion lock: at most one holder at a time, waiters admitted
/// in arrival order.
///
/// It exists beside `KeyedTaskChain` because a chain of futures cannot let
/// one holder hold several locks and release them all (a span over many
/// streams needs exactly that); a lock with explicit [acquire] and [release]
/// can.
///
/// Not re-entrant: a holder that asks for the lock it already holds waits
/// on itself forever, so callers state one nesting order and keep to it.
///
/// Single-isolate (ADR-001): no atomics needed.
///
/// The gate batch moves this to `shared/infrastructure` together with
/// `KeyedTaskChain`, where concurrency primitives belong.
class AsyncLock {
  final Queue<Completer<void>> _waiters = Queue();
  bool _locked = false;

  /// Whether some holder currently has the lock.
  bool get isLocked => _locked;

  /// Completes when the caller holds the lock; every call must be paired
  /// with one [release].
  Future<void> acquire() {
    if (!_locked) {
      _locked = true;
      return Future<void>.value();
    }
    final waiter = Completer<void>();
    _waiters.add(waiter);
    return waiter.future;
  }

  /// Hands the lock to the longest-waiting caller, or unlocks it.
  ///
  /// Throws [StateError] when nobody holds it: an unpaired release would
  /// admit a second holder.
  void release() {
    if (!_locked) {
      throw StateError('AsyncLock released without a holder');
    }
    if (_waiters.isEmpty) {
      _locked = false;
    } else {
      _waiters.removeFirst().complete();
    }
  }

  /// Runs [body] while holding the lock, releasing it whether [body]
  /// returns or throws.
  Future<T> synchronized<T>(Future<T> Function() body) async {
    await acquire();
    try {
      return await body();
    } finally {
      release();
    }
  }
}
