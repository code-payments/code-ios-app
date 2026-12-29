//
//  LargeTextSnapshotTests.swift
//  FlipcashTests
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Testing
import UIKit
import SwiftUI
import SnapshotTesting
import Kingfisher
@testable import FlipcashCore
@testable import Flipcash
@testable import FlipcashUI

/// The redesign's controls and main screens, each recorded at the default text size, xxxLarge and AX5.
///
/// Opt-in: the suite runs only when `FLIPCASH_SNAPSHOTS` is set (`TEST_RUNNER_FLIPCASH_SNAPSHOTS=1`
/// through xcodebuild), because baselines are recorded on CI's Xcode and runtime and another SDK
/// can draw them a pixel apart. Baselines live in `FlipcashSnapshots/LargeText`, outside this
/// synchronized group so they don't ship in the test bundle.
@MainActor
@Suite(
    "Large-text snapshots",
    .serialized,
    .enabled(if: LargeTextSnapshot.isRequested, "Set TEST_RUNNER_FLIPCASH_SNAPSHOTS=1 to compare against FlipcashSnapshots/LargeText")
)
struct LargeTextSnapshotTests {

    @Test("Capsule buttons", arguments: SnapshotTextSize.allCases)
    func buttons(_ size: SnapshotTextSize) {
        LargeTextSnapshot.assert(
            VStack(spacing: 16) {
                Button("Add Money") {}.buttonStyle(.filled)
                Button("Not Now") {}.buttonStyle(.subtle)
                Button("Learn More") {}.buttonStyle(.textLink)
            }
            .padding(20),
            named: "buttons", size: size
        )
    }

    @Test("List rows", arguments: SnapshotTextSize.allCases)
    func listRows(_ size: SnapshotTextSize) {
        LargeTextSnapshot.assert(
            VStack(spacing: 0) {
                ListRow("Access Key", action: {}) {
                    ListRowIcon(Image.icon(.key1))
                } trailing: {
                    ListRowChevron()
                }
                ListRow("Trusted Websites", subtitle: "3 websites can request payments", action: {}) {
                    ListRowIcon(Image.icon(.globe))
                } trailing: {
                    ListRowChevron()
                }
                ListRow("Delete Account", tone: .destructive, showsDivider: false, action: {}) {
                    ListRowIcon(Image.icon(.trashCan))
                } trailing: {
                    EmptyView()
                }
            }
            .padding(.horizontal, 20),
            named: "list-rows", size: size
        )
    }

    /// The tray's sheet surface comes from its presentation, so only the content and action bar draw here.
    @Test("Tray content and actions", arguments: SnapshotTextSize.allCases)
    func tray(_ size: SnapshotTextSize) {
        LargeTextSnapshot.assert(
            Tray(
                title: "Remove this group?",
                message: "You'll stop seeing its messages. Anyone in the group can add you back.",
                icon: .central(.trashCan),
                style: .error,
                actions: [
                    TrayAction("Cancel", role: .secondary) {},
                    TrayAction("Remove", role: .destructive) {},
                ]
            ),
            named: "tray", size: size
        )
    }

    // MARK: - Member tray -

    /// A member with no photo: the initials avatar, name, handle and Message.
    @Test("Member tray, initials", arguments: SnapshotTextSize.allCases)
    func memberTrayInitials(_ size: SnapshotTextSize) {
        LargeTextSnapshot.assert(
            MemberTraySnapshotFixture.tray(name: "Verify B", handle: "@verifyb", action: TrayAction("Message") {}),
            named: "member-tray-initials", size: size, frame: .fitting
        )
    }

    /// A member with a photo, so the whole 88 pt circle shows whether the stack clips the top.
    @Test("Member tray, photo", arguments: SnapshotTextSize.allCases)
    func memberTrayPhoto(_ size: SnapshotTextSize) {
        LargeTextSnapshot.assert(
            MemberTraySnapshotFixture.tray(
                name: "Verify B", handle: "@verifyb", action: TrayAction("Message") {},
                imageData: MemberTraySnapshotFixture.photo()
            ),
            named: "member-tray-photo", size: size, frame: .fitting
        )
    }

    /// A host's view of a restricted member the roster can't find: the status and note lines.
    @Test("Member tray, host status and note", arguments: SnapshotTextSize.allCases)
    func memberTrayHost(_ size: SnapshotTextSize) {
        LargeTextSnapshot.assert(
            MemberTraySnapshotFixture.tray(
                name: "Verify B", handle: "@verifyb",
                status: "Restricted · 6h 12m left",
                note: GroupModerationCopy.notInGroup(firstName: "Verify"),
                action: TrayAction("Message") {}
            ),
            named: "member-tray-host", size: size, frame: .fitting
        )
    }

    /// A blocked member: the one capsule reads View Profile, at the same height as Message.
    @Test("Member tray, blocked", arguments: SnapshotTextSize.allCases)
    func memberTrayBlocked(_ size: SnapshotTextSize) {
        LargeTextSnapshot.assert(
            MemberTraySnapshotFixture.tray(name: "Verify B", handle: "@verifyb", action: TrayAction("View Profile") {}),
            named: "member-tray-blocked", size: size, frame: .fitting
        )
    }

    @Test("Swipe to send", arguments: SnapshotTextSize.allCases)
    func swipe(_ size: SnapshotTextSize) {
        LargeTextSnapshot.assert(
            SwipeControl(text: "Swipe to Send", action: {})
                .padding(20),
            named: "swipe", size: size
        )
    }

    @Test("Empty state", arguments: SnapshotTextSize.allCases)
    func emptyState(_ size: SnapshotTextSize) {
        LargeTextSnapshot.assert(
            EmptyStateMessage("No groups yet", message: "Groups you join or start show up here.")
                .padding(20),
            named: "empty-state", size: size
        )
    }

    /// The free tray's buttons and the paid tray's fee line and Swipe to Invite, which must fit at AX5.
    @Test("Mention invite tray", arguments: ["free", "paid"], SnapshotTextSize.allCases)
    func mentionInvite(_ scenarioName: String, _ size: SnapshotTextSize) async throws {
        let scenario = try #require(MentionInviteSandbox.Scenario(rawValue: scenarioName))
        let offers = MentionInviteOffers(services: MentionInviteSandboxServices(scenario), ledger: MentionInviteLedger())
        await offers.messageSent(
            scenario.text,
            in: MentionInviteChat(id: MentionInviteSandbox.group, isGroup: true, canInvite: true)
        )
        let presented = try #require(offers.presented)
        // The chip's icon comes from the network, so a cached disc stands in for it.
        let icon = UIGraphicsImageRenderer(size: CGSize(width: 72, height: 72)).image { context in
            UIColor.systemGreen.setFill()
            context.cgContext.fillEllipse(in: CGRect(x: 0, y: 0, width: 72, height: 72))
        }
        ImageCache.default.memoryStorage.store(value: icon, forKey: MentionInviteSandbox.usdfIconURL.absoluteString)
        LargeTextSnapshot.assert(
            MentionInviteTray(offers: offers, presented: presented, onDeposit: { _ in }),
            named: "mention-invite-\(scenarioName)", size: size
        )
    }

    /// The Group Money shell, so its tab bar draws with each tab.
    @Test("Shell tabs", arguments: [HomeTab.chat, .wallet], SnapshotTextSize.allCases)
    func shell(_ tab: HomeTab, _ size: SnapshotTextSize) throws {
        let sessionContainer = try SessionContainer.makeTest(
            holdings: [SessionContainer.Holding(mint: .usdf, quarks: 100_000_000)]
        )
        sessionContainer.ratesController.configureTestRates(balanceCurrency: .usd, rates: [Rate(fx: 1, currency: .usd)])
        LargeTextSnapshot.assert(
            HomeTabView()
                .environment(SnapshotBetaFlags() as BetaFlags)
                .injectingEnvironment(from: sessionContainer)
                .injectingEnvironment(from: Container.mock),
            named: tab == .chat ? "shell-groups" : "shell-money", size: size, frame: .device,
            afterMount: { sessionContainer.appRouter.showTab(tab) }
        )
    }

    @Test("Settings screen", arguments: SnapshotTextSize.allCases)
    func settings(_ size: SnapshotTextSize) throws {
        let sessionContainer = try SessionContainer.makeTest(holdings: [])
        LargeTextSnapshot.assert(
            NavigationStack {
                DestinationView(destination: .settings)
            }
            .environment(UpdateAvailability.snapshot)
            .environment(SnapshotBetaFlags() as BetaFlags)
            .injectingEnvironment(from: sessionContainer)
            .injectingEnvironment(from: Container.mock),
            named: "settings", size: size, frame: .device
        )
    }

    @Test("Buy amount screen", arguments: SnapshotTextSize.allCases)
    func buyAmount(_ size: SnapshotTextSize) async throws {
        let sessionContainer = try SessionContainer.makeTest(
            holdings: [SessionContainer.Holding(mint: .usdf, quarks: 30_000_000)],
            limits: Limits(
                sinceDate: .now,
                fetchDate: .now,
                sendLimits: [.usd: SendLimit(
                    nextTransaction: FiatAmount(value: 1000, currency: .usd),
                    maxPerTransaction: FiatAmount(value: 1000, currency: .usd),
                    maxPerDay: FiatAmount(value: 1000, currency: .usd)
                )]
            )
        )
        sessionContainer.ratesController.configureTestRates(balanceCurrency: .usd, rates: [Rate(fx: 1, currency: .usd)])
        await sessionContainer.ratesController.verifiedProtoService.saveRates([.freshRate(currencyCode: "USD", rate: 1)])

        LargeTextSnapshot.assert(
            NavigationStack {
                DestinationView(destination: .buyCurrency(.jeffy))
            }
            .environment(SnapshotBetaFlags() as BetaFlags)
            .injectingEnvironment(from: sessionContainer)
            .injectingEnvironment(from: Container.mock),
            named: "buy-amount", size: size, frame: .device
        )
    }

    // MARK: - You, Edit Profile and the settings pages -

    /// You for a named account whose photo is on disk, so the avatar draws the photo with no badge or card.
    @Test("You, named with photo", arguments: SnapshotTextSize.allCases)
    func youNamed(_ size: SnapshotTextSize) async throws {
        let picture = ProfileSnapshotFixture.seedPhoto()
        defer { ProfileSnapshotFixture.removePhoto(picture) }
        let sessionContainer = try ProfileSnapshotFixture.session(picture: picture)
        await ProfileSnapshotFixture.loadPhoto(picture, into: sessionContainer)
        LargeTextSnapshot.assert(
            ProfileSnapshotFixture.page(.ownProfile, sessionContainer: sessionContainer),
            named: "profile-you-named", size: size, frame: .device
        )
    }

    /// You for a named account with no photo: the camera badge and the add-photo card show.
    @Test("You, named without photo", arguments: SnapshotTextSize.allCases)
    func youNoPhoto(_ size: SnapshotTextSize) throws {
        let sessionContainer = try ProfileSnapshotFixture.session(picture: nil)
        LargeTextSnapshot.assert(
            ProfileSnapshotFixture.page(.ownProfile, sessionContainer: sessionContainer),
            named: "profile-you-no-photo", size: size, frame: .device
        )
    }

    @Test("Edit Profile", arguments: SnapshotTextSize.allCases)
    func editProfile(_ size: SnapshotTextSize) async throws {
        let picture = ProfileSnapshotFixture.seedPhoto()
        defer { ProfileSnapshotFixture.removePhoto(picture) }
        let sessionContainer = try ProfileSnapshotFixture.session(picture: picture)
        await ProfileSnapshotFixture.loadPhoto(picture, into: sessionContainer)
        LargeTextSnapshot.assert(
            ProfileSnapshotFixture.page(.editProfile, sessionContainer: sessionContainer),
            named: "profile-edit", size: size, frame: .device
        )
    }

    @Test(
        "Settings pages",
        arguments: [AppRouter.Destination.settingsAccount, .settingsPrivacy, .settingsHelp, .settingsAdvanced],
        SnapshotTextSize.allCases
    )
    func settingsPage(_ destination: AppRouter.Destination, _ size: SnapshotTextSize) throws {
        let sessionContainer = try ProfileSnapshotFixture.session(picture: nil)
        LargeTextSnapshot.assert(
            ProfileSnapshotFixture.page(destination, sessionContainer: sessionContainer),
            named: "profile-\(destination.description.kebabCased)", size: size, frame: .device
        )
    }

    /// The Notifications page's content on a working phone.
    ///
    /// `NotificationStatusScreen` reads the simulator's notification settings and registers with
    /// the server, which differ between machines, so the page is drawn from a fixed result. The
    /// screen's own Check Again toolbar button is not part of this capture.
    @Test("Settings Notifications page", arguments: SnapshotTextSize.allCases)
    func settingsNotifications(_ size: SnapshotTextSize) {
        let page = NotificationStatus.evaluate(
            snapshot: .init(authorization: .authorized),
            registration: .finished(.ok),
            saved: nil,
            now: Date(timeIntervalSince1970: 1_800_000_000),
            locale: Locale(identifier: "en_US")
        )
        LargeTextSnapshot.assert(
            NavigationStack {
                NotificationStatusContent(
                    page: page,
                    isExpanded: false,
                    isTestSent: false,
                    isSendingTest: false,
                    canShareReport: true
                )
                .navigationTitle(ProfileSettingsCopy.Page.notifications)
                .toolbarTitleDisplayMode(.inline)
            },
            named: "profile-settings-notifications", size: size, frame: .device
        )
    }
}

/// The member tray a group transcript avatar opens, drawn on its stack with no sheet surface.
@MainActor
private enum MemberTraySnapshotFixture {

    static func tray(
        name: String,
        handle: String?,
        status: String? = nil,
        note: String? = nil,
        action: TrayAction,
        imageData: Data? = nil
    ) -> some View {
        ChatMemberTray(name: name, handle: handle, status: status, note: note, action: action) {
            ContactAvatarView(
                id: "member-tray-snapshot-\(imageData == nil ? "initials" : "photo")",
                displayName: name,
                imageData: imageData,
                size: ChatMemberTrayMetrics.avatarSize
            )
        } menu: {
            Button("Report") {}
        }
    }

    /// A generated photo with a light edge, so a clipped top shows as a flat line.
    static func photo() -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: CGSize(width: 264, height: 264), format: format).image { context in
            UIColor(red: 0.95, green: 0.75, blue: 0.35, alpha: 1).setFill()
            context.fill(CGRect(x: 0, y: 0, width: 264, height: 264))
            UIColor(red: 0.20, green: 0.45, blue: 0.75, alpha: 1).setFill()
            context.cgContext.fillEllipse(in: CGRect(x: 82, y: 48, width: 100, height: 100))
            context.cgContext.fillEllipse(in: CGRect(x: 42, y: 160, width: 180, height: 140))
        }
        return image.pngData()!
    }
}

/// The signed-in account the You, Edit Profile and settings page snapshots draw.
@MainActor
private enum ProfileSnapshotFixture {

    /// A session whose profile has a name, handle, phone and email, and `picture` as its photo.
    static func session(picture: ProfilePicture?) throws -> SessionContainer {
        let sessionContainer = try SessionContainer.makeTest(holdings: [])
        sessionContainer.session.profile = Profile(
            displayName: "Ada Lovelace",
            phone: .mock,
            email: "ada@example.com",
            profilePicture: picture,
            username: Username("ada"),
            isEmailAddressVerified: true
        )
        return sessionContainer
    }

    /// `destination` as the router draws it, in a navigation stack.
    static func page(_ destination: AppRouter.Destination, sessionContainer: SessionContainer) -> some View {
        NavigationStack {
            DestinationView(destination: destination)
        }
        .environment(UpdateAvailability.snapshot)
        .environment(SnapshotBetaFlags() as BetaFlags)
        .injectingEnvironment(from: sessionContainer)
        .injectingEnvironment(from: Container.mock)
    }

    /// Writes a generated photo to the avatar cache, where the avatar store loads it from disk
    /// without a download, and returns the picture that names it.
    static func seedPhoto() -> ProfilePicture {
        let blobID = BlobID(uuid: UUID())
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: CGSize(width: 224, height: 224), format: format).image { context in
            UIColor(red: 0.20, green: 0.45, blue: 0.75, alpha: 1).setFill()
            context.fill(CGRect(x: 0, y: 0, width: 224, height: 224))
            UIColor(red: 0.95, green: 0.75, blue: 0.35, alpha: 1).setFill()
            context.cgContext.fillEllipse(in: CGRect(x: 62, y: 40, width: 100, height: 100))
            context.cgContext.fillEllipse(in: CGRect(x: 22, y: 150, width: 180, height: 140))
        }
        BlobCache.profilePictures.write(image.pngData()!, for: blobID)
        return ProfilePicture(blobID: blobID, thumbnailBlobID: blobID)
    }

    /// Puts a seeded photo in the session's avatar store before the first frame, which the
    /// snapshot would otherwise capture ahead of the screen's own load.
    static func loadPhoto(_ picture: ProfilePicture, into sessionContainer: SessionContainer) async {
        await sessionContainer.profileAvatars.load(userID: sessionContainer.session.userID, picture: picture)
    }

    /// Removes a photo ``seedPhoto()`` wrote.
    static func removePhoto(_ picture: ProfilePicture) {
        BlobCache.profilePictures.remove(picture.thumbnailBlobID)
    }
}

private extension String {
    /// `settingsAccount` as `settings-account`, for a baseline file name.
    var kebabCased: String {
        reduce(into: "") { result, character in
            if character.isUppercase {
                result += "-" + character.lowercased()
            } else {
                result.append(character)
            }
        }
    }
}

private extension UpdateAvailability {
    /// An update checker that has never read the release manifest.
    ///
    /// The test host's own checker fetches the live manifest at launch and keeps the newest
    /// TestFlight build in `UserDefaults`, so the version card's build line would follow whatever
    /// was last published.
    static var snapshot: UpdateAvailability {
        UpdateAvailability(
            defaults: UserDefaults(suiteName: "LargeTextSnapshot.\(UUID().uuidString)")!,
            fetch: { _ in throw URLError(.notConnectedToInternet) },
            installChannel: { nil }
        )
    }
}

/// Beta flags with only the shipped options on.
///
/// `BetaFlags` reads what the app last stored on this simulator, and a signed-in UI test run
/// leaves its account's flags and developer unlock behind, so a screen drawn with the real
/// flags changes with whatever ran before it.
private final class SnapshotBetaFlags: BetaFlags {
    override func hasEnabled(_ option: Option) -> Bool {
        option.availability == .shipped
    }
    override var hasVisibleOptions: Bool { true }
    override var canSwitchAccounts: Bool { false }
    override var canViewAccountInfo: Bool { false }
}

/// A text size a snapshot is recorded at.
enum SnapshotTextSize: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case standard = "default"
    case xxxLarge
    case ax5

    /// The UIKit trait value for this size.
    var contentSizeCategory: UIContentSizeCategory {
        switch self {
        case .standard: .large
        case .xxxLarge: .extraExtraExtraLarge
        case .ax5:      .accessibilityExtraExtraExtraLarge
        }
    }

    /// The SwiftUI environment value for this size.
    var dynamicTypeSize: DynamicTypeSize {
        switch self {
        case .standard: .large
        case .xxxLarge: .xxxLarge
        case .ax5:      .accessibility5
        }
    }

    var testDescription: String { rawValue }
}

/// Renders a view in a window at a given text size and compares it with its baseline.
@MainActor
enum LargeTextSnapshot {

    /// The area a view is rendered into.
    enum Frame {
        /// The view's own height at the device width, for a single control.
        case fitting
        /// A full iPhone 17 Pro screen with its safe area, for a screen.
        case device
    }

    /// Whether this run compares snapshots; see ``LargeTextSnapshotTests``.
    nonisolated static var isRequested: Bool {
        ProcessInfo.processInfo.environment["FLIPCASH_SNAPSHOTS"] != nil
    }

    private static let width: CGFloat = 402
    private static let deviceHeight: CGFloat = 874
    private static let deviceSafeArea = UIEdgeInsets(top: 62, left: 0, bottom: 34, right: 0)

    private static let directory = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent() // Snapshots
        .deletingLastPathComponent() // FlipcashTests
        .deletingLastPathComponent() // repository root
        .appendingPathComponent("FlipcashSnapshots/LargeText")
        .path

    /// Records an issue when `view` at `size` doesn't match `FlipcashSnapshots/LargeText/<name>.<size>.png`.
    static func assert<V: View>(
        _ view: V,
        named name: String,
        size: SnapshotTextSize,
        frame: Frame = .fitting,
        afterMount: () -> Void = {},
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        let rendered = render(view, size: size, frame: frame, afterMount: afterMount)
        // Compare the image as it's stored. On CI the in-memory tray render failed the perceptual
        // check against its baseline while the PNG written from it matched the baseline.
        let image = rendered.pngData().flatMap { UIImage(data: $0, scale: rendered.scale) } ?? rendered
        let failure = verifySnapshot(
            of: image,
            as: .image(precision: 0.995, perceptualPrecision: 0.98),
            named: size.rawValue,
            snapshotDirectory: directory,
            testName: name
        )
        if let failure {
            Issue.record(Comment(rawValue: failure), sourceLocation: sourceLocation)
        }
    }

    private static func render<V: View>(_ view: V, size: SnapshotTextSize, frame: Frame, afterMount: () -> Void) -> UIImage {
        // The trait reaches UIKit-drawn text such as navigation titles; the environment reaches
        // SwiftUI directly. Reduce Motion stops the swipe shimmer, so a capture doesn't depend on
        // when it's taken.
        let root = view
            .environment(\.dynamicTypeSize, size.dynamicTypeSize)
            .environment(\._accessibilityReduceMotion, true)
        let host = UIHostingController(rootView: root)
        host.view.backgroundColor = UIColor(Color.backgroundMain)

        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let window = scene.map(UIWindow.init(windowScene:)) ?? UIWindow()
        window.overrideUserInterfaceStyle = .dark
        window.traitOverrides.preferredContentSizeCategory = size.contentSizeCategory
        window.frame = CGRect(x: 0, y: 0, width: width, height: deviceHeight)
        window.rootViewController = host
        window.makeKeyAndVisible()
        afterMount()

        // The device's own insets differ between simulators, so they're replaced with fixed ones.
        let inset = window.safeAreaInsets
        let target = frame == .device ? deviceSafeArea : .zero
        host.additionalSafeAreaInsets = UIEdgeInsets(
            top: target.top - inset.top,
            left: target.left - inset.left,
            bottom: target.bottom - inset.bottom,
            right: target.right - inset.right
        )

        if frame == .fitting {
            RunLoop.main.run(until: Date().addingTimeInterval(0.2))
            let fitted = host.sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude))
            window.frame.size.height = min(ceil(fitted.height), deviceHeight)
        }
        host.view.frame = window.bounds
        RunLoop.main.run(until: Date().addingTimeInterval(frame == .device ? 1.0 : 0.5))
        host.view.layoutIfNeeded()

        // A slower machine can still be mid-animation here (CI caught the tab bar's selection
        // pill moving), so capture until two frames in a row match.
        var image = capture(host.view)
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.25))
            let next = capture(host.view)
            if pixels(of: next) == pixels(of: image) { break }
            image = next
        }
        window.isHidden = true
        return image
    }

    private static func capture(_ view: UIView) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 2
        return UIGraphicsImageRenderer(size: view.bounds.size, format: format).image { _ in
            view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)
        }
    }

    private static func pixels(of image: UIImage) -> Data? {
        image.cgImage?.dataProvider?.data as Data?
    }
}
