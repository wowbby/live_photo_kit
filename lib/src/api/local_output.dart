part of 'photo_picker.dart';

const _localMedia = MethodChannel('live_photo_kit/media');

// Retain only the per-file limits. A subsequent review can combine results
// from separate visits without retaining their callbacks or page contexts.
typedef _OutputPolicy = ({
  PhotoOutputOptions output,
  Duration minRecordingDuration,
  Duration maxRecordingDuration,
  Duration? maxVideoDuration,
});

_OutputPolicy? _policyFor(PhotoPickerOptions options) =>
    options.outputOptions.enabled
        ? (
            output: options.outputOptions,
            minRecordingDuration: options.minRecordingDuration,
            maxRecordingDuration: options.maxRecordingDuration,
            maxVideoDuration: options.maxVideoDuration,
          )
        : null;

/// Each attempt gets a private job. The native adapters never receive original
/// file paths as destinations, even on a second confirmation after an error.
class _LocalOutput {
  _LocalOutput(this.session);
  final EditDraftSession session;
  final List<Directory> _jobs = [];

  Future<void> rollback() async {
    for (final directory in _jobs) {
      try {
        await directory.delete(recursive: true);
      } on FileSystemException {
        // The owning draft session retries on prune/release.
      }
    }
  }

  Future<PhotoPickerResult> prepare(
      PhotoPickerResult source, void Function() checkCancelled) async {
    final result = <PhotoItem>[];
    for (final item in source.items) {
      checkCancelled();
      // Never transcode, separate or silently disable an intact Live Photo.
      final policy = item._outputPolicy;
      result.add(item.kind == PhotoKind.live || policy == null
          ? item
          : await _prepareItem(item, policy));
    }
    return _replaceItems(source, result);
  }

  Future<PhotoItem> _prepareItem(PhotoItem item, _OutputPolicy options) async {
    final policy = options.output;
    final video = item.kind == PhotoKind.video;
    final captured = item.captureInfo != null;
    final source = item.deliveryFiles.single;
    final maxBytes = video
        ? (captured ? policy.maxRecordingBytes : null) ?? policy.maxVideoBytes
        : policy.maxImageBytes;
    final compress =
        video ? policy.enableVideoCompression : policy.enableImageCompression;
    final resize = !video &&
        (policy.maxImageWidth != null || policy.maxImageHeight != null);
    final label = video ? '视频' : '图片';
    void checkBytes(int bytes, {required bool processed}) {
      if (maxBytes != null && bytes > maxBytes) {
        final size = maxBytes % 1048576 == 0
            ? '${maxBytes ~/ 1048576} MiB'
            : '$maxBytes 字节';
        throw PhotoKitException(PhotoKitErrorCode.invalidArgument,
            '$label${processed ? "压缩后仍" : ""}超过 $size，请重新选择或拍摄。',
            retryable: true, assetId: item.sourceId);
      }
    }

    if (!compress ||
        (!resize && maxBytes != null && source.bytes <= maxBytes)) {
      checkBytes(source.bytes, processed: false);
      if (resize) {
        final data = await ui.ImmutableBuffer.fromFilePath(source.path);
        try {
          final image = await ui.ImageDescriptor.encoded(data);
          try {
            _checkDimensions(policy, image.width, image.height);
          } finally {
            image.dispose();
          }
        } finally {
          data.dispose();
        }
      }
      return item;
    }

    final folder = await session.directory.createTemp('photo_edit_output_');
    _jobs.add(folder);
    final name = video ? 'delivery.mp4' : 'delivery.jpg';
    final output = File(p.join(folder.path, name));
    final info = await _localMedia
        .invokeMapMethod<String, dynamic>('prepareLocalMedia', {
      'sourcePath': source.path,
      'outputPath': output.path,
      'isVideo': video,
      'imageQuality': policy.imageQuality,
      'videoQuality': policy.videoQuality.name,
      if (maxBytes != null) 'maxBytes': maxBytes,
      if (!video && policy.maxImageWidth != null)
        'maxWidth': policy.maxImageWidth,
      if (!video && policy.maxImageHeight != null)
        'maxHeight': policy.maxImageHeight,
    });
    if (info == null ||
        await FileSystemEntity.type(output.path, followLinks: false) !=
            FileSystemEntityType.file ||
        await output.length() == 0) {
      throw const PhotoKitException(
          PhotoKitErrorCode.preparationFailed, '无法生成压缩文件，请重试。');
    }
    final bytes = await output.length();
    // A tiny PNG or already encoded MP4 can grow during transcoding. Keep the
    // same validated input (including any edits) when no resize was requested.
    if (!resize &&
        bytes > source.bytes &&
        (maxBytes == null || source.bytes <= maxBytes)) {
      return item;
    }
    checkBytes(bytes, processed: true);
    final width = info['width'] as int?;
    final height = info['height'] as int?;
    if (width == null || height == null || width <= 0 || height <= 0) {
      throw const PhotoKitException(
          PhotoKitErrorCode.preparationFailed, '无法确认压缩文件尺寸。');
    }
    PhotoVideoInfo? videoInfo;
    if (video) {
      videoInfo = PhotoVideoInfo.fromMetadata({...info, 'codec': 'h264'},
          mimeType: 'video/mp4');
      final ms = videoInfo.durationMs;
      final limit =
          captured ? options.maxRecordingDuration : options.maxVideoDuration;
      if (ms == null ||
          ms <= 0 ||
          (limit != null && ms > limit.inMilliseconds) ||
          (captured && ms < options.minRecordingDuration.inMilliseconds) ||
          (item.videoInfo?.hasAudio == true && videoInfo.hasAudio != true)) {
        throw const PhotoKitException(
            PhotoKitErrorCode.preparationFailed, '压缩后的视频时长或音轨不符合要求，请重新选择或拍摄。');
      }
    } else {
      _checkDimensions(policy, width, height);
    }
    final file = PhotoFile._(
        path: output.path,
        name: name,
        role: source.role,
        mimeType: video ? 'video/mp4' : 'image/jpeg',
        bytes: bytes,
        isOriginal: false);
    return _copyItem(item,
        file: file, videoInfo: videoInfo, extraDraft: session);
  }

  void _checkDimensions(PhotoOutputOptions policy, int width, int height) {
    if (width > (policy.maxImageWidth ?? width) ||
        height > (policy.maxImageHeight ?? height)) {
      throw const PhotoKitException(
          PhotoKitErrorCode.invalidArgument, '图片尺寸超过限制，请裁剪或重新选择。',
          retryable: true);
    }
  }
}

PhotoItem _copyItem(PhotoItem source,
        {PhotoFile? file,
        PhotoVideoInfo? videoInfo,
        PhotoCaptureInfo? captureInfo,
        EditDraftSession? extraDraft}) =>
    PhotoItem._(
        sourceId: source.sourceId,
        name: source.name,
        sourceFormat: source.sourceFormat,
        kind: source.kind,
        isEdited: source.isEdited,
        isTemporary: true,
        deliveryFiles: file == null ? source.deliveryFiles : [file],
        originalFiles: source.originalFiles,
        previewFile: source.kind == PhotoKind.still && file != null
            ? file
            : source.previewFile,
        captureInfo: captureInfo ?? source.captureInfo,
        videoInfo: videoInfo ?? source.videoInfo,
        videoInfoVerified: source.videoInfoVerified,
        selected: source._selected,
        media: source._media,
        bridge: source._bridge,
        outputPolicy: source._outputPolicy,
        drafts: {...source._drafts, if (extraDraft != null) extraDraft});

// Acquire all new draft references before transferring the original snapshots.
Future<PhotoPickerResult> _replaceItems(
    PhotoPickerResult prior, List<PhotoItem> items) async {
  final next =
      PhotoPickerResult._(items, originalSelected: prior.originalSelected);
  next._lifetime!.originals = prior._lifetime!.originals;
  prior._lifetime!.originals = null;
  await prior._lifetime!.releaseQuietly();
  return next;
}

Future<PhotoPickerResult> _saveConfirmedCapture(
    PhotoPickerResult result) async {
  final item = result.items.single;
  String? error;
  try {
    final saved = await _localMedia.invokeMethod<bool>('saveConfirmedMedia', {
      'sourcePath': item.deliveryFiles.single.path,
      'isVideo': item.kind == PhotoKind.video,
    });
    if (saved != true) error = '未保存到系统相册';
  } catch (e) {
    error = _kitError(e).message;
  }
  // A subsequent review reconstructs captureInfo from the retained asset.
  item._selected?.capture?.metadata.addAll({
    'albumSaveRequested': true,
    'albumSaved': error == null,
    'albumSaveError': error,
  });
  return _replaceItems(result, [
    _copyItem(item,
        captureInfo: PhotoCaptureInfo(
            saveRequested: true, savedToAlbum: error == null, saveError: error))
  ]);
}
