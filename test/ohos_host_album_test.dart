import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_photo_kit/src/api/photo_picker.dart';
import 'package:live_photo_kit/src/media/media_bridge.dart';
import 'package:live_photo_kit/src/media/photo_edit.dart';

class HostAlbumBridge extends MediaBridge {
  HostAlbumBridge(this.root);
  final Directory root;
  bool cancel = false;
  String? editedPath;
  @override
  String get platform => 'ohos';
  @override
  Future<Directory> exportDirectory() async => root;
  @override
  Future<List<SelectedAsset>?> pick(
      BuildContext context, List<SelectedAsset> previous,
      {int maxAssets = 9,
      String completionLabel = '完成',
      bool enableCamera = false,
      bool saveCapturedToAlbum = false,
      Future<void> Function(List<SelectedAsset>)? onConfirm}) async {
    if (cancel) return null;
    final items = List.generate(maxAssets,
        (i) => SelectedAsset(id: 'file://media/Photo/$i', name: '$i.jpg'));
    if (!options.allowEditing) {
      originalSelected = true;
      await onConfirm!(items);
      return items;
    }
    final folder = await (await editDirectory()).createTemp('photo_edit_');
    final file =
        await File('${folder.path}/edited.png').writeAsBytes([1, 2, 3]);
    editedPath = file.path;
    items[1] = items[1].withEdit(PhotoEditResult(
        sourceAssetId: items[1].id,
        path: file.path,
        bytes: 3,
        width: 1,
        height: 1,
        sourceSha256: '',
        recipe: PhotoEditRecipe()));
    originalSelected = true;
    await onConfirm!(items);
    return items;
  }
}

void main() {
  testWidgets(
      'a host receives ordered original references and only borrows the edited file until confirmation',
      (tester) async {
    late BuildContext context;
    await tester.pumpWidget(MaterialApp(home: Builder(builder: (v) {
      context = v;
      return const SizedBox();
    })));
    await tester.runAsync(() async {
      final root = await Directory.systemTemp.createTemp('ohos-host-album-');
      try {
        final bridge = HostAlbumBridge(root);
        const options = PhotoPickerOptions(
            maxCount: 500,
            allowExtendedLimits: true,
            ohosAlbumRequestId: 'test');
        expect(
            await pickOhosHostImages(context, bridge: bridge, options: options,
                onConfirm: (items) async {
              expect(items.length, 500);
              expect(items.every((item) => item.originalSelected), isTrue);
              expect(items[0].editedFile, isNull);
              expect(items.last.sourceId, 'file://media/Photo/499');
              final edited = items[1];
              expect(edited.isEdited, isTrue);
              expect(edited.sourceId, 'file://media/Photo/1');
              expect(edited.editedFile!.mimeType, 'image/png');
              expect(
                  await File(edited.editedFile!.path).readAsBytes(), [1, 2, 3]);
            }),
            isTrue);
        expect(await File(bridge.editedPath!).exists(), isFalse);
        expect(
            await pickOhosHostImages(context,
                bridge: bridge,
                options: const PhotoPickerOptions(
                    maxCount: 2,
                    allowEditing: false,
                    ohosAlbumRequestId: 'readonly'), onConfirm: (images) async {
              expect(
                  images.every(
                      (image) => image.originalSelected && !image.isEdited),
                  isTrue);
            }),
            isTrue);
        bridge.cancel = true;
        expect(
            await pickOhosHostImages(context,
                bridge: bridge,
                options: options,
                onConfirm: (_) => fail('called after cancel')),
            isFalse);
      } finally {
        await root.delete(recursive: true);
      }
    });
  });
}
