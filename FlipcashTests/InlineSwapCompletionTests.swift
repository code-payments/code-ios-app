//
//  InlineSwapCompletionTests.swift
//  FlipcashTests
//

import Foundation
import Testing
import UserNotifications
import FlipcashUI
@testable import FlipcashCore
@testable import Flipcash

private final class PollRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _calls: [(attempts: Int, interval: Duration)] = []
    var calls: [(attempts: Int, interval: Duration)] { lock.withLock { _calls } }
    func record(_ attempts: Int, _ interval: Duration) { lock.withLock { _calls.append((attempts, interval)) } }
}

@Suite("InlineSwapCompletion")
@MainActor
struct InlineSwapCompletionTests {

    private func completion(
        recorder: PollRecorder = PollRecorder(),
        result: @escaping () throws -> SwapMetadata
    ) -> InlineSwapCompletion {
        InlineSwapCompletion(
            reporter: SwapCompletionReporter(swapId: .generate(), swapType: .buyWithReserves, amount: .mockOne),
            poll: { attempts, interval in
                recorder.record(attempts, interval)
                return try result()
            }
        )
    }

    @Test("Window is 250ms polls for 5s")
    func windowConstants() {
        #expect(InlineCompletion.pollInterval == .milliseconds(250))
        #expect(InlineCompletion.window == .seconds(5))
        #expect(InlineCompletion.maxAttempts == 20)
        #expect(InlineCompletion.slowPathCredit == 5)
        #expect(InlineCompletion.successHold == .milliseconds(400))
    }

    @Test("A finalized swap succeeds and polls at the fast interval")
    func finalizedSucceeds() async {
        let recorder = PollRecorder()
        let outcome = await completion(recorder: recorder) { .makeTest(state: .finalized) }.awaitOutcome()
        #expect(outcome == .succeeded)
        #expect(recorder.calls.count == 1)
        #expect(recorder.calls.first?.attempts == 20)
        #expect(recorder.calls.first?.interval == .milliseconds(250))
    }

    @Test("Failed and cancelled swaps fail inline", arguments: [SwapState.failed, .cancelled])
    func terminalFailure(_ state: SwapState) async {
        let outcome = await completion { .makeTest(state: state) }.awaitOutcome()
        #expect(outcome == .failed)
    }

    @Test("An intermediate state at the cap falls back to the processing screen", arguments: [SwapState.funding, .submitting, .unknown])
    func intermediateIsPending(_ state: SwapState) async {
        let outcome = await completion { .makeTest(state: state) }.awaitOutcome()
        #expect(outcome == .pending)
    }

    @Test("Poll limit and cancellation are never inline failures")
    func timeoutAndCancellationArePending() async {
        #expect(await completion { throw ClientError.pollLimitReached }.awaitOutcome() == .pending)
        #expect(await completion { throw CancellationError() }.awaitOutcome() == .pending)
    }

    @Test("A denied or rejected poll fails inline rather than falling back to pending", arguments: [ClientError.swapDenied, .swapRejected])
    func pollRefusalFails(_ error: ClientError) async {
        #expect(await completion { throw error }.awaitOutcome() == .failed)
    }

    @Test("An RPC error fails inline")
    func rpcErrorFails() async {
        struct Boom: Error {}
        #expect(await completion { throw Boom() }.awaitOutcome() == .failed)
    }

    // MARK: - Convert view model

    private func convertContext(
        poll: @escaping () throws -> SwapMetadata
    ) throws -> (ConvertConfirmationViewModel, SessionContainer, AppRouter, DismissCounter) {
        let container = try SessionContainer.makeTest(holdings: [])
        let vm = ConvertConfirmationViewModelTests.fromDollars()
        vm.swapPoller = { _ in { _, _ in try poll() } }
        vm.successHold = .zero
        let router = AppRouter()
        router.present(.give)
        return (vm, container, router, DismissCounter())
    }

    final class DismissCounter { var count = 0 }

    @Test("Convert: fast success skips processing and dismisses once")
    func convertFastSuccess() async throws {
        let (vm, container, router, dismissed) = try convertContext { .makeTest(state: .finalized) }
        await vm.completeInline(swapId: .generate(), session: container.session, router: router) { dismissed.count += 1 }
        #expect(dismissed.count == 1)
        #expect(vm.actionButtonState == .success)
        #expect(router[.give].isEmpty)
        #expect(container.session.transactionNotificationPrompt.pending)
    }

    @Test("Convert: pending falls back to the processing screen")
    func convertPendingPushesProcessing() async throws {
        let (vm, container, router, dismissed) = try convertContext { .makeTest(state: .funding) }
        await vm.completeInline(swapId: .generate(), session: container.session, router: router) { dismissed.count += 1 }
        #expect(dismissed.count == 0)
        #expect(vm.actionButtonState == .normal)
        #expect(router[.give].count == 1)
        #expect(!container.session.transactionNotificationPrompt.pending)
    }

    @Test("Convert: terminal failure stays, resets the button, and shows an error")
    func convertFailureStays() async throws {
        let (vm, container, router, dismissed) = try convertContext { .makeTest(state: .failed) }
        await vm.completeInline(swapId: .generate(), session: container.session, router: router) { dismissed.count += 1 }
        #expect(dismissed.count == 0)
        #expect(vm.actionButtonState == .normal)
        #expect(vm.dialogItem != nil)
        #expect(router[.give].isEmpty)
        #expect(!container.session.transactionNotificationPrompt.pending)
    }

    // MARK: - Notification prompt

    @Test("A request is held until consumed, and consumed once")
    func requestHeldThenConsumedOnce() {
        let prompt = TransactionNotificationPrompt()
        #expect(!prompt.pending)
        #expect(prompt.consume() == nil)
        prompt.request()
        #expect(prompt.pending)
        #expect(prompt.consume() == .transaction)
        #expect(!prompt.pending)
        #expect(prompt.consume() == nil)
    }

    @Test("B2: an Add Money request keeps its origin until consumed")
    func addMoneyRequestKeepsOrigin() {
        let prompt = TransactionNotificationPrompt()
        prompt.request(.addMoney)
        #expect(prompt.consume() == .addMoney)
        #expect(prompt.consume() == nil)
    }

    @Test("A dismissing sheet is tracked until its onDismiss reports")
    func sheetDismissTracking() {
        let router = AppRouter()
        router.present(.give)
        #expect(!router.isSheetDismissing)
        router.dismissSheet()
        #expect(router.isSheetDismissing)
        router.sheetDidFinishDismissing()
        #expect(!router.isSheetDismissing)
    }

    @Test("Dismissing with nothing presented does not mark a dismissal in flight")
    func emptyDismissIsNotInFlight() {
        let router = AppRouter()
        router.dismissSheet()
        #expect(!router.isSheetDismissing)
    }

    @Test("The notification explainer shows once, only when undetermined")
    func notificationPromptShownOnce() async {
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        var presented = 0
        let prompt = NotificationPrompt(defaults: defaults, status: { .notDetermined }, authorize: {})
        await prompt.presentIfNeeded { _ in presented += 1 }
        await prompt.presentIfNeeded { _ in presented += 1 }
        #expect(presented == 1)
        #expect(prompt.hasShown)
    }

    @Test("The notification explainer is skipped once permission is decided", arguments: [UNAuthorizationStatus.denied, .authorized])
    func notificationPromptSkipped(_ status: UNAuthorizationStatus) async {
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        var presented = 0
        let prompt = NotificationPrompt(defaults: defaults, status: { status }, authorize: {})
        await prompt.presentIfNeeded { _ in presented += 1 }
        #expect(presented == 0)
        #expect(!prompt.hasShown)
    }

    @Test("B5: an Access Key gate that closes while push status is read keeps the explainer unshown")
    func notificationPromptRechecksGateAfterStatus() async {
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        var gateOpen = true
        var presented = 0
        let prompt = NotificationPrompt(
            defaults: defaults,
            status: {
                gateOpen = false
                return .notDetermined
            },
            authorize: {},
            allowsAsk: { gateOpen }
        )
        await prompt.presentIfNeeded { _ in presented += 1 }
        #expect(presented == 0)
        #expect(!prompt.hasShown)
    }

    @Test("B5: Turn On Notifications asks only if the Access Key gate is still open", arguments: [true, false])
    func notificationPromptRechecksGate(_ isOpen: Bool) async throws {
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        var authorizations = 0
        var gateOpen = true
        let prompt = NotificationPrompt(
            defaults: defaults,
            status: { .notDetermined },
            authorize: { authorizations += 1 },
            allowsAsk: { gateOpen }
        )
        var dialog: DialogItem?
        await prompt.presentIfNeeded { dialog = $0 }
        let turnOn = try #require(dialog?.actions.first { $0.title == "Turn On Notifications" })

        gateOpen = isOpen
        turnOn.action()
        for _ in 0..<50 { await Task.yield() }

        #expect(authorizations == (isOpen ? 1 : 0))
        #expect(prompt.hasShown)
    }
}
