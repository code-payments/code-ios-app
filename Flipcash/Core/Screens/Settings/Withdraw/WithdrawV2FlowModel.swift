//
//  WithdrawV2FlowModel.swift
//  Flipcash
//

import Foundation
import Observation
import FlipcashCore

/// The Withdraw v2 stack: owns every screen's model and the path, so the amount screen exists from
/// the first frame and the amount and address survive a trip back.
@MainActor
@Observable
final class WithdrawV2FlowModel {

    enum Step: Hashable {
        case address
        case review
        case breakdown
        case receipt
    }

    var path: [Step] = []
    private(set) var addressModel: WithdrawAddressEntryModel?
    private(set) var reviewModel: WithdrawReviewModel?

    /// Whether the address step's Next is fetching the funds Review will open with.
    private(set) var isOpeningReview = false

    @ObservationIgnored let refresh: WithdrawQuoteRefresh?
    let submission: WithdrawSubmissionModel
    @ObservationIgnored private(set) var amountModel: WithdrawAmountEntryModel!

    @ObservationIgnored private let checker: WithdrawAddressChecker
    @ObservationIgnored private let onSubmit: @MainActor (WithdrawReviewedTerms, PublicKey) async throws -> Void

    /// - Parameters:
    ///   - refresh: How fresh funds are loaded, or nil to plan from `funds` throughout.
    ///   - submission: Runs the swipe and says what shows after it.
    ///   - onSubmit: Gets a completed swipe in place of `submission`, for the sandbox.
    ///   - onExit: Returns to the page that opened the flow.
    init(
        funds: WithdrawEntryFunds,
        checker: @escaping WithdrawAddressChecker,
        refresh: WithdrawQuoteRefresh?,
        submission: WithdrawSubmissionModel,
        onSubmit: (@MainActor (WithdrawReviewedTerms, PublicKey) async throws -> Void)? = nil,
        onExit: @escaping @MainActor () -> Void
    ) {
        self.checker = checker
        self.refresh = refresh
        self.submission = submission
        self.onSubmit = onSubmit ?? { [submission] in try await submission.submit(terms: $0, address: $1) }
        amountModel = WithdrawAmountEntryModel(funds: funds) { [weak self] in self?.openAddress(amountMicros: $0) }

        submission.onExit = onExit
        submission.onReceipt = { [weak self] in self?.path.append(.receipt) }
        submission.onRequote = { [weak self] in await self?.requote() }
        submission.onFeeChanged = { [weak self] in self?.reviewModel?.requireFreshTerms() }
        submission.onRefreshTerms = { [weak self] in await self?.refreshChangedTerms() }
        submission.onReloadBalance = { [weak self] in await self?.reloadBalance() }
        submission.onChangeAmount = { [weak self] in self?.path.removeAll() }
    }

    // MARK: - Steps -

    private func openAddress(amountMicros: Int64) {
        if let addressModel {
            addressModel.update(amountMicros: amountMicros, funds: amountModel.funds)
        } else {
            addressModel = WithdrawAddressEntryModel(
                amountMicros: amountMicros,
                funds: amountModel.funds,
                checker: checker,
                onReview: { [weak self] amount, address in
                    guard let self else { return }
                    Task { await self.openReview(amountMicros: amount, address: address) }
                },
                onChangeAmount: { [weak self] in self?.path.removeAll() }
            )
        }
        path.append(.address)
    }

    /// Fetches the funds again and opens Review planned on them, or shows why it can't. Submits
    /// nothing, and drops the answer when the user left the step or changed the address meanwhile.
    func openReview(amountMicros: Int64, address: PublicKey) async {
        guard !isOpeningReview, path.last == .address else { return }
        guard let refresh, submission.isLive else {
            pushReview(amountMicros: amountMicros, address: address, funds: amountModel.funds)
            return
        }
        isOpeningReview = true
        let route = await planReview(amountMicros: amountMicros, address: address, load: refresh.load)
        isOpeningReview = false
        if let route { submission.present(refusal: route) }
    }

    /// Opens Review on `load`'s funds, or returns why it can't.
    private func planReview(
        amountMicros: Int64,
        address: PublicKey,
        load: @MainActor () async throws -> WithdrawEntryFunds
    ) async -> WithdrawFailureRoute? {
        let entered = addressModel?.address
        let noted = submission.keptNote
        let fresh = try? await load()
        guard path.last == .address, addressModel?.address == entered else { return nil }
        guard let fresh else { return .rateUnavailable }
        adopt(fresh)
        if let refusal = WithdrawReviewModel.refusal(amountMicros: amountMicros, funds: fresh) { return refusal }
        pushReview(amountMicros: amountMicros, address: address, funds: fresh, noted: noted)
        return nil
    }

    private func pushReview(
        amountMicros: Int64,
        address: PublicKey,
        funds: WithdrawEntryFunds,
        noted: WithdrawInterruptedSwipe.Noted? = nil
    ) {
        reviewModel = WithdrawReviewModel(
            amountMicros: amountMicros,
            address: address,
            funds: funds,
            noted: noted,
            keptNote: { [submission] in submission.keptNote },
            onRefused: { [submission] in submission.present(refusal: $0) },
            onSubmit: onSubmit
        )
        path.append(.review)
    }

    /// Opens the Breakdown, unless a swipe is running.
    func showBreakdown() {
        guard reviewModel?.card == .mixed, !submission.isBusy else { return }
        path.append(.breakdown)
    }

    // MARK: - Trays -

    /// The 2.10 tray's message for the amount on screen and `refusedFee`, or the fee on screen when
    /// that is nil.
    func feeMessage(refusedFee: String?) -> String {
        let model = reviewModel
        let amount = path.contains(.review) ? model?.amountText : nil
        let fee = path.contains(.review) ? model?.feeText : nil
        return WithdrawAddressEntryModel.feeTrayMessage(
            fee: refusedFee ?? fee ?? amountModel.funds.feeText,
            amount: amount ?? amountModel.funds.text(micros: addressModel?.amountMicros ?? amountModel.amountMicros)
        )
    }

    private func requote() async -> WithdrawFailureRoute? {
        guard let refresh else { return nil }
        if path.contains(.review) { return await refreshReviewTerms() }
        guard let addressModel, let address = addressModel.checkedKey else { return nil }
        return await planReview(amountMicros: addressModel.amountMicros, address: address, load: refresh.load)
    }

    /// Loads the terms of the Review on screen after a changed fee, returning why they can't be sent,
    /// or nil. Does nothing once they are fresh, because planning again would compare the new estimate
    /// with itself and drop 3.5c's Accept.
    private func refreshChangedTerms() async -> WithdrawFailureRoute? {
        guard let reviewModel, reviewModel.needsFreshTerms else { return nil }
        return await refreshReviewTerms()
    }

    /// Loads the terms of the Review on screen again, returning why they can't be sent, or nil. Does
    /// nothing once the user left it.
    private func refreshReviewTerms() async -> WithdrawFailureRoute? {
        guard let refresh, path.contains(.review), let reviewModel else { return nil }
        await reviewModel.requote(load: refresh.load)
        guard path.contains(.review), self.reviewModel === reviewModel else { return nil }
        if reviewModel.refusal == nil { adopt(reviewModel.funds) }
        return reviewModel.refusal
    }

    /// Fetches the balance again. The last known one stays when that fails, and Review fetches its
    /// own before anything can be sent.
    private func reloadBalance() async {
        guard let refresh, let fresh = try? await refresh.load() else { return }
        adopt(fresh)
    }

    private func adopt(_ funds: WithdrawEntryFunds) {
        amountModel.update(funds: funds)
        if let addressModel {
            addressModel.update(amountMicros: addressModel.amountMicros, funds: funds)
        }
    }
}
