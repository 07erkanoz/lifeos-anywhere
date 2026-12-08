# LifeOS bağlantısı — the phone channel (AnyWhere ⇄ LifeOS, protocol 1.3)

AnyWhere is LifeOS's companion on the phone, the way KDE Connect is Plasma's: one lasting, encrypted connection to
each paired LifeOS computer carries the phone's battery, its notifications (answered and dismissed from the
computer), the clipboard both ways, "ring my phone", and the phone as the computer's touchpad, keyboard and media
remote, and (1.3) the phone's SMS, call log, contacts and call state, and the channel over the internet when the
computer is not on the same network. It is a general channel: later features add message kinds to it rather than
opening new connections.

Client: `lib/features/kanal/` (one connection `data/kanal_connection.dart`, all of them and the routing
`data/kanal_hub.dart`, over the internet `data/kanal_uzak.dart`, the phone's side `data/kanal_platform.dart` and
Android's `android/…/KanalBridge.kt`, `KanalNotificationListener.kt` and `KanalTelefon.kt`, touch → messages
`data/touchpad_mapper.dart`, screens in `presentation/`).
Tests: `test/features/kanal/`, and `test/interop/kanal_interop_test.dart` against LifeOS's own server. The
computer's side is LifeOS's `lifeos_store/telefon_kanal.py`; its module docstring is the reference.

## 1. Which computers

One channel to each device that is

- on the network (discovery sees it), or reachable over the internet (§10),
- **paired** with a token (not a legacy, token-less pairing),
- **pinned**: its certificate fingerprint is in the trust store,
- and lists `"kanal"` in its Device JSON `capabilities`.

Anything else gets no connection, and nothing is ever sent without TLS. Phones only (Android, not TV; iOS).

**Which computers it syncs with (2.3.1).** The clipboard goes to and from every one of these computers, as files and
messages do (outside the channel). Everything else is only for the computers the user turns on, one by one, on the
LifeOS bağlantısı screen ("Bu bilgisayarla eşitle", `kanal_esitlenen_v1`; none at first): the battery,
notifications, SMS, calls and contacts, ringing, using the computer (`girdi`, `medya`) and the channel over the
internet (§10). To a computer it does not sync with, the phone's `merhaba` lists `features: ["pano"]`; it sends
nothing else there, and of what that computer sends it takes only `pano` and `hata`. Turned on or off on an open
channel, the phone sends its `merhaba` again with the new list (§4). LifeOS (`telefon_kanal.NEEDS`) likewise neither
takes nor asks for what the phone did not list, refuses its own commands for it (`409`, "eşitlenmiyor"), drops the
battery, notifications and a showing call when they leave the list, and shows "Telefonu çaldır" only when `cal` is
there.

## 2. Connection

```
GET wss://<ip>:48739/api/kanal
X-AnyWhere-Device:   <this phone's device id>
X-AnyWhere-Token:    <the pairing token>
X-AnyWhere-Protocol: 1.3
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
| `sms-liste` | `threads: [{key, number, name, messages: [{id, mine, text, when, read}]}]` | `iste sms`; also when the user turns sms on while connected |
| `sms-yeni` | `message: {id, number, name, text, when}` | a new incoming SMS, while the channel is open |
| `sms-sonuc` | `ref`, `ok`, `error` | the answer to `sms-gonder` |
| `arama-gecmisi` | `calls: [{name, number, kind, when}]` | `iste arama-gecmisi`; also when arama is turned on |
| `rehber` | `contacts: [{name, numbers: [..]}]` | `iste rehber`; also when rehber is turned on |
| `arama` | `state` (`calan`/`gorusmede`/`bitti`), `number`, `name` | the phone's call state changed |

`girdi` kinds: `hareket` (`dx`, `dy`, pointer pixels, floats), `tik` / `basili` / `birak` (`button`: `sol`, `sag`,
`orta`), `kaydir` (`dx`, `dy`: whole steps; `dy` positive = down), `yazi` (`text`), `tus` (`key`: Enter, BackSpace,
Tab, Escape, Delete, Left, Up, Right, Down, Home, End, PageUp, PageDown, space, Super, F5, F11). Only the fields of
the kind are sent.

`medya` actions: `oynat-duraklat`, `sonraki`, `onceki`, `ses-artir`, `ses-azalt`, `sessiz`, `durum`.

`features` today: `pil`, `bildirim` (Android only), `pano`, `cal`, `girdi`, `medya`, and on Android, each only when
the user turned it on and its permissions are granted: `sms`, `arama`, `rehber` (§11).

**`merhaba` again (1.3):** when this phone's features change on an open channel (the user turns sms, arama or
rehber on or off, or takes a permission back in the system settings), the phone sends its `merhaba` again with the
new `features`. The computer takes the new list (and answers with its own `merhaba`, which the phone just keeps).

## 5. Computer → phone

| `t` | Fields | The phone |
|---|---|---|
| `merhaba` | `name`, `version`, `features`, `bluetooth?`, `uzak?`, `uzakDenetim?` | keeps it; with `bluetooth` (the computer's adapter address) Android offers "Aramalar için Bluetooth ile eşleş" when not bonded; `uzak: true` on a channel over the internet, then "Bilgisayarı kullan" only with `uzakDenetim: true` (§10) |
| `pong` | — | the channel is alive |
| `cal` / `cal-dur` | — | rings loudly / stops |
| `yanitla` | `key`, `text` | fills the notification's RemoteInput and sends its action |
| `kapat` | `key` | dismisses the notification |
| `pano` | `text` | sets the phone's clipboard |
| `medya-durum` | `title`, `artist`, `playing`, `player` | shown on the remote screen |
| `hata` | `about`, `message` | shown as a SnackBar on the remote screen |
| `iste` | `what`: `sms`, `arama-gecmisi`, `rehber` | sends that list, if the feature is on (else nothing) |
| `sms-gonder` | `ref`, `number`, `text` | sends the SMS (in parts when long); answers `sms-sonuc` (`ok: false` with the reason when sms is off) |
| `sms-okundu` | `ids` | marks them read; only the default SMS app may, so on most phones nothing changes (no error) |
| `arama-yap` | `number` | calls from the phone's own line |
| `arama-cevapla` | — | answers the ringing call (Android 8+) |
| `arama-reddet` / `arama-kapat` | — | rejects the ringing call / ends the current one (both `TelecomManager.endCall`, Android 9+) |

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

## 9. Problems found on the computer's side, fixed (telefon_kanal.py, 08.12.2026)

The interop test found these; LifeOS fixed them in the same release as this channel (lifeos 0.1.0-269):

- **`girdi` hung the channel:** `remote()` held `_Kanal.lock` while `Remote.__init__` called `notifier()` under the
  same lock. The lock is reentrant now; the interop test sends `girdi` (answered with `hata` where no desktop runs).
- **A wrong token was let in from the phone's address:** a phone paired through `/api/pair` is kept as `legacy`
  (trusted by id and address for AnyWhere 1.0's transfers). The channel now always asks for the token.
- **An old pairing never got its first channel:** a phone paired before encryption is pinned by its first channel
  (`X-LifeOS-Fingerprint`, with its right token).

## 10. Over the internet (1.3)

When the computer is not on this network, the same channel runs through the LifeOS support server
(`data/kanal_uzak.dart`; the server's side is LifeOS's `sunucu/destek/araci.py`, `kanal-ac` / `kanal`). The server
only passes bytes on: inside is the same TLS with the same pinned certificate, the same headers and the same
`GET /api/kanal`.

**When.** Network first. A computer gets its channel over the internet only when all of these hold:

- the user syncs with it (§1),
- it is paired with a token and pinned (as in §1), and was seen on the network listing `kanal` at least once (the
  phone remembers these: `kanal_bilinen_v1`);
- discovery has not seen it for **30 s** (since the app started, or since it left the network), and no channel on
  the network is still open;
- İleti's mailbox is on, and the computer's box is known (learnt on the network, `POST /api/ileti/posta`) with a
  pairing key (`IletiPosta.canReach`);
- the server says it is online (İleti's `durum`, asked every 30 s).

When discovery sees the computer again, the internet channel is closed at once and one on the network opens. When
the computer goes offline (or the mailbox is turned off) no more attempts are made; an open channel stays until it
closes.

**Opening.** With İleti's own box and ed25519 key (user `lifeos-ileti`):

1. `kanal-ac COMPUTER_BOX` → `{"oturum": 32 hex, "omur": s}` (or `{"hata": …}`).
2. `gonder COMPUTER_BOX canli` with `{"tur": "kanal", "from": PHONE_ID, "box": seal({"oturum": …})}`: sealed with
   the pairing key like İleti's other sealed kinds, AAD `"kanal|" + PHONE_ID`.
3. `kanal OTURUM` on a connection of its own; its stdin/stdout is the byte stream to the computer.
4. Dart runs TLS only over a socket, so the stream is put behind one: a `ServerSocket` on 127.0.0.1 (a free port)
   takes exactly one connection, then closes; the bytes go between that connection and the stream both ways, and
   either end closing closes the other. The channel's own `pinnedConnect` connects to `wss://127.0.0.1:PORT/api/kanal`
   with the computer's pinned fingerprint: SNI is not sent (an IP address), and `Host` is `127.0.0.1:PORT`, which
   the computer must not check.
5. If the first byte from the server is `{` (a TLS record starts with 0x16), it is the server's JSON error, e.g.
   `{"hata": "karşı taraf gelmedi"}`: shown as the channel's last error, not taken for a TLS failure.

**Backoff.** The same as on the network, but from 15 s up to 10 min (each attempt is a session on the server, which
allows 6 in 10 minutes). The WebSocket waits up to 60 s for the computer to join (the server waits 45 s). Pings as on
the network (240 s; the server closes a stream after 10 idle minutes).

**On screen.** "İnternetten bağlı" in the computer's row. With `uzak: true` and not `uzakDenetim`, "Bilgisayarı
kullan" is disabled and says to turn on "İnternetten de kullanabilsin" on the computer.

## 11. SMS, calls and contacts (1.3, Android)

Three switches in Settings › LifeOS bağlantısı, all off at first: "Mesajlar (SMS)" (`sms`: READ_SMS, RECEIVE_SMS,
SEND_SMS), "Aramalar" (`arama`: READ_PHONE_STATE, READ_CALL_LOG, CALL_PHONE, ANSWER_PHONE_CALLS), "Rehber" (`rehber`:
READ_CONTACTS). Turning one on asks for its permissions (permission_handler's groups); refused, it stays off and the
screen offers the system settings. A feature is in `merhaba` only while it is on and granted; permissions are
checked again when the app comes back to the foreground. iOS gives none of these.

- **`sms-liste`:** content://sms, newest first, drafts left out: the last 50 conversations (by `thread_id`), each
  with its last 50 messages, newest last. `mine` is every type but the inbox; `number` the conversation's address;
  `name` from the contacts when `rehber`'s READ_CONTACTS is granted (else empty); `key` is left empty (the computer
  makes it from the number).
- **`when`** everywhere is the phone's local time, ISO without a zone: `2026-12-08T14:05:00`.
- **`sms-yeni`:** a ContentObserver on content://sms while the channel is open (not the SMS_RECEIVED broadcast: the
  observer gives the phone's own SMS id, which `sms-okundu` uses); inbox rows above the last id seen.
- **`arama-gecmisi`:** CallLog.Calls, the last 200: INCOMING and ANSWERED_EXTERNALLY → `gelen`, OUTGOING → `giden`,
  MISSED and VOICEMAIL → `cevapsiz`, REJECTED and BLOCKED → `reddedilen`; `name` is the log's cached name.
- **`arama`:** the PHONE_STATE broadcast: RINGING → `calan`, OFFHOOK → `gorusmede`, IDLE → `bitti` (only after a
  call). The number comes only with READ_CALL_LOG; the broadcast comes once without it and once with it, so a state
  may be sent twice, the second time with the number. `bitti` carries the last number.
- **Sending:** SmsManager, `divideMessage` and `sendMultipartTextMessage` for long text; `sms-sonuc` when every part
  reported (or after 2 minutes: "zaman aşımı"). A non-default SMS app's sent messages are written to the provider by
  the system.
- **Calling:** `TelecomManager.placeCall` (works with the app in the background, where starting ACTION_CALL would be
  blocked); `acceptRingingCall`; `endCall`.
- **Notifications:** while `sms` is on, the default SMS app's notifications are not sent as `bildirim`; while
  `arama` is on, the default dialer's and `com.android.server.telecom`'s (missed calls) are not (the computer shows
  those itself).
- The computer asks for `sms` and `arama-gecmisi` when the channel opens; when the user turns a feature on while a
  channel is open, the phone sends that list unasked once (with the new `merhaba` before it).

## 12. Open points for the computer's side (1.3, 08.12.2026)

- **Remote `Host`:** over the internet the phone's `Host` header is `127.0.0.1:<port>` and there is no SNI; the
  computer's server must not check either.
- **`merhaba` again:** the phone re-sends `merhaba` when its features change (§4); the computer should update the
  features it keeps for that phone instead of treating it as a new connection, and may `iste` again.
- **`arama` twice:** a state may come twice (without and then with the number).
- **Which computers go remote:** the phone tries only computers it saw on the network with `kanal` at least once;
  there is no separate capability for the internet channel, so a computer too old for `kanal-ac` fails with the
  server's "karşı taraf gelmedi" and is retried with the backoff above.
- **Not compiled here:** the Android side of 1.3 (`KanalTelefon.kt`) was written without an Android SDK and has not
  been built or run on a phone yet.

