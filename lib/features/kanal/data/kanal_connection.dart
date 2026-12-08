import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'package:anyware/core/logger.dart';
import 'package:anyware/core/tls/tls_identity.dart';
import 'package:anyware/features/kanal/domain/kanal_models.dart';
import 'package:anyware/features/pairing/data/trust_store.dart';

final _log = AppLogger('Kanal');

/// Opens the WebSocket: [url] is always `wss://`, and only the certificate
/// with fingerprint [pin] may answer. On the network this is [pinnedConnect]
/// to the computer's address; over the internet a connector of
/// kanal_uzak.dart that runs the same TLS through the support server.
typedef KanalConnector = Future<WebSocket> Function(
  Uri url,
  Map<String, String> headers,
  String pin,
);

/// The default [KanalConnector]: TLS with the pinned certificate, as every
/// other request to a paired computer (lib/core/tls/peer_tls.dart). No
/// authority is trusted (the computer's certificate is self-signed), so every
/// connection comes to the callback, and only [pin] passes. Never plain.
Future<WebSocket> pinnedConnect(
  Uri url,
  Map<String, String> headers,
  String pin, {
  Duration timeout = const Duration(seconds: 20),
}) async {
  if (url.scheme != 'wss') throw ArgumentError.value(url, 'url', 'the channel is TLS only');
  if (pin.isEmpty) throw ArgumentError.value(pin, 'pin', 'no pinned certificate');
  final client = HttpClient(context: SecurityContext(withTrustedRoots: false))
    ..connectionTimeout = const Duration(seconds: 10)
    ..badCertificateCallback = (certificate, host, port) => sameFingerprint(
          TlsIdentity.fingerprintOf(certificate.der),
          pin,
        );
  try {
    return await WebSocket.connect(url.toString(), headers: headers, customClient: client)
        .timeout(timeout);
  } finally {
    // the upgraded connection is detached from the client: closing it only
    // lets go of the client itself
    client.close();
  }
}

/// Constant-time comparison of two fingerprints.
bool sameFingerprint(String a, String b) {
  if (a.length != b.length) return false;
  var diff = 0;
  for (var i = 0; i < a.length; i++) {
    diff |= a.codeUnitAt(i) ^ b.codeUnitAt(i);
  }
  return diff == 0;
}

/// How a channel reaches its computer.
enum KanalRoute {
  /// On this network, to the computer's address.
  lan,

  /// Over the internet, through the LifeOS support server (kanal_uzak.dart).
  uzak,
}

/// A LifeOS computer the channel goes to.
class KanalTarget {
  const KanalTarget({
    required this.id,
    required this.name,
    required this.ip,
    required this.port,
    required this.pin,
    required this.token,
  });

  final String id;
  final String name;
  final String ip;
  final int port;

  /// The computer's pinned certificate fingerprint.
  final String pin;

  /// The pairing token.
  final String token;

  Uri get url => Uri(scheme: 'wss', host: ip, port: port, path: kKanalPath);
}

/// One channel to one computer: connects, says merhaba, pings while silent,
/// and connects again after 2 s, 4 s, 8 s… up to 5 min while the computer is
/// on the network ([reachable]).
class KanalConnection {
  KanalConnection({
    required KanalTarget target,
    required this.localId,
    required this.hello,
    required this.onMessage,
    this.onOpen,
    this.onChange,
    this.fingerprint,
    KanalConnector connector = pinnedConnect,
    this.pingEvery = const Duration(seconds: 240),
    this.pongWait = const Duration(seconds: 30),
    Duration firstDelay = const Duration(seconds: 2),
    Duration maxDelay = const Duration(minutes: 5),
  })  : _target = target,
        _connector = connector,
        _firstDelay = firstDelay,
        _maxDelay = maxDelay,
        _delay = firstDelay;

  /// This phone's device id.
  final String localId;

  /// This phone's merhaba (sent first on every connection; the hub changes
  /// it when this phone's features change).
  Map<String, dynamic> hello;

  /// A message from the computer (merhaba, pong and the rest; pongs are
  /// also handled here).
  final void Function(KanalConnection connection, Map<String, dynamic> message) onMessage;

  /// The channel opened and merhaba went out.
  final void Function(KanalConnection connection)? onOpen;

  /// The state, the computer's merhaba or the last error changed.
  final void Function(KanalConnection connection)? onChange;

  /// This phone's certificate fingerprint (`X-LifeOS-Fingerprint`).
  final String? fingerprint;

  KanalConnector _connector;
  KanalConnector get connector => _connector;
  final Duration pingEvery;
  final Duration pongWait;
  Duration _firstDelay;
  Duration _maxDelay;
  Duration get firstDelay => _firstDelay;
  Duration get maxDelay => _maxDelay;

  KanalRoute _route = KanalRoute.lan;

  /// How this channel reaches the computer now.
  KanalRoute get route => _route;

  /// Bumped on every route change: an attempt begun on the old route is let go.
  int _generation = 0;

  KanalTarget _target;
  KanalTarget get target => _target;

  KanalState _state = KanalState.kapali;
  KanalState get state => _state;

  /// The computer's merhaba on this connection.
  KanalHello? computerHello;

  /// Why the last attempt failed ('' after a good one).
  String lastError = '';

  WebSocket? _socket;
  StreamSubscription<dynamic>? _listening;
  bool _wanted = false;
  bool _connecting = false;
  bool _disposed = false;
  Duration _delay;
  Timer? _retry;
  Timer? _ping;
  Timer? _pong;

  /// Delays the retries were scheduled with, in order.
  @visibleForTesting
  final List<Duration> scheduledDelays = [];

  Map<String, String> get headers => {
        kKanalDeviceHeader: localId,
        kPairTokenHeader: _target.token,
        kProtocolHeader: kKanalProtocol,
        if (fingerprint != null && fingerprint!.isNotEmpty) kFingerprintHeader: fingerprint!,
      };

  /// The computer can be reached (on the network, or over the internet on
  /// that route): connect now if not connected, from the shortest delay
  /// again.
  void reachable() {
    if (_disposed) return;
    _wanted = true;
    _delay = _firstDelay;
    if (_socket != null || _connecting) return;
    _retry?.cancel();
    _retry = null;
    unawaited(_connect());
  }

  /// The computer cannot be reached this way any more: no more attempts. An
  /// open channel stays until it closes (a missing pong closes it).
  void unreachable() {
    _wanted = false;
    _retry?.cancel();
    _retry = null;
    if (_socket == null && !_connecting) _setState(KanalState.kapali);
  }

  /// A new address for the computer (used from the next attempt on).
  void update(KanalTarget target) {
    final moved = target.ip != _target.ip || target.port != _target.port;
    _target = target;
    if (moved && _socket != null && _route == KanalRoute.lan) {
      _log.info('${target.name} moved to ${target.ip}: reconnecting');
      unawaited(_socket?.close());
    }
  }

  /// Whether it wants to be connected (reachable and not given up).
  bool get wanted => _wanted;

  /// Reaches the computer another way from now on: an open channel on the
  /// old way closes, and the new way is tried at once if the computer is
  /// [reachable] (from [firstDelay] again).
  void useRoute(
    KanalRoute route, {
    required KanalConnector connector,
    KanalTarget? target,
    Duration? firstDelay,
    Duration? maxDelay,
  }) {
    if (target != null) _target = target;
    if (route == _route) return;
    _log.info('${_target.name}: ${route == KanalRoute.uzak ? 'over the internet' : 'on the network'} now');
    _route = route;
    _connector = connector;
    if (firstDelay != null) _firstDelay = firstDelay;
    if (maxDelay != null) _maxDelay = maxDelay;
    _delay = _firstDelay;
    _generation++;
    _retry?.cancel();
    _retry = null;
    _connecting = false; // an attempt on the old route is dropped when it returns
    final socket = _socket;
    if (socket != null) {
      _socket = null;
      final listening = _listening;
      _listening = null;
      if (listening != null) unawaited(listening.cancel());
      _ping?.cancel();
      _pong?.cancel();
      _pong = null;
      unawaited(socket.close(WebSocketStatus.normalClosure).catchError((Object _) {}));
    }
    computerHello = null;
    if (_wanted && !_disposed) {
      unawaited(_connect());
    } else {
      _setState(KanalState.kapali);
      onChange?.call(this);
    }
  }

  /// Sends [message] if the channel is open; false otherwise (nothing is
  /// queued).
  bool send(Map<String, dynamic> message) {
    final socket = _socket;
    if (socket == null || _state != KanalState.bagli) return false;
    try {
      socket.add(jsonEncode(message));
    } catch (e) {
      _log.warning('${_target.name}: send failed: $e');
      return false;
    }
    _armPing();
    return true;
  }

  /// Closes the channel for good.
  Future<void> dispose() async {
    _disposed = true;
    _wanted = false;
    _retry?.cancel();
    _ping?.cancel();
    _pong?.cancel();
    final socket = _socket;
    _socket = null;
    await _listening?.cancel();
    _listening = null;
    if (socket != null) {
      try {
        await socket.close(WebSocketStatus.normalClosure).timeout(const Duration(seconds: 2));
      } catch (_) {}
    }
    _state = KanalState.kapali;
  }

  Future<void> _connect() async {
    if (_disposed || !_wanted || _connecting || _socket != null) return;
    _connecting = true;
    _setState(KanalState.baglaniyor);
    final target = _target;
    final generation = _generation;
    WebSocket socket;
    try {
      socket = await _connector(target.url, headers, target.pin);
    } catch (e) {
      if (generation != _generation) return; // the route changed meanwhile
      _connecting = false;
      lastError = '$e';
      _log.info('${target.name}: no channel ($e)');
      _scheduleRetry();
      return;
    }
    if (generation != _generation) {
      unawaited(socket.close(WebSocketStatus.normalClosure).catchError((Object _) {}));
      return;
    }
    _connecting = false;
    if (_disposed || !_wanted) {
      unawaited(socket.close(WebSocketStatus.normalClosure));
      if (!_disposed) _setState(KanalState.kapali);
      return;
    }
    _socket = socket;
    _listening = socket.listen(
      _onData,
      onDone: () => _onClosed(socket),
      onError: (Object e) {
        lastError = '$e';
        _onClosed(socket);
      },
      cancelOnError: true,
    );
    _log.info('Channel open: ${target.name}');
    _state = KanalState.bagli;
    send(hello);
    onChange?.call(this);
    onOpen?.call(this);
  }

  void _onData(dynamic data) {
    _pong?.cancel(); // anything from the computer shows it is there
    _pong = null;
    if (data is! String) return;
    Map<String, dynamic> message;
    try {
      final decoded = jsonDecode(data);
      if (decoded is! Map<String, dynamic>) return;
      message = decoded;
    } catch (_) {
      return;
    }
    final kind = message['t'];
    if (kind == KanalKind.merhaba) {
      computerHello = KanalHello.fromJson(message);
      // a full handshake: the next retry starts from the shortest delay
      _delay = _firstDelay;
      lastError = '';
      onChange?.call(this);
    }
    onMessage(this, message);
  }

  void _onClosed(WebSocket socket) {
    if (!identical(_socket, socket)) return;
    _socket = null;
    final listening = _listening;
    _listening = null;
    if (listening != null) unawaited(listening.cancel());
    _ping?.cancel();
    _pong?.cancel();
    _log.info('Channel closed: ${_target.name} (${socket.closeCode ?? '-'})');
    if (_disposed) return;
    if (_wanted) {
      _scheduleRetry();
    } else {
      _setState(KanalState.kapali);
    }
  }

  void _scheduleRetry() {
    if (_disposed) return;
    if (!_wanted) {
      _setState(KanalState.kapali);
      return;
    }
    final wait = _delay;
    scheduledDelays.add(wait);
    final doubled = _delay * 2;
    _delay = doubled > _maxDelay ? _maxDelay : doubled;
    _retry?.cancel();
    _retry = Timer(wait, () {
      _retry = null;
      unawaited(_connect());
    });
    _setState(KanalState.baglaniyor);
  }

  /// Pings after [pingEvery] of silence from this side; a computer that does
  /// not answer within [pongWait] is taken as gone.
  void _armPing() {
    _ping?.cancel();
    _ping = Timer(pingEvery, () {
      if (_socket == null) return;
      if (_pong != null) {
        _armPing(); // still waiting for the last pong
        return;
      }
      if (!send(KanalMessage.ping())) return;
      _pong = Timer(pongWait, () {
        _pong = null;
        _log.info('${_target.name}: no pong; closing the channel');
        final socket = _socket;
        if (socket == null) return;
        _onClosed(socket);
        unawaited(socket.close(WebSocketStatus.goingAway).catchError((Object _) {}));
      });
    });
  }

  void _setState(KanalState next) {
    if (_state == next) return;
    _state = next;
    onChange?.call(this);
  }
}
