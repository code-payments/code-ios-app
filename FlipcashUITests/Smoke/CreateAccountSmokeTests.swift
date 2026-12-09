//
//  CreateAccountSmokeTests.swift
//  FlipcashUITests
//

import XCTest

final class CreateAccountSmokeTests: BaseUITestCase {

    // MARK: - Tests

    /// Create registers the account, then phone, email and display name follow.
    /// The Access Key backup is no longer an onboarding step; it prompts once money
    /// arrives.
    func testCreateAccount_phoneEmailAndName_reachesMainScreen() {
        completeOnboardingFromIntro()

        assertMainScreenReached(
            "Expected to reach the main screen after account creation"
        )
        XCTAssertTrue(
            app.tabBars.buttons["Groups"].firstMatch.isSelected,
            "Expected Groups to be the selected tab after onboarding"
        )
    }
}
