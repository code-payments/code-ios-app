# Access Key backup prompt and simplified push prompts (iOS)

Spec: orchestrator `docs/specs/account/access-key-backup-and-push-prompts.md` (frozen at 93a6f43).
Android ports this diff, so every rule lives in a pure type with Swift Testing coverage and the
views only feed it inputs.

## Units

| Unit | File | Rows |
|---|---|---|
| `AccessKeyBackupRecord` + `AccessKeyBackupPolicy` (migration, funding latch, eligibility, presentation) | `Flipcash/Core/Controllers/AccessKeyBackup/AccessKeyBackupPolicy.swift` | A1, A2 |
| `AccessKeyBackupCoordinator` (`@Observable`, one `let` on `SessionContainer`) | `.../AccessKeyBackup/AccessKeyBackupCoordinator.swift` | A2, A3, B5 |
| `PushAskPolicy` (B5 gate), `NotificationsCardCadence` (B4), `FirstMessagePushAsk` (B3) | `Flipcash/Core/Controllers/PushPrompts/*.swift` | B3, B4, B5 |
| `NotificationsOffCard` (FlipcashUI) | `FlipcashUI/Sources/FlipcashUI/Views/NotificationsOffCard.swift` | B4 UI |
| `AccessKeyBackupPromptScreen` | `Flipcash/Core/Screens/Onboarding/AccessKeyBackupPromptScreen.swift` | A4–A6a |

## Decisions (deviations named in the PR / report)

- **Flag storage.** Not on `Keychain.userAccount`: `SessionAuthenticator.swift:147` rebuilds
  `UserAccount` through `AccountManager.set(keyAccount:userID:)` on every relaunch, which would
  drop the flag (row 6). `historicalAccounts` is iCloud-synced, which would carry `false` to a
  new device (row 16). A new non-synced Keychain map `SecureKey.accessKeyBackups`, keyed by owner
  base58, in `AccountManager`'s private Keychain extension. Missing entry reads as backed up.
  The record also persists the "funded at least once" latch, so a pending prompt survives a kill.
- **Migration gap.** `OnboardingViewModel.completeOnboardingAndLogin` clears
  `startedInGroupMoney` (`setStartedInGroupMoney(false)`), so a Group Money account that finished
  onboarding before this release has no trace left: rows 4 and 17a cannot pass. Implemented
  literally; raised with the orchestrator.
- **No flag.** `groupMoneyUI` is gone from main (#1383), so Group Money onboarding is the only
  onboarding and there is one shell. Eligibility and the B2 Add Money hold read only the stored
  record: only creation and the A1 migration write `required`. The Groups-root surface is the
  `.chat` tab root with nothing pushed or presented. The A1 migration still reads the
  `startedInGroupMoney` marker, which creation writes, to tell accounts made before Group Money
  apart.
- **Cover host.** `.fullScreenCover` on `ContainerScreen`'s logged-in `ZStack`. SwiftUI cannot
  present it while a router sheet is up, so an open sheet or bill holds the prompt until it closes.
- **Row 3.** `PaymentRequestPayment.addAndPay` opens a direct-payment window on the coordinator;
  balance updates inside it (plus a short tail) do not latch funding.
- **A4 step 5.** Auto-write on foreground only after a refused tap, so the Photos alert's own
  inactive/active bounce cannot double-write.
- **B2/B5.** One gate in front of the four transaction asks, B3 and the card. The "Notify Me"
  buttons hide while gated (the spec draws nothing for that state).
- **B1.** Removing the push step also removes the fresh-install reopen reason in
  `OnboardingProgress.launchRoute`; resume tests updated.
- **Analytics.** The events need `/propose-analytics-event` against
  `code-android-app/libs/analytics-events/events.toml`; the worker brief forbids touching that
  repo, so the events are reported, not sent.
- **Card recipe.** `TutorialChecklistCard` no longer exists (catalog drift); the card copies the
  `backgroundRow` recipe from `UsernameProgressCard`.
