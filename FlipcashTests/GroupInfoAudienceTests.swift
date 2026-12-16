//
//  GroupInfoAudienceTests.swift
//  FlipcashTests
//

import Testing
@testable import Flipcash

@Suite("Group Info audience")
struct GroupInfoAudienceTests {

    private func audience(
        isPrivate: Bool = true,
        isMember: Bool = true,
        joinRequestCount: Int = 0,
        canInvite: Bool = false,
        canModerate: Bool = false
    ) -> GroupInfoAudience {
        GroupInfoAudience(
            isPrivate: isPrivate,
            isMember: isMember,
            joinRequestCount: joinRequestCount,
            canInvite: canInvite,
            canModerate: canModerate
        )
    }

    // MARK: - Menu

    @Test("A joined host with requests and invite permission gets Join Requests, then Invite Links, above the shipped items")
    func joinedHostWithRequestsAndInvite() {
        let audience = audience(joinRequestCount: 3, canInvite: true, canModerate: true)

        #expect(audience.menuItems == [
            .joinRequests(count: 3),
            .inviteLinks,
            .encryption,
            .moderation,
            .report(title: "Report Group"),
        ])
        #expect(!audience.showsJoinRequestsCard)
    }

    @Test("Without pending requests, Invite Links is the first item")
    func joinedHostWithoutRequests() {
        let audience = audience(canInvite: true, canModerate: true)

        #expect(audience.menuItems == [
            .inviteLinks,
            .encryption,
            .moderation,
            .report(title: "Report Group"),
        ])
        #expect(!audience.showsJoinRequestsCard)
    }

    @Test("A joined member without invite permission, denied or not yet resolved, gets no Invite Links")
    func joinedMemberWithoutInvite() {
        #expect(audience().menuItems == [
            .encryption,
            .report(title: "Report Group"),
        ])
    }

    @Test("The joined private menu leaves Mute to the page's own button")
    func joinedPrivateMenuHasNoMute() {
        #expect(!audience(canInvite: true, canModerate: true).menuItems.contains(.muteNotifications))
    }

    @Test("The Join Requests count is passed through uncapped")
    func joinRequestsCountUncapped() {
        #expect(audience(joinRequestCount: 250).menuItems.first == .joinRequests(count: 250))
    }

    @Test("Invite permission arriving late adds Invite Links, and revoking it takes the row away")
    func invitePermissionRefresh() {
        let unresolved = audience(joinRequestCount: 1)
        let granted = audience(joinRequestCount: 1, canInvite: true)
        let revoked = audience(joinRequestCount: 1, canInvite: false)

        #expect(!unresolved.menuItems.contains(.inviteLinks))
        #expect(Array(granted.menuItems.prefix(2)) == [.joinRequests(count: 1), .inviteLinks])
        #expect(!revoked.menuItems.contains(.inviteLinks))
    }

    @Test("The count falling to zero removes the row without bringing the card back")
    func requestsDrainToZero() {
        let drained = audience(joinRequestCount: 0)

        #expect(drained.menuItems.first == .encryption)
        #expect(!drained.showsJoinRequestsCard)
    }

    // MARK: - Card and row, one condition

    @Test("A host whose membership has not resolved keeps the shipped card, with no menu row and \"Report\"")
    func unresolvedHostKeepsCard() {
        let audience = audience(isMember: false, joinRequestCount: 2, canInvite: true)

        #expect(audience.showsJoinRequestsCard)
        #expect(audience.menuItems == [.encryption, .report(title: "Report")])
    }

    @Test("When membership resolves, the card goes and the row arrives in the same value")
    func membershipResolvingSwapsCardForRow() {
        for isMember in [false, true] {
            let audience = audience(isMember: isMember, joinRequestCount: 2)
            let hasRow = audience.menuItems.first == .joinRequests(count: 2)

            #expect(audience.showsJoinRequestsCard != hasRow, "exactly one of card and row while the host gate holds")
            #expect(hasRow == isMember)
        }
    }

    // MARK: - Page sections

    @Test("A joined private viewer gets no description and no Balance Requirements")
    func joinedPrivateHidesDescriptionAndRequirements() {
        let audience = audience()

        #expect(!audience.showsDescription)
        #expect(!audience.showsRequirements)
    }

    @Test("A private non-member or pending requester keeps the description and Balance Requirements")
    func privateNonMemberKeepsDescriptionAndRequirements() {
        let audience = audience(isMember: false)

        #expect(audience.showsDescription)
        #expect(audience.showsRequirements)
    }

    @Test("A public viewer keeps both, member or not")
    func publicKeepsDescriptionAndRequirements() {
        for isMember in [false, true] {
            let audience = audience(isPrivate: false, isMember: isMember)

            #expect(audience.showsDescription)
            #expect(audience.showsRequirements)
        }
    }

    // MARK: - Audiences that keep the shipped menu

    @Test("A public member keeps the shipped menu, whatever the invite flag says")
    func publicMember() {
        let audience = audience(isPrivate: false, canInvite: true, canModerate: true)

        #expect(audience.menuItems == [
            .encryption,
            .muteNotifications,
            .moderation,
            .report(title: "Report"),
        ])
        #expect(!audience.isJoinedPrivate)
    }

    @Test("A public non-member keeps the shipped menu")
    func publicNonMember() {
        #expect(audience(isPrivate: false, isMember: false).menuItems == [.encryption, .report(title: "Report")])
    }

    @Test("A private non-member or pending requester keeps the shipped menu, with no Invite Links")
    func privateNonMember() {
        let audience = audience(isMember: false, canInvite: true)

        #expect(audience.menuItems == [.encryption, .report(title: "Report")])
        #expect(!audience.showsJoinRequestsCard)
    }
}
