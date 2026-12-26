//
//  UserFlags+Fixtures.swift
//  FlipcashTests
//

import Foundation
@testable import FlipcashCore

extension UserFlags {

    /// Baseline flags fixture — override only what the test cares about.
    static func fixture(
        requireCoinbaseEmailVerification: Bool = false,
        tipPresets: [UserFlags.TipPresets] = [],
        withdrawalFeeAmount: TokenAmount = .zero(mint: .usdf)
    ) -> UserFlags {
        UserFlags(
            isRegistered: true,
            isStaff: false,
            onrampProviders: [],
            preferredOnrampProvider: .unknown,
            minBuildNumber: 0,
            billExchangeDataTimeout: nil,
            newCurrencyPurchaseAmount: .zero(mint: .usdf),
            newCurrencyFeeAmount: .zero(mint: .usdf),
            newCurrencyV2PurchaseAmount: .zero(mint: .usdf),
            newCurrencyV2FeeAmount: .zero(mint: .usdf),
            withdrawalFeeAmount: withdrawalFeeAmount,
            minimumHolderValue: .zero(mint: .usdf),
            usernameMinBalance: .zero(mint: .usdf),
            enablePhoneNumberSend: false,
            requireCoinbaseEmailVerification: requireCoinbaseEmailVerification,
            preferredOnrampUsdcLiquidityPool: .unknown,
            tipPresets: tipPresets,
            messageEditWindow: nil,
            messageDeleteWindow: nil
        )
    }
}
