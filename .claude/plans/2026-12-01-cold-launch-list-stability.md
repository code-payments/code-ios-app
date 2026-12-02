# Cold launch: a chat list that doesn't shift, and chats that open with nothing moving

Goal: on a cold launch the chat list keeps its order once drawn, and opening a chat draws every row at its final size.

Three steps:
1. Can the notification extension catch up every chat on a push? Answered below. No code yet, because it needs the server owner's sign-off.
2. Draw a chat's payment-request cards and request rows on its first paint. Done on `fix/chat-open-payment-card`.
3. How to show a reorder that still happens after the first paint. Not started.

## Step 2: request cards on a chat's first paint

### Cause
A request card draws its loading shape when either of these holds (`PaymentRequests.cardState`, PaymentRequests.swift:170):
- the store holds no copy of the request
- the split's text is encrypted and the store holds no seal for the chat

The "paid … Request" and "closed … Request" rows need the same two things, the request and its opened title (`timelines(in:)`, :209).

The transcript paints synchronously in `ConversationLoadCoordinator.init` (:135). Before this change, stored requests reached the store only through the screen's `.task(id: PaymentRequestPoll)` (ConversationScreen.swift:1246). That task calls `refreshChat` → `hydrate(_:)`, which reads the database on a detached task. `loadSeal` ran after that. Both landed 200 to 300 ms after the first paint. The card then grew from its loading shape to its worded shape, and the request rows were inserted, which pushed the messages.

### Change
- `PaymentRequests.hydrateNow(_:)` (:277) reads the chat's stored requests before the first paint. The coordinator calls it just before painting (:131).
- The read runs off main, and the open waits for it at most 250 ms (`prePaintReadCap`, :59; `waitAtMost`, Deadline.swift:29). A read that finishes in time is merged before the paint. A later one paints its cards loading, and its requests and seal land when it finishes. Main holds no database lock while it waits, so a slow writer can't deadlock it.
- When the chat has encrypted requests and no seal is held, the same read opens the seal from the chat key kept on the device (`GroupKeyEnvelopes.storedKey(for:)`, GroupKeyEnvelopes.swift:181, wired in SessionAuthenticator.swift:1147). It reads the stored envelope only and never the network. A push or deep-link open now draws worded cards too.
- A chat list row now loads its chat's seal for every private group (TipConversationsScreen.swift:621-624). Before, only a row whose last message was a request loaded it. So the seal is usually held before the chat opens.
- A DM's request widget draws as unsupported with no read (ConversationLoadCoordinator.swift:341). Before, it drew loading, read the request, and switched to unsupported when the read was refused. Requests exist only in private groups.
- A loading card is already as tall as a filled split card with a one-line title, 145 pt in both at 393 pt wide, because its placeholder lines draw sample text. `ChatPaymentRequestCellTests` pins it.

### Measured
Measured on simulator 7DC203EB-4F77-450B-B257-4C2578FD435C, chat "Test Nov 9" (9 request cards). The seal was not held when the chat opened. Logging was temporary and has been removed.

Times count from the start of the first paint.

| Build | First paint | Next remap |
|---|---|---|
| main 78e5e6f6e | 9 of 9 cards loading, 0 request rows, 48 items (took 5 ms) | at 275 ms: 0 loading, 8 rows, 51 items |
| main + change | 0 loading, 8 rows, 51 items (took 7 ms) | at 296 ms: no change |

### Cost
- I didn't time the synchronous read itself, because the probe clock started after it. One run of each build: the paint with worded cards took 7 ms, and main's paint took 5 ms.
- The seal warm-up reads an envelope only for a private group whose key this device never fetched, once per install. Opening that chat would have read it anyway. On a relaunch, all 7 seals came from the store within 141 ms, with no `getEnvelope` calls.

### Gaps
- A push or deep-link open still fills in late when the device kept no envelope for the chat, or kept one it can't open alone (an invite, or one another member wrapped). Both need a network read.
- A card whose title wraps to two lines, or a collection card, is taller than the loading shape. It grows once when it fills.
- When the 250 ms cap fires, request rows are inserted late and push the messages, as they did before this step.
- The Measured table predates the off-main read and the cap. They haven't been timed on a device.
- Unit tests cover the coordinator wording an encrypted card from a held seal and from a stored key. The row loading that seal runs in a SwiftUI `.task`, so it has device evidence only.
- In the first run after install, two seals took about 703 ms. They may have been first-time envelope fetches. Not confirmed.

## Step 1: can the notification extension catch up every chat?

Proto: flipcash2-client-protocol 0.30.0 (f898a6c0), the revision pinned in the workspace Package.resolved.
I didn't find a server repo on this machine (only checked folder names under `~/dev`), so server cost isn't measured.

### Answer
The contract has no call that catches up every chat. The extension can still keep the visible list order right with calls that exist today, by reading page 1 of the three inbox feeds on each push. That needs no contract change. It does need the server owner's sign-off on load. It fixes order and previews only: an opened chat still fetches its newest page.

### What the server offers today
- No "changed since" call for all chats.
  - `GetDmChatFeedRequest` takes only `query_options` (page size ≤ 1024, opaque paging token), `dm_chat_type`, `folder` and `auth` (chat_service.proto:770-796).
  - Each first-page request pins a new server snapshot (:774-778).
  - The event stream doesn't replay what it missed: "What it did not carry is not replayed" (event_streaming_service.proto:27-28).
  - Per-chat `GetDelta` exists (messaging_service.proto:51). It's what the extension uses now.
- The feeds are ordered by most recent activity (chat_service.proto:68, :108). Each row has what a list row needs (chat/v1/model.proto `Metadata`):
  - `last_message` (4), `last_activity` (5), `latest_event_sequence` (6), `viewer_state` (12), members with read pointers, title, picture.
- Muted chats still push, flagged `muted` (chat_service.proto:302-303). Archived groups push nothing (:320), and they aren't in the inbox list.

### What the client has
- At launch the app reads three inbox feeds in parallel (ConversationController.swift:1511-1513):
  - `.contactDm`
  - `.tipDm`
  - groups, `.inbox`
  - Each read pages to the end, 50 rows a page.
- The extension's client holds a `ChatService` (ChatNotificationClient.swift:21) but has no feed call. "feed" appears 0 times in that file.
- Store write: `upsertConversation` (Database+Conversations.swift:511) → `writeConversation` (:723).
  - It writes the row's `lastActivity`, `viewerState` and members, with read pointers and `readPointerUnreadSeq` (:784).
  - It writes the preview through the message merge (:794 → `writeMessages` :808). That merge keeps the stored row on an older or equal `eventSequence` unless the new copy opens a sealed stored row (:923-931). So a preview the extension can't open never replaces an opened one.
  - It has no recency guard on the row itself. The cache read takes the newer of the row's activity and its newest message (:99), so list order can't go backwards. `viewerState` and members are last-writer-wins, the same as the app's own feed load.
  - It doesn't record group membership. `replaceGroupFeed` (:461) does. The cache returns `joinedGroups` from that table (:24, :36), so a new group must also get `setGroupMembership(true)` (:488). Otherwise the app gates it until the feed lands.
  - `replaceConversationFeed` (:417) is wrong for a partial page. It deletes the rows of that type that aren't in the page.
- Encrypted previews need a key, and the extension fetches keys over the network. Its keyring resolves a DM peer with `resolveUserID` and a private group with `getKeyEnvelope` (ChatNotificationClient.swift:72-96). The app opens each feed row the same way (EncryptedChatClient.swift:61-70).
  - Opening every row could cost up to about 150 extra calls.
  - Opening only the rows whose `latest_event_sequence` is past the stored copy keeps it to about 3 + (chats that changed).
- Unread count on a chat row: it comes from the newest message that counts as unread, plus the read pointer's stamp (Conversation.swift:266-279, ConversationController.swift:335). The feed row writes both, so the badge should be right from the cache. Not checked on a device.
- Time limits in the extension: a 2 s delta deadline (NotificationService.swift:714) and an 8 s prefetch budget (:720). The feed reads can run in parallel with the delta at :423.

### What it adds over today
- Today the pushed chat is already caught up, and the cache read folds its new message into list order (Database+Conversations.swift:90-99).
- The gain is limited to these cases:
  - pushes the system dropped or merged
  - extension runs that timed out
  - changes that sent no push but happened before a later push
  - new chats
- The size of that gain is unmeasured.
- The one shift I saw was on a simulator with no push (rec 0f6893ea3b95). This change doesn't fix that case.

### Gaps it leaves
- No extension run when notifications are off.
- No extension run for changes that send no push. Which changes those are is unknown: reactions, edits, and actions from the user's other device are candidates.
- An opened chat still fetches its newest page, because the upsert leaves the catch-up cursor alone. Stored cursor vs `latest_event_sequence` would list the chats that are behind, for a per-chat `GetDelta`, at one call each.
- The app declares the `fetch` background mode (Info.plist:44) but has no fetch handler and no `BGTaskScheduler`, so nothing refreshes the app in the background when no push comes. Signal has a 27 s `BGAppRefreshTask`.

### What a contract change would add
A "chats changed since watermark" read would return only changed rows and reach past page 1. It would also drop the three snapshots per push.

## Research: how Signal, Telegram and WhatsApp handle it

Research for the separate task "chat list doesn't shift on a cold launch, and a chat opens fully loaded".
Sources:
- Signal-iOS at 45372289a9387cd4271a2f7a47dba8ba92951e41.
- Telegram-iOS at 4334a025cfdfcbf10ed5d98d5f07914797e7c19f.
- WhatsApp: public sources and open-source protocol clients only. The app is closed source.

I re-checked these claims against the cloned source and each one matched:
- Telegram's extension calls `standalonePollDifference`.
- Telegram has `chatListV2RestPin`.
- Telegram's navigation container holds a pushed controller as `pending` until it is ready.
- Signal's `ensureFirstLoad` loads with `suppressAnimations: true`.
- Signal has `updateShouldHideCollectionViewContent`.
- Signal's extension waits on `waitForFetchingProcessingAndSideEffects`.

### Side by side
The "Flipcash today" column describes main before step 2.

| | Signal | Telegram | WhatsApp | Flipcash today |
|---|---|---|---|---|
| List order comes from | A local column set in the same transaction that saves a message (save order on this device) | The top stored message's index | Not public | `lastActivity` from the server feed, plus messages the extension saved |
| Extension on a push | Fetches the whole message queue (all chats) and waits for "queue empty" | Polls the full difference (all chats), with a budget of up to 15 s | Not public | Fetches a delta for the pushed chat only (`NotificationService.swift:420-424`, `fetchDelta` :685) |
| Launch waits for the network | No | No. The window waits only for the first local list read, then fades in over 0.16 s | Not public. The protocol has an end-of-backlog marker (see below) | No. It paints from the cache, then opens the stream, then fetches the feed |
| A reorder after the first paint | Animated move (delete plus insert, `.automatic`). Batched about every 1/20 s | Applied instantly, not animated. While the list rests at the top, the top row is pinned so the chat is seen arriving | Not public | Rows snap about 1 s later |
| "Updating…" state | None | The header shows "Updating…" after 0.3 s. Nothing in the list waits on it | Not public | None |
| Opening a chat | The push isn't delayed. Messages stay hidden until the first fully measured load lands (capped at 2 s) | The push waits for `ready`, which includes the first synchronous layout of the history | Not public | Draws from disk. The payment-request card fills in 150-200 ms later and pushes rows up |
| Content that loads later | Sized from stored data: media dimensions and link-preview size. Payment details are read in the same load before the cell is measured | Media sized from stored dimensions. A reply still loading draws a skeleton at the real height. A web preview grows when it loads, with an animated height change | Not public | The card shows a placeholder, then grows |

### Telegram details (read in code unless marked)
- **Launch:**
  - Window: AppDelegate.swift:1505-1530 waits for `context.isReady`, then fades the root in.
  - Legacy list: its first transition is `.Synchronous` + `.LowLatency` (ChatListNode.swift ~2830, ~3818).
  - V2 list: ready on its first data update (ChatListV2PageData.swift:184-186).
- **Extension:** NotificationService.swift:2015-2060 runs `standalonePollDifference()`, or `standalonePollChannel` for a channel push, then `fetchAndApplyDifference(policy: .notificationExtension)`, which writes to Postbox.
- **Reorders:**
  - V2 animates only what the user does (ChatListV2AnimationPolicy.swift); data updates apply `.immediate`.
  - The top-row pin is `chatListV2RestPin` (ChatListV2ScrollRules.swift:180-194).
  - Legacy: `disableAnimations` defaults to true (ChatListNode.swift:2855-2965).
- **Catch-up batching:** each difference slice is replayed in one Postbox transaction (FinalStateReplayer.swift:26-37). Nothing holds updates back until catch-up finishes (not found).
- **Opening a chat:**
  - NavigationContainer.swift:22-48 and 646-690 hold the pushed controller as `pending` until it is ready.
  - `ChatControllerImpl.ready` = contentDataReady && wallpaperReady && presentationReady (ChatControllerLoadDisplayNode.swift:660-668).
  - The history node is ready after its first applied transaction (ChatHistoryListNode.swift:5193), or once it is in a loading state (2328-2412).
- **Preloading:** the first 30 list rows feed `ChatHistoryPreloadManager`, which fills 50 messages per chat (ChatHistoryPreloadManager.swift:462).
- **Unknown:** whether the old sync path or the "lean core" path is the default. A server flag picks it.

### Signal details (read in code unless marked)
- **Order:** `ThreadFinder.visibleInboxThreadUniqueIds` (:437) sorts by `max(lastDraftInteractionRowId, lastInteractionRowId)`. `TSThread.updateWithInteraction` (:609, :646) sets that in the transaction that saves the message.
- **First frame:** `ChatListViewController+Loading.ensureFirstLoad` (:361) reads the database synchronously, with animations suppressed, before the app is active.
- **Extension:**
  - `NotificationService.fetchAndProcessMessages` (:209, :231) waits for the queue to empty and for every message to be processed.
  - The push only wakes it; its payload is used only for verification codes.
  - A socket close or cancellation ends the wait early. The low-disk and database-unavailable early returns were only skimmed.
- **Background:**
  - `AppLifecycleManager.refreshConnection` (:1623) keeps fetching inside `beginBackgroundTask`.
  - `MessageFetchBGRefreshTask` runs a `BGAppRefreshTask` fetch (27 s timeout).
- **"Caught up" marker:** it exists (`OWSChatConnection._hasEmptiedInitialQueue` :1219), but only background jobs wait on it. No UI does.
- **Reorder:** `applyRowChanges` (:102) animates only when `!suppressAnimations && hasEverAppeared`.
- **Opening a chat:**
  - `HomeTabBarController.presentThread` (:481-544) pushes straight away.
  - `CVLoader` (:483-585) loads and measures every cell on a `userInteractive` queue.
  - `updateShouldHideCollectionViewContent` (:338-385) keeps content hidden until then.
  - Payment details come from `buildPaymentAttachment` → `PaymentFinder`, read in the same load.
- **Inferred:** a cell can still resize once if the downloaded media's real size differs from what the sender reported.

### WhatsApp details
- **Not found:** no official or credible source covers the iOS app's catch-up, a "Connecting/Updating" state, reorder behaviour, or message layout.
- **From protocol client code (whatsmeow `connectionevents.go`, `handleIB`):**
  - On reconnect the server sends an `offline_preview` with counts: total, message, notification, receipt.
  - When the backlog has been delivered, an `offline` stanza with a count arrives. whatsmeow emits `OfflineSyncCompleted`.
- **From protocol client code (Baileys `messages-recv.ts`):** queued offline messages are added quietly (`'append'`); live ones are handled one at a time (`'notify'`).
- **Weak:** a Rust port's comments claim WhatsApp Web waits for offline delivery to finish before some background tasks. The agent saw this only in a search summary and never opened the file.

### What this suggests for Flipcash (inference)
1. **Neither open-source app stops a reorder after the first paint.** Signal animates it, and Telegram applies it instantly with the top row pinned. Both make reorders rare: on any push, the extension catches up every chat, not just the one that was pushed. Ours catches up only the pushed chat. Widening that is the closest match to what they do.
   - Open question: whether the server has an all-chats call cheap enough to run within the extension's time and memory limits.
2. **Holding the list until catch-up ends, with a time limit, has no precedent in Signal or Telegram.** WhatsApp's protocol sends an end-of-backlog marker with counts up front, so the server could support a hold, but nothing public shows the WhatsApp app doing one.
3. **On opening a chat, both build the first layout with all its data before showing it.**
   - Telegram delays the push until the history is laid out. Signal hides the messages until a fully measured load lands.
   - Signal reads payment details in that same load. For us, that means reading payment-request data together with the messages, before the screen appears, and not filling the card in afterwards.
   - Another way is a placeholder at the filled card's height, like Telegram's reply skeleton.
4. **Telegram preloads history for the top 30 chats,** so opened chats are usually already on disk.
