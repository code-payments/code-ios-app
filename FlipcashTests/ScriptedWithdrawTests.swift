#if DEBUG
import Foundation
import notify
import os
import Testing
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
    private static let stream = "ocp.currency.v1.Currency/StreamLiveMintData"
    private static let userFlags = "flipcash.account.v1.Account/GetUserFlags"
    private static let getMints = "ocp.currency.v1.Currency/GetMints"
    private static let service = "ocp.transaction.v1.Transaction/"
    private static let release = "scripted.session/Release"
    private static let resume = "scripted.session/Resume"
    nonisolated private static let sending = WithdrawFeature.ids.subtracting(WithdrawFeature.feeIDs).sorted()

    // MARK: - Fixtures -

    @Test("The feature serves the fourteen shared scenarios by exact id")
    func ids() {
        #expect(WithdrawFeature.ids == [
            "withdraw-changed-terms", "withdraw-dollars", "withdraw-flat-fee-changed", "withdraw-flat-fee-unavailable",
            "withdraw-full-balance", "withdraw-mixed", "withdraw-near-minimum", "withdraw-pending",
            "withdraw-pool-fee-changed", "withdraw-restart-failed",
            "withdraw-restart-failed-converted", "withdraw-restart-success", "withdraw-restart-success-converted",
            "withdraw-two-sales",
        ])
    }

    @Test("A fixture scripts one alias call per sale and send, and its markers", arguments: WithdrawFeature.ids.sorted())
    func scripts(_ id: String) throws {
        let run = try Run(id)
        let calls = { (name: String) in run.scenario.rpc[name]?.script?.count ?? 0 }
        let sends = run.seed.send == nil ? 0 : 1
        #expect(calls(ScriptedWithdrawConversation.sale) == run.seed.sales.count)
        #expect(calls(ScriptedWithdrawConversation.saleFunding) == run.seed.sales.count)
        #expect(calls(ScriptedWithdrawConversation.send) == sends)
        #expect(calls(ScriptedWithdrawConversation.sendFunding) == sends)
        #expect(calls(Self.release) == (WithdrawFeature.feeIDs.contains(id) ? 1 : 0))
        #expect(calls(Self.resume) == (WithdrawFeature.restartIDs.contains(id) ? 1 : 0))
        #expect(run.responder.isRegistered(ScriptedWithdrawConversation.swapMethod) == (sends == 1))
        #expect(run.scenario.balanceCurrency == (id == "withdraw-changed-terms" ? .cad : .usd))
    }

    @Test("A money script longer or shorter than the seed's sales and send refuses to load", arguments: [
        ScriptedWithdrawConversation.sale, ScriptedWithdrawConversation.saleFunding,
        ScriptedWithdrawConversation.send, ScriptedWithdrawConversation.sendFunding,
    ], [-1, 1])
    func malformedCounts(_ name: String, change: Int) throws {
        // Two sales and one send, so a sale script can lose a step and stay a valid script.
        let id = "withdraw-two-sales"
        let load = { (json: String) throws -> ScriptedResponder in
            let scenario = try ScriptedFixtures.scenario(json: json, id: id)
            let (_, allowlist) = try ScriptedMode.load(id: id, from: .main)
            return try ScriptedResponder(scenario: scenario, allowlist: allowlist, isRecording: false)
        }
        let json = try ScriptedFixtures.scenarioJSON(id)
        _ = try load(json)

        var root = try #require(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        var rpc = try #require(root["rpc"] as? [String: Any])
        var entry = try #require(rpc[name] as? [String: Any])
        let script = try #require(entry["script"] as? [String])
        let changed = change > 0 ? script + ["ok"] : Array(script.dropLast())
        // A script can't be empty, so a send that loses its one step has no script at all.
        entry["script"] = changed.isEmpty ? nil : changed
        rpc[name] = entry
        root["rpc"] = rpc
        let edited = String(decoding: try JSONSerialization.data(withJSONObject: root), as: UTF8.self)
        let error = #expect(throws: ScriptedScenarioError.self) { try load(edited) }
        guard case .invalid(let reason) = error else {
            Issue.record("\(name) failed with \(String(describing: error))")
            return
        }
        #expect(reason.hasPrefix("\(name) scripts \(changed.count) calls"))
    }

    @Test("Each sale's delivered Dollars is what the shipping curve nets for its token quarks", arguments: sending)
    func deliveredAmounts(_ id: String) throws {
        let seed = try Run(id).seed
        for sale in seed.sales {
            let token = try #require(seed.tokens?.first { $0.id == sale.source })
            let estimate = try #require(DiscreteBondingCurve().sell(
                tokenQuarks: Int(sale.tokenQuarks), feeBps: 100, supplyQuarks: Int(token.supplyQuarks)
            ))
            var micros = estimate.netUSDF.asDecimal() * 1_000_000, floored = Decimal()
            NSDecimalRound(&floored, &micros, 0, .down)
            #expect(floored == Decimal(sale.deliveredUsdfQuarks))
        }
    }

    @Test("A request that names an alias or a marker on the wire stops the run", arguments: WithdrawFeature.ids.sorted())
    func directAliases(_ id: String) throws {
        let run = try Run(id)
        let names = run.scenario.rpc.keys.filter {
            [ScriptedWithdrawConversation.sale, ScriptedWithdrawConversation.saleFunding, ScriptedWithdrawConversation.send,
             ScriptedWithdrawConversation.sendFunding, Self.release, Self.resume].contains($0)
        }
        #expect(!names.isEmpty)
        for name in names {
            guard case .violation = run.responder.respond(method: name, request: []) else {
                Issue.record("\(name) answered a wire request")
                continue
            }
        }
    }

    // MARK: - Money -

    @Test("The shipping client's sales, send and funding pass once, in order, and move the seeded money", arguments: sending)
    func roundTrip(_ id: String) async throws {
        try ScriptedCallLog.reset(recording: false)
        let run = try Run(id)
        if id == "withdraw-changed-terms" { try run.release() }
        try await run.connected { service in
            for sale in run.seed.sales {
                let swap = try await run.sell(sale, through: service)
                #expect(try run.state(of: swap) == .finalized)
            }
            let send = try #require(run.seed.send)
            let swap = try await run.send(through: service)
            let launch = run.seed.event(.launch)?.sendState
            #expect(try run.state(of: swap) == (launch == .finalized ? .finalized : .submitting))

            if id != "withdraw-changed-terms" { try run.release() }
            // Only the pending scenario finalizes in this process. A restart scenario stays
            // submitting, because no restart happened.
            let isRestart = WithdrawFeature.restartIDs.contains(id)
            #expect(try run.state(of: swap) == (isRestart ? .submitting : .finalized))

            let delivered = run.seed.sales.map(\.deliveredUsdfQuarks).reduce(0, +)
            #expect(run.responder.withState { $0.balance } == run.seed.dollarsUsdfQuarks + delivered - send.usdfQuarks)
            for token in run.seed.tokens ?? [] {
                let sold = run.seed.sales.filter { $0.source == token.id }.map(\.tokenQuarks).reduce(0, +)
                let left = run.ledger.tokens.first { $0.id == token.id }
                #expect(left?.held == token.tokenQuarks - sold)
                #expect(left?.supply == token.supplyQuarks - sold)
            }
        }
        let sales = [ScriptedWithdrawConversation.sale, ScriptedWithdrawConversation.saleFunding]
        let sends = [ScriptedWithdrawConversation.send, ScriptedWithdrawConversation.sendFunding]
        let expected = (run.seed.sales.flatMap { _ in sales } + sends).map { $0 + " ok" }
        #expect(try Run.log() == expected)
    }

    @Test("A second send after the first one finished is refused and moves nothing")
    func duplicateSend() async throws {
        try ScriptedCallLog.reset(recording: false)
        let run = try Run("withdraw-dollars")
        try await run.connected { service in
            _ = try await run.send(through: service)
            await #expect(throws: (any Error).self) { try await run.send(through: service) }
        }
        #expect(run.responder.withState { $0.balance } == 15_000_000)
        #expect(try Run.log() == [
            ScriptedWithdrawConversation.send + " ok", ScriptedWithdrawConversation.sendFunding + " ok",
            ScriptedWithdrawConversation.send + " violation",
        ])
    }

    @Test("A sale funded at the rate from before CAD moved is refused, and the new rate is taken")
    func changedTerms() async throws {
        try ScriptedCallLog.reset(recording: false)
        let run = try Run("withdraw-changed-terms")
        let token = try run.token("jeffy")
        let sale = try #require(run.seed.sales.first)
        let old = try run.proofs()
        let swap = try run.initiateSale(quarks: sale.tokenQuarks, token: token)
        try run.commitSwap(swap)
        try run.release()
        let refused = try run.funding(of: swap, quarks: sale.tokenQuarks, token: token, proofs: old)
        #expect(throws: ScriptedPaymentRefusal.self) { try run.admitFunding(refused) }
        let current = try run.funding(of: swap, quarks: sale.tokenQuarks, token: token, proofs: run.proofs())
        #expect(throws: Never.self) { try run.admitFunding(current) }
    }

    enum SwapFault: CaseIterable {
        case amount, fee, destination, version, fromMint, toMint, owner, authority, proof, signature, funding, sameID, sale
    }

    @Test("A correctly framed send with one wrong term is refused", arguments: SwapFault.allCases)
    func swapFaults(_ fault: SwapFault) throws {
        let run = try Run("withdraw-dollars")
        #expect(throws: Never.self) { try run.admitSwap(run.initiateSend()) }

        let other = try #require(KeyPair.generate())
        var request = try run.initiateSend { terms in
            switch fault {
            case .amount: terms.swapAmount += 1
            case .fee: terms.feeAmount -= 1
            case .destination: terms.destinationOwner = other.publicKey.solanaAccountID
            case .version: terms.swapVersion += 1
            case .fromMint: terms.fromMint = PublicKey.usdc.solanaAccountID
            case .toMint: terms.toMint = PublicKey.usdf.solanaAccountID
            case .funding: terms.fundingSource = .unknown
            case .sameID: terms.fundingID = try! PublicKey(terms.id.value).base58
            case .owner, .authority, .proof, .signature, .sale: break
            }
        }
        switch fault {
        case .owner:
            request.initiate.owner = other.publicKey.solanaAccountID
            run.sign(&request)
        case .authority:
            request.initiate.swapAuthority = request.initiate.owner
            run.sign(&request)
        case .proof:
            request.initiate.proofSignature.value[0] ^= 1
            run.sign(&request)
        case .signature:
            request.initiate.signature.value[0] ^= 1
        case .sale:
            let token = try Run("withdraw-mixed").token("jeffy")
            request = try run.initiateSale(quarks: 5_802_277_826_707, token: token)
        default: break
        }
        #expect(throws: ScriptedPaymentRefusal.self) { try run.admitSwap(request) }
        #expect(run.ledger.position == 0)
    }

    enum FundingFault: CaseIterable {
        case early, intent, transferAmount, exchangeAmount, nativeAmount, rate, reserve, destination, owner, source
        case notWithdrawal, indirect, twoActions, signature
    }

    @Test("A signed sale funding with one wrong field is refused", arguments: FundingFault.allCases)
    func fundingFaults(_ fault: FundingFault) throws {
        let run = try Run("withdraw-mixed")
        let token = try run.token("jeffy"), quarks = try #require(run.seed.sales.first).tokenQuarks
        let swap = try run.initiateSale(quarks: quarks, token: token)
        let proofs = try run.proofs()
        var request = try run.funding(of: swap, quarks: quarks, token: token, proofs: proofs)
        if fault == .early {
            #expect(throws: ScriptedPaymentRefusal.self) { try run.admitFunding(request) }
            return
        }
        try run.commitSwap(swap)
        #expect(throws: Never.self) { try run.admitFunding(request) }

        let other = try #require(KeyPair.generate()).publicKey.solanaAccountID
        var actions = request.submitActions
        switch fault {
        case .early: break
        case .intent: actions.id.value = other.value
        case .transferAmount: actions.actions[0].noPrivacyTransfer.amount += 1
        case .exchangeAmount: actions.metadata.sendPublicPayment.clientExchangeData.quarks += 1
        case .nativeAmount: actions.metadata.sendPublicPayment.clientExchangeData.nativeAmount += 0.000_001
        case .rate:
            actions.metadata.sendPublicPayment.clientExchangeData.coreMintFiatExchangeRate.exchangeRate.timestamp.seconds -= 1
        case .reserve:
            actions.metadata.sendPublicPayment.clientExchangeData.launchpadCurrencyReserveState.reserveState.supplyFromBonding -= 1
        case .destination:
            actions.metadata.sendPublicPayment.destination = other
            actions.actions[0].noPrivacyTransfer.destination = other
        case .owner: actions.metadata.sendPublicPayment.destinationOwner = other
        case .source:
            actions.metadata.sendPublicPayment.source = other
            actions.actions[0].noPrivacyTransfer.source = other
        case .notWithdrawal: actions.metadata.sendPublicPayment.isWithdrawal = false
        case .indirect: actions.metadata.sendPublicPayment.isIndirectSend = true
        case .twoActions: actions.actions.append(actions.actions[0])
        case .signature: break
        }
        actions.clearSignature()
        actions.signature = actions.sign(with: run.key)
        if fault == .signature { actions.signature.value[0] ^= 1 }
        request.submitActions = actions
        #expect(throws: ScriptedPaymentRefusal.self) { try run.admitFunding(request) }
        #expect(run.ledger.position == 1)
    }

    @Test("Bad transaction signatures are refused through the server, and nothing is created")
    func badTransactionSignatures() async throws {
        try ScriptedCallLog.reset(recording: false)
        let run = try Run("withdraw-dollars")
        let wire = Wire(), request = try run.initiateSend()
        let (messages, inbox) = AsyncThrowingStream<[UInt8], any Error>.makeStream()
        inbox.yield(try request.serializedBytes())
        inbox.yield(try Ocp_Transaction_V1_StatefulSwapRequest.with {
            $0.submitSignatures.transactionSignatures = [.with { $0.value = Data(repeating: 1, count: 64) },
                                                         .with { $0.value = Data(repeating: 2, count: 64) }]
        }.serializedBytes())
        inbox.finish()
        await #expect {
            try await ScriptedServer.serve(
                method: ScriptedWithdrawConversation.swapMethod, requests: RPCAsyncSequence(wrapping: messages),
                writer: RPCWriter(wrapping: wire), responder: run.responder, cancellation: .init()
            )
        } throws: { ($0 as? RPCError)?.code == .permissionDenied }
        #expect(run.ledger.position == 0)
        #expect(try Run.log() == [ScriptedWithdrawConversation.send + " violation"])
    }

    @Test("A funding whose client cancelled before Success moves nothing")
    func cancelledBeforeSuccess() async throws {
        try ScriptedCallLog.reset(recording: false)
        let run = try Run("withdraw-dollars")
        let swap = try run.initiateSend()
        try run.commitSwap(swap)
        let intent = try run.sendIntent(of: swap)
        let first = try intent.requestToSubmitActions(owner: run.key).serializedBytes() as [UInt8]
        let wire = Wire(), responder = run.responder, cancellation = ServerContext.RPCCancellationHandle()
        let (messages, inbox) = AsyncThrowingStream<[UInt8], any Error>.makeStream()
        inbox.yield(first)
        let call = Task.detached {
            try await ScriptedServer.serve(
                method: "ocp.transaction.v1.Transaction/SubmitIntent", requests: RPCAsyncSequence(wrapping: messages),
                writer: RPCWriter(wrapping: wire), responder: responder, cancellation: cancellation
            )
        }
        var written = wire.messages.makeAsyncIterator()
        let reply = try Ocp_Transaction_V1_SubmitIntentResponse(serializedBytes: #require(await written.next()))
        let served = try #require(reply.serverParameters.serverParameters.first?.nonces.first)
        try intent.apply(parameters: [.init(actionID: 0, parameter: nil, configs: [
            .init(nonce: PublicKey(served.nonce.value), blockhash: Hash(served.blockhash.value)),
        ])])
        cancellation.cancel()
        inbox.yield(try intent.requestToSubmitSignatures().serializedBytes())
        inbox.finish()
        await #expect { try await call.value } throws: { ($0 as? RPCError)?.message.contains("cancelled") == true }
        #expect(run.ledger.position == 1)
        #expect(run.responder.withState { $0.balance } == 25_000_000)
        #expect(try Run.log() == [ScriptedWithdrawConversation.sendFunding + " violation"])
    }

    @Test("request-pay still refuses a withdrawal")
    func requestPayRefusesWithdrawal() throws {
        let withdrawal = try Run("withdraw-dollars")
        let swap = try withdrawal.initiateSend()
        let request = try withdrawal.sendFunding(of: swap)
        let (scenario, allowed) = try ScriptedMode.load(id: "request-pay", from: .main)
        let payment = try ScriptedResponder(scenario: scenario, allowlist: allowed, isRecording: false)
        try Run.login(payment, key: withdrawal.key)
        #expect(!payment.isRegistered(ScriptedWithdrawConversation.swapMethod))
        #expect {
            try payment.withState { _ = try $0.payment.admit(request.serializedBytes()) }
        } throws: { ($0 as? ScriptedPaymentRefusal)?.reason.hasPrefix("rule 2:") == true }
    }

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

    @Test("A noted failure's swipe never replaces its swap while the list can't be read", arguments: ChangedAnswers.Fault.allCases)
    func unreadablePending_replacesNothing(_ fault: ChangedAnswers.Fault) async throws {
        let answers = ChangedAnswers()
        let app = try await SignedInApp.refusedAfterSignOut(answers)
        defer { app.close() }
        let returned = try await app.signInAgain()
        defer { returned.session.withdrawal.stop() }
        await returned.session.withdrawal.reconcile()
        #expect(Money.offersWithdraw(returned))

        answers.changePending { answer in
            answer.swaps = [ChangedAnswers.buy] + answer.swaps.map(fault.applied(to:))
        }
        try await Money.withdraw(returned, to: app.run.ledger.destination, client: app.client)

        #expect(try await Run.eventually { returned.session.withdrawal.state == .stillProcessing })
        #expect(app.server.creations == 1)
        #expect(app.server.fundings == 1, "Only the one the server refused")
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

        // The coordinator would fund the same swap for the same terms, but no screen can ask it to.
        let terms = try SignedInApp.terms(in: returned)
        await returned.session.withdrawal.submit(terms: terms, address: app.run.ledger.destination)
        #expect(try app.run.state(of: swap) == .finalized)
        #expect(app.server.creations == 1)
        #expect(app.server.fundings == fundings + 1)
    }

    @Test("A send known never to be funded opens Money after one read, and the same terms fund that swap")
    func ownCreatedSend_neverFunded_isFundedFromMoney() async throws {
        let app = try await SignedInApp.refusedAfterSignOut(ChangedAnswers())
        defer { app.close() }
        let swap = try #require(app.store.attempt?.send?.ids.swap)

        let returned = try await app.signInAgain()
        defer { returned.session.withdrawal.stop() }
        #expect(!Money.offersWithdraw(returned), "Nothing noted the failure, so it is read first")
        await returned.session.withdrawal.reconcile()
        #expect(Money.offersWithdraw(returned))
        #expect(app.server.fundings == 1, "The read funds nothing")

        try await Money.withdraw(returned, to: app.run.ledger.destination, client: app.client)

        #expect(try await Run.eventually { try app.run.state(of: swap) == .finalized })
        #expect(app.server.creations == 1)
        #expect(app.server.fundings == 2)
    }

    @Test("A refusal the open app heard leaves Money available, there and after a relaunch")
    func ownCreatedSend_refusalHeard_isFundedFromMoney() async throws {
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

        #expect(try await Run.eventually { try app.run.state(of: swap) == .finalized })
        #expect(app.server.creations == 1)
        #expect(app.server.fundings == 2)
    }

    // MARK: - More → Withdraw -

    @Test("A listed withdrawal to the same wallet ends More's confirmation, whatever either amount",
          arguments: ["10", "5", "12.34"])
    func more_samePendingWallet_sendsNothing(_ amount: String) async throws {
        try ScriptedCallLog.reset(recording: false)
        let answers = ChangedAnswers()
        let app = try await SignedInApp(Run(Swapping.send.rawValue), holding: .creation, rewriting: answers.rewrite)
        defer { app.close() }
        app.server.release()
        let elsewhere = ChangedAnswers.withdrawal(to: app.run.ledger.destination)
        answers.changePending { $0 = .with { $0.swaps = [ChangedAnswers.buy, elsewhere] } }
        let more = try await MoreWithdraw.summary(app, amount: amount)

        try more.confirm()
        try await more.settle()

        #expect(more.showsPendingBlock)
        #expect(app.server.pendingReads == 1)
        #expect(app.server.creations == 0)
        #expect(app.server.fundings == 0)
        #expect(app.run.responder.withState { $0.balance } == app.run.seed.dollarsUsdfQuarks)
    }

    @Test("Nothing goes out when a block clears until the user confirms again, and then one send does")
    func more_blockClears_waitsForAnotherConfirmation() async throws {
        try ScriptedCallLog.reset(recording: false)
        let answers = ChangedAnswers()
        let app = try await SignedInApp(Run(Swapping.send.rawValue), holding: .creation, rewriting: answers.rewrite)
        defer { app.close() }
        app.server.release()
        let elsewhere = ChangedAnswers.withdrawal(to: app.run.ledger.destination)
        answers.changePending { $0 = .with { $0.swaps = [elsewhere] } }
        let more = try await MoreWithdraw.summary(app)
        try more.confirm()
        try await more.settle()
        #expect(more.showsPendingBlock)

        answers.changePending(nil)
        let calls = app.server.calls
        try await Task.sleep(for: .milliseconds(500))
        // Asking again isn't confirming.
        more.model.completeWithdrawalAction()
        try await Task.sleep(for: .milliseconds(200))
        #expect(app.server.calls == calls)
        #expect(more.model.withdrawButtonState == .normal)

        try more.confirm()
        try await more.settle()
        #expect(more.model.withdrawButtonState == .success)
        #expect(app.server.pendingReads == 2)
        #expect(app.server.creations == 1)
        #expect(app.server.fundings == 1)
        #expect(app.server.fundingMessages == 2)
        #expect(app.run.responder.withState { $0.balance } == 15_000_000)
    }

    /// Lists that hold no withdrawal to the wallet being paid.
    enum Clear: CaseIterable {
        /// What the server answers an account with none.
        case notFound
        case empty
        /// One to another wallet, and a buy, which pays none.
        case unrelated
    }

    @Test("More sends once when no listed swap pays the same wallet", arguments: Clear.allCases)
    func more_noPendingToWallet_sendsOnce(_ clear: Clear) async throws {
        try ScriptedCallLog.reset(recording: false)
        let answers = ChangedAnswers()
        let app = try await SignedInApp(Run(Swapping.send.rawValue), holding: .creation, rewriting: answers.rewrite)
        defer { app.close() }
        app.server.release()
        let other = try ChangedAnswers.withdrawal(to: #require(KeyPair.generate()).publicKey)
        answers.changePending {
            switch clear {
            case .notFound: $0 = .with { $0.result = .notFound }
            case .empty: $0 = .init()
            case .unrelated: $0 = .with { $0.swaps = [ChangedAnswers.buy, other] }
            }
        }
        let more = try await MoreWithdraw.summary(app)

        try more.confirm()
        try await more.settle()

        #expect(more.model.withdrawButtonState == .success)
        #expect(more.model.dialogItem == nil)
        #expect(app.server.pendingReads == 1)
        #expect(app.server.creations == 1)
        #expect(app.server.fundings == 1)
        #expect(app.server.fundingMessages == 2)
        #expect(app.run.responder.withState { $0.balance } == 15_000_000)
    }

    @Test("More sends nothing while a listed swap can't be read", arguments: ChangedAnswers.Fault.allCases)
    func more_unreadablePending_sendsNothing(_ fault: ChangedAnswers.Fault) async throws {
        try ScriptedCallLog.reset(recording: false)
        let answers = ChangedAnswers()
        let app = try await SignedInApp(Run(Swapping.send.rawValue), holding: .creation, rewriting: answers.rewrite)
        defer { app.close() }
        app.server.release()
        let elsewhere = fault.applied(to: ChangedAnswers.withdrawal(to: app.run.ledger.destination))
        answers.changePending { $0 = .with { $0.swaps = [ChangedAnswers.buy, elsewhere] } }
        let more = try await MoreWithdraw.summary(app)

        try more.confirm()
        try await more.settle()

        #expect(more.showsPendingBlock)
        #expect(app.server.pendingReads == 1)
        #expect(app.server.creations == 0)
        #expect(app.server.fundings == 0)
    }

    @Test("More sends nothing when the list of pending swaps doesn't arrive")
    func more_unavailablePending_sendsNothing() async throws {
        try ScriptedCallLog.reset(recording: false)
        let answers = ChangedAnswers()
        let app = try await SignedInApp(Run(Swapping.send.rawValue), holding: .creation, rewriting: answers.rewrite)
        defer { app.close() }
        app.server.release()
        answers.failPending()
        let more = try await MoreWithdraw.summary(app)

        try more.confirm()
        try await more.settle()

        #expect(more.showsError)
        #expect(app.server.pendingReads >= 1)
        #expect(app.server.creations == 0)
        #expect(app.server.fundings == 0)
    }

    @Test("A swap More created and never funded blocks Money and More, at the same amount and another", arguments: ["10", "5"])
    func more_ownCreatedSwap_blocksMoney(_ amount: String) async throws {
        try ScriptedCallLog.reset(recording: false)
        let answers = ChangedAnswers()
        answers.refuseNextFunding()
        let app = try await SignedInApp(Run(Swapping.send.rawValue), holding: .creation, rewriting: answers.rewrite)
        defer { app.close() }
        app.server.release()
        let first = try await MoreWithdraw.summary(app)
        try first.confirm()
        try await first.settle()
        #expect(first.showsError)
        try #require(app.server.creations == 1 && app.server.fundings == 1)

        #expect(Money.offersWithdraw(app.container), "This device keeps nothing of a send from More")
        try await Money.withdraw(app.container, amount: amount, to: app.run.ledger.destination, client: app.client)
        #expect(try await Run.eventually { app.container.session.withdrawal.state == .failed(.pendingElsewhere) })
        #expect(app.store.attempt == nil)

        let second = try await MoreWithdraw.summary(app, amount: amount)
        try second.confirm()
        try await second.settle()
        #expect(second.showsPendingBlock)

        #expect(app.server.creations == 1, "Only More's first")
        #expect(app.server.fundings == 1, "Only the one the server refused")
        #expect(app.run.responder.withState { $0.balance } == app.run.seed.dollarsUsdfQuarks)
    }

    @Test("A swap Money created and never funded blocks More, which leaves it as it was", arguments: ["10", "5"])
    func money_createdSwap_blocksMore(_ amount: String) async throws {
        let app = try await SignedInApp.refusedAfterSignOut(ChangedAnswers())
        defer { app.close() }
        let kept = try #require(app.store.attempt)
        let swap = try #require(kept.send?.ids.swap)
        let returned = try await app.signInAgain()
        defer { returned.session.withdrawal.stop() }
        let more = try await MoreWithdraw.summary(app, in: returned, amount: amount)

        try more.confirm()
        try await more.settle()

        #expect(more.showsPendingBlock)
        #expect(app.server.creations == 1)
        #expect(app.server.fundings == 1, "Only the one the server refused")
        #expect(try app.run.state(of: swap) == .created)
        #expect(app.store.attempt == kept, "Money's hold on the account stays")
        #expect(!Money.offersWithdraw(returned))
    }

    @Test("A session that ended before the list was asked for reads and sends nothing, then or when confirmed again",
          arguments: Departure.allCases)
    func more_signOutBeforeList_sendsNothing(_ departure: Departure) async throws {
        try ScriptedCallLog.reset(recording: false)
        let app = try await SignedInApp(Run(Swapping.send.rawValue), holding: .creation)
        defer { app.close() }
        app.server.release()
        let more = try await MoreWithdraw.summary(app)

        // Nothing the confirmation started has run yet.
        try more.confirm()
        app.signOut()
        let next = try await app.arrive(by: departure, keeping: false)
        defer { next?.withdrawal.stop() }
        try await more.settle()
        #expect(more.showsError)

        // Signing out forgot the rate too, which alone would end the next one. With a rate, the ended
        // session itself has to.
        try await SignedInApp.saveProofs(app.run, in: app.container)
        try more.confirm()
        try await more.settle()
        #expect(more.showsError)
        #expect(app.server.pendingReads == 0)
        #expect(app.server.creations == 0)
        #expect(app.server.fundings == 0)
    }

    @Test("A list that arrives after its session ended creates nothing", arguments: Departure.allCases)
    func more_signOutDuringList_createsNothing(_ departure: Departure) async throws {
        try ScriptedCallLog.reset(recording: false)
        let app = try await SignedInApp(Run(Swapping.send.rawValue), holding: .pendingSwaps)
        defer { app.close() }
        let more = try await MoreWithdraw.summary(app)
        try more.confirm()
        try #require(try await Run.eventually { app.server.isHolding })

        app.signOut()
        let next = try await app.arrive(by: departure, keeping: false)
        defer { next?.withdrawal.stop() }
        app.server.release()
        try await more.settle()

        #expect(more.showsError)
        #expect(app.server.pendingReads == 1)
        #expect(app.server.creations == 0)
        #expect(app.server.fundings == 0)
    }

    @Test("A swap More was creating when its session ended is never funded, and blocks the account's next session",
          arguments: Departure.allCases)
    func more_signOutDuringCreation_isNotFunded(_ departure: Departure) async throws {
        try ScriptedCallLog.reset(recording: false)
        let app = try await SignedInApp(Run(Swapping.send.rawValue), holding: .creation)
        defer { app.close() }
        let more = try await MoreWithdraw.summary(app)
        try more.confirm()
        try #require(try await Run.eventually { app.server.isHolding })

        app.signOut()
        let next = try await app.arrive(by: departure, keeping: false)
        defer { next?.withdrawal.stop() }
        app.server.release()
        try await more.settle()
        #expect(more.showsError)
        #expect(app.server.creations == 1)
        #expect(app.server.fundings == 0)

        let returned = try await app.signInAgain()
        defer { returned.session.withdrawal.stop() }
        let again = try await MoreWithdraw.summary(app, in: returned)
        try again.confirm()
        try await again.settle()
        #expect(again.showsPendingBlock)
        #expect(app.server.creations == 1)
        #expect(app.server.fundings == 0)
        #expect(app.run.responder.withState { $0.balance } == app.run.seed.dollarsUsdfQuarks)
    }

    @Test("Funding terms that arrive after More's session ended are never signed", arguments: Departure.allCases)
    func more_signOutDuringFunding_signsNothing(_ departure: Departure) async throws {
        try ScriptedCallLog.reset(recording: false)
        let app = try await SignedInApp(Run(Swapping.send.rawValue), holding: .fundingTerms)
        defer { app.close() }
        let more = try await MoreWithdraw.summary(app)
        try more.confirm()
        try #require(try await Run.eventually { app.server.isHolding })

        app.signOut()
        let next = try await app.arrive(by: departure, keeping: false)
        defer { next?.withdrawal.stop() }
        app.server.release()
        try await more.settle()

        #expect(more.showsError)
        #expect(app.server.creations == 1)
        #expect(app.server.fundings == 1)
        #expect(app.server.fundingMessages == 1, "The request alone, without signatures")
        #expect(app.run.responder.withState { $0.balance } == app.run.seed.dollarsUsdfQuarks)
    }

    @Test("More pays the wallet that was confirmed, though the address changes before the send")
    func more_addressChangesAfterConfirmation_paysConfirmed() async throws {
        try ScriptedCallLog.reset(recording: false)
        let app = try await SignedInApp(Run(Swapping.send.rawValue), holding: .creation)
        defer { app.close() }
        app.server.release()
        let more = try await MoreWithdraw.summary(app)

        try more.confirm()
        // Not an address, so it is looked up nowhere.
        more.model.enteredAddress = ""
        try await more.settle()

        #expect(more.model.withdrawButtonState == .success)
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
        model.kind = .sameMint(try #require(app.container.session.balances(for: .oneToOne).first { $0.stored.mint == mint }))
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

    @Test("A swap answered as created while its session is active is funded exactly once", arguments: Swapping.allCases)
    func createdWhileActive_isFundedOnce(_ swapping: Swapping) async throws {
        try ScriptedCallLog.reset(recording: false)
        let app = try await SignedInApp(Run(swapping.rawValue), holding: .creation)
        defer { app.close() }
        let submitting = try app.submit()
        try #require(try await Run.eventually { app.server.isHolding })
        #expect(app.server.fundings == 0)

        app.server.release()
        await submitting.value

        let swaps = app.run.seed.sales.count + 1
        #expect(app.server.creations == swaps)
        #expect(app.server.fundings == swaps)
        #expect(app.server.fundingMessages == swaps * 2)
        #expect(app.run.responder.withState { $0.balance } == 15_000_000 - (swapping == .sale ? 15_000_000 : 0))
        guard case .succeeded = app.coordinator.state else {
            Issue.record("Expected success, got \(app.coordinator.state)")
            return
        }
        app.coordinator.stop()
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

    @Test("A swap left created before its funding is funded by the next swipe, and kept as signed first")
    func createdThenRecovered_keepsTheRecord() async throws {
        try ScriptedCallLog.reset(recording: false)
        let app = try await SignedInApp(Run(Swapping.send.rawValue), holding: .creation)
        defer { app.close() }
        let submitting = try app.submit()
        try #require(try await Run.eventually { app.server.isHolding })
        app.signOut()
        app.server.release()
        await submitting.value
        #expect(app.store.attempt?.waitedFunding == [false])
        #expect(app.server.fundings == 0)

        let returned = try await app.signInAgain()
        await returned.session.withdrawal.submit(terms: try SignedInApp.terms(in: returned), address: app.run.ledger.destination)

        #expect(app.server.creations == 1)
        #expect(app.server.fundings == 1)
        #expect(app.run.responder.withState { $0.balance } == 15_000_000)
        returned.session.withdrawal.stop()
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

    @Test("The client asks again before each funding message, and answers its caller once", arguments: Swapping.allCases,
          [HeldSwapServer.Answer.creation, .fundingTerms])
    func client_mayFund(_ swapping: Swapping, _ answer: HeldSwapServer.Answer) async throws {
        try ScriptedCallLog.reset(recording: false)
        let run = try Run(swapping.rawValue)
        let server = try await HeldSwapServer(run.responder, holding: answer)
        defer { server.stop() }
        let isAllowed = OSAllocatedUnfairLock(initialState: true)
        let mayFund: @Sendable () -> Bool = { isAllowed.withLock { $0 } }

        try await run.withClient(port: server.port) { client in
            let service = TransactionService(client: client)
            let swap = Task {
                switch swapping {
                case .send: try await run.send(through: service, mayFund: mayFund)
                case .sale: try await run.sell(run.seed.sales[0], through: service, mayFund: mayFund)
                }
            }
            try #require(try await Run.eventually { server.isHolding })
            isAllowed.withLock { $0 = false }
            server.release()
            // A second answer would resume the continuation twice, which stops the test.
            let error = await #expect(throws: ErrorSwap.self) { try await swap.value }
            guard case .fundingIntent = error else {
                Issue.record("The created swap was reported as \(String(describing: error))")
                return
            }
            #expect(try WithdrawCallFailure(#require(error)) == .unknown)
        }

        #expect(server.creations == 1)
        #expect(server.fundings == (answer == .creation ? 0 : 1))
        #expect(server.fundingMessages == (answer == .creation ? 0 : 1))
        #expect(run.responder.withState { $0.balance } == run.seed.dollarsUsdfQuarks)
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

    /// A Withdraw v2 read, by the answer it is still waiting for when the session ends.
    enum StoringRead: CaseIterable {
        case fee, accounts, mints, soldAccounts, poolFee

        var answer: HeldSwapServer.Answer {
            switch self {
            case .fee: .userFlags
            case .accounts, .soldAccounts: .accounts
            case .mints, .poolFee: .mints
            }
        }
    }

    @Test("A withdrawal's read answered after its session ended stores nothing and asks for nothing more",
          arguments: StoringRead.allCases, [true, false])
    func readAfterSignOut_storesNothing(_ read: StoringRead, signsOut: Bool) async throws {
        try ScriptedCallLog.reset(recording: false)
        let app = try await SignedInApp(Run("withdraw-pool-fee-changed"), holding: read.answer)
        defer { app.close() }
        try await app.goStale()
        let session = app.container.session
        let transport = SessionWithdrawTransport(session: session, ratesController: app.container.ratesController)
        let jeffy = try app.run.token("jeffy").address
        let reading = Task {
            switch read {
            case .fee, .accounts, .mints: _ = try await transport.refreshedFunds()
            case .soldAccounts: _ = try await transport.trackedFunds(of: [], after: [])
            case .poolFee: _ = try await session.refreshMintMetadata(mint: jeffy)
            }
        }
        try #require(try await Run.eventually { app.server.isHolding })

        if signsOut { app.signOut() }
        let before = try app.stored()
        let calls = app.server.calls
        app.server.release()

        if signsOut {
            await #expect(throws: WithdrawTransportError.signedOut) { try await reading.value }
            #expect(try app.stored() == before)
            #expect(app.server.calls == calls)
        } else {
            try await reading.value
            let after = try app.stored()
            #expect(after.sellFeeBps == 101)
            #expect(after.fee == (read == .poolFee ? SignedInApp.stale : 250_000))
            #expect(after.shownFee == after.fee)
            #expect(after.dollars == (read == .poolFee ? SignedInApp.stale : 4_000_000))
            #expect(after.shownDollars == after.dollars)
        }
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

    // MARK: - Fee fixtures -

    @Test("A fee scenario serves the old fee, logs Release once, then serves the new answer",
          arguments: WithdrawFeature.feeIDs.sorted())
    func feeRelease(_ id: String) async throws {
        try ScriptedCallLog.reset(recording: false)
        let run = try Run(id)
        let read = id == "withdraw-pool-fee-changed" ? Self.getMints : Self.userFlags
        let first = try await run.served(read)
        try run.release()
        try run.release()
        let second = try await run.served(read)
        #expect(try Run.log() == [read + " ok", Self.release + " ok", read + " ok"])

        switch id {
        case "withdraw-pool-fee-changed":
            let mint = try #require(run.ledger.tokens.first).mint.base58
            let before = try Ocp_Currency_V1_GetMintsResponse(serializedBytes: first).metadataByAddress[mint]
            let after = try Ocp_Currency_V1_GetMintsResponse(serializedBytes: second).metadataByAddress[mint]
            #expect(before?.launchpadMetadata.sellFeeBps == 100)
            #expect(after?.launchpadMetadata.sellFeeBps == 101)
        default:
            let before = try Flipcash_Account_V1_GetUserFlagsResponse(serializedBytes: first)
            let after = try Flipcash_Account_V1_GetUserFlagsResponse(serializedBytes: second)
            #expect(before.result == .ok && before.userFlags.withdrawalFeeAmount == 250_000)
            if id == "withdraw-flat-fee-changed" {
                #expect(after.result == .ok && after.userFlags.withdrawalFeeAmount == 500_000)
            } else {
                #expect(after.result == .denied && !after.hasUserFlags)
            }
        }
    }

    @Test("A fee scenario refuses a withdrawal's funding and serves no StatefulSwap",
          arguments: WithdrawFeature.feeIDs.sorted())
    func feeMovesNoMoney(_ id: String) throws {
        let run = try Run(id)
        #expect(!run.responder.isRegistered(ScriptedWithdrawConversation.swapMethod))
        let other = try Run("withdraw-dollars", key: run.key)
        let swap = try other.initiateSend()
        #expect(throws: ScriptedPaymentRefusal.self) { try run.admitSwap(swap) }
        let reply = try run.responder.respond(method: Self.service + "SubmitIntent",
                                              request: other.sendFunding(of: swap).serializedBytes())
        guard case .refused = reply else {
            Issue.record("SubmitIntent answered \(reply)")
            return
        }
    }

    // MARK: - Live data -

    @Test("An open mint stream gets the new CAD rate when the test signals the release")
    func heldRateRelease() async throws {
        try ScriptedCallLog.reset(recording: false)
        let run = try Run("withdraw-changed-terms")
        try await run.connected { client in
            let live = try run.responder.pushes(for: Self.stream)
            var messages = try #require(live).messages.makeAsyncIterator()
            #expect(try Run.rates(await messages.next()) == ["cad": 1.4, "usd": 1])
            #expect(try Run.supplies(await messages.next()) == [500_000_000_000_000])
            notify_post("com.flipcash.scripted.release")
            #expect(try Run.rates(await messages.next()) == ["cad": 1.6, "usd": 1])

            let reopened = try run.responder.pushes(for: Self.stream)
            var later = try #require(reopened).messages.makeAsyncIterator()
            #expect(try Run.rates(await later.next()) == ["cad": 1.6, "usd": 1])
            _ = client
        }
        #expect(try Run.log().isEmpty)
    }

    @Test("The server writes later pushes to a held stream")
    func heldStreamWrites() async throws {
        try ScriptedCallLog.reset(recording: false)
        let run = try Run("withdraw-changed-terms")
        let wire = Wire()
        let (requests, inbox) = AsyncThrowingStream<[UInt8], any Error>.makeStream()
        inbox.yield([])
        let responder = run.responder
        let task = Task.detached {
            try await ScriptedServer.serve(method: "ocp.currency.v1.Currency/StreamLiveMintData",
                                           requests: RPCAsyncSequence(wrapping: requests), writer: RPCWriter(wrapping: wire),
                                           responder: responder, cancellation: .init())
        }
        var written = wire.messages.makeAsyncIterator()
        #expect(try Run.rates(await written.next())["cad"] == 1.4)
        _ = await written.next()
        // The app takes its timeout from the ping, so an unset timestamp or delay is no keepalive.
        let ping = try Ocp_Currency_V1_StreamLiveMintDataResponse(serializedBytes: #require(await written.next())).ping
        #expect(ping.hasTimestamp && ping.hasPingDelay)
        #expect(ping.pingDelay.seconds == ScriptedPushes.pingSeconds)
        try run.release()
        #expect(try Run.rates(await written.next())["cad"] == 1.6)
        task.cancel()
        _ = await task.result
        #expect(run.ledger.streams.isEmpty)
        #expect(try Run.log() == [Self.stream + " held"])
    }

    @Test("A client cancel ends a held stream whose reader is still waiting, and nothing is written after it",
          arguments: ["withdraw-changed-terms", "chat-send-retry"])
    func cancelInHold(_ id: String) async throws {
        try ScriptedCallLog.reset(recording: false)
        let responder = try id == "chat-send-retry" ? ScriptedFixtures.responder() : Run(id).responder
        let streams = { responder.withState { $0.withdraw?.streams.count ?? 0 } }
        let wire = Wire()
        // Never finished: the transport may leave the reader suspended after a cancel.
        let (requests, inbox) = AsyncThrowingStream<[UInt8], any Error>.makeStream()
        inbox.yield([])
        let cancellation = ServerContext.RPCCancellationHandle()
        let ended = OSAllocatedUnfairLock(initialState: false)
        let task = Task.detached {
            defer { ended.withLock { $0 = true } }
            try await ScriptedServer.serve(method: "ocp.currency.v1.Currency/StreamLiveMintData",
                                           requests: RPCAsyncSequence(wrapping: requests), writer: RPCWriter(wrapping: wire),
                                           responder: responder, cancellation: cancellation)
        }
        defer { task.cancel() }
        if id == "chat-send-retry" {
            #expect(try await Run.eventually { try Run.log() == [Self.stream + " held"] })
        } else {
            #expect(try await Run.eventually { wire.count == 3 })
            #expect(streams() == 1)
        }
        let written = wire.count
        #expect(written == (id == "chat-send-retry" ? 0 : 3), "only a withdrawal's stream sends anything")
        #expect(!ended.withLock { $0 })

        cancellation.cancel()
        #expect(try await Run.eventually { ended.withLock { $0 } }, "the hold ignored the client's cancel")
        #expect(streams() == 0)
        try responder.withState { try $0.withdraw?.release() }
        #expect(wire.count == written)
        inbox.finish()
    }

    @Test("Clients that disconnect over loopback leave no stream behind, and the next one gets a change once")
    func repeatedDisconnects() async throws {
        try ScriptedCallLog.reset(recording: false)
        let run = try Run("withdraw-changed-terms")
        let server = try await ScriptedServer.start(responder: run.responder)
        defer { server.stop() }
        let transport = try HTTP2ClientTransport.Posix(target: .ipv4(address: "127.0.0.1", port: server.port),
                                                       transportSecurity: .plaintext)
        try await withGRPCClient(transport: transport) { client in
            // Each stream stays open for writing, as the app's does.
            let open = { () -> (call: Task<Void, any Error>, wire: Wire) in
                let wire = Wire()
                let call = Task {
                    try await client.bidirectionalStreaming(
                        request: StreamingClientRequest(of: [UInt8].self) { writer in
                            try await writer.write([])
                            try await Task.sleep(for: .seconds(3600))
                        },
                        descriptor: MethodDescriptor(fullyQualifiedService: "ocp.currency.v1.Currency",
                                                     method: "StreamLiveMintData"),
                        serializer: RawBytesCodec(), deserializer: RawBytesCodec(), options: .defaults
                    ) { response in
                        for try await message in response.messages { try await wire.write(message) }
                    }
                }
                return (call, wire)
            }
            for cycle in 1...5 {
                let (call, wire) = open()
                #expect(try await Run.eventually { wire.count == 3 }, "stream \(cycle) did not open")
                #expect(run.ledger.streams.count == 1)
                call.cancel()
                #expect(try await Run.eventually { run.ledger.streams.isEmpty }, "stream \(cycle) outlived its client")
            }
            let (call, wire) = open()
            #expect(try await Run.eventually { wire.count == 3 })
            #expect(run.ledger.streams.count == 1)
            try run.release()
            #expect(try await Run.eventually { try wire.all.contains { try Run.rates($0)["cad"] == 1.6 } })
            #expect(try wire.all.filter { try Run.rates($0)["cad"] == 1.6 }.count == 1)
            call.cancel()
            #expect(try await Run.eventually { run.ledger.streams.isEmpty })
        }
        #expect(try Run.log() == Array(repeating: Self.stream + " held", count: 6))
    }

    @Test("The app's streamer keeps one stream past its 15 s timeout and gets the new CAD rate on release",
          .timeLimit(.minutes(1)))
    func streamerOutlivesTimeout() async throws {
        try ScriptedCallLog.reset(recording: false)
        let run = try Run("withdraw-changed-terms")
        let protos = VerifiedProtoService(store: InMemoryVerifiedProtoStore())
        let reads = { (cad: Double) async throws -> Bool in
            for _ in 0..<200 {
                if await protos.getVerifiedRate(for: .cad)?.exchangeRate.exchangeRate == cad { return true }
                try await Task.sleep(for: .milliseconds(10))
            }
            return false
        }
        try await run.withClient { client in
            let streamer = LiveMintDataStreamer(service: CurrencyService(client: client), verifiedProtoService: protos)
            await streamer.start(mints: [.usdf])
            #expect(try await reads(1.4))
            try await Task.sleep(for: .seconds(16))
            #expect(try Run.log() == [Self.stream + " held"], "the streamer timed out and reconnected")
            #expect(run.ledger.streams.count == 1)
            try run.release()
            #expect(try await reads(1.6))
            #expect(try Run.log() == [Self.stream + " held"])
            await streamer.stop()
            #expect(try await Run.eventually { run.ledger.streams.isEmpty })
        }
    }

    @Test("A sale pushes the reserve it leaves behind")
    func reservePush() async throws {
        let run = try Run("withdraw-mixed")
        let live = try run.responder.pushes(for: Self.stream)
        var messages = try #require(live).messages.makeAsyncIterator()
        _ = await messages.next()
        #expect(try Run.supplies(await messages.next()) == [500_000_000_000_000])
        try await run.connected { service in
            _ = try await run.sell(#require(run.seed.sales.first), through: service)
        }
        let afterSale: UInt64 = 500_000_000_000_000 - 5_744_241_888_695
        #expect(try Run.supplies(await messages.next()) == [afterSale])
    }

    // MARK: - Reads -

    @Test("User flags answer only a request the login owner signed as sent")
    func userFlagsAuth() throws {
        let run = try Run("withdraw-dollars")
        let other = try #require(KeyPair.generate())
        let reply = { (request: Flipcash_Account_V1_GetUserFlagsRequest) throws -> ScriptedReply in
            try run.responder.respond(method: Self.userFlags, request: request.serializedBytes())
        }
        let signed = run.userFlagsRequest(signedBy: run.key)
        guard case .response = try reply(signed) else {
            Issue.record("the owner's signed request was refused")
            return
        }

        var unsigned = signed, corrupted = signed, changed = signed, borrowed = signed
        unsigned.clearAuth()
        corrupted.auth.keyPair.signature.value[0] ^= 1
        changed.platform = .google
        borrowed.auth = run.userFlagsRequest(signedBy: other).auth
        borrowed.auth.keyPair.pubKey = run.key.publicKey.proto
        let bad = [("no auth", unsigned), ("a corrupted signature", corrupted), ("a field changed after signing", changed),
                   ("another key", run.userFlagsRequest(signedBy: other)), ("another key's signature", borrowed)]
        for (name, request) in bad {
            guard case .violation = try reply(request) else {
                Issue.record("\(name) was answered")
                continue
            }
        }
    }

    @Test("Each held mint has one locked, cached primary vault, empty ones included", arguments: WithdrawFeature.ids.sorted())
    func accounts(_ id: String) throws {
        let run = try Run(id)
        let answer = try run.accounts()
        #expect(answer.result == .ok)
        try run.expectVaults(answer, dollars: run.seed.dollarsUsdfQuarks,
                             held: Dictionary(uniqueKeysWithValues: run.ledger.tokens.map { ($0.id, $0.seed.tokenQuarks) }))
    }

    @Test("Each served mint's metadata derives the vault GetTokenAccountInfos returns for it", arguments: WithdrawFeature.ids.sorted())
    func mintsDeriveVaults(_ id: String) throws {
        let run = try Run(id)
        let served = try Ocp_Currency_V1_GetMintsResponse(
            serializedBytes: ScriptedFixtures.response(run.responder, Self.getMints, [])
        ).metadataByAddress
        let vaults = try run.accounts().tokenAccountInfos
        #expect(served.count == vaults.count)
        #expect(try served[PublicKey.usdf.base58].map { try PublicKey($0.vmMetadata.authority.value) } == .usdcAuthority)
        for (address, mint) in served {
            let address58 = try PublicKey(mint.address.value)
            #expect(address58.base58 == address)
            let authority = try PublicKey(mint.vmMetadata.authority.value)
            let vault = TimelockDerivedAccounts(owner: run.key.publicKey, mint: address58, timeAuthority: authority).vault.publicKey
            let info = try #require(vaults[vault.base58], "\(address) derives a vault the account read does not return")
            #expect(info.mint == mint.address)
        }
    }

    @Test("Account filters match one mint, one vault or one type, and a miss is not found")
    func accountFilters() throws {
        let run = try Run("withdraw-two-sales")
        let token = try #require(run.ledger.tokens.first)
        let vault = run.vault(token.mint, authority: token.vmAuthority)
        let mints = { (filter: Ocp_Account_V1_GetTokenAccountInfosRequest.OneOf_Filter) throws -> Set<Data> in
            let answer = try run.accounts(filter)
            #expect(answer.result == (answer.tokenAccountInfos.isEmpty ? .notFound : .ok))
            return Set(answer.tokenAccountInfos.values.map(\.mint.value))
        }
        #expect(try mints(.filterByMintAddress(token.mint.solanaAccountID)) == [token.mint.data])
        #expect(try mints(.filterByMintAddress(PublicKey.usdf.solanaAccountID)) == [PublicKey.usdf.data])
        #expect(try mints(.filterByTokenAddress(vault.solanaAccountID)) == [token.mint.data])
        #expect(try mints(.filterByAccountType(.primary)) == Set(run.ledger.tokens.map(\.mint.data) + [PublicKey.usdf.data]))
        #expect(try mints(.filterByMintAddress(PublicKey.usdc.solanaAccountID)).isEmpty)
        #expect(try mints(.filterByTokenAddress(token.mint.solanaAccountID)).isEmpty)
        #expect(try mints(.filterByAccountType(.pool)).isEmpty)
    }

    @Test("The shipping account service reads the vaults with each request it signs")
    func accountService() async throws {
        let run = try Run("withdraw-mixed")
        let tokens = run.ledger.tokens
        try await run.withClient { client in
            let service = AccountInfoService(client: client)
            let primaries = try await withCheckedThrowingContinuation { continuation in
                service.fetchPrimaryAccounts(owner: run.key) { continuation.resume(with: $0.mapError { $0 as any Error }) }
            }
            #expect(primaries.map(\.mint.base58).sorted() == ([.usdf] + tokens.map(\.mint)).map(\.base58).sorted())
            #expect(primaries.allSatisfy {
                $0.owner == run.key.publicKey && $0.authority == run.key.publicKey
                    && $0.balanceSource == .cache && $0.managementState == .locked
            })
            #expect(primaries.first { $0.mint == .usdf }?.address == run.cluster.vaultPublicKey)

            // The signature over a request that also names a requesting owner.
            let primary = try await withCheckedThrowingContinuation { continuation in
                service.fetchAccountInfo(type: .primary, owner: run.key, requestingOwner: run.key) {
                    continuation.resume(with: $0.mapError { $0 as any Error })
                }
            }
            #expect(primaries.map(\.address).contains(primary.address))

            let usdc = try await withCheckedThrowingContinuation { continuation in
                service.fetchAssociatedTokenAccount(owner: run.key, mint: .usdc) {
                    continuation.resume(with: $0.mapError { $0 as any Error })
                }
            }
            #expect(usdc == nil)
        }
    }

    @Test("An account request the login owner did not sign as sent stops the run")
    func accountsAuth() throws {
        let run = try Run("withdraw-two-sales")
        let other = try #require(KeyPair.generate())
        let signed = run.accountsRequest()
        var unsigned = signed, corrupted = signed, changed = signed, borrowed = signed, ownerless = signed
        unsigned.clearSignature()
        corrupted.signature.value[0] ^= 1
        changed.filterByMintAddress = PublicKey.usdf.solanaAccountID
        borrowed.signature = run.accountsRequest(owner: other).signature
        ownerless.clearOwner()

        var requested = Ocp_Account_V1_GetTokenAccountInfosRequest.with {
            $0.owner = run.key.publicKey.solanaAccountID
            $0.requestingOwner = other.publicKey.solanaAccountID
        }
        let signatures = (requested.sign(with: run.key) as Ocp_Common_V1_Signature, requested.sign(with: other) as Ocp_Common_V1_Signature)
        (requested.signature, requested.requestingOwnerSignature) = signatures
        var halfSigned = Ocp_Account_V1_GetTokenAccountInfosRequest.with {
            $0.owner = run.key.publicKey.solanaAccountID
            $0.requestingOwner = run.key.publicKey.solanaAccountID
        }
        halfSigned.signature = halfSigned.sign(with: run.key)
        // The owner signed over a request that carries a requesting-owner signature but no requesting owner.
        var orphaned = Ocp_Account_V1_GetTokenAccountInfosRequest.with {
            $0.owner = run.key.publicKey.solanaAccountID
            $0.requestingOwnerSignature = .with { $0.value = Data(repeating: 7, count: 64) }
        }
        orphaned.signature = orphaned.sign(with: run.key)
        let short = Ocp_Common_V1_SolanaAccountId.with { $0.value = Data(repeating: 1, count: 31) }

        let bad = [
            ("no signature", unsigned), ("a corrupted signature", corrupted), ("a filter added after signing", changed),
            ("another owner", run.accountsRequest(owner: other)), ("another key's signature", borrowed), ("no owner", ownerless),
            ("another requesting owner", requested), ("an unsigned requesting owner", halfSigned),
            ("a requesting-owner signature without a requesting owner", orphaned),
            ("a short mint filter", run.accountsRequest(.filterByMintAddress(short))),
            ("a short vault filter", run.accountsRequest(.filterByTokenAddress(short))),
        ]
        for (name, request) in bad {
            guard case .violation = try run.responder.respond(method: Run.accountInfos, request: request.serializedBytes()) else {
                Issue.record("\(name) was answered")
                continue
            }
        }
        guard case .violation = run.responder.respond(method: Run.accountInfos, request: [0xFF]) else {
            Issue.record("undecodable bytes were answered")
            return
        }
    }

    @Test("A read after a sale's GetSwap says finalized shows its credit once", arguments: ["withdraw-mixed", "withdraw-two-sales"])
    func settledCredit(_ id: String) async throws {
        try ScriptedCallLog.reset(recording: false)
        let run = try Run(id)
        var dollars = run.seed.dollarsUsdfQuarks
        var held = Dictionary(uniqueKeysWithValues: run.ledger.tokens.map { ($0.id, $0.seed.tokenQuarks) })
        try await run.connected { service in
            for sale in run.seed.sales {
                try run.expectVaults(run.accounts(), dollars: dollars, held: held)
                let swap = try await run.sell(sale, through: service)
                #expect(try run.state(of: swap) == .finalized)
                dollars += sale.deliveredUsdfQuarks
                held[sale.source, default: 0] -= sale.tokenQuarks
                // Repeating either read must not credit the sale again.
                for _ in 0..<2 {
                    try run.expectVaults(run.accounts(), dollars: dollars, held: held)
                    #expect(try run.state(of: swap) == .finalized)
                }
            }
        }
        let sale = [ScriptedWithdrawConversation.sale + " ok", ScriptedWithdrawConversation.saleFunding + " ok"]
        #expect(try Run.log() == run.seed.sales.flatMap { _ in sale })
    }

    @Test("A sale that is created but not funded credits nothing")
    func unfundedSale() throws {
        let run = try Run("withdraw-two-sales")
        let sale = try #require(run.seed.sales.first)
        let before = try run.accounts()
        try run.commitSwap(run.initiateSale(quarks: sale.tokenQuarks, token: run.token(sale.source)))
        #expect(try run.accounts() == before)
    }

    @Test("The scripted destination is valid, and a check of any other address stops the run")
    func destination() throws {
        let run = try Run("withdraw-dollars")
        let method = Self.service + "CanWithdrawToAccount"
        let request = { (account: PublicKey) throws -> [UInt8] in
            try Ocp_Transaction_V1_CanWithdrawToAccountRequest.with {
                $0.account = account.solanaAccountID
                $0.mint = PublicKey.usdc.solanaAccountID
            }.serializedBytes()
        }
        let bytes = try ScriptedFixtures.response(run.responder, method, request(run.ledger.destination))
        let answer = try Ocp_Transaction_V1_CanWithdrawToAccountResponse(serializedBytes: bytes)
        #expect(answer.isValidPaymentDestination && answer.accountType == .ownerAccount && !answer.requiresInitialization)
        guard case .violation = try run.responder.respond(method: method, request: request(run.key.publicKey)) else {
            Issue.record("another destination was answered")
            return
        }
    }

    @Test("A created swap is pending until funded, and only its owner can read swaps")
    func pendingSwaps() throws {
        let run = try Run("withdraw-dollars")
        let method = Self.service + "GetPendingSwaps"
        let query = { (key: KeyPair) throws -> [UInt8] in
            var request = Ocp_Transaction_V1_GetPendingSwapsRequest.with { $0.owner = key.publicKey.solanaAccountID }
            request.signature = request.sign(with: key)
            return try request.serializedBytes()
        }
        let read = {
            try Ocp_Transaction_V1_GetPendingSwapsResponse(
                serializedBytes: ScriptedFixtures.response(run.responder, method, query(run.key)))
        }
        #expect(try read().result == .notFound)
        let swap = try run.initiateSend()
        try run.commitSwap(swap)
        #expect(try read().swaps.map(\.state) == [.created])
        #expect(try read().swaps.first.flatMap(SwapMetadata.init)?.swapId.publicKey.data == swap.initiate.stablecoin.id.value)
        try run.commitFunding(run.sendFunding(of: swap))
        #expect(try read().result == .notFound)

        let other = try #require(KeyPair.generate())
        guard case .violation = try run.responder.respond(method: method, request: query(other)) else {
            Issue.record("another owner read the swaps")
            return
        }
    }
}

// MARK: - Run -

/// One scripted withdrawal session, logged in with a key made for the test.
@MainActor
private final class Run {
    typealias SwapRequest = Ocp_Transaction_V1_StatefulSwapRequest
    typealias IntentRequest = Ocp_Transaction_V1_SubmitIntentRequest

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

    static func log() throws -> [String] {
        try String(contentsOf: ScriptedCallLog.fileURL, encoding: .utf8).split(separator: "\n").map(String.init)
    }

    /// The request `AccountService` sends for the scenario's user.
    func userFlagsRequest(signedBy key: KeyPair) -> Flipcash_Account_V1_GetUserFlagsRequest {
        .with {
            $0.userID.value = responder.withState { $0.account.userId.data }
            $0.platform = .apple
            $0.auth = key.authFor(message: $0)
        }
    }

    /// Whether `condition` holds within two seconds.
    static func eventually(_ condition: () throws -> Bool) async throws -> Bool {
        for _ in 0..<200 {
            if try condition() { return true }
            try await Task.sleep(for: .milliseconds(10))
        }
        return try condition()
    }

    /// One read through the server, as the app would make it.
    func served(_ method: String) async throws -> [UInt8] {
        let request: [UInt8] = method.hasSuffix("GetUserFlags")
            ? try userFlagsRequest(signedBy: key).serializedBytes()
            : []
        let wire = Wire()
        let (messages, inbox) = AsyncThrowingStream<[UInt8], any Error>.makeStream()
        inbox.yield(request)
        inbox.finish()
        try await ScriptedServer.serve(method: method, requests: RPCAsyncSequence(wrapping: messages),
                                       writer: RPCWriter(wrapping: wire), responder: responder, cancellation: .init())
        var written = wire.messages.makeAsyncIterator()
        return try #require(await written.next())
    }

    // MARK: Accounts

    static let accountInfos = "ocp.account.v1.Account/GetTokenAccountInfos"

    /// The request `AccountInfoService` signs, for the session's own key unless another is given.
    func accountsRequest(_ filter: Ocp_Account_V1_GetTokenAccountInfosRequest.OneOf_Filter? = nil,
                         owner: KeyPair? = nil) -> Ocp_Account_V1_GetTokenAccountInfosRequest {
        let owner = owner ?? key
        return .with {
            $0.owner = owner.publicKey.solanaAccountID
            $0.filter = filter
            $0.signature = $0.sign(with: owner)
        }
    }

    func accounts(_ filter: Ocp_Account_V1_GetTokenAccountInfosRequest.OneOf_Filter? = nil) throws
        -> Ocp_Account_V1_GetTokenAccountInfosResponse {
        try .init(serializedBytes: ScriptedFixtures.response(responder, Self.accountInfos, accountsRequest(filter).serializedBytes()))
    }

    /// The vault the app derives for one of the session's mints.
    func vault(_ mint: PublicKey, authority: PublicKey) -> PublicKey {
        AccountCluster(authority: DerivedKey(path: .primary(), keyPair: key), mint: mint, timeAuthority: authority).vaultPublicKey
    }

    /// Expects exactly one managed vault per mint, at the address the app derives, with these balances.
    func expectVaults(_ answer: Ocp_Account_V1_GetTokenAccountInfosResponse, dollars: UInt64, held: [String: UInt64]) throws {
        let infos = answer.tokenAccountInfos
        #expect(infos.count == ledger.tokens.count + 1)
        var expected = [(PublicKey.usdf, cluster.vaultPublicKey, dollars)]
        for token in ledger.tokens {
            expected.append((token.mint, vault(token.mint, authority: token.vmAuthority), try #require(held[token.id])))
        }
        let owner = key.publicKey.solanaAccountID
        for (mint, vault, quarks) in expected {
            #expect(infos.values.filter { $0.mint.value == mint.data }.count == 1)
            let info = try #require(infos[vault.base58])
            #expect(info.address == vault.solanaAccountID && info.mint == mint.solanaAccountID)
            #expect(info.owner == owner && info.authority == owner)
            #expect(info.accountType == .primary && info.balanceSource == .cache)
            #expect(info.managementState == .locked && info.blockchainState == .exists)
            #expect(info.balance == quarks)
        }
    }

    // MARK: Shipping client

    /// Runs `body` with the app's transaction client connected to this session over loopback.
    func connected(_ body: (TransactionService) async throws -> Void) async throws {
        try await withClient { try await body(TransactionService(client: $0)) }
    }

    /// Runs `body` with the app's gRPC client connected to this session over loopback.
    func withClient(_ body: (GRPCClient<AppTransport>) async throws -> Void) async throws {
        let server = try await ScriptedServer.start(responder: responder)
        defer { server.stop() }
        try await withClient(port: server.port, body)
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

    static func rates(_ bytes: [UInt8]?) throws -> [String: Double] {
        let message = try Ocp_Currency_V1_StreamLiveMintDataResponse(serializedBytes: #require(bytes))
        return Dictionary(uniqueKeysWithValues: message.data.coreMintFiatExchangeRates.exchangeRates.map {
            ($0.exchangeRate.currencyCode, $0.exchangeRate.exchangeRate)
        })
    }

    static func supplies(_ bytes: [UInt8]?) throws -> [UInt64] {
        try Ocp_Currency_V1_StreamLiveMintDataResponse(serializedBytes: #require(bytes))
            .data.launchpadCurrencyReserveStates.reserveStates.map(\.reserveState.supplyFromBonding)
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

    // MARK: Hand-built requests

    func initiateSale(quarks: UInt64, token: MintMetadata) throws -> SwapRequest {
        let terms = try Ocp_Transaction_V1_StatefulSwapRequest.Initiate.ReserveSwapClientParameters.with {
            $0.id = SwapId.generate().codeSwapID
            $0.fromMint = token.address.solanaAccountID
            $0.toMint = PublicKey.usdf.solanaAccountID
            $0.swapAmount = quarks
            $0.fundingSource = .submitIntent
            $0.fundingID = try #require(KeyPair.generate()).publicKey.base58
        }
        return try initiate(.reserve(terms), proof: .with { $0.reserve.clientParameters = terms })
    }

    func initiateSend(
        _ change: (inout Ocp_Transaction_V1_StatefulSwapRequest.Initiate.CoinbaseStableSwapperClientParameters) -> Void = { _ in }
    ) throws -> SwapRequest {
        let send = try #require(seed.send)
        let terms = try Ocp_Transaction_V1_StatefulSwapRequest.Initiate.CoinbaseStableSwapperClientParameters.with {
            $0.id = SwapId.generate().codeSwapID
            $0.fromMint = PublicKey.usdf.solanaAccountID
            $0.toMint = PublicKey.usdc.solanaAccountID
            $0.swapAmount = send.usdfQuarks - send.feeUsdfQuarks
            $0.feeAmount = send.feeUsdfQuarks
            $0.destinationOwner = ledger.destination.solanaAccountID
            $0.swapVersion = CoinbaseStableSwapperProgram.SwapV2.version
            $0.fundingSource = .submitIntent
            $0.fundingID = try #require(KeyPair.generate()).publicKey.base58
            change(&$0)
        }
        return try initiate(.stablecoin(terms), proof: .with { $0.stablecoin.clientParameters = terms })
    }

    private func initiate(_ kind: Ocp_Transaction_V1_StatefulSwapRequest.Initiate.OneOf_Kind,
                          proof: Ocp_Transaction_V1_VerifiedSwapMetadata) throws -> SwapRequest {
        let authority = try #require(KeyPair.generate())
        var request = SwapRequest.with {
            $0.initiate.kind = kind
            $0.initiate.owner = key.publicKey.solanaAccountID
            $0.initiate.swapAuthority = authority.publicKey.solanaAccountID
            $0.initiate.proofSignature = proof.sign(with: key)
        }
        sign(&request)
        return request
    }

    func sign(_ request: inout SwapRequest) {
        request.initiate.clearSignature()
        request.initiate.signature = request.initiate.sign(with: key)
    }

    func funding(of swap: SwapRequest, quarks: UInt64, token: MintMetadata, proofs: Proofs) throws -> IntentRequest {
        let state = VerifiedState(rateProto: proofs.rate, reserveProto: proofs.reserves[token.address.data])
        let terms = swap.initiate.reserve
        return try IntentFundSwap(
            intentID: PublicKey(base58: terms.fundingID), swapId: #require(SwapId(terms.id)),
            sourceCluster: cluster.use(mint: token.address, timeAuthority: #require(token.vmMetadata).authority),
            amount: saleAmount(quarks: quarks, token: token, state: state), verifiedState: state, fromMint: token, toMint: .usdf
        ).requestToSubmitActions(owner: key)
    }

    func sendFunding(of swap: SwapRequest) throws -> IntentRequest {
        try sendIntent(of: swap).requestToSubmitActions(owner: key)
    }

    func sendIntent(of swap: SwapRequest) throws -> IntentFundSwap {
        let proofs = try proofs(), terms = swap.initiate.stablecoin
        return try IntentFundSwap(
            intentID: PublicKey(base58: terms.fundingID), swapId: #require(SwapId(terms.id)), sourceCluster: cluster,
            amount: try sendAmount(rate: proofs.rate), verifiedState: VerifiedState(rateProto: proofs.rate),
            fromMint: .usdf, toMint: .usdc
        )
    }

    @discardableResult
    func admitSwap(_ request: SwapRequest) throws -> ScriptedSwapAdmission {
        try responder.withState { try ledger.admitSwap(request.serializedBytes(), owner: $0.payment.owner) }
    }

    @discardableResult
    func admitFunding(_ request: IntentRequest) throws -> ScriptedFundingAdmission {
        try responder.withState { try ledger.admitFunding(request.serializedBytes(), owner: $0.payment.owner) }
    }

    func commitSwap(_ request: SwapRequest) throws {
        let admission = try admitSwap(request)
        try responder.withState { _ in try ledger.commit(admission) }
    }

    func commitFunding(_ request: IntentRequest) throws {
        let admission = try admitFunding(request)
        try responder.withState { try ledger.commit(admission, state: $0) }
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
        // The app pauses sales, so only a withdrawal that needs none runs through its own coordinator.
        coordinator = run.seed.sales.isEmpty ? session.withdrawal : SessionWithdrawTransport.coordinator(
            session: session,
            ratesController: container.ratesController,
            calls: ScriptedWithdrawCalls(session: session, isAllowed: true)
        )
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

    /// The session signed in to after ``signOut()``, if any. `keeping` is whether the account kept a
    /// withdrawal its next session shows.
    func arrive(by departure: ScriptedWithdrawTests.Departure, keeping: Bool = true) async throws -> Session? {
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
            #expect(session.withdrawal.blocksRepeat == keeping, "The account still shows what it kept")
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
            ratesController: container.ratesController,
            conversions: container.session.withdrawCalls.withdrawConversions
        )
    }

    /// Whether the button is enabled and opens the amount screen, as `WalletScreen` decides it.
    static func offersWithdraw(_ container: SessionContainer) -> Bool {
        kind(container) == .amount && !container.session.withdrawal.blocksRepeat
    }

    /// Opens the withdraw screens, enters `amount`, the scenario's unless given, and `destination`,
    /// and swipes Review.
    static func withdraw(_ container: SessionContainer, amount: String = "10", to destination: PublicKey, client: Client) async throws {
        try #require(offersWithdraw(container))
        let session = container.session
        let opening = WithdrawV2OpeningModel(
            session: session,
            ratesController: container.ratesController,
            checker: WithdrawAddressVerdict.liveChecker(client: client),
            calls: session.withdrawCalls,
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

/// Dollars → More → Withdraw, driven through the model its screens draw.
@MainActor
private struct MoreWithdraw {
    private static let confirm = "Yes, Withdraw"

    let model: WithdrawViewModel

    /// The summary for `amount` Dollars, the scenario's unless given, to the wallet the scenario pays.
    static func summary(_ app: SignedInApp, in container: SessionContainer? = nil, amount: String = "10") async throws -> MoreWithdraw {
        let container = container ?? app.container
        let model = WithdrawViewModel(container: app.network, sessionContainer: container)
        let dollars = try #require(container.session.balances(for: .oneToOne).first { $0.stored.mint == .usdf })
        model.setKind(for: dollars)
        model.enteredAmount = amount
        model.enteredAddress = app.run.ledger.destination.base58
        try #require(try await Run.eventually { model.canCompleteWithdrawal })
        return MoreWithdraw(model: model)
    }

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

    /// Whether the last confirmation ended in the pending-transaction dialog, ready for another.
    var showsPendingBlock: Bool {
        model.withdrawButtonState == .normal
            && model.dialogItem?.title == "Another Transaction Is Pending"
            && model.dialogItem?.subtitle == "A pending transaction has to finish before you can make this withdrawal. Try again later."
            && model.dialogItem?.actions.map(\.title) == ["OK"]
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
        var failsPending = false
        var refusesFunding = false
    }

    private let state = OSAllocatedUnfairLock<State>(uncheckedState: State())

    /// Changes every later list of pending swaps, or none when nil.
    func changePending(_ change: (@Sendable (inout Pending) -> Void)?) {
        state.withLockUnchecked { $0.changePending = change }
    }

    /// Ends every later request for the list of pending swaps without one.
    func failPending() {
        state.withLockUnchecked { $0.failsPending = true }
    }

    /// Answers the next request to fund a swap with a refusal.
    func refuseNextFunding() {
        state.withLockUnchecked { $0.refusesFunding = true }
    }

    var rewrite: HeldSwapServer.Rewrite {
        { [self] method, answer in
            switch method {
            case "ocp.transaction.v1.Transaction/GetPendingSwaps":
                if state.withLockUnchecked({ $0.failsPending }) { throw RPCError(code: .unavailable, message: "no list") }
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

/// Stands in for the transport: yields and keeps each message the server writes.
private final class Wire: RPCWriterProtocol, Sendable {
    typealias Element = [UInt8]
    let messages: AsyncStream<[UInt8]>
    private let sink: AsyncStream<[UInt8]>.Continuation
    private let kept = OSAllocatedUnfairLock<[[UInt8]]>(initialState: [])

    init() { (messages, sink) = AsyncStream.makeStream() }

    /// Every message written so far.
    var all: [[UInt8]] { kept.withLock { $0 } }
    var count: Int { all.count }

    func write(_ element: [UInt8]) async throws {
        kept.withLock { $0.append(element) }
        sink.yield(element)
    }

    func write(contentsOf elements: some Sequence<[UInt8]>) async throws {
        for element in elements { try await write(element) }
    }
}
#endif
