#if DEBUG
import Foundation
import notify
import os
import Testing
import SwiftUI
import FlipcashAPI
import FlipcashStore
import GRPCCore
import GRPCNIOTransportHTTP2
@testable import FlipcashCore
@testable import Flipcash

/// The Withdraw v2 scenarios offline: the shipping transaction client against the scripted server.
@MainActor
@Suite("Scripted withdrawal", .serialized)
struct ScriptedWithdrawTests {
    private static let service = "ocp.transaction.v1.Transaction/"
    // MARK: - Pending withdrawals -

    @Test("A pending withdrawal whose wallet can't be read holds a swipe back, though the swap beside it can be",
          arguments: ChangedAnswers.Fault.allCases)
    func unreadablePending_sendsNothing(_ fault: ChangedAnswers.Fault) async throws {
        try ScriptedCallLog.reset(recording: false)
        let answers = ChangedAnswers()
        let app = try await SignedInApp(Run(Swapping.send.rawValue), holding: .creation, rewriting: answers.rewrite)
        defer { app.close() }
        app.server.release()
        let elsewhere = fault.applied(to: ChangedAnswers.withdrawal(to: app.run.ledger.destination))
        answers.changePending { $0 = .with { $0.swaps = [ChangedAnswers.buy, elsewhere] } }

        try await app.submit().value

        #expect(app.server.calls.contains(Self.service + "GetPendingSwaps"))
        #expect(app.coordinator.state == .failed(.pendingElsewhere))
        #expect(app.server.creations == 0)
        #expect(app.server.fundings == 0)
        #expect(app.store.attempt == nil)

        // The readable swap alone holds nothing back, once the user swipes again.
        answers.changePending { $0 = .with { $0.swaps = [ChangedAnswers.buy] } }
        #expect(app.server.creations == 0)
        try await app.submit().value
        guard case .succeeded = app.coordinator.state else {
            Issue.record("Ended \(app.coordinator.state)")
            return
        }
        #expect(app.server.creations == 1)
        #expect(app.server.fundings == 1)
    }

    @Test("A kept withdrawal that was never funded stays locked while the list can't be read", arguments: ChangedAnswers.Fault.allCases)
    func unreadablePending_unlocksNothing(_ fault: ChangedAnswers.Fault) async throws {
        let answers = ChangedAnswers()
        let app = try await SignedInApp.refusedAfterSignOut(answers)
        defer { app.close() }
        let kept = try #require(app.store.attempt)
        answers.changePending { answer in
            answer.swaps = [ChangedAnswers.buy] + answer.swaps.map(fault.applied(to:))
        }

        let returned = try await app.signInAgain()
        defer { returned.session.withdrawal.stop() }
        for _ in 0..<3 {
            await returned.session.withdrawal.reconcile()
            #expect(!Money.offersWithdraw(returned))
        }
        #expect(app.store.attempt == kept)

        // A swipe that gets past Money anyway neither funds it nor starts another in its place.
        let terms = try SignedInApp.terms(in: returned)
        await returned.session.withdrawal.submit(terms: terms, address: app.run.ledger.destination)
        #expect(app.server.creations == 1)
        #expect(app.server.fundings == 1, "Only the one the server refused")
        #expect(app.store.attempt == kept)

        answers.changePending(nil)
        await returned.session.withdrawal.reconcile()
        #expect(Money.offersWithdraw(returned))
        #expect(app.server.creations == 1)
        #expect(app.server.fundings == 1)
    }

    /// How this device lost track of a send the server holds as created and nothing funded.
    enum Interruption: CaseIterable {
        /// Logged out before the server said it had created it.
        case logoutBeforeCreated
        /// Logged out before the terms to sign arrived.
        case logoutBeforeTerms
        /// Closed before the server's refusal to fund it arrived.
        case closedBeforeRefusal
    }

    @Test("Money never offers a withdrawal while this device's own send may still land", arguments: Interruption.allCases)
    func ownCreatedSend_mayLand_keepsMoneyLocked(_ interruption: Interruption) async throws {
        try ScriptedCallLog.reset(recording: false)
        let answers = ChangedAnswers()
        if interruption == .closedBeforeRefusal { answers.refuseNextFunding() }
        let app = try await SignedInApp(
            Run(Swapping.send.rawValue),
            holding: interruption == .logoutBeforeCreated ? .creation : .fundingTerms,
            rewriting: answers.rewrite
        )
        defer { app.close() }
        let submitting = try app.submit()
        try #require(try await Run.eventually { app.server.isHolding })
        let kept = try #require(app.store.attempt)
        let swap = try #require(kept.send?.ids.swap)
        app.signOut()
        app.server.release()
        await submitting.value
        // A closed app writes nothing more, so what it kept at that moment is what it opens on.
        if interruption == .closedBeforeRefusal { #expect(app.store.save(kept)) }
        #expect(app.store.attempt == kept)
        #expect(app.mayLand)
        let fundings = app.server.fundings

        let returned = try await app.signInAgain()
        defer { returned.session.withdrawal.stop() }
        #expect(Money.kind(returned) == .amount, "Only the kept send disables the button")
        for _ in 0..<3 {
            #expect(!Money.offersWithdraw(returned))
            await returned.session.withdrawal.reconcile()
        }
        #expect(!Money.offersWithdraw(returned))
        #expect(try app.run.state(of: swap) == .created)
        #expect(app.server.creations == 1)
        #expect(app.server.fundings == fundings)
    }

    @Test("A refusal the open app heard leaves Money available, there and after a relaunch")
    func ownCreatedSend_refusalHeard_isLeftUnpaid() async throws {
        try ScriptedCallLog.reset(recording: false)
        let answers = ChangedAnswers()
        answers.refuseNextFunding()
        let app = try await SignedInApp(Run(Swapping.send.rawValue), holding: .creation, rewriting: answers.rewrite)
        defer { app.close() }
        app.server.release()
        try await app.submit().value
        let swap = try #require(app.store.attempt?.send?.ids.swap)
        #expect(!app.mayLand)
        #expect(try app.run.state(of: swap) == .created)
        #expect(Money.offersWithdraw(app.container))
        app.signOut()

        let returned = try await app.signInAgain()
        defer { returned.session.withdrawal.stop() }
        #expect(Money.offersWithdraw(returned))
        try await Money.withdraw(returned, to: app.run.ledger.destination, client: app.client)

        #expect(try await Run.eventually { returned.session.withdrawal.state == .failed(.pendingElsewhere) })
        #expect(app.server.creations == 1)
        #expect(app.server.fundings == 1)
    }

    // MARK: - Shared Money and Dollars entry -

    @Test("Nothing goes out when a block clears until the user confirms again, and then one send does")
    func more_blockClears_waitsForAnotherConfirmation() async throws {
        try ScriptedCallLog.reset(recording: false)
        let answers = ChangedAnswers()
        let app = try await SignedInApp(Run(Swapping.send.rawValue), holding: .creation, rewriting: answers.rewrite)
        defer { app.close() }
        app.server.release()
        let elsewhere = ChangedAnswers.withdrawal(to: app.run.ledger.destination)
        answers.changePending { $0 = .with { $0.swaps = [elsewhere] } }
        try await Money.withdraw(app.container, to: app.run.ledger.destination, client: app.client)
        #expect(app.container.session.withdrawal.state == .failed(.pendingElsewhere))

        answers.changePending(nil)
        await app.container.session.withdrawal.reconcile()
        #expect(app.server.creations == 0)
        #expect(app.server.fundings == 0)

        try await Money.withdraw(app.container, to: app.run.ledger.destination, client: app.client)
        #expect(app.server.pendingReads == 3)
        #expect(app.server.creations == 1)
        #expect(app.server.fundings == 1)
        #expect(app.server.fundingMessages == 2)
        #expect(app.run.responder.withState { $0.balance } == 15_000_000)
    }

    @Test("A Dollars page without Money follows a kept withdrawal until entry is available")
    func dollarsFollowsWithdrawal() async throws {
        let app = try await SignedInApp.refusedAfterSignOut(ChangedAnswers())
        defer { app.close() }
        let returned = try await app.signInAgain()
        defer { returned.session.prepareForLogout() }
        let dollars = WithdrawPresentation(returned)
        try #require(dollars.action == .disabled)
        let host = HostedWindow(
            Text("Dollars")
                .withdrawPresentation(dollars)
                .injectingEnvironment(from: returned)
                .injectingEnvironment(from: app.network)
        )
        defer { host.close() }
        #expect(try await Run.eventually { dollars.action == .amount })
        #expect(app.server.creations == 1)
        #expect(app.server.fundings == 1)
    }

    @Test("Leaving a send in progress blocks both openers, including after signing back in")
    func dollarsAndMoneyShareOneAttempt() async throws {
        try ScriptedCallLog.reset(recording: false)
        let app = try await SignedInApp(Run(Swapping.send.rawValue), holding: .fundingTerms)
        defer { app.close() }
        let money = WithdrawPresentation(app.container)
        let dollars = WithdrawPresentation(app.container)
        money.appeared()
        try #require(dollars.open())
        let sending = try app.submit()
        try #require(try await Run.eventually { app.server.isHolding })
        let kept = try #require(app.store.attempt)
        #expect(!money.followsWithdrawal)
        dollars.close()
        #expect(money.followsWithdrawal)
        dollars.appeared()
        #expect(!money.followsWithdrawal)
        #expect(dollars.followsWithdrawal)
        dollars.disappeared()
        #expect(money.followsWithdrawal)
        #expect(!Money.offersWithdraw(app.container))
        #expect(!dollars.open())
        app.signOut()
        app.server.release()
        await sending.value

        let returned = try await app.signInAgain()
        defer { returned.session.withdrawal.stop() }
        #expect(!Money.offersWithdraw(returned))
        #expect(!WithdrawPresentation(returned).open())
        #expect(app.store.attempt == kept)
        #expect(app.server.creations == 1)
        #expect(app.server.fundings == 1)
    }

    @Test("Another currency goes out from More without asking for pending swaps, though one pays the same wallet")
    func more_otherCurrency_isNotChecked() async throws {
        try ScriptedCallLog.reset(recording: false)
        let answers = ChangedAnswers()
        let app = try await SignedInApp(Run(Swapping.sale.rawValue), holding: .creation, rewriting: answers.rewrite)
        defer { app.close() }
        app.server.release()
        let destination = app.run.ledger.destination
        let elsewhere = ChangedAnswers.withdrawal(to: destination)
        answers.changePending { $0 = .with { $0.swaps = [elsewhere] } }
        let mint = try app.run.token("jeffy").address
        let model = WithdrawViewModel(container: app.network, sessionContainer: app.container)
        // Set before the currency, since the scripted server only looks this wallet up for Dollars.
        model.enteredAddress = destination.base58
        model.setBalance(try #require(app.container.session.balances(for: .oneToOne).first { $0.stored.mint == mint }))
        model.enteredAmount = "1"
        model.destinationMetadata = DestinationMetadata(
            kind: .owner, destination: destination, mint: mint, isValid: true, requiresInitialization: false, fee: .zero(mint: mint)
        )
        try #require(model.canCompleteWithdrawal)
        let more = MoreWithdraw(model: model)

        try more.confirm()
        try await more.settle()

        #expect(app.server.pendingReads == 0)
        #expect(app.server.creations == 0)
        // The scenario has no such payment to accept, so its refusal is what the screen shows.
        #expect(app.server.fundings == 1, "Its own intent reached the server")
        #expect(more.showsError)
    }

    // MARK: - Sign-out -

    /// What ends the session a withdrawal was approved in.
    enum Departure: CaseIterable { case logout, switchAccount, signInAgain }

    /// Which swap the app is creating when its session ends.
    enum Swapping: String, CaseIterable {
        case send = "withdraw-dollars", sale = "withdraw-mixed"
    }

    @Test("A swap answered as created after its session ended is never funded, and keeps its ids",
          arguments: Swapping.allCases, Departure.allCases)
    func createdAfterSignOut_isNotFunded(_ swapping: Swapping, _ departure: Departure) async throws {
        try ScriptedCallLog.reset(recording: false)
        let app = try await SignedInApp(Run(swapping.rawValue), holding: .creation)
        defer { app.close() }
        let submitting = try app.submit()
        try #require(try await Run.eventually { app.server.isHolding })
        let kept = try #require(app.store.attempt)
        let shown = app.coordinator.state

        app.signOut()
        let next = try await app.arrive(by: departure)
        await next?.withdrawal.reconcile()
        // Only the account's own next session may still be reading the swap.
        let own = departure == .signInAgain ? [Self.service + "GetSwap"] : []
        let callsAtRelease = app.server.calls.filter { !own.contains($0) }
        app.server.release()
        await submitting.value

        #expect(app.server.creations == 1)
        #expect(app.server.fundings == 0)
        #expect(app.server.calls.filter { !own.contains($0) } == callsAtRelease, "Nothing reads or refreshes for the session that ended")
        #expect(app.run.responder.withState { $0.balance } == app.run.seed.dollarsUsdfQuarks)
        #expect(app.coordinator.state == shown)
        #expect(app.coordinator.processing == nil)
        #expect(app.store.attempt == kept, "The server has the swap, so its ids stay")
        #expect(app.mayLand)
        #expect(!app.store.isBusy)

        // Reading it back, on the account's next session or after a restart, starts and funds nothing.
        let returned = try await app.signIn()
        await returned.withdrawal.reconcile()
        await returned.withdrawal.resume()
        #expect(returned.withdrawal.blocksRepeat)
        #expect(app.server.creations == 1)
        #expect(app.server.fundings == 0)
        #expect(app.store.attempt == kept)
        returned.withdrawal.stop()
    }

    @Test("A swap answered as created after its record was let go is never funded", arguments: Swapping.allCases)
    func createdAfterLetGo_isNotFunded(_ swapping: Swapping) async throws {
        try ScriptedCallLog.reset(recording: false)
        let app = try await SignedInApp(Run(swapping.rawValue), holding: .creation)
        defer { app.close() }
        let submitting = try app.submit()
        try #require(try await Run.eventually { app.server.isHolding })
        let kept = try #require(app.store.attempt)
        #expect(kept.waitedFunding == [false], "The record says so before the swap is started")
        let ids = try #require(kept.send?.ids ?? kept.sells.last?.ids)
        #expect(app.store.letGo(id: kept.id, of: [ids]) != nil)

        app.server.release()
        await submitting.value

        #expect(app.server.creations == 1)
        #expect(app.server.fundings == 0)
        #expect(try app.run.state(of: #require(ids.swap)) == .created)
        #expect(app.run.responder.withState { $0.balance } == app.run.seed.dollarsUsdfQuarks)
        #expect(app.store.attempt == nil)
        app.coordinator.stop()
    }

    @Test("A funding asked for is kept as one that may be signed, so its record can't be let go", arguments: Swapping.allCases)
    func fundingTerms_keepTheRecord(_ swapping: Swapping) async throws {
        try ScriptedCallLog.reset(recording: false)
        let app = try await SignedInApp(Run(swapping.rawValue), holding: .fundingTerms)
        defer { app.close() }
        let submitting = try app.submit()
        try #require(try await Run.eventually { app.server.isHolding })
        let kept = try #require(app.store.attempt)

        #expect(kept.waitedFunding == [true])
        #expect(app.store.letGo(id: kept.id, of: [try #require(kept.send?.ids ?? kept.sells.last?.ids)]) == nil)

        app.server.release()
        await submitting.value
        #expect(app.server.fundings == app.server.creations)
        guard case .succeeded = app.coordinator.state else {
            Issue.record("Expected success, got \(app.coordinator.state)")
            return
        }
        app.coordinator.stop()
    }

    @Test("A sale from outside a withdrawal has no such record to ask, and is funded even after logout")
    func saleOutsideWithdrawal_isFunded() async throws {
        try ScriptedCallLog.reset(recording: false)
        let app = try await SignedInApp(Run(Swapping.sale.rawValue), holding: .creation)
        defer { app.close() }
        let sale = try #require(app.run.seed.sales.first), token = try app.run.token(sale.source), proofs = try app.run.proofs()
        let state = VerifiedState(rateProto: proofs.rate, reserveProto: proofs.reserves[token.address.data])
        let amount = try app.run.saleAmount(quarks: sale.tokenQuarks, token: token, state: state)
        let session = app.container.session
        let selling = Task { try await session.sell(amount: amount, verifiedState: state, in: token.address) }
        try #require(try await Run.eventually { app.server.isHolding })

        app.signOut()
        app.server.release()
        _ = try await selling.value

        #expect(app.server.fundings == 1)
        #expect(app.server.fundingMessages == 2)
        #expect(app.store.attempt == nil)
    }

    @Test("A funding already asked for when the session ends is never signed, and stays unresolved", arguments: Swapping.allCases)
    func fundingTermsAfterSignOut_areNotSigned(_ swapping: Swapping) async throws {
        try ScriptedCallLog.reset(recording: false)
        let app = try await SignedInApp(Run(swapping.rawValue), holding: .fundingTerms)
        defer { app.close() }
        let submitting = try app.submit()
        try #require(try await Run.eventually { app.server.isHolding })
        let kept = try #require(app.store.attempt)

        app.signOut()
        app.server.release()
        await submitting.value

        #expect(app.server.fundings == 1)
        #expect(app.server.fundingMessages == 1)
        #expect(app.run.responder.withState { $0.balance } == app.run.seed.dollarsUsdfQuarks)
        #expect(app.store.attempt == kept)
        #expect(app.mayLand)
    }

    /// When a funding of an already created swap stops being allowed.
    enum GateClosing: CaseIterable {
        case beforeRequest, beforeSignatures, never
    }

    @Test("The client asks again before each message that funds a swap left created",
          arguments: Swapping.allCases, GateClosing.allCases)
    func client_mayFund_createdSwap(_ swapping: Swapping, _ closing: GateClosing) async throws {
        try ScriptedCallLog.reset(recording: false)
        let run = try Run(swapping.rawValue)
        let server = try await HeldSwapServer(run.responder, holding: .fundingTerms)
        defer { server.stop() }
        let swap = SwapId.generate(), funding = try #require(PublicKey.generate())
        let isAllowed = OSAllocatedUnfairLock(initialState: closing != .beforeRequest)

        try await run.withClient(port: server.port) { client in
            let service = TransactionService(client: client)
            await #expect(throws: ErrorSwap.self) {
                switch swapping {
                case .send: try await run.send(through: service, swap: swap, funding: funding, mayFund: { false })
                case .sale: try await run.sell(run.seed.sales[0], through: service, swap: swap, funding: funding, mayFund: { false })
                }
            }
            #expect(try run.state(of: swap) == .created)
            #expect(server.fundings == 0)

            let retry = Task {
                try await run.fund(swapping, swap: swap, funding: funding, through: service, mayFund: { isAllowed.withLock { $0 } })
            }
            switch closing {
            case .beforeRequest:
                // Nothing reaches the server to hold.
                break
            case .beforeSignatures, .never:
                try #require(try await Run.eventually { server.isHolding })
                if closing == .beforeSignatures { isAllowed.withLock { $0 = false } }
            }
            server.release()

            if closing == .never {
                #expect(try await retry.value == swap)
            } else {
                let error = await #expect(throws: ErrorSwap.self) { try await retry.value }
                guard case .fundingIntent = error else {
                    Issue.record("The created swap was reported as \(String(describing: error))")
                    return
                }
                #expect(try WithdrawCallFailure(#require(error)) == .unknown)
            }
        }

        #expect(server.creations == 1)
        switch closing {
        case .beforeRequest:
            #expect(server.fundings == 0)
            #expect(server.fundingMessages == 0)
        case .beforeSignatures:
            #expect(server.fundings == 1)
            #expect(server.fundingMessages == 1)
        case .never:
            #expect(server.fundings == 1)
            #expect(server.fundingMessages == 2)
        }
        #expect(try (run.state(of: swap) == .created) == (closing != .never))
    }

    @Test("After logout a withdrawal's created swap can't be funded, and one from outside a withdrawal still is")
    func createdSwap_afterSignOut_onlyWithdrawalIsFenced() async throws {
        try ScriptedCallLog.reset(recording: false)
        let app = try await SignedInApp(Run(Swapping.send.rawValue), holding: .creation)
        defer { app.close() }
        let submitting = try app.submit()
        try #require(try await Run.eventually { app.server.isHolding })
        app.signOut()
        app.server.release()
        await submitting.value
        let ids = try #require(app.store.attempt?.send?.ids)
        let swap = try #require(ids.swap), funding = try #require(ids.fundingIntent)
        let state = try VerifiedState(rateProto: app.run.proofs().rate)
        let amount = ExchangedFiat.compute(
            onChainAmount: TokenAmount(quarks: 10_000_000, mint: .usdf), rate: state.rate, supplyQuarks: nil
        )
        let session = app.container.session

        await #expect(throws: WithdrawTransportError.signedOut) {
            try await session.fundCreatedWithdrawal(
                swapId: swap, fundingIntentID: funding, amount: amount, to: .usdc, verifiedState: state
            )
        }
        #expect(app.server.fundings == 0)
        #expect(try app.run.state(of: swap) == .created)

        try await session.fundCreatedSwap(
            swapId: swap, fundingIntentID: funding, quarks: 10_000_000, from: .usdf, to: .usdc, verifiedState: state
        )
        #expect(app.server.creations == 1)
        #expect(app.server.fundings == 1)
        #expect(app.server.fundingMessages == 2)
        #expect(app.run.responder.withState { $0.balance } == 15_000_000)
    }

    @Test("A refresh every screen shares still stores what it read as the session ends",
          arguments: [HeldSwapServer.Answer.userFlags, .accounts, .mints])
    func sharedRefreshAfterSignOut_isUnchanged(_ answer: HeldSwapServer.Answer) async throws {
        try ScriptedCallLog.reset(recording: false)
        let app = try await SignedInApp(Run("withdraw-pool-fee-changed"), holding: answer)
        defer { app.close() }
        try await app.goStale()
        let session = app.container.session
        let refreshing = Task {
            if answer == .userFlags { try await session.updateUserFlags() } else { try await session.fetchBalance() }
        }
        try #require(try await Run.eventually { app.server.isHolding })

        app.signOut()
        app.server.release()
        try await refreshing.value

        let after = try app.stored()
        #expect(after.fee == (answer == .userFlags ? 250_000 : SignedInApp.stale))
        #expect(after.dollars == (answer == .userFlags ? SignedInApp.stale : 4_000_000))
    }
}

// MARK: - Run -

/// One scripted withdrawal session, logged in with a key made for the test.
@MainActor
private final class Run {
    let scenario: ScriptedScenario
    let responder: ScriptedResponder
    let key: KeyPair
    let ledger: ScriptedWithdrawLedger
    var seed: ScriptedWithdrawSeed { ledger.seed }
    /// The account cluster the app's session uses for Dollars.
    var cluster: AccountCluster {
        AccountCluster(authority: DerivedKey(path: .primary(), keyPair: key), mint: .usdf, timeAuthority: .usdcAuthority)
    }

    init(_ id: String, key: KeyPair? = nil) throws {
        let (scenario, allowlist) = try ScriptedMode.load(id: id, from: .main)
        self.scenario = scenario
        responder = try ScriptedResponder(scenario: scenario, allowlist: allowlist, isRecording: false)
        self.key = try #require(key ?? KeyPair.generate())
        ledger = try #require(responder.withState { $0.withdraw })
        try Self.login(responder, key: self.key)
    }

    static func login(_ responder: ScriptedResponder, key: KeyPair) throws {
        let login = try Flipcash_Account_V1_LoginRequest.with {
            $0.auth.keyPair.pubKey.value = key.publicKey.data
        }.serializedBytes() as [UInt8]
        _ = try ScriptedFixtures.response(responder, "flipcash.account.v1.Account/Login", login)
    }

    func release() throws { try responder.withState { try $0.withdraw?.release() } }

    /// Whether `condition` holds within two seconds.
    static func eventually(_ condition: () throws -> Bool) async throws -> Bool {
        for _ in 0..<200 {
            if try condition() { return true }
            try await Task.sleep(for: .milliseconds(10))
        }
        return try condition()
    }

    /// Runs `body` with the app's gRPC client connected to a server already listening on `port`.
    func withClient(port: Int, _ body: (GRPCClient<AppTransport>) async throws -> Void) async throws {
        let client = try GRPCTransport.makeClient(for: .init(host: "127.0.0.1", port: port, isPlaintext: true))
        let connection = Task { try await client.runConnections() }
        defer {
            client.beginGracefulShutdown()
            connection.cancel()
        }
        try await body(client)
    }

    @discardableResult
    func sell(_ sale: ScriptedWithdrawSeed.Sale, through service: TransactionService,
              swap: SwapId = .generate(), funding: PublicKey = .generate()!,
              mayFund: @escaping @Sendable () -> Bool = { true }) async throws -> SwapId {
        let token = try token(sale.source), proofs = try proofs()
        let state = VerifiedState(rateProto: proofs.rate, reserveProto: proofs.reserves[token.address.data])
        let amount = try saleAmount(quarks: sale.tokenQuarks, token: token, state: state)
        return try await withCheckedThrowingContinuation { continuation in
            service.sell(amount: amount, verifiedState: state, in: token, owner: cluster,
                         swapId: swap, fundingIntentID: funding, mayFund: mayFund) {
                continuation.resume(with: $0.mapError { $0 as any Error })
            }
        }
    }

    @discardableResult
    func send(through service: TransactionService, swap: SwapId = .generate(), funding: PublicKey = .generate()!,
              mayFund: @escaping @Sendable () -> Bool = { true }) async throws -> SwapId {
        let send = try #require(seed.send), proofs = try proofs()
        let amount = try sendAmount(rate: proofs.rate)
        return try await withCheckedThrowingContinuation { continuation in
            service.withdrawAsUSDC(
                amount: amount, verifiedState: VerifiedState(rateProto: proofs.rate),
                destinationOwner: ledger.destination, fee: TokenAmount(quarks: send.feeUsdfQuarks, mint: .usdf),
                sourceCluster: cluster, swapId: swap, fundingIntentID: funding, mayFund: mayFund
            ) {
                continuation.resume(with: $0.mapError { $0 as any Error })
            }
        }
    }

    /// Funds a swap the server holds in CREATED, as reading one back does.
    func fund(_ swapping: ScriptedWithdrawTests.Swapping, swap: SwapId, funding: PublicKey, through service: TransactionService,
              mayFund: @escaping @Sendable () -> Bool) async throws -> SwapId {
        let proofs = try proofs()
        let amount: ExchangedFiat, state: VerifiedState, from: MintMetadata, to: MintMetadata, source: AccountCluster
        switch swapping {
        case .send:
            state = VerifiedState(rateProto: proofs.rate)
            (amount, from, to, source) = (try sendAmount(rate: proofs.rate), .usdf, .usdc, cluster)
        case .sale:
            let sale = seed.sales[0], token = try token(sale.source)
            state = VerifiedState(rateProto: proofs.rate, reserveProto: proofs.reserves[token.address.data])
            amount = try saleAmount(quarks: sale.tokenQuarks, token: token, state: state)
            (from, to) = (token, .usdf)
            source = try cluster.use(mint: token.address, timeAuthority: #require(token.vmMetadata).authority)
        }
        return try await withCheckedThrowingContinuation { continuation in
            service.fundSwap(swapId: swap, fundingIntentID: funding, amount: amount, verifiedState: state,
                             fromMint: from, toMint: to, sourceCluster: source, mayFund: mayFund) {
                continuation.resume(with: $0.mapError { $0 as any Error })
            }
        }
    }

    func state(of swap: SwapId) throws -> SwapState {
        var request = Ocp_Transaction_V1_GetSwapRequest()
        request.id = swap.codeSwapID
        request.owner = key.publicKey.solanaAccountID
        request.signature = request.sign(with: key)
        let bytes = try ScriptedFixtures.response(responder, "ocp.transaction.v1.Transaction/GetSwap", request.serializedBytes())
        let answer = try Ocp_Transaction_V1_GetSwapResponse(serializedBytes: bytes)
        return try #require(SwapMetadata(answer.swap)).state
    }

    // MARK: Prices

    struct Proofs {
        let rate: Ocp_Currency_V1_VerifiedCoreMintFiatExchangeRate
        let reserves: [Data: Ocp_Currency_V1_VerifiedLaunchpadCurrencyReserveState]
    }

    /// The scenario currency's rate and every reserve, as the live stream serves them now.
    func proofs() throws -> Proofs {
        let messages = try responder.withState { state in
            let ledger = try #require(state.withdraw)
            return try ledger.snapshot().map { try Ocp_Currency_V1_StreamLiveMintDataResponse(serializedBytes: $0) }
        }
        let rates = messages.flatMap(\.data.coreMintFiatExchangeRates.exchangeRates)
        let reserves = messages.flatMap(\.data.launchpadCurrencyReserveStates.reserveStates)
        return Proofs(
            rate: try #require(rates.first { $0.exchangeRate.currencyCode == seed.currency.lowercased() }),
            reserves: Dictionary(uniqueKeysWithValues: reserves.map { ($0.reserveState.mint.value, $0) })
        )
    }

    /// The token as the app reads it from `GetMints`.
    func token(_ id: String) throws -> MintMetadata {
        let bytes = try ScriptedFixtures.response(responder, "ocp.currency.v1.Currency/GetMints", [])
        let mint = try #require(ledger.tokens.first { $0.id == id }).mint.base58
        return try MintMetadata(#require(Ocp_Currency_V1_GetMintsResponse(serializedBytes: bytes).metadataByAddress[mint]))
    }

    /// The amount `WithdrawAuthorization.signedSale` signs.
    func saleAmount(quarks: UInt64, token: MintMetadata, state: VerifiedState) throws -> ExchangedFiat {
        let onChain = TokenAmount(quarks: quarks, mint: token.address)
        let gross = ExchangedFiat.compute(onChainAmount: onChain, rate: state.rate, supplyQuarks: state.supplyFromBonding).nativeAmount
        var micros = gross.value * 1_000_000, rounded = Decimal()
        NSDecimalRound(&rounded, &micros, 0, .plain)
        return ExchangedFiat(onChainAmount: onChain, nativeAmount: FiatAmount(value: rounded / 1_000_000, currency: gross.currency),
                             currencyRate: state.rate)
    }

    /// The amount `WithdrawAuthorization.signedSend` signs.
    /// The send is the fixture's own figure (`send.usdfQuarks`), not the amount entered: a sale's fees come out of
    /// the amount, so the entered $10.00 sends $9.94 once a $4.00 Dollars balance is topped up.
    private func sendAmount(rate: Ocp_Currency_V1_VerifiedCoreMintFiatExchangeRate) throws -> ExchangedFiat {
        let rate = VerifiedState(rateProto: rate).rate
        let send = try #require(seed.send)
        let micros = WithdrawPricing.displayMicros(UInt64(send.usdfQuarks), at: rate)
        return ExchangedFiat(
            onChainAmount: TokenAmount(quarks: UInt64(send.usdfQuarks), mint: .usdf),
            nativeAmount: FiatAmount(value: Decimal(micros) / 1_000_000, currency: rate.currency),
            currencyRate: rate
        )
    }
}

private extension WithdrawSubmissionStore.Attempt {

    /// What each swap still waited on keeps about its funding.
    var waitedFunding: [Bool?] {
        sells.filter { !$0.completed && $0.mayLand }.map(\.fundingMaySign) + (send.map { [$0.fundingMaySign] } ?? [])
    }
}

// MARK: - Signed-in app -

/// The app's own session, client, transport and coordinator for one scripted account, over a server
/// that can keep an answer back.
@MainActor
private final class SignedInApp {
    let run: Run
    let server: HeldSwapServer
    let container: SessionContainer
    let coordinator: WithdrawSubmissionCoordinator
    let network: Container

    /// The client every session of the account calls the server through.
    var client: Client { network.client }
    /// What the account keeps on this device.
    var store: WithdrawSubmissionStore { WithdrawSubmissionStore(userID: userID) }
    /// Whether a kept step is marked as one that may have landed.
    var mayLand: Bool {
        guard let attempt = store.attempt else { return false }
        return attempt.send?.mayLand == true || attempt.sells.contains(where: \.mayLand)
    }
    private let userID: UserID

    init(_ run: Run, holding answer: HeldSwapServer.Answer, rewriting rewrite: HeldSwapServer.Rewrite? = nil) async throws {
        self.run = run
        server = try await HeldSwapServer(run.responder, holding: answer, rewriting: rewrite)
        network = Container(network: .scripted(port: server.port))
        userID = try UserID(data: run.responder.withState { $0.account.userId.data })
        // A run that stopped halfway leaves its attempt behind.
        Self.forget(userID)
        container = try await Self.session(run, network: network, userID: userID, owner: run.cluster)
        let session = container.session
        coordinator = session.withdrawal
    }

    private static func session(_ run: Run, network: Container, userID: UserID, owner: AccountCluster) async throws -> SessionContainer {
        let tokens = try (run.seed.tokens ?? []).map { SessionContainer.Holding(mint: try run.token($0.id), quarks: $0.tokenQuarks) }
        let container = try SessionContainer.makeTest(
            holdings: [.init(mint: .usdf, quarks: run.seed.dollarsUsdfQuarks)] + tokens,
            userID: userID,
            container: network,
            owner: owner
        )
        container.ratesController.configureTestRates(balanceCurrency: .usd, rates: [.oneToOne])
        await container.ratesController.awaitPendingRateWrites()
        try await saveProofs(run, in: container)
        container.session.userFlags = .fixture(
            withdrawalFeeAmount: TokenAmount(quarks: run.seed.withdrawalFeeUsdfQuarks, mint: .usdf)
        )
        return container
    }

    /// Gives a session the scenario's signed rate and reserves, which a send needs.
    static func saveProofs(_ run: Run, in container: SessionContainer) async throws {
        let proofs = try run.proofs()
        await container.ratesController.verifiedProtoService.saveRates([proofs.rate])
        await container.ratesController.verifiedProtoService.saveReserveStates(Array(proofs.reserves.values))
    }

    /// What the device keeps and shows of the fee, the Dollars and the token's pool fee.
    struct Stored: Equatable {
        var fee: UInt64?
        var shownFee: UInt64?
        var dollars: UInt64?
        var shownDollars: UInt64?
        var sellFeeBps: Int?
    }

    /// The fee and Dollars ``goStale()`` leaves, in quarks. The server answers neither.
    static let stale: UInt64 = 1

    /// Makes the device's fee and Dollars differ from what the server answers, and the server's pool
    /// fee from what the device keeps.
    func goStale() async throws {
        try run.release()
        let flags = UserFlags.fixture(withdrawalFeeAmount: TokenAmount(quarks: Self.stale, mint: .usdf))
        try container.database.insertUserFlags(flags)
        container.session.userFlags = flags
        try container.database.transaction { try $0.insertBalance(quarks: Self.stale, mint: .usdf, costBasis: 0, date: .now) }
        try #require(try await Run.eventually { try stored().shownDollars == Self.stale })
        #expect(try stored() == Stored(
            fee: Self.stale, shownFee: Self.stale, dollars: Self.stale, shownDollars: Self.stale, sellFeeBps: 100
        ))
    }

    func stored() throws -> Stored {
        let (database, session) = (container.database, container.session)
        return try Stored(
            fee: database.getUserFlags()?.withdrawalFeeAmount.quarks,
            shownFee: session.userFlags?.withdrawalFeeAmount.quarks,
            dollars: database.getBalances().first { $0.mint == .usdf }?.quarks,
            shownDollars: session.balances.first { $0.mint == .usdf }?.quarks,
            sellFeeBps: database.getMintMetadata(mint: run.token("jeffy").address)?.sellFeeBps
        )
    }

    /// An app that logged out while its created send was being funded, then heard the server refuse to
    /// fund it: the attempt is kept, can't land, and nothing noted that it failed.
    static func refusedAfterSignOut(_ answers: ChangedAnswers) async throws -> SignedInApp {
        try ScriptedCallLog.reset(recording: false)
        answers.refuseNextFunding()
        let app = try await SignedInApp(Run("withdraw-dollars"), holding: .fundingTerms, rewriting: answers.rewrite)
        let submitting = try app.submit()
        try #require(try await Run.eventually { app.server.isHolding })
        app.signOut()
        app.server.release()
        await submitting.value
        let kept = try #require(app.store.attempt)
        try #require(!app.mayLand && !kept.isKnownFailure)
        try #require(app.server.creations == 1 && app.server.fundings == 1)
        try #require(app.run.state(of: #require(kept.send?.ids.swap)) == .created)
        return app
    }

    /// What a review of the scenario's amount in `container` approves.
    static func terms(in container: SessionContainer) throws -> WithdrawReviewedTerms {
        let funds = try #require(WithdrawEntryFunds.current(session: container.session, ratesController: container.ratesController))
        return try #require(funds.reviewedTerms(plan: try WithdrawFunds.plan(funds)))
    }

    /// Swipes the scenario's amount, as its review would.
    func submit() throws -> Task<Void, Never> {
        let terms = try Self.terms(in: container)
        let address = run.ledger.destination
        return Task { [coordinator] in await coordinator.submit(terms: terms, address: address) }
    }

    /// Logs out through the authenticator, as the menu, a denied login and an account switch do.
    func signOut() {
        let priorEmail = CoinbaseOrderEmail.unverifiedEmail
        defer { CoinbaseOrderEmail.unverifiedEmail = priorEmail }
        SessionAuthenticator(container: .mock, loggedIn: container).logout()
        coordinator.stop()
    }

    /// The session signed in to after ``signOut()``, if any.
    func arrive(by departure: ScriptedWithdrawTests.Departure) async throws -> Session? {
        switch departure {
        case .logout:
            return nil
        case .switchAccount:
            let key = try #require(KeyPair.generate())
            let other = AccountCluster(authority: DerivedKey(path: .primary(), keyPair: key), mint: .usdf, timeAuthority: .usdcAuthority)
            let session = try await Self.session(run, network: network, userID: UUID(), owner: other).session
            #expect(session.withdrawal.processing == nil, "Another account has no part in it")
            return session
        case .signInAgain:
            let session = try await signIn()
            #expect(session.withdrawal.blocksRepeat, "The account still shows what it kept")
            return session
        }
    }

    /// Another session of the same account.
    func signIn() async throws -> Session {
        try await signInAgain().session
    }

    /// Another session of the same account, with the rates Money and the withdraw screens read.
    func signInAgain() async throws -> SessionContainer {
        try await Self.session(run, network: network, userID: userID, owner: run.cluster)
    }

    /// Stops the server and drops what the account kept in the app's own defaults.
    func close() {
        server.stop()
        Self.forget(userID)
    }

    private static func forget(_ userID: UserID) {
        let store = WithdrawSubmissionStore(userID: userID)
        if let id = store.attempt?.id { store.remove(id: id) }
    }
}

/// Money's Withdraw and the screens it opens, driven through the models they draw.
@MainActor
private enum Money {

    static func kind(_ container: SessionContainer) -> MoneyWithdraw {
        MoneyWithdraw(
            session: container.session,
            ratesController: container.ratesController
        )
    }

    /// Whether the button is enabled and opens the amount screen, as `WalletScreen` decides it.
    static func offersWithdraw(_ container: SessionContainer) -> Bool {
        WithdrawPresentation(container).action == .amount
    }

    /// Opens the withdraw screens, enters `amount`, the scenario's unless given, and `destination`,
    /// and swipes Review.
    static func withdraw(_ container: SessionContainer, amount: String = "10", to destination: PublicKey, client: Client) async throws {
        try #require(WithdrawPresentation(container).open())
        let session = container.session
        let opening = WithdrawV2OpeningModel(
            session: session,
            ratesController: container.ratesController,
            checker: WithdrawAddressVerdict.liveChecker(client: client),
            coordinator: session.withdrawal,
            onExit: {}
        )
        await opening.open()
        let flow = try #require(opening.flow)
        flow.amountModel.enteredAmount = amount
        flow.amountModel.next()
        let address = try #require(flow.addressModel)
        address.paste(destination.base58)
        try #require(try await Run.eventually { address.canProceed })
        address.next()
        try #require(try await Run.eventually { flow.path.last == .review })
        let review = try #require(flow.reviewModel)
        try #require(try await Run.eventually { review.canSwipe })
        // The swipe ends in place, or on 4.2 when the server can't settle it. Callers check which.
        try? await review.commitSwipe(arm: review.swipeArm)
    }
}

/// A same-mint withdrawal from More, driven through its summary.
@MainActor
private struct MoreWithdraw {
    private static let confirm = "Yes, Withdraw"

    let model: WithdrawViewModel

    /// Taps Withdraw and the dialog's own confirmation, and doesn't wait for what that starts.
    func confirm() throws {
        model.completeWithdrawalAction()
        let dialog = try #require(model.dialogItem)
        let confirmation = try #require(dialog.actions.first { $0.title == Self.confirm })
        model.dialogItem = nil
        confirmation.perform(isChecked: false)
        #expect(model.withdrawButtonState == .loading)
    }

    /// Waits for a confirmation to end.
    func settle() async throws {
        try #require(try await Run.eventually { model.withdrawButtonState != .loading })
    }

    /// Whether the last confirmation ended in the screen's own error, ready for another.
    var showsError: Bool {
        model.withdrawButtonState == .normal
            && model.dialogItem?.title == "Something Went Wrong"
            && model.dialogItem?.subtitle == "Please try again later"
    }
}

/// Changes what the scripted server answers, on its way to the app.
final class ChangedAnswers: Sendable {
    typealias Pending = Ocp_Transaction_V1_GetPendingSwapsResponse
    typealias Record = Ocp_Transaction_V1_SwapMetadata

    /// What is wrong with the wallet a listed withdrawal pays.
    enum Fault: CaseIterable, Sendable {
        case missing, short

        /// `record` with that fault.
        @Sendable func applied(to record: Record) -> Record {
            var record = record
            switch self {
            case .missing: record.verifiedMetadata.stablecoin.clientParameters.clearDestinationOwner()
            case .short: record.verifiedMetadata.stablecoin.clientParameters.destinationOwner.value.removeLast()
            }
            return record
        }
    }

    private struct State {
        var changePending: (@Sendable (inout Pending) -> Void)?
        var refusesFunding = false
    }

    private let state = OSAllocatedUnfairLock<State>(uncheckedState: State())

    /// Changes every later list of pending swaps, or none when nil.
    func changePending(_ change: (@Sendable (inout Pending) -> Void)?) {
        state.withLockUnchecked { $0.changePending = change }
    }

    /// Answers the next request to fund a swap with a refusal.
    func refuseNextFunding() {
        state.withLockUnchecked { $0.refusesFunding = true }
    }

    var rewrite: HeldSwapServer.Rewrite {
        { [self] method, answer in
            switch method {
            case "ocp.transaction.v1.Transaction/GetPendingSwaps":
                guard let change = state.withLockUnchecked({ $0.changePending }) else { return answer }
                var pending = try Pending(serializedBytes: answer)
                change(&pending)
                return try pending.serializedBytes()
            case "ocp.transaction.v1.Transaction/SubmitIntent":
                let refuses = state.withLockUnchecked { state in
                    defer { state.refusesFunding = false }
                    return state.refusesFunding
                }
                guard refuses else { return answer }
                return try Ocp_Transaction_V1_SubmitIntentResponse.with { $0.error.code = .denied }.serializedBytes()
            default:
                return answer
            }
        }
    }

    /// A created withdrawal of 5 Dollars to `destination`.
    static func withdrawal(to destination: PublicKey) -> Record {
        record(signedWith: 1) {
            $0.stablecoin.clientParameters = .with {
                $0.id.value = Data(repeating: 1, count: 32)
                $0.fromMint = PublicKey.usdf.solanaAccountID
                $0.toMint = PublicKey.usdc.solanaAccountID
                $0.swapAmount = 4_750_000
                $0.feeAmount = 250_000
                $0.fundingSource = .submitIntent
                $0.fundingID = PublicKey.usdf.base58
                $0.destinationOwner = destination.solanaAccountID
            }
        }
    }

    /// A created buy, which pays no outside wallet.
    static var buy: Record {
        record(signedWith: 2) {
            $0.reserve.clientParameters = .with {
                $0.id.value = Data(repeating: 2, count: 32)
                $0.fromMint = PublicKey.usdf.solanaAccountID
                $0.toMint = PublicKey.usdc.solanaAccountID
                $0.swapAmount = 1_000_000
                $0.fundingSource = .submitIntent
                $0.fundingID = PublicKey.usdf.base58
            }
        }
    }

    private static func record(signedWith byte: UInt8, _ verified: (inout Ocp_Transaction_V1_VerifiedSwapMetadata) -> Void) -> Record {
        .with {
            verified(&$0.verifiedMetadata)
            $0.state = .created
            $0.signature.value = Data(repeating: byte, count: 64)
        }
    }
}
#endif
