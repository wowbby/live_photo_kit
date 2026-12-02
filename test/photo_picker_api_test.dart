import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_photo_kit/live_photo_kit.dart';
import 'package:live_photo_kit/src/api/photo_picker.dart' show openPhotoPicker;
import 'package:live_photo_kit/src/media/media_asset.dart';
import 'package:live_photo_kit/src/media/media_bridge.dart';

class TestBridge extends MediaBridge {
  TestBridge(this.path);
  final String path;
  @override
  Future<Directory> exportDirectory() async => File(path).parent;
  bool vanished = false;
  @override
  Future<T> withRetainedResources<T>(
          MediaAsset asset, Future<T> Function() action) =>
      action();
  bool cancel = false;
  Object? failure;
  Object? inspectionFailure;
  int picks = 0;
  bool retryValidation = false;
  String? label;
  int? maximum;
  @override
  Future<List<SelectedAsset>?> pick(
      BuildContext context, List<SelectedAsset> selected,
      {int maxAssets = 9,
      String completionLabel = '完成',
      bool enableCamera = false,
      bool saveCapturedToAlbum = false,
      Future<void> Function(List<SelectedAsset>)? onConfirm}) async {
    picks++;
    label = completionLabel;
    maximum = maxAssets;
    if (failure != null) throw failure!;
    if (cancel) return null;
    const assets = [SelectedAsset(id: 'a', name: 'a.jpg')];
    if (retryValidation) {
      try {
        await onConfirm?.call(assets);
      } on PhotoKitException catch (error) {
        expect(error.message, 'Select fewer photos');
      }
    }
    await onConfirm?.call(assets);
    return assets;
  }

  @override
  Future<MediaAsset> inspect(String id, {bool refresh = false}) async {
    if (inspectionFailure != null) throw inspectionFailure!;
    if (vanished && await File(path).exists()) await File(path).delete();
    return MediaAsset.fromMap({
      'assetId': 'a',
      'platform': 'ios',
      'format': 'still',
      'status': 'still',
      'stillPath': path,
      'exportReady': true,
      'resources': [
        {
          'path': path,
          'name': 'a.jpg',
          'role': 'originalPhoto',
          'mimeType': 'image/jpeg',
          'bytes': 1,
          'isOriginal': true
        }
      ]
    });
  }
}

void main() {
  late BuildContext context;
  late Directory directory;
  late String path;
  setUp(() async {
    directory = await Directory.systemTemp.createTemp('picker-api-');
    path = '${directory.path}/a.jpg';
    await File(path).writeAsBytes([1]);
  });
  tearDown(() async {
    await directory.delete(recursive: true);
  });
  Future<void> mount(WidgetTester tester) async {
    await tester.pumpWidget(MaterialApp(home: Builder(builder: (value) {
      context = value;
      return const SizedBox();
    })));
  }

  testWidgets('cancel returns distinct immutable empty result', (tester) async {
    await mount(tester);
    final bridge = TestBridge(path)..cancel = true;
    final result =
        await tester.runAsync(() => openPhotoPicker(context, bridge: bridge));
    expect(result!.isCancelled, true);
    expect(result.items, isEmpty);
  });
  testWidgets('options reach picker and confirmation produces public delivery',
      (tester) async {
    await mount(tester);
    final bridge = TestBridge(path);
    final result = await tester.runAsync(() => openPhotoPicker(context,
        bridge: bridge,
        options: const PhotoPickerOptions(maxCount: 3, confirmText: '使用照片')));
    expect(bridge.label, '使用照片');
    expect(bridge.maximum, 3);
    expect(result!.isCancelled, false);
    expect(result.items.single.deliveryFiles.single.mimeType, 'image/jpeg');
    expect(result.items.single.kind, PhotoKind.still);
  });
  testWidgets(
      'validation can reject prepared files and accept a retry in one visit',
      (tester) async {
    await mount(tester);
    final bridge = TestBridge(path)..retryValidation = true;
    var calls = 0;
    final result = await tester.runAsync(() => openPhotoPicker(context,
            bridge: bridge,
            options: const PhotoPickerOptions(allowEditing: false),
            validateSelection: (items) async {
          expect(bridge.options.allowEditing, isFalse);
          expect(
              await File(items.single.deliveryFiles.single.path).readAsBytes(),
              [1]);
          if (++calls == 1) {
            throw const PhotoKitException(
                PhotoKitErrorCode.invalidArgument, 'Select fewer photos');
          }
        }));
    expect(calls, 2);
    expect(bridge.picks, 1);
    expect(result!.isCancelled, isFalse);
    await tester.runAsync(result.dispose);
  });
  testWidgets('invalid count fails before invoking platform picker',
      (tester) async {
    await mount(tester);
    final bridge = TestBridge(path);
    await tester.runAsync(() => expectLater(
        openPhotoPicker(context,
            bridge: bridge, options: const PhotoPickerOptions(maxCount: 10)),
        throwsA(isA<PhotoKitException>().having(
            (e) => e.code, 'code', PhotoKitErrorCode.invalidArgument))));
    expect(bridge.picks, 0);
  });
  for (final code in ['permission_denied', 'original_permission_denied']) {
    testWidgets('$code maps to permissionDenied', (tester) async {
      await mount(tester);
      final bridge = TestBridge(path)
        ..failure = PlatformException(code: code, message: 'denied');
      await tester.runAsync(() => expectLater(
          openPhotoPicker(context, bridge: bridge),
          throwsA(isA<PhotoKitException>()
              .having((e) => e.code, 'code', PhotoKitErrorCode.permissionDenied)
              .having((e) => e.cause, 'cause', isA<PlatformException>()))));
    });
  }
  testWidgets('preparation preserves asset id and native error code',
      (tester) async {
    await mount(tester);
    final bridge = TestBridge(path)
      ..inspectionFailure =
          PlatformException(code: 'asset_unavailable', message: 'deleted');
    await tester.runAsync(() => expectLater(
        openPhotoPicker(context, bridge: bridge),
        throwsA(isA<PhotoKitException>()
            .having((e) => e.code, 'code', PhotoKitErrorCode.sourceUnavailable)
            .having((e) => e.assetId, 'assetId', 'a')
            .having((e) => e.retryable, 'retryable', true))));
  });
  testWidgets('unknown platform errors retain diagnostics without code drift',
      (tester) async {
    await mount(tester);
    final bridge = TestBridge(path)
      ..failure =
          PlatformException(code: 'vendor_new_error', message: 'vendor');
    await tester.runAsync(() => expectLater(
        openPhotoPicker(context, bridge: bridge),
        throwsA(isA<PhotoKitException>()
            .having((e) => e.code, 'code', PhotoKitErrorCode.platformFailure)
            .having((e) => e.message, 'message', 'vendor'))));
  });
  testWidgets('confirmation refuses a resource evicted during preparation',
      (tester) async {
    await mount(tester);
    final bridge = TestBridge(path)..vanished = true;
    await tester.runAsync(() => expectLater(
        openPhotoPicker(context, bridge: bridge),
        throwsA(isA<PhotoKitException>()
            .having((e) => e.code, 'code', PhotoKitErrorCode.sourceUnavailable)
            .having((e) => e.assetId, 'assetId', 'a'))));
  });
}
