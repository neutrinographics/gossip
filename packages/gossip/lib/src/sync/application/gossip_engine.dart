import 'dart:async';
import 'dart:math';
import 'package:gossip/src/shared/domain/value_objects/log_level.dart';
import 'package:gossip/src/shared/domain/errors/sync_error.dart';
import 'package:gossip/src/shared/domain/interfaces/local_node_repository.dart';
import 'package:gossip/src/sync/domain/services/hlc_clock.dart';
import 'package:gossip/src/sync/domain/services/gossip_timing_policy.dart';
import 'package:gossip/src/shared/domain/services/generation_scheduler.dart';
import 'package:gossip/src/sync/domain/aggregates/outstanding_pulls.dart';
import 'package:gossip/src/sync/domain/entities/pull_request.dart';
import 'package:gossip/src/sync/domain/services/outstanding_pull_tracker.dart';
import 'package:gossip/src/sync/domain/value_objects/correlation.dart';
import 'package:gossip/src/sync/domain/aggregates/stalled_range_registry.dart';

import 'package:gossip/src/shared/domain/value_objects/node_id.dart';
import 'package:gossip/src/shared/domain/value_objects/channel_id.dart';
import 'package:gossip/src/shared/domain/value_objects/stream_id.dart';
import 'package:gossip/src/shared/domain/value_objects/version_vector.dart';
import 'package:gossip/src/shared/domain/value_objects/log_entry.dart';
import 'package:gossip/src/sync/domain/aggregates/channel_aggregate.dart';
import 'package:gossip/src/sync/application/stream_locks.dart';
import 'package:gossip/src/sync/domain/interfaces/channel_repository.dart';
import 'package:gossip/src/sync/domain/interfaces/entry_repository.dart';
import 'package:gossip/src/shared/domain/interfaces/time_port.dart';
import 'package:gossip/src/shared/domain/interfaces/message_port.dart';
import 'package:gossip/src/shared/domain/interfaces/message_codec.dart';
import 'package:gossip/src/sync/domain/interfaces/peer_directory.dart';
import 'package:gossip/src/sync/domain/value_objects/peer_holdings.dart';
import 'package:gossip/src/sync/domain/value_objects/sync_partner.dart';
import 'package:gossip/src/sync/infrastructure/sync_message_codec.dart';
import 'package:gossip/src/shared/domain/interfaces/protocol_message.dart';
import 'package:gossip/src/sync/domain/value_objects/channel_digest.dart';
import 'package:gossip/src/sync/domain/value_objects/stream_digest.dart';
import 'package:gossip/src/sync/domain/messages/digest_request.dart';
import 'package:gossip/src/sync/domain/messages/digest_response.dart';
import 'package:gossip/src/sync/domain/messages/delta_request.dart';
import 'package:gossip/src/sync/domain/messages/delta_response.dart';
import 'package:gossip/src/sync/domain/events/sync_events.dart';
import 'package:gossip/src/sync/application/delta_merger.dart';
import 'package:gossip/src/sync/application/digest_budgeter.dart';
import 'package:gossip/src/sync/domain/services/digest_answering.dart';
import 'package:gossip/src/sync/domain/services/digest_scoping.dart';
import 'package:gossip/src/sync/application/reactive_pusher.dart';

/// Protocol service implementing gossip-based anti-entropy synchronization.
///
/// [GossipEngine] synchronizes log entries across peers through periodic
/// digest exchange.
///
/// Five extracted collaborators own specialized concerns this class
/// orchestrates but no longer implements directly: [GossipTimingPolicy]
/// (round-interval pacing), [OutstandingPullTracker] (the transitions over
/// the pulls in flight — planning, correlation and the adaptive deadline),
/// [DigestBudgeter] (digest byte-budgeting), [ReactivePusher] (push
/// debounce), and [DeltaMerger] (the delta-merge pipeline).
///
/// ## Anti-Entropy Protocol (4 Steps)
///
/// It implements a 4-step anti-entropy protocol:
///
/// **Step 1: Digest Request** (see [effectiveGossipInterval] for the interval policy)
/// - Select the least-recently-synced reachable peer, filtered to exclude
///   congested peers and ones already gossiped with inside the recency
///   window, with a random tiebreak among equally-stale peers (see
///   [_selectGossipPartner])
/// - Digest the channels the peer has shown it holds and announce the rest
///   by id, under the announce budget (see [DigestScoping])
/// - Send [DigestRequest] containing our sync state
///
/// **Step 2: Digest Response**
/// - Peer receives request, learns what the sender holds from every channel
///   it names, and generates its own digests for the named channels it holds
/// - Sends [DigestResponse] with their version vectors
///
/// **Step 3: Delta Request**
/// - Compare peer's version vectors with ours
/// - Identify entries we're missing (peer has higher sequence numbers)
/// - Send [DeltaRequest] specifying what we need (since our version)
///
/// **Step 4: Delta Response**
/// - Peer computes missing entries based on our version vector
/// - Sends [DeltaResponse] with actual log entries
/// - We merge entries into our [EntryRepository]
///
/// ## Convergence Characteristics
///
/// - **Convergence time**: O(log n) rounds. At n=2 with a fast interval this
///   can be sub-second; at larger n it is roughly log2(n) × the gossip
///   interval — a few seconds at a ~1 s interval, longer on a slow BLE mesh
///   (fan-out is 1). Reactive push-on-write disseminates new *local* writes
///   faster than this periodic anti-entropy sweep.
/// - **Bidirectional sync**: Each round reciprocates (push-pull) for the
///   channels the request digests. A first exchange with a peer announces
///   its channels and teaches holdings both ways, so reciprocation starts
///   from the next exchange.
/// - **Probabilistic, preconditioned guarantee**: peers converge *provided*
///   both created the same channel+stream locally (stream creation does not
///   propagate), each entry fits the delta budget, and digests fit the
///   transport limit. Given those, selection (least-recently-synced with a
///   random tiebreak) drives all pairs to eventual consistency.
///
/// ## Channel Management
///
/// The engine requires a channel map to generate digests. This map is
/// injected via [startListening] and updated via [setChannels]. The map
/// should contain all channels the local node is a member of.
///
/// ## Lifecycle
///
/// Must call [start] to begin gossip rounds and [startListening] to handle
/// incoming messages. Both are independent; typically both are started together.
///
/// Used by: Application facades (Coordinator) to manage data synchronization.
class GossipEngine {
  /// Local node identifier for this instance.
  final NodeId localNode;

  /// Sync's port onto peer state (membership context), for selecting
  /// partners to gossip with and recording contact/anti-entropy telemetry.
  /// Implemented by `MembershipPeerDirectory`, an ACL over `PeerRegistry` —
  /// see `sync/domain/interfaces/peer_directory.dart`.
  final PeerDirectory peerDirectory;

  /// Entry store for reading/writing log entries during sync.
  final EntryRepository entryRepository;

  /// Timer abstraction for scheduling periodic gossip rounds.
  final TimePort timePort;

  /// Message transport for sending/receiving protocol messages.
  final MessagePort messagePort;

  /// Optional callback for reporting synchronization errors.
  ///
  /// When provided, errors that would otherwise be silent are reported
  /// through this callback for observability.
  final ErrorCallback? onError;

  /// Optional callback for when entries are merged from a peer.
  ///
  /// Called after entries are successfully stored in the [EntryRepository].
  /// Used by `Coordinator` to emit [EntriesMerged] events for UI updates.
  final EntriesMergedCallback? onEntriesMerged;

  /// Hybrid logical clock for updating local time on receive.
  ///
  /// When entries are received from peers, the HLC is updated to ensure
  /// subsequent local writes have causally consistent timestamps.
  /// When null, HLC updates are skipped (not recommended for production).
  final HlcClock? _hlcClock;

  /// Repository for persisting local node state (HLC clock).
  final LocalNodeRepository _localNodeRepository;

  /// Optional callback for logging protocol messages.
  ///
  /// When provided, logs message types, sizes, and other protocol details.
  final LogCallback? onLog;

  /// The byte budget for every sync protocol message — digests, delta
  /// pages, and pushes — sized to the 32 KB transport limit.
  ///
  /// [handleDeltaRequest] truncates the delta to a prefix that fits this
  /// budget; the remainder is delivered by subsequent anti-entropy rounds
  /// as the requester's version vector advances. Without a budget, a large
  /// backlog produces one giant message that the transport can never send,
  /// livelocking sync (the 32KB Android Nearby limit is the design target).
  ///
  /// Defaults to [defaultMaxMessageBytes], leaving envelope headroom under
  /// the 32KB transport limit.
  final int maxMessageBytes;

  /// Default value for [maxMessageBytes]: 30KB.
  ///
  /// A named constant rather than a literal repeated at every call site
  /// that needs "the same default the engine would pick anyway" (e.g.
  /// test harnesses building a [GossipEngine] with an explicit
  /// [maxMessageBytes] that should just track the engine's own default) —
  /// so the two can't silently drift apart.
  static const int defaultMaxMessageBytes = 30 * 1024;

  /// What a request may spend announcing channels the peer has not shown;
  /// mirrors `CoordinatorConfig.announceBudgetBytes`.
  static const int defaultAnnounceBudgetBytes = 1024;

  /// Codec for serializing/deserializing this context's (sync's) protocol
  /// messages.
  ///
  /// Injected by the composition root (`Coordinator` wires a
  /// [SyncMessageCodec]; test harnesses do the same) rather than
  /// constructed inline, so the engine depends only on the shared
  /// [MessageCodec] seam, not a concrete codec class.
  /// [MessageCodec.decode] answers null for a frame outside this codec's
  /// family (e.g. a membership Ping/Ack sharing the same transport) — see the
  /// null-check in [_handleIncomingMessage].
  final MessageCodec _codec;

  /// [SyncMessageCodec.encodedEntrySize] isn't part of the shared
  /// [MessageCodec] seam — sizing entries against the transport limit is a
  /// sync-specific concern, not something membership's codec needs. The
  /// gossip engine is a sync-context component, so its injected codec is
  /// always a [SyncMessageCodec] in practice (`Coordinator` and every test
  /// harness wire exactly that); this getter makes that assumption explicit
  /// at its one call site, [_fitDeltaToBudget], instead of scattering casts.
  /// The digest budgeter measures through the shared seam and needs no cast.
  SyncMessageCodec get _syncCodec => _codec as SyncMessageCodec;

  /// Random number generator for peer selection.
  /// Injectable for deterministic testing with seeded Random.
  final Random _random;

  /// Drives the periodic gossip round loop: computes each tick's delay
  /// (armed by `GossipTimingPolicy.armRound`), runs [performGossipRound], and
  /// reports tick vs. scheduling failures separately (see
  /// [GenerationScheduler]'s class doc for the failure policy and the
  /// forking hazard it forecloses). Built in the constructor body — its
  /// `nextDelay`/`tick` callbacks close over instance members that must
  /// already be initialized.
  late final GenerationScheduler _scheduler;

  /// Owns the reactive-push debounce state machine: coalescing a burst of
  /// local writes into one push instead of one per write, and recognizing
  /// a stale debounce across [start]/[stop]/a live round-loop scheduling
  /// failure. See [ReactivePusher]'s class doc for why this split from
  /// [_scheduler] (which owns the round loop's own, separate generation)
  /// rather than sharing one counter. Built in the constructor body, after
  /// [_scheduler], since its `isRunning` callback reads
  /// `_scheduler.isRunning`.
  late final ReactivePusher _pusher;

  /// Subscription to incoming messages (for cleanup on stop).
  StreamSubscription<IncomingMessage>? _messageSubscription;

  /// Channel map for generating digests and handling protocol messages.
  ///
  /// Updated via [setChannels] or [startListening]. Must contain all
  /// channels the local node is a member of.
  Map<ChannelId, ChannelAggregate> _channels = {};

  /// Owns the gossip-round interval policy: static vs. adaptive, the
  /// median-SRTT formula, and the quiescence pacer. See
  /// [GossipTimingPolicy] for why this is a separate object rather than
  /// fields here.
  late final GossipTimingPolicy _timing;

  /// True when anything newsworthy happened since the last round began.
  /// Read-and-cleared by [performGossipRound]; set by [_recordNews]. A
  /// round-scoped read-and-clear flag, not pacing state, so it stays here
  /// rather than moving into [GossipTimingPolicy] with the pacer.
  bool _newsSinceLastRound = true;

  /// News: local append, merge, delta traffic either direction, or a
  /// membership change. Resets the pacer and marks the round non-quiet, then
  /// wakes the round loop so a wait armed before the news doesn't have to be
  /// slept out — see [GenerationScheduler.wake] for which waits that
  /// actually cuts short. The only place this engine wakes the loop: the
  /// probe loop belongs to a different scheduler entirely (untouched here).
  void _recordNews() {
    _newsSinceLastRound = true;
    _timing.news();
    _scheduler.wake();
  }

  /// Every pull of ours awaiting an answer, with what judges an arriving
  /// response: how each peer names the request it answers, and the
  /// round-trip evidence behind the staleness deadline. One immutable value
  /// in one field, replaced whole by each transition — see
  /// [OutstandingPullTracker] for the planner's gate, the RFC-6298
  /// deadline, and why correlation is by identity rather than content.
  ///
  /// Never read and written across an `await`: the incoming-message
  /// listener does not await its handlers, so two responses for one stream
  /// interleave at every suspension point, and a transition split around
  /// one would write back a value decided before the other's.
  OutstandingPulls _pulls = OutstandingPulls.initial;

  /// Stalled author ranges per peer — shapes outgoing pull requests so a
  /// range a peer already failed to supply is not re-requested at full
  /// cadence. See the stalled-range suppression spec for the lifecycle
  /// (suppress → probe on doubling backoff → evict once coverage moves).
  late final StalledRangeRegistry _stalledRanges;

  /// Owns the delta-merge pipeline: filtering a [DeltaResponse] to its
  /// per-author contiguous prefix, applying it, advancing the HLC, and
  /// shaping the continuation a page is owed. See [DeltaMerger] for why
  /// it's notified of this engine's batch-count/news bookkeeping and asks
  /// it to issue that continuation via injected callbacks rather than
  /// through its return value after [handleDeltaResponse] awaits it — both
  /// must happen at a specific point inside the per-stream serialized merge
  /// body.
  late final DeltaMerger _merger;

  /// Monotonic count of delta batches that merged at least one new entry.
  /// Exposed via [mergedBatchCount] as a coarse "recent sync activity"
  /// signal for applications.
  int _mergedBatchCount = 0;

  static const Duration _metricsWindow = Duration(seconds: 10);

  /// Owns byte-budgeted digest windowing: when a request or response does
  /// not fit [maxMessageBytes], each of its three lists (request digests,
  /// response digests, announcements) is cut to a per-peer
  /// least-recently-sent window, so no message is oversized and every item
  /// is covered across successive rounds. Announcements get their own
  /// budget after the digests, and sizes are measured through the codec
  /// seam. See [DigestBudgeter].
  late final DigestBudgeter _digestBudgeter;

  /// What each peer has shown it holds: every channel it has named, in a
  /// request or a response. A request digests only these and announces the
  /// rest; forgotten with the peer, and on stop.
  PeerHoldings _holdings = PeerHoldings.initial;

  /// Per-peer congestion threshold for backpressure.
  ///
  /// Peers with more than this many pending messages are excluded from
  /// gossip peer selection. The round is only skipped entirely when ALL
  /// reachable peers exceed this threshold.
  static const int _perPeerCongestionThreshold = 3;

  GossipEngine({
    required MessageCodec codec,
    required this.localNode,
    required this.peerDirectory,
    required this.entryRepository,
    required ChannelRepository channelRepository,
    required StreamLocks locks,
    required this.timePort,
    required this.messagePort,
    this.onError,
    this.onEntriesMerged,
    this.onLog,
    HlcClock? hlcClock,
    required LocalNodeRepository localNodeRepository,
    Random? random,
    Duration? gossipInterval,
    bool adaptiveTimingEnabled = false,
    this.maxMessageBytes = defaultMaxMessageBytes,
    int announceBudgetBytes = defaultAnnounceBudgetBytes,
    StalledRangeRegistry? stalledRanges,
  }) : _codec = codec,
       _hlcClock = hlcClock,
       _localNodeRepository = localNodeRepository,
       _random = random ?? Random() {
    _stalledRanges = stalledRanges ?? StalledRangeRegistry();
    // Built here, after `_hlcClock`/`_localNodeRepository` are assigned by
    // the initializer list — grouped with this constructor's other
    // extracted collaborators ([_timing], [_digestBudgeter]) for one
    // discoverable construction site rather than splitting them across the
    // initializer list and the body.
    _merger = DeltaMerger(
      entryRepository: entryRepository,
      channelRepository: channelRepository,
      locks: locks,
      hlcClock: _hlcClock,
      localNodeRepository: _localNodeRepository,
      onEntriesMerged: onEntriesMerged,
      onError: onError,
      onLog: onLog,
      // Must fire before `onEntriesMerged` is awaited — see [DeltaMerger]'s
      // doc for why the ordering matters.
      onNewEntriesMerged: () {
        _mergedBatchCount++;
        _recordNews();
      },
      // Issues the continuation from inside the merger's chained merge
      // body, before it is returned — see [DeltaMerger]'s doc for why this
      // must happen synchronously there rather than after [merge] returns.
      // A continuation is owed rather than planned, so it passes no gate:
      // the peer is mid-answer, and the rest of its page is asked for once.
      onContinuationIssued:
          (
            peer,
            channelId,
            streamId,
            since, {
            required wanted,
            required carrying,
          }) {
            final issued = OutstandingPullTracker.issue(
              _pulls,
              peer: peer,
              channel: channelId,
              stream: streamId,
              since: since,
              wanted: wanted,
              nowMs: timePort.nowMs,
              carrying: carrying,
            );
            _pulls = issued.state;
            return issued.request;
          },
      stalledRanges: _stalledRanges,
      timePort: timePort,
    );
    // Built here rather than the initializer list, mirroring
    // FailureDetector's ProbeTimingPolicy construction: keeps every
    // extracted timing-policy collaborator constructed at the same site
    // across the two engines rather than one in the initializer list and
    // one in the body.
    _timing = GossipTimingPolicy(
      peerDirectory: peerDirectory,
      staticInterval: gossipInterval,
      adaptiveEnabled: adaptiveTimingEnabled,
    );
    // Built here, after `_codec` is assigned by the initializer list above;
    // same body-construction rationale as `_timing` above.
    _digestBudgeter = DigestBudgeter(
      codec: _codec,
      localNode: localNode,
      maxMessageBytes: maxMessageBytes,
      announceBudgetBytes: announceBudgetBytes,
    );
    _scheduler = GenerationScheduler(
      timePort: timePort,
      // The policy arms each round: it records the interval the wait is
      // drawn from, so the round's recency window matches the wait it
      // actually slept, and jitters it so loops across nodes don't
      // phase-lock into correlated request/response bursts.
      nextDelay: () => _timing.armRound(_random),
      tick: performGossipRound,
      onTickError: (error, stackTrace) => _emitError(
        PeerSyncError(
          localNode,
          SyncErrorType.protocolError,
          'Gossip round failed: $error',
          occurredAt: DateTime.now(),
          cause: error,
        ),
      ),
      onSchedulingError: (error, stackTrace) {
        // A dead round loop invalidates any reactive-push debounce still
        // in flight too — see [ReactivePusher.onRoundLoopDead]'s doc for
        // why. But GenerationScheduler calls this callback for a STALE
        // failure too (a delay from an old, already-superseded run
        // erroring out late) — its own internal stop is staleness-gated,
        // this callback is not. Gating on isRunning tells the two apart:
        // by the time this callback runs, isRunning reads false exactly
        // when the failure was live (the scheduler's conditional stop
        // runs synchronously first) — a stale failure alongside a
        // currently-live loop leaves isRunning true, so we must NOT
        // invalidate, or we'd kill the live loop's own in-flight debounce
        // and wedge reactive push permanently (only a real stop resets
        // it). A stale failure while already stopped still reaches here,
        // which is harmless: the pusher is already invalidated and stale
        // regardless.
        if (!_scheduler.isRunning) {
          _pusher.onRoundLoopDead();
        }
        _emitError(
          PeerSyncError(
            localNode,
            SyncErrorType.protocolError,
            'Gossip round scheduling failed: $error',
            occurredAt: DateTime.now(),
            cause: error,
          ),
        );
      },
    );
    _pusher = ReactivePusher(
      timePort: timePort,
      isRunning: () => _scheduler.isRunning,
      flush: _flushPendingPushes,
      onSchedulingFailure: (error, stackTrace) {
        _emitError(
          PeerSyncError(
            localNode,
            SyncErrorType.protocolError,
            'Reactive push scheduling failed: $error',
            occurredAt: DateTime.now(),
            cause: error,
          ),
        );
        _log(
          LogLevel.error,
          'Reactive push scheduling failed: $error',
          error,
          stackTrace,
        );
      },
    );
  }

  /// Emits an error through the callback if one is registered.
  void _emitError(SyncError error) {
    onError?.call(error);
  }

  /// Logs a message if logging is enabled.
  void _log(
    LogLevel level,
    String message, [
    Object? error,
    StackTrace? stack,
  ]) {
    onLog?.call(level, message, error, stack);
  }

  /// Whether gossip rounds are currently active.
  bool get isRunning => _scheduler.isRunning;

  /// Effective gossip round interval. Delegates to [_timing] — see
  /// [GossipTimingPolicy.effectiveInterval] for the interval policy.
  Duration get effectiveGossipInterval => _timing.effectiveInterval;

  /// Total messages pending send across all peers, as reported by
  /// [messagePort]. Exposed here so observability callers (the coordinator
  /// facade) never reach through this engine into its own port.
  int get transportBacklog => messagePort.totalPendingSendCount;

  /// How long a pull is honoured before it is considered stale and the
  /// stream may be pulled again — see
  /// [OutstandingPullTracker.effectiveTimeout] for the adaptive RFC-6298
  /// formula, its clamping, and the cold-start default.
  Duration get effectivePendingRequestTimeout =>
      OutstandingPullTracker.effectiveTimeout(_pulls);

  /// Number of delta requests currently in flight (pulls we are awaiting a
  /// response for). A coarse "am I mid-sync?" signal for applications:
  /// non-zero means we are actively pulling data from a peer. See
  /// [OutstandingPullTracker.outstandingCount] for why a request past the
  /// deadline is not counted.
  int get outstandingPullCount =>
      OutstandingPullTracker.outstandingCount(_pulls, nowMs: timePort.nowMs);

  /// Monotonic count of delta batches that merged at least one new entry
  /// since construction. Poll it to detect recent sync activity: a value
  /// that stops advancing (together with [outstandingPullCount] == 0)
  /// indicates the node has gone quiescent / caught up.
  int get mergedBatchCount => _mergedBatchCount;

  /// Starts periodic gossip rounds.
  ///
  /// Schedules [performGossipRound] to run at adaptive intervals based on
  /// measured RTT. The interval adjusts as RTT samples are collected.
  /// Safe to call multiple times (subsequent calls are no-ops).
  ///
  /// Note: This does NOT start message listening. Call [startListening]
  /// separately to handle incoming gossip messages.
  void start() {
    if (_scheduler.isRunning) return;
    // A restart is news — never resume mid-backoff into a stale world.
    _newsSinceLastRound = true;
    _timing.news();
    _pusher.invalidate();
    _scheduler.start();
  }

  /// Stops periodic gossip rounds.
  ///
  /// Cancels the timer but does NOT stop message listening. Call
  /// [stopListening] separately if needed.
  void stop() {
    if (!_scheduler.isRunning) return;
    _scheduler.stop();
    // Drop any buffered reactive push — the periodic anti-entropy loop is
    // also stopping, and a stale delay callback checks the generation.
    _pusher.invalidateAndClear();
    // Drop the pulls in flight: while stopped we don't ingest responses, so
    // a resumed engine should be free to re-request immediately rather than
    // waiting out the deadline.
    _pulls = OutstandingPullTracker.clearAll(_pulls);
    // A restart is a fresh diagnosis window for persistent gaps.
    _merger.clearReportedGaps();
    // ... and for stalled ranges.
    _stalledRanges.clearAll();
    // A restart re-learns what peers hold and restarts the announcement
    // rotation, so a resumed engine does not carry a stale picture.
    _holdings = PeerHoldings.initial;
    _digestBudgeter.reset();
  }

  /// Reactive dissemination (rumor mongering): notify the engine of a local
  /// write so it pushes the new entry to reachable peers immediately —
  /// debounced to coalesce bursts — instead of waiting for the next periodic
  /// anti-entropy round. The periodic round remains the completeness safety
  /// net that catches anything a push missed.
  ///
  /// No-op when the engine is not running: a paused/listen-only engine
  /// disseminates nothing (consistent with push-pull reciprocation).
  ///
  /// Safe against out-of-order delivery: the push is applied by the receiver
  /// through the same per-author contiguity guard as any delta, so a peer
  /// that isn't caught up simply drops it and relies on anti-entropy.
  void notifyLocalWrite(
    ChannelId channelId,
    StreamId streamId,
    LogEntry entry,
  ) {
    if (!_scheduler.isRunning) return;
    _recordNews();
    _pusher.notifyWrite(channelId, streamId, entry);
  }

  /// A channel this node just created is something new to tell peers about,
  /// so it resets the pace and wakes a sleeping round.
  ///
  /// The caller refreshes the engine's channel map ([setChannels]) first, so
  /// the woken round digests the new channel. [setChannels] itself is a
  /// snapshot refresh and is not news. No-op when the engine is not running.
  void notifyChannelCreated(ChannelId channelId) {
    if (!_scheduler.isRunning) return;
    _recordNews();
  }

  /// Pushes buffered local writes ([batches], snapshotted and handed off by
  /// [_pusher]) to all reachable peers as unsolicited DeltaResponses.
  /// Oversized bursts (rare — the debounce window is short) fall back to
  /// paginated anti-entropy rather than a doomed oversized send.
  Future<void> _flushPendingPushes(
    Map<(ChannelId, StreamId), List<LogEntry>> batches,
  ) async {
    if (batches.isEmpty) return;

    final partners = peerDirectory.reachablePartners();
    if (partners.isEmpty) {
      _log(
        LogLevel.trace,
        'Reactive push flush found no reachable partners for '
        '${batches.length} drained batch(es); entries remain in the '
        'repository and anti-entropy will re-deliver them',
      );
      return;
    }

    for (final batch in batches.entries) {
      final (channelId, streamId) = batch.key;
      final push = DeltaResponse(
        sender: localNode,
        channelId: channelId,
        streamId: streamId,
        entries: batch.value,
      );
      final encodedLength = _codec.encode(push).length;
      if (encodedLength > maxMessageBytes) {
        _log(
          LogLevel.trace,
          'Reactive push for channel=${channelId.value} '
          'stream=${streamId.value} skipped: encoded size '
          '${encodedLength}B exceeds maxMessageBytes=$maxMessageBytes',
        );
        continue;
      }
      for (final partner in partners) {
        await _sendMessage(partner.nodeId, push);
      }
    }
  }

  /// Starts listening to incoming gossip protocol messages.
  ///
  /// Subscribes to [MessagePort.incoming] and processes all anti-entropy
  /// messages (DigestRequest/Response, DeltaRequest/Response).
  ///
  /// The [channels] map is stored and used for digest generation and
  /// message handling. Update this map via [setChannels] when channel
  /// membership changes.
  ///
  /// Note: This does NOT start gossip rounds. Call [start] separately to
  /// begin periodic digest exchange.
  void startListening(Map<ChannelId, ChannelAggregate> channels) {
    _channels = channels;
    _messageSubscription?.cancel();
    _messageSubscription = messagePort.incoming.listen(
      _handleIncomingMessage,
      // Without onError, one transport stream error becomes an uncaught
      // zone error and permanently cancels gossip message handling.
      onError: (Object error, StackTrace stackTrace) {
        _emitError(
          PeerSyncError(
            localNode,
            SyncErrorType.protocolError,
            'Transport stream error: $error',
            occurredAt: DateTime.now(),
            cause: error,
          ),
        );
      },
    );
  }

  /// Stops listening to incoming messages.
  ///
  /// Cancels the message subscription. Does not affect channel map.
  void stopListening() {
    _messageSubscription?.cancel();
    _messageSubscription = null;
  }

  /// Updates the channel map used for digest generation.
  ///
  /// Call this when channel membership changes (new channels created,
  /// streams added, etc.) to ensure digests reflect current state.
  ///
  /// The channel map should contain all channels the local node is a
  /// member of.
  void setChannels(Map<ChannelId, ChannelAggregate> channels) {
    _channels = channels;
  }

  /// Performs a single gossip round (see [effectiveGossipInterval] for cadence).
  ///
  /// Implements Step 1 of the anti-entropy protocol:
  /// 1. Get reachable peers and filter out congested ones (per-peer
  ///    backpressure) and ones we already exchanged with inside the
  ///    recency window (see `GossipTimingPolicy.recencyWindow`; time-based —
  ///    see [SyncPartner.lastAntiEntropyMs])
  /// 2. Select the least-recently-gossiped uncongested candidate (bounded
  ///    coverage; random tiebreak) and mark it gossiped
  /// 3. Digest the channels the peer has shown it holds (via
  ///    [generateDigest]) and announce the rest under the announce budget
  /// 4. Send [DigestRequest] to peer
  ///
  /// The peer will respond with their digests ([DigestResponse]), triggering
  /// Step 3 delta request generation. The responder side of an exchange is
  /// recorded too (see the [DigestRequest] branch of
  /// [_handleIncomingMessage]), so a reciprocated exchange counts as
  /// coverage for both sides.
  ///
  /// Returns immediately if no reachable peers exist, or if every reachable
  /// peer is either congested or too fresh to re-gossip with yet.
  Future<void> performGossipRound() async {
    if (_newsSinceLastRound) {
      _newsSinceLastRound = false;
    } else {
      _timing.quietRound();
    }

    final reachable = peerDirectory.reachablePartners();
    if (reachable.isEmpty) return;

    final window = _timing.recencyWindow.inMilliseconds;
    final nowMs = timePort.nowMs;
    final candidates = _staleUncongestedCandidates(reachable, window, nowMs);

    if (candidates.isEmpty) {
      _log(
        LogLevel.debug,
        'Skipping gossip round: no stale, uncongested peers',
      );
      return;
    }

    final partner = _selectGossipPartner(candidates);
    // Record that we're gossiping with this peer now, so the next rounds
    // prefer peers we haven't synced with recently (bounded coverage).
    peerDirectory.recordAntiEntropy(partner.nodeId, timePort.nowMs);
    await _sendMessage(
      partner.nodeId,
      await _buildDigestRequest(partner.nodeId),
    );
  }

  /// Filters [reachable] down to peers that are both uncongested
  /// (per-peer backpressure) and not exchanged with inside the recency
  /// [window], as of [nowMs].
  List<SyncPartner> _staleUncongestedCandidates(
    List<SyncPartner> reachable,
    int window,
    int nowMs,
  ) {
    return reachable
        .where(
          (p) =>
              messagePort.pendingSendCount(p.nodeId) <=
                  _perPeerCongestionThreshold &&
              // Recency suppression (time-based — deliberately NOT
              // cached-VV state): skip peers we exchanged with inside
              // the window. Worst case of a wrong skip is one round of
              // delay.
              (p.lastAntiEntropyMs == null ||
                  nowMs - p.lastAntiEntropyMs! >= window),
        )
        .toList();
  }

  /// Selects the gossip partner from [candidates], preferring the
  /// least-recently-gossiped peer (a peer we have never gossiped with —
  /// null timestamp — counts as the most stale), with a random tiebreak
  /// among equally-stale peers.
  ///
  /// This bounds gossip coverage to ~(n-1) rounds instead of pure-random
  /// selection's geometric distribution (the same win round-robin probe
  /// ordering gives failure detection), while the tiebreak keeps selection decorrelated
  /// across nodes — each node holds its own per-peer anti-entropy
  /// timestamps.
  SyncPartner _selectGossipPartner(List<SyncPartner> candidates) {
    // Never-gossiped (null) sorts before any real timestamp: -1 < 0 <= nowMs.
    int staleKey(SyncPartner p) => p.lastAntiEntropyMs ?? -1;

    var minKey = staleKey(candidates.first);
    for (final p in candidates.skip(1)) {
      final k = staleKey(p);
      if (k < minKey) minKey = k;
    }
    final stalest = candidates.where((p) => staleKey(p) == minKey).toList();
    return stalest[_random.nextInt(stalest.length)];
  }

  /// Builds the [DigestRequest] for [peer]: digests for the channels it has
  /// shown it holds, announcements for the rest.
  ///
  /// Scoping and fitting are [DigestScoping]'s and [_digestBudgeter]'s; this
  /// method gathers the input and surfaces what the budgeter could not send,
  /// since a drop nobody sees would never be fixed.
  Future<DigestRequest> _buildDigestRequest(NodeId peer) async {
    final all = <ChannelDigest>[];
    for (final channel in _channels.values) {
      all.add(await generateDigest(channel));
    }

    final fitted = _digestBudgeter.fitRequest(
      DigestScoping.scope(all, _holdings.of(peer)),
      peer,
    );
    for (final o in fitted.oversized) {
      _emitError(_oversizedDigestError(o));
    }
    for (final id in fitted.unannounceable) {
      _log(
        LogLevel.warning,
        'cannot announce ${id.value}: its name alone exceeds '
        'announceBudgetBytes=${_digestBudgeter.announceBudgetBytes}',
      );
    }
    return DigestRequest(
      sender: localNode,
      digests: fitted.digests,
      announced: fitted.announced,
    );
  }

  /// Renders an [OversizedDigest] diagnostic (a stream whose digest alone
  /// exceeds [maxMessageBytes]) into the [ChannelSyncError] surfaced via
  /// [ErrorCallback]. Kept on the engine (not [_digestBudgeter]) because the
  /// budgeter doesn't know about the engine's error types.
  ChannelSyncError _oversizedDigestError(OversizedDigest o) => ChannelSyncError(
    o.channel,
    SyncErrorType.protocolError,
    'Digest for ${o.channel}/${o.streamId} is ~${o.cost} '
    'bytes and cannot fit maxMessageBytes=$maxMessageBytes; '
    'that stream has too many authors to sync (consider compaction '
    'or sharding the channel)',
    occurredAt: DateTime.now(),
  );

  /// Immediately starts anti-entropy with [peerId] by sending it a
  /// DigestRequest, rather than waiting for the random periodic round to
  /// select it. The gossip analogue of `FailureDetector.probeNewPeer`:
  /// called when a peer connects/reconnects so a fresh join or a healed
  /// partition reconciles right away. Push-pull reciprocation covers the
  /// channels the request digests; a first exchange only announces and
  /// teaches holdings, so reciprocation starts from the next one. No-op when
  /// not running.
  Future<void> syncWithPeer(NodeId peerId) async {
    if (!_scheduler.isRunning) return;
    _recordNews();
    try {
      await _sendMessage(peerId, await _buildDigestRequest(peerId));
    } catch (e, st) {
      _emitError(
        PeerSyncError(
          peerId,
          SyncErrorType.protocolError,
          'Initial sync with $peerId failed: $e',
          occurredAt: DateTime.now(),
          cause: e,
        ),
      );
      _log(LogLevel.error, 'Initial sync with $peerId failed: $e', e, st);
    }
  }

  /// Handles incoming gossip protocol messages.
  ///
  /// Decodes message and dispatches to appropriate handler:
  /// - [DigestRequest] → Generate our digests, send [DigestResponse] (Step 2)
  /// - [DigestResponse] → Compare digests, send [DeltaRequest] for missing entries (Step 3)
  /// - [DeltaRequest] → Compute delta, send [DeltaResponse] with entries (Step 4)
  /// - [DeltaResponse] → Merge received entries into [EntryRepository]
  ///
  /// Malformed messages are dropped non-fatally and reported via
  /// [ErrorCallback] (DoS containment) rather than allowed to crash the
  /// message-handling loop.
  Future<void> _handleIncomingMessage(IncomingMessage message) async {
    // Record metrics before processing (even if decode fails)
    final nowMs = timePort.nowMs;
    peerDirectory.recordMessageReceived(
      message.sender,
      message.bytes.length,
      nowMs,
      _metricsWindow.inMilliseconds,
    );

    // Receiving gossip from a peer is unambiguous proof of life. Feed it
    // into liveness so an actively-syncing peer is never suspected or
    // evicted from the gossip set just because its (lower-frequency) pings
    // were starved behind gossip traffic on a slow transport. No-op for
    // unknown/removed peers.
    peerDirectory.recordContact(message.sender, nowMs);

    final ProtocolMessage? protocolMessage;
    try {
      protocolMessage = _codec.decode(message.bytes);
    } catch (e, st) {
      // Emit error for observability (intentionally non-fatal for DoS
      // prevention): a malformed frame is dropped, not allowed to crash
      // the message-handling loop.
      _emitError(
        PeerSyncError(
          message.sender,
          SyncErrorType.messageCorrupted,
          'Malformed gossip message from ${message.sender}: $e',
          occurredAt: DateTime.now(),
          cause: e,
        ),
      );
      _log(
        LogLevel.error,
        'Malformed gossip message from ${message.sender}: $e',
        e,
        st,
      );
      return;
    }
    // Foreign-family frame (e.g. a membership Ping/Ack sharing
    // the same transport) — not ours to handle. Routine traffic, not an
    // error.
    if (protocolMessage == null) return;

    try {
      if (protocolMessage is DigestRequest) {
        await _onDigestRequest(protocolMessage, message.sender, nowMs);
      } else if (protocolMessage is DigestResponse) {
        await _onDigestResponse(protocolMessage, message.sender);
      } else if (protocolMessage is DeltaRequest) {
        await _onDeltaRequest(protocolMessage, message.sender);
      } else if (protocolMessage is DeltaResponse) {
        await _onDeltaResponse(protocolMessage, message.sender);
      }
    } catch (e, st) {
      // A handler failure is distinct from a decode failure: the message
      // was well-formed, so this is a protocol/application-level fault
      // (e.g. a downstream callback throwing) rather than corrupted bytes.
      _emitError(
        PeerSyncError(
          message.sender,
          SyncErrorType.protocolError,
          'Failed handling ${protocolMessage.runtimeType} from '
          '${message.sender}: $e',
          occurredAt: DateTime.now(),
          cause: e,
        ),
      );
      _log(
        LogLevel.error,
        'Failed handling ${protocolMessage.runtimeType} from '
        '${message.sender}: $e',
        e,
        st,
      );
    }
  }

  /// Handles an inbound [DigestRequest] (Step 2 initiator side): answers it
  /// with our own digests and, for channels we share, reciprocates by
  /// pulling anything the peer advertised that we lack.
  Future<void> _onDigestRequest(
    DigestRequest request,
    NodeId sender,
    int nowMs,
  ) async {
    _log(
      LogLevel.trace,
      'RECV DigestRequest from ${_shortId(sender.value)}: '
      '${request.digests.length} channels + ${request.announced.length} announced',
    );
    // A reciprocated exchange is coverage for BOTH sides: record it
    // so our own selector/suppression see this peer as fresh.
    peerDirectory.recordAntiEntropy(sender, nowMs);
    final response = await handleDigestRequest(request);
    await _sendMessage(sender, response);
    // Push-pull: the request already carries the initiator's version
    // vectors, so reciprocate by pulling anything they advertised that
    // we lack — making each exchange bidirectional instead of pulling
    // only toward the initiator. Reciprocation is *active* sync, so
    // gate it on running: a paused/listen-only engine still answers
    // digests (serves data) but must not initiate new pulls.
    if (_scheduler.isRunning) {
      // Only the digested channels we hold reciprocate: an announcement
      // carries no version vectors, so it pulls nothing, and a channel we
      // do not hold was already dropped at debug by [handleDigestRequest].
      final held = [
        for (final d in request.digests)
          if (_channels.containsKey(d.channelId)) d,
      ];
      await _sendDeltaRequests(
        sender,
        await _computeDeltaRequests(sender, held),
      );
    }
  }

  /// Handles an inbound [DigestResponse] (Step 3): pulls anything it shows
  /// us missing.
  Future<void> _onDigestResponse(DigestResponse response, NodeId sender) async {
    _log(
      LogLevel.trace,
      'RECV DigestResponse from ${_shortId(sender.value)}: '
      '${response.digests.length} channels',
    );
    // Pulling is active sync — a paused/listen-only engine serves but does
    // not pull; its names still teach holdings.
    if (!_scheduler.isRunning) {
      _learnHoldings(response.sender, response.namedChannels);
      return;
    }
    await _sendDeltaRequests(sender, await handleDigestResponse(response));
  }

  /// Handles an inbound [DeltaRequest] (Step 4): serves the entries the
  /// peer is missing.
  Future<void> _onDeltaRequest(DeltaRequest request, NodeId sender) async {
    _log(
      LogLevel.debug,
      'RECV DeltaRequest from ${_shortId(sender.value)}: '
      'channel=${_shortId(request.channelId.value)} '
      'stream=${request.streamId.value}',
    );
    // An inbound DeltaRequest means the peer is actively pulling from
    // us — news regardless of whether we can serve anything back.
    _recordNews();
    final response = await handleDeltaRequest(request);
    await _sendMessage(sender, response);
  }

  /// Handles an inbound [DeltaResponse]: merges the entries and, if the
  /// peer signaled more remain, immediately drains the rest of a truncated
  /// backlog.
  Future<void> _onDeltaResponse(DeltaResponse response, NodeId sender) async {
    final level = response.entries.isEmpty ? LogLevel.trace : LogLevel.debug;
    _log(
      level,
      'RECV DeltaResponse from ${_shortId(sender.value)}: '
      'channel=${_shortId(response.channelId.value)} '
      'stream=${response.streamId.value} '
      'entries=${response.entries.length}',
    );
    // Ingesting new data is active sync — a paused/listen-only engine
    // drops incoming deltas (including unsolicited reactive pushes) and
    // relies on anti-entropy to re-fetch them after resume.
    if (_scheduler.isRunning) {
      final continuation = await handleDeltaResponse(response);
      if (continuation != null) {
        // Drain the rest of a truncated backlog immediately.
        await _sendDeltaRequests(sender, [continuation]);
      }
    }
  }

  /// Encodes and sends a single protocol message to a peer.
  ///
  /// Returns true on success. Send failures are emitted via [ErrorCallback]
  /// and reported as false so callers can roll back optimistic state
  /// (e.g. taking back a pull the peer never received).
  Future<bool> _sendMessage(NodeId recipient, ProtocolMessage message) async {
    final bytes = _codec.encode(message);
    _logOutgoingMessage(recipient, message, bytes.length);
    try {
      await messagePort.send(recipient, bytes);
      peerDirectory.recordMessageSent(recipient, bytes.length);
      return true;
    } catch (e, st) {
      _emitError(
        PeerSyncError(
          recipient,
          SyncErrorType.peerUnreachable,
          'Failed to send ${message.runtimeType} to $recipient: $e',
          occurredAt: DateTime.now(),
          cause: e,
        ),
      );
      _log(
        LogLevel.error,
        'Failed to send ${message.runtimeType} to $recipient: $e',
        e,
        st,
      );
      return false;
    }
  }

  /// Logs details about an outgoing protocol message.
  void _logOutgoingMessage(
    NodeId recipient,
    ProtocolMessage message,
    int size,
  ) {
    final recipientShort = _shortId(recipient.value);
    switch (message) {
      case DigestRequest(:final digests, :final announced):
        _log(
          LogLevel.trace,
          'SEND DigestRequest to $recipientShort: ${digests.length} channels '
          '+ ${announced.length} announced ($size bytes)',
        );
      case DigestResponse(:final digests):
        _log(
          LogLevel.trace,
          'SEND DigestResponse to $recipientShort: ${digests.length} channels ($size bytes)',
        );
      case DeltaRequest(:final channelId, :final streamId):
        _log(
          LogLevel.debug,
          'SEND DeltaRequest to $recipientShort: '
          'channel=${_shortId(channelId.value)} stream=${streamId.value} ($size bytes)',
        );
      case DeltaResponse(:final channelId, :final streamId, :final entries):
        final level = entries.isEmpty ? LogLevel.trace : LogLevel.debug;
        _log(
          level,
          'SEND DeltaResponse to $recipientShort: '
          'channel=${_shortId(channelId.value)} stream=${streamId.value} '
          'entries=${entries.length} ($size bytes)',
        );
      default:
        _log(
          LogLevel.trace,
          'SEND ${message.runtimeType} to $recipientShort ($size bytes)',
        );
    }
  }

  /// Shortens an ID for logging (first 8 chars).
  String _shortId(String id) {
    return id.length > 8 ? id.substring(0, 8) : id;
  }

  /// Generates a digest (version vector summary) for a channel.
  ///
  /// Creates a compact representation of sync state by computing version
  /// vectors for each stream. The digest typically occupies 10-100 bytes
  /// compared to megabytes for full entry sets, enabling efficient anti-entropy.
  ///
  /// Used in: [performGossipRound] (Step 1) and [handleDigestRequest] (Step 2).
  ///
  /// Exposed as public for testing.
  Future<ChannelDigest> generateDigest(ChannelAggregate channel) async {
    final streamDigests = <StreamDigest>[];
    for (final streamId in channel.streamIds) {
      final version = await _computeVersionVector(channel.id, streamId);
      streamDigests.add(StreamDigest(streamId: streamId, version: version));
    }

    return ChannelDigest(channelId: channel.id, streams: streamDigests);
  }

  /// Gets version vector for a stream from the entry store.
  Future<VersionVector> _computeVersionVector(
    ChannelId channelId,
    StreamId streamId,
  ) {
    return entryRepository.getVersionVector(channelId, streamId);
  }

  /// Computes delta (missing entries) that peer needs based on their version.
  ///
  /// Queries [EntryRepository] for entries where:
  /// - entry.author not in peerVersion, OR
  /// - `entry.sequence > peerVersion[entry.author]`
  ///
  /// This identifies entries the peer is missing relative to our state.
  ///
  /// Used in: [handleDeltaRequest] (Step 4).
  ///
  /// Exposed as public for testing.
  Future<List<LogEntry>> computeDelta(
    ChannelId channelId,
    StreamId streamId,
    VersionVector peerVersion,
  ) {
    return entryRepository.entriesSince(channelId, streamId, peerVersion);
  }

  /// Handles digest request from a peer (Step 2).
  ///
  /// Every channel the request names, digested or announced, teaches us what
  /// the sender holds. We answer an announced channel we hold with our whole
  /// digest, and a digested one scoped to the streams named and
  /// dominance-filtered, both by [DigestAnswering] and fitted to the budget;
  /// a named channel we do not hold is dropped at debug.
  ///
  /// Exposed as public for testing. Called by [_handleIncomingMessage].
  Future<DigestResponse> handleDigestRequest(DigestRequest request) async {
    _learnHoldings(request.sender, request.namedChannels);
    final held = _heldAmong(request.sender, request.namedChannels);
    final ours = <ChannelDigest>[];
    for (final channel in held) {
      ours.add(await generateDigest(channel));
    }

    final fitted = _digestBudgeter.fitResponse(
      DigestAnswering.answer(request, ours),
      request.sender,
    );
    for (final o in fitted.oversized) {
      _emitError(_oversizedDigestError(o));
    }
    return DigestResponse(sender: localNode, digests: fitted.digests);
  }

  /// The channels among [named] we hold, in named order. Each we do not is
  /// dropped here at debug: routine under partial channel overlap, never an
  /// error.
  List<ChannelAggregate> _heldAmong(NodeId peer, Iterable<ChannelId> named) {
    final held = <ChannelAggregate>[];
    for (final id in named) {
      final channel = _channels[id];
      if (channel == null) {
        _log(
          LogLevel.debug,
          'dropping ${id.value} named by ${_shortId(peer.value)}: '
          'not a channel of ours',
        );
      } else {
        held.add(channel);
      }
    }
    return held;
  }

  /// Records that [sender] holds the [named] channels.
  void _learnHoldings(NodeId sender, Iterable<ChannelId> named) {
    _holdings = _holdings.learn(sender, named);
  }

  /// Handles digest response from a peer (Step 3).
  ///
  /// Compares peer's version vectors with ours to identify entries we're
  /// missing, and issues a [PullRequest] only for streams where the peer is
  /// ahead on some author. The caller puts them on the wire
  /// ([_sendDeltaRequests]); they are in flight from here. Its names teach
  /// holdings first. Whether the engine is running is the caller's gate.
  ///
  /// Exposed as public for testing. Called by [_handleIncomingMessage].
  Future<List<PullRequest>> handleDigestResponse(
    DigestResponse response,
  ) async {
    _learnHoldings(response.sender, response.namedChannels);
    final held = _heldAmong(response.sender, response.namedChannels);
    final heldIds = {for (final c in held) c.id};
    return _computeDeltaRequests(response.sender, [
      for (final d in response.digests)
        if (heldIds.contains(d.channelId)) d,
    ]);
  }

  /// Puts the given [requests] on the wire to [recipient], each naming
  /// itself so the answer can name it back, and taking back by its own
  /// identity any the transport refused — a peer can never answer a request
  /// it did not receive, and holding it would block re-requesting that
  /// stream for the full deadline.
  ///
  /// The one place a pull of ours becomes a frame: everything upstream
  /// decides *what* to ask, and does so by issuing a [PullRequest].
  Future<void> _sendDeltaRequests(
    NodeId recipient,
    List<PullRequest> requests,
  ) async {
    // Initiating a pull is news: we're actively chasing entries we're
    // missing, so the round is not quiet.
    if (requests.isNotEmpty) _recordNews();
    for (final request in requests) {
      final sent = await _sendMessage(
        recipient,
        DeltaRequest(
          sender: localNode,
          channelId: request.channelId,
          streamId: request.streamId,
          since: request.since,
          requestId: request.id,
        ),
      );
      if (sent) {
        // A transmitted request IS the probe for any stalled range whose
        // window it left unshaped: re-arm at doubled backoff now, so a
        // lost or empty response cannot leave the suppression disarmed.
        // Deliberately after the send — a request that never left the
        // node must not consume the probe window.
        _stalledRanges.markProbed(
          recipient,
          request.channelId,
          request.streamId,
          timePort.nowMs,
        );
      } else {
        _pulls = OutstandingPullTracker.release(_pulls, request.id);
      }
    }
  }

  /// Compares a peer's advertised [peerDigests] against our own state and
  /// issues the pulls needed to fetch entries we are missing.
  ///
  /// Shared by both directions of anti-entropy: the DigestResponse path
  /// (we initiated; pull from the responder) and the DigestRequest path
  /// (they initiated; reciprocate using the digests they already sent us,
  /// i.e. push-pull). Streams with a pull already in flight are skipped.
  Future<List<PullRequest>> _computeDeltaRequests(
    NodeId peer,
    List<ChannelDigest> peerDigests,
  ) async {
    final deltaRequests = <PullRequest>[];

    for (final channelDigest in peerDigests) {
      final channel = _channels[channelDigest.channelId];
      if (channel == null) {
        // Backstop only: callers drop unheld channels at debug before here.
        _log(
          LogLevel.trace,
          'ignoring digest for unknown channel ${channelDigest.channelId.value} '
          'from ${_shortId(peer.value)}',
        );
        continue;
      }

      for (final streamDigest in channelDigest.streams) {
        final request = await _evaluateStreamDigest(
          peer,
          channelDigest.channelId,
          streamDigest,
        );
        if (request != null) deltaRequests.add(request);
      }
    }

    return deltaRequests;
  }

  /// Evaluates one peer [StreamDigest] against our local state and issues
  /// the pull that fetches what we're missing — or null when the stream is
  /// skipped (not created locally, or a pull to this peer for it is already
  /// in flight) or the digest shows nothing we are behind on.
  Future<PullRequest?> _evaluateStreamDigest(
    NodeId peer,
    ChannelId channelId,
    StreamDigest streamDigest,
  ) async {
    final channel = _channels[channelId];
    if (channel == null) {
      _log(
        LogLevel.trace,
        'ignoring digest for $channelId/${streamDigest.streamId}: '
        'not a channel of ours',
      );
      return null;
    }

    // Skip streams we don't have locally. Stream creation is a local
    // operation (by design — apps coordinate stream names), so a
    // peer's stream we never created is invisible here FOREVER; log
    // it so the situation is diagnosable in the field.
    if (!channel.hasStream(streamDigest.streamId)) {
      _log(
        LogLevel.trace,
        'ignoring digest for $channelId/'
        '${streamDigest.streamId}: stream not created locally',
      );
      return null;
    }

    // Cheap gate first: a pull to THIS peer for this stream is already in
    // flight and still honoured, so there is nothing to decide and no
    // storage to read. Asking again below — where the request is actually
    // issued — is what makes the gate hold across the shaping that follows.
    if (OutstandingPullTracker.isOutstanding(
      _pulls,
      peer: peer,
      channel: channelId,
      stream: streamDigest.streamId,
      nowMs: timePort.nowMs,
    )) {
      return null;
    }

    var ourVersion = await _computeVersionVector(
      channelId,
      streamDigest.streamId,
    );
    ourVersion = await _adoptClaimedAuthorshipFloor(
      peer,
      channelId,
      streamDigest,
      ourVersion,
    );

    _stalledRanges.evictSatisfied(
      peer,
      channelId,
      streamDigest.streamId,
      ourVersion,
    );
    final since = _stalledRanges.shapeSince(
      peer,
      channelId,
      streamDigest.streamId,
      ourVersion,
      digestCeiling: streamDigest.version,
      nowMs: timePort.nowMs,
    );

    // What this pull would be for: the authors the peer's digest shows it
    // ahead on, judged against the shaped vector — so a peer whose only
    // surplus is a stalled range is ahead on nobody, and nothing is issued.
    final wanted = _authorsAhead(streamDigest.version, since);
    if (wanted.isEmpty) return null;

    // Issue in ONE synchronous step, re-asking the gate as it goes: the
    // shaping above suspends, so a second digest for this key can have
    // issued in the meantime — whichever reaches here first issues, and
    // gates the other. One request either way.
    final issued = OutstandingPullTracker.issueUnlessOutstanding(
      _pulls,
      peer: peer,
      channel: channelId,
      stream: streamDigest.streamId,
      since: since,
      wanted: wanted,
      nowMs: timePort.nowMs,
    );
    _pulls = issued.state;
    return issued.request;
  }

  /// The authors [theirVersion] holds beyond [since] — what a pull shaped
  /// from [since] is for.
  Set<NodeId> _authorsAhead(VersionVector theirVersion, VersionVector since) =>
      theirVersion.entries.entries
          .where((author) => author.value > since[author.key])
          .map((author) => author.key)
          .toSet();

  /// Adopts the peer's claimed authorship watermark as our sequence floor
  /// when it exceeds ours, and returns the (possibly refreshed) version
  /// vector.
  ///
  /// The peer claims entries under OUR authorship beyond our own
  /// high-water mark: this channel/stream identity was removed and
  /// recreated (or local storage was reset) while peers kept the old
  /// history. Appending from the stale-low sequence would collide
  /// with it — the new entries would be invisible to every peer whose
  /// vector already covers the numbers, and two payloads would exist
  /// under one entry identity. Adopt the claim as a sequence floor so
  /// new local appends allocate past it. A lying peer can only make us
  /// skip sequence numbers, which is harmless.
  Future<VersionVector> _adoptClaimedAuthorshipFloor(
    NodeId peer,
    ChannelId channelId,
    StreamDigest streamDigest,
    VersionVector ourVersion,
  ) async {
    final theirClaimForUs = streamDigest.version[localNode];
    if (theirClaimForUs <= ourVersion[localNode]) return ourVersion;

    await entryRepository.adoptVersionFloor(
      channelId,
      streamDigest.streamId,
      VersionVector({localNode: theirClaimForUs}),
    );
    _log(
      LogLevel.warning,
      'peer ${_shortId(peer.value)} holds our authorship up to '
      '$theirClaimForUs in $channelId/'
      '${streamDigest.streamId} but our mark is '
      '${ourVersion[localNode]} — adopting as sequence floor '
      '(recreated channel identity?)',
    );
    return _computeVersionVector(channelId, streamDigest.streamId);
  }

  /// Handles delta request from a peer (Step 4).
  ///
  /// Computes the entries the peer is missing via [computeDelta] and
  /// returns them in a [DeltaResponse], truncated so the encoded message
  /// fits [maxMessageBytes]. Truncation keeps a prefix of the
  /// repository's timestamp order — per-author HLC monotonicity means a
  /// prefix is per-author sequence-contiguous, so the requester's version
  /// vector never develops holes. The requester obtains the remainder in
  /// subsequent anti-entropy rounds as its version vector advances.
  ///
  /// The answer names the request it answers, whenever the requester gave
  /// it a name: that is what lets the requester recognise the answer
  /// without guessing from what it carries. A requester on a pin that names
  /// none gets an answer that names none, and correlates it as it always
  /// did. An empty answer for a stream we do not hold names it too — it is
  /// still that request's answer, and naming it retires the request at once
  /// instead of leaving the requester to wait out its deadline.
  ///
  /// Exposed as public for testing. Called by [_handleIncomingMessage].
  Future<DeltaResponse> handleDeltaRequest(DeltaRequest request) async {
    // Serve only channels/streams this node actually has (mirrors the
    // ingestion guard in [handleDeltaResponse]): data for a channel we
    // never joined must not cross the membership boundary.
    final channel = _channels[request.channelId];
    if (channel == null || !channel.hasStream(request.streamId)) {
      _log(
        LogLevel.trace,
        'not serving delta for ${request.channelId}/${request.streamId}: '
        'not a channel/stream of ours',
      );
      return DeltaResponse(
        sender: localNode,
        channelId: request.channelId,
        streamId: request.streamId,
        entries: const [],
        inReplyTo: request.requestId,
      );
    }

    final delta = await computeDelta(
      request.channelId,
      request.streamId,
      request.since,
    );

    final fullFloor = await entryRepository.getCompactionFloor(
      request.channelId,
      request.streamId,
    );
    final floor = _reportableFloor(request, fullFloor);

    final (fitted, hasMore) = _fitDeltaToBudget(request, delta, floor: floor);
    // Serving data back to a puller is news; an empty response (nothing to
    // give) is not.
    if (fitted.isNotEmpty) _recordNews();
    return DeltaResponse(
      sender: localNode,
      channelId: request.channelId,
      streamId: request.streamId,
      entries: fitted,
      hasMore: hasMore,
      floor: floor,
      inReplyTo: request.requestId,
    );
  }

  /// The portion of our compaction floor [request]'s sender is still
  /// behind — what to report as [DeltaResponse.floor].
  ///
  /// A requester positioned below our compaction floor asked for entries
  /// retention pruned away — nobody can serve them from here. Reporting
  /// the floor lets the requester adopt truncated history; otherwise it
  /// drops the survivors as gapped and re-requests the same page forever.
  VersionVector _reportableFloor(
    DeltaRequest request,
    VersionVector fullFloor,
  ) {
    var floor = VersionVector.empty;
    if (fullFloor.entries.isNotEmpty) {
      final belowFloor = <NodeId, int>{
        for (final f in fullFloor.entries.entries)
          if (request.since[f.key] < f.value) f.key: f.value,
      };
      if (belowFloor.isNotEmpty) floor = VersionVector(belowFloor);
    }
    return floor;
  }

  /// Selects the prefix of [delta] whose encoded [DeltaResponse] fits
  /// [maxMessageBytes].
  ///
  /// An entry too large to ever fit (even alone in an empty message) can
  /// never be synced: it is reported via [ErrorCallback] and its author's
  /// remaining entries are excluded from this response to preserve
  /// per-author sequence contiguity — but other authors keep syncing.
  /// Returns the fitted prefix plus a `hasMore` flag: true when the page was
  /// cut short by the byte budget (deliverable entries remain for a future
  /// page). A truncation caused only by undeliverable "poison" entries does
  /// NOT set hasMore — continuing would make no progress and loop forever.
  (List<LogEntry>, bool) _fitDeltaToBudget(
    DeltaRequest request,
    List<LogEntry> delta, {
    required VersionVector floor,
  }) {
    if (delta.isEmpty) return (delta, false);

    // The empty answer is measured as it will go out — naming the request
    // and reporting the floor — because the budget must hold for the frame
    // the peer receives, not for a lighter one.
    final baseSize = _codec
        .encode(
          DeltaResponse(
            sender: localNode,
            channelId: request.channelId,
            streamId: request.streamId,
            entries: const [],
            floor: floor,
            inReplyTo: request.requestId,
          ),
        )
        .length;

    final selected = <LogEntry>[];
    final blockedAuthors = <NodeId>{};
    var truncated = false;
    var size = baseSize;
    for (final entry in delta) {
      if (blockedAuthors.contains(entry.author)) continue;
      // +1 per entry for the JSON array separator.
      final cost = _syncCodec.encodedEntrySize(entry) + 1;

      if (baseSize + cost > maxMessageBytes) {
        // Undeliverable: no message can ever carry this entry.
        _emitError(
          ChannelSyncError(
            request.channelId,
            SyncErrorType.protocolError,
            'Entry ${entry.author}#${entry.sequence} in '
            '${request.channelId}/${request.streamId} encodes to '
            '$cost bytes and can never fit '
            'maxMessageBytes=$maxMessageBytes; '
            'it cannot be synced to peers',
            occurredAt: DateTime.now(),
          ),
        );
        blockedAuthors.add(entry.author);
        continue;
      }

      if (size + cost > maxMessageBytes) {
        // Page full and this entry is deliverable in a future page — signal
        // the requester to continue immediately.
        truncated = true;
        break;
      }

      size += cost;
      selected.add(entry);
    }
    return (selected, truncated);
  }

  /// Handles a delta response from a peer — the final step of anti-entropy.
  ///
  /// Merges received entries into our [EntryRepository] and advances the
  /// local HLC clock so subsequent local writes are causally after the
  /// received entries. Exposed as public for testing; production callers
  /// reach it via [_handleIncomingMessage].
  ///
  /// Returns the continuation pull (for the dispatcher to send) when the
  /// response answered a pull of ours, the sender truncated it to the size
  /// budget ([DeltaResponse.hasMore]) AND we applied new entries — draining
  /// a backlog at link speed instead of one page per periodic round.
  /// Returns null otherwise (a page nobody asked for, no more, or no
  /// progress — the last guards against an infinite continuation loop).
  Future<PullRequest?> handleDeltaResponse(DeltaResponse response) async {
    // Ingest only channels/streams this node actually has. Reactive pushes
    // fan out to every reachable peer, so receiving data for a channel we
    // never joined is routine — silently storing it would accumulate
    // unbounded phantom data (never advertised, never compacted) and leak
    // channel content across the membership boundary. The request path
    // applies the same rule when computing pulls. This guard reads
    // engine-owned channel state, so it stays here rather than moving
    // into [DeltaMerger] with the rest of the merge pipeline.
    final channel = _channels[response.channelId];
    if (channel == null || !channel.hasStream(response.streamId)) {
      _log(
        LogLevel.trace,
        'ignoring delta for ${response.channelId}/${response.streamId}: '
        'not a channel/stream of ours',
      );
      return null;
    }

    // Which request of ours this response answers, if any: settled against
    // what we have in flight, never against the sender's own claim. A
    // response that names one of our requests is that request's answer; one
    // that names none is judged by content only while the sender has never
    // named one, and is a push after that. Where it is an answer, the
    // request is retired and its own elapsed time feeds the deadline.
    //
    // The reading is taken before the step, and the step decides and
    // changes at once, with no `await` between reading `_pulls` and writing
    // it back.
    final settledAtMs = timePort.nowMs;
    final settled = OutstandingPullTracker.answer(
      _pulls,
      sender: response.sender,
      inReplyTo: response.inReplyTo,
      channel: response.channelId,
      stream: response.streamId,
      firstByAuthor: response.firstByAuthor,
      floor: response.floor,
      hasMore: response.hasMore,
      marksPartialPages: response.marksPartialPages,
      nowMs: settledAtMs,
    );
    _pulls = settled.state;
    // How a peer answers is worth saying once, per peer: it is how a
    // deployment sees which of its nodes still correlate by content, which
    // is the criterion for retiring that rule.
    switch (settled.correlated.learned) {
      case Correlation.byReference:
        _log(
          LogLevel.info,
          'peer ${_shortId(response.sender.value)} answers by reference',
        );
      case Correlation.legacy:
        _log(
          LogLevel.info,
          'peer ${_shortId(response.sender.value)} answers without a '
          'reference; correlated by content (legacy)',
        );
      case Correlation.unknown:
      case null:
        break;
    }

    final result = await _merger.merge(
      response,
      answered: settled.correlated.answered,
    );
    return result.continuation;
  }

  /// Forgets [peer]: the pulls addressed to it and how it answered them.
  ///
  /// Called when a peer is removed: its in-flight pulls can never be
  /// answered, so leaving them would block re-requesting after a fast
  /// reconnect and hold [outstandingPullCount] above zero until they expire.
  /// How it answered is a fact about a peer we no longer have; its next
  /// named answer teaches it again.
  void clearPendingRequestsForPeer(NodeId peer) {
    _recordNews();
    _pulls = OutstandingPullTracker.clearForPeer(_pulls, peer);
    _merger.clearReportedGapsForPeer(peer);
    _stalledRanges.clearForPeer(peer);
    _holdings = _holdings.forget(peer);
    _digestBudgeter.forget(peer);
  }

  /// Clears this engine's per-channel bookkeeping for a [channelId] that was
  /// just removed: pending pulls addressed to it (they can never be answered
  /// — the stream they were for is gone), its reported-gap and stalled-range
  /// diagnosis state, and any local write still buffered for the reactive
  /// pusher.
  ///
  /// The removal runs this inside its own span, under the channel and stream
  /// locks. Run after the span instead, with the channel lock free, it could
  /// clear the state of a new incarnation created in between rather than the
  /// removed channel's. Without it, a channel recreated under the same id
  /// would inherit stale marks — most visibly a pull that outlives the
  /// removal and suppresses the recreated channel's first pull until its
  /// deadline passes.
  ///
  /// One already-copied debounce batch can still push the removed channel's
  /// entry once; receivers that do not hold the channel drop it.
  ///
  /// Deliberately not news: a removal is strictly less for this node to
  /// remember, never something new to gossip about, so the cadence is left
  /// exactly as it was.
  void clearPendingForChannel(ChannelId channelId) {
    _pulls = OutstandingPullTracker.clearForChannel(_pulls, channelId);
    _merger.clearReportedGapsForChannel(channelId);
    _stalledRanges.clearForChannel(channelId);
    _pusher.clearForChannel(channelId);
  }
}
