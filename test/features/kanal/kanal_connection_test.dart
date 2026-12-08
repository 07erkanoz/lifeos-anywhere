import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:anyware/core/tls/tls_identity.dart';
import 'package:anyware/features/kanal/data/kanal_connection.dart';
import 'package:anyware/features/kanal/domain/kanal_models.dart';

import 'fake_computer.dart';

void main() {
  final identity = TlsIdentity.generate(commonName: 'lifeos-test');
  late FakeComputer computer;
  final connections = <KanalConnection>[];

  setUp(() async {
    computer = FakeComputer(identity);
    await computer.start();
  });

  tearDown(() async {
    for (final c in connections) {
      await c.dispose();
    }
    connections.clear();
    await computer.stop();
  });

  KanalConnection connection({
    String? pin,
    Duration pingEvery = const Duration(seconds: 240),
    Duration pongWait = const Duration(seconds: 30),
    Duration firstDelay = const Duration(seconds: 2),
    Duration maxDelay = const Duration(minutes: 5),
    List<Map<String, dynamic>>? got,
  }) {
    final c = KanalConnection(
      target: KanalTarget(
        id: 'pc',
        name: 'Masaüstü',
        ip: InternetAddress.loopbackIPv4.address,
        port: computer.port,
        pin: pin ?? identity.fingerprint,
        token: 'gizli-jeton',
      ),
      localId: 'telefon-1',
      fingerprint: 'telefonun-parmak-izi',
      hello: KanalMessage.merhaba(version: '2.1.0', platform: 'android', features: const ['pil', 'bildirim']),
      onMessage: (_, m) => got?.add(m),
      pingEvery: pingEvery,
      pongWait: pongWait,
      firstDelay: firstDelay,
      maxDelay: maxDelay,
    );
    connections.add(c);
    return c;
  }

  test('sends the headers, then merhaba, and takes the computer\'s merhaba', () async {
    final got = <Map<String, dynamic>>[];
    final c = connection(got: got);
    c.reachable();
    await until(() => c.computerHello != null);

    expect(c.state, KanalState.bagli);
    final h = computer.headers.single;
    expect(h.value('X-AnyWhere-Device'), 'telefon-1');
    expect(h.value('X-AnyWhere-Token'), 'gizli-jeton');
    expect(h.value('X-AnyWhere-Protocol'), '1.3');
    expect(h.value('X-LifeOS-Fingerprint'), 'telefonun-parmak-izi');

    final hello = computer.received.first;
    expect(hello['t'], 'merhaba');
    expect(hello['app'], 'LifeOS AnyWhere');
    expect(hello['version'], '2.1.0');
    expect(hello['platform'], 'android');
    expect(hello['features'], ['pil', 'bildirim']);

    expect(c.computerHello!.name, 'Masaüstü');
    expect(c.computerHello!.bluetooth, 'AA:BB:CC:DD:EE:FF');
    expect(got.single['t'], 'merhaba');
  });

  test('a certificate other than the pinned one gets nothing', () async {
    final c = connection(pin: 'ab' * 32, firstDelay: const Duration(seconds: 30));
    c.reachable();
    await until(() => c.scheduledDelays.isNotEmpty);
    expect(c.state, KanalState.baglaniyor);
    expect(computer.attempts, 0); // the TLS handshake failed: no request was made
    expect(computer.received, isEmpty);
  });

  test('never without TLS or a pin', () async {
    await expectLater(
      pinnedConnect(Uri.parse('ws://127.0.0.1:${computer.port}/api/kanal'), const {}, identity.fingerprint),
      throwsArgumentError,
    );
    await expectLater(
      pinnedConnect(Uri.parse('wss://127.0.0.1:${computer.port}/api/kanal'), const {}, ''),
      throwsArgumentError,
    );
    final c = connection();
    expect(c.target.url.scheme, 'wss');
    expect(c.target.url.path, '/api/kanal');
  });

  test('pings after a silence; a computer that does not answer is let go', () async {
    final c = connection(
      pingEvery: const Duration(milliseconds: 150),
      pongWait: const Duration(milliseconds: 150),
      firstDelay: const Duration(seconds: 30),
    );
    c.reachable();
    await until(() => computer.of('ping').isNotEmpty);
    expect(c.state, KanalState.bagli);
    // answered: it stays and pings again
    await until(() => computer.of('ping').length >= 2);
    expect(c.state, KanalState.bagli);

    // writing something puts the next ping off
    final before = computer.of('ping').length;
    for (var i = 0; i < 4; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 60));
      c.send(KanalMessage.pano('$i'));
    }
    expect(computer.of('ping').length, before);

    computer.pong = false;
    await until(() => c.state != KanalState.bagli);
    expect(c.state, KanalState.baglaniyor); // retries, the computer is still on the network
  });

  test('reconnects after 2, 4, 8… up to the limit, and from the start once seen again', () async {
    computer.refuse = true;
    const first = Duration(milliseconds: 20);
    final c = connection(firstDelay: first, maxDelay: const Duration(milliseconds: 160));
    c.reachable();
    await until(() => c.scheduledDelays.length >= 6);
    expect(c.scheduledDelays.take(6).map((d) => d.inMilliseconds), [20, 40, 80, 160, 160, 160]);
    expect(c.state, KanalState.baglaniyor);

    // gone from the network: no more tries
    c.unreachable();
    final tries = computer.attempts;
    await Future<void>.delayed(const Duration(milliseconds: 400));
    expect(computer.attempts, tries);
    expect(c.state, KanalState.kapali);

    // seen again: at once, then from the shortest delay
    c.scheduledDelays.clear();
    c.reachable();
    await until(() => c.scheduledDelays.length >= 2);
    expect(c.scheduledDelays.take(2).map((d) => d.inMilliseconds), [20, 40]);

    // the computer takes it now: open, and a dropped channel is tried again soon
    computer.refuse = false;
    await until(() => c.state == KanalState.bagli && c.computerHello != null, timeout: const Duration(seconds: 5));
    c.scheduledDelays.clear();
    await computer.socket!.close();
    await until(() => c.scheduledDelays.isNotEmpty);
    expect(c.scheduledDelays.first, first);
    await until(() => c.state == KanalState.bagli);
  });

  test('sends nothing while closed (no queue)', () async {
    computer.refuse = true;
    final c = connection(firstDelay: const Duration(seconds: 30));
    expect(c.send(KanalMessage.pano('x')), isFalse);
    c.reachable();
    await until(() => c.scheduledDelays.isNotEmpty);
    expect(c.send(KanalMessage.pano('x')), isFalse);
    computer.refuse = false;
    c.reachable();
    await until(() => c.state == KanalState.bagli);
    expect(computer.of('pano'), isEmpty);
  });
}
