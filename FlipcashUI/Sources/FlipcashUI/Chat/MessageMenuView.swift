//
//  MessageMenuView.swift
//  FlipcashUI
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

#if canImport(UIKit)
import UIKit
import SwiftUI

/// The action list under a long-pressed bubble, drawn like a system context menu on a Liquid Glass
/// platter. Rows come from the message's `UIAction`s, so the menu and its tests share one mapping.
/// A row can be tapped, or reached by dragging the pressing finger onto it and lifting. A divider
/// sets the destructive rows apart from the ones above them.
final class MessageMenuView: UIView {

    /// Fired with the chosen action, before it is performed.
    var onSelect: ((UIAction) -> Void)?

    static let width: CGFloat = 250
    private static let rowHeight: CGFloat = 44
    private static let verticalInset: CGFloat = 8
    private static let horizontalInset: CGFloat = 16
    private static let iconWidth: CGFloat = 24
    private static let cornerRadius: CGFloat = 24
    private static let dividerHeight: CGFloat = 13
    /// The muted, non-interactive row above the actions that carries the message's full send time.
    private static let headerHeight: CGFloat = 32
    /// The header's muted ink.
    private static let headerColor = ChatStyle.uiInk(dark: 0.6, light: 0.6)

    private let actions: [UIAction]
    private let surface: UIView
    private var rows: [UIControl] = []
    private let selection = UISelectionFeedbackGenerator()

    /// The menu's size for `actions`, with room for `header` above them when there is one.
    static func size(for actions: [UIAction], header: String? = nil) -> CGSize {
        let dividers = CGFloat(dividerIndices(in: actions).count)
        let headerRow: CGFloat = header == nil ? 0 : headerHeight
        return CGSize(
            width: width,
            height: headerRow + CGFloat(actions.count) * rowHeight + dividers * dividerHeight + verticalInset * 2
        )
    }

    /// Where the dividers go: before the first destructive action when a non-destructive one comes
    /// before it, and before any non-destructive action that follows a destructive one. That second
    /// case is the moderation rows, which trail Report; the destructive Remove that follows Silence
    /// stays in their group.
    private static func dividerIndices(in actions: [UIAction]) -> Set<Int> {
        var indices: Set<Int> = []
        var seenDestructive = actions.first?.attributes.contains(.destructive) ?? false
        for (index, action) in actions.enumerated() where index > 0 {
            let destructive = action.attributes.contains(.destructive)
            let previous = actions[index - 1].attributes.contains(.destructive)
            if destructive, !seenDestructive, !previous { indices.insert(index) }
            if !destructive, previous { indices.insert(index) }
            seenDestructive = seenDestructive || destructive
        }
        return indices
    }

    /// - Parameter header: the message's full send time, drawn muted above the actions; nil draws
    ///   no header. It is not a row: dragging or tapping onto it selects nothing.
    init(actions: [UIAction], header: String? = nil) {
        self.actions = actions
        if #available(iOS 26, *) {
            let glass = UIVisualEffectView(effect: UIGlassEffect(style: .regular))
            glass.cornerConfiguration = .uniformCorners(radius: .fixed(Self.cornerRadius))
            surface = glass
        } else {
            surface = UIVisualEffectView(effect: UIBlurEffect(style: .systemThickMaterial))
            surface.layer.cornerRadius = Self.cornerRadius
            surface.layer.cornerCurve = .continuous
            surface.clipsToBounds = true
        }
        super.init(frame: CGRect(origin: .zero, size: Self.size(for: actions, header: header)))

        surface.frame = bounds
        surface.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(surface)
        let content = (surface as? UIVisualEffectView)?.contentView ?? surface

        let dividerIndices = Self.dividerIndices(in: actions)
        var y = Self.verticalInset
        if let header {
            let label = UILabel(frame: CGRect(
                x: Self.horizontalInset,
                y: y,
                width: bounds.width - Self.horizontalInset * 2,
                height: Self.headerHeight
            ))
            label.text = header
            // The menu is laid out on fixed row heights, so its header keeps its size.
            label.font = .default(fixedSize: 13, weight: .regular)
            label.textColor = Self.headerColor
            label.autoresizingMask = [.flexibleWidth]
            label.isAccessibilityElement = true
            label.accessibilityTraits = .staticText
            content.addSubview(label)
            y += Self.headerHeight
        }
        for (index, action) in actions.enumerated() {
            if dividerIndices.contains(index) {
                let hairline: CGFloat = 0.5
                let divider = UIView(frame: CGRect(
                    x: Self.horizontalInset,
                    y: y + (Self.dividerHeight - hairline) / 2,
                    width: bounds.width - Self.horizontalInset * 2,
                    height: hairline
                ))
                divider.backgroundColor = .separator
                divider.autoresizingMask = [.flexibleWidth]
                content.addSubview(divider)
                y += Self.dividerHeight
            }
            let row = Self.row(for: action)
            row.frame = CGRect(x: 0, y: y, width: bounds.width, height: Self.rowHeight)
            y += Self.rowHeight
            row.autoresizingMask = [.flexibleWidth]
            row.tag = index
            row.addTarget(self, action: #selector(rowTapped), for: .touchUpInside)
            content.addSubview(row)
            rows.append(row)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private static func row(for action: UIAction) -> UIControl {
        let destructive = action.attributes.contains(.destructive)
        let tint: UIColor = destructive ? UIColor(Color.textError) : .label
        let row = MenuRow()
        row.accessibilityLabel = action.title
        row.accessibilityTraits = .button
        row.isAccessibilityElement = true

        let icon = UIImageView(image: action.image?.withRenderingMode(.alwaysTemplate))
        icon.tintColor = tint
        icon.contentMode = .center
        icon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(font: .preferredFont(forTextStyle: .body))
        let title = UILabel()
        title.text = action.title
        title.textColor = tint
        title.font = .preferredFont(forTextStyle: .body)
        title.adjustsFontForContentSizeCategory = true

        for view in [icon, title] {
            view.translatesAutoresizingMaskIntoConstraints = false
            view.isUserInteractionEnabled = false
            row.addSubview(view)
        }
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: horizontalInset),
            icon.widthAnchor.constraint(equalToConstant: iconWidth),
            icon.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            title.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 12),
            title.trailingAnchor.constraint(lessThanOrEqualTo: row.trailingAnchor, constant: -horizontalInset),
            title.centerYAnchor.constraint(equalTo: row.centerYAnchor),
        ])
        return row
    }

    @objc private func rowTapped(_ row: UIControl) {
        select(at: row.tag)
    }

    /// Highlights the row under `point` (in this view's space) as a pressing finger drags over it.
    func track(_ point: CGPoint) {
        let index = rowIndex(at: point)
        for row in rows where row.isHighlighted != (row.tag == index) {
            row.isHighlighted = row.tag == index
            if row.isHighlighted { selection.selectionChanged() }
        }
    }

    /// Chooses the row under `point` (in this view's space) as a dragging finger lifts; returns
    /// whether there was one.
    @discardableResult
    func release(at point: CGPoint) -> Bool {
        rows.forEach { $0.isHighlighted = false }
        guard let index = rowIndex(at: point) else { return false }
        select(at: index)
        return true
    }

    private func rowIndex(at point: CGPoint) -> Int? {
        rows.first { $0.frame.contains(convert(point, to: $0.superview)) }?.tag
    }

    private func select(at index: Int) {
        guard actions.indices.contains(index) else { return }
        onSelect?(actions[index])
    }
}

/// A menu row, which shades itself while highlighted.
private final class MenuRow: UIControl {
    override var isHighlighted: Bool {
        didSet { backgroundColor = isHighlighted ? UIColor.label.withAlphaComponent(0.12) : .clear }
    }
}
#endif
