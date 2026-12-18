//
//  GroupEventsTests.swift
//  FlipcashTests
//

import Foundation
import Testing
import FlipcashCore
@testable import Flipcash

/// What the group chat and mute events send, written as literals.
@MainActor
@Suite("Group chat and mute events", .serialized)
struct GroupEventsTests {

    init() {
        Analytics.tokenSymbolResolver = nil
    }

    private static let jeffy = "54ggcQ23uen5b9QXMAns99MQNTKn7iyzq4wvCW6e8r25"
    private static let chatID = ConversationID(data: Data(repeating: 0x0A, count: 32))
    private static let userID = UserID(uuidString: "01234567-89AB-CDEF-0123-456789ABCDEF")!
    private static let requestID = PaymentRequestID(data: Data(repeating: 0x0B, count: 16))
    private static let groupSendID = PublicKey.testMint(index: 12)
    private static let fiveUSD = ExchangedFiat.compute(
        onChainAmount: TokenAmount(quarks: 5_000_000, mint: .usdf),
        rate: Rate(fx: 1, currency: .usd),
        supplyQuarks: nil
    )

    private static let jeffyGate = ConversationRules(listener: [
        .minimumBalance(MinimumBalanceRequirement(amount: .usd(10), mints: [.jeffy])),
    ])

    // MARK: - Group -

    @Test("Group: New Opened carries the row that was tapped", arguments: [
        (GroupType.private_, "Private"),
        (GroupType.community, "Community"),
    ])
    func newOpened(_ type: GroupType, _ expected: String) throws {
        let sent = Analytics.recordingSends { Analytics.groupNewOpened(type: type) }
        try expectEvent(sent, "Group: New Opened", ["Type": .text(expected)])
    }

    @Test("Group: Created carries the gate mint, picture, Chat ID and Chat on success")
    func createdSuccess() throws {
        let sent = Analytics.recordingSends {
            Analytics.groupCreated(error: nil, rules: Self.jeffyGate, hasPicture: true, chatID: Self.chatID, chat: .community)
        }
        try expectEvent(sent, "Group: Created", [
            "State": .text("Success"),
            "Gate Mint": .text(Self.jeffy),
            "Has Picture": .flag(true),
            "Chat ID": .text(Self.chatID.data.hexString()),
            "Chat": .text("Community"),
        ])
    }

    @Test("A failed Group: Created carries the proto result name and omits Chat ID")
    func createdFailure() throws {
        let sent = Analytics.recordingSends {
            Analytics.groupCreated(error: ErrorStartChat.rulesNotSatisfied, rules: nil, hasPicture: false, chatID: nil, chat: .privateGroup)
        }
        try expectEvent(sent, "Group: Created", [
            "State": .text("Failure"),
            "Error": .text("RulesNotSatisfied"),
            "Has Picture": .flag(false),
            "Chat": .text("Private Group"),
        ])
    }

    @Test("Group: Edited carries the field changed", arguments: [
        (GroupField.name, "Name"),
        (.picture, "Picture"),
    ])
    func edited(_ field: GroupField, _ expected: String) throws {
        let sent = Analytics.recordingSends { Analytics.groupEdited(field: field, error: ErrorEditChat.notFound) }
        try expectEvent(sent, "Group: Edited", [
            "Field": .text(expected),
            "State": .text("Failure"),
            "Error": .text("NotFound"),
        ])
    }

    @Test("Group: Invite Sheet Opened carries its source and member count", arguments: [
        (GroupInviteSheetSource.chat, "Chat"),
        (.profile, "Profile"),
    ])
    func inviteSheetOpened(_ source: GroupInviteSheetSource, _ expected: String) throws {
        let sent = Analytics.recordingSends { Analytics.groupInviteSheetOpened(source: source, memberCount: 1) }
        try expectEvent(sent, "Group: Invite Sheet Opened", [
            "Source": .text(expected),
            "Member Count": .number(1),
        ])
    }

    @Test("Group: Invite Shared carries its method and Chat ID", arguments: [
        (GroupInviteMethod.share, "Share"),
        (.theCopy, "Copy"),
        (.download, "Download"),
    ])
    func inviteShared(_ method: GroupInviteMethod, _ expected: String) throws {
        let sent = Analytics.recordingSends { Analytics.groupInviteShared(method: method, chatID: Self.chatID) }
        try expectEvent(sent, "Group: Invite Shared", [
            "Method": .text(expected),
            "Chat ID": .text(Self.chatID.data.hexString()),
        ])
    }

    @Test("Group: Invite Followed carries its source", arguments: [
        (GroupInviteSource.link, "Link"),
        (.qr, "QR"),
        (.chatCard, "Chat Card"),
    ])
    func inviteFollowed(_ source: GroupInviteSource, _ expected: String) throws {
        let sent = Analytics.recordingSends { Analytics.groupInviteFollowed(source: source) }
        try expectEvent(sent, "Group: Invite Followed", ["Source": .text(expected)])
    }

    @Test("Group: Gate Shown carries access, gate mint and member count", arguments: [
        (GroupAccess.eligible, "Eligible"),
        (.blocked, "Blocked"),
    ])
    func gateShown(_ access: GroupAccess, _ expected: String) throws {
        let sent = Analytics.recordingSends {
            Analytics.groupGateShown(access: access, gateMint: .jeffy, memberCount: 12)
        }
        try expectEvent(sent, "Group: Gate Shown", [
            "Access": .text(expected),
            "Gate Mint": .text(Self.jeffy),
            "Member Count": .number(12),
        ])
    }

    @Test("Group: Gate Funding Tapped carries its method", arguments: [
        (GroupGateFunding.buyToken, "Buy Token"),
        (.addCash, "Add Cash"),
    ])
    func gateFundingTapped(_ method: GroupGateFunding, _ expected: String) throws {
        let sent = Analytics.recordingSends { Analytics.groupGateFundingTapped(method: method, gateMint: nil) }
        try expectEvent(sent, "Group: Gate Funding Tapped", ["Method": .text(expected)])
    }

    @Test("A private Group: Joined through an invite carries Chat ID, Join Method, Source, Inviter ID and Gated false")
    func joined() throws {
        let joined = GroupInviteLanding.JoinResult.joined(Self.chatID)
        let sent = Analytics.recordingSends {
            Analytics.groupJoined(
                result: joined,
                memberCount: 3,
                chatID: Self.chatID,
                source: .link,
                inviterID: Self.userID
            )
        }
        try expectEvent(sent, "Group: Joined", [
            "State": .text("Success"),
            "Member Count": .number(3),
            "Gated": .flag(false),
            "Chat ID": .text(Self.chatID.data.hexString()),
            "Join Method": .text("Invite"),
            "Source": .text("Link"),
            "Inviter ID": .text(Self.userID.data.hexString()),
        ])
    }

    @Test("An approved Group: Joined carries Join Method Approved and Approved By")
    func joinedApproved() throws {
        let sent = Analytics.recordingSends {
            Analytics.groupJoined(
                state: .success,
                error: nil,
                memberCount: 6,
                gated: false,
                chatID: Self.chatID,
                joinMethod: .approved,
                source: nil,
                inviterID: nil,
                approvedBy: Self.userID
            )
        }
        try expectEvent(sent, "Group: Joined", [
            "State": .text("Success"),
            "Member Count": .number(6),
            "Gated": .flag(false),
            "Chat ID": .text(Self.chatID.data.hexString()),
            "Join Method": .text("Approved"),
            "Approved By": .text(Self.userID.data.hexString()),
        ])
    }

    @Test("A failed private Group: Joined names what the join came to", arguments: [
        (GroupInviteLanding.JoinResult.dead(.exhausted), "Dead"),
        (.dead(.expired), "Dead"),
        (.dead(.revoked), "Dead"),
        (.notFound, "NotFound"),
        (.groupGone, "GroupGone"),
        (.banned, "Banned"),
        (.refused, "Refused"),
        (.failed, "Failed"),
    ])
    func joinedFailure(_ result: GroupInviteLanding.JoinResult, _ expected: String) throws {
        let sent = Analytics.recordingSends {
            Analytics.groupJoined(result: result, memberCount: 4, chatID: Self.chatID, source: .qr)
        }
        try expectEvent(sent, "Group: Joined", [
            "State": .text("Failure"),
            "Error": .text(expected),
            "Member Count": .number(4),
            "Gated": .flag(false),
            "Chat ID": .text(Self.chatID.data.hexString()),
            "Join Method": .text("Invite"),
            "Source": .text("QR"),
        ])
    }

    @Test("Group: Join Requested carries Chat ID, State and Error")
    func joinRequested() throws {
        let ok = Analytics.recordingSends { Analytics.groupJoinRequested(chatID: Self.chatID, error: nil) }
        try expectEvent(ok, "Group: Join Requested", [
            "State": .text("Success"),
            "Chat ID": .text(Self.chatID.data.hexString()),
        ])

        let alreadyMember = Analytics.recordingSends {
            Analytics.groupJoinRequested(chatID: Self.chatID, error: ErrorEnterLobby.alreadyMember)
        }
        try expectEvent(alreadyMember, "Group: Join Requested", [
            "State": .text("Failure"),
            "Error": .text("AlreadyMember"),
            "Chat ID": .text(Self.chatID.data.hexString()),
        ])
    }

    @Test("Group: Invite Link Created carries Chat ID")
    func inviteLinkCreated() throws {
        let sent = Analytics.recordingSends {
            Analytics.groupInviteLinkCreated(error: nil, chatID: Self.chatID)
        }
        try expectEvent(sent, "Group: Invite Link Created", [
            "State": .text("Success"),
            "Chat ID": .text(Self.chatID.data.hexString()),
        ])
    }

    @Test("Group: Left carries member count")
    func left() throws {
        let sent = Analytics.recordingSends { Analytics.groupLeft(error: nil, memberCount: 5) }
        try expectEvent(sent, "Group: Left", [
            "State": .text("Success"),
            "Member Count": .number(5),
        ])
    }

    @Test("Group: Info Opened carries member count and membership")
    func infoOpened() throws {
        let sent = Analytics.recordingSends { Analytics.groupInfoOpened(memberCount: 7, isMember: false) }
        try expectEvent(sent, "Group: Info Opened", [
            "Member Count": .number(7),
            "Is Member": .flag(false),
        ])
    }

    // MARK: - Community Chat -

    @Test("Community Chat: Joined carries member count, Chat ID and the gate's mint")
    func communityChatJoined() throws {
        let rules: ConversationRules? = Self.jeffyGate
        let sent = Analytics.recordingSends {
            Analytics.communityChatJoined(error: nil, memberCount: 12, gateMint: rules.gateMint, chatID: Self.chatID)
        }
        try expectEvent(sent, "Community Chat: Joined", [
            "State": .text("Success"),
            "Member Count": .number(12),
            "Gate Mint": .text(Self.jeffy),
            "Chat ID": .text(Self.chatID.data.hexString()),
        ])
    }

    @Test("A failed Community Chat: Joined carries the proto result name and Chat ID")
    func communityChatJoinedFailure() throws {
        let rules: ConversationRules? = Self.jeffyGate
        let sent = Analytics.recordingSends {
            Analytics.communityChatJoined(error: ErrorJoinChat.rulesNotSatisfied, memberCount: 3, gateMint: rules.gateMint, chatID: Self.chatID)
        }
        try expectEvent(sent, "Community Chat: Joined", [
            "State": .text("Failure"),
            "Error": .text("RulesNotSatisfied"),
            "Member Count": .number(3),
            "Gate Mint": .text(Self.jeffy),
            "Chat ID": .text(Self.chatID.data.hexString()),
        ])
    }

    @Test("Community Chat: Joined for a chat with no rules leaves out Gate Mint")
    func communityChatJoinedUngated() throws {
        let rules: ConversationRules? = nil
        let sent = Analytics.recordingSends {
            Analytics.communityChatJoined(error: nil, memberCount: 2, gateMint: rules.gateMint, chatID: Self.chatID)
        }
        try expectEvent(sent, "Community Chat: Joined", [
            "State": .text("Success"),
            "Member Count": .number(2),
            "Chat ID": .text(Self.chatID.data.hexString()),
        ])
    }

    // MARK: - Group & DM money events -

    @Test("Payment Request: Created carries Request ID, Chat ID, Chat, and amount only when fixed total", arguments: [
        (ChatKind.dm, "DM"),
        (.privateGroup, "Private Group"),
        (.community, "Community"),
    ])
    func paymentRequestCreated(_ chat: ChatKind, _ expectedChat: String) throws {
        let isDM = chat == .dm
        let sent = Analytics.recordingSends {
            Analytics.paymentRequestCreated(
                payerCount: isDM ? 1 : 0,
                amount: isDM ? .usd(10) : nil,
                error: nil,
                requestID: Self.requestID,
                chatID: Self.chatID,
                chat: chat
            )
        }
        var expected: [String: Value] = [
            "Payer Count": .number(isDM ? 1 : 0),
            "State": .text("Success"),
            "Request ID": .text(Self.requestID.data.hexString()),
            "Chat ID": .text(Self.chatID.data.hexString()),
            "Chat": .text(expectedChat),
        ]
        if isDM {
            expected["Fiat"] = .number(10)
            expected["Currency"] = .text("usd")
            expected["USDC"] = .number(10)
            expected["Quarks"] = .number(10_000_000)
        }
        try expectEvent(sent, "Payment Request: Created", expected)
    }

    @Test("Payment Request: Paid carries Request ID, Requester ID, Chat ID, Chat and amount")
    func paymentRequestPaid() throws {
        let sent = Analytics.recordingSends {
            Analytics.paymentRequestPaid(
                requestID: Self.requestID,
                requesterID: Self.userID,
                chatID: Self.chatID,
                chat: .privateGroup,
                exchangedFiat: Self.fiveUSD,
                error: nil
            )
        }
        try expectEvent(sent, "Payment Request: Paid", [
            "Request ID": .text(Self.requestID.data.hexString()),
            "Requester ID": .text(Self.userID.data.hexString()),
            "Chat ID": .text(Self.chatID.data.hexString()),
            "Chat": .text("Private Group"),
            "State": .text("Success"),
            "Fiat": .number(5),
            "Currency": .text("usd"),
            "USDC": .number(5),
            "Quarks": .number(5_000_000),
            "Exchange Rate": .number(1),
            "Mint": .text(PublicKey.usdf.base58),
        ])
    }

    @Test("Group Send: Sent and Recipient Paid carry Group Send ID, Chat ID and amounts")
    func groupSendEvents() throws {
        let sent = Analytics.recordingSends {
            Analytics.groupSendSent(
                recipientCount: 2,
                groupSendID: Self.groupSendID,
                chatID: Self.chatID,
                chat: .privateGroup,
                exchangedFiat: Self.fiveUSD,
                error: nil
            )
        }
        try expectEvent(sent, "Group Send: Sent", [
            "Recipient Count": .number(2),
            "Group Send ID": .text(Self.groupSendID.data.hexString()),
            "Chat ID": .text(Self.chatID.data.hexString()),
            "Chat": .text("Private Group"),
            "State": .text("Success"),
            "Fiat": .number(5),
            "Currency": .text("usd"),
            "USDC": .number(5),
            "Quarks": .number(5_000_000),
            "Exchange Rate": .number(1),
            "Mint": .text(PublicKey.usdf.base58),
        ])

        let paid = Analytics.recordingSends {
            Analytics.groupSendRecipientPaid(
                recipientID: Self.userID,
                groupSendID: Self.groupSendID,
                chatID: Self.chatID,
                exchangedFiat: Self.fiveUSD
            )
        }
        try expectEvent(paid, "Group Send: Recipient Paid", [
            "Recipient ID": .text(Self.userID.data.hexString()),
            "Group Send ID": .text(Self.groupSendID.data.hexString()),
            "Chat ID": .text(Self.chatID.data.hexString()),
            "Fiat": .number(5),
            "Currency": .text("usd"),
            "USDC": .number(5),
            "Quarks": .number(5_000_000),
            "Exchange Rate": .number(1),
            "Mint": .text(PublicKey.usdf.base58),
        ])
    }

    @Test("DM Send: Sent carries Recipient ID, Chat ID, Send Back and Already Returned")
    func dmSendSent() throws {
        let direct = Analytics.recordingSends {
            Analytics.dmSendSent(
                recipientID: Self.userID,
                chatID: Self.chatID,
                sendBack: false,
                exchangedFiat: Self.fiveUSD,
                error: nil
            )
        }
        try expectEvent(direct, "DM Send: Sent", [
            "Recipient ID": .text(Self.userID.data.hexString()),
            "Chat ID": .text(Self.chatID.data.hexString()),
            "Send Back": .flag(false),
            "State": .text("Success"),
            "Fiat": .number(5),
            "Currency": .text("usd"),
            "USDC": .number(5),
            "Quarks": .number(5_000_000),
            "Exchange Rate": .number(1),
            "Mint": .text(PublicKey.usdf.base58),
        ])

        let returned = Analytics.recordingSends {
            Analytics.dmSendSent(
                recipientID: Self.userID,
                chatID: Self.chatID,
                sendBack: true,
                exchangedFiat: Self.fiveUSD,
                error: nil,
                alreadyReturned: true
            )
        }
        try expectEvent(returned, "DM Send: Sent", [
            "Recipient ID": .text(Self.userID.data.hexString()),
            "Chat ID": .text(Self.chatID.data.hexString()),
            "Send Back": .flag(true),
            "State": .text("Failure"),
            "Error": .text("Already Returned"),
            "Fiat": .number(5),
            "Currency": .text("usd"),
            "USDC": .number(5),
            "Quarks": .number(5_000_000),
            "Exchange Rate": .number(1),
            "Mint": .text(PublicKey.usdf.base58),
        ])
    }

    // MARK: - Mute -

    @Test("Chat Muted carries its duration", arguments: [
        (MuteDuration.oneHour, "1 Hour"),
        (.eightHours, "8 Hours"),
        (.oneWeek, "1 Week"),
        (.always, "Always"),
    ])
    func muted(_ duration: MuteDuration, _ expected: String) throws {
        let sent = Analytics.recordingSends { Analytics.chatMuted(chatType: .group, duration: duration, error: nil) }
        try expectEvent(sent, "Chat Muted", [
            "Chat Type": .text("Group"),
            "Duration": .text(expected),
            "State": .text("Success"),
        ])
    }

    @Test("A failed Chat Unmuted carries the proto result name")
    func unmutedFailure() throws {
        let sent = Analytics.recordingSends { Analytics.chatUnmuted(chatType: .tipDm, error: ErrorUnmuteChat.denied) }
        try expectEvent(sent, "Chat Unmuted", [
            "Chat Type": .text("Tip"),
            "State": .text("Failure"),
            "Error": .text("Denied"),
        ])
    }

    // MARK: - Error and gate mint -

    @Test("A chat error reports its proto result name", arguments: [
        (ErrorStartChat.denied as Error, "Denied"),
        (ErrorStartChat.pictureBlobNotAccepted, "PictureBlobNotAccepted"),
        (ErrorStartChat.invalidRules, "InvalidRules"),
        (ErrorEditChat.pictureBlobNotAccepted, "PictureBlobNotAccepted"),
        (ErrorEditChat.coverPictureBlobNotAccepted, "CoverPictureBlobNotAccepted"),
        (ErrorJoinChat.notFound, "NotFound"),
        (ErrorLeaveChat.denied, "Denied"),
        (ErrorMuteChat.notFound, "NotFound"),
        (ErrorEnterLobby.denied, "Denied"),
        (ErrorEnterLobby.notFound, "NotFound"),
        (ErrorEnterLobby.alreadyMember, "AlreadyMember"),
        (ErrorEnterLobby.lobbyFull, "LobbyFull"),
        (ErrorEnterLobby.tooManyLobbies, "TooManyLobbies"),
        (ErrorEnterLobby.banned, "Banned"),
    ])
    func chatResult(_ error: Error, _ expected: String) {
        #expect(Analytics.chatResult(error) == expected)
    }

    @Test("A failure the server didn't answer with a result reports Network", arguments: [
        ErrorJoinChat.transportFailure as Error,
        ErrorEnterLobby.transportFailure,
        ErrorLeaveChat.cancelled,
        ErrorStartChat.rejected,
        ErrorEditChat.unknown,
        URLError(.notConnectedToInternet),
    ])
    func chatResultNetwork(_ error: Error) {
        #expect(Analytics.chatResult(error) == "Network")
    }

    @Test("The gate mint is the one mint the listener rule names")
    func gateMint() {
        let rules: ConversationRules? = Self.jeffyGate
        #expect(rules.gateMint == .jeffy)
    }

    @Test("An any-currency, staff-only or ungated group has no gate mint")
    func noGateMint() {
        let anyCurrency: ConversationRules? = ConversationRules(listener: [
            .minimumBalance(MinimumBalanceRequirement(amount: .usd(10))),
        ])
        let staff: ConversationRules? = ConversationRules(listener: [.staff])
        #expect(anyCurrency.gateMint == nil)
        #expect(staff.gateMint == nil)
        #expect((nil as ConversationRules?).gateMint == nil)
    }

    @Test("Group: Card Shown carries the member count")
    func cardShown() throws {
        let sent = Analytics.recordingSends { Analytics.groupCardShown(memberCount: 7) }
        try expectEvent(sent, "Group: Card Shown", ["Member Count": .number(7)])
    }

    // MARK: - Helpers -

    /// A property value as Mixpanel receives it.
    enum Value {
        case text(String)
        case number(Double)
        case flag(Bool)
    }

    /// Checks the single event sent: its name, its exact key set, and every value.
    private func expectEvent(
        _ sent: [SentEvent],
        _ name: String,
        _ properties: [String: Value],
        sourceLocation: SourceLocation = #_sourceLocation
    ) throws {
        let event = try sent.single
        #expect(event.name == name, sourceLocation: sourceLocation)
        #expect(event.properties.keys.sorted() == properties.keys.sorted(), sourceLocation: sourceLocation)
        for (key, value) in properties {
            switch value {
            case .text(let text):
                #expect(event.properties[key] as? String == text, "\(key)", sourceLocation: sourceLocation)
            case .number(let number):
                #expect(event.properties[key] as? Double == number, "\(key)", sourceLocation: sourceLocation)
            case .flag(let flag):
                #expect(event.properties[key] as? Bool == flag, "\(key)", sourceLocation: sourceLocation)
            }
        }
    }
}

// Kotlin/Native enum entries are immutable singletons, so they are safe to pass as test arguments.
extension GroupField: @retroactive @unchecked Sendable {}
extension GroupInviteSheetSource: @retroactive @unchecked Sendable {}
extension GroupInviteMethod: @retroactive @unchecked Sendable {}
extension GroupAccess: @retroactive @unchecked Sendable {}
extension GroupGateFunding: @retroactive @unchecked Sendable {}
extension MuteDuration: @retroactive @unchecked Sendable {}
extension GroupType: @retroactive @unchecked Sendable {}
extension ChatKind: @retroactive @unchecked Sendable {}
extension JoinMethod: @retroactive @unchecked Sendable {}
