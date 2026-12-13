//
//  MentionInviteLedger.swift
//  Flipcash
//

import FlipcashCore

/// What this app run remembers about mention invites: who each group has already offered an invite
/// to, who no paid tray may charge again, and which chats have trays open. Held by the session, so
/// it clears on restart.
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

    /// The ``MentionInviteOffers`` with a tray showing, queued, or still being worked out.
    private var openTrays: Set<ObjectIdentifier> = []

    /// Callers of ``traysClosed()`` waiting for `openTrays` to empty.
    private var closeWaiters: [CheckedContinuation<Void, Never>] = []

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

    /// Atomically blocks paid trays for `user` before a payment goes out; returns `false` when
    /// another paid offer already holds the block so a second payment cannot start.
    @discardableResult
    func blockPaid(_ user: UserID) -> Bool {
        paidBlocked.insert(user).inserted
    }

    /// Lifts the block after a payment that provably charged nothing.
    func unblockPaid(_ user: UserID) {
        paidBlocked.remove(user)
    }

    /// Records whether `owner` has a tray showing, queued, or still being worked out.
    func setTraysOpen(_ open: Bool, for owner: ObjectIdentifier) {
        if open {
            openTrays.insert(owner)
            return
        }
        openTrays.remove(owner)
        guard openTrays.isEmpty else { return }
        let waiters = closeWaiters
        closeWaiters = []
        for waiter in waiters {
            waiter.resume()
        }
    }

    /// Returns once no chat has an invite tray showing, queued, or still being worked out.
    func traysClosed() async {
        guard !openTrays.isEmpty else { return }
        await withCheckedContinuation { closeWaiters.append($0) }
    }
}
