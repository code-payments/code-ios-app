//
//  NotDeliveredRow.swift
//  Flipcash
//

import SwiftUI
import FlipcashUI

/// The "Not Delivered. Tap to retry" row: something the payer started did not reach the server, and
/// a tap tries it again. The pending DM shows it after a failed first send; the deposit screen shows
/// it when a landed deposit could not be restated for the bill. The caller places and pads it.
struct NotDeliveredRow: View {

    let retry: () -> Void
    /// True while a retry runs: the row dims and ignores taps until it ends.
    var isRetrying = false

    var body: some View {
        Button(action: retry) {
            Text("Not Delivered. Tap to retry")
                .font(.appTextCaption)
                .foregroundStyle(Color.textError)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.pressable)
        .disabled(isRetrying)
        .opacity(isRetrying ? 0.5 : 1)
    }
}
