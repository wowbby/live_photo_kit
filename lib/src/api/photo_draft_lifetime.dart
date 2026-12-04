part of 'photo_picker.dart';

/// Owns the native versions backing a result, including during validation
/// before the immutable public items are created.
class _OriginalSnapshots {
  final _release = Completer<void>();
  final _holds = <Future<void>>[];

  Future<List<PreparedPhoto>> protect(
      List<PreparedPhoto> photos, MediaBridge bridge) async {
    final protected = <PreparedPhoto>[];
    for (final photo in photos) {
      bridge.preparation.checkCancelled();
      final media = photo.media;
      if (photo.selected.capture != null ||
          media.status == 'unavailable' ||
          !media.resources.any((r) => r.isOriginal)) {
        protected.add(photo);
        continue;
      }
      final acquired = Completer<void>();
      final hold = bridge.withRetainedResources(media, () {
        acquired.complete();
        return _release.future;
      }).then<void>((_) {}, onError: (Object error, StackTrace stack) {
        if (!acquired.isCompleted) acquired.completeError(error, stack);
      });
      _holds.add(hold);
      try {
        await acquired.future;
        protected.add(photo);
      } catch (error) {
        if (photo.selected.displayedCopy == null) {
          throw _kitError(error,
              fallback: PhotoKitErrorCode.sourceUnavailable,
              assetId: photo.selected.id);
        }
        // This edit/cover has independent bytes. Keep its source format but
        // expose only the copy that remains available for default persistence.
        protected.add(PreparedPhoto(
            selected: photo.selected,
            media: MediaAsset.fromMap({
              ...media.toMap(),
              'status': 'unavailable',
              'stillPath': null,
              'videoPath': null,
              'resources': [],
              'canPreview': false,
              'exportReady': false,
            })));
      }
    }
    return protected;
  }

  Future<void> release() async {
    if (!_release.isCompleted) _release.complete();
    await Future.wait(_holds);
  }
}

class _ResultLifetime {
  _ResultLifetime(this.sessions) {
    for (final session in sessions) {
      session.retain();
    }
  }
  final Set<EditDraftSession> sessions;
  _OriginalSnapshots? originals;
  int _references = 1;
  bool disposed = false;

  Future<void>? _disposal;

  _DraftBorrow borrow() {
    if (disposed) {
      throw const PhotoKitException(
          PhotoKitErrorCode.sourceUnavailable, '照片选择结果已释放，请重新选择照片。');
    }
    for (final session in sessions) {
      session.retain();
    }
    _references++;
    return _DraftBorrow(this);
  }

  Future<void> dispose() {
    if (_disposal != null) return _disposal!;
    disposed = true;
    return _disposal = _releaseQuietly();
  }

  Future<void> _releaseQuietly() async {
    try {
      if (--_references == 0) {
        await originals?.release();
      }
      await _releaseSessions(sessions);
    } on FileSystemException {
      // References have already been released. Releasing them again would
      // decrement another owner's count. Physical cleanup is deferred instead.
    }
  }

  Future<void> releaseQuietly() async {
    try {
      await dispose();
    } catch (_) {/* an inactive marker can be reclaimed after app restart */}
  }
}

class _DraftBorrow {
  _DraftBorrow(this.owner);
  final _ResultLifetime owner;
  bool released = false;
  Future<void> releaseQuietly() async {
    if (released) return;
    released = true;
    try {
      await owner._releaseQuietly();
    } catch (_) {/* do not hide a published package */}
  }
}

Future<void> _releaseSessions(Set<EditDraftSession> sessions) async {
  Object? failure;
  StackTrace? failureStack;
  for (final session in sessions) {
    try {
      await session.release();
    } catch (error, stack) {
      failure ??= error;
      failureStack ??= stack;
    }
  }
  if (failure != null) Error.throwWithStackTrace(failure, failureStack!);
}
