//
//  GroupRostersTests.swift
//  FlipcashTests
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Foundation
import Testing
import FlipcashCore
@testable import Flipcash

@MainActor
@Suite("Private group rosters")
struct GroupRostersTests {

    private let group = ConversationID.test(1)

    private func member(_ name: String, id: UserID = UUID(), joinedAt seconds: TimeInterval = 0, version: UInt64 = 1) -> ConversationMember {
        ConversationMember(userID: id, displayName: name, joinedAt: Date(timeIntervalSince1970: seconds), version: version)
    }

    private func event(_ changes: [(RosterChange, UInt64)], in conversationID: ConversationID? = nil) -> ConversationStreamEvent {
        .rosterChanged(conversationID: conversationID ?? group, updates: changes.map { change, version in
            DecodedRosterUpdate(rosterSummary: ConversationRosterSummary(memberCount: 0, version: version), change: change)
        })
    }

    @Test("Orders the creator first, then the most recently joined")
    func ordering() async {
        let host = member("Host", joinedAt: 0)
        let early = member("Early", joinedAt: 10)
        let late = member("Late", joinedAt: 20)
        let rosters = GroupRosters.fixture { _ in [early, host, late] }

        await rosters.refresh(group)

        #expect(rosters.members(for: group, creator: host.userID).map(\.displayName) == ["Host", "Late", "Early"])
    }

    private func conversation(isPrivate: Bool, id: ConversationID? = nil) -> Conversation {
        Conversation(id: id ?? group, members: [], lastMessage: nil, lastActivity: .distantPast, type: .group, isPrivate: isPrivate)
    }

    @Test("A rostered member is confirmed in a private group")
    func confirmsVerifiedMember() async {
        let present = member("Present")
        let rosters = GroupRosters.fixture { _ in [present] }
        await rosters.refresh(group)

        #expect(rosters.membership(of: present.userID!, in: conversation(isPrivate: true)) == .confirmed)
    }

    @Test("Pending until the roster is read, then enabled for a member")
    func pendingThenConfirmed() async {
        let present = member("Present")
        var reads = 0
        let rosters = GroupRosters.fixture { _ in reads += 1; return [present] }
        let chat = conversation(isPrivate: true)

        #expect(rosters.membership(of: present.userID!, in: chat) == .pending)
        let answer = await rosters.checkMembership(of: present.userID!, in: chat)

        #expect(answer == .confirmed)
        #expect(rosters.membership(of: present.userID!, in: chat) == .confirmed)
        #expect(reads == 1)
    }

    @Test("Pending, then not a member when the roster omits them")
    func pendingThenNotMember() async {
        let rosters = GroupRosters.fixture { _ in [member("Present")] }
        let chat = conversation(isPrivate: true)
        let stranger = UUID()

        #expect(rosters.membership(of: stranger, in: chat) == .pending)
        #expect(await rosters.checkMembership(of: stranger, in: chat) == .notMember)
        #expect(rosters.membership(of: stranger, in: chat) == .notMember)
    }

    @Test("Pending, then failed when the read throws, and still pending to the sync check")
    func pendingThenFailed() async {
        let rosters = GroupRosters.fixture { _ in throw ErrorGetChat.denied }
        let chat = conversation(isPrivate: true)

        #expect(await rosters.checkMembership(of: UUID(), in: chat) == .failed)
        #expect(rosters.membership(of: UUID(), in: chat) == .pending)
    }

    @Test("A public group is confirmed without a read")
    func publicGroupUnchanged() async {
        var reads = 0
        let rosters = GroupRosters.fixture { _ in reads += 1; return [] }
        let chat = conversation(isPrivate: false)

        #expect(rosters.membership(of: UUID(), in: chat) == .confirmed)
        #expect(await rosters.checkMembership(of: UUID(), in: chat) == .confirmed)
        #expect(reads == 0)
    }

    @Test("A failed read keeps the roster unloaded")
    func failedRead() async {
        let rosters = GroupRosters.fixture { _ in throw ErrorGetChat.denied }

        await rosters.refresh(group)

        #expect(!rosters.isLoaded(group))
    }

    @Test("Stream changes are ignored until the roster is first read")
    func ignoresUnreadRoster() {
        let rosters = GroupRosters.fixture { _ in [] }

        rosters.apply(event([(.joined(member: member("New"), chat: nil), 2)]))

        #expect(!rosters.isLoaded(group))
    }

    @Test("A join and a leave from the stream update a read roster")
    func appliesStream() async {
        let stays = member("Stays")
        let leaves = member("Leaves")
        let rosters = GroupRosters.fixture { _ in [stays, leaves] }
        await rosters.refresh(group)

        rosters.apply(event([
            (.joined(member: member("New", version: 2), chat: nil), 2),
            (.left(userID: leaves.userID!), 3),
        ]))

        #expect(Set(rosters.members(for: group, creator: nil).map(\.displayName)) == ["Stays", "New"])
    }

    @Test("A trailing page doesn't bring back a member the stream saw leave")
    func trailingPageAfterLeave() async {
        let leaves = member("Leaves", version: 2)
        var page = [leaves]
        let rosters = GroupRosters.fixture { _ in page }
        await rosters.refresh(group)
        rosters.apply(event([(.left(userID: leaves.userID!), 3)]))

        page = [leaves]
        await rosters.refresh(group)

        #expect(rosters.members(for: group, creator: nil).isEmpty)
    }

    @Test("A page doesn't replace an entry the stream delivered at a newer version")
    func keepsNewerVersion() async {
        let id = UUID()
        var page = [member("Old", id: id, version: 1)]
        let rosters = GroupRosters.fixture { _ in page }
        await rosters.refresh(group)
        rosters.apply(event([(.joined(member: member("Rejoined", id: id, version: 2), chat: nil), 2)]))

        page = [member("Old", id: id, version: 1)]
        await rosters.refresh(group)

        #expect(rosters.members(for: group, creator: nil).map(\.displayName) == ["Rejoined"])
    }

    @Test("A removal the stream doesn't name drops the member on the re-read the count change triggers")
    func undisclosedRemovalRereads() async {
        let host = member("Host")
        let banned = member("Banned")
        var served = [host, banned]
        let rosters = GroupRosters.fixture { _ in served }
        await rosters.refresh(group)
        #expect(rosters.members(for: group, creator: host.userID).count == 2)

        served = [host]
        rosters.apply(event([(.membershipChanged, 2)]))
        // The re-read is a task the apply starts; yield until it lands.
        for _ in 0..<50 where rosters.members(for: group, creator: nil).count != 1 {
            await Task.yield()
        }

        #expect(rosters.members(for: group, creator: host.userID).map(\.displayName) == ["Host"])
    }

    @Test("Removing a member here drops them at once, and a trailing page can't bring them back")
    func localRemoval() async {
        let host = member("Host")
        let banned = member("Banned", version: 3)
        let rosters = GroupRosters.fixture { _ in [host, banned] }
        await rosters.refresh(group)

        rosters.remove(banned.userID!, from: group)
        #expect(rosters.members(for: group, creator: host.userID).map(\.displayName) == ["Host"])

        await rosters.refresh(group)
        #expect(rosters.members(for: group, creator: host.userID).map(\.displayName) == ["Host"])
    }

    @Test("A member the stream delivered while a read was in flight survives that read")
    func joinDuringReadSurvives() async {
        let host = member("Host")
        let newcomer = member("Newcomer", version: 2)
        var rosters: GroupRosters!
        var firstRead = true
        rosters = GroupRosters.fixture { [group] _ in
            if firstRead { firstRead = false; return [host] }
            // The stream delivers the join after the read was pinned, so the page lacks them.
            rosters.apply(.rosterChanged(conversationID: group, updates: [
                DecodedRosterUpdate(rosterSummary: ConversationRosterSummary(memberCount: 2, version: 2), change: .joined(member: newcomer, chat: nil))
            ]))
            return [host]
        }
        await rosters.refresh(group)
        await rosters.refresh(group)

        #expect(Set(rosters.members(for: group, creator: nil).map(\.displayName)) == ["Host", "Newcomer"])
    }

    // MARK: - An undisclosed removal while a re-read is slow, fails or trails

    /// Roster reads that wait until the test answers them, in the order they started.
    @MainActor
    private final class HeldReads {
        private var waiting: [Int: CheckedContinuation<GroupRosters.RosterRead, Error>] = [:]
        private(set) var started = 0

        func read() async throws -> GroupRosters.RosterRead {
            try await withCheckedThrowingContinuation { continuation in
                waiting[started] = continuation
                started += 1
            }
        }

        func waitUntilStarted(_ count: Int) async {
            for _ in 0..<500 where started < count { await Task.yield() }
        }

        /// Answers `read` with `page`, read at `version`, or at its newest member's when that is left out.
        func answer(_ read: Int, with page: [ConversationMember], version: UInt64? = nil) {
            let answer = GroupRosters.RosterRead(members: page, version: version ?? GroupRosters.newestVersion(of: page))
            waiting.removeValue(forKey: read)?.resume(returning: answer)
        }

        func fail(_ read: Int) {
            waiting.removeValue(forKey: read)?.resume(throwing: ErrorGetChat.denied)
        }
    }

    private func settle(until done: () -> Bool) async {
        for _ in 0..<500 where !done() { await Task.yield() }
    }

    /// A roster read at version 4 holding `host` and `banned`, with every later read held for the test.
    private func heldRoster(_ host: ConversationMember, _ banned: ConversationMember) async -> (GroupRosters, HeldReads) {
        await rosterRead(at: 4, [host, banned])
    }

    @Test("An unnamed membership change stops confirming anyone at once, while the re-read is slow, and still shows the list")
    func undisclosedRemoval_unconfirmedWhileRereading() async {
        let host = member("Host")
        let banned = member("Banned")
        let (rosters, reads) = await heldRoster(host, banned)
        let chat = conversation(isPrivate: true)
        #expect(rosters.membership(of: banned.userID!, in: chat) == .confirmed)

        rosters.apply(event([(.membershipChanged, 5)]))

        #expect(rosters.membership(of: banned.userID!, in: chat) == .pending)
        #expect(rosters.membership(of: host.userID!, in: chat) == .pending)
        #expect(rosters.members(for: group, creator: host.userID).count == 2)

        await reads.waitUntilStarted(2)
        reads.answer(1, with: [host], version: 5)
        await settle { rosters.membership(of: host.userID!, in: chat) != .pending }

        #expect(rosters.membership(of: banned.userID!, in: chat) == .notMember)
        #expect(rosters.membership(of: host.userID!, in: chat) == .confirmed)
        #expect(rosters.members(for: group, creator: host.userID).map(\.displayName) == ["Host"])
    }

    @Test("A failed re-read leaves the roster unconfirmed, a check fails rather than confirming, and the next read recovers it")
    func undisclosedRemoval_failedRereadThenRecovery() async {
        let host = member("Host")
        let banned = member("Banned")
        let (rosters, reads) = await heldRoster(host, banned)
        let chat = conversation(isPrivate: true)

        rosters.apply(event([(.membershipChanged, 5)]))
        await reads.waitUntilStarted(2)
        reads.fail(1)
        for _ in 0..<20 { await Task.yield() }

        #expect(rosters.membership(of: banned.userID!, in: chat) == .pending)
        #expect(rosters.members(for: group, creator: host.userID).count == 2)

        let failedCheck = Task { await rosters.checkMembership(of: banned.userID!, in: chat) }
        await reads.waitUntilStarted(3)
        reads.fail(2)
        #expect(await failedCheck.value == .failed)

        let recovered = Task { await rosters.checkMembership(of: banned.userID!, in: chat) }
        await reads.waitUntilStarted(4)
        reads.answer(3, with: [host], version: 5)
        #expect(await recovered.value == .notMember)
        #expect(rosters.membership(of: host.userID!, in: chat) == .confirmed)
    }

    @Test("A read that started before the change can't confirm the roster, landing before the re-read or after it")
    func undisclosedRemoval_olderReadCantRestoreProof() async {
        let host = member("Host")
        let banned = member("Banned")
        let (rosters, reads) = await heldRoster(host, banned)
        let chat = conversation(isPrivate: true)

        // Two reads already in flight when the change arrives, pinned before the removal.
        let early = Task { await rosters.refresh(group) }
        await reads.waitUntilStarted(2)
        let late = Task { await rosters.refresh(group) }
        await reads.waitUntilStarted(3)
        rosters.apply(event([(.membershipChanged, 5)]))
        await reads.waitUntilStarted(4)

        // One lands before the re-read: the list keeps the member, but nobody is confirmed.
        reads.answer(1, with: [host, banned], version: 4)
        await early.value
        #expect(rosters.membership(of: banned.userID!, in: chat) == .pending)
        #expect(rosters.membership(of: host.userID!, in: chat) == .pending)

        reads.answer(3, with: [host], version: 5)
        await settle { rosters.membership(of: banned.userID!, in: chat) == .notMember }
        #expect(rosters.membership(of: banned.userID!, in: chat) == .notMember)

        // The other lands after it and is dropped whole, so the removed member doesn't come back.
        reads.answer(2, with: [host, banned], version: 4)
        await late.value
        #expect(rosters.membership(of: banned.userID!, in: chat) == .notMember)
        #expect(rosters.members(for: group, creator: host.userID).map(\.displayName) == ["Host"])
    }

    @Test("While unconfirmed, the tray's capsule and host rows read from the roster neither start a chat nor run a removal")
    func undisclosedRemoval_trayGrantsNothing() async {
        let host = member("Host")
        let banned = member("Banned")
        let (rosters, reads) = await heldRoster(host, banned)
        let chat = conversation(isPrivate: true)
        let viewer = host.userID!
        let userID = banned.userID!

        func capsule() -> MemberTrayCapsule {
            MemberTrayCapsule.resolve(
                block: .notBlocked, dmID: nil, groupID: group, isPrivate: true, viewerIsMember: true,
                memberCheck: rosters.membership(of: userID, in: chat),
                viewerCheck: rosters.membership(of: viewer, in: chat)
            )
        }
        func menu() -> MemberTrayContent {
            MemberTrayContent.resolve(
                options: MemberModerationOptions.resolve(canSilence: true, canBan: true, isCreator: false, isSelf: false, isRestricted: false),
                membership: rosters.membership(of: userID, in: chat)
            )
        }
        let target = ModerationTarget(conversationID: group, userID: userID, firstName: "Banned", groupName: "Group")
        #expect(capsule() == .startChat(rosterProof: group))
        #expect(menu().allows(.remove))

        rosters.apply(event([(.membershipChanged, 5)]))

        #expect(capsule() == .viewProfile)
        #expect(MemberTrayStep.resolve(.message(recipientName: "Banned"), userID: userID, capsule: capsule(), menu: menu()) == .nothing)
        #expect(MemberTrayStep.resolve(.remove(target), userID: userID, capsule: capsule(), menu: menu()) == .nothing)
        #expect(MemberTrayStep.resolve(.restrict(target), userID: userID, capsule: capsule(), menu: menu()) == .nothing)

        await reads.waitUntilStarted(2)
        reads.answer(1, with: [host], version: 5)
        await settle { rosters.membership(of: userID, in: chat) != .pending }

        #expect(capsule() == .viewProfile)
        #expect(MemberTrayStep.resolve(.remove(target), userID: userID, capsule: capsule(), menu: menu()) == .nothing)
    }

    @Test("A held first read can't confirm anyone once an unnamed change arrives during it, and a named departure filters its page")
    func firstReadInFlight_changeKeepsItUnconfirmed() async {
        let host = member("Host")
        let banned = member("Banned")
        let left = member("Left")
        let reads = HeldReads()
        let rosters = GroupRosters { _ in try await reads.read() }
        let chat = conversation(isPrivate: true)

        let first = Task { await rosters.refresh(group) }
        await reads.waitUntilStarted(1)
        rosters.apply(event([(.left(userID: left.userID!), 5)]))
        rosters.apply(event([(.membershipChanged, 6)]))
        await reads.waitUntilStarted(2)

        // The first page was pinned before both changes.
        reads.answer(0, with: [host, banned, left], version: 4)
        await first.value

        #expect(rosters.isLoaded(group))
        #expect(rosters.membership(of: banned.userID!, in: chat) == .pending)
        #expect(rosters.membership(of: host.userID!, in: chat) == .pending)
        #expect(rosters.membership(of: left.userID!, in: chat) == .pending)
        #expect(Set(rosters.members(for: group, creator: nil).map(\.displayName)) == ["Host", "Banned"])

        reads.answer(1, with: [host], version: 6)
        await settle { rosters.membership(of: host.userID!, in: chat) != .pending }

        #expect(rosters.membership(of: host.userID!, in: chat) == .confirmed)
        #expect(rosters.membership(of: banned.userID!, in: chat) == .notMember)
        #expect(rosters.membership(of: left.userID!, in: chat) == .notMember)
    }

    @Test("A change to a group nobody has asked to read starts no read and loads nothing")
    func unreadGroup_changeStartsNoRead() async {
        let reads = HeldReads()
        let rosters = GroupRosters { _ in try await reads.read() }

        rosters.apply(event([(.membershipChanged, 2), (.left(userID: UUID()), 3), (.joined(member: member("New"), chat: nil), 4)]))
        for _ in 0..<20 { await Task.yield() }

        #expect(reads.started == 0)
        #expect(!rosters.isLoaded(group))
    }

    // MARK: - Roster versions: stale, equal, skipped and out of order

    /// A roster that saw an unnamed removal at version 6 and re-read without `banned`.
    private func rosterAfterRemovalAt6(_ host: ConversationMember, _ banned: ConversationMember) async -> (GroupRosters, HeldReads) {
        let (rosters, reads) = await heldRoster(host, banned)
        rosters.apply(event([(.membershipChanged, 6)]))
        await reads.waitUntilStarted(2)
        reads.answer(1, with: [host], version: 6)
        await settle { rosters.membership(of: host.userID!, in: conversation(isPrivate: true)) != .pending }
        return (rosters, reads)
    }

    @Test("A join delayed from before an unnamed removal can't restore the removed member once the re-read excludes them")
    func staleJoinAfterRemoval_rejected() async {
        let host = member("Host")
        let banned = member("Banned")
        let (rosters, _) = await rosterAfterRemovalAt6(host, banned)
        let chat = conversation(isPrivate: true)
        #expect(rosters.membership(of: banned.userID!, in: chat) == .notMember)

        rosters.apply(event([(.joined(member: member("Banned", id: banned.userID!, version: 5), chat: nil), 5)]))

        #expect(rosters.membership(of: banned.userID!, in: chat) == .notMember)
        #expect(rosters.members(for: group, creator: host.userID).map(\.displayName) == ["Host"])
    }

    @Test("A join delayed from before an unnamed removal, arriving while the re-read is held, doesn't survive that read")
    func staleJoinDuringReread_rejected() async {
        let host = member("Host")
        let banned = member("Banned")
        let (rosters, reads) = await heldRoster(host, banned)
        let chat = conversation(isPrivate: true)

        rosters.apply(event([(.membershipChanged, 6)]))
        await reads.waitUntilStarted(2)
        rosters.apply(event([(.joined(member: member("Banned", id: banned.userID!, version: 5), chat: nil), 5)]))
        reads.answer(1, with: [host], version: 6)
        await settle { rosters.membership(of: host.userID!, in: chat) != .pending }

        #expect(rosters.membership(of: host.userID!, in: chat) == .confirmed)
        #expect(rosters.membership(of: banned.userID!, in: chat) == .notMember)
    }

    @Test("An update at the version already applied changes nothing and starts no read")
    func equalVersion_rejected() async {
        let host = member("Host")
        let banned = member("Banned")
        let (rosters, reads) = await rosterAfterRemovalAt6(host, banned)
        let chat = conversation(isPrivate: true)

        rosters.apply(event([(.joined(member: member("Banned", id: banned.userID!, version: 6), chat: nil), 6)]))
        rosters.apply(event([(.membershipChanged, 6)]))
        for _ in 0..<20 { await Task.yield() }

        #expect(reads.started == 2)
        #expect(rosters.membership(of: banned.userID!, in: chat) == .notMember)
        #expect(rosters.membership(of: host.userID!, in: chat) == .confirmed)
    }

    @Test("A join at the next version is applied and confirmed without a read")
    func newerJoin_applied() async {
        let host = member("Host")
        let banned = member("Banned")
        let (rosters, reads) = await rosterAfterRemovalAt6(host, banned)
        let chat = conversation(isPrivate: true)
        let newcomer = member("Newcomer", version: 7)

        rosters.apply(event([(.joined(member: newcomer, chat: nil), 7)]))
        for _ in 0..<20 { await Task.yield() }

        #expect(reads.started == 2)
        #expect(rosters.membership(of: newcomer.userID!, in: chat) == .confirmed)
        #expect(rosters.membership(of: host.userID!, in: chat) == .confirmed)
    }

    @Test("A change seen before the first read is covered by a first page at its version, which rejects an older join after it")
    func versionBeforeFirstRead_rejectsOlderJoin() async {
        let host = member("Host")
        let banned = member("Banned")
        let reads = HeldReads()
        let rosters = GroupRosters { _ in try await reads.read() }
        let chat = conversation(isPrivate: true)

        rosters.apply(event([(.membershipChanged, 6)]))
        for _ in 0..<20 { await Task.yield() }
        #expect(reads.started == 0)
        #expect(!rosters.isLoaded(group))

        let first = Task { await rosters.refresh(group) }
        await reads.waitUntilStarted(1)
        reads.answer(0, with: [host], version: 6)
        await first.value
        rosters.apply(event([(.joined(member: member("Banned", id: banned.userID!, version: 5), chat: nil), 5)]))

        #expect(rosters.membership(of: banned.userID!, in: chat) == .notMember)
        #expect(rosters.membership(of: host.userID!, in: chat) == .confirmed)
    }

    @Test("A skipped version unconfirms the roster and reads it again, and the late update changes nothing")
    func skippedVersion_rereads() async {
        let host = member("Host")
        let banned = member("Banned")
        let (rosters, reads) = await heldRoster(host, banned)
        let chat = conversation(isPrivate: true)
        let newcomer = member("Newcomer", version: 5)
        let late = member("Late", version: 7)

        rosters.apply(event([(.joined(member: newcomer, chat: nil), 5)]))
        #expect(rosters.membership(of: newcomer.userID!, in: chat) == .confirmed)

        // Version 6, a removal the stream doesn't name, never arrives before 7.
        rosters.apply(event([(.joined(member: late, chat: nil), 7)]))
        #expect(rosters.membership(of: banned.userID!, in: chat) == .pending)
        #expect(rosters.membership(of: late.userID!, in: chat) == .pending)

        await reads.waitUntilStarted(2)
        reads.answer(1, with: [host, newcomer, late])
        await settle { rosters.membership(of: host.userID!, in: chat) != .pending }
        #expect(rosters.membership(of: banned.userID!, in: chat) == .notMember)
        #expect(rosters.membership(of: late.userID!, in: chat) == .confirmed)

        rosters.apply(event([(.membershipChanged, 6)]))
        for _ in 0..<20 { await Task.yield() }
        #expect(reads.started == 2)
        #expect(rosters.membership(of: host.userID!, in: chat) == .confirmed)
    }

    @Test("A batch delivered newest first is applied in version order")
    func batchOutOfOrder_appliedInOrder() async {
        let host = member("Host")
        let banned = member("Banned")
        let (rosters, reads) = await heldRoster(host, banned)
        let chat = conversation(isPrivate: true)
        let first = member("First", version: 5)
        let second = member("Second", version: 6)

        rosters.apply(event([(.joined(member: second, chat: nil), 6), (.joined(member: first, chat: nil), 5)]))
        for _ in 0..<20 { await Task.yield() }

        #expect(reads.started == 1)
        #expect(rosters.membership(of: first.userID!, in: chat) == .confirmed)
        #expect(rosters.membership(of: second.userID!, in: chat) == .confirmed)
    }

    @Test("Each group's version is its own: a newer version in one group doesn't make another's stale")
    func versionsPerGroup() async {
        let host = member("Host")
        let other = ConversationID.test(2)
        let rosters = GroupRosters { [group] id in GroupRosters.RosterRead(members: [host], version: id == group ? 5 : 8) }
        await rosters.refresh(group)
        await rosters.refresh(other)
        let newcomer = member("Newcomer", version: 6)

        rosters.apply(event([(.joined(member: member("Elsewhere", version: 9), chat: nil), 9)], in: other))
        rosters.apply(event([(.joined(member: newcomer, chat: nil), 6)]))
        rosters.apply(event([(.joined(member: newcomer, chat: nil), 8)], in: other))

        #expect(rosters.membership(of: newcomer.userID!, in: conversation(isPrivate: true)) == .confirmed)
        #expect(rosters.membership(of: newcomer.userID!, in: conversation(isPrivate: true, id: other)) == .notMember)
    }

    // MARK: - The page's roster version

    /// A roster whose first read landed at `version` listing `members`, with every later read held.
    private func rosterRead(at version: UInt64, _ members: [ConversationMember]) async -> (GroupRosters, HeldReads) {
        let reads = HeldReads()
        let rosters = GroupRosters { _ in try await reads.read() }
        let first = Task { await rosters.refresh(group) }
        await reads.waitUntilStarted(1)
        reads.answer(0, with: members, version: version)
        await first.value
        return (rosters, reads)
    }

    @Test("A first read at version 6 rejects a later-arriving join at or below 6 for someone it left out", arguments: [UInt64(5), 6])
    func firstReadWatermark_rejectsJoinAtOrBelow(joinVersion: UInt64) async {
        let host = member("Host")
        let removed = member("Removed", version: joinVersion)
        let (rosters, reads) = await rosterRead(at: 6, [host])
        let chat = conversation(isPrivate: true)

        rosters.apply(event([(.joined(member: removed, chat: nil), joinVersion)]))
        for _ in 0..<20 { await Task.yield() }

        #expect(reads.started == 1)
        #expect(rosters.membership(of: removed.userID!, in: chat) == .notMember)
        #expect(rosters.membership(of: host.userID!, in: chat) == .confirmed)
        #expect(rosters.members(for: group, creator: host.userID).map(\.displayName) == ["Host"])
    }

    @Test("A join at 5 that arrives while a read is in flight doesn't survive that read's page at 6 leaving them out")
    func midReadJoin_droppedByNewerPage() async {
        let host = member("Host")
        let removed = member("Removed", version: 5)
        let (rosters, reads) = await rosterRead(at: 4, [host])
        let chat = conversation(isPrivate: true)

        let reread = Task { await rosters.refresh(group) }
        await reads.waitUntilStarted(2)
        rosters.apply(event([(.joined(member: removed, chat: nil), 5)]))
        reads.answer(1, with: [host], version: 6)
        await reread.value

        #expect(rosters.membership(of: removed.userID!, in: chat) == .notMember)
        #expect(rosters.members(for: group, creator: host.userID).map(\.displayName) == ["Host"])
    }

    @Test("A join at 5 that arrives while a read is in flight survives that read's page at 4")
    func midReadJoin_survivesOlderPage() async {
        let host = member("Host")
        let newcomer = member("Newcomer", version: 5)
        let (rosters, reads) = await rosterRead(at: 4, [host])
        let chat = conversation(isPrivate: true)

        let reread = Task { await rosters.refresh(group) }
        await reads.waitUntilStarted(2)
        rosters.apply(event([(.joined(member: newcomer, chat: nil), 5)]))
        reads.answer(1, with: [host], version: 4)
        await reread.value

        #expect(rosters.membership(of: newcomer.userID!, in: chat) == .confirmed)
        #expect(rosters.membership(of: host.userID!, in: chat) == .confirmed)
    }

    @Test("A re-read whose page is older than the unnamed change can't confirm anyone, and a page at the change does")
    func staleReread_belowInvalidation_staysUnconfirmed() async {
        let host = member("Host")
        let banned = member("Banned")
        let (rosters, reads) = await rosterRead(at: 4, [host, banned])
        let chat = conversation(isPrivate: true)

        rosters.apply(event([(.membershipChanged, 6)]))
        await reads.waitUntilStarted(2)
        // The roster index trails the removal: the page is read at 5 and still lists them.
        reads.answer(1, with: [host, banned], version: 5)
        for _ in 0..<20 { await Task.yield() }

        #expect(rosters.membership(of: banned.userID!, in: chat) == .pending)
        #expect(rosters.membership(of: host.userID!, in: chat) == .pending)

        let check = Task { await rosters.checkMembership(of: banned.userID!, in: chat) }
        await reads.waitUntilStarted(3)
        reads.answer(2, with: [host], version: 6)
        #expect(await check.value == .notMember)
        #expect(rosters.membership(of: host.userID!, in: chat) == .confirmed)
    }

    @Test("A first read at version 6 followed by a stream update at 8 reads again for the missing 7")
    func pageVersion_isGapBaseline() async {
        let host = member("Host")
        let late = member("Late", version: 8)
        let (rosters, reads) = await rosterRead(at: 6, [host])
        let chat = conversation(isPrivate: true)

        rosters.apply(event([(.joined(member: late, chat: nil), 8)]))

        #expect(rosters.membership(of: host.userID!, in: chat) == .pending)
        await reads.waitUntilStarted(2)
        reads.answer(1, with: [host, late], version: 8)
        await settle { rosters.membership(of: host.userID!, in: chat) != .pending }
        #expect(rosters.membership(of: late.userID!, in: chat) == .confirmed)
    }

    // MARK: - Stale pages and the stream's changes between pages

    @Test("Once a page at 6 confirms a removal at 6, a later refresh answered at 5 can't bring the member back", arguments: [true, false])
    func confirmedRemoval_stalerPageCantRestore(named: Bool) async {
        let host = member("Host")
        let removed = member("Removed", version: 2)
        let (rosters, reads) = await rosterRead(at: 5, [host, removed])
        let chat = conversation(isPrivate: true)

        if named {
            rosters.apply(event([(.left(userID: removed.userID!), 6)]))
            let confirm = Task { await rosters.refresh(group) }
            await reads.waitUntilStarted(2)
            reads.answer(1, with: [host], version: 6)
            await confirm.value
        } else {
            rosters.apply(event([(.membershipChanged, 6)]))
            await reads.waitUntilStarted(2)
            reads.answer(1, with: [host], version: 6)
            await settle { rosters.membership(of: host.userID!, in: chat) != .pending }
        }
        #expect(rosters.membership(of: removed.userID!, in: chat) == .notMember)
        #expect(rosters.membership(of: host.userID!, in: chat) == .confirmed)

        // A lagging replica answers a later read at 5, still listing them.
        let stale = Task { await rosters.refresh(group) }
        await reads.waitUntilStarted(3)
        reads.answer(2, with: [host, removed], version: 5)
        await stale.value

        #expect(rosters.membership(of: removed.userID!, in: chat) == .notMember)
        #expect(rosters.membership(of: host.userID!, in: chat) == .confirmed)
        #expect(rosters.members(for: group, creator: host.userID).map(\.displayName) == ["Host"])
    }

    @Test("A read that started before the re-read and lands after it at the same version can't bring back the member it excluded")
    func olderReadAtSameVersion_cantRestore() async {
        let host = member("Host")
        let banned = member("Banned")
        let (rosters, reads) = await heldRoster(host, banned)
        let chat = conversation(isPrivate: true)

        let early = Task { await rosters.refresh(group) }
        await reads.waitUntilStarted(2)
        rosters.apply(event([(.membershipChanged, 5)]))
        await reads.waitUntilStarted(3)
        reads.answer(2, with: [host], version: 5)
        await settle { rosters.membership(of: banned.userID!, in: chat) == .notMember }

        // The older read was pinned before the removal but reports the same summary version.
        reads.answer(1, with: [host, banned], version: 5)
        await early.value

        #expect(rosters.membership(of: banned.userID!, in: chat) == .notMember)
        #expect(rosters.members(for: group, creator: host.userID).map(\.displayName) == ["Host"])
    }

    @Test("An unnamed removal at 6 before the first read keeps a first page at 4 from confirming anyone, and a page at 6 recovers")
    func unnamedRemovalBeforeFirstRead_olderPageCantConfirm() async {
        let host = member("Host")
        let removed = member("Removed", version: 2)
        let reads = HeldReads()
        let rosters = GroupRosters { _ in try await reads.read() }
        let chat = conversation(isPrivate: true)

        rosters.apply(event([(.membershipChanged, 6)]))
        let first = Task { await rosters.refresh(group) }
        await reads.waitUntilStarted(1)
        reads.answer(0, with: [host, removed], version: 4)
        await first.value

        #expect(rosters.isLoaded(group))
        #expect(rosters.membership(of: removed.userID!, in: chat) == .pending)
        #expect(rosters.membership(of: host.userID!, in: chat) == .pending)

        // The first page couldn't cover what the stream already saw, so it reads once more.
        await reads.waitUntilStarted(2)
        reads.answer(1, with: [host], version: 6)
        await settle { rosters.membership(of: host.userID!, in: chat) != .pending }

        #expect(rosters.membership(of: removed.userID!, in: chat) == .notMember)
        #expect(rosters.membership(of: host.userID!, in: chat) == .confirmed)
        #expect(reads.started == 2)
    }

    @Test("A join at 7 that arrives while the first read is in flight is kept on that read's page at 6, and its replay changes nothing")
    func firstReadInFlight_newerJoinKept() async {
        let host = member("Host")
        let joiner = member("Joiner", version: 7)
        let reads = HeldReads()
        let rosters = GroupRosters { _ in try await reads.read() }
        let chat = conversation(isPrivate: true)

        let first = Task { await rosters.refresh(group) }
        await reads.waitUntilStarted(1)
        rosters.apply(event([(.joined(member: joiner, chat: nil), 7)]))
        reads.answer(0, with: [host], version: 6)
        await first.value

        #expect(rosters.membership(of: joiner.userID!, in: chat) == .confirmed)
        #expect(rosters.membership(of: host.userID!, in: chat) == .confirmed)

        rosters.apply(event([(.joined(member: joiner, chat: nil), 7)]))
        for _ in 0..<20 { await Task.yield() }

        #expect(reads.started == 1)
        #expect(rosters.membership(of: joiner.userID!, in: chat) == .confirmed)
        #expect(Set(rosters.members(for: group, creator: nil).map(\.displayName)) == ["Host", "Joiner"])
    }

    @Test("A join at 7 during the first read can't confirm anyone on a page at 5 that misses 6, and the re-read at 7 recovers")
    func firstReadInFlight_joinAboveGap_staysUnconfirmed() async {
        let host = member("Host")
        let joiner = member("Joiner", version: 7)
        let reads = HeldReads()
        let rosters = GroupRosters { _ in try await reads.read() }
        let chat = conversation(isPrivate: true)

        let first = Task { await rosters.refresh(group) }
        await reads.waitUntilStarted(1)
        rosters.apply(event([(.joined(member: joiner, chat: nil), 7)]))
        reads.answer(0, with: [host], version: 5)
        await first.value

        #expect(rosters.membership(of: host.userID!, in: chat) == .pending)
        #expect(rosters.membership(of: joiner.userID!, in: chat) == .pending)

        await reads.waitUntilStarted(2)
        reads.answer(1, with: [host, joiner], version: 7)
        await settle { rosters.membership(of: host.userID!, in: chat) != .pending }

        #expect(rosters.membership(of: host.userID!, in: chat) == .confirmed)
        #expect(rosters.membership(of: joiner.userID!, in: chat) == .confirmed)
    }

    @Test("An update that arrives after a newer one fills the gap it left, so the roster is confirmed without waiting on the re-read")
    func lateUpdate_fillsGap() async {
        let host = member("Host")
        let early = member("Early", version: 5)
        let later = member("Later", version: 6)
        let (rosters, reads) = await rosterRead(at: 4, [host])
        let chat = conversation(isPrivate: true)

        rosters.apply(event([(.joined(member: later, chat: nil), 6)]))
        #expect(rosters.membership(of: host.userID!, in: chat) == .pending)
        await reads.waitUntilStarted(2)

        rosters.apply(event([(.joined(member: early, chat: nil), 5)]))

        #expect(rosters.membership(of: host.userID!, in: chat) == .confirmed)
        #expect(rosters.membership(of: early.userID!, in: chat) == .confirmed)
        #expect(rosters.membership(of: later.userID!, in: chat) == .confirmed)

        reads.answer(1, with: [host, early, later], version: 6)
        await settle { reads.started == 2 }
        #expect(Set(rosters.members(for: group, creator: nil).map(\.displayName)) == ["Host", "Early", "Later"])
    }

    // MARK: - A read that started before an unnamed change

    @Test("A read pinned before an unnamed removal at 5 that lands first, at 5 or above, can't confirm anyone, and the re-read does", arguments: [UInt64(5), 6])
    func preChangeReadLandsFirst_cantConfirm(version: UInt64) async {
        let host = member("Host")
        let banned = member("Banned")
        let (rosters, reads) = await heldRoster(host, banned)
        let chat = conversation(isPrivate: true)

        let early = Task { await rosters.refresh(group) }
        await reads.waitUntilStarted(2)
        rosters.apply(event([(.membershipChanged, 5)]))
        await reads.waitUntilStarted(3)

        // The older read lands before the re-read, reporting the removal's version but still listing them.
        reads.answer(1, with: [host, banned], version: version)
        await early.value
        #expect(rosters.membership(of: banned.userID!, in: chat) == .pending)
        #expect(rosters.membership(of: host.userID!, in: chat) == .pending)

        // It doesn't hold the roster above the re-read, so the re-read's page lands.
        reads.answer(2, with: [host], version: 5)
        await settle { rosters.membership(of: host.userID!, in: chat) != .pending }
        #expect(rosters.membership(of: banned.userID!, in: chat) == .notMember)
        #expect(rosters.membership(of: host.userID!, in: chat) == .confirmed)
        #expect(rosters.members(for: group, creator: host.userID).map(\.displayName) == ["Host"])
    }

    @Test("Reads pinned before an unnamed removal that land after the re-read, at higher versions, can't bring the member back, and later reads and joins still count")
    func preChangeReadsLandAfterReread_higherVersionsCantRestore() async {
        let host = member("Host")
        let banned = member("Banned", version: 2)
        let (rosters, reads) = await rosterRead(at: 4, [host, banned])
        let chat = conversation(isPrivate: true)

        // Two reads in flight, pinned before the removal.
        let first = Task { await rosters.refresh(group) }
        await reads.waitUntilStarted(2)
        let second = Task { await rosters.refresh(group) }
        await reads.waitUntilStarted(3)
        rosters.apply(event([(.membershipChanged, 5)]))
        await reads.waitUntilStarted(4)

        // The re-read lands first and confirms the removal.
        reads.answer(3, with: [host], version: 5)
        await settle { rosters.membership(of: banned.userID!, in: chat) == .notMember }
        #expect(rosters.membership(of: host.userID!, in: chat) == .confirmed)

        // Each pinned read lands after it at a higher version, still listing them, and is dropped whole.
        reads.answer(1, with: [host, banned], version: 6)
        await first.value
        #expect(rosters.membership(of: banned.userID!, in: chat) == .notMember)
        reads.answer(2, with: [host, banned], version: 7)
        await second.value
        #expect(rosters.membership(of: banned.userID!, in: chat) == .notMember)
        #expect(rosters.membership(of: host.userID!, in: chat) == .confirmed)
        #expect(rosters.members(for: group, creator: host.userID).map(\.displayName) == ["Host"])

        // A read that started after the removal lands at a higher version with a newcomer.
        let newcomer = member("Newcomer", version: 6)
        let fresh = Task { await rosters.refresh(group) }
        await reads.waitUntilStarted(5)
        reads.answer(4, with: [host, newcomer], version: 6)
        await fresh.value
        #expect(rosters.membership(of: newcomer.userID!, in: chat) == .confirmed)
        #expect(rosters.membership(of: banned.userID!, in: chat) == .notMember)

        // A real rejoin from the stream counts.
        rosters.apply(event([(.joined(member: member("Banned", id: banned.userID!, version: 7), chat: nil), 7)]))
        #expect(rosters.membership(of: banned.userID!, in: chat) == .confirmed)
        #expect(rosters.membership(of: host.userID!, in: chat) == .confirmed)
        #expect(reads.started == 5)
    }

    @Test("A read pinned before an unnamed removal lands first and the re-read fails: a check fails, and the next read recovers")
    func preChangeReadLandsFirst_rereadFails() async {
        let host = member("Host")
        let banned = member("Banned")
        let (rosters, reads) = await heldRoster(host, banned)
        let chat = conversation(isPrivate: true)

        let early = Task { await rosters.refresh(group) }
        await reads.waitUntilStarted(2)
        rosters.apply(event([(.membershipChanged, 5)]))
        await reads.waitUntilStarted(3)
        reads.answer(1, with: [host, banned], version: 5)
        await early.value
        reads.fail(2)
        for _ in 0..<20 { await Task.yield() }

        #expect(rosters.membership(of: banned.userID!, in: chat) == .pending)
        #expect(rosters.membership(of: host.userID!, in: chat) == .pending)

        let failedCheck = Task { await rosters.checkMembership(of: banned.userID!, in: chat) }
        await reads.waitUntilStarted(4)
        reads.fail(3)
        #expect(await failedCheck.value == .failed)

        let recovered = Task { await rosters.checkMembership(of: banned.userID!, in: chat) }
        await reads.waitUntilStarted(5)
        reads.answer(4, with: [host], version: 5)
        #expect(await recovered.value == .notMember)
        #expect(rosters.membership(of: host.userID!, in: chat) == .confirmed)
    }

    @Test("A first read pinned before an unnamed removal it reports can't load or confirm the roster, and the re-read does")
    func firstReadPinnedBeforeUnnamedChange_cantConfirm() async {
        let host = member("Host")
        let removed = member("Removed", version: 2)
        let reads = HeldReads()
        let rosters = GroupRosters { _ in try await reads.read() }
        let chat = conversation(isPrivate: true)

        let first = Task { await rosters.refresh(group) }
        await reads.waitUntilStarted(1)
        rosters.apply(event([(.membershipChanged, 6)]))
        await reads.waitUntilStarted(2)
        reads.answer(0, with: [host, removed], version: 6)
        await first.value

        #expect(rosters.membership(of: removed.userID!, in: chat) == .pending)
        #expect(rosters.membership(of: host.userID!, in: chat) == .pending)

        reads.answer(1, with: [host], version: 6)
        await settle { rosters.membership(of: host.userID!, in: chat) != .pending }
        #expect(rosters.membership(of: removed.userID!, in: chat) == .notMember)
        #expect(rosters.membership(of: host.userID!, in: chat) == .confirmed)
        #expect(reads.started == 2)
    }

    @Test("With unnamed removals at 5 and 6, the re-read pinned between them confirms nobody, and the re-read after 6 does", arguments: [UInt64(5), 6])
    func repeatedUnnamedChanges_needReadAfterTheLast(version: UInt64) async {
        let host = member("Host")
        let first = member("First")
        let second = member("Second")
        let (rosters, reads) = await rosterRead(at: 4, [host, first, second])
        let chat = conversation(isPrivate: true)

        rosters.apply(event([(.membershipChanged, 5)]))
        await reads.waitUntilStarted(2)
        rosters.apply(event([(.membershipChanged, 6)]))
        await reads.waitUntilStarted(3)

        // The re-read for 5 started before 6 arrived, so it can still list whoever 6 removed.
        reads.answer(1, with: [host, second], version: version)
        for _ in 0..<20 { await Task.yield() }
        #expect(rosters.membership(of: host.userID!, in: chat) == .pending)
        #expect(rosters.membership(of: second.userID!, in: chat) == .pending)

        reads.answer(2, with: [host], version: 6)
        await settle { rosters.membership(of: host.userID!, in: chat) != .pending }
        #expect(rosters.membership(of: host.userID!, in: chat) == .confirmed)
        #expect(rosters.membership(of: first.userID!, in: chat) == .notMember)
        #expect(rosters.membership(of: second.userID!, in: chat) == .notMember)
    }

    // MARK: - A page that lists someone twice

    @Test("A member a page lists twice is held at their latest join, so removing them here holds against a trailing page, and a later rejoin counts", arguments: [true, false])
    func duplicateEntry_keepsLatestJoin(latestFirst: Bool) async {
        let host = member("Host")
        let id = UUID()
        let latest = member("Twice", id: id, version: 3)
        let earlier = member("Twice", id: id, version: 2)
        let (rosters, reads) = await rosterRead(at: 3, latestFirst ? [host, latest, earlier] : [host, earlier, latest])
        let chat = conversation(isPrivate: true)

        rosters.remove(id, from: group)
        #expect(rosters.members(for: group, creator: host.userID).map(\.displayName) == ["Host"])

        let trailing = Task { await rosters.refresh(group) }
        await reads.waitUntilStarted(2)
        reads.answer(1, with: [host, latest], version: 3)
        await trailing.value
        #expect(rosters.membership(of: id, in: chat) == .notMember)
        #expect(rosters.members(for: group, creator: host.userID).map(\.displayName) == ["Host"])

        rosters.apply(event([(.joined(member: member("Twice", id: id, version: 4), chat: nil), 4)]))
        #expect(rosters.membership(of: id, in: chat) == .confirmed)
        #expect(rosters.membership(of: host.userID!, in: chat) == .confirmed)
    }
}

extension GroupRosters {
    /// A roster whose reads list `members`, each read at the version of its newest member, for tests
    /// that don't turn on the page's own version.
    static func fixture(_ members: @escaping @MainActor @Sendable (ConversationID) async throws -> [ConversationMember]) -> GroupRosters {
        GroupRosters { conversationID in
            let page = try await members(conversationID)
            return RosterRead(members: page, version: newestVersion(of: page))
        }
    }

    static func newestVersion(of members: [ConversationMember]) -> UInt64 {
        members.map(\.version).max() ?? 0
    }
}
