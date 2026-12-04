import 'dart:io';
import 'dart:convert';
import 'dart:ui' as ui;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_photo_kit/live_photo_kit.dart';
import 'package:live_photo_kit/src/api/photo_picker.dart'
    show createPhotoPickerResult;
import 'package:live_photo_kit/src/media/media_asset.dart';
import 'package:live_photo_kit/src/media/media_bridge.dart';
import 'package:live_photo_kit/src/media/photo_submission.dart';
import 'package:live_photo_kit/src/media/edit_draft_store.dart';
import 'package:live_photo_kit/src/media/photo_edit.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:live_photo_kit/src/ui/photo_thumbnail.dart';

class PreviewBridge extends MediaBridge {
  int leases = 0;
  int inspections = 0;
  @override
  Future<MediaAsset> inspect(String id, {bool refresh = false}) async {
    inspections++;
    throw StateError('Public preview must not re-read the album');
  }

  @override
  Future<T> withRetainedResources<T>(
      MediaAsset asset, Future<T> Function() action) async {
    leases++;
    try {
      return await action();
    } finally {
      leases--;
    }
  }

  @override
  Widget buildInlinePreview(MediaAsset asset,
          {VoidCallback? onReady,
          required ValueChanged<bool> onCompleted,
          required ValueChanged<Object> onError}) =>
      const SizedBox(key: Key('public-inline-player'));
}

void main() {
  Future<List<int>> png() async {
    final recorder = ui.PictureRecorder();
    Canvas(recorder).drawColor(Colors.blue, BlendMode.src);
    final picture = recorder.endRecording();
    final image = await picture.toImage(1, 1);
    final data = await image.toByteData(format: ui.ImageByteFormat.png);
    image.dispose();
    picture.dispose();
    return data!.buffer.asUint8List();
  }

  testWidgets(
      'openFiles rejects malformed integrity expectations before navigation',
      (tester) async {
    late BuildContext context;
    await tester.pumpWidget(MaterialApp(home: Builder(builder: (value) {
      context = value;
      return const SizedBox();
    })));
    for (final hash in ['', 'g' * 64, 'a' * 63]) {
      await expectLater(
          PhotoPreview.openFiles(context,
              image: File('/cover.png'),
              video: File('/video.bin'),
              imageSha256: hash),
          throwsA(isA<PhotoKitException>().having((error) => error.code, 'code',
              PhotoKitErrorCode.invalidArgument)));
    }
    await expectLater(
        PhotoPreview.openFiles(context,
            image: File('/cover.png'),
            video: File('/video.bin'),
            videoBytes: 0),
        throwsA(isA<PhotoKitException>().having(
            (error) => error.code, 'code', PhotoKitErrorCode.invalidArgument)));
    expect(find.byKey(const Key('photo-preview-pages')), findsNothing);
  });

  testWidgets(
      'public preview uses exact result snapshot and releases on return',
      (tester) async {
    final bridge = PreviewBridge();
    final albumCalls = <String>[];
    const albumChannel = MethodChannel('com.fluttercandies/photo_manager');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(albumChannel,
        (call) async {
      albumCalls.add(call.method);
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(albumChannel, null));
    final result = createPhotoPickerResult([
      PreparedPhoto(
          selected: SelectedAsset(
              id: 'a',
              name: 'a',
              entity: AssetEntity(id: 'a', typeInt: 1, width: 1, height: 1)),
          media: MediaAsset.fromMap({
            'assetId': 'a',
            'format': 'livePhoto',
            'status': 'verified',
            'stillPath': '/cover.jpg',
            'videoPath': '/video.mov',
            'canPreview': true,
            'exportReady': true,
            'resources': [
              {
                'path': '/cover.jpg',
                'name': 'a.jpg',
                'role': 'originalPhoto',
                'mimeType': 'image/jpeg',
                'bytes': 1,
                'isOriginal': true
              },
              {
                'path': '/video.mov',
                'name': 'a.mov',
                'role': 'pairedVideo',
                'mimeType': 'video/quicktime',
                'bytes': 1,
                'isOriginal': true
              },
            ]
          }))
    ], bridge);
    late BuildContext context;
    await tester.pumpWidget(MaterialApp(home: Builder(builder: (value) {
      context = value;
      return const SizedBox();
    })));
    final preview = PhotoPreview.open(context, items: result.items);
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('public-inline-player')), findsOneWidget);
    expect(bridge.inspections, 0);
    expect(albumCalls, isEmpty,
        reason: 'Even the first frame must not request an album thumbnail');
    expect(bridge.leases, 1);
    await result.dispose();
    await tester.pageBack();
    await tester.pumpAndSettle();
    await preview;
    expect(bridge.leases, 0);
    await expectLater(PhotoPreview.open(context, items: result.items),
        throwsA(isA<PhotoKitException>()));
    await expectLater(PhotoPreview.open(context, items: []),
        throwsA(isA<PhotoKitException>()));
  });

  testWidgets(
      'public preview can show a persisted still without album permissions',
      (tester) async {
    await tester.runAsync(() async {
      final root = await Directory.systemTemp.createTemp('public-preview-');
      try {
        final bytes = await png();
        final source = await File('${root.path}/still.png').writeAsBytes(bytes);
        final result = createPhotoPickerResult([
          PreparedPhoto(
              selected: const SelectedAsset(id: 'a', name: 'a'),
              media: MediaAsset.fromMap({
                'assetId': 'a',
                'format': 'still',
                'status': 'still',
                'stillPath': source.path,
                'exportReady': true,
                'resources': [
                  {
                    'path': source.path,
                    'name': 'a.png',
                    'role': 'originalPhoto',
                    'mimeType': 'image/png',
                    'bytes': bytes.length,
                    'isOriginal': true
                  }
                ]
              }))
        ], PreviewBridge());
        final package =
            await result.persistTo(Directory('${root.path}/packages'));
        late BuildContext context;
        await tester.pumpWidget(MaterialApp(home: Builder(builder: (value) {
          context = value;
          return const SizedBox();
        })));
        final preview = PhotoPreview.open(context, items: package.items);
        await Future<void>.delayed(Duration.zero);
        await tester.pumpAndSettle();
        await Future<void>.delayed(const Duration(milliseconds: 20));
        await tester.pump();
        expect(find.text('1 / 1'), findsOneWidget);
        expect(find.byKey(const Key('preview-motion-replay')), findsNothing);
        final rendered = tester.widgetList<RawImage>(find.byType(RawImage));
        expect(
            rendered.any((widget) =>
                widget.image?.width == 1 && widget.image?.height == 1),
            true);
        await tester.pageBack();
        await tester.pumpAndSettle();
        await preview;
      } finally {
        await root.delete(recursive: true);
      }
    });
  });

  testWidgets('adjacent persisted cover is rendered before page activation',
      (tester) async {
    await tester.runAsync(() async {
      final root = await Directory.systemTemp.createTemp('adjacent-cover-');
      try {
        final bytes = await png();
        final source = await File('${root.path}/image.png').writeAsBytes(bytes);
        final result = createPhotoPickerResult([
          for (final id in ['a', 'b'])
            PreparedPhoto(
                selected: SelectedAsset(id: id, name: id),
                media: MediaAsset.fromMap({
                  'assetId': id,
                  'format': 'still',
                  'status': 'still',
                  'stillPath': source.path,
                  'exportReady': true,
                  'resources': [
                    {
                      'path': source.path,
                      'name': '$id.png',
                      'role': 'originalPhoto',
                      'mimeType': 'image/png',
                      'bytes': bytes.length,
                      'isOriginal': true
                    }
                  ]
                }))
        ], PreviewBridge());
        final package =
            await result.persistTo(Directory('${root.path}/packages'));
        await result.dispose();
        late BuildContext context;
        await tester.pumpWidget(MaterialApp(home: Builder(builder: (value) {
          context = value;
          return const SizedBox();
        })));
        final preview = PhotoPreview.open(context, items: package.items);
        await Future<void>.delayed(Duration.zero);
        await tester.pumpAndSettle();
        final gesture = await tester.startGesture(
            tester.getCenter(find.byKey(const Key('photo-preview-pages'))));
        await gesture.moveBy(const Offset(-30, 0));
        await tester.pump();
        await gesture.moveBy(const Offset(-140, 0));
        await tester.pump();
        expect(find.text('1 / 2'), findsOneWidget);
        final adjacent = find.byWidgetPredicate((widget) =>
            widget is PhotoThumbnail &&
            widget.selected.id == 'b' &&
            widget.fit == BoxFit.contain);
        expect(adjacent, findsOneWidget);
        final widget = tester.widget<PhotoThumbnail>(adjacent);
        expect(widget.media, isNull,
            reason: 'Page b has not requested its detail snapshot yet');
        expect(widget.selected.previewPath, package.items[1].previewFile.path);
        bool hasDecodedCover() => tester
            .widgetList<RawImage>(
                find.descendant(of: adjacent, matching: find.byType(RawImage)))
            .any((image) => image.image != null);
        final waiting = Stopwatch()..start();
        while (!hasDecodedCover() &&
            waiting.elapsed < const Duration(seconds: 3)) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
          await tester.pump();
        }
        expect(hasDecodedCover(), isTrue);
        expect(find.text('1 / 2'), findsOneWidget);
        await gesture.up();
        await tester.pumpAndSettle();
        await tester.pageBack();
        await tester.pumpAndSettle();
        await preview;
      } finally {
        await root.delete(recursive: true);
      }
    });
  });

  testWidgets('dispose during public preview preserves managed edit until back',
      (tester) async {
    await tester.runAsync(() async {
      final root = await Directory.systemTemp.createTemp('preview-draft-');
      try {
        final session =
            await EditDraftStore(Directory('${root.path}/.photo_kit_drafts'))
                .createSession();
        final job = await session.directory.createTemp('photo_edit_');
        final bytes = await png();
        final file = await File('${job.path}/edit.png').writeAsBytes(bytes);
        final result = createPhotoPickerResult(
            [
              PreparedPhoto(
                  selected: SelectedAsset(
                      id: 'a',
                      name: 'a',
                      edit: PhotoEditResult(
                          sourceAssetId: 'a',
                          path: file.path,
                          width: 1,
                          height: 1,
                          bytes: bytes.length,
                          sourceSha256: '',
                          recipe: PhotoEditRecipe())),
                  media: MediaAsset.fromMap({
                    'assetId': 'a',
                    'format': 'still',
                    'status': 'unavailable'
                  }))
            ],
            PreviewBridge(),
            drafts: {session});
        await session.release();
        late BuildContext context;
        await tester.pumpWidget(MaterialApp(home: Builder(builder: (value) {
          context = value;
          return const SizedBox();
        })));
        final preview = PhotoPreview.open(context, items: result.items);
        await Future<void>.delayed(Duration.zero);
        await tester.pumpAndSettle();
        await result.dispose();
        expect(await file.exists(), true);
        await tester.pageBack();
        await tester.pumpAndSettle();
        await preview;
        expect(await file.exists(), false);
      } finally {
        await root.delete(recursive: true);
      }
    });
  });

  testWidgets(
      'persisted live packages import lazily while keeping the cover visible',
      (tester) async {
    await tester.runAsync(() async {
      final root =
          await Directory.systemTemp.createTemp('preview-live-package-');
      try {
        final bytes = await png();
        final image = await File('${root.path}/cover.png').writeAsBytes(bytes);
        final video =
            await File('${root.path}/video.mov').writeAsBytes([1, 2, 3]);
        final result = createPhotoPickerResult([
          PreparedPhoto(
              selected: const SelectedAsset(id: 'a', name: 'a'),
              media: MediaAsset.fromMap({
                'assetId': 'a',
                'format': 'livePhoto',
                'status': 'verified',
                'stillPath': image.path,
                'videoPath': video.path,
                'canPreview': true,
                'exportReady': true,
                'resources': [
                  {
                    'path': image.path,
                    'name': 'a.png',
                    'role': 'originalPhoto',
                    'mimeType': 'image/png',
                    'bytes': bytes.length,
                    'isOriginal': true
                  },
                  {
                    'path': video.path,
                    'name': 'a.mov',
                    'role': 'pairedVideo',
                    'mimeType': 'video/quicktime',
                    'bytes': 3,
                    'isOriginal': true
                  },
                ]
              }))
        ], PreviewBridge());
        final package =
            await result.persistTo(Directory('${root.path}/packages'));
        late BuildContext context;
        await tester.pumpWidget(MaterialApp(home: Builder(builder: (value) {
          context = value;
          return const SizedBox();
        })));
        const channel = MethodChannel('live_photo_kit/media');
        final calls = <MethodCall>[];
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel,
            (call) async {
          calls.add(call);
          if (call.method == 'importLocalPair') {
            throw PlatformException(
                code: 'resource_unavailable',
                message: 'synthetic invalid video');
          }
          throw StateError('No album access expected: ${call.method}');
        });
        addTearDown(() => tester.binding.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null));
        final preview = PhotoPreview.open(context, items: package.items);
        await Future<void>.delayed(Duration.zero);
        await tester.pumpAndSettle();
        await Future<void>.delayed(const Duration(milliseconds: 20));
        await tester.pumpAndSettle();
        expect(find.text('1 / 1'), findsOneWidget);
        expect(calls.map((c) => c.method), ['importLocalPair']);
        final importedArgs = calls.single.arguments as Map;
        expect(importedArgs['expectedStillSha256'],
            package.items.single.previewFile.sha256);
        expect(
            importedArgs['expectedVideoSha256'],
            package.items.single.deliveryFiles
                .singleWhere((f) => f.role == PhotoFileRole.video)
                .sha256);
        expect(importedArgs['expectedStillBytes'], bytes.length);
        expect(importedArgs['expectedVideoBytes'], 3);
        expect(
            tester
                .widgetList<RawImage>(find.byType(RawImage))
                .any((w) => w.image != null),
            true);
        await tester.pageBack();
        await tester.pumpAndSettle();
        await preview;
        // Old container-only packages stay readable, but cannot masquerade as
        // an independently playable pair or silently trigger gallery access.
        final manifest = File('${package.directory}/manifest.json');
        final legacy = jsonDecode(await manifest.readAsString()) as Map;
        legacy['schemaVersion'] = 1;
        final entry = (legacy['items'] as List).single as Map;
        final container = Map<String, dynamic>.from(
            (entry['deliveryFiles'] as List).first as Map);
        container['role'] = 'container';
        entry['sourceFormat'] = 'androidMotionPhoto';
        entry['deliveryFiles'] = [container];
        await manifest.writeAsString(jsonEncode(legacy));
        final old = await PhotoPackage.open(Directory(package.directory));
        await expectLater(
            PhotoPreview.open(context, items: old.items),
            throwsA(isA<PhotoKitException>().having(
                (error) => error.code, 'code', PhotoKitErrorCode.unsupported)));
        expect(calls.map((c) => c.method), ['importLocalPair']);
      } finally {
        await root.delete(recursive: true);
      }
    });
  });
}
