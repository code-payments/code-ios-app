//
//  TransportClassificationTests.swift
//  FlipcashCoreTests
//

import Foundation
import Testing
import GRPCCore
import GRPCInProcessTransport
import FlipcashAPI
@testable import FlipcashCore

@Suite("Transport classification — classifiable errors route transient gRPC failures to a non-reportable case")
struct TransportClassificationTests {

    /// Generic contract check, reused by one `@Test` per conformer below. Using
    /// a generic over the concrete type (not a list of erased closures) keeps
    /// arguments `Sendable`-free and the call type-safe.
    private func assertClassifies<E: TransportClassifiableError & Equatable>(_ type: E.Type) {
        #expect(E.from(transportError: RPCError(code: .deadlineExceeded, message: "")).reportingLevel == .suppressed)
        #expect(E.from(transportError: RPCError(code: .unavailable, message: "")).reportingLevel == .suppressed)
        // Regression 6a1b80a: app/user-initiated teardown lands on `.cancelled` at
        // `.info`, never collapsed into `.unknown`/`.error`.
        #expect(E.from(transportError: RPCError(code: .cancelled, message: "")).reportingLevel == .info)
        #expect(E.from(transportError: RPCError(code: .internalError, message: "")).reportingLevel == .error)
        // Anomalies stay on `.unknown`; deterministic refusals land on `.rejected`
        // at the same severity, so splitting the bucket never changes reporting.
        #expect(E.from(transportError: RPCError(code: .internalError, message: "")) == E.unknown)
        #expect(E.from(transportError: RPCError(code: .permissionDenied, message: "")) == E.rejected)
        #expect(E.from(transportError: RPCError(code: .unauthenticated, message: "")) == E.rejected)
        #expect(E.rejected.reportingLevel == E.unknown.reportingLevel)
        // Retryability rides the same registry line: transient failures and
        // anomalies retry; deterministic refusals and cancellation never do.
        #expect(E.unknown.isRetryable)
        #expect(E.transportFailure.isRetryable)
        #expect(!E.cancelled.isRetryable)
        #expect(!E.rejected.isRetryable)
    }

    // MARK: - Registry (one line per TransportClassifiableError conformer) -

    @Test func errorFetchBalance() { assertClassifies(ErrorFetchBalance.self) }
    @Test func errorGetBalance() { assertClassifies(ErrorGetBalance.self) }

    @Test func errorRegisterAccount() { assertClassifies(ErrorRegisterAccount.self) }
    @Test func errorLoginAccount() { assertClassifies(ErrorLoginAccount.self) }
    @Test func errorFetchUserFlags() { assertClassifies(ErrorFetchUserFlags.self) }
    @Test func errorFetchUnauthenticatedUserFlags() { assertClassifies(ErrorFetchUnauthenticatedUserFlags.self) }
    @Test func errorFetchTransactionHistory() { assertClassifies(ErrorFetchTransactionHistory.self) }
    @Test func errorFetchTransactionHistoryItemsByID() { assertClassifies(ErrorFetchTransactionHistoryItemsByID.self) }
    @Test func errorAddToken() { assertClassifies(ErrorAddToken.self) }
    @Test func errorDeleteToken() { assertClassifies(ErrorDeleteToken.self) }
    @Test func errorSendTestPush() { assertClassifies(ErrorSendTestPush.self) }
    @Test func errorUpdateSettings() { assertClassifies(ErrorUpdateSettings.self) }
    @Test func errorFetchJWT() { assertClassifies(ErrorFetchJWT.self) }
    @Test func errorSendEmailCode() { assertClassifies(ErrorSendEmailCode.self) }
    @Test func errorCheckEmailCode() { assertClassifies(ErrorCheckEmailCode.self) }
    @Test func errorUnlinkEmail() { assertClassifies(ErrorUnlinkEmail.self) }
    @Test func errorLinkUnverifiedEmail() { assertClassifies(ErrorLinkUnverifiedEmail.self) }
    @Test func errorGetCommunity() { assertClassifies(ErrorGetCommunity.self) }
    @Test func errorFetchProfile() { assertClassifies(ErrorFetchProfile.self) }
    @Test func errorFetchProfiles() { assertClassifies(ErrorFetchProfiles.self) }
    @Test func errorUpdateFlipcard() { assertClassifies(ErrorUpdateFlipcard.self) }
    @Test func errorSetMinDmChatInitFee() { assertClassifies(ErrorSetMinDmChatInitFee.self) }
    @Test func errorBlocklist() { assertClassifies(ErrorBlocklist.self) }
    @Test func errorRateHistory() { assertClassifies(ErrorRateHistory.self) }
    @Test func errorGetSwap() { assertClassifies(ErrorGetSwap.self) }
    @Test func errorVoidGiftCard() { assertClassifies(ErrorVoidGiftCard.self) }
    @Test func errorFetchLimits() { assertClassifies(ErrorFetchLimits.self) }
    @Test func errorFetchIntentMetadata() { assertClassifies(ErrorFetchIntentMetadata.self) }
    @Test func errorSendVerificationCode() { assertClassifies(ErrorSendVerificationCode.self) }
    @Test func errorCheckVerificationCode() { assertClassifies(ErrorCheckVerificationCode.self) }
    @Test func errorUnlinkPhone() { assertClassifies(ErrorUnlinkPhone.self) }
    @Test func errorLinkForPayment() { assertClassifies(ErrorLinkForPayment.self) }
    @Test func errorContactSync() { assertClassifies(ErrorContactSync.self) }
    @Test func errorResolve() { assertClassifies(ErrorResolve.self) }
    @Test func errorGetMessages() { assertClassifies(ErrorGetMessages.self) }
    @Test func errorSendMessage() { assertClassifies(ErrorSendMessage.self) }
    @Test func errorGetDelta() { assertClassifies(ErrorGetDelta.self) }
    @Test func errorGetCashMessageReturnStatus() { assertClassifies(ErrorGetCashMessageReturnStatus.self) }
    @Test func errorAdvancePointer() { assertClassifies(ErrorAdvancePointer.self) }
    @Test func errorBatchAdvancePointer() { assertClassifies(ErrorBatchAdvancePointer.self) }
    @Test func errorNotifyIsTyping() { assertClassifies(ErrorNotifyIsTyping.self) }
    @Test("ENCRYPTION_REQUIRED maps positionally onto encryptionRequired for send and edit")
    func encryptionRequiredMapping() {
        #expect(ErrorSendMessage(rawValue: Flipcash_Messaging_V1_SendMessageResponse.Result.encryptionRequired.rawValue) == .encryptionRequired)
        #expect(ErrorEditMessage(rawValue: Flipcash_Messaging_V1_EditMessageResponse.Result.encryptionRequired.rawValue) == .encryptionRequired)
    }

    @Test func errorGetDmChatFeed() { assertClassifies(ErrorGetDmChatFeed.self) }
    @Test func errorGetChat() { assertClassifies(ErrorGetChat.self) }
    @Test func errorGetGroupChatFeed() { assertClassifies(ErrorGetGroupChatFeed.self) }
    @Test func errorEnterLobby() { assertClassifies(ErrorEnterLobby.self) }
    @Test func errorLeaveLobby() { assertClassifies(ErrorLeaveLobby.self) }
    @Test func errorGetLobbyMembers() { assertClassifies(ErrorGetLobbyMembers.self) }
    @Test func errorAdmitLobbyMember() { assertClassifies(ErrorAdmitLobbyMember.self) }
    @Test func errorDenyLobbyMember() { assertClassifies(ErrorDenyLobbyMember.self) }
    @Test func errorSetKeyEnvelope() { assertClassifies(ErrorSetKeyEnvelope.self) }
    @Test func errorGetKeyEnvelope() { assertClassifies(ErrorGetKeyEnvelope.self) }
    @Test func errorStartChat() { assertClassifies(ErrorStartChat.self) }
    @Test func errorCreatePoll() { assertClassifies(ErrorCreatePoll.self) }
    @Test func errorGetPoll() { assertClassifies(ErrorGetPoll.self) }
    @Test func errorGetPolls() { assertClassifies(ErrorGetPolls.self) }
    @Test func errorVote() { assertClassifies(ErrorVote.self) }
    @Test func errorJoinChat() { assertClassifies(ErrorJoinChat.self) }
    @Test func errorCreateInvite() { assertClassifies(ErrorCreateInvite.self) }
    @Test func errorGetInvite() { assertClassifies(ErrorGetInvite.self) }
    @Test func errorGetChatInvites() { assertClassifies(ErrorGetChatInvites.self) }
    @Test func errorRevokeInvite() { assertClassifies(ErrorRevokeInvite.self) }
    @Test func errorLeaveChat() { assertClassifies(ErrorLeaveChat.self) }
    @Test func errorMuteChat() { assertClassifies(ErrorMuteChat.self) }
    @Test func errorUnmuteChat() { assertClassifies(ErrorUnmuteChat.self) }
    @Test func errorArchiveChat() { assertClassifies(ErrorArchiveChat.self) }
    @Test func errorUnarchiveChat() { assertClassifies(ErrorUnarchiveChat.self) }
    @Test func errorSilenceUser() { assertClassifies(ErrorSilenceUser.self) }
    @Test func errorUnsilenceUser() { assertClassifies(ErrorUnsilenceUser.self) }
    @Test func errorBanUser() { assertClassifies(ErrorBanUser.self) }
    @Test func errorUnbanUser() { assertClassifies(ErrorUnbanUser.self) }
    @Test func errorGetRestrictedUsers() { assertClassifies(ErrorGetRestrictedUsers.self) }
    @Test func errorPinMessage() { assertClassifies(ErrorPinMessage.self) }
    @Test func errorUnpinMessage() { assertClassifies(ErrorUnpinMessage.self) }
    @Test func errorGetPinnedMessages() { assertClassifies(ErrorGetPinnedMessages.self) }
    @Test func errorCreatePaymentRequest() { assertClassifies(ErrorCreatePaymentRequest.self) }
    @Test func errorGetPaymentRequest() { assertClassifies(ErrorGetPaymentRequest.self) }
    @Test func errorGetChatPaymentRequests() { assertClassifies(ErrorGetChatPaymentRequests.self) }
    @Test func errorClosePaymentRequest() { assertClassifies(ErrorClosePaymentRequest.self) }
    @Test func errorMarkPaid() { assertClassifies(ErrorMarkPaid.self) }
    @Test func errorGetPaymentIntentID() { assertClassifies(ErrorGetPaymentIntentID.self) }
    @Test func errorGetPayers() { assertClassifies(ErrorGetPayers.self) }
    @Test func errorGetRoster() { assertClassifies(ErrorGetRoster.self) }
    @Test func errorGetMentionSuggestions() { assertClassifies(ErrorGetMentionSuggestions.self) }
    @Test func errorEditChat() { assertClassifies(ErrorEditChat.self) }
    @Test func errorSampleChatters() { assertClassifies(ErrorSampleChatters.self) }
    @Test func errorSetFeaturedGroups() { assertClassifies(ErrorSetFeaturedGroups.self) }
    @Test func errorGetFeaturedGroups() { assertClassifies(ErrorGetFeaturedGroups.self) }
    @Test func errorReport() { assertClassifies(ErrorReport.self) }

    // In-band outcomes fall outside the generic four-case contract.
    @Test("Explicit server outcomes never retry")
    func serverOutcomesDoNotRetry() {
        #expect(!ErrorFetchUserFlags.denied.isRetryable)
        #expect(!ErrorFetchProfile.notFound.isRetryable)
        #expect(!ErrorFetchBalance.notFound.isRetryable)
        #expect(!ErrorFetchBalance.accountNotInList.isRetryable)
        #expect(!ErrorFetchBalance.parseFailed.isRetryable)
    }

    // `ErrorStartChat` carries a payload on `.titleModerated` (unlike its plain-Int siblings
    // above), so its mapping from the wire response needs its own coverage: the flagged category
    // must survive, not get flattened into a payload-less case.
    @Test("ErrorStartChat.titleModerated carries the flagged category from a TITLE_MODERATED response")
    func errorStartChatTitleModeratedCarriesCategory() {
        let error = ErrorStartChat(.titleModerated, flaggedCategory: .nsfw)
        guard case .titleModerated(let category) = error else {
            Issue.record("Expected .titleModerated, got \(error)")
            return
        }
        #expect(category == .nsfw)
        #expect(error.reportingLevel == .info)
        #expect(!error.isRetryable)

        // Every other result maps to its payload-less case, unaffected by the category argument.
        #expect(ErrorStartChat(.denied, flaggedCategory: .nsfw) == .denied)
        #expect(ErrorStartChat(.profilePictureBlobNotAccepted, flaggedCategory: .nsfw) == .pictureBlobNotAccepted)
        #expect(ErrorStartChat(.invalidRules, flaggedCategory: .nsfw) == .invalidRules)
        #expect(ErrorStartChat(.rulesNotSatisfied, flaggedCategory: .nsfw) == .rulesNotSatisfied)
    }

    // `ErrorEditChat` carries the same kind of payload on `.titleModerated`, mapped explicitly from
    // `EditChatResponse.Result` rather than by positional `rawValue:` — this result enum has five
    // cases against this file's usual three, so a coincidental positional match would silently break
    // the day a case is inserted upstream.
    @Test("ErrorEditChat.titleModerated carries the flagged category from a TITLE_MODERATED response")
    func errorEditChatTitleModeratedCarriesCategory() {
        let error = ErrorEditChat(.titleModerated, flaggedCategory: .nsfw)
        guard case .titleModerated(let category) = error else {
            Issue.record("Expected .titleModerated, got \(error)")
            return
        }
        #expect(category == .nsfw)
        #expect(error.reportingLevel == .info)
        #expect(!error.isRetryable)

        // Every other result maps to its payload-less case, unaffected by the category argument.
        #expect(ErrorEditChat(.denied, flaggedCategory: .nsfw) == .denied)
        #expect(ErrorEditChat(.notFound, flaggedCategory: .nsfw) == .notFound)
        #expect(ErrorEditChat(.profilePictureBlobNotAccepted, flaggedCategory: .nsfw) == .pictureBlobNotAccepted)
        #expect(ErrorEditChat(.coverPictureBlobNotAccepted, flaggedCategory: .nsfw) == .coverPictureBlobNotAccepted)
    }

    // `EditChatResponse.Result` was renumbered upstream (COVER_PICTURE_BLOB_NOT_ACCEPTED = 5 inserted,
    // DESCRIPTION_MODERATED 5 -> 6). The mapping is by case name, so this pins it to the wire numbers
    // the 0.18.0 contract defines rather than to any positional order.
    @Test("ErrorEditChat maps every EditChatResponse.Result by wire number, including the renumbered ones")
    func errorEditChatRenumberedWireValues() {
        let wire: [(Int, ErrorEditChat)] = [
            (1, .denied),
            (2, .notFound),
            (3, .titleModerated(.nsfw)),
            (4, .pictureBlobNotAccepted),
            (5, .coverPictureBlobNotAccepted),
            (6, .descriptionModerated(.nsfw)),
            (7, .invalidRules),
            (8, .rulesNotSatisfied),
        ]
        for (raw, expected) in wire {
            let result = Flipcash_Chat_V1_EditChatResponse.Result(rawValue: raw)
            #expect(result != nil)
            #expect(ErrorEditChat(result ?? .ok, flaggedCategory: .nsfw) == expected, "raw \(raw)")
        }
        #expect(ErrorEditChat(Flipcash_Chat_V1_EditChatResponse.Result(rawValue: 99) ?? .ok, flaggedCategory: .nsfw) == .unknown)
    }

    @Test("ErrorStartChat maps the appended COVER_PICTURE_BLOB_NOT_ACCEPTED = 7")
    func errorStartChatCoverPicture() {
        let result = Flipcash_Chat_V1_StartChatResponse.Result(rawValue: 7)
        #expect(result == .coverPictureBlobNotAccepted)
        #expect(ErrorStartChat(result ?? .ok, flaggedCategory: .nsfw) == .coverPictureBlobNotAccepted)
        #expect(ErrorStartChat(.coverPictureBlobNotAccepted, flaggedCategory: .nsfw).reportingLevel == .info)
        #expect(ErrorEditChat.coverPictureBlobNotAccepted.reportingLevel == .info)
    }

    @Test("Featured-group and sampled-chatter errors map their results explicitly")
    func featuredAndSampledMapResults() {
        #expect(ErrorSampleChatters(.denied) == .denied)
        #expect(ErrorSampleChatters(.notFound) == .notFound)
        #expect(ErrorSampleChatters(.ok) == .unknown)
        #expect(ErrorSetFeaturedGroups(.denied) == .denied)
        #expect(ErrorSetFeaturedGroups(.notFound) == .notFound)
        #expect(ErrorGetFeaturedGroups(.notFound) == .notFound)
        #expect(ErrorGetFeaturedGroups(.ok) == .unknown)
    }

    // `ErrorGetRoster` has no payload-carrying case, but it's still mapped explicitly from
    // `GetRosterResponse.Result` rather than by positional `rawValue:`, per this file's convention
    // for a freshly introduced result enum.
    @Test("ErrorGetRoster maps GetRosterResponse.Result explicitly")
    func errorGetRosterMapsResult() {
        #expect(ErrorGetRoster(.denied) == .denied)
        #expect(ErrorGetRoster(.notFound) == .notFound)
    }

    // The archive upload keeps a local record on UNIMPLEMENTED and drops it on DENIED or NOT_FOUND,
    // so the three must not share a case. `from(transportError:)` alone folds UNIMPLEMENTED into
    // `.rejected`, which is why the archive calls map it first.
    @Test("Archive and unarchive errors map their results explicitly and keep UNIMPLEMENTED apart")
    func archiveErrorsMapResults() {
        #expect(ErrorArchiveChat(.denied) == .denied)
        #expect(ErrorArchiveChat(.notFound) == .notFound)
        #expect(ErrorArchiveChat(.ok) == .unknown)
        #expect(ErrorUnarchiveChat(.denied) == .denied)
        #expect(ErrorUnarchiveChat(.notFound) == .notFound)
        #expect(ErrorUnarchiveChat(.ok) == .unknown)

        let unimplemented = RPCError(code: .unimplemented, message: "")
        #expect(ErrorArchiveChat.from(transportError: unimplemented) == .rejected)
        #expect(ErrorArchiveChat.from(archiveTransportError: unimplemented) == .unimplemented)
        #expect(ErrorUnarchiveChat.from(archiveTransportError: unimplemented) == .unimplemented)
        #expect(ErrorArchiveChat.from(archiveTransportError: RPCError(code: .unavailable, message: "")) == .transportFailure)
        #expect(ErrorArchiveChat.from(archiveTransportError: RPCError(code: .permissionDenied, message: "")) == .rejected)
        #expect(!ErrorArchiveChat.unimplemented.isRetryable)
        #expect(ErrorArchiveChat.unimplemented.reportingLevel == .info)
    }

    @Test("ErrorGetMentionSuggestions maps GetMentionSuggestionsResponse.Result explicitly")
    func errorGetMentionSuggestionsMapsResult() {
        #expect(ErrorGetMentionSuggestions(.denied) == .denied)
        #expect(ErrorGetMentionSuggestions(.notFound) == .notFound)
        #expect(ErrorGetMentionSuggestions(.ok) == .unknown)
    }

    // MARK: - Tier 2: associated-value errors that capture the transport error -
    // These don't conform to TransportClassifiableError (they carry the error in a
    // case rather than mapping to a dedicated one), so their `reportingLevel` is
    // asserted directly.

    @Test("ErrorModeration.network is reportable only for non-transient errors")
    func errorModerationNetwork() {
        #expect(ErrorModeration.network(RPCError(code: .deadlineExceeded, message: "")).reportingLevel == .suppressed)
        #expect(ErrorModeration.network(RPCError(code: .internalError, message: "")).reportingLevel == .error)
        #expect(ErrorModeration.unknown.reportingLevel == .error)
    }

    @Test("ErrorLaunchCurrency.network is reportable only for non-transient errors")
    func errorLaunchCurrencyNetwork() {
        #expect(ErrorLaunchCurrency.network(RPCError(code: .deadlineExceeded, message: "")).reportingLevel == .suppressed)
        #expect(ErrorLaunchCurrency.network(RPCError(code: .internalError, message: "")).reportingLevel == .error)
        #expect(ErrorLaunchCurrency.unknown.reportingLevel == .error)
    }

    @Test("ErrorProfile.network is reportable only for non-transient errors")
    func errorProfileNetwork() {
        #expect(ErrorProfile.network(RPCError(code: .deadlineExceeded, message: "")).reportingLevel == .suppressed)
        #expect(ErrorProfile.network(RPCError(code: .internalError, message: "")).reportingLevel == .error)
        #expect(ErrorProfile.unknown.reportingLevel == .error)
        // Server verdicts on user input are expected outcomes, not defects.
        #expect(ErrorProfile.moderated(.nsfw).reportingLevel == .info)
        #expect(ErrorProfile.invalidDisplayName.reportingLevel == .info)
        #expect(ErrorProfile.invalidUsername.reportingLevel == .info)
        #expect(ErrorProfile.usernameTaken.reportingLevel == .info)
        #expect(ErrorProfile.reservedWord.reportingLevel == .info)
        #expect(ErrorProfile.insufficientBalance.reportingLevel == .info)
        #expect(ErrorProfile.blobRejected.reportingLevel == .info)
    }

    @Test("ErrorBlob.network is reportable only for non-transient errors")
    func errorBlobNetwork() {
        #expect(ErrorBlob.network(RPCError(code: .deadlineExceeded, message: "")).reportingLevel == .suppressed)
        #expect(ErrorBlob.network(RPCError(code: .internalError, message: "")).reportingLevel == .error)
        #expect(ErrorBlob.unknown.reportingLevel == .error)
        // Storage refusals and a poll that ran out of budget are both expected.
        #expect(ErrorBlob.rejected(.moderation).reportingLevel == .info)
        #expect(ErrorBlob.uploadFailed(403).reportingLevel == .info)
        #expect(ErrorBlob.timedOut.reportingLevel == .info)
    }

    /// The blob upload leg is plain HTTP rather than gRPC, so its failures are
    /// `URLError`s and have to classify alongside the RPC ones.
    @Test("URLError suppresses transient codes, softens cancellation, errors the rest",
          arguments: [
              (code: URLError.Code.timedOut, expected: ErrorReportingLevel.suppressed),
              (code: .notConnectedToInternet, expected: .suppressed),
              (code: .networkConnectionLost, expected: .suppressed),
              (code: .cannotConnectToHost, expected: .suppressed),
              (code: .cancelled, expected: .info),
              (code: .badServerResponse, expected: .error),
              (code: .userAuthenticationRequired, expected: .error),
          ] as [(code: URLError.Code, expected: ErrorReportingLevel)])
    func urlErrorClassification(code: URLError.Code, expected: ErrorReportingLevel) {
        #expect(URLError(code).reportingLevel == expected)
        // Carried inside a wrapper it must classify the same, which only holds
        // because the bridged value is re-cast concretely.
        #expect(ErrorBlob.network(URLError(code)).reportingLevel == expected)
    }

    /// Regression 6ab124d: a `-1200` TLS failure carries its real cause in the
    /// underlying Secure Transport code, so the envelope alone cannot classify
    /// it. A severed connection is network weather; a trust failure wearing the
    /// same envelope is not, and an absent or unrecognized code stays reportable
    /// rather than defaulting into silence.
    ///
    /// The key is spelled out here rather than shared with the implementation on
    /// purpose — it is CFNetwork SPI, and a test that reused the same constant
    /// would still pass if that constant were wrong.
    @Test("secureConnectionFailed splits on the underlying Secure Transport code",
          arguments: [
              // errSSLClosedNoNotify / errSSLClosedAbort — connection torn down.
              (streamCode: Int?(-9816), expected: ErrorReportingLevel.suppressed),
              (streamCode: Int?(-9806), expected: .suppressed),
              // errSSLXCertChainInvalid / errSSLCertExpired — genuine trust failures.
              (streamCode: Int?(-9807), expected: .error),
              (streamCode: Int?(-9814), expected: .error),
              // Unrecognized, and absent entirely: both stay reportable.
              (streamCode: Int?(-9999), expected: .error),
              (streamCode: Int?.none, expected: .error),
          ] as [(streamCode: Int?, expected: ErrorReportingLevel)])
    func secureConnectionFailedClassification(streamCode: Int?, expected: ErrorReportingLevel) {
        let userInfo: [String: Any] = streamCode.map { ["_kCFStreamErrorCodeKey": $0] } ?? [:]
        let error = URLError(.secureConnectionFailed, userInfo: userInfo)
        #expect(error.reportingLevel == expected)
        // Must hold through the wrapper the blob upload leg actually throws.
        #expect(ErrorBlob.network(error).reportingLevel == expected)
    }

    @Test("ErrorSwap classifies grpcStatus by transience; grpcError always reports")
    func errorSwapClassification() {
        #expect(ErrorSwap.grpcStatus(RPCError(code: .deadlineExceeded, message: "")).reportingLevel == .suppressed)
        #expect(ErrorSwap.grpcStatus(RPCError(code: .internalError, message: "")).reportingLevel == .error)
        // .grpcError is the un-typed failure — deliberately reported even for a
        // transient-looking code, unlike the typed .grpcStatus case.
        #expect(ErrorSwap.grpcError(RPCError(code: .unavailable, message: "")).reportingLevel == .error)
        #expect(ErrorSwap.unknown.reportingLevel == .error)
    }

    @Test("ErrorStatelessSwap classifies grpcStatus by transience; grpcError always reports")
    func errorStatelessSwapClassification() {
        #expect(ErrorStatelessSwap.grpcStatus(RPCError(code: .deadlineExceeded, message: "")).reportingLevel == .suppressed)
        #expect(ErrorStatelessSwap.grpcStatus(RPCError(code: .internalError, message: "")).reportingLevel == .error)
        #expect(ErrorStatelessSwap.grpcError(RPCError(code: .unavailable, message: "")).reportingLevel == .error)
        #expect(ErrorStatelessSwap.unknown.reportingLevel == .error)
    }

    // MARK: - Raw RPCError self-classification -
    // Unary RPCs whose failure type is the existential `Error` ship the RPCError
    // directly; its `ServerError` conformance classifies transient transport
    // failures as non-reportable without a dedicated error enum.

    @Test("RPCError suppresses transient codes, softens cancellation, errors the rest")
    func rpcErrorReportability() {
        #expect(RPCError(code: .deadlineExceeded, message: "").reportingLevel == .suppressed)
        #expect(RPCError(code: .unavailable, message: "").reportingLevel == .suppressed)
        #expect(RPCError(code: .internalError, message: "").reportingLevel == .error)
        // App/user-initiated teardown — visible, but not a defect.
        #expect(RPCError(code: .cancelled, message: "").reportingLevel == .info)
    }

    // MARK: - Real transport errors -

    /// End-to-end proof that a REAL deadline expiry in the v2 stack — not a
    /// hand-built RPCError — surfaces as `.deadlineExceeded` and stays
    /// non-reportable. Runs hermetically over the in-process transport against
    /// a handler that outlives the call's timeout.
    @Test("A real deadline expiry surfaces as RPCError.deadlineExceeded and stays non-reportable")
    func realDeadlineExpiryClassifiesAsNonReportable() async throws {
        let method = MethodDescriptor(fullyQualifiedService: "test.Slow", method: "Sleep")
        let transport = InProcessTransport()
        var router = RPCRouter<InProcessTransport.Server>()
        router.registerHandler(forMethod: method, deserializer: UTF8Codec(), serializer: UTF8Codec()) { _, _ in
            try await Task.sleep(for: .seconds(60))
            return StreamingServerResponse(single: ServerResponse(message: "too late"))
        }
        let server = GRPCServer(transport: transport.server, router: router)
        let client = GRPCClient(transport: transport.client)

        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await server.serve() }
            group.addTask { try await client.runConnections() }

            var options = CallOptions.defaults
            options.timeout = .milliseconds(100)

            var caught: RPCError?
            do {
                _ = try await client.unary(
                    request: ClientRequest(message: "ping"),
                    descriptor: method,
                    serializer: UTF8Codec(),
                    deserializer: UTF8Codec(),
                    options: options
                ) { try $0.message }
            } catch let error as RPCError {
                caught = error
            }

            let rpcError = try #require(caught)
            #expect(rpcError.code == .deadlineExceeded)
            #expect(rpcError.reportingLevel == .suppressed)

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

