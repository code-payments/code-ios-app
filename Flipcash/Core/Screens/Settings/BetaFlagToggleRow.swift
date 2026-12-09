//
//  BetaFlagToggleRow.swift
//  Flipcash
//

import SwiftUI
import FlipcashUI

/// A single beta-flag toggle row, shared by the developer "Beta Flags" screen
/// and the public "Beta Features" screen.
struct BetaFlagToggleRow: View {

    let title: String
    let detail: String
    @Binding var isOn: Bool

    init(option: BetaFlags.Option, isOn: Binding<Bool>) {
        self.init(title: option.localizedTitle, detail: option.localizedDescription, isOn: isOn)
    }

    init(title: String, detail: String, isOn: Binding<Bool>) {
        self.title = title
        self.detail = detail
        self._isOn = isOn
    }

    var body: some View {
        HStack(spacing: 12) {
            Toggle(isOn: $isOn) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(title)
                        .foregroundStyle(.textMain)
                        .font(.appTextMedium)
                    Text(detail)
                        .foregroundStyle(.textSecondary)
                        .font(.appTextHeading)
                        .multilineTextAlignment(.leading)
                }
                .padding(.trailing, 20)
            }
            .tint(.success)
        }
        .padding(20)
        .vSeparator(color: .rowSeparator, position: .bottom)
    }
}
