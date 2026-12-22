//
//  Defaults.swift
//  Code
//
//  Created by Dima Bart on 2021-03-16.
//

import Foundation

enum DefaultsKey: String {
    case wasLoggedIn = "com.flipcash.state.wasLoggedIn"
    case launchCount = "com.flipcash.state.launchCount"
    case onboardingCompleted = "com.flipcash.state.onboardingCompleted"
    case onboardingGroupMoney = "com.flipcash.state.onboardingGroupMoney"

    case cameraAutoStartDisabled = "com.flipcash.camera.autoStartDisabled"

    case balanceCurrency    = "com.flipcash.currency.balanceCurrency"
    case recentCurrencies   = "com.flipcash.currency.recentCurrencies"
    case localCurrencyAdded = "com.flipcash.currency.localCurrencyAdded"

    case storedTokenMint = "com.flipcash.token.storedTokenMint"
    case storedTokenMintUserPicked = "com.flipcash.token.storedTokenMintUserPicked"

    case onrampUnverifiedEmail = "com.flipcash.onramp.unverifiedEmail"

    case betaFlags = "com.flipcash.betaFlags"
    case appliedBetaFlagDefaults = "com.flipcash.betaFlags.appliedDefaults"
    case coinbaseOverride = "com.flipcash.betaFlags.coinbaseOverride"
    case lastKnownStaff = "com.flipcash.betaFlags.lastKnownStaff"

    case contactsConnected = "com.flipcash.contacts.connected"

    case trustedWebsites = "com.flipcash.links.trustedWebsites"

    case updateCheckResult = "com.flipcash.update.checkResult"
    case updateToastShownVersion = "com.flipcash.update.toastShownVersion"
    case installChannel = "com.flipcash.update.installChannel"
    case latestTestFlightBuild = "com.flipcash.update.latestTestFlightBuild"

    case firstMessagePushAskDone = "com.flipcash.push.firstMessageAskDone"
    case pushDeniedAt = "com.flipcash.push.deniedAt"
    case pushBarDismissedAt = "com.flipcash.push.barDismissedAt"

    case accessKeyRefusedPhotosTap = "com.flipcash.accessKey.refusedPhotosTap"

    case appearanceTheme = "com.flipcash.appearanceTheme"
}

private let defaultsEncoder = JSONEncoder()
private let defaultsDecoder = JSONDecoder()

/// `Defaults<T>` is a Sendable property wrapper around `UserDefaults.standard`.
/// Static-var holders that use `@Defaults(...)` are concurrency-safe ONLY when
/// the holder is `@MainActor`-isolated — typically inherited via the
/// app target's `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor`. Adding
/// `nonisolated` to such holders is a regression: it would expose the
/// static var as global mutable state under Swift 6 strict-concurrency.
@propertyWrapper
struct Defaults<T>: Sendable where T: Codable & Sendable {

    var wrappedValue: T? {
        get {
            decode(UserDefaults.standard.data(forKey: key.rawValue))
        }
        set {
            #if DEBUG
            if processShadowedKeys.contains(key.rawValue) {
                Self.setShadow(encode(newValue), for: key)
                return
            }
            #endif
            if let newValue = encode(newValue) {
                UserDefaults.standard.setValue(newValue, forKey: key.rawValue)
            } else {
                UserDefaults.standard.removeObject(forKey: key.rawValue)
            }
        }
    }

    private let key: DefaultsKey

    // MARK: - Init -

    init(_ key: DefaultsKey) {
        self.key = key
    }

    // MARK: - Codable -

    private func encode(_ value: T?) -> Data? {
        guard let value = value else {
            return nil
        }

        return try? defaultsEncoder.encode(value)
    }

    private func decode(_ data: Data?) -> T? {
        guard let data = data else {
            return nil
        }

        return try? defaultsDecoder.decode(T.self, from: data)
    }
}

#if DEBUG
private var processShadowedKeys: Set<String> = []

extension Defaults {
    /// Makes `key` read `value` until the process exits, and keeps every later write of `key` in
    /// this process, so the stored defaults keep what they held.
    static func shadowForProcess(_ key: DefaultsKey, with value: T) {
        processShadowedKeys.insert(key.rawValue)
        setShadow(try? defaultsEncoder.encode(value), for: key)
    }

    /// Ends ``shadowForProcess(_:with:)`` for `key`: reads and writes reach the stored defaults again.
    static func endProcessShadow(_ key: DefaultsKey) {
        processShadowedKeys.remove(key.rawValue)
        setShadow(nil, for: key)
    }

    private static func setShadow(_ data: Data?, for key: DefaultsKey) {
        // The argument domain also holds the launch's `-key value` pairs, so merge rather than replace.
        var arguments = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        arguments[key.rawValue] = data
        UserDefaults.standard.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
    }
}
#endif
