//
//  DepositReceiptHost.swift
//  Flipcash
//

import SwiftUI
import FlipcashUI

extension View {

    /// Lets this screen present the "You deposited" bill when it is the frontmost host, so the bill
    /// shows over whatever is in front, including a full-screen request.
    func depositReceiptHost(_ wait: DepositWait) -> some View {
        modifier(DepositReceiptHost(wait: wait))
    }
}

private struct DepositReceiptHost: ViewModifier {

    let wait: DepositWait

    @State private var id = UUID()

    func body(content: Content) -> some View {
        content
            .onAppear { wait.addHost(id) }
            .onDisappear { wait.removeHost(id) }
            .sheet(item: receipt) { receipt in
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
