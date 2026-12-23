import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_photo_kit/src/api/photo_picker.dart'
    show PhotoKitErrorCode, PhotoKitException, PhotoUploadFailed;
import 'package:live_photo_kit/src/api/photo_picker_options.dart';
import 'package:live_photo_kit/src/media/media_bridge.dart';
import 'package:live_photo_kit/src/media/photo_preparation.dart';
import 'package:live_photo_kit/src/ui/media_style.dart';
import 'package:wechat_assets_picker/wechat_assets_picker.dart';

class _IosBridge extends MediaBridge {
  @override
  String get platform => 'ios';
}

class _Album {
  final bridge = _IosBridge();
  final read = Completer<void>();
  late final Future<List<SelectedAsset>?> result;
  int confirmations = 0;

  Future<void> open(WidgetTester tester,
      {String completionLabel = '完成',
      bool uploading = false,
      int photoCount = 1,
      bool usePhotoWallGrid = false}) async {
    const channel = MethodChannel('com.fluttercandies/photo_manager');
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      switch (call.method) {
        case 'requestPermissionExtend':
          return PermissionState.authorized.index;
        case 'getAssetPathList':
          return {
            'data': [
              {
                'id': 'all',
                'name': 'Album',
                'isAll': true,
                'assetCount': photoCount
              }
            ]
          };
        case 'isLocallyAvailable':
          return true;
        case 'getAssetCountFromPath':
          return photoCount;
        case 'getAssetListPaged':
        case 'getAssetListRange':
          return {
            'data': [
              for (var i = 0; i < photoCount; i++)
                {
                  'id': i == 0 ? 'photo' : 'photo-$i',
                  'type': 1,
                  'width': 1,
                  'height': 1
                }
            ]
          };
        case 'getThumb':
          return base64Decode('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwC'
              'AAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=');
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    const home = Key('host');
    await tester.pumpWidget(const MaterialApp(home: Scaffold(key: home)));
    final context = tester.element(find.byKey(home));
    result = bridge.withEditDirectory(
        Directory.systemTemp,
        () => bridge.pick(context, const [],
                maxAssets: 1,
                completionLabel: completionLabel, onConfirm: (selection) async {
              confirmations++;
              bridge.preparation.begin(selection.length, uploading: uploading);
              try {
                await bridge.preparation.waitForRead(read.future);
              } finally {
                bridge.preparation.finish();
              }
            }),
        options: PhotoPickerOptions(
            usePhotoWallGrid: usePhotoWallGrid,
            currentAlbumImages: true,
            embeddedInHostRoute: true));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    final check = find.byKey(const Key('album-select-photo')).hitTestable();
    for (var frame = 0; frame < 30 && check.evaluate().isEmpty; frame++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(check, findsOneWidget);
    final disabled = tester.widget<FilledButton>(complete);
    expect(disabled.onPressed, isNull);
    expect(disabled.style!.backgroundColor!.resolve({WidgetState.disabled}),
        const Color(0xff303839));
    expect(disabled.style!.foregroundColor!.resolve({WidgetState.disabled}),
        const Color(0xffb5c1bf));
    await tester.tap(check);
    await tester.pump();
    final enabled = tester.widget<FilledButton>(complete);
    expect(enabled.onPressed, isNotNull);
    expect(
        enabled.style!.backgroundColor!.resolve({}), const Color(0xff13bdc0));
    expect(enabled.style!.foregroundColor!.resolve({}), Colors.white);
  }
}

Finder get complete => find.byKey(const Key('album-complete'));
Finder get progress => find.textContaining('正在准备');
Finder get spinner => find.byKey(const Key('picker-confirm-spinner'));
Finder get cancel => find.byKey(const Key('picker-cancel-confirmation'));

void main() {
  final photoWall = ValueVariant<bool>({false, true});
  testWidgets('upload remains cancellable in short landscape with large text',
      (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(520, 180);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final measured = GlobalKey();
    final preparation = PhotoPreparation()..begin(1, uploading: true);
    await tester.pumpWidget(MaterialApp(home: Builder(builder: (context) {
      return MediaQuery(
          data: MediaQuery.of(context).copyWith(
            padding: const EdgeInsets.only(left: 40, bottom: 16),
            textScaler: const TextScaler.linear(2.0),
          ),
          child: UploadConfirmationLayer(
            photoWall: photoWall.currentValue!,
            cardBoundsKey: measured,
            ownsConfirmation: true,
            progress: preparation,
            onCancel: preparation.cancel,
            child: const Scaffold(),
          ));
    })));
    final control = find.byKey(const Key('picker-cancel-upload'));
    await tester.ensureVisible(control);
    await tester.pump();
    expect(control.hitTestable(), findsOneWidget);
    expect(tester.getRect(find.byKey(measured)),
        tester.getRect(find.byKey(const Key('picker-upload-card'))));
    await tester.tap(control);
    expect(preparation.isCancelled, isTrue);
    expect(tester.takeException(), isNull);
  }, variant: photoWall);

  testWidgets(
      'upload leaves the selected tile in place across progress, back and retry',
      (tester) async {
    tester.view.padding = const FakeViewPadding(top: 47, bottom: 21);
    addTearDown(tester.view.resetPadding);
    final album = _Album();
    await album.open(tester, uploading: true);
    final originalSpot = tester.getCenter(complete);
    await tester.tap(complete);
    await tester.pump();
    expect(find.text('正在上传…'), findsOneWidget);
    final screen =
        Offset.zero & (tester.view.physicalSize / tester.view.devicePixelRatio);
    expect(
        tester.getRect(find.byKey(const Key('picker-upload-overlay'))), screen);
    expect(tester.getCenter(find.byKey(const Key('picker-upload-card'))),
        screen.center);
    // A tap on the obscured toolbar or bottom selection controls stays in this attempt.
    await tester.tapAt(screen.topLeft + const Offset(24, 56));
    await tester.tapAt(screen.bottomRight - const Offset(32, 32));
    await tester.pump();
    expect(find.text('取消上传'), findsOneWidget);
    expect(find.textContaining('正在准备'), findsNothing);
    expect(find.text('取消上传'), findsOneWidget);
    album.bridge.preparation.reportUpload(completed: 0, percent: 83);
    await tester.pump();
    expect(find.text('正在上传… 83%'), findsOneWidget);
    album.bridge.preparation.reportUpload(completed: 0, percent: 5);
    await tester.pump();
    expect(find.text('正在上传… 5%'), findsOneWidget);
    await tester.tapAt(originalSpot);
    await tester.binding.handlePopRoute();
    await tester.pump();
    expect(album.confirmations, 1);
    expect(find.text('取消上传'), findsOneWidget);
    await tester.tap(find.text('取消上传'));
    await tester.pumpAndSettle();
    expect(complete, findsOneWidget);
    expect(tester.widget<FilledButton>(complete).onPressed, isNotNull);
    album.read.complete();
    await tester.tap(complete);
    await tester.pumpAndSettle();
    expect((await album.result)!.single.id, 'photo');
    expect(album.confirmations, 2);
  },
      variant:
          TargetPlatformVariant({TargetPlatform.iOS, TargetPlatform.android}));

  testWidgets(
      'failed upload shows one centered toast and keeps the checked tile',
      (tester) async {
    final album = _Album();
    await album.open(tester, uploading: true);
    await tester.tap(complete);
    await tester.pump();
    album.read.completeError(const PhotoUploadFailed());
    await tester.pumpAndSettle();
    final toast = find.text('上传失败，请重试');
    expect(toast, findsOneWidget);
    expect(
        tester.getCenter(toast), tester.getCenter(find.byType(Overlay).first));
    expect(find.byType(SnackBar), findsNothing);
    expect(find.byKey(const Key('picker-upload-card')), findsNothing);
    expect(tester.widget<FilledButton>(complete).onPressed, isNotNull);
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();
    expect(toast, findsNothing);
    expect(find.textContaining('上传失败'), findsNothing);
  },
      variant: const TargetPlatformVariant(
          {TargetPlatform.android, TargetPlatform.iOS}));

  testWidgets(
      'over-limit upload shows a temporary message and keeps the checked tile',
      (tester) async {
    final album = _Album();
    await album.open(tester, uploading: true);
    await tester.tap(complete);
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(find.byKey(const Key('picker-upload-card')), findsOneWidget);
    album.read.completeError(const PhotoUploadSizeExceeded());
    await tester.pumpAndSettle();
    expect(find.text('超过单次可上传的照片大小上限'), findsOneWidget);
    expect(find.byKey(const Key('picker-upload-card')), findsNothing);
    expect(tester.widget<FilledButton>(complete).onPressed, isNotNull);
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();
    expect(find.text('超过单次可上传的照片大小上限'), findsNothing);
    await tester.tap(find.byKey(const Key('album-select-photo')).hitTestable());
    await tester.pump();
    expect(tester.widget<FilledButton>(complete).onPressed, isNull);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
  },
      variant:
          TargetPlatformVariant({TargetPlatform.iOS, TargetPlatform.android}));

  testWidgets('local size error survives the embedded action bar rebuild',
      (tester) async {
    tester.view.physicalSize = const Size(1170, 2532);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final album = _Album();
    await album.open(tester, photoCount: 30, usePhotoWallGrid: true);
    await tester.tap(complete);
    await tester.pump();
    expect(tester.widget<FilledButton>(complete).onPressed, isNull);

    const message = '图片压缩后仍超过 32 字节，请重新选择或拍摄。';
    album.read.completeError(const PhotoKitException(
        PhotoKitErrorCode.invalidArgument, message,
        retryable: true));
    await tester.pumpAndSettle();
    expect(find.text(message), findsOneWidget);
    expect(tester.widget<FilledButton>(complete).onPressed, isNotNull);
    final check = find.byKey(const Key('album-select-photo'));
    expect(tester.getBottomLeft(check).dy,
        lessThanOrEqualTo(tester.getTopLeft(find.text(message)).dy));

    tester.platformDispatcher.textScaleFactorTestValue = 1.5;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await tester.pumpAndSettle();
    expect(tester.getBottomLeft(check).dy,
        lessThanOrEqualTo(tester.getTopLeft(find.text(message)).dy));
    await tester.tap(check.hitTestable());
    await tester.pumpAndSettle();
    expect(find.text(message), findsNothing);
    expect(tester.widget<FilledButton>(complete).onPressed, isNull);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(await album.result, isNull);
  },
      variant: const TargetPlatformVariant(
          {TargetPlatform.android, TargetPlatform.iOS}));

  testWidgets('a fast single image completes without showing preparation text',
      (tester) async {
    final album = _Album();
    await album.open(tester);
    await tester.tap(complete);
    await tester.pump();
    expect(album.confirmations, 1);
    expect(progress, findsNothing);
    expect(spinner, findsNothing);
    await tester.pump(const Duration(milliseconds: 50));
    expect(progress, findsNothing);
    album.read.complete();
    await tester.pumpAndSettle();
    expect((await album.result)!.single.id, 'photo');
    expect(progress, findsNothing);
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets(
      'a slow confirmation blocks repeat and back, and can be cancelled',
      (tester) async {
    final album = _Album();
    await album.open(tester, completionLabel: '发送');
    expect(find.text('发送 (1)'), findsOneWidget);
    final bounds = tester.getRect(complete);
    final point = bounds.center;
    await tester.tapAt(point);
    await tester.pump();
    await tester.tapAt(point);
    await tester.binding.handlePopRoute();
    await tester.pump(const Duration(milliseconds: 399));
    expect(progress, findsNothing);
    await tester.pump(const Duration(milliseconds: 1));
    expect(album.confirmations, 1);
    expect(progress, findsNothing);
    expect(spinner, findsOneWidget);
    expect(tester.getSize(spinner), const Size.square(16));
    expect(
        tester.widget<CircularProgressIndicator>(spinner).color, Colors.white);
    expect(
        tester
            .widget<FilledButton>(complete)
            .style!
            .backgroundColor!
            .resolve({WidgetState.disabled}),
        const Color(0xff13bdc0));
    expect(tester.getRect(complete), bounds);
    expect(tester.getRect(cancel).center.dy, closeTo(bounds.center.dy, 1));
    expect(find.text('取消准备'), findsNothing);
    await tester.tap(cancel);
    await tester.pumpAndSettle();
    expect(progress, findsNothing);
    expect(complete, findsOneWidget);
    expect(tester.widget<FilledButton>(complete).onPressed, isNotNull);
    album.read.complete();
    await tester.tap(complete);
    await tester.pumpAndSettle();
    expect((await album.result)!.single.id, 'photo');
    expect(album.confirmations, 2);
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));
}
