//
//  Rate.swift
//  FlipchatServices
//
//  Created by Dima Bart.
//  Copyright © 2021 Code Inc. All rights reserved.
//

import Foundation

public struct Rate: Codable, Equatable, Hashable, Sendable {
    
    public var fx: Decimal
    public var currency: CurrencyCode

    /// The double the server sent, when this rate was built from one.
    ///
    /// `Decimal(Double)` doesn't keep every double, so `fx` can't give it back. It is neither
    /// stored nor compared.
    public let wireValue: Double?
    
    public init(fx: Decimal, currency: CurrencyCode) {
        self.fx = fx
        self.currency = currency
        self.wireValue = nil
    }

    /// A rate from the double the server sent, which `exchangeRate` returns unchanged.
    public init(exchangeRate: Double, currency: CurrencyCode) {
        self.fx = Decimal(exchangeRate)
        self.currency = currency
        self.wireValue = exchangeRate
    }
    
    public init(fx: Decimal, currencyCode: String) throws {
        self.init(
            fx: fx,
            currency: try CurrencyCode(currencyCode: currencyCode)
        )
    }

    /// The rate as a double: the one the server sent, else `fx` converted.
    public var exchangeRate: Double {
        wireValue ?? NSDecimalNumber(decimal: fx).doubleValue
    }

    private enum CodingKeys: String, CodingKey {
        case fx, currency
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.fx = try container.decode(Decimal.self, forKey: .fx)
        self.currency = try container.decode(CurrencyCode.self, forKey: .currency)
        self.wireValue = nil
    }

    public static func == (lhs: Rate, rhs: Rate) -> Bool {
        lhs.fx == rhs.fx && lhs.currency == rhs.currency
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(fx)
        hasher.combine(currency)
    }
}

extension Rate {
    public static let oneToOne = Rate(fx: 1, currency: .usd)
}
