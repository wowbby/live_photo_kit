import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_photo_kit/src/api/photo_picker_options.dart';
import 'package:live_photo_kit/src/media/media_bridge.dart';
import 'package:live_photo_kit/src/ui/editable_asset_picker.dart';
import 'package:live_photo_kit/src/ui/photo_preview_screen.dart';
import 'package:wechat_assets_picker/wechat_assets_picker.dart';

import 'support/mock_grid_library.dart';

class _Album extends DefaultAssetPickerProvider {
  _Album() : super(maxAssets: 9);
  @override
  void init(Duration initializeDelayDuration) {}
}

class _Bridge extends TestAlbumBridge {
  @override
  PhotoPickerOptions get options =>
      const PhotoPickerOptions(photoWallAlbum: true);
  @override
  void preloadSelection(Iterable<String> assetIds) {}
}

void main() {
  testWidgets(
      'a checked grid item opens its selection slot, other items browse the album',
      (tester) async {
    final photos = List.generate(8,
        (i) => AssetEntity(id: 'photo-$i', typeInt: 1, width: 32, height: 32));
    // The last photo belongs to a different album.
    final album = _Album()
      ..currentPath = PathWrapper(path: AssetPathEntity(id: 'a', name: 'A'))
      ..currentAssets = photos.take(7).toList()
      ..selectedAssets = [photos[5], photos[2], photos[7], photos[3]];
    final delegate = EditableAssetPickerDelegate(
      bridge: _Bridge(),
      provider: album,
      initialPermission: PermissionState.authorized,
      initialSelection: const [],
    );
    addTearDown(delegate.dispose);
    await tester.pumpWidget(const MaterialApp(home: Scaffold()));
    final context = tester.element(find.byType(Scaffold));
    Future<PhotoPreviewScreen> open(int index) async {
      delegate.viewAsset(context, index, photos[index]);
      await tester.pumpAndSettle();
      return tester.widget<PhotoPreviewScreen>(find.byType(PhotoPreviewScreen));
    }

    final checked = await open(2);
    expect(checked.assets.map((a) => a.id),
        ['photo-5', 'photo-2', 'photo-7', 'photo-3']);
    expect(checked.initialIndex, 1);
    expect(checked.loadMore, isNull);
    expect(find.text('2/4'), findsOneWidget);
    await tester.drag(find.byType(PageView), const Offset(-600, 0));
    await tester.pumpAndSettle();
    expect(find.text('3/4'), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    final unchecked = await open(4);
    expect(unchecked.initialIndex, 4);
    expect(unchecked.loadMore, isNotNull);
    expect(unchecked.assets.map((a) => a.id),
        album.currentAssets.map((a) => a.id));
    expect(find.byKey(const Key('preview-deselected-photo-4')), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(album.selectedAssets, [photos[5], photos[2], photos[7], photos[3]]);
  });

  final pages = find.byKey(const Key('photo-preview-pages'));
  final strip = find.byType(ListView);
  void expectVisible(WidgetTester tester, int index) {
    final thumb = find.byKey(ValueKey('preview-thumbnail-photo-$index'));
    expect(thumb.hitTestable(), findsOneWidget);
    final viewport = tester.getRect(strip);
    final rect = tester.getRect(thumb);
    expect(rect.left, greaterThanOrEqualTo(viewport.left));
    expect(rect.right, lessThanOrEqualTo(viewport.right));
    expect(find.text('${index + 1}/9'), findsOneWidget);
  }

  Future<void> openNine(WidgetTester tester, double width, int index) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = Size(width, 860);
    addTearDown(tester.view.reset);
    final photos = List.generate(9,
        (i) => AssetEntity(id: 'photo-$i', typeInt: 1, width: 32, height: 32));
    final album = _Album()
      ..currentPath = PathWrapper(path: AssetPathEntity(id: 'a', name: 'A'))
      ..currentAssets = photos
      ..selectedAssets = photos;
    final delegate = EditableAssetPickerDelegate(
      bridge: _Bridge(),
      provider: album,
      initialPermission: PermissionState.authorized,
      initialSelection: const [],
    );
    addTearDown(delegate.dispose);
    await tester.pumpWidget(const MaterialApp(home: Scaffold()));
    final context = tester.element(find.byType(Scaffold));
    delegate.viewAsset(context, index, photos[index]);
    await tester.pumpAndSettle();
  }

  testWidgets('the last checked thumbnail is fully visible on narrow entry',
      (tester) async {
    await openNine(tester, 352, 8);
    expectVisible(tester, 8);
  });

  testWidgets('a narrower viewport reveals the current slot again',
      (tester) async {
    await openNine(tester, 760, 8);
    expectVisible(tester, 8);
    tester.view.physicalSize = const Size(360, 860);
    await tester.pumpAndSettle();
    expectVisible(tester, 8);
  });

  testWidgets(
      'page changes supersede a fling but browsing the strip stays free',
      (tester) async {
    await openNine(tester, 360, 0);
    await tester.fling(strip, const Offset(-92, 0), 2200);
    await tester.drag(pages, const Offset(-260, 0));
    await tester.pumpAndSettle();
    expectVisible(tester, 1);

    await tester.fling(strip, const Offset(-92, 0), 2200);
    await tester.pumpAndSettle();
    expect(find.text('2/9'), findsOneWidget);
    expect(find.byKey(const Key('preview-thumbnail-photo-8')).hitTestable(),
        findsOneWidget);
  });

  testWidgets(
      'narrow preview follows the visible slot on entry and in both directions',
      (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(320, 720);
    addTearDown(tester.view.reset);
    final photos = List.generate(
        9, (i) => SelectedAsset(id: 'photo-$i', name: 'Photo $i'));
    final changes = <List<SelectedAsset>>[];
    await tester.pumpWidget(MaterialApp(
        home: PhotoPreviewScreen(
      bridge: _Bridge(),
      assets: photos,
      initialIndex: 8,
      onSelectionChanged: changes.add,
    )));
    await tester.pumpAndSettle();
    expectVisible(tester, 8);
    for (int i = 7; i >= 0; --i) {
      await tester.drag(pages, const Offset(260, 0));
      await tester.pumpAndSettle();
      expectVisible(tester, i);
    }
    expect(changes, isEmpty);
    await tester.tap(find.byKey(const Key('preview-selection-toggle')));
    await tester.pumpAndSettle();
    expect(changes.single, photos.skip(1));
    for (int i = 1; i < photos.length; ++i) {
      await tester.drag(pages, const Offset(-260, 0));
      await tester.pumpAndSettle();
      expectVisible(tester, i);
    }
    await tester.drag(strip, const Offset(600, 0));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('preview-thumbnail-photo-0')).hitTestable(),
        findsOneWidget);
    final controller = tester.widget<PageView>(pages).controller!;
    controller.jumpToPage(1);
    controller.jumpToPage(7);
    await tester.pumpAndSettle();
    expectVisible(tester, 7);
    expect(changes, hasLength(1));
  });
}
