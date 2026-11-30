import 'package:gossip/src/sync/domain/interfaces/entry_repository.dart';
import 'package:gossip/src/sync/domain/interfaces/state_materializer.dart';
import 'package:gossip/src/shared/domain/value_objects/channel_id.dart';
import 'package:gossip/src/shared/domain/value_objects/log_entry.dart';
import 'package:gossip/src/shared/domain/value_objects/stream_id.dart';
import 'package:gossip/src/sync/application/materialization/fold_cursor.dart';
import 'package:gossip/src/sync/application/materialization/materializer_state.dart';
import 'package:gossip/src/sync/application/stream_locks.dart';

/// Application service managing materialized state for event streams.
///
/// Owns the fold engine: registration, initialization, incremental folding,
/// out-of-order rebuild, and state streaming. Only accessed by `ChannelService`.
///
/// Materializer state is held in-memory and is NOT persisted. Applications
/// must re-register materializers after restart. Cached state and cursors
/// are persisted via the [StateMaterializer.save] callback.
class MaterializationService {
  final EntryRepository _entryRepository;
  final StreamLocks _locks;

  final Map<(ChannelId, StreamId, Type), MaterializerState<dynamic>> _states =
      {};

  MaterializationService({
    required EntryRepository entryRepository,
    required StreamLocks locks,
  }) : _entryRepository = entryRepository,
       _locks = locks;

  /// Registers a materializer for a (channel, stream, type) triple.
  ///
  /// Multiple materializers with different state types can coexist on the
  /// same stream. Registering a materializer with the same state type
  /// replaces the previous one, which is disposed at once.
  ///
  /// Returns the replaced state's closing (see [MaterializerState.dispose]);
  /// a caller holding a lock must not await it, and owes its failure a
  /// report.
  Future<void> register<T>(
    ChannelId channelId,
    StreamId streamId,
    StateMaterializer<T> materializer,
  ) {
    final key = (channelId, streamId, T);
    final previous = _states[key];
    _states[key] = MaterializerState<T>(materializer);
    return previous?.dispose() ?? Future<void>.value();
  }

  /// Returns the materialized state, initializing on first call.
  ///
  /// Returns null if no materializer of type [T] is registered, or if it was
  /// disposed while this call waited for the stream lock.
  ///
  /// First-use initialisation takes the stream's lock itself, so it cannot
  /// read a stream a removal is clearing; callers must not hold that stream's
  /// lock around this call (the lock is not re-entrant).
  Future<T?> getState<T>(ChannelId channelId, StreamId streamId) async {
    final key = (channelId, streamId, T);
    final matState = _states[key];
    if (matState == null) return null;
    final registered = matState as MaterializerState<T>;
    // Discarding drops a state from the registry at once; the mark is the
    // backstop should a disposed state ever be reachable here again.
    if (registered.disposed) return null;
    if (registered.isInitialized) return registered.cachedState;

    return _locks.withStream(channelId, streamId, () async {
      // Look up again: the wait may have outlived this state — a disposal
      // removed it, or a registration replaced it.
      final current = _states[key] as MaterializerState<T>?;
      if (current == null || current.disposed) return null;

      // A span queued ahead of this one may have initialized already.
      if (!current.isInitialized) {
        await _initialize<T>(current, channelId, streamId);
      }
      return current.cachedState;
    });
  }

  /// Returns the broadcast stream of state updates.
  ///
  /// Returns null if no materializer of type [T] is registered.
  Stream<T>? getStateStream<T>(ChannelId channelId, StreamId streamId) {
    final matState = _states[(channelId, streamId, T)];
    if (matState == null) return null;
    return (matState as MaterializerState<T>).stateStream;
  }

  /// Folds new entries into all materializers registered for the stream.
  ///
  /// If [containsOutOfOrderEntries] is true, performs a full rebuild.
  /// Otherwise performs an incremental fold of only the new entries.
  ///
  /// Called only from inside the stream's span (an append's or a merge's),
  /// which is what orders folds per materializer: every materializer of a
  /// stream is folded inside that stream's span, so this service keeps no
  /// chain of its own. It takes no lock, since the lock is not re-entrant.
  Future<void> foldEntries(
    ChannelId channelId,
    StreamId streamId,
    List<LogEntry> entries, {
    bool containsOutOfOrderEntries = false,
  }) async {
    // Start the fold for ALL materializers before awaiting any: awaiting
    // sequentially lets one throwing materializer starve its siblings of
    // the batch — their cursors then jump over it on the next successful
    // fold, a silent permanent divergence. Future.wait (non-eager) lets
    // every fold finish and still surfaces the first failure.
    final tasks = [
      for (final matState in _statesForStream(channelId, streamId).toList())
        _foldForState(
          matState,
          channelId,
          streamId,
          entries,
          containsOutOfOrderEntries: containsOutOfOrderEntries,
        ),
    ];
    await Future.wait(tasks);
  }

  /// Forces a full rebuild of all materializers for the stream.
  ///
  /// Called only from inside the stream's span (a reset's or a
  /// compaction's), like [foldEntries]; every rebuild is started before any
  /// is awaited for the same reason.
  Future<void> reset(ChannelId channelId, StreamId streamId) async {
    final tasks = [
      for (final matState in _statesForStream(channelId, streamId).toList())
        _fullRebuild(matState, channelId, streamId),
    ];
    await Future.wait(tasks);
  }

  /// Discards every materializer state of a channel at once, so a read or
  /// fold that runs after this call finds none — the counterpart of
  /// Kotlin's `discard`, a plain map removal.
  ///
  /// Returns the closing of their state streams (see
  /// [MaterializerState.dispose]); a removal holds the channel's and its
  /// streams' locks around this call, so it must not await that closing,
  /// and owes its failure a report.
  Future<void> discardChannel(ChannelId channelId) {
    final keys = _states.keys.where((key) => key.$1 == channelId).toList();
    return Future.wait([
      for (final key in keys) _states.remove(key)!.dispose(),
    ]).then<void>((_) {});
  }

  /// Disposes all materializer state.
  Future<void> disposeAll() async {
    // Snapshot: a register() landing between the awaits would otherwise
    // mutate the map mid-iteration.
    final states = _states.values.toList();
    _states.clear();
    for (final state in states) {
      await state.dispose();
    }
  }

  /// Returns all materializer states registered for a (channel, stream) pair.
  Iterable<MaterializerState<dynamic>> _statesForStream(
    ChannelId channelId,
    StreamId streamId,
  ) {
    return _states.entries
        .where((e) => e.key.$1 == channelId && e.key.$2 == streamId)
        .map((e) => e.value);
  }

  /// Type-safe dispatch: initializes if needed, then rebuilds or folds.
  Future<void> _foldForState<T>(
    MaterializerState<T> matState,
    ChannelId channelId,
    StreamId streamId,
    List<LogEntry> newEntries, {
    bool containsOutOfOrderEntries = false,
  }) async {
    if (!matState.isInitialized) {
      // Folds are serialized by the stream span and entries are stored
      // before foldEntries is called, so initialization's getAll() is
      // guaranteed to include [newEntries] — no separate fold needed.
      // BUT that guarantee only covers in-order batches: [_initialize]
      // resumes from the persisted cursor, folding only entries
      // [FoldCursor.isBefore] reports as strictly after it. An
      // out-of-order entry can carry an HLC that sorts BELOW the cursor
      // despite never having been folded (e.g. this materializer's last
      // successful save committed a later entry, then a failed save left
      // it uninitialized, and the entry now being folded is older still)
      // — the cursor filter would silently and permanently drop it. A
      // full rebuild re-folds every repository entry regardless of
      // position, so it can't have this hazard.
      if (containsOutOfOrderEntries) {
        await _fullRebuild<T>(matState, channelId, streamId);
      } else {
        await _initialize<T>(matState, channelId, streamId);
      }
      return;
    }

    if (containsOutOfOrderEntries) {
      await _fullRebuild<T>(matState, channelId, streamId);
    } else {
      final (state, cursor) = _computeIncrementalFold<T>(matState, newEntries);
      await _commit<T>(matState, state, cursor);
    }
  }

  /// Initializes a materializer on first use.
  ///
  /// Calls `initial(isReset: false)` to load cached state + cursor.
  /// If cursor is valid, folds only entries after the cursor.
  /// If cursor is invalid, falls back to full rebuild.
  Future<void> _initialize<T>(
    MaterializerState<T> matState,
    ChannelId channelId,
    StreamId streamId,
  ) async {
    final (state, cursorStr) = await matState.materializer.initial(
      isReset: false,
    );

    FoldCursor? cursor;
    if (cursorStr != null) {
      cursor = FoldCursor.tryParse(cursorStr);
      if (cursor == null) {
        await _fullRebuild<T>(matState, channelId, streamId);
        return;
      }
    }

    // Fold entries beyond the cursor (full entry order, not timestamp
    // alone — an entry TYING the cursor's timestamp may still be unfolded).
    final allEntries = await _entryRepository.getAll(channelId, streamId);
    final c = cursor; // promote to non-nullable
    final entriesToFold = c == null
        ? allEntries
        : allEntries.where(c.isBefore).toList();

    T currentState = state;
    for (final entry in entriesToFold) {
      currentState = matState.materializer.fold(currentState, entry);
    }

    final newCursor = allEntries.isNotEmpty
        ? FoldCursor.fromEntry(allEntries.last)
        : cursor;

    await _commit<T>(matState, currentState, newCursor);
  }

  /// Full rebuild: calls `initial(isReset: true)` and re-folds all entries.
  Future<void> _fullRebuild<T>(
    MaterializerState<T> matState,
    ChannelId channelId,
    StreamId streamId,
  ) async {
    final (resetState, _) = await matState.materializer.initial(isReset: true);
    final allEntries = await _entryRepository.getAll(channelId, streamId);

    T state = resetState;
    for (final entry in allEntries) {
      state = matState.materializer.fold(state, entry);
    }

    final cursor = allEntries.isNotEmpty
        ? FoldCursor.fromEntry(allEntries.last)
        : null;

    await _commit<T>(matState, state, cursor);
  }

  /// Computes the incremental fold result without mutating [matState] —
  /// mutation and publication are `_commit`'s job.
  (T, FoldCursor?) _computeIncrementalFold<T>(
    MaterializerState<T> matState,
    List<LogEntry> newEntries,
  ) {
    T state = matState.cachedState as T;
    for (final entry in newEntries) {
      state = matState.materializer.fold(state, entry);
    }
    final cursor = newEntries.isNotEmpty
        ? FoldCursor.fromEntry(newEntries.last)
        : matState.cursor;
    return (state, cursor);
  }

  /// Publishes a fold result: save, then mutate in-memory state, then
  /// emit. The single publish contract for every fold path (initialize,
  /// incremental fold, full rebuild).
  ///
  /// Save must happen first: mutating before a save that then fails would
  /// publish a state the persistence layer never durably recorded, so a
  /// restart (or any other reader of the persisted cursor) would diverge
  /// from what's in memory. Saving first means a failed save simply leaves
  /// [matState] at its previous state and cursor — unpublished, nothing
  /// mutated, nothing emitted.
  ///
  /// A failed save marks the materializer uninitialized rather than
  /// leaving it as-is: the caller that hits the failure typically folds
  /// only the batch that just failed, not the ones before it, so a later
  /// retry of "the next fold" would fold only NEW entries and silently
  /// skip the failed batch forever — durably losing it once that later
  /// fold's save succeeds and advances the cursor past it. Marking
  /// uninitialized routes the next operation through [_initialize], which
  /// re-reads the last committed snapshot and refolds every repository
  /// entry past the cursor — sound because the entry repository still
  /// holds the failed batch's entries, and save-first ordering guarantees
  /// persistence only ever holds committed snapshots to resume from.
  Future<void> _commit<T>(
    MaterializerState<T> matState,
    T state,
    FoldCursor? cursor,
  ) async {
    if (cursor != null) {
      try {
        await matState.materializer.save(state, cursor.toString());
      } catch (_) {
        matState.isInitialized = false;
        rethrow;
      }
    }
    matState.cursor = cursor;
    matState.cachedState = state;
    matState.isInitialized = true;
    matState.emit(state);
  }
}
