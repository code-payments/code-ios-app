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

    /// The server time of the current watch's first ping, or `nil` before it.
    var watchAnchor: Date? { watch.anchor }

    /// Whether `messageID` is showing, or about to show, the bill, so the chat skips its own buzz.
    func isBilling(_ messageID: MessageID) -> Bool {
        billedMessageID == messageID
    }

    /// The chat on screen changed; `nil` when no chat is visible.
    func chatBecameVisible(_ conversationID: ConversationID?) {
        changeWatch(cause: "chatVisible") { $0.chatBecameVisible(conversationID) }
    }

    /// The app went to the background.
    func appEnteredBackground() {
        changeWatch(cause: "background") { $0.appEnteredBackground() }
    }

    /// The app came back to the foreground. A return from inactive alone changes nothing.
    func appEnteredForeground() {
        changeWatch(cause: "foreground") { $0.appEnteredForeground() }
    }

    /// The event stream pinged with the server's time.
    func streamPinged(at serverTime: Date) {
        let hadAnchor = watch.anchor != nil
        watch.streamPinged(at: serverTime)
        guard !hadAnchor, let conversationID = watch.conversationID, let anchor = watch.anchor else { return }
        logger.info("Receive bill anchor set", metadata: [
            "chatID": "\(conversationID)",
            "chatKind": "\(chatKind(conversationID))",
            "anchor": "\(Self.timestamp(anchor))",
            "fromFirstPing": "true",
        ])
    }

    /// Considers messages the live stream delivered and the store just wrote. `storedThrough` is the
    /// newest message id the store held for the chat before the write.
    func handleLive(_ messages: [ConversationMessage], in conversationID: ConversationID, storedThrough: MessageID?) {
        // First one that can show wins: the rest of the batch is dropped.
        var billed = false
        for decision in watch.decideLive(messages, in: conversationID, storedThrough: storedThrough) {
            let verdict: String
            if !decision.unseen {
                verdict = "alreadySeen"
            } else if !decision.new && !decision.afterAnchor {
                verdict = "storedBeforeAnchor"
            } else if !decision.paid {
                verdict = "notPaid"
            } else if billed {
                verdict = "batchAlreadyBilled"
            } else {
                let outcome = offer(decision.message, in: conversationID)
                billed = outcome == .billed
                verdict = outcome.rawValue
            }
            logger.info("Receive bill live decision", metadata: [
                "chatID": "\(conversationID)",
                "chatKind": "\(chatKind(conversationID))",
                "messageID": "\(decision.message.id)",
                "messageTime": "\(Self.timestamp(decision.message.date))",
                "storedThrough": "\(storedThrough.map { "\($0)" } ?? "none")",
                "storedBefore": "\(!decision.new)",
                "seen": "\(!decision.unseen)",
                "afterAnchor": "\(decision.afterAnchor)",
                "anchor": "\(watch.conversationID == conversationID ? Self.timestamp(watch.anchor) : "notWatched")",
                "verdict": "\(verdict)",
            ])
        }
    }

    /// What started a recovery catch-up.
    enum RecoveryTrigger: String {
        case reconnect
        case gapFill
    }

    /// Considers what a reconnect or gap-fill catch-up left in the store for `conversationID`, once
    /// it finished writing. `storedSince` reads the chat's stored messages dated at or after a time.
    func handleRecoveryCatchUp(
        in conversationID: ConversationID,
        trigger: RecoveryTrigger,
        storedSince: (Date) -> [ConversationMessage]
    ) {
        guard watch.conversationID == conversationID, let anchor = watch.anchor else {
            logger.info("Receive bill recovered decision skipped", metadata: [
                "chatID": "\(conversationID)",
                "chatKind": "\(chatKind(conversationID))",
                "trigger": "\(trigger.rawValue)",
                "watching": "\(watch.conversationID == conversationID)",
                "anchor": "\(Self.timestamp(watch.anchor))",
            ])
            return
        }
        let decision = watch.decideAfterCatchUp(stored: storedSince(anchor), in: conversationID)
        let outcome = decision.owed.map { offer($0, in: conversationID) }
        logger.info("Receive bill recovered decision", metadata: [
            "chatID": "\(conversationID)",
            "chatKind": "\(chatKind(conversationID))",
            "trigger": "\(trigger.rawValue)",
            "anchor": "\(Self.timestamp(anchor))",
            "candidateIDs": "\(decision.candidateIDs.map { "\($0)" }.joined(separator: ","))",
            "billedID": "\(outcome == .billed ? decision.owed.map { "\($0.id)" } ?? "none" : "none")",
            "owedID": "\(decision.owed.map { "\($0.id)" } ?? "none")",
            "verdict": "\(outcome?.rawValue ?? "nothingOwed")",
        ])
    }

    /// Whether an owed payment got the bill, or the first reason it was suppressed.
    private enum OfferOutcome: String {
        case billed
        case suppressedFlagOff
        case suppressedChatNotOpen
        case suppressedSomethingOnTop
        case suppressedBillBusy
        case suppressedNotPaid
    }

    /// Starts the bill for an owed payment if one can show now.
    private func offer(_ message: ConversationMessage, in conversationID: ConversationID) -> OfferOutcome {
        let context = ChatCashBill.Context(
            selfUserID: selfUserID,
            messageConversationID: conversationID,
            openConversationID: openConversationID(),
            flagEnabled: isEnabled(),
            somethingOnTop: somethingOnTop() || !isForeground(),
            billBusy: phase != .idle || isBillShowing()
        )
        guard let amount = ChatCashBill.billAmount(for: message, in: context) else {
            if !context.flagEnabled { return .suppressedFlagOff }
            if context.openConversationID != conversationID { return .suppressedChatNotOpen }
            if context.somethingOnTop { return .suppressedSomethingOnTop }
            if context.billBusy { return .suppressedBillBusy }
            return .suppressedNotPaid
        }
        billedMessageID = message.id
        phase = .preparing(messageID: message.id)
        Task { await prepareAndShow(amount, messageID: message.id, in: conversationID) }
        return .billed
    }

    // MARK: - Decision log -

    /// The kind of a chat, for telling a group from a DM in the log.
    var conversationType: (ConversationID) -> ConversationType? = { _ in nil }

    private func chatKind(_ conversationID: ConversationID) -> String {
        conversationType(conversationID).map { "\($0)" } ?? "unknown"
    }

    private static func timestamp(_ date: Date?) -> String {
        date?.ISO8601Format(.init(includingFractionalSeconds: true)) ?? "none"
    }

    /// Applies a screen or app change to the watch and logs the watch it ended and the one it started.
    private func changeWatch(cause: String, _ change: (inout ChatCashBill.Watch) -> Void) {
        let before = watch.conversationID
        change(&watch)
        let after = watch.conversationID
        guard before != after else { return }
        if let before {
            logger.info("Receive bill watch ended", metadata: [
                "chatID": "\(before)",
                "chatKind": "\(chatKind(before))",
                "cause": "\(cause)",
            ])
        }
        if let after {
            logger.info("Receive bill watch started", metadata: [
                "chatID": "\(after)",
                "chatKind": "\(chatKind(after))",
                "cause": "\(cause)",
            ])
        }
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
