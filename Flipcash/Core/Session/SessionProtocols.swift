//
//  SessionProtocols.swift
//  Flipcash
//

import Foundation
import FlipcashCore
import FlipcashStore

// MARK: - Account

/// Account identity used by funding and verification operations.
protocol AccountProviding: AnyObject {
    var owner: AccountCluster { get }
    var ownerKeyPair: KeyPair { get }
}

// MARK: - Profile

/// Read-only access to the signed-in user's profile.
protocol ProfileProviding: AnyObject {
    var profile: Profile? { get }

    /// Whether a Coinbase order needs an email the server marks verified.
    var requiresCoinbaseEmailVerification: Bool { get }
}

/// Mutating profile operations — refresh from the server, unlink on logout
/// / region-mismatch.
protocol ProfileManaging: AnyObject {
    func updateProfile() async throws
    func unlinkProfile() async throws
}

// MARK: - Mint metadata

/// On-demand mint metadata lookup used to attach a token's display info to
/// a swap (Phantom buy fetches this before forwarding the sign request).
protocol MintMetadataFetching: AnyObject {
    func fetchMintMetadata(mint: PublicKey) async throws -> StoredMintMetadata
}

// MARK: - Community

/// The community around a launched currency: its leader and ranked top-holder chats.
protocol CommunityFetching: AnyObject {
    func fetchCommunity(mint: PublicKey) async throws -> Community
}

// MARK: - Buy paths

/// Reserve-funded buys (existing currency or freshly launched).
protocol ReservesBuying: AnyObject {

    func buy(
        amount: ExchangedFiat,
        feeAmount: ExchangedFiat?,
        verifiedState: VerifiedState,
        of mint: PublicKey
    ) async throws -> SwapId

    func buyNewCurrency(
        amount: ExchangedFiat,
        feeAmount: ExchangedFiat,
        verifiedState: VerifiedState,
        mint: PublicKey,
        swapId: SwapId
    ) async throws -> SwapId
}

// MARK: - Currency launch

/// Launch-preflight: registers a brand-new currency with the backend before
/// any swap is initiated. Returns the mint that the subsequent buy/funding
/// path targets.
protocol CurrencyLaunching: AnyObject {

    func launchCurrency(
        name: String,
        description: String,
        billColors: [String],
        icon: Data,
        nameAttestation: ModerationAttestation,
        descriptionAttestation: ModerationAttestation,
        iconAttestation: ModerationAttestation
    ) async throws -> PublicKey
}

// MARK: - Recipient resolution

/// Resolves a recipient identifier to their on-chain payment-destination
/// owner. Throws `ErrorResolve.notFound` when the recipient isn't on Flipcash.
protocol RecipientResolving: AnyObject {

    func resolveContact(e164: String) async throws -> PublicKey
    func resolveUserID(_ userID: UserID) async throws -> PublicKey
}

/// Resolves several recipients at once for a multi-recipient send.
enum RecipientBatch {

    /// Resolves each user id to its owner, returned in input order; throws the first failure.
    static func resolveOwners(
        _ userIDs: [UserID],
        concurrency: Int = 4,
        resolve: @escaping @Sendable (UserID) async throws -> PublicKey
    ) async throws -> [PublicKey] {
        var owners = [PublicKey?](repeating: nil, count: userIDs.count)
        // A throw out of the group cancels the lookups still in flight, so the first failure
        // ends the batch as a sequential loop would.
        try await withThrowingTaskGroup(of: (index: Int, owner: PublicKey).self) { group in
            var next = 0
            func addTask(at index: Int) {
                let userID = userIDs[index]
                group.addTask { (index, try await resolve(userID)) }
            }
            while next < min(concurrency, userIDs.count) {
                addTask(at: next)
                next += 1
            }
            while let result = try await group.next() {
                owners[result.index] = result.owner
                guard next < userIDs.count else { continue }
                addTask(at: next)
                next += 1
            }
        }
        return owners.compactMap { $0 }
    }
}

// MARK: - Direct send

/// Direct on-chain payment to a resolved recipient owner.
/// Pays a share of a group payment request under the intent ID the server issued for it.
protocol RequestedPaying: AnyObject {

    func payRequestShare(
        amount: ExchangedFiat,
        verifiedState: VerifiedState,
        to creatorOwner: PublicKey,
        chatID: ConversationID,
        paymentRequestID: PaymentRequestID,
        intentID: PublicKey
    ) async throws
}

protocol DirectSending: AnyObject {

    func send(
        amount: ExchangedFiat,
        verifiedState: VerifiedState,
        to destination: PublicKey,
        chat: ChatPaymentMetadata?,
        intentID: PublicKey?
    ) async throws
}

extension DirectSending {
    func send(
        amount: ExchangedFiat,
        verifiedState: VerifiedState,
        to destination: PublicKey,
        chat: ChatPaymentMetadata?
    ) async throws {
        try await send(amount: amount, verifiedState: verifiedState, to: destination, chat: chat, intentID: nil)
    }
}

/// One payment to several resolved recipients in a single intent.
protocol MultiSending: AnyObject {

    func sendMultiple(
        _ payments: [(amount: ExchangedFiat, recipientOwner: PublicKey)],
        verifiedState: VerifiedState,
        chat: ChatPaymentMetadata?,
        intentID: PublicKey?
    ) async throws
}

extension MultiSending {
    func sendMultiple(
        _ payments: [(amount: ExchangedFiat, recipientOwner: PublicKey)],
        verifiedState: VerifiedState,
        chat: ChatPaymentMetadata?
    ) async throws {
        try await sendMultiple(payments, verifiedState: verifiedState, chat: chat, intentID: nil)
    }
}

// MARK: - Cash links

/// Funds and voids cash links that the app posts itself rather than showing on a bill.
protocol CashLinkSending: AnyObject {

    func sendCashLink(exchangedFiat: ExchangedFiat, verifiedState: VerifiedState) async throws -> GiftCardCluster
    func cancelCashLink(giftCardVault: PublicKey) async throws
}

// MARK: - Session conformance

extension Session: AccountProviding,
                    ProfileProviding,
                    ProfileManaging,
                    MintMetadataFetching,
                    CommunityFetching,
                    ReservesBuying,
                    CurrencyLaunching,
                    RecipientResolving,
                    DirectSending,
                    RequestedPaying,
                    MultiSending,
                    CashLinkSending {}
