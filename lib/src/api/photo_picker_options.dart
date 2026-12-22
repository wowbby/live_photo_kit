import 'package:flutter/widgets.dart' show ValueChanged, WidgetBuilder;

import 'camera_options.dart';
import 'photo_crop_ratio.dart';
export 'camera_options.dart';
export 'photo_crop_ratio.dart';

/// Media types offered by a single entry point. Photos include live photos.
enum PhotoMediaMode {
  photoOnly,
  videoOnly,
  photoAndVideo;

  bool allows({required bool video}) =>
      video ? this != photoOnly : this != videoOnly;
}

class PhotoPickerOptions {
  const PhotoPickerOptions(
      {this.maxCount = 9,
      this.confirmText = '完成',
      this.allowEditing = true,
      this.allowLivePhoto = true,
      this.allowDoodle = false,
      this.allowText = false,
      this.editorOptions,
      this.outputOptions = const PhotoOutputOptions(),
      this.enableCamera = false,
      this.albumMode = PhotoMediaMode.photoOnly,
      this.photoWallAlbum = false,
      this.usePhotoWallGrid = false,
      this.captureMode = PhotoMediaMode.photoOnly,
      this.currentAlbumImages = false,
      this.currentIOSAlbumMedia = false,
      this.embeddedInHostRoute = false,
      this.onAlbumWillClose,
      this.showOriginalChoice = false,
      this.requireCropOnConfirm = false,
      this.requireStillCropOnConfirm = false,
      this.defaultCropRatio,
      this.selectionEnabled = true,
      this.allowExtendedLimits = false,
      this.ohosAlbumRequestId,
      this.uploadIndicatorBuilder,
      this.showUploadFailureToast,
      this.minRecordingDuration = Duration.zero,
      this.capturePreset,
      this.maxVideoBytes,
      this.maxVideoDuration,
      this.maxRecordingDuration = const Duration(minutes: 1),
      this.saveCapturedToAlbum = false});

  final PhotoEditorOptions? editorOptions;
  final PhotoOutputOptions outputOptions;

  /// Show a camera entry in the album picker. Captures share [maxCount].
  final bool enableCamera;

  /// The surrounding host already supplies the initial album page transition.
  final bool embeddedInHostRoute;

  /// Lets an embedded photo-wall host retain the last album frame for its own
  /// exit transition. Invoked only on a terminal back or successful confirmation.
  final Future<void> Function()? onAlbumWillClose;

  /// Offer editing controls in the picker and capture preview.
  final bool allowEditing;

  /// Deliver album Live Photos as a single still when disabled; videos stay videos.
  final bool allowLivePhoto;

  /// Independently opt in to freehand drawing and text annotations in the editor.
  final bool allowDoodle, allowText;

  /// The album and camera may offer different media types.
  final PhotoMediaMode albumMode, captureMode;

  /// Use the photo wall's image list and upload actions on the album screen.
  final bool photoWallAlbum;

  /// Opt into the three-column gallery and bottom-right check marks without
  /// enabling wall uploads or changing selection and confirmation behavior.
  /// HarmonyOS uses the system picker when full library access is unavailable.
  final bool usePhotoWallGrid;

  /// Use the current still rendition, as displayed by the system album.
  final bool currentAlbumImages;

  /// Spinner for standard uploads. The photo wall uses its own progress bar.
  final WidgetBuilder? uploadIndicatorBuilder;

  /// Lets the host display a centered toast above any native album overlays.
  final ValueChanged<String>? showUploadFailureToast;

  /// Use the current Photos rendition for stills, paired Live Photos and videos.
  final bool currentIOSAlbumMedia;
  final bool showOriginalChoice, requireCropOnConfirm, selectionEnabled;

  /// Open the editor at this ratio for a new edit. Existing edits keep their crop.
  final PhotoCropRatio? defaultCropRatio;

  /// Start in crop mode on confirmation of each unedited ordinary still photo.
  /// Requires [allowEditing].
  /// Live photos, videos and previously accepted static copies retain their delivery.
  final bool requireStillCropOnConfirm;

  /// Allow a host with an existing larger selection or recording limit to pass it through.
  final bool allowExtendedLimits;

  /// Request owning OS album grants when the native host reads selected originals.
  final String? ohosAlbumRequestId;
  final Duration minRecordingDuration;
  final String? capturePreset;

  /// Inclusive limits per standalone album video. Live photos and recordings
  /// are exempt. A null value leaves that dimension unrestricted.
  final int? maxVideoBytes;
  final Duration? maxVideoDuration;

  /// Inclusive time limit for a new recording, in milliseconds.
  final Duration maxRecordingDuration;

  /// Save the confirmed camera original to the system album. Editing and picker
  /// cancellation do not overwrite or remove that saved original. Defaults off.
  final bool saveCapturedToAlbum;
  final int maxCount;
  final String confirmText;
}

/// Applied to original standalone album videos before confirming delivery.
String? albumVideoLimitError(PhotoPickerOptions options,
    {required int bytes, required int? durationMs}) {
  final maxBytes = options.maxVideoBytes;
  final maxDuration = options.maxVideoDuration;
  if (maxBytes != null && bytes > maxBytes) {
    final limit = maxBytes % (1024 * 1024) == 0
        ? '${maxBytes ~/ (1024 * 1024)} MiB'
        : '$maxBytes 字节';
    return '视频大小超过 $limit，请选择其他视频。';
  }
  if (maxDuration != null &&
      (durationMs == null || durationMs > maxDuration.inMilliseconds)) {
    return durationMs == null
        ? '无法确认视频时长，请选择其他视频。'
        : '视频时长超过 ${maxDuration.inMilliseconds / 1000} 秒，请选择其他视频。';
  }
  return null;
}
