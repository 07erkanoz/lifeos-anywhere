import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anyware/core/logger.dart';
import 'package:anyware/features/ileti/data/ileti_posta.dart';
import 'package:anyware/features/kanal/data/kanal_connection.dart';
import 'package:anyware/features/kanal/domain/kanal_models.dart';

final _log = AppLogger('KanalUzak');

/// The channel over the internet (protocol 1.3, docs/kanal-protokol.md §10):
/// when the computer is not on this network, the same TLS WebSocket runs
/// through the LifeOS support server, which only passes the bytes on.
///
/// Dart's TLS runs only over a socket, not over an arbitrary byte stream, so
/// the server's stream is put behind a socket on this phone's loopback: a
/// [ServerSocket] on 127.0.0.1 takes the one connection the channel's own
/// [pinnedConnect] makes, and the bytes go between it and the server. The
/// pinned certificate check, the headers and `GET /api/kanal` are exactly
/// those on the network.

/// A raw byte stream to a computer through the support server.
class KanalPipe {
  KanalPipe({required this.input, required this.write, required this.close});

  /// What the computer sends.
  final Stream<List<int>> input;

  /// Sends bytes to the computer.
  final void Function(Uint8List bytes) write;

  /// Ends the stream (both ways).
  final Future<void> Function() close;
}

/// The way over the internet: the support server's `kanal-ac` / `kanal`.
abstract class KanalRelay {
  /// Whether going over the internet is allowed at all (İleti's mailbox on).
  bool get enabled;

  /// Whether computer [id] can be asked: its box is known, it is paired with
  /// encryption.
  bool canReach(String id);

  /// Whether computer [id] is online now (the server's `durum`).
  bool online(String id);

  /// Opens a byte stream to computer [id].
  Future<KanalPipe> open(String id);
}

/// The support server said why it closed the stream (`{"hata": …}`).
class KanalRelayError implements Exception {
  const KanalRelayError(this.message);
  final String message;

  @override
  String toString() => 'sunucu: $message';
}

/// [pinnedConnect] with room for the server's wait: the server joins the two
/// ends when the computer comes (up to 45 s).
Future<WebSocket> _slowPinned(Uri url, Map<String, String> headers, String pin) =>
    pinnedConnect(url, headers, pin, timeout: const Duration(seconds: 60));

/// A [KanalConnector] for computer [id] over [relay]; [inner] opens the TLS
/// WebSocket to the loopback end (tests give their own).
KanalConnector remoteConnector(KanalRelay relay, String id, {KanalConnector inner = _slowPinned}) =>
    (url, headers, pin) async {
      final pipe = await relay.open(id);
      return connectThrough(pipe, headers, pin, inner: inner);
    };

/// The channel's TLS WebSocket over [pipe]: [inner] connects to a loopback
/// port whose one connection is joined to [pipe].
Future<WebSocket> connectThrough(
  KanalPipe pipe,
  Map<String, String> headers,
  String pin, {
  KanalConnector inner = _slowPinned,
}) async {
  ServerSocket server;
  try {
    server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  } catch (e) {
    await pipe.close();
    rethrow;
  }
  final bridge = LoopbackBridge(server, pipe);
  final url = Uri(scheme: 'wss', host: InternetAddress.loopbackIPv4.address, port: server.port, path: kKanalPath);
  try {
    return await inner(url, headers, pin);
  } catch (e) {
    await bridge.close();
    final why = bridge.serverError;
    if (why != null) throw KanalRelayError(why);
    rethrow;
  }
}

/// Joins the first connection to [server] with [pipe], both ways; either end
/// closing closes the other. Bytes from the server that start with `{` before
/// any other byte are the server's JSON error, not the computer's TLS (whose
/// first record starts with 0x16): it is kept in [serverError] and the
/// connection closed.
class LoopbackBridge {
  LoopbackBridge(this._server, this._pipe) {
    _accepting = _server.listen(_accepted, onError: (Object _) {});
  }

  final ServerSocket _server;
  final KanalPipe _pipe;
  StreamSubscription<Socket>? _accepting;
  Socket? _socket;
  StreamSubscription<List<int>>? _fromPipe;
  StreamSubscription<Uint8List>? _fromSocket;
  bool _closed = false;
  bool _first = true;
  BytesBuilder? _error;

  /// The server's `hata`, when it sent one instead of the computer's bytes.
  String? serverError;

  void _accepted(Socket socket) {
    if (_socket != null || _closed) {
      socket.destroy();
      return;
    }
    _socket = socket;
    // one connection only: nobody else gets this port
    unawaited(_accepting?.cancel());
    _accepting = null;
    unawaited(_server.close().catchError((Object _) => _server));
    _fromSocket = socket.listen(
      (data) {
        try {
          _pipe.write(data);
        } catch (_) {
          unawaited(close());
        }
      },
      onDone: () => unawaited(close()),
      onError: (Object _) => unawaited(close()),
      cancelOnError: true,
    );
    _fromPipe = _pipe.input.listen(
      (data) {
        if (data.isEmpty) return;
        if (_first) {
          _first = false;
          if (data[0] == 0x7B) _error = BytesBuilder(); // '{'
        }
        final error = _error;
        if (error != null) {
          if (error.length < 4096) error.add(data);
          return;
        }
        try {
          socket.add(data);
        } catch (_) {
          unawaited(close());
        }
      },
      onDone: () {
        _readError();
        unawaited(close());
      },
      onError: (Object _) => unawaited(close()),
      cancelOnError: true,
    );
  }

  void _readError() {
    final error = _error;
    if (error == null) return;
    try {
      final text = utf8.decode(error.toBytes(), allowMalformed: true).trim().split('\n').first;
      final decoded = jsonDecode(text);
      serverError = decoded is Map && decoded['hata'] != null ? '${decoded['hata']}' : text;
    } catch (_) {
      serverError = 'sunucu kanalı kapattı';
    }
    _log.info('relay: $serverError');
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    unawaited(_accepting?.cancel());
    unawaited(_fromPipe?.cancel());
    unawaited(_fromSocket?.cancel());
    _socket?.destroy();
    try {
      await _server.close();
    } catch (_) {}
    try {
      await _pipe.close();
    } catch (_) {}
  }
}

/// [KanalRelay] through İleti's mailbox on the support server (IletiPosta):
/// the same box, key and pairing key İleti uses over the internet.
class PostaKanalRelay implements KanalRelay {
  PostaKanalRelay(this.posta);

  final IletiPosta posta;

  /// Who is online, by device (İleti's `durum`, every 30 s).
  Map<String, (bool, DateTime?)> presence = const {};

  @override
  bool get enabled => posta.enabled;

  @override
  bool canReach(String id) => posta.canReach(id);

  @override
  bool online(String id) => presence[id]?.$1 ?? false;

  @override
  Future<KanalPipe> open(String id) async {
    final stream = await posta.openKanal(id);
    return KanalPipe(input: stream.output, write: stream.write, close: stream.close);
  }
}
