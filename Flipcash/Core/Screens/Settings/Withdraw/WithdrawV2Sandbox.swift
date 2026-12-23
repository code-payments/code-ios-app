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
/// `--withdraw-v2-sandbox`. Money doesn't reach this flow yet, so this is the only way to see it
/// on a device. Every swipe is refused, so nothing is ever submitted. DEBUG-only.
///
/// - `--withdraw-v2-sandbox`: USD. $200.00 of Dollars plus $54.65 in another currency at the 1%
///   default sell fee, so the ceiling reads "Enter up to $254.10". The fee is $0.50.
/// - `--withdraw-v2-sandbox-cad`: the same balances shown in CAD. Each refresh moves the rate
///   through 1.39, 1.40 and 1.43, so a mixed review of CA$300 lands up (3.5b), down 0.7% (3.5b),
///   then down 2.1% (3.5c), and round again.
/// - `--withdraw-v2-sandbox-54`: USD. $1.00 of Dollars plus 53 other currencies, so an amount
///   near the ceiling uses 54 currencies.
/// - `--withdraw-v2-sandbox-review=<state>`, with or without `-cad`: opens a mixed review straight
///   at `ready` (3.4), `updating` (3.5), `updated` (3.5b, pill held), `dropped` (3.5c) or
///   `breakdown` (3.7). USD reviews $10.23 over $5.00 of Dollars, so 3.5c reads the copy's
///   "$9.73 to $9.50"; CAD reviews CA$300.00 at 1.40, moving to 1.39 (3.5b) or 1.43 (3.5c).
struct WithdrawV2Sandbox: View {

    /// Any `--withdraw-v2-sandbox…` argument opens the sandbox.
    static var isRequested: Bool { arguments.contains { $0.hasPrefix("--withdraw-v2-sandbox") } }

    private static var arguments: [String] { ProcessInfo.processInfo.arguments }

    /// How often the sandbox refreshes a mixed review's quote.
    private static let refreshInterval: Duration = .seconds(5)

    /// The rates a CAD sandbox moves through, one per refresh.
    private static let cadRates: [Decimal] = [1.39, 1.40, 1.43]

    @State private var session: Session
    @State private var ratesController: RatesController
    @State private var script = QuoteScript()

    private let scenario: Scenario

    /// Takes the app's container: `Container.mock` configures Firebase a second time and aborts.
    /// The session holds a throwaway key and an in-memory database, so it can move no funds.
    init(container: Container) {
        let database = try! Database(inMemory: .current)
        let ratesController = RatesController(container: container, database: database, sharedDefaults: nil)
        let historyController = HistoryController(container: container, database: database, owner: .mock)
        _ratesController = State(initialValue: ratesController)
        _session = State(initialValue: Session(
            container: container,
            historyController: historyController,
            ratesController: ratesController,
            database: database,
            keyAccount: .mock,
            owner: .mock,
            userID: UUID()
        ))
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

    var body: some View {
        if let state = Self.reviewState {
            ReviewRoute(scenario: scenario, state: state)
                .environment(session)
                .environment(ratesController)
        } else {
            entryFlow
        }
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
        .environment(session)
        .environment(ratesController)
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
                WithdrawV2ReviewScreen(model: model, refresh: nil) {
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
                balances: [
                    CollectionFundingBalance(id: WithdrawEntryFunds.dollarsID, fiatMicros: 5_000_000, sellFeeBps: 0),
                    CollectionFundingBalance(id: PublicKey.usdc.base58, fiatMicros: 54_650_000, sellFeeBps: 100),
                ],
                feeMicros: feeMicros,
                fee: TokenAmount(quarks: UInt64(feeMicros), mint: .usdf),
                names: [PublicKey.usdc.base58: "Jeffy"]
            )
        }

        /// The funds at `fx` CAD per USD. Only the CAD scenario uses the rate; balances and the
        /// fee are held in USD and restated at it, as the session restates them.
        func funds(fx: Decimal) -> WithdrawEntryFunds {
            switch self {
            case .usd:
                return WithdrawEntryFunds(
                    currency: .usd,
                    rate: Rate(fx: 1, currency: .usd),
                    balances: [
                        CollectionFundingBalance(id: WithdrawEntryFunds.dollarsID, fiatMicros: 200_000_000, sellFeeBps: 0),
                        CollectionFundingBalance(id: PublicKey.usdc.base58, fiatMicros: 54_650_000, sellFeeBps: 100),
                    ],
                    feeMicros: 500_000,
                    fee: TokenAmount(quarks: 500_000, mint: .usdf),
                    names: [PublicKey.usdc.base58: "Jeffy"]
                )
            case .cad:
                return WithdrawEntryFunds(
                    currency: .cad,
                    rate: Rate(fx: fx, currency: .cad),
                    balances: [
                        CollectionFundingBalance(id: WithdrawEntryFunds.dollarsID, fiatMicros: Self.restate(200_000_000, fx: fx), sellFeeBps: 0),
                        CollectionFundingBalance(id: PublicKey.usdc.base58, fiatMicros: Self.restate(54_650_000, fx: fx), sellFeeBps: 100),
                    ],
                    feeMicros: WithdrawEntryFunds.roundedHalfUpToUnit(Self.restate(500_000, fx: fx), minorDigits: 2),
                    fee: TokenAmount(quarks: 500_000, mint: .usdf),
                    names: [PublicKey.usdc.base58: "Jeffy"]
                )
            case .manyCurrencies:
                var balances = [CollectionFundingBalance(id: WithdrawEntryFunds.dollarsID, fiatMicros: 1_000_000, sellFeeBps: 0)]
                var names: [String: String] = [:]
                for index in 1...53 {
                    let id = String(format: "sandbox-%02d", index)
                    balances.append(CollectionFundingBalance(id: id, fiatMicros: 1_000_000 + Int64(index) * 10_000, sellFeeBps: 100))
                    names[id] = String(format: "Currency %02d", index)
                }
                return WithdrawEntryFunds(
                    currency: .usd,
                    rate: Rate(fx: 1, currency: .usd),
                    balances: balances,
                    feeMicros: 500_000,
                    fee: TokenAmount(quarks: 500_000, mint: .usdf),
                    names: names
                )
            }
        }

        /// `usdMicros` times `fx`, floored to the micro.
        private static func restate(_ usdMicros: Int64, fx: Decimal) -> Int64 {
            var value = Decimal(usdMicros) * fx
            var floored = Decimal()
            NSDecimalRound(&floored, &value, 0, .down)
            return NSDecimalNumber(decimal: floored).int64Value
        }
    }
}
#endif
