import 'dart:async';

import 'package:gossip/src/shared/domain/value_objects/channel_id.dart';
import 'package:gossip/src/shared/domain/value_objects/hlc.dart';
import 'package:gossip/src/shared/domain/value_objects/log_entry.dart';
import 'package:gossip/src/shared/domain/value_objects/log_entry_id.dart';
import 'package:gossip/src/shared/domain/value_objects/node_id.dart';
import 'package:gossip/src/shared/domain/value_objects/stream_id.dart';
import 'package:gossip/src/shared/domain/value_objects/version_vector.dart';
import 'package:gossip/src/sync/domain/interfaces/entry_repository.dart';

/// One call held at a parking point: the test learns it arrived by awaiting
/// [arrived] and lets it continue with [release], so no assertion depends on
/// how many microtask hops the code under test takes.
class ParkedCall {
  final Completer<void> _arrived = Completer<void>();
  final Completer<void> _released = Completer<void>();

  Future<void> get arrived => _arrived.future;

  bool get isParked => _arrived.isCompleted && !_released.isCompleted;

  void release() {
    if (!_released.isCompleted) _released.complete();
  }

  /// Called by the fake at the parking point.
  Future<void> park() {
    _arrived.complete();
    return _released.future;
  }
}

/// The [EntryRepository] operations a [ParkingEntryRepository] can hold.
enum ParkableOperation {
  append,
  appendAll,
  removeEntries,
  clearChannel,
  adoptVersionFloor,
}

/// An [EntryRepository] that delegates to another and can hold a chosen
/// mutating call until the test releases it, to pin down interleavings.
///
/// [applied] lists the mutating calls in the order they reached the delegate,
/// so a test can assert one landed before another without timing guesses.
class ParkingEntryRepository implements EntryRepository {
  final EntryRepository _inner;
  final Map<ParkableOperation, List<ParkedCall>> _queued = {};

  /// Names of the mutating calls, in the order the delegate received them.
  final List<String> applied = [];

  ParkingEntryRepository(this._inner);

  /// Holds the next call to [operation]; later calls pass through unless
  /// parked again.
  ParkedCall parkNext(ParkableOperation operation) {
    final parked = ParkedCall();
    _queued.putIfAbsent(operation, () => []).add(parked);
    return parked;
  }

  Future<void> _passThrough(ParkableOperation operation) async {
    final queue = _queued[operation];
    if (queue != null && queue.isNotEmpty) {
      await queue.removeAt(0).park();
    }
    applied.add(operation.name);
  }

  @override
  Future<void> append(
    ChannelId channel,
    StreamId stream,
    LogEntry entry,
  ) async {
    await _passThrough(ParkableOperation.append);
    await _inner.append(channel, stream, entry);
  }

  @override
  Future<void> appendAll(
    ChannelId channel,
    StreamId stream,
    List<LogEntry> entries,
  ) async {
    await _passThrough(ParkableOperation.appendAll);
    await _inner.appendAll(channel, stream, entries);
  }

  @override
  Future<void> removeEntries(
    ChannelId channel,
    StreamId stream,
    List<LogEntryId> ids,
  ) async {
    await _passThrough(ParkableOperation.removeEntries);
    await _inner.removeEntries(channel, stream, ids);
  }

  @override
  Future<List<LogEntry>> getAll(ChannelId channel, StreamId stream) =>
      _inner.getAll(channel, stream);

  @override
  Future<List<LogEntry>> entriesSince(
    ChannelId channel,
    StreamId stream,
    VersionVector since,
  ) => _inner.entriesSince(channel, stream, since);

  @override
  Future<int> latestSequence(
    ChannelId channel,
    StreamId stream,
    NodeId author,
  ) => _inner.latestSequence(channel, stream, author);

  @override
  Future<int> entryCount(ChannelId channel, StreamId stream) =>
      _inner.entryCount(channel, stream);

  @override
  Future<int> sizeBytes(ChannelId channel, StreamId stream) =>
      _inner.sizeBytes(channel, stream);

  @override
  Future<void> clearStream(ChannelId channel, StreamId stream) =>
      _inner.clearStream(channel, stream);

  @override
  Future<void> clearChannel(ChannelId channel) async {
    await _passThrough(ParkableOperation.clearChannel);
    await _inner.clearChannel(channel);
  }

  @override
  Future<VersionVector> getVersionVector(ChannelId channel, StreamId stream) =>
      _inner.getVersionVector(channel, stream);

  @override
  Future<VersionVector> getCompactionFloor(
    ChannelId channel,
    StreamId stream,
  ) => _inner.getCompactionFloor(channel, stream);

  @override
  Future<void> adoptVersionFloor(
    ChannelId channel,
    StreamId stream,
    VersionVector floor,
  ) async {
    await _passThrough(ParkableOperation.adoptVersionFloor);
    await _inner.adoptVersionFloor(channel, stream, floor);
  }

  @override
  Future<void> clearAll() => _inner.clearAll();

  @override
  Future<Hlc?> getTailTimestamp(ChannelId channel, StreamId stream) =>
      _inner.getTailTimestamp(channel, stream);
}
