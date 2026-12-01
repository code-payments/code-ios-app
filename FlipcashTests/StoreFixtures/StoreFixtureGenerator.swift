//
//  StoreFixtureGenerator.swift
//  FlipcashTests
//

import Foundation
import Testing
import SQLite
import FlipcashCore
import FlipcashStore
@testable import Flipcash

/// Writes the v71 store fixture and the baseline fingerprints to a host directory.
///
/// Skipped unless `TEST_RUNNER_FLIPCASH_STORE_FIXTURE_DIR` names that directory; xcodebuild strips the
/// prefix before the variable reaches the test process.
@Suite("Store fixture generator", .serialized, .enabled(if: StoreFixtureOutput.directory != nil))
struct StoreFixtureGenerator {

    @Test("writes the baseline fingerprints of a fresh store")
    func writeBaselineFingerprints() throws {
        let directory = try #require(StoreFixtureOutput.directory)
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }

        var source = ""
        for unit in StoreUnit.allCases {
            let fingerprint = try StoreFingerprint.read(unit, from: database.reader)
            let body = fingerprint
                .split(separator: "\n", omittingEmptySubsequences: false)
                .map { "            \($0)" }
                .joined(separator: "\n")
            source += "        Entry(.\(unit.rawValue), version: 1, \"\"\"\n\(body)\n            \"\"\"),\n"
        }
        try source.write(to: directory.appendingPathComponent("baseline-entries.swift.txt"), atomically: true, encoding: .utf8)

        let version = try database.reader.scalar("SELECT sqlite_version()") as? String
        try (version ?? "unknown").write(to: directory.appendingPathComponent("sqlite-version.txt"), atomically: true, encoding: .utf8)
    }

    @Test("writes the v71 fixture through the store's write paths")
    func writeFixture() throws {
        let directory = try #require(StoreFixtureOutput.directory)
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }

        try StoreFixtureV71.write(to: database)

        // `close()` runs `wal_checkpoint(TRUNCATE)`, so the main file alone holds every row.
        try database.close()

        let destination = directory.appendingPathComponent("\(StoreFixtureV71.resourceName).sqlite")
        if FileManager.default.fileExists(atPath: destination.path) {
            try FileManager.default.removeItem(at: destination)
        }
        try FileManager.default.copyItem(at: url, to: destination)
    }
}

/// The host directory the generator writes to, read from the test process's environment.
enum StoreFixtureOutput {
    static var directory: URL? {
        ProcessInfo.processInfo.environment["FLIPCASH_STORE_FIXTURE_DIR"].map { URL(fileURLWithPath: $0, isDirectory: true) }
    }
}
