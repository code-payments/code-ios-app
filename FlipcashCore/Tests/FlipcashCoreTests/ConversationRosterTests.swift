//
//  ConversationRosterTests.swift
//  FlipcashCoreTests
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Testing
import Foundation
@testable import FlipcashCore

/// Roster updates and group membership: the two pieces of group state the client derives rather than
/// reads off the chat metadata. Roster updates are convergent by summary version rather than
/// sequenced, and membership is inferred from where a chat came from, so both have to hold under
/// out-of-order and repeated delivery.
@Suite("Conversation roster + group membership")
struct ConversationRosterTests {

    private func conversationID(_ byte: UInt8) -> ConversationID {
        ConversationID(data: Data(repeating: byte, count: 32))
    }

    private func userID(_ byte: UInt8) -> UserID {
        UUID(uuid: (byte, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
    }

    private func member(_ byte: UInt8, name: String? = nil) -> ConversationMember {
        ConversationMember(userID: userID(byte), displayName: name ?? "member-\(byte)")
    }

    private func group(
        _ byte: UInt8,
        lastActivity: TimeInterval = 0,
        members: [ConversationMember] = [],
        memberCount: UInt64 = 0,
        version: UInt64 = 0
    ) -> Conversation {
        Conversation(
            id: conversationID(byte),
            members: members,
            lastMessage: nil,
            lastActivity: Date(timeIntervalSince1970: lastActivity),
            type: .group,
            rosterSummary: ConversationRosterSummary(memberCount: memberCount, version: version)
        )
    }

    private func joined(_ member: ConversationMember, memberCount: UInt64, version: UInt64) -> DecodedRosterUpdate {
        DecodedRosterUpdate(
            rosterSummary: ConversationRosterSummary(memberCount: memberCount, version: version),
            change: .joined(member: member, chat: nil)
        )
    }

    private func left(_ userID: UserID, memberCount: UInt64, version: UInt64) -> DecodedRosterUpdate {
        DecodedRosterUpdate(
            rosterSummary: ConversationRosterSummary(memberCount: memberCount, version: version),
            change: .left(userID: userID)
        )
    }

    // MARK: - Roster updates

    @Test("A membership change advances the summary and keeps the cached member list")
    func membershipChangedKeepsMembers() {
        var store = ConversationStore()
        store.setFeed([group(1, members: [member(1), member(2)], memberCount: 2, version: 4)])

        let update = DecodedRosterUpdate(
            rosterSummary: ConversationRosterSummary(memberCount: 40, version: 5),
            change: .membershipChanged
        )
        store.applyRosterUpdates([update], in: conversationID(1))

        let conversation = store.conversations[0]
        #expect(conversation.members.map(\.userID) == [userID(1), userID(2)])
        #expect(conversation.rosterSummary == ConversationRosterSummary(memberCount: 40, version: 5))
    }

    @Test("A membership change at or below the cached version is dropped")
    func membershipChangedStaleVersionDropped() {
        var store = ConversationStore()
        store.setFeed([group(1, members: [member(1)], memberCount: 1, version: 5)])

        let update = DecodedRosterUpdate(
            rosterSummary: ConversationRosterSummary(memberCount: 99, version: 5),
            change: .membershipChanged
        )
        store.applyRosterUpdates([update], in: conversationID(1))

        #expect(store.conversations[0].rosterSummary == ConversationRosterSummary(memberCount: 1, version: 5))
    }

    @Test("A join appends the member and advances the summary")
    func joinAppendsMember() {
        var store = ConversationStore()
        store.setFeed([group(1, members: [member(1)], memberCount: 1, version: 4)])

        store.applyRosterUpdates([joined(member(2), memberCount: 2, version: 5)], in: conversationID(1))

        let conversation = store.conversations[0]
        #expect(conversation.members.map(\.userID) == [userID(1), userID(2)])
        #expect(conversation.rosterSummary == ConversationRosterSummary(memberCount: 2, version: 5))
    }

    @Test("A leave removes the member and advances the summary")
    func leaveRemovesMember() {
        var store = ConversationStore()
        store.setFeed([group(1, members: [member(1), member(2)], memberCount: 2, version: 4)])

        store.applyRosterUpdates([left(userID(1), memberCount: 1, version: 5)], in: conversationID(1))

        let conversation = store.conversations[0]
        #expect(conversation.members.map(\.userID) == [userID(2)])
        #expect(conversation.rosterSummary.memberCount == 1)
    }

    @Test("Out-of-order updates apply in version order")
    func updatesApplyInVersionOrder() {
        var store = ConversationStore()
        store.setFeed([group(1, members: [member(1)], memberCount: 1, version: 4)])

        // The leave (v6) is delivered ahead of the join (v5) it depends on.
        store.applyRosterUpdates([
            left(userID(2), memberCount: 1, version: 6),
            joined(member(2), memberCount: 2, version: 5),
        ], in: conversationID(1))

        let conversation = store.conversations[0]
        #expect(conversation.members.map(\.userID) == [userID(1)])
        #expect(conversation.rosterSummary.version == 6)
    }

    @Test("An update at or below the cached version is dropped")
    func staleUpdatesAreDropped() {
        var store = ConversationStore()
        store.setFeed([group(1, members: [member(1)], memberCount: 1, version: 5)])

        store.applyRosterUpdates([
            joined(member(2), memberCount: 2, version: 5),
            joined(member(3), memberCount: 2, version: 4),
        ], in: conversationID(1))

        let conversation = store.conversations[0]
        #expect(conversation.members.map(\.userID) == [userID(1)])
        #expect(conversation.rosterSummary.version == 5)
    }

    @Test("Redelivering the same join twice leaves one member")
    func redeliveryIsIdempotent() {
        var store = ConversationStore()
        store.setFeed([group(1, members: [member(1)], memberCount: 1, version: 4)])
        let update = joined(member(2), memberCount: 2, version: 5)

        store.applyRosterUpdates([update], in: conversationID(1))
        store.applyRosterUpdates([update], in: conversationID(1))

        #expect(store.conversations[0].members.map(\.userID) == [userID(1), userID(2)])
    }

    @Test("A join for a member already on the roster replaces their record")
    func joinReplacesExistingMember() {
        var store = ConversationStore()
        store.setFeed([group(1, members: [member(2, name: "old")], memberCount: 1, version: 4)])

        store.applyRosterUpdates([joined(member(2, name: "new"), memberCount: 1, version: 5)], in: conversationID(1))

        #expect(store.conversations[0].members.map(\.displayName) == ["new"])
    }

    @Test("An unidentified joiner still advances the member count")
    func unidentifiedJoinerAdvancesCount() {
        var store = ConversationStore()
        store.setFeed([group(1, members: [member(1)], memberCount: 1, version: 4)])
        let anonymous = ConversationMember(userID: nil, displayName: "someone")

        store.applyRosterUpdates([joined(anonymous, memberCount: 2, version: 5)], in: conversationID(1))

        let conversation = store.conversations[0]
        #expect(conversation.members.map(\.userID) == [userID(1)])
        #expect(conversation.rosterSummary.memberCount == 2)
    }

    @Test("A roster update for a chat the store doesn't hold is a no-op")
    func rosterUpdateForUnknownChatIsIgnored() {
        var store = ConversationStore()
        store.setFeed([group(1, memberCount: 1, version: 4)])

        store.applyRosterUpdates([joined(member(2), memberCount: 2, version: 5)], in: conversationID(9))

        #expect(store.conversations.count == 1)
        #expect(store.conversations[0].rosterSummary.version == 4)
    }

    // MARK: - Membership

    @Test("A DM is always a member chat; an unjoined group is not")
    func dmIsAlwaysAMember() {
        var store = ConversationStore()
        let dm = Conversation(id: conversationID(1), members: [], lastMessage: nil, lastActivity: .distantPast, type: .tipDm)
        store.setFeed([dm, group(2)])

        #expect(store.isMember(of: dm))
        #expect(!store.isMember(of: group(2)))
    }

    @Test("A group seated after a feed was requested survives that feed landing without it")
    func seatedGroupSurvivesStaleGroupFeed() {
        var store = ConversationStore()
        store.setGroupFeed([group(1, lastActivity: 100)])

        let mark = store.groupFeedMark
        // Joined, and created, while the request is in flight.
        store.apply(.metadataRefresh(group(2, lastActivity: 200)))
        store.setMembership(true, in: conversationID(2))
        store.apply(.metadataRefresh(group(3, lastActivity: 300)))
        store.setMembership(true, in: conversationID(3))

        let departed = store.setGroupFeed([group(1, lastActivity: 100)], requestedAt: mark)

        #expect(departed.isEmpty)
        #expect(store.contains(conversationID(2)))
        #expect(store.contains(conversationID(3)))
        #expect(store.joinedGroups == [conversationID(1), conversationID(2), conversationID(3)])
    }

    @Test("A group left after a feed was requested stays left when that feed still lists it")
    func leftGroupStaysLeftOnStaleGroupFeed() {
        var store = ConversationStore()
        store.setGroupFeed([group(1, lastActivity: 100), group(2, lastActivity: 200)])

        let mark = store.groupFeedMark
        store.setMembership(false, in: conversationID(2))

        let departed = store.setGroupFeed([group(1, lastActivity: 100), group(2, lastActivity: 200)], requestedAt: mark)

        #expect(departed.isEmpty)
        #expect(store.joinedGroups == [conversationID(1)])
        #expect(store.contains(conversationID(2)))
        #expect(!store.isMember(of: group(2)))
    }

    @Test("A group left, then listed by a feed requested after the leave, is joined again")
    func leftGroupRejoinedByFreshGroupFeed() {
        var store = ConversationStore()
        store.setGroupFeed([group(2, lastActivity: 200)])
        store.setMembership(false, in: conversationID(2))

        store.setGroupFeed([group(2, lastActivity: 200)], requestedAt: store.groupFeedMark)

        #expect(store.joinedGroups == [conversationID(2)])
        #expect(store.isMember(of: group(2)))
    }

    @Test("A group missing from a feed requested after it was seated is still dropped")
    func seatedGroupDroppedByFreshGroupFeed() {
        var store = ConversationStore()
        store.apply(.metadataRefresh(group(2, lastActivity: 200)))
        store.setMembership(true, in: conversationID(2))

        let departed = store.setGroupFeed([], requestedAt: store.groupFeedMark)

        #expect(departed == [conversationID(2)])
        #expect(!store.contains(conversationID(2)))
        #expect(store.joinedGroups.isEmpty)
    }

    @Test("The group feed seats membership for the groups it returns")
    func groupFeedSeatsMembership() {
        var store = ConversationStore()

        let departed = store.setGroupFeed([group(1, lastActivity: 100), group(2, lastActivity: 200)])

        #expect(departed.isEmpty)
        #expect(store.joinedGroups == [conversationID(1), conversationID(2)])
        #expect(store.conversations.map(\.id) == [conversationID(2), conversationID(1)])
    }

    @Test("A group missing from a later feed is reported departed and dropped")
    func departedGroupIsDropped() {
        var store = ConversationStore()
        store.setGroupFeed([group(1, lastActivity: 100), group(2, lastActivity: 200)])

        let departed = store.setGroupFeed([group(2, lastActivity: 200)])

        #expect(departed == [conversationID(1)])
        #expect(store.conversations.map(\.id) == [conversationID(2)])
        #expect(store.joinedGroups == [conversationID(2)])
    }

    @Test("The group feed leaves an unjoined group in the store")
    func unjoinedGroupSurvivesTheFeed() {
        var store = ConversationStore()
        // A group reached by a /chat/{id} link: in the store so its screen can offer the join, and
        // absent from a feed that only carries joined chats.
        store.apply(.metadataRefresh(group(9, lastActivity: 50)))

        let departed = store.setGroupFeed([group(1, lastActivity: 100)])

        #expect(departed.isEmpty)
        #expect(store.conversations.map(\.id).contains(conversationID(9)))
        #expect(!store.isMember(of: group(9)))
    }

    @Test("The group feed leaves the DM feeds alone")
    func groupFeedLeavesDMsAlone() {
        var store = ConversationStore()
        let dm = Conversation(id: conversationID(5), members: [], lastMessage: nil, lastActivity: Date(timeIntervalSince1970: 300), type: .tipDm)
        store.setFeed([dm])

        store.setGroupFeed([group(1, lastActivity: 100)])

        #expect(store.conversations.map(\.id) == [conversationID(5), conversationID(1)])
    }

    @Test("setMembership records a join and a leave")
    func setMembershipRecordsBothWays() {
        var store = ConversationStore()
        store.apply(.metadataRefresh(group(1)))

        store.setMembership(true, in: conversationID(1))
        #expect(store.isMember(of: group(1)))

        store.setMembership(false, in: conversationID(1))
        #expect(!store.isMember(of: group(1)))
    }

    @Test("A leave keeps the chat in the store")
    func leaveKeepsTheChat() {
        var store = ConversationStore()
        store.setGroupFeed([group(1, lastActivity: 100)])

        store.setMembership(false, in: conversationID(1))

        // The screen the user left from is still on top and needs the chat to draw its gate.
        #expect(store.conversations.map(\.id) == [conversationID(1)])
        #expect(!store.isMember(of: group(1)))
    }

    @Test("Seeded memberships survive a later group feed that repeats them")
    func seededMembershipsSurviveTheFeed() {
        var store = ConversationStore()
        store.seedMemberships([conversationID(1)])
        store.apply(.metadataRefresh(group(1)))

        #expect(store.isMember(of: group(1)))

        let departed = store.setGroupFeed([group(1, lastActivity: 100)])
        #expect(departed.isEmpty)
        #expect(store.isMember(of: group(1)))
    }

    @Test("A seeded membership the group feed doesn't repeat is a departure")
    func seededMembershipAbsentFromFeedDeparts() {
        var store = ConversationStore()
        store.seedMemberships([conversationID(1)])
        store.apply(.metadataRefresh(group(1)))

        let departed = store.setGroupFeed([])

        #expect(departed == [conversationID(1)])
        #expect(store.conversations.isEmpty)
    }

    @Test("A metadata refresh doesn't clobber membership")
    func metadataRefreshPreservesMembership() {
        var store = ConversationStore()
        store.setGroupFeed([group(1, lastActivity: 100)])

        store.apply(.metadataRefresh(group(1, lastActivity: 200, memberCount: 9, version: 3)))

        #expect(store.isMember(of: group(1)))
        #expect(store.conversations[0].rosterSummary.memberCount == 9)
    }

    @Test("A rosterChanged stream event reaches the store's roster")
    func rosterChangedEventApplies() {
        var store = ConversationStore()
        store.setFeed([group(1, members: [member(1)], memberCount: 1, version: 4)])

        store.apply(.rosterChanged(conversationID: conversationID(1), updates: [joined(member(2), memberCount: 2, version: 5)]))

        #expect(store.conversations[0].members.map(\.userID) == [userID(1), userID(2)])
    }

    // MARK: - Partial rosters

    @Test("A metadata refresh carrying a roster subset keeps the members it leaves out")
    func metadataRefreshKeepsOmittedMembers() {
        var store = ConversationStore()
        store.setFeed([group(1, members: [member(1), member(2), member(3)], memberCount: 3, version: 4)])

        store.apply(.metadataRefresh(group(1, members: [member(1)], memberCount: 3, version: 4)))

        #expect(Set(store.conversations[0].members.compactMap(\.userID)) == [userID(1), userID(2), userID(3)])
    }

    @Test("A group feed carrying a roster subset keeps the members it leaves out")
    func groupFeedKeepsOmittedMembers() {
        var store = ConversationStore()
        store.setGroupFeed([group(1, members: [member(1), member(2), member(3)], memberCount: 3, version: 4)])

        store.setGroupFeed([group(1, members: [member(1)], memberCount: 3, version: 4)])

        #expect(Set(store.conversations[0].members.compactMap(\.userID)) == [userID(1), userID(2), userID(3)])
    }

    @Test("A member learned from a join survives the next group feed load")
    func joinedMemberSurvivesGroupFeed() {
        var store = ConversationStore()
        store.setGroupFeed([group(1, members: [member(1)], memberCount: 1, version: 4)])
        store.applyRosterUpdates([joined(member(2), memberCount: 2, version: 5)], in: conversationID(1))

        store.setGroupFeed([group(1, members: [member(1)], memberCount: 2, version: 5)])

        #expect(store.conversations[0].members.contains { $0.userID == userID(2) })
    }

    @Test("A refreshed member's record replaces the stored one")
    func refreshedMemberWins() {
        var store = ConversationStore()
        store.setFeed([group(1, members: [member(1, name: "Old"), member(2)], memberCount: 2, version: 4)])

        store.apply(.metadataRefresh(group(1, members: [member(1, name: "New")], memberCount: 2, version: 4)))

        let members = store.conversations[0].members
        #expect(members.filter { $0.userID == userID(1) }.map(\.displayName) == ["New"])
        #expect(members.contains { $0.userID == userID(2) })
    }

    @Test("A leave still removes a member after a merging refresh")
    func leaveRemovesMemberAfterMerge() {
        var store = ConversationStore()
        store.setFeed([group(1, members: [member(1), member(2), member(3)], memberCount: 3, version: 4)])
        store.apply(.metadataRefresh(group(1, members: [member(1)], memberCount: 3, version: 4)))

        store.applyRosterUpdates([left(userID(2), memberCount: 2, version: 5)], in: conversationID(1))

        #expect(Set(store.conversations[0].members.compactMap(\.userID)) == [userID(1), userID(3)])
    }

    @Test("A DM refresh still replaces its roster outright")
    func dmRefreshReplacesRoster() {
        var store = ConversationStore()
        let dm = { (members: [ConversationMember]) in
            Conversation(
                id: self.conversationID(1),
                members: members,
                lastMessage: nil,
                lastActivity: Date(timeIntervalSince1970: 0),
                type: .tipDm
            )
        }
        store.setFeed([dm([member(1), member(2)])])

        store.apply(.metadataRefresh(dm([member(1)])))

        #expect(store.conversations[0].members.map(\.userID) == [userID(1)])
    }

    // MARK: - Stale rosters

    @Test("A stale group feed keeps the newer roster summary and doesn't bring back a member who left")
    func staleGroupFeedKeepsNewerRoster() {
        var store = ConversationStore()
        store.setGroupFeed([group(1, lastActivity: 100, members: [member(1), member(2)], memberCount: 2, version: 4)])
        let mark = store.groupFeedMark
        store.applyRosterUpdates([left(userID(2), memberCount: 1, version: 5)], in: conversationID(1))

        store.setGroupFeed([group(1, lastActivity: 200, members: [member(1), member(2)], memberCount: 2, version: 4)], requestedAt: mark)

        let conversation = store.conversations[0]
        #expect(conversation.rosterSummary == ConversationRosterSummary(memberCount: 1, version: 5))
        #expect(conversation.members.map(\.userID) == [userID(1)])
        // Only the roster is held back.
        #expect(conversation.lastActivity == Date(timeIntervalSince1970: 200))
    }

    @Test("A stale metadata refresh or folder read keeps the newer roster", arguments: [4, 0] as [UInt64])
    func staleCopyKeepsNewerRoster(staleVersion: UInt64) {
        var store = ConversationStore()
        store.setGroupFeed([group(1, members: [member(1), member(2)], memberCount: 2, version: 4)])
        store.applyRosterUpdates([left(userID(2), memberCount: 1, version: 5)], in: conversationID(1))
        let stale = group(1, members: [member(1), member(2)], memberCount: 2, version: staleVersion)

        store.apply(.metadataRefresh(stale))
        store.mergeGroupFeed([stale])

        #expect(store.conversations[0].rosterSummary == ConversationRosterSummary(memberCount: 1, version: 5))
        #expect(store.conversations[0].members.map(\.userID) == [userID(1)])
    }

    @Test("A newer fetched roster replaces the held summary and adds its members")
    func newerRosterWins() {
        var store = ConversationStore()
        store.setGroupFeed([group(1, members: [member(1)], memberCount: 1, version: 4)])

        store.setGroupFeed([group(1, members: [member(2)], memberCount: 2, version: 5)])

        #expect(store.conversations[0].rosterSummary == ConversationRosterSummary(memberCount: 2, version: 5))
        #expect(Set(store.conversations[0].members.compactMap(\.userID)) == [userID(1), userID(2)])
    }

    @Test("At an equal version, or with no version on either side, the fetched roster applies", arguments: [4, 0] as [UInt64])
    func equalVersionApplies(version: UInt64) {
        var store = ConversationStore()
        store.setGroupFeed([group(1, members: [member(1)], memberCount: 1, version: version)])

        store.setGroupFeed([group(1, members: [member(2)], memberCount: 2, version: version)])

        #expect(store.conversations[0].rosterSummary == ConversationRosterSummary(memberCount: 2, version: version))
        #expect(Set(store.conversations[0].members.compactMap(\.userID)) == [userID(1), userID(2)])
    }

    @Test("A stale partial roster refreshes the members it shares, except one who joined after it")
    func stalePartialRosterRefreshesSharedMembers() {
        var store = ConversationStore()
        store.setGroupFeed([group(1, members: [member(1, name: "Old"), member(2), member(3)], memberCount: 3, version: 4)])
        let rejoined = ConversationMember(userID: userID(2), displayName: "Rejoined", version: 6)
        store.applyRosterUpdates([
            left(userID(2), memberCount: 2, version: 5),
            joined(rejoined, memberCount: 3, version: 6),
        ], in: conversationID(1))

        store.apply(.metadataRefresh(group(1, members: [member(1, name: "New"), member(2, name: "Before")], memberCount: 3, version: 4)))

        let names = store.conversations[0].members.map(\.displayName)
        #expect(Set(names) == ["New", "Rejoined", "member-3"])
        #expect(names.count == 3)
    }

    @Test("A stale feed doesn't put the viewer back on a roster they left")
    func staleFeedKeepsViewerOut() {
        var store = ConversationStore(selfUserID: userID(1))
        let joinedGroup = group(1, members: [member(1), member(2)], memberCount: 2, version: 4)
        store.setGroupFeed([joinedGroup])
        let mark = store.groupFeedMark
        store.applyRosterUpdates([left(userID(1), memberCount: 1, version: 5)], in: conversationID(1))
        store.setMembership(false, in: conversationID(1))

        store.setGroupFeed([joinedGroup], requestedAt: mark)

        #expect(store.joinedGroups.isEmpty)
        #expect(store.conversations[0].members.map(\.userID) == [userID(2)])
        #expect(store.conversations[0].rosterSummary == ConversationRosterSummary(memberCount: 1, version: 5))
    }

    @Test("A join response older than the held roster still adds the viewer, and nobody else")
    func staleJoinResponseAddsViewer() {
        var store = ConversationStore(selfUserID: userID(1))
        store.setFeed([group(1, members: [member(2)], memberCount: 1, version: 4)])
        // The change after the viewer's join (v5) lands ahead of the join's own response.
        store.applyRosterUpdates([
            DecodedRosterUpdate(rosterSummary: ConversationRosterSummary(memberCount: 3, version: 6), change: .membershipChanged)
        ], in: conversationID(1))

        store.setMembership(true, in: conversationID(1))
        store.apply(.metadataRefresh(group(1, members: [member(1), member(3)], memberCount: 2, version: 5)))

        #expect(Set(store.conversations[0].members.compactMap(\.userID)) == [userID(1), userID(2)])
        #expect(store.conversations[0].rosterSummary == ConversationRosterSummary(memberCount: 3, version: 6))
    }

    @Test("A partial group feed older than the held roster still adds the viewer it marks joined")
    func stalePartialFeedAddsViewer() {
        var store = ConversationStore(selfUserID: userID(1))
        store.apply(.metadataRefresh(group(1, members: [member(2)], memberCount: 3, version: 6)))
        let viewer = ConversationMember(userID: userID(1), displayName: "me", readPointer: MessageID(value: 7))

        store.mergeGroupFeed([group(1, members: [viewer, member(3)], memberCount: 2, version: 5)])

        #expect(store.joinedGroups == [conversationID(1)])
        #expect(Set(store.conversations[0].members.compactMap(\.userID)) == [userID(1), userID(2)])
        #expect(store.selfReadPointer(for: conversationID(1), selfUserID: userID(1)) == MessageID(value: 7))
        #expect(store.conversations[0].rosterSummary == ConversationRosterSummary(memberCount: 3, version: 6))
    }

    @Test("A partial group feed requested before the viewer left doesn't put them back")
    func stalePartialFeedKeepsViewerOut() {
        var store = ConversationStore(selfUserID: userID(1))
        let joinedGroup = group(1, members: [member(1), member(2)], memberCount: 2, version: 4)
        store.setGroupFeed([joinedGroup])
        let mark = store.groupFeedMark
        store.applyRosterUpdates([left(userID(1), memberCount: 1, version: 5)], in: conversationID(1))
        store.setMembership(false, in: conversationID(1))

        store.mergeGroupFeed([joinedGroup], requestedAt: mark)

        #expect(store.joinedGroups.isEmpty)
        #expect(store.conversations[0].members.map(\.userID) == [userID(2)])
        #expect(store.conversations[0].rosterSummary == ConversationRosterSummary(memberCount: 1, version: 5))
    }

    @Test("A stale feed still advances the viewer's READ pointer")
    func staleFeedAdvancesSelfReadPointer() {
        var store = ConversationStore(selfUserID: userID(1))
        let viewer = { (value: UInt64) in
            ConversationMember(userID: self.userID(1), displayName: "me", readPointer: MessageID(value: value))
        }
        store.setGroupFeed([group(1, members: [viewer(3), member(2)], memberCount: 2, version: 4)])
        store.applyRosterUpdates([left(userID(2), memberCount: 1, version: 5)], in: conversationID(1))

        store.apply(.metadataRefresh(group(1, members: [viewer(7), member(2)], memberCount: 2, version: 4)))

        #expect(store.selfReadPointer(for: conversationID(1), selfUserID: userID(1)) == MessageID(value: 7))
        #expect(store.conversations[0].members.map(\.userID) == [userID(1)])
    }
}
