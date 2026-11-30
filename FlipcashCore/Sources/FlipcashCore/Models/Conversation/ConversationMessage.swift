//
//  ConversationMessage.swift
//  FlipcashCore
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Foundation
import FlipcashAPI

/// Delivery state of an outgoing message. `.sent` is the only state a message loaded from the
/// server, the stream, or the local cache can have; `.sending`/`.failed` exist only for an
/// optimistic message in flight on this device this session.
public enum SendStatus: Sendable, Hashable {
    case sent
    case sending
    case failed
}

/// How a cash message was delivered. `.sent` is the wire default and the fallback for any
/// message that predates the field or carries an unrecognized action.
public enum CashAction: Sendable, Hashable {
    case sent
    case tipped
}

/// One receiver's part of a multi-receiver cash payment, in the currency and mint of the message's
/// total. See `messaging.v1.CashContent.Payment`.
public struct CashPayment: Sendable, Hashable, Codable {
    public let receiverID: UserID?
    public let nativeAmount: Double
    public let quarks: UInt64

    public init(receiverID: UserID?, nativeAmount: Double, quarks: UInt64) {
        self.receiverID = receiverID
        self.nativeAmount = nativeAmount
        self.quarks = quarks
    }
}

/// A single message within a conversation.
public struct ConversationMessage: Identifiable, Hashable, Sendable {

    /// Who removed a message and when — the tombstone's payload. `deletedBy` is `nil` when the
    /// server does not attribute the deletion (a moderation removal, for instance).
    public struct Deletion: Hashable, Sendable {
        public let deletedBy: UserID?
        public let deletedAt: Date

        public init(deletedBy: UserID?, deletedAt: Date) {
            self.deletedBy = deletedBy
            self.deletedAt = deletedAt
        }
    }

    /// The message payload. Cash messages are created server-side when a
    /// payment intent carries chat metadata — clients never send them directly.
    /// `deleted` is a tombstone: the sender, another client, or a moderation
    /// removal replaced the content, so the row is retained for gapless ordering
    /// and rendered per the conversation's `DeletedMessagePresentation`.
    public enum Content: Hashable, Sendable {
        case text(String)
        case cash(ExchangedFiat)
        case deleted(Deletion)
        /// End-to-end-encrypted content not yet decrypted: either decryption failed (see
        /// ``ConversationMessage/decryptFailure``) or the peer's key hasn't been fetched yet. `scheme`
        /// is the wire `EncryptedContent.Scheme` raw value, kept as `Int` so this model doesn't depend
        /// on the generated proto enum. A decrypted message carries `.text` or `.media` instead.
        case encrypted(scheme: Int, nonce: Data, ciphertext: Data)
        /// A widget: structured content the sender's client drew as a card rather than text.
        case widget(Widget)
        /// Photos with an optional caption. A wire message carries exactly one attachment; a
        /// redacted copy keeps its dimensions and blurhash and stays `.media`, with
        /// ``ConversationMessage/redacted`` saying its bytes may not be fetched.
        case media([MediaAttachment], caption: String?)
        /// A server-authored notice (for example "Alex joined the group"), drawn as a transcript row
        /// rather than a bubble. Blank text is stored as `""` and draws nothing. `event` is the
        /// structured fact behind the notice, when the server sent one this build understands.
        case system(fallbackText: String, event: SystemEvent?)
    }

    /// The structured fact a system notice reports, which lets the client name the users involved
    /// instead of showing the server's fallback text.
    public enum SystemEvent: Hashable, Sendable {
        /// `userID` joined the group, directly or, when `admittedBy` is set, admitted by that user.
        case userJoined(userID: UserID, admittedBy: UserID?)
        /// `userID` joined through an invite link created by `invitedBy`.
        case userJoinedViaInvite(userID: UserID, invitedBy: UserID)

        /// The users this event names, in reading order, without duplicates and without `selfID`.
        public func namedUserIDs(excluding selfID: UserID?) -> [UserID] {
            switch self {
            case .userJoined(let userID, let admittedBy):
                var ids: [UserID] = []
                for id in [admittedBy, userID].compactMap({ $0 }) where id != selfID && !ids.contains(id) {
                    ids.append(id)
                }
                return ids
            case .userJoinedViaInvite(let userID, let invitedBy):
                var ids: [UserID] = []
                for id in [invitedBy, userID] where id != selfID && !ids.contains(id) {
                    ids.append(id)
                }
                return ids
            }
        }
    }

    /// The widget a `.widget` message carries. Sent in the clear only: the E2EE allow-list is text,
    /// media and reply, so a widget decrypted out of `EncryptedContent` is still unsupported.
    public enum Widget: Hashable, Sendable {
        case shareProfile(ShareProfileWidget)
        /// A group payment request card; the request itself is fetched by id.
        case paymentRequest(PaymentRequestID)
        /// A variant this client doesn't recognize, one missing what it needs (a malformed
        /// username), or a message content type this client doesn't know. Drawn as an unsupported
        /// message.
        case unrecognized
    }

    /// The `EncryptedContent` a message arrived as, kept beside its decrypted text.
    public struct Sealed: Hashable, Sendable {
        /// The wire `EncryptedContent.Scheme` raw value.
        public let scheme: Int
        public let nonce: Data
        public let ciphertext: Data

        public init(scheme: Int, nonce: Data, ciphertext: Data) {
            self.scheme = scheme
            self.nonce = nonce
            self.ciphertext = ciphertext
        }
    }

    /// Why an encrypted message could not be decrypted.
    public enum DecryptFailure: Int, Error, Hashable, Sendable {
        /// An unknown scheme, or plaintext of a type this client can't show; a newer client can read it.
        case unsupported = 0
        /// Authentication failed on a supported scheme; only a resend can fix it.
        case authentication = 1
    }

    public let id: MessageID
    public let senderID: UserID?
    public let content: Content
    /// How a `.cash` message was delivered (sent vs. tipped); `nil` for non-cash content.
    public let cashAction: CashAction?
    /// The member a single-receiver `.cash` payment was sent to (the wire's `single_receiver`), in a
    /// DM as in a group; `nil` for a multi-receiver payment and for non-cash content. Persisted, so
    /// it survives a relaunch.
    public let cashReceiverID: UserID?
    /// The per-receiver parts of a group-chat `.cash` payment sent to several members at once (the
    /// `.cash` amount is their total); empty for a single-receiver payment and for non-cash content.
    /// Persisted, so a group send's bubble keeps its recipients across a relaunch.
    public let cashPayments: [CashPayment]
    /// The payment request whose share this `.cash` message paid; `nil` for any other cash message and
    /// for non-cash content. Persisted, so a share payment keeps its row across a relaunch.
    public let paymentRequestID: PaymentRequestID?
    /// A `.cash` message's part in a return: whether its receiver is offered one, and the message it
    /// returns, if any. `nil` for a cash message that is neither and for non-cash content. Persisted,
    /// so a reopened DM knows a payment was returned without asking the server.
    public let cashReturn: CashReturn?
    public let date: Date
    public let unreadSeq: UInt64
    /// The event-log version at which this message reached its current state,
    /// advancing on every send/edit/delete. The store applies last-writer-wins
    /// by this value, so a stale copy (from any delivery path) never overwrites a
    /// newer one. Zero for optimistic sends and legacy cache rows that predate
    /// the event log — a real server copy (always `>= 1`) out-versions them.
    public let eventSequence: UInt64
    /// When the sender last edited this message, or `nil` if it has never been edited.
    public let lastEditedTs: Date?
    /// The message this one replies to, or `nil` when it replies to nothing. A reply is a
    /// decoration on a text or media message rather than a content kind of its own: the wire nests the
    /// body inside `ReplyContent`, and the initializer below unwraps it so every `case .text`
    /// path — link detection, the transcript mapper, the bubble, edit — sees the shape it
    /// always saw.
    public let repliedTo: MessageID?
    /// The preview the sender built for a link in this text message, or `nil` when it carries none.
    /// Like `repliedTo`, it decorates `.text` content rather than being a kind of its own.
    public let linkPreview: MessageLinkPreview?
    /// Delivery state. `.sent` for every server/cache message; `.sending`/`.failed` only for an
    /// in-flight optimistic message.
    public var status: SendStatus
    /// The id the client minted for this send, reused across retries (the server is idempotent on
    /// it). Set only for messages that originated optimistically on this device; nil for everything
    /// loaded from the server, the stream, or the cache. Mutable so the store can carry it onto the
    /// confirmed server copy during reconciliation without rebuilding the whole value.
    public var clientMessageID: UUID?
    /// The client message ID the server reports the sender sent this message with, on any sender's
    /// message. Nil on a message the server wrote, one sent before the server carried it, a redacted
    /// copy, and every copy read from the cache. Not unique: match it only against this user's own
    /// pending sends, together with `senderID`.
    public let senderClientMessageID: UUID?
    /// Whether the server returned this message under a redacted `ViewMode` rather than its full
    /// content — the request asked to render the chat blurred/placeholder-only, not that the server
    /// withheld something unrelated. `false` for every message fetched under the default `.full` mode.
    public let redacted: Bool
    /// The message's reactions; nil when this copy carries no reaction summary, so a store merging
    /// it keeps the reactions it already holds.
    public var reactionState: ReactionState?
    /// The ciphertext this message arrived as, or nil for a message sent in plaintext. Set on a
    /// decrypted message too, whose `content` is the plaintext.
    public let sealed: Sealed?
    /// Why `content` is still `.encrypted`, or nil when it isn't, or when decryption is waiting on
    /// the peer's key.
    public let decryptFailure: DecryptFailure?

    public init(
        id: MessageID,
        senderID: UserID?,
        content: Content,
        cashAction: CashAction? = nil,
        cashReceiverID: UserID? = nil,
        cashPayments: [CashPayment] = [],
        paymentRequestID: PaymentRequestID? = nil,
        cashReturn: CashReturn? = nil,
        date: Date,
        unreadSeq: UInt64,
        eventSequence: UInt64 = 0,
        lastEditedTs: Date? = nil,
        repliedTo: MessageID? = nil,
        linkPreview: MessageLinkPreview? = nil,
        status: SendStatus = .sent,
        clientMessageID: UUID? = nil,
        senderClientMessageID: UUID? = nil,
        redacted: Bool = false,
        reactionState: ReactionState? = nil,
        sealed: Sealed? = nil,
        decryptFailure: DecryptFailure? = nil
    ) {
        self.id = id
        self.senderID = senderID
        self.content = content
        self.cashAction = cashAction
        self.cashReceiverID = cashReceiverID
        self.cashPayments = cashPayments
        self.paymentRequestID = paymentRequestID
        self.cashReturn = cashReturn
        self.date = date
        self.unreadSeq = unreadSeq
        self.eventSequence = eventSequence
        self.lastEditedTs = lastEditedTs
        self.repliedTo = repliedTo
        self.linkPreview = linkPreview
        self.status = status
        self.clientMessageID = clientMessageID
        self.senderClientMessageID = senderClientMessageID
        self.redacted = redacted
        self.reactionState = reactionState
        // Content still encrypted is its own ciphertext, so it always carries it as `sealed`.
        if sealed == nil, case .encrypted(let scheme, let nonce, let ciphertext) = content {
            self.sealed = Sealed(scheme: scheme, nonce: nonce, ciphertext: ciphertext)
        } else {
            self.sealed = sealed
        }
        self.decryptFailure = decryptFailure
    }
}

extension ConversationMessage {
    /// Identity used by the transcript diff: the client id while the server id is unknown (and
    /// preserved after reconciliation), so a row keeps its identity across sending → sent and never
    /// re-inserts. Falls back to the server id.
    public var stableID: String {
        clientMessageID?.uuidString ?? "\(id.value)"
    }

    /// Whether this message has been replaced by a tombstone.
    public var isDeleted: Bool {
        if case .deleted = content { true } else { false }
    }

    /// A copy carrying different content. Identity, ordering, and delivery status are preserved —
    /// this exists for the optimistic mutation overlay, which changes what a message says and
    /// nothing else about where it sits.
    public func replacingContent(_ content: Content, lastEditedTs: Date?, linkPreview: MessageLinkPreview? = nil) -> ConversationMessage {
        ConversationMessage(
            id: id,
            senderID: senderID,
            content: content,
            cashAction: cashAction,
            cashReceiverID: cashReceiverID,
            cashPayments: cashPayments,
            paymentRequestID: paymentRequestID,
            cashReturn: cashReturn,
            date: date,
            unreadSeq: unreadSeq,
            eventSequence: eventSequence,
            lastEditedTs: lastEditedTs,
            repliedTo: repliedTo,
            linkPreview: linkPreview,
            status: status,
            clientMessageID: clientMessageID,
            senderClientMessageID: senderClientMessageID,
            redacted: redacted,
            reactionState: reactionState,
            sealed: sealed,
            decryptFailure: decryptFailure
        )
    }

    /// Whether this message was sent end-to-end encrypted, decrypted or not.
    public var isEncrypted: Bool { sealed != nil }

    /// Whether this message is encrypted and still waiting on the peer's key to decrypt. Such a
    /// message is stored but not shown.
    public var isAwaitingDecryption: Bool {
        isUnopened && decryptFailure == nil
    }

    /// Whether this message's content is still ciphertext, waiting on a key or failed to open.
    public var isUnopened: Bool {
        if case .encrypted = content { true } else { false }
    }

    /// Whether this copy should replace an equal-version copy still holding ciphertext with `failure`.
    /// One waiting on a key is settled by any outcome; an unsupported one only by opening, since a
    /// newer client can read it; an authentication failure is final.
    public func settles(unopenedWith failure: DecryptFailure?) -> Bool {
        switch failure {
        case nil:             !isAwaitingDecryption
        case .unsupported:    !isUnopened
        case .authentication: false
        }
    }

    /// A copy carrying the outcome of decrypting it: the decrypted content, the message it replies
    /// to and its `linkPreview`, or the reason it failed. Everything else is kept, including the
    /// ciphertext.
    public func opened(_ outcome: Result<(content: Content, repliedTo: MessageID?), DecryptFailure>, linkPreview: MessageLinkPreview? = nil) -> ConversationMessage {
        let content: Content
        let repliedTo: MessageID?
        let preview: MessageLinkPreview?
        let failure: DecryptFailure?
        switch outcome {
        case .success(let plaintext):
            content = plaintext.content
            repliedTo = plaintext.repliedTo
            preview = linkPreview
            failure = nil
        case .failure(let reason):
            content = self.content
            repliedTo = self.repliedTo
            preview = self.linkPreview
            failure = reason
        }
        return ConversationMessage(
            id: id,
            senderID: senderID,
            content: content,
            cashAction: cashAction,
            cashReceiverID: cashReceiverID,
            cashPayments: cashPayments,
            paymentRequestID: paymentRequestID,
            cashReturn: cashReturn,
            date: date,
            unreadSeq: unreadSeq,
            eventSequence: eventSequence,
            lastEditedTs: lastEditedTs,
            repliedTo: repliedTo,
            linkPreview: preview,
            status: status,
            clientMessageID: clientMessageID,
            senderClientMessageID: senderClientMessageID,
            redacted: redacted,
            reactionState: reactionState,
            sealed: sealed,
            decryptFailure: failure
        )
    }
}

extension ConversationMessage {
    /// `true` for a system message with no text, which draws nothing and has nothing to preview.
    public var isBlankSystem: Bool {
        if case .system("", _) = content { true } else { false }
    }

    /// The users a system notice names, deduplicated and without `selfID`; empty for every other message.
    public func systemNoticeUserIDs(excluding selfID: UserID?) -> [UserID] {
        switch content {
        case .system(_, let event):
            event?.namedUserIDs(excluding: selfID) ?? []
        case .text, .cash, .deleted, .encrypted, .widget, .media:
            []
        }
    }
}

extension ConversationMessage {
    /// `true` when this message was sent by the given user.
    public func isFromSelf(_ selfUserID: UserID) -> Bool {
        senderID == selfUserID
    }

    /// Whether this message is a share payment: a `.cash` message that paid a share of a request.
    public var isSharePayment: Bool {
        paymentRequestID != nil
    }

    /// Whether this message can be unread for the given user. A share payment is unread only for
    /// the member it paid, the request's creator; every other message can be unread for anyone.
    public func countsAsUnread(for selfUserID: UserID?) -> Bool {
        guard isSharePayment else { return true }
        return selfUserID != nil && cashReceiverID == selfUserID
    }

    /// Whether arriving live in the open chat earns the receive haptic: someone else's message that is
    /// not a server notice.
    public func buzzesOnReceive(selfUserID: UserID) -> Bool {
        switch content {
        case .system:
            false
        case .text, .cash, .deleted, .encrypted, .widget, .media:
            !isFromSelf(selfUserID)
        }
    }
}

extension ConversationMessage {
    /// Builds a message from its proto, returning nil for content the client
    /// can't represent (no content, a system message, or a cash amount that
    /// fails to parse). A content type this build doesn't know is kept as an
    /// unrecognized widget so it draws as unsupported. A
    /// deleted message materializes as a `.deleted` tombstone — never nil — so
    /// it converges the same way across the stream, `GetMessages`, and `GetDelta`
    /// and can't leave the pre-delete content on screen.
    public init?(_ proto: Flipcash_Messaging_V1_Message) {
        let repliedTo: MessageID?
        var linkPreview: MessageLinkPreview?
        var cashReceiverID: UserID?
        var cashPayments: [CashPayment] = []
        var paymentRequestID: PaymentRequestID?
        var cashReturn: CashReturn?
        switch proto.content.first?.type {
        case .text(let textContent):
            self.content = .text(textContent.text)
            linkPreview = .first(of: textContent)
            self.cashAction = nil
            repliedTo = nil
        case .cash(let cashContent):
            guard let amount = try? ExchangedFiat(cashContent.totalAmount) else {
                return nil
            }
            self.content = .cash(amount)
            // Unrecognized verbs fall back to `.sent`, per the proto contract.
            self.cashAction = cashContent.verb == .tipped ? .tipped : .sent
            switch cashContent.recipient {
            case .singleReceiver(let receiver):
                cashReceiverID = try? UUID(data: receiver.value)
            case .multiReceiver(let payments):
                cashPayments = payments.items.map {
                    CashPayment(
                        receiverID: $0.hasReceiver ? try? UUID(data: $0.receiver.value) : nil,
                        nativeAmount: $0.nativeAmount,
                        quarks: $0.quarks
                    )
                }
            case nil:
                break
            }
            paymentRequestID = cashContent.hasPaymentRequestID ? PaymentRequestID(cashContent.paymentRequestID) : nil
            cashReturn = CashReturn(cashContent)
            repliedTo = nil
        case .deleted(let deletedContent):
            self.content = .deleted(
                Deletion(
                    deletedBy: deletedContent.hasDeletedBy ? try? UUID(data: deletedContent.deletedBy.value) : nil,
                    deletedAt: deletedContent.hasDeletedTs ? deletedContent.deletedTs.date : proto.ts.date
                )
            )
            self.cashAction = nil
            repliedTo = nil
        case .reply(let replyContent):
            // The wire nests the body one level down; unwrap it so the message is a text or media
            // message that happens to point at another, not a second shape every case must learn.
            // `content` is repeated on the wire but carries exactly one entry in practice — a
            // reply with nothing inside has no body to draw, so it is dropped like any other
            // content the client cannot represent.
            switch replyContent.content.first?.type {
            case .text(let textContent):
                self.content = .text(textContent.text)
                linkPreview = .first(of: textContent)
            case .media(let mediaContent):
                guard let content = Content(mediaContent) else { return nil }
                self.content = content
            case .cash, .deleted, .reply, .encrypted, .system, .widget, .none:
                return nil
            }
            self.cashAction = nil
            repliedTo = replyContent.hasRepliedMessageID ? MessageID(replyContent.repliedMessageID) : nil
        case .media(let mediaContent):
            guard let content = Content(mediaContent) else { return nil }
            self.content = content
            self.cashAction = nil
            repliedTo = nil
        case .encrypted(let encryptedContent):
            // Kept undecrypted here: decryption needs the chat's keys, which `ChatSeal.open` applies.
            self.content = .encrypted(
                scheme: encryptedContent.scheme.rawValue,
                nonce: encryptedContent.nonce,
                ciphertext: encryptedContent.ciphertext
            )
            self.cashAction = nil
            repliedTo = nil
        case .widget(let widgetContent):
            // Kept even when the variant is unknown: a widget has no fallback text, so the contract
            // is that a client which can't draw one shows the message as unsupported. A poll widget
            // is such a variant until the app can draw one.
            self.content = .widget(Widget(widgetContent))
            self.cashAction = nil
            repliedTo = nil
        case .system(let systemContent):
            self.content = Content(systemContent)
            self.cashAction = nil
            repliedTo = nil
        case .none:
            // A present entry with no known type is a variant added after this build. It reuses the
            // unrecognized widget, whose stored shape (kind 4, no text) already reads back as
            // unsupported, so keeping it needs no schema change.
            guard !proto.content.isEmpty else { return nil }
            self.content = .widget(.unrecognized)
            self.cashAction = nil
            repliedTo = nil
        }

        self.id = MessageID(proto.messageID)
        self.cashReceiverID = cashReceiverID
        self.cashPayments = cashPayments
        self.paymentRequestID = paymentRequestID
        self.cashReturn = cashReturn
        self.senderID = try? UUID(data: proto.senderID.value)
        self.date = proto.hasTs ? proto.ts.date : .now
        self.unreadSeq = proto.unreadSeq
        self.eventSequence = proto.eventSequence
        self.lastEditedTs = proto.hasLastEditedTs ? proto.lastEditedTs.date : nil
        self.repliedTo = repliedTo
        self.linkPreview = linkPreview
        self.status = .sent
        self.clientMessageID = nil
        self.senderClientMessageID = proto.hasClientMessageID ? try? UUID(data: proto.clientMessageID.value) : nil
        self.redacted = proto.redacted
        self.reactionState = proto.hasReactions ? ReactionState(proto.reactions) : nil
        if case .encrypted(let scheme, let nonce, let ciphertext) = content {
            self.sealed = Sealed(scheme: scheme, nonce: nonce, ciphertext: ciphertext)
        } else {
            self.sealed = nil
        }
        self.decryptFailure = nil
    }
}

/// Content this client has no way to turn back into a proto `Content` to send. Thrown rather than
/// asserted: `.cash` and `.deleted` are never round-tripped this way (cash has its own send path;
/// a tombstone is a mutation result, never resent), but a caller that tries should get a normal
/// error, not a crash.
public enum ConversationMessageContentEncodingError: Error, Sendable {
    case unsupported(ConversationMessage.Content)
}

extension ConversationMessage.Content {
    /// Encodes this content back to the wire `Content` it would be sent as. For `.encrypted` this
    /// is a byte-for-byte round trip of the stored scheme/nonce/ciphertext -- not encryption, since
    /// this client never decrypted them in the first place -- so a retried/re-sent encrypted message
    /// reaches the server unchanged rather than being dropped or crashing the sender.
    public func asProto() throws -> Flipcash_Messaging_V1_Content {
        switch self {
        case .text(let text):
            return .with { $0.type = .text(.with { $0.text = text }) }
        case .encrypted(let scheme, let nonce, let ciphertext):
            return .with {
                $0.type = .encrypted(.with {
                    $0.scheme = Flipcash_Messaging_V1_EncryptedContent.Scheme(rawValue: scheme) ?? .unknown
                    $0.nonce = nonce
                    $0.ciphertext = ciphertext
                })
            }
        case .media(let attachments, let caption):
            // Only a single uploaded attachment has a wire shape; staged or still-uploading
            // attachments are fanned out and resolved before a send reaches this call.
            guard attachments.count == 1, let media = attachments[0].proto else {
                throw ConversationMessageContentEncodingError.unsupported(self)
            }
            return .with {
                $0.type = .media(.with {
                    $0.items = [media]
                    if let caption {
                        $0.caption = .with { $0.text = caption }
                    }
                })
            }
        case .cash, .deleted, .widget, .system:
            throw ConversationMessageContentEncodingError.unsupported(self)
        }
    }

    /// The `.system` content `proto` describes. Blank text becomes `""` and is kept, not dropped, so the
    /// message still anchors the read pointer and the unread divider. A `user_joined` with a valid
    /// `user_id` becomes an event; an unset or unknown `type`, or an invalid `user_id`, leaves only the
    /// fallback text.
    init(_ proto: Flipcash_Messaging_V1_SystemContent) {
        let text = proto.fallbackText
        self = .system(
            fallbackText: text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "" : text,
            event: Self.event(for: proto)
        )
    }

    private static func event(for proto: Flipcash_Messaging_V1_SystemContent) -> ConversationMessage.SystemEvent? {
        switch proto.type {
        case .userJoined(let joined):
            guard joined.hasUserID, let userID = try? UUID(data: joined.userID.value) else { return nil }
            switch joined.method {
            case .admitted(let admitted):
                let admitter = admitted.hasAdmittedBy ? try? UUID(data: admitted.admittedBy.value) : nil
                return .userJoined(userID: userID, admittedBy: admitter)
            case .invited(let invited):
                // `invited_by` is required on the wire; one that doesn't parse reads as a plain join.
                guard invited.hasInvitedBy, let inviter = try? UUID(data: invited.invitedBy.value) else {
                    return .userJoined(userID: userID, admittedBy: nil)
                }
                return .userJoinedViaInvite(userID: userID, invitedBy: inviter)
            case .direct, .none:
                return .userJoined(userID: userID, admittedBy: nil)
            }
        case .none:
            return nil
        }
    }

    /// The `.media` content `proto` describes, or `nil` when its first item has no ORIGINAL rendition.
    init?(_ proto: Flipcash_Messaging_V1_MediaContent) {
        guard let attachment = proto.items.first.flatMap(MediaAttachment.init) else {
            return nil
        }
        let caption = proto.caption.text
        self = .media([attachment], caption: caption.isEmpty ? nil : caption)
    }
}
