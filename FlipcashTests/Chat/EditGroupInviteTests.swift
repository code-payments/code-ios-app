//
//  EditGroupInviteTests.swift
//  FlipcashTests
//

import SwiftUI
import Testing
import UIKit
import FlipcashCore
@testable import Flipcash

@MainActor
@Suite("Manage Invites in Edit Group", .serialized)
struct EditGroupInviteTests {

    enum Response: CaseIterable {
        case revokedBeforeDisplay, revokedBeforeTap, failed, differentCreator, lostMembership, navigatedAway, allowed
    }

    @Test("The editor checks the creator on display and again on tap", arguments: Response.allCases)
    func manageInvites(_ response: Response) async throws {
        let me = UUID()
        let id = ConversationID.test(1)
        func chat(canInvite: Bool = true, creator: UserID? = nil) -> Conversation {
            Conversation(
                id: id, members: [ConversationMember(userID: me, displayName: "Host")],
                lastMessage: nil, lastActivity: .now, type: .group, title: "Group",
                viewerState: ConversationViewerState(canEdit: true, canInvite: canInvite),
                creator: creator ?? me, isPrivate: true
            )
        }

        let container = try SessionContainer.makeTest(holdings: [], userID: me)
        let router = container.appRouter
        router.activeTabStack = .balance
        router.push(.editGroup(id))
        let mock = MockConversations()
        let controller = ConversationController(
            fetching: mock, membership: mock, viewerSettings: mock, messaging: mock, streaming: mock,
            contactNaming: MockDMContactNaming(), database: container.database, owner: .generate()!, selfUserID: me
        )
        controller.store.mergeGroupFeed([chat()])
        var checks = 0
        mock.getChatHandler = { @MainActor requested in
            #expect(requested == id)
            checks += 1
            if response == .revokedBeforeDisplay { return chat(canInvite: false) }
            if checks == 1 { return chat() }
            switch response {
            case .revokedBeforeDisplay, .revokedBeforeTap: return chat(canInvite: false)
            case .failed: throw CancellationError()
            case .differentCreator: return chat(creator: UUID())
            case .lostMembership: controller.store.setMembership(false, in: id)
            case .navigatedAway: router.push(.editGroupName(id))
            case .allowed: break
            }
            return chat()
        }
        defer { mock.getChatHandler = nil }

        UIAccessibility.enableForHostedTests()
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: EditGroupScreen(conversationID: id)
            .environment(controller)
            .injectingEnvironment(from: container)
            .injectingEnvironment(from: Container.mock))
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        func manageRow() -> NSObject? { element("Manage Invites", in: window) }
        try await waitUntil(timeout: .seconds(5)) { element("Name", in: window) != nil }
        if response == .revokedBeforeDisplay {
            try await waitUntil(timeout: .seconds(5)) { checks > 0 || manageRow() != nil }
            #expect(manageRow() == nil)
            #expect(checks == 1)
            return
        }
        try await waitUntil(timeout: .seconds(5)) { manageRow() != nil }
        let row = try #require(manageRow())
        #expect(row.accessibilityActivate())
        try await waitUntil(timeout: .seconds(5)) { router[.balance].count > 1 || manageRow() == nil }
        #expect(checks == 2)
        var expected = NavigationPath()
        expected.append(AppRouter.Destination.editGroup(id))
        switch response {
        case .allowed: expected.append(AppRouter.Destination.inviteLinks(id))
        case .navigatedAway: expected.append(AppRouter.Destination.editGroupName(id))
        case .revokedBeforeDisplay, .revokedBeforeTap, .failed, .differentCreator, .lostMembership:
            #expect(manageRow() == nil)
        }
        #expect(router[.balance] == expected)
        #expect(controller.conversation(withID: id)?.canEdit == true)
    }

    private func element(_ label: String, in root: NSObject) -> NSObject? {
        var nodes = [root]
        while let node = nodes.popLast() {
            if node.isAccessibilityElement, node.accessibilityLabel?.hasPrefix(label) == true { return node }
            if let view = node as? UIView { nodes.append(contentsOf: view.subviews) }
            let count = node.accessibilityElementCount()
            if count != NSNotFound, count > 0 {
                for index in 0..<count {
                    if let child = node.accessibilityElement(at: index) as? NSObject { nodes.append(child) }
                }
            }
        }
        return nil
    }
}
