import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_photo_kit/src/api/photo_picker.dart';
import 'package:live_photo_kit/src/media/media_asset.dart';
import 'package:live_photo_kit/src/media/photo_preparation.dart';
import 'package:live_photo_kit/src/media/photo_edit.dart';
import 'package:live_photo_kit/src/media/photo_submission.dart';
import 'package:live_photo_kit/src/media/media_bridge.dart';

class _VersionedBridge extends MediaBridge {
  _VersionedBridge(this.root);
  final Directory root;
  final versions = <String, File>{};
  final owners = <String, int>{};
  bool failSecond = false;
  bool evictFirstWhenReadingSecond = false;
  List<SelectedAsset> assets = const [
    SelectedAsset(id: 'a', name: 'A'),
    SelectedAsset(id: 'b', name: 'B'),
  ];
  int version = 0;

  @override
  Future<Directory> exportDirectory() async => root;

  @override
  Future<List<SelectedAsset>?> pick(
      BuildContext context, List<SelectedAsset> selected,
      {int maxAssets = 9,
      String completionLabel = '完成',
      bool enableCamera = false,
      bool saveCapturedToAlbum = false,
      Future<void> Function(List<SelectedAsset>)? onConfirm}) async {
    await onConfirm!(assets);
    return assets;
  }

  @override
  Future<MediaAsset> inspect(String id, {bool refresh = false}) async {
    if (id == 'b' && evictFirstWhenReadingSecond) {
      await versions['a']!.delete();
    }
    if (id == 'b' && failSecond) throw StateError('B unavailable');
    final old = versions[id];
    if (old != null && owners[old.path] == null) await old.delete();
    final file = File('${root.path}/${++version}.jpg');
    await file.writeAsBytes([version]);
    versions[id] = file;
    return MediaAsset.fromMap({
      'assetId': id,
      'format': 'still',
      'status': 'still',
      'stillPath': file.path,
      'exportReady': true,
      'resources': [
        {
          'role': 'originalPhoto',
          'isOriginal': true,
          'bytes': 1,
          'mimeType': 'image/jpeg',
          'name': '$id.jpg',
          'path': file.path
        }
      ]
    });
  }

  @override
  Future<T> withRetainedResources<T>(
      MediaAsset asset, Future<T> Function() action) async {
    final path = asset.stillPath!;
    final file = File(path);
    if (!await file.exists()) throw StateError('snapshot expired');
    owners.update(path, (n) => n + 1, ifAbsent: () => 1);
    try {
      return await action();
    } finally {
      if (owners[path] == 1) {
        owners.remove(path);
        if (versions[asset.assetId]?.path != path) await file.delete();
      } else {
        owners[path] = owners[path]! - 1;
      }
    }
  }
}

void main() {
  testWidgets(
      'failed and successful re-selection preserve both old originals until disposal',
      (tester) async {
    late BuildContext context;
    await tester.pumpWidget(MaterialApp(home: Builder(builder: (ctx) {
      context = ctx;
      return const SizedBox();
    })));
    await tester.runAsync(() async {
      final root = await Directory.systemTemp.createTemp('selection-versions-');
      addTearDown(() => root.delete(recursive: true));
      final bridge = _VersionedBridge(root);
      final first = await openPhotoPicker(context, bridge: bridge);
      final firstFile = File(first.items.first.previewFile.path);
      final originalBytes = await firstFile.readAsBytes();
      bridge.failSecond = true;
      await expectLater(
          openPhotoPicker(context,
              bridge: bridge, initialSelection: first.items),
          throwsA(isA<PhotoKitException>()));
      final saved = await first.persistTo(root);
      expect(await File(saved.items.first.previewFile.path).readAsBytes(),
          originalBytes);
      bridge.failSecond = false;
      final second = await openPhotoPicker(context,
          bridge: bridge, initialSelection: first.items);
      expect(await firstFile.readAsBytes(), originalBytes);
      await first.dispose();
      expect(await firstFile.exists(), isFalse);
      await second.persistTo(root);
      await second.dispose();
      expect(bridge.owners, isEmpty);
    });
  });
  testWidgets(
      'default persistence retains the edit when its original is evicted before leasing',
      (tester) async {
    late BuildContext context;
    await tester.pumpWidget(MaterialApp(home: Builder(builder: (c) {
      context = c;
      return const SizedBox();
    })));
    await tester.runAsync(() async {
      final root = await Directory.systemTemp.createTemp('photo-edit-retain-');
      addTearDown(() => root.delete(recursive: true));
      final editedBytes = base64Decode(
          'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=');
      final edited =
          await File('${root.path}/edited.png').writeAsBytes(editedBytes);
      final bridge = _VersionedBridge(root)..evictFirstWhenReadingSecond = true;
      bridge.assets = [
        bridge.assets.first.withEdit(PhotoEditResult(
            sourceAssetId: 'a',
            path: edited.path,
            width: 1,
            height: 1,
            bytes: editedBytes.length,
            sourceSha256: 'source',
            recipe: PhotoEditRecipe(quarterTurns: 1))),
        bridge.assets.last,
      ];
      final result = await openPhotoPicker(context, bridge: bridge);
      try {
        expect(await bridge.versions['a']!.exists(), isFalse);
        expect(result.items.first.originalFiles, isEmpty);
        expect(result.items.last.originalFiles, hasLength(1));
        final saved =
            await result.persistTo(Directory('${root.path}/packages'));
        final reopened = await PhotoPackage.open(Directory(saved.directory));
        expect(reopened.items.first.originalFiles, isEmpty);
        expect(
            await File(reopened.items.first.deliveryFiles.single.path)
                .readAsBytes(),
            editedBytes);
      } finally {
        await result.dispose();
      }
      expect(bridge.owners, isEmpty);
    });
  });
  test(
      'cancelling a slow original read releases the UI before native completion',
      () async {
    final prep = PhotoPreparation()..begin(2);
    final original = Completer<int>();
    final operation = prep.waitForRead(original.future);
    prep.cancel();
    await expectLater(operation, throwsA(isA<PhotoPreparationCancelled>()));
    prep.finish();
    prep.begin(1);
    original.completeError(StateError('late native response'));
    expect(await prep.waitForRead(Future.value(3)), 3);
    prep.finish();
  });
  test('a lost release reply leaves the confirmed package readable on disk',
      () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    const channel = MethodChannel('live_photo_kit/media');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final root = await Directory.systemTemp.createTemp('photo-release-');
    addTearDown(() => root.delete(recursive: true));
    final media = await _VersionedBridge(root).inspect('a');
    final result = createPhotoPickerResult([
      PreparedPhoto(
          selected: const SelectedAsset(id: 'a', name: 'A'), media: media)
    ], MediaBridge());
    addTearDown(result.dispose);
    var released = false;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'retainResources') return 'token';
      released = true;
      throw PlatformException(code: 'channel-error');
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final saved = await result.persistTo(Directory('${root.path}/packages'));
    final reopened = await PhotoPackage.open(Directory(saved.directory));
    expect(released, isTrue);
    expect(
        await File(reopened.items.single.previewFile.path).readAsBytes(), [1]);
  });
  test(
      'lease release failure preserves success and retries the idempotent release',
      () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    const channel = MethodChannel('live_photo_kit/media');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final attempted = <String>[];
    int issued = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'retainResources') return 'token-${++issued}';
      final token = call.arguments['token'] as String;
      attempted.add(token);
      if (attempted.length == 1) throw PlatformException(code: 'channel-error');
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final bridge = MediaBridge();
    final asset = MediaAsset.fromMap({'assetId': 'a', 'stillPath': '/a.png'});
    expect(await bridge.withRetainedResources(asset, () async => 42), 42);
    final failure = StateError('copy failed');
    await expectLater(
        bridge.withRetainedResources(asset, () async => throw failure),
        throwsA(same(failure)));
    expect(attempted.where((t) => t == 'token-1').length, 2);
  });
}
