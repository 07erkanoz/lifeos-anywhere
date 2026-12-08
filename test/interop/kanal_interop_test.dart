// The phone channel (lib/features/kanal) against LifeOS's own server
// (lifeos_store/yakin.py + telefon_kanal.py), over TLS. Needs a LifeOS
// checkout:
//
//   LIFEOS_ARCH=../LifeOSLinux flutter test test/interop/kanal_interop_test.dart
//
// Skipped without it.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:anyware/core/tls/peer_tls.dart';
import 'package:anyware/core/tls/tls_identity.dart';
import 'package:anyware/features/kanal/data/kanal_connection.dart';
import 'package:anyware/features/kanal/domain/kanal_models.dart';
import 'package:anyware/features/pairing/data/pairing_client.dart';
import 'package:anyware/features/pairing/data/trust_store.dart';

final String? lifeosArch = Platform.environment['LIFEOS_ARCH'];
final String peerScript = '${Directory.current.path}/test/interop/lifeos_peer.py';

Future<Map<String, dynamic>> peer(List<String> args) async {
  final run = await Process.run('python3', [peerScript, ...args], environment: {'LIFEOS_ARCH': lifeosArch!});
  final line = (run.stdout as String).trim().split('\n').lastWhere((l) => l.startsWith('{'), orElse: () => '');
  expect(line, isNotEmpty, reason: '${run.stdout}\n${run.stderr}');
  return jsonDecode(line) as Map<String, dynamic>;
}

Future<void> until(bool Function() condition, {Duration timeout = const Duration(seconds: 15)}) async {
  final end = DateTime.now().add(timeout);
  while (!condition()) {
    if (DateTime.now().isAfter(end)) throw TimeoutException('condition not met', timeout);
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

void main() {
  test(
    'AnyWhere opens its channel to LifeOS: merhaba, ping/pong, pil, and the computer\'s commands',
    () async {
      final temp = await Directory.systemTemp.createTemp('anywhere_kanal_');
      addTearDown(() => temp.delete(recursive: true));
      SharedPreferences.setMockInitialValues({});
      final store = TrustStore(await SharedPreferences.getInstance());
      PeerTls.instance.trustStore = store;
      expect(await TlsIdentity.load(Directory('${temp.path}/tls')), isNotNull);
      final root = '${temp.path}/lifeos';

      final server = await Process.start('python3', [peerScript, 'server', root],
          environment: {'LIFEOS_ARCH': lifeosArch!, 'LIFEOS_YAKIN_ANILAR': '0'});
      addTearDown(server.kill);
      final lines = server.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .where((l) => l.startsWith('{'))
          .asBroadcastStream();
      final info = jsonDecode(await lines.first) as Map<String, dynamic>;
      final port = info['port'] as int;
      final computerId = info['id'] as String;

      // paired over TLS: each side pins the other
      final paired = await PairingClient(store).requestPairing(
        ip: '127.0.0.1',
        port: port,
        localId: 'telefon-1',
        localName: 'Telefon',
        localPlatform: 'android',
      );
      expect(paired, PairingResult.paired);
      final entry = store.byId(computerId)!;
      expect(entry.isPinned, isTrue);

      // the computer says "kanal" in its Device JSON
      final client = PeerTls.instance.httpClient();
      final infoRequest = await client.getUrl(Uri.https('127.0.0.1:$port', '/api/info'));
      final infoBody = jsonDecode(await utf8.decodeStream(await infoRequest.close())) as Map<String, dynamic>;
      client.close();
      expect(infoBody['capabilities'], contains(kKanalCapability));

      final got = <Map<String, dynamic>>[];
      final channel = KanalConnection(
        target: KanalTarget(
          id: computerId,
          name: 'LifeOS',
          ip: '127.0.0.1',
          port: port,
          pin: entry.fingerprint!,
          token: entry.token!,
        ),
        localId: 'telefon-1',
        fingerprint: TlsIdentity.current!.fingerprint,
        hello: KanalMessage.merhaba(
            version: '2.1.0', platform: 'android', features: const ['pil', 'bildirim', 'pano', 'cal', 'girdi', 'medya']),
        onMessage: (_, m) => got.add(m),
        pingEvery: const Duration(milliseconds: 500),
        firstDelay: const Duration(seconds: 30),
      );
      addTearDown(channel.dispose);
      channel.reachable();
      await until(() => channel.computerHello != null);
      expect(channel.state, KanalState.bagli);
      expect(channel.computerHello!.version, kKanalProtocol);
      expect(channel.computerHello!.features, containsAll(['pil', 'bildirim', 'pano', 'cal', 'girdi', 'medya']));

      // ping → pong
      await until(() => got.any((m) => m['t'] == KanalKind.pong));

      // pil → the computer's state (another process reads it: the CLI's view)
      expect(channel.send(KanalMessage.pil(42, true)), isTrue);
      Map<String, dynamic>? phone;
      final end = DateTime.now().add(const Duration(seconds: 20));
      while (DateTime.now().isBefore(end)) {
        final states = (await peer(['kanal', root]))['states'] as Map<String, dynamic>;
        phone = states['telefon-1'] as Map<String, dynamic>?;
        if (phone != null && phone['pil'] == 42) break;
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
      expect(phone, isNotNull);
      expect(phone!['pil'], 42);
      expect(phone['sarj'], isTrue);
      expect(phone['bagli'], isTrue);
      expect(phone['app'], 'LifeOS AnyWhere');
      expect(phone['features'], ['pil', 'bildirim', 'pano', 'cal', 'girdi', 'medya']);

      // the computer's commands come over the channel
      await peer(['komut', root, '$port', 'telefon-1', 'cal']);
      await until(() => got.any((m) => m['t'] == KanalKind.cal));
      await peer(['komut', root, '$port', 'telefon-1', 'pano', 'bilgisayardan şifreli']);
      await until(() => got.any((m) => m['t'] == KanalKind.pano));
      expect(got.lastWhere((m) => m['t'] == KanalKind.pano)['text'], 'bilgisayardan şifreli');

      // girdi: no desktop here, so the portal cannot start and the answer is
      // a `hata` about girdi; the channel goes on (the first girdi used to
      // hang the server, fixed in LifeOS with a reentrant lock)
      expect(channel.send(KanalMessage.hareket(4, 2)), isTrue);
      await until(() => got.any((m) => m['t'] == KanalKind.hata && m['about'] == 'girdi'));
      // medya: an answer (no media player in the test: an empty one)
      expect(channel.send(KanalMessage.medya(MedyaAction.durum)), isTrue);
      await until(() => got.any((m) => m['t'] == KanalKind.medyaDurum));
      expect(got.lastWhere((m) => m['t'] == KanalKind.medyaDurum)['playing'], isFalse);

      // a phone this computer does not know is refused (and so is a wrong
      // token from the paired phone's own address: the channel always asks
      // for the token, even of a phone LifeOS keeps as "legacy")
      final stranger = KanalConnection(
        target: KanalTarget(
          id: computerId,
          name: 'LifeOS',
          ip: '127.0.0.1',
          port: port,
          pin: entry.fingerprint!,
          token: 'yanlis',
        ),
        localId: 'yabanci',
        hello: KanalMessage.merhaba(version: '2.1.0', platform: 'android', features: const []),
        onMessage: (_, m) {},
        firstDelay: const Duration(seconds: 30),
      );
      addTearDown(stranger.dispose);
      stranger.reachable();
      await until(() => stranger.scheduledDelays.isNotEmpty);
      expect(stranger.lastError, contains('403'));
      await server.stdin.close();
    },
    skip: lifeosArch == null ? 'LIFEOS_ARCH is not set' : false,
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
