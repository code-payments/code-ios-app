//
//  DialogWindow.swift
//  Flipcash
//
//  Created by Raul Riera on 2026-04-01.
//

import SwiftUI
import FlipcashUI

/// A window that presents `session.dialogItem` above all other
/// UI, including sheets. Uses `UIWindow.Level.alert` so it sits
/// on top of the main window regardless of SwiftUI's sheet queue.
final class DialogWindow {

    private var window: PassthroughWindow?

    /// The window the dialog draws in, held for as long as this object lives.
    var hostWindow: UIWindow? { window }

    init(sessionAuthenticator: SessionAuthenticator, windowScene: UIWindowScene, appearance: AppearanceController = .shared) {
        let window = PassthroughWindow(windowScene: windowScene)
        self.window = window

        let rootView = DialogWindowContent(sessionAuthenticator: sessionAuthenticator)

        let host = UIHostingController(rootView: rootView)
        host.view.backgroundColor = .clear

        window.windowLevel = .alert
        appearance.apply(to: window)
        window.rootViewController = host
        window.isHidden = false
    }
}

// MARK: - Content -

private struct DialogWindowContent: View {

    let sessionAuthenticator: SessionAuthenticator

    // Secondary `UIWindow`s don't inherit the main scene's SwiftUI
    // environment; `AppRouter` must be injected explicitly.
    var body: some View {
        if let container = sessionAuthenticator.loggedInContainer {
            DialogPresenter(session: container.session)
                .environment(container.appRouter)
        }
    }
}

private struct DialogPresenter: View {

    @Bindable var session: Session

    var body: some View {
        Color.clear
            .dialog(item: $session.dialogItem)
    }
}

// MARK: - PassthroughWindow -

/// A window that passes through touches unless a presented
/// view (e.g. a sheet) is actually in the hierarchy. This
/// avoids any state-syncing — the decision is based on what
/// UIKit actually has on screen at the time of the touch.
private class PassthroughWindow: UIWindow {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let view = super.hitTest(point, with: event)
        // If the hit lands on the root hosting view itself
        // (the invisible Color.clear), pass through to the
        // main window. Only capture when a sheet or other
        // presented content is the hit target.
        return view == rootViewController?.view ? nil : view
    }
}
