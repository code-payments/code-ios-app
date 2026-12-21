//
//  Network.swift
//  FlipchatServices
//
//  Created by Dima Bart.
//  Copyright © 2021 Code Inc. All rights reserved.
//

import Foundation

/// The servers a client talks to.
public enum Network: Sendable, Hashable {
    /// The production servers.
    case mainNet
    /// No servers: a client opens no connection and every RPC fails locally with `failedPrecondition`.
    case offline
    #if DEBUG
    /// A ``ScriptedServer`` on loopback at `port`, serving both APIs over plaintext. UI tests only.
    case scripted(port: Int)
    #endif
}

extension Network {

    /// A server's address.
    struct Endpoint: Equatable, Sendable {
        let host: String
        let port: Int
        /// Whether the connection skips TLS, which only a loopback scripted server does.
        var isPlaintext = false
    }

    /// The server for the Flipcash API, or nil on a network without servers.
    var core: Endpoint? {
        switch self {
        case .mainNet: Endpoint(host: "fc-v2.api.flipcash-infra.net", port: 443)
        case .offline: nil
        #if DEBUG
        case .scripted(let port): Endpoint(host: "127.0.0.1", port: port, isPlaintext: true)
        #endif
        }
    }

    /// The server for the payments (OCP) API, or nil on a network without servers.
    var payments: Endpoint? {
        switch self {
        case .mainNet: Endpoint(host: "ocp-v2.api.flipcash-infra.net", port: 443)
        case .offline: nil
        #if DEBUG
        case .scripted(let port): Endpoint(host: "127.0.0.1", port: port, isPlaintext: true)
        #endif
        }
    }
}
