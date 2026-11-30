import 'dart:async';
import 'dart:typed_data';

import 'package:gossip/src/shared/domain/events/domain_event.dart';
import 'package:gossip/src/shared/domain/value_objects/channel_id.dart';
import 'package:gossip/src/shared/domain/value_objects/log_entry.dart';
import 'package:gossip/src/shared/domain/value_objects/node_id.dart';
import 'package:gossip/src/shared/domain/value_objects/stream_id.dart';
import 'package:gossip/src/shared/infrastructure/in_memory_local_node_repository.dart';
import 'package:gossip/src/sync/application/channel_service.dart';
import 'package:gossip/src/sync/application/materialization/materialization_service.dart';
import 'package:gossip/src/sync/application/stream_locks.dart';
import 'package:gossip/src/sync/domain/aggregates/channel_aggregate.dart';
import 'package:gossip/src/sync/domain/events/sync_events.dart';
import 'package:gossip/src/sync/domain/interfaces/channel_repository.dart';
import 'package:gossip/src/sync/domain/interfaces/retention_policy.dart';
import 'package:gossip/src/sync/domain/interfaces/state_materializer.dart';
import 'package:gossip/src/sync/infrastructure/in_memory_entry_repository.dart';
import 'package:test/test.dart';

import '../../support/parking_entry_repository.dart';
import '../../support/snapshot_channel_repository.dart';

/// Mirrors gossip-kt's `ChannelServiceConcurrencyTest`: each case parks one
/// call inside a repository, issues the competing call, and shows the second
/// waits for the first rather than interleaving with it.
void main() {
  final localNode = NodeId('local');
  final channelId = ChannelId('ch1');
  final streamId = StreamId('s1');
  final events = <DomainEvent>[];

  late InMemoryEntryRepository inner;
  late ParkingEntryRepository entries;
  late SnapshotChannelRepository channels;
  late StreamLocks locks;
  late ChannelService service;

  setUp(() {
    events.clear();
    inner = InMemoryEntryRepository();
    entries = ParkingEntryRepository(inner);
    channels = SnapshotChannelRepository();
    locks = StreamLocks();
    service = ChannelService(
      localNode: localNode,
      localNodeRepository: InMemoryLocalNodeRepository(nodeId: localNode),
      channelRepository: channels,
      entryRepository: entries,
      materializationService: MaterializationService(
        entryRepository: entries,
        locks: locks,
      ),
      locks: locks,
      onEvent: events.add,
    );
  });

  Uint8List bytes(int b) => Uint8List.fromList([b]);

  test(
    'an append and a compaction to the same stream do not interleave',
    () async {
      await service.createChannel(channelId);
      await service.createStream(
        channelId,
        streamId,
        const CountBasedRetention(2),
      );
      for (var i = 0; i < 3; i++) {
        await service.appendEntry(channelId, streamId, bytes(i));
      }
      entries.applied.clear();

      final parked = entries.parkNext(ParkableOperation.removeEntries);
      final compaction = service.compactStream(channelId, streamId);
      await parked.arrived;

      final append = service.appendEntry(channelId, streamId, bytes(99));
      await pumpEventQueue();
      expect(
        entries.applied,
        isEmpty,
        reason: 'the append must wait for the compaction holding the stream',
      );

      parked.release();
      await Future.wait([compaction, append]);

      expect(entries.applied, ['removeEntries', 'append']);
      final stored = await inner.getAll(channelId, streamId);
      expect(stored.any((e) => e.payload.first == 99), isTrue);
    },
  );

  test('two concurrent createChannel calls persist the channel once', () async {
    final parked = channels.parkNext();
    final first = service.createChannel(channelId);
    await parked.arrived;
    final second = service.createChannel(channelId);
    await pumpEventQueue();

    parked.release();
    await Future.wait([first, second]);

    expect(channels.saveCount, 1);
    expect(events.whereType<ChannelCreated>(), hasLength(1));
  });

  test('a repeat createStream cannot overwrite a stream another caller '
      'creates meanwhile', () async {
    await service.createChannel(channelId);
    final other = StreamId('s2');

    final parked = channels.parkNext();
    final first = service.createStream(
      channelId,
      streamId,
      const KeepAllRetention(),
    );
    await parked.arrived;
    final second = service.createStream(
      channelId,
      other,
      const KeepAllRetention(),
    );
    await pumpEventQueue();

    parked.release();
    await Future.wait([first, second]);

    expect(
      await service.getStreamIds(channelId),
      unorderedEquals([streamId, other]),
    );
  });

  test('resetState waits for an append in flight on the stream', () async {
    await service.createChannel(channelId);
    await service.createStream(channelId, streamId, const KeepAllRetention());
    await service.registerMaterializer<int>(channelId, streamId, _Counter());

    final parked = entries.parkNext(ParkableOperation.append);
    final append = service.appendEntry(channelId, streamId, bytes(1));
    await parked.arrived;

    var resetDone = false;
    final reset = service
        .resetState(channelId, streamId)
        .then((_) => resetDone = true);
    await pumpEventQueue();
    expect(resetDone, isFalse);

    parked.release();
    await Future.wait([append, reset]);
    expect(resetDone, isTrue);
  });

  test('a createChannel that parks between its lookup and its save cannot '
      'erase a stream another joiner registers meanwhile', () async {
    final parked = channels.parkNext();
    final first = service.createChannel(channelId);
    await parked.arrived;

    final joiner = () async {
      await service.createChannel(channelId);
      await service.createStream(channelId, streamId, const KeepAllRetention());
    }();
    await pumpEventQueue();

    parked.release();
    await Future.wait([first, joiner]);

    expect(await service.hasStream(channelId, streamId), isTrue);
  });
}

class _Counter extends StateMaterializer<int> {
  @override
  (int, String?) initial({required bool isReset}) => (0, null);

  @override
  int fold(int state, LogEntry entry) => state + 1;
}
