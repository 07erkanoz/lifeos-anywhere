// Protocol 1.3 (SMS, the call log, contacts and the call) between AnyWhere's
// real hub, over a fake Android phone, and LifeOS's own server
// (lifeos_store/yakin.py + telefon_kanal.py): what the phone sends must show
// in LifeOS Phone's own files (telefon.py, telefon_obex.py) as the phone
// "AW-…", and what LifeOS asks must reach the phone. Needs a LifeOS checkout:
//
//   LIFEOS_ARCH=../LifeOSLinux flutter test test/interop/kanal_telefon_interop_test.dart
//
// Skipped without it.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:anyware/core/tls/peer_tls.dart';
import 'package:anyware/core/tls/tls_identity.dart';
import 'package:anyware/features/discovery/domain/device.dart';
import 'package:anyware/features/kanal/data/kanal_hub.dart';
import 'package:anyware/features/kanal/domain/kanal_models.dart';
import 'package:anyware/features/pairing/data/pairing_client.dart';
import 'package:anyware/features/pairing/data/trust_store.dart';

import '../features/kanal/fakes.dart';
import 'kanal_interop_test.dart' show lifeosArch, peer, until;

void main() {
  test(
    'SMS, calls and contacts from AnyWhere are LifeOS Phone\'s, and LifeOS\'s commands reach the phone',
    () async {
      final temp = await Directory.systemTemp.createTemp('anywhere_kanal_tel_');
      addTearDown(() => temp.delete(recursive: true));
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final store = TrustStore(prefs);
      PeerTls.instance.trustStore = store;
      expect(await TlsIdentity.load(Directory('${temp.path}/tls')), isNotNull);
      final root = '${temp.path}/lifeos';

      final server = await Process.start('python3', ['${Directory.current.path}/test/interop/lifeos_peer.py', 'server', root],
          environment: {'LIFEOS_ARCH': lifeosArch!, 'LIFEOS_YAKIN_ANILAR': '0'});
      addTearDown(server.kill);
      // read on to the end: the server prints more (the pairing's code), and a closed pipe would stop it
      final lines = server.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .where((l) => l.startsWith('{'))
          .asBroadcastStream();
      final info = jsonDecode(await lines.first) as Map<String, dynamic>;
      lines.listen((_) {});
      final port = info['port'] as int;
      final computerId = info['id'] as String;
      expect(
        await PairingClient(store).requestPairing(
          ip: '127.0.0.1',
          port: port,
          localId: 'telefon-1',
          localName: 'Telefon',
          localPlatform: 'android',
        ),
        PairingResult.paired,
      );

      final when = DateTime(2026, 12, 8, 14, 5).millisecondsSinceEpoch;
      final platform = FakePlatform()
        ..threads = [
          SmsThread(number: '+905551112233', name: 'Ayşe', messages: [
            SmsMessage(id: '41', text: 'Merhaba', time: when, read: false),
            SmsMessage(id: '42', mine: true, text: 'Selam', time: when + 60000),
          ]),
        ]
        ..log = [CallEntry.fromMap({'name': 'Ayşe', 'number': '+905551112233', 'type': 3, 'when': when})!]
        ..people = const [PhoneContact(name: 'Ayşe Yılmaz', numbers: ['+905551112233'])];
      platform.granted.addAll(TelFeature.all);
      final clipboard = FakeClipboard();
      final hub = KanalHub(
        trust: store,
        platform: platform,
        clipboard: clipboard,
        battery: FakeBattery(),
        store: KanalStore(prefs),
        text: (k) => k,
        appVersion: '2.3.0',
        platformName: 'android',
        firstDelay: const Duration(milliseconds: 50),
      )..begin('telefon-1');
      addTearDown(hub.dispose);
      await hub.setSynced(computerId, true);
      for (final feature in TelFeature.all) {
        expect(await hub.setTelephony(feature, true), isTrue);
      }
      hub.onDevices([
        Device(
          id: computerId,
          name: 'LifeOS',
          ip: '127.0.0.1',
          port: port,
          platform: 'linux',
          version: '1.1',
          lastSeen: DateTime.now(),
          capabilities: const ['pairing-token', 'tls', 'kanal'],
        ),
      ]);
      await until(() => hub.computer(computerId)?.hello != null);
      expect(hub.computer(computerId)!.hello!.version, kKanalProtocol);

      // LifeOS asks for the lists at merhaba; they land in LifeOS Phone's files
      Map<String, dynamic> phone = {};
      bool listed() =>
          (phone['messages']?['threads'] as List? ?? []).isNotEmpty &&
          (phone['history']?['calls'] as List? ?? []).isNotEmpty &&
          (phone['contacts']?['contacts'] as List? ?? []).isNotEmpty;
      final end = DateTime.now().add(const Duration(seconds: 20));
      while (DateTime.now().isBefore(end) && !listed()) {
        phone = await peer(['telefon', root, 'telefon-1']);
        if (!listed()) await Future<void>.delayed(const Duration(milliseconds: 200));
      }
      expect(listed(), isTrue, reason: '$phone');
      expect(phone['phone'], 'AW-TELEFON-1');
      final thread = (phone['messages']['threads'] as List).single as Map;
      expect(thread['key'], '5551112233');
      expect(thread['unread'], 1);
      expect((thread['messages'] as List).map((m) => m['when']), ['2026-12-08T14:05:00', '2026-12-08T14:06:00']);
      expect((phone['history']['calls'] as List).single['kind'], 'cevapsiz');
      expect((phone['contacts']['contacts'] as List).single['name'], 'Ayşe Yılmaz');
      final listedPhone = (phone['state']['phones'] as List).single as Map;
      expect([listedPhone['id'], listedPhone['ready'], listedPhone['messages']], ['AW-TELEFON-1', true, true]);

      // a ringing call is LifeOS Phone's call; answered from the computer
      platform.tel.add(const CallStateChanged(CallStateEvent(state: AramaState.calan, number: '+905551112233', name: 'Ayşe')));
      List calls = [];
      final ring = DateTime.now().add(const Duration(seconds: 10));
      while (DateTime.now().isBefore(ring) && calls.isEmpty) {
        calls = (await peer(['telefon', root, 'telefon-1']))['state']['calls'] as List;
      }
      expect(calls.single['state'], 'incoming');
      expect(calls.single['number'], '+905551112233');
      await peer(['komut', root, '$port', 'telefon-1', 'arama-cevapla']);
      await until(() => platform.calls.contains('answer'));
      await peer(['komut', root, '$port', 'telefon-1', 'arama-yap', 'number=02125550000']);
      await until(() => platform.calls.contains('call 02125550000'));

      // an SMS written on the computer goes out from the phone
      await peer(['komut', root, '$port', 'telefon-1', 'sms-gonder', 'ref=r1', 'number=+905551112233', 'text=Geliyorum']);
      await until(() => platform.calls.contains('sms +905551112233 Geliyorum'));

      // syncing with this computer turned off on the phone: LifeOS Phone no longer has it, the computer's commands
      // beyond the clipboard are refused, the clipboard still goes
      await hub.setSynced(computerId, false);
      List phones = [1];
      final off = DateTime.now().add(const Duration(seconds: 10));
      while (DateTime.now().isBefore(off) && phones.isNotEmpty) {
        phones = (await peer(['telefon', root, 'telefon-1']))['state']['phones'] as List;
      }
      expect(phones, isEmpty);
      final refused = await peer(['komut', root, '$port', 'telefon-1', 'cal']);
      expect('${refused['error']}', contains('eşitlenmiyor'));
      await peer(['komut', root, '$port', 'telefon-1', 'pano', 'ortak metin']);
      await until(() => clipboard.value == 'ortak metin');
      expect(platform.calls.where((c) => c.startsWith('ring')), isEmpty);
      await server.stdin.close();
    },
    skip: lifeosArch == null ? 'LIFEOS_ARCH is not set' : false,
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
