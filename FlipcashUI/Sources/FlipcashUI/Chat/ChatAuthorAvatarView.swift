//
//  ChatAuthorAvatarView.swift
//  FlipcashUI
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

#if canImport(UIKit)
import UIKit
import SwiftUI
import FlipcashCore

/// The small circle in the leading gutter of an attributed transcript row, drawn in UIKit.
///
/// Deliberately not a `UIHostingController` around ``ContactAvatarView``: the transcript recycles
/// its cells, and hosting a SwiftUI view per recycled row costs a view-controller adoption on every
/// dequeue. The three-tier fallback is the same one that view uses — decoded bytes, then the
/// BlurHash, then a monogram over the shared placeholder gradient — reading through the same
/// process-wide caches, so an avatar decoded for a contact list is a hit here.
final class ChatAuthorAvatarView: UIView {

    /// The gutter circle's diameter, a step up from Figma's 24pt (nodes 10125:19169-19184).
    static let size = ChatStyle.authorAvatarSize

    private let imageView = UIImageView()
    private let monogram = UILabel()
    private let gradient = CAGradientLayer()
    /// The Flipcash mark, shown instead of a face or monogram by ``configureAsFlipcash()``.
    private let brandMark = UIImageView()

    override init(frame: CGRect) {
        super.init(frame: frame)

        layer.cornerRadius = Self.size / 2
        layer.masksToBounds = true
        layer.borderWidth = ChatStyle.avatarStrokeWidth
        layer.borderColor = ChatStyle.avatarStroke.resolvedColor(with: traitCollection).cgColor
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: Self, _) in
            self.layer.borderColor = ChatStyle.avatarStroke.resolvedColor(with: self.traitCollection).cgColor
        }

        // The same two stops as `LinearGradient.avatarPlaceholder`, so a monogram in the transcript
        // matches one in a contact list.
        gradient.colors = [
            UIColor(red: 0.25, green: 0.25, blue: 0.25, alpha: 1).cgColor,
            UIColor(red: 0.13, green: 0.13, blue: 0.13, alpha: 1).cgColor,
        ]
        gradient.startPoint = CGPoint(x: 0.5, y: 0)
        gradient.endPoint = CGPoint(x: 0.5, y: 1)
        layer.addSublayer(gradient)

        // Scales the 44pt avatar's 16pt monogram down to this size, the way `ContactAvatarView` does.
        // White in both appearances, because the gradient under it stays dark.
        monogram.font = .default(fixedSize: Self.size * 16 / 44, weight: .bold)
        monogram.textColor = .white
        monogram.textAlignment = .center
        monogram.translatesAutoresizingMaskIntoConstraints = false
        addSubview(monogram)

        imageView.contentMode = .scaleAspectFill
        imageView.clipsToBounds = true
        imageView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(imageView)

        brandMark.image = UIImage.asset(.flipcashLogo).withRenderingMode(.alwaysTemplate)
        brandMark.tintColor = UIColor(Color.textMain)
        brandMark.contentMode = .scaleAspectFit
        brandMark.isHidden = true
        brandMark.translatesAutoresizingMaskIntoConstraints = false
        addSubview(brandMark)

        NSLayoutConstraint.activate([
            brandMark.centerXAnchor.constraint(equalTo: centerXAnchor),
            brandMark.centerYAnchor.constraint(equalTo: centerYAnchor),
            brandMark.widthAnchor.constraint(equalToConstant: Self.size * Self.brandMarkRatio),
            brandMark.heightAnchor.constraint(equalToConstant: Self.size * Self.brandMarkRatio),
            widthAnchor.constraint(equalToConstant: Self.size),
            heightAnchor.constraint(equalToConstant: Self.size),
            monogram.centerXAnchor.constraint(equalTo: centerXAnchor),
            monogram.centerYAnchor.constraint(equalTo: centerYAnchor),
            imageView.leadingAnchor.constraint(equalTo: leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: trailingAnchor),
            imageView.topAnchor.constraint(equalTo: topAnchor),
            imageView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        // The gradient layer is not laid out by Auto Layout, and its implicit resize animation would
        // otherwise drift for a frame when a recycled cell changes size.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        gradient.frame = bounds
        CATransaction.commit()
    }

    /// Draws `author`, using `imageData` when the bytes have arrived. Safe to call on every
    /// reconfigure — a repeat with the same inputs reads the decoded image straight out of the cache.
    func configure(with author: ChatAuthor, imageData: Data?) {
        let key = author.id.uuidString
        if let imageData, let image = ContactAvatarCache.shared.image(forKey: key, data: imageData) {
            imageView.image = image
        } else {
            imageView.image = BlurHashCache.shared.image(for: author.blurhash)
        }
        switch ContactAvatarView.monogram(for: author.name) {
        case .initials(let text):
            monogram.text = text
        case .placeholder:
            // No letters to work with — the gradient alone stands in, rather than the people glyph
            // the full-size avatar draws, which is illegible at this size.
            monogram.text = nil
        }
        isAccessibilityElement = true
        accessibilityTraits = .image
        accessibilityLabel = author.name.isEmpty ? "Contact" : author.name
    }

    /// The mark's share of the circle's width.
    private static let brandMarkRatio: CGFloat = 0.58

    /// Draws the Flipcash mark over the placeholder gradient, for a row the app itself sends.
    func configureAsFlipcash() {
        imageView.image = nil
        monogram.text = nil
        brandMark.isHidden = false
        isAccessibilityElement = false
    }

    /// What activating the face does, for an owner whose face is tappable; nil leaves it inert to
    /// VoiceOver as well.
    var onActivate: (() -> Void)?

    override func accessibilityActivate() -> Bool {
        guard let onActivate else { return false }
        onActivate()
        return true
    }

    /// Clears the image so a recycled row never shows the previous author's face.
    func reset() {
        brandMark.isHidden = true
        imageView.image = nil
        monogram.text = nil
        accessibilityLabel = nil
    }
}
#endif
