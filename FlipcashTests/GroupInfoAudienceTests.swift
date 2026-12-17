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
        canModerate: Bool = false
    ) -> GroupInfoAudience {
        GroupInfoAudience(
            isPrivate: isPrivate,
            isMember: isMember,
            joinRequestCount: joinRequestCount,
            canModerate: canModerate
        )
    }

    // MARK: - Menu

    @Test("A joined host with requests gets Join Requests first, then Encryption, with no Invite Links row")
    func joinedHostWithRequests() {
        let audience = audience(joinRequestCount: 3, canModerate: true)

        #expect(audience.menuItems == [
            .joinRequests(count: 3),
            .encryption,
            .moderation,
            .report(title: "Report Group"),
        ])
        #expect(!audience.showsJoinRequestsCard)
    }

    @Test("Without pending requests, Encryption is the first item, with no gap above it")
    func joinedHostWithoutRequests() {
        let audience = audience(canModerate: true)

        #expect(audience.menuItems == [
            .encryption,
            .moderation,
            .report(title: "Report Group"),
        ])
        #expect(!audience.showsJoinRequestsCard)
    }

    @Test("A joined member gets Encryption and Report Group")
    func joinedMember() {
        #expect(audience().menuItems == [
            .encryption,
            .report(title: "Report Group"),
        ])
    }

    @Test("The joined private menu leaves Mute to the page's own button")
    func joinedPrivateMenuHasNoMute() {
        #expect(!audience(canModerate: true).menuItems.contains(.muteNotifications))
    }

    @Test("The Join Requests count is passed through uncapped")
    func joinRequestsCountUncapped() {
        #expect(audience(joinRequestCount: 250).menuItems.first == .joinRequests(count: 250))
    }

    @Test("Requests arriving put Join Requests directly above Encryption")
    func requestsArrive() {
        #expect(Array(audience(joinRequestCount: 1).menuItems.prefix(2)) == [.joinRequests(count: 1), .encryption])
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
        let audience = audience(isMember: false, joinRequestCount: 2)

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

    @Test("A public member keeps the shipped menu")
    func publicMember() {
        let audience = audience(isPrivate: false, canModerate: true)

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

    @Test("A private non-member or pending requester keeps the shipped menu")
    func privateNonMember() {
        let audience = audience(isMember: false)

        #expect(audience.menuItems == [.encryption, .report(title: "Report")])
        #expect(!audience.showsJoinRequestsCard)
    }
}
