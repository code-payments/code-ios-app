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
    /// server time when the watch started, estimated from the pings received so far on a clock that
    /// keeps counting while the device sleeps. Before any ping, the first ping during the watch sets
    /// it. A set anchor never moves. Seen holds every message already decided, for the life of the
    /// session, so no payment bills twice.
    ///
    /// The watch reads no clock: callers pass the `ContinuousClock` reading for each event.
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
        /// The server time a stored-first or recovered message must be at or after to be owed; `nil`
        /// when no chat is watched, or before the session has seen a ping.
        public private(set) var anchor: Date?
        /// Server time on the device clock, kept for the life of the watch's owner, across watches.
        private var serverClock = ServerClock()
        private var seen: Set<Key> = []

        public init(selfUserID: UserID) {
            self.selfUserID = selfUserID
        }

        /// The chat on screen changed. Opening a chat starts a new watch; leaving ends it.
        public mutating func chatBecameVisible(_ conversationID: ConversationID?, at now: ContinuousClock.Instant) {
            guard conversationID != visibleConversationID else { return }
            visibleConversationID = conversationID
            startWatch(at: now)
        }

        /// The app went to the background, which ends the watch.
        public mutating func appEnteredBackground() {
            inForeground = false
            endWatch()
        }

        /// The app came back from the background, which starts a new watch on the visible chat.
        public mutating func appEnteredForeground(at now: ContinuousClock.Instant) {
            guard !inForeground else { return }
            inForeground = true
            startWatch(at: now)
        }

        /// The stream pinged with the server's time; `receivedAt` is the device clock when the ping
        /// was read. Every ping feeds the server-time estimate. A running watch with no anchor (the
        /// session had seen no ping when it started) takes this ping's time as its anchor.
        public mutating func streamPinged(at serverTime: Date, receivedAt: ContinuousClock.Instant) {
            serverClock.record(serverTime: serverTime, receivedAt: receivedAt)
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
            messages.filter { message in
                let unseen = seen.insert(Key(conversationID: conversationID, messageID: message.id)).inserted
                let new = storedThrough.map { message.id > $0 } ?? true
                return unseen && (new || isAfterAnchor(message, in: conversationID)) && isPaid(message)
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
            let undecided = stored.filter { message in
                isAfterAnchor(message, in: conversationID)
                    && !seen.contains(Key(conversationID: conversationID, messageID: message.id))
            }
            for message in undecided {
                seen.insert(Key(conversationID: conversationID, messageID: message.id))
            }
            return undecided.filter(isPaid).max { $0.id < $1.id }
        }

        private func isAfterAnchor(_ message: ConversationMessage, in conversationID: ConversationID) -> Bool {
            guard self.conversationID == conversationID, let anchor else { return false }
            return message.date >= anchor
        }

        private func isPaid(_ message: ConversationMessage) -> Bool {
            message.cashReceived(by: selfUserID) != nil
        }

        private mutating func startWatch(at now: ContinuousClock.Instant) {
            conversationID = inForeground ? visibleConversationID : nil
            anchor = conversationID == nil ? nil : serverClock.estimate(at: now)
        }

        /// Ends the watch. The server-time estimate stays for the next one.
        private mutating func endWatch() {
            conversationID = nil
            anchor = nil
        }
    }

    /// The server's time as the device estimates it, from stream pings read on a monotonic clock.
    ///
    /// A ping is read at or after the moment the server stamped it, so each sample
    /// `serverTime − receivedAt` is at or below the true offset by that ping's delay. The sample with
    /// the largest offset (the least delay) is kept; a ping read late, such as one buffered while the
    /// process was suspended, gives a lower one and is ignored.
    struct ServerClock: Sendable {

        private var best: (serverTime: Date, receivedAt: ContinuousClock.Instant)?

        /// Keeps this sample if its offset is larger than the one kept.
        mutating func record(serverTime: Date, receivedAt: ContinuousClock.Instant) {
            if let best,
               serverTime.timeIntervalSince(best.serverTime) <= Self.seconds(receivedAt - best.receivedAt) {
                return
            }
            best = (serverTime, receivedAt)
        }

        /// The server's time at device instant `now`; `nil` before the first ping.
        func estimate(at now: ContinuousClock.Instant) -> Date? {
            guard let best else { return nil }
            return best.serverTime.addingTimeInterval(Self.seconds(now - best.receivedAt))
        }

        private static func seconds(_ duration: Duration) -> TimeInterval {
            let (seconds, attoseconds) = duration.components
            return TimeInterval(seconds) + TimeInterval(attoseconds) / 1e18
        }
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
