//
//  WithdrawV2MoneyEntryTests.swift
//  FlipcashTests
//

import Foundation
import Testing
import FlipcashCore
import FlipcashStore
@testable import Flipcash

/// What Money's Withdraw does for the balance a withdrawal may spend.
@MainActor
@Suite("Withdraw v2 from Money")
struct WithdrawV2MoneyEntryTests {

    private static let feeQuarks: UInt64 = 250_000
    private static let token = PublicKey.generate()!

    /// A signed-in account holding `dollars` USDF quarks, or no Dollars row when nil.
    private static func account(
        dollars: UInt64?,
        tokenQuarks: UInt64 = 0,
        knowsFee: Bool = true
    ) async throws -> SessionContainer {
        var holdings: [SessionContainer.Holding] = []
        if let dollars {
            holdings.append(SessionContainer.Holding(mint: .usdf, quarks: dollars))
        }
        if tokenQuarks > 0 {
            let supplyFromBonding: UInt64 = 1_000_000 * 10_000_000_000
            holdings.append(SessionContainer.Holding(
                mint: .makeLaunchpad(address: token, supplyFromBonding: supplyFromBonding),
                quarks: tokenQuarks
            ))
        }
        let container = try SessionContainer.makeTest(holdings: holdings)
        container.ratesController.configureTestRates(balanceCurrency: CurrencyCode.usd, rates: [Rate.oneToOne])
        await container.ratesController.awaitPendingRateWrites()
        if knowsFee {
            container.session.userFlags = UserFlags.fixture(withdrawalFeeAmount: TokenAmount(quarks: feeQuarks, mint: .usdf))
        }
        return container
    }

    private static func money(_ container: SessionContainer, _ conversions: WithdrawConversions = .paused) -> MoneyWithdraw {
        MoneyWithdraw(session: container.session, ratesController: container.ratesController, conversions: conversions)
    }

    @Test("1.1a, 1.1b and 1.2 follow the Dollars a withdrawal may spend", arguments: [
        (nil, MoneyWithdraw.disabled),
        (0, .disabled),
        (100_000, .belowFee(feeText: "$0.25")),
        (250_000, .belowFee(feeText: "$0.25")),
        (260_000, .amount),
        (25_000_000, .amount),
    ] as [(UInt64?, MoneyWithdraw)])
    func dollars(quarks: UInt64?, expected: MoneyWithdraw) async throws {
        #expect(Self.money(try await Self.account(dollars: quarks)) == expected)
    }

    @Test("Other currencies count only while conversions are available", arguments: [
        (nil, MoneyWithdraw.disabled),
        (100_000, .belowFee(feeText: "$0.25")),
    ] as [(UInt64?, MoneyWithdraw)])
    func tokens_countOnlyWhenConvertible(dollars: UInt64?, paused: MoneyWithdraw) async throws {
        let container = try await Self.account(dollars: dollars, tokenQuarks: 10_000 * 10_000_000_000)

        #expect(container.session.withdrawConversions == .available)
        #expect(Self.money(container, container.session.withdrawConversions) == .amount)
        #expect(Self.money(container, .paused) == paused)
    }

    @Test("Before the fee is known the flow opens to load it, unless nothing is spendable")
    func unknownFee() async throws {
        #expect(Self.money(try await Self.account(dollars: 25_000_000, knowsFee: false)) == .amount)
        #expect(Self.money(try await Self.account(dollars: 0, knowsFee: false)) == .disabled)

        let tokensOnly = try await Self.account(dollars: nil, tokenQuarks: 10_000 * 10_000_000_000, knowsFee: false)
        #expect(Self.money(tokensOnly) == .disabled)
        #expect(Self.money(tokensOnly, .available) == .amount)
    }

    @Test("1.1b names the flat fee and offers Add Money or Not Now")
    func belowFeeCopy() {
        let tray = WithdrawAmountEntryModel.belowFeeTray(feeText: "$0.25")

        #expect(tray.title == "Balance Below Withdrawal Fee")
        #expect(tray.message == "You need more than $0.25 to withdraw to a Solana wallet. Add money to continue.")
        #expect(tray.primary == "Add Money")
        #expect(tray.secondary == "Not Now")
    }
}
