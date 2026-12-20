//
//  TicketElement.swift
//  FlipcashUI
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import SwiftUI

/// A piece of a request ticket that the send flight carries on its own, from where the tray's
/// ticket draws it to where the thread's ticket does (node 15890:15004).
enum TicketElement: Hashable, CaseIterable {
    /// The "Request" label leading the top row.
    case label
    /// The amount, or "Closed", trailing the top row.
    case headline
    /// The title under the top row.
    case title
    /// The From line, which only a sent ticket has.
    case from
    /// The dashed perforation line.
    case rule
    /// The paid members' faces.
    case faces
    /// Who has paid, as a count.
    case status
    /// Pay, or the viewer's payment.
    case action
    /// "Collected", leading the requester's total.
    case collectedLabel
    /// The requester's total.
    case collectedTotal

    /// How far past its layout bounds the element draws: a face's check hangs off its corner.
    var overhang: CGFloat {
        self == .faces ? 3 : 1
    }
}

/// Where each tagged element of a ticket sits, for the send flight to measure.
struct TicketElementKey: PreferenceKey {
    static let defaultValue: [TicketElement: Anchor<CGRect>] = [:]

    static func reduce(value: inout [TicketElement: Anchor<CGRect>], nextValue: () -> [TicketElement: Anchor<CGRect>]) {
        value.merge(nextValue()) { _, next in next }
    }
}

extension View {
    /// Tags this view as `element`, so the send flight can find it. Nothing reads the tag otherwise.
    func ticketElement(_ element: TicketElement) -> some View {
        anchorPreference(key: TicketElementKey.self, value: .bounds) { [element: $0] }
    }
}
