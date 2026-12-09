import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_photo_kit/ess_preview_upload.dart'
    show PhotoWallAlbumPlaceholder;
import 'package:live_photo_kit/src/api/photo_picker_options.dart';
import 'package:live_photo_kit/src/ui/album_first_presentation.dart';
import 'package:live_photo_kit/src/ui/photo_wall_album_style.dart'
    show PhotoWallAlbumStyle;
import 'package:wechat_assets_picker/wechat_assets_picker.dart';

import 'support/mock_grid_library.dart';

void main() {
  const photoManager = MethodChannel('com.fluttercandies/photo_manager');
  const media = MethodChannel('live_photo_kit/media');
  const home = Key('home');
  final placeholders = find.byKey(const Key('photo-wall-loading-grid'));

  testWidgets(
      'the host first frame lines up with the album before any media is read',
      (tester) async {
    tester.view.devicePixelRatio = 2;
    tester.view.physicalSize = const Size(780, 1688);
    tester.view.padding = const FakeViewPadding(top: 88, bottom: 68);
    addTearDown(tester.view.reset);
    final albums = Completer<void>();
    final library = TestPhotoLibrary(0, false);
    final reads = <String>[];
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(photoManager, (call) async {
      reads.add(call.method);
      if (call.method == 'getAssetPathList') await albums.future;
      return library.call(call);
    });
    addTearDown(() => messenger.setMockMethodCallHandler(photoManager, null));
    var backs = 0;
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            key: home,
            body: PhotoWallAlbumPlaceholder(onBack: () => backs++))));
    final cells =
        find.descendant(of: placeholders, matching: find.byType(DecoratedBox));
    final first = tester.getRect(cells.first);
    final title = tester.getCenter(find.text('选择图片'));
    final upload = find.byKey(const Key('album-confirm'));
    final button = tester.getRect(upload);
    expect(first.top, 44 + kToolbarHeight);
    expect(tester.widget<FilledButton>(upload).onPressed, isNull);
    expect(
        tester
            .widget<OutlinedButton>(find.byKey(const Key('album-preview')))
            .onPressed,
        isNull);
    await tester.tap(find.byIcon(Icons.arrow_back_ios_new_rounded));
    expect(backs, 1);
    expect(reads, isEmpty);
    final ctx = tester.element(find.byKey(home));
    final bridge = TestAlbumBridge();
    final pick = bridge.withEditDirectory(
        Directory.systemTemp, () => bridge.pick(ctx, const []),
        options: const PhotoPickerOptions(
            embeddedInHostRoute: true, photoWallAlbum: true));
    await tester.pump();
    await tester.pump();
    expect(find.byType(PhotoWallAlbumPlaceholder), findsNothing);
    expect(tester.getRect(cells.first), first);
    expect(tester.getCenter(find.text('选择图片')), title);
    expect(tester.getRect(upload), button);
    albums.complete();
    await tester.pumpAndSettle();
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    await pick;
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  Future<Future<void> Function()> open(
      WidgetTester tester, Future<dynamic> Function(MethodCall) handler) async {
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(photoManager, handler);
    addTearDown(() => messenger.setMockMethodCallHandler(photoManager, null));
    await tester.pumpWidget(const MaterialApp(home: Scaffold(key: home)));
    final context = tester.element(find.byKey(home));
    final bridge = TestAlbumBridge();
    final pick = bridge.withEditDirectory(
        Directory.systemTemp, () => bridge.pick(context, const []),
        options: const PhotoPickerOptions(
            embeddedInHostRoute: true, photoWallAlbum: true));
    await tester.pump();
    await tester.pump();
    return () async {
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      await pick;
    };
  }

  testWidgets(
      'the photo wall keeps a visible three-column grid through the first decode',
      (tester) async {
    final library = TestPhotoLibrary(6, false);
    final albums = Completer<void>();
    final count = Completer<void>();
    final thumbnails = Completer<void>();
    final requests = <String>[];
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(media, (call) async {
      if (call.method != 'readLocalAlbumGridThumbnail') return null;
      requests.add(call.arguments['assetId'] as String);
      await thumbnails.future;
      return library.call(const MethodCall('getThumb'));
    });
    addTearDown(() => messenger.setMockMethodCallHandler(media, null));
    final close = await open(tester, (call) async {
      if (call.method == 'getAssetPathList') await albums.future;
      if (call.method == 'getAssetCountFromPath') await count.future;
      return library.call(call);
    });
    expect(placeholders, findsOneWidget);
    final cells =
        find.descendant(of: placeholders, matching: find.byType(DecoratedBox));
    final first = tester.getRect(cells.at(0));
    final placeholderColor =
        (tester.widget<DecoratedBox>(cells.first).decoration as BoxDecoration)
            .color;
    expect(placeholderColor, isNot(PhotoWallAlbumStyle.background));
    final third = tester.getRect(cells.at(2));
    final fourth = tester.getRect(cells.at(3));
    expect(first.width, first.height);
    expect(third.top, first.top);
    expect(fourth.top, first.bottom + PhotoWallAlbumStyle.gridSpacing);
    expect(requests, isEmpty);
    expect(find.byKey(const Key('album-confirm')), findsOneWidget);

    albums.complete();
    for (var frame = 0; frame < 12 && library.pages.isEmpty; frame++) {
      await tester.pump(const Duration(milliseconds: 1));
    }
    await tester.pump();
    expect(library.pages, isNotEmpty);
    expect(placeholders, findsOneWidget);
    expect(tester.getRect(cells.first), first);
    expect(find.byKey(const Key('album-confirm')), findsOneWidget);
    count.complete();
    for (var frame = 0; frame < 12 && requests.isEmpty; frame++) {
      await tester.pump(const Duration(milliseconds: 1));
    }
    expect(placeholders, findsNothing);
    expect(requests.toSet(), {for (var i = 0; i < 6; i++) library.id(i)});
    expect(requests, hasLength(6));
    final cell = find.byKey(ValueKey('first-cell-${library.id(0)}'));
    expect(
        tester.widget<AlbumFirstCell>(cell).placeholderColor, placeholderColor);
    expect(tester.getRect(cell), first);
    thumbnails.complete();
    await tester.pumpAndSettle(const Duration(milliseconds: 10));
    await close();
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets('an empty limited library stops showing loading slots',
      (tester) async {
    final albums = Completer<void>();
    final close = await open(tester, (call) async {
      if (call.method == 'requestPermissionExtend') {
        return PermissionState.limited.index;
      }
      if (call.method == 'getAssetPathList') {
        await albums.future;
        return {'data': []};
      }
      return null;
    });
    expect(placeholders, findsOneWidget);
    albums.complete();
    await tester.pumpAndSettle();
    expect(placeholders, findsNothing);
    expect(find.byIcon(Icons.photo_library_outlined), findsOneWidget);
    expect(find.byKey(const Key('album-confirm')), findsOneWidget);
    await close();
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets('denied photo access does not populate a loading grid',
      (tester) async {
    final calls = <String>[];
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(photoManager, (call) async {
      calls.add(call.method);
      return PermissionState.denied.index;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(photoManager, null));
    await tester.pumpWidget(const MaterialApp(home: Scaffold(key: home)));
    final bridge = TestAlbumBridge();
    final context = tester.element(find.byKey(home));
    await expectLater(
        bridge.withEditDirectory(
            Directory.systemTemp, () => bridge.pick(context, const []),
            options: const PhotoPickerOptions(
                embeddedInHostRoute: true, photoWallAlbum: true)),
        throwsA(isA<PlatformException>()
            .having((e) => e.code, 'code', 'permission_denied')));
    expect(placeholders, findsNothing);
    expect(calls, ['requestPermissionExtend']);
  });
}
