import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_photo_kit/src/api/photo_picker.dart';
import 'package:live_photo_kit/src/media/media_bridge.dart';

class _CurrentAlbum extends MediaBridge {
  _CurrentAlbum(this.root);
  final Directory root;

  @override
  String get platform => 'ios';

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
    const items = [
      SelectedAsset(id: 'still', name: 'crop.jpg'),
      SelectedAsset(id: 'livePhoto', name: 'pair.jpg'),
      SelectedAsset(id: 'video', name: 'trim.mov'),
    ];
    for (final item in items) {
      await inspect(item.id);
    }
    await onConfirm!(items);
    return items;
  }
}

void main() {
  const channel = MethodChannel('live_photo_kit/media');
  for (final (allowLivePhoto, incomplete, compress) in [
    (true, false, false),
    (true, true, false),
    (false, true, false),
    (true, false, true)
  ]) {
    testWidgets(
        'current iOS mixed album, allowLivePhoto: $allowLivePhoto, incomplete pair: $incomplete, compress: $compress',
        (tester) async {
      late BuildContext context;
      await tester.pumpWidget(MaterialApp(home: Builder(builder: (value) {
        context = value;
        return const SizedBox();
      })));
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final exports = <String, int>{};
      final compressed = <bool>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        final args = Map<Object?, Object?>.from(call.arguments as Map);
        if (call.method == 'prepareLocalMedia') {
          final video = args['isVideo'] as bool;
          compressed.add(video);
          final output = File(args['outputPath'] as String);
          await output.writeAsBytes(video ? [6] : [5]);
          return {
            'width': 10,
            'height': 12,
            if (video) ...{'durationMs': 1000, 'hasAudio': true}
          };
        }
        final id = args['assetId']! as String;
        if (call.method == 'currentAlbumMediaVersion') {
          // Photos has no modification date for this still. The video was
          // edited after the preview. Neither cached rendition can be reused.
          if (id == 'still') return null;
          return id == 'video' ? '2' : '1';
        }
        expect(call.method, 'exportCurrentAlbumMedia');
        expect(args['allowLivePhoto'] ?? true, allowLivePhoto);
        final format =
            id == 'livePhoto' && args['allowLivePhoto'] == false ? 'still' : id;
        final version = exports.update(id, (v) => v + 1, ifAbsent: () => 1);
        final dir = await Directory(args['destinationDirectory']! as String)
            .resolveSymbolicLinks();
        Future<Map<String, Object>> part(String name, String type, String role,
            {bool original = true}) async {
          final file = await File('$dir/$name').writeAsBytes([version]);
          return {
            'path': file.path,
            'name': name,
            'mimeType': type,
            'role': role,
            'isOriginal': original,
            'bytes': 1
          };
        }

        final image = await part('current.jpg', 'image/jpeg',
            id == 'video' ? 'videoCover' : 'originalPhoto',
            original: id != 'video');
        final hasVideo =
            format != 'still' && !(incomplete && id == 'livePhoto');
        final movie = hasVideo
            ? await part('current.mov', 'video/quicktime',
                id == 'video' ? 'video' : 'pairedVideo')
            : null;
        return {
          'assetId': id,
          'platform': 'ios',
          'format': format,
          'status': format == 'still' ? 'still' : 'verified',
          'canPreview': format != 'still',
          'exportReady': true,
          'stillPath': image['path'],
          'videoPath': movie?['path'],
          'resources': [image, if (movie != null) movie],
          'metadata': {
            'source': 'currentAlbumMedia',
            if (id != 'still') 'sourceVersion': '$version'
          },
        };
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      await tester.runAsync(() async {
        final root = await Directory.systemTemp.createTemp('current-media-');
        try {
          final pending = openPhotoPicker(context,
              bridge: _CurrentAlbum(root),
              options: PhotoPickerOptions(
                  allowLivePhoto: allowLivePhoto,
                  outputOptions: PhotoOutputOptions(
                      enableImageCompression: compress,
                      enableVideoCompression: compress),
                  albumMode: PhotoMediaMode.photoAndVideo,
                  currentIOSAlbumMedia: true));
          if (incomplete && allowLivePhoto) {
            await expectLater(pending, throwsA(isA<PhotoKitException>()));
            return;
          }
          final result = await pending;
          expect(exports, {'still': 2, 'livePhoto': 1, 'video': 2});
          expect(result.items.map((item) => item.kind), [
            PhotoKind.still,
            allowLivePhoto ? PhotoKind.live : PhotoKind.still,
            PhotoKind.video
          ]);
          expect(result.items[1].deliveryFiles.map((f) => f.role),
              [PhotoFileRole.image, if (allowLivePhoto) PhotoFileRole.video]);
          expect(compressed, compress ? [false, true] : isEmpty);
          if (compress) {
            expect(result.items.first.previewFile.path,
                result.items.first.deliveryFiles.single.path);
            expect(result.items.last.videoInfo?.durationMs, 1000);
            expect(result.items[1].deliveryFiles.every((f) => f.isOriginal),
                isTrue);
          }
          final upload =
              result.items.expand((item) => item.deliveryFiles).toList();
          expect(
              await Future.wait(upload.map((f) => File(f.path).readAsBytes())),
              [
                [compress ? 5 : 2],
                [1],
                if (allowLivePhoto) [1],
                [compress ? 6 : 2]
              ]);
          await result.dispose();
          expect(upload.any((f) => File(f.path).existsSync()), isFalse);
        } finally {
          await root.delete(recursive: true);
        }
      });
    });
  }
}
