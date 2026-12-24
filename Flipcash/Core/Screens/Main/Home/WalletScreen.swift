//
//  WalletScreen.swift
//  Flipcash
//

import SwiftUI
import FlipcashUI
import FlipcashCore

/// The Wallet tab: the big balance header, per-token bill cards in a collapsing
/// ``TokenCardStack``, and an add-money affordance. Owns its own
/// `NavigationStack` bound to `router[.balance]`, so the push destinations
/// (currency info, transaction history) work unchanged.
struct WalletScreen: View {

    @Environment(SessionContainer.self) private var sessionContainer

    var body: some View {
        WalletScreenContent(sessionContainer: sessionContainer)
    }
}

private struct WalletScreenContent: View {

    @Environment(AppRouter.self) private var router
    @Environment(RatesController.self) private var ratesController
    @Environment(HistoryController.self) private var historyController
    /// Reported so the tab bar hides while a card is open — the expansion is an
    /// overlay, so the usual push-based rule does not see it.
    @Environment(WalletCardExpansion.self) private var cardExpansion
    @Environment(BetaFlags.self) private var betaFlags
    @Environment(SessionContainer.self) private var sessionContainer

    let session: Session

    @State private var addMoneyTap = AddMoneyTap()

    /// Whether Withdraw v2 covers Money.
    @State private var isWithdrawing = false
    /// The 1.1b tray, while it shows.
    @State private var belowFeeTray: WithdrawAmountEntryModel.BelowFeeTrayCopy?
    /// Whether the 1.1b tray left through "Add Money".
    @State private var addsMoneyAfterTray = false
    @State private var cards: [TokenCardData] = []
    @State private var total: ExchangedFiat
    @State private var hasAddedMoney: Bool
    /// The unified recent-activity preview (newest first).
    @State private var recentActivities: [Activity]

    /// The opened card's transition: the deck clearing around it, and the page
    /// that comes in behind it.
    private var deck = WalletCardDeck()

    /// Matched-transition namespace shared with the pushed currency-info screen.
    @Namespace private var cardNamespace

    /// Safe-area insets: the wallet's container excludes them.
    @State private var safeArea: EdgeInsets = .init()

    /// The top inset outside the navigation stack: the status bar's alone, where `safeArea`
    /// also counts Money's bar.
    @State private var statusBarInset: CGFloat = 0

    /// How many recent activities Money lists; the rest lives on the full history.
    private static let recentActivityLimit = 10

    /// One more than the rows listed, so the tab can tell whether any history lies past them.
    private static let recentFetchCount = recentActivityLimit + 1

    /// The recent activity Money lists.
    private var listedActivities: [Activity] {
        Array(recentActivities.prefix(recentActivityRoom))
    }

    /// How many of the feed's rows fit, less the one an unlisted withdrawal takes.
    private var recentActivityRoom: Int {
        Self.recentActivityLimit - (processingWithdrawal == nil ? 0 : 1)
    }

    /// The row for a withdrawal still processing that the feed doesn't list yet, or nil.
    private var processingWithdrawal: Activity? {
        guard let processing = session.withdrawal.processing, !processing.isListed(in: recentActivities) else { return nil }
        return processing.activity(at: ratesController.rateForBalanceCurrency())
    }

    /// Whether history lies past the rows Money lists.
    private var hasMoreActivity: Bool {
        recentActivities.count > recentActivityRoom
    }

    /// The scroll view's visible height, between the bar and the tab bar, which Money's content
    /// fills at the least so Recent Activity runs to the bottom of the screen.
    @State private var scrollViewportHeight: CGFloat = 0

    /// Where Money's balance sits below the status bar: the 20pt and 44pt of the title row it
    /// drew under the status bar before that row moved into the bar, then the spec's 64pt.
    private static let moneyBalanceTopFromStatusBar: CGFloat = 20 + 44 + 64

    /// The bar is not the title row's 44pt on every iOS version (54pt on iOS 27), so the
    /// balance pads from the height the bar actually takes.
    private var moneyBalanceTopPadding: CGFloat {
        max(0, statusBarInset + Self.moneyBalanceTopFromStatusBar - safeArea.top)
    }

    /// The content's leading and trailing margin.
    private static let contentMargin: CGFloat = 20

    /// The gap the content keeps between its last row and the tab bar.
    private static let tabBarGap: CGFloat = 40

    /// Bottom inset for the scrolling content. The iOS 26 tab bar sits in the
    /// safe area, so the gap is the whole inset there; the legacy pill floats
    /// over the content and has to be cleared on top of it.
    private var bottomContentInset: CGFloat {
        if #available(iOS 26, *) {
            return Self.tabBarGap
        }
        return Self.tabBarGap + HomeTabView.legacyPillClearance
    }

    init(sessionContainer: SessionContainer) {
        self.session = sessionContainer.session
        let rate = sessionContainer.ratesController.rateForBalanceCurrency()
        // Seed synchronously so the first render shows real balances, not an
        // empty-state flash.
        let seed = Self.snapshot(session: sessionContainer.session, rate: rate)
        _cards = State(initialValue: seed.cards)
        // A released deposit can land before this view exists — the legacy tab
        // path builds the wallet when the tab is selected, which is the moment
        // "Put in Wallet" asks for. Seeded at the pre-deposit figures so the
        // rise still has somewhere to start.
        let landing = sessionContainer.session.walletDeposit.releasedLanding
        _total = State(initialValue: landing?.previousTotal ?? seed.total)
        _hasAddedMoney = State(initialValue: sessionContainer.session.hasEverAddedMoney())
        _recentActivities = State(initialValue: sessionContainer.session.recentActivities(limit: Self.recentFetchCount))
    }

    private var rate: Rate { ratesController.rateForBalanceCurrency() }

    private var addMoneyRowState: AddMoneyRowState {
        AddMoneyRowState(
            hasAddedMoney: hasAddedMoney,
            historySyncState: historyController.syncState,
            hasStoredActivity: !recentActivities.isEmpty
        )
    }

    var body: some View {
        @Bindable var router = router
        NavigationStack(path: $router[.balance]) {
            Background(color: .backgroundMain) {
                walletContent
            }
            .walletCardPage(deck) { closeCard(resumingFrom: $0) }
            .onChange(of: router.requestedCardMint) { _, _ in openRequestedCard() }
            // A flow launched from the expanded card (Convert, Get) finished and
            // asked to land back on the wallet — close the card overlay.
            .onChange(of: router.requestedCardDismiss) { _, _ in
                closeCard()
            }
            // Keyed on the deposit itself, so an arrival plays whether the
            // wallet was already alive behind the bill (iOS 26 keeps every tab
            // mounted) or is built on arrival.
            .task(id: session.walletDeposit.releasedLanding?.mint) { await playDeposit() }
            .onGeometryChange(for: EdgeInsets.self) { $0.safeAreaInsets } action: { safeArea = $0 }
            // Money puts its avatar in the bar, where Groups puts Add, so switching tabs leaves
            // it in place. A currency page draws its own
            // chrome over the wallet, so the bar is hidden while one is up. Pushed
            // destinations restore their own nav bar.
            .toolbar(showsMoneyBar ? .visible : .hidden, for: .navigationBar)
            .toolbarTitleDisplayMode(.inline)
            .toolbar {
                if showsMoneyBar {
                    moneyBarItems
                }
            }
            // Outside the safe-area read above, so the wallet measures the small bar's inset as it
            // measures the system bar's.
            .shellBarSafeArea()
            .appRouterDestinations()
            .onAppear {
                historyController.sync()
                // Tabs are built on first selection, so a deep link that arrives
                // while another tab is showing (or at cold start) parks its mint
                // before this view exists to observe the change.
                openRequestedCard()
            }
            .onChange(of: session.balances) { _, _ in
                refresh()
                // The "add money" milestone is met by a balance as well as by
                // history, so a balance that moved can settle it on its own —
                // without this it would wait on an activity row that may never
                // come.
                reloadHistoryState()
                // A balance that moved has an activity row on its way, so pull
                // it now. `onAppear` cannot be the only sync: the tab stays
                // alive behind sheets and behind the other tabs, so it fires
                // once per launch and never again after a deposit lands.
                historyController.sync()
            }
            .onChange(of: rate) { _, _ in refresh() }
            // Activities land in the DB independently of a balance change (e.g.
            // a synced history page), and both the recent preview and the
            // add-money milestone are derived from them — so reload both on
            // any DB change rather than only when a balance moves.
            .onReceive(NotificationCenter.default.publisher(for: .databaseDidChange)) { _ in
                reloadHistoryState()
            }
            // Popping back to the wallet restores the deck.
            // Deliberately not watching the stack depth to decide whether the
            // card is still open. The opened card is an overlay, not a stack
            // entry, so an empty stack is its *normal* state — pushing the full
            // transaction history and popping back returns the depth to zero,
            // which a depth watcher reads as "back at the wallet" and closes the
            // card out from under the screen the user was returning to.
        }
        .onGeometryChange(for: CGFloat.self) { $0.safeAreaInsets.top } action: { statusBarInset = $0 }
        .environment(\.walletCardNamespace, cardNamespace)
        .tray(item: $belowFeeTray, onDismiss: belowFeeTrayDismissed) { copy in
            Tray(
                title: copy.title,
                message: copy.message,
                actions: [
                    TrayAction(copy.secondary, role: .secondary) { belowFeeTray = nil },
                    TrayAction(copy.primary) {
                        addsMoneyAfterTray = true
                        belowFeeTray = nil
                    },
                ]
            )
        }
        // A cover, not a push: the flow owns its own navigation stack. A withdrawal left running
        // shows in Recent Activity once synced.
        .fullScreenCover(isPresented: $isWithdrawing, onDismiss: historyController.sync) {
            WithdrawV2Screen(onExit: { isWithdrawing = false })
        }
        .onChange(of: session.withdrawal.processing) { _, processing in
            // It settled, so the feed has a new state for its row.
            if processing == nil { historyController.sync() }
        }
        .task(id: followsWithdrawal) {
            while followsWithdrawal, !Task.isCancelled {
                await session.withdrawal.reconcile()
                try? await Task.sleep(for: Self.withdrawalCheckInterval)
            }
        }
    }

    /// Opens the card the router asked for, if any, and clears the request.
    private func openRequestedCard() {
        guard let mint = router.requestedCardMint else { return }
        openCardImmediately(mint)
        router.requestedCardMint = nil
    }

    /// Arrives in the opened state without the travel — for a deep link, where
    /// there is no tap to have come from and the card may not even be on screen
    /// to start from.
    private func openCardImmediately(_ mint: PublicKey) {
        Analytics.tokenInfoOpened(from: .openedFromDeeplink, mint: mint)
        deck.openImmediately(mint) { cardExpansion.isExpanded = true }
    }

    /// Closes a token: the reverse of opening.
    private func closeCard(resumingFrom pullOffset: CGFloat = 0) {
        deck.close(
            resumingFrom: pullOffset,
            // Money has no deck to carry the card home, so a fade there would leave a frame
            // with nothing drawn between the page going and Money arriving.
            restoresContentAtOnce: true
        ) {
            cardExpansion.isExpanded = false
        }
    }

    // MARK: - Content

    private var walletContent: some View {
        ScrollView(.vertical, showsIndicators: false) {
            moneyContent
        }
        // Gated on the page being up rather than on `expandingMint`, which is
        // held until the closing spring is fully removed — a good deal later
        // than it looks finished. Tying the lock to it left the wallet inert for
        // that tail: a swipe found a disabled scroll view and fell through to
        // the card underneath as a tap.
        .scrollDisabled(deck.pageIsBuilt)
        // The container is already the part between the bar and the tab bar.
        .onScrollGeometryChange(for: CGFloat.self) { geometry in
            geometry.containerSize.height
        } action: { _, height in
            scrollViewportHeight = max(0, height)
        }
        .reportsShellTitleShown(for: .wallet)
    }

    /// The Money screen: title and avatar, the balance, the currencies held,
    /// Add Money and Withdraw, then recent activity. No card
    /// stack, so a token opens from the currencies list, or straight to its page
    /// from a deep link.
    private var moneyContent: some View {
        VStack(spacing: 0) {
            ForEach(WalletSection.allCases, id: \.self) { section in
                moneySection(section)
            }

            // Bottom inset so the last row clears the tab bar.
            Color.clear.frame(height: bottomContentInset)
        }
        // At least the screen's height, so Recent Activity can take the rest of it.
        .frame(minHeight: scrollViewportHeight, alignment: .top)
        .padding(.horizontal, Self.contentMargin)
        .opacity(deck.deckOpacity)
        .task(id: session.profile?.profilePicture?.thumbnailBlobID) {
            await sessionContainer.profileAvatars.load(userID: session.userID, picture: session.profile?.profilePicture)
        }
    }

    @ViewBuilder
    private func moneySection(_ section: WalletSection) -> some View {
        switch section {
        case .title:
            let barHeight = max(0, safeArea.top - statusBarInset)
            ShellTabTitle(
                tab: .wallet,
                title: MoneyHeaderContent.title,
                accessibilityIdentifier: "money-title",
                barHeight: barHeight
            )
            .shellTitleOverlapsBar(barHeight: barHeight)
            // From the screen's edge, as Groups' title is, rather than the content's margin.
            .padding(.horizontal, -Self.contentMargin)
        case .balance:
            BalanceHeaderButton(balance: total)
                .frame(height: 60)
                .padding(.top, moneyBalanceTopPadding)
        case .currencyCount:
            // Nothing to list with none or one held: no row, no gap.
            if let text = MoneyHeaderContent.currencyCountText(cards.count) {
                currencyCountButton(text)
                    .padding(.top, 10)
            }
        case .actions:
            moneyActions
                .padding(.top, 40)
        case .recentActivity:
            moneyRecentActivity
                .padding(.top, 44)
                // Takes whatever height the blocks above leave.
                .frame(maxHeight: .infinity, alignment: .top)
        }
    }

    /// Money's Recent Activity: its rows, or once history has been looked for and holds none, a
    /// message centred in the space the section fills.
    private var moneyRecentActivity: some View {
        let activities = listedActivities
        return VStack(spacing: 0) {
            RecentActivitySection(activities: activities, processing: processingWithdrawal, title: MoneyHeaderContent.recentActivityTitle, rowStyle: .money, showMoreTitle: MoneyHeaderContent.seeMoreTitle, showMoreAccessibilityLabel: MoneyHeaderContent.seeMoreAccessibilityLabel, hasMore: hasMoreActivity, rowBleed: Self.contentMargin) {
                router.push(.activity)
            }
            if activities.isEmpty && processingWithdrawal == nil && !addMoneyRowState.isAwaitingHistory {
                Text("No activity yet")
                    .font(.appTextMedium)
                    .foregroundStyle(Color.textSecondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    /// Money's bar, while no currency page covers the screen: the page draws its own chrome over
    /// the wallet, and a bar would sit on top of it and push it down.
    private var showsMoneyBar: Bool {
        !deck.pageIsBuilt
    }

    /// The avatar, in the slot Groups gives Add. The title is the content's first item, as on Groups.
    @ToolbarContentBuilder private var moneyBarItems: some ToolbarContent {
        // The photo is the control, so no glass behind it.
        if #available(iOS 26.0, *) {
            ToolbarItem(placement: .topBarTrailing) {
                ShellHeaderCrossfade(tab: .wallet, alignment: .center) {
                    moneyProfileButton
                } outgoing: { _ in
                    NewChatButton.blueGlyph
                }
            }
            .sharedBackgroundVisibility(.hidden)
        } else {
            ToolbarItem(placement: .topBarTrailing) { moneyProfileButton }
        }
    }

    /// The avatar: a tap opens You, and a hold opens the account switcher, as holding the You tab
    /// does.
    private var moneyProfileButton: some View {
        ShellProfileAvatar()
        .contentShape(.rect)
        // One composed gesture on a plain view: a Button runs its action when a hold lifts, which
        // would dismiss the switcher the hold just opened.
        .gesture(
            LongPressGesture(minimumDuration: 0.5)
                .onEnded { _ in router.presentAccountSwitcher(gatedBy: betaFlags) }
                .exclusively(before: TapGesture().onEnded { router.push(.ownProfile) })
        )
        .accessibilityElement()
        .accessibilityLabel("You")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { router.push(.ownProfile) }
        .accessibilityActions {
            if betaFlags.canSwitchAccounts {
                Button("Switch Accounts") { router.presentAccountSwitcher(gatedBy: betaFlags) }
            }
        }
        .accessibilityIdentifier("money-profile-button")
    }

    private func currencyCountButton(_ text: String) -> some View {
        Button {
            MoneyAction.currencies.perform(on: router)
        } label: {
            HStack(spacing: 4) {
                Text(text)
                Image(systemName: "chevron.right")
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 7, height: 10)
            }
            .font(.appTextSmall)
            .foregroundStyle(Color.textSecondary)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("money-currencies-button")
    }

    private var moneyActions: some View {
        HStack(spacing: Metrics.buttonGap) {
            Button {
                addMoney()
            } label: {
                ButtonStateLabel(MoneyHeaderContent.addMoneyTitle, state: .normal)
            }
            .buttonStyle(.filled)
            .accessibilityIdentifier("money-add-money-button")
            Button {
                withdraw()
            } label: {
                ButtonStateLabel(MoneyHeaderContent.withdrawTitle, state: .normal)
            }
            .buttonStyle(.subtle)
            .disabled(moneyWithdraw == .disabled || session.withdrawal.blocksRepeat)
            .accessibilityIdentifier("money-withdraw-button")
        }
    }

    private func addMoney() {
        // Waits out a still-loading onramp, so a US account's first tap isn't read as "off".
        // A tap while it waits is ignored.
        Task {
            await addMoneyTap.tap(
                settle: { await session.settleOnrampEligibility() },
                onrampOffered: { session.hasCoinbaseOnramp },
                route: { $0.perform(on: router) }
            )
        }
    }

    // MARK: - Withdraw

    /// How often Money asks the server about a withdrawal nothing else is following.
    private static let withdrawalCheckInterval: Duration = .seconds(10)

    /// Whether Money follows a withdrawal itself. The withdraw screens do it while they are open.
    private var followsWithdrawal: Bool {
        session.withdrawal.blocksRepeat && !isWithdrawing
    }

    private var moneyWithdraw: MoneyWithdraw {
        MoneyWithdraw(
            session: session,
            ratesController: ratesController,
            conversions: session.withdrawCalls.withdrawConversions
        )
    }

    private func withdraw() {
        guard !session.withdrawal.blocksRepeat else { return }
        switch moneyWithdraw {
        case .disabled:
            break
        case .belowFee(let feeText):
            belowFeeTray = WithdrawAmountEntryModel.belowFeeTray(feeText: feeText)
        case .amount:
            isWithdrawing = true
        }
    }

    /// Runs the tray's Add Money once the tray is gone, so its sheet has nothing to present over.
    private func belowFeeTrayDismissed() {
        guard addsMoneyAfterTray else { return }
        addsMoneyAfterTray = false
        addMoney()
    }

    // MARK: - Deposit

    /// Whether a released deposit is still on its way to being shown.
    private var isLandingDeposit: Bool { session.walletDeposit.releasedLanding != nil }

    /// Shows a grabbed deposit arriving: the wallet rewinds to the figures it
    /// was last seen with, then runs the balance up and brings in a card for a
    /// token it had none for.
    private func playDeposit() async {
        guard let landing = session.walletDeposit.releasedLanding else { return }

        // The balances already carry the deposit, so this is a step backwards —
        // taken in one un-animated frame, under the bill that is still covering
        // the wallet.
        var rewind = Transaction()
        rewind.disablesAnimations = true
        withTransaction(rewind) {
            total = landing.previousTotal
        }

        // The bill is sliding down and its sheet coming off as this starts;
        // running the rise underneath them spends it where it cannot be seen.
        try? await Task.delay(milliseconds: Self.depositRevealDelay)
        guard !Task.isCancelled else { return }

        let snapshot = Self.snapshot(session: session, rate: rate)
        withAnimation(.smooth(duration: Self.depositArrivalDuration), completionCriteria: .removed) {
            cards = snapshot.cards
            total = snapshot.total
        } completion: {
            // Held until here rather than cleared up front: while a landing is
            // pending it is also what holds `refresh()` off the figures the
            // animation is moving.
            session.walletDeposit.consume()
            // Picks up anything that moved while the figures were held.
            refresh()
        }
    }

    /// How long the wallet waits for the bill and its sheet to clear before
    /// playing the arrival.
    private static let depositRevealDelay = 450
    /// How long the arriving card takes to rise into its slot. The balance rolls
    /// on `BalanceHeaderButton`'s own animation, not this one.
    private static let depositArrivalDuration: TimeInterval = 0.9

    // MARK: - Data

    private func refresh() {
        // A landing owns the figures until it has played them; refreshing here
        // would put the wallet back to the post-deposit total it is rewound
        // from, cutting to the answer the rise is on its way to.
        guard !isLandingDeposit else { return }
        let snapshot = Self.snapshot(session: session, rate: rate)
        withAnimation(.default) {
            cards = snapshot.cards
            total = snapshot.total
        }
    }

    /// Re-reads the history-derived state: the recent-activity preview and the
    /// add-money milestone. Both come from the activity table, which a history
    /// sync writes without touching balances — so they
    /// cannot ride on ``refresh()``'s balance trigger, and a deposit's activity
    /// row routinely lands after the balance rise that preceded it.
    private func reloadHistoryState() {
        let activities = session.recentActivities(limit: Self.recentFetchCount)
        let addedMoney = session.hasEverAddedMoney()

        guard activities != recentActivities
                || addedMoney != hasAddedMoney
        else { return }

        withAnimation(.default) {
            recentActivities = activities
            hasAddedMoney = addedMoney
        }
    }

    /// Pure balance → view-data projection, shared by the synchronous seed and
    /// `refresh()`.
    private static func snapshot(
        session: Session,
        rate: Rate
    ) -> (cards: [TokenCardData], total: ExchangedFiat) {
        let all = session.balances(for: rate)
        let visible = Session.walletCardBalances(from: all)

        let cards = TokenCardData.walletCards(for: visible, session: session, rate: rate)

        let total = all.map(\.exchangedFiat).total(rate: rate)

        return (cards, total)
    }
}

/// The account's photo as the Money tab's bar draws it, where Groups draws Add: a ring in
/// `Color.badgeFocus`, a small gap, then the photo, so it matches Add's 44pt footprint and reads
/// as a control.
struct ShellProfileAvatar: View {

    @Environment(SessionContainer.self) private var sessionContainer

    /// Outer diameter, matching `NewChatButton.blueGlyph`'s 44pt toolbar slot.
    static let outerSize: CGFloat = 44

    /// Ring thickness around the avatar.
    static let ringWidth: CGFloat = 2

    /// Clear gap between the accent ring and the photo.
    static let ringGap: CGFloat = 2

    /// Inner photo diameter after the ring and gap on both sides (36pt).
    static let photoSize: CGFloat = outerSize - 2 * (ringWidth + ringGap)

    var body: some View {
        let session = sessionContainer.session
        ContactAvatarView(
            id: session.userID.uuidString,
            displayName: session.profile?.displayName ?? "",
            imageData: sessionContainer.profileAvatars.data(for: session.userID),
            blurhash: session.profile?.profilePicture?.thumbnailBlurhash,
            size: Self.photoSize
        )
        .padding(Self.ringWidth + Self.ringGap)
        .overlay {
            Circle().strokeBorder(Color.badgeFocus, lineWidth: Self.ringWidth)
        }
        .frame(width: Self.outerSize, height: Self.outerSize)
    }
}
