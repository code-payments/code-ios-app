//
//  RPCDeadlineTests.swift
//  FlipcashCoreTests
//

import Foundation
import Testing
import GRPCCore
import GRPCInProcessTransport
@testable import FlipcashCore

@Suite("RPCDeadline — one budget across a chain of unary calls")
struct RPCDeadlineTests {

    @Test("Without a deadline in scope, each call keeps its own timeout")
    func noDeadlineKeepsTimeout() {
        #expect(CallOptions.unaryDefault.timeout == .seconds(15))
        #expect(CallOptions.unaryDefault(timeout: .seconds(4)).timeout == .seconds(4))
    }

    @Test("A call's timeout is cut to what remains of the deadline")
    func deadlineShortensTimeout() {
        RPCDeadline.$current.withValue(ContinuousClock.now + .seconds(1)) {
            let timeout = CallOptions.unaryDefault.timeout
            #expect(timeout.map { $0 > .zero && $0 <= .seconds(1) } == true)
        }
    }

    @Test("A shorter explicit timeout wins over a later deadline")
    func shorterTimeoutKept() {
        RPCDeadline.$current.withValue(ContinuousClock.now + .seconds(60)) {
            #expect(CallOptions.unaryDefault(timeout: .seconds(4)).timeout == .seconds(4))
        }
    }

    @Test("A spent deadline gives a zero timeout, never a negative one")
    func spentDeadlineIsZero() {
        RPCDeadline.$current.withValue(ContinuousClock.now - .seconds(1)) {
            #expect(CallOptions.unaryDefault.timeout == .zero)
        }
    }

    @Test("The deadline reaches a call built in an unstructured task, as the services build theirs")
    func deadlineReachesUnstructuredTask() async {
        let timeout = await RPCDeadline.$current.withValue(ContinuousClock.now + .seconds(1)) {
            await Task { CallOptions.unaryDefault.timeout }.value
        }
        #expect(timeout.map { $0 > .zero && $0 <= .seconds(1) } == true)
    }

    // MARK: - Real transport -

    /// Two calls in a row against a server that never answers: the first ends at the shared
    /// deadline instead of its own 15 s, and the second, started with the budget spent, fails at once.
    @Test("A chain of calls to a silent server stops at the shared deadline", .timeLimit(.minutes(1)))
    func chainStopsAtSharedDeadline() async {
        let method = MethodDescriptor(fullyQualifiedService: "test.Silent", method: "Hang")
        let transport = InProcessTransport()
        var router = RPCRouter<InProcessTransport.Server>()
        router.registerHandler(forMethod: method, deserializer: UTF8Codec(), serializer: UTF8Codec()) { _, _ in
            try await Task.sleep(for: .seconds(60))
            return StreamingServerResponse(single: ServerResponse(message: "too late"))
        }
        let server = GRPCServer(transport: transport.server, router: router)
        let client = GRPCClient(transport: transport.client)

        await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await server.serve() }
            group.addTask { try await client.runConnections() }

            // Starts the call in an unstructured task with `.unaryDefault`, as the services do.
            @Sendable func call() async -> (code: RPCError.Code?, elapsed: Duration) {
                let start = ContinuousClock.now
                let code = await Task { () -> RPCError.Code? in
                    do {
                        _ = try await client.unary(
                            request: ClientRequest(message: "ping"),
                            descriptor: method,
                            serializer: UTF8Codec(),
                            deserializer: UTF8Codec(),
                            options: .unaryDefault
                        ) { try $0.message }
                        return nil
                    } catch let error as RPCError {
                        return error.code
                    } catch {
                        return nil
                    }
                }.value
                return (code, ContinuousClock.now - start)
            }

            let (first, second) = await RPCDeadline.$current.withValue(ContinuousClock.now + .milliseconds(300)) {
                let first = await call()
                let second = await call()
                return (first, second)
            }

            #expect(first.code == .deadlineExceeded)
            #expect(first.elapsed < .seconds(2))
            #expect(second.code == .deadlineExceeded)
            #expect(second.elapsed < .milliseconds(500))

            client.beginGracefulShutdown()
            server.beginGracefulShutdown()
            group.cancelAll()
        }
    }
}

private struct UTF8Codec: MessageSerializer, MessageDeserializer {
    func serialize<Bytes: GRPCContiguousBytes>(_ message: String) throws -> Bytes {
        Bytes(Array(message.utf8))
    }

    func deserialize<Bytes: GRPCContiguousBytes>(_ serializedMessageBytes: Bytes) throws -> String {
        serializedMessageBytes.withUnsafeBytes { String(decoding: $0, as: UTF8.self) }
    }
}
