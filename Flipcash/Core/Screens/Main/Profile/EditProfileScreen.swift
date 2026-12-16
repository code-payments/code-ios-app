//
//  EditProfileScreen.swift
//  Flipcash
//

import SwiftUI
import FlipcashCore
import FlipcashUI

/// The signed-in user's photo and the Name, Username and Minimum to Chat value rows, each opening
/// its own editor (frames 1.3 and 1.3b, nodes 15534:927 and 15608:4869). Pushed from You.
struct EditProfileScreen: View {

    @Environment(AppRouter.self) private var router
    @Environment(SessionContainer.self) private var sessionContainer
    @Environment(RatesController.self) private var ratesController
    @Environment(\.displayScale) private var displayScale

    @State private var dialog: DialogItem?

    private static let avatarSize: CGFloat = 112
    private static let badgeSize: CGFloat = 36
    private static let badgeIconSize: CGFloat = 18
    private static let badgeBorder: CGFloat = 3
    /// How far the badge reaches past the avatar's bottom-trailing edge.
    private static let badgeOverhang: CGFloat = 2
    private static let photoTop: CGFloat = 8
    private static let photoToRows: CGFloat = 36

    private var session: Session { sessionContainer.session }
    private var profile: Profile? { session.profile }
    private var hasPhoto: Bool { profile?.profilePicture != nil }

    /// Whether the handle still needs claiming: none yet, or one the server assigned.
    private var needsUsernameClaim: Bool {
        usernameNeedsClaim(
            username: profile?.username,
            isAutoAssigned: profile?.isUsernameAutoAssigned == true
        )
    }

    var body: some View {
        Background(color: .backgroundMain) {
            ScrollView(showsIndicators: false) {
                VStack(spacing: 0) {
                    photo
                        .padding(.top, Self.photoTop)
                        .padding(.bottom, Self.photoToRows)
                    identityGroup
                    minimumGroup
                        .padding(.top, ListRowMetrics.sectionTop)
                }
                .padding(.bottom, ListRowMetrics.sectionTop)
            }
        }
        .navigationTitle("Edit Profile")
        .toolbarTitleDisplayMode(.inline)
        .dialog(item: $dialog)
        .task(id: profile?.profilePicture?.thumbnailBlobID) {
            await sessionContainer.profileAvatars.load(userID: session.userID, picture: profile?.profilePicture)
        }
    }

    // MARK: - Photo -

    /// The centred avatar with a pencil badge over a photo and a camera badge without one; a tap
    /// opens the photo picker.
    private var photo: some View {
        Button {
            router.push(.changeProfilePicture)
        } label: {
            ContactAvatarView(
                id: session.userID.uuidString,
                displayName: profile?.displayName ?? "",
                imageData: sessionContainer.profileAvatars.data(for: session.userID),
                blurhash: profile?.profilePicture?.thumbnailBlurhash,
                size: Self.avatarSize
            )
            .overlay(alignment: .bottomTrailing) { photoBadge }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(EditProfileCopy.photoCaption(hasPhoto: hasPhoto))
        .accessibilityIdentifier("edit-profile-photo")
    }

    private var photoBadge: some View {
        Image.icon(hasPhoto ? .pencil2 : .camera1)
            .renderingMode(.template)
            .iconSize(Self.badgeIconSize)
            .foregroundStyle(Color.textMain)
            .frame(width: Self.badgeSize, height: Self.badgeSize)
            .background(Circle().fill(Color.backgroundSecondary))
            .overlay { Circle().strokeBorder(Color.backgroundMain, lineWidth: Self.badgeBorder) }
            .offset(x: Self.badgeOverhang, y: Self.badgeOverhang)
    }

    // MARK: - Rows -

    /// Name and Username, with the profile link under them when there is a handle.
    private var identityGroup: some View {
        VStack(spacing: 0) {
            groupTopDivider

            ListValueRow(
                ProfileSettingsCopy.EditProfile.name,
                value: nonEmpty(profile?.displayName) ?? "Add a name"
            ) {
                router.push(.changeDisplayName)
            }
            .accessibilityIdentifier("edit-profile-name")
            .rowPressHighlight(.inline())

            ListValueRow(
                ProfileSettingsCopy.EditProfile.username,
                value: EditProfileCopy.usernameValue(profile?.username) ?? "Add a username",
                action: openUsername
            )
            .accessibilityIdentifier("edit-profile-username")
            .rowPressHighlight(.inline())

            if let footer = EditProfileCopy.profileLinkFooter(profile?.username) {
                ListSectionFooter(footer)
                    .accessibilityIdentifier("edit-profile-link-footer")
            }
        }
    }

    /// Minimum to Chat and what it means.
    private var minimumGroup: some View {
        VStack(spacing: 0) {
            groupTopDivider

            ListValueRow(
                ProfileSettingsCopy.EditProfile.minimumToChat,
                value: minimumToChat ?? "Not set"
            ) {
                router.push(.setMinimumTip(isSetupStep: false))
            }
            .accessibilityIdentifier("edit-profile-minimum")
            .rowPressHighlight(.inline())

            ListSectionFooter(ProfileSettingsCopy.EditProfile.minimumFooter)
        }
    }

    /// The hairline above a group's first row; each row draws the one under it.
    private var groupTopDivider: some View {
        Rectangle()
            .fill(Color.rowSeparator)
            .frame(height: 1 / displayScale)
            .padding(.horizontal, ListRowMetrics.margin)
    }

    /// What others pay to start a chat.
    private var minimumToChat: String? {
        StartChattingFee.amount(for: profile, session: session, ratesController: ratesController)?.formatted()
    }

    private func nonEmpty(_ string: String?) -> String? {
        guard let string, !string.isEmpty else { return nil }
        return string
    }

    // MARK: - Username -

    /// A handle the user chose is opened directly: the balance gate exists to stop squatting at
    /// claim time, and a user who holds one has cleared it. Otherwise the gate decides between the
    /// claim screen and the balance dialog.
    private func openUsername() {
        let gate = usernameGate(session: session, minimum: session.userFlags?.usernameMinBalance)
        switch usernameRowDestination(needsClaim: needsUsernameClaim, gate: gate) {
        case .username:
            router.push(.username(profile?.username))
        case .balanceRequired(let minimum):
            dialog = .usernameMinimumBalance(minimum: ratesController.displayCurrency.amount(minimum)) {
                router.presentAddMoney(.general, source: .usernameShortfall)
            }
        }
    }
}

/// The Edit Profile strings that depend on what the profile already holds.
enum EditProfileCopy {
    /// The photo control's spoken name: "Add profile photo" until there is a photo, then "Change photo".
    static func photoCaption(hasPhoto: Bool) -> String {
        hasPhoto ? "Change photo" : "Add profile photo"
    }

    /// The Username row's value, or nil when there is no handle to show.
    static func usernameValue(_ username: Username?) -> String? {
        username?.handle
    }

    /// The footer under Username naming the public link, or nil when there is no handle.
    static func profileLinkFooter(_ username: Username?) -> String? {
        username.map { ProfileSettingsCopy.EditProfile.profileLinkFooter(handle: $0.value) }
    }
}
