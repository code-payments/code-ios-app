//
//  GroupInfoCaptureTests.swift
//  FlipcashTests
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Testing
import UIKit
import SwiftUI
import FlipcashStore
@testable import FlipcashCore
@testable import Flipcash
@testable import FlipcashUI

/// Holds the real Group Info screen on the simulator, seeded with a fixed five-person private group,
/// so a full-device screenshot can be compared with the design frames (node 14847:6754).
///
/// Opt-in: runs only when `GROUP_INFO_CAPTURE_DIR` is set (`TEST_RUNNER_GROUP_INFO_CAPTURE_DIR=<dir>`
/// through xcodebuild). Each test mounts its scene, writes `<scene>.ready` into that directory, and
/// keeps the screen up until `<scene>.done` appears there or the timeout passes. Nothing here talks to
/// a real account: the session is a throwaway one on a temporary database.
@MainActor
@Suite(
    "Group info captures",
    .serialized,
    .enabled(if: GroupInfoCapture.directory != nil, "Set TEST_RUNNER_GROUP_INFO_CAPTURE_DIR to hold the screens for capture")
)
struct GroupInfoCaptureTests {

    @Test("Joined private group, host")
    func host() async throws {
        try await GroupInfoCapture.hold("host", viewer: .host)
    }

    @Test("Joined private group, member")
    func member() async throws {
        try await GroupInfoCapture.hold("member", viewer: .member)
    }

    @Test("Joined private group, member without invite permission")
    func memberNoInvite() async throws {
        try await GroupInfoCapture.hold("member-no-invite", viewer: .member, canInvite: false)
    }

    @Test("Joined private group, member, the server counting more members than are known")
    func memberPartialRoster() async throws {
        try await GroupInfoCapture.hold("member-partial", viewer: .member, unlistedMembers: 4)
    }

    @Test("Joined private group, member, light mode")
    func memberLight() async throws {
        try await GroupInfoCapture.hold("member-light", viewer: .member, style: .light)
    }

    @Test("Joined private group, host, a roster longer than the screen")
    func hostLong() async throws {
        try await GroupInfoCapture.hold("host-long", viewer: .host, extraMembers: 12)
    }

    @Test("Joined private group, host, muted until a time")
    func hostMuted() async throws {
        try await GroupInfoCapture.hold("host-muted", viewer: .host, mute: .until(GroupInfoCapture.muteDeadline))
    }

    @Test("Joined private group, member, muted always")
    func memberMutedAlways() async throws {
        try await GroupInfoCapture.hold("member-muted-always", viewer: .member, mute: .forever)
    }

    @Test("Joined private group, host, light mode")
    func hostLight() async throws {
        try await GroupInfoCapture.hold("host-light", viewer: .host, style: .light)
    }

    @Test("Joined private group, host, the mute stepping through its states on each `.next` marker")
    func hostMuteCycle() async throws {
        try await GroupInfoCapture.hold(
            "host-mute-cycle",
            viewer: .host,
            muteCycle: [.until(GroupInfoCapture.muteDeadline), .forever, nil]
        )
    }

    @Test("Private group, outsider")
    func outsider() async throws {
        try await GroupInfoCapture.hold("outsider", viewer: .outsider)
    }

    @Test("Public group, member")
    func publicMember() async throws {
        try await GroupInfoCapture.hold("public-member", viewer: .member, isPrivate: false)
    }
}

/// Seeds, mounts and holds one Group Info scene for ``GroupInfoCaptureTests``.
@MainActor
enum GroupInfoCapture {

    /// Who views the group.
    enum Viewer {
        /// The creator, Ted, who may edit, invite and moderate.
        case host
        /// Chip, who may invite but not edit or moderate.
        case member
        /// Someone outside the group.
        case outsider
    }

    /// Where the markers go, or `nil` when the suite isn't requested.
    nonisolated static var directory: URL? {
        ProcessInfo.processInfo.environment["GROUP_INFO_CAPTURE_DIR"].map { URL(fileURLWithPath: $0) }
    }

    /// The muted fixture's deadline: today at 5:56 PM local, or tomorrow's once that has passed.
    static var muteDeadline: Date {
        let calendar = Calendar.current
        let today = calendar.date(bySettingHour: 17, minute: 56, second: 0, of: .now) ?? .now
        return today > .now ? today : calendar.date(byAdding: .day, value: 1, to: today) ?? today
    }

    /// How long a scene waits for its `.done` marker: `GROUP_INFO_CAPTURE_HOLD` seconds, or ten minutes.
    private static var timeout: Duration {
        .seconds(ProcessInfo.processInfo.environment["GROUP_INFO_CAPTURE_HOLD"].flatMap(Int.init) ?? 600)
    }

    static let groupID = ConversationID(data: Data(repeating: 0x47, count: 32))
    static let ted = UUID(uuidString: "00000000-0000-4000-8000-00000000000A")!
    static let red = UUID(uuidString: "00000000-0000-4000-8000-00000000000B")!
    static let chip = UUID(uuidString: "00000000-0000-4000-8000-00000000000C")!
    static let brandon = UUID(uuidString: "00000000-0000-4000-8000-00000000000D")!
    static let neil = UUID(uuidString: "00000000-0000-4000-8000-00000000000E")!
    static let stranger = UUID(uuidString: "00000000-0000-4000-8000-00000000000F")!

    private static let people: [(UUID, String)] = [
        (ted, "Ted Livingston"), (red, "Red"), (chip, "Chip"), (brandon, "Brandon"), (neil, "Neil"),
    ]

    /// Mounts the scene, writes `<name>.ready`, and waits for `<name>.done`.
    static func hold(
        _ name: String,
        viewer: Viewer,
        mute: ConversationMuteState? = nil,
        isPrivate: Bool = true,
        canInvite: Bool = true,
        extraMembers: Int = 0,
        unlistedMembers: Int = 0,
        style: UIUserInterfaceStyle = .dark,
        muteCycle: [ConversationMuteState?] = []
    ) async throws {
        let directory = try #require(directory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let done = directory.appendingPathComponent("\(name).done")
        try? FileManager.default.removeItem(at: done)

        let selfID: UUID = switch viewer {
        case .host: ted
        case .member: chip
        case .outsider: stranger
        }
        let isMember = viewer != .outsider
        let extras: [(UUID, String)] = (0..<extraMembers).map { index in
            (UUID(uuidString: String(format: "00000000-0000-4000-8000-0000000001%02X", index))!, "Guest \(index + 1)")
        }
        let everyone = people + extras

        let container = try SessionContainer.makeTest(holdings: [], userID: selfID) { database in
            let conversation = Conversation(
                id: groupID,
                members: everyone.map { ConversationMember(userID: $0.0, displayName: $0.1) },
                lastMessage: nil,
                lastActivity: Date(timeIntervalSince1970: 1_800_000_000),
                type: .group,
                title: "Red Envelope Bot",
                rosterSummary: ConversationRosterSummary(memberCount: UInt64(everyone.count + unlistedMembers), version: 1),
                viewerState: ConversationViewerState(
                    mute: mute,
                    canEdit: viewer == .host,
                    canSilence: viewer == .host,
                    canBan: viewer == .host,
                    canInvite: isMember && canInvite
                ),
                creator: ted,
                useE2Ee: isPrivate,
                isPrivate: isPrivate
            )
            _ = try database.upsertConversation(conversation)
            try database.setGroupMembership(isMember, for: groupID)
            // Newest first is the order the known-members fallback lists senders in.
            let senders = [red, chip, brandon, neil] + extras.map(\.0)
            try database.upsertConversationMessages(
                senders.enumerated().map { index, sender in
                    ConversationMessage(
                        id: MessageID(value: UInt64(100 - index)),
                        senderID: sender,
                        content: .text("Hi"),
                        date: Date(timeIntervalSince1970: 1_800_000_000 - Double(index)),
                        unreadSeq: 0
                    )
                },
                conversationID: groupID
            )
        }

        let controller = container.conversationController
        let deadline = ContinuousClock.now + .seconds(10)
        while controller.conversation(withID: groupID) == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        let seeded = try #require(controller.conversation(withID: groupID))
        #expect(seeded.isPrivate == isPrivate)
        #expect(controller.isMember(of: seeded) == isMember)
        #expect(seeded.canEdit == (viewer == .host))

        let host = UIHostingController(
            rootView: CaptureStack(conversationID: groupID)
                .environment(CaptureBetaFlags() as BetaFlags)
                .injectingEnvironment(from: container)
                .injectingEnvironment(from: Container.mock)
        )
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.overrideUserInterfaceStyle = style
        window.frame = scene.screen.bounds
        window.rootViewController = host
        window.windowLevel = .alert + 1
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        try await Task.sleep(for: .seconds(2))
        let state = """
        {"scene":"\(name)","viewer":"\(viewer)","selfID":"\(selfID)","bounds":"\(scene.screen.bounds.size)",\
        "muteDeadline":"\(mute == nil ? "" : muteDeadline.formatted(date: .omitted, time: .shortened))","wall":"\(Date.now)"}
        """
        try Data(state.utf8).write(to: directory.appendingPathComponent("\(name).ready"))

        // Each `<name>.next` seats the cycle's next mute locally, as a streamed viewer state would,
        // so the button's transitions can be recorded with no server.
        let next = directory.appendingPathComponent("\(name).next")
        try? FileManager.default.removeItem(at: next)
        var cycle = muteCycle.makeIterator()
        var version: UInt64 = 1
        let end = ContinuousClock.now + timeout
        while !FileManager.default.fileExists(atPath: done.path), ContinuousClock.now < end {
            if FileManager.default.fileExists(atPath: next.path) {
                try? FileManager.default.removeItem(at: next)
                if let mute = cycle.next() {
                    version += 1
                    let current = try #require(controller.conversation(withID: groupID)?.viewerState)
                    let viewerState = ConversationViewerState(
                        mute: mute,
                        canEdit: current.canEdit,
                        version: version,
                        silence: current.silence,
                        canSilence: current.canSilence,
                        canBan: current.canBan,
                        canInvite: current.canInvite,
                        canPin: current.canPin,
                        archive: current.archive
                    )
                    controller.store.applyViewerStateChanged(viewerState, in: groupID)
                }
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        try? FileManager.default.removeItem(at: directory.appendingPathComponent("\(name).ready"))
    }
}

/// A chat stack with Group Info pushed on it, so the back button draws as it does in the app and
/// the page's own pushes land on the router's stack.
private struct CaptureStack: View {

    let conversationID: ConversationID
    @Environment(AppRouter.self) private var router

    var body: some View {
        @Bindable var router = router
        NavigationStack(path: $router[.balance]) {
            Color.backgroundMain
                .ignoresSafeArea()
                .appRouterDestinations()
        }
        .onAppear {
            router.activeTabStack = .balance
            if router[.balance].isEmpty {
                router.push(.chatProfile(conversationID, origin: .chat))
            }
        }
    }
}

/// Shipped flags only, so what an earlier run left on the simulator doesn't change the screen.
private final class CaptureBetaFlags: BetaFlags {
    override func hasEnabled(_ option: Option) -> Bool {
        option.availability == .shipped
    }
}
