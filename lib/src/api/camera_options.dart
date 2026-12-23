import 'package:flutter/widgets.dart';

import '../media_colors.dart';
import 'photo_crop_ratio.dart';

/// Order and visibility are both defined by [PhotoEditorOptions.tools].
enum PhotoEditorTool { crop, rotate, mirror, undo, redo }

enum PhotoVideoQuality { low, medium, high }

/// Optional editor for local captures and non-wall album visits. The legacy
/// editor and the H5 photo wall keep their own defaults when this is omitted.
class PhotoEditorOptions {
  const PhotoEditorOptions({
    this.tools = PhotoEditorTool.values,
    this.cropRatios = PhotoCropRatio.values,
    this.defaultCropRatio,
    this.lockCropRatio = false,
    this.startInCropMode = false,
    this.retakeText = '重拍',
    this.cancelText = '取消',
    this.applyText = '完成',
    this.accent = MediaColors.accent,
    this.background = const Color(0xff000000),
    this.foreground = const Color(0xffffffff),
    this.icons = const {},
  });

  final List<PhotoEditorTool> tools;
  final List<PhotoCropRatio> cropRatios;

  /// Initial crop tool selection. No implicit trim before the tool is opened.
  final PhotoCropRatio? defaultCropRatio;
  final bool lockCropRatio, startInCropMode;
  final String retakeText, cancelText, applyText;
  final Color accent, background, foreground;
  final Map<PhotoEditorTool, IconData> icons;

  bool get isValid {
    final crop = tools.contains(PhotoEditorTool.crop);
    return tools.toSet().length == tools.length &&
        cropRatios.toSet().length == cropRatios.length &&
        (!crop || cropRatios.isNotEmpty) &&
        (defaultCropRatio == null || cropRatios.contains(defaultCropRatio)) &&
        (!lockCropRatio ||
            (crop && (defaultCropRatio != null || cropRatios.length == 1))) &&
        (!startInCropMode || crop) &&
        [retakeText, cancelText, applyText].every((t) => t.trim().isNotEmpty);
  }
}

/// Limits on final local files. Album source filters are independent, so
/// callers can offer large originals and limit their compressed copies.
/// A retained Live Photo is always delivered as its original pair.
class PhotoOutputOptions {
  const PhotoOutputOptions({
    this.enableImageCompression = false,
    this.enableVideoCompression = false,
    this.imageQuality = 90,
    this.videoQuality = PhotoVideoQuality.medium,
    this.maxImageBytes,
    this.maxImageWidth,
    this.maxImageHeight,
    this.maxVideoBytes,
    this.maxRecordingBytes,
  });

  final bool enableImageCompression, enableVideoCompression;
  final int imageQuality;
  final PhotoVideoQuality videoQuality;
  final int? maxImageBytes, maxImageWidth, maxImageHeight;

  /// Per standalone album video. Also applies to recordings without an override.
  final int? maxVideoBytes;
  final int? maxRecordingBytes;

  bool get isValid =>
      imageQuality >= 1 &&
      imageQuality <= 100 &&
      [
        maxImageBytes,
        maxImageWidth,
        maxImageHeight,
        maxVideoBytes,
        maxRecordingBytes
      ].whereType<int>().every((value) => value > 0);
  bool get enabled =>
      enableImageCompression ||
      enableVideoCompression ||
      maxImageBytes != null ||
      maxImageWidth != null ||
      maxImageHeight != null ||
      maxVideoBytes != null ||
      maxRecordingBytes != null;
}
