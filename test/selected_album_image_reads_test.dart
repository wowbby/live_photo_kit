import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_photo_kit/src/api/photo_picker_options.dart';
import 'package:live_photo_kit/src/media/media_bridge.dart';

class _IosAlbum extends MediaBridge {
  @override
  String get platform => 'ios';
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('live_photo_kit/media');
  final messages =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late Directory root;
  late _IosAlbum bridge;
  late Map<String, int> exports;
  late Map<String, Completer<void>> started;
  late Map<String, Completer<void>> hold;
  int version = 1;
  int versionChecks = 0;
  Completer<void>? versionStarted, allowVersion;
  bool accessible = true;

  setUp(() async {
    bridge = _IosAlbum();
    root = await Directory.systemTemp.createTemp('picker-selection-');
    exports = {};
    started = {};
    hold = {};
    version = 1;
    versionChecks = 0;
    versionStarted = allowVersion = null;
    accessible = true;
    messages.setMockMethodCallHandler(channel, (call) async {
      final id = call.arguments['assetId'] as String;
      switch (call.method) {
        case 'currentAlbumImageVersion':
          versionChecks++;
          versionStarted?.complete();
          await allowVersion?.future;
          if (!accessible) throw PlatformException(code: 'source_unavailable');
          return version.toString();
        case 'exportCurrentAlbumImage':
          exports.update(id, (n) => n + 1, ifAbsent: () => 1);
          final first = started[id];
          if (first != null && !first.isCompleted) first.complete();
          await hold[id]?.future;
          final path =
              File('${call.arguments['destinationDirectory']}/current.jpg');
          await path.writeAsBytes([version]);
          return {
            'path': path.path,
            'bytes': 1,
            'name': 'current.jpg',
            'mimeType': 'image/jpeg',
            'sourceVersion': version.toString(),
          };
      }
      throw MissingPluginException();
    });
  });
  tearDown(() async {
    messages.setMockMethodCallHandler(channel, null);
    await root.delete(recursive: true);
  });
  Future<void> visit(Future<void> Function() run) =>
      bridge.withEditDirectory(root, run,
          options: const PhotoPickerOptions(
              currentAlbumImages: true, embeddedInHostRoute: true));
  Future<void> began(String id) => started
      .putIfAbsent(id, Completer<void>.new)
      .future
      .timeout(const Duration(seconds: 5));

  test(
      'select begins export and immediate confirmation joins that same read',
      () => visit(() async {
            hold['a'] = Completer<void>();
            final first = began('a');
            bridge.preloadCurrentAlbumImages(['a'], paused: false);
            await first;
            bridge.preloadCurrentAlbumImages(['a'], paused: true);
            final result = bridge.inspectForSubmission('a');
            hold['a']!.complete();
            final file = File((await result).stillPath!);
            expect(await file.readAsBytes(), [1]);
            expect(exports, {'a': 1});
            expect(versionChecks, 1);
          }));

  test(
      'an edited or removed photo cannot return the selected stale file',
      () => visit(() async {
            final first = began('a');
            bridge.preloadCurrentAlbumImages(['a'], paused: false);
            await first;
            await bridge.inspect('a');
            version = 2;
            final updated = await bridge.inspect('a', refresh: true);
            expect(await File(updated.stillPath!).readAsBytes(), [2]);
            expect(exports, {'a': 2});
            accessible = false;
            await expectLater(bridge.inspectForSubmission('a'),
                throwsA(isA<PlatformException>()));
            expect(exports, {'a': 2});
          }));

  test('a late version mismatch cannot start an export in a later visit',
      () async {
    late Future<void> oldFailure;
    versionStarted = Completer<void>();
    allowVersion = Completer<void>();
    await visit(() async {
      await bridge.inspect('a');
      oldFailure =
          expectLater(bridge.inspectForSubmission('a'), throwsStateError);
      await versionStarted!.future;
    });
    await visit(() async {
      version = 2;
      allowVersion!.complete();
      await oldFailure;
      expect(exports, {'a': 1});
      await bridge.inspect('b');
      expect(exports, {'a': 1, 'b': 1});
    });
  });

  test(
      'removing a queued selection skips its export while reselecting shares the in-flight read',
      () => visit(() async {
            final a = began('a'), b = began('b');
            hold['a'] = Completer<void>();
            hold['b'] = Completer<void>();
            bridge.preloadCurrentAlbumImages(['a', 'b', 'c'], paused: false);
            await Future.wait([a, b]);
            bridge.preloadCurrentAlbumImages(['b'], paused: false);
            bridge.preloadCurrentAlbumImages(['b', 'a'], paused: false);
            hold['a']!.complete();
            hold['b']!.complete();
            final results =
                await Future.wait(['b', 'a'].map(bridge.inspectForSubmission));
            expect(results.map((image) => image.assetId), ['b', 'a']);
            expect(exports, {'a': 1, 'b': 1});
          }));
}
