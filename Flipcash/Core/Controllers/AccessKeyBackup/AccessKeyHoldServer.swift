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
        do {
            return try await readFeed(after: cursor)
        } catch let error as ErrorFetchTransactionHistory where cursor != nil && error.warrantsFullResync {
            // The server dropped the notification the cursor names; read from the start instead.
            logger.warning("Access Key hold cursor rejected, reading the whole feed", metadata: ["error": "\(error)"])
            return try? await readFeed(after: nil)
        } catch {
            logger.warning("Failed to read the activity feed for an Access Key hold", metadata: ["error": "\(error)"])
            return nil
        }
    }

    func balances() async -> [UInt64]? {
        do {
            let quarks = try await session.fetchBalanceQuarks()
            return treatsAsFunded() ? quarks + [1] : quarks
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

    private func readFeed(after cursor: PublicKey?) async throws -> AccessKeyHoldFeed {
        var items: [AccessKeyFunding.FeedItem] = []
        var page = cursor
        var hasMore = true
        while hasMore {
            let activities = try await flipClient.fetchTransactionHistory(
                owner: session.ownerKeyPair,
                pageSize: Self.feedPageSize,
                since: page
            )
            items += activities.map { Self.feedItem($0, isAfterCursor: cursor != nil) }
            page = activities.last?.id ?? page
            hasMore = activities.count == Self.feedPageSize
        }
        return AccessKeyHoldFeed(items: items, cursorKnown: cursor != nil)
    }

    private static func feedItem(_ activity: Activity, isAfterCursor: Bool) -> AccessKeyFunding.FeedItem {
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
        return AccessKeyFunding.FeedItem(kind: kind, isCompleted: isCompleted, date: activity.date, isAfterCursor: isAfterCursor)
    }
}
