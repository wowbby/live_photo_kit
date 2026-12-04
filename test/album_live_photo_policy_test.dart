import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_photo_kit/src/api/photo_picker_options.dart';
import 'package:live_photo_kit/src/media/media_asset.dart';
import 'package:live_photo_kit/src/media/media_bridge.dart';

class _OhosBridge extends MediaBridge {
  @override
  String get platform => 'ohos';
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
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
