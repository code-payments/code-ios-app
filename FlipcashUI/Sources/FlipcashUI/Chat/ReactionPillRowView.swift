//
//  ReactionPillRowView.swift
//  FlipcashUI
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

#if canImport(UIKit)
import UIKit
import SwiftUI
import FlipcashCore

/// The reaction pills under a bubble: one `ReactionPillView` per emoji, wrapping onto at most two
/// lines, with a trailing "+" that opens the picker. Pills that don't fit collapse into an "N more"
/// pill at the end of the second line, which expands the row to show them all. Collapses to zero height
/// when there are no reactions, so a plain message's layout is unaffected; otherwise it leads with
/// its own gap to the bubble, which the column leaves out (see `installColumn`).
///
/// Counts change live, but order, joins, departures and pill widths change only on the
/// `ReactionSettler`'s beat, and a touch on the row holds it still, so pills don't move under a thumb.
final class ReactionPillRowView: UIView {

    /// Fired with the tapped emoji. Only reachable through a pill whose `canReact` allowed the tap —
    /// see `ReactionPillView.configure`.
    var onToggle: ((String) -> Void)?
    /// Fired on a long press anywhere in the row but the "+" and "N more", with the pill nearest the
    /// finger, to open the reactors sheet.
    var onLongPress: ((String) -> Void)?
    /// Fired when the trailing "+" is tapped, to open the picker. The button is never shown when the
    /// viewer cannot react (see `configure(pills:canReact:)`).
    var onAdd: (() -> Void)?
    /// Fired when the leading "$" is tapped, to pick an emoji to boost. The button is shown only when
    /// `configure(pills:canReact:canBoost:)` allows it.
    var onBoost: (() -> Void)?

    /// The width the cell gives this row, known before the row has been laid out. A freshly configured
    /// cell is measured before its first layout pass, so the line count has to come from this.
    var layoutWidth: CGFloat = 0 {
        didSet { if layoutWidth != oldValue { invalidateIntrinsicContentSize() } }
    }

    /// Whether each line sits against the trailing edge, as under the viewer's own bubbles.
    var hugsTrailingEdge = false {
        didSet { if hugsTrailingEdge != oldValue { setNeedsLayout() } }
    }

    private var pillViews: [ReactionPillView] = []
    private let addButton = ReactionAddButton(icon: .icon(.emojiAddReaction), accessibilityLabel: "Add reaction")
    private let boostButton = ReactionAddButton(title: "$", accessibilityLabel: "Paid reaction")
    private let overflowButton = ReactionOverflowButton()

    /// Whether the viewer has opened the "N more" pill, lifting the two-line cap until the cell is reused.
    private var isExpanded = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        addButton.addTarget(self, action: #selector(addTapped), for: .touchUpInside)
        boostButton.addTarget(self, action: #selector(boostTapped), for: .touchUpInside)
        overflowButton.addTarget(self, action: #selector(overflowTapped), for: .touchUpInside)
        addButton.isHidden = true
        boostButton.isHidden = true
        overflowButton.isHidden = true
        addSubview(addButton)
        addSubview(boostButton)
        addSubview(overflowButton)
        // On the row rather than each pill: a 28 pt pill is easy to miss, and a press in the gaps
        // around it lands on the row, which the transcript's own long press leaves alone.
        let longPress = UILongPressGestureRecognizer(target: self, action: #selector(longPressed))
        longPress.delegate = self
        addGestureRecognizer(longPress)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Whether this row currently has anything to draw — false collapses it to zero height.
    private(set) var isEmpty = true

    /// - Parameters:
    ///   - pills: the message's reactions. The row settles their order itself.
    ///   - canReact: false withholds the trailing "+" and disables tap-to-toggle on existing pills,
    ///     but every pill still draws and long-press still opens the reactors sheet — a group
    ///     previewer's read of a message's reactions is otherwise unchanged.
    ///   - canBoost: whether the leading "$" shows; never without `canReact`.
    func configure(pills: [ReactionPill], canReact: Bool, canBoost: Bool = false) {
        self.canReact = canReact
        self.canBoost = canReact && canBoost
        if settler == nil {
            settler = ReactionSettler(pills: pills, clock: Self.now)
        } else {
            settler?.update(pills)
        }
        render()
        scheduleBeat()
    }

    /// Draws what the settler shows now.
    private func render() {
        let pills = settler?.pills ?? []
        // Kept by emoji, so a count change or a reorder moves the pill that is already there and only
        // an emoji new to the row springs in.
        var reusable = Dictionary(pillViews.map { ($0.emoji, $0) }, uniquingKeysWith: { first, _ in first })
        pillViews = pills.map { settled in
            let emoji = settled.pill.emoji
            let view = reusable.removeValue(forKey: emoji) ?? {
                let view = ReactionPillView()
                addSubview(view)
                if animatesChanges { entering.insert(ObjectIdentifier(view)) }
                return view
            }()
            view.configure(with: settled.pill, countDigits: settled.countDigits, canReact: canReact, animated: animatesChanges)
            view.onTap = canReact ? { [weak self] in self?.resolveTap(.emoji(emoji)) } : nil
            return view
        }
        for view in reusable.values {
            entering.remove(ObjectIdentifier(view))
            if animatesChanges, !view.isHidden, view.frame != .zero {
                exit(view, removing: true)
            } else {
                view.removeFromSuperview()
            }
        }
        showsAdd = canReact && !pills.isEmpty
        showsBoost = canBoost && !pills.isEmpty
        isEmpty = pills.isEmpty
        if animatesChanges { pendingChange = true }
        animatesChanges = true
        setNeedsLayout()
        invalidateIntrinsicContentSize()
    }

    /// Clears the row without animating, for a cell about to draw a different message.
    func prepareForReuse() {
        beatTask?.cancel()
        beatTask = nil
        settler = nil
        graceTarget = nil
        slotFrames = SlotFrames()
        graceSlotFrames = SlotFrames()
        pillViews.forEach { $0.removeFromSuperview() }
        pillViews = []
        exiting.forEach { $0.removeFromSuperview() }
        exiting = []
        entering = []
        for view in [addButton, boostButton, overflowButton] as [UIView] {
            view.layer.removeAllAnimations()
            view.alpha = 1
            view.transform = .identity
        }
        showsAdd = false
        showsBoost = false
        addButton.isHidden = true
        boostButton.isHidden = true
        overflowButton.isHidden = true
        isEmpty = true
        isExpanded = false
        animatesChanges = false
        pendingChange = false
        lastComputedHeight = 0
    }

    // MARK: - Settling

    /// Where the row's order and widths come from; nil until the row first draws a message.
    private var settler: ReactionSettler?
    private var canReact = false
    private var canBoost = false
    private var beatTask: Task<Void, Never>?

    /// Where the pills and the "+" sit in the latest layout, and where they sat before the last beat
    /// changed it, for a tap aimed at the old layout.
    private var slotFrames = SlotFrames()
    private var graceSlotFrames = SlotFrames()
    /// What a tap that began during the tap grace lands on, resolved at touch-down.
    private var graceTarget: TapTarget?

    private struct SlotFrames {
        var pills: [CGRect] = []
        var add: CGRect?
        var boost: CGRect?
    }

    private enum TapTarget {
        case emoji(String)
        case add
        case boost
    }

    private static let clockOrigin = ContinuousClock.now

    private static func now() -> Duration {
        clockOrigin.duration(to: .now)
    }

    /// Sleeps until the settler's next beat, while the row is on screen and has one due.
    private func scheduleBeat() {
        beatTask?.cancel()
        beatTask = nil
        guard window != nil, let due = settler?.nextBeat else { return }
        let delay = max(due - Self.now(), .milliseconds(16))
        beatTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            self?.beat()
        }
    }

    private func beat() {
        let before = slotFrames
        if settler?.settle() == true {
            graceSlotFrames = before
            let height = currentLayout(width: bounds.width).height
            render()
            if currentLayout(width: bounds.width).height != height { resizeCell() }
        }
        scheduleBeat()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        scheduleBeat()
    }

    /// Every touch that lands on the row holds it still, and one during the tap grace is resolved here
    /// against the layout from before the last beat.
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hit = super.hitTest(point, with: event)
        if hit != nil, event?.type == .touches, settler != nil {
            settler?.touch()
            graceTarget = settler?.isInTapGrace == true ? graceTarget(at: point) : nil
        }
        return hit
    }

    private func graceTarget(at point: CGPoint) -> TapTarget? {
        if let slot = graceSlotFrames.pills.firstIndex(where: { $0.contains(point) }) {
            return settler?.hit(slot: slot).map(TapTarget.emoji)
        }
        if let add = graceSlotFrames.add, add.contains(point) { return .add }
        if let boost = graceSlotFrames.boost, boost.contains(point) { return .boost }
        return nil
    }

    private func resolveTap(_ tapped: TapTarget) {
        let target = graceTarget ?? tapped
        graceTarget = nil
        switch target {
        case .emoji(let emoji):
            if canReact { onToggle?(emoji) }
        case .add:
            if canReact { onAdd?() }
        case .boost:
            if canBoost { onBoost?() }
        }
    }

    /// Whether the "+" belongs in the row. Its visibility follows this in `layoutSubviews`, where an
    /// appearance or disappearance can animate at the button's own frame.
    private var showsAdd = false
    /// Whether the "$" leads the row; follows the same rule as `showsAdd`.
    private var showsBoost = false

    /// Set by a reconfigure of a row already on screen and consumed by the next layout pass, which
    /// then animates the difference. Any other pass — a cell resize, a scroll — places items directly.
    private var pendingChange = false

    /// Pills removed from the row that are still animating out. Kept out of `pillViews` so layout
    /// leaves them at the spot they are leaving from.
    private var exiting: [UIView] = []

    /// Scales and fades `view` out where it stands, then removes it or hides it.
    private func exit(_ view: UIView, removing: Bool) {
        view.isUserInteractionEnabled = false
        if removing { exiting.append(view) }
        let scale = Self.reducesMotion ? 1 : ChatMotion.reactionExitScale
        ChatMotion.reactionExit.animate {
            view.alpha = 0
            view.transform = CGAffineTransform(scaleX: scale, y: scale)
        } completion: { [weak self] _ in
            guard let self else { return }
            if removing {
                view.removeFromSuperview()
                exiting.removeAll { $0 === view }
            } else if view.alpha == 0 {
                // Still meant to be gone; a return mid-exit animated it back and left alpha at 1.
                view.isHidden = true
                view.transform = .identity
                view.isUserInteractionEnabled = true
            }
        }
    }

    private static var reducesMotion: Bool { UIAccessibility.isReduceMotionEnabled }

    /// False until the row has drawn its message once, so a cell scrolling in shows the pills it
    /// already had and only a change to them afterwards springs in.
    private var animatesChanges = false

    /// Items placed for the first time, which spring in at their own frame once `layoutSubviews`
    /// has put them there, rather than riding the cell's resize in from wherever they started.
    private var entering: Set<ObjectIdentifier> = []

    /// The height the last `layoutSubviews` pass computed, cached because `intrinsicContentSize` is
    /// asked for before a width is known and must answer something rather than nothing.
    private var lastComputedHeight: CGFloat = 0

    override func layoutSubviews() {
        super.layoutSubviews()
        let layout = currentLayout(width: bounds.width)
        // Only a pass with a real width can place anything usefully.
        let animating = pendingChange && bounds.width > 0
        if bounds.width > 0 { pendingChange = false }
        overflowButton.count = layout.hiddenCount

        var placed: [(UIView, CGRect)] = zip(pillViews, layout.pillFrames).map { ($0, $1) }
        for view in pillViews.dropFirst(layout.pillFrames.count) {
            view.isHidden = true
        }
        if let frame = layout.overflowFrame { placed.append((overflowButton, frame)) }
        if let frame = layout.addFrame { placed.append((addButton, frame)) }
        if let frame = layout.boostFrame { placed.append((boostButton, frame)) }
        if bounds.width > 0 {
            slotFrames = SlotFrames(
                pills: layout.pillFrames.map { $0.offsetBy(dx: 0, dy: Self.topGap) },
                add: layout.addFrame?.offsetBy(dx: 0, dy: Self.topGap),
                boost: layout.boostFrame?.offsetBy(dx: 0, dy: Self.topGap)
            )
        }

        // The buttons leave the way a pill does; a pill folded into "N more" just goes, since the
        // "N more" count changing is what shows where it went.
        for (button, shown) in [(overflowButton as UIView, layout.overflowFrame != nil), (addButton, layout.addFrame != nil), (boostButton, layout.boostFrame != nil)] where !shown && !button.isHidden {
            if animating, button.alpha > 0 {
                exit(button, removing: false)
            } else if !animating {
                button.isHidden = true
            }
        }

        var arrivals: [UIView] = []
        var moves: [(UIView, CGRect)] = []
        for (view, frame) in placed {
            let frame = frame.offsetBy(dx: 0, dy: Self.topGap)
            let arriving = entering.remove(ObjectIdentifier(view)) != nil || view.isHidden || view.alpha < 1
            guard animating else {
                // Other passes run while a change is still animating (the cell resizing around the
                // row), so this corrects only what is actually out of place and leaves motion alone.
                if view.isHidden || view.alpha < 1 {
                    view.layer.removeAllAnimations()
                    view.isHidden = false
                    view.alpha = 1
                    view.transform = .identity
                    view.isUserInteractionEnabled = true
                }
                if !Self.sits(view, at: frame) { Self.place(view, at: frame) }
                continue
            }
            if arriving {
                // Placed outside any enclosing animation (the transcript's batch update), so the item
                // appears where it belongs instead of travelling there across the bubble.
                UIView.performWithoutAnimation {
                    view.isHidden = false
                    view.isUserInteractionEnabled = true
                    if view.alpha == 1 || view.frame == .zero {
                        view.alpha = 0
                        let scale = Self.reducesMotion ? 1 : ChatMotion.reactionEnterScale
                        view.transform = CGAffineTransform(scaleX: scale, y: scale)
                    }
                    Self.place(view, at: frame)
                }
                arrivals.append(view)
            } else if !Self.sits(view, at: frame) {
                moves.append((view, frame))
            }
        }
        // Pills move while the tap grace is open, so a touch on one mid-flight must still count.
        if !moves.isEmpty {
            ChatMotion.reactionReflow.animate(options: .allowUserInteraction) {
                for (view, frame) in moves { Self.place(view, at: frame) }
            }
        }
        if !arrivals.isEmpty {
            ChatMotion.reaction.animate(options: .allowUserInteraction) {
                for view in arrivals {
                    view.alpha = 1
                    view.transform = .identity
                }
            }
        }
        let height = isEmpty ? 0 : Self.topGap + layout.height
        if height != lastComputedHeight {
            lastComputedHeight = height
            invalidateIntrinsicContentSize()
        }
    }

    /// Whether `view` already rests at `frame`. Compared through bounds and center, because `frame`
    /// is undefined while an arrival or exit still carries a transform.
    private static func sits(_ view: UIView, at frame: CGRect) -> Bool {
        view.bounds.size == frame.size && view.center == CGPoint(x: frame.midX, y: frame.midY)
    }

    private static func place(_ view: UIView, at frame: CGRect) {
        view.bounds = CGRect(origin: .zero, size: frame.size)
        view.center = CGPoint(x: frame.midX, y: frame.midY)
        view.layoutIfNeeded()
    }

    private func currentLayout(width: CGFloat) -> ReactionRowLayout {
        guard !isEmpty else { return ReactionRowLayout(pillFrames: [], overflowFrame: nil, addFrame: nil, hiddenCount: 0, height: 0) }
        return ReactionRowLayout.make(
            leadingSize: showsBoost ? Self.buttonSize : nil,
            pillSizes: pillViews.map { $0.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize) },
            addSize: showsAdd ? Self.buttonSize : nil,
            overflowSize: { ReactionOverflowButton.size(for: $0) },
            width: width,
            maxLines: isExpanded ? nil : Self.maxLines,
            trailing: hugsTrailingEdge
        )
    }

    private static let maxLines = 2
    private static var buttonSize: CGSize { CGSize(width: ChatStyle.scaledPillHeight, height: ChatStyle.scaledPillHeight) }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        guard !isEmpty else { return .zero }
        return CGSize(width: size.width, height: Self.topGap + currentLayout(width: size.width).height)
    }

    /// Width is always whatever the column stack hands this view (`noIntrinsicMetric`). Height is
    /// measured against the width the row has, or will have (`layoutWidth`), so the first measure of
    /// a cell and the transcript's resize for a reaction change both see the real line count.
    override var intrinsicContentSize: CGSize {
        guard !isEmpty else { return CGSize(width: UIView.noIntrinsicMetric, height: 0) }
        let width = bounds.width > 0 ? bounds.width : layoutWidth
        let height: CGFloat
        if width > 0 {
            height = Self.topGap + currentLayout(width: width).height
        } else {
            height = lastComputedHeight > 0 ? lastComputedHeight : Self.topGap + Self.buttonSize.height
        }
        return CGSize(width: UIView.noIntrinsicMetric, height: height)
    }

    /// The gap between the bubble and the first line of pills — the column's own spacing, which the
    /// column leaves out above this row so an empty row adds nothing.
    private static var topGap: CGFloat { ChatStyle.pillGap }

    @objc private func addTapped() {
        resolveTap(.add)
    }

    @objc private func boostTapped() {
        resolveTap(.boost)
    }

    @objc private func longPressed(_ recognizer: UILongPressGestureRecognizer) {
        guard recognizer.state == .began,
              let emoji = longPressEmoji(at: recognizer.location(in: self)) else { return }
        onLongPress?(emoji)
    }

    /// The emoji a long press at `point` opens the reactors sheet for: the pill under the finger, or
    /// the nearest one. Nil on the "+" or "N more", which keep their own touches.
    func longPressEmoji(at point: CGPoint) -> String? {
        for button in [addButton, boostButton, overflowButton] as [UIView] where !button.isHidden && button.frame.contains(point) {
            return nil
        }
        return pillViews
            .filter { !$0.isHidden }
            .min { Self.distance(from: point, to: $0) < Self.distance(from: point, to: $1) }?
            .emoji
    }

    /// Measured through bounds and center, because `frame` is undefined while a pill carries a transform.
    private static func distance(from point: CGPoint, to view: UIView) -> CGFloat {
        let dx = max(abs(point.x - view.center.x) - view.bounds.width / 2, 0)
        let dy = max(abs(point.y - view.center.y) - view.bounds.height / 2, 0)
        return hypot(dx, dy)
    }

    @objc private func overflowTapped() {
        isExpanded = true
        pendingChange = true
        resizeCell()
    }

    /// Animates the enclosing cell to the row's new height.
    private func resizeCell() {
        invalidateIntrinsicContentSize()
        setNeedsLayout()
        // The transcript re-measures a cell only when its content view's intrinsic size is invalidated,
        // and animates the new height only inside a batch update run on a spring.
        var view: UIView? = superview
        while let current = view, !(current is UICollectionViewCell) { view = current.superview }
        guard let cell = view as? UICollectionViewCell else { return }
        cell.contentView.invalidateIntrinsicContentSize()
        var container: UIView? = cell.superview
        while let current = container, !(current is UICollectionView) { container = current.superview }
        let collectionView = container as? UICollectionView
        ChatMotion.reactionReflow.animate(options: .allowUserInteraction) {
            collectionView?.performBatchUpdates(nil)
            self.layoutIfNeeded()
        }
    }
}

extension ReactionPillRowView: UIGestureRecognizerDelegate {
    /// Keeps the long press off the "+" and "N more", so holding one still fires it on release.
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        longPressEmoji(at: touch.location(in: self)) != nil
    }
}

/// Where each item of a pill row goes: the visible pills in order, then the "N more" pill standing in
/// for the rest, then the "+" button. Pure geometry, so the line cap and overflow can be tested
/// without views.
struct ReactionRowLayout: Equatable {
    var pillFrames: [CGRect]
    var overflowFrame: CGRect?
    var addFrame: CGRect?
    /// Where the leading "$" goes, when the row shows one.
    var boostFrame: CGRect? = nil
    /// How many pills the "N more" pill stands in for; zero when every pill is shown.
    var hiddenCount: Int
    var height: CGFloat

    static var spacing: CGFloat { ChatStyle.pillGap }

    /// Lays the pills out within `maxLines` lines of `width`, or on as many lines as they need when
    /// `maxLines` is nil. When they don't all fit, as many pills as leave room for the "N more" pill (and
    /// the "+", if given) stay, and the rest collapse into it. A `leadingSize` item, if given, goes first.
    static func make(
        leadingSize: CGSize? = nil,
        pillSizes: [CGSize],
        addSize: CGSize?,
        overflowSize: (Int) -> CGSize,
        width: CGFloat,
        maxLines: Int?,
        trailing: Bool
    ) -> ReactionRowLayout {
        let leader = leadingSize.map { [$0] } ?? []
        let trailer = addSize.map { [$0] } ?? []
        let lead = leader.count
        func layout(_ fit: (frames: [CGRect], height: CGFloat), shown: Int, overflow: Bool) -> ReactionRowLayout {
            let body = Array(fit.frames.dropFirst(lead))
            return ReactionRowLayout(
                pillFrames: Array(body.prefix(shown)),
                overflowFrame: overflow ? body[shown] : nil,
                addFrame: addSize == nil ? nil : fit.frames.last,
                boostFrame: leadingSize == nil ? nil : fit.frames.first,
                hiddenCount: pillSizes.count - shown,
                height: fit.height
            )
        }
        if let full = flow(leader + pillSizes + trailer, width: width, maxLines: maxLines, trailing: trailing) {
            return layout(full, shown: pillSizes.count, overflow: false)
        }
        for shown in stride(from: pillSizes.count - 1, through: 0, by: -1) {
            let sizes = leader + Array(pillSizes.prefix(shown)) + [overflowSize(pillSizes.count - shown)] + trailer
            guard let fit = flow(sizes, width: width, maxLines: maxLines, trailing: trailing) else { continue }
            return layout(fit, shown: shown, overflow: true)
        }
        // Narrower than a single "N more" and "+": show only those rather than nothing.
        let fit = flow(leader + [overflowSize(pillSizes.count)] + trailer, width: width, maxLines: nil, trailing: trailing)!
        return layout(fit, shown: 0, overflow: true)
    }

    /// Flows `sizes` left to right, wrapping whenever the next item would overflow `width`, or `nil`
    /// if that takes more than `maxLines` lines. Each line is pushed to the trailing edge when
    /// `trailing` is set.
    private static func flow(_ sizes: [CGSize], width: CGFloat, maxLines: Int?, trailing: Bool) -> (frames: [CGRect], height: CGFloat)? {
        var lines: [[Int]] = [[]]
        var x: CGFloat = 0
        for (index, size) in sizes.enumerated() {
            if x > 0, x + size.width > width {
                lines.append([])
                x = 0
            }
            lines[lines.count - 1].append(index)
            x += size.width + spacing
        }
        if let maxLines, lines.count > maxLines { return nil }

        var frames = [CGRect](repeating: .zero, count: sizes.count)
        var y: CGFloat = 0
        for line in lines where !line.isEmpty {
            let lineWidth = line.map { sizes[$0].width }.reduce(0, +) + spacing * CGFloat(line.count - 1)
            let lineHeight = line.map { sizes[$0].height }.max() ?? 0
            var x = trailing ? max(0, width - lineWidth) : 0
            for index in line {
                frames[index] = CGRect(origin: CGPoint(x: x, y: y), size: sizes[index])
                x += sizes[index].width + spacing
            }
            y += lineHeight + spacing
        }
        return (frames, max(0, y - spacing))
    }
}

/// The "N more" pill standing in for the reactions past the second line; tapping it shows them all.
private final class ReactionOverflowButton: UIControl {

    private static var height: CGFloat { ChatStyle.scaledPillHeight }
    private static var horizontalPadding: CGFloat { ChatStyle.pillLeadingPadding }
    private static var font: UIFont { .default(size: ChatStyle.pillCountSize, weight: .semibold) }

    private let label = UILabel()

    /// Set on every layout pass of the row, which is also when the text size is current.
    var count = 0 {
        didSet {
            label.font = Self.font
            label.text = Self.title(for: count)
            accessibilityLabel = "Show \(count) more reactions"
        }
    }

    private static func title(for count: Int) -> String { "\(count) more" }

    /// The pill's size when it reads "`count` more".
    static func size(for count: Int) -> CGSize {
        let textWidth = (title(for: count) as NSString).size(withAttributes: [.font: font]).width
        return CGSize(width: ceil(textWidth) + horizontalPadding * 2, height: height)
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = ChatStyle.pillFill
        clipsToBounds = true
        label.font = Self.font
        label.textColor = ChatStyle.secondaryText
        label.textAlignment = .center
        addSubview(label)
        isAccessibilityElement = true
        accessibilityTraits = .button
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isHighlighted: Bool {
        didSet { alpha = isHighlighted ? 0.6 : 1 }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // Its height follows the text size, so the round ends are set from the laid-out height.
        layer.cornerRadius = bounds.height / 2
        label.frame = bounds
    }
}

/// The row's round button at pill height: the trailing "+" that opens the picker, or the leading
/// "$" that starts a paid reaction. Bare unless `ChatStyle.addReactionGlass` puts it on a glass
/// circle. Built from a glass effect view rather than `UIButton.Configuration.glass()`, whose
/// platter lays itself out larger than a 28pt frame.
private final class ReactionAddButton: UIControl {

    /// Grows with the pill, keeping the glyph's share of the circle the default size draws.
    private static var iconSize: CGFloat {
        ChatStyle.addReactionIconSize * ChatStyle.scaledPillHeight / ChatStyle.pillHeight
    }
    /// The pre-iOS 26 disc: white at 18% in dark, Apple's system fill in light.
    private static let flatFill = UIColor(Color(light: Color(r: 120, g: 120, b: 128, o: 0.2), dark: .white.opacity(0.18)))

    private let surface: UIView
    private let icon: UIImageView?
    private let label: UILabel?

    convenience init(icon image: UIImage?, accessibilityLabel: String) {
        self.init(icon: UIImageView(image: image), label: nil, accessibilityLabel: accessibilityLabel)
    }

    convenience init(title: String, accessibilityLabel: String) {
        let label = UILabel()
        label.text = title
        label.font = AppFont.default(size: ChatStyle.pillCountSize, weight: .semibold).uiFont
        label.adjustsFontForContentSizeCategory = true
        label.textColor = ChatStyle.secondaryText
        label.textAlignment = .center
        self.init(icon: nil, label: label, accessibilityLabel: accessibilityLabel)
    }

    private init(icon: UIImageView?, label: UILabel?, accessibilityLabel: String) {
        if #available(iOS 26, *) {
            let glass = UIVisualEffectView(effect: UIGlassEffect(style: .regular))
            glass.cornerConfiguration = .capsule()
            surface = glass
        } else {
            surface = UIView()
            surface.backgroundColor = Self.flatFill
            surface.clipsToBounds = true
        }
        self.icon = icon
        self.label = label
        super.init(frame: .zero)
        surface.isUserInteractionEnabled = false
        addSubview(surface)
        if let icon {
            icon.contentMode = .scaleAspectFit
            icon.tintColor = ChatStyle.secondaryText
            addSubview(icon)
        }
        if let label { addSubview(label) }
        isAccessibilityElement = true
        accessibilityTraits = .button
        self.accessibilityLabel = accessibilityLabel
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isHighlighted: Bool {
        didSet { alpha = isHighlighted ? 0.6 : 1 }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        surface.isHidden = !ChatStyle.addReactionGlass
        surface.frame = bounds
        surface.layer.cornerRadius = bounds.height / 2
        icon?.frame = CGRect(
            x: (bounds.width - Self.iconSize) / 2, y: (bounds.height - Self.iconSize) / 2,
            width: Self.iconSize, height: Self.iconSize
        )
        label?.frame = bounds
    }
}
#endif
