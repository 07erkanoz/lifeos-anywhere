import 'dart:async';
import 'dart:io';

import 'package:battery_plus/battery_plus.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';

import 'package:anyware/core/background_service.dart';
import 'package:anyware/core/logger.dart';
import 'package:anyware/features/anilar/data/anilar_engine.dart';
import 'package:anyware/features/anilar/data/anilar_store.dart';
import 'package:anyware/features/anilar/data/anilar_transport.dart';
import 'package:anyware/features/anilar/data/photo_library.dart';
import 'package:anyware/features/anilar/domain/anilar_models.dart';
import 'package:anyware/features/discovery/domain/device.dart';
import 'package:anyware/features/discovery/presentation/providers.dart';
import 'package:anyware/features/pairing/data/trust_store.dart';
import 'package:anyware/features/pairing/presentation/providers.dart';
import 'package:anyware/features/settings/presentation/providers.dart';
import 'package:anyware/i18n/app_localizations.dart';

final _log = AppLogger('AnilarController');

/// The paired LifeOS computers on this network that take photo backups.
List<Device> anilarTargets(List<Device> live, TrustStore trust) => [
      for (final d in live)
        if (d.capabilities.contains(kAnilarCapability) && trust.byId(d.id) != null) d,
    ];

/// What the photo backup screen shows.
class AnilarStatus {
  const AnilarStatus({
    this.loaded = false,
    this.settings = const AnilarSettings(),
    this.running = false,
    this.progress,
    this.backedUp = 0,
    this.lastRun,
    this.lastComplete,
    this.lastSent = 0,
    this.lastFailed = 0,
    this.lastStop,
    this.lastError = '',
    this.access,
    this.waitingForCharge = false,
  });

  final bool loaded;
  final AnilarSettings settings;
  final bool running;
  final BackupProgress? progress;

  /// Photos and videos known to be on the chosen computer.
  final int backedUp;
  final DateTime? lastRun;
  final DateTime? lastComplete;
  final int lastSent;
  final int lastFailed;
  final BackupStop? lastStop;
  final String lastError;

  /// Photo library access, once asked or checked.
  final LibraryAccess? access;

  /// On, but only while charging, and not charging.
  final bool waitingForCharge;

  AnilarStatus copyWith({
    bool? loaded,
    AnilarSettings? settings,
    bool? running,
    BackupProgress? progress,
    bool clearProgress = false,
    int? backedUp,
    DateTime? lastRun,
    DateTime? lastComplete,
    int? lastSent,
    int? lastFailed,
    BackupStop? lastStop,
    bool clearStop = false,
    String? lastError,
    LibraryAccess? access,
    bool? waitingForCharge,
  }) =>
      AnilarStatus(
        loaded: loaded ?? this.loaded,
        settings: settings ?? this.settings,
        running: running ?? this.running,
        progress: clearProgress ? null : (progress ?? this.progress),
        backedUp: backedUp ?? this.backedUp,
        lastRun: lastRun ?? this.lastRun,
        lastComplete: lastComplete ?? this.lastComplete,
        lastSent: lastSent ?? this.lastSent,
        lastFailed: lastFailed ?? this.lastFailed,
        lastStop: clearStop ? null : (lastStop ?? this.lastStop),
        lastError: lastError ?? this.lastError,
        access: access ?? this.access,
        waitingForCharge: waitingForCharge ?? this.waitingForCharge,
      );
}

/// Runs photo backups to the chosen LifeOS computer (Android and iOS only):
///
/// * when it is seen on the network, when the app comes to the foreground,
///   and shortly after new photos are taken (while the app runs; on Android
///   also in the background while "stay reachable" keeps discovery alive);
/// * one run at a time, automatic runs at most once a minute;
/// * a failed run is tried again after 1, 2, 4… up to 60 minutes; a computer
///   that leaves stops the run, which continues when it is back.
class AnilarController extends StateNotifier<AnilarStatus> {
  AnilarController(this._ref) : super(const AnilarStatus()) {
    if (photoBackupSupported) unawaited(_init());
  }

  final Ref _ref;
  AnilarStore? _store;
  BackupCancel? _cancel;
  bool _cancelledBecauseGone = false;
  bool _running = false;
  bool _changedDuringRun = false;
  bool _targetPresent = false;
  bool _watching = false;
  int _failures = 0;
  DateTime _lastAutoRun = DateTime.fromMillisecondsSinceEpoch(0);
  Timer? _retryTimer;
  Timer? _laterTimer;
  final Battery _battery = Battery();
  StreamSubscription<BatteryState>? _batterySub;
  BatteryState? _batteryState;
  DateTime _lastNotif = DateTime.fromMillisecondsSinceEpoch(0);

  static const Duration _minAutoInterval = Duration(minutes: 1);
  static const Duration _afterChange = Duration(seconds: 20);
  static const Duration _maxBackoff = Duration(minutes: 60);

  AnilarSettings get settings => _store?.settings ?? const AnilarSettings();

  String get _locale => _ref.read(settingsProvider).locale;

  Future<void> _init() async {
    try {
      final support = await getApplicationSupportDirectory();
      _store = AnilarStore(File('${support.path}${Platform.pathSeparator}anilar.json'));
    } catch (e) {
      _log.warning('No place for anilar.json: $e');
      return;
    }
    if (!mounted) return;
    _refresh(loaded: true);
    _ref.listen<AsyncValue<List<Device>>>(devicesProvider, (_, next) {
      _onDevices(next.valueOrNull ?? const []);
    }, fireImmediately: true);
    await _applySettings();
    if (settings.enabled) {
      state = state.copyWith(access: await PhotoLibrary.access());
    }
  }

  @override
  void dispose() {
    _retryTimer?.cancel();
    _laterTimer?.cancel();
    _cancel?.cancel();
    unawaited(_batterySub?.cancel());
    if (_watching) unawaited(PhotoLibrary.unwatch(_onLibraryChanged));
    super.dispose();
  }

  /// Updates [state] from the store.
  void _refresh({bool? loaded}) {
    final store = _store;
    if (store == null || !mounted) return;
    final s = store.settings;
    final t = s.targetId == null ? null : store.target(s.targetId!);
    DateTime? at(int ms) => ms <= 0 ? null : DateTime.fromMillisecondsSinceEpoch(ms);
    state = state.copyWith(
      loaded: loaded,
      settings: s,
      backedUp: t?.done.length ?? 0,
      lastRun: at(t?.lastRun ?? 0),
      lastComplete: at(t?.lastComplete ?? 0),
      lastSent: t?.lastSent ?? 0,
      lastFailed: t?.lastFailed ?? 0,
      lastError: t?.lastError ?? '',
    );
  }

  /// Library change notifications and the charger only while backups are on.
  Future<void> _applySettings() async {
    final s = settings;
    if (s.enabled && !_watching) {
      _watching = true;
      await PhotoLibrary.watch(_onLibraryChanged);
    } else if (!s.enabled && _watching) {
      _watching = false;
      await PhotoLibrary.unwatch(_onLibraryChanged);
    }
    if (s.enabled && s.onlyWhileCharging && _batterySub == null) {
      try {
        _batteryState = await _battery.batteryState;
      } catch (_) {}
      _batterySub = _battery.onBatteryStateChanged.listen(_onBattery, onError: (Object _) {});
    } else if (!(s.enabled && s.onlyWhileCharging) && _batterySub != null) {
      await _batterySub?.cancel();
      _batterySub = null;
      if (state.waitingForCharge) state = state.copyWith(waitingForCharge: false);
    }
  }

  // ── what starts a run ─────────────────────────────────────────────────

  Device? _liveTarget([List<Device>? live]) {
    final id = settings.targetId;
    if (id == null) return null;
    final devices = live ?? _ref.read(devicesProvider).valueOrNull ?? const <Device>[];
    for (final d in anilarTargets(devices, _ref.read(trustStoreProvider))) {
      if (d.id == id) return d;
    }
    return null;
  }

  void _onDevices(List<Device> live) {
    final present = _liveTarget(live) != null;
    final was = _targetPresent;
    _targetPresent = present;
    if (present && !was) {
      // back on the network: whatever failed before may work now
      _retryTimer?.cancel();
      _failures = 0;
      unawaited(trigger());
    } else if (!present && was && _running) {
      _log.info('Target left the network: backup paused');
      _cancelledBecauseGone = true;
      _cancel?.cancel();
    }
  }

  void _onLibraryChanged() {
    if (!settings.enabled) return;
    if (_running) {
      _changedDuringRun = true;
      return;
    }
    _later(_afterChange);
  }

  void _onBattery(BatteryState battery) {
    _batteryState = battery;
    if (_charging) {
      if (state.waitingForCharge) unawaited(trigger());
    } else if (_running && settings.onlyWhileCharging && !_manualRun) {
      _cancel?.cancel();
    }
  }

  bool get _charging =>
      _batteryState == BatteryState.charging ||
      _batteryState == BatteryState.full ||
      _batteryState == BatteryState.connectedNotCharging;

  bool _manualRun = false;

  /// Runs once [delay] has passed (replacing an earlier wait).
  void _later(Duration delay) {
    _laterTimer?.cancel();
    _laterTimer = Timer(delay, () => unawaited(trigger()));
  }

  /// The app came to the foreground.
  void resumed() {
    if (!photoBackupSupported || !settings.enabled) return;
    unawaited(trigger());
  }

  /// Starts a run if one is due and possible. [manual]: "Back up now" (runs
  /// even while backups are off, not charging, or soon after the last run).
  Future<void> trigger({bool manual = false}) async {
    final store = _store;
    if (store == null || _running || !mounted) return;
    final s = store.settings;
    if (!manual && !s.enabled) return;
    if (s.targetId == null) return;
    final device = _liveTarget();
    if (device == null) return;
    if (!manual) {
      final since = DateTime.now().difference(_lastAutoRun);
      if (since < _minAutoInterval) {
        _later(_minAutoInterval - since);
        return;
      }
      if (_retryTimer?.isActive ?? false) return; // backing off
      if (s.onlyWhileCharging && !_charging) {
        state = state.copyWith(waitingForCharge: true);
        return;
      }
    }
    state = state.copyWith(waitingForCharge: false);
    final access = manual ? await PhotoLibrary.requestAccess() : await PhotoLibrary.access();
    if (!mounted) return;
    state = state.copyWith(access: access);
    if (access == LibraryAccess.denied || _running) return;
    await _run(store, device, s, manual: manual);
  }

  /// Stops the running backup (it continues on the next trigger).
  void stop() {
    _laterTimer?.cancel();
    _cancel?.cancel();
  }

  Future<void> _run(AnilarStore store, Device device, AnilarSettings s, {required bool manual}) async {
    _running = true;
    _manualRun = manual;
    _changedDuringRun = false;
    _cancelledBecauseGone = false;
    final cancel = _cancel = BackupCancel();
    state = state.copyWith(running: true, progress: const BackupProgress(checking: true), clearStop: true);

    HttpAnilarTransport? transport;
    final media = PhotoLibrary();
    var notifying = false;
    final bg = BackgroundTransferService.instance;
    BackupResult result;
    try {
      final local = await _ref.read(localDeviceProvider.future);
      transport = HttpAnilarTransport(
        target: device,
        localDevice: local,
        trustStore: _ref.read(trustStoreProvider),
      );
      final engine = AnilarEngine(media: media, transport: transport, store: store);
      result = await engine.run(
        targetId: device.id,
        includeVideos: s.includeVideos,
        cancel: cancel,
        onProgress: (p) {
          if (!mounted) return;
          state = state.copyWith(progress: p);
          // the notification (and on Android the foreground service that
          // keeps the upload alive) only once something is really sent
          if (p.current != null && !notifying) {
            notifying = true;
            unawaited(bg.onTransferStarted(
              title: AppLocalizations.get('anilarNotifTitle', _locale),
              text: '${p.done} / ${p.total}',
            ));
          }
          if (notifying && DateTime.now().difference(_lastNotif) > const Duration(seconds: 1)) {
            _lastNotif = DateTime.now();
            unawaited(bg.updateProgress(
              title: AppLocalizations.get('anilarNotifTitle', _locale),
              text: '${p.done} / ${p.total}',
            ));
          }
        },
      );
    } catch (e) {
      _log.warning('Backup run failed: $e');
      result = BackupResult(stop: BackupStop.error, error: '$e');
    } finally {
      transport?.close();
      unawaited(media.finish());
      if (notifying) unawaited(bg.onTransferFinished());
      _running = false;
      _manualRun = false;
      _cancel = null;
      _lastAutoRun = DateTime.now();
    }

    _log.info(
      'Backup to ${device.name}: ${result.sent} sent, ${result.alreadyThere} already there, '
      '${result.failed} failed of ${result.total}; stop=${result.stop} ${result.error ?? ''}',
    );
    if (!mounted) return;
    _refresh();
    state = state.copyWith(
      running: false,
      clearProgress: true,
      lastStop: result.stop,
      clearStop: result.stop == null,
    );

    switch (result.stop) {
      case null:
        _failures = 0;
      case BackupStop.cancelled:
        // left the network: it goes on when the computer is seen again
        if (_cancelledBecauseGone) return;
      case BackupStop.error:
      case BackupStop.notPaired:
      case BackupStop.refused:
        _failures++;
        final minutes = result.stop == BackupStop.error ? 1 << (_failures - 1).clamp(0, 6) : 60;
        final wait = Duration(minutes: minutes) > _maxBackoff ? _maxBackoff : Duration(minutes: minutes);
        _retryTimer?.cancel();
        _retryTimer = Timer(wait, () => unawaited(trigger()));
        return;
    }
    // photos taken while it ran
    if (_changedDuringRun && settings.enabled) _later(_afterChange);
  }

  // ── settings ──────────────────────────────────────────────────────────

  Future<void> _update(AnilarSettings next) async {
    final store = _store;
    if (store == null) return;
    store.settings = next;
    _refresh();
    await _applySettings();
  }

  Future<void> setEnabled(bool on) async {
    if (on) {
      final access = await PhotoLibrary.requestAccess();
      if (!mounted) return;
      state = state.copyWith(access: access);
      if (access == LibraryAccess.denied) return;
    }
    await _update(settings.copyWith(enabled: on));
    if (on) {
      _lastAutoRun = DateTime.fromMillisecondsSinceEpoch(0);
      unawaited(trigger());
    } else {
      stop();
    }
  }

  Future<void> setTarget(Device device) async {
    if (device.id == settings.targetId) return;
    stop();
    await _update(settings.copyWith(targetId: device.id, targetName: device.name));
    _targetPresent = _liveTarget() != null;
    _failures = 0;
    _retryTimer?.cancel();
    _lastAutoRun = DateTime.fromMillisecondsSinceEpoch(0);
    unawaited(trigger());
  }

  Future<void> setIncludeVideos(bool on) =>
      _update(settings.copyWith(includeVideos: on));

  Future<void> setOnlyWhileCharging(bool on) async {
    await _update(settings.copyWith(onlyWhileCharging: on));
    if (!on) unawaited(trigger());
  }

  Future<void> backupNow() => trigger(manual: true);

  Future<void> refreshAccess() async {
    state = state.copyWith(access: await PhotoLibrary.access());
  }
}

final anilarControllerProvider =
    StateNotifierProvider<AnilarController, AnilarStatus>((ref) => AnilarController(ref));

/// The app came to the foreground (lib/app.dart).
void anilarResumed(WidgetRef ref) {
  if (!photoBackupSupported) return;
  ref.read(anilarControllerProvider.notifier).resumed();
}
