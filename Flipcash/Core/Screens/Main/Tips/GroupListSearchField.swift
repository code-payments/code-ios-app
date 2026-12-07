//
//  GroupListSearchField.swift
//  Flipcash
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import SwiftUI
import FlipcashUI

/// The Groups list's search field row, with Cancel beside it while a search is open.
struct GroupListSearchField: View {

    /// The text typed into the field.
    @Binding var query: String
    /// Whether the field has the keyboard.
    var isFocused: FocusState<Bool>.Binding
    /// Whether a search is open (the field focused or holding a query), which shows Cancel.
    let isSearching: Bool
    /// Ends the search: called when Cancel is tapped.
    let onCancel: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 12) {
            HStack(spacing: 8) {
                Image.icon(.magnifyingGlass)
                    .iconSize(20)
                    .foregroundStyle(Color.textSecondary)
                    .accessibilityHidden(true)
                    // Lets a tap fall through to the pill, which focuses the field.
                    .allowsHitTesting(false)
                TextField("Search", text: $query, prompt: Text("Search").foregroundStyle(Color.textSecondary))
                    .font(.appTextMedium)
                    .foregroundStyle(Color.textMain)
                    .focused(isFocused)
                    .submitLabel(.search)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .accessibilityIdentifier("group-list-search-field")
                if !query.isEmpty {
                    Button {
                        query = ""
                    } label: {
                        Image.icon(.circleXFilled)
                            .iconSize(20)
                            .foregroundStyle(Color.textSecondary)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    // A List row runs its first default-styled button on a tap anywhere in it.
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear search")
                    .accessibilityIdentifier("group-list-search-clear")
                }
            }
            .padding(.leading, 12)
            .padding(.trailing, query.isEmpty ? 12 : 0)
            .frame(minHeight: Metrics.buttonHeightThin)
            .background {
                // A tap anywhere on the pill focuses the field, not just on the text's line. On the
                // background, so the clear button keeps its own taps and its place for VoiceOver.
                Capsule()
                    .fill(Color.backgroundRow)
                    .onTapGesture { isFocused.wrappedValue = true }
                    .accessibilityHidden(true)
            }

            if isSearching {
                Button(action: onCancel) {
                    Text("Cancel")
                        .font(.appTextMedium)
                        .foregroundStyle(Color.textMain)
                        .frame(minHeight: Metrics.buttonHeightThin)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.pressable)
                .accessibilityIdentifier("group-list-search-cancel")
                .transition(cancelTransition)
            }
        }
        .animation(
            reduceMotion ? .smooth(duration: 0.2) : .spring(duration: isSearching ? 0.3 : 0.22, bounce: 0),
            value: isSearching
        )
    }

    private var cancelTransition: AnyTransition {
        reduceMotion ? .opacity : .move(edge: .trailing).combined(with: .opacity)
    }
}
