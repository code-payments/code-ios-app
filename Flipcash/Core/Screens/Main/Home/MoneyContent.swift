//
//  MoneyContent.swift
//  Flipcash
//

import Foundation
import FlipcashCore
import FlipcashStore

/// The Money screen's fixed copy (node 13729:744).
enum MoneyHeaderContent {
    static let title = String(localized: "Money", comment: "Money tab title")
    static let addMoneyTitle = String(localized: "Add Money", comment: "Money tab button")
    static let withdrawTitle = String(localized: "Withdraw", comment: "Money tab button")
    static let recentActivityTitle = String(localized: "Recent Activity", comment: "Money tab section header")
    static let seeMoreTitle = String(localized: "See More", comment: "Money tab button under recent activity that opens the full activity list")
    static let seeMoreAccessibilityLabel = String(localized: "See all activity", comment: "Money tab: VoiceOver label for the See More button under recent activity")

    /// The line under the balance that opens the currencies held: "2 currencies",
    /// "54 currencies". Nil with none or one held, where there is nothing to list.
    static func currencyCountText(_ count: Int) -> String? {
        guard count > 1 else { return nil }
        return String(localized: "\(count) currencies", comment: "Money tab: number of currencies held, shown when more than one is held")
    }
}

/// What a control on the Money screen does, as a router call. Each one goes
/// where the matching control on the wallet went before the Money screen.
enum MoneyAction {
    /// The avatar: You, as tapping the You tab would.
    case profile
    /// Add Money: Deposit USDC directly when the Coinbase onramp isn't offered, otherwise
    /// the Add Money sheet the wallet's Add Money opens (Q5).
    case addMoney(onrampOffered: Bool)
    /// "N currencies": the currencies held.
    case currencies

    func perform(on router: AppRouter) {
        switch self {
        case .profile:
            router.showOwnTipCard()
        case .addMoney(let onrampOffered):
            if onrampOffered {
                router.presentAddMoney(.general, source: .balance)
            } else {
                Analytics.addMoneyOpened(source: .balance)
                router.push(.moneyDeposit)
            }
        case .currencies:
            router.push(.walletCurrencies)
        }
    }
}

/// What Withdraw does with the account balance, from Money or Dollars.
enum MoneyWithdraw: Equatable {
    /// Nothing to spend, so the button is disabled (1.1a).
    case disabled
    /// The balance can't cover the flat fee, so a tap offers Add Money (1.1b).
    case belowFee(feeText: String)
    /// A tap opens amount entry (1.2).
    case amount

    /// Both Dollar mints share the account's Withdraw v2 flow, including restored routes.
    static func handles(_ mint: PublicKey?) -> Bool {
        mint == .usdf || mint == .usdc
    }

    /// - Parameter conversions: While paused, only Dollars count, as in the flow itself.
    @MainActor
    init(session: Session, ratesController: RatesController, conversions: WithdrawConversions) {
        guard let funds = WithdrawEntryFunds.current(session: session, ratesController: ratesController)?
            .spendable(under: conversions) else {
            // The rate or the fee isn't known yet. The flow loads both, or says it can't.
            let holdsFunds = session.balances.contains {
                $0.quarks > 0 && ($0.mint == .usdf || conversions == .available)
            }
            self = holdsFunds ? .amount : .disabled
            return
        }
        switch funds.moneyState {
        case .zero: self = .disabled
        case .atOrBelowFee: self = .belowFee(feeText: funds.feeText)
        case .spendable: self = .amount
        }
    }
}

/// One Add Money tap on the Money screen: waits out a still-loading onramp, then routes by the
/// settled answer. A tap while an earlier one is still resolving does nothing, so a double tap
/// can't stack two Add Money sheets or push Deposit USDC twice.
@MainActor
final class AddMoneyTap {
    private var isResolving = false

    /// Resolves the onramp, then routes through `route` with whether it is offered. Returns
    /// whether this tap was taken; false when another tap was still resolving.
    @discardableResult
    func tap(
        settle: () async -> Bool,
        onrampOffered: () -> Bool,
        route: (MoneyAction) -> Void
    ) async -> Bool {
        guard !isResolving else { return false }
        isResolving = true
        defer { isResolving = false }

        _ = await settle()
        route(.addMoney(onrampOffered: onrampOffered()))
        return true
    }
}
