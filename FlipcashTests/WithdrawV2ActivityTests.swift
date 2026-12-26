//
//  WithdrawV2ActivityTests.swift
//  FlipcashTests
//

import Foundation
import SwiftUI
import Testing
import UIKit
import FlipcashCore
import FlipcashStore
@testable import Flipcash

/// A withdrawal after it is sent: its row in Recent Activity and its Details, fed by feed entries
/// written to the store the way a sync writes them.
@MainActor
@Suite("Withdraw v2 activity", .serialized)
struct WithdrawV2ActivityTests {

    // MARK: - Row copy

    @Test("A withdrawal's row says whether it went through, over where the money went or that it is still going", arguments: [
        (Feed.pending, "Withdrawal", "Processing · Today"),
        (Feed.completed, "Withdrawal", "USDC on Solana · Today"),
        (Feed.withoutSwap, "Withdrawal", "USDC on Solana · Today"),
        (Feed.failed, "Withdrawal failed", "Today"),
        (Feed.pendingWithoutSwap, "Withdrawal", "Processing · Today"),
        (Feed.failedWithoutSwap, "Withdrawal failed", "Today"),
        (Feed.sameMint, "Withdrawal", "Today"),
        (Feed.unknownSwap, "Withdrawal", "USDC on Solana · Today"),
    ])
    func rowContent_byFeedEntry(entry: Activity, title: String, subtitle: String) {
        #expect(WithdrawalRowContent.title(for: entry) == title)
        #expect(WithdrawalRowContent.subtitle(for: entry, time: "Today", now: entry.date.addingTimeInterval(3600)) == subtitle)
    }

    @Test("A completed withdrawal reads Just now for its first minute", arguments: [
        (0.0, "USDC on Solana · Just now"),
        (59.0, "USDC on Solana · Just now"),
        (60.0, "USDC on Solana · Today"),
    ])
    func rowSubtitle_firstMinute_readsJustNow(age: TimeInterval, expected: String) {
        let entry = Feed.completed
        #expect(WithdrawalRowContent.subtitle(for: entry, time: "Today", now: entry.date.addingTimeInterval(age)) == expected)
    }

    @Test("A row on screen stops reading Just now when its first minute ends")
    func row_firstMinuteEnds_dropsJustNow() async throws {
        let sent = Date(timeIntervalSince1970: (Date.now.timeIntervalSince1970 - 54).rounded(.down))
        let host = try Host.rows(RowFeed([Feed.withdrawal(id: .testMint(index: 41), date: sent, swap: .succeeded)]))
        defer { host.close() }

        try await host.waitForText("USDC on Solana · Just now")
        try await host.waitForNoText("Just now")
        #expect(host.contains("USDC on Solana"), "\(host.labels)")
    }

    @Test("A processing withdrawal never reads Just now")
    func rowSubtitle_pendingFirstMinute_readsProcessing() {
        let entry = Feed.pending
        #expect(WithdrawalRowContent.subtitle(for: entry, time: "Today", now: entry.date) == "Processing · Today")
    }

    // MARK: - Store

    @Test("The store gives back each feed entry as the feed sent it", arguments: [
        Feed.pending, Feed.completed, Feed.withoutSwap, Feed.failed, Feed.sameMint, Feed.conversion, Feed.received,
        Feed.pendingWithoutSwap, Feed.failedWithoutSwap, Feed.unknownWithoutSwap, Feed.unknownSwap,
    ])
    func store_roundTripsEntry(entry: Activity) throws {
        let database = try Database(inMemory: .current)
        try database.insertActivities(activities: [entry])

        #expect(try database.getActivity(id: entry.id) == entry)
    }

    @Test("A withdrawal re-sent without its swap drops the stored one")
    func store_swapRemoved_dropsStoredSwap() throws {
        let database = try Database(inMemory: .current)
        try database.insertActivities(activities: [Feed.completed])
        try database.insertActivities(activities: [Feed.withdrawal(id: Feed.completed.id, swap: nil)])

        #expect(try database.getActivity(id: Feed.completed.id)?.swapMetadata == nil)
    }

    @Test("A withdrawal is asked about again until its swap settles; settled and unrelated rows are not")
    func pendingIDs_includeUnsettledWithdrawals() throws {
        let database = try Database(inMemory: .current)
        let entryDone = Feed.withdrawal(id: .testMint(index: 40), state: .completed, swap: .pending)
        try database.insertActivities(activities: [
            Feed.pending, entryDone, Feed.completed, Feed.withoutSwap, Feed.failed, Feed.conversion, Feed.received,
        ])

        #expect(Set(try database.getPendingActivityIDs()) == [Feed.pending.id, entryDone.id])
    }

    @Test("Without a swap, a pending withdrawal is asked about again and a failed one is not")
    func pendingIDs_withoutSwap_followEntryState() throws {
        let database = try Database(inMemory: .current)
        try database.insertActivities(activities: [Feed.pendingWithoutSwap, Feed.failedWithoutSwap, Feed.withoutSwap])

        #expect(try database.getPendingActivityIDs() == [Feed.pendingWithoutSwap.id])
    }

    @Test("The next sync pages from a failed withdrawal when it is the newest settled entry")
    func latestID_includesFailedWithdrawal() throws {
        let database = try Database(inMemory: .current)
        let newest = Feed.withdrawal(id: .testMint(index: 42), state: .failed, date: Feed.date.addingTimeInterval(1), swap: nil)
        try database.insertActivities(activities: [Feed.completed, newest])

        #expect(try database.getLatestActivityID() == newest.id)
    }

    // MARK: - Recent Activity

    @Test("Recent Activity shows a completed, a processing and a failed withdrawal, and leaves other rows alone")
    func recentActivity_showsEachWithdrawal() async throws {
        let host = try Host.money([Feed.pending, Feed.completed, Feed.failed, Feed.conversion, Feed.received])
        defer { host.close() }

        try await host.waitForText("Processing · Today")
        try await host.waitForText("USDC on Solana · Today")
        try await host.waitForText("Withdrawal failed")
        let rows = host.rows
        #expect(rows.count == 5)
        #expect(rows.filter { $0.contains("Withdrawal") }.count == 3, "\(rows)")
        #expect(rows.contains { $0.contains("USDC on Solana") && $0.contains("$10.00") }, "\(rows)")
        #expect(rows.contains { $0.contains("Received") && !$0.contains("Solana") }, "\(rows)")
        #expect(rows.last?.contains("Withdrawal") == false, "\(rows)")
    }

    @Test("A new withdrawal takes the top row, and a settled one updates where it is")
    func recentActivity_newAndSettledRows() async throws {
        let host = try Host.money([Feed.pending, Feed.received])
        defer { host.close() }
        try await host.waitForText("Processing · Today")

        try host.feed([Feed.settled])
        try await host.waitForText("USDC on Solana · Today")
        #expect(!host.contains("Processing"), "\(host.rows)")
        #expect(host.rows.count == 2)

        try host.feed([Feed.withdrawal(id: .testMint(index: 41), date: .now, swap: .succeeded)])
        try await host.waitForText("USDC on Solana · Just now")
        #expect(host.rows.count == 3)
        #expect(host.rows.first?.contains("Just now") == true, "\(host.rows)")
    }

    @Test("A new row is in place at once, even when the caller reloads inside an animation")
    func recentActivity_newRow_isNotAnimated() async throws {
        let feed = RowFeed([Feed.withoutSwap, Feed.received])
        let host = try Host.rows(feed)
        defer { host.close() }
        try await host.waitForText("Received")
        let before = host.capture()

        // Long enough that a row still moving or fading differs from one at rest.
        withAnimation(.linear(duration: 6)) { feed.activities.insert(Feed.failed, at: 0) }
        try await host.waitForText("Withdrawal failed")
        try await Task.sleep(for: .milliseconds(500))
        let early = host.capture()
        try await Task.sleep(for: .seconds(7))
        let settled = host.capture()

        #expect(before != settled, "The capture does not see the new row")
        #expect(early == settled, "The rows were still moving half a second in")
    }

    @Test("Tapping a withdrawal's row opens Withdrawal Details")
    func recentActivity_tap_opensWithdrawalDetails() async throws {
        let host = try Host.money([Feed.completed])
        defer { host.close() }
        try await host.waitForText("USDC on Solana · Today")

        let row = try #require(host.elements.first { $0.accessibilityLabel?.contains("USDC on Solana") == true })
        #expect(row.accessibilityActivate())
        try await host.waitForTitle("Withdrawal Details")
    }

    // MARK: - Details

    @Test("Completed Details show the status, the date and the amounts the entry carries")
    func details_completed_showsResultRows() async throws {
        let host = try Host.details(Feed.completed)
        defer { host.close() }

        try await host.waitForTitle("Withdrawal Details")
        try await host.waitForRow("Status", "Completed")
        try await host.waitForRow("Date", TransactionDetailsScreen.withdrawalDate(Feed.completed.date))
        try await host.waitForRow("Withdrawal amount", "$10.00")
        try await host.waitForRow("Fee", "$0.50")
        try await host.waitForRow("Amount sent", "$9.50")
        host.expectNoDroppedRows()
    }

    @Test("A withdrawal from the shipped flow opens with the same rows, less the amounts its entry never carried")
    func details_withoutSwap_hidesFeeAndSent() async throws {
        let host = try Host.details(Feed.withoutSwap)
        defer { host.close() }

        try await host.waitForTitle("Withdrawal Details")
        try await host.waitForRow("Status", "Completed")
        try await host.waitForRow("Date", TransactionDetailsScreen.withdrawalDate(Feed.withoutSwap.date))
        try await host.waitForRow("Withdrawal amount", "$10.00")
        #expect(!host.contains("Fee"), "\(host.labels)")
        #expect(!host.contains("Amount sent"), "\(host.labels)")
        host.expectNoDroppedRows()
    }

    @Test("Failed Details read Failed on the processing layout")
    func details_failed_showsNoResult() async throws {
        let host = try Host.details(Feed.failed)
        defer { host.close() }

        try await host.waitForRow("Status", "Failed")
        try await host.waitForRow("Withdrawal amount", "$10.00")
        #expect(!host.contains("Amount sent"), "\(host.labels)")
        host.expectNoDroppedRows()
    }

    @Test("Details of a withdrawal whose swap doesn't say how it went claim no result")
    func details_unknownSwap_showsNoResult() async throws {
        let host = try Host.details(Feed.unknownSwap)
        defer { host.close() }

        try await host.waitForRow("Status", TransactionStatus.unknown.label)
        try await host.waitForRow("Withdrawal amount", "$10.00")
        #expect(!host.contains("Completed"), "\(host.labels)")
        #expect(!host.contains("Amount sent"), "\(host.labels)")
        host.expectNoDroppedRows()
    }

    @Test("Money drops its own Processing row once the feed lists this withdrawal, and for nothing else", arguments: [
        (Feed.withdrawal(id: .testMint(index: 20), state: .pending, swap: .pending), 0, true),
        // The server's clock can run behind the phone's.
        (Feed.withdrawal(id: .testMint(index: 20), state: .pending, swap: .pending), 60, true),
        (Feed.withdrawal(id: .testMint(index: 20), state: .pending, swap: nil), 0, true),
        // The server completes its record at commit, so only the swap tells it is still processing.
        (Feed.withdrawal(id: .testMint(index: 20), state: .completed, swap: .pending), 60, true),
        (Feed.withdrawal(id: .testMint(index: 20), state: .completed, swap: .pending), 300, true),
        // A swap that landed leaves the row to the server's own record, which is still pending.
        (Feed.withdrawal(id: .testMint(index: 20), state: .pending, swap: .succeeded), 60, true),
        // Past what two clocks may differ by.
        (Feed.withdrawal(id: .testMint(index: 20), state: .completed, swap: .pending), 301, false),
        (Feed.withdrawal(id: .testMint(index: 20), state: .pending, swap: .pending), 301, false),
        // Settled, so the earlier time is real however close it is.
        (Feed.withdrawal(id: .testMint(index: 20), state: .completed, swap: .succeeded), 60, false),
        (Feed.withdrawal(id: .testMint(index: 20), state: .completed, swap: .failed), 60, false),
        (Feed.unknownSwap, 60, false),
        (Feed.settled, -1, true),
        (Feed.settledAsFailed, -1, true),
        // Settled before this swipe, so it is an earlier withdrawal of the same amount.
        (Feed.settled, 1, false),
        (Feed.failed, 1, false),
        (Feed.sameMint, -1, false),
        (Feed.conversion, -600, false),
        (Feed.received, -600, false),
    ] as [(Activity, TimeInterval, Bool)])
    func processing_isListed(row: Activity, swipedAfterRow: TimeInterval, expected: Bool) {
        let processing = WithdrawSubmissionCoordinator.Processing(
            startedAt: Feed.date.addingTimeInterval(swipedAfterRow), amountQuarks: 10_000_000
        )
        #expect(processing.isListed(in: [row]) == expected)
        #expect(!processing.isListed(in: []))
    }

    @Test("The row Money draws before the feed has one reads as a pending withdrawal of the amount")
    func processing_activity_isPendingWithdrawal() {
        let processing = WithdrawSubmissionCoordinator.Processing(startedAt: Feed.date, amountQuarks: 10_000_000)
        let row = processing.activity(at: .oneToOne)
        #expect(row.state == .pending)
        #expect(row.kind == .withdrew)
        #expect(row.date == Feed.date)
        #expect(row.exchangedFiat.nativeAmount == .usd(10))
        #expect(row.id == processing.activity(at: .oneToOne).id)
    }

    @Test("Processing Details turn into completed ones in place when the feed settles the withdrawal", arguments: [
        (Feed.settled, "Completed", true),
        (Feed.settledAsFailed, "Failed", false),
    ])
    func details_pendingSettlesWhileOpen(update: Activity, status: String, showsSent: Bool) async throws {
        let host = try Host.details(Feed.pending)
        defer { host.close() }
        try await host.waitForRow("Status", "Processing")
        #expect(!host.contains("Amount sent"), "\(host.labels)")

        // Another entry changing leaves the open one alone.
        try host.feed([Feed.received])
        try await Task.sleep(for: .milliseconds(300))
        #expect(host.hasRow("Status", "Processing"), "\(host.labels)")

        try host.feed([update])
        try await host.waitForRow("Status", status)
        #expect(!host.contains("Processing"), "\(host.labels)")
        #expect(host.contains("Amount sent") == showsSent, "\(host.labels)")
        #expect(host.title == "Withdrawal Details")
        host.expectNoDroppedRows()
    }

    @Test("Open Details ask the feed about a processing withdrawal, show its result and stop asking")
    func details_pending_settlesFromItsOwnSync() async throws {
        let feed = StubHistoryFeed(items: [Feed.settled])
        let host = try Host.details(Feed.pending, historyFeed: feed.feed)
        defer { host.close() }

        try await host.waitForRow("Status", "Completed")
        #expect(feed.itemRequests == 1)
    }

    @Test("Details of a settled withdrawal ask the feed nothing")
    func details_settled_doesNotSync() async throws {
        let feed = StubHistoryFeed(items: [])
        let host = try Host.details(Feed.completed, historyFeed: feed.feed)
        defer { host.close() }

        try await host.waitForRow("Status", "Completed")
        try await Task.sleep(for: .milliseconds(300))
        #expect(feed.entryRequests == 0)
    }

    // MARK: - Sandbox

    @Test("The sandbox still opens its entry screen on an offline container")
    func sandbox_offline_showsEntry() async throws {
        #expect(Container.mock.client.network == .offline)
        let host = try Host.sandbox()
        defer { host.close() }

        try await host.waitForText("Enter up to $254.65")
    }

    @Test("Other entries keep the Details they have today", arguments: [Feed.received, Feed.conversion])
    func details_unrelatedEntry_isUnchanged(entry: Activity) async throws {
        let host = try Host.details(entry)
        defer { host.close() }

        try await host.waitForTitle("Details")
        try await host.waitForRow("Status", "Completed")
        try await host.waitForText("Copy transaction ID")
        #expect(!host.contains("Withdrawal amount"), "\(host.labels)")
    }

    @Test("A withdrawal's date reads month, day, year and time")
    func withdrawalDate_format() throws {
        let date = try #require(Calendar.current.date(from: DateComponents(year: 2026, month: 11, day: 22, hour: 9, minute: 41)))
        // The system puts a narrow no-break space before AM.
        #expect(TransactionDetailsScreen.withdrawalDate(date).replacing("\u{202F}", with: " ") == "Nov 22, 2026 · 9:41 AM")
    }
}

// MARK: - Feed entries

/// Feed entries of a $10.00 withdrawal, and the rows around it.
private enum Feed {

    static let pending = withdrawal(id: .testMint(index: 1), state: .pending, swap: .pending)
    static let settled = withdrawal(id: .testMint(index: 1), swap: .succeeded)
    static let settledAsFailed = withdrawal(id: .testMint(index: 1), swap: .failed)
    static let completed = withdrawal(id: .testMint(index: 2), swap: .succeeded)
    static let withoutSwap = withdrawal(id: .testMint(index: 3), swap: nil)
    static let failed = withdrawal(id: .testMint(index: 4), swap: .failed)

    static let pendingWithoutSwap = withdrawal(id: .testMint(index: 8), state: .pending, swap: nil)
    static let failedWithoutSwap = withdrawal(id: .testMint(index: 9), state: .failed, swap: nil)
    static let unknownWithoutSwap = withdrawal(id: .testMint(index: 10), state: .unknown, swap: nil)

    /// Completed with an amount sent, though its swap's state is one this build can't read.
    static let unknownSwap = Activity(
        id: .testMint(index: 11),
        state: .completed,
        kind: .withdrew,
        title: "Withdrew",
        exchangedFiat: tenDollars,
        date: date,
        metadata: .swap(swap(.unknown, sent: true))
    )

    /// Currency Info sends a currency out as itself.
    static let sameMint = Activity(
        id: .testMint(index: 5),
        state: .completed,
        kind: .withdrew,
        title: "Withdrew",
        exchangedFiat: ExchangedFiat(
            onChainAmount: TokenAmount(quarks: 10_000_000_000, mint: .jeffy),
            nativeAmount: .usd(10),
            // The store works the rate out from the amounts: $10 for one token.
            currencyRate: Rate(fx: 10, currency: .usd)
        ),
        date: date,
        metadata: nil
    )
    static let conversion = Activity(
        id: .testMint(index: 6),
        state: .completed,
        kind: .swapped,
        title: "Converted",
        exchangedFiat: tenDollars,
        date: date.addingTimeInterval(-60),
        metadata: .swap(swap(.succeeded))
    )
    static let received = Activity(
        id: .testMint(index: 7),
        state: .completed,
        kind: .received,
        title: "Received",
        exchangedFiat: tenDollars,
        date: date.addingTimeInterval(-120),
        metadata: nil
    )

    /// Two minutes ago, on a whole second so it survives the store, and today unless that was yesterday.
    static let date: Date = {
        let recent = Date(timeIntervalSince1970: (Date.now.timeIntervalSince1970 - 120).rounded(.down))
        return max(recent, Calendar.current.startOfDay(for: .now))
    }()

    private static let tenDollars = ExchangedFiat(nativeAmount: .usd(10), rate: .oneToOne)

    static func withdrawal(
        id: PublicKey,
        state: Activity.State = .completed,
        date: Date = date,
        swap swapState: Activity.SwapMetadata.State?
    ) -> Activity {
        Activity(
            id: id,
            state: state,
            kind: .withdrew,
            title: "Withdrew",
            exchangedFiat: tenDollars,
            date: date,
            metadata: swapState.map { .swap(swap($0)) }
        )
    }

    /// $10.00 of Dollars to USDC for $0.50. What arrives is known only once the swap succeeds.
    private static func swap(_ state: Activity.SwapMetadata.State, sent: Bool = false) -> Activity.SwapMetadata {
        let sent = sent || state == .succeeded
        return Activity.SwapMetadata(
            fromMint: .usdf,
            fromQuarks: 10_000_000,
            fromFiat: .usd(10),
            toMint: .usdc,
            toQuarks: sent ? 9_500_000 : nil,
            toFiat: sent ? .usd(9.5) : nil,
            fee: .usd(0.5),
            state: state
        )
    }
}

/// The activities a hosted Recent Activity section shows.
@MainActor
@Observable
private final class RowFeed {
    var activities: [Activity]

    init(_ activities: [Activity]) {
        self.activities = activities
    }
}

// MARK: - Hosting

/// A screen in an iPhone-sized window over its own store, read through its accessibility tree.
@MainActor
private final class Host {

    private let window: UIWindow
    private let sessionContainer: SessionContainer

    private init(_ sessionContainer: SessionContainer, _ view: some View) {
        UIAccessibility.enableForHostedTests()
        self.sessionContainer = sessionContainer
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        window = scene.map(UIWindow.init(windowScene:)) ?? UIWindow()
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        window.rootViewController = UIHostingController(
            rootView: view
                .injectingEnvironment(from: sessionContainer)
                .injectingEnvironment(from: Container.mock)
                // A bare hosting controller reads `.background`, unlike the app's own scene.
                .environment(\.scenePhase, .active)
        )
        window.makeKeyAndVisible()
    }

    /// The Money tab over `activities`.
    static func money(_ activities: [Activity]) throws -> Host {
        let sessionContainer = try container(activities)
        let host = Host(sessionContainer, HomeTabView())
        sessionContainer.appRouter.showTab(.wallet)
        return host
    }

    /// Details opened on `activity`, which is stored too.
    static func details(_ activity: Activity, historyFeed: HistoryController.Feed? = nil) throws -> Host {
        Host(
            try container([activity], historyFeed: historyFeed),
            NavigationStack { TransactionDetailsScreen(activity: activity) }
        )
    }

    /// The Withdraw v2 sandbox as a plain `--withdraw-v2-sandbox` launch shows it.
    static func sandbox() throws -> Host {
        Host(try container([]), WithdrawV2Sandbox(container: .mock))
    }

    /// Recent Activity on its own, over whatever `feed` holds.
    static func rows(_ feed: RowFeed) throws -> Host {
        struct Section: View {
            let feed: RowFeed

            var body: some View {
                VStack {
                    RecentActivitySection(activities: feed.activities, rowStyle: .money) {}
                    Spacer()
                }
            }
        }
        return Host(try container([]), Section(feed: feed))
    }

    private static func container(
        _ activities: [Activity],
        historyFeed: HistoryController.Feed? = nil
    ) throws -> SessionContainer {
        let sessionContainer = try SessionContainer.makeTest(holdings: [], historyFeed: historyFeed) { try $0.insertActivities(activities: activities) }
        sessionContainer.ratesController.configureTestRates(balanceCurrency: .usd, rates: [.oneToOne])
        return sessionContainer
    }

    func close() {
        window.isHidden = true
    }

    /// Writes `activities` to the store the way a sync does.
    func feed(_ activities: [Activity]) throws {
        try sessionContainer.database.transaction { try $0.insertActivities(activities: activities) }
    }

    /// The window as it is drawn right now, mid-animation included.
    func capture() -> Data? {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(bounds: window.bounds, format: format).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: false)
        }.pngData()
    }

    // MARK: Reading

    var elements: [NSObject] {
        func walk(_ object: NSObject, depth: Int) -> [NSObject] {
            guard depth < 40 else { return [] }
            if let view = object as? UIView, view.isHidden || view.alpha <= 0.01 { return [] }
            var found = object.isAccessibilityElement ? [object] : []
            for case let element as NSObject in object.accessibilityElements ?? [] {
                found += walk(element, depth: depth + 1)
            }
            if let view = object as? UIView {
                for subview in view.subviews { found += walk(subview, depth: depth + 1) }
            }
            return found
        }
        // A hosting view lists the same element as a child and through its subviews.
        var seen: Set<ObjectIdentifier> = []
        return walk(window, depth: 0).filter { seen.insert(ObjectIdentifier($0)).inserted }
    }

    var labels: [String] {
        elements.map { [$0.accessibilityLabel, $0.accessibilityValue].compactMap(\.self).joined(separator: ", ") }
    }

    /// The labels of the activity rows, top first.
    var rows: [String] {
        elements
            .filter { Self.identifier(of: $0) == "recent-activity-row" }
            .sorted { $0.accessibilityFrame.minY < $1.accessibilityFrame.minY }
            .compactMap(\.accessibilityLabel)
    }

    /// SwiftUI's elements answer `accessibilityIdentifier` without adopting `UIAccessibilityIdentification`.
    private static func identifier(of element: NSObject) -> String? {
        guard element.responds(to: NSSelectorFromString("accessibilityIdentifier")) else { return nil }
        return element.value(forKey: "accessibilityIdentifier") as? String
    }

    var title: String? {
        window.descendants(of: UINavigationBar.self).compactMap { $0.topItem?.title }.last
    }

    func contains(_ text: String) -> Bool {
        labels.contains { $0.contains(text) }
    }

    /// Whether `label` and `value` read as one row, or as two neighbours.
    func hasRow(_ label: String, _ value: String) -> Bool {
        let labels = labels
        return labels.contains { $0.hasPrefix(label) && $0.hasSuffix(value) }
            || zip(labels, labels.dropFirst()).contains { $0 == label && $1 == value }
    }

    /// Records an issue for any row the new Details leave out.
    func expectNoDroppedRows() {
        for dropped in ["To Solana address", "Transaction ID", "Conversion fees", "Conversion price change", "View Transaction"] {
            #expect(!labels.contains { $0.localizedCaseInsensitiveContains(dropped) }, "\(dropped) shows: \(labels)")
        }
    }

    // MARK: Waiting

    func waitForText(_ text: String) async throws {
        try await wait(for: text) { self.contains(text) }
    }

    func waitForNoText(_ text: String) async throws {
        try await wait(for: "end of \(text)") { !self.contains(text) }
    }

    func waitForRow(_ label: String, _ value: String) async throws {
        try await wait(for: "\(label): \(value)") { self.hasRow(label, value) }
    }

    func waitForTitle(_ title: String) async throws {
        try await wait(for: "title \(title)") { self.title == title }
    }

    private func wait(for what: String, until isReady: @escaping () -> Bool) async throws {
        do {
            try await waitUntil(timeout: .seconds(15)) {
                self.window.layoutIfNeeded()
                return isReady()
            }
        } catch {
            Issue.record("No \(what). Title: \(title ?? "-"), labels: \(labels), \(UIAccessibility.hostedTestsState)")
            throw error
        }
    }
}
