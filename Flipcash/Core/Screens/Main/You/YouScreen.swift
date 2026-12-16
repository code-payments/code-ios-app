//
//  YouScreen.swift
//  Flipcash
//

import SwiftUI
import UIKit
import FlipcashCore
import FlipcashUI

/// You: the user's own profile, pushed from the Money avatar. Avatar, name and handle, Edit Profile
/// and Share Profile, the five Settings category rows, and the version card at the foot.
///
/// Without a photo, a camera badge on the avatar opens the photo picker until a photo exists, and
/// an Add a Profile Photo card sits under the buttons until it is closed. Share opens the
/// ``ShareToChatsSheet`` every profile shares through.
///
/// A profile with no display name keeps the add-your-name invitation in place of the card and
/// drops Share, but still lists the Settings rows, the account's only way to reach Log Out.
struct YouScreen: View {

    @Environment(SessionContainer.self) private var sessionContainer
    @Environment(AppRouter.self) private var router
    @Environment(UpdateAvailability.self) private var updateAvailability
    @Environment(BetaFlags.self) private var betaFlags
    @Environment(ToastController.self) private var toasts

    /// Warms the share-sheet preview image ahead of the share tap so it never
    /// lands on the tap; keyed by user.
    @State private var previewCache = TipCodePreviewCache()

    @State private var isSharingToChats = false

    /// The version card's beta-access easter egg: the tap count and the line it shows for the last
    /// few taps.
    @State private var versionUnlock = VersionTapUnlock()

    /// How the page fits the screen, which is when the inline version card's bottom fade belongs.
    @State private var scrollFit = ProfileScrollFit()

    /// The photo card's dismissal as this view last read or wrote it; `nil` until it reads the store.
    @State private var photoCardDismissed: Bool?

    private let photoCardStore = ProfilePhotoCardDismissal()

    /// The gap the page keeps between its last element and the bottom of the screen.
    private static let bottomGap: CGFloat = 24

    /// Bottom inset for the scrolling content. Mirrors `WalletScreen`: the iOS 26 tab bar sits in
    /// the safe area, so the gap is the whole inset there; the legacy pill floats over the content
    /// and has to be cleared on top of it.
    private var bottomContentInset: CGFloat {
        if #available(iOS 26, *) {
            return Self.bottomGap
        }
        return Self.bottomGap + HomeTabView.legacyPillClearance
    }

    private static let avatarSize: CGFloat = 112
    /// How far the camera badge reaches past the avatar's bottom-trailing edge.
    private static let badgeOverhang: CGFloat = 2

    var body: some View {
        Background(color: .backgroundMain) {
            ScrollView(showsIndicators: false) {
                VStack(spacing: 0) {
                    identity
                        .padding(.top, 8)

                    actions
                        .padding(.top, 36)
                        .padding(.horizontal, ListRowMetrics.margin)

                    if display.showsPhotoCard {
                        YouPhotoCard(action: openPhotoPicker, dismiss: dismissPhotoCard)
                            .padding(.top, 12)
                            .padding(.horizontal, ListRowMetrics.margin)
                    }

                    if display.showsNamePrompt {
                        setupPrompt
                            .padding(.top, 24)
                            .padding(.horizontal, ProfileHeaderMetrics.inset)
                    }

                    settingsSection
                        .padding(.top, 12)

                    if !cardState.isPinned {
                        versionCard
                            .padding(.top, 12)
                    }
                }
                .padding(.bottom, bottomContentInset)
            }
            .profileScrollFit($scrollFit)
        }
        // Pinned, the card sits on glass in the bar, as Settings pins it; inline the bar is empty
        // and carries the barless fade while rows run past the screen.
        .scrollEdgeBar(.bottom) {
            if cardState.isPinned {
                versionCard
                    .padding(.bottom, 16)
            } else {
                Color.clear
                    .frame(height: 0)
                    .profileBarlessFade(isActive: scrollFit.fadesBottom)
            }
        }
        .toolbarTitleDisplayMode(.inline)
        .task(id: profilePicture?.thumbnailBlobID) {
            // There is no card to share, and so no preview worth rendering, until
            // the profile has a name. Warmed before the avatar download so a slow
            // network cannot hold it back.
            if displayName != nil {
                previewCache.warm(TipCode.Payload(userID: userID))
            }
            await sessionContainer.profileAvatars.load(userID: userID, picture: profilePicture)
        }
        .task(id: userID) {
            photoCardDismissed = photoCardStore.isDismissed(for: userID)
        }
        // The version card shows the update here, so the update toast stays down while You is open.
        .onAppear {
            updateAvailability.setVersionCardShowing(true)
            updateAvailability.dismissToast(on: toasts)
        }
        .onDisappear {
            updateAvailability.setVersionCardShowing(false)
        }
        .fullScreenCover(isPresented: $isSharingToChats) {
            ShareToChatsSheet(
                subject: .user(
                    userID: userID,
                    username: username,
                    displayName: displayName,
                    preview: previewCache.preview(for: userID),
                    directChatID: nil
                ),
                isPresented: $isSharingToChats
            ) { chatID in
                router.openSharedChat(chatID)
            }
        }
    }

    // MARK: - Identity -

    private var display: YouDisplay {
        YouDisplay(
            hasDisplayName: displayName != nil,
            hasPhoto: profilePicture != nil,
            isPhotoCardDismissed: photoCardDismissed ?? photoCardStore.isDismissed(for: userID)
        )
    }

    private var identity: some View {
        VStack(spacing: 0) {
            avatar

            if let displayName {
                Text(displayName)
                    .font(.appDisplayCompact)
                    .foregroundStyle(Color.textMain)
                    .multilineTextAlignment(.center)
                    .padding(.top, 14)
                    .accessibilityAddTraits(.isHeader)
            }

            if let handle = username?.handle {
                Text(handle)
                    .font(.appTextMessage)
                    .foregroundStyle(Color.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .padding(.top, displayName == nil ? 14 : 2)
            }
        }
        .padding(.horizontal, ListRowMetrics.margin)
        .frame(maxWidth: .infinity)
    }

    /// The 112pt avatar. Without a photo its camera badge opens the picker; a photo does nothing on
    /// tap.
    private var avatar: some View {
        ContactAvatarView(
            id: userID.uuidString,
            displayName: displayName ?? "",
            imageData: sessionContainer.profileAvatars.data(for: userID),
            blurhash: profilePicture?.thumbnailBlurhash,
            size: Self.avatarSize
        )
        .accessibilityHidden(true)
        .overlay(alignment: .bottomTrailing) {
            if display.showsBadge {
                Button(action: openPhotoPicker) {
                    ProfilePhotoBadge(style: .you)
                        // A 44pt target around the 36pt badge; the padding pulls the layout back.
                        .frame(width: 44, height: 44)
                        .contentShape(.circle)
                        .padding(-4)
                }
                .buttonStyle(.plain)
                .offset(x: Self.badgeOverhang, y: Self.badgeOverhang)
                .accessibilityLabel(ProfileSettingsCopy.You.photoCardTitle)
                .accessibilityIdentifier("you-photo-badge")
            }
        }
    }

    // MARK: - Actions -

    private var actions: some View {
        HStack(spacing: 12) {
            Button(ProfileSettingsCopy.You.editProfile) {
                Analytics.profileEditProfileViewed()
                router.push(.editProfile)
            }
            .buttonStyle(.subtleCompact)
            .accessibilityIdentifier("you-edit-profile")

            if display.showsShare {
                Button(ProfileSettingsCopy.You.shareProfile) {
                    isSharingToChats = true
                }
                .buttonStyle(.subtleCompact)
                .accessibilityIdentifier("you-share")
            }
        }
    }

    private func openPhotoPicker() {
        router.push(.changeProfilePicture)
    }

    private func dismissPhotoCard() {
        photoCardStore.dismiss(for: userID)
        withAnimation(.spring(duration: 0.3, bounce: 0)) {
            photoCardDismissed = true
        }
    }

    // MARK: - Settings -

    private var settingsSection: some View {
        VStack(spacing: 0) {
            ListSectionTitle(LocalizedStringKey(ProfileSettingsCopy.You.settingsSection))

            ForEach(YouSettingsRow.allCases, id: \.self) { row in
                ListRow(row.title, showsDivider: row != YouSettingsRow.allCases.last) {
                    router.push(row.destination)
                } leading: {
                    ListRowIcon(row.icon)
                } trailing: {
                    ListRowChevron()
                }
                .rowPressHighlight(.inline())
                .accessibilityIdentifier(row.accessibilityIdentifier)
            }
        }
        .font(.appDisplayXS)
        .foregroundStyle(.textMain)
    }

    // MARK: - Version -

    private var cardState: SettingsVersionCardState {
        SettingsVersionCardState(
            newerVersion: updateAvailability.newerVersion,
            isDebugBuild: SettingsVersionCardState.isDebugBuild,
            channel: updateAvailability.channel,
            installedBuild: updateAvailability.installedBuild,
            latestTestFlightBuild: updateAvailability.latestTestFlightBuild,
            isStaff: sessionContainer.session.isStaff
        )
    }

    private var versionCard: some View {
        SettingsVersionCard(state: cardState, onTapVersion: registerVersionTap) {
            switch cardState {
            case .testFlightUpdate, .testFlightNewer: updateAvailability.openTestFlight()
            case .updateAvailable, .upToDate, .debug: updateAvailability.openStore()
            }
        }
    }

    private func registerVersionTap() {
        let message = versionUnlock.registerTap(isUnlocked: betaFlags.accessGranted) {
            betaFlags.setAccessGranted(!betaFlags.accessGranted)
        }
        if let message {
            // Two seconds and swapped in place, so consecutive taps read as one countdown. Without
            // an action the toast lets taps through, so it never blocks the version card.
            toasts.show(
                .init(message, messageIdentifier: "you-version-toast", width: .fit, duration: .seconds(2)),
                inPlace: true
            )
        }
    }

    // MARK: - No name -

    /// Stands in for the name block until the profile has a display name: the card the
    /// user is about to get, blurred out behind the invitation to claim it, so
    /// the slot shows what is on offer rather than sitting empty.
    ///
    /// "Get Started" opens the name editor, which pops back here on save — by
    /// which point the profile is tippable and the real card has taken this slot.
    private var setupPrompt: some View {
        ZStack {
            // A stand-in name, never read: it only has to give the blur a card
            // shaped like the one the user gets.
            TipcardView(
                size: Self.placeholderCardSize,
                name: Self.placeholderName,
                avatar: nil,
                codeData: codeData,
                // The card's own tint is black over a frosted backdrop, which
                // on this black page paints black on black — it can only take
                // brightness away from the base below, so it takes none.
                tintOpacity: 0
            )
            // The base the card is missing: without it the stand-in has no
            // surface, just a code glowing in the dark.
            .background(Self.placeholderShape.fill(Color.white.opacity(0.08)))
            .blur(radius: 12)
            // Blur bleeds past the card's edge and, on a black page, a card
            // whose edge has dissolved is just a smudge — so clip the softened
            // content back to the card's own outline and draw that outline.
            .clipShape(Self.placeholderShape)
            // The black page the stand-in was drawn on, so it reads the same on a light page.
            .background(Self.placeholderShape.fill(Color.backgroundMain))
            .overlay {
                Self.placeholderShape.strokeBorder(Color.white.opacity(0.12), lineWidth: 1)
            }
            .accessibilityHidden(true)

            // Word for word the Chats tab's own name-less state
            // (`TipsScreen.TipsIntroScreen`): the same account hits both, and
            // two different asks for the one thing read as two different jobs.
            VStack(spacing: 0) {
                Text("Receive Tips From Everyone")
                    .font(.appTextLarge)
                    .foregroundStyle(Color.textMain)
                    .multilineTextAlignment(.center)

                // Full strength where the Chats tab uses secondary grey: this
                // copy sits over the blurred code's brightest patch, and grey
                // on that glow is the one line you can't read.
                Text("Add your name to receive tips")
                    .font(.appTextSmall)
                    .foregroundStyle(Color.textMain)
                    .multilineTextAlignment(.center)
                    .padding(.top, 8)

                BubbleButton(text: "Start Receiving Tips") {
                    router.push(.changeDisplayName)
                }
                .padding(.top, 20)
                .accessibilityIdentifier("you-start-receiving-tips-button")
            }
            // Held inside the card it sits on, so the copy reads as part of the
            // card rather than spilling past its edges.
            .frame(maxWidth: Self.placeholderCardSize.width - 16)
        }
        // The tip card is an object that stays dark, and the copy sits on it.
        .environment(\.colorScheme, .dark)
    }

    /// Fills the blurred placeholder card's name line. Long enough to occupy the
    /// line the real name will, short enough not to wrap.
    private static let placeholderName = "Your Name"

    /// The placeholder card's outline, matching `TipcardView`'s own corner
    /// rounding — which it derives from the card's width.
    private static let placeholderShape = RoundedRectangle(
        cornerRadius: placeholderCardSize.width * 0.08,
        style: .continuous
    )

    /// The placeholder card's size, which gives the blur a card shaped like the one the user gets.
    private static let placeholderCardSize = CGSize(
        width: 242,
        height: 242 * TipcardView.aspectRatio
    )

    // MARK: - Content -

    private var userID: UserID { sessionContainer.session.userID }
    private var profile: Profile? { sessionContainer.session.profile }
    private var profilePicture: ProfilePicture? { profile?.profilePicture }

    private var displayName: String? {
        guard let name = profile?.displayName, !name.isEmpty else { return nil }
        return name
    }

    private var username: Username? { profile?.username }

    private var codeData: Data {
        TipCode.Payload(userID: sessionContainer.session.userID).codeData()
    }
}

/// The label and style of the You tab's edit button for a profile's completeness.
struct EditProfileButtonState: Equatable {

    /// "Complete Your Profile" until the profile is complete, then "Edit Profile".
    let title: String
    /// Whether the button takes the accent fill rather than today's gray capsule.
    let isAccented: Bool

    /// The state for a profile that is, or is not yet, complete (see `Profile.isComplete`).
    init(isProfileComplete: Bool) {
        title = isProfileComplete ? "Edit Profile" : "Complete Your Profile"
        isAccented = !isProfileComplete
    }
}

/// What You shows for a profile: the shared display rules, kept apart from the view so each case
/// is a plain unit test.
struct YouDisplay: Equatable {

    let hasDisplayName: Bool
    let hasPhoto: Bool
    let isPhotoCardDismissed: Bool

    /// The edit button's title, the same for every profile.
    var editTitle: String { ProfileSettingsCopy.You.editProfile }

    /// Whether the camera badge sits on the avatar; it stays until a photo exists.
    var showsBadge: Bool { Self.showsBadge(hasPhoto: hasPhoto) }

    /// The badge rule on its own, shared with the Money avatar, which knows only the photo.
    static func showsBadge(hasPhoto: Bool) -> Bool { !hasPhoto }

    /// Whether the Add a Profile Photo card shows: named, no photo, and never closed.
    var showsPhotoCard: Bool { hasDisplayName && !hasPhoto && !isPhotoCardDismissed }

    /// Whether Share Profile shows; there is no card to share until the profile has a name.
    var showsShare: Bool { hasDisplayName }

    /// Whether the add-your-name invitation shows.
    var showsNamePrompt: Bool { !hasDisplayName }

    /// The Settings rows, which every state lists.
    var settingsRows: [YouSettingsRow] { YouSettingsRow.allCases }
}

/// A Settings category row on You, in the order You lists them.
enum YouSettingsRow: CaseIterable {
    case account
    case privacy
    case notifications
    case help
    case advanced

    /// The row's title.
    var title: String {
        switch self {
        case .account:       ProfileSettingsCopy.Page.account
        case .privacy:       ProfileSettingsCopy.Page.privacy
        case .notifications: ProfileSettingsCopy.Page.notifications
        case .help:          ProfileSettingsCopy.Page.help
        case .advanced:      ProfileSettingsCopy.Page.advanced
        }
    }

    /// Where a tap on the row goes.
    var destination: AppRouter.Destination {
        switch self {
        case .account:       .settingsAccount
        case .privacy:       .settingsPrivacy
        case .notifications: .settingsNotifications
        case .help:          .settingsHelp
        case .advanced:      .settingsAdvanced
        }
    }

    /// The row's leading icon.
    var icon: Image {
        switch self {
        case .account:       Image.icon(.circlePerson)
        case .privacy:       Image.icon(.shieldCheck)
        case .notifications: Image.icon(.bell2)
        case .help:          Image.asset(.faq)
        case .advanced:      Image.icon(.settingsGear2)
        }
    }

    /// The row's UI-test identifier.
    var accessibilityIdentifier: String {
        switch self {
        case .account:       "you-settings-account"
        case .privacy:       "you-settings-privacy"
        case .notifications: "you-settings-notifications"
        case .help:          "you-settings-help"
        case .advanced:      "you-settings-advanced"
        }
    }
}
