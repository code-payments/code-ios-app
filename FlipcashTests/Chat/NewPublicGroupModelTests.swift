//
//  NewPublicGroupModelTests.swift
//  FlipcashTests
//

import Foundation
import UIKit
import Testing
@testable import Flipcash
import FlipcashCore
import FlipcashStore

@MainActor
@Suite("New public group form", .serialized)
struct NewPublicGroupModelTests {

    // MARK: - Doubles -

    /// Records what the form asked of the server, and answers with whatever the test set.
    private final class SpyCreator: GroupChatCreating {

        private(set) var startChatCalls: [(title: String, blobID: BlobID?, rules: ConversationRules?, key: UUID)] = []
        private(set) var storeBlobCallCount = 0
        private(set) var finalizationCallCount = 0

        /// Thrown by the next `startChat`, then cleared — so a test can fail one attempt and let
        /// the retry through.
        var nextStartChatError: Error?
        /// Thrown by the next `awaitBlobFinalization`, then cleared.
        var nextFinalizationError: Error?

        func storeBlob(_ data: Data, mimeType: String) async throws -> BlobID {
            storeBlobCallCount += 1
            return BlobID(data: Data(repeating: UInt8(storeBlobCallCount), count: 32))
        }

        func awaitBlobFinalization(blobID: BlobID) async throws {
            finalizationCallCount += 1
            if let error = nextFinalizationError {
                nextFinalizationError = nil
                throw error
            }
        }

        func startChat(
            title: String,
            pictureBlobID: BlobID?,
            rules: ConversationRules?,
            idempotencyKey: UUID
        ) async throws -> Conversation {
            startChatCalls.append((title, pictureBlobID, rules, idempotencyKey))
            if let error = nextStartChatError {
                nextStartChatError = nil
                throw error
            }
            return Conversation(
                id: .test(7),
                members: [],
                lastMessage: nil,
                lastActivity: Date(),
                type: .group,
                title: title,
                rules: rules
            )
        }

        private(set) var startPrivateChatCalls: [(title: String, blobID: BlobID?, key: UUID)] = []
        private(set) var storeGroupKeyCalls: [ConversationID] = []

        /// Thrown by the next `startPrivateChat`, then cleared.
        var nextStartPrivateChatError: Error?
        /// Thrown by `storeGroupKey` this many times before it succeeds.
        var storeGroupKeyFailures = 0

        func startPrivateChat(
            title: String,
            pictureBlobID: BlobID?,
            idempotencyKey: UUID
        ) async throws -> Conversation {
            startPrivateChatCalls.append((title, pictureBlobID, idempotencyKey))
            if let error = nextStartPrivateChatError {
                nextStartPrivateChatError = nil
                throw error
            }
            return Conversation(
                id: .test(9),
                members: [],
                lastMessage: nil,
                lastActivity: Date(),
                type: .group,
                title: title,
                rules: nil
            )
        }

        func storeGroupKey(for conversationID: ConversationID) async throws {
            storeGroupKeyCalls.append(conversationID)
            if storeGroupKeyFailures > 0 {
                storeGroupKeyFailures -= 1
                throw KeyFailure()
            }
        }
    }

    private struct KeyFailure: Error {}

    /// A private form with a name, which is all Create needs.
    private func privateModel() -> NewPublicGroupModel {
        let model = NewPublicGroupModel(privacy: .private)
        model.title = "Inner Circle"
        model.keyRetryDelay = .zero
        return model
    }

    /// Stands in for `Session`: a USDF holding worth `usd`, plus `otherUSD` held in other mints and
    /// counted only in the total.
    private final class StubHoldings: ConversationGateReading {
        var isStaff = false
        var userID = UUID()
        var totalBalance: ExchangedFiat
        var holding: StoredBalance?

        init(usd: Decimal, otherUSD: Decimal = 0) {
            totalBalance = ExchangedFiat(nativeAmount: .usd(usd + otherUSD), rate: Rate(fx: 1, currency: .usd))
            holding = try? StoredBalance(
                quarks: NSDecimalNumber(decimal: usd * 1_000_000).uint64Value,
                symbol: "USDF",
                name: "USDF Coin",
                supplyFromBonding: nil,
                sellFeeBps: nil,
                mint: .usdf,
                vmAuthority: nil,
                updatedAt: Date(),
                imageURL: nil,
                costBasis: 0
            )
        }

        func balance(for mint: PublicKey) -> StoredBalance? {
            mint == .usdf ? holding : nil
        }
    }

    private let noRates: [CurrencyCode: Rate] = [:]

    /// A form filled in exactly as far as Create being enabled requires.
    private func filledModel(minimum: Decimal = 100) -> NewPublicGroupModel {
        let model = NewPublicGroupModel()
        model.title = "BadBoys"
        model.select(balance: .makeTest(mint: .usdf, quarks: 1_000_000))
        model.select(minimumBalance: .usd(minimum))
        return model
    }

    // MARK: - The custom-amount chip -

    @Test("The custom chip is unselected until a custom amount is set")
    func customChipStartsUnselected() {
        let model = NewPublicGroupModel()

        #expect(model.customMinimumBalance == nil)
    }

    @Test("A preset leaves the custom chip unselected")
    func presetLeavesCustomChipUnselected() {
        let model = NewPublicGroupModel()

        model.select(minimumBalance: .usd(10))

        #expect(model.customMinimumBalance == nil)
    }

    @Test("An off-preset amount selects the custom chip")
    func offPresetAmountSelectsCustomChip() {
        let model = NewPublicGroupModel()

        model.select(minimumBalance: .usd(37))

        #expect(model.customMinimumBalance == .usd(37))
    }

    @Test("Tapping a preset after a custom amount hands the chip back its ellipsis")
    func presetAfterCustomAmountClearsTheChip() {
        let model = NewPublicGroupModel()
        model.select(minimumBalance: .usd(37))

        model.select(minimumBalance: .usd(10))

        // Nil is what the chip draws its ellipsis for, so the two chips can't both read as
        // selected.
        #expect(model.customMinimumBalance == nil)
        #expect(model.minimumBalance == .usd(10))
    }

    @Test("A custom amount typed to a preset's figure counts as that preset")
    func customAmountMatchingAPresetSelectsThePreset() {
        let model = NewPublicGroupModel()

        // The sheet hands back USD, so an entry worth exactly $50 is the $50 preset — one chip
        // lights, and it is that one.
        model.select(minimumBalance: .usd(50))

        #expect(model.customMinimumBalance == nil)
    }

    // MARK: - Currency choice -

    @Test("The form opens with no currency until a default is applied")
    func opensWithNoCurrency() {
        let model = NewPublicGroupModel()

        #expect(model.currency == nil)
    }

    @Test("Picking a token sets it as the currency")
    func pickingATokenSetsIt() {
        let model = NewPublicGroupModel()

        model.select(balance: .makeTest(mint: .jeffy))

        #expect(model.currency?.stored.mint == .jeffy)
    }

    @Test("The default is the first community currency, the picker's top row")
    func defaultIsTheFirstCommunityCurrency() {
        let model = NewPublicGroupModel()

        model.applyDefaultCurrency(from: [.makeTest(mint: .jeffy), .makeTest(mint: .usdc)])

        #expect(model.currency?.stored.mint == .jeffy)
    }

    @Test("A default arriving after the user picked leaves the pick alone")
    func defaultDoesNotReplaceAPick() {
        let model = NewPublicGroupModel()
        model.select(balance: .makeTest(mint: .usdc))

        model.applyDefaultCurrency(from: [.makeTest(mint: .jeffy)])

        #expect(model.currency?.stored.mint == .usdc)
    }

    @Test("The default applies once, so a reordered list doesn't move it")
    func defaultAppliesOnce() {
        let model = NewPublicGroupModel()
        model.applyDefaultCurrency(from: [.makeTest(mint: .jeffy), .makeTest(mint: .usdc)])

        model.applyDefaultCurrency(from: [.makeTest(mint: .usdc), .makeTest(mint: .jeffy)])

        #expect(model.currency?.stored.mint == .jeffy)
    }

    @Test("With no community currency the currency stays unset")
    func defaultFromAnEmptyListLeavesItUnset() {
        let model = NewPublicGroupModel()

        model.applyDefaultCurrency(from: [])

        #expect(model.currency == nil)
    }

    @Test("The caption names the picked token")
    func captionNamesTheToken() {
        let model = filledModel()

        guard let balance = model.currency else {
            Issue.record("filledModel picks a token")
            return
        }
        #expect(model.requirementCaption == "People need this amount of \(balance.stored.name) to join this chat.")
    }

    @Test("There is no caption while no currency is set")
    func noCaptionWithoutACurrency() {
        let model = NewPublicGroupModel()

        #expect(model.requirementCaption == nil)
    }

    // MARK: - Rules -

    @Test("A picked token maps to a requirement naming exactly that mint")
    func rulesCarryOneListenerRequirementForTheSelectedMint() {
        let model = filledModel()

        #expect(model.rules == ConversationRules(
            listener: [.minimumBalance(MinimumBalanceRequirement(amount: .usd(100), mints: [.usdf]))]
        ))
        // Speaker is left unset: anyone who can read can send.
        #expect(model.rules?.speaker.isEmpty == true)
    }

    @Test("The rules stay nil until an amount is picked")
    func rulesNilWhileRequirementIncomplete() {
        let model = NewPublicGroupModel()
        model.title = "BadBoys"
        model.select(balance: .makeTest(mint: .jeffy))
        #expect(model.rules == nil)

        model.select(minimumBalance: .usd(100))
        #expect(model.rules != nil)
    }

    @Test("An amount without a currency leaves the rules unset and Create disabled")
    func amountWithoutCurrencyKeepsCreateDisabled() {
        let model = NewPublicGroupModel()
        model.title = "Ballers"
        model.select(minimumBalance: .usd(10))

        #expect(model.rules == nil)
        #expect(model.canCreate(session: StubHoldings(usd: 10_000), rates: noRates) == false)
    }

    // MARK: - The currency picker -

    @Test("The picker's list drops Dollars and keeps every other balance")
    func excludingUSDFDropsOnlyDollars() {
        let balances: [ExchangedBalance] = [
            .makeTest(mint: .usdf, quarks: 1_000_000),
            .makeTest(mint: .jeffy),
        ]

        let listed = balances.excludingUSDF()

        #expect(listed.map(\.stored.mint) == [.jeffy])
    }

    @Test("Community currencies keep the wallet's order and leave out Dollars")
    func communityCurrenciesDropDollarsInOrder() {
        let balances: [ExchangedBalance] = [
            .makeTest(mint: .usdf, quarks: 1_000_000),
            .makeTest(mint: .jeffy),
            .makeTest(mint: .usdc),
        ]

        #expect(balances.communityCurrencies().map(\.stored.mint) == [.jeffy, .usdc])
    }

    @Test("A wallet holding only Dollars has no community currency")
    func dollarsOnlyHasNoCommunityCurrency() {
        let balances: [ExchangedBalance] = [.makeTest(mint: .usdf, quarks: 1_000_000)]

        #expect(balances.communityCurrencies().isEmpty)
    }

    @Test("An empty wallet has no community currency")
    func emptyWalletHasNoCommunityCurrency() {
        #expect([ExchangedBalance]().communityCurrencies().isEmpty)
    }

    // MARK: - The creator's own balance -

    @Test("Create stays disabled while the creator is short of the bar they drew")
    func createDisabledWhenCreatorIsShort() {
        let model = filledModel(minimum: 100)
        let short = StubHoldings(usd: 99)

        #expect(model.satisfiesOwnRules(session: short, rates: noRates) == false)
        #expect(model.canCreate(session: short, rates: noRates) == false)
    }

    @Test("Create is enabled once the creator clears their own requirement")
    func createEnabledWhenCreatorClearsTheBar() {
        let model = filledModel(minimum: 100)
        #expect(model.canCreate(session: StubHoldings(usd: 100), rates: noRates))
    }

    @Test("A title the validator rejects keeps Create disabled however healthy the balance is")
    func createDisabledWithoutAValidTitle() {
        let model = filledModel(minimum: 10)
        model.title = "   "
        #expect(model.validatedTitle == nil)
        #expect(model.canCreate(session: StubHoldings(usd: 10_000), rates: noRates) == false)
    }

    @Test("A picked token weighs only that token, not the total")
    func specificTokenIgnoresOtherHoldings() {
        let model = filledModel(minimum: 100)
        let spread = StubHoldings(usd: 40, otherUSD: 60)

        #expect(model.satisfiesOwnRules(session: spread, rates: noRates) == false)
    }

    @Test("An incomplete requirement keeps Create disabled")
    func createDisabledWithoutARequirement() {
        let model = NewPublicGroupModel()
        model.title = "BadBoys"
        #expect(model.canCreate(session: StubHoldings(usd: 10_000), rates: noRates) == false)
    }

    // MARK: - Idempotency key -

    @Test("Every retry of one Create attempt carries the key the first attempt minted")
    func retriesReuseTheFirstAttemptsKey() async throws {
        let model = filledModel()
        let creator = SpyCreator()

        creator.nextStartChatError = ErrorStartChat.transportFailure
        await #expect(throws: ErrorStartChat.self) { try await model.create(using: creator) }

        _ = try await model.create(using: creator)

        #expect(creator.startChatCalls.count == 2)
        #expect(creator.startChatCalls[0].key == creator.startChatCalls[1].key)
        #expect(model.attemptKey == creator.startChatCalls[0].key)
    }

    @Test("An edited retry keeps the key, so the server answers with the chat the first call bound")
    func editedRetryKeepsTheKey() async throws {
        let model = filledModel()
        let creator = SpyCreator()

        creator.nextStartChatError = ErrorStartChat.transportFailure
        await #expect(throws: ErrorStartChat.self) { try await model.create(using: creator) }

        // Parameters are not part of the chat's identity — the caller and the key are — so an
        // edit must not mint a new one.
        model.title = "BadBoys Reloaded"
        _ = try await model.create(using: creator)

        #expect(creator.startChatCalls[0].key == creator.startChatCalls[1].key)
        #expect(creator.startChatCalls[1].title == "BadBoys Reloaded")
    }

    @Test("The key is minted at the first Create tap, not before")
    func keyIsNotMintedWhileTheFormIsFilledIn() async throws {
        let model = filledModel()
        #expect(model.attemptKey == nil)

        _ = try await model.create(using: SpyCreator())
        #expect(model.attemptKey != nil)
    }

    // MARK: - Submission -

    @Test("Create submits the validated title and the mapped rules")
    func createSubmitsValidatedTitleAndRules() async throws {
        let model = filledModel()
        model.title = "  BadBoys  "
        let creator = SpyCreator()

        let conversation = try await model.create(using: creator)

        #expect(creator.startChatCalls.first?.title == "BadBoys")
        #expect(creator.startChatCalls.first?.rules == model.rules)
        #expect(creator.startChatCalls.first?.blobID == nil, "A group with no picture carries no blob")
        #expect(conversation.type == .group)
    }

    @Test("Create against an incomplete form throws rather than calling the server")
    func createOnIncompleteFormThrows() async {
        let model = NewPublicGroupModel()
        let creator = SpyCreator()

        await #expect(throws: NewPublicGroupIncomplete.self) { try await model.create(using: creator) }
        #expect(creator.startChatCalls.isEmpty)
    }

    @Test("A rejected picture clears the reservation so a different one starts clean")
    func rejectedPictureClearsTheReservation() async throws {
        let model = filledModel()
        model.select(picture: UIImage.solid(.red))
        let creator = SpyCreator()

        creator.nextFinalizationError = ErrorBlob.rejected(.moderation)
        await #expect(throws: ErrorBlob.self) { try await model.create(using: creator) }
        #expect(model.reservedBlobID == nil)
        #expect(creator.startChatCalls.isEmpty, "A picture the server refused never reaches StartChat")

        _ = try await model.create(using: creator)
        #expect(creator.storeBlobCallCount == 2, "A cleared reservation re-stores")
    }

    @Test("A picture the server accepted is stored once and reused across retries")
    func acceptedPictureIsStoredOnce() async throws {
        let model = filledModel()
        model.select(picture: UIImage.solid(.blue))
        let creator = SpyCreator()

        creator.nextStartChatError = ErrorStartChat.transportFailure
        await #expect(throws: ErrorStartChat.self) { try await model.create(using: creator) }
        _ = try await model.create(using: creator)

        // The reservation signs the byte count, so re-encoding would store a second copy of a
        // picture the server already holds.
        #expect(creator.storeBlobCallCount == 1)
        #expect(creator.startChatCalls[0].blobID == creator.startChatCalls[1].blobID)
    }

    // MARK: - Private groups -

    @Test("A private group can be created with only a name")
    func privateNeedsOnlyName() {
        let model = NewPublicGroupModel(privacy: .private)
        #expect(!model.canCreate(session: StubHoldings(usd: 0), rates: noRates))

        model.title = "Inner Circle"
        #expect(model.canCreate(session: StubHoldings(usd: 0), rates: noRates))
    }

    @Test("Create starts a private chat, then stores the host's key")
    func privateCreatesThenStoresKey() async throws {
        let model = privateModel()
        let creator = SpyCreator()

        let conversation = try await model.create(using: creator)

        #expect(creator.startChatCalls.isEmpty)
        #expect(creator.startPrivateChatCalls.map(\.title) == ["Inner Circle"])
        #expect(creator.storeGroupKeyCalls == [conversation.id])
        #expect(model.pendingKeyConversation == nil)
    }

    @Test("A key step that fails once is retried within the same Create")
    func privateKeyRetriesWithinCreate() async throws {
        let model = privateModel()
        let creator = SpyCreator()
        creator.storeGroupKeyFailures = 1

        _ = try await model.create(using: creator)

        #expect(creator.startPrivateChatCalls.count == 1)
        #expect(creator.storeGroupKeyCalls.count == 2)
    }

    @Test("A key step that keeps failing is retried alone on the next Create")
    func privateKeyRetryDoesNotRecreate() async throws {
        let model = privateModel()
        let creator = SpyCreator()
        creator.storeGroupKeyFailures = NewPublicGroupModel.keyAttempts

        await #expect(throws: KeyFailure.self) { try await model.create(using: creator) }
        #expect(model.pendingKeyConversation?.id == .test(9))
        #expect(!model.isCreating)

        let conversation = try await model.create(using: creator)

        #expect(creator.startPrivateChatCalls.count == 1)
        #expect(creator.storeGroupKeyCalls.count == NewPublicGroupModel.keyAttempts + 1)
        #expect(conversation.id == .test(9))
    }

    @Test("A failed private StartChat keeps its idempotency key for the retry")
    func privateStartChatRetryReusesKey() async throws {
        let model = privateModel()
        let creator = SpyCreator()
        creator.nextStartPrivateChatError = ErrorStartChat.transportFailure

        await #expect(throws: ErrorStartChat.self) { try await model.create(using: creator) }
        _ = try await model.create(using: creator)

        #expect(creator.startPrivateChatCalls.count == 2)
        #expect(creator.startPrivateChatCalls[0].key == creator.startPrivateChatCalls[1].key)
        #expect(creator.storeGroupKeyCalls.count == 1)
    }

    // MARK: - Analytics -

    @Test("Creating a community chat fires Group: Created with Chat ID and Chat Community")
    func publicCreateAnalytics() async throws {
        let model = filledModel()
        let creator = SpyCreator()

        let success = await Analytics.recordingSendsAsync {
            do {
                _ = try await model.create(using: creator)
            } catch {
                Issue.record(error)
            }
        }
        let okEvent = try success.single
        #expect(okEvent.name == "Group: Created")
        #expect(okEvent.properties["State"] as? String == "Success")
        #expect(okEvent.properties["Chat ID"] as? String == ConversationID.test(7).data.hexString())
        #expect(okEvent.properties["Chat"] as? String == "Community")

        let failingModel = filledModel()
        creator.nextStartChatError = ErrorStartChat.denied
        let failure = await Analytics.recordingSendsAsync {
            _ = try? await failingModel.create(using: creator)
        }
        let failEvent = try failure.single
        #expect(failEvent.name == "Group: Created")
        #expect(failEvent.properties["State"] as? String == "Failure")
        #expect(failEvent.properties["Error"] as? String == "Denied")
        #expect(failEvent.properties["Chat ID"] == nil)
        #expect(failEvent.properties["Chat"] as? String == "Community")
    }

    @Test("Creating a private group fires Group: Created with Chat ID and Chat Private Group, once across key retries")
    func privateCreateAnalytics() async throws {
        let model = privateModel()
        let creator = SpyCreator()
        creator.storeGroupKeyFailures = NewPublicGroupModel.keyAttempts

        let first = await Analytics.recordingSendsAsync {
            _ = try? await model.create(using: creator)
        }
        let okEvent = try first.single
        #expect(okEvent.name == "Group: Created")
        #expect(okEvent.properties["State"] as? String == "Success")
        #expect(okEvent.properties["Chat ID"] as? String == ConversationID.test(9).data.hexString())
        #expect(okEvent.properties["Chat"] as? String == "Private Group")

        // Retrying the key step does not re-emit Group: Created.
        let retry = await Analytics.recordingSendsAsync {
            do {
                _ = try await model.create(using: creator)
            } catch {
                Issue.record(error)
            }
        }
        #expect(retry.isEmpty)

        let failingModel = privateModel()
        creator.nextStartPrivateChatError = ErrorStartChat.rulesNotSatisfied
        let failure = await Analytics.recordingSendsAsync {
            _ = try? await failingModel.create(using: creator)
        }
        let failEvent = try failure.single
        #expect(failEvent.name == "Group: Created")
        #expect(failEvent.properties["State"] as? String == "Failure")
        #expect(failEvent.properties["Error"] as? String == "RulesNotSatisfied")
        #expect(failEvent.properties["Chat ID"] == nil)
        #expect(failEvent.properties["Chat"] as? String == "Private Group")
    }
}

private extension UIImage {
    /// A 16×16 fill, small enough that the encoder never has to downscale it.
    static func solid(_ color: UIColor) -> UIImage {
        UIGraphicsImageRenderer(size: CGSize(width: 16, height: 16)).image { context in
            color.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
        }
    }
}
