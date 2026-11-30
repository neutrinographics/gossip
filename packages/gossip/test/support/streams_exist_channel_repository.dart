import 'package:gossip/src/shared/domain/value_objects/channel_id.dart';
import 'package:gossip/src/shared/domain/value_objects/node_id.dart';
import 'package:gossip/src/shared/domain/value_objects/stream_id.dart';
import 'package:gossip/src/sync/domain/aggregates/channel_aggregate.dart';
import 'package:gossip/src/sync/domain/interfaces/channel_repository.dart';

/// A channel store in which every channel holds every stream.
///
/// Engine tests hand channels straight to `GossipEngine.setChannels` and never
/// persist them, yet the merge re-checks the stream against the repository
/// once it holds the stream's lock. This answers that check for tests that do
/// not exercise removal; a test about a removed stream seeds a real
/// repository instead.
class StreamsExistChannelRepository implements ChannelRepository {
  @override
  Future<ChannelAggregate?> findById(ChannelId id) async =>
      _EveryStreamChannel(id);

  @override
  Future<void> save(ChannelAggregate channel) async {}

  @override
  Future<void> delete(ChannelId id) async {}

  @override
  Future<List<ChannelId>> listIds() async => const [];

  @override
  Future<bool> exists(ChannelId id) async => true;

  @override
  Future<int> get count async => 0;

  @override
  Future<void> clearAll() async {}
}

class _EveryStreamChannel extends ChannelAggregate {
  _EveryStreamChannel(ChannelId id)
    : super(id: id, localNode: NodeId('streams-exist'));

  @override
  bool hasStream(StreamId id) => true;
}
