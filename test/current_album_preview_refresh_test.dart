import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_photo_kit/src/api/photo_picker_options.dart';
import 'package:live_photo_kit/src/media/media_asset.dart';
import 'package:live_photo_kit/src/media/media_bridge.dart';
import 'package:live_photo_kit/src/ui/editable_asset_picker.dart';
import 'package:live_photo_kit/src/ui/photo_thumbnail.dart';
import 'package:wechat_assets_picker/wechat_assets_picker.dart';

class _PreviewBridge extends MediaBridge {
  _PreviewBridge(this.embedded);
  final bool embedded;
  var version = 1;
  final reads = <(String, bool)>[];

  @override
  String get platform => 'ios';

  @override
  PhotoPickerOptions get options => PhotoPickerOptions(
      currentAlbumImages: true, embeddedInHostRoute: embedded);

  @override
  void preloadCurrentAlbumImages(Iterable<String> ids,
      {required bool paused}) {}

  @override
  Future<MediaAsset> inspect(String id, {bool refresh = false}) async {
    reads.add((id, refresh));
    return MediaAsset.fromMap({
      'assetId': id,
      'platform': 'ios',
      'status': 'still',
      'format': 'still',
      'displayName': '$id-$version',
      'resources': [],
    });
  }
}

void main() {
  for (final embedded in [true, false]) {
    testWidgets('opening and resuming a Photos preview (embedded=$embedded)',
        (tester) async {
      final bridge = _PreviewBridge(embedded);
      final entities = ['first', 'second']
          .map((id) => AssetEntity(id: id, typeInt: 1, width: 1, height: 1))
          .toList();
      final delegate = EditableAssetPickerDelegate(
          bridge: bridge,
          initialPermission: PermissionState.authorized,
          initialSelection: const [],
          provider:
              DefaultAssetPickerProvider.forTest(selectedAssets: entities));
      addTearDown(delegate.dispose);
      const host = Key('album');
      await tester.pumpWidget(const MaterialApp(home: Scaffold(key: host)));
      final context = tester.element(find.byKey(host));
      final visit = delegate.viewAsset(context, null, entities.first);
      await tester.pumpAndSettle();
      expect(bridge.reads, [('first', embedded)]);

      bool displayed(String name) => tester
          .widgetList<PhotoThumbnail>(find.byType(PhotoThumbnail))
          .any((widget) => widget.media?.displayName == name);
      expect(displayed('first-1'), isTrue);

      bridge.version = 2;
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      await tester.pump();
      expect(bridge.reads,
          embedded ? [('first', true), ('first', true)] : [('first', false)]);
      expect(displayed(embedded ? 'first-2' : 'first-1'), isTrue);
      Navigator.of(context).pop();
      await tester.pumpAndSettle();
      await visit;
    }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));
  }
}
