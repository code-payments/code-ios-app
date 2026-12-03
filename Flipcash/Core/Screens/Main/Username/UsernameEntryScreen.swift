//
//  UsernameEntryScreen.swift
//  Flipcash
//

import SwiftUI
import FlipcashCore
import FlipcashUI

private let logger = Logger(label: "flipcash.username")

/// Claiming a handle, and changing one (Figma node 9442:103254). Shaped after
/// `ProfileNameScreen`, which is the existing screen of this kind — one field,
/// one button.
///
/// It owns its text rather than reading it from the environment the way
/// `ProfileNameScreen` does: that screen shares state with a following photo
/// step, and this flow has no second step.
struct UsernameEntryScreen: View {

    /// Seeds the field when the user already has a handle, so "Change Username"
    /// opens on what they have rather than on an empty box.
    let currentUsername: Username?

    @Environment(Container.self) private var container
    @Environment(Session.self) private var session
    @Environment(AppRouter.self) private var router

    @FocusState private var isFocused: Bool
    @State private var input: String = ""
    @State private var submitTask: Task<Void, Never>?
    @State private var dialog: DialogItem?

    /// Drives the Next button: spinner while claiming, then the checkmark the
    /// rest of the app shows on a completed action.
    @State private var buttonState: ButtonState = .normal

    private static let validator = UsernameValidator()

    /// True while the submission is in flight, including the checkmark hold at
    /// the end of it, so the field stays locked through the confirmation.
    private var isSubmitting: Bool { submitTask != nil }

    var body: some View {
        Background(color: .backgroundMain) {
            VStack(alignment: .leading, spacing: 0) {
                Text("Enter username")
                    .font(.appTextLarge)
                    .foregroundStyle(Color.textMain)
                    .padding(.top, 20)

                TextField("Username", text: $input)
                    .font(.appDisplayMedium)
                    .foregroundStyle(Color.textMain)
                    .focused($isFocused)
                    .hardwareKeyboardFocus($isFocused)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.next)
                    .onSubmit(submit)
                    // Lowercases as they type, per the spec's "auto lower case
                    // the username, even if they type upper case". Nothing else
                    // is filtered: Too Short, Too Long and Invalid Characters
                    // are dialogs raised on Next, and a field that refused those
                    // inputs would make three of the six drawn dialogs dead code.
                    .onChange(of: input) { _, latest in
                        let lowered = latest.lowercased()
                        if lowered != latest { input = lowered }
                    }
                    .padding(.top, 32)
                    .disabled(isSubmitting)
                    .accessibilityIdentifier("username-field")

                Text("This is how you'll be uniquely identified on the platform")
                    .font(.appTextSmall)
                    .foregroundStyle(Color.textSecondary)
                    .padding(.top, 8)

                Spacer()

                Button(action: submit) {
                    ButtonStateLabel(currentUsername == nil ? "Next" : "Save", state: buttonState)
                }
                .buttonStyle(.filled)
                .disabled(!canSubmit || isSubmitting)
                .accessibilityIdentifier("username-next-button")
                .bottomEdgePadding()
            }
            .padding(.horizontal, 20)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .navigationBarTitleDisplayMode(.inline)
        .dialog(item: $dialog)
        .onAppear { input = currentUsername?.value ?? "" }
        .focusAfterPush($isFocused)
        // Leaving abandons the submission: its only continuation pops a stack
        // this screen no longer sits on.
        .onDisappear { submitTask?.cancel() }
    }

    /// The server's USD minimum in the display currency, or nil before user flags have loaded.
    private var minimumBalance: FiatAmount? {
        guard let minimum = session.userFlags?.usernameMinBalance else { return nil }
        return session.displayCurrency.amount(.usd(minimum.decimalValue))
    }

    /// Enabled for anything non-empty that isn't the handle they already hold,
    /// unlike `ProfileNameScreen`'s validity-gated button: the rejections are
    /// the point of this one, so it has to be reachable while the input is bad.
    private var canSubmit: Bool {
        guard !input.isEmpty else { return false }
        guard let current = currentUsername?.value else { return true }
        // Compared through the validator so a change the validator normalizes
        // away — a stray space, a different case — isn't treated as an edit.
        return Self.validator.validate(input)?.value != current
    }

    private func submit() {
        guard !isSubmitting else { return }

        if let failure = Self.validator.failure(for: input) {
            dialog = .usernameValidation(failure)
            return
        }

        guard let username = Self.validator.validate(input) else { return }

        // Only a replacement is confirmed. A first claim gives nothing up, and
        // its button says Next because it is a step in setting the profile up.
        if currentUsername != nil {
            dialog = .confirmProfileChange(.username) { claim(username) }
            return
        }

        claim(username)
    }

    private func claim(_ username: Username) {
        buttonState = .loading
        submitTask = Task {
            defer { submitTask = nil }

            do {
                try await container.flipClient.setUsername(
                    username,
                    owner: session.ownerKeyPair
                )
                Analytics.profileFieldSaved(.username)
                try await session.updateProfile()

                buttonState = .success
                // Same beat onboarding holds its checkmark for, so the
                // confirmation is seen before the screen pops.
                try? await Task.delay(milliseconds: 500)

                guard !Task.isCancelled else { return }
                router.popTopmost()

            } catch let error as ErrorProfile {
                buttonState = .normal
                guard !Task.isCancelled else { return }
                logger.info("Username rejected", metadata: ["error": "\(error)"])

                // Captured unconditionally: `ErrorProfile.reportingLevel` already
                // files every rejection as `.info` — a breadcrumb, never a page —
                // and only `.unknown` as `.error`. Gating the call here would
                // duplicate that classification in a second place.
                ErrorReporting.captureError(error, reason: "Failed to set username")

                dialog = .usernameSubmission(error, minimum: minimumBalance) {
                    router.presentAddMoney(.general, source: .usernameShortfall)
                }

            } catch {
                buttonState = .normal
                guard !Task.isCancelled else { return }
                logger.error("Failed to set username", metadata: ["error": "\(error)"])
                ErrorReporting.captureError(error, reason: "Failed to set username")
                dialog = .usernameGenericFailure
            }
        }
    }
}
