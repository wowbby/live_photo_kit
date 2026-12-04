import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wechat_assets_picker/wechat_assets_picker.dart';
import 'package:live_photo_kit/src/api/photo_picker_options.dart';
import 'package:live_photo_kit/src/media/media_asset.dart';
import 'package:live_photo_kit/src/media/media_bridge.dart';
import 'package:live_photo_kit/src/media/photo_edit.dart';
import 'package:live_photo_kit/src/ui/photo_thumbnail.dart';

import 'support/mock_grid_library.dart';

class _AndroidBridge extends MediaBridge {
  @override
  String get platform => 'android';

  // Keep speculative selection preloads out of the assertion about badge reads.
  @override
  void preloadSelection(Iterable<String> assetIds) {}
}

class _OhosBridge extends MediaBridge {
  @override
  String get platform => 'ohos';
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final allowLivePhoto in [true, false]) {
    testWidgets(
        'Android grid and preview strip share motion badges ($allowLivePhoto)',
        (tester) async {
      final library = TestPhotoLibrary(2, false);
      final messenger = tester.binding.defaultBinaryMessenger;
      const gallery = MethodChannel('com.fluttercandies/photo_manager');
      const media = MethodChannel('live_photo_kit/media');
      final probes = <String>[];
      final inspections = <String>[];
      messenger.setMockMethodCallHandler(gallery, library.call);
      messenger.setMockMethodCallHandler(media, (call) async {
        final id = call.arguments['assetId'] as String;
        if (call.method == 'inspect') {
          inspections.add(id);
          return {'assetId': id, 'format': 'still', 'status': 'still'};
        }
        expect(call.method, 'hasMotionBadge');
        probes.add(id);
        return id != library.id(0);
      });
      addTearDown(() {
        messenger.setMockMethodCallHandler(media, null);
        messenger.setMockMethodCallHandler(gallery, null);
      });
      const home = Key('home');
      await tester.pumpWidget(const MaterialApp(home: Scaffold(key: home)));
      final ctx = tester.element(find.byKey(home));
      final bridge = _AndroidBridge();
      // The third selected item belongs to a different album.
      final selection = [
        for (final i in [0, 1, 2])
          SelectedAsset(
              id: library.id(i),
              name: library.id(i),
              entity: AssetEntity(
                  id: library.id(i), typeInt: 1, width: 32, height: 32)),
      ];
      final result = bridge.withEditDirectory(
          Directory.systemTemp, () => bridge.pick(ctx, selection, maxAssets: 3),
          options: PhotoPickerOptions(
              embeddedInHostRoute: true, allowLivePhoto: allowLivePhoto));
      await tester.pumpAndSettle();
      for (final i in [0, 1]) {
        final id = library.id(i);
        expect(find.byKey(ValueKey(id)), findsOneWidget);
        expect(find.byKey(ValueKey('album-motion-$id')),
            allowLivePhoto && i == 1 ? findsOneWidget : findsNothing);
      }
      expect(inspections, isEmpty);
      await tester.tap(find.byKey(const Key('album-preview')));
      await tester.pumpAndSettle();
      for (final i in [0, 1, 2]) {
        final thumbnail =
            find.byKey(ValueKey('preview-thumbnail-${library.id(i)}'));
        expect(thumbnail, findsOneWidget);
        expect(
            find.descendant(
                of: thumbnail, matching: find.byIcon(Icons.motion_photos_on)),
            allowLivePhoto && i != 0 ? findsOneWidget : findsNothing);
      }
      expect(inspections, everyElement(library.id(0)));
      expect(inspections, contains(library.id(0)));
      Navigator.of(ctx).pop();
      await tester.pumpAndSettle();
      expect(
          probes,
          allowLivePhoto
              ? unorderedEquals([library.id(0), library.id(1), library.id(2)])
              : isEmpty);
      Navigator.of(ctx).pop();
      await tester.pumpAndSettle();
      expect(await result, isNull);
    }, variant: TargetPlatformVariant.only(TargetPlatform.android));
  }

  testWidgets(
      'static selections mask live hints and caches follow the file version and visit',
      (tester) async {
    final bridge = _AndroidBridge();
    const channel = MethodChannel('live_photo_kit/media');
    final messenger = tester.binding.defaultBinaryMessenger;
    var probes = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'hasMotionBadge');
      probes++;
      return true;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    SelectedAsset version(int modified) => SelectedAsset(
        id: 'item',
        name: 'item',
        entity: AssetEntity(
            id: 'item',
            typeInt: 1,
            width: 32,
            height: 32,
            modifiedDateSecond: modified));
    final original = version(1);
    final edit = PhotoEditResult(
        sourceAssetId: 'item',
        path: '/edit',
        width: 10,
        height: 10,
        bytes: 32,
        sourceSha256: 'digest',
        recipe: PhotoEditRecipe());
    Future<void> display(SelectedAsset asset, bool visible) async {
      await tester.pumpWidget(PhotoMotionBadge(
          bridge: bridge,
          selected: asset,
          child: const SizedBox(key: Key('badge'))));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('badge')),
          visible ? findsOneWidget : findsNothing);
    }

    await bridge.withEditDirectory(Directory.systemTemp, () async {
      await display(original, true);
      await display(original.withMotionEnabled(false), false);
      await display(original.withEdit(edit), false);
      await display(original, true);
      expect(probes, 1);
      await display(version(2), true);
      expect(probes, 2);
    });
    await bridge.withEditDirectory(Directory.systemTemp, () async {
      await display(version(2), true);
      expect(probes, 3);
    });
  });

  test('changing live policy waits for a previous native read of the same URI',
      () async {
    final bridge = _OhosBridge();
    final root = await Directory.systemTemp.createTemp('live-policy-');
    addTearDown(() => root.delete(recursive: true));
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const channel = MethodChannel('live_photo_kit/media');
    final modes = <bool>[];
    final started = Completer<void>();
    final release = Completer<void>();
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'inspect');
      final live = call.arguments['allowLivePhoto'] != false;
      modes.add(live);
      if (live) {
        started.complete();
        await release.future;
      }
      return {'assetId': 'uri', 'format': live ? 'movingPhoto' : 'still'};
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    late Future<MediaAsset> previous;
    await bridge.withEditDirectory(root, () async {
      previous = bridge.inspect('uri', refresh: true);
      await started.future;
    });
    await bridge.withEditDirectory(root, () async {
      final current = bridge.inspect('uri', refresh: true);
      await Future<void>.delayed(Duration.zero);
      expect(modes, [true]);
      release.complete();
      expect((await previous).isMotion, isTrue);
      expect((await current).format, 'still');
      expect(modes, [true, false]);
    }, options: const PhotoPickerOptions(allowLivePhoto: false));
  });
}
