//
//  MemberTrayDispatchTests.swift
//  FlipcashTests
//

import Foundation
import SwiftUI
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
    private let groupID = ConversationID.test(1)

    private var moderationTarget: ModerationTarget {
        ModerationTarget(conversationID: groupID, userID: member, firstName: "Verify", groupName: "Ski Trip")
    }

    private func menu(canSilence: Bool = true, canBan: Bool = true, isRestricted: Bool = false, membership: MembershipCheck = .confirmed) -> MemberTrayContent {
        let options = MemberModerationOptions.resolve(canSilence: canSilence, canBan: canBan, isCreator: false, isSelf: false, isRestricted: isRestricted)
        return MemberTrayContent.resolve(options: options, membership: membership)
    }

    private var regularMenu: MemberTrayContent { menu(canSilence: false, canBan: false) }

    private func step(
        _ pick: MemberTrayFollowUp,
        userID: UserID? = nil,
        capsule: MemberTrayCapsule = .viewProfile,
        menu: MemberTrayContent? = nil
    ) -> MemberTrayStep {
        MemberTrayStep.resolve(pick, userID: userID ?? member, capsule: capsule, menu: menu ?? regularMenu)
    }

    // MARK: - Capsule, rechecked on the tap and at dismissal

    @Test("T1: Message with a DM opens it, with no draft to write")
    func message_existingDM_opensIt() {
        #expect(step(.message(recipientName: "Verify B"), capsule: .openChat(dmID)) == .openChat(dmID))
    }

    @Test("T21: Message in a confirmed private group opens an empty composer proved by that group")
    func message_privateGroup_pendingDM() {
        let result = step(.message(recipientName: "Verify B"), capsule: .startChat(rosterProof: groupID))
        #expect(result == .startChat(PendingDM(recipient: member, recipientName: "Verify B", rosterProof: groupID, draft: "", source: .memberTray)))
        guard case .startChat(let dm) = result else {
            Issue.record("Expected a pending DM")
            return
        }
        #expect(dm.rosterProof == groupID)
        #expect(dm.draft.isEmpty)
    }

    @Test("A DM that appeared since the tap opens instead of a new composer")
    func message_dmSinceTap_opensIt() {
        #expect(step(.message(recipientName: "Verify B"), capsule: .openChat(dmID)) == .openChat(dmID))
    }

    @Test("View Profile opens the tapped member's full profile")
    func viewProfile_opensProfile() {
        #expect(step(.viewProfile, capsule: .viewProfile) == .viewProfile(member))
    }

    @Test("T25: Message whose capsule now reads View Profile opens nothing at dismissal")
    func message_nowViewProfile_nothing() {
        #expect(step(.message(recipientName: "Verify B"), capsule: .viewProfile) == .nothing)
    }

    @Test("View Profile whose capsule now reads Message opens nothing at dismissal")
    func viewProfile_nowMessage_nothing() {
        #expect(step(.viewProfile, capsule: .openChat(dmID)) == .nothing)
        #expect(step(.viewProfile, capsule: .startChat(rosterProof: groupID)) == .nothing)
    }

    @Test("T25: a tap whose live capsule moved since it was drawn hands nothing back")
    func tap_labelMoved_nothing() {
        // Blocked by the tap, or the private group no longer confirmed: the live capsule is View Profile.
        let blocked = MemberTrayCapsule.resolve(
            block: .blocked, dmID: dmID, groupID: groupID, isPrivate: true,
            viewerIsMember: true, memberCheck: .confirmed, viewerCheck: .confirmed
        )
        let unconfirmed = MemberTrayCapsule.resolve(
            block: .notBlocked, dmID: nil, groupID: groupID, isPrivate: true,
            viewerIsMember: true, memberCheck: .notMember, viewerCheck: .confirmed
        )
        #expect(MemberTrayFollowUp.capsuleTap(.message, live: blocked, recipientName: "Verify B") == nil)
        #expect(MemberTrayFollowUp.capsuleTap(.message, live: unconfirmed, recipientName: "Verify B") == nil)
        // The block list's refresh failed or hasn't landed by the tap, with a DM held.
        let unknown = MemberTrayCapsule.resolve(
            block: .unknown, dmID: dmID, groupID: groupID, isPrivate: true,
            viewerIsMember: true, memberCheck: .confirmed, viewerCheck: .confirmed
        )
        #expect(MemberTrayFollowUp.capsuleTap(.message, live: unknown, recipientName: "Verify B") == nil)
        #expect(step(.message(recipientName: "Verify B"), capsule: unknown) == .nothing)
        #expect(MemberTrayFollowUp.capsuleTap(.viewProfile, live: .openChat(dmID), recipientName: "Verify B") == nil)
    }

    @Test("A tap whose live capsule still reads the tapped label hands its pick back")
    func tap_labelHeld_picks() {
        #expect(MemberTrayFollowUp.capsuleTap(.message, live: .openChat(dmID), recipientName: "Verify B") == .message(recipientName: "Verify B"))
        #expect(MemberTrayFollowUp.capsuleTap(.message, live: .startChat(rosterProof: groupID), recipientName: "Verify B") == .message(recipientName: "Verify B"))
        #expect(MemberTrayFollowUp.capsuleTap(.viewProfile, live: .viewProfile, recipientName: "Verify B") == .viewProfile)
    }

    @Test("T26: the step acts for the member the tray was opened for")
    func step_targetsTrayMember() {
        let other = UserID()
        #expect(step(.viewProfile, userID: other) == .viewProfile(other))
        let result = step(.message(recipientName: "Other"), userID: other, capsule: .startChat(rosterProof: groupID))
        #expect(result == .startChat(PendingDM(recipient: other, recipientName: "Other", rosterProof: groupID, draft: "", source: .memberTray)))
        #expect(step(.report, userID: other) == .report(other))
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

    // MARK: - Lift Restriction, run once the tray has gone

    @Test("Lift runs while the grant, the roster and the restriction still allow it")
    func lift_stillAllowed() {
        #expect(step(.lift(moderationTarget), menu: menu(isRestricted: true)) == .lift(moderationTarget))
    }

    @Test("A revoked grant, a dropped member or a restriction already gone drops a queued Lift")
    func lift_noLongerAllowed_dropped() {
        #expect(step(.lift(moderationTarget), menu: menu(canSilence: false, isRestricted: true)) == .nothing)
        #expect(step(.lift(moderationTarget), menu: menu(isRestricted: true, membership: .notMember)) == .nothing)
        #expect(step(.lift(moderationTarget), menu: menu(isRestricted: false)) == .nothing)
        #expect(step(.lift(moderationTarget), menu: regularMenu) == .nothing)
    }

    @Test("Lift closes its tray as it's accepted, and a lift still running leaves a tray opened since")
    func delayedLift_keepsNewerTray() async throws {
        let first = MemberTrayTarget(groupID: groupID, userID: member)
        let second = MemberTrayTarget(groupID: groupID, userID: UserID())
        let held = HeldTray(first)
        let picks = MemberTrayPicks()

        picks.accept(.lift(moderationTarget), for: first, closing: held.binding)
        #expect(held.target == nil, "Lift left its tray open until the lift finished")

        // One pick per tray: a tap on another row while it closes is dropped.
        picks.accept(.report, for: first, closing: held.binding)
        let (trayTarget, action) = try #require(picks.take())
        #expect(picks.take() == nil)
        #expect(trayTarget == first)
        #expect(action == .lift(moderationTarget))

        let resolved = MemberTrayStep.resolve(action, userID: trayTarget.userID, capsule: .viewProfile, menu: menu(isRestricted: true))
        guard case .lift(let liftTarget) = resolved else {
            Issue.record("Expected Lift, got \(resolved)")
            return
        }
        let gate = LiftGate()
        let run = picks.run(lift: liftTarget, with: gate.lift)
        while gate.started.isEmpty {
            await Task.yield()
        }

        // The viewer opens another member's tray while the lift is still in flight.
        held.target = second
        gate.finish()
        await run.value

        #expect(held.target == second, "The lift's finish closed a tray opened since")
        #expect(gate.started == [moderationTarget])
        #expect(gate.started.first?.userID == member)
        #expect(gate.started.first?.firstName == "Verify")
    }

    @Test("A pick from a tray that has already gone is dropped and leaves the tray held now")
    func stalePick_keepsNewerTray() throws {
        let first = MemberTrayTarget(groupID: groupID, userID: member)
        let second = MemberTrayTarget(groupID: groupID, userID: UserID())
        let held = HeldTray(second)
        let picks = MemberTrayPicks()

        picks.accept(.lift(moderationTarget), for: first, closing: held.binding)
        #expect(held.target == second, "A stale pick closed the tray held now")
        #expect(picks.take() == nil, "A stale pick was queued for the next dismissal")

        // The tray held now still takes its own pick.
        picks.accept(.report, for: second, closing: held.binding)
        #expect(held.target == nil)
        let (trayTarget, action) = try #require(picks.take())
        #expect(trayTarget == second)
        #expect(action == .report)
    }

    @Test("A pick with no tray held is dropped")
    func stalePick_noTrayHeld() {
        let first = MemberTrayTarget(groupID: groupID, userID: member)
        let held = HeldTray(nil)
        let picks = MemberTrayPicks()

        picks.accept(.lift(moderationTarget), for: first, closing: held.binding)
        #expect(held.target == nil)
        #expect(picks.take() == nil, "A pick with no tray held was queued for the next dismissal")
    }

    // MARK: - A tray opened from a DM mention

    @Test("Report from a DM's tray files a report on the tapped person alone")
    func dm_report_userOnly() {
        #expect(step(.report, menu: .directMessage) == .report(member))
    }

    @Test("A DM's tray runs no host action, even one handed back for a group")
    func dm_hostActions_dropped() {
        #expect(step(.restrict(moderationTarget), menu: .directMessage) == .nothing)
        #expect(step(.lift(moderationTarget), menu: .directMessage) == .nothing)
        #expect(step(.remove(moderationTarget), menu: .directMessage) == .nothing)
    }

    @Test("Message from a DM's tray whose capsule now reads View Profile opens nothing at dismissal")
    func dm_message_nowViewProfile_nothing() {
        let live = MemberTrayCapsule.resolveInDM(block: .blocked, dmID: dmID, currentDMID: .test(9), isCounterpart: false)
        #expect(step(.message(recipientName: "Verify B"), capsule: live, menu: .directMessage) == .nothing)
    }

    @Test("A pick from a DM's tray that has gone leaves the group tray held now")
    func dm_stalePick_keepsNewerTray() throws {
        let fromDM = MemberTrayTarget(dmID: .test(9), counterpart: nil, userID: member)
        let inGroup = MemberTrayTarget(groupID: groupID, userID: member)
        let held = HeldTray(inGroup)
        let picks = MemberTrayPicks()

        picks.accept(.report, for: fromDM, closing: held.binding)
        #expect(held.target == inGroup, "A DM tray's stale pick closed the group tray")
        #expect(picks.take() == nil)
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

/// The presenter's tray target, as `ConversationScreen` holds it.
@MainActor
private final class HeldTray {
    var target: MemberTrayTarget?

    init(_ target: MemberTrayTarget?) {
        self.target = target
    }

    var binding: Binding<MemberTrayTarget?> {
        Binding(get: { self.target }, set: { self.target = $0 })
    }
}

/// A lift that stays in flight until the test finishes it.
@MainActor
private final class LiftGate {
    private(set) var started: [ModerationTarget] = []
    private var continuation: CheckedContinuation<Void, Never>?

    func lift(_ target: ModerationTarget) async {
        started.append(target)
        await withCheckedContinuation { continuation = $0 }
    }

    func finish() {
        continuation?.resume()
        continuation = nil
    }
}
