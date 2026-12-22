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

    /// Runs the conversation. A failed rule or a client cancel logs one violation line and answers
    /// PERMISSION_DENIED. The lock is never held across an await.
    ///
    /// The paid transition happens when the transport takes Success, after a last cancel check.
    /// Until then the payment is only reserved, and a failed write drops the reservation, so no `ok`
    /// line and no debit exist without a handed-over Success. Two races remain: a returned `write`
    /// means the transport took the message, not that the client read it, so a cancel just after
    /// the handoff still leaves the request paid; and a re-read can land between the handoff and
    /// the settle and see it unpaid for that moment.
    static func serve(
        first: [UInt8],
        iterator: inout RPCAsyncSequence<[UInt8], any Error>.AsyncIterator,
        writer: RPCWriter<[UInt8]>,
        responder: ScriptedResponder,
        cancellation: ServerContext.RPCCancellationHandle
    ) async throws {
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
            guard await held(release, cancellation: cancellation) else {
                throw ScriptedPaymentRefusal(reason: "Paying hold ended without a release, or the client cancelled")
            }
            let success: [UInt8] = try Ocp_Transaction_V1_SubmitIntentResponse.with {
                $0.success = .with { $0.code = .ok }
            }.serializedBytes()
            try responder.withState { state in
                guard !cancellation.isCancelled else {
                    throw ScriptedPaymentRefusal(reason: "client cancelled before the paid transition")
                }
                try state.payment.reserve(admission, state: state)
            }
            do {
                try await writer.write(success)
            } catch {
                responder.withState { $0.payment.cancelReservation() }
                throw ScriptedPaymentRefusal(reason: "the transport did not take Success")
            }
            responder.withState { state in
                state.payment.settle(admission, state: state)
                ScriptedCallLog.append(method: method, outcome: "ok")
            }
        } catch let refusal as ScriptedPaymentRefusal {
            ScriptedCallLog.append(method: method, outcome: "violation")
            throw RPCError(code: .permissionDenied, message: "scripted refusal: \(refusal.reason)")
        } catch {
            // A dropped stream before payment still gets its one line.
            ScriptedCallLog.append(method: method, outcome: "violation")
            throw error
        }
    }

    /// Waits for the Paying hold's release, and answers false as soon as the client cancels the RPC.
    /// The transport reports a cancel only through the handle; it does not cancel this task.
    private static func held(_ release: @escaping @Sendable () async -> Bool,
                             cancellation: ServerContext.RPCCancellationHandle) async -> Bool {
        await withTaskGroup(of: Bool.self) { group in
            group.addTask { await release() }
            group.addTask {
                _ = try? await cancellation.cancelled
                return false
            }
            defer { group.cancelAll() }
            return await group.next() ?? false
        }
    }
}
#endif
