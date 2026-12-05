//
//  PaymentRequestSpecTests.swift
//  FlipcashTests
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Foundation
import Testing
import FlipcashCore
@testable import Flipcash

/// The shared test cases from the group-requests spec, numbered as it numbers them.
@MainActor
@Suite("Group payment requests: shared spec cases")
struct PaymentRequestSpecTests {

    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let chat = ConversationID.test(1)
    private let creator = UUID()
    private let viewer = UUID()
    private let copy = PaymentRequestCopy(displayCurrency: .usd, rates: [:])

    private func request(
        id: UInt8 = 1,
        shares: Int = 4,
        amount: Double = 10,
        paid: Int = 0,
        status: GroupPaymentRequest.Status = .open,
        endsAt: Date? = nil,
        closedAt: Date? = nil,
        version: UInt64 = 1
    ) -> GroupPaymentRequest {
        let list = (0..<shares).map { index in
            GroupPaymentRequest.Share(
                userID: index == 0 ? creator : (index == 1 ? viewer : UUID()),
                nativeAmount: amount,
                settlement: index < paid ? (index == 0 ? .creator : .manual) : nil
            )
        }
        return GroupPaymentRequest(
            id: PaymentRequestID(data: Data([id])),
            creator: creator,
            createdAt: now.addingTimeInterval(-60),
            status: status,
            closedAt: closedAt,
            version: version,
            chatID: chat,
            split: .init(
                text: .plaintext(title: "Dinner", description: ""),
                currency: "usd",
                endsAt: endsAt ?? now.addingTimeInterval(7 * 24 * 3600),
                shares: list
            )
        )
    }

    private func status(endingIn seconds: TimeInterval) -> String {
        PaymentRequestCopy.statusLine(request(endsAt: now.addingTimeInterval(seconds)).deadline(at: now))
    }

    private func deadline(endingIn seconds: TimeInterval) -> GroupPaymentRequest.Deadline {
        request(endsAt: now.addingTimeInterval(seconds)).deadline(at: now)
    }

    // MARK: - Amounts -

    @Test("1: 26 shares of $20 with only the creator's paid")
    func onlyCreatorPaid() {
        let r = request(shares: 26, amount: 20, paid: 1)
        #expect(copy.progressLine(r) == "$20 paid, $520 requested")
        #expect(copy.deckAmounts(r) == "$20 of $520")
        #expect(abs(r.paidFraction - 1.0 / 26.0) < 1e-12)
    }

    @Test("2: 4 shares of $10, three paid, CLOSED")
    func closedWithOneUnpaid() {
        let r = request(paid: 3, status: .closed, closedAt: now.addingTimeInterval(-60))
        #expect(copy.progressLine(r) == "$30 paid, $40 requested")
        #expect(PaymentRequestCopy.statusLine(r.deadline(at: now)) == "Closed")
        let unpaid = try! #require(r.split?.shares.last)
        #expect(PaymentRequestCopy.shareStatus(unpaid, requestIsOpen: r.effectiveStatus(at: now) == .open) == "Didn't pay")
    }

    @Test("3: all shares paid")
    func paidInFull() {
        let r = request(paid: 4, status: .completed, closedAt: now.addingTimeInterval(-60))
        #expect(PaymentRequestCopy.statusLine(r.deadline(at: now)) == "Paid in full")
        #expect(r.paidFraction == 1)
        #expect(r.isEnded(at: now))
        #expect(GroupPaymentRequest.deckOrder([r], at: now).isEmpty)
    }

    // MARK: - Status line -

    @Test("4: 7 days left") func sevenDays() { #expect(status(endingIn: 7 * 86_400) == "7 days left to pay") }
    @Test("5: 6 d 1 h rounds up to 7 days") func sixDaysOneHour() { #expect(status(endingIn: 6 * 86_400 + 3_600) == "7 days left to pay") }
    @Test("6: 23 h 10 min reads 24 hours") func underADay() { #expect(status(endingIn: 23 * 3_600 + 600) == "24 hours left to pay") }
    @Test("22: exactly 24 hours reads in hours") func exactlyADay() { #expect(status(endingIn: 24 * 3_600) == "24 hours left to pay") }
    @Test("7: exactly 1 hour") func oneHour() { #expect(status(endingIn: 3_600) == "1 hour left to pay") }
    @Test("8: 30 s reads 1 minute") func thirtySeconds() { #expect(status(endingIn: 30) == "1 minute left to pay") }

    @Test("52: 7 d 59 s reads 7 days, not 8") func sevenDaysPlusSeconds() { #expect(deadline(endingIn: 7 * 86_400 + 59) == .daysLeft(7)) }
    @Test("53: 7 d 4 min still reads 7 days") func sevenDaysPlusFourMinutes() { #expect(deadline(endingIn: 7 * 86_400 + 4 * 60) == .daysLeft(7)) }
    @Test("54: 7 d 6 min reads 8 days") func sevenDaysPlusSixMinutes() { #expect(deadline(endingIn: 7 * 86_400 + 6 * 60) == .daysLeft(8)) }
    @Test("55: 24 h 30 s reads 24 hours") func dayPlusSeconds() { #expect(deadline(endingIn: 24 * 3_600 + 30) == .hoursLeft(24)) }
    @Test("56: 24 h 6 min reads 2 days") func dayPlusSixMinutes() { #expect(deadline(endingIn: 24 * 3_600 + 6 * 60) == .daysLeft(2)) }
    @Test("57: 1 h 2 min reads 1 hour") func hourPlusTwoMinutes() { #expect(deadline(endingIn: 3_600 + 2 * 60) == .hoursLeft(1)) }

    @Test("9: OPEN past its deadline reads as EXPIRED at ends_at")
    func pastDeadline() {
        let endsAt = now.addingTimeInterval(-1)
        let r = request(endsAt: endsAt)
        #expect(r.effectiveStatus(at: now) == .expired)
        #expect(r.effectiveClosedAt(at: now) == endsAt)
        #expect(PaymentRequestCopy.statusLine(r.deadline(at: now)) == "Expired")
        #expect(r.isEnded(at: now))
        #expect(GroupPaymentRequest.deckOrder([r], at: now).isEmpty)
    }

    // MARK: - Merge -

    private func store(holding existing: GroupPaymentRequest, thenIngest incoming: GroupPaymentRequest) -> GroupPaymentRequest? {
        let store = PaymentRequests(getChatPage: { _, _, _ in [] }, getRequest: { _ in throw ErrorGetPaymentRequest.unknown })
        store.ingest([existing])
        store.ingest([incoming])
        return store.request(existing.id)
    }

    @Test("10: an older version never replaces a newer one")
    func olderVersion() {
        let kept = store(holding: request(version: 5), thenIngest: request(status: .closed, version: 4))
        #expect(kept?.version == 5)
        #expect(kept?.status == .open)
    }

    @Test("11: at an equal version EXPIRED replaces OPEN")
    func expiredReplacesOpen() {
        #expect(store(holding: request(version: 5), thenIngest: request(status: .expired, version: 5))?.status == .expired)
    }

    @Test("12: at an equal version OPEN never replaces EXPIRED")
    func openKeepsExpired() {
        #expect(store(holding: request(status: .expired, version: 5), thenIngest: request(version: 5))?.status == .expired)
    }

    // MARK: - Deck -

    @Test("13: open by nearest deadline; ended requests are not in the deck")
    func deckOrder() {
        let twoDays = request(id: 1, endsAt: now.addingTimeInterval(2 * 86_400))
        let fiveDays = request(id: 2, endsAt: now.addingTimeInterval(5 * 86_400))
        let closed = request(id: 3, status: .closed, closedAt: now.addingTimeInterval(-3 * 3_600))
        let expired = request(id: 4, status: .expired, endsAt: now.addingTimeInterval(-30 * 3_600), closedAt: now.addingTimeInterval(-30 * 3_600))

        let deck = GroupPaymentRequest.deckOrder([closed, expired, fiveDays, twoDays], at: now)

        #expect(deck.map(\.id) == [twoDays.id, fiveDays.id])
    }

    private func emptyStore() -> PaymentRequests {
        PaymentRequests(getChatPage: { _, _, _ in [] }, getRequest: { _ in throw ErrorGetPaymentRequest.unknown })
    }

    private func deckItems(_ store: PaymentRequests, at now: Date) -> [PaymentRequestDeckItem] {
        store.deckItems(for: chat, viewer: viewer, order: PaymentRequestDeckOrder(), copy: copy, now: now)
    }

    private func timelineStatus(_ store: PaymentRequests, _ id: PaymentRequestID) -> String? {
        guard case .card(let card) = store.cardState(for: id, in: chat, sentBy: creator, copy: copy, now: now) else { return nil }
        return card.statusLine
    }

    @Test("58: the last unpaid share is paid, so the request leaves the deck and the deck fades out")
    func completingLeavesDeck() async throws {
        let store = emptyStore()
        store.ingest([request(id: 1, paid: 3)])
        let before = deckItems(store, at: now)
        #expect(before.count == 1)

        let presence = PaymentRequestDeckPresence()
        presence.update(before, completed: { _ in nil }, animates: true)
        #expect(presence.isVisible)

        store.ingest([request(id: 1, paid: 4, status: .completed, closedAt: now, version: 2)])
        let after = deckItems(store, at: now)
        #expect(after.isEmpty)
        #expect(timelineStatus(store, before[0].id) == "Paid in full")

        // The completed card stays, its ring swept to full, before the deck fades out.
        let completed = store.completedDeckItem(before[0].id, viewer: viewer, copy: copy, now: now)
        #expect(completed?.card.fraction == 1)
        presence.update(after, completed: { store.completedDeckItem($0, viewer: viewer, copy: copy, now: now) }, animates: true)
        #expect(presence.held?.map(\.card.fraction) == [1])
        #expect(presence.isVisible)

        // Polled: the sweep's clock starts when its task first gets the main actor, which other
        // suites in the same process can hold well past any fixed margin.
        try await waitUntil(presence) { $0.held == nil }
        #expect(!presence.isVisible)
    }

    @Test("58: under Reduce Motion the completed request leaves at once")
    func completingLeavesWithoutMotion() {
        let store = emptyStore()
        store.ingest([request(id: 1, paid: 3)])
        let presence = PaymentRequestDeckPresence()
        presence.update(deckItems(store, at: now), completed: { _ in nil }, animates: true)
        store.ingest([request(id: 1, paid: 4, status: .completed, closedAt: now, version: 2)])
        presence.update(deckItems(store, at: now), completed: { store.completedDeckItem($0, viewer: viewer, copy: copy, now: now) }, animates: false)
        #expect(presence.held == nil)
        #expect(!presence.isVisible)
    }

    @Test("58: a closed or expired request leaves without holding its place")
    func closedLeavesWithoutSweep() throws {
        let store = emptyStore()
        store.ingest([request(id: 1), request(id: 2, endsAt: now.addingTimeInterval(86_400))])
        let previous = deckItems(store, at: now)
        let live = Array(previous.dropFirst())
        let held = try #require(PaymentRequestDeckPresence.holding(previous: previous, live: live, completed: { _ in nil }))
        #expect(!held.sweeps)
        #expect(held.items.map(\.id) == previous.map(\.id))
        #expect(PaymentRequestDeckPresence.holding(previous: live, live: live, completed: { _ in nil }) == nil)
    }

    @Test("59: of OPEN, COMPLETED, CLOSED and EXPIRED, only the OPEN one is in the deck")
    func onlyOpenInDeck() {
        let store = emptyStore()
        let open = request(id: 1)
        let completed = request(id: 2, paid: 4, status: .completed, closedAt: now.addingTimeInterval(-3_600))
        let closed = request(id: 3, status: .closed, closedAt: now.addingTimeInterval(-3_600))
        let expired = request(id: 4, status: .expired, endsAt: now.addingTimeInterval(-3_600), closedAt: now.addingTimeInterval(-3_600))
        store.ingest([open, completed, closed, expired])

        #expect(deckItems(store, at: now).map(\.id) == [open.id])
        #expect(timelineStatus(store, completed.id) == "Paid in full")
        #expect(timelineStatus(store, closed.id) != nil)
        #expect(timelineStatus(store, expired.id) == "Expired")
    }

    @Test("60: the front card leaves at its ends_at and the other comes to the front")
    func frontExpiresOnScreen() {
        let store = emptyStore()
        let endsAt = now.addingTimeInterval(90)
        let front = request(id: 1, endsAt: endsAt)
        let back = request(id: 2, endsAt: now.addingTimeInterval(86_400))
        store.ingest([front, back])

        #expect(deckItems(store, at: now).map(\.id) == [front.id, back.id])
        // The deck wakes at ends_at itself, not at the next minute's refresh.
        #expect(GroupPaymentRequest.nextExpiry(of: [front, back], after: now) == endsAt)
        #expect(deckItems(store, at: endsAt.addingTimeInterval(-1)).map(\.id) == [front.id, back.id])
        #expect(deckItems(store, at: endsAt).map(\.id) == [back.id])
        #expect(GroupPaymentRequest.nextExpiry(of: [back], after: endsAt) == back.split?.endsAt)
    }

    @Test("23: an OPEN request the viewer owes on sorts before one they have paid")
    func deckOrderOwedFirst() {
        let owedFiveDays = request(id: 1, paid: 1, endsAt: now.addingTimeInterval(5 * 86_400))
        let paidTwoDays = request(id: 2, paid: 2, endsAt: now.addingTimeInterval(2 * 86_400))

        let deck = GroupPaymentRequest.deckOrder([paidTwoDays, owedFiveDays], viewer: viewer, at: now)

        #expect(deck.map(\.id) == [owedFiveDays.id, paidTwoDays.id])
        #expect(owedFiveDays.isOwed(by: viewer, at: now))
        #expect(!paidTwoDays.isOwed(by: viewer, at: now))
        #expect(PaymentRequestCopy.timeLeft(owedFiveDays.deadline(at: now)) == "5 days left")
        #expect(PaymentRequestCopy.owedAccessibilityLabel(share: "$20", title: "Dinner", deadline: owedFiveDays.deadline(at: now), count: 2)
            == "2 requests, You owe $20 for Dinner, 5 days left to pay")
    }

    @Test("24: the creator never owes, and an ended request is never owed")
    func creatorNeverOwes() {
        let open = request(id: 1, paid: 0)
        let expired = request(id: 2, endsAt: now.addingTimeInterval(-60))

        #expect(!open.isOwed(by: creator, at: now))
        #expect(!expired.isOwed(by: viewer, at: now))
    }

    @Test("25: the viewer's only owed share becomes paid, so nothing is owed")
    func owedShareBecomesPaid() {
        let owed = request(id: 1, paid: 1, version: 1)
        let paid = request(id: 1, paid: 2, version: 2)

        #expect(owed.isOwed(by: viewer, at: now))
        #expect(!paid.isOwed(by: viewer, at: now))
    }

    @Test("24–25: every viewer gets the stack, and only a viewer who owes gets You owe and Pay")
    @MainActor
    func stackForEveryViewer() {
        let store = PaymentRequests(getChatPage: { _, _, _ in [] }, getRequest: { _ in throw ErrorGetPaymentRequest.unknown })
        store.ingest([request(id: 1, paid: 1)])
        func front(for viewer: UUID) -> PaymentRequestDeckItem? {
            store.deckItems(for: chat, viewer: viewer, order: PaymentRequestDeckOrder(), copy: copy, now: now).first
        }

        let owing = front(for: viewer)
        #expect(owing?.owedShare != nil)
        if case .owes = owing?.viewerStatus {} else { Issue.record("expected .owes, got \(String(describing: owing?.viewerStatus))") }

        let asCreator = front(for: creator)
        #expect(asCreator != nil)
        #expect(asCreator?.owedShare == nil)
        #expect(asCreator?.viewerStatus == .creator)

        let outsider = front(for: UUID())
        #expect(outsider != nil)
        #expect(outsider?.owedShare == nil)
        #expect(outsider?.viewerStatus == .noShare)

        store.ingest([request(id: 1, paid: 2, version: 2)])
        let paid = front(for: viewer)
        #expect(paid != nil)
        #expect(paid?.owedShare == nil)
        if case .paid = paid?.viewerStatus {} else { Issue.record("expected .paid, got \(String(describing: paid?.viewerStatus))") }
    }

    @Test("27: dragging the stack up only pulls the front card a few points")
    @MainActor
    func upwardDragIsElastic() {
        let cap = PaymentRequestStack.maxUpwardPull

        #expect(PaymentRequestStack.upwardPull(40) == 0)
        #expect(PaymentRequestStack.upwardPull(0) == 0)
        let short = PaymentRequestStack.upwardPull(-10)
        let long = PaymentRequestStack.upwardPull(-400)
        #expect(short < 0 && short > -10)
        #expect(long < short)
        #expect(long > -cap)
    }

    // MARK: - Viewer status -

    /// A $45 request in $5 shares: the creator's, the viewer's, then seven others, `othersPaid` of
    /// them paid.
    private func ninePeople(viewerPaid: Bool, othersPaid: Int, version: UInt64 = 1) -> GroupPaymentRequest {
        let others = (0..<7).map { index in
            GroupPaymentRequest.Share(userID: UUID(), nativeAmount: 5, settlement: index < othersPaid ? .manual : nil)
        }
        let shares = [
            GroupPaymentRequest.Share(userID: creator, nativeAmount: 5, settlement: .creator),
            GroupPaymentRequest.Share(userID: viewer, nativeAmount: 5, settlement: viewerPaid ? .manual : nil),
        ] + others
        return GroupPaymentRequest(
            id: PaymentRequestID(data: Data([9])),
            creator: creator,
            createdAt: now.addingTimeInterval(-60),
            status: .open,
            closedAt: nil,
            version: version,
            chatID: chat,
            split: .init(
                text: .plaintext(title: "Dinner", description: ""),
                currency: "usd",
                endsAt: now.addingTimeInterval(7 * 24 * 3600),
                shares: shares
            )
        )
    }

    private func line(_ status: PaymentRequestViewerStatus, _ request: GroupPaymentRequest) -> String {
        String(status.line(amounts: copy.deckAmounts(request)).characters)
    }

    @Test("29: viewer paid their $5 share of a request at $15 of $45")
    func viewerPaid() {
        let r = ninePeople(viewerPaid: true, othersPaid: 1)
        let status = PaymentRequestViewerStatus(request: r, viewer: viewer, copy: copy)
        #expect(status.showsPaidBadge)
        #expect(line(status, r) == "✓ You paid $5 · $15 of $45")
        #expect(status.lead.map { String($0.characters) } == "✓ You paid $5")
        #expect(
            copy.deckAccessibilityLabel(front: r, title: "Dinner", viewerStatus: status, count: 1, now: now)
                == "Dinner, you paid $5, $15 of $45 paid, 7 days left to pay"
        )
    }

    @Test("30: viewer owes $5 on a request at $10 of $45")
    func viewerOwes() {
        let r = ninePeople(viewerPaid: false, othersPaid: 1)
        let status = PaymentRequestViewerStatus(request: r, viewer: viewer, copy: copy)
        #expect(!status.showsPaidBadge)
        #expect(line(status, r) == "You owe $5 · $10 of $45")
    }

    @Test("31: viewer created the request")
    func viewerCreated() {
        let r = ninePeople(viewerPaid: true, othersPaid: 1)
        let status = PaymentRequestViewerStatus(request: r, viewer: creator, copy: copy)
        #expect(!status.showsPaidBadge)
        #expect(line(status, r) == "Your request · $15 of $45")
    }

    @Test("32: viewer has no share")
    func viewerHasNoShare() {
        let r = ninePeople(viewerPaid: true, othersPaid: 1)
        let status = PaymentRequestViewerStatus(request: r, viewer: UUID(), copy: copy)
        #expect(!status.showsPaidBadge)
        #expect(line(status, r) == "$15 of $45")
        #expect(
            copy.deckAccessibilityLabel(front: r, title: "Dinner", viewerStatus: status, count: 2, now: now)
                == "2 requests, Dinner, $15 of $45 paid, 7 days left to pay"
        )
    }

    @Test("33: the creator marks the viewer's share paid, and the refetched request shows it")
    func markedPaidAfterRefetch() {
        let before = ninePeople(viewerPaid: false, othersPaid: 1)
        let after = GroupPaymentRequest.merged(existing: before, incoming: ninePeople(viewerPaid: true, othersPaid: 1, version: 2))
        #expect(!PaymentRequestViewerStatus(request: before, viewer: viewer, copy: copy).showsPaidBadge)
        let status = PaymentRequestViewerStatus(request: after, viewer: viewer, copy: copy)
        #expect(status.showsPaidBadge)
        #expect(line(status, after) == "✓ You paid $5 · $15 of $45")
    }

    // MARK: - Widgets and details -

    @Test("19: a widget from another chat, or not from the creator, is unsupported")
    func widgetBelongs() {
        let r = request()
        #expect(r.belongs(to: chat, sentBy: creator))
        #expect(!r.belongs(to: .test(2), sentBy: creator))
        #expect(!r.belongs(to: chat, sentBy: UUID()))
        #expect(!r.belongs(to: chat, sentBy: nil))
    }

    private func details(_ r: GroupPaymentRequest, viewer: UserID, intent: Bool) -> PaymentRequestDetailsContent {
        PaymentRequestDetailsContent(request: r, title: "Dinner", viewer: viewer, hasPaymentIntent: intent, copy: copy, now: now) { _ in "Ada" }
    }

    @Test("20: no payment_intent_id for the viewer hides Send")
    func noIntentNoSend() throws {
        let r = request()
        let debtor = try #require(r.split?.shares[1].userID)
        #expect(details(r, viewer: debtor, intent: false).payTitle == nil)
        #expect(details(r, viewer: debtor, intent: true).payTitle == "Pay $10")
    }

    @Test("Details rows: You, Paid, and the creator's mark-paid action only while OPEN")
    func detailsRows() throws {
        let open = details(request(paid: 2), viewer: creator, intent: false)
        #expect(open.requestedBy == "Requested by you")
        #expect(open.canClose)
        #expect(open.rows.map(\.name) == ["You", "Ada", "Ada", "Ada"])
        #expect(open.rows.map(\.status) == ["✓ Paid", "✓ Paid", "Hasn't paid yet", "Hasn't paid yet"])
        #expect(open.rows.map(\.action) == [.none, .none, .markPaid, .markPaid])

        let closed = details(request(paid: 2, status: .closed, closedAt: now), viewer: creator, intent: false)
        #expect(!closed.canClose)
        #expect(closed.rows.map(\.status) == ["✓ Paid", "✓ Paid", "Didn't pay", "Didn't pay"])
        #expect(closed.rows.allSatisfy { $0.action == .none })
    }
}
