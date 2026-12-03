import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:live_photo_kit/src/ess/ess_preview_transport.dart';

const _download = 'https://download.invalid/preview?signature=test';
const _target = 'https://upload.invalid/signed?signature=private';

Map<String, dynamic> credentials(
        {String target = _target, dynamic error = 0}) =>
    {
      'data': {'url': target, 'callback': 'opaque', 'errorCode': error},
    };

// Only a loopback socket is opened. The transport still handles the complete
// request and reads a real HTTP response, including status and response bytes.
class _LoopbackClient extends Fake implements HttpClient {
  _LoopbackClient(this.inner, this.server);
  final HttpClient inner;
  final HttpServer server;
  bool closed = false;
  @override
  set connectionTimeout(Duration? timeout) => inner.connectionTimeout = timeout;
  @override
  Future<HttpClientRequest> putUrl(Uri url) {
    expect(url.toString(), _target);
    return inner.putUrl(Uri.http('127.0.0.1:${server.port}', '/put'));
  }

  @override
  void close({bool force = false}) {
    closed = force;
    inner.close(force: force);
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

  Future<String> serve({required int status, required String body}) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final client = _LoopbackClient(HttpClient(), server);
    final received = server.first.then((request) async {
      expect(request.method, 'PUT');
      expect(request.headers.contentLength, 3);
      expect(request.headers.contentType?.mimeType, 'application/octet-stream');
      expect(request.headers.value('x-oss-callback'), 'opaque');
      expect(request.headers.value(HttpHeaders.authorizationHeader), isNull);
      expect(await request.expand((chunk) => chunk).toList(), [1, 3, 5]);
      request.response.statusCode = status;
      request.response.write(body);
      await request.response.close();
    });
    final transport = EssPreviewTransport(requestUploadUrl: (params) async {
      expect(params, {
        'appType': '617',
        'mediaType': '3',
        'nameExtension': 'mov',
        'accessToken': 'secret',
        'uploadMethod': '0',
      });
      return credentials(error: '0');
    });
    try {
      return await HttpOverrides.runZoned(
        () => transport.upload(
            file: file,
            mediaType: '3',
            nameExtension: 'mov',
            accessToken: 'secret'),
        createHttpClient: (_) => client,
      );
    } finally {
      await server.close(force: true);
      await received;
      expect(client.closed, isTrue);
    }
  }

  for (final urlKey in ['Url', 'url', 'URL']) {
    test('uploads actual bytes and decodes $urlKey', () async {
      expect(
          await serve(
              status: 200,
              body: jsonEncode({'Status': 'OK', urlKey: _download})),
          _download);
    });
  }

  test('reserves known formats before selecting a file; rejects expired ticket',
      () async {
    final transport = EssPreviewTransport(
        requestUploadUrl: (_) async =>
            credentials(target: 'https://upload.invalid/?Expires=1'));
    final ticket = await transport.requestTicket(
        mediaType: '0', nameExtension: 'heic', accessToken: 'a');
    expect(ticket.mediaType, '0');
    expect(ticket.nameExtension, 'heic');
    await expectLater(transport.put(file: file, ticket: ticket),
        throwsA(isA<EssPreviewTicketExpired>()));
  });

  test('only definitive expiration responses produce a retryable ticket error',
      () async {
    await expectLater(serve(status: 403, body: '<Code>RequestExpired</Code>'),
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

  test('rejects invalid credentials before PUT and hides signing errors',
      () async {
    for (final request in <EssUploadUrlRequester>[
      (_) async => credentials(error: 1),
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
