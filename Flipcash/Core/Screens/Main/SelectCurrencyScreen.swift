//
//  SelectCurrencyScreen.swift
//  Code
//
//  Created by Dima Bart on 2025-10-17.
//

import SwiftUI
import FlipcashUI
import FlipcashCore

struct SelectCurrencyScreen<Footer: View>: View {

    @Binding var isPresented: Bool

    @Environment(Session.self) private var session
    @Environment(RatesController.self) private var ratesController

    let action: (ExchangedBalance) -> Void
    let isEnabled: (ExchangedBalance) -> Bool
    let isSelected: ((ExchangedBalance) -> Bool)?
    let excludesUSDF: Bool
    private let footer: Footer?

    private var balances: [ExchangedBalance] {
        let balances = session.balances(for: ratesController.rateForBalanceCurrency())
        return excludesUSDF ? balances.communityCurrencies() : balances.giveable()
    }

    /// Creates a picker with `footer` drawn as the last item of the currency list.
    ///
    /// The footer is a row of its own and sets its own margins. It stays on screen when there is
    /// nothing giveable to list, since it is a choice of its own rather than one of the balances.
    ///
    /// - Parameter isSelected: which row draws its checkmark. Defaults to the currency the wallet is
    ///   denominated in, which is what picking one here changes. Pass a closure when the screen is
    ///   picking for something else — a group chat's balance requirement, say — so the check follows
    ///   that choice instead of the wallet's.
    /// - Parameter excludesUSDF: drops Dollars from the list, for a screen that picks a community
    ///   currency. Defaults to showing every giveable balance.
    init(
        isPresented: Binding<Bool>,
        excludesUSDF: Bool = false,
        isEnabled: @escaping (ExchangedBalance) -> Bool = { _ in true },
        isSelected: ((ExchangedBalance) -> Bool)? = nil,
        action: @escaping (ExchangedBalance) -> Void,
        @ViewBuilder footer: () -> Footer
    ) {
        self._isPresented = isPresented
        self.excludesUSDF = excludesUSDF
        self.isEnabled = isEnabled
        self.isSelected = isSelected
        self.action = action
        self.footer = footer()
    }

    var body: some View {
        // Cache the body-time computed property so `if balances.isEmpty` and
        // `ForEach(balances)` don't each re-run `session.balances(for:).filter`.
        let balances = self.balances

        NavigationStack {
            Background(color: .backgroundMain) {
                if balances.isEmpty && footer == nil {
                    Text("No currencies to give")
                        .font(.appTextMedium)
                        .foregroundStyle(Color.textSecondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .padding(.horizontal, 40)
                        .accessibilityIdentifier("give-picker-empty")
                } else {
                    List {
                        Section {
                            ForEach(balances) { balance in
                                let enabled = isEnabled(balance)
                                CurrencyBalanceRow(
                                    exchangedBalance: balance,
                                    accessory: .check(
                                        isSelected: isSelected?(balance)
                                            ?? ratesController.isSelectedToken(balance.stored.mint)
                                    ),
                                    amountStyle: .pill
                                ) {
                                    action(balance)
                                    isPresented = false
                                }
                                .disabled(!enabled)
                                .opacity(enabled ? 1 : 0.4)
                            }
                        }
                        .listRowInsets(EdgeInsets())

                        if let footer {
                            footer
                                .listRowInsets(EdgeInsets())
                                .listRowBackground(Color.clear)
                                .listRowSeparator(.hidden)
                        }
                    }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                }
            }
            .navigationTitle("Select Currency")
            .toolbarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    CloseButton(binding: $isPresented)
                }
            }
        }
    }
}

extension SelectCurrencyScreen where Footer == EmptyView {

    /// Creates a picker listing only the giveable currencies.
    ///
    /// - Parameter isSelected: which row draws its checkmark. Defaults to the currency the wallet is
    ///   denominated in, which is what picking one here changes.
    /// - Parameter excludesUSDF: drops Dollars from the list, for a screen that picks a community
    ///   currency. Defaults to showing every giveable balance.
    init(
        isPresented: Binding<Bool>,
        excludesUSDF: Bool = false,
        isEnabled: @escaping (ExchangedBalance) -> Bool = { _ in true },
        isSelected: ((ExchangedBalance) -> Bool)? = nil,
        action: @escaping (ExchangedBalance) -> Void
    ) {
        self._isPresented = isPresented
        self.excludesUSDF = excludesUSDF
        self.isEnabled = isEnabled
        self.isSelected = isSelected
        self.action = action
        self.footer = nil
    }
}

enum CurrencyRowAccessory {
    case chevron
    case check(isSelected: Bool)
    case loader
}

struct CurrencyBalanceRow: View {

    let exchangedBalance: ExchangedBalance
    let accessibilityIdentifier: String
    let action: (() -> Void)?
    let accessory: CurrencyRowAccessory?
    let amountStyle: CurrencyLabel.AmountStyle
    let usesSymbol: Bool

    init(
        exchangedBalance: ExchangedBalance,
        accessibilityIdentifier: String = "currency-row",
        accessory: CurrencyRowAccessory? = nil,
        amountStyle: CurrencyLabel.AmountStyle = .plain,
        usesSymbol: Bool = false,
        action: (() -> Void)? = nil
    ) {
        self.exchangedBalance = exchangedBalance
        self.accessibilityIdentifier = accessibilityIdentifier
        self.accessory = accessory
        self.amountStyle = amountStyle
        self.usesSymbol = usesSymbol
        self.action = action
    }

    var body: some View {
        RowPressButton {
            action?()
        } label: {
            CurrencyLabel(
                imageURL: exchangedBalance.stored.imageURL,
                name: usesSymbol ? exchangedBalance.stored.symbol : exchangedBalance.stored.name,
                amount: exchangedBalance.exchangedFiat.nativeAmount,
                amountStyle: amountStyle,
                accessory: accessory
            )
        }
        .accessibilityIdentifier(accessibilityIdentifier)
        .disabled(action == nil)
        .padding(.horizontal, 20)
        .padding(.vertical, 20)
        // A caller's `.disabled` reaches the highlight through the environment, so a disabled row never lights.
        .rowPressHighlight(isEnabled: action != nil)
    }
}

struct CurrencyLabel: View {

    let imageURL: URL?
    let name: String
    let amount: FiatAmount?
    var amountStyle: AmountStyle = .plain
    var accessory: CurrencyRowAccessory? = nil

    enum AmountStyle {
        case plain
        case pill
    }

    var body: some View {
        HStack(spacing: 8) {
            if let imageURL {
                RemoteImage(url: imageURL)
                    .frame(width: 24, height: 24)
                    .clipShape(Circle())
            }

            Text(name)
                .font(.appBarButton)
                .foregroundStyle(Color.textMain)

            if let amount {
                Spacer()
                AmountLabel(amount: amount, style: amountStyle)
            }

            if let accessory {
                AccessoryView(accessory: accessory)
                    .accessibilityHidden(true)
                    .padding(.leading, 12)
            }
        }
    }
}

private struct AmountLabel: View {

    let amount: FiatAmount
    let style: CurrencyLabel.AmountStyle

    var body: some View {
        Group {
            switch style {
            case .plain:
                Text(amount.formatted())
                    .font(.appTextMedium)
                    .foregroundStyle(Color.textMain)
            case .pill:
                Text(amount.formatted())
                    .font(.appTextHeading)
                    .foregroundStyle(Color.textSecondary)
                    .padding(4)
                    .overlay(
                        RoundedRectangle(cornerRadius: 5)
                            .inset(by: 0.5)
                            .stroke(Color.currencyPillOutline, lineWidth: 1)
                    )
            }
        }
        .contentTransition(.numericText())
        .animation(.default, value: amount)
    }
}

private struct AccessoryView: View {

    let accessory: CurrencyRowAccessory

    var body: some View {
        switch accessory {
        case .chevron:
            Image.icon(.chevronRightMedium)
                .iconSize(20)
                .foregroundStyle(Color.textSecondary)
        case .check(let isSelected):
            RadioButton(isSelected: isSelected)
        case .loader:
            ProgressView()
                .progressViewStyle(.circular)
                .tint(Color.textSecondary)
        }
    }
}

private extension Color {
    /// The amount pill's outline: white 20% in dark, black 20% in light.
    static let currencyPillOutline = Color(light: .black.opacity(0.2), dark: .white.opacity(0.2))
}
