import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:live_photo_kit/src/ess/ess_preview_transport.dart';

const _download = 'https://download.invalid/preview?signature=test';
const _target = 'https://upload.invalid/signed?signature=private';

Map<String, dynamic> credentials(
        {String target = _target,
        dynamic error = 0,
        Object? objectId = 'ess-test'}) =>
    {
      'data': {
        'url': target,
        'callback': 'opaque',
        'errorCode': error,
        'objectId': objectId
      },
    };

// Only a loopback socket is opened. The transport still handles the complete
// request and reads a real HTTP response, including status and response bytes.
class _LoopbackClient extends Fake implements HttpClient {
  _LoopbackClient(this.inner, this.server, this.target);
  final String target;
  final HttpClient inner;
  final HttpServer server;
  bool closed = false;
  @override
  set connectionTimeout(Duration? timeout) => inner.connectionTimeout = timeout;
  @override
  Future<HttpClientRequest> putUrl(Uri url) {
    expect(url.toString(), target);
    return inner.putUrl(Uri.http('127.0.0.1:${server.port}', '/put'));
  }

  @override
  void close({bool force = false}) {
    closed = force;
    inner.close(force: force);
  }
}

class _UnreachableClient extends Fake implements HttpClient {
  _UnreachableClient(this.connectionError);
  final Exception connectionError;
  int opens = 0;
  bool closed = false;

  @override
  set connectionTimeout(Duration? value) {}

  @override
  Future<HttpClientRequest> putUrl(Uri url) async {
    opens++;
    throw connectionError;
  }

  @override
  void close({bool force = false}) => closed = true;
}

class _WaitingFile extends Fake implements File {
  final opened = Completer<void>();
  final released = Completer<void>();

  @override
  Future<int> length() async => 4;

  @override
  Stream<List<int>> openRead([int? start, int? end]) {
    return StreamController<List<int>>(
      onListen: opened.complete,
      onCancel: released.complete,
    ).stream;
  }
}

void main() {
  late File file;
  setUp(() async {
    final directory = await Directory.systemTemp.createTemp('ess_preview_test');
    addTearDown(() => directory.delete(recursive: true));
    file =
        await File('${directory.path}/synthetic.mov').writeAsBytes([1, 3, 5]);
  });

  Future<String> serve(
      {required int status,
      required String body,
      String target = _target,
      bool onePut = false,
      bool loseFirstConnection = false}) async {
    final failedClient =
        _UnreachableClient(const SocketException('first connection failed'));
    var clients = 0;
    var signatures = 0;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final client = _LoopbackClient(HttpClient(), server, target);
    final received = server.asyncMap((request) async {
      expect(request.method, 'PUT');
      expect(request.headers.contentLength, 3);
      expect(request.headers.contentType?.mimeType, 'application/octet-stream');
      expect(request.headers.value('x-oss-callback'), 'opaque');
      expect(request.headers.value(HttpHeaders.authorizationHeader), isNull);
      expect(await request.expand((chunk) => chunk).toList(), [1, 3, 5]);
      request.response.statusCode = status;
      request.response.write(body);
      await request.response.close();
    }).drain<void>();
    final transport = EssPreviewTransport(requestUploadUrl: (params) async {
      signatures++;
      expect(params, {
        'appType': '617',
        'mediaType': '3',
        'nameExtension': 'mov',
        'accessToken': 'secret',
        'uploadMethod': '0',
      });
      return credentials(target: target, error: '0');
    });
    try {
      return await HttpOverrides.runZoned(
        () async {
          if (onePut) {
            final ticket = await transport.requestTicket(
                mediaType: '3', nameExtension: 'mov', accessToken: 'secret');
            return transport.put(file: file, ticket: ticket);
          }
          final uploaded = await transport.upload(
              file: file,
              mediaType: '3',
              nameExtension: 'mov',
              accessToken: 'secret');
          expect(uploaded.objectId, 'ess-test');
          return uploaded.url;
        },
        createHttpClient: (_) {
          clients++;
          return loseFirstConnection && clients == 1 ? failedClient : client;
        },
      );
    } finally {
      await server.close(force: true);
      await received;
      expect(client.closed, isTrue);
      expect(signatures, 1);
      expect(clients, loseFirstConnection ? 2 : 1);
      if (loseFirstConnection) expect(failedClient.closed, isTrue);
    }
  }

  test('cancelled or late signing cannot start an HTTP client', () async {
    final attempt = EssUploadAttempt();
    final ticket = Completer<Map<String, dynamic>>();
    var signatures = 0;
    final transport = EssPreviewTransport(requestUploadUrl: (_) {
      signatures++;
      return ticket.future;
    });
    var opened = 0;
    Future<EssUploadedFile> submit() => HttpOverrides.runZoned(
            () => transport.upload(
                file: file,
                mediaType: '3',
                nameExtension: 'mov',
                accessToken: 'test',
                attempt: attempt), createHttpClient: (_) {
          opened++;
          throw StateError('unexpected PUT');
        });
    final waiting = submit();
    expect(signatures, 1);
    attempt.cancel();
    attempt.cancel();
    final cancelled = throwsA(isA<EssUploadCancelled>());
    await expectLater(waiting, cancelled);
    await expectLater(submit(), cancelled);
    ticket.complete(credentials());
    await Future<void>.delayed(Duration.zero);
    expect(signatures, 1);
    expect(opened, 0);
    await expectLater(
        attempt.waitFor(Future<int>.error(StateError('late'))), cancelled);
  });

  test('cancellation stops retry backoff before another signing request',
      () async {
    final attempt = EssUploadAttempt();
    var signatures = 0;
    final transport = EssPreviewTransport(requestUploadUrl: (_) async {
      signatures++;
      throw const EssPreviewTicketRequestTransient();
    });
    final pending = transport.upload(
        file: file,
        mediaType: '3',
        nameExtension: 'mov',
        accessToken: 'test',
        attempt: attempt);
    await Future<void>.delayed(Duration.zero);
    attempt.cancel();
    await expectLater(pending, throwsA(isA<EssUploadCancelled>()));
    await Future<void>.delayed(const Duration(milliseconds: 420));
    expect(signatures, 1);
  });

  test('cancelling during a stalled local read releases the reader and socket',
      () async {
    final stalled = _WaitingFile();
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final client = _LoopbackClient(HttpClient(), server, _target);
    final attempt = EssUploadAttempt();
    final result = HttpOverrides.runZoned(
      () => EssPreviewTransport(requestUploadUrl: (_) async => credentials())
          .upload(
              file: stalled,
              mediaType: '3',
              nameExtension: 'mov',
              accessToken: 'test',
              attempt: attempt),
      createHttpClient: (_) => client,
    );
    await stalled.opened.future;
    attempt.cancel();
    expect(client.closed, isTrue);
    await expectLater(result, throwsA(isA<EssUploadCancelled>()));
    expect(stalled.released.isCompleted, isTrue);
  });

  test('cancelling after the first real write stops further reads and progress',
      () async {
    const length = 256 * 1024;
    await file.writeAsBytes(List.filled(length, 42));
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final client = _LoopbackClient(HttpClient(), server, _target);
    final attempt = EssUploadAttempt();
    final progress = <int>[];
    var signatures = 0;
    final result = HttpOverrides.runZoned(
      () => EssPreviewTransport(requestUploadUrl: (_) async {
        signatures++;
        return credentials();
      }).upload(
          file: file,
          mediaType: '3',
          nameExtension: 'mov',
          accessToken: 'test',
          attempt: attempt,
          onProgress: (sent, total) {
            progress.add(sent);
            if (sent > 0) attempt.cancel();
          }),
      createHttpClient: (_) => client,
    );
    await expectLater(result, throwsA(isA<EssUploadCancelled>()));
    expect(progress, [0, allOf(greaterThan(0), lessThan(length))]);
    expect(signatures, 1);
    expect(client.closed, isTrue);
  });

  test(
      'reports completed writes and can cancel while waiting for the storage callback',
      () async {
    const length = 256 * 1024;
    await file.writeAsBytes(List.filled(length, 42));
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final completedBody = Completer<int>();
    final done = server.listen((request) async {
      completedBody
          .complete(await request.fold<int>(0, (n, chunk) => n + chunk.length));
    });
    addTearDown(done.cancel);
    final client = _LoopbackClient(HttpClient(), server, _target);
    final attempt = EssUploadAttempt();
    final progress = <int>[];
    final result = HttpOverrides.runZoned(
      () => EssPreviewTransport(requestUploadUrl: (_) async => credentials())
          .upload(
              file: file,
              mediaType: '3',
              nameExtension: 'mov',
              accessToken: 'test',
              attempt: attempt,
              onProgress: (sent, total) {
                expect(total, length);
                progress.add(sent);
              }),
      createHttpClient: (_) => client,
    );
    expect(await completedBody.future, length);
    expect(progress.first, 0);
    expect(progress.last, length);
    expect(progress.length, greaterThan(2));
    for (var i = 1; i < progress.length; i++) {
      expect(progress[i], greaterThan(progress[i - 1]));
    }
    attempt.cancel();
    expect(client.closed, isTrue);
    await expectLater(result, throwsA(isA<EssUploadCancelled>()));
  });

  for (final urlKey in ['Url', 'url', 'URL']) {
    test('uploads actual bytes and decodes $urlKey', () async {
      expect(
          await serve(
              status: 200,
              body: jsonEncode({'Status': 'OK', urlKey: _download})),
          _download);
    });
  }

  test('recovers an unopened connection without signing a second object',
      () async {
    expect(
        await serve(
            status: 200,
            body: jsonEncode({'Status': 'ok', 'Url': _download}),
            loseFirstConnection: true),
        _download);
  });

  test('sends a fresh ticket even when its Expires predates the device clock',
      () async {
    expect(
        await serve(
            status: 200,
            target: 'https://upload.invalid/?Expires=1',
            body: jsonEncode({'Status': 'ok', 'Url': _download})),
        _download);
  });

  test('only definitive expiration responses produce a retryable ticket error',
      () async {
    await expectLater(
        serve(status: 403, body: '<Code>RequestExpired</Code>', onePut: true),
        throwsA(isA<EssPreviewTicketExpired>()));
    await expectLater(
        serve(status: 403, body: 'access denied secret'),
        throwsA(isA<HttpException>().having(
            (e) => e.toString(), 'description', isNot(contains('secret')))));
  });

  test('rejects bad statuses, unsafe download URLs and malformed callbacks',
      () async {
    for (final body in [
      jsonEncode({'Status': 'error', 'Url': _download}),
      jsonEncode({'Status': 'ok', 'Url': 'http://plain.invalid/file'}),
      '{"Status":"ok"}',
      'broken',
    ]) {
      await expectLater(
          serve(status: 200, body: body), throwsA(isA<HttpException>()));
    }
  });

  for (final failure in <Exception>[
    const SocketException('secret socket details'),
    TimeoutException('secret timeout details'),
    const EssPreviewTicketRequestTransient(),
  ]) {
    test(
        'classifies transient signing ${failure.runtimeType} without leaking details',
        () async {
      final transport =
          EssPreviewTransport(requestUploadUrl: (_) async => throw failure);
      await expectLater(
          transport.requestTicket(
              mediaType: '0', nameExtension: 'jpg', accessToken: 'secret'),
          throwsA(isA<EssPreviewTicketRequestTransient>().having(
              (e) => e.toString(), 'message', isNot(contains('secret')))));
    });
  }

  for (final failure in <Exception>[
    const SocketException('secret socket details'),
    TimeoutException('secret timeout details'),
    const HandshakeException('secret TLS details'),
  ]) {
    test(
        'classifies PUT connect ${failure.runtimeType} before reading the file',
        () async {
      final client = _UnreachableClient(failure);
      final transport =
          EssPreviewTransport(requestUploadUrl: (_) async => credentials());
      final ticket = await transport.requestTicket(
          mediaType: '3', nameExtension: 'mov', accessToken: 'secret');
      final operation = HttpOverrides.runZoned(
          () => transport.put(file: file, ticket: ticket),
          createHttpClient: (_) => client);
      if (failure is HandshakeException) {
        await expectLater(
            operation,
            throwsA(isA<HttpException>().having(
                (e) => e.toString(), 'message', isNot(contains('secret')))));
      } else {
        await expectLater(
            operation,
            throwsA(isA<EssPreviewPutNotStarted>().having(
                (e) => e.toString(), 'message', isNot(contains('secret')))));
      }
      expect(client.opens, 1);
      expect(client.closed, isTrue);
    });
  }

  test('rejects invalid credentials before PUT and hides signing errors',
      () async {
    for (final request in <EssUploadUrlRequester>[
      (_) async => credentials(error: 1),
      (_) async => {
            'data': {'url': _target, 'callback': 'opaque', 'errorCode': 0}
          },
      for (final id in [null, '', '  ', 4])
        (_) async => credentials(objectId: id),
      (_) async => credentials(target: 'http://upload.invalid/'),
      (_) async => {
            'data': {'url': _target}
          },
      (_) async => throw Exception('request failed with secret'),
    ]) {
      await expectLater(
        EssPreviewTransport(requestUploadUrl: request).requestTicket(
          mediaType: '0',
          nameExtension: 'jpg',
          accessToken: 'secret',
        ),
        throwsA(isA<HttpException>()
            .having((e) => e.toString(), 'message', isNot(contains('secret')))),
      );
    }
  });
}
