import 'dart:async';
import 'dart:io';

import 'package:battery_plus/battery_plus.dart';
import 'package:flutter/services.dart';
import 'package:permission_handler/permission_handler.dart';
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
