#if DEBUG
import Foundation
import FlipcashAPI
import GRPCCore

/// Serves a send-public-payment `SubmitIntent` stream for a scenario that scripts
/// `SubmitIntentPayment`: actions, server parameters, signatures, the Paying hold, then success.
enum ScriptedPaymentConversation {
    /// The scenario key the call log records for this conversation.
    static let method = "ocp.transaction.v1.Transaction/SubmitIntentPayment"
    private static let wireMethod = "ocp.transaction.v1.Transaction/SubmitIntent"

    /// Whether this call is a payment the conversation answers instead of the base `SubmitIntent`.
    static func claims(method: String, first: [UInt8], responder: ScriptedResponder) -> Bool {
        guard method == wireMethod, responder.isRegistered(Self.method),
              let request = try? Ocp_Transaction_V1_SubmitIntentRequest(serializedBytes: first),
              case .submitActions(let submit) = request.request,
              case .sendPublicPayment = submit.metadata.type else { return false }
        return true
    }

    /// Runs the conversation. A failed rule logs one violation line and answers PERMISSION_DENIED.
    /// The lock is never held across an await.
    static func serve(
        first: [UInt8],
        iterator: inout RPCAsyncSequence<[UInt8], any Error>.AsyncIterator,
        writer: RPCWriter<[UInt8]>,
        responder: ScriptedResponder
    ) async throws {
        var logged = false
        do {
            let admission = try responder.withState { try $0.payment.admit(first) }
            guard let nonceBytes = Data.randomSeed(count: 32), let hashBytes = Data.randomSeed(count: 32) else {
                throw ScriptedPaymentRefusal(reason: "no nonce")
            }
            let nonce = try PublicKey(nonceBytes)
            let blockhash = try Hash(hashBytes)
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
            try ScriptedPaymentLedger.verify(signatures, admission: admission, nonce: nonce, blockhash: blockhash)

            let release = responder.withState { $0.payment.release }
            guard await release() else {
                throw ScriptedPaymentRefusal(reason: "Paying hold ended without a release")
            }
            try responder.withState { state in
                try state.payment.commit(admission, state: state)
                ScriptedCallLog.append(method: method, outcome: "ok")
                logged = true
            }
            try await writer.write(try Ocp_Transaction_V1_SubmitIntentResponse.with {
                $0.success = .with { $0.code = .ok }
            }.serializedBytes())
        } catch let refusal as ScriptedPaymentRefusal {
            ScriptedCallLog.append(method: method, outcome: "violation")
            throw RPCError(code: .permissionDenied, message: "scripted refusal: \(refusal.reason)")
        } catch {
            // A dropped stream or a cancelled hold before payment still gets its one line.
            if !logged { ScriptedCallLog.append(method: method, outcome: "violation") }
            throw error
        }
    }
}
#endif
