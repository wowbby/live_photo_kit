import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_photo_kit/src/api/photo_picker_options.dart';
import 'package:live_photo_kit/src/api/video_asset_picker.dart';
import 'package:live_photo_kit/src/ui/first_album_grid.dart';
import 'package:wechat_assets_picker/wechat_assets_picker.dart';

import 'support/mock_grid_library.dart';

void main() {
  for (final video in [false, true]) {
    testWidgets(
        'Android ${video ? "video" : "photo"} grid reads a physical-pixel cover for its real cell',
        (tester) async {
      tester.view.devicePixelRatio = 3;
      tester.view.physicalSize = const Size(1170, 2340);
      addTearDown(tester.view.reset);
      final lib = TestPhotoLibrary(84, video);
      const channel = MethodChannel('com.fluttercandies/photo_manager');
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, lib.call);
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      const home = Key('home');
      await tester.pumpWidget(const MaterialApp(home: Scaffold(key: home)));
      final context = tester.element(find.byKey(home));
      final bridge = TestAlbumBridge();
      final Future<Object?> result = video
          ? selectVideoReference(context,
              embeddedInHostRoute: true,
              delegate: const VideoAlbumDelegate(true, usePlatformPlayer: true),
              validate: (_) async => null)
          : bridge.withEditDirectory(Directory.systemTemp,
              () => bridge.pick(context, const [], maxAssets: 2),
              options: const PhotoPickerOptions(embeddedInHostRoute: true));
      await tester.pumpAndSettle();
      final picker = tester
          .widget<AssetPicker>(find.byWidgetPredicate((w) => w is AssetPicker));
      final grid = picker.builder as DefaultAssetPickerBuilderDelegate;
      final newest = tester.getCenter(find.byKey(ValueKey(lib.id(0))));
      final neighbor = tester.getCenter(find.byKey(ValueKey(lib.id(1))));
      final previousRow = tester.getCenter(find.byKey(ValueKey(lib.id(4))));
      expect(newest.dx, greaterThan(neighbor.dx));
      expect(newest.dy, greaterThan(previousRow.dy));
      expect(newest.dy, greaterThan(550));
      expect(grid.gridScrollController.position.pixels, 0);
      expect(grid.gridThumbnailSize, const ThumbnailSize.square(320));
      final tiles = tester.widgetList<AssetEntityGridItemBuilder>(
          find.byType(AssetEntityGridItemBuilder));
      expect(tiles, isNotEmpty);
      expect(
          tiles.every(
              (tile) => tile.image.thumbnailSize == grid.gridThumbnailSize),
          isTrue);
      if (!video) {
        final keys = tester
            .widgetList<FirstAlbumBadge>(find.byType(FirstAlbumBadge))
            .map((badge) => badge.thumbnailKey as AssetEntityImageProvider);
        expect(keys, isNotEmpty);
        expect(keys.every((key) => key.thumbnailSize == grid.gridThumbnailSize),
            isTrue);
      }
      tester.view.physicalSize = const Size(1920, 1200);
      await tester.pumpAndSettle();
      expect(grid.gridThumbnailSize, const ThumbnailSize.square(512));
      final resized = tester.widgetList<AssetEntityGridItemBuilder>(
          find.byType(AssetEntityGridItemBuilder));
      expect(resized, isNotEmpty);
      expect(
          resized.every(
              (tile) => tile.image.thumbnailSize == grid.gridThumbnailSize),
          isTrue);
      Navigator.of(context).pop();
      await tester.pumpAndSettle();
      await result;
    }, variant: TargetPlatformVariant.only(TargetPlatform.android));
  }
}
