//
//  PaymentRequestPaidFacesTests.swift
//  FlipcashTests
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Foundation
import UIKit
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

    @MainActor
    @Test("The faces fit beside the full paid label on narrow and large-text tickets", arguments: [
        (CGFloat(176), UIContentSizeCategory.large, 3),
        (CGFloat(232), UIContentSizeCategory.accessibilityExtraExtraExtraLarge, 3),
        (CGFloat(176), UIContentSizeCategory.accessibilityExtraExtraExtraLarge, 1),
        (CGFloat(150), UIContentSizeCategory.accessibilityExtraExtraExtraLarge, 0),
        (CGFloat(130), UIContentSizeCategory.accessibilityExtraExtraExtraLarge, 0),
    ])
    func fitsPaidLabel(width: CGFloat, category: UIContentSizeCategory, slots: Int) throws {
        func render(_ ids: [UserID], at width: CGFloat) throws -> TicketSnapshot {
            let ticket = PaymentRequestTicket(
                audience: .group, headline: .amount("$10.00 each"), title: "Lift tickets", from: "From Sam",
                status: .group(paidCount: 8, paidPayers: ids), action: .pay(label: "Pay $10.00")
            )
            let traits = UITraitCollection(preferredContentSizeCategory: category)
            return try #require(TicketSnapshot(ticket: ticket, width: width, traits: traits, scale: 3))
        }
        let waiting = try render([], at: width)
        let loaded = try render((0..<8).map { _ in UserID() }, at: width)
        let label = try #require(loaded.parts[.status]).frame
        #expect(label == waiting.parts[.status]?.frame)
        #expect(abs(label.maxX - (width - PaymentRequestTicketView.padding)) < 0.5)
        guard slots > 0 else {
            let wide = try render([], at: ChatStyle.ticketWidth)
            let full = try #require(wide.parts[.status]).frame
            #expect(abs(label.width - full.width) < 0.5 && abs(label.height - full.height) < 0.5)
            #expect(loaded.parts[.faces] == nil)
            #expect(loaded.images[.faces] == nil)
            return
        }
        let faces = try #require(loaded.parts[.faces]).frame
        #expect(faces.minX == PaymentRequestTicketView.padding)
        #expect(faces.maxX + 6 <= label.minX)
        #expect(faces.maxX + 6 + 32 > label.minX)
        #expect(faces.width == CGFloat(slots * 32 - 6))
    }

    /// Update the same hosting configuration as a visible transcript row. An inserted face must
    /// already be opaque while the ticket is resizing, with no outgoing label next to it.
    @MainActor
    @Test("The first live payer replaces the empty label in the visible chat cell")
    func firstLivePayer() throws {
        let animations = UIView.areAnimationsEnabled
        UIView.setAnimationsEnabled(true)
        defer { UIView.setAnimationsEnabled(animations) }
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        defer { window.isHidden = true }
        let root = UIViewController()
        window.rootViewController = root
        window.overrideUserInterfaceStyle = .light
        let cell = ChatPaymentRequestCell(frame: CGRect(x: 0, y: 120, width: 390, height: 265))
        root.view.addSubview(cell)
        window.isHidden = false
        let swatch = UIGraphicsImageRenderer(size: CGSize(width: 32, height: 32)).image { context in
            UIColor.magenta.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 32, height: 32))
        }
        let avatar = try #require(swatch.pngData())
        func configure(_ ids: [UserID]) {
            let ticket = PaymentRequestTicket(
                audience: .group, headline: .amount("$10.00 each"), title: "Lift tickets", from: "From Sam",
                status: .group(paidCount: ids.count, paidPayers: ids), action: .pay(label: "Pay $10.00")
            )
            let card = ChatPaymentRequestContent.Card(
                title: "Lift tickets", progressLine: "", fraction: nil, statusLine: "", isEnded: false, ticket: ticket
            )
            let request = ChatPaymentRequestContent(requestID: Data([1]), card: card,
                paidFaces: ids.map { ChatAuthor(id: $0, name: "Bea") })
            cell.configure(with: ChatMessage(id: "1", content: .paymentRequest(request), sender: .other),
                           maxWidth: ChatStyle.ticketWidth, avatars: [bea: avatar])
            cell.layoutIfNeeded()
        }
        func capture() throws -> CGImage {
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            format.preferredRange = .standard
            let image = UIGraphicsImageRenderer(bounds: cell.bounds, format: format).image { _ in
                cell.drawHierarchy(in: cell.bounds, afterScreenUpdates: false)
            }
            return try #require(image.cgImage)
        }
        configure([])
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        let before = try capture()
        configure([bea])
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        let after = try capture()

        // Find the solid magenta avatar, then sample the part of the old label just past
        // its right edge. Neither a face alone nor the trailing count can draw in this gap.
        let data = try #require(after.dataProvider?.data)
        let pixels = try #require(CFDataGetBytePtr(data))
        let start = try #require(stride(from: 0, to: CFDataGetLength(data) - 3, by: 4).first { i in
            pixels[i] > 200 && pixels[i + 1] < 70 && pixels[i + 2] > 200
        })
        func ink(_ image: CGImage) throws -> Int {
            let data = try #require(image.dataProvider?.data)
            let bytes = try #require(CFDataGetBytePtr(data))
            try #require(start + 14 * image.bytesPerRow + 82 * 4 < CFDataGetLength(data))
            var count = 0
            for y in 0..<14 {
                for x in 22..<82 {
                    let i = start + y * image.bytesPerRow + x * 4
                    if bytes[i] < 190 && bytes[i + 1] < 190 && bytes[i + 2] < 190 { count += 1 }
                }
            }
            return count
        }
        #expect(try ink(before) > 20)
        #expect(try ink(after) == 0)
    }

    @MainActor
    @Test("Only payers without a visible face count toward overflow", arguments: [
        // Paid, loaded, width, checked faces, overflow.
        (4, 4, 240, 4, 0),
        (5, 5, 154, 5, 0),
        (6, 6, 240, 4, 2),
        (8, 8, 240, 4, 4),
        (5, 5, 153, 3, 2),
        (8, 8, 90, 2, 6),
        (8, 8, 26, 0, 8),
        (8, 8, 25, 0, 0),
        (8, 2, 154, 2, 6),
        (8, 0, 154, 0, 0),
    ])
    func overflow(paid: Int, loaded: Int, width: Int, shown: Int, overflow: Int) {
        let ids = (0..<loaded).map { _ in UserID() }
        let faces = PaymentRequestTicketView.faces(of: ids, named: [], paidCount: paid, width: CGFloat(width))
        #expect(faces.shown.map(\.id) == Array(ids.prefix(shown)))
        #expect(faces.overflow == overflow)
    }

    @MainActor
    @Test("Each paid payer takes the name and blurhash its face carries, in the ticket's order")
    func faces_nameEachPayerInTicketOrder() {
        let faces = PaymentRequestTicketView.faces(
            of: [stranger, cy, bea],
            named: [
                ChatAuthor(id: bea, name: "Bea Jones", blurhash: "LEHV6nWB2yk8"),
                ChatAuthor(id: cy, name: "Cy"),
            ],
            paidCount: 3, width: 154
        ).shown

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
