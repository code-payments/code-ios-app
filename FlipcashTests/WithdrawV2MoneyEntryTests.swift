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

    private static func account(
        dollars: UInt64
    ) async throws -> SessionContainer {
        let container = try SessionContainer.makeTest(holdings: [.init(mint: .usdf, quarks: dollars)])
        container.ratesController.configureTestRates(balanceCurrency: CurrencyCode.usd, rates: [Rate.oneToOne])
        await container.ratesController.awaitPendingRateWrites()
        container.session.userFlags = UserFlags.fixture(withdrawalFeeAmount: TokenAmount(quarks: feeQuarks, mint: .usdf))
        return container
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
}
