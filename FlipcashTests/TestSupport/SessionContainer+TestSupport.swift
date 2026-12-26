//
//  SessionContainer+TestSupport.swift
//  FlipcashTests
//
//  Created by Raul Riera on 2026-04-22.
//

import Foundation
import FlipcashAPI
import FlipcashCore
import FlipcashStore
@testable import Flipcash

extension SessionContainer {

    /// One seeded balance: the mint's metadata, the quarks held in it, and the USD paid for them.
    ///
    /// Spell this type out at the call site rather than writing `.init(...)`. Swift 6.1 — what
    /// CI's Xcode builds, one minor version behind a current dev machine — cannot resolve
    /// `.makeLaunchpad` and an arithmetic quark literal through an inferred array element: it
    /// defaults the product to `Int` and reports it against `UInt64`, and the failed binding
    /// then poisons every later use of the container.
    struct Holding {
        let mint: MintMetadata
        let quarks: UInt64
        var costBasis: Double = 0
    }

    /// Builds a `SessionContainer` backed by an isolated on-disk SQLite
    /// database pre-populated with the given holdings via the real
    /// `Database.insert(mints:date:)` and `Database.insertBalance(...)`
    /// APIs. `Session.init` reads those balances through `Updateable`
    /// at construction, so the returned container's `session.balances`
    /// reflects the seed on the first access.
    ///
    /// Pass `limits` to also seed `session.limits` — useful for view
    /// models that gate on `sendLimitFor(currency:)` (the limits
    /// Updateable also loads at Session init, so this must run before
    /// the Session is constructed).
    ///
    /// Each call produces an independent database file so tests don't
    /// share balance state.
    @MainActor
    /// - Parameter mints: metadata to store with no balance row, as for an account the server
    ///   hasn't listed yet.
    /// - Parameter fundingDefaults: where collection payments persist; a throwaway suite unless
    ///   the test shares one with a relaunch.
    /// - Parameter storedProofs: verified rate proofs already on disk, as after a relaunch. The
    ///   proof service warm-loads them without publishing, so the rate cache doesn't see them.
    /// - Parameter userID: the signed-in user, for a seed that stores rows the viewer sent or owns.
    /// - Parameter historyFeed: what a history sync reads, in place of the offline client that fails every request.
    /// - Parameter container: the app container whose clients the session calls; offline unless the
    ///   test runs a scripted server.
    /// - Parameter owner: the account the session signs for; the mock one unless the test's server
    ///   knows another.
    /// - Parameter seed: writes more rows before any controller reads the database, as a relaunch
    ///   would find them.
    static func makeTest(
        holdings: [Holding],
        mints: [MintMetadata] = [],
        limits: Limits? = nil,
        fundingDefaults: UserDefaults? = nil,
        storedProofs: [Ocp_Currency_V1_VerifiedCoreMintFiatExchangeRate] = [],
        userID: UserID = UUID(),
        historyFeed: HistoryController.Feed? = nil,
        container: Container = .mock,
        owner: AccountCluster? = nil,
        seed: (Database) throws -> Void = { _ in }
    ) throws -> SessionContainer {
        let database = try Database(
            url: URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("give-test-\(UUID().uuidString).sqlite")
        )

        let now = Date.now
        try database.insert(mints: holdings.map { $0.mint } + mints, date: now)
        try database.transaction { db in
            for holding in holdings {
                try db.insertBalance(
                    quarks: holding.quarks,
                    mint: holding.mint.address,
                    costBasis: holding.costBasis,
                    date: now
                )
            }
        }

        if let limits {
            try database.insertLimits(limits)
        }

        if !storedProofs.isEmpty {
            try database.writeRates(storedProofs.map {
                StoredRateRow(currency: $0.exchangeRate.currencyCode.lowercased(), rateProto: try $0.serializedData())
            })
        }

        try seed(database)

        // One history controller on this database, as production wires it. Each `HistoryController.mock`
        // opens another SQLite file, and suites running in parallel exhaust the host's file descriptors.
        let ratesController = RatesController(container: container, database: database)
        let historyController = historyFeed.map { HistoryController(database: database, feed: $0) }
            ?? HistoryController(container: container, database: database, owner: .mock)
        let session = Session(
            container: container,
            historyController: historyController,
            ratesController: ratesController,
            database: database,
            keyAccount: .mock,
            owner: owner ?? .init(
                authority: .derive(using: .primary(), mnemonic: .mock),
                mint: .mock,
                timeAuthority: .usdcAuthority
            ),
            userID: userID
        )

        return SessionContainer(
            session: session,
            database: database,
            client: container.client,
            walletConnection: .mock,
            ratesController: ratesController,
            historyController: historyController,
            pushController: .mock,
            contactSyncController: ContactSyncController(client: container.flipClient, database: database, owner: .mock),
            flipClient: container.flipClient,
            fundingDefaults: fundingDefaults ?? UserDefaults(suiteName: "SessionContainer.makeTest.\(UUID().uuidString)")!
        )
    }
}
