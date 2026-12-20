//
//  ScriptedScenario.swift
//  FlipcashCore
//

#if DEBUG
import Foundation
import FlipcashAPI
import GRPCCore

/// The scenarios a scripted UI-test launch can serve, by the id passed in `--e2e-scenario`.
public enum ScriptedScenario {

    /// The handlers for scenario `id`, or nil when no scenario has that id.
    ///
    /// `record` serves nothing, so every call fails with `unimplemented` and the call log lists
    /// what a new scenario has to script.
    public static func handlers(for id: String) -> [MethodDescriptor: ScriptedHandler]? {
        switch id {
        case "record": [:]
        case "login": login
        default: nil
        }
    }

    /// The user id every scripted login returns.
    static let userID = Data(repeating: 0x0F, count: 16)

    /// Logs a fresh key in: flags, login, and the create-accounts intent the login submits.
    static var login: [MethodDescriptor: ScriptedHandler] {
        [
            Flipcash_Account_V1_Account.Method.GetUnauthenticatedUserFlags.descriptor:
                Scripted.unary(
                    Flipcash_Account_V1_GetUnauthenticatedUserFlagsRequest.self,
                    Flipcash_Account_V1_GetUnauthenticatedUserFlagsResponse.self
                ) { _, _ in
                    .with { $0.result = .ok; $0.userFlags = .init() }
                },
            Flipcash_Account_V1_Account.Method.Login.descriptor:
                Scripted.unary(Flipcash_Account_V1_LoginRequest.self, Flipcash_Account_V1_LoginResponse.self) { _, _ in
                    .with {
                        $0.result = .ok
                        $0.userID = .with { $0.value = userID }
                    }
                },
            Flipcash_Profile_V1_Profile.Method.GetProfile.descriptor:
                Scripted.unary(Flipcash_Profile_V1_GetProfileRequest.self, Flipcash_Profile_V1_GetProfileResponse.self) { request, _ in
                    .with {
                        $0.result = .ok
                        $0.userProfile = .with {
                            $0.userID = request.userID
                            $0.displayName = "Scripted User"
                        }
                    }
                },
            // The scripted server accepts any intent without reading or verifying it.
            Ocp_Transaction_V1_Transaction.Method.SubmitIntent.descriptor:
                Scripted.firstMessage(
                    Ocp_Transaction_V1_SubmitIntentRequest.self,
                    Ocp_Transaction_V1_SubmitIntentResponse.self
                ) { _ in
                    .with { $0.success = .with { $0.code = .ok } }
                },
        ]
    }
}
#endif
