import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_photo_kit/src/api/photo_picker_options.dart';

import 'support/mock_grid_library.dart';

void main() {
  for (final upload in [true, false]) {
    testWidgets(
        'keeps the album visible through host dismissal (upload=$upload)',
        (tester) async {
      final library = TestPhotoLibrary(2, false);
      const gallery = MethodChannel('com.fluttercandies/photo_manager');
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(gallery, library.call);
      addTearDown(() => messenger.setMockMethodCallHandler(gallery, null));

      final ready = Completer<void>();
      var snapshots = 0;
      var confirmations = 0;
      await tester
          .pumpWidget(const MaterialApp(home: Scaffold(body: Text('H5'))));
      final bridge = TestAlbumBridge();
      final result = bridge.withEditDirectory(
          Directory.systemTemp,
          () => bridge.pick(tester.element(find.text('H5')), [],
                  onConfirm: (_) async {
                confirmations++;
                if (confirmations == 1) throw StateError('upload failed');
              }),
          options: PhotoPickerOptions(
              embeddedInHostRoute: true,
              photoWallAlbum: true,
              onAlbumWillClose: () {
                snapshots++;
                return ready.future;
              }));
      await tester.pumpAndSettle();
      if (upload) {
        await tester.pump(const Duration(milliseconds: 400));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(ValueKey('album-select-${library.id(0)}')));
        await tester.pumpAndSettle();
        expect(find.text('上传（1）'), findsOneWidget);
        await tester.tap(find.byKey(const Key('album-preview')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('preview-selection-done')));
        await tester.pumpAndSettle();
        expect(snapshots, 0);
        await tester.tap(find.byKey(const Key('album-confirm')));
        await tester.pumpAndSettle();
        expect(snapshots, 0);
        expect(find.text('上传（1）'), findsOneWidget);
        await tester.tap(find.byKey(const Key('album-confirm')));
      } else {
        await tester.binding.handlePopRoute();
      }
      await tester.pump();
      await tester.binding.handlePopRoute();
      await tester.pump();
      expect(find.text('选择图片'), findsOneWidget);
      expect(snapshots, 1);
      expect(confirmations, upload ? 2 : 0);
      if (upload) {
        ready.complete();
      } else {
        ready.completeError(MissingPluginException());
      }
      await tester.pumpAndSettle();
      final selected = await result;
      expect(selected?.map((item) => item.id), upload ? [library.id(0)] : null);
      expect(find.text('H5'), findsOneWidget);
    });
  }
}
