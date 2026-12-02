import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_photo_kit/src/api/photo_picker_options.dart';
import 'package:live_photo_kit/src/api/video_asset_picker.dart';
import 'package:live_photo_kit/src/ui/photo_preview_screen.dart';
import 'package:wechat_assets_picker/wechat_assets_picker.dart';

import 'support/mock_grid_library.dart';

void main() {
  for (final video in [false, true]) {
    for (final count in [5, 84]) {
      testWidgets(
          'embedded ${video ? "videos" : "photos"} in a $count-item album keep their existing positions and preview the tapped asset',
          (tester) async {
        await tester.binding.setSurfaceSize(const Size(390, 780));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        final lib = TestPhotoLibrary(count, video);
        const channel = MethodChannel('com.fluttercandies/photo_manager');
        final messenger = tester.binding.defaultBinaryMessenger;
        const gridChannel = MethodChannel('live_photo_kit/media');
        messenger.setMockMethodCallHandler(gridChannel, (call) async {
          if (call.method != 'readLocalAlbumGridThumbnail') return null;
          lib.reads.add(call.arguments['assetId'] as String);
          return base64Decode('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwC'
              'AAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=');
        });
        addTearDown(
            () => messenger.setMockMethodCallHandler(gridChannel, null));
        messenger.setMockMethodCallHandler(channel, lib.call);
        addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
        const home = Key('home');
        await tester.pumpWidget(const MaterialApp(home: Scaffold(key: home)));
        final ctx = tester.element(find.byKey(home));
        final bridge = TestAlbumBridge();
        final Future<String?> result = video
            ? selectVideoReference(ctx,
                embeddedInHostRoute: true, validate: (_) async => null)
            : bridge
                .withEditDirectory(Directory.systemTemp,
                    () => bridge.pick(ctx, const [], maxAssets: 2),
                    options:
                        const PhotoPickerOptions(embeddedInHostRoute: true))
                .then((p) => p?.single.id);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));
        await tester.pumpAndSettle();
        Finder tile(int index) => find.byKey(ValueKey(lib.id(index)));
        Offset center(int index) => tester.getCenter(tile(index));
        expect(center(0).dy, center(3).dy);
        if (count > 80) {
          expect(center(0).dx, greaterThan(center(1).dx));
          expect(center(0).dy, greaterThan(center(4).dy));
          expect(center(0).dy, greaterThan(560));
        } else {
          expect(center(0).dx, lessThan(center(1).dx));
          expect(center(3).dy, lessThan(center(4).dy));
          expect(center(0).dy, lessThan(195));
        }
        expect(lib.reads.take(4), [for (int i = 0; i < 4; i++) lib.id(i)]);
        final picker = tester.widget<AssetPicker>(
            find.byWidgetPredicate((w) => w is AssetPicker));
        final grid = picker.builder as DefaultAssetPickerBuilderDelegate;
        if (count > 80) {
          expect(grid.gridScrollController.position.pixels, 0);
          grid.gridScrollController
              .jumpTo(grid.gridScrollController.position.minScrollExtent);
          await tester.pumpAndSettle();
          expect(lib.pages, contains(1));
          grid.gridScrollController
              .jumpTo(grid.gridScrollController.position.minScrollExtent);
          await tester.pumpAndSettle();
        }
        await tester.pump(const Duration(milliseconds: 320));
        await tester.pumpAndSettle();
        final target = count - 1;
        await tester.tapAt(center(target));
        await tester.pumpAndSettle();
        if (video) {
          await tester.tap(
              find.byKey(ValueKey('video-preview-select-${lib.id(target)}')));
          await tester.pumpAndSettle();
          await tester.tap(find.byWidgetPredicate(
              (w) => w is MaterialButton && w.onPressed != null));
        } else {
          final preview = tester
              .widget<PhotoPreviewScreen>(find.byType(PhotoPreviewScreen));
          expect(preview.assets[preview.initialIndex].id, lib.id(target));
          expect(preview.assets.first.id, lib.id(0));
          await tester.tap(find.byKey(const Key('preview-selection-done')));
        }
        await tester.pumpAndSettle();
        expect(await result, lib.id(target));
      }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));
    }
  }
}
