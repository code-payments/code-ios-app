//
//  WithdrawV2MoneyEntryTests.swift
//  FlipcashTests
//

import Foundation
import SwiftUI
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

    @Test("Only the opening page owns the cover, and logout clears it")
    func coverIsShared() async throws {
        let container = try await Self.account(dollars: 25_000_000)
        let money = WithdrawPresentation(container)
        let dollars = WithdrawPresentation(container)
        try #require(dollars.open())
        #expect(money.action == .disabled)
        #expect(!money.open())
        money.close()
        #expect(dollars.isPresented)
        dollars.isPresented = false
        #expect(money.open())
        container.session.prepareForLogout()
        #expect(!money.isPresented)
        #expect(!dollars.open())
    }

    @Test("The restored page behind the fee tray has the same Close control as v2 while loading")
    func restoredFeeTrayHasExit() async throws {
        let container = try await Self.account(dollars: 100_000)
        let host = restoredWithdrawal(.usdf, in: container)
        defer { host.close() }
        try await WithdrawRig.until { host.element("Not Now") != nil }
        #expect(host.element("Close") != nil)
        _ = host.element("Not Now")?.accessibilityActivate()
        try await WithdrawRig.until { container.appRouter[.balance].isEmpty }
    }

    @Test("Restoring either Dollar mint opens the v2 cover on its stored balance", arguments: [PublicKey.usdf, .usdc])
    func restoredDollars(mint: PublicKey) async throws {
        let container = try await Self.account(dollars: 25_000_000)
        let host = restoredWithdrawal(mint, in: container)
        defer { host.close() }
        try await WithdrawRig.until {
            host.window.rootViewController?.presentedViewController?.isBeingPresented == false
        }
        try await WithdrawRig.until { host.element("Enter up to $25.00") != nil }
        let close = try #require(host.element("Close"))
        _ = close.accessibilityActivate()
        try await WithdrawRig.until { container.appRouter[.balance].isEmpty }
        try await WithdrawRig.until { host.element("Opener") != nil }
    }

    @Test("A refused restored withdrawal removes its push and leaves the opener visible")
    func refusedRestore() async throws {
        let container = try await Self.account(dollars: 0)
        let host = restoredWithdrawal(.usdf, in: container)
        defer { host.close() }
        try await WithdrawRig.until { container.appRouter[.balance].isEmpty }
        try await WithdrawRig.until { host.element("Opener") != nil }
        #expect(host.window.rootViewController?.presentedViewController == nil)
    }

    private func restoredWithdrawal(_ mint: PublicKey, in container: SessionContainer) -> HostedWindow {
        @Bindable var router = container.appRouter
        router.activeTabStack = .balance
        router.setPath([.withdrawCurrency(mint)], on: .balance)
        return HostedWindow(
            NavigationStack(path: $router[.balance]) {
                Text("Opener").appRouterDestinations()
            }
            .injectingEnvironment(from: container)
            .injectingEnvironment(from: Container.mock)
        )
    }

    @Test("The minimum covers the exact fee plus one unit in the display currency", arguments: [
        (CurrencyCode.cad, 1.36, 680_000, "0.68", "0.69"),
        (.jpy, 158.6, 79_000_000, "80", "81"),
        (.jpy, 159.4, 80_000_000, "80", "81"),
        (.jpy, 157, 79_000_000, "79", "80"),
    ] as [(CurrencyCode, Double, Int64, String, String)])
    func minimum(currency: CurrencyCode, fx: Double, fee: Int64, below: String, first: String) async throws {
        let container = try await Self.account(dollars: 25_000_000)
        container.session.userFlags = UserFlags.fixture(withdrawalFeeAmount: TokenAmount(quarks: 500_000, mint: .usdf))
        let rates = container.ratesController
        rates.configureTestRates(balanceCurrency: currency, rates: [Rate(exchangeRate: fx, currency: currency)])
        await rates.awaitPendingRateWrites()
        let funds = try #require(WithdrawEntryFunds.current(session: container.session, ratesController: rates))
        #expect(funds.feeMicros == fee)
        let model = WithdrawAmountEntryModel(funds: funds) { _ in }
        model.enteredAmount = below
        #expect(model.plan?.status == .belowMinimum)
        model.enteredAmount = first
        #expect(model.plan?.status == .ok)
    }

    @Test("Money and Dollars use the same below-fee tray and leave the opener intact")
    func belowFeeFromBothPages() async throws {
        let container = try await Self.account(dollars: 100_000)
        let router = container.appRouter
        router.activeTabStack = .balance
        for path: [AppRouter.Destination] in [[], [.currencyInfo(.usdf)]] {
            router.setPath(path, on: .balance)
            let opener = router[.balance]
            let entry = WithdrawPresentation(container)
            #expect(entry.open())
            #expect(entry.belowFeeTray == WithdrawAmountEntryModel.belowFeeTray(feeText: "$0.25"))
            #expect(!entry.isPresented)
            entry.belowFeeTray = nil
            #expect(router[.balance] == opener)
        }
    }

    @Test("Done dismisses to the page that opened v2")
    func returnsToOpener() async throws {
        let container = try await Self.account(dollars: 25_000_000)
        let router = container.appRouter
        router.activeTabStack = .balance
        for path: [AppRouter.Destination] in [[], [.currencyInfo(.usdf)]] {
            router.setPath(path, on: .balance)
            let opener = router[.balance]
            let entry = WithdrawPresentation(container)
            #expect(entry.open())
            #expect(entry.isPresented)
            let opening = WithdrawV2OpeningModel(
                session: container.session,
                ratesController: container.ratesController,
                checker: { _ in .valid },
                coordinator: container.session.withdrawal,
                onExit: entry.close
            )
            await opening.open()
            let flow = try #require(opening.flow)
            flow.submission.done()
            #expect(!entry.isPresented)
            #expect(router[.balance] == opener)
        }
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
