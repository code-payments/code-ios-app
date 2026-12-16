//
//  GroupLeave.swift
//  Flipcash
//

import Foundation

/// One leave started from a group's Group Info: it makes at most one call at a time, holds a
/// joined private page's layout while membership drops under it, and lands where the leave's
/// context says once the call succeeds.
@MainActor
@Observable
final class GroupLeave {

    /// What a leave needs to know, captured once when its prompt opens and never re-read.
    struct Context: Equatable {
        /// Whether the viewer confirmed from a joined private group's Group Info.
        let isJoinedPrivate: Bool
        /// The stack Group Info is pushed on: a presented sheet's, else the active tab's.
        let originStack: AppRouter.Stack?
    }

    /// How a call to ``leave(_:router:perform:)`` ended.
    enum Outcome {
        /// The call succeeded and the router has landed.
        case left
        /// The call failed; nothing navigated.
        case failed(any Error)
        /// A leave was already running, so this one made no call.
        case ignored
    }

    /// Whether a leave call is running.
    private(set) var isLeaving = false

    /// Whether the page keeps its joined layout although membership has dropped: from a joined
    /// private confirm through the landing, and after it while the page leaves the screen. A
    /// failed call releases it.
    private(set) var holdsJoinedLayout = false

    /// Runs `perform` unless a leave is already running, then lands on success.
    func leave(
        _ context: Context,
        router: AppRouter,
        perform: () async throws -> Void
    ) async -> Outcome {
        guard !isLeaving else { return .ignored }
        isLeaving = true
        defer { isLeaving = false }
        holdsJoinedLayout = context.isJoinedPrivate
        do {
            try await perform()
        } catch {
            holdsJoinedLayout = false
            return .failed(error)
        }
        Self.land(context, router: router)
        return .left
    }

    /// Where a successful leave ends. A joined private leave always shows the main chat list,
    /// whatever opened Group Info; a public leave unwinds the topmost stack, as shipped.
    static func land(_ context: Context, router: AppRouter) {
        guard context.isJoinedPrivate else {
            router.popToRoot()
            return
        }
        // Reset first: a sheet's stack keeps its path after the sheet is dismissed.
        if let originStack = context.originStack {
            router.popToRoot(on: originStack)
        }
        router.showTab(.chat)
    }
}
