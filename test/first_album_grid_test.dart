import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:live_photo_kit/src/ui/media_style.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_photo_kit/src/ui/first_album_grid.dart';
import 'package:live_photo_kit/src/ui/ios_album_thumbnail.dart';
import 'package:live_photo_kit/src/ui/album_grid_size.dart';
import 'package:wechat_assets_picker/wechat_assets_picker.dart';

class _Visit {
  final keys = [Object(), Object()];
  int presentations = 0, selections = 0, batches = 0;
  Widget grid({String album = 'all', bool presented = false}) => MaterialApp(
        home: FirstAlbumGrid(
          album: album,
          alreadyPresented: presented,
          onPresented: () => presentations++,
          thumbnailKeys: (viewport) {
            batches++;
            return keys;
          },
          child: Row(children: [
            const ColoredBox(
                key: Key('real-content'),
                color: Colors.red,
                child: SizedBox.square(dimension: 36)),
            for (final key in keys)
              FirstAlbumBadge(
                  thumbnailKey: key,
                  child: Semantics(
                      label: 'Check ${keys.indexOf(key)}',
                      child: GestureDetector(
                          key: ValueKey(key),
                          behavior: HitTestBehavior.opaque,
                          onTap: () => selections++,
                          child: const SizedBox.square(dimension: 36)))),
          ]),
        ),
      );

  void cacheFrame(Object key) {
    final recorder = ui.PictureRecorder();
    ui.Canvas(recorder).drawColor(Colors.red, BlendMode.src);
    final picture = recorder.endRecording();
    final image = picture.toImageSync(1, 1);
    picture.dispose();
    PaintingBinding.instance.imageCache.putIfAbsent(
        key,
        () => OneFrameImageStreamCompleter(
            Future.value(ImageInfo(image: image))));
    addTearDown(() => PaintingBinding.instance.imageCache.evict(key));
  }
}

class _Asset extends AssetEntity {
  _Asset(String id, int type, {this.local = true})
      : super(id: id, typeInt: type, width: 10, height: 10);
  final titleRead = Completer<String>();
  final titleRequests = <String>[];
  final thumbRequests = <ThumbnailOption>[];
  final availabilityChecks = <bool>[];
  final bool local;
  final progress = <PMProgressHandler?>[];
  @override
  Future<bool> isLocallyAvailable(
      {bool isOrigin = false,
      bool withSubtype = false,
      PMDarwinAVFileType? darwinFileType}) async {
    availabilityChecks.add(isOrigin);
    return local;
  }

  @override
  Future<String> get titleAsync {
    titleRequests.add(id);
    return titleRead.future;
  }

  @override
  Future<Uint8List?> thumbnailDataWithOption(ThumbnailOption option,
      {PMProgressHandler? progressHandler, PMCancelToken? cancelToken}) async {
    thumbRequests.add(option);
    progress.add(progressHandler);
    return base64Decode('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwC'
        'AAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=');
  }
}

class _Grid
    extends DefaultAssetPickerBuilderDelegate<DefaultAssetPickerProvider>
    with EmbeddedAlbumGridPresentation {
  _Grid()
      : super(
            provider: DefaultAssetPickerProvider.forTest(),
            initialPermission: PermissionState.authorized);
  @override
  bool get embeddedAlbum => true;
}

class _LoadingAsset extends _Asset {
  _LoadingAsset() : super('still-loading', AssetType.image.index);
  final available = Completer<bool>();
  final data = Completer<Uint8List>();
  @override
  Future<bool> isLocallyAvailable(
          {bool isOrigin = false,
          bool withSubtype = false,
          PMDarwinAVFileType? darwinFileType}) =>
      available.future;
  @override
  Future<Uint8List?> thumbnailDataWithOption(ThumbnailOption option,
          {PMProgressHandler? progressHandler, PMCancelToken? cancelToken}) =>
      data.future;
}

Future<Color> _cellPixel(WidgetTester tester) async {
  final boundary = tester.renderObject<RenderRepaintBoundary>(
      find.byKey(const Key('cell-pixels')));
  final snapshot = boundary.toImageSync();
  try {
    final rgba =
        (await snapshot.toByteData(format: ui.ImageByteFormat.rawRgba))!;
    final i =
        (snapshot.width * (snapshot.height ~/ 2) + snapshot.width ~/ 2) * 4;
    return Color.fromARGB(rgba.getUint8(i + 3), rgba.getUint8(i),
        rgba.getUint8(i + 1), rgba.getUint8(i + 2));
  } finally {
    snapshot.dispose();
  }
}

void main() {
  testWidgets(
      'an enumerated iOS cell paints its surface until the thumbnail covers it',
      (tester) async {
    await tester.runAsync(() async {
      final grid = _Grid();
      final asset = _LoadingAsset();
      await tester.pumpWidget(MaterialApp(
          home: Center(
              child: SizedBox.square(
                  dimension: 48,
                  child: RepaintBoundary(
                      key: const Key('cell-pixels'),
                      child: Builder(
                          builder: (context) => grid.imageAndVideoItemBuilder(
                              context, 0, asset)))))));
      expect(await _cellPixel(tester), MediaStyle.surface);
      asset.available.complete(true);
      await Future<void>.delayed(Duration.zero);
      await tester.pumpAndSettle();
      expect(await _cellPixel(tester), MediaStyle.surface);
      final image = tester.widget<Image>(find.byType(Image));
      final stream = image.image.resolve(ImageConfiguration.empty);
      final rendered = Completer<void>();
      final listener = ImageStreamListener((image, _) {
        image.dispose();
        if (!rendered.isCompleted) rendered.complete();
      });
      stream.addListener(listener);
      try {
        asset.data.complete(base64Decode(
            'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4z8AAAAMBAQDJ/pLvAAAAAElFTkSuQmCC'));
        asset.titleRead.complete('original.jpg');
        await rendered.future.timeout(const Duration(seconds: 5));
        await tester.pump();
        expect(await _cellPixel(tester), const Color(0xffff0000));
      } finally {
        stream.removeListener(listener);
        await tester.pumpWidget(const SizedBox());
        grid.dispose();
      }
    });
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets(
      'real content paints immediately and each ready badge is independent',
      (tester) async {
    final visit = _Visit();
    await tester.pumpWidget(visit.grid());
    expect(
        find.ancestor(
            of: find.byKey(const Key('real-content')),
            matching: find.byType(Opacity)),
        findsNothing);
    expect(find.bySemanticsLabel('Check 0'), findsNothing);
    expect(find.bySemanticsLabel('Check 1'), findsNothing);
    await tester
        .tapAt(tester.getCenter(find.byKey(ValueKey(visit.keys.first))));
    expect(visit.selections, 0);
    visit.cacheFrame(visit.keys.first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));
    expect(find.bySemanticsLabel('Check 0'), findsOneWidget);
    expect(find.bySemanticsLabel('Check 1'), findsNothing);
    await tester.tap(find.byKey(ValueKey(visit.keys.first)));
    expect(visit.selections, 1);
    await tester.pump(const Duration(milliseconds: 184));
    expect(find.bySemanticsLabel('Check 1'), findsOneWidget);
    expect(visit.presentations, 1);
    expect(visit.batches, 1);
  });

  testWidgets(
      'hot cache, switched albums and accessibility show controls immediately',
      (tester) async {
    final hot = _Visit();
    hot.keys.forEach(hot.cacheFrame);
    await tester.pump();
    await tester.pumpWidget(hot.grid());
    expect(find.bySemanticsLabel('Check 1'), findsOneWidget);
    expect(hot.presentations, 1);
    await tester.pumpWidget(const SizedBox());
    final switching = _Visit();
    await tester.pumpWidget(switching.grid());
    await tester.pumpWidget(switching.grid(album: 'another'));
    expect(find.bySemanticsLabel('Check 1'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    final accessible = _Visit();
    await tester.pumpWidget(accessible.grid(presented: true));
    expect(find.bySemanticsLabel('Check 0'), findsOneWidget);
    expect(accessible.batches, 0);
  });

  const channel = MethodChannel('live_photo_kit/media');
  final png = base64Decode('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwC'
      'AAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=');

  test('four-column grid requests physical pixels in bounded reusable sizes',
      () {
    expect(albumGridThumbnailSize(96.5, 3), const ThumbnailSize.square(320));
    expect(albumGridThumbnailSize(99.75, 3), const ThumbnailSize.square(320));
    expect(albumGridThumbnailSize(96, 2), const ThumbnailSize.square(192));
    expect(albumGridThumbnailSize(480, 3), const ThumbnailSize.square(768));
  });

  for (final type in [AssetType.image, AssetType.video]) {
    testWidgets(
        'iOS ${type.name} shows and caches one local sharp cover without original or filename reads',
        (tester) async {
      final messenger = tester.binding.defaultBinaryMessenger;
      final calls = <MethodCall>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return png;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      await tester.runAsync(() async {
        final asset = _Asset('local-${type.name}', type.index);
        const size = ThumbnailSize.square(320);
        final thumbnail = IosAlbumThumbnail(asset, size);
        await _readFrame(thumbnail);
        await _readFrame(IosAlbumThumbnail(asset, size));
        expect(calls.single.method, 'readLocalAlbumGridThumbnail');
        expect(calls.single.arguments,
            {'assetId': asset.id, 'pixelSize': 320, 'requestId': isA<int>()});
        expect(asset.thumbRequests, isEmpty);
        expect(asset.availabilityChecks, isEmpty);
        expect(asset.titleRequests, isEmpty);
        expect(IosAlbumThumbnail.cachedCover(asset), thumbnail);
        expect(
            IosAlbumThumbnail.cachedCover(_Asset(asset.id, type.index)), isNull,
            reason:
                'A freshly enumerated edit cannot reuse the previous Photos rendition');
        expect(
            thumbnail,
            isNot(AssetEntityImageProvider(asset,
                isOriginal: false, thumbnailSize: size)));
        await thumbnail.evict();
      });
    });
  }

  testWidgets(
      'a failed decode is evicted so the same asset can return a correct thumbnail',
      (tester) async {
    final messenger = tester.binding.defaultBinaryMessenger;
    int reads = 0;
    messenger.setMockMethodCallHandler(channel,
        (_) async => ++reads == 1 ? Uint8List.fromList([1, 2, 3]) : png);
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    await tester.runAsync(() async {
      final asset = _Asset('recovered', AssetType.video.index);
      final thumbnail =
          IosAlbumThumbnail(asset, const ThumbnailSize.square(320));
      await expectLater(_readFrame(thumbnail), throwsA(anything));
      expect(IosAlbumThumbnail.cachedCover(asset), isNull);
      await _readFrame(thumbnail);
      expect(reads, 2);
      expect(IosAlbumThumbnail.cachedCover(asset), thumbnail);
      await thumbnail.evict();
    });
  });

  testWidgets(
      'last mounted cell cancels a pending native read and reentry can retry',
      (tester) async {
    final messenger = tester.binding.defaultBinaryMessenger;
    final requests = <int, Completer<Uint8List?>>{};
    final cancelled = <int>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      final id = call.arguments['requestId'] as int;
      if (call.method == 'readLocalAlbumGridThumbnail') {
        final result = Completer<Uint8List?>();
        requests[id] = result;
        return result.future;
      }
      cancelled.add(id);
      requests[id]!.complete(null);
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final asset = _Asset('scrolled', AssetType.image.index);
    final thumbnail = IosAlbumThumbnail(asset, const ThumbnailSize.square(320));
    Widget cells(int count) => Directionality(
        textDirection: TextDirection.ltr,
        child: Row(children: [
          for (int i = 0; i < count; i++)
            IosAlbumThumbnailOwner(
                key: ValueKey(i),
                thumbnail: thumbnail,
                child: Image(image: thumbnail)),
        ]));
    await tester.pumpWidget(cells(2));
    await tester.pump();
    expect(requests, hasLength(1));
    await tester.pumpWidget(cells(1));
    expect(cancelled, isEmpty);
    await tester.pumpWidget(cells(0));
    await tester.pump();
    expect(cancelled, [requests.keys.single]);
    expect(asset.availabilityChecks, isEmpty);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(cells(1));
    await tester.pump();
    expect(requests, hasLength(2));
    expect(requests.keys.last, isNot(cancelled.first));
    await tester.pumpWidget(cells(0));
    await tester.pump();
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'cloud miss reads one final aspect-fill thumbnail with progress and no original',
      (tester) async {
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (_) async => null);
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    await tester.runAsync(() async {
      final asset = _Asset('cloud', AssetType.image.index, local: false);
      final thumbnail =
          IosAlbumThumbnail(asset, const ThumbnailSize.square(320));
      final chunks = <ImageChunkEvent>[];
      await _readFrame(thumbnail, onChunk: chunks.add);
      expect(chunks, isNotEmpty);
      expect(asset.availabilityChecks, [false]);
      expect(asset.progress.single, isNotNull);
      final option = asset.thumbRequests.single;
      expect(option.size, const ThumbnailSize.square(320));
      expect(option.toMap()['resizeContentMode'], ResizeContentMode.fill.index);
      expect(
          option.toMap()['deliveryMode'], DeliveryMode.highQualityFormat.index);
      expect(option.toMap()['resizeMode'], ResizeMode.exact.index);
      await thumbnail.evict();
    });
  }, skip: !Platform.isMacOS && !Platform.isIOS);
}

Future<void> _readFrame(ImageProvider provider,
    {ImageChunkListener? onChunk}) async {
  final frame = Completer<void>();
  final stream = provider.resolve(ImageConfiguration.empty);
  final listener = ImageStreamListener((info, _) {
    info.dispose();
    if (!frame.isCompleted) frame.complete();
  },
      onChunk: onChunk,
      onError: (Object e, StackTrace? s) => frame.completeError(e, s));
  stream.addListener(listener);
  try {
    await frame.future.timeout(const Duration(seconds: 5));
  } finally {
    stream.removeListener(listener);
  }
}
