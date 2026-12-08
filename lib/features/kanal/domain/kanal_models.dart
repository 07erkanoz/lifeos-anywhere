/// The phone channel to a LifeOS computer (protocol 1.3): what goes over it.
///
/// One WebSocket per paired LifeOS computer, `wss://<ip>:48739/api/kanal`,
/// one JSON object per text frame, `{"t": kind, ...}`. The computer's side is
/// LifeOS's `lifeos_store/telefon_kanal.py`; docs/kanal-protokol.md has the
/// whole protocol.
library;

/// Capability a LifeOS computer lists in its Device JSON when it takes the
/// channel.
const String kKanalCapability = 'kanal';

/// The channel's protocol version (`X-AnyWhere-Protocol` on the upgrade).
const String kKanalProtocol = '1.3';

/// The channel's path on the computer's port.
const String kKanalPath = '/api/kanal';

/// Header with this phone's device id (the computer finds its pairing by it).
const String kKanalDeviceHeader = 'X-AnyWhere-Device';

/// Message kinds (`t`).
abstract final class KanalKind {
  // both ways
  static const merhaba = 'merhaba';
  static const pano = 'pano';
  // phone → computer
  static const pil = 'pil';
  static const bildirim = 'bildirim';
  static const bildirimKalkti = 'bildirim-kalkti';
  static const girdi = 'girdi';
  static const medya = 'medya';
  static const ping = 'ping';
  static const smsListe = 'sms-liste';
  static const smsYeni = 'sms-yeni';
  static const smsSonuc = 'sms-sonuc';
  static const aramaGecmisi = 'arama-gecmisi';
  static const rehber = 'rehber';
  static const arama = 'arama';
  // computer → phone
  static const pong = 'pong';
  static const cal = 'cal';
  static const calDur = 'cal-dur';
  static const yanitla = 'yanitla';
  static const kapat = 'kapat';
  static const medyaDurum = 'medya-durum';
  static const hata = 'hata';
  static const iste = 'iste';
  static const smsGonder = 'sms-gonder';
  static const smsOkundu = 'sms-okundu';
  static const aramaYap = 'arama-yap';
  static const aramaCevapla = 'arama-cevapla';
  static const aramaReddet = 'arama-reddet';
  static const aramaKapat = 'arama-kapat';
}

/// The phone's own features over the channel (protocol 1.3, Android only):
/// each is turned on by the user and needs its permissions granted.
abstract final class TelFeature {
  static const sms = 'sms';
  static const arama = 'arama';
  static const rehber = 'rehber';

  static const all = [sms, arama, rehber];
}

/// What `iste` may ask for.
abstract final class IsteWhat {
  static const sms = 'sms';
  static const aramaGecmisi = 'arama-gecmisi';
  static const rehber = 'rehber';
}

/// `arama` states.
abstract final class AramaState {
  static const calan = 'calan';
  static const gorusmede = 'gorusmede';
  static const bitti = 'bitti';
}

/// `girdi` kinds.
abstract final class GirdiKind {
  static const hareket = 'hareket';
  static const tik = 'tik';
  static const basili = 'basili';
  static const birak = 'birak';
  static const kaydir = 'kaydir';
  static const yazi = 'yazi';
  static const tus = 'tus';
}

/// `girdi` buttons.
abstract final class GirdiButton {
  static const sol = 'sol';
  static const sag = 'sag';
  static const orta = 'orta';
}

/// `medya` actions.
abstract final class MedyaAction {
  static const oynatDuraklat = 'oynat-duraklat';
  static const sonraki = 'sonraki';
  static const onceki = 'onceki';
  static const sesArtir = 'ses-artir';
  static const sesAzalt = 'ses-azalt';
  static const sessiz = 'sessiz';
  static const durum = 'durum';
}

/// Keys a `tus` may name (the computer's KEYSYMS).
const Set<String> kKanalKeys = {
  'Enter', 'BackSpace', 'Tab', 'Escape', 'Delete', 'Left', 'Up', 'Right',
  'Down', 'Home', 'End', 'PageUp', 'PageDown', 'space', 'Super', 'F5', 'F11',
};

/// The messages this phone writes.
abstract final class KanalMessage {
  static Map<String, dynamic> merhaba({
    required String version,
    required String platform,
    required List<String> features,
  }) =>
      {
        't': KanalKind.merhaba,
        'app': 'LifeOS AnyWhere',
        'version': version,
        'platform': platform,
        'features': features,
      };

  static Map<String, dynamic> ping() => {'t': KanalKind.ping};

  static Map<String, dynamic> pil(int level, bool charging) =>
      {'t': KanalKind.pil, 'level': level, 'charging': charging};

  static Map<String, dynamic> pano(String text) => {'t': KanalKind.pano, 'text': text};

  static Map<String, dynamic> bildirimKalkti(String key) =>
      {'t': KanalKind.bildirimKalkti, 'key': key};

  static Map<String, dynamic> medya(String action) => {'t': KanalKind.medya, 'action': action};

  static Map<String, dynamic> hareket(double dx, double dy) => {
        't': KanalKind.girdi,
        'kind': GirdiKind.hareket,
        'dx': _round(dx),
        'dy': _round(dy),
      };

  static Map<String, dynamic> button(String kind, String button) =>
      {'t': KanalKind.girdi, 'kind': kind, 'button': button};

  static Map<String, dynamic> kaydir({int dx = 0, int dy = 0}) =>
      {'t': KanalKind.girdi, 'kind': GirdiKind.kaydir, 'dx': dx, 'dy': dy};

  static Map<String, dynamic> yazi(String text) =>
      {'t': KanalKind.girdi, 'kind': GirdiKind.yazi, 'text': text};

  static Map<String, dynamic> tus(String key) =>
      {'t': KanalKind.girdi, 'kind': GirdiKind.tus, 'key': key};

  static double _round(double v) => (v * 100).roundToDouble() / 100;

  static Map<String, dynamic> smsListe(List<SmsThread> threads) =>
      {'t': KanalKind.smsListe, 'threads': [for (final t in threads) t.toJson()]};

  static Map<String, dynamic> smsYeni(SmsMessage message) =>
      {'t': KanalKind.smsYeni, 'message': message.toNewJson()};

  static Map<String, dynamic> smsSonuc(String ref, bool ok, [String error = '']) =>
      {'t': KanalKind.smsSonuc, 'ref': ref, 'ok': ok, 'error': error};

  static Map<String, dynamic> aramaGecmisi(List<CallEntry> calls) =>
      {'t': KanalKind.aramaGecmisi, 'calls': [for (final c in calls) c.toJson()]};

  static Map<String, dynamic> rehber(List<PhoneContact> contacts) =>
      {'t': KanalKind.rehber, 'contacts': [for (final c in contacts) c.toJson()]};

  static Map<String, dynamic> arama(CallStateEvent e) =>
      {'t': KanalKind.arama, 'state': e.state, 'number': e.number, 'name': e.name};
}

/// [ms] since the epoch as the phone's local time, ISO without a zone
/// (`2026-12-08T14:05:00`), as the computer files it.
String kanalLocalIso(int ms) {
  final d = DateTime.fromMillisecondsSinceEpoch(ms);
  String two(int v) => v.toString().padLeft(2, '0');
  return '${d.year.toString().padLeft(4, '0')}-${two(d.month)}-${two(d.day)}'
      'T${two(d.hour)}:${two(d.minute)}:${two(d.second)}';
}

/// One SMS on this phone.
class SmsMessage {
  const SmsMessage({
    required this.id,
    this.number = '',
    this.name = '',
    this.mine = false,
    this.text = '',
    this.time = 0,
    this.read = true,
  });

  /// The phone's own SMS id (content://sms `_id`), as text.
  final String id;
  final String number;
  final String name;

  /// Sent from this phone.
  final bool mine;
  final String text;

  /// ms since the epoch.
  final int time;
  final bool read;

  factory SmsMessage.fromMap(Map<dynamic, dynamic> map) => SmsMessage(
        id: '${map['id'] ?? ''}',
        number: '${map['number'] ?? ''}',
        name: '${map['name'] ?? ''}',
        mine: map['mine'] == true,
        text: '${map['text'] ?? ''}',
        time: (map['when'] as num?)?.toInt() ?? 0,
        read: map['read'] != false,
      );

  /// In a thread of `sms-liste`.
  Map<String, dynamic> toJson() =>
      {'id': id, 'mine': mine, 'text': text, 'when': kanalLocalIso(time), 'read': read};

  /// `sms-yeni`'s message.
  Map<String, dynamic> toNewJson() =>
      {'id': id, 'number': number, 'name': name, 'text': text, 'when': kanalLocalIso(time)};
}

/// A conversation: the messages with one number, newest last.
class SmsThread {
  const SmsThread({this.key = '', required this.number, this.name = '', this.messages = const []});

  /// Left empty: the computer makes it from the number.
  final String key;
  final String number;
  final String name;
  final List<SmsMessage> messages;

  factory SmsThread.fromMap(Map<dynamic, dynamic> map) => SmsThread(
        key: '${map['key'] ?? ''}',
        number: '${map['number'] ?? ''}',
        name: '${map['name'] ?? ''}',
        messages: [
          for (final m in (map['messages'] as List<dynamic>? ?? const []))
            if (m is Map) SmsMessage.fromMap(m),
        ],
      );

  Map<String, dynamic> toJson() => {
        'key': key,
        'number': number,
        'name': name,
        'messages': [for (final m in messages) m.toJson()],
      };
}

/// Kinds of a call in `arama-gecmisi`.
abstract final class CallKind {
  static const gelen = 'gelen';
  static const giden = 'giden';
  static const cevapsiz = 'cevapsiz';
  static const reddedilen = 'reddedilen';

  /// Android's CallLog.Calls.TYPE → a kind; null for none of them.
  static String? fromAndroid(int type) => switch (type) {
        1 || 7 => gelen, // INCOMING, ANSWERED_EXTERNALLY
        2 => giden, // OUTGOING
        3 || 4 => cevapsiz, // MISSED, VOICEMAIL
        5 || 6 => reddedilen, // REJECTED, BLOCKED
        _ => null,
      };
}

/// One call in the phone's call log.
class CallEntry {
  const CallEntry({this.name = '', this.number = '', required this.kind, this.time = 0});

  final String name;
  final String number;
  final String kind;

  /// ms since the epoch.
  final int time;

  static CallEntry? fromMap(Map<dynamic, dynamic> map) {
    final type = map['type'];
    final kind = type is num ? CallKind.fromAndroid(type.toInt()) : '${map['kind'] ?? ''}';
    if (kind == null || kind.isEmpty) return null;
    return CallEntry(
      name: '${map['name'] ?? ''}',
      number: '${map['number'] ?? ''}',
      kind: kind,
      time: (map['when'] as num?)?.toInt() ?? 0,
    );
  }

  Map<String, dynamic> toJson() => {'name': name, 'number': number, 'kind': kind, 'when': kanalLocalIso(time)};
}

/// A contact: a name and its numbers (no photos).
class PhoneContact {
  const PhoneContact({required this.name, this.numbers = const []});

  final String name;
  final List<String> numbers;

  factory PhoneContact.fromMap(Map<dynamic, dynamic> map) => PhoneContact(
        name: '${map['name'] ?? ''}',
        numbers: [for (final n in (map['numbers'] as List<dynamic>? ?? const [])) '$n'],
      );

  Map<String, dynamic> toJson() => {'name': name, 'numbers': numbers};
}

/// The phone's call state changed.
class CallStateEvent {
  const CallStateEvent({required this.state, this.number = '', this.name = ''});

  /// calan, gorusmede or bitti.
  final String state;
  final String number;
  final String name;
}

/// What the phone itself reports for SMS and calls.
sealed class TelEvent {
  const TelEvent();
}

class SmsReceived extends TelEvent {
  const SmsReceived(this.message);
  final SmsMessage message;
}

class CallStateChanged extends TelEvent {
  const CallStateChanged(this.call);
  final CallStateEvent call;
}

/// The state of one computer's channel, as the settings screen shows it.
enum KanalState {
  /// Not connected and not trying (the computer is not on the network).
  kapali,

  /// Connecting, or waiting to try again.
  baglaniyor,

  /// Open.
  bagli,
}

/// The computer's `merhaba`.
class KanalHello {
  const KanalHello({
    this.name = '',
    this.version = '',
    this.features = const [],
    this.bluetooth = '',
    this.remote = false,
    this.remoteControl = false,
  });

  final String name;
  final String version;
  final List<String> features;

  /// The computer's Bluetooth adapter address ('' if it has none).
  final String bluetooth;

  /// `uzak`: this channel came through the support server (1.3).
  final bool remote;

  /// `uzakDenetim`: the computer may be used from this phone over the
  /// internet too (the computer's "İnternetten de kullanabilsin").
  final bool remoteControl;

  factory KanalHello.fromJson(Map<String, dynamic> json) => KanalHello(
        name: '${json['name'] ?? ''}',
        version: '${json['version'] ?? ''}',
        features: (json['features'] as List<dynamic>?)?.map((f) => '$f').toList() ?? const [],
        bluetooth: '${json['bluetooth'] ?? ''}',
        remote: json['uzak'] == true,
        remoteControl: json['uzakDenetim'] == true,
      );
}

/// What the computer plays (`medya-durum`).
class MediaStatus {
  const MediaStatus({this.title = '', this.artist = '', this.playing = false, this.player = ''});

  final String title;
  final String artist;
  final bool playing;
  final String player;

  bool get isEmpty => title.isEmpty && artist.isEmpty && player.isEmpty;

  factory MediaStatus.fromJson(Map<String, dynamic> json) => MediaStatus(
        title: '${json['title'] ?? ''}',
        artist: '${json['artist'] ?? ''}',
        playing: json['playing'] == true,
        player: '${json['player'] ?? ''}',
      );
}

/// A request the computer could not do (`hata`).
class KanalError {
  const KanalError({required this.computerId, required this.computerName, this.about = '', this.message = ''});

  final String computerId;
  final String computerName;
  final String about;
  final String message;
}

/// A notification on this phone (Android's NotificationListenerService).
class PhoneNotification {
  const PhoneNotification({
    required this.key,
    required this.app,
    this.appName = '',
    this.title = '',
    this.text = '',
    this.time = 0,
    this.canReply = false,
    this.canDismiss = true,
    this.icon,
  });

  final String key;

  /// The app's package name.
  final String app;
  final String appName;
  final String title;
  final String text;

  /// When it was posted, ms since epoch.
  final int time;
  final bool canReply;
  final bool canDismiss;

  /// The app's icon, a base64 PNG of at most 64 px and 64 KB.
  final String? icon;

  /// What the computer shows; an update that changes none of it is not sent.
  String get content => '$appName\u0000$title\u0000$text\u0000$canReply\u0000$canDismiss';

  factory PhoneNotification.fromMap(Map<dynamic, dynamic> map) {
    final icon = map['icon'];
    return PhoneNotification(
      key: '${map['key'] ?? ''}',
      app: '${map['app'] ?? ''}',
      appName: '${map['appName'] ?? ''}',
      title: '${map['title'] ?? ''}',
      text: '${map['text'] ?? ''}',
      time: (map['time'] as num?)?.toInt() ?? 0,
      canReply: map['canReply'] == true,
      canDismiss: map['canDismiss'] != false,
      // the computer takes at most 64 KB of PNG (base64 is 4/3 of that)
      icon: icon is String && icon.isNotEmpty && icon.length <= 87380 ? icon : null,
    );
  }

  Map<String, dynamic> toMessage() => {
        't': KanalKind.bildirim,
        'key': key,
        'app': app,
        'appName': appName,
        'title': title,
        'text': text,
        'time': time,
        'canReply': canReply,
        'canDismiss': canDismiss,
        if (icon != null) 'icon': icon,
      };
}

/// What the notification listener reports.
sealed class NotificationEvent {
  const NotificationEvent();
}

class NotificationPosted extends NotificationEvent {
  const NotificationPosted(this.notification);
  final PhoneNotification notification;
}

class NotificationRemoved extends NotificationEvent {
  const NotificationRemoved(this.key);
  final String key;
}

/// A battery reading.
class BatteryReading {
  const BatteryReading(this.level, this.charging);
  final int level;
  final bool charging;

  @override
  bool operator ==(Object other) =>
      other is BatteryReading && other.level == level && other.charging == charging;

  @override
  int get hashCode => Object.hash(level, charging);

  @override
  String toString() => 'BatteryReading($level%, charging: $charging)';
}

/// The channel's settings.
class KanalSettings {
  const KanalSettings({
    this.shareBattery = true,
    this.sendNotifications = true,
    this.mutedApps = const {},
    this.knownApps = const {},
    this.telephony = const {},
  });

  final bool shareBattery;

  /// The phone features the user turned on: sms, arama, rehber (off by
  /// default; each also needs its permissions).
  final Set<String> telephony;

  /// Android only.
  final bool sendNotifications;

  /// Packages whose notifications are not sent (default: none).
  final Set<String> mutedApps;

  /// Packages seen posting notifications → their names (the per-app list).
  final Map<String, String> knownApps;

  KanalSettings copyWith({
    bool? shareBattery,
    bool? sendNotifications,
    Set<String>? mutedApps,
    Map<String, String>? knownApps,
    Set<String>? telephony,
  }) =>
      KanalSettings(
        shareBattery: shareBattery ?? this.shareBattery,
        sendNotifications: sendNotifications ?? this.sendNotifications,
        mutedApps: mutedApps ?? this.mutedApps,
        knownApps: knownApps ?? this.knownApps,
        telephony: telephony ?? this.telephony,
      );
}
