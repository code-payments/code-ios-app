//
//  MemberSheetRouteTests.swift
//  FlipcashTests
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import SwiftUI
import Testing
import UIKit
import FlipcashCore
@testable import Flipcash

/// T17: `.memberSheet`, the modifier the Members list row and the group info member grid attach,
/// presents the shipped member sheet, not the tray. The host here attaches it directly; the two
/// screens themselves are not loaded.
@MainActor
@Suite("Member sheet route", .serialized)
struct MemberSheetRouteTests {

    private let groupID = ConversationID.test(1)
    private let member = UserID()

    @Test("`.memberSheet` presents the shipped sheet with no tray element, and View Profile pushes the member's profile")
    func memberSheet_opensShippedSheet() async throws {
        let container = try SessionContainer.makeTest(holdings: [])
        // `push` lands on the active tab's stack, and a fresh router has none.
        container.appRouter.activeTabStack = .balance
        let target = MemberSheetTarget(conversationID: groupID, userID: member)
        let window = try host(
            MemberSheetHost(initial: target)
                .injectingEnvironment(from: container)
                .injectingEnvironment(from: Container.mock)
        )
        defer { window.isHidden = true }

        let viewProfile = try #require(try await waitForElement(identified: "member-sheet-view-profile", in: window))
        let trayElements = elements(under: window).compactMap(identifier(of:)).filter { $0.hasPrefix("member-tray-") }
        #expect(trayElements.isEmpty, "The member sheet route drew the tray: \(trayElements)")

        #expect(viewProfile.accessibilityActivate())
        var expected = NavigationPath()
        expected.append(AppRouter.Destination.userProfile(member, origin: .groupMember(groupID)))
        try await waitUntil(timeout: .seconds(10)) { container.appRouter[.balance] == expected }
    }

    // MARK: - Hosting -

    private func host(_ view: some View) throws -> UIWindow {
        UIAccessibility.enableForHostedTests()
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        window.rootViewController = UIHostingController(rootView: view)
        window.makeKeyAndVisible()
        return window
    }

    private func waitForElement(identified id: String, in window: UIWindow) async throws -> NSObject? {
        var found: NSObject?
        do {
            try await waitUntil(timeout: .seconds(10)) {
                window.layoutIfNeeded()
                found = elements(under: window).first { identifier(of: $0) == id }
                return found != nil
            }
        } catch {
            Issue.record("No \(id); on screen: \(elements(under: window).compactMap(identifier(of:))), \(UIAccessibility.hostedTestsState)")
        }
        return found
    }

    private func elements(under object: NSObject) -> [NSObject] {
        func walk(_ object: NSObject, depth: Int) -> [NSObject] {
            guard depth < 40 else { return [] }
            if let view = object as? UIView, view.isHidden || view.alpha <= 0.01 { return [] }
            var found: [NSObject] = []
            if object.isAccessibilityElement { found.append(object) }
            for case let element as NSObject in object.accessibilityElements ?? [] {
                found += walk(element, depth: depth + 1)
            }
            if let view = object as? UIView {
                for subview in view.subviews { found += walk(subview, depth: depth + 1) }
            }
            return found
        }
        return walk(object, depth: 0)
    }

    private func identifier(of element: NSObject) -> String? {
        if let identified = element as? UIAccessibilityIdentification {
            return identified.accessibilityIdentifier
        }
        guard element.responds(to: NSSelectorFromString("accessibilityIdentifier")) else { return nil }
        return element.value(forKey: "accessibilityIdentifier") as? String
    }
}

/// Sets the target once it is on screen, as a row tap does, through the same `.memberSheet` the
/// Members list and group info attach.
private struct MemberSheetHost: View {
    let initial: MemberSheetTarget
    @State private var target: MemberSheetTarget?

    var body: some View {
        Color.clear
            .memberSheet($target)
            .task { target = initial }
    }
}
