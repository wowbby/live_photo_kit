/// Optional app-side H5 bridge for temporary ESS preview uploads.
library;

import 'dart:async';
import 'dart:collection';
import 'dart:io';

import 'package:flutter/widgets.dart';

import 'live_photo_kit.dart';
import 'src/ess/ess_preview_transport.dart';
import 'src/media/media_file_extension.dart';

export 'src/ess/ess_preview_transport.dart' show EssUploadUrlRequester;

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
    int maxConcurrentUploads = 3,
  })  : _transport = transport,
        maxConcurrentUploads = RangeError.checkValueInInterval(
            maxConcurrentUploads, 1, 18, 'maxConcurrentUploads');

  /// Maximum physical files signed and uploaded concurrently per confirmed call.
  final int maxConcurrentUploads;

  final EssPreviewTransport _transport;
  final Future<String> Function() getAccessToken;

  /// Register this handler under chooseMediaAndUploadToEss in the host WebView.
  /// Return the resulting map to the originating bridge call exactly once.
  Future<Map<String, Object?>> handleH5Call(
      BuildContext context, Map<String, dynamic> arguments,
      {bool embeddedInHostRoute = false}) async {
    final maxCount = arguments['maxCount'] ?? 9;
    final types = arguments['mediaTypes'] ?? ['photo', 'video'];
    final hints = arguments['prefetch'] ?? [];
    if (maxCount is! int ||
        types is! List ||
        types.isEmpty ||
        types.any((v) => v != 'photo' && v != 'video') ||
        hints is! List ||
        hints.length > 18) {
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
    final mode = !types.contains('photo')
        ? PhotoMediaMode.videoOnly
        : types.contains('video')
            ? PhotoMediaMode.photoAndVideo
            : PhotoMediaMode.photoOnly;
    return chooseMediaAndUploadToEss(
      maxCount: maxCount,
      prefetch: prefetch,
      pick: () => PhotoPicker.open(context,
          options: PhotoPickerOptions(
              maxCount: maxCount,
              albumMode: mode,
              embeddedInHostRoute: embeddedInHostRoute)),
    );
  }

  /// The picker callback transfers ownership of its result to this method.
  Future<Map<String, Object?>> chooseMediaAndUploadToEss({
    required Future<PhotoPickerResult> Function() pick,
    int maxCount = 9,
    List<EssPreviewHint> prefetch = const [],
  }) async {
    if (maxCount < 1 || maxCount > 9 || !_validHints(prefetch, maxCount)) {
      return _error('invalidArgument');
    }
    final pool = _TicketPool(_transport);
    if (prefetch.isNotEmpty) unawaited(pool.prepare(prefetch, _readToken));
    PhotoPickerResult? selection;
    try {
      selection = await pick();
      pool.stopPreparing();
      if (selection.isCancelled) return {'status': 'cancelled', 'items': []};
      final items = selection.items;
      if (items.isEmpty || items.length > maxCount) {
        return _error('invalidSelection');
      }
      final jobs = _uploadFiles(items);
      final token = await _readToken();
      if (token.trim().isEmpty) return _error('authenticationRequired');
      final output = [
        for (final item in items) <String, Object>{'kind': item.kind.name}
      ];
      await _inParallel(jobs, maxConcurrentUploads, (job) async {
        try {
          final url = await pool.upload(job.file, token);
          output[job.index]['${job.file.role.name}Url'] = url;
        } catch (_) {
          throw _FileFailure(job.index, job.file.role.name, 'uploadFailed');
        }
      });
      return {'status': 'success', 'items': output};
    } on _FileFailure catch (failure) {
      return {
        ..._error(failure.code),
        'index': failure.index,
        'role': failure.role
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
        throw _FileFailure(index, file.role.name, 'incompleteResource');
      }
      if (mediaFileExtension(file.mimeType) == null ||
          !file.mimeType.startsWith('${file.role.name}/')) {
        throw _FileFailure(index, file.role.name, 'unsupportedFormat');
      }
      jobs.add((index: index, file: file));
    }
    if (roles.isNotEmpty) {
      throw _FileFailure(index, roles.first.name, 'incompleteResource');
    }
  }
  return jobs;
}

class _FileFailure implements Exception {
  const _FileFailure(this.index, this.role, this.code);
  final int index;
  final String role, code;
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

  Future<String> upload(PhotoFile resource, String token) async {
    final file = File(resource.path);
    if (await file.length() != resource.bytes) {
      throw const FileSystemException('Delivery file size changed.');
    }
    final mime = resource.mimeType;
    final queue = _tickets[mime];
    final reserved = token == _token && queue != null && queue.isNotEmpty
        ? await queue.removeFirst()
        : null;
    final ticket = reserved ?? await _request(mime, token);
    try {
      return await transport.put(file: file, ticket: ticket);
    } on EssPreviewTicketExpired {
      // This credential was rejected/expired, so this object can be retried.
      return transport.put(file: file, ticket: await _request(mime, token));
    }
  }
}
