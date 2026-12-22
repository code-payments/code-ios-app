#if DEBUG
import Foundation
import notify
import Testing
import FlipcashAPI
import GRPCCore
import GRPCNIOTransportHTTP2
@testable import FlipcashCore
@testable import Flipcash

@MainActor
@Suite("Scripted request payment", .serialized)
struct ScriptedRequestPayTests {
    private typealias Request = Ocp_Transaction_V1_SubmitIntentRequest
    private let service = "flipcash.paymentrequest.v1.PaymentRequest/"
    private static let stream = "ocp.currency.v1.Currency/StreamLiveMintData"
    private let responder: ScriptedResponder
    private let owner: KeyPair
    private let intent: IntentTransfer

    init() throws {
        let (scenario, allowed) = try ScriptedMode.load(id: "request-pay", from: .main)
        let server = try ScriptedResponder(scenario: scenario, allowlist: allowed, isRecording: false)
        guard let key = KeyPair.generate() else { throw ScriptedScenarioError.invalid("no test signer") }
        let login = try Flipcash_Account_V1_LoginRequest.with {
            $0.auth.keyPair.pubKey.value = key.publicKey.data
        }.serializedBytes() as [UInt8]
        _ = try ScriptedFixtures.response(server, "flipcash.account.v1.Account/Login", login)
        let terms = try #require(server.withState { $0.payment.terms })
        let id = try Self.issue(server, request: terms.requestID)
        let bytes = try #require(try server.firstMessage(for: Self.stream))
        let batch = try Ocp_Currency_V1_StreamLiveMintDataResponse(serializedBytes: bytes)
        let rate = try #require(batch.data.coreMintFiatExchangeRates.exchangeRates.first)
        let source = AccountCluster(authority: DerivedKey(path: .primary(), keyPair: key),
                                    mint: .usdf, timeAuthority: terms.vmAuthority)
        let destination = TimelockDerivedAccounts(owner: terms.creatorOwner, mint: .usdf, timeAuthority: terms.vmAuthority)
        let chat = ChatPaymentMetadata.requestedPayment(chatID: .init(data: terms.chatID),
                                                        paymentRequestID: .init(data: terms.requestID))
        intent = try IntentTransfer(
            rendezvous: PublicKey(id), sourceCluster: source, destination: destination.vault.publicKey,
            destinationOwner: terms.creatorOwner, exchangedFiat: ExchangedFiat(nativeAmount: .usd(10), rate: .oneToOne),
            verifiedState: VerifiedState(rateProto: rate), appMetadata: chat.serializedAppMetadata()
        )
        responder = server
        owner = key
    }

    private static func issue(_ server: ScriptedResponder, request: Data) throws -> Data {
        let query = try Flipcash_Paymentrequest_V1_GetPaymentIntentIdRequest.with {
            $0.paymentRequestID.value = request
        }.serializedBytes() as [UInt8]
        let response = try ScriptedFixtures.response(server, "flipcash.paymentrequest.v1.PaymentRequest/GetPaymentIntentId", query)
        return try Flipcash_Paymentrequest_V1_GetPaymentIntentIdResponse(serializedBytes: response).paymentIntentID.value
    }

    private func admit(_ request: Request) throws -> ScriptedPaymentAdmission {
        try responder.withState { try $0.payment.admit(request.serializedBytes()) }
    }

    private func expectRefusal(rule: Int, _ operation: () throws -> Void) throws {
        do {
            try operation()
            Issue.record("Expected rule \(rule) to refuse the payment")
        } catch let refusal as ScriptedPaymentRefusal {
            #expect(refusal.reason.hasPrefix("rule \(rule):"))
        }
        #expect(responder.withState { $0.payment.paid == nil && $0.balance == 25_000_000 })
    }

    enum InvalidAction: CaseIterable {
        case otherIntent, withdrawal, indirect, unissued, owner, signature, twoActions, actionID, authority
        case source, destination, recipient, mint, actionAmount, exchangeAmount, currencyMint, nativeAmount, unservedRate
        case chat, request
    }

    @Test("A signed but invalid submission is refused by the relevant rule", arguments: InvalidAction.allCases)
    func invalidActions(_ fault: InvalidAction) throws {
        var request = intent.requestToSubmitActions(owner: owner)
        var actions = request.submitActions
        let other = try #require(PublicKey.generate()).data
        let rule: Int
        switch fault {
        case .otherIntent:
            actions.metadata.openAccounts = .init()
            rule = 1
        case .withdrawal, .indirect:
            actions.metadata.sendPublicPayment.isWithdrawal = fault == .withdrawal
            actions.metadata.sendPublicPayment.isIndirectSend = fault == .indirect
            rule = 2
        case .unissued:
            actions.id.value = other
            rule = 3
        case .owner, .signature:
            if fault == .owner { actions.owner.value = other }
            rule = 4
        case .twoActions:
            actions.actions.append(actions.actions[0])
            rule = 5
        case .actionID:
            actions.actions[0].id = 1
            rule = 5
        case .authority:
            actions.actions[0].noPrivacyTransfer.authority.value = other
            rule = 5
        case .source:
            actions.actions[0].noPrivacyTransfer.source.value = other
            rule = 6
        case .destination:
            actions.metadata.sendPublicPayment.destination.value = other
            rule = 6
        case .recipient:
            actions.metadata.sendPublicPayment.destinationOwner.value = other
            rule = 6
        case .mint:
            actions.metadata.sendPublicPayment.mint.value = other
            rule = 7
        case .actionAmount:
            actions.actions[0].noPrivacyTransfer.amount += 1
            rule = 7
        case .exchangeAmount:
            actions.metadata.sendPublicPayment.clientExchangeData.quarks += 1
            rule = 7
        case .currencyMint:
            actions.metadata.sendPublicPayment.clientExchangeData.mint.value = other
            rule = 8
        case .nativeAmount:
            actions.metadata.sendPublicPayment.clientExchangeData.nativeAmount = 11
            rule = 8
        case .unservedRate:
            actions.metadata.sendPublicPayment.clientExchangeData.coreMintFiatExchangeRate.signature.value[0] ^= 1
            rule = 8
        case .chat, .request:
            var app = try Flipcash_Intent_V1_AppMetadata(serializedBytes: actions.metadata.appMetadata.value)
            if fault == .chat {
                app.chat.chatID.value = other.prefix(16)
            } else {
                app.chat.requestedPayment.paymentRequestID.value = other.prefix(16)
            }
            actions.metadata.appMetadata.value = try app.serializedData()
            rule = 9
        }
        // Keep rule 4 valid for every other mutation, including those checked after it.
        actions.clearSignature()
        actions.signature = actions.sign(with: owner)
        if fault == .signature { actions.signature.value[0] ^= 1 }
        request.submitActions = actions
        try expectRefusal(rule: rule) { _ = try admit(request) }
    }

    private func signedTransfer() throws -> (ScriptedPaymentAdmission, PublicKey, Hash, Request) {
        let admission = try admit(intent.requestToSubmitActions(owner: owner))
        let nonce = try #require(PublicKey.generate())
        let blockhash = try #require(Hash.generate())
        try intent.apply(parameters: [.init(actionID: 0, parameter: nil, configs: [.init(nonce: nonce, blockhash: blockhash)])])
        return try (admission, nonce, blockhash, intent.requestToSubmitSignatures())
    }

    enum InvalidSignature: CaseIterable { case missing, extra, short, changed, wrongNonce, wrongBlockhash }

    @Test("Rule 10 binds one full signature to the server parameters", arguments: InvalidSignature.allCases)
    func invalidSignatures(_ fault: InvalidSignature) throws {
        let (admission, nonce, blockhash, signed) = try signedTransfer()
        var request = signed
        switch fault {
        case .missing: request.submitSignatures.signatures = []
        case .extra: request.submitSignatures.signatures += signed.submitSignatures.signatures
        case .short: request.submitSignatures.signatures[0].value.removeLast()
        case .changed: request.submitSignatures.signatures[0].value[0] ^= 1
        case .wrongNonce, .wrongBlockhash: break
        }
        try expectRefusal(rule: 10) {
            try ScriptedPaymentLedger.verify(request.serializedBytes(), admission: admission,
                                             nonce: fault == .wrongNonce ? blockhash : nonce,
                                             blockhash: fault == .wrongBlockhash ? nonce : blockhash)
        }
    }

    @Test("The shipping encoder pays once through the server, even after another id and rate are served")
    func roundTrip() async throws {
        let terms = try #require(responder.withState { $0.payment.terms })
        let second = try Self.issue(responder, request: terms.requestID)
        #expect(second != intent.id.data)
        #expect(responder.withState { $0.payment.issued == [intent.id.data, second] })
        #expect(responder.respond(method: Self.stream, request: []) == .hold)
        _ = try responder.firstMessage(for: Self.stream)
        #expect(intent.verifiedState.exchangeRate == 1 && !intent.verifiedState.isStale)
        try ScriptedCallLog.reset(recording: false)
        responder.withState { $0.payment.release = { true } }
        let call = try start(bytes(intent.requestToSubmitActions(owner: owner)))
        try await pay(call)
        try await call.task.value
        #expect(call.wire.messages.count == 2)
        let response = try Ocp_Transaction_V1_SubmitIntentResponse(serializedBytes: #require(call.wire.messages.last))
        switch response.response {
        case .success(let success):
            #expect(success.code == .ok)
        case .serverParameters, .error, nil:
            Issue.record("Expected a successful SubmitIntent response")
        }
        #expect(try intentLines() == [ScriptedPaymentConversation.method + " ok"])
        #expect(throws: ScriptedPaymentRefusal.self) { try admit(intent.requestToSubmitActions(owner: owner)) }
        let wallet = try ScriptedFixtures.response(responder, "ocp.account.v1.Account/GetTokenAccountInfos", [])
        let balances = try Ocp_Account_V1_GetTokenAccountInfosResponse(serializedBytes: wallet)
        #expect(balances.tokenAccountInfos[PublicKey.usdf.base58]?.balance == 15_000_000)
        let read = try detail()
        #expect(read.paymentRequest.version == 2)
        #expect(read.paymentRequest.payerSummary == .with {
            $0.payerCount = 1
            $0.paidCount = 1
            $0.nativeAmountPaid = 10
        })
        #expect(read.callerPayer.paid.intent.value == intent.id.data)
        #expect(read.callerPayer.userID.value == responder.scenario.account.userId.data)
        let page = try payers(.paid)
        #expect(page.version == read.paymentRequest.version)
        #expect(page.payers == [read.callerPayer])
        #expect(try payers(.unpaid).payers.isEmpty)
        #expect(try listing(.open).isEmpty && listing(.resolved).isEmpty)
    }

    @Test("Before payment the caller is no payer, nothing is due, and the collection is in no listing")
    func contractBeforePayment() throws {
        let read = try detail()
        #expect(!read.hasCallerPayer)
        #expect(read.paymentRequest.payerSummary == .init())
        #expect(try payers(.unpaid).payers.isEmpty && payers(.paid).payers.isEmpty)
        #expect(try listing(.open).isEmpty && listing(.resolved).isEmpty)
    }

    @Test("A client cancel during the Paying hold ends the hold, and a later release pays nothing")
    func cancelInHold() async throws {
        try ScriptedCallLog.reset(recording: false)
        let (entered, arrive) = AsyncStream<Void>.makeStream()
        let (gate, open) = AsyncStream<Void>.makeStream()
        responder.withState { $0.payment.release = {
            arrive.yield()
            for await _ in gate { return true }
            return false
        } }
        let call = try start(bytes(intent.requestToSubmitActions(owner: owner)))
        try await pay(call)
        var arrivals = entered.makeAsyncIterator()
        _ = await arrivals.next()
        call.cancellation.cancel()
        var waited = 0
        while !call.ended.isSet && waited < 200 {
            try await Task.sleep(for: .milliseconds(10))
            waited += 1
        }
        #expect(call.ended.isSet, "the hold ignored the client's cancel")
        open.yield()
        open.finish()
        try await expectRefused(call)
    }

    @Test("A client that cancels over the loopback transport during the Paying hold pays nothing")
    func loopbackCancelInHold() async throws {
        try ScriptedCallLog.reset(recording: false)
        let (entered, arrive) = AsyncStream<Void>.makeStream()
        let (gate, open) = AsyncStream<Void>.makeStream()
        defer { open.finish() }
        responder.withState { $0.payment.release = {
            arrive.yield()
            for await _ in gate { return true }
            return false
        } }
        let server = try await ScriptedServer.start(responder: responder)
        let (replies, reply) = AsyncStream<[UInt8]>.makeStream()
        let (outbox, send) = AsyncStream<[UInt8]>.makeStream()
        send.yield(try bytes(intent.requestToSubmitActions(owner: owner)))
        let transport = try HTTP2ClientTransport.Posix(target: .ipv4(address: "127.0.0.1", port: server.port),
                                                       transportSecurity: .plaintext)
        try await withGRPCClient(transport: transport) { client in
            let call = Task {
                try await client.bidirectionalStreaming(
                    request: StreamingClientRequest(of: [UInt8].self) { writer in
                        for await message in outbox { try await writer.write(message) }
                    },
                    descriptor: MethodDescriptor(fullyQualifiedService: "ocp.transaction.v1.Transaction", method: "SubmitIntent"),
                    serializer: RawBytesCodec(), deserializer: RawBytesCodec(), options: .defaults
                ) { response in
                    for try await message in response.messages { reply.yield(message) }
                }
            }
            var parameters = replies.makeAsyncIterator()
            send.yield(try sign(#require(await parameters.next())))
            var arrivals = entered.makeAsyncIterator()
            _ = await arrivals.next()
            call.cancel()
            var waited = 0
            while try intentLines().isEmpty && waited < 200 {
                try await Task.sleep(for: .milliseconds(10))
                waited += 1
            }
            #expect(try intentLines() == [ScriptedPaymentConversation.method + " violation"])
            #expect(isUnpaid)
        }
    }

    @Test("A cancel that lands as the hold releases is caught before the paid transition")
    func cancelAtCommit() async throws {
        try ScriptedCallLog.reset(recording: false)
        let cancellation = ServerContext.RPCCancellationHandle()
        responder.withState { $0.payment.release = {
            cancellation.cancel()
            return true
        } }
        let call = try start(bytes(intent.requestToSubmitActions(owner: owner)), cancellation: cancellation)
        try await pay(call)
        try await expectRefused(call)
    }

    @Test("A Success the transport does not take pays nothing, and the payment can be retried")
    func failedDelivery() async throws {
        try ScriptedCallLog.reset(recording: false)
        responder.withState { $0.payment.release = { true } }
        let call = try start(bytes(intent.requestToSubmitActions(owner: owner)), failing: 2)
        try await pay(call)
        await #expect(throws: (any Error).self) { try await call.task.value }
        #expect(try intentLines() == [ScriptedPaymentConversation.method + " violation"])
        #expect(isUnpaid)
        let retry = try start(bytes(intent.requestToSubmitActions(owner: owner)))
        try await pay(retry)
        try await retry.task.value
        #expect(responder.withState { $0.payment.paid == intent.id.data && $0.balance == 15_000_000 })
    }

    @Test("Bad signatures through the server are refused before the hold")
    func refusedSignatures() async throws {
        try ScriptedCallLog.reset(recording: false)
        responder.withState { $0.payment.release = { true } }
        let call = try start(bytes(intent.requestToSubmitActions(owner: owner)))
        try await pay(call, corrupt: true)
        try await expectRefused(call)
    }

    @Test("A SubmitIntent first message that does not decode is refused, not a stop")
    func malformedFirstMessage() async throws {
        try ScriptedCallLog.reset(recording: false)
        let call = start([0x0A, 0x05])
        call.inbox.finish()
        try await expectRefused(call, method: Self.submitIntent)
    }

    @Test("An unclaimed SubmitIntent is refused, open accounts still succeeds, and unlisted calls still stop")
    func unclaimedFirstMessage() async throws {
        try ScriptedCallLog.reset(recording: false)
        let signatures = start(try bytes(Request.with { $0.submitSignatures = .init() }))
        signatures.inbox.finish()
        try await expectRefused(signatures, method: Self.submitIntent)
        let accounts = start(try bytes(Request.with { $0.submitActions.metadata.openAccounts = .init() }))
        accounts.inbox.finish()
        try await accounts.task.value
        #expect(try intentLines() == [Self.submitIntent + " violation", Self.submitIntent + " ok"])
        guard case .violation = responder.respond(method: "test.Unlisted/Call", request: []) else {
            Issue.record("an unlisted method no longer stops the app")
            return
        }
    }

    // MARK: - Dispatch through ScriptedServer.serve

    private static let submitIntent = "ocp.transaction.v1.Transaction/SubmitIntent"

    private var isUnpaid: Bool { responder.withState { $0.payment.paid == nil && $0.balance == 25_000_000 } }

    private func bytes(_ request: Request) throws -> [UInt8] { try request.serializedBytes() }

    /// Stands in for the transport: records each write and can drop one.
    private final class Wire: RPCWriterProtocol, @unchecked Sendable {
        typealias Element = [UInt8]
        let first: AsyncStream<[UInt8]>
        private let sink: AsyncStream<[UInt8]>.Continuation
        private let failing: Int?
        private let lock = NSLock()
        private var written: [[UInt8]] = []
        private var attempts = 0
        var messages: [[UInt8]] { lock.withLock { written } }

        init(failing: Int?) {
            (first, sink) = AsyncStream.makeStream()
            self.failing = failing
        }

        func write(_ element: [UInt8]) async throws {
            let attempt = lock.withLock { attempts += 1; return attempts }
            if attempt == failing { throw RPCError(code: .unavailable, message: "write dropped") }
            lock.withLock { written.append(element) }
            sink.yield(element)
        }

        func close() { sink.finish() }

        func write(contentsOf elements: some Sequence<[UInt8]>) async throws {
            for element in elements { try await write(element) }
        }
    }

    private final class Latch: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isSet: Bool { lock.withLock { value } }
        func set() { lock.withLock { value = true } }
    }

    private struct Call {
        let wire: Wire
        let inbox: AsyncThrowingStream<[UInt8], any Error>.Continuation
        let task: Task<Void, any Error>
        let cancellation: ServerContext.RPCCancellationHandle
        let ended: Latch
    }

    private func start(_ first: [UInt8], failing: Int? = nil,
                       cancellation: ServerContext.RPCCancellationHandle = .init()) -> Call {
        let wire = Wire(failing: failing)
        let ended = Latch()
        let (messages, inbox) = AsyncThrowingStream<[UInt8], any Error>.makeStream()
        inbox.yield(first)
        let responder = responder
        let task = Task.detached {
            defer {
                ended.set()
                wire.close()
            }
            try await ScriptedServer.serve(method: Self.submitIntent, requests: RPCAsyncSequence(wrapping: messages),
                                           writer: RPCWriter(wrapping: wire), responder: responder,
                                           cancellation: cancellation)
        }
        return Call(wire: wire, inbox: inbox, task: task, cancellation: cancellation, ended: ended)
    }

    /// Signs against the server parameters the call wrote and sends the signatures.
    private func pay(_ call: Call, corrupt: Bool = false) async throws {
        var written = call.wire.first.makeAsyncIterator()
        let parameters = try #require(await written.next())
        call.inbox.yield(try sign(parameters, corrupt: corrupt))
        call.inbox.finish()
    }

    /// The app's `SubmitSignatures` message for the server parameters in `parameters`.
    private func sign(_ parameters: [UInt8], corrupt: Bool = false) throws -> [UInt8] {
        let response = try Ocp_Transaction_V1_SubmitIntentResponse(serializedBytes: parameters)
        let config = try #require(response.serverParameters.serverParameters.first?.nonces.first)
        try intent.apply(parameters: [.init(actionID: 0, parameter: nil, configs: [
            .init(nonce: PublicKey(config.nonce.value), blockhash: Hash(config.blockhash.value)),
        ])])
        var signatures = try intent.requestToSubmitSignatures()
        if corrupt { signatures.submitSignatures.signatures[0].value[0] ^= 1 }
        return try bytes(signatures)
    }

    /// The call answers PERMISSION_DENIED, logs one violation and no ok, and nothing is paid.
    private func expectRefused(_ call: Call, method: String = ScriptedPaymentConversation.method) async throws {
        await #expect { try await call.task.value } throws: { ($0 as? RPCError)?.code == .permissionDenied }
        #expect(try intentLines() == [method + " violation"])
        #expect(isUnpaid)
    }

    /// The call log's `SubmitIntent` and `SubmitIntentPayment` lines, in order.
    private func intentLines() throws -> [String] {
        try String(contentsOf: ScriptedCallLog.fileURL, encoding: .utf8)
            .split(separator: "\n").map(String.init)
            .filter { $0.hasPrefix(Self.submitIntent) }
    }

    private var terms: ScriptedPaymentTerms { responder.withState { $0.payment.terms! } }

    private func detail() throws -> Flipcash_Paymentrequest_V1_GetPaymentRequestResponse {
        let query = try read(service + "GetPaymentRequest", chat: terms.chatID, request: terms.requestID)
        return try .init(serializedBytes: ScriptedFixtures.response(responder, service + "GetPaymentRequest", query))
    }

    private func payers(_ section: Flipcash_Paymentrequest_V1_GetPayersRequest.Section) throws
        -> Flipcash_Paymentrequest_V1_GetPayersResponse {
        let query = try Flipcash_Paymentrequest_V1_GetPayersRequest.with {
            $0.paymentRequestID.value = terms.requestID
            $0.section = section
        }.serializedBytes() as [UInt8]
        return try .init(serializedBytes: ScriptedFixtures.response(responder, service + "GetPayers", query))
    }

    private func listing(_ section: Flipcash_Paymentrequest_V1_GetChatPaymentRequestsRequest.Section) throws
        -> [Flipcash_Paymentrequest_V1_PaymentRequestMetadata] {
        let query = try Flipcash_Paymentrequest_V1_GetChatPaymentRequestsRequest.with {
            $0.chatID.value = terms.chatID
            $0.section = section
        }.serializedBytes() as [UInt8]
        let page = try ScriptedFixtures.response(responder, service + "GetChatPaymentRequests", query)
        return try Flipcash_Paymentrequest_V1_GetChatPaymentRequestsResponse(serializedBytes: page).paymentRequests
    }

    @Test("A missed or cancelled Darwin wait never authorizes success")
    func holdFailsClosed() async throws {
        let hold = try ScriptedPayingHold(name: "com.flipcash.scripted.\(UUID())")
        #expect(await hold.wait(timeout: .zero) == false)
        let pending = try ScriptedPayingHold(name: "com.flipcash.scripted.\(UUID())")
        let task = Task { await pending.wait() }
        task.cancel()
        #expect(await task.value == false)
    }

    @Test("A cancelled wait leaves the hold able to release the next payment")
    func holdSurvivesCancel() async throws {
        let name = "com.flipcash.scripted.\(UUID())"
        let hold = try ScriptedPayingHold(name: name)
        let cancelled = Task { await hold.wait() }
        try await Task.sleep(for: .milliseconds(50))
        cancelled.cancel()
        #expect(await cancelled.value == false)
        notify_post(name)
        #expect(await hold.wait(timeout: .seconds(5)))
    }

    @Test("A second concurrent wait is refused and does not take the first payment's release")
    func holdRefusesConcurrentWait() async throws {
        let name = "com.flipcash.scripted.\(UUID())"
        let hold = try ScriptedPayingHold(name: name)
        let first = Task { await hold.wait(timeout: .seconds(5)) }
        try await Task.sleep(for: .milliseconds(50))
        #expect(await hold.wait(timeout: .seconds(1)) == false)
        notify_post(name)
        #expect(await first.value)
    }

    @Test("A later login keeps the first valid owner, so the first owner's payment still admits")
    func loginKeepsFirstOwner() throws {
        for key in [try #require(KeyPair.generate()).publicKey.data, Data()] {
            let login = try Flipcash_Account_V1_LoginRequest.with { $0.auth.keyPair.pubKey.value = key }.serializedBytes() as [UInt8]
            _ = try ScriptedFixtures.response(responder, "flipcash.account.v1.Account/Login", login)
            #expect(responder.withState { $0.payment.owner } == owner.publicKey)
        }
        _ = try admit(intent.requestToSubmitActions(owner: owner))
    }

    @Test("A read for another chat or request stops the app, and the scripted ids still read", arguments: [
        "flipcash.chat.v1.Chat/GetChat", "flipcash.chat.v1.Chat/GetRoster", "flipcash.chat.v1.Chat/GetPinnedMessages",
        "flipcash.messaging.v1.Messaging/GetMessages", "flipcash.messaging.v1.Messaging/GetReactionSummaries",
        "flipcash.messaging.v1.Messaging/AdvancePointer", "flipcash.messaging.v1.Messaging/GetDelta",
        "flipcash.paymentrequest.v1.PaymentRequest/GetChatPaymentRequests",
        "flipcash.paymentrequest.v1.PaymentRequest/GetPaymentRequest", "flipcash.paymentrequest.v1.PaymentRequest/GetPayers",
    ])
    func misaddressedRead(_ method: String) throws {
        _ = try ScriptedFixtures.response(responder, method, read(method, chat: terms.chatID, request: terms.requestID))
        let other = Data(repeating: 7, count: 32)
        let byRequest = method.hasSuffix("GetPaymentRequest") || method.hasSuffix("GetPayers")
        let misaddressed = try read(method, chat: byRequest ? terms.chatID : other, request: byRequest ? other : terms.requestID)
        if case .violation = responder.respond(method: method, request: misaddressed) {} else { Issue.record("\(method) answered another id") }
    }

    /// The read the app sends for `method`, addressed to `chat` or `request`.
    private func read(_ method: String, chat: Data, request: Data) throws -> [UInt8] {
        let chatID = Flipcash_Common_V1_ChatId.with { $0.value = chat }
        let requestID = Flipcash_Paymentrequest_V1_PaymentRequestId.with { $0.value = request }
        return switch method.split(separator: "/").last {
        case "GetChat": try Flipcash_Chat_V1_GetChatRequest.with { $0.chatID = chatID }.serializedBytes()
        case "GetRoster": try Flipcash_Chat_V1_GetRosterRequest.with { $0.chatID = chatID }.serializedBytes()
        case "GetPinnedMessages": try Flipcash_Chat_V1_GetPinnedMessagesRequest.with { $0.chatID = chatID }.serializedBytes()
        case "GetMessages": try Flipcash_Messaging_V1_GetMessagesRequest.with { $0.chatID = chatID }.serializedBytes()
        case "GetReactionSummaries":
            try Flipcash_Messaging_V1_GetReactionSummariesRequest.with { $0.chatID = chatID }.serializedBytes()
        case "AdvancePointer": try Flipcash_Messaging_V1_AdvancePointerRequest.with { $0.chatID = chatID }.serializedBytes()
        case "GetDelta": try Flipcash_Messaging_V1_GetDeltaRequest.with { $0.chatID = chatID }.serializedBytes()
        case "GetChatPaymentRequests":
            try Flipcash_Paymentrequest_V1_GetChatPaymentRequestsRequest.with { $0.chatID = chatID }.serializedBytes()
        case "GetPaymentRequest":
            try Flipcash_Paymentrequest_V1_GetPaymentRequestRequest.with { $0.paymentRequestID = requestID }.serializedBytes()
        default: try Flipcash_Paymentrequest_V1_GetPayersRequest.with { $0.paymentRequestID = requestID }.serializedBytes()
        }
    }
}
#endif
