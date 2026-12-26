import Foundation
import Testing
import FlipcashAPI
@testable import FlipcashCore

@Suite("AccountInfoService account resolution")
struct AccountInfoServiceTests {

    @Test("OK response with no accounts resolves to accountNotInList")
    func emptyResponse_returnsAccountNotInList() {
        let response = Ocp_Account_V1_GetTokenAccountInfosResponse()

        let result = AccountInfoService.accountInfo(in: response, type: .giftCard)

        #expect(result == .failure(.accountNotInList))
    }

    @Test("OK response without the requested account type resolves to accountNotInList")
    func missingRequestedType_returnsAccountNotInList() {
        var response = Ocp_Account_V1_GetTokenAccountInfosResponse()
        response.tokenAccountInfos = [
            "primary": makeTokenAccountInfo(accountType: .primary),
        ]

        let result = AccountInfoService.accountInfo(in: response, type: .giftCard)

        #expect(result == .failure(.accountNotInList))
    }

    @Test("OK response whose only matching account fails to parse resolves to parseFailed")
    func matchingTypeUnparseable_returnsParseFailed() {
        var info = makeTokenAccountInfo(accountType: .remoteSendGiftCard)
        info.owner.value = Data(repeating: 1, count: 5) // truncated key — AccountInfo init throws

        var response = Ocp_Account_V1_GetTokenAccountInfosResponse()
        response.tokenAccountInfos = ["giftCard": info]

        let result = AccountInfoService.accountInfo(in: response, type: .giftCard)

        #expect(result == .failure(.parseFailed))
    }

    @Test("OK response containing the requested account type resolves to the parsed account")
    func matchingType_returnsParsedAccount() throws {
        let address = try PublicKey(Data(repeating: 1, count: 32))
        let mint    = try PublicKey(Data(repeating: 2, count: 32))
        let owner   = try PublicKey(Data(repeating: 3, count: 32))

        var response = Ocp_Account_V1_GetTokenAccountInfosResponse()
        response.tokenAccountInfos = [
            "giftCard": makeTokenAccountInfo(
                accountType: .remoteSendGiftCard,
                address: address,
                mint: mint,
                owner: owner
            ),
        ]

        let result = AccountInfoService.accountInfo(in: response, type: .giftCard)

        let account = try result.get()
        #expect(account.address == address)
        #expect(account.mint == mint)
        #expect(account.owner == owner)
        #expect(account.authority == owner)
        #expect(account.quarks == 1_000_000)
        #expect(account.balanceSource == .blockchain)
        #expect(account.managementState == .locked)
        #expect(account.blockchainState == .exists)
        #expect(account.claimState == .notClaimed)
    }

    // MARK: - Every primary account

    /// Keys each of `infos` by the address it reports.
    private func response(_ infos: [Ocp_Account_V1_TokenAccountInfo]) throws -> Ocp_Account_V1_GetTokenAccountInfosResponse {
        var response = Ocp_Account_V1_GetTokenAccountInfosResponse()
        for info in infos {
            response.tokenAccountInfos[try PublicKey(info.address.value).base58] = info
        }
        return response
    }

    @Test("Every primary account is returned, two of one mint included, and other types are left out")
    func everyPrimaryAccount_keepsDuplicateMints() throws {
        let addresses = try (1...3).map { try PublicKey(Data(repeating: $0, count: 32)) }
        let answer = try response([
            makeTokenAccountInfo(accountType: .primary, address: addresses[0]),
            makeTokenAccountInfo(accountType: .primary, address: addresses[1]),
            makeTokenAccountInfo(accountType: .remoteSendGiftCard, address: addresses[2]),
        ])

        let accounts = try AccountInfoService.everyPrimaryAccount(in: answer).get()

        #expect(Set(accounts.map(\.address)) == Set(addresses.prefix(2)))
    }

    @Test("One primary account that can't be read fails the whole read")
    func everyPrimaryAccount_unparseableRow_fails() throws {
        var broken = makeTokenAccountInfo(accountType: .primary, address: try PublicKey(Data(repeating: 2, count: 32)))
        broken.owner.value = Data(repeating: 1, count: 5)
        let answer = try response([
            makeTokenAccountInfo(accountType: .primary, address: try PublicKey(Data(repeating: 1, count: 32))),
            broken,
        ])

        #expect(throws: ErrorFetchBalance.parseFailed) {
            try AccountInfoService.everyPrimaryAccount(in: answer).get()
        }
    }

    @Test("A primary account listed under another address fails the whole read")
    func everyPrimaryAccount_otherKey_fails() throws {
        var answer = Ocp_Account_V1_GetTokenAccountInfosResponse()
        answer.tokenAccountInfos = [
            try PublicKey(Data(repeating: 9, count: 32)).base58: makeTokenAccountInfo(accountType: .primary),
        ]

        #expect(throws: ErrorFetchBalance.parseFailed) {
            try AccountInfoService.everyPrimaryAccount(in: answer).get()
        }
    }

    @Test("A refused read returns its error, not an empty list")
    func everyPrimaryAccount_refused_fails() {
        var answer = Ocp_Account_V1_GetTokenAccountInfosResponse()
        answer.result = .notFound

        #expect(throws: ErrorFetchBalance.notFound) {
            try AccountInfoService.everyPrimaryAccount(in: answer).get()
        }
    }

    // MARK: - Fixture helpers

    private func makeTokenAccountInfo(
        accountType: Ocp_Common_V1_AccountType,
        address: PublicKey? = nil,
        mint: PublicKey? = nil,
        owner: PublicKey? = nil
    ) -> Ocp_Account_V1_TokenAccountInfo {
        var info = Ocp_Account_V1_TokenAccountInfo()
        info.accountType     = accountType
        info.address         = (address ?? .mock).solanaAccountID
        info.mint            = (mint ?? .mock).solanaAccountID
        info.owner           = (owner ?? .mock).solanaAccountID
        info.authority       = (owner ?? .mock).solanaAccountID
        info.balance         = 1_000_000
        info.balanceSource   = .blockchain
        info.managementState = .locked
        info.blockchainState = .exists
        info.claimState      = .notClaimed
        return info
    }
}
