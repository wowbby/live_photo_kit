import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:live_photo_kit/src/ui/media_style.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_photo_kit/src/ui/first_album_grid.dart';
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
  _Asset(String id, int type)
      : super(id: id, typeInt: type, width: 10, height: 10);
  final titleRead = Completer<String>();
  final titleRequests = <String>[];
  final thumbRequests = <ThumbnailOption>[];
  @override
  Future<String> get titleAsync {
    titleRequests.add(id);
    return titleRead.future;
  }

  @override
  Future<Uint8List?> thumbnailDataWithOption(ThumbnailOption option,
      {PMProgressHandler? progressHandler, PMCancelToken? cancelToken}) async {
    thumbRequests.add(option);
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

  for (final type in [AssetType.image, AssetType.video]) {
    testWidgets(
        'iOS ${type.name} thumbnail begins before the original title is available and reuses the SDK cache',
        (tester) async {
      await tester.runAsync(() async {
        final asset = _Asset('blocked-title-${type.name}', type.index);
        const size = ThumbnailSize.square(200);
        final fast = IosAlbumThumbnail(asset, size);
        final standard = AssetEntityImageProvider(asset,
            isOriginal: false, thumbnailSize: size);
        expect(fast, standard);
        expect(standard, fast);
        expect(fast.hashCode, standard.hashCode);
        // Resolve through the real Flutter decoder and image cache.
        final imageMetadata =
            type == AssetType.image ? fast.imageFileType : null;
        final frame = Completer<void>();
        final stream = fast.resolve(ImageConfiguration.empty);
        final listener = ImageStreamListener((image, _) {
          image.dispose();
          if (!frame.isCompleted) frame.complete();
        },
            onError: (Object err, StackTrace? trace) =>
                frame.completeError(err, trace));
        stream.addListener(listener);
        try {
          await frame.future.timeout(const Duration(seconds: 5));
          expect(asset.titleRead.isCompleted, false);
          expect(asset.thumbRequests.single.size, size);
          expect(asset.thumbRequests.single.format, ThumbnailFormat.jpeg);
          expect(asset.titleRequests.length, type == AssetType.image ? 1 : 0);
          final previewCache =
              PaintingBinding.instance.imageCache.statusForKey(standard);
          expect(previewCache.keepAlive, true);
          asset.titleRead.complete('original.GIF');
          if (imageMetadata != null) {
            expect(await imageMetadata.timeout(const Duration(seconds: 5)),
                ImageFileType.gif);
          }
        } finally {
          stream.removeListener(listener);
          await fast.evict();
        }
      });
    });
  }
}
