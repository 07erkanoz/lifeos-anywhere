import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:anyware/core/logger.dart';
import 'package:anyware/features/discovery/domain/device.dart';
import 'package:anyware/features/kanal/data/kanal_connection.dart';
import 'package:anyware/features/kanal/data/kanal_platform.dart';
import 'package:anyware/features/kanal/data/kanal_uzak.dart';
import 'package:anyware/features/kanal/domain/kanal_models.dart';
import 'package:anyware/features/pairing/data/trust_store.dart';

final _log = AppLogger('KanalHub');

/// The channel's settings, in SharedPreferences.
class KanalStore {
  KanalStore(this._prefs);

  final SharedPreferences _prefs;

  static const _battery = 'kanal_pil_v1';
  static const _notifications = 'kanal_bildirim_v1';
  static const _muted = 'kanal_kapali_uygulamalar_v1';
  static const _apps = 'kanal_uygulamalar_v1';
  static const _telephony = 'kanal_telefon_v1';
  static const _known = 'kanal_bilinen_v1';
  static const _synced = 'kanal_esitlenen_v1';

  KanalSettings load() {
    var apps = <String, String>{};
    try {
      final raw = _prefs.getString(_apps);
      if (raw != null) {
        apps = (jsonDecode(raw) as Map<String, dynamic>).map((k, v) => MapEntry(k, '$v'));
      }
    } catch (_) {}
    return KanalSettings(
      shareBattery: _prefs.getBool(_battery) ?? true,
      sendNotifications: _prefs.getBool(_notifications) ?? true,
      mutedApps: (_prefs.getStringList(_muted) ?? const []).toSet(),
      knownApps: apps,
      telephony: (_prefs.getStringList(_telephony) ?? const []).where(TelFeature.all.contains).toSet(),
    );
  }

  /// Computers seen on the network listing "kanal": only these are tried
  /// over the internet.
  Set<String> loadKnown() => (_prefs.getStringList(_known) ?? const []).toSet();

  Future<void> saveKnown(Set<String> ids) => _prefs.setStringList(_known, ids.toList()..sort());

  /// Computers the user chose to sync with (everything beyond the
  /// clipboard); none at first.
  Set<String> loadSynced() => (_prefs.getStringList(_synced) ?? const []).toSet();

  Future<void> saveSynced(Set<String> ids) => _prefs.setStringList(_synced, ids.toList()..sort());

  Future<void> save(KanalSettings s) async {
    await _prefs.setBool(_battery, s.shareBattery);
    await _prefs.setBool(_notifications, s.sendNotifications);
    await _prefs.setStringList(_muted, s.mutedApps.toList()..sort());
    await _prefs.setString(_apps, jsonEncode(s.knownApps));
    await _prefs.setStringList(_telephony, s.telephony.toList()..sort());
  }
}

/// One LifeOS computer as the screens show it.
class KanalComputer {
  const KanalComputer({
    required this.id,
    required this.name,
    required this.state,
    this.hello,
    this.media = const MediaStatus(),
    this.lastError = '',
    this.bluetoothBonded,
    this.remote = false,
    this.synced = false,
  });

  final String id;
  final String name;
  final KanalState state;
  final KanalHello? hello;
  final MediaStatus media;
  final String lastError;

  /// Whether this phone is bonded with the computer's Bluetooth adapter; null
  /// when unknown (no adapter, not Android, not asked yet).
  final bool? bluetoothBonded;

  /// The channel goes over the internet (through the support server).
  final bool remote;

  /// The user chose to sync with this computer: battery, notifications,
  /// SMS, calls, contacts, ringing, using it, the internet route. Without
  /// it the channel carries the clipboard only.
  final bool synced;

  bool get connected => state == KanalState.bagli;

  /// "Bilgisayarı kullan" works: synced, on the network, or over the
  /// internet when the computer allows it there too (`uzakDenetim`).
  bool get canUse => synced && connected && (!remote || (hello?.remoteControl ?? false));
}

/// All the channels: one to each paired LifeOS computer on the network that
/// lists "kanal" and whose certificate is pinned. The clipboard goes to and
/// from every one of them (as files and messages do, outside the channel);
/// everything else only with the computers the user chose to sync with
/// ([synced]): the battery, the notifications, SMS, calls and contacts,
/// ringing, using the computer, and the channel over the internet.
class KanalHub extends ChangeNotifier {
  KanalHub({
    required this.trust,
    required this.platform,
    required this.clipboard,
    required this.battery,
    required this.store,
    required this.text,
    required this.appVersion,
    required this.platformName,
    this.connector = pinnedConnect,
    this.pingEvery = const Duration(seconds: 240),
    this.pongWait = const Duration(seconds: 30),
    this.firstDelay = const Duration(seconds: 2),
    this.maxDelay = const Duration(minutes: 5),
    this.remoteAfter = const Duration(seconds: 30),
    this.remoteFirstDelay = const Duration(seconds: 15),
    this.remoteMaxDelay = const Duration(minutes: 10),
    this.remoteInner,
  })  : _settings = store.load(),
        _known = store.loadKnown(),
        _synced = store.loadSynced() {
    trust.addListener(_onTrustChanged);
  }

  final TrustStore trust;
  final KanalPlatform platform;
  final KanalClipboard clipboard;
  final BatterySource battery;
  final KanalStore store;

  /// A localized string (the ringing notification's words).
  final String Function(String key) text;
  final String appVersion;

  /// 'android' or 'ios'.
  final String platformName;
  final KanalConnector connector;
  final Duration pingEvery;
  final Duration pongWait;
  final Duration firstDelay;
  final Duration maxDelay;

  /// How long a computer is away from the network (or not seen since the
  /// start) before the channel goes over the internet.
  final Duration remoteAfter;

  /// The backoff over the internet: each attempt is a session on the server
  /// (at most 6 in 10 minutes), so it starts slower than on the network.
  final Duration remoteFirstDelay;
  final Duration remoteMaxDelay;

  /// Opens the TLS WebSocket to the loopback end over the internet (tests;
  /// else pinnedConnect with a longer wait).
  final KanalConnector? remoteInner;

  String? _localId;
  String? _fingerprint;
  bool _disposed = false;
  KanalSettings _settings;
  bool _notificationAccess = false;
  List<Device> _live = const [];

  final Map<String, KanalConnection> _connections = {};
  final Set<String> _present = {};
  final Map<String, PilFilter> _pil = {};
  final Map<String, MediaStatus> _media = {};
  final Map<String, bool?> _bonded = {};

  /// Computers synced with (see [isSynced]).
  final Set<String> _synced;

  // over the internet
  KanalRelay? _relay;
  final Set<String> _known;
  DateTime? _startedAt;
  final Map<String, DateTime> _leftAt = {};
  Timer? _remoteCheck;
  DateTime? _remoteDue;

  // SMS, calls, contacts
  final Set<String> _granted = {};
  Map<String, Set<String>> _telPackages = const {};
  StreamSubscription<TelEvent>? _telSub;

  /// Notifications sent, by key → what was sent (an unchanged update is not
  /// sent again).
  final Map<String, String> _sentNotes = {};

  StreamSubscription<void>? _batterySub;
  StreamSubscription<NotificationEvent>? _notesSub;
  final StreamController<KanalError> _errors = StreamController<KanalError>.broadcast();

  KanalSettings get settings => _settings;
  bool get notificationAccess => _notificationAccess;

  /// The computers' `hata` messages.
  Stream<KanalError> get errors => _errors.stream;

  /// What this phone tells each computer it can do.
  List<String> get features => [
        KanalKind.pil,
        if (platform.hasNotifications) KanalKind.bildirim,
        KanalKind.pano,
        KanalKind.cal,
        KanalKind.girdi,
        KanalKind.medya,
        for (final f in TelFeature.all)
          if (telephonyActive(f)) f,
      ];

  /// What a computer that is not synced with is told: the clipboard only.
  static const List<String> clipboardOnly = [KanalKind.pano];

  /// The merhaba computer [id] gets.
  Map<String, dynamic> _helloFor(String id) => KanalMessage.merhaba(
      version: appVersion, platform: platformName, features: isSynced(id) ? features : clipboardOnly);

  /// Whether the user chose to sync with computer [id].
  bool isSynced(String id) => _synced.contains(id);

  /// The open channels to computers synced with.
  Iterable<KanalConnection> get _syncedOpen =>
      _connections.values.where((c) => c.state == KanalState.bagli && isSynced(c.target.id));

  /// Whether phone feature [f] (sms, arama, rehber) is on and allowed.
  bool telephonyActive(String f) =>
      _settings.telephony.contains(f) && _granted.contains(f) && platform.telephonyFeatures.contains(f);

  /// Whether [f]'s permissions are granted (as last checked).
  bool telephonyGranted(String f) => _granted.contains(f);

  List<KanalComputer> get computers => [
        for (final c in _connections.values)
          KanalComputer(
            id: c.target.id,
            name: c.computerHello?.name.isNotEmpty == true ? c.computerHello!.name : c.target.name,
            state: c.state,
            hello: c.computerHello,
            media: _media[c.target.id] ?? const MediaStatus(),
            lastError: c.lastError,
            bluetoothBonded: _bonded[c.target.id],
            remote: c.route == KanalRoute.uzak || (c.computerHello?.remote ?? false),
            synced: isSynced(c.target.id),
          ),
      ];

  KanalComputer? computer(String id) {
    for (final c in computers) {
      if (c.id == id) return c;
    }
    return null;
  }

  bool get anyOpen => _connections.values.any((c) => c.state == KanalState.bagli);

  /// Whether a channel to a computer synced with is open (the battery,
  /// notification and telephony listeners run only then).
  bool get anySyncedOpen => _syncedOpen.isNotEmpty;

  /// Starts with this phone's device id (and its certificate fingerprint).
  void begin(String localId, {String? fingerprint}) {
    _localId = localId;
    _fingerprint = fingerprint;
    _startedAt ??= DateTime.now();
    if (platform.hasNotifications) unawaited(refreshAccess());
    if (platform.telephonyFeatures.isNotEmpty) unawaited(refreshTelephony());
    onDevices(_live);
    _scheduleRemoteCheck(remoteAfter);
  }

  /// Whether [d] gets a channel: paired with a token, its certificate
  /// pinned, and it lists "kanal".
  bool eligible(Device d) {
    if (!d.capabilities.contains(kKanalCapability)) return false;
    final paired = trust.byId(d.id);
    return paired != null && !paired.isLegacy && paired.isPinned;
  }

  /// Discovery's list of devices on the network.
  void onDevices(List<Device> live) {
    _live = live;
    final localId = _localId;
    if (localId == null || _disposed) return;
    final here = <String, Device>{for (final d in live) if (eligible(d)) d.id: d};

    // pairings removed (or no longer pinned): their channels go
    for (final id in _connections.keys.toList()) {
      final paired = trust.byId(id);
      if (paired == null || paired.isLegacy || !paired.isPinned) _drop(id);
    }

    for (final d in here.values) {
      final paired = trust.byId(d.id)!;
      final target = KanalTarget(
        id: d.id,
        name: d.name.isNotEmpty ? d.name : paired.name,
        ip: d.ip,
        port: d.port,
        pin: paired.fingerprint!,
        token: paired.token!,
      );
      if (_known.add(d.id)) unawaited(store.saveKnown(_known));
      _leftAt.remove(d.id);
      final existing = _connections[d.id];
      if (existing == null) {
        final connection = _newConnection(target, localId);
        _present.add(d.id);
        connection.reachable();
      } else if (existing.route != KanalRoute.lan) {
        // back on the network: the internet channel closes, this one opens
        _present.add(d.id);
        existing.useRoute(
          KanalRoute.lan,
          connector: connector,
          target: target,
          firstDelay: firstDelay,
          maxDelay: maxDelay,
        );
        existing.reachable();
      } else {
        existing.update(target);
        if (_present.add(d.id)) existing.reachable(); // seen again
      }
    }
    var left = false;
    for (final id in _present.toList()) {
      if (!here.containsKey(id)) {
        _present.remove(id);
        _leftAt[id] = DateTime.now();
        _connections[id]?.unreachable();
        left = true;
      }
    }
    if (left) _scheduleRemoteCheck(remoteAfter);
    _notify();
  }

  KanalConnection _newConnection(KanalTarget target, String localId) {
    final connection = KanalConnection(
      target: target,
      localId: localId,
      fingerprint: _fingerprint,
      hello: _helloFor(target.id),
      onMessage: _onMessage,
      onOpen: _onOpen,
      onChange: _onChange,
      connector: connector,
      pingEvery: pingEvery,
      pongWait: pongWait,
      firstDelay: firstDelay,
      maxDelay: maxDelay,
    );
    _connections[target.id] = connection;
    return connection;
  }

  void _onTrustChanged() {
    onDevices(_live);
    _evaluateRemote();
  }

  // ── over the internet ───────────────────────────────────────────────

  /// The way over the internet (İleti's mailbox on the support server).
  void useRelay(KanalRelay relay) {
    _relay = relay;
    _evaluateRemote();
  }

  /// The relay's view changed (who is online, the mailbox on or off).
  void relayChanged() => _evaluateRemote();

  void _scheduleRemoteCheck(Duration after) {
    if (_disposed) return;
    final due = DateTime.now().add(after);
    final current = _remoteDue;
    if (current != null && _remoteCheck != null && current.isBefore(due)) return;
    _remoteCheck?.cancel();
    _remoteDue = due;
    _remoteCheck = Timer(after, () {
      _remoteCheck = null;
      _remoteDue = null;
      _evaluateRemote();
    });
  }

  /// Network first: a paired computer that lists "kanal", is not on this
  /// network and has not been for [remoteAfter], whose box is known and
  /// which is online gets its channel over the internet. One that is no
  /// longer online (or the mailbox was turned off) is not tried any more.
  void _evaluateRemote() {
    final localId = _localId;
    if (_disposed || localId == null) return;
    final relay = _relay;
    final now = DateTime.now();
    Duration? soonest;
    var changed = false;
    for (final paired in trust.devices) {
      final id = paired.id;
      if (_present.contains(id)) continue;
      final c = _connections[id];
      final usable = relay != null &&
          relay.enabled &&
          isSynced(id) &&
          _known.contains(id) &&
          !paired.isLegacy &&
          paired.isPinned &&
          relay.canReach(id) &&
          relay.online(id);
      if (!usable) {
        if (c != null && c.route == KanalRoute.uzak && c.wanted) {
          c.unreachable();
          changed = true;
        }
        continue;
      }
      if (c != null && c.route == KanalRoute.uzak) {
        if (!c.wanted) c.reachable();
        continue;
      }
      if (c != null && c.state == KanalState.bagli) continue; // the network channel still works
      final away = now.difference(_leftAt[id] ?? _startedAt ?? now);
      if (away < remoteAfter) {
        final rest = remoteAfter - away;
        if (soonest == null || rest < soonest) soonest = rest;
        continue;
      }
      final target = c?.target ??
          KanalTarget(
            id: id,
            name: paired.name,
            ip: InternetAddress.loopbackIPv4.address,
            port: 0,
            pin: paired.fingerprint!,
            token: paired.token!,
          );
      final connection = c ?? _newConnection(target, localId);
      connection.useRoute(
        KanalRoute.uzak,
        connector: remoteConnector(relay, id, inner: remoteInner ?? _defaultRemoteInner),
        firstDelay: remoteFirstDelay,
        maxDelay: remoteMaxDelay,
      );
      connection.reachable();
      changed = true;
    }
    if (soonest != null) _scheduleRemoteCheck(soonest);
    if (changed) _notify();
  }

  static Future<WebSocket> _defaultRemoteInner(Uri url, Map<String, String> headers, String pin) =>
      pinnedConnect(url, headers, pin, timeout: const Duration(seconds: 60));

  void _drop(String id) {
    final c = _connections.remove(id);
    _present.remove(id);
    _pil.remove(id);
    _media.remove(id);
    _bonded.remove(id);
    _leftAt.remove(id);
    if (c != null) unawaited(c.dispose());
    _updateSubscriptions();
  }

  /// The app came to the foreground: computers on the network are tried at
  /// once.
  void resumed() {
    for (final id in _present) {
      _connections[id]?.reachable();
    }
    if (platform.hasNotifications) unawaited(refreshAccess());
    if (platform.telephonyFeatures.isNotEmpty) unawaited(refreshTelephony());
    _evaluateRemote();
  }

  // ── what the computers say ──────────────────────────────────────────

  void _onOpen(KanalConnection c) {
    final filter = _pil.putIfAbsent(c.target.id, PilFilter.new)..reset();
    if (_settings.shareBattery && isSynced(c.target.id)) unawaited(_sendBattery(c, filter));
    _updateSubscriptions();
  }

  void _onChange(KanalConnection c) {
    final bluetooth = c.computerHello?.bluetooth ?? '';
    if (bluetooth.isNotEmpty && !_bonded.containsKey(c.target.id)) {
      _bonded[c.target.id] = null;
      unawaited(_checkBond(c.target.id, bluetooth));
    }
    _updateSubscriptions();
    _notify();
  }

  /// What a computer not synced with may still send; anything else from it
  /// is ignored (its merhaba told it this phone offers the clipboard only).
  static const _alwaysAllowed = {KanalKind.pano, KanalKind.hata};

  void _onMessage(KanalConnection c, Map<String, dynamic> m) {
    final id = c.target.id;
    if (!isSynced(id) && !_alwaysAllowed.contains(m['t'])) return;
    switch (m['t']) {
      case KanalKind.cal:
        _log.info('${c.target.name} rings this phone');
        unawaited(platform.ring(
          title: text('kanalRingTitle'),
          stop: text('kanalRingStop'),
          channel: text('kanalRingChannel'),
        ));
      case KanalKind.calDur:
        unawaited(platform.stopRing());
      case KanalKind.yanitla:
        final key = '${m['key'] ?? ''}';
        final reply = '${m['text'] ?? ''}';
        if (key.isNotEmpty && reply.isNotEmpty) {
          unawaited(platform.reply(key, reply).then((ok) {
            if (!ok) _log.info('Could not answer $key');
          }));
        }
      case KanalKind.kapat:
        final key = '${m['key'] ?? ''}';
        if (key.isNotEmpty) {
          _sentNotes.remove(key); // the computer closed its copy already
          unawaited(platform.dismiss(key));
        }
      case KanalKind.pano:
        final value = m['text'];
        if (value is String && value.isNotEmpty) unawaited(clipboard.set(value));
      case KanalKind.medyaDurum:
        _media[id] = MediaStatus.fromJson(m);
        _notify();
      case KanalKind.hata:
        _errors.add(KanalError(
          computerId: id,
          computerName: c.target.name,
          about: '${m['about'] ?? ''}',
          message: '${m['message'] ?? ''}',
        ));
      case KanalKind.iste:
        final what = '${m['what'] ?? ''}';
        unawaited(_sendList(c, what));
      case KanalKind.smsGonder:
        unawaited(_sendSms(c, m));
      case KanalKind.smsOkundu:
        final ids = [for (final x in (m['ids'] is List ? m['ids'] as List : const [])) '$x'];
        if (telephonyActive(TelFeature.sms) && ids.isNotEmpty) unawaited(platform.markSmsRead(ids));
      case KanalKind.aramaYap:
        final number = '${m['number'] ?? ''}'.trim();
        if (telephonyActive(TelFeature.arama) && number.isNotEmpty) {
          unawaited(platform.placeCall(number).then((ok) {
            if (!ok) _log.info('Could not call');
          }));
        }
      case KanalKind.aramaCevapla:
        if (telephonyActive(TelFeature.arama)) unawaited(platform.answerCall());
      case KanalKind.aramaReddet || KanalKind.aramaKapat:
        if (telephonyActive(TelFeature.arama)) unawaited(platform.endCall());
    }
  }

  // ── SMS, calls, contacts ────────────────────────────────────────────

  /// The list [what] (`iste`'s sms, arama-gecmisi, rehber) to [c], if that
  /// feature is on.
  Future<void> _sendList(KanalConnection c, String what) async {
    try {
      switch (what) {
        case IsteWhat.sms when telephonyActive(TelFeature.sms):
          final threads = await platform.smsThreads();
          c.send(KanalMessage.smsListe(threads));
        case IsteWhat.aramaGecmisi when telephonyActive(TelFeature.arama):
          final calls = await platform.callLog();
          c.send(KanalMessage.aramaGecmisi(calls));
        case IsteWhat.rehber when telephonyActive(TelFeature.rehber):
          final contacts = await platform.contacts();
          c.send(KanalMessage.rehber(contacts));
      }
    } catch (e) {
      _log.warning('$what: $e');
    }
  }

  Future<void> _sendSms(KanalConnection c, Map<String, dynamic> m) async {
    final ref = '${m['ref'] ?? ''}';
    final number = '${m['number'] ?? ''}'.trim();
    final body = '${m['text'] ?? ''}';
    if (!telephonyActive(TelFeature.sms)) {
      c.send(KanalMessage.smsSonuc(ref, false, 'SMS bu telefonda kapalı'));
      return;
    }
    if (number.isEmpty || body.isEmpty) {
      c.send(KanalMessage.smsSonuc(ref, false, 'numara ya da metin boş'));
      return;
    }
    String? error;
    try {
      error = await platform.sendSms(number, body);
    } catch (e) {
      error = '$e';
    }
    c.send(KanalMessage.smsSonuc(ref, error == null, error ?? ''));
  }

  void _onTelephony(TelEvent event) {
    final message = switch (event) {
      SmsReceived(:final message) when telephonyActive(TelFeature.sms) => KanalMessage.smsYeni(message),
      CallStateChanged(:final call) when telephonyActive(TelFeature.arama) => KanalMessage.arama(call),
      _ => null,
    };
    if (message == null) return;
    for (final c in _syncedOpen) {
      c.send(message);
    }
  }

  /// Checks which phone features are allowed now (the user may have changed
  /// it in the system settings) and which apps are the default SMS app and
  /// dialer.
  Future<void> refreshTelephony() async {
    final before = {for (final f in TelFeature.all) if (telephonyActive(f)) f};
    for (final f in platform.telephonyFeatures) {
      if (await platform.telephonyGranted(f)) {
        _granted.add(f);
      } else {
        _granted.remove(f);
      }
    }
    try {
      _telPackages = await platform.telephonyPackages();
    } catch (_) {}
    if (_disposed) return;
    final after = {for (final f in TelFeature.all) if (telephonyActive(f)) f};
    if (before.length != after.length || !before.containsAll(after)) _featuresChanged();
    _notify();
  }

  /// Turns phone feature [f] on (asking for its permissions) or off; false
  /// when the permissions were refused.
  Future<bool> setTelephony(String f, bool on) async {
    if (!platform.telephonyFeatures.contains(f)) return false;
    if (on) {
      final granted = await platform.telephonyGranted(f) || await platform.requestTelephony(f);
      if (!granted) {
        _granted.remove(f);
        _notify();
        return false;
      }
      _granted.add(f);
      try {
        _telPackages = await platform.telephonyPackages();
      } catch (_) {}
    }
    final next = {..._settings.telephony};
    on ? next.add(f) : next.remove(f);
    await _save(_settings.copyWith(telephony: next));
    _featuresChanged();
    if (on) {
      // the computers asked for the lists when the channel opened; this one is new to them
      final what = switch (f) {
        TelFeature.sms => IsteWhat.sms,
        TelFeature.arama => IsteWhat.aramaGecmisi,
        _ => IsteWhat.rehber,
      };
        for (final c in _syncedOpen) {
        unawaited(_sendList(c, what));
      }
    }
    return true;
  }

  Future<void> openAppSettings() => platform.openAppSettings();

  /// This phone's features changed: every channel's merhaba is the new one,
  /// and open channels get it again (the computer takes the new features).
  void _featuresChanged() {
    for (final c in _connections.values) {
      if (!isSynced(c.target.id)) continue; // its merhaba (the clipboard) is the same
      final hello = _helloFor(c.target.id);
      c.hello = hello;
      c.send(hello);
    }
    _updateSubscriptions();
  }

  /// Syncs with computer [id] or stops: its channel gets the new merhaba
  /// (the computer asks for the lists, or forgets them), the battery goes
  /// at once, and the internet route is used or left.
  Future<void> setSynced(String id, bool on) async {
    if (on ? !_synced.add(id) : !_synced.remove(id)) return;
    await store.saveSynced(_synced);
    final c = _connections[id];
    if (c != null) {
      final hello = _helloFor(id);
      c.hello = hello;
      c.send(hello);
      if (!on && c.route == KanalRoute.uzak) {
        _connections.remove(id);
        _pil.remove(id);
        _media.remove(id);
        unawaited(c.dispose());
      } else if (on && c.state == KanalState.bagli && _settings.shareBattery) {
        unawaited(_sendBattery(c, _pil.putIfAbsent(id, PilFilter.new)..reset()));
      }
    }
    _updateSubscriptions();
    _evaluateRemote();
    _notify();
  }

  /// Whether [app]'s notifications stay on the phone: the default SMS app's
  /// while sms is on, the dialer's while arama is (the computer shows those
  /// itself).
  bool _handledElsewhere(String app) {
    for (final MapEntry(key: f, value: packages) in _telPackages.entries) {
      if (packages.contains(app) && telephonyActive(f)) return true;
    }
    return false;
  }

  // ── what this phone sends ───────────────────────────────────────────

  /// Sends [message] to computer [id]; false if its channel is not open.
  bool send(String id, Map<String, dynamic> message) => _connections[id]?.send(message) ?? false;

  /// This phone's clipboard to computer [id]: null if the clipboard has no
  /// text, else whether it went.
  Future<bool?> sendClipboard(String id) async {
    final value = await clipboard.get();
    if (value == null || value.isEmpty) return null;
    return send(id, KanalMessage.pano(value));
  }

  Future<void> _sendBattery(KanalConnection c, PilFilter filter) async {
    final reading = await battery.read();
    if (reading == null || c.state != KanalState.bagli) return;
    if (filter.take(reading)) c.send(KanalMessage.pil(reading.level, reading.charging));
  }

  Future<void> _onBatteryNudge() async {
    if (!_settings.shareBattery) return;
    final reading = await battery.read();
    if (reading == null) return;
    for (final c in _syncedOpen) {
      final filter = _pil.putIfAbsent(c.target.id, PilFilter.new);
      if (filter.take(reading)) c.send(KanalMessage.pil(reading.level, reading.charging));
    }
  }

  void _onNotification(NotificationEvent event) {
    switch (event) {
      case NotificationPosted(:final notification):
        final n = notification;
        if (n.app.isNotEmpty && _settings.knownApps[n.app] != n.appName && n.appName.isNotEmpty) {
          _settings = _settings.copyWith(knownApps: {..._settings.knownApps, n.app: n.appName});
          unawaited(store.save(_settings));
          _notify();
        }
        if (!_settings.sendNotifications || _settings.mutedApps.contains(n.app)) return;
        if (_handledElsewhere(n.app)) return;
        if (n.title.isEmpty && n.text.isEmpty) return;
        if (_sentNotes[n.key] == n.content) return;
        var sent = false;
        for (final c in _syncedOpen) {
          if (c.send(n.toMessage())) sent = true;
        }
        if (sent) _sentNotes[n.key] = n.content;
      case NotificationRemoved(:final key):
        if (_sentNotes.remove(key) == null) return;
        for (final c in _syncedOpen) {
          c.send(KanalMessage.bildirimKalkti(key));
        }
    }
  }

  /// The battery and the notification listener only while a channel is open.
  void _updateSubscriptions() {
    if (_disposed) return;
    final open = anySyncedOpen;
    if (open && _settings.shareBattery) {
      _batterySub ??= battery.changes.listen((_) => unawaited(_onBatteryNudge()));
    } else {
      unawaited(_batterySub?.cancel());
      _batterySub = null;
    }
    if (open && _settings.sendNotifications && platform.hasNotifications) {
      _notesSub ??= platform.notifications.listen(_onNotification, onError: (Object e) {
        _log.warning('Notification listener: $e');
      });
    } else {
      unawaited(_notesSub?.cancel());
      _notesSub = null;
      if (!open) _sentNotes.clear(); // a new channel starts with nothing shown
    }
    if (open && (telephonyActive(TelFeature.sms) || telephonyActive(TelFeature.arama))) {
      _telSub ??= platform.telephonyEvents.listen(_onTelephony, onError: (Object e) {
        _log.warning('Telephony: $e');
      });
    } else {
      unawaited(_telSub?.cancel());
      _telSub = null;
    }
  }

  // ── settings ────────────────────────────────────────────────────────

  Future<void> _save(KanalSettings next) async {
    _settings = next;
    _updateSubscriptions();
    _notify();
    await store.save(next);
  }

  Future<void> setShareBattery(bool on) async {
    await _save(_settings.copyWith(shareBattery: on));
    if (on) {
      for (final c in _syncedOpen) {
        unawaited(_sendBattery(c, _pil.putIfAbsent(c.target.id, PilFilter.new)..reset()));
      }
    }
  }

  Future<void> setSendNotifications(bool on) async {
    await _save(_settings.copyWith(sendNotifications: on));
    if (on) await refreshAccess();
  }

  Future<void> setAppMuted(String app, bool muted) {
    final next = {..._settings.mutedApps};
    muted ? next.add(app) : next.remove(app);
    return _save(_settings.copyWith(mutedApps: next));
  }

  Future<void> refreshAccess() async {
    final access = await platform.notificationAccess();
    if (access != _notificationAccess) {
      _notificationAccess = access;
      _notify();
    }
  }

  Future<void> openNotificationAccess() => platform.openNotificationAccess();

  // ── Bluetooth ───────────────────────────────────────────────────────

  Future<void> _checkBond(String id, String address) async {
    final bonded = await platform.bluetoothBonded(address);
    if (_disposed || !_connections.containsKey(id)) return;
    _bonded[id] = bonded;
    _notify();
  }

  /// Starts Bluetooth pairing with computer [id]'s adapter.
  Future<bool> pairBluetooth(String id) async {
    final address = _connections[id]?.computerHello?.bluetooth ?? '';
    if (address.isEmpty) return false;
    final ok = await platform.bluetoothPair(address);
    // the bond completes after both sides confirm: the screen asks again
    // later (recheckBond); already bonded shows at once
    unawaited(recheckBond(id));
    return ok;
  }

  /// Asks again whether computer [id] is bonded (after pairing).
  Future<void> recheckBond(String id) async {
    final address = _connections[id]?.computerHello?.bluetooth ?? '';
    if (address.isNotEmpty) await _checkBond(id, address);
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    trust.removeListener(_onTrustChanged);
    _remoteCheck?.cancel();
    unawaited(_batterySub?.cancel());
    unawaited(_notesSub?.cancel());
    unawaited(_telSub?.cancel());
    for (final c in _connections.values) {
      unawaited(c.dispose());
    }
    _connections.clear();
    unawaited(_errors.close());
    super.dispose();
  }
}
