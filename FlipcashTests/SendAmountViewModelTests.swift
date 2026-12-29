//
//  SendAmountViewModelTests.swift
//  FlipcashTests
//

import Foundation
import Testing
import UIKit
import SharedCore
import FlipcashAPI
@testable import FlipcashCore
@testable import Flipcash

@MainActor
@Suite("SendAmountViewModel", .serialized)
struct SendAmountViewModelTests {

    // MARK: - Helpers

    private static let recipient: PublicKey = .generate()!

    static func makeContact(displayName: String = "Alice", dmChatID: Data? = nil) -> ResolvedContact {
        ResolvedContact(
            contactId: "test-contact",
            displayName: displayName,
            phoneE164: "+15551234567",
            nationalPhone: "(555) 123-4567",
            imageData: nil,
            dmChatID: dmChatID
        )
    }

    /// View model over the `.mock` container, for amount/validation tests that
    /// never submit. `sendAction`-driven tests build their own funded container.
    static func createViewModel(displayName: String = "Alice") -> SendAmountViewModel {
        SendAmountViewModel(
            sessionContainer: .mock,
            target: .contact(makeContact(displayName: displayName)),
            mint: nil
        )
    }

    /// Funded USDF container + test rates, mirroring the production amount-entry
    /// path so `sendAction` clears the local sufficiency gate and reaches the
    /// recipient resolve.
    static func makeFundedContainer() throws -> SessionContainer {
        let container = try SessionContainer.makeTest(holdings: [
            SessionContainer.Holding(mint: .usdf, quarks: 100_000_000), // $100 USDF
        ])
        container.ratesController.configureTestRates(rates: [.oneToOne])
        return container
    }

    /// Funded USDF container with a pinned fresh USD verified state and send
    /// limits — everything `sendAction` needs to clear the pin and limit gates
    /// and reach an actual `sender.send`. (`makeFundedContainer` omits the pin
    /// so its tests exercise the rate-unavailable branch.)
    static func makeReadyToSendContainer(sendLimitUSD: Decimal = 1000) async throws -> SessionContainer {
        let limit = FiatAmount(value: sendLimitUSD, currency: .usd)
        let container = try SessionContainer.makeTest(
            holdings: [.init(mint: .usdf, quarks: 100_000_000)], // $100 USDF
            limits: Limits(
                sinceDate: .now,
                fetchDate: .now,
                sendLimits: [.usd: SendLimit(
                    nextTransaction: limit,
                    maxPerTransaction: limit,
                    maxPerDay: limit
                )]
            )
        )
        container.ratesController.configureTestRates(
            balanceCurrency: .usd,
            rates: [Rate(fx: 1.0, currency: .usd)]
        )
        await container.ratesController.verifiedProtoService.saveRates([
            .freshRate(currencyCode: "USD", rate: 1.0)
        ])
        return container
    }

    // MARK: - Init resolution

    @Test("Init with no mint and no prior selection prefers a community currency over USDF")
    func testInit_NoMint_NoSelection_SkipsUSDF() throws {
        // USDF is sendable, but it holds the highest value on nearly every
        // account — auto-picking it would open every send in Dollars, so the
        // resolver prefers the launchpad currency and keeps Dollars as a fallback.
        let container = try SessionContainer.makeTest(holdings: [
            SessionContainer.Holding(mint: .usdf, quarks: 100_000_000_000), // $100k USDF — sorts first
            SessionContainer.Holding(
                mint: .makeLaunchpad(address: .jeffy, supplyFromBonding: 10_000 * 10_000_000_000),
                quarks: 1_000_000_000_000
            ),
        ])
        container.ratesController.selectedTokenMint = nil

        let viewModel = SendAmountViewModel(sessionContainer: container, target: .contact(Self.makeContact()), mint: nil)

        #expect(viewModel.selectedBalance?.stored.mint == .jeffy)
        #expect(container.ratesController.selectedTokenMint == .jeffy)
    }

    @Test("Init with a stale USDF global selection still resolves to a community currency")
    func testInit_NoMint_StaleUSDFSelection_SkipsUSDF() throws {
        // `ensureValidTokenSelection` parks the global selection on the highest
        // balance, which is routinely USDF — that isn't an intentional Dollars pick.
        let container = try SessionContainer.makeTest(holdings: [
            SessionContainer.Holding(mint: .usdf, quarks: 100_000_000_000),
            SessionContainer.Holding(
                mint: .makeLaunchpad(address: .jeffy, supplyFromBonding: 10_000 * 10_000_000_000),
                quarks: 1_000_000_000_000
            ),
        ])
        container.ratesController.selectToken(.usdf, source: .automatic)

        let viewModel = SendAmountViewModel(sessionContainer: container, target: .contact(Self.makeContact()), mint: nil)

        #expect(viewModel.selectedBalance?.stored.mint == .jeffy)
        #expect(container.ratesController.selectedTokenMint == .jeffy)
    }

    @Test("A view model built before balances load resolves once they arrive")
    func testInit_NoBalancesYet_ResolvesWhenBalancesArrive() async throws {
        // A tip deep link builds the view model at the coldest point of a cold
        // launch, before the balance list has loaded. The initial resolve comes
        // up empty; without a re-resolve that nil sticks for the life of the
        // flow — an empty token pill and a swipe that fails the `submit` guard.
        let container = try SessionContainer.makeTest(holdings: [])
        container.ratesController.configureTestRates(rates: [.oneToOne])
        container.ratesController.selectedTokenMint = nil

        let viewModel = SendAmountViewModel(
            sessionContainer: container,
            target: .tip(TipRecipient(userID: UUID(), displayName: "Fred", origin: .tipcard)),
            mint: nil
        )
        #expect(viewModel.selectedBalance == nil)

        let mint = MintMetadata.makeLaunchpad(
            address: .jeffy,
            supplyFromBonding: 10_000 * 10_000_000_000
        )
        let now = Date.now
        try container.database.insert(mints: [mint], date: now)
        try container.database.transaction { db in
            try db.insertBalance(quarks: 1_000_000_000_000, mint: mint.address, costBasis: 0, date: now)
        }
        NotificationCenter.default.post(name: .databaseDidChange, object: nil)

        try await waitUntil(viewModel) { $0.selectedBalance?.stored.mint == .jeffy }
        #expect(container.ratesController.selectedTokenMint == .jeffy)
    }

    @Test("An explicit currency pick is not overwritten when balances later arrive")
    func testInit_ExplicitPick_SurvivesLateBalanceArrival() async throws {
        let container = try SessionContainer.makeTest(holdings: [])
        container.ratesController.configureTestRates(rates: [.oneToOne])

        let viewModel = SendAmountViewModel(
            sessionContainer: container,
            target: .contact(Self.makeContact()),
            mint: nil
        )
        viewModel.selectCurrencyAction(exchangedBalance: ExchangedBalance.makeTest())

        let mint = MintMetadata.makeLaunchpad(
            address: .jeffy,
            supplyFromBonding: 10_000 * 10_000_000_000
        )
        let now = Date.now
        try container.database.insert(mints: [mint], date: now)
        try container.database.transaction { db in
            try db.insertBalance(quarks: 1_000_000_000_000, mint: mint.address, costBasis: 0, date: now)
        }
        NotificationCenter.default.post(name: .databaseDidChange, object: nil)
        try await Task.sleep(for: .milliseconds(50))

        #expect(viewModel.selectedBalance?.stored.mint == .usdf)
    }

    // MARK: - canSend

    @Test("canSend is false when no amount is entered")
    func canSend_emptyAmount_isFalse() {
        let viewModel = Self.createViewModel()
        viewModel.selectCurrencyAction(exchangedBalance: ExchangedBalance.makeTest())
        viewModel.enteredAmount = ""
        #expect(viewModel.canSend == false)
    }

    @Test("canSend is false when the entered amount can't parse as a positive decimal")
    func canSend_invalidAmount_isFalse() {
        let viewModel = Self.createViewModel()
        viewModel.selectCurrencyAction(exchangedBalance: ExchangedBalance.makeTest())
        viewModel.enteredAmount = "not-a-number"
        #expect(viewModel.canSend == false)
    }

    @Test("canSend is false for a zero amount")
    func canSend_zero_isFalse() {
        let viewModel = Self.createViewModel()
        viewModel.selectCurrencyAction(exchangedBalance: ExchangedBalance.makeTest())
        viewModel.enteredAmount = "0"
        #expect(viewModel.canSend == false)
    }

    @Test("canSend is false when no balance is selected")
    func canSend_noSelectedBalance_isFalse() {
        let viewModel = SendAmountViewModel(
            sessionContainer: .mock,
            target: .contact(Self.makeContact()),
            mint: .generate()!  // unknown mint forces selectedBalance to nil
        )
        viewModel.enteredAmount = "10"
        #expect(viewModel.canSend == false)
    }

    @Test("canSend is true for a positive amount, never gated on recipient resolution")
    func canSend_positiveAmount_isTrueWithoutResolution() {
        let viewModel = Self.createViewModel()
        viewModel.selectCurrencyAction(exchangedBalance: ExchangedBalance.makeTest())
        viewModel.enteredAmount = "5"
        // No resolve has happened — canSend reflects amount validity only, so a
        // red subtitle in EnterAmountView would mean over-limit, not unresolved.
        #expect(viewModel.canSend == true)
    }

    // MARK: - Locale amount parsing

    // Inputs are built with `AmountValidator.localizedDecimalSeparator`, exactly what the
    // keypad's decimal key inserts. On dot-decimal runners these pass trivially;
    // only on a comma-decimal runner (simulator/device region) can they catch a
    // parse that stops at the comma and drops the fraction.

    @Test("canSend accepts a sub-unit amount typed with the locale decimal separator")
    func canSend_localeSeparatorFraction_isTrue() {
        let viewModel = Self.createViewModel()
        viewModel.selectCurrencyAction(exchangedBalance: ExchangedBalance.makeTest())
        viewModel.enteredAmount = "0\(AmountValidator.localizedDecimalSeparator)50"
        #expect(viewModel.canSend == true)
    }

    @Test("prepareSubmission keeps the fraction of an amount typed with the locale decimal separator")
    func prepareSubmission_localeSeparatorFraction_keepsFraction() async throws {
        let container = try await Self.makeReadyToSendContainer()
        let viewModel = SendAmountViewModel(
            sessionContainer: container,
            target: .contact(Self.makeContact()),
            mint: .usdf
        )
        viewModel.enteredAmount = "1\(AmountValidator.localizedDecimalSeparator)50"

        let submission = try #require(await viewModel.prepareSubmission())

        #expect(submission.amount.nativeAmount.value == Decimal(string: "1.5"))
    }

    // MARK: - selectCurrencyAction

    @Test("selectCurrencyAction syncs selectedBalance and ratesController")
    func selectCurrency_syncsBalanceAndRates() {
        let viewModel = Self.createViewModel()
        let balance = ExchangedBalance.makeTest(mint: .jeffy, quarks: 1_000_000_000_000, supplyQuarks: 10_000 * 10_000_000_000)
        viewModel.selectCurrencyAction(exchangedBalance: balance)
        #expect(viewModel.selectedBalance?.stored.mint == .jeffy)
        #expect(viewModel.ratesController.selectedTokenMint == .jeffy)
    }

    @Test("selectCurrencyAction clears entered amount")
    func selectCurrency_clearsEnteredAmount() {
        let viewModel = Self.createViewModel()
        viewModel.enteredAmount = "42.00"
        viewModel.selectCurrencyAction(exchangedBalance: ExchangedBalance.makeTest())
        #expect(viewModel.enteredAmount == "")
    }

    // MARK: - sendAction

    @Test("sendAction with empty amount is a no-op and does not call sender")
    func sendAction_emptyAmount_isNoOp() async {
        let sender = MockSession()
        let viewModel = SendAmountViewModel(
            sessionContainer: .mock,
            target: .contact(Self.makeContact()),
            mint: nil,
            sender: sender
        )
        viewModel.selectCurrencyAction(exchangedBalance: ExchangedBalance.makeTest())
        viewModel.enteredAmount = ""

        let outcome = await viewModel.sendAction()

        #expect(outcome == .failed)
        #expect(sender.sendCalls.isEmpty)
        #expect(viewModel.session.dialogItem == nil)  // silent no-op: no dialog
    }

    @Test("sendAction with insufficient funds surfaces a dialog and resolves nothing")
    func sendAction_insufficientFunds_skipsResolveAndSend() async {
        let mock = MockSession()
        let viewModel = SendAmountViewModel(
            sessionContainer: .mock,
            target: .contact(Self.makeContact()),
            mint: nil,
            sender: mock,
            resolver: mock
        )
        // Empty balance + non-zero entered amount → hasSufficientFunds == .insufficient.
        viewModel.selectCurrencyAction(exchangedBalance: ExchangedBalance.makeTest(quarks: 0))
        viewModel.enteredAmount = "5"

        let outcome = await viewModel.sendAction()

        #expect(outcome == .failed)
        // Sufficiency is checked first, so a short balance never hits the network.
        #expect(mock.resolveContactCalls.isEmpty)
        #expect(mock.sendCalls.isEmpty)
        let title = viewModel.session.dialogItem?.title
        #expect(title == "You Need More Cash" || title?.contains("Short") == true)
    }

    @Test("sendAction with a NOT_FOUND recipient returns .recipientNotFound, surfaces a dialog, does not send")
    func sendAction_recipientNotFound_popsAndSkipsSend() async throws {
        let container = try Self.makeFundedContainer()
        let mock = MockSession()
        mock.resolveContactHandler = { _ in throw ErrorResolve.notFound }
        let viewModel = SendAmountViewModel(
            sessionContainer: container,
            target: .contact(Self.makeContact()),
            mint: .usdf,
            sender: mock,
            resolver: mock
        )
        viewModel.enteredAmount = "5"

        let outcome = await viewModel.sendAction()

        #expect(outcome == .recipientNotFound)
        #expect(mock.sendCalls.isEmpty)
        #expect(container.session.dialogItem?.title == "Not on Flipcash")
    }

    @Test("sendAction with a resolve network failure stays put, retries once, surfaces a dialog, does not send")
    func sendAction_resolveNetworkFailure_staysAndSkipsSend() async throws {
        let container = try Self.makeFundedContainer()
        let mock = MockSession()
        mock.resolveContactHandler = { _ in throw ErrorResolve.transportFailure }
        let viewModel = SendAmountViewModel(
            sessionContainer: container,
            target: .contact(Self.makeContact()),
            mint: .usdf,
            sender: mock,
            resolver: mock
        )
        viewModel.enteredAmount = "5"

        let outcome = await viewModel.sendAction()

        #expect(outcome == .failed)
        #expect(mock.resolveContactCalls.count == 2)  // initial attempt + one retry
        #expect(mock.sendCalls.isEmpty)
        #expect(container.session.dialogItem?.title == "Couldn't Send")
    }

    @Test("sendAction retries a transient resolve failure once, then sends successfully")
    func sendAction_resolveRetriesThenSucceeds_sends() async throws {
        let container = try await Self.makeReadyToSendContainer()
        let mock = MockSession()
        var attempts = 0
        mock.resolveContactHandler = { _ in
            attempts += 1
            if attempts == 1 { throw ErrorResolve.transportFailure }
            return Self.recipient
        }
        mock.sendHandler = { _, _, _ in }
        let viewModel = SendAmountViewModel(
            sessionContainer: container,
            target: .contact(Self.makeContact()),
            mint: .usdf,
            sender: mock,
            resolver: mock
        )
        viewModel.enteredAmount = "5"

        let outcome = await viewModel.sendAction()

        // First resolve attempt throws networkError; the retry resolves and the
        // send completes end-to-end — proving the flow proceeds past the resolve.
        #expect(outcome == .success)
        #expect(mock.resolveContactCalls.count == 2)
        #expect(mock.sendCalls.count == 1)
    }

    @Test("sendAction caches the resolved recipient so a retried send doesn't re-resolve")
    func sendAction_cachesResolvedRecipient() async throws {
        let container = try Self.makeFundedContainer()
        let mock = MockSession()
        mock.resolveContactHandler = { _ in Self.recipient }
        let viewModel = SendAmountViewModel(
            sessionContainer: container,
            target: .contact(Self.makeContact()),
            mint: .usdf,
            sender: mock,
            resolver: mock
        )
        viewModel.enteredAmount = "5"

        await viewModel.sendAction()               // resolves (call #1), then rate-unavailable
        let second = await viewModel.sendAction()  // re-enters; reuses the cached recipient

        // The second call ran the full flow yet the resolve count stayed at 1 —
        // the cache, not an early bail, suppressed re-resolution.
        #expect(second == .failed)
        #expect(mock.resolveContactCalls.count == 1)
    }

    @Test("sendAction surfaces a rate-unavailable dialog when no pinned VerifiedState is cached")
    func sendAction_noPinnedState_setsRateUnavailableDialog() async throws {
        let container = try Self.makeFundedContainer()
        let mock = MockSession()
        mock.resolveContactHandler = { _ in Self.recipient }
        let viewModel = SendAmountViewModel(
            sessionContainer: container,
            target: .contact(Self.makeContact()),
            mint: .usdf,
            sender: mock,
            resolver: mock
        )
        viewModel.enteredAmount = "5"

        let outcome = await viewModel.sendAction()

        // Pinned VerifiedState is absent in tests → rate-unavailable branch.
        #expect(outcome == .failed)
        #expect(mock.sendCalls.isEmpty)
        #expect(container.session.dialogItem?.title == "Rate Unavailable")
    }

    @Test("sendAction with a pinned rate, funds, and a resolved recipient sends and returns .success")
    func sendAction_success_sendsAndReturnsSuccess() async throws {
        let container = try await Self.makeReadyToSendContainer()
        let mock = MockSession()
        mock.resolveContactHandler = { _ in Self.recipient }
        mock.sendHandler = { _, _, _ in }  // succeeds
        let viewModel = SendAmountViewModel(
            sessionContainer: container,
            target: .contact(Self.makeContact()),
            mint: .usdf,
            sender: mock,
            resolver: mock
        )
        viewModel.enteredAmount = "5"

        let outcome = await viewModel.sendAction()

        #expect(outcome == .success)
        #expect(mock.sendCalls.count == 1)
        #expect(mock.sendCalls.first?.destination == Self.recipient)
        #expect(container.session.dialogItem == nil)
    }

    @Test("sendAction attaches chat metadata when the contact has a DM chat and own phone is linked")
    func sendAction_withDmChatAndOwnPhone_attachesChatMetadata() async throws {
        let container = try await Self.makeReadyToSendContainer()
        let ownPhone = try #require(Phone("+14155550100"))
        container.session.profile = Profile(displayName: "Me", phone: ownPhone, email: nil)
        let mock = MockSession()
        mock.resolveContactHandler = { _ in Self.recipient }
        mock.sendHandler = { _, _, _ in }
        let dmChatID = Data(repeating: 0x07, count: 32)
        let viewModel = SendAmountViewModel(
            sessionContainer: container,
            target: .contact(Self.makeContact(dmChatID: dmChatID)),
            mint: .usdf,
            sender: mock,
            resolver: mock
        )
        viewModel.enteredAmount = "5"

        let outcome = await viewModel.sendAction()

        #expect(outcome == .success)
        let chat = try #require(mock.sendCalls.first?.chat)
        guard case .contactDm(let chatID, let source, let destination) = chat else {
            Issue.record("Expected contactDm metadata, got \(chat)")
            return
        }
        #expect(chatID == ConversationID(data: dmChatID))
        #expect(source == ownPhone.e164)
        #expect(destination == "+15551234567")
    }

    @Test("sendAction submits without chat metadata when the contact has no DM chat")
    func sendAction_withoutDmChat_sendsWithNilChat() async throws {
        let container = try await Self.makeReadyToSendContainer()
        let ownPhone = try #require(Phone("+14155550100"))
        container.session.profile = Profile(displayName: "Me", phone: ownPhone, email: nil)
        let mock = MockSession()
        mock.resolveContactHandler = { _ in Self.recipient }
        mock.sendHandler = { _, _, _ in }
        let viewModel = SendAmountViewModel(
            sessionContainer: container,
            target: .contact(Self.makeContact()),
            mint: .usdf,
            sender: mock,
            resolver: mock
        )
        viewModel.enteredAmount = "5"

        let outcome = await viewModel.sendAction()

        #expect(outcome == .success)
        #expect(mock.sendCalls.count == 1)
        #expect(mock.sendCalls.first?.chat == nil)
    }

    @Test("sendAction returns .failed with a dialog when the send itself throws")
    func sendAction_sendThrows_returnsFailed() async throws {
        let container = try await Self.makeReadyToSendContainer()
        let mock = MockSession()
        mock.resolveContactHandler = { _ in Self.recipient }
        mock.sendHandler = { _, _, _ in throw URLError(.timedOut) }
        let viewModel = SendAmountViewModel(
            sessionContainer: container,
            target: .contact(Self.makeContact()),
            mint: .usdf,
            sender: mock,
            resolver: mock
        )
        viewModel.enteredAmount = "5"

        let outcome = await viewModel.sendAction()

        #expect(outcome == .failed)
        #expect(mock.sendCalls.count == 1)  // the send was attempted
        #expect(container.session.dialogItem?.title == "Couldn't Send")
    }

    @Test("sendAction over the send limit returns .failed with the limit dialog and never sends")
    func sendAction_overSendLimit_returnsFailed() async throws {
        let container = try await Self.makeReadyToSendContainer(sendLimitUSD: 1)
        let mock = MockSession()
        mock.resolveContactHandler = { _ in Self.recipient }
        mock.sendHandler = { _, _, _ in }
        let viewModel = SendAmountViewModel(
            sessionContainer: container,
            target: .contact(Self.makeContact()),
            mint: .usdf,
            sender: mock,
            resolver: mock
        )
        viewModel.enteredAmount = "5"  // exceeds the $1 limit

        let outcome = await viewModel.sendAction()

        #expect(outcome == .failed)
        #expect(mock.sendCalls.isEmpty)  // the limit gate blocks before sending
        #expect(container.session.dialogItem?.title == "Transaction Limit Reached")
    }

    @Test("A submission with no resolved balance surfaces a dialog instead of failing silently")
    func submit_noSelectedBalance_surfacesDialog() async throws {
        // The swipe control swallows a `.failed` outcome and just resets its
        // knob, so this branch has to report and dialog for itself.
        let container = try SessionContainer.makeTest(holdings: [])
        container.ratesController.configureTestRates(rates: [.oneToOne])
        let mock = MockSession()
        let viewModel = SendAmountViewModel(
            sessionContainer: container,
            target: .tip(TipRecipient(userID: UUID(), displayName: "Fred", origin: .tipcard)),
            mint: nil,
            sender: mock,
            resolver: mock
        )
        #expect(viewModel.selectedBalance == nil)

        let outcome = await viewModel.submit(entered: 5)

        #expect(outcome == .failed)
        #expect(mock.sendCalls.isEmpty)
        #expect(mock.resolveUserIDCalls.isEmpty)
        #expect(container.session.dialogItem?.title == "Balance Unavailable")
    }

    // MARK: - Warmed rate proof

    @Test("A rate proof warmed for one currency is not sent after switching to another")
    func warmedProofForPreviousCurrency() async throws {
        let limit = FiatAmount(value: 1000, currency: .usd)
        let supplyFromBonding: UInt64 = 10_000 * 10_000_000_000
        let container = try SessionContainer.makeTest(
            holdings: [
                .init(mint: .usdf, quarks: 100_000_000),
                .init(
                    mint: .makeLaunchpad(address: .jeffy, supplyFromBonding: supplyFromBonding),
                    quarks: 1_000_000_000_000
                ),
            ],
            limits: Limits(
                sinceDate: .now,
                fetchDate: .now,
                sendLimits: [.usd: SendLimit(nextTransaction: limit, maxPerTransaction: limit, maxPerDay: limit)]
            )
        )
        container.ratesController.configureTestRates(balanceCurrency: .usd, rates: [Rate(fx: 1.0, currency: .usd)])
        let mock = MockSession()
        mock.resolveUserIDHandler = { _ in Self.recipient }
        mock.sendHandler = { _, _, _ in }
        let viewModel = SendAmountViewModel(
            sessionContainer: container,
            target: .tip(TipRecipient(userID: UUID(), displayName: "Fred", origin: .tipcard)),
            mint: .jeffy,
            sender: mock,
            resolver: mock,
            pendingDMOpener: Self.makeClearOpener(container: container)
        )
        #expect(viewModel.selectedBalance?.stored.mint == .jeffy)

        // No proof is cached yet, so the warm-up for the community currency keeps polling.
        let warming = Task { await viewModel.prewarmVerifiedRate() }
        try await Task.sleep(for: .milliseconds(100))
        let dollars = try #require(viewModel.paymentOptions.first { $0.stored.mint == .usdf })
        viewModel.selectCurrencyAction(exchangedBalance: dollars)
        await container.ratesController.verifiedProtoService.saveRates([.freshRate(currencyCode: "USD", rate: 1.0)])
        await container.ratesController.verifiedProtoService.saveReserveStates([
            .freshReserve(mint: .jeffy, supplyFromBonding: supplyFromBonding)
        ])
        await warming.value

        viewModel.enteredAmount = "1"
        let outcome = await viewModel.sendAction()

        #expect(outcome == .success)
        #expect(mock.sendCalls.count == 1)
        #expect(mock.sendCalls.first?.verifiedState.reserveProto == nil)
    }

    // MARK: - Tip targets

    @Test("A Flipcard-scan payment that opens the DM resolves by user id and sends a tip")
    func sendAction_tipTarget_attachesTipDmMetadata() async throws {
        let container = try await Self.makeReadyToSendContainer()
        let recipientID = UUID()
        let mock = MockSession()
        mock.resolveUserIDHandler = { _ in Self.recipient }
        mock.sendHandler = { _, _, _ in }
        let viewModel = Self.makeTipViewModel(container: container, recipientID: recipientID, origin: .tipcard, mock: mock)
        viewModel.enteredAmount = "5"

        let outcome = await viewModel.sendAction()

        #expect(outcome == .success)
        #expect(mock.resolveUserIDCalls == [recipientID])
        #expect(mock.resolveContactCalls.isEmpty)
        let chat = try #require(mock.sendCalls.first?.chat)
        guard case .tipDm(let chatID, let origin, let action) = chat else {
            Issue.record("Expected tipDm metadata, got \(chat)")
            return
        }
        #expect(chatID == ConversationID.tipDm(between: container.session.userID, and: recipientID))
        #expect(origin == .tipcard)
        #expect(action == .tip)
    }

    @Test("The payment that opens the DM sends cash unless it came from a scanned Flipcard")
    func sendAction_openingDMFromChat_sendsCash() async throws {
        let container = try await Self.makeFloorContainer()
        let recipientID = UUID()
        container.session.cacheUserProfile(
            Self.makeRecipientProfile(fee: .usd(5)),
            for: recipientID
        )
        let mock = MockSession()
        mock.resolveUserIDHandler = { _ in Self.recipient }
        mock.sendHandler = { _, _, _ in }
        // What a chat, a profile reached any way but a scan, and the username
        // lookup all build: a `.chat` target for someone with no DM yet.
        let viewModel = Self.makeTipViewModel(container: container, recipientID: recipientID, origin: .chat, mock: mock)
        viewModel.enteredAmount = "5"

        // The recipient's fee still buys the conversation, whatever the verb.
        #expect(viewModel.opensTipDM)
        #expect(viewModel.tipFloor(in: .usd) == .recipientFee(.usd(5)))

        let outcome = await viewModel.sendAction()

        #expect(outcome == .success)
        let chat = try #require(mock.sendCalls.first?.chat)
        guard case .tipDm(_, let origin, let action) = chat else {
            Issue.record("Expected tipDm metadata, got \(chat)")
            return
        }
        // A `CHAT` location was denied with "tip dm has not been initialized"
        // before the thread existed, so the opening payment keeps `FLIPCARD`.
        #expect(origin == .tipcard)
        #expect(action == .send)
        #expect(!chat.isTip)
        let proto = try Flipcash_Intent_V1_AppMetadata(serializedBytes: chat.serializedAppMetadata())
        #expect(proto.chat.dmPayment.action == .send)
    }

    @Test("Only a profile reached by scanning a Flipcard sends a tip", arguments: [
        (UserProfileOrigin.scan, TipOrigin.tipcard),
        (.directMessage, .chat),
        (.groupMember(.test(1)), .chat),
        (.mention, .chat),
        (.deeplink, .chat),
        (.transaction, .chat),
        (.joinRequest, .chat),
        (.communityLeader, .chat),
    ])
    func profileOrigin_mapsToTipOrigin(profileOrigin: UserProfileOrigin, expected: TipOrigin) {
        #expect(profileOrigin.tipOrigin == expected)
    }

    @Test("Once the DM exists, an in-chat send still reports as chat")
    func sendAction_tipExistingDMFromChat_reportsChat() async throws {
        let container = try await Self.makeReadyToSendContainer()
        let recipientID = UUID()
        try await Self.seedTipDM(in: container, with: recipientID)
        let mock = MockSession()
        mock.resolveUserIDHandler = { _ in Self.recipient }
        mock.sendHandler = { _, _, _ in }
        let viewModel = Self.makeTipViewModel(container: container, recipientID: recipientID, origin: .chat, mock: mock)
        viewModel.enteredAmount = "5"

        let outcome = await viewModel.sendAction()

        #expect(outcome == .success)
        let chat = try #require(mock.sendCalls.first?.chat)
        guard case .tipDm(_, let origin, let action) = chat else {
            Issue.record("Expected tipDm metadata, got \(chat)")
            return
        }
        #expect(origin == .chat)
        #expect(action == .send)
    }

    @Test("A tip below the server minimum is blocked before submission")
    func sendAction_tipTarget_belowMinimumBlocks() async throws {
        let container = try await Self.makeReadyToSendContainer()
        container.session.userFlags = .fixture(tipPresets: [
            UserFlags.TipPresets(currency: .usd, minimum: 1, low: 5, medium: 10, high: 20),
        ])
        let recipientID = UUID()
        let mock = MockSession()
        mock.resolveUserIDHandler = { _ in Self.recipient }
        mock.sendHandler = { _, _, _ in }
        let viewModel = Self.makeTipViewModel(container: container, recipientID: recipientID, origin: .tipcard, mock: mock)
        viewModel.enteredAmount = "0\(AmountValidator.localizedDecimalSeparator)50"

        let outcome = await viewModel.sendAction()

        #expect(outcome == .failed)
        #expect(mock.sendCalls.isEmpty)
        #expect(container.session.dialogItem?.title == "$1.00 Minimum Tip")
    }

    @Test("A tip at exactly the displayed minimum is allowed")
    func sendAction_tipTarget_atMinimumSends() async throws {
        let container = try await Self.makeReadyToSendContainer()
        container.session.userFlags = .fixture(tipPresets: [
            UserFlags.TipPresets(currency: .usd, minimum: 1, low: 5, medium: 10, high: 20),
        ])
        let recipientID = UUID()
        let mock = MockSession()
        mock.resolveUserIDHandler = { _ in Self.recipient }
        mock.sendHandler = { _, _, _ in }
        let viewModel = Self.makeTipViewModel(container: container, recipientID: recipientID, origin: .tipcard, mock: mock)
        viewModel.enteredAmount = "1"

        let outcome = await viewModel.sendAction()

        #expect(outcome == .success)
        #expect(mock.sendCalls.count == 1)
    }

    @Test("A contact send never consults the tip minimum")
    func sendAction_contactTarget_ignoresTipMinimum() async throws {
        let container = try await Self.makeReadyToSendContainer()
        container.session.userFlags = .fixture(tipPresets: [
            UserFlags.TipPresets(currency: .usd, minimum: 1, low: 5, medium: 10, high: 20),
        ])
        let mock = MockSession()
        mock.resolveContactHandler = { _ in Self.recipient }
        mock.sendHandler = { _, _, _ in }
        let viewModel = SendAmountViewModel(
            sessionContainer: container,
            target: .contact(Self.makeContact()),
            mint: .usdf,
            sender: mock,
            resolver: mock
        )
        viewModel.enteredAmount = "0\(AmountValidator.localizedDecimalSeparator)50"

        let outcome = await viewModel.sendAction()

        #expect(outcome == .success)
        #expect(mock.sendCalls.count == 1)
    }

    // MARK: - First sends from a private group

    @MainActor
    private struct Starter: DMStarting {
        let start: @MainActor (UserID, ConversationID, UUID) throws -> Conversation

        func startDM(recipient: UserID, rosterProof: ConversationID, idempotencyKey: UUID) async throws -> Conversation {
            try start(recipient, rosterProof, idempotencyKey)
        }
    }

    private func pendingEntry(_ recipient: UserID) -> PendingDMStart {
        PendingDMStart(dm: PendingDM(
            recipient: recipient, recipientName: "Fred", rosterProof: .test(7), draft: "", source: .memberTray
        ))
    }

    private func makeOpener(
        in container: SessionContainer,
        feed: MockConversations,
        coldBlocklist: BlocklistControllerTests.FakeBlocklisting? = nil,
        rosters: GroupRosters = .fixture { _ in [] },
        starter: Starter = Starter { _, _, _ in
            Issue.record("An existing DM must not be started again")
            throw ErrorStartChat.denied
        }
    ) async -> PendingDMOpener {
        let blocklist = await blocklist(coldBlocklist ?? .init(), in: container, refreshed: coldBlocklist == nil)
        let controller = ConversationController(
            fetching: feed, membership: feed, viewerSettings: feed, messaging: feed, streaming: feed,
            contactNaming: MockDMContactNaming(), database: container.database,
            owner: container.session.ownerKeyPair, selfUserID: container.session.userID
        )
        await controller.loadFeed(type: .tipDm)
        return PendingDMOpener(
            session: container.session, conversationController: controller, blocklist: blocklist,
            rosters: rosters, starter: starter
        )
    }

    private func cashSheet(
        _ entry: PendingDMStart, container: SessionContainer, opener: PendingDMOpener, sender: MockSession
    ) throws -> SendAmountViewModel {
        let target = try #require(entry.cashTarget(owner: container.session.userID, loadingPhotos: 0))
        let model = SendAmountViewModel(
            sessionContainer: container, target: target,
            mint: .usdf, sender: sender, resolver: sender, pendingDMOpener: opener
        )
        model.enteredAmount = "1"
        return model
    }

    private func tipDM(owner: UserID, peer: UserID) -> Conversation {
        Conversation(
            id: .tipDm(between: owner, and: peer),
            members: [ConversationMember(userID: owner, displayName: "Me"), ConversationMember(userID: peer, displayName: "Fred")],
            lastMessage: nil, lastActivity: .now, type: .tipDm, useE2Ee: true
        )
    }

    @Test(
        "A feed arrival after a lost or invalidated start still needs both memberships for cash",
        arguments: [true, false], [true, false]
    )
    func retryCashAfterStart(lostResponse: Bool, removeOwner: Bool) async throws {
        let container = try await Self.makeReadyToSendContainer()
        let owner = container.session.userID
        let peer = UUID()
        let entry = pendingEntry(peer)
        let group = entry.dm.rosterProof
        let dm = tipDM(owner: owner, peer: peer)
        let feed = MockConversations()
        let rosters = GroupRosters.fixture { _ in dm.members }
        let removed = removeOwner ? owner : peer
        var calls = 0
        let starter = Starter { recipient, proof, key in
            calls += 1
            #expect(entry.attempt.startRequested)
            #expect(recipient == peer)
            #expect(proof == group)
            #expect(key == entry.idempotencyKey)
            if lostResponse { throw ErrorStartChat.transportFailure }
            rosters.remove(removed, from: group)
            return dm
        }
        let opener = await makeOpener(in: container, feed: feed, rosters: rosters, starter: starter)
        opener.conversationController.seatCreatedGroup(Conversation(
            id: group, members: [], lastMessage: nil, lastActivity: .now, type: .group, isPrivate: true
        ))
        let opened = await entry.run {
            await opener.open(
                recipient: peer, rosterProof: group, owner: owner, idempotencyKey: entry.idempotencyKey, attempt: entry.attempt
            )?.id
        }
        #expect(opened == nil)
        #expect(opener.visibleDMID(with: peer) == nil)
        try #require(calls == 1)
        feed.feed = [dm]
        await opener.conversationController.loadFeed(type: .tipDm)
        try #require(opener.visibleDMID(with: peer) == dm.id)
        if lostResponse { rosters.remove(removed, from: group) }

        let sender = MockSession()
        sender.resolveUserIDHandler = { _ in Self.recipient }
        sender.sendHandler = { _, _, _ in }
        let retry = try cashSheet(entry, container: container, opener: opener, sender: sender)
        #expect(await retry.sendAction() == .failed)
        #expect(sender.sendCalls.isEmpty)
        #expect(entry.attempt.cashOutcome == nil)
        #expect(calls == 1)

        // A genuinely pre-existing DM does not depend on this group's membership.
        let existing = try cashSheet(pendingEntry(peer), container: container, opener: opener, sender: sender)
        #expect(await existing.sendAction() == .success)
        #expect(sender.sendCalls.compactMap { $0.chat?.chatID } == [dm.id])
        #expect(calls == 1)
    }

    @Test("An unconfirmed first payment stays closed after another recipient is paid")
    func unconfirmedCashSurvivesSecondPayment() async throws {
        let container = try await Self.makeReadyToSendContainer()
        let owner = container.session.userID
        let first = pendingEntry(UUID())
        let second = pendingEntry(UUID())
        let feed = MockConversations()
        feed.feed = [first, second].map { tipDM(owner: owner, peer: $0.dm.recipient) }
        let opener = await makeOpener(in: container, feed: feed)
        let sender = MockSession()
        let secondOwner = PublicKey.generate()!
        sender.resolveUserIDHandler = { $0 == first.dm.recipient ? Self.recipient : secondOwner }
        sender.sendHandler = { _, _, _ in throw URLError(.timedOut) }
        let firstSheet = try cashSheet(first, container: container, opener: opener, sender: sender)
        #expect(await firstSheet.sendAction() == .unconfirmed)
        #expect(first.attempt.cashOutcome == .unconfirmed)
        #expect(container.session.dialogItem == nil)
        #expect(first.cashTarget(owner: owner, loadingPhotos: 0) == nil)
        #expect(second.cashTarget(owner: owner, loadingPhotos: 0) != nil)

        sender.sendHandler = { _, _, _ in }
        let secondSheet = try cashSheet(second, container: container, opener: opener, sender: sender)
        #expect(await secondSheet.sendAction() == .success)
        #expect(second.attempt.cashOutcome == .sent)
        #expect(second.cashTarget(owner: owner, loadingPhotos: 0) == nil)
        #expect(first.attempt.cashOutcome == .unconfirmed)
        #expect(first.cashTarget(owner: owner, loadingPhotos: 0) == nil)
        #expect(sender.sendCalls.map(\.destination) == [Self.recipient, secondOwner])
        #expect(sender.sendCalls.compactMap { $0.chat?.chatID } == feed.feed.map(\.id))
    }

    // MARK: - First text

    private func seatGroup(_ id: ConversationID, isPrivate: Bool, in opener: PendingDMOpener) {
        opener.conversationController.seatCreatedGroup(Conversation(
            id: id, members: [], lastMessage: nil, lastActivity: .now, type: .group, isPrivate: isPrivate
        ))
    }

    @Test(
        "A first text stops when the roster drops either person, or the wrong chat comes back, during its start",
        arguments: ["dropPeer", "dropOwner", "otherChat", "strangerMember"]
    )
    func firstTextRechecksAfterStart(change: String) async throws {
        let container = try await Self.makeReadyToSendContainer()
        let owner = container.session.userID
        let peer = UUID()
        let entry = pendingEntry(peer)
        let group = entry.dm.rosterProof
        let dm = tipDM(owner: owner, peer: peer)
        let rosters = GroupRosters.fixture { _ in dm.members }
        var calls = 0
        let starter = Starter { _, _, _ in
            calls += 1
            switch change {
            case "dropPeer":
                rosters.remove(peer, from: group)
                return dm
            case "dropOwner":
                rosters.remove(owner, from: group)
                return dm
            case "otherChat":
                return self.tipDM(owner: owner, peer: UUID())
            default:
                return Conversation(
                    id: dm.id,
                    members: [ConversationMember(userID: owner, displayName: "Me"), ConversationMember(userID: UUID(), displayName: "Eve")],
                    lastMessage: nil, lastActivity: .now, type: .tipDm, useE2Ee: true
                )
            }
        }
        let opener = await makeOpener(in: container, feed: MockConversations(), rosters: rosters, starter: starter)
        seatGroup(group, isPrivate: true, in: opener)

        #expect(await opener.startForText(entry, owner: owner) == nil)
        #expect(calls == 1)
        #expect(entry.state == .failed)
        #expect(opener.visibleDMID(with: peer) == nil)
    }

    @Test("A first text checks the proof group before its start: private needs both confirmed, a community needs the viewer in it")
    func firstTextChecksBeforeStart() async throws {
        let container = try await Self.makeReadyToSendContainer()
        let owner = container.session.userID
        let peer = UUID()
        let dm = tipDM(owner: owner, peer: peer)
        var calls = 0
        let starter = Starter { _, _, _ in
            calls += 1
            return dm
        }

        // The viewer left the proof group: nothing starts.
        let left = pendingEntry(peer)
        let opener = await makeOpener(in: container, feed: MockConversations(), rosters: .fixture { _ in [] }, starter: starter)
        #expect(await opener.startForText(left, owner: owner) == nil)
        #expect(left.state == .failed)
        #expect(calls == 0)

        // A private group whose roster doesn't hold the recipient: nothing starts.
        seatGroup(left.dm.rosterProof, isPrivate: true, in: opener)
        #expect(await opener.startForText(pendingEntry(peer), owner: owner) == nil)
        #expect(calls == 0)

        // Pay Another Way from a community keeps working without a roster.
        let community = PendingDMStart(dm: PendingDM(
            recipient: peer, recipientName: "Fred", rosterProof: .test(8), draft: "Hey", source: .paymentRequest
        ))
        seatGroup(community.dm.rosterProof, isPrivate: false, in: opener)
        #expect(await opener.startForText(community, owner: owner)?.id == dm.id)
        #expect(community.state == .idle)
        #expect(calls == 1)
    }

    @Test(
        "A free invite refreshes a cold blocklist before starting or posting to a DM",
        arguments: [true, false], [true, false]
    )
    func freeInviteRefreshesBlocklist(existing: Bool, blocked: Bool) async throws {
        let container = try await Self.makeReadyToSendContainer()
        let peer = UUID()
        let dm = tipDM(owner: container.session.userID, peer: peer)
        let fake = BlocklistControllerTests.FakeBlocklisting()
        if blocked {
            fake.page = [BlockedUserProfile(userID: peer, blockedAt: .now, displayName: "Fred", avatarBlurhash: nil)]
        }
        let feed = MockConversations()
        let group = ConversationID.test(7)
        var starts = 0
        let opener = await makeOpener(
            in: container, feed: feed, coldBlocklist: fake,
            rosters: .fixture { _ in dm.members }, starter: Starter { _, _, _ in
                starts += 1
                return dm
            }
        )
        seatGroup(group, isPrivate: true, in: opener)
        if existing { opener.conversationController.seatCreatedGroup(dm) }
        let services = SessionMentionInviteServices(container: container, opener: opener)
        let offers = MentionInviteOffers(services: services, ledger: MentionInviteLedger(), successHold: .zero)
        let offer = MentionInviteOffer(
            key: .init(group: .test(8), user: peer), typedName: "fred",
            route: existing ? .existing(dm.id) : .freeStart(rosterProof: group), canInvite: false, payment: nil
        )

        await offers.sendFree(offer)

        #expect(fake.calls == 1)
        #expect(starts == (existing || blocked ? 0 : 1))
        #expect(feed.sent.count == (blocked ? 0 : 1))
        #expect(offer.phase == (blocked ? .ready : .sent))
    }

    @Test(
        "A paid invite with a hidden DM still checks the blocklist and account before submitting",
        arguments: ["blocked", "logout", "refreshFails"]
    )
    func paidInviteWithHiddenDM(change: String) async throws {
        let container = try await Self.makeReadyToSendContainer()
        let peer = UUID()
        let fake = BlocklistControllerTests.FakeBlocklisting()
        if change == "blocked" {
            fake.page = [BlockedUserProfile(userID: peer, blockedAt: .now, displayName: "Fred", avatarBlurhash: nil)]
        } else if change == "refreshFails" {
            fake.error = URLError(.notConnectedToInternet)
        }
        let list = await blocklist(fake, in: container, refreshed: false)
        let controller = container.conversationController
        controller.followBlocklist(list, blocklistRebuilt: true)
        var dm = tipDM(owner: container.session.userID, peer: peer)
        dm.isHidden = true
        controller.seatCreatedGroup(dm)
        try #require(controller.conversation(withID: dm.id)?.isHidden == true)
        let sender = MockSession()
        sender.resolveUserIDHandler = { _ in
            if change == "logout" { container.session.prepareForLogout() }
            return Self.recipient
        }
        sender.sendHandler = { _, _, _ in }
        let sheet = openingTipSheet(to: peer, container: container, blocklist: list, sender: sender, origin: .chat)
        try #require(!sheet.opensTipDM)

        #expect(await sheet.submit(entered: 1, isMentionInvite: true) == .failed)
        #expect(fake.calls == 1)
        #expect(sender.sendCalls.isEmpty)
    }

    @Test(
        "A free invite rechecks the account, block and proof after sealing, including on retry",
        arguments: ["logout", "block", "dropPeer", "dropOwner"]
    )
    func mentionInviteRechecksAtDispatch(change: String) async throws {
        let container = try await Self.makeReadyToSendContainer()
        let owner = container.session.userID
        let peer = UUID()
        let group = ConversationID.test(7)
        let dm = tipDM(owner: owner, peer: peer)
        let feed = MockConversations()
        let rosters = GroupRosters.fixture { _ in dm.members }
        let opener = await makeOpener(in: container, feed: feed, rosters: rosters, starter: Starter { _, _, _ in dm })
        seatGroup(group, isPrivate: true, in: opener)
        let services = SessionMentionInviteServices(container: container, opener: opener)
        let offers = MentionInviteOffers(services: services, ledger: MentionInviteLedger(), presentation: .strip)
        let offer = MentionInviteOffer(
            key: .init(group: .test(8), user: peer), typedName: "fred",
            route: .freeStart(rosterProof: group), canInvite: false, payment: nil
        )

        feed.holdSend()
        defer { feed.releaseSend() }
        let send = Task { await offers.sendFree(offer) }
        try await waitUntil { !feed.sent.isEmpty }
        switch change {
        case "logout": container.session.prepareForLogout()
        case "block": try await opener.blocklist.block(userID: peer, displayName: "Fred", avatarBlurhash: nil)
        case "dropPeer": rosters.remove(peer, from: group)
        default: rosters.remove(owner, from: group)
        }
        feed.releaseSend()
        await send.value
        #expect(feed.stoppedSends == feed.sentClientIDs)
        #expect(opener.conversationController.messages(for: dm.id).isEmpty)
        #expect(offer.phase == .ready)

        // The seated DM must not turn the retry into a send without the original proof.
        await offers.sendFree(offer)
        #expect(feed.sent.count == 1)
        #expect(offer.phase == .ready)
    }

    @Test("A free invite cannot post into a DM with another recipient")
    func mentionInviteRejectsWrongRecipient() async throws {
        let container = try await Self.makeReadyToSendContainer()
        let dm = tipDM(owner: container.session.userID, peer: UUID())
        let feed = MockConversations()
        let opener = await makeOpener(in: container, feed: feed)
        opener.conversationController.seatCreatedGroup(dm)
        let services = SessionMentionInviteServices(container: container, opener: opener)
        #expect(await !services.post("link", to: .init(id: dm.id, startedWith: nil), recipient: UUID()))
        #expect(feed.sent.isEmpty)
    }

    @Test("A first text is checked again where it goes, after the DM is seated")
    func firstTextRechecksAtDispatch() async throws {
        let container = try await Self.makeReadyToSendContainer()
        let owner = container.session.userID
        let peer = UUID()
        let entry = pendingEntry(peer)
        let group = entry.dm.rosterProof
        let dm = tipDM(owner: owner, peer: peer)
        let rosters = GroupRosters.fixture { _ in dm.members }
        let opener = await makeOpener(in: container, feed: MockConversations(), rosters: rosters, starter: Starter { _, _, _ in dm })
        seatGroup(group, isPrivate: true, in: opener)

        let started = try #require(await opener.startForText(entry, owner: owner))
        opener.conversationController.seatCreatedGroup(started)
        #expect(opener.textMayGo(into: started.id, recipient: peer, rosterProof: group, owner: owner))
        #expect(!opener.textMayGo(into: started.id, recipient: peer, rosterProof: group, owner: UUID()))

        rosters.remove(peer, from: group)
        #expect(!opener.textMayGo(into: started.id, recipient: peer, rosterProof: group, owner: owner))
    }

    @Test("A first text's kept check holds neither the controller nor the opener, and refuses once they are gone")
    func failedFirstTextCheckDoesNotRetainController() async throws {
        let container = try await Self.makeReadyToSendContainer()
        let owner = container.session.userID
        let peer = UUID()
        let entry = pendingEntry(peer)
        let group = entry.dm.rosterProof
        let dm = tipDM(owner: owner, peer: peer)
        weak var weakController: ConversationController?
        weak var weakRosters: GroupRosters?
        var gate: SendMayGo?
        do {
            let rosters = GroupRosters.fixture { _ in dm.members }
            let opener = await makeOpener(in: container, feed: MockConversations(), rosters: rosters, starter: Starter { _, _, _ in dm })
            weakController = opener.conversationController
            weakRosters = rosters
            seatGroup(group, isPrivate: true, in: opener)
            let started = try #require(await opener.startForText(entry, owner: owner))
            opener.conversationController.seatCreatedGroup(started)
            let passing = opener.textSendGate(into: started.id, recipient: peer, rosterProof: group, owner: owner)
            #expect(passing())

            // The account changed: the first text fails and its row keeps the check for retries.
            let refusing = opener.textSendGate(into: started.id, recipient: peer, rosterProof: group, owner: UUID())
            #expect(!(await opener.conversationController.send("hi", to: started.id, mayGo: refusing)))
            gate = passing
        }
        for _ in 0..<500 where weakController != nil || weakRosters != nil {
            await Task.yield()
        }

        #expect(weakController == nil)
        #expect(weakRosters == nil)
        #expect(gate?() == false)
    }

    @MainActor private final class ReadCount { var value = 0 }

    @Test(
        "After a cold launch a restored first photo's check passes once its proof is read, and not when the roster read fails",
        arguments: [true, false]
    )
    func coldLaunchPhotoProofLoads(rosterReads: Bool) async throws {
        let container = try await Self.makeReadyToSendContainer()
        let owner = container.session.userID
        let peer = UUID()
        let group = ConversationID.test(7)
        let dm = tipDM(owner: owner, peer: peer)
        let reads = ReadCount()
        let rosters = GroupRosters.fixture { _ in
            reads.value += 1
            guard rosterReads else { throw ErrorGetChat.transportFailure }
            return dm.members
        }
        // A cold launch: neither the blocklist nor the group's roster has been read.
        let blocklist = BlocklistController(fetching: BlocklistControllerTests.FakeBlocklisting(), database: container.database)
        let feed = MockConversations()
        let controller = ConversationController(
            fetching: feed, membership: feed, viewerSettings: feed, messaging: feed, streaming: feed,
            contactNaming: MockDMContactNaming(), database: container.database,
            owner: container.session.ownerKeyPair, selfUserID: owner
        )
        let opener = PendingDMOpener(
            session: container.session, conversationController: controller, blocklist: blocklist,
            rosters: rosters, starter: SessionDMStarter(session: container.session, flipClient: container.flipClient)
        )
        seatGroup(group, isPrivate: true, in: opener)
        controller.seatCreatedGroup(dm)
        #expect(!opener.photoMayGo(into: dm.id, recipient: peer, startedWith: group, owner: owner))

        await opener.loadPhotoProof(recipient: peer, startedWith: group)

        #expect(blocklist.hasRefreshed)
        #expect(reads.value == 1)
        #expect(opener.photoMayGo(into: dm.id, recipient: peer, startedWith: group, owner: owner) == rosterReads)
        #expect(!opener.photoMayGo(into: dm.id, recipient: peer, startedWith: group, owner: UUID()))
    }

    @Test(
        "A DM started for cash or photos stops when what came back isn't the tip DM with exactly the two of them",
        arguments: ["group", "strangerMember"]
    )
    func openRejectsWrongStartedChat(change: String) async throws {
        let container = try await Self.makeReadyToSendContainer()
        let owner = container.session.userID
        let peer = UUID()
        let entry = pendingEntry(peer)
        let group = entry.dm.rosterProof
        let dm = tipDM(owner: owner, peer: peer)
        let rosters = GroupRosters.fixture { _ in dm.members }
        var returned = dm
        if change == "group" {
            returned = Conversation(id: dm.id, members: dm.members, lastMessage: nil, lastActivity: .now, type: .group, useE2Ee: true)
        } else {
            returned.members = [ConversationMember(userID: owner, displayName: "Me"), ConversationMember(userID: UUID(), displayName: "Eve")]
        }
        var calls = 0
        let opener = await makeOpener(in: container, feed: MockConversations(), rosters: rosters, starter: Starter { _, _, _ in
            calls += 1
            return returned
        })
        seatGroup(group, isPrivate: true, in: opener)

        let opened = await opener.open(
            recipient: peer, rosterProof: group, owner: owner, idempotencyKey: entry.idempotencyKey, attempt: entry.attempt
        )
        #expect(opened == nil)
        #expect(calls == 1)
        #expect(opener.conversationController.conversation(withID: dm.id) == nil)
    }

    @Test("A first photo is checked again where it posts: account, roster proof and the DM's two members")
    func firstPhotoRechecksAtPost() async throws {
        let container = try await Self.makeReadyToSendContainer()
        let owner = container.session.userID
        let peer = UUID()
        let entry = pendingEntry(peer)
        let group = entry.dm.rosterProof
        let dm = tipDM(owner: owner, peer: peer)
        let rosters = GroupRosters.fixture { _ in dm.members }
        let opener = await makeOpener(in: container, feed: MockConversations(), rosters: rosters, starter: Starter { _, _, _ in dm })
        seatGroup(group, isPrivate: true, in: opener)

        let opened = try #require(await opener.open(
            recipient: peer, rosterProof: group, owner: owner, idempotencyKey: entry.idempotencyKey, attempt: entry.attempt
        ))
        #expect(opener.photoMayGo(into: opened.id, recipient: peer, startedWith: group, owner: owner))
        #expect(!opener.photoMayGo(into: opened.id, recipient: peer, startedWith: group, owner: UUID()))
        #expect(!opener.photoMayGo(into: .test(9), recipient: peer, startedWith: group, owner: owner))

        // The peer left the group that proved this start; a DM that was already there keeps its standing.
        rosters.remove(peer, from: group)
        #expect(!opener.photoMayGo(into: opened.id, recipient: peer, startedWith: group, owner: owner))
        #expect(opener.photoMayGo(into: opened.id, recipient: peer, startedWith: nil, owner: owner))

        // A record that gained a member no longer holds the DM.
        var widened = dm
        widened.members.append(ConversationMember(userID: UUID(), displayName: "Eve"))
        opener.conversationController.seatCreatedGroup(widened)
        #expect(!opener.photoMayGo(into: opened.id, recipient: peer, startedWith: nil, owner: owner))
    }

    @Test(
        "A live first photo whose DM stops passing during the policy read or a store backoff stores nothing, keeps its JPEG through a retry while still stopped, and goes once the DM passes",
        arguments: ["policy", "backoff"]
    )
    func livePhotoRechecksBeforeEachStore(revokedDuring: String) async throws {
        let container = try await Self.makeReadyToSendContainer()
        let owner = container.session.userID
        let peer = UUID()
        let entry = pendingEntry(peer)
        let group = entry.dm.rosterProof
        let dm = tipDM(owner: owner, peer: peer)
        let feed = MockConversations()
        let opener = await makeOpener(in: container, feed: feed, rosters: .fixture { _ in dm.members }, starter: Starter { _, _, _ in dm })
        seatGroup(group, isPrivate: true, in: opener)
        let opened = try #require(await opener.open(
            recipient: peer, rosterProof: group, owner: owner, idempotencyKey: entry.idempotencyKey, attempt: entry.attempt
        ))
        let controller = opener.conversationController
        feed.photoSealResult = ChatSeal(
            cipher: DefaultChatCipher.shared, groupKey: Data(repeating: 9, count: 32), conversationID: opened.id, selfUserID: owner
        )
        // The check where the photo posts, wired the way the session wires it.
        controller.sealedDMSendMayGo = { sealed, chatID in
            guard let recipient = sealed.recipient else { return false }
            return opener.photoMayGo(into: chatID, recipient: recipient, startedWith: sealed.startedWith, owner: owner)
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("live-first-photo-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PendingMediaStore(directory: directory, owner: try PublicKey(Data(repeating: 7, count: 32)))
        controller.pendingMedia = store

        // A member added to the DM's record stops its checks; seating the DM again clears them.
        var widened = dm
        widened.members.append(ConversationMember(userID: UUID(), displayName: "Eve"))
        let blob = MockChatMediaBlobStore(policy: UploadPolicy(version: "v1", ttl: nil, constraints: [
            .init(pattern: "image/*", maxSizeBytes: 5_000_000, image: .init(maxWidth: 2048, maxHeight: 2048, maxPixels: 0)),
        ], encrypted: .init(maxSizeBytes: 2_000_000, image: .init(maxWidth: 1000, maxHeight: 1000, maxPixels: 0))))
        switch revokedDuring {
        case "policy":
            blob.onPolicy = { controller.seatCreatedGroup(widened) }
        default:
            blob.storeResults = [.failure(ErrorBlob.network(URLError(.networkConnectionLost)))]
            blob.onStore = { controller.seatCreatedGroup(widened) }
        }
        var uploader = opener.photoUploader(blob: blob, for: opened, recipient: peer, owner: owner)
        uploader.backoff = [.zero]
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 6), format: format).image { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 8, height: 6))
        }
        let chip = ComposerChip(image: image)
        chip.startUpload(using: uploader)
        let pendingRows = { controller.messages(for: opened.id).filter { $0.clientMessageID != nil && $0.id == .unassigned } }

        #expect(!(await controller.sendMedia(
            [chip], caption: nil, to: opened.id, sealedFor: .init(recipient: peer, startedWith: opened.startedWith)
        )))

        // The seal was read while the checks passed; the store attempt after the wait is refused.
        let storesBefore = revokedDuring == "policy" ? 0 : 1
        #expect(blob.storeAttempts == storesBefore)
        #expect(blob.encryptedStores.isEmpty)
        #expect(feed.sentMedia.isEmpty)
        #expect(pendingRows().map(\.status) == [.failed])
        let held = try #require(store.entries.first)
        let jpeg = try #require(store.imageData(for: held))

        // A retry while the DM still fails its checks uploads nothing and keeps the photo.
        blob.onPolicy = nil
        blob.onStore = nil
        await controller.retry(clientMessageID: held.clientMessageID, in: opened.id)
        #expect(blob.storeAttempts == storesBefore)
        #expect(feed.sentMedia.isEmpty)
        #expect(pendingRows().map(\.status) == [.failed])
        #expect(store.entries.map(\.clientMessageID) == [held.clientMessageID])
        #expect(store.imageData(for: held) == jpeg)

        // Once the DM passes again, the retry stores the kept bytes and posts.
        controller.seatCreatedGroup(dm)
        await controller.retry(clientMessageID: held.clientMessageID, in: opened.id)
        #expect(blob.encryptedStores.count == 1)
        #expect(feed.sentMedia.map(\.clientMessageID) == [held.clientMessageID])
        #expect(store.entries.isEmpty)
        #expect(pendingRows().isEmpty)
    }

    @Test("A cancelled sheet and a pre-submission failure leave the pending entry editable")
    func cashStoppedBeforeTransfer() async throws {
        let container = try await Self.makeReadyToSendContainer()
        let owner = container.session.userID
        let entry = pendingEntry(UUID())
        let feed = MockConversations()
        let opener = await makeOpener(in: container, feed: feed)
        let sender = MockSession()
        sender.resolveUserIDHandler = { _ in Self.recipient }
        sender.sendHandler = { _, _, _ in throw Session.Error.verifiedStateStale }
        _ = try cashSheet(entry, container: container, opener: opener, sender: sender)
        feed.feed = [tipDM(owner: container.session.userID, peer: entry.dm.recipient)]
        await opener.conversationController.loadFeed(type: .tipDm)
        #expect(entry.attempt.cashOutcome == nil)
        #expect(entry.cashTarget(owner: owner, loadingPhotos: 0) != nil)
        let sheet = try cashSheet(entry, container: container, opener: opener, sender: sender)
        #expect(await sheet.sendAction() == .failed)
        #expect(sender.sendCalls.count == 1)
        #expect(container.session.dialogItem != nil)
        #expect(entry.attempt.cashOutcome == nil)
        #expect(entry.cashTarget(owner: owner, loadingPhotos: 0) != nil)
    }

    // MARK: - Opening payment outcomes and last checks

    /// A blocklist backed by `fake`, refreshed from it when `refreshed`.
    private func blocklist(_ fake: BlocklistControllerTests.FakeBlocklisting, in container: SessionContainer, refreshed: Bool) async -> BlocklistController {
        let blocklist = BlocklistController(fetching: fake, database: container.database)
        if refreshed { await blocklist.refresh() }
        return blocklist
    }

    /// A tip payment to `recipient` with a controlled blocklist and sender.
    private func openingTipSheet(
        to recipient: UserID, container: SessionContainer, blocklist: BlocklistController, sender: MockSession,
        origin: TipOrigin = .tipcard
    ) -> SendAmountViewModel {
        let opener = PendingDMOpener(
            session: container.session, conversationController: container.conversationController,
            blocklist: blocklist, rosters: container.groupRosters,
            starter: SessionDMStarter(session: container.session, flipClient: container.flipClient)
        )
        let model = SendAmountViewModel(
            sessionContainer: container,
            target: .tip(TipRecipient(userID: recipient, displayName: "Fred", origin: origin)),
            mint: .usdf, sender: sender, resolver: sender, pendingDMOpener: opener
        )
        model.enteredAmount = "1"
        return model
    }

    nonisolated static let serverRefusals: [ErrorSubmitIntent] = [
        .denied([], messages: ["denied"]), .invalidIntent(["invalid"]), .signatureError, .staleState(["stale"], kinds: []),
    ]

    @Test(
        "A first payment the server refuses frees its recipient and fails, and a retry submits again",
        arguments: serverRefusals, [false, true]
    )
    func refusedOpeningPaymentRetries(refusal: ErrorSubmitIntent, pending: Bool) async throws {
        let container = try await Self.makeReadyToSendContainer()
        let owner = container.session.userID
        let peer = UUID()
        let sender = MockSession()
        sender.resolveUserIDHandler = { _ in Self.recipient }
        sender.sendHandler = { _, _, _ in throw refusal }

        let attempt: PendingDMAttempt
        let first: SendAmountViewModel
        let retry: () throws -> SendAmountViewModel
        if pending {
            let entry = pendingEntry(peer)
            let feed = MockConversations()
            feed.feed = [tipDM(owner: owner, peer: peer)]
            let opener = await makeOpener(in: container, feed: feed)
            attempt = entry.attempt
            first = try cashSheet(entry, container: container, opener: opener, sender: sender)
            retry = { try self.cashSheet(entry, container: container, opener: opener, sender: sender) }
            #expect(entry.cashTarget(owner: owner, loadingPhotos: 0) != nil)
        } else {
            let blocklist = await blocklist(.init(), in: container, refreshed: true)
            attempt = container.conversationController.firstSendAttempts.attempt(for: peer)
            first = openingTipSheet(to: peer, container: container, blocklist: blocklist, sender: sender)
            retry = { first }
        }

        #expect(await first.sendAction() == .failed)
        #expect(sender.sendCalls.count == 1)
        #expect(container.session.dialogItem != nil)
        #expect(attempt.cashOutcome == nil)
        #expect(!attempt.isCashInFlight)

        sender.sendHandler = { _, _, _ in }
        container.session.dialogItem = nil
        #expect(try await retry().sendAction() == .success)
        #expect(sender.sendCalls.count == 2)
        #expect(attempt.cashOutcome == .sent)
    }

    @Test("A Pay Another Way sheet built for another account neither starts the DM nor pays")
    func pendingOpeningPaymentForAnotherAccountStops() async throws {
        let container = try await Self.makeReadyToSendContainer()
        let peer = UUID()
        let sender = MockSession()
        sender.sendHandler = { _, _, _ in }
        let entry = pendingEntry(peer)
        // No DM in the feed, so any open would start one; the default starter fails the test if it runs.
        let opener = await makeOpener(in: container, feed: MockConversations())
        let target = try #require(entry.cashTarget(owner: UUID(), loadingPhotos: 0))
        let sheet = SendAmountViewModel(
            sessionContainer: container, target: target,
            mint: .usdf, sender: sender, resolver: sender, pendingDMOpener: opener
        )
        sheet.enteredAmount = "1"

        #expect(await sheet.sendAction() == .failed)
        #expect(sender.sendCalls.isEmpty)
        #expect(!entry.attempt.startRequested)
        #expect(!entry.attempt.isCashInFlight)
    }

    @Test("A first payment that fails without a server answer holds its recipient and offers no retry")
    func ambiguousOpeningPaymentHolds() async throws {
        let container = try await Self.makeReadyToSendContainer()
        let peer = UUID()
        let sender = MockSession()
        sender.resolveUserIDHandler = { _ in Self.recipient }
        sender.sendHandler = { _, _, _ in throw ErrorSubmitIntent.unknown }
        let blocklist = await blocklist(.init(), in: container, refreshed: true)
        let attempt = container.conversationController.firstSendAttempts.attempt(for: peer)
        let sheet = openingTipSheet(to: peer, container: container, blocklist: blocklist, sender: sender)

        #expect(await sheet.sendAction() == .unconfirmed)
        #expect(container.session.dialogItem == nil)
        #expect(attempt.cashOutcome == .unconfirmed)

        sender.sendHandler = { _, _, _ in }
        #expect(await sheet.sendAction() == .unconfirmed)
        #expect(sender.sendCalls.count == 1)
    }

    /// The server's answer when an earlier submit of the same intent was accepted, parsed the way
    /// the submit stream parses it.
    private static func intentAlreadyExists() -> ErrorSubmitIntent {
        var details = Ocp_Transaction_V1_ErrorDetails()
        details.reasonString = .with { $0.reason = "intent already exists" }
        var error = Ocp_Transaction_V1_SubmitIntentResponse.Error()
        error.code = .staleState
        error.errorDetails = [details]
        return ErrorSubmitIntent(error: error)
    }

    @Test(
        "A first payment the server reports as an existing intent holds its recipient and offers no retry",
        arguments: [false, true]
    )
    func existingIntentOpeningPaymentHolds(pending: Bool) async throws {
        let container = try await Self.makeReadyToSendContainer()
        let owner = container.session.userID
        let peer = UUID()
        let sender = MockSession()
        sender.resolveUserIDHandler = { _ in Self.recipient }
        let existing = Self.intentAlreadyExists()
        sender.sendHandler = { _, _, _ in throw existing }

        let attempt: PendingDMAttempt
        let sheet: SendAmountViewModel
        var entry: PendingDMStart?
        if pending {
            let start = pendingEntry(peer)
            let feed = MockConversations()
            feed.feed = [tipDM(owner: owner, peer: peer)]
            let opener = await makeOpener(in: container, feed: feed)
            attempt = start.attempt
            sheet = try cashSheet(start, container: container, opener: opener, sender: sender)
            entry = start
        } else {
            let blocklist = await blocklist(.init(), in: container, refreshed: true)
            attempt = container.conversationController.firstSendAttempts.attempt(for: peer)
            sheet = openingTipSheet(to: peer, container: container, blocklist: blocklist, sender: sender)
        }

        #expect(await sheet.sendAction() == .unconfirmed)
        #expect(sender.sendCalls.count == 1)
        #expect(container.session.dialogItem == nil)
        #expect(attempt.cashOutcome == .unconfirmed)
        // The pending DM offers no new payment sheet for the held recipient.
        if let entry {
            #expect(entry.cashTarget(owner: owner, loadingPhotos: 0) == nil)
        }

        sender.sendHandler = { _, _, _ in }
        #expect(await sheet.sendAction() == .unconfirmed)
        #expect(sender.sendCalls.count == 1)
        #expect(attempt.cashOutcome == .unconfirmed)
    }

    @Test(
        "A first payment rechecks the account and block state after the recipient lookup",
        arguments: ["clear", "blockedDuringLookup", "loggedOutDuringLookup", "unrefreshedBlocked", "refreshFails"]
    )
    func openingPaymentRechecksAfterLookup(change: String) async throws {
        let container = try await Self.makeReadyToSendContainer()
        let peer = UUID()
        let fake = BlocklistControllerTests.FakeBlocklisting()
        switch change {
        case "unrefreshedBlocked":
            fake.page = [BlockedUserProfile(userID: peer, blockedAt: .now, displayName: "Fred", avatarBlurhash: nil)]
        case "refreshFails":
            fake.error = URLError(.notConnectedToInternet)
        default:
            break
        }
        let refreshed = change == "blockedDuringLookup" || change == "loggedOutDuringLookup"
        let blocklist = await blocklist(fake, in: container, refreshed: refreshed)
        let sender = MockSession()
        sender.resolveUserIDHandler = { _ in
            switch change {
            case "blockedDuringLookup":
                try await blocklist.block(userID: peer, displayName: "Fred", avatarBlurhash: nil)
            case "loggedOutDuringLookup":
                container.session.prepareForLogout()
            default:
                break
            }
            return Self.recipient
        }
        sender.sendHandler = { _, _, _ in }
        let attempt = container.conversationController.firstSendAttempts.attempt(for: peer)
        let sheet = openingTipSheet(to: peer, container: container, blocklist: blocklist, sender: sender)

        let outcome = await sheet.sendAction()

        if change == "clear" {
            #expect(outcome == .success)
            #expect(fake.calls == 1)
            #expect(sender.sendCalls.count == 1)
        } else {
            #expect(outcome == .failed)
            #expect(sender.sendCalls.isEmpty)
            #expect(attempt.cashOutcome == nil)
            #expect(!attempt.isCashInFlight)
        }
    }

    @Test(
        "A DM that lands while a first-payment sheet is open still leaves the account and block checks on",
        arguments: ["clear", "blockedDuringLookup", "loggedOutDuringLookup"]
    )
    func dmArrivingAfterSheetOpensKeepsChecks(change: String) async throws {
        let container = try await Self.makeReadyToSendContainer()
        let owner = container.session.userID
        let peer = UUID()
        let blocklist = await blocklist(.init(), in: container, refreshed: true)
        let sender = MockSession()
        sender.resolveUserIDHandler = { _ in
            switch change {
            case "blockedDuringLookup":
                try await blocklist.block(userID: peer, displayName: "Fred", avatarBlurhash: nil)
            case "loggedOutDuringLookup":
                container.session.prepareForLogout()
            default:
                break
            }
            return Self.recipient
        }
        sender.sendHandler = { _, _, _ in }
        let sheet = openingTipSheet(to: peer, container: container, blocklist: blocklist, sender: sender)
        try #require(sheet.opensTipDM)
        container.conversationController.seatCreatedGroup(tipDM(owner: owner, peer: peer))
        try #require(!sheet.opensTipDM)

        let outcome = await sheet.sendAction()

        if change == "clear" {
            #expect(outcome == .success)
            #expect(sender.sendCalls.count == 1)
        } else {
            #expect(outcome == .failed)
            #expect(sender.sendCalls.isEmpty)
        }
    }

    @Test("A payment into a DM that was there when the sheet opened sends without reading the blocklist")
    func existingDMPaymentSkipsBlockRead() async throws {
        let container = try await Self.makeReadyToSendContainer()
        let peer = UUID()
        let fake = BlocklistControllerTests.FakeBlocklisting()
        fake.error = URLError(.notConnectedToInternet)
        let blocklist = await blocklist(fake, in: container, refreshed: false)
        container.conversationController.seatCreatedGroup(tipDM(owner: container.session.userID, peer: peer))
        let sender = MockSession()
        sender.resolveUserIDHandler = { _ in Self.recipient }
        sender.sendHandler = { _, _, _ in }
        let sheet = openingTipSheet(to: peer, container: container, blocklist: blocklist, sender: sender)
        try #require(!sheet.opensTipDM)

        #expect(await sheet.sendAction() == .success)
        #expect(fake.calls == 0)
        #expect(sender.sendCalls.count == 1)
    }

    @MainActor private final class RosterReadHook { var run: (() -> Void)? }

    @Test(
        "A token or currency change while a pending DM's roster is read starts no DM, and a later swipe still opens it",
        arguments: ["token", "currency"]
    )
    func pendingDMStopsOnChangeDuringRosterRead(change: String) async throws {
        let container = try await Self.makeReadyToSendContainer()
        defer { container.ratesController.balanceCurrency = .usd }
        let owner = container.session.userID
        let peer = UUID()
        let entry = pendingEntry(peer)
        let group = entry.dm.rosterProof
        let dm = tipDM(owner: owner, peer: peer)
        let hook = RosterReadHook()
        let rosters = GroupRosters.fixture { _ in
            hook.run?()
            hook.run = nil
            return dm.members
        }
        var starts = 0
        let starter = Starter { _, _, _ in
            starts += 1
            return dm
        }
        let opener = await makeOpener(in: container, feed: MockConversations(), rosters: rosters, starter: starter)
        seatGroup(group, isPrivate: true, in: opener)
        let sender = MockSession()
        sender.resolveUserIDHandler = { _ in Self.recipient }
        sender.sendHandler = { _, _, _ in }
        let sheet = try cashSheet(entry, container: container, opener: opener, sender: sender)
        let swiped = try #require(sheet.selectedBalance)
        hook.run = {
            switch change {
            case "token":
                sheet.selectCurrencyAction(exchangedBalance: ExchangedBalance.makeTest(
                    mint: .jeffy, quarks: 1_000_000_000_000, supplyQuarks: 10_000 * 10_000_000_000
                ))
            default:
                container.ratesController.balanceCurrency = .cad
            }
        }

        #expect(await sheet.sendAction() == .failed)
        #expect(starts == 0)
        #expect(!entry.attempt.startRequested)
        #expect(entry.attempt.cashOutcome == nil)
        #expect(!entry.attempt.isCashInFlight)
        #expect(sender.sendCalls.isEmpty)

        // Back on what the user swiped, the next swipe opens the DM and pays into it.
        sheet.selectCurrencyAction(exchangedBalance: swiped)
        container.ratesController.balanceCurrency = .usd
        sheet.enteredAmount = "1"
        #expect(await sheet.sendAction() == .success)
        #expect(starts == 1)
        #expect(sender.sendCalls.compactMap { $0.chat?.chatID } == [dm.id])
    }

    @Test("A token change while a first payment waits stops the payment and frees its recipient")
    func openingPaymentStopsOnTokenChange() async throws {
        let container = try await Self.makeReadyToSendContainer()
        let peer = UUID()
        let blocklist = await blocklist(.init(), in: container, refreshed: true)
        let sender = MockSession()
        sender.sendHandler = { _, _, _ in }
        let attempt = container.conversationController.firstSendAttempts.attempt(for: peer)
        let sheet = openingTipSheet(to: peer, container: container, blocklist: blocklist, sender: sender)
        sender.resolveUserIDHandler = { _ in
            sheet.selectCurrencyAction(exchangedBalance: ExchangedBalance.makeTest(
                mint: .jeffy, quarks: 1_000_000_000_000, supplyQuarks: 10_000 * 10_000_000_000
            ))
            return Self.recipient
        }

        #expect(await sheet.sendAction() == .failed)
        #expect(sender.sendCalls.isEmpty)
        #expect(attempt.cashOutcome == nil)
        #expect(!attempt.isCashInFlight)
    }

    @Test("A currency change while a first payment waits stops the payment and frees its recipient")
    func openingPaymentStopsOnCurrencyChange() async throws {
        let container = try await Self.makeReadyToSendContainer()
        defer { container.ratesController.balanceCurrency = .usd }
        let peer = UUID()
        let blocklist = await blocklist(.init(), in: container, refreshed: true)
        let sender = MockSession()
        sender.sendHandler = { _, _, _ in }
        let attempt = container.conversationController.firstSendAttempts.attempt(for: peer)
        let sheet = openingTipSheet(to: peer, container: container, blocklist: blocklist, sender: sender)
        sender.resolveUserIDHandler = { _ in
            container.ratesController.balanceCurrency = .cad
            return Self.recipient
        }

        #expect(await sheet.sendAction() == .failed)
        #expect(sender.sendCalls.isEmpty)
        #expect(attempt.cashOutcome == nil)
        #expect(!attempt.isCashInFlight)
    }

    @Test("A partial photo selection blocks both Send and Send Cash until the last load settles")
    func outstandingPhotoLoads() {
        let owner = UUID()
        let entry = pendingEntry(UUID())
        for remaining in [2, 1] {
            #expect(!entry.canSend(hasContent: true, loadingPhotos: remaining))
            #expect(entry.cashTarget(owner: owner, loadingPhotos: remaining) == nil)
        }
        #expect(entry.canSend(hasContent: true, loadingPhotos: 0))
        #expect(!entry.canSend(hasContent: false, loadingPhotos: 0))
        #expect(entry.cashTarget(owner: owner, loadingPhotos: 0) != nil)
    }

    @Test("A pending photo needs exactly the DM participants, encryption enabled and a nonempty seal")
    func photoPreflightFailsClosed() async throws {
        let container = try SessionContainer.makeTest(holdings: [])
        let owner = container.session.userID
        let peer = UUID()
        let feed = MockConversations()
        let opener = await makeOpener(in: container, feed: feed)
        let dm = tipDM(owner: owner, peer: peer)
        let opened = PendingDMOpener.Opened(id: dm.id, startedWith: nil)

        @MainActor func check(_ ids: [UserID?], encrypt: Bool = true, expected: PendingDMOpener.PhotoSealUnavailable) async throws {
            var record = dm
            record.members = ids.map { ConversationMember(userID: $0, displayName: "Member") }
            record.useE2Ee = encrypt
            feed.feed = [record]
            await opener.conversationController.loadFeed(type: .tipDm)
            do {
                _ = try await opener.requiredPhotoSeal(for: opened, recipient: peer, owner: owner)
                Issue.record("The photo should have been refused")
            } catch let error as PendingDMOpener.PhotoSealUnavailable {
                #expect(error == expected)
            }
        }

        try await check([], expected: .membersOrPolicyUnconfirmed)
        try await check([owner, nil], expected: .membersOrPolicyUnconfirmed)
        try await check([owner, UUID()], expected: .membersOrPolicyUnconfirmed)
        try await check([owner, peer], encrypt: false, expected: .membersOrPolicyUnconfirmed)
        try await check([owner, peer], expected: .plaintext)
    }

    /// Waits, a bounded number of turns, until `condition` holds.
    private func eventually(_ condition: @MainActor () -> Bool) async {
        for _ in 0..<500 where !condition() {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    @Test("A second swipe, a stale sheet or a reopened entry can't pay while the first payment runs")
    func cashRefusedWhileFirstPaymentRuns() async throws {
        let container = try await Self.makeReadyToSendContainer()
        let owner = container.session.userID
        let peer = UUID()
        let attempts = FirstSendAttempts()
        let dm = PendingDM(recipient: peer, recipientName: "Fred", rosterProof: .test(7), draft: "", source: .memberTray)
        let entry = PendingDMStart(dm: dm, attempt: attempts.attempt(for: peer))
        let feed = MockConversations()
        feed.feed = [tipDM(owner: owner, peer: peer)]
        let opener = await makeOpener(in: container, feed: feed)
        let sender = MockSession()
        sender.resolveUserIDHandler = { _ in Self.recipient }
        let gate = AsyncStream<Void>.makeStream()
        sender.sendHandler = { _, _, _ in
            for await _ in gate.stream { return }
        }
        let first = try cashSheet(entry, container: container, opener: opener, sender: sender)
        // Opened before the first swipe and left behind the dismissal, like a sheet closed mid-send.
        let stale = try cashSheet(entry, container: container, opener: opener, sender: sender)

        let running = Task { await first.sendAction() }
        await eventually { sender.sendCalls.count == 1 }
        try #require(sender.sendCalls.count == 1)
        #expect(entry.attempt.isCashInFlight)

        // The member tray opens the same recipient again: a fresh entry reads the session's attempt.
        let reopened = PendingDMStart(dm: dm, attempt: attempts.attempt(for: peer))
        #expect(reopened.cashTarget(owner: owner, loadingPhotos: 0) == nil)
        #expect(entry.cashTarget(owner: owner, loadingPhotos: 0) == nil)
        #expect(await stale.sendAction() == .unconfirmed)
        #expect(await first.sendAction() == .unconfirmed)
        #expect(sender.sendCalls.count == 1)
        #expect(container.session.dialogItem == nil)

        gate.continuation.yield(())
        #expect(await running.value == .success)
        #expect(reopened.attempt.cashOutcome == .sent)
        #expect(reopened.cashTarget(owner: owner, loadingPhotos: 0) == nil)
        #expect(await stale.sendAction() == .unconfirmed)
        #expect(sender.sendCalls.count == 1)
    }

    @Test("Leaving a profile after paying its fee and coming back can't pay the fee again before the DM arrives")
    func profileFeeRefusedAfterReentry() async throws {
        let container = try await Self.makeFloorContainer()
        let first = UUID()
        let other = UUID()
        for recipient in [first, other] {
            container.session.cacheUserProfile(Self.makeRecipientProfile(fee: .usd(5)), for: recipient)
        }
        let mock = MockSession()
        mock.resolveUserIDHandler = { _ in Self.recipient }
        mock.sendHandler = { _, _, _ in }
        @MainActor func profileSheet(for recipient: UserID) -> SendAmountViewModel {
            // Each visit to a profile builds its sheet afresh.
            let model = Self.makeTipViewModel(container: container, recipientID: recipient, origin: .chat, mock: mock)
            model.enteredAmount = "5"
            return model
        }

        let a = profileSheet(for: first)
        #expect(a.opensTipDM)
        #expect(await a.sendAction() == .success)
        #expect(await profileSheet(for: other).sendAction() == .success)

        // Back on the first profile with its DM still on the way.
        let attempt = container.conversationController.firstSendAttempts.attempt(for: first)
        #expect(attempt.cashOutcome == .sent)
        #expect(ProfilePinnedAction.resolve(
            isSelf: false, isBlocked: false, dmID: nil, fee: .usd(5), paymentHoldsChat: attempt.holdsCash
        ) == .none)
        let again = profileSheet(for: first)
        #expect(again.opensTipDM)
        #expect(await again.sendAction() == .unconfirmed)
        #expect(mock.sendCalls.count == 2)
        #expect(container.session.dialogItem == nil)

        // Once the DM arrives, a payment into it is an ordinary send.
        try await Self.seedTipDM(in: container, with: first)
        let later = profileSheet(for: first)
        #expect(!later.opensTipDM)
        #expect(await later.sendAction() == .success)
        #expect(mock.sendCalls.count == 3)
    }

    @Test("A profile payment that stops before its transfer leaves Start Chatting available")
    func profileFeeFailureKeepsRetry() async throws {
        let container = try await Self.makeFloorContainer()
        let recipient = UUID()
        container.session.cacheUserProfile(Self.makeRecipientProfile(fee: .usd(5)), for: recipient)
        let mock = MockSession()
        mock.resolveUserIDHandler = { _ in Self.recipient }
        mock.sendHandler = { _, _, _ in throw Session.Error.verifiedStateStale }
        let model = Self.makeTipViewModel(container: container, recipientID: recipient, origin: .chat, mock: mock)
        model.enteredAmount = "5"
        #expect(await model.sendAction() == .failed)
        let attempt = container.conversationController.firstSendAttempts.attempt(for: recipient)
        #expect(!attempt.holdsCash)

        mock.sendHandler = { _, _, _ in }
        #expect(await model.sendAction() == .success)
        #expect(mock.sendCalls.count == 2)
    }

    @Test("A profile payment that fails after submitting gets no retry until its DM arrives")
    func profileFeeAmbiguousFailureHoldsRetry() async throws {
        struct TransportLost: Swift.Error {}
        let container = try await Self.makeFloorContainer()
        let recipient = UUID()
        container.session.cacheUserProfile(Self.makeRecipientProfile(fee: .usd(5)), for: recipient)
        let mock = MockSession()
        mock.resolveUserIDHandler = { _ in Self.recipient }
        mock.sendHandler = { _, _, _ in throw TransportLost() }
        let model = Self.makeTipViewModel(container: container, recipientID: recipient, origin: .chat, mock: mock)
        model.enteredAmount = "5"
        #expect(model.opensTipDM)
        #expect(await model.sendAction() == .unconfirmed)
        #expect(container.session.dialogItem == nil)
        let attempt = container.conversationController.firstSendAttempts.attempt(for: recipient)
        #expect(attempt.cashOutcome == .unconfirmed)
        #expect(attempt.holdsCash)

        // Neither the same sheet nor a fresh one pays again under a new intent.
        mock.sendHandler = { _, _, _ in }
        #expect(await model.sendAction() == .unconfirmed)
        let fresh = Self.makeTipViewModel(container: container, recipientID: recipient, origin: .chat, mock: mock)
        fresh.enteredAmount = "5"
        #expect(await fresh.sendAction() == .unconfirmed)
        #expect(mock.sendCalls.count == 1)
    }

    // MARK: - Group targets

    private static let groupID = ConversationID(data: Data(repeating: 0x0A, count: 32))

    private static func makeGroupViewModel(
        container: SessionContainer,
        mock: MockSession,
        poster: MockChatPoster
    ) -> SendAmountViewModel {
        SendAmountViewModel(
            sessionContainer: container,
            target: .group(groupID),
            mint: .usdf,
            sender: mock,
            resolver: mock,
            cashLinkSender: mock,
            poster: poster
        )
    }

    @Test("A group send funds a cash link, then posts exactly its URL into the group")
    func groupSend_fundsThenPostsURL() async throws {
        let container = try await Self.makeReadyToSendContainer()
        let mock = MockSession()
        let poster = MockChatPoster()
        let giftCard = GiftCardCluster(mint: .usdf, timeAuthority: .usdcAuthority)
        mock.sendCashLinkHandler = { _, _ in
            #expect(poster.posts.isEmpty, "The link is posted only once it's funded")
            return giftCard
        }
        let viewModel = Self.makeGroupViewModel(container: container, mock: mock, poster: poster)
        viewModel.enteredAmount = "5"

        let outcome = await viewModel.sendAction()

        #expect(outcome == .success)
        #expect(mock.fundedCashLinks.count == 1)
        #expect(mock.fundedCashLinks.first?.nativeAmount.value == 5)
        #expect(poster.posts == [.init(
            text: URL.cashLink(with: giftCard.mnemonic).absoluteString,
            conversationID: Self.groupID
        )])
        #expect(mock.sendCalls.isEmpty)
        #expect(mock.cancelledCashLinkVaults.isEmpty)
        #expect(container.session.dialogItem == nil)
    }

    @Test("A group send whose post fails voids the funded link and surfaces a dialog")
    func groupSend_postFails_voidsLink() async throws {
        let container = try await Self.makeReadyToSendContainer()
        let mock = MockSession()
        let poster = MockChatPoster()
        poster.accepts = false
        let giftCard = GiftCardCluster(mint: .usdf, timeAuthority: .usdcAuthority)
        mock.sendCashLinkHandler = { _, _ in giftCard }
        mock.cancelCashLinkHandler = { _ in }
        let viewModel = Self.makeGroupViewModel(container: container, mock: mock, poster: poster)
        viewModel.enteredAmount = "5"

        let outcome = await viewModel.sendAction()

        #expect(outcome == .failed)
        #expect(poster.posts.count == 1)
        #expect(mock.cancelledCashLinkVaults == [giftCard.cluster.vaultPublicKey])
        #expect(container.session.dialogItem?.title == "Couldn't Send")
    }

    @Test("A group send whose funding fails posts nothing")
    func groupSend_fundFails_postsNothing() async throws {
        let container = try await Self.makeReadyToSendContainer()
        let mock = MockSession()
        let poster = MockChatPoster()
        mock.sendCashLinkHandler = { _, _ in throw URLError(.timedOut) }
        let viewModel = Self.makeGroupViewModel(container: container, mock: mock, poster: poster)
        viewModel.enteredAmount = "5"

        let outcome = await viewModel.sendAction()

        #expect(outcome == .failed)
        #expect(poster.posts.isEmpty)
        #expect(mock.cancelledCashLinkVaults.isEmpty)
        #expect(container.session.dialogItem?.title == "Couldn't Send")
    }

    @Test("A group send over the send limit funds nothing")
    func groupSend_overSendLimit_fundsNothing() async throws {
        let container = try await Self.makeReadyToSendContainer(sendLimitUSD: 1)
        let mock = MockSession()
        let poster = MockChatPoster()
        let viewModel = Self.makeGroupViewModel(container: container, mock: mock, poster: poster)
        viewModel.enteredAmount = "5"

        let outcome = await viewModel.sendAction()

        #expect(outcome == .failed)
        #expect(mock.fundedCashLinks.isEmpty)
        #expect(poster.posts.isEmpty)
    }

    @Test("A contact send never funds a cash link or posts one")
    func contactSend_neverTouchesCashLink() async throws {
        let container = try await Self.makeReadyToSendContainer()
        let mock = MockSession()
        let poster = MockChatPoster()
        mock.resolveContactHandler = { _ in Self.recipient }
        mock.sendHandler = { _, _, _ in }
        let viewModel = SendAmountViewModel(
            sessionContainer: container,
            target: .contact(Self.makeContact()),
            mint: .usdf,
            sender: mock,
            resolver: mock,
            cashLinkSender: mock,
            poster: poster
        )
        viewModel.enteredAmount = "5"

        let outcome = await viewModel.sendAction()

        #expect(outcome == .success)
        #expect(mock.sendCalls.count == 1)
        #expect(mock.fundedCashLinks.isEmpty)
        #expect(poster.posts.isEmpty)
    }

    // MARK: - Tip floor

    // The fee a recipient sets buys the *conversation*, so it applies to exactly
    // one payment: the tip that opens the DM. Past that the tip card falls back
    // to the regional minimum and the in-chat send carries no floor at all.

    private static let presets = UserFlags.TipPresets(currency: .usd, minimum: 1, low: 5, medium: 10, high: 20)

    /// Funded container with the regional presets seeded, so every floor test
    /// starts with a system minimum for the recipient's fee to override.
    static func makeFloorContainer() async throws -> SessionContainer {
        let container = try await makeReadyToSendContainer()
        container.session.userFlags = .fixture(tipPresets: [presets])
        return container
    }

    /// Writes an existing tip DM into the feed the way a cold start does — the
    /// controller's store is private, so it goes through the cache it hydrates from.
    static func seedTipDM(in container: SessionContainer, with recipientID: UserID) async throws {
        try container.database.upsertConversation(
            Conversation(
                id: .tipDm(between: container.session.userID, and: recipientID),
                members: [
                    ConversationMember(userID: container.session.userID, displayName: "Me"),
                    ConversationMember(userID: recipientID, displayName: "Fred"),
                ],
                lastMessage: nil,
                lastActivity: .now,
                type: .tipDm
            )
        )
        await container.conversationController.hydrateFromDatabase()
    }

    /// A tip recipient's cached profile, carrying the fee they charge to be
    /// written to (none by default).
    static func makeRecipientProfile(fee: FiatAmount? = nil) -> Profile {
        Profile(
            displayName: "Fred",
            phone: Phone?.none,
            email: nil,
            minDmChatInitFee: fee
        )
    }

    /// An opener whose block list refreshes to empty, so a payment that opens a DM
    /// passes the block check the send makes before its transfer.
    static func makeClearOpener(container: SessionContainer) -> PendingDMOpener {
        PendingDMOpener(
            session: container.session, conversationController: container.conversationController,
            blocklist: BlocklistController(fetching: BlocklistControllerTests.FakeBlocklisting(), database: container.database),
            rosters: container.groupRosters,
            starter: SessionDMStarter(session: container.session, flipClient: container.flipClient)
        )
    }

    static func makeTipViewModel(
        container: SessionContainer,
        recipientID: UserID,
        origin: TipOrigin,
        mock: MockSession = MockSession()
    ) -> SendAmountViewModel {
        SendAmountViewModel(
            sessionContainer: container,
            target: .tip(TipRecipient(userID: recipientID, displayName: "Fred", origin: origin)),
            mint: .usdf,
            sender: mock,
            resolver: mock,
            pendingDMOpener: makeClearOpener(container: container)
        )
    }

    @Test("The tip that opens a DM from chat has to clear the recipient's own fee")
    func tipFloor_chatOpeningDM_isRecipientFee() async throws {
        let container = try await Self.makeFloorContainer()
        let recipientID = UUID()
        container.session.cacheUserProfile(
            Self.makeRecipientProfile(fee: .usd(5)),
            for: recipientID
        )

        let viewModel = Self.makeTipViewModel(container: container, recipientID: recipientID, origin: .chat)

        #expect(viewModel.opensTipDM)
        #expect(viewModel.tipFloor(in: .usd) == .recipientFee(.usd(5)))
        #expect(viewModel.tipMinimum == .usd(5))
    }

    @Test("A recipient who charges nothing still carries the regional minimum")
    func tipFloor_chatOpeningDM_noFee_isPreset() async throws {
        let container = try await Self.makeFloorContainer()
        let recipientID = UUID()
        container.session.cacheUserProfile(
            Self.makeRecipientProfile(),
            for: recipientID
        )

        let viewModel = Self.makeTipViewModel(container: container, recipientID: recipientID, origin: .chat)

        #expect(viewModel.opensTipDM)
        #expect(viewModel.tipFloor(in: .usd) == .preset(Self.presets))
    }

    @Test("A cached recipient without a fee is read in full, since a GetProfiles row never carries one")
    func needsFullRecipientProfile_readsWhenFeeMissing() {
        #expect(SendAmountViewModel.needsFullRecipientProfile(nil))
        #expect(SendAmountViewModel.needsFullRecipientProfile(Self.makeRecipientProfile()))
        #expect(!SendAmountViewModel.needsFullRecipientProfile(Self.makeRecipientProfile(fee: .usd(5))))
    }

    @Test("Once the DM exists, an in-chat send carries no floor at all")
    func tipFloor_chatExistingDM_hasNoFloor() async throws {
        let container = try await Self.makeFloorContainer()
        let recipientID = UUID()
        try await Self.seedTipDM(in: container, with: recipientID)
        container.session.cacheUserProfile(
            Self.makeRecipientProfile(fee: .usd(5)),
            for: recipientID
        )

        let mock = MockSession()
        mock.resolveUserIDHandler = { _ in Self.recipient }
        mock.sendHandler = { _, _, _ in }
        let viewModel = Self.makeTipViewModel(
            container: container,
            recipientID: recipientID,
            origin: .chat,
            mock: mock
        )
        viewModel.enteredAmount = "0\(AmountValidator.localizedDecimalSeparator)50"

        #expect(!viewModel.opensTipDM)
        #expect(viewModel.tipFloor(in: .usd) == nil)
        #expect(viewModel.tipMinimum == nil)

        // The fee bought the conversation; a later tip in the same thread is a
        // plain send, so 50c goes through under both the $5 fee and the $1 preset.
        let outcome = await viewModel.sendAction()
        #expect(outcome == .success)
        #expect(mock.sendCalls.count == 1)
    }

    @Test("Once the DM exists, the tip card falls back to the regional minimum")
    func tipFloor_tipcardExistingDM_isSystemMinimum() async throws {
        let container = try await Self.makeFloorContainer()
        let recipientID = UUID()
        try await Self.seedTipDM(in: container, with: recipientID)
        container.session.cacheUserProfile(
            Self.makeRecipientProfile(fee: .usd(5)),
            for: recipientID
        )

        let viewModel = Self.makeTipViewModel(container: container, recipientID: recipientID, origin: .tipcard)

        #expect(!viewModel.opensTipDM)
        #expect(viewModel.tipFloor(in: .usd) == .preset(Self.presets))
    }

    @Test("A tip card tip that opens the DM is blocked below the recipient's fee")
    func tipFloor_tipcardOpeningDM_blocksBelowFee() async throws {
        let container = try await Self.makeFloorContainer()
        let recipientID = UUID()
        container.session.cacheUserProfile(
            Self.makeRecipientProfile(fee: .usd(5)),
            for: recipientID
        )

        let mock = MockSession()
        mock.resolveUserIDHandler = { _ in Self.recipient }
        mock.sendHandler = { _, _, _ in }
        let viewModel = Self.makeTipViewModel(
            container: container,
            recipientID: recipientID,
            origin: .tipcard,
            mock: mock
        )
        // Over the $1 regional minimum, under the $5 the recipient charges.
        viewModel.enteredAmount = "2"

        let outcome = await viewModel.sendAction()

        #expect(outcome == .failed)
        #expect(mock.sendCalls.isEmpty)
        #expect(container.session.dialogItem?.title == "$5.00 Minimum Tip")
    }

    @Test("A contact send has no tip floor and never says Swipe to Chat")
    func tipFloor_contactTarget_isNil() async throws {
        let container = try await Self.makeFloorContainer()

        let viewModel = SendAmountViewModel(
            sessionContainer: container,
            target: .contact(Self.makeContact()),
            mint: .usdf
        )

        #expect(!viewModel.opensTipDM)
        #expect(viewModel.tipFloor(in: .usd) == nil)
    }

    // MARK: - Hint frozen through send

    /// Rewrites the USDF holding and waits for the session to re-read it — the
    /// refresh a send triggers, or the poller landing mid-send.
    static func dropUSDFBalance(in container: SessionContainer, to quarks: UInt64) async throws {
        try container.database.transaction { db in
            try db.insertBalance(quarks: quarks, mint: .usdf, costBasis: 0, date: .now)
        }
        NotificationCenter.default.post(name: .databaseDidChange, object: nil)
        try await waitUntil(container.session) { session in
            session.balance(for: .usdf)?.quarks == quarks
        }
    }

    /// Whether the header would redden: the same check `EnterAmountHeader` runs.
    static func isExceeding(_ viewModel: SendAmountViewModel) -> Bool {
        !EnterAmountCalculator.isWithinDisplayLimit(
            enteredAmount: viewModel.enteredAmount,
            max: viewModel.displayedAvailable.nativeAmount
        )
    }

    @Test("The available hint holds its pre-send value through a send and after it lands")
    func sendingSnapshot_success_holdsAvailableHint() async throws {
        let container = try await Self.makeReadyToSendContainer() // $100 USDF
        let mock = MockSession()
        mock.resolveContactHandler = { _ in Self.recipient }
        let viewModel = SendAmountViewModel(
            sessionContainer: container,
            target: .contact(Self.makeContact()),
            mint: .usdf,
            sender: mock,
            resolver: mock
        )
        viewModel.enteredAmount = "99"
        let before = viewModel.displayedAvailable.nativeAmount
        #expect(!Self.isExceeding(viewModel))

        // The balance refresh lands while the swipe is still loading.
        mock.sendHandler = { _, _, _ in
            try await Self.dropUSDFBalance(in: container, to: 1_000_000)
            #expect(viewModel.displayedAvailable.nativeAmount == before)
            #expect(!Self.isExceeding(viewModel))
            #expect(viewModel.swipeLabel == "Swipe to Send")
        }

        let outcome = await viewModel.sendAction()

        #expect(outcome == .success)
        #expect(viewModel.liveAvailable.nativeAmount != before)
        #expect(viewModel.displayedAvailable.nativeAmount == before)
        #expect(!Self.isExceeding(viewModel))

        // And again once the sheet is holding its checkmark.
        try await Self.dropUSDFBalance(in: container, to: 500_000)
        #expect(viewModel.displayedAvailable.nativeAmount == before)
        #expect(!Self.isExceeding(viewModel))
    }

    @Test("A failed send hands the hint back to the live balance")
    func sendingSnapshot_failure_returnsLiveHint() async throws {
        let container = try await Self.makeReadyToSendContainer() // $100 USDF
        let mock = MockSession()
        mock.resolveContactHandler = { _ in Self.recipient }
        mock.sendHandler = { _, _, _ in
            try await Self.dropUSDFBalance(in: container, to: 1_000_000)
            throw URLError(.notConnectedToInternet)
        }
        let viewModel = SendAmountViewModel(
            sessionContainer: container,
            target: .contact(Self.makeContact()),
            mint: .usdf,
            sender: mock,
            resolver: mock
        )
        viewModel.enteredAmount = "99"

        let outcome = await viewModel.sendAction()

        #expect(outcome == .failed)
        #expect(viewModel.sendingSnapshot == nil)
        #expect(viewModel.displayedAvailable.nativeAmount == viewModel.liveAvailable.nativeAmount)
        #expect(viewModel.displayedAvailable.nativeAmount == .usd(1))
        #expect(Self.isExceeding(viewModel))
    }

    @Test("The tip that opens the DM keeps its minimum and swipe label once the DM exists")
    func sendingSnapshot_tipOpeningDM_holdsMinimumAndLabel() async throws {
        let container = try await Self.makeFloorContainer()
        let recipientID = UUID()
        container.session.cacheUserProfile(
            Self.makeRecipientProfile(fee: .usd(5)),
            for: recipientID
        )
        let mock = MockSession()
        mock.resolveUserIDHandler = { _ in Self.recipient }
        // Sending creates the DM, so the entry stops being the one that opens it.
        mock.sendHandler = { _, _, _ in
            try await Self.seedTipDM(in: container, with: recipientID)
        }
        let viewModel = Self.makeTipViewModel(
            container: container,
            recipientID: recipientID,
            origin: .chat,
            mock: mock
        )
        viewModel.enteredAmount = "10"
        #expect(viewModel.swipeLabel == "Swipe to Chat")
        #expect(viewModel.displayedTipMinimum == .usd(5))

        let outcome = await viewModel.sendAction()

        #expect(outcome == .success)
        #expect(!viewModel.opensTipDM)
        #expect(viewModel.tipMinimum == nil)
        #expect(viewModel.swipeLabel == "Swipe to Chat")
        #expect(viewModel.displayedTipMinimum == .usd(5))
    }

    @Test("A tip card send that opens the DM keeps the recipient's fee displayed once the floor drops to the preset")
    func sendingSnapshot_tipcardOpeningDM_holdsFeeWhileLiveFloorDrops() async throws {
        let container = try await Self.makeFloorContainer()
        let recipientID = UUID()
        container.session.cacheUserProfile(
            Self.makeRecipientProfile(fee: .usd(2)),
            for: recipientID
        )
        let mock = MockSession()
        mock.resolveUserIDHandler = { _ in Self.recipient }
        // Sending creates the DM, so the entry stops being the one that opens it.
        mock.sendHandler = { _, _, _ in
            try await Self.seedTipDM(in: container, with: recipientID)
        }
        let viewModel = Self.makeTipViewModel(
            container: container,
            recipientID: recipientID,
            origin: .tipcard,
            mock: mock
        )
        viewModel.enteredAmount = "2"
        #expect(viewModel.displayedTipMinimum == .usd(2))

        let outcome = await viewModel.sendAction()

        #expect(outcome == .success)
        #expect(!viewModel.opensTipDM)
        // The live floor is now the regional preset, which is what the sheet used to show.
        #expect(viewModel.tipMinimum == .usd(1))
        #expect(viewModel.displayedTipMinimum == .usd(2))
    }

    // MARK: - DM Send: Sent analytics

    @Test("DM send emits both Sent Cash (Direct) and DM Send: Sent (Send Back false) on success and failure")
    func dmSendEmitsAnalytics() async throws {
        let container = try await Self.makeReadyToSendContainer()
        let recipientID = UUID()
        let expectedChatID = ConversationID.tipDm(between: container.session.userID, and: recipientID)
        let mock = MockSession()
        mock.resolveUserIDHandler = { _ in Self.recipient }
        mock.sendHandler = { _, _, _ in }

        let viewModel = Self.makeTipViewModel(
            container: container,
            recipientID: recipientID,
            origin: .chat,
            mock: mock
        )
        viewModel.enteredAmount = "5"

        let success = await Analytics.recordingSendsAsync {
            #expect(await viewModel.sendAction() == .success)
        }
        let sentCash = try success.filter { $0.name == "Sent Cash" }.single
        #expect(sentCash.properties["Context"] as? String == "Direct")
        #expect(sentCash.properties["State"] as? String == "Success")

        let dmSend = try success.filter { $0.name == "DM Send: Sent" }.single
        #expect(dmSend.properties["Recipient ID"] as? String == recipientID.data.hexString())
        #expect(dmSend.properties["Chat ID"] as? String == expectedChatID.data.hexString())
        #expect(dmSend.properties["Send Back"] as? Bool == false)
        #expect(dmSend.properties["State"] as? String == "Success")
        #expect(dmSend.properties["Fiat"] as? Double == 5)
        #expect(dmSend.properties["Error"] == nil)

        // A second first payment to the same recipient is refused until its DM
        // lands in the feed, so the failure leg pays someone new. A timeout may
        // follow the transfer, so the sheet closes without a retry prompt.
        mock.sendHandler = { _, _, _ in throw URLError(.timedOut) }
        let failingViewModel = Self.makeTipViewModel(
            container: container,
            recipientID: UUID(),
            origin: .chat,
            mock: mock
        )
        failingViewModel.enteredAmount = "5"
        let failure = await Analytics.recordingSendsAsync {
            #expect(await failingViewModel.sendAction() == .unconfirmed)
        }
        #expect(failure.filter { $0.name == "Sent Cash" }.count == 1)
        let failDM = try failure.filter { $0.name == "DM Send: Sent" }.single
        #expect(failDM.properties["State"] as? String == "Failure")
        #expect(failDM.properties["Send Back"] as? Bool == false)
        #expect(failDM.properties["Error"] != nil)
    }

    @Test("Tipcard tip and phone contact send do not emit DM Send: Sent")
    func nonDmSendsDoNotEmitDmSend() async throws {
        let container = try await Self.makeReadyToSendContainer()
        let recipientID = UUID()
        let mock = MockSession()
        mock.resolveUserIDHandler = { _ in Self.recipient }
        mock.resolveContactHandler = { _ in Self.recipient }
        mock.sendHandler = { _, _, _ in }

        let tipcardVM = Self.makeTipViewModel(
            container: container,
            recipientID: recipientID,
            origin: .tipcard,
            mock: mock
        )
        tipcardVM.enteredAmount = "2"
        let tipEvents = await Analytics.recordingSendsAsync {
            #expect(await tipcardVM.sendAction() == .success)
        }
        #expect(tipEvents.map(\.name) == ["Sent Tip"])

        let contactVM = SendAmountViewModel(
            sessionContainer: container,
            target: .contact(Self.makeContact()),
            mint: .usdf,
            sender: mock,
            resolver: mock
        )
        contactVM.enteredAmount = "2"
        let contactEvents = await Analytics.recordingSendsAsync {
            #expect(await contactVM.sendAction() == .success)
        }
        #expect(contactEvents.map(\.name) == ["Sent Cash"])
    }
}
