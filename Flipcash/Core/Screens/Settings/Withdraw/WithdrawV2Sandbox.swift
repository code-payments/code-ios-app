//
//  WithdrawV2Sandbox.swift
//  Flipcash
//

#if DEBUG
import SwiftUI
import FlipcashCore
import FlipcashStore

/// Withdraw v2 from amount entry to review with fixed funds, a stubbed address check and a
/// scripted quote refresh, standing in for the whole app when launched with
/// `--withdraw-v2-sandbox`. Every swipe is refused, so nothing is ever submitted. DEBUG-only.
///
/// Every variant launches signed out on a throwaway in-memory keychain, with no Firebase and with
/// clients that are offline, or on the scripted server when there is one. It skips the app's own
/// sign-in launch, and it neither registers for push nor handles notifications. The app decides that
/// from ``isRequested(in:)`` before it builds its container, so a sandbox never reaches a live service.
///
/// - `--withdraw-v2-sandbox`: USD. $200.00 of Dollars plus $54.65 in another currency at the 1%
///   default sell fee, so the ceiling reads "Enter up to $254.65", the whole balance before the
///   conversion fee. The fee is $0.50.
/// - `--withdraw-v2-sandbox-cad`: the same balances shown in CAD. Each refresh moves the rate
///   through 1.39, 1.40 and 1.43, so a mixed review of CA$300 lands up (3.5b), down 0.7% (3.5b),
///   then down 2.1% (3.5c), and round again.
/// - `--withdraw-v2-sandbox-54`: USD. $1.00 of Dollars plus 53 other currencies, so an amount
///   near the ceiling uses 54 currencies.
/// - `--withdraw-v2-sandbox-review=<state>`, with or without `-cad`: opens a mixed review straight
///   at `ready` (3.4), `updating` (3.5), `updated` (3.5b, pill held), `dropped` (3.5c) or
///   `breakdown` (3.7). USD reviews $10.23 over $5.00 of Dollars, so 3.5c reads the copy's
///   "$9.68 to $9.45"; CAD reviews CA$300.00 at 1.40, moving to 1.39 (3.5b) or 1.43 (3.5c).
/// - `--withdraw-v2-sandbox-activity[=<event>]`: Money, with a seeded history of withdrawals (one
///   processing, one completed with its fee and amount sent, one failed, one from before v2) among
///   other rows. `=settling` completes the processing one 30 seconds after launch, and `=arriving`
///   adds a new one after 15. Shows nothing unless launched against a scripted server too, with
///   `--ui-testing --e2e-scenario scripted-base`, because Money syncs with whatever server it has.
struct WithdrawV2Sandbox: View {

    /// Any `--withdraw-v2-sandbox…` argument opens the sandbox.
    static var isRequested: Bool { isRequested(in: arguments) }

    /// Whether `arguments` ask for any variant of the sandbox.
    nonisolated static func isRequested(in arguments: [String]) -> Bool {
        arguments.contains { $0.hasPrefix("--withdraw-v2-sandbox") }
    }

    private static var arguments: [String] { ProcessInfo.processInfo.arguments }

    /// How often the sandbox refreshes a mixed review's quote.
    private static let refreshInterval: Duration = .seconds(5)

    /// The rates a CAD sandbox moves through, one per refresh.
    private static let cadRates: [Decimal] = [1.39, 1.40, 1.43]

    /// Built once, when the sandbox appears. The app's body observes and re-runs whatever `init`
    /// builds, and a session changes as it starts, so building it there never settles.
    @State private var sessionContainer: SessionContainer?
    @State private var script = QuoteScript()

    private let scenario: Scenario

    private let container: Container

    /// Takes the app's container: `Container.mock` configures Firebase a second time and aborts.
    init(container: Container) {
        self.container = container
        if Self.arguments.contains(where: { $0.hasPrefix("--withdraw-v2-sandbox-cad") || $0.hasPrefix("--withdraw-v2-sandbox-review-cad") }) {
            scenario = .cad
        } else if Self.arguments.contains("--withdraw-v2-sandbox-54") {
            scenario = .manyCurrencies
        } else {
            scenario = .usd
        }
    }

    /// The review state asked for with `--withdraw-v2-sandbox-review[-cad]=<state>`, or nil.
    private static var reviewState: ReviewState? {
        for argument in arguments {
            guard argument.hasPrefix("--withdraw-v2-sandbox-review"),
                  let value = argument.split(separator: "=", maxSplits: 1).last,
                  argument.contains("=") else { continue }
            return ReviewState(rawValue: String(value))
        }
        return nil
    }

    private static var showsActivity: Bool { arguments.contains { $0.hasPrefix("--withdraw-v2-sandbox-activity") } }

    var body: some View {
        if let sessionContainer {
            routes
                .environment(sessionContainer.session)
                .environment(sessionContainer.ratesController)
        } else {
            Color.clear.onAppear { sessionContainer = makeSessionContainer() }
        }
    }

    @ViewBuilder
    private var routes: some View {
        if Self.showsActivity, let sessionContainer {
            ActivityRoute(container: container, sessionContainer: sessionContainer)
        } else if let state = Self.reviewState {
            ReviewRoute(scenario: scenario, state: state)
        } else {
            entryFlow
        }
    }

    /// A session with a throwaway key and an in-memory database, so it can move no funds, and with no
    /// connection to the device's notifications.
    func makeSessionContainer() -> SessionContainer {
        let database = try! Database(inMemory: .current)
        if Self.showsActivity { try! database.insertActivities(activities: ActivityRoute.history) }
        let ratesController = RatesController(container: container, database: database, sharedDefaults: nil)
        let historyController = HistoryController(container: container, database: database, owner: .mock)
        return SessionContainer(
            session: Session(
                container: container,
                historyController: historyController,
                ratesController: ratesController,
                database: database,
                keyAccount: .mock,
                owner: .mock,
                userID: UUID()
            ),
            database: database,
            client: container.client,
            walletConnection: .mock,
            ratesController: ratesController,
            historyController: historyController,
            pushController: PushController(owner: .mock, client: container.flipClient, connectsToSystem: false),
            contactSyncController: ContactSyncController(client: container.flipClient, database: database, owner: .mock),
            flipClient: container.flipClient
        )
    }

    private var entryFlow: some View {
        WithdrawV2EntryFlow(
            funds: scenario.funds(fx: 1.40),
            checker: { _ in
                try await Task.sleep(for: .milliseconds(800))
                return .valid
            },
            refresh: WithdrawQuoteRefresh(interval: Self.refreshInterval) { [scenario, script] in
                try await Task.sleep(for: .milliseconds(600))
                return scenario.funds(fx: script.nextRate())
            },
            onSubmit: { _, _ in throw SubmitDisabled() }
        )
    }

    /// The sandbox submits nothing.
    private struct SubmitDisabled: Error {}

    private enum ReviewState: String {
        case ready, updating, updated, dropped, breakdown
    }

    /// A mixed review opened straight at one state, for screenshots of each.
    private struct ReviewRoute: View {
        let scenario: Scenario
        let state: ReviewState

        @State private var model: WithdrawReviewModel
        @State private var submission = WithdrawSubmissionModel(coordinator: nil)
        @State private var path: [ReviewState]

        init(scenario: Scenario, state: ReviewState) {
            self.scenario = scenario
            self.state = state
            let review = scenario.review
            _model = State(initialValue: WithdrawReviewModel(
                amountMicros: review.amountMicros,
                address: .usdc,
                funds: review.funds,
                clock: HoldingClock(),
                onSubmit: { _, _ in throw SubmitDisabled() }
            ))
            _path = State(initialValue: state == .breakdown ? [.breakdown] : [])
        }

        var body: some View {
            NavigationStack(path: $path) {
                WithdrawV2ReviewScreen(model: model, submission: submission, refresh: nil) {
                    path.append(.breakdown)
                }
                .navigationDestination(for: ReviewState.self) { _ in
                    WithdrawV2BreakdownScreen(model: model)
                }
            }
            .task {
                let review = scenario.review
                switch state {
                case .ready, .breakdown:
                    break
                case .updating:
                    await model.refresh { try await Task.sleep(for: .seconds(86_400)); return review.funds }
                case .updated:
                    await model.refresh { review.up }
                case .dropped:
                    await model.refresh { review.down }
                }
            }
        }
    }

    /// Money over a seeded history, for the withdrawal rows and their Details.
    private struct ActivityRoute: View {
        let container: Container
        let sessionContainer: SessionContainer

        /// What happens to the history while it is on screen.
        enum Event: String {
            case settling, arriving

            init?(argument: String) {
                guard argument.hasPrefix("--withdraw-v2-sandbox-activity="),
                      let value = argument.split(separator: "=", maxSplits: 1).last else { return nil }
                self.init(rawValue: String(value))
            }
        }

        var body: some View {
            if ScriptedMode.server == nil {
                Text("Launch with --ui-testing --e2e-scenario scripted-base")
            } else {
                HomeTabView()
                    .injectingEnvironment(from: sessionContainer)
                    .injectingEnvironment(from: container)
                    .onAppear { sessionContainer.appRouter.showTab(.wallet) }
                    .task { await play(on: sessionContainer.database) }
            }
        }

        private func play(on database: Database) async {
            switch WithdrawV2Sandbox.arguments.lazy.compactMap({ Event(argument: $0) }).first {
            case .settling:
                try? await Task.sleep(for: .seconds(30))
                write(Self.settled, to: database)
            case .arriving:
                try? await Task.sleep(for: .seconds(15))
                write(Self.withdrawal(5, usd: 7.5, date: .now, state: .completed, swap: .succeeded), to: database)
            case nil:
                break
            }
        }

        /// Writes in a transaction, as the feed sync does: only a transaction tells the screens.
        private func write(_ activity: Activity, to database: Database) {
            database.transaction { try! $0.insertActivities(activities: [activity]) }
        }

        /// Newest first: processing, completed, failed, a received payment, a conversion, then a
        /// withdrawal from the flow before v2, which carries no swap.
        static var history: [Activity] {
            [
                withdrawal(1, usd: 10, date: .now.addingTimeInterval(-120), state: .pending, swap: .pending),
                withdrawal(2, usd: 25, date: .now.addingTimeInterval(-300), state: .completed, swap: .succeeded),
                withdrawal(3, usd: 12, date: .now.addingTimeInterval(-600), state: .completed, swap: .failed),
                Activity(id: id(20), state: .completed, kind: .received, title: "Received", exchangedFiat: usd(40), date: .now.addingTimeInterval(-900), metadata: nil),
                Activity(id: id(21), state: .completed, kind: .swapped, title: "Converted", exchangedFiat: usd(15), date: .now.addingTimeInterval(-1200), metadata: .swap(swap(usd: 15, state: .succeeded))),
                withdrawal(4, usd: 30, date: Date(timeIntervalSince1970: 1_795_358_460), state: .completed, swap: nil),
            ]
        }

        /// The processing withdrawal once it has gone through.
        private static var settled: Activity {
            withdrawal(1, usd: 10, date: .now.addingTimeInterval(-150), state: .completed, swap: .succeeded)
        }

        private static func withdrawal(
            _ index: UInt8,
            usd amount: Decimal,
            date: Date,
            state: Activity.State,
            swap swapState: Activity.SwapMetadata.State?
        ) -> Activity {
            Activity(
                id: id(index),
                state: state,
                kind: .withdrew,
                title: "Withdrew",
                exchangedFiat: usd(amount),
                date: date,
                metadata: swapState.map { .swap(swap(usd: amount, state: $0)) }
            )
        }

        /// Dollars to USDC for a $0.50 fee. The amount sent is known only once the swap succeeds.
        private static func swap(usd amount: Decimal, state: Activity.SwapMetadata.State) -> Activity.SwapMetadata {
            let sent = usd(amount - 0.5)
            return Activity.SwapMetadata(
                fromMint: .usdf,
                fromQuarks: usd(amount).onChainAmount.quarks,
                fromFiat: .usd(amount),
                toMint: .usdc,
                toQuarks: state == .succeeded ? sent.onChainAmount.quarks : nil,
                toFiat: state == .succeeded ? sent.nativeAmount : nil,
                fee: .usd(0.5),
                state: state
            )
        }

        private static func usd(_ amount: Decimal) -> ExchangedFiat {
            ExchangedFiat(nativeAmount: .usd(amount), rate: Rate(fx: 1, currency: .usd))
        }

        private static func id(_ index: UInt8) -> PublicKey {
            try! PublicKey([UInt8](repeating: index, count: 32))
        }
    }

    /// A clock whose sleeps last a day, so the "Updated" pill holds for a screenshot.
    private struct HoldingClock: Clock {
        var now: ContinuousClock.Instant { .now }
        var minimumResolution: Duration { .zero }

        func sleep(until deadline: ContinuousClock.Instant, tolerance: Duration?) async throws {
            try await Task.sleep(for: .seconds(86_400))
        }
    }

    /// Hands out the CAD rates in turn.
    @MainActor
    private final class QuoteScript {
        private var index = 0

        func nextRate() -> Decimal {
            defer { index += 1 }
            return WithdrawV2Sandbox.cadRates[index % WithdrawV2Sandbox.cadRates.count]
        }
    }

    private enum Scenario {
        case usd
        case cad
        case manyCurrencies

        /// The review route's amount, its funds, and the funds a refresh lands for 3.5b and 3.5c.
        var review: (amountMicros: Int64, funds: WithdrawEntryFunds, up: WithdrawEntryFunds, down: WithdrawEntryFunds) {
            switch self {
            case .cad:
                return (300_000_000, funds(fx: 1.40), funds(fx: 1.39), funds(fx: 1.43))
            case .usd, .manyCurrencies:
                return (10_230_000, smallUsd(feeMicros: 500_000), smallUsd(feeMicros: 450_000), smallUsd(feeMicros: 730_000))
            }
        }

        /// $5.00 of Dollars plus $54.65 of Jeffy, with a flat fee of `feeMicros`.
        private func smallUsd(feeMicros: Int64) -> WithdrawEntryFunds {
            WithdrawEntryFunds(
                currency: .usd,
                rate: Rate(fx: 1, currency: .usd),
                dollarsQuarks: 5_000_000,
                sources: [Self.source(PublicKey.usdc.base58, worth: 54_650_000)],
                feeMicros: feeMicros,
                fee: TokenAmount(quarks: UInt64(feeMicros), mint: .usdf),
                names: [PublicKey.usdc.base58: "Jeffy"],
                imageURLs: Self.dollarsIcons
            )
        }

        /// The funds at `fx` CAD per USD. Only the CAD scenario uses the rate; balances and the
        /// fee are held in USD.
        func funds(fx: Decimal) -> WithdrawEntryFunds {
            switch self {
            case .usd:
                return WithdrawEntryFunds(
                    currency: .usd,
                    rate: Rate(fx: 1, currency: .usd),
                    dollarsQuarks: 200_000_000,
                    sources: [Self.source(PublicKey.usdc.base58, worth: 54_650_000)],
                    feeMicros: 500_000,
                    fee: TokenAmount(quarks: 500_000, mint: .usdf),
                    names: [PublicKey.usdc.base58: "Jeffy"],
                    imageURLs: Self.dollarsIcons
                )
            case .cad:
                let rate = Rate(fx: fx, currency: .cad)
                return WithdrawEntryFunds(
                    currency: .cad,
                    rate: rate,
                    dollarsQuarks: 200_000_000,
                    sources: [Self.source(PublicKey.usdc.base58, worth: 54_650_000)],
                    feeMicros: WithdrawEntryFunds.roundedHalfUpToUnit(WithdrawPricing.displayMicros(500_000, at: rate), minorDigits: 2),
                    fee: TokenAmount(quarks: 500_000, mint: .usdf),
                    names: [PublicKey.usdc.base58: "Jeffy"],
                    imageURLs: Self.dollarsIcons
                )
            case .manyCurrencies:
                var sources: [WithdrawSource] = []
                var names: [String: String] = [:]
                for index in 1...53 {
                    let id = String(format: "sandbox-%02d", index)
                    sources.append(Self.source(id, worth: 1_000_000 + UInt64(index) * 10_000))
                    names[id] = String(format: "Currency %02d", index)
                }
                return WithdrawEntryFunds(
                    currency: .usd,
                    rate: Rate(fx: 1, currency: .usd),
                    dollarsQuarks: 1_000_000,
                    sources: sources,
                    feeMicros: 500_000,
                    fee: TokenAmount(quarks: 500_000, mint: .usdf),
                    names: names,
                    imageURLs: Self.dollarsIcons
                )
            }
        }

        /// The Dollars icon the app shows, so a Breakdown row draws one beside the monograms of the
        /// currencies that have none.
        private static let dollarsIcons: [String: URL] = MintMetadata.usdf.imageURL.map { [WithdrawEntryFunds.dollarsID: $0] } ?? [:]

        /// A balance of `id` worth `usdQuarks`, on a pool of 50,000 tokens that charges 1%.
        private static func source(_ id: String, worth usdQuarks: UInt64) -> WithdrawSource {
            let supply = 50_000 * UInt64(DiscreteBondingCurve.quarksPerToken)
            let pool = WithdrawSource(id: id, tokenQuarks: supply, supplyQuarks: supply, sellFeeBps: 0)
            let held = pool.smallestSale(delivering: usdQuarks)?.tokenQuarks ?? 0
            return WithdrawSource(id: id, tokenQuarks: held, supplyQuarks: supply, sellFeeBps: 100)
        }
    }
}
#endif
