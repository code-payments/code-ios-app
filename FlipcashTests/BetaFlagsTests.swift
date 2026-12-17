//
//  BetaFlagsTests.swift
//  FlipcashTests
//

import Testing
@testable import Flipcash

/// The options that ship on for a user who has never chosen. Derived rather than
/// listed so the suite keeps covering whatever is currently default-on.
///
/// File-scope because ``needsADefaultOnOption`` reads it from a trait, which is
/// evaluated outside the suite's instance scope.
@MainActor private let defaultOnOptions = BetaFlags.Option.allCases.filter(\.isOnByDefault)

/// Gates the tests that need a flag to be default-on. Nothing is, at the moment,
/// so they skip rather than fail or pass over an empty set — and they come back
/// the next time a flag ships that way.
///
/// The async `.enabled` form rather than `.enabled(if:)`: `Option` is `@MainActor`
/// under the project's default isolation, and only the async condition can await it.
private let needsADefaultOnOption = ConditionTrait.enabled("No flag ships on by default") {
    !(await defaultOnOptions.isEmpty)
}

// `.serialized` because every test drives the real `@Defaults`-backed store in
// `UserDefaults.standard` (see ContactSyncControllerTests for the same
// constraint), and constructs `BetaFlags` per simulated launch to exercise the
// read → apply defaults → apply overrides sequence the app runs at startup.
@Suite("BetaFlags", .serialized)
@MainActor
struct BetaFlagsTests {

    /// Clears both persisted keys, so each test starts from a fresh install.
    init() {
        var storedOptions = Defaults<Set<String>>(.betaFlags)
        var appliedDefaults = Defaults<Set<String>>(.appliedBetaFlagDefaults)
        var storedCoinbase = Defaults<Bool>(.coinbaseOverride)
        storedOptions.wrappedValue = nil
        appliedDefaults.wrappedValue = nil
        storedCoinbase.wrappedValue = nil
    }

    @Test("A fresh install starts the default-on flags on", needsADefaultOnOption)
    func freshInstall_appliesDefaults() {
        let launch = BetaFlags()

        for option in defaultOnOptions {
            #expect(launch.hasEnabled(option), "\(option.rawValue) should start on")
        }
    }

    @Test("Chat Cash Bill is public, starts on, and stays off once the user turns it off")
    func chatCashBill_publicDefaultOnAndOffSticks() {
        #expect(BetaFlags.Option.chatCashBill.availability == .publicBeta)
        #expect(BetaFlags.Option.chatCashBill.isOnByDefault)
        #expect(BetaFlags.Option.chatCashBill.localizedTitle == "Chat Cash Bill")
        #expect(BetaFlags.Option.chatCashBill.localizedDescription == "Show the bill when someone sends you cash in an open chat")

        let first = BetaFlags()
        #expect(first.hasEnabled(.chatCashBill))

        first.set(.chatCashBill, enabled: false)

        let relaunch = BetaFlags()
        #expect(!relaunch.hasEnabled(.chatCashBill))
    }

    // MARK: - Stored names that are no longer options -

    @Test("A stored name that is no longer an option is dropped on load, and the options that remain are kept")
    func storedUnknownName_isDroppedOnLoad() {
        var storedOptions = Defaults<Set<String>>(.betaFlags)
        var appliedDefaults = Defaults<Set<String>>(.appliedBetaFlagDefaults)
        storedOptions.wrappedValue = ["groupMoneyUI", "vibrateOnScan"]
        appliedDefaults.wrappedValue = ["groupMoneyUI"]

        let launch = BetaFlags()

        #expect(launch.hasEnabled(.vibrateOnScan))
        #expect(launch.options.map(\.rawValue).contains("groupMoneyUI") == false)
    }

    @Test("The stale name leaves the store the next time the options are written")
    func storedUnknownName_leavesStoreOnNextWrite() {
        var storedOptions = Defaults<Set<String>>(.betaFlags)
        storedOptions.wrappedValue = ["groupMoneyUI", "vibrateOnScan"]

        BetaFlags().set(.vibrateOnScan, enabled: true)

        let stored = Defaults<Set<String>>(.betaFlags).wrappedValue ?? []
        #expect(stored.contains("vibrateOnScan"))
        #expect(!stored.contains("groupMoneyUI"))
    }

    @Test("The retired Group Money name is ignored as a launch argument")
    func launchArgumentWithRetiredName_isIgnored() {
        let launch = BetaFlags()

        launch.applyLaunchArgumentOverrides(arguments: ["--beta-flags=groupMoneyUI,vibrateOnScan"])

        #expect(launch.options == [.vibrateOnScan])
    }

    @Test("A launch can unlock Labs for the run without writing the unlock to the keychain")
    func launchUnlock_isNotPersisted() throws {
        try BetaFlags.withEveryOptionStored {
            let storedUnlock = BetaFlags().accessGranted
            let launch = BetaFlags()

            launch.applyLaunchArgumentOverrides(arguments: ["--beta-access-granted"])

            #expect(launch.accessGranted)
            #expect(BetaFlags().accessGranted == storedUnlock)
        }
    }

    // MARK: - Launch argument overrides -

    @Test("An override replaces the whole set, so a default-on flag can run off", needsADefaultOnOption)
    func override_replacesEntireSet() throws {
        let option = try #require(defaultOnOptions.first)
        let launch = BetaFlags()

        launch.applyLaunchArgumentOverrides(arguments: ["--beta-flags=vibrateOnScan"])

        #expect(launch.options == [.vibrateOnScan])
        #expect(!launch.hasEnabled(option))
    }

    @Test("An override with no argument clears every flag for that run")
    func overrideWithoutArgument_clearsEveryFlag() {
        let launch = BetaFlags()

        launch.applyLaunchArgumentOverrides(arguments: ["-ui-testing"])

        #expect(launch.options.isEmpty)
    }

    @Test("An override ignores names that are not options")
    func override_ignoresUnknownNames() {
        let launch = BetaFlags()

        launch.applyLaunchArgumentOverrides(arguments: ["--beta-flags=notAFlag,vibrateOnScan"])

        #expect(launch.options == [.vibrateOnScan])
    }

    // MARK: - Overrides do not outlive the run that set them -

    @Test("A named override leaves the default-on flags on for the next launch", needsADefaultOnOption)
    func override_thenPlainLaunch_restoresDefaults() {
        let overridden = BetaFlags()
        overridden.applyLaunchArgumentOverrides(arguments: ["--beta-flags=vibrateOnScan"])

        let next = BetaFlags()

        for option in defaultOnOptions {
            #expect(next.hasEnabled(option), "\(option.rawValue) should be offered again")
        }
    }

    @Test("A UI test run that names no flags leaves the next launch its defaults", needsADefaultOnOption)
    func overrideWithoutArgument_thenPlainLaunch_restoresDefaults() {
        // What every UI test launch does: AppDelegate calls this whenever
        // `isRunningUITests`, argument or not.
        let uiTestRun = BetaFlags()
        uiTestRun.applyLaunchArgumentOverrides(arguments: ["-ui-testing"])

        let next = BetaFlags()

        for option in defaultOnOptions {
            #expect(next.hasEnabled(option), "\(option.rawValue) should be offered again")
        }
    }

    // MARK: - A user's own choice still sticks -

    @Test("Turning a default-on flag off by hand survives a relaunch", needsADefaultOnOption)
    func userTurnsDefaultOnFlagOff_staysOffAcrossLaunches() throws {
        let option = try #require(defaultOnOptions.first)

        let first = BetaFlags()
        first.set(option, enabled: false)

        let second = BetaFlags()

        #expect(!second.hasEnabled(option), "A default-on flag must not switch itself back on")
    }

    @Test("Turning a default-off flag on by hand survives a relaunch")
    func userTurnsFlagOn_staysOnAcrossLaunches() {
        let first = BetaFlags()
        first.set(.vibrateOnScan, enabled: true)

        let second = BetaFlags()

        #expect(second.hasEnabled(.vibrateOnScan))
    }

    // MARK: - Enable Coinbase override -

    @Test("Unset, the onramp follows the server: on when the account has Coinbase, off when it doesn't")
    func coinbase_unsetFollowsServer() {
        #expect(Session.offersCoinbaseOnramp(coinbaseOverride: nil, userHasCoinbase: true))
        #expect(!Session.offersCoinbaseOnramp(coinbaseOverride: nil, userHasCoinbase: false))
        #expect(Session.onrampEligibility(coinbaseOverride: nil, userHasCoinbase: true, flagsResolved: true) == .offered)
        #expect(Session.onrampEligibility(coinbaseOverride: nil, userHasCoinbase: false, flagsResolved: true) == .off)
    }

    @Test("M15: unset, the onramp is loading, not off, until the account's flags have been read")
    func coinbase_unsetIsLoadingUntilFlagsResolve() {
        #expect(Session.onrampEligibility(coinbaseOverride: nil, userHasCoinbase: false, flagsResolved: false) == .loading)
        // A cached grant already says offered; waiting for the refresh changes nothing.
        #expect(Session.onrampEligibility(coinbaseOverride: nil, userHasCoinbase: true, flagsResolved: false) == .offered)
    }

    @Test("Override off hides the onramp even when the server grants Coinbase, at once")
    func coinbase_overrideOffBeatsServerTrue() {
        #expect(!Session.offersCoinbaseOnramp(coinbaseOverride: false, userHasCoinbase: true))
        #expect(Session.onrampEligibility(coinbaseOverride: false, userHasCoinbase: true, flagsResolved: true) == .off)
        #expect(Session.onrampEligibility(coinbaseOverride: false, userHasCoinbase: true, flagsResolved: false) == .off)
    }

    @Test("Override on offers the onramp when the server says no, at once")
    func coinbase_overrideOnBeatsServerFalse() {
        #expect(Session.offersCoinbaseOnramp(coinbaseOverride: true, userHasCoinbase: false))
        #expect(Session.onrampEligibility(coinbaseOverride: true, userHasCoinbase: false, flagsResolved: true) == .offered)
        #expect(Session.onrampEligibility(coinbaseOverride: true, userHasCoinbase: false, flagsResolved: false) == .offered)
    }

    @Test("The toggle shows the server value until the override is set, then the override")
    func coinbase_toggleValue() {
        #expect(BetaFlags.coinbaseToggleValue(override: nil, serverHasCoinbase: true))
        #expect(!BetaFlags.coinbaseToggleValue(override: nil, serverHasCoinbase: false))
        #expect(!BetaFlags.coinbaseToggleValue(override: false, serverHasCoinbase: true))
        #expect(BetaFlags.coinbaseToggleValue(override: true, serverHasCoinbase: false))
    }

    @Test("Flipping the toggle writes an explicit override either way, and it survives a relaunch")
    func coinbase_bindingWritesOverrideAndPersists() {
        let flags = BetaFlags()
        #expect(flags.coinbaseOverride == nil)

        // The US account's toggle starts on; flipping it off is an override, not a no-op.
        let binding = flags.coinbaseBinding(serverHasCoinbase: true)
        #expect(binding.wrappedValue)
        binding.wrappedValue = false
        #expect(flags.coinbaseOverride == false)
        #expect(!binding.wrappedValue)

        #expect(BetaFlags().coinbaseOverride == false)

        binding.wrappedValue = true
        #expect(flags.coinbaseOverride == true)
        #expect(BetaFlags().coinbaseOverride == true)
    }

    @Test("Resetting beta flags clears the override back to following the server")
    func coinbase_launchResetClearsOverride() {
        let flags = BetaFlags()
        flags.setCoinbaseOverride(false)

        flags.applyLaunchArgumentOverrides(arguments: ["-ui-testing"])

        #expect(flags.coinbaseOverride == nil)
        #expect(BetaFlags().coinbaseOverride == nil)
    }

    @Test("A stored enableCoinbase from the old on/off flag is dropped, so the account follows the server")
    func coinbase_staleStoredOptionIsDropped() {
        var storedOptions = Defaults<Set<String>>(.betaFlags)
        storedOptions.wrappedValue = ["enableCoinbase", "forceOnrampOff", "vibrateOnScan"]
        // Every default-on option counts as already offered, so `applyDefaults()` writes nothing
        // and the cleanup in `readStoredOptions()` is the only thing that can drop the stale values.
        var applied = Defaults<Set<String>>(.appliedBetaFlagDefaults)
        applied.wrappedValue = Set(BetaFlags.Option.allCases.map(\.rawValue))

        let flags = BetaFlags()

        #expect(flags.coinbaseOverride == nil)
        #expect(flags.hasEnabled(.vibrateOnScan))
        #expect(!Session.offersCoinbaseOnramp(coinbaseOverride: flags.coinbaseOverride, userHasCoinbase: false))
        // And the stale raw values are gone from disk, not only ignored.
        let onDisk = Defaults<Set<String>>(.betaFlags).wrappedValue ?? []
        #expect(onDisk.contains("vibrateOnScan"))
        #expect(!onDisk.contains("enableCoinbase"))
        #expect(!onDisk.contains("forceOnrampOff"))
    }

    @Test("clearCoinbaseOverride drops the override in memory and on disk")
    func coinbase_clearDropsOverride() {
        let flags = BetaFlags()
        flags.setCoinbaseOverride(true)

        flags.clearCoinbaseOverride()

        #expect(flags.coinbaseOverride == nil)
        #expect(BetaFlags().coinbaseOverride == nil)
    }

    @Test("Relocking the Beta Features screen clears the Coinbase override")
    func coinbase_relockClearsOverride() {
        let flags = BetaFlags()
        flags.setAccessGranted(true)
        flags.setCoinbaseOverride(false)

        flags.setAccessGranted(false)

        #expect(flags.coinbaseOverride == nil)
        #expect(BetaFlags().coinbaseOverride == nil)
    }

    @Test("Unlocking does not touch an existing override")
    func coinbase_unlockKeepsOverride() {
        let flags = BetaFlags()
        let hadAccess = flags.accessGranted
        defer { flags.setAccessGranted(hadAccess) }
        flags.setCoinbaseOverride(true)

        flags.setAccessGranted(true)

        #expect(flags.coinbaseOverride == true)
    }

    @Test("Account Info and Switch Accounts follow the tap unlock and nothing else")
    func accountGates_followUnlock() {
        let flags = BetaFlags()
        let hadAccess = flags.accessGranted
        defer { flags.setAccessGranted(hadAccess) }

        flags.setAccessGranted(false)
        #expect(!flags.canViewAccountInfo)
        #expect(!flags.canSwitchAccounts)

        flags.setAccessGranted(true)
        #expect(flags.canViewAccountInfo)
        #expect(flags.canSwitchAccounts)
    }

    @Test("After a reset the toggle and availability return to the server value")
    func coinbase_resetReturnsToServer() {
        let flags = BetaFlags()
        flags.setCoinbaseOverride(false)
        #expect(!Session.offersCoinbaseOnramp(coinbaseOverride: flags.coinbaseOverride, userHasCoinbase: true))

        flags.clearCoinbaseOverride()

        for server in [true, false] {
            #expect(flags.coinbaseBinding(serverHasCoinbase: server).wrappedValue == server)
            #expect(Session.offersCoinbaseOnramp(coinbaseOverride: flags.coinbaseOverride, userHasCoinbase: server) == server)
            #expect(Session.onrampEligibility(coinbaseOverride: flags.coinbaseOverride, userHasCoinbase: server, flagsResolved: true) == (server ? .offered : .off))
        }
    }
}
