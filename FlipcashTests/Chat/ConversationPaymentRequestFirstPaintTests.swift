//
//  ConversationPaymentRequestFirstPaintTests.swift
//  FlipcashTests
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Foundation
import os
import Testing
import SharedCore
import FlipcashCore
import FlipcashStore
@testable import Flipcash

/// A chat's stored payment requests draw on the transcript's first paint, so the card and the
/// request rows never fill in after the chat opens and push the messages around them.
@MainActor
@Suite("ConversationLoadCoordinator payment request first paint")
struct ConversationPaymentRequestFirstPaintTests {

    private let me = UUID()
    private let creator = UUID()
    private let requestID = PaymentRequestID(data: Data([1]))
    private let base = Date(timeIntervalSince1970: 1_800_000_000)

    /// The group's seal as `userID` holds it; private groups seal every request title with it.
    private func seal(as userID: UUID) -> ChatSeal {
        ChatSeal(cipher: DefaultChatCipher.shared, groupKey: Data(repeating: 9, count: 32), conversationID: .test(1), selfUserID: userID)
    }

    private func request(
        id: PaymentRequestID? = nil,
        status: GroupPaymentRequest.Status = .open,
        closedAt: Date? = nil,
        text: GroupPaymentRequest.Text = .plaintext(title: "Dinner", description: "")
    ) -> GroupPaymentRequest {
        GroupPaymentRequest(
            id: id ?? requestID,
            creator: creator,
            createdAt: base,
            status: status,
            closedAt: closedAt,
            version: 1,
            chatID: .test(1),
            split: .init(
                text: text,
                currency: "usd",
                endsAt: base.addingTimeInterval(86_400),
                shares: [
                    .init(userID: creator, nativeAmount: 10, paidAt: base, settlement: .creator),
                    .init(userID: me, nativeAmount: 10, paidAt: nil, settlement: nil),
                ]
            )
        )
    }

    private func message(_ id: UInt64, from sender: UUID, _ content: ConversationMessage.Content, minutes: Double) -> ConversationMessage {
        ConversationMessage(
            id: MessageID(value: id),
            senderID: sender,
            content: content,
            date: base.addingTimeInterval(minutes * 60),
            unreadSeq: 0
        )
    }

    /// Opens a chat of `type` whose store already holds `stored` and `persisted`, the way a relaunch
    /// finds it, with `heldSeal` loaded beforehand the way the chat list row loads it, and `storedSeal`
    /// as the seal the chat key kept on the device opens. The open waits up to `readCap` for the stored
    /// read; the default never runs out, so only a test that sets it races the read. `hydrated` reads
    /// the stored rows in first, the way the chat list row does.
    private func open(
        stored: [GroupPaymentRequest],
        persisted: [ConversationMessage],
        type: ConversationType = .group,
        heldSeal: ChatSeal? = nil,
        storedSeal: @escaping PaymentRequests.StoredSeal = { _ in nil },
        getRequest: @escaping PaymentRequests.GetRequest = { _ in throw ErrorGetPaymentRequest.unknown },
        readCap: Duration = .seconds(60),
        hydrated: Bool = false,
        otherMembers: [ConversationMember] = [],
        known: [UserID: ConversationMember] = [:],
        paidPayers: [GroupPaymentRequest.Payer] = [],
        database: Database,
        openTook: ((Duration) -> Void)? = nil
    ) async throws -> ConversationLoadCoordinator {
        let chat = Conversation(
            id: .test(1),
            members: [
                ConversationMember(userID: creator, displayName: "Alex"),
                ConversationMember(userID: me, displayName: "Me"),
            ] + otherMembers,
            lastMessage: nil,
            lastActivity: base,
            type: type,
            title: "Group"
        )
        let mock = MockConversations()
        switch type {
        case .group:
            mock.groupFeed = [chat]
        case .contactDm, .tipDm:
            mock.feed = [chat]
        }
        let controller = ConversationController(
            fetching: mock, membership: mock, viewerSettings: mock, messaging: mock, streaming: mock,
            contactNaming: MockDMContactNaming(),
            database: database,
            owner: .generate()!, selfUserID: me
        )
        controller.start()
        try await waitUntil { mock.streamOpened && controller.conversation(withID: .test(1)) != nil }
        try database.upsertConversationMessages(persisted, conversationID: .test(1))
        try database.upsertPaymentRequests(stored)
        let directory = KnownAuthorDirectory(read: { known }, fetch: { _ in throw CancellationError() }, cache: { _ in })
        await directory.reload()

        // A relaunched store: nothing held in memory, every network read failing.
        let paymentRequests = PaymentRequests(
            getChatPage: { _, _, _ in throw ErrorGetChatPaymentRequests.unknown },
            getRequest: getRequest,
            openingSeal: { _ in heldSeal },
            storedSeal: storedSeal,
            database: database,
            prePaintReadCap: readCap
        )
        if heldSeal != nil {
            await paymentRequests.loadSeal(for: .test(1))
        }
        if hydrated {
            await paymentRequests.hydrate(.test(1))
        }
        if !paidPayers.isEmpty {
            paymentRequests.payers.record(page: paidPayers, version: 1, for: requestID)
        }
        let started = ContinuousClock.now
        let coordinator = ConversationLoadCoordinator(
            conversationID: .test(1),
            controller: controller,
            session: .mock,
            knownAuthors: directory,
            paymentRequests: paymentRequests
        )
        openTook?(ContinuousClock.now - started)
        return coordinator
    }

    @Test("A stored request's card is worded on the first paint")
    func storedRequest_cardDrawsOnFirstPaint() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let widget = message(1, from: creator, .widget(.paymentRequest(requestID)), minutes: 0)

        let coordinator = try await open(stored: [request()], persisted: [widget], database: database)

        // Read straight after init: a fill that waits for a task would show nil here.
        let cards = coordinator.items.compactMap { item -> ChatPaymentRequestContent? in
            guard case .message(let row) = item, case .paymentRequest(let content) = row.content else { return nil }
            return content
        }
        #expect(cards.count == 1)
        #expect(cards.first?.card?.title == "Dinner")
    }

    @Test("A stored encrypted request's card is worded on the first paint when the seal is held")
    func storedEncryptedRequest_cardDrawsOnFirstPaintWithHeldSeal() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let widget = message(1, from: creator, .widget(.paymentRequest(requestID)), minutes: 0)
        let sealed = request(text: try seal(as: creator).sealRequestText(title: "Dinner", description: ""))

        let coordinator = try await open(stored: [sealed], persisted: [widget], heldSeal: seal(as: me), database: database)

        #expect(cards(in: coordinator).first?.card?.title == "Dinner")
    }

    @Test("A stored encrypted request's card holds back its title on the first paint without the seal")
    func storedEncryptedRequest_cardLoadsWithoutSeal() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let widget = message(1, from: creator, .widget(.paymentRequest(requestID)), minutes: 0)
        let sealed = request(text: try seal(as: creator).sealRequestText(title: "Dinner", description: ""))

        let coordinator = try await open(stored: [sealed], persisted: [widget], database: database)

        let drawn = cards(in: coordinator)
        #expect(drawn.count == 1)
        #expect(drawn.first?.card?.title == "")
        #expect(drawn.first?.placeholderTitle != nil)
    }

    @Test("A stored encrypted request's card is worded on the first paint from the chat key kept on the device")
    func storedEncryptedRequest_cardDrawsOnFirstPaintFromStoredKey() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let widget = message(1, from: creator, .widget(.paymentRequest(requestID)), minutes: 0)
        let sealed = request(text: try seal(as: creator).sealRequestText(title: "Dinner", description: ""))
        // A push or deep-link open: no chat list row loaded the seal, so only the kept envelope has it.
        let owner = KeyPair.generate()!
        let sealer = SharedCoreGroupKeySealer()
        let envelope = try sealer.wrap(groupKey: Data(repeating: 9, count: 32), owner: owner, recipient: owner.publicKey, conversationID: .test(1))
        try database.store(.own(envelope: envelope, wrappedBy: me), for: .test(1))
        let groupKeys = GroupKeyEnvelopes(
            sealer: sealer, owner: owner, selfUserID: me,
            setEnvelope: { _, _ in throw CancellationError() },
            getEnvelope: { _ in throw CancellationError() },
            resolveKey: { _ in throw CancellationError() },
            envelopeStore: database
        )
        let me = me

        let coordinator = try await open(stored: [sealed], persisted: [widget], storedSeal: { id in
            groupKeys.storedKey(for: id).map { ChatSeal(cipher: DefaultChatCipher.shared, groupKey: $0, conversationID: id, selfUserID: me) }
        }, database: database)

        #expect(cards(in: coordinator).first?.card?.title == "Dinner")
    }

    @Test("A stored read that outlasts the cap paints a loading card, which the late read fills")
    func stalledStoredRead_paintsLoadingThenFills() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let widget = message(1, from: creator, .widget(.paymentRequest(requestID)), minutes: 0)
        let sealed = request(text: try seal(as: creator).sealRequestText(title: "Dinner", description: ""))
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let seal = seal(as: me)

        // The read stalls until the gate opens; it gives up after 2 s so a wait on it fails, not hangs.
        let coordinator = try await open(stored: [sealed], persisted: [widget], storedSeal: { _ in
            _ = gate.wait(timeout: .now() + 2)
            return seal
        }, readCap: .zero, database: database)

        let painted = cards(in: coordinator)
        #expect(painted.count == 1)
        #expect(painted.first?.card == nil)

        gate.signal()
        try await waitUntil { cards(in: coordinator).first?.card?.title == "Dinner" }
    }

    @Test("A SQLite read that outlasts the cap doesn't hold the first paint past it")
    func slowSQLiteRead_firstPaintReturnsAtCap() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let widget = message(1, from: creator, .widget(.paymentRequest(requestID)), minutes: 0)
        // Enough rows that the real query and decode run well past the cap. The read shares the
        // store's one reader connection with the paint's own reads, so this checks they aren't queued
        // behind it.
        let filler = (1...Self.slowReadRows).map { index in
            request(id: PaymentRequestID(data: withUnsafeBytes(of: UInt32(index).bigEndian) { Data($0) } + Data([0xFF])))
        }
        try database.upsertPaymentRequests(filler)
        let fullRead = try measure { _ = try database.paymentRequests(in: .test(1)) }
        let cap = Duration.milliseconds(20)
        try #require(fullRead > cap * 4, "the stored read must clearly outlast the cap; it took \(fullRead)")
        var took = Duration.zero

        let coordinator = try await open(
            stored: [request()], persisted: [widget], readCap: cap, database: database,
            openTook: { took = $0 }
        )

        #expect(took < cap + (fullRead - cap) / 2, "open took \(took); the read alone takes \(fullRead)")
        #expect(cards(in: coordinator).first?.card == nil)
        try await waitUntil(timeout: .seconds(30)) { cards(in: coordinator).first?.card?.title == "Dinner" }
    }

    private static let slowReadRows = 30_000

    private func measure(_ work: () throws -> Void) rethrows -> Duration {
        let started = ContinuousClock.now
        try work()
        return ContinuousClock.now - started
    }

    @Test("A DM's request widget draws unsupported on the first paint, without reading the request")
    func dmWidget_drawsUnsupportedWithoutRead() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let widget = message(1, from: creator, .widget(.paymentRequest(requestID)), minutes: 0)
        // A share payment's row reads its request too; that read landing means the open's reads have run.
        let sentinel = PaymentRequestID(data: Data([2]))
        let payment = ConversationMessage(
            id: MessageID(value: 2), senderID: creator, content: .text("paid"),
            paymentRequestID: sentinel, date: base.addingTimeInterval(60), unreadSeq: 0
        )
        let reads = OSAllocatedUnfairLock<[PaymentRequestID]>(initialState: [])

        let coordinator = try await open(stored: [], persisted: [widget, payment], type: .contactDm, getRequest: { id in
            reads.withLock { $0.append(id) }
            throw ErrorGetPaymentRequest.denied
        }, database: database)

        let unsupported = coordinator.items.filter { item in
            guard case .message(let row) = item, case .unavailable(.updateApp) = row.content else { return false }
            return true
        }
        #expect(unsupported.count == 1)
        try await waitUntil { reads.withLock { $0.contains(sentinel) } }
        #expect(!reads.withLock { $0.contains(requestID) })
    }

    @Test("A tip DM's stored request draws its one-payer card on the first paint")
    func tipDmWidget_drawsCardOnFirstPaint() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let widget = message(1, from: creator, .widget(.paymentRequest(requestID)), minutes: 0)
        let dmRequest = GroupPaymentRequest(
            id: requestID,
            creator: creator,
            createdAt: base,
            status: .open,
            closedAt: nil,
            version: 1,
            kind: .dm,
            chatID: .test(1),
            split: nil,
            collection: PaymentRequestCreateViewModel.collection(asking: FiatAmount(value: 1, currency: .usd)),
            payerSummary: .init(payerCount: 1, paidCount: 0, nativeAmountDue: 0, nativeAmountPaid: 0)
        )

        let coordinator = try await open(stored: [dmRequest], persisted: [widget], type: .tipDm, database: database)

        let drawn = cards(in: coordinator)
        #expect(drawn.count == 1)
        #expect(drawn.first?.card?.title == "$1")
        #expect(drawn.first?.card?.progressLine == "Not paid yet")
    }

    @Test("A tip DM share payment notice names the counterpart instead of Someone")
    func tipDmSharePayment_namesCounterpart() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let widget = message(1, from: me, .widget(.paymentRequest(requestID)), minutes: 0)
        let payment = ConversationMessage(
            id: MessageID(value: 2),
            senderID: creator,
            content: .cash(ExchangedFiat(nativeAmount: .usd(1), rate: .oneToOne)),
            paymentRequestID: requestID,
            date: base.addingTimeInterval(60),
            unreadSeq: 0
        )
        let dmRequest = GroupPaymentRequest(
            id: requestID,
            creator: me,
            createdAt: base,
            status: .open,
            closedAt: nil,
            version: 2,
            kind: .dm,
            chatID: .test(1),
            split: nil,
            collection: PaymentRequestCreateViewModel.collection(asking: FiatAmount(value: 1, currency: .usd)),
            payerSummary: .init(payerCount: 1, paidCount: 1, nativeAmountDue: 0, nativeAmountPaid: 1)
        )

        let coordinator = try await open(stored: [dmRequest], persisted: [widget, payment], type: .tipDm, database: database)

        let events = coordinator.items.compactMap { item -> ChatRequestEvent? in
            guard case .requestEvent(let event) = item else { return nil }
            return event
        }
        let notice = try #require(events.first)
        #expect(notice.caption.map(\.text).joined() == "Alex paid you")
        #expect(notice.amount == "$1")
    }

    @Test("A DM open skips the stored request read, whose result it never draws")
    func dmOpen_skipsStoredRead() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let widget = message(1, from: creator, .widget(.paymentRequest(requestID)), minutes: 0)
        // Encrypted text makes the stored read open the seal, so a seal lookup means the read ran.
        let encrypted = request(text: .encrypted(scheme: 1, nonce: Data([1]), ciphertext: Data([2])))
        let sealLookups = OSAllocatedUnfairLock(initialState: 0)

        _ = try await open(
            stored: [encrypted], persisted: [widget], type: .contactDm,
            storedSeal: { _ in sealLookups.withLock { $0 += 1 }; return nil },
            database: database
        )

        #expect(sealLookups.withLock { $0 } == 0)
    }

    @Test("R7-R9: a group ticket names its paid payers from the roster and the known members, and fetches no one else")
    func groupTicket_namesPaidPayersFromKnownMembers() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let rostered = UUID(), known = UUID(), stranger = UUID()
        let widget = message(1, from: creator, .widget(.paymentRequest(requestID)), minutes: 0)
        let collection = GroupPaymentRequest(
            id: requestID,
            creator: creator,
            createdAt: base,
            status: .open,
            closedAt: nil,
            version: 1,
            kind: .groupChat,
            chatID: .test(1),
            split: nil,
            collection: PaymentRequestCreateViewModel.collection(asking: FiatAmount(value: 1, currency: .usd)),
            payerSummary: .init(payerCount: 4, paidCount: 4, nativeAmountDue: 0, nativeAmountPaid: 4)
        )
        let paid = [rostered, known, stranger, me].map {
            GroupPaymentRequest.Payer(userID: $0, nativeAmountDue: 0, nativeAmountPaid: 1, status: .paid(paidAt: base, settlement: .manual))
        }

        let coordinator = try await open(
            stored: [collection],
            persisted: [widget],
            otherMembers: [ConversationMember(userID: rostered, displayName: "Bea Jones")],
            known: [known: ConversationMember(userID: known, displayName: "Cy")],
            paidPayers: paid,
            database: database
        )

        let content = try #require(cards(in: coordinator).first)
        guard case .group(_, let ticketPayers)? = content.card?.ticket?.status else {
            Issue.record("expected a group ticket")
            return
        }
        #expect(content.paidFaces.map(\.id) == ticketPayers)
        let names = Dictionary(uniqueKeysWithValues: content.paidFaces.map { ($0.id, $0.name) })
        #expect(names == [rostered: "Bea Jones", known: "Cy", stranger: "", me: "Me"])
        // The named payers' pictures load with the authors'; the unknown one starts no fetch.
        let attributed = Set(coordinator.attributedMembers.compactMap(\.userID))
        #expect(attributed.isSuperset(of: [rostered, known]))
        #expect(!attributed.contains(stranger))
        #expect(!coordinator.unattributedSenders.contains(stranger))
    }

    private func cards(in coordinator: ConversationLoadCoordinator) -> [ChatPaymentRequestContent] {
        coordinator.items.compactMap { item in
            guard case .message(let row) = item, case .paymentRequest(let content) = row.content else { return nil }
            return content
        }
    }

    @Test("A stored closed request's row is placed on the first paint")
    func storedClosedRequest_rowDrawsOnFirstPaint() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let widget = message(1, from: creator, .widget(.paymentRequest(requestID)), minutes: 0)
        let later = message(2, from: me, .text("later"), minutes: 10)
        let closed = request(status: .closed, closedAt: base.addingTimeInterval(5 * 60))

        let coordinator = try await open(stored: [closed], persisted: [widget, later], database: database)

        let rows = coordinator.items.filter { item in
            if case .requestEvent = item { return true } else { return false }
        }
        #expect(rows.count == 1)
    }

    @Test("A sealed request's rows are placed on the first paint while the seal loads, and take its title when it lands")
    func hydratedSealedRequest_rowsDrawBeforeSeal() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let widget = message(1, from: creator, .widget(.paymentRequest(requestID)), minutes: 0)
        let later = message(2, from: me, .text("later"), minutes: 10)
        let closed = request(
            status: .closed, closedAt: base.addingTimeInterval(5 * 60),
            text: try seal(as: creator).sealRequestText(title: "Dinner", description: "")
        )
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let seal = seal(as: me)
        func rows() -> [ChatRequestEvent] {
            coordinator.items.compactMap { item in
                guard case .requestEvent(let event) = item else { return nil }
                return event
            }
        }

        let coordinator = try await open(
            stored: [closed], persisted: [widget, later],
            storedSeal: keyLandsAfterListHydrate(gate: gate, seal: seal),
            hydrated: true, database: database
        )

        // Inserted only once the seal opens the title, the row would push the transcript.
        #expect(rows().map(\.id) == ["req-closed-01"])
        #expect(rows().first?.title == nil)
        // Laid out at the sealed title's size, so the title lands without moving the rows around it.
        #expect(rows().first?.placeholderTitle?.count == "Dinner".count)
        // An untitled row of a split doesn't tap through to a request the viewer can't read yet.
        #expect(rows().first?.requestID == nil)

        gate.signal()
        try await waitUntil { rows().first?.title == "Dinner" }
        #expect(rows().map(\.id) == ["req-closed-01"])
        #expect(rows().first?.requestID == requestID.data)
    }

    @Test("A group the chat list hasn't hydrated paints its stored card on the first frame under the production cap")
    func unhydratedGroup_paintsStoredCardOnFirstFrame() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let widget = message(1, from: creator, .widget(.paymentRequest(requestID)), minutes: 0)

        let coordinator = try await open(
            stored: [request()], persisted: [widget],
            readCap: PaymentRequests.prePaintReadCap, database: database
        )

        #expect(cards(in: coordinator).first?.card?.title == "Dinner")
    }

    @Test("A group the chat list already hydrated opens without a blocking read, even when its seal is still loading")
    func hydratedGroup_opensWithoutBlockingRead() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let widget = message(1, from: creator, .widget(.paymentRequest(requestID)), minutes: 0)
        let sealed = request(text: try seal(as: creator).sealRequestText(title: "Dinner", description: ""))
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let seal = seal(as: me)
        var took = Duration.zero

        // The open's stored-key lookup stalls for 2 s; a blocking read under the 60 s cap would hold
        // the open that long.
        let coordinator = try await open(
            stored: [sealed], persisted: [widget],
            storedSeal: keyLandsAfterListHydrate(gate: gate, seal: seal),
            readCap: .seconds(60), hydrated: true, database: database,
            openTook: { took = $0 }
        )

        #expect(took < .milliseconds(500), "open took \(took)")
        #expect(cards(in: coordinator).first?.card?.title == "")
        #expect(cards(in: coordinator).first?.placeholderTitle?.count == "Dinner".count)

        gate.signal()
        try await waitUntil { cards(in: coordinator).first?.card?.title == "Dinner" }
    }

    @Test("A sealed expired request's card reads Expired while its seal loads, with only the title held back")
    func sealedExpiredRequest_showsTrueStatusBeforeSeal() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let widget = message(1, from: creator, .widget(.paymentRequest(requestID)), minutes: 0)
        let sealed = request(status: .expired, text: try seal(as: creator).sealRequestText(title: "Dinner", description: ""))
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let seal = seal(as: me)

        let coordinator = try await open(
            stored: [sealed], persisted: [widget],
            storedSeal: keyLandsAfterListHydrate(gate: gate, seal: seal),
            hydrated: true, database: database
        )

        // The status comes from the request's own fields, not its sealed text, so the card never
        // guesses "left to pay" for a request that has ended.
        let awaiting = try #require(cards(in: coordinator).first)
        #expect(awaiting.card?.statusLine == "Expired")
        #expect(awaiting.card?.isEnded == true)
        #expect(awaiting.card?.progressLine == "$10 paid, $20 requested")
        #expect(awaiting.placeholderTitle?.count == "Dinner".count)

        gate.signal()
        try await waitUntil { cards(in: coordinator).first?.card?.title == "Dinner" }
        let filled = try #require(cards(in: coordinator).first)
        #expect(filled.placeholderTitle == nil)
        // Only the title changes when the seal lands.
        #expect(filled.card?.statusLine == awaiting.card?.statusLine)
        #expect(filled.card?.progressLine == awaiting.card?.progressLine)
        #expect(filled.card?.fraction == awaiting.card?.fraction)
        #expect(filled.card?.isEnded == awaiting.card?.isEnded)
    }

    @Test("An already-hydrated chat draws on first paint and skips redundant stored reads")
    func alreadyHydratedChat_skipsRedundantRead() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let widget = message(1, from: creator, .widget(.paymentRequest(requestID)), minutes: 0)
        let sealed = request(text: try seal(as: creator).sealRequestText(title: "Dinner", description: ""))
        let sealLookups = OSAllocatedUnfairLock(initialState: 0)

        let chat = Conversation(
            id: .test(1),
            members: [
                ConversationMember(userID: creator, displayName: "Alex"),
                ConversationMember(userID: me, displayName: "Me"),
            ],
            lastMessage: nil,
            lastActivity: base,
            type: .group,
            title: "Group"
        )
        let mock = MockConversations()
        mock.groupFeed = [chat]
        let controller = ConversationController(
            fetching: mock, membership: mock, viewerSettings: mock, messaging: mock, streaming: mock,
            contactNaming: MockDMContactNaming(),
            database: database,
            owner: .generate()!, selfUserID: me
        )
        controller.start()
        try await waitUntil { mock.streamOpened && controller.conversation(withID: .test(1)) != nil }
        try database.upsertConversationMessages([widget], conversationID: .test(1))
        try database.upsertPaymentRequests([sealed])
        let directory = KnownAuthorDirectory(read: { [:] }, fetch: { _ in throw CancellationError() }, cache: { _ in })
        await directory.reload()

        let paymentRequests = PaymentRequests(
            getChatPage: { _, _, _ in throw ErrorGetChatPaymentRequests.unknown },
            getRequest: { _ in throw ErrorGetPaymentRequest.unknown },
            openingSeal: { _ in seal(as: me) },
            storedSeal: { _ in sealLookups.withLock { $0 += 1 }; return nil },
            database: database
        )
        await paymentRequests.hydrate(.test(1))
        await paymentRequests.loadSeal(for: .test(1))
        let lookupsBeforeOpen = sealLookups.withLock { $0 }

        let coordinator = ConversationLoadCoordinator(
            conversationID: .test(1),
            controller: controller,
            session: .mock,
            knownAuthors: directory,
            paymentRequests: paymentRequests
        )

        #expect(cards(in: coordinator).first?.card?.title == "Dinner")
        #expect(sealLookups.withLock { $0 } == lookupsBeforeOpen)
    }

    /// A stored-key lookup that finds no key on the list's hydrate, as when the key reaches the
    /// device after it, and then stalls until `gate` opens, up to 2 s, before answering `seal`.
    private func keyLandsAfterListHydrate(gate: DispatchSemaphore, seal: ChatSeal) -> PaymentRequests.StoredSeal {
        let lookups = OSAllocatedUnfairLock(initialState: 0)
        return { _ in
            guard lookups.withLock({ $0 += 1; return $0 }) > 1 else { return nil }
            _ = gate.wait(timeout: .now() + 2)
            return seal
        }
    }

    @Test("A sealed request in a group the list hydrated is titled on the first paint from the key kept on the device")
    func hydratedSealedRequest_titledOnFirstPaint() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let widget = message(1, from: creator, .widget(.paymentRequest(requestID)), minutes: 0)
        let later = message(2, from: me, .text("later"), minutes: 10)
        let closed = request(
            status: .closed, closedAt: base.addingTimeInterval(5 * 60),
            text: try seal(as: creator).sealRequestText(title: "Dinner", description: "")
        )
        let seal = seal(as: me)

        let coordinator = try await open(
            stored: [closed], persisted: [widget, later],
            storedSeal: { _ in seal },
            hydrated: true, database: database
        )

        #expect(cards(in: coordinator).first?.card?.title == "Dinner")
        let rows = coordinator.items.compactMap { item -> ChatRequestEvent? in
            guard case .requestEvent(let event) = item else { return nil }
            return event
        }
        #expect(rows.map(\.title) == ["Dinner"])
    }

    @Test("A sealed request's row placed before the seal loads stays when the seal can't open its title")
    func unopenableSealedRequest_rowIsNotRemoved() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let widget = message(1, from: creator, .widget(.paymentRequest(requestID)), minutes: 0)
        let later = message(2, from: me, .text("later"), minutes: 10)
        let closed = request(
            status: .closed, closedAt: base.addingTimeInterval(5 * 60),
            text: try seal(as: creator).sealRequestText(title: "Dinner", description: "")
        )
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        // A different group key, which opens no title this chat sealed.
        let wrongSeal = ChatSeal(cipher: DefaultChatCipher.shared, groupKey: Data(repeating: 4, count: 32), conversationID: .test(1), selfUserID: me)
        func rows() -> [ChatRequestEvent] {
            coordinator.items.compactMap { item in
                guard case .requestEvent(let event) = item else { return nil }
                return event
            }
        }
        func cardIsUnsupported() -> Bool {
            coordinator.items.contains { item in
                guard case .message(let row) = item, case .unavailable(.updateApp) = row.content else { return false }
                return true
            }
        }

        let coordinator = try await open(
            stored: [closed], persisted: [widget, later],
            storedSeal: keyLandsAfterListHydrate(gate: gate, seal: wrongSeal),
            hydrated: true, database: database
        )
        #expect(rows().map(\.id) == ["req-closed-01"])

        gate.signal()
        try await waitUntil { cardIsUnsupported() }
        #expect(rows().map(\.id) == ["req-closed-01"])
        #expect(rows().first?.title == nil)
        #expect(rows().first?.requestID == nil)
    }
}
