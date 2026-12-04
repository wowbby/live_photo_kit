/// Optional app-side H5 bridge for temporary ESS preview uploads.
library;

import 'dart:async';
import 'dart:collection';
import 'dart:io';

import 'package:flutter/widgets.dart';

import 'live_photo_kit.dart';
import 'src/api/photo_picker.dart' show openUploadingPhotoPicker;
import 'src/media/media_bridge.dart' show MediaBridge;
import 'src/media/photo_preparation.dart';
import 'src/ess/ess_picker_options.dart';
import 'src/ess/ess_preview_transport.dart';
import 'src/media/media_file_extension.dart';

export 'src/ess/ess_preview_transport.dart'
    show EssUploadUrlRequester, EssPreviewTicketRequestTransient;

/// An estimate of physical files in one format, used only for pre-signing.
class EssPreviewHint {
  const EssPreviewHint({required this.mimeType, required this.count});
  final String mimeType;
  final int count;
}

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
      WidgetBuilder? uploadIndicatorBuilder}) async {
    final options = parseEssPickerOptions(arguments,
        embeddedInHostRoute: embeddedInHostRoute,
        uploadIndicatorBuilder: uploadIndicatorBuilder);
    final hints = arguments['prefetch'] ?? [];
    if (options == null || hints is! List || hints.length > 18) {
      return _error('invalidArgument');
    }
    final prefetch = <EssPreviewHint>[];
    for (final hint in hints) {
      if (hint is! Map ||
          hint['mimeType'] is! String ||
          hint['count'] is! int) {
        return _error('invalidArgument');
      }
      prefetch.add(
          EssPreviewHint(mimeType: hint['mimeType'], count: hint['count']));
    }
    Map<String, Object?>? confirmed;
    return _visit(
      maxCount: options.maxCount,
      prefetch: prefetch,
      pick: (pool) => openUploadingPhotoPicker(context,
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
          final result = await _uploadItems(items, options.maxCount, pool,
              attempt: attempt, progress: progress);
          progress.checkCancelled();
          confirmed = result;
        } on EssUploadCancelled {
          throw const PhotoPreparationCancelled();
        } finally {
          progress.removeListener(onCancel);
        }
      }),
      deliver: (_, __) => confirmed ?? _error('requestFailed'),
    );
  }

  /// The picker callback transfers ownership of its result to this method.
  Future<Map<String, Object?>> chooseMediaAndUploadToEss({
    required Future<PhotoPickerResult> Function() pick,
    int maxCount = 9,
    List<EssPreviewHint> prefetch = const [],
  }) =>
      _visit(
          maxCount: maxCount,
          prefetch: prefetch,
          pick: (_) => pick(),
          deliver: (items, pool) => _uploadItems(items, maxCount, pool));

  Future<Map<String, Object?>> _visit({
    required int maxCount,
    required List<EssPreviewHint> prefetch,
    required Future<PhotoPickerResult> Function(_TicketPool pool) pick,
    required FutureOr<Map<String, Object?>> Function(
            List<PhotoItem> items, _TicketPool pool)
        deliver,
  }) async {
    if (maxCount < 1 || maxCount > 9 || !_validHints(prefetch, maxCount)) {
      return _error('invalidArgument');
    }
    final pool = _TicketPool(_transport);
    if (prefetch.isNotEmpty) unawaited(pool.prepare(prefetch, _readToken));
    PhotoPickerResult? selection;
    try {
      selection = await pick(pool);
      if (selection.isCancelled) return {'status': 'cancelled', 'items': []};
      return await deliver(selection.items, pool);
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
      pool.stopPreparing();
      await selection?.dispose();
    }
  }

  Future<Map<String, Object?>> _uploadItems(
      List<PhotoItem> items, int maxCount, _TicketPool pool,
      {EssUploadAttempt? attempt, PhotoPreparation? progress}) async {
    pool.stopPreparing();
    if (items.isEmpty || items.length > maxCount) {
      throw const _UploadFailure('invalidSelection');
    }
    final jobs = _uploadFiles(items);
    attempt?.checkCancelled();
    final login = _readToken();
    final token = await (attempt?.waitFor(login) ?? login);
    if (token.trim().isEmpty) {
      throw const _UploadFailure('authenticationRequired');
    }
    final output = [
      for (final item in items) <String, Object>{'kind': item.kind.name}
    ];
    final remaining = [for (final item in items) item.deliveryFiles.length];
    final singleVideo =
        items.length == 1 && items.first.kind == PhotoKind.video;
    var completed = 0;
    _UploadFailure? firstFailure;
    try {
      await _inParallel(jobs, maxConcurrentUploads, (job) async {
        attempt?.checkCancelled();
        try {
          final url = await pool.upload(job.file, token,
              attempt: attempt,
              onProgress: singleVideo && progress != null
                  ? (sent, total) {
                      if (total > 0) {
                        // The storage callback confirms the last percent.
                        progress.reportUpload(
                            completed: completed,
                            percent: (sent * 100 ~/ total).clamp(0, 99));
                      }
                    }
                  : null);
          attempt?.checkCancelled();
          output[job.index]['${job.file.role.name}Url'] = url;
          if (--remaining[job.index] == 0) {
            completed++;
            progress?.reportUpload(
                completed: completed, percent: singleVideo ? 100 : null);
          }
        } on EssUploadCancelled {
          rethrow;
        } catch (_) {
          firstFailure ??= _UploadFailure('uploadFailed',
              index: job.index, role: job.file.role.name);
          // Release sibling PUTs immediately while the picker is still open.
          attempt?.cancel();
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

  Future<String> _readToken() async {
    try {
      return await getAccessToken().timeout(const Duration(seconds: 10));
    } catch (_) {
      return '';
    }
  }
}

Map<String, Object?> _error(String code) => {'status': 'error', 'code': code};

bool _validHints(List<EssPreviewHint> hints, int maxCount) {
  int images = 0, videos = 0;
  for (final hint in hints) {
    if (hint.count < 1 ||
        hint.count > maxCount ||
        mediaFileExtension(hint.mimeType) == null) {
      return false;
    }
    if (hint.mimeType.startsWith('image/')) {
      images += hint.count;
    } else {
      videos += hint.count;
    }
    if (images > maxCount || videos > maxCount) return false;
  }
  return true;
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
        'uploadFailed' => '第 ${index! + 1} 项上传失败，请重试。',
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

/// Per-call tickets, bound to the login and exact delivery format. An unused
/// ticket has no file contents and is never handed to another H5 call.
class _TicketPool {
  _TicketPool(this.transport);
  final EssPreviewTransport transport;
  final _tickets = <String, Queue<Future<EssPreviewTicket?>>>{};
  bool _preparing = true;
  String? _token;

  void stopPreparing() => _preparing = false;

  Future<EssPreviewTicket> _request(String mime, String token) =>
      transport.requestTicket(
          mediaType: mime.startsWith('image/') ? '0' : '3',
          nameExtension: mediaFileExtension(mime)!,
          accessToken: token);

  Future<void> prepare(
      List<EssPreviewHint> hints, Future<String> Function() getToken) async {
    try {
      final token = await getToken();
      if (!_preparing || token.isEmpty) return;
      _token = token;
      final formats = [
        for (final hint in hints) ...List.filled(hint.count, hint.mimeType)
      ];
      await _inParallel(formats, 3, (mime) async {
        if (!_preparing) return;
        final ticket = _tryPrepare(mime, token);
        _tickets.putIfAbsent(mime, Queue.new).add(ticket);
        await ticket;
      });
    } catch (_) {
      // Speculative signing is optional. Confirmation uses the current login.
    }
  }

  Future<EssPreviewTicket?> _tryPrepare(String mime, String token) async {
    try {
      return await _request(mime, token);
    } catch (_) {
      return null;
    }
  }

  Future<String> upload(PhotoFile resource, String token,
      {EssUploadAttempt? attempt, void Function(int, int)? onProgress}) async {
    attempt?.checkCancelled();
    final file = File(resource.path);
    if (await file.length() != resource.bytes) {
      throw const FileSystemException('Delivery file size changed.');
    }
    final mime = resource.mimeType;
    final queue = _tickets[mime];
    attempt?.checkCancelled();
    final reservation = token == _token && queue != null && queue.isNotEmpty
        ? queue.removeFirst()
        : null;
    final reserved = reservation == null
        ? null
        : await (attempt?.waitFor(reservation) ?? reservation);
    attempt?.checkCancelled();
    return transport.upload(
        file: file,
        mediaType: mime.startsWith('image/') ? '0' : '3',
        nameExtension: mediaFileExtension(mime)!,
        accessToken: token,
        preparedTicket: reserved,
        attempt: attempt,
        onProgress: onProgress);
  }
}
