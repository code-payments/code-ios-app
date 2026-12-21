//
//  AmountField.swift
//  CodeUI
//
//  Created by Dima Bart.
//  Copyright © 2021 Code Inc. All rights reserved.
//

import SwiftUI
import FlipcashCore

public struct AmountField: View {
    
    @Binding public var content: String
    
    public let defaultValue: DefaultValue
    public let formatter: NumberFormatter
    public let suffix: String?
    /// Type token for the amount digits. Defaults to `.appDisplayLarge`; the
    /// Convert/Get amount header overrides it with `.appDisplayExtraLarge`.
    public let font: AppFont
    /// Height of the amount line — must fit `font`.
    public let height: CGFloat
    /// Which end of a tray's amount morph these digits are, if any; see ``morphs(as:)``.
    private var morphEnd: TrayTextMorphEnd?

    private let insertionOffset: CGFloat = 30
    
    private var hasValue: Bool {
        content.count > 0
    }
    
    let prefix: Prefix
    
    // MARK: - Init -
    
    public init(content: Binding<String>, defaultValue: DefaultValue, prefix: String, formatter: NumberFormatter, suffix: String? = nil) {
        self.init(
            content: content,
            defaultValue: defaultValue,
            prefix: .prefix(prefix),
            formatter: formatter,
            suffix: (suffix == nil) ? nil : " \(suffix!)"
        )
    }
    
    public init(content: Binding<String>, defaultValue: DefaultValue, prefix: Prefix, formatter: NumberFormatter, suffix: String?, font: AppFont = .appDisplayLarge, height: CGFloat = 70) {
        self._content = content
        self.defaultValue = defaultValue
        self.prefix = prefix
        self.formatter = formatter
        self.suffix = (suffix == nil) ? nil : " \(suffix!)"
        self.font = font
        self.height = height
    }
    
    public var body: some View {
        let drawn = chars(content: content)
        HStack(spacing: prefix.spacing) {
            HStack(spacing: 5) {
                Group {
                    switch prefix {
                    case .prefix(let string):
                        Text(string)
                        
                    case .none:
                        EmptyView()
                    }
                }
                .transition(
                    AnyTransition
                        .opacity
                        .combined(with: .move(edge: .leading))
                        .animation(.easeOutFastest)
                )
            }
            .animation(.springFastestDamped, value: content)
            
            HStack(spacing: 0) {
                // `@Sendable` keeps the row builder off the main actor: inside a tray on iOS 26,
                // SwiftUI's async renderer builds these rows on its own thread, and a main-actor
                // closure traps there on its isolation check.
                let rising = hasValue
                let offset = insertionOffset
                let fade = Animation.easeOutFastest
                ForEach(drawn, id: \.id) { @Sendable char in
                    Text(char.value)
                        .opacity(char.isGhost ? 0.2 : 1.0)
                        .transition(Self.transition(for: char, rising: rising, offset: offset, fade: fade))
                }
            }
            .animation(.springFastestDamped, value: content)
            .trayTextMorphEnd(morphEnd, glyphs: morphEnd == nil ? [] : Self.morphGlyphs(drawn), font: font)
            .minimumScaleFactor(0.1)
            .scaledToFit()
            .font(font)
            .frame(height: height) // Height must match font
        }
    }
    
    /// Marks the digits as `end` of a tray's amount morph, so they fly to the matching text on
    /// the next page; see ``View/trayTextMorph(active:isEnabled:)``. Only the digits are measured,
    /// so a field with a separate `prefix` never matches a headline that includes it, and doesn't morph.
    func morphs(as end: TrayTextMorphEnd) -> AmountField {
        var field = self
        field.morphEnd = end
        return field
    }

    /// The digits as drawn, ghost decimals at their 0.2 opacity.
    var morphGlyphs: [TrayMorphGlyph] {
        Self.morphGlyphs(chars(content: content))
    }

    private static func morphGlyphs(_ chars: [Char]) -> [TrayMorphGlyph] {
        chars.flatMap { char in
            char.value.map { TrayMorphGlyph(character: $0, opacity: char.isGhost ? 0.2 : 1) }
        }
    }

    nonisolated private static func transition(for char: Char, rising: Bool, offset: CGFloat, fade: Animation) -> AnyTransition {
        if char.isNumeric {
            return AnyTransition
                .opacity
                .combined(with: .offset(x: 0, y: rising ? -offset : offset))
                .animation(fade)
        } else {
            return AnyTransition
                .opacity
                .animation(fade)
        }
    }
    
    private func chars(content: String) -> [Char] {
        var characters: [Char] = []
        
        // Integers
        
        let components = content.components(separatedBy: ButtonContent.decimal.rawValue)
        if components.count > 0, components[0].count > 0, let formattedIntegers = formatter.string(byConvertingString: components[0]) {
            formattedIntegers.forEach {
                characters.append(
                    Char(
                        direction: .forward,
                        value: String($0),
                        isGhost: false
                    )
                )
            }
            
        } else {
            var characterString = ""
            
            switch defaultValue {
            case .none:
                break
            case .number(let numberString):
                characterString = formatter.string(byConvertingString: numberString)!
            case .string(let string):
                characterString = string
            }
            
            characterString.forEach {
                characters.append(
                    Char(
                        direction: .forward,
                        value: String($0),
                        isGhost: false
                    )
                )
            }
        }
        
        // Decimals
        
        let hasDecimals = components.count > 1
        if hasDecimals {
            characters.append(
                Char(
                    direction: .forward,
                    value: ButtonContent.decimal.rawValue,
                    isGhost: false
                )
            )
            
            var decimals = components[1].map {
                Char(
                    direction: .forward,
                    value: String($0),
                    isGhost: false
                )
            }

            // Fill in any remaining decimals that are missing from the formatted version
            // Use the formatter's maximumFractionDigits to determine how many placeholders to show
            let maxDecimals = formatter.maximumFractionDigits
            while decimals.count < maxDecimals {
                decimals.append(
                    Char(
                        direction: .backward,
                        value: "0",
                        isGhost: true
                    )
                )
            }

            characters.append(contentsOf: decimals)
        }
        
        // Insert suffix characters individually
        // one at a time
        if let suffix = suffix {
            let suffixCharacters = suffix.map {
                Char(
                    direction: .backward,
                    value: String($0),
                    isGhost: false
                )
            }
            characters.append(contentsOf: suffixCharacters)
        }
        
        // Update all grouping separators to index backwards
        // so that animations are smoother and more accurate
        characters = characters.map { char in
            if char.value == formatter.groupingSeparator {
                return char.direction(.backward)
            } else {
                return char
            }
        }
        
        return assigningIDs(to: characters)
    }
    
    private func assigningIDs(to characters: [Char]) -> [Char] {
        /*
         It's important to tag each repeated character in the order
         that it appears to ensure that animations don't add / remove
         characters that are already in place.
         */
        var chars: [Char] = characters

        var lookupTable: [String: Int] = [:]
        
        chars = chars.reversed().map { char in
            guard char.direction == .backward else {
                return char
            }
            
            let count = lookupTable[char.id] ?? 0
            lookupTable[char.id] = count + 1
            return char.occuring(count)
        }.reversed()
                
        chars = chars.map { char in
            guard char.direction == .forward else {
                return char
            }
            
            let count = lookupTable[char.id] ?? 0
            lookupTable[char.id] = count + 1
            return char.occuring(count)
        }

        return chars
    }
}

// MARK: - Default Value -

extension AmountField {
    public enum DefaultValue {
        case none
        case number(String) // Attempts to parse number
        case string(String) // Maps every character 1:1
    }
}

// MARK: - Char -

private extension AmountField {
    nonisolated struct Char: Sendable {
        
        var id: String {
            "\(value)\(isGhost ? "g" : "") - \(direction.rawValue)\(occurance)"
        }
        
        let direction: IndexingDirection
        let value: String
        let isGhost: Bool
        let occurance: Int
        
        init(direction: IndexingDirection, value: String, isGhost: Bool, occurance: Int = 0) {
            self.direction = direction
            self.value = value
            self.isGhost = isGhost
            self.occurance = occurance
        }
        
        var isNumeric: Bool {
            switch value {
            case "1", "2", "3", "4", "5", "6", "7", "8", "9", "0":
                return true
            default:
                return false
            }
        }
        
        func direction(_ direction: IndexingDirection) -> Char {
            Char(
                direction: direction,
                value: value,
                isGhost: isGhost,
                occurance: occurance
            )
        }
        
        func occuring(_ occurance: Int) -> Char {
            Char(
                direction: direction,
                value: value,
                isGhost: isGhost,
                occurance: occurance
            )
        }
    }
}

private extension AmountField.Char {
    nonisolated enum IndexingDirection: String, Sendable {
        case forward  = "f"
        case backward = "b"
    }
}

extension AmountField {
    public enum Prefix {
        case none
        case prefix(String)
        
        var spacing: CGFloat {
            switch self {
            case .prefix:
                return 0
            case .none:
                return 0
            }
        }
    }
}

// MARK: - Previews -

struct AmountField_Previews: PreviewProvider {
    static let suffix = " of Kin"
    static var previews: some View {
        Group {
            AmountField(content: .constant("122"), defaultValue: .number("0"), prefix: .none, formatter: .fiat(currency: .usd), suffix: suffix)
                .previewLayout(.fixed(width: 450, height: 100))
            AmountField(content: .constant("123456"), defaultValue: .number("0"), prefix: .none, formatter: .fiat(currency: .usd), suffix: suffix)
                .previewLayout(.fixed(width: 450, height: 100))
            AmountField(content: .constant("1234567890"), defaultValue: .number("0"), prefix: .none, formatter: .fiat(currency: .usd), suffix: suffix)
                .previewLayout(.fixed(width: 450, height: 100))
        }
    }
}
