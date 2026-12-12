//
//  PaymentRequestService.swift
//  FlipcashCore
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Foundation
import FlipcashAPI
import GRPCCore

private let logger = Logger(label: "flipcash.payment-request-service")

final class PaymentRequestService: Sendable {

    private let service: Flipcash_Paymentrequest_V1_PaymentRequest.Client<AppTransport>

    init(client: GRPCClient<AppTransport>) {
        self.service = Flipcash_Paymentrequest_V1_PaymentRequest.Client(wrapping: client)
    }

    struct Fetched: Sendable {
        let request: GroupPaymentRequest
        /// The intent id the caller's share payment must use; set only for a caller holding an unpaid
        /// share of a split. The contract keeps it for splits only and never sets it for a collection,
        /// whose intent id comes from ``PaymentRequestService/getPaymentIntentID(owner:id:completion:)``.
        let paymentIntentID: Data?
        /// The caller's own part in the request, when they have one.
        let callerPayer: GroupPaymentRequest.Payer?
    }

    struct ChatPage: Sendable {
        let requests: [GroupPaymentRequest]
        let pagingToken: Data
        let hasMore: Bool
    }

    struct PayersPage: Sendable {
        let payers: [GroupPaymentRequest.Payer]
        let pagingToken: Data
        let hasMore: Bool
        /// The request's version this page was read at.
        let version: UInt64
    }

    /// Creates a split in a group chat. `idempotencyKey` is reused across retries; a retry returns
    /// the original request. `.textModerated` carries the category the server flagged.
    func createPaymentRequest(owner: KeyPair, idempotencyKey: Data, chatID: ConversationID, split: GroupPaymentRequest.Split, completion: @Sendable @escaping (Result<GroupPaymentRequest, ErrorCreatePaymentRequest>) -> Void) {
        let kind = Flipcash_Paymentrequest_V1_CreatePaymentRequestRequest.OneOf_Kind.groupChat(.with {
            $0.chatID = chatID.proto
            $0.split = split.proto
        })
        createPaymentRequest(owner: owner, idempotencyKey: idempotencyKey, kind: kind, completion: completion)
    }

    /// Creates a collection in the chat `chatID`, a group chat or a DM as `kind` says.
    /// `idempotencyKey` is reused across retries; a retry returns the original request.
    func createPaymentRequest(owner: KeyPair, idempotencyKey: Data, kind: GroupPaymentRequest.Kind, chatID: ConversationID, collection: GroupPaymentRequest.Collection, completion: @Sendable @escaping (Result<GroupPaymentRequest, ErrorCreatePaymentRequest>) -> Void) {
        createPaymentRequest(
            owner: owner,
            idempotencyKey: idempotencyKey,
            kind: Self.collectionKind(kind, chatID: chatID, collection: collection),
            completion: completion
        )
    }

    /// The `kind` arm of `CreatePaymentRequest` for a collection in `chatID`: `group_chat` for a group,
    /// `dm` for a DM. Only one arm is ever set.
    static func collectionKind(_ kind: GroupPaymentRequest.Kind, chatID: ConversationID, collection: GroupPaymentRequest.Collection) -> Flipcash_Paymentrequest_V1_CreatePaymentRequestRequest.OneOf_Kind {
        switch kind {
        case .groupChat:
            .groupChat(.with {
                $0.chatID = chatID.proto
                $0.collection = collection.proto
            })
        case .dm:
            .dm(.with {
                $0.chatID = chatID.proto
                $0.collection = collection.proto
            })
        }
    }

    private func createPaymentRequest(owner: KeyPair, idempotencyKey: Data, kind: Flipcash_Paymentrequest_V1_CreatePaymentRequestRequest.OneOf_Kind, completion: @Sendable @escaping (Result<GroupPaymentRequest, ErrorCreatePaymentRequest>) -> Void) {
        let request = Flipcash_Paymentrequest_V1_CreatePaymentRequestRequest.with {
            $0.idempotencyKey = .with { $0.value = idempotencyKey }
            $0.kind = kind
            $0.auth = owner.authFor(message: $0)
        }

        Task {
            do {
                let response = try await service.createPaymentRequest(request, options: .unaryDefault)
                guard response.result == .ok else {
                    logger.error("Failed to create payment request", metadata: ["result": "\(response.result.rawValue)"])
                    await MainActor.run { completion(.failure(ErrorCreatePaymentRequest(response.result, flaggedCategory: response.flaggedCategory))) }
                    return
                }
                guard let created = GroupPaymentRequest(response.paymentRequest) else {
                    logger.error("Created payment request was malformed")
                    await MainActor.run { completion(.failure(.unknown)) }
                    return
                }
                await MainActor.run { completion(.success(created)) }
            } catch let error as RPCError {
                await MainActor.run { completion(.failure(.from(transportError: error))) }
            } catch {
                await MainActor.run { completion(.failure(.unknown)) }
            }
        }
    }

    func getPaymentRequest(owner: KeyPair, id: PaymentRequestID, timeout: Duration = .seconds(15), completion: @Sendable @escaping (Result<Fetched, ErrorGetPaymentRequest>) -> Void) {
        let request = Flipcash_Paymentrequest_V1_GetPaymentRequestRequest.with {
            $0.paymentRequestID = id.proto
            $0.auth = owner.authFor(message: $0)
        }

        Task {
            do {
                let response = try await service.getPaymentRequest(request, options: .unaryDefault(timeout: timeout))
                let error = ErrorGetPaymentRequest(rawValue: response.result.rawValue) ?? .unknown
                guard error == .ok else {
                    logger.error("Failed to fetch payment request", metadata: ["error": "\(error)"])
                    await MainActor.run { completion(.failure(error)) }
                    return
                }
                guard let result = Fetched(response) else {
                    logger.error("Fetched payment request was malformed")
                    await MainActor.run { completion(.failure(.unknown)) }
                    return
                }
                await MainActor.run { completion(.success(result)) }
            } catch let error as RPCError {
                await MainActor.run { completion(.failure(.from(transportError: error))) }
            } catch {
                await MainActor.run { completion(.failure(.unknown)) }
            }
        }
    }

    /// The intent id the caller pays `id` under, issued when they start to pay. It is the only source
    /// of a collection's intent id. Every retry of one payment reuses it, so the server takes the
    /// payment at most once.
    func getPaymentIntentID(owner: KeyPair, id: PaymentRequestID, completion: @Sendable @escaping (Result<Data, ErrorGetPaymentIntentID>) -> Void) {
        let request = Flipcash_Paymentrequest_V1_GetPaymentIntentIdRequest.with {
            $0.paymentRequestID = id.proto
            $0.auth = owner.authFor(message: $0)
        }

        Task {
            do {
                let response = try await service.getPaymentIntentId(request, options: .unaryDefault)
                let error = ErrorGetPaymentIntentID(rawValue: response.result.rawValue) ?? .unknown
                guard error == .ok, response.hasPaymentIntentID else {
                    logger.error("Failed to get payment request intent id", metadata: ["error": "\(error)"])
                    await MainActor.run { completion(.failure(error == .ok ? .unknown : error)) }
                    return
                }
                let intentID = response.paymentIntentID.value
                await MainActor.run { completion(.success(intentID)) }
            } catch let error as RPCError {
                await MainActor.run { completion(.failure(.from(transportError: error))) }
            } catch {
                await MainActor.run { completion(.failure(.unknown)) }
            }
        }
    }

    /// One page of `id`'s payers in `section`.
    func getPayers(owner: KeyPair, id: PaymentRequestID, section: GroupPaymentRequest.PayerSection, pageSize: Int = 100, pagingToken: Data?, completion: @Sendable @escaping (Result<PayersPage, ErrorGetPayers>) -> Void) {
        let request = Flipcash_Paymentrequest_V1_GetPayersRequest.with {
            $0.paymentRequestID = id.proto
            $0.section = section.proto
            $0.queryOptions = .with {
                $0.pageSize = Int32(pageSize)
                if let pagingToken {
                    $0.pagingToken = .with { $0.value = pagingToken }
                }
            }
            $0.auth = owner.authFor(message: $0)
        }

        Task {
            do {
                let response = try await service.getPayers(request, options: .unaryDefault)
                let error = ErrorGetPayers(rawValue: response.result.rawValue) ?? .unknown
                guard error == .ok else {
                    logger.error("Failed to fetch payment request payers", metadata: ["error": "\(error)"])
                    await MainActor.run { completion(.failure(error)) }
                    return
                }
                let page = PayersPage(
                    payers: response.payers.map(GroupPaymentRequest.Payer.init),
                    pagingToken: response.pagingToken.value,
                    hasMore: response.hasMore_p,
                    version: response.version
                )
                await MainActor.run { completion(.success(page)) }
            } catch let error as RPCError {
                await MainActor.run { completion(.failure(.from(transportError: error))) }
            } catch {
                await MainActor.run { completion(.failure(.unknown)) }
            }
        }
    }

    func getChatPaymentRequests(owner: KeyPair, conversationID: ConversationID, section: GroupPaymentRequest.Section, pageSize: Int = 50, pagingToken: Data?, completion: @Sendable @escaping (Result<ChatPage, ErrorGetChatPaymentRequests>) -> Void) {
        let request = Flipcash_Paymentrequest_V1_GetChatPaymentRequestsRequest.with {
            $0.chatID = conversationID.proto
            $0.section = section.proto
            $0.queryOptions = .with {
                $0.pageSize = Int32(pageSize)
                if let pagingToken {
                    $0.pagingToken = .with { $0.value = pagingToken }
                }
            }
            $0.auth = owner.authFor(message: $0)
        }

        Task {
            do {
                let response = try await service.getChatPaymentRequests(request, options: .unaryDefault)
                let error = ErrorGetChatPaymentRequests(rawValue: response.result.rawValue) ?? .unknown
                guard error == .ok else {
                    logger.error("Failed to fetch chat payment requests", metadata: ["error": "\(error)"])
                    await MainActor.run { completion(.failure(error)) }
                    return
                }
                let page = ChatPage(
                    requests: response.paymentRequests.compactMap(GroupPaymentRequest.init),
                    pagingToken: response.pagingToken.value,
                    hasMore: response.hasMore_p
                )
                await MainActor.run { completion(.success(page)) }
            } catch let error as RPCError {
                await MainActor.run { completion(.failure(.from(transportError: error))) }
            } catch {
                await MainActor.run { completion(.failure(.unknown)) }
            }
        }
    }

    /// Closes an open request. Creator only.
    func closePaymentRequest(owner: KeyPair, id: PaymentRequestID, completion: @Sendable @escaping (Result<GroupPaymentRequest, ErrorClosePaymentRequest>) -> Void) {
        let request = Flipcash_Paymentrequest_V1_ClosePaymentRequestRequest.with {
            $0.paymentRequestID = id.proto
            $0.auth = owner.authFor(message: $0)
        }

        Task {
            do {
                let response = try await service.closePaymentRequest(request, options: .unaryDefault)
                let error = ErrorClosePaymentRequest(rawValue: response.result.rawValue) ?? .unknown
                guard error == .ok, let closed = GroupPaymentRequest(response.paymentRequest) else {
                    logger.error("Failed to close payment request", metadata: ["error": "\(error)"])
                    await MainActor.run { completion(.failure(error == .ok ? .unknown : error)) }
                    return
                }
                await MainActor.run { completion(.success(closed)) }
            } catch let error as RPCError {
                await MainActor.run { completion(.failure(.from(transportError: error))) }
            } catch {
                await MainActor.run { completion(.failure(.unknown)) }
            }
        }
    }

    /// Marks `userID`'s share paid out of band. Creator only.
    func markPaid(owner: KeyPair, id: PaymentRequestID, userID: UserID, completion: @Sendable @escaping (Result<GroupPaymentRequest, ErrorMarkPaid>) -> Void) {
        let request = Flipcash_Paymentrequest_V1_MarkPaidRequest.with {
            $0.paymentRequestID = id.proto
            $0.userID = userID.proto
            $0.auth = owner.authFor(message: $0)
        }

        Task {
            do {
                let response = try await service.markPaid(request, options: .unaryDefault)
                let error = ErrorMarkPaid(rawValue: response.result.rawValue) ?? .unknown
                guard error == .ok, let updated = GroupPaymentRequest(response.paymentRequest) else {
                    logger.error("Failed to mark payment request share paid", metadata: ["error": "\(error)"])
                    await MainActor.run { completion(.failure(error == .ok ? .unknown : error)) }
                    return
                }
                await MainActor.run { completion(.success(updated)) }
            } catch let error as RPCError {
                await MainActor.run { completion(.failure(.from(transportError: error))) }
            } catch {
                await MainActor.run { completion(.failure(.unknown)) }
            }
        }
    }
}

extension PaymentRequestService.Fetched {
    /// The request, intent id and caller's payer an OK response carries; nil when its request is malformed.
    init?(_ response: Flipcash_Paymentrequest_V1_GetPaymentRequestResponse) {
        guard let request = GroupPaymentRequest(response.paymentRequest) else { return nil }
        self.init(
            request: request,
            paymentIntentID: response.hasPaymentIntentID ? response.paymentIntentID.value : nil,
            callerPayer: response.hasCallerPayer ? GroupPaymentRequest.Payer(response.callerPayer) : nil
        )
    }
}

// MARK: - Errors -

/// Associated-value error, modelled on ``ErrorEditChat``, so `.textModerated` can carry the
/// `flaggedCategory` the server reports. Mapped explicitly from `CreatePaymentRequestResponse.Result`;
/// there is no `.ok` case.
public enum ErrorCreatePaymentRequest: Error, Sendable, Equatable {
    case denied
    case chatNotSupported
    case encryptionNotAllowed
    case encryptionRequired
    case invalidEndsAt
    case invalidShares
    case invalidCurrency
    case textModerated(Flipcash_Moderation_V1_FlaggedCategory)
    /// A collection's payment amount is not a whole number, at least one, of the currency's smallest unit.
    case invalidAmount
    case unknown
    case transportFailure
    case cancelled
    case rejected
}

extension ErrorCreatePaymentRequest {
    init(_ result: Flipcash_Paymentrequest_V1_CreatePaymentRequestResponse.Result, flaggedCategory: Flipcash_Moderation_V1_FlaggedCategory) {
        switch result {
        case .ok:                   self = .unknown
        case .denied:               self = .denied
        case .chatNotSupported:     self = .chatNotSupported
        case .encryptionNotAllowed: self = .encryptionNotAllowed
        case .encryptionRequired:   self = .encryptionRequired
        case .invalidEndsAt:        self = .invalidEndsAt
        case .invalidShares:        self = .invalidShares
        case .invalidCurrency:      self = .invalidCurrency
        case .textModerated:        self = .textModerated(flaggedCategory)
        case .invalidAmount:        self = .invalidAmount
        case .UNRECOGNIZED:         self = .unknown
        }
    }
}

extension ErrorCreatePaymentRequest: ServerError, TransportClassifiableError {
    public var reportingLevel: ErrorReportingLevel {
        switch self {
        case .transportFailure: .suppressed
        case .cancelled: .info
        case .denied, .chatNotSupported, .encryptionNotAllowed, .encryptionRequired, .invalidEndsAt, .invalidShares, .invalidCurrency, .textModerated, .invalidAmount: .info
        case .unknown, .rejected: .error
        }
    }
}

public enum ErrorGetPaymentRequest: Int, Error {
    case ok
    case denied
    case notFound
    case unknown          = -1
    case transportFailure = -2
    case cancelled = -3
    case rejected = -4
}

public enum ErrorGetChatPaymentRequests: Int, Error {
    case ok
    case denied
    case notFound
    case unknown          = -1
    case transportFailure = -2
    case cancelled = -3
    case rejected = -4
}

public enum ErrorClosePaymentRequest: Int, Error {
    case ok
    case denied
    case notFound
    case unknown          = -1
    case transportFailure = -2
    case cancelled = -3
    case rejected = -4
}

public enum ErrorMarkPaid: Int, Error {
    case ok
    case denied
    case notFound
    case notOpen
    case notAShare
    case unknown          = -1
    case transportFailure = -2
    case cancelled = -3
    case rejected = -4
}

public enum ErrorGetPaymentIntentID: Int, Error {
    case ok
    case denied
    case notFound
    case notOpen
    case notAPayer
    case alreadyPaid
    case unknown          = -1
    case transportFailure = -2
    case cancelled = -3
    case rejected = -4
}

public enum ErrorGetPayers: Int, Error {
    case ok
    case denied
    case notFound
    case unknown          = -1
    case transportFailure = -2
    case cancelled = -3
    case rejected = -4
}

extension ErrorGetPaymentRequest: ServerError, TransportClassifiableError {
    public var reportingLevel: ErrorReportingLevel {
        switch self {
        case .ok, .transportFailure: .suppressed
        case .cancelled: .info
        case .denied, .notFound: .info
        case .unknown, .rejected: .error
        }
    }
}

extension ErrorGetChatPaymentRequests: ServerError, TransportClassifiableError {
    public var reportingLevel: ErrorReportingLevel {
        switch self {
        case .ok, .transportFailure: .suppressed
        case .cancelled: .info
        case .denied, .notFound: .info
        case .unknown, .rejected: .error
        }
    }
}

extension ErrorClosePaymentRequest: ServerError, TransportClassifiableError {
    public var reportingLevel: ErrorReportingLevel {
        switch self {
        case .ok, .transportFailure: .suppressed
        case .cancelled: .info
        case .denied, .notFound: .info
        case .unknown, .rejected: .error
        }
    }
}

extension ErrorMarkPaid: ServerError, TransportClassifiableError {
    public var reportingLevel: ErrorReportingLevel {
        switch self {
        case .ok, .transportFailure: .suppressed
        case .cancelled: .info
        case .denied, .notFound, .notOpen, .notAShare: .info
        case .unknown, .rejected: .error
        }
    }
}

extension ErrorGetPaymentIntentID: ServerError, TransportClassifiableError {
    public var reportingLevel: ErrorReportingLevel {
        switch self {
        case .ok, .transportFailure: .suppressed
        case .cancelled: .info
        case .denied, .notFound, .notOpen, .notAPayer, .alreadyPaid: .info
        case .unknown, .rejected: .error
        }
    }
}

extension ErrorGetPayers: ServerError, TransportClassifiableError {
    public var reportingLevel: ErrorReportingLevel {
        switch self {
        case .ok, .transportFailure: .suppressed
        case .cancelled: .info
        case .denied, .notFound: .info
        case .unknown, .rejected: .error
        }
    }
}
