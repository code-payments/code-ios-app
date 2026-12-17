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
    private var display: EditProfileDisplay { EditProfileDisplay(profile: profile) }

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
        .accessibilityLabel(display.photoCaption)
        .accessibilityIdentifier("edit-profile-photo")
    }

    private var photoBadge: some View {
        Image.icon(display.badgeIcon)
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

            ForEach(display.identityRows) { valueRow($0) }

            if let footer = display.linkFooter {
                ListSectionFooter(footer)
                    .accessibilityIdentifier("edit-profile-link-footer")
            }
        }
    }

    /// Minimum to Chat and what it means.
    private var minimumGroup: some View {
        VStack(spacing: 0) {
            groupTopDivider

            ForEach(display.minimumRows) { valueRow($0) }

            ListSectionFooter(ProfileSettingsCopy.EditProfile.minimumFooter)
        }
    }

    private func valueRow(_ row: EditProfileRow) -> some View {
        ListValueRow(row.title, value: display.value(of: row, minimumToChat: minimumToChat)) {
            open(row)
        }
        .accessibilityIdentifier(row.accessibilityIdentifier)
        .rowPressHighlight(.inline())
    }

    private func open(_ row: EditProfileRow) {
        switch row {
        case .name:
            router.push(.changeDisplayName)
        case .username:
            openUsername()
        case .minimumToChat:
            router.push(.setMinimumTip(isSetupStep: false))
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

/// A value row on Edit Profile; each opens its own editor.
enum EditProfileRow: CaseIterable, Identifiable {
    case name
    case username
    case minimumToChat

    var id: Self { self }

    /// The row's label.
    var title: String {
        switch self {
        case .name:          ProfileSettingsCopy.EditProfile.name
        case .username:      ProfileSettingsCopy.EditProfile.username
        case .minimumToChat: ProfileSettingsCopy.EditProfile.minimumToChat
        }
    }

    /// The identifier UI tests and Loupe find the row by.
    var accessibilityIdentifier: String {
        switch self {
        case .name:          "edit-profile-name"
        case .username:      "edit-profile-username"
        case .minimumToChat: "edit-profile-minimum"
        }
    }
}

/// What Edit Profile shows for the signed-in user's profile: the photo badge, the rows in their two
/// groups, each row's value and the profile link footer.
struct EditProfileDisplay: Equatable {

    /// The profile being edited, or nil before it loads.
    let profile: Profile?

    /// Whether the profile has a photo.
    var hasPhoto: Bool { profile?.profilePicture != nil }

    /// The avatar badge: a pencil over a photo, a camera without one.
    var badgeIcon: Icon { hasPhoto ? .pencil2 : .camera1 }

    /// The photo control's spoken name.
    var photoCaption: String { EditProfileCopy.photoCaption(hasPhoto: hasPhoto) }

    /// The rows above the profile link footer.
    var identityRows: [EditProfileRow] { [.name, .username] }

    /// The rows above the Minimum to Chat footer.
    var minimumRows: [EditProfileRow] { [.minimumToChat] }

    /// Every row, top to bottom.
    var rows: [EditProfileRow] { identityRows + minimumRows }

    /// The footer under Username, or nil when there is no handle.
    var linkFooter: String? { EditProfileCopy.profileLinkFooter(profile?.username) }

    /// The value a row shows, or its empty text when the profile holds none. `minimumToChat` is
    /// the formatted amount, which needs the session and rates the screen holds.
    func value(of row: EditProfileRow, minimumToChat: String?) -> String {
        switch row {
        case .name:
            guard let name = profile?.displayName, !name.isEmpty else { return "Add a name" }
            return name
        case .username:
            return EditProfileCopy.usernameValue(profile?.username) ?? "Add a username"
        case .minimumToChat:
            return minimumToChat ?? "Not set"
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
