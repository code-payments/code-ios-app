//
//  ConversationGate.swift
//  Flipcash
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Foundation
import FlipcashCore
import FlipcashStore

/// What the conversation gate weighs: staff standing, the USD worth of one
/// holding, and the USD worth of everything held.
@MainActor
protocol ConversationGateReading: AnyObject {
    var isStaff: Bool { get }
    /// The signed-in user, compared against a chat's creator by ``ConversationSpeakerRule/creator``.
    var userID: UserID { get }
    var totalBalance: ExchangedFiat { get }
    func balance(for mint: PublicKey) -> StoredBalance?
}

extension Session: ConversationGateReading {
    var isStaff: Bool { userFlags?.isStaff == true }
}

/// A requirement the user does not meet, and everything needed to name it.
enum ConversationGateRequirement: Equatable {
    /// Hold at least `amount` in `mint`, or across every mint when `mint` is nil.
    case minimumBalance(amount: FiatAmount, mint: PublicKey?)
    /// Flipcash staff only. There is no action a user can take, so no CTA.
    case staff
    /// Nobody may send here. There is no action a user can take, so no CTA.
    case never
    /// Only the chat's creator may send, and the viewer isn't it. There is no action a user can
    /// take, so no CTA.
    case creator
    /// A speaker rule this build can't read. Blocks for everyone; the fix is updating the app.
    case unsupported
    /// The group's host silenced the viewer. Not a rule of the chat, so ``conversationGate`` never
    /// produces it; ``ConversationGatePresentation/silenced(by:at:)`` lays it over the verdict.
    /// There is no action a user can take, so no CTA.
    case silenced(ConversationSilenceState)
}

/// Whether one class of rules is met, and if not, which of them aren't.
enum ConversationGateVerdict: Equatable {
    case satisfied
    /// Every unmet rule in the order the server listed them, plus the one to
    /// name — the first unmet minimum balance, since it is the only requirement
    /// a user can act on, falling back to the first unmet rule.
    case unsatisfied(unmet: [ConversationGateRequirement], primary: ConversationGateRequirement)

    var isSatisfied: Bool {
        switch self {
        case .satisfied:   return true
        case .unsatisfied: return false
        }
    }

    /// The requirement to put in front of the user, or nil when there is none.
    var primaryRequirement: ConversationGateRequirement? {
        switch self {
        case .satisfied:                    return nil
        case .unsatisfied(_, let primary):  return primary
        }
    }
}

/// Both halves of a group chat's participation rules, evaluated together.
struct ConversationGate: Equatable {
    var listener: ConversationGateVerdict
    var speaker: ConversationGateVerdict

    /// The listener rule the chat advertises, met or not — what the panel names
    /// above Join Chat. The design states the requirement to someone who already
    /// satisfies it (node 10125:19102), so this is not the same as
    /// ``ConversationGateVerdict/primaryRequirement``, which only ever carries
    /// something the user is short of.
    var headline: ConversationGateRequirement?

    /// Whether ``listener`` counts a requirement as met only because no cached rate could restate
    /// it in USD. The verdict is then a guess, and a non-member's transcript waits for the real one.
    var isProvisional = false

    /// Whether reactions are allowed, as far as the rules go: false while a rule that blocks them
    /// (``ConversationSpeakerRule/never``, an unmet minimum balance, an unmet staff requirement, or
    /// any unmet listener rule) is unmet. ``ConversationSpeakerRule/creator`` and
    /// ``ConversationSpeakerRule/unsupported`` withhold posting only, so on their own they leave
    /// this true. Membership is separate; see ``ConversationLoadCoordinator/access(isMember:gate:)``.
    var allowsReactions = true

    /// No rules to satisfy — every DM, and a group that doesn't gate anything.
    static let open = ConversationGate(listener: .satisfied, speaker: .satisfied, headline: nil)

    /// Whether every rule is met. True of a gated chat the user qualifies for,
    /// which is why this is not `self == .open` — that one also asserts the chat
    /// states no requirement.
    var isOpen: Bool { listener.isSatisfied && speaker.isSatisfied }
}

/// Evaluates a group chat's participation rules against what the user holds.
///
/// `creator` is the chat's `Metadata.creator`; a ``ConversationSpeakerRule/creator`` rule is unmet
/// unless it equals the viewer, so an unknown creator fails closed. Staff get no bypass: only an
/// explicit `.staff` rule looks at staff standing.
///
/// `rules` is nil for most DMs and for a group whose metadata hasn't hydrated
/// yet; both are open, as is an empty rule list — the contract documents empty
/// as "anyone can". Some DMs do carry rules (the Flipcash account's DM has a
/// `never` speaker rule), and they are evaluated the same way. `rates` is `RatesController.cachedRates`,
/// needed only to restate a requirement the server denominated in something
/// other than USD.
///
/// Speaker rules are evaluated on top of listener rules, not beside them: the
/// contract says a user must be able to listen before they can speak, so an
/// unmet listener rule makes the speaker verdict unsatisfied too, carrying both
/// rule sets. Evaluating them independently would let the client report "you
/// can't read this, but you could send" — a state the server never produces.
///
/// A single-mint requirement measures `StoredBalance.usdf`, the holding's USD
/// worth already resolved at store time, so it needs no rate at all. Not holding
/// the mint is a zero balance, not an error. `Session.hasSufficientFunds(for:)`
/// is deliberately not used: it is per-mint and debit-shaped, and nothing is
/// debited here — this is a holding requirement, so there is no fee and no
/// affordability check. `usernameGate` makes the same argument for the same
/// reason.
///
/// A requirement in a currency with no cached rate is treated as **satisfied**.
/// That is deliberately fail-open, and safe because the server enforces the same
/// rules and denies every read. Fail-closed would blur a chat the user actually
/// qualifies for on the strength of a number the client hasn't got — and if the
/// rate table never carries that currency, permanently. The cost is one denied
/// fetch on a race, which self-corrects on the next rate tick. The gate is marked
/// ``ConversationGate/isProvisional`` when this happens, so a non-member is not
/// shown a transcript the real verdict might take back.
@MainActor
func conversationGate(
    session: some ConversationGateReading,
    rules: ConversationRules?,
    creator: UserID? = nil,
    rates: [CurrencyCode: Rate]
) -> ConversationGate {
    guard let rules else { return .open }

    let listenerUnmet = rules.listener.compactMap { rule -> ConversationGateRequirement? in
        switch rule {
        case .staff:
            return session.isStaff ? nil : .staff
        case .minimumBalance(let requirement):
            return unmetBalance(requirement, session: session, rates: rates)
        }
    }

    let speakerUnmet = rules.speaker.compactMap { rule -> ConversationGateRequirement? in
        switch rule {
        case .staff:
            return session.isStaff ? nil : .staff
        case .never:
            return .never
        case .creator:
            return creator == session.userID ? nil : .creator
        case .unsupported:
            return .unsupported
        case .minimumBalance(let requirement):
            return unmetBalance(requirement, session: session, rates: rates)
        }
    }

    // Creator and unsupported withhold posting, not reactions. Everything else the speaker list
    // can fail (never, balance, staff) blocks both, and so does an unmet listener rule.
    let blocksReactions = !listenerUnmet.isEmpty || speakerUnmet.contains { requirement in
        switch requirement {
        case .creator, .unsupported, .silenced:    return false
        case .minimumBalance, .staff, .never:      return true
        }
    }

    let listener = verdict(for: listenerUnmet)
    // Speaking implies listening, so an unmet listener rule fails the speaker
    // verdict as well, carrying both sets.
    let speaker = verdict(for: listenerUnmet + speakerUnmet)

    let isProvisional = rules.listener.contains { rule in
        switch rule {
        case .staff:                            return false
        case .minimumBalance(let requirement):  return requirement.amount.converted(to: .usd, rates: rates) == nil
        }
    }

    return ConversationGate(
        listener: listener,
        speaker: speaker,
        headline: headline(for: rules.listener),
        isProvisional: isProvisional,
        allowsReactions: !blocksReactions
    )
}

/// The listener rule worth stating on the panel: the first minimum balance,
/// since it is the one with a number in it, falling back to the first rule.
nonisolated func headline(for rules: [ConversationListenerRule]) -> ConversationGateRequirement? {
    let requirements = rules.map { rule -> ConversationGateRequirement in
        switch rule {
        case .staff:
            return .staff
        case .minimumBalance(let requirement):
            return .minimumBalance(amount: requirement.amount, mint: requirement.mints.first)
        }
    }
    let balance = requirements.first {
        if case .minimumBalance = $0 { return true }
        return false
    }
    return balance ?? requirements.first
}

/// Returns the requirement when the user is short of it, or nil when it is met
/// — including when no rate is available to restate it (fail-open).
///
/// The holding is compared at display precision, rounded half-up to cents: a
/// balance the wallet shows as $5.00 meets a $5 requirement even when its exact
/// worth is $4.998, and $4.995 passes too. A launchpad holding's exact worth
/// depends on the supply the store last saw, and one that lags a buy prices the
/// new tokens a fraction below what was paid. The server enforces the rule
/// against its own supply, so a client that admits half a cent too generously
/// costs one denied fetch, the same trade the fail-open rate case makes.
@MainActor
private func unmetBalance(
    _ requirement: MinimumBalanceRequirement,
    session: some ConversationGateReading,
    rates: [CurrencyCode: Rate]
) -> ConversationGateRequirement? {
    guard let required = requirement.amount.converted(to: .usd, rates: rates) else {
        return nil
    }
    // The contract allows at most one mint today; empty means every mint counts.
    let mint = requirement.mints.first
    guard heldBalance(in: mint, session: session).roundedToSmallestUnit() >= required else {
        return .minimumBalance(amount: requirement.amount, mint: mint)
    }
    return nil
}

/// What the user holds toward a balance requirement, in USD: the one mint's holding when the
/// requirement names one, else every holding together.
@MainActor
func heldBalance(in mint: PublicKey?, session: some ConversationGateReading) -> FiatAmount {
    mint.map { session.balance(for: $0)?.usdf ?? .usd(0) } ?? session.totalBalance.usdfValue
}

/// Picks the requirement to name: the first unmet minimum balance, since it is
/// the only one a user can act on, falling back to the first unmet rule.
private func verdict(for unmet: [ConversationGateRequirement]) -> ConversationGateVerdict {
    guard let first = unmet.first else { return .satisfied }
    let primary = unmet.first {
        if case .minimumBalance = $0 { return true }
        return false
    } ?? first
    return .unsatisfied(unmet: unmet, primary: primary)
}

// MARK: - Presentation -

/// What the bottom of a conversation renders, and whether the transcript is
/// blurred behind it.
enum ConversationGatePresentation: Equatable {
    /// Nothing gated — the ordinary composer.
    case open
    /// The chat's rules aren't known yet, because its metadata hasn't arrived —
    /// or, for a non-member, whether they are met isn't, because a requirement
    /// is in a currency with no cached rate (``ConversationGate/isProvisional``).
    ///
    /// Distinct from ``open``, which is a chat that has told us it gates
    /// nothing. A chat reached by link or push is not in the store until
    /// `GetChat` returns, and treating that absence as "no rules" hands a
    /// readable transcript and a working composer to someone who may be
    /// entitled to neither, then takes both back when the metadata lands —
    /// showing the thing being withheld. Withholding has to be immediate;
    /// revealing is the part that can wait for an answer.
    case undetermined
    /// Rules met but not yet a member: a readable transcript with Join Chat in
    /// place of the composer, carrying the chat's stated requirement to restate
    /// what joining costs (node 10125:19102 for the panel's copy).
    ///
    /// Satisfying a group's listener rules is what the contract asks of a reader,
    /// so the transcript is legible before the join; joining is what earns the
    /// composer. A nil requirement is the exception: the chat states no listener
    /// rule, and the contract gives a non-member of such a group no read at all,
    /// so it stays blurred until the join. Android draws the same line.
    case join(ConversationGateRequirement?)
    /// Listener rules unmet by a non-member: blurred transcript, the requirement
    /// named, and a CTA when the requirement has one (node 10125:19153).
    case blocked(ConversationGateRequirement)
    /// A member who can read but not send, including one short of the listener
    /// rules: sharp transcript, the requirement in place of the composer.
    case readOnly(ConversationGateRequirement)

    /// Whether the transcript is blurred and its messages left unfetched.
    ///
    /// Eligibility is the line, not membership: ``blocked`` refuses the viewer,
    /// and ``undetermined`` hasn't said whether it will. A ``join`` is readable
    /// unless its chat states no listener rule — see ``join``. ``readOnly`` is
    /// readable because that user has already joined; they just can't send.
    var obscuresTranscript: Bool {
        switch self {
        case .open, .readOnly:           return false
        case .join(let requirement):     return requirement == nil
        case .blocked, .undetermined:    return true
        }
    }

    /// Whether the blur is covering messages the viewer is being kept from,
    /// rather than an unanswered question.
    ///
    /// The gate placeholder's shapes stand in for a transcript that exists and
    /// is being withheld, which ``blocked`` can claim, and a ``join`` whose chat
    /// states no listener rule: the chat is real and its messages are not this
    /// viewer's to read yet. Under ``undetermined`` nothing is known to be
    /// withheld, so the blur covers an empty screen and says nothing about why.
    var withholdsTranscript: Bool {
        switch self {
        case .open, .readOnly, .undetermined:  return false
        case .join(let requirement):           return requirement == nil
        case .blocked:                         return true
        }
    }

    /// Whether the composer is replaced by a gate panel.
    var replacesComposer: Bool {
        switch self {
        case .open:                                      return false
        case .join, .blocked, .readOnly, .undetermined:  return true
        }
    }

    /// Why a cash link posted in this chat can't be collected from it, or nil when it can.
    ///
    /// Cash sent into a chat is for the people who can take part in it. A member held back only by
    /// a rule that withholds posting, not reacting (``ConversationGate/allowsReactions``) — a
    /// broadcast chat's audience — still collects what the creator posts. Android draws the same line.
    func cashCollectionBlock(allowsReactions: Bool) -> CashCollectionBlock? {
        switch self {
        case .open:                     return nil
        case .join:                     return .notMember
        case .readOnly:                 return allowsReactions ? nil : .cannotChat
        case .blocked, .undetermined:   return .cannotChat
        }
    }
}

extension ConversationGatePresentation {

    /// Lays the viewer's silence over the rules' verdict: a member the host silenced reads and
    /// reacts but doesn't post, so an open composer or any other read-only reason becomes the
    /// silence pill. A viewer who isn't in the chat yet, or who is refused it, sees no change.
    ///
    /// Takes `now` rather than reading the clock, because a timed silence lapses with no event
    /// and the caller owns the wake-up that re-asks.
    func silenced(by silence: ConversationSilenceState?, at now: Date) -> ConversationGatePresentation {
        guard let silence, silence.isActive(at: now) else { return self }
        switch self {
        case .open, .readOnly:               return .readOnly(.silenced(silence))
        case .join, .blocked, .undetermined: return self
        }
    }
}

/// Why a cash link in a chat can't be collected from it.
enum CashCollectionBlock: Equatable {
    /// The viewer reads the chat but hasn't joined it.
    case notMember
    /// The viewer can't send in the chat.
    case cannotChat
}

/// Turns a rule verdict plus membership into what the screen draws.
///
/// Membership is a separate argument rather than part of ``conversationGate``
/// because it comes from somewhere else entirely: the rules are read off the
/// chat's metadata, while membership is derived by ``ConversationController``
/// from the group feed and from roster updates. Keeping the two apart means the
/// rules evaluation stays a pure function of the chat plus the user's holdings.
func conversationGatePresentation(_ gate: ConversationGate, isMember: Bool) -> ConversationGatePresentation {
    switch gate.listener {
    case .unsatisfied(_, let primary):
        // Rules never remove anyone: a member who no longer meets them, whether their balance fell
        // or the rules rose, keeps reading but can't speak until they meet them again.
        return isMember ? .readOnly(primary) : .blocked(primary)
    case .satisfied:
        // Satisfying the rules earns the transcript; joining earns the composer. A verdict that
        // guessed at a missing rate stays undetermined, so the transcript is never shown and then
        // taken back when the rate lands.
        guard isMember else { return gate.isProvisional ? .undetermined : .join(gate.headline) }
        switch gate.speaker {
        case .unsatisfied(_, let primary):  return .readOnly(primary)
        case .satisfied:                    return .open
        }
    }
}

/// The chat's entry rule as the group invite link card states it (node 10125:19164), or nil when it states none.
///
/// States the rule whether or not the viewer satisfies it. The line is broken after the label
/// rather than wherever the card's width falls, as the design breaks it. A dollar-token rule is
/// already fully stated by its dollar amount, so naming the token too says the same thing twice;
/// any other token genuinely needs naming, because the same $100 is a different quantity of each.
func groupRequirementLine(_ headline: ConversationGateRequirement?, mintName: String?) -> String? {
    switch headline {
    case .minimumBalance(let amount, let mint):
        let name = mint == .usdf ? nil : mintName
        let holding = name.map { "\(amount.formattedDroppingZeroFraction()) of \($0)" }
            ?? amount.formattedDroppingZeroFraction()
        return "Balance Requirement:\n\(holding)"
    case .staff:
        return "This chat is for Flipcash staff"
    case .never, .creator, .unsupported, .silenced:
        return nil
    case nil:
        return nil
    }
}

extension ConversationRosterSummary {

    /// "1 person" / "12 people", from ``memberCount`` rather than a roster's length — a large
    /// group embeds only a subset of its roster, so counting that would under-report the chat.
    var peopleCount: String {
        memberCount == 1 ? "1 person" : "\(memberCount) people"
    }

    /// Whether the chat may hold someone besides you: false only for a count of exactly one, so a
    /// count not yet read (zero) never shuts anyone out.
    var mayHaveOthers: Bool {
        memberCount != 1
    }
}
