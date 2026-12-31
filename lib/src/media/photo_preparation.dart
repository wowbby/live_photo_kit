import 'dart:async';

import 'package:flutter/foundation.dart';

/// Per-picker progress shared by the grid, camera review and editable preview.
class PhotoPreparation extends ChangeNotifier {
  Completer<void>? _cancelled;

  // Owned by the gallery visit. A resume check can start before confirmation
  // or while the user is finishing a crop, and outlive a cancelled attempt.
  Future<void>? pendingAlbumCheck;

  int current = 0;
  int total = 0;
  bool isCancelled = false;
  bool isUploading = false;
  int _uploaded = 0;
  int? _percent;
  int get uploaded => _uploaded;

  // Byte updates should repaint the bar without rebuilding the album grid.
  final _photoProgress = ValueNotifier<double>(0);
  ValueListenable<double> get photoProgress => _photoProgress;
  double get uploadFraction => _photoProgress.value;

  Future<void>? get whenCancelled => _cancelled?.future;
  bool get isActive => total > 0;
  String get label {
    if (isCancelled) return '正在取消…';
    if (!isUploading) return '正在准备 $current/$total…';
    if (total > 1 && _uploaded > 0) return '正在上传… $_uploaded/$total';
    if (total == 1 && _percent != null) return '正在上传… $_percent%';
    return '正在上传…';
  }

  void begin(int count, {bool uploading = false}) {
    isUploading = uploading;
    _uploaded = 0;
    _percent = null;
    _cancelled = Completer<void>();
    total = count;
    current = 1;
    isCancelled = false;
    _photoProgress.value = 0;
    notifyListeners();
  }

  void advance(int index) {
    checkCancelled();
    if (index == current) return;
    current = index;
    if (!isUploading) notifyListeners();
  }

  void reportUpload(
      {required int completed, int? percent, int nextPhotoPercent = 0}) {
    if (!isActive || !isUploading || isCancelled) return;
    final count = completed.clamp(_uploaded, total);
    final value = percent?.clamp(0, 100) ?? _percent;
    final changed = count != _uploaded || value != _percent;
    _uploaded = count;
    _percent = value;
    final fraction = count == total
        ? 1.0
        : (count + nextPhotoPercent.clamp(0, 99) / 100) / total;
    if (fraction > uploadFraction) _photoProgress.value = fraction;
    if (changed) notifyListeners();
  }

  void cancel() => _cancel(notify: true);

  /// Complete this page's cancellation before releasing it. Other mounted
  /// routes can only rebuild after the framework finishes unmounting widgets.
  void cancelUploadOnRemoval() {
    if (!isUploading || isCancelled) return;
    final attempt = _cancelled;
    _cancel(notify: false);
    scheduleMicrotask(() {
      if (identical(_cancelled, attempt) && isCancelled) notifyListeners();
    });
  }

  void _cancel({required bool notify}) {
    if (!isActive || isCancelled) return;
    isCancelled = true;
    _cancelled?.complete();
    if (notify) notifyListeners();
  }

  // Native inspection may be shared with another preview. Stop waiting for
  // it without cancelling that reader or writing any further draft files.
  Future<T> waitForRead<T>(Future<T> read) {
    final cancellation = _cancelled;
    if (cancellation == null) return read;
    return Future.any([
      read,
      cancellation.future
          .then<T>((_) => throw const PhotoPreparationCancelled())
    ]);
  }

  void checkCancelled() {
    if (isCancelled) throw const PhotoPreparationCancelled();
  }

  void finish() {
    _cancelled = null;
    total = 0;
    isUploading = false;
    current = 0;
    isCancelled = false;
    _photoProgress.value = 0;
    notifyListeners();
  }

  @override
  void dispose() {
    _photoProgress.dispose();
    super.dispose();
  }
}

class PhotoUploadSizeExceeded implements Exception {
  const PhotoUploadSizeExceeded();

  @override
  String toString() => '超过单次可上传的照片大小上限';
}

class PhotoPreparationCancelled implements Exception {
  const PhotoPreparationCancelled();
}
