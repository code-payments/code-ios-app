# Technology Stack, Setup & Tooling

## Getting Started

Open `Code.xcodeproj` in Xcode 16.x. Swift packages resolve automatically on first open. Build and run the `Flipcash` scheme.

## Protos: consumed, not generated here

This repo no longer vendors `.proto` files or runs protoc. The generated Swift ships from two
published packages, and `FlipcashAPI` is a thin umbrella that `@_exported import`s both so
`import FlipcashAPI` keeps working:

| Module | Package | Contract |
|---|---|---|
| `OCPClientProtocol` | [`ocp-client-protocol`](https://github.com/code-payments/ocp-client-protocol) | `ocp-protobuf-api` |
| `Flipcash2ClientProtocol` | [`flipcash2-client-protocol`](https://github.com/code-payments/flipcash2-client-protocol) | `flipcash2-protobuf-api` |

Android consumes the Kotlin half of the same two packages, so both apps now generate from one
place instead of each vendoring the contract.

**To pick up a contract change:** sync and release it in the client-protocol repo (its README has
the steps), then bump the pin with `./Scripts/bump-contract.sh <ocp|flipcash2> <version>`. Run it
only after the tag is published: it checks with `git ls-remote`, edits the pin in
`FlipcashAPI/Package.swift`, re-resolves with the local-override env vars unset, and stages both that
file and the workspace `Package.resolved`. Xcode Cloud resolves only from `Package.resolved` and will
not update it, so the pre-commit hook rejects a commit where the staged pin and the staged
`Package.resolved` version disagree. Nothing in this repo needs protoc, swift-protobuf, or the
grpc-swift plugin installed.

## Required Technologies

| Technology | Version/Notes |
|------------|---------------|
| Swift | 6.0 (language mode); Xcode toolchain 16.x |
| iOS Minimum | 18.0 |
| UI Framework | SwiftUI (primary), UIKit (AppDelegate, navigation) |
| Testing | Swift Testing (`import Testing`) |
| Database | SQLite via SQLite.swift (fork, see below) |
| Networking | gRPC via grpc-swift 2 (GRPCCore + Network.framework TransportServices) |
| Crypto | Ed25519 via CodeCurves |

## Package Structure

```
Flipcash/          # Main app - focus here
FlipcashCore/      # Business logic, models, clients
FlipcashUI/        # UI components, theme
FlipcashAPI/       # umbrella over the two published contract packages
CodeCurves/        # Ed25519 cryptography
CodeScanner/       # C++/OpenCV circular code scanning (see below)
```

## SQLite.swift Fork

**We use a fork of SQLite.swift** (`dbart01/SQLite.swift`), not the official `stephencelis/SQLite.swift`. The fork is pinned to `master` branch and adds two changes on top of the official `0.15.4` base:

1. **Upsert WHERE clause fix** — moves `whereClause` after `DO UPDATE SET` (the official repo places it before `ON CONFLICT`, producing invalid SQL for filtered upserts like `table.filter(...).upsert(...)`)
2. **Custom dispatch queue injection** — adds a `queue:` parameter to `Connection.init` so callers can supply their own `DispatchQueue`
3. **Public `Setter` access (pending)** — `Setter.column` and `Setter(excluded:)` need to be made `public` so callers can build custom ON CONFLICT SET clauses (e.g., `COALESCE(excluded.column, column)` for conditional upserts). See `Database+Balance.swift` TODO.

**Do not switch to the official repo** without verifying:
- Filtered upserts still generate valid SQL
- `Connection.init(queue:)` is no longer needed
- Custom SET clause building still compiles

## CodeScanner Project

C++ library for encoding, decoding, and scanning custom circular 2D codes ("Kik Codes"). Uses OpenCV 4.10.0 and a bundled ZXing Reed-Solomon subset.

- **Location:** `CodeScanner/`
- **Public API:** `CodeScanner/CodeScanner/Code.h` (`KikCodes` class — encode, decode, scan)
- **Used by:** `CodeExtractor.swift`, `CashCode.Payload+Encoding.swift`
- **Full spec:** `.claude/spec.md` (API details, build docs, OpenCV upgrade history)
- **Updating OpenCV:** `cd CodeScanner && ./Scripts/build_opencv.sh --version <version>`

## Orphaned DerivedData Pruning

Every git worktree builds into its own `~/Library/Developer/Xcode/DerivedData/<Name>-<hash>`
folder (Xcode keys on the checkout's path), and `git worktree remove` does **not** delete it.
These orphans accumulate silently and can reach tens of GB across a handful of worktrees.

- **Manual:** `Scripts/prune-orphan-deriveddata` (`--dry-run` to preview). It deletes only folders
  whose recorded `WorkspacePath` no longer exists on disk, so live checkouts and Xcode's shared
  caches are never touched. DerivedData is a pure cache — anything pruned is rebuilt on next build.
  It also deletes `Scripts/test.sh`'s `Flipcash Tests <dir>` simulators when no worktree of this
  repo has that directory name, skipping any that are booted.
- **Idle checkouts:** `Scripts/prune-orphan-deriveddata --idle-days 14` also deletes the folders of
  checkouts that still exist but haven't been built or opened in Xcode for 14 days
  (`LastAccessedDate` in the folder's `info.plist`). The next build in such a checkout is cold.
- **Automatic:** wire it to a Claude Code hook (`PostToolUse` filtered to `git worktree remove`,
  plus `WorktreeRemove`) in your gitignored `.claude/settings.local.json` so it runs on every
  worktree removal. The exact hook block is in the script's header comment.

## CI & Release Build Caching (Monitor)

Release and CI builds rely on Xcode 26+ Content-Addressable Compilation Caching (`COMPILATION_CACHE_ENABLE_CACHING = YES` in `Code.xcodeproj/project.pbxproj` — note: **not** `COMPILATION_CACHING`, which is a no-op typo) combined with `SWIFT_COMPILATION_MODE = singlefile` (`-O`, `dwarf-with-dsym`, `EAGER_LINKING = YES`).

- **Why non-clean CAS archives are safe:** `xcodebuild archive` always wipes `ArchiveIntermediates/<Scheme>/` and creates a fresh `.xcarchive` on every run, so stale resources, plists, or signatures cannot leak from prior builds. `CompilationCache.noindex` keys every compiled object on a cryptographic hash of all inputs (compiler binary, SDK headers, flags, build/marketing version, module interfaces, and source bytes) — any mismatch misses the cache and compiles fresh.
- **GitHub Actions cache layout:**
  - `spm-<os>-<pkg-hash>` — single shared SwiftPM checkout/artifact cache (`-clonedSourcePackagesDirPath .spm`) reused across `vectors.yml`, `sanitizers.yml`, `large-text.yml`, `package-resolved.yml`, and `deploy.yml` (`builder: github-actions`).
  - `app-dd-v2-<os>-<env_id>-<pkg-hash>-<sha>` and `tsan-dd-v2-...` — image-pinned (`Scripts/ci-env.sh` includes Xcode build + SDK `module.modulemap` mtime to prevent cross-image Clang PCM crashes) and pruned by `Scripts/ci-prune-derived-data.sh`.
  - `release-cas-v1-<os>-<env_id>-<pkg-hash>-<sha>` — `CompilationCache.noindex` only (~550 MB compressed), used by `deploy.yml` when `builder: github-actions` is selected.
- **macOS runner variable:** `Build Flipcash`, the `Flipcash tests` shards, `UI smoke tests` and `Large text` run on `vars.IOS_MACOS_RUNNER` (default `macos-15`; pull requests from forks always use `macos-15`). Set `IOS_MACOS_RUNNER` (e.g. `blacksmith-6vcpu-macos-15`) and `IOS_XCODE_VERSION` (e.g. `26.3`, read by `Scripts/ci-env.sh` as `CI_XCODE_PIN`, and passed only to jobs that run on `IOS_MACOS_RUNNER`) together, and unset them together. The `Vectors` and TSan jobs stay on `macos-15`. `env_id` differs per runner image, so the first runs after a switch build cold. Blacksmith runners use Blacksmith's own cache store (per its docs), not GitHub's: `app-dd-v2-*` and `spm-*` saved by main's `Build Flipcash` are then invisible to fork PRs and to the jobs left on `macos-15`.
- **What to monitor periodically:**
  - **GitHub Actions 10 GB cache cap & 7-day expiry:** check `gh api repos/code-payments/code-ios-app/actions/cache/usage`. Staying well under 10 GB prevents `spm-*` and `release-cas-v1-*` eviction; `release-cas-v1-*` expires if unused for 7 days (a single build re-seeds it).
  - **Xcode Cloud Archive settings:** keep **Clean** unchecked and **Xcode 26+** selected in App Store Connect so Apple persists `CompilationCache.noindex` across builds.
  - **`deploy.yml` `github-actions` fallback:** requires either `CREDENTIALS_REPO_SSH_KEY` (read-only deploy key for `code-payments/code-app-credentials`, zero maintenance) or `SECRETS_XCCONFIG` (base64 `Configurations/secrets.local.xcconfig`) in GitHub repository secrets. Pass `clean: true` on `workflow_dispatch` to bypass CAS for a 100% from-scratch archive.
