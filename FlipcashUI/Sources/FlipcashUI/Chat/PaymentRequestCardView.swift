//
//  PaymentRequestCardView.swift
//  FlipcashUI
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import SwiftUI
import FlipcashCore

/// The request card for a split: "Request", the title, the progress line and bar, and the status line. `nil`
/// content draws the frame with placeholder lines while the request loads. A `placeholderTitle`
/// marks the title as still sealed: the title line alone draws redacted, sized to it, so the card
/// keeps its height and its other lines when the title arrives.
public struct PaymentRequestCard: View {

    let content: ChatPaymentRequestContent.Card?
    let placeholderTitle: String?
    let paidFaces: [ChatAuthor]
    let avatars: [UserID: Data]
    let onPay: (() -> Void)?

    /// A card whose content carries a ticket draws as a ``PaymentRequestTicketView``, whose Pay
    /// button calls `onPay`; a split keeps this card. `paidFaces` and `avatars` name and picture a
    /// group ticket's paid payers.
    public init(
        content: ChatPaymentRequestContent.Card?,
        placeholderTitle: String? = nil,
        paidFaces: [ChatAuthor] = [],
        avatars: [UserID: Data] = [:],
        onPay: (() -> Void)? = nil
    ) {
        self.content = content
        self.placeholderTitle = placeholderTitle
        self.paidFaces = paidFaces
        self.avatars = avatars
        self.onPay = onPay
    }

    public var body: some View {
        if let ticket = content?.ticket {
            PaymentRequestTicketView(ticket: ticket, placeholderTitle: placeholderTitle, paidFaces: paidFaces, avatars: avatars, onPay: onPay)
        } else {
            card
        }
    }

    @ViewBuilder
    private var card: some View {
        // A collection has no total, so its card leads with what's been paid and its amount each
        // is the quiet line.
        let isCollection = content.map { $0.fraction == nil } ?? false
        let knownTitle = placeholderTitle == nil ? content?.title : nil

        VStack(alignment: .leading, spacing: 8) {
            Text("Request")
                .font(.appTextSmall)
                .foregroundStyle(Color.textSecondary)

            Text(knownTitle ?? placeholderTitle ?? PaymentRequestText.placeholderFiller)
                .font(isCollection ? AppFont.appTextSmall : AppFont.appTextLarge)
                .foregroundStyle(isCollection ? Color.textSecondary : Color.textMain)
                .lineLimit(2)
                .redacted(reason: knownTitle == nil ? .placeholder : [])

            Text(content?.progressLine ?? "$0 paid, $0 requested")
                .font(isCollection ? AppFont.appTextLarge : AppFont.appTextSmall)
                .foregroundStyle(isCollection ? Color.textMain : Color.textSecondary)

            if let content {
                if let fraction = content.fraction {
                    PaymentRequestProgressBar(fraction: fraction, isEnded: content.isEnded)
                }
                if !content.statusLine.isEmpty {
                    statusText(content.statusLine)
                }
            } else {
                PaymentRequestProgressBar(fraction: 0, isEnded: false)
                statusText("0 days left to pay")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .redacted(reason: content == nil ? .placeholder : [])
        .opacity(content?.isEnded == true ? 0.5 : 1)
        .requestMotion(value: content?.isEnded)
        // The label is spelled out so a redacted title's placeholder is never spoken.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Self.spokenText(content: content, placeholderTitle: placeholderTitle))
    }

    /// What VoiceOver reads for the card: "Request", the title once known, the progress line and the
    /// status line. A sealed title is left out, as on request rows; a loading card reads "Request".
    static func spokenText(content: ChatPaymentRequestContent.Card?, placeholderTitle: String?) -> String {
        let knownTitle = placeholderTitle == nil ? content?.title : nil
        return ["Request", knownTitle ?? "", content?.progressLine ?? "", content?.statusLine ?? ""]
            .filter { !$0.isEmpty }
            .joined(separator: ", ")
    }

    private func statusText(_ line: String) -> some View {
        Text(line)
            .font(.appTextSmall)
            .foregroundStyle(Color.textSecondary)
    }
}

/// A capsule filled left to right with a request's paid fraction.
public struct PaymentRequestProgressBar: View {

    let fraction: Double
    let isEnded: Bool

    public init(fraction: Double, isEnded: Bool) {
        self.fraction = fraction
        self.isEnded = isEnded
    }

    public var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.textMain.opacity(0.15))
                Capsule()
                    .fill(isEnded ? Color.textSecondary : Color.success)
                    .frame(width: proxy.size.width * max(0, min(1, fraction)))
            }
        }
        .frame(height: 6)
        .requestMotion(value: fraction)
        .requestMotion(value: isEnded)
        .accessibilityHidden(true)
    }
}

// MARK: - Ticket -

/// The ticket card for a collection in a private group or a tip DM: one fill with two real notches
/// cut out at a perforation. Above it the "Request" label with the amount (or "Closed" in green) on
/// one row, the title and the From line; below it who has paid, then Pay, the viewer's payment or the requester's
/// total. VoiceOver reads it as one element, with Pay as its action.
///
/// The ticket draws its own fill, so a host lays it on no background of its own: the chat cell
/// draws its bubble bare, and the creation tray passes its row fill.
public struct PaymentRequestTicketView: View {

    let ticket: PaymentRequestTicket
    let fill: Color
    let placeholderTitle: String?
    let paidFaces: [ChatAuthor]
    let avatars: [UserID: Data]
    let onPay: (() -> Void)?

    /// A ticket's fill in the transcript: the received bubble's, which the landing flight ends on.
    public static let transcriptFill = Color(uiColor: ChatStyle.receivedFill)

    /// The notch's radius, and the inset of everything from the ticket's edges.
    static let notchRadius: CGFloat = 10
    static let padding: CGFloat = 16
    /// The perforation's row, with the dashed line and the notches' centres at its middle.
    static let perforationHeight: CGFloat = 18
    /// The maximum number of circles in the paid row, including the overflow count.
    public static let maxFaces = 5

    @State private var perforationY: CGFloat = 0

    /// `onPay` is called by the Pay button; `nil` draws the button without hit testing, so a tap
    /// falls through to the host's tap on the whole ticket. A `placeholderTitle` marks the title as
    /// still sealed: it draws redacted at that size and is never spoken. `paidFaces` names a group's
    /// paid payers and `avatars` holds their pictures, by user id; a payer in neither draws a plain
    /// face.
    public init(
        ticket: PaymentRequestTicket,
        fill: Color = Self.transcriptFill,
        placeholderTitle: String? = nil,
        paidFaces: [ChatAuthor] = [],
        avatars: [UserID: Data] = [:],
        onPay: (() -> Void)? = nil
    ) {
        self.ticket = ticket
        self.fill = fill
        self.placeholderTitle = placeholderTitle
        self.paidFaces = paidFaces
        self.avatars = avatars
        self.onPay = onPay
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PaymentRequestTicketHead(ticket: ticket, placeholderTitle: placeholderTitle)
                .padding(Self.headInsets)
                // The notches' centres sit on the perforation's line, in the middle of its row.
                .onGeometryChange(for: CGFloat.self) { $0.size.height + Self.perforationHeight / 2 } action: { perforationY = $0 }
            Perforation()
                .ticketElement(.rule)
                .padding(.horizontal, Self.notchRadius + 6)
                .frame(height: Self.perforationHeight)
            PaymentRequestTicketFoot(ticket: ticket, paidFaces: paidFaces, avatars: avatars, onPay: onPay)
                .padding(Self.footInsets)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            TicketShape(perforationY: perforationY, notchRadius: Self.notchRadius, cornerRadius: ChatStyle.cardRadius)
                .fill(fill)
        }
        .contentShape(TicketShape(perforationY: perforationY, notchRadius: Self.notchRadius, cornerRadius: ChatStyle.cardRadius))
        .requestMotion(value: ticket)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(ticket.spokenText)
        .accessibilityAddTraits(.isButton)
        .modifier(PayAction(ticket: ticket, onPay: onPay))
    }

    /// The head's inset inside the ticket.
    static let headInsets = EdgeInsets(top: 14, leading: padding, bottom: padding, trailing: padding)
    /// The foot's inset inside the ticket, under the perforation's row.
    static let footInsets = EdgeInsets(top: 4, leading: padding, bottom: padding, trailing: padding)

    /// The payers that fit in ticket order and the remaining count when the last circle holds overflow.
    static func faces(
        of userIDs: [UserID], named: [ChatAuthor], paidCount: Int, width: CGFloat
    ) -> (shown: [ChatAuthor], overflow: Int) {
        guard paidCount > 0, !userIDs.isEmpty, width >= PaidFaces.size else { return ([], 0) }
        let capacity = Int((width + PaidFaces.spacing) / (PaidFaces.size + PaidFaces.spacing))
        let slots = min(maxFaces, capacity)
        let limit = paidCount > slots ? slots - 1 : paidCount
        let byID = Dictionary(named.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let shown = userIDs.prefix(limit).map { byID[$0] ?? ChatAuthor(id: $0, name: "") }
        return (shown, paidCount > slots ? paidCount - shown.count : 0)
    }
}

/// The ticket below its perforation: the paid faces with the count trailing, or the count alone
/// when faces are unavailable or don't fit, then the action.
struct PaymentRequestTicketFoot: View {

    let ticket: PaymentRequestTicket
    let paidFaces: [ChatAuthor]
    let avatars: [UserID: Data]
    let onPay: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 0) {
                if case .group(let count, let paidPayers) = ticket.status, count > 0, !paidPayers.isEmpty {
                    GeometryReader { proxy in
                        // Reserve the gap from the space left after the label takes its full width.
                        let faces = PaymentRequestTicketView.faces(
                            of: paidPayers, named: paidFaces, paidCount: count, width: proxy.size.width - PaidFaces.spacing
                        )
                        if !faces.shown.isEmpty || faces.overflow > 0 {
                            PaidFaces(faces: faces.shown, overflow: faces.overflow, avatars: avatars)
                                .ticketElement(.faces)
                        }
                    }
                    .frame(height: PaidFaces.size)
                    .id(paidPayers)
                    .transition(.identity)
                } else if hasPayments {
                    Spacer(minLength: 0)
                }
                Group {
                    if hasPayments {
                        Text(ticket.status.text)
                            .contentTransition(.numericText())
                            .requestMotion(value: ticket.status.text)
                    } else {
                        Text(ticket.status.text)
                    }
                }
                .font(.appTextCaption)
                .foregroundStyle(Color.textSecondary)
                .layoutPriority(1)
                .ticketElement(.status)
            }
            // A positive count keeps its trailing position even while the faces are unavailable.
            .id(hasPayments)
            .transition(.identity)
            .transaction { $0.animation = nil }
            .frame(minHeight: hasPayments ? PaidFaces.size : nil)
            if waitingForFaces, ticket.action == .none {
                paidLine(amount: ticket.headline.text, paidOn: nil).hidden()
            } else {
                action
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var hasPayments: Bool {
        guard case .group(let count, _) = ticket.status else { return false }
        return count > 0
    }

    private var waitingForFaces: Bool {
        guard case .group(let count, let ids) = ticket.status else { return false }
        return count > 0 && ids.isEmpty
    }

    @ViewBuilder
    private var action: some View {
        switch ticket.action {
        case .pay(let label):
            Button(label) { onPay?() }
                .buttonStyle(.filledCompact)
                .allowsHitTesting(onPay != nil)
                .accessibilityIdentifier("payment-request-ticket-pay")
                .ticketElement(.action)
        case .paid(let amount, let paidOn):
            paidLine(amount: amount, paidOn: paidOn)
        case .collected(let total):
            HStack(spacing: 6) {
                Text("Collected")
                    .font(AppFont.default(size: 14))
                    .foregroundStyle(Color.textSecondary)
                    .ticketElement(.collectedLabel)
                Spacer(minLength: 0)
                Text(total)
                    .font(AppFont.default(size: 14, weight: .semibold))
                    .foregroundStyle(Color.textMain)
                    .contentTransition(.numericText())
                    .ticketElement(.collectedTotal)
            }
        case .none:
            EmptyView()
        }
    }

    private func paidLine(amount: String, paidOn: String?) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "checkmark")
                .font(.system(size: 14, weight: .semibold))
                .frame(width: 16, height: 16)
                .foregroundStyle(ticket.headline == .closed ? Color.textSecondary : Color.success)
            Text((["You paid \(amount)", paidOn].compactMap { $0 }).joined(separator: " · "))
                .font(AppFont.default(size: 14))
                .foregroundStyle(Color.textSecondary)
        }
        .ticketElement(.action)
    }
}

/// The ticket above its perforation: the top row, the title (left out when untitled or in a DM)
/// and, on a sent ticket, the From line (node 15890:15090).
struct PaymentRequestTicketHead: View {

    let ticket: PaymentRequestTicket
    let placeholderTitle: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            PaymentRequestTicketTopRow(headline: ticket.headline)
            if let title = ticket.title ?? placeholderTitle {
                Text(title)
                    .font(PaymentRequestTicketTopRow.titleFont)
                    .foregroundStyle(Color.textMain)
                    .lineLimit(2)
                    .redacted(reason: ticket.title == nil ? .placeholder : [])
                    .ticketElement(.title)
            }
            if !ticket.from.isEmpty {
                Text(ticket.from)
                    .font(AppFont.default(size: 13))
                    .foregroundStyle(Color.textSecondary)
                    .ticketElement(.from)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The ticket's top row (node 15890:15090): the Request label leading, and the amount or a green
/// "Closed" trailing. The creation tray's title page draws the same row above its title field.
public struct PaymentRequestTicketTopRow: View {

    let headline: PaymentRequestTicket.Headline
    /// Which end of a tray's amount morph the headline is, if any.
    let morph: TrayTextMorphEnd?

    /// The title under the top row, the ticket's largest text.
    public static let titleFont = AppFont.default(size: 24, weight: .semibold)

    /// The headline's type: the closed stamp is smaller than an amount.
    private var headlineFont: AppFont {
        headline == .closed ? AppFont.default(size: 14, weight: .semibold) : AppFont.default(size: 17, weight: .semibold)
    }

    /// `morph` marks the headline as an end of a tray's amount morph; see
    /// ``View/trayTextMorph(active:isEnabled:)``.
    public init(headline: PaymentRequestTicket.Headline, morph: TrayTextMorphEnd? = nil) {
        self.headline = headline
        self.morph = morph
    }

    public var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                label
                Spacer(minLength: 0)
                amount
            }
            VStack(alignment: .leading, spacing: 6) {
                label
                amount
                    .minimumScaleFactor(0.5)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .lineLimit(1)
    }

    private var label: some View {
        Text(PaymentRequestTicket.label)
            .font(AppFont.default(size: 13, weight: .semibold))
            .foregroundStyle(Color.textSecondary)
            .ticketElement(.label)
    }

    private var amount: some View {
        Text(headline.text)
            .font(headlineFont)
            .foregroundStyle(headline == .closed ? Color.success : Color.textMain)
            .contentTransition(.numericText())
            .trayTextMorphEnd(
                morph,
                glyphs: morph == nil ? [] : headline.text.map { TrayMorphGlyph(character: $0, opacity: 1) },
                font: headlineFont
            )
            .ticketElement(.headline)
    }
}

/// Gives VoiceOver the ticket's Pay as a named action, since the ticket reads as one element.
private struct PayAction: ViewModifier {
    let ticket: PaymentRequestTicket
    let onPay: (() -> Void)?

    func body(content: Content) -> some View {
        if case .pay(let label) = ticket.action, let onPay {
            content.accessibilityAction(named: Text(label), onPay)
        } else {
            content
        }
    }
}

/// Checked payer faces followed by an unchecked count of any overflow.
private struct PaidFaces: View {
    let faces: [ChatAuthor]
    let overflow: Int
    let avatars: [UserID: Data]
    static let size: CGFloat = 26
    static let spacing: CGFloat = 6

    var body: some View {
        HStack(spacing: Self.spacing) {
            ForEach(faces, id: \.id) { face in
                ContactAvatarView(
                    id: face.id.uuidString,
                    displayName: face.name,
                    imageData: avatars[face.id],
                    blurhash: face.blurhash,
                    size: Self.size
                )
                    .overlay(alignment: .bottomTrailing) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(Color.success)
                            .background(Circle().fill(Color.backgroundMain).padding(1))
                            .offset(x: 2, y: 2)
                    }
            }
            if overflow > 0 {
                Text("+\(overflow)")
                    .font(AppFont.default(size: Self.size * 16 / 44, weight: .bold).fixedFont)
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
                    .padding(.horizontal, 2)
                    .frame(width: Self.size, height: Self.size)
                    .background(LinearGradient.avatarPlaceholder, in: Circle())
                    .overlay {
                        Circle().strokeBorder(Color(uiColor: ChatStyle.avatarStroke), lineWidth: ChatStyle.avatarStrokeWidth)
                    }
            }
        }
        .accessibilityHidden(true)
    }
}

/// The dashed line between a ticket's head and foot.
struct Perforation: View {
    var body: some View {
        Line()
            .stroke(Color.textSecondary.opacity(0.4), style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
            .frame(height: 1)
            .accessibilityHidden(true)
    }

    private nonisolated struct Line: Shape {
        func path(in rect: CGRect) -> Path {
            Path { path in
                path.move(to: CGPoint(x: rect.minX, y: rect.midY))
                path.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
            }
        }
    }
}

/// A rounded rectangle with a semicircle cut from each side at `perforationY`.
nonisolated struct TicketShape: Shape {
    var perforationY: CGFloat
    let notchRadius: CGFloat
    let cornerRadius: CGFloat

    var animatableData: CGFloat {
        get { perforationY }
        set { perforationY = newValue }
    }

    func path(in rect: CGRect) -> Path {
        let body = Path(roundedRect: rect, cornerRadius: cornerRadius, style: .continuous)
        guard perforationY > 0 else { return body }
        let y = rect.minY + perforationY
        var notches = Path()
        for x in [rect.minX, rect.maxX] {
            notches.addEllipse(in: CGRect(x: x - notchRadius, y: y - notchRadius, width: notchRadius * 2, height: notchRadius * 2))
        }
        return body.subtracting(notches)
    }
}

// MARK: - Previews -

#if DEBUG
private enum TicketPreview {
    static let payers = [UUID(), UUID()]

    static func group(_ headline: PaymentRequestTicket.Headline = .amount("$46.60 each"), title: String? = "Lift tickets", from: String = "From Sam · anyone in the group", paid: [UserID] = [], action: PaymentRequestTicket.Action) -> PaymentRequestTicket {
        PaymentRequestTicket(audience: .group, headline: headline, title: title, from: from, status: .group(paidCount: paid.count, paidPayers: paid), action: action)
    }

    static func dm(_ headline: PaymentRequestTicket.Headline = .amount("$46.60"), from: String = "From Sam", isPaid: Bool = false, action: PaymentRequestTicket.Action) -> PaymentRequestTicket {
        PaymentRequestTicket(audience: .dm, headline: headline, title: nil, from: from, status: .dm(isPaid: isPaid), action: action)
    }

    static func pair(_ group: PaymentRequestTicket, _ dm: PaymentRequestTicket) -> some View {
        VStack(spacing: 24) {
            PaymentRequestTicketView(ticket: group, onPay: {}).frame(width: 280)
            PaymentRequestTicketView(ticket: dm, onPay: {}).frame(width: 280)
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.backgroundMain)
    }
}

#Preview("Owe") {
    TicketPreview.pair(
        TicketPreview.group(paid: [TicketPreview.payers[0]], action: .pay(label: "Pay $46.60")),
        TicketPreview.dm(action: .pay(label: "Pay $46.60"))
    )
}

#Preview("Paid") {
    TicketPreview.pair(
        TicketPreview.group(paid: TicketPreview.payers, action: .paid(amount: "$46.60", paidOn: nil)),
        TicketPreview.dm(isPaid: true, action: .paid(amount: "$46.60", paidOn: nil))
    )
}

#Preview("Own") {
    TicketPreview.pair(
        TicketPreview.group(from: "From you · anyone in the group", paid: TicketPreview.payers, action: .collected(total: "$93.20")),
        TicketPreview.dm(from: "From you", isPaid: true, action: .none)
    )
}

#Preview("Landed") {
    TicketPreview.pair(
        TicketPreview.group(from: "From you · anyone in the group", action: .collected(total: "$0.00")),
        TicketPreview.dm(from: "From you", action: .none)
    )
}

#Preview("Closed") {
    TicketPreview.pair(
        TicketPreview.group(.closed, paid: [TicketPreview.payers[0]], action: .paid(amount: "$46.60", paidOn: nil)),
        TicketPreview.dm(.closed, action: .none)
    )
}

#Preview("Untitled") {
    TicketPreview.pair(
        TicketPreview.group(title: nil, action: .pay(label: "Pay $46.60")),
        TicketPreview.dm(action: .pay(label: "Pay $46.60"))
    )
}
#endif
