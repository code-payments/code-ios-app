//
//  ChatColumnCell.swift
//  FlipcashUI
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

#if canImport(UIKit)
import UIKit
import SwiftUI
import FlipcashCore

/// Base for a chat row that stacks a content view above an optional `ChatReceiptView` in a vertical
/// column, hugging the leading or trailing edge by sender. A subclass builds its content view (a
/// bubble or a card), hands it to `installColumn(content:)` from `init`, then calls `updateColumn(for:)`
/// from its own `configure`. The receipt collapses out of the column when the message carries none.
///
/// The column spans the full row and the stack's `alignment` does the hugging, rather than the column
/// hugging its content with one floating edge. A floating edge made the column's width the receipt's
/// for short messages, so clearing the receipt moved the column sideways by the difference and only
/// left the bubble still because the bubble's offset inside the stack moved the other way by exactly
/// as much. That cancellation holds on final values; mid-animation it is three separate layer
/// animations, and any one of them off the others' curve slides the bubble sideways.
public class ChatColumnCell: UICollectionViewCell {

    private let receipt = ChatReceiptView()
    /// The "Edited" marker on the metadata line, for a row that has no bubble to put it in. Hidden
    /// on every other cell, which draws the marker inside the bubble as it always has.
    private let editedMarker = EditedMarker.makeLabel()
    private let metadata = ChatMetadataRow()
    private let column = UIStackView()
    /// The author's name above the first bubble of a run, in an attributed transcript. Hidden — and
    /// so collapsed out of the column — in every DM.
    private let authorName = UILabel()
    /// The author's face in the leading gutter, beside the first bubble of a run. A sibling of the
    /// column rather than a child of it, so the gutter's width is a leading inset on the column and
    /// a tall avatar can't grow a short-bubble row. It travels with the column under a reply swipe.
    private let authorAvatar = ChatAuthorAvatarView()
    /// The send time in the trailing column the timestamp reveal opens. A sibling of the column, so
    /// it stays put while sent bubbles slide over to make room for it. VoiceOver reads the time from
    /// the bubble instead, so this label stays out of the accessibility tree.
    private let timeLabel = UILabel()
    /// Whether this row is the viewer's own: only those slide under the reveal.
    private var isSentBySelf = false
    private var replyOffset: CGFloat = 0
    /// The column's leading inset, widened to clear the gutter on an attributed incoming row.
    private var columnLeading: NSLayoutConstraint?
    /// The subclass's content view, kept so the retry recognizer can restrict itself to the visible
    /// row — the column spans the full width, so its own bounds are not the hit area.
    private var content: UIView?

    /// Fired when the user taps a failed row to retry; the argument is the message's stable id.
    var onRetry: ((String) -> Void)?
    /// Fired when the user taps the gutter face; the argument is that author's user id.
    var onAuthorTap: ((UserID) -> Void)?
    /// The accessibility identifier on every row's gutter face, matching Android's
    /// `transcript_member_avatar` tag.
    static let authorAvatarIdentifier = "transcript-member-avatar"
    /// Who the gutter face currently belongs to, so the tap knows whose profile to open. Nil on
    /// every row that draws no face.
    private var authorID: UserID?
    /// The message's stable id while this row is failed and tappable; nil otherwise.
    private var retryID: String?
    /// Tap-to-retry recognizer, enabled only while this row is failed so non-failed bubbles don't
    /// consume taps (and a future single-tap affordance isn't pre-empted).
    private var retryTap: UITapGestureRecognizer?
    /// The id of the message this cell currently renders. The receipt animates only when the
    /// *same* row changes in place; a recycled cell reconfigured for a different id sets its line
    /// directly, so it never replays this cell's prior line (a reused failed cell flashing red).
    private var currentMessageID: String?
    /// The typing row's copies fading out over this row as it grows out of the typing bubble.
    private var typingRemnants: [UIView] = []

    /// Stacks `content` above the receipt and pins the column to all four edges of the contentView,
    /// so the cell self-sizes to the content plus the receipt line. Call once, from the subclass's
    /// `init`, after the content view exists.
    ///
    /// - Parameter accessory: an optional view stacked directly below `content` and above the
    ///   receipt — the reaction pill row. It stays in the column at zero height when empty and
    ///   carries its own gap to `content`, so it grows in place under the bubble rather than
    ///   joining the stack from wherever it last sat.
    func installColumn(content: UIView, accessory: UIView? = nil) {
        self.content = content
        column.axis = .vertical
        column.spacing = 4
        // The name sits 4pt above the bubble — the column's own spacing — and is set in
        // `configure` from `ChatStyle`, indented to line up with the bubble's text.
        authorName.isHidden = true
        column.addArrangedSubview(authorName)
        column.addArrangedSubview(content)
        if let accessory {
            column.addArrangedSubview(accessory)
            column.setCustomSpacing(0, after: content)
        }
        metadata.axis = .horizontal
        // The two pieces are set in the same 11pt type, so centring them reads as one line without
        // asking a stack for a baseline that `ChatReceiptView` — a plain view around two faces — does
        // not vend.
        metadata.alignment = .center
        metadata.spacing = Self.metadataSpacing
        metadata.isLayoutMarginsRelativeArrangement = true
        metadata.directionalLayoutMargins = .zero
        editedMarker.isHidden = true
        // Nothing else on a bare row says the message was edited: its body skips the reservation run
        // the bubble's marker hides behind. A hidden label is out of the accessibility tree anyway,
        // so this speaks only on the rows that show it.
        editedMarker.isAccessibilityElement = true
        metadata.addArrangedSubview(editedMarker)
        metadata.addArrangedSubview(receipt)
        // Neither the cell nor its content view clips, so a cleared line can fade out below the row
        // as it collapses; `prepareForReuse`'s `reset()` takes the copy away with the row.
        receipt.exitHost = contentView
        metadata.isHidden = true
        column.addArrangedSubview(metadata)
        column.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(column)

        // The whole bubble + status line is the retry target (a generous hit area vs. the thin receipt
        // line). The recognizer is enabled only for a failed row (see updateColumn), so non-failed
        // bubbles don't consume taps and keep their long-press copy menu. It sits on the column rather
        // than the content view because a failed link row disables its bubble's interaction to stop
        // URL taps, which would otherwise take the retry with it.
        let tap = UITapGestureRecognizer(target: self, action: #selector(retryTapped))
        tap.isEnabled = false
        tap.delegate = self
        column.addGestureRecognizer(tap)
        retryTap = tap

        authorAvatar.translatesAutoresizingMaskIntoConstraints = false
        authorAvatar.isHidden = true
        // The face opens its owner's profile. Its own recognizer rather than the cell's, so it stays
        // independent of the retry tap on the column and of whatever the bubble does with a touch.
        authorAvatar.isUserInteractionEnabled = true
        authorAvatar.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(authorTapped)))
        authorAvatar.onActivate = { [weak self] in self?.authorTapped() }
        // The face has no text of its own, and its label is the name label's text, so a UI driver
        // needs an id to reach it.
        authorAvatar.accessibilityIdentifier = Self.authorAvatarIdentifier
        contentView.addSubview(authorAvatar)

        timeLabel.translatesAutoresizingMaskIntoConstraints = false
        timeLabel.font = AppFont.default(size: 12, weight: .medium).uiFont
        timeLabel.adjustsFontForContentSizeCategory = true
        timeLabel.textColor = Self.revealedTimeColor
        timeLabel.textAlignment = .right
        timeLabel.isAccessibilityElement = false
        timeLabel.alpha = 0
        contentView.addSubview(timeLabel)

        let leading = column.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: Self.rowInset)
        columnLeading = leading
        // The column sits at the top and never stretches past its content. The row's height is the
        // layout's to decide, and it can hold a row at a height the content no longer wants — a
        // receipt that cleared, a card that shrank — until it re-measures. A bottom pinned `equalTo`
        // would pass that surplus into the stack, whose `.fill` distribution gives it to the
        // lowest-hugging arranged subview: the bubble, which would draw its chrome tall around
        // unchanged text. Held at `lessThanOrEqualTo`, the surplus falls below the column as
        // transparent row instead. Nothing pulls the column down to meet it: this is the only
        // constraint the row's height needs, since it is what stops the fitting height
        // `preferredLayoutAttributesFitting` asks for from shrinking past the content, and at 749 it
        // still outranks the `.fittingSizeLevel` that measurement asks with.
        //
        // The other direction is why it is not required. The transcript lays a row out at an
        // estimated height before it has measured it, and that estimate is shorter than a row with a
        // card. Required, the limit would have to be met, and the card's proportions and its pins to
        // the bubble's sides are required too — leaving the bubble's width as the only thing the
        // solver can take. It would collapse the bubble, and the text view's container would carry
        // that width into the next measurement and wrap one line into three. Below the width
        // constraint's own priority, a row that is too short simply overflows.
        let columnBottom = column.bottomAnchor.constraint(lessThanOrEqualTo: contentView.bottomAnchor)
        columnBottom.priority = .defaultHigh - 1
        NSLayoutConstraint.activate([
            leading,
            column.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -Self.rowInset),
            column.topAnchor.constraint(equalTo: contentView.topAnchor),
            columnBottom,
            // Leading and top only, with the view's own size constraints doing the rest: an avatar
            // pinned at both ends would set a floor on the row's fitting height, and
            // `preferredLayoutAttributesFitting` would grow every short bubble to the gutter. The
            // top it follows is the content view's, not the column's, so the face lines up with the
            // first bubble of the run rather than with the author name above it.
            authorAvatar.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: Self.rowInset),
            authorAvatar.topAnchor.constraint(equalTo: content.topAnchor),
            timeLabel.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -ChatTimestampReveal.trailingMargin),
            timeLabel.widthAnchor.constraint(equalToConstant: ChatTimestampReveal.columnWidth),
            timeLabel.centerYAnchor.constraint(equalTo: content.centerYAnchor),
        ])
        applyOffsets()
    }

    /// The time the reveal column shows for this row, or nil for a row that shows none — a deleted
    /// message, or one built without a send time.
    nonisolated static func revealedTime(for message: ChatMessage) -> String? {
        switch message.content {
        case .deleted:
            return nil
        case .text, .cash, .shareProfile, .media, .unavailable, .paymentRequest:
            return message.sentAt?.formattedTime()
        }
    }

    /// The transcript's side margin, and the avatar gutter's own leading inset.
    public static var rowInset: CGFloat { ChatStyle.rowInset }

    /// Between "Edited" and the receipt — the same gap the receipt sets between its own two halves.
    private static let metadataSpacing: CGFloat = 4

    /// The author name's tint. Figma names every speaker in the same 50% white (node 9764:15123)
    /// rather than the per-person colour the quote panel uses, so a run of different senders reads
    /// as one transcript instead of a palette. Black at 60% in light, for 4.5:1.
    private static let authorNameColor = ChatStyle.quietText
    private static let revealedTimeColor = ChatStyle.uiInk(dark: 0.6, light: 0.6)

    /// A group author's name, indented by the bubble's text inset so it lines up with the text
    /// below it rather than with the bubble's edge.
    private static func authorNameText(_ name: String) -> NSAttributedString {
        let style = NSMutableParagraphStyle()
        style.firstLineHeadIndent = ChatStyle.bubblePaddingX
        style.headIndent = ChatStyle.bubblePaddingX
        return NSAttributedString(string: name, attributes: [
            .font: UIFont.default(size: ChatStyle.authorNameSize, weight: ChatStyle.authorNameWeight),
            .foregroundColor: Self.authorNameColor,
            .paragraphStyle: style,
        ])
    }

    /// What an attributed incoming row gives up to the gutter: the circle plus the 8pt Figma puts
    /// between it and the bubble. Read by the layout to keep the bubble's max width proportional to
    /// the space the row actually has. Held in FlipcashCore, where a photo prefetch reads it too.
    public static let authorGutterWidth = ChatPhotoBubbleLayout.authorGutterWidth

    /// Whether a drag starting at this point, in the cell's own coordinates, may reply to the row.
    ///
    /// The bubble always answers yes, wherever it sits. The strip beside it at the row's leading
    /// edge does not: in an attributed transcript that strip is the author's face, whose own tap
    /// target it must stay, and on every other row it is empty transcript beside a bubble that hugs
    /// the far edge — nothing the finger was reaching for, in the band the screen-edge back gesture
    /// also starts in. One rule covers both, because where the bubble sits is what tells them apart.
    func allowsReplySwipe(at point: CGPoint) -> Bool {
        guard point.x < Self.rowInset + Self.authorGutterWidth else { return true }
        guard let content else { return false }
        let bubble = content.convert(content.bounds, to: self)
        return point.x >= bubble.minX && point.x <= bubble.maxX
    }

    /// How far the row's content is dragged towards the trailing edge by the reply swipe.
    ///
    /// It moves the column and the gutter avatar, not the content view. `UICollectionViewCell.layoutSubviews` assigns
    /// `contentView.frame` on every pass, which cancels a transform there — and between ChatLayout's
    /// invalidations and the subview the swipe parents to the row, that pass runs often enough during
    /// a drag that the row never visibly moves. Auto Layout positions the column through `center` and
    /// `bounds`, which a transform composes with rather than fights — the same holds for the
    /// avatar.
    var swipeOffset: CGFloat {
        get { replyOffset }
        set {
            replyOffset = newValue
            applyOffsets()
        }
    }

    /// How far the timestamp reveal is open, from 0 to `ChatTimestampReveal.travel`. A sent
    /// row's column moves left by it; every row's time fades in from the trailing edge with it.
    var revealOffset: CGFloat = 0 {
        didSet { applyOffsets() }
    }

    /// Both drags move the same column, and their settles can overlap, so they sum into one
    /// transform rather than each overwriting the other's.
    private func applyOffsets() {
        let columnX = replyOffset - (isSentBySelf ? revealOffset : 0)
        column.transform = columnX == 0 ? .identity : CGAffineTransform(translationX: columnX, y: 0)
        // The face is part of the row, not furniture behind it, so it moves with the bubble it
        // belongs to rather than sliding out from under its own run.
        authorAvatar.transform = replyOffset == 0 ? .identity : CGAffineTransform(translationX: replyOffset, y: 0)
        let hidden = ChatTimestampReveal.travel - revealOffset
        timeLabel.transform = hidden == 0 ? .identity : CGAffineTransform(translationX: hidden, y: 0)
        // Fades in with the drag; the label's own color caps it at `revealedTimeColor`.
        timeLabel.alpha = revealOffset / ChatTimestampReveal.travel
    }

    /// Self-sizes on height alone, at the width the layout asked for. The column spans the row, so
    /// the default implementation's compressed horizontal fit measures the cell at its content width
    /// instead — a width the layout then discards, having already forced the row to full width.
    public override func preferredLayoutAttributesFitting(_ layoutAttributes: UICollectionViewLayoutAttributes) -> UICollectionViewLayoutAttributes {
        let width = layoutAttributes.frame.width
        let height = contentView.systemLayoutSizeFitting(
            CGSize(width: width, height: 0),
            withHorizontalFittingPriority: .required,
            verticalFittingPriority: .fittingSizeLevel
        ).height
        layoutAttributes.frame.size = CGSize(width: width, height: height)
        return layoutAttributes
    }

    public override func prepareForReuse() {
        super.prepareForReuse()
        // A row recycled mid-swipe (or while the swipe's settle animation is still running) would
        // otherwise be dequeued still translated sideways, and draw its new message offset.
        swipeOffset = 0
        revealOffset = 0
        isSentBySelf = false
        timeLabel.text = nil
        landGrowFromTyping()
        currentMessageID = nil
        retryID = nil
        retryTap?.isEnabled = false
        // Clear the line so a recycled cell never carries its prior row's text into the next use,
        // or animates away from it.
        receipt.reset()
        receipt.alpha = 1
        contentView.alpha = 1
        editedMarker.isHidden = true
        metadata.isHidden = true
        // Same for the attribution: a recycled cell would otherwise draw the previous author's name
        // and face for the frame before `updateColumn` runs.
        authorName.isHidden = true
        authorName.text = nil
        authorAvatar.isHidden = true
        authorAvatar.reset()
        authorID = nil
        columnLeading?.constant = Self.rowInset
    }

    /// Hides the row while a sent request's ticket flies to it (see ``TicketFlight``); the flier
    /// draws it until ``revealLanding(fade:receiptFade:)``.
    func holdForLanding() {
        contentView.alpha = 0
    }

    /// Shows a landed row: fading it in over `fade`, or at once when it is 0, then its receipt over
    /// `receiptFade`. `completion` runs when the last of those fades ends (at once when none runs),
    /// including when an animation is cut short.
    final func revealLanding(fade: TimeInterval, receiptFade: TimeInterval, completion: (@MainActor @Sendable () -> Void)? = nil) {
        receipt.alpha = receiptFade > 0 ? 0 : 1
        let fadesReceipt = receiptFade > 0
        if fade > 0 {
            UIView.animate(withDuration: fade) {
                self.contentView.alpha = 1
            } completion: { _ in
                if !fadesReceipt { completion?() }
            }
        } else {
            contentView.alpha = 1
        }
        guard fadesReceipt else {
            if fade <= 0 { completion?() }
            return
        }
        UIView.animate(withDuration: receiptFade, delay: fade) {
            self.receipt.alpha = 1
        } completion: { _ in
            completion?()
        }
    }

    /// Sets the status line and hugs the column to the sender's edge. Call from `configure`. The line
    /// itself comes from the mapping (`message.receipt`) and renders itself; the cell only decides
    /// whether the update animates, and makes a failed row tappable to retry.
    ///
    /// - Parameter showsEditedMarker: draws "Edited" on the metadata line, to the left of the
    ///   receipt. Only a row with no bubble asks for this; every other cell draws the marker inside
    ///   its bubble.
    func updateColumn(for message: ChatMessage, authorImageData: Data? = nil, showsEditedMarker: Bool = false) {
        // Cross-fade the receipt only when the *same* row changes in place (Delivered→Read, the settling
        // line revealing, the line leaving for a newer row). A recycled or freshly dequeued cell renders a different row, so its line is set
        // directly — otherwise the cross-fade would replay this cell's prior line (a reused failed cell
        // flashing red "Not Delivered" before resolving to the real line).
        let isInPlaceUpdate = currentMessageID == message.id
        currentMessageID = message.id
        // A failed row is the only interactive/red one — every signal keys off that single condition.
        retryID = message.isFailed ? message.messageID : nil
        retryTap?.isEnabled = message.isFailed
        receipt.setReceipt(message.receipt, animated: isInPlaceUpdate && window != nil)
        receipt.reserveLine(message.reservesReceipt)
        // Outside the batch update's animation, though the row's resize still rides it. A stack view
        // hiding an arranged subview inside an animation first lays itself out without animation at a
        // halfway height (the row at zero, its spacing kept), then animates on from there. The
        // column's centre animates from where it really was but its height from that halfway point,
        // so its top, and the bubble on it, drops by half the difference and eases back: the row
        // giving its receipt to a newer one visibly bobs.
        UIView.performWithoutAnimation {
            editedMarker.isHidden = !showsEditedMarker
            // Collapsed when it holds neither piece, or the column's 4pt spacing leaves a gap under
            // every row that carries no metadata at all.
            metadata.isHidden = editedMarker.isHidden && receipt.isHidden
        }
        // The receipt carries its own trailing padding inside its faces; a marker standing alone has
        // none, and would sit 10pt further out than the line it replaces.
        metadata.directionalLayoutMargins.trailing = receipt.isHidden ? ChatReceiptView.trailingPadding : 0
        column.alignment = message.sender == .me ? .trailing : .leading
        isSentBySelf = message.sender == .me
        timeLabel.text = Self.revealedTime(for: message)
        applyOffsets()
        updateAttribution(for: message, authorImageData: authorImageData)
    }

    /// Names the author above the first bubble of their run and puts their face beside that same
    /// bubble, the way Figma draws a group transcript. `message.author` is nil in every DM and on the
    /// viewer's own rows, which collapses both back to the plain layout.
    private func updateAttribution(for message: ChatMessage, authorImageData: Data?) {
        // The gutter belongs to the transcript, not to the rows that happen to draw a face: it is
        // held open for every incoming row of a group chat — the middle of a run, and a row whose
        // sender no roster could name — so the bubbles share one leading edge instead of stepping
        // in and out as faces come and go.
        let reservesAuthorGutter = message.isAttributedTranscript && message.sender != .me
        columnLeading?.constant = reservesAuthorGutter ? Self.rowInset + Self.authorGutterWidth : Self.rowInset

        guard let author = message.author, message.sender != .me else {
            authorName.isHidden = true
            authorName.text = nil
            authorAvatar.isHidden = true
            authorAvatar.reset()
            authorID = nil
            return
        }
        authorID = author.id

        // The name opens a run. A roster that doesn't name this sender draws no label rather than an
        // empty line, which would read as stray padding above the bubble.
        authorName.attributedText = Self.authorNameText(author.name)
        authorName.isHidden = message.isContinuationFromPrevious || author.name.isEmpty

        // The face opens the run with the name, so a run reads as one speaker with one avatar rather
        // than a column of repeated thumbnails.
        authorAvatar.isHidden = message.isContinuationFromPrevious
        if !authorAvatar.isHidden {
            authorAvatar.configure(with: author, imageData: authorImageData)
            authorAvatar.accessibilityTraits = [.image, .button]
        }
    }

    // MARK: - Growing out of the typing bubble

    private static let growKey = "typingGrow"

    /// Plays this row's arrival as the typing bubble growing into it: the chrome grows out of the
    /// dots bubble on `spring`, the content fades in after `textDelay` over `textFade`, the dots
    /// fade out where they stood over `remnantFade`, and the author's face travels over from the
    /// typists' stack on `spring`.
    ///
    /// Core Animation throughout, with nothing changed on the model: this runs just after the
    /// transcript's batch update, whose `UIView` spring any view animation here would join.
    func grow(
        from handoff: ChatTypingHandoff,
        on spring: ChatSpring,
        textDelay: TimeInterval,
        textFade: TimeInterval,
        remnantFade: TimeInterval
    ) {
        guard let content, window != nil else { return }
        UIView.performWithoutAnimation { contentView.layoutIfNeeded() }
        let now = CACurrentMediaTime()

        let chrome = content as? BubbleBackgroundView
            ?? content.subviews.lazy.compactMap { $0 as? BubbleBackgroundView }.first
        if let chrome, chrome.isDrawingBubble {
            chrome.grow(from: chrome.convert(handoff.bubbleFrame, from: nil), on: spring)
        }

        // Everything the bubble carries, and the name above it, arrives by opacity alone.
        let carried = content === chrome ? content.subviews : content.subviews.filter { $0 !== chrome }
        var arriving = carried + [authorName, metadata].filter { !$0.isHidden }

        if !authorAvatar.isHidden, let from = handoff.faceFrame {
            let start = contentView.convert(from, from: nil)
            let travel = CGPoint(x: start.midX - authorAvatar.center.x, y: start.midY - authorAvatar.center.y)
            // Additive, so the reply swipe's transform and any layout pass keep composing with it.
            let move = spring.layerAnimation(keyPath: "position", from: NSValue(cgPoint: travel), to: NSValue(cgPoint: .zero))
            move.isAdditive = true
            authorAvatar.layer.add(move, forKey: Self.growKey)
        } else if !authorAvatar.isHidden {
            arriving.append(authorAvatar)
        }

        for view in arriving where view.alpha > 0 {
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0
            fade.toValue = view.layer.opacity
            fade.beginTime = now + textDelay
            fade.duration = max(textFade, 0.01)
            fade.fillMode = .backwards
            fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
            view.layer.add(fade, forKey: Self.growKey)
        }

        for remnant in handoff.remnants {
            let view = remnant.view
            UIView.performWithoutAnimation {
                view.isUserInteractionEnabled = false
                view.frame = contentView.convert(remnant.frame, from: nil)
                view.alpha = 0
                contentView.addSubview(view)
            }
            typingRemnants.append(view)
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 1
            fade.toValue = 0
            fade.duration = max(remnantFade, 0.01)
            fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
            CATransaction.begin()
            CATransaction.setCompletionBlock { [weak self, weak view] in
                view?.removeFromSuperview()
                self?.typingRemnants.removeAll { $0 === view }
            }
            view.layer.add(fade, forKey: Self.growKey)
            CATransaction.commit()
        }
    }

    /// Lands a grow from the typing bubble still in flight, for a cell being recycled.
    private func landGrowFromTyping() {
        typingRemnants.forEach { $0.removeFromSuperview() }
        typingRemnants = []
        authorAvatar.layer.removeAnimation(forKey: Self.growKey)
        authorName.layer.removeAnimation(forKey: Self.growKey)
        metadata.layer.removeAnimation(forKey: Self.growKey)
        guard let content else { return }
        for view in [content] + content.subviews {
            view.layer.removeAnimation(forKey: Self.growKey)
            (view as? BubbleBackgroundView)?.cancelGrow()
        }
    }

    // MARK: - Test hooks

    /// The copies of the typing row still fading out over this one.
    var fadingTypingRemnants: [UIView] { typingRemnants }
    /// The gutter face, for watching it travel over from the typing row.
    var authorFace: UIView { authorAvatar }
    /// The author's name above the bubble.
    var authorNameLabel: UIView { authorName }

    @objc private func retryTapped() {
        guard let retryID else { return }
        onRetry?(retryID)
    }

    /// Whether `point`, in the cell's coordinates, lands on the visible author avatar. A subclass that
    /// scopes `point(inside:with:)` to its card includes this, or the avatar beside the card can't be tapped.
    func authorAvatarContains(_ point: CGPoint) -> Bool {
        !authorAvatar.isHidden && authorAvatar.convert(authorAvatar.bounds, to: self).contains(point)
    }

    @objc private func authorTapped() {
        guard let authorID else { return }
        onAuthorTap?(authorID)
    }
}

extension ChatColumnCell: UIGestureRecognizerDelegate {

    /// Keeps retry to the row the user can see. The column spans the full width so its frame doesn't
    /// move when the receipt collapses, which leaves the empty half of the row inside its bounds.
    public func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        let point = touch.location(in: column)
        return (content.map { $0.frame.contains(point) } ?? false) || (!metadata.isHidden && metadata.frame.contains(point))
    }
}

/// The line under a row's content: an optional "Edited" marker and the receipt, trailing-aligned so
/// the two read as one piece of metadata.
///
/// A subclass only so it can refuse the implicit geometry animation, for the same reason
/// `ChatReceiptView` does: an arranged subview revealed inside a batch update otherwise springs in
/// from the stack's origin, and nesting the receipt a level deeper would let showing or hiding
/// "Edited" drag the Delivered→Read swap sideways. `transform` and `opacity` still fall through, so
/// the faces animate as they always did.
private final class ChatMetadataRow: UIStackView {

    override func action(for layer: CALayer, forKey event: String) -> CAAction? {
        if layer === self.layer, event == "position" || event == "bounds" {
            return NSNull()
        }
        return super.action(for: layer, forKey: event)
    }
}
#endif
