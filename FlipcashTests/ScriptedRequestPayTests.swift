#if DEBUG
import Foundation
import Testing
import FlipcashAPI
@testable import FlipcashCore
@testable import Flipcash

@MainActor
@Suite("Scripted request payment")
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

    @Test("The shipping encoder pays once, even after another id and rate are served")
    func roundTrip() throws {
        let terms = try #require(responder.withState { $0.payment.terms })
        let second = try Self.issue(responder, request: terms.requestID)
        #expect(second != intent.id.data)
        #expect(responder.withState { $0.payment.issued == [intent.id.data, second] })
        #expect(responder.respond(method: Self.stream, request: []) == .hold)
        _ = try responder.firstMessage(for: Self.stream)
        #expect(intent.verifiedState.exchangeRate == 1 && !intent.verifiedState.isStale)
        let (admission, nonce, blockhash, signed) = try signedTransfer()
        try ScriptedPaymentLedger.verify(signed.serializedBytes(), admission: admission, nonce: nonce, blockhash: blockhash)
        try responder.withState { try $0.payment.commit(admission, state: $0) }
        #expect(throws: ScriptedPaymentRefusal.self) { try admit(intent.requestToSubmitActions(owner: owner)) }
        #expect(throws: ScriptedPaymentRefusal.self) {
            try responder.withState { try $0.payment.commit(admission, state: $0) }
        }
        let wallet = try ScriptedFixtures.response(responder, "ocp.account.v1.Account/GetTokenAccountInfos", [])
        let balances = try Ocp_Account_V1_GetTokenAccountInfosResponse(serializedBytes: wallet)
        #expect(balances.tokenAccountInfos[PublicKey.usdf.base58]?.balance == 15_000_000)
        let detail = try ScriptedFixtures.response(responder, service + "GetPaymentRequest", [])
        let read = try Flipcash_Paymentrequest_V1_GetPaymentRequestResponse(serializedBytes: detail)
        #expect(read.paymentRequest.version == 2)
        #expect(read.paymentRequest.payerSummary.paidCount == 1)
        #expect(read.paymentRequest.payerSummary.nativeAmountPaid == 10)
        #expect(read.callerPayer.paid.intent.value == intent.id.data)
        #expect(read.callerPayer.userID.value == responder.scenario.account.userId.data)
        let query = try Flipcash_Paymentrequest_V1_GetPayersRequest.with { $0.section = .paid }.serializedBytes() as [UInt8]
        let list = try ScriptedFixtures.response(responder, service + "GetPayers", query)
        let page = try Flipcash_Paymentrequest_V1_GetPayersResponse(serializedBytes: list)
        #expect(page.version == read.paymentRequest.version)
        #expect(page.payers == [read.callerPayer])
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
}
#endif
