import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_photo_kit/live_photo_kit.dart';
import 'package:live_photo_kit/src/api/photo_picker.dart'
    show createPhotoPickerResult;
import 'package:live_photo_kit/src/media/media_asset.dart';
import 'package:live_photo_kit/src/media/media_bridge.dart';
import 'package:live_photo_kit/src/media/photo_submission.dart';
import 'package:live_photo_kit/src/media/portable_preview_bridge.dart';
import 'package:live_photo_kit/src/ui/photo_preview_screen.dart';

class Bridge extends MediaBridge {
  Bridge({this.options = const PhotoPickerOptions()});
  @override
  final PhotoPickerOptions options;
  final starts = <String, int>{};
  ValueChanged<bool>? done;
  @override
  Future<T> withRetainedResources<T>(MediaAsset a, Future<T> Function() f) =>
      f();
  @override
  Future<MediaAsset> inspect(String id, {bool refresh = false}) async =>
      MediaAsset.fromMap({
        'assetId': id,
        'format': 'livePhoto',
        'status': 'verified',
        'canPreview': true,
        'stillPath': '/a.jpg',
        'videoPath': '/a.mp4'
      });
  @override
  Widget buildInlinePreview(MediaAsset a,
      {VoidCallback? onReady,
      required ValueChanged<bool> onCompleted,
      required ValueChanged<Object> onError}) {
    done = onCompleted;
    return Start(
        key: ValueKey(a.assetId),
        onStart: () =>
            starts.update(a.assetId, (v) => v + 1, ifAbsent: () => 1));
  }
}

class Start extends StatefulWidget {
  const Start({super.key, required this.onStart});
  final VoidCallback onStart;
  @override
  State<Start> createState() => StartState();
}

class StartState extends State<Start> {
  @override
  void initState() {
    super.initState();
    widget.onStart();
  }

  @override
  Widget build(BuildContext context) => const SizedBox.expand();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
      'package publication removes marker and compatibility keeps all evidence',
      () async {
    final root = await Directory.systemTemp.createTemp('audit-kit-');
    try {
      final image = await File('${root.path}/a.heic').writeAsBytes([1, 2, 3]);
      final video = await File('${root.path}/a.mp4').writeAsBytes([4, 5, 6]);
      final media = MediaAsset.fromMap({
        'assetId': 'a',
        'format': 'livePhoto',
        'status': 'verified',
        'exportReady': true,
        'stillPath': image.path,
        'videoPath': video.path,
        'metadata': {
          'videoCodec': 'hevc',
          'videoWidth': 4000,
          'videoHeight': 3000
        },
        'resources': [
          {
            'path': image.path,
            'name': 'a.heic',
            'role': 'originalPhoto',
            'mimeType': 'image/heic',
            'bytes': 3,
            'isOriginal': true
          },
          {
            'path': video.path,
            'name': 'a.mp4',
            'role': 'pairedVideo',
            'mimeType': 'video/mp4',
            'bytes': 3,
            'isOriginal': true
          }
        ]
      });
      final result = createPhotoPickerResult([
        PreparedPhoto(
            selected: const SelectedAsset(id: 'a', name: 'a'), media: media)
      ], Bridge());
      final target = PhotoPlaybackTarget(
          videoMimeTypes: {'video/mp4'}, videoCodecs: {'h264'}, maxWidth: 1920);
      expect(result.items.single.compatibilityWith(target).reasons,
          containsAll(['imageMimeType', 'codec', 'width']));
      final saved = await result.persistTo(Directory('${root.path}/packages'));
      expect(await File('${saved.directory}/.photo-kit-pending.json').exists(),
          false);
      final manifest = File(saved.manifestPath);
      final map = jsonDecode(await manifest.readAsString());
      map['items'][0]['videoInfo']['codec'] = 'h264';
      map['items'][0]['videoInfo']['width'] = 10;
      await manifest.writeAsString(jsonEncode(map));
      final restored = await PhotoPackage.open(Directory(saved.directory));
      expect(restored.items.single.videoInfo!.codec, 'h264');
      expect(restored.items.single.videoInfo!.width, 10);
      expect(restored.items.single.compatibilityWith(target).reasons,
          contains('unverifiedVideoInfo'));
      await result.dispose();
    } finally {
      await root.delete(recursive: true);
    }
  });
  test('overlapping portable users keep the snapshot until last release',
      () async {
    const channel = MethodChannel('live_photo_kit/media');
    final released = <String>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'releaseImportedPair') {
        released.add((call.arguments as Map)['assetId'] as String);
        return null;
      }
      final id =
          ((call.arguments as Map)['stillPath'] as String).split('/').last;
      return {
        'assetId': id,
        'format': 'portableMotion',
        'status': 'verified',
        'canPreview': true,
        'stillPath': '/cache/$id.jpg',
        'videoPath': '/cache/$id.mp4'
      };
    });
    final bridge = PortablePreviewBridge();
    MediaAsset source(String id) => MediaAsset.fromMap(
        {'assetId': id, 'stillPath': '/$id', 'videoPath': '/$id.mp4'});
    await bridge.prepare(source('a'));
    await bridge.prepare(source('a'));
    bridge.releaseView('a');
    await bridge.prepare(source('b'));
    await bridge.prepare(source('c'));
    await Future<void>.delayed(Duration.zero);
    expect(released, isNot(contains('a')));
    bridge.releaseView('a');
    await Future<void>.delayed(Duration.zero);
    expect(released, contains('a'));
    bridge.close();
    await Future<void>.delayed(Duration.zero);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });
  for (final (draft, allowEditing) in [
    (false, false),
    (true, false),
    (true, true),
  ]) {
    testWidgets(
        'revisiting a dynamic photo plays once per visit (draft: $draft, editing: $allowEditing)',
        (tester) async {
      final bridge =
          Bridge(options: PhotoPickerOptions(allowEditing: allowEditing));
      final changes = <bool>[];
      Widget screen(String key) => MaterialApp(
              home: PhotoPreviewScreen(
                  key: ValueKey(key),
                  bridge: bridge,
                  onEdited:
                      draft ? (item) => changes.add(item.motionEnabled) : null,
                  assets: const [
                SelectedAsset(id: 'a', name: 'a'),
                SelectedAsset(id: 'b', name: 'b')
              ]));
      await tester.pumpWidget(screen('first'));
      await tester.pumpAndSettle();
      expect(bridge.starts['a'], 1);
      bridge.done!(true);
      await tester.pumpAndSettle();
      await tester.drag(
          find.byKey(const Key('photo-preview-pages')), const Offset(-700, 0));
      await tester.pumpAndSettle();
      expect(bridge.starts['b'], 1);
      bridge.done!(true);
      await tester.pumpAndSettle();
      await tester.drag(
          find.byKey(const Key('photo-preview-pages')), const Offset(700, 0));
      await tester.pumpAndSettle();
      expect(bridge.starts['a'], 2);
      bridge.done!(true);
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('preview-edit')),
          draft && allowEditing ? findsOneWidget : findsNothing);
      if (draft) {
        expect(find.byKey(const Key('preview-motion-replay')), findsNothing);
        final toggle = find.byKey(const Key('preview-motion-toggle'));
        await tester.tap(toggle);
        await tester.pumpAndSettle();
        expect(find.text('动态已关闭 · 仅使用静态照片'), findsOneWidget);
        expect(bridge.starts['a'], 2);
        await tester.tap(toggle);
        expect(changes, [false, true]);
      } else {
        expect(find.byKey(const Key('preview-motion-toggle')), findsNothing);
        await tester.tap(find.byKey(const Key('preview-motion-replay')));
      }
      await tester.pumpAndSettle();
      expect(bridge.starts['a'], 3);
      await tester.pumpWidget(screen('second'));
      await tester.pumpAndSettle();
      expect(bridge.starts['a'], 4);
    });
  }
  testWidgets('still-only selection suppresses even a cached motion inspection',
      (tester) async {
    final bridge =
        Bridge(options: const PhotoPickerOptions(allowLivePhoto: false));
    await tester.pumpWidget(MaterialApp(
        home: PhotoPreviewScreen(
      bridge: bridge,
      onEdited: (_) {},
      assets: const [SelectedAsset(id: 'a', name: 'a')],
    )));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('preview-motion-toggle')), findsNothing);
    expect(find.byKey(const Key('preview-motion-replay')), findsNothing);
    expect(bridge.starts, isEmpty);
  });
}
