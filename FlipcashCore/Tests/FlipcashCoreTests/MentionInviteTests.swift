import Testing
import Foundation
@testable import FlipcashCore

@Suite("MentionInvite rules")
struct MentionInviteTests {

    private static func id(_ byte: UInt8) -> ConversationID {
        ConversationID(data: Data(repeating: byte, count: 32))
    }

    private static func roster(_ members: [UserID], listed: Int? = nil, count: Int? = nil) -> MentionInvite.RosterRead {
        MentionInvite.RosterRead(members: Set(members), listed: listed ?? members.count, memberCount: count ?? members.count)
    }

    // MARK: - Mentions

    @Test("Mentions are distinct, in order of first appearance, typed as first written")
    func distinctMentions() {
        let mentions = MentionInvite.mentions(in: "@Jeff and @ana, again @jeff", excluding: [])
        #expect(mentions.map(\.username.value) == ["jeff", "ana"])
        #expect(mentions.map(\.typed) == ["Jeff", "ana"])
    }

    @Test("A handle inside a link is not a mention")
    func linkExcluded() {
        let text = "see https://example.com/@jeff and @ana"
        let links = LinkDetector().webLinks(in: text)
        #expect(MentionInvite.mentions(in: text, excluding: links).map(\.username.value) == ["ana"])
    }

    // MARK: - Candidates

    @Test("Candidates are private groups other than the current one, newest first")
    func candidateFilterAndOrder() {
        let now = Date()
        let chats: [MentionInvite.Chat] = [
            .init(id: Self.id(1), isGroup: true, isPrivate: true, lastActivity: now.addingTimeInterval(-10)),
            .init(id: Self.id(2), isGroup: true, isPrivate: false, lastActivity: now),
            .init(id: Self.id(3), isGroup: false, isPrivate: true, lastActivity: now),
            .init(id: Self.id(4), isGroup: true, isPrivate: true, lastActivity: now),
            .init(id: Self.id(5), isGroup: true, isPrivate: true, lastActivity: now.addingTimeInterval(5)),
        ]
        #expect(MentionInvite.candidates(from: chats, excluding: Self.id(5)) == [Self.id(4), Self.id(1)])
    }

    @Test("Equal activity orders by id bytes, ascending")
    func candidateTieBreak() {
        let now = Date()
        let chats = [9, 3, 7].map { MentionInvite.Chat(id: Self.id($0), isGroup: true, isPrivate: true, lastActivity: now) }
        #expect(MentionInvite.candidates(from: chats, excluding: Self.id(0)) == [Self.id(3), Self.id(7), Self.id(9)])
    }

    @Test("At most 20 candidates, the newest kept")
    func candidateCap() {
        let base = Date()
        let chats = (1...25).map {
            MentionInvite.Chat(id: Self.id(UInt8($0)), isGroup: true, isPrivate: true, lastActivity: base.addingTimeInterval(Double($0)))
        }
        let result = MentionInvite.candidates(from: chats, excluding: Self.id(0))
        #expect(result.count == 20)
        #expect(result.first == Self.id(25))
        #expect(result.last == Self.id(6))
    }

    // MARK: - Shared group search

    @Test("The first whole roster that lists the person is the proof, and reading stops there")
    func firstMatchStops() async throws {
        let person = UUID()
        let reads = ReadLog()
        let rosters: [ConversationID: MentionInvite.RosterRead] = [
            Self.id(1): Self.roster([UUID()]),
            Self.id(2): Self.roster([person]),
            Self.id(3): Self.roster([person]),
        ]
        let found = try await MentionInvite.sharedGroup(with: person, in: [Self.id(1), Self.id(2), Self.id(3)]) { id in
            await reads.append(id)
            return rosters[id]!
        }
        #expect(found == Self.id(2))
        #expect(await reads.ids == [Self.id(1), Self.id(2)])
    }

    @Test("A partial roster is skipped even when it lists the person")
    func partialRosterSkipped() async throws {
        let person = UUID()
        let found = try await MentionInvite.sharedGroup(with: person, in: [Self.id(1), Self.id(2)]) { id in
            id == Self.id(1) ? Self.roster([person], listed: 1, count: 3) : Self.roster([person])
        }
        #expect(found == Self.id(2))
    }

    @Test("No candidate lists the person: nil")
    func noMatch() async throws {
        let found = try await MentionInvite.sharedGroup(with: UUID(), in: [Self.id(1)]) { _ in Self.roster([UUID()]) }
        #expect(found == nil)
    }

    @Test("A read that throws fails the search")
    func readErrorThrows() async {
        struct ReadFailed: Error {}
        await #expect(throws: ReadFailed.self) {
            _ = try await MentionInvite.sharedGroup(with: UUID(), in: [Self.id(1), Self.id(2)]) { _ in throw ReadFailed() }
        }
    }

    @Test("A read that outlasts the budget times out, even if it ignores cancellation")
    func timeout() async {
        let clock = ContinuousClock()
        let start = clock.now
        await #expect(throws: MentionInvite.SearchTimedOut.self) {
            _ = try await MentionInvite.sharedGroup(with: UUID(), in: [Self.id(1)], budget: .milliseconds(50)) { _ in
                // Ignores cancellation, as a stuck stream would.
                let deadline = ContinuousClock.now + .seconds(2)
                while ContinuousClock.now < deadline { await Task.yield() }
                return Self.roster([])
            }
        }
        #expect(clock.now - start < .seconds(1))
    }

    // MARK: - Route

    @Test("An open DM wins without searching")
    func existingRoute() async throws {
        let route = try await MentionInvite.route(existingDM: Self.id(9), isPaidBlocked: true) {
            Issue.record("searched with a DM open")
            return nil
        }
        #expect(route == .existing(Self.id(9)))
    }

    @Test("A shared group gives a free start, even when paid is blocked")
    func freeRoute() async throws {
        let route = try await MentionInvite.route(existingDM: nil, isPaidBlocked: true) { Self.id(4) }
        #expect(route == .freeStart(rosterProof: Self.id(4)))
    }

    @Test("No shared group gives a paid start, unless paid is blocked")
    func paidRoute() async throws {
        #expect(try await MentionInvite.route(existingDM: nil, isPaidBlocked: false) { nil } == .paidStart)
        #expect(try await MentionInvite.route(existingDM: nil, isPaidBlocked: true) { nil } == nil)
    }

    @Test("A failed search never falls through to paid")
    func searchErrorPropagates() async {
        await #expect(throws: MentionInvite.SearchTimedOut.self) {
            _ = try await MentionInvite.route(existingDM: nil, isPaidBlocked: false) { throw MentionInvite.SearchTimedOut() }
        }
    }

    // MARK: - Payment outcome

    @Test("Refusals in a response are not charged")
    func refusalsNotCharged() {
        let refusals: [ErrorSubmitIntent] = [
            .denied([], messages: []), .invalidIntent([]), .signatureError, .staleState([], kinds: []),
        ]
        for error in refusals {
            #expect(MentionInvite.classify(submitError: error) == .notCharged)
        }
    }

    @Test("No readable answer is unknown")
    func noAnswerUnknown() {
        struct Closed: Error {}
        #expect(MentionInvite.classify(submitError: ErrorSubmitIntent.unknown) == .unknown)
        #expect(MentionInvite.classify(submitError: ErrorSubmitIntent.deviceTokenUnavailable) == .unknown)
        #expect(MentionInvite.classify(submitError: ErrorSubmitIntent.grpcError(Closed())) == .unknown)
        #expect(MentionInvite.classify(submitError: Closed()) == .unknown)
    }
}

private actor ReadLog {
    var ids: [ConversationID] = []
    func append(_ id: ConversationID) { ids.append(id) }
}
