//
//  ReceiveBillCatchUpVectorTests.swift
//  FlipcashTests
//

import Foundation
import Testing
import FlipcashCore
import FlipcashStore
@testable import Flipcash

/// `test-vectors/receive_bill_catch_up.json`. Synced copy: a failure is fixed in the canonical fixture
/// or in `ChatCashBill.Watch`, never by editing the copy here.
///
/// Each case drives `ChatCashBillController` through its screen, app and stream events, with a temp
/// `Database` as the store every write lands in, and compares the bills it presents.
@MainActor
@Suite("Receive bill catch-up vectors")
struct ReceiveBillCatchUpVectorTests {

    private final class BundleToken {}

    struct Fixture: Decodable {
        let cases: [Case]
    }

    struct Case: Decodable {
        struct Initial: Decodable {
            let flag: Bool?
            let stored: [Message]?
        }
        let name: String
        let initial: Initial?
        let steps: [Step]
        let expectedBills: [UInt64]
    }

    struct Message: Decodable {
        let id: UInt64
        let ts: Double
        let chat: String
        let kind: String
        let from: String
        let toSelf: Bool?
    }

    struct CatchUp: Decodable {
        let trigger: String
        let messages: [Message]
    }

    enum Step: Decodable {
        case open(String)
        case leave
        case background
        case foreground
        case ping(Double)
        case elapse(Double)
        case drop
        case sheet(Bool)
        case billDismissed
        case live(Message)
        case catchUp(CatchUp)
        case page([Message])
        case sideWrite([Message])

        private enum Key: String, CodingKey {
            case open, leave, background, foreground, ping, elapse, drop, sheet, billDismissed, live, catchUp, page, sideWrite
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: Key.self)
            guard container.allKeys.count == 1, let key = container.allKeys.first else {
                throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "a step has exactly one key"))
            }
            switch key {
            case .open:          self = .open(try container.decode(String.self, forKey: key))
            case .leave:         self = .leave
            case .background:    self = .background
            case .foreground:    self = .foreground
            case .ping:          self = .ping(try container.decode(Double.self, forKey: key))
            case .elapse:        self = .elapse(try container.decode(Double.self, forKey: key))
            case .drop:          self = .drop
            case .sheet:         self = .sheet(try container.decode(Bool.self, forKey: key))
            case .billDismissed: self = .billDismissed
            case .live:          self = .live(try container.decode(Message.self, forKey: key))
            case .catchUp:       self = .catchUp(try container.decode(CatchUp.self, forKey: key))
            case .page:          self = .page(try container.decode([Message].self, forKey: key))
            case .sideWrite:     self = .sideWrite(try container.decode([Message].self, forKey: key))
            }
        }
    }

    nonisolated private static func loadFixture() throws -> Fixture {
        let url = try #require(Bundle(for: BundleToken.self).url(forResource: "receive_bill_catch_up", withExtension: "json"))
        return try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))
    }

    /// The case names, or one name standing for a fixture that fails to load, so `runCase` reports
    /// the load error instead of running zero cases.
    nonisolated static let caseNames: [String] = {
        do {
            return try loadFixture().cases.map(\.name)
        } catch {
            return ["fixture did not load: \(error)"]
        }
    }()

    @Test("fixture holds the 41 canonical cases, each named once")
    func fixtureSize() throws {
        #expect(try Self.loadFixture().cases.count == 41)
        #expect(Self.caseNames.count == 41)
        #expect(Set(Self.caseNames).count == Self.caseNames.count)
    }

    @Test("case", arguments: caseNames)
    func runCase(_ name: String) async throws {
        let vector = try #require(try Self.loadFixture().cases.first { $0.name == name })
        let bills = try await Runner(initial: vector.initial).run(vector.steps)
        #expect(bills == vector.expectedBills, "\(name)")
    }

    /// One case's device: the bill controller, the store, and the screen state the controller reads.
    @MainActor
    private final class Runner {
        let me = UUID()
        let them = UUID()
        let someoneElse = UUID()
        let database: Database
        let bills: ChatCashBillController
        var visible: ConversationID?
        var foreground = true
        var onTop = false
        var billShowing = false
        var presented: [UInt64] = []
        /// The device's monotonic clock: `base` plus what `elapse` steps have added.
        let base = ContinuousClock.now
        var elapsed: Duration = .zero

        init(initial: Case.Initial?) throws {
            database = try Database.makeTemp().database
            bills = ChatCashBillController(selfUserID: me)
            let flag = initial?.flag ?? true
            bills.isEnabled = { flag }
            bills.openConversationID = { [unowned self] in visible }
            bills.somethingOnTop = { [unowned self] in onTop }
            bills.isForeground = { [unowned self] in foreground }
            bills.isBillShowing = { [unowned self] in billShowing }
            bills.monotonicNow = { [unowned self] in base.advanced(by: elapsed) }
            bills.verifiedState = { _ in .fresh() }
            bills.present = { [unowned self] _ in
                billShowing = true
                if let id = bills.billedMessageID?.value { presented.append(id) }
            }
            try write(initial?.stored ?? [])
        }

        func run(_ steps: [Step]) async throws -> [UInt64] {
            for step in steps {
                try apply(step)
                // A bill being prepared shows on a task; let it land before the next step.
                try await waitUntil(timeout: .seconds(10)) {
                    guard let billed = self.bills.billedMessageID?.value else { return true }
                    return self.presented.last == billed
                }
            }
            return presented
        }

        private func apply(_ step: Step) throws {
            switch step {
            case .open(let chat):
                visible = conversationID(chat)
                bills.chatBecameVisible(visible)
            case .leave:
                visible = nil
                bills.chatBecameVisible(nil)
            case .background:
                foreground = false
                bills.appEnteredBackground()
            case .foreground:
                foreground = true
                bills.appEnteredForeground()
            case .ping(let ts):
                bills.streamPinged(at: Date(timeIntervalSince1970: ts), receivedAt: bills.monotonicNow())
            case .elapse(let seconds):
                elapsed += .seconds(seconds)
            case .drop:
                break
            case .sheet(let up):
                onTop = up
            case .billDismissed:
                billShowing = false
                bills.billDidClose()
            case .live(let message):
                let chat = conversationID(message.chat)
                let storedThrough = try database.newestMessageID(conversationID: chat)
                try write([message])
                bills.handleLive([conversationMessage(message)], in: chat, storedThrough: storedThrough)
            case .catchUp(let catchUp):
                try write(catchUp.messages)
                switch catchUp.trigger {
                case "reconnect", "gapFill":
                    for chat in [conversationID("c1"), conversationID("c2")] {
                        bills.handleRecoveryCatchUp(in: chat) { since in
                            (try? self.database.messages(conversationID: chat, since: since)) ?? []
                        }
                    }
                default:
                    break
                }
            case .page(let messages), .sideWrite(let messages):
                try write(messages)
            }
        }

        private func write(_ messages: [Message]) throws {
            for (chat, batch) in Dictionary(grouping: messages, by: \.chat) {
                try database.persistMessages(batch.map(conversationMessage), cursor: 0, conversationID: conversationID(chat))
            }
        }

        private func conversationID(_ name: String) -> ConversationID {
            switch name {
            case "c1": return ConversationID.test(1)
            case "c2": return ConversationID.test(2)
            default:
                Issue.record("unknown chat \(name)")
                return ConversationID.test(99)
            }
        }

        private func conversationMessage(_ message: Message) -> ConversationMessage {
            let sender = message.from == "self" ? me : them
            let date = Date(timeIntervalSince1970: message.ts)
            switch message.kind {
            case "cash":
                return ConversationMessage(
                    id: MessageID(value: message.id), senderID: sender,
                    content: .cash(ExchangedFiat(nativeAmount: .usd(20), rate: .oneToOne)),
                    cashAction: .sent, cashReceiverID: message.toSelf == true ? me : someoneElse,
                    date: date, unreadSeq: message.id, eventSequence: message.id
                )
            default:
                return ConversationMessage(
                    id: MessageID(value: message.id), senderID: sender, content: .text("m\(message.id)"),
                    date: date, unreadSeq: message.id, eventSequence: message.id
                )
            }
        }
    }
}
