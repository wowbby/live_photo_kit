import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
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
  @override
  void preloadSelection(Iterable<String> assetIds) {}
}

void main() {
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
          find.descendant(of: icon, matching: find.byIcon(Icons.check));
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
      expect(tester.widget<Icon>(check).color, Colors.white);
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
