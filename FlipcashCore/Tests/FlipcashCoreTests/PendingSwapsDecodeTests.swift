//
//  PendingSwapsDecodeTests.swift
//  FlipcashCoreTests
//

import Foundation
import Testing
import FlipcashAPI
@testable import FlipcashCore

/// How a raw GetPendingSwaps answer is read, for a caller that must know of every pending swap and
/// for one that takes the readable ones.
@Suite("Pending swaps decoding")
struct PendingSwapsDecodeTests {

    private typealias Response = Ocp_Transaction_V1_GetPendingSwapsResponse
    private typealias Record = Ocp_Transaction_V1_SwapMetadata

    private static let destination = try! PublicKey(Data(repeating: 7, count: 32))
    private static let token = try! PublicKey(Data(repeating: 8, count: 32))

    /// A created USDF→USDC withdrawal, whose `destination_owner` holds `destination` or isn't set.
    private static func withdrawal(id: UInt8 = 1, destination: Data? = destination.data) -> Record {
        .with {
            $0.verifiedMetadata.stablecoin.clientParameters = .with {
                $0.id.value = Data(repeating: id, count: 32)
                $0.fromMint = PublicKey.usdf.solanaAccountID
                $0.toMint = PublicKey.usdc.solanaAccountID
                $0.swapAmount = 9_750_000
                $0.feeAmount = 250_000
                $0.fundingSource = .submitIntent
                $0.fundingID = PublicKey.usdf.base58
                if let destination { $0.destinationOwner.value = destination }
            }
            $0.state = .created
            $0.signature.value = Data(repeating: 9, count: 64)
        }
    }

    /// A created buy of a token, which pays no outside wallet.
    private static func buy(id: UInt8 = 2) -> Record {
        .with {
            $0.verifiedMetadata.reserve.clientParameters = .with {
                $0.id.value = Data(repeating: id, count: 32)
                $0.fromMint = PublicKey.usdf.solanaAccountID
                $0.toMint = token.solanaAccountID
                $0.swapAmount = 1_000_000
                $0.fundingSource = .submitIntent
                $0.fundingID = PublicKey.usdf.base58
            }
            $0.state = .created
            $0.signature.value = Data(repeating: 9, count: 64)
        }
    }

    /// `records` as the client gets them, through the wire format.
    private static func answer(_ result: Response.Result = .ok, _ records: [Record] = []) throws -> Response {
        let sent = Response.with {
            $0.result = result
            $0.swaps = records
        }
        return try Response(serializedBytes: sent.serializedBytes() as [UInt8])
    }

    /// One required field a record lacks or holds in the wrong length.
    enum Fault: CaseIterable {
        case missingDestination, shortDestination, missingMetadata, shortSignature, shortReserveMint

        fileprivate var record: Ocp_Transaction_V1_SwapMetadata {
            var record = PendingSwapsDecodeTests.withdrawal()
            switch self {
            case .missingDestination:
                record = PendingSwapsDecodeTests.withdrawal(destination: nil)
            case .shortDestination:
                record = PendingSwapsDecodeTests.withdrawal(destination: Data(repeating: 7, count: 31))
            case .missingMetadata:
                record.clearVerifiedMetadata()
            case .shortSignature:
                record.signature.value = Data(repeating: 9, count: 63)
            case .shortReserveMint:
                record = PendingSwapsDecodeTests.buy(id: 1)
                record.verifiedMetadata.reserve.clientParameters.toMint.value = Data(repeating: 8, count: 5)
            }
            return record
        }
    }

    @Test("A created withdrawal is listed with the wallet it pays, beside a swap that pays none")
    func every_readable_listsAll() throws {
        let swaps = try SwapService.everyPendingSwap(in: Self.answer(.ok, [Self.buy(), Self.withdrawal()])).get()

        #expect(swaps.map(\.state) == [.created, .created])
        let buy = try #require(swaps.first).verifiedMetadata.clientParameters
        #expect(buy.kind == .reserve)
        #expect(buy.toMint == Self.token)
        let withdrawal = try #require(swaps.last).verifiedMetadata.clientParameters
        #expect(withdrawal.kind == .stablecoin(destinationOwner: Self.destination))
        #expect(withdrawal.fromMint == .usdf)
        #expect(withdrawal.toMint == .usdc)
        #expect(withdrawal.amount.quarks == 9_750_000)
        #expect(withdrawal.feeAmount.quarks == 250_000)
    }

    @Test("One swap that can't be read fails the whole list, wherever it is in it", arguments: Fault.allCases, [true, false])
    func every_unreadable_fails(_ fault: Fault, isFirst: Bool) throws {
        let records = isFirst ? [fault.record, Self.buy()] : [Self.buy(), fault.record]

        #expect(throws: ErrorGetSwap.failedToParse) {
            try SwapService.everyPendingSwap(in: Self.answer(.ok, records)).get()
        }
    }

    @Test("Callers that take the readable swaps still get them without the others", arguments: Fault.allCases)
    func readable_unreadable_isLeftOut(_ fault: Fault) throws {
        let swaps = try SwapService.readablePendingSwaps(in: Self.answer(.ok, [Self.buy(), fault.record])).get()

        #expect(swaps.map(\.verifiedMetadata.clientParameters.toMint) == [Self.token])
    }

    @Test("An owner with no pending swaps gets an empty list", arguments: [Ocp_Transaction_V1_GetPendingSwapsResponse.Result.ok, .notFound])
    func none_isEmpty(result: Ocp_Transaction_V1_GetPendingSwapsResponse.Result) throws {
        #expect(try SwapService.everyPendingSwap(in: Self.answer(result)).get().isEmpty)
        #expect(try SwapService.readablePendingSwaps(in: Self.answer(result)).get().isEmpty)
    }

    @Test("An unknown result fails both reads")
    func unknownResult_fails() throws {
        let answer = try Self.answer(.UNRECOGNIZED(9))

        #expect(throws: ErrorGetSwap.unknown) { try SwapService.everyPendingSwap(in: answer).get() }
        #expect(throws: ErrorGetSwap.unknown) { try SwapService.readablePendingSwaps(in: answer).get() }
    }
}
