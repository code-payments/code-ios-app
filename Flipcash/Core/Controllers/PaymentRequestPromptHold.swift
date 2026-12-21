//
//  PaymentRequestPromptHold.swift
//  Flipcash
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Foundation
import FlipcashCore

/// Holds the one-time notification ask back after a payment request is sent from the creation tray,
/// until the request's ticket has landed in the chat and settled.
///
/// The server's acceptance arrives before the ticket flies: the send returns, the tray swipe
/// completes, and only then does the ticket lift and land. Asking on acceptance would put the system
/// prompt over the tray's exit and the landing. Each held request waits for three things, in any
/// order: the server accepted it, its ticket finished landing (the transcript reports it, in normal
/// motion and under Reduce Motion alike), and its row's receipt is no longer held by the
/// ``ReceiptSettleGate``. The ask is then released once.
///
/// A request with no entry (a manual retry, or a send from somewhere with no landing) releases the
/// ask on acceptance, as every other message does.
@MainActor
final class PaymentRequestPromptHold {

    private struct Entry {
        /// The settle gate's id for the request's row: its client message id.
        let receiptID: String
        var isAccepted = false
        var hasLanded = false
    }

    private var entries: [PaymentRequestID: Entry] = [:]
    private let receiptSettle: ReceiptSettleGate
    private let release: @MainActor () -> Void

    /// - Parameter release: runs when the ask becomes eligible, once per held request.
    init(receiptSettle: ReceiptSettleGate, release: @escaping @MainActor () -> Void) {
        self.receiptSettle = receiptSettle
        self.release = release
    }

    /// Holds the ask for the send of request `id`, whose row is `receiptID` to the settle gate. A send
    /// of the same request replaces the entry.
    func begin(_ id: PaymentRequestID, receiptID: String) {
        entries[id] = Entry(receiptID: receiptID)
    }

    /// The server accepted the send of `id`.
    func accepted(_ id: PaymentRequestID) {
        guard var entry = entries[id] else {
            release()
            return
        }
        entry.isAccepted = true
        entries[id] = entry
        evaluate(id)
    }

    /// The ticket of `id` finished landing, or had nothing to land on. Ignored for a request not held.
    func landed(_ id: PaymentRequestID) {
        guard var entry = entries[id] else { return }
        entry.hasLanded = true
        entries[id] = entry
        evaluate(id)
    }

    /// The send of `id` failed: nothing was accepted, so nothing to ask for.
    func abandon(_ id: PaymentRequestID) {
        entries[id] = nil
    }

    /// Drops every hold without releasing (the conversation is torn down).
    func cancelAll() {
        entries.removeAll()
    }

    private func evaluate(_ id: PaymentRequestID) {
        guard let entry = entries[id], entry.isAccepted, entry.hasLanded else { return }
        guard receiptSettle.settlingID != entry.receiptID else {
            receiptSettle.whenReleased(entry.receiptID) { [weak self] in self?.evaluate(id) }
            return
        }
        entries[id] = nil
        release()
    }
}
