//
//  PaymentRequests.swift
//  Flipcash
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Foundation
import Observation
import FlipcashCore
import FlipcashStore

nonisolated private let logger = Logger(label: "flipcash.payment-requests")

/// The group payment requests read this session, merged by version.
///
/// A copy arrives from a fetch (a chat's sections, one request, or the response to the viewer's own
/// create, close or mark-paid) or from a live chat-stream update. Fetched copies go through
/// ``ingest(_:)``, which keeps the greater version and, at an equal version, EXPIRED over OPEN; live
/// updates go through ``apply(_:)``, which follows the same version rule. Updates are best effort, so
/// the polls stay as reconciliation.
///
/// Every copy that lands is also written to the database, which applies the same merge rule, and a
/// chat's or a request's stored copies are read back ahead of the network read so cards and details
/// draw offline and after a restart. Writes and reads are best effort: a failed one is logged and the
/// network path carries on. `unavailable`, the seals and the retry sets are session state and are not stored.
@MainActor
@Observable
final class PaymentRequests {

    typealias GetChatPage = @MainActor @Sendable (ConversationID, GroupPaymentRequest.Section, Int) async throws -> [GroupPaymentRequest]
    typealias GetRequest = @MainActor @Sendable (PaymentRequestID) async throws -> (request: GroupPaymentRequest, paymentIntentID: Data?, callerPayer: GroupPaymentRequest.Payer?)
    typealias OpeningSeal = @MainActor @Sendable (ConversationID) async -> ChatSeal?
    /// A chat's seal opened from the chat key kept on this device, on the calling thread and with no
    /// network call; nil when none opens that way.
    typealias StoredSeal = @Sendable (ConversationID) -> ChatSeal?
    typealias Create = @MainActor @Sendable (_ idempotencyKey: Data, ConversationID, GroupPaymentRequest.Split) async throws -> GroupPaymentRequest
    typealias CreateCollection = @MainActor @Sendable (_ idempotencyKey: Data, GroupPaymentRequest.Kind, ConversationID, GroupPaymentRequest.Collection) async throws -> GroupPaymentRequest
    typealias GetPaymentIntentID = @MainActor @Sendable (PaymentRequestID) async throws -> Data
    typealias GetPaidPayers = @MainActor @Sendable (PaymentRequestID, _ pageSize: Int) async throws -> (payers: [GroupPaymentRequest.Payer], version: UInt64)
    typealias Close = @MainActor @Sendable (PaymentRequestID) async throws -> GroupPaymentRequest
    typealias MarkPaid = @MainActor @Sendable (PaymentRequestID, UserID) async throws -> GroupPaymentRequest
    typealias GetPage = @MainActor @Sendable (ConversationID, GroupPaymentRequest.Section, _ pageSize: Int, _ pagingToken: Data?) async throws -> (requests: [GroupPaymentRequest], nextPagingToken: Data?)

    /// A mutation called on a store built without it, as tests that only read do.
    struct Unconfigured: Error {}

    /// The first page of OPEN requests a chat refetch reads.
    static let openPageSize = 100
    /// The first page of RESOLVED requests a chat refetch reads, which tells a held OPEN copy it ended
    /// when a live update was missed.
    static let resolvedPageSize = 20
    /// The first page of a collection's paid payers Request details reads.
    static let payersPageSize = 100
    /// How often an on-screen chat or details sheet refetches.
    static let pollInterval: Duration = .seconds(45)
    /// The longest an open of a chat not yet hydrated waits for its stored requests before painting without them, the cap every platform shares.
    static let prePaintReadCap: Duration = .milliseconds(250)

    /// How long an on-screen poll waits before its `attempt`th retry of a read that left something
    /// loading: 2 s doubling, never past ``pollInterval``.
    static func retryDelay(attempt: Int) -> Duration {
        min(.seconds(2 << min(attempt, 5)), pollInterval)
    }

    private var requests: [PaymentRequestID: GroupPaymentRequest] = [:]
    /// Requests the server answered `DENIED` or `NOT_FOUND` for; their cards render as unsupported
    /// until a later read of one succeeds.
    private(set) var unavailable: Set<PaymentRequestID> = []
    /// The chat each `unavailable` request was read for, when the read named one; that chat's refetch
    /// reads the request again.
    @ObservationIgnored private var unavailableChats: [PaymentRequestID: ConversationID] = [:]

    /// Each chat's seal for opening encrypted request text, once loaded.
    private var seals: [ConversationID: ChatSeal] = [:]

    /// The collections' payers read this session.
    let payers = CollectionPayers()

    @ObservationIgnored private let getChatPage: GetChatPage
    @ObservationIgnored private let getRequest: GetRequest
    @ObservationIgnored private let openingSeal: OpeningSeal
    @ObservationIgnored private let storedSeal: StoredSeal
    @ObservationIgnored private let createRequest: Create
    @ObservationIgnored private let createCollectionRequest: CreateCollection
    @ObservationIgnored private let getPaymentIntentID: GetPaymentIntentID
    @ObservationIgnored private let getPaidPayers: GetPaidPayers
    @ObservationIgnored private let closeRequest: Close
    @ObservationIgnored private let markPaidShare: MarkPaid
    @ObservationIgnored private let getPage: GetPage
    @ObservationIgnored private var database: Database?
    @ObservationIgnored private let readCap: Duration
    @ObservationIgnored private var inFlight: Set<PaymentRequestID> = []
    /// Each chat's running seal read, which a second ``loadSeal(for:)`` awaits instead of returning early.
    @ObservationIgnored private var sealLoads: [ConversationID: Task<Void, Never>] = [:]
    /// Sealed splits ``timelines(in:)`` offered untitled before their chat's seal loaded, which keep
    /// their rows if the seal then can't open them.
    @ObservationIgnored private var placedUntitled: Set<PaymentRequestID> = []
    /// Requests whose last read failed short of a server answer, with the chat each was read for,
    /// retried on the next chat refetch.
    @ObservationIgnored private var failedReads: [PaymentRequestID: ConversationID] = [:]
    /// Chats whose last section read failed.
    @ObservationIgnored private var failedChats: Set<ConversationID> = []
    /// Chats whose stored database rows have already been loaded into memory this session.
    @ObservationIgnored private var hydratedChats: Set<ConversationID> = []
    /// How many times each chat has been forgotten; a read that started under an older count is dropped.
    @ObservationIgnored private var forgetEpochs: [ConversationID: Int] = [:]
    /// Each chat's running stored-request read, which a second ``hydrate(_:)`` awaits instead of reading again.
    @ObservationIgnored private var inFlightHydrations: [ConversationID: Task<Void, Never>] = [:]

    init(
        getChatPage: @escaping GetChatPage,
        getRequest: @escaping GetRequest,
        openingSeal: @escaping OpeningSeal = { _ in nil },
        storedSeal: @escaping StoredSeal = { _ in nil },
        create: @escaping Create = { _, _, _ in throw Unconfigured() },
        createCollection: @escaping CreateCollection = { _, _, _, _ in throw Unconfigured() },
        getPaymentIntentID: @escaping GetPaymentIntentID = { _ in throw Unconfigured() },
        getPaidPayers: @escaping GetPaidPayers = { _, _ in throw Unconfigured() },
        close: @escaping Close = { _ in throw Unconfigured() },
        markPaid: @escaping MarkPaid = { _, _ in throw Unconfigured() },
        getPage: @escaping GetPage = { _, _, _, _ in throw Unconfigured() },
        database: Database? = nil,
        prePaintReadCap: Duration = PaymentRequests.prePaintReadCap
    ) {
        self.database = database
        self.readCap = prePaintReadCap
        self.getChatPage = getChatPage
        self.getRequest = getRequest
        self.openingSeal = openingSeal
        self.storedSeal = storedSeal
        self.createRequest = create
        self.createCollectionRequest = createCollection
        self.getPaymentIntentID = getPaymentIntentID
        self.getPaidPayers = getPaidPayers
        self.closeRequest = close
        self.markPaidShare = markPaid
        self.getPage = getPage
    }

    /// The chat's held seal, for sealing a new request's text.
    func seal(for conversationID: ConversationID) -> ChatSeal? {
        seals[conversationID]
    }

    /// Creates a request; retrying with the same `idempotencyKey` returns the same request.
    func create(idempotencyKey: Data, in conversationID: ConversationID, split: GroupPaymentRequest.Split) async throws -> GroupPaymentRequest {
        let created = try await createRequest(idempotencyKey, conversationID, split)
        ingest([created])
        return created
    }

    /// Creates a collection in `conversationID`, a group chat or a DM as `kind` says; retrying with
    /// the same `idempotencyKey` returns the same request.
    func create(idempotencyKey: Data, kind: GroupPaymentRequest.Kind, in conversationID: ConversationID, collection: GroupPaymentRequest.Collection) async throws -> GroupPaymentRequest {
        let created = try await createCollectionRequest(idempotencyKey, kind, conversationID, collection)
        ingest([created])
        return created
    }

    /// Closes `id` early. Creator only.
    func close(_ id: PaymentRequestID) async throws {
        ingest([try await closeRequest(id)])
    }

    /// Marks `userID`'s share of `id` paid outside Flipcash. Creator only.
    func markPaid(_ id: PaymentRequestID, userID: UserID) async throws {
        ingest([try await markPaidShare(id, userID)])
    }

    /// Loads `conversationID`'s opening seal if it isn't held, so encrypted titles can open. While a
    /// read is running a second call waits for it, so on return the seal is held unless the read found none.
    func loadSeal(for conversationID: ConversationID) async {
        guard seals[conversationID] == nil else { return }
        if let running = sealLoads[conversationID] {
            await running.value
            return
        }
        let epoch = forgetEpoch(conversationID)
        let opening = openingSeal
        let load = Task { [weak self] in
            let seal = await opening(conversationID)
            // A forget clears the entry itself, and a later load may hold it by now.
            guard let self, self.forgetEpoch(conversationID) == epoch else { return }
            self.sealLoads[conversationID] = nil
            if let seal { self.seals[conversationID] = seal }
        }
        sealLoads[conversationID] = load
        await load.value
    }

    /// `request`'s title and description as the viewer reads them, nil when they can't be read. A
    /// collection's sealed title opens the way a split's does; one with no text reads as an empty title.
    func text(of request: GroupPaymentRequest) -> PaymentRequestText? {
        PaymentRequestText(request: request, seal: request.chatID.flatMap { seals[$0] })
    }

    /// How a widget for `id`, sent by `sender` in `conversationID`, draws as of `now`. A collection
    /// draws as a ticket for `viewer`, naming the requester `requesterFirstName`.
    func cardState(
        for id: PaymentRequestID,
        in conversationID: ConversationID,
        sentBy sender: UserID?,
        copy: PaymentRequestCopy,
        now: Date,
        viewer: UserID? = nil,
        requesterFirstName: String = ""
    ) -> PaymentRequestCardState {
        if unavailable.contains(id) { return .unsupported }
        guard let request = requests[id] else { return .loading }
        guard request.belongs(to: conversationID, sentBy: sender), isDrawable(request) else { return .unsupported }
        if request.collection != nil {
            let ticket = copy.ticket(
                request,
                viewer: viewer,
                requesterFirstName: requesterFirstName,
                title: text(of: request)?.title,
                paidPayers: payers.paidPayers(of: id) ?? [],
                viewerPayer: payers.viewerPayer(of: id, viewer: viewer),
                cachedPayments: payers.preview(for: request),
                now: now
            )
            guard let card = ChatPaymentRequestContent.Card(collection: request, copy: copy, now: now, ticket: ticket) else { return .unsupported }
            // A group ticket's title is sealed like a split's: it draws redacted until the seal opens.
            if request.kind != .dm, case .encrypted = request.text, seals[conversationID] == nil {
                return .awaitingSeal(card, placeholderTitle: PaymentRequestText.placeholderTitle(for: request) ?? PaymentRequestText.placeholderFiller)
            }
            return .card(card)
        }
        if case .encrypted = request.split?.text, seals[conversationID] == nil {
            // Only the title is sealed: the amounts and the deadline are the request's own fields.
            return .awaitingSeal(
                ChatPaymentRequestContent.Card(request: request, title: "", copy: copy, now: now),
                placeholderTitle: PaymentRequestText.placeholderTitle(for: request) ?? PaymentRequestText.placeholderFiller
            )
        }
        guard let text = text(of: request) else { return .unsupported }
        return .card(ChatPaymentRequestContent.Card(request: request, title: text.displayTitle, copy: copy, now: now))
    }

    /// The stored copy of `id`, if any.
    func request(_ id: PaymentRequestID) -> GroupPaymentRequest? {
        requests[id]
    }

    /// Where `id` stands as of `now`, read from the held copy or else the stored one, which is all a
    /// launch has before a chat loads. Unknown when there is neither.
    func standing(of id: PaymentRequestID, at now: Date) -> CollectionFundingStore.RequestStanding {
        guard let known = requests[id] ?? (try? database?.paymentRequest(id: id)) else { return .unknown }
        return known.effectiveStatus(at: now) == .open ? .open : .ended
    }

    /// Whether a payment-request widget for `id` in `conversationID` sent by `sender` can preview as
    /// a request. Unloaded, unavailable, undrawable, or mismatched requests are rejected until the
    /// request is held and ownership is verified, matching Android.
    func isWidgetValid(_ id: PaymentRequestID, in conversationID: ConversationID, sentBy sender: UserID?) -> Bool {
        guard !unavailable.contains(id), let request = requests[id] else { return false }
        return request.belongs(to: conversationID, sentBy: sender) && isDrawable(request)
    }

    /// The readable title of `id` when it belongs to `conversationID` (and `sender`, if given).
    func previewTitle(
        of id: PaymentRequestID,
        in conversationID: ConversationID,
        sentBy sender: UserID? = nil
    ) -> String? {
        guard !unavailable.contains(id), let request = requests[id], isDrawable(request) else { return nil }
        let owned = sender != nil
            ? request.belongs(to: conversationID, sentBy: sender)
            : request.chatID == conversationID
        guard owned else { return nil }
        // A collection is named on the chat list by its subject, never its title.
        guard request.collection == nil else { return nil }
        return text(of: request)?.title
    }

    /// A collection's "<amount> each", or a DM's "<amount>", which names it on the chat list's
    /// "sent request for" line; `nil` for a split, or when `conversationID` is passed and the
    /// request does not belong to it (or to `sender` when given).
    func collectionSubject(
        of id: PaymentRequestID,
        in conversationID: ConversationID? = nil,
        sentBy sender: UserID? = nil,
        copy: PaymentRequestCopy
    ) -> String? {
        guard !unavailable.contains(id), let request = requests[id], request.collection != nil, isDrawable(request) else {
            return nil
        }
        if let conversationID {
            let owned = sender != nil
                ? request.belongs(to: conversationID, sentBy: sender)
                : request.chatID == conversationID
            guard owned else { return nil }
        }
        return copy.collectionHeadline(request)
    }

    /// Whether this build draws `request`: a split or a collection. Anything else draws as
    /// unsupported in the transcript and stays out of the timelines.
    func isDrawable(_ request: GroupPaymentRequest) -> Bool {
        request.split != nil || request.collection != nil
    }

    /// `conversationID`'s stored requests a transcript row can name, keyed by id: splits whose title
    /// the viewer can read or the chat's seal hasn't opened yet, and drawable collections, which have
    /// no title.
    func timelines(in conversationID: ConversationID) -> [PaymentRequestID: RequestTimeline] {
        var timelines: [PaymentRequestID: RequestTimeline] = [:]
        for request in requests.values where request.chatID == conversationID && isDrawable(request) && !unavailable.contains(request.id) {
            if request.collection != nil {
                timelines[request.id] = RequestTimeline(request: request, title: nil)
                continue
            }
            guard let title = text(of: request)?.displayTitle else {
                guard case .encrypted = request.split?.text else { continue }
                if seals[conversationID] == nil {
                    // Rows placed now at the sealed title's size and titled in place when the seal
                    // lands; added only then, they'd push the transcript.
                    placedUntitled.insert(request.id)
                    timelines[request.id] = RequestTimeline(
                        request: request,
                        title: nil,
                        placeholderTitle: PaymentRequestText.placeholderTitle(for: request)
                    )
                } else if placedUntitled.contains(request.id) {
                    // A seal that can't open a drawn row's title leaves the row untitled, not gone.
                    timelines[request.id] = RequestTimeline(request: request, title: nil)
                }
                continue
            }
            timelines[request.id] = RequestTimeline(request: request, title: title)
        }
        return timelines
    }

    /// Drops the held requests, chat seals and refused-read marks of conversations the user has left,
    /// so a card for a departed chat can't redraw. The database rows go with the conversation's own delete.
    func forget(conversations departed: Set<ConversationID>) {
        guard !departed.isEmpty else { return }
        let departedRequests = requests.values.filter { $0.chatID.map(departed.contains) ?? false }.map(\.id)
        payers.forget(departedRequests)
        placedUntitled.subtract(departedRequests)
        requests = requests.filter { entry in entry.value.chatID.map { !departed.contains($0) } ?? true }
        for id in departed { seals[id] = nil }
        for id in departed { sealLoads[id] = nil }
        hydratedChats.subtract(departed)
        for id in departed {
            forgetEpochs[id, default: 0] += 1
            inFlightHydrations[id] = nil
        }
        let refused = unavailableChats.filter { departed.contains($0.value) }.keys
        if !refused.isEmpty {
            unavailable.subtract(refused)
            for id in refused { unavailableChats[id] = nil }
        }
    }

    /// Merges fetched copies into the store and writes them through to the database.
    func ingest(_ incoming: [GroupPaymentRequest]) {
        merge(incoming)
        unavailable.subtract(incoming.map(\.id))
        for request in incoming { unavailableChats[request.id] = nil }
        persist(incoming)
    }

    /// Reads `conversationID`'s stored requests into the store ahead of the network read, with the
    /// seal the chat key kept on this device opens when any request held or read is sealed, so a chat
    /// the list has shown opens with its titles. Both reads run off the main thread.
    func hydrate(_ conversationID: ConversationID) async {
        guard let database else { return }
        let wantsSeal = seals[conversationID] == nil
        let holdsEncrypted = requests.values.contains { $0.chatID == conversationID && $0.hasEncryptedText }
        let isHydrated = hydratedChats.contains(conversationID)
        if isHydrated, !wantsSeal || !holdsEncrypted { return }
        if let running = inFlightHydrations[conversationID] {
            await running.value
            return
        }
        let epoch = forgetEpoch(conversationID)
        let read = Self.storedRead(
            of: conversationID,
            database: database,
            storedSeal: storedSeal,
            readsRequests: !isHydrated,
            wantsSeal: wantsSeal,
            holdsEncrypted: holdsEncrypted
        )
        let running = Task { [weak self] in
            let result = await Task.detached(operation: read).value
            guard let self, self.forgetEpoch(conversationID) == epoch else { return }
            self.apply(result, to: conversationID, epoch: epoch)
            self.inFlightHydrations[conversationID] = nil
        }
        inFlightHydrations[conversationID] = running
        await running.value
    }

    /// Reads `conversationID`'s stored requests and kept-key seal into the store, holding the caller up to the pre-paint cap only when the chat isn't hydrated yet.
    func hydrateNow(_ conversationID: ConversationID) {
        guard let database else { return }
        let wantsSeal = seals[conversationID] == nil
        let holdsEncrypted = requests.values.contains { $0.chatID == conversationID && $0.hasEncryptedText }
        let isHydrated = hydratedChats.contains(conversationID)
        if isHydrated, !wantsSeal || !holdsEncrypted {
            return
        }
        // A hydrated chat only lacks its seal, so it never waits; an unhydrated one waits even with the
        // list row's read in flight, since that read can't merge until the main thread is free.
        let holdsPaint = !isHydrated && readCap > .zero
        if !holdsPaint, inFlightHydrations[conversationID] != nil, !wantsSeal {
            return
        }
        let epoch = forgetEpoch(conversationID)
        let read = Self.storedRead(
            of: conversationID,
            database: database,
            storedSeal: storedSeal,
            readsRequests: true,
            wantsSeal: wantsSeal,
            holdsEncrypted: holdsEncrypted
        )
        guard holdsPaint else {
            DispatchQueue.global(qos: .userInteractive).async { [weak self] in
                let result = read()
                Task { @MainActor [weak self] in
                    self?.apply(result, to: conversationID, epoch: epoch)
                }
            }
            return
        }
        let onTime = waitAtMost(readCap, for: read) { [weak self] late in
            self?.apply(late, to: conversationID, epoch: epoch)
        }
        if let onTime { apply(onTime, to: conversationID, epoch: epoch) }
    }

    /// A read of `conversationID`'s stored requests, unless `readsRequests` is off, and of its
    /// kept-key seal when one is wanted and a held or stored request is sealed; runs on any thread.
    private nonisolated static func storedRead(
        of conversationID: ConversationID,
        database: Database,
        storedSeal: @escaping StoredSeal,
        readsRequests: Bool,
        wantsSeal: Bool,
        holdsEncrypted: Bool
    ) -> @Sendable () -> StoredChatRead {
        {
            var stored: [GroupPaymentRequest] = []
            var previews: [PaymentRequestID: [PaymentRequestTicket.Payment]] = [:]
            var succeeded = true
            if readsRequests {
                do {
                    for row in try database.paymentRequestTickets(in: conversationID) {
                        stored.append(row.request)
                        if !row.payers.isEmpty { previews[row.request.id] = row.payers }
                    }
                } catch {
                    logger.warning("Failed to read a chat's stored payment requests", metadata: ["error": "\(error)"])
                    succeeded = false
                }
            }
            let needsSeal = wantsSeal && (holdsEncrypted || stored.contains { $0.hasEncryptedText })
            return StoredChatRead(requests: stored, previews: previews, seal: needsSeal ? storedSeal(conversationID) : nil, succeeded: succeeded)
        }
    }

    private func forgetEpoch(_ conversationID: ConversationID) -> Int {
        forgetEpochs[conversationID, default: 0]
    }

    private func apply(_ read: StoredChatRead, to conversationID: ConversationID, epoch: Int) {
        guard forgetEpoch(conversationID) == epoch else { return }
        guard database != nil else { return }
        merge(read.requests)
        for request in read.requests {
            if let preview = read.previews[request.id], requests[request.id]?.version == request.version {
                payers.restore(preview, for: request.id, version: request.version)
            }
        }
        if read.succeeded {
            hydratedChats.insert(conversationID)
        }
        if seals[conversationID] == nil, let seal = read.seal {
            seals[conversationID] = seal
        }
    }

    /// Reads the stored copy of `id` into the store, ahead of the network read.
    private func hydrate(_ id: PaymentRequestID) async {
        guard let database else { return }
        do {
            let stored = try await Task.detached { try database.paymentRequest(id: id) }.value
            if let stored { merge([stored]) }
        } catch {
            logger.warning("Failed to read a stored payment request", metadata: ["error": "\(error)"])
        }
    }

    /// Writes `requests` to the database, which keeps the greater version per request. A failure
    /// leaves the in-memory copy in place and never fails the fetch it came from.
    private func persist(_ requests: [GroupPaymentRequest]) {
        guard let database, !requests.isEmpty else { return }
        do {
            try database.upsertPaymentRequests(requests)
        } catch {
            logger.warning("Failed to store payment requests", metadata: ["error": "\(error)"])
        }
    }

    private func merge(_ incoming: [GroupPaymentRequest]) {
        for request in incoming {
            if let existing = requests[request.id] {
                let kept = GroupPaymentRequest.merged(existing: existing, incoming: request)
                if kept != existing { requests[request.id] = kept }
            } else {
                requests[request.id] = request
            }
        }
    }

    /// Applies live updates from the chat stream to the copies held, and returns the requests that need
    /// a refetch (see ``refetch(_:)``).
    ///
    /// `.created` merges like a fetched copy. `.updates` apply by version against the held copy; with no
    /// held copy they are dropped, since the request is fetched when shown.
    @discardableResult
    func apply(_ updates: [DecodedPaymentRequestUpdate]) -> [PaymentRequestID] {
        var refetch: [PaymentRequestID] = []
        for update in updates {
            switch update.change {
            case .created(let request):
                ingest([request])
            case .updates(let version, let changes):
                let changedPayers = changes.compactMap { change -> GroupPaymentRequest.Payer? in
                    if case .payerChanged(let payer) = change { return payer }
                    return nil
                }
                payers.apply(changedPayers, version: version, to: update.id)
                guard let held = requests[update.id] else { continue }
                switch held.applying(version: version, updates: changes) {
                case .ignored:
                    break
                case .applied(let applied):
                    requests[update.id] = applied
                    persist([applied])
                    persistPayers(of: update.id, version: version)
                case .refetch:
                    if !refetch.contains(update.id) { refetch.append(update.id) }
                }
            }
        }
        return refetch
    }

    /// Reads each of `ids` to reconcile a live update that couldn't be applied. A failed read keeps the
    /// held copy; the next poll retries.
    func refetch(_ ids: [PaymentRequestID]) async {
        await ids.concurrentForEach { @MainActor [self] id in
            do {
                try await self.refresh(id)
                if self.payers.isTracking(id) { try await self.refreshPayers(id) }
            } catch {
                logger.warning("Failed to refetch a payment request after a live update", metadata: ["error": "\(error)"])
            }
        }
    }

    /// Reads `conversationID`'s OPEN and RESOLVED first pages, its seal if not held yet, and each
    /// request refused when read for it. A failed read keeps what was held.
    func refreshChat(_ conversationID: ConversationID) async {
        await hydrate(conversationID)
        async let sealed: Void = loadSeal(for: conversationID)
        do {
            async let open = getChatPage(conversationID, .open, Self.openPageSize)
            async let resolved = getChatPage(conversationID, .resolved, Self.resolvedPageSize)
            ingest(try await open + resolved)
            failedChats.remove(conversationID)
        } catch {
            failedChats.insert(conversationID)
            logger.warning("Failed to read a chat's payment requests", metadata: [
                "conversationID": "\(conversationID)",
                "error": "\(error)",
            ])
        }
        await sealed
        // Taken before the failed reads retry, so one refused there isn't read twice in a refetch.
        let refused = unavailableChats.compactMap { $0.value == conversationID ? $0.key : nil }
        await failedReads.concurrentForEach { @MainActor [self] read in
            await self.fetchIfMissing(read.key, in: read.value)
        }
        await refused.concurrentForEach { @MainActor [self] id in
            await self.readRefused(id)
        }
    }

    /// Reads again each OPEN DM request held for `conversationID`. A DM request has no end time, so
    /// the OPEN page ``refreshChat(_:)`` reads doesn't list it, and nothing else brings in a payment or
    /// close made on another device or while this one was offline. A failed read keeps the held copy;
    /// the next poll tries again.
    func refreshDmRequests(_ conversationID: ConversationID) async {
        let held = requests.values
            .filter { $0.kind == .dm && $0.chatID == conversationID && $0.status == .open }
            .map(\.id)
        await held.concurrentForEach { @MainActor [self] id in
            guard self.inFlight.insert(id).inserted else { return }
            defer { self.inFlight.remove(id) }
            do {
                try await self.refresh(id, in: conversationID)
            } catch {
                logger.warning("Failed to refetch an open DM payment request", metadata: ["error": "\(error)"])
            }
        }
    }

    /// Reads a refused request again; its mark lifts only when the read succeeds.
    private func readRefused(_ id: PaymentRequestID) async {
        guard inFlight.insert(id).inserted else { return }
        defer { inFlight.remove(id) }
        do {
            try await refresh(id)
        } catch {
            logger.info("A refused payment request is still unreadable", metadata: ["error": "\(error)"])
        }
    }

    /// Whether `conversationID` still has something loading that a sooner refetch could fill: a failed
    /// section or request read, or encrypted text with no seal to open it.
    func isSettling(_ conversationID: ConversationID) -> Bool {
        if failedChats.contains(conversationID) || !failedReads.isEmpty { return true }
        guard seals[conversationID] == nil else { return false }
        return requests.values.contains { $0.chatID == conversationID && $0.hasEncryptedText }
    }

    /// Whether `id` is still loading: not read yet, or its encrypted text waits on the chat's seal.
    func isSettling(request id: PaymentRequestID) -> Bool {
        if unavailable.contains(id) { return false }
        guard let request = requests[id] else { return true }
        guard request.hasEncryptedText, let chatID = request.chatID else { return false }
        return seals[chatID] == nil
    }

    /// Reads one page of a chat's `section` for Request Money history and merges it. Returns the page's
    /// request ids in server order and the token for the next page, `nil` after the last.
    func page(
        _ conversationID: ConversationID,
        section: GroupPaymentRequest.Section,
        pageSize: Int,
        after pagingToken: Data?
    ) async throws -> (ids: [PaymentRequestID], nextPagingToken: Data?) {
        let page = try await getPage(conversationID, section, pageSize, pagingToken)
        ingest(page.requests)
        return (page.requests.map(\.id), page.nextPagingToken)
    }

    /// Reads one request, and its chat's seal if not held yet, and merges it. Returns the intent id the
    /// viewer pays under, `nil` when the viewer has no unpaid share. Throws what the read threw.
    ///
    /// A `DENIED` or `NOT_FOUND` answer marks `id` unavailable; naming the `conversationID` a card for
    /// it shows in has that chat's refetch read it again.
    @discardableResult
    func refresh(_ id: PaymentRequestID, in conversationID: ConversationID? = nil) async throws -> Data? {
        if requests[id] == nil { await hydrate(id) }
        do {
            let fetched = try await getRequest(id)
            ingest([fetched.request])
            if fetched.request.collection != nil { payers.record(caller: fetched.callerPayer, for: id) }
            if let chatID = fetched.request.chatID { await loadSeal(for: chatID) }
            return fetched.paymentIntentID
        } catch let error as ErrorGetPaymentRequest {
            switch error {
            case .denied, .notFound:
                // An insert of a held id still notifies, which would re-map the transcript on every refused retry.
                if !unavailable.contains(id) { unavailable.insert(id) }
                if let conversationID { unavailableChats[id] = conversationID }
            case .ok, .unknown, .transportFailure, .cancelled, .rejected:
                break
            }
            throw error
        }
    }

    /// Reads one request for Request details: the request, and for a collection its first page of paid
    /// payers too. Returns the split share's intent ID as ``refresh(_:)`` does. Throws what the request
    /// read threw; a failed payers read keeps the held list.
    @discardableResult
    func refreshDetails(_ id: PaymentRequestID) async throws -> Data? {
        let intentID = try await refresh(id)
        guard requests[id]?.collection != nil else { return intentID }
        do {
            try await refreshPayers(id)
        } catch {
            logger.warning("Failed to read a collection's payers", metadata: ["error": "\(error)"])
        }
        return intentID
    }

    private func refreshPayers(_ id: PaymentRequestID) async throws {
        let page = try await getPaidPayers(id, Self.payersPageSize)
        payers.record(page: page.payers, version: page.version, for: id)
        persistPayers(of: id, version: page.version)
    }

    private func persistPayers(of id: PaymentRequestID, version: UInt64) {
        guard let database, let payments = payers.payments(for: id, version: version) else { return }
        do {
            try database.storeTicketPayers(payments, for: id, version: version)
        } catch {
            logger.warning("Failed to store ticket payers", metadata: ["error": "\(error)"])
        }
    }

    /// Clears saved faces and prevents late responses from writing them back after logout.
    func prepareForLogout() {
        defer { database = nil }
        payers.forget(requests.keys)
        do {
            try database?.clearTicketPayers()
        } catch {
            logger.warning("Failed to clear ticket payers", metadata: ["error": "\(error)"])
        }
    }

    /// The intent id the viewer pays the collection `id` under. A `DENIED` or `NOT_FOUND` answer
    /// marks `id` unavailable. Throws what the read threw.
    func paymentIntentID(for id: PaymentRequestID) async throws -> Data {
        do {
            return try await getPaymentIntentID(id)
        } catch let error as ErrorGetPaymentIntentID {
            switch error {
            case .denied, .notFound:
                unavailable.insert(id)
            case .ok, .notOpen, .notAPayer, .alreadyPaid, .unknown, .transportFailure, .cancelled, .rejected:
                break
            }
            throw error
        }
    }

    /// Reads `id`, which a card in `conversationID` shows, when it isn't stored or marked unavailable
    /// yet and no read of it is already running. A refusal leaves the retry to that chat's refetch.
    func fetchIfMissing(_ id: PaymentRequestID, in conversationID: ConversationID) async {
        guard requests[id] == nil, !unavailable.contains(id), inFlight.insert(id).inserted else { return }
        defer { inFlight.remove(id) }
        do {
            try await refresh(id, in: conversationID)
            failedReads[id] = nil
        } catch {
            if unavailable.contains(id) {
                failedReads[id] = nil
            } else {
                failedReads[id] = conversationID
            }
            logger.warning("Failed to read a payment request", metadata: ["error": "\(error)"])
        }
    }
}

private extension GroupPaymentRequest {
    nonisolated var hasEncryptedText: Bool {
        if case .encrypted = text { return true }
        return false
    }
}

/// A chat's stored requests and, when their text is encrypted, the seal its kept chat key opens.
private nonisolated struct StoredChatRead: Sendable {
    let requests: [GroupPaymentRequest]
    let previews: [PaymentRequestID: [PaymentRequestTicket.Payment]]
    let seal: ChatSeal?
    let succeeded: Bool
}

/// How a payment-request widget draws in the transcript.
enum PaymentRequestCardState: Hashable, Sendable {
    /// The request is still loading: the card's frame with placeholder lines.
    case loading
    /// The request is held but its chat's seal isn't, so its title is sealed: the card with its real
    /// amounts and status, and an empty title the card draws redacted at `placeholderTitle`'s size.
    case awaitingSeal(ChatPaymentRequestContent.Card, placeholderTitle: String)
    case card(ChatPaymentRequestContent.Card)
    /// The chat's unsupported-message bubble, for the cases the spec lists.
    case unsupported
}

/// A payment request picked to show, as a sheet item.
struct PaymentRequestSelection: Identifiable, Hashable {
    let id: PaymentRequestID
}

/// What keys the chat's request poll: it restarts when the chat changes or the app returns to the foreground.
struct PaymentRequestPoll: Hashable {
    let conversationID: ConversationID?
    let isActive: Bool
}

/// What keys the details poll: it restarts when the request changes or the app returns to the foreground.
struct PaymentRequestDetailsPoll: Hashable {
    let requestID: PaymentRequestID
    let isActive: Bool
}
