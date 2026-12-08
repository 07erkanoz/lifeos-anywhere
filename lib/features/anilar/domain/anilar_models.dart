/// Photo & video backup to a LifeOS computer ("LifeOS Anılar").
///
/// A LifeOS computer that accepts backups lists [kAnilarCapability] in its
/// Device JSON. The phone asks `POST /api/anilar/have` which of its assets
/// the computer lacks, then sends those through the usual
/// `/api/send-request` + `/api/upload/<id>` flow with `"purpose": "anilar"`.
/// See docs/anilar-protokol.md.
library;

/// Capability in the Device JSON: this computer files photos sent to it.
const String kAnilarCapability = 'anilar';

/// The `purpose` field of a backup's `/api/send-request`.
const String kAnilarPurpose = 'anilar';

/// Suffix of the item id of a Live Photo's paired video (iOS): the still is
/// the asset itself, its video a second item with the same `takenAt`.
const String kLiveVideoSuffix = '#live';

/// One file to back up: a photo, a video, or a Live Photo's paired video.
class BackupItem {
  const BackupItem({
    required this.id,
    required this.name,
    required this.takenAt,
    required this.modifiedAt,
    this.size = -1,
    this.isVideo = false,
    this.relativePath,
  });

  /// The platform's asset id (MediaStore `_id`, PhotoKit `localIdentifier`),
  /// with [kLiveVideoSuffix] for a Live Photo's video.
  final String id;

  /// The file name as the platform keeps it (IMG_0001.HEIC, PXL_….jpg).
  final String name;

  /// Bytes; -1 while not known yet (see `BackupMedia.describe`).
  final int size;

  /// When it was taken, ms since epoch.
  final int takenAt;

  /// When it was last changed, ms since epoch: an edited photo has a newer
  /// one and is sent again.
  final int modifiedAt;

  final bool isVideo;

  /// Where it lives on the phone (Android: "DCIM/Camera"); informational.
  final String? relativePath;

  /// The asset a Live Photo's video belongs to, or `null`.
  String? get liveOf => id.endsWith(kLiveVideoSuffix)
      ? id.substring(0, id.length - kLiveVideoSuffix.length)
      : null;

  BackupItem copyWith({String? name, int? size, String? relativePath}) => BackupItem(
        id: id,
        name: name ?? this.name,
        takenAt: takenAt,
        modifiedAt: modifiedAt,
        size: size ?? this.size,
        isVideo: isVideo,
        relativePath: relativePath ?? this.relativePath,
      );

  /// One entry of `/api/anilar/have`'s `items`.
  Map<String, dynamic> toHaveJson() => {
        'id': id,
        'name': name,
        'size': size,
        'takenAt': takenAt,
      };

  @override
  String toString() => 'BackupItem($id, $name, $size B)';
}

/// An upload the computer accepted but that did not finish: resumed from the
/// computer's offset next time (a large video over a flaky Wi-Fi).
class PendingUpload {
  const PendingUpload({
    required this.transferId,
    required this.sha256,
    required this.size,
    required this.modifiedAt,
  });

  final String transferId;
  final String sha256;
  final int size;
  final int modifiedAt;

  factory PendingUpload.fromJson(Map<String, dynamic> json) => PendingUpload(
        transferId: json['transferId'] as String? ?? '',
        sha256: json['sha256'] as String? ?? '',
        size: (json['size'] as num?)?.toInt() ?? -1,
        modifiedAt: (json['modifiedAt'] as num?)?.toInt() ?? 0,
      );

  Map<String, dynamic> toJson() => {
        'transferId': transferId,
        'sha256': sha256,
        'size': size,
        'modifiedAt': modifiedAt,
      };
}

/// What sending one item came to.
enum SendOutcome {
  /// Uploaded; the computer answered `"status": "completed"`.
  completed,

  /// The computer already had these bytes (`"exists": true`): nothing sent.
  exists,
}

/// The computer is not paired with this phone any more (403).
class AnilarNotPairedException implements Exception {
  const AnilarNotPairedException([this.message = 'not paired']);
  final String message;
  @override
  String toString() => message;
}

/// The computer said no to a backup (`"accepted": false`).
class AnilarRefusedException implements Exception {
  const AnilarRefusedException([this.message = 'refused']);
  final String message;
  @override
  String toString() => message;
}

/// This one item cannot be sent (the computer answered 4xx to it): skipped
/// this run, tried again on the next.
class AnilarItemException implements Exception {
  const AnilarItemException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// Why a run stopped early.
enum BackupStop {
  /// Asked to (the user, or the computer left the network).
  cancelled,

  /// The network or the computer failed: tried again later.
  error,

  /// The computer no longer knows this phone.
  notPaired,

  /// The computer refused the backup.
  refused,
}

/// Where a run is, for the settings screen and the notification.
class BackupProgress {
  const BackupProgress({
    this.done = 0,
    this.total = 0,
    this.current,
    this.checking = false,
  });

  /// Items dealt with (backed up, found on the computer, or failed).
  final int done;

  /// Items this run looks at: those not known to be backed up.
  final int total;

  /// The file being sent now.
  final String? current;

  /// Asking the computer what it already has.
  final bool checking;
}

/// What one run came to.
class BackupResult {
  const BackupResult({
    this.total = 0,
    this.sent = 0,
    this.alreadyThere = 0,
    this.failed = 0,
    this.stop,
    this.error,
  });

  /// Items looked at.
  final int total;

  /// Uploaded this run.
  final int sent;

  /// Found on the computer (`/have`, or `exists`): marked without sending.
  final int alreadyThere;

  /// Could not be read or were refused one by one; tried again next run.
  final int failed;

  /// Why it stopped early, or `null` when it went through.
  final BackupStop? stop;
  final String? error;

  bool get finished => stop == null;
}
