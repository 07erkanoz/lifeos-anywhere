import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:anyware/features/anilar/data/anilar_engine.dart';
import 'package:anyware/features/anilar/data/anilar_store.dart';
import 'package:anyware/features/anilar/domain/anilar_models.dart';

/// The phone's library: items newest first, each with a small file.
class FakeMedia extends BackupMedia {
  FakeMedia(this.dir, this.items);

  final Directory dir;
  List<BackupItem> items;
  final Set<String> unreadable = {};
  final List<String> released = [];

  @override
  Future<List<BackupItem>> list({required bool includeVideos}) async =>
      [for (final i in items) if (includeVideos || !i.isVideo) i];

  @override
  Future<List<BackupItem>> describe(List<BackupItem> batch) async =>
      [for (final i in batch) i.copyWith(size: 10 + i.id.length)];

  @override
  Future<OpenedItem?> open(BackupItem item) async {
    if (unreadable.contains(item.id)) return null;
    final file = File('${dir.path}/${item.id}.jpg')..writeAsBytesSync(List.filled(10 + item.id.length, 7));
    return OpenedItem(file);
  }

  @override
  Future<void> release(BackupItem item, OpenedItem opened) async => released.add(item.id);
}

/// The computer: has [onComputer]; answers sends from [outcomes].
class FakeTransport extends AnilarTransport {
  final Set<String> onComputer = {};
  final List<List<String>> haveCalls = [];
  final List<String> sent = [];
  final Map<String, PendingUpload?> resumes = {};

  /// Per item id: what send does (default: completed).
  final Map<String, Object> outcomes = {};
  Object? haveError;
  void Function(String id)? beforeSend;

  @override
  Future<Set<String>> missing(List<BackupItem> items) async {
    if (haveError != null) throw haveError!;
    expect(items.length, lessThanOrEqualTo(200));
    for (final i in items) {
      expect(i.size, greaterThan(0), reason: 'sizes are filled in before /have');
    }
    haveCalls.add([for (final i in items) i.id]);
    return {for (final i in items) if (!onComputer.contains(i.id)) i.id};
  }

  @override
  Future<SendOutcome> send(
    BackupItem item,
    OpenedItem opened, {
    PendingUpload? resume,
    void Function(PendingUpload accepted)? onAccepted,
    void Function(int sent, int total)? onBytes,
  }) async {
    beforeSend?.call(item.id);
    resumes[item.id] = resume;
    final outcome = outcomes[item.id] ?? SendOutcome.completed;
    if (outcome is SendOutcome) {
      if (outcome == SendOutcome.completed) {
        onAccepted?.call(PendingUpload(
          transferId: 't-${item.id}',
          sha256: 'h',
          size: item.size,
          modifiedAt: item.modifiedAt,
        ));
      }
      sent.add(item.id);
      onComputer.add(item.id);
      return outcome;
    }
    if (outcome is _AcceptThenFail) {
      onAccepted?.call(PendingUpload(
        transferId: 't-${item.id}',
        sha256: 'h',
        size: item.size,
        modifiedAt: item.modifiedAt,
      ));
      throw const SocketException('connection reset');
    }
    throw outcome;
  }
}

class _AcceptThenFail {
  const _AcceptThenFail();
}

BackupItem item(String id, {int taken = 1000, int modified = 1000, bool video = false}) =>
    BackupItem(id: id, name: '$id.jpg', takenAt: taken, modifiedAt: modified, isVideo: video);

void main() {
  late Directory dir;
  late AnilarStore store;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('anilar_test_');
    store = AnilarStore(File('${dir.path}/anilar.json'));
  });

  tearDown(() => dir.deleteSync(recursive: true));

  AnilarEngine engine(FakeMedia media, FakeTransport transport) =>
      AnilarEngine(media: media, transport: transport, store: store, saveEvery: Duration.zero);

  test('batches of at most 200', () {
    final items = [for (var i = 0; i < 450; i++) item('a$i')];
    final batches = AnilarEngine.batches(items, 200);
    expect(batches.map((b) => b.length), [200, 200, 50]);
    expect(batches.expand((b) => b).map((i) => i.id), items.map((i) => i.id));
    expect(AnilarEngine.batches(const [], 200), isEmpty);
  });

  test('pending: never backed up, or changed since', () {
    store.markDone('pc', item('a', modified: 5));
    store.markDone('pc', item('b', modified: 5));
    final todo = AnilarEngine.pending(store, 'pc', [
      item('a', modified: 5), // same: done
      item('b', modified: 9), // edited since
      item('c'), // new
    ]);
    expect(todo.map((i) => i.id), ['b', 'c']);
    // another computer has nothing yet
    expect(AnilarEngine.pending(store, 'other', [item('a', modified: 5)]).length, 1);
  });

  test('marks what the computer has, sends what it lacks', () async {
    final media = FakeMedia(dir, [item('e'), item('d'), item('c'), item('b'), item('a')]);
    final transport = FakeTransport()
      ..onComputer.addAll({'a', 'c', 'e'})
      ..outcomes['b'] = SendOutcome.exists;
    final progress = <BackupProgress>[];

    final result = await engine(media, transport).run(
      targetId: 'pc',
      includeVideos: true,
      onProgress: progress.add,
    );

    expect(result.finished, isTrue);
    expect(result.total, 5);
    expect(result.sent, 1); // d
    expect(result.alreadyThere, 4); // a, c, e from /have; b "exists"
    expect(transport.haveCalls, [
      ['e', 'd', 'c', 'b', 'a'],
    ]);
    expect(transport.sent, ['d', 'b']); // newest first
    for (final id in ['a', 'b', 'c', 'd', 'e']) {
      expect(store.needsBackup('pc', item(id)), isFalse, reason: id);
    }
    expect(store.target('pc').pending, isEmpty);
    expect(store.target('pc').lastComplete, greaterThan(0));
    expect(media.released, ['d', 'b']);
    expect(progress.last.done, 5);
    expect(progress.last.total, 5);
    expect(progress.any((p) => p.current == 'd.jpg'), isTrue);

    // kept across restarts
    final again = AnilarStore(File('${dir.path}/anilar.json'));
    expect(again.target('pc').done.length, 5);
  });

  test('asks /have in batches of 200', () async {
    final media = FakeMedia(dir, [for (var i = 0; i < 450; i++) item('p$i')]);
    final transport = FakeTransport()..onComputer.addAll({for (var i = 0; i < 450; i++) 'p$i'});

    final result = await engine(media, transport).run(targetId: 'pc', includeVideos: true);

    expect(result.finished, isTrue);
    expect(transport.haveCalls.map((c) => c.length), [200, 200, 50]);
    expect(transport.sent, isEmpty);
    expect(store.target('pc').done.length, 450);
  });

  test('a second run asks nothing; an edited photo goes again', () async {
    final media = FakeMedia(dir, [item('b'), item('a')]);
    final transport = FakeTransport();
    await engine(media, transport).run(targetId: 'pc', includeVideos: true);
    expect(transport.sent, ['b', 'a']);

    transport.haveCalls.clear();
    transport.sent.clear();
    final quiet = await engine(media, transport).run(targetId: 'pc', includeVideos: true);
    expect(quiet.total, 0);
    expect(transport.haveCalls, isEmpty);

    // "a" was edited: newer modification time, different bytes
    media.items = [item('b'), item('a', modified: 2000)];
    transport.onComputer.remove('a');
    final edited = await engine(media, transport).run(targetId: 'pc', includeVideos: true);
    expect(edited.total, 1);
    expect(transport.haveCalls, [
      ['a'],
    ]);
    expect(transport.sent, ['a']);
    expect(store.target('pc').done['a'], 2000);
  });

  test('videos are left out when not wanted', () async {
    final media = FakeMedia(dir, [item('v', video: true), item('p')]);
    final transport = FakeTransport();
    await engine(media, transport).run(targetId: 'pc', includeVideos: false);
    expect(transport.sent, ['p']);
    expect(store.needsBackup('pc', item('v', video: true)), isTrue);
  });

  test('a network failure stops the run; the next one resumes the upload', () async {
    final media = FakeMedia(dir, [item('c'), item('b'), item('a')]);
    final transport = FakeTransport()..outcomes['b'] = const _AcceptThenFail();

    final first = await engine(media, transport).run(targetId: 'pc', includeVideos: true);

    expect(first.stop, BackupStop.error);
    expect(transport.sent, ['c']); // "a" never tried
    expect(store.needsBackup('pc', item('c')), isFalse);
    expect(store.needsBackup('pc', item('b')), isTrue);
    expect(store.target('pc').pending['b']?.transferId, 't-b');
    expect(store.target('pc').lastError, contains('connection reset'));

    transport.outcomes.remove('b');
    transport.haveCalls.clear();
    final second = await engine(media, transport).run(targetId: 'pc', includeVideos: true);

    expect(second.finished, isTrue);
    expect(transport.haveCalls, [
      ['b', 'a'],
    ]);
    expect(transport.resumes['b']?.transferId, 't-b');
    expect(transport.resumes['a'], isNull);
    expect(store.target('pc').pending, isEmpty);
  });

  test('a pending upload of an older version is not resumed', () async {
    final media = FakeMedia(dir, [item('a', modified: 2000)]);
    store.target('pc').pending['a'] =
        const PendingUpload(transferId: 'old', sha256: 'x', size: 11, modifiedAt: 1000);
    final transport = FakeTransport();
    await engine(media, transport).run(targetId: 'pc', includeVideos: true);
    expect(transport.resumes['a'], isNull);
  });

  test('an item the computer refuses or that cannot be read is skipped', () async {
    final media = FakeMedia(dir, [item('c'), item('b'), item('a')])..unreadable.add('a');
    final transport = FakeTransport()..outcomes['c'] = const AnilarItemException('HTTP 400');

    final result = await engine(media, transport).run(targetId: 'pc', includeVideos: true);

    expect(result.finished, isTrue);
    expect(result.failed, 2);
    expect(result.sent, 1);
    expect(transport.sent, ['b']);
    expect(store.needsBackup('pc', item('a')), isTrue);
    expect(store.needsBackup('pc', item('c')), isTrue);
    expect(store.target('pc').lastFailed, 2);
  });

  test('not paired (403 on /have) stops before sending', () async {
    final media = FakeMedia(dir, [item('a')]);
    final transport = FakeTransport()..haveError = const AnilarNotPairedException();
    final result = await engine(media, transport).run(targetId: 'pc', includeVideos: true);
    expect(result.stop, BackupStop.notPaired);
    expect(transport.sent, isEmpty);
    expect(store.needsBackup('pc', item('a')), isTrue);
  });

  test('a refused backup stops the run', () async {
    final media = FakeMedia(dir, [item('b'), item('a')]);
    final transport = FakeTransport()..outcomes['b'] = const AnilarRefusedException('disk full');
    final result = await engine(media, transport).run(targetId: 'pc', includeVideos: true);
    expect(result.stop, BackupStop.refused);
    expect(transport.sent, isEmpty);
  });

  test('cancelling stops between items', () async {
    final media = FakeMedia(dir, [item('c'), item('b'), item('a')]);
    final cancel = BackupCancel();
    final transport = FakeTransport()..beforeSend = (id) {
      if (id == 'b') cancel.cancel();
    };
    final result = await engine(media, transport).run(
      targetId: 'pc',
      includeVideos: true,
      cancel: cancel,
    );
    expect(result.stop, BackupStop.cancelled);
    expect(transport.sent, ['c', 'b']); // "b" was already on its way
    expect(store.needsBackup('pc', item('a')), isTrue);
  });

  test('settings survive a restart', () {
    store.settings = const AnilarSettings(
      enabled: true,
      targetId: 'pc',
      targetName: 'Masaüstü',
      includeVideos: false,
      onlyWhileCharging: true,
    );
    final again = AnilarStore(File('${dir.path}/anilar.json')).settings;
    expect(again.enabled, isTrue);
    expect(again.targetId, 'pc');
    expect(again.targetName, 'Masaüstü');
    expect(again.includeVideos, isFalse);
    expect(again.onlyWhileCharging, isTrue);
  });

  test('a Live Photo video item names the photo it belongs to', () {
    expect(item('ABC/L0/001$kLiveVideoSuffix').liveOf, 'ABC/L0/001');
    expect(item('ABC/L0/001').liveOf, isNull);
  });
}
