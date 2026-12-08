//
//  MentionInviteLedger.swift
//  Flipcash
//

import FlipcashCore

/// What this app run remembers about mention invites: who each group has already offered an invite
/// to, and who no paid tray may charge again. Held by the session, so it clears on restart.
final class MentionInviteLedger {

    /// One person in one group.
    struct Key: Hashable {
        let group: ConversationID
        let user: UserID
    }

    /// People whose route is being worked out, so a second message can't offer them twice.
    private var evaluating: Set<Key> = []

    /// People already offered an invite in a group, whatever closed their tray.
    private var prompted: Set<Key> = []

    /// People whose paid tray paid, or may have, in any group.
    private var paidBlocked: Set<UserID> = []

    /// Claims `key` for a route lookup; false when it was offered this run or a lookup is running.
    func reserve(_ key: Key) -> Bool {
        guard !prompted.contains(key) else { return false }
        return evaluating.insert(key).inserted
    }

    /// Gives `key` back after a lookup that offers nothing, so a later mention asks again.
    func release(_ key: Key) {
        evaluating.remove(key)
    }

    /// Takes back the offer of a tray that was queued but never shown, so a later mention asks again.
    func withdraw(_ key: Key) {
        evaluating.remove(key)
        prompted.remove(key)
    }

    /// Records that `key` was offered an invite; it is never offered again this run.
    func markPrompted(_ key: Key) {
        evaluating.remove(key)
        prompted.insert(key)
    }

    /// Whether a paid tray for `user` may have charged already.
    func isPaidBlocked(_ user: UserID) -> Bool {
        paidBlocked.contains(user)
    }

    /// Blocks paid trays for `user`; called before a payment goes out.
    func blockPaid(_ user: UserID) {
        paidBlocked.insert(user)
    }

    /// Lifts the block after a payment that provably charged nothing.
    func unblockPaid(_ user: UserID) {
        paidBlocked.remove(user)
    }
}
