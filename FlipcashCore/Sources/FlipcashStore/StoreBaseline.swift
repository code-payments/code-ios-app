//
//  StoreBaseline.swift
//  FlipcashStore
//

import Foundation

/// The checked-in fingerprint of each unit at each version it has shipped, which a store's live fingerprint is compared against.
nonisolated public enum StoreBaseline {

    /// The `Database.schemaVersion` whose store shape every unit's version 1 records.
    public static let schemaVersion = 71

    /// Returns the fingerprint `unit` had at `version`, or `nil` when none was recorded.
    public static func fingerprint(of unit: StoreUnit, version: Int) -> String? {
        entries.first { $0.unit == unit && $0.version == version }?.fingerprint
    }

    /// One unit's fingerprint at one version.
    public struct Entry: Sendable {
        /// The unit the fingerprint describes.
        public let unit: StoreUnit
        /// The unit's version when the fingerprint was captured.
        public let version: Int
        /// The ``StoreFingerprint`` text of the unit's tables at that version.
        public let fingerprint: String

        init(_ unit: StoreUnit, version: Int, _ fingerprint: String) {
            self.unit = unit
            self.version = version
            self.fingerprint = fingerprint
        }
    }

    // A version bump appends one entry for the unit it changes and never edits a shipped one.
    /// Every recorded fingerprint, one entry per unit and version.
    public static let entries: [Entry] = [
        Entry(.chat, version: 1, """
            table conversation type=table wr=1 strict=0
              column id type=BLOB notnull=1 pk=1 hidden=0 default=<null>
              column lastActivity type=REAL notnull=1 pk=0 hidden=0 default=<null>
              column catchupCursor type=INTEGER notnull=0 pk=0 hidden=0 default=<null>
              column type type=INTEGER notnull=1 pk=0 hidden=0 default=1
              column isHidden type=INTEGER notnull=1 pk=0 hidden=0 default=0
              column title type=TEXT notnull=0 pk=0 hidden=0 default=<null>
              column pictureBlobID type=BLOB notnull=0 pk=0 hidden=0 default=<null>
              column pictureThumbnailBlobID type=BLOB notnull=0 pk=0 hidden=0 default=<null>
              column pictureThumbnailBlurhash type=TEXT notnull=0 pk=0 hidden=0 default=<null>
              column coverPictureBlobID type=BLOB notnull=0 pk=0 hidden=0 default=<null>
              column coverPictureThumbnailBlobID type=BLOB notnull=0 pk=0 hidden=0 default=<null>
              column coverPictureThumbnailBlurhash type=TEXT notnull=0 pk=0 hidden=0 default=<null>
              column rosterMemberCount type=INTEGER notnull=1 pk=0 hidden=0 default=0
              column rosterVersion type=INTEGER notnull=1 pk=0 hidden=0 default=0
              column rules type=BLOB notnull=0 pk=0 hidden=0 default=<null>
              column viewerState type=BLOB notnull=0 pk=0 hidden=0 default=<null>
              column creator type=TEXT notnull=0 pk=0 hidden=0 default=<null>
              column useE2Ee type=INTEGER notnull=1 pk=0 hidden=0 default=0
              column isPrivate type=INTEGER notnull=1 pk=0 hidden=0 default=0
              column pinCount type=INTEGER notnull=1 pk=0 hidden=0 default=0
              column pinVersion type=INTEGER notnull=1 pk=0 hidden=0 default=0
              column pinLatest type=BLOB notnull=0 pk=0 hidden=0 default=<null>
              index sqlite_autoindex_conversation_1 unique=1 origin=pk partial=0
                on id desc=0 coll=BINARY
            table conversation_history_gap type=table wr=1 strict=0
              column conversationId type=BLOB notnull=1 pk=1 hidden=0 default=<null>
              column belowId type=INTEGER notnull=1 pk=0 hidden=0 default=<null>
              column aboveId type=INTEGER notnull=1 pk=0 hidden=0 default=<null>
              index sqlite_autoindex_conversation_history_gap_1 unique=1 origin=pk partial=0
                on conversationId desc=0 coll=BINARY
            table conversation_member type=table wr=0 strict=0
              column conversationId type=BLOB notnull=1 pk=0 hidden=0 default=<null>
              column userId type=TEXT notnull=0 pk=0 hidden=0 default=<null>
              column displayName type=TEXT notnull=1 pk=0 hidden=0 default=<null>
              column phoneE164 type=TEXT notnull=0 pk=0 hidden=0 default=<null>
              column readPointer type=INTEGER notnull=0 pk=0 hidden=0 default=<null>
              column readPointerTimestamp type=REAL notnull=0 pk=0 hidden=0 default=<null>
              column profilePictureBlobID type=BLOB notnull=0 pk=0 hidden=0 default=<null>
              column profilePictureThumbnailBlobID type=BLOB notnull=0 pk=0 hidden=0 default=<null>
              column profilePictureThumbnailBlurhash type=TEXT notnull=0 pk=0 hidden=0 default=<null>
              column username type=TEXT notnull=0 pk=0 hidden=0 default=<null>
              index index_conversation_member_on_conversationid unique=0 origin=c partial=0
                on conversationId desc=0 coll=BINARY
            table conversation_message type=table wr=1 strict=0
              column conversationId type=BLOB notnull=1 pk=1 hidden=0 default=<null>
              column id type=INTEGER notnull=1 pk=2 hidden=0 default=<null>
              column senderId type=TEXT notnull=0 pk=0 hidden=0 default=<null>
              column kind type=INTEGER notnull=1 pk=0 hidden=0 default=<null>
              column text type=TEXT notnull=0 pk=0 hidden=0 default=<null>
              column quarks type=INTEGER notnull=0 pk=0 hidden=0 default=<null>
              column nativeAmount type=TEXT notnull=0 pk=0 hidden=0 default=<null>
              column currency type=TEXT notnull=0 pk=0 hidden=0 default=<null>
              column mint type=BLOB notnull=0 pk=0 hidden=0 default=<null>
              column cashAction type=INTEGER notnull=0 pk=0 hidden=0 default=<null>
              column date type=REAL notnull=1 pk=0 hidden=0 default=<null>
              column unreadSeq type=INTEGER notnull=1 pk=0 hidden=0 default=<null>
              column eventSequence type=INTEGER notnull=1 pk=0 hidden=0 default=<null>
              column clientMessageID type=TEXT notnull=0 pk=0 hidden=0 default=<null>
              column repliedToId type=INTEGER notnull=0 pk=0 hidden=0 default=<null>
              column lastEditedTs type=REAL notnull=0 pk=0 hidden=0 default=<null>
              column deletedBy type=TEXT notnull=0 pk=0 hidden=0 default=<null>
              column deletedAt type=REAL notnull=0 pk=0 hidden=0 default=<null>
              column encryptedScheme type=INTEGER notnull=0 pk=0 hidden=0 default=<null>
              column encryptedNonce type=BLOB notnull=0 pk=0 hidden=0 default=<null>
              column encryptedCiphertext type=BLOB notnull=0 pk=0 hidden=0 default=<null>
              column decryptFailure type=INTEGER notnull=0 pk=0 hidden=0 default=<null>
              column reactionsJson type=BLOB notnull=0 pk=0 hidden=0 default=<null>
              column mediaJson type=BLOB notnull=0 pk=0 hidden=0 default=<null>
              column linkPreviewJson type=BLOB notnull=0 pk=0 hidden=0 default=<null>
              column systemUserId type=TEXT notnull=0 pk=0 hidden=0 default=<null>
              column systemAdmittedBy type=TEXT notnull=0 pk=0 hidden=0 default=<null>
              column systemInvitedBy type=TEXT notnull=0 pk=0 hidden=0 default=<null>
              column cashPaymentsJson type=BLOB notnull=0 pk=0 hidden=0 default=<null>
              column cashReceiverId type=TEXT notnull=0 pk=0 hidden=0 default=<null>
              column cashReturnOffer type=INTEGER notnull=0 pk=0 hidden=0 default=<null>
              column cashReturnOfId type=INTEGER notnull=0 pk=0 hidden=0 default=<null>
              column paymentRequestId type=BLOB notnull=0 pk=0 hidden=0 default=<null>
              index sqlite_autoindex_conversation_message_1 unique=1 origin=pk partial=0
                on conversationId desc=0 coll=BINARY
                on id desc=0 coll=BINARY
            table group_membership type=table wr=1 strict=0
              column conversationId type=BLOB notnull=1 pk=1 hidden=0 default=<null>
              index sqlite_autoindex_group_membership_1 unique=1 origin=pk partial=0
                on conversationId desc=0 coll=BINARY
            """),
        Entry(.chat, version: 2, """
            table conversation type=table wr=1 strict=0
              column id type=BLOB notnull=1 pk=1 hidden=0 default=<null>
              column lastActivity type=REAL notnull=1 pk=0 hidden=0 default=<null>
              column catchupCursor type=INTEGER notnull=0 pk=0 hidden=0 default=<null>
              column type type=INTEGER notnull=1 pk=0 hidden=0 default=1
              column isHidden type=INTEGER notnull=1 pk=0 hidden=0 default=0
              column title type=TEXT notnull=0 pk=0 hidden=0 default=<null>
              column pictureBlobID type=BLOB notnull=0 pk=0 hidden=0 default=<null>
              column pictureThumbnailBlobID type=BLOB notnull=0 pk=0 hidden=0 default=<null>
              column pictureThumbnailBlurhash type=TEXT notnull=0 pk=0 hidden=0 default=<null>
              column coverPictureBlobID type=BLOB notnull=0 pk=0 hidden=0 default=<null>
              column coverPictureThumbnailBlobID type=BLOB notnull=0 pk=0 hidden=0 default=<null>
              column coverPictureThumbnailBlurhash type=TEXT notnull=0 pk=0 hidden=0 default=<null>
              column rosterMemberCount type=INTEGER notnull=1 pk=0 hidden=0 default=0
              column rosterVersion type=INTEGER notnull=1 pk=0 hidden=0 default=0
              column rules type=BLOB notnull=0 pk=0 hidden=0 default=<null>
              column viewerState type=BLOB notnull=0 pk=0 hidden=0 default=<null>
              column creator type=TEXT notnull=0 pk=0 hidden=0 default=<null>
              column useE2Ee type=INTEGER notnull=1 pk=0 hidden=0 default=0
              column isPrivate type=INTEGER notnull=1 pk=0 hidden=0 default=0
              column pinCount type=INTEGER notnull=1 pk=0 hidden=0 default=0
              column pinVersion type=INTEGER notnull=1 pk=0 hidden=0 default=0
              column pinLatest type=BLOB notnull=0 pk=0 hidden=0 default=<null>
              index sqlite_autoindex_conversation_1 unique=1 origin=pk partial=0
                on id desc=0 coll=BINARY
            table conversation_history_gap type=table wr=1 strict=0
              column conversationId type=BLOB notnull=1 pk=1 hidden=0 default=<null>
              column belowId type=INTEGER notnull=1 pk=0 hidden=0 default=<null>
              column aboveId type=INTEGER notnull=1 pk=0 hidden=0 default=<null>
              index sqlite_autoindex_conversation_history_gap_1 unique=1 origin=pk partial=0
                on conversationId desc=0 coll=BINARY
            table conversation_member type=table wr=0 strict=0
              column conversationId type=BLOB notnull=1 pk=0 hidden=0 default=<null>
              column userId type=TEXT notnull=0 pk=0 hidden=0 default=<null>
              column displayName type=TEXT notnull=1 pk=0 hidden=0 default=<null>
              column phoneE164 type=TEXT notnull=0 pk=0 hidden=0 default=<null>
              column readPointer type=INTEGER notnull=0 pk=0 hidden=0 default=<null>
              column readPointerTimestamp type=REAL notnull=0 pk=0 hidden=0 default=<null>
              column profilePictureBlobID type=BLOB notnull=0 pk=0 hidden=0 default=<null>
              column profilePictureThumbnailBlobID type=BLOB notnull=0 pk=0 hidden=0 default=<null>
              column profilePictureThumbnailBlurhash type=TEXT notnull=0 pk=0 hidden=0 default=<null>
              column username type=TEXT notnull=0 pk=0 hidden=0 default=<null>
              column readPointerUnreadSeq type=INTEGER notnull=0 pk=0 hidden=0 default=<null>
              index index_conversation_member_on_conversationid unique=0 origin=c partial=0
                on conversationId desc=0 coll=BINARY
            table conversation_message type=table wr=1 strict=0
              column conversationId type=BLOB notnull=1 pk=1 hidden=0 default=<null>
              column id type=INTEGER notnull=1 pk=2 hidden=0 default=<null>
              column senderId type=TEXT notnull=0 pk=0 hidden=0 default=<null>
              column kind type=INTEGER notnull=1 pk=0 hidden=0 default=<null>
              column text type=TEXT notnull=0 pk=0 hidden=0 default=<null>
              column quarks type=INTEGER notnull=0 pk=0 hidden=0 default=<null>
              column nativeAmount type=TEXT notnull=0 pk=0 hidden=0 default=<null>
              column currency type=TEXT notnull=0 pk=0 hidden=0 default=<null>
              column mint type=BLOB notnull=0 pk=0 hidden=0 default=<null>
              column cashAction type=INTEGER notnull=0 pk=0 hidden=0 default=<null>
              column date type=REAL notnull=1 pk=0 hidden=0 default=<null>
              column unreadSeq type=INTEGER notnull=1 pk=0 hidden=0 default=<null>
              column eventSequence type=INTEGER notnull=1 pk=0 hidden=0 default=<null>
              column clientMessageID type=TEXT notnull=0 pk=0 hidden=0 default=<null>
              column repliedToId type=INTEGER notnull=0 pk=0 hidden=0 default=<null>
              column lastEditedTs type=REAL notnull=0 pk=0 hidden=0 default=<null>
              column deletedBy type=TEXT notnull=0 pk=0 hidden=0 default=<null>
              column deletedAt type=REAL notnull=0 pk=0 hidden=0 default=<null>
              column encryptedScheme type=INTEGER notnull=0 pk=0 hidden=0 default=<null>
              column encryptedNonce type=BLOB notnull=0 pk=0 hidden=0 default=<null>
              column encryptedCiphertext type=BLOB notnull=0 pk=0 hidden=0 default=<null>
              column decryptFailure type=INTEGER notnull=0 pk=0 hidden=0 default=<null>
              column reactionsJson type=BLOB notnull=0 pk=0 hidden=0 default=<null>
              column mediaJson type=BLOB notnull=0 pk=0 hidden=0 default=<null>
              column linkPreviewJson type=BLOB notnull=0 pk=0 hidden=0 default=<null>
              column systemUserId type=TEXT notnull=0 pk=0 hidden=0 default=<null>
              column systemAdmittedBy type=TEXT notnull=0 pk=0 hidden=0 default=<null>
              column systemInvitedBy type=TEXT notnull=0 pk=0 hidden=0 default=<null>
              column cashPaymentsJson type=BLOB notnull=0 pk=0 hidden=0 default=<null>
              column cashReceiverId type=TEXT notnull=0 pk=0 hidden=0 default=<null>
              column cashReturnOffer type=INTEGER notnull=0 pk=0 hidden=0 default=<null>
              column cashReturnOfId type=INTEGER notnull=0 pk=0 hidden=0 default=<null>
              column paymentRequestId type=BLOB notnull=0 pk=0 hidden=0 default=<null>
              index sqlite_autoindex_conversation_message_1 unique=1 origin=pk partial=0
                on conversationId desc=0 coll=BINARY
                on id desc=0 coll=BINARY
            table group_membership type=table wr=1 strict=0
              column conversationId type=BLOB notnull=1 pk=1 hidden=0 default=<null>
              index sqlite_autoindex_group_membership_1 unique=1 origin=pk partial=0
                on conversationId desc=0 coll=BINARY
            """),
        Entry(.groupKeys, version: 1, """
            table groupKeyEnvelope type=table wr=1 strict=0
              column conversationID type=BLOB notnull=1 pk=1 hidden=0 default=<null>
              column envelope type=BLOB notnull=1 pk=0 hidden=0 default=<null>
              index sqlite_autoindex_groupKeyEnvelope_1 unique=1 origin=pk partial=0
                on conversationID desc=0 coll=BINARY
            """),
        Entry(.contacts, version: 1, """
            table contact_sync_state type=table wr=1 strict=0
              column id type=INTEGER notnull=1 pk=1 hidden=0 default=<null>
              column checksum type=BLOB notnull=0 pk=0 hidden=0 default=<null>
              index sqlite_autoindex_contact_sync_state_1 unique=1 origin=pk partial=0
                on id desc=0 coll=BINARY
            table local_contacts_snapshot type=table wr=1 strict=0
              column e164 type=TEXT notnull=1 pk=1 hidden=0 default=<null>
              column contactId type=TEXT notnull=1 pk=2 hidden=0 default=<null>
              index sqlite_autoindex_local_contacts_snapshot_1 unique=1 origin=pk partial=0
                on e164 desc=0 coll=BINARY
                on contactId desc=0 coll=BINARY
            """),
        Entry(.activity, version: 1, """
            table activity type=table wr=1 strict=0
              column id type=BLOB notnull=1 pk=1 hidden=0 default=<null>
              column kind type=INTEGER notnull=1 pk=0 hidden=0 default=<null>
              column state type=INTEGER notnull=1 pk=0 hidden=0 default=<null>
              column title type=TEXT notnull=1 pk=0 hidden=0 default=<null>
              column quarks type=INTEGER notnull=1 pk=0 hidden=0 default=<null>
              column nativeAmount type=REAL notnull=1 pk=0 hidden=0 default=<null>
              column currency type=TEXT notnull=1 pk=0 hidden=0 default=<null>
              column mint type=BLOB notnull=1 pk=0 hidden=0 default=<null>
              column date type=TEXT notnull=1 pk=0 hidden=0 default=<null>
              column counterpartyUserID type=TEXT notnull=0 pk=0 hidden=0 default=<null>
              column counterpartyPhone type=TEXT notnull=0 pk=0 hidden=0 default=<null>
              index sqlite_autoindex_activity_1 unique=1 origin=pk partial=0
                on id desc=0 coll=BINARY
            table boostedReaction type=table wr=1 strict=0
              column id type=BLOB notnull=1 pk=1 hidden=0 default=<null>
              column conversationID type=BLOB notnull=1 pk=0 hidden=0 default=<null>
              column messageID type=INTEGER notnull=1 pk=0 hidden=0 default=<null>
              column emoji type=TEXT notnull=1 pk=0 hidden=0 default=<null>
              index sqlite_autoindex_boostedReaction_1 unique=1 origin=pk partial=0
                on id desc=0 coll=BINARY
              foreign-key id->id references activity on_update=NO ACTION on_delete=CASCADE match=NONE
            table cashLinkMetadata type=table wr=1 strict=0
              column id type=BLOB notnull=1 pk=1 hidden=0 default=<null>
              column vault type=BLOB notnull=1 pk=0 hidden=0 default=<null>
              column canCancel type=INTEGER notnull=1 pk=0 hidden=0 default=<null>
              index sqlite_autoindex_cashLinkMetadata_1 unique=1 origin=pk partial=0
                on id desc=0 coll=BINARY
              foreign-key id->id references activity on_update=NO ACTION on_delete=CASCADE match=NONE
            table requestedPayment type=table wr=1 strict=0
              column id type=BLOB notnull=1 pk=1 hidden=0 default=<null>
              column conversationID type=BLOB notnull=1 pk=0 hidden=0 default=<null>
              column paymentRequestID type=BLOB notnull=1 pk=0 hidden=0 default=<null>
              index sqlite_autoindex_requestedPayment_1 unique=1 origin=pk partial=0
                on id desc=0 coll=BINARY
              foreign-key id->id references activity on_update=NO ACTION on_delete=CASCADE match=NONE
            table returnedPayment type=table wr=1 strict=0
              column id type=BLOB notnull=1 pk=1 hidden=0 default=<null>
              column conversationID type=BLOB notnull=1 pk=0 hidden=0 default=<null>
              column messageID type=INTEGER notnull=1 pk=0 hidden=0 default=<null>
              index sqlite_autoindex_returnedPayment_1 unique=1 origin=pk partial=0
                on id desc=0 coll=BINARY
              foreign-key id->id references activity on_update=NO ACTION on_delete=CASCADE match=NONE
            table swapMetadata type=table wr=1 strict=0
              column id type=BLOB notnull=1 pk=1 hidden=0 default=<null>
              column fromMint type=BLOB notnull=1 pk=0 hidden=0 default=<null>
              column fromQuarks type=INTEGER notnull=1 pk=0 hidden=0 default=<null>
              column fromNativeAmount type=REAL notnull=1 pk=0 hidden=0 default=<null>
              column fromCurrency type=TEXT notnull=1 pk=0 hidden=0 default=<null>
              column toMint type=BLOB notnull=1 pk=0 hidden=0 default=<null>
              column toQuarks type=INTEGER notnull=0 pk=0 hidden=0 default=<null>
              column toNativeAmount type=REAL notnull=0 pk=0 hidden=0 default=<null>
              column toCurrency type=TEXT notnull=0 pk=0 hidden=0 default=<null>
              column feeNativeAmount type=REAL notnull=1 pk=0 hidden=0 default=<null>
              column feeCurrency type=TEXT notnull=1 pk=0 hidden=0 default=<null>
              column state type=INTEGER notnull=1 pk=0 hidden=0 default=<null>
              index sqlite_autoindex_swapMetadata_1 unique=1 origin=pk partial=0
                on id desc=0 coll=BINARY
              foreign-key id->id references activity on_update=NO ACTION on_delete=CASCADE match=NONE
            """),
        // Same tables as version 1: the bump drops rows cached before a withdrawal kept its swap metadata.
        Entry(.activity, version: 2, """
            table activity type=table wr=1 strict=0
              column id type=BLOB notnull=1 pk=1 hidden=0 default=<null>
              column kind type=INTEGER notnull=1 pk=0 hidden=0 default=<null>
              column state type=INTEGER notnull=1 pk=0 hidden=0 default=<null>
              column title type=TEXT notnull=1 pk=0 hidden=0 default=<null>
              column quarks type=INTEGER notnull=1 pk=0 hidden=0 default=<null>
              column nativeAmount type=REAL notnull=1 pk=0 hidden=0 default=<null>
              column currency type=TEXT notnull=1 pk=0 hidden=0 default=<null>
              column mint type=BLOB notnull=1 pk=0 hidden=0 default=<null>
              column date type=TEXT notnull=1 pk=0 hidden=0 default=<null>
              column counterpartyUserID type=TEXT notnull=0 pk=0 hidden=0 default=<null>
              column counterpartyPhone type=TEXT notnull=0 pk=0 hidden=0 default=<null>
              index sqlite_autoindex_activity_1 unique=1 origin=pk partial=0
                on id desc=0 coll=BINARY
            table boostedReaction type=table wr=1 strict=0
              column id type=BLOB notnull=1 pk=1 hidden=0 default=<null>
              column conversationID type=BLOB notnull=1 pk=0 hidden=0 default=<null>
              column messageID type=INTEGER notnull=1 pk=0 hidden=0 default=<null>
              column emoji type=TEXT notnull=1 pk=0 hidden=0 default=<null>
              index sqlite_autoindex_boostedReaction_1 unique=1 origin=pk partial=0
                on id desc=0 coll=BINARY
              foreign-key id->id references activity on_update=NO ACTION on_delete=CASCADE match=NONE
            table cashLinkMetadata type=table wr=1 strict=0
              column id type=BLOB notnull=1 pk=1 hidden=0 default=<null>
              column vault type=BLOB notnull=1 pk=0 hidden=0 default=<null>
              column canCancel type=INTEGER notnull=1 pk=0 hidden=0 default=<null>
              index sqlite_autoindex_cashLinkMetadata_1 unique=1 origin=pk partial=0
                on id desc=0 coll=BINARY
              foreign-key id->id references activity on_update=NO ACTION on_delete=CASCADE match=NONE
            table requestedPayment type=table wr=1 strict=0
              column id type=BLOB notnull=1 pk=1 hidden=0 default=<null>
              column conversationID type=BLOB notnull=1 pk=0 hidden=0 default=<null>
              column paymentRequestID type=BLOB notnull=1 pk=0 hidden=0 default=<null>
              index sqlite_autoindex_requestedPayment_1 unique=1 origin=pk partial=0
                on id desc=0 coll=BINARY
              foreign-key id->id references activity on_update=NO ACTION on_delete=CASCADE match=NONE
            table returnedPayment type=table wr=1 strict=0
              column id type=BLOB notnull=1 pk=1 hidden=0 default=<null>
              column conversationID type=BLOB notnull=1 pk=0 hidden=0 default=<null>
              column messageID type=INTEGER notnull=1 pk=0 hidden=0 default=<null>
              index sqlite_autoindex_returnedPayment_1 unique=1 origin=pk partial=0
                on id desc=0 coll=BINARY
              foreign-key id->id references activity on_update=NO ACTION on_delete=CASCADE match=NONE
            table swapMetadata type=table wr=1 strict=0
              column id type=BLOB notnull=1 pk=1 hidden=0 default=<null>
              column fromMint type=BLOB notnull=1 pk=0 hidden=0 default=<null>
              column fromQuarks type=INTEGER notnull=1 pk=0 hidden=0 default=<null>
              column fromNativeAmount type=REAL notnull=1 pk=0 hidden=0 default=<null>
              column fromCurrency type=TEXT notnull=1 pk=0 hidden=0 default=<null>
              column toMint type=BLOB notnull=1 pk=0 hidden=0 default=<null>
              column toQuarks type=INTEGER notnull=0 pk=0 hidden=0 default=<null>
              column toNativeAmount type=REAL notnull=0 pk=0 hidden=0 default=<null>
              column toCurrency type=TEXT notnull=0 pk=0 hidden=0 default=<null>
              column feeNativeAmount type=REAL notnull=1 pk=0 hidden=0 default=<null>
              column feeCurrency type=TEXT notnull=1 pk=0 hidden=0 default=<null>
              column state type=INTEGER notnull=1 pk=0 hidden=0 default=<null>
              index sqlite_autoindex_swapMetadata_1 unique=1 origin=pk partial=0
                on id desc=0 coll=BINARY
              foreign-key id->id references activity on_update=NO ACTION on_delete=CASCADE match=NONE
            """),
        Entry(.rates, version: 1, """
            table rate type=table wr=1 strict=0
              column currency type=TEXT notnull=1 pk=1 hidden=0 default=<null>
              column data type=BLOB notnull=1 pk=0 hidden=0 default=<null>
              index sqlite_autoindex_rate_1 unique=1 origin=pk partial=0
                on currency desc=0 coll=BINARY
            table verified_rate type=table wr=1 strict=0
              column currency type=TEXT notnull=1 pk=1 hidden=0 default=<null>
              column rateProto type=BLOB notnull=1 pk=0 hidden=0 default=<null>
              index sqlite_autoindex_verified_rate_1 unique=1 origin=pk partial=0
                on currency desc=0 coll=BINARY
            """),
        Entry(.balance, version: 1, """
            table balance type=table wr=1 strict=0
              column mint type=BLOB notnull=1 pk=1 hidden=0 default=<null>
              column quarks type=INTEGER notnull=1 pk=0 hidden=0 default=<null>
              column costBasis type=REAL notnull=0 pk=0 hidden=0 default=<null>
              column updatedAt type=TEXT notnull=1 pk=0 hidden=0 default=<null>
              index sqlite_autoindex_balance_1 unique=1 origin=pk partial=0
                on mint desc=0 coll=BINARY
            """),
        Entry(.mint, version: 1, """
            table mint type=table wr=1 strict=0
              column mint type=BLOB notnull=1 pk=1 hidden=0 default=<null>
              column name type=TEXT notnull=1 pk=0 hidden=0 default=<null>
              column symbol type=TEXT notnull=1 pk=0 hidden=0 default=<null>
              column decimals type=INTEGER notnull=1 pk=0 hidden=0 default=<null>
              column bio type=TEXT notnull=0 pk=0 hidden=0 default=<null>
              column imageURL type=TEXT notnull=0 pk=0 hidden=0 default=<null>
              column vmAddress type=BLOB notnull=0 pk=0 hidden=0 default=<null>
              column vmAuthority type=BLOB notnull=0 pk=0 hidden=0 default=<null>
              column lockDuration type=INTEGER notnull=0 pk=0 hidden=0 default=<null>
              column currencyConfig type=BLOB notnull=0 pk=0 hidden=0 default=<null>
              column liquidityPool type=BLOB notnull=0 pk=0 hidden=0 default=<null>
              column seed type=BLOB notnull=0 pk=0 hidden=0 default=<null>
              column authority type=BLOB notnull=0 pk=0 hidden=0 default=<null>
              column mintVault type=BLOB notnull=0 pk=0 hidden=0 default=<null>
              column coreMintVault type=BLOB notnull=0 pk=0 hidden=0 default=<null>
              column coreMintFees type=BLOB notnull=0 pk=0 hidden=0 default=<null>
              column supplyFromBonding type=INTEGER notnull=0 pk=0 hidden=0 default=<null>
              column sellFeeBps type=INTEGER notnull=0 pk=0 hidden=0 default=<null>
              column socialLinks type=TEXT notnull=0 pk=0 hidden=0 default=<null>
              column billColors type=TEXT notnull=0 pk=0 hidden=0 default=<null>
              column createdAt type=TEXT notnull=0 pk=0 hidden=0 default=<null>
              column updatedAt type=TEXT notnull=1 pk=0 hidden=0 default=<null>
              index sqlite_autoindex_mint_1 unique=1 origin=pk partial=0
                on mint desc=0 coll=BINARY
            """),
        Entry(.limits, version: 1, """
            table limits type=table wr=1 strict=0
              column id type=INTEGER notnull=1 pk=1 hidden=0 default=<null>
              column data type=BLOB notnull=1 pk=0 hidden=0 default=<null>
              index sqlite_autoindex_limits_1 unique=1 origin=pk partial=0
                on id desc=0 coll=BINARY
            """),
        Entry(.verifiedReserve, version: 1, """
            table verified_reserve type=table wr=1 strict=0
              column mint type=TEXT notnull=1 pk=1 hidden=0 default=<null>
              column reserveProto type=BLOB notnull=1 pk=0 hidden=0 default=<null>
              index sqlite_autoindex_verified_reserve_1 unique=1 origin=pk partial=0
                on mint desc=0 coll=BINARY
            """),
        Entry(.profile, version: 1, """
            table profile type=table wr=1 strict=0
              column id type=INTEGER notnull=1 pk=1 hidden=0 default=<null>
              column data type=BLOB notnull=1 pk=0 hidden=0 default=<null>
              index sqlite_autoindex_profile_1 unique=1 origin=pk partial=0
                on id desc=0 coll=BINARY
            """),
        Entry(.userProfile, version: 1, """
            table user_profile type=table wr=1 strict=0
              column userID type=TEXT notnull=1 pk=1 hidden=0 default=<null>
              column data type=BLOB notnull=1 pk=0 hidden=0 default=<null>
              index sqlite_autoindex_user_profile_1 unique=1 origin=pk partial=0
                on userID desc=0 coll=BINARY
            """),
        Entry(.userFlags, version: 1, """
            table userFlags type=table wr=1 strict=0
              column id type=INTEGER notnull=1 pk=1 hidden=0 default=<null>
              column data type=BLOB notnull=1 pk=0 hidden=0 default=<null>
              index sqlite_autoindex_userFlags_1 unique=1 origin=pk partial=0
                on id desc=0 coll=BINARY
            """),
        Entry(.blocklist, version: 1, """
            table blocklist type=table wr=1 strict=0
              column userID type=TEXT notnull=1 pk=1 hidden=0 default=<null>
              column blockedAt type=REAL notnull=1 pk=0 hidden=0 default=<null>
              column displayName type=TEXT notnull=1 pk=0 hidden=0 default=<null>
              column avatarBlurhash type=TEXT notnull=0 pk=0 hidden=0 default=<null>
              index sqlite_autoindex_blocklist_1 unique=1 origin=pk partial=0
                on userID desc=0 coll=BINARY
            """),
        Entry(.flipcashContact, version: 1, """
            table flipcash_contact type=table wr=1 strict=0
              column e164 type=TEXT notnull=1 pk=1 hidden=0 default=<null>
              column dmChatId type=BLOB notnull=0 pk=0 hidden=0 default=<null>
              column joinTs type=TEXT notnull=0 pk=0 hidden=0 default=<null>
              column matchedAt type=TEXT notnull=1 pk=0 hidden=0 default=<null>
              index sqlite_autoindex_flipcash_contact_1 unique=1 origin=pk partial=0
                on e164 desc=0 coll=BINARY
            """),
        Entry(.paymentRequest, version: 1, """
            table paymentRequest type=table wr=1 strict=0
              column id type=BLOB notnull=1 pk=1 hidden=0 default=<null>
              column conversationID type=BLOB notnull=0 pk=0 hidden=0 default=<null>
              column version type=INTEGER notnull=1 pk=0 hidden=0 default=<null>
              column status type=INTEGER notnull=1 pk=0 hidden=0 default=<null>
              column endsAt type=REAL notnull=0 pk=0 hidden=0 default=<null>
              column createdAt type=REAL notnull=0 pk=0 hidden=0 default=<null>
              column metadata type=BLOB notnull=1 pk=0 hidden=0 default=<null>
              index index_paymentrequest_on_conversationid unique=0 origin=c partial=0
                on conversationID desc=0 coll=BINARY
              index sqlite_autoindex_paymentRequest_1 unique=1 origin=pk partial=0
                on id desc=0 coll=BINARY
            """),
        Entry(.paymentRequest, version: 2, """
            table paymentRequest type=table wr=1 strict=0
              column id type=BLOB notnull=1 pk=1 hidden=0 default=<null>
              column conversationID type=BLOB notnull=0 pk=0 hidden=0 default=<null>
              column version type=INTEGER notnull=1 pk=0 hidden=0 default=<null>
              column status type=INTEGER notnull=1 pk=0 hidden=0 default=<null>
              column endsAt type=REAL notnull=0 pk=0 hidden=0 default=<null>
              column createdAt type=REAL notnull=0 pk=0 hidden=0 default=<null>
              column metadata type=BLOB notnull=1 pk=0 hidden=0 default=<null>
              column ticketPayers type=BLOB notnull=0 pk=0 hidden=0 default=<null>
              index index_paymentrequest_on_conversationid unique=0 origin=c partial=0
                on conversationID desc=0 coll=BINARY
              index sqlite_autoindex_paymentRequest_1 unique=1 origin=pk partial=0
                on id desc=0 coll=BINARY
            """),
    ]
}
