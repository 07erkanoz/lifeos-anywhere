import 'dart:convert';
import 'dart:io';

import 'package:anyware/core/logger.dart';
import 'package:anyware/features/anilar/domain/anilar_models.dart';

final _log = AppLogger('AnilarStore');

/// Photo backup settings.
class AnilarSettings {
  const AnilarSettings({
    this.enabled = false,
    this.targetId,
    this.targetName = '',
    this.includeVideos = true,
    this.onlyWhileCharging = false,
  });

  final bool enabled;

  /// The LifeOS computer photos go to (its device id), or `null`.
  final String? targetId;

  /// Its name when chosen, shown while it is not on the network.
  final String targetName;
  final bool includeVideos;
  final bool onlyWhileCharging;

  factory AnilarSettings.fromJson(Map<String, dynamic> json) => AnilarSettings(
        enabled: json['enabled'] as bool? ?? false,
        targetId: json['targetId'] as String?,
        targetName: json['targetName'] as String? ?? '',
        includeVideos: json['includeVideos'] as bool? ?? true,
        onlyWhileCharging: json['onlyWhileCharging'] as bool? ?? false,
      );

  Map<String, dynamic> toJson() => {
        'enabled': enabled,
        'targetId': ?targetId,
        'targetName': targetName,
        'includeVideos': includeVideos,
        'onlyWhileCharging': onlyWhileCharging,
      };

  AnilarSettings copyWith({
    bool? enabled,
    String? targetId,
    String? targetName,
    bool? includeVideos,
    bool? onlyWhileCharging,
  }) =>
      AnilarSettings(
        enabled: enabled ?? this.enabled,
        targetId: targetId ?? this.targetId,
        targetName: targetName ?? this.targetName,
        includeVideos: includeVideos ?? this.includeVideos,
        onlyWhileCharging: onlyWhileCharging ?? this.onlyWhileCharging,
      );
}

/// What one computer has of this phone's photos.
class TargetState {
  TargetState();

  /// Backed-up item id → its `modifiedAt` when it was backed up: a newer
  /// `modifiedAt` (an edited photo) sends it again.
  final Map<String, int> done = {};

  /// Accepted uploads that did not finish, by item id.
  final Map<String, PendingUpload> pending = {};

  /// When the last run ended, ms since epoch (0 = never).
  int lastRun = 0;

  /// When the last run went all the way through (0 = never).
  int lastComplete = 0;

  /// What the last run came to.
  int lastSent = 0;
  int lastFailed = 0;
  String lastError = '';

  factory TargetState.fromJson(Map<String, dynamic> json) {
    final state = TargetState();
    final done = json['done'];
    if (done is Map) {
      done.forEach((k, v) {
        if (v is num) state.done['$k'] = v.toInt();
      });
    }
    final pending = json['pending'];
    if (pending is Map) {
      pending.forEach((k, v) {
        if (v is Map<String, dynamic>) {
          state.pending['$k'] = PendingUpload.fromJson(v);
        }
      });
    }
    state
      ..lastRun = (json['lastRun'] as num?)?.toInt() ?? 0
      ..lastComplete = (json['lastComplete'] as num?)?.toInt() ?? 0
      ..lastSent = (json['lastSent'] as num?)?.toInt() ?? 0
      ..lastFailed = (json['lastFailed'] as num?)?.toInt() ?? 0
      ..lastError = json['lastError'] as String? ?? '';
    return state;
  }

  Map<String, dynamic> toJson() => {
        'done': done,
        'pending': {for (final e in pending.entries) e.key: e.value.toJson()},
        'lastRun': lastRun,
        'lastComplete': lastComplete,
        'lastSent': lastSent,
        'lastFailed': lastFailed,
        'lastError': lastError,
      };
}

/// Settings and per-computer backup state, kept in one small JSON file
/// (anilar.json in the app support folder), written atomically.
class AnilarStore {
  AnilarStore(this.file) {
    _load();
  }

  final File file;

  AnilarSettings _settings = const AnilarSettings();
  final Map<String, TargetState> _targets = {};

  AnilarSettings get settings => _settings;

  set settings(AnilarSettings value) {
    _settings = value;
    save();
  }

  /// The state kept for [targetId] (made on first use).
  TargetState target(String targetId) =>
      _targets.putIfAbsent(targetId, TargetState.new);

  /// Whether [item] still has to go to [targetId]: never backed up there, or
  /// changed since.
  bool needsBackup(String targetId, BackupItem item) {
    final at = _targets[targetId]?.done[item.id];
    return at == null || at != item.modifiedAt;
  }

  void markDone(String targetId, BackupItem item) {
    final state = target(targetId);
    state.done[item.id] = item.modifiedAt;
    state.pending.remove(item.id);
  }

  void _load() {
    try {
      if (!file.existsSync()) return;
      final data = jsonDecode(file.readAsStringSync());
      if (data is! Map<String, dynamic>) return;
      final settings = data['settings'];
      if (settings is Map<String, dynamic>) {
        _settings = AnilarSettings.fromJson(settings);
      }
      final targets = data['targets'];
      if (targets is Map) {
        targets.forEach((k, v) {
          if (v is Map<String, dynamic>) _targets['$k'] = TargetState.fromJson(v);
        });
      }
    } catch (e) {
      _log.warning('anilar.json unreadable: $e');
    }
  }

  void save() {
    try {
      file.parent.createSync(recursive: true);
      final temp = File('${file.path}.tmp');
      temp.writeAsStringSync(
        jsonEncode({
          'settings': _settings.toJson(),
          'targets': {for (final e in _targets.entries) e.key: e.value.toJson()},
        }),
        flush: true,
      );
      temp.renameSync(file.path);
    } catch (e) {
      _log.warning('anilar.json not written: $e');
    }
  }
}
