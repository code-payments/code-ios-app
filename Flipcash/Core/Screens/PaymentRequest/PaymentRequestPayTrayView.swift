//
//  PaymentRequestPayTrayView.swift
//  Flipcash
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import SwiftUI
import PassKit
import Kingfisher
import FlipcashUI
import FlipcashCore

/// The Pay tray's own state: the pages pushed over Pay, and the runs it started.
@MainActor
@Observable
final class PaymentRequestPayTrayModel {
    /// Pay, then Payment Details or Add Money pushed over it.
    let flow = TrayFlow<PaymentRequestPayTrayPage>(root: .pay)
    /// True once a swipe in this tray paid; the tray then reads Paid until it closes.
    var paidBySwipe = false
    /// True while the pay button's top-up, or the pickup as the tray opens, is running.
    var isAdding = false
    /// The failure shake advances once for each credited top-up that did not pay.
    var shakePhase = 0.0
    /// The retry page can appear once the shake finishes or Reduce Motion skips it.
    private(set) var failureFeedbackComplete = false
    private var startedFeedback = false

    /// A cancelled view task also unlocks retry. A reappearance during the same failure
    /// must not replay the notification.
    func failureFeedback(safe: Bool, reduceMotion: Bool, haptic: @MainActor () -> Void = { Haptics.vibrate() }) async {
        guard safe else {
            startedFeedback = false
            failureFeedbackComplete = false
            return
        }
        guard !startedFeedback else { return }
        startedFeedback = true
        haptic()
        if !reduceMotion {
            withAnimation(.paymentFailureShake) { shakePhase += 1 }
            try? await Task.sleep(for: .seconds(Animation.paymentFailureShakeDuration))
        }
        failureFeedbackComplete = true
    }
}

/// The one Pay tray for a group collection (design node 15890:14953, accessibility node
/// 16224:73764): Pay, with Payment Details and Add Money as its pages, then the ring while the
/// payment runs, and Paid or a failure page. Its figures all come from the payment's
/// ``PaymentRequestPayFunding``; the tray computes no money.
struct PaymentRequestPayTrayView: View {

    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(Session.self) private var session
    @Environment(SessionContainer.self) private var sessionContainer
    @Environment(VerificationCoordinator.self) private var verificationCoordinator

    let payment: PaymentRequestPayment
    let payee: ConversationMember?
    let payeeID: UserID
    /// The requester's first name, as "Sam".
    let payeeName: String
    /// The request's amount, two decimals.
    let amount: String
    /// The request's title as typed; `nil` or empty for a DM or an untitled request.
    let title: String?

    @State private var model = PaymentRequestPayTrayModel()
    @State private var verificationViewModel: OnrampVerification?
    /// The request's Deposit USDC screen, opened from Add Money over the tray.
    @State private var deposit: PaymentRequestTrayDeposit?
    /// The menu's coins by currency id: a native menu draws only images already in hand.
    @State private var menuCoins: [String: UIImage] = [:]

    private var isPaid: Bool { model.paidBySwipe || payment.hasPaidFromTopUp }

    /// The page the payment's state puts on top of the tray's own path, if any.
    private var phase: PaymentRequestPayTrayPage? {
        PaymentRequestPayTrayPage.phase(
            isPaid: isPaid,
            isRunning: payment.isRunning,
            topUpStillOnItsWay: payment.topUpStillOnItsWay,
            topUpSafe: payment.topUpSafe,
            failureFeedbackComplete: model.failureFeedbackComplete
        )
    }

    /// The page on screen: what the payment's state puts on top, else the tray's own path.
    private var shown: PaymentRequestPayTrayPage {
        phase ?? model.flow.current
    }

    private var funding: PaymentRequestPayFunding? { payment.payFunding }

    private var content: PaymentRequestPayTrayContent {
        .make(
            payee: payeeName,
            amount: amount,
            title: title,
            funding: funding,
            offersRail: payment.offersOnramp,
            isOverLimit: payment.exceedsKnownSendLimit
        )
    }

    var body: some View {
        TrayStack(
            flow: model.flow,
            icon: { _ in nil },
            headerTitle: { _ in shown == .paymentDetails ? String(localized: "Payment Details") : nil },
            actions: { _ in actions(for: shown) },
            page: { _ in page(for: shown) }
        )
        // A phase taking the page resizes the tray and crossfades the pages, as a pushed page does.
        .animation(.spring(duration: 0.35, bounce: 0), value: shown)
        // "Paying Sam" and "Paid" show no X, even after the payment stops running.
        .transformEnvironment(\.trayIsDismissable) { dismissable in
            if shown.holdsTray { dismissable = false }
        }
        // A phase takes over from whatever page is open, so Pay is the only page under it and the
        // header has no back control.
        .onChange(of: phase != nil) { _, taken in
            guard taken else { return }
            while model.flow.canGoBack { model.flow.back() }
        }
        // A top-up an earlier attempt ordered is waited on and paid from as the tray opens, with no
        // second order; it also ends a "Paying" the tray opened on when there's nothing to pick up.
        .task {
            await runTopUp { await payment.resumePendingTopUp() }
        }
        .sheet(item: $verificationViewModel.cancellingOnDismiss()) { vm in
            VerifyInfoScreen(viewModel: vm)
        }
        // Today's Deposit USDC screen for the request, with its shortfall quote, requote and
        // receipt; its back and Put in Wallet return to the tray as it was left (R17).
        .sheet(item: $deposit) { opened in
            NavigationStack {
                UsdcDepositScreen.owner(sessionContainer, deposit: opened.deposit) { [payment] held in
                    await payment.refreshedDepositQuote(after: held)
                }
            }
        }
        .onChange(of: shown, initial: true) { _, page in
            guard let words = page.announcement(payee: payeeName) else { return }
            var announcement = AttributedString(words)
            // Paid interrupts whatever is still being read, such as "Paying Sam".
            if page == .paid { announcement.accessibilitySpeechAnnouncementPriority = .high }
            AccessibilityNotification.Announcement(announcement).post()
        }
        .sensoryFeedback(.success, trigger: isPaid) { _, paid in paid }
        .task(id: payment.topUpSafe) {
            await model.failureFeedback(safe: payment.topUpSafe != nil, reduceMotion: reduceMotion)
        }
        // Paid holds for 500 ms, then the tray closes into the ticket.
        .task(id: isPaid) {
            guard isPaid else { return }
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            dismiss()
        }
        .interactiveDismissDisabled(payment.blocksDismiss || payment.isRunning || shown.holdsTray)
    }

    // MARK: - Pages -

    @ViewBuilder
    private func page(for page: PaymentRequestPayTrayPage) -> some View {
        switch page {
        case .pay:
            payPage
        case .paymentDetails:
            TrayPage {
                if let sheet = payment.fundingSheet {
                    CollectionPaymentDetailsView(
                        content: sheet,
                        payee: payeeName,
                        imageURL: payment.currencyImageURL,
                        onBack: nil
                    )
                }
            }
        case .addMoney:
            addMoneyPage
        case .finishing, .paid:
            // One branch for both, so the ring keeps its identity: it closes green and the check
            // springs in place, rather than a new ring replacing the spinning one.
            let isPaid = page == .paid
            TrayPage(
                title: isPaid ? String(localized: "Paid") : String(localized: "Paying \(payeeName)"),
                message: isPaid ? String(localized: "Payment sent") : String(localized: "Usually a few seconds")
            ) {
                PaymentRequestPayRing(userID: payeeID, member: payee, isPaid: isPaid)
            }
            .paymentFailureShake(phase: model.shakePhase)
        case .topUpPending(let topUp):
            TrayPage(
                title: String(localized: "Your \(topUp) is still on its way"),
                message: String(localized: "You won’t be charged again.")
            )
        case .retry(let topUp, let currencyName):
            TrayPage(
                title: String(localized: "Your \(topUp) is safe in your \(currencyName)"),
                message: String(localized: "\(payeeName) wasn’t paid. Swipe to try again.")
            )
        }
    }

    private var payPage: some View {
        let content = content
        return TrayPage(title: content.title) {
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(content.amount)
                        .font(.appDisplayMedium)
                        .foregroundStyle(Color.textMain)
                        .lineLimit(1)
                        .minimumScaleFactor(0.4)
                        .accessibilityLabel(spokenAmount ?? content.amount)
                    // The note leading and the pill trailing, on one row (node 16224:72062).
                    if content.note != nil || content.pill != nil {
                        HStack(alignment: .center, spacing: 12) {
                            if let note = content.note {
                                noteView(note)
                            }
                            Spacer(minLength: 0)
                            if let pill = content.pill {
                                currencyMenu(pill: pill, rows: content.currencies)
                            }
                        }
                    }
                }
                if let line = content.funding {
                    Button {
                        model.flow.push(.paymentDetails)
                    } label: {
                        HStack(alignment: .lastTextBaseline, spacing: 4) {
                            Text(line.lines.joined(separator: "\n"))
                                .font(.appTextMedium)
                                .multilineTextAlignment(.leading)
                            Image.system(.info)
                        }
                        .foregroundStyle(Color.textSecondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(String(localized: "\(line.accessibilityLabel) Payment details"))
                }
                if content.slot == .payButton {
                    PayWithApplePayButton(.plain) { addAndPay() }
                        .frame(height: 50)
                        .disabled(model.isAdding)
                        .accessibilityHint(funding.flatMap { PaymentRequestPaySpoken.payButtonHint($0, payee: payeeName) } ?? "")
                        .padding(.top, 12)
                }
            }
        }
    }

    private var spokenAmount: String? {
        funding.flatMap { PaymentRequestPaySpoken.money(micros: $0.plan.amountMicros, currency: $0.currency) }
    }

    private func noteView(_ note: PaymentRequestPayTrayNote) -> some View {
        let text = PaymentRequestPayTrayContent.noteText(note)
        let spoken: String? = switch note {
        case .short:            funding.flatMap(PaymentRequestPaySpoken.short)
        case .title, .overLimit: nil
        }
        let color: Color = switch note {
        case .title:            .textSecondary
        case .short, .overLimit: .textError
        }
        return Text(text)
            .font(AppFont.default(size: 17, weight: .medium))
            .foregroundStyle(color)
            .accessibilityLabel(spoken ?? text)
    }

    /// The pill and the menu it opens, headed "Pay Sam In" (node 16224:72366): one row per currency,
    /// its balance and what paying in it costs under its name, its coin trailing, and a check on the
    /// paying one. A pick reruns the plan and buys nothing.
    private func currencyMenu(pill: String, rows: [PaymentRequestPayCurrencyRow]) -> some View {
        let payingID = rows.first(where: \.isSelected)?.id
        return Menu {
            Section(String(localized: "Pay \(payeeName) In")) {
                ForEach(rows) { row in
                    // A toggle, not a button: its check sits beside the title and subtitle, where a
                    // Label's icon takes the subtitle's place.
                    Toggle(isOn: Binding(
                        get: { row.isSelected },
                        set: { _ in payment.pickCurrency(row.id) }
                    )) {
                        Text(row.name)
                        Text(row.detail)
                        if let coin = menuCoins[row.id] {
                            Image(uiImage: coin)
                        }
                    }
                }
            }
        } label: {
            HStack(spacing: 5) {
                if let payingID {
                    TokenIcon(url: payment.currencyImageURL(payingID), monogramID: payingID, size: 18)
                        .accessibilityHidden(true)
                }
                Text(pill)
                    .font(AppFont.default(size: 16, weight: .semibold))
                    .foregroundStyle(Color.textMain)
                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .frame(width: 12, height: 12)
                    .foregroundStyle(Color.textSecondary)
                    .accessibilityHidden(true)
            }
            .padding(EdgeInsets(top: 4, leading: payingID == nil ? 9 : 5, bottom: 4, trailing: 9))
            .background(Capsule().fill(Color(uiColor: .secondarySystemFill)))
        }
        .menuOrder(.fixed)
        .task(id: rows.map(\.id)) {
            menuCoins = await PaymentRequestMenuCoins.load(rows.map { ($0.id, payment.currencyImageURL($0.id)) })
        }
    }

    private var addMoneyPage: some View {
        let shortfall = funding.map { f in
            CollectionFundingDisplay.amountText(
                micros: Self.roundedUpToMinorUnit(f.plan.shortfallMicros, currency: f.currency),
                currency: f.currency
            )
        }
        let anotherWay = payment.payAnotherWay()
        return TrayPage(
            title: String(localized: "Add Money"),
            message: shortfall.map { String(localized: "You need \($0) more to pay \(payeeName).") }
        ) {
            VStack(spacing: 8) {
                TrayOptionRow(
                    String(localized: "Deposit USDC"),
                    subtitle: String(localized: "From a wallet or exchange"),
                    icon: .arrowDown
                ) {
                    openDeposit()
                }
                if let anotherWay {
                    TrayOptionRow(
                        String(localized: "Pay \(payeeName) Another Way"),
                        subtitle: String(localized: "Message \(payeeName) privately to arrange it"),
                        icon: .chatBubbles,
                        action: anotherWay
                    )
                }
            }
        }
    }

    // MARK: - Actions -

    private func actions(for page: PaymentRequestPayTrayPage) -> [TrayAction] {
        switch page {
        case .pay:
            return slotActions(content.slot)
        case .retry:
            return [swipeToPay]
        case .topUpPending:
            return [TrayAction(String(localized: "Try Again")) { tryAgain() }]
        case .paymentDetails, .addMoney, .finishing, .paid:
            return []
        }
    }

    private func slotActions(_ slot: PaymentRequestPayTraySlot) -> [TrayAction] {
        switch slot {
        case .swipeToPay:
            return [swipeToPay]
        case .payButton:
            // The platform pay button sits in the page; its sheet is the confirmation.
            return []
        case .addMoney:
            return [TrayAction(String(localized: "Add Money")) { model.flow.push(.addMoney) }]
        case .payAnotherWay:
            guard let open = payment.payAnotherWay() else { return [] }
            return [TrayAction(String(localized: "Pay \(payeeName) Another Way"), action: open)]
        case .tryAgain:
            return [TrayAction(String(localized: "Try Again")) { tryAgain() }]
        }
    }

    /// Swipe to Pay: the ring takes the page while the payment runs, and Paid follows a success.
    private var swipeToPay: TrayAction {
        TrayAction(
            swipe: String(localized: "Swipe to Pay"),
            accessibilityLabel: funding.flatMap { PaymentRequestPaySpoken.swipe($0, payee: payeeName) }
        ) { [payment, model] in
            payment.clearTopUpNotices()
            switch await payment.submit() {
            case .success:
                model.paidBySwipe = true
            case .failed, .short:
                // A short plan redraws Pay on its short state; a failure keeps its dialog.
                throw PaymentRequestPayTrayFailure()
            }
        }
    }

    /// Deposit USDC on Add Money: quotes the shortfall as the Request screen's deposit does and opens
    /// that screen over the tray. With no deposit to offer, the currency's own deposit screen opens.
    private func openDeposit() {
        Task {
            let quote = await payment.depositQuote()
            if let offer = payment.depositOffer(for: quote) {
                deposit = PaymentRequestTrayDeposit(deposit: offer)
            } else {
                payment.depositMint = .usdf
            }
        }
    }

    /// Try Again on "still on its way": checks for the top-up again and never orders a second.
    private func tryAgain() {
        payment.clearTopUpNotices()
        Task { await runTopUp { await payment.resumePendingTopUp() } }
    }

    /// The platform pay button: verifies the contact Coinbase needs if it isn't yet, then adds the
    /// plan's top-up and pays.
    private func addAndPay() {
        guard !model.isAdding, let topUp = funding?.plan.topUpMicros, topUp > 0 else { return }
        verificationCoordinator.runGated(for: session, bind: { verificationViewModel = $0 }) {
            Task { await runTopUp { await payment.addAndPay(topUpMicros: topUp) } }
        }
    }

    private func runTopUp(_ run: () async -> PaymentRequestPayment.Outcome?) async {
        guard !model.isAdding else { return }
        model.isAdding = true
        defer { model.isAdding = false }
        _ = await run()
    }

    /// `micros` rounded up to the currency's smallest unit, so "You need $7.90 more" never reads
    /// below the shortfall.
    static func roundedUpToMinorUnit(_ micros: Int64, currency: CurrencyCode) -> Int64 {
        var unit: Int64 = 1_000_000
        for _ in 0..<max(0, min(6, currency.maximumFractionDigits)) { unit /= 10 }
        guard micros > 0 else { return 0 }
        return (micros + unit - 1) / unit * unit
    }
}

/// The request deposit the tray's Add Money opened; a fresh identity per tap.
private struct PaymentRequestTrayDeposit: Identifiable {
    let id = UUID()
    let deposit: RequestDeposit
}

/// A swipe whose payment didn't go through; the swipe resets.
private struct PaymentRequestPayTrayFailure: Error {}

// MARK: - Ring -

/// The requester's avatar inside a 104 pt ring: one rotating 3 pt arc while the payment runs,
/// closed in green with a check badge once it's paid.
struct PaymentRequestPayRing: View {

    let userID: UserID
    let member: ConversationMember?
    let isPaid: Bool

    @State private var isSpinning = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            Circle()
                .stroke(Color.textMain.opacity(0.1), lineWidth: 3)
            Circle()
                .trim(from: 0, to: isPaid ? 1 : 0.25)
                .stroke(isPaid ? Color.textSuccess : Color.textMain, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                .rotationEffect(.degrees(isSpinning && !isPaid ? 360 : 0))
                .animation(
                    isPaid || reduceMotion ? .default : .linear(duration: 1).repeatForever(autoreverses: false),
                    value: isSpinning
                )
                .animation(.spring(duration: 0.4), value: isPaid)
            PaymentRequestAvatar(userID: userID, member: member, size: 84)
            if isPaid {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 28, weight: .bold))
                    .foregroundStyle(Color.textSuccess, Color.textAction)
                    .offset(x: 34, y: 34)
                    .transition(.scale.combined(with: .opacity))
            }
        }
        .frame(width: 104, height: 104)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 16)
        .animation(.spring(duration: 0.35, bounce: 0.4), value: isPaid)
        .onAppear { isSpinning = true }
        .accessibilityHidden(true)
    }
}

/// The Pay tray menu's coins, made ahead as 24 pt circles: a native menu shows an image only once
/// it is loaded, and draws it at its own size.
enum PaymentRequestMenuCoins {

    static let size: CGFloat = 24

    /// A coin for each currency id with an image URL that loads; the others get none.
    @MainActor
    static func load(_ currencies: [(id: String, url: URL?)]) async -> [String: UIImage] {
        var coins: [String: UIImage] = [:]
        for currency in currencies {
            guard let url = currency.url,
                  let image = try? await KingfisherManager.shared.retrieveImage(with: url).image else { continue }
            coins[currency.id] = circle(image)
        }
        return coins
    }

    private static func circle(_ image: UIImage) -> UIImage {
        let rect = CGRect(x: 0, y: 0, width: size, height: size)
        return UIGraphicsImageRenderer(size: rect.size).image { _ in
            UIBezierPath(ovalIn: rect).addClip()
            image.draw(in: rect)
        }
        .withRenderingMode(.alwaysOriginal)
    }
}
