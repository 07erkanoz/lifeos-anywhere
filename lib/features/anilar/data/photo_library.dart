import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:photo_manager/photo_manager.dart';

import 'package:anyware/core/logger.dart';
import 'package:anyware/features/anilar/data/anilar_engine.dart';
import 'package:anyware/features/anilar/domain/anilar_models.dart';

final _log = AppLogger('PhotoLibrary');

/// Whether photo backup exists on this platform: the phone's library is read
/// with photo_manager, which only Android and iOS have here. Desktop builds
/// never call into this file.
bool get photoBackupSupported => Platform.isAndroid || Platform.isIOS;

/// Access to the photo library, as the settings screen shows it.
enum LibraryAccess { granted, limited, denied }

/// The phone's camera photos and videos through photo_manager (Android:
/// MediaStore; iOS: PhotoKit), sent as their original files: the HEIC/MOV
/// on iOS, never a JPEG rendition.
class PhotoLibrary extends BackupMedia {
  PhotoLibrary();

  /// Read permission, with ACCESS_MEDIA_LOCATION on Android so the original
  /// files keep their GPS position (Android 10+ strips it otherwise).
  static const PermissionRequestOption _permissionOption = PermissionRequestOption(
    androidPermission: AndroidPermission(type: RequestType.common, mediaLocation: true),
  );

  static LibraryAccess _access(PermissionState state) => switch (state) {
        PermissionState.authorized => LibraryAccess.granted,
        PermissionState.limited => LibraryAccess.limited,
        _ => LibraryAccess.denied,
      };

  /// The current access, without asking.
  static Future<LibraryAccess> access() async {
    if (!photoBackupSupported) return LibraryAccess.denied;
    try {
      return _access(await PhotoManager.getPermissionState(requestOption: _permissionOption));
    } catch (e) {
      _log.warning('permission state: $e');
      return LibraryAccess.denied;
    }
  }

  /// Asks for access (the system dialog, once; later only Settings can
  /// change it).
  static Future<LibraryAccess> requestAccess() async {
    if (!photoBackupSupported) return LibraryAccess.denied;
    try {
      return _access(await PhotoManager.requestPermissionExtend(requestOption: _permissionOption));
    } catch (e) {
      _log.warning('permission request: $e');
      return LibraryAccess.denied;
    }
  }

  /// iOS limited access: lets the user pick more photos.
  static Future<void> changeLimitedSelection() async {
    if (Platform.isIOS) await PhotoManager.presentLimited();
  }

  static Future<void> openSettings() => PhotoManager.openSetting();

  // ── change notifications ──────────────────────────────────────────────

  static final List<void Function()> _changeListeners = [];

  static void _onChange(MethodCall _) {
    for (final l in List.of(_changeListeners)) {
      l();
    }
  }

  /// Calls [listener] when photos are added or changed (while the app runs).
  static Future<void> watch(void Function() listener) async {
    if (!photoBackupSupported) return;
    if (_changeListeners.isEmpty) {
      PhotoManager.addChangeCallback(_onChange);
      try {
        await PhotoManager.startChangeNotify();
      } catch (e) {
        _log.warning('change notify: $e');
      }
    }
    _changeListeners.add(listener);
  }

  static Future<void> unwatch(void Function() listener) async {
    if (!_changeListeners.remove(listener) || _changeListeners.isNotEmpty) return;
    PhotoManager.removeChangeCallback(_onChange);
    try {
      await PhotoManager.stopChangeNotify();
    } catch (_) {}
  }

  // ── BackupMedia ───────────────────────────────────────────────────────

  final Map<String, AssetEntity> _entities = {};

  /// Files already exported while describing (a Live Photo's video).
  final Map<String, File> _loaded = {};

  static const int _page = 500;

  /// Android: only the camera's folders (DCIM/…), not screenshots, chat
  /// downloads or saved pictures. iOS's library is the camera roll itself.
  static bool _fromCamera(AssetEntity e) {
    if (!Platform.isAndroid) return true;
    final path = e.relativePath;
    if (path == null || path.isEmpty) return true;
    return path.toUpperCase().startsWith('DCIM/');
  }

  static String? _cleanPath(String? path) {
    if (path == null) return null;
    final p = path.replaceAll(RegExp(r'/+$'), '');
    return p.isEmpty ? null : p;
  }

  @override
  Future<List<BackupItem>> list({required bool includeVideos}) async {
    final type = includeVideos ? RequestType.common : RequestType.image;
    final filter = FilterOptionGroup(
      imageOption: const FilterOption(needTitle: true),
      videoOption: const FilterOption(needTitle: true),
      orders: const [OrderOption(type: OrderOptionType.createDate, asc: false)],
    );
    final count = await PhotoManager.getAssetCount(filterOption: filter, type: type);
    final items = <BackupItem>[];
    _entities.clear();
    for (var start = 0; start < count; start += _page) {
      final end = start + _page > count ? count : start + _page;
      final page = await PhotoManager.getAssetListRange(
        start: start,
        end: end,
        filterOption: filter,
        type: type,
      );
      for (final e in page) {
        if (e.type != AssetType.image && e.type != AssetType.video) continue;
        if (!_fromCamera(e)) continue;
        _entities[e.id] = e;
        final takenAt = (e.createDateSecond ?? e.modifiedDateSecond ?? 0) * 1000;
        final modifiedAt = (e.modifiedDateSecond ?? e.createDateSecond ?? 0) * 1000;
        items.add(BackupItem(
          id: e.id,
          name: e.title ?? '',
          takenAt: takenAt,
          modifiedAt: modifiedAt,
          isVideo: e.type == AssetType.video,
          relativePath: _cleanPath(e.relativePath),
        ));
        // a Live Photo is a still and a short video: both go, as two items
        // with the same takenAt
        if (Platform.isIOS && e.type == AssetType.image && e.isLivePhoto) {
          items.add(BackupItem(
            id: '${e.id}$kLiveVideoSuffix',
            name: '',
            takenAt: takenAt,
            modifiedAt: modifiedAt,
            isVideo: true,
          ));
        }
      }
    }
    return items;
  }

  Future<AssetEntity?> _entity(String id) async {
    final known = _entities[id];
    if (known != null) return known;
    final entity = await AssetEntity.fromId(id);
    if (entity != null) _entities[id] = entity;
    return entity;
  }

  @override
  Future<List<BackupItem>> describe(List<BackupItem> items) async {
    final out = <BackupItem>[];
    for (final item in items) {
      try {
        final live = item.liveOf;
        final entity = await _entity(live ?? item.id);
        if (entity == null) continue;
        if (live != null) {
          // the video's size is only known once exported
          final file = await entity.loadFile(isOrigin: true, withSubtype: true);
          if (file == null) continue;
          _loaded[item.id] = file;
          var name = await entity.titleAsyncWithSubtype;
          if (name.isEmpty) name = file.uri.pathSegments.last;
          out.add(item.copyWith(name: name, size: await file.length()));
          continue;
        }
        var size = await entity.fileSize;
        if (size <= 0) {
          final file = await entity.originFile;
          if (file == null) continue;
          _loaded[item.id] = file;
          size = await file.length();
        }
        var name = item.name;
        if (name.isEmpty) name = await entity.titleAsync;
        out.add(item.copyWith(name: name, size: size));
      } catch (e) {
        _log.warning('${item.id} not described: $e');
      }
    }
    return out;
  }

  @override
  Future<OpenedItem?> open(BackupItem item) async {
    final live = item.liveOf;
    final entity = await _entity(live ?? item.id);
    if (entity == null) return null;
    final file = _loaded.remove(item.id) ??
        (live != null
            ? await entity.loadFile(isOrigin: true, withSubtype: true)
            : await entity.originFile);
    if (file == null || !file.existsSync()) return null;
    LatLng? where;
    try {
      where = await entity.latlngAsync();
    } catch (_) {}
    return OpenedItem(file, latitude: where?.latitude, longitude: where?.longitude);
  }

  @override
  Future<void> release(BackupItem item, OpenedItem opened) async {
    // iOS hands out exported copies (in the plugin's cache), never the
    // library's own files: removed once sent. Android may give the real
    // MediaStore file, which must stay; its copies go in [finish].
    if (Platform.isIOS) {
      try {
        await opened.file.delete();
      } catch (_) {}
    }
  }

  /// After a run: drops cached exports (Android 10's scoped copies, iOS).
  Future<void> finish() async {
    _loaded.clear();
    _entities.clear();
    try {
      await PhotoManager.clearFileCache();
    } catch (_) {}
  }
}
