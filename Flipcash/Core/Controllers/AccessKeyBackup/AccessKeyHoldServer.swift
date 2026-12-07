//
//  AccessKeyHoldServer.swift
//  Flipcash
//

import Foundation
import FlipcashCore
import FlipcashStore
import Logging

nonisolated private let logger = Logger(label: "flipcash.access-key-hold-server")

/// Answers the Access Key holds' server reads from the session's payment requests, activity feed
/// and balances.
@MainActor
final class AccessKeyHoldServer: AccessKeyHoldServing {

    private static let feedPageSize = 1024
    /// The most feed pages an end-of-hold check reads before it counts the account as funded.
    static let feedPageCap = 10

    private let session: Session
    private let database: Database
    private let flipClient: FlipClient
    private let paymentRequests: PaymentRequests
    private let coinbaseService: CoinbaseService
    private let now: () -> Date
    private let treatsAsFunded: () -> Bool

    /// Reads through `session`'s account, `database`'s activity, `paymentRequests`' requests and
    /// `coinbaseService`'s orders; `treatsAsFunded` adds a funded holding to every balance read, for
    /// the debug flag.
    init(
        session: Session,
        database: Database,
        flipClient: FlipClient,
        paymentRequests: PaymentRequests,
        coinbaseService: CoinbaseService,
        now: @escaping () -> Date = Date.init,
        treatsAsFunded: @escaping () -> Bool = { false }
    ) {
        self.session = session
        self.database = database
        self.flipClient = flipClient
        self.paymentRequests = paymentRequests
        self.coinbaseService = coinbaseService
        self.now = now
        self.treatsAsFunded = treatsAsFunded
    }

    func latestActivityID() -> PublicKey? {
        do {
            return try database.getLatestActivityID()
        } catch {
            logger.warning("Failed to read the latest activity id for an Access Key hold", metadata: ["error": "\(error)"])
            return nil
        }
    }

    func paymentStatus(for requestID: PaymentRequestID) async -> AccessKeyHoldPaymentStatus {
        let requestState = await refreshedState(of: requestID)
        let request = paymentRequests.request(requestID)
        let viewer = session.userID
        var intentStatus: AccessKeyFunding.IntentStatus?
        var payerRecordPaid = false
        if request?.collection != nil {
            intentStatus = await collectionIntentStatus(of: requestID)
            payerRecordPaid = paymentRequests.payers.hasPaid(requestID, viewer: viewer) == true
        } else if let share = request?.share(for: viewer) {
            payerRecordPaid = share.isPaid
        }
        return AccessKeyHoldPaymentStatus(
            intentStatus: intentStatus,
            payerRecordPaid: payerRecordPaid,
            requestState: requestState
        )
    }

    func feed(after cursor: PublicKey?) async -> AccessKeyHoldFeed? {
        await Self.readFeed(after: cursor, pageSize: Self.feedPageSize) { [flipClient, session] since in
            Self.feedPage(try await flipClient.fetchTransactionHistoryPage(
                owner: session.ownerKeyPair,
                pageSize: Self.feedPageSize,
                since: since
            ))
        }
    }

    func balances() async -> [AccessKeyFunding.Balance]? {
        do {
            let balances = try await session.fetchBalanceHoldings().map {
                AccessKeyFunding.Balance(quarks: $0.quarks, isTopUpToken: $0.mint == AccessKeyPaymentHolds.topUpMint)
            }
            // Outside the top-up token, so the dust floor never swallows the debug flag.
            let override = AccessKeyFunding.Balance(quarks: 1, isTopUpToken: false)
            return treatsAsFunded() ? balances + [override] : balances
        } catch {
            logger.warning("Failed to read balances for an Access Key hold", metadata: ["error": "\(error)"])
            return nil
        }
    }

    func dollarsBalance() async -> Decimal? {
        do {
            try await session.fetchBalance()
            return session.balance(for: .usdf)?.usdf.value ?? 0
        } catch {
            logger.warning("Failed to read Dollars for an Access Key hold's top-up", metadata: ["error": "\(error)"])
            return nil
        }
    }

    func topUpOrderFailed(orderID: String) async -> Bool {
        await SessionCollectionTopUpper.orderFailed(
            orderID: orderID,
            ordering: coinbaseService.coinbase,
            timeout: SessionCollectionTopUpper.orderLookupTimeout
        )
    }

    // MARK: - Private -

    private func refreshedState(of requestID: PaymentRequestID) async -> AccessKeyFunding.RequestState {
        do {
            try await paymentRequests.refresh(requestID)
        } catch let error as ErrorGetPaymentRequest {
            switch error {
            case .notFound:
                return .missing
            case .ok, .denied, .unknown, .transportFailure, .cancelled, .rejected:
                return .unknown
            }
        } catch {
            return .unknown
        }
        guard let request = paymentRequests.request(requestID) else { return .unknown }
        switch request.effectiveStatus(at: now()) {
        case .open:      return .open
        case .closed:    return .closed
        case .expired:   return .expired
        case .completed: return .completed
        case .unknown:   return .unknown
        }
    }

    private func collectionIntentStatus(of requestID: PaymentRequestID) async -> AccessKeyFunding.IntentStatus? {
        do {
            _ = try await paymentRequests.paymentIntentID(for: requestID)
            return .ok
        } catch let error as ErrorGetPaymentIntentID {
            switch error {
            case .alreadyPaid:
                return .alreadyPaid
            case .ok, .notOpen, .notAPayer, .denied, .notFound, .unknown, .transportFailure, .cancelled, .rejected:
                return nil
            }
        } catch {
            return nil
        }
    }

    /// One page of the activity feed, with the id the next page reads after.
    struct FeedPage {
        let items: [AccessKeyFunding.FeedItem]
        let lastID: PublicKey?
        /// How many notifications the server sent for this page, counting any that failed to parse.
        let notificationCount: Int

        /// A page of `items` ending at `lastID`, from `notificationCount` notifications, or as many
        /// as `items` when nil.
        init(items: [AccessKeyFunding.FeedItem], lastID: PublicKey?, notificationCount: Int? = nil) {
            self.items = items
            self.lastID = lastID
            self.notificationCount = notificationCount ?? items.count
        }
    }

    /// The feed page for a page of transaction history.
    static func feedPage(_ page: ActivityPage) -> FeedPage {
        FeedPage(
            items: page.activities.map { feedItem($0) },
            lastID: page.lastNotificationID,
            notificationCount: page.notificationCount
        )
    }

    /// Reads the feed pages after `cursor`, up to ``feedPageCap`` of them; nil means a page failed
    /// and the check stays owed.
    static func readFeed(
        after cursor: PublicKey?,
        pageSize: Int,
        fetchPage: (PublicKey?) async throws -> FeedPage
    ) async -> AccessKeyHoldFeed? {
        do {
            return try await pages(after: cursor, pageSize: pageSize, fetchPage: fetchPage)
        } catch CursorRead.rejected(let error) {
            // The server dropped the notification the cursor names; read from the start instead.
            logger.warning("Access Key hold cursor rejected, reading the whole feed", metadata: ["error": "\(error)"])
            return try? await pages(after: nil, pageSize: pageSize, fetchPage: fetchPage)
        } catch {
            logger.warning("Failed to read the activity feed for an Access Key hold", metadata: ["error": "\(error)"])
            return nil
        }
    }

    /// The stored cursor's own page was refused, as the server answers a notification it dropped.
    private enum CursorRead: Error {
        case rejected(ErrorFetchTransactionHistory)
    }

    private static func pages(
        after cursor: PublicKey?,
        pageSize: Int,
        fetchPage: (PublicKey?) async throws -> FeedPage
    ) async throws -> AccessKeyHoldFeed {
        var items: [AccessKeyFunding.FeedItem] = []
        var page = cursor
        var pagesRead = 0
        while true {
            let fetched: FeedPage
            do {
                fetched = try await fetchPage(page)
            } catch let error as ErrorFetchTransactionHistory where pagesRead == 0 && cursor != nil && rejectsCursor(error) {
                // Only the stored cursor can be dead; a later page names an id the server just sent.
                throw CursorRead.rejected(error)
            }
            pagesRead += 1
            items += fetched.items.map {
                AccessKeyFunding.FeedItem(kind: $0.kind, isCompleted: $0.isCompleted, date: $0.date, isAfterCursor: cursor != nil)
            }
            // The response carries no has-more flag or next token: a full page, counted before any
            // notification is dropped for failing to parse, may have more after its last id.
            guard fetched.notificationCount == pageSize else {
                return AccessKeyHoldFeed(items: items, cursorKnown: cursor != nil)
            }
            guard pagesRead < feedPageCap, let lastID = fetched.lastID else {
                logger.warning("Access Key hold feed read stopped before its end", metadata: [
                    "pages": "\(pagesRead)",
                    "hasLastID": "\(fetched.lastID != nil)",
                ])
                return AccessKeyHoldFeed(items: items, cursorKnown: cursor != nil, isTruncated: true)
            }
            page = lastID
        }
    }

    /// A refusal or an INTERNAL names a dead cursor; other failures say nothing about it and stay owed.
    private static func rejectsCursor(_ error: ErrorFetchTransactionHistory) -> Bool {
        switch error {
        case .rejected, .internalFailure:
            true
        case .ok, .denied, .unknown, .transportFailure, .cancelled:
            false
        }
    }

    private static func feedItem(_ activity: Activity) -> AccessKeyFunding.FeedItem {
        let kind: AccessKeyFunding.FeedKind
        switch activity.kind {
        case .received:
            kind = .received
        case .deposited:
            kind = .deposited
        case .bought:
            kind = .bought
        case .gave, .withdrew, .cashLink, .paid, .distributed, .sold, .swapped, .unknown:
            kind = .other
        }
        let isCompleted: Bool
        switch activity.state {
        case .completed:
            isCompleted = true
        case .pending, .unknown:
            isCompleted = false
        }
        return AccessKeyFunding.FeedItem(kind: kind, isCompleted: isCompleted, date: activity.date, isAfterCursor: false)
    }
}
