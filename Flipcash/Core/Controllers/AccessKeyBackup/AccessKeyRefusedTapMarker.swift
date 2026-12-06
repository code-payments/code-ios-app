//
//  AccessKeyRefusedTapMarker.swift
//  Flipcash
//

import Foundation
import FlipcashCore

/// Remembers, for one account, that a Save tap on the backup prompt was refused Photos access, so
/// the write can follow without a tap when access is granted in Settings (spec A4 step 5).
///
/// It outlives the process because iOS terminates the app when its Photos setting changes.
struct AccessKeyRefusedTapMarker {

    private let owner: PublicKey
    private let defaults: UserDefaults

    /// Creates the marker for `owner`'s prompt.
    init(owner: PublicKey, defaults: UserDefaults = .standard) {
        self.owner = owner
        self.defaults = defaults
    }

    /// Whether `owner` has a refused Save tap still waiting on Photos access.
    var isSet: Bool {
        defaults.string(forKey: Self.key) == owner.base58
    }

    /// Sets or clears the marker for `owner`.
    func set(_ isSet: Bool) {
        if isSet {
            defaults.set(owner.base58, forKey: Self.key)
        } else {
            defaults.removeObject(forKey: Self.key)
        }
    }

    /// Clears the marker for every account, as logout does.
    static func clear(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: key)
    }

    private static let key = DefaultsKey.accessKeyRefusedPhotosTap.rawValue
}
