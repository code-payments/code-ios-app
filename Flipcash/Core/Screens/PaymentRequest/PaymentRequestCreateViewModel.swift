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
    /// What the requester typed for the title; a group request sends it sealed, a DM request has none.
    var enteredTitle: String = ""
    private(set) var isSending = false

    let conversationID: ConversationID
    /// Who the request asks: the group's members, or the DM's other member.
    let audience: PaymentRequestAudience

    /// One key per confirm: every retry of the same send reuses it, so the server creates one request.
    @ObservationIgnored private var idempotencyKey: Data?
    /// The amount ``idempotencyKey`` was made for. An edited amount is a different request, so it gets a
    /// new key: reusing the old one after a failed create could return the old amount's request.
    @ObservationIgnored private var keyedAmount: FiatAmount?
    /// The title ``idempotencyKey`` was made for, for the same reason as ``keyedAmount``.
    @ObservationIgnored private var keyedTitle: String?
    /// The sealed title the create sends, with the key it was sealed for. A seal draws a fresh nonce, so
    /// a retry under the same key reuses this instead of sealing again; under any other key it is stale.
    @ObservationIgnored private var sealedTitle: (key: Data, text: GroupPaymentRequest.Text)?
    /// The request a confirm created, kept so a retry only resends the message.
    @ObservationIgnored private var created: GroupPaymentRequest?
    /// The request the last send posted, so a landing reported afterwards finds its notification hold.
    @ObservationIgnored private var sentRequestID: PaymentRequestID?
    /// Whether the ticket's landing already ended (or was abandoned) for the send under way.
    @ObservationIgnored private var landingSettled = false

    @ObservationIgnored private let ratesController: RatesController
    @ObservationIgnored private let conversationController: ConversationController
    @ObservationIgnored private let requests: PaymentRequests
    @ObservationIgnored private let amountValidator = AmountValidator()
    @ObservationIgnored private let titleValidator = PaymentRequestTitleValidator()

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

    // MARK: - Title -

    /// Whether the request carries a title: a group's does, a DM has no group key to seal one with.
    var asksForTitle: Bool {
        switch audience {
        case .group:       true
        case .counterpart: false
        }
    }

    /// ``enteredTitle`` trimmed, nil while it is empty or past the title's 100 scalars.
    var title: String? { titleValidator.validate(enteredTitle) }

    /// Whether the title step can go on: a DM has none to fill, a group's must validate.
    var canContinueFromTitle: Bool { !asksForTitle || title != nil }

    // MARK: - Send -

    /// Called when the confirm sheet opens; the key it makes lives until a send succeeds or the amount
    /// changes.
    func prepareConfirm() {
        let titleForKey = asksForTitle ? title : nil
        if idempotencyKey == nil || keyedAmount != amount || keyedTitle != titleForKey {
            idempotencyKey = Data((0..<16).map { _ in UInt8.random(in: .min ... .max) })
            keyedAmount = amount
            keyedTitle = titleForKey
            sealedTitle = nil
            created = nil
        }
    }

    /// Creates a collection of ``amount`` from each member who pays (in a DM, the other member), with
    /// no deadline, and posts it to the chat. A group's carries ``title`` sealed with the chat key; a
    /// DM's has no text. A retry after a failed post reuses the created request.
    ///
    /// - Parameter awaitsLanding: the sender's ticket will fly to the posted row, and report
    ///   ``landingDidSettle()`` when it is done; the chat's one-time notification ask waits for that.
    func sendCollection(awaitsLanding: Bool = false) async -> Outcome {
        guard let amount else { return .failed(Self.genericError) }
        prepareConfirm()
        guard let idempotencyKey else { return .failed(Self.genericError) }
        isSending = true
        defer { isSending = false }
        landingSettled = false
        sentRequestID = nil

        let analyticsAmount: FiatAmount? = switch audience {
        case .group:       nil
        case .counterpart: amount
        }

        let request: GroupPaymentRequest
        if let created {
            request = created
        } else {
            let text: GroupPaymentRequest.Text?
            switch await sealedText(for: idempotencyKey) {
            case .sealed(let sealed): text = sealed
            case .failed(let copy):   return .failed(copy)
            }
            do {
                request = try await requests.create(idempotencyKey: idempotencyKey, kind: audience.kind, in: conversationID, collection: Self.collection(asking: amount, text: text))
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

        sentRequestID = request.id
        // A landing that ended before the post began (the tray closed first) has nothing left to wait for.
        await conversationController.sendPaymentRequest(request.id, in: conversationID, awaitsLanding: awaitsLanding && !landingSettled)
        finish()
        return .sent
    }

    /// The ticket's landing is over: the row is fully shown, or there was nothing to land on.
    func landingDidSettle() {
        landingSettled = true
        if let sentRequestID {
            conversationController.paymentRequestTicketDidLand(sentRequestID)
        }
    }

    /// What sealing a create's title came to: the text to send (nil for a DM), or why it can't be sent.
    private enum TitleSeal {
        case sealed(GroupPaymentRequest.Text?)
        case failed(DialogCopy)
    }

    /// The sealed title a group's create sends, or nil for a DM, which sends no text. Fails rather than
    /// sending without a title or in plaintext: a group request needs a valid title and the chat's seal.
    /// The seal is kept only for `key`, the key the create runs under.
    private func sealedText(for key: Data) async -> TitleSeal {
        guard asksForTitle else { return .sealed(nil) }
        if let sealedTitle, sealedTitle.key == key { return .sealed(sealedTitle.text) }
        guard let title else { return .failed(Self.genericError) }
        await requests.loadSeal(for: conversationID)
        guard let seal = requests.seal(for: conversationID) else {
            logger.error("Payment request title can't be sealed: the chat's seal isn't held", metadata: ["kind": "\(audience.kind)"])
            return .failed(Self.genericError)
        }
        do {
            let sealed = try seal.sealRequestText(title: title, description: "")
            sealedTitle = (key, sealed)
            return .sealed(sealed)
        } catch {
            ErrorReporting.captureError(error, reason: "Failed to seal a payment request title")
            return .failed(Self.genericError)
        }
    }

    /// The collection Send Request creates: `amount` from each member who pays, rounded half-up to
    /// the currency's smallest unit (the server refuses anything finer), with `text` (a group's sealed
    /// title; a DM has none) and no deadline.
    nonisolated static func collection(asking amount: FiatAmount, text: GroupPaymentRequest.Text? = nil) -> GroupPaymentRequest.Collection {
        GroupPaymentRequest.Collection(
            text: text,
            currency: amount.currency.rawValue.lowercased(),
            endsAt: nil,
            paymentAmount: .fixed(.init(nativeAmount: amount.roundedToSmallestUnit().value.doubleValue))
        )
    }

    /// A finished confirm: the next one, if the flow is reused, is a new request.
    private func finish() {
        idempotencyKey = nil
        keyedAmount = nil
        keyedTitle = nil
        sealedTitle = nil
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
        case .textModerated:
            return DialogCopy(title: "Can't Send Request", subtitle: Self.genericError.subtitle)
        // The keypad holds a collection's amount to the currency's decimals and above zero, and a
        // collection has no deadline or shares, and its title is sealed for a group, so these are unexpected.
        case .chatNotSupported, .encryptionNotAllowed, .encryptionRequired, .invalidAmount, .invalidEndsAt, .invalidShares, .unknown, .rejected:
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
