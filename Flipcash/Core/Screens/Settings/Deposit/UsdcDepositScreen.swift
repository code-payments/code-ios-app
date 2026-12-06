//
//  UsdcDepositScreen.swift
//  Flipcash
//

import SwiftUI
import FlipcashUI
import FlipcashCore

/// What a Deposit USDC screen is for, which sets its card and its way back.
enum UsdcDepositPurpose: Equatable {
    /// Paying a request the balances can't cover: the card shows the suggested deposit and the way
    /// back returns to the request (1.3). With no suggestion no quote could be made, so there is no
    /// card.
    case request(UsdcDepositSuggestion?, currency: CurrencyCode)
    /// Adding money from the Money tab: no card, and the way back returns to Money (5.2).
    case money
}

/// Where a Deposit USDC screen is in waiting for the deposit it asked for.
enum UsdcDepositStatus: Equatable {
    /// The address has not been copied.
    case idle
    /// The address was copied and the deposit has not arrived.
    case waiting
    /// The deposit arrived but could not be restated for the bill; a tap retries.
    case notDelivered
    /// A retry is running; the row dims and ignores taps until it ends.
    case retrying
}

/// Deposit USDC on the group-money redesign: how to send USDC on Solana to the owner's deposit
/// address, and, once the address is copied, that the app is waiting for it (1.3, 1.4, 5.2, 5.3).
struct UsdcDepositScreen: View {

    @Environment(\.dismiss) private var dismiss

    private let address: String
    private let purpose: UsdcDepositPurpose
    private let status: UsdcDepositStatus
    private let onCopy: () -> Void
    private let onRetry: () -> Void
    private let poll: (() -> Void)?

    @State private var copyState: ButtonState = .normal
    @State private var copyResetTask: Task<Void, Never>?

    /// How often the screen checks for the deposit while it is open.
    static let pollInterval: Duration = .seconds(5)

    /// Creates the screen for `address`; `onCopy` runs on every copy of it, and `poll` every
    /// ``pollInterval`` while the screen is open. `status` shows that a deposit is on its way, or
    /// that it landed and `onRetry` can try its bill again.
    init(
        address: String,
        purpose: UsdcDepositPurpose,
        status: UsdcDepositStatus = .idle,
        onCopy: @escaping () -> Void = {},
        onRetry: @escaping () -> Void = {},
        poll: (() -> Void)? = nil
    ) {
        self.address = address
        self.purpose = purpose
        self.status = status
        self.onCopy = onCopy
        self.onRetry = onRetry
        self.poll = poll
    }

    var body: some View {
        Background(color: .backgroundMain) {
            VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 24) {
                        if case .request(let suggestion?, let currency) = purpose {
                            card(suggestion, currency: currency)
                        }

                        Text("In your wallet or exchange, choose Send, select USDC on Solana, and paste this address")
                            .font(.appTextMedium)
                            .foregroundStyle(Color.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)

                        VStack(alignment: .leading, spacing: 8) {
                            Text("Solana deposit address")
                                .font(.appTextSmall)
                                .foregroundStyle(Color.textSecondary)
                            Button(action: copyAddress) {
                                addressCard
                            }
                            .buttonStyle(.pressable)
                            .accessibilityHint("Copies the address")
                        }

                        switch status {
                        case .idle:
                            EmptyView()
                        case .waiting:
                            waiting
                                .transition(.opacity)
                        case .notDelivered, .retrying:
                            NotDeliveredRow(retry: onRetry, isRetrying: status == .retrying)
                                .accessibilityIdentifier("usdc-deposit-retry")
                                .transition(.opacity)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(20)
                    .animation(.smooth(duration: 0.3), value: status)
                }
                .softScrollEdge(for: [.top, .bottom])

                VStack(spacing: Metrics.buttonGap) {
                    Button(action: copyAddress) {
                        ButtonStateLabel("Copy Deposit Address", state: copyState)
                    }
                    .buttonStyle(.filled)
                    .disabled(!copyState.isNormal)
                    .accessibilityIdentifier("usdc-deposit-copy-button")

                    Button(backTitle) { dismiss() }
                        .buttonStyle(.textLink)
                        .accessibilityIdentifier("usdc-deposit-back-button")
                }
                .padding(.horizontal, 20)
                .bottomEdgePaddingUnderTextLink()
            }
        }
        .navigationTitle("Deposit USDC")
        .toolbarTitleDisplayMode(.inline)
        .task {
            guard let poll else { return }
            while !Task.isCancelled {
                poll()
                try? await Task.sleep(for: Self.pollInterval)
            }
        }
    }

    // MARK: - Parts -

    private func card(_ suggestion: UsdcDepositSuggestion, currency: CurrencyCode) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(suggestion.cardLabel)
                .font(.appTextSmall)
                .foregroundStyle(Color.textSecondary)
            Text(suggestion.cardAmount)
                .font(.appDisplaySmall)
                .foregroundStyle(Color.textMain)
            if let includes = suggestion.includesLine(currency: currency) {
                Text(includes)
                    .font(.appTextCaption)
                    .foregroundStyle(Color.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .depositCard()
        .accessibilityElement(children: .combine)
    }

    private var addressCard: some View {
        HStack(spacing: 12) {
            Image(.Icons.solana)
                .renderingMode(.template)
                .resizable()
                .frame(width: 18, height: 14)
                .accessibilityHidden(true)
            Text(address)
                .font(.appTextMedium)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .foregroundStyle(Color.textMain)
        .depositCard()
    }

    private var waiting: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                PulsingDot(color: .textWarning)
                    .accessibilityHidden(true)
                Text("Waiting for Your Deposit")
                    .font(.appTextSmall)
                    .foregroundStyle(Color.textSecondary)
            }
            // No push arrives for raw USDC, and the swap that credits it runs only in the
            // foreground, so the copy can't promise a notification.
            Text("Keep Flipcash open. Your deposit will show up here once it arrives.")
                .font(.appTextSmall)
                .foregroundStyle(Color.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("usdc-deposit-waiting")
    }

    private var backTitle: String {
        switch purpose {
        case .request: "Back to Request"
        case .money: "Back to Money"
        }
    }

    // MARK: - Actions -

    private func copyAddress() {
        UIPasteboard.general.string = address
        Analytics.addMoneyAddressCopied(mint: .usdc)
        onCopy()
        copyState = .successText("Address Copied")
        copyResetTask?.cancel()
        copyResetTask = Task {
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            copyState = .normal
        }
    }
}

/// The 6pt status dot of the waiting row, pulsing slowly while the deposit is pending. It holds
/// still under Reduce Motion.
private struct PulsingDot: View {

    let color: Color

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dimmed = false

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 6, height: 6)
            .opacity(dimmed && !reduceMotion ? 0.3 : 1)
            .animation(
                reduceMotion ? nil : .easeInOut(duration: 1.2).repeatForever(autoreverses: true),
                value: dimmed
            )
            .onAppear { dimmed = true }
    }
}

extension UsdcDepositScreen {

    /// The screen for the owner's USDC deposit address from Money: the authority key, never the
    /// derived ATA (see ``DepositScreen/usdcDeposit(session:)``). A copy reads the balance currency's
    /// wire rate and arms the container's deposit wait with it, so the bill restates the deposit in
    /// that currency, or at USD 1:1 when the rate isn't usable. The screen sweeps while open.
    static func money(_ container: SessionContainer) -> some View {
        OwnerUsdcDepositScreen(
            container: container,
            quote: .init(purpose: .money, currency: .usd, usdRate: 1),
            requote: nil,
            billRate: {
                let display = container.session.displayCurrency.currency
                let wire = await container.ratesController.wireRate(for: display)
                return MoneyDepositBill.rate(display: display, wireRate: wire)
            }
        )
    }

    /// The screen for the owner's USDC deposit address while paying a request. It shows `deposit`
    /// until the address is copied. A copy reads the rate again through `requote`, which answers
    /// with the deposit to use in its place when the rate moved, or `nil` to keep the one held. The
    /// card then shows the new amount and the wait is armed at the new rate, so what the payer
    /// sees is what the bill restates against.
    static func owner(
        _ container: SessionContainer,
        deposit: RequestDeposit,
        requote: @escaping (RequestDeposit) async -> RequestDeposit?
    ) -> some View {
        OwnerUsdcDepositScreen(container: container, quote: .init(deposit), requote: requote)
    }
}

/// The currency and rate a deposit from Money restates its bill in.
nonisolated enum MoneyDepositBill {

    /// The balance currency at `wireRate` when that rate is usable, else USD 1:1. Usable is what the
    /// quote accepts: finite, above zero, and a fraction inside signed 128 bits.
    static func rate(display: CurrencyCode, wireRate: Double?) -> (currency: CurrencyCode, usdRate: Double) {
        guard display != .usd, let wireRate, UsdRate(exchangeRate: wireRate) != nil else { return (.usd, 1) }
        return (display, wireRate)
    }
}

/// The owner's deposit screen, waiting while the deposit wait is armed. It closes after Put in
/// Wallet, so the payer is back on the request (1.6) or on Money (5.5). A landed deposit that can't
/// be restated for the bill keeps the screen open on the "Not Delivered. Tap to retry" row, which
/// restates it at a fresh rate.
private struct OwnerUsdcDepositScreen: View {

    /// What the card shows and the wait is armed with: one snapshot, so the amount on screen and
    /// the rate the bill restates at never come from two reads.
    struct Quote: Equatable {
        var purpose: UsdcDepositPurpose
        var currency: CurrencyCode
        var usdRate: Double

        init(purpose: UsdcDepositPurpose, currency: CurrencyCode, usdRate: Double) {
            (self.purpose, self.currency, self.usdRate) = (purpose, currency, usdRate)
        }

        init(_ deposit: RequestDeposit) {
            self.init(
                purpose: .request(deposit.suggestion, currency: deposit.currency),
                currency: deposit.currency,
                usdRate: deposit.usdRate
            )
        }
    }

    let container: SessionContainer
    let requote: ((RequestDeposit) async -> RequestDeposit?)?
    /// Reads the bill's currency and rate at copy time, for a deposit with no quote on its card.
    let billRate: (() async -> (currency: CurrencyCode, usdRate: Double))?

    @State private var quote: Quote
    @Environment(\.dismiss) private var dismiss

    init(
        container: SessionContainer,
        quote: Quote,
        requote: ((RequestDeposit) async -> RequestDeposit?)?,
        billRate: (() async -> (currency: CurrencyCode, usdRate: Double))? = nil
    ) {
        self.container = container
        self.requote = requote
        self.billRate = billRate
        _quote = State(initialValue: quote)
    }

    var body: some View {
        let wait = container.depositWait
        UsdcDepositScreen(
            address: container.session.owner.authorityPublicKey.base58,
            purpose: quote.purpose,
            status: status(of: wait),
            onCopy: { copied(wait) },
            onRetry: { retry(wait) },
            poll: {
                container.usdcSweepOperation.start()
                container.depositCredit.start()
            }
        )
        // Leaving keeps the wait and the observer running: the bill then shows over whatever
        // screen is in front.
        .depositReceiptHost(wait, onPutInWallet: { dismiss() })
    }

    /// Arms the wait at the quote on the card, then reads the rate again. When the rate moved, the
    /// card takes the new quote and the wait is armed again with it, which also moves a swept
    /// deposit still waiting for its credit to the new rate. The wait is left alone if it finished
    /// meanwhile, so a landed deposit is never re-armed.
    private func copied(_ wait: DepositWait) {
        let owner = container.session.ownerKeyPair.publicKey
        if let billRate {
            Task {
                let bill = await billRate()
                quote.currency = bill.currency
                quote.usdRate = bill.usdRate
                wait.arm(currency: bill.currency, usdRate: bill.usdRate, owner: owner)
            }
            return
        }
        wait.arm(currency: quote.currency, usdRate: quote.usdRate, owner: owner)
        guard let requote, case .request(let suggestion?, _) = quote.purpose else { return }
        let held = RequestDeposit(suggestion: suggestion, currency: quote.currency, usdRate: quote.usdRate)
        Task {
            guard let fresh = await requote(held), wait.armed != nil || wait.pendingCredit != nil else { return }
            quote = Quote(fresh)
            wait.arm(currency: fresh.currency, usdRate: fresh.usdRate, owner: owner)
        }
    }

    private func status(of wait: DepositWait) -> UsdcDepositStatus {
        if wait.unrestated != nil { return wait.isRetrying ? .retrying : .notDelivered }
        return wait.armed != nil || wait.pendingCredit != nil ? .waiting : .idle
    }

    /// Restates the landed deposit at the rate held now, or at USD 1:1 when none is usable.
    private func retry(_ wait: DepositWait) {
        guard let currency = wait.unrestated?.currency else { return }
        Task {
            await wait.retryRestatement { await container.ratesController.wireRate(for: currency) }
        }
    }
}

private extension View {

    /// The deposit screen's one card recipe, shared by the amount and the address: a
    /// `backgroundRow` fill with `boxRadius` continuous corners and 16pt of padding.
    func depositCard() -> some View {
        frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
            .background(Color.backgroundRow, in: RoundedRectangle(cornerRadius: Metrics.boxRadius, style: .continuous))
    }
}

// MARK: - Previews -

private let previewAddress = "7dHbWXmci3dT8UFYWYZweBLXgycu7Y3iL6trKn1Y7ARj"

private func previewSuggestion(_ currency: CurrencyCode, usdRate: Double) -> UsdcDepositSuggestion {
    guard case .suggested(let suggestion) = try! suggestUsdcDeposit(
        amountMicros: 10_000_000,
        currency: currency,
        usdRate: usdRate,
        selected: nil,
        lastPaid: nil,
        dollars: "usdf",
        balances: []
    ) else { fatalError("The preview's empty balances always need a deposit") }
    return suggestion
}

#Preview("Request, exact") {
    NavigationStack {
        UsdcDepositScreen(address: previewAddress, purpose: .request(previewSuggestion(.usd, usdRate: 1), currency: .usd))
    }
}

#Preview("Request, buffered") {
    NavigationStack {
        UsdcDepositScreen(address: previewAddress, purpose: .request(previewSuggestion(.cad, usdRate: 1.38), currency: .cad))
    }
}

#Preview("Money") {
    NavigationStack {
        UsdcDepositScreen(address: previewAddress, purpose: .money)
    }
}

#Preview("Waiting") {
    NavigationStack {
        UsdcDepositScreen(address: previewAddress, purpose: .request(previewSuggestion(.cad, usdRate: 1.38), currency: .cad), status: .waiting)
    }
}

#Preview("Not delivered") {
    NavigationStack {
        UsdcDepositScreen(address: previewAddress, purpose: .request(previewSuggestion(.cad, usdRate: 1.38), currency: .cad), status: .notDelivered)
    }
}

#Preview("Request, no quote") {
    NavigationStack {
        UsdcDepositScreen(address: previewAddress, purpose: .request(nil, currency: .usd))
    }
}

#Preview("Waiting, AX3") {
    NavigationStack {
        UsdcDepositScreen(address: previewAddress, purpose: .request(previewSuggestion(.cad, usdRate: 1.38), currency: .cad), status: .waiting)
    }
    .dynamicTypeSize(.accessibility3)
}
