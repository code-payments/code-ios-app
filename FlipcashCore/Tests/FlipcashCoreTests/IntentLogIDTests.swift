import Foundation
import Testing
@testable import FlipcashCore

@Suite("IntentLogID")
struct IntentLogIDTests {

    private let id = PublicKey.generate()!

    @Test("A sensitive intent ID logs only its last six characters throughout submission and settlement")
    func sensitiveMasksThroughSettlement() {
        let logID = IntentLogID(id: id, isSensitive: true)
        let expected = "…" + String(id.base58.suffix(6))

        #expect(logID.pending == expected)
        #expect(!logID.pending.contains(id.base58))
        #expect(logID.settled == expected)
        #expect(!logID.settled.contains(id.base58))
    }

    @Test("A normal intent ID logs in full before and after it settles")
    func normalLogsInFull() {
        let logID = IntentLogID(id: id, isSensitive: false)

        #expect(logID.pending == id.base58)
        #expect(logID.settled == id.base58)
    }
}
