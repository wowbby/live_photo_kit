import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_photo_kit/src/api/photo_picker_options.dart';
import 'package:live_photo_kit/src/media/media_bridge.dart';
import 'package:live_photo_kit/src/ui/ohos_photo_picker.dart';
import 'package:live_photo_kit/src/ui/photo_wall_grid_marks.dart';

class _Bridge extends MediaBridge {
  @override
  final options = const PhotoPickerOptions(
      photoWallAlbum: true,
      embeddedInHostRoute: true,
      albumMode: PhotoMediaMode.photoOnly,
      allowLivePhoto: true);
  @override
  void preloadSelection(Iterable<String> ids) {}
}

void main() {
  testWidgets(
      'granted gallery shows three columns and commits only selected URIs in tap order',
      (tester) async {
    const channel = MethodChannel('live_photo_kit/media');
    final authorized = <String>[];
    final ids = List.generate(5, (i) => 'file://media/Photo/$i/a.jpg');
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      switch (call.method) {
        case 'wallAlbumPermission':
          return true;
        case 'wallAlbums':
          return [
            {'id': 'other', 'name': '相机'}
          ];
        case 'wallAlbumPage':
          if (call.arguments['albumId'] == 'other') return [];
          return [
            for (final id in ids) {'id': id, 'moving': id == ids.first}
          ];
        case 'wallAlbumAuthorize':
          authorized.add(call.arguments['id'] as String);
          return true;
        case 'wallAlbumThumbnail':
          return base64Decode(
              'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=');
        case 'inspect':
          return {'assetId': call.arguments['assetId'], 'format': 'still'};
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final batches = <List<String>>[];
    final previewPresentAtUpload = <bool>[];
    await tester.pumpWidget(MaterialApp(
        home: OhosPhotoPickerScreen(
      bridge: _Bridge(),
      initialSelection: const [],
      maxAssets: 3,
      onConfirm: (items) async {
        previewPresentAtUpload.add(find
            .byKey(const Key('preview-selection-done'), skipOffstage: false)
            .evaluate()
            .isNotEmpty);
        batches.add(items.map((item) => item.id).toList());
        if (batches.length == 1) {
          throw PlatformException(code: 'upload_failed', message: '上传失败，请重试');
        }
      },
    )));
    await tester.pumpAndSettle();
    final grid = tester.widget<GridView>(find.byType(GridView));
    expect(
        (grid.gridDelegate as SliverGridDelegateWithFixedCrossAxisCount)
            .crossAxisCount,
        3);
    expect(find.byType(PhotoWallLiveMark), findsOneWidget);
    expect(authorized, isEmpty);
    await tester.tap(find.text('选择图片'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('相机'));
    await tester.pumpAndSettle();
    expect(find.text('相册中暂无照片'), findsOneWidget);
    await tester.tap(find.text('相机'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('最近项目'));
    await tester.pumpAndSettle();
    // Open the image body, swipe once, and return without changing the selection.
    await tester.tap(find.byKey(ValueKey(ids[0])));
    await tester.pumpAndSettle();
    expect(tester.widget<AppBar>(find.byType(AppBar)).title, isNull);
    final firstMask = find.byKey(ValueKey('preview-deselected-${ids[0]}'));
    expect(firstMask.hitTestable(), findsOneWidget);
    await tester.drag(find.byType(PageView), const Offset(-620, 0));
    await tester.pumpAndSettle();
    expect(tester.widget<AppBar>(find.byType(AppBar)).title, isNull);
    expect(firstMask, findsNothing);
    expect(find.byKey(ValueKey('preview-deselected-${ids[1]}')).hitTestable(),
        findsOneWidget);
    expect(authorized.toSet(), {ids[0], ids[1]});
    await tester.tap(find.byKey(const Key('preview-selection-done')));
    await tester.pumpAndSettle();
    expect(find.text('上传'), findsOneWidget);
    expect(
        tester
            .widget<FilledButton>(find.byKey(const Key('album-confirm')))
            .onPressed,
        isNull);
    expect(batches, isEmpty);
    authorized.clear();
    await tester.tap(find.byKey(ValueKey('album-select-${ids[3]}')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(ValueKey('album-select-${ids[0]}')));
    await tester.pumpAndSettle();
    expect(find.text('1'), findsNothing);
    expect(find.text('上传（2）'), findsOneWidget);
    // The first album photo was checked second. Its neighbor is unchecked.
    await tester.tap(find.byKey(ValueKey(ids[0])));
    await tester.pumpAndSettle();
    expect(find.text('2/2'), findsOneWidget);
    await tester.drag(find.byType(PageView), const Offset(-620, 0));
    await tester.pumpAndSettle();
    expect(tester.widget<AppBar>(find.byType(AppBar)).title, isNull);
    await tester.tap(find.byKey(const Key('preview-selection-done')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('album-preview')));
    await tester.pumpAndSettle();
    expect(find.text('1/2'), findsOneWidget);
    await tester.drag(find.byType(PageView), const Offset(-620, 0));
    await tester.pumpAndSettle();
    expect(find.text('2/2'), findsOneWidget);
    await tester.tap(find.byKey(const Key('preview-selection-done')));
    await tester.pumpAndSettle();
    expect(batches, isEmpty);
    expect(find.text('上传（2）'), findsOneWidget);
    authorized.clear();
    await tester.tap(find.text('上传（2）'));
    await tester.pumpAndSettle();
    expect(previewPresentAtUpload, [false]);
    expect(batches.single, [ids[3], ids[0]]);
    expect(find.text('上传（2）'), findsOneWidget);
    await tester.tap(find.text('上传（2）'));
    await tester.pumpAndSettle();
    expect(batches, [
      [ids[3], ids[0]],
      [ids[3], ids[0]],
    ]);
    expect(authorized.toSet(), {ids[0], ids[3]});
  });
  testWidgets(
      'revoked full access returns to the system photo picker on resume',
      (tester) async {
    const media = MethodChannel('live_photo_kit/media');
    final messenger = tester.binding.defaultBinaryMessenger;
    final prompts = <bool>[];
    bool allowed = true;
    int nativeCreates = 0;
    messenger.setMockMethodCallHandler(media, (call) async {
      if (call.method == 'wallAlbumPage') return [];
      if (call.method == 'wallAlbumPermission') {
        prompts.add(call.arguments['request'] as bool);
        return allowed;
      }
      return null;
    });
    MethodChannel? systemPicker;
    messenger.setMockMethodCallHandler(SystemChannels.platform_views,
        (call) async {
      if (call.method == 'create') {
        nativeCreates++;
        systemPicker = MethodChannel(
            'live_photo_kit/photo_picker/${call.arguments['id']}');
        messenger.setMockMethodCallHandler(
            systemPicker!,
            (req) async =>
                req.method == 'getState' ? {'uris': [], 'ready': true} : null);
        return 1;
      }
      if (call.method == 'resize') {
        return {
          'width': (call.arguments['width'] as num).round(),
          'height': (call.arguments['height'] as num).round()
        };
      }
      return null;
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(media, null);
      messenger.setMockMethodCallHandler(SystemChannels.platform_views, null);
      if (systemPicker != null) {
        messenger.setMockMethodCallHandler(systemPicker!, null);
      }
    });
    await tester.pumpWidget(MaterialApp(
        home: OhosPhotoPickerScreen(
            bridge: _Bridge(), initialSelection: const [], maxAssets: 3)));
    await tester.pumpAndSettle();
    expect(prompts, [true]);
    expect(nativeCreates, 0);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    allowed = false;
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(prompts, [true, false]);
    expect(nativeCreates, 1);
    expect(find.text('选择图片'), findsOneWidget);
  });
}
