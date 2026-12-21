//
//  TrayFittingPageTests.swift
//  FlipcashTests
//

import SwiftUI
import Testing
@testable import FlipcashUI

@MainActor
@Suite("Tray fitting page", .serialized)
struct TrayFittingPageTests {

    /// The title page's measured height and the room its tray offered it, which float subtraction
    /// left one ULP short (logged on the What's It For? step).
    static let titlePage: CGFloat = 85.33333333333333
    static let titleRoom: CGFloat = 85.33333333333331

    @Test("A page that fits but for float noise stays whole, with no scroll view")
    func floatNoiseFits() async throws {
        let branch = try await TrayFittingPageHost.branch(page: Self.titlePage, room: Self.titleRoom)
        #expect(branch == .whole)
    }

    @Test("A page exactly the room's height stays whole")
    func exactFits() async throws {
        let branch = try await TrayFittingPageHost.branch(page: 166.33333333333331, room: 166.33333333333331)
        #expect(branch == .whole)
    }

    @Test("The amount page at AX5 scrolls to its last row in a short tray")
    func amountPageScrolls() async throws {
        let root = TrayFittingPage(hasKeyboardSteps: false) {
            TrayPage {
                TrayAmountEntry(amount: .constant(""), currency: .usd, caption: "$1,250.00 available")
            }
        }
        .frame(width: 340, height: 300)
        .dynamicTypeSize(.accessibility5)
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: root)
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        try await waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            guard let page = TrayFittingPageHost.scrollView(in: window) else { return false }
            return page.bounds.height > 0 && page.contentSize.height > page.bounds.height
        }
        let page = try #require(TrayFittingPageHost.scrollView(in: window))
        let end = page.contentSize.height - page.bounds.height
        page.setContentOffset(CGPoint(x: 0, y: end), animated: false)
        window.layoutIfNeeded()
        #expect(abs(page.contentOffset.y - end) < 0.5)
    }

    @Test("A page a point taller than the room scrolls")
    func overflowScrolls() async throws {
        let branch = try await TrayFittingPageHost.branch(page: Self.titlePage, room: Self.titlePage - 1)
        #expect(branch == .scrolls)
    }
}

private enum TrayFittingPageBranch { case whole, scrolls }

@MainActor
private enum TrayFittingPageHost {

    /// Whether a page `page` points tall draws whole or in a scroll view in `room` points, read
    /// from the live window's views.
    static func branch(page: CGFloat, room: CGFloat) async throws -> TrayFittingPageBranch {
        let root = TrayFittingPage(hasKeyboardSteps: true) { Color.red.frame(width: 100, height: page) }
            .frame(width: 100, height: room)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        let window: UIWindow
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
            window = UIWindow(windowScene: scene)
            window.frame = CGRect(origin: .zero, size: CGSize(width: 402, height: 874))
        } else {
            window = UIWindow(frame: CGRect(origin: .zero, size: CGSize(width: 402, height: 874)))
        }
        window.rootViewController = UIHostingController(rootView: root)
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(50))
        window.layoutIfNeeded()
        return scrollView(in: window) == nil ? .whole : .scrolls
    }

    /// The live scroll view hosting the page when it exceeds its room.
    static func scrollView(in view: UIView) -> UIScrollView? {
        if let scroll = view as? UIScrollView { return scroll }
        for child in view.subviews {
            if let found = scrollView(in: child) { return found }
        }
        return nil
    }
}
