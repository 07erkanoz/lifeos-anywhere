import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anyware/core/tls/tls_identity.dart';

/// A LifeOS computer's `/api/kanal`, as lifeos_store/telefon_kanal.py has it:
/// TLS with its own certificate, a WebSocket per phone, merhaba answered with
/// merhaba and ping with pong.
class FakeComputer {
  FakeComputer(this.identity);

  final TlsIdentity identity;
  late HttpServer server;

  /// Refuse the upgrade (403), as for an unpaired phone.
  bool refuse = false;

  /// Answer pings.
  bool pong = true;

  /// More fields in its merhaba (`uzak`, `uzakDenetim`).
  Map<String, dynamic> helloExtra = const {};

  int attempts = 0;
  final List<HttpHeaders> headers = [];
  final List<Map<String, dynamic>> received = [];
  final List<DateTime> attemptTimes = [];
  WebSocket? socket;
  final StreamController<Map<String, dynamic>> _messages = StreamController.broadcast();

  Stream<Map<String, dynamic>> get messages => _messages.stream;
  int get port => server.port;

  Future<void> start() async {
    server = await HttpServer.bindSecure(InternetAddress.loopbackIPv4, 0, identity.serverContext());
    server.listen(_handle);
  }

  Future<void> _handle(HttpRequest request) async {
    attempts++;
    attemptTimes.add(DateTime.now());
    headers.add(request.headers);
    if (request.uri.path != '/api/kanal' || refuse || !WebSocketTransformer.isUpgradeRequest(request)) {
      request.response.statusCode = 403;
      await request.response.close();
      return;
    }
    final ws = await WebSocketTransformer.upgrade(request);
    socket = ws;
    void answer(Map<String, dynamic> m) {
      try {
        ws.add(jsonEncode(m));
      } on StateError {
        // closed meanwhile
      }
    }

    ws.listen((data) {
      final m = jsonDecode(data as String) as Map<String, dynamic>;
      received.add(m);
      _messages.add(m);
      if (m['t'] == 'merhaba') {
        answer({
          't': 'merhaba',
          'name': 'Masaüstü',
          'version': '1.3',
          'features': ['pil'],
          'bluetooth': 'AA:BB:CC:DD:EE:FF',
          ...helloExtra,
        });
      } else if (m['t'] == 'ping' && pong) {
        answer({'t': 'pong'});
      }
    }, onDone: () {
      if (identical(socket, ws)) socket = null;
    });
  }

  void send(Map<String, dynamic> m) {
    try {
      socket?.add(jsonEncode(m));
    } on StateError {
      // the phone closed this connection meanwhile (a newer one replaced it)
    }
  }

  List<Map<String, dynamic>> of(String kind) => [for (final m in received) if (m['t'] == kind) m];

  Future<void> stop() async {
    await socket?.close();
    await server.close(force: true);
  }
}

/// Waits until [condition] holds (polling), or fails after [timeout].
Future<void> until(bool Function() condition, {Duration timeout = const Duration(seconds: 10)}) async {
  final end = DateTime.now().add(timeout);
  while (!condition()) {
    if (DateTime.now().isAfter(end)) throw TimeoutException('condition not met', timeout);
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}
