import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:anyware/core/tls/tls_identity.dart';
import 'package:anyware/features/discovery/domain/device.dart';
import 'package:anyware/features/kanal/data/kanal_hub.dart';
import 'package:anyware/features/kanal/domain/kanal_models.dart';
import 'package:anyware/features/pairing/data/trust_store.dart';

import 'fake_computer.dart';
import 'fakes.dart';

/// SMS, the call log, contacts and the call state over the channel
/// (protocol 1.3), with a fake phone.
void main() {
  final identity = TlsIdentity.generate(commonName: 'lifeos-test');
  late FakeComputer computer;
  late FakePlatform platform;
  late KanalHub hub;
  late SharedPreferences prefs;

  final when = DateTime(2026, 12, 8, 14, 5).millisecondsSinceEpoch;

  setUp(() async {
    computer = FakeComputer(identity);
    await computer.start();
    SharedPreferences.setMockInitialValues({'kanal_esitlenen_v1': ['pc']});
    prefs = await SharedPreferences.getInstance();
    final trust = TrustStore(prefs);
    await trust.trust(
      id: 'pc',
      name: 'Masaüstü',
      platform: 'linux',
      token: trust.newToken(),
      fingerprint: identity.fingerprint,
    );
    platform = FakePlatform()
      ..threads = [
        SmsThread(number: '+905551112233', name: 'Ayşe', messages: [
          SmsMessage(id: '41', text: 'Merhaba', time: when, read: true),
          SmsMessage(id: '42', mine: true, text: 'Selam', time: when + 60000),
        ]),
      ]
      ..log = [
        CallEntry.fromMap({'name': 'Ayşe', 'number': '+905551112233', 'type': 3, 'when': when})!,
        CallEntry.fromMap({'name': '', 'number': '02125550000', 'type': 2, 'when': when})!,
      ]
      ..people = const [
        PhoneContact(name: 'Ayşe', numbers: ['+905551112233', '02125550000']),
      ];
    hub = KanalHub(
      trust: trust,
      platform: platform,
      clipboard: FakeClipboard(),
      battery: FakeBattery(),
      store: KanalStore(prefs),
      text: (k) => k,
      appVersion: '2.3.0',
      platformName: 'android',
      firstDelay: const Duration(milliseconds: 50),
    )..begin('telefon-1');
  });

  tearDown(() async {
    hub.dispose();
    await computer.stop();
  });

  Future<void> open() async {
    hub.onDevices([
      Device(
        id: 'pc',
        name: 'Masaüstü',
        ip: InternetAddress.loopbackIPv4.address,
        port: computer.port,
        platform: 'linux',
        version: '1.1',
        lastSeen: DateTime.now(),
        capabilities: const ['pairing-token', 'tls', 'kanal'],
      ),
    ]);
    await until(() => hub.computer('pc')?.hello != null);
  }

  Future<void> settle() async {
    final marker = 'm${DateTime.now().microsecondsSinceEpoch}';
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(hub.send('pc', {'t': 'test', 'id': marker}), isTrue);
    await until(() => computer.received.any((m) => m['id'] == marker));
  }

  test('off by default: not in merhaba, and asked lists are not sent', () async {
    await open();
    expect(computer.of('merhaba').single['features'], isNot(contains('sms')));
    computer
      ..send({'t': 'iste', 'what': 'sms'})
      ..send({'t': 'arama-yap', 'number': '112'})
      ..send({'t': 'sms-gonder', 'ref': 'r1', 'number': '+905551112233', 'text': 'x'});
    await until(() => computer.of('sms-sonuc').isNotEmpty);
    await settle();
    expect(computer.of('sms-liste'), isEmpty);
    expect(platform.calls.where((c) => c.startsWith('call') || c.startsWith('sms ')), isEmpty);
    expect(computer.of('sms-sonuc').single, containsPair('ok', false));
  });

  test('turned on: asks for the permission; refused, it stays off', () async {
    await open();
    expect(await hub.setTelephony(TelFeature.sms, true), isFalse);
    expect(platform.calls, contains('request sms'));
    expect(hub.telephonyActive(TelFeature.sms), isFalse);
    expect(hub.settings.telephony, isEmpty);

    platform.grants.add(TelFeature.sms);
    expect(await hub.setTelephony(TelFeature.sms, true), isTrue);
    expect(hub.telephonyActive(TelFeature.sms), isTrue);
    expect(prefs.getStringList('kanal_telefon_v1'), ['sms']);
    // the computer learns it at once: merhaba again, and the list it would have asked for
    await until(() => computer.of('merhaba').length == 2);
    expect(computer.of('merhaba').last['features'], contains('sms'));
    await until(() => computer.of('sms-liste').isNotEmpty);
  });

  test('sms: the list, sending, read, a new one', () async {
    platform.granted.addAll(TelFeature.all);
    await hub.setTelephony(TelFeature.sms, true);
    await open();
    expect(computer.of('merhaba').single['features'], contains('sms'));

    computer.send({'t': 'iste', 'what': 'sms'});
    await until(() => computer.of('sms-liste').isNotEmpty);
    final thread = (computer.of('sms-liste').single['threads'] as List).single as Map;
    expect(thread['number'], '+905551112233');
    expect(thread['name'], 'Ayşe');
    expect(thread['key'], '');
    expect(thread['messages'], [
      {'id': '41', 'mine': false, 'text': 'Merhaba', 'when': '2026-12-08T14:05:00', 'read': true},
      {'id': '42', 'mine': true, 'text': 'Selam', 'when': '2026-12-08T14:06:00', 'read': true},
    ]);

    computer.send({'t': 'sms-gonder', 'ref': 'r1', 'number': '+905551112233', 'text': 'Geliyorum'});
    await until(() => computer.of('sms-sonuc').isNotEmpty);
    expect(platform.calls, contains('sms +905551112233 Geliyorum'));
    expect(computer.of('sms-sonuc').single, {'t': 'sms-sonuc', 'ref': 'r1', 'ok': true, 'error': ''});

    platform.smsError = 'şebeke yok';
    computer.send({'t': 'sms-gonder', 'ref': 'r2', 'number': '+905551112233', 'text': 'Tekrar'});
    await until(() => computer.of('sms-sonuc').length == 2);
    expect(computer.of('sms-sonuc').last, {'t': 'sms-sonuc', 'ref': 'r2', 'ok': false, 'error': 'şebeke yok'});

    computer.send({'t': 'sms-okundu', 'ids': ['41', '43']});
    await until(() => platform.calls.contains('read 41,43'));

    platform.tel.add(SmsReceived(SmsMessage(
      id: '44',
      number: '+905551112233',
      name: 'Ayşe',
      text: 'Neredesin?',
      time: when,
    )));
    await until(() => computer.of('sms-yeni').isNotEmpty);
    expect(computer.of('sms-yeni').single['message'], {
      'id': '44',
      'number': '+905551112233',
      'name': 'Ayşe',
      'text': 'Neredesin?',
      'when': '2026-12-08T14:05:00',
    });
    // a call state with arama off is not sent
    platform.tel.add(const CallStateChanged(CallStateEvent(state: AramaState.calan, number: '112')));
    await settle();
    expect(computer.of('arama'), isEmpty);
  });

  test('calls: the log, the state, and what the computer asks', () async {
    platform.granted.addAll(TelFeature.all);
    await hub.setTelephony(TelFeature.arama, true);
    await open();
    computer.send({'t': 'iste', 'what': 'arama-gecmisi'});
    await until(() => computer.of('arama-gecmisi').isNotEmpty);
    expect(computer.of('arama-gecmisi').single['calls'], [
      {'name': 'Ayşe', 'number': '+905551112233', 'kind': 'cevapsiz', 'when': '2026-12-08T14:05:00'},
      {'name': '', 'number': '02125550000', 'kind': 'giden', 'when': '2026-12-08T14:05:00'},
    ]);

    platform.tel.add(const CallStateChanged(CallStateEvent(state: AramaState.calan, number: '+905551112233', name: 'Ayşe')));
    await until(() => computer.of('arama').isNotEmpty);
    expect(computer.of('arama').single,
        {'t': 'arama', 'state': 'calan', 'number': '+905551112233', 'name': 'Ayşe'});

    computer
      ..send({'t': 'arama-cevapla'})
      ..send({'t': 'arama-reddet'})
      ..send({'t': 'arama-kapat'})
      ..send({'t': 'arama-yap', 'number': '02125550000'});
    await until(() => platform.calls.contains('call 02125550000'));
    expect(platform.calls.where((c) => c == 'answer' || c == 'end'), ['answer', 'end', 'end']);

    // the sms list is not given while sms is off
    computer.send({'t': 'iste', 'what': 'sms'});
    await settle();
    expect(computer.of('sms-liste'), isEmpty);
  });

  test('contacts on request', () async {
    platform.granted.add(TelFeature.rehber);
    await hub.setTelephony(TelFeature.rehber, true);
    await open();
    computer.send({'t': 'iste', 'what': 'rehber'});
    await until(() => computer.of('rehber').isNotEmpty);
    expect(computer.of('rehber').single['contacts'], [
      {'name': 'Ayşe', 'numbers': ['+905551112233', '02125550000']},
    ]);
  });

  test('the SMS app and the dialer are not forwarded as notifications while sms and arama are on', () async {
    platform.granted.addAll(TelFeature.all);
    await open();
    PhoneNotification note(String key, String app) =>
        PhoneNotification(key: key, app: app, appName: app, title: 'Ayşe', text: 'Merhaba');
    await settle();
    platform.notes.add(NotificationPosted(note('a', 'com.google.android.apps.messaging')));
    await until(() => computer.of('bildirim').length == 1); // sms off: forwarded as before

    await hub.setTelephony(TelFeature.sms, true);
    await hub.setTelephony(TelFeature.arama, true);
    platform.notes
      ..add(NotificationPosted(note('b', 'com.google.android.apps.messaging')))
      ..add(NotificationPosted(note('c', 'com.google.android.dialer')))
      ..add(NotificationPosted(note('d', 'com.whatsapp')));
    await settle();
    expect(computer.of('bildirim').map((m) => m['key']), ['a', 'd']);
  });

  test('a permission taken back in the system settings turns the feature off in merhaba', () async {
    platform.granted.addAll(TelFeature.all);
    await hub.setTelephony(TelFeature.sms, true);
    await open();
    platform.granted.remove(TelFeature.sms);
    await hub.refreshTelephony();
    expect(hub.telephonyActive(TelFeature.sms), isFalse);
    await until(() => computer.of('merhaba').length == 2);
    expect(computer.of('merhaba').last['features'], isNot(contains('sms')));
  });
}
