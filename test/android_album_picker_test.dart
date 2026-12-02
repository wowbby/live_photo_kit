import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_photo_kit/src/api/android_album_picker.dart';
import 'package:live_photo_kit/src/media/media_asset.dart';
import 'package:live_photo_kit/src/media/media_bridge.dart';
import 'package:live_photo_kit/src/media/photo_edit.dart';
import 'package:live_photo_kit/src/ui/photo_editor_screen.dart';
import 'package:wechat_assets_picker/wechat_assets_picker.dart';

class _VideoAlbum extends AssetPickerDelegate {
  @override
  Future<List<AssetEntity>?> pickAssets(BuildContext context,
      {Key? key,
      AssetPickerConfig pickerConfig = const AssetPickerConfig(),
      PermissionRequestOption? permissionRequestOption,
      bool useRootNavigator = true,
      RouteSettings? pageRouteSettings,
      AssetPickerPageRouteBuilder<List<AssetEntity>>? pageRouteBuilder}) async {
    expect(useRootNavigator, false);
    expect(pickerConfig.maxAssets, 1);
    expect(pickerConfig.requestType, RequestType.video);
    expect(permissionRequestOption!.androidPermission.mediaLocation, false);
    expect(pickerConfig.filterOptions!.toMap().toString(),
        contains('media_type = 3 AND _size <= 9000'));
    final video = AssetEntity(id: '27', typeInt: 2, width: 0, height: 0);
    expect(await pickerConfig.selectPredicate!(context, video, false), true);
    return [video];
  }
}

void main() {
  testWidgets(
      'component video selector returns original identifier without dimensions or cover',
      (tester) async {
    await tester
        .pumpWidget(const MaterialApp(home: Scaffold(body: SizedBox())));
    final context = tester.element(find.byType(SizedBox));
    final id = await pickAndroidVideoAssetId(context,
        maxBytes: 9000,
        delegate: _VideoAlbum(),
        validate: (value) async => value == '27' ? null : 'unavailable');
    expect(id, '27');
  });

  testWidgets(
      'required crop opens the component editor in order and backs out without submitting',
      (tester) async {
    await tester
        .pumpWidget(const MaterialApp(home: Scaffold(body: SizedBox())));
    final context = tester.element(find.byType(SizedBox));
    final bridge = MediaBridge();
    SelectedAsset capture(String id) => SelectedAsset(
        id: id,
        name: id,
        capture: MediaAsset.fromMap({
          'assetId': id,
          'format': 'still',
          'displayName': id,
          'stillPath': '/missing/$id'
        }));
    final selection = [capture('one'), capture('two')];
    final editing = confirmAndroidImageCrops(context, bridge, selection);
    await tester.pumpAndSettle();
    for (final id in ['one', 'two']) {
      final screen =
          tester.widget<PhotoEditorScreen>(find.byType(PhotoEditorScreen));
      expect(screen.selected.id, id);
      final page = tester.element(find.byType(PhotoEditorScreen));
      Navigator.of(page).pop(id == 'one'
          ? PhotoEditResult(
              sourceAssetId: id,
              path: '/draft/$id',
              width: 1,
              height: 1,
              bytes: 1,
              sourceSha256: '',
              recipe: PhotoEditRecipe())
          : null);
      await tester.pumpAndSettle();
    }
    expect(await editing, isNull);
    expect(selection.every((asset) => asset.edit == null), true);
  });
}
