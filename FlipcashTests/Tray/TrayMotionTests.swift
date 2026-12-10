//
//  TrayMotionTests.swift
//  FlipcashTests
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Testing
@testable import FlipcashUI

@Suite("Tray motion physics")
struct TrayMotionTests {

    /// The system sheet's present and dismiss spring, as measured on its presentation animation.
    static let systemSheet = (mass: 3.0, stiffness: 1000.0, damping: 500.0)

    @Test("The hand-off keeps the system sheet's natural frequency, without its overshoot or creep")
    func handOffMatchesSystemSheetFrequency() {
        let spring = TrayMotion.sheetHandOff
        let systemStiffnessPerMass = Self.systemSheet.stiffness / Self.systemSheet.mass
        #expect(abs(spring.stiffness - systemStiffnessPerMass) < 1)
        #expect(spring.dampingRatio == 1)
    }

    @Test("The outgoing tray slides off before its swipe's success hold would run its completion")
    @MainActor
    func handOffBeatsSwipeSuccessHold() {
        // The swap tears down the outgoing swipe, cancelling a completion that would close the new tray.
        #expect(TrayMotion.sheetHandOff.duration < SwipeMetrics.successHold)
    }
}
