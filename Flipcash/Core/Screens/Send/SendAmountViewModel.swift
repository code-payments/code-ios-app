//
//  SendAmountViewModel.swift
//  Flipcash
//

import SwiftUI
import FlipcashUI
import FlipcashCore

private let logger = Logger(label: "flipcash.send-amount")

@Observable
final class SendAmountViewModel {

    /// Result of a send attempt. `.success` and `.recipientNotFound` both dismiss
    /// the sheet back to the chat; `.failed` keeps it on amount entry. Error copy
    /// is surfaced internally via `session.dialogItem`.
    enum SendOutcome: Equatable {
        case success
        case recipientNotFound
        case failed
        /// The payment that opened a pending DM went out but its result never came back, so it may
        /// have moved money. The sheet closes without a retry and the DM shows what happened.
        case unconfirmed

        /// Whether the payment that opens a DM went out, so the screen behind the sheet should go
        /// to the chat once its record arrives. Only `.success` shows the confirmed checkmark.
        var opensChat: Bool {
            switch self {
            case .success, .unconfirmed:     true
            case .recipientNotFound, .failed: false
            }
        }
    }

    enum Error: Swift.Error {
        /// The send reached submission with nothing to spend from — no balance
        /// resolved, or the resolved balance can't price the entered amount.
        case noSpendableBalance
    }

    var enteredAmount: String = ""

    var depositMint: PublicKey?

    /// The subtitle of the `You're $X Short` dialog.
    @ObservationIgnored var shortfallSubtitle = "Add more cash, or try again with a lower amount"

    /// Whether a payment that throws after submission shows `Couldn't Send`. A caller that shows
    /// its own failure state turns it off.
    @ObservationIgnored var showsSendFailureDialog = true

    @ObservationIgnored let session: Session
    @ObservationIgnored let ratesController: RatesController
    @ObservationIgnored let conversationController: ConversationController
    @ObservationIgnored let sender: any DirectSending
    @ObservationIgnored let resolver: any RecipientResolving
    @ObservationIgnored let cashLinkSender: any CashLinkSending
    @ObservationIgnored let poster: any ChatMessagePosting
    @ObservationIgnored let target: SendTarget
    @ObservationIgnored private let flipClient: FlipClient
    /// Opens a pending DM on the final confirmation of its first payment.
    @ObservationIgnored private let pendingDMOpener: PendingDMOpener
    /// The account this sheet opened for. A payment that opens a DM goes only while it still holds
    /// the session.
    @ObservationIgnored private let sheetOwner: UserID
    @ObservationIgnored private let amountValidator = AmountValidator()

    /// The tip recipient's profile, which carries the fee they charge to open a
    /// DM. Nil for a contact send, and until a fetch lands for a recipient the
    /// cache didn't already hold.
    private(set) var recipientProfile: Profile?

    /// The mint this flow opened for, replayed by the re-resolve below.
    @ObservationIgnored private let initialMint: PublicKey?

    private(set) var selectedBalance: ExchangedBalance?

    /// Cached after the first successful resolve so a retried send (e.g. after a
    /// transient send failure) skips the round-trip.
    private var resolvedRecipient: PublicKey?

    /// A verified rate proof warmed while the send UI is on screen (see
    /// `prewarmVerifiedRate()`) so `submit` doesn't race a cold cache at the
    /// moment the user commits. Consumed by `prepareSubmission`; invalidated on
    /// token change, and used only for the mint and currency it was warmed for.
    private var prewarmedState: WarmedState?

    private struct WarmedState {
        let mint: PublicKey
        let currency: CurrencyCode
        let state: VerifiedState
    }

    /// Amount validity only — never gated on the recipient. A red subtitle in
    /// `EnterAmountView` (driven by `!canSend`) therefore means over-limit, not
    /// "recipient unresolved"; resolution happens on the Send tap instead.
    var canSend: Bool {
        guard let enteredFiat else { return false }
        return enteredFiat.onChainAmount.quarks > 0
    }

    /// True when this send would be the payment that opens the tip DM — the one
    /// the recipient's fee buys. Drives the swipe label and which floor applies.
    /// False for a contact send and for a thread that already exists.
    var opensTipDM: Bool {
        guard case .tip(let recipient) = target else { return false }
        // A pending private-group DM opens free through `StartChat` before the payment, so the
        // payment is a plain send whether or not the feed has loaded.
        guard recipient.pendingStart == nil else { return false }
        // A tip DM's id is derived locally, so the feed holding it is what says the chat is real.
        return conversationController.conversation(
            withID: .tipDm(between: session.userID, and: recipient.userID)
        ) == nil
    }

    /// Where this send reports as coming from, which is not always the surface
    /// that composed it.
    ///
    /// The payment that opens the DM reports its location as `FLIPCARD`, however
    /// it was composed: a `CHAT` location was denied with `tip dm has not been
    /// initialized` before the thread existed. The location says nothing about
    /// the verb — `action` follows the recipient's own origin, so only a scanned
    /// Flipcard sends a tip.
    private var effectiveTipOrigin: TipOrigin? {
        guard case .tip(let recipient) = target else { return nil }
        return opensTipDM ? .tipcard : recipient.origin
    }

    /// The floor this entry has to clear when the amount is priced in
    /// `currency`, or nil when it has none.
    ///
    /// A fee the recipient sets buys the conversation, so it applies to exactly
    /// one payment: the one that opens the DM. Past that the tip card falls back
    /// to the regional minimum every tip carries, and an in-chat send — a plain
    /// send into an open thread — carries no floor at all.
    func tipFloor(in currency: CurrencyCode) -> TipFloor? {
        guard case .tip(let recipient) = target else { return nil }
        let presets = session.userFlags?.tipPresets(for: currency)
        guard opensTipDM else {
            switch recipient.origin {
            case .chat:    return nil
            case .tipcard: return .systemMinimum(presets: presets)
            }
        }
        return .toOpenDM(
            recipientFee: recipientProfile?.minDmChatInitFee,
            presets: presets,
            in: currency,
            rates: ratesController.cachedRates
        )
    }

    /// The tip floor for the display currency, stated under the amount so a
    /// rejection is the exception rather than the flow. Nil when this entry
    /// carries no floor, and until the server's presets arrive.
    var tipMinimum: FiatAmount? {
        tipFloor(in: ratesController.balanceCurrency)?.displayed(in: ratesController.displayCurrency)
    }

    /// What the amount header states while a send is in flight or has landed,
    /// captured when the send commits. Nil when no send is pending, so the
    /// header tracks live state.
    struct SendingSnapshot {
        let available: ExchangedFiat
        let tipMinimum: FiatAmount?
        let opensTipDM: Bool
    }

    /// Held from the moment a send commits until it fails, so the balance
    /// refresh and tip-DM creation a send triggers can't redden the hint or
    /// relabel the swipe before the sheet dismisses. A success keeps it for
    /// the life of the flow.
    private(set) var sendingSnapshot: SendingSnapshot?

    /// What's left to spend in the selected currency, read live.
    var liveAvailable: ExchangedFiat {
        let rate = ratesController.rateForBalanceCurrency()
        guard let mint = selectedBalance?.stored.mint,
              let balance = session.balance(for: mint) else {
            return ExchangedFiat.compute(
                onChainAmount: .zero(mint: .usdf),
                rate: rate,
                supplyQuarks: nil
            )
        }
        return balance.computeExchangedValue(with: rate)
    }

    /// The balance the header states: the one captured at the swipe while a
    /// send is pending, otherwise the live one.
    var displayedAvailable: ExchangedFiat {
        if let sendingSnapshot { sendingSnapshot.available } else { liveAvailable }
    }

    /// The tip floor the header states, frozen with the balance while a send
    /// is pending.
    var displayedTipMinimum: FiatAmount? {
        if let sendingSnapshot { sendingSnapshot.tipMinimum } else { tipMinimum }
    }

    /// The swipe label, frozen while a send is pending so the payment that
    /// opens the DM doesn't flip to "Swipe to Send" once the DM exists.
    var swipeLabel: String {
        let opensTipDM = if let sendingSnapshot { sendingSnapshot.opensTipDM } else { opensTipDM }
        return opensTipDM ? "Swipe to Chat" : "Swipe to Send"
    }

    /// The keypad buffer parsed to a positive amount, or nil.
    private var validatedEntered: Decimal? {
        guard let amount = amountValidator.validate(enteredAmount), amount > 0 else { return nil }
        return amount
    }

    private var enteredFiat: ExchangedFiat? {
        guard let amount = validatedEntered,
              let selectedBalance else { return nil }
        return selectedBalance.enteredFiat(
            for: amount,
            rate: ratesController.rateForBalanceCurrency()
        )
    }

    // MARK: - Init -

    init(
        sessionContainer: SessionContainer,
        target: SendTarget,
        mint: PublicKey? = nil,
        sender: (any DirectSending)? = nil,
        resolver: (any RecipientResolving)? = nil,
        cashLinkSender: (any CashLinkSending)? = nil,
        poster: (any ChatMessagePosting)? = nil,
        pendingDMOpener: PendingDMOpener? = nil
    ) {
        let session          = sessionContainer.session
        let ratesController  = sessionContainer.ratesController
        let resolved         = ratesController.resolveInitialBalance(mint: mint, session: session)

        self.session         = session
        self.sheetOwner      = session.userID
        self.ratesController = ratesController
        self.conversationController = sessionContainer.conversationController
        self.flipClient      = sessionContainer.flipClient
        self.pendingDMOpener = pendingDMOpener ?? PendingDMOpener(
            session: session,
            conversationController: sessionContainer.conversationController,
            blocklist: sessionContainer.blocklistController,
            rosters: sessionContainer.groupRosters,
            starter: SessionDMStarter(session: session, flipClient: sessionContainer.flipClient)
        )
        self.sender          = sender ?? session
        self.resolver        = resolver ?? session
        self.cashLinkSender  = cashLinkSender ?? session
        self.poster          = poster ?? sessionContainer.conversationController
        self.target          = target
        self.initialMint     = mint
        self.selectedBalance = resolved

        if case .tip(let recipient) = target {
            self.recipientProfile = session.cachedUserProfile(for: recipient.userID)
            if Self.needsFullRecipientProfile(recipientProfile) {
                loadRecipientProfile(recipient.userID)
            }
            openedForNewDM = opensTipDM || recipient.pendingStart != nil
        }

        if let resolved {
            syncGlobalTokenSelection(to: resolved)
        } else {
            observeBalancesForInitialResolve()
        }
    }

    /// Whether a tip recipient's cached profile leaves their fee unknown, so the full profile
    /// has to be read before the fee floor can be trusted.
    ///
    /// A row cached from `GetProfiles` never carries the fee, so a nil fee can't be read as
    /// "none set".
    static func needsFullRecipientProfile(_ cached: Profile?) -> Bool {
        cached?.minDmChatInitFee == nil
    }

    /// Fills in the recipient's fee for the in-chat entry, whose counterpart
    /// arrives from the conversation rather than a resolved tip card (which has
    /// already cached one). Best effort: a miss leaves the entry on the regional
    /// minimum, with the server still the authority on the swipe.
    private func loadRecipientProfile(_ userID: UserID) {
        Task { [weak self] in
            guard let self else { return }
            guard let profile = try? await flipClient.fetchProfile(
                userID: userID,
                owner: session.ownerKeyPair
            ) else { return }
            session.cacheUserProfile(profile, for: userID)
            recipientProfile = profile
        }
    }

    // MARK: - Balance resolution -

    /// Re-runs the initial resolve when the balance list or display rate
    /// changes, until it lands on a balance.
    ///
    /// A tip deep link builds this view model at the coldest point of a cold
    /// launch — before balances have loaded and before the rate stream has
    /// delivered anything — so the initial resolve can legitimately come up
    /// empty. Without this the nil snapshot sticks for the life of the flow:
    /// the token pill renders as a bare chevron and every submission fails the
    /// `selectedBalance` guard in `submit`. Re-arms after each change since
    /// `withObservationTracking` is one-shot, and stops once a balance lands or
    /// the user picks one themselves.
    private func observeBalancesForInitialResolve() {
        withObservationTracking {
            _ = session.balances
            _ = ratesController.rateForBalanceCurrency()
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, selectedBalance == nil else { return }
                guard let resolved = ratesController.resolveInitialBalance(
                    mint: initialMint,
                    session: session
                ) else {
                    observeBalancesForInitialResolve()
                    return
                }
                selectedBalance = resolved
                syncGlobalTokenSelection(to: resolved)
            }
        }
    }

    private func syncGlobalTokenSelection(to balance: ExchangedBalance) {
        guard ratesController.selectedTokenMint != balance.stored.mint else { return }
        ratesController.selectToken(balance.stored.mint, source: .automatic)
    }

    // MARK: - Action -

    /// Validates the amount locally, resolves the recipient on the Send tap
    /// (retrying a transient network failure), then submits. The control owns
    /// the loading/checkmark state; this returns only where to go next.
    @discardableResult
    func sendAction() async -> SendOutcome {
        guard let entered = validatedEntered else { return .failed }
        return await submit(entered: entered)
    }

    /// The floor `entered` falls short of, or nil when it clears — or when no
    /// floor applies. The silent half of ``enforceTipMinimum(entered:)``, for
    /// deciding which amounts to offer rather than judging one.
    func unmetTipMinimum(entered: Decimal) -> TipFloor? {
        guard let exchangedFiat = selectedBalance?.enteredFiat(
            for: entered,
            rate: ratesController.rateForBalanceCurrency()
        ), let floor = tipFloor(in: exchangedFiat.nativeAmount.currency) else {
            // No floor (or no balance yet) — the server remains the authority.
            return nil
        }
        return floor.isMet(by: exchangedFiat) ? nil : floor
    }

    /// Whether `entered` clears this entry's tip floor, surfacing the minimum
    /// dialog when it doesn't. Contact sends always pass. The one gate both the
    /// swipe path and the custom-amount entry use.
    func enforceTipMinimum(entered: Decimal) -> Bool {
        guard let floor = unmetTipMinimum(entered: entered) else { return true }
        // Grey rather than red: the entry is under a stated floor, not a
        // failure, and the floor is already on screen (node 9553:20236).
        session.dialogItem = .info(
            title: "\(floor.displayed(in: ratesController.displayCurrency).formatted()) Minimum Tip",
            subtitle: "Please enter a higher amount"
        )
        return false
    }

    /// The full submission path for an already-validated amount in the display
    /// currency — the entry point the tip sheet's preset chips use directly.
    @discardableResult
    func submit(entered: Decimal) async -> SendOutcome {
        // A payment that opens a DM claims the recipient's attempt before anything awaits, so a
        // second sheet, or the same entry opened again, can't pay while this one runs or after it
        // may have moved money. The refused sheet closes without a prompt, and the running
        // payment's state is left alone.
        let attempt = openingAttempt
        if let attempt, !attempt.beginCash() {
            logger.info("Payment refused: another payment that opens this DM is running or went out")
            return .unconfirmed
        }
        // Captured before the first await: the send's own balance refresh can
        // land while the swipe is still loading.
        sendingSnapshot = SendingSnapshot(
            available: liveAvailable,
            tipMinimum: tipMinimum,
            opensTipDM: opensTipDM
        )
        claimedAttempt = attempt
        let outcome = await performSubmit(entered: entered)
        claimedAttempt = nil
        if let attempt, attempt.isCashInFlight {
            // No outcome was recorded: the payment stopped before its transfer. Free it for a retry.
            attempt.finishCash(nil)
        }
        if outcome != .success {
            sendingSnapshot = nil
        }
        return outcome
    }

    /// The attempt the running payment claimed, settled where its transfer succeeds or fails.
    @ObservationIgnored private var claimedAttempt: PendingDMAttempt?

    /// Whether this sheet opened as the payment that opens a DM. A DM that lands in the feed while
    /// the sheet is up makes the payment an ordinary one, but the user never had a chat with this
    /// person when they chose to pay, so the account and block checks still run before it goes.
    @ObservationIgnored private var openedForNewDM = false

    /// The attempt a payment from this sheet claims, when the payment opens a DM: a pending DM's,
    /// or the session's attempt for a tip recipient whose DM isn't in the feed yet.
    private var openingAttempt: PendingDMAttempt? {
        guard case .tip(let recipient) = target else { return nil }
        if let pendingStart = recipient.pendingStart { return pendingStart.attempt }
        guard opensTipDM else { return nil }
        return conversationController.firstSendAttempts.attempt(for: recipient.userID)
    }

    private func performSubmit(entered: Decimal) async -> SendOutcome {
        // The token and currency the user swiped on. Everything below prices against these, and the
        // payment stops if either changes on screen before it goes.
        let swipedCurrency = ratesController.balanceCurrency
        guard let selectedBalance,
              let exchangedFiat = selectedBalance.enteredFiat(
                for: entered,
                rate: ratesController.rateForBalanceCurrency()
              ) else {
            // No RPC and no thrown error, so this is invisible unless reported:
            // the swipe control just resets its knob and the user sees nothing.
            ErrorReporting.captureError(
                Error.noSpendableBalance,
                reason: "No spendable balance at send submission",
                metadata: [
                    "target": targetLogID,
                    "mint": selectedBalance?.stored.mint.base58 ?? "unresolved",
                ]
            )
            session.dialogItem = .error(
                title: "Balance Unavailable",
                subtitle: "We couldn't load your balance. Please try again."
            )
            return .failed
        }

        guard enforceTipMinimum(entered: entered) else { return .failed }

        switch session.hasSufficientFunds(for: exchangedFiat) {
        case .insufficient(let shortfall):
            if let shortfall {
                showYoureShortError(amount: shortfall)
            } else {
                showInsufficientBalanceError()
            }
            return .failed

        case .sufficient:
            let payee: Payee
            switch target {
            case .group(let conversationID):
                payee = .cashLink(into: conversationID)
            case .privateGroup:
                assertionFailure("A private group sends through GroupSendViewModel")
                return .failed
            case .contact, .tip:
                switch await resolveRecipient() {
                case .resolved(let owner):
                    payee = .owner(owner)
                case .notFound:
                    showRecipientNotFoundError()
                    return .recipientNotFound
                case .failed:
                    showResolveFailedError()
                    return .failed
                }
            }

            guard let (amountToSend, pinnedState) = await prepareSubmission(
                entered: entered,
                balance: selectedBalance,
                currency: swipedCurrency
            ) else {
                // A nil here is a silent local cache miss (no RPC, no thrown error), so
                // it would otherwise be invisible to reporting. Record a breadcrumb at
                // `.info` — the classified level of `exchangeRateUnavailable` — so a
                // spike in cold-start rate races is visible without paging Slack.
                ErrorReporting.captureError(
                    RatesController.Error.exchangeRateUnavailable,
                    reason: "No fresh rate at send submission",
                    metadata: [
                        "target": targetLogID,
                        "mint": selectedBalance.stored.mint.base58,
                    ]
                )
                session.dialogItem = .error(
                    title: "Rate Unavailable",
                    subtitle: "Couldn't get a fresh rate. Please try again."
                )
                return .failed
            }

            let sendLimit = session.sendLimitFor(currency: amountToSend.nativeAmount.currency) ?? .zero
            guard amountToSend.nativeAmount.value <= sendLimit.nextTransaction.value else {
                logger.info("Send rejected: amount exceeds limit", metadata: [
                    "amount": "\(amountToSend.nativeAmount.formatted())",
                    "next_tx": "\(sendLimit.nextTransaction.value)",
                    "currency": "\(amountToSend.nativeAmount.currency)",
                ])
                showLimitsError()
                return .failed
            }

            let recipient: PublicKey
            switch payee {
            case .owner(let owner):
                recipient = owner
            case .cashLink(let conversationID):
                return await sendCashLink(amount: amountToSend, verifiedState: pinnedState, into: conversationID)
            }

            // A payment that opens a DM, or that comes from a sheet opened to open one, needs the
            // recipient's block state from the server. A blocklist this launch hasn't refreshed yet
            // is read once here, before the checks below.
            var opensDMWith: (recipient: UserID, owner: UserID)?
            if claimedAttempt != nil || openedForNewDM, case .tip(let tipRecipient) = target {
                opensDMWith = (tipRecipient.userID, tipRecipient.pendingStart?.ownerUserID ?? sheetOwner)
            }
            if let opensDMWith,
               MemberTrayBlockState.of(opensDMWith.recipient, in: pendingDMOpener.blocklist) == .unknown {
                await pendingDMOpener.blocklist.refresh()
            }

            // A pending DM opens only now, after every check has passed and the user confirmed.
            // Opening starts the chat on the server, so the swipe's token, currency and account are
            // checked before it as well as after.
            var pendingAttempt: PendingDMAttempt?
            if case .tip(let tipRecipient) = target, let pendingStart = tipRecipient.pendingStart {
                guard swipeStillHolds(selectedBalance, currency: swipedCurrency),
                      pendingStart.ownerUserID == sheetOwner else {
                    logger.info("Payment stopped before opening its DM: the token, currency or account changed")
                    showSendError()
                    return .failed
                }
                guard await openPendingDM(with: tipRecipient, start: pendingStart, stillWanted: {
                    swipeStillHolds(selectedBalance, currency: swipedCurrency)
                        && pendingStart.ownerUserID == sheetOwner
                }) else {
                    showSendError()
                    return .failed
                }
                pendingAttempt = pendingStart.attempt
            }

            // The last checks. Nothing awaits between them and the send below.
            guard swipeStillHolds(selectedBalance, currency: swipedCurrency) else {
                logger.info("Payment stopped: the token or currency changed after the swipe")
                showSendError()
                return .failed
            }
            if let opensDMWith {
                guard opensDMWith.owner == sheetOwner,
                      pendingDMOpener.isClear(recipient: opensDMWith.recipient, owner: opensDMWith.owner) else {
                    logger.info("Payment stopped: the account changed or the recipient isn't clear to message")
                    showSendError()
                    return .failed
                }
            }

            // Every tip-DM payment submits here, the opening one included; `chat`
            // is the single source for whether this reports as a tip, so the
            // wire `action` and the analytics event never drift apart.
            let chat = chatPaymentMetadata()
            let isTip = chat?.isTip ?? false

            do {
                try await sender.send(
                    amount: amountToSend,
                    verifiedState: pinnedState,
                    to: recipient,
                    chat: chat
                )
                if isTip {
                    Analytics.transfer(event: .sentTip, exchangedFiat: amountToSend, grabTime: nil, successful: true, error: nil)
                } else {
                    Analytics.sentCash(exchangedFiat: amountToSend, context: .direct, error: nil)
                    if case .tip(let tipRecipient) = target, let chat {
                        Analytics.dmSendSent(
                            recipientID: tipRecipient.userID,
                            chatID: chat.chatID,
                            sendBack: false,
                            exchangedFiat: amountToSend,
                            error: nil
                        )
                    }
                }
                claimedAttempt?.finishCash(.sent)
                return .success
            } catch {
                if isTip {
                    Analytics.transfer(event: .sentTip, exchangedFiat: amountToSend, grabTime: nil, successful: false, error: error)
                } else {
                    Analytics.sentCash(exchangedFiat: amountToSend, context: .direct, error: error)
                    if case .tip(let tipRecipient) = target, let chat {
                        Analytics.dmSendSent(
                            recipientID: tipRecipient.userID,
                            chatID: chat.chatID,
                            sendBack: false,
                            exchangedFiat: amountToSend,
                            error: error
                        )
                    }
                }
                // A payment that opens a DM may have gone out before the error, so it gets no
                // retry under a fresh intent and no failure prompt; the DM shows the result once
                // it arrives. One stopped before submitting stays editable.
                if let openingAttempt = pendingAttempt ?? claimedAttempt, !Self.stoppedBeforeSubmitting(error) {
                    openingAttempt.finishCash(.unconfirmed)
                    logger.warning("Pending DM payment unconfirmed: the DM shows the result", metadata: [
                        "error": "\(error)",
                    ])
                    return .unconfirmed
                }
                if showsSendFailureDialog {
                    showSendError()
                }
                return .failed
            }
        }
    }

    /// Whether the sheet still shows the token and currency the user swiped on.
    private func swipeStillHolds(_ swiped: ExchangedBalance, currency: CurrencyCode) -> Bool {
        swiped.stored.mint == selectedBalance?.stored.mint && ratesController.balanceCurrency == currency
    }

    /// Whether `error` proves the payment never went: it stopped before submitting, or the server
    /// refused the intent. Nothing can have moved either way.
    nonisolated static func stoppedBeforeSubmitting(_ error: Swift.Error) -> Bool {
        if let error = error as? Session.Error {
            switch error {
            case .verifiedStateStale, .vmMetadataMissing: return true
            default: return false
            }
        }
        // The server answered the intent with a refusal, so it never ran. A dropped stream, an
        // unknown failure, or an intent the server already holds from an earlier submit stays
        // ambiguous.
        switch error as? ErrorSubmitIntent {
        case .denied?, .invalidIntent?, .signatureError?: return true
        case .staleState(_, let kinds)?: return !kinds.contains(.intentAlreadyExists)
        default: return false
        }
    }

    /// Opens the DM a pending DM's first payment posts into, then rechecks it right before the
    /// payment goes: account, block state, a visible DM, and for a DM started now, both memberships.
    /// False, logged, when any of it fails. `stillWanted` is checked right before the DM starts, so a
    /// token, currency or account change during the roster read starts no DM.
    private func openPendingDM(
        with recipient: TipRecipient,
        start: PendingDMPaymentStart,
        stillWanted: () -> Bool
    ) async -> Bool {
        guard let opened = await pendingDMOpener.open(
            recipient: recipient.userID,
            rosterProof: start.rosterProof,
            owner: start.ownerUserID,
            idempotencyKey: start.idempotencyKey,
            attempt: start.attempt,
            stillWanted: stillWanted
        ) else { return false }
        guard pendingDMOpener.isReady(opened, recipient: recipient.userID, owner: start.ownerUserID) else {
            logger.info("Pending DM payment stopped: the DM isn't ready", metadata: [
                "chatID": "\(opened.id)",
            ])
            return false
        }
        return true
    }

    /// Funds a cash link, then posts its bare URL into the group, where it renders as a cash card.
    /// A link whose post fails is voided so the funds come back.
    private func sendCashLink(amount: ExchangedFiat, verifiedState: VerifiedState, into conversationID: ConversationID) async -> SendOutcome {
        let giftCard: GiftCardCluster
        do {
            giftCard = try await cashLinkSender.sendCashLink(exchangedFiat: amount, verifiedState: verifiedState)
        } catch {
            // `Session.sendCashLink` has already reported the failure.
            showSendError()
            return .failed
        }

        let link = URL.cashLink(with: giftCard.mnemonic).absoluteString
        guard await poster.postOnce(link, to: conversationID) else {
            do {
                try await cashLinkSender.cancelCashLink(giftCardVault: giftCard.cluster.vaultPublicKey)
            } catch {
                // The link's expiry still returns the funds.
                ErrorReporting.captureError(error, reason: "Failed to void cash link after its chat post failed")
            }
            showSendError()
            return .failed
        }
        return .success
    }

    /// Chat context for posting this payment into the recipient's DM. Contact
    /// sends require the contact's server-issued chat ID and the sender's own
    /// payment-linked phone — without both, the payment submits without chat
    /// metadata. Tip sends derive the canonical tip-DM chat ID locally.
    private func chatPaymentMetadata() -> ChatPaymentMetadata? {
        switch target {
        case .contact(let contact):
            guard let dmChatID = contact.dmChatID,
                  let ownPhone = session.profile?.phone else {
                return nil
            }
            return .contactDm(
                chatID: ConversationID(data: dmChatID),
                sourcePhoneE164: ownPhone.e164,
                destinationPhoneE164: contact.phoneE164
            )
        case .tip(let recipient):
            return .tipDm(
                chatID: .tipDm(between: session.userID, and: recipient.userID),
                origin: effectiveTipOrigin ?? recipient.origin,
                action: recipient.origin == .tipcard ? .tip : .send
            )
        case .group, .privateGroup:
            return nil
        }
    }

    // MARK: - Recipient resolution -

    /// Where a submission's funds go: a resolved owner's vault, or a cash link posted into a group.
    private enum Payee {
        case owner(PublicKey)
        case cashLink(into: ConversationID)
    }

    private enum RecipientResolution {
        case resolved(PublicKey)
        case notFound
        case failed
    }

    /// Resolves the recipient, retrying once on a transient network error. A
    /// successful resolution is cached so a retried send skips the round-trip.
    private func resolveRecipient() async -> RecipientResolution {
        if let resolvedRecipient {
            return .resolved(resolvedRecipient)
        }
        for attempt in 0..<2 {
            do {
                let owner: PublicKey
                switch target {
                case .contact(let contact):
                    owner = try await resolver.resolveContact(e164: contact.phoneE164)
                case .tip(let recipient):
                    owner = try await resolver.resolveUserID(recipient.userID)
                case .group, .privateGroup:
                    assertionFailure("A group send funds a cash link and has no recipient to resolve")
                    return .failed
                }
                resolvedRecipient = owner
                return .resolved(owner)
            } catch ErrorResolve.notFound {
                logger.info("Recipient not on Flipcash", metadata: ["target": "\(targetLogID)"])
                return .notFound
            } catch ErrorResolve.transportFailure where attempt == 0 {
                continue
            } catch {
                logger.error("Recipient resolve failed", metadata: ["target": "\(targetLogID)", "error": "\(error)"])
                ErrorReporting.captureError(error, reason: "Recipient resolve failed", userFacing: true)
                return .failed
            }
        }
        return .failed
    }

    /// Stable identifier for the target in log metadata.
    private var targetLogID: String {
        switch target {
        case .contact(let contact): contact.contactId
        case .tip(let recipient):   recipient.userID.uuidString
        case .group(let id), .privateGroup(let id): id.description
        }
    }

    /// Returns nil when no fresh pin is cached; otherwise the amount + pin
    /// computed against that same pin so quarks can't drift from the proof.
    func prepareSubmission() async -> (amount: ExchangedFiat, pinnedState: VerifiedState)? {
        guard let entered = validatedEntered, let selectedBalance else { return nil }
        return await prepareSubmission(entered: entered, balance: selectedBalance, currency: ratesController.balanceCurrency)
    }

    /// Prices `entered` in `currency` for `balance`'s token: the values taken when the user swiped,
    /// not whatever the sheet shows once the rate arrives.
    private func prepareSubmission(
        entered: Decimal,
        balance selectedBalance: ExchangedBalance,
        currency: CurrencyCode
    ) async -> (amount: ExchangedFiat, pinnedState: VerifiedState)? {
        let mint = selectedBalance.stored.mint

        // A tip deep link opens on a cold foreground, racing the rate stream/warm-load
        // (a sibling of the #545 recipient-resolve race). For tips, poll for a fresh
        // pinned state rather than failing the first time the cache is momentarily empty
        // or holding a stale warm-loaded proof. In-app contact sends run warm, so they
        // keep the single-shot read.
        let pinnedState: VerifiedState?
        switch target {
        case .tip:
            // Prefer a proof warmed while the sheet was on screen; fall back to a
            // fresh poll if the prewarm never finished or has since gone stale.
            if let prewarmedState,
               prewarmedState.mint == mint,
               prewarmedState.currency == currency,
               !prewarmedState.state.isStale {
                pinnedState = prewarmedState.state
            } else {
                pinnedState = await ratesController.awaitPinnedState(
                    for: currency,
                    mint: mint
                )
            }
        case .contact, .group, .privateGroup:
            pinnedState = await ratesController.currentPinnedState(
                for: currency,
                mint: mint
            )
        }
        guard let pin = pinnedState else { return nil }

        let nativeEntered = FiatAmount(value: entered, currency: pin.rate.currency)

        if mint == .usdf {
            return (ExchangedFiat(nativeAmount: nativeEntered, rate: pin.rate), pin)
        }

        let balance = session.balance(for: mint)
        guard let pinnedSupply = pin.supplyFromBonding,
              let amount = ExchangedFiat.compute(
                fromEntered: nativeEntered,
                rate: pin.rate,
                mint: mint,
                supplyQuarks: pinnedSupply,
                balance: balance.map(\.usdf),
                tokenBalanceQuarks: balance?.quarks
              ) else { return nil }

        return (amount, pin)
    }

    /// Warms the verified rate proof while the send UI is on screen so `submit`
    /// doesn't race a cold cache at the moment the user commits — the wait overlaps
    /// the time the user spends reading the sheet instead of stalling the swipe.
    /// Safe to call fire-and-forget: `prepareSubmission` falls back to a fresh poll
    /// if this hasn't finished or the cached proof has since gone stale.
    func prewarmVerifiedRate() async {
        guard let mint = selectedBalance?.stored.mint else { return }
        let currency = ratesController.balanceCurrency
        let state = await ratesController.awaitPinnedState(for: currency, mint: mint)
        // The user can switch tokens while this waits; a proof for the old one must not land.
        guard let state, selectedBalance?.stored.mint == mint else { return }
        prewarmedState = WarmedState(mint: mint, currency: currency, state: state)
    }

    /// The balances the currency picker offers.
    var paymentOptions: [ExchangedBalance] {
        ratesController.paymentOptions(session: session)
    }

    func selectCurrencyAction(exchangedBalance: ExchangedBalance) {
        selectedBalance = exchangedBalance
        ratesController.selectToken(exchangedBalance.stored.mint, source: .user)
        enteredAmount = ""
        // The warmed proof was for the previous token (and a launchpad mint also
        // needs its own reserve proof) — drop it so submission re-warms/polls.
        prewarmedState = nil
    }

    // MARK: - Navigation -

    private func presentDeposit() {
        depositMint = selectedBalance?.stored.mint
        if let depositMint {
            Analytics.tokenInfoOpened(from: .openedFromSend, mint: depositMint)
        }
    }

    // MARK: - Errors -

    private func showInsufficientBalanceError() {
        session.dialogItem = .error(
            title: "You Need More Cash",
            subtitle: "Please add more cash, or try again with a lower amount"
        ) {
            .destructive("Add More Cash") { [weak self] in
                self?.presentDeposit()
            };
            .dismiss(kind: .subtle)
        }
    }

    private func showYoureShortError(amount: ExchangedFiat) {
        session.dialogItem = .error(
            title: "You're \(amount.nativeAmount.formatted()) Short",
            subtitle: shortfallSubtitle
        ) {
            .destructive("Add More Cash") { [weak self] in
                self?.presentDeposit()
            };
            .dismiss(kind: .subtle)
        }
    }

    private func showLimitsError() {
        session.dialogItem = .error(
            title: "Transaction Limit Reached",
            subtitle: "Flipcash is designed for small, every day transactions. Send limits reset daily"
        )
    }

    private func showSendError() {
        session.dialogItem = .error(
            title: "Couldn't Send",
            subtitle: "We couldn't complete the transfer. Please try again."
        )
    }

    private func showRecipientNotFoundError() {
        session.dialogItem = .error(
            title: "Not on Flipcash",
            subtitle: "This contact isn't on Flipcash. Pick someone else to send cash."
        )
    }

    private func showResolveFailedError() {
        session.showConnectionFailure(.error(
            title: "Couldn't Send",
            subtitle: "We couldn't reach the network. Please try again."
        ))
    }
}
