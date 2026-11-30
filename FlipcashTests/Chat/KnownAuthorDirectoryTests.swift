//
//  KnownAuthorDirectoryTests.swift
//  FlipcashTests
//

import Testing
import Foundation
import FlipcashCore
@testable import Flipcash

/// Naming a group's senders when the chat's own roster cannot: what the directory fetches, what it
/// caches, and what it refuses to ask for twice.
@MainActor
@Suite("KnownAuthorDirectory profile resolution")
struct KnownAuthorDirectoryTests {

    /// The fake store behind the directory. Lock-guarded rather than actor-isolated because the
    /// directory reads and writes it from a detached task, the way the real `Database` is used.
    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var state = State()

        struct State {
            var table: [UserID: ConversationMember] = [:]
            var calls: [[UserID]] = []
            var cached: [UserID: Profile] = [:]
            var failing: Set<UserID> = []
            var nameless: Set<UserID> = []
            /// Users the server doesn't know, which `GetProfiles` leaves out of its response.
            var omitted: Set<UserID> = []
        }

        func withState<Value>(_ body: (inout State) -> Value) -> Value {
            lock.lock()
            defer { lock.unlock() }
            return body(&state)
        }

        var calls: [[UserID]] { withState { $0.calls } }
        var cached: [UserID: Profile] { withState { $0.cached } }
    }

    private enum Unreachable: Error { case offline }

    private func directory(_ recorder: Recorder) -> KnownAuthorDirectory {
        KnownAuthorDirectory(
            read: { recorder.withState { $0.table } },
            fetch: { userIDs in
                let state = recorder.withState { state in
                    state.calls.append(userIDs)
                    return state
                }
                if !state.failing.isDisjoint(with: userIDs) { throw Unreachable.offline }
                return try userIDs.filter { !state.omitted.contains($0) }.map { userID in
                    if state.nameless.contains(userID) {
                        return try Profile(displayName: nil, phone: String?.none, email: nil, userID: userID, username: Username("ada"))
                    }
                    return try Profile(displayName: "Ada", phone: String?.none, email: nil, userID: userID)
                }
            },
            cache: { profiles in
                recorder.withState { state in
                    for (userID, profile) in profiles {
                        state.cached[userID] = profile
                        state.table[userID] = ConversationMember(
                            userID: userID,
                            displayName: profile.displayName ?? ""
                        )
                    }
                }
            }
        )
    }

    @Test("A preload that finishes after the screen appeared lands without another hydrateIfReady")
    func preloadLandsItselfWhenItFinishesLate() async throws {
        let recorder = Recorder()
        let sender = UserID()
        let gate = DispatchSemaphore(value: 0)
        let directory = KnownAuthorDirectory(
            read: {
                gate.wait()
                return recorder.withState { $0.table }
            },
            fetch: { _ in throw Unreachable.offline },
            cache: { _ in }
        )
        recorder.withState { $0.table[sender] = ConversationMember(userID: sender, displayName: "Ada") }

        directory.preload()
        directory.hydrateIfReady() // the screen's onAppear, with the read still running
        #expect(directory.snapshot.membersByUserID.isEmpty)

        gate.signal()
        for _ in 0..<200 where directory.snapshot.membersByUserID.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(directory.snapshot.membersByUserID[sender]?.displayName == "Ada")
    }

    @Test("A sender the local cache cannot name is fetched, cached and landed in the snapshot")
    func fetchesAndCachesAnUnknownSender() async {
        let recorder = Recorder()
        let sender = UserID()
        let directory = directory(recorder)

        await directory.resolve([sender])

        #expect(recorder.calls == [[sender]])
        #expect(recorder.cached[sender]?.displayName == "Ada")
        #expect(directory.snapshot.membersByUserID[sender]?.displayName == "Ada")
    }

    @Test("Names persisted by an earlier session are in the snapshot at the first cached render")
    func namesPersistedByAnEarlierSessionLandOnFirstRender() async throws {
        let recorder = Recorder()
        let sender = UserID()
        recorder.withState { $0.table[sender] = ConversationMember(userID: sender, displayName: "Grace") }
        let directory = directory(recorder)

        directory.preload()
        for _ in 0..<200 where directory.snapshot === KnownAuthorDirectory.Snapshot.empty {
            directory.hydrateIfReady()
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(directory.snapshot.membersByUserID[sender]?.displayName == "Grace")
        #expect(recorder.calls.isEmpty)
    }

    @Test("A reload that finds the same names does not replace the snapshot")
    func unchangedReloadKeepsTheSnapshot() async {
        let recorder = Recorder()
        let sender = UserID()
        recorder.withState { $0.table[sender] = ConversationMember(userID: sender, displayName: "Grace") }
        let directory = directory(recorder)
        await directory.reload()
        let before = directory.snapshot

        await directory.reload()
        await directory.resolve([sender])

        #expect(directory.snapshot === before)
    }

    @Test("A sender the local cache already names costs no round trip")
    func skipsSendersTheCacheAlreadyNames() async {
        let recorder = Recorder()
        let sender = UserID()
        recorder.withState { $0.table[sender] = ConversationMember(userID: sender, displayName: "Grace") }
        let directory = directory(recorder)
        await directory.reload()

        await directory.resolve([sender])

        #expect(recorder.calls.isEmpty)
    }

    @Test("A sender is asked about once, however often the transcript re-maps")
    func asksOncePerSender() async {
        let recorder = Recorder()
        let sender = UserID()
        let directory = directory(recorder)

        await directory.resolve([sender])
        await directory.resolve([sender])

        #expect(recorder.calls == [[sender]])
    }

    @Test("A failed fetch is retried, so a sender is not lost to one bad request")
    func retriesAfterAFailure() async {
        let recorder = Recorder()
        let sender = UserID()
        recorder.withState { $0.failing = [sender] }
        let directory = directory(recorder)

        await directory.resolve([sender])
        #expect(directory.snapshot.membersByUserID[sender] == nil)

        recorder.withState { $0.failing = [] }
        await directory.resolve([sender])

        #expect(recorder.calls == [[sender], [sender]])
        #expect(directory.snapshot.membersByUserID[sender]?.displayName == "Ada")
    }

    @Test("A resolved sender invalidates the snapshot, so a Chats row reading it redraws")
    func resolveInvalidatesSnapshotObservers() async {
        let recorder = Recorder()
        let sender = UserID()
        let directory = directory(recorder)

        await confirmation("snapshot invalidated") { invalidated in
            withObservationTracking {
                _ = directory.snapshot
            } onChange: {
                invalidated()
            }
            await directory.resolve([sender])
        }
    }

    @Test("A nameless sender is attributed for this launch, without being cached or asked again")
    func resolve_namelessSender_heldForLaunchNotCached() async {
        let recorder = Recorder()
        let sender = UserID()
        recorder.withState { $0.nameless = [sender] }
        let directory = directory(recorder)

        await directory.resolve([sender])
        await directory.resolve([sender])

        #expect(recorder.calls == [[sender]])
        #expect(recorder.cached[sender] == nil)
        let member = directory.snapshot.membersByUserID[sender]
        #expect(member?.displayName == "")
        #expect(member?.username == Username("ada"))
    }

    @Test("Senders asked about in one call go out in one request, repeats dropped")
    func resolve_manySenders_oneRequestWithoutRepeats() async {
        let recorder = Recorder()
        let (ada, grace) = (UserID(), UserID())
        let directory = directory(recorder)

        await directory.resolve([ada, grace, ada])

        #expect(recorder.calls == [[ada, grace]])
        #expect(directory.snapshot.membersByUserID[ada]?.displayName == "Ada")
        #expect(directory.snapshot.membersByUserID[grace]?.displayName == "Ada")
    }

    @Test("Senders asked about while a request runs join the next one; a sender already in flight is not asked again")
    func resolve_whileInFlight_coalescesIntoTheNextRequest() async throws {
        let recorder = Recorder()
        let (first, second, third) = (UserID(), UserID(), UserID())
        let (released, release) = AsyncStream<Void>.makeStream()
        let directory = KnownAuthorDirectory(
            read: { recorder.withState { $0.table } },
            fetch: { userIDs in
                let isFirstCall = recorder.withState { state in
                    state.calls.append(userIDs)
                    return state.calls.count == 1
                }
                if isFirstCall {
                    for await _ in released { break }
                }
                return try userIDs.map { try Profile(displayName: "Ada", phone: String?.none, email: nil, userID: $0) }
            },
            cache: { profiles in
                recorder.withState { state in
                    for (userID, profile) in profiles {
                        state.table[userID] = ConversationMember(userID: userID, displayName: profile.displayName ?? "")
                    }
                }
            }
        )

        let opening = Task { await directory.resolve([first]) }
        for _ in 0..<200 where recorder.calls.isEmpty { await Task.yield() }
        // One row at a time, the way a transcript asks while the first request is still out.
        let rowA = Task { await directory.resolve([second, first]) }
        let rowB = Task { await directory.resolve([third]) }
        for _ in 0..<200 where directory.pending.count < 2 { await Task.yield() }
        release.yield()
        release.finish()
        await opening.value
        await rowA.value
        await rowB.value

        #expect(recorder.calls == [[first], [second, third]])
        #expect(directory.snapshot.membersByUserID[third]?.displayName == "Ada")
    }

    @Test("A sender the response leaves out is held nameless for this launch, without being cached or asked again")
    func resolve_omittedSender_heldNamelessNotCached() async {
        let recorder = Recorder()
        let (known, unknown) = (UserID(), UserID())
        recorder.withState { $0.omitted = [unknown] }
        let directory = directory(recorder)

        await directory.resolve([known, unknown])
        await directory.resolve([unknown])

        #expect(recorder.calls == [[known, unknown]])
        #expect(recorder.cached[unknown] == nil)
        #expect(directory.snapshot.membersByUserID[unknown]?.displayName == "")
        #expect(directory.snapshot.membersByUserID[known]?.displayName == "Ada")
    }
}
