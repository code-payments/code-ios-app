//
//  PublicGroupProfileView.swift
//  Flipcash
//

import SwiftUI
import UIKit
import FlipcashCore
import FlipcashUI

/// Everything a public group's profile draws, as plain values.
struct PublicGroupProfileContent {

    /// Identifies the group for its monogram.
    let id: String
    /// The group's name.
    let title: String
    /// How many members the group has, when known.
    let memberCount: UInt64?
    /// The group's bio; it isn't persisted locally, so it can arrive after the rest.
    let description: String?
    /// The avatar's bytes, once loaded.
    let avatarImageData: Data?
    /// The avatar's placeholder while its bytes load.
    let avatarBlurhash: String?
    /// The cover drawn at the top; `nil` when the page is colored from the avatar instead.
    let cover: UIImage?
    /// The requirements card's tiles; empty hides the section.
    let requirements: [PublicGroupRequirementTile]
    /// The tiles whose token is still being looked up, which draw a greyed chip until it lands.
    let namingTokens: Set<PublicGroupRequirementTile.Purpose>
    /// What the viewer holds toward the rule, stated for the card's footer.
    let yourBalance: String?
    /// The pulse card; `nil` hides the section.
    let pulse: PublicGroupPulse?
    /// The group's host, when the chatter sample names them.
    let host: GroupPortrait?
}

/// A public group's profile: its cover melting into a page of the cover's own color, the group's
/// identity and actions, then a stack of boxes: what it takes to join and chat, who has been
/// chatting, and the footer.
///
/// Reads `\.bleedPalette`, so the caller provides it with `.bleedPalette(key:image:settings:)` on
/// this view. The view paints the page, the navigation container and the pinned bar's fade itself.
struct PublicGroupProfileView<Accessory: View, Actions: View, Footer: View, Pinned: View>: View {

    let content: PublicGroupProfileContent
    /// Whether the pinned bar has anything in it, which is when its fade belongs.
    let hasPinned: Bool
    /// The loaded avatar bytes of a person, if any.
    let portraitData: (UserID) -> Data?
    /// Loads a person's avatar.
    let loadPortrait: (GroupPortrait) async -> Void
    /// Opens a person's profile.
    let onSelectPerson: (UserID) -> Void
    /// Opens the full list of the group's sampled chatters.
    let onSeeChatters: () -> Void
    /// Opens a token's info page.
    let onToken: (PublicGroupToken) -> Void
    /// Sits beside the avatar, such as the chat's mute status.
    @ViewBuilder let accessory: () -> Accessory
    /// The outline pills under the bio.
    @ViewBuilder let actions: () -> Actions
    /// Whether ``footer`` has anything in it, which is when its box and the gap above it belong.
    let hasFooter: Bool
    /// The action under the boxes that closes the stack, such as Leave Chat.
    @ViewBuilder let footer: () -> Footer
    /// The bar pinned under the scroll.
    @ViewBuilder let pinned: () -> Pinned

    @Environment(\.bleedPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// The status and navigation bars' height, which the cover runs under.
    @State private var topInset: CGFloat = 0
    /// Whether the cover's bottom edge is still below the bars'.
    @State private var isUnderCover = true

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                identity

                if hasBoxes {
                    VStack(spacing: 0) {
                        if hasCards {
                            VStack(spacing: PublicGroupLook.cardGap) {
                                if !content.requirements.isEmpty {
                                    PublicGroupRequirementsView(
                                        tiles: content.requirements,
                                        namingTokens: content.namingTokens,
                                        yourBalance: content.yourBalance,
                                        onToken: onToken
                                    )
                                }

                                if let pulse = content.pulse {
                                    PublicGroupPulseCard(
                                        pulse: pulse,
                                        host: content.host,
                                        memberCount: content.memberCount,
                                        portraitData: portraitData,
                                        loadPortrait: loadPortrait,
                                        onSelect: onSelectPerson,
                                        onSeeAll: onSeeChatters
                                    )
                                }
                            }
                        }

                        if hasFooter {
                            footer()
                                .padding(.top, hasCards ? PublicGroupLook.leaveGap : 0)
                        }
                    }
                    .padding(.horizontal, PublicGroupLook.sideMargin)
                    .padding(.top, PublicGroupLook.identityToCards)
                }
            }
            // Negative pulls the identity up under the bar; the cover hangs from the scroll's top,
            // so it stays put either way.
            .padding(.top, PublicGroupLook.contentOffset)
            .padding(.bottom, 24)
            // On the whole column, so a bio that arrives late moves the sections with the pills.
            .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: content.description)
            .background(alignment: .top) { cover }
        }
        .scrollIndicators(.hidden)
        .onGeometryChange(for: CGFloat.self) { $0.safeAreaInsets.top } action: { topInset = $0 }
        .background { palette.background.ignoresSafeArea() }
        // The cover runs under the bar, so the edge effect only belongs once it has scrolled away.
        .hidesTopScrollEdge(untilOffset: PublicGroupLook.coverHeight / 2)
        .scrollEdgeBar(.bottom) {
            pinned()
                .background { pinnedFade }
        }
        .containerBackground(palette.background, for: .navigation)
        .onScrollGeometryChange(for: Bool.self) { [coverScroll] geometry in
            geometry.contentOffset.y + geometry.contentInsets.top < coverScroll
        } action: { _, isUnder in
            isUnderCover = isUnder
        }
        .toolbarColorScheme(barScheme, for: .navigationBar)
        .modifier(LegacyCoverBar(color: palette.background, isPastCover: !isUnderCover))
        // After the scheme and the bar background, which give this screen its own bar appearance
        // without the app's arrow.
        .background { AppBackIndicator(barScheme: barScheme).frame(width: 0, height: 0) }
    }

    /// How far the content scrolls before the cover's bottom edge reaches the bars'.
    private var coverScroll: CGFloat {
        max(coverBottom - topInset, 0)
    }

    /// Light-on-dark while a cover photo, which has no scrim, is all the bars sit on; the page's
    /// own scheme once it has scrolled away, and on a page colored from the avatar.
    private var barScheme: ColorScheme {
        content.cover != nil && isUnderCover ? .dark : palette.colorScheme
    }

    private var hasBoxes: Bool {
        hasCards || hasFooter
    }

    /// Whether the requirements or the pulse card show, the boxes ``footer`` sits under.
    private var hasCards: Bool {
        !content.requirements.isEmpty || content.pulse != nil
    }

    // MARK: - Cover -

    /// How far below the bars the name starts: the identity's offset, the ringed avatar and the
    /// gap under it.
    private var barsToName: CGFloat {
        PublicGroupLook.contentOffset + Self.avatarSize + 2 * avatarRing + PublicGroupLook.avatarToName
    }

    /// Where the cover ends, from the top of the screen: its tuned height, cut short where the name
    /// starts, so the melt has reached the page's color by then and the name reads against the
    /// page whatever the cover.
    private var coverBottom: CGFloat {
        min(PublicGroupLook.coverHeight, topInset + barsToName)
    }

    /// The melt's length: at most the run from the bars to the cover's bottom, so the cover shows
    /// in full behind the bars.
    private var meltHeight: CGFloat {
        min(fadeHeight, max(coverBottom - topInset, 0))
    }

    /// The tuned melt length for the page's appearance.
    private var fadeHeight: CGFloat {
        switch palette.colorScheme {
        case .light: PublicGroupLook.fadeHeightLight
        case .dark: PublicGroupLook.fadeHeight
        @unknown default: PublicGroupLook.fadeHeight
        }
    }

    private var cover: some View {
        Color.clear
            .frame(maxWidth: .infinity)
            .frame(height: coverBottom)
            // At its tuned height, so the picture's crop and the glow's center stay put and only
            // the part under the name is cut away.
            .overlay(alignment: .top) {
                coverImage
                    .frame(height: PublicGroupLook.coverHeight)
            }
            .clipped()
            // After the clip, so the color runs a little past the cover's edges and no hairline of
            // the cover shows at the seam.
            .overlay(alignment: .bottom) {
                BleedFade(color: palette.background, height: meltHeight)
            }
            // Grows upward from its bottom edge when the scroll view is pulled past its top, as
            // `ProfileCoverBanner` does, the fade riding along. The lift under the bars is in the
            // same effect: an `.offset` after it stops the effect following the scroll.
            .visualEffect { [topInset] content, proxy in
                let overscroll = max(0, proxy.frame(in: .scrollView).minY)
                let height = max(proxy.size.height, 1)
                return content
                    .scaleEffect((height + overscroll) / height, anchor: .bottom)
                    .offset(y: -topInset)
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("profile-cover")
    }

    @ViewBuilder
    private var coverImage: some View {
        if let cover = content.cover {
            Image(uiImage: cover)
                .resizable()
                .scaledToFill()
        } else if palette.isResolved {
            RadialGradient(
                colors: [palette.controlTint, palette.controlTint.opacity(0)],
                center: PublicGroupLook.glowCenter,
                startRadius: 0,
                endRadius: PublicGroupLook.glowRadius
            )
        }
    }

    /// On iOS 26 the system's edge effect fades the content; before it, the page's color does.
    @ViewBuilder
    private var pinnedFade: some View {
        if #unavailable(iOS 26.0), hasPinned {
            LinearGradient(
                gradient: ChatFade.gradient(palette.background),
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea(edges: .bottom)
            .allowsHitTesting(false)
        }
    }

    // MARK: - Identity -

    private var identity: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .bottom, spacing: 12) {
                ContactAvatarView(
                    id: content.id,
                    displayName: content.title,
                    imageData: content.avatarImageData,
                    blurhash: content.avatarBlurhash,
                    size: Self.avatarSize
                )
                .padding(avatarRing)
                .background(palette.background, in: Circle())

                accessory()

                Spacer(minLength: 0)
            }

            Text(content.title)
                .font(.appTitleLarge)
                .foregroundStyle(palette.primaryText)
                .multilineTextAlignment(.leading)
                .padding(.top, PublicGroupLook.avatarToName)
                .accessibilityIdentifier("profile-name")

            Text(PublicGroupCopy.summary(memberCount: content.memberCount))
                .font(.appTextSmall)
                .foregroundStyle(palette.secondaryStyle)
                .padding(.top, PublicGroupLook.nameToMeta)

            if let description = content.description, !description.isEmpty {
                Text(description)
                    .font(.appTextMessage)
                    .foregroundStyle(palette.primaryText)
                    .multilineTextAlignment(.leading)
                    .padding(.top, PublicGroupLook.metaToBio)
                    // Its own animation, so the fade holds under Reduce Motion, which drops only
                    // the column's movement.
                    .transition(.opacity.animation(.easeOut(duration: 0.2)))
                    .accessibilityIdentifier("profile-bio")
            }

            HStack(spacing: Metrics.buttonGap) {
                actions()
            }
            .padding(.top, PublicGroupLook.bioToActions)
        }
        .padding(.horizontal, PublicGroupLook.sideMargin)
    }

    private static var avatarSize: CGFloat { 72 }
    /// The ring of page color around the avatar, which keeps it apart from the cover behind it.
    private var avatarRing: CGFloat {
        PublicGroupLook.avatarStroke ? PublicGroupLook.avatarStrokeWidth : 0
    }
}

// MARK: - Buttons -

/// The press of a public-group row or face: a small scale, or a dim under Reduce Motion, with the
/// haptic on touch-down.
private struct PublicGroupPress: ViewModifier {

    let isPressed: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            // Scoped to the press itself, so a state change that lands as the finger lifts snaps.
            .animation(.spring(duration: 0.2, bounce: 0)) { content in
                content
                    .scaleEffect(!reduceMotion && isPressed ? Self.scale : 1)
                    .opacity(reduceMotion && isPressed ? 0.7 : 1)
            }
            .onChange(of: isPressed) { _, isPressed in
                if isPressed { Haptics.soft() }
            }
    }

    /// How far a pressed control shrinks.
    private static let scale: CGFloat = 0.96
}

/// The press of a public-group button: the house press, with the haptic on touch-down.
private struct PublicGroupButtonPress: ViewModifier {

    let isPressed: Bool

    func body(content: Content) -> some View {
        content
            .buttonPress(isPressed: isPressed)
            .onChange(of: isPressed) { _, isPressed in
                if isPressed { Haptics.soft() }
            }
    }
}

/// The outline capsule under the bio, stroked in the palette's secondary color.
struct PublicGroupOutlineButtonStyle: ButtonStyle {

    @Environment(\.bleedPalette) private var palette

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.appTextMedium)
            .foregroundStyle(palette.secondaryStyle)
            .padding(.horizontal, 24)
            .frame(minHeight: Metrics.buttonHeightThin)
            .overlay { Capsule().strokeBorder(palette.secondaryStyle, lineWidth: 1.5) }
            .contentShape(Capsule())
            .modifier(PublicGroupButtonPress(isPressed: configuration.isPressed))
    }
}

/// The pinned Open Chat button: a full-width capsule in the action color.
struct PublicGroupCapsuleButtonStyle: ButtonStyle {

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    func makeBody(configuration: Configuration) -> some View {
        let sizing = ControlSizing(height: Self.height, font: .appTextMedium, dynamicTypeSize: dynamicTypeSize)
        return configuration.label
            .font(.appTextMedium)
            .publicGroupCapsuleLabel(sizing)
            .foregroundStyle(isEnabled ? Color.textAction : Color.textMain.opacity(0.2))
            .frame(maxWidth: .infinity)
            .controlFrame(sizing)
            .background(isEnabled ? Color.action : Color.action.opacity(0.1), in: ControlCapsule(sizing))
            .contentShape(ControlCapsule(sizing))
            .modifier(PublicGroupButtonPress(isPressed: configuration.isPressed))
    }

    /// The capsule's height: the house button height.
    static var height: CGFloat { Metrics.buttonHeight }

    /// The side inset of the pinned bar, matching the amount screen's action button.
    static var sideInset: CGFloat { 32 }
}

/// The action that closes the stack, such as Leave Chat: a full-width capsule on the cards'
/// surface, as tall as Open Chat, its label in the palette's own control color.
struct PublicGroupClosingButtonStyle: ButtonStyle {

    @Environment(\.bleedPalette) private var palette
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    func makeBody(configuration: Configuration) -> some View {
        let sizing = ControlSizing(height: PublicGroupCapsuleButtonStyle.height, font: .appTextMedium, dynamicTypeSize: dynamicTypeSize)
        return configuration.label
            .font(.appTextMedium)
            .publicGroupCapsuleLabel(sizing)
            .foregroundStyle(labelStyle)
            .tint(labelStyle)
            .frame(maxWidth: .infinity)
            .controlFrame(sizing)
            .background(palette.controlTint, in: ControlCapsule(sizing))
            .contentShape(ControlCapsule(sizing))
            .modifier(PublicGroupButtonPress(isPressed: configuration.isPressed))
    }

    private var labelStyle: AnyShapeStyle {
        PublicGroupLook.leaveLabelIsWhite ? AnyShapeStyle(palette.controlLabel) : palette.controlSecondaryStyle
    }
}

/// Above the default text size, centers a full-width capsule's wrapped lines and keeps them clear
/// of its round ends; at the default size the label is left as designed.
private struct PublicGroupCapsuleLabel: ViewModifier {

    @Environment(\.multilineTextAlignment) private var inheritedAlignment

    let sizing: ControlSizing

    func body(content: Content) -> some View {
        content
            .multilineTextAlignment(sizing.grows ? .center : inheritedAlignment)
            .padding(.horizontal, sizing.grows ? Metrics.buttonPadding : 0)
    }
}

private extension View {

    func publicGroupCapsuleLabel(_ sizing: ControlSizing) -> some View {
        modifier(PublicGroupCapsuleLabel(sizing: sizing))
    }
}

/// The press of a tappable row or face with no chrome of its own.
struct PublicGroupDimButtonStyle: ButtonStyle {

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .modifier(PublicGroupPress(isPressed: configuration.isPressed))
    }
}

/// A hairline in the palette's divider color, one device pixel thick.
struct PublicGroupHairline: View {

    @Environment(\.bleedPalette) private var palette
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        Rectangle()
            .fill(palette.hairline)
            .frame(height: 1 / displayScale)
    }
}

// MARK: - Preview -

#if DEBUG
private extension PublicGroupProfileContent {

    static let blurhash = "LGF5]+Yk^6#M@-5c,1J5@[or[Q6."

    static func sample(cover: UIImage?, split: Bool, quiet: Bool) -> PublicGroupProfileContent {
        let now = Date.now
        let jeffy = PublicGroupToken(mint: .usdf, name: "Jeffy", imageURL: nil)
        let names = ["Ted Livingston", "Brandon", "Ben", "Grampa", "Telzénar", "WanliGold", "Mia"]
        let chatters = names.enumerated().map { index, name in
            SampledChatter(
                userID: UUID(),
                profile: Profile(displayName: name, phone: Phone?.none, email: nil),
                lastSentAt: quiet ? now.addingTimeInterval(-12 * 24 * 60 * 60) : now.addingTimeInterval(-Double(index + 1) * 120),
                isCreator: index == 0
            )
        }
        return PublicGroupProfileContent(
            id: "preview",
            title: "Flipcash Product Feedback",
            memberCount: 22,
            description: "Something look off? Not work? Crash? Post it here for the team to be aware.",
            avatarImageData: nil,
            avatarBlurhash: blurhash,
            cover: cover,
            requirements: split
                ? [
                    PublicGroupRequirementTile(purpose: .join, amount: "$50", token: jeffy),
                    PublicGroupRequirementTile(purpose: .chat, amount: "$100", token: jeffy),
                ]
                : [PublicGroupRequirementTile(purpose: .joinAndChat, amount: "$100", token: jeffy)],
            namingTokens: [],
            yourBalance: "$382.84 of Jeffy",
            pulse: PublicGroupPulse(chatters: chatters, now: now),
            host: chatters.first.map(GroupPortrait.init)
        )
    }
}

private struct PublicGroupProfilePreview: View {

    let hasCover: Bool
    let split: Bool
    let quiet: Bool

    var body: some View {
        let image = BlurHashCache.shared.image(for: PublicGroupProfileContent.blurhash, width: 32, height: 32)
        NavigationStack {
            PublicGroupProfileView(
                content: .sample(cover: hasCover ? image : nil, split: split, quiet: quiet),
                hasPinned: true,
                portraitData: { _ in nil },
                loadPortrait: { _ in },
                onSelectPerson: { _ in },
                onSeeChatters: {},
                onToken: { _ in },
                accessory: { EmptyView() },
                actions: {
                    Button("Share") {}
                        .buttonStyle(PublicGroupOutlineButtonStyle())
                },
                hasFooter: true,
                footer: {
                    Button("Leave Chat") {}
                        .buttonStyle(PublicGroupClosingButtonStyle())
                },
                pinned: {
                    Button("Open Chat") {}
                        .buttonStyle(PublicGroupCapsuleButtonStyle())
                        .padding(.horizontal, PublicGroupCapsuleButtonStyle.sideInset)
                        .padding(.top, 12)
                        .padding(.bottom, 8)
                }
            )
            .bleedPalette(key: "preview-\(hasCover)", image: image, settings: PublicGroupLook.settings)
        }
    }
}

#Preview("Cover, busy") {
    PublicGroupProfilePreview(hasCover: true, split: false, quiet: false)
}

#Preview("Avatar colored, split, quiet") {
    PublicGroupProfilePreview(hasCover: false, split: true, quiet: true)
}
#endif

// MARK: - iOS 18 bar -

/// Before iOS 26 the app's navigation bar is an opaque `backgroundMain` slab, which would sit over
/// the top of the cover. Here the bar has no background of its own; once the cover's bottom edge
/// has scrolled up to the bar's, a strip of the page's color fills in behind it. All the melt
/// shows there is that color, so the swap can't be seen. iOS 26's glass bar needs neither.
private struct LegacyCoverBar: ViewModifier {

    let color: Color
    /// Whether the cover's bottom edge has scrolled up to the bar's.
    let isPastCover: Bool

    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content
        } else {
            content
                .overlay(alignment: .top) {
                    if isPastCover {
                        // Sits on the safe area's top edge and grows up under the bars.
                        color
                            .ignoresSafeArea(edges: .top)
                            .frame(height: 0)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
                .toolbarBackground(.hidden, for: .navigationBar)
        }
    }
}

// MARK: - Back indicator -

/// Puts the app's back arrow on the screen's own bar appearance. `toolbarColorScheme` gives the
/// screen a navigation item appearance of its own, which drops the arrow `AppDelegate` sets on the
/// bar's shared one, so the system chevron would show; the back button and its swipe stay the
/// system's.
struct AppBackIndicator: UIViewControllerRepresentable {

    /// The scheme the screen gives its bar, so a change puts the arrow on the appearance it brings.
    let barScheme: ColorScheme?

    func makeUIViewController(context: Context) -> Proxy { Proxy() }

    func updateUIViewController(_ proxy: Proxy, context: Context) {
        proxy.apply()
        // A changed scheme can reach the bar after this update, in an appearance without the arrow.
        DispatchQueue.main.async { proxy.apply() }
    }

    final class Proxy: UIViewController {

        /// The same glyph `AppDelegate.backIndicator()` draws for every other bar.
        private static let arrow: UIImage = {
            let size = CGSize(width: 22, height: 22)
            let arrow = UIImage.icon(.arrowLeft)
            return UIGraphicsImageRenderer(size: size).image { _ in
                arrow.draw(in: CGRect(origin: .zero, size: size))
            }
            .withRenderingMode(.alwaysTemplate)
        }()

        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            apply()
        }

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            apply()
        }

        override func viewIsAppearing(_ animated: Bool) {
            super.viewIsAppearing(animated)
            apply()
        }

        func apply() {
            guard let item = pushedController?.navigationItem else { return }
            item.standardAppearance = Self.withArrow(item.standardAppearance)
            item.scrollEdgeAppearance = Self.withArrow(item.scrollEdgeAppearance)
            item.compactAppearance = Self.withArrow(item.compactAppearance)
            item.compactScrollEdgeAppearance = Self.withArrow(item.compactScrollEdgeAppearance)
        }

        /// The controller the navigation stack pushed, whose item the bar draws.
        private var pushedController: UIViewController? {
            var candidate: UIViewController? = self
            while let current = candidate {
                if current.parent is UINavigationController { return current }
                candidate = current.parent
            }
            return nil
        }

        private static func withArrow(_ appearance: UINavigationBarAppearance?) -> UINavigationBarAppearance? {
            guard let appearance, appearance.backIndicatorImage !== arrow else { return appearance }
            let copy = appearance.copy()
            copy.setBackIndicatorImage(arrow, transitionMaskImage: arrow)
            return copy
        }
    }
}
