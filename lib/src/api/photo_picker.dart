import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

import '../media/edit_draft_store.dart';
import '../media/media_asset.dart';
import '../media/media_bridge.dart';
import '../media/media_file_extension.dart';
import '../media/portable_preview_bridge.dart';
import '../media/photo_preparation.dart';
import '../media/photo_submission.dart';
import '../media/photo_submission_service.dart';
import '../media/verified_file_copy.dart';
import '../ui/photo_preview_screen.dart';
import '../ui/capture_photo_review.dart';
import '../ui/camera_session.dart';
import 'video_asset_picker.dart';
import 'android_album_picker.dart' as android_album;

import 'photo_picker_options.dart';
export 'photo_picker_options.dart';

part 'photo_models.dart';
part 'local_output.dart';
part 'ohos_editable_album.dart';
part 'photo_package.dart';
part 'photo_error.dart';
part 'photo_draft_lifetime.dart';
part 'photo_pending_cleanup.dart';
part 'photo_preview.dart';
part 'photo_review.dart';
part 'photo_compatibility.dart';

/// One complete picker visit, including preview, editing and preparation.
/// Confirmation errors stay in the picker; cancellation leaves previous items untouched.
class PhotoPicker {
  PhotoPicker._();
  static final _bridge = MediaBridge();

  /// Present a host-owned picker with the same one-visit-at-a-time policy
  /// as [open] and [capture]. The provider retains ownership of its media.
  static Future<T> withPlatformPicker<T>(Future<T> Function() present) async {
    try {
      return await _bridge.withPlatformPicker(present);
    } catch (error) {
      throw _kitError(error);
    }
  }

  /// Select one iOS Photos identifier. The caller can export the current
  /// representation using its own Photos pipeline, including iCloud assets.
  /// Returning a message rejects the selection while the album is still open.
  static Future<String?> pickVideoAssetId(BuildContext context,
      {required Future<String?> Function(String id) validate,
      bool embeddedInHostRoute = false}) {
    return withPlatformPicker(() async {
      if (!Platform.isIOS) {
        throw const PhotoKitException(
            PhotoKitErrorCode.unsupported, '需要 iOS 系统相册。');
      }
      return selectVideoReference(context,
          validate: validate, embeddedInHostRoute: embeddedInHostRoute);
    });
  }

  static Future<String?> pickAndroidVideoAssetId(BuildContext context,
          {int? maxBytes,
          bool embeddedInHostRoute = false,
          required Future<String?> Function(String id) validate}) =>
      withPlatformPicker(() => android_album.pickAndroidVideoAssetId(context,
          maxBytes: maxBytes,
          validate: validate,
          embeddedInHostRoute: embeddedInHostRoute));

  /// Pick user-granted system album URIs from the embedded OpenHarmony grid.
  /// The consumer can stream the original without decoding or copying it here.
  static Future<List<String>?> pickAlbumUris(BuildContext context,
      {required String requestId,
      required PhotoPickerOptions options,
      int? minDurationSeconds,
      int? maxDurationSeconds}) async {
    if (Platform.operatingSystem != 'ohos' ||
        requestId.isEmpty ||
        options.maxCount < 1) {
      throw const PhotoKitException(
          PhotoKitErrorCode.invalidArgument, '系统相册参数无效。');
    }
    return withPlatformPicker(() => _bridge.pickAlbumUris(
        context, requestId, options,
        minDurationSeconds: minDurationSeconds,
        maxDurationSeconds: maxDurationSeconds));
  }

  /// Use the full OpenHarmony album with a native host that reads original URIs.
  /// Copy edited files inside [onConfirm]. The picker owns their temporary directory.
  static Future<bool> pickEditableOhosAlbum(BuildContext context,
          {required PhotoPickerOptions options,
          required Future<void> Function(List<OhosAlbumImage>) onConfirm}) =>
      pickOhosHostImages(context,
          bridge: _bridge, options: options, onConfirm: onConfirm);

  /// [validateSelection] can reject prepared files before the picker closes.
  /// Files are borrowed for the callback duration. Throw to allow reselection.
  static Future<PhotoPickerResult> open(BuildContext context,
          {PhotoPickerOptions options = const PhotoPickerOptions(),
          bool cameraOnly = false,
          List<PhotoItem> initialSelection = const [],
          Future<void> Function(List<PhotoItem>)? validateSelection}) =>
      openPhotoPicker(context,
          bridge: _bridge,
          options: options,
          cameraOnly: cameraOnly,
          initialSelection: initialSelection,
          validateSelection: validateSelection);

  /// Review an active picker result without reopening the album. Edits and
  /// selection changes publish only on confirmation; cancellation keeps the
  /// input unchanged. Dispose either result independently when finished.
  static Future<PhotoPickerResult> review(BuildContext context,
          {required List<PhotoItem> items,
          int initialIndex = 0,
          bool allowDoodle = false,
          bool allowText = false,
          String confirmText = '完成'}) =>
      _reviewPhotos(context,
          items: items,
          initialIndex: initialIndex,
          confirmText: confirmText,
          allowDoodle: allowDoodle,
          allowText: allowText);

  /// Low-level system capture without app preview. Use captureAndReview for
  /// the camera → editable preview → cancel/confirm flow. Cancellation is explicit.
  /// The result owns a managed draft; persistTo/dispose follow the picker contract.
  static Future<PhotoPickerResult> capture(
          {bool saveToAlbum = false,
          PhotoMediaMode captureMode = PhotoMediaMode.photoOnly,
          Duration maxRecordingDuration = const Duration(minutes: 1)}) =>
      capturePhotoResult(_bridge,
          saveToAlbum: saveToAlbum,
          captureMode: captureMode,
          maxRecordingDuration: maxRecordingDuration);

  /// Opens the camera directly. A video replays in the viewfinder until
  /// accepted or retaken. Exiting the camera returns a cancelled result.
  /// Photos open the editable preview after capture.
  static Future<PhotoPickerResult> captureAndReview(BuildContext context,
          {bool saveToAlbum = false,
          String confirmText = '完成',
          bool allowEditing = true,
          bool allowDoodle = false,
          bool allowText = false,
          Future<void> Function(List<PhotoItem>)? validateSelection,
          PhotoMediaMode captureMode = PhotoMediaMode.photoOnly,
          Duration maxRecordingDuration = const Duration(minutes: 1)}) =>
      openPhotoPicker(context,
          bridge: _bridge,
          cameraOnly: true,
          validateSelection: validateSelection,
          options: PhotoPickerOptions(
              maxCount: 1,
              allowEditing: allowEditing,
              allowDoodle: allowDoodle,
              allowText: allowText,
              captureMode: captureMode,
              maxRecordingDuration: maxRecordingDuration,
              confirmText: confirmText,
              saveCapturedToAlbum: saveToAlbum));

  /// Opt-in camera flow. Nothing is saved before the final result is accepted.
  static Future<PhotoPickerResult> openCamera(
    BuildContext context, {
    PhotoMediaMode captureMode = PhotoMediaMode.photoOnly,
    bool allowEditing = false,
    bool saveToAlbum = false,
    String confirmText = '使用',
    PhotoEditorOptions editorOptions = const PhotoEditorOptions(),
    PhotoOutputOptions outputOptions = const PhotoOutputOptions(),
    Duration minRecordingDuration = Duration.zero,
    Duration maxRecordingDuration = const Duration(minutes: 1),
    Future<void> Function(List<PhotoItem>)? validateSelection,
  }) =>
      openPhotoPicker(context,
          bridge: _bridge,
          cameraSession: true,
          cameraOnly: true,
          validateSelection: validateSelection,
          options: PhotoPickerOptions(
              maxCount: 1,
              allowEditing: allowEditing,
              saveCapturedToAlbum: saveToAlbum,
              confirmText: confirmText,
              captureMode: captureMode,
              minRecordingDuration: minRecordingDuration,
              maxRecordingDuration: maxRecordingDuration,
              editorOptions: editorOptions,
              outputOptions: outputOptions));

  /// Reclaim only expired, inactive, ownership-marked temporary edit sessions.
  /// Original media, durable packages and unmarked legacy edits are excluded.
  static Future<int> cleanupDrafts(
      {Duration maxAge = const Duration(days: 7)}) async {
    if (maxAge.isNegative) {
      throw const PhotoKitException(
          PhotoKitErrorCode.invalidArgument, '草稿保留时间不能为负数。');
    }
    try {
      final root = await storageDirectory();
      return await EditDraftStore(
              Directory(p.join(root.path, '.photo_kit_drafts')))
          .cleanup(maxAge: maxAge);
    } catch (error) {
      throw _kitError(error, fallback: PhotoKitErrorCode.storageFailure);
    }
  }

  /// An app-private persistent directory. The caller owns persisted packages
  /// and decides when to delete them. This directory is not the system album.
  static Future<Directory> storageDirectory() async {
    try {
      return await _bridge.exportDirectory();
    } catch (error) {
      throw _kitError(error, fallback: PhotoKitErrorCode.storageFailure);
    }
  }
}

Future<PhotoPickerResult> capturePhotoResult(MediaBridge bridge,
    {bool saveToAlbum = false,
    PhotoMediaMode captureMode = PhotoMediaMode.photoOnly,
    Duration maxRecordingDuration = const Duration(minutes: 1)}) async {
  final options = PhotoPickerOptions(
      captureMode: captureMode, maxRecordingDuration: maxRecordingDuration);
  _validateOptions(options);
  EditDraftSession? session;
  PhotoPickerResult? result;
  try {
    final root = await bridge.exportDirectory();
    session =
        await EditDraftStore(Directory(p.join(root.path, '.photo_kit_drafts')))
            .createSession();
    final owner = session;
    return await bridge.withEditDirectory(owner.directory, () async {
      final selected = await bridge.capturePhoto(saveToAlbum: saveToAlbum);
      if (selected == null) return const PhotoPickerResult.cancelled();
      result = createPhotoPickerResult(
          [PreparedPhoto(selected: selected, media: selected.capture!)], bridge,
          drafts: {owner});
      await _validatePreparedResult(result!);
      return result!;
    }, options: options);
  } catch (error) {
    await result?.dispose();
    throw _kitError(error);
  } finally {
    await session?.release();
  }
}

void _validateOptions(PhotoPickerOptions options) {
  if (!options.outputOptions.isValid ||
      options.editorOptions?.isValid == false) {
    throw const PhotoKitException(
        PhotoKitErrorCode.invalidArgument, '编辑工具、裁剪比例、压缩质量或文件上限无效。');
  }
  if (options.requireStillCropOnConfirm && !options.allowEditing) {
    throw const PhotoKitException(
        PhotoKitErrorCode.invalidArgument, '启用静态照片确认裁剪时必须允许编辑。');
  }
  if (options.maxCount < 1 ||
      (!options.allowExtendedLimits && options.maxCount > 9) ||
      options.confirmText.trim().isEmpty) {
    throw const PhotoKitException(
        PhotoKitErrorCode.invalidArgument, '选择数量必须为 1 到 9，确认文案不能为空。');
  }
  if ((options.maxVideoBytes != null && options.maxVideoBytes! <= 0) ||
      (options.maxVideoDuration != null &&
          options.maxVideoDuration!.inMilliseconds < 1) ||
      options.minRecordingDuration.isNegative ||
      options.minRecordingDuration > options.maxRecordingDuration ||
      options.maxRecordingDuration.inMilliseconds < 1 ||
      (!options.allowExtendedLimits &&
          options.maxRecordingDuration.inMilliseconds > 0x7fffffff)) {
    throw const PhotoKitException(PhotoKitErrorCode.invalidArgument,
        '视频大小和时长限制须为正值，录制时限须在 1 至 2147483647 毫秒内。');
  }
}

/// Keep this picker open while its prepared files are being uploaded.
Future<PhotoPickerResult> openUploadingPhotoPicker(BuildContext context,
        {required PhotoPickerOptions options,
        MediaBridge? bridge,
        required Future<void> Function(List<PhotoItem>, PhotoPreparation)
            uploadSelection}) =>
    openPhotoPicker(context,
        bridge: bridge ?? PhotoPicker._bridge,
        options: options,
        uploadSelection: uploadSelection);

/// Internal injection point; business callers use PhotoPicker.open.
Future<PhotoPickerResult> openPhotoPicker(BuildContext context,
    {required MediaBridge bridge,
    PhotoPickerOptions options = const PhotoPickerOptions(),
    List<PhotoItem> initialSelection = const [],
    int? reviewInitialIndex,
    Future<void> Function(List<PhotoItem>)? validateSelection,
    Future<void> Function(List<PhotoItem>, PhotoPreparation)? uploadSelection,
    bool cameraSession = false,
    bool cameraOnly = false}) async {
  final borrowed = <_DraftBorrow>[];
  EditDraftSession? session;
  PhotoPickerResult? prepared;
  PhotoPickerResult? output;
  try {
    _validateOptions(options);
    if (cameraSession &&
        options.minRecordingDuration.inMilliseconds >=
            options.maxRecordingDuration.inMilliseconds) {
      throw const PhotoKitException(
          PhotoKitErrorCode.invalidArgument, '最短录像时间必须小于最长录像时间。');
    }
    if (initialSelection.length > options.maxCount) {
      throw const PhotoKitException(
          PhotoKitErrorCode.invalidArgument, '已有选择超过本次上限。');
    }
    // Borrow synchronously before any I/O, so disposing the old result while
    // this picker is opening cannot delete inherited edits.
    final owners = initialSelection
        .map((item) => item._lifetime)
        .whereType<_ResultLifetime>()
        .toSet();
    for (final owner in owners) {
      borrowed.add(owner.borrow());
    }
    final selected = <SelectedAsset>[];
    for (final item in initialSelection) {
      if (item._selected == null) {
        throw PhotoKitException(
            PhotoKitErrorCode.sourceUnavailable, '持久化照片包可用于展示和上传；重新编辑需从相册重新选择。',
            assetId: item.sourceId);
      }
      if (reviewInitialIndex == null) {
        if (item.captureInfo == null) {
          _validateAlbumItem(item, options);
        } else {
          final video = item.kind == PhotoKind.video;
          if (!options.albumMode.allows(video: video) &&
              !(options.enableCamera &&
                  options.captureMode.allows(video: video))) {
            throw PhotoKitException(
                PhotoKitErrorCode.invalidArgument, '已有拍摄项不符合本次媒体类型。',
                assetId: item.sourceId);
          }
        }
      }
      selected.add(item._selected);
    }
    final root = await bridge.exportDirectory();
    final store =
        EditDraftStore(Directory(p.join(root.path, '.photo_kit_drafts')));
    // Housekeeping failure must not block access to the user's photos. The
    // explicit cleanupDrafts API remains available to report storage failures.
    try {
      await store.cleanup();
    } catch (_) {/* retry on the next visit */}
    session = await store.createSession();
    final activeSession = session;
    final candidates = <EditDraftSession>{
      activeSession,
      for (final item in initialSelection) ...item._drafts
    };
    final operationBridge = reviewInitialIndex == null
        ? bridge
        : _ReviewMediaBridge(bridge, {
            for (final item in initialSelection)
              if (item._media?.metadata['source'] == 'currentAlbumImage' ||
                  item._media?.metadata['source'] == 'currentAlbumMedia' ||
                  item._selected?.capture != null)
                item.sourceId: item._media!,
          });
    final service = PhotoSubmissionService();
    final confirmedCrops =
        uploadSelection != null && options.requireStillCropOnConfirm
            ? android_album.ConfirmedStillCrops()
            : null;
    final priorOutputs = <String, PhotoItem>{
      if (reviewInitialIndex != null)
        for (final item in initialSelection)
          if (item._outputPolicy != null) item.sourceId: item,
    };
    Future<void> prepareConfirmation(List<SelectedAsset> assets) async {
      PhotoPickerResult? candidate;
      final originals = _OriginalSnapshots();
      final local = options.outputOptions.enabled || priorOutputs.isNotEmpty
          ? _LocalOutput(activeSession)
          : null;
      try {
        if (options.requireCropOnConfirm) {
          final cropped = await android_album.confirmAndroidImageCrops(
              context, operationBridge, assets);
          if (cropped == null) throw const PhotoPreparationCancelled();
          assets = cropped;
        }
        final photos = await service.prepare(assets,
            bridge: operationBridge,
            onProgress: bridge.preparation.advance,
            checkCancelled: bridge.preparation.checkCancelled);
        var protected = await originals.protect(photos, bridge);
        bridge.preparation.checkCancelled();
        if (options.requireStillCropOnConfirm) {
          if (!context.mounted) throw const PhotoPreparationCancelled();
          final cropped = await android_album.confirmStillPhotoCrops(
              context, operationBridge, protected,
              confirmed: confirmedCrops);
          if (cropped == null) throw const PhotoPreparationCancelled();
          protected = cropped;
        }
        candidate = createPhotoPickerResult(protected, bridge,
            drafts: candidates, priorOutputs: priorOutputs);
        candidate._lifetime!.originals = originals;
        if (reviewInitialIndex == null) {
          for (final item
              in candidate.items.where((i) => i.captureInfo == null)) {
            _validateAlbumItem(item, options);
          }
        }
        await _validatePreparedResult(candidate,
            checkCancelled: bridge.preparation.checkCancelled);
        bridge.preparation.checkCancelled();
        if (local != null) {
          candidate =
              await local.prepare(candidate, bridge.preparation.checkCancelled);
          bridge.preparation.checkCancelled();
          await _validatePreparedResult(candidate,
              checkCancelled: bridge.preparation.checkCancelled);
        }
        await validateSelection?.call(candidate.items);
        bridge.preparation.checkCancelled();
        if (uploadSelection != null) {
          final preparation = bridge.preparation;
          while (preparation.pendingAlbumCheck != null) {
            await preparation.waitForRead(preparation.pendingAlbumCheck!);
            preparation.checkCancelled();
          }
          await uploadSelection(candidate.items, preparation);
        }
        await prepared?.dispose();
        bridge.preparation.checkCancelled();
        prepared = candidate;
      } catch (error) {
        await local?.rollback();
        if (candidate == null) {
          await originals.release();
        } else {
          await candidate._lifetime!.releaseQuietly();
        }
        if (uploadSelection != null) bridge.preparation.checkCancelled();
        if (error is PhotoPreparationCancelled ||
            error is PhotoUploadSizeExceeded) {
          rethrow;
        }
        throw _kitError(error, fallback: PhotoKitErrorCode.preparationFailed);
      }
    }

    Future<void>? confirming;
    var closing = false;
    Future<void> confirm(List<SelectedAsset> assets) async {
      if (closing || confirming != null) {
        throw const PhotoKitException(
            PhotoKitErrorCode.busy, '照片选择流程已关闭或正在准备。');
      }
      bridge.preparation
          .begin(assets.length, uploading: uploadSelection != null);
      final operation = prepareConfirmation(assets);
      confirming = operation;
      try {
        await operation;
      } finally {
        confirming = null;
        bridge.preparation.finish();
      }
    }

    return await bridge.withEditDirectory(activeSession.directory, () async {
      try {
        if (!context.mounted) return const PhotoPickerResult.cancelled();
        final route = cameraSession
            ? openCameraSession(context,
                bridge: operationBridge, onConfirm: confirm)
            : cameraOnly
                ? captureAndReviewPhotos(context,
                    bridge: operationBridge,
                    initialSelection: selected,
                    maxSelection: options.maxCount,
                    completionLabel: options.confirmText,
                    saveToAlbum: options.saveCapturedToAlbum,
                    onConfirm: confirm)
                : reviewInitialIndex == null
                    ? bridge.pick(context, selected,
                        maxAssets: options.maxCount,
                        completionLabel: options.confirmText,
                        enableCamera: options.enableCamera,
                        saveCapturedToAlbum: options.saveCapturedToAlbum,
                        onConfirm: confirm)
                    : _openReviewRoute(context,
                        bridge: operationBridge,
                        selected: selected,
                        initialIndex: reviewInitialIndex,
                        completionLabel: options.confirmText,
                        onConfirm: confirm);
        final result = await route;
        if (result == null || (uploadSelection != null && prepared == null)) {
          return const PhotoPickerResult.cancelled();
        }
        if (prepared == null) await confirm(result);
        if (cameraSession && options.saveCapturedToAlbum) {
          prepared = await _saveConfirmedCapture(prepared!);
        }
        // Prune only this visit. Previous results retain their complete snapshots.
        final keep = <String>{
          for (final item in prepared!.items) ...[
            ..._draftPaths(item._selected!, item._media!),
            for (final file in item.deliveryFiles) file.path,
          ]
        };
        try {
          await activeSession.prune(keep);
        } on FileSystemException {
          // Enumeration can fail too. Keep the validated selection; session
          // ownership still protects its files and later cleanup can retry.
        }
        output = prepared;
        return output!;
      } finally {
        closing = true;
        if (uploadSelection != null && confirming != null) {
          bridge.preparation.cancel();
        }
        // A host can remove the route even while confirmation is preparing files.
        // Keep its directory and owners until that work settles, then outer
        // cleanup releases any result produced after cancellation.
        try {
          await confirming;
        } catch (_) {/* the confirmation caller owns the error */}
      }
    }, options: options);
  } catch (error) {
    throw _kitError(error);
  } finally {
    if (!identical(prepared, output)) {
      await prepared?._lifetime?.releaseQuietly();
    }
    if (session != null) {
      try {
        await session.release();
      } catch (_) {/* inactive marker is retried by cleanup */}
    }
    for (final lease in borrowed) {
      await lease.releaseQuietly();
    }
  }
}

void _validateAlbumItem(PhotoItem item, PhotoPickerOptions options) {
  final video = item.kind == PhotoKind.video;
  String? error;
  if (!options.albumMode.allows(video: video)) {
    error = '该媒体类型不在本次相册选择范围内。';
  } else if (video) {
    error = albumVideoLimitError(options,
        bytes: item.deliveryFiles.single.bytes,
        durationMs: item.videoInfo?.durationMs);
  }
  if (error != null) {
    throw PhotoKitException(
        PhotoKitErrorCode.invalidArgument, '${item.name}：$error',
        assetId: item.sourceId);
  }
}

Iterable<String> _draftPaths(SelectedAsset asset, MediaAsset media) sync* {
  if (media.metadata['source'] == 'currentAlbumMedia') {
    yield* media.resources.map((resource) => resource.path);
  }
  if (media.metadata['source'] == 'currentAlbumImage' &&
      media.stillPath != null) {
    yield media.stillPath!;
  }
  if (asset.capture?.videoPath != null) yield asset.capture!.videoPath!;
  if (asset.capture?.stillPath != null) yield asset.capture!.stillPath!;
  if (asset.edit != null) yield asset.edit!.path;
  if (asset.staticCopy != null) yield asset.staticCopy!.path;
}

/// Internal conversion boundary. No platform asset/entity escapes the public API.
PhotoPickerResult createPhotoPickerResult(
    List<PreparedPhoto> photos, MediaBridge bridge,
    {Set<EditDraftSession> drafts = const {},
    Map<String, PhotoItem> priorOutputs = const {}}) {
  if (photos.isEmpty ||
      (photos.length > 9 && !bridge.options.allowExtendedLimits)) {
    throw const PhotoKitException(
        PhotoKitErrorCode.invalidArgument, '可交付照片数量必须为 1 到 9。');
  }
  final items = photos.map((photo) {
    final media = photo.media;
    final selected = photo.selected;
    if (!bridge.options.allowLivePhoto &&
        media.isMotion &&
        selected.displayedCopy == null) {
      throw PhotoKitException(
          PhotoKitErrorCode.incompleteResource, '缺少独立的静态主图。',
          assetId: selected.id);
    }
    final available = media.status != 'unavailable';
    final originals = available
        ? media.resources.where((r) => r.isOriginal).map(_fromResource).toList()
        : <PhotoFile>[];
    final copy = selected.displayedCopy;
    if (media.isVideo && selected.displaysStatic) {
      throw PhotoKitException(
          PhotoKitErrorCode.sourceUnavailable, '视频不能作为已编辑的静态照片交付，请重新选择。',
          assetId: selected.id);
    }
    final List<PhotoFile> delivery;
    final PhotoFile preview;
    if (copy != null) {
      preview = PhotoFile._(
          path: copy.path,
          name: p.basename(copy.path),
          role: PhotoFileRole.image,
          mimeType: 'image/png',
          bytes: copy.bytes,
          isOriginal: false);
      delivery = [preview];
    } else if (media.isVideo && media.canExportOriginals) {
      delivery = [
        _fromResource(
            media.resources.singleWhere((r) => r.path == media.videoPath))
      ];
      preview = _fromResource(
          media.resources.singleWhere((r) => r.path == media.stillPath));
    } else {
      if (selected.displaysStatic || !media.canExportOriginals) {
        throw PhotoKitException(
            PhotoKitErrorCode.incompleteResource, '原始资源不完整，不能交付。',
            assetId: selected.id, retryable: true);
      }
      final primary = media.resources.where((r) =>
          r.role != 'originalContainer' &&
          (r.path == media.stillPath ||
              (media.isMotion && r.path == media.videoPath)));
      delivery = primary.map(_fromResource).toList();
      final previews = media.resources.where((r) => r.path == media.stillPath);
      if (delivery.isEmpty ||
          previews.isEmpty ||
          (media.isMotion && delivery.length < 2)) {
        throw PhotoKitException(
            PhotoKitErrorCode.incompleteResource, '缺少可交付的主图或配对视频。',
            assetId: selected.id, retryable: true);
      }
      preview = _fromResource(previews.first);
    }
    return PhotoItem._(
        sourceId: selected.id,
        outputPolicy: priorOutputs[selected.id]?._outputPolicy ??
            _policyFor(bridge.options),
        name: _safeName(selected.name),
        sourceFormat: switch (media.format) {
          'still' => PhotoSourceFormat.still,
          'video' => PhotoSourceFormat.video,
          'livePhoto' => PhotoSourceFormat.appleLivePhoto,
          'motionPhoto' => PhotoSourceFormat.androidMotionPhoto,
          'movingPhoto' => PhotoSourceFormat.ohosMovingPhoto,
          _ => PhotoSourceFormat.unknown
        },
        kind: media.isVideo
            ? PhotoKind.video
            : copy != null || !media.isMotion
                ? PhotoKind.still
                : PhotoKind.live,
        isEdited: selected.edit != null,
        isTemporary: true,
        videoInfoVerified: true,
        captureInfo: selected.capture == null
            ? null
            : PhotoCaptureInfo(
                saveRequested:
                    selected.capture!.metadata['albumSaveRequested'] == true,
                savedToAlbum: selected.capture!.metadata['albumSaved'] == true,
                saveError:
                    selected.capture!.metadata['albumSaveError'] as String?),
        videoInfo: copy == null && (media.isMotion || media.isVideo)
            ? PhotoVideoInfo.fromMetadata(media.metadata,
                mimeType: delivery
                    .where((f) => f.role == PhotoFileRole.video)
                    .firstOrNull
                    ?.mimeType)
            : null,
        deliveryFiles: delivery,
        originalFiles: originals,
        previewFile: preview,
        selected: selected,
        drafts: drafts
            .where((session) => _draftPaths(selected, media).any((path) =>
                p.isWithin(
                    p.absolute(session.directory.path), p.absolute(path))))
            .toSet(),
        media: media,
        bridge: bridge);
  }).toList();
  return PhotoPickerResult._(items, originalSelected: bridge.originalSelected);
}

PhotoFile _fromResource(MediaResource r) => PhotoFile._(
    path: r.path,
    name: _safeName(r.name),
    role: r.role == 'originalContainer'
        ? PhotoFileRole.container
        : r.mimeType.startsWith('image/')
            ? PhotoFileRole.image
            : r.mimeType.startsWith('video/')
                ? PhotoFileRole.video
                : PhotoFileRole.other,
    mimeType: r.mimeType,
    bytes: r.bytes,
    isOriginal: r.isOriginal);
