import 'dart:async';

import 'package:flutter/foundation.dart';

/// Per-picker progress shared by the grid, camera review and editable preview.
class PhotoPreparation extends ChangeNotifier {
  Completer<void>? _cancelled;
  int current = 0;
  int total = 0;
  bool isCancelled = false;
  bool get isActive => total > 0;
  String get label => isCancelled ? '正在取消…' : '正在准备 $current/$total…';

  void begin(int count) {
    _cancelled = Completer<void>();
    total = count;
    current = 1;
    isCancelled = false;
    notifyListeners();
  }

  void advance(int index) {
    checkCancelled();
    if (index == current) return;
    current = index;
    notifyListeners();
  }

  void cancel() {
    if (!isActive || isCancelled) return;
    isCancelled = true;
    _cancelled?.complete();
    notifyListeners();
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
    current = 0;
    isCancelled = false;
    notifyListeners();
  }
}

class PhotoPreparationCancelled implements Exception {
  const PhotoPreparationCancelled();
}
