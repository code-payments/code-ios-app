# Testing

## Framework: Swift Testing

```swift
import Testing
@testable import Flipcash

@Suite("Session Tests")
struct SessionTests {

    @Test("Sufficient funds returns correct amount")
    func sufficientFunds() {
        // Arrange
        let session = makeTestSession()

        // Act
        let result = session.hasSufficientFunds(for: amount)

        // Assert
        #expect(result == .sufficient(amount))
    }
}
```

## Running the App & Tests

Use the project scripts — they encode the correct scheme and destination, and when xcsift is
installed (`brew install xcsift`) they pipe the log through `xcsift -f toon`, which keeps errors,
test results, and a warning count. A cold build of `main` reports about 100 warnings, so add `-w`
(the full warning list) only when you're checking whether your change added one. A raw log is tens
of thousands of tokens that stay in context for the rest of the session. `RAW_XCODEBUILD=1` gets the
full log. When you run `xcodebuild` directly, filter it yourself: `set -o pipefail; xcodebuild …
2>&1 | xcsift -f toon`.

- **Build the app:** `./Scripts/build.sh` (generic iOS) or `./Scripts/build.sh --device [name]` (paired physical iPhone; defaults to `$FLIPCASH_DEVICE`). `--install [name]` also installs and launches the build on that device
- **Targeted tests (for your changes):** `./Scripts/test.sh <Target>/<Suite>[/<TestName>] [...]` — runs on this checkout's own simulator (below)
  - One suite: `./Scripts/test.sh FlipcashCoreTests/ExchangedFiatTests`
  - Multiple suites: `./Scripts/test.sh FlipcashCoreTests/ExchangedFiatTests FlipcashCoreTests/FiatTests`
  - One test: `./Scripts/test.sh FlipcashCoreTests/ExchangedFiatTests/myTestCase()` (a Swift Testing test ID ends in `()`)
  - Pass each identifier as its own argument; a list in one quoted string matches nothing. The script fails when no test ran or every test skipped, and prints the result bundle's path and the test count it read from it
  - On CI's simulator: `./Scripts/test.sh --ci-destination <Target>/<Suite> [...]` (see [Matching CI](#matching-ci))
- **Full `AllTargets` suite is the user's job** — don't run it. If you think it's required before declaring work done, list it under **Blocked on me** in the end-of-run report and finish the rest.

### One simulator per checkout

Every worktree builds the same bundle ID. On a shared simulator, a second session's install makes
`installcoordinationd` terminate the running test host. xcodebuild then reports "Restarting after
unexpected exit, crash, or test timeout" and fails whichever test was in flight, usually a slow one
such as `ExtensionStoreTests/busyLockGivesUp`, and no crash report is written. So `Scripts/test.sh`
runs on `Flipcash Tests <checkout dir>`, an iPhone 17 it creates on first use. A raw `xcodebuild`
against `name=iPhone 17` (the `/verify` and `/release` skills do this) can still run into the
problem. When a test host dies with no crash report, check how it exited:

```bash
xcrun simctl spawn <udid> log show --last 1h --style compact \
  --predicate 'process == "launchd_sim" AND eventMessage CONTAINS "com.flipcash.app.ios" AND eventMessage CONTAINS "exited with exit reason"'
```

`OS_REASON_RUNNINGBOARD` with `explanation:installcoordinationd` means another install replaced
the app; the test did not crash. `Scripts/prune-orphan-deriveddata` deletes the simulators of
removed worktrees along with their DerivedData.

### Matching CI

The "Large text" workflow pins its simulator in `.github/workflows/large-text.yml`
(`CI_SIMULATOR_DEVICE`, `CI_SIMULATOR_RUNTIME`, and the Xcode it was set for, `CI_XCODE_VERSION`).
Snapshots and audit findings change with the runtime, so a default `test.sh` run (iPhone 17 on the
newest runtime) can disagree with CI. `./Scripts/test.sh --ci-destination <ids>` reads those values
and runs on `Flipcash CI <device> <checkout dir>`. It prints the `xcrun simctl create` command when
that simulator doesn't exist, warns when your Xcode isn't `CI_XCODE_VERSION`, builds into the same
DerivedData as a default run, and prints each target and test as it goes (the full log sits beside
the result bundle), so a cold build doesn't look hung.

### Large-text audit

`FlipcashUITests/Audit` runs the AX5 accessibility audit (Dynamic Type and clipped text). It skips
without `TEST_RUNNER_FLIPCASH_AUDIT=1`; `test.sh` sets it when an identifier names a
`LargeTextAudit` suite. Each finding must be listed in
`FlipcashUITests/Audit/LargeTextAuditBaseline.tsv` with the PR or issue that owns its fix. The
test fails on a finding that isn't listed, and on a listed one that's gone, so the PR that fixes a
finding deletes its line. Run it as CI does:

```bash
./Scripts/test.sh --ci-destination FlipcashUITests/LargeTextAuditSignedOutTests \
  FlipcashUITests/LargeTextAuditSignedInTests FlipcashUITests/LargeTextAuditGroupMoneyTests
```

`./Scripts/audit-issues.sh <xcresult>` prints every finding in a result bundle, one per line,
sorted: screen, audit type, element, description, and `KNOWN`, `NEW` or `GONE`. `test.sh` runs it
after an audit; CI's "List audit findings" step prints the same list. xcsift shows only the first
failure, so read the findings from this script instead.

### Comparing two builds

A Debug `Flipcash.app` loads `FlipcashUI`, `FlipcashCore` and the other package frameworks from
DerivedData's `Build/Products/Debug-iphonesimulator/PackageFrameworks`, not from its own
`Frameworks/`. That `LC_RPATH` comes before `@executable_path/Frameworks`
(`otool -l Flipcash.app/Flipcash | grep -A2 LC_RPATH`), so a copy of the app set aside before the
next build runs the next build's package code. In the #1312 bench, both arms of an A/B run loaded
the same `FlipcashUI` this way.

For an A/B comparison, build each arm in its own DerivedData, or delete that rpath from every
Mach-O in each copy (`install_name_tool -delete_rpath`) and re-sign it ad hoc (`codesign -f -s -`).
On every run, check which image loaded: `vmmap <pid> | grep FlipcashUI`.

### Test plans

- **`AllTargets`** (scheme default) — all three test targets, no sanitizers. `Scripts/test.sh`
  passes no `-testPlan`, so targeted runs land here.
- **`Sanitizers`** — `FlipcashTests` + `FlipcashCoreTests` under Thread Sanitizer:
  `xcodebuild test -scheme Flipcash -destination 'platform=iOS Simulator,name=iPhone 17' -testPlan Sanitizers`

**`Sanitizers` is a release gate and must exit 0** ([the release skill](../skills/release/SKILL.md)
step 6a). Race reports go to the host app's stderr, not the xcodebuild log, so capture them with
`TEST_RUNNER_TSAN_OPTIONS=log_path=…`. Hosted unit tests never send live RPCs: in the unit-test
host `Container` builds its clients on `Network.offline` (as do `Client.mock` and `FlipClient.mock`),
which opens no connection and fails every RPC locally with `failedPrecondition`, logged by
`flipcash.offline-transport`. A test that needs a response stubs it; it can't reach a server.
Live traffic used to trip a TSan false positive inside swift-nio's `ByteBuffer`; details in
[2026-11-12-tsan-nio-bytebuffer-race.md](../plans/2026-11-12-tsan-nio-bytebuffer-race.md).
Still guard anything that fetches on a timer or at launch with `Container.isRunningUnitTests`,
so the offline failures don't repeat for the whole run.

TSan came off the UI tests first, where its runtime crashes during XCUITest's accessibility
snapshots. That crash is inside the sanitizer, not app code. Details, evidence, and
repro steps in [2026-08-25-tsan-ui-test-crash.md](../plans/2026-08-25-tsan-ui-test-crash.md).
Don't move TSan back onto `AllTargets` without re-checking that analysis against the current Xcode.

**`swift test` works in `FlipcashCore` only.** It and `FlipcashCoreVectors` declare `.macOS`, so `swift test` builds and runs their suites on the macOS host. Every other package (`FlipcashUI`, `FlipcashAPI`, `CodeScanner`, `CrossPlatformVectors`) is iOS-only and cannot be tested that way.

A macOS run has no app bundle, so anything reading `Bundle.main` sees nil — `AppMeta` returns `AppMeta.unknown` instead of trapping. A test that needs a real bundle value belongs in a simulator run.

`./Scripts/test.sh` (the `Flipcash` scheme on the iOS Simulator) stays the check that counts, because it runs on the platform we ship. Treat `swift test` as a fast inner loop for pure-logic suites, not a substitute for it.

For paired-device builds, see [Xcode MCP Server](quick-reference.md#xcode-mcp-server).

## Test Naming

- Use descriptive names that explain the scenario
- Format: `func methodName_scenario_expectedResult()` paired with `@Test("description")` for the display name

## Test the Actual Implementation

**NEVER recreate functionality in tests.** Always test the actual implementation:

```swift
// ❌ BAD: Recreates the logic, proves nothing about the real code
@Test func testTotalBalance() {
    let sum = balance1.converted.decimalValue + balance2.converted.decimalValue
    let total = Quarks(fiatDecimal: sum, ...)
    #expect(total.formatted() == "$8.10")  // Tests nothing real
}

// ✅ GOOD: Tests the actual Session.totalBalance implementation
@Test func testTotalBalance() {
    let session = makeTestSession(balances: [balance1, balance2])
    let total = session.totalBalance
    #expect(total.converted.formatted() == "$8.10")
}
```

If the code under test is difficult to call directly, create test support extensions or mock dependencies rather than duplicating the logic.

**A fake replaces only the network edge.** What it writes goes through the production store step
(for balances, `Session.storeBalances`), and it never waits for state the live path doesn't wait
for. A wait or poll inside a test double must point at the production line that makes it true, or
it goes. The collection-funding fake once spin-waited for `session.balances` to catch up, which hid
the stale read that made a device payment start the same conversion twice (#1295).

**A state several entries reach gets one test per entry and one per exit.** Each entry test asserts
where the state is presented; each exit test asserts the page shown after the state ends, through
to the dismiss. "Finishing Payment" was tested entry by entry, and no test checked the page after
it ended, so the Request button's full-screen version and the Swipe to Pay redraw after it both
shipped (#1294).

## Test Support Extensions

**Keep production code clean** - test-only helpers belong in the test target:

```swift
// ❌ BAD: Adding #if DEBUG to production code
// Flipcash/Core/Controllers/RatesController.swift
#if DEBUG
func configureTestRates(...) { ... }
#endif

// ✅ GOOD: Extension in test target
// FlipcashTests/TestSupport/RatesController+TestSupport.swift
extension RatesController {
    func configureTestRates(...) { ... }
}
```

Place test support extensions in `FlipcashTests/TestSupport/` using the naming pattern `{Type}+TestSupport.swift`.

## Store Tests

- **A fresh store:** `Database.makeTemp()` or `Database(url:)` on a new path creates every unit at its
  current version, as `Database.mock` does. Remove it with `Database.removeTemp(at:)`.
- **A store as users have it:** open a copy, never the file in `FlipcashTests/StoreFixtures/`.
  `StoreFixtureCopy()` copies `store_fixture_v71.sqlite` into a fresh temp directory;
  `StoreFixtureV71` holds the typed reads it must still return. The fixture is a WAL file with no
  `-shm`, so a read-only `Connection` on it fails: probe it with `StoreTesting.openRaw(_:)`, which opens read-write.
- **A pending step or a bumped cache unit:** pass a `StoreSchema` to `Database(url:schema:)`.
  `StoreTesting` (`FlipcashTests/TestSupport/StoreTesting.swift`) builds registries with injected
  steps and bumped units, stamps versions, and counts rows.
- **The app's open path:** build a `StoreOpener` with its own `UserDefaults` suite, scratch directory
  and `report` closure, and `lockRetries: 0` where a held lock would otherwise wait out every retry.
  Tests share the host app's standard defaults, so never count failures there.
- **A store change:** add a `StoreBaseline.entries` row for the unit's new version, and a test that
  the fixture copy reaches it with durable rows intact.

## UI Tests That Send Messages

UI test sends are real: they reach the server and every member of the chat. The standing XCTests
account belongs to public groups, so a send there posts to real people.

- Send only into the XCTests ↔ Brandon McAnsh tip DM (opened through
  `TipsUIScreen.sendTargetDMRow()`) or the "XCTest Bed" group. Find the target by name; when it
  is missing, skip, and never fall back to another row.
- Never post to any other group from a test, or while driving the app on the standing account,
  unless the user approves that send.

## CI Compatibility

**All tests must work on both Xcode Cloud and locally.** Never use APIs that are sandboxed or unavailable on Xcode Cloud:

- ❌ `Process` / `ProcessInfo` for shelling out (sandboxed on Xcode Cloud)
- ❌ `xcrun simctl` from within tests
- ❌ Host-only filesystem access
- ✅ `UIPasteboard`, `XCUIApplication`, `XCUIElement` — standard XCUITest APIs

**CI runs FlipcashTests serially** (`-parallel-testing-enabled NO` in the "App tests" step of `vectors.yml`, matching `Scripts/test.sh`). In parallel, every case starts at once in one test host, and on the 3-core runner a case can wait 60 s+ for the main actor or the cooperative pool. That wait counts against `.timeLimit` and any elapsed-time check. Don't turn parallel testing back on there. Instead of a wall-clock bound in a new test, assert the order of events (hold the operation on a gate the test opens) or inject a clock (`ImmediateClock`, `ManualInstantClock`).

## Regression Tests

**Every crash fixed from Bugsnag (or similar) gets a dedicated regression test** in `FlipcashTests/Regressions/`, reproducing the crash path and **observed failing on the unfixed code first**. Naming, suite conventions, and the false-green traps (windowing, live-cell reads) live in [`.claude/skills/triage/references/regression-tests.md`](../skills/triage/references/regression-tests.md).
