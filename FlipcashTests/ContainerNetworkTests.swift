//
//  ContainerNetworkTests.swift
//  FlipcashTests
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Testing
import FlipcashCore
@testable import Flipcash

@MainActor
@Suite("Unit-test host network")
struct ContainerNetworkTests {

    @Test("The unit-test host builds its clients on the offline network")
    func container_unitTestHost_isOffline() {
        let container = Container()

        #expect(Container.network == .offline)
        #expect(container.client.network == .offline)
        #expect(container.flipClient.network == .offline)
    }

    @Test("The mock clients are on the offline network")
    func mocks_areOffline() {
        #expect(Client.mock.network == .offline)
        #expect(FlipClient.mock.network == .offline)
    }
}
