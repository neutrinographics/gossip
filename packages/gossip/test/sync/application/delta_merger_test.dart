import 'dart:async';
import 'dart:typed_data';

import 'package:gossip/src/shared/domain/errors/sync_error.dart';
import 'package:gossip/src/shared/domain/value_objects/channel_id.dart';
import 'package:gossip/src/shared/domain/value_objects/hlc.dart';
import 'package:gossip/src/shared/domain/value_objects/log_entry.dart';
import 'package:gossip/src/shared/domain/value_objects/node_id.dart';
import 'package:gossip/src/shared/domain/value_objects/stream_id.dart';
import 'package:gossip/src/shared/domain/value_objects/version_vector.dart';
import 'package:gossip/src/shared/infrastructure/in_memory_local_node_repository.dart';
import 'package:gossip/src/shared/infrastructure/in_memory_time_port.dart';
import 'package:gossip/src/sync/application/delta_merger.dart';
import 'package:gossip/src/sync/application/stream_locks.dart';
import 'package:gossip/src/sync/domain/aggregates/channel_aggregate.dart';
import 'package:gossip/src/sync/domain/interfaces/retention_policy.dart';
import 'package:gossip/src/sync/infrastructure/in_memory_channel_repository.dart';
import 'package:gossip/src/sync/domain/aggregates/stalled_range_registry.dart';
import 'package:gossip/src/sync/domain/entities/pull_request.dart';
import 'package:gossip/src/sync/domain/messages/delta_response.dart';
import 'package:gossip/src/sync/domain/value_objects/answered_pull.dart';
import 'package:gossip/src/sync/domain/value_objects/request_id.dart';
import 'package:gossip/src/sync/domain/services/hlc_clock.dart';
import 'package:gossip/src/shared/domain/services/time_source.dart';
import 'package:gossip/src/sync/infrastructure/in_memory_entry_repository.dart';
import 'package:test/test.dart';

/// Unit tests for [DeltaMerger], extracted from `GossipEngine`:
/// `_mergeChain`, `_selectContiguousEntries`/`ContiguityGap`,
/// `_reportedGaps`/`_reportContiguityGaps`, the merge body of
/// `_mergeInner` from its floor-adoption block onward, and
/// `_updateHlcFromEntries`. Driven against a real
/// [InMemoryEntryRepository] — no mocks of the repository — per the
/// engine's own testing convention.
///
/// The engine-level tests in gossip_engine_contiguity_test.dart and
/// gossip_engine_catchup_test.dart pin the same behavior end-to-end through
/// the engine's public API, now via [DeltaMerger] underneath.
void main() {
  final channelId = ChannelId('ch1');
  final streamId = StreamId('s1');
  final authorA = NodeId('author-a');
  final authorB = NodeId('author-b');
  final peer1 = NodeId('peer1');

  /// A pull this response answered whole — what the engine hands the merger
  /// for a response it settled against a request of ours. The elapsed
  /// reading is the engine's business; nothing here reads it.
  const answeredWhole = AnsweredPull(elapsedMs: 42, remaining: <NodeId>{});

  LogEntry entryOf(NodeId author, int seq, int tsMs) => LogEntry(
    author: author,
    sequence: seq,
    timestamp: Hlc(tsMs, 0),
    payload: Uint8List.fromList([seq]),
  );

  DeltaResponse deltaOf(
    List<LogEntry> entries, {
    NodeId? sender,
    bool hasMore = false,
    VersionVector floor = VersionVector.empty,
  }) => DeltaResponse(
    sender: sender ?? peer1,
    channelId: channelId,
    streamId: streamId,
    entries: entries,
    hasMore: hasMore,
    floor: floor,
  );

  /// Builds a [DeltaMerger] wired to a real [InMemoryEntryRepository],
  /// recording every observable side effect for assertions. Individual
  /// tests override only the callbacks/collaborators they care about.
  ({
    DeltaMerger merger,
    InMemoryEntryRepository entryRepository,
    InMemoryChannelRepository channelRepository,
    StreamLocks locks,
    HlcClock hlcClock,
    StalledRangeRegistry stalledRanges,
    InMemoryTimePort timePort,
    List<SyncError> errors,
    List<
      ({
        ChannelId channelId,
        StreamId streamId,
        List<LogEntry> entries,
        bool containsOutOfOrderEntries,
      })
    >
    mergedEntries,
    List<String> logs,
    List<PullRequest> continuationsIssued,
    List<void> newEntriesMergedCalls,
    List<String> callOrder,
  })
  build() {
    final entryRepository = InMemoryEntryRepository();
    final channelRepository = InMemoryChannelRepository();
    final locks = StreamLocks();
    final channel = ChannelAggregate(id: channelId, localNode: NodeId('local'))
      ..createStream(
        streamId,
        const KeepAllRetention(),
        occurredAt: DateTime(2026),
      );
    unawaited(channelRepository.save(channel));
    final timePort = InMemoryTimePort();
    final hlcClock = HlcClock(TimeSource(timePort));
    final stalledRanges = StalledRangeRegistry();
    final errors = <SyncError>[];
    final mergedEntries =
        <
          ({
            ChannelId channelId,
            StreamId streamId,
            List<LogEntry> entries,
            bool containsOutOfOrderEntries,
          })
        >[];
    final logs = <String>[];
    final continuationsIssued = <PullRequest>[];
    final newEntriesMergedCalls = <void>[];
    final callOrder = <String>[];

    final merger = DeltaMerger(
      entryRepository: entryRepository,
      channelRepository: channelRepository,
      locks: locks,
      hlcClock: hlcClock,
      localNodeRepository: InMemoryLocalNodeRepository(),
      onError: errors.add,
      onLog: (level, message, [error, stack]) => logs.add('$level: $message'),
      onEntriesMerged:
          (channelId, streamId, entries, containsOutOfOrderEntries) async {
            callOrder.add('onEntriesMerged');
            mergedEntries.add((
              channelId: channelId,
              streamId: streamId,
              entries: entries,
              containsOutOfOrderEntries: containsOutOfOrderEntries,
            ));
          },
      onNewEntriesMerged: () {
        callOrder.add('onNewEntriesMerged');
        newEntriesMergedCalls.add(null);
      },
      onContinuationIssued:
          (
            peer,
            channelId,
            streamId,
            since, {
            required wanted,
            required carrying,
          }) {
            callOrder.add('onContinuationIssued');
            // Stands in for the engine's issue transition: it mints an
            // identity and answers with the request, which is all the
            // merger does with it.
            final request = PullRequest(
              id: RequestId('cont-${continuationsIssued.length}'),
              peer: peer,
              channelId: channelId,
              streamId: streamId,
              since: since,
              wanted: wanted,
              issuedAtMs: timePort.nowMs,
              carrying: carrying,
            );
            continuationsIssued.add(request);
            return request;
          },
      stalledRanges: stalledRanges,
      timePort: timePort,
    );

    return (
      merger: merger,
      entryRepository: entryRepository,
      channelRepository: channelRepository,
      locks: locks,
      hlcClock: hlcClock,
      stalledRanges: stalledRanges,
      timePort: timePort,
      errors: errors,
      mergedEntries: mergedEntries,
      logs: logs,
      continuationsIssued: continuationsIssued,
      newEntriesMergedCalls: newEntriesMergedCalls,
      callOrder: callOrder,
    );
  }

  group('DeltaMerger — stream span', () {
    test(
      'a stream removed while the merge waited is not merged into',
      () async {
        final h = build();
        final held = Completer<void>();
        final entered = Completer<void>();
        final holder = h.locks.withStream(channelId, streamId, () async {
          entered.complete();
          await held.future;
        });
        await entered.future;

        final merge = h.merger.merge(
          deltaOf([entryOf(authorA, 1, 1001), entryOf(authorA, 2, 1002)]),
          answered: answeredWhole,
        );
        await h.channelRepository.delete(channelId);
        held.complete();
        await holder;
        final result = await merge;

        expect(result.mergedNewEntries, isFalse);
        expect(result.continuation, isNull);
        expect(await h.entryRepository.getAll(channelId, streamId), isEmpty);
        expect(
          h.logs.any(
            (l) => l.contains('trace') && l.contains('$channelId/$streamId'),
          ),
          isTrue,
          reason: 'the dropped page is logged, not silent: ${h.logs}',
        );
        expect(h.newEntriesMergedCalls, isEmpty);
      },
    );
  });

  group('DeltaMerger — contiguous merge', () {
    test('contiguous entries merge and advance the vector', () async {
      final h = build();

      final result = await h.merger.merge(
        deltaOf([entryOf(authorA, 1, 1001), entryOf(authorA, 2, 1002)]),
        answered: answeredWhole,
      );

      expect(result.mergedNewEntries, isTrue);
      expect(result.continuation, isNull);
      final vv = await h.entryRepository.getVersionVector(channelId, streamId);
      expect(vv[authorA], equals(2));
      expect(h.mergedEntries, hasLength(1));
      expect(
        h.mergedEntries.single.entries.map((e) => e.sequence),
        equals([1, 2]),
      );
    });
  });

  group('DeltaMerger — contiguity guard', () {
    test(
      'a gapped author is truncated at the gap with the prefix kept',
      () async {
        final h = build();

        final result = await h.merger.merge(
          deltaOf([
            entryOf(authorA, 1, 1001),
            entryOf(authorA, 2, 1002),
            entryOf(authorA, 4, 1004), // gap at 3
          ]),
          answered: answeredWhole,
        );

        expect(result.mergedNewEntries, isTrue);
        final all = await h.entryRepository.getAll(channelId, streamId);
        expect(
          all.map((e) => e.sequence),
          equals([1, 2]),
          reason:
              'seq 4 must be dropped — merging it would strand seq 3 '
              'forever',
        );
      },
    );

    test('duplicate/stale batches are filtered — no repository throw, no '
        'onEntriesMerged', () async {
      final h = build();
      await h.entryRepository.append(
        channelId,
        streamId,
        entryOf(authorA, 1, 1001),
      );

      final result = await h.merger.merge(
        deltaOf([entryOf(authorA, 1, 1001)]), // already held
        answered: answeredWhole,
      );

      expect(result.mergedNewEntries, isFalse);
      expect(result.continuation, isNull);
      expect(h.mergedEntries, isEmpty);
    });
  });

  group('DeltaMerger — floor adoption', () {
    test('solicited floor adoption raises the mark', () async {
      final h = build();

      await h.merger.merge(
        deltaOf([
          entryOf(authorA, 11, 1011),
        ], floor: VersionVector({authorA: 10})),
        answered: answeredWhole,
      );

      final vv = await h.entryRepository.getVersionVector(channelId, streamId);
      expect(
        vv[authorA],
        equals(11),
        reason: 'the floor raises the mark to 10, then seq 11 is contiguous',
      );
    });

    test('unsolicited floor is IGNORED', () async {
      final h = build();

      await h.merger.merge(
        deltaOf([
          entryOf(authorA, 11, 1011),
        ], floor: VersionVector({authorA: 10})),
        answered: null,
      );

      final vv = await h.entryRepository.getVersionVector(channelId, streamId);
      expect(
        vv[authorA],
        equals(0),
        reason:
            'an unsolicited claim must not move our floor — seq 11 is '
            'gapped against an empty local vector and dropped',
      );
      expect(h.mergedEntries, isEmpty);
    });
  });

  group('DeltaMerger — gap reporting', () {
    test('solicited gaps emit the error once per position (dedup)', () async {
      final h = build();

      await h.merger.merge(
        deltaOf([entryOf(authorA, 11, 1011)]),
        answered: answeredWhole,
      );
      expect(h.errors, hasLength(1));
      expect(h.errors.single.message, contains('11'));

      // Same gap position again — must not re-report.
      await h.merger.merge(
        deltaOf([entryOf(authorA, 11, 1011)]),
        answered: answeredWhole,
      );
      expect(h.errors, hasLength(1), reason: 'same gap reported once');
    });

    test('unsolicited gaps only trace-log — no error', () async {
      final h = build();

      await h.merger.merge(
        deltaOf([entryOf(authorA, 11, 1011)]),
        answered: null,
      );

      expect(h.errors, isEmpty);
      expect(
        h.logs.any((l) => l.startsWith('LogLevel.trace:')),
        isTrue,
        reason: 'an unsolicited gap must still be diagnosable via trace',
      );
    });

    test(
      'clearReportedGaps allows the same gap to be reported again',
      () async {
        final h = build();

        await h.merger.merge(
          deltaOf([entryOf(authorA, 11, 1011)]),
          answered: answeredWhole,
        );
        expect(h.errors, hasLength(1));

        h.merger.clearReportedGaps();

        await h.merger.merge(
          deltaOf([entryOf(authorA, 11, 1011)]),
          answered: answeredWhole,
        );
        expect(h.errors, hasLength(2));
      },
    );

    test(
      'clearReportedGapsForPeer only clears that peer\'s reported gaps',
      () async {
        final h = build();
        final peerA = NodeId('peerA');
        final peerB = NodeId('peerB');

        await h.merger.merge(
          deltaOf([entryOf(authorA, 11, 1011)], sender: peerA),
          answered: answeredWhole,
        );
        await h.merger.merge(
          deltaOf([entryOf(authorB, 11, 1011)], sender: peerB),
          answered: answeredWhole,
        );
        expect(h.errors, hasLength(2));

        h.merger.clearReportedGapsForPeer(peerA);

        // peerA's gap reports again; peerB's stays deduped.
        await h.merger.merge(
          deltaOf([entryOf(authorA, 11, 1011)], sender: peerA),
          answered: answeredWhole,
        );
        await h.merger.merge(
          deltaOf([entryOf(authorB, 11, 1011)], sender: peerB),
          answered: answeredWhole,
        );
        expect(h.errors, hasLength(3));
      },
    );

    test(
      'clearReportedGapsForChannel clears that channel\'s reported gaps only',
      () async {
        final h = build();

        await h.merger.merge(
          deltaOf([entryOf(authorA, 11, 1011)]),
          answered: answeredWhole,
        );
        expect(h.errors, hasLength(1));

        h.merger.clearReportedGapsForChannel(ChannelId('another'));
        await h.merger.merge(
          deltaOf([entryOf(authorA, 11, 1011)]),
          answered: answeredWhole,
        );
        expect(h.errors, hasLength(1), reason: 'other channel: still deduped');

        h.merger.clearReportedGapsForChannel(channelId);
        await h.merger.merge(
          deltaOf([entryOf(authorA, 11, 1011)]),
          answered: answeredWhole,
        );
        expect(h.errors, hasLength(2), reason: 'cleared: reported again');
      },
    );
  });

  group('DeltaMerger — HLC', () {
    test('HLC advances only from accepted entries', () async {
      final h = build();
      final before = h.hlcClock.current;

      // Gapped against empty vector: dropped, must not touch the clock.
      await h.merger.merge(
        deltaOf([entryOf(authorA, 5, 2000)]),
        answered: answeredWhole,
      );
      expect(h.hlcClock.current, equals(before));

      // Contiguous: accepted, must advance the clock.
      await h.merger.merge(
        deltaOf([entryOf(authorA, 1, 2000)]),
        answered: answeredWhole,
      );
      expect(h.hlcClock.current, isNot(equals(before)));
    });
  });

  group('DeltaMerger — continuation', () {
    test('hasMore + progress → continuation at the advanced vector', () async {
      final h = build();

      final result = await h.merger.merge(
        deltaOf([
          entryOf(authorA, 1, 1001),
          entryOf(authorA, 2, 1002),
        ], hasMore: true),
        answered: answeredWhole,
      );

      expect(result.continuation, isNotNull);
      expect(result.continuation!.channelId, equals(channelId));
      expect(result.continuation!.streamId, equals(streamId));
      expect(result.continuation!.since[authorA], equals(2));
      expect(result.continuation!.peer, equals(peer1));
      expect(h.continuationsIssued, hasLength(1));
      expect(h.continuationsIssued.single, same(result.continuation));
    });

    test('hasMore + no progress → null continuation', () async {
      final h = build();
      await h.entryRepository.append(
        channelId,
        streamId,
        entryOf(authorA, 1, 1001),
      );

      final result = await h.merger.merge(
        deltaOf([entryOf(authorA, 1, 1001)], hasMore: true), // duplicate
        answered: answeredWhole,
      );

      expect(
        result.continuation,
        isNull,
        reason:
            'no progress must not issue a continuation (infinite '
            'loop guard)',
      );
      expect(result.mergedNewEntries, isFalse);
      expect(h.continuationsIssued, isEmpty);
    });

    test(
      'a page nobody asked for claims more and is continued by nothing',
      () async {
        final h = build();

        final result = await h.merger.merge(
          deltaOf([
            entryOf(authorA, 1, 1001),
            entryOf(authorA, 2, 1002),
          ], hasMore: true),
          answered: null,
        );

        expect(result.mergedNewEntries, isTrue);
        expect(
          result.continuation,
          isNull,
          reason:
              'a push is merged as the push it is; what is left of it is '
              "planned by the next digest exchange, not by this node's "
              'continuation of a request it never made',
        );
        expect(h.continuationsIssued, isEmpty);
        expect(
          h.logs.where((l) => l.contains('answered no pull of ours')),
          hasLength(1),
        );
      },
    );

    test('an answer claiming more but carrying nothing takes no continuation '
        'out and throws nothing', () async {
      final h = build();

      // The transitional content rule answers an empty response whole, so
      // `remaining` is empty and the page carries no author either — a
      // continuation would be a request for no author at all.
      final result = await h.merger.merge(
        deltaOf(const [], hasMore: true),
        answered: answeredWhole,
      );

      expect(result.continuation, isNull);
      expect(result.mergedNewEntries, isFalse);
      expect(h.continuationsIssued, isEmpty);
      expect(h.errors, isEmpty);
    });

    test('callback order: onNewEntriesMerged fires before onEntriesMerged, '
        'which fires before onContinuationIssued', () async {
      final h = build();

      await h.merger.merge(
        deltaOf([entryOf(authorA, 1, 1001)], hasMore: true),
        answered: answeredWhole,
      );

      expect(
        h.callOrder,
        equals([
          'onNewEntriesMerged',
          'onEntriesMerged',
          'onContinuationIssued',
        ]),
        reason:
            'preserves the exact callback order: count+news '
            'before onEntriesMerged, pending re-mark right before the '
            'chained merge returns',
      );
    });
  });

  group('DeltaMerger — chain serialization', () {
    test('two concurrent same-stream merges serialize — no partial batches, '
        'no spurious errors', () async {
      final h = build();
      final peerA = NodeId('peerA');
      final peerB = NodeId('peerB');

      DeltaResponse from(NodeId sender, List<int> seqs) => DeltaResponse(
        sender: sender,
        channelId: channelId,
        streamId: streamId,
        entries: [for (final s in seqs) entryOf(authorA, s, 2000 + s)],
      );

      final results = await Future.wait([
        h.merger.merge(from(peerA, [1, 2, 3]), answered: null),
        h.merger.merge(from(peerB, [1, 2, 3, 4]), answered: null),
      ]);

      expect(h.errors, isEmpty);
      final stored = await h.entryRepository.getAll(channelId, streamId);
      expect(stored.map((e) => e.sequence), equals([1, 2, 3, 4]));
      // Every entry reported exactly once across the merge callbacks.
      final reported =
          h.mergedEntries
              .expand((m) => m.entries)
              .map((e) => e.sequence)
              .toList()
            ..sort();
      expect(reported, equals([1, 2, 3, 4]));
      expect(
        results.where((r) => r.mergedNewEntries).length,
        equals(2),
        reason: 'both batches contributed genuinely new entries',
      );
    });
  });

  group('DeltaMerger — stalled-range recording and shaping', () {
    test('a solicited gapped response records the stall', () async {
      final h = build();
      for (var i = 1; i <= 5; i++) {
        await h.entryRepository.append(
          channelId,
          streamId,
          entryOf(authorA, i, 1000 + i),
        );
      }

      await h.merger.merge(
        deltaOf([entryOf(authorA, 11, 2011), entryOf(authorA, 12, 2012)]),
        answered: answeredWhole,
      );

      final shaped = h.stalledRanges.shapeSince(
        peer1,
        channelId,
        streamId,
        VersionVector({authorA: 5}),
        nowMs: h.timePort.nowMs,
      );
      expect(
        shaped[authorA],
        12,
        reason: 'advertisedMax is the highest sequence in the response',
      );
    });

    test('an unsolicited gapped response records nothing', () async {
      final h = build();
      for (var i = 1; i <= 5; i++) {
        await h.entryRepository.append(
          channelId,
          streamId,
          entryOf(authorA, i, 1000 + i),
        );
      }

      await h.merger.merge(
        deltaOf([entryOf(authorA, 11, 2011)]),
        answered: null,
      );

      final base = VersionVector({authorA: 5});
      expect(
        h.stalledRanges.shapeSince(
          peer1,
          channelId,
          streamId,
          base,
          nowMs: h.timePort.nowMs,
        ),
        base,
      );
    });

    test('continuation requests carry the shaped vector', () async {
      final h = build();
      // Coverage at {authorA: 5} keeps the recorded expectation (6) live —
      // an expectation the advanced vector has passed would be stale and
      // rightly contribute nothing.
      for (var i = 1; i <= 5; i++) {
        await h.entryRepository.append(
          channelId,
          streamId,
          entryOf(authorA, i, 1000 + i),
        );
      }
      // Pre-recorded stall for authorA; a clean hasMore response for
      // authorB continues the drain.
      h.stalledRanges.recordGap(
        peer1,
        channelId,
        streamId,
        authorA,
        expectedNext: 6,
        advertisedMax: 208,
        nowMs: h.timePort.nowMs,
      );

      final result = await h.merger.merge(
        deltaOf([entryOf(authorB, 1, 3001)], hasMore: true),
        answered: answeredWhole,
      );

      expect(result.continuation, isNotNull);
      expect(
        result.continuation!.since[authorA],
        208,
        reason: 'a multi-chunk drain must not re-ship the stalled range',
      );
      expect(result.continuation!.since[authorB], 1);
    });
  });
}
