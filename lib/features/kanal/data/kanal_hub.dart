import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:anyware/core/logger.dart';
import 'package:anyware/features/discovery/domain/device.dart';
import 'package:anyware/features/kanal/data/kanal_connection.dart';
import 'package:anyware/features/kanal/data/kanal_platform.dart';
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
    );
  }

  Future<void> save(KanalSettings s) async {
    await _prefs.setBool(_battery, s.shareBattery);
    await _prefs.setBool(_notifications, s.sendNotifications);
    await _prefs.setStringList(_muted, s.mutedApps.toList()..sort());
    await _prefs.setString(_apps, jsonEncode(s.knownApps));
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

  bool get connected => state == KanalState.bagli;
}

/// All the channels: one to each paired LifeOS computer on the network that
/// lists "kanal" and whose certificate is pinned. Sends the battery and the
/// notifications to every open channel, and does what the computers ask
/// (ring, answer or dismiss a notification, set the clipboard).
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
  }) : _settings = store.load() {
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
      ];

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
          ),
      ];

  KanalComputer? computer(String id) {
    for (final c in computers) {
      if (c.id == id) return c;
    }
    return null;
  }

  bool get anyOpen => _connections.values.any((c) => c.state == KanalState.bagli);

  /// Starts with this phone's device id (and its certificate fingerprint).
  void begin(String localId, {String? fingerprint}) {
    _localId = localId;
    _fingerprint = fingerprint;
    if (platform.hasNotifications) unawaited(refreshAccess());
    onDevices(_live);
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
      final existing = _connections[d.id];
      if (existing == null) {
        final connection = KanalConnection(
          target: target,
          localId: localId,
          fingerprint: _fingerprint,
          hello: KanalMessage.merhaba(version: appVersion, platform: platformName, features: features),
          onMessage: _onMessage,
          onOpen: _onOpen,
          onChange: _onChange,
          connector: connector,
          pingEvery: pingEvery,
          pongWait: pongWait,
          firstDelay: firstDelay,
          maxDelay: maxDelay,
        );
        _connections[d.id] = connection;
        _present.add(d.id);
        connection.reachable();
      } else {
        existing.update(target);
        if (_present.add(d.id)) existing.reachable(); // seen again
      }
    }
    for (final id in _present.toList()) {
      if (!here.containsKey(id)) {
        _present.remove(id);
        _connections[id]?.unreachable();
      }
    }
    _notify();
  }

  void _onTrustChanged() => onDevices(_live);

  void _drop(String id) {
    final c = _connections.remove(id);
    _present.remove(id);
    _pil.remove(id);
    _media.remove(id);
    _bonded.remove(id);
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
  }

  // ── what the computers say ──────────────────────────────────────────

  void _onOpen(KanalConnection c) {
    final filter = _pil.putIfAbsent(c.target.id, PilFilter.new)..reset();
    if (_settings.shareBattery) unawaited(_sendBattery(c, filter));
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

  void _onMessage(KanalConnection c, Map<String, dynamic> m) {
    final id = c.target.id;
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
    }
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
    for (final c in _connections.values) {
      if (c.state != KanalState.bagli) continue;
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
        if (n.title.isEmpty && n.text.isEmpty) return;
        if (_sentNotes[n.key] == n.content) return;
        var sent = false;
        for (final c in _connections.values) {
          if (c.send(n.toMessage())) sent = true;
        }
        if (sent) _sentNotes[n.key] = n.content;
      case NotificationRemoved(:final key):
        if (_sentNotes.remove(key) == null) return;
        for (final c in _connections.values) {
          c.send(KanalMessage.bildirimKalkti(key));
        }
    }
  }

  /// The battery and the notification listener only while a channel is open.
  void _updateSubscriptions() {
    if (_disposed) return;
    final open = anyOpen;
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
      for (final c in _connections.values) {
        if (c.state == KanalState.bagli) {
          unawaited(_sendBattery(c, _pil.putIfAbsent(c.target.id, PilFilter.new)..reset()));
        }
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
    unawaited(_batterySub?.cancel());
    unawaited(_notesSub?.cancel());
    for (final c in _connections.values) {
      unawaited(c.dispose());
    }
    _connections.clear();
    unawaited(_errors.close());
    super.dispose();
  }
}
