//
//  BetaFlags.swift
//  Code
//
//  Created by Dima Bart on 2021-03-25.
//

import Foundation
import SwiftUI
import FlipcashCore

/// Manages feature flags gated behind the beta access menu in Settings.
///
/// Access is unlocked by tapping the app version 9 times, which reveals the
/// "Beta Features" row. Each ``Option`` is persisted to `UserDefaults` via
/// `@Defaults` and survives app relaunches. An option marked
/// ``Option/isOnByDefault`` starts on, once, for a user who has never chosen.
///
/// Read flags from anywhere with `BetaFlags.shared.hasEnabled(.vibrateOnScan)`.
/// In SwiftUI views, inject via `@Environment(BetaFlags.self)`.
@Observable
class BetaFlags {

    static let shared = BetaFlags()
    private(set) var options: Set<Option> = []
    private(set) var accessGranted: Bool = false

    /// The developer's choice for Coinbase availability, or `nil` to follow the server. Kept apart
    /// from ``options`` because it is a tri-state: "on" and "off" both override the account's
    /// `hasCoinbase`, and "unset" defers to it.
    private(set) var coinbaseOverride: Bool?

    // Stored as raw strings, not as `Option`: decoding a `Set<Option>` fails
    // whole when it holds a case that has since been removed, silently resetting
    // every other flag with it.
    @ObservationIgnored @Defaults(.betaFlags) private var storedOptions: Set<String>?
    @ObservationIgnored @Defaults(.coinbaseOverride) private var storedCoinbaseOverride: Bool?
    @ObservationIgnored @SecureString(.betaFlagsEnabled) private var storedAccessGranted: String?

    // The options whose `isOnByDefault` has already been applied. Kept apart
    // from `storedOptions` so that "never offered" and "turned off" stay
    // distinguishable: without it a default-on flag would switch itself back on
    // at every launch.
    @ObservationIgnored @Defaults(.appliedBetaFlagDefaults) private var appliedDefaults: Set<String>?

    // Each account's staff value as this device last had it from the server,
    // keyed by user ID. Read once into memory, since the shell's gate asks on
    // every render.
    @ObservationIgnored @Defaults(.lastKnownStaff) private var storedLastKnownStaff: [String: Bool]?
    @ObservationIgnored private var lastKnownStaff: [String: Bool] = [:]

    // MARK: - Init -

    // Internal rather than private: `shared` is the app's one instance, but the
    // launch sequence — read stored, apply defaults, apply overrides — is only
    // verifiable by constructing an instance per simulated launch.
    init() {
        readStoredOptions()
        coinbaseOverride = storedCoinbaseOverride
        applyDefaults()
        readAccessGranted()
        lastKnownStaff = storedLastKnownStaff ?? [:]
    }
    
    /// Returns `true` when the given beta flag is currently active.
    ///
    /// A `.shipped` option reports on for everyone regardless of what is stored,
    /// so a rollout needs no call-site edits and no user can opt back out.
    func hasEnabled(_ option: Option) -> Bool {
        if option.availability == .shipped { return true }
        return options.contains(option)
    }
    
    /// Whether the Beta Features screen has anything to show — the public
    /// flags everyone gets, plus the developer-only section once the version
    /// easter egg unlocks access. False means the screen draws its empty state.
    var hasVisibleOptions: Bool {
        accessGranted || Option.allCases.contains { $0.availability == .publicBeta }
    }

    /// Whether the account switcher is reachable — the Settings row and the
    /// You-tab long press share this gate, so the two never disagree.
    var canSwitchAccounts: Bool { accessGranted }

    /// Whether Settings shows the Account Info row.
    var canViewAccountInfo: Bool { accessGranted }

    /// Whether this person gets the staff-only flags: staff, or anyone on a
    /// device unlocked with the version easter egg.
    static func hasStaffAccess(isStaff: Bool, accessGranted: Bool) -> Bool {
        isStaff || accessGranted
    }

    /// The developer flags the Beta Features screen lists. An unlocked device
    /// gets all of them; staff on a device that is not unlocked get only the
    /// ones in ``Option/staffOptions``; everyone else gets none.
    static func developerOptions(isStaff: Bool, accessGranted: Bool) -> [Option] {
        Option.allCases.filter { option in
            guard option.availability == .developer else { return false }
            if accessGranted { return true }
            return isStaff && Option.staffOptions.contains(option)
        }
    }

    /// The staff value the Labs screen reads: the server's once it has arrived,
    /// else the one this device last had for the account, else not staff. The
    /// server's value can land after the first frame, and reading it alone
    /// showed a staff account the wrong toggles first, then switched.
    static func staffStanding(live: Bool?, lastKnown: Bool?) -> Bool {
        live ?? lastKnown ?? false
    }

    /// `stored` with `userID`'s entry set to `live`, including to false.
    /// Unchanged while `live` is nil, so a launch that has not heard from the
    /// server yet keeps what it knew.
    static func recordingStaffStanding(
        _ live: Bool?,
        for userID: UserID,
        in stored: [String: Bool]
    ) -> [String: Bool] {
        guard let live else { return stored }
        var updated = stored
        updated[userID.uuidString] = live
        return updated
    }

    /// ``staffStanding(live:lastKnown:)`` with this device's stored value for
    /// `userID`.
    func staffStanding(live: Bool?, userID: UserID) -> Bool {
        Self.staffStanding(live: live, lastKnown: lastKnownStaff[userID.uuidString])
    }

    /// Keeps `live` as `userID`'s last known staff value for the next launch.
    func recordStaffStanding(_ live: Bool?, for userID: UserID) {
        let updated = Self.recordingStaffStanding(live, for: userID, in: lastKnownStaff)
        guard updated != lastKnownStaff else { return }
        lastKnownStaff = updated
        storedLastKnownStaff = updated
    }

    /// Enables or disables a beta flag and persists the change to disk.
    func set(_ option: Option, enabled: Bool) {
        if enabled {
            options.insert(option)
        } else {
            options.remove(option)
        }
        writeToCache()
    }
    
    /// Sets the Coinbase override, or clears it with `nil` so availability follows the server again.
    func setCoinbaseOverride(_ value: Bool?) {
        coinbaseOverride = value
        storedCoinbaseOverride = value
    }

    /// Drops the developer's Coinbase choice so availability follows the server again. Called on
    /// sign-out, when the Beta Features screen is relocked, and by the "Follow server" row.
    func clearCoinbaseOverride() {
        setCoinbaseOverride(nil)
    }

    /// What the Enable Coinbase toggle shows: the override when set, else what the server says.
    static func coinbaseToggleValue(override: Bool?, serverHasCoinbase: Bool) -> Bool {
        override ?? serverHasCoinbase
    }

    /// A `Binding` for the Enable Coinbase toggle. Flipping it writes an explicit override either
    /// way, so the toggle never silently snaps back to the server's value.
    func coinbaseBinding(serverHasCoinbase: Bool) -> Binding<Bool> {
        Binding { [weak self] in
            Self.coinbaseToggleValue(override: self?.coinbaseOverride, serverHasCoinbase: serverHasCoinbase)
        } set: { [weak self] enabled in
            self?.setCoinbaseOverride(enabled)
        }
    }

    /// Resets every flag, then enables each option named in the
    /// `--beta-flags=<comma-separated rawValues>` launch argument.
    func applyLaunchArgumentOverrides() {
        applyLaunchArgumentOverrides(arguments: CommandLine.arguments)
    }

    /// Resets every flag, then enables each option named by a `--beta-flags=`
    /// argument in `arguments`, and forgets which default-on options have been
    /// offered so that a launch without the argument gets them back. In debug
    /// builds, `--beta-access-granted` also grants the developer unlock for this
    /// launch.
    ///
    /// The whole set is replaced rather than merged, so a run can name the exact
    /// flags it wants and test a default-on feature in its off state.
    func applyLaunchArgumentOverrides(arguments: [String]) {
        let prefix = "--beta-flags="
        let enabled = arguments
            .first { $0.hasPrefix(prefix) }?
            .dropFirst(prefix.count)
            .split(separator: ",")
            .compactMap { Option(rawValue: String($0)) }

        options = Set(enabled ?? [])
        setCoinbaseOverride(nil)

        // Clearing `options` above is an override, not a user turning the
        // default-on flags off, so the record of the offer goes with it. Left
        // behind, it tells `applyDefaults()` those flags were already offered
        // and they stay off for the life of the install — one UI test run, which
        // takes this path whether or not it names a flag, strips them for good.
        appliedDefaults = nil

        writeToCache()

        #if DEBUG
        // The developer unlock is tapped in Settings, out of reach of a UI test that starts on the
        // intro screen. Granted for this launch only: the keychain value is not written.
        if arguments.contains(Self.accessGrantedArgument) {
            accessGranted = true
        }
        #endif
    }

    #if DEBUG
    /// Launch argument that grants the developer unlock for one launch.
    static let accessGrantedArgument = "--beta-access-granted"
    #endif

    /// Toggles whether the beta features section is visible in Settings.
    /// Controlled by the 9-tap easter egg on the app version label.
    func setAccessGranted(_ granted: Bool) {
        if granted {
            storedAccessGranted = "granted"
        } else {
            storedAccessGranted = nil
        }
        accessGranted = granted
        // The override is a developer tool. Once the unlock goes away it must not keep steering
        // availability with no toggle left to undo it.
        if !granted { clearCoinbaseOverride() }
    }
    
    /// Creates a two-way `Binding` for use in SwiftUI toggle controls.
    func bindingFor(option: Option) -> Binding<Bool> {
        Binding { [weak self] in
            self?.options.contains(option) ?? false
            
        } set: { [weak self] enabled in
            self?.set(option, enabled: enabled)
        }
    }
    
    /// Turns on each default-on option the user has not been offered yet, and
    /// records the offer.
    ///
    /// Runs per option rather than once overall, so a flag added in a later
    /// release still starts on for a user who already has flags stored.
    private func applyDefaults() {
        var applied = appliedDefaults ?? []
        let pending = Option.allCases.filter { $0.isOnByDefault && !applied.contains($0.rawValue) }
        guard !pending.isEmpty else { return }

        for option in pending {
            options.insert(option)
            applied.insert(option.rawValue)
        }

        appliedDefaults = applied
        writeToCache()
    }

    // MARK: - Cache -
    
    private func writeToCache() {
        self.storedOptions = Set(options.map(\.rawValue))
    }
    
    private func readAccessGranted() {
        if let _ = storedAccessGranted {
            accessGranted = true
        } else {
            accessGranted = false
        }
    }
    
    private func readStoredOptions() {
        if let stored = storedOptions {
            self.options = Set(stored.compactMap(Option.init(rawValue:)))
            // A removed option, such as the old `enableCoinbase` on/off flag, is dropped here and
            // from the store, so the person falls back to the new default (follow the server)
            // instead of being forced on.
            if options.count != stored.count { writeToCache() }
        }
    }
}

// MARK: - Option -

extension BetaFlags {
    enum Option: String, Hashable, Equatable, Codable, CaseIterable, Identifiable {

        case vibrateOnScan
        case chatCashBill
        case leftAlignedTabBar
        case shortNotificationsCardCadence
        case treatAccessKeyBackupAsFunded
        case currencySettingsRows

        var id: String {
            localizedTitle
        }

        var localizedTitle: String {
            switch self {
            case .vibrateOnScan:
                return "Vibrate on scan"
            case .chatCashBill:
                return "Chat Cash Bill"
            case .leftAlignedTabBar:
                return "Left-Aligned Tab Bar"
            case .shortNotificationsCardCadence:
                return "Short Notifications Card Cadence"
            case .treatAccessKeyBackupAsFunded:
                return "Treat Access Key Backup as Funded"
            case .currencySettingsRows:
                return "Currencies in Settings"
            }
        }

        var localizedDescription: String {
            switch self {
            case .vibrateOnScan:
                return "If enabled, the device will vibrate to indicate that the camera has registered the code on the bill"
            case .chatCashBill:
                return "Show the bill when someone sends you cash in the chat you have open."
            case .leftAlignedTabBar:
                return "If enabled, the Groups and Money tab bar is a small bar at the left edge instead of the center."
            case .shortNotificationsCardCadence:
                return "If enabled, the Notifications are off card waits 3 minutes after a denial and 7 minutes after a dismissal, instead of 3 and 7 days."
            case .treatAccessKeyBackupAsFunded:
                return "When enabled, the Access Key backup prompt counts this account as funded, so it can be checked without a balance."
            case .currencySettingsRows:
                return "If enabled, Settings lists Create Your Own Currency and Currency Leaderboard, which otherwise open only from the Currencies screen."
            }
        }

        /// Which Settings surface exposes this flag's toggle.
        var availability: Availability {
            switch self {
            case .vibrateOnScan:  return .developer
            case .chatCashBill:   return .publicBeta
            case .leftAlignedTabBar: return .developer
            case .shortNotificationsCardCadence: return .developer
            case .treatAccessKeyBackupAsFunded: return .developer
            case .currencySettingsRows: return .developer
            }
        }

        /// Whether the flag starts on for a user who has never chosen — a feature
        /// that ships on but keeps its off switch while it settles.
        var isOnByDefault: Bool {
            switch self {
            case .vibrateOnScan:  return false
            case .chatCashBill:   return true
            case .leftAlignedTabBar: return false
            case .shortNotificationsCardCadence: return false
            case .treatAccessKeyBackupAsFunded: return false
            case .currencySettingsRows: return false
            }
        }

        /// Developer flags that staff see without unlocking the device, since
        /// their gate is the account rather than the easter egg.
        static let staffOptions: Set<Option> = [.leftAlignedTabBar]
    }

    /// The Enable Coinbase toggle's copy. It is not an ``Option``: its value is the
    /// ``BetaFlags/coinbaseOverride`` tri-state, not membership in a set.
    static let coinbaseTitle = "Enable Coinbase"
    static let coinbaseDescription = "Shows what the server says about Coinbase onramp for this account. Turn it off to test the flows people outside the US see, or on to force Coinbase on regardless of region."

    /// Where a beta flag's toggle appears in Settings.
    enum Availability {
        /// The hidden developer "Beta Flags" screen, unlocked by the 9-tap easter egg.
        case developer
        /// The public "Advanced ▸ Beta Features" screen, visible to every user.
        case publicBeta
        /// Shipped to everyone: forced on by ``BetaFlags/hasEnabled(_:)`` and
        /// listed nowhere, since there is no longer a choice to offer. The case
        /// stays until its branches are torn out of the call sites.
        case shipped
    }
}

extension BetaFlags {
    static let mock = BetaFlags()
}

extension BetaFlags {
    /// ``staffStanding(live:userID:)`` for the signed-in account. The shell,
    /// the wallet layout and the flag's toggle all read this, so they never
    /// disagree for a pass.
    func staffStanding(of session: Session) -> Bool {
        staffStanding(live: session.userFlags?.isStaff, userID: session.userID)
    }
}
