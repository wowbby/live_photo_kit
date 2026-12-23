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
  PhotoPickerOptions get options => const PhotoPickerOptions(
      photoWallAlbum: true,
      embeddedInHostRoute: true,
      albumMode: PhotoMediaMode.photoOnly,
      allowLivePhoto: true);
  @override
  void preloadSelection(Iterable<String> ids) {}
}

class _LocalGrid extends _Bridge {
  @override
  PhotoPickerOptions get options => const PhotoPickerOptions(
      usePhotoWallGrid: true, albumMode: PhotoMediaMode.photoAndVideo);
}

void main() {
  testWidgets(
      'local mixed grid uses an existing grant, right-hand checks and a local action',
      (tester) async {
    const channel = MethodChannel('live_photo_kit/media');
    final messenger = tester.binding.defaultBinaryMessenger;
    final requests = <bool>[];
    final modes = <String>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'wallAlbumPermission') {
        requests.add(call.arguments['request'] as bool);
        return true;
      }
      if (call.method == 'wallAlbumClose') return null;
      if (call.method == 'inspect') {
        return {'assetId': call.arguments['assetId'], 'format': 'video'};
      }
      modes.add(call.arguments['albumMode'] as String);
      switch (call.method) {
        case 'wallAlbumPage':
          return [
            {'id': 'still', 'moving': true},
            {'id': 'video', 'video': true, 'durationMs': 3200},
          ];
        case 'wallAlbumThumbnail':
          return base64Decode(
              'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=');
        case 'wallAlbumAuthorize':
          return true;
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    await tester.pumpWidget(MaterialApp(
        home: OhosPhotoPickerScreen(
            bridge: _LocalGrid(),
            initialSelection: const [],
            maxAssets: 3,
            completionLabel: '使用')));
    await tester.pumpAndSettle();
    expect(requests, [false]);
    final layout = tester.widget<GridView>(find.byType(GridView)).gridDelegate
        as SliverGridDelegateWithFixedCrossAxisCount;
    expect(layout.crossAxisCount, 3);
    expect(layout.crossAxisSpacing, 12);
    expect(find.byType(PhotoWallLiveMark), findsOneWidget);
    expect(find.text('00:03'), findsOneWidget);
    expect(find.text('上传'), findsNothing);
    final check = find.byKey(const ValueKey('album-select-video'));
    final tile = tester.getRect(find.byKey(const ValueKey('video')));
    expect(tester.getRect(check).bottomRight, tile.bottomRight);
    final icon =
        find.descendant(of: check, matching: find.byType(PhotoWallCheckIcon));
    expect(tester.getRect(icon).bottomRight,
        tile.bottomRight - const Offset(6, 6));
    expect(tester.getRect(find.text('00:03')).right,
        lessThan(tester.getRect(check).left));
    await tester.tap(check);
    await tester.pumpAndSettle();
    expect(tester.widget<PhotoWallSelectionMark>(check).selected, isTrue);
    final fill = tester.widget<Container>(
        find.descendant(of: icon, matching: find.byType(Container)));
    expect((fill.decoration as BoxDecoration).color, const Color(0xff13bdc0));
    expect(find.textContaining('使用'), findsOneWidget);
    expect(modes, everyElement('photoAndVideo'));
  });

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
