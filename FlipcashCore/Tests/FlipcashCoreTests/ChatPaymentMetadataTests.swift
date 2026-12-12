import Testing
import Foundation
@testable import FlipcashCore
import FlipcashAPI

@Suite("ChatPaymentMetadata serialization")
struct ChatPaymentMetadataTests {

    private let chatID = ConversationID(data: Data(repeating: 0xAB, count: 32))

    @Test("Group payments carry the chat id and always send, never tip")
    func groupPaymentSerialization() throws {
        let metadata = ChatPaymentMetadata.groupPayment(chatID: chatID)

        let decoded = try Flipcash_Intent_V1_AppMetadata(serializedBytes: metadata.serializedAppMetadata())

        guard case .groupPayment(let payment) = decoded.chat.type else {
            Issue.record("Expected groupPayment, got \(String(describing: decoded.chat.type))")
            return
        }
        #expect(decoded.chat.chatID.value == chatID.data)
        #expect(payment.action == .send)
        #expect(!metadata.isTip)
    }

    @Test("Contact DM payments carry the chat id and both phones")
    func contactDmSerialization() throws {
        let metadata = ChatPaymentMetadata.contactDm(
            chatID: chatID,
            sourcePhoneE164: "+15551230001",
            destinationPhoneE164: "+15551230002"
        )

        let decoded = try Flipcash_Intent_V1_AppMetadata(serializedBytes: metadata.serializedAppMetadata())

        #expect(decoded.chat.chatID.value == chatID.data)
        guard case .contactDmPayment(let payment) = decoded.chat.type else {
            Issue.record("Expected contactDmPayment, got \(String(describing: decoded.chat.type))")
            return
        }
        #expect(payment.source.value == "+15551230001")
        #expect(payment.destination.value == "+15551230002")
    }

    @Test("Tip DM payments carry the chat id, the tipcard origin, and the tip action")
    func tipDmTipcardSerialization() throws {
        let metadata = ChatPaymentMetadata.tipDm(chatID: chatID, origin: .tipcard, action: .tip)

        let decoded = try Flipcash_Intent_V1_AppMetadata(serializedBytes: metadata.serializedAppMetadata())

        #expect(decoded.chat.chatID.value == chatID.data)
        guard case .dmPayment(let payment) = decoded.chat.type else {
            Issue.record("Expected tipDmPayment, got \(String(describing: decoded.chat.type))")
            return
        }
        #expect(payment.location == .flipcard)
        #expect(payment.action == .tip)
    }

    @Test("Tip DM payments carry the chat origin and send action when sent from a chat")
    func tipDmChatSerialization() throws {
        let metadata = ChatPaymentMetadata.tipDm(chatID: chatID, origin: .chat, action: .send)

        let decoded = try Flipcash_Intent_V1_AppMetadata(serializedBytes: metadata.serializedAppMetadata())

        #expect(decoded.chat.chatID.value == chatID.data)
        guard case .dmPayment(let payment) = decoded.chat.type else {
            Issue.record("Expected tipDmPayment, got \(String(describing: decoded.chat.type))")
            return
        }
        #expect(payment.location == .chat)
        #expect(payment.action == .send)
    }

    @Test("Each variant exposes its chat id uniformly")
    func chatIDAccessor() {
        let contact = ChatPaymentMetadata.contactDm(
            chatID: chatID,
            sourcePhoneE164: "+15551230001",
            destinationPhoneE164: "+15551230002"
        )
        let tip = ChatPaymentMetadata.tipDm(chatID: chatID, origin: .tipcard, action: .tip)

        #expect(contact.chatID == chatID)
        #expect(tip.chatID == chatID)
    }

    @Test("The local action type never serializes the proto's DEFAULT case", arguments: TipDmAction.allCases)
    func actionNeverSerializesDefault(action: TipDmAction) throws {
        let metadata = ChatPaymentMetadata.tipDm(chatID: chatID, origin: .tipcard, action: action)

        let decoded = try Flipcash_Intent_V1_AppMetadata(serializedBytes: metadata.serializedAppMetadata())

        guard case .dmPayment(let payment) = decoded.chat.type else {
            Issue.record("Expected tipDmPayment, got \(String(describing: decoded.chat.type))")
            return
        }
        #expect(payment.action != .default)
    }

    @Test("Return payments carry the chat id and the returned message, and never tip")
    func returnPaymentSerialization() throws {
        let metadata = ChatPaymentMetadata.returnPayment(chatID: chatID, messageID: MessageID(value: 42))

        let decoded = try Flipcash_Intent_V1_AppMetadata(serializedBytes: metadata.serializedAppMetadata())

        guard case .returnPayment(let payment) = decoded.chat.type else {
            Issue.record("Expected returnPayment, got \(String(describing: decoded.chat.type))")
            return
        }
        #expect(decoded.chat.chatID.value == chatID.data)
        #expect(payment.messageID.value == 42)
        #expect(!metadata.isTip)
    }

    @Test("T11: a request payment carries the chat id and the request id as RequestedPayment, never DM or tip metadata")
    func requestedPaymentSerialization() throws {
        let requestID = PaymentRequestID(data: Data(repeating: 0x0C, count: 32))
        let metadata = ChatPaymentMetadata.requestedPayment(chatID: chatID, paymentRequestID: requestID)

        let decoded = try Flipcash_Intent_V1_AppMetadata(serializedBytes: metadata.serializedAppMetadata())

        guard case .requestedPayment(let payment) = decoded.chat.type else {
            Issue.record("Expected requestedPayment, got \(String(describing: decoded.chat.type))")
            return
        }
        #expect(decoded.chat.chatID.value == chatID.data)
        #expect(payment.paymentRequestID.value == requestID.data)
        #expect(!metadata.isTip)
    }
}
