#if DEBUG
import Foundation
import FlipcashAPI
import SwiftProtobuf

/// Serves one Withdraw v2 scenario: its wallet, prices, fees, destination check and money calls.
struct WithdrawFeature: ScriptedFeature {
    /// Scenarios that change a fee on release. They move no money and log one Release marker.
    static let feeIDs: Set = [
        "withdraw-flat-fee-changed", "withdraw-flat-fee-unavailable", "withdraw-pool-fee-changed",
    ]
    /// Scenarios that need a real process restart, which this harness can't do yet. They serve the
    /// run up to the restart and never log Resume, so the call-log check fails until one happens.
    static let restartIDs: Set = [
        "withdraw-restart-failed", "withdraw-restart-failed-converted",
        "withdraw-restart-success", "withdraw-restart-success-converted",
    ]
    /// Every scenario this feature serves, by exact id.
    static let ids: Set = feeIDs.union(restartIDs).union([
        "withdraw-changed-terms", "withdraw-dollars", "withdraw-mixed", "withdraw-pending", "withdraw-two-sales",
    ])

    static let resumeMarker = "scripted.session/Resume"
    static let userFlags = "flipcash.account.v1.Account/GetUserFlags"

    let id: String

    func register(_ calls: inout ScriptedCalls) throws {
        // Decoded directly: a fee scenario's `send` is null, which `ScriptedObject` refuses.
        let seed = try JSONDecoder().decode(ScriptedWithdrawSeed.self, from: calls.seed)
        guard Self.ids.contains(id), Self.feeIDs.contains(id) == (seed.send == nil),
              seed.send != nil || seed.sales.isEmpty,
              Self.restartIDs.contains(id) == (seed.event(.resume) != nil) else {
            throw ScriptedScenarioError.invalid("the withdrawal seed does not fit \(id)")
        }
        let hold = try ScriptedPayingHold()
        let ledger = try ScriptedWithdrawLedger(seed: seed, logsRelease: Self.feeIDs.contains(id)) { await hold.wait() }
        calls.state.withdraw = ledger
        calls.state.balance = seed.dollarsUsdfQuarks

        registerMoney(&calls, seed: seed)
        registerReads(&calls, ledger: ledger)
    }

    /// The aliases and markers exist only in the scenario and the log. A request that names one
    /// directly stops the run.
    private func registerMoney(_ calls: inout ScriptedCalls, seed: ScriptedWithdrawSeed) {
        let refusal = { (name: String) -> ScriptedCalls.Builder in
            { _ in throw ScriptedViolation(reason: "\(name) is a log name, not a method") }
        }
        var money: [(name: String, count: Int)] = []
        if !seed.sales.isEmpty {
            money += [ScriptedWithdrawConversation.sale, ScriptedWithdrawConversation.saleFunding].map { ($0, seed.sales.count) }
        }
        if seed.send != nil {
            money += [ScriptedWithdrawConversation.send, ScriptedWithdrawConversation.sendFunding].map { ($0, 1) }
        }
        for (name, count) in money { calls.reply(name, count: count, refusal(name)) }

        var markers: [String] = []
        if Self.feeIDs.contains(id) { markers.append(ScriptedWithdrawLedger.releaseMarker) }
        if Self.restartIDs.contains(id) { markers.append(Self.resumeMarker) }
        for name in markers { calls.reply(name, refusal(name)) }
    }

    private func registerReads(_ calls: inout ScriptedCalls, ledger: ScriptedWithdrawLedger) {
        calls.hold("ocp.currency.v1.Currency/StreamLiveMintData")

        calls.reply(Self.userFlags) { call in
            let request = try Flipcash_Account_V1_GetUserFlagsRequest(serializedBytes: call.request)
            guard request.userID.value == call.state.account.userId.data else {
                throw ScriptedViolation(reason: "GetUserFlags for another user")
            }
            var unsigned = request
            unsigned.clearAuth()
            guard let owner = call.state.payment.owner, request.auth.keyPair.pubKey.value == owner.data,
                  ScriptedWithdrawLedger.verify(request.auth.keyPair.signature.value, by: owner,
                                                over: try? unsigned.serializedData()) else {
                throw ScriptedViolation(reason: "GetUserFlags without the login owner's signature")
            }
            return try Flipcash_Account_V1_GetUserFlagsResponse.with {
                guard !ledger.deniesUserFlags else {
                    $0.result = .denied
                    return
                }
                $0.result = .ok
                $0.userFlags.isRegisteredAccount = true
                $0.userFlags.withdrawalFeeAmount = ledger.withdrawalFee
            }.serializedBytes()
        }

        calls.reply("ocp.account.v1.Account/GetTokenAccountInfos") { call in
            let owner = try Ocp_Account_V1_GetTokenAccountInfosRequest(serializedBytes: call.request).owner
            let holdings = [(PublicKey.usdf, call.state.balance)] + ledger.tokens.map { ($0.mint, $0.held) }
            return try Ocp_Account_V1_GetTokenAccountInfosResponse.with {
                $0.result = .ok
                for (mint, quarks) in holdings {
                    $0.tokenAccountInfos[mint.base58] = .with {
                        $0.address = owner
                        $0.owner = owner
                        $0.authority = owner
                        $0.mint = mint.solanaAccountID
                        $0.accountType = .primary
                        $0.balanceSource = .blockchain
                        $0.balance = quarks
                    }
                }
            }.serializedBytes()
        }

        calls.reply("ocp.currency.v1.Currency/GetMints") { call in
            _ = try Ocp_Currency_V1_GetMintsRequest(serializedBytes: call.request)
            let mints = try ledger.mints()
            return try Ocp_Currency_V1_GetMintsResponse.with {
                $0.result = .ok
                $0.metadataByAddress = mints
            }.serializedBytes()
        }

        calls.reply("ocp.transaction.v1.Transaction/CanWithdrawToAccount") { call in
            let request = try Ocp_Transaction_V1_CanWithdrawToAccountRequest(serializedBytes: call.request)
            guard request.account.value == ledger.destination.data,
                  [PublicKey.usdf.data, PublicKey.usdc.data].contains(request.mint.value) else {
                throw ScriptedViolation(reason: "destination check for another address or mint")
            }
            return try Ocp_Transaction_V1_CanWithdrawToAccountResponse.with {
                $0.isValidPaymentDestination = ledger.seed.destination.isValid
                $0.accountType = .ownerAccount
                $0.requiresInitialization = ledger.seed.destination.requiresInitialization
            }.serializedBytes()
        }

        calls.reply("ocp.transaction.v1.Transaction/GetPendingSwaps") { call in
            let swaps = try ledger.pendingSwaps(call.request, owner: call.state.payment.owner)
            return try Ocp_Transaction_V1_GetPendingSwapsResponse.with {
                $0.result = swaps.isEmpty ? .notFound : .ok
                $0.swaps = swaps
            }.serializedBytes()
        }

        guard ledger.seed.send != nil else { return }
        calls.reply("ocp.transaction.v1.Transaction/GetSwap") { call in
            let swap = try ledger.swap(call.request, owner: call.state.payment.owner)
            return try Ocp_Transaction_V1_GetSwapResponse.with {
                $0.result = swap == nil ? .notFound : .ok
                if let swap { $0.swap = swap }
            }.serializedBytes()
        }
    }
}
#endif
