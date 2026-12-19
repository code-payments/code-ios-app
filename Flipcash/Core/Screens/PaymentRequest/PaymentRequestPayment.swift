//
//  PaymentRequestPayment.swift
//  Flipcash
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Foundation
import FlipcashCore
import FlipcashStore
import FlipcashUI

nonisolated private let logger = Logger(label: "flipcash.payment-requests")

/// Pays the viewer's part of one payment request to its creator: their share of a split, or a
/// collection's fixed amount.
///
/// The part is paid under the intent ID the server issued for it, so a retry, a second tap or a
/// second device can land only once. That ID is held in memory for this payment only and never
/// logged: anyone holding it before the part is paid can use it up.
@MainActor
@Observable
final class PaymentRequestPayment {

    enum Outcome: Equatable {
        case success
        case failed
        /// The balances fall short, so the sheet shows the short state again and waits for the
        /// user to confirm a top-up. Nothing more was ordered.
        case short
    }

    /// What ``prepare()`` found.
    enum Preparation: Equatable {
        /// The share is payable; show the swipe sheet.
        case ready
        /// The viewer has no unpaid share any more; the screen already shows the fetched request.
        case nothingToPay
        /// The request stopped accepting payments; "Request Closed" was shown.
        case closed
        case failed
        /// The viewer holds nothing to pay with; the "No Balance Yet" dialog was shown.
        case noBalance
        /// No balance funds the collection, so no sheet opened: the Request screen's button adds
        /// the money with Apple Pay and pays instead (1.1, 2.1).
        case fundedByTopUp
        /// The balances can't cover the collection and Apple Pay isn't offered, so no sheet opened:
        /// the Request screen offers a USDC deposit instead (1.2). A deposit with no amount means no
        /// quote could be made.
        case needsDeposit(RequestDeposit)
        /// Funding is needed, but the request is over the known per-transaction send limit, so no
        /// money is offered or ordered. Nothing was shown: the Request screen shows the limit
        /// dialog (``sendLimitDialog(payAnotherWay:)``), with Pay Another Way when a DM can open.
        case overLimit
    }

    /// What ``depositQuote()`` found.
    enum DepositQuoteResult: Equatable {
        /// No quote applies: Apple Pay is offered, or the request isn't a funded collection.
        case notOffered
        /// The balances already cover the request.
        case covered
        /// The deposit that lets the balances pay it, with the rate it used.
        case offer(RequestDeposit)
        /// The inputs gave no usable figure: no rate held for the currency, a rate or amount out of
        /// range, or a plan that failed. ``depositOffer(for:)`` still offers a deposit.
        case unavailable
    }

    /// What the viewer pays: an unpaid share of a split, or a collection's fixed amount in the
    /// request's currency.
    enum Payable: Equatable {
        case share(GroupPaymentRequest.Share)
        case fixed(nativeAmount: Double)
    }

    /// The request and what the viewer pays as they read when the swipe sheet opened.
    struct SheetSnapshot: Equatable {
        let request: GroupPaymentRequest
        let payable: Payable
    }

    let requestID: PaymentRequestID

    /// What the swipe sheet shows, taken when ``prepare()`` finds the share payable; it outlives
    /// the share reading paid, so the sheet keeps its amount through success and dismiss.
    private(set) var sheetSnapshot: SheetSnapshot?

    private(set) var selectedBalance: ExchangedBalance?
    /// The currency picked in this sheet for a funded collection; nil until a pick, so the plan
    /// opens on the last paid currency, or Dollars before any.
    private(set) var pickedCurrency: PublicKey?
    /// Set when the insufficient-funds dialog's Add Money is tapped; the presenter routes to the deposit and clears it.
    var depositMint: PublicKey?
    /// What Pay Another Way runs when the send limit stops this payment, or nil when the request
    /// has no DM to open and the limit dialog offers OK alone. The pay flow sets it.
    @ObservationIgnored var payAnotherWay: () -> (() -> Void)? = { nil }
    /// True from Apple Pay finishing until the payment ends, while the sheet shows "Finishing Payment".
    private(set) var isFinishing = false
    /// True from the sheet opening over a top-up an earlier attempt ordered until its pickup
    /// returns, so the sheet opens on "Finishing Payment" rather than drawing the pay content first.
    private var isPickingUp = false
    /// True while a swipe's payment runs.
    private var isSubmitting = false
    /// The request currency's rate as the double the server sent, read when the collection is
    /// prepared or quoted. The cached rate can come from the database, whose `Decimal` doesn't
    /// always read back as the wire double, so the plan restates balances at this one when held.
    private var heldWireRate: (currency: CurrencyCode, usdRate: Double)?
    /// True once a top-up run pays, from the Add button, the Request screen's button or a pickup as
    /// the sheet opens. No swipe drew a checkmark then, so the sheet draws one until it closes.
    private(set) var hasPaidFromTopUp = false
    /// The sources the last funding run excluded, left out of the plan, the deposit offer and its
    /// re-quote until the payment is paid or a source holds more.
    private var fundingExclusion: CollectionFundingExclusion?

    /// Whether the sheet shows "Finishing Payment": added Dollars landing and paying, or a pickup due as it opens.
    var showsFinishing: Bool { isFinishing || isPickingUp }

    /// True while the Pay tray is on screen, so the states it draws take the place of their dialogs.
    /// The pay flow sets it.
    var isInTray = false
    /// The added amount, as "$5.00", when the tray reads "Your $5.00 is still on its way" in place
    /// of the "Money Still on Its Way" dialog; nil otherwise.
    private(set) var topUpStillOnItsWay: String?
    /// The added amount, as "$5.00", when its Dollars landed but the payment after them failed and
    /// the tray reads "Your $5.00 is safe in your Dollars"; nil otherwise. Set only when the Dollars
    /// are known to be unspent: nothing converted them and the server refused the payment from them.
    /// A payment that stopped before it was sent (no rate, short funds) keeps its own dialog (R25).
    private(set) var topUpSafe: String?

    /// Whether the last ``submitFundedCollection(afterTopUp:)`` paid from the Dollars and the server
    /// refused it, so the Dollars are where they were and ``topUpSafe`` may say so.
    @ObservationIgnored private var failureLeftDollarsUnspent = false
    /// How the last payment submission ended.
    @ObservationIgnored private var lastSubmission: Submission = .notSent

    /// Whether a swipe's payment, or "Finishing Payment" after a top-up, is running: the tray shows
    /// "Paying Sam" then.
    var isRunning: Bool { isSubmitting || showsFinishing }

    /// Picks a funded collection's paying currency by its id, from the tray's currency menu; the
    /// plan reruns in it. Starts no swap.
    func pickCurrency(_ id: String) {
        guard fundsCollection, let mint = try? PublicKey(base58: id) else { return }
        pickedCurrency = mint
        if let balance = paymentOptions.first(where: { $0.stored.mint == mint }) {
            selectedBalance = balance
        }
    }

    /// Clears the tray's pending and retry states, as Try Again or a new swipe starts.
    func clearTopUpNotices() {
        topUpStillOnItsWay = nil
        topUpSafe = nil
    }

    /// How long a payment submission may go unanswered before its outcome counts as unknown.
    static let submissionTimeout: Duration = .seconds(60)

    /// Whether a payment from the sheet is running or due to be picked up; the sheet can't be swiped away then.
    var blocksDismiss: Bool { isSubmitting || topUpRun != nil || isPickingUp }

    @ObservationIgnored private let requests: PaymentRequests
    @ObservationIgnored private let conversationController: ConversationController
    @ObservationIgnored private let session: Session
    @ObservationIgnored private let ratesController: RatesController
    @ObservationIgnored private let accessKeyBackup: AccessKeyBackupCoordinator
    @ObservationIgnored private let payer: any RequestedPaying
    @ObservationIgnored private let resolver: any RecipientResolving
    @ObservationIgnored private let clock: () -> Date
    @ObservationIgnored private let fundingStore: CollectionFundingStore
    @ObservationIgnored private let fundingExecutor: CollectionFundingExecutor
    @ObservationIgnored private let onrampOffered: () -> Bool
    /// Resolves the onramp's eligibility when it is still loading; false when it couldn't be.
    @ObservationIgnored private let onrampSettled: () async -> Bool
    @ObservationIgnored private let topUpper: any CollectionTopUpping
    @ObservationIgnored private let submissionTimeout: Duration
    @ObservationIgnored private var intentID: Data?
    /// Set after a payment whose outcome isn't known, so the next try refetches first.
    @ObservationIgnored private var needsRefetch = false

    init(
        requestID: PaymentRequestID,
        sessionContainer: SessionContainer,
        requests: PaymentRequests? = nil,
        payer: (any RequestedPaying)? = nil,
        resolver: (any RecipientResolving)? = nil,
        swapper: (any CollectionSwapping)? = nil,
        topUpper: (any CollectionTopUpping)? = nil,
        fundingStore: CollectionFundingStore? = nil,
        onrampOffered: (() -> Bool)? = nil,
        onrampSettled: (() async -> Bool)? = nil,
        submissionTimeout: Duration = PaymentRequestPayment.submissionTimeout,
        deliveryInterval: Duration = CollectionFundingExecutor.deliveryInterval,
        clock: @escaping () -> Date = Date.init
    ) {
        let session = sessionContainer.session
        let fundingStore = fundingStore ?? sessionContainer.collectionFunding
        self.requestID = requestID
        self.requests = requests ?? sessionContainer.paymentRequests
        self.conversationController = sessionContainer.conversationController
        self.session = session
        self.ratesController = sessionContainer.ratesController
        self.accessKeyBackup = sessionContainer.accessKeyBackup
        self.payer = payer ?? session
        self.resolver = resolver ?? session
        self.clock = clock
        self.submissionTimeout = submissionTimeout
        self.fundingStore = fundingStore
        self.fundingExecutor = CollectionFundingExecutor(
            swapper: swapper ?? SessionCollectionSwapper(session: session, ratesController: sessionContainer.ratesController),
            store: fundingStore,
            deliveryInterval: deliveryInterval
        )
        self.topUpper = topUpper ?? SessionCollectionTopUpper(
            session: session,
            coinbaseService: sessionContainer.coinbaseService,
            sweeper: sessionContainer.usdcSweepOperation
        )
        self.onrampOffered = onrampOffered ?? { session.hasCoinbaseOnramp }
        // An injected onramp answer is already final; only the session's own can still be loading.
        self.onrampSettled = onrampSettled ?? (onrampOffered == nil ? { await session.settleOnrampEligibility() } : { true })
        self.selectedBalance = sessionContainer.ratesController.resolveInitialBalance(mint: nil, session: session)
    }

    var request: GroupPaymentRequest? {
        requests.request(requestID)
    }

    /// The viewer's unpaid share, nil once paid.
    var share: GroupPaymentRequest.Share? {
        guard let own = request?.share(for: session.userID), !own.isPaid else { return nil }
        return own
    }

    /// What the viewer still pays: their unpaid share of a split, or a collection's fixed amount
    /// until a read says they've paid it. `nil` when there is nothing to pay.
    var payable: Payable? {
        guard let request else { return nil }
        guard let collection = request.collection else { return share.map(Payable.share) }
        guard !request.isDmPaid, requests.payers.hasPaid(requestID, viewer: session.userID) != true else { return nil }
        switch collection.paymentAmount {
        case .fixed(let fixed):
            return .fixed(nativeAmount: fixed.nativeAmount)
        case nil:
            return nil
        }
    }

    /// The balances the currency picker offers. A funded collection also offers the paying
    /// currency and Dollars at zero, since conversions can fund either.
    var paymentOptions: [ExchangedBalance] {
        let options = ratesController.paymentOptions(session: session)
        guard fundsCollection else { return options }
        let missing = [payingBalance, balanceOrZero(for: .usdf)]
            .compactMap { $0 }
            .filter { balance in !options.contains { $0.stored.mint == balance.stored.mint } }
        var seen = Set<PublicKey>()
        return missing.filter { seen.insert($0.stored.mint).inserted } + options
    }

    func selectCurrencyAction(exchangedBalance: ExchangedBalance) {
        selectedBalance = exchangedBalance
        if fundsCollection {
            // Picking reruns the plan; it starts no swap and leaves the app-wide selection alone.
            pickedCurrency = exchangedBalance.stored.mint
        } else {
            ratesController.selectToken(exchangedBalance.stored.mint, source: .user)
        }
    }

    // MARK: - Collection funding -

    /// Whether this payment converts other balances to cover a collection.
    var fundsCollection: Bool {
        request?.collection != nil
    }

    /// What the planner reads for this collection: the amount in the request's currency, the rate to
    /// it, and every balance restated in it.
    private struct FundingInputs {
        let fiat: FiatAmount
        /// The wire rate's exact fraction, which every figure the payer sees is priced at.
        let usdRate: UsdRate
        let selected: String?
        let lastPaid: String?
        let balances: [CollectionFundingBalance]

        /// The currency the plan pays in, by the planner's rule.
        var paying: String { selected ?? lastPaid ?? PublicKey.usdf.base58 }

        /// These inputs without the `ids` sources. Dollars stays, at zero, as the planner reads it.
        func leavingOut(_ ids: Set<String>) -> FundingInputs {
            guard !ids.isEmpty else { return self }
            let dollars = PublicKey.usdf.base58
            var kept = balances.filter { !ids.contains($0.id) }
            if !kept.contains(where: { $0.id == dollars }) {
                kept.append(CollectionFundingBalance(id: dollars, fiatMicros: 0, sellFeeBps: 0))
            }
            return FundingInputs(fiat: fiat, usdRate: usdRate, selected: selected, lastPaid: lastPaid, balances: kept)
        }
    }

    /// The request's amount in its currency, nil when this isn't a funded collection or its amount
    /// can't be read.
    private var requestFiat: FiatAmount? {
        guard fundsCollection, let request, let payable else { return nil }
        return payableFiat(payable, of: request)
    }

    /// The planner's inputs from the balances held now, or nil when the collection can't be planned.
    /// Only the wire rate is needed: a verified proof can hold one while the display cache has no
    /// entry for the currency.
    private var fundingInputs: FundingInputs? {
        guard let fiat = requestFiat, let usdRate = wireUsdRate(for: fiat.currency) else { return nil }
        return fundingInputs(fiat: fiat, usdRate: usdRate)
    }

    /// The rate the plan restates balances at: one for USD, else the wire double, from the cached
    /// rate or the one held since the last prepare or quote. Nil when neither has one: a rate
    /// rehydrated from the database has no wire double, and a figure priced from its decimal
    /// would differ from the one the server checks, so nothing is planned at it.
    private func wireUsdRate(for currency: CurrencyCode) -> Double? {
        if currency == .usd { return 1 }
        if let wire = ratesController.rate(for: currency)?.wireValue { return wire }
        if let held = heldWireRate, held.currency == currency { return held.usdRate }
        return nil
    }

    /// Whether the plan is missing only because no wire rate is held for the request's currency.
    private var lacksWireRate: Bool {
        guard let currency = requestFiat?.currency else { return false }
        return wireUsdRate(for: currency) == nil
    }

    /// Whether the balances pay `fiat` with nothing added. The plan decides when there is one.
    /// With no wire rate there's none, so this runs the swipe's own funds gate on the paying
    /// currency's balance, with the cached rate in place of the pin it would price at; no
    /// conversion from another balance is counted, since that needs the plan.
    private func coversWithoutTopUp(_ fiat: FiatAmount) -> Bool {
        if let plan = fundingPlan { return plan.payableWithoutTopUp }
        guard lacksWireRate, let rate = ratesController.rate(for: fiat.currency), rate.fx > 0 else { return false }
        let lastPaid = fundingStore.lastPaidCurrency.flatMap { try? PublicKey(base58: $0) }
        guard let stored = session.balance(for: pickedCurrency ?? lastPaid ?? .usdf) else { return false }
        let balance = ExchangedBalance(stored: stored, exchangedFiat: stored.computeExchangedValue(with: rate))
        guard let entered = balance.enteredFiat(for: fiat.value, rate: rate),
              case .sufficient = session.hasSufficientFunds(for: entered) else { return false }
        return true
    }

    /// Reads and holds the request currency's wire rate for the plan.
    func holdWireRate() async {
        guard let currency = requestFiat?.currency, currency != .usd,
              let wire = await ratesController.wireRate(for: currency) else { return }
        heldWireRate = (currency, wire)
    }

    /// The planner's inputs at `usdRate`, as `allFundingInputs` reads them, without the sources the
    /// last funding run excluded.
    private func fundingInputs(fiat: FiatAmount, usdRate: Double) -> FundingInputs? {
        guard let inputs = allFundingInputs(fiat: fiat, usdRate: usdRate) else { return nil }
        guard let fundingExclusion else { return inputs }
        return inputs.leavingOut(fundingExclusion.leftOut(
            amountMicros: Self.micros(fiat.value),
            currency: fiat.currency,
            paying: inputs.paying,
            balances: inputs.balances
        ))
    }

    /// The planner's inputs with every balance restated at `usdRate`: its USD micros times the rate,
    /// floored to the micro, the same rule on both platforms. Nil when a balance can't be restated.
    private func allFundingInputs(fiat: FiatAmount, usdRate: Double) -> FundingInputs? {
        guard let usd = UsdRate(exchangeRate: usdRate) else { return nil }
        let dollars = PublicKey.usdf.base58
        var inputs: [CollectionFundingBalance] = []
        for stored in session.balances {
            guard let usdMicros = Self.microsIfRepresentable(stored.usdf.value),
                  let fiatMicros = usd.fiatMicros(floorOfUsdMicros: usdMicros) else { return nil }
            inputs.append(CollectionFundingBalance(
                id: stored.mint.base58,
                fiatMicros: fiatMicros,
                sellFeeBps: Int64(stored.mint == .usdf ? LaunchpadFee.dollarsFeeBps : LaunchpadFee.poolSellFeeBps(stored.sellFeeBps))
            ))
        }
        if !inputs.contains(where: { $0.id == dollars }) {
            inputs.append(CollectionFundingBalance(id: dollars, fiatMicros: 0, sellFeeBps: 0))
        }
        // A picked or last-paid currency with no balance row is still payable at zero while its
        // metadata is stored; one the app knows nothing about can't be named, so it opens on Dollars.
        let named = { (id: String) -> String? in
            if inputs.contains(where: { $0.id == id }) { return id }
            guard let mint = try? PublicKey(base58: id),
                  let metadata = self.session.storedMintMetadata(for: mint) else { return nil }
            inputs.append(CollectionFundingBalance(
                id: id,
                fiatMicros: 0,
                sellFeeBps: Int64(LaunchpadFee.poolSellFeeBps(metadata.sellFeeBps))
            ))
            return id
        }
        let selected = pickedCurrency.map(\.base58).flatMap(named)
        let lastPaid = fundingStore.lastPaidCurrency.flatMap(named)
        return FundingInputs(fiat: fiat, usdRate: usd, selected: selected, lastPaid: lastPaid, balances: inputs)
    }

    /// How the payment would be funded from the balances held now, or nil when it can't be planned.
    var fundingPlan: CollectionFundingPlan? {
        guard let inputs = fundingInputs else { return nil }
        return plan(inputs)
    }

    /// How a funding run plans the payment from every balance held now but the `excluded` sources.
    private func fundingPlan(excluding excluded: Set<String>) -> CollectionFundingPlan? {
        guard let fiat = requestFiat, let usdRate = wireUsdRate(for: fiat.currency),
              let inputs = allFundingInputs(fiat: fiat, usdRate: usdRate) else { return nil }
        return plan(inputs.leavingOut(excluded))
    }

    /// Remembers the sources a funding run excluded, as each was valued then; none forgets them.
    private func rememberExclusion(_ excluded: Set<String>) {
        guard !excluded.isEmpty, let fiat = requestFiat, let usdRate = wireUsdRate(for: fiat.currency),
              let inputs = allFundingInputs(fiat: fiat, usdRate: usdRate) else {
            fundingExclusion = nil
            return
        }
        fundingExclusion = CollectionFundingExclusion(
            amountMicros: Self.micros(fiat.value),
            currency: fiat.currency,
            paying: inputs.paying,
            sources: Dictionary(
                inputs.balances.filter { excluded.contains($0.id) }.map { ($0.id, $0.fiatMicros) },
                uniquingKeysWith: { first, _ in first }
            )
        )
    }

    private func plan(_ inputs: FundingInputs) -> CollectionFundingPlan? {
        guard let minimumTopUpMicros = Self.minimumTopUpMicros(of: inputs) else { return nil }
        let minorDigits = inputs.fiat.currency.maximumFractionDigits
        return try? planCollectionFunding(
            amountMicros: Self.micros(inputs.fiat.value),
            minorDigits: minorDigits,
            minimumTopUpMicros: minimumTopUpMicros,
            selected: inputs.selected,
            lastPaid: inputs.lastPaid,
            dollars: PublicKey.usdf.base58,
            balances: inputs.balances
        )
    }

    /// The rail's minimum for `inputs`, as `plan(_:)` plans with it.
    private static func minimumTopUpMicros(of inputs: FundingInputs) -> Int64? {
        minimumTopUpMicros(usdRate: inputs.usdRate, minorDigits: inputs.fiat.currency.maximumFractionDigits)
    }

    /// The plan with the exact inputs it was made from, for the Pay tray's funding line and
    /// currency menu; nil when the collection can't be planned.
    var payFunding: PaymentRequestPayFunding? {
        guard let inputs = fundingInputs, let plan = plan(inputs),
              let minimumTopUpMicros = Self.minimumTopUpMicros(of: inputs) else { return nil }
        return PaymentRequestPayFunding(
            plan: plan,
            balances: inputs.balances,
            minimumTopUpMicros: minimumTopUpMicros,
            currency: inputs.fiat.currency,
            dollars: PublicKey.usdf.base58,
            names: fundingNames(paying: plan.payingCurrency)
        )
    }

    /// Each held currency's name by id, plus the paying currency's from its stored metadata when no
    /// balance names it.
    private func fundingNames(paying: String) -> [String: String] {
        var names = Dictionary(session.balances.map { ($0.mint.base58, $0.name) }, uniquingKeysWith: { first, _ in first })
        if names[paying] == nil,
           let mint = try? PublicKey(base58: paying),
           let metadata = session.storedMintMetadata(for: mint) {
            names[paying] = metadata.name
        }
        return names
    }

    /// Whether Apple Pay can add money here: the onramp is on for this viewer.
    var offersOnramp: Bool { onrampOffered() }

    /// What the USDC deposit quote found for this collection, from one snapshot of the balances and
    /// the wire rate: the figures and the rate they used come back together, so the card and the
    /// wait that restates the deposit never read the rate twice.
    func depositQuote() async -> DepositQuoteResult {
        guard !offersOnramp, let fiat = requestFiat else { return .notOffered }
        let quote = await quotedDeposit(for: fiat)
        // With no figure to quote, the deposit is offered only when the balances fall short. A
        // balance that already covers the request pays from the swipe sheet.
        if quote == .unavailable, coversWithoutTopUp(fiat) { return .covered }
        return quote
    }

    private func quotedDeposit(for fiat: FiatAmount) async -> DepositQuoteResult {
        // A request with no wire rate held can't be quoted, but it can still be funded. The wire
        // rate comes from the cache or, when the cache has none, the verified proof.
        guard let wire = await ratesController.wireRate(for: fiat.currency) else { return .unavailable }
        let currency = fiat.currency
        if currency != .usd { heldWireRate = (currency, wire) }
        guard let amountMicros = Self.microsIfRepresentable(fiat.value),
              let inputs = fundingInputs(fiat: fiat, usdRate: wire) else { return .unavailable }
        do {
            switch try suggestUsdcDeposit(
                amountMicros: amountMicros,
                currency: currency,
                usdRate: wire,
                selected: inputs.selected,
                lastPaid: inputs.lastPaid,
                dollars: PublicKey.usdf.base58,
                balances: inputs.balances
            ) {
            case .covered:
                return .covered
            case .suggested(let suggestion):
                return .offer(RequestDeposit(suggestion: suggestion, currency: currency, usdRate: wire))
            case .unavailable(let reason):
                logger.warning("USDC deposit quote unavailable", metadata: ["reason": "\(reason.rawValue)", "currency": "\(currency.rawValue)"])
                return .unavailable
            }
        } catch {
            ErrorReporting.captureError(error, reason: "USDC deposit suggestion failed", metadata: ["currency": currency.rawValue])
            return .unavailable
        }
    }

    /// The deposit the Pay tray's Add Money offers for `quote`, or `nil` when it offers none.
    ///
    /// An unavailable quote, one whose rate the app doesn't hold or can't use, still offers the
    /// Deposit USDC row, so the payer isn't left without an action. That deposit has no amount, so
    /// its card is left out, and its bill is USD 1:1. This is the only place that decides it. It
    /// reads no rate and fetches nothing.
    func depositOffer(for quote: DepositQuoteResult) -> RequestDeposit? {
        switch quote {
        case .offer(let deposit): deposit
        case .unavailable: RequestDeposit(suggestion: nil, currency: .usd, usdRate: 1)
        case .notOffered, .covered: nil
        }
    }

    /// The quote to use in place of `held`, which is the one on the Deposit USDC card, once the
    /// address is copied. The quote is always made again from the wallet and the wire rate as they
    /// stand, so a balance spent or a rate moved since the card opened both reach the armed amount.
    /// `nil` when the new quote is `held` itself, or when it offers no deposit (now covered, or no
    /// longer priced): `held` is then kept whole, figures and rate together, as Android's
    /// `CollectionFundingPlanner.refreshed` keeps its request. This only re-reads the rate the app
    /// already holds; it fetches nothing.
    func refreshedDepositQuote(after held: RequestDeposit) async -> RequestDeposit? {
        guard case .offer(let deposit) = await depositQuote(), deposit != held else { return nil }
        return deposit
    }

    /// The plan as the sheet's fee line and Payment Details draw it.
    var fundingSheet: CollectionPaymentSheetContent? {
        guard let funding = payFunding else { return nil }
        let display = CollectionFundingDisplay(
            plan: funding.plan,
            currency: funding.currency,
            dollars: funding.dollars,
            names: funding.names
        )
        return CollectionPaymentSheetContent(
            plan: funding.plan,
            display: display,
            currency: funding.currency,
            shortBy: funding.line.shortBy,
            minimumTopUpMicros: funding.minimumTopUpMicros
        )
    }

    /// The icon of the currency with this id, when the app has its metadata.
    func currencyImageURL(_ id: String) -> URL? {
        guard let mint = try? PublicKey(base58: id) else { return nil }
        return session.balance(for: mint)?.imageURL ?? session.storedMintMetadata(for: mint)?.imageURL
    }

    /// The paying currency's balance, for the sheet's pill; held at zero when conversions fund it.
    var payingBalance: ExchangedBalance? {
        if let plan = fundingPlan {
            return (try? PublicKey(base58: plan.payingCurrency)).flatMap(balanceOrZero(for:))
        }
        // A paid collection has nothing left to plan, but the sheet holds on success with the
        // pill still drawn: keep naming the currency the payment went out in.
        guard payable == nil, hasPaidCollection else { return nil }
        return selectedBalance
    }

    /// The wallet's balance of `mint`, or a zero one while its metadata is stored.
    private func balanceOrZero(for mint: PublicKey) -> ExchangedBalance? {
        guard let stored = session.balance(for: mint) ?? Self.emptyBalance(session.storedMintMetadata(for: mint)) else { return nil }
        return ExchangedBalance(stored: stored, exchangedFiat: stored.computeExchangedValue(with: ratesController.rateForBalanceCurrency()))
    }

    /// A zero balance for a currency with no balance row yet, so the pill can name it. The planner
    /// pays in Dollars before the server has listed a Dollars account; the first leg creates it.
    private static func emptyBalance(_ metadata: StoredMintMetadata?) -> StoredBalance? {
        guard let metadata else { return nil }
        return try? StoredBalance(
            quarks: 0,
            symbol: metadata.symbol,
            name: metadata.name,
            supplyFromBonding: metadata.supplyFromBonding,
            sellFeeBps: metadata.sellFeeBps,
            mint: metadata.mint,
            vmAuthority: metadata.vmAuthority,
            updatedAt: .now,
            imageURL: metadata.imageURL,
            costBasis: 0
        )
    }

    /// `value` in micros, floored; nil when it passes the Int64 range.
    private static func microsIfRepresentable(_ value: Decimal) -> Int64? {
        var scaled = value * 1_000_000
        var rounded = Decimal()
        NSDecimalRound(&rounded, &scaled, 0, .down)
        guard rounded.isFinite, rounded >= Decimal(Int64.min), rounded <= Decimal(Int64.max) else { return nil }
        return NSDecimalNumber(decimal: rounded).int64Value
    }

    /// The added amount, as "$5.00".
    private static func topUpText(_ pending: CollectionFundingStore.PendingTopUp) -> String {
        CollectionFundingDisplay.amountText(micros: micros(pending.amountUSD), currency: .usd)
    }

    private static func micros(_ value: Decimal) -> Int64 {
        var scaled = value * 1_000_000
        var rounded = Decimal()
        NSDecimalRound(&rounded, &scaled, 0, .down)
        return NSDecimalNumber(decimal: rounded).int64Value
    }

    /// Apple Pay's minimum purchase in the request's currency at `usdRate`, rounded up to its
    /// smallest unit, so a top-up at the minimum converts back to an order the deposit's own check
    /// accepts. `usdRate` is the wire rate's exact fraction, never the cached `Decimal`, which can
    /// read a hair off and round the minimum up a unit. `nil` when the figure passes 64 bits.
    static func minimumTopUpMicros(usdRate: UsdRate, minorDigits: Int) -> Int64? {
        // One unit of the currency's smallest digit, in micros: 10^(6 - minorDigits).
        let unit = (0..<(6 - min(max(minorDigits, 0), 6))).reduce(Int128(1)) { power, _ in power * 10 }
        guard let minimumUSDMicros = microsIfRepresentable(CoinbaseDepositOperation.minimumPurchaseUSD),
              let scaled = multiplied(Int128(minimumUSDMicros), usdRate.numerator),
              let divisor = multiplied(usdRate.denominator, unit),
              let units = multiplied(ceilDiv(scaled, divisor), unit) else { return nil }
        return Int64(exactly: units)
    }

    /// The USD order for a top-up of `topUpMicros` in the request's currency at `usdRate`, rounded
    /// up to the cent so what lands is never less than the plan counted on. `nil` when the figure
    /// passes 64 bits.
    static func topUpOrderUSD(topUpMicros: Int64, usdRate: UsdRate) -> Decimal? {
        guard topUpMicros >= 0,
              let scaled = multiplied(Int128(topUpMicros), usdRate.denominator),
              let divisor = multiplied(usdRate.numerator, 10_000),
              let cents = Int64(exactly: ceilDiv(scaled, divisor)) else { return nil }
        return Decimal(cents) / 100
    }

    private static func multiplied(_ lhs: Int128, _ rhs: Int128) -> Int128? {
        let (product, overflow) = lhs.multipliedReportingOverflow(by: rhs)
        return overflow ? nil : product
    }

    /// `numerator / denominator` rounded up, for a non-negative numerator and a positive denominator.
    private static func ceilDiv(_ numerator: Int128, _ denominator: Int128) -> Int128 {
        let (quotient, remainder) = numerator.quotientAndRemainder(dividingBy: denominator)
        return remainder == 0 ? quotient : quotient + 1
    }

    private static func roundedUp(_ value: Decimal, places: Int) -> Decimal {
        var value = value
        var rounded = Decimal()
        NSDecimalRound(&rounded, &value, places, .up)
        return rounded
    }

    /// Refetches the request right before the swipe sheet shows, taking the intent ID from it. A
    /// collection's intent ID comes from its own read, which also says when there is nothing to pay.
    func prepare() async -> Preparation {
        if request?.collection != nil { return await prepareCollection() }
        do {
            intentID = try await requests.refresh(requestID)
        } catch {
            showSendError()
            return .failed
        }
        needsRefetch = false
        if !isOpen {
            intentID = nil
            showRequestClosed()
            return .closed
        }
        guard intentID != nil, let request, let share else { return .nothingToPay }
        sheetSnapshot = SheetSnapshot(request: request, payable: .share(share))
        return .ready
    }

    private func prepareCollection() async -> Preparation {
        // Whether Apple Pay is offered picks the route (deposit, top-up or pay sheet), so a viewer
        // whose eligibility is still loading waits for it. A debug override or an account grant
        // already read applies at once and waits for nothing. When the flags still can't be read
        // after the retry (the session reports the failure), the onramp reads as off, so the
        // payer reaches the deposit instead of an error; an eligible payer misses the card
        // option until the flags load.
        if fundsCollection { _ = await onrampSettled() }
        do {
            intentID = try await requests.paymentIntentID(for: requestID)
        } catch let error as ErrorGetPaymentIntentID {
            intentID = nil
            switch error {
            case .notOpen:
                _ = try? await requests.refreshDetails(requestID)
                showRequestClosed()
                return .closed
            case .alreadyPaid, .notAPayer:
                fundingStore.clearSwapIDs(for: requestID)
                fundingExclusion = nil
                // Any top-up still on its way stays in the Dollars balance.
                fundingStore.clearPendingTopUp(for: requestID)
                _ = try? await requests.refreshDetails(requestID)
                return .nothingToPay
            case .denied, .notFound:
                // The store marked the request unavailable; the screen says so in place of its body.
                return .nothingToPay
            case .ok, .unknown, .transportFailure, .cancelled, .rejected:
                showSendError()
                return .failed
            }
        } catch {
            intentID = nil
            showSendError()
            return .failed
        }
        needsRefetch = false
        guard let request, let payable else {
            intentID = nil
            return .nothingToPay
        }
        await holdWireRate()
        sheetSnapshot = SheetSnapshot(request: request, payable: payable)
        return .ready
    }

    /// `payable` in the request's currency, nil when the request's currency or amount can't be read.
    private func payableFiat(_ payable: Payable, of request: GroupPaymentRequest) -> FiatAmount? {
        let currencyCode: String?
        let nativeAmount: Double
        switch payable {
        case .share(let share):
            currencyCode = request.split?.currency
            nativeAmount = share.nativeAmount
        case .fixed(let fixed):
            currencyCode = request.collection?.currency
            nativeAmount = fixed
        }
        guard let currency = currencyCode.flatMap({ try? CurrencyCode(currencyCode: $0) }),
              let value = Decimal(string: "\(nativeAmount)") else { return nil }
        return FiatAmount(value: value, currency: currency)
    }

    /// The funding step a payment takes when the picked balance falls short: add or convert money,
    /// then return whether the balance may now cover the payment, which is then priced again at a
    /// fresh rate. Nothing funds yet, so it returns false and the insufficient-funds dialog shows.
    private func coverShortfall(_ shortfall: ExchangedFiat?, in balance: ExchangedBalance) async -> Bool {
        false
    }

    /// `fiat` priced into `mint` at a fresh rate.
    private func price(_ fiat: FiatAmount, mint: PublicKey) async -> (amount: ExchangedFiat, pin: VerifiedState)? {
        guard let pin = await ratesController.currentPinnedState(for: fiat.currency, mint: mint),
              let amount = session.price(fiat, mint: mint, at: pin) else { return nil }
        return (amount, pin)
    }

    /// Pays exactly what the viewer owes: its amount in the request's currency, priced into the
    /// picked token.
    func submit() async -> Outcome {
        isSubmitting = true
        defer { isSubmitting = false }
        if let outcome = await refetchIfNeeded() { return outcome }
        if fundsCollection {
            return await submitFundedCollection()
        }
        guard let selectedBalance else {
            ErrorReporting.captureError(
                GroupSendViewModel.Error.noSpendableBalance,
                reason: "No spendable balance at request payment",
                metadata: ["requestID": "\(requestID)"]
            )
            showInsufficientFunds(shortfall: nil)
            return .failed
        }

        guard let request, let payable, let creator = request.creator,
              let intentID, let intentKey = try? PublicKey(intentID),
              let chatID = request.chatID,
              let fiat = payableFiat(payable, of: request) else {
            showSendError()
            return .failed
        }

        return await pay(fiat, as: payable, to: creator, in: chatID, intentKey: intentKey, from: selectedBalance, mayFund: true)
    }

    /// After a payment whose outcome isn't known, reads the intent ID again first. Returns the
    /// outcome to stop on, or nil to carry on paying.
    private func refetchIfNeeded() async -> Outcome? {
        guard needsRefetch else { return nil }
        switch await prepare() {
        case .ready: return nil
        case .nothingToPay where hasPaidCollection:
            // ALREADY_PAID: the attempt whose outcome was unknown landed, so don't pay again.
            return .success
        case .nothingToPay, .closed, .failed, .noBalance, .fundedByTopUp, .needsDeposit, .overLimit: return .failed
        }
    }

    // MARK: - Top-up -

    /// What the sheet's Add button does: adds `topUpMicros` of Dollars with Apple Pay, the amount
    /// the button showed, then funds and pays as soon as the Dollars land, with no second
    /// confirmation. A top-up this payment already ordered is waited on and never ordered again.
    /// Swaps an earlier attempt kept settle first, and nothing is ordered while one hasn't. When
    /// the balances read then need a different top-up, or none can be planned, nothing is ordered
    /// and the sheet shows the new short state. `finishing` runs as "Finishing Payment" starts.
    func addAndPay(topUpMicros: Int64, finishing: @escaping @MainActor () -> Void = {}) async -> Outcome {
        guard fundsCollection else { return .failed }
        // The run that started the payment ends it, so a second tap joining that run never ends it
        // twice or ends another run's.
        return await joiningTopUpRun { [self] in
            let outcome = await runAddAndPay(topUpMicros: topUpMicros, finishing: finishing)
            paymentDidEnd()
            return outcome
        } ?? .failed
    }

    /// Whether this payment's run holds one of the Access Key prompt's payments in flight. Another
    /// request's payment can be in flight at once, and its count is the coordinator's.
    @ObservationIgnored private var holdsPaymentInFlight = false

    /// Starts this payment's part in the Access Key prompt's payment in flight, once per run.
    private func paymentDidStart() {
        guard !holdsPaymentInFlight else { return }
        holdsPaymentInFlight = true
        accessKeyBackup.paymentDidStart()
    }

    /// Ends this payment's part in the payment in flight, whatever the outcome; nothing when it
    /// never started one.
    private func paymentDidEnd() {
        guard holdsPaymentInFlight else { return }
        holdsPaymentInFlight = false
        accessKeyBackup.paymentDidEnd()
    }

    private func runAddAndPay(topUpMicros: Int64, finishing: @MainActor () -> Void) async -> Outcome {
        if let outcome = await refetchIfNeeded() { return outcome }

        if let pending = fundingStore.pendingTopUp(for: requestID) {
            // Waiting on an earlier attempt's top-up resumes it, which is in flight as its order was,
            // and the record is this process's again.
            fundingStore.markTopUpLive(for: requestID)
            paymentDidStart()
            if let outcome = await finish(pending, finishing: finishing) {
                return outcome
            }
        }

        guard let request, let payable, let fiat = payableFiat(payable, of: request),
              wireUsdRate(for: fiat.currency) != nil else {
            showSendError()
            return .failed
        }
        // Checked before Apple Pay opens, so a payment the limit stops charges nothing.
        guard !exceedsSendLimit(fiat) else { return .failed }
        // A swap an earlier attempt kept may still land its Dollars, and one the server holds
        // unfunded is funded now, so each settles before the top-up is sized or its baseline read;
        // otherwise the user pays for money on its way.
        // The sheet closing during that wait stops the run: nothing is paid or ordered, and no
        // dialog shows over what's on screen now.
        switch await fundingExecutor.settleKeptSwaps(for: requestID, currency: fiat.currency) {
        case .nothingKept:
            break
        case .settled:
            guard !Task.isCancelled else { return .failed }
        case .pending:
            needsRefetch = true
            if !Task.isCancelled { showConversionPending() }
            return .failed
        case .failed:
            needsRefetch = true
            if !Task.isCancelled { showSendError() }
            return .failed
        }
        let baselineUSD: Decimal
        do {
            baselineUSD = try await topUpper.dollarsBalance()
        } catch {
            showSendError()
            return .failed
        }
        await holdWireRate()
        guard !lacksWireRate else {
            showRateUnavailable()
            return .failed
        }
        guard let plan = fundingPlan else {
            showInsufficientFunds(shortfall: nil)
            return .failed
        }
        // The balances cover it now, so the payment the button named runs without adding money.
        guard plan.topUpMicros > 0 else { return await submitFundedCollection(afterTopUp: false) }
        guard plan.topUpMicros == topUpMicros else { return .short }

        // Priced at the wire rate the plan used; with none there is no plan, so this always holds.
        guard let wire = wireUsdRate(for: fiat.currency), let usdRate = UsdRate(exchangeRate: wire),
              let amountUSD = Self.topUpOrderUSD(topUpMicros: plan.topUpMicros, usdRate: usdRate) else {
            showSendError()
            return .failed
        }
        // A sheet opened on an earlier top-up's "Finishing Payment" shows the short state behind
        // Apple Pay, as it does for the sheet's own Add button.
        isPickingUp = false
        let orderRef = topUpper.makeOrderRef()
        // The Apple Pay money passes straight through to the request, so the Access Key prompt
        // waits while it is in flight (spec A2, "Direct request payments"); set before the wallet
        // sheet opens.
        paymentDidStart()
        // Written before Apple Pay opens, so an attempt that dies mid-order leaves it behind.
        fundingStore.setPendingTopUp(
            .init(
                orderRef: orderRef,
                amountUSD: amountUSD,
                baselineUSD: baselineUSD,
                placedAt: clock(),
                authorized: false,
                payingCurrency: plan.payingCurrency
            ),
            for: requestID
        )
        let order = await topUpper.order(amountUSD: amountUSD, orderRef: orderRef) { [fundingStore, requestID] orderID in
            fundingStore.markTopUpAuthorized(for: requestID, orderID: orderID)
        }
        switch order {
        case .notCharged(let reason):
            fundingStore.clearPendingTopUp(for: requestID)
            showTopUpNotCharged(reason)
            return .failed
        case .charged, .mayDeliver:
            fundingStore.markTopUpAuthorized(for: requestID)
            guard let pending = fundingStore.pendingTopUp(for: requestID) else { return .failed }
            return await finish(pending, orderedThisRun: true, finishing: finishing) ?? .failed
        }
    }

    /// Whether a top-up this payment ordered hasn't been seen landing yet, or one is running.
    var hasPendingTopUp: Bool {
        topUpRun != nil || fundingStore.pendingTopUp(for: requestID) != nil
    }

    /// Called as the sheet opens, before its first frame: a top-up still to pick up opens it on
    /// "Finishing Payment". ``resumePendingTopUp()`` ends that, whatever it finds.
    func sheetWillOpen() {
        isPickingUp = fundsCollection && hasPendingTopUp
        hasPaidFromTopUp = false
    }

    /// Picks up a top-up an earlier attempt ordered, as the sheet opens after a relaunch: waits for
    /// its Dollars, then funds and pays. Returns nil when there's none to pick up, or when it
    /// turns out to have charged nothing, leaving the sheet on the state the balances give.
    func resumePendingTopUp() async -> Outcome? {
        defer { isPickingUp = false }
        guard fundsCollection, hasPendingTopUp else { return nil }
        return await joiningTopUpRun { [self] in
            if let outcome = await refetchIfNeeded() { return outcome }
            guard let pending = fundingStore.pendingTopUp(for: requestID) else { return nil }
            // A resume is in flight as its order was, and the record is this process's again.
            fundingStore.markTopUpLive(for: requestID)
            paymentDidStart()
            let outcome = await finish(pending)
            paymentDidEnd()
            return outcome
        }
    }

    /// The top-up running now. A sheet opened again while an earlier one's run is still going, or
    /// a second tap, waits on it rather than starting another that could pay a second time.
    private var topUpRun: Task<Outcome?, Never>?

    private func joiningTopUpRun(_ body: @escaping @MainActor () async -> Outcome?) async -> Outcome? {
        if let topUpRun { return await topUpRun.value }
        let run = Task { await body() }
        topUpRun = run
        defer { topUpRun = nil }
        return await withTaskCancellationHandler { await run.value } onCancel: { run.cancel() }
    }

    /// "Finishing Payment": waits for `pending`'s Dollars, then funds and pays from the balances
    /// as they are then, in the currency picked this visit, else the one the top-up was planned
    /// for. Returns nil when the record cleared with no Dollars seen: that top-up charged nothing,
    /// so nothing is paid without the viewer asking. Returns `.short`, paying nothing, when that
    /// currency can't be paid in any more. `orderedThisRun` is true for the order this run just
    /// placed, which is waited on before Coinbase is asked about it. `finishing` runs as
    /// "Finishing Payment" starts.
    private func finish(
        _ pending: CollectionFundingStore.PendingTopUp,
        orderedThisRun: Bool = false,
        finishing: @MainActor () -> Void = {}
    ) async -> Outcome? {
        // A relaunch loses the visit's pick; the record keeps the currency planned before Apple Pay.
        if pickedCurrency == nil, let recorded = pending.payingCurrency {
            pickedCurrency = try? PublicKey(base58: recorded)
        }
        // A notice from an earlier attempt never outlives this one.
        clearTopUpNotices()
        isFinishing = true
        defer { isFinishing = false }
        finishing()
        switch await settle(pending, orderedThisRun: orderedThisRun) {
        case .stopped: return .failed
        case .cleared:
            return nil
        case .orderFailed:
            showTopUpNotCharged(.failed)
            return .failed
        case .landed:
            // The sheet closed as the Dollars landed: they stay, and the next attempt pays from them.
            guard !Task.isCancelled else { return .failed }
            // The plan falls back to another currency only when the asked one can't be named; the
            // sheet then shows that plan rather than paying in a currency nobody picked.
            if let asked = pickedCurrency?.base58, let plan = fundingPlan, plan.payingCurrency != asked {
                return .short
            }
            let dialogBefore = session.dialogItem?.id
            let outcome = await submitFundedCollection(afterTopUp: true)
            // Set before "Finishing Payment" ends, so the sheet never draws the swipe in between.
            if outcome == .success { hasPaidFromTopUp = true }
            // The Dollars stay in the balance, and the tray's swipe pays from them with no new order.
            // When a conversion may have moved them or the payment may have landed, the tray keeps
            // the Pay page under the failure's own dialog instead of claiming where they are. A
            // refresh that reads the share paid means the payment landed, so they're not still there.
            if outcome == .failed, isInTray, failureLeftDollarsUnspent, !hasPaidCollection {
                topUpSafe = Self.topUpText(pending)
                // The retry page takes the place of the failure's dialog (R21). Nothing awaits
                // between the dialog being set and here, so it never draws.
                if session.dialogItem?.id != dialogBefore { session.dialogItem = nil }
            }
            return outcome
        }
    }

    private enum Settlement {
        /// The Dollars were seen and the record cleared.
        case landed
        /// The record cleared with no Dollars seen: the order charged nothing.
        case cleared
        /// Still waiting, or the wait was cut short; the record stays.
        case stopped
        /// Coinbase read the authorized order back as failed, so no Dollars are coming for it; the
        /// record cleared and the next attempt orders again.
        case orderFailed
    }

    /// Waits for `pending`'s Dollars and returns whether the payment can go on. Its record clears
    /// the moment they're seen, before any conversion or pay spends them.
    ///
    /// One Apple Pay never reported authorized charged nothing unless the app died in the moment
    /// between the two; it is waited on for at most the settlement window from when it was placed,
    /// then counted as failed. One that was authorized stays until its Dollars are seen, or until
    /// Coinbase reads its order back as failed, asked when the wait runs out and, for a record an
    /// earlier run left, before it too.
    private func settle(_ pending: CollectionFundingStore.PendingTopUp, orderedThisRun: Bool) async -> Settlement {
        let target = CollectionTopUpTarget.target(baselineUSD: pending.baselineUSD, amountUSD: pending.amountUSD)
        if !pending.authorized {
            let landed: Bool
            if clock().timeIntervalSince(pending.placedAt) < Self.settlementSeconds {
                landed = await topUpper.awaitDollars(reaching: target)
                // A wait cut short, say by the sheet closing, decides nothing.
                if !landed, Task.isCancelled { return .stopped }
            } else {
                landed = ((try? await topUpper.dollarsBalance()) ?? 0) >= target
            }
            fundingStore.clearPendingTopUp(for: requestID)
            return landed ? .landed : .cleared
        }
        if !orderedThisRun, await orderFailed(pending) { return .orderFailed }
        guard await topUpper.awaitDollars(reaching: target) else {
            guard !Task.isCancelled else { return .stopped }
            if await orderFailed(pending) { return .orderFailed }
            showMoneyStillOnItsWay(pending)
            return .stopped
        }
        fundingStore.clearPendingTopUp(for: requestID)
        return .landed
    }

    /// Whether Coinbase reads `pending`'s order back as failed, clearing the record when it does.
    /// A record with no order id, or a lookup that can't tell, keeps it.
    private func orderFailed(_ pending: CollectionFundingStore.PendingTopUp) async -> Bool {
        guard let orderID = pending.orderID, await topUpper.orderFailed(orderID: orderID) else { return false }
        fundingStore.clearPendingTopUp(for: requestID)
        return true
    }

    private static var settlementSeconds: TimeInterval {
        let (seconds, attoseconds) = AddMoneyTiming.settlementTimeout.components
        return TimeInterval(seconds) + TimeInterval(attoseconds) / 1e18
    }

    /// Clears a pending top-up whose Dollars the balance already shows, without waiting.
    private func clearLandedTopUp() async {
        guard let pending = fundingStore.pendingTopUp(for: requestID), pending.authorized,
              let dollars = try? await topUpper.dollarsBalance(),
              dollars >= CollectionTopUpTarget.target(baselineUSD: pending.baselineUSD, amountUSD: pending.amountUSD)
        else { return }
        fundingStore.clearPendingTopUp(for: requestID)
    }

    /// Converts what the plan needs into the paying currency, each swap settled before the next,
    /// then pays once from it. Funding runs before the funds gate because a paying currency held
    /// at zero can't be priced there. `afterTopUp` is set once Dollars this attempt added have
    /// landed; a plan still short then asks again rather than ordering more.
    private func submitFundedCollection(afterTopUp: Bool = false) async -> Outcome {
        if !afterTopUp { await clearLandedTopUp() }
        // Only a refused payment from the Dollars sets this; every earlier stop shows its dialog.
        failureLeftDollarsUnspent = false
        guard let request, let payable, let creator = request.creator,
              let intentID, let intentKey = try? PublicKey(intentID),
              let chatID = request.chatID,
              let fiat = payableFiat(payable, of: request) else {
            showSendError()
            return .failed
        }
        guard !exceedsSendLimit(fiat) else { return .failed }
        // The plan prices only at the wire rate. A proof that arrived since the sheet opened gives
        // one; with none still, the pin the payment needs is missing too.
        await holdWireRate()
        guard !lacksWireRate else {
            showRateUnavailable()
            return .failed
        }

        let funding = await fundingExecutor.fund(requestID, currency: fiat.currency, plan: { self.fundingPlan(excluding: $0) })
        if let excluded = fundingExecutor.lastExclusion { rememberExclusion(excluded) }
        logger.info("Collection funding finished", metadata: [
            "requestID": "\(requestID)",
            "outcome": "\(funding)",
        ])
        switch funding {
        case .funded:
            break
        case .short:
            // The sheet shows the short state for the plan as read now; a top-up waits for the
            // user to confirm it. A plan that can't be built at all keeps today's dialog.
            guard fundingPlan != nil else {
                showInsufficientFunds(shortfall: fundingShortfall(in: fiat.currency))
                return .failed
            }
            return .short
        case .failed:
            // Swaps that landed stay converted; the retry reads the intent ID again before funding.
            needsRefetch = true
            showSendError()
            return .failed
        case .pending:
            // The swap keeps its id; the retry waits on it before converting anything more.
            needsRefetch = true
            showConversionPending()
            return .failed
        }

        guard let paying = payingBalance else {
            showInsufficientFunds(shortfall: nil)
            return .failed
        }
        guard await awaitPinCovers(fiat, mint: paying.stored.mint) else {
            needsRefetch = true
            showConversionPending()
            return .failed
        }
        selectedBalance = paying
        let outcome = await pay(fiat, as: payable, to: creator, in: chatID, intentKey: intentKey, from: paying, mayFund: false)
        // Paying from Dollars converts nothing out of them, so they're still there when the server
        // refused the payment. One never sent failed locally and keeps its dialog (a missing rate is
        // "Rate Unavailable", R25); one whose answer never came may have landed.
        failureLeftDollarsUnspent = paying.stored.mint == .usdf && lastSubmission == .refused
        if outcome == .success {
            fundingStore.recordPaid(currency: paying.stored.mint.base58)
            fundingStore.clearSwapIDs(for: requestID)
            fundingExclusion = nil
        }
        return outcome
    }

    /// Whether the payment, priced at the signed pin it will carry, covers `fiat` to within half a
    /// minor unit, read up to `pinChecks` times 1 s apart. Funding checked coverage at the
    /// balances' stored supply, but the pin can still be from before a buy: the new tokens then
    /// price short, and `pay` would call a funded payment short. True when no pin answers, so
    /// `pay` shows its own rate error.
    private func awaitPinCovers(_ fiat: FiatAmount, mint: PublicKey) async -> Bool {
        var priced = false
        for check in 0..<Self.pinChecks {
            if check > 0 { try? await Task.sleep(for: .seconds(1)) }
            guard !Task.isCancelled else { return false }
            guard let (amount, pin) = await price(fiat, mint: mint) else { continue }
            priced = true
            let covered = covers(amount.nativeAmount, fiat)
            logger.info("Collection payment pin read", metadata: [
                "requestID": "\(requestID)",
                "check": "\(check + 1)",
                "pinTimestamp": "\(pin.timestamp)",
                "covered": "\(covered)",
            ])
            // Priced capped at the balance, so a short read is the holding's value: debug only.
            logger.debug("Collection payment pin priced", metadata: [
                "requestID": "\(requestID)",
                "priced": "\(amount.nativeAmount.value)",
            ])
            if covered { return true }
        }
        return !priced
    }

    /// Pin reads after funding, waiting for a pin that includes what the conversions delivered.
    private static let pinChecks = 10

    /// What the balances fall short by, for today's short state, priced at the wire rate the plan
    /// used. With no wire rate there is no plan, so no figure shows.
    private func fundingShortfall(in currency: CurrencyCode) -> ExchangedFiat? {
        guard let plan = fundingPlan, plan.shortfallMicros > 0,
              let wire = wireUsdRate(for: currency) else { return nil }
        return ExchangedFiat(
            nativeAmount: FiatAmount(value: Decimal(plan.shortfallMicros) / 1_000_000, currency: currency),
            rate: Rate(exchangeRate: wire, currency: currency)
        )
    }

    private func pay(
        _ fiat: FiatAmount,
        as payable: Payable,
        to creator: UserID,
        in chatID: ConversationID,
        intentKey: PublicKey,
        from selectedBalance: ExchangedBalance,
        mayFund: Bool
    ) async -> Outcome {
        lastSubmission = .notSent
        let mint = selectedBalance.stored.mint
        guard let (amount, pin) = await price(fiat, mint: mint) else {
            ErrorReporting.captureError(
                RatesController.Error.exchangeRateUnavailable,
                reason: "No fresh rate at request payment",
                metadata: ["mint": mint.base58]
            )
            showRateUnavailable()
            return .failed
        }

        // Gate on the uncapped amount: `amount` is capped at the balance, so it always passes.
        let entered = selectedBalance.enteredFiat(for: fiat.value, rate: pin.rate)
        let uncapped: ExchangedFiat
        switch payable {
        case .share:
            uncapped = entered ?? amount
        case .fixed:
            // A collection takes only its fixed amount, so never gate on a capped one.
            guard let entered else {
                showInsufficientFunds(shortfall: nil)
                return .failed
            }
            uncapped = entered
        }
        switch session.hasSufficientFunds(for: uncapped) {
        case .insufficient(let shortfall):
            guard mayFund, await coverShortfall(shortfall, in: selectedBalance) else {
                showInsufficientFunds(shortfall: shortfall)
                return .failed
            }
            return await pay(fiat, as: payable, to: creator, in: chatID, intentKey: intentKey, from: selectedBalance, mayFund: false)
        case .sufficient:
            break
        }
        // `amount` is capped at the balance; a collection never sends less than its fixed amount.
        switch payable {
        case .fixed where !covers(amount.nativeAmount, fiat):
            showInsufficientFunds(shortfall: nil)
            return .failed
        case .fixed, .share:
            break
        }

        guard !exceedsSendLimit(amount.nativeAmount) else { return .failed }

        let creatorOwner: PublicKey
        do {
            creatorOwner = try await resolver.resolveUserID(creator)
        } catch {
            showSendError()
            return .failed
        }

        // From here the payment may reach the server; only a typed refusal says it didn't land.
        lastSubmission = .unknown
        do {
            let payer = self.payer
            let requestID = self.requestID
            try await withDeadline(.now + submissionTimeout) { @MainActor in
                try await payer.payRequestShare(
                    amount: amount,
                    verifiedState: pin,
                    to: creatorOwner,
                    chatID: chatID,
                    paymentRequestID: requestID,
                    intentID: intentKey
                )
            }
            self.intentID = nil
            Analytics.sentCash(exchangedFiat: amount, context: .paymentRequest, error: nil)
            Analytics.paymentRequestPaid(
                requestID: requestID,
                requesterID: creator,
                chatID: chatID,
                chat: chatKind(for: chatID),
                exchangedFiat: amount,
                error: nil
            )
            _ = try? await requests.refreshDetails(requestID)
            return .success
        } catch is CancellationError where !Task.isCancelled {
            // The deadline passed. The next tap reads the intent ID again, so it can't pay twice.
            let error = SubmissionError.unanswered
            ErrorReporting.captureError(
                error,
                reason: "Request payment submission unanswered",
                metadata: ["requestID": "\(requestID)"]
            )
            Analytics.sentCash(exchangedFiat: amount, context: .paymentRequest, error: error)
            Analytics.paymentRequestPaid(
                requestID: requestID,
                requesterID: creator,
                chatID: chatID,
                chat: chatKind(for: chatID),
                exchangedFiat: amount,
                error: error
            )
            needsRefetch = true
            showPaymentNotConfirmed()
            // The sheet unlocks as this returns; the refetch doesn't hold it.
            Task { [requests, requestID] in _ = try? await requests.refreshDetails(requestID) }
            return .failed
        } catch {
            Analytics.sentCash(exchangedFiat: amount, context: .paymentRequest, error: error)
            Analytics.paymentRequestPaid(
                requestID: requestID,
                requesterID: creator,
                chatID: chatID,
                chat: chatKind(for: chatID),
                exchangedFiat: amount,
                error: error
            )
            needsRefetch = true
            guard !(error is CancellationError) else { return .failed }
            // A refusal because the request ended reads as "Request Closed", not a send failure.
            _ = try? await requests.refreshDetails(requestID)
            if isOpen {
                if Self.isRefusal(error) { lastSubmission = .refused }
                showSendError()
            } else {
                self.intentID = nil
                showRequestClosed()
            }
            return .failed
        }
    }

    /// A payment submission the server didn't answer within ``submissionTimeout``.
    private enum SubmissionError: Error {
        case unanswered
    }

    private func chatKind(for chatID: ConversationID) -> ChatKind {
        let kind = sheetSnapshot?.request.kind ?? request?.kind
        if kind == .dm {
            return .dm
        }
        if let conversation = conversationController.conversation(withID: chatID), !conversation.isPrivate {
            return .community
        }
        return .privateGroup
    }

    /// How the last ``pay(_:as:to:in:intentKey:from:mayFund:)`` left its submission.
    private enum Submission {
        /// It stopped before anything was sent.
        case notSent
        /// The server answered and refused it.
        case refused
        /// It was sent and may have landed: no answer came, the answer wasn't a refusal, or the
        /// request closed around it.
        case unknown
    }

    /// Whether `error` is the server answering a submission with a refusal, so the payment didn't
    /// land. A transport or stream error says nothing either way, and neither does a duplicate
    /// intent: the payment under that id may have landed.
    private static func isRefusal(_ error: any Error) -> Bool {
        switch error as? ErrorSubmitIntent {
        case .staleState(let reasons, _)?:
            return !reasons.contains { $0.lowercased().contains("intent already exists") }
        case .denied?, .invalidIntent?, .signatureError?:
            return true
        case .unknown?, .deviceTokenUnavailable?, .grpcStatus?, .grpcError?, nil:
            return false
        }
    }

    /// Whether `priced` pays `fiat` to within half its currency's smallest unit.
    private func covers(_ priced: FiatAmount, _ fiat: FiatAmount) -> Bool {
        guard priced.currency == fiat.currency else { return false }
        let halfUnit = Decimal(sign: .plus, exponent: -fiat.currency.maximumFractionDigits, significand: 5) / 10
        return priced.value >= fiat.value - halfUnit
    }

    private var hasPaidCollection: Bool {
        request?.collection != nil && requests.payers.hasPaid(requestID, viewer: session.userID) == true
    }

    private var isOpen: Bool {
        guard let request else { return false }
        switch request.effectiveStatus(at: clock()) {
        case .open:                                    return true
        case .completed, .closed, .expired, .unknown:  return false
        }
    }

    private func showInsufficientFunds(shortfall: ExchangedFiat?) {
        let title = shortfall.map { "You're \($0.nativeAmount.formatted()) Short" } ?? "You Need More Cash"
        let subtitle = shortfall == nil
            ? "Please add more cash, or select a different Community Currency"
            : "Add more cash, or select a different Community Currency"
        session.dialogItem = .error(title: title, subtitle: subtitle) {
            .destructive("Add More Cash") { [weak self] in
                self?.depositMint = self?.selectedBalance?.stored.mint ?? .usdf
            };
            .dismiss(kind: .subtle)
        }
    }

    private func showRequestClosed() {
        session.dialogItem = .error(
            title: "Request Closed",
            subtitle: "This request is no longer accepting payments."
        )
    }

    private func showTopUpNotCharged(_ reason: CollectionTopUpOrder.NotCharged) {
        switch reason {
        case .cancelled:
            break
        case .timedOut:
            session.dialogItem = .info(
                title: String(localized: "Purchase Timed Out", comment: "Title shown when Apple Pay wasn't authorized in time while adding money for a payment"),
                subtitle: String(localized: "Purchases must be authorized within 60 seconds", comment: "Body shown when Apple Pay wasn't authorized in time while adding money for a payment")
            )
        case .rejected(let title, let subtitle):
            session.dialogItem = .error(title: title, subtitle: subtitle)
        case .failed:
            session.dialogItem = .error(
                title: String(localized: "Something Went Wrong", comment: "Title shown when adding money for a payment failed before anything was charged"),
                subtitle: String(localized: "Please try again later", comment: "Body shown when adding money for a payment failed before anything was charged")
            )
        }
    }

    /// No frame draws this state; the copy says what the spec asks for. The record stays, so the
    /// next tap waits on the same order again instead of placing another.
    /// In the Pay tray the tray reads the same thing as a page instead.
    private func showMoneyStillOnItsWay(_ pending: CollectionFundingStore.PendingTopUp) {
        if isInTray {
            topUpStillOnItsWay = Self.topUpText(pending)
            return
        }
        session.dialogItem = .info(
            title: String(localized: "Money Still on Its Way", comment: "Title shown when money added with Apple Pay for a payment hasn't arrived yet"),
            subtitle: String(localized: "The money you added hasn’t arrived yet. Try again shortly and you won’t be charged again.", comment: "Body shown when money added with Apple Pay for a payment hasn't arrived yet")
        )
    }

    /// Whether `fiat` is over the next-transaction send limit, showing the limit dialog when it is.
    private func exceedsSendLimit(_ fiat: FiatAmount) -> Bool {
        let sendLimit = session.sendLimitFor(currency: fiat.currency) ?? .zero
        guard fiat.value > sendLimit.nextTransaction.value else { return false }
        showSendLimit()
        return true
    }

    /// Shows "Transaction Limit Reached", with Pay Another Way when `payAnotherWay` has a DM to open.
    /// Every place the limit stops this payment shows it from here.
    func showSendLimit() {
        session.dialogItem = Self.sendLimitDialog(payAnotherWay: payAnotherWay())
    }

    /// Whether the request's amount is over a send limit the app already holds. Unlike
    /// `exceedsSendLimit`, which reads a missing limit as zero when a payment is about to go out,
    /// this is false when no limit is known yet, so a limit that hasn't loaded never blocks the
    /// offer of funding. Shows nothing.
    var exceedsKnownSendLimit: Bool {
        guard let fiat = requestFiat, let limit = session.sendLimitFor(currency: fiat.currency) else { return false }
        return fiat.value > limit.nextTransaction.value
    }

    /// The "Transaction Limit Reached" dialog. With `payAnotherWay`, it offers that ahead of Not Now,
    /// so a payer who can't pay inside the app can still message the requester; the DM opens once
    /// the dialog has left the screen. Without it, OK alone.
    static func sendLimitDialog(payAnotherWay: (() -> Void)?) -> DialogItem {
        let title = "Transaction Limit Reached"
        let subtitle = "Flipcash is designed for small, every day transactions. Send limits reset daily"
        guard let payAnotherWay else {
            return .error(title: title, subtitle: subtitle) {
                DialogAction.okay(kind: .destructive)
            }
        }
        var chosen = false
        return DialogItem.error(title: title, subtitle: subtitle) {
            DialogAction.standard("Pay Another Way") { chosen = true }
            DialogAction.notNow()
        }
        .onDismiss {
            if chosen { payAnotherWay() }
        }
    }

    /// No frame draws this state; the copy says what the spec asks for.
    private func showPaymentNotConfirmed() {
        session.dialogItem = .info(
            title: String(localized: "Payment Not Confirmed", comment: "Title shown when a payment submission went unanswered, so whether it landed isn't known yet"),
            subtitle: String(localized: "We couldn’t confirm your payment yet. Check back shortly. You won’t be charged twice.", comment: "Body shown when a payment submission went unanswered, so whether it landed isn't known yet")
        )
    }

    /// No frame draws this state; the copy says what the spec asks for.
    private func showConversionPending() {
        session.dialogItem = .info(
            title: String(localized: "Conversion Pending", comment: "Title shown when a currency conversion for a payment hasn't settled yet"),
            subtitle: String(localized: "Your conversion is still pending. Try again shortly.", comment: "Body shown when a currency conversion for a payment hasn't settled yet")
        )
    }

    private func showSendError() {
        session.dialogItem = .error(
            title: "Couldn't Send",
            subtitle: "We couldn't complete the transfer. Please try again."
        )
    }

    private func showRateUnavailable() {
        session.dialogItem = .error(
            title: "Rate Unavailable",
            subtitle: "Couldn't get a fresh rate. Please try again."
        )
    }
}
