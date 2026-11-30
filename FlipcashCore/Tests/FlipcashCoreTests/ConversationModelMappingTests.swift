//
//  ConversationModelMappingTests.swift
//  FlipcashCoreTests
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Testing
import Foundation
import FlipcashAPI
@testable import FlipcashCore

@Suite("Conversation model proto mapping")
struct ConversationModelMappingTests {

    @Test("Text message maps id, sender, content, timestamp, and unread sequence")
    func textMessageParses() throws {
        let senderUUID = UUID()
        let proto = Flipcash_Messaging_V1_Message.with {
            $0.messageID = .with { $0.value = 7 }
            $0.senderID = .with { $0.value = senderUUID.data }
            $0.content = [.with { $0.text = .with { $0.text = "hello" } }]
            $0.ts = .init(date: Date(timeIntervalSince1970: 1_700_000_000))
            $0.unreadSeq = 3
        }

        let message = try #require(ConversationMessage(proto))
        #expect(message.id == MessageID(value: 7))
        #expect(message.senderID == senderUUID)
        #expect(message.content == .text("hello"))
        #expect(message.date == Date(timeIntervalSince1970: 1_700_000_000))
        #expect(message.unreadSeq == 3)
    }

    @Test("A message with no client_message_id maps to a nil senderClientMessageID")
    func messageWithoutClientMessageID() throws {
        let proto = Flipcash_Messaging_V1_Message.with {
            $0.messageID = .with { $0.value = 7 }
            $0.content = [.with { $0.text = .with { $0.text = "hello" } }]
        }

        let message = try #require(ConversationMessage(proto))
        #expect(message.senderClientMessageID == nil)
    }

    @Test("A message's client_message_id maps to senderClientMessageID and leaves the local clientMessageID and stableID alone")
    func messageWithClientMessageID() throws {
        let sent = UUID()
        let proto = Flipcash_Messaging_V1_Message.with {
            $0.messageID = .with { $0.value = 7 }
            $0.senderID = .with { $0.value = UUID().data }
            $0.content = [.with { $0.text = .with { $0.text = "hello" } }]
            $0.clientMessageID = .with { $0.value = sent.data }
        }

        let message = try #require(ConversationMessage(proto))
        #expect(message.senderClientMessageID == sent)
        #expect(message.clientMessageID == nil)
        #expect(message.stableID == "7")
    }

    @Test("System content maps to .system with its fallback text and no sender")
    func systemMessageParses() throws {
        let proto = Flipcash_Messaging_V1_Message.with {
            $0.messageID = .with { $0.value = 9 }
            $0.content = [.with { $0.system = .with { $0.fallbackText = "Alex joined the group" } }]
        }

        let message = try #require(ConversationMessage(proto))
        #expect(message.content == .system(fallbackText: "Alex joined the group", event: nil))
        #expect(message.senderID == nil)
        #expect(message.isBlankSystem == false)
    }

    private func systemMessage(_ build: @escaping @Sendable (inout Flipcash_Messaging_V1_SystemContent) -> Void) throws -> ConversationMessage {
        let proto = Flipcash_Messaging_V1_Message.with {
            $0.messageID = .with { $0.value = 9 }
            $0.content = [.with { $0.system = .with { build(&$0); $0.fallbackText = "fallback" } }]
        }
        return try #require(ConversationMessage(proto))
    }

    @Test("A direct join maps to a userJoined event with no admitter")
    func directJoin() throws {
        let joiner = UUID()
        let message = try systemMessage {
            $0.userJoined = .with { $0.userID = .with { $0.value = joiner.data }; $0.direct = .init() }
        }
        #expect(message.content == .system(fallbackText: "fallback", event: .userJoined(userID: joiner, admittedBy: nil)))
    }

    @Test("An admitted join maps to a userJoined event carrying the admitter")
    func admittedJoin() throws {
        let joiner = UUID()
        let admitter = UUID()
        let message = try systemMessage {
            $0.userJoined = .with {
                $0.userID = .with { $0.value = joiner.data }
                $0.admitted = .with { $0.admittedBy = .with { $0.value = admitter.data } }
            }
        }
        #expect(message.content == .system(fallbackText: "fallback", event: .userJoined(userID: joiner, admittedBy: admitter)))
    }

    @Test("An invited join maps to a userJoinedViaInvite event carrying the inviter")
    func invitedJoin() throws {
        let joiner = UUID()
        let inviter = UUID()
        let message = try systemMessage {
            $0.userJoined = .with {
                $0.userID = .with { $0.value = joiner.data }
                $0.invited = .with { $0.invitedBy = .with { $0.value = inviter.data } }
            }
        }
        #expect(message.content == .system(fallbackText: "fallback", event: .userJoinedViaInvite(userID: joiner, invitedBy: inviter)))
    }

    @Test("An invited join without a parseable invited_by reads as a plain join")
    func invitedWithoutInviter() throws {
        let joiner = UUID()
        let message = try systemMessage {
            $0.userJoined = .with {
                $0.userID = .with { $0.value = joiner.data }
                $0.invited = .init()
            }
        }
        #expect(message.content == .system(fallbackText: "fallback", event: .userJoined(userID: joiner, admittedBy: nil)))
    }

    @Test("A join with no method is a direct join")
    func joinWithoutMethod() throws {
        let joiner = UUID()
        let message = try systemMessage {
            $0.userJoined = .with { $0.userID = .with { $0.value = joiner.data } }
        }
        #expect(message.content == .system(fallbackText: "fallback", event: .userJoined(userID: joiner, admittedBy: nil)))
    }

    @Test("An admitted join without admitted_by is a direct join")
    func admittedWithoutAdmitter() throws {
        let joiner = UUID()
        let message = try systemMessage {
            $0.userJoined = .with {
                $0.userID = .with { $0.value = joiner.data }
                $0.admitted = .init()
            }
        }
        #expect(message.content == .system(fallbackText: "fallback", event: .userJoined(userID: joiner, admittedBy: nil)))
    }

    @Test("An unset type carries no event")
    func unsetType() throws {
        let message = try systemMessage { _ in }
        #expect(message.content == .system(fallbackText: "fallback", event: nil))
    }

    @Test("A join with a missing or invalid user_id carries no event")
    func joinWithoutUserID() throws {
        let missing = try systemMessage { $0.userJoined = .with { $0.direct = .init() } }
        #expect(missing.content == .system(fallbackText: "fallback", event: nil))
        let invalid = try systemMessage {
            $0.userJoined = .with { $0.userID = .with { $0.value = Data([1, 2, 3]) } }
        }
        #expect(invalid.content == .system(fallbackText: "fallback", event: nil))
    }

    @Test("A notice names its users once, in reading order, without the viewer")
    func noticeUserIDs() {
        let me = UUID(), a = UUID(), b = UUID()
        func ids(_ content: ConversationMessage.Content) -> [UUID] {
            ConversationMessage(id: MessageID(value: 1), senderID: nil, content: content, date: .now, unreadSeq: 1)
                .systemNoticeUserIDs(excluding: me)
        }
        #expect(ids(.system(fallbackText: "x", event: .userJoined(userID: b, admittedBy: a))) == [a, b])
        #expect(ids(.system(fallbackText: "x", event: .userJoined(userID: a, admittedBy: a))) == [a])
        #expect(ids(.system(fallbackText: "x", event: .userJoined(userID: me, admittedBy: a))) == [a])
        #expect(ids(.system(fallbackText: "x", event: nil)).isEmpty)
        #expect(ids(.text("hi")).isEmpty)
    }

    @Test("Blank system text maps to an empty .system rather than dropping the message", arguments: ["", "   ", "\n\t", "\u{85}", "\u{A0}"])
    func blankSystemMessageIsKeptEmpty(text: String) throws {
        let proto = Flipcash_Messaging_V1_Message.with {
            $0.messageID = .with { $0.value = 9 }
            $0.content = [.with { $0.system = .with { $0.fallbackText = text } }]
        }

        let message = try #require(ConversationMessage(proto))
        #expect(message.content == .system(fallbackText: "", event: nil))
        #expect(message.isBlankSystem)
    }

    @Test("A control character is not whitespace, so that system text is kept as-is")
    func controlCharacterSystemTextIsKept() throws {
        let proto = Flipcash_Messaging_V1_Message.with {
            $0.messageID = .with { $0.value = 9 }
            $0.content = [.with { $0.system = .with { $0.fallbackText = "\u{1F}" } }]
        }

        let message = try #require(ConversationMessage(proto))
        #expect(message.content == .system(fallbackText: "\u{1F}", event: nil))
    }

    @Test("Non-blank system text is not trimmed")
    func systemTextIsNotTrimmed() throws {
        let proto = Flipcash_Messaging_V1_Message.with {
            $0.messageID = .with { $0.value = 9 }
            $0.content = [.with { $0.system = .with { $0.fallbackText = "  Alex joined \n" } }]
        }

        #expect(try #require(ConversationMessage(proto)).content == .system(fallbackText: "  Alex joined \n", event: nil))
    }

    @Test("A system message never buzzes; someone else's text does, your own does not")
    func receiveBuzz() {
        let me = UserID()
        let them = UUID()
        func message(_ content: ConversationMessage.Content, from sender: UUID?) -> ConversationMessage {
            ConversationMessage(id: MessageID(value: 1), senderID: sender, content: content, date: .now, unreadSeq: 1)
        }
        #expect(message(.system(fallbackText: "Alex joined the group", event: nil), from: nil).buzzesOnReceive(selfUserID: me) == false)
        #expect(message(.system(fallbackText: "Alex joined the group", event: nil), from: them).buzzesOnReceive(selfUserID: me) == false)
        #expect(message(.text("hi"), from: them).buzzesOnReceive(selfUserID: me))
        #expect(message(.text("hi"), from: me).buzzesOnReceive(selfUserID: me) == false)
    }

    @Test("System content cannot be re-encoded for sending")
    func systemContentHasNoProto() {
        #expect(throws: ConversationMessageContentEncodingError.self) {
            try ConversationMessage.Content.system(fallbackText: "x", event: nil).asProto()
        }
    }

    @Test("Cash message maps the payment amount")
    func cashMessageParses() throws {
        let mintBytes = Data(repeating: 0x02, count: 32)
        let proto = Flipcash_Messaging_V1_Message.with {
            $0.messageID = .with { $0.value = 11 }
            $0.content = [.with {
                $0.cash = .with {
                    $0.intentID = .with { $0.value = Data(repeating: 0x03, count: 32) }
                    $0.totalAmount = .with {
                        $0.currency = "usd"
                        $0.nativeAmount = 5.0
                        $0.quarks = 5_000_000
                        $0.mint = .with { $0.value = mintBytes }
                    }
                }
            }]
        }

        let message = try #require(ConversationMessage(proto))
        guard case .cash(let amount) = message.content else {
            Issue.record("Expected cash content")
            return
        }
        #expect(amount.nativeAmount.value == 5.0)
        #expect(amount.nativeAmount.currency == .usd)
        #expect(amount.onChainAmount.quarks == 5_000_000)
        #expect(amount.mint == (try PublicKey(mintBytes)))
        // A cash message with no explicit action defaults to `.sent`.
        #expect(message.cashAction == .sent)
    }

    @Test("Cash message maps a multi-receiver split and its payment request")
    func cashMessageMapsMultiReceiverAndPaymentRequest() throws {
        let proto = Flipcash_Messaging_V1_Message.with {
            $0.messageID = .with { $0.value = 14 }
            $0.content = [.with {
                $0.cash = .with {
                    $0.totalAmount = .with {
                        $0.currency = "usd"
                        $0.nativeAmount = 9.0
                        $0.quarks = 9_000_000
                        $0.mint = .with { $0.value = Data(repeating: 0x02, count: 32) }
                    }
                    $0.multiReceiver = .with {
                        $0.items = (1...3).map { i in
                            .with {
                                $0.receiver = .with { $0.value = Data(repeating: UInt8(i), count: 16) }
                                $0.nativeAmount = 3.0
                                $0.quarks = 3_000_000
                            }
                        }
                    }
                    $0.paymentRequestID = .with { $0.value = Data(repeating: 0x07, count: 32) }
                }
            }]
        }

        let message = try #require(ConversationMessage(proto))
        #expect(message.cashPayments.count == 3)
        #expect(message.cashPayments.map(\.quarks) == [3_000_000, 3_000_000, 3_000_000])
        #expect(message.cashReceiverID == nil)
        #expect(message.paymentRequestID?.data == Data(repeating: 0x07, count: 32))
    }

    @Test("Cash message maps its single receiver and its return offer and returned message")
    func cashMessageMapsReturn() throws {
        let receiver = Data(repeating: 0x05, count: 16)
        let proto = Flipcash_Messaging_V1_Message.with {
            $0.messageID = .with { $0.value = 15 }
            $0.content = [.with {
                $0.cash = .with {
                    $0.totalAmount = .with {
                        $0.currency = "usd"
                        $0.nativeAmount = 1.0
                        $0.quarks = 1_000_000
                        $0.mint = .with { $0.value = Data(repeating: 0x02, count: 32) }
                    }
                    $0.singleReceiver = .with { $0.value = receiver }
                    $0.paymentReturn = .with {
                        $0.offer = .init()
                        $0.returnOf = .with { $0.messageID = .with { $0.value = 9 } }
                    }
                }
            }]
        }

        let message = try #require(ConversationMessage(proto))
        #expect(message.cashReceiverID == (try UUID(data: receiver)))
        #expect(message.cashReturn == CashReturn(hasOffer: true, returnOf: .init(messageID: MessageID(value: 9))))
    }

    @Test("Viewer state maps silence and moderation permissions")
    func viewerStateMapsModeration() {
        let proto = Flipcash_Chat_V1_ViewerState.with {
            $0.restrictions = .with { $0.silence = .with { $0.forever = .init() } }
            $0.permissions = .with { $0.moderation = .with { $0.canSilence = true; $0.canBan = true } }
        }
        let rules = ConversationViewerState(proto)
        #expect(rules.isSilenced())
        #expect(rules.canSilence)
        #expect(rules.canBan)
        #expect(!ConversationViewerState(.init()).isSilenced())
    }

    @Test("Cash message maps the tipped action")
    func cashMessageMapsTippedAction() throws {
        let proto = Flipcash_Messaging_V1_Message.with {
            $0.messageID = .with { $0.value = 13 }
            $0.content = [.with {
                $0.cash = .with {
                    $0.verb = .tipped
                    $0.totalAmount = .with {
                        $0.currency = "usd"
                        $0.nativeAmount = 2.0
                        $0.quarks = 2_000_000
                        $0.mint = .with { $0.value = Data(repeating: 0x02, count: 32) }
                    }
                }
            }]
        }

        let message = try #require(ConversationMessage(proto))
        #expect(message.cashAction == .tipped)
    }

    @Test("Cash message with a malformed amount returns nil")
    func cashMessageMalformedAmountReturnsNil() {
        let proto = Flipcash_Messaging_V1_Message.with {
            $0.messageID = .with { $0.value = 12 }
            // Missing mint bytes — ExchangedFiat(proto:) must reject it.
            $0.content = [.with {
                $0.cash = .with {
                    $0.totalAmount = .with {
                        $0.currency = "usd"
                        $0.nativeAmount = 5.0
                        $0.quarks = 5_000_000
                    }
                }
            }]
        }
        #expect(ConversationMessage(proto) == nil)
    }

    @Test("Message with no content returns nil")
    func nonTextReturnsNil() {
        let proto = Flipcash_Messaging_V1_Message.with {
            $0.messageID = .with { $0.value = 1 }
        }
        #expect(ConversationMessage(proto) == nil)
    }

    @Test("DM metadata maps conversation id, last message, and last activity")
    func dmMetadataMaps() {
        let conversationBytes = Data(repeating: 0xAB, count: 32)
        let proto = Flipcash_Chat_V1_Metadata.with {
            $0.chatID = .with { $0.value = conversationBytes }
            $0.type = .contactDm
            $0.lastActivity = .init(date: Date(timeIntervalSince1970: 1_700_000_500))
            $0.lastMessage = .with {
                $0.messageID = .with { $0.value = 9 }
                $0.content = [.with { $0.text = .with { $0.text = "last" } }]
            }
        }

        let conversation = Conversation(proto)
        #expect(conversation.id == ConversationID(data: conversationBytes))
        #expect(conversation.lastMessage?.content == .text("last"))
        #expect(conversation.lastActivity == Date(timeIntervalSince1970: 1_700_000_500))
        #expect(conversation.type == .contactDm)
    }

    @Test("Metadata maps the tip-DM chat type")
    func dmMetadataMapsTipDmType() {
        let proto = Flipcash_Chat_V1_Metadata.with {
            $0.chatID = .with { $0.value = Data(repeating: 0xAB, count: 32) }
            $0.type = .dm
        }

        #expect(Conversation(proto).type == .tipDm)
    }

    @Test("Metadata with an unknown chat type maps to contact DM")
    func dmMetadataUnknownTypeDefaultsToContactDm() {
        let proto = Flipcash_Chat_V1_Metadata.with {
            $0.chatID = .with { $0.value = Data(repeating: 0xAB, count: 32) }
            $0.type = .unknown
        }

        #expect(Conversation(proto).type == .contactDm)
    }

    @Test("Metadata maps the group's creator and use_e2ee")
    func dmMetadataMapsCreatorAndUseE2Ee() {
        let creatorUUID = UUID()
        let proto = Flipcash_Chat_V1_Metadata.with {
            $0.chatID = .with { $0.value = Data(repeating: 0xAB, count: 32) }
            $0.type = .group
            $0.creator = .with { $0.value = creatorUUID.data }
            $0.useE2Ee = true
        }

        let conversation = Conversation(proto)
        #expect(conversation.creator == creatorUUID)
        #expect(conversation.useE2Ee)
    }

    @Test("Metadata without a creator or use_e2ee maps to nil/false")
    func dmMetadataWithoutCreatorOrUseE2Ee() {
        let proto = Flipcash_Chat_V1_Metadata.with {
            $0.chatID = .with { $0.value = Data(repeating: 0xAB, count: 32) }
            $0.type = .contactDm
        }

        let conversation = Conversation(proto)
        #expect(conversation.creator == nil)
        #expect(conversation.useE2Ee == false)
    }

    @Test("Metadata maps the group chat type and title")
    func dmMetadataMapsGroupTypeAndTitle() {
        let proto = Flipcash_Chat_V1_Metadata.with {
            $0.chatID = .with { $0.value = Data(repeating: 0xAB, count: 16) }
            $0.type = .group
            $0.title = "Team Flipcash"
        }

        let conversation = Conversation(proto)
        #expect(conversation.type == .group)
        #expect(conversation.title == "Team Flipcash")
    }

    @Test("An empty title normalizes to nil (DMs never carry one)")
    func dmMetadataEmptyTitleNormalizesToNil() {
        let proto = Flipcash_Chat_V1_Metadata.with {
            $0.chatID = .with { $0.value = Data(repeating: 0xAB, count: 32) }
            $0.type = .contactDm
        }

        #expect(Conversation(proto).title == nil)
    }

    @Test("Metadata maps roster summary, group picture, and rules")
    func dmMetadataMapsRosterSummaryPictureAndRules() {
        let proto = Flipcash_Chat_V1_Metadata.with {
            $0.chatID = .with { $0.value = Data(repeating: 0xAB, count: 32) }
            $0.type = .group
            $0.rosterSummary = .with {
                $0.memberCount = 12
                $0.version = 3
            }
            $0.profilePicture = .with {
                $0.renditions = [.with {
                    $0.role = .original
                    $0.blobID = .with { $0.value = Data(repeating: 0x01, count: 16) }
                }]
            }
            $0.rules = .with {
                $0.listener = [.with { $0.staff = .init() }]
                $0.speaker = [.with {
                    $0.minimumBalance = .with {
                        $0.amount = .with {
                            $0.currency = "usd"
                            $0.nativeAmount = 5.0
                        }
                    }
                }]
            }
        }

        let conversation = Conversation(proto)
        #expect(conversation.rosterSummary == ConversationRosterSummary(memberCount: 12, version: 3))
        #expect(conversation.picture != nil)
        #expect(conversation.coverPicture == nil)
        #expect(conversation.rules?.listener == [.staff])
        #expect(conversation.rules?.speaker == [.minimumBalance(MinimumBalanceRequirement(amount: .usd(5.0)))])
    }

    @Test("Metadata cover_picture maps to coverPicture, apart from the profile picture")
    func coverPictureMaps() {
        let proto = Flipcash_Chat_V1_Metadata.with {
            $0.chatID = .with { $0.value = Data(repeating: 0xAB, count: 32) }
            $0.type = .group
            $0.coverPicture = .with {
                $0.renditions = [.with {
                    $0.role = .original
                    $0.blobID = .with { $0.value = Data(repeating: 0x07, count: 16) }
                }]
            }
        }

        let conversation = Conversation(proto)
        #expect(conversation.coverPicture?.blobID == BlobID(data: Data(repeating: 0x07, count: 16)))
        #expect(conversation.picture == nil)
    }

    @Test("Metadata without roster summary or rules maps to defaults")
    func dmMetadataWithoutRosterSummaryOrRulesMapsToDefaults() {
        let proto = Flipcash_Chat_V1_Metadata.with {
            $0.chatID = .with { $0.value = Data(repeating: 0xAB, count: 32) }
            $0.type = .contactDm
        }

        let conversation = Conversation(proto)
        #expect(conversation.rosterSummary == ConversationRosterSummary(memberCount: 0, version: 0))
        #expect(conversation.picture == nil)
        #expect(conversation.rules == nil)
    }

    @Test("A rules requirement in an unrecognized currency is dropped")
    func dmMetadataRulesWithUnrecognizedCurrencyIsDropped() {
        let proto = Flipcash_Chat_V1_Metadata.with {
            $0.chatID = .with { $0.value = Data(repeating: 0xAB, count: 32) }
            $0.type = .group
            $0.rules = .with {
                $0.listener = [.with {
                    $0.minimumBalance = .with {
                        $0.amount = .with { $0.currency = "zzz" }
                    }
                }]
            }
        }

        #expect(Conversation(proto).rules?.listener == [])
    }

    @Test("ConversationType round-trips through its proto value")
    func conversationTypeRoundTripsThroughProto() {
        for type in [ConversationType.contactDm, .tipDm, .group] {
            #expect(ConversationType(type.proto) == type)
        }
    }

    @Test("Member maps the profile picture's rendition blob ids")
    func memberMapsProfilePicture() {
        let originalBlob = Data(repeating: 0x0A, count: 16)
        let thumbnailBlob = Data(repeating: 0x0B, count: 16)
        let proto = Flipcash_Chat_V1_Member.with {
            $0.userID = .with { $0.value = UUID().data }
            $0.userProfile = .with {
                $0.profilePicture = .with {
                    $0.renditions = [
                        .with {
                            $0.role = .original
                            $0.blobID = .with { $0.value = originalBlob }
                        },
                        .with {
                            $0.role = .thumbnail
                            $0.blobID = .with { $0.value = thumbnailBlob }
                        },
                    ]
                }
            }
        }

        let member = ConversationMember(proto)
        #expect(member.profilePicture?.blobID == BlobID(data: originalBlob))
        #expect(member.profilePicture?.thumbnailBlobID == BlobID(data: thumbnailBlob))
    }

    /// The handle rides along on the member's embedded profile, so a chat
    /// renders it without a separate fetch — the same second mapping site
    /// Android carries it through.
    @Test("Member maps the handle off its embedded profile")
    func memberMapsUsername() {
        let proto = Flipcash_Chat_V1_Member.with {
            $0.userID = .with { $0.value = UUID().data }
            $0.userProfile = .with {
                $0.displayName = "Ted"
                $0.username = .with { $0.value = "ted_1" }
            }
        }

        #expect(ConversationMember(proto).username?.value == "ted_1")
    }

    @Test("Member has no handle when the profile omits one")
    func memberWithoutUsername() {
        let proto = Flipcash_Chat_V1_Member.with {
            $0.userID = .with { $0.value = UUID().data }
            $0.userProfile = .with { $0.displayName = "Ted" }
        }

        #expect(ConversationMember(proto).username == nil)
    }

    @Test("Member has no profile picture when the profile omits one")
    func memberWithoutProfilePicture() {
        let proto = Flipcash_Chat_V1_Member.with {
            $0.userID = .with { $0.value = UUID().data }
        }

        #expect(ConversationMember(proto).profilePicture == nil)
    }

    @Test("Counterpart excludes the signed-in user")
    func counterpartExcludesSelf() {
        let me = UUID()
        let other = UUID()
        let conversation = Conversation(
            id: ConversationID(data: Data(repeating: 0x01, count: 32)),
            members: [
                ConversationMember(userID: me, displayName: "Me"),
                ConversationMember(userID: other, displayName: "Alice"),
            ],
            lastMessage: nil,
            lastActivity: .now
        )

        #expect(conversation.counterpart(excluding: me)?.userID == other)
    }

    @Test("Member maps the READ pointer's value and read time")
    func memberMapsReadPointerTimestamp() {
        let userUUID = UUID()
        let readAt = Date(timeIntervalSince1970: 1_700_000_000)
        let proto = Flipcash_Chat_V1_Member.with {
            $0.userID = .with { $0.value = userUUID.data }
            $0.pointers = [.with {
                $0.type = .read
                $0.value = .with { $0.value = 8 }
                $0.ts = .init(date: readAt)
            }]
        }

        let member = ConversationMember(proto)
        #expect(member.readPointer == MessageID(value: 8))
        #expect(member.readPointerTimestamp == readAt)
    }

    @Test("Member maps the READ pointer's unread_seq: absent is nil, zero stays zero", arguments: [nil, 0, 4] as [UInt64?])
    func memberMapsReadPointerUnreadSeq(unreadSeq: UInt64?) {
        let proto = Flipcash_Chat_V1_Member.with {
            $0.userID = .with { $0.value = UUID().data }
            $0.pointers = [
                .with {
                    $0.type = .delivered
                    $0.value = .with { $0.value = 9 }
                    $0.unreadSeq = .with { $0.value = 99 }
                },
                .with {
                    $0.type = .read
                    $0.value = .with { $0.value = 8 }
                    if let unreadSeq { $0.unreadSeq = .with { $0.value = unreadSeq } }
                },
            ]
        }

        let member = ConversationMember(proto)
        #expect(member.readPointer == MessageID(value: 8))
        #expect(member.readPointerUnreadSeq == unreadSeq)
    }

    @Test("Member maps the shared phone number and formats it for display")
    func memberMapsPhoneNumber() {
        let proto = Flipcash_Chat_V1_Member.with {
            $0.userID = .with { $0.value = UUID().data }
            $0.userProfile = .with {
                $0.phoneNumber = .with { $0.value = "+14155550100" }
            }
        }

        let member = ConversationMember(proto)
        #expect(member.phoneE164 == "+14155550100")
        #expect(member.formattedPhoneNumber == "(415) 555-0100")
    }

    @Test("Member has no phone number when the profile omits one")
    func memberWithoutPhoneNumber() {
        let proto = Flipcash_Chat_V1_Member.with {
            $0.userID = .with { $0.value = UUID().data }
        }

        let member = ConversationMember(proto)
        #expect(member.phoneE164 == nil)
        #expect(member.formattedPhoneNumber == nil)
    }

    @Test("Member maps joinedAt and version, the GetRoster merge key")
    func memberMapsJoinedAtAndVersion() {
        let joinedAt = Date(timeIntervalSince1970: 1_700_000_000)
        let proto = Flipcash_Chat_V1_Member.with {
            $0.userID = .with { $0.value = UUID().data }
            $0.joinedAt = .init(date: joinedAt)
            $0.version = 5
        }

        let member = ConversationMember(proto)
        #expect(member.joinedAt == joinedAt)
        #expect(member.version == 5)
    }

    @Test("Member without joinedAt/version maps to nil/zero (a DM participant, or a member joined at creation)")
    func memberWithoutJoinedAtOrVersion() {
        let proto = Flipcash_Chat_V1_Member.with {
            $0.userID = .with { $0.value = UUID().data }
        }

        let member = ConversationMember(proto)
        #expect(member.joinedAt == nil)
        #expect(member.version == 0)
    }

    @Test("ViewerState maps permissions.canEdit")
    func viewerStateMapsCanEdit() {
        let proto = Flipcash_Chat_V1_ViewerState.with {
            $0.version = 2
            $0.permissions = .with { $0.canEdit = true }
        }

        #expect(ConversationViewerState(proto).canEdit)
    }

    @Test("ViewerState maps permissions.canInvite and defaults it to false")
    func viewerStateMapsCanInvite() {
        let granted = Flipcash_Chat_V1_ViewerState.with { $0.permissions = .with { $0.canInvite = true } }
        #expect(ConversationViewerState(granted).canInvite)
        #expect(ConversationViewerState(Flipcash_Chat_V1_ViewerState()).canInvite == false)
    }

    @Test("Invite maps its fields and status")
    func inviteMapping() {
        let creator = UUID()
        let proto = Flipcash_Chat_V1_Invite.with {
            $0.inviteID = .with { $0.value = Data(repeating: 1, count: 16) }
            $0.chatID = .with { $0.value = Data(repeating: 2, count: 32) }
            $0.createdBy = .with { $0.value = creator.data }
            $0.maxUses = 5
            $0.useCount = 2
            $0.status = .exhausted
            $0.secretEnvelope = .with { $0.scheme = .x25519Xchacha20Poly1305; $0.nonce = Data([1]); $0.ciphertext = Data([2]) }
        }
        let invite = Invite(proto)
        #expect(invite.id.data == Data(repeating: 1, count: 16))
        #expect(invite.createdBy == creator)
        #expect(invite.maxUses == 5 && invite.useCount == 2)
        #expect(invite.status == .exhausted)
        #expect(invite.expiresAt == nil)
        #expect(invite.secretEnvelope == InviteSecretEnvelope(scheme: 1, nonce: Data([1]), ciphertext: Data([2])))
    }

    @Test("ViewerState without permissions defaults canEdit to false (never derivable client-side)")
    func viewerStateWithoutPermissionsDefaultsCanEditFalse() {
        let proto = Flipcash_Chat_V1_ViewerState.with {
            $0.version = 2
        }

        #expect(ConversationViewerState(proto).canEdit == false)
    }

    @Test("counterpartReadReceipt returns the other member's pointer and read time")
    func counterpartReadReceiptReturnsOtherMember() {
        let me = UUID()
        let other = UUID()
        let readAt = Date(timeIntervalSince1970: 1_700_000_000)
        let conversation = Conversation(
            id: ConversationID(data: Data(repeating: 0x01, count: 32)),
            members: [
                ConversationMember(userID: me, displayName: "Me", readPointer: MessageID(value: 4)),
                ConversationMember(userID: other, displayName: "Alice", readPointer: MessageID(value: 6), readPointerTimestamp: readAt),
            ],
            lastMessage: nil,
            lastActivity: .now
        )

        #expect(conversation.counterpartReadReceipt(excluding: me) == ReadReceiptState(pointer: MessageID(value: 6), date: readAt))
    }

    @Test("counterpartReadReceipt is nil before the counterpart has read anything")
    func counterpartReadReceiptNilWithoutPointer() {
        let me = UUID()
        let other = UUID()
        let conversation = Conversation(
            id: ConversationID(data: Data(repeating: 0x01, count: 32)),
            members: [
                ConversationMember(userID: me, displayName: "Me", readPointer: MessageID(value: 4)),
                ConversationMember(userID: other, displayName: "Alice"),
            ],
            lastMessage: nil,
            lastActivity: .now
        )

        #expect(conversation.counterpartReadReceipt(excluding: me) == nil)
    }

    @Test("MessageID paging token is the value as 8 big-endian bytes (server PageTokenFromID contract)")
    func messageIDPagingTokenEncoding() {
        // Mirrors the server's `binary.BigEndian.PutUint64` in
        // messaging.PageTokenFromID — 0x0102030405060708 → bytes 01…08.
        #expect(MessageID(value: 0x0102_0304_0506_0708).pagingToken == Data([1, 2, 3, 4, 5, 6, 7, 8]))
        #expect(MessageID(value: 1).pagingToken == Data([0, 0, 0, 0, 0, 0, 0, 1]))
    }
}

@Suite("ConversationMessage deletion and edit metadata")
struct ConversationMessageMetadataTests {

    private let deleter = UUID()

    @Test("A tombstone carries who deleted it and when")
    func tombstoneCarriesDeletionDetail() throws {
        let deletedAt = Date(timeIntervalSince1970: 1_700_000_000)
        let proto = Flipcash_Messaging_V1_Message.with {
            $0.messageID = .with { $0.value = 9 }
            $0.eventSequence = 3
            $0.content = [.with {
                $0.deleted = .with {
                    $0.deletedTs = .init(date: deletedAt)
                    $0.deletedBy = .with { $0.value = deleter.data }
                }
            }]
        }

        let message = try #require(ConversationMessage(proto))
        guard case .deleted(let deletion) = message.content else {
            Issue.record("expected a deleted message")
            return
        }
        #expect(deletion.deletedBy == deleter)
        #expect(deletion.deletedAt == deletedAt)
    }

    @Test("An edited message keeps the server's edit timestamp")
    func editedMessageKeepsTimestamp() throws {
        let editedAt = Date(timeIntervalSince1970: 1_700_000_500)
        let proto = Flipcash_Messaging_V1_Message.with {
            $0.messageID = .with { $0.value = 10 }
            $0.eventSequence = 4
            $0.lastEditedTs = .init(date: editedAt)
            $0.content = [.with { $0.text = .with { $0.text = "fixed" } }]
        }

        let message = try #require(ConversationMessage(proto))
        #expect(message.lastEditedTs == editedAt)
        #expect(message.content == .text("fixed"))
    }

    @Test("A never-edited message has no edit timestamp")
    func unEditedMessageHasNoTimestamp() throws {
        let proto = Flipcash_Messaging_V1_Message.with {
            $0.messageID = .with { $0.value = 11 }
            $0.eventSequence = 1
            $0.content = [.with { $0.text = .with { $0.text = "hi" } }]
        }

        let message = try #require(ConversationMessage(proto))
        #expect(message.lastEditedTs == nil)
    }

    @Test("Encrypted content maps to .encrypted, keeping scheme, nonce, and ciphertext")
    func encryptedMessageParses() throws {
        let nonce = Data(repeating: 0xCD, count: 24)
        let ciphertext = Data([0x0A, 0x0B, 0x0C])
        let proto = Flipcash_Messaging_V1_Message.with {
            $0.messageID = .with { $0.value = 14 }
            $0.content = [.with {
                $0.encrypted = .with {
                    $0.scheme = .x25519Xchacha20Poly1305
                    $0.nonce = nonce
                    $0.ciphertext = ciphertext
                }
            }]
        }

        let message = try #require(ConversationMessage(proto))
        guard case .encrypted(let scheme, let gotNonce, let gotCiphertext) = message.content else {
            Issue.record("Expected encrypted content")
            return
        }
        #expect(scheme == Flipcash_Messaging_V1_EncryptedContent.Scheme.x25519Xchacha20Poly1305.rawValue)
        #expect(gotNonce == nonce)
        #expect(gotCiphertext == ciphertext)
    }

    @Test("replacingContent preserves identity and ordering")
    func replacingContentPreservesIdentity() {
        let original = ConversationMessage(
            id: MessageID(value: 12), senderID: deleter, content: .text("before"),
            date: Date(timeIntervalSince1970: 100), unreadSeq: 4, eventSequence: 7
        )
        let edited = original.replacingContent(.text("after"), lastEditedTs: Date(timeIntervalSince1970: 200))

        #expect(edited.content == .text("after"))
        #expect(edited.id == original.id)
        #expect(edited.eventSequence == 7)
        #expect(edited.unreadSeq == 4)
        #expect(edited.date == original.date)
        #expect(edited.lastEditedTs == Date(timeIntervalSince1970: 200))
    }
}

@Suite("Reply proto mapping")
struct ConversationMessageReplyMappingTests {

    private func replyProto(repliedTo: UInt64, text: String) -> Flipcash_Messaging_V1_Message {
        .with {
            $0.messageID = .with { $0.value = 42 }
            $0.content = [
                .with { content in
                    content.reply = .with { reply in
                        reply.repliedMessageID = .with { $0.value = repliedTo }
                        reply.content = [.with { inner in inner.text = .with { $0.text = text } }]
                    }
                }
            ]
        }
    }

    @Test("A reply proto maps to a text message carrying the replied-to id")
    func replyProto_unwrapsToText() throws {
        let message = try #require(ConversationMessage(replyProto(repliedTo: 7, text: "on my way")))
        #expect(message.content == .text("on my way"))
        #expect(message.repliedTo == MessageID(value: 7))
    }

    @Test("A plain text proto carries no replied-to id")
    func textProto_hasNoRepliedTo() throws {
        let proto = Flipcash_Messaging_V1_Message.with {
            $0.messageID = .with { $0.value = 43 }
            $0.content = [.with { $0.text = .with { $0.text = "hi" } }]
        }
        let message = try #require(ConversationMessage(proto))
        #expect(message.repliedTo == nil)
    }

    @Test("A reply whose inner content is empty is dropped rather than rendered blank")
    func replyProto_withoutInnerContent_isDropped() {
        let proto = Flipcash_Messaging_V1_Message.with {
            $0.messageID = .with { $0.value = 44 }
            $0.content = [
                .with { content in
                    content.reply = .with { reply in
                        reply.repliedMessageID = .with { $0.value = 7 }
                    }
                }
            ]
        }
        #expect(ConversationMessage(proto) == nil)
    }

    @Test("replacingContent preserves the replied-to id")
    func replacingContent_preservesRepliedTo() {
        let message = ConversationMessage(
            id: MessageID(value: 1),
            senderID: nil,
            content: .text("first"),
            date: Date(timeIntervalSince1970: 0),
            unreadSeq: 0,
            repliedTo: MessageID(value: 9)
        )
        let edited = message.replacingContent(.text("second"), lastEditedTs: Date(timeIntervalSince1970: 1))
        #expect(edited.repliedTo == MessageID(value: 9))
    }
}

@Suite("ConversationMessage.Content -> proto encoding")
struct ConversationMessageContentEncodingTests {

    @Test("Text content encodes to a proto text body")
    func textEncodes() throws {
        let proto = try ConversationMessage.Content.text("hi").asProto()
        guard case .text(let body) = proto.type else {
            Issue.record("Expected text content")
            return
        }
        #expect(body.text == "hi")
    }

    @Test("Encrypted content round-trips scheme, nonce, and ciphertext byte for byte -- not decrypted, just re-encoded")
    func encryptedContentRoundTrips() throws {
        let nonce = Data(repeating: 0xEF, count: 24)
        let ciphertext = Data([0x01, 0x02, 0x03])
        let content = ConversationMessage.Content.encrypted(
            scheme: Flipcash_Messaging_V1_EncryptedContent.Scheme.x25519Xchacha20Poly1305.rawValue,
            nonce: nonce,
            ciphertext: ciphertext
        )

        let proto = try content.asProto()
        guard case .encrypted(let encrypted) = proto.type else {
            Issue.record("Expected encrypted content")
            return
        }
        #expect(encrypted.scheme == .x25519Xchacha20Poly1305)
        #expect(encrypted.nonce == nonce)
        #expect(encrypted.ciphertext == ciphertext)

        // And decoding that proto back gives the identical domain value -- a full round trip.
        let roundTripped = Flipcash_Messaging_V1_Message.with {
            $0.messageID = .with { $0.value = 1 }
            $0.content = [proto]
        }
        #expect(try #require(ConversationMessage(roundTripped)).content == content)
    }

    @Test("An unrecognized encrypted scheme raw value encodes as .UNRECOGNIZED rather than crashing")
    func unrecognizedSchemeFallsBackToUnknown() throws {
        let content = ConversationMessage.Content.encrypted(scheme: 99, nonce: Data(), ciphertext: Data())
        let proto = try content.asProto()
        guard case .encrypted(let encrypted) = proto.type else {
            Issue.record("Expected encrypted content")
            return
        }
        #expect(encrypted.scheme == .UNRECOGNIZED(99))
    }

    @Test("Cash and deleted content throw rather than crash -- there is no wire shape a client resends for either")
    func cashAndDeletedThrow() {
        let cash = ConversationMessage.Content.cash(ExchangedFiat(
            onChainAmount: TokenAmount(quarks: 1, mint: .usdf),
            nativeAmount: FiatAmount(value: 1, currency: .usd),
            currencyRate: Rate(fx: 1, currency: .usd)
        ))
        #expect(throws: ConversationMessageContentEncodingError.self) { try cash.asProto() }

        let deleted = ConversationMessage.Content.deleted(.init(deletedBy: nil, deletedAt: .now))
        #expect(throws: ConversationMessageContentEncodingError.self) { try deleted.asProto() }
    }

    @Test("The never speaker rule round-trips through the proto")
    func neverSpeakerRuleRoundTrips() {
        let proto = ConversationSpeakerRule.never.proto
        #expect(ConversationSpeakerRule(proto) == .never)
    }

    @Test("The creator speaker rule round-trips through the proto")
    func creatorSpeakerRuleRoundTrips() {
        let proto = ConversationSpeakerRule.creator.proto
        #expect(proto.creator == .init())
        #expect(ConversationSpeakerRule(proto) == .creator)
    }

    @Test("An unset speaker rule maps to unsupported instead of being dropped")
    func unsetSpeakerRuleMapsToUnsupported() {
        #expect(ConversationSpeakerRule(Flipcash_Chat_V1_SpeakerRules()) == .unsupported)
        let rules = ConversationRules(Flipcash_Chat_V1_Rules.with {
            $0.speaker = [.init(), .with { $0.creator = .init() }]
        })
        #expect(rules.speaker == [.unsupported, .creator])
    }

    @Test("Unsupported speaker rules survive the store's JSON encoding")
    func unsupportedSpeakerRuleRoundTripsThroughJSON() throws {
        let rules = ConversationRules(speaker: [.unsupported, .creator])
        let data = try JSONEncoder().encode(rules)
        #expect(try JSONDecoder().decode(ConversationRules.self, from: data) == rules)
    }

    @Test("A share-profile widget maps to its domain model")
    func shareProfileWidgetMaps() throws {
        let proto = Flipcash_Messaging_V1_WidgetContent.with {
            $0.shareProfile = .with { $0.username = .with { $0.value = "alice" } }
        }
        #expect(proto.shareProfile == ShareProfileWidget(username: try #require(Username("alice"))))
        #expect(Flipcash_Messaging_V1_WidgetContent().shareProfile == nil)
    }

    @Test("A share-profile widget keeps a handle longer than the claim cap")
    func shareProfileWidgetKeepsLongHandle() throws {
        let proto = Flipcash_Messaging_V1_WidgetContent.with {
            $0.shareProfile = .with { $0.username = .with { $0.value = "ted_livingston_2" } }
        }
        #expect(ConversationMessage.Widget(proto) == .shareProfile(ShareProfileWidget(username: try #require(Username("ted_livingston_2")))))
    }

    @Test("A share-profile widget message is kept as a widget")
    func widgetMessageIsKept() throws {
        let proto = Flipcash_Messaging_V1_Message.with {
            $0.messageID = .with { $0.value = 9 }
            $0.content = [.with {
                $0.widget = .with { $0.shareProfile = .with { $0.username = .with { $0.value = "alice" } } }
            }]
        }
        let message = try #require(ConversationMessage(proto))
        #expect(message.content == .widget(.shareProfile(ShareProfileWidget(username: try #require(Username("alice"))))))
    }

    @Test("A widget of an unknown variant is kept as unrecognized, not dropped")
    func unknownWidgetIsUnrecognized() throws {
        let proto = Flipcash_Messaging_V1_Message.with {
            $0.messageID = .with { $0.value = 9 }
            $0.content = [.with { $0.widget = .init() }]
        }
        let message = try #require(ConversationMessage(proto))
        #expect(message.content == .widget(.unrecognized))
    }

    @Test("A content type this build doesn't know is kept as an unrecognized widget, not dropped")
    func unknownContentTypeIsUnrecognized() throws {
        // Field 99 is not a member of `Content.type` in this build, so it decodes into
        // `unknownFields` and leaves the oneof unset, as a newer content type would.
        let content = try Flipcash_Messaging_V1_Content(serializedBytes: Data([0x98, 0x06, 0x01]))
        #expect(content.type == nil)
        let proto = Flipcash_Messaging_V1_Message.with {
            $0.messageID = .with { $0.value = 9 }
            $0.content = [content]
        }
        let message = try #require(ConversationMessage(proto))
        #expect(message.content == .widget(.unrecognized))
    }

    @Test("A message with no content entry is still dropped")
    func emptyContentIsDropped() {
        let proto = Flipcash_Messaging_V1_Message.with { $0.messageID = .with { $0.value = 9 } }
        #expect(ConversationMessage(proto) == nil)
    }

    @Test("A widget can't be sent through the content encoder")
    func widgetIsNotEncodable() throws {
        let widget = ConversationMessage.Content.widget(.shareProfile(ShareProfileWidget(username: try #require(Username("alice")))))
        #expect(throws: ConversationMessageContentEncodingError.self) { try widget.asProto() }
    }
}

@Suite("Media proto mapping")
struct ConversationMessageMediaMappingTests {

    private let blobID = BlobID(data: Data([1, 2, 3]))
    private let blurhash = "L6PZfSi_.AyE_3t7t7R**0o#DgR4"
    /// The THUMBNAIL `media()` derives beside its ORIGINAL.
    private let thumbnail = MediaRendition(role: .thumbnail, blobID: BlobID(data: Data([9])), width: 50, height: 100)

    private func media(withDownloadURL: Bool = true) -> Flipcash_Blob_V1_Media {
        .with {
            $0.renditions = [
                .with {
                    $0.role = .thumbnail
                    $0.blobID = .with { $0.value = Data([9]) }
                    $0.blob.image.width = 50
                    $0.blob.image.height = 100
                },
                .with {
                    $0.role = .original
                    $0.blobID = .with { $0.value = blobID.data }
                    $0.blob.image.width = 100
                    $0.blob.image.height = 200
                    $0.blob.image.blurhash = blurhash
                    if withDownloadURL {
                        $0.blob.downloadURL = .with { $0.url = "https://example.com/blob" }
                    }
                },
            ]
        }
    }

    private func mediaProto(caption: String?, redacted: Bool = false) -> Flipcash_Messaging_V1_Message {
        .with {
            $0.messageID = .with { $0.value = 50 }
            $0.redacted = redacted
            $0.content = [.with {
                $0.media = .with {
                    $0.items = [media(withDownloadURL: !redacted)]
                    if let caption {
                        $0.caption = .with { $0.text = caption }
                    }
                }
            }]
        }
    }

    @Test("A media message maps its ORIGINAL rendition, the copies derived from it, and its caption")
    func mediaMapsOriginalAndCaption() throws {
        let message = try #require(ConversationMessage(mediaProto(caption: "from today")))

        let expected = MediaAttachment(blobID: blobID, width: 100, height: 200, blurhash: blurhash, renditions: [thumbnail])
        #expect(message.content == .media([expected], caption: "from today"))
        #expect(message.repliedTo == nil)
        #expect(message.redacted == false)
    }

    @Test("A media message without a caption, or with an empty one, has a nil caption")
    func mediaWithoutCaption() throws {
        for caption in [nil, ""] as [String?] {
            let message = try #require(ConversationMessage(mediaProto(caption: caption)))
            guard case .media(_, let mapped) = message.content else {
                Issue.record("expected .media content")
                return
            }
            #expect(mapped == nil)
        }
    }

    @Test("A redacted media message stays .media with its blurhash, flagged redacted — never a tombstone")
    func redactedMediaStaysMedia() throws {
        let message = try #require(ConversationMessage(mediaProto(caption: "hidden", redacted: true)))

        guard case .media(let attachments, _) = message.content else {
            Issue.record("expected .media content, got \(message.content)")
            return
        }
        #expect(attachments.first?.blurhash == blurhash)
        #expect(attachments.first?.width == 100)
        #expect(message.redacted)
        #expect(!message.isDeleted)
    }

    @Test("A media item with no ORIGINAL rendition is dropped")
    func mediaWithoutOriginalIsDropped() {
        let proto = Flipcash_Messaging_V1_Message.with {
            $0.messageID = .with { $0.value = 51 }
            $0.content = [.with {
                $0.media = .with {
                    $0.items = [.with { $0.renditions = [.with { $0.role = .thumbnail }] }]
                }
            }]
        }
        #expect(ConversationMessage(proto) == nil)
    }

    @Test("A reply carrying media unwraps to .media with the replied-to id")
    func replyWithMediaUnwraps() throws {
        let inner = media()
        let proto = Flipcash_Messaging_V1_Message.with {
            $0.messageID = .with { $0.value = 52 }
            $0.content = [.with { content in
                content.reply = .with { reply in
                    reply.repliedMessageID = .with { $0.value = 7 }
                    reply.content = [.with { $0.media = .with { $0.items = [inner] } }]
                }
            }]
        }

        let message = try #require(ConversationMessage(proto))
        let expected = MediaAttachment(blobID: blobID, width: 100, height: 200, blurhash: blurhash, renditions: [thumbnail])
        #expect(message.content == .media([expected], caption: nil))
        #expect(message.repliedTo == MessageID(value: 7))
    }

    @Test("Media content encodes to a single ORIGINAL rendition with its caption")
    func mediaEncodes() throws {
        let attachment = MediaAttachment(blobID: blobID, width: 100, height: 200, blurhash: blurhash)
        let proto = try ConversationMessage.Content.media([attachment], caption: "from today").asProto()

        guard case .media(let media) = proto.type else {
            Issue.record("Expected media content")
            return
        }
        #expect(media.items.count == 1)
        #expect(media.items.first?.renditions.map(\.role) == [.original])
        #expect(media.items.first?.renditions.first?.blobID.value == blobID.data)
        #expect(media.caption.text == "from today")
    }

    @Test("Media without a caption encodes no caption")
    func mediaEncodesWithoutCaption() throws {
        let attachment = MediaAttachment(blobID: blobID, width: 100, height: 200, blurhash: nil)
        let proto = try ConversationMessage.Content.media([attachment], caption: nil).asProto()

        guard case .media(let media) = proto.type else {
            Issue.record("Expected media content")
            return
        }
        #expect(!media.hasCaption)
    }

    @Test("Media with no blob, or more than one attachment, throws rather than sending a partial message")
    func stagedMediaThrows() {
        let uploaded = MediaAttachment(blobID: blobID, width: 1, height: 1, blurhash: nil)
        let pending = MediaAttachment(blobID: nil, width: 1, height: 1, blurhash: nil)

        #expect(throws: ConversationMessageContentEncodingError.self) {
            try ConversationMessage.Content.media([pending], caption: nil).asProto()
        }
        #expect(throws: ConversationMessageContentEncodingError.self) {
            try ConversationMessage.Content.media([uploaded, uploaded], caption: nil).asProto()
        }
        #expect(throws: ConversationMessageContentEncodingError.self) {
            try ConversationMessage.Content.media([], caption: nil).asProto()
        }
    }
}
