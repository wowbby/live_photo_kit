part of 'photo_picker.dart';

enum PhotoKitErrorCode {
  permissionDenied,
  busy,
  unsupported,
  invalidArgument,
  sourceUnavailable,
  incompleteResource,
  preparationFailed,
  storageFailure,
  invalidPackage,
  platformFailure,
}

class PhotoKitException implements Exception {
  const PhotoKitException(this.code, this.message,
      {this.retryable = false, this.assetId, this.cause});
  final PhotoKitErrorCode code;
  final String message;
  final bool retryable;
  final String? assetId;
  final Object? cause;
  @override
  String toString() => message;
}

/// The upload attempts have ended. Keep the picker open for a new attempt.
class PhotoUploadFailed extends PhotoKitException {
  static const text = '上传失败，请重试';
  const PhotoUploadFailed({Object? cause})
      : super(PhotoKitErrorCode.preparationFailed, text,
            retryable: true, cause: cause);
}

PhotoKitException _kitError(Object error,
    {PhotoKitErrorCode fallback = PhotoKitErrorCode.platformFailure,
    String? assetId}) {
  if (error is PhotoKitException) return error;
  if (error is PhotoPreparationException) {
    return _kitError(error.cause,
        fallback: PhotoKitErrorCode.preparationFailed, assetId: error.assetId);
  }
  if (error is PhotoResourceException) {
    final code = error.status == 'unsupported'
        ? PhotoKitErrorCode.unsupported
        : error.status == 'unavailable'
            ? PhotoKitErrorCode.sourceUnavailable
            : PhotoKitErrorCode.incompleteResource;
    return PhotoKitException(code, error.message,
        retryable: code != PhotoKitErrorCode.unsupported,
        assetId: error.assetId,
        cause: error);
  }
  if (error is MissingPluginException) {
    return PhotoKitException(PhotoKitErrorCode.unsupported, '当前宿主尚未注册照片插件。',
        cause: error);
  }
  if (error is PlatformException) {
    final code = switch (error.code) {
      'permission_denied' ||
      'permission_required' ||
      'original_permission_denied' =>
        PhotoKitErrorCode.permissionDenied,
      'picker_busy' || 'busy' => PhotoKitErrorCode.busy,
      'unsupported' ||
      'camera_unavailable' ||
      'capture_unavailable' =>
        PhotoKitErrorCode.unsupported,
      'video_too_large' ||
      'invalid_selection_limit' ||
      'selection_limit' ||
      'invalid_argument' ||
      'invalid_arguments' ||
      'invalid_asset' =>
        PhotoKitErrorCode.invalidArgument,
      'source_changed' ||
      'resource_unavailable' ||
      'asset_unavailable' ||
      'activity_unavailable' ||
      'capture_cancelled' ||
      'not_found' ||
      'unavailable' ||
      'preview_unavailable' ||
      'resource_timeout' =>
        PhotoKitErrorCode.sourceUnavailable,
      'storage_failed' || 'cache_full' => PhotoKitErrorCode.storageFailure,
      'capture_failed' => PhotoKitErrorCode.preparationFailed,
      'incomplete' => PhotoKitErrorCode.incompleteResource,
      _ => fallback,
    };
    return PhotoKitException(code, error.message ?? '媒体操作失败。',
        retryable: error.code == 'cache_full' ||
            code == PhotoKitErrorCode.sourceUnavailable ||
            code == PhotoKitErrorCode.busy ||
            code == PhotoKitErrorCode.incompleteResource,
        assetId: assetId,
        cause: error);
  }
  return PhotoKitException(fallback, error.toString(),
      assetId: assetId, cause: error);
}
