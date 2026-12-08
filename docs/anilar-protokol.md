# LifeOS Anılar — photo backup protocol (AnyWhere ⇄ LifeOS)

A phone running AnyWhere backs up its camera photos and videos over Wi‑Fi to a paired LifeOS computer, whose
photo app LifeOS Anılar files them under `Pictures/YYYY/MM`. Nothing leaves the local network.

Client: `lib/features/anilar/` (engine `data/anilar_engine.dart`, HTTP `data/anilar_transport.dart`, photo
library `data/photo_library.dart`, triggers `presentation/providers.dart`). Tests: `test/features/anilar/`.

## 1. Capability

A LifeOS computer that accepts backups lists `"anilar"` in its Device JSON `capabilities` (discovery packets and
`GET /api/info`). AnyWhere offers backup only to devices that are **paired** (in the trust store) **and** list
`"anilar"`. The user picks one target computer.

## 2. Channel and authentication

Same as every other request between paired devices: TLS with the pinned certificate when the computer speaks
TLS (`lib/core/tls/peer_tls.dart`), and the headers from `TrustStore.authHeaders` — `X-AnyWhere-Token`,
`X-AnyWhere-Protocol`, `X-LifeOS-Fingerprint`. The backup client also sends them on `/api/upload/<id>` and
`/api/status/<id>`.

## 3. What is missing: `POST /api/anilar/have`

Batches of at most 200 items.

```json
{
  "senderDeviceId": "<this phone's device id>",
  "items": [
    {"id": "<assetId>", "name": "IMG_0001.HEIC", "size": 2345678, "takenAt": 1764000000000}
  ]
}
```

- `id`: the platform's asset id (Android MediaStore `_id`, iOS `localIdentifier`). A Live Photo's paired video
  is a second item whose id is the photo's id + `#live`.
- `size`: bytes of the file that would be sent. `takenAt`: ms since epoch.

Replies: `200 {"missing": ["<assetId>", ...]}`; `403` when the phone is not paired. Items not in `missing` are
already on the computer: the phone marks them backed up without sending.

## 4. Sending one item

The normal send flow, with extra fields in the `/api/send-request` body:

```json
{
  "fileName": "IMG_0001.HEIC", "fileSize": 2345678,
  "senderId": "...", "senderName": "...", "senderIp": "...", "senderPort": 8765,
  "senderPlatform": "ios", "senderVersion": "1.1",
  "sha256": "<hex of the file>",
  "purpose": "anilar",
  "takenAt": 1764000000000,
  "assetId": "<assetId>",
  "latitude": 41.01, "longitude": 28.97,
  "relativePath": "DCIM/Camera"
}
```

`latitude`/`longitude` only when the platform gives a location (never `0,0`); `relativePath` only when known
(Android; informational).

Replies:

- `{"accepted": true, "transferId": "<id>"}` → upload to `POST /api/upload/<id>`.
- `{"accepted": true, "transferId": "", "exists": true}` → the computer already has these bytes: nothing is
  uploaded, the item is marked backed up.
- `{"accepted": false, ...}` → the computer refuses backups: the run stops and is retried later.
- `403` → not paired (run stops); other `4xx` → this item is skipped this run and tried again next run.

The upload is the usual one: `Content-Type: application/octet-stream`, `Content-Length`, and `X-Offset: <n>` when
resuming. `200 {"status": "completed", ...}` → backed up.

Resume: the phone keeps the accepted `transferId` (with the file's hash, size and modification time). After a
failed attempt, or on the next run after the phone or the computer went away, it asks
`GET /api/status/<id>` (`bytesReceived` / `tempFileSize`, or `"status": "completed"`) and continues from that
offset with `X-Offset`. If the computer no longer knows the transfer (non-200), a new `/api/send-request` is made.

The phone does not show these transfers in its Transfers screen: there is one backup progress (settings screen,
and on Android the transfer notification: "Backing up photos — N / M").

## 5. What is sent

The **original** file: on iOS the original HEIC/JPEG/MOV resource (`PHAssetResource`, not a JPEG rendition), on
Android the MediaStore file read with `ACCESS_MEDIA_LOCATION` so its EXIF GPS is kept. A Live Photo is two items
with the same `takenAt`: the still and its paired video. On Android only the camera's folders (`DCIM/…`) are
backed up; on iOS the whole library the app may read (with limited access, only the photos the user selected).
Videos are included unless the user turns "Include videos" off (a Live Photo's video always goes with its photo).

## 6. Phone-side state and scheduling

`anilar.json` in the app support folder: settings, and per target computer the backed-up item ids with the
modification time they had (an edited photo has a newer one and goes again), unfinished uploads, last run time
and counts.

A run starts when backup is on and the target computer appears on the network, when the app comes to the
foreground, ~20 s after new photos (photo library change notifications, while the app runs; on Android also in
the background while "Stay reachable" keeps discovery alive), and with "Back up now". One run at a time;
automatic runs at most once a minute; after a failure 1, 2, 4 … 60 minutes of backoff; the run stops when the
computer leaves the network and continues when it is back. Optionally only while charging.
