import 'dart:async';
import 'dart:io';

import 'package:anyware/core/logger.dart';
import 'package:anyware/features/anilar/data/anilar_store.dart';
import 'package:anyware/features/anilar/domain/anilar_models.dart';

final _log = AppLogger('Anilar');

/// A file opened for sending, with what the platform knows of where it was
/// taken.
class OpenedItem {
  const OpenedItem(this.file, {this.latitude, this.longitude});
  final File file;
  final double? latitude;
  final double? longitude;
}

/// The phone's photo library (photo_manager on Android and iOS; a fake in
/// tests).
abstract class BackupMedia {
  /// Every photo (and video, with [includeVideos]) to back up, newest first.
  /// [BackupItem.size] may be -1 here: [describe] fills it in.
  Future<List<BackupItem>> list({required bool includeVideos});

  /// [items] with their sizes (and anything else only known by asking the
  /// platform one by one); those that cannot be read are left out.
  Future<List<BackupItem>> describe(List<BackupItem> items);

  /// The original file of [item], or `null` when it cannot be read (deleted
  /// meanwhile, only in iCloud and not downloadable…).
  Future<OpenedItem?> open(BackupItem item);

  /// Done with what [open] returned (a temporary copy is removed).
  Future<void> release(BackupItem item, OpenedItem opened) async {}
}

/// The computer's side, as `docs/anilar-protokol.md` describes it.
abstract class AnilarTransport {
  /// `POST /api/anilar/have`: the ids among [items] the computer lacks.
  /// Throws [AnilarNotPairedException] on 403, anything else on failure.
  Future<Set<String>> missing(List<BackupItem> items);

  /// Sends [item] ([opened]) with `/api/send-request` + `/api/upload`.
  /// [resume] is an earlier accepted upload of it, continued from the
  /// computer's offset when it still has it. [onAccepted] is told the
  /// transfer id (and the file's hash) as soon as the computer takes it, so
  /// an interrupted upload can be resumed next run. [onBytes] reports bytes
  /// sent of the file's size.
  ///
  /// Throws [AnilarItemException] when only this item is refused (4xx),
  /// [AnilarRefusedException] when the computer refuses backups, anything
  /// else when the network or the computer fails.
  Future<SendOutcome> send(
    BackupItem item,
    OpenedItem opened, {
    PendingUpload? resume,
    void Function(PendingUpload accepted)? onAccepted,
    void Function(int sent, int total)? onBytes,
  });

  /// Aborts what is in flight (the run is being cancelled).
  void cancel() {}
}

/// Stops a run from outside (user, computer gone).
class BackupCancel {
  bool _cancelled = false;
  final List<void Function()> _listeners = [];

  bool get isCancelled => _cancelled;

  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    for (final l in List.of(_listeners)) {
      l();
    }
  }

  void onCancel(void Function() listener) => _listeners.add(listener);
}

/// One backup run to one computer: the logic, without platform or network.
///
/// 1. List the library (newest first) and keep what is not backed up to this
///    computer yet, or changed since.
/// 2. In batches of [batchSize]: ask the computer which it lacks; the others
///    are marked backed up without sending.
/// 3. Send each lacking one; `completed` or `exists` marks it backed up.
///
/// A network failure ends the run (the caller tries again later); one item
/// that cannot be read or is refused is skipped and tried again next run.
class AnilarEngine {
  AnilarEngine({
    required this.media,
    required this.transport,
    required this.store,
    this.batchSize = 200,
    this.saveEvery = const Duration(seconds: 3),
  });

  final BackupMedia media;
  final AnilarTransport transport;
  final AnilarStore store;

  /// Items per `/api/anilar/have` (the computer takes up to 200).
  final int batchSize;

  /// The state file is written at most this often while sending (and at the
  /// end): losing a few marks only costs a `/have` question next run.
  final Duration saveEvery;

  /// The items in [all] that still have to go to [targetId].
  static List<BackupItem> pending(
    AnilarStore store,
    String targetId,
    Iterable<BackupItem> all,
  ) =>
      [for (final item in all) if (store.needsBackup(targetId, item)) item];

  /// [items] cut into batches of at most [size].
  static List<List<BackupItem>> batches(List<BackupItem> items, int size) => [
        for (var i = 0; i < items.length; i += size)
          items.sublist(i, i + size > items.length ? items.length : i + size),
      ];

  Future<BackupResult> run({
    required String targetId,
    required bool includeVideos,
    BackupCancel? cancel,
    void Function(BackupProgress progress)? onProgress,
  }) async {
    cancel ??= BackupCancel();
    cancel.onCancel(transport.cancel);
    final state = store.target(targetId);
    var total = 0;
    var done = 0;
    var sent = 0;
    var already = 0;
    var failed = 0;
    var lastSave = DateTime.now();

    void progress({String? current, bool checking = false}) => onProgress?.call(
          BackupProgress(done: done, total: total, current: current, checking: checking),
        );

    void saveSoon() {
      final now = DateTime.now();
      if (now.difference(lastSave) >= saveEvery) {
        store.save();
        lastSave = now;
      }
    }

    BackupResult finish(BackupStop? stop, [String? error]) {
      state
        ..lastRun = DateTime.now().millisecondsSinceEpoch
        ..lastSent = sent
        ..lastFailed = failed
        ..lastError = error ?? '';
      if (stop == null) state.lastComplete = state.lastRun;
      store.save();
      return BackupResult(
        total: total,
        sent: sent,
        alreadyThere: already,
        failed: failed,
        stop: stop,
        error: error,
      );
    }

    progress(checking: true);
    final List<BackupItem> todo;
    try {
      todo = pending(store, targetId, await media.list(includeVideos: includeVideos));
    } catch (e) {
      _log.warning('Photo library not readable: $e');
      return finish(BackupStop.error, '$e');
    }
    total = todo.length;
    if (todo.isEmpty) return finish(null);

    for (final batch in batches(todo, batchSize)) {
      if (cancel.isCancelled) return finish(BackupStop.cancelled);
      progress(checking: true);

      final List<BackupItem> described;
      try {
        described = await media.describe(batch);
      } catch (e) {
        _log.warning('Photo library not readable: $e');
        return finish(BackupStop.error, '$e');
      }
      failed += batch.length - described.length;
      done += batch.length - described.length;
      if (described.isEmpty) continue;

      final Set<String> lacking;
      try {
        lacking = await transport.missing(described);
      } on AnilarNotPairedException catch (e) {
        return finish(BackupStop.notPaired, '$e');
      } catch (e) {
        if (cancel.isCancelled) return finish(BackupStop.cancelled);
        _log.warning('/api/anilar/have failed: $e');
        return finish(BackupStop.error, '$e');
      }

      for (final item in described) {
        if (!lacking.contains(item.id)) {
          store.markDone(targetId, item);
          already++;
          done++;
        }
      }
      store.save();
      lastSave = DateTime.now();
      progress();

      for (final item in described) {
        if (!lacking.contains(item.id)) continue;
        if (cancel.isCancelled) return finish(BackupStop.cancelled);
        progress(current: item.name);

        final opened = await _open(item);
        if (opened == null) {
          failed++;
          done++;
          continue;
        }
        try {
          final earlier = state.pending[item.id];
          final outcome = await transport.send(
            item,
            opened,
            resume: earlier != null && earlier.modifiedAt == item.modifiedAt ? earlier : null,
            onAccepted: (accepted) {
              state.pending[item.id] = accepted;
              store.save();
              lastSave = DateTime.now();
            },
          );
          store.markDone(targetId, item);
          if (outcome == SendOutcome.completed) {
            sent++;
          } else {
            already++;
          }
          done++;
          saveSoon();
          progress();
        } on AnilarItemException catch (e) {
          _log.warning('${item.name} not backed up: $e');
          state.pending.remove(item.id);
          failed++;
          done++;
        } on AnilarNotPairedException catch (e) {
          return finish(BackupStop.notPaired, '$e');
        } on AnilarRefusedException catch (e) {
          return finish(BackupStop.refused, '$e');
        } catch (e) {
          if (cancel.isCancelled) return finish(BackupStop.cancelled);
          _log.warning('Backup stopped at ${item.name}: $e');
          return finish(BackupStop.error, '$e');
        } finally {
          try {
            await media.release(item, opened);
          } catch (_) {}
        }
      }
    }
    return finish(null);
  }

  Future<OpenedItem?> _open(BackupItem item) async {
    try {
      return await media.open(item);
    } catch (e) {
      _log.warning('${item.name} not readable: $e');
      return null;
    }
  }
}
