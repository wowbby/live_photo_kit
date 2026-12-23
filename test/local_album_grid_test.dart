import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_photo_kit/src/api/photo_picker_options.dart';
import 'package:live_photo_kit/src/media/media_bridge.dart';
import 'package:live_photo_kit/src/ui/album_video_duration.dart';
import 'package:live_photo_kit/src/ui/editable_asset_picker.dart';
import 'package:live_photo_kit/src/ui/media_style.dart';
import 'package:live_photo_kit/src/ui/photo_wall_album_style.dart';
import 'package:live_photo_kit/src/ui/photo_wall_grid_marks.dart';
import 'package:wechat_assets_picker/wechat_assets_picker.dart';

class _Album extends DefaultAssetPickerProvider {
  _Album() : super(maxAssets: 3);
  @override
  void init(Duration initializeDelayDuration) {}
}

class _Bridge extends MediaBridge {
  @override
  PhotoPickerOptions get options => const PhotoPickerOptions(
      usePhotoWallGrid: true, albumMode: PhotoMediaMode.photoAndVideo);
  @override
  void preloadSelection(Iterable<String> assetIds) {}
}

void main() {
  testWidgets('local wall grid uses ordinary selection and completion',
      (tester) async {
    final album = _Album();
    final delegate = EditableAssetPickerDelegate(
        bridge: _Bridge(),
        provider: album,
        initialPermission: PermissionState.authorized,
        initialSelection: const [],
        completionLabel: '使用');
    expect(delegate.gridCount, 3);
    expect(delegate.itemSpacing, PhotoWallAlbumStyle.gridSpacing);
    final photo = AssetEntity(id: 'photo', typeInt: 1, width: 360, height: 480);
    final video = AssetEntity(
        id: 'video', typeInt: 2, width: 640, height: 360, duration: 3661);
    album.currentAssets = [photo, video];

    Widget tile(BuildContext context, int index, AssetEntity item) =>
        SizedBox.square(
          key: ValueKey(item.id),
          dimension: 86,
          child: delegate.assetGridItemSemanticsBuilder(
              context,
              index,
              item,
              Stack(fit: StackFit.expand, children: [
                if (item.type == AssetType.video)
                  delegate.videoIndicator(context, item)
                else
                  delegate.buildLivePhotoIndicator(context, item),
                delegate.selectedBackdrop(context, index, item),
                delegate.selectIndicator(context, index, item),
              ]),
              const []),
        );
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: Builder(
                builder: (context) => Column(children: [
                      Row(children: [
                        tile(context, 0, photo),
                        tile(context, 1, video)
                      ]),
                      delegate.bottomActionBar(context),
                    ])))));
    expect(find.byType(PhotoWallLiveMark), findsOneWidget);
    expect(find.byType(AlbumVideoDuration), findsOneWidget);
    expect(find.byType(PhotoWallAlbumBar), findsNothing);
    expect(find.byType(MediaActionBar), findsOneWidget);
    expect(find.byKey(const Key('album-complete')), findsOneWidget);
    expect(find.text('上传'), findsNothing);
    final tileBounds = tester.getRect(find.byKey(const ValueKey('video')));
    const key = ValueKey('album-select-video');
    final mark = find.byKey(key);
    final icon =
        find.descendant(of: mark, matching: find.byType(PhotoWallCheckIcon));
    final check = tester.getRect(icon);
    final time = tester.getRect(find.text('01:01:01'));
    expect(check.right, tileBounds.right - 6);
    expect(check.bottom, tileBounds.bottom - 6);
    expect(time.right, lessThan(check.left));
    expect(time.top, greaterThan(tileBounds.center.dy));
    await tester.tap(icon);
    await tester.pumpAndSettle();
    expect(album.selectedAssets, [video]);
    expect(tester.widget<PhotoWallSelectionMark>(mark).selected, isTrue);
    final fill = tester.widget<Container>(
        find.descendant(of: icon, matching: find.byType(Container)));
    expect((fill.decoration as BoxDecoration).color, const Color(0xff13bdc0));
    await tester.tap(icon);
    await tester.pumpAndSettle();
    expect(album.selectedAssets, isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
    delegate.dispose();
  });
}
