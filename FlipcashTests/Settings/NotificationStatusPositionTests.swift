//
//  NotificationStatusPositionTests.swift
//  FlipcashTests
//

import SwiftUI
import Testing
import FlipcashCore
import FlipcashUI
@testable import Flipcash

@MainActor
@Suite(.serialized)
struct NotificationStatusPositionTests {
    @Test("Registration failing after reveal keeps all three actions still", arguments: [DynamicTypeSize.large, .accessibility5])
    func lateFailure(size: DynamicTypeSize) async throws {
        for scenario in ["folded", "expanded", "denied"] {
            let denied = scenario == "denied"
            let host = Host(size: size)
            defer { host.close() }
            func page(_ registration: NotificationStatus.Registration) -> NotificationStatus.Page {
                NotificationStatus.evaluate(
                    snapshot: .init(authorization: denied ? .denied : .authorized),
                    registration: registration, saved: nil, now: .distantPast
                )
            }
            host.show(page(.checking), awaiting: !denied)
            try await host.settle()
            if scenario == "expanded" {
                host.show(page(.checking), awaiting: true, expanded: true)
                try await host.settleExpansion()
            }
            let before = try host.actions()
            let failed = page(.finished(.transport))
            host.show(failed, awaiting: false, expanded: scenario == "expanded")
            try await Task.sleep(for: .milliseconds(80))
            let during = try host.actions()
            try await host.settle()
            let after = try host.actions()
            print("POSITIONS \(size) \(scenario) before \(before) during \(during) after \(after)")
            #expect(before == during)
            #expect(before == after)
            let footer = try #require(NotificationStatusLayout.footer(page: failed))
            let caption = try #require(host.matching(footer).first)
            let registration = host.matching("Registered for Push")
            let retries = host.matching("Try Again")
            #expect(registration.count == 1)
            #expect(retries.count == 1)
            #expect(try #require(registration.first).minY >= caption.maxY)
            #expect(try #require(retries.first).minY >= caption.maxY)
            #expect(host.matching("Notifications Allowed").count == (scenario == "folded" ? 0 : 1))
            #expect(host.matching(failed.summary.title).count == 1)
            if denied {
                #expect(try #require(host.matching("Turn On").first).maxY <= before[0].minY)
            }
        }
    }

    @Test("A failure already known at reveal stays above Manage")
    func knownFailure() async throws {
        let host = Host(size: .large)
        defer { host.close() }
        let page = NotificationStatus.evaluate(
            snapshot: .init(authorization: .authorized), registration: .finished(.transport),
            saved: nil, now: .distantPast
        )
        host.show(page, awaiting: false)
        try await host.settle()
        let retry = try #require(host.matching("Try Again").first)
        #expect(try retry.maxY <= host.actions()[0].minY)
    }
}

@MainActor
private final class Host {
    private let window: UIWindow
    private let size: DynamicTypeSize
    private let controller = UIHostingController(rootView: AnyView(EmptyView()))

    init(size: DynamicTypeSize) {
        UIAccessibility.enableForHostedTests()
        self.size = size
        let frame = CGRect(x: 0, y: 0, width: 402, height: 4000)
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
            window = UIWindow(windowScene: scene)
            window.frame = frame
        } else {
            window = UIWindow(frame: frame)
        }
        window.rootViewController = controller
        window.isHidden = false
    }

    func close() {
        window.isHidden = true
        window.rootViewController = nil
    }

    func show(_ page: NotificationStatus.Page, awaiting: Bool, expanded: Bool = false) {
        controller.rootView = AnyView(NotificationStatusContent(
            page: page, isExpanded: expanded, isTestSent: false, isSendingTest: false,
            canShareReport: true, isAwaitingFirstResult: awaiting
        ).dynamicTypeSize(size))
        window.layoutIfNeeded()
    }

    func settle() async throws {
        try await Task.sleep(for: .milliseconds(600))
        window.layoutIfNeeded()
    }

    // The disclosure spring can still be moving at 600 ms. Wait for the user's expansion
    // to finish before attributing any further movement to the registration result.
    func settleExpansion() async throws {
        try await settle()
        var previous = try actions()
        for _ in 0..<30 {
            try await Task.sleep(for: .milliseconds(100))
            let current = try actions()
            if current == previous { return }
            previous = current
        }
        Issue.record("The disclosure did not settle")
    }

    func actions() throws -> [CGRect] {
        try [ProfileSettingsCopy.Settings.manageInSystemSettings, "Send Test Notification", "Share Report"].map {
            let frame = try #require(matching($0).first)
            #expect(!frame.isEmpty)
            return frame
        }
    }

    func matching(_ label: String) -> [CGRect] {
        var stack: [NSObject] = [window]
        var seen = Set<ObjectIdentifier>()
        var frames = [CGRect]()
        while let node = stack.popLast() {
            guard seen.insert(ObjectIdentifier(node)).inserted else { continue }
            if node.isAccessibilityElement, node.accessibilityLabel?.contains(label) == true {
                frames.append(node.accessibilityFrame)
            }
            if let view = node as? UIView { stack.append(contentsOf: view.subviews) }
            let count = node.accessibilityElementCount()
            if count != NSNotFound && count > 0 {
                for index in 0..<count {
                    if let child = node.accessibilityElement(at: index) as? NSObject { stack.append(child) }
                }
            }
        }
        return frames
    }
}
