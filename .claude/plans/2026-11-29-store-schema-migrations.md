# Store schema migrations

Status: design for review. Nothing here is implemented. Code references are at `794950c41`,
which is `main` at the time of writing and the commit the perf evidence was read at.

## The problem

Any difference between the recorded schema version and `Database.schemaVersion` (71,
`Database.swift:224`) deletes the whole store:

```swift
// Flipcash/Core/Session/DatabaseStore.swift:78-84
let userVersion = (try? Database.userVersion(files: files)) ?? 0
let currentVersion = Database.schemaVersion
if currentVersion != userVersion {
    try Database.deleteStore(files: files)
```

`try?` turns a missing version file, an I/O error and unparseable contents into `0`, so all
three delete the store too. A downgrade deletes it as well. The version was bumped by 34 commits
since 08-01 (perf evidence, `ios-s1-c2-c3.md`), and every bump is a full resync for every user
that also throws away what only this device holds: chat history older than the newest page,
which comes back only by paging, the per-conversation catch-up cursor, group key envelopes, and
contact sync state.

There is a second delete path in the App Group move (`StoreMigration.swift`):

1. `:79` moves the version file to the App Group container, then `:80` moves the database.
2. If `:80` fails, `:89-91` discards everything at the destination, including the version file it
   just moved. The legacy database is still there, but it no longer has a version file.
3. `DatabaseStore` reads no version at the destination, treats it as 0, and creates a fresh store
   there (`DatabaseStore.swift:78-86`).
4. On the next launch the destination exists, so `:59-64` treats it as authoritative and sweeps
   the legacy database.

The notification extension adds a window of loss on every bump. It refuses to touch a store whose
version file doesn't match its own (`ExtensionStore.swift:68-71`), and the app is the only thing
that rewrites the file, so every push that arrives between an update and the next app launch is
dropped from the store (`NotificationService.swift:794-797`).

## Units

Every table belongs to exactly one unit. A unit is the thing that has a version, migrates, or gets
rebuilt. Durable units migrate in place and are never dropped by a version change. Cache units are
dropped and recreated when their version changes, and sync refills them.

All 26 tables are created in `Schema.swift:510` (`createTablesIfNeeded`), with two indexes
(`paymentRequest.conversationID` at `:654`, `conversation_member.conversationId` at `:821`).
Nothing else in the repo creates tables, indexes, triggers or virtual tables. No foreign key
crosses units; the only foreign keys are the activity side tables pointing at `activity`.

| Unit | Kind | Tables |
|---|---|---|
| `chat` | durable | `conversation`, `conversation_message`, `conversation_member`, `conversation_history_gap` |
| `groupKeys` | durable | `groupKeyEnvelope` |
| `contacts` | durable | `contact_sync_state`, `local_contacts_snapshot` |
| `activity` | cache | `activity`, `cashLinkMetadata`, `swapMetadata`, `boostedReaction`, `requestedPayment`, `returnedPayment` |
| `rates` | cache | `rate`, `verified_rate` |
| one unit per table | cache | `balance`, `mint`, `limits`, `verified_reserve`, `profile`, `user_profile`, `userFlags`, `blocklist`, `flipcash_contact`, `group_membership`, `paymentRequest` |

The four `chat` tables share a unit because their rows depend on each other. A history gap's
bounds are message ids, and the rows below a gap are only meaningful together with the gap
(`Database+Conversations.swift:592-601`, `:621-631`). Migrating one without the other would show
a broken transcript as contiguous.

`activity` and its side tables share a unit because the side tables have foreign keys to it, and
because one writer fills all six from one server object.

`rate` and `verified_rate` share a unit because `rate` is refilled only for currencies whose fx
differs from the proofs warm-loaded out of `verified_rate` (`VerifiedProtoService.swift:54-65`,
`:96-104`; `allRates()` reads `verified_rate`, `Database+VerifiedProtos.swift:36-37`). If
`rate` were rebuilt while `verified_rate` kept its rows, every currency whose fx hasn't moved
would stay missing from `rate`.

### The activity tables are refilled in full

Their schema comments say "a snapshot from payment time" (`Schema.swift:117-118`, `:131-133`,
`:145-147`). The snapshot is taken by the server and returned with every history item. The device
never derives it:

- Every value comes from the server `Notification` (`Activity.swift:218-238`).
- The only writer is `insertActivities` (`Database+Activities.swift:332`), called only from
  `HistoryController.swift:134` (pending items refetched by id) and `:189` (history sync).
- With an empty `activity` table, `getLatestActivityID()` returns nil
  (`Database+Activities.swift:16-24`), which starts `syncHistory()` with no cursor
  (`HistoryController.swift:148-149`). The request is ascending from the start
  (`ActivityService.swift:31-36`: `order = .asc`, no paging token), and the loop pages until a
  short page (`HistoryController.swift:166-181`), so it reaches the oldest item.

Per table:

| Table | Written at | Refilled |
|---|---|---|
| `activity` | `Database+Activities.swift:342` (upsert) | yes, every history item |
| `cashLinkMetadata` | `:364` calls `insertCashLinkMetaData`, upsert `:426` | yes, from the item's `.cashLink` metadata |
| `swapMetadata` | `:368` calls `insertSwapMetadata`, upsert `:441` | yes, from the item's `.swap` metadata |
| `boostedReaction` | upsert `:377`, deleted when absent `:387` | yes, set or cleared on every write of the item |
| `requestedPayment` | upsert `:393`, deleted when absent `:402` | yes, same |
| `returnedPayment` | upsert `:408`, deleted when absent `:417` | yes, same |

None of the six moves to the migrate group.

### Drop-group refill

None of the cache tables needs a durable unit's state to refill: no delta cursor or "last synced"
value for them lives in a kept table or in `UserDefaults`. "Poller" is `Session.registerPoller`
(`Session.swift:640-651`), which ticks every 10 s, first at once, and restarts on foreground.

| Unit | Refilled by | Gap until then |
|---|---|---|
| `balance` | poller, `fetchBalance` (`Session.swift:700`, write `:722-735`) | empty wallet for one round trip |
| `mint` | `fetchBalance` for held mints; `fetchMintMetadata` on a miss (`Session.swift:827-839`) | send paths throw `vmMetadataMissing` until the poll lands (`Session.swift:1141`, `:1241`) |
| `limits` | poller, `fetchLimitsIfNeeded` (`Session.swift:664`) | one tick |
| `rates` | the live mint stream (`RatesController.swift:346-357`), started at `Session.swift:355` | USD instead of local currency until the first batch; the extension shows unconverted amounts |
| `verified_reserve` | the live mint stream, for subscribed mints (`VerifiedProtoService.swift:174`) | intents wait in `awaitVerifiedState` |
| `profile` | one fetch per launch, `startInitialFetches` (`Session.swift:341-346`) | see below |
| `user_profile` | fetched on a miss (`KnownAuthorDirectory.swift:129-131`, `NotificationService.swift:446-455`) | activity rows have no fetch on a miss (`ActivityAvatar.swift:243-252`) and show a monogram |
| `userFlags` | poller, `fetchUserFlagsIfNeeded` (`Session.swift:657`) | one tick |
| `blocklist` | full fetch at bootstrap and every foreground (`SessionAuthenticator.swift:1179`, `AppDelegate.swift:169`) | see below |
| `flipcash_contact` | `ContactSyncController.activate()`; an unchanged checksum still re-pulls the matched set (`ContactSyncController.swift:209-218`) | see below |
| `paymentRequest` | on a miss in any rendered window (`ConversationLoadCoordinator.swift:336-349`) and in the chat-list preview (`TipConversationsScreen.swift:607-612`); not tied to message pages | a `.loading` placeholder card (`PaymentRequests.swift:178`) |
| `group_membership` | the groups feed | departure detection breaks; next section |

Three rebuilds have effects that reach past their own table. All three happen today on every wipe;
this design makes them happen only when that unit is bumped.

- **`profile` blocks the `flipcash_contact` refill.** Contact sync is activated once, at
  bootstrap, and only if the stored profile is phone-verified (`SessionAuthenticator.swift:337-342`).
  After a rebuild the stored profile is nil at that point, because the fetch that writes it
  (`Session.swift:425`) is still in flight. Nothing else activates contact sync, and foreground
  sync is a no-op until it's activated (`ContactSyncController.swift:125-133`). So for the whole
  first session there are no "On Flipcash" contacts, and the kept `local_contacts_snapshot` isn't
  surfaced either, which drops address-book names from DM titles.
- **`profile` re-fires analytics.** `hasNewlyLinkedPhone(since: nil)` is true for any profile with
  a phone, so `Analytics.phoneNumberLinked()` fires again (`Session.swift:420-431`).
- **`blocklist` writes into `chat`.** Bootstrap reconciles hidden flags against the cached
  blocklist before refreshing it (`SessionAuthenticator.swift:1176-1179`). An empty cache
  un-hides every blocked DM, and `setHidden` persists that into the kept `conversation` row
  (`ConversationController.swift:76-93`). The refresh re-hides them through
  `onBlocklistChanged` (`SessionAuthenticator.swift:1174-1176`). If the refresh fails, they stay
  visible for the session.

The bootstrap returns the set of units it rebuilt, and the session uses it in two places:

- With `profile` rebuilt, contact sync is activated from `updateProfile` once the fetched
  profile is phone-verified, and the phone-linked event is skipped for that first fetch.
- With `blocklist` rebuilt, the bootstrap `reconcileHidden()` is skipped, and the first
  `onBlocklistChanged` does it.

The activation fix in `updateProfile` doesn't depend on the rest of this design, so it's listed as
its own PR below. Whether a first login on a new device hits the same gap hasn't been checked.

### `group_membership` should move into `chat` (open question 1)

It was approved as a cache table, but dropping it while `conversation` survives breaks departure
detection. The app seeds its joined-groups set from this table at hydrate
(`ConversationController.swift:758`, `ConversationStore.swift:602-604`), and a group the feed no
longer lists counts as departed only if it is in that set (`ConversationStore.swift:128-129`).
With the table emptied and the conversation rows kept, a group the user left on another device is
never in the set, so its row stays in the chat list behind the group gate. Today both tables are
wiped together, which is why this doesn't happen now.

The fix is to put `group_membership` in the `chat` unit. Until that's decided, the table above
keeps it as a cache unit.

### Optimistic sends are not stored today

The brief lists optimistic sends (`clientMessageID`, version 0) as rows that exist only in
`conversation_message`. At `794950c41` they don't reach the table: unsent text lives in memory
(`ConversationController.swift:3122-3133`, `FailedSendDrafts.swift:15-17`). Track B plans to
persist them. The table is in `chat` either way, for history and the cursor, and Track B's rows
will be covered by the same tests once they exist.

## Where the version lives

Versions move into the database, in a table the bootstrap owns:

```sql
CREATE TABLE store_version (
    unit       TEXT PRIMARY KEY,
    version    INTEGER NOT NULL,
    compatible INTEGER NOT NULL
)
```

`version` is the unit's shape. `compatible` is the oldest unit version whose code can still read
and write that shape correctly. Chromium's `sql::MetaTable` keeps the same pair.

A version in the same file as the data can't be lost or split from it. That's the property both
delete paths are missing: the version file can be absent, unreadable, or in the other directory,
and today each of those reads as "rebuild". Each unit's version is written in the same transaction
as the step that produced its shape.

Every unit starts at version 1, which is its shape at the baseline commit. The bootstrap reads the
version file only when adopting a legacy store, and even then only logs it (below).

## Bootstrap

One function opens the store for the app, the extensions, and tests. It replaces
`createTablesIfNeeded()` in `Database.init` (`Database.swift:86`), which today runs
`CREATE TABLE IF NOT EXISTS` on every open in every process, including the extension's
(`ExtensionStore.swift:74`). On an existing store, that creates a newer build's tables before
anything has recorded a version for them.

```
open connection (WAL, busyTimeout as today)
BEGIN IMMEDIATE
  no tables in sqlite_master       → create every unit at its current shape, stamp all, COMMIT
  no store_version                 → adopt the legacy store (below)
  for each cache unit:
    recorded != current            → drop its tables (children first), create, stamp
  for each durable unit:
    recorded == current            → nothing
    recorded <  current            → run steps recorded+1 ... current in order, stamp
    recorded >  current            → downgrade (below)
COMMIT
return the units rebuilt by this open
```

`BEGIN IMMEDIATE` takes the write lock before reading `store_version`, so when the app and the
extension open the store at the same time, one runs the steps and the other then reads the stamped
versions and does nothing. DDL is transactional in SQLite, so a kill or a throw anywhere rolls back
every step, drop and stamp together, and the next open starts from the same state.

`Database(url:)` on an empty file takes the first branch, so the 76 tests that use
`Database.mock` and the 19 that call `Database(url:)` keep working unchanged.

### Legacy stores

A store written before this change has tables and no `store_version`. Its version file is not
trusted in either direction. A missing file, a read error and unparseable contents no longer
become 0, and a file that says 71 is not taken on faith either.

Adoption compares the store's shape with the baseline instead:

- For each durable unit, compare `PRAGMA table_xinfo` and the index list for the unit's tables
  with the baseline fingerprint checked in from the v71 fixture (Tests, below). A match adopts the
  unit at version 1 with its rows. A mismatch rebuilds that unit only and reports
  `StoreError.unrecognizedShape(unit)`.
- Cache units are rebuilt, which costs a refetch and no data.
- The version file's contents, or the error from reading it, go into the log metadata.

The floor is the baseline shape. A durable unit from before 71 is rebuilt, which is what happens
to the whole store today. Older shapes could be fingerprinted from git history so more stores are
adopted, but that isn't planned.

Builds from before this change still decide by the version file. While every unit's `compatible`
is at its baseline, the bootstrap keeps writing `71` to the file, so a downgrade to a 71 build
keeps the store. Once any unit's `compatible` passes its baseline, the bootstrap deletes the file,
so an older build wipes the store as it does today instead of reading a shape it doesn't know.

### Downgrades (open question 2)

When a durable unit's recorded version is newer than the build knows:

- `compatible` ≤ the build's version: keep the unit and its stamp, and use it.
- `compatible` > the build's version: rebuild that unit at the build's shape, stamp it, and
  report.

A cache unit that is newer or older is rebuilt.

A step sets `compatible` to its own version only when older code would read or write its shape
wrongly. Adding a table, an index, or a column whose default is correct for rows older code writes
keeps `compatible` where it was. `conversation_message` is written with `INSERT OR REPLACE`
(`Database+Conversations.swift:910-913`), which resets every column the statement doesn't name.
That means a new message column is only downgrade-safe if its default is a correct value.

### When a step fails (open question 3)

The transaction rolls back, so the store stays at its old versions with its rows.

- `SQLITE_BUSY` or `SQLITE_LOCKED`, usually the extension mid-write: retry the transaction up to
  3 times. Each attempt already waits `busyTimeout` (`Database.swift:94`).
- `SQLITE_CORRUPT` or `SQLITE_NOTADB`: the file can't be read at all, so it is rebuilt as it is
  today, and reported.
- Anything else, such as disk full, an I/O error, or a bug in a step: report it, leave the store as
  it is, and open a scratch store in Caches at the current shape for this launch. Next launch
  retries. After 3 consecutive launches fail on the same unit (counter in `UserDefaults`, keyed by
  owner and unit), rebuild that unit only, with its own error.

The scratch store exists so the failure never reaches the `try!` in
`SessionAuthenticator.swift:304`, which today crashes on any error from `database(for:)`. Sync
fills the scratch store from the server as it would a fresh one, and it is deleted at the next
launch.

### Steps that scan rows

Each step declares its kind:

- `.schema` is DDL that doesn't visit rows: `CREATE TABLE`, `ALTER TABLE ... ADD COLUMN`,
  `DROP INDEX`. Cost doesn't depend on store size.
- `.scansRows` visits rows: `CREATE INDEX`, an `UPDATE` backfill, or the copy-and-rename SQLite
  needs to change a column's type or a table's key.

Both run inside the bootstrap transaction, so both are atomic. The difference is time. The app
opens the store synchronously when it builds the session (`SessionAuthenticator.swift:304`), so a
long scan delays login. If the process is killed mid-step, the step rolls back and the next launch
starts it over. A step that is always killed before it finishes never lands.

So every `.scansRows` step comes with a test that runs it on a large fixture and asserts a time
budget. The fixture size and budget get set from field data before the first such step. A change
that can't meet the budget is split: a `.schema` step adds the new column, readers accept the
default, and a backfill runs after login in batches, finding its next rows by the column still
holding the default.

The extension never runs a `.scansRows` step.

## The extension

`ExtensionStore.perform` gets the list of units its body touches, and the version-file check at
`ExtensionStore.swift:68-71` is replaced by the same bootstrap in an extension role:

- A unit at its current version is available.
- A durable unit that is behind only by `.schema` steps: the extension runs those steps in the same
  transaction as the app would, and the unit is available.
- A durable unit with a `.scansRows` step pending, a durable unit whose `compatible` is newer than
  the extension, or a cache unit at any other version: unavailable.
- The extension never drops or rebuilds anything.

The body runs only if every unit it names is available; otherwise the outcome is
`.versionMismatch(unit:)`. This ships in the same change as the app bootstrap, because the two
must agree on where the version lives.

| Call site | Units | When unavailable |
|---|---|---|
| `NotificationService.swift:778-780`, `persistMessages` | `chat` | breadcrumb as today; the notification still shows from its payload |
| `NotificationService.swift:643-646`, `upsertUserProfile` | `user_profile` | skip the write; the name still comes from the profiles just fetched (`:648`) |
| `ShareModel.swift:138-141`, `getConversations` + `getGroupMemberships` | `chat`, `group_membership` | `.chatsUnavailable`, as today |
| `ExtensionStore.swift:119-123`, `getRates` | `rate` | no rates, so amounts show as they moved (`:112-114`) |

A message write no longer depends on the version of `user_profile`, or of any other unit it
doesn't touch. After an update whose only chat change is `.schema` steps, or that doesn't change
chat at all, pushes are stored before the app relaunches.

## The App Group move

With the version inside the database, the store is one self-describing file after the checkpoint
(`StoreMigration.swift:72`). The move changes to:

1. Checkpoint the legacy database.
2. Move the database file. The version file isn't moved; adoption reads the schema, not the file.
3. Sweep the legacy `-wal`, `-shm` and version file.

If step 2 fails, remove only a partial destination database, if the move left one, and leave the
legacy files alone. `.failed` then means "open the legacy store in place": `DatabaseStore` opens
the legacy files through the bootstrap for this launch and reports the failure. The extension
finds no store at the App Group path and returns `.noStore` (`ExtensionStore.swift:64-66`). That's
the same state as the existing fallback when the container is unavailable
(`DatabaseStore.swift:44-51`). The next launch retries the move.

The invariant is that nothing creates a store at the destination while a legacy database exists.
With it, the `destinationExists` branch (`:59-64`) only sees a destination made by a completed move
or by a fresh install, and sweeping the legacy there is correct. A device already left in the bad
state by an older build keeps today's rule, where the destination wins. Its history comes back by
paging.

## Declaring a bump

`Database.schemaVersion` is replaced by a registry, so every change names the unit it touches:

```swift
enum StoreSchema {
    static let durable: [DurableUnit] = [
        DurableUnit(.chat, tables: [...], steps: [
            // 1 is the baseline shape and has no step.
            Step(2, kind: .schema, compatible: 1) { db in
                try db.run("ALTER TABLE conversation_message ADD COLUMN ...")
            },
        ]),
        DurableUnit(.groupKeys, tables: [...], steps: []),
        DurableUnit(.contacts, tables: [...], steps: []),
    ]
    static let cache: [CacheUnit] = [
        CacheUnit(.activity, tables: [...], version: 1, create: { db in ... }),
        CacheUnit(.balance, tables: [...], version: 1, create: { db in ... }),
        // ...
    ]
}
```

- **Cache change:** bump that unit's `version`. The rebuild drops and creates only that unit's
  tables, so it can't reach a message.
- **Durable change:** append a step. A shipped step is never edited or removed.
- **Encoding change to a blob in a durable unit:** the decoder keeps reading the old bytes, or a
  step rewrites the rows (a `.scansRows` step under the budget rule). Today's Hard Rule says to
  bump the version for this. Under this design that's not enough, because a refetch doesn't repair
  a stored message. An equal `eventSequence` keeps the stored row (`Database+Conversations.swift:899-903`).
  Where an old blob stops decoding:
  - `reactionsJson`: reset to empty and written back on the next reaction
    (`Database+Conversations.swift:1066-1068`);
  - `mediaJson`: the message disappears from reads (`:1282-1285`);
  - `rules`, `viewerState`, `pinLatest`: read as absent until the next metadata fetch rewrites
    them (`:1172-1201`).

  The other durable blobs are `linkPreviewJson`, `cashPaymentsJson`, `groupKeyEnvelope.envelope`
  (decoded by `GroupKeyMaterial(serialized:)`, `Database+GroupKeyEnvelopes.swift:19`) and
  `contact_sync_state.checksum`.

The coverage, fingerprint and blob-fixture tests below are what enforce this. A PR that changes a
chat table without adding a step fails CI, and the fingerprint files it changes tell a reviewer
which units it touches. The Hard Rule "Database schema" (`.claude/docs/hard-rules.md` and the
one-liner in `CLAUDE.md`) is rewritten to this in the same change.

## Tests

Swift Testing, in `FlipcashTests` next to `StoreMigrationTests.swift` and
`ExtensionStoreTests.swift`.

**The v71 fixture.** A store generated at the baseline commit by the real write paths, then
checked in with a note naming the commit and the generator:

- `persistNewestPage`, plus a `persistOlderPage` that leaves a history gap with rows below it;
- messages of every kind, including media, reactions, link previews, cash payments, ciphertext
  rows with a `decryptFailure`, and rows with and without a `clientMessageID`;
- `upsertConversation` with rules, viewer state and a pin summary, and with a catch-up cursor;
- members, group key envelopes, contact sync state and the local contacts snapshot;
- one row in every cache table.

It's never regenerated by later code. A fixture built by the current `createTablesIfNeeded` would
stop testing 71 the first time the schema changes. If `main` bumps past 71 before the bootstrap
lands, the baseline and the fixture move to that commit.

1. **Upgrade keeps every migrate-group row.** Open the fixture through the bootstrap and check
   each durable table two ways. Row counts must equal the fixture's. Typed reads must equal
   checked-in expectations: conversations with cursor, rules, viewer state and pins; each
   conversation's messages; the history gap; members; envelopes; contact sync state; and the
   snapshot. Counts alone pass when a reader drops a row, which is what happens to a media row
   that stops decoding. Run it three ways: adopted with no steps; through every step to current;
   with a cache unit bumped, where that unit comes back empty and the durable rows are unchanged.
2. **Fresh equals migrated.** For each durable unit, the fixture plus every step has the same
   fingerprint as a fresh store.
3. **Coverage and fingerprints.** Every table in a fresh store belongs to exactly one unit. Each
   unit's fingerprint matches the checked-in file for its current version. Changing a unit without
   bumping it fails, and bumping it means adding that unit's file and no other.
4. **Durable blobs.** Bytes for each durable blob column, written at the baseline, decode with the
   current decoder.
5. **Legacy version file.** File says 71; missing; reading throws (injected reader); garbage;
   says 69. In each case, durable units matching the fingerprint are adopted with their rows. A
   fixture with one durable table altered rebuilds only that unit and reports once.
6. **Empty files.** A 0-byte file and a file with no tables both take the fresh path.
7. **Interrupted step.** A test step that throws after its first statement leaves versions and
   rows unchanged, and the next open succeeds.
8. **Downgrade.** Recorded `chat` 3 with `compatible` 2, opened by a build at 2: kept. Same with
   `compatible` 3: `chat` is rebuilt and the other units are untouched. A newer cache unit is
   rebuilt.
9. **Two processes.** Two connections run the bootstrap at the same time. Each step runs once,
   each unit is stamped once, and the second sees current versions. A held lock is retried.
10. **Extension.** With `chat` behind by a `.schema` step, the extension runs it and stores the
    message. With a `.scansRows` step pending, it returns `.versionMismatch(.chat)` and writes
    nothing. With `user_profile` stale, the message is stored and the profile write is skipped.
    The extension never drops a table.
11. **App Group move.** A `moveItem` that throws (injected `FileManager`) leaves the legacy
    database intact and creates nothing at the destination, and the store opens from the legacy
    location with its rows. The next launch, with a working `FileManager`, moves it with rows
    intact. The existing `StoreMigrationTests` that assert today's discard behaviour change with
    it.
12. **Rebuilt units.** With `profile` rebuilt and the fetched profile phone-verified, contact sync
    activates and `phoneNumberLinked` doesn't fire. With `blocklist` rebuilt, a blocked DM's
    persisted `isHidden` stays true until the refresh lands.
13. **`rates` is one unit.** Bumping it empties both `rate` and `verified_rate`. No registry
    entry can hold one without the other (covered by test 3's table-to-unit map).
14. **Scan budget.** Added with the first `.scansRows` step.

## Order of work

Each item is its own PR, after this design is approved.

1. Activate contact sync from `updateProfile` when the fetched profile is phone-verified. This
   fixes the first session after any wipe today, and doesn't wait on the rest.
2. Generate and check in the v71 fixture and its fingerprints. No behaviour change.
3. `store_version`, the unit registry with no steps, the bootstrap, legacy adoption, the scratch
   fallback, the `Database.init` change, the extension's per-unit gate, and the session's use of
   the rebuilt units. `DatabaseStore` stops deleting. Tests 1-10, 12, 13.
4. The App Group move. Test 11.
5. The Hard Rule, `CLAUDE.md`, and `testing.md` updates.

## Open questions

1. **`group_membership`:** move it into `chat`? Default: yes, for the departure-detection reason
   above.
2. **Downgrades:** keep a newer durable unit when `compatible` allows it, as above, or always
   rebuild it? Default: the `compatible` rule. Downgrades reach internal and TestFlight builds, not
   App Store users.
3. **A step that keeps failing:** use the scratch store and retry, then rebuild that unit after 3
   failed launches, as above, or retry forever? Default: rebuild after 3.
