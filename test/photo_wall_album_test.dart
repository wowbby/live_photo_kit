import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_photo_kit/src/api/photo_picker.dart'
    show PhotoPickerOptions, PhotoUploadFailed;
import 'package:live_photo_kit/src/ess/ess_picker_options.dart';
import 'package:live_photo_kit/src/media/media_asset.dart';
import 'package:live_photo_kit/src/media/media_bridge.dart';
import 'package:live_photo_kit/src/media/photo_preparation.dart';
import 'package:live_photo_kit/src/ui/media_style.dart';
import 'package:live_photo_kit/src/ui/photo_wall_album_style.dart';
import 'package:live_photo_kit/src/ui/photo_wall_grid_marks.dart';

import 'support/mock_grid_library.dart';

class _PhotoLibrary extends TestPhotoLibrary {
  _PhotoLibrary() : super(8, false);

  @override
  Map<String, Object> range(int start, int end) {
    final result = super.range(start, end);
    if (defaultTargetPlatform == TargetPlatform.iOS) {
      for (final row in result['data'] as List<Map<String, Object>>) {
        if (row['id'] == id(3)) row['subtype'] = 1 << 3; // photoLive
      }
    }
    return result;
  }
}

class _Bridge extends MediaBridge {
  _Bridge({this.liveId});

  final String? liveId;

  @override
  String get platform =>
      defaultTargetPlatform == TargetPlatform.iOS ? 'ios' : 'android';

  @override
  void preloadSelection(Iterable<String> assetIds) {}

  @override
  Future<MediaAsset> inspect(String id, {bool refresh = false}) async =>
      MediaAsset.fromMap(
          {'assetId': id, 'format': id == liveId ? 'livePhoto' : 'still'});
}

void main() {
  testWidgets('photo wall animates only the next step and finishes immediately',
      (tester) async {
    final progress = PhotoPreparation()..begin(3, uploading: true);
    await tester.pumpWidget(MaterialApp(
      home: UploadConfirmationLayer(
        photoWall: true,
        progress: progress,
        ownsConfirmation: true,
        onCancel: progress.cancel,
        child: const SizedBox.expand(),
      ),
    ));
    final bar = find.byType(LinearProgressIndicator);
    final cancel = find.byKey(const Key('picker-cancel-upload'));
    double fill() => tester.widget<LinearProgressIndicator>(bar).value!;
    var albumUpdates = 0;
    progress.addListener(() => albumUpdates++);
    progress.reportUpload(completed: 0, nextPhotoPercent: 50);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 75));
    expect(fill(), inExclusiveRange(0, 1 / 6));
    expect(find.text('0/3'), findsOneWidget);
    await tester.pumpAndSettle();
    expect(fill(), closeTo(1 / 6, .0001));
    expect(albumUpdates, 0);
    for (final (count, percent) in [(0, 85), (1, 87), (2, 99), (3, 0)]) {
      progress.reportUpload(completed: count, nextPhotoPercent: percent);
      await tester.pump();
      expect(find.text('$count/3'), findsOneWidget);
      expect(fill(), greaterThanOrEqualTo(count / 3));
      expect(tester.widget<TextButton>(cancel).enabled, count < 3);
      await tester.pumpAndSettle();
      expect(fill(), closeTo((count + percent / 100) / 3, .0001));
    }
    expect(albumUpdates, 3);
    progress.finish();
    await tester.pump();
    expect(bar, findsNothing);
  });

  test('cancel freezes partial progress and a new upload starts empty', () {
    final progress = PhotoPreparation()
      ..begin(1, uploading: true)
      ..reportUpload(completed: 0, nextPhotoPercent: 64)
      ..cancel()
      ..reportUpload(completed: 1);
    expect(progress.uploadFraction, .64);
    progress.finish();
    progress.begin(1, uploading: true);
    expect(progress.uploadFraction, 0);
    progress.reportUpload(completed: 0, nextPhotoPercent: 100);
    expect(progress.uploadFraction, .99);
    progress.reportUpload(completed: 1);
    expect(progress.uploadFraction, 1);
    progress.finish();
    progress.dispose();
  });

  test('only ESS photo-only albums opt in to the photo wall', () {
    expect(const PhotoPickerOptions().photoWallAlbum, isFalse);
    for (final types in [
      ['photo'],
      ['video'],
      ['photo', 'video']
    ]) {
      final options = parseEssPickerOptions({'mediaTypes': types},
          embeddedInHostRoute: true)!;
      expect(
          options.photoWallAlbum, types.length == 1 && types.first == 'photo');
    }
  });

  testWidgets(
      'preview Done returns the checked items and waits for album Upload',
      (tester) async {
    tester.view.devicePixelRatio = 2;
    tester.view.physicalSize = const Size(780, 1688);
    addTearDown(tester.view.reset);
    final library = _PhotoLibrary();
    final messenger = tester.binding.defaultBinaryMessenger;
    const gallery = MethodChannel('com.fluttercandies/photo_manager');
    const media = MethodChannel('live_photo_kit/media');
    messenger.setMockMethodCallHandler(gallery, library.call);
    messenger.setMockMethodCallHandler(
        media,
        (call) async => call.method == 'readLocalAlbumGridThumbnail'
            ? await library.call(const MethodCall('getThumb'))
            : null);
    addTearDown(() {
      messenger.setMockMethodCallHandler(gallery, null);
      messenger.setMockMethodCallHandler(media, null);
    });

    const home = Key('test-home');
    await tester.pumpWidget(const MaterialApp(home: Scaffold(key: home)));
    final context = tester.element(find.byKey(home));
    final liveId = library.id(3);
    final bridge = _Bridge(liveId: liveId);
    final submissions = <List<SelectedAsset>>[];
    final result = bridge.withEditDirectory(
        Directory.systemTemp,
        () => bridge.pick(context, const [], onConfirm: (selection) async {
              submissions.add(selection);
            }),
        options: const PhotoPickerOptions(
            photoWallAlbum: true,
            allowLivePhoto: true,
            embeddedInHostRoute: true));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();

    final done = find.byKey(const Key('preview-selection-done'));
    final upload = find.byKey(const Key('album-confirm'));
    final toggle = find.byKey(const Key('preview-selection-toggle'));
    final pageNumber = find.descendant(
        of: find.byType(AppBar),
        matching: find.textContaining(RegExp(r'^\d+/\d+$')));
    await tester.tap(find.byKey(ValueKey(library.id(0))));
    await tester.pumpAndSettle();
    expect(pageNumber, findsNothing);
    final firstMask =
        find.byKey(ValueKey('preview-deselected-${library.id(0)}'));
    expect(firstMask.hitTestable(), findsOneWidget);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(find.text('1/1'), findsOneWidget);
    expect(firstMask, findsNothing);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(find.text('1/1'), findsOneWidget);
    final finish = tester.widget<ButtonStyleButton>(done).onPressed!;
    finish();
    finish();
    await tester.pumpAndSettle();
    expect(submissions, isEmpty);
    expect(done, findsNothing);
    expect(tester.widget<ButtonStyleButton>(upload).onPressed, isNull);

    final selectStill = find.byKey(ValueKey('album-select-${library.id(1)}'));
    await tester.tap(selectStill);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('album-preview')));
    await tester.pumpAndSettle();
    expect(find.text('1/1'), findsOneWidget);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(find.text('1/1'), findsOneWidget);
    await tester.tap(done);
    await tester.pumpAndSettle();
    expect(submissions, isEmpty);
    expect(tester.widget<ButtonStyleButton>(upload).onPressed, isNull);

    await tester.tap(selectStill);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(ValueKey(liveId)));
    await tester.pumpAndSettle();
    expect(pageNumber, findsNothing);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(find.text('2/2'), findsOneWidget);
    await tester
        .tap(find.byKey(ValueKey('preview-thumbnail-${library.id(1)}')));
    await tester.pumpAndSettle();
    expect(find.text('1/2'), findsOneWidget);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(find.text('1/2'), findsOneWidget);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(find.text('1/2'), findsOneWidget);
    await tester.tap(find.byKey(ValueKey('preview-thumbnail-$liveId')));
    await tester.pumpAndSettle();
    expect(find.text('2/2'), findsOneWidget);
    await tester.tap(find.byKey(const Key('preview-motion-toggle')));
    await tester.pumpAndSettle();
    await tester.tap(done);
    await tester.pumpAndSettle();
    expect(submissions, isEmpty);
    expect(done, findsNothing);
    expect(find.text('上传（2）'), findsOneWidget);
    expect(find.byKey(const Key('picker-upload-card')), findsNothing);

    final thirdId = library.id(0);
    final thirdMark = find.byKey(ValueKey('album-select-$thirdId'));
    await tester.tap(thirdMark);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('album-preview')));
    await tester.pumpAndSettle();
    expect(find.text('1/3'), findsOneWidget);
    for (var page = 2; page <= 3; page++) {
      await tester.drag(find.byType(PageView), const Offset(-300, 0));
      await tester.pumpAndSettle();
      expect(find.text('$page/3'), findsOneWidget);
    }
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(find.text('3/3'), findsOneWidget);
    expect(find.byKey(ValueKey('preview-deselected-$thirdId')), findsOneWidget);
    await tester.tap(done);
    await tester.pumpAndSettle();
    expect(submissions, isEmpty);
    expect(find.text('上传（2）'), findsOneWidget);
    await tester.tap(upload);
    await tester.pumpAndSettle();
    final expected = [liveId, library.id(1)];
    expect(submissions.single.map((a) => a.id), expected);
    expect(submissions.single.first.motionEnabled, isFalse);
    expect((await result)!.map((a) => a.id), expected);
  },
      variant: const TargetPlatformVariant(
          {TargetPlatform.android, TargetPlatform.iOS}));

  for (final limit in [1, 2]) {
    testWidgets(
        'full photo wall blocks unchecked cells until deselection ($limit)',
        (tester) async {
      tester.view.devicePixelRatio = 2;
      tester.view.physicalSize = const Size(750, 1624);
      addTearDown(tester.view.reset);
      final library = _PhotoLibrary();
      final messenger = tester.binding.defaultBinaryMessenger;
      const gallery = MethodChannel('com.fluttercandies/photo_manager');
      const media = MethodChannel('live_photo_kit/media');
      messenger.setMockMethodCallHandler(gallery, library.call);
      messenger.setMockMethodCallHandler(
          media,
          (call) async => call.method == 'readLocalAlbumGridThumbnail'
              ? await library.call(const MethodCall('getThumb'))
              : null);
      addTearDown(() {
        messenger.setMockMethodCallHandler(gallery, null);
        messenger.setMockMethodCallHandler(media, null);
      });
      await tester.pumpWidget(const MaterialApp(home: Scaffold()));
      final context = tester.element(find.byType(Scaffold));
      final bridge = _Bridge();
      final result = bridge.withEditDirectory(Directory.systemTemp,
          () => bridge.pick(context, const [], maxAssets: limit),
          options: const PhotoPickerOptions(
              photoWallAlbum: true, embeddedInHostRoute: true));
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 1));
      await tester.pumpAndSettle();

      Finder cell(int index) => find.byKey(ValueKey(library.id(index)));
      Finder check(int index) =>
          find.byKey(ValueKey('album-select-${library.id(index)}'));
      Finder tile(int index) => find.ancestor(
          of: cell(index), matching: find.byType(PhotoWallGridTile));
      bool selected(int index) =>
          tester.widget<PhotoWallSelectionMark>(check(index)).selected;
      for (var i = 0; i < limit; i++) {
        await tester.tap(check(i));
        if (i == limit - 1) {
          // A second tap can reach the old controls before the next frame.
          await tester.tap(check(3));
          await tester.tap(cell(3));
        }
        await tester.pumpAndSettle();
      }
      expect(find.byType(PageView), findsNothing);
      expect(selected(0), isTrue);
      final other = tester.getCenter(cell(3));
      final corner = tester.getCenter(check(3));
      await tester.tapAt(other);
      await tester.pumpAndSettle();
      expect(find.byType(PageView), findsNothing);
      await tester.tapAt(corner);
      // The parent picker also recognizes a drag across multiple items.
      final gesture = await tester.startGesture(other);
      await tester.pump(const Duration(seconds: 1));
      await gesture.moveTo(tester.getCenter(cell(0)));
      await tester.pump();
      await gesture.moveTo(other);
      await gesture.up();
      await tester.pumpAndSettle();
      final start = tester.getCenter(cell(2));
      final horizontal = await tester.startGesture(start);
      await horizontal.moveBy(const Offset(-30, 0));
      await horizontal.moveTo(tester.getCenter(cell(0)));
      await horizontal.moveTo(start);
      await horizontal.up();
      await tester.pumpAndSettle();
      expect(find.textContaining('最多选择'), findsNothing);
      expect(find.text('上传（$limit）'), findsOneWidget);
      expect(selected(3), isFalse);
      expect(tester.widget<PhotoWallGridTile>(tile(3)).disabled, isTrue);
      final semantic = tester.getSemantics(tile(3)).getSemanticsData();
      expect(semantic.hasAction(ui.SemanticsAction.tap), isFalse);
      expect(semantic.hasAction(ui.SemanticsAction.longPress), isFalse);
      expect(tester.widget<PhotoWallGridTile>(tile(0)).disabled, isFalse);
      await tester.tap(cell(0));
      await tester.pumpAndSettle();
      expect(find.byType(PageView), findsOneWidget);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      await tester.tap(check(0));
      await tester.pumpAndSettle();
      expect(tester.widget<PhotoWallGridTile>(tile(3)).disabled, isFalse);
      await tester.tap(cell(3));
      await tester.pumpAndSettle();
      expect(find.byType(PageView), findsOneWidget);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      await tester.tap(check(3));
      await tester.pumpAndSettle();
      expect(selected(3), isTrue);
      expect(selected(0), isFalse);
      await tester.tap(find.byKey(const Key('album-confirm')));
      await tester.pumpAndSettle();
      expect((await result)!.map((a) => a.id),
          [if (limit > 1) library.id(1), library.id(3)]);
    },
        variant: const TargetPlatformVariant(
            {TargetPlatform.android, TargetPlatform.iOS}));
  }

  testWidgets('ESS photo album shows three columns and submits in tap order',
      (tester) async {
    tester.view.devicePixelRatio = 2;
    tester.view.physicalSize = const Size(750, 1624);
    addTearDown(tester.view.reset);
    final library = _PhotoLibrary();
    final messenger = tester.binding.defaultBinaryMessenger;
    const gallery = MethodChannel('com.fluttercandies/photo_manager');
    const media = MethodChannel('live_photo_kit/media');
    messenger.setMockMethodCallHandler(gallery, library.call);
    messenger.setMockMethodCallHandler(media, (call) async {
      if (call.method == 'hasMotionBadge') {
        return call.arguments['assetId'] == library.id(3);
      }
      if (call.method == 'readLocalAlbumGridThumbnail') {
        return await library.call(const MethodCall('getThumb'));
      }
      return null;
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(gallery, null);
      messenger.setMockMethodCallHandler(media, null);
    });

    const home = Key('test-home');
    await tester.pumpWidget(const MaterialApp(home: Scaffold(key: home)));
    final context = tester.element(find.byKey(home));
    final bridge = _Bridge();
    final toasts = <String>[];
    final options = parseEssPickerOptions({
      'mediaTypes': ['photo'],
      'allowLivePhoto': true,
      'allowEditing': true,
    },
        embeddedInHostRoute: true,
        showUploadFailureToast: toasts.add,
        uploadIndicatorBuilder: (_) => const Text('host spinner'))!;
    var attempts = 0;
    final result = bridge.withEditDirectory(
        Directory.systemTemp,
        () => bridge.pick(context, const [], maxAssets: 4,
                onConfirm: (items) async {
              attempts++;
              if (attempts == 2) throw const PhotoUploadFailed();
              if (attempts > 2) return;
              final progress = bridge.preparation
                ..begin(items.length, uploading: true);
              try {
                await progress.whenCancelled;
                throw const PhotoPreparationCancelled();
              } finally {
                progress.finish();
              }
            }),
        options: options);
    await tester.pumpAndSettle();

    // First-frame grouping releases thumbnail controls when its deadline expires.
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();

    Finder cell(int index) => find.byKey(ValueKey(library.id(index)));
    Finder check(int index) =>
        find.byKey(ValueKey('album-select-${library.id(index)}'));
    final newest = tester.getCenter(cell(0));
    final rows = <int, Set<int>>{};
    for (var i = 0; i < 8; i++) {
      final center = tester.getCenter(cell(i));
      rows.putIfAbsent(center.dy.round(), () => {}).add(center.dx.round());
    }
    expect(rows.values.map((columns) => columns.length),
        unorderedEquals([3, 3, 2]));
    expect(find.text('选择图片'), findsOneWidget);
    expect(find.text('编辑'), findsNothing);
    expect(find.text('上传'), findsOneWidget);
    expect(find.text('预览'), findsOneWidget);
    final preview = find.byKey(const Key('album-preview'));
    final upload = find.byKey(const Key('album-confirm'));
    expect(tester.widget<ButtonStyleButton>(preview).onPressed, isNull);
    expect(tester.widget<ButtonStyleButton>(upload).onPressed, isNull);
    final live = find.byType(PhotoWallLiveMark);
    expect(live, findsOneWidget);
    final liveIcon =
        find.descendant(of: live, matching: find.byType(CustomPaint));
    final liveBounds = tester.getRect(cell(3));
    final iconBounds = tester.getRect(liveIcon);
    expect(liveBounds.contains(iconBounds.topLeft), isTrue);
    expect(iconBounds.right, lessThan(liveBounds.center.dx));
    expect(iconBounds.bottom, lessThan(liveBounds.center.dy));
    BoxDecoration markDecoration(int index) => tester
        .widget<Container>(
            find.descendant(of: check(index), matching: find.byType(Container)))
        .decoration! as BoxDecoration;
    expect(tester.widget<PhotoWallSelectionMark>(check(3)).selected, isFalse);
    expect(markDecoration(3).shape, BoxShape.circle);
    expect((markDecoration(3).border! as Border).top.color,
        const Color(0xccffffff));
    expect(markDecoration(3).color, const Color(0x38000000));
    expect(tester.getCenter(check(0)).dx, greaterThan(newest.dx));
    expect(tester.getCenter(check(0)).dy, greaterThan(newest.dy));

    await tester.tap(check(3));
    await tester.pumpAndSettle();
    await tester.tap(check(1));
    await tester.pumpAndSettle();
    expect(find.text('上传（2）'), findsOneWidget);
    for (final index in [3, 1]) {
      expect(
          tester.widget<PhotoWallSelectionMark>(check(index)).selected, isTrue);
      expect(PhotoWallAlbumStyle.accent, const Color(0xff26d0d4));
      expect(markDecoration(index).color, PhotoWallAlbumStyle.accent);
      final checkIcon =
          find.descendant(of: check(index), matching: find.byType(CustomPaint));
      expect(
          checkIcon,
          paints
            ..rrect(color: Colors.white)
            ..rrect(color: Colors.white));
    }
    expect(find.text('1'), findsNothing);
    expect(find.text('2'), findsNothing);

    await tester.tap(find.text('预览'));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('preview-edit')), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    await tester.tap(find.text('上传（2）'));
    await tester.pumpAndSettle();
    final card = find.byKey(const Key('picker-upload-card'));
    final bounds = tester.getRect(card);
    expect(bounds.width, 281);
    expect(bounds.height, closeTo(190, .01));
    expect(bounds.center.dx, 187.5);
    expect(bounds.top, closeTo(250, 2));
    expect(find.text('正在上传'), findsOneWidget);
    expect(find.text('host spinner'), findsNothing);
    expect(find.text('0/2'), findsOneWidget);
    final bar = find.descendant(
        of: card, matching: find.byType(LinearProgressIndicator));
    expect(tester.getSize(bar), const Size(233, 12));
    expect(tester.getTopLeft(bar).dx, bounds.left + 24);
    expect(tester.getTopLeft(bar).dy, closeTo(bounds.top + 104, .01));
    expect(tester.widget<LinearProgressIndicator>(bar).value, 0);
    bridge.preparation.reportUpload(completed: 1);
    await tester.pump();
    expect(find.text('1/2'), findsOneWidget);
    expect(tester.widget<LinearProgressIndicator>(bar).value, .5);
    await tester.tapAt(const Offset(32, 90));
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(tester.getRect(card), bounds);
    final cancel = find.byKey(const Key('picker-cancel-upload'));
    expect(tester.getSize(cancel), const Size(281, 50));
    await tester.tapAt(tester.getTopLeft(cancel) + const Offset(24, 25));
    await tester.pumpAndSettle();
    expect(card, findsNothing);
    expect(toasts, isEmpty);
    await tester.tap(find.text('上传（2）'));
    await tester.pumpAndSettle();
    expect(toasts, ['上传失败，请重试']);
    expect(find.textContaining('上传失败'), findsNothing);
    await tester.tap(find.text('上传（2）'));
    await tester.pumpAndSettle();
    expect(attempts, 3);
    expect((await result)!.map((asset) => asset.id),
        [library.id(3), library.id(1)]);
  },
      variant: const TargetPlatformVariant(
          {TargetPlatform.android, TargetPlatform.iOS}));
}
