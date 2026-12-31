import 'dart:async';
import 'dart:convert';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_photo_kit/src/api/photo_picker_options.dart';
import 'package:live_photo_kit/src/media/media_bridge.dart';
import 'package:live_photo_kit/src/media/media_asset.dart';
import 'package:live_photo_kit/src/media/photo_edit.dart';
import 'package:live_photo_kit/src/ui/photo_preview_screen.dart';
import 'package:live_photo_kit/src/ui/ohos_photo_picker.dart';
import 'package:live_photo_kit/src/ui/photo_wall_grid_marks.dart';

class _Bridge extends MediaBridge {
  @override
  String get platform => 'ohos';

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
  for (final limit in [1, 2]) {
    testWidgets('wall at $limit ignores unselected photos until deselection',
        (tester) async {
      const channel = MethodChannel('live_photo_kit/media');
      final messenger = tester.binding.defaultBinaryMessenger;
      final authorized = <String>[];
      final first = Completer<bool>();
      messenger.setMockMethodCallHandler(channel, (call) async {
        switch (call.method) {
          case 'wallAlbumPermission':
            return true;
          case 'wallAlbumPage':
            return [
              for (final id in ['a', 'b', 'c']) {'id': id}
            ];
          case 'wallAlbumAuthorize':
            authorized.add(call.arguments['id'] as String);
            return authorized.length == 1 ? first.future : true;
          case 'inspect':
            return {'assetId': call.arguments['assetId'], 'format': 'still'};
        }
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      await tester.pumpWidget(MaterialApp(
        home: OhosPhotoPickerScreen(
          bridge: _Bridge(),
          initialSelection: const [],
          maxAssets: limit,
        ),
      ));
      await tester.pumpAndSettle();
      Finder cell(String id) => find.byKey(ValueKey(id));
      Finder mark(String id) => find.byKey(ValueKey('album-select-$id'));
      Finder tile(String id) => find.descendant(
          of: cell(id), matching: find.byType(PhotoWallGridTile));
      bool disabled(String id) =>
          tester.widget<PhotoWallGridTile>(tile(id)).disabled;

      // Queue one more tap than allowed before the first check completes.
      await tester.tap(mark('a'));
      if (limit == 2) await tester.tap(mark('b'));
      await tester.tap(mark('c'));
      first.complete(true);
      await tester.pumpAndSettle();
      expect(authorized, ['a', if (limit == 2) 'b']);
      expect(find.textContaining('最多选择'), findsNothing);
      expect(disabled('a'), isFalse);
      expect(disabled('c'), isTrue);
      final semantics = tester.getSemantics(tile('c')).getSemanticsData();
      expect(semantics.hasAction(ui.SemanticsAction.tap), isFalse);
      expect(semantics.hasFlag(ui.SemanticsFlag.isEnabled), isFalse);

      await tester.tapAt(tester.getCenter(cell('c')));
      await tester.pumpAndSettle();
      expect(find.byType(PhotoPreviewScreen), findsNothing);
      await tester.tapAt(tester.getCenter(mark('c')));
      await tester.pumpAndSettle();
      expect(authorized, isNot(contains('c')));
      expect(find.textContaining('最多选择'), findsNothing);
      expect(find.text('上传（$limit）'), findsOneWidget);

      await tester.tap(cell('a'));
      await tester.pumpAndSettle();
      final preview =
          tester.widget<PhotoPreviewScreen>(find.byType(PhotoPreviewScreen));
      expect(
          preview.assets.map((asset) => asset.id), ['a', if (limit == 2) 'b']);
      await tester.tap(find.byKey(const Key('preview-selection-done')));
      await tester.pumpAndSettle();
      await tester.tap(mark('a'));
      await tester.pumpAndSettle();
      expect(disabled('c'), isFalse);
      await tester.tap(mark('c'));
      await tester.pumpAndSettle();
      expect(authorized.last, 'c');
      expect(disabled('a'), isTrue);
      expect(disabled('c'), isFalse);
    });
  }

  testWidgets('wall actions stay above the gesture inset on a white surface',
      (tester) async {
    const channel = MethodChannel('live_photo_kit/media');
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'wallAlbumPermission') return true;
      if (call.method == 'wallAlbumPage') return [];
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    const surface = Key('album-surface');
    const scale = 3.35;
    tester.view.devicePixelRatio = scale;
    tester.view.physicalSize = const Size(1256, 2760);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPadding);
    addTearDown(tester.view.resetViewPadding);
    final bridge = _Bridge();
    for (final bottom in [0.0, 94.0, 0.0]) {
      tester.view.viewPadding = FakeViewPadding(bottom: bottom);
      tester.view.padding = FakeViewPadding(bottom: bottom);
      await tester.pumpWidget(MaterialApp(
        home: RepaintBoundary(
          key: surface,
          child: OhosPhotoPickerScreen(
            bridge: bridge,
            initialSelection: const [],
            maxAssets: 9,
          ),
        ),
      ));
      await tester.pumpAndSettle();
      for (final action in ['album-preview', 'album-confirm']) {
        final center = tester.getCenter(find.byKey(Key(action)));
        expect(center.dy, closeTo((2760 - bottom) / scale - 30, .01));
      }
      final boundary =
          tester.renderObject<RenderRepaintBoundary>(find.byKey(surface));
      final image = boundary.toImageSync();
      try {
        final bytes = (await tester.runAsync(
            () => image.toByteData(format: ui.ImageByteFormat.rawRgba)))!;
        for (final x in [1, image.width ~/ 2, image.width - 2]) {
          final index = ((image.height - 2) * image.width + x) * 4;
          expect(bytes.getUint32(index), 0xffffffff,
              reason: 'bottom=$bottom x=$x');
        }
      } finally {
        image.dispose();
      }
    }
  });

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
    // Directly opening the second selection must page through the same pair.
    await tester.tap(find.byKey(ValueKey(ids[0])));
    await tester.pumpAndSettle();
    expect(find.text('2/2'), findsOneWidget);
    final preview =
        tester.widget<PhotoPreviewScreen>(find.byType(PhotoPreviewScreen));
    expect(preview.assets.map((a) => a.id), [ids[3], ids[0]]);
    expect(preview.loadMore, isNull);
    await tester.drag(find.byType(PageView), const Offset(620, 0));
    await tester.pumpAndSettle();
    expect(find.text('1/2'), findsOneWidget);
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

  for (final stage in ['entry', 'grid', 'preview', 'covered']) {
    final revoke = stage != 'entry';
    final inPreview = stage == 'preview' || stage == 'covered';
    testWidgets(
        'host wall denies missing access without a system grid (stage: $stage)',
        (tester) async {
      const media = MethodChannel('live_photo_kit/media');
      final messenger = tester.binding.defaultBinaryMessenger;
      final checks = <bool>[];
      var allowed = revoke;
      var nativeCreates = 0;
      messenger.setMockMethodCallHandler(media, (call) async {
        if (call.method == 'wallAlbumPermission') {
          checks.add(call.arguments['request'] as bool);
          return allowed;
        }
        if (call.method == 'wallAlbumPage') {
          return [
            if (inPreview) {'id': 'sample', 'moving': false}
          ];
        }
        if (call.method == 'wallAlbumThumbnail') {
          return base64Decode(
              'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=');
        }
        if (call.method == 'wallAlbumAuthorize') return true;
        if (call.method == 'inspect') {
          return {'assetId': 'sample', 'format': 'still'};
        }
        return null;
      });
      messenger.setMockMethodCallHandler(SystemChannels.platform_views,
          (call) async {
        if (call.method == 'create') nativeCreates++;
        return 1;
      });
      addTearDown(() {
        messenger.setMockMethodCallHandler(media, null);
        messenger.setMockMethodCallHandler(SystemChannels.platform_views, null);
      });
      await tester
          .pumpWidget(const MaterialApp(home: Scaffold(body: Text('照片墙'))));
      final bridge = _Bridge();
      final expected = expectLater(
          bridge.pick(tester.element(find.text('照片墙')), []),
          throwsA(isA<PlatformException>()
              .having((e) => e.code, 'code', 'permission_denied')));
      await tester.pumpAndSettle();
      if (revoke) {
        if (inPreview) {
          await tester.tap(find.byKey(const ValueKey('sample')));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 300));
          expect(find.byType(PhotoPreviewScreen), findsOneWidget);
          if (stage == 'covered') {
            unawaited(showDialog<void>(
              context: tester.element(find.byType(PhotoPreviewScreen)),
              builder: (context) => AlertDialog(actions: [
                TextButton(
                  onPressed: () => Navigator.of(context).pop(),
                  child: const Text('关闭对话框'),
                )
              ]),
            ));
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 300));
          }
        } else {
          expect(find.text('相册中暂无照片'), findsOneWidget);
        }
        tester.binding
            .handleAppLifecycleStateChanged(AppLifecycleState.inactive);
        allowed = false;
        tester.binding
            .handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        if (stage == 'covered') {
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 300));
          expect(find.text('关闭对话框'), findsOneWidget);
          expect(find.byType(PhotoPreviewScreen, skipOffstage: false),
              findsNothing);
          await tester.tap(find.text('关闭对话框'));
        }
        await tester.pumpAndSettle();
      }
      expect(nativeCreates, 0);
      expect(checks, [false, if (revoke) false]);
      expect(find.text('照片墙'), findsOneWidget);
      await expected;
    });
  }

  testWidgets(
      'edited motion uses the same static status mark as the other album grids',
      (tester) async {
    final messenger = tester.binding.defaultBinaryMessenger;
    const channel = MethodChannel('live_photo_kit/media');
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'wallAlbumPermission') return true;
      if (call.method == 'wallAlbumPage') {
        return [
          {'id': 'motion', 'moving': true}
        ];
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final edit = PhotoEditResult(
        sourceAssetId: 'motion',
        path: '/tmp/edited-copy.jpg',
        width: 1,
        height: 1,
        bytes: 1,
        sourceSha256: 'abc',
        recipe: PhotoEditRecipe());
    await tester.pumpWidget(MaterialApp(
        home: OhosPhotoPickerScreen(
            bridge: _Bridge(),
            initialSelection: [
              SelectedAsset(id: 'motion', name: 'motion', edit: edit)
            ],
            maxAssets: 3)));
    await tester.pumpAndSettle();
    expect(find.text('已编辑'), findsOneWidget);
    expect(find.byType(PhotoWallLiveMark), findsNothing);
  });

  testWidgets(
      'a late moving photo refresh cannot start playback over a different photo',
      (tester) async {
    final bridge = _MotionBridge(true)..pending = Completer<MediaAsset>();
    await tester.pumpWidget(MaterialApp(
        home: PhotoPreviewScreen(
      bridge: bridge,
      assets: const [
        SelectedAsset(id: 'motion', name: 'motion'),
        SelectedAsset(id: 'still', name: 'still')
      ],
      initialInspection: Future.value(bridge.asset(false)),
      onEdited: (_) {},
    )));
    await tester.pumpAndSettle();
    expect(bridge.reads, [true]);
    await tester.drag(find.byType(PageView), const Offset(-620, 0));
    await tester.pumpAndSettle();
    bridge.pending!.complete(bridge.asset(true));
    await tester.pumpAndSettle();
    expect(bridge.reads, [true]);
    expect(find.byKey(const Key('motion-player')), findsNothing);
    expect(find.text('2/2'), findsOneWidget);
  });

  testWidgets(
      'explicit re-enable can restore an incomplete moving photo after a failed auto refresh',
      (tester) async {
    final bridge = _MotionBridge(false);
    await tester.pumpWidget(MaterialApp(
        home: PhotoPreviewScreen(
      bridge: bridge,
      assets: const [SelectedAsset(id: 'motion', name: 'motion')],
      initialInspection: Future.value(bridge.asset(false)),
      onEdited: (_) {},
    )));
    await tester.pumpAndSettle();
    expect(bridge.reads, [true]);
    final toggle = find.byKey(const Key('preview-motion-toggle'));
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(bridge.reads, [true]);
    bridge.recovers = true;
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(bridge.reads, [true, true]);
    expect(find.byKey(const Key('motion-player')), findsOneWidget);
  });

  for (final recovers in [true, false]) {
    testWidgets(
        'incomplete moving photo is refreshed only once and requires a verified video (recovered: $recovers)',
        (tester) async {
      final bridge = _MotionBridge(recovers);
      await tester.pumpWidget(MaterialApp(
          home: PhotoPreviewScreen(
        bridge: bridge,
        assets: const [SelectedAsset(id: 'motion', name: 'motion')],
        initialInspection: Future.value(bridge.asset(false)),
        onEdited: (_) {},
      )));
      await tester.pumpAndSettle();
      expect(bridge.reads, [true]);
      expect(find.byKey(const Key('motion-player')),
          recovers ? findsOneWidget : findsNothing);
    });
  }
}

class _MotionBridge extends _Bridge {
  _MotionBridge(this.recovers);
  bool recovers;
  Completer<MediaAsset>? pending;
  final reads = <bool>[];
  MediaAsset asset(bool ready) => MediaAsset.fromMap({
        'assetId': 'motion',
        'platform': 'ohos',
        'format': 'movingPhoto',
        'status': ready ? 'verified' : 'incomplete',
        'canPreview': ready,
        if (ready) 'videoPath': '/verified.mp4'
      });
  @override
  Future<MediaAsset> inspect(String id, {bool refresh = false}) async {
    if (id == 'still') {
      return MediaAsset.fromMap({'assetId': 'still', 'format': 'still'});
    }
    reads.add(refresh);
    if (pending != null) return pending!.future;
    return asset(recovers);
  }

  @override
  Widget buildInlinePreview(MediaAsset asset,
          {VoidCallback? onReady,
          required ValueChanged<bool> onCompleted,
          required ValueChanged<Object> onError}) =>
      const SizedBox(key: Key('motion-player'));
}
