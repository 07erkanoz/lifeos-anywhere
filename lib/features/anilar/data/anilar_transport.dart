import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import 'package:anyware/core/logger.dart';
import 'package:anyware/core/tls/peer_tls.dart';
import 'package:anyware/features/anilar/data/anilar_engine.dart';
import 'package:anyware/features/anilar/domain/anilar_models.dart';
import 'package:anyware/features/discovery/domain/device.dart';
import 'package:anyware/features/pairing/data/trust_store.dart';

final _log = AppLogger('AnilarTransport');

/// The run was cancelled while a request was in flight.
class AnilarCancelledException implements Exception {
  const AnilarCancelledException();
  @override
  String toString() => 'cancelled';
}

/// Talks to a LifeOS computer's Anılar endpoints over the same channel as
/// every other request: TLS with the pinned certificate (PeerTls) and the
/// pair token in `X-AnyWhere-Token`.
///
/// Uploads do not go through FileSender: a backup must not show up as a
/// transfer, one per photo, in the Transfers screen.
class HttpAnilarTransport extends AnilarTransport {
  HttpAnilarTransport({
    required this.target,
    required this.localDevice,
    required this.trustStore,
    HttpClient? client,
  }) : _client = client ??
            (PeerTls.instance.httpClient()
              ..connectionTimeout = const Duration(seconds: 15)
              ..idleTimeout = const Duration(seconds: 30));

  /// The computer, as discovery last saw it (address, port, capabilities).
  final Device target;
  final Device localDevice;
  final TrustStore? trustStore;
  final HttpClient _client;

  static const int _maxAttempts = 3;
  static const Duration _baseRetryDelay = Duration(seconds: 2);
  static const Duration _responseTimeout = Duration(minutes: 5);

  HttpClientRequest? _active;
  bool _cancelled = false;

  Map<String, String> get _auth => trustStore?.authHeaders(target.id) ?? const {};

  @override
  void cancel() {
    _cancelled = true;
    final request = _active;
    _active = null;
    if (request != null) {
      unawaited(request.done.then<void>((_) {}, onError: (Object _, StackTrace _) {}));
      try {
        request.abort();
      } catch (_) {}
    }
  }

  void close() => _client.close(force: true);

  void _checkCancelled() {
    if (_cancelled) throw const AnilarCancelledException();
  }

  // ── /api/anilar/have ──────────────────────────────────────────────────

  @override
  Future<Set<String>> missing(List<BackupItem> items) async {
    final (status, body) = await _postJson(
      '/api/anilar/have',
      {
        'senderDeviceId': localDevice.id,
        'items': [for (final item in items) item.toHaveJson()],
      },
      timeout: const Duration(seconds: 60),
    );
    if (status == 403) throw AnilarNotPairedException('${target.name}: 403 $body');
    if (status != 200) throw HttpException('/api/anilar/have: HTTP $status $body');
    final json = jsonDecode(body);
    final list = json is Map ? json['missing'] : null;
    if (list is! List) throw const FormatException('/api/anilar/have: no "missing"');
    return {for (final id in list) '$id'};
  }

  // ── /api/send-request + /api/upload ───────────────────────────────────

  @override
  Future<SendOutcome> send(
    BackupItem item,
    OpenedItem opened, {
    PendingUpload? resume,
    void Function(PendingUpload accepted)? onAccepted,
    void Function(int sent, int total)? onBytes,
  }) async {
    _checkCancelled();
    final file = opened.file;
    final size = await file.length();
    final earlier = resume != null &&
            resume.size == size &&
            resume.modifiedAt == item.modifiedAt &&
            resume.transferId.isNotEmpty
        ? resume
        : null;

    PendingUpload? accepted;
    var offset = 0;
    if (earlier != null) {
      // the computer may still hold the part it got last time
      final status = await _status(earlier.transferId);
      if (status != null) {
        if (status.completed) return SendOutcome.completed;
        accepted = earlier;
        offset = status.offset.clamp(0, size);
      }
    }

    if (accepted == null) {
      final hash = earlier != null && earlier.sha256.isNotEmpty ? earlier.sha256 : await _hash(file);
      _checkCancelled();
      final lat = opened.latitude;
      final lon = opened.longitude;
      final hasLocation = lat != null && lon != null && !(lat == 0 && lon == 0);
      final (status, body) = await _postJson(
        '/api/send-request',
        {
          'fileName': _cleanName(item.name),
          'fileSize': size,
          'senderId': localDevice.id,
          'senderName': localDevice.name,
          'senderIp': localDevice.ip,
          'senderPort': localDevice.port,
          'senderPlatform': localDevice.platform,
          'senderVersion': localDevice.version,
          'sha256': hash,
          'purpose': kAnilarPurpose,
          'takenAt': item.takenAt,
          'assetId': item.id,
          if (hasLocation) 'latitude': lat,
          if (hasLocation) 'longitude': lon,
          if (item.relativePath != null && item.relativePath!.isNotEmpty)
            'relativePath': item.relativePath,
        },
        timeout: const Duration(seconds: 90),
      );
      if (status == 403) throw AnilarNotPairedException('${target.name}: 403 $body');
      if (status >= 400 && status < 500) {
        throw AnilarItemException('/api/send-request: HTTP $status $body');
      }
      if (status != 200) throw HttpException('/api/send-request: HTTP $status $body');
      final reply = jsonDecode(body);
      if (reply is! Map) throw const FormatException('/api/send-request: not an object');
      if (reply['accepted'] != true) {
        throw AnilarRefusedException('${reply['reason'] ?? reply['error'] ?? 'not accepted'}');
      }
      if (reply['exists'] == true) return SendOutcome.exists;
      final transferId = '${reply['transferId'] ?? ''}';
      if (transferId.isEmpty) {
        throw const AnilarItemException('/api/send-request: no transferId');
      }
      accepted = PendingUpload(
        transferId: transferId,
        sha256: hash,
        size: size,
        modifiedAt: item.modifiedAt,
      );
      onAccepted?.call(accepted);
    }

    Object? lastError;
    for (var attempt = 1; attempt <= _maxAttempts; attempt++) {
      _checkCancelled();
      if (attempt > 1) {
        await Future<void>.delayed(_baseRetryDelay * (1 << (attempt - 2)));
        _checkCancelled();
        final status = await _status(accepted.transferId);
        if (status == null) {
          throw const AnilarItemException('the computer forgot the transfer');
        }
        if (status.completed) return SendOutcome.completed;
        offset = status.offset.clamp(0, size);
      }
      try {
        await _upload(accepted.transferId, file, size, offset, onBytes);
        return SendOutcome.completed;
      } on AnilarItemException {
        rethrow;
      } on AnilarNotPairedException {
        rethrow;
      } on AnilarCancelledException {
        rethrow;
      } catch (e) {
        if (_cancelled) throw const AnilarCancelledException();
        lastError = e;
        _log.warning('Upload of ${item.name} failed (attempt $attempt): $e');
      }
    }
    throw lastError ?? const HttpException('upload failed');
  }

  Future<void> _upload(
    String transferId,
    File file,
    int size,
    int offset,
    void Function(int sent, int total)? onBytes,
  ) async {
    final request = await _client.postUrl(
      PeerTls.instance.uri(target, '/api/upload/$transferId'),
    );
    _active = request;
    try {
      request.headers
        ..contentType = ContentType.binary
        ..contentLength = size - offset;
      _auth.forEach(request.headers.set);
      if (offset > 0) request.headers.set('X-Offset', '$offset');
      var sent = offset;
      await for (final chunk in file.openRead(offset)) {
        if (_cancelled) throw const AnilarCancelledException();
        request.add(chunk);
        sent += chunk.length;
        onBytes?.call(sent, size);
      }
      final response = await request.close().timeout(_responseTimeout);
      final body = await response.transform(utf8.decoder).join();
      if (response.statusCode == 200) return;
      if (response.statusCode == 403) {
        throw AnilarNotPairedException('${target.name}: 403 $body');
      }
      if (response.statusCode >= 400 && response.statusCode < 500) {
        throw AnilarItemException('/api/upload: HTTP ${response.statusCode} $body');
      }
      throw HttpException('/api/upload: HTTP ${response.statusCode} $body');
    } catch (e) {
      if (_cancelled) throw const AnilarCancelledException();
      rethrow;
    } finally {
      if (identical(_active, request)) _active = null;
    }
  }

  /// `GET /api/status/<id>`: how far the computer got, or `null` when it
  /// does not know the transfer (or cannot be asked).
  Future<({bool completed, int offset})?> _status(String transferId) async {
    try {
      final request = await _client.getUrl(
        PeerTls.instance.uri(target, '/api/status/$transferId'),
      );
      _auth.forEach(request.headers.set);
      final response = await request.close().timeout(const Duration(seconds: 15));
      final body = await response.transform(utf8.decoder).join();
      if (response.statusCode != 200) return null;
      final json = jsonDecode(body);
      if (json is! Map) return null;
      if (json['status'] == 'completed') return (completed: true, offset: 0);
      final temp = (json['tempFileSize'] as num?)?.toInt() ?? 0;
      final received = (json['bytesReceived'] as num?)?.toInt() ?? 0;
      // the smaller of the two, as FileSender does
      final offset = temp > 0 && received > 0
          ? (temp < received ? temp : received)
          : (temp > 0 ? temp : received);
      return (completed: false, offset: offset);
    } catch (e) {
      _log.debug('status of $transferId: $e');
      return null;
    }
  }

  Future<(int, String)> _postJson(
    String path,
    Map<String, dynamic> body, {
    required Duration timeout,
  }) async {
    _checkCancelled();
    final payload = utf8.encode(jsonEncode(body));
    final request = await _client.postUrl(PeerTls.instance.uri(target, path));
    _active = request;
    try {
      request.headers.contentType = ContentType.json;
      _auth.forEach(request.headers.set);
      request.contentLength = payload.length;
      request.add(payload);
      final response = await request.close().timeout(timeout);
      final text = await response.transform(utf8.decoder).join().timeout(timeout);
      return (response.statusCode, text);
    } catch (e) {
      if (_cancelled) throw const AnilarCancelledException();
      rethrow;
    } finally {
      if (identical(_active, request)) _active = null;
    }
  }

  Future<String> _hash(File file) async {
    final out = _DigestSink();
    final input = sha256.startChunkedConversion(out);
    await for (final chunk in file.openRead()) {
      if (_cancelled) throw const AnilarCancelledException();
      input.add(chunk);
    }
    input.close();
    return out.value.toString();
  }

  /// A plain file name: the computer files it under Pictures/YYYY/MM.
  static String _cleanName(String name) {
    final base = name.split(RegExp(r'[/\\]')).last.trim();
    return base.isEmpty ? 'photo' : base;
  }
}

class _DigestSink implements Sink<Digest> {
  late Digest value;
  @override
  void add(Digest data) => value = data;
  @override
  void close() {}
}
