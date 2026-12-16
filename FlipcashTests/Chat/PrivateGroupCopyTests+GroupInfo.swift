//
//  PrivateGroupCopyTests+GroupInfo.swift
//  FlipcashTests
//

import Testing
@testable import Flipcash

/// The joined private Group Info's copy, kept beside the lobby copy's suite.
extension PrivateGroupCopyTests {

    @Test("The report item reads \"Report Group\" only for a joined private viewer")
    func reportTitle() {
        #expect(PrivateGroupCopy.reportTitle(isJoinedPrivate: true) == "Report Group")
        #expect(PrivateGroupCopy.reportTitle(isJoinedPrivate: false) == "Report")
    }
}
