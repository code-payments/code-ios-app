//
//  PostPaymentChatTests.swift
//  FlipcashTests
//

import Foundation
import Testing
import FlipcashCore
@testable import Flipcash

@MainActor
@Suite("PostPaymentChat")
struct PostPaymentChatTests {

    private let dmID = ConversationID(data: Data(repeating: 7, count: 32))

    /// A state with the start-chatting sheet up and the payment's result back.
    private func armed(dmID: ConversationID? = nil) -> PostPaymentChat {
        var state = PostPaymentChat()
        state.sheetOpened()
        #expect(state.paymentArmedChat(dmID: dmID, isScreenInFront: true) == nil)
        return state
    }

    @Test("A record that landed before the sheet dismissed is pushed at dismissal")
    func recordFirst_pushesAtDismissal() {
        var state = armed(dmID: dmID)
        #expect(state.sheetDismissed(dmID: dmID, isScreenInFront: true) == dmID)
        #expect(!state.isAwaitingChat)
    }

    @Test("A record that lands after dismissal is pushed on arrival, once")
    func dismissalFirst_pushesOnArrival() {
        var state = armed()
        #expect(state.sheetDismissed(dmID: nil, isScreenInFront: true) == nil)
        #expect(state.isAwaitingChat)
        #expect(state.dmArrived(dmID, isScreenInFront: true) == dmID)
        #expect(state.dmArrived(dmID, isScreenInFront: true) == nil)
    }

    @Test("Dismissing without a payment pushes nothing and waits for nothing")
    func noPayment_nothing() {
        var state = PostPaymentChat()
        state.sheetOpened()
        #expect(state.sheetDismissed(dmID: dmID, isScreenInFront: true) == nil)
        #expect(!state.isAwaitingChat)
    }

    @Test("A result that lands after the user closed the sheet pushes the chat at once")
    func lateResult_recordHeld_pushesAtOnce() {
        var state = PostPaymentChat()
        state.sheetOpened()
        #expect(state.sheetDismissed(dmID: nil, isScreenInFront: true) == nil)
        #expect(state.paymentArmedChat(dmID: dmID, isScreenInFront: true) == dmID)
        // Consumed: a later sheet's dismissal pushes nothing.
        state.sheetOpened()
        #expect(state.sheetDismissed(dmID: dmID, isScreenInFront: true) == nil)
    }

    @Test("A result that lands after the user closed the sheet waits for a record still to come")
    func lateResult_noRecord_waits() {
        var state = PostPaymentChat()
        state.sheetOpened()
        _ = state.sheetDismissed(dmID: nil, isScreenInFront: true)
        #expect(state.paymentArmedChat(dmID: nil, isScreenInFront: true) == nil)
        #expect(state.isAwaitingChat)
        #expect(state.dmArrived(dmID, isScreenInFront: true) == dmID)
    }

    @Test("A late result while the profile is no longer in front pushes nothing")
    func lateResult_notInFront_drops() {
        var state = PostPaymentChat()
        state.sheetOpened()
        _ = state.sheetDismissed(dmID: nil, isScreenInFront: true)
        #expect(state.paymentArmedChat(dmID: dmID, isScreenInFront: false) == nil)
        #expect(!state.isAwaitingChat)
    }

    @Test("Opening a new sheet forgets an earlier sheet's undelivered result")
    func reopen_forgetsEarlierResult() {
        var state = armed()
        state.sheetOpened()
        #expect(state.sheetDismissed(dmID: dmID, isScreenInFront: true) == nil)
    }

    @Test("A screen no longer in front drops the push at dismissal")
    func notInFront_atDismissal_drops() {
        var state = armed()
        #expect(state.sheetDismissed(dmID: dmID, isScreenInFront: false) == nil)
        #expect(!state.isAwaitingChat)
    }

    @Test("A screen no longer in front drops the push on arrival")
    func notInFront_onArrival_drops() {
        var state = armed()
        _ = state.sheetDismissed(dmID: nil, isScreenInFront: true)
        #expect(state.dmArrived(dmID, isScreenInFront: false) == nil)
        #expect(!state.isAwaitingChat)
    }

    @Test("Giving up stops the wait")
    func gaveUp_stopsWaiting() {
        var state = armed()
        _ = state.sheetDismissed(dmID: nil, isScreenInFront: true)
        state.gaveUp()
        #expect(state.dmArrived(dmID, isScreenInFront: true) == nil)
    }

    @Test("An unconfirmed opening payment arms the chat; only a landed one claims success")
    func outcomes_armChat() {
        typealias Outcome = SendAmountViewModel.SendOutcome
        #expect(Outcome.success.opensChat)
        #expect(Outcome.unconfirmed.opensChat)
        #expect(!Outcome.failed.opensChat)
        #expect(!Outcome.recipientNotFound.opensChat)
    }
}
