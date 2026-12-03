import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_photo_kit/src/media/media_asset.dart';
import 'package:live_photo_kit/src/media/media_bridge.dart';
import 'package:live_photo_kit/src/ui/photo_preview_screen.dart';

class _ImageBridge extends MediaBridge {
  @override
  Future<MediaAsset> inspect(String id, {bool refresh = false}) async =>
      MediaAsset.fromMap({
        'assetId': id,
        'format': 'still',
        'status': 'still',
        'displayName': 'Sample',
        'resources': [],
      });
}

void main() {
  testWidgets(
      'selection preview without editing keeps filenames out of the action bar',
      (tester) async {
    final asset = SelectedAsset(id: 'sample', name: 'Android-QA-Portrait.jpg');
    await tester.pumpWidget(MaterialApp(
      home: PhotoPreviewScreen(
        bridge: _ImageBridge(),
        assets: [asset],
        initialSelection: [asset],
        onSelectionChanged: (_) {},
      ),
    ));
    await tester.pumpAndSettle();

    expect(find.text(asset.name), findsNothing);
    expect(find.byKey(const Key('preview-edit')), findsNothing);
    expect(find.byKey(const Key('preview-selection-toggle')), findsOneWidget);
  });

  for (final staticCopy in [true, false]) {
    testWidgets(
        'photo information is absent even for legacy callers (static=$staticCopy)',
        (tester) async {
      final selections = <List<String>>[];
      final asset = SelectedAsset(
          id: 'sample', name: 'Sample', motionEnabled: !staticCopy);
      const home = Key('host');
      await tester.pumpWidget(const MaterialApp(home: Scaffold(key: home)));
      final nav = Navigator.of(tester.element(find.byKey(home)));
      final visit = nav.push<void>(MaterialPageRoute(
          builder: (_) => PhotoPreviewScreen(
                bridge: _ImageBridge(),
                assets: [asset],
                initialSelection: [asset],
                showResourceDetails: true,
                onEdited: (_) {},
                onSelectionChanged: (selected) =>
                    selections.add(selected.map((item) => item.id).toList()),
              )));
      await tester.pumpAndSettle();
      expect(find.byIcon(Icons.more_horiz), findsNothing);
      expect(find.byTooltip('资源详情'), findsNothing);
      expect(find.byTooltip('原片详情'), findsNothing);
      expect(find.bySemanticsLabel(RegExp('原片详情|资源详情|照片详情')), findsNothing);
      expect(find.byKey(const Key('preview-edit')), findsOneWidget);

      await tester.tap(find.byTooltip('取消选择这张照片'));
      await tester.pump();
      await tester.tap(find.byTooltip('选择这张照片'));
      await tester.pump();
      expect(selections, [
        isEmpty,
        ['sample']
      ]);
      await tester.pageBack();
      await tester.pumpAndSettle();
      await visit;
      expect(find.byKey(home), findsOneWidget);
    });
  }
}
