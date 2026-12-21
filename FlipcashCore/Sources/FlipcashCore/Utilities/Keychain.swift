//
//  Keychain.swift
//  Code
//
//  Created by Dima Bart on 2021-03-12.
//

import Foundation
import Security

private let logger = Logger(label: "flipcash.keychain")

public class Keychain {
    
    // MARK: - Init -
    
    public init() {}
    
    // MARK: - Setters -
    
    @discardableResult
    public static func set(_ string: String, for key: String) -> Bool {
        set(Data(string.utf8), for: key)
    }
    
    @discardableResult
    public static func set(_ data: Data, for key: String, useSynchronization: Bool = false, accessGroup: String? = nil) -> Bool {
        #if DEBUG
        if let store = processMemory {
            return store.set(data, for: key)
        }
        #endif

        var query = Query(
            .service("Flipcash (\(key))"),
            .account(key),
            .class(.genericPassword),
            .value(data),
            .isSynchronizable(useSynchronization ? .true : .false)
        )
        if let accessGroup {
            query.insert(.accessGroup(accessGroup))
            query.insert(.accessible(.afterFirstUnlock))
        }

        // Keychain will reject any insert queries for
        // duplicate items. We have to delete before
        // inserting any potential duplicates.
        delete(key, accessGroup: accessGroup)

        return addItem(query: query)
    }

    // MARK: - Getters -

    public static func string(for key: String) -> String? {
        if let data = data(for: key) {
            return String(data: data, encoding: .utf8)
        }
        return nil
    }

    public static func data(for key: String, accessGroup: String? = nil) -> Data? {
        switch read(key, accessGroup: accessGroup) {
        case .found(let data): data
        case .notFound, .failed: nil
        }
    }

    /// What a Keychain read found: the item's data, no item, or a failure that says nothing about the item.
    public enum ReadResult: Sendable {
        case found(Data)
        case notFound
        case failed
    }

    /// Reads `key`'s item, telling a missing item apart from a failed read.
    public static func read(_ key: String, accessGroup: String? = nil) -> ReadResult {
        #if DEBUG
        if let store = processMemory {
            return store.read(key)
        }
        #endif

        var query = Query(
            .account(key),
            .matchLimit(.one),
            .class(.genericPassword),
            .isSynchronizable(.any),
            .shouldReturnData(true)
        )
        if let accessGroup {
            query.insert(.accessGroup(accessGroup))
        }

        return copyMatching(query: query)
    }

    // MARK: - Delete -

    @discardableResult
    public static func delete(_ key: String, accessGroup: String? = nil) -> Bool {
        #if DEBUG
        if let store = processMemory {
            return store.delete(key)
        }
        #endif

        var query = Query(
            .account(key),
            .class(.genericPassword),
            .isSynchronizable(.any)
        )
        if let accessGroup {
            query.insert(.accessGroup(accessGroup))
        }

        return SecItemDelete(query.dictionary) == noErr
    }

    #if DEBUG
    // MARK: - Process Memory -

    /// Items kept in process memory in place of the keychain. Nothing is written to disk or
    /// synced, so the items are gone when the process exits.
    ///
    /// Items are keyed by key alone: the access group and the sync flag are ignored, so an
    /// item written with a group is read back without one, like a groupless keychain read.
    public final class MemoryStore: @unchecked Sendable {

        private let lock = NSLock()
        private var items: [String: Data] = [:]

        public init() {}

        /// Stores `data` under `key`, replacing any item there. Always succeeds.
        @discardableResult
        public func set(_ data: Data, for key: String) -> Bool {
            lock.withLock { items[key] = data }
            return true
        }

        /// The item under `key`, or ``ReadResult/notFound``. Never fails.
        public func read(_ key: String) -> ReadResult {
            lock.withLock { items[key].map(ReadResult.found) ?? .notFound }
        }

        /// Removes the item under `key`. False when there was none, as `SecItemDelete` reports.
        @discardableResult
        public func delete(_ key: String) -> Bool {
            lock.withLock { items.removeValue(forKey: key) != nil }
        }
    }

    private static let processMemoryLock = NSLock()
    nonisolated(unsafe) private static var _processMemory: MemoryStore?

    private static var processMemory: MemoryStore? {
        processMemoryLock.withLock { _processMemory }
    }

    /// True once ``useProcessMemory()`` has run: every later read, write and delete stays in
    /// this process.
    public static var usesProcessMemory: Bool {
        processMemory != nil
    }

    /// Sends every later `set`, `read` and `delete` to an empty ``MemoryStore`` for the rest of
    /// the process, so nothing the app stores reaches the device keychain or iCloud. Call it
    /// before anything reads the keychain. There is no way back.
    public static func useProcessMemory() {
        processMemoryLock.withLock {
            if _processMemory == nil {
                _processMemory = MemoryStore()
            }
        }
    }
    #endif

    // MARK: - Shared Access Group -

    /// The team-prefixed shared keychain access group
    /// (`"<teamPrefix>.com.flipcash.shared"`), or `nil` if the team prefix
    /// can't be resolved at runtime. Stores the owner key where a notification
    /// extension in the same access group can read it.
    public static var sharedAccessGroup: String? {
        sharedAccessGroupLock.lock()
        defer { sharedAccessGroupLock.unlock() }

        if let cached = cachedSharedAccessGroup {
            return cached
        }

        let resolved = resolveTeamPrefix().map { "\($0).com.flipcash.shared" }
        cachedSharedAccessGroup = .some(resolved)
        return resolved
    }

    private static let sharedAccessGroupLock = NSLock()
    /// `nil` until first resolved; then `.some(value)`, where the inner value is the group or `nil`
    /// when the team prefix couldn't be resolved.
    nonisolated(unsafe) private static var cachedSharedAccessGroup: String??

    /// Resolves the app's keychain access-group prefix (the team identifier
    /// prefix) by adding a throwaway generic-password item with no explicit
    /// access group, reading back its `kSecAttrAccessGroup` attribute, and
    /// taking the first dot-separated component. The probe item is deleted.
    private static func resolveTeamPrefix() -> String? {
        let probeKey = "com.flipcash.keychain.teamPrefixProbe"
        let probeQuery = Query(
            .service("Flipcash (\(probeKey))"),
            .account(probeKey),
            .class(.genericPassword),
            .accessible(.afterFirstUnlock),
            .value(Data([0x00]))
        )

        SecItemDelete(probeQuery.dictionary)
        guard SecItemAdd(probeQuery.dictionary, nil) == errSecSuccess else {
            logger.warning("Failed to add keychain probe item for team prefix")
            return nil
        }

        defer {
            SecItemDelete(probeQuery.dictionary)
        }

        let readQuery = Query(
            .account(probeKey),
            .class(.genericPassword),
            .matchLimit(.one),
            .shouldReturnAttributes(true)
        )

        var result: AnyObject?
        guard
            SecItemCopyMatching(readQuery.dictionary, &result) == errSecSuccess,
            let attributes = result as? [String: Any],
            let accessGroup = attributes[kSecAttrAccessGroup as String] as? String,
            let prefix = accessGroup.split(separator: ".").first
        else {
            logger.warning("Failed to read keychain access group for team prefix")
            return nil
        }

        return String(prefix)
    }

    // MARK: - Security -

    private static func copyMatching(query: Query) -> ReadResult {
        var result: AnyObject?
        let status = SecItemCopyMatching(query.dictionary, &result)
        if status == errSecSuccess {
            logger.debug("Accessed keychain item", metadata: [
                "account": "\(query.account ?? "nil")",
                "accessGroup": "\(query.accessGroup ?? "nil")"
            ])
            guard let data = result as? Data else { return .failed }
            return .found(data)
        } else if status == errSecItemNotFound {
            return .notFound
        } else {
            if let error = SecCopyErrorMessageString(status, nil) {
                logger.warning("Keychain fetch error", metadata: [
                    "status": "\(status)",
                    "error": "\(error as String)"
                ])
            }
            return .failed
        }
    }
    
    private static func addItem(query: Query) -> Bool {
        let status = SecItemAdd(query.dictionary, nil)
        if status != errSecSuccess {
            if let error = SecCopyErrorMessageString(status, nil) {
                logger.error("Failed to save keychain item", metadata: [
                    "account": "\(query.account ?? "nil")",
                    "status": "\(status)",
                    "error": "\(error as String)"
                ])
            }
        }
        
        return status == errSecSuccess
    }
}

// MARK: - Query -

extension Keychain {
    struct Query {
        
        private var attributes: [Attribute]
        
        var dictionary: CFDictionary {
            Set(attributes).query as CFDictionary
        }
        
        var account: String? {
            for attribute in attributes {
                if case .account(let account) = attribute {
                    return account
                }
            }
            return nil
        }
        
        var accessGroup: String? {
            for attribute in attributes {
                if case .accessGroup(let group) = attribute {
                    return group
                }
            }
            return nil
        }
        
        init(_ attributes: Attribute...) {
            self.attributes = attributes
        }
        
        mutating func insert(_ attributes: Attribute...) {
            self.attributes.append(contentsOf: attributes)
        }
        
        mutating func remove(_ attribute: Attribute) {
            if let index = attributes.firstIndex(of: attribute) {
                attributes.remove(at: index)
            }
        }
    }
}

// MARK: - Attribute -

extension Keychain {
    enum Attribute: Hashable {
        
        case `class`(Class)
        case service(String)
        case account(String)
        case accessible(Accessible)
        case accessGroup(String)
        case accessControl(Accessible, SecAccessControlCreateFlags)
        case matchLimit(MatchLimit)
        case shouldReturnReferences(Bool)
        case shouldReturnAttributes(Bool)
        case shouldReturnData(Bool)
        case isSynchronizable(Ternary)
        case value(Data)
        
        var key: String {
            _key as String
        }
        
        private var _key: CFString {
            switch self {
            case .class:                          return kSecClass
            case .service:                        return kSecAttrService
            case .account:                        return kSecAttrAccount
            case .matchLimit:                     return kSecMatchLimit
            case .shouldReturnReferences:         return kSecReturnPersistentRef
            case .shouldReturnAttributes:         return kSecReturnAttributes
            case .shouldReturnData:               return kSecReturnData
            case .isSynchronizable:               return kSecAttrSynchronizable
            case .value:                          return kSecValueData
            case .accessible:                     return kSecAttrAccessible
            case .accessGroup:                    return kSecAttrAccessGroup
            case .accessControl:                  return kSecAttrAccessControl
            }
        }
        
        var value: Any? {
            switch self {
            case .class(let value):                          return value.rawValue
            case .service(let value):                        return value
            case .account(let value):                        return value
            case .matchLimit(let value):                     return value.rawValue
            case .shouldReturnReferences(let value):         return value.cfBool
            case .shouldReturnAttributes(let value):         return value.cfBool
            case .shouldReturnData(let value):               return value.cfBool
            case .isSynchronizable(let value):               return value.rawValue
            case .value(let value):                          return value
            case .accessible(let value):                     return value.rawValue
            case .accessGroup(let value):                    return value
            case .accessControl(let accessible, let flags):
                return SecAccessControlCreateWithFlags(nil, accessible.rawValue, flags, nil)!
            }
        }
    }
}

// MARK: - Accessible -

extension Keychain {
    enum Accessible: Hashable {
        
        case whenUnlocked
        case whenPasscodeSetThisDeviceOnly
        case whenUnlockedThisDeviceOnly
        case afterFirstUnlock
        case afterFirstUnlockThisDeviceOnly
        
        var rawValue: CFString {
            switch self {
            case .whenUnlocked:                   return kSecAttrAccessibleWhenUnlocked
            case .whenPasscodeSetThisDeviceOnly:  return kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly
            case .whenUnlockedThisDeviceOnly:     return kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            case .afterFirstUnlock:               return kSecAttrAccessibleAfterFirstUnlock
            case .afterFirstUnlockThisDeviceOnly: return kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            }
        }
    }
}

// MARK: - Match Limit -

extension Keychain.Attribute {
    enum MatchLimit: Hashable {
        
        case one
        case all
        
        var rawValue: CFString {
            switch self {
            case .one: return kSecMatchLimitOne
            case .all: return kSecMatchLimitAll
            }
        }
    }
}

// MARK: - Class -

extension Keychain.Attribute {
    enum Class: Hashable {
        
        case internetPassword
        case genericPassword
        case certificate
        case key
        case identity
        
        var rawValue: CFString {
            switch self {
            case .internetPassword: return kSecClassInternetPassword
            case .genericPassword:  return kSecClassGenericPassword
            case .certificate:      return kSecClassCertificate
            case .key:              return kSecClassKey
            case .identity:         return kSecClassIdentity
            }
        }
    }
}

// MARK: - Ternary -

extension Keychain.Attribute {
    enum Ternary {
        
        case `true`
        case `false`
        case any
        
        var rawValue: Any {
            switch self {
            case .true:  return true.cfBool
            case .false: return false.cfBool
            case .any:   return kSecAttrSynchronizableAny
            }
        }
    }
}

extension SecAccessControlCreateFlags: @retroactive Hashable {}

private extension Set where Element == Keychain.Attribute {
    var query: [String: Any] {
        var query: [String: Any] = [:]
        forEach {
            if let value = $0.value {
                query[$0.key] = value
            }
        }
        return query
    }
}

private extension Bool {
    var cfBool: CFBoolean {
        if self {
            return kCFBooleanTrue
        } else {
            return kCFBooleanFalse
        }
    }
}
