//
//  InviteCardCaptureTests.swift
//  FlipcashTests
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Testing
import UIKit
import SwiftUI
@testable import Flipcash
@testable import FlipcashUI

/// Holds the Invite People sheet on the simulator with synthetic content, so the light and dark
/// sheets can be captured while the link resolves. No link is made or sent and no setting changes.
///
/// Opt-in with the Group Info captures' `GROUP_INFO_CAPTURE_DIR`. Each test writes `<scene>.phase0`
/// with the card's height, then on every `<scene>.next` moves to the next phase (link with its
/// caption, then Approve New Members) and writes that phase's height, until `<scene>.done` appears.
@MainActor
@Suite(
    "Invite card captures",
    .serialized,
    .enabled(if: GroupInfoCapture.directory != nil, "Set TEST_RUNNER_GROUP_INFO_CAPTURE_DIR to hold the sheet for capture")
)
struct InviteCardCaptureTests {

    @Test("Invite People, dark")
    func inviteDark() async throws {
        try await Self.hold("invite-dark", style: .dark)
    }

    @Test("Invite People, light")
    func inviteLight() async throws {
        try await Self.hold("invite-light", style: .light)
    }

    /// The phase on screen, and the card height measured for it.
    @Observable
    final class Stage {
        var phase = 0
        var cardHeight: CGFloat = 0
    }

    private static let link = URL(string: "https://app.flipcash.com/chat/invite/0123456789abcdef")!

    private struct Sheet: View {
        let stage: Stage
        @State private var isApproving = false

        private var pill: InviteLinkCard.Pill { stage.phase == 0 ? .loading : .link(InviteCardCaptureTests.link) }
        private var caption: String? {
            switch stage.phase {
            case 0: nil
            case 1: "0 joined · Expires Nov 3"
            default: InviteLinkCopy.plainLinkCaption
            }
        }

        var body: some View {
            Color.backgroundMain
                .ignoresSafeArea()
                .sheet(isPresented: .constant(true)) {
                    PartialSheet {
                        InviteLinkCard(
                            title: InviteLinkCopy.sheetTitle(groupName: "Red Envelope Bot"),
                            pill: pill,
                            caption: caption,
                            buttonState: .normal,
                            isApproving: $isApproving,
                            onShare: {},
                            onManageInvites: {},
                            onClose: {}
                        )
                        .fixedSize(horizontal: false, vertical: true)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { stage.cardHeight = $0 }
                    }
                }
                .onChange(of: stage.phase) { _, phase in isApproving = phase >= 2 }
        }
    }

    private static func hold(_ name: String, style: UIUserInterfaceStyle) async throws {
        let directory = try #require(GroupInfoCapture.directory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let done = directory.appendingPathComponent("\(name).done")
        let next = directory.appendingPathComponent("\(name).next")
        try? FileManager.default.removeItem(at: done)
        try? FileManager.default.removeItem(at: next)

        let stage = Stage()
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.overrideUserInterfaceStyle = style
        window.frame = scene.screen.bounds
        window.rootViewController = UIHostingController(rootView: Sheet(stage: stage))
        window.windowLevel = .alert + 1
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        func record() async throws {
            try await Task.sleep(for: .seconds(2))
            let state = #"{"scene":"\#(name)","phase":\#(stage.phase),"cardHeight":\#(stage.cardHeight)}"#
            try Data(state.utf8).write(to: directory.appendingPathComponent("\(name).phase\(stage.phase)"))
        }

        try await record()
        let hold = ProcessInfo.processInfo.environment["GROUP_INFO_CAPTURE_HOLD"].flatMap(Int.init) ?? 600
        let end = ContinuousClock.now + .seconds(hold)
        while !FileManager.default.fileExists(atPath: done.path), ContinuousClock.now < end {
            if FileManager.default.fileExists(atPath: next.path), stage.phase < 2 {
                try? FileManager.default.removeItem(at: next)
                stage.phase += 1
                try await record()
            }
            try await Task.sleep(for: .milliseconds(200))
        }
    }
}
