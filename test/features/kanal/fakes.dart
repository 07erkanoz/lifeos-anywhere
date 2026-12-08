import 'dart:async';

import 'package:anyware/features/kanal/data/kanal_platform.dart';
import 'package:anyware/features/kanal/domain/kanal_models.dart';

class FakePlatform implements KanalPlatform {
  final notes = StreamController<NotificationEvent>.broadcast();
  final calls = <String>[];
  bool access = true;

  @override
  bool get hasNotifications => true;

  @override
  Stream<NotificationEvent> get notifications => notes.stream;

  @override
  Future<bool> notificationAccess() async => access;

  @override
  Future<void> openNotificationAccess() async => calls.add('open');

  @override
  Future<bool> reply(String key, String text) async {
    calls.add('reply $key $text');
    return true;
  }

  @override
  Future<void> dismiss(String key) async => calls.add('dismiss $key');

  @override
  Future<void> ring({required String title, required String stop, required String channel}) async =>
      calls.add('ring $title / $stop');

  @override
  Future<void> stopRing() async => calls.add('stopRing');

  @override
  Future<bool?> bluetoothBonded(String address) async {
    calls.add('bonded? $address');
    return false;
  }

  @override
  Future<bool> bluetoothPair(String address) async {
    calls.add('pair $address');
    return true;
  }

  // ── SMS, calls, contacts ──────────────────────────────────────────────

  /// Features whose permissions are granted.
  final Set<String> granted = {};

  /// Features whose permissions a request grants.
  final Set<String> grants = {};
  final tel = StreamController<TelEvent>.broadcast();
  List<SmsThread> threads = const [];
  List<CallEntry> log = const [];
  List<PhoneContact> people = const [];
  String? smsError;
  Map<String, Set<String>> packages = const {
    'sms': {'com.google.android.apps.messaging'},
    'arama': {'com.google.android.dialer'},
  };

  @override
  Set<String> get telephonyFeatures => TelFeature.all.toSet();

  @override
  Future<bool> telephonyGranted(String feature) async => granted.contains(feature);

  @override
  Future<bool> requestTelephony(String feature) async {
    calls.add('request $feature');
    if (grants.contains(feature)) granted.add(feature);
    return granted.contains(feature);
  }

  @override
  Future<void> openAppSettings() async => calls.add('appSettings');

  @override
  Stream<TelEvent> get telephonyEvents => tel.stream;

  @override
  Future<List<SmsThread>> smsThreads() async => threads;

  @override
  Future<List<CallEntry>> callLog() async => log;

  @override
  Future<List<PhoneContact>> contacts() async => people;

  @override
  Future<String?> sendSms(String number, String text) async {
    calls.add('sms $number $text');
    return smsError;
  }

  @override
  Future<void> markSmsRead(List<String> ids) async => calls.add('read ${ids.join(',')}');

  @override
  Future<bool> placeCall(String number) async {
    calls.add('call $number');
    return true;
  }

  @override
  Future<bool> answerCall() async {
    calls.add('answer');
    return true;
  }

  @override
  Future<bool> endCall() async {
    calls.add('end');
    return true;
  }

  @override
  Future<Map<String, Set<String>>> telephonyPackages() async => packages;
}

class FakeClipboard implements KanalClipboard {
  String? value;

  @override
  Future<String?> get() async => value;

  @override
  Future<void> set(String text) async => value = text;
}

class FakeBattery implements BatterySource {
  BatteryReading reading = const BatteryReading(80, false);
  final nudges = StreamController<void>.broadcast();
  int listeners = 0;

  @override
  Future<BatteryReading?> read() async => reading;

  @override
  Stream<void> get changes {
    late StreamController<void> c;
    StreamSubscription<void>? s;
    c = StreamController<void>(
      onListen: () {
        listeners++;
        s = nudges.stream.listen(c.add);
      },
      onCancel: () {
        listeners--;
        return s?.cancel();
      },
    );
    return c.stream;
  }

  void set(int level, bool charging) {
    reading = BatteryReading(level, charging);
    nudges.add(null);
  }
}
