//
//  Events.swift
//  Code
//
//  Created by Dima Bart on 2021-12-07.
//

import Foundation
import FlipcashCore
import SharedCore

// MARK: - Domain Event Enums -

extension Analytics {
    /// A tapped button, built by the shared contract.
    enum ButtonEvent {
        case createAccount
        case saveAccessKey
        case wroteAccessKey
        case allowPush
        case skipPush
        case buyWithReserves
        case buyWithCurrency
        case buyWithCoinbase
        case buyWithPhantom
        case give
        case shareTokenInfo
    }

    enum TransferEvent: String, AnalyticsEvent {
        case withdrawal      = "Withdrawal"
        case sentTip         = "Sent Tip"
        case sendCashLink    = "Send Cash Link"
        case receiveCashLink = "Receive Cash Link"
        case grabBill        = "Grab Bill"
        case giveBill        = "Give Bill"
    }

    /// An onramp verification screen, sent as `Onramp: Show <step>`.
    enum OnrampStep {
        case showInfo
        case enterPhone
        case confirmPhone
        case enterEmail
        case confirmEmail

        /// The shared contract's step for this screen.
        var shared: SharedCoreKit.OnrampStep {
            switch self {
            case .showInfo:     .showInfo
            case .enterPhone:   .enterPhone
            case .confirmPhone: .confirmPhone
            case .enterEmail:   .enterEmail
            case .confirmEmail: .confirmEmail
            }
        }
    }

    /// The display name a user is known by. `Set` is a first name, `Updated` a
    /// replacement — decided by whether a name already existed, not by the screen.
    enum DisplayNameEvent {
        case set
        case updated
    }

    /// The surface a display-name submission came from.
    enum DisplayNameSource {
        case onboarding
        case myAccount
        case tipCardSetup
    }

    /// Why a gallery scan came back with nothing. `cancelled` covers both the user tapping
    /// Cancel and the budget running out, which are the same event from the search's side.
    enum GalleryScanMiss {
        case exhausted
        case cancelled
        case routeRefused

        /// The shared `Exhausted` flag: true when the search was stopped before the ladder ended.
        /// The shared event has no separate user-cancel value, so a Cancel tap reports true too.
        var stoppedEarly: Bool { self == .cancelled }
    }

    /// Where Token Info was opened from, built by the shared contract.
    enum TokenInfoEvent {
        case openedFromDeeplink
        case openedFromWallet
        case openedFromDiscovery
        case openedFromSearch
        case openedFromChat
        case openedFromGive
        case openedFromSend
    }

    enum DeeplinkEvent: String, AnalyticsEvent {
        case parse  = "Deeplink: Parse"
        case routed = "Deeplink: Routed"
    }

    /// Where the user entered the Add Money flow, sent as the `Source` of Add Money: Opened.
    enum AddMoneySource {
        case menu
        case giveShortfall
        case buyShortfall
        case usernameShortfall
        case chat
        case scanner
        case balance

        /// The shared contract's `Source` value for this entry point.
        var shared: SharedCoreKit.AddMoneySource {
            switch self {
            case .menu:              .menu
            case .giveShortfall:     .giveShortfall
            case .buyShortfall:      .buyShortfall
            case .usernameShortfall: .usernameShortfall
            case .chat:              .chat
            case .scanner:           .scanner
            case .balance:           .balance
            }
        }
    }
}

// MARK: - General -

extension Analytics {
    static func buttonTapped(name: ButtonEvent) {
        switch name {
        case .createAccount:   track(ButtonEvents.shared.tapped(button: .createAccount))
        case .saveAccessKey:   track(ButtonEvents.shared.tapped(button: .saveAccessKey))
        case .wroteAccessKey:  track(ButtonEvents.shared.tapped(button: .wroteAccessKey))
        case .allowPush:       track(ButtonEvents.shared.tapped(button: .allowPush))
        case .skipPush:        track(ButtonEvents.shared.tapped(button: .skipPush))
        case .buyWithReserves: track(ButtonEvents.shared.tapped(button: .buyWithReserves))
        case .shareTokenInfo:  track(ButtonEvents.shared.tapped(button: .shareTokenInfo))
        case .buyWithCurrency: track(ButtonEvents.shared.tapped(button: .buyWithCurrency))
        case .buyWithCoinbase: track(ButtonEvents.shared.tapped(button: .buyWithCoinbase))
        case .buyWithPhantom:  track(ButtonEvents.shared.tapped(button: .buyWithPhantom))
        case .give:            track(ButtonEvents.shared.tapped(button: .give))
        }
    }
}

// MARK: - Account -

extension Analytics {
    /// The user chose to create an account and registration began.
    static func createAccount() {
        track(AccountEvents.shared.createAccount())
    }

    /// A saved account logged in at launch with no action from the user.
    static func autoLoginComplete() {
        track(AccountEvents.shared.autoLoginComplete())
    }
}

// MARK: - Onramp -

extension Analytics {
    /// An onramp verification screen was shown.
    static func onrampStep(_ step: OnrampStep) {
        track(OnrampEvents.shared.step(step: step.shared))
    }
}

// MARK: - Phone & Onboarding -

extension Analytics {
    /// The user submitted a phone number for verification.
    static func phoneNumberEntered() {
        track(AccountEvents.shared.enteredPhoneNumber())
    }

    /// The user confirmed a phone number with its code.
    static func phoneNumberVerified() {
        track(AccountEvents.shared.verifiedPhoneNumber())
    }

    /// A verified phone number was linked to the account.
    static func phoneNumberLinked() {
        track(AccountEvents.shared.linkedPhoneNumber())
    }

    /// The user finished onboarding and was logged in.
    static func onboardingCompleted() {
        track(AccountEvents.shared.completeOnboarding())
    }
}

// MARK: - Tip Card -

extension Analytics {
    /// A tip card code was scanned.
    static func tipCardScanned() {
        track(ScanEvents.shared.tipCardScanned())
    }

    /// A scanned tip card resolved and was presented.
    static func tipCardPresented() {
        track(ScanEvents.shared.tipCardPresented())
    }
}

// MARK: - Gallery Scan -

extension Analytics {
    /// A picked image is about to be searched.
    static func galleryScanStarted() {
        track(ScanEvents.shared.galleryImagePicked())
    }

    /// A code was found, and how deep in the ladder it was. The tier and zoom are the reason
    /// this event exists: the ladder's constants were inherited without ever being measured, and
    /// a tier distribution is what would justify or shrink them.
    static func galleryScanFoundCode(tier: StillImageCodeSearch.Tier, zoom: Double, elapsed: TimeInterval) {
        track(ScanEvents.shared.gallerySucceeded(tier: galleryTier(tier), zoom: zoom, timeMillis: milliseconds(elapsed)))
    }

    /// A QR code was found. QR is a single pass over the whole image, so it reports the first
    /// tier at zoom 1. The shared event has no Kik or QR type, so the two are no longer told apart.
    static func galleryScanFoundQR(elapsed: TimeInterval) {
        track(ScanEvents.shared.gallerySucceeded(tier: galleryTier(.wholeImage), zoom: 1, timeMillis: milliseconds(elapsed)))
    }

    /// Nothing usable was found, and how long that took.
    static func galleryScanFoundNothing(reason: GalleryScanMiss, elapsed: TimeInterval) {
        track(ScanEvents.shared.galleryFailed(timeMillis: milliseconds(elapsed), exhausted: reason.stoppedEarly))
    }

    /// The shared `Tier`: the rung of the crop ladder that decoded, 1 to 3.
    static func galleryTier(_ tier: StillImageCodeSearch.Tier) -> Int32 {
        switch tier {
        case .wholeImage: 1
        case .quadrant:   2
        case .window:     3
        }
    }

    /// The shared events carry durations in milliseconds.
    static func milliseconds(_ interval: TimeInterval) -> Int64 {
        Int64((interval * 1000).rounded())
    }
}

extension ExchangedFiat {
    /// The shared contract's amount block. USDC is the USDF value, which Android always sends.
    var analyticsAmount: AnalyticsAmount {
        AnalyticsAmount(
            fiat: nativeAmount.doubleValue,
            currency: currencyRate.currency.rawValue,
            usdc: usdfValue.doubleValue,
            quarks: Int64(clamping: onChainAmount.quarks),
            exchangeRate: KotlinDouble(double: currencyRate.fx.analyticsValue),
            mint: mint.base58
        )
    }
}

extension FiatAmount {
    /// The shared contract's amount block for a fiat-only amount, as Android builds it: no rate or
    /// mint, with `USDC` repeating the amount and `Quarks` at six decimals.
    var analyticsAmount: AnalyticsAmount {
        AnalyticsAmount(
            fiat: doubleValue,
            currency: currency.rawValue,
            usdc: doubleValue,
            quarks: Int64((doubleValue * 1_000_000).rounded()),
            exchangeRate: nil,
            mint: nil
        )
    }
}

// MARK: - Cash Transfer -

extension Analytics {
    /// A bill grab started.
    static func grabBillStarted() {
        track(TransferEvents.shared.grabBillStart())
    }

    /// A bill give started.
    static func giveBillStarted() {
        track(TransferEvents.shared.giveBillStart())
    }

    /// Cash was sent, or a request share was paid. `error` is nil on success. `recipientCount`
    /// is for `.groupSend` only.
    static func sentCash(exchangedFiat: ExchangedFiat, context: SendContext, recipientCount: Int? = nil, error: Error?) {
        track(
            TransferEvents.shared.sentCash(
                state: .from(error),
                amount: exchangedFiat.analyticsAmount,
                error: nil,
                context: context,
                recipientCount: recipientCount.map { KotlinInt(int: Int32(clamping: $0)) }
            ),
            error: error
        )
    }

    /// A swiped Send Back ended. `alreadyReturned` is a failure with `Error` = `Already Returned`:
    /// the server says the payment was sent back already, so this swipe paid nothing. Carries no
    /// intent, chat or message id.
    static func sentCashBack(exchangedFiat: ExchangedFiat, error: Error?, alreadyReturned: Bool = false) {
        track(
            TransferEvents.shared.sentCash(
                state: alreadyReturned ? .failure : .from(error),
                amount: exchangedFiat.analyticsAmount,
                error: alreadyReturned ? "Already Returned" : nil,
                context: .sendBack,
                recipientCount: nil
            ),
            error: alreadyReturned ? nil : error
        )
    }

    /// The receiver of a DM's opening payment tapped Send Back. `hasBalance` is false when the
    /// insufficient-balance modal showed instead of the confirm sheet.
    static func sendBackTapped(hasBalance: Bool) {
        track(TransferEvents.shared.sendBackTapped(hasBalance: hasBalance))
    }

    /// A reaction boost was paid for. `exchangedFiat` is the whole boost, before the split.
    /// `error` is nil on success.
    static func sentBoost(chatType: ConversationType?, exchangedFiat: ExchangedFiat, error: Error?) {
        track(
            TransferEvents.shared.sentBoost(
                chatType: chatType.sharedChatType,
                state: .from(error),
                amount: exchangedFiat.analyticsAmount,
                error: nil
            ),
            error: error
        )
    }

    static func withdrawal(exchangedFiat: ExchangedFiat?, successful: Bool, error: Error?) {
        track(
            TransferEvents.shared.withdrawal(
                state: successful ? .success : .failure,
                amount: exchangedFiat?.analyticsAmount,
                error: nil
            ),
            error: error
        )
    }

    /// A transfer's outcome. `grabTime` is in seconds; Grab Bill sends it as `Grab Time` in ms,
    /// as Android does, and the other events ignore it.
    static func transfer(event: TransferEvent, exchangedFiat: ExchangedFiat?, grabTime: TimeInterval?, successful: Bool, error: Error?) {
        transfer(event: event, amount: exchangedFiat?.analyticsAmount, grabTime: grabTime, successful: successful, error: error)
    }

    /// A transfer's outcome when only the fiat amount is known, as for a grab that failed before
    /// its metadata arrived.
    static func transfer(event: TransferEvent, fiat: FiatAmount?, successful: Bool, error: Error?) {
        transfer(event: event, amount: fiat?.analyticsAmount, grabTime: nil, successful: successful, error: error)
    }

    private static func transfer(event: TransferEvent, amount: AnalyticsAmount?, grabTime: TimeInterval?, successful: Bool, error: Error?) {
        let state: EventState = successful ? .success : .failure
        let built: TrackedEvent = switch event {
        case .withdrawal:
            TransferEvents.shared.withdrawal(state: state, amount: amount, error: nil)
        case .sentTip:
            TransferEvents.shared.sentTip(state: state, amount: amount, error: nil)
        case .sendCashLink:
            TransferEvents.shared.sendCashLink(state: state, amount: amount, choice: nil, app: nil, error: nil)
        case .receiveCashLink:
            TransferEvents.shared.receiveCashLink(state: state, amount: amount, error: nil)
        case .grabBill:
            TransferEvents.shared.grabBill(
                state: state,
                amount: amount,
                grabTimeMillis: grabTime.map { KotlinLong(longLong: Int64(($0 * 1000).rounded())) },
                error: nil
            )
        case .giveBill:
            TransferEvents.shared.giveBill(state: state, amount: amount, error: nil)
        }
        track(built, error: error)
    }
}

// MARK: - Display Name -

extension Analytics {
    /// Which of the two display-name events a submission is. Split out from
    /// `displayNameSubmitted` so the rule is testable without the transport.
    static func displayNameEvent(hadPreviousName: Bool) -> DisplayNameEvent {
        hadPreviousName ? .updated : .set
    }

    /// A successful `SetDisplayName`. `hadPreviousName` is read *before* the RPC —
    /// after it, every submission looks like a replacement.
    static func displayNameSubmitted(source: DisplayNameSource, hadPreviousName: Bool) {
        switch displayNameEvent(hadPreviousName: hadPreviousName) {
        case .set:     track(DisplayNameEvents.shared.set(source: source.shared))
        case .updated: track(DisplayNameEvents.shared.updated(source: source.shared))
        }
    }
}

extension Analytics.DisplayNameSource {
    /// The shared contract's source for this surface.
    var shared: SharedCoreKit.DisplayNameSource {
        switch self {
        case .onboarding:   .onboarding
        case .myAccount:    .myAccount
        case .tipCardSetup: .tipCardSetup
        }
    }
}

// MARK: - Profile -

extension Analytics {
    /// The Settings screen was opened from the You tab.
    static func profileSettingsViewed() {
        track(ProfileEvents.shared.settingsViewed())
    }

    /// The Edit Profile screen was opened from the You tab.
    static func profileEditProfileViewed() {
        track(ProfileEvents.shared.editProfileViewed())
    }

    /// A profile field was saved on the server.
    static func profileFieldSaved(_ field: SharedCoreKit.ProfileField) {
        track(ProfileEvents.shared.fieldSaved(field: field))
    }

    /// The server refused a bio for moderation.
    static func profileBioModerationFailed() {
        track(ProfileEvents.shared.bioModerationFailed())
    }

    /// An entry was picked in another user's profile menu.
    static func profileMenuAction(_ action: SharedCoreKit.ProfileMenuAction) {
        track(ProfileEvents.shared.menuAction(action: action))
    }

    /// An entry was picked in another user's profile menu; entries outside the catalogue send nothing.
    static func profileMenuAction(for item: ProfileMenuItem) {
        guard let action = item.analyticsAction else { return }
        profileMenuAction(action)
    }

    /// The pinned button under another user's profile was tapped.
    static func profilePinnedButtonTapped(_ action: SharedCoreKit.ProfilePinnedAction) {
        track(ProfileEvents.shared.pinnedButtonTapped(action: action))
    }

    /// The pinned button was tapped; an empty pin sends nothing.
    static func profilePinnedButtonTapped(for action: ProfilePinnedAction) {
        guard let shared = action.analyticsAction else { return }
        profilePinnedButtonTapped(shared)
    }

    /// The profile card appeared.
    static func profileCardShown() {
        track(ProfileEvents.shared.cardShown())
    }
}

// MARK: - Conversation -

extension Analytics {
    /// A chat message send. `Chat Type` mirrors Android — Tip / Contact /
    /// Unknown (a conversation not resolved locally yet).
    static func sentMessage(chatType: ConversationType?, error: Error? = nil) {
        track(ChatEvents.shared.sentMessage(chatType: chatType.sharedChatType, error: nil), error: error)
    }

    /// An inbound tipped Cash message the user has now read. Mutually exclusive with
    /// `messageReceived` — a tip reports only as a tip.
    static func tipReceived(chatType: ConversationType?, exchangedFiat: ExchangedFiat) {
        track(ChatEvents.shared.tipReceived(chatType: chatType.sharedChatType, amount: exchangedFiat.analyticsAmount))
    }

    /// An inbound non-tip message the user has now read.
    static func messageReceived(chatType: ConversationType?) {
        track(ChatEvents.shared.messageReceived(chatType: chatType.sharedChatType))
    }

    /// `MuteChat` returned; `error` is nil on success.
    static func chatMuted(chatType: ConversationType?, duration: MuteDuration, error: Error?) {
        track(ChatEvents.shared.muted(
            chatType: chatType.sharedChatType,
            duration: duration,
            state: .from(error),
            error: error.map(chatResult)
        ))
    }

    /// `UnmuteChat` returned; `error` is nil on success.
    static func chatUnmuted(chatType: ConversationType?, error: Error?) {
        track(ChatEvents.shared.unmuted(
            chatType: chatType.sharedChatType,
            state: .from(error),
            error: error.map(chatResult)
        ))
    }

    /// A chat was marked unread from the chat list.
    static func chatMarkedUnread(chatType: ConversationType?, source: ChatReadSource) {
        track(ChatEvents.shared.markedUnread(chatType: chatType.sharedChatType, source: source.shared))
    }

    /// A chat was marked read from the chat list.
    static func chatMarkedRead(chatType: ConversationType?, source: ChatReadSource) {
        track(ChatEvents.shared.markedRead(chatType: chatType.sharedChatType, source: source.shared))
    }

    /// Read All ran over the chat list; `count` is how many chats it read or unmarked.
    static func chatsReadAll(count: Int) {
        track(ChatEvents.shared.readAll(count: Int32(count)))
    }
}

// MARK: - Group -

extension Analytics {
    /// The New Group form opened from the New Chat row of this `type`.
    static func groupNewOpened(type: GroupType) {
        track(GroupEvents.shared.doNewOpened(type: type))
    }

    /// `StartChat` returned for a new group; `error` is nil on success.
    static func groupCreated(
        error: Error?,
        rules: ConversationRules?,
        hasPicture: Bool,
        chatID: ConversationID? = nil,
        chat: ChatKind? = nil
    ) {
        track(GroupEvents.shared.created(
            state: .from(error),
            error: error.map(chatResult),
            gateMint: rules.gateMint?.base58,
            hasPicture: hasPicture,
            chatId: chatID?.data.hexString(),
            chat: chat
        ))
    }

    /// `EditChat` returned after a rename or a picture change; `error` is nil on success.
    static func groupEdited(field: GroupField, error: Error?) {
        track(GroupEvents.shared.edited(field: field, state: .from(error), error: error.map(chatResult)))
    }

    /// The invite sheet was presented.
    static func groupInviteSheetOpened(source: GroupInviteSheetSource, memberCount: UInt64) {
        track(GroupEvents.shared.inviteSheetOpened(source: source, memberCount: Int32(clamping: memberCount)))
    }

    /// The invite link left the app through the share sheet or the pasteboard.
    static func groupInviteShared(method: GroupInviteMethod, chatID: ConversationID? = nil) {
        track(GroupEvents.shared.inviteShared(method: method, chatId: chatID?.data.hexString()))
    }

    /// The group card appeared.
    static func groupCardShown(memberCount: UInt64) {
        track(GroupEvents.shared.cardShown(memberCount: Int32(clamping: memberCount)))
    }

    /// A group opened from an invite.
    static func groupInviteFollowed(source: GroupInviteSource) {
        track(GroupEvents.shared.inviteFollowed(source: source))
    }

    /// The gate first appeared during a visit to a group.
    static func groupGateShown(access: GroupAccess, gateMint: PublicKey?, memberCount: UInt64) {
        track(GroupEvents.shared.gateShown(
            access: access,
            gateMint: gateMint?.base58,
            memberCount: Int32(clamping: memberCount)
        ))
    }

    /// A funding button on the gate was tapped.
    static func groupGateFundingTapped(method: GroupGateFunding, gateMint: PublicKey?) {
        track(GroupEvents.shared.gateFundingTapped(method: method, gateMint: gateMint?.base58))
    }

    /// A join through a private Group invite came to `result`. A private Group has no token
    /// gate, so `Gated` is always false.
    static func groupJoined(
        result: GroupInviteLanding.JoinResult,
        memberCount: UInt64,
        chatID: ConversationID? = nil,
        source: GroupInviteSource? = nil,
        inviterID: UserID? = nil
    ) {
        let error = result.analyticsError
        track(GroupEvents.shared.joined(
            state: error == nil ? .success : .failure,
            error: error,
            memberCount: Int32(clamping: memberCount),
            gated: false,
            chatId: chatID?.data.hexString(),
            joinMethod: .invite,
            source: source,
            inviterId: inviterID?.data.hexString(),
            approvedBy: nil
        ))
    }

    /// A join to a private Group — used for host-approved lobby admissions.
    static func groupJoined(
        state: EventState,
        error: String?,
        memberCount: UInt64,
        gated: Bool,
        chatID: ConversationID?,
        joinMethod: JoinMethod?,
        source: GroupInviteSource?,
        inviterID: UserID?,
        approvedBy: UserID?
    ) {
        track(GroupEvents.shared.joined(
            state: state,
            error: error,
            memberCount: Int32(clamping: memberCount),
            gated: gated,
            chatId: chatID?.data.hexString(),
            joinMethod: joinMethod,
            source: source,
            inviterId: inviterID?.data.hexString(),
            approvedBy: approvedBy?.data.hexString()
        ))
    }

    /// `LeaveChat` returned; `error` is nil on success.
    static func groupLeft(error: Error?, memberCount: UInt64) {
        track(GroupEvents.shared.left(
            state: .from(error),
            error: error.map(chatResult),
            memberCount: Int32(clamping: memberCount)
        ))
    }

    /// The group info screen opened.
    static func groupInfoOpened(memberCount: UInt64, isMember: Bool) {
        track(GroupEvents.shared.infoOpened(memberCount: Int32(clamping: memberCount), isMember: isMember))
    }

    /// `CreateInvite` returned; `error` is nil on success.
    static func groupInviteLinkCreated(error: Error?, chatID: ConversationID? = nil) {
        track(GroupEvents.shared.inviteLinkCreated(
            state: .from(error),
            error: error.map(chatResult),
            chatId: chatID?.data.hexString()
        ))
    }

    /// `RevokeInvite` returned after the host confirmed; `error` is nil on success.
    static func groupInviteLinkRevoked(error: Error?) {
        track(GroupEvents.shared.inviteLinkRevoked(state: .from(error), error: error.map(chatResult)))
    }

    /// `EnterLobby` returned for a private group join request; `error` is nil on success.
    static func groupJoinRequested(chatID: ConversationID, error: Error?) {
        track(GroupEvents.shared.joinRequested(
            state: .from(error),
            error: error.map(chatResult),
            chatId: chatID.data.hexString()
        ))
    }

    /// `AdmitLobbyMember` returned; `error` is nil on success.
    static func groupJoinRequestApproved(error: Error?) {
        track(GroupEvents.shared.joinRequestApproved(state: .from(error), error: error.map(chatResult)))
    }

    /// `DenyLobbyMember` returned; `error` is nil on success.
    static func groupJoinRequestDenied(error: Error?) {
        track(GroupEvents.shared.joinRequestDenied(state: .from(error), error: error.map(chatResult)))
    }

    /// `SilenceUser` returned; `error` is nil on success.
    static func groupMemberSilenced(duration: SilenceDuration, error: Error?) {
        track(GroupEvents.shared.memberSilenced(duration: duration.shared, state: .from(error), error: error.map(chatResult)))
    }

    /// `BanUser` returned after the host confirmed removal; `error` is nil on success.
    static func groupMemberRemoved(error: Error?) {
        track(GroupEvents.shared.memberRemoved(state: .from(error), error: error.map(chatResult)))
    }

    /// The `Error` value the group, community chat and mute events send: the chat RPC's result as
    /// the proto names it, or `Network` for anything the server didn't answer with a result.
    ///
    /// iOS folds an unrecognized result into the same `.unknown` case as an unclassified RPC
    /// failure, so `.unknown` reports as `Network`, the more common of the two.
    static func chatResult(_ error: Error) -> String {
        switch error {
        case let error as ErrorStartChat:
            switch error {
            case .denied:                                         "Denied"
            case .titleModerated:                                 "TitleModerated"
            case .pictureBlobNotAccepted:                         "PictureBlobNotAccepted"
            case .coverPictureBlobNotAccepted:                    "CoverPictureBlobNotAccepted"
            case .invalidRules:                                   "InvalidRules"
            case .rulesNotSatisfied:                              "RulesNotSatisfied"
            case .descriptionModerated:                           "DescriptionModerated"
            case .unknown, .transportFailure, .cancelled, .rejected: "Network"
            }
        case let error as ErrorEditChat:
            switch error {
            case .denied:                                         "Denied"
            case .notFound:                                       "NotFound"
            case .titleModerated:                                 "TitleModerated"
            case .pictureBlobNotAccepted:                         "PictureBlobNotAccepted"
            case .coverPictureBlobNotAccepted:                    "CoverPictureBlobNotAccepted"
            case .descriptionModerated:                           "DescriptionModerated"
            case .invalidRules:                                   "InvalidRules"
            case .rulesNotSatisfied:                              "RulesNotSatisfied"
            case .unknown, .transportFailure, .cancelled, .rejected: "Network"
            }
        case let error as ErrorJoinChat:
            switch error {
            case .denied:                                         "Denied"
            case .notFound:                                       "NotFound"
            case .rulesNotSatisfied:                              "RulesNotSatisfied"
            case .banned:                                         "Banned"
            case .inviteNotFound:                                 "InviteNotFound"
            case .inviteExhausted:                                "InviteExhausted"
            case .inviteExpired:                                  "InviteExpired"
            case .inviteRevoked:                                  "InviteRevoked"
            case .ok, .unknown, .transportFailure, .cancelled, .rejected: "Network"
            }
        case let error as ErrorLeaveChat:
            switch error {
            case .denied:                                         "Denied"
            case .notFound:                                       "NotFound"
            case .ok, .unknown, .transportFailure, .cancelled, .rejected: "Network"
            }
        case let error as ErrorMuteChat:
            switch error {
            case .denied:                                         "Denied"
            case .notFound:                                       "NotFound"
            case .ok, .unknown, .transportFailure, .cancelled, .rejected: "Network"
            }
        case let error as ErrorUnmuteChat:
            switch error {
            case .denied:                                         "Denied"
            case .notFound:                                       "NotFound"
            case .ok, .unknown, .transportFailure, .cancelled, .rejected: "Network"
            }
        case let error as ErrorCreateInvite:
            switch error {
            case .denied:                                         "Denied"
            case .notFound:                                       "NotFound"
            case .invalidExpiresAt:                               "InvalidExpiresAt"
            case .tooManyInvites:                                 "TooManyInvites"
            case .invalidSignature:                               "InvalidSignature"
            case .ok, .unknown, .transportFailure, .cancelled, .rejected: "Network"
            }
        case let error as ErrorRevokeInvite:
            switch error {
            case .denied:                                         "Denied"
            case .notFound:                                       "NotFound"
            case .ok, .unknown, .transportFailure, .cancelled, .rejected: "Network"
            }
        case let error as ErrorEnterLobby:
            switch error {
            case .denied:                                         "Denied"
            case .notFound:                                       "NotFound"
            case .alreadyMember:                                  "AlreadyMember"
            case .lobbyFull:                                      "LobbyFull"
            case .tooManyLobbies:                                 "TooManyLobbies"
            case .banned:                                         "Banned"
            case .ok, .unknown, .transportFailure, .cancelled, .rejected: "Network"
            }
        case let error as ErrorAdmitLobbyMember:
            switch error {
            case .denied:                                         "Denied"
            case .notFound:                                       "NotFound"
            case .notInLobby:                                     "NotInLobby"
            case .ok, .unknown, .transportFailure, .cancelled, .rejected: "Network"
            }
        case let error as ErrorDenyLobbyMember:
            switch error {
            case .denied:                                         "Denied"
            case .notFound:                                       "NotFound"
            case .ok, .unknown, .transportFailure, .cancelled, .rejected: "Network"
            }
        case let error as ErrorSilenceUser:
            switch error {
            case .denied:                                         "Denied"
            case .notFound:                                       "NotFound"
            case .cannotRestrictCreator:                          "CannotRestrictCreator"
            case .ok, .unknown, .transportFailure, .cancelled, .rejected: "Network"
            }
        case let error as ErrorBanUser:
            switch error {
            case .denied:                                         "Denied"
            case .notFound:                                       "NotFound"
            case .cannotRestrictCreator:                          "CannotRestrictCreator"
            case .ok, .unknown, .transportFailure, .cancelled, .rejected: "Network"
            }
        default:
            "Network"
        }
    }
}

extension GroupInviteLanding.JoinResult {
    /// The `Error` value `Group: Joined` sends for this result, or nil for a join that went through.
    var analyticsError: String? {
        switch self {
        case .joined:    nil
        case .dead:      "Dead"
        case .notFound:  "NotFound"
        case .groupGone: "GroupGone"
        case .banned:    "Banned"
        case .refused:   "Refused"
        case .failed:    "Failed"
        }
    }
}

extension SilenceDuration {
    /// The shared contract's `Duration` for this choice.
    var shared: SharedCoreKit.SilenceDuration {
        switch self {
        case .oneHour:    .oneHour
        case .eightHours: .eightHours
        case .oneWeek:    .oneWeek
        case .forever:    .forever
        }
    }
}

private extension EventState {
    /// `Success` when there was no error.
    static func from(_ error: Error?) -> EventState {
        error == nil ? .success : .failure
    }
}

extension Optional where Wrapped == ConversationRules {
    /// The `Gate Mint` property: the one mint the listener balance rule names, or nil when the
    /// group has no token gate — no rule, or a rule every holding counts toward.
    var gateMint: PublicKey? {
        for case .minimumBalance(let requirement) in self?.listener ?? [] {
            return requirement.mints.count == 1 ? requirement.mints[0] : nil
        }
        return nil
    }
}

private extension Optional where Wrapped == ConversationType {
    /// The `Chat Type` property value, shared verbatim with Android.
    var analyticsValue: String {
        switch self {
        case .contactDm: "Contact"
        case .tipDm:     "Tip"
        case .group:     "Group"
        case .none:      "Unknown"
        }
    }

    /// The shared contract's `Chat Type`, which names the same four values.
    var sharedChatType: ChatType {
        switch self {
        case .contactDm: .contact
        case .tipDm:     .tip
        case .group:     .group
        case .none:      .unknown
        }
    }
}

// MARK: - Community Chat -

extension Analytics {
    /// `JoinChat` returned for a join from a Community Chat's gate; `error` is nil on success.
    static func communityChatJoined(
        error: Error?,
        memberCount: UInt64,
        gateMint: PublicKey?,
        chatID: ConversationID? = nil
    ) {
        track(CommunityChatEvents.shared.joined(
            state: .from(error),
            error: error.map(chatResult),
            memberCount: Int32(clamping: memberCount),
            gateMint: gateMint?.base58,
            chatId: chatID?.data.hexString()
        ))
    }
}

// MARK: - Add Money -

extension Analytics {
    static func addMoneyOpened(source: AddMoneySource) {
        track(AddMoneyEvents.shared.opened(source: source.shared))
    }

    static func addMoneyMethodSelected(method: DepositMethod) {
        track(AddMoneyEvents.shared.methodSelected(method: method.shared))
    }

    static func addMoneyAmountConfirmed(method: DepositMethod, exchangedFiat: ExchangedFiat) {
        track(AddMoneyEvents.shared.amountConfirmed(method: method.shared, amount: exchangedFiat.analyticsAmount))
    }

    static func addMoneyPaymentInvoked(method: DepositMethod, exchangedFiat: ExchangedFiat) {
        track(AddMoneyEvents.shared.paymentInvoked(method: method.shared, amount: exchangedFiat.analyticsAmount))
    }

    static func addMoneyAddressCopied(mint: PublicKey) {
        track(AddMoneyEvents.shared.addressCopied(mint: mint.base58))
    }

    /// The Add Money outcome. A nil `exchangedFiat` sends no amount, as Android does for a
    /// Phantom failure.
    /// `phases` carries the Coinbase purchase's phase durations and is nil for every other method.
    static func addMoney(
        method: DepositMethod,
        exchangedFiat: ExchangedFiat?,
        successful: Bool,
        error: Error?,
        phases: AddMoneyPhases? = nil
    ) {
        track(
            AddMoneyEvents.shared.result(
                method: method.shared,
                state: successful ? .success : .failure,
                amount: exchangedFiat?.analyticsAmount,
                error: nil,
                orderTimeMillis: phases?.order.map(KotlinLong.init(longLong:)),
                paymentTimeMillis: phases?.payment.map(KotlinLong.init(longLong:)),
                coinbaseTimeMillis: phases?.coinbase.map(KotlinLong.init(longLong:)),
                depositTimeMillis: phases?.deposit.map(KotlinLong.init(longLong:)),
                swapTimeMillis: phases?.swap.map(KotlinLong.init(longLong:)),
                creditTimeMillis: phases?.credit.map(KotlinLong.init(longLong:)),
                totalTimeMillis: phases.map { KotlinLong(longLong: $0.total) }
            ),
            error: error
        )
    }
}

extension DepositMethod {
    /// The shared contract's method.
    var shared: SharedCoreKit.AddMoneyMethod {
        switch self {
        case .coinbase:    .coinbase
        case .phantom:     .phantom
        case .otherWallet: .otherWallet
        }
    }
}

// MARK: - Wallet -

extension Analytics {
    /// Phantom returned a connected session. Phantom is the only wallet iOS connects.
    static func walletConnected() {
        track(WalletEvents.shared.connect(provider: .phantom))
    }

    /// The user rejected a Phantom request (code 4001). Other wallet errors are not a cancel.
    static func walletCancelled() {
        track(WalletEvents.shared.cancel(provider: .phantom))
    }

    /// A transaction Phantom signed was refused when sent to the chain. An expired blockhash
    /// is not counted, as on Android.
    static func walletTransactionsFailed() {
        track(WalletEvents.shared.transactionsFailed(provider: .phantom))
    }

    /// A deposit sent to Phantom for signing. `amount` is the USDC being swapped, in USD.
    static func walletRequestAmount(amount: FiatAmount) {
        track(WalletEvents.shared.requestAmount(provider: .phantom, amount: amount.analyticsAmount))
    }
}

// MARK: - Token Info -

extension Analytics {
    static func tokenInfoOpened(from event: TokenInfoEvent, mint: PublicKey) {
        switch event {
        case .openedFromDeeplink:
            track(TokenInfoEvents.shared.opened(source: .deeplink, mint: mint.base58))
        case .openedFromWallet:
            track(TokenInfoEvents.shared.opened(source: .wallet, mint: mint.base58))
        case .openedFromDiscovery:
            track(TokenInfoEvents.shared.opened(source: .discovery, mint: mint.base58))
        case .openedFromSearch:
            track(TokenInfoEvents.shared.opened(source: .search, mint: mint.base58))
        case .openedFromChat:
            track(TokenInfoEvents.shared.opened(source: .chat, mint: mint.base58))
        case .openedFromGive:
            track(TokenInfoEvents.shared.opened(source: .give, mint: mint.base58))
        case .openedFromSend:
            track(TokenInfoEvents.shared.opened(source: .send, mint: mint.base58))
        }
    }

    /// An action tile on Currency Info was tapped, before anything opens.
    static func tokenInfoTileTapped(tile: CurrencyInfoActions.Tile, mint: PublicKey) {
        track(TokenInfoEvents.shared.tileTapped(tile: tile.shared, mint: mint.base58))
    }

    /// A row of the More sheet was picked and is about to run.
    static func tokenInfoMoreOptionPicked(row: CurrencyInfoActions.MoreRow, mint: PublicKey) {
        track(TokenInfoEvents.shared.moreOptionPicked(option: row.shared, mint: mint.base58))
    }

    /// A community chat was tapped on Currency Info or its View All list.
    static func tokenInfoCommunityChatTapped(mint: PublicKey) {
        track(TokenInfoEvents.shared.communityChatTapped(mint: mint.base58))
    }
}

extension CurrencyInfoActions.Tile {
    /// The shared contract's tile.
    var shared: CurrencyInfoTile {
        switch self {
        case .send:         .send
        case .buy:          .buy
        case .buyIn:        .buyIn
        case .transactions: .transactions
        case .more:         .more
        }
    }
}

extension CurrencyInfoActions.MoreRow {
    /// The shared contract's More option.
    var shared: CurrencyInfoMoreOption {
        switch self {
        case .convert:  .convert
        case .withdraw: .withdraw
        case .deposit:  .deposit
        }
    }
}

// MARK: - Search -

extension Analytics {
    /// The Chats search screen was shown.
    static func searchOpened() {
        track(SearchEvents.shared.opened())
    }

    /// A search result row was tapped, at the tap.
    static func searchResultTapped(_ type: SearchResultType) {
        track(SearchEvents.shared.resultTapped(resultType: type))
    }
}

// MARK: - Payment Requests -

extension Analytics {
    /// `CreateRequest` returned, once per confirm. `amount` is the request's total (omitted for
    /// open group collections, which have no fixed total), and `payerCount` is the people asked,
    /// the creator excluded: 0 for a group collection, 1 for a DM request. `error` is nil on
    /// success.
    static func paymentRequestCreated(
        payerCount: Int,
        amount: FiatAmount?,
        error: Error?,
        requestID: PaymentRequestID? = nil,
        chatID: ConversationID? = nil,
        chat: ChatKind? = nil
    ) {
        track(
            PaymentRequestEvents.shared.created(
                payerCount: Int32(clamping: payerCount),
                state: .from(error),
                amount: amount?.analyticsAmount,
                error: nil,
                requestId: requestID?.data.hexString(),
                chatId: chatID?.data.hexString(),
                chat: chat
            ),
            error: error
        )
    }

    /// A payer submitted a payment into a payment request, on success or failure.
    static func paymentRequestPaid(
        requestID: PaymentRequestID,
        requesterID: UserID,
        chatID: ConversationID,
        chat: ChatKind,
        exchangedFiat: ExchangedFiat,
        error: Error?
    ) {
        track(
            PaymentRequestEvents.shared.paid(
                requestId: requestID.data.hexString(),
                requesterId: requesterID.data.hexString(),
                chatId: chatID.data.hexString(),
                chat: chat,
                state: .from(error),
                amount: exchangedFiat.analyticsAmount,
                error: nil
            ),
            error: error
        )
    }

    /// The creator closed a request early and the call returned. `error` is nil on success.
    static func paymentRequestClosed(error: Error?) {
        track(PaymentRequestEvents.shared.closed(state: .from(error), error: nil), error: error)
    }
}

// MARK: - Group Sends -

extension Analytics {
    /// A Group Send submitted to one or more members of a group, on success or failure.
    static func groupSendSent(
        recipientCount: Int,
        groupSendID: PublicKey?,
        chatID: ConversationID,
        chat: ChatKind,
        exchangedFiat: ExchangedFiat,
        error: Error?
    ) {
        track(
            GroupSendEvents.shared.sent(
                recipientCount: Int32(clamping: recipientCount),
                groupSendId: groupSendID?.data.hexString(),
                chatId: chatID.data.hexString(),
                chat: chat,
                state: .from(error),
                amount: exchangedFiat.analyticsAmount,
                error: nil
            ),
            error: error
        )
    }

    /// One row per person paid by a successful Group Send. Never sent on failure.
    static func groupSendRecipientPaid(
        recipientID: UserID,
        groupSendID: PublicKey,
        chatID: ConversationID,
        exchangedFiat: ExchangedFiat
    ) {
        track(
            GroupSendEvents.shared.recipientPaid(
                recipientId: recipientID.data.hexString(),
                groupSendId: groupSendID.data.hexString(),
                chatId: chatID.data.hexString(),
                amount: exchangedFiat.analyticsAmount
            )
        )
    }
}

// MARK: - DM Sends -

extension Analytics {
    /// Someone sent money to the other person in a DM (or returned an opening payment with
    /// `sendBack: true`), on success or failure.
    static func dmSendSent(
        recipientID: UserID,
        chatID: ConversationID,
        sendBack: Bool,
        exchangedFiat: ExchangedFiat,
        error: Error?,
        alreadyReturned: Bool = false
    ) {
        track(
            DMSendEvents.shared.sent(
                recipientId: recipientID.data.hexString(),
                chatId: chatID.data.hexString(),
                sendBack: sendBack,
                state: alreadyReturned ? .failure : .from(error),
                amount: exchangedFiat.analyticsAmount,
                error: alreadyReturned ? "Already Returned" : nil
            ),
            error: alreadyReturned ? nil : error
        )
    }
}

// Kotlin/Native enum entries are immutable singletons.
extension GroupInviteSource: @retroactive @unchecked Sendable {}

// MARK: - Token Transactions -

extension Analytics {
    /// A buy submitted, sent as `Token Purchase With {method}`. `mint` is the token bought and
    /// `amount` the net purchase in the user's currency, as Android sends it. `error` is nil
    /// when the submit succeeded.
    static func tokenPurchase(method: SharedCoreKit.PurchaseMethod, mint: PublicKey, amount: FiatAmount, error: Error?) {
        track(
            SwapEvents.shared.purchase(method: method, mint: mint.base58, amount: amount.analyticsAmount, error: nil),
            error: error
        )
    }

    /// A sell or convert submitted, sent as `Token Sell`. `mint` is the token sold, `amount` the
    /// net amount and `fee` the fee, both in the user's currency, as Android sends them.
    static func tokenSell(mint: PublicKey, amount: FiatAmount, fee: FiatAmount, error: Error?) {
        track(
            SwapEvents.shared.sell(mint: mint.base58, amount: amount.analyticsAmount, fee: fee.doubleValue, error: nil),
            error: error
        )
    }

}

// MARK: - Currency Launch -

extension Analytics {
    /// `Mint` is the launched currency; `Payment Mint` is the token that paid
    /// the launch cost.
    static func currencyLaunch(method: LaunchMethod, launchedMint: PublicKey, paymentMint: PublicKey, exchangedFiat: ExchangedFiat, successful: Bool, error: Error? = nil) {
        track(
            CurrencyLaunchEvents.shared.launched(
                method: method,
                state: successful ? .success : .failure,
                mint: launchedMint.base58,
                paymentMint: paymentMint.base58,
                fiat: exchangedFiat.nativeAmount.doubleValue,
                currency: exchangedFiat.currencyRate.currency.rawValue,
                error: nil
            ),
            error: error
        )
    }
}

// MARK: - Deeplinks -

extension Analytics {
    static func deeplinkOpened(url: URL) {
        track(DeeplinkEvents.shared.open(url: url.sanitizedForAnalytics))
    }

    static func deeplinkParsed(action: DeepLinkAction?, url: URL) {
        var properties: [Property: AnalyticsValue] = [:]

        if let action {
            properties[.type] = action.kind.analyticsName
        } else {
            properties[.error] = "Failed to parse deeplink => \(url.sanitizedForAnalytics)"
        }

        track(event: DeeplinkEvent.parse, properties: properties)
    }

    /// A scanned QR code that isn't a Flipcash link, as Android's scanner reports it. Query and
    /// fragment are stripped, so no token or key in them reaches analytics.
    static func deeplinkParseFailed(url: URL) {
        track(DeeplinkEvents.shared.parseFailed(url: url.sanitizedForAnalytics))
    }

    static func deeplinkRouted(kind: DeepLinkAction.Kind, error: Error? = nil) {
        track(
            event: DeeplinkEvent.routed,
            properties: [.type: kind.analyticsName],
            error: error
        )
    }
}

// MARK: - Definitions -

extension Analytics {
    enum Property: String {

        case grabTime          = "Grab Time"

        case state             = "State"
        case method            = "Method"
        case quarks            = "Quarks"
        case mint              = "Mint"
        case paymentMint       = "Payment Mint"
        case tokenSymbol       = "Token Symbol"
        case paymentTokenSymbol = "Payment Token Symbol"
        case fiat              = "Fiat"
        case currency          = "Currency"
        case fx                = "Exchange Rate"

        case type              = "Type"
        case chatType          = "Chat Type"
        case error             = "Error"

        case title             = "Title"
        case message           = "Message"
        case screen            = "Screen"
        case callSite          = "Call Site"
    }
}

private extension String {
    static let success  = "Success"
    static let failure  = "Failure"
}

extension Decimal {
    var analyticsValue: Double {
        doubleValue
    }
}

extension UInt64 {
    var analyticsValue: UInt {
        UInt(self)
    }
}
