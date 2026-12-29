//
//  MentionInviteOffers.swift
//  Flipcash
//

import SwiftUI
import FlipcashCore
import FlipcashUI

/// One person's invite offer: who it offers the link to, how it reaches their DM, and where its send is.
@Observable
final class MentionInviteOffer: Hashable {

    /// Where the offer's send is.
    enum Phase: Equatable {
        case ready
        case sending
        case sent
        /// The payment went out and no readable answer came back.
        case paymentUnknown
        /// The payment landed but the DM didn't appear in time.
        case paymentSent
    }

    let key: MentionInviteLedger.Key
    /// The username as the sender typed it, without the `@`.
    let typedName: String
    let route: MentionInvite.Route
    /// Whether the sender can mint the group's invite link.
    let canInvite: Bool
    /// The start-chat payment, for a Paid start tray only.
    let payment: (any MentionInvitePaying)?

    var phase: Phase = .ready
    /// The free offer's last failure; a new one each time, so its shake replays.
    var failure: TrayAction.Failure?

    /// Whether the docked strip has already played the announcement, haptic, and shake for `failure`.
    /// Stored on the offer so yielding and remounting the strip does not replay them.
    @ObservationIgnored var hasPlayedFailure = false
    @ObservationIgnored var link: URL?
    @ObservationIgnored var dmID: ConversationID?
    /// Set once the payment landed, so a retry never pays again.
    @ObservationIgnored var paid = false
    /// Sent with every `StartChat` this tray makes, so a retry can't open a second DM.
    @ObservationIgnored let idempotencyKey = UUID()
    /// A start with a lost response still needs its proof when the feed supplies the DM.
    @ObservationIgnored let attempt = PendingDMAttempt()

    init(key: MentionInviteLedger.Key, typedName: String, route: MentionInvite.Route, canInvite: Bool, payment: (any MentionInvitePaying)?) {
        self.key = key
        self.typedName = typedName
        self.route = route
        self.canInvite = canInvite
        self.payment = payment
    }

    nonisolated static func == (lhs: MentionInviteOffer, rhs: MentionInviteOffer) -> Bool {
        lhs === rhs
    }

    nonisolated func hash(into hasher: inout Hasher) {
        hasher.combine(ObjectIdentifier(self))
    }
}

/// The group chat a message was sent in.
struct MentionInviteChat: Equatable {
    let id: ConversationID
    let isGroup: Bool
    /// Whether the sender can mint the group's invite link.
    let canInvite: Bool
}

/// Offers the sender a DM invite for each non-member their group messages @mention, one person at a
/// time (either docked in the composer strip with a modal tray for paid starts, or directly as a
/// modal tray sheet).
@Observable
final class MentionInviteOffers {

    /// The sheet holding the trays; one per run of back-to-back trays.
    struct Presented: Identifiable {
        let id = UUID()
        let flow: TrayFlow<MentionInviteOffer>
    }

    /// How offers surface: docked in the composer strip (opening the modal tray only when a paid
    /// offer is tapped), or directly as a modal tray sheet.
    enum Presentation {
        case strip
        case tray
    }

    /// Copy the trays and strip read aloud and show.
    enum Copy {
        static let sending = "Sending invite."
        static let sent = "Invite sent."
        static let unknown = "Payment status unknown. Check Activity for the result."
        static let paymentSent = "Payment sent. Check the chat for the invite."
        static let failure = "Couldn\u{2019}t send invite. Try again."
        static let tryAgain = "Try Again"
        static let sendInvite = "Send Invite"
        static let viewInvite = "View Invite"
        static let notInGroup = "Not in this group yet"
    }

    /// The person currently offered in the composer-docked strip (when `presentation == .strip`).
    private(set) var activeOffer: MentionInviteOffer?

    /// The modal tray sheet, either opened directly (`.tray`) or when the user taps `View Invite`
    /// on a paid offer in the strip (`.strip`).
    private(set) var presented: Presented? {
        didSet { reportOpenTrays() }
    }

    /// Offers waiting behind ``activeOffer`` in strip mode, in message order.
    @ObservationIgnored private var stripQueue: [MentionInviteOffer] = []

    /// Trays queued on a sheet that was dragged away, shown in a new sheet once it's gone; nil when
    /// no sheet is leaving.
    @ObservationIgnored private var waiting: [MentionInviteOffer]? {
        didSet { reportOpenTrays() }
    }
    /// Passes of ``messageSent(_:in:)`` still working out who to offer.
    @ObservationIgnored private var passes = 0 {
        didSet { reportOpenTrays() }
    }
    /// The newest queued ``messageSent(_:in:)`` pass, so rapid sends enqueue in message order.
    @ObservationIgnored private var lastPass: (id: UUID, task: Task<Void, Never>)?
    /// Counts the times the sender left the chat, so a pass that started before it shows nothing.
    @ObservationIgnored private var visit = 0

    @ObservationIgnored private let services: any MentionInviteServices
    @ObservationIgnored private let ledger: MentionInviteLedger
    @ObservationIgnored private let presentation: Presentation
    @ObservationIgnored private let announce: (String) -> Void
    @ObservationIgnored private let onWillPresentTray: () -> Void
    @ObservationIgnored private let successHold: Duration
    @ObservationIgnored private let dmTimeout: Duration

    init(
        services: any MentionInviteServices,
        ledger: MentionInviteLedger,
        presentation: Presentation = .tray,
        successHold: Duration = .milliseconds(500),
        dmTimeout: Duration = .seconds(10),
        announce: @escaping (String) -> Void = { AccessibilityNotification.Announcement($0).post() },
        onWillPresentTray: @escaping () -> Void = {}
    ) {
        self.services = services
        self.ledger = ledger
        self.presentation = presentation
        self.successHold = successHold
        self.dmTimeout = dmTimeout
        self.announce = announce
        self.onWillPresentTray = onWillPresentTray
    }

    isolated deinit {
        let queued = (presented?.flow.upcoming ?? []) + (waiting ?? []) + stripQueue
        for offer in queued {
            ledger.withdraw(offer.key)
        }
        ledger.setTraysOpen(false, for: ObjectIdentifier(self))
    }

    private func reportOpenTrays() {
        ledger.setTraysOpen(passes > 0 || presented != nil || waiting != nil, for: ObjectIdentifier(self))
    }

    // MARK: - Trigger -

    /// Works out who `text`, just sent in `chat`, invites, and shows an offer for each in the order
    /// messages and mentions were typed.
    func messageSent(_ text: String, in chat: MentionInviteChat) async {
        guard chat.isGroup else { return }
        let previous = lastPass?.task
        let passID = UUID()
        let visit = visit
        passes += 1
        let task = Task { @MainActor in
            await previous?.value
            defer {
                passes -= 1
                if lastPass?.id == passID { lastPass = nil }
            }
            guard visit == self.visit else { return }
            let mentions = MentionInvite.mentions(in: text, excluding: LinkDetector.shared.webLinks(in: text))
            for mention in mentions {
                guard visit == self.visit else { break }
                guard let offer = await offer(for: mention, in: chat) else { continue }
                if visit == self.visit {
                    show(offer)
                } else {
                    ledger.withdraw(offer.key)
                }
            }
        }
        lastPass = (passID, task)
        await task.value
    }

    /// The tray to show for `mention`, or nil when it offers nothing.
    private func offer(for mention: MentionInvite.Mention, in chat: MentionInviteChat) async -> MentionInviteOffer? {
        guard let person = await services.person(mention.username), !person.isOwn else { return nil }
        guard !services.isBlocked(person.userID) else { return nil }

        let key = MentionInviteLedger.Key(group: chat.id, user: person.userID)
        guard ledger.reserve(key) else { return nil }

        guard await services.membership(of: person.userID, in: chat.id) == .notMember else {
            ledger.release(key)
            return nil
        }

        let route: MentionInvite.Route?
        do {
            // Searched here rather than in `route`'s closure, which leaves the main actor; the
            // search still runs only without a DM.
            let existingDM = services.existingDM(with: person.userID)
            let sharedGroup = existingDM == nil ? try await services.sharedGroup(with: person.userID, excluding: chat.id) : nil
            route = try await MentionInvite.route(
                existingDM: existingDM,
                isPaidBlocked: ledger.isPaidBlocked(person.userID)
            ) { @Sendable in sharedGroup }
        } catch {
            route = nil
        }
        guard let route, !services.isBlocked(person.userID) else {
            ledger.release(key)
            return nil
        }

        let payment: (any MentionInvitePaying)? = switch route {
        case .existing, .freeStart: nil
        case .paidStart: services.payment(to: person)
        }
        ledger.markPrompted(key)
        return MentionInviteOffer(key: key, typedName: mention.typed, route: route, canInvite: chat.canInvite, payment: payment)
    }

    private func show(_ offer: MentionInviteOffer) {
        if offer.route == .paidStart, ledger.isPaidBlocked(offer.key.user) {
            ledger.withdraw(offer.key)
            return
        }
        switch presentation {
        case .strip:
            if activeOffer == nil {
                activeOffer = offer
            } else {
                stripQueue.append(offer)
            }
        case .tray:
            if let presented {
                presented.flow.enqueue(offer)
            } else if waiting != nil {
                waiting?.append(offer)
            } else {
                onWillPresentTray()
                presented = Presented(flow: TrayFlow(root: offer))
            }
        }
    }

    /// Opens the modal tray sheet for `offer` (used when the sender taps `View Invite` on a paid
    /// offer in the composer strip).
    func openTray(for offer: MentionInviteOffer) {
        guard presentation == .strip, activeOffer === offer, presented == nil, waiting == nil else { return }
        onWillPresentTray()
        presented = Presented(flow: TrayFlow(root: offer))
    }

    // MARK: - Closing -

    /// Closes the current offer: the next one takes its place, or the strip/sheet goes.
    func finish(_ offer: MentionInviteOffer) {
        switch presentation {
        case .strip:
            if let flow = presented?.flow, flow.current === offer {
                flow.finish { presented = nil }
            }
            if activeOffer === offer {
                advanceStrip()
            }
        case .tray:
            guard let flow = presented?.flow, flow.current === offer else { return }
            flow.finish { presented = nil }
        }
    }

    /// Closes the current tray when the sheet is dragged away; in `.tray` mode queued trays wait
    /// for ``dismissed()``, and in `.strip` mode the strip advances to the next queued person.
    func dragged() {
        guard let flow = presented?.flow else { return }
        switch presentation {
        case .strip:
            waiting = []
            presented = nil
            if activeOffer === flow.current {
                advanceStrip()
            }
        case .tray:
            waiting = flow.upcoming
            presented = nil
        }
    }

    /// Drops the sheet and any unshown queued offers when the sender leaves for `Add More Cash`;
    /// the people still queued saw no offer, so a later mention offers them again.
    func leave() {
        let queued = (presented?.flow.upcoming ?? []) + (waiting ?? []) + stripQueue
        for offer in queued {
            ledger.withdraw(offer.key)
        }
        stripQueue = []
        activeOffer = nil
        waiting = nil
        presented = nil
        visit += 1
    }

    /// Finishes sheet dismissal: in `.tray` mode opens queued trays left by a drag-down; in
    /// `.strip` mode clears the sheet-closing marker.
    func dismissed() {
        guard let queued = waiting else { return }
        waiting = nil
        guard presentation == .tray, presented == nil, let next = queued.first else { return }
        presented = Presented(flow: TrayFlow(root: next, then: Array(queued.dropFirst())))
    }

    private func advanceStrip() {
        while !stripQueue.isEmpty {
            let next = stripQueue.removeFirst()
            if next.route == .paidStart, ledger.isPaidBlocked(next.key.user) {
                ledger.withdraw(next.key)
                continue
            }
            activeOffer = next
            return
        }
        activeOffer = nil
    }

    // MARK: - Free tray -

    /// Sends the link from an Existing or Free start tray.
    func sendFree(_ offer: MentionInviteOffer) async {
        guard offer.phase == .ready else { return }
        offer.failure = nil
        offer.phase = .sending
        announce(Copy.sending)

        guard let link = await link(for: offer),
              let dm = await freeDM(for: offer),
              await services.post(link.absoluteString, to: dm, recipient: offer.key.user) else {
            fail(offer)
            return
        }

        offer.phase = .sent
        announce(Copy.sent)
        try? await Task.sleep(for: successHold)
        finish(offer)
    }

    private func freeDM(for offer: MentionInviteOffer) async -> PendingDMOpener.Opened? {
        switch offer.route {
        case .existing(let id):
            return .init(id: id, startedWith: nil)
        case .freeStart(let rosterProof):
            return await services.openDM(
                recipient: offer.key.user, rosterProof: rosterProof,
                idempotencyKey: offer.idempotencyKey, attempt: offer.attempt
            )
        case .paidStart:
            return nil
        }
    }

    private func fail(_ offer: MentionInviteOffer) {
        offer.phase = .ready
        offer.hasPlayedFailure = false
        offer.failure = TrayAction.Failure(title: Copy.tryAgain, announcement: Copy.failure)
    }

    // MARK: - Paid tray -

    /// Pays and sends the link from a Paid start tray's swipe. Throws ``SwipeControlFailure`` for a
    /// known failure, and any other error to reset the swipe without one.
    func sendPaid(_ offer: MentionInviteOffer) async throws {
        guard offer.phase == .ready else { throw CancellationError() }
        offer.phase = .sending
        announce(Copy.sending)

        guard let link = await link(for: offer), !services.isBlocked(offer.key.user) else {
            offer.phase = .ready
            throw SwipeControlFailure()
        }

        if offer.dmID == nil {
            offer.dmID = services.existingDM(with: offer.key.user)
        }

        if offer.dmID == nil {
            if !offer.paid {
                try await pay(offer)
            }
            guard let dmID = await services.waitForDM(with: offer.key.user, timeout: dmTimeout) else {
                offer.phase = .paymentSent
                announce(Copy.paymentSent)
                throw CancellationError()
            }
            offer.dmID = dmID
        }

        guard let dmID = offer.dmID,
              await services.post(link.absoluteString, to: .init(id: dmID, startedWith: nil), recipient: offer.key.user) else {
            offer.phase = .ready
            throw SwipeControlFailure()
        }

        offer.phase = .sent
        announce(Copy.sent)
    }

    /// Pays once. Acquires the ledger's paid block atomically before the payment leaves so a second
    /// pre-resolved offer for the same recipient in another group can never charge twice; releases
    /// the block only when nothing could have been charged.
    private func pay(_ offer: MentionInviteOffer) async throws {
        guard let payment = offer.payment else {
            offer.phase = .ready
            throw CancellationError()
        }
        let user = offer.key.user
        guard ledger.blockPaid(user) else {
            offer.phase = .paymentUnknown
            announce(Copy.unknown)
            throw CancellationError()
        }
        switch await payment.pay() {
        case .paid:
            offer.paid = true
        case .declined:
            ledger.unblockPaid(user)
            offer.phase = .ready
            throw CancellationError()
        case .refused:
            ledger.unblockPaid(user)
            offer.phase = .ready
            throw SwipeControlFailure()
        case .noAnswer:
            offer.phase = .paymentUnknown
            announce(Copy.unknown)
            throw CancellationError()
        }
    }

    // MARK: - Link -

    private func link(for offer: MentionInviteOffer) async -> URL? {
        if let link = offer.link { return link }
        offer.link = try? await services.inviteLink(for: offer.key.group, canInvite: offer.canInvite)
        return offer.link
    }
}
