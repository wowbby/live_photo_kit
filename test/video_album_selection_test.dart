import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_photo_kit/src/api/android_album_picker.dart';
import 'package:live_photo_kit/src/api/video_asset_picker.dart';
import 'package:live_photo_kit/src/ui/first_album_grid.dart';
import 'package:live_photo_kit/src/ui/media_style.dart';
import 'package:live_photo_kit/src/ui/video_reference_preview.dart';
import 'package:wechat_assets_picker/wechat_assets_picker.dart';

void main() {
  testWidgets('the single-video gallery keeps selection separate from preview',
      (tester) async {
    const photoManager = MethodChannel('com.fluttercandies/photo_manager');
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(photoManager, (call) async {
      switch (call.method) {
        case 'requestPermissionExtend':
          return PermissionState.authorized.index;
        case 'getAssetPathList':
          return {
            'data': [
              {'id': 'all', 'name': 'Videos', 'isAll': true, 'assetCount': 2}
            ]
          };
        case 'getAssetCountFromPath':
          return 2;
        case 'getAssetListPaged':
        case 'getAssetListRange':
          return {
            'data': [
              for (final id in ['allowed', 'long'])
                {
                  'id': id,
                  'type': 2,
                  'width': 1,
                  'height': 1,
                  'duration': id == 'allowed' ? 7 : 90
                }
            ]
          };
        case 'isLocallyAvailable':
          return true;
        case 'getThumb':
          return base64Decode('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwC'
              'AAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=');
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(photoManager, null));
    const home = Key('host');
    await tester.pumpWidget(const MaterialApp(home: Scaffold(key: home)));
    final seen = <String>[];
    final picked = selectVideoReference(tester.element(find.byKey(home)),
        embeddedInHostRoute: true, validate: (id) async {
      seen.add(id);
      return id == 'allowed' ? null : '超过时长';
    });
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pumpAndSettle();
    final allowed = find.byKey(const ValueKey('video-select-allowed'));
    final long = find.byKey(const ValueKey('video-select-long'));
    for (var frame = 0;
        frame < 30 && long.hitTestable().evaluate().isEmpty;
        frame++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(long.hitTestable(), findsOneWidget);
    int? order(Finder corner) =>
        tester.widget<MediaSelectionCorner>(corner).order;
    int? shade(String id) => tester
        .widget<MediaSelectionBackdrop>(find.descendant(
            of: find.byKey(ValueKey('video-preview-$id')),
            matching: find.byType(MediaSelectionBackdrop)))
        .order;
    final confirm = find.byType(MaterialButton);
    final disabledGrid = tester.widget<MaterialButton>(confirm);
    expect(disabledGrid.onPressed, isNull);
    final disabledBackground = Theme.of(tester.element(confirm)).splashColor;
    expect(disabledGrid.disabledColor, disabledBackground);
    final label = find.descendant(of: confirm, matching: find.byType(RichText));
    Color? labelColor() => tester.widget<RichText>(label).text.style?.color;
    expect(labelColor(), MediaStyle.theme.textTheme.bodySmall?.color);
    void expectActiveConfirm() {
      final button = tester.widget<MaterialButton>(confirm);
      expect(button.onPressed, isNotNull);
      expect(button.color, const Color(0xff02c160));
      expect(labelColor(), Colors.white);
    }

    expect(order(allowed), isNull);
    expect(shade('allowed'), isNull);
    await tester.tap(long);
    await tester.pump();
    expect(find.text('超过时长'), findsOneWidget);
    expect(order(long), isNull);
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    await tester.tap(allowed);
    await tester.pump();
    expect(order(allowed), 1);
    expect(shade('allowed'), 1);
    expectActiveConfirm();
    expect(order(long), isNull);

    final allowedTile = find.byKey(const ValueKey('video-preview-allowed'));
    await tester.tapAt(tester.getCenter(allowedTile));
    await tester.pumpAndSettle();
    expect(find.byType(VideoReferencePreview), findsOneWidget);
    final check = find.byKey(const ValueKey('video-preview-select-allowed'));
    bool viewerChecked() => tester
        .widget<MediaGridCheck>(
            find.descendant(of: check, matching: find.byType(MediaGridCheck)))
        .checked;
    expect(viewerChecked(), isTrue);
    await tester.tap(check);
    await tester.pump();
    expect(viewerChecked(), isFalse);
    final disabledViewer = tester.widget<MaterialButton>(confirm);
    expect(disabledViewer.onPressed, isNull);
    expect(disabledViewer.disabledColor, disabledBackground);
    expect(labelColor(), MediaStyle.theme.textTheme.bodyLarge?.color);
    await tester.tap(check);
    await tester.pump();
    expect(viewerChecked(), isTrue);

    expect(confirm, findsOneWidget);
    expectActiveConfirm();
    await tester.tap(confirm);
    await tester.pumpAndSettle();
    expect(await picked, 'allowed');
    expect(seen, ['long', 'allowed', 'allowed']);
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));
  for (final embedded in [true, false]) {
    testWidgets(
        'Android host routes and grids share the embedded presentation ($embedded)',
        (tester) async {
      const channel = MethodChannel('com.fluttercandies/photo_manager');
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'requestPermissionExtend') {
          return PermissionState.authorized.index;
        }
        if (call.method == 'getAssetPathList') return {'data': []};
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      const home = Key('host');
      await tester.pumpWidget(const MaterialApp(home: Scaffold(key: home)));
      final result = pickAndroidVideoAssetId(tester.element(find.byKey(home)),
          embeddedInHostRoute: embedded, validate: (_) async => null);
      await tester.pump();
      await tester.pumpAndSettle();
      final picker = find.byWidgetPredicate((w) => w is AssetPicker);
      final context = tester.element(picker);
      final grid = (tester.widget<AssetPicker>(picker).builder
          as DefaultAssetPickerBuilderDelegate);
      expect(ModalRoute.of(context)!.transitionDuration,
          embedded ? Duration.zero : const Duration(milliseconds: 250));
      expect(grid.switchingPathDuration,
          embedded ? Duration.zero : const Duration(milliseconds: 300));
      expect((grid as EmbeddedAlbumGridPresentation).embeddedAlbum, embedded);
      expect(grid.effectiveShouldRevertGrid(context), embedded);
      Navigator.of(context).pop();
      await tester.pumpAndSettle();
      expect(await result, isNull);
    }, variant: TargetPlatformVariant.only(TargetPlatform.android));
  }
}
