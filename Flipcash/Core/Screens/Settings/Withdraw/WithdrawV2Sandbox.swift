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
struct WithdrawV2Sandbox: View {

    static var isRequested: Bool { arguments.contains("--withdraw-v2-sandbox") }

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
        if Self.arguments.contains("--withdraw-v2-sandbox-cad") {
            scenario = .cad
        } else if Self.arguments.contains("--withdraw-v2-sandbox-54") {
            scenario = .manyCurrencies
        } else {
            scenario = .usd
        }
    }

    var body: some View {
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
