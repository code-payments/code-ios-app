import Testing
@testable import FlipcashCore

@Suite("Network")
struct NetworkTests {

    @Test("Mainnet's core server is the production endpoint")
    func core_mainNet_returnsProductionEndpoint() {
        #expect(Network.mainNet.core == .init(host: "fc-v2.api.flipcash-infra.net", port: 443))
    }

    @Test("Mainnet's payments server is the production endpoint")
    func payments_mainNet_returnsProductionEndpoint() {
        #expect(Network.mainNet.payments == .init(host: "ocp-v2.api.flipcash-infra.net", port: 443))
    }

    @Test("The offline network has no servers")
    func offline_hasNoServers() {
        #expect(Network.offline.core == nil)
        #expect(Network.offline.payments == nil)
    }
}
