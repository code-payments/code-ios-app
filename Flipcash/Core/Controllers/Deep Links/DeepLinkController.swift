//
//  DeepLinkController.swift
//  Code
//
//  Created by Dima Bart on 2023-04-14.
//

import Foundation
import UIKit
import FlipcashCore

private let logger = Logger(label: "flipcash.deeplink")

/// Where a URL entered the app, which decides whether opening a group counts as following an invite.
enum DeepLinkOrigin {
    /// A tapped link: a universal link, a custom-scheme open, or a link in a chat message.
    case link
    /// A scanned QR code, from the camera or a still image.
    case qr
    /// A push notification tap.
    case push
    /// A home-screen quick action.
    case shortcut
    /// A continued user activity: Spotlight, Handoff, or a Siri suggestion.
    case activity
}

final class DeepLinkController {

    private let sessionAuthenticator: SessionAuthenticator

    private var inFlightDeepLinks: Set<URL> = []

    /// How long a URL stays deduped after its action finishes.
    private let repeatWindow: Duration

    // MARK: - Init -

    init(sessionAuthenticator: SessionAuthenticator, repeatWindow: Duration = .seconds(5)) {
        self.sessionAuthenticator = sessionAuthenticator
        self.repeatWindow = repeatWindow
    }

    // MARK: - Open -

    /// The canonical deep-link entry: dedups opens of the same URL within a short window, records
    /// analytics, and executes the parsed action. Returns false when the URL parses to no action.
    /// `sourceChat` is the chat the link was tapped in, which a message link offers a way back to.
    @discardableResult
    func open(_ url: URL, origin: DeepLinkOrigin = .link, sourceChat: ConversationID? = nil) -> Bool {
        // Drop duplicate deliveries: a second claim is rejected server-side as
        // stale state and surfaces as a false error after the first succeeded.
        // A scene link can arrive twice — once from `SceneDelegate`, and
        // again from SwiftUI's `onOpenURL` when it forwards the link, which can
        // land after the first action has finished — so the URL stays held for
        // `repeatWindow` past completion, not just while in flight.
        guard inFlightDeepLinks.insert(url).inserted else {
            logger.info("Ignoring duplicate deep link", metadata: ["url": "\(url.sanitizedForAnalytics)"])
            return true
        }

        Analytics.deeplinkOpened(url: url)
        var action = handle(open: url)
        action?.origin = origin
        action?.sourceChat = sourceChat
        // Only record a parse result for URLs that resolve to an action. Chat links now route through
        // here too, and most are ordinary web URLs — logging every non-match as a "failed to parse"
        // error would bury genuine deep-link parse failures in expected noise.
        if let action {
            Analytics.deeplinkParsed(action: action, url: url)
            // Every action below reroutes what's on screen, and a link can land
            // while a text field elsewhere still holds focus — most often a chat
            // composer the user left focused. Take the keyboard down before any
            // of it runs. A one-shot, so a destination that focuses a field of
            // its own on appear still gets its keyboard: that ask comes after
            // this. It does not survive the first-responder restore that scene
            // activation performs, which is why the tipcard path additionally bars
            // the keyboard for a window (see `KeyboardSuppressor`).
            KeyboardSuppressor.lower()
        }

        Task {
            try? await action?.executeAction()
            try? await Task.sleep(for: repeatWindow)
            self.inFlightDeepLinks.remove(url)
        }

        return action != nil
    }

    // MARK: - Handle -

    func handle(open url: URL) -> DeepLinkAction? {
        
        if let container = sessionAuthenticator.loggedInContainer {
            container.walletConnection.didReceiveURL(url: url)
        }

        #if DEBUG
        // The scripted UI test's sign-in. Outside scripted mode it names no action.
        if url == ScriptedMode.loginTriggerURL {
            return ScriptedMode.loginMnemonic(for: url).map { action(.accessKey($0)) }
        }
        // The scripted UI test's way into Withdraw v2, which Money doesn't link to yet.
        if url == ScriptedWithdraw.triggerURL {
            ScriptedWithdraw.shared.present(isSignedIn: sessionAuthenticator.loggedInContainer != nil)
            return nil
        }
        #endif

        // Handle jump subdomains by forwarding the underlying
        // URL to the correct handler. Don't perform any
        // other action on jump subdomains.
        if let jumpURL = Route.unwrappingJump(url) {
            logger.info("Jumping to", metadata: ["url": "\(jumpURL.sanitizedForAnalytics)"])
            return handle(open: jumpURL)
        }
        
        // Not every URL that reaches here came through the associated-domains entitlement: a
        // tapped chat link and a scanned QR code both arrive at this method, and `Route` matches
        // on path alone, so `discord.gg/<invite>` would name a tipcard and `<anything>/login#e=…`
        // an account switch. Only our own hosts get to name an action; everything else resolves to
        // nil, which is what tells the chat screen to open the link externally instead.
        guard Route.isFlipcashLink(url) else {
            return nil
        }

        // Resume handling URLs
        
        guard let route = Route(url: url) else {
            return nil
        }
        
        logger.debug("Deep link", metadata: ["url": "\(url.sanitizedForAnalytics)"])
        
        switch route.path {
        case .login:
            
            if
                let entropy = route.fragments[.entropy],
                let mnemonic = MnemonicPhrase(base58EncodedEntropy: entropy.value)
            {
                return action(.accessKey(mnemonic))
            }
            
        case .cash:
            
            if
                let entropy = route.fragments[.entropy],
                let mnemonic = MnemonicPhrase(base58EncodedEntropy: entropy.value)
            {
                return action(.receiveCashLink(mnemonic))
            }
            
        case .verifyEmail:
            if
                let code = route.properties["code"],
                let email = route.properties["email"]
            {
                var clientData: String? = route.properties["clientData"]
                if let c = clientData, c.isEmpty {
                    clientData = nil
                }
                
                return action(.verifyEmail(
                    .init(
                        email: email,
                        code: code,
                        clientData: clientData
                    )
                ))
            }
            
        case .token(let mint):
            return action(.currencyInfo(mint))

        case .chat(let conversationID):
            return action(.chat(conversationID))

        case .chatSendCash(let conversationID):
            return action(.chatSendCash(conversationID))

        case .chatMessage(let conversationID, let messageID):
            return action(.chatMessage(conversationID, messageID))

        case .groupInvite(let secret):
            return action(.groupInvite(secret))

        case .invalidGroupInvite:
            return action(.groupInvite(nil))

        case .tip(let userID):
            return action(.tip(userID))

        case .profile(let userID):
            return action(.profile(.userID(userID)))

        case .username(let username):
            return action(.profile(.username(username)))

        case .give:
            return action(.openSheet(.give))

        case .balance:
            return action(.wallet)

        case .tab(let tab):
            return action(.tab(tab))

        case .discover:
            return action(.discoverCurrencies)

        case .unknown:
            break
        }

        return nil
    }
    
    private func action(_ kind: DeepLinkAction.Kind) -> DeepLinkAction {
        DeepLinkAction(kind: kind, sessionAuthenticator: sessionAuthenticator)
    }
}

struct DeepLinkAction {

    let kind: Kind

    /// Where the URL that produced this action entered the app.
    var origin: DeepLinkOrigin = .link

    /// The chat the link was tapped in, or nil when it came from outside a chat.
    var sourceChat: ConversationID?
    
    private let sessionAuthenticator: SessionAuthenticator
    
    // MARK: - Init -
    
    init(kind: Kind, sessionAuthenticator: SessionAuthenticator) {
        self.kind = kind
        self.sessionAuthenticator = sessionAuthenticator
    }
    
    // MARK: - Execute -

    /// Routes a chat id to its surface. Tip DMs and group chats are navigable — contact DMs
    /// are no longer surfaced in the app. The push payload carries no type, so
    /// the controller resolves it, hydrating an id the feed doesn't know yet
    /// (e.g. a first-ever tip's push) so the routed screen finds it populated.
    ///
    /// `GetGroupChatFeed` carries only the groups the user has joined, so for a group they have not
    /// joined this link is the only way in — and the screen it lands on is the one that offers the join.
    ///
    /// `landing` names the message a message link points at; the transcript opens on it.
    static func routeChat(
        _ conversationID: ConversationID,
        landing: MessageLanding? = nil,
        request: PaymentRequestID? = nil,
        origin: DeepLinkOrigin,
        in container: SessionContainer
    ) async {
        let conversation = await container.conversationController.hydratedConversation(withID: conversationID)

        let isPrivateOutsider = conversation.map {
            $0.isPrivate && !container.conversationController.isMember(of: $0)
        } ?? false
        guard let destination = chatDestination(
            for: conversation?.type,
            isPrivateOutsider: isPrivateOutsider,
            conversationID: conversationID,
            landing: landing,
            request: request
        ) else {
            logger.info("Ignoring non-tip chat deeplink", metadata: [
                "conversationID": "\(conversationID)",
            ])
            return
        }

        // A push or a Spotlight tap reopens a group the user is already in; only a link or a
        // scanned code is someone arriving from an invite.
        if conversation?.type == .group, let source = origin.groupInviteSource {
            Analytics.groupInviteFollowed(source: source)
        }

        // A message link tapped in another chat goes on top of it, so the back chip and the back
        // chevron return to that chat where the reader left it.
        let router = container.appRouter
        if case .chatMessage(let id, var landing) = destination, landing.returnTo != nil, router.canNavigateOver(destination) {
            landing.isOverReturnChat = true
            router.push(.chatMessage(id, landing))
        } else {
            router.navigate(to: destination)
        }
    }

    /// The screen a chat id opens, or nil when it isn't one the app surfaces.
    ///
    /// A group routes to the same transcript a tip DM does whether or not the viewer is a member:
    /// the screen gates itself, so an invite link and a push tap land on one destination. The
    /// exception is a private group the viewer isn't in, which has no chat they can read; it opens
    /// the profile, where they ask to join, and a message link into it lands there too.
    static func chatDestination(
        for type: ConversationType?,
        isPrivateOutsider: Bool = false,
        conversationID: ConversationID,
        landing: MessageLanding? = nil,
        request: PaymentRequestID? = nil
    ) -> AppRouter.Destination? {
        switch type {
        case .group where isPrivateOutsider:
            return .chatProfile(conversationID, origin: .featuredGroup)
        case .tipDm, .group:
            if let landing {
                return .chatMessage(conversationID, landing)
            }
            if let request {
                return .chatRequest(conversationID, request)
            }
            return .tipConversation(conversationID)
        case .contactDm, nil:
            return nil
        }
    }

    /// Whether a person link names the viewer, answerable without a lookup only when the id or the
    /// handle is already known locally. A link to the viewer opens their own profile, the same as
    /// scanning their own code.
    static func isOwnLink(
        _ identifier: ProfileIdentifier,
        selfUserID: UserID,
        selfUsername: Username?
    ) -> Bool {
        switch identifier {
        case .userID(let userID):     userID == selfUserID
        case .username(let username): username == selfUsername
        }
    }

    /// Opens the person a link names: their profile, or their tip card when the link was scanned,
    /// since a printed code is there to be paid.
    ///
    /// An id is looked up like a handle, so a link to an id nobody owns reads as an error rather
    /// than as a profile with no one behind it.
    private static func routeProfile(_ identifier: ProfileIdentifier, origin: DeepLinkOrigin, in container: SessionContainer) async {
        let session = container.session
        let isScan = origin == .qr

        if isOwnLink(identifier, selfUserID: session.userID, selfUsername: session.profile?.username) {
            container.appRouter.showOwnTipCard()
            return
        }

        // `TipFlow` looks the id up itself and owns its failure dialog.
        if isScan, case .userID(let userID) = identifier {
            container.tipFlow.begin(userID: userID)
            return
        }

        let lookup = await lookUpPerson(identifier, in: container)
        if case .failure(let error) = lookup {
            logger.error("Failed to resolve profile link", metadata: [
                "recipient": "\(identifier)",
                "error": "\(error)",
            ])
            ErrorReporting.captureError(error, reason: "Failed to resolve profile link")
        }

        switch MentionDestination.destination(for: lookup, counterpart: nil, origin: .deeplink) {
        case .ownTipCard:
            container.appRouter.showOwnTipCard()
        case .profile(let userID, let profileOrigin):
            if isScan {
                container.tipFlow.begin(userID: userID)
            } else {
                // The screen reads this rather than asking again; see `UserProfileOrigin.arrivesFetched`.
                if case .success(let facts) = lookup {
                    session.cacheUserProfile(facts.profile, for: userID)
                }
                container.appRouter.navigateOver(.userProfile(userID, origin: profileOrigin))
            }
        case .noSuchAccount:
            // Only a handle has a name to say nobody claimed; an id nobody owns is a bad link.
            guard case .username(let username) = identifier else {
                showLookupFailed(isScan: isScan, on: session)
                return
            }
            session.dialogItem = .info(
                title: "No Such Account",
                subtitle: "Nobody has claimed \(username.handle)"
            )
        case .lookupFailed:
            showLookupFailed(isScan: isScan, on: session)
        }
    }

    private static func showLookupFailed(isScan: Bool, on session: Session) {
        session.showConnectionFailure(.error(
            title: isScan ? "Couldn't Open Profile Card" : "Couldn't Open Profile",
            subtitle: "Please check your connection and try again"
        ))
    }

    /// Looks a person up through the same memo a person card or a tapped mention uses.
    ///
    /// A link followed on a cold foreground races the gRPC channel coming up, so a transport
    /// failure is retried before it becomes a dialog; nobody owning the link is the settled answer
    /// and is not.
    private static func lookUpPerson(_ identifier: ProfileIdentifier, in container: SessionContainer) async -> Result<UserLinkFacts, any Error> {
        let feed = container.linkCardFeed
        let identity: LinkCard.User.Identity = switch identifier {
        case .userID(let userID):     .userID(userID)
        case .username(let username): .username(username)
        }
        do {
            let facts = try await Task.retry(
                maxAttempts: 3,
                delay: .milliseconds(500),
                shouldRetry: { error in (error as? ErrorFetchProfile)?.isRetryable ?? false }
            ) {
                try await feed.person(identity).get()
            }
            return .success(facts)
        } catch {
            return .failure(error)
        }
    }

    func executeAction() async throws {
        logger.info("Executing deep link action", metadata: ["kind": "\(kind.analyticsName)"])

        switch kind {
        case .accessKey(let mnemonic):
            if let sessionContainer = sessionAuthenticator.loggedInContainer {
                guard mnemonic != sessionContainer.session.keyAccount.mnemonic else {
                    return
                }

                sessionContainer.session.attemptLogin(with: mnemonic) {
                    sessionAuthenticator.switchAccount(to: mnemonic)
                }

            } else {
                sessionAuthenticator.switchAccount(to: mnemonic)
            }

        case .receiveCashLink(let mnemonic):
            if let container = sessionAuthenticator.loggedInContainer {
                Analytics.deeplinkRouted(kind: kind)
                container.session.receiveCashLink(mnemonic: mnemonic)
            }

        case .verifyEmail(let description):
            if let container = sessionAuthenticator.loggedInContainer {
                container.onrampDeeplinkInbox.pendingEmailVerification = description
            }

        case .currencyInfo(let mint):
            if let container = sessionAuthenticator.loggedInContainer {
                Analytics.deeplinkRouted(kind: kind)
                // The wallet opens the token as its expanded card, so a link
                // lands exactly where tapping the card would — same chrome, same
                // dismissal. Pushing it instead gives a screen with a back
                // chevron that belongs to a stack the user never navigated.
                let router = container.appRouter
                router.setPath([], on: .balance)
                router.requestedTab = .wallet
                router.requestedCardMint = mint
            }

        case .chat(let conversationID):
            if let container = sessionAuthenticator.loggedInContainer {
                Analytics.deeplinkRouted(kind: kind)
                await Self.routeChat(conversationID, origin: origin, in: container)
            }

        case .chatMessage(let conversationID, let messageID):
            if let container = sessionAuthenticator.loggedInContainer {
                Analytics.deeplinkRouted(kind: kind)
                // A link back into the chat it was tapped in has nothing to return to.
                let returnTo = sourceChat == conversationID ? nil : sourceChat
                await Self.routeChat(
                    conversationID,
                    landing: MessageLanding(messageID: messageID, returnTo: returnTo),
                    origin: origin,
                    in: container
                )
            }

        case .groupInvite(let secret):
            if let container = sessionAuthenticator.loggedInContainer {
                Analytics.deeplinkRouted(kind: kind)
                let source = origin.groupInviteSource
                if let source {
                    Analytics.groupInviteFollowed(source: source)
                }
                container.appRouter.navigate(to: .groupInvite(secret, source: source))
            }

        case .chatSendCash(let conversationID):
            if let container = sessionAuthenticator.loggedInContainer {
                // Only tip DMs take the Send Cash action; contact/phone sends are no longer
                // surfaced, and a group push carries Reply alone (`ChatNotificationCategory`).
                guard let target = SendTarget(
                    conversation: await container.conversationController.hydratedConversation(withID: conversationID),
                    dmChatID: conversationID.data,
                    selfUserID: container.session.userID
                ), case .tip = target else { return }

                Analytics.deeplinkRouted(kind: kind)
                // Open the Send Cash amount entry directly as the sheet — one
                // animation, no chat behind it. Dismissing returns to where the
                // user was (the chat itself is reachable via the chat deeplink).
                container.appRouter.present(.sendAmount(target))
            }

        case .tip(let userID):
            if let container = sessionAuthenticator.loggedInContainer {
                Analytics.deeplinkRouted(kind: kind)
                // `begin` owns the own-id case: a self link lands on the user's
                // own profile rather than starting a tip.
                container.tipFlow.begin(userID: userID)
            }

        case .profile(let identifier):
            if let container = sessionAuthenticator.loggedInContainer {
                Analytics.deeplinkRouted(kind: kind)
                await Self.routeProfile(identifier, origin: origin, in: container)
            }

        case .wallet:
            if let container = sessionAuthenticator.loggedInContainer {
                Analytics.deeplinkRouted(kind: kind)
                // `flipcash://balance` means "show me the wallet" — bring the tab
                // forward at its root rather than pushing anything onto it.
                container.appRouter.showTab(.wallet)
            }

        case .tab(let tab):
            if let container = sessionAuthenticator.loggedInContainer {
                Analytics.deeplinkRouted(kind: kind)
                container.appRouter.showTab(tab)
            }

        case .discoverCurrencies:
            if let container = sessionAuthenticator.loggedInContainer {
                Analytics.deeplinkRouted(kind: kind)
                // Discover is a push from the wallet, the same as its tile.
                container.appRouter.navigate(to: .discoverCurrencies)
            }

        case .openSheet(let sheet):
            if let container = sessionAuthenticator.loggedInContainer {
                Analytics.deeplinkRouted(kind: kind)
                if sheet == .give {
                    let rate = container.ratesController.rateForBalanceCurrency()
                    let gate = giveCashGate(session: container.session, rate: rate)
                    if let dialog = gate.blockingDialog(router: container.appRouter, addMoneySource: .giveShortfall) {
                        container.session.dialogItem = dialog
                        return
                    }
                }
                container.appRouter.present(sheet)
            }
        }
    }
}

// MARK: - Kind -

extension DeepLinkAction {
    enum Kind {
        case accessKey(MnemonicPhrase)
        case receiveCashLink(MnemonicPhrase)
        case verifyEmail(VerificationDescription)
        case currencyInfo(PublicKey)
        case chat(ConversationID)
        case chatSendCash(ConversationID)
        /// One message in a chat: the chat, opened on that message.
        case chatMessage(ConversationID, MessageID)
        /// The preview of the group an invite link admits to; nil when the link holds no usable
        /// secret, which shows as a link that matches no invite.
        case groupInvite(InviteLinkSecret?)
        /// The tipcard for the legacy `/tip/<userId>` link.
        case tip(UserID)
        /// The profile a `flipcash.com/<userId>` or `flipcash.com/<handle>` link names.
        case profile(ProfileIdentifier)
        /// The Wallet tab, at its root.
        case wallet
        /// Discover, pushed onto the Wallet tab.
        case discoverCurrencies
        /// A tab, at its root, from a `/tab/<name>` link.
        case tab(HomeTab)
        case openSheet(AppRouter.SheetPresentation)
    }
}

extension DeepLinkAction.Kind {
    var analyticsName: String {
        switch self {
        case .accessKey:            "Login"
        case .receiveCashLink:      "CashLink"
        case .verifyEmail:          "EmailVerification"
        case .currencyInfo:         "TokenInfo"
        case .chat:                 "Chat"
        case .chatSendCash:         "ChatSendCash"
        case .chatMessage:          "ChatMessage"
        case .groupInvite:          "GroupInvite"
        case .tip:                  "Tip"
        case .profile:              "Profile"
        case .wallet:               "Wallet"
        case .discoverCurrencies:   "DiscoverCurrencies"
        case .tab(let tab):         "Tab:\(tab)"
        case .openSheet(let sheet): "Sheet:\(sheet)"
        }
    }
}

struct VerificationDescription: Identifiable, Equatable {
    var email: String
    var code: String
    var clientData: String?

    var id: String {
        "\(email):\(code)"
    }
}

private extension DeepLinkOrigin {
    /// The `Source` a group opened from this origin reports, or nil when it isn't an invite.
    var groupInviteSource: GroupInviteSource? {
        switch self {
        case .link:                         .link
        case .qr:                           .qr
        case .push, .shortcut, .activity:   nil
        }
    }
}
