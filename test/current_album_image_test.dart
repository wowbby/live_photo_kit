import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_photo_kit/src/api/photo_picker.dart';
import 'package:live_photo_kit/src/media/media_bridge.dart';

class _Album extends MediaBridge {
  _Album(this.root);
  final Directory root;

  @override
  String get platform => 'ios';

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
    const assets = [SelectedAsset(id: 'selected', name: 'photo.jpg')];
    // Preview and confirmation must use the same rendition and not read motion.
    await inspect(assets.single.id);
    originalSelected = true;
    await onConfirm!(assets);
    return assets;
  }
}

void main() {
  testWidgets(
      'current album still survives picker close and is released with the result',
      (tester) async {
    late BuildContext context;
    await tester.pumpWidget(MaterialApp(home: Builder(builder: (value) {
      context = value;
      return const SizedBox();
    })));
    const channel = MethodChannel('live_photo_kit/media');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    var exports = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'exportCurrentAlbumImage');
      expect(call.arguments['assetId'], 'selected');
      exports++;
      final folder =
          Directory(call.arguments['destinationDirectory'] as String);
      final file = File('${await folder.resolveSymbolicLinks()}/edited.jpg');
      await file.writeAsBytes([1, 2, 3]);
      return {
        'path': file.path,
        'name': 'edited.jpg',
        'bytes': 3,
        'mimeType': 'image/jpeg'
      };
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    await tester.runAsync(() async {
      final root = await Directory.systemTemp.createTemp('album-image-test');
      try {
        final result = await openPhotoPicker(context,
            bridge: _Album(root),
            options: const PhotoPickerOptions(
                currentAlbumImages: true, showOriginalChoice: true));
        expect(exports, 1);
        expect(result.originalSelected, isTrue);
        final file = File(result.items.single.deliveryFiles.single.path);
        expect(await file.readAsBytes(), [1, 2, 3]);
        await result.dispose();
        expect(await file.exists(), isFalse);
      } finally {
        await root.delete(recursive: true);
      }
    });
  });
}
