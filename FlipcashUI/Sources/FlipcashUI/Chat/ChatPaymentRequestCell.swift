//
//  ChatPaymentRequestCell.swift
//  FlipcashUI
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

#if canImport(UIKit)
import UIKit
import SwiftUI
import FlipcashCore

/// A recycled cell for a group payment request widget: the request card on the neutral money card
/// (shared `BubbleBackgroundView` chrome). A tap on the row opens the request's details.
public final class ChatPaymentRequestCell: ChatColumnCell {

    public static let reuseIdentifier = "ChatPaymentRequestCell"

    /// The designed card width; a narrower transcript caps it.
    static let designedWidth: CGFloat = 290

    /// The card's width at `traits`' text size: ``designedWidth`` up to the default size, and wider
    /// with the text above it so its title keeps whole words, never past `maxWidth`.
    static func width(maxWidth: CGFloat, traits: UITraitCollection) -> CGFloat {
        let category = traits.preferredContentSizeCategory
        let width = category > .large
            ? UIFontMetrics(forTextStyle: .body).scaledValue(for: designedWidth, compatibleWith: traits)
            : designedWidth
        return min(width, maxWidth)
    }

    private static let padding: CGFloat = 16

    private let card = BubbleBackgroundView()
    private let reactionRow = ReactionPillRowView()
    private let content: any UIView & UIContentView
    private var cardWidthConstraint: NSLayoutConstraint!
    private var reactionRowWidthConstraint: NSLayoutConstraint!
    /// The card's height at its width: a hosting view's intrinsic height is its unwrapped one, so a
    /// title that wraps would otherwise be measured a line short and clipped.
    private var fittedHeightConstraint: NSLayoutConstraint!
    private var shown: ChatPaymentRequestContent?
    /// The paid payers' pictures the card last drew, so a picture landing redraws it.
    private var shownAvatars: [UserID: Data] = [:]

    public override init(frame: CGRect) {
        // Made with the content type `draw` sets later: a hosting content view traps when handed a
        // configuration of a different content type.
        content = UIHostingConfiguration { PaymentRequestCard(content: nil) }
            .margins(.all, Self.padding)
            .makeContentView()
        super.init(frame: frame)

        card.translatesAutoresizingMaskIntoConstraints = false
        content.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(content)

        installColumn(content: card, accessory: reactionRow)
        reactionRow.onToggle = { [weak self] emoji in self?.onReactionTap?(emoji) }
        reactionRow.onLongPress = { [weak self] emoji in self?.onReactionLongPress?(emoji) }
        reactionRow.onAdd = { [weak self] in self?.onReactionAdd?() }
        reactionRow.onBoost = { [weak self] in self?.onReactionBoost?() }

        cardWidthConstraint = card.widthAnchor.constraint(equalToConstant: Self.designedWidth)
        reactionRowWidthConstraint = reactionRow.widthAnchor.constraint(equalToConstant: Self.designedWidth)
        fittedHeightConstraint = content.heightAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([
            cardWidthConstraint,
            reactionRowWidthConstraint,
            content.topAnchor.constraint(equalTo: card.topAnchor),
            content.bottomAnchor.constraint(equalTo: card.bottomAnchor),
            content.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: card.trailingAnchor),
        ])
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Fired when the viewer taps a reaction pill — the argument is the toggled emoji.
    var onReactionTap: ((String) -> Void)?
    /// Fired on a long-press of a reaction pill, to open the reactors sheet scoped to that emoji.
    var onReactionLongPress: ((String) -> Void)?
    /// Fired when the trailing "+" is tapped, to open the picker.
    var onReactionAdd: (() -> Void)?
    /// Called when the viewer taps the leading "$" to pay for a reaction.
    var onReactionBoost: (() -> Void)?
    /// Called with the request's id when the viewer taps a ticket's Pay button.
    var onPay: ((Data) -> Void)?

    /// Scopes the row's touch target to the card, not the full-width cell.
    public override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        card.convert(card.bounds, to: self).contains(point) || reactionRow.convert(reactionRow.bounds, to: self).contains(point)
            || authorAvatarContains(point)
    }

    public override func prepareForReuse() {
        super.prepareForReuse()
        shown = nil
        shownAvatars = [:]
        reactionRow.prepareForReuse()
    }

    /// - Parameter maxWidth: the widest the card may be; the designed width caps it from above.
    /// - Parameter avatars: pictures by user id; a group ticket draws its paid payers' from these.
    public func configure(with message: ChatMessage, maxWidth: CGFloat, authorImageData: Data? = nil, avatars: [UserID: Data] = [:]) {
        guard case .paymentRequest(let request) = message.content else { return }
        let width = Self.width(maxWidth: maxWidth, traits: .current)
        cardWidthConstraint.constant = width
        reactionRowWidthConstraint.constant = width

        let radius = ChatStyle.cardRadius
        // A money card keeps every corner round inside a run: it is its own object, not a bubble.
        // A ticket draws its own notched fill, so its chrome is bare: the mask and the attention
        // flash stay.
        let isTicket = request.card?.ticket != nil
        card.apply(
            fill: ChatStyle.cardFill,
            radii: RectangleCornerRadii(topLeading: radius, bottomLeading: radius, bottomTrailing: radius, topTrailing: radius),
            bare: isTicket,
            identity: message.id
        )
        reactionRow.layoutWidth = width
        reactionRow.hugsTrailingEdge = message.sender == .me
        reactionRow.configure(pills: message.reactions, canReact: message.canReact, canBoost: message.canBoost)
        updateColumn(for: message, authorImageData: authorImageData)

        // A reconfigure in place (a grouping or reaction change) keeps the card it drew.
        let paidAvatars = avatars.filter { id, _ in request.paidFaces.contains { $0.id == id } }
        if shown != request || shownAvatars != paidAvatars {
            shown = request
            shownAvatars = paidAvatars
            let requestID = request.requestID
            content.configuration = UIHostingConfiguration {
                PaymentRequestCard(
                    content: request.card,
                    placeholderTitle: request.placeholderTitle,
                    paidFaces: request.paidFaces,
                    avatars: paidAvatars,
                    onPay: { [weak self] in self?.onPay?(requestID) }
                )
            }
                .margins(.all, isTicket ? 0 : Self.padding)
            accessibilityTraits.insert(.button)
        }
        fitContent(toWidth: width)
    }

    /// Pins the hosted card to its height at `width`, which the text size can change in place.
    private func fitContent(toWidth width: CGFloat) {
        fittedHeightConstraint.constant = content.systemLayoutSizeFitting(
            CGSize(width: width, height: UIView.layoutFittingCompressedSize.height),
            withHorizontalFittingPriority: .required,
            verticalFittingPriority: .fittingSizeLevel
        ).height.rounded(.up)
        fittedHeightConstraint.isActive = true
    }
}

extension ChatPaymentRequestCell: BubbleCarrying {
    /// The card, not the cell: the cell spans the full row.
    var liftPreviewView: UIView { card }
    var liftPreviewMaskingPath: UIBezierPath? { card.maskingPath }

    func flashAttention(startedAt start: CFTimeInterval) { card.flashAttention(startedAt: start) }
}
#endif
