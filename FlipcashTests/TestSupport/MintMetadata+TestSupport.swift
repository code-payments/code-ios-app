//
//  MintMetadata+TestSupport.swift
//  FlipcashTests
//

import Foundation
import FlipcashCore

extension MintMetadata {
    static func makeLaunchpad(
        address: PublicKey = .jeffy,
        name: String = "Test Token",
        supplyFromBonding: UInt64 = 50_000 * 10_000_000_000,
        coreMintFees: PublicKey? = nil,
        createdAt: Date? = nil,
        imageURL: URL? = nil
    ) -> MintMetadata {
        MintMetadata(
            address: address,
            decimals: 10,
            name: name,
            symbol: "TEST",
            description: "A test token",
            imageURL: imageURL,
            vmMetadata: VMMetadata(
                vm: .usdc,
                authority: .usdcAuthority,
                lockDurationInDays: 21
            ),
            launchpadMetadata: LaunchpadMetadata(
                currencyConfig: .usdc,
                liquidityPool: .usdc,
                seed: .usdc,
                authority: .usdcAuthority,
                mintVault: .usdc,
                coreMintVault: .usdc,
                coreMintFees: coreMintFees,
                supplyFromBonding: supplyFromBonding,
                sellFeeBps: 100
            ),
            createdAt: createdAt
        )
    }

    static func makeBasic(
        address: PublicKey = .jeffy,
        socialLinks: [SocialLink] = [],
        billColors: [String] = []
    ) -> MintMetadata {
        MintMetadata(
            address: address,
            decimals: 10,
            name: "Test Token",
            symbol: "TEST",
            description: "A test token",
            imageURL: nil,
            vmMetadata: nil,
            launchpadMetadata: nil,
            socialLinks: socialLinks,
            billColors: billColors
        )
    }

    static let usdcTest: MintMetadata = MintMetadata(
        address: .usdc,
        decimals: 6,
        name: "USDC",
        symbol: "USDC",
        description: "",
        imageURL: nil,
        vmMetadata: nil,
        launchpadMetadata: nil
    )
}
