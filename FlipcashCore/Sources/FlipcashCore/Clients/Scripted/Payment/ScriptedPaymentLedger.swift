#if DEBUG
import Foundation
import FlipcashAPI
import SwiftProtobuf

/// The one payment a scenario admits, fixed from its seed.
public struct ScriptedPaymentTerms: Sendable {
    /// The chat the app metadata must name.
    let chatID: Data
    /// The payment request the app metadata must name.
    let requestID: Data
    /// The request creator's owner key; the destination vault derives from it.
    let creatorOwner: PublicKey
    /// The VM time authority the scenario serves on the USDF mint.
    let vmAuthority: PublicKey
    /// The USDF amount in quarks, in the metadata and in the action.
    let quarks: UInt64
    /// The fiat amount the exchange data must name.
    let nativeAmount: Double
    /// The lowercase fiat currency code the rate must name.
    let currency: String
}

/// What rule 10 and the paid transition check against, from an admitted `SubmitActions`.
struct ScriptedPaymentAdmission {
    /// The issued intent id being paid.
    let intentID: Data
    /// The payer's owner key from login.
    let owner: PublicKey
    /// The payer's USDF vault.
    let source: PublicKey
    /// The creator's USDF vault.
    let destination: PublicKey
    /// The amount in quarks.
    let quarks: UInt64
    /// The VM time authority both vaults derive from.
    let vmAuthority: PublicKey
    /// The mint being moved.
    var mint: PublicKey = .usdf
}

/// A payment the scripted server answers with PERMISSION_DENIED and logs as a violation.
struct ScriptedPaymentRefusal: Error {
    /// Which rule failed, without keys or request bytes.
    let reason: String
}

/// Payment state of one scripted session, read and written only under the responder's lock.
public final class ScriptedPaymentLedger {
    /// The owner public key the app logged in with. Only the public key is held, in memory.
    var owner: PublicKey?
    /// What the payment must name; nil when the scenario takes no payment.
    var terms: ScriptedPaymentTerms?
    /// Every intent id `GetPaymentIntentId` issued for the request.
    var issued: Set<Data> = []
    /// Every serialized `VerifiedCoreMintFiatExchangeRate` this process served.
    private(set) var servedRates: Set<Data> = []
    /// The intent that was paid, set once by the paid transition, so a second payment is refused.
    private(set) var paid: Data?
    /// Awaited after the signatures verify and before `Success`; `false` answers an error.
    /// Fails closed until the feature supplies the Paying hold.
    var release: @Sendable () async -> Bool = { false }

    /// Remembers a rate message the server sends, so rule 8 accepts it byte for byte.
    func recordServed(_ rate: Ocp_Currency_V1_VerifiedCoreMintFiatExchangeRate) throws {
        servedRates.insert(try rate.serializedData())
    }

    /// Checks rules 1 to 9 against the first `SubmitIntent` message. A refused attempt leaves the
    /// intent payable, so the app's retry of the same id is admitted.
    func admit(_ bytes: [UInt8]) throws -> ScriptedPaymentAdmission {
        guard let terms, let owner else { throw refuse("no payment terms or login owner") }
        let request = try Self.decode(bytes)
        guard case .submitActions(let submit) = request.request,
              case .sendPublicPayment(let payment) = submit.metadata.type else {
            throw refuse("rule 1: not a public payment")
        }
        guard !payment.isWithdrawal, !payment.isIndirectSend else {
            throw refuse("rule 2: withdrawal or indirect send")
        }
        let intentID = submit.id.value
        guard issued.contains(intentID), paid == nil else {
            throw refuse("rule 3: intent id not issued, or already paid")
        }
        var unsigned = submit
        unsigned.clearSignature()
        guard submit.owner.value == owner.data, let signature = try? Signature(submit.signature.value),
              let message = try? unsigned.serializedData(), owner.verify(signature: signature, data: message) else {
            throw refuse("rule 4: owner or SubmitActions signature")
        }
        guard submit.actions.count == 1, submit.actions[0].id == 0,
              case .noPrivacyTransfer(let transfer) = submit.actions[0].type,
              transfer.authority.value == owner.data else {
            throw refuse("rule 5: one transfer action by the owner")
        }
        let source = TimelockDerivedAccounts(owner: owner, mint: .usdf, timeAuthority: terms.vmAuthority).vault.publicKey
        let destination = TimelockDerivedAccounts(owner: terms.creatorOwner, mint: .usdf, timeAuthority: terms.vmAuthority).vault.publicKey
        guard payment.source.value == source.data, transfer.source.value == source.data,
              payment.destination.value == destination.data, transfer.destination.value == destination.data,
              payment.destinationOwner.value == terms.creatorOwner.data else {
            throw refuse("rule 6: source, destination or destination owner")
        }
        guard case .clientExchangeData(let exchange) = payment.exchangeData,
              payment.mint.value == PublicKey.usdf.data, transfer.mint.value == PublicKey.usdf.data,
              transfer.amount == terms.quarks, exchange.quarks == terms.quarks else {
            throw refuse("rule 7: mint or amount")
        }
        guard exchange.mint.value == PublicKey.usdf.data, exchange.nativeAmount == terms.nativeAmount,
              exchange.coreMintFiatExchangeRate.exchangeRate.currencyCode.lowercased() == terms.currency,
              let rate = try? exchange.coreMintFiatExchangeRate.serializedData(), servedRates.contains(rate) else {
            throw refuse("rule 8: exchange data or a rate this server did not serve")
        }
        guard let app = try? Flipcash_Intent_V1_AppMetadata(serializedBytes: submit.metadata.appMetadata.value),
              app.chat.chatID.value == terms.chatID,
              case .requestedPayment(let requested)? = app.chat.type,
              requested.paymentRequestID.value == terms.requestID else {
            throw refuse("rule 9: app metadata names another chat or request")
        }
        return ScriptedPaymentAdmission(intentID: intentID, owner: owner, source: source, destination: destination,
                                        quarks: terms.quarks, vmAuthority: terms.vmAuthority)
    }

    /// Checks rule 10: one signature by the owner over the compact message the shipping transfer
    /// builder returns for the admitted accounts and amount and the server's nonce and blockhash.
    static func verify(_ bytes: [UInt8], admission: ScriptedPaymentAdmission, nonce: PublicKey, blockhash: Hash) throws {
        let request = try decode(bytes)
        guard case .submitSignatures(let submit) = request.request, submit.signatures.count == 1,
              submit.signatures[0].value.count == 64, let signature = try? Signature(submit.signatures[0].value),
              let throwaway = KeyPair.generate() else {
            throw ScriptedPaymentRefusal(reason: "rule 10: not one 64-byte signature")
        }
        // The builder derives `source` from its cluster's public key and never signs here, so the
        // payer's public key sits beside a throwaway private key.
        let signer = DerivedKey(path: .primary(), keyPair: KeyPair(publicKey: admission.owner, privateKey: throwaway.privateKey))
        var transfer = ActionTransfer(
            amount: TokenAmount(quarks: admission.quarks, mint: admission.mint),
            sourceCluster: AccountCluster(authority: signer, mint: admission.mint, timeAuthority: admission.vmAuthority),
            destination: admission.destination,
            mint: admission.mint
        )
        transfer.serverParameter = ServerParameter(actionID: 0, parameter: nil, configs: [.init(nonce: nonce, blockhash: blockhash)])
        guard transfer.source == admission.source, let messages = try? transfer.compactMessages(), messages.count == 1,
              admission.owner.verify(signature: signature, data: SHA256.digest(messages[0].data)) else {
            throw ScriptedPaymentRefusal(reason: "rule 10: signature does not verify over the transfer")
        }
    }

    /// The intent whose Success is being handed to the transport, so no second payment starts meanwhile.
    private var reserved: Data?

    /// Claims the paid transition for one admission just before its Success is written.
    func reserve(_ admission: ScriptedPaymentAdmission, state: ScriptedState) throws {
        guard paid == nil, reserved == nil, state.balance >= admission.quarks else {
            throw refuse("rule 3: already paid or paying, or the balance is short")
        }
        reserved = admission.intentID
    }

    /// The paid transition, once the transport took Success: marks the intent paid and debits the balance.
    func settle(_ admission: ScriptedPaymentAdmission, state: ScriptedState) {
        reserved = nil
        paid = admission.intentID
        state.balance -= admission.quarks
    }

    /// Drops a reservation whose Success the transport did not take.
    func cancelReservation() {
        reserved = nil
    }

    private static func decode(_ bytes: [UInt8]) throws -> Ocp_Transaction_V1_SubmitIntentRequest {
        guard let request = try? Ocp_Transaction_V1_SubmitIntentRequest(serializedBytes: bytes) else {
            throw ScriptedPaymentRefusal(reason: "SubmitIntent message does not decode")
        }
        return request
    }

    private func refuse(_ reason: String) -> ScriptedPaymentRefusal {
        ScriptedPaymentRefusal(reason: reason)
    }
}
#endif
