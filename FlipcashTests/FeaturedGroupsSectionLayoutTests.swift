//
//  FeaturedGroupsSectionLayoutTests.swift
//  FlipcashTests
//

import SwiftUI
import Testing
import FlipcashCore
@testable import Flipcash

/// A featured-group row's press fill and hit area cover the space around the row, while the
/// section keeps the resting layout it had when that space sat outside the rows: 24 pt under the
/// title, 16 pt between rows, nothing under the last row.
@MainActor
@Suite("Featured groups section layout")
struct FeaturedGroupsSectionLayoutTests {

    private static let screenWidth: CGFloat = 390
    private static var rowWidth: CGFloat { screenWidth - 2 * ProfileHeaderMetrics.inset }

    @Test("A row's tappable area reaches 8 pt above and below its content")
    func rowButton_coversPaddingAboveAndBelow() throws {
        let container = try SessionContainer.makeTest(holdings: [])
        let group = Self.group(1, title: "Moony")

        let content = Self.height(of: FeaturedGroupRow(group: group) { EmptyView() }, width: Self.rowWidth, in: container)
        let button = Self.height(of: FeaturedGroupButton(group: group) {}, width: Self.rowWidth, in: container)

        #expect(FeaturedGroupsSection.rowVerticalPadding == 8)
        #expect(button == content + 2 * FeaturedGroupsSection.rowVerticalPadding)
    }

    @Test("The section keeps its resting height for any number of rows", arguments: [1, 2, 3])
    func section_keepsRestingHeight(rowCount: Int) throws {
        let container = try SessionContainer.makeTest(holdings: [])
        let groups = (1...rowCount).map { Self.group(UInt8($0), title: "Group \($0)") }

        let row = Self.height(of: FeaturedGroupRow(group: groups[0]) { EmptyView() }, width: Self.rowWidth, in: container)
        let title = Self.height(of: Text(FeaturedGroupsSection.title).font(.appTextLarge), width: Self.rowWidth, in: container)
        let section = Self.height(of: FeaturedGroupsSection(groups: groups) { _ in }, width: Self.screenWidth, in: container)

        // Separator, 24 above the title, 24 under it, the rows 16 apart, nothing under the last.
        let resting = 1 + 24 + title + 24 + CGFloat(rowCount) * row + CGFloat(rowCount - 1) * 16
        #expect(section == resting)
    }

    @Test("The empty state keeps 10 pt between the title and the empty line")
    func emptySection_keepsRestingHeight() throws {
        let container = try SessionContainer.makeTest(holdings: [])

        let title = Self.height(of: Text(FeaturedGroupsSection.title).font(.appTextLarge), width: Self.rowWidth, in: container)
        let empty = Self.height(of: Text(FeaturedGroupsSection.emptyText).font(.appTextSmall), width: Self.rowWidth, in: container)
        let section = Self.height(
            of: FeaturedGroupsSection(groups: [], showsEmptyState: true) { _ in },
            width: Self.screenWidth,
            in: container
        )

        #expect(section == 24 + title + 10 + empty)
    }

    /// The height `view` takes at `width`, with the session environment rows read.
    private static func height(of view: some View, width: CGFloat, in container: SessionContainer) -> CGFloat {
        let host = UIHostingController(rootView: view.environment(container))
        return host.sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude)).height
    }

    private static func group(_ byte: UInt8, title: String) -> Conversation {
        Conversation(
            id: ConversationID(data: Data(repeating: byte, count: 32)),
            members: [],
            lastMessage: nil,
            lastActivity: Date(timeIntervalSince1970: 0),
            type: .group,
            title: title,
            isPrivate: false
        )
    }
}
