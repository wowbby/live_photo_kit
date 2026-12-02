import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_photo_kit/live_photo_kit.dart';
import 'package:live_photo_kit/src/ui/photo_preview_screen.dart';

void main() {
  const channel = MethodChannel('live_photo_kit/media');
  late Directory root;
  late BuildContext context;
  final paths = <String>[];
  var cancelCamera = false;
  final pixels = base64Decode(
      'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=');

  setUp(() async {
    root = await Directory.systemTemp.createTemp('capture-review-');
    paths.clear();
    cancelCamera = false;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'getExportDirectory') return root.path;
      if (call.method != 'capturePhoto') {
        throw StateError('Unexpected native call: ${call.method}');
      }
      if (cancelCamera) return null;
      final args = call.arguments as Map;
      expect(args['saveToAlbum'], true);
      // A new explicit capture starts after the preceding draft was released.
      for (final path in paths) {
        expect(await File(path).exists(), false);
      }
      final draftEntries =
          await Directory(root.path).list(recursive: true).toList();
      expect(
          draftEntries
              .whereType<Directory>()
              .where((dir) => dir.path.contains('/photo_edit_')),
          isEmpty);
      final path = args['destinationPath'] as String;
      paths.add(path);
      await File(path).writeAsBytes(pixels);
      return {
        'path': path,
        'mimeType': 'image/png',
        'width': 1,
        'height': 1,
        'bytes': pixels.length,
        'albumSaved': false,
        'albumSaveError': '测试：未保存到相册',
      };
    });
  });
  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    await root.delete(recursive: true);
  });
  Future<void> mount(WidgetTester tester) async {
    await tester.pumpWidget(MaterialApp(home: Builder(builder: (value) {
      context = value;
      return const Scaffold(body: Text('业务页面'));
    })));
  }

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 20; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  testWidgets(
      'direct preview back cancels once, cleans edits and returns to caller',
      (tester) async {
    await tester.runAsync(() async {
      await mount(tester);
      final pending = PhotoPicker.captureAndReview(context, saveToAlbum: true);
      await settle(tester);
      expect(find.byType(PhotoPreviewScreen), findsOneWidget);
      expect(find.text('测试：未保存到相册'), findsOneWidget);
      expect(paths.length, 1);
      await tester.tap(find.byKey(const Key('preview-edit')));
      await settle(tester);
      expect(find.byKey(const Key('editor-canvas')), findsOneWidget);
      await tester.tap(find.byKey(const Key('editor-apply')));
      await settle(tester);
      final jobs = await root
          .list(recursive: true)
          .where((entry) => entry.path.contains('/photo_edit_'))
          .toList();
      expect(jobs, isNotEmpty);
      await tester.pageBack();
      await settle(tester);
      expect(paths.length, 1);
      expect(find.byType(PhotoPreviewScreen), findsNothing);
      expect((await pending).isCancelled, true);
      expect(find.text('业务页面'), findsOneWidget);
      expect(await Directory('${root.path}/.photo_kit_drafts').list().toList(),
          isEmpty);
    });
  });

  testWidgets('direct capture confirmation retains photo until result disposal',
      (tester) async {
    await tester.runAsync(() async {
      await mount(tester);
      final pending = PhotoPicker.captureAndReview(context,
          saveToAlbum: true, confirmText: '使用照片');
      await settle(tester);
      await tester.tap(find.byKey(const Key('preview-selection-done')));
      await settle(tester);
      final result = await pending;
      expect(result.isCancelled, false);
      expect(result.items.single.previewFile.path, paths.single);
      expect(await File(paths.single).exists(), true);
      expect(result.items.single.captureInfo!.saveError, '测试：未保存到相册');
      expect(find.text('业务页面'), findsOneWidget);
      await result.dispose();
      expect(await File(paths.single).exists(), false);
    });
  });

  testWidgets('direct camera cancellation does not push album or preview',
      (tester) async {
    await tester.runAsync(() async {
      await mount(tester);
      cancelCamera = true;
      final result =
          await PhotoPicker.captureAndReview(context, saveToAlbum: true);
      expect(result.isCancelled, true);
      expect(find.byType(PhotoPreviewScreen), findsNothing);
      expect(find.text('业务页面'), findsOneWidget);
      expect(paths, isEmpty);
    });
  });

  testWidgets('direct video review stays pending until native confirmation',
      (tester) async {
    await tester.runAsync(() async {
      await mount(tester);
      final nativeOpened = Completer<void>();
      final accept = Completer<void>();
      var calls = 0;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'getExportDirectory') return root.path;
        expect(call.method, 'capturePhoto');
        calls++;
        final args = call.arguments as Map;
        expect(args['reviewVideo'], isTrue);
        expect(args['confirmText'], '使用这段');
        nativeOpened.complete();
        await accept.future;
        final movie = File(args['videoDestinationPath'] as String);
        await movie.writeAsBytes([1, 2, 3]);
        await File(args['destinationPath'] as String).writeAsBytes(pixels);
        return {
          'path': movie.path,
          'mimeType': 'video/mp4',
          'bytes': 3,
          'width': 1280,
          'height': 720,
          'durationMs': 1500,
          'videoReviewed': true,
          'albumSaveError': '录制视频已保留，相册保存失败',
        };
      });
      var delivered = false;
      final pending = PhotoPicker.captureAndReview(context,
              captureMode: PhotoMediaMode.photoAndVideo,
              saveToAlbum: true,
              confirmText: '使用这段')
          .whenComplete(() => delivered = true);
      await nativeOpened.future;
      await tester.pump();
      expect(delivered, isFalse);
      expect(find.byType(PhotoPreviewScreen), findsNothing);
      accept.complete();
      await settle(tester);
      expect(find.byType(PhotoPreviewScreen), findsNothing);
      expect(delivered, isTrue);
      expect(find.text('录制视频已保留，相册保存失败'), findsOneWidget);
      final result = await pending;
      expect(calls, 1);
      expect(result.items.single.kind, PhotoKind.video);
      expect(
          await File(result.items.single.deliveryFiles.single.path)
              .readAsBytes(),
          [1, 2, 3]);
      await result.dispose();
    });
  });
}
