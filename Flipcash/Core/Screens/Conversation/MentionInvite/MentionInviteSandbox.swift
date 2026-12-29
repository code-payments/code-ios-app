//
//  MentionInviteSandbox.swift
//  Flipcash
//

#if DEBUG
import SwiftUI
import FlipcashCore
import FlipcashUI
import FlipcashStore

/// The real mention-invite trays over fake services, with no sign-in and no money moved
/// (`--mention-invite-sandbox`, `--mention-invite-sandbox-open <scenario>`).
struct MentionInviteSandbox: View {

    /// Whether the app was launched with `--mention-invite-sandbox`.
    static var isRequested: Bool {
        ProcessInfo.processInfo.arguments.contains("--mention-invite-sandbox")
    }

    /// One way the offers can play out.
    enum Scenario: String, CaseIterable, Identifiable {
        case free, freeFailure, existing, paid, paidRefused, paidUnknown, paidSent, queue, paidShort

        var id: String { rawValue }

        var title: String {
            switch self {
            case .free: "Free start"
            case .freeFailure: "Free start, post fails once"
            case .existing: "Existing DM"
            case .paid: "Paid start"
            case .paidRefused: "Paid start, payment refused"
            case .paidUnknown: "Paid start, no answer"
            case .paidSent: "Paid start, DM never appears"
            case .queue: "Two mentions in one message"
            case .paidShort: "Paid start, short, then Add More Cash"
            }
        }

        var text: String {
            switch self {
            case .queue, .paidShort: "@bob and @carol should join"
            case .free, .freeFailure, .existing, .paid, .paidRefused, .paidUnknown, .paidSent: "hey @bob"
            }
        }
    }

    @State private var offers: MentionInviteOffers?
    @State private var last: String?

    var body: some View {
        VStack(spacing: 12) {
            ForEach(Scenario.allCases) { scenario in
                Button(scenario.title) { open(scenario) }
                    .buttonStyle(.subtleCompact)
            }
            if let last {
                Text("Last: \(last)")
                    .font(.appTextSmall)
                    .foregroundStyle(Color.textSecondary)
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.backgroundMain)
        .tray(item: presented, onDismiss: { offers?.dismissed() }) { presented in
            if let offers {
                MentionInviteTray(offers: offers, presented: presented) { _ in last = "deposit" }
            }
        }
        .task {
            let arguments = ProcessInfo.processInfo.arguments
            guard let i = arguments.firstIndex(of: "--mention-invite-sandbox-open"), i + 1 < arguments.count,
                  let scenario = Scenario(rawValue: arguments[i + 1]) else { return }
            try? await Task.sleep(for: .seconds(0.5))
            open(scenario)
        }
    }

    private var presented: Binding<MentionInviteOffers.Presented?> {
        Binding(
            get: { offers?.presented },
            set: { if $0 == nil { offers?.dragged() } }
        )
    }

    private func open(_ scenario: Scenario) {
        last = scenario.title
        let offers = MentionInviteOffers(services: MentionInviteSandboxServices(scenario), ledger: MentionInviteLedger())
        self.offers = offers
        Task {
            await offers.messageSent(scenario.text, in: MentionInviteChat(id: Self.group, isGroup: true, canInvite: true))
        }
    }

    static let group = ConversationID(data: Data(repeating: 1, count: 32))

    /// The icon the server gives USDF, so the sandbox's balance looks like a real one.
    static let usdfIconURL = URL(string: "https://currency-assets.flipcash-infra.net/5AMAA9JV9H97YYVxx8F6FsCMmTwXSuTTQneiup4RYAUQ/icon.png")!
}

/// Fake services for one sandbox scenario; the large-text snapshots draw the trays over them too.
final class MentionInviteSandboxServices: MentionInviteServices {

    private let scenario: MentionInviteSandbox.Scenario
    private var people: [String: UserID] = ["bob": UserID(), "carol": UserID()]
    private var dms: [UserID: ConversationID] = [:]
    private var failedPosts = 0

    init(_ scenario: MentionInviteSandbox.Scenario) {
        self.scenario = scenario
        if scenario == .existing, let bob = people["bob"] {
            dms[bob] = Self.dm
        }
    }

    private static let dm = ConversationID(data: Data(repeating: 9, count: 32))
    private static let shared = ConversationID(data: Data(repeating: 3, count: 32))

    private var isPaid: Bool {
        switch scenario {
        case .paid, .paidRefused, .paidUnknown, .paidSent, .paidShort: true
        case .free, .freeFailure, .existing, .queue: false
        }
    }

    func person(_ username: Username) async -> MentionInvitePerson? {
        guard let id = people[username.value] else { return nil }
        return MentionInvitePerson(userID: id, displayName: username.value, username: username, profile: .empty, isOwn: false)
    }

    func membership(of user: UserID, in group: ConversationID) async -> MembershipCheck { .notMember }
    func isBlocked(_ user: UserID) -> Bool { false }
    func existingDM(with user: UserID) -> ConversationID? { dms[user] }

    func sharedGroup(with user: UserID, excluding group: ConversationID) async throws -> ConversationID? {
        isPaid ? nil : Self.shared
    }

    func inviteLink(for group: ConversationID, canInvite: Bool) async throws -> URL {
        URL(string: "https://app.flipcash.com/g/sandbox")!
    }

    func openDM(recipient: UserID, rosterProof: ConversationID, idempotencyKey: UUID, attempt: PendingDMAttempt) async -> PendingDMOpener.Opened? {
        try? await Task.sleep(for: .seconds(0.6))
        dms[recipient] = Self.dm
        return .init(id: Self.dm, startedWith: rosterProof)
    }

    func post(_ text: String, to dm: PendingDMOpener.Opened, recipient: UserID) async -> Bool {
        try? await Task.sleep(for: .seconds(0.6))
        if scenario == .freeFailure, failedPosts == 0 {
            failedPosts += 1
            return false
        }
        return true
    }

    func waitForDM(with user: UserID, timeout: Duration) async -> ConversationID? {
        if scenario == .paidSent {
            try? await Task.sleep(for: .seconds(1))
            return nil
        }
        dms[user] = Self.dm
        return Self.dm
    }

    func payment(to person: MentionInvitePerson) -> any MentionInvitePaying {
        let result: MentionInvitePayResult = switch scenario {
        case .paidRefused: .refused
        case .paidUnknown: .noAnswer
        case .paidShort: .declined
        case .free, .freeFailure, .existing, .queue, .paid, .paidSent: .paid
        }
        return MentionInviteSandboxPayment(result: result, asksForDeposit: scenario == .paidShort)
    }
}

@Observable
private final class MentionInviteSandboxPayment: MentionInvitePaying {

    private let result: MentionInvitePayResult
    /// Stands in for `Add More Cash` on the shortfall dialog, which the sandbox doesn't show.
    private let asksForDeposit: Bool

    init(result: MentionInvitePayResult, asksForDeposit: Bool = false) {
        self.result = result
        self.asksForDeposit = asksForDeposit
    }

    let amount: FiatAmount? = FiatAmount(value: 1, currency: .usd)
    var selectedBalance: ExchangedBalance? { Self.balance }
    var paymentOptions: [ExchangedBalance] { [Self.balance] }
    var depositMint: PublicKey?

    func select(_ balance: ExchangedBalance) {}
    func prewarm() async {}

    func pay() async -> MentionInvitePayResult {
        try? await Task.sleep(for: .seconds(1))
        if asksForDeposit { depositMint = .usdf }
        return result
    }

    private static let balance: ExchangedBalance = {
        let quarks: UInt64 = 25_000_000
        let stored = try! StoredBalance(
            quarks: quarks,
            symbol: "USDF",
            name: "Dollars",
            supplyFromBonding: nil,
            sellFeeBps: nil,
            mint: .usdf,
            vmAuthority: nil,
            updatedAt: Date(),
            imageURL: MentionInviteSandbox.usdfIconURL,
            costBasis: 0
        )
        return ExchangedBalance(
            stored: stored,
            exchangedFiat: ExchangedFiat.compute(
                onChainAmount: TokenAmount(quarks: quarks, mint: .usdf),
                rate: .oneToOne,
                supplyQuarks: nil
            )
        )
    }()
}
#endif
