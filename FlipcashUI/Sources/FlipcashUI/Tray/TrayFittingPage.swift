//
//  TrayFittingPage.swift
//  FlipcashUI
//

import SwiftUI

/// A tray page that sits whole between the header and the actions, and scrolls there only when it
/// is taller than the screen allows, as at accessibility sizes.
struct TrayFittingPage<Content: View>: View {

    let hasKeyboardSteps: Bool
    @ViewBuilder let content: Content

    var body: some View {
        // Keep the same layout across a keyboard tray's steps. Even one extra ULP on an
        // ordinary amount tray hides its keypad from the Dynamic Type audit.
        if hasKeyboardSteps {
            TrayPageRoom { page }
        } else {
            page
        }
    }

    private var page: some View {
        ViewThatFits(in: .vertical) {
            content
            ScrollView { content }
                .scrollBounceBehavior(.basedOnSize)
        }
    }
}

/// Offers its content a hair more height than it was given, so a page that fits but for float
/// noise in the tray's arithmetic isn't moved into a scroll view, which swaps the page's whole
/// subtree as the tray changes step.
struct TrayPageRoom: Layout {

    /// Less than a pixel at any scale, and far more than the subtraction's error.
    static let slack: CGFloat = 0.25

    /// The height a page is offered for a room `height` tall.
    static func offer(for height: CGFloat?) -> CGFloat? {
        guard let height, height.isFinite else { return height }
        return height + slack
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let page = subviews.first else { return .zero }
        let size = page.sizeThatFits(ProposedViewSize(width: proposal.width, height: Self.offer(for: proposal.height)))
        guard let height = proposal.height else { return size }
        return CGSize(width: size.width, height: min(size.height, height))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(
            at: bounds.origin,
            proposal: ProposedViewSize(width: bounds.width, height: Self.offer(for: bounds.height))
        )
    }
}
