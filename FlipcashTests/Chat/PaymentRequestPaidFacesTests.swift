//
//  PaymentRequestPaidFacesTests.swift
//  FlipcashTests
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Foundation
import Testing
import FlipcashCore
@testable import FlipcashUI

/// R7-R9: the paid faces on a group ticket draw each payer's name and picture, and the request
/// content that carries them still reads back from a cache written before it did.
@Suite("Paid faces on a group ticket")
struct PaymentRequestPaidFacesTests {

    private let bea = UserID()
    private let cy = UserID()
    private let stranger = UserID()

    @Test("Each paid payer takes the name and blurhash its face carries, in the ticket's order")
    func faces_nameEachPayerInTicketOrder() {
        let faces = PaymentRequestTicketView.faces(
            of: [stranger, cy, bea],
            named: [
                ChatAuthor(id: bea, name: "Bea Jones", blurhash: "LEHV6nWB2yk8"),
                ChatAuthor(id: cy, name: "Cy"),
            ]
        )

        #expect(faces.map(\.id) == [stranger, cy, bea])
        #expect(faces.map(\.name) == ["", "Cy", "Bea Jones"])
        #expect(faces.map(\.blurhash) == [nil, nil, "LEHV6nWB2yk8"])
    }

    @Test("Request content cached before paid faces existed decodes with none")
    func content_decodesWithoutPaidFaces() throws {
        let cached = ChatPaymentRequestContent(requestID: Data([1, 2]), card: nil, placeholderTitle: "Dinner")
        var json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(cached)) as? [String: Any])
        json.removeValue(forKey: "paidFaces")

        let decoded = try JSONDecoder().decode(
            ChatPaymentRequestContent.self,
            from: JSONSerialization.data(withJSONObject: json)
        )

        #expect(decoded.requestID == Data([1, 2]))
        #expect(decoded.placeholderTitle == "Dinner")
        #expect(decoded.paidFaces.isEmpty)
    }

    @Test("Request content keeps its paid faces through the cache")
    func content_roundTripsPaidFaces() throws {
        let content = ChatPaymentRequestContent(
            requestID: Data([1]),
            card: nil,
            paidFaces: [ChatAuthor(id: bea, name: "Bea Jones")]
        )

        let decoded = try JSONDecoder().decode(ChatPaymentRequestContent.self, from: JSONEncoder().encode(content))

        #expect(decoded == content)
    }
}
