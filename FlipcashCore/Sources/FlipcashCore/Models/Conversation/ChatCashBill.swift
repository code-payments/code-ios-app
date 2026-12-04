//
//  ChatCashBill.swift
//  FlipcashCore
//

import Foundation

extension ConversationMessage {

    /// What `selfUserID` was paid by this `.cash` message, in the currency and mint the message
    /// carries; `nil` for non-cash content, the user's own sends, and a group send that does not
    /// list them.
    ///
    /// Same rule as Android's `receivedBy`: a group send pays only the members it lists, each their
    /// own part (never the total); a single-receiver send pays that receiver; a message with no
    /// receiver on record is a DM payment, which pays the one other person in full.
    public func cashReceived(by selfUserID: UserID) -> ExchangedFiat? {
        guard case .cash(let total) = content, !isFromSelf(selfUserID) else { return nil }

        if !cashPayments.isEmpty {
            guard let part = cashPayments.first(where: { $0.receiverID == selfUserID }),
                  let nativeValue = Decimal(string: "\(part.nativeAmount)")
            else { return nil }
            return ExchangedFiat(
                onChainAmount: TokenAmount(quarks: part.quarks, mint: total.mint),
                nativeAmount: FiatAmount(value: nativeValue, currency: total.nativeAmount.currency),
                currencyRate: total.currencyRate
            )
        }
        if let cashReceiverID {
            return cashReceiverID == selfUserID ? total : nil
        }
        return total
    }
}

/// Whether a payment that arrived in a chat earns the received bill over it.
///
/// `Watch` decides which payments are owed a bill, once each; `billAmount(for:in:)` then checks
/// whether the bill can show right now. A suppressed bill is dropped, not queued.
public enum ChatCashBill {

    /// Which received payments are owed a bill, following the receive-bill catch-up spec.
    ///
    /// A watch is one unbroken stretch where a chat is visible and the app is in the foreground;
    /// backgrounding ends it, inactive (Control Center, the app switcher) does not. Its anchor is the
    /// server time of the first stream ping during the watch. Seen holds every message already
    /// decided, for the life of the process, so no payment bills twice.
    public struct Watch: Sendable {

        private struct Key: Hashable, Sendable {
            let conversationID: ConversationID
            let messageID: MessageID
        }

        private let selfUserID: UserID
        private var visibleConversationID: ConversationID?
        private var inForeground = true
        /// The chat being watched, if any.
        public private(set) var conversationID: ConversationID?
        /// The server time of the first ping in this watch; `nil` until it arrives.
        public private(set) var anchor: Date?
        private var seen: Set<Key> = []

        public init(selfUserID: UserID) {
            self.selfUserID = selfUserID
        }

        /// The chat on screen changed. Opening a chat starts a new watch; leaving ends it.
        public mutating func chatBecameVisible(_ conversationID: ConversationID?) {
            guard conversationID != visibleConversationID else { return }
            visibleConversationID = conversationID
            startWatch()
        }

        /// The app went to the background, which ends the watch.
        public mutating func appEnteredBackground() {
            inForeground = false
            endWatch()
        }

        /// The app came back from the background, which starts a new watch on the visible chat.
        public mutating func appEnteredForeground() {
            guard !inForeground else { return }
            inForeground = true
            startWatch()
        }

        /// The stream pinged with the server's time. The first ping in a watch sets its anchor.
        public mutating func streamPinged(at serverTime: Date) {
            guard conversationID != nil, anchor == nil else { return }
            anchor = serverTime
        }

        /// The payments to the user, in delivery order, that a live delivery owes a bill.
        ///
        /// Every delivered message joins seen. One is owed if it was not seen before, pays the user,
        /// and either was new to the device (`id` above `storedThrough`, the newest id stored before
        /// the write) or reached the watched chat at or after the anchor.
        public mutating func owedLive(
            _ messages: [ConversationMessage],
            in conversationID: ConversationID,
            storedThrough: MessageID?
        ) -> [ConversationMessage] {
            decideLive(messages, in: conversationID, storedThrough: storedThrough)
                .filter(\.owed)
                .map(\.message)
        }

        /// The same judgement as `owedLive`, with each delivered message's inputs kept for logging.
        public mutating func decideLive(
            _ messages: [ConversationMessage],
            in conversationID: ConversationID,
            storedThrough: MessageID?
        ) -> [LiveDecision] {
            messages.map { message in
                LiveDecision(
                    message: message,
                    unseen: seen.insert(Key(conversationID: conversationID, messageID: message.id)).inserted,
                    new: storedThrough.map { message.id > $0 } ?? true,
                    afterAnchor: isAfterAnchor(message, in: conversationID),
                    paid: isPaid(message)
                )
            }
        }

        /// The payment a reconnect or gap-fill catch-up owes a bill, if any.
        ///
        /// `stored` is what the store holds for `conversationID` after the catch-up wrote. Every
        /// message in the watched chat at or after the anchor that is not in seen joins seen, and
        /// the one with the highest id that pays the user is owed. Nothing is owed without an
        /// anchored watch on this chat.
        public mutating func owedAfterCatchUp(
            stored: [ConversationMessage],
            in conversationID: ConversationID
        ) -> ConversationMessage? {
            decideAfterCatchUp(stored: stored, in: conversationID).owed
        }

        /// The same judgement as `owedAfterCatchUp`, with the messages it considered kept for logging.
        public mutating func decideAfterCatchUp(
            stored: [ConversationMessage],
            in conversationID: ConversationID
        ) -> CatchUpDecision {
            let undecided = stored.filter { message in
                isAfterAnchor(message, in: conversationID)
                    && !seen.contains(Key(conversationID: conversationID, messageID: message.id))
            }
            for message in undecided {
                seen.insert(Key(conversationID: conversationID, messageID: message.id))
            }
            return CatchUpDecision(
                candidateIDs: undecided.map(\.id),
                owed: undecided.filter(isPaid).max { $0.id < $1.id }
            )
        }

        private func isAfterAnchor(_ message: ConversationMessage, in conversationID: ConversationID) -> Bool {
            guard self.conversationID == conversationID, let anchor else { return false }
            return message.date >= anchor
        }

        private func isPaid(_ message: ConversationMessage) -> Bool {
            message.cashReceived(by: selfUserID) != nil
        }

        private mutating func startWatch() {
            conversationID = inForeground ? visibleConversationID : nil
            anchor = nil
        }

        private mutating func endWatch() {
            conversationID = nil
            anchor = nil
        }
    }

    /// How a live delivery judged one message.
    public struct LiveDecision: Sendable {
        public let message: ConversationMessage
        /// Not in seen before this delivery.
        public let unseen: Bool
        /// Above the newest id the store held before the write.
        public let new: Bool
        /// In the watched chat and dated at or after its anchor.
        public let afterAnchor: Bool
        /// Pays the user.
        public let paid: Bool

        /// Whether the message is owed a bill.
        public var owed: Bool { unseen && (new || afterAnchor) && paid }
    }

    /// What a catch-up judged: the messages it decided, and the one owed a bill, if any.
    public struct CatchUpDecision: Sendable {
        /// The anchored, unseen messages the catch-up decided, in stored order.
        public let candidateIDs: [MessageID]
        public let owed: ConversationMessage?
    }

    /// Whether a bill can show right now, gathered by the caller when a payment is owed one.
    public struct Context: Sendable {
        public var selfUserID: UserID
        /// The conversation the message belongs to.
        public var messageConversationID: ConversationID
        /// The conversation on screen in the foreground, if any.
        public var openConversationID: ConversationID?
        public var flagEnabled: Bool
        /// A sheet, media viewer, dialog or another bill is over the chat, or the chat itself sits
        /// in a sheet.
        public var somethingOnTop: Bool
        /// A chat bill is showing or still being prepared.
        public var billBusy: Bool

        public init(
            selfUserID: UserID,
            messageConversationID: ConversationID,
            openConversationID: ConversationID?,
            flagEnabled: Bool,
            somethingOnTop: Bool,
            billBusy: Bool
        ) {
            self.selfUserID = selfUserID
            self.messageConversationID = messageConversationID
            self.openConversationID = openConversationID
            self.flagEnabled = flagEnabled
            self.somethingOnTop = somethingOnTop
            self.billBusy = billBusy
        }
    }

    /// The amount to show on the bill (the user's share), or `nil` when no bill should show. A
    /// dropped payment is not queued: its bubble is in the transcript and that is all it gets.
    public static func billAmount(for message: ConversationMessage, in context: Context) -> ExchangedFiat? {
        guard context.flagEnabled,
              context.openConversationID == context.messageConversationID,
              !context.somethingOnTop,
              !context.billBusy
        else { return nil }
        return message.cashReceived(by: context.selfUserID)
    }
}
