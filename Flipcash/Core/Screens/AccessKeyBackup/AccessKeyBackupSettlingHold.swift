//
//  AccessKeyBackupSettlingHold.swift
//  Flipcash
//

import SwiftUI

extension View {

    /// Keeps the Access Key backup prompt from presenting while this view is on screen.
    func holdsAccessKeyBackupPrompt() -> some View {
        modifier(AccessKeyBackupSettlingHold())
    }

    /// Keeps the Access Key backup prompt from presenting while `isPresenting` is true, for a tray
    /// or dialog this view presents itself.
    func holdsAccessKeyBackupPrompt(whilePresenting isPresenting: Bool) -> some View {
        modifier(AccessKeyBackupPresentationHold(isPresenting: isPresenting))
    }
}

private struct AccessKeyBackupPresentationHold: ViewModifier {

    @Environment(AccessKeyBackupCoordinator.self) private var accessKeyBackup
    @State private var isHolding = false

    let isPresenting: Bool

    func body(content: Content) -> some View {
        content
            .onChange(of: isPresenting, initial: true) { _, isPresenting in
                setHolding(isPresenting)
            }
            // A pop back to this screen re-reads the state, since the hold ended when it left.
            .onAppear { setHolding(isPresenting) }
            // A screen that leaves with its tray still open must not keep the prompt held.
            .onDisappear { setHolding(false) }
    }

    private func setHolding(_ hold: Bool) {
        guard hold != isHolding else { return }
        isHolding = hold
        if hold {
            accessKeyBackup.beginLocalPresentation()
        } else {
            accessKeyBackup.endLocalPresentation()
        }
    }
}

private struct AccessKeyBackupSettlingHold: ViewModifier {

    @Environment(AccessKeyBackupCoordinator.self) private var accessKeyBackup

    func body(content: Content) -> some View {
        content
            .onAppear { accessKeyBackup.beginSettling() }
            .onDisappear { accessKeyBackup.endSettling() }
    }
}
