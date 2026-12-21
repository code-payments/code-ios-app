//
//  AccountManager.swift
//  Code
//
//  Created by Dima Bart on 2022-03-02.
//

import UIKit
import FlipcashCore

private let logger = Logger(label: "flipcash.account-manager")

class AccountManager {
    
    enum SortCritieria {
        case creationDate
        case lastSeen
    }
    
    var accountCount: Int {
        Keychain.historicalAccounts?.count ?? 0
    }
    
    private var currentUserAccount: UserAccount? {
        get {
            Keychain.userAccount
        }
        set {
            Keychain.userAccount = newValue
        }
    }

    // MARK: - Init -

    init() {}

    func fetchHistorical(sortBy criteria: SortCritieria = .creationDate) -> [AccountDescription] {
        guard let map = Keychain.historicalAccounts else {
            return []
        }

        return Array(map.values).sorted { lhs, rhs in
            switch criteria {
            case .creationDate:
                lhs.creationDate > rhs.creationDate
            case .lastSeen:
                lhs.lastSeen > rhs.lastSeen
            }
        }
    }

    /// Historical accounts that haven't been soft-deleted via
    /// ``setDeleted(ownerPublicKey:deleted:)``. The canonical accessor for
    /// "accounts the user can still log into" — used by onboarding's account
    /// selection list and the auto-login fallback in ``SessionAuthenticator``.
    func fetchActiveHistorical(sortBy criteria: SortCritieria = .creationDate) -> [AccountDescription] {
        fetchHistorical(sortBy: criteria).filter { $0.deletionDate == nil }
    }

    func fetchCurrentUserAccount() -> UserAccount? {
        currentUserAccount
    }

    func set(keyAccount: KeyAccount, userID: UserID) {
        currentUserAccount = UserAccount(
            userID: userID,
            keyAccount: keyAccount
        )

        upsert(keyAccount: keyAccount, userID: userID)
    }
    
    /// - Parameter userID: the account's user ID, when the caller knows it. `nil` leaves any
    ///   ID already stored for this account in place, so re-seeing an account never clears it.
    func upsert(keyAccount: KeyAccount, userID: UserID? = nil) {
        let key = keyAccount.ownerPublicKey.base58
        
        let newDescription = AccountDescription(
            account: keyAccount,
            creationDate: Date(),
            userID: userID
        )
        
        if var historicalAccounts = Keychain.historicalAccounts {
            if var oldDescription = historicalAccounts[key] {
                logger.debug("Upsert historical account", metadata: ["owner": "\(oldDescription.account.ownerPublicKey)"])
                oldDescription.lastSeen = .now
                oldDescription.deletionDate = nil // Undelete
                if let userID {
                    oldDescription.userID = userID
                }
                historicalAccounts[key] = oldDescription
            } else {
                historicalAccounts[key] = newDescription
            }
            
            logger.debug("Storing private key in historical list.")
            Keychain.historicalAccounts = historicalAccounts

        } else {
            logger.debug("Storing private key in historical list. (first)")
            Keychain.historicalAccounts = [key: newDescription]
        }
    }
    
    /// Stores the account's username and display name from `profile` on its historical
    /// entry, so the account switcher can title a row for an account that isn't signed in,
    /// and fills in the entry's user ID from `profile` when none is stored yet.
    /// Does nothing when the account has no entry or the stored values already match.
    func cacheProfile(_ profile: Profile, ownerPublicKey: PublicKey) {
        let key = ownerPublicKey.base58
        guard
            var historicalAccounts = Keychain.historicalAccounts,
            var accountDescription = historicalAccounts[key]
        else {
            return
        }

        let backfillsUserID = accountDescription.userID == nil && profile.userID != nil

        guard
            accountDescription.username != profile.username ||
            accountDescription.displayName != profile.displayName ||
            backfillsUserID
        else {
            return
        }

        accountDescription.username = profile.username
        accountDescription.displayName = profile.displayName
        if backfillsUserID {
            accountDescription.userID = profile.userID
        }
        historicalAccounts[key] = accountDescription
        Keychain.historicalAccounts = historicalAccounts
    }

    func setDeleted(ownerPublicKey: PublicKey, deleted: Bool) {
        let key = ownerPublicKey.base58
        if
            var historicalAccounts = Keychain.historicalAccounts,
            var accountDescription = historicalAccounts[key]
        {
            if deleted {
                accountDescription.deletionDate = .now
            } else {
                accountDescription.deletionDate = nil
            }
            historicalAccounts[key] = accountDescription
            Keychain.historicalAccounts = historicalAccounts
        }
    }
    
    func resetForLogout() {
        currentUserAccount = nil
    }
    
    /// Clears all account data including historical accounts from keychain.
    /// - Warning: Only intended for UI testing. This permanently deletes
    /// all local account references — users who haven't backed up their
    /// Access Key will lose access to their funds.
    func nukeForUITesting() {
        resetForLogout()
        Keychain.historicalAccounts = nil

        let currencyKeys: [DefaultsKey] = [
            .balanceCurrency,
            .recentCurrencies,
            .localCurrencyAdded,
        ]
        for key in currencyKeys {
            UserDefaults.standard.removeObject(forKey: key.rawValue)
        }
    }
    
    static func fetchDescription(for publicKey: PublicKey) -> AccountDescription? {
        let key = publicKey.base58
        
        guard let accounts = Keychain.historicalAccounts else {
            return nil
        }
        
        return accounts[key]
    }

    /// The account's stored Access Key backup record; nil means nothing was ever written, which
    /// reads as backed up.
    static func accessKeyBackupRecord(for owner: PublicKey) -> AccessKeyBackupRecord? {
        Keychain.accessKeyBackups?[owner.base58]
    }

    /// Stores the account's Access Key backup record, returning false when the Keychain read or
    /// write failed. A `.backedUp` record is never replaced.
    @discardableResult
    static func setAccessKeyBackupRecord(_ record: AccessKeyBackupRecord, for owner: PublicKey) -> Bool {
        setAccessKeyBackupRecord(record, for: owner, read: Keychain.loadAccessKeyBackups, write: Keychain.storeAccessKeyBackups)
    }

    /// Merges `record` into every account's records from `read` and writes them through `write`,
    /// returning false when the read or the write failed. `read` returns nil for no records yet.
    static func setAccessKeyBackupRecord(
        _ record: AccessKeyBackupRecord,
        for owner: PublicKey,
        read: () throws -> [String: AccessKeyBackupRecord]?,
        write: ([String: AccessKeyBackupRecord]) -> Bool
    ) -> Bool {
        // A failed read would write the other accounts' records away; the caller keeps the record
        // in memory and retries.
        var records: [String: AccessKeyBackupRecord]
        do {
            records = try read() ?? [:]
        } catch {
            logger.warning("Access Key backup records unreadable; write deferred")
            return false
        }
        guard records[owner.base58] != .backedUp, records[owner.base58] != record else { return true }
        records[owner.base58] = record
        return write(records)
    }

    /// Drops the account's Access Key backup record, so the owner reads as backed up again.
    static func removeAccessKeyBackupRecord(for owner: PublicKey) {
        var records = Keychain.accessKeyBackups ?? [:]
        guard records.removeValue(forKey: owner.base58) != nil else { return }
        Keychain.accessKeyBackups = records
    }

    #if DEBUG
    /// Puts the account's record back to `.required`, past the never-replace rule, for device testing.
    static func debugResetAccessKeyBackupRecord(for owner: PublicKey) {
        var records = Keychain.accessKeyBackups ?? [:]
        records[owner.base58] = .required
        Keychain.accessKeyBackups = records
    }

    /// Removes the accounts a scripted UI-test run stored, and no others. See
    /// ``ScriptedSessionMarker/scrub(current:historical:)`` for which accounts go.
    static func removeScriptedAccounts(_ marker: ScriptedSessionMarker) {
        let current = Keychain.userAccount
        let historical = Keychain.historicalAccounts
        let kept = marker.scrub(current: current, historical: historical)
        if kept.current != current {
            Keychain.userAccount = kept.current
        }
        if kept.historical.map({ Set($0.keys) }) != historical.map({ Set($0.keys) }) {
            Keychain.historicalAccounts = kept.historical
        }
    }
    #endif
}

// MARK: - Keychain -

private extension Keychain {
    @SecureCodable(.currentUserAccount, sharedGroup: true)
    static var userAccount: UserAccount?

    @SecureCodable(.historicalAccounts, sync: true)
    static var historicalAccounts: [String: AccountDescription]?

    // Device-only, unlike `historicalAccounts`: a `false` carried to a new device by iCloud would
    // prompt an account that just logged in with its key. Apart from `userAccount`, which every
    // relaunch rebuilds from scratch.
    @SecureCodable(.accessKeyBackups)
    static var accessKeyBackups: [String: AccessKeyBackupRecord]?

    static func storeAccessKeyBackups(_ records: [String: AccessKeyBackupRecord]) -> Bool {
        _accessKeyBackups.store(records)
    }

    static func loadAccessKeyBackups() throws -> [String: AccessKeyBackupRecord]? {
        try _accessKeyBackups.load()
    }
}

/// Where the Access Key backup record lives, injectable so the coordinator can be tested.
protocol AccessKeyBackupStoring {
    /// The account's stored record, nil when none was written; throws when the store can't be read.
    func record(for owner: PublicKey) throws -> AccessKeyBackupRecord?
    /// Stores `record`, returning false when the write failed and should be retried.
    @discardableResult
    func setRecord(_ record: AccessKeyBackupRecord, for owner: PublicKey) -> Bool
}

/// The Keychain-backed store, through ``AccountManager``.
struct KeychainAccessKeyBackupStore: AccessKeyBackupStoring {
    func record(for owner: PublicKey) throws -> AccessKeyBackupRecord? {
        try Keychain.loadAccessKeyBackups()?[owner.base58]
    }

    @discardableResult
    func setRecord(_ record: AccessKeyBackupRecord, for owner: PublicKey) -> Bool {
        AccountManager.setAccessKeyBackupRecord(record, for: owner)
    }
}

// MARK: - Container -

struct AccountDescription: Codable, Hashable, Equatable, Sendable {
    
    let account: KeyAccount
    let creationDate: Date
    var deletionDate: Date?
    var lastSeen: Date

    /// The Flipcash user ID for this account. Storing it is what lets a relaunch rebuild a
    /// ``UserAccount`` locally instead of calling `login(owner:)` before the tabs can appear.
    /// `nil` on entries written before it was stored, and on mocks.
    var userID: UserID?

    /// The account's username as of its last profile fetch while signed in. `nil` when it
    /// has none, or on entries written before it was stored.
    var username: Username?

    /// The account's display name as of its last profile fetch while signed in. `nil` when
    /// it has none, or on entries written before it was stored.
    var displayName: String?

    /// The name the account switcher shows for this account.
    var title: String {
        Self.title(username: username, displayName: displayName, fallback: account.mnemonic.name)
    }

    /// Returns the username's handle if there is one, else a non-empty display name, else
    /// `fallback`. Android's switcher uses the same order.
    static func title(username: Username?, displayName: String?, fallback: String) -> String {
        if let username {
            return username.handle
        }
        if let displayName, !displayName.isEmpty {
            return displayName
        }
        return fallback
    }

    // MARK: - Init -
    
    fileprivate init(account: KeyAccount, creationDate: Date, deletionDate: Date? = nil, userID: UserID? = nil) {
        self.account = account
        self.creationDate = creationDate
        self.deletionDate = deletionDate
        self.lastSeen = .now
        self.userID = userID
    }
    
    // MARK: - Hashable & Equatable -
    
    func hash(into hasher: inout Hasher) {
        hasher.combine(account)
    }
    
    static func ==(lhs: AccountDescription, rhs: AccountDescription) -> Bool {
        lhs.account == rhs.account
    }
}

extension AccountDescription: CustomStringConvertible, CustomDebugStringConvertible {
    var description: String {
        "\(creationDate) - \(account.ownerPublicKey)"
    }
    
    var debugDescription: String {
        description
    }
}

extension AccountDescription {
    static func mockMany() -> [AccountDescription] {
        (0..<32).map { index in
            AccountDescription(
                account: createKeyAccount(),
                creationDate: .now.adding(days: -index)
            )
        }
    }
    
    private static func createKeyAccount() -> KeyAccount {
        let mnemonic = MnemonicPhrase.generate(.words12)
        let keyPair = KeyPair(mnemonic: mnemonic, path: .solana)
        let derivedKey = DerivedKey(path: .solana, keyPair: keyPair)
        return KeyAccount(
            mnemonic: mnemonic,
            derivedKey: derivedKey
        )
    }
}
