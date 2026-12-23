//
//  WithdrawV2Sandbox.swift
//  Flipcash
//

#if DEBUG
import SwiftUI
import FlipcashCore
import FlipcashStore

/// Withdraw v2 amount and address entry with fixed funds and a stubbed address check, standing in
/// for the whole app when launched with `--withdraw-v2-sandbox`. Money doesn't reach this flow
/// yet, so this is the only way to see it on a device. Review does nothing. DEBUG-only.
struct WithdrawV2Sandbox: View {

    static var isRequested: Bool { ProcessInfo.processInfo.arguments.contains("--withdraw-v2-sandbox") }

    @State private var session: Session
    @State private var ratesController: RatesController

    /// $200.00 of Dollars plus $54.65 in another currency at the 1% default sell fee, so the
    /// ceiling reads "Enter up to $254.10". The fee is $0.50.
    private let funds = WithdrawEntryFunds(
        currency: .usd,
        rate: Rate(fx: 1, currency: .usd),
        balances: [
            CollectionFundingBalance(id: WithdrawEntryFunds.dollarsID, fiatMicros: 200_000_000, sellFeeBps: 0),
            CollectionFundingBalance(id: PublicKey.usdc.base58, fiatMicros: 54_650_000, sellFeeBps: 100),
        ],
        feeMicros: 500_000
    )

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
    }

    var body: some View {
        WithdrawV2EntryFlow(
            funds: funds,
            checker: { _ in
                try await Task.sleep(for: .milliseconds(800))
                return .valid
            },
            onReview: { _, _ in }
        )
        .environment(session)
        .environment(ratesController)
    }
}
#endif
