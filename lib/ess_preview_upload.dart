/// Optional app-side H5 bridge for temporary ESS preview uploads.
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:path/path.dart' as p;

import 'live_photo_kit.dart';
import 'src/api/photo_picker.dart'
    show openUploadingPhotoPicker, PhotoUploadFailed;
import 'src/media/media_bridge.dart' show MediaBridge;
import 'src/media/photo_preparation.dart';
import 'src/ess/ess_picker_options.dart';
import 'src/ess/ess_preview_transport.dart';
import 'src/media/media_file_extension.dart';

export 'src/ess/ess_preview_transport.dart'
    show EssUploadUrlRequester, EssPreviewTicketRequestTransient;
export 'src/ui/photo_wall_album_style.dart' show PhotoWallAlbumPlaceholder;

class EssPreviewUploader {
  EssPreviewUploader({
    required EssUploadUrlRequester requestUploadUrl,
    required Future<String> Function() getAccessToken,
    int maxConcurrentUploads = 3,
  }) : this.withTransport(
            transport: EssPreviewTransport(requestUploadUrl: requestUploadUrl),
            getAccessToken: getAccessToken,
            maxConcurrentUploads: maxConcurrentUploads);

  @visibleForTesting
  EssPreviewUploader.withTransport({
    required EssPreviewTransport transport,
    required this.getAccessToken,
    MediaBridge? pickerBridge,
    int maxConcurrentUploads = 3,
  })  : _transport = transport,
        _pickerBridge = pickerBridge,
        maxConcurrentUploads = RangeError.checkValueInInterval(
            maxConcurrentUploads, 1, 18, 'maxConcurrentUploads');

  /// Maximum physical files signed and uploaded concurrently per confirmed call.
  final int maxConcurrentUploads;

  final EssPreviewTransport _transport;
  final MediaBridge? _pickerBridge;
  final Future<String> Function() getAccessToken;

  /// Register this handler under chooseMediaAndUploadToEss in the host WebView.
  /// Return the resulting map to the originating bridge call exactly once.
  Future<Map<String, Object?>> handleH5Call(
      BuildContext context, Map<String, dynamic> arguments,
      {bool embeddedInHostRoute = false,
      Future<void> Function()? onAlbumWillClose,
      ValueChanged<String>? showUploadFailureToast,
      WidgetBuilder? uploadIndicatorBuilder}) async {
    final options = parseEssPickerOptions(arguments,
        embeddedInHostRoute: embeddedInHostRoute,
        onAlbumWillClose: onAlbumWillClose,
        showUploadFailureToast: showUploadFailureToast,
        uploadIndicatorBuilder: uploadIndicatorBuilder);
    final maxUploadSizeMB = arguments['maxUploadSizeMB'];
    final appType = _parseAppType(arguments['appType']);
    if (options == null ||
        appType == null ||
        (arguments.containsKey('maxUploadSizeMB') &&
            (maxUploadSizeMB is! num ||
                !maxUploadSizeMB.isFinite ||
                maxUploadSizeMB <= 0))) {
      return _error('invalidArgument');
    }
    Map<String, Object?>? confirmed;
    return _visit(
      maxCount: options.maxCount,
      pick: () => openUploadingPhotoPicker(context,
          bridge: _pickerBridge,
          options: options, uploadSelection: (items, progress) async {
        confirmed = null;
        final attempt = EssUploadAttempt();
        void onCancel() {
          if (progress.isCancelled) attempt.cancel();
        }

        progress.addListener(onCancel);
        try {
          progress.checkCancelled();
          final result = await _uploadItems(items, options.maxCount,
              appType: appType,
              attempt: attempt,
              progress: progress,
              photoWall: options.photoWallAlbum,
              maxUploadSizeMB: maxUploadSizeMB);
          final binding = WidgetsBinding.instance;
          if (options.photoWallAlbum && binding.framesEnabled) {
            // Paint the full bar and allow one refresh before the host takes
            // its snapshot. Don't block the callback if frames are suspended.
            await binding.endOfFrame
                .then((_) => binding.endOfFrame)
                .timeout(const Duration(milliseconds: 100), onTimeout: () {});
          }
          progress.checkCancelled();
          confirmed = result;
        } on EssUploadCancelled {
          throw const PhotoPreparationCancelled();
        } on _UploadFailure catch (failure) {
          progress.checkCancelled();
          if (failure.code != 'uploadFailed') rethrow;
          throw PhotoUploadFailed(cause: failure);
        } finally {
          progress.removeListener(onCancel);
        }
      }),
      deliver: (_) => confirmed ?? _error('requestFailed'),
    );
  }

  /// The picker callback transfers ownership of its result to this method.
  Future<Map<String, Object?>> chooseMediaAndUploadToEss({
    required Future<PhotoPickerResult> Function() pick,
    int maxCount = 9,
  }) =>
      _visit(
          maxCount: maxCount,
          pick: pick,
          deliver: (items) => _uploadItems(items, maxCount));

  Future<Map<String, Object?>> _visit({
    required int maxCount,
    required Future<PhotoPickerResult> Function() pick,
    required FutureOr<Map<String, Object?>> Function(List<PhotoItem> items)
        deliver,
  }) async {
    if (maxCount < 1 || maxCount > 9) return _error('invalidArgument');
    PhotoPickerResult? selection;
    try {
      selection = await pick();
      if (selection.isCancelled) return {'status': 'cancelled', 'items': []};
      return await deliver(selection.items);
    } on _UploadFailure catch (failure) {
      return {
        ..._error(failure.code),
        if (failure.index != null) 'index': failure.index,
        if (failure.role != null) 'role': failure.role
      };
    } on PhotoKitException catch (error) {
      return _error(error.code.name);
    } catch (_) {
      return _error('requestFailed');
    } finally {
      await selection?.dispose();
    }
  }

  Future<Map<String, Object?>> _uploadItems(List<PhotoItem> items, int maxCount,
      {String appType = EssPreviewTransport.defaultAppType,
      EssUploadAttempt? attempt,
      PhotoPreparation? progress,
      bool photoWall = false,
      num? maxUploadSizeMB}) async {
    if (items.isEmpty || items.length > maxCount) {
      throw const _UploadFailure('invalidSelection');
    }
    final sources = _uploadFiles(items);
    final active = attempt ?? EssUploadAttempt();
    active.checkCancelled();
    final token = await active.waitFor(_readToken());
    if (token.trim().isEmpty) {
      throw const _UploadFailure('authenticationRequired');
    }
    final directory = await Directory.systemTemp.createTemp('ess_media_');
    try {
      final jobs = <_PreparedUpload>[];
      var bytes = 0;
      // Bound peak decoder memory on older phones. Sign only after checking
      // the size of everything that will actually be sent.
      for (final source in sources) {
        active.checkCancelled();
        final job = await _prepareFile(source, directory, active);
        jobs.add(job);
        bytes += job.bytes;
        if (maxUploadSizeMB != null &&
            bytes / (1024 * 1024) > maxUploadSizeMB) {
          throw const PhotoUploadSizeExceeded();
        }
      }
      return await _uploadPrepared(
          items, jobs, token, appType, active, progress,
          photoWall: photoWall);
    } finally {
      try {
        await directory.delete(recursive: true);
      } on FileSystemException {
        // A failed cache cleanup must not invalidate a confirmed ESS upload.
      }
    }
  }

  static const _media = MethodChannel('live_photo_kit/media');

  Future<_PreparedUpload> _prepareFile(
      _UploadFile source, Directory directory, EssUploadAttempt active) async {
    final file = source.file;
    final input = File(file.path);
    final ext = file.role == PhotoFileRole.image ? 'jpg' : 'mp4';
    final output = File(p.join(directory.path, '${source.index}.$ext'));
    final id = '${p.basename(directory.path)}-${source.index}-$ext';
    try {
      if (await input.length() != file.bytes) {
        throw const FileSystemException('Delivery file size changed.');
      }
      final disposition = await active.runNativeJob(
          () => _media.invokeMethod<String>('normalizeEssMedia', {
                'jobId': id,
                'sourcePath': input.path,
                'outputPath': output.path,
                'role': file.role.name,
              }),
          () => _media
              .invokeMethod<void>('cancelEssMedia', {'jobId': id}).ignore());
      final prepared = switch (disposition) {
        'original' => input,
        'converted' => output,
        _ => throw const FormatException('Invalid media normalization result.')
      };
      final bytes = await prepared.length();
      if (bytes <= 0) throw const FormatException('Empty upload file.');
      return (
        index: source.index,
        role: file.role,
        file: prepared,
        bytes: bytes
      );
    } on EssUploadCancelled {
      rethrow;
    } catch (_) {
      throw _UploadFailure('preparationFailed',
          index: source.index, role: file.role.name);
    }
  }

  Future<Map<String, Object?>> _uploadPrepared(
      List<PhotoItem> items,
      List<_PreparedUpload> jobs,
      String token,
      String appType,
      EssUploadAttempt attempt,
      PhotoPreparation? progress,
      {required bool photoWall}) async {
    final output = [
      for (final item in items) <String, Object>{'kind': item.kind.name}
    ];
    final remaining = [for (final item in items) item.deliveryFiles.length];
    final photos = photoWall ? _PhotoWallBytes(jobs, remaining) : null;
    final singleVideo =
        items.length == 1 && items.first.kind == PhotoKind.video;
    var completed = 0;
    _UploadFailure? firstFailure;
    try {
      await _inParallel(jobs, maxConcurrentUploads, (job) async {
        attempt.checkCancelled();
        var written = 0;
        void reportBytes(int sent, int total) {
          if (attempt.isCancelled || total <= 0) return;
          if (singleVideo) {
            progress?.reportUpload(
                completed: completed,
                percent: (sent * 100 ~/ total).clamp(0, 99));
          } else if (photos != null && sent > written) {
            // A replacement ticket restarts this file at byte zero.
            final added = sent - written;
            written = sent;
            progress?.reportUpload(
                completed: completed,
                nextPhotoPercent: photos.addBytes(job.index, added));
          }
        }

        try {
          final uploaded = await _uploadFile(job, token,
              appType: appType,
              attempt: attempt,
              onProgress: progress != null && (singleVideo || photoWall)
                  ? reportBytes
                  : null);
          attempt.checkCancelled();
          final role = job.role.name;
          output[job.index]['${role}Url'] = uploaded.url;
          output[job.index]['${role}ObjectId'] = uploaded.objectId;
          // Count a live photo only once both files have been confirmed.
          final itemComplete = --remaining[job.index] == 0;
          if (itemComplete) completed++;
          if (itemComplete || photos != null) {
            progress?.reportUpload(
                completed: completed,
                percent: singleVideo ? 100 : null,
                nextPhotoPercent:
                    photos?.addBytes(job.index, job.bytes - written) ?? 0);
          }
        } on EssUploadCancelled {
          rethrow;
        } catch (_) {
          firstFailure ??= _UploadFailure('uploadFailed',
              index: job.index, role: job.role.name);
          // Release sibling PUTs immediately while the picker is still open.
          attempt.cancel();
          throw firstFailure!;
        }
      });
    } catch (_) {
      progress?.checkCancelled();
      if (firstFailure != null) throw firstFailure!;
      rethrow;
    }
    return {'status': 'success', 'items': output};
  }

  Future<EssUploadedFile> _uploadFile(_PreparedUpload resource, String token,
      {required String appType,
      EssUploadAttempt? attempt,
      void Function(int, int)? onProgress}) async {
    final file = resource.file;
    if (await file.length() != resource.bytes) {
      throw const FileSystemException('Delivery file size changed.');
    }
    return _transport.upload(
        file: file,
        mediaType: resource.role == PhotoFileRole.image ? '0' : '3',
        nameExtension: resource.role == PhotoFileRole.image ? 'jpg' : 'mp4',
        accessToken: token,
        appType: appType,
        attempt: attempt,
        onProgress: onProgress);
  }

  Future<String> _readToken() async {
    try {
      return await getAccessToken().timeout(const Duration(seconds: 10));
    } catch (_) {
      return '';
    }
  }
}

Map<String, Object?> _error(String code) => {'status': 'error', 'code': code};

String? _parseAppType(Object? value) {
  if (value == null) return EssPreviewTransport.defaultAppType;
  if (value is String) {
    final id = value.trim();
    return id.isEmpty ? null : id;
  }
  if (value is num && value.isFinite && value >= 0 && value == value.toInt()) {
    return value.toInt().toString();
  }
  return null;
}

typedef _PreparedUpload = ({
  int index,
  PhotoFileRole role,
  File file,
  int bytes
});

/// Each photo owns one equal step. Concurrent transfers can fill only the
/// next step, including both the still and motion bytes of a live photo.
class _PhotoWallBytes {
  _PhotoWallBytes(List<_PreparedUpload> jobs, this._remaining)
      : _sent = List.filled(_remaining.length, 0),
        _total = List.filled(_remaining.length, 0) {
    for (final job in jobs) {
      _total[job.index] += job.bytes;
    }
  }

  final List<int> _remaining;
  final List<int> _sent;
  final List<int> _total;

  /// Return the leading percentage after applying new bytes for one file.
  int addBytes(int index, int bytes) {
    _sent[index] += bytes;
    var leading = 0;
    for (var i = 0; i < _remaining.length; i++) {
      if (_remaining[i] == 0) continue;
      final percent = _sent[i] * 100 ~/ _total[i];
      if (percent > leading) leading = percent;
    }
    return leading;
  }
}

typedef _UploadFile = ({int index, PhotoFile file});

List<_UploadFile> _uploadFiles(List<PhotoItem> items) {
  final jobs = <_UploadFile>[];
  for (final (index, item) in items.indexed) {
    final roles = {
      if (item.kind != PhotoKind.video) PhotoFileRole.image,
      if (item.kind != PhotoKind.still) PhotoFileRole.video,
    };
    for (final file in item.deliveryFiles) {
      if (!roles.remove(file.role) || file.bytes <= 0) {
        throw _UploadFailure('incompleteResource',
            index: index, role: file.role.name);
      }
      if (mediaFileExtension(file.mimeType) == null ||
          !file.mimeType.startsWith('${file.role.name}/')) {
        throw _UploadFailure('unsupportedFormat',
            index: index, role: file.role.name);
      }
      jobs.add((index: index, file: file));
    }
    if (roles.isNotEmpty) {
      throw _UploadFailure('incompleteResource',
          index: index, role: roles.first.name);
    }
  }
  return jobs;
}

class _UploadFailure implements Exception {
  const _UploadFailure(this.code, {this.index, this.role});
  final String code;
  final int? index;
  final String? role;

  @override
  String toString() => switch (code) {
        'authenticationRequired' => '请先登录，再上传所选媒体。',
        'unsupportedFormat' => '第 ${index! + 1} 项格式暂不支持，请更换后重试。',
        'incompleteResource' => '第 ${index! + 1} 项资源不完整，请重新选择。',
        'preparationFailed' => '第 ${index! + 1} 项无法转换为可预览格式，请更换后重试。',
        'uploadFailed' => PhotoUploadFailed.text,
        _ => '所选媒体无效，请重新选择。',
      };
}

/// Wait for active workers before releasing
/// picker-owned files, including on the first upload error.
Future<void> _inParallel<T>(
    List<T> jobs, int concurrency, Future<void> Function(T) run) async {
  final iterator = jobs.iterator;
  bool failed = false;
  Future<void> worker() async {
    try {
      while (!failed && iterator.moveNext()) {
        await run(iterator.current);
      }
    } catch (_) {
      failed = true;
      rethrow;
    }
  }

  await Future.wait(
      [for (int i = 0; i < jobs.length && i < concurrency; i++) worker()]);
}
