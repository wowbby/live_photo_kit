import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_photo_kit/ess_preview_upload.dart';
import 'package:live_photo_kit/live_photo_kit.dart';
import 'package:live_photo_kit/src/api/photo_picker.dart'
    show createPhotoPickerResult;
import 'package:live_photo_kit/src/ess/ess_picker_options.dart';
import 'package:live_photo_kit/src/ess/ess_preview_transport.dart'
    show
        EssPreviewTransport,
        EssPreviewTicket,
        EssPreviewTicketExpired,
        EssPreviewPutNotStarted;
import 'package:live_photo_kit/src/media/media_asset.dart';
import 'package:live_photo_kit/src/media/media_bridge.dart';
import 'package:live_photo_kit/src/media/photo_edit.dart';
import 'package:live_photo_kit/src/media/photo_submission.dart';

class _RecordingTransport extends EssPreviewTransport {
  _RecordingTransport(EssUploadUrlRequester requestUploadUrl)
      : super(requestUploadUrl: requestUploadUrl);

  final puts = <(String, String, String)>[];
  final putTickets = <EssPreviewTicket>[];
  Future<void> Function(EssPreviewTicket ticket)? beforePut;

  @override
  Future<String> put(
      {required File file, required EssPreviewTicket ticket}) async {
    final name = file.uri.pathSegments.last;
    puts.add((name, ticket.mediaType, ticket.nameExtension));
    putTickets.add(ticket);
    await beforePut?.call(ticket);
    return 'https://preview.example/$name';
  }
}

enum _PutFault { partialWrite, responseLost, status203, status503 }

class _ScriptedClient extends Fake implements HttpClient {
  _ScriptedClient(this.fault, {this.consumeChunk});
  final Future<void> Function()? consumeChunk;
  final _PutFault? fault;
  final requests = <_ScriptedRequest>[];
  bool closed = false;

  @override
  set connectionTimeout(Duration? timeout) {}

  @override
  Future<HttpClientRequest> putUrl(Uri url) async {
    final request = _ScriptedRequest(fault, consumeChunk);
    requests.add(request);
    return request;
  }

  @override
  void close({bool force = false}) => closed = true;
}

class _Headers extends Fake implements HttpHeaders {
  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {}
}

class _ScriptedRequest extends Fake implements HttpClientRequest {
  _ScriptedRequest(this.fault, this.consumeChunk);
  final Future<void> Function()? consumeChunk;
  final _PutFault? fault;
  int bytesRead = 0;
  int responseRequests = 0;

  @override
  final HttpHeaders headers = _Headers();
  @override
  int contentLength = 0;
  @override
  bool followRedirects = true;

  @override
  Future<void> addStream(Stream<List<int>> stream) async {
    await for (final chunk in stream) {
      bytesRead += chunk.length;
      await consumeChunk?.call();
      if (fault == _PutFault.partialWrite) {
        throw const SocketException('connection lost after the first chunk');
      }
    }
  }

  @override
  Future<HttpClientResponse> close() async {
    responseRequests++;
    if (fault == _PutFault.responseLost) {
      throw TimeoutException('response lost after writing the complete body');
    }
    return _HttpStatusResponse(switch (fault) {
      null => 200,
      _PutFault.status203 => 203,
      _ => 503,
    });
  }
}

class _HttpStatusResponse extends Fake implements HttpClientResponse {
  _HttpStatusResponse(this.statusCode);

  @override
  final int statusCode;

  @override
  Future<S> fold<S>(S initialValue, S Function(S, List<int>) combine) async {
    const body = '{"Status":"ok","Url":"https://preview.example/object"}';
    return combine(initialValue, utf8.encode(body));
  }
}

class _SyntheticFile extends Fake implements File {
  @override
  Future<int> length() async => 4;

  @override
  Stream<List<int>> openRead([int? start, int? end]) => Stream.fromIterable([
        [1],
        [2],
        [3],
        [4]
      ]);
}

void main() {
  late Directory root;
  late _RecordingTransport transport;
  late EssPreviewUploader uploader;
  late List<Map<String, String>> requests;
  late Completer<void> firstRequest;
  Future<void> Function(Map<String, String>)? beforeSigning;
  var token = 'test-user-token';

  setUp(() async {
    root = await Directory.systemTemp.createTemp('ess-preview-test-');
    token = 'test-user-token';
    requests = [];
    beforeSigning = null;
    firstRequest = Completer<void>();
    transport = _RecordingTransport((params) async {
      requests.add(Map.of(params));
      if (!firstRequest.isCompleted) firstRequest.complete();
      if (beforeSigning != null) await beforeSigning!(params);
      return {
        'data': {
          'url': 'https://upload.example/object-${requests.length}',
          'callback': 'secret-callback',
          'errorCode': 0,
        }
      };
    });
    uploader = EssPreviewUploader.withTransport(
        transport: transport, getAccessToken: () async => token);
  });
  tearDown(() => root.delete(recursive: true));

  // Resource bodies are synthetic. The fake PUT only records the delivery.
  PreparedPhoto media(String id, PhotoKind kind,
      {bool edit = false, int videoBytes = 1}) {
    final image = File('${root.path}/$id.jpg')..writeAsBytesSync([1]);
    final video = File('${root.path}/$id.mov')
      ..writeAsBytesSync(List.filled(videoBytes, 2));
    final copy = File('${root.path}/$id-edit.png')..writeAsBytesSync([3]);
    return PreparedPhoto(
        selected: SelectedAsset(
            id: id,
            name: id,
            edit: edit
                ? PhotoEditResult(
                    sourceAssetId: id,
                    path: copy.path,
                    width: 1,
                    height: 1,
                    bytes: 1,
                    sourceSha256: 'test',
                    recipe: PhotoEditRecipe())
                : null),
        media: MediaAsset.fromMap({
          'assetId': id,
          'format': kind == PhotoKind.live ? 'livePhoto' : kind.name,
          'status': kind == PhotoKind.still ? 'still' : 'verified',
          'canPreview': kind != PhotoKind.still,
          'exportReady': true,
          'stillPath': image.path,
          if (kind != PhotoKind.still) 'videoPath': video.path,
          'resources': [
            {
              'path': image.path,
              'name': '$id.jpg',
              'role': 'originalPhoto',
              'mimeType': 'image/jpeg',
              'bytes': 1,
              'isOriginal': kind != PhotoKind.video,
            },
            if (kind != PhotoKind.still)
              {
                'path': video.path,
                'name': '$id.mov',
                'role': 'pairedVideo',
                'mimeType': 'video/quicktime',
                'bytes': videoBytes,
                'isOriginal': true,
              }
          ],
        }));
  }

  PhotoPickerResult selection(List<PreparedPhoto> media) =>
      createPhotoPickerResult(media, MediaBridge());

  testWidgets('invalid H5 editing options never open the album or prefetch',
      (tester) async {
    await tester.pumpWidget(const SizedBox());
    final context = tester.element(find.byType(SizedBox));
    var albumCalls = 0;
    const channel = MethodChannel('live_photo_kit/media');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel,
        (call) async {
      albumCalls++;
      throw PlatformException(code: 'permission_denied');
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null));
    for (final flags in [
      {'allowEditing': false, 'requireCropOnConfirm': true},
      for (final key in ['allowEditing', 'requireCropOnConfirm'])
        for (final bad in [null, 'true', 1, 0]) {key: bad},
    ]) {
      final result = await uploader.handleH5Call(context, {
        ...flags,
        'prefetch': [
          {'mimeType': 'image/jpeg', 'count': 1}
        ]
      });
      expect(result, {'status': 'error', 'code': 'invalidArgument'},
          reason: '$flags');
    }
    expect(albumCalls, 0);
    expect(requests, isEmpty);
  });

  test('maps each H5 editing mode to picker behavior for this call', () {
    for (final (flags, canEdit, needsStillCrop) in [
      (<String, dynamic>{}, true, false),
      ({'allowEditing': false}, false, false),
      ({'allowEditing': true, 'requireCropOnConfirm': false}, true, false),
      ({'requireCropOnConfirm': true}, true, true),
    ]) {
      final options = parseEssPickerOptions(flags, embeddedInHostRoute: true)!;
      expect(options.allowEditing, canEdit);
      expect(options.requireStillCropOnConfirm, needsStillCrop);
      // The legacy crop flow also edits motion photos.
      expect(options.requireCropOnConfirm, isFalse);
    }
  });

  test('the host configures an upload limit of 1 through 18', () {
    EssPreviewUploader make(int limit) => EssPreviewUploader(
        requestUploadUrl: transport.requestUploadUrl,
        getAccessToken: () async => token,
        maxConcurrentUploads: limit);
    expect(uploader.maxConcurrentUploads, 3);
    expect(make(1).maxConcurrentUploads, 1);
    expect(make(18).maxConcurrentUploads, 18);
    for (final invalid in [0, 19]) {
      expect(() => make(invalid), throwsRangeError);
    }
  });

  for (final limit in [1, 6, 18]) {
    test('uploads nine live pairs with at most $limit active files', () async {
      final configured = EssPreviewUploader.withTransport(
          transport: transport,
          getAccessToken: () async => token,
          maxConcurrentUploads: limit);
      final saturated = Completer<void>();
      final unblock = Completer<void>();
      var active = 0;
      var peak = 0;
      transport.beforePut = (_) async {
        active++;
        if (active > peak) peak = active;
        if (active == limit && !saturated.isCompleted) saturated.complete();
        await unblock.future;
        active--;
      };
      final picked =
          selection(List.generate(9, (i) => media('live-$i', PhotoKind.live)));
      final pending =
          configured.chooseMediaAndUploadToEss(pick: () async => picked);
      try {
        await saturated.future.timeout(const Duration(seconds: 2));
        expect(picked.isDisposed, isFalse);
      } finally {
        unblock.complete();
      }
      final result = await pending;
      expect(peak, limit);
      expect(result['status'], 'success');
      expect(result['items'], [
        for (var i = 0; i < 9; i++)
          {
            'kind': 'live',
            'imageUrl': 'https://preview.example/live-$i.jpg',
            'videoUrl': 'https://preview.example/live-$i.mov'
          }
      ]);
      expect(picked.isDisposed, isTrue);
    });
  }

  test('a failed worker keeps the selection alive until active PUTs finish',
      () async {
    final configured = EssPreviewUploader.withTransport(
        transport: transport,
        getAccessToken: () async => token,
        maxConcurrentUploads: 2);
    final videoStarted = Completer<void>();
    final holdVideo = Completer<void>();
    final imageFailed = Completer<void>();
    transport.beforePut = (ticket) async {
      if (ticket.mediaType == '3') {
        videoStarted.complete();
        await holdVideo.future;
      } else {
        await videoStarted.future;
        imageFailed.complete();
        throw StateError('upload failed');
      }
    };
    final picked = selection(
        [media('pair', PhotoKind.live), media('queued', PhotoKind.still)]);
    final result =
        configured.chooseMediaAndUploadToEss(pick: () async => picked);
    try {
      await imageFailed.future.timeout(const Duration(seconds: 2));
      await Future<void>.delayed(Duration.zero);
      expect(picked.isDisposed, isFalse);
      expect(transport.puts, hasLength(2));
    } finally {
      holdVideo.complete();
    }
    expect(await result, {
      'status': 'error',
      'code': 'uploadFailed',
      'index': 0,
      'role': 'image'
    });
    expect(transport.puts, hasLength(2));
    expect(picked.isDisposed, isTrue);
  });

  test('speculative signing stays capped at three for a larger upload pool',
      () async {
    final saturated = Completer<void>();
    final unblock = Completer<void>();
    final pick = Completer<PhotoPickerResult>();
    var signatures = 0;
    final configured = EssPreviewUploader(
        getAccessToken: () async => token,
        maxConcurrentUploads: 9,
        requestUploadUrl: (parameters) async {
          signatures++;
          if (signatures == 3) saturated.complete();
          await unblock.future;
          return {
            'data': {
              'url': 'https://upload.example/prepared',
              'callback': 'test'
            }
          };
        });
    final result = configured.chooseMediaAndUploadToEss(
        pick: () => pick.future,
        prefetch: const [EssPreviewHint(mimeType: 'image/jpeg', count: 9)]);
    try {
      await saturated.future.timeout(const Duration(seconds: 2));
      expect(signatures, 3);
      pick.complete(PhotoPickerResult.cancelled());
      expect((await result)['status'], 'cancelled');
    } finally {
      unblock.complete();
    }
    expect(signatures, 3);
  });

  testWidgets(
      'unresponsive login completes the call and releases the selection',
      (tester) async {
    final pending = Completer<String>();
    final picked = selection([media('a', PhotoKind.still)]);
    final waiting = EssPreviewUploader.withTransport(
        transport: transport, getAccessToken: () => pending.future);
    final response =
        waiting.chooseMediaAndUploadToEss(pick: () async => picked);
    await tester.pump();
    await tester.pump(const Duration(seconds: 11));
    expect(
        await response, {'status': 'error', 'code': 'authenticationRequired'});
    expect(picked.isDisposed, isTrue);
    expect(requests, isEmpty);
  });

  test('a count without format does not reserve tickets; cancel sends no files',
      () async {
    final choice = Completer<PhotoPickerResult>();
    final result = uploader.chooseMediaAndUploadToEss(
        pick: () => choice.future, maxCount: 4);
    await Future<void>.delayed(Duration.zero);
    expect(requests, isEmpty);
    expect(transport.puts, isEmpty);
    choice.complete(const PhotoPickerResult.cancelled());
    expect(await result, {'status': 'cancelled', 'items': []});
    expect(requests, isEmpty);
    expect(transport.puts, isEmpty);
  });

  test('format hints can reserve before confirmation; cancelling never PUTs',
      () async {
    final choice = Completer<PhotoPickerResult>();
    final result = uploader.chooseMediaAndUploadToEss(
        pick: () => choice.future,
        maxCount: 1,
        prefetch: const [EssPreviewHint(mimeType: 'image/jpeg', count: 1)]);
    await firstRequest.future.timeout(const Duration(seconds: 2));
    expect(requests.single, {
      'accessToken': token,
      'appType': '617',
      'mediaType': '0',
      'nameExtension': 'jpg',
      'uploadMethod': '0'
    });
    expect(transport.puts, isEmpty);
    choice.complete(const PhotoPickerResult.cancelled());
    expect((await result)['status'], 'cancelled');
    expect(transport.puts, isEmpty);
  });

  test('two JPEG hints reserve two tickets; unused tickets stay in their call',
      () async {
    final firstChoice = Completer<PhotoPickerResult>();
    final firstCall = uploader.chooseMediaAndUploadToEss(
        pick: () => firstChoice.future,
        maxCount: 2,
        prefetch: const [EssPreviewHint(mimeType: 'image/jpeg', count: 2)]);
    await firstRequest.future.timeout(const Duration(seconds: 2));
    expect(requests, hasLength(2));
    firstChoice.complete(selection([media('first', PhotoKind.still)]));
    expect((await firstCall)['status'], 'success');
    expect(transport.puts, hasLength(1));
    expect(requests, hasLength(2));

    // A second H5 call must acquire its own credential.
    final secondCall = await uploader.chooseMediaAndUploadToEss(
        pick: () async => selection([media('second', PhotoKind.still)]));
    expect(secondCall['status'], 'success');
    expect(requests, hasLength(3));
    expect(transport.puts, hasLength(2));
  });

  test('a login change while picking forces new credentials on confirmation',
      () async {
    final choice = Completer<PhotoPickerResult>();
    final result = uploader.chooseMediaAndUploadToEss(
        pick: () => choice.future,
        prefetch: const [EssPreviewHint(mimeType: 'image/jpeg', count: 1)]);
    await firstRequest.future.timeout(const Duration(seconds: 2));
    token = 'new-login';
    choice.complete(selection([media('a', PhotoKind.still)]));
    expect((await result)['status'], 'success');
    expect(requests.map((r) => r['accessToken']),
        ['test-user-token', 'new-login']);
    expect(transport.puts, hasLength(1));
  });

  test('hints above the allowed selection count are rejected before picking',
      () async {
    var openedPicker = false;
    final result = await uploader.chooseMediaAndUploadToEss(
        maxCount: 2,
        pick: () async {
          openedPicker = true;
          return const PhotoPickerResult.cancelled();
        },
        prefetch: const [
          EssPreviewHint(mimeType: 'image/jpeg', count: 2),
          EssPreviewHint(mimeType: 'image/png', count: 1),
        ]);
    expect(result['status'], 'error');
    expect(result['code'], 'invalidArgument');
    expect(openedPicker, isFalse);
    expect(requests, isEmpty);
  });

  test('reuses an exact ticket and pairs a live image and MOV in one H5 item',
      () async {
    final choice = Completer<PhotoPickerResult>();
    final result = uploader.chooseMediaAndUploadToEss(
        pick: () => choice.future,
        prefetch: const [EssPreviewHint(mimeType: 'image/jpeg', count: 1)]);
    await firstRequest.future.timeout(const Duration(seconds: 2));
    final picked = selection([media('a', PhotoKind.live)]);
    choice.complete(picked);
    expect(await result, {
      'status': 'success',
      'items': [
        {
          'kind': 'live',
          'imageUrl': 'https://preview.example/a.jpg',
          'videoUrl': 'https://preview.example/a.mov'
        }
      ]
    });
    expect(picked.isDisposed, isTrue);
    expect(requests.map((r) => r['nameExtension']), ['jpg', 'mov']);
    expect(transport.puts,
        unorderedEquals([('a.jpg', '0', 'jpg'), ('a.mov', '3', 'mov')]));
  });

  test('edited live image uses PNG despite a speculative JPEG credential',
      () async {
    final choice = Completer<PhotoPickerResult>();
    final result = uploader.chooseMediaAndUploadToEss(
        pick: () => choice.future,
        prefetch: const [EssPreviewHint(mimeType: 'image/jpeg', count: 1)]);
    await firstRequest.future.timeout(const Duration(seconds: 2));
    choice.complete(selection([media('a', PhotoKind.live, edit: true)]));
    expect((await result)['items'], [
      {'kind': 'still', 'imageUrl': 'https://preview.example/a-edit.png'}
    ]);
    expect(requests.map((r) => r['nameExtension']), ['jpg', 'png']);
    expect(transport.puts, [('a-edit.png', '0', 'png')]);
  });

  test('mixed selection retains picker order and omits standalone video cover',
      () async {
    final picked = selection([
      media('first', PhotoKind.video),
      media('second', PhotoKind.still),
      media('third', PhotoKind.live)
    ]);
    final result =
        await uploader.chooseMediaAndUploadToEss(pick: () async => picked);
    expect(result['items'], [
      {'kind': 'video', 'videoUrl': 'https://preview.example/first.mov'},
      {'kind': 'still', 'imageUrl': 'https://preview.example/second.jpg'},
      {
        'kind': 'live',
        'imageUrl': 'https://preview.example/third.jpg',
        'videoUrl': 'https://preview.example/third.mov'
      }
    ]);
    expect(transport.puts, hasLength(4));
  });

  test('expired video ticket is replaced without reuploading the live image',
      () async {
    var expired = false;
    transport.beforePut = (ticket) async {
      if (ticket.mediaType == '3' && !expired) {
        expired = true;
        throw const EssPreviewTicketExpired();
      }
    };
    final result = await uploader.chooseMediaAndUploadToEss(
        pick: () async => selection([media('a', PhotoKind.live)]));
    expect(result['status'], 'success');
    expect(requests.where((r) => r['mediaType'] == '0'), hasLength(1));
    expect(requests.where((r) => r['mediaType'] == '3'), hasLength(2));
    expect(transport.puts.where((p) => p.$2 == '0'), hasLength(1));
  });

  test('confirmed signing retries a transient error with the same parameters',
      () async {
    beforeSigning = (_) async {
      if (requests.length == 1) throw const EssPreviewTicketRequestTransient();
    };
    final picked = selection([media('single', PhotoKind.still)]);
    final result =
        await uploader.chooseMediaAndUploadToEss(pick: () async => picked);
    expect(result, {
      'status': 'success',
      'items': [
        {'kind': 'still', 'imageUrl': 'https://preview.example/single.jpg'}
      ],
    });
    expect(requests, hasLength(2));
    expect(requests.last, requests.first);
    expect(transport.puts, [('single.jpg', '0', 'jpg')]);
    expect(picked.isDisposed, isTrue);
  });

  test('a failed prefetch leaves the confirmed file its own retry', () async {
    final pick = Completer<PhotoPickerResult>();
    beforeSigning = (_) async {
      if (requests.length < 3) {
        throw TimeoutException('test credential timeout');
      }
    };
    final pending = uploader.chooseMediaAndUploadToEss(
        pick: () => pick.future,
        prefetch: const [EssPreviewHint(mimeType: 'image/jpeg', count: 1)]);
    await firstRequest.future;
    pick.complete(selection([media('speculative', PhotoKind.still)]));
    expect((await pending)['status'], 'success');
    expect(requests, hasLength(3));
    expect(
        requests.every((params) => params['nameExtension'] == 'jpg'), isTrue);
    expect(transport.puts, [('speculative.jpg', '0', 'jpg')]);
  });

  test('reconnects the live video with its ticket after its image succeeded',
      () async {
    final serial = EssPreviewUploader.withTransport(
        transport: transport,
        getAccessToken: () async => token,
        maxConcurrentUploads: 1);
    transport.beforePut = (ticket) async {
      if (ticket.mediaType == '3' && transport.puts.length == 2) {
        throw const EssPreviewPutNotStarted();
      }
    };
    final result = await serial.chooseMediaAndUploadToEss(
        pick: () async => selection([media('pair', PhotoKind.live)]));
    expect(requests.map((p) => p['nameExtension']), ['jpg', 'mov']);
    expect(transport.puts, [
      ('pair.jpg', '0', 'jpg'),
      ('pair.mov', '3', 'mov'),
      ('pair.mov', '3', 'mov'),
    ]);
    expect(transport.putTickets.last, same(transport.putTickets[1]));
    expect(result, {
      'status': 'success',
      'items': [
        {
          'kind': 'live',
          'imageUrl': 'https://preview.example/pair.jpg',
          'videoUrl': 'https://preview.example/pair.mov'
        }
      ],
    });
  });

  test('each file in a live pair has its own retry budget', () async {
    var imageSignatures = 0;
    var videoPuts = 0;
    beforeSigning = (params) async {
      if (params['nameExtension'] == 'jpg' && ++imageSignatures == 1) {
        throw const EssPreviewTicketRequestTransient();
      }
    };
    transport.beforePut = (ticket) async {
      if (ticket.nameExtension == 'mov' && ++videoPuts == 1) {
        throw const EssPreviewPutNotStarted();
      }
    };
    final result = await uploader.chooseMediaAndUploadToEss(
        pick: () async => selection([media('both', PhotoKind.live)]));
    expect(result, {
      'status': 'success',
      'items': [
        {
          'kind': 'live',
          'imageUrl': 'https://preview.example/both.jpg',
          'videoUrl': 'https://preview.example/both.mov'
        }
      ]
    });
    expect(requests.map((p) => p['nameExtension']),
        unorderedEquals(['jpg', 'jpg', 'mov']));
    expect(transport.puts.map((p) => p.$1),
        unorderedEquals(['both.jpg', 'both.mov', 'both.mov']));
    final videoTickets =
        transport.putTickets.where((t) => t.nameExtension == 'mov').toList();
    expect(videoTickets.last, same(videoTickets.first));
  });

  test('signing and connection share one extra attempt per physical file',
      () async {
    beforeSigning = (_) async {
      if (requests.length == 1) throw const SocketException('unreachable');
    };
    transport.beforePut = (_) async => throw const EssPreviewPutNotStarted();
    final picked = selection([media('shared-budget', PhotoKind.still)]);
    final result =
        await uploader.chooseMediaAndUploadToEss(pick: () async => picked);
    expect(result, {
      'status': 'error',
      'code': 'uploadFailed',
      'index': 0,
      'role': 'image'
    });
    expect(requests, hasLength(2));
    expect(transport.putTickets, hasLength(1));
    expect(picked.isDisposed, isTrue);
  });

  for (final expiredFirst in [true, false]) {
    test('expiry and connection share one retry (expired first: $expiredFirst)',
        () async {
      transport.beforePut = (_) async {
        if ((transport.putTickets.length == 1) == expiredFirst) {
          throw const EssPreviewTicketExpired();
        }
        throw const EssPreviewPutNotStarted();
      };
      final result = await uploader.chooseMediaAndUploadToEss(
          pick: () async =>
              selection([media('shared-budget', PhotoKind.video)]));
      expect(result, {
        'status': 'error',
        'code': 'uploadFailed',
        'index': 0,
        'role': 'video'
      });
      expect(requests, hasLength(expiredFirst ? 2 : 1));
      expect(transport.putTickets, hasLength(2));
      expect(identical(transport.putTickets.first, transport.putTickets.last),
          !expiredFirst);
    });
  }

  for (final transient in [true, false]) {
    test(
        'persistent signing error is requested ${transient ? 'twice' : 'once'}',
        () async {
      beforeSigning = (_) async {
        if (transient) throw TimeoutException('test-user-token');
        throw const HttpException('invalid login test-user-token');
      };
      final result = await uploader.chooseMediaAndUploadToEss(
          pick: () async => selection([media('rejected', PhotoKind.video)]));
      expect(result, {
        'status': 'error',
        'code': 'uploadFailed',
        'index': 0,
        'role': 'video'
      });
      expect(requests, hasLength(transient ? 2 : 1));
      expect(transport.puts, isEmpty);
    });
  }

  for (final stalled in [false, true]) {
    test('upload handles a ${stalled ? "stalled" : "progressing"} socket',
        () async {
      final client = _ScriptedClient(null,
          consumeChunk: () => stalled
              ? Completer<void>().future
              : Future<void>.delayed(const Duration(milliseconds: 400)));
      final operation = HttpOverrides.runZoned(
          () => EssPreviewTransport(
                  requestUploadUrl: transport.requestUploadUrl,
                  uploadIdleTimeout: const Duration(seconds: 1))
              .upload(
                  file: _SyntheticFile(),
                  mediaType: '3',
                  nameExtension: 'mov',
                  accessToken: token),
          createHttpClient: (_) => client);
      await expectLater(
          operation.timeout(const Duration(seconds: 8)),
          stalled
              ? throwsA(isA<HttpException>())
              : completion('https://preview.example/object'));
      expect(requests, hasLength(1));
      expect(client.requests.single.bytesRead, stalled ? 1 : 4);
      expect(client.requests.single.responseRequests, stalled ? 0 : 1);
      expect(client.closed, isTrue);
    });
  }

  for (final fault in _PutFault.values) {
    test('never replays a PUT after ${fault.name}', () async {
      const bodyBytes = 256 * 1024;
      final client = _ScriptedClient(fault);
      final picked = selection(
          [media('ambiguous', PhotoKind.video, videoBytes: bodyBytes)]);
      final realTransport = EssPreviewUploader(
          requestUploadUrl: transport.requestUploadUrl,
          getAccessToken: () async => token);
      final result = await HttpOverrides.runZoned(
          () =>
              realTransport.chooseMediaAndUploadToEss(pick: () async => picked),
          createHttpClient: (_) => client);
      expect(result, {
        'status': 'error',
        'code': 'uploadFailed',
        'index': 0,
        'role': 'video'
      });
      expect(requests, hasLength(1));
      expect(client.requests, hasLength(1));
      final request = client.requests.single;
      expect(request.contentLength, bodyBytes);
      if (fault == _PutFault.partialWrite) {
        expect(request.bytesRead, inInclusiveRange(1, bodyBytes - 1));
        expect(request.responseRequests, 0);
      } else {
        expect(request.bytesRead, bodyBytes);
        expect(request.responseRequests, 1);
      }
      expect(client.closed, isTrue);
      expect(picked.isDisposed, isTrue);
    });
  }

  test('a failed pair returns only an error and does not leak request details',
      () async {
    transport.beforePut = (ticket) async {
      if (ticket.mediaType == '3') {
        throw StateError('test-user-token secret-callback ${root.path}');
      }
    };
    final picked = selection([media('private', PhotoKind.live)]);
    final result =
        await uploader.chooseMediaAndUploadToEss(pick: () async => picked);
    expect(result['status'], 'error');
    expect(result['index'], 0);
    expect(result['role'], 'video');
    expect(result['code'], isA<String>());
    final json = jsonEncode(result);
    for (final privateValue in [
      'preview.example',
      'test-user-token',
      'secret-callback',
      root.path
    ]) {
      expect(json, isNot(contains(privateValue)));
    }
    expect(picked.isDisposed, isTrue);
  });
}
