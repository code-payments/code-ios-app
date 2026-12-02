# Consuming `BlobUpdate` stream events (iOS)

## What existed

- `EventStreamer.handleEvent` passes every event to `ConversationStreamEvent.decode`, which returns `[]`
  for anything but `.chatUpdate`. `BlobUpdate` (Event oneof field 5) was dropped without a log.
- GetBlobs has one call site, `BlobService.fetchBlob`, behind `downloadURL`/`downloadLink` (one-shot,
  for display) and `blobState` (the finalization poll).
- `BlobUploader.awaitFinalization` polls `blobState` every 2 s for up to 60 s (30 polls). Chat photo
  sends and the profile/group picture flows all wait on it before they send the message or set the
  picture. While it runs, a chat photo shows `ChatPhotoSendProgress.Phase.processing`.

## Change

- `BlobStatusFeed` (FlipcashCore/Blob): an owner-keyed registry of waits. The streamer delivers to it and
  the uploader watches it. A `Mutex`-guarded dictionary of `AsyncStream` continuations; `watch` registers
  synchronously, `end` unregisters and finishes, `deliver` yields outside the lock and reports whether
  any wait heard it.
- `BlobStatusUpdate` carries only the blob id and `BlobState`, so the ephemeral `download_url` never
  leaves the decoder (B4).
- `EventStreamer.handleEvent` switches on the event type; a blob update is delivered under the current
  `owner` only. The generation check in `handleResponse` drops stale streams; `guard let owner` drops
  updates after `stop()`, which leaves the generation unchanged (B5).
- `awaitFinalization` registers the watch before its first poll, then races the unchanged poll loop
  against it. Only READY or REJECTED from the stream end the wait (B1, B2); the poll keeps its cadence
  and still finalizes a blob whose event never came (B3). An unknown blob id finds no watch and makes no
  call (B6).

## Not changed

- Poll cadence (2 s / 60 s). B3 allows a change only if measured.
- No schema, persistence or new module.

## Measured (sim 7DC203EB, 2026-12-02)

Two encrypted photo sends to a tip DM, each logged from upload reservation to the sent bubble:

| Step | Run 1 | Run 2 |
|---|---|---|
| Reserved encrypted upload | 11:50:27.423 | 11:51:27.795 |
| First GetBlobs poll (not yet ready) | 28.139 | 28.127 |
| Stream READY ends the wait (`source=stream`) | 28.988 | 28.956 |
| Next poll would have fired | ~30.14 | ~30.13 |

Both times READY arrived about 0.85 s after the first poll, so the stream ended the wait about 1.15 s
before the second poll. In run 2 the message was sent and the bubble marked sent at 29.145, with no
GetBlobs between the event and that point. The GetBlobs right after each send is the bubble's
download-URL mint, not a poll.
