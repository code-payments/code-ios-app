---
name: verify
description: Build, install, and drive Flipcash on the iPhone 17 simulator to observe a change at its real surface — login deeplink, loupe driving, and chat/send flow routes included.
---

# Verifying Flipcash changes on the simulator

Done when the changed surface has been driven on the simulator and captured in a screenshot.
If the change adds or alters a transition (something appears, disappears, or moves), a
screenshot is not enough: record it and step the frames (see "Checking motion").
Report expected vs. observed, and if they differ, which step.

## Claim the simulator

Every device step goes through loupe (`~/dev/loupe`, `docs/agent-api.md`): HTTPS on `:18456`
with a bearer token, and every call takes `?target=sim:<udid>`. Raw `xcrun simctl` for a verb
loupe covers (install, launch, terminate, openurl, boot, a screenshot) skips the claim, so its
lease can run out mid-run and another session can take the simulator; the simctl guard hook
refuses those and names the route. Verbs loupe has no route for (`io recordVideo`, `spawn`,
`privacy`) still go through `simctl`.

```bash
T=$(cat ~/Library/Caches/loupe/token)
U="https://localhost:18456"; TGT="target=sim:<udid>"
L() { curl -sk -H "Authorization: Bearer $T" -H 'Content-Type: application/json' \
  -H 'X-Loupe-Agent: claude' -H "X-Loupe-Session: $CLAUDE_CODE_SESSION_ID" "$@"; }

L -X POST "$U/api/claims?$TGT"         # 409 claimedBy or handsOff: pick another simulator, or ask
L -X POST "$U/api/devices/boot?$TGT"   # only if it is shut down; the install needs it booted
```

Every loupe call renews the claim's 10-minute lease, so post the claim again after anything long
outside loupe, such as a cold build. The `mcp__loupe__*` tools send the same agent and session,
so they act under this claim. Release it when done: `L -X DELETE "$U/api/claims?$TGT"`.

## Build + install + launch

```bash
# Sim build reuses the worktree's own DerivedData (warm after any test.sh run).
set -o pipefail
xcodebuild -project Code.xcodeproj -scheme Flipcash \
  -destination 'platform=iOS Simulator,name=iPhone 17' -configuration Debug build 2>&1 | xcsift -f toon

# Locate the .app by BUILD_DIR (never newest-mtime — other worktrees' DerivedData collides):
xcodebuild -project Code.xcodeproj -showBuildSettings -scheme Flipcash | grep -m1 BUILD_DIR
# → $BUILD_DIR/Debug-iphonesimulator/Flipcash.app; confirm CFBundleIdentifier == com.flipcash.app.ios

L -X POST "$U/api/claims?$TGT"   # renew after the build
# Plain ditto adds ._* AppleDouble files, and the simulator rejects the install.
ditto -c -k --norsrc --noextattr --noqtn --keepParent "<...>/Flipcash.app" "$TMPDIR/Flipcash.zip"
L --data-binary @"$TMPDIR/Flipcash.zip" "$U/api/install?$TGT&launch=1"
```

The answer's `package` must be `com.flipcash.app.ios` and `launch.ok` true; the HTTP status
reports only the install. `mcp__loupe__install` and `mcp__loupe__uninstall` are Android-only.
To launch an installed build again, use `mcp__loupe__launch` or
`L "$U/api/input?$TGT" -d '{"action":"launch","package":"com.flipcash.app.ios"}'`.

`xcodebuild test` leaves an incomplete `.app` (no Info.plist) — always run a `build` action first.

## Login

Test-account login is a deeplink; the key lives in the gitignored
`Configurations/secrets.local.xcconfig`. Untracked files don't propagate into worktrees, so
from a worktree read it out of the **main checkout's** `Configurations/` directory:

```bash
KEY=$(grep '^FLIPCASH_UI_TEST_ACCESS_KEY' <main-checkout>/Configurations/secrets.local.xcconfig | cut -d= -f2 | tr -d ' ')
L "$U/api/input?$TGT" -d "{\"action\":\"openURL\",\"url\":\"flipcash://login#e=$KEY\"}"   # or mcp__loupe__open_url
```

The account has balances (USDF + launchpad currencies) and a "Raul Riera" contact with an
existing DM conversation. Small sends ($0.01) are the established probe amount.

Other sessions sign in to the same account, so opening a conversation marks it read for them too.
Open only conversations with no unread badge. During #1314's captures a group's unread count fell
from 6 to 4 that way.

If a check has to open an unread one, mark it unread again after leaving it: swipe the row right,
or long-press it and pick Mark as Unread. Do this only when the row offers Unread. A row that still
offers Read has messages left unread, and Read would send another receipt. The mark is stored on
this simulator only and brings back the dot, not the count, so other sessions still see the
conversation as read.

## Driving the UI

Drive the simulator through loupe with the `L` helper from the claim step (or the
`mcp__loupe__*` tools), not the Claude iOS Sim panel, XcodeBuildMCP, or `axe`:

```bash
L "$U/api/ui?interactive=1&$TGT"                     # accessibility tree; each node has `center`
L "$U/api/input?$TGT" -d '{"action":"tap","x":603,"y":525}'
L "$U/api/input?$TGT" -d '{"action":"text","text":"hello"}'
L "$U/api/screenshot?$TGT" -o shot.png               # PNG at device resolution
```

- **Coordinates are device pixels**, the same space `/api/ui` reports, so tap a node's
  `center` as-is. iPhone 17 is 1206×2622 px (402×874 pt @3x).
- Prefer the tree's `center` over reading positions off a screenshot. Fallback pixels for
  the Send flow: Send tab (756, 2370) on the scan screen; first conversation row (603, 525);
  in-sheet back chevron (117, 300); keypad "." (201, 2118), "0" (603, 2118), "1" (201, 1326);
  Send Cash button (318, 2403) in a conversation.
- **Swipe to Send** is a drag, not a tap:
  `{"action":"swipe","x":156,"y":2370,"x2":1110,"y2":2370,"ms":600}`
- A `409` with `code: "hubHeld"` means Xcode's Device Hub took the simulator's input; send
  `{"action":"reclaim"}` (restarts SpringBoard, ~9s). If taps answer `{"ok":true}` but the
  screen doesn't change and `reclaim` reports `no frontmost application`, CoreSimulator is
  wedged — see the `unwedging-ios-simulator` skill rather than retrying.

## Checking motion

Stills and center taps hide the bugs users feel: a sheet blanking before it dismisses, content
snapping after a bar leaves, a press effect spreading over a whole sheet, a target too small
to hit with a finger.

```bash
xcrun simctl io "$SIM" recordVideo --codec=h264 /tmp/v.mp4 &   # loupe's recorder can drop frames after a reboot
# ... drive the transition ...
kill -INT %1; ffmpeg -loglevel error -i /tmp/v.mp4 -vf fps=30 /tmp/f_%03d.png
```

- Step the frames across each transition, in both directions (show and hide).
- Tap controls off-center (about 30 px from the edge of where they draw), not at the tree's
  `center`; a miss there means the hit area is too small.
- Drive the heaviest path too (at a cap, the longest list, the tallest detent), not just one item.
- When a change adds a look mode (Reduce Motion, Low Power, a debug override), drive the control
  through every state in that mode (rest, touch, drag, disabled, sending, success) and step the
  recording. In #1312 a still mode checked only at rest hid a ramp that stayed on under the thumb.

## Flows worth driving

- **Send list previews:** Send tab → row subtitles are `conversation.lastMessage`. In-chat
  Send Cash ($0.01) → back → the row must show "You sent $0.01 of <currency>" in-session.
- **Cold-start parity:** relaunch through loupe (`mcp__loupe__launch` with `relaunch`, or
  `{"action":"launch","package":"com.flipcash.app.ios","relaunch":true}`) → hydrate from SQLite
  must show the same previews as the live session did.
- **Live Dynamic Type:** with the app running, switch the text size large → AX5 → large and compare
  each step with a cold launch at that size. After one switch, rows filled at the old size can look
  like rows filled at the new one. In #1310 transcript rows stayed one size behind, and only the
  second switch showed it.
