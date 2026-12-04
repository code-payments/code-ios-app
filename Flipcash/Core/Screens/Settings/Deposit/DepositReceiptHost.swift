//
//  DepositReceiptHost.swift
//  Flipcash
//

import SwiftUI
import FlipcashUI

extension View {

    /// Lets this screen present the "You deposited" bill when it is the frontmost host, so the bill
    /// shows over whatever is in front, including a full-screen request. `onPutInWallet` runs once
    /// the bill has finished leaving after Put in Wallet.
    func depositReceiptHost(_ wait: DepositWait, onPutInWallet: (() -> Void)? = nil) -> some View {
        modifier(DepositReceiptHost(wait: wait, onPutInWallet: onPutInWallet))
    }
}

private struct DepositReceiptHost: ViewModifier {

    let wait: DepositWait
    let onPutInWallet: (() -> Void)?

    @State private var id = UUID()

    func body(content: Content) -> some View {
        content
            .onAppear { wait.addHost(id) }
            .onDisappear { wait.removeHost(id) }
            // Acting from onDismiss lets the sheet finish leaving before a pop; both in one tick
            // can drop the pop.
            .sheet(item: receipt, onDismiss: {
                // Still set means the bill left because another host came in front.
                if wait.receipt == nil { onPutInWallet?() }
            }) { receipt in
                PartialSheet {
                    ModalCashReceived(
                        title: "You deposited",
                        fiat: receipt.amount,
                        currencyName: nil,
                        currencyImageURL: nil,
                        actionTitle: "Put in Wallet",
                        dismissAction: wait.putInWallet
                    )
                }
                .preferredColorScheme(.dark)
                .interactiveDismissDisabled()
            }
    }

    private var receipt: Binding<DepositWait.Receipt?> {
        Binding(
            get: { wait.isFrontHost(id) ? wait.receipt : nil },
            set: { if $0 == nil { wait.putInWallet() } }
        )
    }
}
