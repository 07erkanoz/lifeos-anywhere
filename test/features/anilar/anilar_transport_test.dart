import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:anyware/features/anilar/data/anilar_engine.dart';
import 'package:anyware/features/anilar/data/anilar_transport.dart';
import 'package:anyware/features/anilar/domain/anilar_models.dart';
import 'package:anyware/features/discovery/domain/device.dart';
import 'package:anyware/features/pairing/data/trust_store.dart';

/// A LifeOS computer's Anılar endpoints, as docs/anilar-protokol.md has them.
class FakeLifeOS {
  late HttpServer server;
  final String token;
  final Set<String> have = {};
  final Set<String> knownHashes = {};
  final List<Map<String, dynamic>> sendRequests = [];
  final Map<String, List<int>> received = {};
  final List<String?> offsets = [];
  final List<String?> uploadTokens = [];

  /// transferId → bytes already received before this test's upload.
  final Map<String, int> partial = {};

  FakeLifeOS(this.token);

  Future<void> start() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen(_handle);
  }

  Future<void> _handle(HttpRequest request) async {
    final path = request.uri.path;
    final response = request.response;
    final authorized = request.headers.value(kPairTokenHeader) == token;
    Future<void> json(int status, Object body) async {
      response.statusCode = status;
      response.headers.contentType = ContentType.json;
      response.write(jsonEncode(body));
      await response.close();
    }

    if (path == '/api/anilar/have') {
      if (!authorized) return json(403, {'error': 'not paired'});
      final body = jsonDecode(await utf8.decodeStream(request)) as Map<String, dynamic>;
      expect(body['senderDeviceId'], 'phone');
      final items = (body['items'] as List).cast<Map<String, dynamic>>();
      for (final i in items) {
        expect(i.keys, containsAll(['id', 'name', 'size', 'takenAt']));
      }
      return json(200, {
        'missing': [for (final i in items) if (!have.contains(i['id'])) i['id']],
      });
    }
    if (path == '/api/send-request') {
      if (!authorized) return json(403, {'error': 'not paired'});
      final body = jsonDecode(await utf8.decodeStream(request)) as Map<String, dynamic>;
      sendRequests.add(body);
      if (knownHashes.contains(body['sha256'])) {
        return json(200, {'accepted': true, 'transferId': '', 'exists': true});
      }
      final id = 'tr${sendRequests.length}';
      received[id] = [];
      return json(200, {'accepted': true, 'transferId': id});
    }
    if (path.startsWith('/api/status/')) {
      final id = path.substring('/api/status/'.length);
      final got = partial[id];
      if (got == null) return json(404, {'error': 'unknown'});
      return json(200, {'status': 'transferring', 'bytesReceived': got, 'tempFileSize': got});
    }
    if (path.startsWith('/api/upload/')) {
      final id = path.substring('/api/upload/'.length);
      offsets.add(request.headers.value('X-Offset'));
      uploadTokens.add(request.headers.value(kPairTokenHeader));
      final bytes = <int>[];
      await for (final chunk in request) {
        bytes.addAll(chunk);
      }
      received[id] = bytes;
      return json(200, {'status': 'completed', 'savePath': '/Pictures/2026/12/x.jpg'});
    }
    return json(404, {'error': 'no'});
  }

  Future<void> stop() => server.close(force: true);
}

void main() {
  late Directory dir;
  late FakeLifeOS lifeos;
  late HttpAnilarTransport transport;
  late File photo;
  late List<int> bytes;

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('anilar_http_test_');
    bytes = List<int>.generate(300 * 1024, (i) => i % 253);
    photo = File('${dir.path}/IMG_0001.HEIC')..writeAsBytesSync(bytes);

    SharedPreferences.setMockInitialValues({});
    final trust = TrustStore(await SharedPreferences.getInstance());
    final token = trust.newToken();
    await trust.trust(id: 'pc', name: 'Masaüstü', platform: 'linux', token: token);

    lifeos = FakeLifeOS(token);
    await lifeos.start();
    final now = DateTime.now();
    transport = HttpAnilarTransport(
      target: Device(
        id: 'pc',
        name: 'Masaüstü',
        ip: InternetAddress.loopbackIPv4.address,
        port: lifeos.server.port,
        platform: 'linux',
        version: '1.1',
        lastSeen: now,
        capabilities: const [kAnilarCapability],
      ),
      localDevice: Device(
        id: 'phone',
        name: 'Telefon',
        ip: '127.0.0.1',
        port: 8765,
        platform: 'android',
        version: '1.1',
        lastSeen: now,
      ),
      trustStore: trust,
    );
  });

  tearDown(() async {
    transport.close();
    await lifeos.stop();
    dir.deleteSync(recursive: true);
  });

  const asset = BackupItem(
    id: '1234',
    name: 'IMG_0001.HEIC',
    size: 300 * 1024,
    takenAt: 1764000000000,
    modifiedAt: 1764000001000,
    relativePath: 'DCIM/Camera',
  );

  test('/api/anilar/have returns the missing ids', () async {
    lifeos.have.add('1');
    final missing = await transport.missing([
      asset.copyWith(),
      const BackupItem(id: '1', name: 'a.jpg', size: 5, takenAt: 1, modifiedAt: 1),
    ]);
    expect(missing, {'1234'});
  });

  test('403 on /have means not paired', () async {
    final stranger = HttpAnilarTransport(
      target: transport.target,
      localDevice: transport.localDevice,
      trustStore: null,
    );
    addTearDown(stranger.close);
    await expectLater(
      stranger.missing([asset]),
      throwsA(isA<AnilarNotPairedException>()),
    );
  });

  test('sends the original bytes with the backup fields', () async {
    PendingUpload? accepted;
    final outcome = await transport.send(
      asset,
      OpenedItem(photo, latitude: 41.01, longitude: 28.97),
      onAccepted: (p) => accepted = p,
    );

    expect(outcome, SendOutcome.completed);
    final request = lifeos.sendRequests.single;
    expect(request['purpose'], 'anilar');
    expect(request['fileName'], 'IMG_0001.HEIC');
    expect(request['fileSize'], bytes.length);
    expect(request['sha256'], sha256.convert(bytes).toString());
    expect(request['takenAt'], asset.takenAt);
    expect(request['assetId'], '1234');
    expect(request['latitude'], 41.01);
    expect(request['longitude'], 28.97);
    expect(request['relativePath'], 'DCIM/Camera');
    expect(request['senderId'], 'phone');
    expect(lifeos.received['tr1'], bytes);
    expect(lifeos.offsets.single, isNull);
    expect(lifeos.uploadTokens.single, isNotNull);
    expect(accepted?.transferId, 'tr1');
    expect(accepted?.sha256, request['sha256']);
  });

  test('no location fields when the platform has none', () async {
    await transport.send(asset, OpenedItem(photo));
    expect(lifeos.sendRequests.single.containsKey('latitude'), isFalse);
    expect(lifeos.sendRequests.single.containsKey('longitude'), isFalse);
  });

  test('"exists": nothing is uploaded', () async {
    lifeos.knownHashes.add(sha256.convert(bytes).toString());
    final outcome = await transport.send(asset, OpenedItem(photo));
    expect(outcome, SendOutcome.exists);
    expect(lifeos.offsets, isEmpty);
  });

  test('an interrupted upload resumes from the computer\'s offset', () async {
    lifeos.partial['tr9'] = 1000;
    final outcome = await transport.send(
      asset,
      OpenedItem(photo),
      resume: PendingUpload(
        transferId: 'tr9',
        sha256: sha256.convert(bytes).toString(),
        size: bytes.length,
        modifiedAt: asset.modifiedAt,
      ),
    );
    expect(outcome, SendOutcome.completed);
    expect(lifeos.sendRequests, isEmpty); // the same transfer, no new request
    expect(lifeos.offsets.single, '1000');
    expect(lifeos.received['tr9'], bytes.sublist(1000));
  });

  test('a transfer the computer forgot starts again', () async {
    final outcome = await transport.send(
      asset,
      OpenedItem(photo),
      resume: PendingUpload(
        transferId: 'gone',
        sha256: sha256.convert(bytes).toString(),
        size: bytes.length,
        modifiedAt: asset.modifiedAt,
      ),
    );
    expect(outcome, SendOutcome.completed);
    expect(lifeos.sendRequests.length, 1);
    expect(lifeos.received['tr1'], bytes);
  });
}
