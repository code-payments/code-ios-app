//
//  ActivityService.swift
//  FlipchatServices
//
//  Created by Dima Bart.
//  Copyright © 2021 Code Inc. All rights reserved.
//

import Foundation
import FlipcashAPI
import GRPCCore

private let logger = Logger(label: "flipcash.activity-service")

final class ActivityService: Sendable {

    private let service: Flipcash_Activity_V1_ActivityFeed.Client<AppTransport>

    init(client: GRPCClient<AppTransport>) {
        self.service = Flipcash_Activity_V1_ActivityFeed.Client(wrapping: client)
    }

    func fetchTransactionHistory(owner: KeyPair, pageSize: Int, since cursor: PublicKey?, completion: @Sendable @escaping (Result<ActivityPage, ErrorFetchTransactionHistory>) -> Void) {
        logger.info("Fetching transaction history", metadata: [
            "owner": "\(owner.publicKey.base58)",
            "cursor": "\(cursor?.base58 ?? "nil")"
        ])

        let request = Flipcash_Activity_V1_GetPagedNotificationsRequest.with {
            $0.type = .transactionHistory
            $0.queryOptions = .with {
                $0.order    = .asc
                $0.pageSize = Int32(pageSize)
                if let cursor {
                    $0.pagingToken = .with { $0.value = cursor.data }
                }
            }
            $0.auth = owner.authFor(message: $0)
        }

        Task {
            do {
                let response = try await service.getPagedNotifications(request, options: .unaryDefault)
                let error = ErrorFetchTransactionHistory(rawValue: response.result.rawValue) ?? .unknown
                guard error == .ok else {
                    logger.error("Failed to fetch transaction history", metadata: ["owner": "\(owner.publicKey.base58)"])
                    await MainActor.run { completion(.failure(error)) }
                    return
                }
                let page = ActivityPage(response.notifications)
                logger.info("Fetched activities", metadata: [
                    "count": "\(page.activities.count)",
                    "notifications": "\(page.notificationCount)",
                ])
                await MainActor.run { completion(.success(page)) }
            } catch let error as RPCError {
                logger.error("Transaction history RPC failed", metadata: [
                    "code": "\(error.code)",
                    "message": "\(error.message)",
                    "cause": "\(String(describing: error.cause))",
                ])
                await MainActor.run { completion(.failure(.from(pagedFetchError: error))) }
            } catch {
                logger.error("Transaction history call threw", metadata: ["error": "\(error)"])
                await MainActor.run { completion(.failure(.unknown)) }
            }
        }
    }

    func fetchTransactionHistoryItemsByID(owner: KeyPair, ids: [PublicKey], completion: @Sendable @escaping (Result<[Activity], ErrorFetchTransactionHistoryItemsByID>) -> Void) {
        logger.info("Fetching transaction history items by ID", metadata: ["owner": "\(owner.publicKey.base58)"])

        let request = Flipcash_Activity_V1_GetBatchNotificationsRequest.with {
            $0.ids = ids.map { id in .with { $0.value = id.data } }
            $0.auth = owner.authFor(message: $0)
        }

        Task {
            do {
                let response = try await service.getBatchNotifications(request, options: .unaryDefault)
                let error = ErrorFetchTransactionHistoryItemsByID(rawValue: response.result.rawValue) ?? .unknown
                guard error == .ok else {
                    logger.error("Failed to fetch transaction history items", metadata: ["owner": "\(owner.publicKey.base58)"])
                    await MainActor.run { completion(.failure(error)) }
                    return
                }
                let activities = response.notifications.compactMap {
                    do {
                        return try Activity($0)
                    } catch {
                        logger.error("Failed to parse activity", metadata: ["error": "\(error)"])
                        return nil
                    }
                }
                logger.info("Fetched activities by ID", metadata: ["count": "\(activities.count)"])
                await MainActor.run { completion(.success(activities)) }
            } catch let error as RPCError {
                logger.error("Transaction history batch RPC failed", metadata: [
                    "code": "\(error.code)",
                    "message": "\(error.message)",
                    "cause": "\(String(describing: error.cause))",
                ])
                await MainActor.run { completion(.failure(.from(transportError: error))) }
            } catch {
                logger.error("Transaction history batch call threw", metadata: ["error": "\(error)"])
                await MainActor.run { completion(.failure(.unknown)) }
            }
        }
    }
}

// MARK: - Errors -

public enum ErrorFetchTransactionHistory: Int, Error {
    case ok
    case denied
    case unknown          = -1
    case transportFailure = -2
    case cancelled = -3
    case rejected = -4
    /// The server failed the call with INTERNAL, as it answers a paging token naming a dropped notification.
    case internalFailure = -5
}

public enum ErrorFetchTransactionHistoryItemsByID: Int, Error {
    case ok
    case denied
    case notFound
    case unknown          = -1
    case transportFailure = -2
    case cancelled = -3
    case rejected = -4
}

extension ErrorFetchTransactionHistory {
    /// Whether a failed paged fetch should be retried from the start of
    /// history. A stored paging cursor names a notification the server can
    /// later drop, and it rejects the dead token with a server-side failure
    /// rather than ignoring it — leaving a delta sync permanently stuck
    /// unless it starts over with no cursor.
    public var warrantsFullResync: Bool {
        switch self {
        case .unknown, .rejected, .internalFailure:
            true
        case .ok, .denied, .transportFailure, .cancelled:
            false
        }
    }

    /// Classifies a failed paged-history RPC, keeping INTERNAL apart from other anomalies.
    public static func from(pagedFetchError error: RPCError) -> Self {
        error.code == .internalError ? .internalFailure : .from(transportError: error)
    }
}

extension ErrorFetchTransactionHistory: ServerError, TransportClassifiableError {
    public var reportingLevel: ErrorReportingLevel {
        switch self {
        case .ok, .transportFailure: .suppressed
        case .cancelled: .info
        case .denied: .info
        case .unknown, .rejected, .internalFailure: .error
        }
    }
}

extension ErrorFetchTransactionHistoryItemsByID: ServerError, TransportClassifiableError {
    public var reportingLevel: ErrorReportingLevel {
        switch self {
        case .ok, .transportFailure: .suppressed
        case .cancelled: .info
        case .denied, .notFound: .info
        case .unknown, .rejected: .error
        }
    }
}

/// One page of transaction history, with the paging facts taken from what the server sent.
public struct ActivityPage: Sendable {
    /// The notifications that parsed; one that fails to parse is dropped.
    public let activities: [Activity]
    /// How many notifications the server sent, counting any that failed to parse.
    public let notificationCount: Int
    /// The id of the last notification the server sent, which the next page reads after.
    public let lastNotificationID: PublicKey?

    /// A page of `activities` from a response of `notificationCount` notifications ending at
    /// `lastNotificationID`.
    public init(activities: [Activity], notificationCount: Int, lastNotificationID: PublicKey?) {
        self.activities = activities
        self.notificationCount = notificationCount
        self.lastNotificationID = lastNotificationID
    }

    /// The page for a response's `notifications`, dropping any that fail to parse.
    init(_ notifications: [Flipcash_Activity_V1_Notification]) {
        let activities = notifications.compactMap { notification -> Activity? in
            do {
                return try Activity(notification)
            } catch {
                logger.error("Failed to parse activity", metadata: ["error": "\(error)"])
                return nil
            }
        }
        self.init(
            activities: activities,
            notificationCount: notifications.count,
            lastNotificationID: notifications.last.flatMap { try? PublicKey($0.id.value) }
        )
    }
}
