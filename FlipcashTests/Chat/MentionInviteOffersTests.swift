//
//  MentionInviteOffersTests.swift
//  FlipcashTests
//

import Foundation
import Testing
import FlipcashCore
import FlipcashUI
@testable import Flipcash

// MARK: - Fixtures -

private let group = ConversationID.test(1)
private let otherGroup = ConversationID.test(2)
private let sharedGroup = ConversationID.test(3)
private let bobDM = ConversationID.test(10)
private let carolDM = ConversationID.test(11)
private let link = URL(string: "https://app.flipcash.com/g/invite")!

private let me = UserID()
private let bob = UserID()
private let carol = UserID()

private let groupChat = MentionInviteChat(id: group, isGroup: true, canInvite: true)
private let otherChat = MentionInviteChat(id: otherGroup, isGroup: true, canInvite: true)

private struct Boom: Error {}

private final class FakePayment: MentionInvitePaying {
    var amount: FiatAmount? = FiatAmount(value: 1, currency: .usd)
    var selectedBalance: ExchangedBalance?
    var paymentOptions: [ExchangedBalance] = []
    var depositMint: PublicKey?
    var results: [MentionInvitePayResult] = [.paid]
    var payCalls = 0
    /// Runs as the payment goes out, before its result.
    var onPay: () -> Void = {}
    /// Runs when the payment lands.
    var onPaid: () -> Void = {}

    func select(_ balance: ExchangedBalance) {}
    func prewarm() async {}

    func pay() async -> MentionInvitePayResult {
        payCalls += 1
        onPay()
        let result = results.isEmpty ? .paid : results.removeFirst()
        if result == .paid { onPaid() }
        return result
    }
}

private final class FakeServices: MentionInviteServices {
    var people: [String: MentionInvitePerson] = [
        "me": person(me, "me", isOwn: true),
        "bob": person(bob, "bob"),
        "carol": person(carol, "carol"),
    ]
    var members: [UserID: MembershipCheck] = [:]
    var blockCheck: (UserID) -> Bool = { _ in false }
    var dms: [UserID: ConversationID] = [:]
    var shared: [UserID: ConversationID] = [:]
    var sharedError: (any Error)?
    var sharedCalls = 0
    var linkError: (any Error)?
    var linkRequests: [(ConversationID, Bool)] = []
    var startDenied = false
    var starts: [(recipient: UserID, proof: ConversationID, key: UUID)] = []
    /// What each post answers, in order; true once they run out.
    var postResults: [Bool] = []
    var posts: [(text: String, to: ConversationID)] = []
    /// The DM a payment opens: set into `dms` when the payment lands.
    var dmOpenedByPayment: [UserID: ConversationID] = [:]
    var payments: [UserID: FakePayment] = [:]
    /// Runs as each name is looked up, to act in the middle of a pass.
    var onLookup: ((String) -> Void)?
    /// Optional async hook per username lookup to control resolution order in concurrency tests.
    var onAsyncLookup: ((String) async -> Void)?

    static func person(_ id: UserID, _ name: String, isOwn: Bool = false) -> MentionInvitePerson {
        MentionInvitePerson(userID: id, displayName: name, username: Username(name), profile: .empty, isOwn: isOwn)
    }

    func person(_ username: Username) async -> MentionInvitePerson? {
        onLookup?(username.value)
        await onAsyncLookup?(username.value)
        return people[username.value]
    }

    func membership(of user: UserID, in group: ConversationID) async -> MembershipCheck {
        members[user] ?? .notMember
    }

    func isBlocked(_ user: UserID) -> Bool {
        blockCheck(user)
    }

    func existingDM(with user: UserID) -> ConversationID? {
        dms[user]
    }

    func sharedGroup(with user: UserID, excluding group: ConversationID) async throws -> ConversationID? {
        sharedCalls += 1
        if let sharedError { throw sharedError }
        return shared[user]
    }

    func inviteLink(for group: ConversationID, canInvite: Bool) async throws -> URL {
        linkRequests.append((group, canInvite))
        if let linkError { throw linkError }
        return link
    }

    func openDM(recipient: UserID, rosterProof: ConversationID, idempotencyKey: UUID, attempt: PendingDMAttempt) async -> PendingDMOpener.Opened? {
        starts.append((recipient, rosterProof, idempotencyKey))
        if startDenied { return nil }
        let id = ConversationID.test(UInt8(20 + starts.count))
        dms[recipient] = id
        return .init(id: id, startedWith: rosterProof)
    }

    func post(_ text: String, to dm: PendingDMOpener.Opened, recipient: UserID) async -> Bool {
        posts.append((text, dm.id))
        return postResults.isEmpty ? true : postResults.removeFirst()
    }

    func waitForDM(with user: UserID, timeout: Duration) async -> ConversationID? {
        dms[user]
    }

    func payment(to person: MentionInvitePerson) -> any MentionInvitePaying {
        let payment = payments[person.userID] ?? FakePayment()
        payments[person.userID] = payment
        if let dm = dmOpenedByPayment[person.userID] {
            payment.onPaid = { [weak self] in
                self?.dms[person.userID] = dm
            }
        }
        return payment
    }
}

@MainActor
private struct Harness {
    let services = FakeServices()
    let ledger = MentionInviteLedger()
    let offers: MentionInviteOffers
    var announcements: [String] { recorder.lines }
    private let recorder: Announcements

    private final class Announcements {
        var lines: [String] = []
    }

    init(
        presentation: MentionInviteOffers.Presentation = .tray,
        onWillPresentTray: @escaping () -> Void = {}
    ) {
        let recorder = Announcements()
        self.recorder = recorder
        offers = MentionInviteOffers(
            services: services,
            ledger: ledger,
            presentation: presentation,
            successHold: .zero,
            dmTimeout: .zero,
            announce: { recorder.lines.append($0) },
            onWillPresentTray: onWillPresentTray
        )
    }

    var current: MentionInviteOffer? { offers.presented?.flow.current }

    /// Sends `text` in `chat` and returns the tray now showing.
    @discardableResult
    func send(_ text: String, in chat: MentionInviteChat = groupChat) async -> MentionInviteOffer? {
        await offers.messageSent(text, in: chat)
        return current
    }
}

// MARK: - Trigger -

@MainActor
@Suite("Mention invite offers")
struct MentionInviteOffersTests {

    @Test("Case 1: a non-member with a DM gets a free tray that sends the link into it")
    func existingDM() async throws {
        let h = Harness()
        h.services.dms[bob] = bobDM

        let offer = try #require(await h.send("hey @bob"))
        #expect(offer.route == .existing(bobDM))
        #expect(offer.payment == nil)

        await h.offers.sendFree(offer)

        #expect(h.services.posts.map(\.to) == [bobDM])
        #expect(h.services.posts.map(\.text) == [link.absoluteString])
        #expect(offer.phase == .sent)
        #expect(h.offers.presented == nil)
        #expect(h.announcements == ["Sending invite.", "Invite sent."])
    }

    @Test("Case 2: a member gets no tray")
    func member() async {
        let h = Harness()
        h.services.members[bob] = .confirmed
        #expect(await h.send("@bob") == nil)
    }

    @Test("Case 3: the sender, an unknown name, a blocked user and a DM chat get no tray")
    func dropped() async {
        let h = Harness()
        h.services.blockCheck = { $0 == carol }
        #expect(await h.send("@me @nobody @carol") == nil)
        #expect(await h.send("@bob", in: MentionInviteChat(id: group, isGroup: false, canInvite: true)) == nil)
    }

    @Test("A hidden DM suppresses the offer before the rebuilt blocklist refreshes")
    func hiddenDM() async throws {
        let container = try SessionContainer.makeTest(holdings: [])
        let owner = container.session.userID
        let dm = Conversation(
            id: .tipDm(between: owner, and: bob),
            members: [ConversationMember(userID: owner, displayName: "Me"), ConversationMember(userID: bob, displayName: "Bob")],
            lastMessage: nil, lastActivity: .now, type: .tipDm, isHidden: true
        )
        let blocklist = container.blocklistController
        container.conversationController.followBlocklist(blocklist, blocklistRebuilt: true)
        container.conversationController.seatCreatedGroup(dm)
        try #require(!blocklist.hasRefreshed && !blocklist.isBlocked(bob))
        try #require(container.conversationController.conversation(withID: dm.id)?.isHidden == true)

        let services = SessionMentionInviteServices(container: container)
        let h = Harness()
        h.services.blockCheck = services.isBlocked
        #expect(await h.send("@bob") == nil)
        #expect(h.services.sharedCalls == 0)
    }

    @Test("Case 4: a shared private group starts the DM free with it as the proof")
    func freeStart() async throws {
        let h = Harness()
        h.services.shared[bob] = sharedGroup

        let offer = try #require(await h.send("@bob"))
        #expect(offer.route == .freeStart(rosterProof: sharedGroup))

        await h.offers.sendFree(offer)

        #expect(h.services.starts.map(\.recipient) == [bob])
        #expect(h.services.starts.map(\.proof) == [sharedGroup])
        #expect(h.services.posts.count == 1)
        #expect(offer.phase == .sent)
    }

    @Test("Case 5: no DM and no shared group gets a paid tray that pays, waits for the DM, then sends")
    func paidStart() async throws {
        let h = Harness()
        h.services.dmOpenedByPayment[bob] = bobDM

        let offer = try #require(await h.send("@bob"))
        #expect(offer.route == .paidStart)

        try await h.offers.sendPaid(offer)

        #expect(h.services.payments[bob]?.payCalls == 1)
        #expect(h.services.posts.map(\.to) == [bobDM])
        #expect(offer.phase == .sent)
    }

    @Test("Case 6 and 14: a tray closed without sending sends nothing and isn't offered again")
    func closedNotReoffered() async throws {
        let h = Harness()
        let offer = try #require(await h.send("@bob"))

        h.offers.finish(offer)

        #expect(h.offers.presented == nil)
        #expect(await h.send("@bob again") == nil)
        #expect(h.services.posts.isEmpty)
        #expect(h.services.payments[bob]?.payCalls == 0)
    }

    @Test("Case 7: a payment whose DM never appears ends in Payment Sent, and bob gets no paid tray again")
    func paymentSent() async throws {
        let h = Harness()
        let offer = try #require(await h.send("@bob"))

        await #expect(throws: CancellationError.self) { try await h.offers.sendPaid(offer) }

        #expect(offer.phase == .paymentSent)
        #expect(h.services.posts.isEmpty)
        #expect(h.announcements.last == "Payment sent. Check the chat for the invite.")
        h.offers.finish(offer)
        #expect(await h.send("@bob", in: otherChat) == nil)
    }

    @Test("Case 11: a failed route lookup offers nothing, and a later mention asks again")
    func lookupFails() async {
        let h = Harness()
        h.services.sharedError = Boom()
        #expect(await h.send("@bob") == nil)

        h.services.sharedError = nil
        #expect(await h.send("@bob") != nil)
    }

    @Test("Case 12: a refused StartChat is a known failure with no paid fallback")
    func startDenied() async throws {
        let h = Harness()
        h.services.shared[bob] = sharedGroup
        h.services.startDenied = true
        let offer = try #require(await h.send("@bob"))

        await h.offers.sendFree(offer)

        #expect(offer.phase == .ready)
        #expect(offer.failure != nil)
        #expect(h.services.posts.isEmpty)
        #expect(h.services.payments.isEmpty)
    }

    @Test("A retried free start reuses its idempotency key")
    func freeStartRetryKey() async throws {
        let h = Harness()
        h.services.shared[bob] = sharedGroup
        h.services.startDenied = true
        let offer = try #require(await h.send("@bob"))

        await h.offers.sendFree(offer)
        h.services.startDenied = false
        await h.offers.sendFree(offer)

        #expect(h.services.starts.count == 2)
        #expect(Set(h.services.starts.map(\.key)).count == 1)
        #expect(offer.phase == .sent)
    }

    @Test("Case 13: two mentions show one tray at a time, in the order typed")
    func queue() async throws {
        let h = Harness()
        let first = try #require(await h.send("@bob and @carol"))
        #expect(first.typedName == "bob")

        h.offers.finish(first)

        #expect(h.current?.typedName == "carol")
        h.offers.finish(try #require(h.current))
        #expect(h.offers.presented == nil)
    }

    @Test("A mention while a tray shows queues behind it")
    func queueAcrossMessages() async throws {
        let h = Harness()
        let first = try #require(await h.send("@bob"))
        await h.send("@carol")

        #expect(h.current === first)
        h.offers.finish(first)
        #expect(h.current?.typedName == "carol")
    }

    @Test("A drag-down closes only the current tray, and the next person's tray comes up")
    func dragDownShowsNext() async throws {
        let h = Harness()
        _ = try #require(await h.send("@bob and @carol"))
        let sheet = try #require(h.offers.presented?.id)

        h.offers.dragged()
        #expect(h.offers.presented == nil)
        h.offers.dismissed()

        #expect(h.current?.typedName == "carol")
        #expect(h.offers.presented?.id != sheet)
        #expect(h.offers.presented?.flow.upcoming.isEmpty == true)
        h.offers.finish(try #require(h.current))
        #expect(await h.send("@bob again") == nil)
    }

    @Test("A drag-down of the last tray leaves no sheet")
    func dragDownLast() async throws {
        let h = Harness()
        _ = try #require(await h.send("@bob"))

        h.offers.dragged()
        h.offers.dismissed()

        #expect(h.offers.presented == nil)
        #expect(await h.send("@bob again") == nil)
    }

    @Test("A chat's trays count as open until the last one closes")
    func traysOpenUntilLastCloses() async throws {
        let h = Harness()
        let first = try #require(await h.send("@bob and @carol"))
        let wait = TraysClosedProbe(h.ledger)

        h.offers.finish(first)
        await wait.settle()
        #expect(!wait.isClosed)

        h.offers.finish(try #require(h.current))
        await wait.closed()
    }

    @Test("A dragged sheet's trays count as open until the sheet has gone")
    func traysOpenUntilDraggedSheetGoes() async throws {
        let h = Harness()
        _ = try #require(await h.send("@bob"))
        let wait = TraysClosedProbe(h.ledger)

        h.offers.dragged()
        await wait.settle()
        #expect(!wait.isClosed)

        h.offers.dismissed()
        await wait.closed()
    }

    @Test("A message that offers no tray leaves no trays open")
    func noTrayLeavesNoneOpen() async {
        let h = Harness()
        h.services.members[bob] = .confirmed
        await h.send("@bob")
        await h.ledger.traysClosed()
    }

    @Test("Trays left showing when the chat goes away stop counting as open")
    func traysClosedWhenOffersGo() async throws {
        let ledger = MentionInviteLedger()
        var offers: MentionInviteOffers? = MentionInviteOffers(services: FakeServices(), ledger: ledger, successHold: .zero, dmTimeout: .zero, announce: { _ in })
        await offers?.messageSent("@bob", in: groupChat)
        try #require(offers?.presented != nil)
        let wait = TraysClosedProbe(ledger)

        offers = nil
        await wait.closed()
    }

    @Test("A mention resolved between a drag-down and the sheet going waits for the next sheet")
    func mentionDuringDragDown() async throws {
        let h = Harness()
        _ = try #require(await h.send("@bob"))

        h.offers.dragged()
        await h.send("@carol")
        #expect(h.offers.presented == nil)
        h.offers.dismissed()

        #expect(h.current?.typedName == "carol")
    }

    @Test("Leaving for Add More Cash drops the queued trays, and their people are offered again later")
    func leaveReleasesQueue() async throws {
        let h = Harness()
        _ = try #require(await h.send("@bob and @carol"))

        h.offers.leave()
        h.offers.dismissed()

        #expect(h.offers.presented == nil)
        #expect(await h.send("@bob again") == nil)
        #expect(await h.send("@carol again")?.typedName == "carol")
    }

    @Test("A mention resolved after leaving for Add More Cash opens no sheet and is offered again later")
    func mentionAfterLeave() async throws {
        let h = Harness()
        h.services.onLookup = { name in
            if name == "carol" { h.offers.leave() }
        }

        try #require(await h.send("@bob and @carol") == nil)
        #expect(h.offers.presented == nil)

        h.services.onLookup = nil
        #expect(await h.send("@bob again") == nil)
        #expect(await h.send("@carol again")?.typedName == "carol")
    }

    @Test("Case 15 and 16: the link request carries whether the sender can mint")
    func linkMinting() async throws {
        let h = Harness()
        h.services.dms[bob] = bobDM
        h.services.dms[carol] = carolDM
        let bobOffer = try #require(await h.send("@bob", in: MentionInviteChat(id: group, isGroup: true, canInvite: false)))
        await h.offers.sendFree(bobOffer)
        let carolOffer = try #require(await h.send("@carol"))
        await h.offers.sendFree(carolOffer)

        #expect(h.services.linkRequests.map(\.1) == [false, true])
    }

    @Test("Case 17: a failed mint sends nothing and is a known failure")
    func mintFails() async throws {
        let h = Harness()
        h.services.dms[bob] = bobDM
        h.services.linkError = Boom()
        let offer = try #require(await h.send("@bob"))

        await h.offers.sendFree(offer)

        #expect(h.services.posts.isEmpty)
        #expect(offer.failure != nil)
        #expect(offer.phase == .ready)
    }

    @Test("Case 18: a failed send then X isn't offered again in this group")
    func sendFailsThenClose() async throws {
        let h = Harness()
        h.services.dms[bob] = bobDM
        h.services.postResults = [false]
        let offer = try #require(await h.send("@bob"))

        await h.offers.sendFree(offer)
        #expect(offer.failure != nil)
        h.offers.finish(offer)

        #expect(await h.send("@bob") == nil)
    }

    @Test("A known failure makes a new failure each time, so its shake replays")
    func failureIdentity() async throws {
        let h = Harness()
        h.services.dms[bob] = bobDM
        h.services.postResults = [false, false]
        let offer = try #require(await h.send("@bob"))

        await h.offers.sendFree(offer)
        let first = offer.failure
        await h.offers.sendFree(offer)

        #expect(offer.failure != nil)
        #expect(offer.failure != first)
    }

    @Test("Case 19: an unreadable member set offers nothing")
    func membershipFails() async {
        let h = Harness()
        h.services.members[bob] = .failed
        #expect(await h.send("@bob") == nil)
    }

    @Test("Case 20: a second Send Invite while one is out sends once")
    func doubleTap() async throws {
        let h = Harness()
        h.services.dms[bob] = bobDM
        let offer = try #require(await h.send("@bob"))

        async let first: Void = h.offers.sendFree(offer)
        async let second: Void = h.offers.sendFree(offer)
        _ = await (first, second)
        await h.offers.sendFree(offer)

        #expect(h.services.posts.count == 1)
    }
}

// MARK: - Paid -

@MainActor
@Suite("Mention invite paid trays")
struct MentionInvitePaidTests {

    @Test("Paid trays for bob are blocked before the payment goes out")
    func blockedBeforePaying() async throws {
        let h = Harness()
        h.services.dmOpenedByPayment[bob] = bobDM
        let offer = try #require(await h.send("@bob"))
        let payment = try #require(h.services.payments[bob])
        var blockedWhilePaying = false
        payment.onPay = {
            blockedWhilePaying = h.ledger.isPaidBlocked(bob)
        }

        try await h.offers.sendPaid(offer)

        #expect(blockedWhilePaying)
    }

    @Test("Case 21: no answer ends in Payment Status Unknown, with no retry and no paid tray again")
    func noAnswer() async throws {
        let h = Harness()
        let offer = try #require(await h.send("@bob"))
        h.services.payments[bob]?.results = [.noAnswer]

        await #expect(throws: CancellationError.self) { try await h.offers.sendPaid(offer) }

        #expect(offer.phase == .paymentUnknown)
        #expect(h.announcements.last == "Payment status unknown. Check Activity for the result.")
        #expect(h.ledger.isPaidBlocked(bob))
        await #expect(throws: CancellationError.self) { try await h.offers.sendPaid(offer) }
        #expect(h.services.payments[bob]?.payCalls == 1)

        h.offers.finish(offer)
        #expect(await h.send("@bob", in: otherChat) == nil)
    }

    @Test("A refused payment is a known failure, lifts the block, and Try Again pays again")
    func refused() async throws {
        let h = Harness()
        h.services.dmOpenedByPayment[bob] = bobDM
        let offer = try #require(await h.send("@bob"))
        h.services.payments[bob]?.results = [.refused, .paid]

        await #expect(throws: SwipeControlFailure.self) { try await h.offers.sendPaid(offer) }
        #expect(offer.phase == .ready)
        #expect(!h.ledger.isPaidBlocked(bob))

        try await h.offers.sendPaid(offer)
        #expect(h.services.payments[bob]?.payCalls == 2)
        #expect(offer.phase == .sent)
    }

    @Test("A payment stopped before it went out resets the swipe and lifts the block")
    func declined() async throws {
        let h = Harness()
        let offer = try #require(await h.send("@bob"))
        h.services.payments[bob]?.results = [.declined]

        await #expect(throws: CancellationError.self) { try await h.offers.sendPaid(offer) }

        #expect(offer.phase == .ready)
        #expect(!h.ledger.isPaidBlocked(bob))
        #expect(h.services.posts.isEmpty)
    }

    @Test("Case 25: a send that fails after the payment retries the send only")
    func sendFailsAfterPaying() async throws {
        let h = Harness()
        h.services.dmOpenedByPayment[bob] = bobDM
        h.services.postResults = [false]
        let offer = try #require(await h.send("@bob"))

        await #expect(throws: SwipeControlFailure.self) { try await h.offers.sendPaid(offer) }
        try await h.offers.sendPaid(offer)

        #expect(h.services.payments[bob]?.payCalls == 1)
        #expect(h.services.posts.map(\.to) == [bobDM, bobDM])
        #expect(offer.phase == .sent)
    }

    @Test("A DM that opened after the tray showed is used without paying")
    func dmAppearedBeforeSwipe() async throws {
        let h = Harness()
        let offer = try #require(await h.send("@bob"))
        h.services.dms[bob] = bobDM

        try await h.offers.sendPaid(offer)

        #expect(h.services.payments[bob]?.payCalls == 0)
        #expect(h.services.posts.map(\.to) == [bobDM])
    }

    @Test("A block after the tray opens stops the swipe before payment")
    func blockedBeforeSwipe() async throws {
        let h = Harness()
        let offer = try #require(await h.send("@bob"))
        h.services.blockCheck = { $0 == bob }

        await #expect(throws: SwipeControlFailure.self) { try await h.offers.sendPaid(offer) }

        #expect(h.services.payments[bob]?.payCalls == 0)
        #expect(h.services.posts.isEmpty)
    }

    @Test("A failed mint stops the swipe before any payment")
    func mintFailsBeforePaying() async throws {
        let h = Harness()
        h.services.linkError = Boom()
        let offer = try #require(await h.send("@bob"))

        await #expect(throws: SwipeControlFailure.self) { try await h.offers.sendPaid(offer) }

        #expect(h.services.payments[bob]?.payCalls == 0)
        #expect(!h.ledger.isPaidBlocked(bob))
    }

    @Test("A paid tray whose payment may have charged in one group isn't offered in another")
    func blockAcrossGroups() async throws {
        let h = Harness()
        h.ledger.blockPaid(bob)
        #expect(await h.send("@bob") == nil)

        h.services.dms[bob] = bobDM
        #expect(await h.send("@bob", in: otherChat)?.route == .existing(bobDM))
    }

    @Test("onWillPresentTray fires before the first tray opens and not when enqueueing onto it")
    func willPresentTrayFiresOnceBeforeFirstSheet() async {
        let services = FakeServices()
        services.dms[bob] = bobDM
        services.dms[carol] = carolDM
        let ledger = MentionInviteLedger()
        var willPresentStates: [Bool] = []
        var offers: MentionInviteOffers!
        offers = MentionInviteOffers(
            services: services,
            ledger: ledger,
            onWillPresentTray: { willPresentStates.append(offers.presented == nil) }
        )

        await offers.messageSent("hey @bob and @carol", in: groupChat)

        #expect(willPresentStates == [true])
        #expect(offers.presented?.flow.current.typedName == "bob")
        #expect(offers.presented?.flow.upcoming.map(\.typedName) == ["carol"])
    }
}

// MARK: - Payment result -

@Suite("Mention invite payment result")
struct MentionInvitePayResultTests {

    @Test("A success is paid")
    func success() {
        #expect(SendAmountInvitePayment.result(of: .success, attempt: .none) == .paid)
    }

    @Test("A failure with no send attempted charged nothing")
    func declined() {
        #expect(SendAmountInvitePayment.result(of: .failed, attempt: .none) == .declined)
        #expect(SendAmountInvitePayment.result(of: .recipientNotFound, attempt: .none) == .declined)
    }

    @Test("A send that landed before a later step failed counts as charged")
    func landed() {
        #expect(SendAmountInvitePayment.result(of: .failed, attempt: .succeeded) == .noAnswer)
    }

    @Test("A check before the intent left the device is a refusal")
    func refusedLocally() {
        #expect(SendAmountInvitePayment.result(of: .failed, attempt: .threw(Session.Error.verifiedStateStale)) == .refused)
        #expect(SendAmountInvitePayment.result(of: .failed, attempt: .threw(Session.Error.vmMetadataMissing)) == .refused)
    }

    @Test("A first payment held by another sheet or an existing intent cannot be retried")
    func unconfirmed() {
        let existing = ErrorSubmitIntent.staleState([], kinds: [.intentAlreadyExists])
        #expect(SendAmountInvitePayment.result(of: .unconfirmed, attempt: .none) == .noAnswer)
        #expect(SendAmountInvitePayment.result(of: .unconfirmed, attempt: .threw(existing)) == .noAnswer)
        #expect(SendAmountInvitePayment.result(of: .failed, attempt: .threw(existing)) == .noAnswer)
    }

    @Test("Only explicit refusals allow another swipe")
    func serverRefusals() {
        let refusals: [ErrorSubmitIntent] = [
            .denied([], messages: []), .invalidIntent([]), .signatureError, .staleState([], kinds: []),
        ]
        for error in refusals {
            #expect(SendAmountInvitePayment.result(of: .failed, attempt: .threw(error)) == .refused)
        }
    }

    @Test("An unreadable error may have settled")
    func unknown() {
        let errors: [ErrorSubmitIntent] = [.unknown, .deviceTokenUnavailable, .grpcError(Boom())]
        for error in errors {
            #expect(SendAmountInvitePayment.result(of: .failed, attempt: .threw(error)) == .noAnswer)
        }
        #expect(SendAmountInvitePayment.result(of: .failed, attempt: .threw(Boom())) == .noAnswer)
        #expect(SendAmountInvitePayment.result(of: .failed, attempt: .threw(CancellationError())) == .noAnswer)
    }
}

// MARK: - Ledger -

@MainActor
@Suite("Mention invite ledger")
struct MentionInviteLedgerTests {

    private let key = MentionInviteLedger.Key(group: group, user: bob)

    @Test("A key under evaluation can't be reserved twice")
    func reserveOnce() {
        let ledger = MentionInviteLedger()
        #expect(ledger.reserve(key))
        #expect(!ledger.reserve(key))
        ledger.release(key)
        #expect(ledger.reserve(key))
    }

    @Test("A prompted key is never reserved again; another group's is")
    func prompted() {
        let ledger = MentionInviteLedger()
        #expect(ledger.reserve(key))
        ledger.markPrompted(key)
        ledger.release(key)
        #expect(!ledger.reserve(key))
        #expect(ledger.reserve(.init(group: otherGroup, user: bob)))
    }

    @Test("A withdrawn key, prompted but never shown, can be reserved again")
    func withdrawn() {
        let ledger = MentionInviteLedger()
        #expect(ledger.reserve(key))
        ledger.markPrompted(key)
        ledger.withdraw(key)
        #expect(ledger.reserve(key))
    }

    @Test("Waiting for trays to close returns at once when none are open")
    func traysClosedWhenNoneOpen() async {
        let ledger = MentionInviteLedger()
        await ledger.traysClosed()
    }

    @Test("Waiting for trays to close lasts until every chat's trays close")
    func traysClosedWaitsForEveryChat() async {
        let ledger = MentionInviteLedger()
        let owners = (Owner(), Owner())
        let first = ObjectIdentifier(owners.0), second = ObjectIdentifier(owners.1)
        ledger.setTraysOpen(true, for: first)
        ledger.setTraysOpen(true, for: second)
        let wait = TraysClosedProbe(ledger)

        await wait.settle()
        #expect(!wait.isClosed)
        ledger.setTraysOpen(false, for: first)
        await wait.settle()
        #expect(!wait.isClosed)
        ledger.setTraysOpen(false, for: second)
        await wait.closed()
        withExtendedLifetime(owners) {}
    }

    private final class Owner {}
}

/// Waits on ``MentionInviteLedger/traysClosed()`` in the background, so a test can check it hasn't returned.
@MainActor
private final class TraysClosedProbe {
    private(set) var isClosed = false
    private var task: Task<Void, Never>?

    init(_ ledger: MentionInviteLedger) {
        task = Task { [weak self] in
            await ledger.traysClosed()
            self?.isClosed = true
        }
    }

    /// Gives the waiter turns to return if it's going to.
    func settle() async {
        for _ in 0..<10 { await Task.yield() }
    }

    /// Returns once the wait has.
    func closed() async {
        await task?.value
        #expect(isClosed)
    }
}

// MARK: - Strip presentation -

@MainActor
@Suite("Mention invite strip")
struct MentionInviteStripOffersTests {

    @Test("Strip mode docks offers without opening a modal tray or firing onWillPresentTray")
    func docksWithoutOpeningTray() async throws {
        var willPresentCount = 0
        let h = Harness(presentation: .strip, onWillPresentTray: { willPresentCount += 1 })
        h.services.dms[bob] = bobDM

        await h.offers.messageSent("hey @bob", in: groupChat)

        let offer = try #require(h.offers.activeOffer)
        #expect(offer.typedName == "bob")
        #expect(h.offers.presented == nil)
        #expect(willPresentCount == 0)
    }

    @Test("Strip mode sends free invite inline and advances to the next queued mention")
    func sendFreeAdvancesStripQueue() async throws {
        let h = Harness(presentation: .strip)
        h.services.dms[bob] = bobDM
        h.services.dms[carol] = carolDM

        await h.offers.messageSent("@bob @carol", in: groupChat)

        let first = try #require(h.offers.activeOffer)
        #expect(first.typedName == "bob")
        #expect(h.offers.presented == nil)

        await h.offers.sendFree(first)

        #expect(h.services.posts.map(\.to) == [bobDM])
        let second = try #require(h.offers.activeOffer)
        #expect(second.typedName == "carol")
        #expect(h.offers.presented == nil)

        h.offers.finish(second)
        #expect(h.offers.activeOffer == nil)

        // Both were shown, so neither is re-offered in the same group.
        await h.offers.messageSent("@bob @carol", in: groupChat)
        #expect(h.offers.activeOffer == nil)
    }

    @Test("Strip mode opens modal tray only on openTray and advances strip on finish or drag")
    func paidOpenTrayAndAdvance() async throws {
        var willPresentCount = 0
        let h = Harness(presentation: .strip, onWillPresentTray: { willPresentCount += 1 })
        h.services.dms[carol] = carolDM

        await h.offers.messageSent("@bob @carol", in: groupChat)

        let first = try #require(h.offers.activeOffer)
        #expect(first.route == .paidStart)
        #expect(h.offers.presented == nil)
        #expect(willPresentCount == 0)

        h.offers.openTray(for: first)
        #expect(willPresentCount == 1)
        #expect(h.offers.presented?.flow.current === first)

        // Dragging away the paid sheet closes it and returns the next person to the strip.
        h.offers.dragged()
        #expect(h.offers.presented == nil)
        #expect(h.offers.activeOffer?.typedName == "carol")

        h.offers.dismissed()
        #expect(h.offers.presented == nil)
        #expect(h.offers.activeOffer?.typedName == "carol")
    }

    @Test("Strip mode paid finish closes sheet and advances activeOffer")
    func paidFinishAdvancesStrip() async throws {
        let h = Harness(presentation: .strip)
        h.services.dmOpenedByPayment[bob] = bobDM
        h.services.dms[carol] = carolDM

        await h.offers.messageSent("@bob @carol", in: groupChat)
        let first = try #require(h.offers.activeOffer)

        h.offers.openTray(for: first)
        try await h.offers.sendPaid(first)
        h.offers.finish(first)

        #expect(h.offers.presented == nil)
        #expect(h.offers.activeOffer?.typedName == "carol")
    }

    @Test("Strip mode leave withdraws unshown queued offers so a later mention offers them again")
    func leaveWithdrawsQueuedStripOffers() async throws {
        let h = Harness(presentation: .strip)
        h.services.dms[carol] = carolDM

        await h.offers.messageSent("@bob @carol", in: groupChat)
        let first = try #require(h.offers.activeOffer)
        h.offers.openTray(for: first)
        h.offers.leave()

        #expect(h.offers.activeOffer == nil)
        #expect(h.offers.presented == nil)

        // Carol never saw a strip, so mentioning her again offers her; Bob already did.
        await h.offers.messageSent("@bob @carol", in: groupChat)
        #expect(h.offers.activeOffer?.typedName == "carol")
    }

    @Test("Passive docked strip does not block traysClosed, while open paid sheet does")
    func traysClosedRespectsPaidModalOnly() async throws {
        let h = Harness(presentation: .strip)
        await h.offers.messageSent("@bob", in: groupChat)
        let offer = try #require(h.offers.activeOffer)

        // Docked strip alone does not hold traysClosed().
        await h.ledger.traysClosed()

        // Opening the paid sheet holds traysClosed() until dismissed.
        h.offers.openTray(for: offer)
        let wait = TraysClosedProbe(h.ledger)
        await wait.settle()
        #expect(!wait.isClosed)

        h.offers.dragged()
        await wait.settle()
        #expect(!wait.isClosed)

        h.offers.dismissed()
        await wait.closed()
    }

    @Test("Two pre-resolved paid offers in different groups sharing one ledger cannot double-charge")
    func preResolvedPaidOffersCannotDoubleCharge() async throws {
        let ledger = MentionInviteLedger()
        let servicesA = FakeServices()
        let servicesB = FakeServices()
        let offersA = MentionInviteOffers(services: servicesA, ledger: ledger, presentation: .strip, successHold: .zero, dmTimeout: .zero, announce: { _ in })
        let offersB = MentionInviteOffers(services: servicesB, ledger: ledger, presentation: .strip, successHold: .zero, dmTimeout: .zero, announce: { _ in })

        // Both groups resolve a paid offer for @bob before either attempts payment.
        await offersA.messageSent("@bob", in: groupChat)
        await offersB.messageSent("@bob", in: otherChat)

        let offerA = try #require(offersA.activeOffer)
        let offerB = try #require(offersB.activeOffer)

        // Group A's payment gets no answer -> bob is paid-blocked across all groups.
        servicesA.payments[bob]?.results = [.noAnswer]
        await #expect(throws: CancellationError.self) {
            try await offersA.sendPaid(offerA)
        }
        #expect(offerA.phase == .paymentUnknown)
        #expect(servicesA.payments[bob]?.payCalls == 1)

        // Group B's already-resolved offer must refuse to submit a second payment.
        await #expect(throws: CancellationError.self) {
            try await offersB.sendPaid(offerB)
        }
        #expect(offerB.phase == .paymentUnknown)
        #expect(servicesB.payments[bob]?.payCalls == 0)
    }

    @Test("Navigating away during lookup or with a queued strip withdraws unseen offers only")
    func leaveAndDeinitWithdrawUnseenStripOffers() async throws {
        let ledger = MentionInviteLedger()
        let services = FakeServices()
        services.dms[bob] = bobDM
        services.dms[carol] = carolDM

        // Part 1: deinit with a queued strip withdraws unseen @carol while keeping shown @bob prompted.
        do {
            let offers = MentionInviteOffers(services: services, ledger: ledger, presentation: .strip, successHold: .zero, dmTimeout: .zero, announce: { _ in })
            await offers.messageSent("@bob @carol", in: groupChat)
            #expect(offers.activeOffer?.typedName == "bob")
        }

        let reopened = MentionInviteOffers(services: services, ledger: ledger, presentation: .strip, successHold: .zero, dmTimeout: .zero, announce: { _ in })
        await reopened.messageSent("@bob @carol", in: groupChat)
        #expect(reopened.activeOffer?.typedName == "carol")

        // Part 2: leave() during an in-flight lookup withdraws that mention without consuming it.
        let dave = UserID()
        services.people["dave"] = FakeServices.person(dave, "dave")
        services.dms[dave] = ConversationID.test(12)
        services.onLookup = { name in
            if name == "dave" { reopened.leave() }
        }
        await reopened.messageSent("@dave", in: groupChat)
        #expect(reopened.activeOffer == nil)

        services.onLookup = nil
        await reopened.messageSent("@dave", in: groupChat)
        #expect(reopened.activeOffer?.typedName == "dave")
    }

    @Test("Rapid overlapping sends preserve message order even when the second lookup is faster")
    func rapidSendsPreserveMessageOrder() async throws {
        let h = Harness(presentation: .strip)
        h.services.dms[bob] = bobDM
        h.services.dms[carol] = carolDM

        var resumeBob: CheckedContinuation<Void, Never>?
        h.services.onAsyncLookup = { name in
            if name == "bob" {
                await withCheckedContinuation { resumeBob = $0 }
            }
        }

        let first = Task { await h.offers.messageSent("@bob", in: groupChat) }
        // Yield until @bob's lookup is suspended inside messageSent.
        while resumeBob == nil { await Task.yield() }

        let second = Task { await h.offers.messageSent("@carol", in: groupChat) }
        // Give the second pass turns to run; it must wait behind the first pass.
        for _ in 0..<5 { await Task.yield() }
        #expect(h.offers.activeOffer == nil)

        resumeBob?.resume()
        await first.value
        await second.value

        #expect(h.offers.activeOffer?.typedName == "bob")
        h.offers.finish(try #require(h.offers.activeOffer))
        #expect(h.offers.activeOffer?.typedName == "carol")
    }

    @Test("A queued paid offer skipped during a temporary paid block is withdrawn and can be offered later")
    func skippedPaidOfferWithdrawsLedgerKey() async throws {
        let h = Harness(presentation: .strip)
        h.services.dms[bob] = bobDM

        // @bob is shown first; @carol is queued as a paid offer behind @bob.
        await h.offers.messageSent("@bob @carol", in: groupChat)
        let bobOffer = try #require(h.offers.activeOffer)
        #expect(bobOffer.typedName == "bob")

        // Another group temporarily holds a paid block for @carol (e.g. payment in flight).
        h.ledger.blockPaid(carol)

        // Closing @bob advances past @carol, skipping her while blocked.
        h.offers.finish(bobOffer)
        #expect(h.offers.activeOffer == nil)

        // The other group's payment is declined and lifts the block; @carol never saw an offer here,
        // so mentioning her again in this group must still offer her.
        h.ledger.unblockPaid(carol)
        await h.offers.messageSent("@carol", in: groupChat)
        #expect(h.offers.activeOffer?.typedName == "carol")
    }
}
