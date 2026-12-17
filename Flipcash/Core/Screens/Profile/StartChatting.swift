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
        modifier(StartChattingPresenter(request: request, dmID: dmID))
    }
}

private struct StartChattingPresenter: ViewModifier {

    @Binding var request: StartChattingRequest?
    let dmID: ConversationID?

    @Environment(AppRouter.self) private var router

    @State private var postPayment = PostPaymentChat()
    /// Where this screen sits in its stack, recorded when it first appears.
    @State private var position: AppRouter.StackPosition?

    /// Whether this screen is the visible top of its stack, with its tab or sheet active.
    private var isScreenInFront: Bool {
        guard let position else { return false }
        return router.isTopmost(position)
    }

    func body(content: Content) -> some View {
        content
            .sheet(item: $request, onDismiss: {
                if let id = postPayment.sheetDismissed(dmID: dmID, isScreenInFront: isScreenInFront) {
                    router.push(.tipConversation(id))
                }
            }) { request in
                StartChattingSheet(target: request.target, fee: request.fee) {
                    postPayment.paymentSucceeded()
                }
            }
            .onChange(of: dmID) { _, id in
                if let id = postPayment.dmArrived(id, isScreenInFront: isScreenInFront) {
                    router.push(.tipConversation(id))
                }
            }
            // The record normally lands within a moment; past this the screen stays put.
            .task(id: postPayment.isAwaitingChat) {
                guard postPayment.isAwaitingChat else { return }
                try? await Task.sleep(for: .seconds(10))
                guard !Task.isCancelled else { return }
                postPayment.gaveUp()
            }
            .onAppear {
                if position == nil { position = router.positionOfTopmost() }
            }
    }
}
