import 'package:gossip/src/shared/domain/value_objects/channel_id.dart';
import 'package:gossip/src/sync/domain/aggregates/channel_aggregate.dart';
import 'package:gossip/src/sync/domain/interfaces/channel_repository.dart';

import 'parking_entry_repository.dart';

/// A channel store that hands out copies, as a database-backed one does, so a
/// stale read-modify-write loses the concurrent change instead of sharing it.
class SnapshotChannelRepository implements ChannelRepository {
  final Map<ChannelId, ChannelAggregate> _stored = {};
  final List<ParkedCall> _parked = [];
  int saveCount = 0;

  /// Holds the next [findById] after it has read, so the caller resumes with
  /// what it read before the hold.
  ParkedCall parkNext() {
    final parked = ParkedCall();
    _parked.add(parked);
    return parked;
  }

  ChannelAggregate _copy(ChannelAggregate c) => ChannelAggregate.reconstitute(
    id: c.id,
    localNode: c.localNode,
    memberIds: c.memberIds,
    streams: {for (final s in c.streamIds) s: c.getRetentionPolicy(s)!},
  );

  @override
  Future<ChannelAggregate?> findById(ChannelId id) async {
    final found = _stored[id];
    final snapshot = found == null ? null : _copy(found);
    if (_parked.isNotEmpty) await _parked.removeAt(0).park();
    return snapshot;
  }

  @override
  Future<void> save(ChannelAggregate channel) async {
    saveCount++;
    _stored[channel.id] = _copy(channel);
  }

  @override
  Future<void> delete(ChannelId id) async => _stored.remove(id);

  @override
  Future<List<ChannelId>> listIds() async => _stored.keys.toList();

  @override
  Future<bool> exists(ChannelId id) async => _stored.containsKey(id);

  @override
  Future<int> get count async => _stored.length;

  @override
  Future<void> clearAll() async => _stored.clear();
}
