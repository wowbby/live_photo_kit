import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:wechat_assets_picker/wechat_assets_picker.dart';

import '../api/photo_picker_options.dart';
import '../ui/album_route.dart';
import '../ui/editable_asset_picker.dart';
import '../ui/inline_motion_view.dart';
import '../ui/ohos_photo_picker.dart';
import 'android_photo_wall_provider.dart';
import 'current_album_image_reads.dart';
import 'edit_draft_store.dart';
import 'export_service.dart';
import 'media_asset.dart';
import 'photo_edit.dart';
import 'photo_preparation.dart';

class SelectedAsset {
  const SelectedAsset(
      {required this.id,
      required this.name,
      this.entity,
      this.edit,
      this.motionEnabled = true,
      this.staticCopy,
      this.capture,
      this.previewPath});
  final String id;
  final String name;
  final AssetEntity? entity;
  final PhotoEditResult? edit;
  final bool motionEnabled;
  final PhotoEditResult? staticCopy;
  final MediaAsset? capture;

  /// Already-known local cover; does not trigger album or motion inspection.
  final String? previewPath;

  bool get isKnownVideo =>
      capture?.isVideo == true || entity?.type == AssetType.video;

  bool get displaysStatic => edit != null || !motionEnabled;
  PhotoEditResult? get displayedCopy =>
      edit ?? (!motionEnabled ? staticCopy : null);

  SelectedAsset withEdit(PhotoEditResult? value) => SelectedAsset(
      id: id,
      name: name,
      entity: entity,
      edit: value,
      motionEnabled: motionEnabled,
      staticCopy: staticCopy,
      capture: capture,
      previewPath: previewPath);

  SelectedAsset withMotionEnabled(bool value) => SelectedAsset(
      id: id,
      name: name,
      entity: entity,
      edit: edit,
      motionEnabled: value,
      staticCopy: value ? null : staticCopy,
      capture: capture,
      previewPath: previewPath);

  SelectedAsset withStaticCopy(PhotoEditResult? value) => SelectedAsset(
      id: id,
      name: name,
      entity: entity,
      edit: edit,
      motionEnabled: motionEnabled,
      staticCopy: value,
      capture: capture,
      previewPath: previewPath);
}

class _SnapshotLease {
  _SnapshotLease(this.token);
  final Future<String?> token;
  int users = 0;
}

class MediaBridge {
  final preparation = PhotoPreparation();
  static const _channel = MethodChannel('live_photo_kit/media');
  final _inspections = <(String, bool), MediaAsset>{};
  bool? inspectedVideoType(String id) =>
      _inspections[(id, options.allowLivePhoto)]?.isVideo;
  // Grid and preview share hints, including in-flight reads, for this file version.
  var _albumMotionBadges = <(String, int?), ValueNotifier<bool?>>{};

  ValueListenable<bool?> albumMotionBadge(AssetEntity asset) {
    final key = (asset.id, asset.modifiedDateSecond);
    final known = _albumMotionBadges[key];
    if (known != null) return known;
    final badge = _newAlbumBadge(key);
    unawaited(_readAlbumMotionBadge(asset.id).then((marked) {
      // A full inspection of the same version takes precedence over its header.
      badge.value ??= marked;
    }));
    return badge;
  }

  ValueNotifier<bool?> _newAlbumBadge((String, int?) key) {
    if (_albumMotionBadges.length >= 256) {
      _albumMotionBadges.remove(_albumMotionBadges.keys.first);
    }
    return _albumMotionBadges[key] = ValueNotifier<bool?>(null);
  }

  Future<bool> _readAlbumMotionBadge(String id) async {
    try {
      return await _channel
              .invokeMethod<bool>('hasMotionBadge', {'assetId': id}) ??
          false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  // A rejected bounded read must not poison an unbounded visit to the same asset.
  int? get _albumByteLimit =>
      platform == 'ios' && options.albumMode != PhotoMediaMode.photoOnly
          ? options.maxVideoBytes
          : null;
  final _pendingInspections = <(String, int?, bool), Future<MediaAsset>>{};
  final _refreshInspections = <(String, int?, bool), Future<MediaAsset>>{};
  final _localPreloads = <(String, int?, bool), Future<MediaAsset>>{};
  Set<String> _preloadSelected = {};
  final Set<String> _preloadAttempted = {};
  String? _preloadActive;
  String? _preloadPending;
  bool _pickerOpen = false;
  bool _platformPickerOpen = false;
  Directory? _editDirectoryOverride;
  PhotoPickerOptions _options = const PhotoPickerOptions();
  PhotoPickerOptions get options => _options;
  Future<SelectedAsset?>? _capturePending;
  bool originalSelected = false;
  late var _currentImages = CurrentAlbumImageReads(_exportAlbumImage);
  bool get _currentIOSMedia =>
      platform == 'ios' &&
      (options.currentIOSAlbumMedia || !options.allowLivePhoto);
  bool get preloadsCurrentAlbumImages =>
      options.embeddedInHostRoute &&
      (options.currentAlbumImages || _currentIOSMedia) &&
      platform == 'ios';

  void preloadCurrentAlbumImages(Iterable<String> ids, {required bool paused}) {
    if (preloadsCurrentAlbumImages) _currentImages.select(ids, paused: paused);
  }

  final _captures = <String, MediaAsset>{};
  static int _captureSequence = 0;

  /// Internal picker scope; route all editor and automatic-static jobs together.
  Future<T> withEditDirectory<T>(
      Directory directory, Future<T> Function() action,
      {PhotoPickerOptions options = const PhotoPickerOptions()}) async {
    if (_editDirectoryOverride != null || _platformPickerOpen) {
      throw PlatformException(code: 'picker_busy', message: '照片选择器已打开。');
    }
    _editDirectoryOverride = directory;
    _options = options;
    try {
      return await action();
    } finally {
      try {
        await _capturePending;
      } catch (_) {}
      _editDirectoryOverride = null;
      _options = const PhotoPickerOptions();
      _captures.clear();
      _albumMotionBadges = {};
      _currentImages.close();
      _currentImages = CurrentAlbumImageReads(_exportAlbumImage);
      originalSelected = false;
    }
  }

  Future<SelectedAsset?> capturePhoto(
          {bool saveToAlbum = false, String? videoConfirmText}) =>
      _capture(saveToAlbum: saveToAlbum, videoConfirmText: videoConfirmText);

  Future<SelectedAsset?> captureInSession({required bool retake}) => _capture(
      saveToAlbum: false,
      videoConfirmText: options.confirmText,
      cameraSession: true,
      retake: retake);

  Future<SelectedAsset?> _capture(
      {required bool saveToAlbum,
      String? videoConfirmText,
      bool cameraSession = false,
      bool retake = false}) {
    if (_capturePending != null) {
      throw PlatformException(code: 'busy', message: '相机已打开。');
    }
    final reviewVideo = videoConfirmText != null &&
        options.captureMode != PhotoMediaMode.photoOnly;
    final directory = _editDirectoryOverride;
    if (directory == null) throw StateError('拍照需要有效的照片选择会话。');
    final id =
        'capture-${DateTime.now().microsecondsSinceEpoch}-${++_captureSequence}';
    final cover = File(p.join(directory.absolute.path, '$id.jpg'));
    final movie = File(p.join(directory.absolute.path, '$id.mp4'));
    late Future<SelectedAsset?> operation;
    operation = () async {
      MediaAsset? kept;
      try {
        final result =
            await _channel.invokeMapMethod<Object?, Object?>('capturePhoto', {
          if (cameraSession) ...{'cameraSession': true, 'retake': retake},
          'destinationPath': cover.path,
          'videoDestinationPath': movie.path,
          'captureMode': options.captureMode.name,
          'reviewVideo': reviewVideo,
          if (reviewVideo) 'confirmText': videoConfirmText,
          if (options.minRecordingDuration > Duration.zero)
            'minRecordingDurationMs':
                options.minRecordingDuration.inMilliseconds,
          if (options.capturePreset != null)
            'capturePreset': options.capturePreset,
          'maxRecordingDurationMs': options.maxRecordingDuration.inMilliseconds,
          'saveToAlbum': saveToAlbum,
        });
        if (result == null) return null;
        final mime = result['mimeType'];
        final isVideo = mime == 'video/mp4';
        final file = isVideo ? movie : cover;
        final duration = result['durationMs'];
        if (result['path'] != file.path ||
            mime is! String ||
            (!isVideo && !mime.startsWith('image/')) ||
            (isVideo && options.captureMode == PhotoMediaMode.photoOnly) ||
            (!isVideo && options.captureMode == PhotoMediaMode.videoOnly) ||
            (isVideo &&
                (duration is! int ||
                    duration <= 0 ||
                    (cameraSession &&
                        duration <
                            options.minRecordingDuration.inMilliseconds) ||
                    duration > options.maxRecordingDuration.inMilliseconds)) ||
            (result['width'] as num? ?? 0) <= 0 ||
            (result['height'] as num? ?? 0) <= 0) {
          throw StateError('相机返回的文件类型、时长或尺寸无效。');
        }
        final bytes = await file.length();
        final coverBytes = isVideo ? await cover.length() : bytes;
        if (bytes <= 0 || coverBytes <= 0 || result['bytes'] != bytes) {
          throw StateError('拍摄文件不完整。');
        }
        final warning = result['albumSaveError'] as String?;
        final name = isVideo ? '录制视频' : '拍摄照片';
        final media = MediaAsset.fromMap({
          'assetId': id,
          'platform': platform,
          'format': isVideo ? 'video' : 'still',
          'status': isVideo ? 'verified' : 'still',
          'displayName': name,
          'stillPath': cover.path,
          if (isVideo) 'videoPath': movie.path,
          'exportReady': true,
          'canPreview': isVideo,
          'resources': [
            {
              'path': file.path,
              'name': p.basename(file.path),
              'role': isVideo ? 'originalVideo' : 'originalPhoto',
              'mimeType': mime,
              'bytes': bytes,
              'isOriginal': true
            },
            if (isVideo)
              {
                'path': cover.path,
                'name': p.basename(cover.path),
                'role': 'videoCover',
                'mimeType': 'image/jpeg',
                'bytes': coverBytes,
                'isOriginal': false
              }
          ],
          'metadata': {
            'source': 'camera',
            'width': result['width'],
            'height': result['height'],
            if (isVideo) ...{
              if (reviewVideo && result['videoReviewed'] == true)
                'videoReviewed': true,
              'durationMs': duration,
              for (final key in [
                'codec',
                'hasAudio',
                'rotationDegrees',
                'frameRate'
              ])
                if (result[key] != null) key: result[key],
            },
            'albumSaved': result['albumSaved'] == true,
            'albumSaveRequested': saveToAlbum,
            if (warning != null) 'albumSaveError': warning
          },
          'warnings': [if (warning != null) warning],
        });
        _captures[id] = kept = media;
        return SelectedAsset(id: id, name: name, capture: media);
      } finally {
        try {
          for (final file in [cover, movie]) {
            if (file.path != kept?.stillPath && file.path != kept?.videoPath) {
              await _discardFile(file.path);
            }
          }
        } finally {
          if (identical(_capturePending, operation)) _capturePending = null;
        }
      }
    }();
    _capturePending = operation;
    return operation;
  }

  /// Discard only this bridge's current managed capture, never an album copy.
  Future<void> discardCapture(String id) async {
    final media = _captures.remove(id);
    final root = _editDirectoryOverride;
    if (media == null || root == null) return;
    for (final path in [media.stillPath, media.videoPath].whereType<String>()) {
      if (path == p.join(root.absolute.path, '$id.jpg') ||
          path == p.join(root.absolute.path, '$id.mp4')) {
        await _discardFile(path);
      }
    }
  }

  Future<void> _discardFile(String expected) async {
    try {
      if (await FileSystemEntity.type(expected, followLinks: false) ==
          FileSystemEntityType.file) {
        await File(expected).delete();
      }
    } on FileSystemException {
      // The owning draft session will retry cleanup when released.
    }
  }

  /// The caller supplies only edits created during the cancelled camera review.
  Future<void> discardCaptureReviewEdits(Iterable<String> paths) async {
    final root = _editDirectoryOverride;
    if (root == null) return;
    final base = p.normalize(root.absolute.path);
    final jobs = <String>{};
    for (final path in paths) {
      final job = p.dirname(p.normalize(p.absolute(path)));
      if (p.dirname(job) == base && p.basename(job).startsWith('photo_edit_')) {
        jobs.add(job);
      }
    }
    for (final job in jobs) {
      try {
        if (await FileSystemEntity.type(job, followLinks: false) ==
            FileSystemEntityType.directory) {
          await Directory(job).delete(recursive: true);
        }
      } on FileSystemException {
        // The owning draft session also cleans up after cancellation/disposal.
      }
    }
  }

  String get platform => Platform.operatingSystem;
  bool get isSupported => const {'ios', 'android', 'ohos'}.contains(platform);

  Future<T> withPlatformPicker<T>(Future<T> Function() present) async {
    if (_platformPickerOpen || _editDirectoryOverride != null || _pickerOpen) {
      throw PlatformException(code: 'picker_busy', message: '照片选择器已打开。');
    }
    _platformPickerOpen = true;
    try {
      return await present();
    } finally {
      _platformPickerOpen = false;
    }
  }

  PageRoute<List<SelectedAsset>> _ohosAlbumRoute(WidgetBuilder builder) =>
      options.embeddedInHostRoute
          ? PageRouteBuilder(
              transitionDuration: Duration.zero,
              reverseTransitionDuration: Duration.zero,
              pageBuilder: (context, _, __) => builder(context))
          : MaterialPageRoute(builder: builder);

  Future<List<String>?> pickAlbumUris(
      BuildContext context, String requestId, PhotoPickerOptions options,
      {int? minDurationSeconds, int? maxDurationSeconds}) async {
    _options = options;
    try {
      final selected = await Navigator.of(context).push<List<SelectedAsset>>(
        _ohosAlbumRoute((_) => OhosPhotoPickerScreen(
              bridge: this,
              initialSelection: const [],
              maxAssets: options.maxCount,
              selectionRequestId: requestId,
              referencesOnly: true,
              completionLabel: options.albumMode == PhotoMediaMode.videoOnly
                  ? '确认'
                  : options.confirmText,
              minDurationSeconds: minDurationSeconds,
              maxDurationSeconds: maxDurationSeconds,
            )),
      );
      return selected?.map((asset) => asset.id).toList(growable: false);
    } finally {
      _options = const PhotoPickerOptions();
    }
  }

  Future<List<SelectedAsset>?> pick(
      BuildContext context, List<SelectedAsset> selected,
      {int maxAssets = 9,
      String completionLabel = '完成',
      bool enableCamera = false,
      bool saveCapturedToAlbum = false,
      Future<void> Function(List<SelectedAsset>)? onConfirm}) async {
    if (_pickerOpen) {
      throw PlatformException(
          code: 'picker_busy', message: '照片选择器已打开，请先完成当前选择。');
    }
    _pickerOpen = true;
    try {
      if (maxAssets < 1 || (maxAssets > 9 && !options.allowExtendedLimits)) {
        throw PlatformException(
            code: 'invalid_selection_limit', message: '照片选择上限必须为 1 到 9 张。');
      }
      final existing = _checkedSelection(selected, maxAssets);
      for (final item in existing) {
        if (item.capture != null) _captures[item.id] = item.capture!;
      }
      if (platform == 'ohos') {
        if (!context.mounted) return null;
        var accessDenied = false;
        final route = _ohosAlbumRoute((_) => OhosPhotoPickerScreen(
              bridge: this,
              onWallAccessDenied: () => accessDenied = true,
              initialSelection: existing,
              maxAssets: maxAssets,
              selectionRequestId: options.ohosAlbumRequestId,
              completionLabel: completionLabel,
              onConfirm: onConfirm,
              enableCamera: enableCamera,
              saveCapturedToAlbum: saveCapturedToAlbum,
            ));
        final result = await Future.any(
            [Navigator.of(context).push(route), route.completed]);
        if (accessDenied) {
          throw PlatformException(
              code: 'permission_denied', message: '未获得相册访问权限');
        }
        return result == null ? null : _checkedSelection(result, maxAssets);
      }
      if (!isSupported) {
        throw PlatformException(
            code: 'unsupported', message: '请在 iOS、Android 或鸿蒙设备上运行。');
      }
      final requestType = switch (options.albumMode) {
        PhotoMediaMode.photoOnly => RequestType.image,
        PhotoMediaMode.videoOnly => RequestType.video,
        PhotoMediaMode.photoAndVideo => RequestType.common,
      };
      final permissionRequest = PermissionRequestOption(
          androidPermission: AndroidPermission(
              type: requestType,
              mediaLocation: !options.currentAlbumImages &&
                  options.albumMode != PhotoMediaMode.videoOnly));
      final permission = await PhotoManager.requestPermissionExtend(
          requestOption: permissionRequest);
      if (!permission.hasAccess) {
        throw PlatformException(
            code: 'permission_denied',
            message: '未获得照片访问权限。请在系统设置中允许访问照片，然后重试。');
      }
      if (!context.mounted) return null;
      final selectedAssets =
          existing.map((s) => s.entity).whereType<AssetEntity>().toList();
      final delegate = EditableAssetPickerDelegate(
        bridge: this,
        initialPermission: permission,
        enableCamera: enableCamera,
        saveCapturedToAlbum: saveCapturedToAlbum,
        completionLabel: completionLabel,
        onConfirm: onConfirm,
        initialSelection: existing,
        provider: platform == 'android' &&
                options.photoWallAlbum &&
                requestType == RequestType.image
            ? AndroidPhotoWallProvider(
                selectedAssets: selectedAssets,
                maxAssets: maxAssets,
                permission: permission)
            : DefaultAssetPickerProvider(
                selectedAssets: selectedAssets,
                maxAssets: maxAssets,
                requestType: requestType,
                filterOptions: _albumFilter(),
                initializeDelayDuration: options.embeddedInHostRoute
                    ? Duration.zero
                    : const Duration(milliseconds: 250),
              ),
      );
      // Permission was checked just above. Mount directly in the host's navigator
      // so that the embedded page can start rendering during its native transition.
      // On Flutter 3.27 an externally removed route finishes its transition
      // without completing Navigator.push. Release the picker in either case.
      final removed = Completer<List<AssetEntity>?>();
      AssetPickerPageRoute<List<AssetEntity>> albumRoute(Widget picker) {
        final route = options.embeddedInHostRoute
            ? embeddedAlbumRoute(picker)
            : AssetPickerPageRoute<List<AssetEntity>>(builder: (_) => picker);
        removed.complete(route.completed);
        return route;
      }

      final album = options.embeddedInHostRoute
          ? Navigator.of(context).push(albumRoute(AssetPicker<AssetEntity,
                  AssetPathEntity, EditableAssetPickerDelegate>(
              builder: delegate, permissionRequestOption: permissionRequest)))
          : AssetPicker.pickAssetsWithDelegate<AssetEntity, AssetPathEntity,
              DefaultAssetPickerProvider, EditableAssetPickerDelegate>(
              context,
              delegate: delegate,
              permissionRequestOption: permissionRequest,
              pageRouteBuilder: albumRoute,
            );
      final assets = await Future.any([album, removed.future]);
      if (assets == null) return null;
      return _checkedSelection(
          delegate.confirmedSelection ?? assets.map(delegate.assetFor),
          maxAssets);
    } finally {
      _pickerOpen = false;
      _albumMotionBadges = {};
    }
  }

  PMFilter? _albumFilter() {
    final duration = options.maxVideoDuration;
    final bytes = options.maxVideoBytes;
    if (options.albumMode == PhotoMediaMode.photoOnly) {
      if (options.currentAlbumImages && platform == 'android') {
        final columns = CustomColumns.android;
        return CustomFilter.sql(
            where:
                "${columns.mediaType} = 1 AND ${columns.mimeType} != 'image/gif'",
            orderBy: [OrderByItem.desc(columns.modifiedDate)]);
      }
      return null;
    }
    if (platform == 'ios') {
      // The pinned adapter's DurationConstraint narrows milliseconds to uint32.
      // Its custom predicate instead accepts PhotoKit's duration in seconds.
      final seconds = duration == null
          ? null
          : duration.inMilliseconds / Duration.millisecondsPerSecond;
      return CustomFilter.sql(
          where:
              seconds == null ? '' : '(mediaType == 1 OR duration <= $seconds)',
          orderBy: [OrderByItem.desc('creationDate')]);
    }
    if (platform == 'android' && (duration != null || bytes != null)) {
      final c = CustomColumns.android;
      final video = [
        '${c.mediaType} = 3',
        if (duration != null) '${c.duration} <= ${duration.inMilliseconds}',
        if (bytes != null) '${c.size} <= $bytes',
      ].join(' AND ');
      return CustomFilter.sql(
          where: options.albumMode == PhotoMediaMode.videoOnly
              ? video
              : '(${c.mediaType} = 1 OR ($video))',
          orderBy: [OrderByItem.desc(c.modifiedDate)]);
    }
    return null;
  }

  Future<void> playVideo(String path) =>
      _channel.invokeMethod<void>('playVideo', {'videoPath': path});

  List<SelectedAsset> _checkedSelection(
      Iterable<SelectedAsset> assets, int maxAssets) {
    final unique = <String, SelectedAsset>{};
    for (final asset in assets) {
      unique.putIfAbsent(asset.id, () => asset);
    }
    if (unique.length > maxAssets) {
      throw PlatformException(
          code: 'selection_limit', message: '所选照片超过本次 $maxAssets 张的限制，请重新选择。');
    }
    return unique.values.toList();
  }

  /// Prepare only an explicitly selected photo while the user stays in the
  /// gallery. There is one active read and one replaceable, most-recent pending
  /// selection; this never walks the album or drains the entire selected batch.
  /// Empty selection clears queued work without canceling a shared native read.
  void preloadSelection(Iterable<String> assetIds) {
    if (options.currentAlbumImages ||
        _currentIOSMedia ||
        !options.allowLivePhoto) {
      return;
    }
    final selected = assetIds.where((id) => id.isNotEmpty).toSet();
    if (selected.length == _preloadSelected.length &&
        selected.containsAll(_preloadSelected)) {
      return;
    }
    _preloadSelected = selected;
    _preloadAttempted.retainAll(selected);
    final active = _preloadActive;
    if (active != null && selected.contains(active)) {
      _preloadAttempted.add(active);
    }
    _preloadPending = null;
    for (final id in selected) {
      if (id != active &&
          !_preloadAttempted.contains(id) &&
          _inspections[(id, options.allowLivePhoto)]?.canExportOriginals !=
              true) {
        _preloadPending = id;
      }
    }
    _startPendingPreload();
  }

  void _startPendingPreload() {
    if (_preloadActive != null) return;
    final id = _preloadPending;
    _preloadPending = null;
    if (id == null ||
        !_preloadSelected.contains(id) ||
        _preloadAttempted.contains(id) ||
        _inspections[(id, options.allowLivePhoto)]?.canExportOriginals ==
            true) {
      return;
    }
    _preloadActive = id;
    _preloadAttempted.add(id);
    unawaited(_preload(id));
  }

  Future<void> _preload(String id) async {
    try {
      // Reuse local iOS data without starting speculative iCloud downloads.
      final cacheKey = (id, options.allowLivePhoto);
      final MediaAsset asset;
      if (platform == 'ios') {
        final key = (id, _albumByteLimit, options.allowLivePhoto);
        final local =
            _inspectNative(id, maxVideoBytes: key.$2, allowNetwork: false)
                .whenComplete(() {
          _localPreloads.remove(key);
        });
        _localPreloads[key] = local;
        asset = await local;
      } else {
        asset = await inspect(id);
      }
      if (!asset.canExportOriginals &&
          identical(_inspections[cacheKey], asset)) {
        // Native adapters retry incomplete resources on the next ordinary read.
        // Do not let a speculative incomplete Dart snapshot hide that retry,
        // and never evict a newer explicit refresh which finished in parallel.
        _inspections.remove(cacheKey);
      }
    } catch (_) {
      // Background preparation is best-effort. iOS foreground callers retry
      // local-only failures; other platforms retain the shared request error.
    } finally {
      _preloadActive = null;
      _startPendingPreload();
    }
  }

  Future<MediaAsset> inspect(String id, {bool refresh = false}) async {
    if ((_currentIOSMedia ||
            (options.currentAlbumImages &&
                const {'ios', 'android'}.contains(platform))) &&
        !_captures.containsKey(id)) {
      if (refresh && (preloadsCurrentAlbumImages || _currentIOSMedia)) {
        return _currentImages.readCurrent(id, (image) async {
          final version = await _channel.invokeMethod<String>(
              _currentIOSMedia
                  ? 'currentAlbumMediaVersion'
                  : 'currentAlbumImageVersion',
              {'assetId': id});
          return version != null &&
              version == image.metadata['sourceVersion'] &&
              await _resourcesIntact(image);
        });
      }
      return _currentImages.read(id);
    }
    final limit = _albumByteLimit;
    final local = _localPreloads[(id, limit, options.allowLivePhoto)];
    if (local != null) {
      try {
        await local;
      } catch (_) {/* Foreground retries with network access. */}
    }
    return _inspectNative(id, maxVideoBytes: limit, refresh: refresh);
  }

  Future<MediaAsset> _exportAlbumImage(String id) async {
    final root = _editDirectoryOverride!;
    final useCurrentMedia = _currentIOSMedia;
    final allowLivePhoto = options.allowLivePhoto;
    final writer = EditDraftStore.retainDirectory(root);
    try {
      final dir = await root.createTemp('album_image_');
      if (useCurrentMedia) {
        return await _exportCurrentMedia(id, dir, allowLivePhoto);
      }
      final value = await _channel.invokeMapMethod<String, dynamic>(
          'exportCurrentAlbumImage',
          {'assetId': id, 'destinationDirectory': dir.path});
      final nativePath = value?['path'];
      final mime = value?['mimeType'];
      final bytes = value?['bytes'];
      if (nativePath is! String ||
          !p.isAbsolute(nativePath) ||
          await FileSystemEntity.type(nativePath, followLinks: false) !=
              FileSystemEntityType.file ||
          await Directory(p.dirname(nativePath)).resolveSymbolicLinks() !=
              await dir.resolveSymbolicLinks() ||
          mime is! String ||
          !mime.startsWith('image/') ||
          bytes is! int ||
          bytes <= 0 ||
          await File(nativePath).length() != bytes) {
        throw StateError('未获得相册中的当前照片。');
      }
      final path = p.join(dir.path, p.basename(nativePath));
      final name = value?['name'] as String? ?? p.basename(path);
      return MediaAsset.fromMap({
        'assetId': id,
        'platform': platform,
        'format': 'still',
        'status': 'still',
        'displayName': name,
        'stillPath': path,
        'exportReady': true,
        'metadata': {
          'source': 'currentAlbumImage',
          if (value?['sourceVersion'] is String)
            'sourceVersion': value!['sourceVersion'],
        },
        'resources': [
          {
            'path': path,
            'name': name,
            'role': 'photo',
            'mimeType': mime,
            'bytes': bytes,
            'isOriginal': true
          }
        ],
      });
    } finally {
      await writer?.release();
    }
  }

  Future<MediaAsset> _exportCurrentMedia(
      String id, Directory dir, bool allowLivePhoto) async {
    final value = await _channel
        .invokeMapMethod<Object?, Object?>('exportCurrentAlbumMedia', {
      'assetId': id,
      'destinationDirectory': dir.path,
      if (!allowLivePhoto) 'allowLivePhoto': false,
    });
    if (value == null) throw StateError('无法读取相册当前版本。');
    final media = MediaAsset.fromMap(value);
    if (media.assetId != id ||
        media.metadata['source'] != 'currentAlbumMedia' ||
        !const {'still', 'video', 'livePhoto'}.contains(media.format) ||
        !media.canExportOriginals) {
      throw StateError('相册当前版本的资源不完整。');
    }
    // Photos returns canonical paths. Use the picker-owned directory spelling
    // so the draft lease also works when the sandbox path is an OS alias.
    final parent = await dir.resolveSymbolicLinks();
    final paths = <String, String>{};
    final files = <Map<String, Object?>>[];
    for (final resource in media.resources) {
      final path = resource.path;
      if (!p.isAbsolute(path) ||
          paths.containsKey(path) ||
          await FileSystemEntity.type(path, followLinks: false) !=
              FileSystemEntityType.file ||
          await Directory(p.dirname(path)).resolveSymbolicLinks() != parent ||
          await File(path).length() != resource.bytes) {
        throw StateError('相册当前版本的文件不可用。');
      }
      final local = p.join(dir.path, p.basename(path));
      paths[path] = local;
      files.add({...resource.toMap(), 'path': local});
    }
    bool hasResource(String? path, String mimePrefix) =>
        media.resources.any((resource) =>
            resource.path == path && resource.mimeType.startsWith(mimePrefix));
    if (!hasResource(media.stillPath, 'image/') ||
        (media.format != 'still' && !hasResource(media.videoPath, 'video/'))) {
      throw StateError('相册当前版本缺少预览资源。');
    }
    return MediaAsset.fromMap({
      ...value,
      'stillPath': paths[media.stillPath],
      'videoPath': paths[media.videoPath],
      'resources': files,
    });
  }

  /// Ask native to revalidate a known version. Android and iOS compare source
  /// metadata; unavailable and incomplete versions still receive a fresh read.
  Future<MediaAsset> inspectForSubmission(String id) {
    if (_currentIOSMedia) return inspect(id, refresh: true);
    if (options.currentAlbumImages &&
        const {'ios', 'android'}.contains(platform)) {
      return inspect(id, refresh: preloadsCurrentAlbumImages);
    }
    if (_inspections[(id, options.allowLivePhoto)]?.canExportOriginals ==
            true &&
        platform != 'ohos') {
      return _inspectNative(id,
          maxVideoBytes: _albumByteLimit, revalidate: true);
    }
    // The OHOS picker has no reliable asset modification version.
    return inspect(id, refresh: true);
  }

  Future<MediaAsset> _inspectNative(String id,
      {required int? maxVideoBytes,
      bool refresh = false,
      bool allowNetwork = true,
      bool revalidate = false}) {
    final capture = _captures[id];
    if (capture != null) {
      return _resourcesIntact(capture).then((valid) {
        if (!valid) throw StateError('拍摄照片已失效，请重新拍摄。');
        return capture;
      });
    }
    final cacheKey = (id, options.allowLivePhoto);
    final key = (id, maxVideoBytes, cacheKey.$2);
    final pending = _pendingInspections[key];
    final previous = refresh && platform == 'ohos' && options.photoWallAlbum
        ? _inspections[cacheKey]
        : null;
    if (refresh) {
      final refreshing = _refreshInspections[key];
      if (refreshing != null) return refreshing;
      _inspections.remove(cacheKey);
    } else {
      if (pending != null) return pending;
    }
    // HarmonyOS serializes reads by URI even when two visits requested different renditions.
    final otherModeRead =
        _pendingInspections[(id, maxVideoBytes, !cacheKey.$2)];
    final cached = _inspections[cacheKey];
    final badgeSession = _albumMotionBadges;
    late final Future<MediaAsset> request;
    request = () async {
      try {
        if (!revalidate && cached != null && await _resourcesIntact(cached)) {
          if (maxVideoBytes != null &&
              cached.isVideo &&
              cached.resources.any((r) =>
                  r.path == cached.videoPath && r.bytes > maxVideoBytes)) {
            throw PlatformException(
                code: 'video_too_large',
                message: '视频大小超过 $maxVideoBytes 字节，请选择其他视频。');
          }
          return cached;
        }
        if (identical(_inspections[cacheKey], cached)) {
          _inspections.remove(cacheKey);
        }
        // Native adapters own mutable cache directories. Finish the old read
        // before replacing them, even if it failed. New callers join this read.
        for (final read in [pending, otherModeRead].nonNulls) {
          try {
            await read;
          } catch (_) {
            // An explicit refresh is also a retry of a failed read.
          }
        }
        final result =
            await _channel.invokeMapMethod<Object?, Object?>('inspect', {
          'assetId': id,
          if (refresh) 'refresh': true,
          if (!key.$3) 'allowLivePhoto': false,
          if (maxVideoBytes != null) 'maxVideoBytes': maxVideoBytes,
          if (!allowNetwork) 'allowNetwork': false
        });
        if (result == null) throw StateError('原生适配未返回资源详情');
        final media = MediaAsset.fromMap(result);
        if (platform == 'android' &&
            cacheKey.$2 &&
            identical(_pendingInspections[key], request) &&
            identical(badgeSession, _albumMotionBadges)) {
          final modified = media.metadata['dateModifiedSeconds'];
          if (modified is int && !media.isVideo) {
            final version = (media.assetId, modified);
            final badge =
                _albumMotionBadges[version] ?? _newAlbumBadge(version);
            badge.value = media.isMotion;
          }
        }
        if (identical(_pendingInspections[key], request) &&
            (_preloadActive != id || media.canExportOriginals)) {
          // A foreground continuation can run before the background observer.
          // Keep speculative incomplete results out of the cache from the start
          // so that continuation's ordinary retry cannot see a poisoned entry.
          // OHOS keeps the previous partial image while retrying a moving
          // photo. Preserve it for ordinary preview reads only. The caller
          // that requested a refresh (including submission) gets fresh data.
          final keepCover = previous != null &&
              previous.assetId == id &&
              previous.format == 'movingPhoto' &&
              previous.status == 'incomplete' &&
              previous.stillPath != null &&
              media.assetId == id &&
              media.format == 'movingPhoto' &&
              media.status == 'incomplete' &&
              media.stillPath == null;
          _inspections[cacheKey] = keepCover ? previous : media;
          // Native caches are bounded too. Do not retain every inspected URI
          // for the entire lifetime of the demo.
          if (_inspections.length > 32) {
            _inspections.remove(_inspections.keys.first);
          }
        }
        return media;
      } finally {
        if (identical(_pendingInspections[key], request)) {
          _pendingInspections.remove(key);
        }
        if (identical(_refreshInspections[key], request)) {
          _refreshInspections.remove(key);
        }
      }
    }();
    _pendingInspections[key] = request;
    if (refresh) _refreshInspections[key] = request;
    return request;
  }

  Future<bool> _resourcesIntact(MediaAsset asset) async {
    for (final resource in asset.resources) {
      final stat = await File(resource.path).stat();
      if (stat.type != FileSystemEntityType.file ||
          stat.size != resource.bytes) {
        return false;
      }
    }
    return true;
  }

  Widget buildInlinePreview(MediaAsset asset,
          {VoidCallback? onReady,
          required ValueChanged<bool> onCompleted,
          required ValueChanged<Object> onError}) =>
      InlineMotionView(
          asset: asset,
          platform: platform,
          onReady: onReady,
          onCompleted: onCompleted,
          onError: onError);

  Future<bool> preview(MediaAsset asset) => _preview(asset, playOnce: false);

  Future<bool> previewOnce(MediaAsset asset) => _preview(asset, playOnce: true);

  Future<bool> _preview(MediaAsset asset, {required bool playOnce}) async {
    if (!asset.canPreview) return false;
    final result = await _channel.invokeMapMethod<Object?, Object?>('preview', {
      'assetId': asset.assetId,
      'format': asset.format,
      'stillPath': asset.stillPath,
      'videoPath': asset.videoPath,
      if (playOnce) 'playOnce': true,
    });
    return result?['played'] == true;
  }

  Future<Directory> exportDirectory() async {
    final path = await _channel.invokeMethod<String>('getExportDirectory');
    if (path == null || path.isEmpty) throw StateError('无法获取持久导出目录');
    return Directory(path);
  }

  final _pendingReleases = <String>{};
  final _snapshotLeases = <(String, String?, String?), _SnapshotLease>{};

  Future<void> _releaseToken(String token) async {
    try {
      await _channel.invokeMethod<void>('releaseResources', {'token': token});
    } catch (_) {
      // Native releases are idempotent. The next retain retries a lost reply;
      // engine disposal also releases all remaining tokens.
      _pendingReleases.add(token);
    }
  }

  /// Keep the exact inspected snapshot alive during copying and hashing.
  Future<T> withRetainedResources<T>(
      MediaAsset asset, Future<T> Function() action) async {
    if (const {'camera', 'currentAlbumImage', 'currentAlbumMedia'}
        .contains(asset.metadata['source'])) {
      if (!await _resourcesIntact(asset)) throw StateError('拍摄照片已失效。');
      return action(); // Managed draft sessions own this snapshot.
    }
    for (final token in _pendingReleases.toList()) {
      if (_pendingReleases.remove(token)) await _releaseToken(token);
    }
    final key = (asset.assetId, asset.stillPath, asset.videoPath);
    final lease = _snapshotLeases.putIfAbsent(
        key,
        () => _SnapshotLease(_channel.invokeMethod<String>('retainResources', {
              'assetId': asset.assetId,
              'stillPath': asset.stillPath,
              'videoPath': asset.videoPath,
            })));
    lease.users++;
    String? token;
    try {
      token = await lease.token;
      if (token == null || token.isEmpty) {
        throw StateError('原始资源已失效，请重新读取后导出。');
      }
      return await action();
    } finally {
      if (--lease.users == 0) {
        _snapshotLeases.remove(key);
        if (token != null && token.isNotEmpty) await _releaseToken(token);
      }
    }
  }

  Future<Directory> editDirectory() async {
    if (_editDirectoryOverride != null) return _editDirectoryOverride!;
    final root = await exportDirectory();
    return Directory.fromUri(root.uri.resolve('.edits/'))
        .create(recursive: true);
  }

  Future<void> share(ExportResult result) =>
      _channel.invokeMethod<void>('shareExport', {
        'directory': result.directory,
        'files': result.files,
        'bundlePath': result.bundlePath,
      });

  Future<void> openSettings() async {
    if (platform == 'ios' || platform == 'android') {
      await PhotoManager.openSetting();
    }
  }
}

String describeMediaError(Object error) {
  if (error is PlatformException) {
    return error.message ?? '媒体操作失败（${error.code}）';
  }
  return error.toString();
}
