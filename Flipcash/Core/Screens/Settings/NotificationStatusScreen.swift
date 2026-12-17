//
//  NotificationStatusScreen.swift
//  Flipcash
//

import SwiftUI
import FlipcashUI
import FlipcashCore

/// Settings › Notifications: whether notifications can reach this phone, what to fix when they
/// can't, a test notification sent by Flipcash, and a report to share (node 15539:1544).
struct NotificationStatusScreen: View {

    @Environment(PushController.self) private var pushController
    @Environment(ToastController.self) private var toasts
    @Environment(\.scenePhase) private var scenePhase

    @State private var model: NotificationStatusViewModel?

    var body: some View {
        NotificationStatusContent(
            page: model?.page,
            isExpanded: model?.isExpanded == true,
            isTestSent: model?.isTestSent == true,
            isSendingTest: model?.isSendingTest == true,
            canShareReport: model != nil,
            isAwaitingFirstResult: model?.isAwaitingFirstResult ?? true,
            actions: actions
        )
        .navigationTitle(ProfileSettingsCopy.Page.notifications)
        .toolbarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                checkAgainButton
            }
        }
        .task {
            let model = model ?? NotificationStatusViewModel(pushController: pushController)
            self.model = model
            await model.runChecks()
        }
        .onChange(of: scenePhase) { _, phase in
            // Coming back from Settings after a fix re-reads the phone's settings; registration
            // keeps its last result.
            guard phase == .active, let model else { return }
            Task { await model.rereadSettings() }
        }
        .onDisappear {
            model?.stop()
        }
    }

    private var actions: NotificationStatusContent.Actions {
        .init(
            toggleChecks: {
                model?.isExpanded.toggle()
            },
            fix: { fix in
                guard let model else { return }
                Task { await model.perform(fix) }
            },
            sendTest: {
                guard let model else { return }
                Task {
                    guard let result = await model.sendTest() else { return }
                    toasts.show(Self.toast(for: result))
                }
            },
            shareReport: {
                guard let model else { return }
                ShareSheet.present(activityItems: [model.report]) { _ in }
            }
        )
    }

    private var checkAgainButton: some View {
        Button {
            guard let model else { return }
            Task { await model.checkAgain() }
        } label: {
            Image(systemName: "arrow.clockwise")
        }
        .disabled(model?.isRunning != false)
        .accessibilityLabel("Check Again")
        .accessibilityIdentifier("notification-status-check-again")
    }

    private static func toast(for result: NotificationStatus.TestResult) -> ToastController.Toast {
        switch result {
        case .sent:
            .init(
                "Test notification sent",
                systemImage: "checkmark.circle.fill",
                messageIdentifier: "notification-status-test-sent",
                duration: .seconds(2)
            )
        case .transport:
            .init(
                "Couldn't reach Flipcash",
                systemImage: "exclamationmark.circle.fill",
                messageIdentifier: "notification-status-test-unreachable"
            )
        case .failed:
            .init(
                "Couldn't send a test notification",
                systemImage: "exclamationmark.circle.fill",
                messageIdentifier: "notification-status-test-failed"
            )
        }
    }
}

// MARK: - Content -

/// The Notifications page drawn from plain values, so previews can show every state without a
/// push controller: the status card, the checks that need attention, then Manage, the test and
/// Share Report with the footer under them.
struct NotificationStatusContent: View {

    /// What the page's controls ask the screen to do.
    struct Actions {
        var toggleChecks: () -> Void = {}
        var fix: (NotificationStatus.Fix) -> Void = { _ in }
        var sendTest: () -> Void = {}
        var shareReport: () -> Void = {}
    }

    /// `nil` until the phone's settings have been read; only the Checking card shows until then.
    let page: NotificationStatus.Page?
    let isExpanded: Bool
    let isTestSent: Bool
    let isSendingTest: Bool
    let canShareReport: Bool
    /// Whether the first run has found neither a result nor a problem; the checks stay folded
    /// until it has. See ``NotificationStatusLayout``.
    var isAwaitingFirstResult = false
    var actions = Actions()

    // Record what actually reached the screen. A fast registration can finish between the
    // settings read and the first render, in which case its fix belongs above Manage.
    @State private var revealedWithoutRegistrationFix = false

    // Moving a visible registration group above Manage on success would displace all three actions.
    @State private var registrationAppearedBelow = false

    var body: some View {
        let shown = page ?? NotificationStatus.checkingPage()
        let registration = shown.rows(in: .flipcash).first
        let pending = registration?.status == .checking && registration?.fix == nil
        let lateFix = revealedWithoutRegistrationFix && registration?.fix != nil
        let separateRegistration = pending || lateFix || registrationAppearedBelow
        let showsChecks = NotificationStatusLayout.showsChecks(
            page, isExpanded: isExpanded, awaitingFirstResult: isAwaitingFirstResult, lateRegistrationFix: lateFix
        )

        Background(color: .backgroundMain) {
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 0) {
                    SummaryCard(
                        page: page,
                        isExpanded: isExpanded,
                        awaitingFirstResult: isAwaitingFirstResult,
                        hint: NotificationStatusLayout.cardHint(
                            page, isExpanded: isExpanded, awaitingFirstResult: isAwaitingFirstResult, lateRegistrationFix: lateFix
                        ),
                        separateRegistration: separateRegistration,
                        onToggle: actions.toggleChecks
                    )
                    .padding(.horizontal, ListRowMetrics.margin)
                    .padding(.top, ListRowMetrics.gap)

                    if showsChecks {
                        checks(page: shown, groups: separateRegistration ? [.phone] : NotificationStatus.Group.allCases)
                            .transition(.opacity)
                    }

                    if NotificationStatusLayout.showsActions(page: page) {
                        rows
                            .padding(.top, ListRowMetrics.gap)
                    }

                    if let footer = NotificationStatusLayout.footer(page: page) {
                        ListSectionFooter(footer)
                            .contentTransition(.opacity)
                    }

                    if lateFix || (separateRegistration && showsChecks) {
                        checks(page: shown, groups: [.flipcash])
                            .onAppear { registrationAppearedBelow = true }
                    }
                }
                .onChange(of: page, initial: true) { _, current in
                    if current == nil {
                        revealedWithoutRegistrationFix = false
                        registrationAppearedBelow = false
                    } else if registration?.fix == nil {
                        revealedWithoutRegistrationFix = true
                    }
                }
                // The settings read and the first result land in place, with no animation on
                // either change. These sit inside the animations below so they override them.
                .transaction(value: page == nil) { $0.animation = nil }
                .transaction(value: separateRegistration) { $0.animation = nil }
                .transaction(value: isAwaitingFirstResult) { $0.animation = nil }
                .padding(.bottom, ListRowMetrics.sectionTop)
                .animation(.smooth, value: shown)
                .animation(.smooth, value: isExpanded)
            }
        }
    }

    private func checks(page: NotificationStatus.Page, groups: [NotificationStatus.Group]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(groups, id: \.self) { group in
                let rows = page.rows(in: group)
                if !rows.isEmpty {
                    // Title case, which `SettingsSectionHeader` would uppercase; padded to match it.
                    ListHeader(group.title)
                        .padding(.horizontal, ListRowMetrics.margin)
                        .padding(.top, ListRowMetrics.verticalPadding)
                        .padding(.bottom, 3)
                    CheckGroup(rows: rows, onFix: actions.fix)
                        .padding(.horizontal, ListRowMetrics.margin)
                }
            }
        }
    }

    @ViewBuilder
    private var rows: some View {
        ListRow(
            ProfileSettingsCopy.Settings.manageInSystemSettings,
            action: { actions.fix(.openNotificationSettings) },
            leading: { EmptyView() },
            trailing: { ListRowChevron() }
        )
        .rowPressHighlight(.inline())
        .accessibilityIdentifier("notification-status-manage")

        ListRow(
            NotificationStatusLayout.sendTestTitle(isTestSent: isTestSent),
            action: actions.sendTest,
            leading: { EmptyView() },
            trailing: {
                if isSendingTest {
                    ProgressView()
                }
            }
        )
        .rowPressHighlight(.inline())
        .disabled(!NotificationStatusLayout.canSendTest(page: page, isSendingTest: isSendingTest))
        .accessibilityIdentifier("notification-status-send-test")

        ListRow(
            "Share Report",
            showsDivider: false,
            action: actions.shareReport,
            leading: { EmptyView() },
            trailing: { EmptyView() }
        )
        .rowPressHighlight(.inline())
        .disabled(!canShareReport)
        .accessibilityIdentifier("notification-status-share-report")
    }
}

// MARK: - Summary -

/// The status card, reading Checking until the phone's settings are read. Once they are, while
/// every check passes or the first run is still out, it also folds the checks: a tap opens or
/// closes the groups, and once a run passes its second line counts them.
private struct SummaryCard: View {

    /// `nil` until the phone's settings are read, when the card shows Checking and doesn't fold.
    let page: NotificationStatus.Page?
    let isExpanded: Bool
    let awaitingFirstResult: Bool
    let hint: String?
    let separateRegistration: Bool
    let onToggle: () -> Void

    var body: some View {
        if let hint {
            Button(action: onToggle) {
                card
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")
            .accessibilityHint(hint)
            .accessibilityIdentifier("notification-status-folded")
        } else {
            card
        }
    }

    private var card: some View {
        let summary = (page ?? NotificationStatus.checkingPage()).summary
        return HStack(spacing: ListRowMetrics.gap) {
            StatusMark(status: summary.status, size: .small)

            // Reserve the wrapped result at the current width and text size. Holding just
            // one blank line is insufficient when the title or the count spans several lines.
            ZStack(alignment: .leading) {
                if separateRegistration, page != nil {
                    let result = Self.passingPage
                    text(title: result.summary.title, detail: hint != nil ? NotificationStatusLayout.cardDetail(result) : result.summary.detail)
                        .hidden()
                        .accessibilityHidden(true)
                }
                text(title: summary.title, detail: NotificationStatusLayout.cardDetail(page, awaitingFirstResult: awaitingFirstResult))
                    .contentTransition(.opacity)
            }
            Spacer(minLength: 0)

            // Points down while the passing checks are folded and up once they show, so the
            // card reads as something to open.
            if hint != nil {
                ListRowChevron()
                    .rotationEffect(.degrees(isExpanded ? -90 : 90))
                    .accessibilityHidden(true)
                    .transition(.opacity)
            }
        }
        .padding(16)
        .background(Color.backgroundRow, in: RoundedRectangle(cornerRadius: Metrics.boxRadius, style: .continuous))
        .accessibilityElement(children: .combine)
    }

    private static let passingPage = NotificationStatus.evaluate(
        snapshot: .init(authorization: .authorized), registration: .finished(.ok),
        saved: nil, now: .distantPast
    )

    private func text(title: String, detail: String?) -> some View {
        VStack(alignment: .leading, spacing: ListRowMetrics.subtitleGap) {
            Text(title)
                .font(.appTextMedium)
                .foregroundStyle(Color.textMain)
            Text(detail ?? " ")
                .font(.appTextCaption)
                .foregroundStyle(Color.textSecondary)
                .accessibilityHidden(detail == nil)
        }
    }
}

// MARK: - Rows -

private struct CheckGroup: View {

    let rows: [NotificationStatus.Row]
    let onFix: (NotificationStatus.Fix) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            ForEach(rows) { row in
                CheckRow(row: row, onFix: onFix)
            }
        }
        .padding(16)
        .background(Color.backgroundRow, in: RoundedRectangle(cornerRadius: Metrics.boxRadius, style: .continuous))
    }
}

private struct CheckRow: View {

    let row: NotificationStatus.Row
    let onFix: (NotificationStatus.Fix) -> Void

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        // At accessibility sizes the fix button drops under the text, so the title keeps the
        // full width instead of breaking mid-word beside it.
        if dynamicTypeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 12) {
                label
                fixButton
            }
        } else {
            HStack(spacing: 12) {
                label
                fixButton
            }
        }
    }

    private var label: some View {
        HStack(spacing: 12) {
            StatusMark(status: row.status, size: .small)

            // Every row, Checking included, is as tall as a title over two lines of detail, so a
            // result that wraps doesn't move the rows below it.
            ZStack(alignment: .leading) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: " ")
                        .font(.appTextMessage)
                    Text(verbatim: " ")
                        .font(.appTextCaption)
                        .lineLimit(2, reservesSpace: true)
                }
                .hidden()
                .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text(row.title)
                        .font(.appTextMessage)
                        .foregroundStyle(Color.textMain)
                    if let detail = row.detail {
                        Text(detail)
                            .font(.appTextCaption)
                            .foregroundStyle(Color.textSecondary)
                    }
                }
                .contentTransition(.opacity)
                .accessibilityElement(children: .combine)
            }

            Spacer(minLength: 0)
        }
    }

    @ViewBuilder
    private var fixButton: some View {
        if let fix = row.fix, let fixTitle = row.fixTitle {
            Button {
                onFix(fix)
            } label: {
                Text(fixTitle)
                    .font(.appTextSmall)
                    .foregroundStyle(Color.textAction)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(Capsule().fill(Color.action))
                    // Under 44 pt tall, so the hit area keeps the capsule's corners.
                    .contentShape(.rect)
            }
            .buttonStyle(.pressable)
            .disabled(row.status == .checking)
            .accessibilityIdentifier("notification-status-fix-\(row.check.rawValue)")
            .transition(.opacity)
        }
    }
}

// MARK: - Status Mark -

private struct StatusMark: View {

    enum Size {
        case small
        case large

        var width: CGFloat { self == .small ? 16 : 26 }
        var height: CGFloat { self == .small ? 24 : 40 }
        var glyph: AppFont { self == .small ? .appTextCaption : .appTextMedium }
    }

    let status: NotificationStatus.Status
    let size: Size

    var body: some View {
        ZStack {
            Capsule()
                .fill(color)
            if status == .checking {
                ProgressView()
                    .controlSize(.mini)
                    .tint(Color.textAction)
                    .transition(.opacity)
            } else {
                Image(systemName: glyph)
                    .font(size.glyph)
                    .foregroundStyle(Color.textAction)
                    .contentTransition(.symbolEffect(.replace))
                    .transition(.opacity)
            }
        }
        .frame(width: size.width, height: size.height)
        .accessibilityLabel(Text(status.rawValue))
    }

    private var color: Color {
        switch status {
        case .pass:     .textSuccess
        case .warning:  .textWarning
        case .fail:     .textError
        case .checking: .textSecondary
        }
    }

    private var glyph: String {
        switch status {
        case .pass:           "checkmark"
        case .warning, .fail: "exclamationmark"
        case .checking:       "questionmark"
        }
    }
}

// MARK: - Previews -

private extension NotificationStatus.Page {
    static func preview(
        _ snapshot: NotificationStatus.Snapshot,
        registration: NotificationStatus.Registration = .finished(.ok)
    ) -> Self {
        NotificationStatus.evaluate(snapshot: snapshot, registration: registration, saved: nil, now: .now)
    }
}

#Preview("Working") {
    NavigationStack {
        NotificationStatusContent(
            page: .preview(.init(authorization: .authorized)),
            isExpanded: false,
            isTestSent: false,
            isSendingTest: false,
            canShareReport: true
        )
        .navigationTitle(ProfileSettingsCopy.Page.notifications)
        .toolbarTitleDisplayMode(.inline)
    }
}

#Preview("Working, expanded") {
    NavigationStack {
        NotificationStatusContent(
            page: .preview(.init(authorization: .authorized)),
            isExpanded: true,
            isTestSent: true,
            isSendingTest: false,
            canShareReport: true
        )
        .navigationTitle(ProfileSettingsCopy.Page.notifications)
        .toolbarTitleDisplayMode(.inline)
    }
}

#Preview("Off") {
    NavigationStack {
        NotificationStatusContent(
            page: .preview(.init(authorization: .denied)),
            isExpanded: false,
            isTestSent: false,
            isSendingTest: false,
            canShareReport: true
        )
        .navigationTitle(ProfileSettingsCopy.Page.notifications)
        .toolbarTitleDisplayMode(.inline)
    }
}

#Preview("Things to fix") {
    NavigationStack {
        NotificationStatusContent(
            page: .preview(
                .init(authorization: .authorized, alert: .disabled, sound: .disabled),
                registration: .finished(.invalidPushToken)
            ),
            isExpanded: false,
            isTestSent: false,
            isSendingTest: true,
            canShareReport: true
        )
        .navigationTitle(ProfileSettingsCopy.Page.notifications)
        .toolbarTitleDisplayMode(.inline)
    }
}

#Preview("Checking, before the settings are read") {
    NavigationStack {
        NotificationStatusContent(
            page: nil,
            isExpanded: false,
            isTestSent: false,
            isSendingTest: false,
            canShareReport: false,
            isAwaitingFirstResult: true
        )
        .navigationTitle(ProfileSettingsCopy.Page.notifications)
        .toolbarTitleDisplayMode(.inline)
    }
}

#Preview("Checking, settings read") {
    NavigationStack {
        NotificationStatusContent(
            page: .preview(.init(authorization: .authorized), registration: .checking),
            isExpanded: false,
            isTestSent: false,
            isSendingTest: false,
            canShareReport: true,
            isAwaitingFirstResult: true
        )
        .navigationTitle(ProfileSettingsCopy.Page.notifications)
        .toolbarTitleDisplayMode(.inline)
    }
}
