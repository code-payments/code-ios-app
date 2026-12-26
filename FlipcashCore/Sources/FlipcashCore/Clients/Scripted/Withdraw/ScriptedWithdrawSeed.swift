#if DEBUG
import Foundation

/// The default seed of a Withdraw v2 scenario, shared with Android and copied verbatim.
struct ScriptedWithdrawSeed: Decodable {
    struct Token: Decodable {
        let id: String
        let name: String
        let symbol: String
        let decimals: UInt32
        let mint: HexBytes
        let vmAuthority: HexBytes
        let currencyConfig: HexBytes
        let liquidityPool: HexBytes
        let seed: HexBytes
        let authority: HexBytes
        let mintVault: HexBytes
        let coreMintVault: HexBytes
        let tokenQuarks: UInt64
        let supplyQuarks: UInt64
        /// Nil means the house fee.
        let poolSellFeeBps: UInt32?
    }

    struct Destination: Decodable {
        let address: String
        let accountType: String
        let isValid: Bool
        let requiresInitialization: Bool
    }

    struct Sale: Decodable {
        let source: String
        let tokenQuarks: UInt64
        let deliveredUsdfQuarks: UInt64
    }

    struct Send: Decodable {
        /// What leaves Dollars, fee included.
        let usdfQuarks: UInt64
        let feeUsdfQuarks: UInt64
    }

    struct Event: Decodable {
        enum Trigger: String, Decodable { case launch, resume, release }
        enum SendState: String, Decodable { case submitting, finalized, failed }
        enum FlagsResult: String, Decodable { case denied = "DENIED" }

        let on: Trigger
        let sendState: SendState?
        let fxRate: String?
        let withdrawalFeeUsdfQuarks: UInt64?
        let userFlagsResult: FlagsResult?
        let poolSellFeeBps: [String: UInt32]?
    }

    let currency: String
    let fxRate: String
    let amount: String
    let withdrawalFeeUsdfQuarks: UInt64
    let dollarsUsdfQuarks: UInt64
    let vmAuthority: HexBytes
    let tokens: [Token]?
    let destination: Destination
    let sales: [Sale]
    let send: Send?
    let timeline: [Event]

    func event(_ trigger: Event.Trigger) -> Event? {
        timeline.first { $0.on == trigger }
    }
}

extension ScriptedScenario {
    /// The display currency a scripted launch shows balances in: a withdrawal's seed names its own,
    /// and every other scenario is in dollars.
    public var balanceCurrency: CurrencyCode {
        guard WithdrawFeature.ids.contains(id), let seed,
              let decoded = try? JSONDecoder().decode(ScriptedWithdrawSeed.self, from: seed),
              let currency = try? CurrencyCode(currencyCode: decoded.currency) else { return .usd }
        return currency
    }
}
#endif
