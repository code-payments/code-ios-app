//
//  SwapMetadata+TestSupport.swift
//  FlipcashTests
//

import Foundation
@testable import FlipcashCore

extension SwapMetadata {
    static func makeTest(
        state: SwapState,
        swapId: SwapId = .generate(),
        from fromMint: PublicKey = .usdf,
        to toMint: PublicKey = .jeffy,
        quarks: UInt64 = 1_000_000,
        feeQuarks: UInt64 = 0,
        fundingSource: FundingSource = .submitIntent(id: .jeffy),
        kind: VerifiedSwapMetadata.ClientParameters.Kind = .reserve
    ) -> SwapMetadata {
        SwapMetadata(
            verifiedMetadata: VerifiedSwapMetadata(
                clientParameters: VerifiedSwapMetadata.ClientParameters(
                    id: swapId,
                    fromMint: fromMint,
                    toMint: toMint,
                    amount: TokenAmount(quarks: quarks, mint: fromMint),
                    feeAmount: TokenAmount(quarks: feeQuarks, mint: fromMint),
                    fundingSource: fundingSource,
                    kind: kind
                ),
                serverParameters: VerifiedSwapMetadata.ServerParameters(
                    nonce: .jeffy,
                    blockhash: try! Hash([UInt8](repeating: 3, count: 32))
                )
            ),
            state: state,
            signature: try! Signature(Array(repeating: Byte(0), count: 64))
        )
    }
}
