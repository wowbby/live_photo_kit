import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_photo_kit/src/media/media_asset.dart';
import 'package:live_photo_kit/src/media/media_bridge.dart';
import 'package:live_photo_kit/src/ui/photo_thumbnail.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:wechat_assets_picker/wechat_assets_picker.dart'
    show AssetEntityImageProvider, defaultAssetGridPreviewSize;

class _DelayedFile extends Fake implements File {
  _DelayedFile(this.path);
  @override
  final String path;
  final bytes = Completer<Uint8List>();
  @override
  Future<int> length() async => 1;
  @override
  Future<Uint8List> readAsBytes() => bytes.future;
}

Future<Uint8List> _png(Color color, {int width = 32, int height = 32}) async {
  final recorder = ui.PictureRecorder();
  Canvas(recorder).drawColor(color, BlendMode.src);
  final picture = recorder.endRecording();
  final image = await picture.toImage(width, height);
  final data = await image.toByteData(format: ui.ImageByteFormat.png);
  image.dispose();
  picture.dispose();
  return data!.buffer.asUint8List();
}

Widget _photo(String id, String? path,
        {double width = 200,
        double height = 200,
        BoxFit fit = BoxFit.contain,
        AssetEntity? entity}) =>
    MaterialApp(
      home: Center(
        child: SizedBox(
          width: width,
          height: height,
          child: RepaintBoundary(
            key: const Key('pixels'),
            child: PhotoThumbnail(
              selected: SelectedAsset(id: id, name: id, entity: entity),
              media: path == null
                  ? null
                  : MediaAsset.fromMap({'assetId': id, 'stillPath': path}),
              fit: fit,
              backgroundColor: Colors.black,
            ),
          ),
        ),
      ),
    );

Future<ui.Image?> _rendered(WidgetTester tester) async {
  final image = tester.widget<Image>(find.byType(Image).first);
  final stream = image.image.resolve(ImageConfiguration.empty);
  final decoded = Completer<void>();
  final listener = ImageStreamListener((_, __) => decoded.complete(),
      onError: (Object error, StackTrace? stack) =>
          decoded.completeError(error, stack));
  stream.addListener(listener);
  try {
    await decoded.future.timeout(const Duration(seconds: 5));
    await tester.pump();
    return tester.widget<RawImage>(find.byType(RawImage)).image;
  } finally {
    stream.removeListener(listener);
  }
}

Future<List<int>> _centerPixel(WidgetTester tester, {String? evidence}) async {
  final boundary = tester
      .renderObject<RenderRepaintBoundary>(find.byKey(const Key('pixels')));
  final image = await boundary.toImage();
  final bytes = await image.toByteData();
  if (evidence != null &&
      const bool.fromEnvironment('CAPTURE_PREVIEW_EVIDENCE')) {
    final file =
        Zone.root.run(() => File('artifacts/preview-loading/$evidence.png'));
    await file.parent.create(recursive: true);
    final encoded = await image.toByteData(format: ui.ImageByteFormat.png);
    await file.writeAsBytes(encoded!.buffer.asUint8List());
  }
  final offset = (image.height ~/ 2 * image.width + image.width ~/ 2) * 4;
  final result = bytes!.buffer.asUint8List().sublist(offset, offset + 4);
  image.dispose();
  return result;
}

void main() {
  tearDown(() {
    PaintingBinding.instance.imageCache.clear();
    PaintingBinding.instance.imageCache.clearLiveImages();
  });

  testWidgets(
      'system gallery preview paints its warmed cover on the first frame',
      (tester) async {
    await tester.runAsync(() async {
      const path = '/system-gallery-preview.png';
      final small = _DelayedFile(path);
      final full = _DelayedFile(path);
      small.bytes.complete(await _png(const Color(0xffff0000)));
      var current = small;
      await IOOverrides.runZoned(() async {
        await tester.pumpWidget(const MaterialApp(home: SizedBox()));
        await PhotoThumbnail.precachePreviewCover(
            tester.element(find.byType(SizedBox).last), path);
        current = full;
        await tester.pumpWidget(_photo('system-uri', path));
        expect(await _centerPixel(tester), [255, 0, 0, 255]);
        full.bytes.complete(await _png(const Color(0xff0000ff)));
        await tester.pumpWidget(const SizedBox());
      }, createFile: (_) => current);
    });
  });

  for (final recognized in [false, true]) {
    testWidgets(
        'first preview paints cached grid while ${recognized ? 'file' : 'thumbnail'} waits',
        (tester) async {
      const channel = MethodChannel('com.fluttercandies/photo_manager');
      await tester.runAsync(() async {
        final gridBytes = await _png(const Color(0xffff0000));
        final larger = Completer<Uint8List>();
        final file = _DelayedFile('/first-preview.png');
        final widths = <int>[];
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel,
            (call) async {
          if (call.method == 'getThumb') {
            final width =
                ((call.arguments as Map)['option'] as Map)['width'] as int;
            widths.add(width);
            return width == 200 ? gridBytes : larger.future;
          }
          return null;
        });
        addTearDown(() => tester.binding.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null));
        final entity = AssetEntity(
            id: 'first-preview',
            typeInt: 1,
            width: 32,
            height: 32,
            title: 'first-preview.jpg');
        await tester.pumpWidget(const MaterialApp(home: SizedBox()));
        await precacheImage(
            AssetEntityImageProvider(entity,
                isOriginal: false, thumbnailSize: defaultAssetGridPreviewSize),
            tester.element(find.byType(SizedBox).first));
        await IOOverrides.runZoned(() async {
          await tester.pumpWidget(
              _photo(entity.id, recognized ? file.path : null, entity: entity));
          await tester.pump();
          expect(await _centerPixel(tester), [255, 0, 0, 255],
              reason:
                  'The first preview frame should reuse the visible grid image');
          larger.complete(await _png(const Color(0xff0000ff)));
          file.bytes.complete(await _png(const Color(0xff0000ff)));
          expect(await _rendered(tester), isNotNull);
          expect(await _centerPixel(tester), [0, 0, 255, 255]);
          expect(widths.where((width) => width == 200), hasLength(1),
              reason: 'Reusing the grid must not request another thumbnail');
          await tester.pumpWidget(const SizedBox());
        },
            createFile: (path) =>
                path == file.path ? file : Zone.root.run(() => File(path)));
      });
    });
  }

  testWidgets('keeps decoded cover while same photo replacement is loading',
      (tester) async {
    await tester.runAsync(() async {
      final initial = _DelayedFile('/thumbnail-initial.png');
      final replacement = _DelayedFile('/thumbnail-replacement.png');
      await IOOverrides.runZoned(() async {
        initial.bytes.complete(await _png(const Color(0xffff0000)));
        await tester.pumpWidget(_photo('a', initial.path));
        expect(await _rendered(tester), isNotNull);
        await tester.pumpWidget(_photo('a', replacement.path));
        final pixel = await _centerPixel(tester,
            evidence: 'same-photo-awaiting-replacement');
        expect(pixel, [255, 0, 0, 255],
            reason: 'Recognition must keep the existing cover until decode');
        replacement.bytes.complete(await _png(const Color(0xff0000ff)));
        expect(await _rendered(tester), isNotNull);
        expect(await _centerPixel(tester), [0, 0, 255, 255]);
        await tester.pumpWidget(const SizedBox());
      },
          createFile: (path) => path == initial.path
              ? initial
              : path == replacement.path
                  ? replacement
                  : Zone.root.run(() => File(path)));
    });
  });

  testWidgets('recognition replaces album thumbnail without an empty frame',
      (tester) async {
    const channel = MethodChannel('com.fluttercandies/photo_manager');
    await tester.runAsync(() async {
      final albumBytes = await _png(const Color(0xffff0000));
      final calls = <String>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel,
          (call) async {
        calls.add(call.method);
        if (call.method == 'getThumb') return albumBytes;
        if (call.method == 'getTitleAsync') return 'album.png';
        return null;
      });
      addTearDown(() => tester.binding.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null));
      final replacement = _DelayedFile('/recognized-cover.png');
      final entity = AssetEntity(
          id: 'album', typeInt: 1, width: 32, height: 32, title: 'album.png');
      await IOOverrides.runZoned(() async {
        await tester.pumpWidget(_photo('album', null, entity: entity));
        expect(await _rendered(tester), isNotNull);
        expect(calls.where((call) => call == 'getThumb'), hasLength(1));
        await tester
            .pumpWidget(_photo('album', replacement.path, entity: entity));
        expect(await _centerPixel(tester), [255, 0, 0, 255]);
        replacement.bytes.complete(await _png(const Color(0xff0000ff)));
        expect(await _rendered(tester), isNotNull);
        expect(await _centerPixel(tester), [0, 0, 255, 255]);
        await tester.pumpWidget(const SizedBox());
      }, createFile: (_) => replacement);
    });
  });

  testWidgets('does not retain pixels from a different selected photo',
      (tester) async {
    await tester.runAsync(() async {
      final initial = _DelayedFile('/thumbnail-other-initial.png');
      final replacement = _DelayedFile('/thumbnail-other-replacement.png');
      await IOOverrides.runZoned(() async {
        initial.bytes.complete(await _png(const Color(0xffff0000)));
        await tester.pumpWidget(_photo('a', initial.path));
        expect(await _rendered(tester), isNotNull);
        await tester.pumpWidget(_photo('b', replacement.path));
        expect(await _centerPixel(tester), [0, 0, 0, 255]);
        replacement.bytes.complete(await _png(const Color(0xff0000ff)));
        expect(await _rendered(tester), isNotNull);
        expect(await _centerPixel(tester), [0, 0, 255, 255]);
        await tester.pumpWidget(const SizedBox());
      }, createFile: (path) => path == initial.path ? initial : replacement);
    });
  });

  for (final dimensions in [(2400, 800), (800, 2400)]) {
    testWidgets(
        'bounds decoded cover while preserving $dimensions aspect ratio',
        (tester) async {
      await tester.runAsync(() async {
        final file = _DelayedFile('/thumbnail-${dimensions.$1}.png');
        await IOOverrides.runZoned(() async {
          file.bytes.complete(await _png(Colors.green,
              width: dimensions.$1, height: dimensions.$2));
          await tester.pumpWidget(_photo('a', file.path));
          final image = await _rendered(tester);
          expect(image, isNotNull);
          // The 200px viewport retains 2x physical pixels for zoom, but must not
          // decode a multi-megapixel original for a small painted rectangle.
          final bound = (400 * tester.view.devicePixelRatio).ceil();
          expect(image!.width, lessThanOrEqualTo(bound));
          expect(image.height, lessThanOrEqualTo(bound));
          expect(image.width / image.height,
              closeTo(dimensions.$1 / dimensions.$2, .01));
          await tester.pumpWidget(const SizedBox());
        }, createFile: (_) => file);
      });
    });
  }
  testWidgets('small cover cells decode enough pixels for a wide cropped image',
      (tester) async {
    await tester.runAsync(() async {
      final file = _DelayedFile('/thumbnail-crop.png');
      await IOOverrides.runZoned(() async {
        file.bytes.complete(await _png(Colors.green, width: 2400, height: 800));
        await tester.pumpWidget(_photo('a', file.path,
            width: 100,
            height: 100,
            fit: BoxFit.cover,
            entity:
                AssetEntity(id: 'a', typeInt: 1, width: 2400, height: 800)));
        final image = await _rendered(tester);
        final physicalCell = (100 * tester.view.devicePixelRatio).ceil();
        expect(image!.height, physicalCell);
        expect(image.width, physicalCell * 3);
        await tester.pumpWidget(const SizedBox());
      }, createFile: (_) => file);
    });
  });

  testWidgets(
      'captured thumbnails use photo dimensions to avoid full-size decoding',
      (tester) async {
    await tester.runAsync(() async {
      final file = _DelayedFile('/capture-thumb.png');
      await IOOverrides.runZoned(() async {
        file.bytes.complete(await _png(Colors.green, width: 2400, height: 800));
        await tester.pumpWidget(MaterialApp(
            home: Center(
                child: SizedBox(
                    width: 76,
                    height: 76,
                    child: PhotoThumbnail(
                        selected: SelectedAsset(
                            id: 'capture',
                            name: 'capture',
                            capture: MediaAsset.fromMap({
                              'assetId': 'capture',
                              'stillPath': file.path,
                              'metadata': {'width': 2400, 'height': 800}
                            })))))));
        final image = await _rendered(tester);
        final physicalCell = (76 * tester.view.devicePixelRatio).ceil();
        expect(image!.height, physicalCell);
        expect(image.width, physicalCell * 3);
        await tester.pumpWidget(const SizedBox());
      }, createFile: (_) => file);
    });
  });

  testWidgets('unknown wide source decodes enough pixels for cropped thumbnail',
      (tester) async {
    await tester.runAsync(() async {
      final file = _DelayedFile('/unknown-wide.png');
      await IOOverrides.runZoned(() async {
        file.bytes.complete(await _png(Colors.green, width: 4000, height: 200));
        await tester.pumpWidget(
            _photo('a', file.path, width: 60, height: 60, fit: BoxFit.cover));
        final image = await _rendered(tester);
        expect(image!.height,
            greaterThanOrEqualTo((60 * tester.view.devicePixelRatio).ceil()));
        await tester.pumpWidget(const SizedBox());
      }, createFile: (_) => file);
    });
  });
  testWidgets('does not upscale a small source while bounding large files',
      (tester) async {
    await tester.runAsync(() async {
      final file = _DelayedFile('/thumbnail-small.png');
      await IOOverrides.runZoned(() async {
        file.bytes.complete(await _png(Colors.green, width: 12, height: 8));
        await tester.pumpWidget(_photo('a', file.path));
        final image = await _rendered(tester);
        expect(image!.width, 12);
        expect(image.height, 8);
        await tester.pumpWidget(const SizedBox());
      }, createFile: (_) => file);
    });
  });
}
