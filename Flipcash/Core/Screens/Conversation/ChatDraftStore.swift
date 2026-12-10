//
//  ChatDraftStore.swift
//  Flipcash
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Foundation
import Observation
import FlipcashCore

/// Every chat's half-written message, held above the screen that was typing it.
///
/// Session-scoped rather than owned by the conversation's navigation destination, which is
/// destroyed by any pop — and disk-backed, because a background app killed under memory pressure
/// looks exactly like walking out and back to the person who typed the words.
///
/// Deliberately its own file rather than a table in `FlipcashStore`: that store's versioning is
/// destructive by design, and every other thing in it can be re-fetched from sync. A draft cannot.
/// Deliberately outside the App Group container too — the notification extensions have no use for
/// drafts, and staying out keeps them clear of `StoreLocation`'s move-and-version machinery.
///
/// One file per owner, named the way `StoreLocation.files(owner:)` names the SQLite store, because
/// one Application Support directory serves every account on the device. Scoping is what keeps
/// accounts apart; nothing erases the file on logout, for the same reason nothing erases the
/// database — switching back to an account is meant to find it as you left it.
@MainActor
@Observable
final class ChatDraftStore {

    /// A stored draft and when it was last written. `savedAt` is kept for a future draft indicator
    /// in the conversation list; nothing reads it yet.
    private nonisolated struct Row: Codable, Sendable {
        var draft: ChatDraft
        var savedAt: Date
    }

    private nonisolated struct File: Codable, Sendable {
        var version: Int
        var drafts: [String: Row]
    }

    private nonisolated static let version = 1

    /// Long enough to keep a write off the keystroke path, short enough that an unclean kill
    /// between two keystrokes loses at most a word.
    private static let debounce = Duration.milliseconds(300)

    @ObservationIgnored private let url: URL
    @ObservationIgnored private let writeQueue = DispatchQueue(label: "flipcash.chat-draft-store", qos: .utility)
    @ObservationIgnored private var rows: [String: Row]
    @ObservationIgnored private var isDirty = false
    @ObservationIgnored private var pendingWrite: Task<Void, Never>?
    @ObservationIgnored private let lastWrite = LastWrite()

    /// Loads the session's drafts. A file that cannot be read is treated as no drafts: the words are
    /// gone either way, and refusing to start the session over them would be worse.
    init(directory: URL, owner: PublicKey) {
        self.url = directory.appendingPathComponent("flipcash-\(owner.base58)-drafts.json")
        guard
            let data = try? Data(contentsOf: url),
            let file = try? JSONDecoder().decode(File.self, from: data),
            file.version == Self.version
        else {
            self.rows = [:]
            return
        }
        self.rows = file.drafts
    }

    /// The draft held for a chat, or `nil` for one never typed in. An empty draft and no draft are
    /// different states, and this returns the difference.
    func draft(for conversationID: ConversationID) -> ChatDraft? {
        rows[Self.key(conversationID)]?.draft
    }

    /// Records what the composer is holding. A draft not worth keeping removes the row instead —
    /// the one place "empty means deleted" is implemented.
    func save(_ draft: ChatDraft, for conversationID: ConversationID) {
        guard draft.isWorthKeeping else {
            remove(for: conversationID)
            return
        }
        let key = Self.key(conversationID)
        guard rows[key]?.draft != draft else { return }
        rows[key] = Row(draft: draft, savedAt: .now)
        isDirty = true
        scheduleWrite()
    }

    /// Drops a chat's draft — sending it, leaving the chat, or blocking the person.
    func remove(for conversationID: ConversationID) {
        guard rows.removeValue(forKey: Self.key(conversationID)) != nil else { return }
        isDirty = true
        scheduleWrite()
    }

    /// Writes pending changes now instead of on the debounce, and with `wait` blocks until they land and retries a failed earlier write.
    func flush(wait: Bool = true) {
        pendingWrite?.cancel()
        pendingWrite = nil
        if wait, !isDirty {
            let lastWrite = lastWrite
            guard writeQueue.sync(execute: { lastWrite.failed }) else { return }
            isDirty = true
        }
        write(wait: wait)
    }

    private func scheduleWrite() {
        pendingWrite?.cancel()
        pendingWrite = Task { [weak self] in
            try? await Task.sleep(for: Self.debounce)
            guard !Task.isCancelled, let self else { return }
            self.pendingWrite = nil
            self.write(wait: false)
        }
    }

    private func write(wait: Bool) {
        guard isDirty else { return }
        isDirty = false
        let snapshot = File(version: Self.version, drafts: rows)
        let destination = url
        let lastWrite = lastWrite
        let work: @Sendable () -> Void = { lastWrite.failed = !Self.persist(snapshot, to: destination) }
        if wait {
            writeQueue.sync(execute: work)
        } else {
            writeQueue.async(execute: work)
        }
    }

    private nonisolated static func persist(_ file: File, to url: URL) -> Bool {
        do {
            let data = try JSONEncoder().encode(file)
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            Task { @MainActor in
                ErrorReporting.captureError(error, reason: "Failed to write chat drafts")
            }
            return false
        }
    }

    /// Whether the newest write failed; read and written only on `writeQueue`.
    private nonisolated final class LastWrite: @unchecked Sendable {
        var failed = false
    }

    /// Base64 of the id's own bytes rather than `base64URLEncoded`, whose decoder takes only the
    /// 32-byte DM shape — a group's id is 16 and would not survive the round trip.
    private static func key(_ conversationID: ConversationID) -> String {
        conversationID.data.base64EncodedString()
    }
}
