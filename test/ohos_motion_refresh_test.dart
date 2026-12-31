import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_photo_kit/src/api/photo_picker_options.dart';
import 'package:live_photo_kit/src/media/media_bridge.dart';
import 'package:live_photo_kit/src/ui/photo_preview_screen.dart';
import 'package:live_photo_kit/src/ui/photo_thumbnail.dart';

import 'support/photo_editor_fixture.dart';

class _Bridge extends MediaBridge {
  @override
  String get platform => 'ohos';
  @override
  PhotoPickerOptions get options => const PhotoPickerOptions(
      photoWallAlbum: true,
      embeddedInHostRoute: true,
      albumMode: PhotoMediaMode.photoOnly,
      allowLivePhoto: true);
}

void main() {
  for (final revoke in [false, true]) {
    testWidgets(
        'a failed motion refresh preserves a preview-only cover unless access is revoked (revoke: $revoke)',
        (tester) async {
      const channel = MethodChannel('live_photo_kit/media');
      final messenger = tester.binding.defaultBinaryMessenger;
      final fixture = EditorFixture();
      await tester.runAsync(fixture.create);
      addTearDown(fixture.dispose);
      final reads = <bool>[];
      final bridge = _Bridge();
      final partial = {
        ...fixture.original.toMap(),
        'format': 'movingPhoto',
        'status': 'incomplete',
        'exportReady': false,
      };
      final missing = {
        ...partial,
        'stillPath': null,
        'resources': [],
      };
      final next = Completer<void>();
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method != 'inspect') return null;
        reads.add(call.arguments['refresh'] == true);
        if (reads.length == 1) return partial;
        await next.future;
        if (revoke) throw PlatformException(code: 'permission_denied');
        return missing;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final first = await bridge.inspect('sample');
      var denied = false;
      await tester.pumpWidget(MaterialApp(
          home: PhotoPreviewScreen(
        bridge: bridge,
        assets: const [SelectedAsset(id: 'sample', name: 'sample')],
        initialInspection: Future.value(first),
        onEdited: (_) {},
        beforeInspect: (_) async {
          if (denied) throw PlatformException(code: 'permission_denied');
        },
      )));
      await tester.pump();
      await tester.pump();
      bool showsStill() => tester
          .widgetList<PhotoThumbnail>(find.byType(PhotoThumbnail))
          .any((thumbnail) => thumbnail.media?.stillPath == first.stillPath);
      expect(showsStill(), isTrue);
      expect(reads, [false, true]);
      denied = revoke;
      next.complete();
      for (int i = 0; i < 6; i++) {
        await tester.pump();
      }
      expect(showsStill(), !revoke);
      if (revoke) {
        await expectLater(
            bridge.inspect('sample'), throwsA(isA<PlatformException>()));
        return;
      }
      final cached = await tester.runAsync(() => bridge.inspect('sample'));
      expect(cached?.stillPath, first.stillPath);
      expect(cached?.canExportOriginals, false);
      expect(cached?.canPreview, false);
      expect(reads, [false, true]);
      final latest = await bridge.inspectForSubmission('sample');
      expect(reads, [false, true, true]);
      expect(latest.stillPath, isNull);
      expect(latest.canExportOriginals, false);
    });
  }
}
