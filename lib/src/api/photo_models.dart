part of 'photo_picker.dart';

enum PhotoKind { still, live, video }

enum PhotoSourceFormat {
  still,
  appleLivePhoto,
  androidMotionPhoto,
  ohosMovingPhoto,
  video,
  unknown
}

enum PhotoFileRole { image, video, container, other }

/// A file to upload or display, with an explicit role and container MIME.
class PhotoFile {
  const PhotoFile._(
      {required this.path,
      required this.name,
      required this.role,
      required this.mimeType,
      required this.bytes,
      required this.isOriginal,
      this.sha256});
  final String path;

  /// A sanitized basename for display or upload metadata, never an output path.
  final String name;
  final PhotoFileRole role;
  final String mimeType;
  final int bytes;
  final bool isOriginal;

  /// Present after persistence; temporary source files have not been hashed here.
  final String? sha256;
}

/// Camera output is usable even if optional album saving fails.
class PhotoCaptureInfo {
  const PhotoCaptureInfo(
      {required this.saveRequested,
      required this.savedToAlbum,
      this.saveError});
  final bool saveRequested, savedToAlbum;
  final String? saveError;
}

class PhotoItem {
  PhotoItem._(
      {required this.sourceId,
      required this.name,
      required this.sourceFormat,
      required this.kind,
      required this.isEdited,
      required this.isTemporary,
      required List<PhotoFile> deliveryFiles,
      required List<PhotoFile> originalFiles,
      required this.previewFile,
      this.videoInfo,
      this.videoInfoVerified = false,
      this.captureInfo,
      SelectedAsset? selected,
      MediaAsset? media,
      MediaBridge? bridge,
      _OutputPolicy? outputPolicy,
      Set<EditDraftSession> drafts = const {}})
      : deliveryFiles = List.unmodifiable(deliveryFiles),
        originalFiles = List.unmodifiable(originalFiles),
        _selected = selected,
        _media = media,
        _bridge = bridge,
        _outputPolicy = outputPolicy,
        _drafts = Set.unmodifiable(drafts);

  /// Source album identifier, not a durable authorization to access the album.
  final String sourceId;
  final String name;
  final PhotoSourceFormat sourceFormat;

  /// The actual delivery type. Editing or disabling motion produces still.
  final PhotoKind kind;
  final bool isEdited;
  final bool isTemporary;

  /// Upload the image and video together for live items; still and video items each contain one file.
  final List<PhotoFile> deliveryFiles;

  /// Available originals, separate from edited delivery. May be empty when unavailable.
  final List<PhotoFile> originalFiles;
  final PhotoFile previewFile;
  final PhotoVideoInfo? videoInfo;

  /// Native-inspected metadata for this session. Restored manifests are advisory.
  final bool videoInfoVerified;
  final PhotoCaptureInfo? captureInfo;
  PhotoCompatibility compatibilityWith(PhotoPlaybackTarget target) {
    final image =
        deliveryFiles.where((f) => f.role == PhotoFileRole.image).firstOrNull;
    if (image == null && kind != PhotoKind.video) {
      return const PhotoCompatibility(
          PhotoCompatibilityAction.unknown, ['legacyContainer']);
    }
    final imageMismatch =
        image != null && !target.imageMimeTypes.contains(image.mimeType);
    final video = kind == PhotoKind.still
        ? const PhotoCompatibility(PhotoCompatibilityAction.direct, [])
        : (videoInfo ?? const PhotoVideoInfo()).assess(target);
    final unverified = kind != PhotoKind.still && !videoInfoVerified;
    final reasons = <String>[
      if (imageMismatch) 'imageMimeType',
      ...video.reasons,
      if (unverified) 'unverifiedVideoInfo',
    ];
    final action = imageMismatch
        ? PhotoCompatibilityAction.transcodeRequired
        : unverified
            ? PhotoCompatibilityAction.unknown
            : video.action;
    return PhotoCompatibility(action, List.unmodifiable(reasons));
  }

  final SelectedAsset? _selected;
  final MediaAsset? _media;
  final MediaBridge? _bridge;
  final _OutputPolicy? _outputPolicy;
  final Set<EditDraftSession> _drafts;
  _ResultLifetime? _lifetime;
}

class PhotoPickerResult {
  const PhotoPickerResult.cancelled()
      : originalSelected = false,
        isCancelled = true,
        items = const [],
        _lifetime = null;
  PhotoPickerResult._(List<PhotoItem> items, {this.originalSelected = false})
      : isCancelled = false,
        items = List.unmodifiable(items),
        _lifetime =
            _ResultLifetime({for (final item in items) ...item._drafts}) {
    for (final item in this.items) {
      item._lifetime = _lifetime;
    }
  }

  /// Preference expressed by the user when the album offers the original option.
  final bool originalSelected;
  final bool isCancelled;
  final _ResultLifetime? _lifetime;

  /// True after dispose. Disposing invalidates temporary reuse, not saved packages.
  bool get isDisposed => _lifetime?.disposed ?? false;

  /// Release edit drafts owned by this result. Safe to call repeatedly. Failed
  /// physical deletion is deferred to expired-draft cleanup after app restart. Active
  /// persistence and re-selection keep their own references until completion.
  Future<void> dispose() async {
    try {
      await _lifetime?.dispose();
    } catch (error) {
      throw _kitError(error, fallback: PhotoKitErrorCode.storageFailure);
    }
  }

  /// The result keeps confirmed snapshots alive until disposal. Persist files
  /// before keeping them across launches.
  final List<PhotoItem> items;

  /// Atomically copies this batch into a fresh child of [directory].
  /// Original files are included by default; false still preserves any originals
  /// that are themselves the delivery (e.g. unedited live photos).
  Future<PhotoPackage> persistTo(Directory directory,
      {bool includeOriginals = true}) async {
    if (isCancelled || items.isEmpty) {
      throw const PhotoKitException(
          PhotoKitErrorCode.invalidArgument, '取消或空结果不能持久化。');
    }
    final lease = _lifetime!.borrow();
    try {
      return await _persist(items, directory,
          includeOriginals: includeOriginals);
    } finally {
      await lease.releaseQuietly();
    }
  }
}

/// An app-owned package, usable after process restart without album access.
/// Delete [directory] only when the business no longer needs its files.
class PhotoPackage {
  PhotoPackage._(this.directory, List<PhotoItem> items)
      : items = List.unmodifiable(items);
  final String directory;
  String get manifestPath => p.join(directory, 'manifest.json');
  final List<PhotoItem> items;

  /// Verifies schema, safe relative paths, lengths and SHA-256 before returning.
  static Future<PhotoPackage> open(Directory directory) =>
      _openPackage(directory);

  /// Reclaims marked staging directories left by a previous process.
  /// Call only when no persistence tasks use [directory], in any process.
  /// Current-process stages, fresh stages, links and unmarked data are preserved.
  static Future<int> cleanupPending(Directory directory,
          {Duration maxAge = const Duration(days: 7)}) =>
      _cleanupPending(directory, maxAge: maxAge);
}
