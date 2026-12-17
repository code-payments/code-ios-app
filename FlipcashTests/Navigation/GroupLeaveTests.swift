//
//  GroupLeaveTests.swift
//  FlipcashTests
//

import Foundation
import Testing
import FlipcashCore
import FlipcashStore
@testable import Flipcash

/// A leave from Group Info: one call at a time, the joined layout held through the call, and the
/// landing for each entry into Group Info.
@MainActor
@Suite("Group leave")
struct GroupLeaveTests {

    private struct Refused: Error {}

    private let group: ConversationID = .test(1)

    private func joinedPrivate(on stack: AppRouter.Stack?) -> GroupLeave.Context {
        GroupLeave.Context(isJoinedPrivate: true, originStack: stack)
    }

    /// Leaves with the context the prompt would capture from the router as it stands.
    private func leave(_ router: AppRouter, isJoinedPrivate: Bool = true) async -> GroupLeave.Outcome {
        let context = GroupLeave.Context(isJoinedPrivate: isJoinedPrivate, originStack: router.topmostStack)
        return await GroupLeave().leave(context, router: router) {}
    }

    private func expectChatList(_ router: AppRouter, origin: AppRouter.Stack, sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(router.presentedSheets.isEmpty, "no sheet stays up", sourceLocation: sourceLocation)
        #expect(router.requestedTab == .chat, sourceLocation: sourceLocation)
        #expect(router[.tips].isEmpty, "the chat tab is at its list", sourceLocation: sourceLocation)
        #expect(router[origin].isEmpty, "the stack Group Info was on is at its root", sourceLocation: sourceLocation)
    }

    // MARK: - Landing, joined private

    @Test("M1: from the chat list's chat, a joined private leave lands on the chat list")
    func landsFromChatList() async {
        let router = AppRouter()
        router.activeTabStack = .tips
        router.setPath([.tipConversation(group), .chatProfile(group, origin: .chat)], on: .tips)

        #expect(await leave(router).name == "left")

        expectChatList(router, origin: .tips)
    }

    @Test("M2: from Archived Chats, the leave skips Archived Chats and lands on the chat list")
    func landsFromArchivedChats() async {
        let router = AppRouter()
        router.activeTabStack = .tips
        router.setPath([.archivedChats, .tipConversation(group), .chatProfile(group, origin: .chat)], on: .tips)

        #expect(await leave(router).name == "left")

        expectChatList(router, origin: .tips)
    }

    @Test("M4: from a group link's Group Info, the leave lands on the chat list")
    func landsFromDeepLink() async {
        let router = AppRouter()
        router.activeTabStack = .tips
        router.setPath([.chatProfile(group, origin: .link)], on: .tips)

        #expect(await leave(router).name == "left")

        expectChatList(router, origin: .tips)
    }

    @Test("M5: from another tab's stack, the leave resets that stack and brings the chat tab forward", arguments: [
        AppRouter.Stack.balance, .you,
    ])
    func landsFromAnotherTab(stack: AppRouter.Stack) async {
        let router = AppRouter()
        router.activeTabStack = stack
        router.setPath([.archivedChats], on: .tips)
        router.setPath([.tipConversation(group), .chatProfile(group, origin: .chat)], on: stack)

        #expect(await leave(router).name == "left")

        expectChatList(router, origin: stack)
    }

    @Test("M6: from inside a sheet, the leave dismisses it, resets its stack and lands on the chat list", arguments: [
        AppRouter.SheetPresentation.give, .tips,
    ])
    func landsFromSheet(sheet: AppRouter.SheetPresentation) async {
        let router = AppRouter()
        router.activeTabStack = .balance
        router.present(sheet)
        router.setPath([.tipConversation(group), .chatProfile(group, origin: .chat)], on: sheet.stack)

        #expect(await leave(router).name == "left")

        expectChatList(router, origin: sheet.stack)
    }

    @Test("M7: from Chat B opened over Chat A, the leave lands on the chat list, not Chat A")
    func landsFromStackedChats() async {
        let router = AppRouter()
        router.activeTabStack = .tips
        router.setPath([
            .tipConversation(.test(2)),
            .tipConversation(group),
            .chatProfile(group, origin: .chat),
        ], on: .tips)

        #expect(await leave(router).name == "left")

        expectChatList(router, origin: .tips)
    }

    @Test("A switch to another tab during the call does not change where the leave lands")
    func tabSwitchDuringCallKeepsLanding() async {
        let router = AppRouter()
        router.activeTabStack = .balance
        router.setPath([.tipConversation(group), .chatProfile(group, origin: .chat)], on: .balance)
        let context = joinedPrivate(on: router.topmostStack)

        let outcome = await GroupLeave().leave(context, router: router) {
            router.activeTabStack = .you
            router.setPath([.archivedChats], on: .you)
        }

        #expect(outcome.name == "left")
        expectChatList(router, origin: .balance)
        #expect(router[.you] == AppRouter.navigationPath(.archivedChats), "the tab switched to keeps its own path")
    }

    // MARK: - Public

    @Test("A public leave unwinds its own stack alone, as shipped")
    func publicLeavePopsToRoot() async {
        let router = AppRouter()
        router.activeTabStack = .balance
        router.setPath([.archivedChats], on: .tips)
        router.setPath([.tipConversation(group), .chatProfile(group, origin: .chat)], on: .balance)

        #expect(await leave(router, isJoinedPrivate: false).name == "left")

        #expect(router[.balance].isEmpty)
        #expect(router.requestedTab == nil)
        #expect(router[.tips] == AppRouter.navigationPath(.archivedChats))
    }

    // MARK: - Failure, duplicates and the held layout

    @Test("A failed leave navigates nowhere, releases the held layout and lets the row be tapped again")
    func failureDoesNotNavigate() async {
        let router = AppRouter()
        router.activeTabStack = .tips
        router.setPath([.archivedChats, .tipConversation(group), .chatProfile(group, origin: .chat)], on: .tips)
        let before = router[.tips]
        let groupLeave = GroupLeave()

        let outcome = await groupLeave.leave(joinedPrivate(on: .tips), router: router) { throw Refused() }

        guard case .failed(let error) = outcome else {
            Issue.record("expected a failure, got \(outcome)")
            return
        }
        #expect(error is Refused)
        #expect(router[.tips] == before)
        #expect(router.requestedTab == nil)
        #expect(!groupLeave.isLeaving)
        #expect(!groupLeave.holdsJoinedLayout)
    }

    @Test("A second confirm while the call runs makes no call, and the joined layout holds after membership drops")
    func duplicateConfirmMakesOneCall() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let mock = MockConversations()
        mock.groupFeed = [Conversation(
            id: group, members: [], lastMessage: nil, lastActivity: Date(timeIntervalSince1970: 100), type: .group
        )]
        let controller = ConversationController(
            fetching: mock, membership: mock, viewerSettings: mock, messaging: mock, streaming: mock,
            contactNaming: MockDMContactNaming(),
            database: database,
            owner: .generate()!, selfUserID: UUID()
        )
        try await controller.join(conversationID: group)
        let router = AppRouter()
        router.activeTabStack = .tips
        router.setPath([.tipConversation(group), .chatProfile(group, origin: .chat)], on: .tips)
        let context = joinedPrivate(on: router.topmostStack)
        let groupLeave = GroupLeave()
        let id = group
        mock.holdLeave()

        let first = Task {
            await groupLeave.leave(context, router: router) {
                try await controller.leave(conversationID: id)
            }
        }
        try await waitUntil { mock.left.count == 1 }

        #expect(groupLeave.isLeaving)
        #expect(groupLeave.holdsJoinedLayout)
        let second = await groupLeave.leave(context, router: router) {
            try await controller.leave(conversationID: id)
        }
        #expect(second.name == "ignored")
        #expect(router[.tips].count == 2, "nothing lands while the call is pending")

        mock.releaseLeave()
        #expect(await first.value.name == "left")

        #expect(mock.left == [group])
        let chat = try #require(controller.conversation(withID: group))
        #expect(!controller.isMember(of: chat), "the controller has dropped membership")
        #expect(groupLeave.holdsJoinedLayout, "the page keeps the joined layout while it leaves the screen")
        expectChatList(router, origin: .tips)
    }

    @Test("A public leave holds no layout")
    func publicLeaveHoldsNoLayout() async {
        let groupLeave = GroupLeave()
        var heldDuringCall: Bool?

        _ = await groupLeave.leave(GroupLeave.Context(isJoinedPrivate: false, originStack: nil), router: AppRouter()) {
            heldDuringCall = groupLeave.holdsJoinedLayout
        }

        #expect(heldDuringCall == false)
    }
}

extension GroupLeave.Outcome {
    /// Names the case, so a test can compare outcomes without comparing errors.
    var name: String {
        switch self {
        case .left: "left"
        case .failed: "failed"
        case .ignored: "ignored"
        }
    }
}
