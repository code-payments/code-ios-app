//
//  EventStreamer.swift
//  FlipcashCore
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Foundation
import FlipcashAPI
import GRPCCore

private let logger = Logger(label: "flipcash.event-streamer")

/// The connection state of the event stream. The streamer reports these facts;
/// it's the consumer's job to decide what they mean — e.g. refetch the window a
/// drop left, or drive a "reconnecting" indicator.
public enum EventStreamConnectionState: Sendable {
    /// A connection proved it's delivering (its first ping arrived). Emitted once
    /// per connection, so a reconnect produces a fresh `.live`.
    case live
    /// The stream was torn down — a drop being reconnected, or a stop.
    case disconnected
    /// The server acknowledged the latest `FollowArchive(true)` on this connection: archived groups'
    /// updates flow from here on, and any before it went unsent, so re-read the archived groups.
    /// Reported again after a reconnect, whose re-sent follow is acknowledged anew.
    case followingArchive
    /// A ping arrived carrying the server's time. Reported for every such ping, after `.live`.
    /// `receivedAt` is the `ContinuousClock` reading taken in `handlePing`, which runs after the
    /// unstructured `Task` hop from the stream callback and before the state is queued. A delayed hop
    /// stamps it late, which lowers the server-time sample; the consumer's own delay does not.
    case pinged(serverTime: Date, receivedAt: ContinuousClock.Instant)
}

/// Owns the single per-user bidirectional event stream (`event.v1 StreamEvents`)
/// and decodes conversation updates into `ConversationStreamEvent`s consumed via the pair returned by
/// `subscribe(owner:)`. The server enforces one stream per user, so exactly one instance must exist per
/// session; opening a second silently evicts the first. The owner must call
/// `stop()` on logout so a stale stream doesn't evict the next session's.
public actor EventStreamer {

    public typealias StreamReference = BidirectionalGRPCStream<
        Flipcash_Event_V1_StreamEventsRequest,
        Flipcash_Event_V1_StreamEventsResponse
    >

    /// Decoded conversation updates for the current subscriber. Recreated on every `subscribe(owner:)`
    /// (not vended once) because an `AsyncStream` is finished for good once its first consumer ends: the
    /// streamer is an app-lifetime singleton, so a prior session's `ConversationController` consumed the
    /// old stream and cancelling it on account switch/logout killed it — a new session handed that dead
    /// stream would never see another event. Consume via the pair returned by `subscribe(owner:)`.
    private var events: AsyncStream<ConversationStreamEvent>
    private var continuation: AsyncStream<ConversationStreamEvent>.Continuation

    /// The stream's connection state over time, recreated per subscriber alongside `events`. The event
    /// stream itself carries no cursor, so a consumer treats the first `.live` as the initial connection
    /// and, on each `.live` after that (a reconnect), reconciles the missed window from its own durable
    /// cursor (chat catch-up runs `GetDelta`).
    private var connectionState: AsyncStream<EventStreamConnectionState>
    private var connectionStateContinuation: AsyncStream<EventStreamConnectionState>.Continuation

    private let service: EventStreamingService
    private let blobStatus: BlobStatusFeed
    /// The account the stream is opened and reopened for; nil while stopped.
    private(set) var owner: KeyPair?

    private var streamReference: StreamReference?
    private var isStreaming = false
    private var isReconnecting = false
    private var backoff = ReconnectBackoff()
    private var reconnectTask: Task<Void, Never>?
    private var pingTimeoutTask: Task<Void, Never>?
    private var pingTracker = PingTracker()
    /// Bumped on every `openStream()`; gRPC callbacks capture the value at open
    /// time so a torn-down stream's late status can't tear down its replacement.
    private(set) var streamGeneration: UInt = 0
    /// Whether the current connection has been reported `.live`. Dedupes the
    /// per-ping liveness proof into a single `.live` per connection, and gates
    /// the matching `.disconnected` on teardown.
    private var isConnectionLive = false
    /// The `FollowArchive` requests of the current stream and what the client wants across streams.
    private var followArchive = FollowArchiveTracker()

    init(service: EventStreamingService, blobStatus: BlobStatusFeed = BlobStatusFeed()) {
        self.service = service
        self.blobStatus = blobStatus
        let (stream, continuation) = AsyncStream<ConversationStreamEvent>.makeStream()
        self.events = stream
        self.continuation = continuation
        let (connectionState, connectionStateContinuation) = AsyncStream<EventStreamConnectionState>.makeStream()
        self.connectionState = connectionState
        self.connectionStateContinuation = connectionStateContinuation
    }

    deinit {
        pingTimeoutTask?.cancel()
        reconnectTask?.cancel()
        streamReference?.cancel()
        continuation.finish()
        connectionStateContinuation.finish()
    }

    // MARK: - Public API

    /// Attach a session's consumer: hand back FRESH event + connection-state streams and open the
    /// underlying gRPC stream for `owner` (idempotent for the same owner). Vending a fresh pair per subscription is what lets a
    /// newly switched-to/registered account receive live events (e.g. an incoming tip's chat) without an
    /// app relaunch — see the note on `events` for why the old streams can't be reused.
    public func subscribe(owner: KeyPair) -> (events: AsyncStream<ConversationStreamEvent>, connectionState: AsyncStream<EventStreamConnectionState>) {
        continuation.finish()
        connectionStateContinuation.finish()
        (events, continuation) = AsyncStream<ConversationStreamEvent>.makeStream()
        (connectionState, connectionStateContinuation) = AsyncStream<EventStreamConnectionState>.makeStream()
        // The fresh consumer hasn't been told the connection is live; clear the dedupe latch so the open
        // below (or an already-live stream's next ping) re-reports `.live` to the new stream.
        isConnectionLive = false
        start(owner: owner)
        return (events, connectionState)
    }

    /// Open the event stream for the signed-in owner. Idempotent for the same owner; a different owner
    /// replaces the running stream. Reached only via `subscribe(owner:)` so a consumer always gets a
    /// fresh stream paired with the open.
    private func start(owner: KeyPair) {
        if isStreaming {
            // A stream still open for another account is one a logout raced; keeping it would carry the
            // old account's auth into this session.
            guard self.owner?.publicKey != owner.publicKey else { return }
            logger.info("Reopening event stream for a different owner")
            stop()
        }
        self.owner = owner
        isStreaming = true
        openStream()
    }

    /// Re-open the stream if it died (e.g. after returning from background).
    public func ensureConnected() {
        guard isStreaming else { return }
        if isLikelyHealthy, !isReconnecting { return }
        logger.warning("Event stream not connected, forcing reconnect")
        resetAndTeardown()
        openStream()
    }

    /// Asks the server to carry, or stop carrying, archived groups' updates on this user's stream.
    /// Sends only when the wanted state changes; what is wanted outlives a reconnect, which re-sends
    /// the follow right after `Params`. The ack arrives as ``EventStreamConnectionState/followingArchive``.
    public func setFollowArchive(_ follow: Bool) {
        guard let request = followArchive.setFollow(follow, streamIsOpen: isStreaming && streamReference != nil) else { return }
        send(request)
    }

    /// A live stream that has received a ping recently. Wall-clock based via
    /// `PingTracker`, so it stays accurate across app suspension.
    public var isLikelyHealthy: Bool {
        streamReference != nil && pingTracker.hasRecentPing
    }

    public func stop() {
        isStreaming = false
        isReconnecting = false
        reportConnection(live: false)
        backoff.reset()
        owner = nil
        pingTimeoutTask?.cancel()
        pingTimeoutTask = nil
        pingTracker = PingTracker()
        reconnectTask?.cancel()
        reconnectTask = nil
        streamReference?.cancel()
        streamReference = nil
        followArchive.reset()
        logger.debug("Stopped event stream")
    }

    // MARK: - Private

    private func openStream() {
        guard isStreaming, let owner else {
            logger.warning("Cannot open event stream: not streaming or no owner")
            return
        }

        if let existing = streamReference {
            existing.cancel()
            streamReference = nil
        }
        pingTimeoutTask?.cancel()
        pingTimeoutTask = nil
        pingTracker = PingTracker()
        isReconnecting = false

        streamGeneration += 1
        let generation = streamGeneration

        let reference = service.openEventStream { [weak self] response in
            guard let self else { return }
            Task { await self.handleResponse(response, generation: generation) }
        } onComplete: { [weak self] result in
            guard let self else { return }
            Task { await self.handleStreamStatus(result, generation: generation) }
        }

        // The open handshake: the first message carries auth + a freshness nonce.
        let request = Flipcash_Event_V1_StreamEventsRequest.with {
            $0.params = .with {
                $0.ts = .init(date: .now)
                $0.auth = owner.authFor(message: $0)
            }
        }
        reference.sendMessage(request)

        self.streamReference = reference

        // A seq numbers one stream's requests, so it restarts here; a client still following re-sends
        // the follow right after `Params`, since every stream starts unfollowed.
        if let follow = followArchive.streamOpened() {
            send(follow)
        }

        schedulePingTimeout(seconds: pingTracker.timeoutSeconds)
        // Treat open as a liveness signal so `ensureConnected` doesn't tear down
        // a fresh stream that hasn't received its first ping yet.
        pingTracker.lastPing = .now
        logger.info("Opened event stream", metadata: ["generation": "\(generation)"])
    }

    /// Handles one response from the stream opened as `generation`, dropping it if that stream was replaced.
    func handleResponse(_ response: Flipcash_Event_V1_StreamEventsResponse, generation: UInt) {
        guard generation == streamGeneration else { return }

        switch response.type {
        case .ping(let ping):
            handlePing(ping)
        case .events(let batch):
            for event in batch.events {
                handleEvent(event)
            }
        case .error(let error):
            handleStreamError(error)
        case .followArchiveAck(let ack):
            handleFollowArchiveAck(ack)
        case nil:
            logger.warning("Received empty event stream response")
        }
    }

    private func handleEvent(_ event: Flipcash_Event_V1_Event) {
        switch event.type {
        case .chatUpdate:
            for streamEvent in ConversationStreamEvent.decode(event) {
                continuation.yield(streamEvent)
            }
        case .blobUpdate(let update):
            handleBlobUpdate(update)
        case .test, nil:
            break
        }
    }

    private func handleBlobUpdate(_ update: Flipcash_Event_V1_BlobUpdate) {
        // `stop()` leaves the generation as it was, so a response already in flight passes the
        // generation check; without an owner it belongs to no account's waits.
        guard let owner else { return }

        for status in BlobStatusUpdate.decode(update) {
            let delivered = blobStatus.deliver(status, owner: owner.publicKey)
            logger.info("Received a blob update", metadata: [
                "blobId": "\(status.blobID)",
                "state": "\(status.state)",
                "delivered": "\(delivered)",
            ])
        }
    }

    private func handleFollowArchiveAck(_ ack: Flipcash_Event_V1_StreamEventsResponse.FollowArchiveAck) {
        switch followArchive.acknowledge(seq: ack.seq) {
        case .following:
            logger.info("Event stream following the archive", metadata: ["seq": "\(ack.seq)"])
            connectionStateContinuation.yield(.followingArchive)
        case .notFollowing:
            logger.debug("Event stream stopped following the archive", metadata: ["seq": "\(ack.seq)"])
        case .stale:
            // An ack for a request since replaced: the state it confirms no longer stands.
            logger.debug("Ignoring a stale follow-archive ack", metadata: ["seq": "\(ack.seq)"])
        }
    }

    private func send(_ follow: FollowArchiveTracker.Request) {
        let request = Flipcash_Event_V1_StreamEventsRequest.with {
            $0.followArchive = .with {
                $0.follow = follow.follow
                $0.seq = follow.seq
            }
        }
        streamReference?.sendMessage(request)
    }

    private func handlePing(_ ping: Flipcash_Event_V1_ServerPing) {
        let receivedAt = ContinuousClock.now

        // A received ping is the stream's proof of life — the only safe point to
        // clear the reconnect backoff, so a stream that dies before its first ping
        // keeps escalating the delay instead of hammering reconnect.
        backoff.reset()

        // The same proof of life marks the connection delivering — once per
        // connection — so the consumer can refetch the window a drop left.
        reportConnection(live: true)
        if ping.hasTimestamp {
            connectionStateContinuation.yield(.pinged(serverTime: ping.timestamp.date, receivedAt: receivedAt))
        }

        let timeout = pingTracker.receivedPing(updatedTimeout: Int(ping.pingDelay.seconds))
        schedulePingTimeout(seconds: timeout)

        let pong = Flipcash_Event_V1_StreamEventsRequest.with {
            $0.pong = .with { $0.timestamp = .init(date: .now) }
        }
        streamReference?.sendMessage(pong)
    }

    private func handleStreamError(_ error: Flipcash_Event_V1_StreamEventsResponse.StreamError) {
        switch error.code {
        case .denied:
            logger.error("Event stream denied, stopping")
            stop()
        case .invalidTimestamp:
            logger.warning("Event stream rejected timestamp, reconnecting")
            reconnect()
        case .notFound, .streamExpired:
            // Neither names a client mistake worth stopping for: the stream's target chat/cursor
            // is gone or its session lapsed, and a fresh connect re-establishes both, same as an
            // invalid timestamp.
            logger.warning("Event stream reported \(error.code), reconnecting")
            reconnect()
        case .UNRECOGNIZED:
            logger.warning("Event stream returned an unrecognized error code")
            reconnect()
        }
    }

    private func handleTimeout() {
        logger.warning("Event stream ping timeout, reconnecting")
        reconnect()
    }

    private func handleStreamStatus(_ result: Result<Void, any Error>, generation: UInt) {
        guard generation == streamGeneration else { return }

        switch result {
        case .success:
            logger.debug("Event stream closed normally")
        case .failure(let error):
            if let rpcError = error as? RPCError,
               [.unavailable, .deadlineExceeded, .cancelled].contains(rpcError.code) {
                logger.warning("Event stream closed", metadata: [
                    "code": "\(rpcError.code)",
                    "message": "\(error)",
                ])
            } else {
                logger.error("Event stream closed unexpectedly", metadata: ["error": "\(error)"])
            }
        }

        reconnect()
    }

    private func resetAndTeardown() {
        pingTimeoutTask?.cancel()
        pingTimeoutTask = nil
        pingTracker = PingTracker()
        reconnectTask?.cancel()
        reconnectTask = nil
        isReconnecting = false
        backoff.reset()
        reportConnection(live: false)
        streamReference?.cancel()
        streamReference = nil
    }

    /// Emits a connection-state transition, ignoring repeats — every ping would
    /// otherwise re-report `.live`, and several teardown paths can each fire.
    private func reportConnection(live: Bool) {
        guard isConnectionLive != live else { return }
        isConnectionLive = live
        if live {
            // Mark when the stream starts delivering (first ping) — the edge that gates the
            // missed-window refetch, and the one transition no other log captures.
            logger.info("Event stream went live", metadata: ["generation": "\(streamGeneration)"])
        }
        connectionStateContinuation.yield(live ? .live : .disconnected)
    }

    private func schedulePingTimeout(seconds: Int) {
        pingTimeoutTask?.cancel()
        pingTimeoutTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            await self?.handleTimeout()
        }
    }

    private func reconnect() {
        guard isStreaming, !isReconnecting else { return }
        isReconnecting = true

        pingTimeoutTask?.cancel()
        pingTimeoutTask = nil
        pingTracker = PingTracker()
        reportConnection(live: false)
        streamReference?.cancel()
        streamReference = nil

        let delay = backoff.next()

        logger.debug("Reconnecting event stream", metadata: [
            "delaySeconds": "\(delay)",
            "attempt": "\(backoff.attempts)",
        ])

        reconnectTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            await self?.performReconnect()
        }
    }

    private func performReconnect() {
        guard isStreaming else {
            isReconnecting = false
            return
        }
        openStream()
    }
}
