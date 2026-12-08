# LifeOS bağlantısı — the phone channel (AnyWhere ⇄ LifeOS, protocol 1.2)

AnyWhere is LifeOS's companion on the phone, the way KDE Connect is Plasma's: one lasting, encrypted connection to
each paired LifeOS computer carries the phone's battery, its notifications (answered and dismissed from the
computer), the clipboard both ways, "ring my phone", and the phone as the computer's touchpad, keyboard and media
remote. It is a general channel: later features add message kinds to it rather than opening new connections.

Client: `lib/features/kanal/` (one connection `data/kanal_connection.dart`, all of them and the routing
`data/kanal_hub.dart`, the phone's side `data/kanal_platform.dart` and Android's `android/…/KanalBridge.kt` and
`KanalNotificationListener.kt`, touch → messages `data/touchpad_mapper.dart`, screens in `presentation/`).
Tests: `test/features/kanal/`, and `test/interop/kanal_interop_test.dart` against LifeOS's own server. The
computer's side is LifeOS's `lifeos_store/telefon_kanal.py`; its module docstring is the reference.

## 1. Which computers

One channel to each device that is

- on the network (discovery sees it),
- **paired** with a token (not a legacy, token-less pairing),
- **pinned**: its certificate fingerprint is in the trust store,
- and lists `"kanal"` in its Device JSON `capabilities`.

Anything else gets no connection, and nothing is ever sent without TLS. Phones only (Android, not TV; iOS).

## 2. Connection

```
GET wss://<ip>:48739/api/kanal
X-AnyWhere-Device:   <this phone's device id>
X-AnyWhere-Token:    <the pairing token>
X-AnyWhere-Protocol: 1.2
X-LifeOS-Fingerprint: <this phone's certificate fingerprint>
```

TLS as every other request to a paired computer: no authority is trusted, only the pinned fingerprint
(`pinnedConnect`). The computer answers `101` and the WebSocket starts; `403` for an unknown phone, a wrong token or
a plain connection.

Messages are one JSON object per text frame, `{"t": kind, ...}`; either side may write at any time. The phone's
first message is its `merhaba`; the computer answers with its own.

## 3. Staying connected

- The channel is kept while the computer is on the network. On Android it lives in the app's process, which the
  existing foreground service (`connectedDevice`, "Arka planda ulaşılabilir kal") keeps running in the background;
  with that setting off, the channel runs only while the app is open. On iOS only while the app runs.
- **Ping:** after 240 s in which the phone wrote nothing, it sends `{"t":"ping"}`; the computer answers `pong`
  (it lets a channel go after 360 s of silence). No answer, nor any other message, within 30 s: the channel is taken
  as gone and opened again.
- **Reconnecting:** after 2 s, then 4, 8… up to 5 min. A full handshake (the computer's `merhaba`) resets the delay;
  so does discovery seeing the computer again after it was away, and the app coming to the foreground. While the
  computer is not on the network nothing is tried.
- The phone writes only when something changes. Nothing is queued: what happens while no channel is open is not
  sent later.

## 4. Phone → computer

| `t` | Fields | When |
|---|---|---|
| `merhaba` | `app: "LifeOS AnyWhere"`, `version` (app version), `platform` (`android`/`ios`), `features` | first |
| `pil` | `level` 0–100, `charging` | on connecting; then on a charging change, a change of 5 % or more since the last one sent, or reaching 100 % |
| `bildirim` | `key`, `app` (package), `appName`, `title`, `text` (big text preferred), `time` (ms), `canReply`, `canDismiss`, `icon?` (base64 PNG, 48 px, ≤ 64 KB) | a notification posted or changed (Android) |
| `bildirim-kalkti` | `key` | a notification that was sent is gone from the phone |
| `pano` | `text` | "Panoyu gönder" on the remote screen |
| `girdi` | `kind` and, by kind: `dx`, `dy`, `button`, `text`, `key` | the remote screen |
| `medya` | `action` | the remote screen (`durum` when it opens) |
| `ping` | — | after 240 s of silence |

`girdi` kinds: `hareket` (`dx`, `dy`, pointer pixels, floats), `tik` / `basili` / `birak` (`button`: `sol`, `sag`,
`orta`), `kaydir` (`dx`, `dy`: whole steps; `dy` positive = down), `yazi` (`text`), `tus` (`key`: Enter, BackSpace,
Tab, Escape, Delete, Left, Up, Right, Down, Home, End, PageUp, PageDown, space, Super, F5, F11). Only the fields of
the kind are sent.

`medya` actions: `oynat-duraklat`, `sonraki`, `onceki`, `ses-artir`, `ses-azalt`, `sessiz`, `durum`.

`features` today: `pil`, `bildirim` (Android only), `pano`, `cal`, `girdi`, `medya`.

## 5. Computer → phone

| `t` | Fields | The phone |
|---|---|---|
| `merhaba` | `name`, `version`, `features`, `bluetooth?` | keeps it; with `bluetooth` (the computer's adapter address) Android offers "Aramalar için Bluetooth ile eşleş" when not bonded |
| `pong` | — | the channel is alive |
| `cal` / `cal-dur` | — | rings loudly / stops |
| `yanitla` | `key`, `text` | fills the notification's RemoteInput and sends its action |
| `kapat` | `key` | dismisses the notification |
| `pano` | `text` | sets the phone's clipboard |
| `medya-durum` | `title`, `artist`, `playing`, `player` | shown on the remote screen |
| `hata` | `about`, `message` | shown as a SnackBar on the remote screen |

Using the computer (`girdi`, `medya`) is asked once on the computer ("denetim"); until it is allowed, the answer is
a `hata`.

## 6. Notifications (Android)

A `NotificationListenerService` (`KanalNotificationListener`), turned on by the user in the system's notification
access settings ("Bildirim erişimini aç" in Settings → LifeOS bağlantısı).

- **Skipped:** ongoing notifications (music, calls, downloads, foreground services), group summaries (their
  children come one by one), AnyWhere's own, ones with neither title nor text, and apps the user turned off in the
  per-app list (all on by default; an app appears in the list once it has posted a notification).
- An update that changes none of app name, title, text, `canReply`, `canDismiss` is not sent again.
- `canReply`: an action (also among Wear's) with a free-form RemoteInput. `yanitla` puts the text in every
  RemoteInput of that action and sends its PendingIntent.
- Android 15 hides one-time codes from listeners ("sensitive notifications"); they cannot be forwarded.

## 7. Ringing

`cal` on Android: the alarm stream is set to its maximum and the default alarm sound (else the ringtone) loops; a
high-priority notification "Bilgisayarınız telefonu arıyor" with "Durdur". It stops on `cal-dur`, on Durdur (or
swiping the notification away), or after 60 s, and the alarm volume is put back. iOS: only while the app is on
screen, the system alert sound and a vibration every 2 s, for at most 60 s.

## 8. The touchpad

- One finger: `hareket`, gathered and sent at most every 16 ms (≈ 60 a second). Acceleration: 1.6 pointer pixels
  per finger pixel when slow, rising with speed to 3× that (4.8) from 2 px/ms.
- A tap (≤ 300 ms, ≤ 8 px): `tik sol`. A two-finger tap: `tik sag`.
- Two fingers dragging: `kaydir`, one step per 24 px along the axis that moved more, natural direction (the
  content follows the fingers: fingers up → `dy` positive, down).
- Holding still 450 ms: `basili sol`; dragging then moves; lifting: `birak sol`.
- The keyboard field sends what was typed as `yazi` and deletions as `tus BackSpace`; Enter clears it.

## 9. Known problems on the computer's side (telefon_kanal.py, 08.12.2026)

- **`girdi` hangs the channel:** `remote()` holds `_Kanal.lock` while `Remote.__init__` calls `notifier()`, which
  takes the same (non-reentrant) lock. The first `girdi` deadlocks that phone's session, and with it everything
  that takes the lock (new channels, `connected()`, the CLI's commands). Seen with the interop test; `girdi` is left
  out of it until fixed.
- **A wrong token is let in from the phone's address:** a phone paired through `/api/pair` is stored as `legacy`,
  so `_token_ok` accepts it by device id and IP without the token.
- **An old pairing never gets its first channel:** `serve()` checks the phone's pinned fingerprint before
  `_token_ok`, which is where a pairing made before encryption gets pinned (`X-LifeOS-Fingerprint`). Such a phone
  gets `403` until some other TLS request of it pins it.
