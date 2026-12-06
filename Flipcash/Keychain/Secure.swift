//
//  Secure.swift
//  Code
//
//  Created by Dima Bart on 2021-02-11.
//

import Foundation
import FlipcashCore

enum SecureKey: String {
    case historicalAccounts = "com.flipcash.account.list"
    case currentUserAccount = "com.flipcash.account.userAccount"
    case betaFlagsEnabled   = "com.flipcash.betaFlags.enabled"
    case accessKeyBackups   = "com.flipcash.account.accessKeyBackups"

    case connectedWalletSession = "com.flipcash.wallet.connectedSession"
}

@propertyWrapper
struct SecureString {
    
    var wrappedValue: String? {
        get {
            return Keychain.string(for: key.rawValue)
        }
        set {
            if let newValue = newValue {
                Keychain.set(newValue, for: key.rawValue)
            } else {
                Keychain.delete(key.rawValue)
            }
        }
    }
    
    private let key: SecureKey
    
    init(_ key: SecureKey) {
        self.key = key
    }
}

@propertyWrapper
struct SecureCodable<T> where T: Codable {

    var wrappedValue: T? {
        get {
            if sharedGroup {
                // Read from the shared access group first, then fall back to
                // the legacy groupless item. The fallback is the zero-logout
                // guarantee: an existing user whose owner key predates the
                // shared group still authenticates on upgrade.
                let group = Keychain.sharedAccessGroup
                if let group, let data = Keychain.data(for: key.rawValue, accessGroup: group) {
                    return decode(data)
                }
                return decode(Keychain.data(for: key.rawValue))
            } else {
                return decode(Keychain.data(for: key.rawValue))
            }
        }
        set {
            let group = sharedGroup ? Keychain.sharedAccessGroup : nil
            if let newValue = encode(newValue) {
                Keychain.set(newValue, for: key.rawValue, useSynchronization: sync, accessGroup: group)
            } else {
                // Delete the legacy groupless copy first, then the shared one. If logout is
                // interrupted between them, the surviving shared item is the canonical one (the
                // getter reads shared before falling back to legacy), so the account can't resurrect
                // from a stale legacy item. With no group, the delete below is already groupless.
                if group != nil {
                    Keychain.delete(key.rawValue)
                }
                Keychain.delete(key.rawValue, accessGroup: group)
            }
        }
    }

    /// The stored value can't be read back, which says nothing about whether one exists.
    struct ReadFailure: Error {}

    /// Reads the value as the getter does, returning nil for no item and throwing when the read
    /// failed or the stored item doesn't decode.
    func load() throws -> T? {
        if sharedGroup, let group = Keychain.sharedAccessGroup {
            switch Keychain.read(key.rawValue, accessGroup: group) {
            case .found(let data): return try decodeOrThrow(data)
            case .failed: throw ReadFailure()
            case .notFound: break
            }
        }
        switch Keychain.read(key.rawValue) {
        case .found(let data): return try decodeOrThrow(data)
        case .notFound: return nil
        case .failed: throw ReadFailure()
        }
    }

    private func decodeOrThrow(_ data: Data) throws -> T {
        guard let value = decode(data) else { throw ReadFailure() }
        return value
    }

    /// Writes `value` as the setter does, returning whether the Keychain stored it.
    func store(_ value: T) -> Bool {
        guard let data = encode(value) else { return false }
        let group = sharedGroup ? Keychain.sharedAccessGroup : nil
        return Keychain.set(data, for: key.rawValue, useSynchronization: sync, accessGroup: group)
    }

    private let key: SecureKey
    private let sync: Bool
    private let sharedGroup: Bool

    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    // MARK: - Init -

    init(_ key: SecureKey, sync: Bool = false, sharedGroup: Bool = false) {
        self.key = key
        self.sync = sync
        self.sharedGroup = sharedGroup
    }
    
    // MARK: - Codable -
    
    private func encode(_ value: T?) -> Data? {
        guard let value = value else {
            return nil
        }
        
        return try? encoder.encode(value)
    }
    
    private func decode(_ data: Data?) -> T? {
        guard let data = data else {
            return nil
        }
        
        return try? decoder.decode(T.self, from: data)
    }
}
