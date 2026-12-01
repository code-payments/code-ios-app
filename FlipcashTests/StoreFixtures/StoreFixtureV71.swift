//
//  StoreFixtureV71.swift
//  FlipcashTests
//

import Foundation
@testable import FlipcashCore
import FlipcashStore
import FlipcashAPI

/// The contents of `store_fixture_v71.sqlite`: what the generator writes through the store's write paths,
/// and what the typed readers return from the checked-in file.
///
/// The fixture file is frozen at schema version 71. Changing a value here without regenerating it fails
/// `StoreFixtureV71Tests`, which is the point: the file, not this source, is what a shipped store holds.
enum StoreFixtureV71 {

    /// The fixture's resource name in the test bundle.
    static let resourceName = "store_fixture_v71"

    // MARK: - Identities -

    static let selfID = UUID(uuidString: "00000000-0000-0000-0000-00000000000A")!
    static let otherID = UUID(uuidString: "00000000-0000-0000-0000-00000000000B")!
    static let thirdID = UUID(uuidString: "00000000-0000-0000-0000-00000000000C")!

    /// A group with history on both sides of a gap, rules, viewer state, pins and a key envelope.
    static let groupID = ConversationID.test(0x31)
    /// A contact DM whose only message arrived as the feed's `lastMessage`.
    static let dmID = ConversationID.test(0x32)
    /// A hidden group joined through an invite, with no messages and an invite key bundle.
    static let inviteGroupID = ConversationID.test(0x33)

    static let paymentRequestID = PaymentRequestID(data: Data(repeating: 0x21, count: 16))
    static let mintKey = PublicKey.testMint(index: 1)

    /// A fixed instant `offset` seconds after the fixture's epoch; whole seconds survive the REAL columns exactly.
    static func at(_ offset: TimeInterval) -> Date {
        Date(timeIntervalSinceReferenceDate: 800_000_000 + offset)
    }

    // MARK: - Durable rows -

    static let blurhash = "LEHV6nWB2yk8"

    static func picture(_ byte: UInt8) -> ProfilePicture {
        ProfilePicture(
            blobID: BlobID(data: Data(repeating: byte, count: 16)),
            thumbnailBlobID: BlobID(data: Data(repeating: byte &+ 1, count: 16)),
            thumbnailBlurhash: blurhash
        )
    }

    /// Two dollars of USDF whose rate is what the reader synthesizes from the stored amounts.
    static let twoDollars = ExchangedFiat(
        onChainAmount: TokenAmount(quarks: 2_000_000, mint: .usdf),
        nativeAmount: .usd(2),
        currencyRate: Rate(fx: 1, currency: .usd)
    )

    static let reactions: ReactionState = {
        var state = ReactionState()
        state.applySummary([
            ReactionState.SummaryEntry(emoji: "👍", count: 2, selfReacted: true, version: 3, selfReactedAt: at(35)),
            ReactionState.SummaryEntry(emoji: "🔥", count: 1, selfReacted: false, version: 1, selfReactedAt: nil),
        ])
        return state
    }()

    static let linkPreview = MessageLinkPreview(
        url: "https://example.com/fixture",
        title: "Example",
        description: "A link preview",
        image: MediaAttachment(
            blobID: BlobID(data: Data(repeating: 0x45, count: 16)), width: 300, height: 200, blurhash: blurhash,
            sealed: SealedBlob(senderID: selfID, plaintextSize: 2048)
        )
    )

    static let pin = ConversationPin(Flipcash_Chat_V1_Pin.with {
        $0.messageID = .with { $0.value = 3 }
        $0.pinnedAt = .init(date: at(300))
        $0.message = .with {
            $0.messageID = .with { $0.value = 3 }
            $0.ts = .init(date: at(30))
            $0.content = [.with { $0.text = .with { $0.text = "Hello" } }]
        }
    })

    static let groupMembers: [ConversationMember] = [
        ConversationMember(
            userID: selfID, displayName: "Me", phoneE164: "+14155550100",
            readPointer: MessageID(value: 24), readPointerTimestamp: at(245),
            profilePicture: picture(0x71), username: Username("fixtureme")
        ),
        ConversationMember(userID: otherID, displayName: "Ada", username: Username("fixtureada")),
        ConversationMember(userID: thirdID, displayName: "Cy"),
    ]

    /// The group as the feed delivers it. It carries no `lastMessage`, so the page writes below create the gap.
    static let group = Conversation(
        id: groupID,
        members: groupMembers,
        lastMessage: nil,
        lastActivity: at(100),
        type: .group,
        title: "Fixture group",
        picture: picture(0x61),
        rosterSummary: ConversationRosterSummary(memberCount: 3, version: 7),
        rules: ConversationRules(
            listener: [ConversationListenerRule.minimumBalance(MinimumBalanceRequirement(amount: .usd(5), mints: [mintKey]))],
            speaker: [ConversationSpeakerRule.creator]
        ),
        viewerState: ConversationViewerState(
            mute: .until(at(900)), canEdit: true, version: 4, silence: .forever,
            canSilence: true, canBan: true, canInvite: true, canPin: true,
            archive: ConversationArchiveState(archivedAt: at(950))
        ),
        creator: selfID,
        useE2Ee: true,
        isPrivate: true,
        coverPicture: picture(0x63),
        pinSummary: ConversationPinSummary(latest: pin, count: 2, version: 5)
    )

    /// The first newest page, which ends up below the history gap.
    static let belowGap: [ConversationMessage] = [
        ConversationMessage(
            id: MessageID(value: 1), senderID: nil,
            content: .system(fallbackText: "Ada joined", event: .userJoined(userID: otherID, admittedBy: selfID)),
            date: at(10), unreadSeq: 1, eventSequence: 101
        ),
        ConversationMessage(
            id: MessageID(value: 2), senderID: nil,
            content: .system(fallbackText: "Cy joined", event: .userJoinedViaInvite(userID: thirdID, invitedBy: otherID)),
            date: at(20), unreadSeq: 2, eventSequence: 102
        ),
        ConversationMessage(
            id: MessageID(value: 3), senderID: otherID, content: .text("Hello"),
            date: at(30), unreadSeq: 3, eventSequence: 103,
            reactionState: reactions
        ),
        ConversationMessage(
            id: MessageID(value: 4), senderID: selfID, content: .cash(twoDollars),
            cashAction: .sent, cashReceiverID: otherID, paymentRequestID: paymentRequestID,
            cashReturn: CashReturn(hasOffer: true, returnOf: nil),
            date: at(40), unreadSeq: 4, eventSequence: 104,
            clientMessageID: UUID(uuidString: "00000000-0000-0000-0000-0000000000C4")!
        ),
    ]

    /// The older page fetched into the gap; it stops short of the rows below, so the gap narrows and stays.
    static let olderPage: [ConversationMessage] = [
        ConversationMessage(
            id: MessageID(value: 15), senderID: otherID,
            content: .widget(.shareProfile(ShareProfileWidget(username: Username("fixtureada")!))),
            date: at(150), unreadSeq: 15, eventSequence: 115
        ),
        ConversationMessage(
            id: MessageID(value: 16), senderID: selfID, content: .widget(.paymentRequest(paymentRequestID)),
            date: at(160), unreadSeq: 16, eventSequence: 116
        ),
        ConversationMessage(
            id: MessageID(value: 17), senderID: otherID, content: .widget(.unrecognized),
            date: at(170), unreadSeq: 17, eventSequence: 117
        ),
        ConversationMessage(
            id: MessageID(value: 18), senderID: nil, content: .system(fallbackText: "Group renamed", event: nil),
            date: at(180), unreadSeq: 18, eventSequence: 118
        ),
        ConversationMessage(
            id: MessageID(value: 19), senderID: selfID,
            content: .media([MediaAttachment(blobID: BlobID(data: Data(repeating: 0x51, count: 16)), width: 300, height: 400, blurhash: nil)], caption: nil),
            date: at(190), unreadSeq: 19, eventSequence: 119,
            redacted: true
        ),
    ]

    /// The second newest page, which starts above the first one's newest row and so opens the gap.
    static let newestPage: [ConversationMessage] = [
        ConversationMessage(
            id: MessageID(value: 20), senderID: selfID, content: .text("See https://example.com/fixture"),
            date: at(200), unreadSeq: 20, eventSequence: 120,
            lastEditedTs: at(205), repliedTo: MessageID(value: 3), linkPreview: linkPreview,
            clientMessageID: UUID(uuidString: "00000000-0000-0000-0000-0000000000C5")!,
            sealed: ConversationMessage.Sealed(scheme: 1, nonce: Data(repeating: 0x20, count: 24), ciphertext: Data(repeating: 0x21, count: 40))
        ),
        ConversationMessage(
            id: MessageID(value: 21), senderID: otherID,
            content: .media([
                MediaAttachment(
                    blobID: BlobID(data: Data(repeating: 0x41, count: 16)), width: 3024, height: 4032, blurhash: blurhash,
                    sealed: SealedBlob(senderID: otherID, plaintextSize: 4321),
                    renditions: [
                        MediaRendition(role: .display, blobID: BlobID(data: Data(repeating: 0x42, count: 16)), width: 1080, height: 1440),
                        MediaRendition(role: .thumbnail, blobID: BlobID(data: Data(repeating: 0x43, count: 16)), width: 120, height: 160),
                    ]
                ),
            ], caption: "A photo"),
            date: at(210), unreadSeq: 21, eventSequence: 121
        ),
        ConversationMessage(
            id: MessageID(value: 22), senderID: otherID,
            content: .encrypted(scheme: 1, nonce: Data(repeating: 0x22, count: 24), ciphertext: Data(repeating: 0x23, count: 40)),
            date: at(220), unreadSeq: 22, eventSequence: 122,
            decryptFailure: .authentication
        ),
        ConversationMessage(
            id: MessageID(value: 23), senderID: otherID,
            content: .deleted(ConversationMessage.Deletion(deletedBy: otherID, deletedAt: at(235))),
            date: at(230), unreadSeq: 23, eventSequence: 123
        ),
        ConversationMessage(
            id: MessageID(value: 24), senderID: otherID, content: .cash(twoDollars),
            cashAction: .tipped,
            cashPayments: [
                CashPayment(receiverID: selfID, nativeAmount: 1, quarks: 1_000_000),
                CashPayment(receiverID: thirdID, nativeAmount: 1, quarks: 1_000_000),
            ],
            cashReturn: CashReturn(hasOffer: false, returnOf: CashReturn.ReturnOf(messageID: MessageID(value: 4))),
            date: at(240), unreadSeq: 24, eventSequence: 124
        ),
    ]

    static let dmMessage = ConversationMessage(
        id: MessageID(value: 1), senderID: otherID, content: .text("Hi from the feed"),
        date: at(50), unreadSeq: 1, eventSequence: 1
    )

    static let dm = Conversation(
        id: dmID,
        members: [
            ConversationMember(userID: selfID, displayName: "Me"),
            ConversationMember(userID: otherID, displayName: "Ada", phoneE164: "+14155550101"),
        ],
        lastMessage: dmMessage,
        lastActivity: at(500),
        type: .contactDm
    )

    static let inviteGroup = Conversation(
        id: inviteGroupID,
        members: [],
        lastMessage: nil,
        lastActivity: at(300),
        type: .group,
        isHidden: true,
        title: "Invited group",
        rosterSummary: ConversationRosterSummary(memberCount: 12, version: 2),
        creator: thirdID,
        useE2Ee: true
    )

    static let ownMaterial = GroupKeyMaterial.own(
        envelope: ConversationKeyEnvelope(scheme: 1, nonce: Data(repeating: 0x81, count: 24), ciphertext: Data(repeating: 0x82, count: 48)),
        wrappedBy: otherID
    )

    static let inviteMaterial = GroupKeyMaterial.invite(
        InviteKeyBundle(
            inviteID: InviteID(data: Data(repeating: 0x83, count: 16)),
            keyEnvelope: InviteKeyEnvelope(
                scheme: 1, nonce: Data(repeating: 0x84, count: 24), ciphertext: Data(repeating: 0x85, count: 48),
                signature: Data(repeating: 0x86, count: 64)
            ),
            secretEnvelope: InviteSecretEnvelope(scheme: 1, nonce: Data(repeating: 0x87, count: 24), ciphertext: Data(repeating: 0x88, count: 48))
        ),
        wrappedBy: thirdID,
        wrappedByPublicKey: PublicKey.testMint(index: 0x89)
    )

    static let contactSyncState = Database.ContactSyncState(checksum: Data(repeating: 0x5A, count: 32))

    static let contactsSnapshot: [Database.LocalContact] = [
        Database.LocalContact(e164: "+14155550100", contactId: "alice"),
        Database.LocalContact(e164: "+14155550101", contactId: "bob"),
    ]

    // MARK: - Writing -

    /// Writes every fixture row through the store's own write methods.
    static func write(to database: Database) throws {
        // The conversation row must exist first: the page writes advance its catch-up cursor in place.
        try database.upsertConversation(group)
        try database.persistNewestPage(belowGap, cursor: 104, heldCursor: 0, conversationID: groupID)
        try database.persistNewestPage(newestPage, cursor: 124, heldCursor: 104, conversationID: groupID)
        try database.persistOlderPage(olderPage, conversationID: groupID)

        try database.upsertConversation(dm)
        try database.upsertConversation(inviteGroup)
        try database.updateCatchupCursor(9, for: inviteGroupID)

        try database.setGroupMembership(true, for: groupID)
        try database.setGroupMembership(true, for: inviteGroupID)

        try database.store(ownMaterial, for: groupID)
        try database.store(inviteMaterial, for: inviteGroupID)

        try database.updateContactSyncSnapshotAndState(snapshot: contactsSnapshot, state: contactSyncState)

        try writeCacheRows(to: database)
    }

    /// Writes one or more rows into every cache table.
    private static func writeCacheRows(to database: Database) throws {
        // A balance reads its mint's name through a join, so the mint row comes first.
        try database.insert(mints: [MintMetadata.makeLaunchpad(address: mintKey, createdAt: at(0))], date: at(0))
        try database.insertBalance(quarks: 1_000_000_000_000, mint: mintKey, costBasis: 1.5, date: at(0))

        let sendLimit = SendLimit(nextTransaction: .usd(250), maxPerTransaction: .usd(250), maxPerDay: .usd(1000))
        try database.insertLimits(Limits(sinceDate: at(0), fetchDate: at(0), sendLimits: [.usd: sendLimit]))

        let reserve = Ocp_Currency_V1_VerifiedLaunchpadCurrencyReserveState.makeTest(mint: mintKey, supplyFromBonding: 1_000)
        try database.writeReserves([StoredReserveRow(mint: mintKey.base58, reserveProto: try reserve.serializedData())])

        let verifiedRate = Ocp_Currency_V1_VerifiedCoreMintFiatExchangeRate.makeTest(currencyCode: CurrencyCode.usd.rawValue, rate: 1.0)
        try database.writeRates([StoredRateRow(currency: CurrencyCode.usd.rawValue, rateProto: try verifiedRate.serializedData())])
        try database.upsertRates([Rate(fx: 1, currency: .usd)])

        try database.insertProfile(Profile.verifiedFixture)
        try database.insertUserFlags(UserFlags.fixture())
        try database.upsertUserProfile(
            Profile(displayName: "Ada", phone: Optional<Phone>.none, email: nil, joinedAt: at(0), userID: otherID),
            userID: otherID
        )
        try database.replaceBlocklist([
            BlockedUserProfile(userID: thirdID, blockedAt: at(0), displayName: "Blocked", avatarBlurhash: blurhash),
        ])
        try database.replaceFlipcashContacts(
            [MatchedContact(e164: "+14155550101", dmChatID: dmID.data, joinDate: at(0))],
            matchedAt: at(0)
        )
        try database.upsertPaymentRequests([
            GroupPaymentRequest(
                id: paymentRequestID, creator: selfID, createdAt: at(0), status: .open, closedAt: nil, version: 1, chatID: groupID,
                split: GroupPaymentRequest.Split(
                    text: .plaintext(title: "Dinner", description: ""),
                    currency: "usd",
                    endsAt: at(86_400),
                    shares: [
                        GroupPaymentRequest.Share(userID: selfID, nativeAmount: 10, paidAt: at(10), settlement: .creator),
                        GroupPaymentRequest.Share(userID: otherID, nativeAmount: 10),
                    ]
                )
            ),
        ])

        let cashLinkActivity = Activity(
            id: PublicKey.testMint(index: 0xA1),
            state: .pending,
            kind: .cashLink,
            title: "Sent a cash link",
            exchangedFiat: ExchangedFiat.mockOne,
            date: at(0),
            metadata: .cashLink(Activity.CashLinkMetadata(vault: PublicKey.testMint(index: 0xA2), canCancel: true)),
            counterparty: .phone("+14155550101"),
            boostedReaction: Activity.BoostedReaction(conversationID: groupID, messageID: MessageID(value: 3), emoji: "👍"),
            requestedPayment: Activity.RequestedPayment(conversationID: groupID, paymentRequestID: paymentRequestID),
            returnedPayment: Activity.ReturnedPayment(conversationID: groupID, messageID: MessageID(value: 4))
        )
        let swapActivity = Activity(
            id: PublicKey.testMint(index: 0xB1),
            state: .completed,
            kind: .swapped,
            title: "Swapped",
            exchangedFiat: ExchangedFiat.mockOne,
            date: at(60),
            metadata: .swap(Activity.SwapMetadata(
                fromMint: PublicKey.usdf,
                fromQuarks: 1_000_000,
                fromFiat: FiatAmount.usd(1),
                toMint: mintKey,
                toQuarks: 10_000_000_000,
                toFiat: FiatAmount.usd(1),
                fee: FiatAmount.usd(1),
                state: .succeeded
            )),
            counterparty: .user(otherID)
        )
        try database.insertActivities(activities: [cashLinkActivity, swapActivity])
    }

    // MARK: - Expected reads -

    /// Rows per durable table in the checked-in file.
    static let durableRowCounts: [String: Int] = [
        "conversation": 3,
        "conversation_message": 15,
        "conversation_member": 5,
        "conversation_history_gap": 1,
        "group_membership": 2,
        "groupKeyEnvelope": 2,
        "contact_sync_state": 1,
        "local_contacts_snapshot": 2,
    ]

    /// `getConversationMessages` for the group: ascending by id, with ids 5–14 never fetched.
    static let expectedGroupMessages: [ConversationMessage] = belowGap + olderPage + newestPage

    /// The older page narrowed the gap from (4, 20) to (4, 15).
    static let expectedGap = HistoryGap(below: MessageID(value: 4), above: MessageID(value: 15))

    static let expectedCursors: [ConversationID: UInt64] = [groupID: 124, inviteGroupID: 9]

    static let expectedMemberships: Set<ConversationID> = [groupID, inviteGroupID]

    /// `getConversations`, newest activity first.
    ///
    /// The group's activity reads as its newest message's date, which is later than the feed's value, and
    /// its preview is that newest message.
    static let expectedConversations: [Conversation] = [
        dm,
        inviteGroup,
        Conversation(
            id: groupID,
            members: groupMembers,
            lastMessage: newestPage.last,
            lastActivity: at(240),
            type: .group,
            title: group.title,
            picture: group.picture,
            rosterSummary: group.rosterSummary,
            rules: group.rules,
            viewerState: group.viewerState,
            creator: group.creator,
            useE2Ee: true,
            isPrivate: true,
            coverPicture: group.coverPicture,
            pinSummary: group.pinSummary
        ),
    ]
}
