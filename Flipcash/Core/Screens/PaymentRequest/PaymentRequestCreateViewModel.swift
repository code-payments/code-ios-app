//
//  PaymentRequestCreateViewModel.swift
//  Flipcash
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Foundation
import FlipcashCore
import FlipcashUI

private let logger = Logger(label: "flipcash.payment-request-create")

/// A new request in a private group or a tip DM: the amount, then the create call and the
/// widget that puts it in the chat.
@MainActor
@Observable
final class PaymentRequestCreateViewModel {

    enum Outcome: Equatable {
        /// The request exists. Its chat message either went out or sits failed in the transcript,
        /// where a tap retries it; the deck shows the request either way.
        case sent
        case failed(DialogCopy)
    }

    /// The title and body of an alert raised by a failed create.
    struct DialogCopy: Equatable {
        let title: String
        let subtitle: String
    }

    var enteredAmount: String = ""
    private(set) var isSending = false

    let conversationID: ConversationID
    /// Who the request asks: the group's members, or the DM's other member.
    let audience: PaymentRequestAudience

    /// One key per confirm: every retry of the same send reuses it, so the server creates one request.
    @ObservationIgnored private var idempotencyKey: Data?
    /// The amount ``idempotencyKey`` was made for. An edited amount is a different request, so it gets a
    /// new key: reusing the old one after a failed create could return the old amount's request.
    @ObservationIgnored private var keyedAmount: FiatAmount?
    /// The request a confirm created, kept so a retry only resends the message.
    @ObservationIgnored private var created: GroupPaymentRequest?

    @ObservationIgnored private let ratesController: RatesController
    @ObservationIgnored private let conversationController: ConversationController
    @ObservationIgnored private let requests: PaymentRequests
    @ObservationIgnored private let amountValidator = AmountValidator()

    convenience init(sessionContainer: SessionContainer, conversationID: ConversationID, audience: PaymentRequestAudience) {
        self.init(
            ratesController: sessionContainer.ratesController,
            conversationController: sessionContainer.conversationController,
            requests: sessionContainer.paymentRequests,
            conversationID: conversationID,
            audience: audience
        )
    }

    init(
        ratesController: RatesController,
        conversationController: ConversationController,
        requests: PaymentRequests,
        conversationID: ConversationID,
        audience: PaymentRequestAudience
    ) {
        self.ratesController = ratesController
        self.conversationController = conversationController
        self.requests = requests
        self.conversationID = conversationID
        self.audience = audience
    }

    // MARK: - Amount -

    /// The amount each selected person is asked for, in the display currency; nil at zero.
    var amount: FiatAmount? {
        guard let value = amountValidator.validate(enteredAmount), value > 0 else { return nil }
        return FiatAmount(value: value, currency: ratesController.balanceCurrency)
    }

    var canContinue: Bool { amount != nil }

    // MARK: - Send -

    /// Called when the confirm sheet opens; the key it makes lives until a send succeeds or the amount
    /// changes.
    func prepareConfirm() {
        if idempotencyKey == nil || keyedAmount != amount {
            idempotencyKey = Data((0..<16).map { _ in UInt8.random(in: .min ... .max) })
            keyedAmount = amount
        }
    }

    /// Creates a collection of ``amount`` from each member who pays (in a DM, the other member), with
    /// no text and no deadline, and posts it to the chat. A retry after a failed post reuses the
    /// created request.
    func sendCollection() async -> Outcome {
        guard let amount else { return .failed(Self.genericError) }
        prepareConfirm()
        guard let idempotencyKey else { return .failed(Self.genericError) }
        isSending = true
        defer { isSending = false }

        let analyticsAmount: FiatAmount? = switch audience {
        case .group:       nil
        case .counterpart: amount
        }

        let request: GroupPaymentRequest
        if let created {
            request = created
        } else {
            do {
                request = try await requests.create(idempotencyKey: idempotencyKey, kind: audience.kind, in: conversationID, collection: Self.collection(asking: amount))
                created = request
                Analytics.paymentRequestCreated(
                    payerCount: payerCount,
                    amount: analyticsAmount,
                    error: nil,
                    requestID: request.id,
                    chatID: conversationID,
                    chat: chatKind
                )
            } catch let error as ErrorCreatePaymentRequest {
                Analytics.paymentRequestCreated(
                    payerCount: payerCount,
                    amount: analyticsAmount,
                    error: error,
                    requestID: nil,
                    chatID: conversationID,
                    chat: chatKind
                )
                return .failed(alert(for: error))
            } catch {
                Analytics.paymentRequestCreated(
                    payerCount: payerCount,
                    amount: analyticsAmount,
                    error: error,
                    requestID: nil,
                    chatID: conversationID,
                    chat: chatKind
                )
                ErrorReporting.captureError(error, reason: "Failed to create payment request")
                return .failed(Self.genericError)
            }
        }

        await conversationController.sendPaymentRequest(request.id, in: conversationID)
        finish()
        return .sent
    }

    /// The collection Send Request creates: `amount` from each member who pays, rounded half-up to
    /// the currency's smallest unit (the server refuses anything finer), with no text and no deadline.
    nonisolated static func collection(asking amount: FiatAmount) -> GroupPaymentRequest.Collection {
        GroupPaymentRequest.Collection(
            text: nil,
            currency: amount.currency.rawValue.lowercased(),
            endsAt: nil,
            paymentAmount: .fixed(.init(nativeAmount: amount.roundedToSmallestUnit().value.doubleValue))
        )
    }

    /// A finished confirm: the next one, if the flow is reused, is a new request.
    private func finish() {
        idempotencyKey = nil
        keyedAmount = nil
        created = nil
    }

    private var payerCount: Int {
        switch audience {
        case .group:       0
        case .counterpart: 1
        }
    }

    private var chatKind: ChatKind {
        switch audience {
        case .counterpart:
            return .dm
        case .group:
            if let conversation = conversationController.conversation(withID: conversationID), !conversation.isPrivate {
                return .community
            }
            return .privateGroup
        }
    }

    private func alert(for error: ErrorCreatePaymentRequest) -> DialogCopy {
        switch error {
        case .denied:
            return DialogCopy(title: "Can't Send Request", subtitle: audience.deniedBody)
        case .invalidCurrency:
            return DialogCopy(title: "Can't Send Request", subtitle: "Requests aren't available in this currency yet.")
        // The keypad holds a collection's amount to the currency's decimals and above zero, and a
        // collection has no deadline, shares or text, so these are unexpected.
        case .chatNotSupported, .encryptionNotAllowed, .encryptionRequired, .textModerated, .invalidAmount, .invalidEndsAt, .invalidShares, .unknown, .rejected:
            logger.error("Payment request create was refused", metadata: ["result": "\(error)", "kind": "\(audience.kind)"])
            ErrorReporting.captureError(error, reason: "Payment request create was refused")
            return Self.genericError
        case .transportFailure, .cancelled:
            return Self.networkError
        }
    }

    static let genericError = DialogCopy(title: "Something Went Wrong", subtitle: "Please try again later")
    static let networkError = DialogCopy(title: "No Connection", subtitle: "Check your connection and try again.")
}
