import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anyware/features/kanal/data/kanal_uzak.dart';

/// The support server for tests: `open` gives a byte stream straight to the
/// fake computer's TLS port (the server only passes bytes on), or the
/// server's JSON error.
class FakeRelay implements KanalRelay {
  FakeRelay(this.port);

  /// The fake computer's port (its TLS listens there).
  int port;

  @override
  bool enabled = true;
  final Set<String> reachable = {'pc'};
  final Set<String> up = {'pc'};

  /// Instead of the computer's bytes, the server answers this `hata`.
  String? serverError;

  int opens = 0;
  int closes = 0;
  final List<Socket> _open = [];

  int get openStreams => _open.length;

  @override
  bool canReach(String id) => reachable.contains(id);

  @override
  bool online(String id) => up.contains(id);

  @override
  Future<KanalPipe> open(String id) async {
    opens++;
    final error = serverError;
    if (error != null) {
      final out = StreamController<List<int>>();
      out.add(utf8.encode('${jsonEncode({'hata': error})}\n'));
      unawaited(out.close());
      return KanalPipe(input: out.stream, write: (_) {}, close: () async => closes++);
    }
    final socket = await Socket.connect(InternetAddress.loopbackIPv4, port);
    _open.add(socket);
    var closed = false;
    return KanalPipe(
      input: socket,
      write: (Uint8List bytes) => socket.add(bytes),
      close: () async {
        if (closed) return;
        closed = true;
        closes++;
        _open.remove(socket);
        socket.destroy();
      },
    );
  }
}
