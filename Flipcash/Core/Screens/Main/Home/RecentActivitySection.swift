//
//  RecentActivitySection.swift
//  Flipcash
//

import SwiftUI
import FlipcashUI
import FlipcashCore

/// The "Recent" activity preview: a short list of ``ActivityRow``s, each of which opens its own
/// entry, with a way into the full history: a tappable header, or a "See More" button under the
/// rows. Shared by the wallet (all tokens) and the currency info screen (a single token), which
/// differ only in what that control opens.
struct RecentActivitySection: View {

    let activities: [Activity]
    /// A withdrawal the feed doesn't list yet, drawn above `activities`. It has no entry to open.
    var processing: Activity? = nil
    /// The header's label: "Recent" on currency info.
    var title: String = "Recent"
    /// How each row reads: today's rows, or the Money screen's group-first rows.
    var rowStyle: ActivityRow.Style = .standard
    /// The footer button's label. When set, the header is plain text and this button opens the
    /// history; when nil, the header opens it.
    var showMoreTitle: String? = nil
    /// What VoiceOver reads for the footer button, naming where it goes.
    var showMoreAccessibilityLabel: String? = nil
    /// Whether the history holds more than `activities`; the footer button shows only then.
    var hasMore: Bool = false
    /// How far a row's press fill reaches past the section on each side: the container's margin.
    var rowBleed: CGFloat = 0
    /// Opens the full history — cross-token on the wallet, per-token on currency info.
    let onShowAll: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if showMoreTitle == nil {
                // The header is the "dive in" affordance; the rows themselves open
                // the entry they show.
                Button(action: onShowAll) {
                    HStack(spacing: 8) {
                        Text(title)
                            .font(.appTextLarge)
                            .foregroundStyle(Color.textMain)
                        Image.icon(.chevronRightMedium)
                            .iconSize(20)
                            .foregroundStyle(Color.textSecondary)
                        Spacer()
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.bottom, 4)
            } else {
                Text(title)
                    .font(.appTextLarge)
                    .foregroundStyle(Color.textMain)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.bottom, 4)
                    .accessibilityAddTraits(.isHeader)
            }

            VStack(alignment: .leading, spacing: 0) {
                if let processing {
                    ActivityRow(activity: processing, style: rowStyle, opensDetails: false)
                        .accessibilityIdentifier("recent-activity-row")
                        .transition(.identity)
                }
                ForEach(activities) { activity in
                    ActivityRow(activity: activity, style: rowStyle)
                        .accessibilityIdentifier("recent-activity-row")
                        .rowPressHighlight(.inline(bleed: rowBleed))
                        .transition(.identity)
                }
            }
            // A new row lands at the top at once, even when the caller reloads inside an animation.
            .transaction(value: activities) { $0.animation = nil }
            .transaction(value: processing) { $0.animation = nil }

            if let showMoreTitle, hasMore {
                Button(showMoreTitle, action: onShowAll)
                    .buttonStyle(.subtleCompact)
                    // The last row's own 12pt padding already sits above this, so 16pt to the
                    // row's visible content is less than 16pt of padding.
                    .padding(.top, 7)
                    .accessibilityLabel(showMoreAccessibilityLabel ?? showMoreTitle)
                    .accessibilityIdentifier("recent-activity-see-more")
            }
        }
    }
}
