//
//  MockSession.swift
//  FlipcashTests
//

import Foundation
@testable import Flipcash
import FlipcashCore
import FlipcashStore

/// Closure-driven mock conforming to every Session capability protocol.
/// Unset handlers throw `MockSessionError.unimplemented`.
@MainActor
final class MockSession:
    GiveBalanceReading,
    LaunchBalanceReading,
    AccountProviding,
    ProfileProviding,
    ProfileManaging,
    MintMetadataFetching,
    CommunityFetching,
    ReservesBuying,
    CurrencyLaunching,
    RecipientResolving,
    DirectSending,
    CashLinkSending {

    // MARK: - Identity

    var profile: Profile?
    var requiresCoinbaseEmailVerification = true
    let owner: AccountCluster
    let ownerKeyPair: KeyPair

    init(profile: Profile? = nil) {
        self.owner = .mock
        self.ownerKeyPair = .mock
        self.profile = profile
    }

    // MARK: - Profile

    var updateProfileHandler: (@MainActor () async throws -> Void)?
    var unlinkProfileHandler: (@MainActor () async throws -> Void)?

    func updateProfile() async throws {
        try await updateProfileHandler?()
    }

    func unlinkProfile() async throws {
        try await unlinkProfileHandler?()
    }

    // MARK: - Mint metadata

    var fetchMintMetadataHandler: (@MainActor (PublicKey) async throws -> StoredMintMetadata)?

    func fetchMintMetadata(mint: PublicKey) async throws -> StoredMintMetadata {
        guard let handler = fetchMintMetadataHandler else {
            throw MockSessionError.unimplemented(method: "fetchMintMetadata")
        }
        return try await handler(mint)
    }

    // MARK: - Community

    var fetchCommunityHandler: (@MainActor (PublicKey) async throws -> Community)?

    func fetchCommunity(mint: PublicKey) async throws -> Community {
        guard let handler = fetchCommunityHandler else {
            throw MockSessionError.unimplemented(method: "fetchCommunity")
        }
        return try await handler(mint)
    }

    // MARK: - Reserves

    var buyHandler: (@MainActor (ExchangedFiat, ExchangedFiat?, VerifiedState, PublicKey) async throws -> SwapId)?
    var buyNewCurrencyHandler: (@MainActor (ExchangedFiat, ExchangedFiat, VerifiedState, PublicKey, SwapId) async throws -> SwapId)?

    private(set) var buyCalls: [(amount: ExchangedFiat, feeAmount: ExchangedFiat?, verifiedState: VerifiedState, mint: PublicKey)] = []
    private(set) var buyNewCurrencyCalls: [(amount: ExchangedFiat, feeAmount: ExchangedFiat, verifiedState: VerifiedState, mint: PublicKey, swapId: SwapId)] = []

    func buy(amount: ExchangedFiat, feeAmount: ExchangedFiat?, verifiedState: VerifiedState, of mint: PublicKey) async throws -> SwapId {
        buyCalls.append((amount, feeAmount, verifiedState, mint))
        guard let handler = buyHandler else {
            throw MockSessionError.unimplemented(method: "buy")
        }
        return try await handler(amount, feeAmount, verifiedState, mint)
    }

    func buyNewCurrency(
        amount: ExchangedFiat,
        feeAmount: ExchangedFiat,
        verifiedState: VerifiedState,
        mint: PublicKey,
        swapId: SwapId
    ) async throws -> SwapId {
        buyNewCurrencyCalls.append((amount, feeAmount, verifiedState, mint, swapId))
        guard let handler = buyNewCurrencyHandler else {
            throw MockSessionError.unimplemented(method: "buyNewCurrency")
        }
        return try await handler(amount, feeAmount, verifiedState, mint, swapId)
    }

    // MARK: - Launch

    struct LaunchCall: Sendable {
        let name: String
        let description: String
        let billColors: [String]
        let icon: Data
        let nameAttestation: ModerationAttestation
        let descriptionAttestation: ModerationAttestation
        let iconAttestation: ModerationAttestation
    }

    var launchCurrencyHandler: (@MainActor (LaunchCall) async throws -> PublicKey)?
    private(set) var launchCurrencyCalls: [LaunchCall] = []

    func launchCurrency(
        name: String,
        description: String,
        billColors: [String],
        icon: Data,
        nameAttestation: ModerationAttestation,
        descriptionAttestation: ModerationAttestation,
        iconAttestation: ModerationAttestation
    ) async throws -> PublicKey {
        let call = LaunchCall(
            name: name,
            description: description,
            billColors: billColors,
            icon: icon,
            nameAttestation: nameAttestation,
            descriptionAttestation: descriptionAttestation,
            iconAttestation: iconAttestation
        )
        launchCurrencyCalls.append(call)
        guard let handler = launchCurrencyHandler else {
            throw MockSessionError.unimplemented(method: "launchCurrency")
        }
        return try await handler(call)
    }

    // MARK: - Recipient resolution

    var resolveContactHandler: (@MainActor (String) async throws -> PublicKey)?

    private(set) var resolveContactCalls: [String] = []

    func resolveContact(e164: String) async throws -> PublicKey {
        resolveContactCalls.append(e164)
        guard let handler = resolveContactHandler else {
            throw MockSessionError.unimplemented(method: "resolveContact")
        }
        return try await handler(e164)
    }

    var resolveUserIDHandler: (@MainActor (UserID) async throws -> PublicKey)?

    private(set) var resolveUserIDCalls: [UserID] = []

    func resolveUserID(_ userID: UserID) async throws -> PublicKey {
        resolveUserIDCalls.append(userID)
        guard let handler = resolveUserIDHandler else {
            throw MockSessionError.unimplemented(method: "resolveUserID")
        }
        return try await handler(userID)
    }

    // MARK: - Direct send

    struct SendCall: Sendable {
        let amount: ExchangedFiat
        let verifiedState: VerifiedState
        let destination: PublicKey
        let chat: ChatPaymentMetadata?
        let intentID: PublicKey?
    }

    var sendHandler: (@MainActor (ExchangedFiat, VerifiedState, PublicKey) async throws -> Void)?

    private(set) var sendCalls: [SendCall] = []

    func send(amount: ExchangedFiat, verifiedState: VerifiedState, to destination: PublicKey, chat: ChatPaymentMetadata?, intentID: PublicKey?) async throws {
        sendCalls.append(SendCall(
            amount: amount,
            verifiedState: verifiedState,
            destination: destination,
            chat: chat,
            intentID: intentID
        ))
        guard let handler = sendHandler else {
            throw MockSessionError.unimplemented(method: "send")
        }
        try await handler(amount, verifiedState, destination)
    }

    // MARK: - Cash links

    var sendCashLinkHandler: (@MainActor (ExchangedFiat, VerifiedState) async throws -> GiftCardCluster)?
    var cancelCashLinkHandler: (@MainActor (PublicKey) async throws -> Void)?

    private(set) var fundedCashLinks: [ExchangedFiat] = []
    private(set) var cancelledCashLinkVaults: [PublicKey] = []

    func sendCashLink(exchangedFiat: ExchangedFiat, verifiedState: VerifiedState) async throws -> GiftCardCluster {
        fundedCashLinks.append(exchangedFiat)
        guard let handler = sendCashLinkHandler else {
            throw MockSessionError.unimplemented(method: "sendCashLink")
        }
        return try await handler(exchangedFiat, verifiedState)
    }

    func cancelCashLink(giftCardVault: PublicKey) async throws {
        cancelledCashLinkVaults.append(giftCardVault)
        guard let handler = cancelCashLinkHandler else {
            throw MockSessionError.unimplemented(method: "cancelCashLink")
        }
        try await handler(giftCardVault)
    }

    // MARK: - USDF reserves

    var usdfReserveBalance: StoredBalance?

    /// Non-USDF balances the launch gate should also weigh. The USDF reserve, if
    /// set, is included automatically in `balances`.
    var extraBalances: [StoredBalance] = []

    /// Whether a non-Dollars balance is on hand. Dollars is weighed separately,
    /// from `usdfReserveBalance`, so a Dollars-only holding can be exercised.
    var giveableBalanceExists = false

    func hasGiveableBalance(for rate: Rate) -> Bool {
        if giveableBalanceExists { return true }
        return usdfReserveBalance?.computeExchangedValue(with: rate).hasDisplayableValue() ?? false
    }

    func balance(for mint: PublicKey) -> StoredBalance? {
        mint == .usdf ? usdfReserveBalance : extraBalances.first { $0.mint == mint }
    }

    var balances: [StoredBalance] {
        (usdfReserveBalance.map { [$0] } ?? []) + extraBalances
    }
}

enum MockSessionError: Error, Equatable {
    case unimplemented(method: String)
}
