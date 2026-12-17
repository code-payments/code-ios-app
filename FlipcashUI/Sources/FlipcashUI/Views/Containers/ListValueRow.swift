//
//  ListValueRow.swift
//  FlipcashUI
//

import SwiftUI

/// A tappable label-and-value row: a fixed secondary label column, the value in the main colour,
/// then the row chevron, with the `ListRow` divider (Edit Profile value rows, node 15534:927). At
/// accessibility text sizes the label takes the full width and the value moves under it.
///
/// The row draws no press of its own: put `.rowPressHighlight(_:source:isEnabled:)` on it.
public struct ListValueRow: View {

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.rowPressHandler) private var pressHandler
    @Environment(\.displayScale) private var displayScale
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private let label: Text
    private let value: Text
    private let showsDivider: Bool
    private let action: () -> Void

    /// Creates a row with a localized label and a verbatim value, such as a name or a handle.
    public init<S: StringProtocol>(
        _ label: LocalizedStringKey,
        value: S,
        showsDivider: Bool = true,
        action: @escaping () -> Void
    ) {
        self.label = Text(label)
        self.value = Text(value)
        self.showsDivider = showsDivider
        self.action = action
    }

    /// Creates a row that shows both `label` and `value` verbatim, for copy that's already
    /// localized, such as a `ProfileSettingsCopy` constant.
    @_disfavoredOverload
    public init<L: StringProtocol, S: StringProtocol>(
        _ label: L,
        value: S,
        showsDivider: Bool = true,
        action: @escaping () -> Void
    ) {
        self.label = Text(label)
        self.value = Text(value)
        self.showsDivider = showsDivider
        self.action = action
    }

    public var body: some View {
        Button {
            pressHandler?()
            action()
        } label: {
            HStack(spacing: ListRowMetrics.gap) {
                if dynamicTypeSize.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: ListRowMetrics.subtitleGap) {
                        styledLabel
                            .fixedSize(horizontal: false, vertical: true)
                        styledValue
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, ListRowMetrics.verticalPadding)
                } else {
                    styledLabel
                        .frame(width: ListRowMetrics.valueLabelWidth, alignment: .leading)
                    styledValue
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                ListRowChevron()
            }
            .font(.default(size: 16, weight: .medium))
            .frame(minHeight: ListRowMetrics.minHeight)
            .overlay(alignment: .bottom) {
                if showsDivider {
                    Rectangle()
                        .fill(Color.rowSeparator)
                        .frame(height: 1 / displayScale)
                }
            }
            .padding(.horizontal, ListRowMetrics.margin)
            .contentShape(Rectangle())
        }
        .buttonStyle(ListValueRowButtonStyle())
        .opacity(isEnabled ? 1 : 0.4)
    }

    private var styledLabel: some View {
        label
            .foregroundStyle(Color.textSecondary)
    }

    private var styledValue: some View {
        value
            .foregroundStyle(Color.textMain)
            .lineLimit(1)
            .truncationMode(.tail)
    }
}

/// Explanatory text under a group of rows: footnote, secondary, wrapping, 4 below the group and
/// inset by the screen margin (Rows/Footer, node 15534:637).
public struct ListSectionFooter: View {

    private let text: Text

    /// Shows `text` verbatim, for copy built from user content such as a handle.
    public init<S: StringProtocol>(_ text: S) {
        self.text = Text(text)
    }

    /// Shows a localized footer.
    public init(_ text: LocalizedStringKey) {
        self.text = Text(text)
    }

    public var body: some View {
        text
            .font(.default(size: 13, weight: .regular))
            .foregroundStyle(Color.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, ListRowMetrics.margin)
            .padding(.top, ListRowMetrics.footerTop)
    }
}

extension ListRowMetrics {
    /// Width of a value row's label column; the value starts after it.
    public static let valueLabelWidth: CGFloat = 152
    /// Space between the last row of a group and its footer.
    public static let footerTop: CGFloat = 4
}

/// Draws the row without the system's press dim, like `ListRow`.
private struct ListValueRowButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
    }
}

#Preview {
    VStack(spacing: 0) {
        ListSectionTitle(LocalizedStringKey(ProfileSettingsCopy.You.settingsSection))
        ListRow(ProfileSettingsCopy.Page.privacy, action: {}) {
            ListRowIcon(Image.icon(.shieldCheck))
        } trailing: {
            ListRowChevron()
        }
        ListValueRow(ProfileSettingsCopy.EditProfile.name, value: "Ted Livingston") {}
        ListValueRow(ProfileSettingsCopy.EditProfile.username, value: "@ted", showsDivider: false) {}
        ListSectionFooter(ProfileSettingsCopy.EditProfile.profileLinkFooter(handle: "ted"))
        ListValueRow(ProfileSettingsCopy.EditProfile.minimumToChat, value: "$1.00", showsDivider: false) {}
        ListSectionFooter(ProfileSettingsCopy.EditProfile.minimumFooter)
    }
    .background(Color.backgroundMain)
}
