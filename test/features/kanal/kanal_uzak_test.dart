import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:anyware/core/tls/tls_identity.dart';
import 'package:anyware/features/discovery/domain/device.dart';
import 'package:anyware/features/kanal/data/kanal_connection.dart';
import 'package:anyware/features/kanal/data/kanal_hub.dart';
import 'package:anyware/features/kanal/data/kanal_uzak.dart';
import 'package:anyware/features/kanal/domain/kanal_models.dart';
import 'package:anyware/features/pairing/data/trust_store.dart';

import 'fake_computer.dart';
import 'fake_relay.dart';
import 'fakes.dart';

/// The channel over the internet: the same TLS WebSocket through a byte
/// stream (here straight to the fake computer, as the server only passes
/// bytes on), and the network first.
void main() {
  final identity = TlsIdentity.generate(commonName: 'lifeos-test');
  late FakeComputer computer;
  late FakeRelay relay;

  setUp(() async {
    computer = FakeComputer(identity);
    await computer.start();
    relay = FakeRelay(computer.port);
  });

  tearDown(() async {
    await computer.stop();
  });

  Map<String, String> headers(String token) => {
        kKanalDeviceHeader: 'telefon-1',
        kPairTokenHeader: token,
        kProtocolHeader: kKanalProtocol,
      };

  group('the loopback bridge', () {
    test('runs the pinned TLS WebSocket through the stream', () async {
      final socket = await remoteConnector(relay, 'pc', inner: pinnedConnect)(
        Uri.parse('wss://ignored:1/api/kanal'),
        headers('jeton'),
        identity.fingerprint,
      );
      socket.add('{"t":"merhaba","app":"LifeOS AnyWhere"}');
      await until(() => computer.received.isNotEmpty);
      expect(computer.received.single['t'], 'merhaba');
      // the same headers as on the network, to the computer's own /api/kanal
      expect(computer.headers.single.value(kPairTokenHeader), 'jeton');
      expect(computer.headers.single.value(kKanalDeviceHeader), 'telefon-1');
      final got = await socket.first;
      expect(got, contains('Masaüstü'));
      await socket.close();
      await until(() => relay.closes == 1); // the stream ends with the channel
      expect(relay.openStreams, 0);
    });

    test('another certificate gets nothing, also over the internet', () async {
      final other = TlsIdentity.generate(commonName: 'baska').fingerprint;
      await expectLater(
        remoteConnector(relay, 'pc', inner: pinnedConnect)(
          Uri.parse('wss://ignored:1/api/kanal'),
          headers('jeton'),
          other,
        ),
        throwsA(isA<HandshakeException>()),
      );
      expect(computer.received, isEmpty);
      await until(() => relay.closes == 1);
    });

    test("the server's own error is told, not taken for TLS", () async {
      relay.serverError = 'karşı taraf gelmedi';
      await expectLater(
        remoteConnector(relay, 'pc', inner: pinnedConnect)(
          Uri.parse('wss://ignored:1/api/kanal'),
          headers('jeton'),
          identity.fingerprint,
        ),
        throwsA(isA<KanalRelayError>().having((e) => e.message, 'message', 'karşı taraf gelmedi')),
      );
      expect(computer.attempts, 0);
    });
  });

  group('network first', () {
    late TrustStore trust;
    late KanalHub hub;

    Device lifeos() => Device(
          id: 'pc',
          name: 'Masaüstü',
          ip: InternetAddress.loopbackIPv4.address,
          port: computer.port,
          platform: 'linux',
          version: '1.1',
          lastSeen: DateTime.now(),
          capabilities: const ['pairing-token', 'tls', 'kanal'],
        );

    Future<void> make({List<String> known = const ['pc'], List<String> synced = const ['pc']}) async {
      SharedPreferences.setMockInitialValues({'kanal_bilinen_v1': known, 'kanal_esitlenen_v1': synced});
      final prefs = await SharedPreferences.getInstance();
      trust = TrustStore(prefs);
      await trust.trust(
        id: 'pc',
        name: 'Masaüstü',
        platform: 'linux',
        token: trust.newToken(),
        fingerprint: identity.fingerprint,
      );
      hub = KanalHub(
        trust: trust,
        platform: FakePlatform(),
        clipboard: FakeClipboard(),
        battery: FakeBattery(),
        store: KanalStore(prefs),
        text: (k) => k,
        appVersion: '2.3.0',
        platformName: 'android',
        firstDelay: const Duration(milliseconds: 50),
        remoteAfter: const Duration(milliseconds: 300),
        remoteFirstDelay: const Duration(milliseconds: 100),
        remoteInner: pinnedConnect,
      );
      addTearDown(hub.dispose);
    }

    test('not seen on the network for a while: over the internet; seen again: back on the network', () async {
      await make();
      computer.helloExtra = {'uzak': true, 'uzakDenetim': false};
      hub
        ..useRelay(relay)
        ..begin('telefon-1');
      // the network first: nothing over the internet before [remoteAfter]
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(relay.opens, 0);
      expect(hub.computers, isEmpty);

      await until(() => hub.computer('pc')?.hello != null);
      final pc = hub.computer('pc')!;
      expect(pc.remote, isTrue);
      expect(pc.hello!.remote, isTrue);
      expect(pc.canUse, isFalse); // the computer does not allow it over the internet
      expect(relay.opens, 1);
      expect(computer.of('merhaba').single['features'], contains('pil'));

      // discovery sees it: the internet channel closes, the network one opens
      computer.helloExtra = const {};
      hub.onDevices([lifeos()]);
      await until(() => relay.closes == 1);
      await until(() => hub.computer('pc')?.hello != null && !hub.computer('pc')!.remote);
      expect(hub.computer('pc')!.canUse, isTrue);
      expect(relay.opens, 1);
      expect(computer.attempts, 2);
    });

    test('a computer that leaves the network goes over the internet after the wait', () async {
      await make(known: const []);
      hub
        ..useRelay(relay)
        ..begin('telefon-1')
        ..onDevices([lifeos()]);
      await until(() => hub.computer('pc')?.hello != null);
      expect(hub.computer('pc')!.remote, isFalse);

      // gone from the network, and the channel with it
      hub.onDevices(const []);
      await computer.socket?.close();
      await until(() => !(hub.computer('pc')?.connected ?? true));
      expect(relay.opens, 0);
      await until(() => hub.computer('pc')?.connected ?? false);
      expect(hub.computer('pc')!.remote, isTrue);
      expect(relay.opens, 1);
    });

    test('not over the internet: offline, mailbox off, box unknown, never seen with "kanal"', () async {
      await make(known: const []);
      hub
        ..useRelay(relay)
        ..begin('telefon-1');
      await Future<void>.delayed(const Duration(milliseconds: 500));
      expect(relay.opens, 0); // never seen on the network listing "kanal"

      for (final change in <void Function()>[
        () => relay.up.clear(),
        () => relay.enabled = false,
        () => relay.reachable.clear(),
      ]) {
        relay = FakeRelay(computer.port);
        change();
        await make();
        hub
          ..useRelay(relay)
          ..begin('telefon-1');
        await Future<void>.delayed(const Duration(milliseconds: 500));
        expect(relay.opens, 0);
      }
      // it comes online: now
      relay.up.add('pc');
      relay.reachable.add('pc');
      relay.enabled = true;
      hub.relayChanged();
      await until(() => hub.computer('pc')?.connected ?? false);
      expect(hub.computer('pc')!.remote, isTrue);
    });

    test('only a computer the user syncs with goes over the internet; unsynced, its channel there closes', () async {
      await make(synced: const []);
      hub
        ..useRelay(relay)
        ..begin('telefon-1');
      await Future<void>.delayed(const Duration(milliseconds: 500));
      expect(relay.opens, 0);
      await hub.setSynced('pc', true);
      await until(() => hub.computer('pc')?.connected ?? false);
      expect(hub.computer('pc')!.remote, isTrue);
      await hub.setSynced('pc', false);
      await until(() => relay.closes == 1);
      expect(hub.computer('pc'), isNull);
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(relay.opens, 1);
    });

    test('failures back off, slower than on the network; offline stops the attempts', () async {
      await make();
      relay.serverError = 'karşı taraf gelmedi';
      hub
        ..useRelay(relay)
        ..begin('telefon-1');
      await until(() => relay.opens >= 3, timeout: const Duration(seconds: 5));
      final c = hub.computer('pc')!;
      expect(c.state, KanalState.baglaniyor);
      expect(c.lastError, contains('karşı taraf gelmedi'));

      relay.up.clear();
      hub.relayChanged();
      final opens = relay.opens;
      await Future<void>.delayed(const Duration(milliseconds: 1000));
      expect(relay.opens, opens);
      expect(hub.computer('pc')!.state, KanalState.kapali);
    });
  });
}
