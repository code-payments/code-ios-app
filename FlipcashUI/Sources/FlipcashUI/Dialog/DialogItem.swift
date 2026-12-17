import Foundation

public struct DialogItem: Identifiable {

    public let id: UUID
    public let style: Dialog.Style
    public let title: String?
    public let subtitle: String?
    public let dismissable: Bool
    public let actions: [DialogAction]
    public let tracked: Bool

    /// Runs when the dialog leaves the screen by any means — an action button,
    /// the Cancel button, or a scrim tap — so callers can tear down state the
    /// dialog was fronting regardless of how the user dismissed it.
    public let onDismiss: (() -> Void)?

    /// A checkbox drawn between the subtitle and the actions, or `nil` for none.
    public let checkbox: DialogCheckbox?

    /// Whether the tray shows its X beside a Cancel or other secondary action; see ``closeButton()``.
    public let showsCloseButton: Bool

    init(
        style: Dialog.Style,
        title: String?,
        subtitle: String?,
        dismissable: Bool,
        tracked: Bool,
        onDismiss: (() -> Void)? = nil,
        checkbox: DialogCheckbox? = nil,
        showsCloseButton: Bool = false,
        @ActionBuilder actions: () -> [DialogAction]
    ) {
        self.id          = UUID()
        self.style       = style
        self.title       = title
        self.subtitle    = subtitle
        self.dismissable = dismissable
        self.tracked     = tracked
        self.onDismiss   = onDismiss
        self.checkbox    = checkbox
        self.showsCloseButton = showsCloseButton
        self.actions     = actions()
    }

    /// Returns a copy that runs `handler` on dismissal, in addition to any
    /// existing handler.
    public func onDismiss(perform handler: @escaping () -> Void) -> DialogItem {
        let existing = onDismiss
        return DialogItem(
            style: style,
            title: title,
            subtitle: subtitle,
            dismissable: dismissable,
            tracked: tracked,
            onDismiss: { existing?(); handler() },
            checkbox: checkbox,
            showsCloseButton: showsCloseButton,
            actions: { actions }
        )
    }

    /// Returns a copy with an unchecked checkbox labelled `label`; each action is told whether it
    /// was ticked when tapped.
    public func checkbox(_ label: String) -> DialogItem {
        DialogItem(
            style: style,
            title: title,
            subtitle: subtitle,
            dismissable: dismissable,
            tracked: tracked,
            onDismiss: onDismiss,
            checkbox: DialogCheckbox(label: label),
            showsCloseButton: showsCloseButton,
            actions: { actions }
        )
    }

    /// Returns a copy whose tray shows its X (labelled Close) even when the actions include
    /// Cancel. A dialog that is not dismissable still shows no X.
    public func closeButton() -> DialogItem {
        DialogItem(
            style: style,
            title: title,
            subtitle: subtitle,
            dismissable: dismissable,
            tracked: tracked,
            onDismiss: onDismiss,
            checkbox: checkbox,
            showsCloseButton: true,
            actions: { actions }
        )
    }
}

extension DialogItem: TrayCloseButtonOption {}

/// A checkbox row inside a dialog. It starts unchecked each time the dialog is shown.
public struct DialogCheckbox: Equatable {

    /// The text beside the box.
    public let label: String

    public init(label: String) {
        self.label = label
    }
}
