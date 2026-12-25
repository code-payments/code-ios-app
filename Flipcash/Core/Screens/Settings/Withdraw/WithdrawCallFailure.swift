//
//  WithdrawCallFailure.swift
//  Flipcash
//

import Foundation
import FlipcashCore
import FlipcashUI

/// What a failed swap call says about the swap: whether it may still move money, and if not,
/// which failure screen fits.
nonisolated enum WithdrawCallFailure: Equatable {

    /// The call may have reached the server, so the swap can still land under its ids.
    case unknown

    /// The server or the client refused the call, so nothing moved. Nil when no screen names the
    /// reason.
    case refused(WithdrawFailureRoute?)

    init(_ error: Error) {
        switch error {
        case let error as ErrorSwap:
            self.init(swap: error)
        case let error as WithdrawTransportError:
            switch error {
            case .rateUnavailable: self = .refused(.rateUnavailable)
            case .quoteChanged: self = .refused(.balanceChanged)
            case .feeChanged: self = .refused(.feeChanged)
            case .conversionsPaused, .accountsUntracked, .saleUnproven: self = .refused(.couldNotComplete)
            case .otherWithdrawalPending, .pendingUnreadable, .signedOut: self = .refused(nil)
            }
        case let error as Session.Error:
            switch error {
            case .verifiedStateStale: self = .refused(.rateUnavailable)
            case .insufficientBalance: self = .refused(.balanceChanged)
            case .cashLinkCreationFailed, .vmMetadataMissing, .mintNotFound, .missingSupply, .invalidAmount:
                self = .refused(nil)
            }
        case let error as IntentWithdrawError:
            switch error {
            case .feeExceedsAmount: self = .refused(.feeExceedsAmount(onlyDone: false))
            }
        default:
            // Deadlines, cancellation, transport errors and anything unrecognized: the request may
            // have been sent.
            self = .unknown
        }
    }

    private init(swap error: ErrorSwap) {
        switch error {
        case .denied(_, let kinds, _):
            self = .refused(kinds.contains(.insufficientSellFee) ? .feeExceedsAmount(onlyDone: false) : nil)
        case .invalidSwap, .signatureError:
            self = .refused(nil)
        case .fundingIntent(let error):
            self.init(funding: error)
        case .grpcStatus, .grpcError, .unknown:
            self = .unknown
        }
    }

    private init(funding error: ErrorSubmitIntent) {
        switch error {
        case .denied, .invalidIntent, .signatureError, .deviceTokenUnavailable:
            self = .refused(nil)
        case .staleState(_, let kinds):
            // An intent that already exists funded the swap on an earlier call.
            self = kinds.contains(.intentAlreadyExists) ? .unknown : .refused(nil)
        case .grpcStatus, .grpcError, .unknown:
            self = .unknown
        }
    }

    /// The failure screen the reason names, or nil.
    var route: WithdrawFailureRoute? {
        switch self {
        case .unknown: nil
        case .refused(let route): route
        }
    }
}

extension DialogItem {

    /// The error dialog for a pending transaction that blocks a withdrawal, on the v2 and the
    /// legacy route.
    static var anotherTransactionIsPending: DialogItem {
        .error(
            title: "Another Transaction Is Pending",
            subtitle: "A pending transaction has to finish before you can make this withdrawal. Try again later."
        )
    }
}
