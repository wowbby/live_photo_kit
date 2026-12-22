import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_photo_kit/live_photo_kit.dart';
import 'package:live_photo_kit/src/api/photo_picker.dart'
    show capturePhotoResult, openPhotoPicker;
import 'package:live_photo_kit/src/media/media_asset.dart';
import 'package:live_photo_kit/src/media/media_bridge.dart';

class _Album extends MediaBridge {
  _Album(this.root, this.ids);
  final Directory root;
  final List<String> ids;
  bool captureInAlbum = false;
  @override
  Future<Directory> exportDirectory() async => root;

  @override
  Future<List<SelectedAsset>?> pick(
      BuildContext context, List<SelectedAsset> selected,
      {int maxAssets = 9,
      String completionLabel = '完成',
      bool enableCamera = false,
      bool saveCapturedToAlbum = false,
      Future<void> Function(List<SelectedAsset>)? onConfirm}) async {
    if (captureInAlbum) {
      final capture = (await capturePhoto())!;
      await onConfirm!([capture]);
      return [capture];
    }
    final assets = [for (final id in ids) SelectedAsset(id: id, name: id)];
    await onConfirm!(assets);
    return assets;
  }

  @override
  Future<T> withRetainedResources<T>(
          MediaAsset asset, Future<T> Function() action) =>
      action();

  @override
  Future<MediaAsset> inspectForSubmission(String id) async {
    if (captureInAlbum) return inspect(id);
    final video = id == 'video';
    final cover = '${root.path}/cover.jpg';
    final movie = '${root.path}/clip.mp4';
    return MediaAsset.fromMap({
      'assetId': id,
      'format': video ? 'video' : 'still',
      'status': video ? 'verified' : 'still',
      'exportReady': true,
      'stillPath': cover,
      if (video) 'videoPath': movie,
      'resources': [
        {
          'path': cover,
          'mimeType': 'image/jpeg',
          'bytes': 1,
          'isOriginal': !video
        },
        if (video)
          {
            'path': movie,
            'mimeType': 'video/mp4',
            'bytes': 3,
            'isOriginal': true
          },
      ],
      if (video) 'metadata': {'videoDurationMs': 4000},
    });
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('live_photo_kit/media');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late Directory root;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('standalone-video-');
    await File('${root.path}/cover.jpg').writeAsBytes([0]);
    await File('${root.path}/clip.mp4').writeAsBytes([1, 2, 3]);
  });
  tearDown(() async {
    messenger.setMockMethodCallHandler(channel, null);
    await root.delete(recursive: true);
  });

  testWidgets(
      'compression keeps smaller originals and cleans larger temporary copies',
      (tester) async {
    await tester.pumpWidget(const MaterialApp(home: SizedBox()));
    final context = tester.element(find.byType(SizedBox).first);
    final outputs = <File>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'prepareLocalMedia');
      final out = File(call.arguments['outputPath'] as String);
      outputs.add(out);
      await out.writeAsBytes([4, 5, 6, 7]);
      return {'width': 10, 'height': 10, 'durationMs': 4000};
    });
    await tester.runAsync(() async {
      final result = await openPhotoPicker(context,
          bridge: _Album(root, ['photo', 'video']),
          options: const PhotoPickerOptions(
              albumMode: PhotoMediaMode.photoAndVideo,
              outputOptions: PhotoOutputOptions(
                  enableImageCompression: true, enableVideoCompression: true)));
      expect(outputs, hasLength(2));
      expect(
          result.items.map((item) => item.deliveryFiles.single.bytes), [1, 3]);
      expect(outputs.where((file) => file.existsSync()), isEmpty);
      await result.dispose();
    });
  });

  for (final compress in [true, false]) {
    testWidgets(
        'album output limit rejects oversized delivery, compression $compress',
        (tester) async {
      await tester.pumpWidget(const MaterialApp(home: SizedBox()));
      final context = tester.element(find.byType(SizedBox).first);
      var attempts = 0;
      messenger.setMockMethodCallHandler(channel, (call) async {
        expect(call.method, 'prepareLocalMedia');
        attempts++;
        final args = call.arguments as Map;
        await File(args['outputPath'] as String).writeAsBytes([5, 6]);
        return {'width': 10, 'height': 12, 'durationMs': 4000};
      });
      await tester.runAsync(() async {
        await expectLater(
            openPhotoPicker(context,
                bridge: _Album(root, ['video']),
                options: PhotoPickerOptions(
                    albumMode: PhotoMediaMode.videoOnly,
                    outputOptions: PhotoOutputOptions(
                        maxVideoBytes: 1, enableVideoCompression: compress))),
            throwsA(isA<PhotoKitException>().having((e) => e.message, 'limit',
                contains(compress ? '视频压缩后仍超过' : '视频超过'))));
        expect(attempts, compress ? 1 : 0);
        expect(
            root
                .listSync(recursive: true)
                .where((e) => e.path.contains('photo_edit_output_')),
            isEmpty);
        expect(await File('${root.path}/clip.mp4').readAsBytes(), [1, 2, 3]);
      });
    });
  }

  for (final (options, ids, allowed) in [
    (const PhotoPickerOptions(), ['video'], false),
    (
      const PhotoPickerOptions(
          albumMode: PhotoMediaMode.videoOnly, maxCount: 1),
      ['video'],
      true
    ),
    (
      const PhotoPickerOptions(albumMode: PhotoMediaMode.videoOnly),
      ['photo'],
      false
    ),
    (
      const PhotoPickerOptions(
          albumMode: PhotoMediaMode.photoAndVideo,
          maxVideoBytes: 3,
          maxVideoDuration: Duration(seconds: 4)),
      ['video', 'photo'],
      true
    ),
    (
      const PhotoPickerOptions(
          albumMode: PhotoMediaMode.photoAndVideo, maxVideoBytes: 2),
      ['video', 'photo'],
      false
    ),
    (
      const PhotoPickerOptions(
          albumMode: PhotoMediaMode.videoOnly,
          maxVideoDuration: Duration(milliseconds: 3999)),
      ['video'],
      false
    ),
  ]) {
    testWidgets(
        'album ${options.albumMode} $ids ${options.maxVideoBytes} ${options.maxVideoDuration}',
        (tester) async {
      await tester.pumpWidget(const MaterialApp(home: SizedBox()));
      final context = tester.element(find.byType(SizedBox).first);
      await tester.runAsync(() async {
        final future = openPhotoPicker(context,
            bridge: _Album(root, ids), options: options);
        if (!allowed) {
          await expectLater(
              future,
              throwsA(isA<PhotoKitException>().having(
                  (e) => e.code, 'code', PhotoKitErrorCode.invalidArgument)));
          return;
        }
        final result = await future;
        expect(result.items.map((i) => i.sourceId), orderedEquals(ids));
        final video = result.items.first;
        expect(video.kind, PhotoKind.video);
        expect(video.previewFile.role, PhotoFileRole.image);
        expect(video.deliveryFiles.single.role, PhotoFileRole.video);
        expect(video.videoInfo?.durationMs, 4000);
        final saved = await result.persistTo(root, includeOriginals: false);
        await result.dispose();
        final restored = await PhotoPackage.open(Directory(saved.directory));
        expect(restored.items.first.kind, PhotoKind.video);
        expect(
            await File(restored.items.first.deliveryFiles.single.path)
                .readAsBytes(),
            [1, 2, 3]);
      });
    });
  }

  testWidgets(
      'persisted video preview plays the MP4 without rereading the album',
      (tester) async {
    await tester.pumpWidget(const MaterialApp(home: SizedBox()));
    final context = tester.element(find.byType(SizedBox).first);
    final item = await tester.runAsync(() async {
      final result = await openPhotoPicker(context,
          bridge: _Album(root, ['video']),
          options:
              const PhotoPickerOptions(albumMode: PhotoMediaMode.videoOnly));
      final saved = await result.persistTo(root);
      await result.dispose();
      return (await PhotoPackage.open(Directory(saved.directory))).items.single;
    });
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return null;
    });
    final preview = PhotoPreview.open(context, items: [item!]);
    await tester.pumpAndSettle();
    expect(calls, isEmpty);
    await tester.tap(find.byKey(const Key('preview-video-play')));
    await tester.pumpAndSettle();
    expect(calls.single.method, 'playVideo');
    expect(calls.single.arguments['videoPath'], item.deliveryFiles.single.path);
    await tester.pageBack();
    await tester.pumpAndSettle();
    await preview;
  });

  testWidgets(
      'album camera honors only recording limit and retains both draft files',
      (tester) async {
    await tester.pumpWidget(const MaterialApp(home: SizedBox()));
    final context = tester.element(find.byType(SizedBox).first);
    messenger.setMockMethodCallHandler(channel, (call) async {
      final args = call.arguments as Map;
      final movie = File(args['videoDestinationPath'] as String);
      await movie.writeAsBytes([1, 2, 3, 4]);
      await File(args['destinationPath'] as String).writeAsBytes([0]);
      return {
        'path': movie.path,
        'bytes': 4,
        'mimeType': 'video/mp4',
        'width': 1280,
        'height': 720,
        'durationMs': 4000
      };
    });
    await tester.runAsync(() async {
      final bridge = _Album(root, [])..captureInAlbum = true;
      final result = await openPhotoPicker(context,
          bridge: bridge,
          options: const PhotoPickerOptions(
              enableCamera: true,
              captureMode: PhotoMediaMode.videoOnly,
              maxVideoBytes: 1,
              maxVideoDuration: Duration(seconds: 1),
              maxRecordingDuration: Duration(seconds: 4)));
      final video = result.items.single;
      expect(await File(video.deliveryFiles.single.path).length(), 4);
      expect(await File(video.previewFile.path).length(), 1);
      await expectLater(
          openPhotoPicker(context, bridge: bridge, initialSelection: [video]),
          throwsA(isA<PhotoKitException>().having(
              (e) => e.code, 'code', PhotoKitErrorCode.invalidArgument)));
      final saved = await result.persistTo(root);
      await result.dispose();
      expect(await File(video.deliveryFiles.single.path).exists(), isFalse);
      expect(await File(video.previewFile.path).exists(), isFalse);
      expect(
          await File(saved.items.single.deliveryFiles.single.path).length(), 4);
    });
  });

  for (final mode in [PhotoMediaMode.videoOnly, PhotoMediaMode.photoAndVideo]) {
    for (final duration in [5000, 5001]) {
      test('record $mode actual duration $duration and cleanup', () async {
        messenger.setMockMethodCallHandler(channel, (call) async {
          expect(call.method, 'capturePhoto');
          final args = call.arguments as Map;
          expect(args['captureMode'], mode.name);
          expect(args['reviewVideo'], isFalse);
          expect(args.containsKey('confirmText'), isFalse);
          expect(args['maxRecordingDurationMs'], 5000);
          expect(args.containsKey('maxVideoBytes'), isFalse);
          final movie = File(args['videoDestinationPath'] as String);
          await movie.writeAsBytes([1, 2, 3, 4]);
          await File(args['destinationPath'] as String).writeAsBytes([0]);
          return {
            'path': movie.path,
            'bytes': 4,
            'mimeType': 'video/mp4',
            'width': 1280,
            'height': 720,
            'durationMs': duration
          };
        });
        final operation = capturePhotoResult(_Album(root, []),
            captureMode: mode,
            maxRecordingDuration: const Duration(seconds: 5));
        if (duration > 5000) {
          await expectLater(operation, throwsA(isA<PhotoKitException>()));
        } else {
          final result = await operation;
          expect(result.items.single.kind, PhotoKind.video);
          expect(result.items.single.captureInfo, isNotNull);
          await result.dispose();
        }
        expect(
            await Directory('${root.path}/.photo_kit_drafts').list().toList(),
            isEmpty);
      });
    }
  }
}
