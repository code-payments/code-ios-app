//
//  TipConversationsScreen.swift
//  Flipcash
//

import SwiftUI
import FlipcashCore
import FlipcashUI

/// The Chats tab: the list of tip conversations — tips sent and received.
struct TipConversationsScreen: View {

    @Environment(ConversationController.self) private var conversationController
    @Environment(SessionContainer.self) private var sessionContainer
    @Environment(AppRouter.self) private var router

    /// Whether the toolbar offers Search. Off where the screen is embedded.
    var showsSearchButton = true

    @State private var muteTarget: MuteTarget?
    @Environment(ToastController.self) private var toasts
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isTabBarOnSide = false
    @Environment(\.shellStatusBarInset) private var statusBarInset
    /// The screen's top safe area, the status bar's and the navigation bar's.
    @State private var topSafeArea: CGFloat = 0
    @State private var notificationsCard = NotificationsCardModel()
    /// Set by the card's cadence driver, which runs whether or not the card is shown.
    @State private var showsNotificationsCard = false
    /// Select mode, owned by the tab view so it can swap the tab bar for the action capsules. Where no
    /// tab view provides one (the `.tips` sheet), the screen keeps its own.
    @Environment(ChatSelection.self) private var sharedSelection: ChatSelection?
    @State private var localSelection = ChatSelection()

    private var selection: ChatSelection { sharedSelection ?? localSelection }

    @State private var search = GroupListSearchModel()
    @FocusState private var isSearchFocused: Bool

    /// The bar and the list's top for a search, moved together inside one animation.
    @State private var searchChrome = GroupListSearchChrome()
    /// How far the list is scrolled under the card and field above it.
    @State private var headerScroll = GroupListHeaderScroll()

    /// The projection once per body pass: rows, the Archived row and the badge agree.
    private var projection: ChatListProjection<ConversationID> {
        conversationController.chatListProjection
    }

    /// Rows in the projection's order.
    private func rows(_ projection: ChatListProjection<ConversationID>) -> [Conversation] {
        let byID = Dictionary(
            conversationController.chatListConversations.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        return projection.main.compactMap { byID[$0] }
    }

    var body: some View {
        let projection = self.projection
        let conversations = rows(projection)
        let nothingAtAll = projection.main.isEmpty && !projection.archivedRowVisible
        let query = search.normalizedQuery
        // Archived chats are searched with the listed ones, newest first across both; at rest they stay
        // behind the Archived row.
        let searchable = query == nil ? [] : conversationController.searchableConversations
        let chatMatches = query.map {
            GroupListSearch.chats(
                searchable,
                query: $0,
                name: { conversationController.displayName(for: $0) },
                people: searchPeople
            )
        } ?? []
        let messageMatches = query == nil ? [] : GroupListSearch.messageHits(search.messageHits, in: searchable)

        Background(color: .backgroundMain) {
            if nothingAtAll {
                VStack(spacing: 0) {
                    title
                        .shellTitleOverlapsBar(barHeight: barHeight)
                    // No list to hold it, so the card sits above the empty state.
                    if showsNotificationsCard, !isSelecting {
                        NotificationsOffCard(model: notificationsCard)
                            .padding(Self.notificationsCardInsets)
                    }
                    // Blank until the feed is known, so a cold launch onto this tab doesn't flash "No
                    // Chats Yet" in the moment before the cache hydrates.
                    if conversationController.hasResolvedFeed {
                        NoChatsView()
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        Spacer(minLength: 0)
                    }
                }
            } else {
                ScrollViewReader { listScroll in
                    List {
                            // The slot leads every state of the list, so a query never moves the rows out from under the field.
                            Section {
                                if showsSearchField(projection) {
                                    GroupListFieldSlot(
                                        scroll: headerScroll,
                                        isSearching: searchChrome.hidesBar,
                                        drawsField: searchChrome.fieldIsOnSlot,
                                        isSelecting: isSelecting,
                                        onBegin: beginSearch
                                    )
                                        .headerRow()
                                        .id(Self.fieldSlotID)
                                }
                                if showsCardRow {
                                    GroupListCardRow(scroll: headerScroll, isSearching: searchChrome.hidesBar) {
                                        NotificationsOffCard(model: notificationsCard)
                                            .padding(Self.notificationsCardInsets)
                                    }
                                    .headerRow()
                                    .id(Self.cardRowID)
                                }
                            }
                            if let query {
                                searchResults(
                                    chats: chatMatches,
                                    messages: messageMatches,
                                    in: searchable,
                                    query: query
                                )
                            } else {
                                Section {
                                    if projection.archivedRowVisible {
                                        ArchivedRow(count: projection.archivedRowCount) {
                                            leaveSearchFocus()
                                            router.push(.archivedChats)
                                        }
                                        .listRowSeparator(.hidden, edges: .top)
                                        .listRowBackground(Color.clear)
                                    }
                                    ForEach(Array(conversations.enumerated()), id: \.element.id) { index, conversation in
                                        TipConversationRow(
                                            conversation: conversation,
                                            selection: isSelecting ? selection.selected.contains(conversation.id) : nil
                                        ) {
                                            if isSelecting {
                                                selection.toggle(conversation.id)
                                            } else {
                                                openChat(conversation.id)
                                            }
                                        }
                                        // The tap closure is new on every pass; comparing the row's data instead
                                        // keeps a list update from redrawing rows that didn't change.
                                        .equatable()
                                        // Separators divide rows from each other; the first
                                        // row's leading one just draws a line under the bar.
                                        .listRowSeparator(index == 0 ? .hidden : .automatic, edges: .top)
                                        // Clear like the rows above it, so the list sits on the screen's background
                                        // and not the plain list's black row fill, until a press fills it.
                                        .recipientRowPressHighlight(isEnabled: !isSelecting)
                                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                            if !isSelecting {
                                                // First is outermost and takes the full swipe: Archive, the
                                                // action that takes the row out of the list.
                                                archiveAction(for: conversation)
                                                muteAction(for: conversation)
                                            }
                                        }
                                        .chatRowActions(
                                            for: conversation,
                                            in: .main,
                                            isEnabled: !isSelecting,
                                            onMute: { muteTarget = MuteTarget(ids: [conversation.id]) },
                                            onArchive: { archive([conversation.id]) },
                                            // The shell has no "…" menu, so a row's long press is its way in.
                                            onSelect: { setSelecting(true, picking: conversation.id) }
                                        )
                                    }
                                }
                            }
                        }
                        // No minimum, so the slot row is exactly the field's height.
                        .environment(\.defaultMinListRowHeight, 0)
                        // Over the list, so results replacing the rows never rebuild the field and take its keyboard.
                        .overlay(alignment: .top) {
                            if showsSearchField(projection) {
                                GroupListFloatingField(
                                    scroll: headerScroll,
                                    isSearching: searchChrome.hidesBar,
                                    fieldIsOnSlot: searchChrome.fieldIsOnSlot
                                ) {
                                    GroupListSearchField(
                                        query: $search.query,
                                        isFocused: $isSearchFocused,
                                        isSearching: searchChrome.hidesBar,
                                        onBegin: beginSearch,
                                        onCancel: cancelSearch
                                    )
                                    .disabled(isSelecting)
                                    .padding(GroupListSearchField.insets)
                                    .background { GroupListFieldBackdrop(fadesBelow: searchChrome.hidesBar) }
                                }
                            }
                        }
                        // Capped just past the card and the field, so scrolling further down the list writes nothing.
                        .onScrollGeometryChange(for: CGFloat.self) { [headerScroll] geometry in
                            GroupListHeaderLayout.headerScroll(
                                geometry.contentOffset.y + geometry.contentInsets.top,
                                cardHeight: headerScroll.cardHeight ?? 0,
                                fieldHeight: headerScroll.fieldHeight ?? GroupListHeaderLayout.fieldHeightEstimate
                            )
                        } action: { _, scrolled in
                            headerScroll.scrolled = scrolled
                        }
                        // On the list's own top edge, inside the padding below, so the title starts in the bar's
                        // band and not above the screen once the list ignores the top safe area.
                        .shellTitle(title, scrollingWith: barHeight, accessibilityHidden: isSelecting || searchChrome.hidesHeaderItems)
                        .reportsShellTitleShown(for: .chat)
                        // From `searchChrome` rather than the live inset, which a bar hide changes in one pass mid-slide.
                        .padding(.top, showsSearchButton ? 0 : (searchChrome.topInset ?? 0) - searchLift)
                        // `List` keeps the rows in place when a row arrives above them, which would leave the card
                        // scrolled away when it leads the list, with no field above it.
                        .onChange(of: showsCardRow) { _, shows in
                            if shows {
                                guard GroupListHeaderLayout.isAtTop(headerScroll.scrolled), !searchChrome.hidesBar else { return }
                                listScroll.scrollTo(showsSearchField(projection) ? Self.fieldSlotID : Self.cardRowID, anchor: .top)
                            } else if searchChrome.hidesBar, headerScroll.lift != 0 {
                                settleUnderDockedField(listScroll)
                            }
                        }
                        .onChange(of: query != nil) { _, hasQuery in
                            guard hasQuery, searchChrome.hidesBar, showsSearchField(projection) else { return }
                            headerScroll.cardLeftForSearch = true
                            settleUnderDockedField(listScroll)
                        }
                        .ignoresSafeArea(.container, edges: showsSearchButton || searchChrome.topInset == nil ? [] : .top)
                        .onGeometryChange(for: CGFloat.self) { proxy in
                            proxy.safeAreaInsets.top
                        } action: { inset in
                            guard searchChrome.topInset != nil else {
                                searchChrome.measure(inset)
                                return
                            }
                            withAnimation(GroupListSearchMotion.animation(opening: searchChrome.hidesBar, reduceMotion: reduceMotion)) {
                                searchChrome.measure(inset)
                            }
                        }
                        .animation(.easeInOut(duration: 0.2), value: isSelecting)
                        // With no tab bar below to stand in for (the `.tips` sheet, the pre-iOS 26
                        // pill, which hides for select mode, or a bar on a side edge), the capsules
                        // take an inset of their own so the last row scrolls clear of them.
                        .safeAreaInset(edge: .bottom, spacing: 0) {
                            if isSelecting {
                                SelectionCapsuleSite(site: .listInset, isTabBarOnSide: isTabBarOnSide) {
                                    selectionActions(for: conversations)
                                        .padding(.bottom, 8)
                                }
                                .transition(capsuleTransition)
                            }
                        }
                        .listStyle(.plain)
                        .scrollContentBackground(.hidden)
                        .scrollDismissesKeyboard(.immediately)
                        // With the tab bar on a side edge nothing sits along the bottom, and the blur
                        // the search field adds there would otherwise linger after Search closes.
                        // `tabBarPlacement` still reads `.bottomBar` there, so this goes by which
                        // edge the bar's inset lands on.
                        .hidesBottomScrollEdge(isTabBarOnSide)
                        .onGeometryChange(for: Bool.self) { proxy in
                            let insets = proxy.safeAreaInsets
                            return max(insets.leading, insets.trailing) > insets.bottom
                        } action: { isTabBarOnSide = $0 }
                        // Over the faded system tab bar, in its pill's slot just below the list's
                        // safe area: the bar keeps its inset, so the list's bottom blur stays exactly
                        // as it is behind the tab bar.
                        .overlay(alignment: .bottom) {
                            if isSelecting {
                                SelectionCapsuleSite(site: .tabBarSlot, isTabBarOnSide: isTabBarOnSide) {
                                    selectionActions(for: conversations)
                                        .frame(height: Self.tabBarPillHeight)
                                        .offset(y: Self.tabBarPillHeight)
                                }
                                .transition(capsuleTransition)
                            }
                        }
                        .overlay {
                            // Over the List rather than a row in it, so it centres in the whole screen.
                            // Over rather than instead of the List, too, so the field keeps its focus.
                            if query != nil {
                                if chatMatches.isEmpty, messageMatches.isEmpty, search.isSettled {
                                    SearchResultsUnavailableView(searchText: search.query)
                                        .allowsHitTesting(false)
                                }
                            } else if conversations.isEmpty {
                                Text("All your chats are archived")
                                    .font(.appTextMedium)
                                    .foregroundStyle(Color.textSecondary)
                                    .allowsHitTesting(false)
                            }
                        }
                }
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.safeAreaInsets.top } action: { topSafeArea = $0 }
        .modifier(NotificationsOffCardDriver(model: notificationsCard, isVisible: $showsNotificationsCard))
        .tray(item: $muteTarget) { target in
            MuteChatSheet(conversationIDs: target.ids, isPresented: isPickingMuteDuration)
        }
        .holdsAccessKeyBackupPrompt(whilePresenting: muteTarget != nil)
        // The title names the screen for VoiceOver and the back button. The bar draws it only for
        // select mode's centred count: the shell's own title scrolls with the content.
        .navigationTitle(isSelecting ? "\(selection.selected.count) Selected" : "Groups")
        .toolbarTitleDisplayMode(.inline)
        .toolbar(removing: isSelecting ? nil : .title)
        // A search takes the screen: the title and its buttons give way, and the field rises to the top.
        .toolbar(searchChrome.hidesBar ? .hidden : .automatic, for: .navigationBar)
        // An archived or left chat drops out of the picks, so no action reaches a chat no longer listed.
        .onChange(of: conversationController.chatListProjection.main) { _, ids in
            selection.retain(Set(ids))
        }
        // The field hides once no chat is left to search, listed or archived, so a search left open
        // there could not be cancelled.
        .onChange(of: GroupListSearch.offersSearch(in: conversationController.chatListProjection)) { _, offers in
            if !offers { endSearch() }
        }
        // Select mode and a search belong to the visible list; leaving the screen leaves them, so Back
        // from a result lands on the list. Ended while covered, so neither transition shows it.
        .onDisappear {
            selection.end()
            endSearch()
        }
        // Scan and You cover the Groups tab without deselecting it, so the list never disappears.
        .onChange(of: router.activeTabStack) { _, stack in
            guard !showsSearchButton, !GroupListSearchChrome.keepsSearch(activeTabStack: stack) else { return }
            endSearch()
        }
        // A search ends only on Cancel, a result or leaving the screen, so a scroll that drops the
        // keyboard keeps it open. Focus also opens one that didn't start with a tap, as from VoiceOver.
        // Messages are read on focus, so a search sees the chats as they are now.
        .onChange(of: isSearchFocused) { _, isFocused in
            guard isFocused else { return }
            if !searchChrome.hidesBar { moveSearchChrome(open: true) }
            readSearchMessages()
        }
        .toolbar {
            if isSelecting {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Done") { setSelecting(false) }
                        .font(.appTextMedium)
                        .foregroundStyle(Color.textMain)
                        .accessibilityIdentifier("chat-select-done")
                }
            } else {
                toolbarTrailingItems
            }
        }
        // Search filters currencies by name over what Discover returned; fetched once so the
        // Currencies results are ready by the time Search opens without re-opening streams on pop.
        .task {
            guard sessionContainer.discoveredCurrencies.mints.isEmpty else { return }
            await sessionContainer.discoveredCurrencies.refresh()
        }
        // Takes a finished cache read before the first frame, instead of drawing empty until launch
        // work lets the controller's own hydration run.
        .onAppear {
            // Names first: the cache hydration below invalidates the rows, and they must not
            // render once without them.
            sessionContainer.knownAuthors.hydrateIfReady()
            conversationController.hydrateIfReady()
        }
        // Lobby updates sit outside the event log, so the list rereads every hosted lobby on load.
        .task {
            await sessionContainer.hostedLobbies.refresh(hosted: conversationController.hostedPrivateGroupIDs)
        }
        // No push says a join request was decided, so the list asks after each one it opens on;
        // an admission seats the group and puts it in the list.
        .task {
            let lobbyRequests = sessionContainer.lobbyRequests
            await lobbyRequests.conversationIDs.concurrentForEach { @MainActor [conversationController] conversationID in
                if let fresh = await conversationController.refreshRequestedGroup(conversationID) {
                    lobbyRequests.reconcile(with: fresh)
                }
            }
        }
        // Every counterpart, not just the rows on screen. A row's own `.task` fires when the row is
        // built, which in a `List` is when it scrolls into view — so without this the avatar below
        // the fold starts downloading at the moment the user is looking at its blurhash.
        .task(id: conversationController.chatListConversations.count) {
            let selfUserID = conversationController.selfUserID
            let subjects: [(subject: ProfileAvatarStore.AvatarSubject, picture: ProfilePicture?)] =
                conversationController.chatListConversations.map { conversation in
                    // A group's row draws the chat's own picture, so that is what gets warmed;
                    // `counterpart(excluding:)` would pick an arbitrary member of it.
                    guard conversation.type != .group,
                          let userID = conversation.counterpart(excluding: selfUserID)?.userID
                    else { return (.chat(conversation.id), conversation.picture) }
                    return (
                        .user(userID),
                        conversation.counterpart(excluding: selfUserID)?.profilePicture
                    )
                }
            sessionContainer.profileAvatars.preload(subjects)
        }
        // Name the group senders a row's roster subset leaves out. Keyed on that set, so it runs when
        // a new last message comes from someone nothing here can name, and not again once the
        // directory has landed them. The reload comes first: `resolve` skips only what the snapshot
        // already holds, and at launch the snapshot has not read the cache yet.
        .task(id: unnamedSenders) {
            guard !unnamedSenders.isEmpty else { return }
            await sessionContainer.knownAuthors.reload()
            await sessionContainer.knownAuthors.resolve(unnamedSenders)
        }
    }

    private var isSelecting: Bool { selection.isActive }

    /// The navigation bar's height: the top safe area inside the stack less the status bar's.
    private var barHeight: CGFloat { max(0, topSafeArea - statusBarInset) }

    /// The shell's title, over the top of the content and scrolling with it. Select mode puts Done
    /// in its place and the count in the bar, so it hides there, keeping its place so nothing under
    /// it moves. A search fades it out rather than sliding it, so the leaving bar never carries it
    /// over the status bar. `shellTitle` takes it out of the accessibility tree in both.
    private var title: some View {
        ShellTabTitle(
            tab: .chat,
            title: "Groups",
            accessibilityIdentifier: "chat-list-title",
            barHeight: barHeight,
            isHidden: searchChrome.hidesHeaderItems,
            hidingAnimation: headerFade
        )
        .opacity(isSelecting ? 0 : 1)
    }

    /// Whether the card's row is in the list: off for select mode, once a search has shown results,
    /// and whenever the cadence hides it.
    private var showsCardRow: Bool {
        showsNotificationsCard && !isSelecting
            && !(searchChrome.hidesBar && (search.normalizedQuery != nil || headerScroll.cardLeftForSearch))
    }

    /// Drops the search's lift and starts the list at the slot, under the docked field, once the card's
    /// row has left the list, so no blank band holds the card's place.
    private func settleUnderDockedField(_ listScroll: ScrollViewProxy) {
        var settle = Transaction()
        settle.disablesAnimations = true
        withTransaction(settle) {
            headerScroll.lift = 0
            listScroll.scrollTo(Self.fieldSlotID, anchor: .top)
        }
    }

    /// How far an open search lifts the list.
    private var searchLift: CGFloat {
        guard !showsSearchButton, searchChrome.hidesBar else { return 0 }
        return headerScroll.lift
    }

    /// Whether the list has the search field: while any chat, listed or archived, is there to search.
    /// The `.tips` sheet keeps its own search button instead.
    private func showsSearchField(_ projection: ChatListProjection<ConversationID>) -> Bool {
        GroupListSearch.offersSearch(in: projection) && !showsSearchButton
    }

    /// The card's row, under the field's slot.
    private static let cardRowID = "group-list-card"

    /// The field's slot row, the list's first, where results start.
    private static let fieldSlotID = "group-list-field-slot"

    /// The height of the iOS 26 system tab bar's pill, measured on a 402pt-wide iPhone.
    private static let tabBarPillHeight: CGFloat = 62

    /// The notifications card's margins: the chat rows' 20 pt sides, 8 pt above and below.
    private static let notificationsCardInsets = EdgeInsets(top: 8, leading: 20, bottom: 8, trailing: 20)

    private var capsuleTransition: AnyTransition {
        reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.9, anchor: .bottom))
    }

    private func selectionActions(for conversations: [Conversation]) -> some View {
        ChatSelectionActions(
            selected: selectedIDs(in: conversations),
            onReadAll: confirmReadAll,
            onMute: { ids in
                muteTarget = MuteTarget(ids: ids)
                setSelecting(false)
            },
            onArchive: { ids in
                archive(ids)
                setSelecting(false)
            },
            onDone: { setSelecting(false) }
        )
    }

    /// Enters or leaves select mode, cross-fading the tab bar and the capsules in one animation.
    /// Entering from a row's long press picks that row in the same transaction, and ends any search,
    /// whose hidden bar would otherwise take select mode's Done with it.
    private func setSelecting(_ isOn: Bool, picking picked: ConversationID? = nil) {
        if isOn { endSearch() }
        let animation: Animation = reduceMotion ? .easeInOut(duration: 0.2) : .spring(duration: 0.4, bounce: 0.15)
        withAnimation(animation) {
            if isOn {
                selection.begin(picking: picked.map { [$0] } ?? [])
            } else {
                selection.end()
            }
        }
    }

    @ToolbarContentBuilder private var toolbarTrailingItems: some ToolbarContent {
        if showsSearchButton {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    router.push(.chatSearch)
                } label: {
                    Image.icon(.magnifyingGlass)
                        .iconSize(24)
                        .foregroundStyle(Color.textMain)
                }
                .accessibilityLabel("Search")
                .accessibilityIdentifier("chat-search-button")
            }
        }
        // The blue circle is the button's own fill, so the bar's glass stays off behind it.
        if #available(iOS 26.0, *) {
            ToolbarItem(placement: .topBarTrailing) { groupMoneyNewChatButton }
                .sharedBackgroundVisibility(.hidden)
        } else {
            ToolbarItem(placement: .topBarTrailing) { groupMoneyNewChatButton }
        }
    }

    private var groupMoneyNewChatButton: some View {
        ShellHeaderCrossfade(tab: .chat, alignment: .center) {
            NewChatButton()
                // A bar Button insets its label 6pt a side even with the glass hidden; plain drops it so the circle sits where the avatar does.
                .buttonStyle(.plain)
        } outgoing: { _ in
            ShellProfileAvatar()
        }
        .shellChromeHidden(searchChrome.hidesHeaderItems, animation: headerFade)
    }

    /// The header items' fade for the way they are heading.
    private var headerFade: Animation? {
        GroupListSearchMotion.headerFade(hiding: searchChrome.hidesHeaderItems)
    }

    // MARK: - Search -

    /// Reads the stored messages for the search.
    private func readSearchMessages() {
        let database = sessionContainer.database
        search.begin(loading: { try await database.searchableMessages() })
    }

    /// A tap on the field: the chrome starts moving, and the keyboard is asked for a turn later so it
    /// rises alongside. Focus in the same frame holds the move until the keyboard starts, a third of
    /// a second on a simulator.
    private func beginSearch() {
        guard !isSelecting else { return }
        // Reopened before Cancel's close landed: the field never lost focus, so the focus change
        // that reads the messages won't come.
        if isSearchFocused { readSearchMessages() }
        moveSearchChrome(open: true, focusOnArrival: true)
    }

    /// Cancel: the chrome starts back in the same frame the list replaces the results, and the
    /// keyboard goes down alongside it.
    private func cancelSearch() {
        search.end()
        moveSearchChrome(open: false)
    }

    /// Moves the bar and the field to or from the search's docked top. The header items fade out as
    /// the open starts, and come back with the bar on the close.
    private func moveSearchChrome(open: Bool, focusOnArrival: Bool = false) {
        guard searchChrome.hidesBar != open else {
            if open, focusOnArrival { isSearchFocused = true }
            return
        }
        let thisMove = searchChrome.beginMove(opening: open)
        let move = GroupListSearchMotion.animation(opening: open, reduceMotion: reduceMotion)
        if open {
            headerScroll.cardLeftForSearch = false
            // Taken before the move and held for it, so the rows under the card meet the docked field.
            headerScroll.lift = GroupListHeaderLayout.lift(
                scrolled: headerScroll.scrolled,
                cardHeight: showsCardRow ? headerScroll.cardHeight ?? 0 : 0,
                fieldHeight: headerScroll.fieldHeight ?? GroupListHeaderLayout.fieldHeightEstimate
            )
            searchChrome.liftFieldOffSlot()
            withAnimation(move) {
                searchChrome.setHidesBar(true)
            }
            // The keyboard rises with the field. Asked in the tap's frame, it holds the move until
            // it starts to slide; a turn later the move is already running.
            if focusOnArrival {
                Task { @MainActor in
                    if searchChrome.isLatestMove(thisMove) { isSearchFocused = true }
                }
            }
        } else {
            headerScroll.cardLeftForSearch = false
            withAnimation(move, completionCriteria: .removed) {
                searchChrome.setHidesBar(false)
            } completion: {
                searchChrome.closeFinished(thisMove)
                guard searchChrome.isLatestMove(thisMove) else { return }
                isSearchFocused = false
                // Keys typed while the field was closing go with it, or they'd hold a query with no Cancel.
                search.end()
            }
            // The keyboard goes down with the close, as the open's rises with it.
            Task { @MainActor in
                if searchChrome.isLatestMove(thisMove) { isSearchFocused = false }
            }
        }
    }

    /// Closes the search: clears the query and puts the keyboard down, including a search whose
    /// open is still moving and has not focused the field yet.
    private func endSearch() {
        searchChrome.cancelPendingMoves()
        isSearchFocused = false
        search.end()
        moveSearchChrome(open: false)
    }

    /// The people a row can be found by, besides its name.
    private func searchPeople(_ conversation: Conversation) -> [String] {
        let knownAuthors = sessionContainer.knownAuthors.snapshot
        return GroupListSearch.people(
            in: conversation,
            selfUserID: conversationController.selfUserID,
            senders: search.senders[conversation.id] ?? [],
            knownName: { knownAuthors.membersByUserID[$0]?.displayName }
        )
    }

    private func snippet(for hit: ChatSearchMessageHit, in conversation: Conversation, query: String) -> GroupListSearch.Snippet {
        let knownAuthors = sessionContainer.knownAuthors.snapshot
        return GroupListSearch.snippet(
            for: hit,
            in: conversation,
            query: query,
            selfUserID: conversationController.selfUserID,
            knownName: { knownAuthors.membersByUserID[$0]?.displayName }
        )
    }

    /// A query's results: the chats it names, then every message it matches, newest first.
    @ViewBuilder
    private func searchResults(
        chats: [GroupListSearch.ChatMatch],
        messages: [ChatSearchMessageHit],
        in searchable: [Conversation],
        query: String
    ) -> some View {
        if !chats.isEmpty {
            searchResultsHeader("Chats")
            ForEach(Array(chats.enumerated()), id: \.element.id) { index, match in
                TipConversationRow(conversation: match.conversation, searchMatch: match) {
                    openChat(match.id)
                }
                .listRowSeparator(index == 0 ? .hidden : .automatic, edges: .top)
                .recipientRowPressHighlight()
            }
        }
        if !messages.isEmpty {
            let byID = Dictionary(searchable.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            searchResultsHeader("Messages")
            ForEach(Array(messages.enumerated()), id: \.element.id) { index, hit in
                if let conversation = byID[hit.conversationID] {
                    GroupListMessageRow(
                        hit: hit,
                        conversation: conversation,
                        snippet: snippet(for: hit, in: conversation, query: query)
                    ) {
                        openMessage(hit)
                    }
                    .listRowSeparator(index == 0 ? .hidden : .automatic, edges: .top)
                    .listRowBackground(Color.clear)
                }
            }
        }
    }

    private func searchResultsHeader(_ title: LocalizedStringKey) -> some View {
        Text(title)
            .font(.appTextMedium)
            .foregroundStyle(Color.textSecondary)
            .accessibilityAddTraits(.isHeader)
            .listRowInsets(EdgeInsets(top: 16, leading: 20, bottom: 8, trailing: 20))
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
    }

    /// Puts the keyboard down before a push, and stops an open still moving from focusing the field
    /// once the pushed screen covers it. Without this, UIKit restores the field's focus on the way
    /// back while the chat is still on top, and the keyboard comes back over the list.
    private func leaveSearchFocus() {
        searchChrome.cancelPendingMoves()
        isSearchFocused = false
    }

    /// Opens a chat at its bottom, putting the keyboard down first.
    private func openChat(_ id: ConversationID) {
        leaveSearchFocus()
        router.push(.tipConversation(id))
    }

    /// Opens a chat at the message a search found, putting the keyboard down first.
    private func openMessage(_ hit: ChatSearchMessageHit) {
        leaveSearchFocus()
        router.push(.chatMessage(hit.conversationID, MessageLanding(messageID: hit.messageID, returnTo: nil)))
    }

    /// The picks, in list order, limited to rows still listed.
    private func selectedIDs(in conversations: [Conversation]) -> [ConversationID] {
        conversations.map(\.id).filter(selection.selected.contains)
    }

    /// Archives `ids` with one toast whose Undo restores all of them.
    private func archive(_ ids: [ConversationID]) {
        guard !ids.isEmpty else { return }
        conversationController.archive(ids)
        toasts.show(.archivedChats(count: ids.count) { conversationController.unarchive(ids) })
    }

    /// Read All asks first: it sends read receipts to every unread chat.
    private func confirmReadAll() {
        sessionContainer.session.dialogItem = .markAllChatsRead {
            conversationController.readAllChats()
            setSelecting(false)
        }
    }

    /// Group senders of the listed rows' last messages that nothing on the device can name yet.
    private var unnamedSenders: [UserID] {
        conversationController.unnamedLastMessageSenders(
            in: conversationController.chatListConversations,
            knownAuthors: sessionContainer.knownAuthors.snapshot
        )
    }

    /// The row's trailing swipe action, which opens the same duration picker as the chat's
    /// settings screen rather than toggling the mute itself.
    private func muteAction(for conversation: Conversation) -> some View {
        let isMuted = conversation.isMuted(at: .now)
        let icon: Icon = isMuted ? .bell2 : .bell2Off
        return Button {
            muteTarget = MuteTarget(ids: [conversation.id])
        } label: {
            SwipeActionLabel(title: isMuted ? "Unmute" : "Mute", icon: icon, glyphColor: .warning)
        }
        // The mute chip's amber-on-amber, not the delete red: nothing is lost by it.
        .tint(.warningSecondary)
        .accessibilityLabel(isMuted ? "Change mute" : "Mute notifications")
    }

    /// The row's outer, full-swipe action: it takes the row out of the list.
    private func archiveAction(for conversation: Conversation) -> some View {
        Button {
            archive([conversation.id])
        } label: {
            SwipeActionLabel(title: "Archive", icon: .archive)
        }
        .tint(.backgroundRow)
        // A swipe action is also a VoiceOver custom action, next to the mute one.
        .accessibilityLabel("Archive chat")
    }

    /// Bridges ``MuteChatSheet``'s dismissal binding onto ``muteTarget``.
    private var isPickingMuteDuration: Binding<Bool> {
        Binding(
            get: { muteTarget != nil },
            set: { if !$0 { muteTarget = nil } }
        )
    }
}

private extension View {

    /// A header row of the list (the card, the field's slot): edge to edge, no separators or fill.
    func headerRow() -> some View {
        listRowInsets(EdgeInsets())
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
    }
}

/// The chat whose mute sheet is open. A wrapper because ``ConversationID`` isn't `Identifiable`,
/// and `.sheet(item:)` keeps the item through the dismissal animation where an optional-backed
/// `isPresented` would blank the sheet's content on the way out.
private struct MuteTarget: Identifiable {
    let ids: [ConversationID]
    var id: [ConversationID] { ids }
}

/// One of the two places select mode's capsules can sit, drawing them only when the tab bar's state
/// puts them there.
///
/// It reads `floatingTabBar` itself, so a push clearing the bar redraws only this view, not the list.
private struct SelectionCapsuleSite<Content: View>: View {

    enum Site {
        /// The list's own bottom inset: no tab bar below (the `.tips` sheet, the pre-iOS 26 pill,
        /// which hides for select mode and clears `floatingTabBar`), or a bar on a side edge.
        case listInset
        /// Over the faded system tab bar, in its pill's slot.
        case tabBarSlot
    }

    let site: Site
    let isTabBarOnSide: Bool
    @ViewBuilder let content: () -> Content

    @Environment(\.floatingTabBar) private var floatingTabBar

    var body: some View {
        let takesTabBarSlot = floatingTabBar != nil && !isTabBarOnSide
        if takesTabBarSlot == (site == .tabBarSlot) {
            content()
        }
    }
}

// MARK: - Swipe action glyphs -

extension Image {
    /// `icon` for a swipe action, baked in `color` as `colorScheme` resolves it, since a swipe action
    /// draws a template label white whatever its style says.
    static func swipeAction(_ icon: Icon, baking color: Color, in colorScheme: ColorScheme) -> Image {
        let tint = UIColor(color).resolvedColor(with: UITraitCollection(userInterfaceStyle: UIUserInterfaceStyle(colorScheme)))
        return Image(uiImage: UIImage.icon(icon).withTintColor(tint, renderingMode: .alwaysOriginal))
    }

    /// `icon` for a swipe action on the faint ``Color/backgroundRow`` fill: the system's white in dark,
    /// baked in ``Color/textMain`` in light, where white vanishes into the fill.
    static func rowSwipeAction(_ icon: Icon, in colorScheme: ColorScheme) -> Image {
        switch colorScheme {
        case .dark:
            .icon(icon)
        case .light:
            swipeAction(icon, baking: .textMain, in: colorScheme)
        @unknown default:
            swipeAction(icon, baking: .textMain, in: colorScheme)
        }
    }
}

// MARK: - NewChatButton -

/// The Chat tab's new-chat affordance, the bar's trailing item.
///
/// It sits in the navigation bar rather than in the content because a scroll
/// edge effect is drawn by the bar's background: without a bar the list met
/// the status bar on a hard line, and with one the list fades under it.
struct NewChatButton: View {

    @Environment(AppRouter.self) private var router

    var body: some View {
        Button {
            router.push(.newPrivateGroup)
        } label: {
            // Bar items get their glass from the system on iOS 26, so this
            // carries no button style of its own. The face is its own blue
            // circle and the bar hides the glass.
            Self.blueGlyph
        }
        .accessibilityLabel("New group")
        .accessibilityIdentifier("new-chat-button")
    }

    /// The Group Money face: the glyph on a solid blue circle, sized to the 44pt glass item it
    /// replaces (node 13729:670).
    static var blueGlyph: some View {
        glyph
            .frame(width: 44, height: 44)
            .background(Circle().fill(Color.blue))
    }

    /// The button's face, which the Money tab's bar also draws while it fades in over Groups.
    /// Always white on the blue fill regardless of appearance.
    static var glyph: some View {
        Image.icon(.plusLarge)
            .iconSize(24)
            .foregroundStyle(.white)
    }
}

// MARK: - NoChatsView -

/// The Chats tab's empty state, shown until the first tip conversation
/// exists — centred in the space between the navigation bar and the tab bar, so
/// it sits at the same height as the tippable-profile intro on this tab.
private struct NoChatsView: View {

    var body: some View {
        VStack(spacing: 12) {
            Image(.Icons.chatBubbleLarge)
                .resizable()
                .scaledToFit()
                .frame(width: 64, height: 64)
                .foregroundStyle(Color.textMain)

            Text("No Chats Yet")
                .font(.appTextLarge)
                .foregroundStyle(Color.textMain)
                .multilineTextAlignment(.center)

            Text("Start a new chat, or share your profile")
                .font(.appTextSmall)
                .foregroundStyle(Color.textSecondary)
                .multilineTextAlignment(.center)
                // Holds the copy to the design's two-line wrap.
                .frame(maxWidth: 220)
        }
        .padding(.horizontal, 20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - TipConversationRow -

/// One tip conversation, on the same row scaffold as the Send list: the
/// counterpart's avatar and name, the last-message preview, and the unread
/// state.
struct TipConversationRow: View {

    let conversation: Conversation
    /// Select mode: nil outside it; otherwise whether the row is picked.
    var selection: Bool? = nil
    /// What a search matched: a person match swaps the preview for a line naming that person; a name
    /// match draws the row as the list does. Nil outside search results.
    var searchMatch: GroupListSearch.ChatMatch? = nil
    let onTap: () -> Void

    @Environment(ConversationController.self) private var conversationController
    @Environment(SessionContainer.self) private var sessionContainer
    @Environment(Session.self) private var session
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    /// What the row's avatar is of: the chat itself for a group, whose roster subset has no single
    /// face to stand for it, and the counterpart for a DM.
    private var avatarSubject: ProfileAvatarStore.AvatarSubject {
        guard conversation.type != .group,
              let userID = conversation.counterpart(excluding: conversationController.selfUserID)?.userID
        else { return .chat(conversation.id) }
        return .user(userID)
    }

    /// The picture the ``avatarSubject`` is fetched from.
    private var avatarPicture: ProfilePicture? {
        conversation.type == .group
            ? conversation.picture
            : conversation.counterpart(excluding: conversationController.selfUserID)?.profilePicture
    }

    var body: some View {
        let counterpart = conversation.counterpart(excluding: conversationController.selfUserID)
        let title = conversationController.displayName(for: conversation)
        let joinRequests = ChatRowJoinRequests(conversationController.joinRequests(for: conversation.id))
        let hasUnreadMessages = conversationController.hasUnreadMessages(conversation)
        let unreadMessageCount = hasUnreadMessages ? conversationController.unreadCount(for: conversation) : nil
        let subtitle = searchPersonLine ?? joinRequests.subtitle(preview: self.subtitle, hasUnreadMessages: hasUnreadMessages)
        // Marked unread counts only when nothing is unread: it draws the dot when no request adds a
        // number, and a real unread count still goes to VoiceOver.
        let isMarkedUnread = !hasUnreadMessages && conversationController.isMarkedUnread(conversation.id)
        let unreadMark = ChatRowUnreadMark(
            hasUnreadMessages: hasUnreadMessages,
            unreadMessageCount: unreadMessageCount,
            joinRequests: joinRequests,
            isMarkedUnread: isMarkedUnread
        )
        // A pending request moves the row up, so the time shown is the one it sorts by.
        let timestamp = conversationController.chatListJoinRequests(for: conversation.id)
            .sortTime(after: conversation.lastActivity)
        // Read once, for the label only — the bell keeps its own clock. A label can't: VoiceOver
        // reads it when it lands on the row, and this view redraws on store changes rather than at
        // the instant a timed mute lapses, so it can be a moment stale.
        let isMuted = conversation.isMuted(at: .now)

        RecipientRowScaffold(
            avatarID: conversation.type == .group
                ? conversation.id.description
                : (counterpart?.userID?.uuidString ?? conversation.id.description),
            title: title,
            subtitle: subtitle,
            imageData: sessionContainer.profileAvatars.data(for: avatarSubject),
            blurhash: avatarPicture?.thumbnailBlurhash,
            accessoryPlacement: .titleLine,
            mute: conversation.viewerState?.mute,
            selection: selection,
            // A search line follows typing; a cross-fade there reads as lag.
            animatesSubtitle: searchMatch == nil,
            accessibilityLabel: accessibilityLabel(
                title: title,
                searchPerson: searchMatch?.person,
                joinRequests: joinRequests.line,
                hasUnreadMessages: hasUnreadMessages || isMarkedUnread,
                unreadMessageCount: unreadMessageCount,
                isMuted: isMuted
            ),
            onTap: onTap
        ) {
            RecipientRowAccessory(
                timestamp: timestamp,
                isUnknown: false,
                unreadMark: unreadMark
            )
        }
        .accessibilityIdentifier(chatTypeIdentifier)
        .task(id: avatarSubject) {
            await sessionContainer.profileAvatars.load(avatarSubject, picture: avatarPicture)
        }
        // Keyed on the watermark and the newest message, the two things the count reads, so a
        // row whose count can't be known yet fetches again when either moves.
        .task(id: UnreadCountSubject(conversation: conversation, selfUserID: conversationController.selfUserID)) {
            await conversationController.resolveUnreadCount(for: conversation)
        }
        // A request's preview names its title, which only the request itself carries, sealed to the chat.
        .task(id: lastRequestID) {
            guard let lastRequestID else { return }
            async let request: Void = sessionContainer.paymentRequests.fetchIfMissing(lastRequestID, in: conversation.id)
            async let seal: Void = sessionContainer.paymentRequests.loadSeal(for: conversation.id)
            _ = await (request, seal)
        }
        // Holding the stored requests and seal before the chat opens lets the transcript word its
        // request cards on the first paint without blocking the main thread.
        .task(id: conversation.id) {
            guard conversation.type == .group else { return }
            async let hydrated: Void = sessionContainer.paymentRequests.hydrate(conversation.id)
            if conversation.isPrivate {
                await sessionContainer.paymentRequests.loadSeal(for: conversation.id)
            }
            await hydrated
        }
    }

    /// The person a search matched, with the matched words in bold, shown in place of the preview.
    private var searchPersonLine: AttributedString? {
        guard let searchMatch, let person = searchMatch.person else { return nil }
        return GroupListSearchEmphasis.line(
            person,
            match: GroupListSearch.match(of: searchMatch.query, in: person),
            emphasis: AppFont.appTextSmall.font(at: dynamicTypeSize)
        )
    }

    private var lastRequestID: PaymentRequestID? {
        guard let message = conversation.lastMessage else { return nil }
        if case .widget(.paymentRequest(let id)) = message.content { return id }
        // A share payment's preview names its request too.
        return message.paymentRequestID
    }

    /// The preview line: the last message, with its "Name:" set apart in bold, or an italic
    /// placeholder for a chat with no message at all ("Nothing yet", or an invitation for a group the
    /// viewer is alone in). A group is created empty, and a blank line there reads as a row still
    /// loading. Only a chat that never had a message gets the placeholder — a last message the preview
    /// declines to quote (a tombstone, an empty body) is not nothing, so it leaves the line off.
    private var subtitle: AttributedString? {
        let knownAuthors = sessionContainer.knownAuthors.snapshot
        if let preview = conversationController.lastMessagePreview(
            for: conversation,
            knownAuthors: knownAuthors,
            viewerAmount: session.displayCurrency.amount,
            requestTitle: { id in
                sessionContainer.paymentRequests.previewTitle(of: id, in: conversation.id)
            },
            requestSubject: { id in
                sessionContainer.paymentRequests.collectionSubject(
                    of: id,
                    in: conversation.id,
                    copy: PaymentRequestCopy(session.displayCurrency)
                )
            },
            isValidRequest: { id, creator in
                sessionContainer.paymentRequests.isWidgetValid(id, in: conversation.id, sentBy: creator)
            },
            currencyName: { session.balance(for: $0)?.name }
        ) {
            var line = AttributedString(preview)
            if let author = previewAuthor(in: preview, knownAuthors: knownAuthors),
               let end = line.characters.index(line.startIndex, offsetBy: author.count, limitedBy: line.endIndex) {
                line[line.startIndex..<end].font = AppFont.appTextSmall.font(at: dynamicTypeSize)
            }
            return line
        }
        guard conversation.lastMessage == nil else { return nil }
        var placeholder = AttributedString(GroupReadyCard.emptyPreview(for: conversation))
        // Not an emphasis intent: the oblique stands in for an italic so the slant matches Android's.
        placeholder.font = .defaultOblique(size: 14, weight: .bold, dynamicTypeSize: dynamicTypeSize)
        return placeholder
    }

    /// The "Name:" a preview opens with when it quotes a message, nil when it has none. Matched
    /// against the names the preview can carry, the viewer's "You" or a group sender's, so a colon
    /// in the message itself ("Meet at 10:30") is never taken for one.
    private func previewAuthor(in preview: String, knownAuthors: KnownAuthorDirectory.Snapshot) -> String? {
        guard !conversationController.isCounterpartTyping(in: conversation.id),
              let message = conversation.lastMessage
        else { return nil }
        switch message.content {
        case .text, .media:
            break
        case .cash, .deleted, .encrypted, .widget, .system:
            return nil
        }
        let names: [String?]
        if message.isFromSelf(conversationController.selfUserID) {
            names = ["You"]
        } else if conversation.type == .group, let senderID = message.senderID {
            names = [
                conversation.members.first { $0.userID == senderID }?.displayName,
                knownAuthors.membersByUserID[senderID]?.displayName,
            ]
        } else {
            return nil
        }
        return names
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .map { "\($0):" }
            .first { preview.hasPrefix("\($0) ") }
    }

    /// Names the row's chat type, so UI tests can tell a tip DM from a group — the label is only a name.
    private var chatTypeIdentifier: String {
        switch conversation.type {
        case .tipDm:     "chat-row-tip-dm"
        case .contactDm: "chat-row-contact-dm"
        case .group:     "chat-row-group"
        }
    }

    /// The row reads as one element, so the bell's own label is discarded — it has to be said here.
    private func accessibilityLabel(
        title: String,
        searchPerson: String?,
        joinRequests: String?,
        hasUnreadMessages: Bool,
        unreadMessageCount: Int?,
        isMuted: Bool
    ) -> String {
        [title, searchPerson, joinRequests, hasUnreadMessages ? unreadLabel(count: unreadMessageCount) : nil, isMuted ? "muted" : nil]
            .compactMap { $0 }
            .joined(separator: ", ")
    }

    /// The count once it's known, else the bare state the dot stands for.
    private func unreadLabel(count: Int?) -> String {
        switch count {
        case .some(1): "1 unread message"
        case .some(let count) where count > 1: "\(count) unread messages"
        case .some, .none: "unread messages"
        }
    }
}

extension TipConversationRow: Equatable {
    /// Rows are equal when they draw the same chat in the same select state and search match.
    /// `onTap` is left out: every caller's closure acts on `conversation` alone, so an older copy
    /// does the same thing.
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.conversation == rhs.conversation
            && lhs.selection == rhs.selection
            && lhs.searchMatch == rhs.searchMatch
    }
}

/// What a row's unread count reads: the viewer's READ watermark and the newest message.
private struct UnreadCountSubject: Equatable {
    let readPointer: MessageID?
    let lastMessageID: MessageID?

    init(conversation: Conversation, selfUserID: UserID?) {
        readPointer = conversation.selfReadPointer(for: selfUserID)
        lastMessageID = conversation.lastMessage?.id
    }
}
