//
//  ModalCashReceived.swift
//  CodeUI
//
//  Created by Dima Bart.
//  Copyright © 2021 Code Inc. All rights reserved.
//

import SwiftUI
import FlipcashCore
import FlipcashUI

public struct ModalCashReceived: View {
    
    public let title: String
    public let fiat: FiatAmount
    /// The token the amount is in, shown under it; `nil` hides the line.
    public let currencyName: String?
    public let currencyImageURL: URL?
    public let actionTitle: String
    public let dismissAction: VoidAction

    // MARK: - Init -

    public init(title: String, fiat: FiatAmount, currencyName: String?, currencyImageURL: URL?, actionTitle: String, dismissAction: @escaping VoidAction) {
        self.title = title
        self.fiat = fiat
        self.currencyName = currencyName
        self.currencyImageURL = currencyImageURL
        self.actionTitle = actionTitle
        self.dismissAction = dismissAction
    }

    // MARK: - Body -

    public var body: some View {
        VStack(spacing: 10) {
            Text(title)
                .font(.appTitle)

            VStack(spacing: 6) {
                Text(fiat.formatted())
                    .lineLimit(1)
                .font(.appDisplayMedium)
                .foregroundStyle(Color.textMain)
                
                if let currencyName {
                    HStack(spacing: 2) {
                        Text("of ")

                        RemoteImage(url: currencyImageURL)
                            .frame(width: 15, height: 15)
                            .clipShape(Circle())

                        Text(currencyName)
                    }
                    .font(.appBarButton)
                    .foregroundStyle(Color.textSecondary)
                }
            }
            
            Button(actionTitle, action: dismissAction)
                .buttonStyle(.filled)
            .padding(.top, 10)
        }
        .padding(.horizontal, 20)
        .padding(.top, 20)
        .padding(.bottom, bottomPadding)
        .foregroundStyle(.textMain)
        .font(.appTextMedium)
        // Drawn over the camera and the cash bill, which stay dark.
        .environment(\.colorScheme, .dark)
    }

    /// 20 under the button, less whatever the sheet already holds back for the home
    /// indicator: stacking the two left a gap well past the sheet's top inset.
    private var bottomPadding: CGFloat {
        let reserved = UIApplication.shared.currentKeyWindow?.safeAreaInsets.bottom ?? 0
        return max(0, 20 - reserved)
    }
}

#Preview {
    Background(color: .black) {
        ModalCashReceived(
            title: "Received",
            fiat: FiatAmount(value: 5, currency: .usd),
            currencyName: "Jeffy",
            currencyImageURL: nil,
            actionTitle: "Cancel",
            dismissAction: {}
        )
    }
}
