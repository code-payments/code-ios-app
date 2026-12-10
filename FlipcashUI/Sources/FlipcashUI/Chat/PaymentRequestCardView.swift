//
//  PaymentRequestCardView.swift
//  FlipcashUI
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import SwiftUI
import FlipcashCore

/// The request card: "Request", the title, the progress line and bar, and the status line. `nil`
/// content draws the frame with placeholder lines while the request loads. A `placeholderTitle`
/// marks the title as still sealed: the title line alone draws redacted, sized to it, so the card
/// keeps its height and its other lines when the title arrives.
public struct PaymentRequestCard: View {

    let content: ChatPaymentRequestContent.Card?
    let placeholderTitle: String?

    public init(content: ChatPaymentRequestContent.Card?, placeholderTitle: String? = nil) {
        self.content = content
        self.placeholderTitle = placeholderTitle
    }

    public var body: some View {
        // A collection has no total, so its card leads with what's been paid and its amount each
        // is the quiet line.
        let isCollection = content.map { $0.fraction == nil } ?? false
        let knownTitle = placeholderTitle == nil ? content?.title : nil

        VStack(alignment: .leading, spacing: 8) {
            Text("Request")
                .font(.appTextSmall)
                .foregroundStyle(Color.textSecondary)

            Text(knownTitle ?? placeholderTitle ?? PaymentRequestText.placeholderFiller)
                .font(isCollection ? AppFont.appTextSmall : AppFont.appTextLarge)
                .foregroundStyle(isCollection ? Color.textSecondary : Color.textMain)
                .lineLimit(2)
                .redacted(reason: knownTitle == nil ? .placeholder : [])

            Text(content?.progressLine ?? "$0 paid, $0 requested")
                .font(isCollection ? AppFont.appTextLarge : AppFont.appTextSmall)
                .foregroundStyle(isCollection ? Color.textMain : Color.textSecondary)

            if let content {
                if let fraction = content.fraction {
                    PaymentRequestProgressBar(fraction: fraction, isEnded: content.isEnded)
                }
                if !content.statusLine.isEmpty {
                    statusText(content.statusLine)
                }
            } else {
                PaymentRequestProgressBar(fraction: 0, isEnded: false)
                statusText("0 days left to pay")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .redacted(reason: content == nil ? .placeholder : [])
        .opacity(content?.isEnded == true ? 0.5 : 1)
        .requestMotion(value: content?.isEnded)
        // The label is spelled out so a redacted title's placeholder is never spoken.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Self.spokenText(content: content, placeholderTitle: placeholderTitle))
    }

    /// What VoiceOver reads for the card: "Request", the title once known, the progress line and the
    /// status line. A sealed title is left out, as on request rows; a loading card reads "Request".
    static func spokenText(content: ChatPaymentRequestContent.Card?, placeholderTitle: String?) -> String {
        let knownTitle = placeholderTitle == nil ? content?.title : nil
        return ["Request", knownTitle ?? "", content?.progressLine ?? "", content?.statusLine ?? ""]
            .filter { !$0.isEmpty }
            .joined(separator: ", ")
    }

    private func statusText(_ line: String) -> some View {
        Text(line)
            .font(.appTextSmall)
            .foregroundStyle(Color.textSecondary)
    }
}

/// A capsule filled left to right with a request's paid fraction.
public struct PaymentRequestProgressBar: View {

    let fraction: Double
    let isEnded: Bool

    public init(fraction: Double, isEnded: Bool) {
        self.fraction = fraction
        self.isEnded = isEnded
    }

    public var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.textMain.opacity(0.15))
                Capsule()
                    .fill(isEnded ? Color.textSecondary : Color.success)
                    .frame(width: proxy.size.width * max(0, min(1, fraction)))
            }
        }
        .frame(height: 6)
        .requestMotion(value: fraction)
        .requestMotion(value: isEnded)
        .accessibilityHidden(true)
    }
}
