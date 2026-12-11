//
//  PushPromptPolicyTests.swift
//  FlipcashTests
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Foundation
import Testing
import UserNotifications
@testable import Flipcash

/// Spec B3 (first-message ask), B4 (card cadence) and B5 (priority).
@Suite("Push prompt policy")
@MainActor
struct PushPromptPolicyTests {

    private static let deniedAt = Date(timeIntervalSince1970: 1_800_000_000)
    private static let day: TimeInterval = 86_400

    // MARK: - B5 -

    @Test("B5 row 28: a pending Access Key prompt holds every push ask")
    func gate_pendingPrompt() {
        #expect(!PushAskGate.allows(isBackupPromptPending: true, isAwaitingForegroundAfterPrompt: false))
    }

    @Test("B5: a completed prompt holds push asks until the next foreground")
    func gate_awaitingForeground() {
        #expect(!PushAskGate.allows(isBackupPromptPending: false, isAwaitingForegroundAfterPrompt: true))
        #expect(PushAskGate.allows(isBackupPromptPending: false, isAwaitingForegroundAfterPrompt: false))
    }

    @Test("B5: the notifications card waits only while the prompt is pending or showing")
    func gate_notificationsCard() {
        #expect(!PushAskGate.allowsNotificationsCard(isBackupPromptPending: true))
        #expect(PushAskGate.allowsNotificationsCard(isBackupPromptPending: false))
    }

    @Test("B2 row 21: Add Money never asks while a backup is owed")
    func gate_addMoney() {
        #expect(!PushAskGate.allowsAddMoneyAsk(owesBackup: true, allowsPushAsk: true))
        #expect(!PushAskGate.allowsAddMoneyAsk(owesBackup: false, allowsPushAsk: false))
        #expect(PushAskGate.allowsAddMoneyAsk(owesBackup: false, allowsPushAsk: true))
    }

    // MARK: - B4 -

    @Test("B4 row 22: no card less than 3 days after denial")
    func cadence_beforeThreeDays() {
        let now = Self.deniedAt.addingTimeInterval(3 * Self.day - 1)
        #expect(!NotificationsCardCadence.standard.isVisible(
            isDenied: true, deniedAt: Self.deniedAt, dismissedAt: nil, allowsPushAsk: true, now: now
        ))
    }

    @Test("B4 row 23: the card shows 3 days after denial")
    func cadence_atThreeDays() {
        let now = Self.deniedAt.addingTimeInterval(3 * Self.day)
        #expect(NotificationsCardCadence.standard.isVisible(
            isDenied: true, deniedAt: Self.deniedAt, dismissedAt: nil, allowsPushAsk: true, now: now
        ))
    }

    @Test("B4 row 24: a dismissed card returns 7 days later, not before")
    func cadence_afterDismissal() {
        let cadence = NotificationsCardCadence.standard
        let dismissedAt = Self.deniedAt.addingTimeInterval(4 * Self.day)
        #expect(!cadence.isVisible(
            isDenied: true, deniedAt: Self.deniedAt, dismissedAt: dismissedAt, allowsPushAsk: true,
            now: dismissedAt.addingTimeInterval(7 * Self.day - 1)
        ))
        #expect(cadence.isVisible(
            isDenied: true, deniedAt: Self.deniedAt, dismissedAt: dismissedAt, allowsPushAsk: true,
            now: dismissedAt.addingTimeInterval(7 * Self.day)
        ))
    }

    @Test("B4 row 25: the card hides once notifications are on")
    func cadence_enabled() {
        let now = Self.deniedAt.addingTimeInterval(30 * Self.day)
        #expect(!NotificationsCardCadence.standard.isVisible(
            isDenied: false, deniedAt: Self.deniedAt, dismissedAt: nil, allowsPushAsk: true, now: now
        ))
    }

    @Test("B4 row 28: the card waits while push asks are held")
    func cadence_heldByGate() {
        let now = Self.deniedAt.addingTimeInterval(30 * Self.day)
        #expect(!NotificationsCardCadence.standard.isVisible(
            isDenied: true, deniedAt: Self.deniedAt, dismissedAt: nil, allowsPushAsk: false, now: now
        ))
    }

    @Test("B4 row 27: the debug cadence is 3 minutes after denial and 7 after dismissal")
    func cadence_debug() {
        let cadence = NotificationsCardCadence.debug
        #expect(cadence.afterDenial == 3 * 60)
        #expect(cadence.afterDismissal == 7 * 60)
        #expect(cadence.dueDate(deniedAt: Self.deniedAt, dismissedAt: nil) == Self.deniedAt.addingTimeInterval(180))

        let dismissedAt = Self.deniedAt.addingTimeInterval(200)
        #expect(cadence.dueDate(deniedAt: Self.deniedAt, dismissedAt: dismissedAt) == dismissedAt.addingTimeInterval(420))
    }

    @Test("B4: the release cadence is 3 days and 7 days")
    func cadence_standardValues() {
        #expect(NotificationsCardCadence.standard.afterDenial == 3 * Self.day)
        #expect(NotificationsCardCadence.standard.afterDismissal == 7 * Self.day)
    }

    @Test("B4: the first observed denial is kept")
    func recordingDenial() {
        let later = Self.deniedAt.addingTimeInterval(Self.day)
        #expect(NotificationsCardCadence.recordingDenial(nil, status: .denied, now: Self.deniedAt) == Self.deniedAt)
        #expect(NotificationsCardCadence.recordingDenial(Self.deniedAt, status: .denied, now: later) == Self.deniedAt)
        #expect(NotificationsCardCadence.recordingDenial(nil, status: .authorized, now: later) == nil)
        #expect(NotificationsCardCadence.recordingDenial(nil, status: .notDetermined, now: later) == nil)
    }

    // MARK: - B3 -

    private final class Prompts {
        var count = 0
    }

    private func makeAsk(status: UNAuthorizationStatus, prompts: Prompts) -> FirstMessagePushAsk {
        let defaults = UserDefaults(suiteName: "PushPromptPolicyTests.\(UUID().uuidString)")!
        return FirstMessagePushAsk(
            defaults: defaults,
            status: { status },
            authorize: { prompts.count += 1; return true }
        )
    }

    @Test("B3 row 19: the first accepted message asks when push is undetermined")
    func firstMessage_asks() async {
        let prompts = Prompts()
        let ask = makeAsk(status: .notDetermined, prompts: prompts)

        #expect(await ask.messageAccepted { true })
        #expect(prompts.count == 1)
        #expect(ask.isDone)

        #expect(!(await ask.messageAccepted { true }))
        #expect(prompts.count == 1)
    }

    @Test("B3 row 20: a pending Access Key prompt defers the ask to the next send")
    func firstMessage_deferredByGate() async {
        let prompts = Prompts()
        let ask = makeAsk(status: .notDetermined, prompts: prompts)

        #expect(!(await ask.messageAccepted { false }))
        #expect(prompts.count == 0)
        #expect(!ask.isDone)

        #expect(await ask.messageAccepted { true })
        #expect(prompts.count == 1)
    }

    @Test("B3 row 20a: push already decided marks the ask done without a prompt", arguments: [
        UNAuthorizationStatus.authorized, .denied, .provisional,
    ])
    func firstMessage_alreadyDecided(_ status: UNAuthorizationStatus) async {
        let prompts = Prompts()
        let ask = makeAsk(status: status, prompts: prompts)

        #expect(!(await ask.messageAccepted { true }))
        #expect(prompts.count == 0)
        #expect(ask.isDone)
    }

    /// A status lookup that waits until ``release(_:)``, so a test can act while a decision runs.
    private final class HeldStatus {
        private var waiter: CheckedContinuation<UNAuthorizationStatus, Never>?
        var isHeld: Bool { waiter != nil }

        func lookup() async -> UNAuthorizationStatus {
            await withCheckedContinuation { waiter = $0 }
        }

        func release(_ status: UNAuthorizationStatus) {
            waiter?.resume(returning: status)
            waiter = nil
        }
    }

    private func makeAsk(held: HeldStatus, prompts: Prompts) -> FirstMessagePushAsk {
        let defaults = UserDefaults(suiteName: "PushPromptPolicyTests.\(UUID().uuidString)")!
        return FirstMessagePushAsk(
            defaults: defaults,
            status: { await held.lookup() },
            authorize: { prompts.count += 1; return true }
        )
    }

    @Test("B3: a second send while the first decision runs does not ask again")
    func firstMessage_oneDecisionInFlight() async {
        let prompts = Prompts()
        let held = HeldStatus()
        let ask = makeAsk(held: held, prompts: prompts)

        let first = Task { await ask.messageAccepted { true } }
        while !held.isHeld { await Task.yield() }

        #expect(!(await ask.messageAccepted { true }))
        held.release(.notDetermined)

        #expect(await first.value)
        #expect(prompts.count == 1)
        #expect(ask.isDone)
    }

    @Test("B3: the ask waits for ready before the native prompt")
    func firstMessage_waitsForReady() async {
        let prompts = Prompts()
        let ask = makeAsk(status: .notDetermined, prompts: prompts)
        let ready = HeldReady()

        let first = Task { await ask.messageAccepted(allowsPushAsk: { true }, ready: { await ready.wait() }) }
        while !ready.isHeld { await Task.yield() }
        #expect(prompts.count == 0)

        ready.release()
        #expect(await first.value)
        #expect(prompts.count == 1)
    }

    /// A `ready` that waits until ``release()``.
    private final class HeldReady {
        private var waiter: CheckedContinuation<Void, Never>?
        var isHeld: Bool { waiter != nil }

        func wait() async {
            await withCheckedContinuation { waiter = $0 }
        }

        func release() {
            waiter?.resume()
            waiter = nil
        }
    }

    @Test("B3, B5: a backup prompt that becomes due during the lookup wins and leaves the ask for the next send")
    func firstMessage_gateClosesDuringLookup() async {
        let prompts = Prompts()
        let held = HeldStatus()
        let ask = makeAsk(held: held, prompts: prompts)
        var gateOpen = true

        let first = Task { await ask.messageAccepted { gateOpen } }
        while !held.isHeld { await Task.yield() }
        gateOpen = false
        held.release(.notDetermined)

        #expect(!(await first.value))
        #expect(prompts.count == 0)
        #expect(!ask.isDone)
    }
}
