//
//  WithdrawAmountScreen.swift
//  Code
//
//  Created by Dima Bart on 2025-04-17.
//

import SwiftUI
import FlipcashUI
import FlipcashCore

struct WithdrawAmountScreen: View {

    let title: String
    @Binding var enteredAmount: String
    let subtitle: EnterAmountView.Subtitle
    /// Draws the amount in this currency and symbol; nil keeps the shared formatter's.
    var displayOverride: EnterAmountView.DisplayOverride?
    let canProceed: Bool
    let onProceed: () -> Void

    // MARK: - Body -

    var body: some View {
        Background(color: .backgroundMain) {
            EnterAmountView(
                mode: .withdraw,
                enteredAmount: $enteredAmount,
                subtitle: subtitle,
                actionState: .constant(.normal),
                actionEnabled: { _ in canProceed },
                action: onProceed,
                displayOverride: displayOverride
            )
            .foregroundStyle(Color.textMain)
            .padding(20)
        }
        .ignoresSafeArea(.keyboard)
        .navigationTitle(title)
        .toolbarTitleDisplayMode(.inline)
    }
}
