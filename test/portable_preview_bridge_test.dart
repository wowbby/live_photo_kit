import 'dart:async';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_photo_kit/src/media/media_asset.dart';
import 'package:live_photo_kit/src/media/portable_preview_bridge.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('live_photo_kit/media');
  final calls = <MethodCall>[];
  MediaAsset source(String id) => MediaAsset.fromMap({
        'assetId': id,
        'stillPath': '/app/$id.jpg',
        'videoPath': '/app/$id.mp4'
      });
  Map<String, Object> imported(String id) => {
        'assetId': id,
        'format': 'portableMotion',
        'status': 'verified',
        'canPreview': true,
        'stillPath': '/cache/a.jpg',
        'videoPath': '/cache/a.mp4'
      };
  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    calls.clear();
  });
  test('route reuses completed imports and releases once on close', () async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return call.method == 'importLocalPair' ? imported('native-a') : null;
    });
    final bridge = PortablePreviewBridge();
    final a = await bridge.prepare(source('a'));
    expect((await bridge.prepare(source('a'))).assetId, a.assetId);
    bridge.releaseView('a');
    bridge.close();
    bridge.close();
    await Future<void>.delayed(Duration.zero);
    expect(
        calls.map((c) => c.method), ['importLocalPair', 'releaseImportedPair']);
  });
  test('budget pressure releases idle pair and retries the new item once',
      () async {
    var retained = false;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      if (call.method == 'releaseImportedPair') {
        retained = false;
        return null;
      }
      if (retained) throw PlatformException(code: 'cache_full');
      retained = true;
      return imported('native-${calls.length}');
    });
    final bridge = PortablePreviewBridge();
    await bridge.prepare(source('a'));
    bridge.releaseView('a');
    await bridge.prepare(source('b'));
    expect(calls.map((c) => c.method), [
      'importLocalPair',
      'importLocalPair',
      'releaseImportedPair',
      'importLocalPair'
    ]);
    bridge.close();
    await Future<void>.delayed(Duration.zero);
    expect(retained, false);
  });
  test(
      'closing during import cleans the late result without blocking navigation',
      () async {
    final pending = Completer<Map<String, Object>>();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return call.method == 'importLocalPair' ? pending.future : null;
    });
    final bridge = PortablePreviewBridge();
    final future = bridge.prepare(source('a'));
    final rejected = expectLater(future, throwsStateError);
    await Future<void>.delayed(Duration.zero);
    bridge.close();
    pending.complete(imported('native-late'));
    await rejected;
    await Future<void>.delayed(Duration.zero);
    expect(calls.last.method, 'releaseImportedPair');
  });
  test('queued offscreen imports never start and failed imports can retry',
      () async {
    final pending = Completer<Map<String, Object>>();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return call.method == 'importLocalPair' ? pending.future : null;
    });
    final bridge = PortablePreviewBridge();
    final first = bridge.prepare(source('a'));
    final second = bridge.prepare(source('b'));
    final rejected = expectLater(second, throwsStateError);
    bridge.releaseView('b');
    pending.complete(imported('native-a'));
    await first;
    await rejected;
    expect(calls.where((c) => c.method == 'importLocalPair').length, 1);
    bridge.close();
  });
}
