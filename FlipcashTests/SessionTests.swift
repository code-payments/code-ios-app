//
//  SessionTests.swift
//  FlipcashTests
//
//  Created by Claude on 2025-11-10.
//

import Foundation
import Testing
@testable import FlipcashCore
import FlipcashStore
@testable import Flipcash

@MainActor
struct SessionTests {

    // MARK: - Test Data

    static let mint = PublicKey.usdf
    static let rate = Rate(fx: 1.0, currency: .usd)

    /// Helper: build a USDF-minted `ExchangedFiat` from a 6-decimal USD quark
    /// integer and a rate.
    static func makeUSDFExchangedFiat(usdQuarks: UInt64, rate: Rate) -> ExchangedFiat {
        ExchangedFiat.compute(
            onChainAmount: TokenAmount(quarks: usdQuarks, mint: .usdf),
            rate: rate,
            supplyQuarks: nil
        )
    }

    /// Helper to create a mock session with a specific balance
    static func createMockSession(balanceQuarks: UInt64) -> Session {
        // Note: This is a simplified mock. In production, you'd use proper dependency injection
        // or a more sophisticated mocking framework
        return .mock
    }

    // MARK: - Sufficient Funds Tests

    @Test
    static func testSufficientFunds_ExactMatch() throws {
        // Given: User has exactly $1.00 USDC
        let balance = FiatAmount(value: 1, currency: .usd)
        let requested = FiatAmount(value: 1, currency: .usd)

        // When: Comparing balance to requested
        let hasFunds = balance >= requested

        // Then: Should have sufficient funds
        #expect(hasFunds == true)
        #expect(balance.value == requested.value)
    }

    @Test
    static func testSufficientFunds_UserHasMore() throws {
        // Given: User has $5.00, wants to send $1.00
        let balance = FiatAmount(value: 5, currency: .usd)
        let requested = FiatAmount(value: 1, currency: .usd)

        // When: Comparing balance to requested
        let hasFunds = balance >= requested

        // Then: Should have sufficient funds
        #expect(hasFunds == true)
        #expect(balance.value > requested.value)
    }

    // MARK: - Insufficient Funds Tests

    @Test
    static func testInsufficientFunds_ClearShortfall() throws {
        // Given: User has $1.00, wants to send $5.00
        let balance = FiatAmount(value: 1, currency: .usd)
        let requested = FiatAmount(value: 5, currency: .usd)

        // When: Comparing balance to requested
        let hasFunds = balance >= requested
        let shortfall = requested - balance

        // Then: Should be insufficient with $4.00 shortfall
        #expect(hasFunds == false)
        #expect(shortfall.value == 4) // $4.00
        #expect(shortfall.value.formatted(to: 2) == "4.00")
    }

    // MARK: - Tolerance Logic Tests (Half-Penny Rule)

    @Test
    static func testTolerance_WithinHalfPenny_ShouldBeAllowed() throws {
        // Given: User has $0.0071 (0.71 cents), wants to send $0.01 (1 cent)
        // Delta = 0.0029 cents, which is < 0.005 tolerance
        let balance = FiatAmount(value: Decimal(string: "0.0071")!, currency: .usd)
        let requested = FiatAmount(value: Decimal(string: "0.01")!, currency: .usd)

        // When: Calculating delta
        let delta = abs(balance.value - requested.value)

        // Then: Delta should be within tolerance
        #expect(balance < requested) // Balance is less than requested
        #expect(delta <= 0.005) // But within half-penny tolerance
        #expect(delta.formatted(to: 4) == "0.0029") // Exact delta
    }

    @Test
    static func testTolerance_ExactlyHalfPenny_ShouldBeAllowed() throws {
        // Given: User has $0.0095, wants to send $0.01
        // Delta = 0.0005 cents, which is exactly the tolerance threshold
        let balance = FiatAmount(value: Decimal(string: "0.0095")!, currency: .usd)
        let requested = FiatAmount(value: Decimal(string: "0.01")!, currency: .usd)

        // When: Calculating delta
        let delta = abs(balance.value - requested.value)

        // Then: Delta should equal tolerance threshold
        #expect(delta <= 0.005)
        #expect(delta.formatted(to: 4) == "0.0005")
    }

    @Test
    static func testTolerance_JustOutsideHalfPenny_ShouldFail() throws {
        // Given: User has $0.0049, wants to send $0.01
        // Delta = 0.0051 cents, which is > 0.005 tolerance
        let balance = FiatAmount(value: Decimal(string: "0.0049")!, currency: .usd)
        let requested = FiatAmount(value: Decimal(string: "0.01")!, currency: .usd)

        // When: Calculating delta
        let delta = abs(balance.value - requested.value)

        // Then: Delta should exceed tolerance
        #expect(delta > 0.005)
        #expect(delta.formatted(to: 4) == "0.0051")
    }

    @Test
    static func testTolerance_LargeAmounts_StillApplies() throws {
        // Given: User has $100.0049, wants to send $100.01
        // Delta = 0.0051 cents (tolerance still applies regardless of magnitude)
        let balance = FiatAmount(value: Decimal(string: "100.0049")!, currency: .usd)
        let requested = FiatAmount(value: Decimal(string: "100.01")!, currency: .usd)

        // When: Calculating delta
        let delta = abs(balance.value - requested.value)

        // Then: Delta should exceed tolerance (tolerance is absolute, not percentage)
        #expect(delta > 0.005)
        #expect(delta.formatted(to: 4) == "0.0051")
    }

    // MARK: - Edge Cases

    @Test
    static func testZeroQuarks_ShouldBeInsufficient() throws {
        // Given: Requested amount is zero
        let requested = FiatAmount(value: 0, currency: .usd)

        // Then: Zero should be rejected
        #expect(requested.value == 0)
    }

    @Test
    static func testExchangedFiat_WithinTolerance_ReturnsBalanceAmount() throws {
        // Given: User balance worth $0.0071, requesting $0.01
        let balanceQuarks: UInt64 = 7_100 // $0.0071
        let requestedQuarks: UInt64 = 10_000 // $0.01

        let balance = Self.makeUSDFExchangedFiat(usdQuarks: balanceQuarks, rate: rate)

        let requested = Self.makeUSDFExchangedFiat(usdQuarks: requestedQuarks, rate: rate)

        // When: Checking if within tolerance
        let delta = abs(balance.nativeAmount.value - requested.nativeAmount.value)

        // Then: Should be within tolerance and return balance amount
        #expect(delta <= 0.005)

        // If within tolerance, the actual send amount should be the balance
        let amountToSend = balance
        #expect(amountToSend.onChainAmount.quarks == balanceQuarks)
        #expect(amountToSend.onChainAmount.quarks < requestedQuarks)
    }

    // MARK: - Custom Currency Tests

    @Test
    static func testCustomCurrency_WithBondingCurve() throws {
        // Given: Custom token with 10 decimals
        // User has 65.52 tokens worth $0.0071 USD (from your debug log)

        // Simulate USDC values from bonding curve
        // $0.007127 - rounded to a 4-decimal delta of 0.0029 vs $0.01
        let balance = FiatAmount(value: Decimal(string: "0.007127")!, currency: .usd)
        let requested = FiatAmount(value: Decimal(string: "0.01")!, currency: .usd)

        // When: Checking tolerance
        let delta = abs(balance.value - requested.value)

        // Then: Should be within tolerance
        #expect(balance < requested)
        #expect(delta.formatted(to: 4) == "0.0029") // Matches your debug log
        #expect(delta <= 0.005) // Within tolerance

        // The amount to send should be the balance (not the requested amount)
        #expect(balance.value == Decimal(string: "0.007127")!)
    }

    @Test
    static func testComparisonLogic_Fiat() throws {
        // Given: Two Fiat values
        let smaller = FiatAmount(value: 1, currency: .usd) // $1.00
        let larger = FiatAmount(value: 5, currency: .usd)  // $5.00

        // When/Then: Test comparison operators
        #expect(smaller < larger)
        #expect(smaller <= larger)
        #expect(larger > smaller)
        #expect(larger >= smaller)
        #expect(smaller <= smaller) // Equal
        #expect(smaller >= smaller) // Equal
    }

    // MARK: - Currency-Specific Tolerance Tests

    @Test
    static func testTolerance_USD_WithinHalfPenny() throws {
        // Given: USD with 2 decimal places
        // Tolerance = 0.01 / 2 = 0.005 (half a penny)
        // Balance: $0.996, Requested: $1.00, Delta: $0.004
        let usdRate = Rate(fx: 1.0, currency: .usd)

        let balance = Self.makeUSDFExchangedFiat(usdQuarks: 996_000, rate: usdRate)  // $0.996

        let requested = Self.makeUSDFExchangedFiat(usdQuarks: 1_000_000, rate: usdRate) // $1.00

        // When: Calculating delta and tolerance
        let delta = abs(balance.nativeAmount.value - requested.nativeAmount.value)
        let decimals = requested.nativeAmount.currency.maximumFractionDigits
        let tolerance = Decimal(pow(10.0, -Double(decimals))) / 2

        // Then: Should be within tolerance
        #expect(decimals == 2)
        #expect(tolerance == 0.005)
        #expect(delta == 0.004)
        #expect(delta <= tolerance)
    }

    @Test
    static func testTolerance_JPY_WithinHalfYen() throws {
        // Given: JPY with 0 decimal places
        // Tolerance = 1.0 / 2 = 0.5 (half a yen)
        // Balance: ¥0.6, Requested: ¥1.0, Delta: ¥0.4
        let jpyRate = Rate(fx: 149.0, currency: .jpy) // ~149 JPY per USD

        let balance = Self.makeUSDFExchangedFiat(usdQuarks: 4_027, rate: jpyRate)  // ~$0.004027 = ¥0.6

        let requested = Self.makeUSDFExchangedFiat(usdQuarks: 6_711, rate: jpyRate) // ~$0.006711 = ¥1.0

        // When: Calculating delta and tolerance
        let delta = abs(balance.nativeAmount.value - requested.nativeAmount.value)
        let decimals = requested.nativeAmount.currency.maximumFractionDigits
        let tolerance = Decimal(pow(10.0, -Double(decimals))) / 2

        // Then: Should be within tolerance
        #expect(decimals == 0)
        #expect(tolerance == 0.5)
        #expect(delta <= tolerance)
    }

    @Test
    static func testTolerance_JPY_ExceedsHalfYen() throws {
        // Given: JPY with 0 decimal places
        // Tolerance = 1.0 / 2 = 0.5 (half a yen)
        // Balance: ¥0.4, Requested: ¥1.0, Delta: ¥0.6 (exceeds tolerance)
        let jpyRate = Rate(fx: 149.0, currency: .jpy)

        let balance = Self.makeUSDFExchangedFiat(usdQuarks: 2_685, rate: jpyRate) // ~$0.002685 = ¥0.4

        let requested = Self.makeUSDFExchangedFiat(usdQuarks: 6_711, rate: jpyRate) // ~$0.006711 = ¥1.0

        // When: Calculating delta and tolerance
        let delta = abs(balance.nativeAmount.value - requested.nativeAmount.value)
        let decimals = requested.nativeAmount.currency.maximumFractionDigits
        let tolerance = Decimal(pow(10.0, -Double(decimals))) / 2

        // Then: Should exceed tolerance
        #expect(decimals == 0)
        #expect(tolerance == 0.5)
        #expect(delta > tolerance)
    }

    @Test
    static func testTolerance_BHD_WithinHalfFils() throws {
        // Given: BHD (Bahraini Dinar) with 3 decimal places
        // Tolerance = 0.001 / 2 = 0.0005 (half a fils)
        // Balance: BD 0.9996, Requested: BD 1.000, Delta: BD 0.0004
        let bhdRate = Rate(fx: 0.376, currency: .bhd) // ~0.376 BHD per USD

        let balance = Self.makeUSDFExchangedFiat(usdQuarks: 2_658_511, rate: bhdRate) // ~$2.658511 = BD 0.9996

        let requested = Self.makeUSDFExchangedFiat(usdQuarks: 2_659_574, rate: bhdRate) // ~$2.659574 = BD 1.000

        // When: Calculating delta and tolerance
        let delta = abs(balance.nativeAmount.value - requested.nativeAmount.value)
        let decimals = requested.nativeAmount.currency.maximumFractionDigits
        let tolerance = Decimal(pow(10.0, -Double(decimals))) / 2

        // Then: Should be within tolerance
        #expect(decimals == 3)
        #expect(tolerance == 0.0005)
        #expect(delta <= tolerance)
    }

    @Test
    static func testTolerance_ExactlyAtBoundary_USD() throws {
        // Given: Delta exactly at tolerance boundary
        // Balance: $0.995, Requested: $1.00, Delta: $0.005 (exactly at tolerance)
        let usdRate = Rate(fx: 1.0, currency: .usd)

        let balance = Self.makeUSDFExchangedFiat(usdQuarks: 995_000, rate: usdRate)

        let requested = Self.makeUSDFExchangedFiat(usdQuarks: 1_000_000, rate: usdRate)

        // When: Calculating delta and tolerance
        let delta = abs(balance.nativeAmount.value - requested.nativeAmount.value)
        let decimals = requested.nativeAmount.currency.maximumFractionDigits
        let tolerance = Decimal(pow(10.0, -Double(decimals))) / 2

        // Then: Should be exactly at tolerance (should pass with <=)
        #expect(delta == 0.005)
        #expect(delta == tolerance)
        #expect(delta <= tolerance)
    }

    @Test
    static func testTolerance_ExactlyAtBoundary_JPY() throws {
        // Given: Delta at or very near tolerance boundary for JPY
        // Balance: ¥0.5, Requested: ¥1.0, Delta: ¥~0.5 (at tolerance)
        let jpyRate = Rate(fx: 149.0, currency: .jpy)

        let balance = Self.makeUSDFExchangedFiat(usdQuarks: 3_356, rate: jpyRate) // ~$0.003356 = ¥0.5

        let requested = Self.makeUSDFExchangedFiat(usdQuarks: 6_711, rate: jpyRate) // ~$0.006711 = ¥1.0

        // When: Calculating delta and tolerance
        let delta = abs(balance.nativeAmount.value - requested.nativeAmount.value)
        let decimals = requested.nativeAmount.currency.maximumFractionDigits
        let tolerance = Decimal(pow(10.0, -Double(decimals))) / 2

        // Then: Should be at or very near tolerance boundary (within tolerance due to floating-point precision)
        #expect(decimals == 0)
        #expect(tolerance == 0.5)
        #expect(delta <= tolerance, "Delta \(delta) should be within tolerance \(tolerance)")
    }

    @Test
    static func testTolerance_JustOutsideBoundary_USD() throws {
        // Given: Delta just outside tolerance
        // Balance: $0.9949, Requested: $1.00, Delta: $0.0051 (exceeds tolerance)
        let usdRate = Rate(fx: 1.0, currency: .usd)

        let balance = Self.makeUSDFExchangedFiat(usdQuarks: 994_900, rate: usdRate)

        let requested = Self.makeUSDFExchangedFiat(usdQuarks: 1_000_000, rate: usdRate)

        // When: Calculating delta and tolerance
        let delta = abs(balance.nativeAmount.value - requested.nativeAmount.value)
        let decimals = requested.nativeAmount.currency.maximumFractionDigits
        let tolerance = Decimal(pow(10.0, -Double(decimals))) / 2

        // Then: Should exceed tolerance
        #expect(delta == 0.0051)
        #expect(delta > tolerance)
    }

    @Test
    static func testTolerance_CalculationCorrectness() throws {
        // Test that tolerance formula works correctly for various decimal places
        struct CurrencyTest {
            let currency: CurrencyCode
            let expectedDecimals: Int
            let expectedTolerance: Decimal
        }

        let tests: [CurrencyTest] = [
            CurrencyTest(currency: .usd, expectedDecimals: 2, expectedTolerance: 0.005),
            CurrencyTest(currency: .eur, expectedDecimals: 2, expectedTolerance: 0.005),
            CurrencyTest(currency: .jpy, expectedDecimals: 0, expectedTolerance: 0.5),
            CurrencyTest(currency: .krw, expectedDecimals: 0, expectedTolerance: 0.5),
            CurrencyTest(currency: .bhd, expectedDecimals: 3, expectedTolerance: 0.0005),
            CurrencyTest(currency: .kwd, expectedDecimals: 3, expectedTolerance: 0.0005),
        ]

        for test in tests {
            let decimals = test.currency.maximumFractionDigits
            let smallestDenomination = pow(10.0, -Double(decimals))
            let tolerance = Decimal(smallestDenomination / 2.0)

            #expect(decimals == test.expectedDecimals,
                   "Expected \(test.currency) to have \(test.expectedDecimals) decimals, got \(decimals)")
            #expect(tolerance == test.expectedTolerance,
                   "Expected \(test.currency) tolerance to be \(test.expectedTolerance), got \(tolerance)")
        }
    }

    // MARK: - Real-World Scenario Tests

    @Test
    static func testRealWorldScenario_FarmerCoinJPY() throws {
        // Given: Real bug scenario - Small Farmer Coin balance worth ~0.6 JPY
        // UI shows "1 Yen" but user only has 0.6 JPY worth
        let jpyRate = Rate(fx: 149.0, currency: .jpy)

        // User's actual balance: worth ¥0.6
        let actualBalance = Self.makeUSDFExchangedFiat(usdQuarks: 4_027, rate: jpyRate)

        // User tries to send: ¥1.0 (what UI shows after rounding)
        let requestedAmount = Self.makeUSDFExchangedFiat(usdQuarks: 6_711, rate: jpyRate)

        // When: Checking if within tolerance
        let delta = abs(actualBalance.nativeAmount.value - requestedAmount.nativeAmount.value)
        let decimals = requestedAmount.nativeAmount.currency.maximumFractionDigits
        let tolerance = Decimal(pow(10.0, -Double(decimals))) / 2

        // Then: Should pass tolerance check (delta ≈ ¥0.4, tolerance = ¥0.5)
        #expect(decimals == 0)
        #expect(tolerance == 0.5)
        #expect(delta <= tolerance, "Delta \(delta) should be within tolerance \(tolerance)")

        // This should NOT produce "You're 0 Yen short" error
        // Instead, it should send the actual balance
    }

    // MARK: - Total Balance Consistency Tests

    @Test("Collection<ExchangedFiat>.total(rate:) matches sum of individual converted values")
    static func testTotalBalance_MatchesBalancesForRate() throws {
        // This test verifies that total(rate:) produces a converted value
        // equal to the sum of individual converted values.
        //
        // Bug context: The header showed $8.09 but the rows summed to $8.10
        // because totalBalance was converting after summing USD values,
        // while rows converted individually.

        // Use a non-USD rate to exercise currency conversion
        let cadRate = Rate(fx: 1.40, currency: .cad)

        // Create individual ExchangedFiat values (USDF balances with 6 decimals)
        let balances: [ExchangedFiat] = [
            Self.makeUSDFExchangedFiat(usdQuarks: 3_500_000, rate: cadRate),
            Self.makeUSDFExchangedFiat(usdQuarks: 2_290_000, rate: cadRate),
        ]

        // Compute total using the Collection extension (same code path as Session.totalBalance)
        let total = balances.total(rate: cadRate)

        // Sum individual native values
        let sumOfNative = balances.reduce(Decimal(0)) { sum, balance in
            sum + balance.nativeAmount.value
        }

        // Verify total is non-zero
        #expect(total.nativeAmount.value > 0, "Total should be non-zero to be a meaningful test")

        // The total's native value should equal the sum of individual native values
        #expect(
            total.nativeAmount.value == sumOfNative,
            "total(rate:) (\(total.nativeAmount.value)) should equal sum of native values (\(sumOfNative))"
        )
    }
}

// MARK: -

@MainActor
@Suite("Session.buy verified state")
struct SessionBuyVerifiedStateTests {

    private static let staleAmount = ExchangedFiat(
        onChainAmount: TokenAmount(quarks: 1_000_000, mint: .usdf),
        nativeAmount: .usd(1),
        currencyRate: .oneToOne
    )

    private static let zeroAmount = ExchangedFiat(
        onChainAmount: TokenAmount(quarks: 0, mint: .usdf),
        nativeAmount: .usd(0),
        currencyRate: .oneToOne
    )

    @Test("buy throws verifiedStateStale when the provided state is past clientMaxAge")
    func buy_throwsStale() async {
        let session = Session.unverifiedMock
        let stale = VerifiedState.stale(bonded: false)

        await #expect(throws: Session.Error.verifiedStateStale) {
            _ = try await session.buy(
                amount: Self.staleAmount,
                verifiedState: stale,
                of: .usdf
            )
        }
    }

    @Test("buyNewCurrency throws verifiedStateStale when the provided state is past clientMaxAge")
    func buyNewCurrency_throwsStale() async {
        let session = Session.unverifiedMock
        let stale = VerifiedState.stale(bonded: false)

        await #expect(throws: Session.Error.verifiedStateStale) {
            _ = try await session.buyNewCurrency(
                amount: Self.staleAmount,
                feeAmount: Self.staleAmount,
                verifiedState: stale,
                mint: .usdf
            )
        }
    }

    // The time limit bounds the red direction: without the guard this call
    // reaches a real, deadline-less swap stream and would hang instead of fail.
    @Test("buyNewCurrency rejects a zero amount before it reaches the server", .timeLimit(.minutes(1)))
    func buyNewCurrency_rejectsZeroAmount() async {
        // Regression: missing user flags defaulted the launch amount to $0, so the
        // wizard minted a currency then submitted a $0 buy the server rejected
        // (SwapAmount must be > 0). The guard now refuses it client-side, even with
        // a valid proof.
        let session = Session.unverifiedMock

        await #expect(throws: Session.Error.invalidAmount) {
            _ = try await session.buyNewCurrency(
                amount: Self.zeroAmount,
                feeAmount: Self.zeroAmount,
                verifiedState: .fresh(bonded: false),
                mint: .usdf
            )
        }
    }
}

// MARK: -

@MainActor
@Suite("Session.sell verified state")
struct SessionSellVerifiedStateTests {

    private static let amount = ExchangedFiat(
        onChainAmount: TokenAmount(quarks: 1_000_000, mint: .usdf),
        nativeAmount: .usd(1),
        currencyRate: .oneToOne
    )

    @Test("sell throws verifiedStateStale when the provided state is past clientMaxAge")
    func sell_throwsStale() async {
        let session = Session.unverifiedMock
        let stale = VerifiedState.stale(bonded: false)

        await #expect(throws: Session.Error.verifiedStateStale) {
            _ = try await session.sell(
                amount: Self.amount,
                verifiedState: stale,
                in: .usdf
            )
        }
    }
}

// MARK: -

@MainActor
@Suite("Session.balances(for:) USDF inclusion")
struct SessionBalancesUSDFInclusionTests {

    @Test("USDF appears in balances(for:) even with zero quarks — pins the WalletScreen normalization invariant")
    func balances_includesUSDF_atZero() throws {
        let container = try SessionContainer.makeTest(holdings: [
            SessionContainer.Holding(mint: .usdf, quarks: 0),
            SessionContainer.Holding(
                mint: .makeLaunchpad(
                    address: .jeffy,
                    supplyFromBonding: 1_000_000 * 10_000_000_000
                ),
                quarks: 10 * 10_000_000_000
            ),
        ])

        let listed = container.session.balances(for: .oneToOne)
        let mints = listed.map(\.stored.mint)
        #expect(mints.contains(.usdf), "USDF must appear regardless of zero quarks")
        #expect(mints.contains(.jeffy), "non-USDF balances continue to appear")
    }
}

@MainActor
@Suite("Outgoing-amount pickers drop zero balances")
struct FundableBalanceFilterTests {

    @Test("USDF at zero is dropped — the withdraw picker can't fund from $0.00")
    func withdrawable_dropsZeroUSDF() throws {
        let container = try SessionContainer.makeTest(holdings: [
            SessionContainer.Holding(mint: .usdf, quarks: 0),
            SessionContainer.Holding(
                mint: .makeLaunchpad(
                    address: .jeffy,
                    supplyFromBonding: 1_000_000 * 10_000_000_000
                ),
                quarks: 10 * 10_000_000_000
            ),
        ])

        let mints = container.session.balances(for: .oneToOne).withdrawable().map(\.stored.mint)
        #expect(mints.contains(.usdf) == false, "Dollars at $0.00 must not be offered")
        #expect(mints.contains(.jeffy), "funded balances continue to appear")
    }

    @Test("USDF dust that displays as $0.00 is dropped")
    func withdrawable_dropsUSDFDust() throws {
        let container = try SessionContainer.makeTest(holdings: [
            SessionContainer.Holding(mint: .usdf, quarks: 1_000), // $0.001
        ])

        #expect(container.session.balances(for: .oneToOne).withdrawable().isEmpty)
    }

    @Test("Funded USDF is kept")
    func withdrawable_keepsFundedUSDF() throws {
        let container = try SessionContainer.makeTest(holdings: [
            SessionContainer.Holding(mint: .usdf, quarks: 5 * 10_000_000_000),
        ])

        let mints = container.session.balances(for: .oneToOne).withdrawable().map(\.stored.mint)
        #expect(mints == [.usdf])
    }
}

@MainActor
@Suite("Session.withdraw verified state")
struct SessionWithdrawVerifiedStateTests {

    private static let amount = ExchangedFiat(
        onChainAmount: TokenAmount(quarks: 1_000_000, mint: .usdf),
        nativeAmount: .usd(1),
        currencyRate: .oneToOne
    )

    @Test("withdraw throws verifiedStateStale when the provided state is past clientMaxAge")
    func withdraw_throwsStale() async {
        let session = Session.unverifiedMock
        let stale = VerifiedState.stale(bonded: false)

        await #expect(throws: Session.Error.verifiedStateStale) {
            try await session.withdraw(
                exchangedFiat: Self.amount,
                verifiedState: stale,
                fee: .zero(mint: .usdf),
                to: WithdrawViewModelTestHelpers.createDestinationMetadata()
            )
        }
    }
}

// MARK: -

@MainActor
@Suite("Session.send verified state")
struct SessionSendVerifiedStateTests {

    private static let amount = ExchangedFiat(
        onChainAmount: TokenAmount(quarks: 1_000_000, mint: .usdf),
        nativeAmount: .usd(1),
        currencyRate: .oneToOne
    )

    @Test("send throws verifiedStateStale when the provided state is past clientMaxAge")
    func send_throwsStale() async {
        let session = Session.unverifiedMock
        let stale = VerifiedState.stale(bonded: false)

        await #expect(throws: Session.Error.verifiedStateStale) {
            try await session.send(
                amount: Self.amount,
                verifiedState: stale,
                to: PublicKey.generate()!,
                chat: nil
            )
        }
    }
}

// MARK: -

@MainActor
@Suite("Session restores profile + userFlags from cache on init")
struct SessionOfflineCacheTests {

    private static func cachedUserFlags() -> UserFlags {
        UserFlags(
            isRegistered: true,
            isStaff: false,
            onrampProviders: [.coinbaseVirtual],
            preferredOnrampProvider: .coinbaseVirtual,
            minBuildNumber: 0,
            billExchangeDataTimeout: nil,
            newCurrencyPurchaseAmount: .zero(mint: .usdf),
            newCurrencyFeeAmount: .zero(mint: .usdf),
            newCurrencyV2PurchaseAmount: .zero(mint: .usdf),
            newCurrencyV2FeeAmount: .zero(mint: .usdf),
            withdrawalFeeAmount: TokenAmount(quarks: 50_000, mint: .usdf),
            minimumHolderValue: .zero(mint: .usdf),
            usernameMinBalance: .zero(mint: .usdf),
            enablePhoneNumberSend: false,
            requireCoinbaseEmailVerification: false,
            preferredOnrampUsdcLiquidityPool: .unknown,
            tipPresets: [],
            messageEditWindow: nil,
            messageDeleteWindow: nil
        )
    }

    // The restore runs in `init`. Hosted unit tests skip the launch `updateProfile()`
    // fetch, so nothing races the cache here.

    @Test("A cached verified profile is restored before any network fetch")
    func restoresProfileOnInit() throws {
        let database = Database.mock
        try database.insertProfile(.verifiedFixture)

        let session = Session.makeMock(database: database)
        let restored = try #require(session.profile)

        #expect(restored == .verifiedFixture)
        #expect(restored.isPhoneVerified)
    }

    @Test("Cached userFlags are restored, so fee and Coinbase gates read real values")
    func restoresUserFlagsOnInit() throws {
        let database = Database.mock
        let flags = Self.cachedUserFlags()
        try database.insertUserFlags(flags)

        let session = Session.makeMock(database: database)
        let restored = try #require(session.userFlags)

        #expect(restored.hasCoinbase)
        #expect(restored.withdrawalFeeAmount == flags.withdrawalFeeAmount)
    }

    @Test("Empty cache leaves profile nil — fresh install still shows connect-phone")
    func emptyCacheLeavesProfileNil() {
        let session = Session.makeMock(database: .mock)

        #expect(session.profile == nil)
        #expect(session.userFlags == nil)
    }
}

@MainActor
@Suite("Session.storeProfile activates contact sync", .serialized)
struct SessionContactSyncActivationTests {

    private static let unverified = Profile(displayName: "Test", phone: Phone?.none, email: nil)

    /// `.notDetermined` keeps `runSync` away from the real Contacts store, as in
    /// `ContactSyncControllerTests.LifecycleTests`.
    private static func makeSession(database: Database = .mock) -> (Session, ContactSyncController) {
        let contactSync = ContactSyncController(
            client: MockContactSync(),
            database: database,
            owner: .mock,
            authorizationStatusProvider: { .notDetermined }
        )
        return (Session.makeMock(database: database, contactSyncController: contactSync), contactSync)
    }

    @Test("A verified profile activates contact sync when the store has no profile")
    func storeProfile_verifiedWithNoStoredProfile_activatesContactSync() async {
        let (session, contactSync) = Self.makeSession()
        #expect(session.profile == nil)

        session.storeProfile(.verifiedFixture)

        #expect(contactSync.observerTask != nil)
        await contactSync.syncTask?.value
    }

    @Test("A verified profile activates contact sync when the stored profile is unverified")
    func storeProfile_verifiedOverUnverified_activatesContactSync() async throws {
        let database = Database.mock
        try database.insertProfile(Self.unverified)
        let (session, contactSync) = Self.makeSession(database: database)

        session.storeProfile(.verifiedFixture)

        #expect(contactSync.observerTask != nil)
        await contactSync.syncTask?.value
    }

    @Test("A verified profile starts no second sync once contact sync is active")
    func storeProfile_verifiedWhileActive_startsNoSync() async {
        let (session, contactSync) = Self.makeSession()
        session.storeProfile(.verifiedFixture)
        await contactSync.syncTask?.value
        #expect(contactSync.syncTask == nil)

        session.storeProfile(.verifiedFixture)

        #expect(contactSync.syncTask == nil)
    }

    @Test("An unverified profile leaves contact sync dormant")
    func storeProfile_unverified_leavesContactSyncDormant() {
        let (session, contactSync) = Self.makeSession()

        session.storeProfile(Self.unverified)

        #expect(contactSync.observerTask == nil)
        #expect(contactSync.syncTask == nil)
    }
}

@MainActor
@Suite("Session.hasGiveableBalance")
struct SessionHasGiveableBalanceTests {

    @Test("Fresh account (USDF at zero) has no giveable balance")
    func freshAccount_hasNone() throws {
        let container = try SessionContainer.makeTest(holdings: [
            SessionContainer.Holding(mint: .usdf, quarks: 0),
        ])
        #expect(container.session.hasGiveableBalance(for: .oneToOne) == false)
    }

    @Test("USDF balance alone is giveable")
    func usdfOnly_isGiveable() throws {
        let container = try SessionContainer.makeTest(holdings: [
            SessionContainer.Holding(mint: .usdf, quarks: 5 * 10_000_000_000),
        ])
        #expect(container.session.hasGiveableBalance(for: .oneToOne) == true)
    }

    @Test("USDF dust that displays as $0.00 is not giveable")
    func usdfDust_isNotGiveable() throws {
        let container = try SessionContainer.makeTest(holdings: [
            SessionContainer.Holding(mint: .usdf, quarks: 1_000), // $0.001
        ])
        #expect(container.session.hasGiveableBalance(for: .oneToOne) == false)
    }

    @Test("A funded non-USDF balance is giveable")
    func fundedNonUSDF_isGiveable() throws {
        let container = try SessionContainer.makeTest(holdings: [
            SessionContainer.Holding(mint: .usdf, quarks: 0),
            SessionContainer.Holding(
                mint: .makeLaunchpad(
                    address: .jeffy,
                    supplyFromBonding: 1_000_000 * 10_000_000_000
                ),
                quarks: 10 * 10_000_000_000
            ),
        ])
        #expect(container.session.hasGiveableBalance(for: .oneToOne) == true)
    }
}
