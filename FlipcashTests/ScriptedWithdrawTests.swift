#if DEBUG
import Foundation
import notify
import os
import Testing
import FlipcashAPI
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

    @Test("The feature serves the twelve shared scenarios by exact id")
    func ids() {
        #expect(WithdrawFeature.ids == [
            "withdraw-changed-terms", "withdraw-dollars", "withdraw-flat-fee-changed", "withdraw-flat-fee-unavailable",
            "withdraw-mixed", "withdraw-pending", "withdraw-pool-fee-changed", "withdraw-restart-failed",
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
        #expect(try Run.supplies(await messages.next()) == [500_000_000_000_000 - 5_802_277_826_707])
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
        let client = try GRPCTransport.makeClient(for: .init(host: "127.0.0.1", port: server.port, isPlaintext: true))
        let connection = Task { try await client.runConnections() }
        defer {
            client.beginGracefulShutdown()
            connection.cancel()
        }
        try await body(client)
    }

    func sell(_ sale: ScriptedWithdrawSeed.Sale, through service: TransactionService) async throws -> SwapId {
        let token = try token(sale.source), proofs = try proofs()
        let state = VerifiedState(rateProto: proofs.rate, reserveProto: proofs.reserves[token.address.data])
        let amount = try saleAmount(quarks: sale.tokenQuarks, token: token, state: state)
        return try await withCheckedThrowingContinuation { continuation in
            service.sell(amount: amount, verifiedState: state, in: token, owner: cluster) {
                continuation.resume(with: $0.mapError { $0 as any Error })
            }
        }
    }

    func send(through service: TransactionService) async throws -> SwapId {
        let send = try #require(seed.send), proofs = try proofs()
        return try await withCheckedThrowingContinuation { continuation in
            service.withdrawAsUSDC(
                amount: sendAmount(rate: proofs.rate), verifiedState: VerifiedState(rateProto: proofs.rate),
                destinationOwner: ledger.destination, fee: TokenAmount(quarks: send.feeUsdfQuarks, mint: .usdf),
                sourceCluster: cluster
            ) {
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
    private func saleAmount(quarks: UInt64, token: MintMetadata, state: VerifiedState) throws -> ExchangedFiat {
        let onChain = TokenAmount(quarks: quarks, mint: token.address)
        let gross = ExchangedFiat.compute(onChainAmount: onChain, rate: state.rate, supplyQuarks: state.supplyFromBonding).nativeAmount
        var micros = gross.value * 1_000_000, rounded = Decimal()
        NSDecimalRound(&rounded, &micros, 0, .plain)
        return ExchangedFiat(onChainAmount: onChain, nativeAmount: FiatAmount(value: rounded / 1_000_000, currency: gross.currency),
                             currencyRate: state.rate)
    }

    /// The amount `WithdrawAuthorization.signedSend` signs.
    private func sendAmount(rate: Ocp_Currency_V1_VerifiedCoreMintFiatExchangeRate) -> ExchangedFiat {
        let rate = VerifiedState(rateProto: rate).rate
        return ExchangedFiat(nativeAmount: FiatAmount(value: Decimal(string: seed.amount)!, currency: rate.currency), rate: rate)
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
            amount: sendAmount(rate: proofs.rate), verifiedState: VerifiedState(rateProto: proofs.rate),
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
