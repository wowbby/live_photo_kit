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
        EssUploadAttempt,
        EssPreviewTicket,
        EssPreviewTicketExpired,
        EssPreviewPutNotStarted;
import 'package:live_photo_kit/src/media/media_asset.dart';
import 'package:live_photo_kit/src/media/media_bridge.dart';
import 'package:live_photo_kit/src/media/photo_edit.dart';
import 'package:live_photo_kit/src/media/photo_preparation.dart';
import 'package:live_photo_kit/src/media/photo_submission.dart';

class _RecordingTransport extends EssPreviewTransport {
  _RecordingTransport(EssUploadUrlRequester requestUploadUrl)
      : super(requestUploadUrl: requestUploadUrl);

  final puts = <(String, String, String)>[];
  void Function(File, EssPreviewTicket)? onFile;
  final putTickets = <EssPreviewTicket>[];
  final completedIds = <String, String>{};
  Future<void> Function(EssPreviewTicket ticket)? beforePut;
  void Function(void Function(int, int)? progress)? writeBody;

  @override
  Future<String> put({
    required File file,
    required EssPreviewTicket ticket,
    EssUploadAttempt? attempt,
    void Function(int sent, int total)? onProgress,
  }) async {
    onFile?.call(file, ticket);
    final name = file.uri.pathSegments.last;
    puts.add((name, ticket.mediaType, ticket.nameExtension));
    putTickets.add(ticket);
    writeBody?.call(onProgress);
    final gate = beforePut?.call(ticket);
    if (gate != null) await (attempt?.waitFor(gate) ?? gate);
    completedIds[name] = ticket.objectId;
    return 'https://preview.example/$name';
  }
}

// Exercise the real H5 handler, confirmation and retained files while the
// platform picker is controlled by the test.
class _OpenAlbum extends MediaBridge {
  _OpenAlbum(this.root, this.assets, this.visit, {this.stillRendition});
  final MediaAsset? stillRendition;
  final Directory root;
  final List<PreparedPhoto> assets;
  final Future<bool> Function(
      Future<void> Function() confirm, PhotoPreparation progress) visit;
  int openings = 0;

  @override
  Future<Directory> exportDirectory() async => root;
  @override
  Future<MediaAsset> inspectForSubmission(String id) async {
    final media = assets.firstWhere((photo) => photo.selected.id == id).media;
    // A platform can export a separate primary still when motion is disabled.
    if (!options.allowLivePhoto && media.isMotion && stillRendition != null) {
      return stillRendition!;
    }
    return media;
  }

  @override
  Future<T> withRetainedResources<T>(
          MediaAsset asset, Future<T> Function() use) =>
      use();

  @override
  Future<List<SelectedAsset>?> pick(
      BuildContext context, List<SelectedAsset> selected,
      {int maxAssets = 9,
      String completionLabel = '完成',
      bool enableCamera = false,
      bool saveCapturedToAlbum = false,
      Future<void> Function(List<SelectedAsset>)? onConfirm}) async {
    openings++;
    List<SelectedAsset> selection() =>
        assets.map((item) => item.selected).toList();
    return await visit(() => onConfirm!(selection()), preparation)
        ? selection()
        : null;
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
  TestWidgetsFlutterBinding.ensureInitialized();
  const mediaChannel = MethodChannel('live_photo_kit/media');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late Directory root;
  late _RecordingTransport transport;
  late EssPreviewUploader uploader;
  late List<Map<String, String>> requests;
  late Completer<void> firstRequest;
  Future<void> Function(Map<String, String>)? beforeSigning;
  var token = 'test-user-token';

  setUp(() async {
    root = await Directory.systemTemp.createTemp('ess-preview-test-');
    messenger.setMockMethodCallHandler(mediaChannel, (call) async {
      if (call.method != 'normalizeEssMedia') throw MissingPluginException();
      final source = File(call.arguments['sourcePath'] as String);
      if (source.path.endsWith('.jpg') || source.path.endsWith('.mp4')) {
        return 'original';
      }
      await File(call.arguments['outputPath'] as String).writeAsBytes([7]);
      return 'converted';
    });
    addTearDown(() => messenger.setMockMethodCallHandler(mediaChannel, null));
    token = 'test-user-token';
    requests = [];
    beforeSigning = null;
    firstRequest = Completer<void>();
    transport = _RecordingTransport((params) async {
      requests.add(Map.of(params));
      final number = requests.length;
      if (!firstRequest.isCompleted) firstRequest.complete();
      if (beforeSigning != null) await beforeSigning!(params);
      return {
        'data': {
          'url': 'https://upload.example/object-$number',
          'objectId': 'ess-$number',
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
      {bool edit = false, int videoBytes = 1, bool applePair = false}) {
    final photoExt = applePair ? 'heic' : 'jpg';
    final videoExt = applePair ? 'mov' : 'mp4';
    final image = File('${root.path}/$id.$photoExt')..writeAsBytesSync([1]);
    final video = File('${root.path}/$id.$videoExt')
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
              'name': '$id.$photoExt',
              'role': 'originalPhoto',
              'mimeType': applePair ? 'image/heic' : 'image/jpeg',
              'bytes': 1,
              'isOriginal': kind != PhotoKind.video,
            },
            if (kind != PhotoKind.still)
              {
                'path': video.path,
                'name': '$id.$videoExt',
                'role': 'pairedVideo',
                'mimeType': applePair ? 'video/quicktime' : 'video/mp4',
                'bytes': videoBytes,
                'isOriginal': true,
              }
          ],
        }));
  }

  PhotoPickerResult selection(List<PreparedPhoto> media) =>
      createPhotoPickerResult(media, MediaBridge());

  testWidgets('invalid H5 media flags never open the album or request tickets',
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
      for (final count in [
        0,
        10.0,
        1.5,
        '9',
        true,
        double.nan,
        double.infinity
      ])
        {'maxCount': count},
      {'allowEditing': false, 'requireCropOnConfirm': true},
      for (final bad in [null, '1', true, 0, -1, double.nan, double.infinity])
        {'maxUploadSizeMB': bad},
      for (final bad in ['', '  ', false, -1, 1.5, double.infinity, {}])
        {'appType': bad},
      for (final key in [
        'allowLivePhoto',
        'allowEditing',
        'requireCropOnConfirm'
      ])
        for (final bad in [null, 'true', 1, 0]) {key: bad},
    ]) {
      final result = await uploader.handleH5Call(context, flags);
      expect(result, {'status': 'error', 'code': 'invalidArgument'},
          reason: '$flags');
    }
    expect(albumCalls, 0);
    expect(requests, isEmpty);
  });

  testWidgets('H5 appType applies to both live resources and their retries',
      (tester) async {
    await tester.pumpWidget(const SizedBox());
    final context = tester.element(find.byType(SizedBox));
    await tester.runAsync(() async {
      final bridge =
          _OpenAlbum(root, [media('pair', PhotoKind.live)], (confirm, _) async {
        await confirm();
        return true;
      });
      final handler = EssPreviewUploader.withTransport(
          transport: transport,
          pickerBridge: bridge,
          getAccessToken: () async => token);
      for (final (arguments, expected) in <(Map<String, dynamic>, String)>[
        ({'appType': ' 00619 '}, '00619'),
        ({}, '617'),
        ({'appType': 620}, '620'),
        ({'appType': 621.0}, '621'),
        ({'appType': null}, '617'),
      ]) {
        requests.clear();
        var retryVideo = true;
        beforeSigning = (params) async {
          if (params['mediaType'] == '3' && retryVideo) {
            retryVideo = false;
            throw const EssPreviewTicketRequestTransient();
          }
        };
        final result = await handler
            .handleH5Call(context, {...arguments, 'allowLivePhoto': true});
        expect(result['status'], 'success');
        expect(
            requests.map((p) => (p['mediaType'], p['appType'])),
            unorderedEquals(
                [('0', expected), ('3', expected), ('3', expected)]));
      }
    });
  });

  testWidgets(
      'batch limit counts a live pair and allows a reduced selection exactly at the limit',
      (tester) async {
    await tester.pumpWidget(const SizedBox());
    final context = tester.element(find.byType(SizedBox));
    await tester.runAsync(() async {
      final photos = [
        media('pair', PhotoKind.live),
        media('still', PhotoKind.still)
      ];
      final bridge = _OpenAlbum(root, photos, (confirm, _) async {
        await expectLater(confirm(),
            throwsA(predicate((e) => e.toString() == '超过单次可上传的照片大小上限')));
        expect(requests, isEmpty);
        expect(transport.puts, isEmpty);
        expect(photos.map((item) => item.selected.id), ['pair', 'still']);
        photos.removeLast();
        await confirm();
        return true;
      });
      final result = await EssPreviewUploader.withTransport(
          transport: transport,
          pickerBridge: bridge,
          getAccessToken: () async => token).handleH5Call(context, {
        'maxUploadSizeMB': 2 / (1024 * 1024),
        'allowLivePhoto': true
      });
      expect(result['status'], 'success');
      expect(bridge.openings, 1);
      expect(transport.puts.map((job) => job.$1),
          unorderedEquals(['pair.jpg', 'pair.mp4']));
    });
  });

  testWidgets(
      'H5 waits for the original album through cancel, failure and a live-pair retry',
      (tester) async {
    await tester.pumpWidget(const SizedBox());
    final context = tester.element(find.byType(SizedBox));
    await tester.runAsync(() async {
      var first = true;
      var failed = false;
      final labels = <String>[];
      final held = Completer<void>();
      final begun = Completer<void>();
      late final _OpenAlbum bridge;
      bridge = _OpenAlbum(
          root, [media('pair', PhotoKind.live), media('last', PhotoKind.still)],
          (confirm, progress) async {
        progress.addListener(() {
          if (progress.isUploading) labels.add(progress.label);
        });
        final aborting = confirm();
        await begun.future.timeout(const Duration(seconds: 3));
        expect(progress.isUploading, isTrue);
        progress.cancel();
        await expectLater(aborting, throwsA(isA<PhotoPreparationCancelled>()));
        expect(transport.puts, hasLength(1));
        held.complete();
        first = false;
        await expectLater(
            confirm(),
            throwsA(isA<PhotoKitException>()
                .having((e) => e.message, 'message', '上传失败，请重试')));
        await confirm();
        return true;
      });
      transport.beforePut = (ticket) async {
        if (first) {
          begun.complete();
          await held.future;
        } else if (!failed) {
          failed = true;
          throw const SocketException('test failure');
        } else if (ticket.mediaType == '3') {
          expect(bridge.preparation.label, '正在上传…',
              reason: 'the live still alone has not finished a media item');
        }
      };
      final result = await EssPreviewUploader.withTransport(
              transport: transport,
              pickerBridge: bridge,
              maxConcurrentUploads: 1,
              getAccessToken: () async => token)
          .handleH5Call(context, {'maxCount': 2, 'allowLivePhoto': true});
      expect(bridge.openings, 1);
      expect(labels, containsAllInOrder(['正在上传…', '正在上传… 1/2', '正在上传… 2/2']));
      expect(result, {
        'status': 'success',
        'items': [
          {
            'kind': 'live',
            'imageUrl': 'https://preview.example/pair.jpg',
            'imageObjectId': transport.completedIds['pair.jpg'],
            'videoUrl': 'https://preview.example/pair.mp4',
            'videoObjectId': transport.completedIds['pair.mp4']
          },
          {
            'kind': 'still',
            'imageUrl': 'https://preview.example/last.jpg',
            'imageObjectId': transport.completedIds['last.jpg']
          },
        ]
      });
    });
  });

  for (final live in <bool?>[null, false, true]) {
    testWidgets('H5 requests only confirmed resources (allowLivePhoto: $live)',
        (tester) async {
      await tester.pumpWidget(const SizedBox());
      final context = tester.element(find.byType(SizedBox));
      await tester.runAsync(() async {
        final bridge = _OpenAlbum(root, [media('pair', PhotoKind.live)],
            (confirm, progress) async {
          await Future<void>.delayed(Duration.zero);
          expect(requests, isEmpty);
          expect(transport.puts, isEmpty);
          await confirm();
          return true;
        }, stillRendition: media('pair', PhotoKind.still).media);
        final result = await EssPreviewUploader.withTransport(
            transport: transport,
            pickerBridge: bridge,
            getAccessToken: () async => token).handleH5Call(context, {
          if (live != null) 'allowLivePhoto': live,
          'prefetch': [
            {'mimeType': 'video/quicktime', 'count': 1},
          ],
        });
        expect(result, {
          'status': 'success',
          'items': [
            {
              'kind': live == true ? 'live' : 'still',
              'imageUrl': 'https://preview.example/pair.jpg',
              'imageObjectId': transport.completedIds['pair.jpg'],
              if (live == true) 'videoUrl': 'https://preview.example/pair.mp4',
              if (live == true)
                'videoObjectId': transport.completedIds['pair.mp4'],
            },
          ],
        });
        final roles = live == true ? ['0', '3'] : ['0'];
        expect(requests.map((p) => p['mediaType']), unorderedEquals(roles));
        expect(transport.puts.map((p) => p.$2), unorderedEquals(roles));
      });
    });
  }

  testWidgets(
      'a platform returning a live pair for a still-only H5 call cannot start uploads',
      (tester) async {
    await tester.pumpWidget(const SizedBox());
    final context = tester.element(find.byType(SizedBox));
    await tester.runAsync(() async {
      final bridge = _OpenAlbum(root, [media('unexpected', PhotoKind.live)],
          (confirm, _) async {
        await expectLater(confirm(), throwsA(isA<PhotoKitException>()));
        return false;
      });
      final result = await EssPreviewUploader.withTransport(
          transport: transport,
          pickerBridge: bridge,
          getAccessToken: () async => token).handleH5Call(context, {});
      expect(result['status'], 'cancelled');
      expect(requests, isEmpty);
      expect(transport.puts, isEmpty);
    });
  });

  testWidgets(
      'photo wall weights live files by bytes and ignores duplicate retry bytes',
      (tester) async {
    await tester.pumpWidget(const SizedBox());
    final context = tester.element(find.byType(SizedBox));
    await tester.runAsync(() async {
      late void Function(int, int) video;
      final values = <double>[];
      final counts = <int>[];
      final ready = Completer<void>();
      final acknowledge = Completer<void>();
      transport.writeBody = (progress) {
        if (transport.puts.last.$1 == 'pair.jpg') {
          progress!(0, 1);
          progress(1, 1);
        } else {
          video = progress!;
        }
      };
      var expired = false;
      transport.beforePut = (ticket) async {
        if (ticket.mediaType == '0' && !expired) {
          expired = true;
          throw const EssPreviewTicketExpired();
        }
        if (transport.puts.length == 3) ready.complete();
        await acknowledge.future;
      };
      final bridge =
          _OpenAlbum(root, [media('pair', PhotoKind.live, videoBytes: 7)],
              (confirm, progress) async {
        progress.addListener(() {
          if (progress.isUploading) counts.add(progress.uploaded);
        });
        progress.photoProgress.addListener(() {
          if (progress.isUploading) values.add(progress.photoProgress.value);
        });
        final upload = confirm();
        await ready.future.timeout(const Duration(seconds: 3));
        video(1, 7);
        video(3, 7);
        video(7, 7);
        acknowledge.complete();
        await upload;
        return true;
      });
      final result = await EssPreviewUploader.withTransport(
          transport: transport,
          pickerBridge: bridge,
          getAccessToken: () async => token).handleH5Call(context, {
        'mediaTypes': ['photo'],
        'allowLivePhoto': true
      });
      expect(result['status'], 'success');
      expect(transport.puts.map((put) => put.$1),
          unorderedEquals(['pair.jpg', 'pair.jpg', 'pair.mp4']));
      // One of eight bytes rounds down to 12%. Replacing the expired ticket
      // must neither reset that 12% nor add the same image byte again.
      expect(counts, [0, 1]);
      expect(values, [.12, .25, .5, .99, 1.0]);
    });
  });

  testWidgets(
      'photo wall fills only the current third with the furthest pending photo',
      (tester) async {
    await tester.pumpWidget(const SizedBox());
    final context = tester.element(find.byType(SizedBox));
    await tester.runAsync(() async {
      final gates = <String, Completer<void>>{};
      final write = <String, void Function(int, int)>{};
      final ready = Completer<void>();
      transport.writeBody = (progress) {
        write[transport.puts.last.$1] = progress!;
      };
      transport.beforePut = (_) {
        final gate = Completer<void>();
        gates[transport.puts.last.$1] = gate;
        if (gates.length == 5) ready.complete();
        return gate.future;
      };
      Future<void> acknowledge(String name) async {
        gates[name]!.complete();
        await Future<void>.delayed(Duration.zero);
      }

      final values = <(int, double)>[];
      final bridge = _OpenAlbum(root, [
        media('first', PhotoKind.live, videoBytes: 9),
        media('pair', PhotoKind.live, videoBytes: 99),
        media('last', PhotoKind.still),
      ], (confirm, progress) async {
        void sample() =>
            values.add((progress.uploaded, progress.uploadFraction));
        progress.addListener(() {
          if (progress.isUploading && progress.uploaded == 3) sample();
        });
        final upload = confirm();
        await ready.future.timeout(const Duration(seconds: 3));
        sample();
        await acknowledge('first.jpg'); // No write callback for the image.
        sample();
        write['first.mp4']!(4, 9);
        write['pair.mp4']!(20, 99);
        sample(); // max(5/10, 20/100) = 50% of a single segment.
        write['pair.mp4']!(60, 99);
        sample();
        write['last.jpg']!(1, 1);
        sample(); // The still was sent but has not yet been confirmed.
        await acknowledge('last.jpg');
        sample();
        await acknowledge('pair.jpg');
        sample();
        await acknowledge('pair.mp4');
        sample();
        write['first.mp4']!(9, 9);
        sample();
        await acknowledge('first.mp4');
        await upload;
        return true;
      });
      final result = await EssPreviewUploader.withTransport(
          transport: transport,
          pickerBridge: bridge,
          maxConcurrentUploads: 5,
          getAccessToken: () async => token).handleH5Call(context, {
        'mediaTypes': ['photo'],
        'allowLivePhoto': true
      });
      expect(result['status'], 'success');
      expect(values.map((v) => v.$1), [0, 0, 0, 0, 0, 1, 1, 2, 2, 3]);
      // Each of the three steps is 100 units. Allow floating point rounding.
      expect(values.map((v) => v.$2 * 300), [
        for (final units in [0, 10, 50, 60, 99, 160, 161, 250, 299, 300])
          closeTo(units, 1e-9),
      ]);
    });
  });

  testWidgets(
      'a single video shows bytes written and waits for ESS to reach 100%',
      (tester) async {
    await tester.pumpWidget(const SizedBox());
    final context = tester.element(find.byType(SizedBox));
    await tester.runAsync(() async {
      final bodySent = Completer<void>();
      final acknowledged = Completer<void>();
      final labels = <String>[];
      transport.writeBody = (progress) {
        progress!(2, 8);
        progress(8, 8);
        bodySent.complete();
      };
      transport.beforePut = (_) => acknowledged.future;
      final bridge =
          _OpenAlbum(root, [media('movie', PhotoKind.video, videoBytes: 8)],
              (confirm, progress) async {
        progress.addListener(() {
          if (progress.isUploading) labels.add(progress.label);
        });
        final upload = confirm();
        await bodySent.future.timeout(const Duration(seconds: 3));
        expect(labels, containsAllInOrder(['正在上传…', '正在上传… 25%', '正在上传… 99%']));
        expect(labels, isNot(contains('正在上传… 100%')));
        acknowledged.complete();
        await upload;
        expect(labels.last, '正在上传… 100%');
        return true;
      });
      final result = await EssPreviewUploader.withTransport(
              transport: transport,
              pickerBridge: bridge,
              getAccessToken: () async => token)
          .handleH5Call(context, {'maxCount': 1});
      expect(result['status'], 'success');
    });
  });

  testWidgets(
      'only leaving the album resolves H5 after cancelling a pending ticket',
      (tester) async {
    await tester.pumpWidget(const SizedBox());
    final context = tester.element(find.byType(SizedBox));
    await tester.runAsync(() async {
      final leave = Completer<void>();
      final stopped = Completer<void>();
      final ticket = Completer<void>();
      beforeSigning = (_) => ticket.future;
      final bridge = _OpenAlbum(root, [media('movie', PhotoKind.video)],
          (confirm, progress) async {
        final pending = confirm();
        await firstRequest.future;
        progress.cancel();
        await expectLater(pending, throwsA(isA<PhotoPreparationCancelled>()));
        stopped.complete();
        await leave.future;
        return false;
      });
      var replied = false;
      final pending = EssPreviewUploader.withTransport(
              transport: transport,
              pickerBridge: bridge,
              getAccessToken: () async => token)
          .handleH5Call(
              context, {'maxCount': 1}).whenComplete(() => replied = true);
      await stopped.future.timeout(const Duration(seconds: 3));
      ticket.complete();
      await Future<void>.delayed(Duration.zero);
      expect(replied, isFalse);
      expect(transport.puts, isEmpty);
      leave.complete();
      expect(await pending, {'status': 'cancelled', 'items': []});
    });
  });

  test('H5 accepts integer-valued maxCount from WebKit objects', () {
    for (final count in [1.0, 4.0, 9.0, 9]) {
      final options = parseEssPickerOptions({
        'maxCount': count,
        'mediaTypes': ['photo'],
        'allowLivePhoto': true,
        'defaultCropRatio': '3x4',
      }, embeddedInHostRoute: true);
      expect(options?.maxCount, count.toInt());
    }
  });

  test('annotation tools are independent opt-ins on each H5 call', () {
    for (final draw in [true, false]) {
      for (final text in [true, false]) {
        final options = parseEssPickerOptions(
            {'allowDoodle': draw, 'allowText': text},
            embeddedInHostRoute: true)!;
        expect((options.allowDoodle, options.allowText), (draw, text));
      }
    }
    final defaults = parseEssPickerOptions({}, embeddedInHostRoute: true)!;
    expect((defaults.allowDoodle, defaults.allowText), (false, false));
    for (final key in ['allowDoodle', 'allowText']) {
      for (final invalid in [null, 1, 'true']) {
        expect(parseEssPickerOptions({key: invalid}, embeddedInHostRoute: true),
            isNull);
      }
    }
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
            'imageObjectId': transport.completedIds['live-$i.jpg'],
            'videoUrl': 'https://preview.example/live-$i.mp4',
            'videoObjectId': transport.completedIds['live-$i.mp4']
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

  test('the confirmed file uses the current login and its actual format',
      () async {
    final choice = Completer<PhotoPickerResult>();
    final result =
        uploader.chooseMediaAndUploadToEss(pick: () => choice.future);
    await Future<void>.delayed(Duration.zero);
    expect(requests, isEmpty);
    token = 'new-login';
    choice.complete(selection([media('edited', PhotoKind.live, edit: true)]));
    expect((await result)['items'], [
      {
        'kind': 'still',
        'imageUrl': 'https://preview.example/0.jpg',
        'imageObjectId': transport.completedIds['0.jpg']
      }
    ]);
    expect(requests.single, {
      'accessToken': token,
      'appType': '617',
      'mediaType': '0',
      'nameExtension': 'jpg',
      'uploadMethod': '0'
    });
    expect(transport.puts, [('0.jpg', '0', 'jpg')]);
  });

  test('Apple live photo uploads converted bytes and releases only the copies',
      () async {
    final received = <String, List<int>>{};
    final paths = <String>[];
    transport.onFile = (file, ticket) {
      paths.add(file.path);
      received[ticket.nameExtension] = file.readAsBytesSync();
    };
    final result = await uploader.chooseMediaAndUploadToEss(
        pick: () async =>
            selection([media('original', PhotoKind.live, applePair: true)]));
    expect(received, {
      'jpg': [7],
      'mp4': [7]
    });
    final item = (result['items'] as List).single;
    expect(item['kind'], 'live');
    expect(item['imageObjectId'], isNot(item['videoObjectId']));
    expect(paths.every((path) => !File(path).existsSync()), isTrue);
    expect(File('${root.path}/original.heic').readAsBytesSync(), [1]);
    expect(File('${root.path}/original.mov').readAsBytesSync(), [2]);
  });

  testWidgets('converted pair size is checked before signing either file',
      (tester) async {
    await tester.pumpWidget(const SizedBox());
    final context = tester.element(find.byType(SizedBox));
    await tester.runAsync(() async {
      final outputs = <File>[];
      messenger.setMockMethodCallHandler(mediaChannel, (call) async {
        final output = File(call.arguments['outputPath'] as String);
        outputs.add(output);
        await output.writeAsBytes([1, 2]);
        return 'converted';
      });
      final bridge =
          _OpenAlbum(root, [media('small', PhotoKind.live, applePair: true)],
              (confirm, _) async {
        await expectLater(confirm(), throwsA(isA<PhotoUploadSizeExceeded>()));
        return false;
      });
      await EssPreviewUploader.withTransport(
          transport: transport,
          pickerBridge: bridge,
          getAccessToken: () async => token).handleH5Call(context, {
        'allowLivePhoto': true,
        'maxUploadSizeMB': 3 / (1024 * 1024)
      });
      expect(outputs, hasLength(2));
      expect(outputs.every((file) => !file.existsSync()), isTrue);
      expect(requests, isEmpty);
    });
  });

  testWidgets(
      'cancelling native conversion waits for its writer and never signs',
      (tester) async {
    await tester.pumpWidget(const SizedBox());
    final context = tester.element(find.byType(SizedBox));
    await tester.runAsync(() async {
      final started = Completer<void>();
      final stopped = Completer<void>();
      final writerDone = Completer<void>();
      late File output;
      late String job;
      messenger.setMockMethodCallHandler(mediaChannel, (call) async {
        if (call.method == 'cancelEssMedia') {
          expect(call.arguments['jobId'], job);
          stopped.complete();
          return null;
        }
        job = call.arguments['jobId'] as String;
        output = File(call.arguments['outputPath'] as String);
        await output.writeAsBytes([1]);
        started.complete();
        await writerDone.future;
        throw PlatformException(code: 'cancelled');
      });
      final bridge =
          _OpenAlbum(root, [media('cancel', PhotoKind.live, applePair: true)],
              (confirm, progress) async {
        final pending = confirm();
        await started.future.timeout(const Duration(seconds: 3));
        progress.cancel();
        await stopped.future.timeout(const Duration(seconds: 3));
        expect(output.existsSync(), isTrue);
        writerDone.complete();
        await expectLater(pending, throwsA(isA<PhotoPreparationCancelled>()));
        expect(output.parent.existsSync(), isFalse);
        return false;
      });
      final result = await EssPreviewUploader.withTransport(
              transport: transport,
              pickerBridge: bridge,
              getAccessToken: () async => token)
          .handleH5Call(context, {'allowLivePhoto': true});
      expect(result['status'], 'cancelled');
      expect(requests, isEmpty);
    });
  });

  test(
      'a failed paired video conversion leaves its image unsigned and the source intact',
      () async {
    late File partial;
    messenger.setMockMethodCallHandler(mediaChannel, (call) async {
      if (call.arguments['role'] == 'image') return 'original';
      partial = File(call.arguments['outputPath'] as String);
      await partial.writeAsBytes([9]);
      throw PlatformException(code: 'incompatible_video');
    });
    final result = await uploader.chooseMediaAndUploadToEss(
        pick: () async => selection([media('bad', PhotoKind.live)]));
    expect(result, {
      'status': 'error',
      'code': 'preparationFailed',
      'index': 0,
      'role': 'video'
    });
    expect(requests, isEmpty);
    expect(partial.parent.existsSync(), isFalse);
    expect(File('${root.path}/bad.mp4').existsSync(), isTrue);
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
      {
        'kind': 'video',
        'videoUrl': 'https://preview.example/first.mp4',
        'videoObjectId': transport.completedIds['first.mp4']
      },
      {
        'kind': 'still',
        'imageUrl': 'https://preview.example/second.jpg',
        'imageObjectId': transport.completedIds['second.jpg']
      },
      {
        'kind': 'live',
        'imageUrl': 'https://preview.example/third.jpg',
        'imageObjectId': transport.completedIds['third.jpg'],
        'videoUrl': 'https://preview.example/third.mp4',
        'videoObjectId': transport.completedIds['third.mp4']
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
    final live = (result['items'] as List).single;
    final videoTickets =
        transport.putTickets.where((t) => t.mediaType == '3').toList();
    expect(videoTickets, hasLength(2));
    expect(live['videoObjectId'], 'ess-3');
    expect(live['videoObjectId'], videoTickets.last.objectId);
    expect(live['videoObjectId'], isNot(videoTickets.first.objectId));
    expect(live['imageObjectId'],
        transport.putTickets.singleWhere((t) => t.mediaType == '0').objectId);
    expect(live['imageUrl'], 'https://preview.example/a.jpg');
    expect(live['videoUrl'], 'https://preview.example/a.mp4');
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
        {
          'kind': 'still',
          'imageUrl': 'https://preview.example/single.jpg',
          'imageObjectId': transport.completedIds['single.jpg']
        }
      ],
    });
    expect(requests, hasLength(2));
    expect(requests.last, requests.first);
    expect(transport.puts, [('single.jpg', '0', 'jpg')]);
    expect(picked.isDisposed, isTrue);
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
    expect(requests.map((p) => p['nameExtension']), ['jpg', 'mp4']);
    expect(transport.puts, [
      ('pair.jpg', '0', 'jpg'),
      ('pair.mp4', '3', 'mp4'),
      ('pair.mp4', '3', 'mp4'),
    ]);
    expect(transport.putTickets.last, same(transport.putTickets[1]));
    expect(result, {
      'status': 'success',
      'items': [
        {
          'kind': 'live',
          'imageUrl': 'https://preview.example/pair.jpg',
          'imageObjectId': transport.completedIds['pair.jpg'],
          'videoUrl': 'https://preview.example/pair.mp4',
          'videoObjectId': transport.completedIds['pair.mp4']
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
      if (ticket.nameExtension == 'mp4' && ++videoPuts == 1) {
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
          'imageObjectId': transport.completedIds['both.jpg'],
          'videoUrl': 'https://preview.example/both.mp4',
          'videoObjectId': transport.completedIds['both.mp4']
        }
      ]
    });
    expect(requests.map((p) => p['nameExtension']),
        unorderedEquals(['jpg', 'jpg', 'mp4']));
    expect(transport.puts.map((p) => p.$1),
        unorderedEquals(['both.jpg', 'both.mp4', 'both.mp4']));
    final videoTickets =
        transport.putTickets.where((t) => t.nameExtension == 'mp4').toList();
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
                  nameExtension: 'mp4',
                  accessToken: token),
          createHttpClient: (_) => client);
      await expectLater(
          operation.timeout(const Duration(seconds: 8)),
          stalled
              ? throwsA(isA<HttpException>())
              : completion(
                  (url: 'https://preview.example/object', objectId: 'ess-1')));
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
