import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:live_photo_kit/ess_preview_upload.dart';
import 'package:live_photo_kit/live_photo_kit.dart';
import 'package:live_photo_kit/src/api/photo_picker.dart'
    show createPhotoPickerResult;
import 'package:live_photo_kit/src/ess/ess_preview_transport.dart';
import 'package:live_photo_kit/src/media/media_asset.dart';
import 'package:live_photo_kit/src/media/media_bridge.dart';
import 'package:live_photo_kit/src/media/photo_edit.dart';
import 'package:live_photo_kit/src/media/photo_submission.dart';

class _RecordingTransport extends EssPreviewTransport {
  _RecordingTransport(EssUploadUrlRequester requestUploadUrl)
      : super(requestUploadUrl: requestUploadUrl);

  final puts = <(String, String, String)>[];
  Future<void> Function(EssPreviewTicket ticket)? beforePut;

  @override
  Future<String> put(
      {required File file, required EssPreviewTicket ticket}) async {
    final name = file.uri.pathSegments.last;
    puts.add((name, ticket.mediaType, ticket.nameExtension));
    await beforePut?.call(ticket);
    return 'https://preview.example/$name';
  }
}

void main() {
  late Directory root;
  late _RecordingTransport transport;
  late EssPreviewUploader uploader;
  late List<Map<String, String>> requests;
  late Completer<void> firstRequest;
  var token = 'test-user-token';

  setUp(() async {
    root = await Directory.systemTemp.createTemp('ess-preview-test-');
    token = 'test-user-token';
    requests = [];
    firstRequest = Completer<void>();
    transport = _RecordingTransport((params) async {
      requests.add(Map.of(params));
      if (!firstRequest.isCompleted) firstRequest.complete();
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
  PreparedPhoto media(String id, PhotoKind kind, {bool edit = false}) {
    final image = File('${root.path}/$id.jpg')..writeAsBytesSync([1]);
    final video = File('${root.path}/$id.mov')..writeAsBytesSync([2]);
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
                'bytes': 1,
                'isOriginal': true,
              }
          ],
        }));
  }

  PhotoPickerResult selection(List<PreparedPhoto> media) =>
      createPhotoPickerResult(media, MediaBridge());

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
