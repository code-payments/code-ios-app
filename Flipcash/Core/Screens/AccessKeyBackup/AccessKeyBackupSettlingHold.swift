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
}

private struct AccessKeyBackupSettlingHold: ViewModifier {

    @Environment(AccessKeyBackupCoordinator.self) private var accessKeyBackup

    func body(content: Content) -> some View {
        content
            .onAppear { accessKeyBackup.beginSettling() }
            .onDisappear { accessKeyBackup.endSettling() }
    }
}
