import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_photo_kit/src/api/photo_picker_options.dart';
import 'package:live_photo_kit/src/media/media_asset.dart';
import 'package:live_photo_kit/src/media/media_bridge.dart';
import 'package:live_photo_kit/src/ui/editable_asset_picker.dart';
import 'package:live_photo_kit/src/ui/media_style.dart';
import 'package:wechat_assets_picker/wechat_assets_picker.dart';

class _Album extends DefaultAssetPickerProvider {
  _Album() : super(maxAssets: 3);
  @override
  void init(Duration initializeDelayDuration) {}
}

class _Bridge extends MediaBridge {
  _Bridge({this.options = const PhotoPickerOptions()});
  @override
  final PhotoPickerOptions options;
  @override
  void preloadSelection(Iterable<String> assetIds) {}
}

class _EditBridge extends _Bridge {
  _EditBridge({super.options});
  final inspected = <String>[];
  final pending = Completer<MediaAsset>();

  @override
  Future<MediaAsset> inspect(String id, {bool refresh = false}) {
    inspected.add(id);
    return pending.future;
  }
}

void main() {
  testWidgets(
      'grid retains motion disabled on an unselected item before selection',
      (tester) async {
    final album = _Album();
    final bridge =
        _EditBridge(options: const PhotoPickerOptions(allowEditing: false));
    final entity = AssetEntity(id: 'live', typeInt: 1, width: 32, height: 32);
    album.currentAssets = [entity];
    bridge.pending.complete(
        MediaAsset.fromMap({'assetId': entity.id, 'format': 'motionPhoto'}));
    final delegate = EditableAssetPickerDelegate(
        bridge: bridge,
        provider: album,
        initialPermission: PermissionState.authorized,
        initialSelection: const []);
    await tester.pumpWidget(MaterialApp(
        home: Builder(
            builder: (ctx) => TextButton(
                onPressed: () => delegate.viewAsset(ctx, 0, entity),
                child: const Text('打开')))));
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('preview-edit')), findsNothing);
    await tester.tap(find.byKey(const Key('preview-motion-toggle')));
    await tester.pumpAndSettle();
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(album.selectedAssets, isEmpty);
    album.selectAsset(entity);
    expect(delegate.assetFor(album.selectedAssets.single).motionEnabled, false);
    await tester.pumpWidget(const SizedBox.shrink());
    delegate.dispose();
  });

  testWidgets(
      'grid edit opens the most recently selected photo and skips videos',
      (tester) async {
    final album = _Album();
    final bridge = _EditBridge();
    final delegate = EditableAssetPickerDelegate(
        bridge: bridge,
        provider: album,
        initialPermission: PermissionState.authorized,
        initialSelection: const []);
    album.selectedAssets = [
      for (final id in ['first', 'latest', 'video'])
        AssetEntity(
            id: id, typeInt: id == 'video' ? 2 : 1, width: 32, height: 32)
    ];
    await tester.pumpWidget(MaterialApp(home: Builder(builder: (ctx) {
      return TextButton(
          onPressed: () => delegate.editSelected(ctx), child: const Text('编辑'));
    })));
    await tester.tap(find.text('编辑'));
    expect(bridge.inspected.first, 'latest');
    await tester.pumpWidget(const SizedBox.shrink());
    delegate.dispose();
  });

  testWidgets(
      'photos and videos show the selection order separately from the check',
      (tester) async {
    final album = _Album();
    final delegate = EditableAssetPickerDelegate(
        bridge: _Bridge(),
        provider: album,
        initialPermission: PermissionState.authorized,
        initialSelection: const []);
    final photo = AssetEntity(id: 'photo', typeInt: 1, width: 100, height: 100);
    final movie = AssetEntity(id: 'movie', typeInt: 2, width: 100, height: 100);
    Widget tile(BuildContext context, AssetEntity asset, int index) =>
        SizedBox.square(
            key: ValueKey(asset.id),
            dimension: 96,
            child: Stack(fit: StackFit.expand, children: [
              const ColoredBox(color: Colors.white),
              delegate.selectedBackdrop(context, index, asset),
              delegate.selectIndicator(context, index, asset),
            ]));
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: Builder(
                builder: (ctx) => Row(
                    children: [tile(ctx, photo, 0), tile(ctx, movie, 1)])))));
    Finder corner(AssetEntity a) =>
        find.byKey(ValueKey('album-select-${a.id}'));
    Finder inTile(AssetEntity a, Finder child) =>
        find.descendant(of: find.byKey(ValueKey(a.id)), matching: child);

    void expectTile(AssetEntity a, int? order) {
      final area = inTile(a, find.byType(MediaSelectionBackdrop));
      final icon = inTile(a, find.byType(MediaGridCheck));
      expect(tester.widget<MediaSelectionBackdrop>(area).order, order);
      expect(tester.widget<MediaGridCheck>(icon).checked, order != null);
      final check =
          find.descendant(of: icon, matching: find.byType(CustomPaint));
      expect(check, order == null ? findsNothing : findsOneWidget);
      final style = tester
          .widget<Container>(
              find.descendant(of: icon, matching: find.byType(Container)))
          .decoration as BoxDecoration;
      if (order == null) {
        expect(style.color, const Color(0x1a000000));
        expect((style.border as Border).top.width, 1.5);
        return;
      }
      expect(style.color, const Color(0xff02c160));
      expect(tester.getSize(check), const Size.square(24));
      final index = find.descendant(of: area, matching: find.text('$order'));
      expect(index, findsOneWidget);
      final tileBounds = tester.getRect(find.byKey(ValueKey(a.id)));
      expect(tester.getRect(index).right, lessThan(tileBounds.center.dx));
      expect(tester.getRect(icon).left, greaterThan(tileBounds.center.dx));
      final shade = tester.widget<ColoredBox>(
          find.descendant(of: area, matching: find.byType(ColoredBox)));
      expect(shade.color, const Color(0x80000000));
    }

    Future<void> toggle(AssetEntity a) async {
      await tester.tap(corner(a));
      await tester.pumpAndSettle();
    }

    expectTile(photo, null);
    expectTile(movie, null);
    await toggle(movie);
    await toggle(photo);
    expectTile(movie, 1);
    expectTile(photo, 2);
    await toggle(movie);
    expectTile(movie, null);
    expectTile(photo, 1);
    await toggle(movie);
    expectTile(movie, 2);
    expect(album.selectedAssets.map((a) => a.id), ['photo', 'movie']);
    await tester.pumpWidget(const SizedBox.shrink());
    delegate.dispose();
  });
}
