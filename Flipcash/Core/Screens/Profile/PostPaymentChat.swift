//
//  PostPaymentChat.swift
//  Flipcash
//

import FlipcashCore

/// Tracks the hand-off from paying to start a chat to opening that chat, which spans the sheet's
/// dismissal, the payment's result and the DM record arriving over the feed, in any order.
nonisolated struct PostPaymentChat: Equatable {

    /// Set when the payment's result arms the hand-off while the sheet is up, consumed by the
    /// sheet's dismissal.
    private(set) var didPay = false

    /// Whether the start-chatting sheet is up. A result that comes back after the user closed it
    /// hands off at once instead of waiting for a dismissal that has already happened.
    private(set) var isSheetOpen = false

    /// True from the hand-off until the DM's record arrives, so the push happens once and only for
    /// a chat this screen just paid for.
    private(set) var isAwaitingChat = false

    /// Records that the start-chatting sheet went up, forgetting any earlier sheet's result.
    mutating func sheetOpened() {
        isSheetOpen = true
        didPay = false
    }

    /// Records that the payment that opens the chat landed, or went out without its result coming
    /// back. Returns the chat to push now when the sheet has already gone; otherwise the push waits
    /// for the sheet's dismissal.
    mutating func paymentArmedChat(dmID: ConversationID?, isScreenInFront: Bool) -> ConversationID? {
        guard !isSheetOpen else {
            didPay = true
            return nil
        }
        return handOff(dmID: dmID, isScreenInFront: isScreenInFront)
    }

    /// Consumes the armed flag and returns the chat to push now, or `nil` when the record hasn't
    /// landed yet (the push waits for it) or the screen is no longer in front (the push is dropped).
    mutating func sheetDismissed(dmID: ConversationID?, isScreenInFront: Bool) -> ConversationID? {
        isSheetOpen = false
        guard didPay else { return nil }
        didPay = false
        return handOff(dmID: dmID, isScreenInFront: isScreenInFront)
    }

    /// Returns the chat to push when its record arrives while one is awaited.
    mutating func dmArrived(_ dmID: ConversationID?, isScreenInFront: Bool) -> ConversationID? {
        guard isAwaitingChat, let dmID else { return nil }
        isAwaitingChat = false
        return isScreenInFront ? dmID : nil
    }

    /// Stops waiting for a record that never came.
    mutating func gaveUp() {
        isAwaitingChat = false
    }

    private mutating func handOff(dmID: ConversationID?, isScreenInFront: Bool) -> ConversationID? {
        guard isScreenInFront else { return nil }
        guard let dmID else {
            isAwaitingChat = true
            return nil
        }
        return dmID
    }
}
