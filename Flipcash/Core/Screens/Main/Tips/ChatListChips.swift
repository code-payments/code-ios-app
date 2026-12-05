//
//  ChatListChips.swift
//  Flipcash
//

import SwiftUI
import FlipcashCore
import FlipcashUI

/// The Chats tab's chip filters. The selection lives in the screen's `@State` and is never
/// persisted: every cold start opens on `.all`.
enum ChatListFilter: Hashable {
    case all
    case unread
    case dms

    /// The chips the row shows, in order.
    static let chips: [ChatListFilter] = [.all, .unread, .dms]

    var title: String {
        switch self {
        case .all: "All"
        case .unread: "Unread"
        case .dms: "DMs"
        }
    }

    func ids<ID>(in projection: ChatListProjection<ID>) -> [ID] {
        switch self {
        case .all: projection.main
        case .unread: projection.unreadChip
        case .dms: projection.dmsChip
        }
    }

    /// The number a chip shows: unread chats inside its filter, or nothing when zero. `All` shows
    /// none because the tab badge already shows that number.
    func badge<ID>(in projection: ChatListProjection<ID>) -> Int? {
        let count: Int = switch self {
        case .all: 0
        case .unread: projection.unreadChipCount
        case .dms: projection.dmsChipCount
        }
        return count > 0 ? count : nil
    }

    /// The one-line empty state for a filter with no chats. `.all` only reaches this when every
    /// chat is archived.
    var emptyMessage: String {
        switch self {
        case .all: "All your chats are archived"
        case .unread: "No unread chats"
        case .dms: "No DMs"
        }
    }
}

struct ChatListChips: View {

    @Binding var selection: ChatListFilter
    let projection: ChatListProjection<ConversationID>

    var body: some View {
        HStack(spacing: 8) {
            ForEach(ChatListFilter.chips, id: \.self) { filter in
                Button {
                    selection = filter
                } label: {
                    HStack(spacing: 4) {
                        Text(filter.title)
                        if let count = filter.badge(in: projection) {
                            Text("\(count)")
                        }
                    }
                }
                .buttonStyle(.selectableChip(isSelected: selection == filter))
                .accessibilityAddTraits(selection == filter ? .isSelected : [])
                .accessibilityIdentifier("chat-filter-\(filter.title.lowercased())")
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
        .sensoryFeedback(.selection, trigger: selection)
    }
}
