import 'package:gossip/src/shared/domain/services/async_lock.dart';
import 'package:gossip/src/shared/domain/value_objects/channel_id.dart';
import 'package:gossip/src/shared/domain/value_objects/stream_id.dart';

/// The locks that serialize everything which reads and then writes one
/// stream's entries (local appends, compaction, removal, and the gossip
/// engine's inbound merges) and the channel-level locks that serialize a
/// channel's creation and removal.
///
/// One holder for the whole sync context, so the two paths that mutate a
/// stream cannot each own a private lock the other never takes: exclusion
/// that only one side observes is no exclusion at all, and that is what a
/// lock map living inside one collaborator buys.
///
/// Lock hierarchy: a channel lock may be held while stream locks are taken,
/// never the reverse. That reverse edge is the one that would deadlock
/// against the removal, the one path that holds both. [withStreams] takes
/// its locks in sorted order, so two multi-stream holders cannot deadlock
/// each other either. The locks are not re-entrant: a body that asks for a
/// lock it already holds waits on itself forever.
///
/// A lock is retained once its stream or channel is first used, and there is
/// deliberately no way to drop one: replacing a lock somebody may still be
/// inside hands the next caller a fresh, unheld lock for the same key, which
/// is precisely the exclusion this holder exists to provide, and no moment
/// can be shown to be free of holders. The holder therefore lives and dies
/// with the coordinator that built it, and its size is bounded by the
/// streams and channels this node has ever held.
///
/// The critical sections these guard await repository IO, so a span is not
/// atomic without them even on a single isolate (ADR-001).
class StreamLocks {
  /// Per-(channel, stream) lock guarding every read-then-write span over one
  /// stream's entries.
  ///
  /// Reading the next sequence and storing the entry are separate awaited
  /// repository calls, not one atomic step; without this, concurrent appends
  /// to the same stream could interleave between them, allocate the same
  /// sequence, and one caller would fail on the resulting duplicate,
  /// punished for a timing accident and not a mistake of its own.
  /// Serializing per (channel, stream) turns that race into ordinary
  /// queuing: every concurrent caller succeeds, and streams other than the
  /// contended one are untouched.
  ///
  /// Compaction reads the stream, decides, and removes, and must not
  /// interleave with an append or with a second compaction, so it takes the
  /// same lock.
  final Map<(ChannelId, StreamId), AsyncLock> _streamLocks = {};

  /// Per-channel lock guarding a load, modify, save span over one channel
  /// aggregate.
  ///
  /// The repositories hand out copies, so two callers that load the same
  /// channel and both save would each write their own snapshot and the
  /// second would erase the first's change.
  ///
  /// Creation is the same span with a null load, so it runs under the same
  /// lock: two joiners racing to create one channel must not each save their
  /// own fresh aggregate.
  final Map<ChannelId, AsyncLock> _channelLocks = {};

  /// Serializes everything that loads, changes and saves one channel
  /// aggregate.
  Future<T> withChannel<T>(ChannelId channelId, Future<T> Function() body) =>
      _channelLocks.putIfAbsent(channelId, AsyncLock.new).synchronized(body);

  /// Serializes everything that reads and then writes one stream's entries.
  Future<T> withStream<T>(
    ChannelId channelId,
    StreamId streamId,
    Future<T> Function() body,
  ) => _streamLock(channelId, streamId).synchronized(body);

  /// Holds every one of [streamIds]'s locks for the span of [body], which is
  /// what a channel-wide operation needs; the removal is the one caller that
  /// must hold more than one stream's lock at a time, and it holds the
  /// channel's lock outside them.
  ///
  /// Acquires them one after another rather than one inside another: a
  /// channel's stream count is bounded by nothing in the contract, and a
  /// lock per nesting level costs a frame and a fresh list per level, so a
  /// large channel would have become one that cannot be removed at all. Every
  /// lock taken is released in the `finally`, in reverse, whether [body] ran
  /// or threw, and only the locks actually acquired are released.
  ///
  /// Repeated ids are taken once: the lock is not re-entrant, so a second
  /// acquire of one already held would wait on itself forever.
  ///
  /// Sorted here rather than at the call site, so all callers queue for a
  /// shared pair of streams in the same order and none can hold one while
  /// waiting for another it has already passed.
  Future<T> withStreams<T>(
    ChannelId channelId,
    Iterable<StreamId> streamIds,
    Future<T> Function() body,
  ) async {
    final locks =
        (streamIds.toSet().toList()..sort((a, b) => a.value.compareTo(b.value)))
            .map((id) => _streamLock(channelId, id))
            .toList();
    var held = 0;
    try {
      while (held < locks.length) {
        await locks[held].acquire();
        held++;
      }
      return await body();
    } finally {
      while (held > 0) {
        locks[--held].release();
      }
    }
  }

  /// The retained lock for one stream, minted on first use.
  AsyncLock _streamLock(ChannelId channelId, StreamId streamId) =>
      _streamLocks.putIfAbsent((channelId, streamId), AsyncLock.new);
}
