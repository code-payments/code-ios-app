//
//  AccessKeyRefusedTapMarkerTests.swift
//  FlipcashTests
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Foundation
import Testing
import FlipcashCore
@testable import Flipcash

/// Spec A4 step 5: the refused-tap marker that survives the relaunch iOS forces on a Photos change.
@Suite("Access Key refused-tap marker")
@MainActor
struct AccessKeyRefusedTapMarkerTests {

    private let defaults = UserDefaults(suiteName: "access-key-refused-tap-\(UUID())")!
    private let owner = PublicKey.generate()!
    private let otherOwner = PublicKey.generate()!

    @Test("A4 step 5: the marker survives a new instance for the same account")
    func survivesRelaunch() {
        AccessKeyRefusedTapMarker(owner: owner, defaults: defaults).set(true)
        #expect(AccessKeyRefusedTapMarker(owner: owner, defaults: defaults).isSet)
    }

    @Test("A4 step 5: another account does not see the marker")
    func scopedToOwner() {
        AccessKeyRefusedTapMarker(owner: owner, defaults: defaults).set(true)
        #expect(!AccessKeyRefusedTapMarker(owner: otherOwner, defaults: defaults).isSet)
    }

    @Test("A4 step 5: clearing for the account removes the marker")
    func clearsForOwner() {
        let marker = AccessKeyRefusedTapMarker(owner: owner, defaults: defaults)
        marker.set(true)
        marker.set(false)
        #expect(!marker.isSet)
    }

    @Test("A4 step 5: logout clears the marker")
    func logoutClears() {
        AccessKeyRefusedTapMarker(owner: owner, defaults: defaults).set(true)
        AccessKeyRefusedTapMarker.clear(defaults: defaults)
        #expect(!AccessKeyRefusedTapMarker(owner: owner, defaults: defaults).isSet)
    }
}
