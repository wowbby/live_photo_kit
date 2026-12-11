import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

/// The host signs GET /api/file/requrl, verifies the response and returns its
/// decoded JSON body. The callback and signed upload URL stay inside the app.
typedef EssUploadUrlRequester = Future<Map<String, dynamic>> Function(
  Map<String, String> parameters,
);

typedef EssUploadedFile = ({String objectId, String url});

/// A signed PUT for one object. Keep tickets in memory inside the app.
class EssPreviewTicket {
  const EssPreviewTicket._(this.mediaType, this.nameExtension, this.objectId,
      this._url, this._callback);

  final String mediaType;
  final String nameExtension;
  final String objectId;
  final Uri _url;
  final String _callback;
}

sealed class _RetryableEssFailure implements Exception {
  const _RetryableEssFailure();
}

/// A temporary credential-service failure positively identified by the host.
/// Carries no endpoint, server response, or login details.
final class EssPreviewTicketRequestTransient extends _RetryableEssFailure {
  const EssPreviewTicketRequestTransient();

  @override
  String toString() => 'ESS upload credential service temporarily unavailable.';
}

/// The client could not open the connection. No request body was supplied.
final class EssPreviewPutNotStarted extends _RetryableEssFailure {
  const EssPreviewPutNotStarted();

  @override
  String toString() => 'ESS upload connection unavailable.';
}

class EssPreviewTicketExpired extends _RetryableEssFailure {
  const EssPreviewTicketExpired();

  @override
  String toString() => 'ESS upload ticket has expired.';
}

/// Cancellation is local to one upload operation; multiple file workers may share it.
final class EssUploadAttempt {
  bool _cancelled = false;
  final _onCancel = <void Function()>{};

  bool get isCancelled => _cancelled;

  void checkCancelled() {
    if (_cancelled) throw const EssUploadCancelled();
  }

  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    for (final listener in _onCancel.toList()) {
      listener();
    }
    _onCancel.clear();
  }

  /// A native writer must release its file handles before its owner deletes
  /// the temporary directory. Signal cancellation and await its actual exit.
  Future<T> runNativeJob<T>(
      Future<T> Function() start, void Function() stop) async {
    checkCancelled();
    _onCancel.add(stop);
    try {
      return await start();
    } finally {
      _onCancel.remove(stop);
      checkCancelled();
    }
  }

  /// Stops waiting for an operation whose owner may be unable to cancel it.
  /// Its eventual result or error is still consumed.
  Future<T> waitFor<T>(Future<T> pending) {
    if (_cancelled) {
      pending.ignore();
      return Future<T>.error(const EssUploadCancelled());
    }
    final result = Completer<T>();
    void cancelWait() => result.completeError(const EssUploadCancelled());
    _onCancel.add(cancelWait);
    pending.then<void>((value) {
      if (_onCancel.remove(cancelWait)) result.complete(value);
    }, onError: (Object error, StackTrace stack) {
      if (_onCancel.remove(cancelWait)) result.completeError(error, stack);
    });
    return result.future;
  }
}

final class EssUploadCancelled implements Exception {
  const EssUploadCancelled();
}

class EssPreviewTransport {
  const EssPreviewTransport(
      {required this.requestUploadUrl,
      this.uploadIdleTimeout = const Duration(minutes: 3)});

  final EssUploadUrlRequester requestUploadUrl;
  static const String defaultAppType = '617';
  static const _connectTimeout = Duration(seconds: 10);
  final Duration uploadIdleTimeout;
  static final _jitter = Random();

  /// Pairs the verified download URL with the ID of the successful PUT ticket.
  Future<EssUploadedFile> upload({
    required File file,
    required String mediaType,
    required String nameExtension,
    required String accessToken,
    String appType = defaultAppType,
    EssUploadAttempt? attempt,
    void Function(int sent, int total)? onProgress,
  }) async {
    final active = attempt ?? EssUploadAttempt();
    EssPreviewTicket? ticket;
    var retried = false;
    while (true) {
      try {
        active.checkCancelled();
        ticket ??= await active.waitFor<EssPreviewTicket>(requestTicket(
            appType: appType,
            mediaType: mediaType,
            nameExtension: nameExtension,
            accessToken: accessToken));
        active.checkCancelled();
        final url = await put(
            file: file,
            ticket: ticket,
            attempt: active,
            onProgress: onProgress);
        active.checkCancelled();
        return (objectId: ticket.objectId, url: url);
      } on _RetryableEssFailure catch (error) {
        active.checkCancelled();
        if (retried) rethrow;
        retried = true;
        if (error is EssPreviewTicketExpired) ticket = null;
        await active.waitFor(Future<void>.delayed(
            Duration(milliseconds: 200 + _jitter.nextInt(201))));
      }
    }
  }

  /// Requires the actual extension and media type that this ticket will upload.
  Future<EssPreviewTicket> requestTicket({
    String appType = defaultAppType,
    required String mediaType,
    required String nameExtension,
    required String accessToken,
  }) async {
    if ((mediaType != '0' && mediaType != '3') ||
        !RegExp(r'^[A-Za-z0-9]+$').hasMatch(nameExtension) ||
        accessToken.trim().isEmpty) {
      throw ArgumentError('Invalid ESS media upload parameters.');
    }
    final Map<String, dynamic> response;
    try {
      response = await requestUploadUrl({
        'appType': appType,
        'accessToken': accessToken,
        'nameExtension': nameExtension,
        'mediaType': mediaType,
        'uploadMethod': '0',
      }).timeout(_connectTimeout);
    } on TimeoutException {
      throw const EssPreviewTicketRequestTransient();
    } on SocketException {
      throw const EssPreviewTicketRequestTransient();
    } on EssPreviewTicketRequestTransient {
      rethrow;
    } catch (_) {
      // A host/network exception can contain the signed request or token.
      throw const HttpException('ESS upload credential request failed.');
    }
    final data = response['data'];
    if (data is! Map<String, dynamic> ||
        !_successCode(response['errorCode']) ||
        !_successCode(data['errorCode'])) {
      throw const HttpException('ESS refused upload credentials.');
    }
    final uploadUrl = _httpsUri(data['url']);
    final callback = data['callback'];
    final objectId = data['objectId'];
    if (uploadUrl == null ||
        callback is! String ||
        callback.trim().isEmpty ||
        objectId is! String ||
        objectId.trim().isEmpty) {
      throw const HttpException('Invalid ESS upload credentials.');
    }
    return EssPreviewTicket._(
        mediaType, nameExtension, objectId, uploadUrl, callback);
  }

  /// Reports bytes accepted by each completed PUT write. A newly signed PUT
  /// restarts at zero. Only the verified storage callback completes the upload.
  Future<String> put({
    required File file,
    required EssPreviewTicket ticket,
    EssUploadAttempt? attempt,
    void Function(int sent, int total)? onProgress,
  }) async {
    final active = attempt ?? EssUploadAttempt();
    active.checkCancelled();
    final client = HttpClient()..connectionTimeout = _connectTimeout;
    void closeClient() => client.close(force: true);
    active._onCancel.add(closeClient);
    StreamIterator<List<int>>? reader;
    try {
      final length = await active.waitFor(file.length());
      active.checkCancelled();
      if (length == 0) {
        throw const FileSystemException('Empty ESS upload file.');
      }
      final HttpClientRequest request;
      try {
        request = await active
            .waitFor(client.putUrl(ticket._url))
            .timeout(_connectTimeout);
      } on SocketException {
        throw const EssPreviewPutNotStarted();
      } on TimeoutException {
        throw const EssPreviewPutNotStarted();
      }
      active.checkCancelled();
      request.followRedirects = false;
      request.headers
          .set(HttpHeaders.contentTypeHeader, 'application/octet-stream');
      request.headers.set('x-oss-callback', ticket._callback);
      request.contentLength = length;
      var sent = 0;
      onProgress?.call(sent, length);
      active.checkCancelled();
      reader = StreamIterator(file.openRead());
      while (
          await active.waitFor(reader.moveNext()).timeout(uploadIdleTimeout)) {
        active.checkCancelled();
        final chunk = reader.current;
        await active
            .waitFor(request.addStream(Stream.value(chunk)))
            .timeout(uploadIdleTimeout);
        active.checkCancelled();
        sent += chunk.length;
        onProgress?.call(sent, length);
        active.checkCancelled();
      }
      active.checkCancelled();
      final result =
          await active.waitFor(request.close()).timeout(uploadIdleTimeout);
      active.checkCancelled();
      final bytes = await active
          .waitFor(result.fold<BytesBuilder>(BytesBuilder(), (body, chunk) {
            if (body.length + chunk.length > 64 * 1024) {
              throw const FormatException(
                  'ESS callback exceeded its size limit.');
            }
            return body..add(chunk);
          }))
          .timeout(_connectTimeout);
      active.checkCancelled();
      final body = utf8.decode(bytes.takeBytes());
      if (result.statusCode == HttpStatus.forbidden &&
          (body.contains('<Code>SecurityTokenExpired</Code>') ||
              body.contains('<Code>RequestExpired</Code>') ||
              body.contains('<Message>Request has expired.</Message>'))) {
        throw const EssPreviewTicketExpired();
      }
      if (result.statusCode != HttpStatus.ok) {
        throw const HttpException('ESS PUT failed.');
      }
      final decoded = jsonDecode(body);
      if (decoded is Map<String, dynamic>) {
        final status = decoded['Status'] ?? decoded['status'];
        final url = decoded['Url'] ?? decoded['url'] ?? decoded['URL'];
        if (status is String &&
            status.toLowerCase() == 'ok' &&
            _httpsUri(url) != null) {
          return url as String;
        }
      }
      throw const FormatException('Invalid ESS storage callback.');
    } on EssUploadCancelled {
      rethrow;
    } on _RetryableEssFailure {
      active.checkCancelled();
      rethrow;
    } catch (_) {
      active.checkCancelled();
      // Exceptions from dart:io can include the complete signed URI.
      throw const HttpException('ESS media upload failed.');
    } finally {
      if (active._onCancel.remove(closeClient)) closeClient();
      await reader?.cancel();
    }
  }

  static bool _successCode(dynamic code) =>
      code == null || code == 0 || code == '0';

  static Uri? _httpsUri(dynamic value) {
    if (value is! String || value.trim() != value || value.isEmpty) return null;
    final uri = Uri.tryParse(value);
    return uri != null &&
            uri.isScheme('https') &&
            uri.host.isNotEmpty &&
            uri.userInfo.isEmpty
        ? uri
        : null;
  }
}
