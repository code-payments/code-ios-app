//
//  PaymentRequestText.swift
//  FlipcashCore
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Foundation
import FlipcashCore

/// A request's title and description as the viewer reads them.
public struct PaymentRequestText: Hashable, Sendable {
    public let title: String
    public let description: String

    /// What a request with no title is called where a title is drawn, the word the deck card and the
    /// details screen already head a request with.
    public static let untitled = "Request"

    /// The title to draw: `title`, or ``untitled`` when the request has none.
    public var displayTitle: String { title.isEmpty ? Self.untitled : title }

    /// `request`'s text, opened with `seal` when it is encrypted. A split or collection with no text has
    /// neither a title nor a description, which the contract allows (a collection made before titles,
    /// or in a DM, reads this way). `nil` when the request is neither, or its encrypted text has an
    /// unknown scheme or fails to open: the card then renders as unsupported.
    public init?(request: GroupPaymentRequest, seal: ChatSeal?) {
        guard request.split != nil || request.collection != nil else { return nil }
        switch request.text {
        case .plaintext(let title, let description):
            self.title = title
            self.description = description
        case .encrypted(let scheme, let nonce, let ciphertext):
            guard
                let seal,
                let opened = try? seal.openRequestText(scheme: scheme, nonce: nonce, ciphertext: ciphertext, creator: request.creator)
            else { return nil }
            self.title = opened.title
            self.description = opened.description
        case nil:
            self.title = ""
            self.description = ""
        }
    }

    /// What sealing adds to the text's encoded bytes: the AEAD tag.
    static let sealOverhead = 16
    /// The longest placeholder drawn, past which a card's two lines are full anyway.
    static let placeholderCap = 100
    /// The longest placeholder that fits one line of the request card's title.
    static let oneLinePlaceholderLength = 21
    /// The most text bytes a one-line card title can take: a full line of a two-byte script.
    static let oneLineTextBytes = 34

    /// A run of placeholder words a redacted line draws until the chat's seal opens `request`'s
    /// title, sized from the ciphertext so the line count usually holds when the title arrives: as
    /// long as the text's bytes while they fit one line, one line long while they could still be a
    /// one-line title in a multi-byte script or with a description, and as long as the bytes past
    /// that. `nil` unless the request's text is encrypted.
    public static func placeholderTitle(for request: GroupPaymentRequest) -> String? {
        switch request.text {
        case .encrypted(_, _, let ciphertext):
            // The sealed text is the title's field (tag, varint length, UTF-8 bytes) and, when set,
            // the description's, with no padding; these bytes count both.
            let encoded = ciphertext.count - sealOverhead
            let textBytes = encoded - (encoded - 2 < 128 ? 2 : 3)
            let length = textBytes <= oneLineTextBytes
                ? min(max(textBytes, 1), oneLinePlaceholderLength)
                : min(textBytes, placeholderCap)
            return placeholder(length: length)
        case .plaintext, nil:
            return nil
        }
    }

    /// A short run of placeholder words that gives a redacted title line its shape when no sealed
    /// text sizes it, as on a card still loading. Only ever drawn redacted, never shown or spoken.
    public static let placeholderFiller = placeholder(length: 13)

    /// `length` characters of placeholder words.
    private static func placeholder(length: Int) -> String {
        // Five-letter words wrap like ordinary words do.
        var placeholder = String(String(repeating: "xxxxx ", count: length / 6 + 1).prefix(length))
        if placeholder.hasSuffix(" ") { placeholder = placeholder.dropLast() + "x" }
        return placeholder
    }
}
