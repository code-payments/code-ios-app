//
//  MemberTrayDispatchTests.swift
//  FlipcashTests
//

import Foundation
import Testing
import FlipcashCore
@testable import Flipcash

/// What runs once the member tray has gone, checked against the state held then rather than the
/// state the tray drew.
@MainActor
@Suite("Member tray dispatch")
struct MemberTrayDispatchTests {

    private let member = UserID()
    private let dmID = ConversationID.test(7)
    private let fee = FiatAmount(value: 5, currency: .usd)

    private var sendTarget: SendTarget {
        .tip(TipRecipient(userID: member, displayName: "Verify B", origin: .chat))
    }

    private var moderationTarget: ModerationTarget {
        ModerationTarget(conversationID: .test(1), userID: member, firstName: "Verify", groupName: "Ski Trip")
    }

    private func menu(canSilence: Bool = true, canBan: Bool = true, isRestricted: Bool = false, membership: MembershipCheck = .confirmed) -> MemberTrayContent {
        let options = MemberModerationOptions.resolve(canSilence: canSilence, canBan: canBan, isCreator: false, isSelf: false, isRestricted: isRestricted)
        return MemberTrayContent.resolve(pinned: nil, options: options, membership: membership)
    }

    private var regularMenu: MemberTrayContent { menu(canSilence: false, canBan: false) }

    private func step(
        _ pick: MemberTrayFollowUp,
        isBlocked: Bool = false,
        dmID: ConversationID? = nil,
        isAwaitingPayment: Bool = false,
        fee liveFee: FiatAmount?? = .none,
        menu: MemberTrayContent? = nil
    ) -> MemberTrayStep {
        MemberTrayStep.resolve(
            pick,
            userID: member,
            isBlocked: isBlocked,
            dmID: dmID,
            isAwaitingPayment: isAwaitingPayment,
            fee: liveFee ?? fee,
            menu: menu ?? regularMenu
        )
    }

    // MARK: - Message, rechecked at dismissal

    @Test("A priced start opens the confirmation with the member's fee")
    func priced_startsChatting() {
        #expect(step(.message(.startChatting(fee), sendTarget, recipientFee: fee)) == .startChatting(sendTarget, fee))
    }

    @Test("A DM that arrived between the tap and the dismissal opens free, with no payment")
    func dmArrivedAfterTap_opensFree() {
        #expect(step(.message(.startChatting(fee), sendTarget, recipientFee: fee), dmID: dmID) == .openChat(dmID))
        #expect(step(.message(.startChatting(fee), sendTarget, recipientFee: fee), dmID: dmID, fee: .some(nil)) == .openChat(dmID))
    }

    @Test("A fee that changed between the tap and the dismissal prices the chat at the new amount")
    func feeChangedAfterTap_usesLiveFee() {
        let raised = FiatAmount(value: 8, currency: .usd)
        #expect(step(.message(.startChatting(fee), sendTarget, recipientFee: fee), fee: raised) == .startChatting(sendTarget, raised))
    }

    @Test("A cached profile carrying a fee prices the dismissal over the fee the tray saw")
    func cachedFee_wins() {
        let raised = FiatAmount(value: 8, currency: .usd)
        let cached = Profile(displayName: "Verify B", phone: Optional<Phone>.none, email: nil, minDmChatInitFee: raised)
        #expect(MemberTrayStep.recipientFee(cached: cached, captured: fee) == raised)
    }

    @Test("A cached row with no fee, or no cached profile, keeps the fee the tray's full read saw")
    func cachedRowWithoutFee_keepsCaptured() {
        let row = Profile(displayName: "Verify B", phone: Optional<Phone>.none, email: nil)
        #expect(MemberTrayStep.recipientFee(cached: row, captured: fee) == fee)
        #expect(MemberTrayStep.recipientFee(cached: nil, captured: fee) == fee)
        #expect(MemberTrayStep.recipientFee(cached: nil, captured: nil) == nil)
    }

    @Test("A fee that can't be worked out at dismissal runs nothing, with no amount entry")
    func feeMissingAtDismissal_nothing() {
        #expect(step(.message(.startChatting(fee), sendTarget, recipientFee: fee), fee: .some(nil)) == .nothing)
    }

    @Test("A block between the tap and the dismissal runs nothing and never unblocks", arguments: [
        Flipcash.ProfilePinnedAction.startChatting(FiatAmount(value: 5, currency: .usd)),
        .openChat(.test(7)),
    ])
    func blockedAfterTap_nothing(_ pinned: Flipcash.ProfilePinnedAction) {
        #expect(step(.message(pinned, sendTarget, recipientFee: fee), isBlocked: true, dmID: dmID) == .nothing)
        #expect(step(.message(pinned, sendTarget, recipientFee: fee), isBlocked: true) == .nothing)
    }

    @Test("An unpriced pick never opens the amount screen")
    func unpriced_nothing() {
        #expect(step(.message(.startChattingUnpriced, sendTarget, recipientFee: fee)) == .nothing)
    }

    @Test("A fee that arrives after a disabled Message prices the chat at dismissal")
    func feeArrives_thenPriced() {
        let options = MemberModerationOptions.resolve(canSilence: false, canBan: false, isCreator: false, isSelf: false, isRestricted: false)
        #expect(MemberTrayContent.resolve(pinned: .startChattingUnpriced, options: options, membership: .confirmed).message == .disabled)
        #expect(MemberTrayContent.resolve(pinned: .startChatting(fee), options: options, membership: .confirmed).message == .enabled)
        #expect(step(.message(.startChatting(fee), sendTarget, recipientFee: fee)) == .startChatting(sendTarget, fee))
    }

    @Test("A repeat start while the last payment to the member waits on its DM runs nothing")
    func repeatWhileAwaiting_nothing() {
        #expect(step(.message(.startChatting(fee), sendTarget, recipientFee: fee), isAwaitingPayment: true) == .nothing)
    }

    @Test("A DM that went away between the tap and the dismissal runs nothing")
    func dmGoneAfterTap_nothing() {
        #expect(step(.message(.openChat(dmID), sendTarget, recipientFee: fee)) == .nothing)
    }

    // MARK: - ⋯ rows, rechecked at selection and dismissal

    @Test("Report opens the report flow for the tapped member")
    func report_targetsTappedMember() {
        #expect(step(.report) == .report(member))
    }

    @Test("Restrict and Remove run while the grant and the roster still allow them")
    func hostRows_stillAllowed() {
        #expect(step(.restrict(moderationTarget), menu: menu()) == .restrict(moderationTarget))
        #expect(step(.remove(moderationTarget), menu: menu()) == .remove(moderationTarget))
    }

    @Test("A revoked grant drops a queued Restrict or Remove")
    func revokedGrant_dropsHostRows() {
        #expect(step(.restrict(moderationTarget), menu: menu(canSilence: false)) == .nothing)
        #expect(step(.remove(moderationTarget), menu: menu(canBan: false)) == .nothing)
        #expect(step(.restrict(moderationTarget), menu: regularMenu) == .nothing)
    }

    @Test("A member the roster no longer confirms drops a queued Restrict or Remove", arguments: [
        MembershipCheck.pending, .notMember, .failed,
    ])
    func rosterDrop_dropsHostRows(_ membership: MembershipCheck) {
        #expect(step(.restrict(moderationTarget), menu: menu(membership: membership)) == .nothing)
        #expect(step(.remove(moderationTarget), menu: menu(membership: membership)) == .nothing)
    }

    @Test("A member restricted since the pick drops a queued Restrict")
    func restrictedSincePick_dropsRestrict() {
        #expect(step(.restrict(moderationTarget), menu: menu(isRestricted: true)) == .nothing)
    }

    @Test("An enabled row's callback checks the live grants and roster")
    func selection_checksLiveState() {
        #expect(menu().allows(.restrict))
        #expect(menu(isRestricted: true).allows(.lift))
        #expect(!menu(isRestricted: true).allows(.restrict))
        #expect(!menu(isRestricted: false).allows(.lift))
        #expect(!menu(canSilence: false, isRestricted: true).allows(.lift))
        #expect(!menu(isRestricted: true, membership: .notMember).allows(.lift))
        #expect(!menu(membership: .pending).allows(.remove))
        #expect(regularMenu.allows(.report))
        #expect(!menu().allows(.report))
    }
}

/// The post-payment wait, bound to the recipient who was paid.
@Suite("Paid chat wait")
struct PaidChatWaitTests {

    private let memberA = UserID()
    private let memberB = UserID()
    private let dmA = ConversationID.test(10)
    private let dmB = ConversationID.test(11)

    @Test("A's paid wait opens A's DM when it arrives")
    func paidWait_opensPaidDM() {
        var wait = PaidChatWait()
        wait.paymentSucceeded(to: memberA)
        #expect(wait.sheetDismissed(dmID: { _ in nil }, isScreenInFront: true) == nil)
        #expect(wait.awaitedRecipient == memberA)
        #expect(wait.dmArrived(dmA, of: memberA, isScreenInFront: true) == dmA)
        #expect(wait.awaitedRecipient == nil)
    }

    @Test("B's cancelled sheet and B's DM can't take over A's wait")
    func cancelledB_cannotHijackA() {
        var wait = PaidChatWait()
        wait.paymentSucceeded(to: memberA)
        _ = wait.sheetDismissed(dmID: { _ in nil }, isScreenInFront: true)

        // B opens and cancels a fee sheet: nothing paid.
        let bDM = dmB, b = memberB
        let cancelled = wait.sheetDismissed(dmID: { (user: UserID) -> ConversationID? in user == b ? bDM : nil }, isScreenInFront: true)
        #expect(cancelled == nil)
        #expect(wait.awaitedRecipient == memberA)

        // B's DM landing inside A's ten seconds doesn't navigate, and A's wait stays.
        #expect(wait.dmArrived(dmB, of: memberB, isScreenInFront: true) == nil)
        #expect(wait.awaitedRecipient == memberA)
        #expect(wait.dmArrived(dmA, of: memberA, isScreenInFront: true) == dmA)
    }

    @Test("Only A's own timeout ends A's wait")
    func otherTimeout_keepsWait() {
        var wait = PaidChatWait()
        wait.paymentSucceeded(to: memberA)
        _ = wait.sheetDismissed(dmID: { _ in nil }, isScreenInFront: true)
        wait.gaveUp(on: memberB)
        #expect(wait.awaitedRecipient == memberA)
        wait.gaveUp(on: memberA)
        #expect(wait.awaitedRecipient == nil)
        #expect(wait.dmArrived(dmA, of: memberA, isScreenInFront: true) == nil)
    }

    @Test("A payment to A is pending for A alone, until A's DM opens")
    func pending_isPerRecipient() {
        var wait = PaidChatWait()
        wait.paymentSucceeded(to: memberA)
        #expect(wait.isPending(for: memberA))
        #expect(!wait.isPending(for: memberB))
        _ = wait.sheetDismissed(dmID: { _ in nil }, isScreenInFront: true)
        #expect(wait.isPending(for: memberA))
        #expect(!wait.isPending(for: memberB))
        _ = wait.dmArrived(dmA, of: memberA, isScreenInFront: true)
        #expect(!wait.isPending(for: memberA))
    }

    @Test("A later payment to B takes a fresh wait of its own")
    func paymentToB_replacesWait() {
        var wait = PaidChatWait()
        wait.paymentSucceeded(to: memberA)
        _ = wait.sheetDismissed(dmID: { _ in nil }, isScreenInFront: true)
        wait.paymentSucceeded(to: memberB)
        #expect(wait.sheetDismissed(dmID: { _ in nil }, isScreenInFront: true) == nil)
        #expect(wait.awaitedRecipient == memberB)
        #expect(wait.dmArrived(dmA, of: memberA, isScreenInFront: true) == nil)
        #expect(wait.dmArrived(dmB, of: memberB, isScreenInFront: true) == dmB)
    }

    @Test("The paid recipient's DM already held is pushed at dismissal")
    func heldDM_pushedAtDismissal() {
        var wait = PaidChatWait()
        wait.paymentSucceeded(to: memberA)
        let aDM = dmA, a = memberA
        let pushed = wait.sheetDismissed(dmID: { (user: UserID) -> ConversationID? in user == a ? aDM : nil }, isScreenInFront: true)
        #expect(pushed == dmA)
        #expect(wait.awaitedRecipient == nil)
    }
}
