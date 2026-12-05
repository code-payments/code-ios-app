//
//  GroupMoneyOnboardingSpecTests.swift
//  FlipcashTests
//
//  New-account onboarding: Create registers the account, then
//  phone number, code, email (linked without a code), name, home. Neither the access key screen
//  nor the notification permission step is shown. Frames 2-03 to 2-06. Numbered by the decision table's rules;
//  written before the implementation, so each test pins an outcome rather than a mechanism.
//

import Foundation
import Testing
import UserNotifications
import FlipcashCore
import FlipcashUI
@testable import Flipcash

@MainActor
@Suite("Group Money onboarding spec", .serialized)
struct GroupMoneyOnboardingSpecTests {

    nonisolated fileprivate static let userID = UUID(uuidString: "00000000-0000-0000-0000-0000000000C1")!

    // MARK: - Harness -

    /// Answers the registration's server calls without a server, and records them.
    @MainActor
    private final class Remote {
        var registered: [PublicKey] = []
        var loggedIn: [PublicKey] = []
        var created: [PublicKey] = []
        var registerError: Error?
        var registerDelay: Duration = .zero

        func install(on authenticator: SessionAuthenticator) {
            authenticator.remote = AccountRemote(
                register: { [self] owner in
                    if registerDelay > .zero { try await Task.sleep(for: registerDelay) }
                    if let registerError { throw registerError }
                    registered.append(owner.publicKey)
                    return GroupMoneyOnboardingSpecTests.userID
                },
                login: { [self] owner in
                    loggedIn.append(owner.publicKey)
                    return GroupMoneyOnboardingSpecTests.userID
                },
                createPrimaryAccounts: { [self] cluster in
                    created.append(cluster.authority.keyPair.publicKey)
                }
            )
        }
    }

    @MainActor
    private final class Finished {
        var accounts: [InitializedAccount] = []
    }

    @MainActor
    private struct Harness {
        let container: Container
        let remote: Remote
        let finished: Finished
        let viewModel: OnboardingViewModel

        /// The owner the Create tap registered, if any.
        var registeredOwner: PublicKey? { remote.registered.first }

        /// Leaves no account or onboarding marker behind for the next test.
        func cleanUp() {
            for owner in remote.registered {
                OnboardingProgress.setCompleted(true, owner: owner)
                OnboardingProgress.setStartedInGroupMoney(false, owner: owner)
            }
            container.accountManager.nukeForUITesting()
        }
    }

    private struct RegistrationFailed: Error {}

    private func makeHarness(
        push: UNAuthorizationStatus = .notDetermined
    ) -> Harness {
        let container = Container()
        let remote = Remote()
        remote.install(on: container.sessionAuthenticator)
        let finished = Finished()
        let viewModel = OnboardingViewModel(
            container: container,
            pushStatus: { push },
            hasDisplayName: { _ in false },
            finishLogin: { finished.accounts.append($0) }
        )
        return Harness(container: container, remote: remote, finished: finished, viewModel: viewModel)
    }

    /// Taps Create and waits for whatever the tap started.
    private func tapCreate(_ harness: Harness) async {
        harness.viewModel.createAccountAction()
        await harness.viewModel.accountCreation?.value
    }

    /// Drives the flow from a registered account to the name step, the way the screens do.
    private func passPhoneAndEmail(_ harness: Harness) async throws {
        let phone = try #require(harness.viewModel.phoneViewModel)
        phone.onCodeRequested?()
        phone.onVerified?()
        let email = try #require(harness.viewModel.emailViewModel)
        email.onComplete?()
    }

    private func waitUntil(_ condition: () -> Bool) async {
        for _ in 0..<200 where !condition() {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    // MARK: - 1. Flow -

    @Test("1.1 Create registers the account and goes straight to the phone number")
    func createRegistersAndShowsPhone() async {
        let harness = makeHarness()
        defer { harness.cleanUp() }

        await tapCreate(harness)

        #expect(harness.remote.registered.count == 1)
        #expect(harness.viewModel.path == [.enterPhoneNumber])
        #expect(harness.viewModel.isGroupMoneyFlow)
    }

    @Test("1.2 phone, code, email, name, then home; never the access key or notification permission")
    func stepOrder() async throws {
        let harness = makeHarness(push: .notDetermined)
        defer { harness.cleanUp() }
        await tapCreate(harness)

        let phone = try #require(harness.viewModel.phoneViewModel)
        phone.onCodeRequested?()
        #expect(harness.viewModel.path == [.enterPhoneNumber, .confirmPhoneNumberCode])

        phone.onVerified?()
        #expect(harness.viewModel.path == [.enterPhoneNumber, .confirmPhoneNumberCode, .email])

        let email = try #require(harness.viewModel.emailViewModel)
        email.onComplete?()
        #expect(harness.viewModel.path == [.enterPhoneNumber, .confirmPhoneNumberCode, .email, .displayName])

        let name = try #require(harness.viewModel.nameViewModel)
        name.onComplete?()
        await waitUntil { !harness.finished.accounts.isEmpty || harness.viewModel.path.last == .pushNotifications }

        let owner = try #require(harness.registeredOwner)
        #expect(harness.finished.accounts.map(\.keyAccount.ownerPublicKey) == [owner])
        #expect(OnboardingProgress.isCompleted(owner: owner))
        #expect(harness.viewModel.path == [.enterPhoneNumber, .confirmPhoneNumberCode, .email, .displayName])
        #expect(!harness.viewModel.path.contains(.accessKey))
    }

    @Test("1.3 notifications already decided: the name step finishes onboarding and logs in")
    func pushDecided_logsIn() async throws {
        let harness = makeHarness(push: .authorized)
        defer { harness.cleanUp() }
        await tapCreate(harness)
        try await passPhoneAndEmail(harness)

        try #require(harness.viewModel.nameViewModel).onComplete?()
        await waitUntil { !harness.finished.accounts.isEmpty }

        let owner = try #require(harness.registeredOwner)
        #expect(harness.finished.accounts.map(\.keyAccount.ownerPublicKey) == [owner])
        #expect(OnboardingProgress.isCompleted(owner: owner))
    }

    @Test("1.7 a resumed account that did not start in Group Money keeps today's name words and notification step")
    func resumedAccountKeepsPushStep() async throws {
        let harness = makeHarness(push: .notDetermined)
        defer { harness.cleanUp() }

        await harness.viewModel.resumeOnboarding(with: Self.resumedAccount)
        #expect(harness.viewModel.path == [.displayName])
        #expect(harness.viewModel.nameCopy == .standard)
        #expect(!harness.viewModel.keepsNavigationBarRow(for: .displayName))

        try #require(harness.viewModel.nameViewModel).onComplete?()
        await waitUntil { harness.viewModel.path.last == .pushNotifications }

        #expect(harness.viewModel.path == [.displayName, .pushNotifications])
        #expect(harness.finished.accounts.isEmpty)
    }

    @Test("1.8 after a failed Create, a Log In keeps today's name words and notification step")
    func failedCreateThenLogIn_keepsPushStep() async throws {
        let harness = makeHarness(push: .notDetermined)
        defer { harness.cleanUp() }
        harness.remote.registerError = RegistrationFailed()
        await tapCreate(harness)

        await harness.viewModel.resumeOnboarding(with: Self.resumedAccount)
        #expect(harness.viewModel.nameCopy == .standard)

        try #require(harness.viewModel.nameViewModel).onComplete?()
        await waitUntil { harness.viewModel.path.last == .pushNotifications || !harness.finished.accounts.isEmpty }

        #expect(harness.viewModel.path == [.displayName, .pushNotifications])
        #expect(harness.finished.accounts.isEmpty)
    }

    @Test("1.9 a sign-up resumes after a relaunch in the Group Money name step, with no notification step")
    func groupMoneyStart_relaunchResumesInGroupMoneySteps() async throws {
        let created = makeHarness()
        defer { created.cleanUp() }
        await tapCreate(created)
        try await passPhoneAndEmail(created)
        #expect(created.viewModel.path.last == .displayName)
        let owner = try #require(created.registeredOwner)

        // Killed on the name step. The relaunch finds the account current and unfinished, and
        // starts a new flow. The account is read first: a test Container clears the keychain.
        #expect(OnboardingProgress.launchRoute(for: owner) == .resumeOnboarding)
        let account = try Self.storedAccount(in: created)
        let relaunched = makeHarness(push: .notDetermined)
        await relaunched.viewModel.resumeOnboarding(with: account)

        #expect(relaunched.viewModel.path == [.displayName])
        #expect(relaunched.viewModel.nameCopy == .groupMoney)
        #expect(relaunched.viewModel.keepsNavigationBarRow(for: .displayName))

        try #require(relaunched.viewModel.nameViewModel).onComplete?()
        await waitUntil { !relaunched.finished.accounts.isEmpty || relaunched.viewModel.path.last == .pushNotifications }

        #expect(relaunched.finished.accounts.map(\.keyAccount.ownerPublicKey) == [owner])
        #expect(relaunched.viewModel.path == [.displayName])
        #expect(OnboardingProgress.isCompleted(owner: owner))
        #expect(!OnboardingProgress.startedInGroupMoney(owner: owner))
    }

    /// An account already signed in when onboarding resumes: a relaunch or an interactive login.
    private static var resumedAccount: InitializedAccount {
        InitializedAccount(keyAccount: .mock, userID: userID)
    }

    /// The current account as a relaunch reads it back from storage.
    private static func storedAccount(in harness: Harness) throws -> InitializedAccount {
        let stored = try #require(harness.container.accountManager.fetchCurrentUserAccount())
        return InitializedAccount(keyAccount: stored.keyAccount, userID: stored.userID)
    }

    @Test("1.5 a failed registration stays on the intro with an error")
    func registrationFails_staysOnIntro() async {
        let harness = makeHarness()
        defer { harness.cleanUp() }
        harness.remote.registerError = RegistrationFailed()

        await tapCreate(harness)

        #expect(harness.viewModel.path.isEmpty)
        #expect(harness.viewModel.introDialogItem?.title == "Something Went Wrong")
        #expect(harness.viewModel.phoneViewModel == nil)
        #expect(harness.container.accountManager.fetchCurrentUserAccount() == nil)
        let owner = DerivedKey.derive(using: .primary(), mnemonic: harness.viewModel.inflightMnemonic).keyPair.publicKey
        #expect(!OnboardingProgress.startedInGroupMoney(owner: owner))
    }

    @Test("1.6 while the account registers, Create and Log In do nothing")
    func tapsDuringRegistrationIgnored() async {
        let harness = makeHarness()
        defer { harness.cleanUp() }
        harness.remote.registerDelay = .milliseconds(200)

        harness.viewModel.createAccountAction()
        let first = harness.viewModel.accountCreation
        harness.viewModel.createAccountAction()
        harness.viewModel.loginAction()

        #expect(harness.viewModel.path.isEmpty)
        await first?.value
        await harness.viewModel.accountCreation?.value

        #expect(harness.remote.registered.count == 1)
        #expect(harness.viewModel.path == [.enterPhoneNumber])
    }

    // MARK: - 3. Account -

    @Test("3.1 after Create the account is registered, current, and stored")
    func accountStoredAfterCreate() async throws {
        let harness = makeHarness()
        defer { harness.cleanUp() }
        await tapCreate(harness)
        let owner = try #require(harness.registeredOwner)

        #expect(StoredAccountState(container: harness.container, owner: owner) == StoredAccountState(
            isCurrent: true,
            userID: Self.userID,
            storedOwners: 1,
            isStored: true,
            onboardingCompleted: false,
            accountsCreated: true
        ))
        #expect(harness.remote.created == [owner])
    }

    /// What the device holds for a just-registered account, independent of which owner it is.
    private struct StoredAccountState: Equatable {
        var isCurrent: Bool
        var userID: UserID?
        var storedOwners: Int
        var isStored: Bool
        var onboardingCompleted: Bool
        var accountsCreated: Bool

        init(isCurrent: Bool, userID: UserID?, storedOwners: Int, isStored: Bool, onboardingCompleted: Bool, accountsCreated: Bool) {
            self.isCurrent = isCurrent
            self.userID = userID
            self.storedOwners = storedOwners
            self.isStored = isStored
            self.onboardingCompleted = onboardingCompleted
            self.accountsCreated = accountsCreated
        }

        @MainActor
        init(container: Container, owner: PublicKey) {
            let current = container.accountManager.fetchCurrentUserAccount()
            let stored = container.accountManager.fetchActiveHistorical()
            self.isCurrent = current?.keyAccount.ownerPublicKey == owner
            self.userID = current?.userID
            self.storedOwners = stored.count
            self.isStored = stored.contains { $0.account.ownerPublicKey == owner }
            self.onboardingCompleted = OnboardingProgress.isCompleted(owner: owner)
            self.accountsCreated = true
        }
    }

    // MARK: - 4. Phone and code -

    @Test("4.1 the phone steps verify the registered account's number")
    func phone_ownerIsRegisteredAccount() async throws {
        let harness = makeHarness()
        defer { harness.cleanUp() }
        await tapCreate(harness)

        let phone = try #require(harness.viewModel.phoneViewModel)
        #expect(phone.owner.publicKey == harness.registeredOwner)
    }

    @Test("4.2 no back from phone entry; back from the code step returns to phone entry")
    func phone_backButtons() async {
        let harness = makeHarness()
        defer { harness.cleanUp() }
        await tapCreate(harness)

        #expect(harness.viewModel.hidesBackButton(for: .enterPhoneNumber))
        #expect(!harness.viewModel.hidesBackButton(for: .confirmPhoneNumberCode))
    }

    @Test("4.3 the on-ramp's phone screens keep today's words")
    func phoneCopy_standardUnchanged() {
        let copy = PhoneVerificationCopy.standard
        #expect(copy.entryHeader == nil)
        #expect(copy.entryFieldLabel == nil)
        #expect(copy.entryHint == "Please enter your phone number to continue")
        #expect(copy.codeHeader(phone: "+1 (202) 555-0148", digits: 6) == nil)
        #expect(copy.codeExplanation == "An SMS message was sent to your phone number with a verification code. Please enter the verification code above.")
        #expect(copy.resendTitle == "Didn't get an SMS? Resend")
        #expect(copy.codeButtonTitle == "Confirm")
    }

    @Test("4.4 the onboarding phone screens use the frames' words")
    func phoneCopy_onboarding() {
        let copy = PhoneVerificationCopy.onboarding
        #expect(copy.entryHeader == StepHeaderText(title: "Your phone number", subtitle: "Enter your phone number to create your account."))
        #expect(copy.entryFieldLabel == "Phone number")
        #expect(copy.entryHint == "We'll text you a verification code.")
        #expect(copy.codeHeader(phone: "+1 (202) 555-0148", digits: 6) == StepHeaderText(
            title: "Enter verification code",
            subtitle: "Enter the 6-digit code we sent to +1 (202) 555-0148."
        ))
        #expect(copy.codeExplanation == "This confirms that this number belongs to you.")
        #expect(copy.resendTitle == "Resend code")
    }

    @Test("4.6 the onboarding code screen keeps its button, titled Next as on the other steps")
    func phoneCopy_onboardingCodeButton() {
        // Frame 2-04 draws no button. It stays because it carries the loading state while the
        // code is checked, and Android keeps it too, titled Next.
        #expect(PhoneVerificationCopy.onboarding.codeButtonTitle == "Next")
    }

    @Test("4.7 phone, code, email and name keep the navigation bar's row, so their titles sit at one height")
    func stepsKeepNavigationBarRow() async {
        let harness = makeHarness()
        defer { harness.cleanUp() }
        await tapCreate(harness)

        // Only the code step has a back button; without the row the other three titles sit higher.
        for step: OnboardingPath in [.enterPhoneNumber, .confirmPhoneNumberCode, .email, .displayName] {
            #expect(harness.viewModel.keepsNavigationBarRow(for: step), "\(step)")
        }
    }

    // MARK: - 5. Email -

    @Test("5.1 the email step links the registered account's address")
    func email_ownerIsRegisteredAccount() async throws {
        let harness = makeHarness()
        defer { harness.cleanUp() }
        await tapCreate(harness)
        let phone = try #require(harness.viewModel.phoneViewModel)
        phone.onCodeRequested?()
        phone.onVerified?()

        let email = try #require(harness.viewModel.emailViewModel)
        #expect(email.owner.publicKey == harness.registeredOwner)
    }

    @Test("5.2 an address that is not an email cannot be submitted and calls nothing")
    func email_invalidNotSubmitted() async {
        let links = LinkRecorder()
        let viewModel = OnboardingEmailViewModel(owner: KeyAccount.mock.owner, link: links.link)
        viewModel.enteredEmail = "not an email"

        viewModel.submit()
        await viewModel.submission?.value

        #expect(!viewModel.canSubmit)
        #expect(links.emails.isEmpty)
    }

    @Test("5.3 a valid address is linked without a code, then the flow moves on")
    func email_linksAndCompletes() async {
        let links = LinkRecorder()
        let owner = KeyAccount.mock.owner
        let viewModel = OnboardingEmailViewModel(owner: owner, link: links.link)
        var completed = 0
        viewModel.onComplete = { completed += 1 }
        let unverifiedBefore = CoinbaseOrderEmail.unverifiedEmail
        viewModel.enteredEmail = "  joe@example.com "

        #expect(viewModel.canSubmit)
        viewModel.submit()
        await viewModel.submission?.value

        #expect(links.emails == ["joe@example.com"])
        #expect(links.owners == [owner.publicKey])
        #expect(completed == 1)
        #expect(CoinbaseOrderEmail.unverifiedEmail == unverifiedBefore, "the on-ramp's local address is not touched")
    }

    @Test("5.4 a rejected address reads as an invalid email and stays on the step", arguments: [
        (ErrorLinkUnverifiedEmail.rejected, "Invalid Email"),
        (ErrorLinkUnverifiedEmail.denied, "Something Went Wrong"),
        (ErrorLinkUnverifiedEmail.transportFailure, "Something Went Wrong"),
        (ErrorLinkUnverifiedEmail.unknown, "Something Went Wrong"),
    ])
    func email_failureStays(error: ErrorLinkUnverifiedEmail, title: String) async {
        let links = LinkRecorder()
        links.error = error
        let viewModel = OnboardingEmailViewModel(owner: KeyAccount.mock.owner, link: links.link)
        var completed = 0
        viewModel.onComplete = { completed += 1 }
        viewModel.enteredEmail = "joe@example.com"

        viewModel.submit()
        await viewModel.submission?.value

        #expect(links.emails == ["joe@example.com"])
        #expect(viewModel.dialogItem?.title == title)
        #expect(completed == 0)
        #expect(viewModel.buttonState == .normal)
    }

    @MainActor
    private final class LinkRecorder {
        var emails: [String] = []
        var owners: [PublicKey] = []
        var error: Error?

        func link(_ email: String, _ owner: KeyPair) async throws {
            emails.append(email)
            owners.append(owner.publicKey)
            if let error { throw error }
        }
    }

    // MARK: - 7. Name -

    @Test("7.1 the name step is last, with the frame's words")
    func name_groupMoneyCopy() async throws {
        let harness = makeHarness()
        defer { harness.cleanUp() }
        await tapCreate(harness)
        try await passPhoneAndEmail(harness)

        #expect(harness.viewModel.path.last == .displayName)
        #expect(harness.viewModel.nameViewModel != nil)
        #expect(harness.viewModel.nameCopy == .groupMoney)
        #expect(OnboardingNameCopy.groupMoney.title == "Your name")
        #expect(OnboardingNameCopy.groupMoney.hint == "This is how you'll appear in your groups.")
    }

    // MARK: - 8. Log In -

    @Test("8.1 Log In goes to login as today and registers nothing")
    func login_unchanged() {
        let harness = makeHarness()
        defer { harness.cleanUp() }

        harness.viewModel.loginAction()

        #expect(harness.viewModel.path == [.login])
        #expect(harness.remote.registered.isEmpty)
    }

    // MARK: - 9. Resume (accepted gap) -

    /// Accepted for this beta: resume knows only name and push, so a new account that quits
    /// during phone or email relaunches into the name step and skips them.
    @Test("9.1 quitting before the name step relaunches into the name step, skipping phone and email")
    func resume_skipsPhoneAndEmail() async throws {
        let harness = makeHarness()
        defer { harness.cleanUp() }
        await tapCreate(harness)
        let owner = try #require(harness.registeredOwner)
        #expect(OnboardingProgress.launchRoute(for: owner) == .resumeOnboarding)

        let relaunch = OnboardingViewModel(
            container: harness.container,
            pushStatus: { .notDetermined },
            hasDisplayName: { _ in false },
            finishLogin: { _ in }
        )
        let account = InitializedAccount(
            keyAccount: try #require(harness.container.accountManager.fetchCurrentUserAccount()).keyAccount,
            userID: Self.userID
        )
        await relaunch.resumeOnboarding(with: account)

        #expect(relaunch.path == [.displayName])
    }
}
