//
//  VerifiedProtos+TestSupport.swift
//  FlipcashTests
//
//  Created by Claude.
//

import Foundation
import FlipcashCore
import FlipcashAPI
import SwiftProtobuf

extension Ocp_Currency_V1_VerifiedCoreMintFiatExchangeRate {
    static func makeTest(currencyCode: String, rate: Double) -> Self {
        var proto = Self()
        proto.exchangeRate.currencyCode = currencyCode
        proto.exchangeRate.exchangeRate = rate
        return proto
    }

    /// `currencyCode` matches `CurrencyCode.rawValue`; the service indexes rates by
    /// this value, not by mint.
    ///
    /// A rate the server signed `age` seconds ago.
    static func freshRate(currencyCode: String = "USD", rate: Double = 1.0, age: TimeInterval = 0) -> Self {
        var proto = Self()
        proto.exchangeRate.currencyCode = currencyCode
        proto.exchangeRate.exchangeRate = rate
        proto.exchangeRate.timestamp = Google_Protobuf_Timestamp(date: Date().addingTimeInterval(-age))
        return proto
    }

    /// `currencyCode` matches `CurrencyCode.rawValue`; the service indexes rates by
    /// this value, not by mint.
    ///
    /// A rate whose server-signed timestamp is older than `clientMaxAge` (13 minutes).
    static func staleRate(currencyCode: String = "USD", rate: Double = 1.0) -> Self {
        var proto = Self()
        proto.exchangeRate.currencyCode = currencyCode
        proto.exchangeRate.exchangeRate = rate
        proto.exchangeRate.timestamp = Google_Protobuf_Timestamp(date: Date().addingTimeInterval(-(VerifiedState.clientMaxAge + 60)))
        return proto
    }
}

extension Ocp_Currency_V1_VerifiedLaunchpadCurrencyReserveState {
    static func makeTest(mint: PublicKey, supplyFromBonding: UInt64 = 0) -> Self {
        var proto = Self()
        proto.reserveState.mint = mint.solanaAccountID
        proto.reserveState.supplyFromBonding = supplyFromBonding
        return proto
    }

    /// A reserve state the server signed `age` seconds ago.
    static func freshReserve(mint: PublicKey = .jeffy, supplyFromBonding: UInt64 = 0, age: TimeInterval = 0) -> Self {
        var proto = Self()
        proto.reserveState.mint = mint.solanaAccountID
        proto.reserveState.supplyFromBonding = supplyFromBonding
        proto.reserveState.timestamp = Google_Protobuf_Timestamp(date: Date().addingTimeInterval(-age))
        return proto
    }

    /// A reserve state whose server-signed timestamp is older than `clientMaxAge` (13 minutes).
    static func staleReserve(mint: PublicKey = .jeffy, supplyFromBonding: UInt64 = 0) -> Self {
        var proto = Self()
        proto.reserveState.mint = mint.solanaAccountID
        proto.reserveState.supplyFromBonding = supplyFromBonding
        proto.reserveState.timestamp = Google_Protobuf_Timestamp(date: Date().addingTimeInterval(-(VerifiedState.clientMaxAge + 60)))
        return proto
    }
}
