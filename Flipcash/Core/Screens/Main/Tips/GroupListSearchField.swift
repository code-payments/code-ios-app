//
//  GroupListSearchField.swift
//  Flipcash
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import SwiftUI
import FlipcashUI

/// The search field above the Groups list, with Cancel beside it while a search is open.
struct GroupListSearchField: View {

    /// The text typed into the field.
    @Binding var query: String
    /// Whether the field has the keyboard.
    var isFocused: FocusState<Bool>.Binding
    /// Whether a search is open, which shows Cancel; it stays open with the keyboard down.
    let isSearching: Bool
    /// Starts a search from a tap on the field while none is open.
    let onBegin: () -> Void
    /// Ends the search: called when Cancel is tapped.
    let onCancel: () -> Void

    /// The space around the field in the Groups header, the same in its slot row and docked.
    static let insets = EdgeInsets(top: 8, leading: 20, bottom: 8, trailing: 20)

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
                        // As the system field does: clearing with the keyboard down starts typing again.
                        isFocused.wrappedValue = true
                    } label: {
                        Image.icon(.circleXFilled)
                            .iconSize(20)
                            .foregroundStyle(Color.textSecondary)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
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
            .overlay {
                // Over the text field, so a tap starts the search rather than focusing the field in the
                // same frame. Hidden from VoiceOver, which focuses the field itself.
                // Only while empty, so it never covers the clear button.
                if !isSearching, query.isEmpty {
                    Capsule()
                        .fill(Color.clear)
                        .contentShape(Capsule())
                        .onTapGesture(perform: onBegin)
                        .accessibilityHidden(true)
                }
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
        .animation(GroupListSearchMotion.animation(opening: isSearching, reduceMotion: reduceMotion), value: isSearching)
    }

    private var cancelTransition: AnyTransition {
        reduceMotion ? .opacity : .move(edge: .trailing).combined(with: .opacity)
    }
}

/// The timing a search's chrome shares, so the bar, the field and Cancel move as one.
enum GroupListSearchMotion {

    /// The bar leaving or returning, with the field, Cancel, the list's lift and the card's fade
    /// following it: in at 0.3 s, out at 0.22 s. Under Reduce Motion it is a short ease rather than a
    /// cut, because UIKit still slides the bar, and a field that cut ahead of it sat under the
    /// returning title for a few frames.
    static func animation(opening: Bool, reduceMotion: Bool) -> Animation {
        reduceMotion ? .smooth(duration: 0.2) : .spring(duration: opening ? 0.3 : 0.22, bounce: 0)
    }

    /// The title and New group button: a fade out from the tap, so the leaving bar doesn't carry them
    /// over the status bar, and no animation back, so they return drawn in the bar as it slides in.
    static func headerFade(hiding: Bool) -> Animation? {
        hiding ? .smooth(duration: 0.15) : nil
    }
}
