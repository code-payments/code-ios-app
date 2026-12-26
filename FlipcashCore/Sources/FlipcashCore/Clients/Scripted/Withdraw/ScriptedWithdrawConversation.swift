#if DEBUG
import Foundation
import FlipcashAPI
import GRPCCore

/// Serves the two money streams of a withdrawal: a real `StatefulSwap` and the `SubmitIntent` that
/// funds it. The app sends both under their production names; the call log records each under the
/// alias the scenario scripts, so a sale and the send are told apart.
enum ScriptedWithdrawConversation {
    static let sale = "ocp.transaction.v1.Transaction/StatefulSwapSale"
    static let send = "ocp.transaction.v1.Transaction/StatefulSwapSend"
    static let saleFunding = "ocp.transaction.v1.Transaction/SubmitIntentSaleFunding"
    static let sendFunding = "ocp.transaction.v1.Transaction/SubmitIntentSendFunding"
    static let swapMethod = "ocp.transaction.v1.Transaction/StatefulSwap"
    private static let intentMethod = "ocp.transaction.v1.Transaction/SubmitIntent"

    /// The name to log this call under, or nil when it isn't a withdrawal's money call.
    static func alias(method: String, first: [UInt8], responder: ScriptedResponder) -> String? {
        switch method {
        case swapMethod where responder.isRegistered(swapMethod):
            let request = try? Ocp_Transaction_V1_StatefulSwapRequest(serializedBytes: first)
            let alias: String? = switch request?.initiate.kind {
            case .reserve?: sale
            case .stablecoin?: send
            case nil: nil
            }
            return alias.flatMap { responder.isRegistered($0) ? $0 : nil } ?? swapMethod
        case intentMethod where responder.isRegistered(saleFunding) || responder.isRegistered(sendFunding):
            guard let request = try? Ocp_Transaction_V1_SubmitIntentRequest(serializedBytes: first),
                  case .submitActions(let submit) = request.request,
                  case .sendPublicPayment(let payment) = submit.metadata.type else { return nil }
            let alias = payment.mint.value == PublicKey.usdf.data ? sendFunding : saleFunding
            return responder.isRegistered(alias) ? alias : intentMethod
        default:
            return nil
        }
    }

    /// Runs one stream. A failed rule or an early cancel logs a violation and answers
    /// PERMISSION_DENIED. Like a real server, the state changes before Success is written, because
    /// the app's next call can arrive as soon as it reads Success; a Success the transport doesn't
    /// take adds a violation line, which fails the run.
    static func serve(
        alias: String,
        method: String,
        first: [UInt8],
        iterator: inout RPCAsyncSequence<[UInt8], any Error>.AsyncIterator,
        writer: RPCWriter<[UInt8]>,
        responder: ScriptedResponder,
        cancellation: ServerContext.RPCCancellationHandle
    ) async throws {
        do {
            if method == swapMethod {
                try await swap(alias: alias, first: first, iterator: &iterator, writer: writer,
                               responder: responder, cancellation: cancellation)
            } else {
                try await fund(alias: alias, first: first, iterator: &iterator, writer: writer,
                               responder: responder, cancellation: cancellation)
            }
        } catch let refusal as ScriptedPaymentRefusal {
            ScriptedCallLog.append(method: alias, outcome: "violation")
            throw RPCError(code: .permissionDenied, message: "scripted refusal: \(refusal.reason)")
        } catch {
            ScriptedCallLog.append(method: alias, outcome: "violation")
            throw error
        }
    }

    private static func swap(
        alias: String, first: [UInt8], iterator: inout RPCAsyncSequence<[UInt8], any Error>.AsyncIterator,
        writer: RPCWriter<[UInt8]>, responder: ScriptedResponder, cancellation: ServerContext.RPCCancellationHandle
    ) async throws {
        let admission = try responder.withState { try ledger($0).admitSwap(first, owner: $0.payment.owner) }
        let parameters = try serverParameters(for: admission)
        try await writer.write(try Ocp_Transaction_V1_StatefulSwapResponse.with {
            $0.serverParameters = parameters
        }.serializedBytes())
        guard let signatures = try await iterator.next() else {
            throw ScriptedPaymentRefusal(reason: "stream ended before signatures")
        }
        try ScriptedWithdrawLedger.verifySwap(signatures, admission: admission, parameters: parameters)
        let success: [UInt8] = try Ocp_Transaction_V1_StatefulSwapResponse.with {
            $0.success.code = .ok
        }.serializedBytes()
        try commit(alias, responder: responder, cancellation: cancellation) { try ledger($0).commit(admission) }
        try await writer.write(success)
    }

    private static func fund(
        alias: String, first: [UInt8], iterator: inout RPCAsyncSequence<[UInt8], any Error>.AsyncIterator,
        writer: RPCWriter<[UInt8]>, responder: ScriptedResponder, cancellation: ServerContext.RPCCancellationHandle
    ) async throws {
        let admission = try responder.withState { try ledger($0).admitFunding(first, owner: $0.payment.owner) }
        let nonce = try PublicKey(random()), blockhash = try Hash(random())
        try await writer.write(try Ocp_Transaction_V1_SubmitIntentResponse.with {
            $0.serverParameters.serverParameters = [.with {
                $0.actionID = 0
                $0.nonces = [.with {
                    $0.nonce.value = nonce.data
                    $0.blockhash.value = blockhash.data
                }]
                $0.noPrivacyTransfer = .init()
            }]
        }.serializedBytes())
        guard let signatures = try await iterator.next() else {
            throw ScriptedPaymentRefusal(reason: "stream ended before signatures")
        }
        try ScriptedPaymentLedger.verify(signatures, admission: admission.transfer, nonce: nonce, blockhash: blockhash)
        let success: [UInt8] = try Ocp_Transaction_V1_SubmitIntentResponse.with {
            $0.success.code = .ok
        }.serializedBytes()
        try commit(alias, responder: responder, cancellation: cancellation) { try ledger($0).commit(admission, state: $0) }
        try await writer.write(success)
    }

    /// Applies one step and logs it in the same critical section, so the log is in money order.
    private static func commit(_ alias: String, responder: ScriptedResponder,
                               cancellation: ServerContext.RPCCancellationHandle,
                               _ apply: (ScriptedState) throws -> Void) throws {
        try responder.withState { state in
            guard !cancellation.isCancelled else { throw ScriptedPaymentRefusal(reason: "client cancelled before Success") }
            try apply(state)
            ScriptedCallLog.append(method: alias, outcome: "ok")
        }
    }

    private static func ledger(_ state: ScriptedState) throws -> ScriptedWithdrawLedger {
        guard let ledger = state.withdraw else { throw ScriptedPaymentRefusal(reason: "no withdrawal in this scenario") }
        return ledger
    }

    private static func serverParameters(
        for admission: ScriptedSwapAdmission
    ) throws -> Ocp_Transaction_V1_StatefulSwapResponse.ServerParameters {
        let accounts = try (0..<5).map { _ in try random() }
        return .with {
            switch admission.parameters.kind {
            case .reserve:
                $0.reserveExistingCurrency = .with {
                    $0.payer.value = accounts[0]
                    $0.nonce.value = accounts[1]
                    $0.blockhash.value = accounts[2]
                    $0.memoryAccount.value = accounts[3]
                    $0.memoValue = "scripted"
                }
            case .stablecoin:
                $0.stablecoin = .with {
                    $0.payer.value = accounts[0]
                    $0.nonce.value = accounts[1]
                    $0.blockhash.value = accounts[2]
                    $0.feeDestination.value = accounts[3]
                    $0.poolFeeRecipient.value = accounts[4]
                    $0.memoValue = "scripted"
                }
            }
        }
    }

    private static func random() throws -> Data {
        guard let bytes = Data.randomSeed(count: 32) else { throw ScriptedPaymentRefusal(reason: "no random bytes") }
        return bytes
    }
}
#endif
