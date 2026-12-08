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

void main() {
  final identity = TlsIdentity.generate(commonName: 'lifeos-test');
  late FakeComputer computer;
  late TrustStore trust;
  late FakePlatform platform;
  late FakeClipboard clipboard;
  late FakeBattery battery;
  late KanalHub hub;
  late String token;

  Device lifeos({String id = 'pc', List<String> caps = const ['pairing-token', 'tls', 'kanal']}) => Device(
        id: id,
        name: 'Masaüstü',
        ip: InternetAddress.loopbackIPv4.address,
        port: computer.port,
        platform: 'linux',
        version: '1.1',
        lastSeen: DateTime.now(),
        capabilities: caps,
      );

  setUp(() async {
    computer = FakeComputer(identity);
    await computer.start();
    SharedPreferences.setMockInitialValues({'kanal_esitlenen_v1': ['pc']});
    final prefs = await SharedPreferences.getInstance();
    trust = TrustStore(prefs);
    token = trust.newToken();
    await trust.trust(id: 'pc', name: 'Masaüstü', platform: 'linux', token: token, fingerprint: identity.fingerprint);
    platform = FakePlatform();
    clipboard = FakeClipboard();
    battery = FakeBattery();
    hub = KanalHub(
      trust: trust,
      platform: platform,
      clipboard: clipboard,
      battery: battery,
      store: KanalStore(prefs),
      text: (key) => key == 'kanalRingTitle' ? 'Arıyor' : (key == 'kanalRingStop' ? 'Durdur' : key),
      appVersion: '2.1.0',
      platformName: 'android',
      firstDelay: const Duration(milliseconds: 50),
    )..begin('telefon-1');
  });

  tearDown(() async {
    hub.dispose();
    await computer.stop();
  });

  Future<void> open() async {
    hub.onDevices([lifeos()]);
    await until(() => hub.computer('pc')?.hello != null);
  }

  /// Waits until a marker sent after everything else arrives: what came
  /// before it is all there is.
  Future<void> settle() async {
    final marker = 'm${DateTime.now().microsecondsSinceEpoch}';
    // the hub's own sends are async (battery read): let them go first
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(hub.send('pc', {'t': 'test', 'id': marker}), isTrue);
    await until(() => computer.received.any((m) => m['id'] == marker));
  }

  test('a channel only to a paired, pinned computer that lists "kanal"', () async {
    await trust.trust(id: 'eski', name: 'Eski', platform: 'linux', token: trust.newToken()); // no pin
    hub.onDevices([
      lifeos(id: 'pc', caps: const ['pairing-token', 'tls']), // no "kanal"
      lifeos(id: 'eski'), // not pinned
      lifeos(id: 'yabanci'), // not paired
    ]);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(computer.attempts, 0);
    expect(hub.computers, isEmpty);

    await open();
    expect(hub.computers.single.state, KanalState.bagli);
    expect(hub.computers.single.name, 'Masaüstü');
    final hello = computer.of('merhaba').single;
    expect(hello['features'], containsAll(['pil', 'bildirim', 'pano', 'cal', 'girdi', 'medya']));
    expect(computer.headers.single.value('X-AnyWhere-Token'), token);

    // unpaired: the channel goes
    await trust.remove('pc');
    expect(hub.computers, isEmpty);
  });

  test('battery: on connect, then only on a real change', () async {
    battery.reading = const BatteryReading(80, false);
    await open();
    await settle();
    expect(computer.of('pil').map((m) => [m['level'], m['charging']]), [
      [80, false],
    ]);

    battery.set(80, false); // same
    battery.set(78, false); // 2 %
    battery.set(76, false); // 4 %
    await settle();
    expect(computer.of('pil'), hasLength(1));

    battery.set(75, false); // 5 %
    await settle();
    battery.set(75, true); // plugged in
    await settle();
    battery.set(76, true);
    await settle();
    battery.set(100, true); // full
    await settle();
    expect(computer.of('pil').map((m) => [m['level'], m['charging']]), [
      [80, false],
      [75, false],
      [75, true],
      [100, true],
    ]);

    // off: nothing more, and the battery is not even watched
    await hub.setShareBattery(false);
    expect(battery.listeners, 0);
    battery.set(50, false);
    await settle();
    expect(computer.of('pil'), hasLength(4));
  });

  test('what the computer asks goes to the phone', () async {
    await open();
    computer.send({'t': 'cal'});
    await until(() => platform.calls.contains('ring Arıyor / Durdur'));
    computer.send({'t': 'cal-dur'});
    await until(() => platform.calls.contains('stopRing'));
    computer.send({'t': 'yanitla', 'key': '0|com.whatsapp|1', 'text': 'Geliyorum'});
    await until(() => platform.calls.contains('reply 0|com.whatsapp|1 Geliyorum'));
    computer.send({'t': 'kapat', 'key': '0|com.whatsapp|1'});
    await until(() => platform.calls.contains('dismiss 0|com.whatsapp|1'));
    computer.send({'t': 'pano', 'text': 'bilgisayardan'});
    await until(() => clipboard.value == 'bilgisayardan');
    computer.send({'t': 'medya-durum', 'title': 'Şarkı', 'artist': 'Sanatçı', 'playing': true, 'player': 'vlc'});
    await until(() => hub.computer('pc')!.media.title == 'Şarkı');
    expect(hub.computer('pc')!.media.playing, isTrue);

    final errors = <KanalError>[];
    final sub = hub.errors.listen(errors.add);
    computer.send({'t': 'hata', 'about': 'girdi', 'message': 'İzin verilmedi.'});
    await until(() => errors.isNotEmpty);
    expect(errors.single.message, 'İzin verilmedi.');
    expect(errors.single.about, 'girdi');
    await sub.cancel();

    // the computer's Bluetooth adapter: asked once whether it is bonded
    await until(() => platform.calls.contains('bonded? AA:BB:CC:DD:EE:FF'));
    expect(hub.computer('pc')!.bluetoothBonded, isFalse);
  });

  test('clipboard to the computer', () async {
    await open();
    expect(await hub.sendClipboard('pc'), isNull); // nothing to send
    clipboard.value = 'telefondan';
    expect(await hub.sendClipboard('pc'), isTrue);
    await until(() => computer.of('pano').isNotEmpty);
    expect(computer.of('pano').single['text'], 'telefondan');
  });

  test('notifications: sent while open, once per change, not for muted apps; removal follows', () async {
    PhoneNotification note(String key, String app, String text) => PhoneNotification(
          key: key,
          app: app,
          appName: app == 'com.whatsapp' ? 'WhatsApp' : 'Takvim',
          title: 'Ayşe',
          text: text,
          time: 1764000000000,
          canReply: true,
        );

    // before any channel: nobody listens, nothing is kept
    platform.notes.add(NotificationPosted(note('a', 'com.whatsapp', 'önce')));
    await open();
    await Future<void>.delayed(const Duration(milliseconds: 50));

    platform.notes.add(NotificationPosted(note('a', 'com.whatsapp', 'Merhaba')));
    platform.notes.add(NotificationPosted(note('a', 'com.whatsapp', 'Merhaba'))); // same again
    platform.notes.add(NotificationPosted(note('b', 'com.google.calendar', 'Toplantı')));
    await settle();
    final sent = computer.of('bildirim');
    expect(sent.map((m) => [m['key'], m['text']]), [
      ['a', 'Merhaba'],
      ['b', 'Toplantı'],
    ]);
    expect(sent.first, containsPair('appName', 'WhatsApp'));
    expect(sent.first, containsPair('canReply', true));
    expect(hub.settings.knownApps, {'com.whatsapp': 'WhatsApp', 'com.google.calendar': 'Takvim'});

    await hub.setAppMuted('com.google.calendar', true);
    platform.notes.add(NotificationPosted(note('c', 'com.google.calendar', 'Başka')));
    platform.notes.add(const NotificationRemoved('a'));
    platform.notes.add(const NotificationRemoved('c')); // never sent: nothing to take back
    await settle();
    expect(computer.of('bildirim'), hasLength(2));
    expect(computer.of('bildirim-kalkti').map((m) => m['key']), ['a']);

    await hub.setSendNotifications(false);
    platform.notes.add(NotificationPosted(note('d', 'com.whatsapp', 'Kapalıyken')));
    await settle();
    expect(computer.of('bildirim'), hasLength(2));
  });

  test('a computer not synced with gets the clipboard only, until the user turns syncing on', () async {
    await hub.setSynced('pc', false);
    battery.reading = const BatteryReading(80, false);
    await open();
    await settle();
    expect(computer.of('merhaba').single['features'], ['pano']);
    expect(computer.of('pil'), isEmpty);
    expect(hub.computer('pc')!.synced, isFalse);
    expect(hub.computer('pc')!.canUse, isFalse);
    expect(battery.listeners, 0); // nothing open that wants it

    // notifications are not sent; what it asks beyond the clipboard is not done
    platform.notes.add(NotificationPosted(const PhoneNotification(
        key: 'a', app: 'com.whatsapp', appName: 'WhatsApp', title: 'Ayşe', text: 'gizli', time: 1)));
    computer.send({'t': 'cal'});
    computer.send({'t': 'kapat', 'key': 'x'});
    computer.send({'t': 'iste', 'what': 'sms'});
    computer.send({'t': 'pano', 'text': 'ortak'});
    await until(() => clipboard.value == 'ortak');
    await settle();
    expect(computer.of('bildirim'), isEmpty);
    expect(platform.calls.where((c) => c.startsWith('ring') || c.startsWith('dismiss')), isEmpty);
    clipboard.value = 'telefondan';
    expect(await hub.sendClipboard('pc'), isTrue);
    await until(() => computer.of('pano').isNotEmpty);

    // synced: the whole merhaba again, and the battery at once
    await hub.setSynced('pc', true);
    await until(() => computer.of('pil').isNotEmpty);
    expect(computer.of('merhaba').last['features'], containsAll(['pil', 'pano', 'cal', 'girdi', 'medya']));
    expect(hub.computer('pc')!.canUse, isTrue);
    expect(battery.listeners, 1);
    computer.send({'t': 'cal'});
    await until(() => platform.calls.contains('ring Arıyor / Durdur'));

    // and off again: kept for the next start
    await hub.setSynced('pc', false);
    await until(() => computer.of('merhaba').length == 3);
    expect(computer.of('merhaba').last['features'], ['pano']);
    expect(battery.listeners, 0);
    expect(KanalStore(await SharedPreferences.getInstance()).loadSynced(), isEmpty);
  });

  test('girdi and medya go as they are', () async {
    await open();
    expect(hub.send('pc', KanalMessage.medya(MedyaAction.durum)), isTrue);
    expect(hub.send('pc', KanalMessage.tus('Enter')), isTrue);
    await until(() => computer.of('girdi').isNotEmpty);
    expect(computer.of('medya').single['action'], 'durum');
    expect(computer.of('girdi').single, {'t': 'girdi', 'kind': 'tus', 'key': 'Enter'});
    expect(hub.send('baska', KanalMessage.tus('Enter')), isFalse);
  });

  test('a computer that leaves is not tried; seen again, it is at once', () async {
    await open();
    await computer.socket!.close();
    hub.onDevices(const []); // gone from the network
    await until(() => hub.computer('pc')!.state == KanalState.kapali);
    final tries = computer.attempts;
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(computer.attempts, tries);

    hub.onDevices([lifeos()]);
    await until(() => hub.computer('pc')!.state == KanalState.bagli);
    expect(computer.attempts, tries + 1);
  });
}
