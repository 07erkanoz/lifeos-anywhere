import 'dart:async';
import 'dart:io';

import 'package:battery_plus/battery_plus.dart';
import 'package:flutter/services.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:permission_handler/permission_handler.dart' as ph show openAppSettings;
import 'package:vibration/vibration.dart';

import 'package:anyware/core/logger.dart';
import 'package:anyware/features/kanal/domain/kanal_models.dart';

final _log = AppLogger('KanalPlatform');

/// What the channel needs from the phone itself: its notifications, ringing,
/// Bluetooth. Android does it natively (android/…/Kanal*.kt); elsewhere
/// [FallbackKanalPlatform].
abstract class KanalPlatform {
  /// Whether this phone can forward its notifications (Android).
  bool get hasNotifications;

  /// Notifications posted and removed, while someone listens; nothing is
  /// kept for later.
  Stream<NotificationEvent> get notifications;

  /// Whether the user gave notification access.
  Future<bool> notificationAccess();

  /// Opens the system's notification access settings.
  Future<void> openNotificationAccess();

  /// Answers notification [key] with [text] through its RemoteInput.
  Future<bool> reply(String key, String text);

  /// Dismisses notification [key].
  Future<void> dismiss(String key);

  /// Rings loudly until [stopRing] or 60 s; [title] and [stop] are the
  /// notification's words.
  Future<void> ring({required String title, required String stop, required String channel});

  Future<void> stopRing();

  /// Whether this phone is bonded with the Bluetooth device [address]; null
  /// where that cannot be known (not Android).
  Future<bool?> bluetoothBonded(String address);

  /// Starts Bluetooth pairing with [address] (asks for BLUETOOTH_CONNECT).
  Future<bool> bluetoothPair(String address);

  // ── SMS, calls, contacts (protocol 1.3; Android only) ─────────────────

  /// Which of [TelFeature.all] this phone can give at all (none on iOS).
  Set<String> get telephonyFeatures;

  /// Whether [feature]'s permissions are granted.
  Future<bool> telephonyGranted(String feature);

  /// Asks for [feature]'s permissions; whether they are granted now.
  Future<bool> requestTelephony(String feature);

  /// Opens the app's page in the system settings (a permission refused for
  /// good is given there).
  Future<void> openAppSettings();

  /// New SMS and call state changes, while someone listens.
  Stream<TelEvent> get telephonyEvents;

  /// The last 50 conversations, each with its last 50 messages.
  Future<List<SmsThread>> smsThreads();

  /// The last 200 calls, newest first.
  Future<List<CallEntry>> callLog();

  Future<List<PhoneContact>> contacts();

  /// Sends an SMS (in parts when long): null when it went, else why not.
  Future<String?> sendSms(String number, String text);

  /// Marks SMS [ids] read (only the default SMS app may: otherwise nothing
  /// happens).
  Future<void> markSmsRead(List<String> ids);

  /// Calls [number] from this phone's own line.
  Future<bool> placeCall(String number);

  /// Answers the ringing call.
  Future<bool> answerCall();

  /// Rejects the ringing call or ends the current one (Android 9+).
  Future<bool> endCall();

  /// Packages whose own notifications the channel does not forward while a
  /// feature is on, by feature: the default SMS app (sms) and the default
  /// dialer (arama).
  Future<Map<String, Set<String>>> telephonyPackages();

  static KanalPlatform forHost() =>
      Platform.isAndroid ? AndroidKanalPlatform() : FallbackKanalPlatform();
}

/// Android: lib ↔ MainActivity's `com.lifeos.anyware/kanal` channels.
class AndroidKanalPlatform implements KanalPlatform {
  static const _methods = MethodChannel('com.lifeos.anyware/kanal');
  static const _events = EventChannel('com.lifeos.anyware/kanal/bildirim');

  @override
  bool get hasNotifications => true;

  @override
  late final Stream<NotificationEvent> notifications = _events
      .receiveBroadcastStream()
      .map<NotificationEvent?>((event) {
        if (event is! Map) return null;
        if (event['t'] == 'removed') return NotificationRemoved('${event['key'] ?? ''}');
        final n = PhoneNotification.fromMap(event);
        return n.key.isEmpty ? null : NotificationPosted(n);
      })
      .where((e) => e != null)
      .cast<NotificationEvent>();

  Future<T?> _call<T>(String method, [Object? arguments]) async {
    try {
      return await _methods.invokeMethod<T>(method, arguments);
    } catch (e) {
      _log.warning('$method: $e');
      return null;
    }
  }

  @override
  Future<bool> notificationAccess() async => await _call<bool>('notificationAccess') ?? false;

  @override
  Future<void> openNotificationAccess() => _call<void>('openNotificationAccess');

  @override
  Future<bool> reply(String key, String text) async =>
      await _call<bool>('reply', {'key': key, 'text': text}) ?? false;

  @override
  Future<void> dismiss(String key) => _call<void>('dismiss', {'key': key});

  @override
  Future<void> ring({required String title, required String stop, required String channel}) =>
      _call<void>('ring', {'title': title, 'stop': stop, 'channel': channel});

  @override
  Future<void> stopRing() => _call<void>('stopRing');

  @override
  Future<bool?> bluetoothBonded(String address) =>
      _call<bool>('bluetoothBonded', {'address': address});

  @override
  Future<bool> bluetoothPair(String address) async {
    final status = await Permission.bluetoothConnect.request();
    if (!status.isGranted) return false;
    return await _call<bool>('bluetoothPair', {'address': address}) ?? false;
  }

  static const _telEvents = EventChannel('com.lifeos.anyware/kanal/telefon');

  /// The permission groups of each feature (permission_handler asks for the
  /// manifest's permissions of the group: SMS → READ/RECEIVE/SEND_SMS; phone →
  /// READ_PHONE_STATE, READ_CALL_LOG, CALL_PHONE, ANSWER_PHONE_CALLS).
  static List<Permission> _permissions(String feature) => switch (feature) {
        TelFeature.sms => [Permission.sms],
        TelFeature.arama => [Permission.phone],
        TelFeature.rehber => [Permission.contacts],
        _ => const [],
      };

  @override
  Set<String> get telephonyFeatures => TelFeature.all.toSet();

  @override
  Future<bool> telephonyGranted(String feature) async {
    final permissions = _permissions(feature);
    if (permissions.isEmpty) return false;
    try {
      for (final p in permissions) {
        if (!(await p.status).isGranted) return false;
      }
      return true;
    } catch (e) {
      _log.warning('permission $feature: $e');
      return false;
    }
  }

  @override
  Future<bool> requestTelephony(String feature) async {
    final permissions = _permissions(feature);
    if (permissions.isEmpty) return false;
    try {
      final result = await permissions.request();
      return result.values.every((s) => s.isGranted);
    } catch (e) {
      _log.warning('permission $feature: $e');
      return false;
    }
  }

  @override
  Future<void> openAppSettings() async {
    try {
      await ph.openAppSettings();
    } catch (_) {}
  }

  @override
  late final Stream<TelEvent> telephonyEvents = _telEvents
      .receiveBroadcastStream()
      .map<TelEvent?>((event) {
        if (event is! Map) return null;
        switch (event['t']) {
          case 'sms':
            final m = SmsMessage.fromMap(event);
            return m.id.isEmpty ? null : SmsReceived(m);
          case 'arama':
            final state = '${event['state'] ?? ''}';
            if (state.isEmpty) return null;
            return CallStateChanged(CallStateEvent(
              state: state,
              number: '${event['number'] ?? ''}',
              name: '${event['name'] ?? ''}',
            ));
        }
        return null;
      })
      .where((e) => e != null)
      .cast<TelEvent>();

  List<Map<dynamic, dynamic>> _maps(Object? list) =>
      [for (final x in (list as List<dynamic>? ?? const [])) if (x is Map) x];

  @override
  Future<List<SmsThread>> smsThreads() async =>
      [for (final t in _maps(await _call<List<dynamic>>('smsThreads'))) SmsThread.fromMap(t)];

  @override
  Future<List<CallEntry>> callLog() async => [
        for (final c in _maps(await _call<List<dynamic>>('callLog'))) ?CallEntry.fromMap(c),
      ];

  @override
  Future<List<PhoneContact>> contacts() async =>
      [for (final c in _maps(await _call<List<dynamic>>('contacts'))) PhoneContact.fromMap(c)];

  @override
  Future<String?> sendSms(String number, String text) async {
    final result = await _call<Map<dynamic, dynamic>>('sendSms', {'number': number, 'text': text});
    if (result == null) return 'gönderilemedi';
    return result['ok'] == true ? null : '${result['error'] ?? 'gönderilemedi'}';
  }

  @override
  Future<void> markSmsRead(List<String> ids) => _call<void>('markSmsRead', {'ids': ids});

  @override
  Future<bool> placeCall(String number) async => await _call<bool>('placeCall', {'number': number}) ?? false;

  @override
  Future<bool> answerCall() async => await _call<bool>('answerCall') ?? false;

  @override
  Future<bool> endCall() async => await _call<bool>('endCall') ?? false;

  @override
  Future<Map<String, Set<String>>> telephonyPackages() async {
    final result = await _call<Map<dynamic, dynamic>>('telephonyPackages') ?? const {};
    return {
      for (final e in result.entries)
        '${e.key}': {for (final p in (e.value as List<dynamic>? ?? const [])) '$p'},
    };
  }
}

/// iOS (and anything else): no notifications or Bluetooth; ringing is the
/// best the app can do while it is on screen: the alert sound and a
/// vibration every 2 s, for at most 60 s.
class FallbackKanalPlatform implements KanalPlatform {
  Timer? _ringing;
  Timer? _limit;

  @override
  bool get hasNotifications => false;

  @override
  Stream<NotificationEvent> get notifications => const Stream.empty();

  @override
  Future<bool> notificationAccess() async => false;

  @override
  Future<void> openNotificationAccess() async {}

  @override
  Future<bool> reply(String key, String text) async => false;

  @override
  Future<void> dismiss(String key) async {}

  @override
  Future<void> ring({required String title, required String stop, required String channel}) async {
    await stopRing();
    void once() {
      unawaited(SystemSound.play(SystemSoundType.alert));
      unawaited(Vibration.vibrate(duration: 600).catchError((Object _) {}));
    }

    once();
    _ringing = Timer.periodic(const Duration(seconds: 2), (_) => once());
    _limit = Timer(const Duration(seconds: 60), () => unawaited(stopRing()));
  }

  @override
  Future<void> stopRing() async {
    _ringing?.cancel();
    _limit?.cancel();
    _ringing = null;
    _limit = null;
  }

  @override
  Future<bool?> bluetoothBonded(String address) async => null;

  @override
  Future<bool> bluetoothPair(String address) async => false;

  @override
  Set<String> get telephonyFeatures => const {};

  @override
  Future<bool> telephonyGranted(String feature) async => false;

  @override
  Future<bool> requestTelephony(String feature) async => false;

  @override
  Future<void> openAppSettings() async {}

  @override
  Stream<TelEvent> get telephonyEvents => const Stream.empty();

  @override
  Future<List<SmsThread>> smsThreads() async => const [];

  @override
  Future<List<CallEntry>> callLog() async => const [];

  @override
  Future<List<PhoneContact>> contacts() async => const [];

  @override
  Future<String?> sendSms(String number, String text) async => 'desteklenmiyor';

  @override
  Future<void> markSmsRead(List<String> ids) async {}

  @override
  Future<bool> placeCall(String number) async => false;

  @override
  Future<bool> answerCall() async => false;

  @override
  Future<bool> endCall() async => false;

  @override
  Future<Map<String, Set<String>>> telephonyPackages() async => const {};
}

/// The phone's clipboard.
abstract class KanalClipboard {
  Future<void> set(String text);
  Future<String?> get();
}

class SystemKanalClipboard implements KanalClipboard {
  @override
  Future<void> set(String text) => Clipboard.setData(ClipboardData(text: text));

  @override
  Future<String?> get() async => (await Clipboard.getData(Clipboard.kTextPlain))?.text;
}

/// The battery: a reading, and a nudge when it may have changed.
abstract class BatterySource {
  Future<BatteryReading?> read();

  /// Fires when the battery may have changed (the channel reads it then and
  /// sends only real changes).
  Stream<void> get changes;
}

/// battery_plus: the charger's events, and the level once a minute (Android
/// and iOS; on iOS only while the app runs).
class PlusBatterySource implements BatterySource {
  PlusBatterySource({this.every = const Duration(minutes: 1)});

  final Duration every;
  final Battery _battery = Battery();

  @override
  Future<BatteryReading?> read() async {
    try {
      final level = await _battery.batteryLevel;
      final state = await _battery.batteryState;
      final charging = state == BatteryState.charging ||
          state == BatteryState.full ||
          state == BatteryState.connectedNotCharging;
      if (level < 0 || level > 100) return null;
      return BatteryReading(level, charging);
    } catch (e) {
      _log.warning('No battery reading: $e');
      return null;
    }
  }

  @override
  Stream<void> get changes {
    late StreamController<void> controller;
    StreamSubscription<BatteryState>? states;
    Timer? timer;
    controller = StreamController<void>(
      onListen: () {
        states = _battery.onBatteryStateChanged.listen((_) => controller.add(null), onError: (Object _) {});
        timer = Timer.periodic(every, (_) => controller.add(null));
      },
      onCancel: () async {
        timer?.cancel();
        await states?.cancel();
      },
    );
    return controller.stream;
  }
}

/// Decides which battery readings go to one computer: the first on
/// connecting, then a change of charging, a 5 % step, or reaching 100 %.
class PilFilter {
  BatteryReading? _last;

  /// Forget what was sent (a new connection).
  void reset() => _last = null;

  /// Whether [reading] is to be sent; remembers it if so.
  bool take(BatteryReading reading) {
    final last = _last;
    final send = last == null ||
        last.charging != reading.charging ||
        (last.level - reading.level).abs() >= 5 ||
        (reading.level == 100 && last.level != 100);
    if (send) _last = reading;
    return send;
  }
}
