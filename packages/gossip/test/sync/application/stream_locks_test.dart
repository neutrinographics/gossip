import 'dart:async';

import 'package:gossip/src/shared/domain/value_objects/channel_id.dart';
import 'package:gossip/src/shared/domain/value_objects/stream_id.dart';
import 'package:gossip/src/sync/application/stream_locks.dart';
import 'package:test/test.dart';

/// Pins the exclusion [StreamLocks] sells: one holder at a time per stream,
/// a multi-stream holder that queues in sorted order and lets go of
/// everything it took however its body ends, and a channel lock that is a
/// separate lock rather than a coarser one.
void main() {
  final channel = ChannelId('channel-1');
  final stream = StreamId('stream-1');

  Future<void> settle() => Future<void>.delayed(Duration.zero);

  group('StreamLocks', () {
    test('two holders of the same stream run one after the other', () async {
      final locks = StreamLocks();
      final order = <String>[];
      final release = Completer<void>();

      final first = locks.withStream(channel, stream, () async {
        order.add('first in');
        await release.future;
        order.add('first out');
      });
      await settle();
      final second = locks.withStream(channel, stream, () async {
        order.add('second in');
      });
      await settle();

      expect(order, [
        'first in',
      ], reason: 'the second holder may not enter while the first is inside');

      release.complete();
      await Future.wait([first, second]);

      expect(order, ['first in', 'first out', 'second in']);
    });

    test('withStreams takes locks in sorted order and releases them all on '
        'failure', () async {
      final locks = StreamLocks();
      final a = StreamId('a');
      final b = StreamId('b');
      final c = StreamId('c');

      final releaseB = Completer<void>();
      final holder = locks.withStream(channel, b, () => releaseB.future);
      await settle();

      var bodyRan = false;
      Object? failure;
      final all = locks
          .withStreams<void>(channel, [c, b, a], () async {
            bodyRan = true;
            throw StateError('the body failed');
          })
          .catchError((Object e) {
            failure = e;
          });
      await settle();

      var tookA = false;
      var tookC = false;
      final probeA = locks.withStream(channel, a, () async => tookA = true);
      final probeC = locks.withStream(channel, c, () async => tookC = true);
      await settle();

      expect(tookA, isFalse, reason: 'a sorts before the held id: owned');
      expect(tookC, isTrue, reason: 'c sorts after it: not yet reached');
      expect(bodyRan, isFalse, reason: 'one lock short');

      releaseB.complete();
      await Future.wait([holder, all, probeA, probeC]);
      expect(bodyRan, isTrue);
      expect(failure, isA<StateError>());
      expect(tookA, isTrue);

      for (final id in [a, b, c]) {
        expect(
          await locks
              .withStream(channel, id, () async => true)
              .timeout(const Duration(seconds: 1)),
          isTrue,
          reason: 'every lock the failed body held is free again',
        );
      }
    });

    test('a stream lock and a channel lock are independent', () async {
      final locks = StreamLocks();
      final release = Completer<void>();
      final holder = locks.withStream(channel, stream, () => release.future);
      await settle();

      final ran = await locks
          .withChannel(channel, () async => true)
          .timeout(const Duration(seconds: 1));

      expect(ran, isTrue, reason: 'a separate lock, not a coarser one');
      release.complete();
      await holder;
    });

    test('withStreams with a repeated id takes that lock once', () async {
      final locks = StreamLocks();
      final a = StreamId('a');
      final b = StreamId('b');
      var runs = 0;

      await locks
          .withStreams(channel, [a, b, a], () async => runs++)
          .timeout(const Duration(seconds: 1));

      expect(runs, 1);
      for (final id in [a, b]) {
        await locks
            .withStream(channel, id, () async {})
            .timeout(const Duration(seconds: 1));
      }
    });

    test('withStreams with no streams runs the body holding nothing', () async {
      final locks = StreamLocks();
      expect(await locks.withStreams(channel, const [], () async => 1), 1);
    });
  });
}
