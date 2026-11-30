import 'dart:async';
import 'dart:typed_data';

import 'package:gossip/src/shared/domain/value_objects/channel_id.dart';
import 'package:gossip/src/shared/domain/value_objects/hlc.dart';
import 'package:gossip/src/shared/domain/value_objects/log_entry.dart';
import 'package:gossip/src/shared/domain/value_objects/node_id.dart';
import 'package:gossip/src/shared/domain/value_objects/stream_id.dart';
import 'package:gossip/src/shared/infrastructure/in_memory_local_node_repository.dart';
import 'package:gossip/src/sync/application/channel_service.dart';
import 'package:gossip/src/sync/application/materialization/materialization_service.dart';
import 'package:gossip/src/sync/application/stream_locks.dart';
import 'package:gossip/src/sync/domain/interfaces/retention_policy.dart';
import 'package:gossip/src/sync/domain/interfaces/state_materializer.dart';
import 'package:gossip/src/sync/infrastructure/in_memory_channel_repository.dart';
import 'package:gossip/src/sync/infrastructure/in_memory_entry_repository.dart';
import 'package:test/test.dart';

import '../../../support/parking_entry_repository.dart';

/// Mirrors gossip-kt's `MaterializationServiceConcurrencyTest` where the
/// behaviour exists on one isolate. The materialization service keeps no
/// chain of its own: a fold is ordered by the stream span its caller holds,
/// so these pins drive it through those spans.
///
/// Kotlin's "concurrent foldEntries and reset do not produce corrupt state"
/// is twinned by the rebuild pin below. Its "a quiesce cancelled part way
/// leaves every state it had already claimed live" has no Dart twin: a Dart
/// future cannot be cancelled, and the discard takes every state at once.
void main() {
  final localNode = NodeId('local');
  final remote = NodeId('remote');
  final channelId = ChannelId('ch1');
  final streamId = StreamId('s1');

  late InMemoryEntryRepository inner;
  late ParkingEntryRepository entries;
  late StreamLocks locks;
  late MaterializationService materialization;
  late ChannelService service;

  setUp(() async {
    inner = InMemoryEntryRepository();
    entries = ParkingEntryRepository(inner);
    locks = StreamLocks();
    materialization = MaterializationService(
      entryRepository: entries,
      locks: locks,
    );
    service = ChannelService(
      localNode: localNode,
      localNodeRepository: InMemoryLocalNodeRepository(nodeId: localNode),
      channelRepository: InMemoryChannelRepository(),
      entryRepository: entries,
      materializationService: materialization,
      locks: locks,
    );
    await service.createChannel(channelId);
    await service.createStream(channelId, streamId, const KeepAllRetention());
  });

  LogEntry fromRemote(int sequence) => LogEntry(
    author: remote,
    sequence: sequence,
    timestamp: Hlc(9000 + sequence, 0),
    payload: Uint8List.fromList([100 + sequence]),
  );

  test('a rebuild and an incremental fold queued behind it fold each entry '
      'exactly once', () async {
    final payloads = _PayloadsMaterializer();
    await service.registerMaterializer<List<int>>(
      channelId,
      streamId,
      payloads,
    );
    expect(await service.getState<List<int>>(channelId, streamId), isEmpty);

    // The merge's span, simulated: it stores a remote entry that sorts
    // before the tail and rebuilds, and foldEntries takes no lock of its own.
    // The span is held by hand around the repository and the fold rather
    // than around appendEntry, which takes this stream's lock itself and,
    // inside a held span, would wait on itself (the lock is not re-entrant).
    final rebuild = payloads.parkNextReset();
    final merge = locks.withStream(channelId, streamId, () async {
      await entries.appendAll(channelId, streamId, [fromRemote(1)]);
      await service.foldMergedEntries(channelId, streamId, [
        fromRemote(1),
      ], containsOutOfOrderEntries: true);
    });
    await rebuild.arrived;
    final append = service.appendEntry(
      channelId,
      streamId,
      Uint8List.fromList([1]),
    );

    // Room for the append to store its entry, or to queue behind the span.
    await pumpEventQueue();

    rebuild.release();
    await Future.wait([merge, append]);

    expect(
      await service.getState<List<int>>(channelId, streamId),
      [101, 1],
      reason:
          'each entry is in the state once: the append waited for the '
          'rebuild instead of being read by it and then folded again',
    );
  });

  test('an operation that queued behind a disposal neither folds nor '
      'resurrects the state', () async {
    final saving = _SavingMaterializer();
    await service.registerMaterializer<int>(channelId, streamId, saving);
    await service.appendEntry(channelId, streamId, Uint8List.fromList([1]));
    expect(saving.saves, 1);

    // Parked inside the removal's span, every stream lock held.
    final parked = entries.parkNext(ParkableOperation.clearChannel);
    final removal = service.removeChannel(channelId, forget: (_) {});
    await parked.arrived;
    final lateFold = locks.withStream(
      channelId,
      streamId,
      () => materialization.foldEntries(channelId, streamId, [fromRemote(1)]),
    );
    final lateRead = materialization.getState<int>(channelId, streamId);

    parked.release();
    await Future.wait([removal, lateFold]);

    expect(
      saving.saves,
      1,
      reason:
          'the fold that queued behind the disposal neither folds nor saves',
    );
    expect(
      await lateRead,
      isNull,
      reason: 'a read that queued behind the disposal sees no state',
    );
    expect(await materialization.getState<int>(channelId, streamId), isNull);
  });

  test('a disposal waits for an in-flight fold to save, and the fold after it '
      'finds nothing', () async {
    final saving = _SavingMaterializer();
    await service.registerMaterializer<int>(channelId, streamId, saving);
    final log = <String>[];
    saving.onSave = () => log.add('save');

    final parkedSave = saving.parkNextSave();
    final append = service.appendEntry(
      channelId,
      streamId,
      Uint8List.fromList([1]),
    );
    await parkedSave.arrived;
    final removal = service
        .removeChannel(channelId, forget: (_) {})
        .then((_) => log.add('disposed'));
    // Room for the removal to run, or to queue behind the stream lock.
    await pumpEventQueue();
    expect(log, isEmpty, reason: 'nothing has got past the parked save yet');

    parkedSave.release();
    await Future.wait([append, removal]);
    expect(log, [
      'save',
      'disposed',
    ], reason: 'the save lands, and only then does the state go');

    await locks.withStream(
      channelId,
      streamId,
      () => materialization.foldEntries(channelId, streamId, [fromRemote(2)]),
    );
    expect(log, [
      'save',
      'disposed',
    ], reason: 'a fold arriving after the disposal finds no state to save');
    expect(await materialization.getState<int>(channelId, streamId), isNull);
  });

  test(
    'a materializer registered while a disposal waits is not disposed of',
    () async {
      final saving = _SavingMaterializer();
      await service.registerMaterializer<int>(channelId, streamId, saving);
      final parkedSave = saving.parkNextSave();
      final append = service.appendEntry(
        channelId,
        streamId,
        Uint8List.fromList([1]),
      );
      await parkedSave.arrived;
      final removal = service.removeChannel(channelId, forget: (_) {});
      await pumpEventQueue();

      // Queues on the channel lock the removal holds, so it lands after the
      // discard rather than being taken by it.
      final registration = service.registerMaterializer<int>(
        channelId,
        streamId,
        _SavingMaterializer(),
      );

      parkedSave.release();
      await Future.wait([append, removal, registration]);
      await service.createChannel(channelId);
      await service.createStream(channelId, streamId, const KeepAllRetention());
      await service.appendEntry(channelId, streamId, Uint8List.fromList([2]));

      expect(
        await service.getState<int>(channelId, streamId),
        1,
        reason:
            'the materializer registered during the disposal is still there, '
            'and folds the recreated stream',
      );
    },
  );

  test('a state being discarded answers null even once initialised', () async {
    await materialization.register<int>(
      channelId,
      streamId,
      _SavingMaterializer(),
    );
    await service.appendEntry(channelId, streamId, Uint8List.fromList([1]));
    expect(await materialization.getState<int>(channelId, streamId), 1);

    // Not awaited: the discard takes effect at once, while the state's
    // stream may still be closing.
    final disposal = materialization.discardChannel(channelId);
    final read = materialization.getState<int>(channelId, streamId);
    await disposal;

    expect(await read, isNull);
  });
}

/// Folds each entry's first payload byte into a list, so an entry folded
/// twice shows up twice; a full rebuild can be parked in `initial`.
class _PayloadsMaterializer extends StateMaterializer<List<int>> {
  ParkedCall? _nextReset;

  ParkedCall parkNextReset() => _nextReset = ParkedCall();

  @override
  Future<(List<int>, String?)> initial({required bool isReset}) async {
    final park = isReset ? _nextReset : null;
    if (park != null) {
      _nextReset = null;
      await park.park();
    }
    return (const <int>[], null);
  }

  @override
  List<int> fold(List<int> state, LogEntry entry) => [
    ...state,
    entry.payload.first,
  ];
}

/// Counts entries and the saves that persist them.
class _SavingMaterializer extends StateMaterializer<int> {
  int saves = 0;

  @override
  (int, String?) initial({required bool isReset}) => (0, null);

  @override
  int fold(int state, LogEntry entry) => state + 1;

  void Function()? onSave;
  ParkedCall? _nextSave;

  ParkedCall parkNextSave() => _nextSave = ParkedCall();

  @override
  Future<void> save(int state, String cursor) async {
    final park = _nextSave;
    _nextSave = null;
    if (park != null) await park.park();
    saves++;
    onSave?.call();
  }
}
