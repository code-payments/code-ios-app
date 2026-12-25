#if DEBUG
import Foundation
import FlipcashAPI
import SwiftProtobuf

/// A `StatefulSwap` whose terms and owner signatures match the scenario's next money step.
struct ScriptedSwapAdmission {
    let step: ScriptedWithdrawLedger.Step
    let owner: PublicKey
    let swapAuthority: PublicKey
    let parameters: VerifiedSwapMetadata.ClientParameters
    /// The metadata as the owner signed it, returned by `GetSwap`.
    let metadata: Ocp_Transaction_V1_VerifiedSwapMetadata
    let proof: Ocp_Common_V1_Signature
    let fundingID: Data
    /// The sold currency as this server served it; nil for the send.
    let token: MintMetadata?
}

/// A funding `SubmitIntent` that matches the swap this server just created.
struct ScriptedFundingAdmission {
    let step: ScriptedWithdrawLedger.Step
    /// What the transfer signature is checked against.
    let transfer: ScriptedPaymentAdmission
}

/// Money, prices and swaps of one scripted withdrawal, read and written only under the responder's lock.
///
/// The seed fixes an ordered list of steps. A call that isn't the next step is refused, which
/// covers a duplicate, a reordered pair and any money call in a scenario that moves none.
final class ScriptedWithdrawLedger {
    enum Leg: Equatable {
        case sale(Int)
        case send
    }

    enum Step: Equatable {
        case swap(Leg)
        case funding(Leg)
    }

    struct Token {
        let id: String
        let mint: PublicKey
        let vmAuthority: PublicKey
        let seed: ScriptedWithdrawSeed.Token
        var held: UInt64
        var supply: UInt64
        var sellFeeBps: UInt32
    }

    private struct Swap {
        let id: Data
        let leg: Leg
        let fundingID: Data
        let metadata: Ocp_Transaction_V1_VerifiedSwapMetadata
        let proof: Ocp_Common_V1_Signature
        var isFunded = false
    }

    /// The pool fee the contract fixes when a seed names none.
    static let houseSellFeeBps: UInt32 = 100
    static let releaseMarker = "scripted.session/Release"

    let seed: ScriptedWithdrawSeed
    let destination: PublicKey
    private let currency: CurrencyCode
    private let amount: Double
    private let steps: [Step]
    private let logsRelease: Bool

    private(set) var tokens: [Token]
    private(set) var withdrawalFee: UInt64
    private(set) var deniesUserFlags = false
    private(set) var isReleased = false
    /// How many money steps finished.
    private(set) var position = 0
    private var fxRate: String
    private var sendState: ScriptedWithdrawSeed.Event.SendState?
    private var swaps: [Swap] = []
    private var servedRates: Set<Data> = []
    private var servedReserves: Set<Data> = []
    /// The open mint streams.
    private(set) var streams: [UUID: AsyncStream<[UInt8]>.Continuation] = [:]
    /// Awaits the test's release signal; false when it timed out or was cancelled.
    let awaitRelease: @Sendable () async -> Bool

    init(seed: ScriptedWithdrawSeed, logsRelease: Bool, awaitRelease: @escaping @Sendable () async -> Bool) throws {
        self.seed = seed
        self.logsRelease = logsRelease
        self.awaitRelease = awaitRelease
        destination = try PublicKey(base58: seed.destination.address)
        currency = try CurrencyCode(currencyCode: seed.currency)
        tokens = try (seed.tokens ?? []).map {
            Token(id: $0.id, mint: try PublicKey($0.mint.data), vmAuthority: try PublicKey($0.vmAuthority.data), seed: $0,
                  held: $0.tokenQuarks, supply: $0.supplyQuarks, sellFeeBps: $0.poolSellFeeBps ?? Self.houseSellFeeBps)
        }
        withdrawalFee = seed.withdrawalFeeUsdfQuarks
        fxRate = seed.fxRate
        sendState = seed.event(.launch)?.sendState
        steps = seed.sales.indices.flatMap { [.swap(.sale($0)), .funding(.sale($0))] }
            + (seed.send == nil ? [] : [.swap(.send), .funding(.send)])

        let ids = Set(tokens.map(\.id))
        let rates = [seed.fxRate] + seed.timeline.compactMap(\.fxRate)
        guard let amount = Double(seed.amount), amount > 0,
              rates.allSatisfy({ Double($0).map { $0 > 0 } ?? false && Decimal(string: $0) != nil }),
              ids.count == tokens.count, seed.sales.allSatisfy({ ids.contains($0.source) }),
              seed.timeline.allSatisfy({ Set(($0.poolSellFeeBps ?? [:]).keys).isSubset(of: ids) }),
              Set(seed.timeline.map(\.on)).count == seed.timeline.count,
              seed.send.map({ $0.usdfQuarks > $0.feeUsdfQuarks }) ?? true,
              (seed.send == nil) == (sendState == nil),
              seed.destination.accountType == "owner" else {
            throw ScriptedScenarioError.invalid("invalid withdrawal seed")
        }
        self.amount = amount
    }

    // MARK: - Live data -

    /// The messages a stream opened now starts with: rates, then reserves when tokens are held.
    func snapshot() throws -> [[UInt8]] {
        try [ratesMessage(), reservesMessage()].compactMap { $0 }
    }

    /// Subscribes a held mint stream until ``unsubscribe(_:)``: what is served now, then every later change.
    func subscribe() throws -> (id: UUID, messages: AsyncStream<[UInt8]>, sink: AsyncStream<[UInt8]>.Continuation) {
        let messages = try snapshot()
        let (stream, continuation) = AsyncStream<[UInt8]>.makeStream()
        for message in messages { continuation.yield(message) }
        let id = UUID()
        streams[id] = continuation
        return (id, stream, continuation)
    }

    /// Ends a stream's messages and stops pushing to it.
    func unsubscribe(_ id: UUID) {
        streams.removeValue(forKey: id)?.finish()
    }

    private func push(_ message: [UInt8]?) {
        guard let message else { return }
        for stream in streams.values { stream.yield(message) }
    }

    private func ratesMessage() throws -> [UInt8] {
        var values = ["usd": 1.0]
        values[seed.currency.lowercased()] = Double(fxRate)
        let rates = values.sorted { $0.key < $1.key }.map { code, value in
            Ocp_Currency_V1_VerifiedCoreMintFiatExchangeRate.with {
                $0.exchangeRate.currencyCode = code
                $0.exchangeRate.exchangeRate = value
                $0.exchangeRate.timestamp = .init(date: .now)
                $0.signature.value = Data(repeating: 0, count: 64)
            }
        }
        for rate in rates { servedRates.insert(try rate.serializedData()) }
        return try Ocp_Currency_V1_StreamLiveMintDataResponse.with {
            $0.data.coreMintFiatExchangeRates.exchangeRates = rates
        }.serializedBytes()
    }

    private func reservesMessage() throws -> [UInt8]? {
        guard !tokens.isEmpty else { return nil }
        let reserves = tokens.map { token in
            Ocp_Currency_V1_VerifiedLaunchpadCurrencyReserveState.with {
                $0.reserveState.mint.value = token.mint.data
                $0.reserveState.supplyFromBonding = token.supply
                $0.reserveState.timestamp = .init(date: .now)
                $0.signature.value = Data(repeating: 0, count: 64)
            }
        }
        for reserve in reserves { servedReserves.insert(try reserve.serializedData()) }
        return try Ocp_Currency_V1_StreamLiveMintDataResponse.with {
            $0.data.launchpadCurrencyReserveStates.reserveStates = reserves
        }.serializedBytes()
    }

    /// The scenario's mints as `GetMints` answers them now, keyed by base58 address.
    func mints() throws -> [String: Ocp_Currency_V1_Mint] {
        // Dollars uses the app's own USDF authority, as `accounts` and the send's funding do; the
        // seed's `vmAuthority` belongs to the sold tokens, not to USDF.
        var mints = [PublicKey.usdf.base58: try Self.mint(.usdf, authority: .usdcAuthority) {
            $0.decimals = 6
            $0.name = "USDF"
            $0.symbol = "USDF"
        }]
        for token in tokens { mints[token.mint.base58] = try Self.mint(token) }
        return mints
    }

    private static func mint(_ token: Token) throws -> Ocp_Currency_V1_Mint {
        try mint(token.mint, authority: token.vmAuthority) {
            $0.decimals = token.seed.decimals
            $0.name = token.seed.name
            $0.symbol = token.seed.symbol
            $0.launchpadMetadata.currencyConfig.value = token.seed.currencyConfig.data
            $0.launchpadMetadata.liquidityPool.value = token.seed.liquidityPool.data
            $0.launchpadMetadata.seed.value = token.seed.seed.data
            $0.launchpadMetadata.authority.value = token.seed.authority.data
            $0.launchpadMetadata.mintVault.value = token.seed.mintVault.data
            $0.launchpadMetadata.coreMintVault.value = token.seed.coreMintVault.data
            $0.launchpadMetadata.supplyFromBonding = token.supply
            $0.launchpadMetadata.sellFeeBps = token.sellFeeBps
        }
    }

    private static func mint(_ address: PublicKey, authority: PublicKey,
                             _ fill: (inout Ocp_Currency_V1_Mint) -> Void) throws -> Ocp_Currency_V1_Mint {
        guard let vm = PublicKey.deriveVMAccount(mint: address, timeAuthority: authority, lockout: 21) else {
            throw ScriptedScenarioError.invalid("a mint has no VM")
        }
        return .with {
            $0.address = address.solanaAccountID
            $0.vmMetadata.vm = vm.publicKey.solanaAccountID
            $0.vmMetadata.authority = authority.solanaAccountID
            $0.vmMetadata.lockDurationInDays = 21
            fill(&$0)
        }
    }

    // MARK: - Release -

    /// Applies the timeline's release once and tells open streams. A scenario that must resume
    /// after a restart never releases here, because this process can't have been restarted.
    /// The marker is logged in the same critical section as the change it marks.
    func release() throws {
        guard !isReleased, seed.event(.resume) == nil, let event = seed.event(.release) else { return }
        isReleased = true
        if logsRelease { ScriptedCallLog.append(method: Self.releaseMarker, outcome: "ok") }
        if let fee = event.withdrawalFeeUsdfQuarks { withdrawalFee = fee }
        if event.userFlagsResult == .denied { deniesUserFlags = true }
        if let state = event.sendState { sendState = state }
        for (id, bps) in event.poolSellFeeBps ?? [:] {
            for index in tokens.indices where tokens[index].id == id { tokens[index].sellFeeBps = bps }
        }
        if let rate = event.fxRate {
            fxRate = rate
            push(try ratesMessage())
        }
    }

    // MARK: - Swaps -

    private func expect(_ step: Step) throws {
        guard steps.indices.contains(position), steps[position] == step else {
            throw refuse("not the scenario's next money call")
        }
    }

    private func leg(of index: Int) throws -> (sale: ScriptedWithdrawSeed.Sale, token: Int) {
        let sale = seed.sales[index]
        guard let token = tokens.firstIndex(where: { $0.id == sale.source }) else { throw refuse("unknown sale source") }
        return (sale, token)
    }

    /// Checks the first `StatefulSwap` message against the next step and both owner signatures.
    func admitSwap(_ bytes: [UInt8], owner: PublicKey?) throws -> ScriptedSwapAdmission {
        guard let owner else { throw refuse("no login owner") }
        guard let request = try? Ocp_Transaction_V1_StatefulSwapRequest(serializedBytes: bytes),
              case .initiate(let start) = request.request else { throw refuse("not a StatefulSwap initiate") }
        guard steps.indices.contains(position), case .swap(let leg) = steps[position] else {
            throw refuse("not the scenario's next money call")
        }

        let parameters: VerifiedSwapMetadata.ClientParameters?
        let metadata: Ocp_Transaction_V1_VerifiedSwapMetadata
        let from: PublicKey, to: PublicKey, quarks: UInt64, fee: UInt64
        var token: MintMetadata?
        switch (leg, start.kind) {
        case (.sale(let index), .reserve(let sale)?):
            guard !sale.hasFullAmountExchangeData else { throw refuse("a sale carries no full amount") }
            parameters = .init(sale)
            metadata = .with { $0.reserve.clientParameters = sale }
            let expected = try self.leg(of: index)
            (from, to, quarks, fee) = (tokens[expected.token].mint, .usdf, expected.sale.tokenQuarks, 0)
            token = try MintMetadata(Self.mint(tokens[expected.token]))
        case (.send, .stablecoin(let withdrawal)?):
            guard let send = seed.send, withdrawal.destinationOwner.value == destination.data,
                  withdrawal.swapVersion == CoinbaseStableSwapperProgram.SwapV2.version else {
                throw refuse("destination or swap version")
            }
            parameters = .init(withdrawal)
            metadata = .with { $0.stablecoin.clientParameters = withdrawal }
            (from, to, quarks, fee) = (.usdf, .usdc, send.usdfQuarks - send.feeUsdfQuarks, send.feeUsdfQuarks)
            guard withdrawalFee == send.feeUsdfQuarks else { throw refuse("the withdrawal fee changed") }
        case (.sale, _), (.send, _):
            throw refuse("not the scenario's next money call")
        }
        guard let parameters, parameters.fromMint == from, parameters.toMint == to else { throw refuse("mints") }
        guard parameters.amount.quarks == quarks, parameters.feeAmount.quarks == fee else { throw refuse("swap amount or fee") }
        guard case .submitIntent(let funding) = parameters.fundingSource else { throw refuse("funding source") }
        let id = parameters.id.publicKey.data
        guard id != funding.data, !swaps.contains(where: { [$0.id, $0.fundingID].contains(id) || [$0.id, $0.fundingID].contains(funding.data) }) else {
            throw refuse("a reused swap or funding id")
        }

        guard start.owner.value == owner.data, let swapAuthority = try? PublicKey(start.swapAuthority.value),
              swapAuthority != owner else { throw refuse("owner or swap authority") }
        var unsigned = start
        unsigned.clearSignature()
        guard Self.verify(start.proofSignature.value, by: owner, over: try? metadata.serializedData()),
              Self.verify(start.signature.value, by: owner, over: try? unsigned.serializedData()) else {
            throw refuse("StatefulSwap signatures")
        }
        return ScriptedSwapAdmission(step: .swap(leg), owner: owner, swapAuthority: swapAuthority, parameters: parameters,
                                     metadata: metadata, proof: start.proofSignature, fundingID: funding.data, token: token)
    }

    /// Checks the two transaction signatures against the message the shipping builder makes from
    /// the admitted terms and the parameters this server sent.
    static func verifySwap(_ bytes: [UInt8], admission: ScriptedSwapAdmission,
                           parameters: Ocp_Transaction_V1_StatefulSwapResponse.ServerParameters) throws {
        guard let request = try? Ocp_Transaction_V1_StatefulSwapRequest(serializedBytes: bytes),
              case .submitSignatures(let submit) = request.request, submit.transactionSignatures.count == 2 else {
            throw ScriptedPaymentRefusal(reason: "not two transaction signatures")
        }
        let transaction: SolanaTransaction
        switch admission.parameters.kind {
        case .reserve:
            let served = parameters.reserveExistingCurrency
            guard let token = admission.token, let response = SwapResponseServerParameters(parameters) else {
                throw ScriptedPaymentRefusal(reason: "sale parameters do not parse")
            }
            transaction = try TransactionBuilder.swap(
                responseParams: response,
                metadata: VerifiedSwapMetadata(
                    clientParameters: admission.parameters,
                    serverParameters: .init(nonce: try PublicKey(served.nonce.value), blockhash: try Hash(served.blockhash.value))
                ),
                authority: admission.owner, swapAuthority: admission.swapAuthority, direction: .sell(mint: token),
                amount: admission.parameters.amount.quarks
            )
        case .stablecoin(let destinationOwner):
            guard let served = SwapResponseServerParameters.CoinbaseStableSwapServerParameters(parameters.stablecoin) else {
                throw ScriptedPaymentRefusal(reason: "send parameters do not parse")
            }
            transaction = TransactionBuilder.swapUsdfToUsdc(
                serverParameters: served, authority: admission.owner, swapAuthority: admission.swapAuthority,
                destinationOwner: destinationOwner, amount: admission.parameters.amount.quarks,
                feeAmount: admission.parameters.feeAmount.quarks
            )
        }
        let message = transaction.message.encode()
        guard verify(submit.transactionSignatures[0].value, by: admission.owner, over: message),
              verify(submit.transactionSignatures[1].value, by: admission.swapAuthority, over: message) else {
            throw ScriptedPaymentRefusal(reason: "transaction signatures do not verify")
        }
    }

    /// Records the swap as created. Another call that took the step first makes this one refused.
    func commit(_ admission: ScriptedSwapAdmission) throws {
        try expect(admission.step)
        guard case .swap(let leg) = admission.step else { throw refuse("not a swap") }
        swaps.append(Swap(id: admission.parameters.id.publicKey.data, leg: leg, fundingID: admission.fundingID,
                          metadata: admission.metadata, proof: admission.proof))
        position += 1
    }

    // MARK: - Funding -

    /// Checks a funding `SubmitIntent` against the swap created just before it.
    func admitFunding(_ bytes: [UInt8], owner: PublicKey?) throws -> ScriptedFundingAdmission {
        guard let owner else { throw refuse("no login owner") }
        guard let request = try? Ocp_Transaction_V1_SubmitIntentRequest(serializedBytes: bytes),
              case .submitActions(let submit) = request.request,
              case .sendPublicPayment(let payment) = submit.metadata.type else { throw refuse("not a public payment") }
        guard steps.indices.contains(position), case .funding(let leg) = steps[position], let swap = swaps.last,
              swap.leg == leg, !swap.isFunded, submit.id.value == swap.fundingID else {
            throw refuse("not the funding of the swap just created")
        }
        guard payment.isWithdrawal, !payment.isIndirectSend, submit.metadata.appMetadata.value.isEmpty else {
            throw refuse("not a plain withdrawal")
        }

        let mint: MintMetadata, authority: PublicKey, quarks: UInt64, native: Double
        guard let fx = Decimal(string: fxRate) else { throw refuse("no rate") }
        switch leg {
        case .sale(let index):
            let expected = try self.leg(of: index)
            let token = tokens[expected.token]
            mint = try MintMetadata(Self.mint(token))
            (authority, quarks) = (token.vmAuthority, expected.sale.tokenQuarks)
            let value = ExchangedFiat.compute(onChainAmount: TokenAmount(quarks: quarks, mint: token.mint),
                                              rate: Rate(fx: fx, currency: currency),
                                              supplyQuarks: token.supply).nativeAmount.value
            native = Self.micros(value)
        case .send:
            guard let send = seed.send else { throw refuse("no send") }
            // The app's own USDF metadata, which its session accounts and the shipping send use.
            // The send signs its own quarks in display micros, not the amount entered: the sale's fees come out of it.
            let shown = WithdrawPricing.displayAmount(send.usdfQuarks, at: Rate(fx: fx, currency: currency)).value
            (mint, authority, quarks, native) = (.usdf, .usdcAuthority, send.usdfQuarks, Self.micros(shown))
        }

        var unsigned = submit
        unsigned.clearSignature()
        guard submit.owner.value == owner.data,
              Self.verify(submit.signature.value, by: owner, over: try? unsigned.serializedData()) else {
            throw refuse("owner or SubmitActions signature")
        }
        guard submit.actions.count == 1, submit.actions[0].id == 0,
              case .noPrivacyTransfer(let transfer) = submit.actions[0].type,
              transfer.authority.value == owner.data else { throw refuse("one transfer action by the owner") }
        let source = TimelockDerivedAccounts(owner: owner, mint: mint.address, timeAuthority: authority).vault.publicKey
        guard let vault = mint.timelockSwapAccounts(owner: owner),
              payment.source.value == source.data, transfer.source.value == source.data,
              payment.destination.value == vault.ata.publicKey.data,
              transfer.destination.value == vault.ata.publicKey.data,
              payment.destinationOwner.value == vault.pda.publicKey.data else {
            throw refuse("source, destination or destination owner")
        }
        guard case .clientExchangeData(let exchange) = payment.exchangeData,
              [payment.mint.value, transfer.mint.value, exchange.mint.value].allSatisfy({ $0 == mint.address.data }),
              transfer.amount == quarks, exchange.quarks == quarks else { throw refuse("mint or amount") }
        let rate = exchange.coreMintFiatExchangeRate
        guard rate.exchangeRate.currencyCode.lowercased() == seed.currency.lowercased(),
              rate.exchangeRate.exchangeRate == Double(fxRate),
              let proof = try? rate.serializedData(), servedRates.contains(proof),
              abs(exchange.nativeAmount - native) < 0.000_000_1 else { throw refuse("rate or native amount") }
        if case .sale(let index) = leg {
            let reserve = exchange.launchpadCurrencyReserveState
            guard reserve.reserveState.supplyFromBonding == tokens[try self.leg(of: index).token].supply,
                  reserve.reserveState.mint.value == mint.address.data,
                  let proof = try? reserve.serializedData(), servedReserves.contains(proof) else { throw refuse("reserve state") }
        } else if exchange.hasLaunchpadCurrencyReserveState {
            throw refuse("a send carries no reserve state")
        }
        return ScriptedFundingAdmission(
            step: .funding(leg),
            transfer: ScriptedPaymentAdmission(intentID: submit.id.value, owner: owner, source: source,
                                               destination: vault.ata.publicKey, quarks: quarks, vmAuthority: authority,
                                               mint: mint.address)
        )
    }

    /// The app signs a sale's native amount in display micros, rounded half up.
    private static func micros(_ value: Decimal) -> Double {
        var value = value, rounded = Decimal()
        NSDecimalRound(&rounded, &value, 6, .plain)
        return NSDecimalNumber(decimal: rounded).doubleValue
    }

    /// Moves the money of a funded swap. A sale finalizes here; the send follows the timeline.
    func commit(_ admission: ScriptedFundingAdmission, state: ScriptedState) throws {
        try expect(admission.step)
        guard case .funding(let leg) = admission.step, !swaps.isEmpty else { throw refuse("not a funding") }
        let quarks = admission.transfer.quarks
        switch leg {
        case .sale(let index):
            let (sale, token) = try self.leg(of: index)
            guard tokens[token].held >= quarks, tokens[token].supply >= quarks else { throw refuse("token balance is short") }
            tokens[token].held -= quarks
            tokens[token].supply -= quarks
            state.balance += sale.deliveredUsdfQuarks
        case .send:
            guard state.balance >= quarks else { throw refuse("Dollars balance is short") }
            state.balance -= quarks
        }
        swaps[swaps.count - 1].isFunded = true
        position += 1
        if case .sale = leg { push(try reservesMessage()) }
    }

    // MARK: - Reads -

    /// The swap `GetSwap` names, or nil when this session created none with that id.
    func swap(_ bytes: [UInt8], owner: PublicKey?) throws -> Ocp_Transaction_V1_SwapMetadata? {
        let request = try Ocp_Transaction_V1_GetSwapRequest(serializedBytes: bytes)
        var unsigned = request
        unsigned.clearSignature()
        guard let owner, request.owner.value == owner.data,
              Self.verify(request.signature.value, by: owner, over: try? unsigned.serializedData()) else {
            throw ScriptedViolation(reason: "GetSwap by another owner")
        }
        return swaps.first { $0.id == request.id.value }.map(proto)
    }

    /// Swaps created but not funded, which is all `GetPendingSwaps` lists.
    func pendingSwaps(_ bytes: [UInt8], owner: PublicKey?) throws -> [Ocp_Transaction_V1_SwapMetadata] {
        let request = try Ocp_Transaction_V1_GetPendingSwapsRequest(serializedBytes: bytes)
        var unsigned = request
        unsigned.clearSignature()
        guard let owner, request.owner.value == owner.data,
              Self.verify(request.signature.value, by: owner, over: try? unsigned.serializedData()) else {
            throw ScriptedViolation(reason: "GetPendingSwaps by another owner")
        }
        return swaps.filter { !$0.isFunded }.map(proto)
    }

    /// The login owner's primary vaults that match the request's filter, keyed by vault address.
    ///
    /// Every seeded mint has one, including an empty one. Another owner, a bad signature or a
    /// malformed filter stops the run.
    func accounts(_ bytes: [UInt8], owner: PublicKey?, dollars: UInt64) throws -> [String: Ocp_Account_V1_TokenAccountInfo] {
        let request = try Ocp_Account_V1_GetTokenAccountInfosRequest(serializedBytes: bytes)
        var unsigned = request
        unsigned.clearSignature()
        // Both owners sign the request as it was before either signature was set.
        let namesRequestingOwner = request.hasRequestingOwner || request.hasRequestingOwnerSignature
        if namesRequestingOwner { unsigned.clearRequestingOwnerSignature() }
        let signed = try? unsigned.serializedData()
        guard let owner, request.owner.value == owner.data,
              Self.verify(request.signature.value, by: owner, over: signed) else {
            throw ScriptedViolation(reason: "GetTokenAccountInfos without the login owner's signature")
        }
        if namesRequestingOwner {
            guard request.requestingOwner.value == owner.data,
                  Self.verify(request.requestingOwnerSignature.value, by: owner, over: signed) else {
                throw ScriptedViolation(reason: "GetTokenAccountInfos requested by another owner")
            }
        }

        // Dollars uses the app's own USDF authority, as the send's funding source does.
        let holdings = [(mint: PublicKey.usdf, authority: PublicKey.usdcAuthority, quarks: dollars)]
            + tokens.map { (mint: $0.mint, authority: $0.vmAuthority, quarks: $0.held) }
        let accounts = holdings.map { holding in
            let vault = TimelockDerivedAccounts(owner: owner, mint: holding.mint, timeAuthority: holding.authority).vault.publicKey
            return (vault: vault, info: Ocp_Account_V1_TokenAccountInfo.with {
                $0.address = vault.solanaAccountID
                $0.owner = owner.solanaAccountID
                $0.authority = owner.solanaAccountID
                $0.mint = holding.mint.solanaAccountID
                $0.accountType = .primary
                $0.balanceSource = .cache
                $0.balance = holding.quarks
                $0.managementState = .locked
                $0.blockchainState = .exists
            })
        }

        let matching: [(vault: PublicKey, info: Ocp_Account_V1_TokenAccountInfo)]
        switch request.filter {
        case nil:
            matching = accounts
        case .filterByAccountType(let type)?:
            matching = accounts.filter { $0.info.accountType == type }
        case .filterByTokenAddress(let address)?:
            let address = try Self.filterKey(address)
            matching = accounts.filter { $0.vault == address }
        case .filterByMintAddress(let mint)?:
            let mint = try Self.filterKey(mint)
            matching = accounts.filter { $0.info.mint.value == mint.data }
        }
        return Dictionary(uniqueKeysWithValues: matching.map { ($0.vault.base58, $0.info) })
    }

    private static func filterKey(_ id: Ocp_Common_V1_SolanaAccountId) throws -> PublicKey {
        guard let key = try? PublicKey(id.value) else {
            throw ScriptedViolation(reason: "GetTokenAccountInfos filters by a malformed address")
        }
        return key
    }

    private func proto(_ swap: Swap) -> Ocp_Transaction_V1_SwapMetadata {
        .with {
            $0.verifiedMetadata = swap.metadata
            $0.signature = swap.proof
            switch (swap.isFunded, swap.leg, sendState) {
            case (false, _, _): $0.state = .created
            case (true, .sale, _): $0.state = .finalized
            case (true, .send, .submitting?), (true, .send, nil): $0.state = .submitting
            case (true, .send, .finalized?): $0.state = .finalized
            case (true, .send, .failed?): $0.state = .failed
            }
        }
    }

    /// Whether `signature` is the key's signature over `data`.
    static func verify(_ signature: Data, by key: PublicKey, over data: Data?) -> Bool {
        guard let data, signature.count == 64, let signature = try? Signature(signature) else { return false }
        return key.verify(signature: signature, data: data)
    }

    private func refuse(_ reason: String) -> ScriptedPaymentRefusal {
        ScriptedPaymentRefusal(reason: reason)
    }
}
#endif
