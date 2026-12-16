//
//  AppRouter+DestinationView.swift
//  Flipcash
//
//  Created by Raul Riera on 2026-04-27.
//

import SwiftUI
import FlipcashCore

/// Renders an `AppRouter.Destination` as the corresponding screen. Single
/// destination → view map for the whole app. Adding a new destination case
/// requires a new arm here; the exhaustive switch enforces this at compile time.
struct DestinationView: View {

    @Environment(Container.self) private var container
    @Environment(SessionContainer.self) private var sessionContainer
    @Environment(ConversationController.self) private var conversationController
    @Environment(RatesController.self) private var ratesController

    let destination: AppRouter.Destination

    var body: some View {
        switch destination {

        // MARK: - Wallet flow

        case .currencyInfo(let mint):
            // `.id(mint)` forces a fresh view identity (and thus fresh `@State`,
            // including a fresh `CurrencyInfoViewModel`) whenever the mint
            // changes. Without it, SwiftUI reuses the existing view at the same
            // navigation depth — same struct type, same position — and the
            // viewModel keeps the old token's data, so deeplinks that replace
            // `[.currencyInfo(A)]` with `[.currencyInfo(B)]` show stale UI.
            CurrencyInfoScreen(mint: mint)
                .id(mint)

        case .currencyInfoForDeposit(let mint):
            CurrencyInfoScreen(mint: mint, showBuyOnAppear: true)
                .id(mint)

        case .discoverCurrencies:
            CurrencyDiscoveryScreen()

        case .walletCurrencies:
            WalletCurrenciesScreen()

        case .currencyCreationSummary:
            CurrencyCreationSummaryScreen()

        case .currencyCreationWizard:
            // Session-scoped, never built here: a draft constructed in this
            // closure dies with the pop, so an edge swipe out of the wizard
            // took the name, icon and description with it.
            CurrencyCreationWizardScreen(state: sessionContainer.currencyCreation)

        case .transactionHistory(let mint):
            TransactionHistoryScreen(mint: mint)

        case .topCommunityChats(let mint):
            TopCommunityChatsDestination(mint: mint)
                .id(mint)

        case .currencySendAmount(let mint):
            CurrencySendAmountDestination(mint: mint)

        case .currencySendRecipient(let mint, let amount):
            CurrencySendRecipientDestination(mint: mint, amount: amount)

        case .marketCapExplainer(let mint):
            MarketCapExplainerScreen(
                mint: mint,
                session: sessionContainer.session,
                ratesController: sessionContainer.ratesController
            )

        case .activity:
            ActivityHistoryScreen()

        case .transactionDetails(let activity):
            TransactionDetailsScreen(activity: activity)
                .id(activity.id)

        case .give(let mint):
            // `.id(mint)` for the same reason as `.currencyInfo` above —
            // a deeplink replacing `.give(A)` with `.give(B)` must build a
            // fresh `GiveViewModel`, not reuse the one wired to `A`.
            GiveScreen(mint: mint)
                .id(mint)

        case .buyCurrency(let mint):
            BuyAmountScreen(mint: mint)

        case .convertCurrency(let mint):
            ConvertAmountScreen(mint: mint)

        // MARK: - Settings flow

        case .settings:
            SettingsScreen()
        case .accountInfo:
            AccountInfoScreen()

        case .editProfile:
            EditProfileScreen()

        case .editBio:
            // Seeded here so the field opens on the bio it is about to replace.
            let session = sessionContainer.session
            let flipClient = container.flipClient
            EditBioScreen(model: EditBioModel(
                bio: session.profile?.bio ?? "",
                saving: { try await flipClient.setBio($0, owner: session.ownerKeyPair) },
                refresh: { try await session.updateProfile() }
            ))

        case .editFeaturedGroups:
            let session = sessionContainer.session
            let flipClient = container.flipClient
            let featuredGroups = sessionContainer.featuredGroups
            let conversationController = sessionContainer.conversationController
            EditFeaturedGroupsScreen(model: EditFeaturedGroupsModel(
                featured: featuredGroups.groups,
                loadingFeatured: {
                    // The list is read by handle; with none there is nothing to read back.
                    guard let username = session.profile?.username else { return [] }
                    return await featuredGroups.load(username: username) ? featuredGroups.groups : nil
                },
                joinedGroups: { await conversationController.loadGroupFeed() },
                saving: { try await flipClient.setFeaturedGroups(owner: session.ownerKeyPair, conversationIDs: $0) },
                saved: { featuredGroups.replace(with: $0) }
            ))

        case .changeCoverPicture:
            ChangeCoverPictureScreen()

        case .changeDisplayName:
            ChangeDisplayNameScreen(currentName: sessionContainer.session.profile?.displayName ?? "")

        case .changeProfilePicture:
            ChangeProfilePictureScreen(currentName: sessionContainer.session.profile?.displayName ?? "")

        case .username(let username):
            UsernameEntryScreen(currentUsername: username)

        case .setMinimumTip(let isSetupStep):
            // Seeded here, like `.changeDisplayName` above, so the field opens
            // on the fee it is about to replace instead of animating it in over
            // the push.
            SetMinimumTipScreen(
                isSetupStep: isSetupStep,
                initialAmount: SetMinimumTipScreen.seed(
                    fee: sessionContainer.session.profile?.minDmChatInitFee,
                    currency: sessionContainer.ratesController.balanceCurrency
                )
            )


        case .settingsAdvancedBetaFeatures:
            SettingsAdvancedBetaFeaturesScreen()

        #if DEBUG
        case .settingsDesignPlayground:
            DesignPlaygroundScreen()
        #endif

        case .settingsAppSettings:
            SettingsAppSettingsScreen()

        case .settingsAccountSelection:
            // The action closure dismisses the settings sheet and switches accounts.
            // Built at the modifier site so the AppRouter stays pure-navigation.
            AccountSelectionScreen(
                sessionAuthenticator: container.sessionAuthenticator,
                action: AccountSelectionScreen.switchAccountAction(
                    router: sessionContainer.appRouter,
                    sessionAuthenticator: container.sessionAuthenticator
                )
            )

        case .settingsApplicationLogs:
            ApplicationLogsScreen()

        case .settingsNotificationStatus:
            NotificationStatusScreen()

        // MARK: - Own profile and settings pages
        //
        // Placeholders until each page's screen lands: every arm opens the shipped screen that
        // holds those rows today, so each route resolves and no row loses its destination.

        case .ownProfile:
            YouScreen()

        case .settingsAccount:
            SettingsScreen()

        case .settingsPrivacy:
            SettingsScreen()

        case .settingsNotifications:
            NotificationStatusScreen()

        case .settingsHelp:
            SettingsScreen()

        case .settingsAdvanced:
            SettingsScreen()

        case .blockedUsers:
            BlockedUsersScreen()

        case .trustedWebsites:
            TrustedWebsitesScreen()

        case .accessKey:
            AccessKeyBackupScreen(mnemonic: sessionContainer.session.keyAccount.mnemonic)
                .navigationTitle("Access Key")
                .toolbarTitleDisplayMode(.inline)

        case .withdraw:
            // No preselected mint — the flow starts on the currency picker.
            WithdrawFlowRoot(
                onComplete: { sessionContainer.appRouter.popToRoot() }
            )

        case .withdrawCurrency(let mint):
            WithdrawFlowRoot(
                preselectedMint: mint,
                // Reachable from the Wallet (.balance) and — since cash cards open currency info — from
                // a chat (.send). Reset the host stack, not a hardcoded one, so the
                // user isn't stranded on the finished withdraw screen when it ran over a chat.
                onComplete: { sessionContainer.appRouter.popToRoot() }
            )

        case .depositCurrency(let mint):
            if let screen = DepositScreen.currencyDeposit(mint: mint, session: sessionContainer.session) {
                screen
            }

        case .usdcDepositEducation:
            USDCDepositEducationScreen(
                onNext: { sessionContainer.appRouter.push(.usdcDepositAddress) }
            )

        case .usdcDepositAddress:
            DepositScreen.usdcDeposit(session: sessionContainer.session)

        case .moneyDeposit:
            UsdcDepositScreen.money(sessionContainer)

        // MARK: - Tips flow

        case .profileName:
            ProfileNameScreen()

        case .profilePhoto:
            ProfilePhotoScreen()

        case .tipcard:
            TipcardScreen()

        case .newPrivateGroup:
            NewPublicGroupScreen(privacy: .private)

        case .archivedChats:
            ArchivedChatsScreen()

        case .chatSearch:
            ChatSearchScreen()

        case .requests:
            RequestsScreen()

        case .joinRequests(let conversationID):
            JoinRequestsScreen(conversationID: conversationID)
                .id(conversationID)

        case .inviteLinks(let conversationID):
            InviteLinksScreen(conversationID: conversationID)
                .id(conversationID)

        case .groupMembers(let conversationID):
            GroupMembersScreen(conversationID: conversationID)
                .id(conversationID)

        case .groupInvite(let secret):
            GroupInviteScreen(secret: secret)

        case .silencedMembers(let conversationID):
            RestrictedUsersScreen(conversationID: conversationID, list: .silenced)
                .id(conversationID)

        case .removedMembers(let conversationID):
            RestrictedUsersScreen(conversationID: conversationID, list: .removed)
                .id(conversationID)

        case .tipConversation(let conversationID):
            // `.id` forces fresh view identity per conversation.
            ConversationScreen(context: .existing(conversationID))
                .id(conversationID)

        case .tipConversationWithKeyboard(let conversationID):
            // Post-tip open: same screen, but focus the field so the keyboard
            // comes up. `.id` forces fresh view identity per conversation.
            ConversationScreen(context: .existing(conversationID), openKeyboard: true)
                .id(conversationID)

        case .pendingDM(let dm):
            PendingDMScreen(dm: dm)

        case .chatMessage(let conversationID, let landing):
            // A message link: same screen, opened on the linked message.
            ConversationScreen(context: .existing(conversationID), landing: landing)
                .id(conversationID)

        case .chatRequest(let conversationID, let requestID):
            // The chat with that request's details presented over it.
            ConversationScreen(context: .existing(conversationID), openRequest: requestID)
                .id(conversationID)

        case .userProfile(let userID, let origin):
            UserProfileScreen(userID: userID, origin: origin)
                .id(userID)

        case .chatProfile(let conversationID, let origin):
            ChatProfileScreen(conversationID: conversationID, origin: origin)
                .id(conversationID)

        case .editGroup(let conversationID):
            EditGroupScreen(conversationID: conversationID)
                .id(conversationID)

        case .editGroupName(let conversationID):
            // Seeded here, like `.changeDisplayName` above, so the field opens on the name it is
            // about to replace instead of animating it in over the push.
            EditGroupNameScreen(
                conversationID: conversationID,
                currentTitle: conversationController.conversation(withID: conversationID)?.title ?? ""
            )
            .id(conversationID)

        case .editGroupPicture(let conversationID):
            EditGroupPictureScreen(conversationID: conversationID)
                .id(conversationID)

        case .editGroupCover(let conversationID):
            EditGroupCoverScreen(conversationID: conversationID)
                .id(conversationID)

        case .editGroupDescription(let conversationID):
            // Seeded here, like `.editBio`, so the field opens on the description it is about to
            // replace. The response carries the post-edit metadata, so the store is seated from it.
            let editor = SessionGroupChatEditor(session: sessionContainer.session, flipClient: container.flipClient)
            let conversationController = conversationController
            EditGroupDescriptionScreen(model: EditGroupDescriptionModel(
                description: conversationController.conversation(withID: conversationID)?.description ?? "",
                saving: { edit in
                    let conversation = try await editor.editChat(
                        conversationID: conversationID,
                        title: nil,
                        description: edit,
                        pictureBlobID: nil,
                        coverPictureBlobID: nil
                    )
                    conversationController.applyEdit(conversation)
                }
            ))
            .id(conversationID)

        case .editGroupBalanceRequirement(let conversationID, let role):
            // Seeded here, like `.editGroupDescription`, so the keypad opens on the amount it is
            // about to replace.
            let editor = SessionGroupChatEditor(session: sessionContainer.session, flipClient: container.flipClient)
            let conversationController = conversationController
            let conversation = conversationController.conversation(withID: conversationID)
            let session = sessionContainer.session
            let rates = ratesController.cachedRates
            if let requirements = GroupBalanceRequirements(conversation?.rules), let join = requirements.join {
                EditGroupBalanceRequirementScreen(model: EditGroupBalanceRequirementModel(
                    role: role,
                    join: join,
                    speaker: requirements.speaker,
                    currency: ratesController.balanceCurrency,
                    rates: rates,
                    satisfies: { rules in
                        let gate = conversationGate(session: session, rules: rules, creator: conversation?.creator, rates: rates)
                        guard !gate.isProvisional else { return nil }
                        return gate.listener.isSatisfied && gate.speaker.isSatisfied
                    },
                    saving: { amount in
                        // The rules as they stand at save time, so an edit that landed while the
                        // keypad was open isn't sent back over.
                        guard let rules = conversationController.conversation(withID: conversationID)?.rules else {
                            throw ErrorEditChat.invalidRules
                        }
                        let conversation = try await editor.setMinimumBalance(
                            conversationID: conversationID,
                            role: role,
                            amount: amount,
                            in: rules
                        )
                        conversationController.applyEdit(conversation)
                    }
                ))
                .id(conversationID)
            }
        }
    }
}

extension View {

    /// Attaches the app-wide destination → view map to a NavigationStack.
    /// Apply on the root content view of every NavigationStack(path:) bound to
    /// `$router[.<stack>]`.
    func appRouterDestinations() -> some View {
        navigationDestination(for: AppRouter.Destination.self) { destination in
            DestinationView(destination: destination)
        }
        // The Add Money deposit flow pushes onto whichever stack launched it
        // (wallet, settings, buy, chat, …) rather than opening its own sheet,
        // so every app stack registers its steps here.
        .navigationDestination(for: PushedAddMoneyFlowStep.self) { pushed in
            AddMoneyFlowStepDestination(pushed: pushed)
        }
        // The up-front debit-card verification (intro → phone → email) pushes
        // onto the same stack ahead of the deposit flow.
        .navigationDestination(for: OnrampVerificationPath.self) { path in
            OnrampVerificationPushedStep(path: path)
        }
        // Sheet-hosted stacks otherwise recognize swipe-back from anywhere; keep
        // it to the leading edge, matching the root stack and system behavior.
        .edgeOnlySwipeBack()
    }
}

/// Renders a pushed Add Money deposit step on the app's shared stacks.
/// Advancing pushes the next step onto the same stack.
private struct AddMoneyFlowStepDestination: View {

    let pushed: PushedAddMoneyFlowStep

    @Environment(AppRouter.self) private var router

    var body: some View {
        let origin = pushed.launchedFrom
        AddMoneyFlowDestination(step: pushed.step, onStep: {
            router.pushAny(PushedAddMoneyFlowStep(step: $0, launchedFrom: origin), on: origin.stack)
        })
            // Pops only the flow's own steps: whatever launched it (a gated chat, a pushed
            // screen) stays on the stack beneath.
            .environment(\.dismissParentContainer, { router.popTo(origin) })
    }
}
