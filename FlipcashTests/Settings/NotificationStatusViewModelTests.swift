//
//  NotificationStatusViewModelTests.swift
//  FlipcashTests
//

import Foundation
import Testing
import FlipcashCore
import FlipcashUI
@testable import Flipcash

@MainActor
@Suite("NotificationStatusViewModel")
struct NotificationStatusViewModelTests {
    private typealias Gate<Value: Sendable> = NotificationCheckGate<Value>

    @Test("Check again shows every row as Checking, registers again, then settles")
    func checkAgainRerunsEveryCheck() async {
        let settings = Gate<NotificationStatus.Snapshot>(.init(authorization: .authorized))
        let registration = Gate<NotificationStatus.Registration>(.finished(.ok))
        let model = NotificationStatusViewModel(
            pushController: .mock,
            readSettings: { await settings.next() },
            registrationCheck: { _ in await registration.next() },
            recheckPause: .zero
        )

        await model.runChecks()
        await until { !model.isRunning }
        #expect(registration.calls == 1)
        #expect(model.page?.foldedTitle == "4 checks passed")

        settings.holdsNext = true
        registration.holdsNext = true
        let run = Task { await model.checkAgain() }
        await until { settings.isHolding && registration.isHolding }

        #expect(registration.calls == 2)
        #expect(model.isRunning)
        #expect(model.page?.rows.map(\.check) == NotificationStatus.Check.allCases)
        #expect(model.page?.rows.allSatisfy { $0.status == .checking } == true)

        settings.release()
        registration.release()
        await run.value

        #expect(!model.isRunning)
        #expect(model.page?.rows.allSatisfy { $0.status == .pass } == true)
    }

    @Test("Check again keeps the last summary until its run finishes; only the first run shows Checking")
    func checkAgainKeepsSummary() async {
        let settings = Gate<NotificationStatus.Snapshot>(.init(authorization: .authorized))
        let registration = Gate<NotificationStatus.Registration>(.finished(.ok))
        registration.holdsNext = true
        let model = NotificationStatusViewModel(
            pushController: .mock,
            readSettings: { await settings.next() },
            registrationCheck: { _ in await registration.next() },
            recheckPause: .zero
        )

        let firstRun = Task { await model.runChecks() }
        await until { registration.isHolding }
        #expect(model.page?.summary.title == "Checking…")
        registration.release()
        await firstRun.value
        await until { !model.isRunning }
        let lastSummary = model.page?.summary
        #expect(lastSummary?.title == "Notifications are working")

        settings.value = .init(authorization: .authorized, alertStyle: .none)
        registration.holdsNext = true
        let run = Task { await model.checkAgain() }
        await until { registration.isHolding }
        #expect(model.isRunning)
        #expect(model.page?.summary == lastSummary)

        registration.release()
        await run.value

        #expect(model.page?.summary.title == "1 thing to check")
    }

    @Test("Check again does nothing while a run is in progress")
    func checkAgainWhileRunning() async {
        let registration = Gate<NotificationStatus.Registration>(.finished(.ok))
        registration.holdsNext = true
        let model = NotificationStatusViewModel(
            pushController: .mock,
            readSettings: { .init(authorization: .authorized) },
            registrationCheck: { _ in await registration.next() },
            recheckPause: .zero
        )

        await model.runChecks()
        await until { registration.isHolding }
        await model.checkAgain()

        #expect(registration.calls == 1)
        registration.release()
    }

    @Test("A return to the foreground re-reads the phone's settings without registering again")
    func foregroundRereadsSettingsOnly() async {
        var snapshot = NotificationStatus.Snapshot(authorization: .authorized)
        let registration = Gate<NotificationStatus.Registration>(.finished(.ok))
        let model = NotificationStatusViewModel(
            pushController: .mock,
            readSettings: { snapshot },
            registrationCheck: { _ in await registration.next() },
            recheckPause: .zero
        )

        await model.runChecks()
        await until { !model.isRunning }
        #expect(model.page?.foldedTitle == "4 checks passed")

        snapshot = .init(authorization: .authorized, alertStyle: .none)
        await model.rereadSettings()

        #expect(registration.calls == 1, "AddToken runs only on open and on Check Again")
        #expect(!model.isRunning)
        #expect(model.page?.rows.first { $0.check == .display }?.status == .warning)
        #expect(model.page?.rows.first { $0.check == .registration }?.status == .pass)
    }

    @Test("A transport failure after a saved ok is a warning, though the attempt saved its own failure first")
    func transportAfterSavedOKWarns() async throws {
        let defaults = try #require(UserDefaults(suiteName: "NotificationStatusViewModelTests.\(UUID())"))
        let store = NotificationRegistrationStore(defaults: defaults, owner: KeyPair.mock.publicKey)
        let okAt = Date.now.addingTimeInterval(-300)
        store.save(.ok, source: .login, at: okAt)

        let model = NotificationStatusViewModel(
            pushController: .mock,
            readSettings: { .init(authorization: .authorized) },
            registrationCheck: { _ in
                // What PushController does: the failed attempt saves before the page reads anything.
                store.save(.transport, source: .statusPage)
                return .finished(.transport)
            },
            savedRegistration: { store.record },
            recheckPause: .zero
        )

        await model.runChecks()
        await until { !model.isRunning }

        let row = try #require(model.page?.rows.first { $0.check == .registration })
        #expect(store.record?.result == .transport)
        #expect(row.status == .warning)
        #expect(row.title == "Registered for Push")
        #expect(row.detail == "Couldn't reach Flipcash\nLast confirmed 5 minutes ago")
        #expect(model.page?.summary.status == .warning)
    }

    @Test("Check again after a rejected push token deletes the local token first")
    func checkAgainAfterInvalidTokenDeletesToken() async {
        var deletions: [Bool] = []
        let model = NotificationStatusViewModel(
            pushController: .mock,
            readSettings: { .init(authorization: .authorized) },
            registrationCheck: { deletingToken in
                deletions.append(deletingToken)
                return deletions.count == 1 ? .finished(.invalidPushToken) : .finished(.ok)
            },
            recheckPause: .zero
        )

        await model.runChecks()
        await until { !model.isRunning }
        await model.checkAgain()
        await model.checkAgain()

        #expect(deletions == [false, true, false])
    }

    @Test("Closing the page mid-run cancels the attempt and shows no result for it")
    func stopDropsTheRun() async {
        let registration = Gate<NotificationStatus.Registration>(.finished(.transport))
        registration.holdsNext = true
        var wasCancelled = false
        let model = NotificationStatusViewModel(
            pushController: .mock,
            readSettings: { .init(authorization: .authorized) },
            registrationCheck: { _ in
                let result = await registration.next()
                wasCancelled = Task.isCancelled
                return result
            },
            recheckPause: .zero
        )

        await model.runChecks()
        await until { registration.isHolding }
        model.stop()
        registration.release()
        await until { wasCancelled }

        #expect(model.registration == .checking)
        #expect(model.page?.rows.allSatisfy { $0.status != .fail && $0.status != .warning } == true)
    }

    @Test("Turn On re-runs registration only when permission is granted", arguments: [true, false])
    func turnOnRegistersOnlyWhenGranted(granted: Bool) async {
        var snapshot = NotificationStatus.Snapshot(authorization: .notDetermined)
        let registration = Gate<NotificationStatus.Registration>(.noAPNsToken)
        let model = NotificationStatusViewModel(
            pushController: .mock,
            readSettings: { snapshot },
            registrationCheck: { _ in await registration.next() },
            requestAuthorization: {
                snapshot = .init(authorization: granted ? .authorized : .denied)
                return granted
            },
            recheckPause: .zero
        )

        await model.runChecks()
        await until { !model.isRunning }
        #expect(registration.calls == 1)

        await model.perform(.requestAuthorization)
        await until { !model.isRunning }

        #expect(registration.calls == (granted ? 2 : 1))
        #expect(model.snapshot?.authorization == (granted ? .authorized : .denied))
    }

    @Test("Try Again keeps the last summary until registration finishes again")
    func tryAgainKeepsSummary() async {
        let registration = Gate<NotificationStatus.Registration>(.finished(.unknown))
        let model = NotificationStatusViewModel(
            pushController: .mock,
            readSettings: { .init(authorization: .authorized) },
            registrationCheck: { _ in await registration.next() },
            recheckPause: .zero
        )

        await model.runChecks()
        await until { !model.isRunning }
        let lastSummary = model.page?.summary
        #expect(lastSummary?.status == .fail)
        #expect(lastSummary?.detail == "Checked just now")

        registration.value = .finished(.ok)
        registration.holdsNext = true
        await model.perform(.retryRegistration)
        await until { registration.isHolding }

        #expect(model.isRunning)
        #expect(model.page?.rows.first { $0.check == .registration }?.status == .checking)
        #expect(model.page?.summary == lastSummary)

        registration.release()
        await until { !model.isRunning }
        #expect(model.page?.summary.title == "Notifications are working")
    }

    @Test("Turn On, once granted, keeps the summary from before the tap until registration finishes")
    func turnOnKeepsSummary() async {
        var snapshot = NotificationStatus.Snapshot(authorization: .notDetermined)
        let registration = Gate<NotificationStatus.Registration>(.noAPNsToken)
        let model = NotificationStatusViewModel(
            pushController: .mock,
            readSettings: { snapshot },
            registrationCheck: { _ in await registration.next() },
            requestAuthorization: {
                snapshot = .init(authorization: .authorized)
                return true
            },
            recheckPause: .zero
        )

        await model.runChecks()
        await until { !model.isRunning }
        let lastSummary = model.page?.summary
        #expect(lastSummary?.status == .fail)

        registration.value = .finished(.ok)
        registration.holdsNext = true
        await model.perform(.requestAuthorization)
        await until { registration.isHolding }

        #expect(model.isRunning)
        #expect(model.page?.summary == lastSummary)

        registration.release()
        await until { !model.isRunning }
        #expect(model.page?.summary.title == "Notifications are working")
    }

    @Test(
        "A test send shows its result and only an ok switches the button to Send Again",
        arguments: [NotificationStatus.TestResult.sent, .transport, .failed]
    )
    func sendTestResult(result: NotificationStatus.TestResult) async {
        let send = Gate<NotificationStatus.TestResult>(result)
        send.holdsNext = true
        let model = NotificationStatusViewModel(
            pushController: .mock,
            readSettings: { .init(authorization: .authorized) },
            registrationCheck: { _ in .finished(.ok) },
            sendTestPush: { await send.next() },
            recheckPause: .zero
        )
        await model.runChecks()

        let run = Task { await model.sendTest() }
        await until { send.isHolding }
        #expect(model.isSendingTest)

        send.release()
        #expect(await run.value == result)
        #expect(!model.isSendingTest)
        #expect(model.isTestSent == (result == .sent))
    }

    @Test(
        "A failed send after one that worked keeps Send Again",
        arguments: [NotificationStatus.TestResult.transport, .failed]
    )
    func failedSendKeepsSendAgain(failure: NotificationStatus.TestResult) async {
        var next = NotificationStatus.TestResult.sent
        let model = NotificationStatusViewModel(
            pushController: .mock,
            readSettings: { .init(authorization: .authorized) },
            registrationCheck: { _ in .finished(.ok) },
            sendTestPush: { next },
            recheckPause: .zero
        )
        await model.runChecks()

        #expect(await model.sendTest() == .sent)
        #expect(model.isTestSent)

        next = failure
        #expect(await model.sendTest() == failure)
        #expect(model.isTestSent)
    }

    @Test("A test send does nothing once permission has gone away")
    func sendTestAfterPermissionLost() async {
        var snapshot = NotificationStatus.Snapshot(authorization: .authorized)
        let send = Gate<NotificationStatus.TestResult>(.sent)
        let model = NotificationStatusViewModel(
            pushController: .mock,
            readSettings: { snapshot },
            registrationCheck: { _ in .finished(.ok) },
            sendTestPush: { await send.next() },
            recheckPause: .zero
        )
        await model.runChecks()

        snapshot = .init(authorization: .denied)
        #expect(await model.sendTest() == nil)
        #expect(send.calls == 0)
        #expect(model.page?.summary.title == "Notifications are off")
    }

    // MARK: - First run -

    /// Whether the page shows the per-check groups, as the screen decides it from the model.
    private func showsChecks(_ model: NotificationStatusViewModel) -> Bool {
        NotificationStatusLayout.showsChecks(
            model.page,
            isExpanded: model.isExpanded,
            awaitingFirstResult: model.isAwaitingFirstResult
        )
    }

    private func cardDetail(_ model: NotificationStatusViewModel) -> String? {
        NotificationStatusLayout.cardDetail(model.page, awaitingFirstResult: model.isAwaitingFirstResult)
    }

    private func foldsChecks(_ model: NotificationStatusViewModel) -> Bool {
        NotificationStatusLayout.foldsChecks(model.page, awaitingFirstResult: model.isAwaitingFirstResult)
    }

    private func showsActions(_ model: NotificationStatusViewModel) -> Bool {
        NotificationStatusLayout.showsActions(page: model.page)
    }

    private func canSendTest(_ model: NotificationStatusViewModel) -> Bool {
        NotificationStatusLayout.canSendTest(page: model.page, isSendingTest: model.isSendingTest)
    }

    private func fixes(_ model: NotificationStatusViewModel) -> [NotificationStatus.Fix] {
        guard showsChecks(model) else { return [] }
        return model.page?.rows.filter { $0.status != .checking }.compactMap(\.fix) ?? []
    }

    @Test("Before the phone's settings are read, only the Checking card shows and nothing registers yet")
    func firstRun_beforeSettingsRead_cardOnly() async {
        let settings = Gate<NotificationStatus.Snapshot>(.init(authorization: .authorized))
        settings.holdsNext = true
        let registration = Gate<NotificationStatus.Registration>(.finished(.ok))
        let model = NotificationStatusViewModel(
            pushController: .mock,
            readSettings: { await settings.next() },
            registrationCheck: { _ in await registration.next() },
            recheckPause: .zero
        )

        let run = Task { await model.runChecks() }
        await until { settings.isHolding }
        // Registration only starts after the settings are read, so a server result can't land first.
        #expect(registration.calls == 0)
        #expect(model.page == nil)
        #expect(!showsActions(model))
        #expect(!foldsChecks(model))
        #expect(!showsChecks(model))
        #expect(fixes(model).isEmpty)
        #expect(!canSendTest(model))
        #expect(NotificationStatusLayout.footer(page: model.page) == nil)
        #expect(cardDetail(model) == nil)

        // A tap can't reach the card yet, and an open flag set anyway doesn't show the checks.
        model.isExpanded = true
        #expect(!showsChecks(model))
        model.isExpanded = false

        settings.release()
        await run.value
        await until { !model.isRunning }
    }

    @Test("Notifications on: the settings read shows the actions and footer while registration is still out")
    func firstRun_localOn_revealsActionsBeforeServer() async {
        let registration = Gate<NotificationStatus.Registration>(.finished(.ok))
        registration.holdsNext = true
        let model = NotificationStatusViewModel(
            pushController: .mock,
            readSettings: { .init(authorization: .authorized) },
            registrationCheck: { _ in await registration.next() },
            recheckPause: .zero
        )

        await model.runChecks()
        await until { registration.isHolding }
        #expect(model.isRunning)
        #expect(showsActions(model))
        #expect(canSendTest(model))
        #expect(NotificationStatusLayout.footer(page: model.page) == ProfileSettingsCopy.Settings.testNotificationNote)
        #expect(foldsChecks(model))
        #expect(!showsChecks(model))
        #expect(model.page?.summary.title == "Checking…")
        #expect(cardDetail(model) == nil)

        registration.release()
        await until { !model.isRunning }
        #expect(showsActions(model))
        #expect(!showsChecks(model))
        #expect(cardDetail(model) == "Checked just now · 4 checks passed")
    }

    @Test("Notifications off: the settings read shows Turn On, the actions and the off footer while registration is still out")
    func firstRun_localOff_revealsFixBeforeServer() async {
        let registration = Gate<NotificationStatus.Registration>(.finished(.ok))
        registration.holdsNext = true
        let model = NotificationStatusViewModel(
            pushController: .mock,
            readSettings: { .init(authorization: .notDetermined) },
            registrationCheck: { _ in await registration.next() },
            recheckPause: .zero
        )

        await model.runChecks()
        await until { registration.isHolding }
        #expect(model.isRunning)
        #expect(showsActions(model))
        #expect(showsChecks(model))
        #expect(!foldsChecks(model))
        #expect(fixes(model) == [.requestAuthorization])
        #expect(!canSendTest(model))
        #expect(NotificationStatusLayout.footer(page: model.page) == "Turn on notifications to send a test.")
        #expect(model.page?.summary.title == "Notifications are off")

        registration.release()
        await until { !model.isRunning }
        #expect(showsActions(model))
        #expect(showsChecks(model))
    }

    @Test("A registration that never answers doesn't hold back the phone's fixes or the actions")
    func firstRun_blockedRegistration_showsLocalFixes() async {
        let registration = Gate<NotificationStatus.Registration>(.finished(.ok))
        registration.holdsNext = true
        let model = NotificationStatusViewModel(
            pushController: .mock,
            readSettings: { .init(authorization: .authorized, sound: .disabled, alertStyle: .none) },
            registrationCheck: { _ in await registration.next() },
            recheckPause: .zero
        )

        await model.runChecks()
        await until { registration.isHolding }
        #expect(model.isRunning)
        #expect(showsActions(model))
        #expect(showsChecks(model))
        #expect(fixes(model) == [.openNotificationSettings, .openNotificationSettings])
        #expect(model.page?.rows.last?.status == .checking)
        #expect(canSendTest(model))
        #expect(NotificationStatusLayout.footer(page: model.page) == ProfileSettingsCopy.Settings.testNotificationNote)

        model.stop()
        #expect(showsActions(model))
        #expect(showsChecks(model))
    }

    @Test("Check Again keeps the actions on the page through the re-run")
    func checkAgain_keepsActions() async {
        let registration = Gate<NotificationStatus.Registration>(.finished(.ok))
        let model = NotificationStatusViewModel(
            pushController: .mock,
            readSettings: { .init(authorization: .authorized) },
            registrationCheck: { _ in await registration.next() },
            recheckPause: .zero
        )
        await model.runChecks()
        await until { !model.isRunning }

        registration.holdsNext = true
        let run = Task { await model.checkAgain() }
        await until { registration.isHolding }
        #expect(model.isRunning)
        #expect(showsActions(model))
        #expect(!showsChecks(model))
        #expect(NotificationStatusLayout.footer(page: model.page) == ProfileSettingsCopy.Settings.testNotificationNote)
        registration.release()
        await run.value
        #expect(showsActions(model))
    }

    @Test("A first run that passes stays folded and only then counts the checks")
    func firstRun_passes_staysFoldedThenCounts() async {
        let settings = Gate<NotificationStatus.Snapshot>(.init(authorization: .authorized))
        let registration = Gate<NotificationStatus.Registration>(.finished(.ok))
        registration.holdsNext = true
        let model = NotificationStatusViewModel(
            pushController: .mock,
            readSettings: { await settings.next() },
            registrationCheck: { _ in await registration.next() },
            recheckPause: .zero
        )

        await model.runChecks()
        await until { registration.isHolding }
        #expect(model.isAwaitingFirstResult)
        #expect(!showsChecks(model))
        #expect(cardDetail(model) == nil)

        registration.release()
        await until { !model.isRunning }
        #expect(!model.isAwaitingFirstResult)
        #expect(!model.isExpanded)
        #expect(!showsChecks(model))
        #expect(cardDetail(model) == "Checked just now · 4 checks passed")
    }

    @Test("A problem on the first read shows the checks and their fixes at once")
    func firstRun_problem_showsChecksAtOnce() async {
        let registration = Gate<NotificationStatus.Registration>(.finished(.ok))
        registration.holdsNext = true
        let model = NotificationStatusViewModel(
            pushController: .mock,
            readSettings: { .init(authorization: .denied) },
            registrationCheck: { _ in await registration.next() },
            recheckPause: .zero
        )

        await model.runChecks()
        await until { registration.isHolding }
        #expect(!model.isAwaitingFirstResult)
        #expect(showsChecks(model))
        #expect(model.page?.rows.first?.fixTitle == "Turn On")

        registration.release()
        await until { !model.isRunning }
    }

    @Test("A problem fixed before the first run ends keeps the checks open until the run passes")
    func firstRun_problemFixedMidRun_staysOpen() async {
        let settings = Gate<NotificationStatus.Snapshot>(.init(authorization: .denied))
        let registration = Gate<NotificationStatus.Registration>(.finished(.ok))
        registration.holdsNext = true
        let model = NotificationStatusViewModel(
            pushController: .mock,
            readSettings: { await settings.next() },
            registrationCheck: { _ in await registration.next() },
            recheckPause: .zero
        )

        await model.runChecks()
        await until { registration.isHolding }
        #expect(showsChecks(model))

        settings.value = .init(authorization: .authorized)
        await model.rereadSettings()
        #expect(model.page?.summary.title == "Checking…")
        #expect(!model.isAwaitingFirstResult)
        #expect(showsChecks(model))

        registration.release()
        await until { !model.isRunning }
        #expect(model.page?.foldedTitle == "4 checks passed")
        #expect(!showsChecks(model))
    }

    @Test("The card opened while the first run is out stays open when it passes")
    func firstRun_openedWhilePending_staysOpen() async {
        let registration = Gate<NotificationStatus.Registration>(.finished(.ok))
        registration.holdsNext = true
        let model = NotificationStatusViewModel(
            pushController: .mock,
            readSettings: { .init(authorization: .authorized) },
            registrationCheck: { _ in await registration.next() },
            recheckPause: .zero
        )

        await model.runChecks()
        await until { registration.isHolding }
        model.isExpanded = true
        #expect(showsChecks(model))

        registration.release()
        await until { !model.isRunning }
        #expect(showsChecks(model))
        #expect(cardDetail(model) == "Checked just now · 4 checks passed")

        model.isExpanded = false
        #expect(!showsChecks(model))
    }

    @Test("Check again keeps passing checks folded and failing checks open")
    func checkAgain_afterFirstRun_keepsFold() async {
        let settings = Gate<NotificationStatus.Snapshot>(.init(authorization: .authorized))
        let registration = Gate<NotificationStatus.Registration>(.finished(.ok))
        let model = NotificationStatusViewModel(
            pushController: .mock,
            readSettings: { await settings.next() },
            registrationCheck: { _ in await registration.next() },
            recheckPause: .zero
        )
        await model.runChecks()
        await until { !model.isRunning }

        registration.holdsNext = true
        var run = Task { await model.checkAgain() }
        await until { registration.isHolding }
        #expect(!model.isAwaitingFirstResult)
        #expect(!showsChecks(model))
        #expect(cardDetail(model) == "Checked just now · 4 checks passed")
        registration.release()
        await run.value

        settings.value = .init(authorization: .denied)
        await model.rereadSettings()
        #expect(showsChecks(model))

        registration.holdsNext = true
        run = Task { await model.checkAgain() }
        await until { registration.isHolding }
        #expect(showsChecks(model))
        registration.release()
        await run.value
        #expect(showsChecks(model))
    }

    @Test("Retry and recheck keep one registration fix until recovery and can fail again")
    func registrationRetryAndRecovery() async {
        let registration = Gate<NotificationStatus.Registration>(.finished(.transport))
        registration.holdsNext = true
        let model = NotificationStatusViewModel(
            pushController: .mock,
            readSettings: { .init(authorization: .authorized) },
            registrationCheck: { _ in await registration.next() },
            recheckPause: .zero
        )
        await model.runChecks()
        await until { registration.isHolding }
        #expect(canSendTest(model))
        registration.release()
        await until { !model.isRunning }
        let summary = model.page?.summary
        #expect(summary?.status == .fail)
        #expect(fixes(model) == [.retryRegistration])

        registration.holdsNext = true
        await model.perform(.retryRegistration)
        await until { registration.isHolding }
        #expect(model.page?.summary == summary)
        #expect(model.page?.rows(in: .flipcash).map(\.status) == [.checking])
        #expect(model.page?.rows(in: .flipcash).compactMap(\.fix) == [.retryRegistration])
        #expect(registration.calls == 2)
        registration.release()
        await until { !model.isRunning }
        #expect(fixes(model) == [.retryRegistration])

        registration.value = .finished(.ok)
        registration.holdsNext = true
        let run = Task { await model.checkAgain() }
        await until { registration.isHolding }
        #expect(model.page?.summary == summary)
        #expect(model.page?.rows(in: .flipcash).compactMap(\.fix) == [.retryRegistration])
        registration.release()
        await run.value
        #expect(registration.calls == 3)
        #expect(model.page?.foldedTitle == "4 checks passed")
        #expect(fixes(model).isEmpty)

        registration.value = .finished(.invalidPushToken)
        await model.checkAgain()
        #expect(registration.calls == 4)
        #expect(fixes(model) == [.retryRegistrationDeletingToken])
    }

    // MARK: - Support -

    /// Yields until `condition` holds, so the view model's unstructured registration task can run.
    private func until(_ condition: () -> Bool) async {
        while !condition() {
            await Task.yield()
        }
    }
}

/// Returns `value` on each call, or, once `holdsNext` is set, suspends the next call until `release()`.
@MainActor
final class NotificationCheckGate<Value: Sendable> {

    var holdsNext = false
    private(set) var calls = 0
    var value: Value
    private var pending: CheckedContinuation<Value, Never>?

    var isHolding: Bool { pending != nil }

    init(_ value: Value) {
        self.value = value
    }

    func next() async -> Value {
        calls += 1
        guard holdsNext else { return value }
        holdsNext = false
        return await withCheckedContinuation { pending = $0 }
    }

    func release() {
        pending?.resume(returning: value)
        pending = nil
    }
}
