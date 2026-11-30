import 'dart:async';
import 'dart:typed_data';

import 'package:gossip/src/membership/domain/aggregates/peer_registry.dart';
import 'package:gossip/src/shared/domain/errors/sync_error.dart';
import 'package:gossip/src/shared/domain/events/domain_event.dart';
import 'package:gossip/src/shared/domain/value_objects/channel_id.dart';
import 'package:gossip/src/shared/domain/value_objects/hlc.dart';
import 'package:gossip/src/shared/domain/value_objects/log_entry.dart';
import 'package:gossip/src/shared/domain/value_objects/node_id.dart';
import 'package:gossip/src/shared/domain/value_objects/stream_id.dart';
import 'package:gossip/src/shared/domain/value_objects/version_vector.dart';
import 'package:gossip/src/shared/domain/value_objects/wire_version.dart';
import 'package:gossip/src/shared/infrastructure/in_memory_local_node_repository.dart';
import 'package:gossip/src/shared/infrastructure/in_memory_message_port.dart';
import 'package:gossip/src/shared/infrastructure/in_memory_time_port.dart';
import 'package:gossip/src/sync/application/channel_service.dart';
import 'package:gossip/src/sync/application/gossip_engine.dart';
import 'package:gossip/src/sync/application/materialization/materialization_service.dart';
import 'package:gossip/src/sync/application/stream_locks.dart';
import 'package:gossip/src/sync/domain/aggregates/stalled_range_registry.dart';
import 'package:gossip/src/sync/domain/entities/pull_request.dart';
import 'package:gossip/src/sync/domain/events/sync_events.dart';
import 'package:gossip/src/sync/domain/interfaces/retention_policy.dart';
import 'package:gossip/src/sync/domain/interfaces/state_materializer.dart';
import 'package:gossip/src/sync/domain/messages/delta_response.dart';
import 'package:gossip/src/sync/domain/messages/digest_response.dart';
import 'package:gossip/src/sync/domain/value_objects/channel_digest.dart';
import 'package:gossip/src/sync/domain/value_objects/stream_digest.dart';
import 'package:gossip/src/sync/infrastructure/in_memory_channel_repository.dart';
import 'package:gossip/src/sync/infrastructure/in_memory_entry_repository.dart';
import 'package:gossip/src/sync/infrastructure/membership_peer_directory.dart';
import 'package:gossip/src/sync/infrastructure/sync_message_codec.dart';
import 'package:test/test.dart';

import '../../support/parking_entry_repository.dart';
import '../../support/snapshot_channel_repository.dart';

/// Mirrors gossip-kt's `ChannelServiceConcurrencyTest`: each case parks one
/// call inside a repository, issues the competing call, and shows the second
/// waits for the first rather than interleaving with it.
///
/// Kotlin pins with no Dart twin, because a Dart future cannot be cancelled:
/// an append cancelled inside the fold still publishes its committed entry; a
/// removal cancelled while it waits on a fold destroys nothing; a removal
/// cancelled after its wait still finishes destroying the channel; a
/// registration attempted during a removal's wait does not survive it.
///
/// Kotlin pins with no Dart twin, because they pin `PullPlanner`'s per-stream
/// step, and Dart plans its pulls in the engine's digest handling, which
/// takes no stream lock (the spec puts the merge, not the plan, in a span):
/// an authorship floor adoption racing removeChannel cannot outlive the
/// clear; no stream of a digest keeps a mark across a removal that overtakes
/// the plan; a pull's send is handed out with the stream's lock already
/// released.
///
/// Kotlin's "concurrent appendEntry calls to one stream all succeed with
/// distinct contiguous sequences" is twinned in
/// `channel_service_append_race_test.dart`.
void main() {
  final localNode = NodeId('local');
  final channelId = ChannelId('ch1');
  final streamId = StreamId('s1');
  final events = <DomainEvent>[];
  final errors = <SyncError>[];

  late InMemoryEntryRepository inner;
  late ParkingEntryRepository entries;
  late SnapshotChannelRepository channels;
  late StreamLocks locks;
  late ChannelService service;

  setUp(() {
    events.clear();
    errors.clear();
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
      onError: errors.add,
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
  test('compactAll reports nothing when a removal takes the channel between '
      'the listing and the stream lock', () async {
    await service.createChannel(channelId);
    await service.createStream(
      channelId,
      streamId,
      const CountBasedRetention(1),
    );
    for (var i = 0; i < 3; i++) {
      await service.appendEntry(channelId, streamId, bytes(i));
    }
    events.clear();
    errors.clear();

    // Parked inside its span: the channel is still listed, so the pass finds
    // it, and the stream's lock is held, so the pass waits for it.
    final parked = entries.parkNext(ParkableOperation.clearChannel);
    final removal = service.removeChannel(channelId, forget: (_) {});
    await parked.arrived;
    final compaction = service.compactAll();
    // No signal marks a caller queued on a lock; settle the queue so the
    // pass has listed the channel and reached the stream's lock.
    await pumpEventQueue();

    parked.release();
    await Future.wait([removal, compaction]);

    expect(errors, isEmpty, reason: 'a stream a removal won is not an error');
    expect(
      events.whereType<StreamCompacted>(),
      isEmpty,
      reason: 'nothing was compacted in a channel the removal took',
    );
    expect(await inner.entryCount(channelId, streamId), 0);
  });

  test('a channel with many streams is removed and its stream locks are all '
      'released', () async {
    await service.createChannel(channelId);
    // Registered straight on the aggregate: one save instead of 500.
    final channel = (await channels.findById(channelId))!;
    final streams = [for (var i = 0; i < 500; i++) StreamId('stream-$i')];
    for (final id in streams) {
      channel.createStream(
        id,
        const KeepAllRetention(),
        occurredAt: DateTime.now(),
      );
    }
    channel.takeUncommittedEvents();
    await channels.save(channel);

    expect(await service.removeChannel(channelId, forget: (_) {}), isTrue);

    // A lock the removal failed to release would hold this wait forever.
    await Future.wait([
      for (final id in streams) locks.withStream(channelId, id, () async {}),
    ]).timeout(const Duration(seconds: 5));
  });

  test('the engine forgets a removed channel while a recreation of it is '
      'still queued', () async {
    await service.createChannel(channelId);
    await service.createStream(channelId, streamId, const KeepAllRetention());
    events.clear();
    final seenByForget = <List<Type>>[];

    final parked = entries.parkNext(ParkableOperation.clearChannel);
    final removal = service.removeChannel(
      channelId,
      forget: (_) => seenByForget.add([for (final e in events) e.runtimeType]),
    );
    await parked.arrived;
    // Queues on the channel lock the removal holds.
    final recreation = service.createChannel(channelId);

    parked.release();
    await Future.wait([removal, recreation]);

    expect(
      seenByForget,
      [<Type>[]],
      reason:
          'the forget runs once, before the removal is announced and while '
          'the recreation is still queued',
    );
    expect(events.map((e) => e.runtimeType), [ChannelRemoved, ChannelCreated]);
  });

  test('removing a channel with no streams clears the engine', () async {
    await service.createChannel(channelId);
    final forgotten = <ChannelId>[];

    expect(
      await service.removeChannel(channelId, forget: forgotten.add),
      isTrue,
    );
    expect(forgotten, [channelId]);

    expect(
      await service.removeChannel(channelId, forget: forgotten.add),
      isFalse,
    );
    expect(forgotten, [
      channelId,
    ], reason: 'a channel that does not exist has nothing to forget');
  });

  test('two concurrent member additions both survive', () async {
    await service.createChannel(channelId);
    final x = NodeId('member-x');
    final y = NodeId('member-y');

    final parked = channels.parkNext();
    final first = service.addMember(channelId, x);
    await parked.arrived;
    final second = service.addMember(channelId, y);
    await pumpEventQueue();

    parked.release();
    await Future.wait([first, second]);

    expect(await service.getMembers(channelId), {localNode, x, y});
  });

  test('a repeat createStream writes nothing', () async {
    await service.createChannel(channelId);
    await service.createStream(channelId, streamId, const KeepAllRetention());
    final before = channels.saveCount;

    await service.createStream(channelId, streamId, const KeepAllRetention());

    expect(
      channels.saveCount,
      before,
      reason: 'nothing changed, so nothing is persisted',
    );
  });

  test(
    'concurrent membership changes publish in the order they were saved',
    () async {
      await service.createChannel(channelId);
      final member = NodeId('contended-member');
      events.clear();

      final parked = channels.parkNext();
      final adding = service.addMember(channelId, member);
      await parked.arrived;
      final removing = service.removeMember(channelId, member);
      await pumpEventQueue();

      parked.release();
      await Future.wait([adding, removing]);

      final published = events
          .where((e) => e is MemberAdded || e is MemberRemoved)
          .toList();
      expect(published.map((e) => e.runtimeType), [MemberAdded, MemberRemoved]);
      expect(
        (await service.getMembers(channelId)).contains(member),
        isFalse,
        reason: 'the last event about the member agrees with the aggregate',
      );
    },
  );

  test('removeChannel excludes a concurrent append — it lands before the '
      'clear or fails on the missing stream', () async {
    await service.createChannel(channelId);
    await service.createStream(channelId, streamId, const KeepAllRetention());
    await service.appendEntry(channelId, streamId, bytes(1));

    final parked = entries.parkNext(ParkableOperation.clearChannel);
    final removal = service.removeChannel(channelId, forget: (_) {});
    await parked.arrived;
    final append = service.appendEntry(channelId, streamId, bytes(2));
    // Room for the append to reach, and queue behind, the stream lock.
    await pumpEventQueue();

    parked.release();
    await removal;
    await expectLater(
      append,
      throwsA(isA<StateError>()),
      reason: 'the append queued behind the removal and found its stream gone',
    );
    expect(
      await inner.entryCount(channelId, streamId),
      0,
      reason: 'no entry survives, whichever side of the clear it landed on',
    );
  });

  group('a removal or a replacement awaits no state-stream listener', () {
    // A broadcast controller's close completes only once every subscriber has
    // taken its done event; a paused one, or an `await for` whose body waits
    // on this stream's lock, never does. Awaited under the locks, either
    // wedges the channel id for good.
    const bound = Duration(seconds: 2);

    Future<Stream<int>> countedStream() async {
      await service.createChannel(channelId);
      await service.createStream(channelId, streamId, const KeepAllRetention());
      await service.registerMaterializer<int>(channelId, streamId, _Counter());
      await service.getState<int>(channelId, streamId);
      return service.getStateStream<int>(channelId, streamId)!;
    }

    test('removeChannel completes and releases its locks while a state '
        'subscriber is paused', () async {
      final subscription = (await countedStream()).listen((_) {});
      subscription.pause();

      expect(
        await service.removeChannel(channelId, forget: (_) {}).timeout(bound),
        isTrue,
      );
      await locks.withChannel(channelId, () async {}).timeout(bound);
      await locks.withStream(channelId, streamId, () async {}).timeout(bound);
      expect(
        await service.getState<int>(channelId, streamId),
        isNull,
        reason: 'the removed state answers nothing',
      );
      await subscription.cancel();
    });

    test('removeChannel completes while an await-for listener appends to the '
        'same stream, and the id stays usable', () async {
      final states = await countedStream();
      final appendQueued = Completer<void>();
      final listenerAppends = <Object>[];
      final listening = () async {
        await for (final _ in states) {
          if (listenerAppends.isNotEmpty) continue;
          // Held until the removal holds the stream, so this append queues
          // behind it while the listener has not taken its done event.
          await appendQueued.future;
          try {
            await service.appendEntry(channelId, streamId, bytes(7));
            listenerAppends.add('appended');
          } catch (e) {
            listenerAppends.add(e);
          }
        }
      }();

      await service.appendEntry(channelId, streamId, bytes(1));
      final removal = service.removeChannel(channelId, forget: (_) {});
      await pumpEventQueue();
      appendQueued.complete();

      expect(await removal.timeout(bound), isTrue);
      await listening.timeout(bound);

      expect(
        listenerAppends.whereType<StateError>(),
        isNotEmpty,
        reason: 'an append queued behind the removal finds its stream gone',
      );

      await service.createChannel(channelId).timeout(bound);
      await service
          .createStream(channelId, streamId, const KeepAllRetention())
          .timeout(bound);
      await service.appendEntry(channelId, streamId, bytes(2)).timeout(bound);
      expect(await inner.getAll(channelId, streamId), hasLength(1));
    });

    test('registering a replacement completes while a paused subscriber '
        'holds the previous state stream', () async {
      final subscription = (await countedStream()).listen((_) {});
      subscription.pause();

      await service
          .registerMaterializer<int>(channelId, streamId, _Counter())
          .timeout(bound);
      await locks.withChannel(channelId, () async {}).timeout(bound);
      expect(await service.getState<int>(channelId, streamId), 0);
      await subscription.cancel();
    });
  });

  group('against the engine, over the real channel repository', () {
    final peerId = NodeId('peer');
    late InMemoryChannelRepository realChannels;
    late ChannelService realService;
    late StalledRangeRegistry stalledRanges;
    late GossipEngine engine;
    late List<String> merged;
    ParkedCall? parkNextMerge;
    // The coordinator's merged-entries handler folds; most pins here only
    // need to see what was merged.
    var foldOnMerge = false;

    setUp(() async {
      realChannels = InMemoryChannelRepository();
      stalledRanges = StalledRangeRegistry();
      merged = [];
      parkNextMerge = null;
      foldOnMerge = false;
      realService = ChannelService(
        localNode: localNode,
        localNodeRepository: InMemoryLocalNodeRepository(nodeId: localNode),
        channelRepository: realChannels,
        entryRepository: entries,
        materializationService: MaterializationService(
          entryRepository: entries,
          locks: locks,
        ),
        locks: locks,
        onEvent: events.add,
        onError: errors.add,
      );
      final peers = PeerRegistry(localNode: localNode)
        ..addPeer(peerId, occurredAt: DateTime.now());
      final bus = InMemoryMessageBus();
      InMemoryMessagePort(peerId, bus);
      engine = GossipEngine(
        codec: SyncMessageCodec(wireVersion: WireVersion.v2),
        localNode: localNode,
        peerDirectory: MembershipPeerDirectory(peers),
        entryRepository: entries,
        channelRepository: realChannels,
        locks: locks,
        timePort: InMemoryTimePort(),
        messagePort: InMemoryMessagePort(localNode, bus),
        localNodeRepository: InMemoryLocalNodeRepository(nodeId: localNode),
        stalledRanges: stalledRanges,
        onError: errors.add,
        onEntriesMerged: (channel, stream, mergedEntries, outOfOrder) async {
          final park = parkNextMerge;
          parkNextMerge = null;
          if (park != null) await park.park();
          merged.addAll(mergedEntries.map((e) => '${e.author}:${e.sequence}'));
          if (foldOnMerge) {
            await realService.foldMergedEntries(
              channel,
              stream,
              mergedEntries,
              containsOutOfOrderEntries: outOfOrder,
            );
          }
        },
      );

      await realService.createChannel(channelId);
      await realService.createStream(
        channelId,
        streamId,
        const KeepAllRetention(),
      );
      // The engine's map is refreshed by the coordinator only after a
      // removal returns, so it still names the channel throughout.
      engine.setChannels({
        channelId: (await realChannels.findById(channelId))!,
      });
      events.clear();
      errors.clear();
    });

    LogEntry fromPeer(int sequence) => LogEntry(
      author: peerId,
      sequence: sequence,
      timestamp: Hlc(9000 + sequence, 0),
      payload: Uint8List.fromList([sequence]),
    );

    Future<PullRequest> armPull(VersionVector peerVersion) async {
      final issued = await engine.handleDigestResponse(
        DigestResponse(
          sender: peerId,
          digests: [
            ChannelDigest(
              channelId: channelId,
              streams: [StreamDigest(streamId: streamId, version: peerVersion)],
            ),
          ],
        ),
      );
      return issued.single;
    }

    test(
      'an inbound floor adoption racing removeChannel cannot outlive the clear',
      () async {
        final pull = await armPull(VersionVector({peerId: 9}));

        final parked = entries.parkNext(ParkableOperation.adoptVersionFloor);
        final merge = engine.handleDeltaResponse(
          DeltaResponse(
            sender: peerId,
            channelId: channelId,
            streamId: streamId,
            entries: const [],
            floor: VersionVector({peerId: 7}),
            inReplyTo: pull.id,
          ),
        );
        await parked.arrived;
        final removal = realService.removeChannel(
          channelId,
          forget: engine.clearPendingForChannel,
        );
        // Room for the removal to run, or to queue behind the stream lock.
        await pumpEventQueue();

        parked.release();
        await Future.wait([merge, removal]);

        expect(
          (await inner.getVersionVector(channelId, streamId)).entries,
          isEmpty,
          reason: 'the removal stands: no high-water mark survives it',
        );
        expect(
          (await inner.getCompactionFloor(channelId, streamId)).entries,
          isEmpty,
          reason: 'and no floor survives it either',
        );
      },
    );

    test('a continuation decided inside a merge keeps nothing in flight '
        'across a removal that follows', () async {
      final pull = await armPull(VersionVector({peerId: 5}));

      // Held after the batch is applied and before the continuation is
      // decided: the window an unlocked removal used to run in.
      final parked = parkNextMerge = ParkedCall();
      final merge = engine.handleDeltaResponse(
        DeltaResponse(
          sender: peerId,
          channelId: channelId,
          streamId: streamId,
          entries: [fromPeer(1)],
          hasMore: true,
          inReplyTo: pull.id,
        ),
      );
      await parked.arrived;
      final removal = realService.removeChannel(
        channelId,
        forget: engine.clearPendingForChannel,
      );
      // Room for the removal to run, or to queue behind the stream lock.
      await pumpEventQueue();

      parked.release();
      final (continuation, _) = await (merge, removal).wait;

      expect(
        continuation,
        isNotNull,
        reason: 'the merge decided on a continuation, so one was issued',
      );
      expect(
        engine.outstandingPullCount,
        0,
        reason: 'no continuation survives the removal that followed it',
      );
    });

    test(
      'a pull planned into a removal takes no mark and merges nothing',
      () async {
        // An answer that would merge its first entry and mark the hole after
        // it stalled, were it merged.
        DeltaResponse answerTo(PullRequest pull) => DeltaResponse(
          sender: peerId,
          channelId: channelId,
          streamId: streamId,
          entries: [fromPeer(1), fromPeer(3)],
          inReplyTo: pull.id,
        );
        VersionVector stalledShape() => stalledRanges.shapeSince(
          peerId,
          channelId,
          streamId,
          VersionVector.empty,
          nowMs: 0,
        );

        final parked = entries.parkNext(ParkableOperation.clearChannel);
        final removal = realService.removeChannel(
          channelId,
          forget: engine.clearPendingForChannel,
        );
        await parked.arrived;

        // Planned while the removal holds the stream, from the engine's map
        // that still names the channel; its answer queues on the stream.
        final duringSpan = engine.handleDeltaResponse(
          answerTo(await armPull(VersionVector({peerId: 3}))),
        );
        parked.release();
        await Future.wait([removal, duringSpan]);

        expect(merged, isEmpty, reason: 'the answer found the stream gone');
        expect(errors, isEmpty, reason: 'and its hole was never diagnosed');

        // The accepted residual: after the span and before the coordinator
        // refreshes the engine's map, a round can still plan a pull for the
        // channel. Its answer is turned away by the merge's own re-check.
        await engine.handleDeltaResponse(
          answerTo(await armPull(VersionVector({peerId: 3}))),
        );

        expect(
          stalledShape(),
          VersionVector.empty,
          reason: 'a stream the removal took takes no stalled-range mark',
        );
        expect(merged, isEmpty, reason: 'and nothing is merged into it');
        expect(await inner.getAll(channelId, streamId), isEmpty);
        expect(errors, isEmpty);
      },
    );

    test('an inbound merge racing removeChannel cannot land an entry after the '
        'clear', () async {
      final parked = entries.parkNext(ParkableOperation.appendAll);
      final merge = engine.handleDeltaResponse(
        DeltaResponse(
          sender: peerId,
          channelId: channelId,
          streamId: streamId,
          entries: [fromPeer(1)],
        ),
      );
      await parked.arrived;
      final removal = realService.removeChannel(
        channelId,
        forget: engine.clearPendingForChannel,
      );
      // Room for the removal to run, or to queue behind the stream lock.
      await pumpEventQueue();

      parked.release();
      await Future.wait([merge, removal]);

      expect(await realChannels.findById(channelId), isNull);
      expect(
        await inner.getAll(channelId, streamId),
        isEmpty,
        reason: 'the merge landed before the clear, which then took it',
      );
      expect(entries.applied, ['appendAll', 'clearChannel']);
    });

    test('an append and a merge to one stream do not interleave', () async {
      entries.applied.clear();
      final parked = entries.parkNext(ParkableOperation.appendAll);
      final merge = engine.handleDeltaResponse(
        DeltaResponse(
          sender: peerId,
          channelId: channelId,
          streamId: streamId,
          entries: [fromPeer(1)],
        ),
      );
      await parked.arrived;

      final append = realService.appendEntry(channelId, streamId, bytes(9));
      await pumpEventQueue();
      expect(
        entries.applied,
        isEmpty,
        reason: 'the append must wait for the merge holding the stream',
      );

      parked.release();
      await Future.wait([merge, append]);

      expect(entries.applied, ['appendAll', 'append']);
      expect(await inner.getAll(channelId, streamId), hasLength(2));
    });

    test('an inbound merge racing compactStream cannot fold onto a state '
        'compaction has rebuilt', () async {
      final compacted = StreamId('compacted');
      await realService.createStream(
        channelId,
        compacted,
        const CountBasedRetention(1),
      );
      await realService.registerMaterializer<int>(
        channelId,
        compacted,
        _Counter(),
      );
      for (var i = 0; i < 3; i++) {
        await realService.appendEntry(channelId, compacted, bytes(i));
      }
      foldOnMerge = true;

      // Held between the compaction's read and its removal.
      final parkedRemoval = entries.parkNext(ParkableOperation.removeEntries);
      final compaction = realService.compactStream(channelId, compacted);
      await parkedRemoval.arrived;
      // Held at the merge's last step, so its fold can be made to land on
      // the far side of the compaction's rebuild — the one interleaving that
      // tells the two orders apart.
      final parkedFold = parkNextMerge = ParkedCall();
      final merge = engine.handleDeltaResponse(
        DeltaResponse(
          sender: peerId,
          channelId: channelId,
          streamId: compacted,
          // Stamped after every local entry, so its fold is incremental:
          // an out-of-order one would rebuild and hide the double count.
          entries: [
            LogEntry(
              author: peerId,
              sequence: 1,
              timestamp: Hlc(DateTime.now().millisecondsSinceEpoch + 60000, 0),
              payload: Uint8List.fromList([1]),
            ),
          ],
        ),
      );
      // Room for the merge to run, or to queue behind the stream lock.
      await pumpEventQueue();

      parkedRemoval.release();
      await compaction;
      // The merge is past the lock and inside its fold: the interleaving
      // this test is about exists only if it got this far.
      await parkedFold.arrived;
      parkedFold.release();
      await merge;

      expect(
        await realService.getState<int>(channelId, compacted),
        await inner.entryCount(channelId, compacted),
        reason: 'the materialized state counts the log exactly once',
      );
    });
  });
}

class _Counter extends StateMaterializer<int> {
  @override
  (int, String?) initial({required bool isReset}) => (0, null);

  @override
  int fold(int state, LogEntry entry) => state + 1;
}
