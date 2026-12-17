//
//  SupportContact.swift
//  Flipcash
//

import UIKit
import FlipcashUI

/// Contact Support on the Help page: hands a blank email draft addressed to support to the
/// user's mail app, and shows the address with Copy when nothing can take it. The app sends nothing.
enum SupportContact {

    /// The support inbox the draft is addressed to.
    static let address = ProfileSettingsCopy.Settings.supportEmail

    /// The draft: addressed to support, with no subject, body or attachment.
    static var draftURL: URL {
        var components = URLComponents()
        components.scheme = "mailto"
        components.path = address
        return components.url!
    }

    /// Asks `open` to hand the draft to the system, and calls `onFallback` when the system reports
    /// that nothing took it.
    static func start(
        open: (URL, @escaping (_ accepted: Bool) -> Void) -> Void,
        onFallback: @escaping () -> Void
    ) {
        open(draftURL) { accepted in
            if !accepted {
                onFallback()
            }
        }
    }

    /// The tray shown when no mail app can take the draft: the address, then Copy, which puts the
    /// address on `pasteboard` and calls `onCopied`, then Cancel.
    static func fallbackTray(
        pasteboard: UIPasteboard,
        onCopied: @escaping () -> Void
    ) -> DialogItem {
        .info(
            title: ProfileSettingsCopy.Tray.contactSupportTitle,
            subtitle: address
        ) {
            DialogAction.standard(ProfileSettingsCopy.Settings.copy) {
                pasteboard.string = address
                onCopied()
            }
            DialogAction.cancel()
        }
    }
}
