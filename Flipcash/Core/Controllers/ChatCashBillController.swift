//
//  ChatCashBillController.swift
//  Flipcash
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import UIKit
#if DEBUG
import notify
#endif
import FlipcashCore
import FlipcashUI

nonisolated private let logger = Logger(label: "flipcash.chat-cash-bill")

/// The open chat's keyboard, which a bill lowers and gives back.
@MainActor
protocol ChatComposerKeyboard: AnyObject {
    var isUp: Bool { get }
    func lower()
    func raise()
}

/// The open chat screen's keyboard, reached through its view controller.
@MainActor
final class ChatKeyboardHandle: ChatComposerKeyboard {
    weak var screen: ChatScreenViewController?

    var isUp: Bool { screen?.composerHoldsKeyboard ?? false }
    func lower() { screen?.dismissKeyboard() }
    func raise() { screen?.focusComposer() }
}

/// Shows the received bill over the open chat when cash to the user arrives while the user watches it.
///
/// `ChatCashBill.Watch` decides which payments are owed a bill and `ChatCashBill.billAmount(for:in:)`
/// whether it can show now. This owns what surrounds them: feeding the watch the screen, app and
/// stream events, waiting for the verified state the bill's give operation needs, keeping a second
/// payment out while the first is being prepared or shown, and handing the keyboard back.
@MainActor
final class ChatCashBillController {

    /// Where a chat bill is in its life. Only one exists at a time.
    private enum Phase: Equatable {
        case idle
        /// Waiting on verified state for `messageID`; the bill is not up yet.
        case preparing(messageID: MessageID)
        /// The bill is up; `restoreKeyboard` is whether the composer held the keyboard when it came.
        case showing(restoreKeyboard: Bool)
    }

    private let selfUserID: UserID

    var isEnabled: () -> Bool = { BetaFlags.shared.hasEnabled(.chatCashBill) }
    /// The conversation on screen in the foreground.
    var openConversationID: () -> ConversationID? = { nil }
    /// A sheet, media viewer, dialog or other bill is over the chat, or the chat is in a sheet.
    var somethingOnTop: () -> Bool = { false }
    var isBillShowing: () -> Bool = { false }
    var isForeground: () -> Bool = { UIApplication.shared.applicationState == .active }
    /// The device clock the watch estimates server time on. It must keep counting while the device
    /// sleeps, or time away would not count toward a new watch's anchor.
    var monotonicNow: () -> ContinuousClock.Instant = { ContinuousClock.now }
    /// Subscribes the mint and waits for the verified state the bill's give operation needs.
    var verifiedState: (ExchangedFiat) async -> VerifiedState? = { _ in nil }
    var present: (Session.BillDescription) -> Void = { _ in }

    /// Set by the open chat screen while it is on screen.
    var keyboard: (any ChatComposerKeyboard)?

    private var phase: Phase = .idle
    private var watch: ChatCashBill.Watch
    /// The message that earned the bill, recorded synchronously so the chat's receive haptic, which
    /// fires on the same transcript update, can skip it.
    private(set) var billedMessageID: MessageID?

    init(selfUserID: UserID) {
        self.selfUserID = selfUserID
        self.watch = ChatCashBill.Watch(selfUserID: selfUserID)
        #if DEBUG
        registerDebugTrigger()
        #endif
    }

    /// The current watch's anchor: the estimated server time when it started, or its first ping's
    /// time when the process had seen no ping by then; `nil` with no anchor.
    var watchAnchor: Date? { watch.anchor }

    /// Whether `messageID` is showing, or about to show, the bill, so the chat skips its own buzz.
    func isBilling(_ messageID: MessageID) -> Bool {
        billedMessageID == messageID
    }

    /// The chat on screen changed; `nil` when no chat is visible.
    func chatBecameVisible(_ conversationID: ConversationID?) {
        watch.chatBecameVisible(conversationID, at: monotonicNow())
    }

    /// The app went to the background.
    func appEnteredBackground() {
        watch.appEnteredBackground()
    }

    /// The app came back to the foreground. A return from inactive alone changes nothing.
    func appEnteredForeground() {
        watch.appEnteredForeground(at: monotonicNow())
    }

    /// The event stream pinged with the server's time. `receivedAt` is the `ContinuousClock` reading
    /// taken when the stream read the ping, before it was queued to this actor.
    func streamPinged(at serverTime: Date, receivedAt: ContinuousClock.Instant) {
        watch.streamPinged(at: serverTime, receivedAt: receivedAt)
    }

    /// Considers messages the live stream delivered and the store just wrote. `storedThrough` is the
    /// newest message id the store held for the chat before the write.
    func handleLive(_ messages: [ConversationMessage], in conversationID: ConversationID, storedThrough: MessageID?) {
        // First one that can show wins: the rest of the batch is dropped.
        for message in watch.owedLive(messages, in: conversationID, storedThrough: storedThrough) {
            if offer(message, in: conversationID) { return }
        }
    }

    /// Considers what a reconnect or gap-fill catch-up left in the store for `conversationID`, once
    /// it finished writing. `storedSince` reads the chat's stored messages dated at or after a time.
    func handleRecoveryCatchUp(in conversationID: ConversationID, storedSince: (Date) -> [ConversationMessage]) {
        guard watch.conversationID == conversationID, let anchor = watch.anchor,
              let message = watch.owedAfterCatchUp(stored: storedSince(anchor), in: conversationID)
        else { return }
        offer(message, in: conversationID)
    }

    /// Starts the bill for an owed payment if one can show now; `false` when it is suppressed.
    @discardableResult
    private func offer(_ message: ConversationMessage, in conversationID: ConversationID) -> Bool {
        let context = ChatCashBill.Context(
            selfUserID: selfUserID,
            messageConversationID: conversationID,
            openConversationID: openConversationID(),
            flagEnabled: isEnabled(),
            somethingOnTop: somethingOnTop() || !isForeground(),
            billBusy: phase != .idle || isBillShowing()
        )
        guard let amount = ChatCashBill.billAmount(for: message, in: context) else { return false }
        billedMessageID = message.id
        phase = .preparing(messageID: message.id)
        Task { await prepareAndShow(amount, messageID: message.id, in: conversationID) }
        return true
    }

    private func prepareAndShow(_ amount: ExchangedFiat, messageID: MessageID, in conversationID: ConversationID) async {
        let state = await verifiedState(amount)

        // Things may have moved during the wait: re-check what the decision checked.
        guard phase == .preparing(messageID: messageID) else { return }
        guard let state,
              isEnabled(),
              openConversationID() == conversationID,
              !somethingOnTop(), isForeground(), !isBillShowing()
        else {
            logger.info("Chat cash bill dropped after preparing", metadata: [
                "hasVerifiedState": "\(state != nil)",
            ])
            abandon(messageID)
            return
        }

        let keyboardWasUp = keyboard?.isUp ?? false
        if keyboardWasUp { keyboard?.lower() }
        phase = .showing(restoreKeyboard: keyboardWasUp)
        present(.init(exchangedFiat: amount, received: true, verifiedState: state, announcesDeposit: false))
    }

    private func abandon(_ messageID: MessageID) {
        phase = .idle
        if billedMessageID == messageID { billedMessageID = nil }
    }

    /// Called after any bill closes. Gives the keyboard back only if this controller's bill took it
    /// and the app is still in front: a bill dismissed by backgrounding must not raise it.
    func billDidClose() {
        guard case .showing(let restoreKeyboard) = phase else { return }
        phase = .idle
        if restoreKeyboard, isForeground() {
            keyboard?.raise()
        }
    }

    #if DEBUG
    // MARK: - Debug trigger -

    /// Feeds a synthetic $1.00 payment to me through the live decision, for recording the bill and
    /// the keyboard without a second account. Never stored. Fire with
    /// `xcrun simctl spawn <udid> notifyutil -p flipcash.debug.chatCashBill`.
    private var debugToken: Int32 = 0

    private func registerDebugTrigger() {
        notify_register_dispatch("flipcash.debug.chatCashBill", &debugToken, .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.fireDebugPayment() }
        }
    }

    private func fireDebugPayment() {
        guard let conversationID = openConversationID() else {
            logger.info("Debug chat cash bill: no chat open")
            return
        }
        let message = ConversationMessage(
            id: MessageID(value: UInt64(Date().timeIntervalSince1970)),
            senderID: UUID(),
            content: .cash(ExchangedFiat(nativeAmount: .usd(1), rate: .oneToOne)),
            cashAction: .sent,
            cashReceiverID: selfUserID,
            date: .now,
            unreadSeq: 0
        )
        handleLive([message], in: conversationID, storedThrough: nil)
    }
    #endif
}
