//
//  AppRouter.swift
//  Flipcash
//
//  Created by Raul Riera on 2026-04-27.
//

import Foundation
import SwiftUI
import FlipcashCore

private let logger = Logger(label: "flipcash.router")

/// Centralised navigation state for the app. Each top-level modal sheet
/// (`SheetPresentation`) owns a NavigationStack whose path is stored here
/// per `Stack`. Sheet swaps preserve other stacks' paths so reopening a
/// previously-visible sheet restores its state.
///
/// Paths are stored as `NavigationPath` (type-erased) so a single stack
/// can carry destinations of more than one Hashable type — for example,
/// the Wallet stack carries `Destination` cases at the top level and
/// `WithdrawNavigationPath` cases for the multi-step withdraw flow.
/// This avoids nested `NavigationStack`s, which crash with
/// `comparisonTypeMismatch` on push/pop/push cycles.
///
/// The router supports nested sheets: `presentedSheets` is an ordered stack
/// where the bottom entry is the root sheet (mounted at app root) and any
/// entries above visually stack on top via `.appRouterNestedSheet` modifiers
/// applied inside each parent sheet's content tree. SwiftUI requires nested
/// sheets to be presented from within the parent's view tree — they cannot
/// be siblings at the root.
///
/// All mutators log at INFO via `flipcash.router`. The bindable subscript
/// funnels SwiftUI's automatic writes (e.g., swipe-back) through `setPath`,
/// so every observable state change produces exactly one log line.
@Observable
@MainActor
final class AppRouter {

    /// Approximate duration of a SwiftUI `.sheet` / `.fullScreenCover` dismiss
    /// animation. Used to sequence state mutations that must land *after* a
    /// dismiss has fully cleared the view tree — e.g. nilling a cover's
    /// `item` binding without staging a separate cover-dismiss animation, or
    /// mutating bill state so it enters fresh on the revealed ScanScreen.
    static let dismissAnimationDuration: Duration = .milliseconds(400)

    /// Names one presentation of a sheet. Presenting an equal sheet again after it closed gives it
    /// a new id, so a late result from the closed one can tell the two apart.
    struct SheetPresentationID: Hashable, Sendable {
        fileprivate let value = UUID()
    }

    /// The presented sheets with the presentation each belongs to, bottom-first.
    private var presentations: [(sheet: SheetPresentation, id: SheetPresentationID)] = []

    /// Stack of presented sheets, bottom-first. `.first` is the root sheet
    /// (mounted at app root); `.last` is topmost (visible). Empty when no
    /// sheet is presented.
    var presentedSheets: [SheetPresentation] { presentations.map(\.sheet) }

    /// The presentation of the top sheet, when the top sheet is `sheet`.
    func topPresentation(of sheet: SheetPresentation) -> SheetPresentationID? {
        guard let top = presentations.last, top.sheet == sheet else { return nil }
        return top.id
    }

    /// Topmost (currently visible) sheet, or nil if no sheet is presented.
    var presentedSheet: SheetPresentation? { presentedSheets.last }

    /// Root sheet — the one mounted at the app root. Distinct from
    /// `presentedSheet` when nested sheets are present.
    var rootSheet: SheetPresentation? { presentedSheets.first }

    private var paths: [Stack: NavigationPath] = [:] {
        didSet { lastPush = nil }
    }

    /// The destination `push` last appended, and onto which stack. Any other change
    /// to `paths` clears it, so it names the top of that stack whenever it is set.
    @ObservationIgnored private var lastPush: (stack: Stack, destination: Destination)?
    @ObservationIgnored private var pendingCollapse: (stack: Stack, destination: Destination, count: Int)?

    /// The stack owned by the currently-selected tab. A tab is the active
    /// surface without being a *sheet*, so `presentedSheet` is nil while a tab
    /// is showing; the topmost-stack mutators (`push`, `popTopmost`, …) fall
    /// back to this so in-tab navigation lands on the right stack.
    /// `HomeTabView` keeps it in sync with the selected tab.
    var activeTabStack: Stack?

    /// A token the wallet should open in its expanded card state, rather than
    /// as a pushed screen. Deep links use this so following a link lands where
    /// tapping the card would, chrome and dismissal included. The wallet clears
    /// it once opened.
    var requestedCardMint: PublicKey?

    /// Bumped when a completed flow launched from a token's expanded card
    /// (Convert, Get) wants that card overlay dismissed so the user lands back
    /// on the wallet rather than the token info screen. The wallet observes this
    /// and closes the card; it's a no-op when no card is open (e.g. currency
    /// info was reached by a pushed deep link instead of the card overlay).
    var requestedCardDismiss: Int = 0

    /// Dismisses the wallet's expanded-card overlay, if one is open.
    func dismissExpandedCard() {
        requestedCardDismiss &+= 1
    }

    /// A tab the router wants brought forward. `HomeTabView` selects it and
    /// clears this. Deep-link routing only; nothing else drives tab selection.
    /// Named by tab rather than stack so Scan, which owns no stack, can be asked for.
    var requestedTab: HomeTab?

    /// The stack that `push`/`pop`-style calls target: the presented sheet's
    /// stack, or — when no sheet is up and a tab is the active surface — the
    /// active tab's stack.
    var topmostStack: Stack? { presentedSheet?.stack ?? activeTabStack }

    /// Stacks whose owning sheet was explicitly dismissed (close button,
    /// swipe-down, or programmatic `dismissSheet`) since the last presentation
    /// of that stack. The next `present(_:)` or `presentNested(_:)` on a sheet
    /// whose stack is in this set clears the stack's `NavigationPath` so
    /// re-opening starts at root. Sheet swaps at the root level don't add to
    /// the set, so swap-back preserves the prior path. Keyed by `Stack` (not
    /// `SheetPresentation`) because the path is per-stack and payload-equality
    /// would miss "different `.buy(mint)`" re-opens that share the same stack.
    private var dismissedStacks: Set<Stack> = []

    /// Whether a sheet popped by `dismissSheet()` is still animating out. Cleared by the
    /// sheet hosts' `onDismiss` (via `sheetDidFinishDismissing()`) or by the next presentation.
    private(set) var isSheetDismissing = false

    /// Called from a hosting `.sheet`'s `onDismiss`, once its dismiss animation has finished.
    func sheetDidFinishDismissing() {
        isSheetDismissing = false
    }

    init() {}

    /// Bindable per-stack `NavigationPath`. Drives `NavigationStack(path: $router[.balance])`.
    /// Writes funnel through the binding-setter `setPath` so SwiftUI's automatic
    /// mutations (e.g., swipe-back) also log.
    subscript(stack: Stack) -> NavigationPath {
        get { paths[stack, default: NavigationPath()] }
        set { setPath(newValue, on: stack) }
    }

    // MARK: - Stack mutators

    /// Pushes onto whatever stack is topmost — the presented sheet's stack, or
    /// the active tab's when no sheet is up. With nested sheets, that's the
    /// nested sheet's stack: pushes always land on the visible NavigationStack,
    /// never on a stack hidden underneath.
    ///
    /// No-op with a warning if there is no topmost stack — pushes onto a hidden
    /// stack would silently corrupt that stack's path until the user later
    /// surfaces it.
    ///
    /// Pushing the destination already on top of the stack is a no-op, so a
    /// repeated tap can't stack a second copy of the same screen.
    ///
    /// Cross-stack navigation is `navigate(to:)`'s job, not `push`'s.
    func push(_ destination: Destination) {
        guard let stack = topmostStack else {
            logger.warning("Push attempted with no topmost stack", metadata: [
                "destination": "\(destination)",
            ])
            return
        }
        // Repeated taps land before the push transition finishes; each would stack
        // another copy of the same screen.
        if let lastPush, lastPush.stack == stack, lastPush.destination == destination {
            logger.info("Duplicate push dropped", metadata: navigationMetadata(stack: stack, destination: destination))
            return
        }
        paths[stack, default: NavigationPath()].append(destination)
        lastPush = (stack, destination)
        logger.info("Push", metadata: navigationMetadata(stack: stack, destination: destination))
    }

    /// Pushes any Hashable value onto the topmost stack. Used by sub-flows
    /// whose destination types live outside `AppRouter.Destination` (e.g.,
    /// `WithdrawNavigationPath`, `BuyFlowPath`), so a single stack can carry
    /// mixed types without nesting `NavigationStack`s. No-op with a warning
    /// if there is no topmost stack.
    func pushAny<H: Hashable>(_ value: H) {
        guard let stack = topmostStack else {
            logger.warning("Push (sub-flow) attempted with no topmost stack", metadata: [
                "type": "\(type(of: value))",
            ])
            return
        }
        pushAny(value, on: stack)
    }

    /// Pushes any Hashable value onto `stack`, named rather than inferred from
    /// what is topmost. For multi-step sub-flows that resolve their host stack
    /// once at the start and then measure their own depth against it (e.g. the
    /// onramp verification steps): inferring per push would let a later step
    /// land on a different stack from the one the flow is counting, which reads
    /// as the flow having been unwound.
    ///
    /// Prefer `pushAny(_:)` for a single push onto the visible stack.
    func pushAny<H: Hashable>(_ value: H, on stack: Stack) {
        paths[stack, default: NavigationPath()].append(value)
        logger.info("Push (sub-flow)", metadata: [
            "stack": "\(stack)",
            "type": "\(type(of: value))",
        ])
    }

    func pop(on stack: Stack) {
        guard !(paths[stack]?.isEmpty ?? true) else { return }
        paths[stack]?.removeLast()
        logger.info("Pop", metadata: ["stack": "\(stack)"])
    }

    /// Pops the topmost destination from whichever stack the currently-
    /// presented sheet hosts. Symmetric with `push(_:)`. Used by callers
    /// that need to dismiss a state-driven screen on operation completion
    /// without hand-stamping which stack it lives on (the Phantom flow
    /// screen, for instance, can ride on `.buy` or the Wallet tab's `.balance`).
    func popTopmost() {
        guard let stack = topmostStack else { return }
        pop(on: stack)
    }

    /// What every share-to-chats sheet does once a send lands: the sheet has already closed itself,
    /// and the chat picked first opens on the current stack.
    func openSharedChat(_ id: ConversationID) {
        push(.tipConversation(id))
    }

    /// Pops up to `count` destinations from whichever stack the presented sheet (or active tab) hosts.
    func popTopmost(_ count: Int) {
        guard let stack = topmostStack else { return }
        popLast(count, on: stack)
    }

    /// Atomic replace of the topmost destination on whichever stack is
    /// topmost: pops the current top, then pushes
    /// `value` in a single mutation. Mirrors the `push` / `pushAny` split —
    /// this is the sub-flow variant that accepts any `Hashable` so sub-flow
    /// path types (e.g. `BuyFlowPath`) can be swapped in. Used for "swap
    /// this screen for the next one" hand-offs (e.g. PhantomFlow →
    /// SwapProcessing on success) where leaving the old screen on the stack
    /// underneath would let a back-swipe reveal a dead UI.
    ///
    /// No-op with a warning if there is no topmost stack.
    func replaceTopmostAny<H: Hashable>(_ value: H) {
        guard let stack = topmostStack else {
            logger.warning("replaceTopmostAny attempted with no topmost stack", metadata: [
                "type": "\(type(of: value))",
            ])
            return
        }
        var path = paths[stack, default: NavigationPath()]
        if !path.isEmpty { path.removeLast() }
        path.append(value)
        paths[stack] = path
        logger.info("Replace topmost (sub-flow)", metadata: [
            "stack": "\(stack)",
            "type": "\(type(of: value))",
        ])
    }

    func popToRoot(on stack: Stack) {
        guard !(paths[stack]?.isEmpty ?? true) else { return }
        paths[stack] = NavigationPath()
        logger.info("Reset stack", metadata: ["stack": "\(stack)"])
    }

    /// Resets whichever stack the currently-presented sheet hosts to its root — the stack-agnostic
    /// counterpart to `popToRoot(on:)`, mirroring `popTopmost()`. Used by completion handlers that
    /// must unwind to the host stack's root without hand-stamping which stack they're on (e.g. the
    /// withdraw flow, reachable from the Wallet, a deeplinked chat, or the recipient picker).
    func popToRoot() {
        guard let stack = topmostStack else { return }
        popToRoot(on: stack)
    }

    /// Pops up to `count` items from the top of `stack`. Used by sub-flows
    /// (e.g., `WithdrawViewModel.popToEnterAmount`) that need to unwind a
    /// known number of substeps.
    func popLast(_ count: Int, on stack: Stack) {
        let available = paths[stack, default: NavigationPath()].count
        let actual = min(count, available)
        guard actual > 0 else { return }
        for _ in 0..<actual {
            paths[stack]?.removeLast()
        }
        logger.info("Pop multiple", metadata: [
            "stack": "\(stack)",
            "count": "\(actual)",
        ])
    }

    /// A position on a stack: the stack and how many destinations it held.
    struct StackPosition: Hashable {
        let stack: Stack
        let depth: Int
    }

    /// The position just beneath the topmost stack's top destination — where a pushed flow whose
    /// first screen is on top returns to when it finishes. `nil` when there is no topmost stack.
    func positionBeneathTopmost() -> StackPosition? {
        guard let stack = topmostStack else { return nil }
        return StackPosition(stack: stack, depth: max(self[stack].count - 1, 0))
    }

    /// The topmost stack and how many destinations it holds — the position of the screen on top of it.
    /// `nil` when there is no topmost stack.
    func positionOfTopmost() -> StackPosition? {
        guard let stack = topmostStack else { return nil }
        return StackPosition(stack: stack, depth: self[stack].count)
    }

    /// Whether `position` is still the topmost stack's top, so nothing has been pushed over it and no
    /// other tab or sheet is in front.
    func isTopmost(_ position: StackPosition) -> Bool {
        positionOfTopmost() == position
    }

    /// Pops `position.stack` back down to `position.depth`, leaving whatever sat beneath intact.
    func popTo(_ position: StackPosition) {
        popLast(self[position.stack].count - position.depth, on: position.stack)
    }

    /// Pops a finished pushed flow back to where it was launched, closing the wallet's expanded
    /// card when the flow was launched from a stack root, where the card sits. With no recorded
    /// position it falls back to the topmost stack's root.
    func finishPushedFlow(launchedFrom position: StackPosition?) {
        guard let position else {
            popToRoot()
            dismissExpandedCard()
            return
        }
        popTo(position)
        if position.depth == 0 {
            dismissExpandedCard()
        }
    }

    /// Replaces the entire path on `stack` with the given typed destinations.
    /// Used for cross-stack jumps like `navigate(to:)` where the leaf is set
    /// fresh.
    func setPath(_ destinations: [Destination], on stack: Stack) {
        var newPath = NavigationPath()
        for destination in destinations { newPath.append(destination) }
        let oldPath = paths[stack, default: NavigationPath()]
        guard oldPath != newPath else { return }
        paths[stack] = newPath
        logger.info("Set path", metadata: navigationMetadata(stack: stack, destination: destinations.last))
    }

    /// Pushes `destination` over the current top as a normal forward push and remembers the
    /// resulting depth, so `collapseTopmostPath(toTop:)` can later drop everything beneath it.
    /// Replacing the path outright would animate as a pop whenever the new path is shorter.
    func pushForCollapse(_ destination: Destination) {
        guard let stack = topmostStack else {
            logger.warning("Push for collapse attempted with no topmost stack", metadata: [
                "destination": "\(destination)",
            ])
            return
        }
        paths[stack, default: NavigationPath()].append(destination)
        pendingCollapse = (stack, destination, paths[stack, default: NavigationPath()].count)
        lastPush = (stack, destination)
        logger.info("Push", metadata: navigationMetadata(stack: stack, destination: destination))
    }

    /// Once the push from `pushForCollapse(_:)` has settled, removes everything beneath
    /// `destination` so the stack becomes `[destination]`. Removing views under the visible top
    /// is not animated. Does nothing if the stack changed in the meantime (the user already
    /// popped or something else was pushed), so it never discards a screen the user is on.
    func collapseTopmostPath(toTop destination: Destination) {
        guard let pending = pendingCollapse, pending.destination == destination else { return }
        pendingCollapse = nil
        guard paths[pending.stack, default: NavigationPath()].count == pending.count else { return }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            setPath([destination], on: pending.stack)
        }
        lastPush = (pending.stack, destination)
    }

    /// SwiftUI binding setter — fires when the NavigationStack writes a new
    /// path back through the binding (system swipe-back, NavigationLink
    /// activation, programmatic `dismiss()`). Distinguished from explicit
    /// `setPath(_:on:)` so a trail differentiates "user gesture" from
    /// "intent-driven jump".
    private func setPath(_ newPath: NavigationPath, on stack: Stack) {
        let oldPath = paths[stack, default: NavigationPath()]
        guard oldPath != newPath else { return }
        paths[stack] = newPath
        logger.info("Path changed externally", metadata: ["stack": "\(stack)"])
    }

    // MARK: - Sheet mutators

    /// Presents `sheet` as the root sheet.
    ///
    /// Semantics:
    /// - Already at this exact state (`presentedSheets == [sheet]`) → idempotent.
    /// - Same root with nested sheets above → pop the nested(s), keep root.
    ///   `present(.give)` while `[.give, .buy(mint)]` is up → `[.give]`.
    /// - Different root (with or without nested above) → dismiss everything,
    ///   present new root.
    ///
    /// If the new root's stack was previously dismissed (sits in
    /// `dismissedStacks`), its path is cleared synchronously *before* the
    /// sheet mounts — so a re-open lands at root. A sheet swap (presenting a
    /// different sheet without going through `dismissSheet` first) leaves
    /// both paths intact, preserving the original "swap-and-return" behaviour.
    func present(_ sheet: SheetPresentation) {
        if presentedSheets == [sheet] { return }

        let previousTop = presentedSheet

        if presentedSheets.first == sheet {
            // Same root, nested above → pop nested(s), keep root path intact.
            for nested in presentedSheets.dropFirst() {
                dismissedStacks.insert(nested.stack)
            }
            presentations.removeLast(presentations.count - 1)
            logger.info("Presented sheet (popped nested above same root)", metadata: [
                "sheet": "\(sheet)",
                "previousSheet": "\(previousTop.map(String.init(describing:)) ?? "<none>")",
            ])
            return
        }

        // Different root: nested sheets above (if any) are dismissed — their
        // paths clear on next re-open. The replaced root is left out of
        // `dismissedStacks` so a future `present(_:)` of the old root restores
        // its path (swap-back semantics).
        for nested in presentedSheets.dropFirst() {
            dismissedStacks.insert(nested.stack)
        }

        if dismissedStacks.remove(sheet.stack) != nil {
            paths[sheet.stack] = NavigationPath()
        }

        presentations = [(sheet, SheetPresentationID())]
        isSheetDismissing = false
        logger.info("Presented sheet", metadata: [
            "sheet": "\(sheet)",
            "previousSheet": "\(previousTop.map(String.init(describing:)) ?? "<none>")",
        ])
    }

    /// Presents a group's Invite People sheet over whatever is showing: the root sheet over a tab,
    /// or stacked over a chat that is itself in a sheet.
    func presentInvitePeople(_ conversationID: ConversationID) {
        if presentedSheets.isEmpty {
            present(.invitePeople(conversationID))
        } else {
            presentNested(.invitePeople(conversationID))
        }
    }

    /// Appends `sheet` on top of the current top, stacking visually. Requires
    /// at least one sheet already presented (no-op + warning otherwise — the
    /// caller should `present(_:)` a root first, not promote-implicitly).
    ///
    /// Semantics:
    /// - Stack empty → no-op + warning.
    /// - Same sheet already on top → idempotent.
    /// - Same case different payload on top (e.g., `.buy(A)` → `.buy(B)`) →
    ///   swap the top entry and clear the shared stack's path so the new
    ///   payload mounts at root.
    /// - Otherwise → append.
    ///
    /// Path-clear-on-reopen applies identically to nested sheets: if the
    /// presented sheet's stack sits in `dismissedStacks`, its path is cleared
    /// synchronously before mount.
    func presentNested(_ sheet: SheetPresentation) {
        guard !presentedSheets.isEmpty else {
            logger.warning("presentNested attempted with no sheet presented; call present(_:) first", metadata: [
                "sheet": "\(sheet)",
            ])
            return
        }

        if presentedSheets.last == sheet { return }

        if let top = presentedSheets.last,
           top != sheet,
           top.caseKind == sheet.caseKind {
            // Same case kind on top with a different payload — swap. The
            // displaced and new values share a stack, so its path belonged to
            // the old payload and must clear before the new payload mounts.
            paths[sheet.stack] = NavigationPath()
            presentations[presentations.count - 1] = (sheet, SheetPresentationID())
            logger.info("Presented nested sheet (swapped same-case top)", metadata: [
                "sheet": "\(sheet)",
                "displaced": "\(top)",
            ])
            return
        }

        if dismissedStacks.remove(sheet.stack) != nil {
            paths[sheet.stack] = NavigationPath()
        }

        presentations.append((sheet, SheetPresentationID()))
        isSheetDismissing = false
        logger.info("Presented nested sheet", metadata: [
            "sheet": "\(sheet)",
            "depth": "\(presentedSheets.count)",
        ])
    }

    /// Presents the Add Money sheet — as the root sheet when nothing is
    /// presented, stacked on top of the current sheet otherwise. `source`
    /// names the entry point on the funnel's opened event.
    func presentAddMoney(_ context: AddMoneyContext, source: Analytics.AddMoneySource) {
        Analytics.addMoneyOpened(source: source)
        if presentedSheets.isEmpty {
            present(.addMoney(context))
        } else {
            presentNested(.addMoney(context))
        }
    }

    /// Presents the Send Cash amount sheet — as the root sheet when nothing is
    /// presented (the chat lives inside a tab's nav stack), stacked on top of
    /// the current sheet otherwise (the chat was itself opened as a sheet, e.g.
    /// from the scanner's tips flow). Either way, dismissing it reveals the chat.
    func presentSendAmount(_ target: SendTarget) {
        if presentedSheets.isEmpty {
            present(.sendAmount(target))
        } else {
            presentNested(.sendAmount(target))
        }
    }

    /// Whether the Add Money sheet is stacked directly over the buy sheet.
    var isAddMoneyOverBuy: Bool {
        guard presentedSheets.count >= 2 else { return false }
        guard case .addMoney = presentedSheets[presentedSheets.count - 1],
              case .buy = presentedSheets[presentedSheets.count - 2] else { return false }
        return true
    }

    /// The stack the deposit flow pushes onto once a method is chosen from the
    /// Add Money picker: the sheet directly beneath the picker, or — when the
    /// picker is the root sheet over a tab — that tab's stack. `nil` when
    /// nothing sits beneath the picker (e.g. opened over the Scan tab via the
    /// no-balance gate); the picker then falls back to its own flow sheet since
    /// there is no navigation stack to host the push.
    var addMoneyPushStack: Stack? {
        if presentedSheets.count >= 2 {
            return presentedSheets[presentedSheets.count - 2].stack
        }
        return activeTabStack
    }

    /// Dismisses the topmost sheet. If only the root remains, this dismisses
    /// the root (same as the pre-nested behaviour). With nested sheets, only
    /// the topmost is popped — the root stays presented.
    ///
    /// The dismissed sheet is marked "explicitly closed" so the next
    /// presentation of the same value clears its stack path. The path itself
    /// is left untouched here — the dismissing sheet keeps its current
    /// contents through the slide-down animation, and the clear happens on
    /// re-open instead.
    /// Dismisses the sheet `presentation` names only while it is still on top. A late result from a
    /// sheet the user already closed then leaves whatever is on top now in place, even when the user
    /// has reopened an equal sheet.
    func dismissSheet(_ presentation: SheetPresentationID) {
        guard let top = presentations.last, top.id == presentation else {
            logger.info("Skipped dismissing a sheet that is no longer on top", metadata: [
                "remainingDepth": "\(presentations.count)",
            ])
            return
        }
        dismissSheet()
    }

    func dismissSheet() {
        guard let dismissing = presentations.popLast()?.sheet else { return }
        isSheetDismissing = true
        dismissedStacks.insert(dismissing.stack)
        logger.info("Dismissed sheet", metadata: [
            "sheet": "\(dismissing)",
            "remainingDepth": "\(presentedSheets.count)",
        ])
    }

    // MARK: - Logging helpers

    /// Builds the standard navigation log metadata: `stack`, `destination`,
    /// and (when the destination carries a `PublicKey` or similar) `payload`.
    /// Shared by `push` and `setPath` so the trail format stays consistent and
    /// the conditional payload-add lives in one place.
    private func navigationMetadata(stack: Stack, destination: Destination?) -> Logger.Metadata {
        var metadata: Logger.Metadata = [
            "stack": "\(stack)",
            "destination": "\(destination.map(String.init(describing:)) ?? "<empty>")",
        ]
        if let payload = destination?.payload {
            metadata["payload"] = "\(payload)"
        }
        return metadata
    }

    // MARK: - Cross-stack navigation

    /// Cross-stack navigation. Presents the destination's `owningStack` as the
    /// root sheet (dismissing any nested sheets above) and sets `[destination]`
    /// as the only path entry on that stack. Other stacks' paths are preserved
    /// underneath.
    ///
    /// Call this from deeplinks, push notifications, and any programmatic
    /// redirect that should land the user *on* the destination regardless of
    /// where they currently are.
    ///
    /// > Note: `DestinationView` applies `.id(mint)` to `CurrencyInfoScreen`
    /// > so leaf swaps from `[currencyInfo(A)]` to `[currencyInfo(B)]` rebuild
    /// > the destination with fresh `@State` rather than reusing the previous
    /// > view's view model.
    func navigate(to destination: Destination) {
        let targetStack = destination.owningStack

        var expected = NavigationPath()
        expected.append(destination)

        // A stack a tab owns is reached by bringing that tab forward. Presenting
        // its sheet instead lays a second copy of the surface over the tab that
        // already holds it — a token link, for instance, ends up in a sheet with
        // no tab bar rather than pushed on the wallet. Checked before the sheet
        // lookup below, since a tab stack need not have a sheet of its own.
        if targetStack.isTabHosted {
            let alreadyThere = presentedSheets.isEmpty
                            && activeTabStack == targetStack
                            && paths[targetStack, default: NavigationPath()] == expected
            guard !alreadyThere else { return }

            while !presentedSheets.isEmpty { dismissSheet() }
            requestedTab = HomeTab(hosting: targetStack)
            setPath([destination], on: targetStack)
            logger.info("Routed to tab stack", metadata: [
                "stack": "\(targetStack)",
                "destination": "\(destination)",
            ])
            return
        }

        // Every non-tab owning stack has a sheet — `.buy` and friends are
        // nested-only and never an owning stack — so a nil here is a misroute.
        guard let targetSheet = targetStack.sheet else {
            logger.warning("navigate(to:) hit a stack with no sheet — destination is misrouted", metadata: [
                "stack": "\(targetStack)",
                "destination": "\(destination)",
            ])
            return
        }

        let alreadyThere = presentedSheets == [targetSheet]
                        && paths[targetStack, default: NavigationPath()] == expected
        guard !alreadyThere else { return }

        // present(_:) handles dismiss-nested-then-swap-root semantics.
        present(targetSheet)
        setPath([destination], on: targetStack)
    }

    /// Like `navigate(to:)`, but when the destination's stack is already the visible surface the
    /// destination is pushed onto it rather than replacing its path, so backing out returns to the
    /// screen the user was on when the link was followed.
    func navigateOver(_ destination: Destination) {
        guard canNavigateOver(destination) else {
            navigate(to: destination)
            return
        }
        push(destination)
    }

    /// Whether `navigateOver(_:)` would push `destination` onto the visible surface rather than
    /// replace its stack's path.
    func canNavigateOver(_ destination: Destination) -> Bool {
        presentedSheets.isEmpty && activeTabStack == destination.owningStack
    }

    /// Brings `tab` forward at its root: dismisses presented sheets and clears the
    /// tab's own stack. What a tab deep link does. The You tab is a pushed page now, so
    /// `/tab/you` opens it over Money instead.
    func showTab(_ tab: HomeTab) {
        while !presentedSheets.isEmpty { dismissSheet() }
        switch tab {
        case .tipCard:
            showOwnProfileOverMoney()
            return
        case .scan, .chat, .wallet:
            break
        }
        if let stack = tab.pushStack { setPath([], on: stack) }
        requestedTab = tab
        logger.info("Routed to tab", metadata: ["tab": "\(tab)"])
    }

    /// Surfaces the wallet at its root — where a grabbed deposit lands after
    /// "Put in Wallet".
    ///
    /// Closes an expanded token card too: the wallet's own overlay is not a
    /// pushed screen, so clearing the stack alone would leave it covering the
    /// balance the deposit is about to move.
    func showWallet() {
        dismissExpandedCard()

        // `requestedTab` covers the gap before `HomeTabView` selects the
        // tab and publishes `activeTabStack` — until then the request is in
        // flight, not yet arrived.
        let alreadyThere = presentedSheets.isEmpty
                        && activeTabStack == .balance
                        && self[.balance].isEmpty
        guard !alreadyThere, requestedTab != .wallet else { return }

        while !presentedSheets.isEmpty { dismissSheet() }
        setPath([], on: .balance)
        requestedTab = .wallet
        logger.info("Routed to wallet", metadata: ["stack": "\(Stack.balance)"])
    }

    /// Surfaces the user's own profile, the entry for own-profile links, scans and mentions.
    /// Kept under this name for its callers; see `showOwnProfile()`.
    func showOwnTipCard() {
        showOwnProfile()
    }

    /// Shows You as a pushed page over the visible tab, so Back returns to the screen the user
    /// was on; with no tab stack visible (Scan, a cold-start link) it pushes You over Money's root,
    /// so Back goes home.
    ///
    /// Idempotent: the scanner decodes a tipcode every frame until its camera tears down, so
    /// arriving is not allowed to push or re-request again.
    func showOwnProfile() {
        while !presentedSheets.isEmpty { dismissSheet() }

        switch activeTabStack {
        case .some(.you):
            // The legacy You layer is up: it already shows the profile at its root.
            setPath([], on: .you)
            logger.info("Routed to own profile", metadata: ["stack": "\(Stack.you)"])
        case .some(let stack):
            // `push` drops a repeat of the destination already on top.
            push(.ownProfile)
            logger.info("Routed to own profile", metadata: ["stack": "\(stack)"])
        case .none:
            showOwnProfileOverMoney()
        }
    }

    /// Brings Money forward with You pushed over its root, which the `/tab/you` link and a
    /// scan from the off-bar Scan layer land on.
    private func showOwnProfileOverMoney() {
        var expected = NavigationPath()
        expected.append(Destination.ownProfile)

        // `requestedTab` covers the gap before `HomeTabView` selects the tab and publishes
        // `activeTabStack`; until then the request is in flight, not yet arrived.
        let inFlight = requestedTab == .wallet && self[.balance] == expected
        guard !inFlight else { return }

        setPath([.ownProfile], on: .balance)
        // `setPath` clears `lastPush`; naming the new top lets a repeat `push(.ownProfile)`
        // after the tab lands be dropped as a duplicate.
        lastPush = (.balance, .ownProfile)
        requestedTab = .wallet
        logger.info("Routed to own profile", metadata: ["stack": "\(Stack.balance)"])
    }
}
