import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_photo_kit/src/api/photo_picker_options.dart';
import 'package:live_photo_kit/src/media/media_asset.dart';
import 'package:live_photo_kit/src/media/media_bridge.dart';

import 'support/mock_grid_library.dart';

class _AndroidBridge extends MediaBridge {
  @override
  String get platform => 'android';
}

class _OhosBridge extends MediaBridge {
  @override
  String get platform => 'ohos';
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final allowLivePhoto in [true, false]) {
    testWidgets(
        'Android shows first-screen motion badges only when enabled ($allowLivePhoto)',
        (tester) async {
      final library = TestPhotoLibrary(2, false);
      final messenger = tester.binding.defaultBinaryMessenger;
      const gallery = MethodChannel('com.fluttercandies/photo_manager');
      const media = MethodChannel('live_photo_kit/media');
      final probes = <String>[];
      messenger.setMockMethodCallHandler(gallery, library.call);
      messenger.setMockMethodCallHandler(media, (call) async {
        expect(call.method, 'hasMotionBadge');
        final id = call.arguments['assetId'] as String;
        probes.add(id);
        return id == library.id(1);
      });
      addTearDown(() {
        messenger.setMockMethodCallHandler(media, null);
        messenger.setMockMethodCallHandler(gallery, null);
      });
      const home = Key('home');
      await tester.pumpWidget(const MaterialApp(home: Scaffold(key: home)));
      final ctx = tester.element(find.byKey(home));
      final bridge = _AndroidBridge();
      final result = bridge.withEditDirectory(
          Directory.systemTemp, () => bridge.pick(ctx, const [], maxAssets: 2),
          options: PhotoPickerOptions(
              embeddedInHostRoute: true, allowLivePhoto: allowLivePhoto));
      await tester.pumpAndSettle();
      for (final i in [0, 1]) {
        final id = library.id(i);
        expect(find.byKey(ValueKey(id)), findsOneWidget);
        expect(find.byKey(ValueKey('album-motion-$id')),
            allowLivePhoto && i == 1 ? findsOneWidget : findsNothing);
      }
      expect(
          probes,
          allowLivePhoto
              ? unorderedEquals([library.id(0), library.id(1)])
              : isEmpty);
      Navigator.of(ctx).pop();
      await tester.pumpAndSettle();
      expect(await result, isNull);
    }, variant: TargetPlatformVariant.only(TargetPlatform.android));
  }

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
