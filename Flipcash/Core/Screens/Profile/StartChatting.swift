//
//  StartChatting.swift
//  Flipcash
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import SwiftUI
import FlipcashCore
import FlipcashUI

/// What the start-chatting sheet is opened for, snapshotted at the tap.
struct StartChattingRequest: Identifiable {
    let target: SendTarget
    let fee: FiatAmount

    var id: SendTarget { target }

    /// The member the chat is started with.
    var recipient: UserID? {
        switch target {
        case .tip(let recipient):             recipient.userID
        case .contact, .group, .privateGroup: nil
        }
    }
}

/// The wait between paying to start a chat and opening it, bound to the one recipient who was
/// paid, so another member's sheet, DM or timeout can't take it over.
nonisolated struct PaidChatWait: Equatable {

    /// Who the outstanding payment or wait belongs to.
    private(set) var recipient: UserID?
    private var chat = PostPaymentChat()

    /// The recipient whose DM is awaited after the sheet closed, or nil when nothing is awaited.
    var awaitedRecipient: UserID? {
        chat.isAwaitingChat ? recipient : nil
    }

    /// Whether a payment to `user` has landed and its DM hasn't opened yet.
    func isPending(for user: UserID) -> Bool {
        recipient == user && (chat.didPay || chat.isAwaitingChat)
    }

    /// Records that the payment to `user` succeeded, replacing any wait on someone else.
    mutating func paymentSucceeded(to user: UserID) {
        if recipient != user { chat = PostPaymentChat() }
        recipient = user
        chat.paymentSucceeded()
    }

    /// Consumes the success and returns the paid recipient's chat to push now, or nil when its
    /// record hasn't landed (the push waits for it), nothing was paid, or the screen has gone.
    mutating func sheetDismissed(dmID: (UserID) -> ConversationID?, isScreenInFront: Bool) -> ConversationID? {
        chat.sheetDismissed(dmID: recipient.flatMap(dmID), isScreenInFront: isScreenInFront)
    }

    /// Returns `user`'s chat to push when it is the one awaited and its record arrives.
    mutating func dmArrived(_ dmID: ConversationID?, of user: UserID, isScreenInFront: Bool) -> ConversationID? {
        guard user == awaitedRecipient else { return nil }
        return chat.dmArrived(dmID, isScreenInFront: isScreenInFront)
    }

    /// Stops waiting on `user`'s record, if it is the one awaited.
    mutating func gaveUp(on user: UserID) {
        guard user == recipient else { return }
        chat.gaveUp()
    }
}

/// The give-cash gate a paid chat start passes first: shows the blocking dialog and returns false
/// when the viewer can't pay yet.
@MainActor
func passesStartChattingGate(session: Session, ratesController: RatesController, router: AppRouter) -> Bool {
    let rate = ratesController.rateForBalanceCurrency()
    guard let dialog = giveCashGate(session: session, rate: rate).blockingDialog(router: router, addMoneySource: .chat, context: .sendTips) else {
        return true
    }
    session.dialogItem = dialog
    return false
}

extension View {

    /// Presents the start-chatting sheet while `request` is non-nil, then pushes the paid-for DM,
    /// `dmID`, while this screen is still in front: at the sheet's dismissal when its record is
    /// already held, or when it lands within ten seconds.
    func startChattingSheet(_ request: Binding<StartChattingRequest?>, dmID: ConversationID?) -> some View {
        modifier(OwnedStartChattingPresenter(request: request, dmID: dmID))
    }

    /// Presents the start-chatting sheet while `request` is non-nil for a screen that reaches more
    /// than one member, keeping the paid wait in `wait` and finding each member's DM with `dmID`.
    func startChattingSheet(
        _ request: Binding<StartChattingRequest?>,
        wait: Binding<PaidChatWait>,
        dmID: @escaping (UserID) -> ConversationID?
    ) -> some View {
        modifier(StartChattingPresenter(request: request, wait: wait, dmID: dmID))
    }
}

/// The one-member form: a screen about a single member owns its wait, and their DM is `dmID`.
private struct OwnedStartChattingPresenter: ViewModifier {

    @Binding var request: StartChattingRequest?
    let dmID: ConversationID?

    @State private var wait = PaidChatWait()

    func body(content: Content) -> some View {
        let dmID = dmID
        content.modifier(StartChattingPresenter(request: $request, wait: $wait, dmID: { _ in dmID }))
    }
}

private struct StartChattingPresenter: ViewModifier {

    @Binding var request: StartChattingRequest?
    @Binding var wait: PaidChatWait
    let dmID: (UserID) -> ConversationID?

    @Environment(AppRouter.self) private var router

    /// Where this screen sits in its stack, recorded when it first appears.
    @State private var position: AppRouter.StackPosition?

    /// Whether this screen is the visible top of its stack, with its tab or sheet active.
    private var isScreenInFront: Bool {
        guard let position else { return false }
        return router.isTopmost(position)
    }

    /// The awaited recipient's DM, once its record is held.
    private var awaitedDMID: ConversationID? {
        wait.awaitedRecipient.flatMap(dmID)
    }

    func body(content: Content) -> some View {
        content
            .sheet(item: $request, onDismiss: {
                if let id = wait.sheetDismissed(dmID: dmID, isScreenInFront: isScreenInFront) {
                    router.push(.tipConversation(id))
                }
            }) { request in
                StartChattingSheet(target: request.target, fee: request.fee) {
                    // Every start is a tip to one member, so the recipient is always known here.
                    guard let recipient = request.recipient else { return }
                    wait.paymentSucceeded(to: recipient)
                }
            }
            .onChange(of: awaitedDMID) { _, id in
                guard let user = wait.awaitedRecipient else { return }
                if let id = wait.dmArrived(id, of: user, isScreenInFront: isScreenInFront) {
                    router.push(.tipConversation(id))
                }
            }
            // The record normally lands within a moment; past this the screen stays put. A new
            // recipient restarts the clock, and only the awaited member's own timeout ends the wait.
            .task(id: wait.awaitedRecipient) {
                guard let user = wait.awaitedRecipient else { return }
                try? await Task.sleep(for: .seconds(10))
                guard !Task.isCancelled else { return }
                wait.gaveUp(on: user)
            }
            .onAppear {
                if position == nil { position = router.positionOfTopmost() }
            }
    }
}
