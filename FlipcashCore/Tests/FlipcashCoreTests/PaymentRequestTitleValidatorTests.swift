//
//  PaymentRequestTitleValidatorTests.swift
//  FlipcashCoreTests
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Foundation
import Testing
@testable import FlipcashCore

@Suite("PaymentRequestTitleValidator")
struct PaymentRequestTitleValidatorTests {

    private let validator = PaymentRequestTitleValidator()

    @Test("A title of exactly 100 Unicode scalars is accepted and 101 is refused")
    func scalarLimit() {
        #expect(validator.validate(String(repeating: "a", count: 100)) == String(repeating: "a", count: 100))
        #expect(validator.validate(String(repeating: "a", count: 101)) == nil)
    }

    @Test("The limit counts scalars, not characters: 50 flags is 100 scalars, 51 is 102")
    func limitCountsScalars() {
        #expect(validator.validate(String(repeating: "🇺🇸", count: 50)) != nil)
        #expect(validator.validate(String(repeating: "🇺🇸", count: 51)) == nil)
    }

    @Test("Empty and whitespace-only titles are refused")
    func emptyRefused() {
        #expect(validator.validate("") == nil)
        #expect(validator.validate("   \n\t  ") == nil)
    }

    @Test("Surrounding whitespace is trimmed and doesn't count toward the limit")
    func trims() {
        #expect(validator.validate("  Dinner \n") == "Dinner")
        #expect(validator.validate("  " + String(repeating: "a", count: 100) + "  ") != nil)
    }
}
