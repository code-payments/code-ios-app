//
//  PaymentRequestDraftTicketView.swift
//  FlipcashUI
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import SwiftUI
import FlipcashCore

/// The creation tray's ticket across What's It For? and New Request (nodes 15890:14991 and
/// 15890:15128), as one view: folded, the head alone with the title being typed; unfolded, the
/// whole ticket as ``PaymentRequestTicketView`` draws it.
///
/// The head's views stay put as the ticket unfolds, so the Request label, the amount and the title
/// don't crossfade or jump: only the card's bottom edge moves, uncovering the perforation and the
/// foot, which are laid out under the head all along. The fold is a plain layout change, so it
/// runs on whatever animation the host's transaction carries.
public struct PaymentRequestDraftTicketView: View {

    let headline: PaymentRequestTicket.Headline
    @Binding var title: String
    let ticket: PaymentRequestTicket?
    let isUnfolded: Bool
    let fill: Color
    let prompt: String

    @FocusState private var isFocused: Bool
    @State private var headHeight: CGFloat = 0

    /// `title` is the field's text while folded; unfolded, the ticket draws `ticket`'s title, as the
    /// sent ticket will. The field takes focus whenever the ticket folds, and keeps it, hidden, once
    /// unfolded, until its host ends editing. `prompt` is the empty field's placeholder.
    public init(
        headline: PaymentRequestTicket.Headline,
        title: Binding<String>,
        ticket: PaymentRequestTicket?,
        isUnfolded: Bool,
        fill: Color,
        prompt: String
    ) {
        self.headline = headline
        self._title = title
        self.ticket = ticket
        self.isUnfolded = isUnfolded
        self.fill = fill
        self.prompt = prompt
    }

    public var body: some View {
        TicketFold(isUnfolded: isUnfolded) {
            head
                .padding(PaymentRequestTicketView.headInsets)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { headHeight = $0 }
            if let ticket {
                Perforation()
                    .ticketElement(.rule)
                    .padding(.horizontal, PaymentRequestTicketView.notchRadius + 6)
                    .frame(height: PaymentRequestTicketView.perforationHeight)
                PaymentRequestTicketFoot(ticket: ticket, paidFaces: [], avatars: [:], onPay: nil)
                    .padding(PaymentRequestTicketView.footInsets)
                    .accessibilityHidden(!isUnfolded)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            shape.fill(fill)
        }
        .clipShape(shape)
        .accessibilityElement(children: isUnfolded ? .ignore : .contain)
        .accessibilityLabel(isUnfolded ? (ticket?.spokenText ?? "") : "")
        .accessibilityAddTraits(isUnfolded ? .isButton : [])
        .onAppear {
            if !isUnfolded { isFocused = true }
        }
        .onChange(of: isUnfolded) {
            if !isUnfolded { isFocused = true }
        }
    }

    /// The card, with its notches on the perforation's line. Folded, they fall below its bottom edge
    /// and cut nothing; they come into view as the edge passes them.
    private var shape: TicketShape {
        TicketShape(
            perforationY: headHeight > 0 ? headHeight + PaymentRequestTicketView.perforationHeight / 2 : 0,
            notchRadius: PaymentRequestTicketView.notchRadius,
            cornerRadius: ChatStyle.cardRadius
        )
    }

    /// The head as ``PaymentRequestTicketHead`` lays it out, with the field and the ticket's title in
    /// one slot.
    private var head: some View {
        VStack(alignment: .leading, spacing: 6) {
            PaymentRequestTicketTopRow(headline: headline, morph: .headline)
            if !isUnfolded || ticket?.title != nil {
                TitleSlot(showsText: isUnfolded) {
                    TextField(text: $title, axis: .vertical) {
                        Text(prompt)
                    }
                    .font(PaymentRequestTicketTopRow.titleFont)
                    .foregroundStyle(Color.textMain)
                    .lineLimit(1...2)
                    .focused($isFocused)
                    .submitLabel(.done)
                    .opacity(isUnfolded ? 0 : 1)
                    // A field that stops taking touches while it has focus resigns at once, inside
                    // SwiftUI's update with animations off, and the keyboard drops in one frame. It
                    // keeps them until the tray has dismissed the keyboard on its own animation.
                    .allowsHitTesting(!isUnfolded || isFocused)
                    .accessibilityHidden(isUnfolded)
                    .transaction(value: isUnfolded) { $0.animation = nil }

                    Text(ticket?.title ?? "")
                        .font(PaymentRequestTicketTopRow.titleFont)
                        .foregroundStyle(Color.textMain)
                        .lineLimit(2)
                        .ticketElement(.title)
                        .opacity(isUnfolded ? 1 : 0)
                        .accessibilityHidden(true)
                        .transaction(value: isUnfolded) { $0.animation = nil }
                }
            }
            if let ticket, isUnfolded, !ticket.from.isEmpty {
                Text(ticket.from)
                    .font(AppFont.default(size: 13))
                    .foregroundStyle(Color.textSecondary)
                    .ticketElement(.from)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Stacks its subviews top to bottom at the proposed width, and sizes itself to the first alone
/// when folded, to all of them when unfolded. Every subview is placed either way, so the ones
/// below the first are already laid out when the fold opens.
///
/// It doesn't animate its own size: a host's animation moves the card's edge, and a host that reads
/// the card's height reads the height it ends on.
private struct TicketFold: Layout {

    let isUnfolded: Bool

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? subviews.map { $0.sizeThatFits(.unspecified).width }.max() ?? 0
        let heights = subviews.map { $0.sizeThatFits(ProposedViewSize(width: width, height: nil)).height }
        let height = isUnfolded ? heights.reduce(0, +) : (heights.first ?? 0)
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for subview in subviews {
            let height = subview.sizeThatFits(ProposedViewSize(width: bounds.width, height: nil)).height
            subview.place(
                at: CGPoint(x: bounds.minX, y: y),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: bounds.width, height: height)
            )
            y += height
        }
    }
}

/// Lays its two subviews, the field and the title's text, over each other at the top leading
/// corner, and takes the size of the one showing: the field's while folded, the text's unfolded.
private struct TitleSlot: Layout {

    let showsText: Bool

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let index = showsText ? 1 : 0
        guard subviews.indices.contains(index) else { return .zero }
        let size = subviews[index].sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        return CGSize(width: proposal.width ?? size.width, height: size.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for subview in subviews {
            subview.place(
                at: bounds.origin,
                anchor: .topLeading,
                proposal: ProposedViewSize(width: bounds.width, height: nil)
            )
        }
    }
}
