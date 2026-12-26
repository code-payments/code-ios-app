//
//  InputContainer.swift
//  CodeUI
//
//  Created by Dima Bart.
//  Copyright © 2021 Code Inc. All rights reserved.
//

import SwiftUI

public struct InputContainer<T>: View where T: View {
    
    public let size: Size
    public let highlighted: Bool
    public let growsWithContent: Bool
    public let content: () -> T
    
    // MARK: - Init -
    
    /// - Parameter growsWithContent: Whether `size` is only the least height, so content taller than
    ///   it, such as text at an accessibility size, makes the container taller.
    public init(
        size: Size = .regular,
        highlighted: Bool = false,
        growsWithContent: Bool = false,
        @ViewBuilder content: @escaping () -> T
    ) {
        self.size = size
        self.highlighted = highlighted
        self.growsWithContent = growsWithContent
        self.content = content
    }
    
    // MARK: - Body -
    
    public var body: some View {
        VStack {
            content()
        }
        .frame(height: growsWithContent ? nil : size.height)
        .frame(minHeight: size.height)
        .frame(maxWidth: .infinity)
        .background(
            RoundedRectangle(cornerRadius: Metrics.buttonRadius)
                .strokeBorder(Metrics.inputFieldStrokeColor(highlighted: highlighted), lineWidth: Metrics.inputFieldBorderWidth(highlighted: highlighted))
                .background(background())
        )
    }
    
    @ViewBuilder private func background() -> some View {
        if highlighted {
            Color.backgroundRow
                .overlay(
                    Color.backgroundRow
                )
                .clipShape(.rect(cornerRadius: Metrics.buttonRadius))
        } else {
            Color.backgroundRow
                .clipShape(.rect(cornerRadius: Metrics.buttonRadius))
        }
    }
}

extension InputContainer {
    public enum Size {
        case small
        case regular
        case custom(CGFloat)
        
        var height: CGFloat {
            switch self {
            case .regular: return 56
            case .small:   return 45
            case .custom(let height):
                return height
            }
        }
    }
}
