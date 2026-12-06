//
//  SelectPaymentMethodSheet.swift
//  Flipcash
//

import SwiftUI
import FlipcashUI

/// Select Payment Method (1.2): the ways to pay a collection the balances can't cover when Apple
/// Pay isn't offered. A row records the choice and closes the tray; the presenter acts on it once
/// the tray is gone.
struct SelectPaymentMethodSheet: View {

    /// The row tapped.
    enum Choice {
        /// Deposit USDC from a wallet or exchange (1.3).
        case deposit
        /// Message the requester privately to arrange payment (3.3).
        case payAnotherWay
    }

    @Environment(\.dismiss) private var dismiss

    /// What the payer has and what to add, over the rows; `nil` when they hold nothing.
    let balanceLine: String?
    /// The requester's name for Pay Another Way, as the chat shows it, or "Flipcash User" while the
    /// roster has no name for them. `nil` leaves the row out: the request has no DM to open.
    let requesterName: String?
    let choose: (Choice) -> Void

    var body: some View {
        Tray(
            title: "Select Payment Method",
            message: balanceLine,
            actions: [
                TrayAction("Cancel", role: .secondary) { dismiss() },
            ]
        ) {
            VStack(spacing: TrayOptionRow.gap) {
                TrayOptionRow("Deposit USDC", subtitle: "From a wallet or exchange", icon: .arrowWallDown) {
                    pick(.deposit)
                }
                .accessibilityIdentifier("payment-method-deposit-usdc")

                if let requesterName {
                    TrayOptionRow(
                        "Pay Another Way",
                        subtitle: "Message \(requesterName) privately to arrange payment",
                        icon: .chatBubbles
                    ) {
                        pick(.payAnotherWay)
                    }
                    .accessibilityIdentifier("payment-method-another-way")
                }
            }
        }
    }

    private func pick(_ choice: Choice) {
        choose(choice)
        dismiss()
    }
}

// MARK: - Previews -

private func previewSheet(balanceLine: String?, requesterName: String?) -> some View {
    SelectPaymentMethodSheet(balanceLine: balanceLine, requesterName: requesterName) { _ in }
        .padding(8)
        .frame(maxHeight: .infinity, alignment: .bottom)
        .background(Color.backgroundMain)
}

#Preview("With balance") {
    previewSheet(balanceLine: "You have $4.20. Add $5.80 to pay.", requesterName: "Ted")
}

#Preview("No balance line") {
    previewSheet(balanceLine: nil, requesterName: "Ted")
}

#Preview("Long requester name") {
    previewSheet(balanceLine: nil, requesterName: "Maximiliana Alexandrovna Featherstonehaugh-Worthington")
}

#Preview("Deposit only") {
    previewSheet(balanceLine: nil, requesterName: nil)
}

#Preview("AX3") {
    previewSheet(balanceLine: "You have $4.20. Add $5.80 to pay.", requesterName: "Ted")
        .dynamicTypeSize(.accessibility3)
}
